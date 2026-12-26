;;;; cl/formal/kernels/ffi-runtime-kernel.lisp
;;;;
;;;; Domain 7: Guard-verified pure ANSI-CL cross-FFI runtime lifecycle,
;;;; async task join, EventRing cancellation/orphan-resource cleanup, and
;;;; PreparedMemory::seal() zero-leak kernel.
;;;;
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; executed natively in SBCL by `cl/effect/trampoline.lisp`.

(in-package "MANDRILL-FORMAL-KERNELS")

;;; Wire constants matching `crates/mandrill_runtime/src/abi.rs`
;;; and `cl/mandrill_ffi/structs.lisp`.

(defun ev-kind-blocking-complete ()  (declare (xargs :guard t :verify-guards t)) 11)
(defun ev-kind-rayon-complete ()     (declare (xargs :guard t :verify-guards t)) 12)
(defun ev-kind-http-client-complete () (declare (xargs :guard t :verify-guards t)) 13)
(defun ev-kind-sql-complete ()       (declare (xargs :guard t :verify-guards t)) 16)
(defun ev-kind-identity-complete ()  (declare (xargs :guard t :verify-guards t)) 17)
(defun ev-kind-cms-reply-complete () (declare (xargs :guard t :verify-guards t)) 19)

(defun ev-flag-sql-rowset ()         (declare (xargs :guard t :verify-guards t)) 1)
(defun ev-flag-sql-tx ()             (declare (xargs :guard t :verify-guards t)) 2)
(defun ev-flag-sql-exec-summary ()   (declare (xargs :guard t :verify-guards t)) 3)
(defun ev-flag-sql-migration-plan () (declare (xargs :guard t :verify-guards t)) 4)

;;; 1. Exact Guard-Verified Orphan-Event Cleanup Dispatcher -------------------

(defun orphan-event-cleanup-action (kind flags op-id resource-id payload-len)
  "Determine the exact Rust FFI release action when an async `EventRing` completion
arrives after its waiting CL fiber has already been cancelled or interrupted.
Executed directly by `cl/effect/trampoline.lisp`."
  (declare (xargs :guard (and (natp kind)
                              (natp flags)
                              (natp op-id)
                              (natp resource-id)
                              (natp payload-len))
                  :verify-guards t))
  (cond
    ((or (equal kind (ev-kind-blocking-complete))
         (equal kind (ev-kind-rayon-complete))
         (equal kind (ev-kind-cms-reply-complete)))
     (if (> resource-id 0) :release-payload :none))
    ((equal kind (ev-kind-http-client-complete))
     (if (> resource-id 0) :release-http-client :none))
    ((equal kind (ev-kind-identity-complete))
     (if (> resource-id 0) :release-identity-outcome :none))
    ((equal kind (ev-kind-sql-complete))
     (cond
       ((and (equal flags (ev-flag-sql-rowset)) (> resource-id 0))
        :release-sql-rowset)
       ((and (equal flags (ev-flag-sql-tx)) (> resource-id 0))
        :rollback-sql-tx)
       ((and (equal flags (ev-flag-sql-exec-summary)) (> op-id 0))
        :take-sql-exec-summary)
       ((and (equal flags (ev-flag-sql-migration-plan)) (> resource-id 0))
        :take-sql-migration-plan)
       (t :none)))
    ((and (> resource-id 0) (> payload-len 0))
     :release-payload)
    (t :none)))

(defun resource-kind->release-action (rkind)
  "Map a Rust async resource-handle kind to its authoritative FFI release action."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((eq rkind :payload)            :release-payload)
    ((eq rkind :http-client)        :release-http-client)
    ((eq rkind :identity-outcome)   :release-identity-outcome)
    ((eq rkind :sql-rowset)         :release-sql-rowset)
    ((eq rkind :sql-tx)             :rollback-sql-tx)
    ((eq rkind :sql-exec-summary)   :take-sql-exec-summary)
    ((eq rkind :sql-migration-plan) :take-sql-migration-plan)
    (t                              :none)))

;;; 2. Cross-FFI Runtime, Task-Join, Resource-Slab & Seal State Machine -------

(defun task-phase-p (p)
  (declare (xargs :guard t :verify-guards t))
  (if (or (eq p :running)
          (eq p :signaled-not-joined)
          (eq p :joined))
      t
    nil))

(defun task-entry-p (e)
  (declare (xargs :guard t :verify-guards t))
  (and (consp e)
       (natp (car e))
       (task-phase-p (cdr e))))

(defun task-alist-p (xs)
  (declare (xargs :guard t :verify-guards t))
  (if (atom xs)
      (null xs)
    (and (task-entry-p (car xs))
         (task-alist-p (cdr xs)))))

