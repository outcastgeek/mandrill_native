;;;; cl/formal/models/sql-tx-savepoint-proofs.lisp
;;;;
;;;; Domain 11 Inductive Proofs over Cross-FFI Turso SQL Transaction Actor,
;;;; Nested Savepoint Stack, Linear Rowset Slab, & Pool-Close / Shutdown Safety
;;;; (`crates/mandrill_runtime/src/sql.rs` <-> `cl/effect_sql`):
;;;; - Linear transaction termination (no op succeeds after commit / rollback / commit-unknown)
;;;; - Nested SQL savepoint stack discipline (`SAVEPOINT`, `ROLLBACK TO`, `RELEASE`, unknown name)
;;;; - Pool close drops all active tx actors belonging to that pool with implicit ROLLBACK
;;;;   (0 deadlock on `pool.close()`, NEVER implicit commit!) while isolating other pools
;;;; - `SqlState::shutdown` rolls back ALL active transactions and reclaims all rowsets (0 leaks)
;;;; - Linear rowset slab (no use-after-release, sibling isolation)
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

;;; 1. Nested Savepoint Stack Model -------------------------------------------

(defun sp-entry-p (e)
  "Savepoint frame `(name . saved-write-count)`."
  (declare (xargs :guard t))
  (and (consp e) (stringp (car e)) (natp (cdr e))))

(defun sp-stack-p (st)
  (declare (xargs :guard t))
  (if (atom st)
      (null st)
    (and (sp-entry-p (car st))
         (sp-stack-p (cdr st)))))

(defun sp-member-p (name stack)
  (declare (xargs :guard (and (stringp name) (sp-stack-p stack))))
  (cond
    ((atom stack) nil)
    ((equal (caar stack) name) t)
    (t (sp-member-p name (cdr stack)))))

(defun sp-rollback-to-stack (name stack)
  "SQL `ROLLBACK TO SAVEPOINT name`: unwinds inner savepoints down to `name`,
KEEPING `name` active on top of the stack and returning `(cons restored-writes new-stack)`."
  (declare (xargs :guard (and (stringp name) (sp-stack-p stack))))
  (cond
    ((atom stack) nil)
    ((equal (caar stack) name) (cons (cdar stack) stack))
    (t (sp-rollback-to-stack name (cdr stack)))))

(defun sp-release-stack (name stack)
  "SQL `RELEASE SAVEPOINT name`: pops `name` and all inner savepoints above it."
  (declare (xargs :guard (and (stringp name) (sp-stack-p stack))))
  (cond
    ((atom stack) nil)
    ((equal (caar stack) name) (cdr stack))
    (t (sp-release-stack name (cdr stack)))))

(local
 (defthm sp-stack-p-of-release
   (implies (and (stringp name) (sp-stack-p stack))
            (sp-stack-p (sp-release-stack name stack)))))

(local
 (defthm sp-rollback-to-non-nil-iff-member
   (implies (and (stringp name) (sp-stack-p stack))
            (iff (sp-rollback-to-stack name stack)
                 (sp-member-p name stack)))))

(local
 (defthm sp-stack-p-and-natp-of-rollback-to
   (implies (and (stringp name)
                 (sp-stack-p stack)
                 (sp-member-p name stack))
            (and (integerp (car (sp-rollback-to-stack name stack)))
                 (<= 0 (car (sp-rollback-to-stack name stack)))
                 (sp-stack-p (cdr (sp-rollback-to-stack name stack)))
                 (equal (caar (cdr (sp-rollback-to-stack name stack))) name)))))

;;; 2. Cross-FFI Turso Transaction Actor + Pool + Rowset Model ----------------

(defun sql-tx-rec-p (r)
  "3-tuple `(pool-id write-count savepoint-stack)` for an active Rust tx actor."
  (declare (xargs :guard t))
  (and (true-listp r)
       (equal (len r) 3)
       (posp (nth 0 r))
       (natp (nth 1 r))
       (sp-stack-p (nth 2 r))))

(defun make-sql-tx-rec (pool-id writes sp-stack)
  (declare (xargs :guard (and (posp pool-id) (natp writes) (sp-stack-p sp-stack))))
  (list pool-id writes sp-stack))

(defun tx-rec-pool   (r) (declare (xargs :guard (sql-tx-rec-p r))) (nth 0 r))
(defun tx-rec-writes (r) (declare (xargs :guard (sql-tx-rec-p r))) (nth 1 r))
(defun tx-rec-stack  (r) (declare (xargs :guard (sql-tx-rec-p r))) (nth 2 r))

