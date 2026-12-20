;;;; cl/effect_sql/ops.lisp
;;;;
;;;; Async Turso MVCC SQL operations over `mandrill-ffi:sql-*` and `EventRing`:
;;;; pools, non-blocking reversible `SqlMigrator` (with drained plan snapshots),
;;;; scoped `BEGIN CONCURRENT` transactions and savepoints (guaranteed async
;;;; rollback + honest `SqlCommitOutcomeUnknown`), drained `SqlExecSummary`,
;;;; and interruption-safe `eff-bracket`-protected `SqlRowSet` queries & cursors.

(in-package #:effect-sql)

(coalton-toplevel

  ;; Marshaling, EventRing await, summary/plan drain, & rollback finalizer -----

  (declare %marshal-list ((:a -> eff:RawVal) * (List :a) -> eff:RawVal))
  (define (%marshal-list f xs)
    (match xs
      ((Nil) (lisp (-> eff:RawVal) () cl:nil))
      ((Cons head rest)
       (let ((fh (f head))
             (ft (%marshal-list f rest)))
         (lisp (-> eff:RawVal) (fh ft) (cl:cons fh ft))))))

  (define (%sql-param->ffi p)
    (match p
      ((SqlNull)      (lisp (-> eff:RawVal) ()   (ffi:make-sql-param-null)))
      ((SqlInt64 n)   (lisp (-> eff:RawVal) (n)  (ffi:make-sql-param-int64 n)))
      ((SqlFloat64 x) (lisp (-> eff:RawVal) (x)  (ffi:make-sql-param-float64 x)))
      ((SqlBool b)    (lisp (-> eff:RawVal) (b)  (ffi:make-sql-param-bool b)))
      ((SqlText s)    (lisp (-> eff:RawVal) (s)  (ffi:make-sql-param-text s)))
      ((SqlBlob bs)   (lisp (-> eff:RawVal) (bs) (ffi:make-sql-param-blob bs)))))

  (define (%migration-entry->ffi (SqlMigrationEntry ver desc up down rev no-tx))
    (lisp (-> eff:RawVal) (ver desc up down rev no-tx)
      (ffi:make-sql-migration-spec
       :version ver :description desc :up-sql up :down-sql down
       :reversible rev :no-tx no-tx)))

  (declare %ffi-cell->sql-cell (eff:RawVal -> (Result SqlError SqlCell)))
  (define (%ffi-cell->sql-cell raw-cell)
    (let ((kind (lisp (-> U32) (raw-cell) (ffi:sql-cell-kind raw-cell))))
      (cond
        ((== kind (lisp (-> U32) () ffi:+mandrill-sql-param-null+))
         (Ok CellNull))
        ((== kind (lisp (-> U32) () ffi:+mandrill-sql-param-int64+))
         (Ok (CellInt64 (lisp (-> I64) (raw-cell) (ffi:sql-cell-value raw-cell)))))
        ((== kind (lisp (-> U32) () ffi:+mandrill-sql-param-float64+))
         (Ok (CellFloat64 (lisp (-> F64) (raw-cell) (ffi:sql-cell-value raw-cell)))))
        ((== kind (lisp (-> U32) () ffi:+mandrill-sql-param-bool+))
         (Ok (CellBool (lisp (-> Boolean) (raw-cell) (cl:not (cl:null (ffi:sql-cell-value raw-cell)))))))
        ((== kind (lisp (-> U32) () ffi:+mandrill-sql-param-text+))
         (Ok (CellText (lisp (-> String) (raw-cell) (ffi:sql-cell-value raw-cell)))))
        ((== kind (lisp (-> U32) () ffi:+mandrill-sql-param-blob+))
         (Ok (CellBlob (lisp (-> eff:Octets) (raw-cell) (ffi:sql-cell-value raw-cell)))))
        (True (Err (SqlProtocolError "unknown MandrillSqlCell kind returned from Rust"))))))

  (define (%migration-err st ctx)
    (SqlMigrationError (sql-error-message (sql-error-from-status st ctx))))

  (define (%await-sql-op submit err-fn ctx)
    (do
      (rt-h <- (eff:eff-asks eff:sql-handle))
      (let rt-raw = (eff:runtime-handle-raw rt-h))
      (ev <- (eff:await-runtime-op
              (fn (_ op-id) (submit rt-raw op-id))))
      (let st = (eff:async-event-status ev))
      (if (== st 0)
          (eff:eff-succeed ev)
          (eff:eff-fail (err-fn st (eff:runtime-last-error-detail rt-raw st ctx))))))

  (declare %take-exec-summary (eff:RawVal * U64 -> (eff:Effect :r SqlError SqlExecResult)))
  (define (%take-exec-summary rt-raw op-id)
    (eff:from-ffi-rt sql-error-from-status rt-raw "sql-take-exec-summary"
      (fn ()
        (let ((mk make-sql-exec-result))
          (lisp (-> (Result I32 SqlExecResult)) (rt-raw op-id mk)
            (cl:multiple-value-bind (st rows rowid) (ffi:sql-take-exec-summary rt-raw op-id)
              (cl:if (cl:zerop st)
                     (rt:make-result-ok (coalton:call-coalton-function mk rows rowid))
                     (rt:make-result-err st))))))))

  (declare %take-migration-plan (eff:RawVal * U64 -> (eff:Effect :r SqlError SqlMigrationPlan)))
  (define (%take-migration-plan rt-raw plan-id)
    (eff:from-ffi-rt %migration-err rt-raw "sql-take-migration-plan"
      (fn ()
        (let ((mk make-sql-migration-plan)
              (t-val True)
              (f-val False)
              (mk-some Some)
              (none-val None))
          (lisp (-> (Result I32 SqlMigrationPlan)) (rt-raw plan-id mk t-val f-val mk-some none-val)
            (cl:multiple-value-bind (st pending has-dirty-p dirty-ver)
                (ffi:sql-take-migration-plan rt-raw plan-id)
              (cl:if (cl:zerop st)
                     (rt:make-result-ok
                      (coalton:call-coalton-function
                       mk plan-id pending
                       (cl:if has-dirty-p t-val f-val)
                       (cl:if has-dirty-p
                              (coalton:call-coalton-function mk-some dirty-ver)
                              none-val)))
                     (rt:make-result-err st))))))))

  (define (%run-rollback-finalizer label rollback-eff body-exit)
    (eff:eff-fold-cause
     rollback-eff
     (fn (rb-exit)
       (match rb-exit
         ((eff:Succeeded _)          (eff:eff-from-exit body-exit))
         ((eff:Failed rb-err)        (eff:eff-from-exit (eff:FinalizationFailed (eff:cat label " failed: " (sql-error-message rb-err)))))
         ((eff:Defected msg)         (eff:eff-from-exit (eff:FinalizationFailed (eff:cat label " defected: " msg))))
         ((eff:Interrupted)          (eff:eff-from-exit (eff:FinalizationFailed (eff:cat label " interrupted"))))
         ((eff:FinalizationFailed m) (eff:eff-from-exit (eff:FinalizationFailed m)))))))

  ;; Turso MVCC connection pool lifecycle --------------------------------------

  (declare pool-open ((eff:HasSql :r) => String * U32 * Boolean -> (eff:Effect :r SqlError SqlPool)))
  (define (pool-open url max-connections enable-mvcc)
    (do
      (eff:require-non-empty url (SqlInvalidArg "pool-open: Turso URL must not be empty"))
      (eff:require (> max-connections 0) (SqlInvalidConfig "pool-open: max-connections must be >= 1"))
      (rt-h <- (eff:eff-asks eff:sql-handle))
      (let rt-raw = (eff:runtime-handle-raw rt-h))
      (pid <- (eff:from-ffi-rt sql-error-from-status rt-raw "sql-pool-open"
                (fn () (lisp (-> (Result I32 U64)) (rt-raw url max-connections enable-mvcc)
                         (rt:ffi-result (ffi:sql-pool-open rt-raw url max-connections :enable-mvcc enable-mvcc))))))
      (eff:eff-succeed (%SqlPool rt-h pid url enable-mvcc))))

  (declare pool-open-mvcc ((eff:HasSql :r) => String * U32 -> (eff:Effect :r SqlError SqlPool)))
  (define (pool-open-mvcc url max-connections)
    (pool-open url max-connections True))

  (declare pool-close (SqlPool -> (eff:Effect :r SqlError Unit)))
  (define (pool-close pool)
    (let ((rt-raw (eff:runtime-handle-raw (%sql-pool-rt pool)))
          (pid (sql-pool-id pool)))
      (eff:from-ffi-rt sql-error-from-status rt-raw "sql-pool-close"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw pid)
                 (rt:ffi-status (ffi:sql-pool-close rt-raw pid)))))))

  (declare with-pool ((eff:HasSql :r) => String * U32 * Boolean * (SqlPool -> (eff:Effect :r SqlError :a)) -> (eff:Effect :r SqlError :a)))
  (define (with-pool url max-connections enable-mvcc use)
    (eff:eff-bracket (pool-open url max-connections enable-mvcc)
                     (fn (pool _exit) (pool-close pool))
                     use))

  (declare pool-acquire-scoped ((eff:HasSql :r) => eff:Scope * String * U32 * Boolean -> (eff:Effect :r SqlError SqlPool)))
  (define (pool-acquire-scoped sc url max-connections enable-mvcc)
    (eff:acquire-release sc (pool-open url max-connections enable-mvcc) pool-close)))