(defun resource-kind-p (k)
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal k '(:payload
                        :http-client
                        :identity-outcome
                        :sql-rowset
                        :sql-tx
                        :sql-exec-summary
                        :sql-migration-plan))
      t
    nil))

(defun resource-key-p (k)
  (declare (xargs :guard t :verify-guards t))
  (and (consp k)
       (resource-kind-p (car k))
       (posp (cdr k))))

(defun resource-key-list-p (xs)
  (declare (xargs :guard t :verify-guards t))
  (if (atom xs)
      (null xs)
    (and (resource-key-p (car xs))
         (resource-key-list-p (cdr xs)))))

(defun op-entry-p (e)
  (declare (xargs :guard t :verify-guards t))
  (and (consp e)
       (posp (car e))
       (or (eq (cdr e) :waiting)
           (eq (cdr e) :cancelled))))

(defun op-alist-p (xs)
  (declare (xargs :guard t :verify-guards t))
  (if (atom xs)
      (null xs)
    (and (op-entry-p (car xs))
         (op-alist-p (cdr xs)))))

(defun rt-phase-p (p)
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal p '(:open :shutting-down :sealed-ok :sealed-defect))
      t
    nil))

(defun ffi-rt-state-p (s)
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp s)
       (equal (len s) 4)
       (rt-phase-p (nth 0 s))
       (task-alist-p (nth 1 s))
       (resource-key-list-p (nth 2 s))
       (op-alist-p (nth 3 s))))

(defun make-ffi-rt-state (phase tasks resources ops)
  (declare (xargs :guard (and (rt-phase-p phase)
                              (task-alist-p tasks)
                              (resource-key-list-p resources)
                              (op-alist-p ops))
                  :verify-guards t))
  (list phase tasks resources ops))

(defun ffi-rt-phase     (s) (declare (xargs :guard (ffi-rt-state-p s) :verify-guards t)) (nth 0 s))
(defun ffi-rt-tasks     (s) (declare (xargs :guard (ffi-rt-state-p s) :verify-guards t)) (nth 1 s))
(defun ffi-rt-resources (s) (declare (xargs :guard (ffi-rt-state-p s) :verify-guards t)) (nth 2 s))
(defun ffi-rt-ops       (s) (declare (xargs :guard (ffi-rt-state-p s) :verify-guards t)) (nth 3 s))

(defun initial-ffi-rt-state ()
  (declare (xargs :guard t :verify-guards t))
  (make-ffi-rt-state :open nil nil nil))

(defun count-unjoined-tasks (tasks)
  "Count every Rust Tokio task NOT yet `:joined` (both `:running` AND `:signaled-not-joined`
still hold `Arc<MandrillRuntimeEnv>` / `RunFrames` / regional frames!)."
  (declare (xargs :guard (task-alist-p tasks) :verify-guards t))
  (if (atom tasks)
      0
    (+ (if (eq (cdar tasks) :joined) 0 1)
       (count-unjoined-tasks (cdr tasks)))))

(defun set-task-phase (tid phase tasks)
  (declare (xargs :guard (and (natp tid) (task-phase-p phase) (task-alist-p tasks))
                  :verify-guards t))
  (cond
    ((atom tasks) (list (cons tid phase)))
    ((equal (caar tasks) tid) (cons (cons tid phase) (cdr tasks)))
    (t (cons (car tasks) (set-task-phase tid phase (cdr tasks))))))

(local
 (defthm task-alist-p-of-set-task-phase
   (implies (and (natp tid) (task-phase-p phase) (task-alist-p tasks))
            (task-alist-p (set-task-phase tid phase tasks)))))

(defun join-all-tasks (tasks)
  "Deterministically `.await` (or abort + `.await`) every tracked task `JoinHandle`."
  (declare (xargs :guard (task-alist-p tasks) :verify-guards t))
  (if (atom tasks)
      nil
    (cons (cons (caar tasks) :joined)
          (join-all-tasks (cdr tasks)))))

(local
 (defthm task-alist-p-of-join-all-tasks
   (implies (task-alist-p tasks)
            (task-alist-p (join-all-tasks tasks)))))

(defun add-resource-unique (key resources)
  (declare (xargs :guard (and (resource-key-p key) (resource-key-list-p resources))
                  :verify-guards t))
  (if (member-equal key resources)
      resources
    (cons key resources)))

(local
 (defthm resource-key-list-p-of-add-resource-unique
   (implies (and (resource-key-p key) (resource-key-list-p resources))
            (resource-key-list-p (add-resource-unique key resources)))))

