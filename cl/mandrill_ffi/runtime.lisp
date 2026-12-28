;;;; Core runtime lifecycle, budget demand, regional `PreparedQueue` event ring,
;;;; memory/shutdown reporting, and shared CFFI marshalling helpers (`libmandrill_runtime`).

(in-package #:mandrill-ffi)

;; Pure-Lisp Value Structs Mirroring Runtime C-ABI Descriptors ----------------

(defstruct budget-config
  (process-bytes 0 :type (unsigned-byte 64))
  (event-ring-capacity 0 :type (unsigned-byte 32))
  (event-ring-producers 0 :type (unsigned-byte 32))
  (event-ring-takers 0 :type (unsigned-byte 32))
  (panic-message-bytes 0 :type (unsigned-byte 32))
  (event-ring-bytes 0 :type (unsigned-byte 64))
  (tokio-workers 0 :type (unsigned-byte 32))
  (tokio-task-admission 0 :type (unsigned-byte 32))
  (tokio-blocking-admission 0 :type (unsigned-byte 32))
  (tokio-timers 0 :type (unsigned-byte 32))
  (tokio-bytes 0 :type (unsigned-byte 64))
  (rayon-workers 0 :type (unsigned-byte 32))
  (rayon-admission 0 :type (unsigned-byte 32))
  (rayon-bytes 0 :type (unsigned-byte 64))
  (server-bytes 0 :type (unsigned-byte 64))
  (html-bytes 0 :type (unsigned-byte 64))
  (cms-bytes 0 :type (unsigned-byte 64))
  (sql-bytes 0 :type (unsigned-byte 64))
  (identity-bytes 0 :type (unsigned-byte 64))
  (web-bytes 0 :type (unsigned-byte 64))
  (otel-bytes 0 :type (unsigned-byte 64))
  (tracing-bytes 0 :type (unsigned-byte 64))
  (error-detail-bytes 0 :type (unsigned-byte 32))
  (diagnostic-capacity 0 :type (unsigned-byte 32)))

(defstruct runtime-policy-config
  (memory-policy +mandrill-memory-policy-bounded-allocation+ :type (unsigned-byte 32))
  (custom-alignment 0 :type (unsigned-byte 64))
  (provider-drain-observers +default-provider-drain-observers+ :type (unsigned-byte 32))
  (event-ring-cleanup-entries +default-event-ring-cleanup-entries+ :type (unsigned-byte 32))
  (run-frames-cancellation-listeners +default-run-frames-cancellation-listeners+ :type (unsigned-byte 32))
  (run-frames-child-groups 0 :type (unsigned-byte 32))
  (panic-message-overflow +mandrill-panic-overflow-utf8-prefix+ :type (unsigned-byte 32))
  (inflight-capacity 0 :type (unsigned-byte 32))
  (teardown-task-abort-ms +default-teardown-task-abort-ms+ :type (unsigned-byte 32))
  (teardown-drain-timeout-ms +default-teardown-drain-timeout-ms+ :type (unsigned-byte 32))
  (diagnostic-overflow +mandrill-diag-overflow-discard-oldest+ :type (unsigned-byte 32))
  (tokio-max-blocking-threads 0 :type (unsigned-byte 32))
  (tokio-worker-stack-bytes 0 :type (unsigned-byte 64))
  (tokio-thread-keep-alive-ms 0 :type (unsigned-byte 32))
  (install-os-signal-cancel 0 :type (unsigned-byte 32))
  (rayon-stack-bytes 0 :type (unsigned-byte 64))
  (rayon-thread-name-prefix "" :type string))

(defstruct demand-report
  (min-process-bytes 0 :type (unsigned-byte 64))
  (min-event-ring-bytes 0 :type (unsigned-byte 64))
  (min-tokio-bytes 0 :type (unsigned-byte 64))
  (min-rayon-bytes 0 :type (unsigned-byte 64))
  (min-total-root-bytes 0 :type (unsigned-byte 64))
  (required-alignment 0 :type (unsigned-byte 64)))

(defstruct runtime-event
  (kind 0 :type (unsigned-byte 32))
  (status 0 :type (signed-byte 32))
  (op-id 0 :type (unsigned-byte 64))
  (resource-id 0 :type (unsigned-byte 64))
  (aux-id 0 :type (unsigned-byte 64))
  (flags 0 :type (unsigned-byte 32))
  (payload-len 0 :type (unsigned-byte 32))
  (payload-ptr nil)
  (trace-id-hi 0 :type (unsigned-byte 64))
  (trace-id-lo 0 :type (unsigned-byte 64)))

(defstruct memory-stats
  (root-committed-bytes 0 :type (unsigned-byte 64))
  (active-payload-bytes 0 :type (unsigned-byte 64))
  (active-backing-bytes 0 :type (unsigned-byte 64))
  (active-allocations 0 :type (unsigned-byte 64))
  (rejected-allocations 0 :type (unsigned-byte 64))
  (program-live-payload-bytes 0 :type (unsigned-byte 64))
  (aws-lc-allocation-calls 0 :type (unsigned-byte 64)))

(defstruct shutdown-report
  (leaked-bytes 0 :type (unsigned-byte 64))
  (unsettled-handles 0 :type (unsigned-byte 64))
  (audited-partitions 0 :type (unsigned-byte 32))
  (status 0 :type (signed-byte 32)))

(defstruct error-detail
  (subsystem 0 :type (unsigned-byte 32))
  (status 0 :type (signed-byte 32))
  (trace-id-hi 0 :type (unsigned-byte 64))
  (trace-id-lo 0 :type (unsigned-byte 64))
  (span-id 0 :type (unsigned-byte 64))
  (message "" :type string))

;; Shared Internal Marshalling Helpers ---------------------------------------

(defun alloc-borrowed-slice! (slice-ptr data)
  "Copy DATA (NIL, UTF-8 string, or octets) into a scratch buffer and populate SLICE-PTR."
  (let ((octets (cond
                  ((null data) nil)
                  ((stringp data) (when (plusp (length data)) (babel:string-to-octets data :encoding :utf-8)))
                  (t (when (plusp (length data)) data)))))
    (cond
      ((and octets (plusp (length octets)))
       (let* ((len (length octets))
              (buf (acquire-scratch-buffer len)))
         (copy-octets-to-foreign octets (car buf) len)
         (write-borrowed-slice! slice-ptr (car buf) len)
         buf))
      (t
       (write-borrowed-slice! slice-ptr (cffi:null-pointer) 0)
       nil))))

(defconstant +resizable-out-max-retries+ 3
  "Bounded retry count for live concurrent two-phase output snapshots whose byte length can grow between probe and read.")

(defconstant +resizable-out-concurrent-headroom+ 256
  "Extra foreign scratch bytes added on retry when a concurrent live snapshot grows between two-phase calls.")

(defun call-with-resizable-out (initial-capacity decoder fn)
  "Invoke `(FN out-ptr out-cap out-len-ptr)`; retry with `*out_len` (+ bounded headroom on concurrent growth) on underbudget.
Validates every two-phase retry step with ACL2 Domain 9 `mandrill-formal-kernels:write-out-bytes-step`."
  (declare (type function decoder fn))
  (cffi:with-foreign-object (out-len-ptr 'mandrill-usize)
    (let ((cap (or initial-capacity 0))
          (retries-left +resizable-out-max-retries+))
      (loop
        (setf (cffi:mem-ref out-len-ptr 'mandrill-usize) 0)
        (multiple-value-bind (status value needed)
            (with-foreign-out-buffer (out-ptr out-cap cap)
              (let ((st (funcall fn out-ptr out-cap out-len-ptr)))
                (if (= st +mandrill-status-ok+)
                    (values st (funcall decoder out-ptr (cffi:mem-ref out-len-ptr 'mandrill-usize)) 0)
                    (values st nil (cffi:mem-ref out-len-ptr 'mandrill-usize)))))
          (cond
            ((= status +mandrill-status-ok+)
             (return (values status value)))
            ((and (plusp retries-left)
                  (= status +mandrill-status-memory-underbudget+)
                  (integerp needed)
                  (>= needed 0)
                  (integerp cap)
                  (>= cap 0)
                  (eq (first (mandrill-formal-kernels:write-out-bytes-step
                              needed (plusp cap) cap t))
                      :memory-underbudget)
                  (let ((driver (mandrill-formal-kernels:two-phase-read-driver needed cap)))
                    (and (eq (first driver) :ok)
                         (> (second driver) 1)
                         (eql (third driver) needed))))
             (let ((concurrent-growth-p (< retries-left +resizable-out-max-retries+)))
               (decf retries-left)
               (setf cap (if concurrent-growth-p
                             (+ needed +resizable-out-concurrent-headroom+)
                             needed))))
            (t
             (return (values status nil)))))))))

(defun call-with-prechecked-mutating-out (capacity decoder fn)
  "Invoke a side-effecting mutating FFI endpoint guarded by ACL2 Domain 9
`mandrill-formal-kernels:prechecked-mutating-ffi-call`: rejects `capacity = 0`
BEFORE invoking Rust so zero partial/duplicate mutations can ever occur."
  (declare (type function decoder fn))
  (let* ((cap (if (and (integerp capacity) (>= capacity 0)) capacity 0))
         (check (mandrill-formal-kernels:prechecked-mutating-ffi-call
                 1 (plusp cap) cap t)))
    (if (eq (first check) :invalid-arg)
        (values +mandrill-status-invalid-arg+ nil)
        (call-with-resizable-out cap decoder fn))))

(defun call-with-resizable-out-bytes (initial-capacity fn)
  (call-with-resizable-out initial-capacity #'read-foreign-octets fn))

(defun call-with-resizable-out-string (initial-capacity fn)
  (call-with-resizable-out initial-capacity #'read-foreign-utf8-string fn))

(defun call-with-resizable-out-decoded (initial-capacity as-string fn)
  (call-with-resizable-out initial-capacity
                           (if as-string #'read-foreign-utf8-string #'read-foreign-octets)
                           fn))

(defun call-with-two-resizable-outs (fn &key (first-string t) (second-string nil)
                                             (initial-cap1 0) (initial-cap2 0))
  "Invoke `(FN ptr1 cap1 len1-ptr ptr2 cap2 len2-ptr)` for two-buffer sizing endpoints.
Starts from `(INITIAL-CAP1, INITIAL-CAP2)` (defaulting to 0), allocates exact needed sizes reported
in `*len1-ptr` / `*len2-ptr` on `MemoryUnderbudget`, retries cleanly (covering both atomic and
sequential two-buffer Rust writers), and returns `(values status out1 out2)`."
  (declare (type function fn))
  (let ((dec1 (if first-string #'read-foreign-utf8-string #'read-foreign-octets))
        (dec2 (if second-string #'read-foreign-utf8-string #'read-foreign-octets))
        (cap1 (or initial-cap1 0))
        (cap2 (or initial-cap2 0))
        (retries-left 2))
    (cffi:with-foreign-objects ((len1-ptr 'mandrill-usize) (len2-ptr 'mandrill-usize))
      (loop
        (setf (cffi:mem-ref len1-ptr 'mandrill-usize) 0
              (cffi:mem-ref len2-ptr 'mandrill-usize) 0)
        (multiple-value-bind (status out1 out2 need1 need2)
            (with-foreign-out-buffer (p1 c1 cap1)
              (with-foreign-out-buffer (p2 c2 cap2)
                (let ((st (funcall fn p1 c1 len1-ptr p2 c2 len2-ptr)))
                  (if (= st +mandrill-status-ok+)
                      (values st
                              (funcall dec1 p1 (cffi:mem-ref len1-ptr 'mandrill-usize))
                              (funcall dec2 p2 (cffi:mem-ref len2-ptr 'mandrill-usize))
                              0 0)
                      (values st nil nil
                              (cffi:mem-ref len1-ptr 'mandrill-usize)
                              (cffi:mem-ref len2-ptr 'mandrill-usize))))))
          (cond
            ((= status +mandrill-status-ok+)
             (return (values status out1 out2)))
            ((and (plusp retries-left)
                  (= status +mandrill-status-memory-underbudget+)
                  (or (> need1 cap1) (> need2 cap2)))
             (decf retries-left)
             (setf cap1 (max cap1 need1)
                   cap2 (max cap2 need2)))
            (t
             (return (values status nil nil)))))))))

(defun call-with-borrowed-slices (items fn)
  "Marshal ITEMS (sequence of strings, octet vectors, or NIL) into a foreign `MandrillBorrowedSlice` array."
  (declare (type function fn))
  (let ((count (length items)))
    (if (zerop count)
        (funcall fn (cffi:null-pointer) 0)
        (let ((acquired nil))
          (unwind-protect
               (cffi:with-foreign-object (arr '(:struct mandrill-borrowed-slice) count)
                 (let ((idx 0))
                   (map nil
                        (lambda (entry)
                          (let* ((p (cffi:mem-aptr arr '(:struct mandrill-borrowed-slice) idx))
                                 (buf (alloc-borrowed-slice! p entry)))
                            (when buf (push buf acquired))
                            (incf idx)))
                        items))
                 (funcall fn arr count))
            (dolist (buf acquired) (release-scratch-buffer buf)))))))

(defmacro with-borrowed-slices ((ptr-var count-var seq-form) &body body)
  `(call-with-borrowed-slices ,seq-form
     (lambda (,ptr-var ,count-var) (declare (ignorable ,ptr-var ,count-var)) ,@body)))

(defun call-with-header-pairs (headers fn)
  "Marshal HEADERS (sequence of `(name . val)` or `(name val)`) into a foreign `MandrillHeaderPair` array."
  (declare (type function fn))
  (let ((count (length headers)))
    (if (zerop count)
        (funcall fn (cffi:null-pointer) 0)
        (let ((acquired nil))
          (unwind-protect
               (cffi:with-foreign-object (pairs '(:struct mandrill-header-pair) count)
                 (let ((idx 0))
                   (map nil
                        (lambda (entry)
                          (let* ((p (cffi:mem-aptr pairs '(:struct mandrill-header-pair) idx))
                                 (nb (alloc-borrowed-slice!
                                      (cffi:foreign-slot-pointer p '(:struct mandrill-header-pair) 'name)
                                      (car entry)))
                                 (vb (alloc-borrowed-slice!
                                      (cffi:foreign-slot-pointer p '(:struct mandrill-header-pair) 'value)
                                      (if (consp (cdr entry)) (second entry) (cdr entry)))))
                            (when nb (push nb acquired))
                            (when vb (push vb acquired))
                            (incf idx)))
                        headers))
                 (funcall fn pairs count))
            (dolist (buf acquired) (release-scratch-buffer buf)))))))

(defmacro with-header-pairs ((ptr-var count-var headers-form) &body body)
  `(call-with-header-pairs ,headers-form
     (lambda (,ptr-var ,count-var) (declare (ignorable ,ptr-var ,count-var)) ,@body)))

;; Raw `libmandrill_runtime` Core C-ABI Entrypoints ---------------------------

(def-rt-cfun "mandrill_runtime_compute_demand" %runtime-compute-demand
  ((config :pointer) (out-demand :pointer)))

(def-rt-cfun "mandrill_runtime_compute_demand_with_policy" %runtime-compute-demand-with-policy
  ((config :pointer) (policy :pointer) (out-demand :pointer)))

(def-rt-cfun "mandrill_runtime_create" %runtime-create
  ((config :pointer) (out-runtime :pointer)))

(def-rt-cfun "mandrill_runtime_create_with_policy" %runtime-create-with-policy
  ((config :pointer) (policy :pointer) (out-runtime :pointer)))

(def-rt-cfun "mandrill_op_cancel" %op-cancel
  ((runtime :pointer) (op-id :uint64)))

(def-rt-cfun "mandrill_runtime_wait_batch" %runtime-wait-batch
  ((runtime :pointer) (out-events :pointer) (max-events mandrill-usize)
   (timeout-ms :uint32) (out-count :pointer)))

(def-rt-cfun "mandrill_runtime_submit_ping" %runtime-submit-ping
  ((runtime :pointer) (op-id :uint64) (aux-id :uint64)))

(def-rt-cfun "mandrill_runtime_request_shutdown" %runtime-request-shutdown
  ((runtime :pointer)))

(def-rt-cfun "mandrill_runtime_memory_report" %runtime-memory-report
  ((runtime :pointer) (out-stats :pointer)))

(def-rt-cfun "mandrill_runtime_last_error" %runtime-last-error
  ((runtime :pointer) (out-detail :pointer)))

(def-rt-cfun "mandrill_runtime_destroy" %runtime-destroy
  ((runtime :pointer) (out-report :pointer)))

(def-rt-cfun "mandrill_event_release_payload" %event-release-payload
  ((runtime :pointer) (resource-id :uint64)))

(def-rt-cfun "mandrill_runtime_process_stats" %runtime-process-stats
  ((out-pid :pointer) (out-rss-bytes :pointer) (out-cpu-us :pointer)))

;; Public Runtime Lifecycle & Event-Ring API ----------------------------------

(defun fill-foreign-budget-config! (ptr cfg)
  (set-foreign-slots! ptr mandrill-budget-config
    (process-bytes (budget-config-process-bytes cfg))
    (event-ring-capacity (budget-config-event-ring-capacity cfg))
    (event-ring-producers (budget-config-event-ring-producers cfg))
    (event-ring-takers (budget-config-event-ring-takers cfg))
    (panic-message-bytes (budget-config-panic-message-bytes cfg))
    (event-ring-bytes (budget-config-event-ring-bytes cfg))
    (tokio-workers (budget-config-tokio-workers cfg))
    (tokio-task-admission (budget-config-tokio-task-admission cfg))
    (tokio-blocking-admission (budget-config-tokio-blocking-admission cfg))
    (tokio-timers (budget-config-tokio-timers cfg))
    (tokio-bytes (budget-config-tokio-bytes cfg))
    (rayon-workers (budget-config-rayon-workers cfg))
    (rayon-admission (budget-config-rayon-admission cfg))
    (rayon-bytes (budget-config-rayon-bytes cfg))
    (server-bytes (budget-config-server-bytes cfg))
    (html-bytes (budget-config-html-bytes cfg))
    (cms-bytes (budget-config-cms-bytes cfg))
    (sql-bytes (budget-config-sql-bytes cfg))
    (identity-bytes (budget-config-identity-bytes cfg))
    (web-bytes (budget-config-web-bytes cfg))
    (otel-bytes (budget-config-otel-bytes cfg))
    (tracing-bytes (budget-config-tracing-bytes cfg))
    (error-detail-bytes (budget-config-error-detail-bytes cfg))
    (diagnostic-capacity (budget-config-diagnostic-capacity cfg))))

(defun call-with-foreign-policy-config (policy fn)
  "Marshal optional POLICY (`runtime-policy-config` or NIL) into a foreign `MandrillRuntimePolicyConfig`."
  (declare (type function fn))
  (if (null policy)
      (funcall fn (cffi:null-pointer))
      (cffi:with-foreign-object (pol-ptr '(:struct mandrill-runtime-policy-config))
        (with-utf8-foreign-slice (pref-ptr pref-len (runtime-policy-config-rayon-thread-name-prefix policy))
          (set-foreign-slots! pol-ptr mandrill-runtime-policy-config
            (memory-policy (runtime-policy-config-memory-policy policy))
            (custom-alignment (runtime-policy-config-custom-alignment policy))
            (provider-drain-observers (runtime-policy-config-provider-drain-observers policy))
            (event-ring-cleanup-entries (runtime-policy-config-event-ring-cleanup-entries policy))
            (run-frames-cancellation-listeners (runtime-policy-config-run-frames-cancellation-listeners policy))
            (run-frames-child-groups (runtime-policy-config-run-frames-child-groups policy))
            (panic-message-overflow (runtime-policy-config-panic-message-overflow policy))
            (inflight-capacity (runtime-policy-config-inflight-capacity policy))
            (teardown-task-abort-ms (runtime-policy-config-teardown-task-abort-ms policy))
            (teardown-drain-timeout-ms (runtime-policy-config-teardown-drain-timeout-ms policy))
            (diagnostic-overflow (runtime-policy-config-diagnostic-overflow policy))
            (tokio-max-blocking-threads (runtime-policy-config-tokio-max-blocking-threads policy))
            (tokio-worker-stack-bytes (runtime-policy-config-tokio-worker-stack-bytes policy))
            (tokio-thread-keep-alive-ms (runtime-policy-config-tokio-thread-keep-alive-ms policy))
            (install-os-signal-cancel (runtime-policy-config-install-os-signal-cancel policy))
            (rayon-stack-bytes (runtime-policy-config-rayon-stack-bytes policy))
            (:slice rayon-thread-name-prefix pref-ptr pref-len))
          (funcall fn pol-ptr)))))

(defun read-foreign-demand-report (dem-ptr)
  (cffi:with-foreign-slots ((min-process-bytes min-event-ring-bytes min-tokio-bytes
                             min-rayon-bytes min-total-root-bytes required-alignment)
                            dem-ptr (:struct mandrill-demand-report))
    (make-demand-report
     :min-process-bytes min-process-bytes :min-event-ring-bytes min-event-ring-bytes
     :min-tokio-bytes min-tokio-bytes :min-rayon-bytes min-rayon-bytes
     :min-total-root-bytes min-total-root-bytes :required-alignment required-alignment)))

(defun compute-demand (config)
  (cffi:with-foreign-objects ((cfg-ptr '(:struct mandrill-budget-config))
                              (dem-ptr '(:struct mandrill-demand-report)))
    (fill-foreign-budget-config! cfg-ptr config)
    (let ((status (%runtime-compute-demand cfg-ptr dem-ptr)))
      (if (= status +mandrill-status-ok+)
          (values status (read-foreign-demand-report dem-ptr))
          (values status nil)))))

(defun compute-demand-with-policy (config &optional policy)
  "Compute exact minimum foundation byte budgets honoring optional `runtime-policy-config` POLICY."
  (cffi:with-foreign-objects ((cfg-ptr '(:struct mandrill-budget-config))
                              (dem-ptr '(:struct mandrill-demand-report)))
    (fill-foreign-budget-config! cfg-ptr config)
    (call-with-foreign-policy-config policy
      (lambda (pol-ptr)
        (let ((status (%runtime-compute-demand-with-policy cfg-ptr pol-ptr dem-ptr)))
          (if (= status +mandrill-status-ok+)
              (values status (read-foreign-demand-report dem-ptr))
              (values status nil)))))))

(defun runtime-create (config)
  (cffi:with-foreign-object (cfg-ptr '(:struct mandrill-budget-config))
    (fill-foreign-budget-config! cfg-ptr config)
    (with-out-scalar (out-rt :pointer :initial (cffi:null-pointer))
      (%runtime-create cfg-ptr out-rt))))

(defun runtime-create-with-policy (config &optional policy)
  "Create a budgeted `MandrillRuntime` honoring optional `runtime-policy-config` POLICY."
  (cffi:with-foreign-object (cfg-ptr '(:struct mandrill-budget-config))
    (fill-foreign-budget-config! cfg-ptr config)
    (call-with-foreign-policy-config policy
      (lambda (pol-ptr)
        (with-out-scalar (out-rt :pointer :initial (cffi:null-pointer))
          (%runtime-create-with-policy cfg-ptr pol-ptr out-rt))))))

(defun op-cancel (runtime op-id)
  "Cooperatively cancel an active asynchronous Rust operation identified by OP-ID."
  (%op-cancel runtime op-id))

(defun runtime-destroy (runtime)
  (cffi:with-foreign-object (rep-ptr '(:struct mandrill-shutdown-report))
    (set-foreign-slots! rep-ptr mandrill-shutdown-report
      (leaked-bytes 0) (unsettled-handles 0) (audited-partitions 0) (status 0))
    (let ((st (%runtime-destroy runtime rep-ptr)))
      (cffi:with-foreign-slots ((leaked-bytes unsettled-handles audited-partitions status)
                                rep-ptr (:struct mandrill-shutdown-report))
        (values st
                (make-shutdown-report :leaked-bytes leaked-bytes :unsettled-handles unsettled-handles
                                      :audited-partitions audited-partitions :status status))))))

(defmacro with-foreign-event-batch ((events-ptr-var max-events) &body body)
  `(cffi:with-foreign-object (,events-ptr-var '(:struct mandrill-event) ,max-events) ,@body))

(defun foreign-event-at (events-ptr index)
  (cffi:mem-aptr events-ptr '(:struct mandrill-event) index))

(macrolet ((def-event-reader (fn-name slot)
             `(defun ,fn-name (ev-ptr)
                (cffi:foreign-slot-value ev-ptr '(:struct mandrill-event) ',slot))))
  (def-event-reader foreign-event-kind kind)
  (def-event-reader foreign-event-status status)
  (def-event-reader foreign-event-op-id op-id)
  (def-event-reader foreign-event-resource-id resource-id)
  (def-event-reader foreign-event-aux-id aux-id)
  (def-event-reader foreign-event-flags flags)
  (def-event-reader foreign-event-payload-len payload-len)
  (def-event-reader foreign-event-payload-ptr payload-ptr)
  (def-event-reader foreign-event-trace-id-hi trace-id-hi)
  (def-event-reader foreign-event-trace-id-lo trace-id-lo))

(defun foreign-event-payload-string (ev-ptr)
  (read-foreign-utf8-string (foreign-event-payload-ptr ev-ptr) (foreign-event-payload-len ev-ptr)))

(defun foreign-event-payload-octets (ev-ptr)
  (read-foreign-octets (foreign-event-payload-ptr ev-ptr) (foreign-event-payload-len ev-ptr)))

(defun read-foreign-event (ev-ptr)
  (cffi:with-foreign-slots ((kind status op-id resource-id aux-id flags
                             payload-len payload-ptr trace-id-hi trace-id-lo)
                            ev-ptr (:struct mandrill-event))
    (make-runtime-event :kind kind :status status :op-id op-id :resource-id resource-id
                        :aux-id aux-id :flags flags :payload-len payload-len
                        :payload-ptr payload-ptr :trace-id-hi trace-id-hi :trace-id-lo trace-id-lo)))

(defun runtime-wait-batch-raw (runtime out-events-ptr max-events timeout-ms)
  (with-out-scalar (out-count 'mandrill-usize :always-return t)
    (%runtime-wait-batch runtime out-events-ptr max-events timeout-ms out-count)))

(defun runtime-wait-batch (runtime max-events timeout-ms)
  (with-foreign-event-batch (events-ptr max-events)
    (multiple-value-bind (status count)
        (runtime-wait-batch-raw runtime events-ptr max-events timeout-ms)
      (let ((out (make-array count)))
        (dotimes (i count)
          (setf (aref out i) (read-foreign-event (foreign-event-at events-ptr i))))
        (values status out)))))

(defun runtime-submit-ping (runtime op-id &optional (aux-id 0))
  (%runtime-submit-ping runtime op-id aux-id))

(defun runtime-request-shutdown (runtime)
  (%runtime-request-shutdown runtime))

(defun runtime-memory-report (runtime)
  (cffi:with-foreign-object (stats-ptr '(:struct mandrill-memory-stats))
    (let ((status (%runtime-memory-report runtime stats-ptr)))
      (if (= status +mandrill-status-ok+)
          (cffi:with-foreign-slots ((root-committed-bytes active-payload-bytes active-backing-bytes
                                     active-allocations rejected-allocations
                                     program-live-payload-bytes aws-lc-allocation-calls)
                                    stats-ptr (:struct mandrill-memory-stats))
            (values status
                    (make-memory-stats
                     :root-committed-bytes root-committed-bytes :active-payload-bytes active-payload-bytes
                     :active-backing-bytes active-backing-bytes :active-allocations active-allocations
                     :rejected-allocations rejected-allocations
                     :program-live-payload-bytes program-live-payload-bytes
                     :aws-lc-allocation-calls aws-lc-allocation-calls)))
          (values status nil)))))

(defun runtime-last-error (runtime)
  (cffi:with-foreign-object (det-ptr '(:struct mandrill-error-detail))
    (let ((st (%runtime-last-error runtime det-ptr)))
      (if (= st +mandrill-status-ok+)
          (cffi:with-foreign-slots ((subsystem status trace-id-hi trace-id-lo span-id)
                                    det-ptr (:struct mandrill-error-detail))
            (values st
                    (make-error-detail
                     :subsystem subsystem :status status
                     :trace-id-hi trace-id-hi :trace-id-lo trace-id-lo :span-id span-id
                     :message (read-foreign-slot-string det-ptr 'mandrill-error-detail 'message))))
          (values st nil)))))

(defun event-release-payload (runtime resource-id)
  (%event-release-payload runtime resource-id))

(defun runtime-process-stats ()
  "Query real OS process telemetry (PID, peak RSS bytes, cumulative user+sys CPU µs)
strictly via Rust `crates/effect_server_web::diagnostics::process`.
Returns `(values status pid rss-bytes cpu-us)`."
  (cffi:with-foreign-objects ((out-pid :uint32)
                              (out-rss :uint64)
                              (out-cpu :uint64))
    (setf (cffi:mem-ref out-pid :uint32) 0
          (cffi:mem-ref out-rss :uint64) 0
          (cffi:mem-ref out-cpu :uint64) 0)
    (let ((st (%runtime-process-stats out-pid out-rss out-cpu)))
      (if (= st +mandrill-status-ok+)
          (values st
                  (cffi:mem-ref out-pid :uint32)
                  (cffi:mem-ref out-rss :uint64)
                  (cffi:mem-ref out-cpu :uint64))
          (values st 0 0 0)))))