(cl:defmacro with-pool-spec ((pool-var cl:&key url connections (mvcc 'coalton:True)) cl:&body body)
  "Data-driven Clojure/Malli bracket for `with-pool` (requires explicit `:url` and `:connections`):
     (sql:with-pool-spec (pool :url db-url :connections 4 :mvcc cl:t) ...)"
  (cl:unless (cl:and url connections)
    (cl:error "with-pool-spec requires explicit :url and :connections (zero magic defaults)"))
  (cl:let ((mvcc-expr (cl:cond
                        ((cl:or (cl:eq mvcc cl:t) (cl:eq mvcc 'coalton:True)) 'coalton:True)
                        ((cl:or (cl:null mvcc) (cl:eq mvcc 'coalton:Nil) (cl:eq mvcc 'coalton:False)) 'coalton:False)
                        (cl:t mvcc))))
    `(with-pool ,url ,connections ,mvcc-expr
       (coalton:fn (,pool-var)
         ,(cl:if (cl:null (cl:cdr body))
                 (cl:first body)
                 `(coalton:do ,@body))))))

(coalton-toplevel

  ;; Reversible `SqlMigrator` (`up`, `down`, `down-steps`, `plan`, `recover`) --
  ;; All migration ops run non-blocking over `EventRing` and drain plan state.

  (declare migrate-up ((eff:HasSql :r) => SqlPool * MigrationCatalog -> (eff:Effect :r SqlError Unit)))
  (define (migrate-up pool catalog)
    "Apply all pending forward migrations asynchronously via `EventRing` (`SqlMigrator::up`)."
    (let ((pid (sql-pool-id pool))
          (ffi-specs (%marshal-list %migration-entry->ffi (migration-catalog-entries catalog))))
      (eff:eff-void
       (%await-sql-op
        (fn (rt-raw op-id)
          (lisp (-> I32) (rt-raw pid ffi-specs op-id)
            (ffi:sql-migrate-up-async rt-raw pid ffi-specs op-id)))
        %migration-err "sql-migrate-up-async"))))

  (declare migrate-plan ((eff:HasSql :r) => SqlPool * MigrationCatalog -> (eff:Effect :r SqlError SqlMigrationPlan)))
  (define (migrate-plan pool catalog)
    "Inspect dirty state and compute pending forward migrations asynchronously,
     draining the Rust `migration_plans` snapshot via `sql-take-migration-plan`."
    (let ((pid (sql-pool-id pool))
          (ffi-specs (%marshal-list %migration-entry->ffi (migration-catalog-entries catalog))))
      (eff:eff-uninterruptible
       (do
         (rt-h <- (eff:eff-asks eff:sql-handle))
         (let rt-raw = (eff:runtime-handle-raw rt-h))
         (ev <- (eff:eff-interruptible
                 (%await-sql-op
                  (fn (h-raw op-id)
                    (lisp (-> I32) (h-raw pid ffi-specs op-id)
                      (ffi:sql-migrate-plan-async h-raw pid ffi-specs op-id)))
                  %migration-err "sql-migrate-plan-async")))
         (%take-migration-plan rt-raw (eff:async-event-resource-id ev))))))

  (declare migrate-down-steps ((eff:HasSql :r) => SqlPool * MigrationCatalog * UFix -> (eff:Effect :r SqlError Unit)))
  (define (migrate-down-steps pool catalog step-count)
    "Revert `step-count` reversible applied tail migrations asynchronously via `EventRing` (`SqlMigrator::down`)."
    (if (== step-count 0)
        (eff:eff-unit)
        (let ((pid (sql-pool-id pool))
              (ffi-specs (%marshal-list %migration-entry->ffi (migration-catalog-entries catalog))))
          (eff:eff-void
           (%await-sql-op
            (fn (rt-raw op-id)
              (lisp (-> I32) (rt-raw pid ffi-specs step-count op-id)
                (ffi:sql-migrate-down-async rt-raw pid ffi-specs step-count op-id)))
            %migration-err "sql-migrate-down-async")))))

  (declare %count-applied-above (I64 * U64 * (List SqlMigrationEntry) -> UFix))
  (define (%count-applied-above target-version remaining-applied entries)
    (if (== remaining-applied 0)
        0
        (match entries
          ((Nil) 0)
          ((Cons head rest)
           (let ((here (if (> (sql-migration-version head) target-version) (the UFix 1) (the UFix 0))))
             (+ here (%count-applied-above target-version (- remaining-applied 1) rest)))))))

  (declare migrate-down ((eff:HasSql :r) => SqlPool * MigrationCatalog * I64 -> (eff:Effect :r SqlError Unit)))
  (define (migrate-down pool catalog target-version)
    "Revert all applied reversible migrations with `version > target-version` asynchronously via `EventRing`."
    (do
      (plan <- (migrate-plan pool catalog))
      (eff:require (not (sql-migration-plan-has-dirty? plan))
                   (SqlMigrationError "migrate-down: dirty migration detected; run migrate-recover first"))
      (let entries = (migration-catalog-entries catalog))
      (let total = (eff:list-count-u64 entries))
      (let pending = (sql-migration-plan-pending-count plan))
      (let applied = (if (>= total pending) (- total pending) 0))
      (let steps = (%count-applied-above target-version applied entries))
      (migrate-down-steps pool catalog steps)))

  (declare migrate-recover ((eff:HasSql :r) => SqlPool * MigrationCatalog * Boolean -> (eff:Effect :r SqlError Unit)))
  (define (migrate-recover pool catalog step-applied?)
    (let ((pid (sql-pool-id pool))
          (ffi-specs (%marshal-list %migration-entry->ffi (migration-catalog-entries catalog))))
      (eff:eff-void
       (%await-sql-op
        (fn (rt-raw op-id)
          (lisp (-> I32) (rt-raw pid ffi-specs step-applied? op-id)
            (ffi:sql-migrate-recover-async rt-raw pid ffi-specs step-applied? op-id)))
        %migration-err "sql-migrate-recover-async"))))

  ;; Scoped async Turso MVCC transactions (`BEGIN CONCURRENT`) & savepoints ----

  (declare tx-begin-with-mode ((eff:HasSql :r) => SqlPool * SqlTxMode -> (eff:Effect :r SqlError SqlTx)))
  (define (tx-begin-with-mode pool mode)
    (let ((pid (sql-pool-id pool))
          (mode-code (sql-tx-mode-code mode)))
      (do
        (rt-h <- (eff:eff-asks eff:sql-handle))
        (ev <- (%await-sql-op
                (fn (rt-raw op-id)
                  (lisp (-> I32) (rt-raw pid op-id mode-code)
                    (ffi:sql-tx-begin-async rt-raw pid op-id :tx-mode mode-code)))
                sql-error-from-status "sql-tx-begin-async"))
        (eff:eff-succeed (%SqlTx rt-h (eff:async-event-resource-id ev) mode)))))

  (declare tx-begin ((eff:HasSql :r) => SqlPool -> (eff:Effect :r SqlError SqlTx)))
  (define (tx-begin pool) (tx-begin-with-mode pool TxConcurrent))

  (declare tx-commit ((eff:HasSql :r) => SqlTx -> (eff:Effect :r SqlError Unit)))
  (define (tx-commit tx)
    (let ((tid (sql-tx-id tx)))
      (eff:eff-void
       (%await-sql-op
        (fn (rt-raw op-id) (lisp (-> I32) (rt-raw tid op-id) (ffi:sql-tx-commit-async rt-raw tid op-id)))
        sql-commit-error-from-status "sql-tx-commit-async"))))

  (declare tx-rollback ((eff:HasSql :r) => SqlTx -> (eff:Effect :r SqlError Unit)))
  (define (tx-rollback tx)
    (let ((tid (sql-tx-id tx)))
      (eff:eff-void
       (%await-sql-op
        (fn (rt-raw op-id) (lisp (-> I32) (rt-raw tid op-id) (ffi:sql-tx-rollback-async rt-raw tid op-id)))
        sql-error-from-status "sql-tx-rollback-async"))))

  (declare with-tx-mapped ((eff:HasSql :r) => SqlPool * SqlTxMode * (SqlError -> :e) * (SqlTx -> (eff:Effect :r :e :a)) -> (eff:Effect :r :e :a)))
  (define (with-tx-mapped pool mode map-err body)
    (do
      (eff:eff-check-interrupt)
      (eff:eff-uninterruptible
       (do
         (tx <- (eff:eff-map-error map-err (tx-begin-with-mode pool mode)))
         (eff:eff-fold-cause
          (eff:eff-interruptible (body tx))
          (fn (body-exit)
            (match body-exit
              ((eff:Succeeded val) (eff:eff-map (fn (_) val) (eff:eff-map-error map-err (tx-commit tx))))
              (_                   (%run-rollback-finalizer "Turso async rollback" (tx-rollback tx) body-exit)))))))))

  (declare with-tx-mode ((eff:HasSql :r) => SqlPool * SqlTxMode * (SqlTx -> (eff:Effect :r SqlError :a)) -> (eff:Effect :r SqlError :a)))
  (define (with-tx-mode pool mode body) (with-tx-mapped pool mode id body))

  (declare with-tx ((eff:HasSql :r) => SqlPool * (SqlTx -> (eff:Effect :r SqlError :a)) -> (eff:Effect :r SqlError :a)))
  (define (with-tx pool body) (with-tx-mode pool TxConcurrent body))

  (declare savepoint-create ((eff:HasSql :r) => SqlTx * String -> (eff:Effect :r SqlError Unit)))
  (define (savepoint-create tx name)
    (do
      (eff:require-non-empty name (SqlInvalidArg "savepoint name must not be empty"))
      (let tid = (sql-tx-id tx))
      (eff:eff-void
       (%await-sql-op
        (fn (rt-raw op-id)
          (lisp (-> I32) (rt-raw tid name op-id) (ffi:sql-tx-savepoint-async rt-raw tid name op-id)))
        sql-error-from-status "sql-tx-savepoint-async"))))

  (declare savepoint-release ((eff:HasSql :r) => SqlTx * String -> (eff:Effect :r SqlError Unit)))
  (define (savepoint-release tx name)
    (do
      (eff:require-non-empty name (SqlInvalidArg "savepoint name must not be empty"))
      (let tid = (sql-tx-id tx))
      (eff:eff-void
       (%await-sql-op
        (fn (rt-raw op-id)
          (lisp (-> I32) (rt-raw tid name op-id) (ffi:sql-tx-release-savepoint-async rt-raw tid name op-id)))
        sql-error-from-status "sql-tx-release-savepoint-async"))))

  (declare savepoint-rollback ((eff:HasSql :r) => SqlTx * String -> (eff:Effect :r SqlError Unit)))
  (define (savepoint-rollback tx name)
    (do
      (eff:require-non-empty name (SqlInvalidArg "savepoint name must not be empty"))
      (let tid = (sql-tx-id tx))
      (eff:eff-void
       (%await-sql-op
        (fn (rt-raw op-id)
          (lisp (-> I32) (rt-raw tid name op-id) (ffi:sql-tx-rollback-to-savepoint-async rt-raw tid name op-id)))
        sql-error-from-status "sql-tx-rollback-to-savepoint-async"))))

  (declare with-savepoint ((eff:HasSql :r) => SqlTx * String * (SqlTx -> (eff:Effect :r SqlError :a)) -> (eff:Effect :r SqlError :a)))
  (define (with-savepoint tx name body)
    (do
      (eff:eff-check-interrupt)
      (eff:eff-uninterruptible
       (do
         (savepoint-create tx name)
         (eff:eff-fold-cause
          (eff:eff-interruptible (body tx))
          (fn (body-exit)
            (match body-exit
              ((eff:Succeeded val) (eff:eff-map (fn (_) val) (savepoint-release tx name)))
              (_ (%run-rollback-finalizer
                  "Turso savepoint rollback"
                  (do (savepoint-rollback tx name) (savepoint-release tx name))
                  body-exit)))))))))

  ;; Bracketed query execution, pool queries, DML statements, & lazy streaming -

  (declare %release-rowset-id-sync (eff:RawVal * U64 -> (eff:Effect :r :e Unit)))
  (define (%release-rowset-id-sync rt-raw rs-id)
    (eff:eff-sync
     (fn ()
       (progn
         (lisp (-> I32) (rt-raw rs-id) (ffi:sql-rowset-release rt-raw rs-id))
         Unit))))

  (define (%release-rowset rs)
    (let ((rt-raw (eff:runtime-handle-raw (%sql-rowset-rt rs)))
          (rid (sql-rowset-id rs)))
      (eff:from-ffi-rt sql-error-from-status rt-raw "sql-rowset-release"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw rid)
                 (rt:ffi-status (ffi:sql-rowset-release rt-raw rid)))))))

  (declare %open-rowset-from-op
           ((eff:HasSql :r) => (eff:RawVal * U64 -> I32) * String -> (eff:Effect :r SqlError SqlRowSet)))
  (define (%open-rowset-from-op submit ctx)
    "Submit an async query op and acquire its `SqlRowSet` dimensions uninterruptibly,
     releasing `rs-id` on ANY non-`Succeeded` exit (failure, defect, or interruption)."
    (eff:eff-uninterruptible
     (do
       (rt-h <- (eff:eff-asks eff:sql-handle))
       (let rt-raw = (eff:runtime-handle-raw rt-h))
       (ev <- (eff:eff-interruptible (%await-sql-op submit sql-error-from-status ctx)))
       (let rs-id = (eff:async-event-resource-id ev))
       (eff:eff-on-exit
        (eff:from-ffi-rt sql-error-from-status rt-raw "sql-rowset-dims"
          (fn ()
            (let ((mk %SqlRowSet))
              (lisp (-> (Result I32 SqlRowSet)) (rt-raw rt-h rs-id mk)
                (cl:multiple-value-bind (st rows cols) (ffi:sql-rowset-dims rt-raw rs-id)
                  (cl:if (cl:zerop st)
                         (rt:make-result-ok (coalton:call-coalton-function mk rt-h rs-id rows cols))
                         (rt:make-result-err st)))))))
        (fn (ex)
          (match ex
            ((eff:Succeeded _) (eff:eff-unit))
            (_                 (%release-rowset-id-sync rt-raw rs-id))))))))

  (declare %open-rowset-async ((eff:HasSql :r) => SqlTx * String * (List SqlParam) -> (eff:Effect :r SqlError SqlRowSet)))
  (define (%open-rowset-async tx sql-text param-list)
    (let ((tid (sql-tx-id tx))
          (ffi-params (%marshal-list %sql-param->ffi param-list)))
      (%open-rowset-from-op
       (fn (h-raw op-id)
         (lisp (-> I32) (h-raw tid sql-text op-id ffi-params)
           (ffi:sql-tx-query-async h-raw tid sql-text op-id :params ffi-params)))
       "sql-tx-query-async")))

  (declare %open-pool-rowset-async ((eff:HasSql :r) => SqlPool * String * (List SqlParam) -> (eff:Effect :r SqlError SqlRowSet)))
  (define (%open-pool-rowset-async pool sql-text param-list)
    (let ((pid (sql-pool-id pool))
          (ffi-params (%marshal-list %sql-param->ffi param-list)))
      (%open-rowset-from-op
       (fn (h-raw op-id)
         (lisp (-> I32) (h-raw pid sql-text op-id ffi-params)
           (ffi:sql-pool-query-async h-raw pid sql-text op-id :params ffi-params)))
       "sql-pool-query-async"))))

