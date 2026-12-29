;;;; CFFI bindings for `crates/effect_otel` + `crates/effect_tracing`:
;;;; W3C TraceContext spans, attributes, events, `traceparent` formatting,
;;;; trace-correlated structured logging, and async OTel flush onto `EventRing`.

(in-package #:mandrill-ffi)

;; Raw C-ABI Entrypoints (`c_api_data.rs`) ------------------------------------

(def-rt-cfun "mandrill_otel_span_start" %otel-span-start
  ((runtime :pointer) (spec :pointer)
   (out-span-handle :pointer) (out-trace-id-hi :pointer)
   (out-trace-id-lo :pointer) (out-span-id :pointer)))

(def-rt-cfun "mandrill_otel_span_set_attr" %otel-span-set-attr
  ((runtime :pointer) (span-handle :uint64)
   (key-ptr :pointer) (key-len mandrill-usize) (val-ptr :pointer) (val-len mandrill-usize)))

(def-rt-cfun "mandrill_otel_span_add_event" %otel-span-add-event
  ((runtime :pointer) (span-handle :uint64) (name-ptr :pointer) (name-len mandrill-usize)))

(def-rt-cfun "mandrill_otel_span_traceparent" %otel-span-traceparent
  ((runtime :pointer) (span-handle :uint64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_otel_span_end" %otel-span-end
  ((runtime :pointer) (span-handle :uint64) (status-code :int32)))

(def-rt-cfun "mandrill_otel_submit_flush" %otel-submit-flush
  ((runtime :pointer) (op-id :uint64)))

(def-rt-cfun "mandrill_otel_log_emit" %otel-log-emit
  ((runtime :pointer) (level :uint32)
   (target-ptr :pointer) (target-len mandrill-usize)
   (msg-ptr :pointer) (msg-len mandrill-usize)
   (trace-id-hi :uint64) (trace-id-lo :uint64)))

(def-rt-cfun "mandrill_otel_validate_traceparent" %otel-validate-traceparent
  ((raw-ptr :pointer) (raw-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_otel_record_counter" %otel-record-counter
  ((runtime :pointer) (name-ptr :pointer) (name-len mandrill-usize) (delta :uint64)))

(def-rt-cfun "mandrill_otel_record_latency_ms" %otel-record-latency-ms
  ((runtime :pointer) (name-ptr :pointer) (name-len mandrill-usize) (duration-ms :double)))

(def-rt-cfun "mandrill_otel_read_recent_logs" %otel-read-recent-logs
  ((runtime :pointer) (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_otel_configure_tracing" %otel-configure-tracing
  ((runtime :pointer) (filter-ptr :pointer) (filter-len mandrill-usize) (flags :uint32)))

(def-rt-cfun "mandrill_otel_configure_runtime" %otel-configure-runtime
  ((runtime :pointer)
   (service-ptr :pointer) (service-len mandrill-usize)
   (filter-ptr :pointer) (filter-len mandrill-usize)
   (otlp-endpoint-ptr :pointer) (otlp-endpoint-len mandrill-usize)
   (log-routing :uint32)
   (exporter-kind :uint32)
   (shutdown-budget-ms :uint64)
   (batch-queue :uint32)
   (batch-size :uint32)
   (flags :uint32)))

(def-rt-cfun "mandrill_otel_span_set_attr_typed" %otel-span-set-attr-typed
  ((runtime :pointer) (span-handle :uint64)
   (key-ptr :pointer) (key-len mandrill-usize)
   (kind :uint32) (i64-val :int64) (f64-val :double)
   (str-ptr :pointer) (str-len mandrill-usize)))

(def-rt-cfun "mandrill_otel_span_set_status" %otel-span-set-status
  ((runtime :pointer) (span-handle :uint64) (is-error :uint32)
   (msg-ptr :pointer) (msg-len mandrill-usize)))

(def-rt-cfun "mandrill_otel_span_add_link" %otel-span-add-link
  ((runtime :pointer) (span-handle :uint64)
   (linked-tp-ptr :pointer) (linked-tp-len mandrill-usize)))

(def-rt-cfun "mandrill_otel_record_metric_labeled" %otel-record-metric-labeled
  ((runtime :pointer)
   (name-ptr :pointer) (name-len mandrill-usize)
   (kind :uint32) (latency-unit :uint32)
   (i64-val :int64) (f64-val :double)
   (labels-ptr :pointer) (labels-len mandrill-usize)))

(def-rt-cfun "mandrill_otel_export_snapshot" %otel-export-snapshot
  ((runtime :pointer) (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_otel_shutdown_providers" %otel-shutdown-providers
  ((runtime :pointer)))

(def-rt-cfun "mandrill_runtime_inflight_ops" %runtime-inflight-ops
  ((runtime :pointer) (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_otel_filter_allows" %otel-filter-allows
  ((runtime :pointer)
   (target-ptr :pointer) (target-len mandrill-usize)
   (level-code :uint32)
   (out-allowed :pointer)))

(def-rt-cfun "mandrill_otel_read_recent_spans" %otel-read-recent-spans
  ((runtime :pointer) (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_otel_log_structured" %otel-log-structured
  ((runtime :pointer)
   (level-code :uint32)
   (target-ptr :pointer) (target-len mandrill-usize)
   (event-ptr :pointer) (event-len mandrill-usize)
   (msg-ptr :pointer) (msg-len mandrill-usize)
   (trace-id-hi :uint64) (trace-id-lo :uint64)
   (span-id :uint64) (parent-span-id :uint64)))

(def-rt-cfun "mandrill_otel_span_start_child" %otel-span-start-child
  ((runtime :pointer) (spec :pointer) (parent-span-id :uint64)
   (out-span-handle :pointer) (out-trace-id-hi :pointer)
   (out-trace-id-lo :pointer) (out-span-id :pointer)))

;; W3C Trace Context Level 1 §3.2 canonical `traceparent` length (`00-<32 hex>-<16 hex>-<2 hex>` = 55 ASCII bytes).
(defconstant +w3c-traceparent-bytes+ 55)

;; OTel Runtime, Attribute, Metric, Latency-Unit, & Tracing Flag Wire Constants
(defconstant +mandrill-otel-log-routing-native-events+ 0)
(defconstant +mandrill-otel-log-routing-effect-logs-only+ 1)

(defconstant +mandrill-otel-exporter-ring-only+ 0)
(defconstant +mandrill-otel-exporter-console+ 1)
(defconstant +mandrill-otel-exporter-json+ 2)
(defconstant +mandrill-otel-exporter-otlp+ 3)

(defconstant +mandrill-otel-attr-string+ 0)
(defconstant +mandrill-otel-attr-bool+ 1)
(defconstant +mandrill-otel-attr-i64+ 2)
(defconstant +mandrill-otel-attr-f64+ 3)

(defconstant +mandrill-otel-metric-counter-u64+ 0)
(defconstant +mandrill-otel-metric-up-down-i64+ 1)
(defconstant +mandrill-otel-metric-gauge-i64+ 2)
(defconstant +mandrill-otel-metric-gauge-f64+ 3)
(defconstant +mandrill-otel-metric-histogram-f64+ 4)
(defconstant +mandrill-otel-metric-latency-ms+ 5)

(defconstant +mandrill-otel-latency-ns+ 0)
(defconstant +mandrill-otel-latency-us+ 1)
(defconstant +mandrill-otel-latency-ms+ 2)
(defconstant +mandrill-otel-latency-secs+ 3)

(defconstant +mandrill-otel-flag-trace-event-ring+ 1)
(defconstant +mandrill-otel-flag-console-output+ 2)
(defconstant +mandrill-otel-flag-json-format+ 4)
(defconstant +mandrill-otel-flag-flush-before-shutdown+ 8)

;; Authoritative OTel Provider/Batch Defaults (matched 1:1 with ACL2 Domain 14 & Rust `otel.rs`)
(defconstant +default-otel-shutdown-budget-ms+ 5000)
(defconstant +default-otel-batch-queue+ 256)
(defconstant +default-otel-batch-size+ 64)
(defconstant +default-otel-record-bytes+ 16384)
(defconstant +default-otel-max-concurrent-exports+ 1)
(defconstant +default-otel-metric-interval-ms+ 60000)
(defconstant +default-otel-metric-series+ 256)

(defun %write-u32-le (vec pos val)
  (setf (aref vec pos)       (ldb (byte 8 0) val)
        (aref vec (+ pos 1)) (ldb (byte 8 8) val)
        (aref vec (+ pos 2)) (ldb (byte 8 16) val)
        (aref vec (+ pos 3)) (ldb (byte 8 24) val))
  (+ pos 4))

(defun %pack-kv-pairs (pairs)
  "Encode PAIRS (sequence of `(key . val)` or `(key val)`) into Rust's binary-packed
`[count:u32_le]([klen:u32_le][k_utf8][vlen:u32_le][v_utf8])*` octet vector."
  (let ((count (length pairs)))
    (when (zerop count)
      (return-from %pack-kv-pairs #()))
    (let ((encoded nil)
          (total-bytes 4))
      (map nil
           (lambda (entry)
             (let* ((k-str (car entry))
                    (v-str (if (consp (cdr entry)) (second entry) (cdr entry)))
                    (kb (babel:string-to-octets (or k-str "") :encoding :utf-8))
                    (vb (babel:string-to-octets (or v-str "") :encoding :utf-8)))
               (incf total-bytes (+ 4 (length kb) 4 (length vb)))
               (push (cons kb vb) encoded)))
           pairs)
      (let ((out (make-array total-bytes :element-type '(unsigned-byte 8)))
            (pos 0))
        (setf pos (%write-u32-le out pos count))
        (dolist (pair (nreverse encoded))
          (let ((kb (car pair))
                (vb (cdr pair)))
            (setf pos (%write-u32-le out pos (length kb)))
            (replace out kb :start1 pos)
            (incf pos (length kb))
            (setf pos (%write-u32-le out pos (length vb)))
            (replace out vb :start1 pos)
            (incf pos (length vb))))
        out))))

(defun %otel-log-routing-wire (val)
  (if (integerp val)
      val
      (ecase val
        (:native-events-as-logs +mandrill-otel-log-routing-native-events+)
        (:effect-logs-only      +mandrill-otel-log-routing-effect-logs-only+))))

(defun %otel-exporter-kind-wire (val)
  (if (integerp val)
      val
      (ecase val
        (:ring-only +mandrill-otel-exporter-ring-only+)
        (:console   +mandrill-otel-exporter-console+)
        (:json      +mandrill-otel-exporter-json+)
        (:otlp      +mandrill-otel-exporter-otlp+))))

(defun %otel-attr-kind-wire (val)
  (if (integerp val)
      val
      (ecase val
        (:string +mandrill-otel-attr-string+)
        (:bool   +mandrill-otel-attr-bool+)
        (:i64    +mandrill-otel-attr-i64+)
        (:f64    +mandrill-otel-attr-f64+))))

(defun %otel-metric-kind-wire (val)
  (if (integerp val)
      val
      (ecase val
        (:counter-u64   +mandrill-otel-metric-counter-u64+)
        (:up-down-i64   +mandrill-otel-metric-up-down-i64+)
        (:gauge-i64     +mandrill-otel-metric-gauge-i64+)
        (:gauge-f64     +mandrill-otel-metric-gauge-f64+)
        (:histogram-f64 +mandrill-otel-metric-histogram-f64+)
        (:latency-ms    +mandrill-otel-metric-latency-ms+))))

(defun %otel-latency-unit-wire (val)
  (if (integerp val)
      val
      (ecase val
        (:ns +mandrill-otel-latency-ns+)
        (:us +mandrill-otel-latency-us+)
        (:ms +mandrill-otel-latency-ms+)
        (:s  +mandrill-otel-latency-secs+))))

;; Public High-Level Wrappers -------------------------------------------------

(defun otel-span-start (runtime name
                        &key (traceparent "")
                             (span-kind +mandrill-otel-span-internal+)
                             (log-level +mandrill-otel-log-info+))
  (with-foreign-slices ((n-ptr n-len name) (tp-ptr tp-len (or traceparent "")))
    (cffi:with-foreign-objects ((spec '(:struct mandrill-otel-span-spec))
                                (out-handle :uint64) (out-hi :uint64)
                                (out-lo :uint64) (out-span :uint64))
      (set-foreign-slots! spec mandrill-otel-span-spec
        (:slice name n-ptr n-len) (:slice traceparent tp-ptr tp-len)
        (span-kind span-kind) (log-level log-level))
      (setf (cffi:mem-ref out-handle :uint64) 0 (cffi:mem-ref out-hi :uint64) 0
            (cffi:mem-ref out-lo :uint64) 0     (cffi:mem-ref out-span :uint64) 0)
      (let ((status (%otel-span-start runtime spec out-handle out-hi out-lo out-span)))
        (if (= status +mandrill-status-ok+)
            (values status
                    (cffi:mem-ref out-handle :uint64) (cffi:mem-ref out-hi :uint64)
                    (cffi:mem-ref out-lo :uint64)     (cffi:mem-ref out-span :uint64))
            (values status 0 0 0 0))))))

(defun otel-span-set-attr (runtime span-handle key value)
  (with-foreign-slices ((k-ptr k-len key) (v-ptr v-len value))
    (%otel-span-set-attr runtime span-handle k-ptr k-len v-ptr v-len)))

(defun otel-span-set-attr-typed (runtime span-handle key kind
                                 &key (i64-val 0) (f64-val 0.0d0) (str-val ""))
  "Attach a typed attribute (`kind`: 0=string, 1=bool, 2=i64, 3=f64) to live span SPAN-HANDLE."
  (let ((kind-code (%otel-attr-kind-wire kind)))
    (with-foreign-slices ((k-ptr k-len key) (s-ptr s-len (or str-val "")))
      (%otel-span-set-attr-typed
       runtime span-handle k-ptr k-len kind-code
       i64-val (coerce f64-val 'double-float) s-ptr s-len))))

(defun otel-span-set-status (runtime span-handle is-error &optional (message ""))
  "Set OpenTelemetry status on live span SPAN-HANDLE (`is-error` non-nil/non-zero = Error)."
  (let ((err-flag (if (or (eq is-error t) (and (integerp is-error) (not (zerop is-error)))) 1 0)))
    (with-utf8-foreign-slice (m-ptr m-len (or message ""))
      (%otel-span-set-status runtime span-handle err-flag m-ptr m-len))))

(defun otel-span-add-link (runtime span-handle linked-traceparent)
  "Attach a W3C Trace Context Level 1 `traceparent` link to live span SPAN-HANDLE."
  (with-utf8-foreign-slice (tp-ptr tp-len (or linked-traceparent ""))
    (%otel-span-add-link runtime span-handle tp-ptr tp-len)))

(defun otel-span-add-event (runtime span-handle name)
  (with-utf8-foreign-slice (n-ptr n-len name)
    (%otel-span-add-event runtime span-handle n-ptr n-len)))

(defun otel-span-traceparent (runtime span-handle &key (capacity 0))
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +w3c-traceparent-bytes+)))
    (call-with-resizable-out-string init-cap
      (lambda (out-ptr out-cap out-len)
        (%otel-span-traceparent runtime span-handle out-ptr out-cap out-len)))))

(defun otel-span-end (runtime span-handle &key (status-code +mandrill-status-ok+))
  (%otel-span-end runtime span-handle status-code))

(defun otel-submit-flush (runtime op-id) (%otel-submit-flush runtime op-id))

(defun otel-log-emit (runtime level target message &key (trace-id-hi 0) (trace-id-lo 0))
  (with-foreign-slices ((t-ptr t-len target) (m-ptr m-len message))
    (%otel-log-emit runtime level t-ptr t-len m-ptr m-len trace-id-hi trace-id-lo)))

(defun otel-validate-traceparent (raw-traceparent &key (capacity 0))
  "Validate W3C Trace Context Level 1 `traceparent` header in Rust; returns `(values status canonical)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +w3c-traceparent-bytes+)))
    (with-utf8-foreign-slice (r-ptr r-len (or raw-traceparent ""))
      (call-with-resizable-out-string init-cap
        (lambda (out-ptr out-cap out-len)
          (%otel-validate-traceparent r-ptr r-len out-ptr out-cap out-len))))))

(defun otel-record-counter (runtime name delta)
  "Increment a named monotonic `OTel` counter by DELTA."
  (with-utf8-foreign-slice (n-ptr n-len name)
    (%otel-record-counter runtime n-ptr n-len delta)))

(defun otel-record-latency-ms (runtime name duration-ms)
  "Observe a latency sample in milliseconds on a named `OTel` explicit-bucket histogram."
  (with-utf8-foreign-slice (n-ptr n-len name)
    (%otel-record-latency-ms runtime n-ptr n-len (coerce duration-ms 'double-float))))

(defun otel-record-metric-labeled (runtime name kind
                                   &key (latency-unit +mandrill-otel-latency-ms+)
                                        (i64-val 0)
                                        (f64-val 0.0d0)
                                        (labels nil))
  "Record a labeled OTel metric sample (`kind`: 0..5, `latency-unit`: 0..3, `labels`: alist of `(k . v)`)."
  (let ((kind-code (%otel-metric-kind-wire kind))
        (unit-code (%otel-latency-unit-wire latency-unit))
        (packed-labels (%pack-kv-pairs labels)))
    (with-utf8-foreign-slice (n-ptr n-len name)
      (with-octets-foreign-slice (l-ptr l-len packed-labels)
        (%otel-record-metric-labeled
         runtime n-ptr n-len kind-code unit-code
         i64-val (coerce f64-val 'double-float)
         l-ptr l-len)))))

(defun otel-read-recent-logs (runtime &key (capacity 0))
  "Read recent correlated diagnostic logs retained in `OtelSubsystemState`'s bounded log ring."
  (call-with-resizable-out-string capacity
    (lambda (out-ptr out-cap out-len)
      (%otel-read-recent-logs runtime out-ptr out-cap out-len))))

(defun otel-configure-tracing (runtime filter-directives
                               &key (trace-event-ring nil)
                                    (console-output nil)
                                    (json-format nil))
  "Dynamically reload Rust per-crate tracing directives (e.g.
\"effect_server=debug,effect_sql=trace,mandrill_runtime=debug\") and flags
(`flags` bit 0 `trace_event_ring`, bit 1 `console_output`, bit 2 `json_format`)."
  (let ((flags (logior (if trace-event-ring +mandrill-otel-flag-trace-event-ring+ 0)
                       (if console-output   +mandrill-otel-flag-console-output+ 0)
                       (if json-format      +mandrill-otel-flag-json-format+ 0))))
    (with-utf8-foreign-slice (f-ptr f-len (or filter-directives ""))
      (%otel-configure-tracing runtime f-ptr f-len flags))))

(defun otel-configure-runtime (runtime
                               &key (service-name "mandrill")
                                    (filter-directives "")
                                    (otlp-endpoint "")
                                    (log-routing +mandrill-otel-log-routing-native-events+)
                                    (exporter-kind +mandrill-otel-exporter-ring-only+)
                                    (shutdown-budget-ms +default-otel-shutdown-budget-ms+)
                                    (batch-queue +default-otel-batch-queue+)
                                    (batch-size +default-otel-batch-size+)
                                    (trace-event-ring nil)
                                    (console-output nil)
                                    (json-format nil)
                                    (flush-before-shutdown t)
                                    (flags nil))
  "Configure Rust `effect_otel` + `effect_tracing` providers, exporter, log routing,
batch limits, shutdown budget, and tracing flags."
  (let ((lr-code (%otel-log-routing-wire log-routing))
        (ex-code (%otel-exporter-kind-wire exporter-kind))
        (eff-flags (or flags
                       (logior (if trace-event-ring      +mandrill-otel-flag-trace-event-ring+ 0)
                               (if console-output        +mandrill-otel-flag-console-output+ 0)
                               (if json-format           +mandrill-otel-flag-json-format+ 0)
                               (if flush-before-shutdown +mandrill-otel-flag-flush-before-shutdown+ 0)))))
    (with-foreign-slices ((s-ptr s-len (or service-name ""))
                          (f-ptr f-len (or filter-directives ""))
                          (e-ptr e-len (or otlp-endpoint "")))
      (%otel-configure-runtime runtime
                               s-ptr s-len f-ptr f-len e-ptr e-len
                               lr-code ex-code shutdown-budget-ms
                               batch-queue batch-size eff-flags))))

(defun otel-export-snapshot (runtime &key (capacity 0))
  "Read the latest exported telemetry snapshot (spans/metrics/logs) via two-phase sizing."
  (call-with-resizable-out-string capacity
    (lambda (out-ptr out-cap out-len)
      (%otel-export-snapshot runtime out-ptr out-cap out-len))))

(defun otel-shutdown-providers (runtime)
  "Flush and shut down Rust OTel providers in deterministic `Logs -> Traces -> Metrics` order."
  (%otel-shutdown-providers runtime))

(defun runtime-inflight-ops (runtime &key (capacity 0))
  "Read a TSV snapshot of currently in-flight Rust `EventRing` operations."
  (call-with-resizable-out-string capacity
    (lambda (out-ptr out-cap out-len)
      (%runtime-inflight-ops runtime out-ptr out-cap out-len))))

(defun otel-filter-allows (runtime target level-code)
  "Return T when Rust's live tracing filter admits TARGET at LEVEL-CODE, NIL otherwise."
  (when (or (null runtime) (cffi:null-pointer-p runtime))
    (return-from otel-filter-allows nil))
  (with-utf8-foreign-slice (t-ptr t-len (or target ""))
    (cffi:with-foreign-object (out-allowed :uint32)
      (setf (cffi:mem-ref out-allowed :uint32) 0)
      (let ((status (%otel-filter-allows runtime t-ptr t-len level-code out-allowed)))
        (and (= status +mandrill-status-ok+)
             (not (zerop (cffi:mem-ref out-allowed :uint32))))))))

(defun otel-read-recent-spans (runtime &key (capacity 0))
  "Read recent structured spans retained in `OtelSubsystemState`'s bounded span ring."
  (call-with-resizable-out-string capacity
    (lambda (out-ptr out-cap out-len)
      (%otel-read-recent-spans runtime out-ptr out-cap out-len))))

(defun otel-log-structured (runtime level-code target event-name message
                            &key (trace-id-hi 0) (trace-id-lo 0)
                                 (span-id 0) (parent-span-id 0))
  "Emit a structured log record with explicit event name and full W3C trace/span/parent IDs."
  (with-foreign-slices ((t-ptr t-len (or target ""))
                        (e-ptr e-len (or event-name ""))
                        (m-ptr m-len (or message "")))
    (%otel-log-structured runtime level-code
                          t-ptr t-len e-ptr e-len m-ptr m-len
                          trace-id-hi trace-id-lo span-id parent-span-id)))

(defun otel-span-start-child (runtime name
                              &key (traceparent "")
                                   (parent-span-id 0)
                                   (span-kind +mandrill-otel-span-internal+)
                                   (log-level +mandrill-otel-log-info+))
  "Start a child span explicitly linked to PARENT-SPAN-ID. Returns `(values span-handle hi lo sid)`."
  (with-foreign-slices ((n-ptr n-len name) (tp-ptr tp-len (or traceparent "")))
    (cffi:with-foreign-objects ((spec '(:struct mandrill-otel-span-spec))
                                (out-handle :uint64) (out-hi :uint64)
                                (out-lo :uint64) (out-span :uint64))
      (set-foreign-slots! spec mandrill-otel-span-spec
        (:slice name n-ptr n-len) (:slice traceparent tp-ptr tp-len)
        (span-kind span-kind) (log-level log-level))
      (setf (cffi:mem-ref out-handle :uint64) 0 (cffi:mem-ref out-hi :uint64) 0
            (cffi:mem-ref out-lo :uint64) 0     (cffi:mem-ref out-span :uint64) 0)
      (let ((status (%otel-span-start-child
                     runtime spec parent-span-id out-handle out-hi out-lo out-span)))
        (unless (= status +mandrill-status-ok+)
          (error "mandrill_otel_span_start_child failed for ~S (status=~D)" name status))
        (values (cffi:mem-ref out-handle :uint64)
                (cffi:mem-ref out-hi :uint64)
                (cffi:mem-ref out-lo :uint64)
                (cffi:mem-ref out-span :uint64))))))
