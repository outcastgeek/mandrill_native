;;;; cl/mer/db.lisp
;;;;
;;;; Pyramid DB Integration standing strictly on Turso native MVCC (`BEGIN CONCURRENT`):
;;;; `MerDbConfig`, typed `mvcc-conflict-error` / `commit-outcome-unknown-error`,
;;;; request-bag binding (`request-db-config` / `request-bind-db-config`), lazy
;;;; reified `request-dbsession`, `tm-tween` (uninterruptible commit + async rollback),
;;;; and `retry-tween` (retries ONLY definite MVCC conflicts, NEVER `CommitOutcomeUnknown`).

(cl:in-package #:mer-db)

(eff:def-record MerDbConfig (:prefix mer-db)
  (:pool                   sql:SqlPool)
  (:tx-mode                sql:SqlTxMode)
  (:retry-max-attempts     :u32)
  (:read-only-safe-methods :bool :accessor mer-db-read-only-safe-methods?))

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defun %resolve-db-tx-mode (raw)
    (cl:case raw
      (:concurrent 'sql:TxConcurrent)
      (:deferred   'sql:TxDeferred)
      (:immediate  'sql:TxImmediate)
      (:exclusive  'sql:TxExclusive)
      (cl:otherwise
       (cl:if (cl:keywordp raw)
              (cl:error "Unknown mer-db:db-config :tx mode ~S (allowed: :concurrent :deferred :immediate :exclusive)" raw)
              raw))))

  (cl:defun %resolve-db-bool (raw)
    (cl:cond
      ((cl:member raw '(cl:t coalton:True :true) :test #'cl:eq) 'coalton:True)
      ((cl:member raw '(cl:nil coalton:Nil coalton:False :false) :test #'cl:eq) 'coalton:False)
      (cl:t raw))))

(cl:defmacro db-config (cl:&rest plist)
  "Data-driven Turso MVCC `MerDbConfig` builder (zero magic defaults):
   `(db-config :pool pool :tx-mode :concurrent :retry-max-attempts 3 :read-only-safe-methods True)`."
  (cl:unless (cl:evenp (cl:length plist))
    (cl:error "mer-db:db-config expects an even keyword plist, got ~S" plist))
  (cl:let ((pool-expr cl:nil) (has-pool cl:nil)
           (tx-expr cl:nil)   (has-tx cl:nil)
           (ret-expr cl:nil)  (has-ret cl:nil)
           (ro-expr cl:nil)   (has-ro cl:nil))
    (cl:loop for (k v) on plist by #'cl:cddr do
      (cl:case k
        (:pool                   (cl:setf pool-expr v has-pool cl:t))
        (:tx-mode                (cl:setf tx-expr (%resolve-db-tx-mode v) has-tx cl:t))
        (:retry-max-attempts     (cl:setf ret-expr v has-ret cl:t))
        (:read-only-safe-methods (cl:setf ro-expr (%resolve-db-bool v) has-ro cl:t))
        (cl:otherwise
         (cl:error "Unknown mer-db:db-config key ~S (allowed: :pool :tx-mode :retry-max-attempts :read-only-safe-methods)" k))))
    (cl:unless has-pool (cl:error "mer-db:db-config requires explicit :pool"))
    (cl:unless has-tx   (cl:error "mer-db:db-config requires explicit :tx-mode (:concurrent/:deferred/:immediate/:exclusive)"))
    (cl:unless has-ret  (cl:error "mer-db:db-config requires explicit :retry-max-attempts (>= 1; zero magic defaults)"))
    (cl:unless has-ro   (cl:error "mer-db:db-config requires explicit :read-only-safe-methods (True/False)"))
    `(%make-mer-db-config ,pool-expr ,tx-expr ,ret-expr ,ro-expr)))

(coalton-toplevel

  (declare %make-mer-db-config (sql:SqlPool * sql:SqlTxMode * U32 * Boolean -> (Result mer:MerError MerDbConfig)))
  (define (%make-mer-db-config pool tx-mode retry-max-attempts read-only-safe-methods?)
    (if (== retry-max-attempts 0)
        (Err (mer:HttpInternalServerError "db-config: retry-max-attempts must be >= 1"))
        (Ok (MerDbConfig pool tx-mode retry-max-attempts read-only-safe-methods?))))

  ;; Request-Bag Config Binding & Error Mapping --------------------------------

  (define %db-cfg-bag-key       "mer:cfg:db")
  (define %dbsession-bag-key    "mer:dbsession")
  (define %mvcc-conflict-marker "[MER_MVCC_CONFLICT]")
  (define %commit-unknown-marker "CommitOutcomeUnknown")

  (declare request-db-config ((mer:MerRequest :ctx) -> (Optional MerDbConfig)))
  (define (request-db-config req)
    (match (mer:request-reified-get req %db-cfg-bag-key)
      ((None) None)
      ((Some raw) (Some (lisp (-> MerDbConfig) (raw) raw)))))

  (declare request-bind-db-config ((mer:MerRequest :ctx) * MerDbConfig -> Unit))
  (define (request-bind-db-config req cfg)
    (mer:request-reified-set req %db-cfg-bag-key (lisp (-> eff:RawVal) (cfg) cfg)))

  (declare sql-error->mer-error (sql:SqlError -> mer:MerError))
  (define (sql-error->mer-error err)
    "Map `SqlError` -> `MerError`, preserving typed `HttpMvccConflict` and `HttpCommitOutcomeUnknown`."
    (match err
      ((sql:SqlMvccConflict msg)         (mer:HttpMvccConflict msg))
      ((sql:SqlCommitOutcomeUnknown msg) (mer:HttpCommitOutcomeUnknown msg))
      ((sql:SqlMemoryUnderbudget msg)    (mer:HttpServiceUnavailable msg))
      ((sql:SqlProtocolError msg)        (mer:HttpInternalServerError msg))
      ((sql:SqlDecodeError msg)          (mer:HttpInternalServerError msg))
      ((sql:SqlMigrationError msg)       (mer:HttpInternalServerError msg))
      (_ (mer:status-code->mer-error (sql:sql-error->status err) (sql:sql-error-message err)))))

  (define (%is-commit-outcome-unknown? err)
    (match err
      ((mer:HttpCommitOutcomeUnknown _) True)
      ((mer:HttpInternalServerError msg) (eff:str-contains? msg %commit-unknown-marker))
      (_ False)))

  (define (%is-retryable-mvcc-conflict? err)
    (if (%is-commit-outcome-unknown? err)
        False
        (match err
          ((mer:HttpMvccConflict _) True)
          ((mer:HttpConflict msg)
           (and (eff:str-contains? msg %mvcc-conflict-marker)
                (not (eff:str-contains? msg %commit-unknown-marker))))
          (_ False))))

  (declare %get-reified-tx ((mer:MerRequest :ctx) -> (Optional sql:SqlTx)))
  (define (%get-reified-tx req)
    (match (mer:request-reified-get req %dbsession-bag-key)
      ((None) None)
      ((Some raw) (lisp (-> (Optional sql:SqlTx)) (raw) raw))))

  (declare %set-reified-tx ((mer:MerRequest :ctx) * (Optional sql:SqlTx) -> Unit))
  (define (%set-reified-tx req opt-tx)
    (mer:request-reified-set req %dbsession-bag-key (lisp (-> eff:RawVal) (opt-tx) opt-tx)))

  (define (%clear-reified-tx req) (%set-reified-tx req None))

  (define (%take-reified-tx req)
    (let ((existing (%get-reified-tx req)))
      (progn (%clear-reified-tx req) existing)))

  (define (%safe-read-only-method? req)
    (match (mer:request-method req)
      ((srv:MethodGet)  True)
      ((srv:MethodHead) True)
      (_                False)))

  (declare %effective-tx-mode (MerDbConfig * (mer:MerRequest :ctx) -> sql:SqlTxMode))
  (define (%effective-tx-mode cfg req)
    (if (and (.read-only-safe-methods cfg) (%safe-read-only-method? req))
        sql:TxDeferred
        (.tx-mode cfg)))

  ;; Lazy Reified request-dbsession --------------------------------------------

  (declare request-dbsession (eff:HasSql :r => MerDbConfig * (mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError sql:SqlTx)))
  (define (request-dbsession cfg req)
    (match (%get-reified-tx req)
      ((Some active-tx) (eff:eff-succeed active-tx))
      ((None)
       (do
         (tx <- (eff:eff-map-error sql-error->mer-error
                                   (sql:tx-begin-with-mode (.pool cfg) (%effective-tx-mode cfg req))))
         (_ <- (eff:eff-sync (fn () (%set-reified-tx req (Some tx)))))
         (eff:eff-succeed tx)))))

  ;; Pyramid Transaction Manager Tween (Turso MVCC) ----------------------------

  (define (%rollback-and-reemit tx body-exit)
    (eff:eff-fold-cause
     (sql:tx-rollback tx)
     (fn (rb-exit)
       (match rb-exit
         ((eff:Succeeded _) (eff:eff-from-exit body-exit))
         ((eff:Failed rb-err)
          (eff:eff-from-exit
           (eff:FinalizationFailed (eff:cat "mer-db:tm-tween async rollback failed: "
                                            (sql:sql-error-message rb-err)))))
         ((eff:Defected msg)
          (eff:eff-from-exit
           (eff:FinalizationFailed (eff:cat "mer-db:tm-tween async rollback defected: " msg))))
         ((eff:Interrupted)
          (eff:eff-from-exit (eff:FinalizationFailed "mer-db:tm-tween async rollback interrupted")))
         ((eff:FinalizationFailed msg)
          (eff:eff-from-exit (eff:FinalizationFailed msg)))))))

  (declare tm-tween-factory
           (eff:HasSql :r
            => MerDbConfig
            -> (((mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError (ring:RingResponse :r)))
                -> ((mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError (ring:RingResponse :r))))))
  (define (tm-tween-factory _cfg)
    (fn (next-handler)
      (fn (req)
        (do
          (_ <- (eff:eff-check-interrupt))
          (eff:eff-uninterruptible
           (eff:eff-fold-cause
            (eff:eff-interruptible (next-handler req))
            (fn (body-exit)
              (match (%take-reified-tx req)
                ((None) (eff:eff-from-exit body-exit))
                ((Some tx)
                 (match body-exit
                   ((eff:Succeeded resp)
                    (eff:eff-map (fn (_) resp)
                                 (eff:eff-map-error sql-error->mer-error (sql:tx-commit tx))))
                   (_ (%rollback-and-reemit tx body-exit))))))))))))

  (declare tm-tween (eff:HasSql :r => MerDbConfig -> (mer:TweenSpec :r :ctx)))
  (define (tm-tween cfg)
    (mer::%make-tween-spec
     "mer-db:tm-tween" (singleton mer:tween-excview) (singleton mer:tween-ingress)
     (tm-tween-factory cfg)))

  ;; Explicit Turso MVCC Conflict Retry Tween ----------------------------------

  (declare %retry-route-label ((mer:MerRequest :ctx) -> String))
  (define (%retry-route-label req)
    (let ((rname (mer:request-route-name req)))
      (if (eff:non-empty? rname)
          rname
          (let ((uri (ring:req-uri (mer:request-ring req))))
            (lisp (-> String) (uri)
              (cl:let ((qpos (cl:and (cl:stringp uri) (cl:position #\? uri))))
                (cl:cond
                  ((cl:not (cl:stringp uri)) "/")
                  (qpos (cl:subseq uri 0 qpos))
                  (cl:t uri))))))))

  (declare %emit-retry-tween-log
           (MerDbConfig * (mer:MerRequest :ctx) * effect-otel:OtelLogLevel * String * U32 * U32
            -> (eff:Effect :r :e Unit)))
  (define (%emit-retry-tween-log cfg req level event-name attempt max-attempts)
    (let ((rt-h (sql::%sql-pool-rt (.pool cfg)))
          (route-label (%retry-route-label req)))
      (do
        (tok <- (eff:cancellation-new))
        (let otel-env = (effect-otel:make-otel-runtime-env rt-h tok))
        (allowed? <- (eff:eff-sync
                      (fn ()
                        (match (eff:run-effect-sync
                                (the (eff:Effect effect-otel:OtelRuntimeEnv eff:RuntimeError Boolean)
                                     (effect-otel:otel-filter-allows? "mer::retry_tween" level))
                                otel-env)
                          ((eff:Succeeded ok?) ok?)
                          (_ False)))))
        (if allowed?
            (do
              (quad <- (lisp (-> (eff:Effect :r :e (Tuple (Tuple U64 U64) (Tuple U64 U64)))) ()
                         (effect-internal:wrap-effect
                          (effect-internal:ast-with-fiber-ctx
                           (cl:lambda (fiber)
                             (cl:multiple-value-bind (hi lo sid parent-sid)
                                 (effect-internal::%fiber-active-trace-quad fiber)
                               (effect-internal:wrap-effect
                                (effect-internal:ast-pure
                                 (coalton:call-coalton-function
                                  coalton-prelude:Tuple
                                  (coalton:call-coalton-function coalton-prelude:Tuple hi lo)
                                  (coalton:call-coalton-function coalton-prelude:Tuple sid parent-sid))))))))))
              (match quad
                ((Tuple (Tuple hi lo) (Tuple sid parent-sid))
                 (let ((msg (eff:cat "attempt=" (eff:u64->string (lisp (-> U64) (attempt) attempt))
                                     " max_attempts=" (eff:u64->string (lisp (-> U64) (max-attempts) max-attempts))
                                     " route=" route-label)))
                   (eff:eff-void
                    (eff:eff-sync
                     (fn ()
                       (eff:run-effect-sync
                        (the (eff:Effect effect-otel:OtelRuntimeEnv eff:RuntimeError Unit)
                             (effect-otel:otel-log-structured
                              level "mer::retry_tween" event-name msg hi lo sid parent-sid))
                        otel-env))))))))
            (eff:eff-unit)))))

  (define (%retry-mvcc-loop cfg attempt max-attempts next-handler req)
    (do
      (_ <- (eff:eff-sync (fn () (%clear-reified-tx req))))
      (eff:eff-fold-cause
       (next-handler req)
       (fn (ex)
         (match ex
           ((eff:Succeeded resp) (eff:eff-succeed resp))
           ((eff:Failed e)
            (cond
              ((%is-commit-outcome-unknown? e)
               (do
                 (_ <- (%emit-retry-tween-log
                        cfg req effect-otel:OtelLogError
                        "mer.tx.commit_outcome_unknown"
                        attempt max-attempts))
                 (eff:eff-fail e)))
              ((and (%is-retryable-mvcc-conflict? e) (< attempt max-attempts))
               (do
                 (_ <- (%emit-retry-tween-log
                        cfg req effect-otel:OtelLogWarn
                        "mer.tx.retry"
                        attempt max-attempts))
                 (_ <- (eff:eff-sync (fn () (%clear-reified-tx req))))
                 (%retry-mvcc-loop cfg (+ attempt 1) max-attempts next-handler req)))
              (True (eff:eff-fail e))))
           (_ (eff:eff-from-exit ex)))))))

  (declare retry-tween-factory
           (MerDbConfig
            -> (((mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError (ring:RingResponse :r)))
                -> ((mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError (ring:RingResponse :r))))))
  (define (retry-tween-factory cfg)
    (let ((max-attempts (.retry-max-attempts cfg)))
      (fn (next-handler)
        (fn (req)
          (if (== max-attempts 0)
              (eff:eff-fail (mer:HttpInternalServerError "mer-db:retry-tween: retry-max-attempts must be >= 1"))
              (%retry-mvcc-loop cfg 1 max-attempts next-handler req))))))

  (declare retry-tween (MerDbConfig -> (mer:TweenSpec :r :ctx)))
  (define (retry-tween cfg)
    (mer::%make-tween-spec
     "mer-db:retry-tween" (singleton "mer-db:tm-tween") (singleton mer:tween-ingress)
     (retry-tween-factory cfg)))

  ;; Unified Composed Turso MVCC Tween (`retry-tween` over `tm-tween`) ---------

  (declare mvcc-tween (eff:HasSql :r => MerDbConfig -> (mer:TweenSpec :r :ctx)))
  (define (mvcc-tween cfg)
    "Single composed Pyramid DB tween: Turso MVCC conflict retry outside `tm-tween` commit/rollback."
    (mer::%make-tween-spec
     "mer-db:mvcc-tween" (singleton mer:tween-excview) (singleton mer:tween-ingress)
     (fn (next-handler)
       ((retry-tween-factory cfg) ((tm-tween-factory cfg) next-handler)))))

  (declare mvcc-tween-from-request (eff:HasSql :r => Void -> (mer:TweenSpec :r :ctx)))
  (define (mvcc-tween-from-request)
    "Request-bound composed Turso MVCC tween reading `MerDbConfig` from the router-bound request bag."
    (mer::%make-tween-spec
     "mer-db:mvcc-tween" (singleton mer:tween-excview) (singleton mer:tween-ingress)
     (fn (next-handler)
       (fn (req)
         (match (request-db-config req)
           ((None)     (next-handler req))
           ((Some cfg) (((retry-tween-factory cfg) ((tm-tween-factory cfg) next-handler)) req)))))))

  (declare mvcc-tween-from-env-mode (sql:SqlTxMode * U32 * Boolean -> (mer:TweenSpec mer:MerEnv :ctx)))
  (define (mvcc-tween-from-env-mode tx-mode retry-max-attempts read-only-safe-methods?)
    "Composed Turso MVCC tween with explicit `tx-mode`, resolving `MerDbConfig` from `req` or `MerEnv`'s `SqlPool`."
    (mer::%make-tween-spec
     "mer-db:mvcc-tween" (singleton mer:tween-excview) (singleton mer:tween-ingress)
     (fn (next-handler)
       (fn (req)
         (match (request-db-config req)
           ((Some cfg)
            (((retry-tween-factory cfg) ((tm-tween-factory cfg) next-handler)) req))
           ((None)
            (do
              (env <- (eff:eff-ask))
              (match (mer:mer-env-sql-pool env)
                ((None) (next-handler req))
                ((Some pool)
                 (do
                   (cfg <- (eff:eff-from-result
                            (%make-mer-db-config pool tx-mode retry-max-attempts read-only-safe-methods?)))
                   (_ <- (eff:eff-sync (fn () (request-bind-db-config req cfg))))
                   (((retry-tween-factory cfg) ((tm-tween-factory cfg) next-handler)) req)))))))))))

  (declare mvcc-tween-from-env (U32 * Boolean -> (mer:TweenSpec mer:MerEnv :ctx)))
  (define (mvcc-tween-from-env retry-max-attempts read-only-safe-methods?)
    "Composed Turso MVCC `BEGIN CONCURRENT` tween resolving `MerDbConfig` from `req` or `MerEnv`'s `SqlPool`."
    (mvcc-tween-from-env-mode sql:TxConcurrent retry-max-attempts read-only-safe-methods?))

  ;; Monomorphic CLI Pool Opener & Recovery Helper (for `mer-cli`) -------------

  (declare %cli-pool-open (String * U32 * Boolean -> (eff:Effect mer:MerEnv sql:SqlError sql:SqlPool)))
  (define (%cli-pool-open db-url max-connections enable-mvcc)
    (sql:pool-open db-url max-connections enable-mvcc))

  (declare %cli-migrate-recover (sql:SqlPool * sql:MigrationCatalog * Boolean -> (eff:Effect mer:MerEnv sql:SqlError Unit)))
  (define (%cli-migrate-recover pool catalog step-applied?)
    (sql:migrate-recover pool catalog step-applied?)))