(defun tx-table-p (tbl)
  (declare (xargs :guard t))
  (if (atom tbl)
      (null tbl)
    (and (consp (car tbl))
         (posp (caar tbl))
         (sql-tx-rec-p (cdar tbl))
         (tx-table-p (cdr tbl)))))

(defun pos-list-p (xs)
  (declare (xargs :guard t))
  (if (atom xs)
      (null xs)
    (and (posp (car xs))
         (pos-list-p (cdr xs)))))

(defun tx-lookup (tx-id tbl)
  (declare (xargs :guard (and (posp tx-id) (tx-table-p tbl))))
  (cond
    ((atom tbl) nil)
    ((equal (caar tbl) tx-id) (cdar tbl))
    (t (tx-lookup tx-id (cdr tbl)))))

(defun tx-put (tx-id rec tbl)
  (declare (xargs :guard (and (posp tx-id) (sql-tx-rec-p rec) (tx-table-p tbl))))
  (cond
    ((atom tbl) (list (cons tx-id rec)))
    ((equal (caar tbl) tx-id) (cons (cons tx-id rec) (cdr tbl)))
    (t (cons (car tbl) (tx-put tx-id rec (cdr tbl))))))

(defun tx-remove (tx-id tbl)
  (declare (xargs :guard (and (posp tx-id) (tx-table-p tbl))))
  (cond
    ((atom tbl) nil)
    ((equal (caar tbl) tx-id) (tx-remove tx-id (cdr tbl)))
    (t (cons (car tbl) (tx-remove tx-id (cdr tbl))))))

(defun tx-drop-for-pool (pool-id tbl)
  "Model of `self.txs.retain(|_, (pid, _)| *pid != pool_id)` inside `SqlState::pool_close`.
Returns `(cons remaining-txs rolled-back-outcomes)` where every dropped tx rolls back!"
  (declare (xargs :guard (and (posp pool-id) (tx-table-p tbl))))
  (if (atom tbl)
      (cons nil nil)
    (let* ((rest (tx-drop-for-pool pool-id (cdr tbl)))
           (rem  (car rest))
           (rbs  (cdr rest)))
      (if (equal (tx-rec-pool (cdar tbl)) pool-id)
          (cons rem (cons (cons (caar tbl) :rolled-back) rbs))
        (cons (cons (car tbl) rem) rbs)))))

(defun all-outcomes-rolled-back-p (outcomes)
  (declare (xargs :guard t))
  (if (atom outcomes)
      (null outcomes)
    (and (consp (car outcomes))
         (eq (cdar outcomes) :rolled-back)
         (all-outcomes-rolled-back-p (cdr outcomes)))))

(defun count-txs-for-pool (pool-id tbl)
  (declare (xargs :guard (and (posp pool-id) (tx-table-p tbl))))
  (if (atom tbl)
      0
    (+ (if (equal (tx-rec-pool (cdar tbl)) pool-id) 1 0)
       (count-txs-for-pool pool-id (cdr tbl)))))

(defun remove-pos-all (id xs)
  (declare (xargs :guard (and (posp id) (pos-list-p xs))))
  (cond
    ((atom xs) nil)
    ((equal (car xs) id) (remove-pos-all id (cdr xs)))
    (t (cons (car xs) (remove-pos-all id (cdr xs))))))

(defun sql-state-p (s)
  "3-tuple `(pools active-txs active-rowsets)`."
  (declare (xargs :guard t))
  (and (true-listp s)
       (equal (len s) 3)
       (pos-list-p (nth 0 s))
       (tx-table-p (nth 1 s))
       (pos-list-p (nth 2 s))))

(defun make-sql-state (pools txs rowsets)
  (declare (xargs :guard (and (pos-list-p pools) (tx-table-p txs) (pos-list-p rowsets))))
  (list pools txs rowsets))

(defun sql-pools   (s) (declare (xargs :guard (sql-state-p s))) (nth 0 s))
(defun sql-txs     (s) (declare (xargs :guard (sql-state-p s))) (nth 1 s))
(defun sql-rowsets (s) (declare (xargs :guard (sql-state-p s))) (nth 2 s))

(local
 (defthm sql-tx-rec-p-of-tx-lookup
   (implies (and (posp tx-id) (tx-table-p tbl) (tx-lookup tx-id tbl))
            (sql-tx-rec-p (tx-lookup tx-id tbl)))
   :rule-classes (:rewrite :forward-chaining)))