(defun remove-resource-all (key resources)
  (declare (xargs :guard (and (resource-key-p key) (resource-key-list-p resources))
                  :verify-guards t))
  (cond
    ((atom resources) nil)
    ((equal (car resources) key) (remove-resource-all key (cdr resources)))
    (t (cons (car resources) (remove-resource-all key (cdr resources))))))

(local
 (defthm resource-key-list-p-of-remove-resource-all
   (implies (and (resource-key-p key) (resource-key-list-p resources))
            (resource-key-list-p (remove-resource-all key resources)))))

(defun set-op-status (op-id st ops)
  (declare (xargs :guard (and (posp op-id)
                              (or (eq st :waiting) (eq st :cancelled))
                              (op-alist-p ops))
                  :verify-guards t))
  (cond
    ((atom ops) (list (cons op-id st)))
    ((equal (caar ops) op-id) (cons (cons op-id st) (cdr ops)))
    (t (cons (car ops) (set-op-status op-id st (cdr ops))))))

(local
 (defthm op-alist-p-of-set-op-status
   (implies (and (posp op-id)
                 (or (eq st :waiting) (eq st :cancelled))
                 (op-alist-p ops))
            (op-alist-p (set-op-status op-id st ops)))))

(defun remove-op-entry (op-id ops)
  (declare (xargs :guard (and (posp op-id) (op-alist-p ops)) :verify-guards t))
  (cond
    ((atom ops) nil)
    ((equal (caar ops) op-id) (remove-op-entry op-id (cdr ops)))
    (t (cons (car ops) (remove-op-entry op-id (cdr ops))))))

(local
 (defthm op-alist-p-of-remove-op-entry
   (implies (and (posp op-id) (op-alist-p ops))
            (op-alist-p (remove-op-entry op-id ops)))))

(defun op-status-in (op-id ops)
  (declare (xargs :guard (and (posp op-id) (op-alist-p ops)) :verify-guards t))
  (cond
    ((atom ops) :absent)
    ((equal (caar ops) op-id) (cdar ops))
    (t (op-status-in op-id (cdr ops)))))

;;; 3. Executable Step Function Over All Cross-FFI Runtime Transitions --------

(defun ffi-rt-can-submit-p (s pre-cancelled-p)
  "Guard-verified submission predicate: reject if runtime is not `:open` OR
the CL fiber's cancellation token is already cancelled before FFI submit."
  (declare (xargs :guard (and (ffi-rt-state-p s) (booleanp pre-cancelled-p))
                  :verify-guards t))
  (and (eq (ffi-rt-phase s) :open)
       (not pre-cancelled-p)))

(defun ffi-rt-submit-op (s op-id tid pre-cancelled-p)
  "CL `node-suspend-op` submitting `(op-id, tid)` to Rust.
Returns `(cons next-state admitted-p)`."
  (declare (xargs :guard (and (ffi-rt-state-p s)
                              (posp op-id)
                              (natp tid)
                              (booleanp pre-cancelled-p))
                  :verify-guards t))
  (if (not (ffi-rt-can-submit-p s pre-cancelled-p))
      (cons s nil)
    (cons (make-ffi-rt-state
           (ffi-rt-phase s)
           (set-task-phase tid :running (ffi-rt-tasks s))
           (ffi-rt-resources s)
           (set-op-status op-id :waiting (ffi-rt-ops s)))
          t)))

(defun ffi-rt-cancel-op (s op-id)
  "CL fiber cancellation removes `op-id` from active waiter table."
  (declare (xargs :guard (and (ffi-rt-state-p s) (posp op-id))
                  :verify-guards t))
  (make-ffi-rt-state
   (ffi-rt-phase s)
   (ffi-rt-tasks s)
   (ffi-rt-resources s)
   (remove-op-entry op-id (ffi-rt-ops s))))

(defun ffi-rt-signal-task-only (s tid)
  "Model of the buggy `done_tx.send(())` without `JoinHandle::await`:
marks task `:signaled-not-joined` while regional frames are still unjoined."
  (declare (xargs :guard (and (ffi-rt-state-p s) (natp tid))
                  :verify-guards t))
  (make-ffi-rt-state
   (ffi-rt-phase s)
   (set-task-phase tid :signaled-not-joined (ffi-rt-tasks s))
   (ffi-rt-resources s)
   (ffi-rt-ops s)))

(defun ffi-rt-join-task (s tid)
  "Model of deterministic `JoinHandle::await`: task future and all moved frames are dropped."
  (declare (xargs :guard (and (ffi-rt-state-p s) (natp tid))
                  :verify-guards t))
  (make-ffi-rt-state
   (ffi-rt-phase s)
   (set-task-phase tid :joined (ffi-rt-tasks s))
   (ffi-rt-resources s)
   (ffi-rt-ops s)))

