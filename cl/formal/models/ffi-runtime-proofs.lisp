;;;; cl/formal/models/ffi-runtime-proofs.lisp
;;;;
;;;; Domain 7 Inductive Proofs over `cl/formal/kernels/ffi-runtime-kernel.lisp`:
;;;; - Signaling `done_tx` without awaiting `JoinHandle` violates `PreparedMemory::seal()`
;;;; - Deterministic `drain-join-all` guarantees 0 unjoined tasks, 0 leaked resources, and `:sealed-ok`
;;;; - Post-shutdown monotonic rejection (no task/op resurrection after shutdown requested)
;;;; - Pre-cancelled CL fiber NEVER submits an FFI op to Rust
;;;; - Every resource-bearing async completion (`Blocking`, `Rayon`, `CmsReply`, `HttpClient`,
;;;;   `IdentityOutcome`, `SqlRowset`, `SqlTx`, `SqlExecSummary`, `SqlMigrationPlan`) is
;;;;   exact-matched by `orphan-event-cleanup-action` and NEVER leaks on cancelled fiber
;;;; - Double-release of any handle is idempotent (`:not-found`) and preserves all other live handles
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/ffi-runtime-kernel")

;;; Local inductive lemmas ----------------------------------------------------

(local
 (defthm count-unjoined-tasks-of-join-all-tasks
   (equal (mandrill-formal-kernels::count-unjoined-tasks
           (mandrill-formal-kernels::join-all-tasks tasks))
          0)))

(local
 (defthm count-unjoined-tasks-pos-when-signaled-not-joined
   (implies (and (natp tid)
                 (mandrill-formal-kernels::task-alist-p tasks))
            (> (mandrill-formal-kernels::count-unjoined-tasks
                (mandrill-formal-kernels::set-task-phase tid :signaled-not-joined tasks))
               0))
   :rule-classes (:rewrite :linear)))

(local
 (defthm member-remove-resource-all
   (iff (member-equal x (mandrill-formal-kernels::remove-resource-all k xs))
        (and (not (equal x k))
             (member-equal x xs)))))

(local
 (defthm remove-resource-all-of-add-resource-unique-when-absent
   (implies (not (member-equal key xs))
            (equal (mandrill-formal-kernels::remove-resource-all
                    key
                    (mandrill-formal-kernels::add-resource-unique key xs))
                   (mandrill-formal-kernels::remove-resource-all key xs)))))

(local
 (defthm remove-resource-all-noop-when-absent
   (implies (and (true-listp xs)
                 (not (member-equal key xs)))
            (equal (mandrill-formal-kernels::remove-resource-all key xs)
                   xs))))

(local
 (defthm true-listp-of-resource-key-list-p
   (implies (mandrill-formal-kernels::resource-key-list-p xs)
            (true-listp xs))))

;;; ===========================================================================
;;; Mandatory Domain 7 Theorems 1–7
;;; ===========================================================================

;; Theorem 1: Signaling `done_tx` without awaiting `JoinHandle` leaves unjoined tasks
;; and causes `PreparedMemory::seal()` to fail with `:sealed-defect` (`InternalDefect`)!
(defthm signaled-without-join-violates-seal-safety
  (implies (and (mandrill-formal-kernels::ffi-rt-state-p s)
                (natp tid))
           (let* ((s1 (mandrill-formal-kernels::ffi-rt-signal-task-only s tid))
                  (s2 (mandrill-formal-kernels::ffi-rt-seal-memory s1)))
             (and (> (mandrill-formal-kernels::count-unjoined-tasks
                      (mandrill-formal-kernels::ffi-rt-tasks s1))
                     0)
                  (equal (mandrill-formal-kernels::ffi-rt-phase s2)
                         :sealed-defect)))))

;; Theorem 2: Deterministic `drain-join-all` (awaiting every `JoinHandle` and clearing
;; subsystem handles) guarantees 0 unjoined tasks, 0 leaked resources, and `:sealed-ok`.
(defthm joined-drain-guarantees-zero-leak-seal
  (implies (mandrill-formal-kernels::ffi-rt-state-p s)
           (let* ((s1 (mandrill-formal-kernels::ffi-rt-drain-join-all s))
                  (s2 (mandrill-formal-kernels::ffi-rt-seal-memory s1)))
             (and (equal (mandrill-formal-kernels::count-unjoined-tasks
                          (mandrill-formal-kernels::ffi-rt-tasks s1))
                         0)
                  (equal (mandrill-formal-kernels::ffi-rt-resources s1) nil)
                  (equal (mandrill-formal-kernels::ffi-rt-phase s2) :sealed-ok)))))