(local
 (defthm tx-lookup-field-types
   (implies (and (posp tx-id) (tx-table-p tbl) (tx-lookup tx-id tbl))
            (and (consp (tx-lookup tx-id tbl))
                 (true-listp (tx-lookup tx-id tbl))
                 (equal (len (tx-lookup tx-id tbl)) 3)
                 (integerp (car (tx-lookup tx-id tbl)))
                 (< 0 (car (tx-lookup tx-id tbl)))
                 (integerp (nth 1 (tx-lookup tx-id tbl)))
                 (<= 0 (nth 1 (tx-lookup tx-id tbl)))
                 (sp-stack-p (nth 2 (tx-lookup tx-id tbl)))))))

(local
 (defthm tx-lookup-writes-type
   (implies (and (posp tx-id) (tx-table-p tbl) (tx-lookup tx-id tbl))
            (natp (nth 1 (tx-lookup tx-id tbl))))
   :rule-classes :type-prescription))

(local
 (defthm tx-table-p-of-put
   (implies (and (posp tx-id) (sql-tx-rec-p rec) (tx-table-p tbl))
            (tx-table-p (tx-put tx-id rec tbl)))))

(local
 (defthm tx-table-p-of-remove
   (implies (and (posp tx-id) (tx-table-p tbl))
            (tx-table-p (tx-remove tx-id tbl)))))

(local
 (defthm tx-drop-for-pool-properties
   (implies (and (posp pool-id) (tx-table-p tbl))
            (and (tx-table-p (car (tx-drop-for-pool pool-id tbl)))
                 (equal (count-txs-for-pool pool-id (car (tx-drop-for-pool pool-id tbl))) 0)
                 (all-outcomes-rolled-back-p (cdr (tx-drop-for-pool pool-id tbl)))))))

(local
 (defthm pos-list-p-of-remove-pos-all
   (implies (and (posp id) (pos-list-p xs))
            (pos-list-p (remove-pos-all id xs)))))

(defun sql-tx-exec-step (s tx-id)
  (declare (xargs :guard (and (sql-state-p s) (posp tx-id))))
  (let ((rec (tx-lookup tx-id (sql-txs s))))
    (if (null rec)
        (list :not-found s)
      (list :ok
            (make-sql-state
             (sql-pools s)
             (tx-put tx-id
                     (make-sql-tx-rec (tx-rec-pool rec)
                                      (+ 1 (tx-rec-writes rec))
                                      (tx-rec-stack rec))
                     (sql-txs s))
             (sql-rowsets s))))))

(defun sql-tx-savepoint-step (s tx-id op name)
  "Model of `SavepointOp::Create | Release | RollbackTo`."
  (declare (xargs :guard (and (sql-state-p s) (posp tx-id) (stringp name))))
  (let ((rec (tx-lookup tx-id (sql-txs s))))
    (if (null rec)
        (list :not-found s)
      (cond
        ((eq op :create)
         (list :ok
               (make-sql-state
                (sql-pools s)
                (tx-put tx-id
                        (make-sql-tx-rec (tx-rec-pool rec)
                                         (tx-rec-writes rec)
                                         (cons (cons name (tx-rec-writes rec))
                                               (tx-rec-stack rec)))
                        (sql-txs s))
                (sql-rowsets s))))
        ((eq op :rollback-to)
         (let ((res (sp-rollback-to-stack name (tx-rec-stack rec))))
           (if (null res)
               (list :protocol-error s)
             (list :ok
                   (make-sql-state
                    (sql-pools s)
                    (tx-put tx-id
                            (make-sql-tx-rec (tx-rec-pool rec)
                                             (car res)
                                             (cdr res))
                            (sql-txs s))
                    (sql-rowsets s))))))
        ((eq op :release)
         (if (not (sp-member-p name (tx-rec-stack rec)))
             (list :protocol-error s)
           (list :ok
                 (make-sql-state
                  (sql-pools s)
                  (tx-put tx-id
                          (make-sql-tx-rec (tx-rec-pool rec)
                                           (tx-rec-writes rec)
                                           (sp-release-stack name (tx-rec-stack rec)))
                          (sql-txs s))
                  (sql-rowsets s)))))
        (t (list :invalid-arg s))))))

(defun sql-tx-settle-step (s tx-id commit-p outcome)
  "Model of `make_tx_settle_effect`: atomically removes `tx-id` from `self.txs`."
  (declare (xargs :guard (and (sql-state-p s) (posp tx-id) (booleanp commit-p))))
  (if (null (tx-lookup tx-id (sql-txs s)))
      (list :not-found :none s)
    (let ((term (cond
                  ((not commit-p) :rolled-back)
                  ((eq outcome :commit-outcome-unknown) :commit-unknown)
                  ((eq outcome :ok) :committed)
                  (t :rolled-back))))
      (list :ok term (make-sql-state (sql-pools s)
                                     (tx-remove tx-id (sql-txs s))
                                     (sql-rowsets s))))))

