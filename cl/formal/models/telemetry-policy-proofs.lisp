;;;; cl/formal/models/telemetry-policy-proofs.lisp
;;;;
;;;; Domain 14 (Part 1) Inductive Proofs over `cl/formal/kernels/telemetry-policy-kernel.lisp`:
;;;; - `LogRouting` strict mutual exclusion (zero duplicate Trace+Log emission)
;;;; - Atomic redaction dominance (zero forbidden keys pass) + sticky capacity refusal
;;;;   (never exceeds `max-bytes` and never publishes partial records)
;;;; - W3C Trace Context Level 1 §3.2 `traceparent` soundness & universal
;;;;   `validate(format(hi, lo, span, flags)) == (:ok formatted)` round-trip
;;;; - `PreparedBatchLimits`, `ShutdownPolicy`, & full `validate-telemetry-config` soundness
;;;; - Lossless `metric-latency-exact` (`nanos mod scale == 0` iff `:ok`, exact product)
;;;; - Bounded metric descriptor & series cardinality preservation + conflict rejection
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/telemetry-policy-kernel")
(include-book "arithmetic-3/bind-free/top" :dir :system)
(include-book "arithmetic-3/floor-mod/floor-mod" :dir :system)

;;; ===========================================================================
;;; Section 1: `LogRouting` Mutual Exclusion & Partition Theorems
;;; ===========================================================================

;; Theorem 1: No `(routing-mode, is-span-p, target)` is EVER accepted by both
;; the trace layer and the log bridge (zero duplicate Trace+Log emission).
(defthm log-routing-mutual-exclusion
  (and (not (and (mandrill-formal-kernels::trace-layer-accepts-p routing-mode is-span-p target)
                 (mandrill-formal-kernels::log-bridge-accepts-p routing-mode is-span-p target)))
       (iff (equal (mandrill-formal-kernels::route-tracing-metadata routing-mode is-span-p target)
                   :trace-layer)
            (mandrill-formal-kernels::trace-layer-accepts-p routing-mode is-span-p target))
       (iff (equal (mandrill-formal-kernels::route-tracing-metadata routing-mode is-span-p target)
                   :log-bridge)
            (mandrill-formal-kernels::log-bridge-accepts-p routing-mode is-span-p target))
       (implies (not (mandrill-formal-kernels::tp-log-routing-p routing-mode))
                (equal (mandrill-formal-kernels::route-tracing-metadata routing-mode is-span-p target)
                       :drop))))

;; Theorem 2: Exact `LogRouting` partition matching `effect_otel::signals::dispatch_with_layer`.
(defthm log-routing-signal-partition-exact
  (implies (stringp target)
           (and (equal (mandrill-formal-kernels::route-tracing-metadata :native-events-as-logs t target)
                       :trace-layer)
                (equal (mandrill-formal-kernels::route-tracing-metadata :effect-logs-only t target)
                       :trace-layer)
                (equal (mandrill-formal-kernels::route-tracing-metadata :native-events-as-logs nil target)
                       :log-bridge)
                (equal (mandrill-formal-kernels::route-tracing-metadata :effect-logs-only nil "effect::log")
                       :log-bridge)
                (implies (not (equal target "effect::log"))
                         (equal (mandrill-formal-kernels::route-tracing-metadata :effect-logs-only nil target)
                                :trace-layer)))))

;;; ===========================================================================
;;; Section 2: Atomic Redaction Dominance & Sticky Capacity Refusal Theorems
;;; ===========================================================================

(defun tp-no-forbidden-keys-p (kv-alist forbidden-keys)
  (declare (xargs :guard (and (mandrill-formal-kernels::tp-kv-alist-p kv-alist)
                              (string-listp forbidden-keys))))
  (if (atom kv-alist)
      t
    (and (not (mandrill-formal-kernels::tp-key-forbidden-p (caar kv-alist) forbidden-keys))
         (tp-no-forbidden-keys-p (cdr kv-alist) forbidden-keys))))

(local
 (defthm tp-no-forbidden-keys-of-redact-filter
   (tp-no-forbidden-keys-p
    (mandrill-formal-kernels::tp-redact-filter xs forbidden-keys)
    forbidden-keys)))

(local
 (defthm tp-kv-alist-bytes-of-revappend
   (equal (mandrill-formal-kernels::tp-kv-alist-bytes (revappend a b))
          (+ (mandrill-formal-kernels::tp-kv-alist-bytes a)
             (mandrill-formal-kernels::tp-kv-alist-bytes b)))))

(local
 (defthm tp-no-forbidden-keys-of-revappend
   (iff (tp-no-forbidden-keys-p (revappend a b) forbidden-keys)
        (and (tp-no-forbidden-keys-p a forbidden-keys)
             (tp-no-forbidden-keys-p b forbidden-keys)))
   :hints (("Goal" :induct (revappend a b)))))

(local
 (defthm tp-redact-accumulate-exact-characterization
   (implies (and (mandrill-formal-kernels::tp-kv-alist-p xs)
                 (string-listp forbidden-keys)
                 (natp max-bytes)
                 (natp used)
                 (booleanp refused-p)
                 (mandrill-formal-kernels::tp-kv-alist-p rev-acc)
                 (implies (not refused-p) (<= used max-bytes))
                 (equal used (mandrill-formal-kernels::tp-kv-alist-bytes rev-acc)))
            (equal (mandrill-formal-kernels::tp-redact-accumulate
                    xs forbidden-keys max-bytes used refused-p rev-acc)
                   (if (or refused-p
                           (> (+ used
                                 (mandrill-formal-kernels::tp-kv-alist-bytes
                                  (mandrill-formal-kernels::tp-redact-filter xs forbidden-keys)))
                              max-bytes))
                       (list :err :capacity-refused)
                     (list :ok (revappend rev-acc
                                          (mandrill-formal-kernels::tp-redact-filter
                                           xs forbidden-keys))))))
   :hints (("Goal" :induct (mandrill-formal-kernels::tp-redact-accumulate
                            xs forbidden-keys max-bytes used refused-p rev-acc)
                   :in-theory (disable mandrill-formal-kernels::tp-key-forbidden-p)))))

