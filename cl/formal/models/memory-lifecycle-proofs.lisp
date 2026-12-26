;;;; cl/formal/models/memory-lifecycle-proofs.lisp
;;;;
;;;; Domain 16 Inductive Proof Model 1 over `cl/formal/kernels/budget-config-kernel.lisp`:
;;;; - Checked alignment (`align-up-u64-checked`) soundness, divisibility, minimality,
;;;;   non-power-of-two rejection, and u64::MAX overflow rejection
;;;; - 24-field `MandrillBudgetConfig` & 16-field R9 runtime policy validator soundness
;;;; - `ProgramAllocator` one-way activation state machine (`:inactive -> :activating -> :active | :failed`)
;;;; - `PreparedReuse` vs `BoundedAllocation` lifecycle, post-seal allocation refusal,
;;;;   post-seal deallocation liveness down to `active-bytes == 0`, and strict 11-subsystem
;;;;   drop-order zero-leak `PreparedMemory::seal()` + `close()` theorem
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/budget-config-kernel")
(include-book "arithmetic-3/bind-free/top" :dir :system)
(include-book "arithmetic-3/floor-mod/floor-mod" :dir :system)

;;; ===========================================================================
;;; Part 1: `align-up-u64-checked` Theorems
;;; ===========================================================================

(local
 (defthm ml-power-of-two-implies-posp
   (implies (mandrill-formal-kernels::power-of-two-p n)
            (posp n))
   :rule-classes (:rewrite :forward-chaining :compound-recognizer)))

(local
 (defthm ml-power-of-two-gt-1-is-even
   (implies (and (mandrill-formal-kernels::power-of-two-p n)
                 (> n 1))
            (equal (mod n 2) 0))))

(local
 (defthm ml-floor-mod-identity
   (implies (and (integerp x)
                 (posp y))
            (equal (+ (* y (floor x y)) (mod x y)) x))
   :rule-classes nil))

(local
 (defthm ml-align-up-sum-rewrite
   (implies (and (natp bytes)
                 (posp align))
            (equal (+ bytes (- (mod bytes align)))
                   (* align (floor bytes align))))
   :rule-classes nil
   :hints (("Goal" :use ((:instance ml-floor-mod-identity (x bytes) (y align)))))))

(local
 (defthm ml-mod-aligned-up-is-zero
   (implies (and (natp bytes)
                 (posp align))
            (equal (mod (+ bytes (- align (mod bytes align))) align)
                   0))
   :hints (("Goal" :use (ml-align-up-sum-rewrite)))))

(local
 (defthm ml-integerp-product
   (implies (and (integerp a) (integerp b))
            (integerp (* a b)))
   :rule-classes nil))

(local
 (defthm ml-mod-even-divisor-implies-even
   (implies (and (integerp x)
                 (posp d)
                 (equal (mod d 2) 0)
                 (equal (mod x d) 0))
            (equal (mod x 2) 0))
   :rule-classes nil
   :hints (("Goal" :use ((:instance ml-integerp-product
                                    (a (* 1/2 d))
                                    (b (* (/ d) x))))))))

(local
 (defthm ml-u64-max-not-divisible-by-even-align
   (implies (and (mandrill-formal-kernels::power-of-two-p align)
                 (> align 1))
            (not (equal (mod (mandrill-formal-kernels::u64-max-const) align) 0)))
   :hints (("Goal" :use ((:instance ml-mod-even-divisor-implies-even
                                    (x (mandrill-formal-kernels::u64-max-const))
                                    (d align))
                         (:instance ml-power-of-two-gt-1-is-even (n align)))))))

;; Theorem 1.1: Whenever `align-up-u64-checked` succeeds with `(:ok aligned)`,
;; `aligned` is a nat >= `bytes`, <= `u64-max`, strictly `< bytes + align`,
;; and exact multiple of `align` (`(equal (mod aligned align) 0)`).
(defthm align-up-u64-checked-soundness
  (let ((res (mandrill-formal-kernels::align-up-u64-checked bytes align)))
    (implies (equal (car res) :ok)
             (let ((aligned (cadr res)))
               (and (natp aligned)
                    (mandrill-formal-kernels::power-of-two-p align)
                    (natp bytes)
                    (<= bytes aligned)
                    (< aligned (+ bytes align))
                    (<= aligned (mandrill-formal-kernels::u64-max-const))
                    (equal (mod aligned align) 0))))))

