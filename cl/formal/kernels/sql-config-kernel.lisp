;;;; cl/formal/kernels/sql-config-kernel.lisp
;;;;
;;;; Domain 20: Guard-verified pure ANSI-CL `crates/effect_sql` policy,
;;;; configuration, migrator, observation, cursor linearity, and distinct
;;;; error-mapping kernel (extending Domain 11).
;;;;
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; compiled natively in SBCL via `cl/formal/mandrill-formal-kernels.asd` with
;;;; ZERO ACL2 runtime packages loaded.

(in-package "MANDRILL-FORMAL-KERNELS")

;;; ===========================================================================
;;; 1. Domain 20 Constants (1:1 with `crates/effect_sql` & `mandrill_runtime`)
;;; ===========================================================================

;;; Pool option flag bits

(defun sqlcfg-flag-mvcc ()
  "Pool option flag bit for MVCC concurrency (`1 << 0`)."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun sqlcfg-flag-read-only ()
  "Pool option flag bit for read-only connections (`1 << 1`)."
  (declare (xargs :guard t :verify-guards t))
  2)

(defun sqlcfg-flag-create-if-missing ()
  "Pool option flag bit for creating database file if missing (`1 << 2`)."
  (declare (xargs :guard t :verify-guards t))
  4)

(defun sqlcfg-flag-shared-cache ()
  "Pool option flag bit for SQLite/Turso shared cache (`1 << 3`)."
  (declare (xargs :guard t :verify-guards t))
  8)

(defun sqlcfg-flag-immutable ()
  "Pool option flag bit for immutable database mode (`1 << 4`)."
  (declare (xargs :guard t :verify-guards t))
  16)

(defun sqlcfg-flag-test-before-acquire ()
  "Pool option flag bit for connection liveness check before acquire (`1 << 5`)."
  (declare (xargs :guard t :verify-guards t))
  32)

(defun sqlcfg-flag-foreign-keys ()
  "Pool option flag bit for enforcing SQL foreign keys (`1 << 6`)."
  (declare (xargs :guard t :verify-guards t))
  64)

(defun sqlcfg-flag-log-statements ()
  "Pool option flag bit for logging executed statements (`1 << 7`)."
  (declare (xargs :guard t :verify-guards t))
  128)

(defun sqlcfg-flag-log-slow-statements ()
  "Pool option flag bit for logging slow statements (`1 << 8`)."
  (declare (xargs :guard t :verify-guards t))
  256)

(defun sqlcfg-flags-valid-mask ()
  "Bitmask of all valid pool option flag bits (`511`, bits 0..8)."
  (declare (xargs :guard t :verify-guards t))
  511)

;;; Experimental feature mask (9 bits for `Attach..WithoutRowid`)

(defun sqlcfg-exp-feature-mask-max ()
  "Maximum valid bitmask for experimental SQL features (`511`, 9 bits)."
  (declare (xargs :guard t :verify-guards t))
  511)

;;; Sync flag mask

(defun sqlcfg-sync-flags-valid-mask ()
  "Bitmask of all valid embedded-replica sync flag bits (`15`, bits 0..3)."
  (declare (xargs :guard t :verify-guards t))
  15)

;;; `SqlOperation` enum (9 variants)

(defun sqlobs-op-execute ()
  "SqlOperation variant tag for `Execute`."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun sqlobs-op-query ()
  "SqlOperation variant tag for `Query`."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun sqlobs-op-first ()
  "SqlOperation variant tag for `First`."
  (declare (xargs :guard t :verify-guards t))
  2)

(defun sqlobs-op-scalar ()
  "SqlOperation variant tag for `Scalar`."
  (declare (xargs :guard t :verify-guards t))
  3)

(defun sqlobs-op-fold ()
  "SqlOperation variant tag for `Fold`."
  (declare (xargs :guard t :verify-guards t))
  4)

(defun sqlobs-op-batch ()
  "SqlOperation variant tag for `Batch`."
  (declare (xargs :guard t :verify-guards t))
  5)

(defun sqlobs-op-transaction ()
  "SqlOperation variant tag for `Transaction`."
  (declare (xargs :guard t :verify-guards t))
  6)

(defun sqlobs-op-savepoint ()
  "SqlOperation variant tag for `Savepoint`."
  (declare (xargs :guard t :verify-guards t))
  7)

(defun sqlobs-op-migration ()
  "SqlOperation variant tag for `Migration`."
  (declare (xargs :guard t :verify-guards t))
  8)

;;; Migration directions

