;;;; cl/effect_sql/types.lisp
;;;;
;;;; Core Coalton 0.2 types for Turso native MVCC SQL (`crates/effect_sql` + `sqlx_turso`):
;;;; `SqlTxMode` (`BEGIN CONCURRENT` default), `SqlError` (distinguishing retryable
;;;; `SqlMvccConflict` from `SqlCommitOutcomeUnknown`), sealed handles, zero-JSON
;;;; parameters/cells/rows, codecs, and sealed `VerifiedQuery`.

(in-package #:effect-sql)

;; Turso native transaction modes (`MandrillSqlTxMode`) ------------------------

(eff:def-enum SqlTxMode (:prefix sql-tx-mode
                         :code-type :u32
                         :to-string sql-tx-mode-name
                         :sql cl:nil
                         :html cl:nil)
  (TxConcurrent "BEGIN CONCURRENT" :code ffi:+mandrill-sql-tx-concurrent+)
  (TxDeferred   "BEGIN DEFERRED"   :code ffi:+mandrill-sql-tx-deferred+)
  (TxImmediate  "BEGIN IMMEDIATE"  :code ffi:+mandrill-sql-tx-immediate+)
  (TxExclusive  "BEGIN EXCLUSIVE"  :code ffi:+mandrill-sql-tx-exclusive+))

;; Exhaustive `SqlError` (`SqlCommitOutcomeUnknown` is NEVER retried) ----------

(eff:def-status-error SqlError (:unexpected SqlUnexpectedStatus
                                :to-status sql-error->status)
  (ffi:+mandrill-status-invalid-arg+            SqlInvalidArg)
  (ffi:+mandrill-status-invalid-config+         SqlInvalidConfig)
  (ffi:+mandrill-status-memory-underbudget+     SqlMemoryUnderbudget)
  (ffi:+mandrill-status-no-slot+                SqlNoSlot)
  (ffi:+mandrill-status-closed+                 SqlClosed)
  (ffi:+mandrill-status-timeout+                SqlTimeout)
  (ffi:+mandrill-status-cancelled+              SqlCancelled :unit "cancelled")
  (ffi:+mandrill-status-not-found+              SqlRowAbsent)
  (ffi:+mandrill-status-conflict+               SqlMvccConflict)
  (ffi:+mandrill-status-commit-outcome-unknown+ SqlCommitOutcomeUnknown)
  (ffi:+mandrill-status-io-error+               SqlIoError)
  (ffi:+mandrill-status-protocol-error+         SqlProtocolError)
  (cl:nil                                       SqlDecodeError)
  (cl:nil                                       SqlMigrationError)
  (ffi:+mandrill-status-subsystem-disabled+     SqlSubsystemDisabled)
  (ffi:+mandrill-status-internal-defect+        SqlInternalDefect)
  (ffi:+mandrill-status-row-limit+              SqlRowLimit)
  (ffi:+mandrill-status-maintenance-required+   SqlMaintenanceRequired)
  (ffi:+mandrill-status-replica-not-authoritative+ SqlReplicaNotAuthoritative))

(coalton-toplevel

  (declare sql-commit-error-from-status (I32 * String -> SqlError))
  (define (sql-commit-error-from-status code ctx)
    (cond
      ((== code (lisp (-> I32) () ffi:+mandrill-status-conflict+))
       (SqlMvccConflict (eff:cat "Turso MVCC write conflict on commit: " ctx)))
      ((== code (lisp (-> I32) () ffi:+mandrill-status-commit-outcome-unknown+))
       (SqlCommitOutcomeUnknown
        (eff:cat "Turso commit outcome unknown (connection quarantined; do NOT silently retry): " ctx)))
      (True (sql-error-from-status code ctx))))

  (declare sql-error-mvcc-conflict? (SqlError -> Boolean))
  (define (sql-error-mvcc-conflict? err)
    (match err ((SqlMvccConflict _) True) (_ False)))

  (declare sql-error-commit-outcome-unknown? (SqlError -> Boolean))
  (define (sql-error-commit-outcome-unknown? err)
    (match err ((SqlCommitOutcomeUnknown _) True) (_ False)))

  (declare sql-error-row-limit? (SqlError -> Boolean))
  (define (sql-error-row-limit? err)
    (match err ((SqlRowLimit _) True) (_ False)))

  (declare sql-error-maintenance-required? (SqlError -> Boolean))
  (define (sql-error-maintenance-required? err)
    (match err ((SqlMaintenanceRequired _) True) (_ False)))

  (declare sql-error-replica-not-authoritative? (SqlError -> Boolean))
  (define (sql-error-replica-not-authoritative? err)
    (match err ((SqlReplicaNotAuthoritative _) True) (_ False)))

  (declare sql-error-distinct-code (SqlError -> I64))
  (define (sql-error-distinct-code err)
    "Map `SqlError` to its certified Domain 20 ACL2 distinct error code (`0..8`, never collapsed)."
    (match err
      ((SqlRowLimit _)
       (lisp (-> I64) () (fk:sqlcfg-error-tag-distinct-code :row-limit)))
      ((SqlMaintenanceRequired _)
       (lisp (-> I64) () (fk:sqlcfg-error-tag-distinct-code :maintenance-required)))
      ((SqlReplicaNotAuthoritative _)
       (lisp (-> I64) () (fk:sqlcfg-error-tag-distinct-code :replica-not-authoritative)))
      ((SqlCommitOutcomeUnknown _)
       (lisp (-> I64) () (fk:sqlcfg-error-tag-distinct-code :commit-outcome-unknown)))
      ((SqlMvccConflict _)
       (lisp (-> I64) () (fk:sqlcfg-error-tag-distinct-code :conflict)))
      ((SqlInvalidConfig _)
       (lisp (-> I64) () (fk:sqlcfg-error-tag-distinct-code :configuration)))
      ((SqlMemoryUnderbudget _)
       (lisp (-> I64) () (fk:sqlcfg-error-tag-distinct-code :memory)))
      (_
       (lisp (-> I64) () (fk:sqlcfg-error-tag-distinct-code :protocol)))))

  (declare sql-error-retryable? (SqlError -> Boolean))
  (define (sql-error-retryable? err) (sql-error-mvcc-conflict? err)))

;; Sealed Turso handles & result metadata --------------------------------------

(eff:def-record SqlPool (:sealed cl:t :prefix sql-pool)
  (:rt           eff:RuntimeHandle :accessor %sql-pool-rt)
  (:id           :u64              :accessor sql-pool-id)
  (:url          :string           :accessor sql-pool-url)
  (:mvcc-enabled :bool             :accessor sql-pool-mvcc-enabled?)
  (:read-only    :bool             :accessor sql-pool-read-only?))

(eff:def-record SqlPragma (:prefix sql-pragma :make make-sql-pragma)
  (:key   :string)
  (:value :string))

(eff:def-record SqlPoolOpenConfig (:prefix sql-pool-open-config :builder sql-pool-open-config)
  (:url                        :string)
  (:vfs                        :string           :default "")
  (:encryption-cipher          :string           :default "")
  (:encryption-hexkey          :string           :default "")
  (:sync-remote-url            :string           :default "")
  (:sync-auth-token            :string           :default "")
  (:sync-client-name           :string           :default "")
  (:pragmas                    (:list SqlPragma) :default coalton:Nil)
  (:busy-timeout-ms            :u64              :default (effect:ms 5 s))
  (:acquire-timeout-ms         :u64              :default 0)
  (:idle-timeout-ms            :u64              :default 0)
  (:max-lifetime-ms            :u64              :default 0)
  (:sync-long-poll-timeout-ms  :u64              :default 0)
  (:max-connections            :u32              :default 4)
  (:min-connections            :u32              :default 0)
  (:flags                      :u32              :default (coalton:lisp (coalton:-> coalton:U32) ()
                                                            (cl:logior mandrill-ffi:+mandrill-sql-flag-create-if-missing+
                                                                       mandrill-ffi:+mandrill-sql-flag-foreign-keys+)))
  (:experimental-features-mask :u32              :default 0)
  (:statement-cache-capacity   :u32              :default 100)
  (:sync-flags                 :u32              :default 0)
  (:prepared-sessions          :u32              :default 0)
  (:prepared-row-lanes         :u32              :default 0)
  (:prepared-rows-per-lane     :u32              :default 0)
  (:max-rows-limit             :u32              :default 0))

(coalton-toplevel
  (declare default-sql-pool-open-config (String -> SqlPoolOpenConfig))
  (define (default-sql-pool-open-config url)
    (sql-pool-open-config :url url)))

(eff:def-record SqlTx (:sealed cl:t :prefix sql-tx)
  (:rt   eff:RuntimeHandle :accessor %sql-tx-rt)
  (:id   :u64              :accessor sql-tx-id)
  (:mode SqlTxMode         :accessor sql-tx-mode))

(eff:def-record SqlRowSet (:sealed cl:t :prefix sql-rowset)
  (:rt        eff:RuntimeHandle :accessor %sql-rowset-rt)
  (:id        :u64              :accessor sql-rowset-id)
  (:row-count :u32              :accessor sql-rowset-row-count)
  (:col-count :u32              :accessor sql-rowset-col-count))

(eff:def-record SqlCursor (:sealed cl:t :prefix sql-cursor)
  (:rt          eff:RuntimeHandle :accessor %sql-cursor-rt)
  (:id          :u64              :accessor sql-cursor-id)
  (:max-rows    :u64              :accessor sql-cursor-max-rows)
  (:yielded-ref (eff:Ref U64)     :accessor %sql-cursor-yielded-ref))

(eff:def-record SqlExecResult (:prefix sql-exec :make make-sql-exec-result)
  (:rows-affected     :u64)
  (:last-insert-rowid :i64))

(eff:def-enum SqlMigrationDirection (:prefix sql-migration-direction
                                     :code-type :u32
                                     :sql cl:nil
                                     :html cl:nil)
  (SqlMigUp   "up"   :code ffi:+mandrill-sql-mig-dir-up+)
  (SqlMigDown "down" :code ffi:+mandrill-sql-mig-dir-down+))

(eff:def-record MigrationSpecV2 (:prefix migration-spec-v2 :builder migration-spec-v2)
  (:version     :i64)
  (:description :string :default "")
  (:up-sql      :string)
  (:down-sql    :string :default "")
  (:reversible  :bool   :accessor migration-spec-v2-reversible? :default coalton:True)
  (:no-tx       :bool   :accessor migration-spec-v2-no-tx?      :default coalton:False))

(eff:def-record DirtyMigrationInfo (:prefix dirty-migration :make make-dirty-migration-info)
  (:has-dirty :bool                 :accessor dirty-migration-has-dirty?)
  (:direction SqlMigrationDirection :accessor dirty-migration-direction)
  (:version   :i64)
  (:name      :string)
  (:checksum  :string))

(eff:def-record SqlMigrationPlan (:prefix sql-migration-plan :make make-sql-migration-plan)
  (:id            :u64)
  (:pending-count :u64)
  (:has-dirty     :bool       :accessor sql-migration-plan-has-dirty?)
  (:dirty-version (:opt :i64) :accessor sql-migration-plan-dirty-version))

(eff:def-record MigrationPlanDetail (:prefix migration-plan-detail :make make-migration-plan-detail)
  (:id            :u64)
  (:pending-count :u64)
  (:dirty         DirtyMigrationInfo)
  (:down-versions (:list :i64)))

(eff:def-record SqlObservationSnapshot (:prefix sql-obs :make make-sql-observation-snapshot)
  (:completed            :u64)
  (:succeeded            :u64)
  (:failed               :u64)
  (:defected             :u64)
  (:interrupted          :u64)
  (:cleanup-failed       :u64)
  (:diagnostics-recorded :u64)
  (:last-duration-ns     :u64)
  (:last-result-count    :u64)
  (:has-last-result-count :bool :accessor sql-obs-has-last-result-count?)
  (:last-operation       :u32)
  (:op-counts            (:list :u64)))

(eff:def-record SqlVerificationQuery (:prefix sql-verification-query :builder sql-verification-query)
  (:name                  :string)
  (:sql                   :string)
  (:check-expected-params :bool :accessor sql-verification-query-check-expected-params? :default coalton:False)
  (:expected-params       :u32  :default 0))

(eff:def-record SqlVerificationReport (:prefix sql-verification-report :make make-sql-verification-report)
  (:migrations-applied     :u64)
  (:queries-verified       :u64)
  (:reversibility-verified :bool :accessor sql-verification-report-reversibility-verified?))

(eff:def-record SqlMigrationEntry (:prefix sql-migration :make make-sql-migration-entry)
  (:version     :i64)
  (:description :string)
  (:up-sql      :string)
  (:down-sql    :string)
  (:reversible  :bool :accessor sql-migration-reversible?)
  (:no-tx       :bool :accessor sql-migration-no-tx?))

(eff:def-record MigrationCatalog (:sealed cl:t :prefix migration-catalog :make make-migration-catalog)
  (:entries (:list SqlMigrationEntry)))

(coalton-toplevel
  (declare migration-spec-v2-from-entry (SqlMigrationEntry -> MigrationSpecV2))
  (define (migration-spec-v2-from-entry (SqlMigrationEntry ver desc up down rev no-tx))
    (migration-spec-v2 :version ver :description desc :up-sql up :down-sql down
                       :reversible rev :no-tx no-tx))

  (declare migration-catalog->v2 (MigrationCatalog -> (List MigrationSpecV2)))
  (define (migration-catalog->v2 catalog)
    (map migration-spec-v2-from-entry (migration-catalog-entries catalog))))

;; Zero-JSON bound parameters & codecs -----------------------------------------

(coalton-toplevel

  (derive Eq)
  (define-type SqlParam
    SqlNull
    (SqlInt64 I64)
    (SqlFloat64 F64)
    (SqlBool Boolean)
    (SqlText String)
    (SqlBlob eff:Octets))

  (define-class (ToSqlParam :a)
    (to-sql-param (:a -> SqlParam)))

  (define-instance (ToSqlParam SqlParam)   (define (to-sql-param p) p))
  (define-instance (ToSqlParam I64)        (define (to-sql-param x) (SqlInt64 x)))
  (define-instance (ToSqlParam I32)        (define (to-sql-param x) (SqlInt64 (lisp (-> I64) (x) x))))
  (define-instance (ToSqlParam U32)        (define (to-sql-param x) (SqlInt64 (lisp (-> I64) (x) x))))
  (define-instance (ToSqlParam F64)        (define (to-sql-param x) (SqlFloat64 x)))
  (define-instance (ToSqlParam Boolean)    (define (to-sql-param x) (SqlBool x)))
  (define-instance (ToSqlParam String)     (define (to-sql-param x) (SqlText x)))
  (define-instance (ToSqlParam eff:Octets) (define (to-sql-param x) (SqlBlob x)))
  (define-instance (ToSqlParam :a => ToSqlParam (Optional :a))
    (define (to-sql-param opt)
      (match opt ((None) SqlNull) ((Some v) (to-sql-param v)))))

  (define-class (ToSqlParams :params)
    (to-sql-params (:params -> (List SqlParam))))

  (declare sql-params-from-param ((ToSqlParam :a) => :a -> (List SqlParam)))
  (define (sql-params-from-param x) (singleton (to-sql-param x)))

  (define-instance (ToSqlParams Unit)            (define (to-sql-params _) Nil))
  (define-instance (ToSqlParams (List SqlParam)) (define (to-sql-params xs) xs))
  (define-instance (ToSqlParams SqlParam)        (define (to-sql-params p) (singleton p)))
  (define-instance (ToSqlParams I64)             (define (to-sql-params x) (singleton (SqlInt64 x))))
  (define-instance (ToSqlParams I32)             (define (to-sql-params x) (singleton (to-sql-param x))))
  (define-instance (ToSqlParams U32)             (define (to-sql-params x) (singleton (to-sql-param x))))
  (define-instance (ToSqlParams F64)             (define (to-sql-params x) (singleton (SqlFloat64 x))))
  (define-instance (ToSqlParams Boolean)         (define (to-sql-params x) (singleton (SqlBool x))))
  (define-instance (ToSqlParams String)          (define (to-sql-params x) (singleton (SqlText x))))
  (define-instance (ToSqlParams eff:Octets)      (define (to-sql-params x) (singleton (SqlBlob x))))
  (define-instance (ToSqlParam :a => ToSqlParams (Optional :a))
    (define (to-sql-params opt) (singleton (to-sql-param opt))))
  (define-instance ((ToSqlParams :a) (ToSqlParams :b) => ToSqlParams (Tuple :a :b))
    (define (to-sql-params (Tuple a b)) (append (to-sql-params a) (to-sql-params b))))

  ;; Zero-JSON result cells, owned rows, & `RowDecoder` ------------------------

  (derive Eq)
  (define-type SqlCell
    CellNull
    (CellInt64 I64)
    (CellFloat64 F64)
    (CellBool Boolean)
    (CellText String)
    (CellBlob eff:Octets)))

(eff:def-record SqlRow (:prefix sql-row :make make-sql-row)
  (:cells (:list SqlCell)))

(coalton-toplevel

  (declare sql-row-col-count (SqlRow -> UFix))
  (define (sql-row-col-count row) (eff:list-count (.cells row)))

  (declare %nth-cell (UFix * (List SqlCell) -> (Optional SqlCell)))
  (define (%nth-cell idx cells)
    (match cells
      ((Nil) None)
      ((Cons head rest) (if (== idx 0) (Some head) (%nth-cell (- idx 1) rest)))))

  (declare sql-row-cell (UFix * SqlRow -> (Result SqlError SqlCell)))
  (define (sql-row-cell col-index row)
    (match (%nth-cell col-index (.cells row))
      ((Some cell) (Ok cell))
      ((None) (Err (SqlDecodeError
                    (eff:cat "SQL row column index " (eff:ufix->string col-index) " out of bounds"))))))

  (define-class (FromSqlCell :a)
    (from-sql-cell (SqlCell -> (Result SqlError :a))))

  (define-instance (FromSqlCell SqlCell) (define (from-sql-cell c) (Ok c)))
  (define-instance (FromSqlCell I64)
    (define (from-sql-cell cell)
      (match cell
        ((CellInt64 n) (Ok n))
        ((CellBool b)  (Ok (if b 1 0)))
        (_             (Err (SqlDecodeError "expected INTEGER (I64) SQL cell"))))))
  (define-instance (FromSqlCell F64)
    (define (from-sql-cell cell)
      (match cell
        ((CellFloat64 x) (Ok x))
        ((CellInt64 n)   (Ok (lisp (-> F64) (n) (cl:float n 1.0d0))))
        (_               (Err (SqlDecodeError "expected REAL (F64) SQL cell"))))))
  (define-instance (FromSqlCell Boolean)
    (define (from-sql-cell cell)
      (match cell
        ((CellBool b) (Ok b))
        ((CellInt64 n)
         (cond
           ((== n 0) (Ok False))
           ((== n 1) (Ok True))
           (True     (Err (SqlDecodeError "expected BOOLEAN or 0/1 INTEGER SQL cell")))))
        (_ (Err (SqlDecodeError "expected BOOLEAN SQL cell"))))))
  (define-instance (FromSqlCell String)
    (define (from-sql-cell cell)
      (match cell
        ((CellText s) (Ok s))
        (_            (Err (SqlDecodeError "expected TEXT (String) SQL cell"))))))
  (define-instance (FromSqlCell eff:Octets)
    (define (from-sql-cell cell)
      (match cell
        ((CellBlob bs) (Ok bs))
        (_             (Err (SqlDecodeError "expected BLOB (Octets) SQL cell"))))))
  (define-instance (FromSqlCell :a => FromSqlCell (Optional :a))
    (define (from-sql-cell cell)
      (match cell
        ((CellNull) (Ok None))
        (other      (map Some (from-sql-cell other))))))

  (declare sql-row-get ((FromSqlCell :a) => UFix * SqlRow -> (Result SqlError :a)))
  (define (sql-row-get col-index row)
    (do
      (cell <- (sql-row-cell col-index row))
      (from-sql-cell cell)))

  (define-class (RowDecoder :row)
    (decode-row (SqlRow -> (Result SqlError :row))))

  (define-instance (RowDecoder SqlRow)     (define (decode-row row) (Ok row)))
  (define-instance (RowDecoder Unit)       (define (decode-row _) (Ok Unit)))
  (define-instance (RowDecoder I64)        (define (decode-row row) (sql-row-get 0 row)))
  (define-instance (RowDecoder F64)        (define (decode-row row) (sql-row-get 0 row)))
  (define-instance (RowDecoder Boolean)    (define (decode-row row) (sql-row-get 0 row)))
  (define-instance (RowDecoder String)     (define (decode-row row) (sql-row-get 0 row)))
  (define-instance (RowDecoder eff:Octets) (define (decode-row row) (sql-row-get 0 row)))
  (define-instance (FromSqlCell :a => RowDecoder (Optional :a))
    (define (decode-row row) (sql-row-get 0 row)))
  (define-instance ((FromSqlCell :a) (FromSqlCell :b) => RowDecoder (Tuple :a :b))
    (define (decode-row row)
      (do
        (a <- (sql-row-get 0 row))
        (b <- (sql-row-get 1 row))
        (Ok (Tuple a b))))))

;; Sealed compile-time-verified query handle (emitted strictly by macros) ------

(eff:def-record (VerifiedQuery :params :row)
  (:sealed cl:t :prefix verified-query :make %make-verified-query)
  (:sql           :string)
  (:param-count   :ufix)
  (:col-count     :ufix)
  (:non-null-mask :u64))

(coalton-toplevel

  (declare verified-query-col-non-null? ((VerifiedQuery :params :row) * UFix -> Boolean))
  (define (verified-query-col-non-null? q col-idx)
    (if (>= col-idx 64)
        False
        (let ((mask (verified-query-non-null-mask q)))
          (lisp (-> Boolean) (col-idx mask)
            (cl:not (cl:null (cl:logbitp col-idx mask))))))))
