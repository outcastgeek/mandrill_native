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
   #:make-sql-pool-open-config
   #:sql-pool-open-with-config
   #:sql-pool-close
   #:sql-migrate-up
   #:sql-migrate-down
   #:sql-migration-spec-version
   #:sql-migration-spec-description
   #:sql-migration-spec-up-sql
   #:sql-migration-spec-down-sql
   #:sql-migration-spec-reversible
   #:sql-migration-spec-no-tx
   #:+mandrill-sql-flag-mvcc+
   #:+mandrill-sql-flag-read-only+
   #:+mandrill-sql-flag-create-if-missing+
   #:+mandrill-sql-flag-shared-cache+
   #:+mandrill-sql-flag-immutable+
   #:+mandrill-sql-flag-test-before-acquire+
   #:+mandrill-sql-flag-foreign-keys+
   #:+mandrill-sql-flag-log-statements+
   #:+mandrill-sql-flag-log-slow-statements+
   #:+mandrill-sql-flags-valid-mask+)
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
   #:make-sql-pool-open-config
   #:sql-pool-open-with-config
   #:sql-pool-close
   #:sql-migrate-up
   #:sql-migrate-down
   #:sql-migration-spec-version
   #:sql-migration-spec-description
   #:sql-migration-spec-up-sql
   #:sql-migration-spec-down-sql
   #:sql-migration-spec-reversible
   #:sql-migration-spec-no-tx
   #:+mandrill-sql-flag-mvcc+
   #:+mandrill-sql-flag-read-only+
   #:+mandrill-sql-flag-create-if-missing+
   #:+mandrill-sql-flag-shared-cache+
   #:+mandrill-sql-flag-immutable+
   #:+mandrill-sql-flag-test-before-acquire+
   #:+mandrill-sql-flag-foreign-keys+
   #:+mandrill-sql-flag-log-statements+
   #:+mandrill-sql-flag-log-slow-statements+
   #:+mandrill-sql-flags-valid-mask+))