(defun sqlmig-dir-up ()
  "Migration direction tag for forward (`Up`) migration."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun sqlmig-dir-down ()
  "Migration direction tag for rollback (`Down`) migration."
  (declare (xargs :guard t :verify-guards t))
  1)

;;; 5-channel `Exit` tags for migration guard model

(defun sqlmig-exit-succeed ()
  "5-channel Exit tag: `Exit::Succeed`."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun sqlmig-exit-fail ()
  "5-channel Exit tag: `Exit::Fail`."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun sqlmig-exit-die ()
  "5-channel Exit tag: `Exit::Die`."
  (declare (xargs :guard t :verify-guards t))
  2)

(defun sqlmig-exit-interrupt ()
  "5-channel Exit tag: `Exit::Interrupt`."
  (declare (xargs :guard t :verify-guards t))
  3)

(defun sqlmig-exit-finalization ()
  "5-channel Exit tag: `Exit::Finalization`."
  (declare (xargs :guard t :verify-guards t))
  4)

;;; Distinct SQL error codes (NEVER collapsed!)

(defun sqlcfg-err-ok ()
  "Distinct SQL error code: success (`0`)."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun sqlcfg-err-row-limit ()
  "Distinct SQL error code: `RowLimit` (`1`)."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun sqlcfg-err-maintenance-required ()
  "Distinct SQL error code: `MaintenanceRequired` (`2`)."
  (declare (xargs :guard t :verify-guards t))
  2)

(defun sqlcfg-err-replica-not-authoritative ()
  "Distinct SQL error code: `ReplicaNotAuthoritative` (`3`)."
  (declare (xargs :guard t :verify-guards t))
  3)

(defun sqlcfg-err-commit-outcome-unknown ()
  "Distinct SQL error code: `CommitOutcomeUnknown` (`4`)."
  (declare (xargs :guard t :verify-guards t))
  4)

(defun sqlcfg-err-conflict ()
  "Distinct SQL error code: `Conflict` (`5`)."
  (declare (xargs :guard t :verify-guards t))
  5)

(defun sqlcfg-err-configuration ()
  "Distinct SQL error code: `Configuration` (`6`)."
  (declare (xargs :guard t :verify-guards t))
  6)

(defun sqlcfg-err-memory ()
  "Distinct SQL error code: `Memory` (`7`)."
  (declare (xargs :guard t :verify-guards t))
  7)

(defun sqlcfg-err-protocol ()
  "Distinct SQL error code: `ProtocolError` (`8`)."
  (declare (xargs :guard t :verify-guards t))
  8)

;;; ===========================================================================
;;; 2. Guard-Verified Executable Validators & Reducers
;;; ===========================================================================

(defun sqlcfg-flag-set-p (flags bit)
  "True iff natural flag bitmask `flags` has natural bit `bit` set."
  (declare (xargs :guard t :verify-guards t))
  (and (natp flags)
       (natp bit)
       (not (eql (logand flags bit) 0))))

(defun sqlcfg-flags-valid-p (flags)
  "Valid iff `flags` is a natural number within `0..511`."
  (declare (xargs :guard t :verify-guards t))
  (and (natp flags)
       (<= flags (sqlcfg-flags-valid-mask))))

(defun sqlcfg-experimental-mask-valid-p (mask)
  "Valid iff experimental feature bitmask `mask` is a natural number within `0..511`."
  (declare (xargs :guard t :verify-guards t))
  (and (natp mask)
       (<= mask (sqlcfg-exp-feature-mask-max))))

(defun sqlcfg-sync-flags-valid-p (sync-flags)
  "Valid iff sync flag bitmask `sync-flags` is a natural number within `0..15`."
  (declare (xargs :guard t :verify-guards t))
  (and (natp sync-flags)
       (<= sync-flags (sqlcfg-sync-flags-valid-mask))))

(defun sqlcfg-pool-bounds-valid-p (min-conns max-conns idle-ms max-lifetime-ms)
  "Valid pool bounds: `0 <= min-conns <= max-conns`, `max-conns > 0`, and if both `idle-ms` and `max-lifetime-ms` are positive then `idle-ms <= max-lifetime-ms`."
  (declare (xargs :guard t :verify-guards t))
  (and (natp min-conns)
       (posp max-conns)
       (<= min-conns max-conns)
       (natp idle-ms)
       (natp max-lifetime-ms)
       (or (eql idle-ms 0)
           (eql max-lifetime-ms 0)
           (<= idle-ms max-lifetime-ms))))

(defun sqlcfg-read-only-compatible-p (read-only create-if-missing)
  "Read-only mode is incompatible with `create-if-missing`."
  (declare (xargs :guard t :verify-guards t))
  (and (booleanp read-only)
       (booleanp create-if-missing)
       (not (and read-only create-if-missing))))

