;;;; cl/formal/kernels/telemetry-policy-kernel.lisp
;;;;
;;;; Domain 14: Guard-verified pure ANSI-CL OpenTelemetry configuration,
;;;; `PreparedBatchLimits`/`ShutdownPolicy` validation, `LogRouting` mutual
;;;; exclusion, W3C Trace Context Level 1 §3.2 `traceparent` parser/formatter,
;;;; atomic redaction with sticky capacity refusal, lossless `LatencyUnit`
;;;; scaling, and bounded metric descriptor/series cardinality admission kernel.
;;;;
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; executed natively in SBCL by `cl/effect_otel`, `def-app`, and `mer-cli`.

(in-package "MANDRILL-FORMAL-KERNELS")

(include-book "tracing-filter-kernel")
(local (include-book "arithmetic-3/floor-mod/floor-mod" :dir :system))

(local
 (defthm tp-characterp-of-char
   (implies (and (stringp s) (natp i) (< i (length s)))
            (characterp (char s i)))))

(local (in-theory (disable char)))

;;; Constants matching `crates/effect_otel/src/providers/prepared_export.rs`

(defun tp-max-metric-series-excl ()
  "Exclusive upper bound `u32::MAX` (`4294967295`) for metric series cardinality."
  (declare (xargs :guard t :verify-guards t))
  4294967295)

(defun tp-u64-limit ()
  "2^64 exclusive upper bound for 64-bit trace/span identifiers."
  (declare (xargs :guard t :verify-guards t))
  18446744073709551616)

;;; 1. Telemetry Configuration, Batch Limits, & Shutdown Policy Validators ----

(defun tp-log-routing-p (mode)
  (declare (xargs :guard t :verify-guards t))
  (if (or (eq mode :native-events-as-logs)
          (eq mode :effect-logs-only))
      t
    nil))

(defun tp-exporter-kind-p (kind)
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal kind '(:ring-only :console :json :otlp)) t nil))

(local (in-theory (disable tp-exporter-kind-p)))

(defun tp-batch-signal-p (sig)
  (declare (xargs :guard t :verify-guards t))
  (if (or (eq sig :traces) (eq sig :logs)) t nil))

(defun validate-batch-limits (signal queue batch record-bytes interval-ms
                              max-export-timeout-ms max-concurrent-exports)
  "Validate `PreparedBatchLimits` matching `ProviderFactories::prepared_export` 1:1:
- `0 < batch <= queue`
- `record-bytes > 0`, `interval-ms > 0`, `max-export-timeout-ms > 0`
- `max-concurrent-exports == 1` for `:logs` (serial `BatchLogProcessor`), `>= 1` for `:traces`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (tp-batch-signal-p signal))
     (list :err :invalid-signal))
    ((not (and (posp queue) (posp batch) (<= batch queue)))
     (list :err :invalid-batch-queue))
    ((not (posp record-bytes))
     (list :err :non-positive-record-bytes))
    ((not (posp interval-ms))
     (list :err :non-positive-batch-interval))
    ((not (posp max-export-timeout-ms))
     (list :err :non-positive-export-timeout))
    ((not (posp max-concurrent-exports))
     (list :err :non-positive-concurrent-exports))
    ((and (eq signal :logs) (not (equal max-concurrent-exports 1)))
     (list :err :logs-max-concurrent-exports-must-be-one))
    (t
     (list :ok (list signal queue batch record-bytes
                     interval-ms max-export-timeout-ms max-concurrent-exports)))))

(defun validate-shutdown-policy (shutdown-budget-ms flush-before-shutdown-p)
  "Validate `ShutdownPolicy::new`: budget MUST be strictly positive."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (posp shutdown-budget-ms))
     (list :err :non-positive-shutdown-budget))
    ((not (booleanp flush-before-shutdown-p))
     (list :err :invalid-flush-flag))
    (t
     (list :ok (list shutdown-budget-ms flush-before-shutdown-p)))))