(eff:def-ffi-effect rowset-col-name ((rs SqlRowSet) (col-index :u32) -> :string)
  :from-handle (rs %sql-rowset-rt)
  :err SqlError :err-fn sql-error-from-status
  :ctx "sql-rowset-col-name"
  :validate ((eff:require (< col-index (sql-rowset-col-count rs))
               (SqlInvalidArg "rowset-col-name: column index out of bounds")))
  :let-binds ((rid (sql-rowset-id rs)))
  :lisp (ffi:sql-rowset-col-name rt-raw rid col-index))

(coalton-toplevel

  (declare %read-row-cells-loop (eff:RawVal * U64 * U32 * U32 * U32 * (List SqlCell) -> (eff:Effect :r SqlError (List SqlCell))))
  (define (%read-row-cells-loop rt-raw rs-id row-idx col-idx col-count acc)
    (if (>= col-idx col-count)
        (eff:eff-succeed (reverse acc))
        (do
          (raw-cell <- (eff:from-ffi-rt sql-error-from-status rt-raw "sql-rowset-cell"
                         (fn () (lisp (-> (Result I32 eff:RawVal)) (rt-raw rs-id row-idx col-idx)
                                  (rt:ffi-result (ffi:sql-rowset-cell rt-raw rs-id row-idx col-idx))))))
          (cell <- (eff:eff-from-result (%ffi-cell->sql-cell raw-cell)))
          (%read-row-cells-loop rt-raw rs-id row-idx (+ col-idx 1) col-count (Cons cell acc)))))

  (declare rowset-read-row (SqlRowSet * U32 -> (eff:Effect :r SqlError SqlRow)))
  (define (rowset-read-row rs row-idx)
    (do
      (eff:require (< row-idx (sql-rowset-row-count rs))
                   (SqlRowAbsent "rowset-read-row: row index out of bounds"))
      (eff:eff-map make-sql-row
        (%read-row-cells-loop (eff:runtime-handle-raw (%sql-rowset-rt rs))
                              (sql-rowset-id rs) row-idx 0 (sql-rowset-col-count rs) Nil))))

  (define (%decode-all-rows-loop rs row-idx row-count acc)
    (if (>= row-idx row-count)
        (eff:eff-succeed (reverse acc))
        (do
          (raw-row <- (rowset-read-row rs row-idx))
          (decoded <- (eff:eff-from-result (decode-row raw-row)))
          (%decode-all-rows-loop rs (+ row-idx 1) row-count (Cons decoded acc)))))

  (define (%check-param-arity q param-list)
    (let ((expected (verified-query-param-count q))
          (actual (eff:list-count param-list)))
      (eff:require (== expected actual)
                   (SqlInvalidArg
                    (eff:cat "SQL parameter arity mismatch: verified query expects "
                             (eff:ufix->string expected) " parameter(s), got "
                             (eff:ufix->string actual))))))

  (define (%expect-one-row label rows)
    (match rows
      ((Nil)               (eff:eff-fail (SqlRowAbsent (eff:cat label ": query returned 0 rows"))))
      ((Cons only (Nil))   (eff:eff-succeed only))
      ((Cons _ (Cons _ _)) (eff:eff-fail (SqlProtocolError (eff:cat label ": query returned more than 1 row"))))))

  (define (%expect-optional-row label rows)
    (match rows
      ((Nil)               (eff:eff-succeed None))
      ((Cons only (Nil))   (eff:eff-succeed (Some only)))
      ((Cons _ (Cons _ _)) (eff:eff-fail (SqlProtocolError (eff:cat label ": query returned more than 1 row"))))))

  (declare with-rowset ((eff:HasSql :r) (ToSqlParams :params) => SqlTx * (VerifiedQuery :params :row) * :params * (SqlRowSet -> (eff:Effect :r SqlError :a)) -> (eff:Effect :r SqlError :a)))
  (define (with-rowset tx query params use)
    (let ((param-list (to-sql-params params)))
      (do
        (%check-param-arity query param-list)
        (eff:eff-bracket (%open-rowset-async tx (verified-query-sql query) param-list)
                         (fn (rs _exit) (%release-rowset rs))
                         use))))

  (declare with-pool-rowset ((eff:HasSql :r) (ToSqlParams :params) => SqlPool * (VerifiedQuery :params :row) * :params * (SqlRowSet -> (eff:Effect :r SqlError :a)) -> (eff:Effect :r SqlError :a)))
  (define (with-pool-rowset pool query params use)
    "Execute a verified query directly on `pool` (outside an explicit transaction)
     with deterministic `eff-bracket` `SqlRowSet` release."
    (let ((param-list (to-sql-params params)))
      (do
        (%check-param-arity query param-list)
        (eff:eff-bracket (%open-pool-rowset-async pool (verified-query-sql query) param-list)
                         (fn (rs _exit) (%release-rowset rs))
                         use))))

  (declare exec-query ((eff:HasSql :r) (ToSqlParams :params) (RowDecoder :row) => SqlTx * (VerifiedQuery :params :row) * :params -> (eff:Effect :r SqlError (List :row))))
  (define (exec-query tx query params)
    (with-rowset tx query params
      (fn (rs) (%decode-all-rows-loop rs 0 (sql-rowset-row-count rs) Nil))))

  (declare exec-query-one ((eff:HasSql :r) (ToSqlParams :params) (RowDecoder :row) => SqlTx * (VerifiedQuery :params :row) * :params -> (eff:Effect :r SqlError :row)))
  (define (exec-query-one tx query params)
    (eff:eff-flat-map (exec-query tx query params) (fn (rows) (%expect-one-row "exec-query-one" rows))))

  (declare exec-query-optional ((eff:HasSql :r) (ToSqlParams :params) (RowDecoder :row) => SqlTx * (VerifiedQuery :params :row) * :params -> (eff:Effect :r SqlError (Optional :row))))
  (define (exec-query-optional tx query params)
    (eff:eff-flat-map (exec-query tx query params) (fn (rows) (%expect-optional-row "exec-query-optional" rows))))

  (declare pool-exec-query ((eff:HasSql :r) (ToSqlParams :params) (RowDecoder :row) => SqlPool * (VerifiedQuery :params :row) * :params -> (eff:Effect :r SqlError (List :row))))
  (define (pool-exec-query pool query params)
    "Execute a verified query directly on `pool` via `sql-pool-query-async` and decode all rows."
    (with-pool-rowset pool query params
      (fn (rs) (%decode-all-rows-loop rs 0 (sql-rowset-row-count rs) Nil))))

  (declare pool-exec-query-one ((eff:HasSql :r) (ToSqlParams :params) (RowDecoder :row) => SqlPool * (VerifiedQuery :params :row) * :params -> (eff:Effect :r SqlError :row)))
  (define (pool-exec-query-one pool query params)
    (eff:eff-flat-map (pool-exec-query pool query params) (fn (rows) (%expect-one-row "pool-exec-query-one" rows))))

  (declare pool-exec-query-optional ((eff:HasSql :r) (ToSqlParams :params) (RowDecoder :row) => SqlPool * (VerifiedQuery :params :row) * :params -> (eff:Effect :r SqlError (Optional :row))))
  (define (pool-exec-query-optional pool query params)
    (eff:eff-flat-map (pool-exec-query pool query params) (fn (rows) (%expect-optional-row "pool-exec-query-optional" rows))))

  (declare %exec-statement-from-op
           ((eff:HasSql :r) => (eff:RawVal * U64 -> I32) * String -> (eff:Effect :r SqlError SqlExecResult)))
  (define (%exec-statement-from-op submit ctx)
    "Submit an async DML/DDL statement and immediately drain Rust's `exec_summaries` map via `sql-take-exec-summary`."
    (eff:eff-uninterruptible
     (do
       (rt-h <- (eff:eff-asks eff:sql-handle))
       (let rt-raw = (eff:runtime-handle-raw rt-h))
       (ev <- (eff:eff-interruptible (%await-sql-op submit sql-error-from-status ctx)))
       (%take-exec-summary rt-raw (eff:async-event-op-id ev)))))

  (declare exec-statement ((eff:HasSql :r) (ToSqlParams :params) => SqlTx * (VerifiedQuery :params :row) * :params -> (eff:Effect :r SqlError SqlExecResult)))
  (define (exec-statement tx query params)
    (let ((param-list (to-sql-params params)))
      (do
        (%check-param-arity query param-list)
        (let tid = (sql-tx-id tx))
        (let sql-text = (verified-query-sql query))
        (let ffi-params = (%marshal-list %sql-param->ffi param-list))
        (%exec-statement-from-op
         (fn (rt-raw op-id)
           (lisp (-> I32) (rt-raw tid sql-text op-id ffi-params)
             (ffi:sql-tx-exec-async rt-raw tid sql-text op-id :params ffi-params)))
         "sql-tx-exec-async"))))

  (declare pool-exec-statement ((eff:HasSql :r) (ToSqlParams :params) => SqlPool * (VerifiedQuery :params :row) * :params -> (eff:Effect :r SqlError SqlExecResult)))
  (define (pool-exec-statement pool query params)
    "Execute a verified DML/DDL statement directly on `pool` via `sql-pool-exec-async`
     and drain its `SqlExecSummary` via `sql-take-exec-summary`."
    (let ((param-list (to-sql-params params)))
      (do
        (%check-param-arity query param-list)
        (let pid = (sql-pool-id pool))
        (let sql-text = (verified-query-sql query))
        (let ffi-params = (%marshal-list %sql-param->ffi param-list))
        (%exec-statement-from-op
         (fn (rt-raw op-id)
           (lisp (-> I32) (rt-raw pid sql-text op-id ffi-params)
             (ffi:sql-pool-exec-async rt-raw pid sql-text op-id :params ffi-params)))
         "sql-pool-exec-async"))))

  (declare stream-cursor ((eff:HasSql :r) (ToSqlParams :params) (RowDecoder :row) => SqlTx * (VerifiedQuery :params :row) * :params -> (eff:Stream :r SqlError :row)))
  (define (stream-cursor tx query params)
    (eff:stream-flat-map eff:stream-from-list
                         (eff:stream-from-effect (exec-query tx query params)))))