(defun sqlcfg-encryption-pair-valid-p
    (cipher-present hexkey-present hexkey-valid-hex hexkey-len)
  "Encryption configuration is valid iff both cipher and hexkey are absent, OR both are present with valid hex of 32 (128-bit) or 64 (256-bit) chars."
  (declare (xargs :guard t :verify-guards t))
  (and (booleanp cipher-present)
       (booleanp hexkey-present)
       (booleanp hexkey-valid-hex)
       (or (and (not cipher-present)
                (not hexkey-present))
           (and cipher-present
                hexkey-present
                hexkey-valid-hex
                (or (eql hexkey-len 32)
                    (eql hexkey-len 64))))))

(defun sqlcfg-sync-compatible-p (sync-enabled is-memory-db read-only)
  "Embedded-replica sync is incompatible with `:memory:` databases and read-only connections."
  (declare (xargs :guard t :verify-guards t))
  (and (booleanp sync-enabled)
       (booleanp is-memory-db)
       (booleanp read-only)
       (or (not sync-enabled)
           (and (not is-memory-db)
                (not read-only)))))

(defun sqlcfg-validate-pool-config-p
    (url-nonempty is-memory-db min-conns max-conns idle-ms max-lifetime-ms
     flags exp-mask cipher-present hexkey-present hexkey-valid-hex hexkey-len
     sync-enabled)
  "Fail-closed full pool/connect/encryption/sync configuration validator."
  (declare (xargs :guard t :verify-guards t))
  (and (booleanp url-nonempty)
       url-nonempty
       (booleanp is-memory-db)
       (sqlcfg-pool-bounds-valid-p min-conns max-conns idle-ms max-lifetime-ms)
       (sqlcfg-flags-valid-p flags)
       (sqlcfg-experimental-mask-valid-p exp-mask)
       (let ((read-only (sqlcfg-flag-set-p flags (sqlcfg-flag-read-only)))
             (create-if-missing (sqlcfg-flag-set-p flags (sqlcfg-flag-create-if-missing))))
         (and (sqlcfg-read-only-compatible-p read-only create-if-missing)
              (sqlcfg-encryption-pair-valid-p
               cipher-present hexkey-present hexkey-valid-hex hexkey-len)
              (sqlcfg-sync-compatible-p sync-enabled is-memory-db read-only)))))

(defun sqlcfg-journal-name-valid-p (name-nonempty name-len all-ident-chars-p)
  "Valid migration journal table name: non-empty, `1 <= name-len <= 128`, and valid SQL identifier characters."
  (declare (xargs :guard t :verify-guards t))
  (and (booleanp name-nonempty)
       (booleanp all-ident-chars-p)
       name-nonempty
       (posp name-len)
       (<= name-len 128)
       all-ident-chars-p))

(defun sqlmig-can-execute-step-p (has-dirty no-tx has-maintenance is-replica)
  "Migration step execution gate: allowed iff not dirty, not replica, and `no-tx` implies maintenance guard capability."
  (declare (xargs :guard t :verify-guards t))
  (and (booleanp has-dirty)
       (booleanp no-tx)
       (booleanp has-maintenance)
       (booleanp is-replica)
       (not has-dirty)
       (not is-replica)
       (or (not no-tx) has-maintenance)))

(defun sqlmig-step-denial-code (has-dirty no-tx has-maintenance is-replica)
  "Fail-closed denial code for migration step execution: `0` (ok), `3` (replica), `2` (maintenance required), `5` (dirty conflict), or `8` (protocol error on non-boolean input)."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (and (booleanp has-dirty)
               (booleanp no-tx)
               (booleanp has-maintenance)
               (booleanp is-replica)))
     (sqlcfg-err-protocol))
    (is-replica
     (sqlcfg-err-replica-not-authoritative))
    ((and no-tx (not has-maintenance))
     (sqlcfg-err-maintenance-required))
    (has-dirty
     (sqlcfg-err-conflict))
    (t
     (sqlcfg-err-ok))))

(defun sqlmig-direction-valid-p (dir)
  "Valid migration direction: `0` (`Up`) or `1` (`Down`)."
  (declare (xargs :guard t :verify-guards t))
  (or (eql dir (sqlmig-dir-up))
      (eql dir (sqlmig-dir-down))))