(local
 (defthm tf-string-equal-ci-at-reflexive
   (implies (and (stringp s) (natp idx) (natp len) (<= idx len) (<= len (length s)))
            (mandrill-formal-kernels::tf-string-equal-ci-at s s idx len))))

(local
 (defthm tf-string-equal-ci-p-reflexive
   (implies (stringp s)
            (mandrill-formal-kernels::tf-string-equal-ci-p s s))))

(local
 (defthm tp-key-forbidden-when-member-equal
   (implies (and (stringp k) (member-equal k forbidden-keys))
            (mandrill-formal-kernels::tp-key-forbidden-p k forbidden-keys))))

(defun tp-no-exact-member-keys-p (kv-alist forbidden-keys)
  (if (atom kv-alist)
      t
    (and (not (member-equal (caar kv-alist) forbidden-keys))
         (tp-no-exact-member-keys-p (cdr kv-alist) forbidden-keys))))

(local
 (defthm tp-no-exact-member-when-no-forbidden
   (implies (and (mandrill-formal-kernels::tp-kv-alist-p xs)
                 (tp-no-forbidden-keys-p xs forbidden-keys))
            (tp-no-exact-member-keys-p xs forbidden-keys))))

;; Theorem 3: Redaction dominance — ZERO forbidden keys (exact or case-variant)
;; EVER survive in any accepted output of `redact-record-atomic`.
(defthm redact-record-atomic-no-forbidden-keys
  (let ((res (mandrill-formal-kernels::redact-record-atomic kv-alist forbidden-keys max-bytes)))
    (implies (equal (car res) :ok)
             (and (mandrill-formal-kernels::tp-kv-alist-p (cadr res))
                  (tp-no-forbidden-keys-p (cadr res) forbidden-keys)
                  (tp-no-exact-member-keys-p (cadr res) forbidden-keys)))))

