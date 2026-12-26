;;;; cl/effect/runtime-ffi.lisp
;;;;
;;;; Coalton ADT bridge hooks, octet helpers, centralized `mandrill-ffi` boundary
;;;; wrappers, and bounded console output.

(in-package #:effect-internal)

;;; ---------------------------------------------------------------------------
;;; 1. Coalton ADT Bridge Hooks (ZERO assumptions about Coalton internal reprs)
;;; ---------------------------------------------------------------------------

(defvar *coalton-unit* nil
  "Coalton's true `Unit` value, registered at load time by `effect.lisp`.")

(defvar *exit-succeeded-ctor* nil)
(defvar *exit-failed-ctor* nil)
(defvar *exit-defected-ctor* nil)
(defvar *exit-interrupted-val* nil)
(defvar *exit-finalization-failed-ctor* nil)
(defvar *exit-inspect-fn* nil)

;; Lossless structured `DefectInfo` / `FinalizationInfo` weak-key metadata table
(defvar *exit-metadata-table*
  #+sbcl (make-hash-table :test 'eq :weakness :key :synchronized t)
  #-sbcl (make-hash-table :test 'eq)
  "Weak-key side table attaching lossless `DefectInfo` / `FinalizationInfo` to `Exit` objects (0 leaks).")

(defvar *exit-make-lib-defect-fn* nil)
(defvar *exit-combine-ensuring-fn* nil)
(defvar *exit-format-fin-info-fn* nil)

(defvar *effect-unwrap-fn* nil)
(defvar *effect-wrap-fn* nil)

(defvar *result-ok-ctor* nil)
(defvar *result-err-ctor* nil)

(defvar *async-event-ctor* nil)

(defun register-result-kit (ok-fn err-fn)
  "Register Coalton `Result` constructors `Ok` and `Err` for direct FFI return."
  (setf *result-ok-ctor* ok-fn
        *result-err-ctor* err-fn)
  t)

(defun make-result-ok (value)
  (coalton:call-coalton-function *result-ok-ctor* value))

(defun make-result-err (err)
  (coalton:call-coalton-function *result-err-ctor* err))

(defun register-exit-kit (succeeded-fn failed-fn defected-fn interrupted-val fin-failed-fn inspect-fn)
  "Register Coalton `Exit` constructors and `match`-based inspector."
  (setf *exit-succeeded-ctor* succeeded-fn
        *exit-failed-ctor* failed-fn
        *exit-defected-ctor* defected-fn
        *exit-interrupted-val* interrupted-val
        *exit-finalization-failed-ctor* fin-failed-fn
        *exit-inspect-fn* inspect-fn)
  t)

(defun register-exit-meta-kit (make-lib-defect-fn combine-ensuring-fn format-fin-info-fn)
  "Register lossless `DefectInfo` / `FinalizationInfo` builders & combiners from `exit.lisp`."
  (setf *exit-make-lib-defect-fn* make-lib-defect-fn
        *exit-combine-ensuring-fn* combine-ensuring-fn
        *exit-format-fin-info-fn* format-fin-info-fn)
  t)

(defun attach-exit-meta (exit-obj meta)
  "Attach lossless structured metadata META to EXIT-OBJ and return EXIT-OBJ."
  (when (and exit-obj meta)
    (setf (gethash exit-obj *exit-metadata-table*) meta))
  exit-obj)

(defun lookup-exit-meta (exit-obj)
  "Return attached lossless metadata for EXIT-OBJ, or NIL."
  (when exit-obj
    (gethash exit-obj *exit-metadata-table*)))

(defun copy-exit-meta (src-exit dst-exit)
  "Copy any attached lossless metadata from SRC-EXIT onto DST-EXIT and return DST-EXIT."
  (let ((meta (lookup-exit-meta src-exit)))
    (when meta
      (attach-exit-meta dst-exit meta)))
  dst-exit)

(defun register-effect-kit (unwrap-fn wrap-fn unit-val)
  "Register Coalton `Effect` wrapper/unwrapper and true `Unit` value."
  (setf *effect-unwrap-fn* unwrap-fn
        *effect-wrap-fn* wrap-fn
        *coalton-unit* unit-val)
  t)

(defun register-async-event-ctor (ctor-fn)
  "Register Coalton `AsyncEvent` struct constructor."
  (setf *async-event-ctor* ctor-fn)
  t)

(declaim (inline make-exit-succeeded make-exit-failed
                 make-exit-interrupted
                 inspect-exit unwrap-effect wrap-effect))

(defun make-exit-succeeded (value)
  (coalton:call-coalton-function *exit-succeeded-ctor* value))

(defun make-exit-failed (err)
  (coalton:call-coalton-function *exit-failed-ctor* err))

(defun make-exit-defected (msg &optional defect-info)
  (let* ((str (if (stringp msg) msg (princ-to-string msg)))
         (ex (coalton:call-coalton-function *exit-defected-ctor* str)))
    (if defect-info (attach-exit-meta ex defect-info) ex)))

(defun make-exit-library-defect (code msg)
  (let* ((str (if (stringp msg) msg (princ-to-string msg)))
         (info (when *exit-make-lib-defect-fn*
                 (coalton:call-coalton-function *exit-make-lib-defect-fn* code str))))
    (make-exit-defected str info)))

(defun make-exit-interrupted ()
  *exit-interrupted-val*)

(defun make-exit-finalization-failed (msg &optional fin-info)
  (let* ((str (if (stringp msg) msg (princ-to-string msg)))
         (ex (coalton:call-coalton-function *exit-finalization-failed-ctor* str)))
    (if fin-info (attach-exit-meta ex fin-info) ex)))

(defun inspect-exit (exit-val)
  "Return `(values tag payload)` where `tag` is one of :SUCCEEDED :FAILED :DEFECTED :INTERRUPTED :FINALIZATION-FAILED."
  (let ((cell (coalton:call-coalton-function *exit-inspect-fn* exit-val)))
    (values (car cell) (cdr cell))))

(defun build-ensuring-finalization-exit (primary-exit fin-exit)
  "Combine PRIMARY-EXIT and failed FIN-EXIT into a lossless multi-finalizer `FinalizationFailed` exit."
  (if (and *exit-combine-ensuring-fn* *exit-format-fin-info-fn*)
      (let* ((info (coalton:call-coalton-function *exit-combine-ensuring-fn* primary-exit fin-exit))
             (summary (coalton:call-coalton-function *exit-format-fin-info-fn* info)))
        (make-exit-finalization-failed summary info))
      (multiple-value-bind (tag payload) (inspect-exit fin-exit)
        (make-exit-finalization-failed (format nil "finalizer failed (~A): ~A" tag payload)))))

(defun unwrap-effect (eff)
  (coalton:call-coalton-function *effect-unwrap-fn* eff))

(defun wrap-effect (node)
  (coalton:call-coalton-function *effect-wrap-fn* node))

;;; ---------------------------------------------------------------------------
;;; 2. Octets Utilities
;;; ---------------------------------------------------------------------------

(defun make-empty-octets ()
  (make-array 0 :element-type '(unsigned-byte 8)))

(defun octets-length (octets)
  (length octets))

(defun string->octets (str)
  (let ((raw (babel:string-to-octets str :encoding :utf-8)))
    (if (typep raw '(simple-array (unsigned-byte 8) (*)))
        raw
        (let ((out (make-array (length raw) :element-type '(unsigned-byte 8))))
          (replace out raw)
          out))))

(defun octets->string-checked (octets)
  "Decode UTF-8 `octets`, returning `(cons t string)` on success or `(cons nil err-msg)` on invalid UTF-8."
  (handler-case
      (cons t (babel:octets-to-string octets :encoding :utf-8 :errorp t))
    (error (c)
      (cons nil (princ-to-string c)))))

(defun list->octets (byte-list)
  (let* ((len (length byte-list))
         (arr (make-array len :element-type '(unsigned-byte 8))))
    (loop for b in byte-list
          for i from 0
          do (setf (aref arr i) (logand b #xff)))
    arr))

(defun octets->list (octets)
  (loop for b across octets collect b))

(defun octets-equal-p (a b)
  (and (= (length a) (length b))
       (loop for i from 0 below (length a)
             always (= (aref a i) (aref b i)))))

(defun octets->hex (octets)
  (let* ((hex "0123456789abcdef")
         (len (length octets))
         (out (make-string (* 2 len))))
    (loop for i from 0 below len
          for byte = (aref octets i)
          do (setf (char out (* 2 i)) (char hex (ash byte -4))
                   (char out (1+ (* 2 i))) (char hex (logand byte #x0f))))
    out))

;;; ---------------------------------------------------------------------------
;;; 3. Centralized `mandrill-ffi` Boundary Wrappers & Runtime-Scoped Counters
;;; ---------------------------------------------------------------------------

(defvar *runtime-counters* (make-hash-table :test 'eq :weakness :key)
  "Per-`RuntimeHandle` counter map automatically reclaimed when the runtime is GC'd.")

(defun ffi-runtime-counter-inc (rt-raw name)
  "Atomically increment named `I64` counter scoped to runtime handle RT-RAW."
  (let ((tbl (or (gethash rt-raw *runtime-counters*)
                 (setf (gethash rt-raw *runtime-counters*) (make-hash-table :test 'equal)))))
    (incf (gethash name tbl 0))))

(defun ffi-runtime-counter-get (rt-raw name)
  "Read named `I64` counter scoped to runtime handle RT-RAW (0 if unset)."
  (let ((tbl (gethash rt-raw *runtime-counters*)))
    (if tbl (gethash name tbl 0) 0)))

(defun ensure-budget-config (cfg-or-plist)
  (etypecase cfg-or-plist
    (mandrill-ffi:budget-config cfg-or-plist)
    (list (apply #'mandrill-ffi:make-budget-config cfg-or-plist))))

(defun ensure-runtime-policy-config (policy-or-plist)
  (cond
    ((null policy-or-plist) nil)
    ((mandrill-ffi:runtime-policy-config-p policy-or-plist) policy-or-plist)
    ((listp policy-or-plist) (apply #'mandrill-ffi:make-runtime-policy-config policy-or-plist))
    (t (error "Expected runtime-policy-config, plist, or NIL, got ~S" policy-or-plist))))

(defun validate-budget-config-fields (cfg-or-plist &key (min-process 0) (min-ring 0)
                                                        (min-tokio 0) (min-rayon 0) (root-total 0))
  "Validate all 24 fields of a `budget-config` struct or plist through the ACL2 Domain 16
guard-verified kernel `mandrill-formal-kernels:validate-budget-config-kernel` BEFORE crossing FFI."
  (flet ((field (struct-reader key)
           (etypecase cfg-or-plist
             (mandrill-ffi:budget-config (funcall struct-reader cfg-or-plist))
             (list (getf cfg-or-plist key 0)))))
    (mandrill-formal-kernels:validate-budget-config-kernel
     (field #'mandrill-ffi:budget-config-process-bytes :process-bytes)
     (field #'mandrill-ffi:budget-config-event-ring-capacity :event-ring-capacity)
     (field #'mandrill-ffi:budget-config-event-ring-producers :event-ring-producers)
     (field #'mandrill-ffi:budget-config-event-ring-takers :event-ring-takers)
     (field #'mandrill-ffi:budget-config-panic-message-bytes :panic-message-bytes)
     (field #'mandrill-ffi:budget-config-event-ring-bytes :event-ring-bytes)
     (field #'mandrill-ffi:budget-config-tokio-workers :tokio-workers)
     (field #'mandrill-ffi:budget-config-tokio-task-admission :tokio-task-admission)
     (field #'mandrill-ffi:budget-config-tokio-blocking-admission :tokio-blocking-admission)
     (field #'mandrill-ffi:budget-config-tokio-timers :tokio-timers)
     (field #'mandrill-ffi:budget-config-tokio-bytes :tokio-bytes)
     (field #'mandrill-ffi:budget-config-rayon-workers :rayon-workers)
     (field #'mandrill-ffi:budget-config-rayon-admission :rayon-admission)
     (field #'mandrill-ffi:budget-config-rayon-bytes :rayon-bytes)
     (field #'mandrill-ffi:budget-config-server-bytes :server-bytes)
     (field #'mandrill-ffi:budget-config-html-bytes :html-bytes)
     (field #'mandrill-ffi:budget-config-cms-bytes :cms-bytes)
     (field #'mandrill-ffi:budget-config-sql-bytes :sql-bytes)
     (field #'mandrill-ffi:budget-config-identity-bytes :identity-bytes)
     (field #'mandrill-ffi:budget-config-web-bytes :web-bytes)
     (field #'mandrill-ffi:budget-config-otel-bytes :otel-bytes)
     (field #'mandrill-ffi:budget-config-tracing-bytes :tracing-bytes)
     (field #'mandrill-ffi:budget-config-error-detail-bytes :error-detail-bytes)
     (field #'mandrill-ffi:budget-config-diagnostic-capacity :diagnostic-capacity)
     min-process min-ring min-tokio min-rayon root-total)))

(defun validate-runtime-policy-fields (policy-or-plist)
  "Validate all 16 integer fields + prefix NUL safety of a `runtime-policy-config` struct or plist
through the ACL2 Domain 16 guard-verified kernel `mandrill-formal-kernels:validate-runtime-policy-kernel`."
  (when (null policy-or-plist)
    (return-from validate-runtime-policy-fields (list :ok :valid)))
  (flet ((field (struct-reader key default)
           (etypecase policy-or-plist
             (mandrill-ffi:runtime-policy-config (funcall struct-reader policy-or-plist))
             (list (getf policy-or-plist key default)))))
    (let ((res (mandrill-formal-kernels:validate-runtime-policy-kernel
                (field #'mandrill-ffi:runtime-policy-config-memory-policy
                       :memory-policy mandrill-ffi:+mandrill-memory-policy-bounded-allocation+)
                (field #'mandrill-ffi:runtime-policy-config-custom-alignment :custom-alignment 0)
                (field #'mandrill-ffi:runtime-policy-config-provider-drain-observers
                       :provider-drain-observers mandrill-ffi:+default-provider-drain-observers+)
                (field #'mandrill-ffi:runtime-policy-config-event-ring-cleanup-entries
                       :event-ring-cleanup-entries mandrill-ffi:+default-event-ring-cleanup-entries+)
                (field #'mandrill-ffi:runtime-policy-config-run-frames-cancellation-listeners
                       :run-frames-cancellation-listeners mandrill-ffi:+default-run-frames-cancellation-listeners+)
                (field #'mandrill-ffi:runtime-policy-config-run-frames-child-groups :run-frames-child-groups 0)
                (field #'mandrill-ffi:runtime-policy-config-panic-message-overflow
                       :panic-message-overflow mandrill-ffi:+mandrill-panic-overflow-utf8-prefix+)
                (field #'mandrill-ffi:runtime-policy-config-inflight-capacity :inflight-capacity 0)
                (field #'mandrill-ffi:runtime-policy-config-teardown-task-abort-ms
                       :teardown-task-abort-ms mandrill-ffi:+default-teardown-task-abort-ms+)
                (field #'mandrill-ffi:runtime-policy-config-teardown-drain-timeout-ms
                       :teardown-drain-timeout-ms mandrill-ffi:+default-teardown-drain-timeout-ms+)
                (field #'mandrill-ffi:runtime-policy-config-diagnostic-overflow
                       :diagnostic-overflow mandrill-ffi:+mandrill-diag-overflow-discard-oldest+)
                (field #'mandrill-ffi:runtime-policy-config-tokio-max-blocking-threads :tokio-max-blocking-threads 0)
                (field #'mandrill-ffi:runtime-policy-config-tokio-worker-stack-bytes :tokio-worker-stack-bytes 0)
                (field #'mandrill-ffi:runtime-policy-config-tokio-thread-keep-alive-ms :tokio-thread-keep-alive-ms 0)
                (field #'mandrill-ffi:runtime-policy-config-install-os-signal-cancel :install-os-signal-cancel 0)
                (field #'mandrill-ffi:runtime-policy-config-rayon-stack-bytes :rayon-stack-bytes 0)))
          (prefix (field #'mandrill-ffi:runtime-policy-config-rayon-thread-name-prefix
                         :rayon-thread-name-prefix "")))
      (cond
        ((not (eq (first res) :ok)) res)
        ((not (and (stringp prefix) (not (find (code-char 0) prefix))))
         (list :err :invalid-rayon-thread-name-prefix))
        (t res)))))

(defun %budget-kernel-reason->status (reason)
  (if (member reason '(:process-underbudget :event-ring-underbudget :tokio-underbudget
                       :rayon-underbudget :partition-sum-exceeds-root-total)
              :test #'eq)
      mandrill-ffi:+mandrill-status-memory-underbudget+
      mandrill-ffi:+mandrill-status-invalid-config+))

(defun ffi-status-ok-p (status)
  (= status mandrill-ffi:+mandrill-status-ok+))

(defun ffi-status-code->keyword (status)
  (mandrill-ffi:status-keyword status))

(defun ffi-compute-demand (budget-config-or-plist)
  "Validate BUDGET-CONFIG-OR-PLIST with ACL2 Domain 16 kernel before calling `compute-demand`."
  (let ((check (validate-budget-config-fields budget-config-or-plist)))
    (if (not (eq (first check) :ok))
        (values (%budget-kernel-reason->status (second check)) nil)
        (mandrill-ffi:compute-demand (ensure-budget-config budget-config-or-plist)))))

(defun ffi-compute-demand-with-policy (budget-config-or-plist &optional policy-or-plist)
  "Validate budget & policy with ACL2 Domain 16 kernels before calling `compute-demand-with-policy`."
  (let ((bcheck (validate-budget-config-fields budget-config-or-plist))
        (pcheck (validate-runtime-policy-fields policy-or-plist)))
    (cond
      ((not (eq (first bcheck) :ok))
       (values (%budget-kernel-reason->status (second bcheck)) nil))
      ((not (eq (first pcheck) :ok))
       (values mandrill-ffi:+mandrill-status-invalid-config+ nil))
      (t
       (mandrill-ffi:compute-demand-with-policy
        (ensure-budget-config budget-config-or-plist)
        (ensure-runtime-policy-config policy-or-plist))))))

(defun ffi-runtime-create (budget-config-or-plist)
  "Validate BUDGET-CONFIG-OR-PLIST with ACL2 Domain 16 kernel before creating `MandrillRuntime`."
  (let ((check (validate-budget-config-fields budget-config-or-plist)))
    (if (not (eq (first check) :ok))
        (values (%budget-kernel-reason->status (second check)) nil)
        (mandrill-ffi:runtime-create (ensure-budget-config budget-config-or-plist)))))

(defun ffi-runtime-create-with-policy (budget-config-or-plist &optional policy-or-plist)
  "Validate budget & policy with ACL2 Domain 16 kernels before creating `MandrillRuntime`."
  (let ((bcheck (validate-budget-config-fields budget-config-or-plist))
        (pcheck (validate-runtime-policy-fields policy-or-plist)))
    (cond
      ((not (eq (first bcheck) :ok))
       (values (%budget-kernel-reason->status (second bcheck)) nil))
      ((not (eq (first pcheck) :ok))
       (values mandrill-ffi:+mandrill-status-invalid-config+ nil))
      (t
       (mandrill-ffi:runtime-create-with-policy
        (ensure-budget-config budget-config-or-plist)
        (ensure-runtime-policy-config policy-or-plist))))))

(defun ffi-op-cancel (runtime-handle op-id)
  "Cooperatively cancel active Rust operation OP-ID (returns `+mandrill-status-invalid-arg+` on null handle)."
  (if (or (null runtime-handle) (cffi:null-pointer-p runtime-handle) (<= op-id 0))
      mandrill-ffi:+mandrill-status-invalid-arg+
      (mandrill-ffi:op-cancel runtime-handle op-id)))

(defun ffi-runtime-destroy (runtime-handle)
  (multiple-value-bind (status report)
      (mandrill-ffi:runtime-destroy runtime-handle)
    (values status
            (when report
              (list :leaked-bytes (mandrill-ffi:shutdown-report-leaked-bytes report)
                    :unsettled-handles (mandrill-ffi:shutdown-report-unsettled-handles report)
                    :audited-partitions (mandrill-ffi:shutdown-report-audited-partitions report)
                    :status (mandrill-ffi:shutdown-report-status report))))))

(defun ffi-runtime-memory-report (runtime-handle)
  (multiple-value-bind (status stats)
      (mandrill-ffi:runtime-memory-report runtime-handle)
    (values status
            (when stats
              (list :root-committed-bytes (mandrill-ffi:memory-stats-root-committed-bytes stats)
                    :active-payload-bytes (mandrill-ffi:memory-stats-active-payload-bytes stats)
                    :active-backing-bytes (mandrill-ffi:memory-stats-active-backing-bytes stats)
                    :active-allocations (mandrill-ffi:memory-stats-active-allocations stats)
                    :rejected-allocations (mandrill-ffi:memory-stats-rejected-allocations stats)
                    :program-live-payload-bytes (mandrill-ffi:memory-stats-program-live-payload-bytes stats)
                    :aws-lc-allocation-calls (mandrill-ffi:memory-stats-aws-lc-allocation-calls stats))))))

(defun ffi-runtime-process-stats ()
  "Query real OS process telemetry (PID, peak RSS bytes, cumulative user+sys CPU µs) via Rust."
  (multiple-value-bind (status pid rss-bytes cpu-us)
      (mandrill-ffi:runtime-process-stats)
    (if (= status mandrill-ffi:+mandrill-status-ok+)
        (values status (list pid rss-bytes cpu-us))
        (values status nil))))

(defun ffi-runtime-last-error (runtime-handle)
  "Read structured `MandrillErrorDetail` from `runtime-handle`."
  (mandrill-ffi:runtime-last-error runtime-handle))

(defun ffi-subsystem-code->name (code)
  "Map a `MandrillSubsystem` wire code to its canonical lowercase subsystem name, or NIL."
  (cond
    ((= code mandrill-ffi:+mandrill-subsystem-runtime+)     "runtime")
    ((= code mandrill-ffi:+mandrill-subsystem-memory+)      "memory")
    ((= code mandrill-ffi:+mandrill-subsystem-effect-core+) "effect-core")
    ((= code mandrill-ffi:+mandrill-subsystem-tokio+)       "tokio")
    ((= code mandrill-ffi:+mandrill-subsystem-rayon+)       "rayon")
    ((= code mandrill-ffi:+mandrill-subsystem-server+)      "server")
    ((= code mandrill-ffi:+mandrill-subsystem-html+)        "html")
    ((= code mandrill-ffi:+mandrill-subsystem-sql+)         "sql")
    ((= code mandrill-ffi:+mandrill-subsystem-identity+)    "identity")
    ((= code mandrill-ffi:+mandrill-subsystem-web+)         "web")
    ((= code mandrill-ffi:+mandrill-subsystem-cms+)         "cms")
    ((= code mandrill-ffi:+mandrill-subsystem-telemetry+)   "telemetry")
    (t nil)))

(defun ffi-enrich-error-context (runtime-handle status context)
  "Surface Rust's structured `MandrillErrorDetail` (`subsystem`, `message`) when available for STATUS."
  (if (or (null runtime-handle) (cffi:null-pointer-p runtime-handle))
      context
      (or (ignore-errors
            (multiple-value-bind (det-st detail)
                (mandrill-ffi:runtime-last-error runtime-handle)
              (when (and (= det-st mandrill-ffi:+mandrill-status-ok+)
                         detail
                         (let ((d-st (mandrill-ffi:error-detail-status detail)))
                           (or (zerop d-st) (= d-st status))))
                (let ((msg (mandrill-ffi:error-detail-message detail)))
                  (when (and (stringp msg) (plusp (length msg)))
                    (let ((sub (ffi-subsystem-code->name (mandrill-ffi:error-detail-subsystem detail))))
                      (if sub
                          (format nil "[~A] ~A: ~A" sub context msg)
                          (format nil "~A: ~A" context msg))))))))
          context)))

(defun ffi-runtime-request-shutdown (runtime-handle)
  (mandrill-ffi:runtime-request-shutdown runtime-handle))

(defun ffi-runtime-submit-ping (runtime-handle op-id aux-id)
  (mandrill-ffi:runtime-submit-ping runtime-handle op-id aux-id))

(defun ffi-event-release-payload (runtime-handle resource-id)
  (mandrill-ffi:event-release-payload runtime-handle resource-id))

(defun ffi-read-foreign-octets (ptr len)
  (if (or (null ptr) (zerop len))
      (make-empty-octets)
      (let ((raw (mandrill-ffi:read-foreign-octets ptr len)))
        (if (typep raw '(simple-array (unsigned-byte 8) (*)))
            raw
            (let ((out (make-array (length raw) :element-type '(unsigned-byte 8))))
              (replace out raw)
              out)))))

(defun ffi-read-foreign-utf8 (ptr len)
  (if (or (null ptr) (zerop len))
      ""
      (mandrill-ffi:read-foreign-utf8-string ptr len)))

(defun ffi-cron-next-utc (runtime-handle expr after-epoch-ms)
  (mandrill-ffi:effect-cron-next-utc runtime-handle expr after-epoch-ms))

(defun ffi-clock-now-ns (runtime-handle)
  (mandrill-ffi:tokio-clock-now-ns runtime-handle))

(defun ffi-clock-utc-ms (runtime-handle)
  (mandrill-ffi:tokio-clock-utc-ms runtime-handle))

(defun ffi-submit-timer (runtime-handle op-id delay-ms)
  (mandrill-ffi:tokio-submit-timer runtime-handle op-id delay-ms))

(defun ffi-submit-timer-ns (runtime-handle op-id delay-ns)
  (mandrill-ffi:tokio-submit-timer-ns runtime-handle op-id delay-ns))

(defun ffi-cache-configure (runtime-handle max-entries max-total-bytes)
  "Validate cache bounds fail-closed via ACL2 Domain 17 `cache-config-valid-p` before crossing FFI."
  (if (mandrill-formal-kernels:cache-config-valid-p max-entries max-total-bytes)
      (mandrill-ffi:effect-cache-configure runtime-handle max-entries max-total-bytes)
      mandrill-ffi:+mandrill-status-invalid-config+))

(defun ffi-cache-configure-ex (runtime-handle max-entries max-total-bytes default-ttl-ms max-active)
  "Validate cache bounds fail-closed via ACL2 Domain 17 `cache-config-valid-p` before crossing FFI."
  (if (and (mandrill-formal-kernels:cache-config-valid-p max-entries max-total-bytes)
           (integerp max-active)
           (>= max-active 1))
      (mandrill-ffi:effect-cache-configure-ex
       runtime-handle max-entries max-total-bytes default-ttl-ms max-active)
      mandrill-ffi:+mandrill-status-invalid-config+))

(defun ffi-cache-put (runtime-handle key-octets val-octets ttl-ms)
  (mandrill-ffi:effect-cache-put runtime-handle key-octets val-octets ttl-ms))

(defun ffi-cache-get (runtime-handle key-octets &optional (max-out-bytes 0))
  (mandrill-ffi:effect-cache-get runtime-handle key-octets
                                 :capacity max-out-bytes
                                 :as-string nil))

(defun ffi-cache-invalidate (runtime-handle key-octets)
  (mandrill-ffi:effect-cache-invalidate runtime-handle key-octets))

(defun ffi-cache-clear (runtime-handle)
  (mandrill-ffi:effect-cache-clear runtime-handle))

(defun ffi-random-bytes (runtime-handle count)
  (mandrill-ffi:effect-random-bytes runtime-handle count))

(defun ffi-random-u64 (runtime-handle)
  (mandrill-ffi:effect-random-u64 runtime-handle))

(defun ffi-random-range (runtime-handle lo hi)
  (mandrill-ffi:effect-random-range runtime-handle lo hi))

(defun ffi-metric-counter-inc (runtime-handle name delta)
  (mandrill-ffi:effect-metric-counter-inc runtime-handle name delta))

(defun ffi-metric-gauge-set (runtime-handle name value)
  (mandrill-ffi:effect-metric-gauge-set runtime-handle name value))

(defun ffi-metric-histogram-observe (runtime-handle name value)
  (mandrill-ffi:effect-metric-histogram-observe runtime-handle name value))

(defun ffi-config-env-get (runtime-handle key &optional (max-out-bytes 0))
  (mandrill-ffi:effect-config-env-get runtime-handle key max-out-bytes))

(defun ffi-web-prometheus-inc-counter (runtime-handle name help delta)
  (mandrill-ffi:web-prometheus-inc-counter runtime-handle name help delta))

(defvar *json-writer-trackers*
  #+sbcl (make-hash-table :test 'eql :synchronized t)
  #-sbcl (make-hash-table :test 'eql)
  "Active ACL2 Domain 17 `json-writer-state` table keyed by Rust `writer-id` (cleaned on release).")

(defun %jw-reason->status (reason)
  (case reason
    (:closed mandrill-ffi:+mandrill-status-closed+)
    (:depth-limit-exceeded mandrill-ffi:+mandrill-status-memory-underbudget+)
    (:byte-budget-exceeded mandrill-ffi:+mandrill-status-memory-underbudget+)
    (:invalid-arg mandrill-ffi:+mandrill-status-invalid-arg+)
    (otherwise mandrill-ffi:+mandrill-status-protocol-error+)))

(defun %register-jw-tracker (writer-id max-bytes max-depth)
  (let ((init (mandrill-formal-kernels:initial-json-writer-state max-bytes max-depth)))
    (when (eq (first init) :ok)
      (setf (gethash writer-id *json-writer-trackers*) (cons (second init) nil)))))

(defun step-json-writer-by-id (writer-id &rest ops)
  "Advance ACL2 Domain 17 `json-writer-state` for WRITER-ID through OPS atomically.
Returns `+mandrill-status-ok+` on valid transition or mapped error status on rejection."
  (let ((cell (gethash writer-id *json-writer-trackers*)))
    (when (null cell)
      (return-from step-json-writer-by-id mandrill-ffi:+mandrill-status-ok+))
    (let ((st (car cell)))
      (dolist (op ops)
        (let ((res (mandrill-formal-kernels:json-writer-step st op 0)))
          (unless (eq (first res) :ok)
            (return-from step-json-writer-by-id (%jw-reason->status (second res))))
          (setf st (second res))))
      (setf (car cell) st)
      mandrill-ffi:+mandrill-status-ok+)))

(defun ffi-json-writer-begin (runtime-handle &optional (max-bytes 0))
  (let ((acl2-bytes (if (and (integerp max-bytes) (plusp max-bytes)) max-bytes 1)))
    (unless (eq (first (mandrill-formal-kernels:initial-json-writer-state acl2-bytes 64)) :ok)
      (return-from ffi-json-writer-begin (values mandrill-ffi:+mandrill-status-invalid-config+ nil)))
    (multiple-value-bind (st wid)
        (mandrill-ffi:effect-json-writer-begin runtime-handle max-bytes)
      (when (and (= st mandrill-ffi:+mandrill-status-ok+) wid)
        (%register-jw-tracker wid acl2-bytes 64))
      (values st wid))))

(defun ffi-json-writer-begin-with-depth (runtime-handle max-bytes max-depth)
  "Validate `(max-bytes, max-depth)` fail-closed via ACL2 Domain 17 `initial-json-writer-state`."
  (let ((init (mandrill-formal-kernels:initial-json-writer-state max-bytes max-depth)))
    (if (eq (first init) :ok)
        (multiple-value-bind (st wid)
            (mandrill-ffi:effect-json-writer-begin-with-depth runtime-handle max-bytes max-depth)
          (when (and (= st mandrill-ffi:+mandrill-status-ok+) wid)
            (%register-jw-tracker wid max-bytes max-depth))
          (values st wid))
        (values mandrill-ffi:+mandrill-status-invalid-config+ nil))))

(defun ffi-json-writer-field-u64 (runtime-handle writer-id key val)
  (mandrill-ffi:effect-json-writer-field-u64 runtime-handle writer-id key val))

(defun ffi-json-writer-value-u64 (runtime-handle writer-id val)
  (mandrill-ffi:effect-json-writer-value-u64 runtime-handle writer-id val))

(defun ffi-json-writer-value-number-token (runtime-handle writer-id tok)
  (mandrill-ffi:effect-json-writer-value-number-token runtime-handle writer-id tok))

(defun ffi-json-writer-begin-object (runtime-handle writer-id)
  (mandrill-ffi:effect-json-writer-begin-object runtime-handle writer-id))

(defun ffi-json-writer-end-object (runtime-handle writer-id)
  (mandrill-ffi:effect-json-writer-end-object runtime-handle writer-id))

(defun ffi-json-writer-begin-array (runtime-handle writer-id)
  (mandrill-ffi:effect-json-writer-begin-array runtime-handle writer-id))

(defun ffi-json-writer-end-array (runtime-handle writer-id)
  (mandrill-ffi:effect-json-writer-end-array runtime-handle writer-id))

(defun ffi-json-writer-field-str (runtime-handle writer-id key val)
  (mandrill-ffi:effect-json-writer-field-str runtime-handle writer-id key val))

(defun ffi-json-writer-field-i64 (runtime-handle writer-id key val)
  (mandrill-ffi:effect-json-writer-field-i64 runtime-handle writer-id key val))

(defun ffi-json-writer-field-bool (runtime-handle writer-id key val)
  (mandrill-ffi:effect-json-writer-field-bool runtime-handle writer-id key val))

(defun ffi-json-writer-finish (runtime-handle writer-id &optional (max-out-bytes 0))
  (let ((tr-st (step-json-writer-by-id writer-id :finish)))
    (if (zerop tr-st)
        (mandrill-ffi:effect-json-writer-finish runtime-handle writer-id max-out-bytes)
        (values tr-st nil))))

(defun ffi-json-writer-field-f64 (runtime-handle writer-id key val)
  (mandrill-ffi:effect-json-writer-field-f64 runtime-handle writer-id key val))

(defun ffi-json-writer-field-null (runtime-handle writer-id key)
  (mandrill-ffi:effect-json-writer-field-null runtime-handle writer-id key))

(defun ffi-json-writer-key (runtime-handle writer-id key)
  (mandrill-ffi:effect-json-writer-key runtime-handle writer-id key))

(defun ffi-json-writer-value-str (runtime-handle writer-id val)
  (mandrill-ffi:effect-json-writer-value-str runtime-handle writer-id val))

(defun ffi-json-writer-value-i64 (runtime-handle writer-id val)
  (mandrill-ffi:effect-json-writer-value-i64 runtime-handle writer-id val))

(defun ffi-json-writer-value-f64 (runtime-handle writer-id val)
  (mandrill-ffi:effect-json-writer-value-f64 runtime-handle writer-id val))

(defun ffi-json-writer-value-bool (runtime-handle writer-id val)
  (mandrill-ffi:effect-json-writer-value-bool runtime-handle writer-id val))

(defun ffi-json-writer-value-null (runtime-handle writer-id)
  (mandrill-ffi:effect-json-writer-value-null runtime-handle writer-id))

(defun ffi-json-writer-release (runtime-handle writer-id)
  (remhash writer-id *json-writer-trackers*)
  (mandrill-ffi:effect-json-writer-release runtime-handle writer-id))

(defun ffi-http-client-submit (runtime-handle op-id method url headers-alist body-octets timeout-ms max-response-bytes)
  (mandrill-ffi:effect-http-client-submit runtime-handle op-id method url
                                          :headers headers-alist
                                          :body body-octets
                                          :timeout-ms timeout-ms
                                          :max-response-bytes max-response-bytes))

(defun %parse-http-header-lines (headers-text)
  "Parse `name: value\n` lines produced by `mandrill_effect_http_client_take_response` into an alist."
  (when (and (stringp headers-text) (plusp (length headers-text)))
    (let ((len (length headers-text))
          (start 0)
          (pairs nil))
      (loop while (< start len) do
        (let* ((nl (or (position #\Newline headers-text :start start) len))
               (line-end (if (and (> nl start) (char= (char headers-text (1- nl)) #\Return))
                             (1- nl)
                             nl)))
          (when (> line-end start)
            (let ((colon (position #\: headers-text :start start :end line-end)))
              (when colon
                (let* ((name (subseq headers-text start colon))
                       (val (string-left-trim '(#\Space #\Tab)
                                              (subseq headers-text (1+ colon) line-end))))
                  (push (cons name val) pairs)))))
          (setf start (1+ nl))))
      (nreverse pairs))))

(defun ffi-http-client-take-response (runtime-handle handle-id)
  "Take completed HTTP/1.1 response via Rust two-phase sizing.
Returns `(values status (list http-status headers-alist body-octets))` on success."
  (multiple-value-bind (status http-status headers-text body-octets)
      (mandrill-ffi:effect-http-client-take-response runtime-handle handle-id
                                                     :headers-capacity 0
                                                     :body-capacity 0
                                                     :body-as-string nil)
    (if (= status mandrill-ffi:+mandrill-status-ok+)
        (values status (list http-status
                             (%parse-http-header-lines headers-text)
                             (or body-octets (make-empty-octets))))
        (values status nil))))

(defun ffi-http-client-release (runtime-handle handle-id)
  (mandrill-ffi:effect-http-client-release runtime-handle handle-id))

(defun %build-coalton-async-event (ev)
  "Convert a `mandrill-ffi:runtime-event` struct into a typed Coalton `AsyncEvent`."
  (coalton:call-coalton-function
   *async-event-ctor*
   (mandrill-ffi:runtime-event-kind ev)
   (mandrill-ffi:runtime-event-status ev)
   (mandrill-ffi:runtime-event-op-id ev)
   (mandrill-ffi:runtime-event-resource-id ev)
   (mandrill-ffi:runtime-event-aux-id ev)
   (mandrill-ffi:runtime-event-flags ev)
   (mandrill-ffi:runtime-event-payload-len ev)
   (mandrill-ffi:runtime-event-payload-ptr ev)
   (mandrill-ffi:runtime-event-trace-id-hi ev)
   (mandrill-ffi:runtime-event-trace-id-lo ev)))

(defun %build-error-async-event (op-id status)
  (coalton:call-coalton-function
   *async-event-ctor*
   0
   status
   op-id
   0
   0
   0
   0
   nil
   0
   0))


;;; ---------------------------------------------------------------------------
;;; 10. Bounded Console Output Helper
;;; ---------------------------------------------------------------------------

(defun format-console-line (stream-kind line max-line-bytes)
  "Write `line` to stdout (`:stdout`) or stderr (`:stderr`) strictly within `max-line-bytes`.
Returns `(cons t nil)` on success or `(cons nil err-msg)` if UTF-8 length exceeds `max-line-bytes`."
  (let ((byte-len (length (string->octets line))))
    (cond
      ((<= max-line-bytes 0)
       (cons nil "console max-line-bytes must be >= 1"))
      ((> byte-len max-line-bytes)
       (cons nil (format nil "console line (~D UTF-8 bytes) exceeds max-line-bytes (~D)"
                         byte-len max-line-bytes)))
      (t
       (let ((stream (ecase stream-kind
                       (:stdout *standard-output*)
                       (:stderr *error-output*))))
         (write-line line stream)
         (finish-output stream)
         (cons t nil))))))

;;; ---------------------------------------------------------------------------
;;; 11. Pure String & Scalar Validators / Parsers (ZERO CL Reader Attacks)
;;; ---------------------------------------------------------------------------

(defconstant +rfc4122-uuid-length+ 36)
(defconstant +ieee754-f64-max-dec-exp+ 310)
(defconstant +ieee754-f64-min-dec-exp+ -340)

(defun %ascii-hex-char-p (ch)
  (or (char<= #\0 ch #\9)
      (char<= #\a ch #\f)
      (char<= #\A ch #\F)))

(defun valid-uuid-string-p (s)
  "Validate strict RFC-4122 36-char UUID shape (`8-4-4-4-12` hex digits with `-` at 8, 13, 18, 23)."
  (and (stringp s)
       (= (length s) +rfc4122-uuid-length+)
       (loop for i from 0 below +rfc4122-uuid-length+
             for ch = (char s i)
             always (if (or (= i 8) (= i 13) (= i 18) (= i 23))
                        (char= ch #\-)
                        (%ascii-hex-char-p ch)))))

(defun valid-slug-string-p (s)
  "Validate non-empty lowercase ASCII slug (`a-z`, `0-9`, `-`, `_`)."
  (and (stringp s)
       (plusp (length s))
       (loop for ch across s
             always (or (char<= #\a ch #\z)
                        (char<= #\0 ch #\9)
                        (char= ch #\-)
                        (char= ch #\_)))))

(defun parse-f64-strict (raw)
  "Strictly parse a finite base-10 decimal/scientific floating-point number into an IEEE-754 double-float
   WITHOUT invoking `cl:read-from-string`. Returns `(cons t double-float)` or `(cons nil 0.0d0)`."
  (let* ((trimmed (string-trim '(#\Space #\Tab #\Return #\Newline) raw))
         (len (length trimmed))
         (pos 0)
         (neg nil)
         (int-val 0)
         (int-digits 0)
         (frac-val 0)
         (frac-digits 0)
         (exp-neg nil)
         (exp-val 0))
    (when (zerop len)
      (return-from parse-f64-strict (cons nil 0.0d0)))
    (let ((c0 (char trimmed 0)))
      (cond ((char= c0 #\-) (setf neg t pos 1))
            ((char= c0 #\+) (setf pos 1))))
    (loop while (< pos len)
          for d = (digit-char-p (char trimmed pos))
          while d
          do (setf int-val (+ (* int-val 10) d))
             (incf int-digits)
             (incf pos))
    (when (and (< pos len) (char= (char trimmed pos) #\.))
      (incf pos)
      (loop while (< pos len)
            for d = (digit-char-p (char trimmed pos))
            while d
            do (setf frac-val (+ (* frac-val 10) d))
               (incf frac-digits)
               (incf pos))
      (when (zerop frac-digits)
        (return-from parse-f64-strict (cons nil 0.0d0))))
    (when (zerop int-digits)
      (return-from parse-f64-strict (cons nil 0.0d0)))
    (when (and (< pos len) (let ((ec (char trimmed pos))) (or (char= ec #\e) (char= ec #\E))))
      (incf pos)
      (when (< pos len)
        (let ((sc (char trimmed pos)))
          (cond ((char= sc #\-) (setf exp-neg t) (incf pos))
                ((char= sc #\+) (incf pos)))))
      (let ((exp-digits 0))
        (loop while (< pos len)
              for d = (digit-char-p (char trimmed pos))
              while d
              do (when (< exp-val 10000)
                   (setf exp-val (+ (* exp-val 10) d)))
                 (incf exp-digits)
                 (incf pos))
        (when (zerop exp-digits)
          (return-from parse-f64-strict (cons nil 0.0d0)))))
    (unless (= pos len)
      (return-from parse-f64-strict (cons nil 0.0d0)))
    (let* ((signed-exp (if exp-neg (- exp-val) exp-val))
           (total-mantissa (+ (* int-val (expt 10 frac-digits)) frac-val)))
      (when (zerop total-mantissa)
        (return-from parse-f64-strict (cons t (if neg -0.0d0 0.0d0))))
      (let ((net-exp (- signed-exp frac-digits)))
        (let ((approx-mag (+ net-exp (max 0 (1- (+ int-digits frac-digits))))))
          (when (> approx-mag +ieee754-f64-max-dec-exp+)
            (return-from parse-f64-strict (cons nil 0.0d0)))
          (when (< approx-mag +ieee754-f64-min-dec-exp+)
            (return-from parse-f64-strict (cons t (if neg -0.0d0 0.0d0)))))
        (handler-case
            (let* ((scaled (if (>= net-exp 0)
                               (* total-mantissa (expt 10 net-exp))
                               (/ total-mantissa (expt 10 (- net-exp)))))
                   (f (float (if neg (- scaled) scaled) 1.0d0)))
              (if (or #+sbcl (sb-ext:float-nan-p f)
                      #+sbcl (sb-ext:float-infinity-p f))
                  (cons nil 0.0d0)
                  (cons t f)))
          (arithmetic-error ()
            (cons nil 0.0d0)))))))
