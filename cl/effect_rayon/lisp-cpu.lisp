;;;; cl/effect_rayon/lisp-cpu.lisp
;;;;
;;;; Bounded SBCL `sb-thread` `LispCpuPool` for pure Coalton/Lisp CPU work
;;;; (zero foreign-thread callbacks, explicit consumer sizing, cooperative suspension).

(in-package #:effect-rayon)

;; Errors, config, & stats -----------------------------------------------------

(eff:def-domain-error LispCpuError (:prefix lisp-cpu-error)
  (LispCpuInvalidConfig :string)
  (LispCpuQueueFull     :unit cl:t :message "LispCpuPool bounded queue is full")
  (LispCpuPoolClosed    :unit cl:t :message "LispCpuPool is closed"))

(coalton-toplevel

  (derive Eq)
  (define-type (LispCpuComputeError :e)
    (PoolError LispCpuError)
    (ComputeError :e)))

(eff:def-record LispCpuPoolConfig ()
  (:lcp-workers        :ufix :accessor lisp-cpu-pool-config-workers)
  (:lcp-queue-capacity :ufix :accessor lisp-cpu-pool-config-queue-capacity))

(cl:defmacro lisp-cpu-config (cl:&key workers queue)
  "Data-driven Clojure/Malli builder for `LispCpuPoolConfig` (zero magic defaults):
     (ray:lisp-cpu-config :workers 2 :queue 8)"
  (cl:unless (cl:and workers queue)
    (cl:error "ray:lisp-cpu-config requires explicit :workers and :queue (zero magic defaults)"))
  `(make-lisp-cpu-pool-config ,workers ,queue))

(eff:def-record LispCpuPoolStats ()
  (:lcs-worker-count   :ufix :accessor lisp-cpu-stats-worker-count)
  (:lcs-queue-capacity :ufix :accessor lisp-cpu-stats-queue-capacity)
  (:lcs-queued-count   :ufix :accessor lisp-cpu-stats-queued-count)
  (:lcs-active-workers :ufix :accessor lisp-cpu-stats-active-workers)
  (:lcs-completed-jobs :u64  :accessor lisp-cpu-stats-completed-jobs)
  (:lcs-failed-jobs    :u64  :accessor lisp-cpu-stats-failed-jobs)
  (:lcs-closed?        :bool :accessor lisp-cpu-stats-closed?))

(coalton-toplevel

  (declare make-lisp-cpu-pool-config (UFix * UFix -> (Result LispCpuError LispCpuPoolConfig)))
  (define (make-lisp-cpu-pool-config worker-count queue-capacity)
    (cond
      ((== worker-count 0)   (Err (LispCpuInvalidConfig "LispCpuPool worker-count must be >= 1")))
      ((== queue-capacity 0) (Err (LispCpuInvalidConfig "LispCpuPool queue-capacity must be >= 1")))
      (True                  (Ok (LispCpuPoolConfig worker-count queue-capacity)))))

  ;; Opaque `LispCpuPool` lifecycle & execution --------------------------------

  (define-type LispCpuPool (%LispCpuPool eff:RawVal))
  (define (%lisp-cpu-pool-raw p) (match p ((%LispCpuPool raw) raw)))

  (declare lisp-cpu-pool-start (LispCpuPoolConfig -> (eff:Effect :r LispCpuError LispCpuPool)))
  (define (lisp-cpu-pool-start cfg)
    (let ((w (.lcp-workers cfg))
          (cap (.lcp-queue-capacity cfg)))
      (do
        (eff:require (> w 0)   (LispCpuInvalidConfig "LispCpuPool worker-count must be >= 1"))
        (eff:require (> cap 0) (LispCpuInvalidConfig "LispCpuPool queue-capacity must be >= 1"))
        (eff:eff-sync (fn () (%LispCpuPool (lisp (-> eff:RawVal) (w cap) (pool:make-lisp-cpu-pool w cap))))))))

  (declare lisp-cpu-pool-shutdown (LispCpuPool * Boolean -> (eff:Effect :r :e Unit)))
  (define (lisp-cpu-pool-shutdown cpu-pool drain?)
    (let ((raw (%lisp-cpu-pool-raw cpu-pool))
          (closed-err LispCpuPoolClosed))
      (eff:eff-uninterruptible
       (eff:eff-sync
        (fn ()
          (progn
            (lisp (-> eff:RawVal) (raw drain? closed-err)
              (pool:lisp-cpu-pool-shutdown raw drain? closed-err))
            Unit))))))

  (declare lisp-cpu-pool-scoped (eff:Scope * LispCpuPoolConfig -> (eff:Effect :r LispCpuError LispCpuPool)))
  (define (lisp-cpu-pool-scoped sc cfg)
    (eff:acquire-release-exit
     sc
     (lisp-cpu-pool-start cfg)
     (fn (cpu-pool ex) (lisp-cpu-pool-shutdown cpu-pool (eff:exit-succeeded? ex)))))

  (declare with-lisp-cpu-pool (LispCpuPoolConfig * (LispCpuPool -> (eff:Effect :r LispCpuError :a)) -> (eff:Effect :r LispCpuError :a)))
  (define (with-lisp-cpu-pool cfg use)
    (eff:with-scope (fn (sc) (eff:eff-flat-map (lisp-cpu-pool-scoped sc cfg) use))))

  (declare lisp-cpu-pool-closed? (LispCpuPool -> (eff:Effect :r :e Boolean)))
  (define (lisp-cpu-pool-closed? cpu-pool)
    (let ((raw (%lisp-cpu-pool-raw cpu-pool)))
      (eff:eff-sync (fn () (lisp (-> Boolean) (raw) (cl:not (cl:null (pool:lisp-cpu-pool-closed-p raw))))))))

  (declare lisp-cpu-pool-stats (LispCpuPool -> (eff:Effect :r :e LispCpuPoolStats)))
  (define (lisp-cpu-pool-stats cpu-pool)
    (let ((raw (%lisp-cpu-pool-raw cpu-pool))
          (mk LispCpuPoolStats))
      (eff:eff-sync (fn () (lisp (-> LispCpuPoolStats) (raw mk) (pool:lisp-cpu-pool-stats raw mk))))))

  (declare lisp-cpu-run (LispCpuPool * (Void -> :a) -> (eff:Effect :r LispCpuError :a)))
  (define (lisp-cpu-run cpu-pool thunk)
    (let ((raw (%lisp-cpu-pool-raw cpu-pool))
          (closed-err LispCpuPoolClosed))
      (lisp (-> (eff:Effect :r LispCpuError :a)) (raw thunk closed-err)
        (rt:wrap-effect
         (rt:ast-suspend-wait
          (cl:lambda (resume-once parent-fiber)
            (cl:declare (cl:ignore parent-fiber))
            (pool:lisp-cpu-pool-submit-wait raw thunk resume-once closed-err)))))))

  (declare lisp-cpu-try-run (LispCpuPool * (Void -> :a) -> (eff:Effect :r LispCpuError :a)))
  (define (lisp-cpu-try-run cpu-pool thunk)
    (let ((raw (%lisp-cpu-pool-raw cpu-pool))
          (closed-err LispCpuPoolClosed)
          (full-err LispCpuQueueFull))
      (lisp (-> (eff:Effect :r LispCpuError :a)) (raw thunk closed-err full-err)
        (rt:wrap-effect
         (rt:ast-suspend-wait
          (cl:lambda (resume-once parent-fiber)
            (cl:declare (cl:ignore parent-fiber))
            (pool:lisp-cpu-pool-try-submit-wait raw thunk resume-once closed-err full-err)))))))

  (declare lisp-cpu-run-result (LispCpuPool * (Void -> (Result :e :a)) -> (eff:Effect :r (LispCpuComputeError :e) :a)))
  (define (lisp-cpu-run-result cpu-pool thunk)
    (do
      (res <- (eff:eff-map-error PoolError (lisp-cpu-run cpu-pool thunk)))
      (eff:eff-map-error ComputeError (eff:eff-from-result res))))

  (declare lisp-cpu-map-parallel (LispCpuPool * (:a -> :b) * (List :a) -> (eff:Effect :r LispCpuError (List :b))))
  (define (lisp-cpu-map-parallel cpu-pool f items)
    (eff:for-each-concurrent items (fn (item) (lisp-cpu-run cpu-pool (fn () (f item)))))))