;; Theorem 1.2: Non-power-of-two alignments are ALWAYS rejected.
(defthm align-up-u64-checked-rejects-non-power-of-two
  (implies (not (mandrill-formal-kernels::power-of-two-p align))
           (equal (mandrill-formal-kernels::align-up-u64-checked bytes align)
                  '(:err :invalid-alignment))))

;; Theorem 1.3: Out-of-range bytes are ALWAYS rejected when alignment is valid.
(defthm align-up-u64-checked-rejects-invalid-bytes
  (implies (and (mandrill-formal-kernels::power-of-two-p align)
                (or (not (natp bytes))
                    (> bytes (mandrill-formal-kernels::u64-max-const))))
           (equal (mandrill-formal-kernels::align-up-u64-checked bytes align)
                  '(:err :invalid-bytes))))

;; Theorem 1.4: Overflow near `u64::MAX` is ALWAYS rejected with `(:err :overflow)`.
(defthm align-up-u64-checked-rejects-overflow
  (implies (and (mandrill-formal-kernels::power-of-two-p align)
                (natp bytes)
                (<= bytes (mandrill-formal-kernels::u64-max-const))
                (not (equal (mod bytes align) 0))
                (> (+ bytes (- align (mod bytes align)))
                   (mandrill-formal-kernels::u64-max-const)))
           (equal (mandrill-formal-kernels::align-up-u64-checked bytes align)
                  '(:err :overflow))))

;; Theorem 1.5: Specifically at `bytes = u64::MAX`, ANY power-of-two alignment >= 2 overflows.
(defthm align-up-u64-checked-u64-max-overflows-for-align-ge-2
  (implies (and (mandrill-formal-kernels::power-of-two-p align)
                (> align 1))
           (equal (mandrill-formal-kernels::align-up-u64-checked
                   (mandrill-formal-kernels::u64-max-const)
                   align)
                  '(:err :overflow)))
  :hints (("Goal"
           :use ((:instance ml-u64-max-not-divisible-by-even-align (align align)))
           :in-theory (disable ml-u64-max-not-divisible-by-even-align
                               acl2::mod-zero))))

;;; ===========================================================================
;;; Part 2: `validate-budget-config-kernel` & `validate-runtime-policy-kernel`
;;; ===========================================================================

;; Theorem 2.1: `tokio-workers < 2` is ALWAYS rejected.
(defthm validate-budget-rejects-tokio-workers-lt-2
  (implies (or (not (natp tokio-workers))
               (< tokio-workers 2))
           (equal (car (mandrill-formal-kernels::validate-budget-config-kernel
                        process-bytes event-ring-capacity event-ring-producers
                        event-ring-takers panic-message-bytes event-ring-bytes
                        tokio-workers tokio-task-admission tokio-blocking-admission
                        tokio-timers tokio-bytes rayon-workers rayon-admission
                        rayon-bytes server-bytes html-bytes cms-bytes sql-bytes
                        identity-bytes web-bytes otel-bytes tracing-bytes
                        error-detail-bytes diagnostic-capacity
                        min-process min-ring min-tokio min-rayon root-total))
                  :err)))

;; Theorem 2.2: Asymmetric Rayon configuration (workers > 0 with admission == 0,
;; workers == 0 with admission > 0, or workers == 0 with rayon-bytes > 0) is ALWAYS rejected.
(defthm validate-budget-rejects-asymmetric-rayon
  (implies (or (and (posp rayon-workers) (equal rayon-admission 0))
               (and (equal rayon-workers 0) (posp rayon-admission))
               (and (equal rayon-workers 0) (posp rayon-bytes)))
           (equal (car (mandrill-formal-kernels::validate-budget-config-kernel
                        process-bytes event-ring-capacity event-ring-producers
                        event-ring-takers panic-message-bytes event-ring-bytes
                        tokio-workers tokio-task-admission tokio-blocking-admission
                        tokio-timers tokio-bytes rayon-workers rayon-admission
                        rayon-bytes server-bytes html-bytes cms-bytes sql-bytes
                        identity-bytes web-bytes otel-bytes tracing-bytes
                        error-detail-bytes diagnostic-capacity
                        min-process min-ring min-tokio min-rayon root-total))
                  :err)))

;; Theorem 2.3: Any underbudgeted foundation partition (`process`, `event-ring`,
;; `tokio`, or enabled `rayon`) is ALWAYS rejected.
(defthm validate-budget-rejects-underbudget-foundation
  (implies (and (natp process-bytes) (natp min-process)
                (natp event-ring-bytes) (natp min-ring)
                (natp tokio-bytes) (natp min-tokio)
                (natp rayon-workers) (natp rayon-bytes) (natp min-rayon)
                (or (< process-bytes min-process)
                    (< event-ring-bytes min-ring)
                    (< tokio-bytes min-tokio)
                    (and (> rayon-workers 0) (< rayon-bytes min-rayon))))
           (equal (car (mandrill-formal-kernels::validate-budget-config-kernel
                        process-bytes event-ring-capacity event-ring-producers
                        event-ring-takers panic-message-bytes event-ring-bytes
                        tokio-workers tokio-task-admission tokio-blocking-admission
                        tokio-timers tokio-bytes rayon-workers rayon-admission
                        rayon-bytes server-bytes html-bytes cms-bytes sql-bytes
                        identity-bytes web-bytes otel-bytes tracing-bytes
                        error-detail-bytes diagnostic-capacity
                        min-process min-ring min-tokio min-rayon root-total))
                  :err)))

;; Theorem 2.4: Partition sum exceeding `root-total` (when `root-total > 0`) OR
;; overflowing `u64::MAX` is ALWAYS rejected.
(defthm validate-budget-rejects-partition-sum-overflow-or-exceeds-root
  (let ((psum (mandrill-formal-kernels::budget-partition-sum
               process-bytes event-ring-bytes tokio-bytes rayon-bytes
               server-bytes html-bytes cms-bytes sql-bytes
               identity-bytes web-bytes otel-bytes tracing-bytes)))
    (implies (and (natp process-bytes) (natp event-ring-bytes) (natp tokio-bytes)
                  (natp rayon-bytes) (natp server-bytes) (natp html-bytes)
                  (natp cms-bytes) (natp sql-bytes) (natp identity-bytes)
                  (natp web-bytes) (natp otel-bytes) (natp tracing-bytes)
                  (natp root-total)
                  (or (> psum (mandrill-formal-kernels::u64-max-const))
                      (and (> root-total 0) (> psum root-total))))
             (equal (car (mandrill-formal-kernels::validate-budget-config-kernel
                          process-bytes event-ring-capacity event-ring-producers
                          event-ring-takers panic-message-bytes event-ring-bytes
                          tokio-workers tokio-task-admission tokio-blocking-admission
                          tokio-timers tokio-bytes rayon-workers rayon-admission
                          rayon-bytes server-bytes html-bytes cms-bytes sql-bytes
                          identity-bytes web-bytes otel-bytes tracing-bytes
                          error-detail-bytes diagnostic-capacity
                          min-process min-ring min-tokio min-rayon root-total))
                    :err))))

;; Theorem 2.5: Acceptance soundness — `(:ok :valid)` implies EVERY budget invariant holds.
(defthm validate-budget-ok-implies-all-invariants
  (implies (equal (mandrill-formal-kernels::validate-budget-config-kernel
                   process-bytes event-ring-capacity event-ring-producers
                   event-ring-takers panic-message-bytes event-ring-bytes
                   tokio-workers tokio-task-admission tokio-blocking-admission
                   tokio-timers tokio-bytes rayon-workers rayon-admission
                   rayon-bytes server-bytes html-bytes cms-bytes sql-bytes
                   identity-bytes web-bytes otel-bytes tracing-bytes
                   error-detail-bytes diagnostic-capacity
                   min-process min-ring min-tokio min-rayon root-total)
                  '(:ok :valid))
           (let ((psum (mandrill-formal-kernels::budget-partition-sum
                        process-bytes event-ring-bytes tokio-bytes rayon-bytes
                        server-bytes html-bytes cms-bytes sql-bytes
                        identity-bytes web-bytes otel-bytes tracing-bytes)))
             (and (>= tokio-workers 2)
                  (>= event-ring-capacity 1)
                  (>= event-ring-producers 1)
                  (>= event-ring-takers 1)
                  (>= panic-message-bytes 1)
                  (>= tokio-task-admission 1)
                  (>= tokio-blocking-admission 1)
                  (>= tokio-timers 1)
                  (>= error-detail-bytes 1)
                  (>= diagnostic-capacity 1)
                  (or (and (equal rayon-workers 0)
                           (equal rayon-admission 0)
                           (equal rayon-bytes 0))
                      (and (> rayon-workers 0)
                           (> rayon-admission 0)
                           (>= rayon-bytes min-rayon)))
                  (>= process-bytes min-process)
                  (>= event-ring-bytes min-ring)
                  (>= tokio-bytes min-tokio)
                  (<= psum (mandrill-formal-kernels::u64-max-const))
                  (implies (> root-total 0)
                           (<= psum root-total))))))

;; Theorem 2.6: `validate-runtime-policy-kernel` rejects any invalid discriminant,
;; invalid non-zero alignment (non-power-of-2 or < 64), zero teardown timeouts or
;; positive-required counts, or undersized non-zero worker stacks (< 65536).
(defthm validate-runtime-policy-rejects-invalid-fields
  (implies (or (and (not (equal memory-policy 0)) (not (equal memory-policy 1)))
               (and (not (equal custom-alignment 0))
                    (or (not (mandrill-formal-kernels::power-of-two-p custom-alignment))
                        (< custom-alignment (mandrill-formal-kernels::base-alignment-min))))
               (equal provider-drain-observers 0)
               (equal event-ring-cleanup-entries 0)
               (equal run-frames-cancellation-listeners 0)
               (and (not (equal panic-overflow 0)) (not (equal panic-overflow 1)))
               (equal teardown-task-abort-ms 0)
               (equal teardown-drain-timeout-ms 0)
               (and (not (equal diagnostic-overflow 0)) (not (equal diagnostic-overflow 1)))
               (and (posp tokio-worker-stack-bytes)
                    (< tokio-worker-stack-bytes (mandrill-formal-kernels::min-worker-stack-bytes-const)))
               (and (not (equal install-os-signal-cancel 0)) (not (equal install-os-signal-cancel 1)))
               (and (posp rayon-stack-bytes)
                    (< rayon-stack-bytes (mandrill-formal-kernels::min-worker-stack-bytes-const))))
           (equal (car (mandrill-formal-kernels::validate-runtime-policy-kernel
                        memory-policy custom-alignment provider-drain-observers
                        event-ring-cleanup-entries run-frames-cancellation-listeners
                        run-frames-child-groups panic-overflow inflight-capacity
                        teardown-task-abort-ms teardown-drain-timeout-ms
                        diagnostic-overflow tokio-max-blocking-threads
                        tokio-worker-stack-bytes tokio-thread-keep-alive-ms
                        install-os-signal-cancel rayon-stack-bytes))
                  :err)))

;; Theorem 2.7: `validate-runtime-policy-kernel` acceptance implies all policy invariants.
(defthm validate-runtime-policy-ok-implies-all-invariants
  (implies (equal (mandrill-formal-kernels::validate-runtime-policy-kernel
                   memory-policy custom-alignment provider-drain-observers
                   event-ring-cleanup-entries run-frames-cancellation-listeners
                   run-frames-child-groups panic-overflow inflight-capacity
                   teardown-task-abort-ms teardown-drain-timeout-ms
                   diagnostic-overflow tokio-max-blocking-threads
                   tokio-worker-stack-bytes tokio-thread-keep-alive-ms
                   install-os-signal-cancel rayon-stack-bytes)
                  '(:ok :valid))
           (and (or (equal memory-policy 0) (equal memory-policy 1))
                (or (equal custom-alignment 0)
                    (and (mandrill-formal-kernels::power-of-two-p custom-alignment)
                         (>= custom-alignment 64)))
                (>= provider-drain-observers 1)
                (>= event-ring-cleanup-entries 1)
                (>= run-frames-cancellation-listeners 1)
                (natp run-frames-child-groups)
                (or (equal panic-overflow 0) (equal panic-overflow 1))
                (natp inflight-capacity)
                (>= teardown-task-abort-ms 1)
                (>= teardown-drain-timeout-ms 1)
                (or (equal diagnostic-overflow 0) (equal diagnostic-overflow 1))
                (natp tokio-max-blocking-threads)
                (or (equal tokio-worker-stack-bytes 0) (>= tokio-worker-stack-bytes 65536))
                (natp tokio-thread-keep-alive-ms)
                (or (equal install-os-signal-cancel 0) (equal install-os-signal-cancel 1))
                (or (equal rayon-stack-bytes 0) (>= rayon-stack-bytes 65536)))))

;;; ===========================================================================
;;; Part 3: `ProgramAllocator` One-Way Activation State Machine
;;; ===========================================================================

(defun pa-phase-p (p)
  (if (member-equal p '(:inactive :activating :active :failed)) t nil))

(defun pa-state-p (st)
  (and (true-listp st)
       (equal (len st) 2)
       (pa-phase-p (nth 0 st))
       (natp (nth 1 st))))

(defun make-pa-state (phase backing-id)
  (list phase backing-id))

(defun pa-phase (st) (nth 0 st))
(defun pa-backing-id (st) (nth 1 st))

(defun pa-begin-activate (st)
  "Model of atomic CAS `STATE_INACTIVE -> STATE_ACTIVATING`."
  (cond
    ((eq (pa-phase st) :inactive)
     (cons (make-pa-state :activating (pa-backing-id st)) :claimed))
    ((eq (pa-phase st) :active)
     (cons st :already-activated))
    ((eq (pa-phase st) :activating)
     (cons st :busy))
    (t
     (cons st :permanently-failed))))

(defun pa-publish-active (st new-backing-id)
  "Model of `ProgramAllocator::publish` transitioning `:activating -> :active`."
  (cond
    ((eq (pa-phase st) :activating)
     (cons (make-pa-state :active (nfix new-backing-id)) :ok))
    ((eq (pa-phase st) :active)
     (cons st :already-activated))
    ((eq (pa-phase st) :failed)
     (cons st :permanently-failed))
    (t
     (cons st :not-activating))))

(defun pa-fail-activation (st)
  "Model of startup preparation failure transitioning `:activating -> :failed`."
  (if (eq (pa-phase st) :activating)
      (cons (make-pa-state :failed 0) :failed)
    (cons st :ignored)))

(defun pa-activate (st prepare-ok-p new-backing-id)
  "Model of `ProgramAllocator::activate_process_root` / `start_on_first_allocation`."
  (let ((claim (pa-begin-activate st)))
    (if (not (eq (cdr claim) :claimed))
        claim
      (if prepare-ok-p
          (pa-publish-active (car claim) new-backing-id)
        (pa-fail-activation (car claim))))))

(defun pa-step (st ev)
  (cond
    ((eq (car ev) :begin-activate)
     (car (pa-begin-activate st)))
    ((eq (car ev) :publish)
     (car (pa-publish-active st (cadr ev))))
    ((eq (car ev) :fail)
     (car (pa-fail-activation st)))
    ((eq (car ev) :activate)
     (car (pa-activate st (cadr ev) (caddr ev))))
    (t st)))

(defun pa-run-trace (st trace)
  (if (atom trace)
      st
    (pa-run-trace (pa-step st (car trace)) (cdr trace))))

;; Theorem 3.1: Once `:active`, re-activation ALWAYS fails with `:already-activated`
;; and leaves state completely unchanged.
(defthm program-allocator-active-refuses-reactivation
  (implies (and (pa-state-p st)
                (eq (pa-phase st) :active))
           (and (equal (pa-activate st prepare-ok-p new-backing-id)
                       (cons st :already-activated))
                (equal (pa-begin-activate st)
                       (cons st :already-activated))
                (equal (pa-publish-active st new-backing-id)
                       (cons st :already-activated)))))

;; Theorem 3.2: `:active` is permanently absorbing across ANY trace of events.
(defthm program-allocator-active-absorbing-over-trace
  (implies (and (pa-state-p st)
                (eq (pa-phase st) :active))
           (equal (pa-run-trace st trace) st)))

;; Theorem 3.3: `:failed` NEVER leaks into `:active` across any single step or trace.
(defthm program-allocator-failed-never-leaks-into-active
  (implies (and (pa-state-p st)
                (eq (pa-phase st) :failed))
           (let ((final (pa-run-trace st trace)))
             (and (equal final st)
                  (eq (pa-phase final) :failed)
                  (not (eq (pa-phase final) :active))))))

;;; ===========================================================================
;;; Part 4: `PreparedReuse` vs `BoundedAllocation` & Strict Subsystem Drop Order
;;; ===========================================================================

(defun mandrill-subsystem-drop-order ()
  "Exact deterministic subsystem teardown order before `PreparedMemory::seal()`."
  '(:cms :otel :identity :sql :html :web :server
    :effect-ops :memory-pools :native-runtime :env))

(defun pm-subsystem-p (sub)
  (if (member-equal sub (mandrill-subsystem-drop-order)) t nil))

(defun pm-policy-p (pol)
  (if (or (eq pol :bounded-allocation) (eq pol :prepared-reuse)) t nil))

(defun pm-phase-p (ph)
  (if (member-equal ph '(:unsealed :sealed :closed-ok :closed-leak)) t nil))

(defun pm-alloc-entry-p (e)
  "Allocation entry `(list alloc-id subsystem bytes)` with positive id and positive bytes."
  (and (true-listp e)
       (equal (len e) 3)
       (posp (nth 0 e))
       (pm-subsystem-p (nth 1 e))
       (posp (nth 2 e))))

(defun pm-alloc-list-p (xs)
  (if (atom xs)
      (null xs)
    (and (pm-alloc-entry-p (car xs))
         (pm-alloc-list-p (cdr xs)))))

(defun pm-active-bytes (allocs)
  (if (atom allocs)
      0
    (+ (nfix (nth 2 (car allocs)))
       (pm-active-bytes (cdr allocs)))))

(defun pm-alloc-member-p (alloc-id allocs)
  (cond
    ((atom allocs) nil)
    ((equal (nth 0 (car allocs)) alloc-id) t)
    (t (pm-alloc-member-p alloc-id (cdr allocs)))))

(defun pm-alloc-remove (alloc-id allocs)
  (cond
    ((atom allocs) nil)
    ((equal (nth 0 (car allocs)) alloc-id)
     (pm-alloc-remove alloc-id (cdr allocs)))
    (t (cons (car allocs) (pm-alloc-remove alloc-id (cdr allocs))))))

(defun pm-subsystem-bytes (sub allocs)
  (cond
    ((atom allocs) 0)
    ((equal (nth 1 (car allocs)) sub)
     (+ (nfix (nth 2 (car allocs)))
        (pm-subsystem-bytes sub (cdr allocs))))
    (t (pm-subsystem-bytes sub (cdr allocs)))))

(defun pm-remove-subsystem (sub allocs)
  (cond
    ((atom allocs) nil)
    ((equal (nth 1 (car allocs)) sub)
     (pm-remove-subsystem sub (cdr allocs)))
    (t (cons (car allocs) (pm-remove-subsystem sub (cdr allocs))))))

(defun pm-drop-subsystems-list (allocs subs)
  (if (atom subs)
      allocs
    (pm-drop-subsystems-list (pm-remove-subsystem (car subs) allocs)
                             (cdr subs))))

(defun pm-state-p (st)
  (and (true-listp st)
       (equal (len st) 4)
       (pm-policy-p (nth 0 st))
       (pm-phase-p (nth 1 st))
       (natp (nth 2 st))
       (pm-alloc-list-p (nth 3 st))))

(defun make-pm-state (policy phase capacity allocs)
  (list policy phase capacity allocs))

(defun pm-policy (st) (nth 0 st))
(defun pm-phase (st) (nth 1 st))
(defun pm-capacity (st) (nth 2 st))
(defun pm-allocs (st) (nth 3 st))

(defun pm-seal (st)
  (if (eq (pm-phase st) :unsealed)
      (make-pm-state (pm-policy st) :sealed (pm-capacity st) (pm-allocs st))
    st))

(defun pm-alloc (st alloc-id sub bytes)
  (cond
    ((not (or (eq (pm-phase st) :unsealed) (eq (pm-phase st) :sealed)))
     (cons st :closed))
    ((and (eq (pm-policy st) :prepared-reuse)
          (eq (pm-phase st) :sealed))
     (cons st :prepared-only))
    ((or (not (posp alloc-id))
         (not (pm-subsystem-p sub))
         (not (posp bytes)))
     (cons st :invalid-arg))
    ((pm-alloc-member-p alloc-id (pm-allocs st))
     (cons st :duplicate-id))
    ((> (+ (pm-active-bytes (pm-allocs st)) bytes) (pm-capacity st))
     (cons st :budget-exceeded))
    (t
     (cons (make-pm-state (pm-policy st)
                          (pm-phase st)
                          (pm-capacity st)
                          (cons (list alloc-id sub bytes) (pm-allocs st)))
           :ok))))

(defun pm-dealloc (st alloc-id)
  (cond
    ((not (or (eq (pm-phase st) :unsealed) (eq (pm-phase st) :sealed)))
     (cons st :closed))
    ((not (pm-alloc-member-p alloc-id (pm-allocs st)))
     (cons st :not-found))
    (t
     (cons (make-pm-state (pm-policy st)
                          (pm-phase st)
                          (pm-capacity st)
                          (pm-alloc-remove alloc-id (pm-allocs st)))
           :ok))))

(defun pm-dealloc-all-ids (st ids)
  "Iteratively deallocate a list of live allocation IDs."
  (if (atom ids)
      st
    (pm-dealloc-all-ids (car (pm-dealloc st (car ids))) (cdr ids))))

(defun pm-alloc-ids (allocs)
  (if (atom allocs)
      nil
    (cons (nth 0 (car allocs)) (pm-alloc-ids (cdr allocs)))))

(defun pm-drop-subsystems-in-order (st order)
  (make-pm-state (pm-policy st)
                 (pm-phase st)
                 (pm-capacity st)
                 (pm-drop-subsystems-list (pm-allocs st) order)))

(defun pm-close (st)
  (let* ((sealed (pm-seal st))
         (zero-p (equal (pm-active-bytes (pm-allocs sealed)) 0)))
    (if zero-p
        (cons (make-pm-state (pm-policy sealed) :closed-ok
                             (pm-capacity sealed) (pm-allocs sealed))
              :ok-zero-leak)
      (cons (make-pm-state (pm-policy sealed) :closed-leak
                           (pm-capacity sealed) (pm-allocs sealed))
            :err-leaked-memory))))

;;; Local inductive lemmas for Part 4

(local
 (defthm pm-active-bytes-natp
   (natp (pm-active-bytes allocs))
   :rule-classes (:rewrite :type-prescription)))

(local
 (defthm pm-active-bytes-strictly-decreases-on-remove
   (implies (and (pm-alloc-list-p allocs)
                 (pm-alloc-member-p alloc-id allocs))
            (< (pm-active-bytes (pm-alloc-remove alloc-id allocs))
               (pm-active-bytes allocs)))
   :rule-classes (:rewrite :linear)))

(local
 (defthm pm-alloc-list-p-of-remove
   (implies (pm-alloc-list-p allocs)
            (pm-alloc-list-p (pm-alloc-remove alloc-id allocs)))))

(local
 (defthm pm-alloc-member-of-remove-other
   (implies (not (equal x y))
            (iff (pm-alloc-member-p x (pm-alloc-remove y allocs))
                 (pm-alloc-member-p x allocs)))))

(local
 (defun pm-all-ids-in-p (allocs ids)
   (if (atom allocs)
       t
     (and (member-equal (nth 0 (car allocs)) ids)
          (pm-all-ids-in-p (cdr allocs) ids)))))

(local
 (defthm pm-all-ids-in-p-of-cons-weak
   (implies (pm-all-ids-in-p allocs ids)
            (pm-all-ids-in-p allocs (cons x ids)))))

(local
 (defthm pm-all-ids-in-p-of-pm-alloc-ids
   (pm-all-ids-in-p allocs (pm-alloc-ids allocs))))

(local
 (defthm pm-all-ids-in-p-of-remove
   (implies (pm-all-ids-in-p allocs (cons id rest))
            (pm-all-ids-in-p (pm-alloc-remove id allocs) rest))))

(local
 (defthm pm-dealloc-all-ids-clears-covered
   (implies (and (pm-state-p st)
                 (or (eq (pm-phase st) :unsealed)
                     (eq (pm-phase st) :sealed))
                 (pm-all-ids-in-p (pm-allocs st) ids))
            (and (equal (pm-allocs (pm-dealloc-all-ids st ids)) nil)
                 (equal (pm-active-bytes (pm-allocs (pm-dealloc-all-ids st ids))) 0)))
   :hints (("Goal" :induct (pm-dealloc-all-ids st ids)))))

(local
 (defthm pm-dealloc-all-ids-removes-remaining
   (implies (and (pm-state-p st)
                 (or (eq (pm-phase st) :unsealed)
                     (eq (pm-phase st) :sealed)))
            (let ((next (pm-dealloc-all-ids st (pm-alloc-ids (pm-allocs st)))))
              (and (equal (pm-allocs next) nil)
                   (equal (pm-active-bytes (pm-allocs next)) 0))))
   :hints (("Goal"
            :use ((:instance pm-dealloc-all-ids-clears-covered
                             (st st)
                             (ids (pm-alloc-ids (pm-allocs st)))))
            :in-theory (disable pm-dealloc-all-ids-clears-covered
                                pm-dealloc-all-ids)))))

(local
 (defun pm-allocs-subset-subs-p (allocs subs)
   (if (atom allocs)
       t
     (and (member-equal (nth 1 (car allocs)) subs)
          (pm-allocs-subset-subs-p (cdr allocs) subs)))))

(local
 (defthm pm-alloc-list-p-implies-subset-drop-order
   (implies (pm-alloc-list-p allocs)
            (pm-allocs-subset-subs-p allocs (mandrill-subsystem-drop-order)))))

(local
 (defthm pm-remove-subsystem-narrows-subset
   (implies (pm-allocs-subset-subs-p allocs (cons s rest))
            (pm-allocs-subset-subs-p (pm-remove-subsystem s allocs) rest))))

(local
 (defthm pm-true-listp-of-remove-subsystem
   (true-listp (pm-remove-subsystem s allocs))))

(local
 (defthm pm-drop-subsystems-list-clears-subset
   (implies (and (true-listp allocs)
                 (pm-allocs-subset-subs-p allocs subs))
            (equal (pm-drop-subsystems-list allocs subs) nil))
   :hints (("Goal" :induct (pm-drop-subsystems-list allocs subs)))))

(local
 (defthm pm-true-listp-of-alloc-list-p
   (implies (pm-alloc-list-p allocs)
            (true-listp allocs))))

(local
 (defthm pm-subsystem-bytes-le-active-bytes
   (<= (pm-subsystem-bytes sub allocs)
       (pm-active-bytes allocs))
   :rule-classes (:rewrite :linear)))

(local
 (defthm pm-zero-active-bytes-iff-nil
   (implies (pm-alloc-list-p allocs)
            (iff (equal (pm-active-bytes allocs) 0)
                 (null allocs)))))

(local
 (defthm pm-zero-active-bytes-implies-every-sub-zero
   (implies (and (pm-alloc-list-p allocs)
                 (equal (pm-active-bytes allocs) 0))
            (equal (pm-subsystem-bytes sub allocs) 0))))

;; Theorem 4.1: Under `PreparedReuse`, once sealed, ANY new allocation attempt
;; is ALWAYS refused with `:prepared-only` and state is unchanged.
(defthm prepared-reuse-post-seal-refuses-every-allocation
  (implies (and (pm-state-p st)
                (eq (pm-policy st) :prepared-reuse)
                (eq (pm-phase st) :sealed))
           (equal (pm-alloc st alloc-id sub bytes)
                  (cons st :prepared-only))))

;; Theorem 4.2: Under `BoundedAllocation`, post-seal allocation within remaining
;; budget succeeds with `:ok` and increases `active-bytes` by exactly `bytes`.
(defthm bounded-allocation-post-seal-permits-within-budget
  (implies (and (pm-state-p st)
                (eq (pm-policy st) :bounded-allocation)
                (eq (pm-phase st) :sealed)
                (posp alloc-id)
                (pm-subsystem-p sub)
                (posp bytes)
                (not (pm-alloc-member-p alloc-id (pm-allocs st)))
                (<= (+ (pm-active-bytes (pm-allocs st)) bytes) (pm-capacity st)))
           (let ((res (pm-alloc st alloc-id sub bytes)))
             (and (equal (cdr res) :ok)
                  (equal (pm-active-bytes (pm-allocs (car res)))
                         (+ (pm-active-bytes (pm-allocs st)) bytes))))))

;; Theorem 4.3: Post-seal deallocation liveness under `PreparedReuse` —
;; deallocating ANY live allocation ALWAYS succeeds with `:ok` and strictly
;; decreases `active-bytes`.
(defthm prepared-reuse-post-seal-dealloc-liveness
  (implies (and (pm-state-p st)
                (eq (pm-policy st) :prepared-reuse)
                (eq (pm-phase st) :sealed)
                (pm-alloc-member-p alloc-id (pm-allocs st)))
           (let ((res (pm-dealloc st alloc-id)))
             (and (equal (cdr res) :ok)
                  (< (pm-active-bytes (pm-allocs (car res)))
                     (pm-active-bytes (pm-allocs st)))))))

(local
 (defthm pm-allocs-of-seal
   (equal (pm-allocs (pm-seal st))
          (pm-allocs st))))

;; Theorem 4.4: Draining all live allocations (even under sealed `PreparedReuse`)
;; strictly reaches `active-bytes == 0` and yields `:ok-zero-leak` on close.
(defthm prepared-reuse-dealloc-all-reaches-zero-and-closes-clean
  (implies (and (pm-state-p st)
                (eq (pm-policy st) :prepared-reuse)
                (eq (pm-phase st) :sealed))
           (let* ((drained (pm-dealloc-all-ids st (pm-alloc-ids (pm-allocs st))))
                  (closed  (pm-close drained)))
             (and (equal (pm-active-bytes (pm-allocs drained)) 0)
                  (equal (cdr closed) :ok-zero-leak))))
  :hints (("Goal"
           :use ((:instance pm-dealloc-all-ids-removes-remaining (st st)))
           :in-theory (disable pm-dealloc-all-ids-removes-remaining
                               pm-dealloc-all-ids))))

;; Theorem 4.5: Sealing + closing `PreparedMemory` yields `:ok-zero-leak` IFF
;; `active-bytes == 0` (every subsystem has released all allocations).
(defthm seal-and-close-ok-iff-zero-active-bytes
  (implies (pm-state-p st)
           (let ((closed (pm-close (pm-seal st))))
             (and (iff (equal (cdr closed) :ok-zero-leak)
                       (equal (pm-active-bytes (pm-allocs st)) 0))
                  (implies (equal (cdr closed) :ok-zero-leak)
                           (equal (pm-subsystem-bytes sub (pm-allocs st)) 0))))))

(local
 (defthm pm-drop-all-mandrill-subsystems-is-nil
   (implies (pm-alloc-list-p allocs)
            (equal (pm-drop-subsystems-list allocs (mandrill-subsystem-drop-order))
                   nil))
   :hints (("Goal"
            :use ((:instance pm-drop-subsystems-list-clears-subset
                             (allocs allocs)
                             (subs (mandrill-subsystem-drop-order)))
                  (:instance pm-alloc-list-p-implies-subset-drop-order
                             (allocs allocs)))
            :in-theory (disable pm-drop-subsystems-list
                                pm-drop-subsystems-list-clears-subset
                                pm-alloc-list-p-implies-subset-drop-order
                                (:executable-counterpart mandrill-subsystem-drop-order))))))

;; Theorem 4.6: Strict 11-subsystem drop order
;; `(:cms :otel :identity :sql :html :web :server :effect-ops :memory-pools :native-runtime :env)`
;; before `seal` + `close` ALWAYS yields `active-bytes == 0` and `:ok-zero-leak`.
(defthm strict-subsystem-drop-order-guarantees-zero-leak-close
  (implies (pm-state-p st)
           (let* ((dropped (pm-drop-subsystems-in-order st (mandrill-subsystem-drop-order)))
                  (closed  (pm-close (pm-seal dropped))))
             (and (equal (pm-active-bytes (pm-allocs dropped)) 0)
                  (equal (cdr closed) :ok-zero-leak)
                  (eq (pm-phase (car closed)) :closed-ok))))
  :hints (("Goal"
           :use ((:instance pm-drop-all-mandrill-subsystems-is-nil
                            (allocs (pm-allocs st))))
           :in-theory (disable pm-drop-subsystems-list
                               pm-drop-all-mandrill-subsystems-is-nil
                               mandrill-subsystem-drop-order
                               (:executable-counterpart mandrill-subsystem-drop-order)))))

;; Theorem 4.7: Retaining even a single live byte in ANY subsystem causes
;; `seal` + `close` to fail with `:err-leaked-memory` (never `:ok-zero-leak`).
(defthm unreleased-subsystem-causes-leak-on-close
  (implies (and (pm-state-p st)
                (> (pm-subsystem-bytes sub (pm-allocs st)) 0))
           (let ((closed (pm-close (pm-seal st))))
             (and (equal (cdr closed) :err-leaked-memory)
                  (eq (pm-phase (car closed)) :closed-leak)))))
