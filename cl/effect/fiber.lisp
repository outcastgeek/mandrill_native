;;;; cl/effect/fiber.lisp
;;;;
;;;; Cooperative SBCL `sb-thread` FiberScheduler pulling Rust's regional `PreparedQueue`
;;;; event ring via `mandrill-ffi:runtime-wait-batch` (ZERO foreign-thread callbacks),
;;;; plus `RuntimeHandle` lifecycle, `MemoryStats`, `ShutdownReport`, and `run-budget-effect`.

(in-package #:effect)

(coalton-toplevel

  ;; Fiber types & reports -----------------------------------------------------

  (derive Eq Ord)
  (define-type FiberId (FiberId U64))

  (define-type (Fiber :e :a) (%Fiber RawVal))
  (define (%fiber-raw fib) (match fib ((%Fiber raw) raw)))
  (define (%wrap-fiber raw) (%Fiber raw)))

(def-enum FiberStatus (:prefix fiber-status :code-type :i32
                       :json cl:nil :sql cl:nil :html cl:nil)
  (FiberReady     :ready     :code rt:+fiber-status-ready+)
  (FiberRunning   :running   :code rt:+fiber-status-running+)
  (FiberSuspended :suspended :code rt:+fiber-status-suspended+)
  (FiberDone      :done      :code rt:+fiber-status-done+))

(def-record MemoryStats (:prefix memory-stats)
  (:root-committed       :u64)
  (:active-payload       :u64)
  (:active-backing       :u64)
  (:active-allocations   :u64)
  (:rejected-allocations :u64)
  (:program-live-payload :u64)
  (:aws-lc-calls         :u64))

(def-record ShutdownReport (:prefix shutdown-report)
  (:leaked-bytes       :u64)
  (:unsettled-handles  :u64)
  (:audited-partitions :u32)
  (:shutdown-status    :i32 :accessor shutdown-report-status))

(def-record InFlightFiber (:prefix inflight-fiber :eq cl:t)
  (:id            :u64)
  (:status        FiberStatus)
  (:pending-op-id :u64)
  (:age-ms        :u64)
  (:trace-id-hi   :u64)
  (:trace-id-lo   :u64)
  (:span-depth    :ufix))

(def-record SchedulerConfig
    (:accessors cl:nil
     :builder scheduler-config)
  (:worker-count    :ufix :arg :workers :default 1)
  (:poll-batch-size :ufix :arg :batch   :default 16)
  (:poll-timeout-ms :u32  :arg :poll-ms :default (effect:ms 25 ms)))

(coalton-toplevel

  (declare shutdown-report-clean? (ShutdownReport -> Boolean))
  (define (shutdown-report-clean? r)
    (and (== (.leaked-bytes r) 0)
         (== (.unsettled-handles r) 0)
         (== (.shutdown-status r) 0)))

  ;; Rust runtime lifecycle ----------------------------------------------------

  (declare runtime-create (RawVal -> (Result RuntimeError RuntimeHandle)))
  (define (runtime-create budget-plist)
    (match (lisp (-> (Result I32 RawVal)) (budget-plist)
             (rt:ffi-result (rt:ffi-runtime-create budget-plist)))
      ((Ok raw) (Ok (%wrap-runtime-handle raw)))
      ((Err st) (Err (runtime-error-from-status st "runtime-create")))))

  (declare runtime-destroy (RuntimeHandle -> (Result RuntimeError ShutdownReport)))
  (define (runtime-destroy rt-handle)
    (let ((raw (%runtime-handle-raw rt-handle)))
      (match (lisp (-> (Result I32 RawVal)) (raw)
               (rt:ffi-result (rt:ffi-runtime-destroy raw)))
        ((Err st) (Err (runtime-error-from-status st "runtime-destroy")))
        ((Ok rep)
         (if (lisp (-> Boolean) (rep) (cl:not (cl:null rep)))
             (Ok (ShutdownReport
                  (lisp (-> U64) (rep) (cl:or (cl:getf rep :leaked-bytes) 0))
                  (lisp (-> U64) (rep) (cl:or (cl:getf rep :unsettled-handles) 0))
                  (lisp (-> U32) (rep) (cl:or (cl:getf rep :audited-partitions) 0))
                  (lisp (-> I32) (rep) (cl:or (cl:getf rep :status) 0))))
             (Err (RtInternalDefect "runtime-destroy returned empty report")))))))

  (declare with-runtime
           (RawVal * (RuntimeHandle -> (Effect :r RuntimeError :a))
            -> (Effect :r RuntimeError (Tuple :a ShutdownReport))))
  (define (with-runtime budget-plist use-fn)
    "Bracket creating a `RuntimeHandle` from `budget-plist` and destroying it uninterruptibly on every `Exit`, returning `(Tuple result shutdown-report)`."
    (do
      (rep-ref <- (eff-sync (fn () (lisp (-> RawVal) () (rt:make-ref-state cl:nil)))))
      (res <- (eff-bracket
               (eff-from-result (runtime-create budget-plist))
               (fn (rt-h _)
                 (eff-sync (fn ()
                             (let ((d-res (runtime-destroy rt-h)))
                               (lisp (-> Unit) (rep-ref d-res)
                                 (cl:progn (rt:ref-set rep-ref (cl:cons cl:t d-res)) rt:*coalton-unit*))))))
               use-fn))
      (raw-rep <- (eff-sync (fn () (lisp (-> RawVal) (rep-ref) (rt:ref-get rep-ref)))))
      (if (lisp (-> Boolean) (raw-rep) (cl:not (cl:null raw-rep)))
          (match (lisp (-> (Result RuntimeError ShutdownReport)) (raw-rep) (cl:cdr raw-rep))
            ((Ok report) (eff-succeed (Tuple res report)))
            ((Err d-err) (eff-fail d-err)))
          (eff-fail (RtInternalDefect "with-runtime: runtime-destroy did not run")))))

  (declare runtime-memory-report (RuntimeHandle -> (Result RuntimeError MemoryStats)))
  (define (runtime-memory-report rt-handle)
    (let ((raw (%runtime-handle-raw rt-handle)))
      (match (lisp (-> (Result I32 RawVal)) (raw)
               (rt:ffi-result (rt:ffi-runtime-memory-report raw)))
        ((Err st) (Err (runtime-error-from-status st "runtime-memory-report")))
        ((Ok stats)
         (Ok (MemoryStats
              (lisp (-> U64) (stats) (cl:or (cl:getf stats :root-committed-bytes) 0))
              (lisp (-> U64) (stats) (cl:or (cl:getf stats :active-payload-bytes) 0))
              (lisp (-> U64) (stats) (cl:or (cl:getf stats :active-backing-bytes) 0))
              (lisp (-> U64) (stats) (cl:or (cl:getf stats :active-allocations) 0))
              (lisp (-> U64) (stats) (cl:or (cl:getf stats :rejected-allocations) 0))
              (lisp (-> U64) (stats) (cl:or (cl:getf stats :program-live-payload-bytes) 0))
              (lisp (-> U64) (stats) (cl:or (cl:getf stats :aws-lc-allocation-calls) 0))))))))

  (declare runtime-request-shutdown (RuntimeHandle -> (Result RuntimeError Unit)))
  (define (runtime-request-shutdown rt-handle)
    (let ((raw (%runtime-handle-raw rt-handle)))
      (match (lisp (-> (Result I32 Unit)) (raw)
               (rt:ffi-status (rt:ffi-runtime-request-shutdown raw)))
        ((Ok _)   (Ok Unit))
        ((Err st) (Err (runtime-error-from-status st "runtime-request-shutdown"))))))

  ;; Cooperative FiberScheduler ------------------------------------------------

  (define-type FiberScheduler (%FiberScheduler RawVal))
  (define (%scheduler-raw s) (match s ((%FiberScheduler raw) raw)))

  (declare scheduler-create (RuntimeHandle * SchedulerConfig -> (Result RuntimeError FiberScheduler)))
  (define (scheduler-create rt-handle cfg)
    (let ((w (.worker-count cfg))
          (b (.poll-batch-size cfg))
          (tm (.poll-timeout-ms cfg))
          (rt-raw (%runtime-handle-raw rt-handle)))
      (cond
        ((== w 0)  (Err (RtInvalidConfig "scheduler worker-count must be >= 1")))
        ((== b 0)  (Err (RtInvalidConfig "scheduler poll-batch-size must be >= 1")))
        ((== tm 0) (Err (RtInvalidConfig "scheduler poll-timeout-ms must be >= 1")))
        (True
         (Ok (%FiberScheduler
              (lisp (-> RawVal) (rt-raw w b tm)
                (rt:make-scheduler rt-raw w b tm))))))))

  (declare scheduler-start (FiberScheduler -> Boolean))
  (define (scheduler-start sched)
    (let ((raw (%scheduler-raw sched)))
      (lisp (-> Boolean) (raw) (cl:not (cl:null (rt:scheduler-start raw))))))

  (declare scheduler-stop (FiberScheduler * Boolean -> Boolean))
  (define (scheduler-stop sched request-rt-shutdown)
    (let ((raw (%scheduler-raw sched)))
      (lisp (-> Boolean) (raw request-rt-shutdown)
        (cl:not (cl:null (rt:scheduler-stop raw request-rt-shutdown))))))

  (declare scheduler-running? (FiberScheduler -> Boolean))
  (define (scheduler-running? sched)
    (let ((raw (%scheduler-raw sched)))
      (lisp (-> Boolean) (raw) (cl:not (cl:null (rt:scheduler-running-p raw))))))

  (declare scheduler-runtime-handle (FiberScheduler -> RuntimeHandle))
  (define (scheduler-runtime-handle sched)
    (let ((raw (%scheduler-raw sched)))
      (%wrap-runtime-handle (lisp (-> RawVal) (raw) (rt:scheduler-runtime-handle raw)))))

  (declare scheduler-run-effect (FiberScheduler * (Effect :r :e :a) * :r -> (Exit :e :a)))
  (define (scheduler-run-effect sched eff env)
    (let ((raw (%scheduler-raw sched)))
      (lisp (-> (Exit :e :a)) (raw eff env)
        (rt:scheduler-run-effect raw eff env))))

  (declare scheduler-register-unsolicited-handler (FiberScheduler * (RawVal -> Unit) -> Unit))
  (define (scheduler-register-unsolicited-handler sched handler-fn)
    (let ((raw (%scheduler-raw sched)))
      (progn
        (lisp (-> RawVal) (raw handler-fn)
          (rt:scheduler-register-unsolicited-handler
           raw
           (cl:lambda (ev) (coalton:call-coalton-function handler-fn ev))))
        Unit)))

  (declare scheduler-register-otlp-handler (FiberScheduler * (RawVal -> Unit) -> Unit))
  (define (scheduler-register-otlp-handler sched handler-fn)
    (let ((raw (%scheduler-raw sched)))
      (progn
        (lisp (-> RawVal) (raw handler-fn)
          (rt:scheduler-register-otlp-handler
           raw
           (cl:lambda (ev) (coalton:call-coalton-function handler-fn ev))))
        Unit)))

  (declare scheduler-set-trace-fibers (FiberScheduler * Boolean -> Unit))
  (define (scheduler-set-trace-fibers sched enabled?)
    "Enable or disable trace-correlated `effect::fiber` lifecycle debug logs on SCHED."
    (let ((raw (%scheduler-raw sched)))
      (progn
        (lisp (-> RawVal) (raw enabled?)
          (rt:scheduler-set-trace-fibers raw enabled?))
        Unit)))

  (declare %decode-inflight-fiber-rows (RawVal -> (List InFlightFiber)))
  (define (%decode-inflight-fiber-rows raw-rows)
    (let ((mk InFlightFiber)
          (dec-st (fn (c) (opt-or FiberReady (fiber-status-from-code c)))))
      (lisp (-> (List InFlightFiber)) (raw-rows mk dec-st)
        (cl:let ((acc (coalton:coalton coalton:Nil)))
          (cl:dolist (row (cl:reverse raw-rows) acc)
            (cl:setf acc
                     (coalton:call-coalton-function
                      coalton:Cons
                      (coalton:call-coalton-function
                       mk
                       (cl:nth 0 row)
                       (coalton:call-coalton-function dec-st (cl:nth 1 row))
                       (cl:nth 2 row)
                       (cl:nth 3 row)
                       (cl:nth 4 row)
                       (cl:nth 5 row)
                       (cl:nth 6 row))
                      acc)))))))

  (declare scheduler-inflight-fibers (FiberScheduler -> (List InFlightFiber)))
  (define (scheduler-inflight-fibers sched)
    "Snapshot all active in-flight CL fibers/tasks on SCHED."
    (let ((raw (%scheduler-raw sched)))
      (%decode-inflight-fiber-rows
       (lisp (-> RawVal) (raw) (rt:scheduler-inflight-fibers raw)))))

  (declare inflight-fibers (Void -> (Effect :r :e (List InFlightFiber))))
  (define (inflight-fibers)
    "Snapshot all active in-flight CL fibers/tasks on the current fiber's active `FiberScheduler`."
    (let ((dec %decode-inflight-fiber-rows))
      (lisp (-> (Effect :r :e (List InFlightFiber))) (dec)
        (rt:wrap-effect
         (rt:ast-with-fiber-ctx
          (cl:lambda (fiber)
            (cl:let* ((sched (rt:fiber-scheduler fiber))
                      (rows (cl:if sched (rt:scheduler-inflight-fibers sched) cl:nil)))
              (rt:wrap-effect
               (rt:ast-pure (coalton:call-coalton-function dec rows))))))))))

  (declare await-runtime-op ((:r * U64 -> I32) -> (Effect :r :e AsyncEvent)))
  (define (await-runtime-op submit-fn)
    (eff-map (fn (raw-ev) (lisp (-> AsyncEvent) (raw-ev) raw-ev))
             (eff-suspend-async submit-fn))))

(def-ffi-effect scheduler-submit-ping ((aux-id :u64) -> AsyncEvent)
  :async cl:t :cap HasRuntime :handle runtime-handle
  :err RuntimeError :err-fn runtime-error-from-status :ctx "runtime-submit-ping"
  :lisp (rt:ffi-runtime-submit-ping rt-raw op-id aux-id))

(coalton-toplevel

  (declare run-effect-with-runtime (RuntimeHandle * SchedulerConfig * (Effect :r :e :a) * :r -> (Result RuntimeError (Exit :e :a))))
  (define (run-effect-with-runtime rt-handle cfg eff env)
    (do
      (sched <- (scheduler-create rt-handle cfg))
      (progn
        (scheduler-start sched)
        (let ((res (scheduler-run-effect sched eff env)))
          (progn
            (scheduler-stop sched False)
            (Ok res))))))

  (declare run-budget-with-config (RawVal * SchedulerConfig * (RuntimeHandle * CancellationToken -> :r) * (Effect :r :e :a) -> (Result RuntimeError (Tuple (Exit :e :a) ShutdownReport))))
  (define (run-budget-with-config budget-plist cfg make-env eff)
    "Create runtime, execute `eff` on cooperative scheduler configured by `cfg`, destroy cleanly, return `(Tuple exit report)`."
    (do
      (rt-h <- (runtime-create budget-plist))
      (let cancel-tok = (%wrap-cancel-token (lisp (-> RawVal) () (rt:make-cancellation-token))))
      (let run-res    = (run-effect-with-runtime rt-h cfg eff (make-env rt-h cancel-tok)))
      (let destroy-res = (runtime-destroy rt-h))
      (match (Tuple run-res destroy-res)
        ((Tuple (Err run-err) _)           (Err run-err))
        ((Tuple (Ok _)        (Err d-err)) (Err d-err))
        ((Tuple (Ok exit-val) (Ok report)) (Ok (Tuple exit-val report))))))

  (declare run-budget-effect (RawVal * UFix * UFix * U32 * (RuntimeHandle * CancellationToken -> :r) * (Effect :r :e :a) -> (Result RuntimeError (Tuple (Exit :e :a) ShutdownReport))))
  (define (run-budget-effect budget-plist workers batch-size poll-ms make-env eff)
    "Create runtime, execute `eff` on cooperative scheduler, destroy cleanly, return `(Tuple exit report)`."
    (run-budget-with-config budget-plist (SchedulerConfig workers batch-size poll-ms) make-env eff)))

(rt:defmacro! run-budget (cl:&key budget scheduler workers batch poll-ms env effect)
  "Data-driven Clojure/Malli runner creating a runtime from `:budget`, executing `:effect` on
   `:scheduler` (a `SchedulerConfig`, `(scheduler-config ...)`, or inline `(:workers ... :batch ... :poll-ms ...)`)
   with `:env` constructor, and auditing 0-leak teardown:
     (eff:run-budget :budget b :scheduler (eff:scheduler-config :workers 2 :batch 16 :poll-ms 25)
                     :env eff:make-default-runtime-env :effect prog)"
  (cl:unless budget (cl:error "run-budget requires explicit :budget"))
  (cl:unless env    (cl:error "run-budget requires explicit :env"))
  (cl:unless effect (cl:error "run-budget requires explicit :effect"))
  (cl:cond
    ((cl:and scheduler (cl:or workers batch poll-ms))
     (cl:error "run-budget: pass either :scheduler OR (:workers :batch :poll-ms), not both"))
    ((cl:and (cl:consp scheduler) (cl:keywordp (cl:first scheduler)))
     (cl:let ((w (cl:getf scheduler :workers))
              (b (cl:getf scheduler :batch))
              (p (cl:getf scheduler :poll-ms)))
       (cl:unless (cl:and w b p)
         (cl:error "run-budget :scheduler plist requires :workers, :batch, and :poll-ms, got ~S" scheduler))
       `(effect:run-budget-effect ,budget ,w ,b ,p ,env ,effect)))
    (scheduler
     `(effect:run-budget-with-config ,budget ,scheduler ,env ,effect))
    ((cl:and workers batch poll-ms)
     `(effect:run-budget-effect ,budget ,workers ,batch ,poll-ms ,env ,effect))
    (cl:t
     (cl:error "run-budget requires :scheduler (or explicit :workers, :batch, and :poll-ms)"))))