(defun sql-pool-close-step (s pool-id)
  "Model of `SqlState::pool_close`: drops all open tx actors on `pool-id` (implicit ROLLBACK)
BEFORE closing the pool so `pool.close()` NEVER deadlocks."
  (declare (xargs :guard (and (sql-state-p s) (posp pool-id))))
  (if (not (member-equal pool-id (sql-pools s)))
      (list :not-found nil s)
    (let* ((dropped (tx-drop-for-pool pool-id (sql-txs s)))
           (rem-txs (car dropped))
           (rbs     (cdr dropped)))
      (list :ok rbs
            (make-sql-state (remove-pos-all pool-id (sql-pools s))
                            rem-txs
                            (sql-rowsets s))))))

(defun roll-back-all-txs (tbl)
  (declare (xargs :guard (tx-table-p tbl)))
  (if (atom tbl)
      nil
    (cons (cons (caar tbl) :rolled-back)
          (roll-back-all-txs (cdr tbl)))))

(defun sql-shutdown-step (s)
  "Model of `SqlState::shutdown`: implicitly rolls back ALL active txs and clears pools/rowsets."
  (declare (xargs :guard (sql-state-p s)))
  (cons (make-sql-state nil nil nil)
        (roll-back-all-txs (sql-txs s))))

(defun sql-rowset-read-step (s rowset-id)
  (declare (xargs :guard (and (sql-state-p s) (posp rowset-id))))
  (if (member-equal rowset-id (sql-rowsets s)) :ok :not-found))

(defun sql-rowset-release-step (s rowset-id)
  (declare (xargs :guard (and (sql-state-p s) (posp rowset-id))))
  (if (member-equal rowset-id (sql-rowsets s))
      (list :ok (make-sql-state (sql-pools s) (sql-txs s)
                                (remove-pos-all rowset-id (sql-rowsets s))))
    (list :not-found s)))

;;; Local inductive lemmas ----------------------------------------------------

(local
 (defthm tx-lookup-of-remove-same
   (equal (tx-lookup tx-id (tx-remove tx-id tbl)) nil)))

(local
 (defthm tx-lookup-of-put-same
   (implies (and (posp tx-id) (sql-tx-rec-p rec) (tx-table-p tbl))
            (equal (tx-lookup tx-id (tx-put tx-id rec tbl)) rec))))

(local
 (defthm tx-lookup-other-pool-preserved-by-drop
   (implies (and (posp pool-id)
                 (posp tx-id)
                 (tx-table-p tbl)
                 (tx-lookup tx-id tbl)
                 (not (equal (tx-rec-pool (tx-lookup tx-id tbl)) pool-id)))
            (equal (tx-lookup tx-id (car (tx-drop-for-pool pool-id tbl)))
                   (tx-lookup tx-id tbl)))))

(local
 (defthm all-outcomes-rolled-back-of-roll-back-all-txs
   (implies (tx-table-p tbl)
            (all-outcomes-rolled-back-p (roll-back-all-txs tbl)))))

(local
 (defthm member-of-remove-pos-all
   (iff (member-equal x (remove-pos-all id xs))
        (and (not (equal x id)) (member-equal x xs)))))

;;; ===========================================================================
;;; Mandatory Domain 11 Theorems 1–6
;;; ===========================================================================

;; Theorem 1: Linear transaction termination — once settled (commit / rollback /
;; commit-unknown), EVERY subsequent exec, savepoint, commit, or rollback returns `:not-found`.
(defthm sql-tx-linear-termination
  (implies (and (sql-state-p s)
                (posp tx-id)
                (booleanp commit-p)
                (booleanp commit-2)
                (stringp sp-name))
           (let* ((settled (sql-tx-settle-step s tx-id commit-p outcome))
                  (s1      (nth 2 settled)))
             (and (equal (nth 0 (sql-tx-exec-step s1 tx-id)) :not-found)
                  (equal (nth 0 (sql-tx-savepoint-step s1 tx-id sp-op sp-name)) :not-found)
                  (equal (nth 0 (sql-tx-settle-step s1 tx-id commit-2 outcome2)) :not-found)))))

