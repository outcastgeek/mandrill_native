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

(def-rt-cfun "mandrill_runtime_inflight_ops" %runtime-inflight-ops
  ((runtime :pointer) (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

;; W3C Trace Context Level 1 §3.2 canonical `traceparent` length (`00-<32 hex>-<16 hex>-<2 hex>` = 55 ASCII bytes).
(defconstant +w3c-traceparent-bytes+ 55)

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

(defun otel-read-recent-logs (runtime &key (capacity 0))
  "Read recent correlated diagnostic logs retained in `OtelSubsystemState`'s bounded log ring."
  (call-with-resizable-out-string capacity
    (lambda (out-ptr out-cap out-len)
      (%otel-read-recent-logs runtime out-ptr out-cap out-len))))

(defun otel-configure-tracing (runtime filter-directives &key (trace-event-ring nil))
  "Dynamically reload Rust `tracing_subscriber::EnvFilter` directives (e.g.
\"effect_server=debug,effect_sql=trace,mandrill_runtime=debug\") and optionally enable
`EventRing` enqueue/dequeue tracing (`flags` bit 0)."
  (with-utf8-foreign-slice (f-ptr f-len (or filter-directives ""))
    (%otel-configure-tracing runtime f-ptr f-len (if trace-event-ring 1 0))))

(defun runtime-inflight-ops (runtime &key (capacity 0))
  "Read a TSV snapshot of currently in-flight Rust `EventRing` operations."
  (call-with-resizable-out-string capacity
    (lambda (out-ptr out-cap out-len)
      (%runtime-inflight-ops runtime out-ptr out-cap out-len))))