(defun sqlmig-exit-channel-valid-p (exit-channel)
  "Valid 5-channel `Exit` tag (`0..4`)."
  (declare (xargs :guard t :verify-guards t))
  (or (eql exit-channel (sqlmig-exit-succeed))
      (eql exit-channel (sqlmig-exit-fail))
      (eql exit-channel (sqlmig-exit-die))
      (eql exit-channel (sqlmig-exit-interrupt))
      (eql exit-channel (sqlmig-exit-finalization))))

(defun sqlobs-operation-valid-p (op)
  "Valid `SqlOperation` variant tag (`0..8`)."
  (declare (xargs :guard t :verify-guards t))
  (and (natp op)
       (<= op (sqlobs-op-migration))))

(defun sqlobs-record-redacted-p (contains-sql-text contains-params contains-conn-str)
  "True iff observation record contains ZERO SQL text, ZERO bind parameters, and ZERO connection strings."
  (declare (xargs :guard t :verify-guards t))
  (and (booleanp contains-sql-text)
       (booleanp contains-params)
       (booleanp contains-conn-str)
       (not contains-sql-text)
       (not contains-params)
       (not contains-conn-str)))

(defun sqlobs-counts-conserved-p
    (completed succeeded failed defected interrupted cleanup-failed)
  "True iff telemetry outcome counters are non-negative, `completed == succeeded + failed + defected + interrupted`, and `cleanup-failed <= completed`."
  (declare (xargs :guard t :verify-guards t))
  (and (natp completed)
       (natp succeeded)
       (natp failed)
       (natp defected)
       (natp interrupted)
       (natp cleanup-failed)
       (eql completed (+ succeeded failed defected interrupted))
       (<= cleanup-failed completed)))

(defun sqlcur-row-step-allowed-p (rows-yielded max-rows)
  "True iff cursor may yield another row: `max-rows == 0` (unbounded) OR `0 <= rows-yielded < max-rows`."
  (declare (xargs :guard t :verify-guards t))
  (and (natp rows-yielded)
       (natp max-rows)
       (or (eql max-rows 0)
           (< rows-yielded max-rows))))

(defun sqlcur-can-settle-tx-p (active-cursors-for-tx)
  "Cursor linearity gate for transaction settlement: requires zero active cursors on the transaction."
  (declare (xargs :guard t :verify-guards t))
  (eql active-cursors-for-tx 0))

(defun sqlcur-can-close-pool-p (active-cursors-for-pool)
  "Cursor linearity gate for pool close: requires zero active cursors on the pool."
  (declare (xargs :guard t :verify-guards t))
  (eql active-cursors-for-pool 0))

(defun sqlcfg-error-tag-distinct-code (err-tag)
  "Map SQL error tags (`0..8` or canonical keywords) to distinct non-collapsed error codes."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((or (eql err-tag 0) (eq err-tag :ok))
     (sqlcfg-err-ok))
    ((or (eql err-tag 1) (eq err-tag :row-limit))
     (sqlcfg-err-row-limit))
    ((or (eql err-tag 2) (eq err-tag :maintenance-required))
     (sqlcfg-err-maintenance-required))
    ((or (eql err-tag 3) (eq err-tag :replica-not-authoritative))
     (sqlcfg-err-replica-not-authoritative))
    ((or (eql err-tag 4) (eq err-tag :commit-outcome-unknown))
     (sqlcfg-err-commit-outcome-unknown))
    ((or (eql err-tag 5) (eq err-tag :conflict))
     (sqlcfg-err-conflict))
    ((or (eql err-tag 6) (eq err-tag :configuration))
     (sqlcfg-err-configuration))
    ((or (eql err-tag 7) (eq err-tag :memory))
     (sqlcfg-err-memory))
    ((or (eql err-tag 8) (eq err-tag :protocol))
     (sqlcfg-err-protocol))
    (t
     (sqlcfg-err-protocol))))

(defun sqlcfg-busy-timeout-valid-p (busy-timeout-ms)
  "Valid busy timeout in milliseconds: any non-negative integer (`0` is honored explicitly as 0ms, never rewritten)."
  (declare (xargs :guard t :verify-guards t))
  (natp busy-timeout-ms))

(defun sqlcfg-nonempty-sql-strings-p (stmts)
  "True iff `stmts` is a proper list where every element is a non-empty SQL string."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((atom stmts) (null stmts))
    (t (and (stringp (car stmts))
            (> (length (car stmts)) 0)
            (sqlcfg-nonempty-sql-strings-p (cdr stmts))))))

(defun sqlcfg-batch-statements-valid-p (stmts)
  "Valid SQL batch iff `stmts` is a non-empty proper list of non-empty SQL strings."
  (declare (xargs :guard t :verify-guards t))
  (and (consp stmts)
       (sqlcfg-nonempty-sql-strings-p stmts)))