(defun ffi-rt-deliver-completion (s op-id kind flags resource-id payload-len rkind)
  "Deliver an `EventRing` completion for `op-id` carrying Rust resource `(rkind . handle-id)`.
If CL waiter is `:waiting`, transfers resource to CL (stays live until CL releases it);
if CL waiter was already cancelled (`:absent`/`:cancelled`), runs `orphan-event-cleanup-action`
and releases the exact matching Rust resource immediately.
Returns `(cons next-state cleanup-action)`."
  (declare (xargs :guard (and (ffi-rt-state-p s)
                              (posp op-id)
                              (natp kind)
                              (natp flags)
                              (natp resource-id)
                              (natp payload-len)
                              (resource-kind-p rkind))
                  :verify-guards t))
  (let* ((handle-id (if (eq rkind :sql-exec-summary) op-id resource-id))
         (has-res   (posp handle-id))
         (res-after-pin (if has-res
                            (add-resource-unique (cons rkind handle-id) (ffi-rt-resources s))
                          (ffi-rt-resources s)))
         (wait-st   (op-status-in op-id (ffi-rt-ops s))))
    (if (eq wait-st :waiting)
        ;; Normal delivery to live CL fiber: remove op waiter; CL now owns resource release.
        (cons (make-ffi-rt-state
               (ffi-rt-phase s)
               (ffi-rt-tasks s)
               res-after-pin
               (remove-op-entry op-id (ffi-rt-ops s)))
              :delivered-to-fiber)
      ;; Orphaned completion (fiber already cancelled): invoke guard-verified cleanup action.
      (let* ((act (orphan-event-cleanup-action kind flags op-id resource-id payload-len))
             (expected-act (resource-kind->release-action rkind))
             (res-after-clean (if (and has-res (eq act expected-act))
                                  (remove-resource-all (cons rkind handle-id) res-after-pin)
                                res-after-pin)))
        (cons (make-ffi-rt-state
               (ffi-rt-phase s)
               (ffi-rt-tasks s)
               res-after-clean
               (remove-op-entry op-id (ffi-rt-ops s)))
              act)))))

(defun ffi-rt-release-resource (s rkind handle-id)
  "Release a live Rust resource handle (`payload`, `rowset`, `tx`, `outcome`, etc.).
Idempotent: releasing an absent handle returns `:not-found` and leaves all other handles intact."
  (declare (xargs :guard (and (ffi-rt-state-p s)
                              (resource-kind-p rkind)
                              (posp handle-id))
                  :verify-guards t))
  (let ((key (cons rkind handle-id)))
    (if (member-equal key (ffi-rt-resources s))
        (cons (make-ffi-rt-state
               (ffi-rt-phase s)
               (ffi-rt-tasks s)
               (remove-resource-all key (ffi-rt-resources s))
               (ffi-rt-ops s))
              :ok)
      (cons s :not-found))))

(defun ffi-rt-request-shutdown (s)
  "Monotonically transition `:open` -> `:shutting-down`."
  (declare (xargs :guard (ffi-rt-state-p s) :verify-guards t))
  (if (eq (ffi-rt-phase s) :open)
      (make-ffi-rt-state :shutting-down
                         (ffi-rt-tasks s)
                         (ffi-rt-resources s)
                         (ffi-rt-ops s))
    s))

(defun ffi-rt-drain-join-all (s)
  "Model of `MandrillRuntimeInner::destroy` deterministic teardown:
shuts down subsystems (clearing tracked resources) and joins ALL task `JoinHandle`s."
  (declare (xargs :guard (ffi-rt-state-p s) :verify-guards t))
  (make-ffi-rt-state
   (if (eq (ffi-rt-phase s) :open) :shutting-down (ffi-rt-phase s))
   (join-all-tasks (ffi-rt-tasks s))
   nil
   nil))

(defun ffi-rt-seal-memory (s)
  "Model of `PreparedMemory::seal()` zero-leak audit:
succeeds (`:sealed-ok`) iff 0 unjoined tasks AND 0 leaked resources remain;
otherwise surfaces `:sealed-defect` (`MandrillStatus::InternalDefect`)."
  (declare (xargs :guard (ffi-rt-state-p s) :verify-guards t))
  (let ((clean-p (and (equal (count-unjoined-tasks (ffi-rt-tasks s)) 0)
                      (null (ffi-rt-resources s)))))
    (make-ffi-rt-state
     (if clean-p :sealed-ok :sealed-defect)
     (ffi-rt-tasks s)
     (ffi-rt-resources s)
     (ffi-rt-ops s))))