(defun tp-telemetry-config-p (cfg)
  "11-tuple validated telemetry configuration record."
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp cfg)
       (equal (len cfg) 11)
       (stringp (nth 0 cfg))
       (> (length (nth 0 cfg)) 0)
       (tf-filter-state-p (nth 1 cfg))
       (tp-log-routing-p (nth 2 cfg))
       (tp-exporter-kind-p (nth 3 cfg))
       (posp (nth 4 cfg))
       (posp (nth 5 cfg))
       (posp (nth 6 cfg))
       (<= (nth 6 cfg) (nth 5 cfg))
       (posp (nth 7 cfg))
       (posp (nth 8 cfg))
       (posp (nth 9 cfg))
       (posp (nth 10 cfg))
       (< (nth 10 cfg) (tp-max-metric-series-excl))))

(defun validate-telemetry-config (service-name filter-str log-routing exporter-kind
                                  shutdown-budget-ms batch-queue batch-size record-bytes
                                  max-concurrent-exports metric-interval-ms metric-series)
  "Fail-closed validator for full telemetry configuration:
- non-empty trimmed `service-name`
- valid `filter-str` parsed via `parse-tracing-directives`
- `log-routing` in `(:native-events-as-logs :effect-logs-only)`
- `exporter-kind` in `(:ring-only :console :json :otlp)`
- `shutdown-budget-ms > 0`
- `0 < batch-size <= batch-queue`
- `record-bytes > 0`
- `max-concurrent-exports >= 1` (and `= 1` when `:native-events-as-logs` logs processor
  is checked via `validate-batch-limits`)
- `metric-interval-ms > 0`
- `0 < metric-series < 4294967295`."
  (declare (xargs :guard t :verify-guards t))
  (if (not (stringp service-name))
      (list :err :invalid-service-name)
    (let ((trimmed-svc (tf-trim-string service-name)))
      (if (equal (length trimmed-svc) 0)
          (list :err :empty-service-name)
        (let ((parsed-filter (parse-tracing-directives filter-str)))
          (cond
            ((not (eq (car parsed-filter) :ok))
             (list :err :invalid-filter-directives))
            ((not (tp-log-routing-p log-routing))
             (list :err :invalid-log-routing))
            ((not (tp-exporter-kind-p exporter-kind))
             (list :err :invalid-exporter-kind))
            ((not (posp shutdown-budget-ms))
             (list :err :non-positive-shutdown-budget))
            ((not (and (posp batch-queue) (posp batch-size) (<= batch-size batch-queue)))
             (list :err :invalid-batch-limits))
            ((not (posp record-bytes))
             (list :err :non-positive-record-bytes))
            ((not (posp max-concurrent-exports))
             (list :err :invalid-max-concurrent-exports))
            ((not (posp metric-interval-ms))
             (list :err :non-positive-metric-interval))
            ((not (and (posp metric-series)
                       (< metric-series (tp-max-metric-series-excl))))
             (list :err :invalid-metric-series))
            (t
             (list :ok (list trimmed-svc
                             (cadr parsed-filter)
                             log-routing
                             exporter-kind
                             shutdown-budget-ms
                             batch-queue
                             batch-size
                             record-bytes
                             max-concurrent-exports
                             metric-interval-ms
                             metric-series)))))))))

;;; 2. `LogRouting` Mutual-Exclusion Router -----------------------------------

(defun trace-layer-accepts-p (routing-mode is-span-p target)
  "Exact mirror of `effect_otel::signals::OtelBackend::dispatch_with_layer` trace filter."
  (declare (xargs :guard t :verify-guards t))
  (if (and (tp-log-routing-p routing-mode)
           (booleanp is-span-p)
           (stringp target)
           (or is-span-p
               (and (eq routing-mode :effect-logs-only)
                    (not (equal target "effect::log")))))
      t
    nil))

(defun log-bridge-accepts-p (routing-mode is-span-p target)
  "Exact mirror of `effect_otel::signals::OtelBackend::dispatch_with_layer` log filter."
  (declare (xargs :guard t :verify-guards t))
  (if (and (tp-log-routing-p routing-mode)
           (booleanp is-span-p)
           (stringp target)
           (not is-span-p)
           (or (eq routing-mode :native-events-as-logs)
               (equal target "effect::log")))
      t
    nil))

(defun route-tracing-metadata (routing-mode is-span-p target)
  "Route `(routing-mode, is-span-p, target)` to `:trace-layer`, `:log-bridge`, or `:drop`.
Guarantees mutual exclusion: no tracing record is ever emitted to both signals."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((trace-layer-accepts-p routing-mode is-span-p target) :trace-layer)
    ((log-bridge-accepts-p routing-mode is-span-p target)  :log-bridge)
    (t :drop)))

