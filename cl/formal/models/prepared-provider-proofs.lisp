;;;; cl/formal/models/prepared-provider-proofs.lisp
;;;;
;;;; Domain 16 Inductive Proof Model 3:
;;;; - `ProviderAdmission` drain state machine (`:open -> :stopping -> :drained`)
;;;; - `PreparedProvider` multi-resource atomic reservation,
;;;;   partial-step & worker startup-panic zero-leak rollback, and strict post-order
;;;;   retirement leaving 0 active submissions before provider join
;;;; - Foreign-runtime `PreparedTokioDeadline` rejection (`:unsupported-run-contract`)
;;;;   with 0 timer frame consumption
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

;;; ===========================================================================
;;; Part 1: `ProviderAdmission` Drain State Machine (`:open -> :stopping -> :drained`)
;;; ===========================================================================

(defun adm-phase-p (p)
  (if (member-equal p '(:open :stopping :drained)) t nil))

(defun adm-state-p (st)
  "3-tuple `(list phase active capacity)` with invariant `active <= capacity`,
`phase == :stopping => active > 0`, and `phase == :drained => active == 0`."
  (and (true-listp st)
       (equal (len st) 3)
       (adm-phase-p (nth 0 st))
       (natp (nth 1 st))
       (posp (nth 2 st))
       (<= (nth 1 st) (nth 2 st))
       (implies (eq (nth 0 st) :stopping)
                (> (nth 1 st) 0))
       (implies (eq (nth 0 st) :drained)
                (equal (nth 1 st) 0))))

(defun make-adm-state (phase active capacity)
  (list phase active capacity))

(defun adm-phase    (st) (nth 0 st))
(defun adm-active   (st) (nth 1 st))
(defun adm-capacity (st) (nth 2 st))

(defun adm-admit (st)
  "Model of `ProviderAdmission::admit`."
  (cond
    ((not (eq (adm-phase st) :open))
     (cons st :closed))
    ((>= (adm-active st) (adm-capacity st))
     (cons st :full))
    (t
     (cons (make-adm-state :open (+ (adm-active st) 1) (adm-capacity st))
           :ok))))

(defun adm-release (st)
  "Model of `AdmissionPermit` / driver settlement release."
  (if (equal (adm-active st) 0)
      (cons st :underflow)
    (let* ((next-active (- (adm-active st) 1))
           (next-phase  (if (and (eq (adm-phase st) :stopping)
                                 (equal next-active 0))
                            :drained
                          (adm-phase st))))
      (cons (make-adm-state next-phase next-active (adm-capacity st))
            :ok))))

(defun adm-stop (st)
  "Model of `ProviderAdmission::stop`."
  (if (eq (adm-phase st) :open)
      (if (equal (adm-active st) 0)
          (make-adm-state :drained 0 (adm-capacity st))
        (make-adm-state :stopping (adm-active st) (adm-capacity st)))
    st))

(defun adm-step (st ev)
  (cond
    ((eq ev :admit)   (car (adm-admit st)))
    ((eq ev :release) (car (adm-release st)))
    ((eq ev :stop)    (adm-stop st))
    (t st)))

(defun adm-run-trace (st trace)
  (if (atom trace)
      st
    (adm-run-trace (adm-step st (car trace)) (cdr trace))))

(defun adm-release-n (st n)
  (if (zp n)
      st
    (adm-release-n (car (adm-release st)) (- n 1))))

;;; Part 1 Theorems

;; Theorem 1.1: Arbitrary traces preserve `adm-state-p` (`active <= capacity` and
;; `:drained => active == 0`).
(defthm provider-admission-well-formed-preserved-by-trace
  (implies (adm-state-p st)
           (adm-state-p (adm-run-trace st trace))))

;; Theorem 1.2: Admission succeeds (`:ok`) IFF state is `:open` AND `active < capacity`.
(defthm provider-admission-succeeds-iff-open-and-below-capacity
  (implies (adm-state-p st)
           (and (iff (equal (cdr (adm-admit st)) :ok)
                     (and (eq (adm-phase st) :open)
                          (< (adm-active st) (adm-capacity st))))
                (implies (and (eq (adm-phase st) :open)
                              (< (adm-active st) (adm-capacity st)))
                         (equal (adm-active (car (adm-admit st)))
                                (+ (adm-active st) 1))))))

;; Local inductive helper: stopped invariant persists across any trace.
(local
 (defthm adm-stopped-invariant-over-trace
   (implies (and (adm-state-p st)
                 (or (and (eq (adm-phase st) :stopping) (> (adm-active st) 0))
                     (and (eq (adm-phase st) :drained) (equal (adm-active st) 0))))
            (let ((fin (adm-run-trace st trace)))
              (and (or (eq (adm-phase fin) :stopping)
                       (eq (adm-phase fin) :drained))
                   (iff (eq (adm-phase fin) :drained)
                        (equal (adm-active fin) 0)))))))

;; Theorem 1.3: After `adm-stop`, phase is monotonic (`:stopping` or `:drained`,
;; NEVER returns to `:open`), any subsequent `adm-admit` ALWAYS returns `:closed`
;; leaving state unchanged, AND `:drained` is reached IFF `active == 0`.
(defthm provider-admission-post-stop-monotonic-closed-and-drained-iff-zero
  (implies (adm-state-p st)
           (let* ((stopped (adm-stop st))
                  (fin     (adm-run-trace stopped trace))
                  (admit   (adm-admit fin)))
             (and (or (eq (adm-phase fin) :stopping)
                      (eq (adm-phase fin) :drained))
                  (not (eq (adm-phase fin) :open))
                  (equal admit (cons fin :closed))
                  (iff (eq (adm-phase fin) :drained)
                       (equal (adm-active fin) 0)))))
  :hints (("Goal"
           :use ((:instance adm-stopped-invariant-over-trace
                            (st (adm-stop st)))
                 (:instance provider-admission-well-formed-preserved-by-trace
                            (st (adm-stop st))))
           :in-theory (disable adm-stopped-invariant-over-trace
                               provider-admission-well-formed-preserved-by-trace
                               adm-run-trace))))

;; Theorem 1.4: Releasing all `active` permits after `adm-stop` reaches `:drained`
;; with `active == 0`.
(local
 (defthm adm-release-n-reaches-drained-aux
   (implies (and (adm-state-p st)
                 (or (and (eq (adm-phase st) :stopping) (> (adm-active st) 0))
                     (and (eq (adm-phase st) :drained) (equal (adm-active st) 0)))
                 (equal n (adm-active st)))
            (let ((fin (adm-release-n st n)))
              (and (eq (adm-phase fin) :drained)
                   (equal (adm-active fin) 0))))))

(defthm provider-admission-releasing-all-active-reaches-drained
  (implies (adm-state-p st)
           (let* ((stopped (adm-stop st))
                  (fin     (adm-release-n stopped (adm-active stopped))))
             (and (eq (adm-phase fin) :drained)
                  (equal (adm-active fin) 0))))
  :hints (("Goal"
           :use ((:instance adm-release-n-reaches-drained-aux
                            (st (adm-stop st))
                            (n (adm-active (adm-stop st)))))
           :in-theory (disable adm-release-n-reaches-drained-aux
                               adm-release-n))))

;;; ===========================================================================
;;; Part 2: `PreparedProvider` Multi-Resource Atomic
;;;         Reservation, Startup-Panic Rollback & Post-Order Retirement
;;; ===========================================================================

(defun pp-pool-p (pool)
  "5-tuple of free regional slot/frame counts:
`(list free-queue free-control free-settlement free-diag free-workers)`."
  (and (true-listp pool)
       (equal (len pool) 5)
       (natp (nth 0 pool))
       (natp (nth 1 pool))
       (natp (nth 2 pool))
       (natp (nth 3 pool))
       (natp (nth 4 pool))))

(defun make-pp-pool (fq fc fs fd fw)
  (list fq fc fs fd fw))

(defun pp-free-queue      (pool) (nth 0 pool))
(defun pp-free-control    (pool) (nth 1 pool))
(defun pp-free-settlement (pool) (nth 2 pool))
(defun pp-free-diag       (pool) (nth 3 pool))
(defun pp-free-workers    (pool) (nth 4 pool))

(defun pp-add-workers (pool delta)
  (make-pp-pool (pp-free-queue pool)
                (pp-free-control pool)
                (pp-free-settlement pool)
                (pp-free-diag pool)
                (+ (pp-free-workers pool) delta)))

(defun pp-start-workers (remaining outcomes pool started)
  "Serial worker thread/context startup matching `PreparedProvider::prepare`.
If worker startup runs out of slots, fails, or panics (`:fail`/`:panic`), the
startup guard stops and joins all `started` workers and restores their slots."
  (declare (xargs :measure (nfix remaining)))
  (cond
    ((zp remaining)
     (list :ok pool started))
    ((equal (pp-free-workers pool) 0)
     (list :err :no-worker-slot (pp-add-workers pool started)))
    (t
     (let* ((pool-after-slot (make-pp-pool (pp-free-queue pool)
                                           (pp-free-control pool)
                                           (pp-free-settlement pool)
                                           (pp-free-diag pool)
                                           (- (pp-free-workers pool) 1)))
            (outcome (car outcomes)))
       (if (eq outcome :ok)
           (pp-start-workers (- remaining 1)
                             (cdr outcomes)
                             pool-after-slot
                             (+ started 1))
         ;; Startup failure or panic: join all previously started workers + free current slot.
         (let ((reason (if (eq outcome :panic)
                           :worker-startup-panic
                         :worker-startup-failed)))
           (list :err reason (pp-add-workers pool-after-slot (+ started 1)))))))))

(defun pp-prepare (pool req-q req-c req-s req-d req-w worker-outcomes)
  "5-step atomic multi-resource reservation & serial worker startup:
Step 1: queue/future cells (`req-q`)
Step 2: control/result/cancellation/wake cells (`req-c`)
Step 3: settlement-owner frames (`req-s`)
Step 4: pre-admitted diagnostic event leases (`req-d`)
Step 5: serial worker startup (`req-w` workers with `worker-outcomes`).
On ANY step failure or worker startup panic, rolls back all earlier steps
and returns `(list :err reason restored-pool)`."
  (cond
    ((or (not (pp-pool-p pool))
         (not (natp req-q)) (not (natp req-c))
         (not (natp req-s)) (not (natp req-d)) (not (natp req-w)))
     (list :err :invalid-arg pool))
    ;; Step 1: reserve queue/future cells
    ((< (pp-free-queue pool) req-q)
     (list :err :step1-queue-exhausted pool))
    (t
     (let ((p1 (make-pp-pool (- (pp-free-queue pool) req-q)
                             (pp-free-control pool)
                             (pp-free-settlement pool)
                             (pp-free-diag pool)
                             (pp-free-workers pool))))
       ;; Step 2: reserve control/cancellation/wake cells
       (if (< (pp-free-control p1) req-c)
           (list :err :step2-control-exhausted
                 (make-pp-pool (+ (pp-free-queue p1) req-q)
                               (pp-free-control p1)
                               (pp-free-settlement p1)
                               (pp-free-diag p1)
                               (pp-free-workers p1)))
         (let ((p2 (make-pp-pool (pp-free-queue p1)
                                 (- (pp-free-control p1) req-c)
                                 (pp-free-settlement p1)
                                 (pp-free-diag p1)
                                 (pp-free-workers p1))))
           ;; Step 3: reserve settlement-owner frames
           (if (< (pp-free-settlement p2) req-s)
               (list :err :step3-settlement-exhausted
                     (make-pp-pool (+ (pp-free-queue p2) req-q)
                                   (+ (pp-free-control p2) req-c)
                                   (pp-free-settlement p2)
                                   (pp-free-diag p2)
                                   (pp-free-workers p2)))
             (let ((p3 (make-pp-pool (pp-free-queue p2)
                                     (pp-free-control p2)
                                     (- (pp-free-settlement p2) req-s)
                                     (pp-free-diag p2)
                                     (pp-free-workers p2))))
               ;; Step 4: reserve pre-admitted diagnostic event leases
               (if (< (pp-free-diag p3) req-d)
                   (list :err :step4-diag-exhausted
                         (make-pp-pool (+ (pp-free-queue p3) req-q)
                                       (+ (pp-free-control p3) req-c)
                                       (+ (pp-free-settlement p3) req-s)
                                       (pp-free-diag p3)
                                       (pp-free-workers p3)))
                 (let* ((p4 (make-pp-pool (pp-free-queue p3)
                                          (pp-free-control p3)
                                          (pp-free-settlement p3)
                                          (- (pp-free-diag p3) req-d)
                                          (pp-free-workers p3)))
                        ;; Step 5: serial worker startup
                        (ws (pp-start-workers req-w worker-outcomes p4 0)))
                   (if (eq (nth 0 ws) :ok)
                       (list :ok :prepared (nth 1 ws))
                     ;; Roll back Steps 1..4 on top of Step 5's restored worker slots
                     (let ((p5-rb (nth 2 ws)))
                       (list :err (nth 1 ws)
                             (make-pp-pool (+ (pp-free-queue p5-rb) req-q)
                                           (+ (pp-free-control p5-rb) req-c)
                                           (+ (pp-free-settlement p5-rb) req-s)
                                           (+ (pp-free-diag p5-rb) req-d)
                                           (pp-free-workers p5-rb)))))))))))))))

(local
 (include-book "arithmetic-3/bind-free/top" :dir :system))

(local
 (defthm pp-pool-eta
   (implies (and (true-listp pool)
                 (equal (len pool) 5))
            (equal (list (car pool)
                         (nth 1 pool)
                         (nth 2 pool)
                         (nth 3 pool)
                         (nth 4 pool))
                   pool))
   :hints (("Goal" :expand ((len pool)
                            (len (cdr pool))
                            (len (cddr pool))
                            (len (cdddr pool))
                            (len (cddddr pool))
                            (len (cdr (cddddr pool)))
                            (true-listp pool)
                            (true-listp (cdr pool))
                            (true-listp (cddr pool))
                            (true-listp (cdddr pool))
                            (true-listp (cddddr pool))
                            (true-listp (cdr (cddddr pool))))))))

(local
 (defthm pp-start-workers-rollback-restores-exact-pool
   (implies (and (pp-pool-p pool)
                 (natp remaining)
                 (natp started)
                 (not (equal (car (pp-start-workers remaining outcomes pool started)) :ok)))
            (equal (nth 2 (pp-start-workers remaining outcomes pool started))
                   (pp-add-workers pool started)))))

(local
 (defthm pp-start-workers-ok-exact-conservation
   (implies (and (pp-pool-p pool)
                 (natp remaining)
                 (natp started)
                 (equal (nth 0 (pp-start-workers remaining outcomes pool started)) :ok))
            (let ((p-out (nth 1 (pp-start-workers remaining outcomes pool started))))
              (and (pp-pool-p p-out)
                   (equal (pp-free-queue p-out) (pp-free-queue pool))
                   (equal (pp-free-control p-out) (pp-free-control pool))
                   (equal (pp-free-settlement p-out) (pp-free-settlement pool))
                   (equal (pp-free-diag p-out) (pp-free-diag pool))
                   (equal (+ (pp-free-workers p-out) remaining)
                          (pp-free-workers pool)))))))

;; Theorem 2.1: If ANY reservation step (1..5) fails OR ANY worker startup panics/fails,
;; rollback restores the EXACT pre-prepare free slot/frame counts across all 5 pools (0 leaks!).
(defthm prepared-provider-failure-or-panic-restores-exact-pool
  (implies (and (pp-pool-p pool)
                (natp req-q) (natp req-c) (natp req-s) (natp req-d) (natp req-w)
                (equal (nth 0 (pp-prepare pool req-q req-c req-s req-d req-w worker-outcomes))
                       :err))
           (equal (nth 2 (pp-prepare pool req-q req-c req-s req-d req-w worker-outcomes))
                  pool))
  :hints (("Goal" :in-theory (disable pp-start-workers))))

;; Theorem 2.2: On `:ok`, exact conservation holds across all 5 resource pools.
(defthm prepared-provider-ok-exact-resource-conservation
  (implies (and (pp-pool-p pool)
                (natp req-q) (natp req-c) (natp req-s) (natp req-d) (natp req-w)
                (equal (nth 0 (pp-prepare pool req-q req-c req-s req-d req-w worker-outcomes))
                       :ok))
           (let ((p-out (nth 2 (pp-prepare pool req-q req-c req-s req-d req-w worker-outcomes))))
             (and (equal (+ (pp-free-queue p-out) req-q) (pp-free-queue pool))
                  (equal (+ (pp-free-control p-out) req-c) (pp-free-control pool))
                  (equal (+ (pp-free-settlement p-out) req-s) (pp-free-settlement pool))
                  (equal (+ (pp-free-diag p-out) req-d) (pp-free-diag pool))
                  (equal (+ (pp-free-workers p-out) req-w) (pp-free-workers pool)))))
  :hints (("Goal"
           :use ((:instance pp-start-workers-ok-exact-conservation
                            (remaining req-w)
                            (outcomes worker-outcomes)
                            (pool (make-pp-pool (- (pp-free-queue pool) req-q)
                                                (- (pp-free-control pool) req-c)
                                                (- (pp-free-settlement pool) req-s)
                                                (- (pp-free-diag pool) req-d)
                                                (pp-free-workers pool)))
                            (started 0)))
           :in-theory (disable pp-start-workers
                               pp-start-workers-ok-exact-conservation))))

;;; Post-Order Submission Retirement & Provider Join

(defun pp-sub-p (sub)
  "Active submission ownership tuple:
`(list sub-id future-live-p result-waiter-live-p working-set-d-live-p exec-lease-live-p)`."
  (and (true-listp sub)
       (equal (len sub) 5)
       (posp (nth 0 sub))
       (booleanp (nth 1 sub))
       (booleanp (nth 2 sub))
       (booleanp (nth 3 sub))
       (booleanp (nth 4 sub))))

(defun pp-sub-list-p (xs)
  (if (atom xs)
      (null xs)
    (and (pp-sub-p (car xs))
         (pp-sub-list-p (cdr xs)))))

(defun pp-sub-active-p (sub)
  (or (nth 1 sub) (nth 2 sub) (nth 3 sub) (nth 4 sub)))

(defun pp-count-active-submissions (subs)
  (if (atom subs)
      0
    (+ (if (pp-sub-active-p (car subs)) 1 0)
       (pp-count-active-submissions (cdr subs)))))

(defun pp-retire-future-and-waiter (sub)
  "Post-order Phase 1: destroy future in place, publish result, notify waiter."
  (cons (list (nth 0 sub) nil nil (nth 3 sub) (nth 4 sub)) :ok))

(defun pp-retire-working-set-d (sub)
  "Post-order Phase 2: retire working-set `D` ONLY after future & waiter settled."
  (if (or (nth 1 sub) (nth 2 sub))
      (cons sub :err-post-order-violation)
    (cons (list (nth 0 sub) nil nil nil (nth 4 sub)) :ok)))

(defun pp-retire-exec-lease (sub)
  "Post-order Phase 3: retire worker/execution lease ONLY after working-set `D` retired."
  (if (or (nth 1 sub) (nth 2 sub) (nth 3 sub))
      (cons sub :err-post-order-violation)
    (cons (list (nth 0 sub) nil nil nil nil) :ok)))

(defun pp-retire-submission-post-order (sub)
  "Execute full post-order retirement (Phase 1 -> Phase 2 -> Phase 3)."
  (let* ((s1 (car (pp-retire-future-and-waiter sub)))
         (s2 (car (pp-retire-working-set-d s1)))
         (s3 (car (pp-retire-exec-lease s2))))
    s3))

(defun pp-retire-all-submissions (subs)
  (if (atom subs)
      nil
    (cons (pp-retire-submission-post-order (car subs))
          (pp-retire-all-submissions (cdr subs)))))

(defun pp-provider-join (subs)
  "Model of `PreparedProvider::join`: succeeds cleanly iff 0 active submissions remain."
  (if (equal (pp-count-active-submissions subs) 0)
      :joined-clean
    :err-active-submissions-remaining))

;; Theorem 2.3: Out-of-order retirement (dropping `D` while future/waiter live,
;; or dropping worker/execution lease while `D`/future/waiter live) is ALWAYS rejected.
(defthm prepared-provider-post-order-violations-rejected
  (implies (pp-sub-p sub)
           (and (implies (or (nth 1 sub) (nth 2 sub))
                         (equal (cdr (pp-retire-working-set-d sub))
                                :err-post-order-violation))
                (implies (or (nth 1 sub) (nth 2 sub) (nth 3 sub))
                         (equal (cdr (pp-retire-exec-lease sub))
                                :err-post-order-violation)))))

;; Theorem 2.4: Post-order retirement of all submissions leaves 0 active submissions
;; and guarantees `:joined-clean` on `PreparedProvider::join`.
(defthm prepared-provider-post-order-retirement-leaves-zero-active-before-join
  (implies (pp-sub-list-p subs)
           (let ((retired (pp-retire-all-submissions subs)))
             (and (equal (pp-count-active-submissions retired) 0)
                  (equal (pp-provider-join retired) :joined-clean)))))

;;; ===========================================================================
;;; Part 3: Foreign-Runtime `PreparedTokioDeadline` Rejection
;;; ===========================================================================

(defun ptc-state-p (clock)
  "PreparedTokioClock state `(list clock-owner free-timer-frames active-timers)`."
  (and (true-listp clock)
       (equal (len clock) 3)
       (posp (nth 0 clock))
       (natp (nth 1 clock))
       (true-listp (nth 2 clock))))

(defun make-ptc-state (owner free-frames active-timers)
  (list owner free-frames active-timers))

(defun ptc-clock-owner       (clock) (nth 0 clock))
(defun ptc-free-timer-frames (clock) (nth 1 clock))
(defun ptc-active-timers     (clock) (nth 2 clock))

(defun reserve-sleep-until (clock deadline-owner deadline-instant)
  "Model of `PreparedTokioClock::reserve_sleep_until`:
Validates `clock-owner == deadline-owner` BEFORE touching timer frames;
returns `:unsupported-run-contract` on foreign-runtime deadlines with 0 frames consumed."
  (cond
    ((not (equal (ptc-clock-owner clock) deadline-owner))
     (cons clock :unsupported-run-contract))
    ((equal (ptc-free-timer-frames clock) 0)
     (cons clock :no-slot))
    (t
     (cons (make-ptc-state (ptc-clock-owner clock)
                           (- (ptc-free-timer-frames clock) 1)
                           (cons (list deadline-owner deadline-instant)
                                 (ptc-active-timers clock)))
           :ok))))

;; Theorem 3.1: Foreign-runtime `PreparedTokioDeadline` (`clock-owner != deadline-owner`)
;; ALWAYS returns `:unsupported-run-contract` and NEVER consumes a timer frame.
(defthm foreign-runtime-deadline-rejected-with-zero-frame-consumption
  (implies (and (ptc-state-p clock)
                (not (equal (ptc-clock-owner clock) deadline-owner)))
           (let ((res (reserve-sleep-until clock deadline-owner deadline-instant)))
             (and (equal (cdr res) :unsupported-run-contract)
                  (equal (car res) clock)
                  (equal (ptc-free-timer-frames (car res))
                         (ptc-free-timer-frames clock))
                  (equal (ptc-active-timers (car res))
                         (ptc-active-timers clock))))))

;; Theorem 3.2: Matching-runtime deadline with available timer frame succeeds (`:ok`)
;; and strictly conserves `free-timer-frames + len(active-timers)`.
(defthm matching-runtime-deadline-reserves-and-conserves-frames
  (implies (and (ptc-state-p clock)
                (equal (ptc-clock-owner clock) deadline-owner)
                (posp (ptc-free-timer-frames clock)))
           (let* ((res   (reserve-sleep-until clock deadline-owner deadline-instant))
                  (next  (car res)))
             (and (equal (cdr res) :ok)
                  (equal (ptc-free-timer-frames next)
                         (- (ptc-free-timer-frames clock) 1))
                  (equal (+ (ptc-free-timer-frames next)
                            (len (ptc-active-timers next)))
                         (+ (ptc-free-timer-frames clock)
                            (len (ptc-active-timers clock))))))))

;; Theorem 3.3: Matching-runtime deadline with 0 free timer frames returns `:no-slot`
;; and leaves clock state unchanged.
(defthm matching-runtime-deadline-exhausted-returns-no-slot
  (implies (and (ptc-state-p clock)
                (equal (ptc-clock-owner clock) deadline-owner)
                (equal (ptc-free-timer-frames clock) 0))
           (equal (reserve-sleep-until clock deadline-owner deadline-instant)
                  (cons clock :no-slot))))
