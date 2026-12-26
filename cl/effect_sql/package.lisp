;;;; cl/effect_sql/package.lisp
;;;;
;;;; Package definitions for `#:effect-sql-internal` (compile-time migration registry,
;;;; named-parameter SQL scanner/rewriter, CRUD SQL builder) and `#:effect-sql`
;;;; (public Coalton 0.2 Turso MVCC SQL API + compile-time verification macros).

(defpackage #:effect-sql-internal
  (:use #:cl)
  (:import-from #:mandrill-ffi
   ;; Re-exported Layer-1 SQL host lifecycle & migration-spec symbols for Layer-3 `cl/mer/`
   #:sql-pool-open
   #:sql-pool-close
   #:sql-migrate-up
   #:sql-migrate-down
   #:sql-migration-spec-version
   #:sql-migration-spec-description
   #:sql-migration-spec-up-sql
   #:sql-migration-spec-down-sql
   #:sql-migration-spec-reversible
   #:sql-migration-spec-no-tx)
  (:export
   #:register-migrations
   #:lookup-migrations
   #:all-registered-migration-names
   #:push-active-migrations
   #:pop-active-migrations
   #:current-active-migrations
   #:register-query-params
   #:lookup-query-params
   #:expand-variadic-sql-params
   #:expand-named-sql-params
   #:normalize-migration-entry
   #:compile-ddl-op
   #:compile-honeysql-query
   #:validate-sql-identifier
   #:sql-ident->string
   #:rewrite-named-sql-params
   #:build-insert-sql
   #:build-update-sql
   #:build-delete-sql
   #:params-spec->coalton-type
   #:expand-def-migrations
   #:expand-def-turso-query
   #:expand-def-insert
   #:expand-def-update
   #:expand-def-delete
   #:expand-sql-exec-call

   ;; Layer-2 SQL host lifecycle & migration-spec re-exports for Layer-3 `cl/mer/`
   #:sql-pool-open
   #:sql-pool-close
   #:sql-migrate-up
   #:sql-migrate-down
   #:sql-migration-spec-version
   #:sql-migration-spec-description
   #:sql-migration-spec-up-sql
   #:sql-migration-spec-down-sql
   #:sql-migration-spec-reversible
   #:sql-migration-spec-no-tx))

(defpackage #:effect-sql
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff #:effect)
   (#:rt #:effect-internal)
   (#:ffi #:mandrill-ffi)
   (#:int #:effect-sql-internal)
   (#:str #:coalton/string))
  (:export
   ;; Turso MVCC transaction modes (`types.lisp`)
   #:SqlTxMode
   #:TxConcurrent
   #:TxDeferred
   #:TxImmediate
   #:TxExclusive
   #:sql-tx-mode-code
   #:sql-tx-mode-from-code
   #:sql-tx-mode-name
   #:sql-tx-mode-from-string

   ;; Typed SQL error ADT preserving `SqlCommitOutcomeUnknown` & `SqlMvccConflict` (`types.lisp`)
   #:SqlError
   #:SqlInvalidArg
   #:SqlInvalidConfig
   #:SqlMemoryUnderbudget
   #:SqlNoSlot
   #:SqlClosed
   #:SqlTimeout
   #:SqlCancelled
   #:SqlRowAbsent
   #:SqlMvccConflict
   #:SqlCommitOutcomeUnknown
   #:SqlIoError
   #:SqlProtocolError
   #:SqlDecodeError
   #:SqlMigrationError
   #:SqlSubsystemDisabled
   #:SqlInternalDefect
   #:SqlUnexpectedStatus
   #:sql-error-from-status
   #:sql-commit-error-from-status
   #:sql-error-mvcc-conflict?
   #:sql-error-commit-outcome-unknown?
   #:sql-error-retryable?
   #:sql-error-message
   #:sql-error->status

   ;; Sealed Turso handles & result metadata (`types.lisp`)
   #:SqlPool
   #:sql-pool-id
   #:sql-pool-url
   #:sql-pool-mvcc-enabled?
   #:SqlTx
   #:sql-tx-id
   #:sql-tx-mode
   #:SqlRowSet
   #:sql-rowset-id
   #:sql-rowset-row-count
   #:sql-rowset-col-count
   #:SqlExecResult
   #:make-sql-exec-result
   #:sql-exec-rows-affected
   #:sql-exec-last-insert-rowid
   #:SqlMigrationPlan
   #:make-sql-migration-plan
   #:sql-migration-plan-id
   #:sql-migration-plan-pending-count
   #:sql-migration-plan-has-dirty?
   #:sql-migration-plan-dirty-version

   ;; Typed reversible migration catalog (`types.lisp`)
   #:SqlMigrationEntry
   #:make-sql-migration-entry
   #:sql-migration-version
   #:sql-migration-description
   #:sql-migration-up-sql
   #:sql-migration-down-sql
   #:sql-migration-reversible?
   #:sql-migration-no-tx?
   #:MigrationCatalog
   #:make-migration-catalog
   #:migration-catalog-entries

   ;; Zero-JSON parameters, cells, rows, & codec typeclasses (`types.lisp`)
   #:SqlParam
   #:SqlNull
   #:SqlInt64
   #:SqlFloat64
   #:SqlBool
   #:SqlText
   #:SqlBlob
   #:ToSqlParam
   #:to-sql-param
   #:ToSqlParams
   #:to-sql-params
   #:sql-params-from-param
   #:sql-params
   #:SqlCell
   #:CellNull
   #:CellInt64
   #:CellFloat64
   #:CellBool
   #:CellText
   #:CellBlob
   #:SqlRow
   #:make-sql-row
   #:sql-row-cells
   #:sql-row-col-count
   #:sql-row-cell
   #:sql-row-get
   #:FromSqlCell
   #:from-sql-cell
   #:RowDecoder
   #:decode-row

   ;; Compile-time-verified query descriptor (constructor sealed; emitted by macros!) (`types.lisp`)
   #:VerifiedQuery
   #:verified-query-sql
   #:verified-query-param-count
   #:verified-query-col-count
   #:verified-query-non-null-mask
   #:verified-query-col-non-null?

   ;; Pool lifecycle (`ops.lisp`)
   #:pool-open
   #:pool-open-mvcc
   #:pool-close
   #:with-pool
   #:with-pool-spec
   #:pool-acquire-scoped

   ;; Reversible `SqlMigrator` operations (`ops.lisp`)
   #:migrate-up
   #:migrate-down
   #:migrate-down-steps
   #:migrate-plan
   #:migrate-recover

   ;; Scoped async Turso MVCC transactions & savepoints (`ops.lisp`)
   #:tx-begin
   #:tx-begin-with-mode
   #:tx-commit
   #:tx-rollback
   #:with-tx
   #:with-tx-mode
   #:with-tx-mapped
   #:savepoint-create
   #:savepoint-release
   #:savepoint-rollback
   #:with-savepoint

   ;; Bracketed query execution, pool queries, DML statements, & lazy row streaming (`ops.lisp`)
   #:with-rowset
   #:with-pool-rowset
   #:rowset-col-name
   #:rowset-read-row
   #:exec-query
   #:exec-query-one
   #:exec-query-optional
   #:exec-statement
   #:pool-exec-query
   #:pool-exec-query-one
   #:pool-exec-query-optional
   #:pool-exec-statement
   #:stream-cursor

   ;; Compile-time Turso `sqlx::Executor::describe()` macros, first-imposition ops, & registry (`macros.lisp`)
   #:def-migrations
   #:with-migrations
   #:def-turso-query
   #:def-insert
   #:def-update
   #:def-delete
   #:tx-query
   #:tx-query-one
   #:tx-exec
   #:pool-query
   #:pool-query-one
   #:lookup-migrations))