(defpackage #:effect-sql
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff #:effect)
   (#:rt #:effect-internal)
   (#:ffi #:mandrill-ffi)
   (#:fk #:mandrill-formal-kernels)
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
   #:SqlRowLimit
   #:SqlMaintenanceRequired
   #:SqlReplicaNotAuthoritative
   #:SqlUnexpectedStatus
   #:sql-error-from-status
   #:sql-commit-error-from-status
   #:sql-error-mvcc-conflict?
   #:sql-error-commit-outcome-unknown?
   #:sql-error-row-limit?
   #:sql-error-maintenance-required?
   #:sql-error-replica-not-authoritative?
   #:sql-error-distinct-code
   #:sql-error-retryable?
   #:sql-error-message
   #:sql-error->status

   ;; Sealed Turso handles & result metadata (`types.lisp`)
   #:SqlPool
   #:sql-pool-id
   #:sql-pool-url
   #:sql-pool-mvcc-enabled?
   #:sql-pool-read-only?
   #:SqlPragma
   #:make-sql-pragma
   #:sql-pragma-key
   #:sql-pragma-value
   #:SqlPoolOpenConfig
   #:sql-pool-open-config
   #:default-sql-pool-open-config
   #:sql-pool-open-config-url
   #:sql-pool-open-config-vfs
   #:sql-pool-open-config-encryption-cipher
   #:sql-pool-open-config-encryption-hexkey
   #:sql-pool-open-config-sync-remote-url
   #:sql-pool-open-config-sync-auth-token
   #:sql-pool-open-config-sync-client-name
   #:sql-pool-open-config-pragmas
   #:sql-pool-open-config-busy-timeout-ms
   #:sql-pool-open-config-acquire-timeout-ms
   #:sql-pool-open-config-idle-timeout-ms
   #:sql-pool-open-config-max-lifetime-ms
   #:sql-pool-open-config-sync-long-poll-timeout-ms
   #:sql-pool-open-config-max-connections
   #:sql-pool-open-config-min-connections
   #:sql-pool-open-config-flags
   #:sql-pool-open-config-experimental-features-mask
   #:sql-pool-open-config-statement-cache-capacity
   #:sql-pool-open-config-sync-flags
   #:sql-pool-open-config-prepared-sessions
   #:sql-pool-open-config-prepared-row-lanes
   #:sql-pool-open-config-prepared-rows-per-lane
   #:sql-pool-open-config-max-rows-limit
   #:SqlTx
   #:sql-tx-id
   #:sql-tx-mode
   #:SqlRowSet
   #:sql-rowset-id
   #:sql-rowset-row-count
   #:sql-rowset-col-count
   #:SqlCursor
   #:sql-cursor-id
   #:sql-cursor-max-rows
   #:sql-cursor-rows-yielded
   #:SqlExecResult
   #:make-sql-exec-result
   #:sql-exec-rows-affected
   #:sql-exec-last-insert-rowid
   #:SqlMigrationDirection
   #:SqlMigUp
   #:SqlMigDown
   #:sql-migration-direction-code
   #:sql-migration-direction-from-code
   #:MigrationSpecV2
   #:migration-spec-v2
   #:migration-spec-v2-version
   #:migration-spec-v2-description
   #:migration-spec-v2-up-sql
   #:migration-spec-v2-down-sql
   #:migration-spec-v2-reversible?
   #:migration-spec-v2-no-tx?
   #:migration-spec-v2-from-entry
   #:migration-catalog->v2
   #:DirtyMigrationInfo
   #:make-dirty-migration-info
   #:dirty-migration-has-dirty?
   #:dirty-migration-direction
   #:dirty-migration-version
   #:dirty-migration-name
   #:dirty-migration-checksum
   #:SqlMigrationPlan
   #:make-sql-migration-plan
   #:sql-migration-plan-id
   #:sql-migration-plan-pending-count
   #:sql-migration-plan-has-dirty?
   #:sql-migration-plan-dirty-version
   #:MigrationPlanDetail
   #:make-migration-plan-detail
   #:migration-plan-detail-id
   #:migration-plan-detail-pending-count
   #:migration-plan-detail-dirty
   #:migration-plan-detail-down-versions
   #:SqlObservationSnapshot
   #:make-sql-observation-snapshot
   #:sql-obs-completed
   #:sql-obs-succeeded
   #:sql-obs-failed
   #:sql-obs-defected
   #:sql-obs-interrupted
   #:sql-obs-cleanup-failed
   #:sql-obs-diagnostics-recorded
   #:sql-obs-last-duration-ns
   #:sql-obs-last-result-count
   #:sql-obs-has-last-result-count?
   #:sql-obs-last-operation
   #:sql-obs-op-counts
   #:SqlVerificationQuery
   #:sql-verification-query
   #:sql-verification-query-name
   #:sql-verification-query-sql
   #:sql-verification-query-check-expected-params?
   #:sql-verification-query-expected-params
   #:SqlVerificationReport
   #:make-sql-verification-report
   #:sql-verification-report-migrations-applied
   #:sql-verification-report-queries-verified
   #:sql-verification-report-reversibility-verified?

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
   #:validate-pool-open-config
   #:validate-journal-name
   #:validate-migration-step-gate
   #:cursor-row-step-allowed?
   #:cursor-can-settle-tx?
   #:cursor-can-close-pool?
   #:pool-open
   #:pool-open-mvcc
   #:pool-open-with-config
   #:pool-close
   #:with-pool
   #:with-pool-config
   #:with-pool-spec
   #:pool-acquire-scoped

   ;; Reversible `SqlMigrator` operations (`ops.lisp`)
   #:migrate-up
   #:migrate-down
   #:migrate-down-steps
   #:migrate-plan
   #:migrate-recover
   #:migrate-up-v2
   #:migrate-down-v2
   #:migrate-plan-v2
   #:migrate-recover-v2

   ;; Redacted telemetry & isolated catalog verification (`ops.lisp`)
   #:sql-telemetry-snapshot
   #:sql-verify-catalog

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
   #:sql-query-first
   #:sql-query-scalar
   #:sql-exec-batch
   #:sql-exec-batch-atomic
   #:cursor-open
   #:cursor-next
   #:cursor-close
   #:with-cursor
   #:pool-cursor-open
   #:with-pool-cursor
   #:stream-cursor
   #:stream-cursor-bounded
   #:pool-stream-cursor
   #:pool-stream-cursor-bounded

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