;; Theorem 3: Post-shutdown monotonic rejection — once `request-shutdown` runs (or
;; runtime is not `:open`), NO new task or FFI op can be admitted.
(defthm post-shutdown-monotonic-rejection
  (implies (and (mandrill-formal-kernels::ffi-rt-state-p s)
                (posp op-id)
                (natp tid)
                (booleanp pre-cancelled-p))
           (let* ((sd  (mandrill-formal-kernels::ffi-rt-request-shutdown s))
                  (res (mandrill-formal-kernels::ffi-rt-submit-op sd op-id tid pre-cancelled-p)))
             (and (not (equal (mandrill-formal-kernels::ffi-rt-phase sd) :open))
                  (equal (cdr res) nil)
                  (equal (car res) sd)))))

;; Theorem 4: Pre-cancelled CL fiber NEVER submits an FFI op to Rust (zero side effects).
(defthm pre-cancelled-fiber-never-submits-ffi-op
  (implies (and (mandrill-formal-kernels::ffi-rt-state-p s)
                (posp op-id)
                (natp tid))
           (let ((res (mandrill-formal-kernels::ffi-rt-submit-op s op-id tid t)))
             (and (equal (cdr res) nil)
                  (equal (car res) s)))))

;; Theorem 5: Exact orphan-event cleanup dispatcher covers ALL 7 Rust resource kinds.
(defthm orphan-cleanup-action-exact-for-every-resource-kind
  (implies (and (posp op-id)
                (posp res-id)
                (natp payload-len))
           (and (equal (mandrill-formal-kernels::orphan-event-cleanup-action
                        (mandrill-formal-kernels::ev-kind-blocking-complete) 0 op-id res-id payload-len)
                       :release-payload)
                (equal (mandrill-formal-kernels::orphan-event-cleanup-action
                        (mandrill-formal-kernels::ev-kind-rayon-complete) 0 op-id res-id payload-len)
                       :release-payload)
                (equal (mandrill-formal-kernels::orphan-event-cleanup-action
                        (mandrill-formal-kernels::ev-kind-cms-reply-complete) 0 op-id res-id payload-len)
                       :release-payload)
                (equal (mandrill-formal-kernels::orphan-event-cleanup-action
                        (mandrill-formal-kernels::ev-kind-http-client-complete) 0 op-id res-id payload-len)
                       :release-http-client)
                (equal (mandrill-formal-kernels::orphan-event-cleanup-action
                        (mandrill-formal-kernels::ev-kind-identity-complete) 0 op-id res-id payload-len)
                       :release-identity-outcome)
                (equal (mandrill-formal-kernels::orphan-event-cleanup-action
                        (mandrill-formal-kernels::ev-kind-sql-complete)
                        (mandrill-formal-kernels::ev-flag-sql-rowset) op-id res-id payload-len)
                       :release-sql-rowset)
                (equal (mandrill-formal-kernels::orphan-event-cleanup-action
                        (mandrill-formal-kernels::ev-kind-sql-complete)
                        (mandrill-formal-kernels::ev-flag-sql-tx) op-id res-id payload-len)
                       :rollback-sql-tx)
                (equal (mandrill-formal-kernels::orphan-event-cleanup-action
                        (mandrill-formal-kernels::ev-kind-sql-complete)
                        (mandrill-formal-kernels::ev-flag-sql-exec-summary) op-id 0 payload-len)
                       :take-sql-exec-summary)
                (equal (mandrill-formal-kernels::orphan-event-cleanup-action
                        (mandrill-formal-kernels::ev-kind-sql-complete)
                        (mandrill-formal-kernels::ev-flag-sql-migration-plan) op-id res-id payload-len)
                       :take-sql-migration-plan))))

