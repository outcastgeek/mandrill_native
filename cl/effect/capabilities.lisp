;;;; cl/effect/capabilities.lisp
;;;;
;;;; Core runtime handles, `RuntimeError`, `AsyncEvent`, the 17 capability
;;;; typeclasses carried in `R` of `Effect :r :e :a`, and `DefaultRuntimeEnv`.

(in-package #:effect)

(coalton-toplevel

  ;; Opaque handles ------------------------------------------------------------

  (define-type RuntimeHandle (%RuntimeHandle RawVal))
  (define-type CancellationToken (%CancellationToken RawVal))

  (define (%runtime-handle-raw h) (match h ((%RuntimeHandle raw) raw)))
  (declare runtime-handle-raw (RuntimeHandle -> RawVal))
  (define (runtime-handle-raw h)  (%runtime-handle-raw h))
  (define (%wrap-runtime-handle raw) (%RuntimeHandle raw))

  (define (%cancel-token-raw tok) (match tok ((%CancellationToken raw) raw)))
  (define (%wrap-cancel-token raw) (%CancellationToken raw))

  (declare asks-rt ((:r -> RuntimeHandle) -> (Effect :r :e RawVal)))
  (define (asks-rt getter)
    "Read the raw runtime pointer for capability `getter` from the current `Effect` environment."
    (eff-asks (fn (env) (runtime-handle-raw (getter env))))))

;; RuntimeError mirroring `MandrillStatus` (`abi.rs`) --------------------------

(def-status-error RuntimeError (:unexpected RtUnknownStatus :to-status runtime-error->status)
  (ffi:+mandrill-status-invalid-arg+           RtInvalidArg)
  (ffi:+mandrill-status-invalid-config+        RtInvalidConfig)
  (ffi:+mandrill-status-memory-underbudget+    RtMemoryUnderbudget)
  (ffi:+mandrill-status-no-slot+               RtNoSlot)
  (ffi:+mandrill-status-closed+                RtClosed)
  (ffi:+mandrill-status-timeout+               RtTimeout)
  (ffi:+mandrill-status-cancelled+             RtCancelled)
  (ffi:+mandrill-status-not-found+             RtNotFound)
  (ffi:+mandrill-status-conflict+              RtConflict)
  (ffi:+mandrill-status-unauthorized+          RtUnauthorized)
  (ffi:+mandrill-status-forbidden+             RtForbidden)
  (ffi:+mandrill-status-commit-outcome-unknown+ RtCommitOutcomeUnknown)
  (ffi:+mandrill-status-io-error+              RtIoError)
  (ffi:+mandrill-status-protocol-error+        RtProtocolError)
  (ffi:+mandrill-status-internal-defect+       RtInternalDefect)
  (ffi:+mandrill-status-abi-mismatch+          RtAbiMismatch)
  (ffi:+mandrill-status-subsystem-disabled+    RtSubsystemDisabled))

;; Zero-JSON `AsyncEvent` mirroring `MandrillEvent` ----------------------------

(def-record AsyncEvent (:prefix async-event)
  (:event-kind        :u32 :accessor async-event-kind)
  (:event-status      :i32 :accessor async-event-status)
  (:event-op-id       :u64 :accessor async-event-op-id)
  (:event-resource-id :u64 :accessor async-event-resource-id)
  (:event-aux-id      :u64 :accessor async-event-aux-id)
  (:event-flags       :u32 :accessor async-event-flags)
  (:event-payload-len :u32 :accessor async-event-payload-len)
  (:event-payload-ptr :raw :accessor async-event-payload-ptr)
  (:event-trace-id-hi :u64 :accessor %async-event-trace-id-hi)
  (:event-trace-id-lo :u64 :accessor %async-event-trace-id-lo))

(coalton-toplevel

  (declare async-event-read-octets (AsyncEvent -> Octets))
  (define (async-event-read-octets ev)
    (let ((ptr (.event-payload-ptr ev))
          (len (.event-payload-len ev)))
      (lisp (-> Octets) (ptr len) (rt:ffi-read-foreign-octets ptr len))))

  (declare async-event-read-utf8 (AsyncEvent -> String))
  (define (async-event-read-utf8 ev)
    (let ((ptr (.event-payload-ptr ev))
          (len (.event-payload-len ev)))
      (lisp (-> String) (ptr len) (rt:ffi-read-foreign-utf8 ptr len))))

  (declare async-event-release-payload (RuntimeHandle * AsyncEvent -> (Effect :r RuntimeError Unit)))
  (define (async-event-release-payload rt-handle ev)
    (let ((rid (.event-resource-id ev))
          (raw (%runtime-handle-raw rt-handle)))
      (if (== rid 0)
          (eff-unit)
          (from-ffi-rt runtime-error-from-status raw "event-release-payload"
            (fn () (lisp (-> (Result I32 Unit)) (raw rid)
                     (rt:ffi-status (rt:ffi-event-release-payload raw rid))))))))

  (define (%register-async-event-runtime)
    (let ((ctor AsyncEvent))
      (progn
        (lisp (-> RawVal) (ctor) (rt:register-async-event-ctor ctor))
        Unit)))

  ;; All 17 capability typeclasses carried in `R` ------------------------------

  (define-class (HasRuntime :r)      (runtime-handle (:r -> RuntimeHandle)))
  (define-class (HasClock :r)        (clock-handle (:r -> RuntimeHandle)))
  (define-class (HasBlocking :r)     (blocking-handle (:r -> RuntimeHandle)))
  (define-class (HasCpu :r)          (cpu-handle (:r -> RuntimeHandle)))
  (define-class (HasCancellation :r) (env-cancellation (:r -> CancellationToken)))
  (define-class (HasConfig :r)       (config-handle (:r -> RuntimeHandle)))
  (define-class (HasRandom :r)       (random-handle (:r -> RuntimeHandle)))
  (define-class (HasMetrics :r)      (metrics-handle (:r -> RuntimeHandle)))
  (define-class (HasHttpClient :r)   (http-client-handle (:r -> RuntimeHandle)))
  (define-class (HasTracing :r)      (tracing-handle (:r -> RuntimeHandle)))
  (define-class (HasOtel :r)         (otel-handle (:r -> RuntimeHandle)))
  (define-class (HasSql :r)          (sql-handle (:r -> RuntimeHandle)))
  (define-class (HasIdentity :r)     (identity-handle (:r -> RuntimeHandle)))
  (define-class (HasHtml :r)         (html-handle (:r -> RuntimeHandle)))
  (define-class (HasWeb :r)          (web-handle (:r -> RuntimeHandle)))
  (define-class (HasCms :r)          (cms-handle (:r -> RuntimeHandle)))
  (define-class (HasI18n :r)         (i18n-handle (:r -> RuntimeHandle))))

;; Core Runtime Environment (intentionally omits optional subsystem caps) ------

(def-env DefaultRuntimeEnv ()
  :ctor make-default-runtime-env
  :capabilities (:runtime :clock :cancellation :config :random :metrics :http-client))

(cl:eval-when (:load-toplevel :execute)
  (coalton (%register-async-event-runtime)))