;;; 3. W3C Trace Context Level 1 §3.2 `traceparent` Validator & Formatter -----

(defun tp-ows-code-p (code)
  "HTTP RFC 9110 OWS: SP (32) or HTAB (9)."
  (declare (xargs :guard (natp code) :verify-guards t))
  (if (or (equal code 32) (equal code 9)) t nil))

(defun tp-ows-trim-left (s idx len)
  (declare (xargs :guard (and (stringp s) (natp idx) (natp len)
                              (<= idx len) (<= len (length s)))
                  :measure (nfix (- (nfix len) (nfix idx)))
                  :verify-guards t))
  (if (not (and (stringp s) (natp idx) (natp len) (< idx len) (<= len (length s))))
      (nfix idx)
    (if (tp-ows-code-p (char-code (char s idx)))
        (tp-ows-trim-left s (+ idx 1) len)
      idx)))

(local
 (defthm tp-ows-trim-left-natp
   (implies (and (stringp s) (natp idx) (natp len) (<= idx len) (<= len (length s)))
            (natp (tp-ows-trim-left s idx len)))
   :rule-classes (:rewrite :type-prescription)))

(local
 (defthm tp-ows-trim-left-lower
   (implies (and (stringp s) (natp idx) (natp len) (<= idx len) (<= len (length s)))
            (<= idx (tp-ows-trim-left s idx len)))
   :rule-classes (:rewrite :linear)))

(local
 (defthm tp-ows-trim-left-upper
   (implies (and (stringp s) (natp idx) (natp len) (<= idx len) (<= len (length s)))
            (<= (tp-ows-trim-left s idx len) len))
   :rule-classes (:rewrite :linear)))

(defun tp-ows-trim-right (s start end)
  (declare (xargs :guard (and (stringp s) (natp start) (natp end)
                              (<= start end) (<= end (length s)))
                  :measure (nfix (- (nfix end) (nfix start)))
                  :verify-guards t))
  (if (not (and (stringp s) (natp start) (natp end) (< start end) (<= end (length s))))
      (nfix end)
    (if (tp-ows-code-p (char-code (char s (- end 1))))
        (tp-ows-trim-right s start (- end 1))
      end)))

(local
 (defthm tp-ows-trim-right-natp
   (implies (and (stringp s) (natp start) (natp end) (<= start end) (<= end (length s)))
            (natp (tp-ows-trim-right s start end)))
   :rule-classes (:rewrite :type-prescription)))

(local
 (defthm tp-ows-trim-right-lower
   (implies (and (stringp s) (natp start) (natp end) (<= start end) (<= end (length s)))
            (<= start (tp-ows-trim-right s start end)))
   :rule-classes (:rewrite :linear)))

(local
 (defthm tp-ows-trim-right-upper
   (implies (and (stringp s) (natp start) (natp end) (<= start end) (<= end (length s)))
            (<= (tp-ows-trim-right s start end) end))
   :rule-classes (:rewrite :linear)))

(defun tp-trim-ows (s)
  (declare (xargs :guard (stringp s) :verify-guards t))
  (let* ((len (length s))
         (lo  (tp-ows-trim-left s 0 len))
         (hi  (tp-ows-trim-right s lo len)))
    (subseq s lo hi)))

(local
 (defthm tp-stringp-of-subseq
   (implies (and (stringp s) (natp lo) (natp hi) (<= lo hi) (<= hi (length s)))
            (stringp (subseq s lo hi)))))

(local
 (defthm tp-stringp-of-trim-ows
   (implies (stringp s)
            (stringp (tp-trim-ows s)))
   :rule-classes (:rewrite :type-prescription)))

(local (in-theory (disable tp-trim-ows)))

(defun tp-lower-hex-code-p (code)
  "Lowercase hex digit `[0-9a-f]` only (strictly rejects uppercase `A-F`)."
  (declare (xargs :guard (natp code) :verify-guards t))
  (if (or (and (>= code 48) (<= code 57))   ; 0-9
          (and (>= code 97) (<= code 102))) ; a-f
      t
    nil))