;; Theorem 6: Cancelled in-flight op whose late completion arrives on `EventRing`
;; immediately releases its Rust resource and restores exact pre-op resource set (0 leaks!).
(defun valid-event-for-rkind-p (kind flags op-id res-id rkind)
  (declare (xargs :guard (and (natp kind) (natp flags) (posp op-id) (natp res-id)
                              (mandrill-formal-kernels::resource-kind-p rkind))))
  (cond
    ((eq rkind :payload)
     (and (or (equal kind (mandrill-formal-kernels::ev-kind-blocking-complete))
              (equal kind (mandrill-formal-kernels::ev-kind-rayon-complete))
              (equal kind (mandrill-formal-kernels::ev-kind-cms-reply-complete)))
          (posp res-id)))
    ((eq rkind :http-client)
     (and (equal kind (mandrill-formal-kernels::ev-kind-http-client-complete))
          (posp res-id)))
    ((eq rkind :identity-outcome)
     (and (equal kind (mandrill-formal-kernels::ev-kind-identity-complete))
          (posp res-id)))
    ((eq rkind :sql-rowset)
     (and (equal kind (mandrill-formal-kernels::ev-kind-sql-complete))
          (equal flags (mandrill-formal-kernels::ev-flag-sql-rowset))
          (posp res-id)))
    ((eq rkind :sql-tx)
     (and (equal kind (mandrill-formal-kernels::ev-kind-sql-complete))
          (equal flags (mandrill-formal-kernels::ev-flag-sql-tx))
          (posp res-id)))
    ((eq rkind :sql-exec-summary)
     (and (equal kind (mandrill-formal-kernels::ev-kind-sql-complete))
          (equal flags (mandrill-formal-kernels::ev-flag-sql-exec-summary))
          (posp op-id)))
    ((eq rkind :sql-migration-plan)
     (and (equal kind (mandrill-formal-kernels::ev-kind-sql-complete))
          (equal flags (mandrill-formal-kernels::ev-flag-sql-migration-plan))
          (posp res-id)))
    (t nil)))

(local
 (defthm op-status-in-of-remove-op-entry-same
   (equal (mandrill-formal-kernels::op-status-in
           op-id
           (mandrill-formal-kernels::remove-op-entry op-id ops))
          :absent)))

(defthm cancelled-op-late-completion-never-leaks-resource
  (implies (and (mandrill-formal-kernels::ffi-rt-state-p s)
                (posp op-id)
                (natp kind)
                (natp flags)
                (natp res-id)
                (natp payload-len)
                (mandrill-formal-kernels::resource-kind-p rkind)
                (valid-event-for-rkind-p kind flags op-id res-id rkind)
                (let ((hid (if (eq rkind :sql-exec-summary) op-id res-id)))
                  (not (member-equal (cons rkind hid)
                                     (mandrill-formal-kernels::ffi-rt-resources s)))))
           (let* ((s-cancelled (mandrill-formal-kernels::ffi-rt-cancel-op s op-id))
                  (delivered   (mandrill-formal-kernels::ffi-rt-deliver-completion
                                s-cancelled op-id kind flags res-id payload-len rkind)))
             (and (equal (cdr delivered)
                         (mandrill-formal-kernels::resource-kind->release-action rkind))
                  (equal (mandrill-formal-kernels::ffi-rt-resources (car delivered))
                         (mandrill-formal-kernels::ffi-rt-resources s))))))

;; Theorem 7: Double-release is idempotent (`:not-found`) and leaves all other live handles intact.
(defthm double-release-idempotent-and-non-corrupting
  (implies (and (mandrill-formal-kernels::ffi-rt-state-p s)
                (mandrill-formal-kernels::resource-kind-p rkind)
                (posp handle-id)
                (mandrill-formal-kernels::resource-key-p other-key)
                (not (equal other-key (cons rkind handle-id))))
           (let* ((r1 (mandrill-formal-kernels::ffi-rt-release-resource s rkind handle-id))
                  (s1 (car r1))
                  (r2 (mandrill-formal-kernels::ffi-rt-release-resource s1 rkind handle-id)))
             (and (equal (cdr r2) :not-found)
                  (equal (car r2) s1)
                  (iff (member-equal other-key (mandrill-formal-kernels::ffi-rt-resources s1))
                       (member-equal other-key (mandrill-formal-kernels::ffi-rt-resources s)))))))