;; Theorem 2: Nested `SAVEPOINT s` -> write -> `ROLLBACK TO s` restores exact pre-savepoint
;; write count AND keeps `s` active on top of the stack; then `RELEASE s` pops `s` cleanly!
(defthm sql-savepoint-rollback-to-and-release-soundness
  (implies (and (sql-state-p s)
                (posp tx-id)
                (stringp name)
                (tx-lookup tx-id (sql-txs s)))
           (let* ((w0     (tx-rec-writes (tx-lookup tx-id (sql-txs s))))
                  (stk0   (tx-rec-stack  (tx-lookup tx-id (sql-txs s))))
                  (r-sp   (sql-tx-savepoint-step s tx-id :create name))
                  (s1     (nth 1 r-sp))
                  (r-ex   (sql-tx-exec-step s1 tx-id))
                  (s2     (nth 1 r-ex))
                  (r-rb   (sql-tx-savepoint-step s2 tx-id :rollback-to name))
                  (s3     (nth 1 r-rb))
                  (rec3   (tx-lookup tx-id (sql-txs s3)))
                  (r-rel  (sql-tx-savepoint-step s3 tx-id :release name))
                  (s4     (nth 1 r-rel))
                  (rec4   (tx-lookup tx-id (sql-txs s4))))
             (and (equal (nth 0 r-sp) :ok)
                  (equal (nth 0 r-ex) :ok)
                  (equal (nth 0 r-rb) :ok)
                  (equal (tx-rec-writes rec3) w0)
                  (equal (caar (tx-rec-stack rec3)) name)
                  (equal (nth 0 r-rel) :ok)
                  (equal (tx-rec-writes rec4) w0)
                  (equal (tx-rec-stack rec4) stk0)))))

;; Theorem 3: Unknown savepoint fails `:protocol-error` without corrupting tx state.
(defthm sql-unknown-savepoint-fails-without-corruption
  (implies (and (sql-state-p s)
                (posp tx-id)
                (stringp name)
                (tx-lookup tx-id (sql-txs s))
                (not (sp-member-p name (tx-rec-stack (tx-lookup tx-id (sql-txs s))))))
           (and (equal (sql-tx-savepoint-step s tx-id :rollback-to name)
                       (list :protocol-error s))
                (equal (sql-tx-savepoint-step s tx-id :release name)
                       (list :protocol-error s)))))

;; Theorem 4: `pool_close(pool-id)` drops ALL open tx actors on `pool-id` with implicit
;; ROLLBACK (0 connections held -> deadlock-free, NEVER implicit commit!) while leaving
;; every active tx on any other pool completely untouched.
(defthm sql-pool-close-implicit-rollback-deadlock-free-and-isolated
  (implies (and (sql-state-p s)
                (posp pool-id)
                (posp other-tx-id)
                (member-equal pool-id (sql-pools s)))
           (let* ((res (sql-pool-close-step s pool-id))
                  (rbs (nth 1 res))
                  (s1  (nth 2 res)))
             (and (equal (nth 0 res) :ok)
                  (equal (count-txs-for-pool pool-id (sql-txs s1)) 0)
                  (all-outcomes-rolled-back-p rbs)
                  (not (member-equal pool-id (sql-pools s1)))
                  (implies (and (tx-lookup other-tx-id (sql-txs s))
                                (not (equal (tx-rec-pool (tx-lookup other-tx-id (sql-txs s)))
                                            pool-id)))
                           (equal (tx-lookup other-tx-id (sql-txs s1))
                                  (tx-lookup other-tx-id (sql-txs s))))))))

;; Theorem 5: `SqlState::shutdown` implicitly rolls back EVERY active tx and leaves 0 leaks.
(defthm sql-shutdown-rolls-back-all-and-zero-leaks
  (implies (sql-state-p s)
           (let* ((res (sql-shutdown-step s))
                  (s1  (car res))
                  (rbs (cdr res)))
             (and (equal (sql-pools s1) nil)
                  (equal (sql-txs s1) nil)
                  (equal (sql-rowsets s1) nil)
                  (all-outcomes-rolled-back-p rbs)))))

;; Theorem 6: Linear rowset slab — no read/release after release, sibling rowsets preserved.
(defthm sql-rowset-linear-release-and-isolation
  (implies (and (sql-state-p s)
                (posp rs-id)
                (posp other-rs)
                (not (equal rs-id other-rs)))
           (let* ((r1 (sql-rowset-release-step s rs-id))
                  (s1 (nth 1 r1)))
             (and (equal (sql-rowset-read-step s1 rs-id) :not-found)
                  (equal (nth 0 (sql-rowset-release-step s1 rs-id)) :not-found)
                  (equal (sql-rowset-read-step s1 other-rs)
                         (sql-rowset-read-step s other-rs))))))