(defun tp-lower-hex-range-p (s idx end)
  (declare (xargs :guard (and (stringp s) (natp idx) (natp end)
                              (<= idx end) (<= end (length s)))
                  :measure (nfix (- (nfix end) (nfix idx)))
                  :verify-guards t))
  (if (not (and (stringp s) (natp idx) (natp end) (< idx end) (<= end (length s))))
      t
    (and (tp-lower-hex-code-p (char-code (char s idx)))
         (tp-lower-hex-range-p s (+ idx 1) end))))

(defun tp-range-has-nonzero-p (s idx end)
  (declare (xargs :guard (and (stringp s) (natp idx) (natp end)
                              (<= idx end) (<= end (length s)))
                  :measure (nfix (- (nfix end) (nfix idx)))
                  :verify-guards t))
  (if (not (and (stringp s) (natp idx) (natp end) (< idx end) (<= end (length s))))
      nil
    (or (not (equal (char s idx) #\0))
        (tp-range-has-nonzero-p s (+ idx 1) end))))

(defun validate-traceparent-bytes (raw-str)
  "Validate W3C Trace Context Level 1 §3.2 `traceparent` header with HTTP OWS trimming:
55 bytes, `-` at indices 2/35/52, strictly lowercase hex, version `00` (rejects `ff`),
non-zero 128-bit `trace-id`, non-zero 64-bit `span-id`."
  (declare (xargs :guard t :verify-guards t))
  (if (not (stringp raw-str))
      (list :err :invalid-input)
    (let ((s (tp-trim-ows raw-str)))
      (cond
        ((not (equal (length s) 55))
         (list :err :invalid-length))
        ((not (and (equal (char s 2) #\-)
                   (equal (char s 35) #\-)
                   (equal (char s 52) #\-)))
         (list :err :invalid-delimiter))
        ((not (and (tp-lower-hex-range-p s 0 2)
                   (tp-lower-hex-range-p s 3 35)
                   (tp-lower-hex-range-p s 36 52)
                   (tp-lower-hex-range-p s 53 55)))
         (list :err :invalid-hex))
        ((and (equal (char s 0) #\f) (equal (char s 1) #\f))
         (list :err :invalid-version-ff))
        ((not (and (equal (char s 0) #\0) (equal (char s 1) #\0)))
         (list :err :unsupported-version))
        ((not (tp-range-has-nonzero-p s 3 35))
         (list :err :zero-trace-id))
        ((not (tp-range-has-nonzero-p s 36 52))
         (list :err :zero-span-id))
        (t
         (list :ok s))))))

(defun tp-char-list-p (xs)
  (declare (xargs :guard t :verify-guards t))
  (if (atom xs)
      (null xs)
    (and (characterp (car xs))
         (tp-char-list-p (cdr xs)))))

(local
 (defthm character-listp-when-tp-char-list-p
   (implies (tp-char-list-p xs)
            (character-listp xs))))

(defun tp-hex-digit-char (n)
  (declare (xargs :guard (and (natp n) (< n 16)) :verify-guards t))
  (code-char (if (< n 10) (+ 48 n) (+ 87 n))))

(defun tp-hex-chars-acc (val count acc)
  (declare (xargs :guard (and (natp val) (natp count) (tp-char-list-p acc))
                  :measure (nfix count)
                  :verify-guards t))
  (if (not (posp count))
      acc
    (tp-hex-chars-acc (floor val 16)
                      (- count 1)
                      (cons (tp-hex-digit-char (mod val 16)) acc))))

(local
 (defthm tp-char-list-p-of-tp-hex-chars-acc
   (implies (and (natp val) (natp count) (tp-char-list-p acc))
            (tp-char-list-p (tp-hex-chars-acc val count acc)))))

(defun format-traceparent-bytes (trace-hi trace-lo span-id flags)
  "Format canonical 55-byte W3C Trace Context Level 1 `traceparent` string from
`(trace-hi, trace-lo, span-id, flags)`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (and (natp trace-hi) (< trace-hi (tp-u64-limit))
               (natp trace-lo) (< trace-lo (tp-u64-limit))))
     (list :err :invalid-trace-id))
    ((and (equal trace-hi 0) (equal trace-lo 0))
     (list :err :zero-trace-id))
    ((not (and (posp span-id) (< span-id (tp-u64-limit))))
     (list :err :invalid-span-id))
    ((not (and (natp flags) (< flags 256)))
     (list :err :invalid-flags))
    (t
     (let* ((c1 (tp-hex-chars-acc flags 2 nil))
            (c2 (cons #\- c1))
            (c3 (tp-hex-chars-acc span-id 16 c2))
            (c4 (cons #\- c3))
            (c5 (tp-hex-chars-acc trace-lo 16 c4))
            (c6 (tp-hex-chars-acc trace-hi 16 c5))
            (c7 (cons #\- c6))
            (c8 (cons #\0 (cons #\0 c7))))
       (list :ok (coerce c8 'string))))))

;;; 4. Atomic Redaction With Sticky Capacity Refusal --------------------------

(defun tp-kv-alist-p (xs)
  (declare (xargs :guard t :verify-guards t))
  (if (atom xs)
      (null xs)
    (and (consp (car xs))
         (stringp (caar xs))
         (stringp (cdar xs))
         (tp-kv-alist-p (cdr xs)))))

(defun tp-key-forbidden-p (key forbidden-keys)
  "Case-insensitive ASCII match against forbidden/secret key list."
  (declare (xargs :guard (and (stringp key) (string-listp forbidden-keys))
                  :verify-guards t))
  (cond
    ((atom forbidden-keys) nil)
    ((tf-string-equal-ci-p key (car forbidden-keys)) t)
    (t (tp-key-forbidden-p key (cdr forbidden-keys)))))

(defun tp-kv-alist-bytes (xs)
  (declare (xargs :guard (tp-kv-alist-p xs) :verify-guards t))
  (if (atom xs)
      0
    (+ (+ (length (caar xs)) (length (cdar xs)))
       (tp-kv-alist-bytes (cdr xs)))))

(defun tp-redact-filter (kv-alist forbidden-keys)
  (declare (xargs :guard (and (tp-kv-alist-p kv-alist) (string-listp forbidden-keys))
                  :verify-guards t))
  (cond
    ((atom kv-alist) nil)
    ((tp-key-forbidden-p (caar kv-alist) forbidden-keys)
     (tp-redact-filter (cdr kv-alist) forbidden-keys))
    (t
     (cons (car kv-alist) (tp-redact-filter (cdr kv-alist) forbidden-keys)))))

(local
 (defthm tp-kv-alist-p-of-tp-redact-filter
   (implies (and (tp-kv-alist-p xs) (string-listp forbidden-keys))
            (tp-kv-alist-p (tp-redact-filter xs forbidden-keys)))))

(defun tp-redact-accumulate (kv-alist forbidden-keys max-bytes used refused-p rev-acc)
  "Sticky-refusal redaction accumulator mirroring `ExportBuffer` / `PreparedOtelRedaction`:
once capacity is refused, refuses permanently and NEVER publishes a partial record."
  (declare (xargs :guard (and (tp-kv-alist-p kv-alist)
                              (string-listp forbidden-keys)
                              (natp max-bytes)
                              (natp used)
                              (booleanp refused-p)
                              (tp-kv-alist-p rev-acc))
                  :verify-guards t))
  (cond
    (refused-p
     (list :err :capacity-refused))
    ((atom kv-alist)
     (list :ok (revappend rev-acc nil)))
    ((tp-key-forbidden-p (caar kv-alist) forbidden-keys)
     (tp-redact-accumulate (cdr kv-alist) forbidden-keys max-bytes used nil rev-acc))
    (t
     (let* ((pair (car kv-alist))
            (sz   (+ (length (car pair)) (length (cdr pair))))
            (next (+ used sz)))
       (if (> next max-bytes)
           (tp-redact-accumulate (cdr kv-alist) forbidden-keys max-bytes used t nil)
         (tp-redact-accumulate (cdr kv-alist) forbidden-keys max-bytes next nil
                               (cons pair rev-acc)))))))

(defun redact-record-atomic (kv-alist forbidden-keys max-bytes)
  "Drop all forbidden keys (case-insensitive ASCII) and atomically refuse with
`(:err :capacity-refused)` if retained bytes exceed `max-bytes` (never publishing
partial records)."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (tp-kv-alist-p kv-alist))        (list :err :invalid-record))
    ((not (string-listp forbidden-keys))   (list :err :invalid-forbidden-keys))
    ((not (natp max-bytes))                (list :err :invalid-max-bytes))
    (t (tp-redact-accumulate kv-alist forbidden-keys max-bytes 0 nil nil))))

;;; 5. Lossless `LatencyUnit` Exact Scaling -----------------------------------

(defun tp-latency-unit-p (unit)
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal unit '(:ns :us :ms :s)) t nil))

(defun tp-latency-unit-scale (unit)
  (declare (xargs :guard (tp-latency-unit-p unit) :verify-guards t))
  (cond
    ((eq unit :ns) 1)
    ((eq unit :us) 1000)
    ((eq unit :ms) 1000000)
    ((eq unit :s)  1000000000)
    (t             1)))

(defun metric-latency-exact (nanos unit)
  "Convert exact nanoseconds to `unit` in `(:ns :us :ms :s)` without rounding.
Returns `(:ok quotient)` iff `nanos mod scale == 0`, else `(:err :precision-loss)`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (natp nanos))              (list :err :invalid-nanos))
    ((not (tp-latency-unit-p unit))  (list :err :invalid-unit))
    (t
     (let ((scale (tp-latency-unit-scale unit)))
       (if (equal (mod nanos scale) 0)
           (list :ok (floor nanos scale))
         (list :err :precision-loss))))))

;;; 6. Bounded Metric Descriptor & Series Cardinality Admission ---------------

(defun tp-metric-kind-p (kind)
  "All 9 synchronous `NativeInstrumentKind` variants in `crates/effect_otel`."
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal kind '(:counter-u64 :counter-f64
                           :up-down-i64 :up-down-f64
                           :gauge-i64 :gauge-u64 :gauge-f64
                           :histogram-u64 :histogram-f64))
      t
    nil))

(local
 (defthm symbolp-when-tp-metric-kind-p
   (implies (tp-metric-kind-p kind)
            (symbolp kind))))

(local (in-theory (disable tp-metric-kind-p)))

(defun tp-series-list-p (xs)
  (declare (xargs :guard t :verify-guards t))
  (if (atom xs)
      (null xs)
    (and (tp-kv-alist-p (car xs))
         (tp-series-list-p (cdr xs)))))

(local
 (defthm tp-kv-alist-p-of-revappend
   (implies (and (tp-kv-alist-p a) (tp-kv-alist-p b))
            (tp-kv-alist-p (revappend a b)))))

(local
 (defthm true-listp-when-tp-series-list-p
   (implies (tp-series-list-p xs)
            (true-listp xs))))

(defun tp-metric-entry-p (e)
  "4-tuple `(name kind unit series-list)`."
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp e)
       (equal (len e) 4)
       (stringp (nth 0 e))
       (> (length (nth 0 e)) 0)
       (tp-metric-kind-p (nth 1 e))
       (stringp (nth 2 e))
       (tp-series-list-p (nth 3 e))))

(defun tp-metric-registry-p (reg)
  (declare (xargs :guard t :verify-guards t))
  (if (atom reg)
      (null reg)
    (and (tp-metric-entry-p (car reg))
         (tp-metric-registry-p (cdr reg)))))

(defun tp-metric-lookup (name reg)
  (declare (xargs :guard (and (stringp name) (tp-metric-registry-p reg))
                  :verify-guards t))
  (cond
    ((atom reg) nil)
    ((equal (nth 0 (car reg)) name) (car reg))
    (t (tp-metric-lookup name (cdr reg)))))

(local
 (defthm tp-metric-entry-p-of-lookup
   (implies (and (stringp name) (tp-metric-registry-p reg) (tp-metric-lookup name reg))
            (and (tp-metric-entry-p (tp-metric-lookup name reg))
                 (true-listp (tp-metric-lookup name reg))
                 (tp-series-list-p (cadddr (tp-metric-lookup name reg)))))))

(defun tp-metric-update-series (name new-series reg)
  (declare (xargs :guard (and (stringp name)
                              (tp-series-list-p new-series)
                              (tp-metric-registry-p reg))
                  :verify-guards t))
  (cond
    ((atom reg) nil)
    ((equal (nth 0 (car reg)) name)
     (cons (list (nth 0 (car reg))
                 (nth 1 (car reg))
                 (nth 2 (car reg))
                 new-series)
           (cdr reg)))
    (t
     (cons (car reg) (tp-metric-update-series name new-series (cdr reg))))))

(local
 (defthm tp-metric-registry-p-of-update-series
   (implies (and (stringp name)
                 (tp-series-list-p new-series)
                 (tp-metric-registry-p reg))
            (tp-metric-registry-p (tp-metric-update-series name new-series reg)))))

(defun metric-admit-descriptor-series (registry name kind unit labels max-desc max-series)
  "Admit `(name, kind, unit, labels)` into bounded metric `registry`.
Rejects invalid definitions, conflicting `(kind, unit)` reuse on an existing name,
and descriptor or per-descriptor series cardinality overflow."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (tp-metric-registry-p registry))
     (list :err :invalid-registry))
    ((not (and (stringp name) (> (length name) 0)
               (tp-metric-kind-p kind)
               (stringp unit)
               (tp-kv-alist-p labels)))
     (list :err :invalid-definition))
    ((not (and (posp max-desc) (posp max-series)))
     (list :err :invalid-capacity))
    (t
     (let ((entry (tp-metric-lookup name registry)))
       (if entry
           (let ((reg-kind   (nth 1 entry))
                 (reg-unit   (nth 2 entry))
                 (reg-series (nth 3 entry)))
             (cond
               ((or (not (eq reg-kind kind))
                    (not (equal reg-unit unit)))
                (list :err :conflicting-definition))
               ((member-equal labels reg-series)
                (list :ok registry))
               ((>= (len reg-series) max-series)
                (list :err :series-capacity-reached))
               (t
                (list :ok (tp-metric-update-series
                           name (cons labels reg-series) registry)))))
         (if (>= (len registry) max-desc)
             (list :err :descriptor-capacity-reached)
           (list :ok (cons (list name kind unit (list labels)) registry))))))))

;;; 6. OTLP/HTTP Endpoint Validation & Canonical Signal Path Resolution -------

(defun tp-otlp-signal-p (sig)
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal sig '(:traces :logs :metrics)) t nil))

(defun tp-otlp-no-ctl-or-space-rec (s idx len)
  (declare (xargs :guard (and (stringp s) (natp idx) (natp len)
                              (<= idx len) (equal len (length s)))
                  :measure (nfix (- (nfix len) (nfix idx)))
                  :verify-guards t))
  (if (mbt (and (stringp s) (natp idx) (natp len)
                (<= idx len) (equal len (length s))))
      (if (>= idx len)
          t
        (let ((code (char-code (char s idx))))
          (if (and (>= code 33) (<= code 126))
              (tp-otlp-no-ctl-or-space-rec s (+ idx 1) len)
            nil)))
    nil))

(defun tp-otlp-no-ctl-or-space-p (s)
  (declare (xargs :guard (stringp s) :verify-guards t))
  (tp-otlp-no-ctl-or-space-rec s 0 (length s)))

(defun tp-otlp-match-at (s sub idx pos slen)
  (declare (xargs :guard (and (stringp s) (stringp sub)
                              (natp idx) (natp pos) (natp slen)
                              (<= pos slen)
                              (equal slen (length sub))
                              (<= (+ idx slen) (length s)))
                  :measure (nfix (- (nfix slen) (nfix pos)))
                  :verify-guards t))
  (if (mbt (and (stringp s) (stringp sub)
                (natp idx) (natp pos) (natp slen)
                (<= pos slen)
                (equal slen (length sub))
                (<= (+ idx slen) (length s))))
      (if (>= pos slen)
          t
        (if (eql (char s (+ idx pos)) (char sub pos))
            (tp-otlp-match-at s sub idx (+ pos 1) slen)
          nil))
    nil))

(defun tp-otlp-has-prefix-p (s prefix)
  (declare (xargs :guard (and (stringp s) (stringp prefix)) :verify-guards t))
  (let ((slen (length s))
        (plen (length prefix)))
    (if (< slen plen)
        nil
      (tp-otlp-match-at s prefix 0 0 plen))))

(defun tp-otlp-has-suffix-p (s suffix)
  (declare (xargs :guard (and (stringp s) (stringp suffix)) :verify-guards t))
  (let ((slen (length s))
        (xlen (length suffix)))
    (if (< slen xlen)
        nil
      (tp-otlp-match-at s suffix (- slen xlen) 0 xlen))))

(defun tp-otlp-trim-right-slash-end (s end)
  (declare (xargs :guard (and (stringp s) (natp end) (<= end (length s)))
                  :measure (nfix end)
                  :verify-guards t))
  (if (mbt (and (stringp s) (natp end) (<= end (length s))))
      (if (or (equal end 0)
              (not (eql (char s (- end 1)) #\/)))
          end
        (tp-otlp-trim-right-slash-end s (- end 1)))
    0))

(local
 (defthm tp-otlp-trim-right-slash-end-bounds
   (implies (and (stringp s) (natp end) (<= end (length s)))
            (and (natp (tp-otlp-trim-right-slash-end s end))
                 (<= (tp-otlp-trim-right-slash-end s end) end)))))

(defun tp-otlp-strip-trailing-slashes (s)
  (declare (xargs :guard (stringp s) :verify-guards t))
  (let ((end (tp-otlp-trim-right-slash-end s (length s))))
    (subseq s 0 end)))

(defun tp-otlp-endpoint-valid-p (endpoint)
  "Fail-closed OTLP/HTTP endpoint validator matching Rust `ValidatedRuntimeConfig`:
- Trimmed string begins with `http://` or `https://`
- Non-empty authority (first character after scheme is not `/`)
- Contains strictly printable non-whitespace ASCII (`33..=126`, zero CR/LF/NUL/spaces)."
  (declare (xargs :guard t :verify-guards t))
  (if (not (stringp endpoint))
      nil
    (let* ((trimmed (tf-trim-string endpoint))
           (len     (length trimmed)))
      (and (tp-otlp-no-ctl-or-space-p trimmed)
           (cond
             ((and (> len 7)
                   (tp-otlp-has-prefix-p trimmed "http://")
                   (not (eql (char trimmed 7) #\/)))
              t)
             ((and (> len 8)
                   (tp-otlp-has-prefix-p trimmed "https://")
                   (not (eql (char trimmed 8) #\/)))
              t)
             (t nil))))))

(defun validate-otlp-exporter-endpoint (exporter-kind endpoint)
  "Validate `(exporter-kind, endpoint)` fail-closed:
- `:otlp` REQUIRES `tp-otlp-endpoint-valid-p`
- `:ring-only`/`:console`/`:json` accept empty endpoint or a valid `http://`/`https://` endpoint."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (tp-exporter-kind-p exporter-kind))
     (list :err :invalid-exporter-kind))
    ((not (stringp endpoint))
     (list :err :invalid-otlp-endpoint))
    (t
     (let ((trimmed (tf-trim-string endpoint)))
       (cond
         ((eq exporter-kind :otlp)
          (if (tp-otlp-endpoint-valid-p endpoint)
              (list :ok (tp-otlp-strip-trailing-slashes trimmed))
            (list :err :invalid-otlp-endpoint)))
         ((equal (length trimmed) 0)
          (list :ok ""))
         ((tp-otlp-endpoint-valid-p endpoint)
          (list :ok (tp-otlp-strip-trailing-slashes trimmed)))
         (t
          (list :err :invalid-otlp-endpoint)))))))

(defun tp-otlp-signal-suffix (sig)
  (declare (xargs :guard (tp-otlp-signal-p sig) :verify-guards t))
  (cond
    ((eq sig :traces)  "/v1/traces")
    ((eq sig :logs)    "/v1/logs")
    ((eq sig :metrics) "/v1/metrics")
    (t "")))

(defun tp-otlp-signal-path (base-endpoint signal)
  "Resolve canonical OTLP/HTTP signal URL (`.../v1/traces`, `.../v1/logs`, `.../v1/metrics`)
without duplicating an already-present signal suffix."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (tp-otlp-signal-p signal))
     (list :err :invalid-otlp-signal))
    ((not (tp-otlp-endpoint-valid-p base-endpoint))
     (list :err :invalid-otlp-endpoint))
    (t
     (let* ((trimmed (tf-trim-string base-endpoint))
            (base    (tp-otlp-strip-trailing-slashes trimmed))
            (suffix  (tp-otlp-signal-suffix signal)))
       (if (tp-otlp-has-suffix-p base suffix)
           (list :ok base)
         (list :ok (concatenate 'string base suffix)))))))
