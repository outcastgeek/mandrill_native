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

  (define (%migration-spec-v2->ffi (MigrationSpecV2 ver desc up down rev no-tx))
    (lisp (-> eff:RawVal) (ver desc up down rev no-tx)
      (ffi:make-sql-migration-spec
       :version ver :description desc :up-sql up :down-sql down
       :reversible rev :no-tx no-tx)))

  (define (%verification-query->ffi (SqlVerificationQuery name sql-text check-p expected))
    (lisp (-> eff:RawVal) (name sql-text check-p expected)
      (ffi:make-sql-verification-query-spec
       :name name :sql sql-text
       :check-expected-params check-p
       :expected-params expected)))

  (define (%pragmas->ffi-alist pragmas)
    (match pragmas
      ((Nil) (lisp (-> eff:RawVal) () cl:nil))
      ((Cons (SqlPragma k v) rest)
       (let ((p-tail (%pragmas->ffi-alist rest)))
         (lisp (-> eff:RawVal) (k v p-tail) (cl:cons (cl:cons k v) p-tail))))))

  (define (%pool-open-config->ffi cfg)
    (let ((url (sql-pool-open-config-url cfg))
          (vfs (sql-pool-open-config-vfs cfg))
          (ec (sql-pool-open-config-encryption-cipher cfg))
          (eh (sql-pool-open-config-encryption-hexkey cfg))
          (sr (sql-pool-open-config-sync-remote-url cfg))
          (sa (sql-pool-open-config-sync-auth-token cfg))
          (sc (sql-pool-open-config-sync-client-name cfg))
          (pr (%pragmas->ffi-alist (sql-pool-open-config-pragmas cfg)))
          (busy (sql-pool-open-config-busy-timeout-ms cfg))
          (acq (sql-pool-open-config-acquire-timeout-ms cfg))
          (idle (sql-pool-open-config-idle-timeout-ms cfg))
          (max-life (sql-pool-open-config-max-lifetime-ms cfg))
          (slp (sql-pool-open-config-sync-long-poll-timeout-ms cfg))
          (max-c (sql-pool-open-config-max-connections cfg))
          (min-c (sql-pool-open-config-min-connections cfg))
          (flags (sql-pool-open-config-flags cfg))
          (exp-mask (sql-pool-open-config-experimental-features-mask cfg))
          (stmt-cap (sql-pool-open-config-statement-cache-capacity cfg))
          (sflags (sql-pool-open-config-sync-flags cfg))
          (psess (sql-pool-open-config-prepared-sessions cfg))
          (planes (sql-pool-open-config-prepared-row-lanes cfg))
          (prpl (sql-pool-open-config-prepared-rows-per-lane cfg))
          (max-rows (sql-pool-open-config-max-rows-limit cfg)))
      (lisp (-> eff:RawVal)
          (url vfs ec eh sr sa sc pr busy acq idle max-life slp
           max-c min-c flags exp-mask stmt-cap sflags psess planes prpl max-rows)
        (ffi:make-sql-pool-open-config
         :url url :vfs vfs :encryption-cipher ec :encryption-hexkey eh
         :sync-remote-url sr :sync-auth-token sa :sync-client-name sc
         :pragmas pr :busy-timeout-ms busy :acquire-timeout-ms acq
         :idle-timeout-ms idle :max-lifetime-ms max-life
         :sync-long-poll-timeout-ms slp :max-connections max-c
         :min-connections min-c :flags flags
         :experimental-features-mask exp-mask
         :statement-cache-capacity stmt-cap :sync-flags sflags
         :prepared-sessions psess :prepared-row-lanes planes
         :prepared-rows-per-lane prpl :max-rows-limit max-rows))))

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
    (cond
      ((== st (lisp (-> I32) () ffi:+mandrill-status-row-limit+))
       (sql-error-from-status st ctx))
      ((== st (lisp (-> I32) () ffi:+mandrill-status-maintenance-required+))
       (sql-error-from-status st ctx))
      ((== st (lisp (-> I32) () ffi:+mandrill-status-replica-not-authoritative+))
       (sql-error-from-status st ctx))
      ((== st (lisp (-> I32) () ffi:+mandrill-status-conflict+))
       (sql-error-from-status st ctx))
      ((== st (lisp (-> I32) () ffi:+mandrill-status-commit-outcome-unknown+))
       (sql-error-from-status st ctx))
      (True
       (SqlMigrationError (sql-error-message (sql-error-from-status st ctx))))))

  ;; Certified ACL2 Domain 20 Production Validators ----------------------------

  (declare %non-empty-string? (String -> Boolean))
  (define (%non-empty-string? s)
    (lisp (-> Boolean) (s) (cl:plusp (cl:length s))))

  (declare %hex-string-valid? (String -> Boolean))
  (define (%hex-string-valid? s)
    (lisp (-> Boolean) (s)
      (cl:every (cl:lambda (ch)
                  (cl:or (cl:and (cl:char>= ch #\0) (cl:char<= ch #\9))
                         (cl:and (cl:char>= ch #\a) (cl:char<= ch #\f))
                         (cl:and (cl:char>= ch #\A) (cl:char<= ch #\F))))
                s)))

  (declare %memory-url? (String -> Boolean))
  (define (%memory-url? url)
    (lisp (-> Boolean) (url)
      (cl:or (cl:string= url ":memory:")
             (cl:not (cl:null (cl:search ":memory:" url))))))

  (declare %journal-ident-chars? (String -> Boolean))
  (define (%journal-ident-chars? name)
    (lisp (-> Boolean) (name)
      (cl:and (cl:plusp (cl:length name))
              (cl:let ((c0 (cl:char name 0)))
                (cl:or (cl:alpha-char-p c0) (cl:char= c0 #\_)))
              (cl:every (cl:lambda (ch)
                          (cl:or (cl:alphanumericp ch) (cl:char= ch #\_)))
                        name))))

  (declare %flag-set? (U32 * U32 -> Boolean))
  (define (%flag-set? flags bit)
    (lisp (-> Boolean) (flags bit) (cl:not (cl:zerop (cl:logand flags bit)))))

  (declare validate-pool-open-config (SqlPoolOpenConfig -> (Result SqlError Unit)))
  (define (validate-pool-open-config cfg)
    "Validate `SqlPoolOpenConfig` using the certified ACL2 Domain 20 kernel."
    (let ((url (sql-pool-open-config-url cfg))
          (min-c (sql-pool-open-config-min-connections cfg))
          (max-c (sql-pool-open-config-max-connections cfg))
          (idle-ms (sql-pool-open-config-idle-timeout-ms cfg))
          (max-life-ms (sql-pool-open-config-max-lifetime-ms cfg))
          (flags (sql-pool-open-config-flags cfg))
          (exp-mask (sql-pool-open-config-experimental-features-mask cfg))
          (sync-flags (sql-pool-open-config-sync-flags cfg))
          (cipher (sql-pool-open-config-encryption-cipher cfg))
          (hexkey (sql-pool-open-config-encryption-hexkey cfg))
          (sync-url (sql-pool-open-config-sync-remote-url cfg)))
      (let ((url-ok (%non-empty-string? url))
            (is-mem (%memory-url? url))
            (ro (%flag-set? flags (lisp (-> U32) () ffi:+mandrill-sql-flag-read-only+)))
            (cim (%flag-set? flags (lisp (-> U32) () ffi:+mandrill-sql-flag-create-if-missing+)))
            (cipher-p (%non-empty-string? cipher))
            (hex-p (%non-empty-string? hexkey))
            (hex-valid (%hex-string-valid? hexkey))
            (hex-len (lisp (-> U64) (hexkey) (cl:length hexkey)))
            (sync-p (%non-empty-string? sync-url)))
        (cond
          ((not url-ok)
           (Err (SqlInvalidConfig "pool-open-with-config: URL must not be empty")))
          ((not (lisp (-> Boolean) (flags) (fk:sqlcfg-flags-valid-p flags)))
           (Err (SqlInvalidConfig "pool-open-with-config: invalid pool flags bitmask")))
          ((not (lisp (-> Boolean) (exp-mask) (fk:sqlcfg-experimental-mask-valid-p exp-mask)))
           (Err (SqlInvalidConfig "pool-open-with-config: invalid experimental features bitmask")))
          ((not (lisp (-> Boolean) (sync-flags) (fk:sqlcfg-sync-flags-valid-p sync-flags)))
           (Err (SqlInvalidConfig "pool-open-with-config: invalid sync flags bitmask")))
          ((not (lisp (-> Boolean) (min-c max-c idle-ms max-life-ms)
                  (fk:sqlcfg-pool-bounds-valid-p min-c max-c idle-ms max-life-ms)))
           (Err (SqlInvalidConfig "pool-open-with-config: invalid pool bounds (min/max connections or idle/max lifetime)")))
          ((not (lisp (-> Boolean) (ro cim) (fk:sqlcfg-read-only-compatible-p ro cim)))
           (Err (SqlInvalidConfig "pool-open-with-config: read-only is incompatible with create-if-missing")))
          ((not (lisp (-> Boolean) (cipher-p hex-p hex-valid hex-len)
                  (fk:sqlcfg-encryption-pair-valid-p cipher-p hex-p hex-valid hex-len)))
           (Err (SqlInvalidConfig "pool-open-with-config: encryption cipher and hexkey must both be absent or both valid 32/64 hex chars")))
          ((not (lisp (-> Boolean) (sync-p is-mem ro)
                  (fk:sqlcfg-sync-compatible-p sync-p is-mem ro)))
           (Err (SqlInvalidConfig "pool-open-with-config: embedded-replica sync is incompatible with :memory: or read-only pools")))
          ((not (lisp (-> Boolean) (url-ok is-mem min-c max-c idle-ms max-life-ms
                                    flags exp-mask cipher-p hex-p hex-valid hex-len sync-p)
                  (fk:sqlcfg-validate-pool-config-p
                   url-ok is-mem min-c max-c idle-ms max-life-ms
                   flags exp-mask cipher-p hex-p hex-valid hex-len sync-p)))
           (Err (SqlInvalidConfig "pool-open-with-config: rejected by ACL2 Domain 20 validator")))
          (True (Ok Unit))))))

  (declare validate-journal-name (String -> (Result SqlError Unit)))
  (define (validate-journal-name journal)
    "Validate migration journal table name via ACL2 Domain 20 `sqlcfg-journal-name-valid-p`."
    (let ((nonempty (%non-empty-string? journal))
          (jlen (lisp (-> U64) (journal) (cl:length journal)))
          (ident-ok (%journal-ident-chars? journal)))
      (if (lisp (-> Boolean) (nonempty jlen ident-ok)
            (fk:sqlcfg-journal-name-valid-p nonempty jlen ident-ok))
          (Ok Unit)
          (Err (SqlInvalidConfig (eff:cat "invalid migration journal table name: " journal))))))

  (declare validate-migration-step-gate (Boolean * Boolean * Boolean * Boolean -> (Result SqlError Unit)))
  (define (validate-migration-step-gate has-dirty no-tx has-maintenance is-replica)
    "Evaluate ACL2 Domain 20 `sqlmig-can-execute-step-p` / `sqlmig-step-denial-code`."
    (if (lisp (-> Boolean) (has-dirty no-tx has-maintenance is-replica)
          (fk:sqlmig-can-execute-step-p has-dirty no-tx has-maintenance is-replica))
        (Ok Unit)
        (let ((code (lisp (-> I64) (has-dirty no-tx has-maintenance is-replica)
                      (fk:sqlmig-step-denial-code has-dirty no-tx has-maintenance is-replica))))
          (cond
            ((== code (lisp (-> I64) () (fk:sqlcfg-err-replica-not-authoritative)))
             (Err (SqlReplicaNotAuthoritative "migration rejected on read-only/replica pool")))
            ((== code (lisp (-> I64) () (fk:sqlcfg-err-maintenance-required)))
             (Err (SqlMaintenanceRequired "no_tx migration requires explicit allow-maintenance")))
            ((== code (lisp (-> I64) () (fk:sqlcfg-err-conflict)))
             (Err (SqlMvccConflict "dirty migration must be recovered before continuing")))
            (True
             (Err (SqlProtocolError "migration step rejected by ACL2 Domain 20 gate")))))))

  (declare cursor-row-step-allowed? (U64 * U64 -> Boolean))
  (define (cursor-row-step-allowed? rows-yielded max-rows)
    (lisp (-> Boolean) (rows-yielded max-rows)
      (fk:sqlcur-row-step-allowed-p rows-yielded max-rows)))

  (declare cursor-can-settle-tx? (U64 -> Boolean))
  (define (cursor-can-settle-tx? active-cursors-for-tx)
    (lisp (-> Boolean) (active-cursors-for-tx)
      (fk:sqlcur-can-settle-tx-p active-cursors-for-tx)))

  (declare cursor-can-close-pool? (U64 -> Boolean))
  (define (cursor-can-close-pool? active-cursors-for-pool)
    (lisp (-> Boolean) (active-cursors-for-pool)
      (fk:sqlcur-can-close-pool-p active-cursors-for-pool)))

  (declare %any-no-tx? ((List MigrationSpecV2) -> Boolean))
  (define (%any-no-tx? specs)
    (match specs
      ((Nil) False)
      ((Cons head rest) (or (migration-spec-v2-no-tx? head) (%any-no-tx? rest)))))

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
      (eff:eff-succeed (%SqlPool rt-h pid url enable-mvcc False))))

  (declare pool-open-mvcc ((eff:HasSql :r) => String * U32 -> (eff:Effect :r SqlError SqlPool)))
  (define (pool-open-mvcc url max-connections)
    (pool-open url max-connections True))

  (declare pool-open-with-config ((eff:HasSql :r) => SqlPoolOpenConfig -> (eff:Effect :r SqlError SqlPool)))
  (define (pool-open-with-config cfg)
    "Open a Turso pool using full `SqlPoolOpenConfig`, validated first by ACL2 Domain 20."
    (do
      (eff:eff-from-result (validate-pool-open-config cfg))
      (rt-h <- (eff:eff-asks eff:sql-handle))
      (let rt-raw = (eff:runtime-handle-raw rt-h))
      (let ffi-cfg = (%pool-open-config->ffi cfg))
      (pid <- (eff:from-ffi-rt sql-error-from-status rt-raw "sql-pool-open-with-config"
                (fn () (lisp (-> (Result I32 U64)) (rt-raw ffi-cfg)
                         (rt:ffi-result (ffi:sql-pool-open-with-config rt-raw ffi-cfg))))))
      (let flags = (sql-pool-open-config-flags cfg))
      (let mvcc-p = (%flag-set? flags (lisp (-> U32) () ffi:+mandrill-sql-flag-mvcc+)))
      (let ro-p = (%flag-set? flags (lisp (-> U32) () ffi:+mandrill-sql-flag-read-only+)))
      (eff:eff-succeed (%SqlPool rt-h pid (sql-pool-open-config-url cfg) mvcc-p ro-p))))

  (declare with-pool-config ((eff:HasSql :r) => SqlPoolOpenConfig * (SqlPool -> (eff:Effect :r SqlError :a)) -> (eff:Effect :r SqlError :a)))
  (define (with-pool-config cfg use)
    (eff:eff-bracket (pool-open-with-config cfg)
                     (fn (pool _exit) (pool-close pool))
                     use))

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

  ;; Phase R13 Migrator v2 (custom journal, `no-tx` maintenance gate, dirty metadata) -

  (declare %take-migration-plan-detail (eff:RawVal * U64 -> (eff:Effect :r SqlError MigrationPlanDetail)))
  (define (%take-migration-plan-detail rt-raw plan-id)
    (eff:from-ffi-rt %migration-err rt-raw "sql-take-migration-plan-detail"
      (fn ()
        (let ((mk make-migration-plan-detail)
              (mk-dirty make-dirty-migration-info)
              (mk-up SqlMigUp)
              (mk-down SqlMigDown)
              (t-val True)
              (f-val False))
          (lisp (-> (Result I32 MigrationPlanDetail))
              (rt-raw plan-id mk mk-dirty mk-up mk-down t-val f-val)
            (cl:multiple-value-bind (st pending raw-dirty versions)
                (ffi:sql-take-migration-plan-detail rt-raw plan-id)
              (cl:if (cl:zerop st)
                     (cl:let* ((dir (cl:if (cl:= (ffi:sql-dirty-migration-info-direction raw-dirty)
                                                 ffi:+mandrill-sql-mig-dir-down+)
                                           mk-down
                                           mk-up))
                               (dirty (coalton:call-coalton-function
                                       mk-dirty
                                       (cl:if (ffi:sql-dirty-migration-info-has-dirty raw-dirty) t-val f-val)
                                       dir
                                       (ffi:sql-dirty-migration-info-version raw-dirty)
                                       (ffi:sql-dirty-migration-info-name raw-dirty)
                                       (ffi:sql-dirty-migration-info-checksum raw-dirty))))
                       (rt:make-result-ok
                        (coalton:call-coalton-function mk plan-id pending dirty versions)))
                     (rt:make-result-err st))))))))

  (declare migrate-up-v2 ((eff:HasSql :r) => SqlPool * String * (List MigrationSpecV2) * Boolean -> (eff:Effect :r SqlError Unit)))
  (define (migrate-up-v2 pool journal specs allow-maintenance)
    "Apply pending v2 migrations (custom journal, `no-tx`, maintenance guard) via `EventRing`."
    (do
      (eff:eff-from-result (validate-journal-name journal))
      (eff:eff-from-result (validate-migration-step-gate False (%any-no-tx? specs) allow-maintenance (sql-pool-read-only? pool)))
      (let pid = (sql-pool-id pool))
      (let ffi-specs = (%marshal-list %migration-spec-v2->ffi specs))
      (eff:eff-void
       (%await-sql-op
        (fn (rt-raw op-id)
          (lisp (-> I32) (rt-raw pid journal ffi-specs op-id allow-maintenance)
            (ffi:sql-migrate-up-v2-async rt-raw pid journal ffi-specs op-id :allow-maintenance allow-maintenance)))
        %migration-err "sql-migrate-up-v2-async"))))

  (declare migrate-down-v2 ((eff:HasSql :r) => SqlPool * String * (List MigrationSpecV2) * UFix * Boolean -> (eff:Effect :r SqlError Unit)))
  (define (migrate-down-v2 pool journal specs step-count allow-maintenance)
    "Revert `step-count` applied reversible v2 migrations via `EventRing`."
    (do
      (eff:eff-from-result (validate-journal-name journal))
      (eff:eff-from-result (validate-migration-step-gate False (%any-no-tx? specs) allow-maintenance (sql-pool-read-only? pool)))
      (if (== step-count 0)
          (eff:eff-unit)
          (let ((pid (sql-pool-id pool))
                (ffi-specs (%marshal-list %migration-spec-v2->ffi specs)))
            (eff:eff-void
             (%await-sql-op
              (fn (rt-raw op-id)
                (lisp (-> I32) (rt-raw pid journal ffi-specs step-count op-id allow-maintenance)
                  (ffi:sql-migrate-down-v2-async rt-raw pid journal ffi-specs step-count op-id :allow-maintenance allow-maintenance)))
              %migration-err "sql-migrate-down-v2-async"))))))

  (declare migrate-plan-v2 ((eff:HasSql :r) => SqlPool * String * (List MigrationSpecV2) -> (eff:Effect :r SqlError MigrationPlanDetail)))
  (define (migrate-plan-v2 pool journal specs)
    "Inspect dirty migration metadata and planned down versions asynchronously via `EventRing`."
    (do
      (eff:eff-from-result (validate-journal-name journal))
      (let pid = (sql-pool-id pool))
      (let ffi-specs = (%marshal-list %migration-spec-v2->ffi specs))
      (eff:eff-uninterruptible
       (do
         (rt-h <- (eff:eff-asks eff:sql-handle))
         (let rt-raw = (eff:runtime-handle-raw rt-h))
         (ev <- (eff:eff-interruptible
                 (%await-sql-op
                  (fn (h-raw op-id)
                    (lisp (-> I32) (h-raw pid journal ffi-specs op-id)
                      (ffi:sql-migrate-plan-v2-async h-raw pid journal ffi-specs op-id)))
                  %migration-err "sql-migrate-plan-v2-async")))
         (%take-migration-plan-detail rt-raw (eff:async-event-resource-id ev))))))

  (declare migrate-recover-v2 ((eff:HasSql :r) => SqlPool * String * (List MigrationSpecV2) * Boolean * Boolean -> (eff:Effect :r SqlError Unit)))
  (define (migrate-recover-v2 pool journal specs step-applied? allow-maintenance)
    "Recover a dirty v2 migration journal entry asynchronously via `EventRing`."
    (do
      (eff:eff-from-result (validate-journal-name journal))
      (eff:eff-from-result (validate-migration-step-gate False (%any-no-tx? specs) allow-maintenance (sql-pool-read-only? pool)))
      (let pid = (sql-pool-id pool))
      (let ffi-specs = (%marshal-list %migration-spec-v2->ffi specs))
      (eff:eff-void
       (%await-sql-op
        (fn (rt-raw op-id)
          (lisp (-> I32) (rt-raw pid journal ffi-specs step-applied? op-id allow-maintenance)
            (ffi:sql-migrate-recover-v2-async rt-raw pid journal ffi-specs step-applied? op-id :allow-maintenance allow-maintenance)))
        %migration-err "sql-migrate-recover-v2-async"))))

  ;; Redacted telemetry snapshot & isolated catalog verification ---------------

  (declare sql-telemetry-snapshot ((eff:HasSql :r) => Void -> (eff:Effect :r SqlError SqlObservationSnapshot)))
  (define (sql-telemetry-snapshot)
    "Capture a redacted `SqlObservationSnapshot` and verify ACL2 Domain 20 conservation."
    (do
      (rt-h <- (eff:eff-asks eff:sql-handle))
      (let rt-raw = (eff:runtime-handle-raw rt-h))
      (snap <- (eff:from-ffi-rt sql-error-from-status rt-raw "sql-telemetry-snapshot"
                 (fn ()
                   (let ((mk make-sql-observation-snapshot)
                         (t-val True)
                         (f-val False))
                     (lisp (-> (Result I32 SqlObservationSnapshot)) (rt-raw mk t-val f-val)
                       (cl:multiple-value-bind (st raw) (ffi:sql-telemetry-snapshot rt-raw)
                         (cl:if (cl:zerop st)
                                (rt:make-result-ok
                                 (coalton:call-coalton-function
                                  mk
                                  (ffi:sql-observation-snapshot-completed raw)
                                  (ffi:sql-observation-snapshot-succeeded raw)
                                  (ffi:sql-observation-snapshot-failed raw)
                                  (ffi:sql-observation-snapshot-defected raw)
                                  (ffi:sql-observation-snapshot-interrupted raw)
                                  (ffi:sql-observation-snapshot-cleanup-failed raw)
                                  (ffi:sql-observation-snapshot-diagnostics-recorded raw)
                                  (ffi:sql-observation-snapshot-last-duration-ns raw)
                                  (ffi:sql-observation-snapshot-last-result-count raw)
                                  (cl:if (ffi:sql-observation-snapshot-has-last-result-count raw) t-val f-val)
                                  (ffi:sql-observation-snapshot-last-operation raw)
                                  (cl:coerce (ffi:sql-observation-snapshot-op-counts raw) 'cl:list)))
                                (rt:make-result-err st))))))))
      (let c = (sql-obs-completed snap))
      (let s = (sql-obs-succeeded snap))
      (let f = (sql-obs-failed snap))
      (let d = (sql-obs-defected snap))
      (let i = (sql-obs-interrupted snap))
      (let cf = (sql-obs-cleanup-failed snap))
      (eff:require (lisp (-> Boolean) (c s f d i cf) (fk:sqlobs-counts-conserved-p c s f d i cf))
                   (SqlProtocolError "SqlObservationSnapshot violated ACL2 Domain 20 counter conservation"))
      (eff:require (lisp (-> Boolean) () (fk:sqlobs-record-redacted-p cl:nil cl:nil cl:nil))
                   (SqlProtocolError "SqlObservationSnapshot violated ACL2 Domain 20 redaction invariant"))
      (eff:eff-succeed snap)))

  (declare sql-verify-catalog ((eff:HasSql :r) => String * (List MigrationSpecV2) * (List SqlVerificationQuery) * Boolean -> (eff:Effect :r SqlError SqlVerificationReport)))
  (define (sql-verify-catalog journal specs queries verify-reversibility)
    "Verify a migration catalog and queries against an isolated in-memory Turso database."
    (do
      (eff:eff-from-result (validate-journal-name journal))
      (rt-h <- (eff:eff-asks eff:sql-handle))
      (let rt-raw = (eff:runtime-handle-raw rt-h))
      (let ffi-specs = (%marshal-list %migration-spec-v2->ffi specs))
      (let ffi-queries = (%marshal-list %verification-query->ffi queries))
      (eff:from-ffi-rt %migration-err rt-raw "sql-verify-catalog"
        (fn ()
          (let ((mk make-sql-verification-report)
                (t-val True)
                (f-val False))
            (lisp (-> (Result I32 SqlVerificationReport))
                (rt-raw journal ffi-specs ffi-queries verify-reversibility mk t-val f-val)
              (cl:multiple-value-bind (st rep)
                  (ffi:sql-verify-catalog rt-raw journal ffi-specs ffi-queries
                                          :verify-reversibility verify-reversibility)
                (cl:if (cl:zerop st)
                       (rt:make-result-ok
                        (coalton:call-coalton-function
                         mk
                         (ffi:sql-verification-report-migrations-applied rep)
                         (ffi:sql-verification-report-queries-verified rep)
                         (cl:if (ffi:sql-verification-report-reversibility-verified rep) t-val f-val)))
                       (rt:make-result-err st)))))))))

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

  ;; Direct `SqlClient::{first, scalar, batch}` & Atomic Prepared Batch Ops ----

  (declare %decode-row-from-rowset-id
           ((RowDecoder :row) => eff:RuntimeHandle * eff:RawVal * U64 -> (eff:Effect :r SqlError :row)))
  (define (%decode-row-from-rowset-id rt-h rt-raw rs-id)
    (eff:eff-bracket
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
          (_                 (%release-rowset-id-sync rt-raw rs-id)))))
     (fn (rs _exit) (%release-rowset rs))
     (fn (rs)
       (do
         (raw-row <- (rowset-read-row rs 0))
         (eff:eff-from-result (decode-row raw-row))))))

  (declare %string->ffi (String -> eff:RawVal))
  (define (%string->ffi s)
    (lisp (-> eff:RawVal) (s) s))

  (declare sql-query-first
           ((eff:HasSql :r) (ToSqlParams :params) (RowDecoder :row) =>
            SqlPool * (VerifiedQuery :params :row) * :params -> (eff:Effect :r SqlError (Optional :row))))
  (define (sql-query-first pool query params)
    "Execute a verified single-row optional query directly on `pool` via `SqlClient::first` (`sql-query-first-async`)."
    (let ((param-list (to-sql-params params)))
      (do
        (%check-param-arity query param-list)
        (let pid = (sql-pool-id pool))
        (let sql-text = (verified-query-sql query))
        (let ffi-params = (%marshal-list %sql-param->ffi param-list))
        (eff:eff-uninterruptible
         (do
           (rt-h <- (eff:eff-asks eff:sql-handle))
           (let rt-raw = (eff:runtime-handle-raw rt-h))
           (ev <- (eff:eff-interruptible
                   (%await-sql-op
                    (fn (h-raw op-id)
                      (lisp (-> I32) (h-raw pid sql-text op-id ffi-params)
                        (ffi:sql-query-first-async h-raw pid sql-text op-id :params ffi-params)))
                    sql-error-from-status "sql-query-first-async")))
           (let has-row = (eff:async-event-aux-id ev))
           (if (== has-row 0)
               (eff:eff-succeed None)
               (eff:eff-map Some
                 (%decode-row-from-rowset-id rt-h rt-raw (eff:async-event-resource-id ev)))))))))

  (declare sql-query-scalar
           ((eff:HasSql :r) (ToSqlParams :params) (RowDecoder :row) =>
            SqlPool * (VerifiedQuery :params :row) * :params -> (eff:Effect :r SqlError :row)))
  (define (sql-query-scalar pool query params)
    "Execute a verified required ordinal-0 scalar query directly on `pool` via `SqlClient::scalar` (`sql-query-scalar-async`)."
    (let ((param-list (to-sql-params params)))
      (do
        (%check-param-arity query param-list)
        (let pid = (sql-pool-id pool))
        (let sql-text = (verified-query-sql query))
        (let ffi-params = (%marshal-list %sql-param->ffi param-list))
        (eff:eff-uninterruptible
         (do
           (rt-h <- (eff:eff-asks eff:sql-handle))
           (let rt-raw = (eff:runtime-handle-raw rt-h))
           (ev <- (eff:eff-interruptible
                   (%await-sql-op
                    (fn (h-raw op-id)
                      (lisp (-> I32) (h-raw pid sql-text op-id ffi-params)
                        (ffi:sql-query-scalar-async h-raw pid sql-text op-id :params ffi-params)))
                    sql-error-from-status "sql-query-scalar-async")))
           (%decode-row-from-rowset-id rt-h rt-raw (eff:async-event-resource-id ev)))))))

  (declare sql-exec-batch
           ((eff:HasSql :r) => SqlPool * (List String) -> (eff:Effect :r SqlError SqlExecResult)))
  (define (sql-exec-batch pool statements)
    "Execute an ordered batch of SQL statements directly on `pool` via `SqlClient::batch` (`sql-exec-batch-async`)."
    (let ((pid (sql-pool-id pool))
          (ffi-stmts (%marshal-list %string->ffi statements)))
      (%exec-statement-from-op
       (fn (rt-raw op-id)
         (lisp (-> I32) (rt-raw pid ffi-stmts op-id)
           (ffi:sql-exec-batch-async rt-raw pid ffi-stmts op-id)))
       "sql-exec-batch-async")))

  (declare sql-exec-batch-atomic
           ((eff:HasSql :r) => SqlPool * (List String) -> (eff:Effect :r SqlError SqlExecResult)))
  (define (sql-exec-batch-atomic pool statements)
    "Execute an atomic prepared SQL batch on `pool` via `PreparedSqlStatementPool`, `PreparedSqlBatchPool`, and `PreparedSqlRowsPool`."
    (let ((pid (sql-pool-id pool))
          (ffi-stmts (%marshal-list %string->ffi statements)))
      (%exec-statement-from-op
       (fn (rt-raw op-id)
         (lisp (-> I32) (rt-raw pid ffi-stmts op-id)
           (ffi:sql-exec-batch-atomic-async rt-raw pid ffi-stmts op-id)))
       "sql-exec-batch-atomic-async")))

  ;; True Streaming `NativeCursor` (Row-by-Row over `EventRing`) ---------------

  (declare sql-cursor-rows-yielded (SqlCursor -> (eff:Effect :r SqlError U64)))
  (define (sql-cursor-rows-yielded cursor)
    (eff:ref-get (%sql-cursor-yielded-ref cursor)))

  (declare cursor-close (SqlCursor -> (eff:Effect :r SqlError Unit)))
  (define (cursor-close cursor)
    (let ((rt-raw (eff:runtime-handle-raw (%sql-cursor-rt cursor)))
          (cid (sql-cursor-id cursor)))
      (eff:from-ffi-rt sql-error-from-status rt-raw "sql-cursor-close"
        (fn () (lisp (-> (Result I32 Unit)) (rt-raw cid)
                 (rt:ffi-status (ffi:sql-cursor-close rt-raw cid)))))))

  (declare %open-cursor-raw ((eff:HasSql :r) => U64 * U64 * String * (List SqlParam) * U64 -> (eff:Effect :r SqlError SqlCursor)))
  (define (%open-cursor-raw pool-id tx-id sql-text param-list max-rows)
    (let ((ffi-params (%marshal-list %sql-param->ffi param-list)))
      (eff:eff-uninterruptible
       (do
         (rt-h <- (eff:eff-asks eff:sql-handle))
         (ev <- (eff:eff-interruptible
                 (%await-sql-op
                  (fn (rt-raw op-id)
                    (lisp (-> I32) (rt-raw pool-id tx-id sql-text op-id ffi-params max-rows)
                      (ffi:sql-cursor-open-async rt-raw pool-id tx-id sql-text op-id
                                                 :params ffi-params :max-rows max-rows)))
                  sql-error-from-status "sql-cursor-open-async")))
         (let cid = (eff:async-event-resource-id ev))
         (yref <- (eff:ref-make (the U64 0)))
         (eff:eff-succeed (%SqlCursor rt-h cid max-rows yref))))))

  (declare cursor-open ((eff:HasSql :r) (ToSqlParams :params) => SqlTx * (VerifiedQuery :params :row) * :params * U64 -> (eff:Effect :r SqlError SqlCursor)))
  (define (cursor-open tx query params max-rows)
    (let ((param-list (to-sql-params params)))
      (do
        (%check-param-arity query param-list)
        (%open-cursor-raw 0 (sql-tx-id tx) (verified-query-sql query) param-list max-rows))))

  (declare pool-cursor-open ((eff:HasSql :r) (ToSqlParams :params) => SqlPool * (VerifiedQuery :params :row) * :params * U64 -> (eff:Effect :r SqlError SqlCursor)))
  (define (pool-cursor-open pool query params max-rows)
    (let ((param-list (to-sql-params params)))
      (do
        (%check-param-arity query param-list)
        (%open-cursor-raw (sql-pool-id pool) 0 (verified-query-sql query) param-list max-rows))))

  (declare with-cursor ((eff:HasSql :r) (ToSqlParams :params) => SqlTx * (VerifiedQuery :params :row) * :params * U64 * (SqlCursor -> (eff:Effect :r SqlError :a)) -> (eff:Effect :r SqlError :a)))
  (define (with-cursor tx query params max-rows use)
    (eff:eff-bracket (cursor-open tx query params max-rows)
                     (fn (cur _exit) (cursor-close cur))
                     use))

  (declare with-pool-cursor ((eff:HasSql :r) (ToSqlParams :params) => SqlPool * (VerifiedQuery :params :row) * :params * U64 * (SqlCursor -> (eff:Effect :r SqlError :a)) -> (eff:Effect :r SqlError :a)))
  (define (with-pool-cursor pool query params max-rows use)
    (eff:eff-bracket (pool-cursor-open pool query params max-rows)
                     (fn (cur _exit) (cursor-close cur))
                     use))

  (declare cursor-next ((eff:HasSql :r) (RowDecoder :row) => SqlCursor -> (eff:Effect :r SqlError (Optional :row))))
  (define (cursor-next cursor)
    "Advance `NativeCursor` by one row asynchronously, decoding row 0 and releasing the 1-row `SqlRowSet`."
    (let ((cid (sql-cursor-id cursor))
          (max-rows (sql-cursor-max-rows cursor))
          (yref (%sql-cursor-yielded-ref cursor)))
      (eff:eff-uninterruptible
       (do
         (rt-h <- (eff:eff-asks eff:sql-handle))
         (let rt-raw = (eff:runtime-handle-raw rt-h))
         (ev <- (eff:eff-interruptible
                 (%await-sql-op
                  (fn (h-raw op-id)
                    (lisp (-> I32) (h-raw cid op-id)
                      (ffi:sql-cursor-next-async h-raw cid op-id)))
                  sql-error-from-status "sql-cursor-next-async")))
         (let rs-id = (eff:async-event-resource-id ev))
         (let has-row = (eff:async-event-aux-id ev))
         (if (== has-row 0)
             (eff:eff-succeed None)
             (eff:eff-bracket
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
                   (_                 (%release-rowset-id-sync rt-raw rs-id)))))
              (fn (rs _exit) (%release-rowset rs))
              (fn (rs)
                (do
                  (yielded <- (eff:ref-get yref))
                  (eff:require (cursor-row-step-allowed? yielded max-rows)
                               (SqlRowLimit "cursor-next: max_rows limit exceeded"))
                  (raw-row <- (rowset-read-row rs 0))
                  (decoded <- (eff:eff-from-result (decode-row raw-row)))
                  (_ <- (eff:ref-set yref (+ yielded 1)))
                  (eff:eff-succeed (Some decoded))))))))))

  (declare %cursor-pull-stream ((eff:HasSql :r) (RowDecoder :row) => SqlCursor -> (eff:Stream :r SqlError :row)))
  (define (%cursor-pull-stream cursor)
    (eff:stream-flat-map
     (fn (opt-row)
       (match opt-row
         ((None)     (eff:stream-empty))
         ((Some row) (eff:stream-concat
                      (eff:stream-succeed row)
                      (%cursor-pull-stream cursor)))))
     (eff:stream-from-effect (cursor-next cursor))))

  (declare stream-cursor-bounded ((eff:HasSql :r) (ToSqlParams :params) (RowDecoder :row) => SqlTx * (VerifiedQuery :params :row) * :params * U64 -> (eff:Stream :r SqlError :row)))
  (define (stream-cursor-bounded tx query params max-rows)
    "True streaming `NativeCursor` pull stream bound to `tx` with row cap `max-rows` (`0` = unbounded).
     Uses `eff:stream-bracket` so the cursor closes deterministically once on EOF, `stream-take` early stop,
     error (including `SqlRowLimit`), defect, or cancellation."
    (eff:stream-bracket
     (cursor-open tx query params max-rows)
     cursor-close
     %cursor-pull-stream))

  (declare stream-cursor ((eff:HasSql :r) (ToSqlParams :params) (RowDecoder :row) => SqlTx * (VerifiedQuery :params :row) * :params -> (eff:Stream :r SqlError :row)))
  (define (stream-cursor tx query params)
    (stream-cursor-bounded tx query params 0))

  (declare pool-stream-cursor-bounded ((eff:HasSql :r) (ToSqlParams :params) (RowDecoder :row) => SqlPool * (VerifiedQuery :params :row) * :params * U64 -> (eff:Stream :r SqlError :row)))
  (define (pool-stream-cursor-bounded pool query params max-rows)
    "True streaming pool-level `NativeCursor` pull stream with row cap `max-rows` (`0` = unbounded).
     Uses `eff:stream-bracket` so the cursor closes deterministically once on EOF, `stream-take` early stop,
     error, defect, or cancellation."
    (eff:stream-bracket
     (pool-cursor-open pool query params max-rows)
     cursor-close
     %cursor-pull-stream))

  (declare pool-stream-cursor ((eff:HasSql :r) (ToSqlParams :params) (RowDecoder :row) => SqlPool * (VerifiedQuery :params :row) * :params -> (eff:Stream :r SqlError :row)))
  (define (pool-stream-cursor pool query params)
    (pool-stream-cursor-bounded pool query params 0)))