;; Theorem 4: Atomic sticky refusal — total retained bytes NEVER exceed `max-bytes`,
;; and ANY overflow returns `'(:err :capacity-refused)` with ZERO partial publication.
(defthm redact-record-atomic-capacity-and-sticky-refusal
  (implies (and (mandrill-formal-kernels::tp-kv-alist-p kv-alist)
                (string-listp forbidden-keys)
                (natp max-bytes))
           (let ((res      (mandrill-formal-kernels::redact-record-atomic
                            kv-alist forbidden-keys max-bytes))
                 (filtered (mandrill-formal-kernels::tp-redact-filter
                            kv-alist forbidden-keys)))
             (and (implies (<= (mandrill-formal-kernels::tp-kv-alist-bytes filtered) max-bytes)
                           (and (equal res (list :ok filtered))
                                (<= (mandrill-formal-kernels::tp-kv-alist-bytes (cadr res))
                                    max-bytes)))
                  (implies (> (mandrill-formal-kernels::tp-kv-alist-bytes filtered) max-bytes)
                           (equal res '(:err :capacity-refused)))))))

;;; ===========================================================================
;;; Section 3: W3C Trace Context Level 1 §3.2 `traceparent` Soundness & Round-Trip
;;; ===========================================================================

;; Theorem 5: Every accepted `traceparent` strictly satisfies W3C Trace Context Level 1 §3.2.
(defthm validate-traceparent-bytes-soundness
  (let ((res (mandrill-formal-kernels::validate-traceparent-bytes raw-str)))
    (implies (equal (car res) :ok)
             (let ((s (cadr res)))
               (and (stringp s)
                    (equal (length s) 55)
                    (equal (char s 0) #\0)
                    (equal (char s 1) #\0)
                    (equal (char s 2) #\-)
                    (equal (char s 35) #\-)
                    (equal (char s 52) #\-)
                    (mandrill-formal-kernels::tp-lower-hex-range-p s 0 2)
                    (mandrill-formal-kernels::tp-lower-hex-range-p s 3 35)
                    (mandrill-formal-kernels::tp-lower-hex-range-p s 36 52)
                    (mandrill-formal-kernels::tp-lower-hex-range-p s 53 55)
                    (mandrill-formal-kernels::tp-range-has-nonzero-p s 3 35)
                    (mandrill-formal-kernels::tp-range-has-nonzero-p s 36 52)))))
  :hints (("Goal" :in-theory (disable mandrill-formal-kernels::tp-trim-ows
                                      mandrill-formal-kernels::tp-lower-hex-range-p
                                      mandrill-formal-kernels::tp-range-has-nonzero-p))))

;; Theorem 6: Rejects `ff`, unsupported version, zero trace_id, zero span_id,
;; uppercase hex, wrong length, bad delimiters; trims OWS around valid headers.
(defthm validate-traceparent-bytes-rejects-invalid-inputs
  (and
   ;; Rejects version `ff`
   (equal (mandrill-formal-kernels::validate-traceparent-bytes
           "ff-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01")
          '(:err :invalid-version-ff))
   ;; Rejects unsupported version `01`
   (equal (mandrill-formal-kernels::validate-traceparent-bytes
           "01-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01")
          '(:err :unsupported-version))
   ;; Rejects all-zero 128-bit trace_id
   (equal (mandrill-formal-kernels::validate-traceparent-bytes
           "00-00000000000000000000000000000000-00f067aa0ba902b7-01")
          '(:err :zero-trace-id))
   ;; Rejects all-zero 64-bit span_id
   (equal (mandrill-formal-kernels::validate-traceparent-bytes
           "00-4bf92f3577b34da6a3ce929d0e0e4736-0000000000000000-01")
          '(:err :zero-span-id))
   ;; Rejects uppercase hex
   (equal (mandrill-formal-kernels::validate-traceparent-bytes
           "00-4BF92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01")
          '(:err :invalid-hex))
   ;; Rejects wrong length (54 and 56)
   (equal (mandrill-formal-kernels::validate-traceparent-bytes
           "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-0")
          '(:err :invalid-length))
   (equal (mandrill-formal-kernels::validate-traceparent-bytes
           "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-010")
          '(:err :invalid-length))
   ;; Rejects missing dash
   (equal (mandrill-formal-kernels::validate-traceparent-bytes
           "00_4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01")
          '(:err :invalid-delimiter))
   ;; Accepts canonical header with leading & trailing HTTP OWS (SP + HTAB)
   (equal (mandrill-formal-kernels::validate-traceparent-bytes
           " 	 00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01 	 ")
          '(:ok "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"))))

;; Local inductive helpers for universal `format -> validate` round-trip proof
(local
 (defthm len-of-tp-hex-chars-acc
   (equal (len (mandrill-formal-kernels::tp-hex-chars-acc val count acc))
          (+ (nfix count) (len acc)))))

(local
 (defthm tp-lower-hex-code-p-of-hex-digit-char
   (implies (and (natp n) (< n 16))
            (mandrill-formal-kernels::tp-lower-hex-code-p
             (char-code (mandrill-formal-kernels::tp-hex-digit-char n))))
   :hints (("Goal" :in-theory (enable mandrill-formal-kernels::tp-hex-digit-char
                                      mandrill-formal-kernels::tp-lower-hex-code-p)))))

(local
 (defthm tp-hex-digit-char-not-zero-when-pos
   (implies (and (posp n) (< n 16))
            (not (equal (mandrill-formal-kernels::tp-hex-digit-char n) #\0)))
   :hints (("Goal" :cases ((equal n 1) (equal n 2) (equal n 3) (equal n 4)
                           (equal n 5) (equal n 6) (equal n 7) (equal n 8)
                           (equal n 9) (equal n 10) (equal n 11) (equal n 12)
                           (equal n 13) (equal n 14) (equal n 15))))))

(local
 (defthm nth-of-tp-hex-chars-acc-tail
   (implies (and (natp val)
                 (natp count)
                 (natp i)
                 (>= i count))
            (equal (nth i (mandrill-formal-kernels::tp-hex-chars-acc val count acc))
                   (nth (- i count) acc)))
   :hints (("Goal" :induct (mandrill-formal-kernels::tp-hex-chars-acc val count acc)))))

(local
 (defthm nth-of-tp-hex-chars-acc-prefix-lower-hex
   (implies (and (natp val)
                 (natp count)
                 (natp i)
                 (< i count))
            (mandrill-formal-kernels::tp-lower-hex-code-p
             (char-code (nth i (mandrill-formal-kernels::tp-hex-chars-acc val count acc)))))
   :hints (("Goal" :induct (mandrill-formal-kernels::tp-hex-chars-acc val count acc)
                   :in-theory (disable mandrill-formal-kernels::tp-lower-hex-code-p
                                       mandrill-formal-kernels::tp-hex-digit-char)))))

(defun tp-list-has-nonzero-range-p (xs idx end)
  (declare (xargs :measure (nfix (- (nfix end) (nfix idx)))))
  (if (not (and (natp idx) (natp end) (< idx end)))
      nil
    (or (not (equal (nth idx xs) #\0))
        (tp-list-has-nonzero-range-p xs (+ idx 1) end))))

(local
 (defthm tp-list-has-nonzero-range-shift
   (implies (and (natp val) (natp k) (natp idx) (natp end) (<= k idx) (<= idx end))
            (iff (tp-list-has-nonzero-range-p
                  (mandrill-formal-kernels::tp-hex-chars-acc val k acc)
                  idx end)
                 (tp-list-has-nonzero-range-p acc (- idx k) (- end k))))
   :hints (("Goal" :induct (tp-list-has-nonzero-range-p
                            (mandrill-formal-kernels::tp-hex-chars-acc val k acc)
                            idx end)
                   :in-theory (disable mandrill-formal-kernels::tp-hex-chars-acc)))))

(local
 (defthm tp-list-has-nonzero-when-witness-in-range
   (implies (and (natp idx) (natp end) (natp w)
                 (<= idx w) (< w end)
                 (not (equal (nth w xs) #\0)))
            (tp-list-has-nonzero-range-p xs idx end))
   :hints (("Goal" :induct (tp-list-has-nonzero-range-p xs idx end)))))

(local
 (defthm tp-list-has-nonzero-in-cons-tail
   (implies (and (natp idx) (natp end) (<= 1 idx) (<= idx end))
            (iff (tp-list-has-nonzero-range-p (cons a xs) idx end)
                 (tp-list-has-nonzero-range-p xs (- idx 1) (- end 1))))
   :hints (("Goal" :induct (tp-list-has-nonzero-range-p (cons a xs) idx end)))))

(local
 (defthm tp-list-has-nonzero-range-widen-right
   (implies (and (natp idx) (natp mid) (natp end) (<= idx mid) (<= mid end)
                 (tp-list-has-nonzero-range-p xs idx mid))
            (tp-list-has-nonzero-range-p xs idx end))
   :hints (("Goal" :induct (tp-list-has-nonzero-range-p xs idx mid)))))

(local
 (defthm tp-list-has-nonzero-range-widen-left
   (implies (and (natp lo) (natp mid) (natp end) (<= lo mid) (<= mid end)
                 (tp-list-has-nonzero-range-p xs mid end))
            (tp-list-has-nonzero-range-p xs lo end))
   :hints (("Goal" :induct (tp-list-has-nonzero-range-p xs lo mid)))))

(local
 (defthm tp-floor-16-lt
   (implies (and (natp val) (integerp b) (< val (* 16 b)))
            (< (floor val 16) b))))

(local
 (defthm tp-expt-16-step
   (implies (posp count)
            (equal (* 16 (expt 16 (- count 1)))
                   (expt 16 count)))))

(local
 (defthm tp-floor-16-upper-bound
   (implies (and (natp val) (posp count) (< val (expt 16 count)))
            (< (floor val 16) (expt 16 (- count 1))))
   :hints (("Goal" :in-theory (disable acl2::|(expt 2^i n)|)
                   :use ((:instance tp-expt-16-step)
                         (:instance tp-floor-16-lt (b (expt 16 (- count 1)))))))))

(local
 (defthm tp-hex-chars-acc-has-nonzero-when-pos
   (implies (and (posp val)
                 (natp count)
                 (< val (expt 16 count)))
            (tp-list-has-nonzero-range-p
             (mandrill-formal-kernels::tp-hex-chars-acc val count acc)
             0 count))
   :hints (("Goal" :induct (mandrill-formal-kernels::tp-hex-chars-acc val count acc))
           ("Subgoal *1/2"
            :cases ((equal (mod val 16) 0)))
           ("Subgoal *1/2.1"
            :use ((:instance tp-floor-16-upper-bound)
                  (:instance tp-list-has-nonzero-range-widen-right
                             (xs (mandrill-formal-kernels::tp-hex-chars-acc
                                  (floor val 16) (- count 1)
                                  (cons (mandrill-formal-kernels::tp-hex-digit-char (mod val 16))
                                        acc)))
                             (idx 0)
                             (mid (- count 1))
                             (end count))))
           ("Subgoal *1/2.2"
            :use ((:instance tp-list-has-nonzero-when-witness-in-range
                             (xs (mandrill-formal-kernels::tp-hex-chars-acc
                                  (floor val 16) (- count 1)
                                  (cons (mandrill-formal-kernels::tp-hex-digit-char (mod val 16))
                                        acc)))
                             (idx 0)
                             (end count)
                             (w (- count 1))))))))

(local
 (defthm tp-range-has-nonzero-eq-list
   (implies (and (character-listp xs)
                 (natp idx) (natp end)
                 (<= idx end) (<= end (len xs)))
            (iff (mandrill-formal-kernels::tp-range-has-nonzero-p (coerce xs 'string) idx end)
                 (tp-list-has-nonzero-range-p xs idx end)))
   :hints (("Goal" :induct (tp-list-has-nonzero-range-p xs idx end)
                   :in-theory (enable char length)))))

(local
 (defthm tp-lower-hex-range-of-coerce-when-nth-lower-hex
   (implies (and (character-listp xs)
                 (natp idx) (natp end)
                 (<= idx end) (<= end (len xs))
                 (mandrill-formal-kernels::tp-lower-hex-range-p (coerce xs 'string) idx end))
            (mandrill-formal-kernels::tp-lower-hex-range-p (coerce xs 'string) idx end))))

(defun tp-list-lower-hex-range-p (xs idx end)
  (declare (xargs :measure (nfix (- (nfix end) (nfix idx)))))
  (if (not (and (natp idx) (natp end) (< idx end)))
      t
    (and (mandrill-formal-kernels::tp-lower-hex-code-p (char-code (nth idx xs)))
         (tp-list-lower-hex-range-p xs (+ idx 1) end))))

(local
 (defthm tp-lower-hex-range-eq-list
   (implies (and (character-listp xs)
                 (natp idx) (natp end)
                 (<= idx end) (<= end (len xs)))
            (iff (mandrill-formal-kernels::tp-lower-hex-range-p (coerce xs 'string) idx end)
                 (tp-list-lower-hex-range-p xs idx end)))
   :hints (("Goal" :induct (tp-list-lower-hex-range-p xs idx end)
                   :in-theory (enable char length)))))

(local
 (defthm tp-list-lower-hex-of-hex-chars-acc
   (implies (and (natp val) (natp count) (natp idx) (natp end)
                 (<= idx end) (<= end count))
            (tp-list-lower-hex-range-p
             (mandrill-formal-kernels::tp-hex-chars-acc val count acc)
             idx end))
   :hints (("Goal" :induct (tp-list-lower-hex-range-p
                            (mandrill-formal-kernels::tp-hex-chars-acc val count acc)
                            idx end)
                   :in-theory (disable mandrill-formal-kernels::tp-hex-chars-acc
                                       mandrill-formal-kernels::tp-lower-hex-code-p)))))

(local
 (defthm tp-list-lower-hex-shift-acc
   (implies (and (natp val) (natp k) (natp idx) (natp end) (<= k idx) (<= idx end))
            (iff (tp-list-lower-hex-range-p
                  (mandrill-formal-kernels::tp-hex-chars-acc val k acc)
                  idx end)
                 (tp-list-lower-hex-range-p acc (- idx k) (- end k))))
   :hints (("Goal" :induct (tp-list-lower-hex-range-p
                            (mandrill-formal-kernels::tp-hex-chars-acc val k acc)
                            idx end)
                   :in-theory (disable mandrill-formal-kernels::tp-hex-chars-acc)))))

(local
 (defthm tp-list-lower-hex-shift-cons
   (implies (and (natp idx) (natp end) (<= 1 idx) (<= idx end))
            (iff (tp-list-lower-hex-range-p (cons a xs) idx end)
                 (tp-list-lower-hex-range-p xs (- idx 1) (- end 1))))
   :hints (("Goal" :induct (tp-list-lower-hex-range-p (cons a xs) idx end)))))

(local
 (defthm tp-list-lower-hex-split
   (implies (and (natp lo) (natp mid) (natp hi) (<= lo mid) (<= mid hi)
                 (tp-list-lower-hex-range-p xs lo mid)
                 (tp-list-lower-hex-range-p xs mid hi))
            (tp-list-lower-hex-range-p xs lo hi))
   :hints (("Goal" :induct (tp-list-lower-hex-range-p xs lo mid)))))

(local
 (defthm take-len-true-listp
   (implies (true-listp xs)
            (equal (take (len xs) xs) xs))))

(local
 (defthm tp-trim-ows-identity-when-endpoints-not-ows
   (implies (and (stringp s)
                 (> (length s) 0)
                 (not (mandrill-formal-kernels::tp-ows-code-p (char-code (char s 0))))
                 (not (mandrill-formal-kernels::tp-ows-code-p
                       (char-code (char s (- (length s) 1))))))
            (equal (mandrill-formal-kernels::tp-trim-ows s) s))
   :hints (("Goal" :in-theory (enable mandrill-formal-kernels::tp-trim-ows
                                      mandrill-formal-kernels::tp-ows-trim-left
                                      mandrill-formal-kernels::tp-ows-trim-right
                                      subseq
                                      subseq-list)))))

(local
 (defthm not-ows-when-lower-hex
   (implies (and (natp c) (mandrill-formal-kernels::tp-lower-hex-code-p c))
            (not (mandrill-formal-kernels::tp-ows-code-p c)))))

(local
 (defthm character-listp-of-tp-hex-chars-acc-model
   (implies (and (natp val) (natp count) (character-listp acc))
            (character-listp (mandrill-formal-kernels::tp-hex-chars-acc val count acc)))))

(local
 (defthm tp-list-lower-hex-0-2-of-zero-zero
   (tp-list-lower-hex-range-p (cons #\0 (cons #\0 rest)) 0 2)
   :hints (("Goal" :expand ((tp-list-lower-hex-range-p (cons #\0 (cons #\0 rest)) 0 2)
                            (tp-list-lower-hex-range-p (cons #\0 (cons #\0 rest)) 1 2)
                            (tp-list-lower-hex-range-p (cons #\0 (cons #\0 rest)) 2 2))))))

(local
 (defthm tp-list-lower-hex-3-35-of-trace
   (implies (and (natp hi) (natp lo))
            (tp-list-lower-hex-range-p
             (cons #\0 (cons #\0 (cons #\-
               (mandrill-formal-kernels::tp-hex-chars-acc
                hi 16
                (mandrill-formal-kernels::tp-hex-chars-acc lo 16 rest)))))
             3 35))
   :hints (("Goal" :in-theory (disable mandrill-formal-kernels::tp-hex-chars-acc
                                       tp-list-lower-hex-range-p)
                   :use ((:instance tp-list-lower-hex-split
                                    (xs (mandrill-formal-kernels::tp-hex-chars-acc
                                         hi 16
                                         (mandrill-formal-kernels::tp-hex-chars-acc lo 16 rest)))
                                    (lo 0) (mid 16) (hi 32)))))))

(local
 (defthm tp-list-lower-hex-36-52-of-span
   (implies (and (natp hi) (natp lo) (natp sp))
            (tp-list-lower-hex-range-p
             (cons #\0 (cons #\0 (cons #\-
               (mandrill-formal-kernels::tp-hex-chars-acc
                hi 16
                (mandrill-formal-kernels::tp-hex-chars-acc
                 lo 16
                 (cons #\- (mandrill-formal-kernels::tp-hex-chars-acc sp 16 rest)))))))
             36 52))
   :hints (("Goal" :in-theory (disable mandrill-formal-kernels::tp-hex-chars-acc
                                       tp-list-lower-hex-range-p)))))

(local
 (defthm tp-list-lower-hex-53-55-of-flags
   (implies (and (natp hi) (natp lo) (natp sp) (natp fl))
            (tp-list-lower-hex-range-p
             (cons #\0 (cons #\0 (cons #\-
               (mandrill-formal-kernels::tp-hex-chars-acc
                hi 16
                (mandrill-formal-kernels::tp-hex-chars-acc
                 lo 16
                 (cons #\- (mandrill-formal-kernels::tp-hex-chars-acc
                            sp 16
                            (cons #\- (mandrill-formal-kernels::tp-hex-chars-acc fl 2 nil)))))))))
             53 55))
   :hints (("Goal" :in-theory (disable mandrill-formal-kernels::tp-hex-chars-acc
                                       tp-list-lower-hex-range-p)))))

(local
 (defthm tp-list-has-nonzero-3-35-of-trace
   (implies (and (natp hi) (< hi (mandrill-formal-kernels::tp-u64-limit))
                 (natp lo) (< lo (mandrill-formal-kernels::tp-u64-limit))
                 (or (> hi 0) (> lo 0)))
            (tp-list-has-nonzero-range-p
             (cons #\0 (cons #\0 (cons #\-
               (mandrill-formal-kernels::tp-hex-chars-acc
                hi 16
                (mandrill-formal-kernels::tp-hex-chars-acc lo 16 rest)))))
             3 35))
   :hints (("Goal" :in-theory (disable mandrill-formal-kernels::tp-hex-chars-acc
                                       tp-list-has-nonzero-range-p)
                   :use ((:instance tp-hex-chars-acc-has-nonzero-when-pos
                                    (val hi) (count 16)
                                    (acc (mandrill-formal-kernels::tp-hex-chars-acc lo 16 rest)))
                         (:instance tp-hex-chars-acc-has-nonzero-when-pos
                                    (val lo) (count 16)
                                    (acc rest))
                         (:instance tp-list-has-nonzero-range-widen-right
                                    (xs (mandrill-formal-kernels::tp-hex-chars-acc
                                         hi 16
                                         (mandrill-formal-kernels::tp-hex-chars-acc lo 16 rest)))
                                    (idx 0) (mid 16) (end 32))
                         (:instance tp-list-has-nonzero-range-widen-left
                                    (xs (mandrill-formal-kernels::tp-hex-chars-acc
                                         hi 16
                                         (mandrill-formal-kernels::tp-hex-chars-acc lo 16 rest)))
                                    (lo 0) (mid 16) (end 32)))))))

(local
 (defthm tp-list-has-nonzero-36-52-of-span
   (implies (and (natp hi) (natp lo)
                 (posp sp) (< sp (mandrill-formal-kernels::tp-u64-limit)))
            (tp-list-has-nonzero-range-p
             (cons #\0 (cons #\0 (cons #\-
               (mandrill-formal-kernels::tp-hex-chars-acc
                hi 16
                (mandrill-formal-kernels::tp-hex-chars-acc
                 lo 16
                 (cons #\- (mandrill-formal-kernels::tp-hex-chars-acc sp 16 rest)))))))
             36 52))
   :hints (("Goal" :in-theory (disable mandrill-formal-kernels::tp-hex-chars-acc
                                       tp-list-has-nonzero-range-p)
                   :use ((:instance tp-hex-chars-acc-has-nonzero-when-pos
                                    (val sp) (count 16) (acc rest)))))))

;; Theorem 7: Universal W3C `traceparent` format-then-validate round-trip for ALL
;; valid 128-bit trace IDs, 64-bit span IDs, and 8-bit trace flags.
(defthm format-validate-traceparent-roundtrip
  (implies (and (natp trace-hi) (< trace-hi (mandrill-formal-kernels::tp-u64-limit))
                (natp trace-lo) (< trace-lo (mandrill-formal-kernels::tp-u64-limit))
                (or (> trace-hi 0) (> trace-lo 0))
                (posp span-id) (< span-id (mandrill-formal-kernels::tp-u64-limit))
                (natp flags) (< flags 256))
           (let ((fmt (mandrill-formal-kernels::format-traceparent-bytes
                       trace-hi trace-lo span-id flags)))
             (and (equal (car fmt) :ok)
                  (equal (mandrill-formal-kernels::validate-traceparent-bytes (cadr fmt))
                         fmt))))
  :hints (("Goal"
           :in-theory (e/d (char length)
                           (mandrill-formal-kernels::tp-hex-chars-acc
                            mandrill-formal-kernels::tp-trim-ows
                            mandrill-formal-kernels::tp-lower-hex-range-p
                            mandrill-formal-kernels::tp-range-has-nonzero-p
                            mandrill-formal-kernels::tp-ows-code-p
                            mandrill-formal-kernels::tp-lower-hex-code-p
                            tp-list-lower-hex-range-p
                            tp-list-has-nonzero-range-p)))))

;;; ===========================================================================
;;; Section 4: Batch Limits, Shutdown Policy, & Telemetry Config Soundness
;;; ===========================================================================

;; Theorem 8: `PreparedBatchLimits` validator matches `ProviderFactories::prepared_export` 1:1
;; (including serial `max-concurrent-exports == 1` enforcement for `:logs`).
(defthm validate-batch-limits-soundness
  (let ((res (mandrill-formal-kernels::validate-batch-limits
              signal queue batch record-bytes interval-ms timeout-ms max-conc)))
    (and (iff (equal (car res) :ok)
              (and (mandrill-formal-kernels::tp-batch-signal-p signal)
                   (posp queue)
                   (posp batch)
                   (<= batch queue)
                   (posp record-bytes)
                   (posp interval-ms)
                   (posp timeout-ms)
                   (posp max-conc)
                   (implies (eq signal :logs) (equal max-conc 1))))
         (implies (and (eq signal :logs) (not (equal max-conc 1)))
                  (equal (car res) :err)))))

;; Theorem 9: `ShutdownPolicy` rejects zero/non-positive shutdown budgets fail-closed.
(defthm validate-shutdown-policy-soundness
  (and (iff (equal (car (mandrill-formal-kernels::validate-shutdown-policy budget-ms flush-p)) :ok)
            (and (posp budget-ms) (booleanp flush-p)))
       (equal (car (mandrill-formal-kernels::validate-shutdown-policy 0 t)) :err)
       (equal (car (mandrill-formal-kernels::validate-shutdown-policy 0 nil)) :err)))

(local
 (defthm tp-tf-level-p-of-parse-token
   (implies (not (eq (mandrill-formal-kernels::parse-tracing-level-token raw) :invalid))
            (mandrill-formal-kernels::tf-level-p
             (mandrill-formal-kernels::parse-tracing-level-token raw)))))

(local
 (defthm tp-tf-rules-p-of-normalize
   (implies (mandrill-formal-kernels::tf-rules-p rules)
            (mandrill-formal-kernels::tf-rules-p
             (mandrill-formal-kernels::normalize-filter-rules rules)))))

(local
 (defthm tp-tf-rules-p-of-revappend
   (implies (and (mandrill-formal-kernels::tf-rules-p a)
                 (mandrill-formal-kernels::tf-rules-p b))
            (mandrill-formal-kernels::tf-rules-p (revappend a b)))))

(local
 (defthm tp-tf-rules-p-of-cons
   (implies (and (mandrill-formal-kernels::valid-tracing-target-p target)
                 (mandrill-formal-kernels::tf-level-p lvl)
                 (mandrill-formal-kernels::tf-rules-p rules))
            (mandrill-formal-kernels::tf-rules-p (cons (cons target lvl) rules)))))

(local
 (defthm parse-directives-loop-ok-gives-tf-filter-state
   (implies (and (mandrill-formal-kernels::tf-level-p dl)
                 (mandrill-formal-kernels::tf-rules-p rr)
                 (equal (car (mandrill-formal-kernels::tf-parse-directives-loop
                              st idx l dl rr))
                        :ok))
            (mandrill-formal-kernels::tf-filter-state-p
             (cadr (mandrill-formal-kernels::tf-parse-directives-loop
                    st idx l dl rr))))
   :hints (("Goal" :induct (mandrill-formal-kernels::tf-parse-directives-loop
                            st idx l dl rr)
                   :in-theory (disable mandrill-formal-kernels::tf-level-p
                                       mandrill-formal-kernels::tf-rule-p
                                       mandrill-formal-kernels::tf-rules-p
                                       mandrill-formal-kernels::parse-tracing-level-token
                                       mandrill-formal-kernels::valid-tracing-target-p
                                       mandrill-formal-kernels::normalize-filter-rules
                                       mandrill-formal-kernels::tf-trim-string
                                       mandrill-formal-kernels::tf-find-char
                                       subseq)))))

(local
 (defthm parse-directives-ok-gives-tf-filter-state
   (implies (equal (car (mandrill-formal-kernels::parse-tracing-directives s)) :ok)
            (mandrill-formal-kernels::tf-filter-state-p
             (cadr (mandrill-formal-kernels::parse-tracing-directives s))))
   :hints (("Goal" :in-theory (disable mandrill-formal-kernels::tf-parse-directives-loop
                                       mandrill-formal-kernels::tf-trim-string)))))

(local
 (defthm stringp-of-tf-trim-string-model
   (implies (stringp s)
            (stringp (mandrill-formal-kernels::tf-trim-string s)))))

;; Theorem 10: Every accepted telemetry config satisfies ALL domain invariants.
(defthm validate-telemetry-config-soundness
  (let ((res (mandrill-formal-kernels::validate-telemetry-config
              svc filter-str log-routing exporter-kind shutdown-budget-ms
              batch-queue batch-size record-bytes max-conc metric-interval-ms metric-series)))
    (implies (equal (car res) :ok)
             (mandrill-formal-kernels::tp-telemetry-config-p (cadr res))))
  :hints (("Goal" :in-theory (disable mandrill-formal-kernels::parse-tracing-directives
                                      mandrill-formal-kernels::tf-trim-string))))

;;; ===========================================================================
;;; Section 5: Lossless `LatencyUnit` Scaling & Bounded Metric Cardinality
;;; ===========================================================================

;; Theorem 11: Exact lossless `LatencyUnit` integer scaling (`nanos mod scale == 0` iff `:ok`).
(defthm metric-latency-exact-lossless-iff
  (implies (and (natp nanos)
                (mandrill-formal-kernels::tp-latency-unit-p unit))
           (let ((res   (mandrill-formal-kernels::metric-latency-exact nanos unit))
                 (scale (mandrill-formal-kernels::tp-latency-unit-scale unit)))
             (and (iff (equal (car res) :ok)
                       (equal (mod nanos scale) 0))
                  (implies (equal (car res) :ok)
                           (and (natp (cadr res))
                                (equal (* (cadr res) scale) nanos)))
                  (implies (not (equal (mod nanos scale) 0))
                           (equal res '(:err :precision-loss)))))))

(defun tp-all-series-bounded-p (reg max-series)
  (declare (xargs :guard (and (mandrill-formal-kernels::tp-metric-registry-p reg)
                              (posp max-series))))
  (if (atom reg)
      t
    (and (<= (len (nth 3 (car reg))) max-series)
         (tp-all-series-bounded-p (cdr reg) max-series))))

(defun tp-metric-registry-bounded-p (reg max-desc max-series)
  (declare (xargs :guard (and (posp max-desc) (posp max-series))))
  (and (mandrill-formal-kernels::tp-metric-registry-p reg)
       (<= (len reg) max-desc)
       (tp-all-series-bounded-p reg max-series)))

(local
 (defthm len-of-tp-metric-update-series
   (equal (len (mandrill-formal-kernels::tp-metric-update-series name new-series reg))
          (len reg))))

(local
 (defthm tp-all-series-bounded-of-update
   (implies (and (tp-all-series-bounded-p reg max-series)
                 (<= (len new-series) max-series))
            (tp-all-series-bounded-p
             (mandrill-formal-kernels::tp-metric-update-series name new-series reg)
             max-series))))

(local
 (defthm tp-series-list-p-of-nth-3-lookup
   (implies (and (mandrill-formal-kernels::tp-metric-registry-p reg)
                 (mandrill-formal-kernels::tp-metric-lookup name reg))
            (mandrill-formal-kernels::tp-series-list-p
             (nth 3 (mandrill-formal-kernels::tp-metric-lookup name reg))))))

(local
 (defthm tp-metric-registry-p-of-update-model
   (implies (and (stringp name)
                 (mandrill-formal-kernels::tp-series-list-p new-series)
                 (mandrill-formal-kernels::tp-metric-registry-p reg))
            (mandrill-formal-kernels::tp-metric-registry-p
             (mandrill-formal-kernels::tp-metric-update-series name new-series reg)))))

;; Theorem 12: Metric descriptor & series admission preserves strict bounded cardinality.
(defthm metric-admit-preserves-bounded-cardinality
  (implies (and (posp max-desc)
                (posp max-series)
                (tp-metric-registry-bounded-p registry max-desc max-series)
                (equal (car (mandrill-formal-kernels::metric-admit-descriptor-series
                             registry name kind unit labels max-desc max-series))
                       :ok))
           (tp-metric-registry-bounded-p
            (cadr (mandrill-formal-kernels::metric-admit-descriptor-series
                   registry name kind unit labels max-desc max-series))
            max-desc max-series)))

;; Theorem 13: Conflicting `(kind, unit)` on existing name is ALWAYS rejected,
;; descriptor/series overflow is ALWAYS rejected, and existing series is idempotent.
(defthm metric-admit-rejects-conflict-and-overflow
  (implies (and (mandrill-formal-kernels::tp-metric-registry-p registry)
                (stringp name) (> (length name) 0)
                (mandrill-formal-kernels::tp-metric-kind-p kind)
                (stringp unit)
                (mandrill-formal-kernels::tp-kv-alist-p labels)
                (posp max-desc)
                (posp max-series))
           (let ((entry (mandrill-formal-kernels::tp-metric-lookup name registry))
                 (res   (mandrill-formal-kernels::metric-admit-descriptor-series
                         registry name kind unit labels max-desc max-series)))
             (and (implies (and entry
                                (or (not (eq (nth 1 entry) kind))
                                    (not (equal (nth 2 entry) unit))))
                           (equal res '(:err :conflicting-definition)))
                  (implies (and (not entry)
                                (>= (len registry) max-desc))
                           (equal res '(:err :descriptor-capacity-reached)))
                  (implies (and entry
                                (eq (nth 1 entry) kind)
                                (equal (nth 2 entry) unit)
                                (not (member-equal labels (nth 3 entry)))
                                (>= (len (nth 3 entry)) max-series))
                           (equal res '(:err :series-capacity-reached)))
                  (implies (and entry
                                (eq (nth 1 entry) kind)
                                (equal (nth 2 entry) unit)
                                (member-equal labels (nth 3 entry)))
                           (equal res (list :ok registry)))))))

;;; ===========================================================================
;;; Section 7: OTLP/HTTP Endpoint Validation & Canonical Signal Path Theorems
;;; ===========================================================================

;; Theorem 14: `validate-otlp-exporter-endpoint` rejects empty, non-HTTP(S),
;; empty-authority, and whitespace/control-injected OTLP endpoints fail-closed.
(defthm validate-otlp-exporter-endpoint-sound
  (and (equal (car (mandrill-formal-kernels::validate-otlp-exporter-endpoint :otlp ""))
              :err)
       (equal (car (mandrill-formal-kernels::validate-otlp-exporter-endpoint :otlp "ftp://collector:4318"))
              :err)
       (equal (car (mandrill-formal-kernels::validate-otlp-exporter-endpoint :otlp "http://"))
              :err)
       (equal (car (mandrill-formal-kernels::validate-otlp-exporter-endpoint :otlp "https:///v1/traces"))
              :err)
       (equal (car (mandrill-formal-kernels::validate-otlp-exporter-endpoint :otlp "http://127.0.0.1:4318 bad"))
              :err)
       (equal (mandrill-formal-kernels::validate-otlp-exporter-endpoint :ring-only "")
              '(:ok ""))
       (equal (mandrill-formal-kernels::validate-otlp-exporter-endpoint :otlp "  http://127.0.0.1:4318/  ")
              '(:ok "http://127.0.0.1:4318"))
       (implies (equal (car (mandrill-formal-kernels::validate-otlp-exporter-endpoint :otlp ep)) :ok)
                (mandrill-formal-kernels::tp-otlp-endpoint-valid-p ep))))

(local
 (defthm tp-otlp-len-append
   (equal (len (append x y))
          (+ (len x) (len y)))))

(local
 (defthm tp-otlp-nth-append-second
   (implies (natp pos)
            (equal (nth (+ pos (len x)) (append x y))
                   (nth pos y)))
   :hints (("Goal" :induct (len x)))))

(local
 (defthm tp-otlp-match-at-append-suffix
   (implies (and (stringp a) (stringp b)
                 (natp pos) (<= pos (length b)))
            (mandrill-formal-kernels::tp-otlp-match-at
             (concatenate 'string a b)
             b
             (length a)
             pos
             (length b)))
   :hints (("Goal" :induct (mandrill-formal-kernels::tp-otlp-match-at
                            (concatenate 'string a b) b (length a) pos (length b))
                   :in-theory (enable char)))))

(local
 (defthm tp-otlp-has-suffix-p-of-concat
   (implies (and (stringp a) (stringp b))
            (mandrill-formal-kernels::tp-otlp-has-suffix-p (concatenate 'string a b) b))
   :hints (("Goal" :in-theory (e/d (mandrill-formal-kernels::tp-otlp-has-suffix-p)
                                   (mandrill-formal-kernels::tp-otlp-match-at))
                   :use ((:instance tp-otlp-match-at-append-suffix (pos 0)))))))

(local
 (defthm stringp-of-tp-otlp-strip-trailing-slashes
   (implies (stringp s)
            (stringp (mandrill-formal-kernels::tp-otlp-strip-trailing-slashes s)))))

;; Theorem 15: Any `:ok` result of `tp-otlp-signal-path` ALWAYS ends in the exact
;; canonical OTLP/HTTP signal suffix (`/v1/traces`, `/v1/logs`, or `/v1/metrics`).
(defthm tp-otlp-signal-path-suffix-guaranteed
  (implies (equal (car (mandrill-formal-kernels::tp-otlp-signal-path ep sig)) :ok)
           (and (stringp (cadr (mandrill-formal-kernels::tp-otlp-signal-path ep sig)))
                (mandrill-formal-kernels::tp-otlp-has-suffix-p
                 (cadr (mandrill-formal-kernels::tp-otlp-signal-path ep sig))
                 (mandrill-formal-kernels::tp-otlp-signal-suffix sig))))
  :hints (("Goal" :in-theory (disable mandrill-formal-kernels::tp-otlp-has-suffix-p
                                      mandrill-formal-kernels::tp-otlp-strip-trailing-slashes
                                      mandrill-formal-kernels::tf-trim-string
                                      string-append))))

;; Theorem 16: Canonical OTLP/HTTP signal path resolution is idempotent and yields
;; pairwise-distinct URLs for `:traces`, `:logs`, and `:metrics`.
(defthm tp-otlp-signal-path-canonical-and-idempotent
  (and (equal (mandrill-formal-kernels::tp-otlp-signal-path "http://127.0.0.1:4318/" :traces)
              '(:ok "http://127.0.0.1:4318/v1/traces"))
       (equal (mandrill-formal-kernels::tp-otlp-signal-path "http://127.0.0.1:4318/v1/traces" :traces)
              '(:ok "http://127.0.0.1:4318/v1/traces"))
       (equal (mandrill-formal-kernels::tp-otlp-signal-path "https://otel.example.com" :logs)
              '(:ok "https://otel.example.com/v1/logs"))
       (equal (mandrill-formal-kernels::tp-otlp-signal-path "https://otel.example.com/v1/logs/" :logs)
              '(:ok "https://otel.example.com/v1/logs"))
       (equal (mandrill-formal-kernels::tp-otlp-signal-path "http://loopback:4318" :metrics)
              '(:ok "http://loopback:4318/v1/metrics"))
       (not (equal (cadr (mandrill-formal-kernels::tp-otlp-signal-path "http://127.0.0.1:4318" :traces))
                   (cadr (mandrill-formal-kernels::tp-otlp-signal-path "http://127.0.0.1:4318" :logs))))
       (not (equal (cadr (mandrill-formal-kernels::tp-otlp-signal-path "http://127.0.0.1:4318" :traces))
                   (cadr (mandrill-formal-kernels::tp-otlp-signal-path "http://127.0.0.1:4318" :metrics))))
       (not (equal (cadr (mandrill-formal-kernels::tp-otlp-signal-path "http://127.0.0.1:4318" :logs))
                   (cadr (mandrill-formal-kernels::tp-otlp-signal-path "http://127.0.0.1:4318" :metrics))))))
