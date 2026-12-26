;;;; cl/formal/models/sync-primitives-proofs.lisp
;;;;
;;;; Domain 17 Inductive Proof Model 1:
;;;; Concurrency, Queue, PubSub, LispCpuPool, SynchronizedRef, Deferred & Latch
;;;; invariants across both Rust `crates/effect` `Prepared*` handles and
;;;; `cl/effect/sync-primitives.lisp` + `cl/effect_rayon/lisp-pool.lisp`:
;;;; 1. `Semaphore` & `PartitionedSemaphore`: FIFO fairness (no overtaking),
;;;;    exact permit conservation (`available + held == initial`), cancel-vs-release
;;;;    zero-leak refund, head-cancel unblocking, and per-key isolation.
;;;; 2. `SynchronizedRef`: mutual exclusion across Effect suspension (no OS mutex
;;;;    held across suspension) + unconditional 5-channel `Exit` permit release.
;;;; 3. Bounded `Queue`, `PubSub`, & `LispCpuPool`: `0 <= count <= capacity`,
;;;;    zero silent drop on cancelled-taker re-offer race, and shutdown waiter wakeup.
;;;; 4. `Deferred` & `Latch`: one-shot idempotence, immutability, & zero lost wakeups.
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "arithmetic-3/bind-free/top" :dir :system)

;;; ===========================================================================
;;; Part 1: `Semaphore` & `PartitionedSemaphore`
;;; ===========================================================================

(defun sem-waiter-p (w)
  "FIFO waiter tuple `(list waiter-id req-permits)`."
  (and (true-listp w)
       (equal (len w) 2)
       (posp (nth 0 w))
       (posp (nth 1 w))))

(defun sem-w-id  (w) (nth 0 w))
(defun sem-w-req (w) (nth 1 w))

(defun sem-waiters-p (ws)
  (if (atom ws)
      (null ws)
    (and (sem-waiter-p (car ws))
         (sem-waiters-p (cdr ws)))))

(defun sem-waiters-sum-req (ws)
  (if (atom ws)
      0
    (+ (sem-w-req (car ws))
       (sem-waiters-sum-req (cdr ws)))))

(defun sem-state-p (st)
  "4-tuple `(list initial available held waiters)` enforcing:
- `initial >= 1`, `available >= 0`, `held >= 0`
- Exact permit conservation: `available + held == initial`
- Strict FIFO fairness: if `waiters` is non-empty, `available < req(head(waiters))`."
  (and (true-listp st)
       (equal (len st) 4)
       (posp (nth 0 st))
       (natp (nth 1 st))
       (natp (nth 2 st))
       (equal (+ (nth 1 st) (nth 2 st)) (nth 0 st))
       (sem-waiters-p (nth 3 st))
       (implies (consp (nth 3 st))
                (< (nth 1 st) (sem-w-req (car (nth 3 st)))))))

(defun make-sem-state (init avail held waiters)
  (list init avail held waiters))

(defun sem-initial   (st) (nth 0 st))
(defun sem-available (st) (nth 1 st))
(defun sem-held      (st) (nth 2 st))
(defun sem-waiters   (st) (nth 3 st))

(defun sem-drain-fifo (init avail held waiters)
  "Model of `sync-primitives.lisp::%semaphore-drain-locked`:
pops as many head FIFO waiters as `avail` satisfies; returns `(list next-state woken-waiters)`."
  (declare (xargs :measure (len waiters)))
  (if (and (consp waiters)
           (>= avail (sem-w-req (car waiters))))
      (let* ((w   (car waiters))
             (req (sem-w-req w))
             (res (sem-drain-fifo init (- avail req) (+ held req) (cdr waiters))))
        (list (nth 0 res)
              (cons w (nth 1 res))))
    (list (make-sem-state init avail held waiters) nil)))

(defun sem-acquire (st id req)
  "Fair FIFO acquire: grants immediately iff `waiters` is empty AND `available >= req`;
otherwise enqueues `(id req)` at the tail of `waiters`."
  (if (not (and (sem-state-p st) (posp id) (posp req)))
      (list :invalid-arg st)
    (let ((init    (sem-initial st))
          (avail   (sem-available st))
          (held    (sem-held st))
          (waiters (sem-waiters st)))
      (if (and (null waiters) (>= avail req))
          (list :acquired (make-sem-state init (- avail req) (+ held req) nil))
        (list :queued (make-sem-state init avail held (append waiters (list (list id req)))))))))

(defun sem-release (st permits)
  "Release `permits` (`1 <= permits <= held`) back to `available` and drain FIFO head waiters.
Returns `(list status next-state woken-list)`."
  (if (not (and (sem-state-p st) (posp permits) (<= permits (sem-held st))))
      (list :invalid-arg st nil)
    (let ((drained (sem-drain-fifo (sem-initial st)
                                   (+ (sem-available st) permits)
                                   (- (sem-held st) permits)
                                   (sem-waiters st))))
      (list :ok (nth 0 drained) (nth 1 drained)))))

(defun sem-refund-woken (st woken cancel-flags)
  "Models `sync-primitives.lisp:204-207`: for each woken waiter, if `resume-once`
reports the waiter was cancelled right as permits were granted (`(car cancel-flags)`),
refund its exact `req` permits immediately via `sem-release` (and recursively handle
any newly woken waiter with remaining `cancel-flags` bounded by `fuel`)."
  (declare (xargs :measure (len woken)))
  (if (atom woken)
      st
    (let* ((w          (car woken))
           (cancelledp (if (consp cancel-flags) (car cancel-flags) nil))
           (rest-flags (if (consp cancel-flags) (cdr cancel-flags) nil)))
      (if cancelledp
          (let ((r (sem-release st (sem-w-req w))))
            (sem-refund-woken (nth 1 r) (cdr woken) rest-flags))
        (sem-refund-woken st (cdr woken) rest-flags)))))

(defun sem-release-with-cancel-race (st permits cancel-flags)
  "Release `permits` and immediately refund every woken waiter whose fiber cancelled on handoff."
  (let ((r (sem-release st permits)))
    (if (not (eq (nth 0 r) :ok))
        st
      (sem-refund-woken (nth 1 r) (nth 2 r) cancel-flags))))

(defun sem-remove-waiter (id ws)
  (cond
    ((atom ws) nil)
    ((equal (sem-w-id (car ws)) id) (sem-remove-waiter id (cdr ws)))
    (t (cons (car ws) (sem-remove-waiter id (cdr ws))))))

(defun sem-cancel-waiter (st id)
  "Cancel queued waiter `id` and drain FIFO head (unblocking smaller queued waiters if head left)."
  (if (not (and (sem-state-p st) (posp id)))
      (list :invalid-arg st nil)
    (let* ((ws1     (sem-remove-waiter id (sem-waiters st)))
           (drained (sem-drain-fifo (sem-initial st)
                                    (sem-available st)
                                    (sem-held st)
                                    ws1)))
      (list :ok (nth 0 drained) (nth 1 drained)))))

(defun sem-step (st ev)
  (let ((tag (car ev)))
    (cond
      ((eq tag :acquire)
       (nth 1 (sem-acquire st (nth 1 ev) (nth 2 ev))))
      ((eq tag :release)
       (nth 1 (sem-release st (nth 1 ev))))
      ((eq tag :release-race)
       (sem-release-with-cancel-race st (nth 1 ev) (nth 2 ev)))
      ((eq tag :cancel-waiter)
       (nth 1 (sem-cancel-waiter st (nth 1 ev))))
      (t st))))

(defun sem-run-trace (st trace)
  (if (atom trace)
      st
    (sem-run-trace (sem-step st (car trace)) (cdr trace))))

;;; Local lemmas for Part 1

(local
 (defthm sp-car-of-append
   (equal (car (append a b))
          (if (consp a) (car a) (car b)))))

(local
 (defthm sp-consp-of-append
   (equal (consp (append a b))
          (or (consp a) (consp b)))))

(local
 (defthm sp-len-of-append
   (equal (len (append a b))
          (+ (len a) (len b)))))

(local
 (defthm sp-true-listp-of-sem-waiters
   (implies (sem-waiters-p ws)
            (true-listp ws))))

(local
 (defthm sem-waiters-p-of-append
   (implies (and (sem-waiters-p a) (sem-waiters-p b))
            (sem-waiters-p (append a b)))))

(local
 (defthm sem-waiters-p-of-remove
   (implies (sem-waiters-p ws)
            (sem-waiters-p (sem-remove-waiter id ws)))))

(local
 (defthm sem-drain-fifo-preserves-invariant-and-accounts-woken
   (implies (and (posp init)
                 (natp avail)
                 (natp held)
                 (equal (+ avail held) init)
                 (sem-waiters-p waiters))
            (let* ((res   (sem-drain-fifo init avail held waiters))
                   (st1   (nth 0 res))
                   (woken (nth 1 res)))
              (and (sem-state-p st1)
                   (equal (sem-initial st1) init)
                   (sem-waiters-p woken)
                   (equal (+ (sem-held st1) (sem-available st1)) init)
                   (equal (sem-held st1)
                          (+ held (sem-waiters-sum-req woken))))))))

(local
 (defthm sem-release-preserves-state-and-sum-req-bound
   (implies (and (sem-state-p st) (posp k) (<= k (sem-held st)))
            (let ((r (sem-release st k)))
              (and (equal (nth 0 r) :ok)
                   (sem-state-p (nth 1 r))
                   (equal (sem-initial (nth 1 r)) (sem-initial st))
                   (sem-waiters-p (nth 2 r))
                   (<= (sem-waiters-sum-req (nth 2 r)) (sem-held (nth 1 r))))))
   :hints (("Goal"
            :use ((:instance sem-drain-fifo-preserves-invariant-and-accounts-woken
                             (init (sem-initial st))
                             (avail (+ (sem-available st) k))
                             (held (- (sem-held st) k))
                             (waiters (sem-waiters st))))
            :in-theory (disable sem-drain-fifo
                                sem-drain-fifo-preserves-invariant-and-accounts-woken)))))

(local
 (defthm sem-release-always-preserves-state-and-init
   (implies (sem-state-p st)
            (and (sem-state-p (nth 1 (sem-release st k)))
                 (equal (sem-initial (nth 1 (sem-release st k)))
                        (sem-initial st))
                 (sem-waiters-p (nth 2 (sem-release st k)))))
   :hints (("Goal"
            :use ((:instance sem-release-preserves-state-and-sum-req-bound))
            :in-theory (disable sem-release-preserves-state-and-sum-req-bound
                                sem-drain-fifo)))))

(local
 (defthm sem-refund-woken-preserves-state-and-init
   (implies (and (sem-state-p st)
                 (sem-waiters-p woken))
            (let ((fin (sem-refund-woken st woken cancel-flags)))
              (and (sem-state-p fin)
                   (equal (sem-initial fin) (sem-initial st)))))
   :hints (("Goal" :in-theory (disable sem-release sem-state-p sem-initial)))))

(local
 (defthm sem-acquire-preserves-state
   (implies (sem-state-p st)
            (and (sem-state-p (nth 1 (sem-acquire st id req)))
                 (equal (sem-initial (nth 1 (sem-acquire st id req)))
                        (sem-initial st))))))

(local
 (defthm sem-cancel-waiter-preserves-state
   (implies (sem-state-p st)
            (and (sem-state-p (nth 1 (sem-cancel-waiter st id)))
                 (equal (sem-initial (nth 1 (sem-cancel-waiter st id)))
                        (sem-initial st))))
   :hints (("Goal"
            :use ((:instance sem-drain-fifo-preserves-invariant-and-accounts-woken
                             (init (sem-initial st))
                             (avail (sem-available st))
                             (held (sem-held st))
                             (waiters (sem-remove-waiter id (sem-waiters st)))))
            :in-theory (disable sem-drain-fifo
                                sem-drain-fifo-preserves-invariant-and-accounts-woken)))))

(local
 (defthm sem-release-with-cancel-race-preserves-state
   (implies (sem-state-p st)
            (and (sem-state-p (sem-release-with-cancel-race st permits cancel-flags))
                 (equal (sem-initial (sem-release-with-cancel-race st permits cancel-flags))
                        (sem-initial st))))
   :hints (("Goal" :in-theory (disable sem-release sem-refund-woken sem-state-p sem-initial)))))

(local
 (defthm sem-step-preserves-state
   (implies (sem-state-p st)
            (and (sem-state-p (sem-step st ev))
                 (equal (sem-initial (sem-step st ev))
                        (sem-initial st))))
   :hints (("Goal" :in-theory (disable sem-acquire sem-release
                                       sem-release-with-cancel-race
                                       sem-cancel-waiter
                                       sem-state-p sem-initial)))))

;;; Part 1 Theorems (Semaphore & PartitionedSemaphore)

;; Theorem 1.1: Strict FIFO fairness — whenever waiters are queued, a newcomer
;; NEVER overtakes the head waiter (even when `req <= available`), and always queues at tail.
(defthm semaphore-fifo-no-overtake
  (implies (and (sem-state-p st)
                (posp id)
                (posp req)
                (consp (sem-waiters st)))
           (let ((res (sem-acquire st id req)))
             (and (equal (nth 0 res) :queued)
                  (equal (sem-available (nth 1 res)) (sem-available st))
                  (equal (sem-held (nth 1 res)) (sem-held st))
                  (equal (car (sem-waiters (nth 1 res))) (car (sem-waiters st)))))))

(local
 (defthm sem-remove-head-exposes-second
   (implies (and (equal ws (cons w1 (cons w2 rest)))
                 (not (equal (sem-w-id w1) (sem-w-id w2))))
            (equal (sem-remove-waiter (sem-w-id w1) ws)
                   (cons w2 (sem-remove-waiter (sem-w-id w1) rest))))))

;; Theorem 1.2: Head-cancel unblocking — when head waiter `w1` is blocked
;; (`req(w1) > available`) and distinct second waiter `w2` fits (`req(w2) <= available`),
;; cancelling `w1` immediately unblocks and grants `w2` while conserving `avail + held == init`.
(defthm semaphore-head-cancel-unblocks-second-waiter
  (implies (and (sem-state-p st)
                (equal (sem-waiters st) (cons w1 (cons w2 rest)))
                (not (equal (sem-w-id w1) (sem-w-id w2)))
                (<= (sem-w-req w2) (sem-available st)))
           (let* ((res   (sem-cancel-waiter st (sem-w-id w1)))
                  (st1   (nth 1 res))
                  (woken (nth 2 res)))
             (and (equal (nth 0 res) :ok)
                  (sem-state-p st1)
                  (equal (car woken) w2)
                  (equal (+ (sem-available st1) (sem-held st1))
                         (sem-initial st)))))
  :hints (("Goal"
           :use ((:instance sem-cancel-waiter-preserves-state (id (sem-w-id w1))))
           :in-theory (disable sem-cancel-waiter-preserves-state))))

;; Theorem 1.3: Cancel-vs-release zero-leak — for ANY combination of waiters cancelled
;; right at handoff during `sem-release-with-cancel-race`, exact permit conservation
;; `available + held == initial` holds with ZERO leaked permits!
(defthm semaphore-cancel-vs-release-zero-leak
  (implies (and (sem-state-p st)
                (posp permits)
                (<= permits (sem-held st)))
           (let ((st1 (sem-release-with-cancel-race st permits cancel-flags)))
             (and (sem-state-p st1)
                  (equal (sem-initial st1) (sem-initial st))
                  (equal (+ (sem-available st1) (sem-held st1))
                         (sem-initial st)))))
  :hints (("Goal"
           :use ((:instance sem-release-with-cancel-race-preserves-state))
           :in-theory (disable sem-release-with-cancel-race
                               sem-release-with-cancel-race-preserves-state))))

;; Theorem 1.4: Arbitrary trace induction — ANY trace of acquire, release,
;; cancel-vs-release races, and waiter cancellations preserves permit conservation
;; (`available + held == initial`) and FIFO fairness.
(local
 (defthm sem-run-trace-preserves-state-and-init
   (implies (sem-state-p st)
            (and (sem-state-p (sem-run-trace st trace))
                 (equal (sem-initial (sem-run-trace st trace))
                        (sem-initial st))))
   :hints (("Goal" :in-theory (disable sem-step sem-state-p sem-initial)))))

(defthm semaphore-trace-preserves-conservation-and-fifo
  (implies (sem-state-p st)
           (let ((fin (sem-run-trace st trace)))
             (and (sem-state-p fin)
                  (equal (sem-initial fin) (sem-initial st))
                  (equal (+ (sem-available fin) (sem-held fin))
                         (sem-initial st)))))
  :hints (("Goal"
           :use ((:instance sem-run-trace-preserves-state-and-init))
           :in-theory (disable sem-run-trace
                               sem-run-trace-preserves-state-and-init))))

;;; PartitionedSemaphore

(defun psem-table-p (tbl ppk)
  (if (atom tbl)
      (null tbl)
    (and (consp (car tbl))
         (sem-state-p (cdar tbl))
         (equal (sem-initial (cdar tbl)) ppk)
         (psem-table-p (cdr tbl) ppk))))

(defun psem-state-p (ps)
  (and (true-listp ps)
       (equal (len ps) 2)
       (posp (nth 0 ps))
       (psem-table-p (nth 1 ps) (nth 0 ps))))

(defun psem-get (key tbl ppk)
  (cond
    ((atom tbl) (make-sem-state ppk ppk 0 nil))
    ((equal (caar tbl) key) (cdar tbl))
    (t (psem-get key (cdr tbl) ppk))))

(defun psem-put (key sem tbl)
  (cond
    ((atom tbl) (list (cons key sem)))
    ((equal (caar tbl) key) (cons (cons key sem) (cdr tbl)))
    (t (cons (car tbl) (psem-put key sem (cdr tbl))))))

(defun psem-step (ps key ev)
  (let* ((ppk (nth 0 ps))
         (tbl (nth 1 ps))
         (cur (psem-get key tbl ppk))
         (nxt (sem-step cur ev)))
    (list ppk (psem-put key nxt tbl))))

(defun psem-run-trace (ps trace)
  (if (atom trace)
      ps
    (psem-run-trace (psem-step ps (caar trace) (cdar trace)) (cdr trace))))

(local
 (defthm psem-get-is-sem-state
   (implies (and (posp ppk) (psem-table-p tbl ppk))
            (and (sem-state-p (psem-get key tbl ppk))
                 (equal (sem-initial (psem-get key tbl ppk)) ppk)))))

(local
 (defthm psem-put-preserves-table
   (implies (and (posp ppk) (psem-table-p tbl ppk)
                 (sem-state-p sem) (equal (sem-initial sem) ppk))
            (psem-table-p (psem-put key sem tbl) ppk))))

(local
 (defthm psem-get-of-put-other
   (implies (not (equal k1 k2))
            (equal (psem-get k1 (psem-put k2 sem tbl) ppk)
                   (psem-get k1 tbl ppk)))))

(local
 (defthm psem-step-preserves-state
   (implies (psem-state-p ps)
            (and (psem-state-p (psem-step ps key ev))
                 (equal (nth 0 (psem-step ps key ev)) (nth 0 ps))))
   :hints (("Goal" :in-theory (disable sem-step sem-state-p sem-initial)))))

(local
 (defthm psem-run-trace-preserves-state
   (implies (psem-state-p ps)
            (and (psem-state-p (psem-run-trace ps trace))
                 (equal (nth 0 (psem-run-trace ps trace)) (nth 0 ps))))
   :hints (("Goal" :in-theory (disable psem-step psem-state-p)))))

;; Theorem 1.5: PartitionedSemaphore preserves per-key permit conservation and FIFO
;; across ANY trace of keyed operations, AND strictly isolates distinct keys.
(defthm partitioned-semaphore-trace-conservation-and-key-isolation
  (implies (psem-state-p ps)
           (let ((fin (psem-run-trace ps trace)))
             (and (psem-state-p fin)
                  (equal (nth 0 fin) (nth 0 ps))
                  (let ((s (psem-get k (nth 1 fin) (nth 0 fin))))
                    (and (sem-state-p s)
                         (equal (+ (sem-available s) (sem-held s))
                                (nth 0 ps)))))))
  :hints (("Goal"
           :use ((:instance psem-run-trace-preserves-state)
                 (:instance psem-get-is-sem-state
                            (key k)
                            (tbl (nth 1 (psem-run-trace ps trace)))
                            (ppk (nth 0 (psem-run-trace ps trace)))))
           :in-theory (disable psem-run-trace psem-run-trace-preserves-state
                               psem-get-is-sem-state psem-get))))

(defthm partitioned-semaphore-key-isolation
  (implies (and (psem-state-p ps)
                (not (equal k1 k2)))
           (let ((nxt (psem-step ps k2 ev)))
             (equal (psem-get k1 (nth 1 nxt) (nth 0 nxt))
                    (psem-get k1 (nth 1 ps) (nth 0 ps)))))
  :hints (("Goal" :in-theory (disable sem-step))))

;;; ===========================================================================
;;; Part 2: `SynchronizedRef` (1-Permit Semaphore + 5-Channel `Exit` Release)
;;; ===========================================================================

(defun exit-channel-p (ch)
  "All 5 `crates/effect::Exit` channels."
  (if (member-equal ch '(:success :fail :die :interrupted :finalization-failed)) t nil))

(defun sref-waiters-unit-p (ws)
  (if (atom ws)
      (null ws)
    (and (sem-waiter-p (car ws))
         (equal (sem-w-req (car ws)) 1)
         (sref-waiters-unit-p (cdr ws)))))

(defun sref-state-p (sr)
  "4-tuple `(list val sem holder suspended-p)` where `sem` is a 1-permit FIFO semaphore:
- `sem-initial == 1`, `available + held == 1`
- `holder` is NIL iff `held == 0`, POSP iff `held == 1`
- `suspended-p` can be T only when `held == 1` (Effect suspended while holding logical permit,
  NEVER holding an OS mutex across suspension)."
  (and (true-listp sr)
       (equal (len sr) 4)
       (sem-state-p (nth 1 sr))
       (equal (sem-initial (nth 1 sr)) 1)
       (sref-waiters-unit-p (sem-waiters (nth 1 sr)))
       (if (equal (sem-held (nth 1 sr)) 0)
           (and (null (nth 2 sr))
                (null (nth 3 sr)))
         (and (posp (nth 2 sr))
              (booleanp (nth 3 sr))))))

(defun sref-val         (sr) (nth 0 sr))
(defun sref-sem         (sr) (nth 1 sr))
(defun sref-holder      (sr) (nth 2 sr))
(defun sref-suspended-p (sr) (nth 3 sr))

(defun sref-enter (sr fiber-id)
  "Acquire the 1-permit semaphore for `fiber-id` to run an effectful critical section."
  (if (not (and (sref-state-p sr) (posp fiber-id)))
      (list :invalid-arg sr)
    (let* ((acq  (sem-acquire (sref-sem sr) fiber-id 1))
           (kind (nth 0 acq))
           (sem1 (nth 1 acq)))
      (if (eq kind :acquired)
          (list :entered (list (sref-val sr) sem1 fiber-id nil))
        (list :queued (list (sref-val sr) sem1 (sref-holder sr) (sref-suspended-p sr)))))))

(defun sref-suspend (sr)
  "Current holder suspends at an async Effect yield point while retaining the logical permit."
  (if (and (sref-state-p sr) (posp (sref-holder sr)))
      (list (sref-val sr) (sref-sem sr) (sref-holder sr) t)
    sr))

(defun sref-exit (sr exit-ch new-val)
  "Uninterruptible bracket finalizer on ANY of the 5 `Exit` channels:
- Commits `new-val` ONLY on `:success`; preserves old `val` on `:fail`/`:die`/`:interrupted`/`:finalization-failed`.
- Unconditionally releases the 1 permit on `sem` and promotes next FIFO waiter (if any)."
  (if (not (and (sref-state-p sr)
                (posp (sref-holder sr))
                (exit-channel-p exit-ch)))
      sr
    (let* ((val1  (if (eq exit-ch :success) new-val (sref-val sr)))
           (rel   (sem-release (sref-sem sr) 1))
           (sem1  (nth 1 rel))
           (woken (nth 2 rel))
           (next-holder (if (consp woken) (sem-w-id (car woken)) nil)))
      (list val1 sem1 next-holder nil))))

(defun sref-step (sr ev)
  (let ((tag (car ev)))
    (cond
      ((eq tag :enter)   (nth 1 (sref-enter sr (nth 1 ev))))
      ((eq tag :suspend) (sref-suspend sr))
      ((eq tag :exit)    (sref-exit sr (nth 1 ev) (nth 2 ev)))
      (t sr))))

(defun sref-run-trace (sr trace)
  (if (atom trace)
      sr
    (sref-run-trace (sref-step sr (car trace)) (cdr trace))))

(local
 (defthm sref-waiters-unit-append
   (implies (and (sref-waiters-unit-p a) (sref-waiters-unit-p b))
            (sref-waiters-unit-p (append a b)))))

(local
 (defthm sref-drain-unit-release
   (implies (sref-waiters-unit-p ws)
            (equal (sem-drain-fifo 1 1 0 ws)
                   (if (null ws)
                       (list (make-sem-state 1 1 0 nil) nil)
                     (list (make-sem-state 1 0 1 (cdr ws)) (list (car ws))))))
   :hints (("Goal" :expand ((sem-drain-fifo 1 1 0 ws)
                            (sem-drain-fifo 1 0 1 (cdr ws)))))))

(local
 (defthm sref-enter-preserves-state
   (implies (sref-state-p sr)
            (sref-state-p (nth 1 (sref-enter sr fiber-id))))))

(local
 (defthm sref-suspend-preserves-state
   (implies (sref-state-p sr)
            (sref-state-p (sref-suspend sr)))))

;; Theorem 2.1: Mutual exclusion across Effect suspension — while `holder` is suspended,
;; a second concurrent fiber `f2` NEVER enters the critical section or mutates `val`.
(defthm syncref-mutual-exclusion-across-suspension
  (implies (and (sref-state-p sr)
                (posp (sref-holder sr))
                (posp f2))
           (let* ((susp (sref-suspend sr))
                  (res  (sref-enter susp f2)))
             (and (equal (sref-suspended-p susp) t)
                  (equal (nth 0 res) :queued)
                  (equal (sref-holder (nth 1 res)) (sref-holder sr))
                  (equal (sref-val (nth 1 res)) (sref-val sr))
                  (equal (sem-held (sref-sem (nth 1 res))) 1)
                  (equal (sem-available (sref-sem (nth 1 res))) 0)))))

;; Theorem 2.2: 5-channel `Exit` release soundness — on ALL 5 Exit channels
;; (`:success`, `:fail`, `:die`, `:interrupted`, `:finalization-failed`), the permit
;; is ALWAYS released (leaving `available == 1` with no waiters OR waking the exact
;; head FIFO waiter as the new holder), and non-`:success` exits NEVER corrupt `val`.
(defthm syncref-five-channel-exit-always-releases-permit
  (implies (and (sref-state-p sr)
                (posp (sref-holder sr))
                (exit-channel-p ch))
           (let ((nxt (sref-exit sr ch new-val)))
             (and (sref-state-p nxt)
                  (equal (sref-suspended-p nxt) nil)
                  (equal (sref-val nxt) (if (eq ch :success) new-val (sref-val sr)))
                  (if (null (sem-waiters (sref-sem sr)))
                      (and (equal (sem-available (sref-sem nxt)) 1)
                           (equal (sem-held (sref-sem nxt)) 0)
                           (null (sref-holder nxt)))
                    (and (equal (sem-available (sref-sem nxt)) 0)
                         (equal (sem-held (sref-sem nxt)) 1)
                         (equal (sref-holder nxt)
                                (sem-w-id (car (sem-waiters (sref-sem sr)))))))))))

;; Theorem 2.3: Arbitrary trace preserves SynchronizedRef mutual exclusion (`held <= 1`, `avail + held == 1`).
(local
 (defthm sref-exit-preserves-state
   (implies (sref-state-p sr)
            (sref-state-p (sref-exit sr ch new-val)))))

(local
 (defthm sref-step-preserves-state
   (implies (sref-state-p sr)
            (sref-state-p (sref-step sr ev)))
   :hints (("Goal" :in-theory (disable sref-enter sref-suspend sref-exit sref-state-p)))))

(local
 (defthm sref-run-trace-preserves-state
   (implies (sref-state-p sr)
            (sref-state-p (sref-run-trace sr trace)))
   :hints (("Goal" :in-theory (disable sref-step sref-state-p)))))

(defthm syncref-trace-preserves-mutual-exclusion
  (implies (sref-state-p sr)
           (let ((fin (sref-run-trace sr trace)))
             (and (sref-state-p fin)
                  (<= (sem-held (sref-sem fin)) 1)
                  (equal (+ (sem-available (sref-sem fin))
                            (sem-held (sref-sem fin)))
                         1))))
  :hints (("Goal"
           :use ((:instance sref-run-trace-preserves-state))
           :in-theory (disable sref-run-trace sref-run-trace-preserves-state))))

;;; ===========================================================================
;;; Part 3: Bounded `Queue`, `PubSub`, & `LispCpuPool`
;;; ===========================================================================

(defun q-state-p (q)
  "5-tuple `(list capacity items offer-waiters take-waiters shutdown-p)` enforcing:
- `capacity >= 1`, `0 <= len(items) <= capacity`
- `len(items) > 0 => take-waiters == nil`
- `len(items) < capacity => offer-waiters == nil`
- `shutdown-p => offer-waiters == nil AND take-waiters == nil`."
  (and (true-listp q)
       (equal (len q) 5)
       (posp (nth 0 q))
       (true-listp (nth 1 q))
       (<= (len (nth 1 q)) (nth 0 q))
       (true-listp (nth 2 q))
       (true-listp (nth 3 q))
       (booleanp (nth 4 q))
       (implies (> (len (nth 1 q)) 0) (null (nth 3 q)))
       (implies (< (len (nth 1 q)) (nth 0 q)) (null (nth 2 q)))
       (implies (nth 4 q) (and (null (nth 2 q)) (null (nth 3 q))))))

(defun make-q-state (cap items ow tw shutp)
  (list cap items ow tw shutp))

(defun q-cap        (q) (nth 0 q))
(defun q-items      (q) (nth 1 q))
(defun q-offer-w    (q) (nth 2 q))
(defun q-take-w     (q) (nth 3 q))
(defun q-shutdown-p (q) (nth 4 q))

(defun q-try-offer (q item)
  "Non-blocking offer returning `(list accepted-p next-q delivered-count)`."
  (cond
    ((not (q-state-p q))
     (list nil q 0))
    ((q-shutdown-p q)
     (list nil q 0))
    ((consp (q-take-w q))
     (list t (make-q-state (q-cap q) (q-items q) (q-offer-w q) (cdr (q-take-w q)) nil) 1))
    ((< (len (q-items q)) (q-cap q))
     (list t (make-q-state (q-cap q) (append (q-items q) (list item)) (q-offer-w q) nil nil) 0))
    (t
     (list nil q 0))))

(defun q-offer-reoffer-loop (q item cancel-flags)
  "Exact model of `sync-primitives.lisp:322-324`: when `offer` hands off to a waiting
taker whose `resume-once` fails (cancelled right before handoff), it re-offers `item`
until either a live taker receives it (`delivered = 1`) or it is buffered in `items`.
Returns `(list accepted-p next-q delivered-count)`."
  (declare (xargs :measure (len (q-take-w q))))
  (cond
    ((not (q-state-p q))
     (list nil q 0))
    ((q-shutdown-p q)
     (list nil q 0))
    ((consp (q-take-w q))
     (let* ((q1         (make-q-state (q-cap q) (q-items q) (q-offer-w q) (cdr (q-take-w q)) nil))
            (cancelledp (if (consp cancel-flags) (car cancel-flags) nil))
            (rest-flags (if (consp cancel-flags) (cdr cancel-flags) nil)))
       (if cancelledp
           (q-offer-reoffer-loop q1 item rest-flags)
         (list t q1 1))))
    ((< (len (q-items q)) (q-cap q))
     (list t (make-q-state (q-cap q) (append (q-items q) (list item)) (q-offer-w q) nil nil) 0))
    (t
     (list nil q 0))))

(defun q-offer-wait (q waiter-item)
  "Suspendable offer: accepts immediately if taker or space exists; queues waiter if full."
  (cond
    ((not (q-state-p q)) (list nil q))
    ((q-shutdown-p q)    (list nil q))
    ((consp (q-take-w q))
     (list t (make-q-state (q-cap q) (q-items q) (q-offer-w q) (cdr (q-take-w q)) nil)))
    ((< (len (q-items q)) (q-cap q))
     (list t (make-q-state (q-cap q) (append (q-items q) (list waiter-item)) (q-offer-w q) nil nil)))
    (t
     (list :queued (make-q-state (q-cap q) (q-items q)
                                 (append (q-offer-w q) (list waiter-item))
                                 nil nil)))))

(defun q-take-wait (q taker-id)
  "Suspendable take: pops item (and promotes waiting offerer if any), returns `:closed` if
empty+shutdown, or queues `taker-id` if empty+open."
  (cond
    ((not (q-state-p q)) (list :invalid q))
    ((consp (q-items q))
     (let ((rem-items (cdr (q-items q))))
       (if (and (not (q-shutdown-p q)) (consp (q-offer-w q)))
           (list :ok
                 (make-q-state (q-cap q)
                               (append rem-items (list (car (q-offer-w q))))
                               (cdr (q-offer-w q))
                               nil
                               nil))
         (list :ok (make-q-state (q-cap q) rem-items (q-offer-w q) nil (q-shutdown-p q))))))
    ((q-shutdown-p q)
     (list :closed q))
    (t
     (list :queued (make-q-state (q-cap q) nil nil
                                 (append (q-take-w q) (list taker-id))
                                 nil)))))

(defun q-shutdown (q)
  "Model of `sync-primitives.lisp::queue-shutdown`: sets `shutdown-p = t`, wakes ALL
queued offer-waiters and take-waiters, and clears both waiter queues.
Returns `(list next-q woken-offerers woken-takers)`."
  (if (or (not (q-state-p q)) (q-shutdown-p q))
      (list q nil nil)
    (list (make-q-state (q-cap q) (q-items q) nil nil t)
          (q-offer-w q)
          (q-take-w q))))

(defun q-step (q ev)
  (let ((tag (car ev)))
    (cond
      ((eq tag :try-offer)    (nth 1 (q-try-offer q (nth 1 ev))))
      ((eq tag :reoffer-race) (nth 1 (q-offer-reoffer-loop q (nth 1 ev) (nth 2 ev))))
      ((eq tag :offer-wait)   (nth 1 (q-offer-wait q (nth 1 ev))))
      ((eq tag :take-wait)    (nth 1 (q-take-wait q (nth 1 ev))))
      ((eq tag :shutdown)     (nth 0 (q-shutdown q)))
      (t q))))

(defun q-run-trace (q trace)
  (if (atom trace)
      q
    (q-run-trace (q-step q (car trace)) (cdr trace))))

(local
 (defthm q-reoffer-loop-preserves-state
   (implies (q-state-p q)
            (and (q-state-p (nth 1 (q-offer-reoffer-loop q item cancel-flags)))
                 (equal (q-cap (nth 1 (q-offer-reoffer-loop q item cancel-flags)))
                        (q-cap q))))))

;; Theorem 3.1: Zero silent drop on cancelled-taker re-offer race —
;; whenever an open queue has waiting takers (`take-w != nil`), offering `item`
;; across ANY arbitrary sequence of cancelled takers (`cancel-flags`) ALWAYS accepts
;; and conserves `delivered + (len(items') - len(items)) == 1` (0 silent drops!).
(defthm queue-cancelled-taker-reoffer-zero-silent-drop
  (implies (and (q-state-p q)
                (not (q-shutdown-p q))
                (or (consp (q-take-w q))
                    (< (len (q-items q)) (q-cap q))))
           (let* ((res       (q-offer-reoffer-loop q item cancel-flags))
                  (accepted  (nth 0 res))
                  (q1        (nth 1 res))
                  (delivered (nth 2 res)))
             (and (equal accepted t)
                  (q-state-p q1)
                  (equal (+ delivered (- (len (q-items q1)) (len (q-items q))))
                         1)))))

(local
 (defthm q-try-offer-preserves-state
   (implies (q-state-p q)
            (and (q-state-p (nth 1 (q-try-offer q item)))
                 (equal (q-cap (nth 1 (q-try-offer q item))) (q-cap q))
                 (implies (q-shutdown-p q)
                          (equal (nth 1 (q-try-offer q item)) q))))))

(local
 (defthm q-offer-wait-preserves-state
   (implies (q-state-p q)
            (and (q-state-p (nth 1 (q-offer-wait q item)))
                 (equal (q-cap (nth 1 (q-offer-wait q item))) (q-cap q))
                 (implies (q-shutdown-p q)
                          (equal (nth 1 (q-offer-wait q item)) q))))))

(local
 (defthm q-take-wait-preserves-state
   (implies (q-state-p q)
            (and (q-state-p (nth 1 (q-take-wait q tid)))
                 (equal (q-cap (nth 1 (q-take-wait q tid))) (q-cap q))
                 (implies (q-shutdown-p q)
                          (q-shutdown-p (nth 1 (q-take-wait q tid))))))))

(local
 (defthm q-shutdown-preserves-state
   (implies (q-state-p q)
            (and (q-state-p (car (q-shutdown q)))
                 (equal (q-cap (car (q-shutdown q))) (q-cap q))
                 (q-shutdown-p (car (q-shutdown q)))))))

(local
 (defthm q-reoffer-loop-when-shutdown
   (implies (and (q-state-p q) (q-shutdown-p q))
            (equal (nth 1 (q-offer-reoffer-loop q item cancel-flags)) q))))

(local
 (defthm q-step-preserves-state
   (implies (q-state-p q)
            (and (q-state-p (q-step q ev))
                 (equal (q-cap (q-step q ev)) (q-cap q))
                 (implies (q-shutdown-p q)
                          (q-shutdown-p (q-step q ev)))))
   :hints (("Goal" :in-theory (disable q-try-offer q-offer-reoffer-loop
                                       q-offer-wait q-take-wait q-shutdown
                                       q-state-p q-cap q-shutdown-p)))))

(local
 (defthm q-run-trace-preserves-state
   (implies (q-state-p q)
            (and (q-state-p (q-run-trace q trace))
                 (equal (q-cap (q-run-trace q trace)) (q-cap q))
                 (implies (q-shutdown-p q)
                          (q-shutdown-p (q-run-trace q trace)))))
   :hints (("Goal" :in-theory (disable q-step q-state-p q-cap q-shutdown-p)))))

;; Theorem 3.2: Bounded Queue capacity invariant `0 <= count <= capacity` holds
;; inductively across ANY trace of offer/take/reoffer-race/shutdown operations.
(defthm queue-trace-preserves-capacity-bounds
  (implies (q-state-p q)
           (let ((fin (q-run-trace q trace)))
             (and (q-state-p fin)
                  (equal (q-cap fin) (q-cap q))
                  (<= 0 (len (q-items fin)))
                  (<= (len (q-items fin)) (q-cap q)))))
  :hints (("Goal"
           :use ((:instance q-run-trace-preserves-state))
           :in-theory (disable q-run-trace q-run-trace-preserves-state))))

(local
 (defthm q-shutdown-sticky-over-trace
   (implies (and (q-state-p q) (q-shutdown-p q))
            (let ((fin (q-run-trace q trace)))
              (and (q-state-p fin)
                   (equal (q-shutdown-p fin) t)
                   (null (q-offer-w fin))
                   (null (q-take-w fin)))))
   :hints (("Goal"
            :use ((:instance q-run-trace-preserves-state))
            :in-theory (disable q-run-trace q-run-trace-preserves-state)))))

;; Theorem 3.3: Shutdown wakes 100% of queued offerers and takers, empties both waiter
;; lists, remains permanently shutdown across any subsequent trace, and rejects all future offers.
(defthm queue-shutdown-wakes-all-waiters-and-is-monotonic
  (implies (and (q-state-p q) (not (q-shutdown-p q)))
           (let* ((sh   (q-shutdown q))
                  (q1   (nth 0 sh))
                  (wo   (nth 1 sh))
                  (wt   (nth 2 sh))
                  (fin  (q-run-trace q1 trace))
                  (off  (q-try-offer fin item)))
             (and (equal wo (q-offer-w q))
                  (equal wt (q-take-w q))
                  (equal (q-shutdown-p q1) t)
                  (null (q-offer-w q1))
                  (null (q-take-w q1))
                  (equal (q-shutdown-p fin) t)
                  (equal (nth 0 off) nil)
                  (equal (nth 1 off) fin))))
  :hints (("Goal"
           :use ((:instance q-shutdown-sticky-over-trace (q (nth 0 (q-shutdown q)))))
           :in-theory (disable q-shutdown-sticky-over-trace q-run-trace))))

;;; PubSub (Fan-out over Bounded Subscriber Queues)

(defun ps-subs-p (subs cap)
  (if (atom subs)
      (null subs)
    (and (q-state-p (car subs))
         (equal (q-cap (car subs)) cap)
         (ps-subs-p (cdr subs) cap))))

(defun ps-publish-all (subs item)
  (if (atom subs)
      nil
    (cons (nth 1 (q-try-offer (car subs) item))
          (ps-publish-all (cdr subs) item))))

(defun ps-shutdown-all (subs)
  (if (atom subs)
      nil
    (cons (nth 0 (q-shutdown (car subs)))
          (ps-shutdown-all (cdr subs)))))

(defun ps-all-shutdown-p (subs)
  (if (atom subs)
      t
    (and (q-shutdown-p (car subs))
         (null (q-offer-w (car subs)))
         (null (q-take-w (car subs)))
         (ps-all-shutdown-p (cdr subs)))))

;; Theorem 3.4: PubSub fan-out publish preserves `0 <= count <= sub-capacity` across
;; every subscriber queue, and `ps-shutdown-all` shuts down & clears waiters on 100% of subscribers.
(defthm pubsub-publish-preserves-all-subscriber-bounds
  (implies (and (posp cap) (ps-subs-p subs cap))
           (ps-subs-p (ps-publish-all subs item) cap)))

(defthm pubsub-shutdown-closes-every-subscriber-queue
  (implies (and (posp cap) (ps-subs-p subs cap))
           (let ((closed (ps-shutdown-all subs)))
             (and (ps-subs-p closed cap)
                  (ps-all-shutdown-p closed)))))

;;; LispCpuPool (`cl/effect_rayon/lisp-pool.lisp`)

(defun lcp-state-p (p)
  "6-tuple `(list worker-count q-cap job-count waiter-count active-workers closed-p)`."
  (and (true-listp p)
       (equal (len p) 6)
       (posp (nth 0 p))
       (posp (nth 1 p))
       (natp (nth 2 p))
       (<= (nth 2 p) (nth 1 p))
       (natp (nth 3 p))
       (natp (nth 4 p))
       (<= (nth 4 p) (nth 0 p))
       (booleanp (nth 5 p))
       (implies (nth 5 p) (equal (nth 3 p) 0))))

(defun lcp-step (p ev)
  (let ((wc (nth 0 p)) (qc (nth 1 p)) (jc (nth 2 p))
        (wt (nth 3 p)) (aw (nth 4 p)) (cl (nth 5 p)))
    (cond
      ((eq ev :submit)
       (cond
         (cl p)
         ((< jc qc) (list wc qc (+ jc 1) wt aw nil))
         (t         (list wc qc jc (+ wt 1) aw nil))))
      ((eq ev :worker-take)
       (if (and (> jc 0) (< aw wc))
           (if (and (not cl) (> wt 0))
               (list wc qc jc (- wt 1) (+ aw 1) nil)
             (list wc qc (- jc 1) wt (+ aw 1) cl))
         p))
      ((eq ev :worker-done)
       (if (> aw 0) (list wc qc jc wt (- aw 1) cl) p))
      ((eq ev :close)
       (list wc qc jc 0 aw t))
      (t p))))

(defun lcp-run-trace (p trace)
  (if (atom trace) p (lcp-run-trace (lcp-step p (car trace)) (cdr trace))))

;; Theorem 3.5: `LispCpuPool` preserves `0 <= jobs <= queue-capacity` and
;; `0 <= active-workers <= worker-count` across ANY trace, and post-close stays closed with 0 waiters.
(defthm lisp-cpu-pool-trace-preserves-bounds
  (implies (lcp-state-p p)
           (let ((fin (lcp-run-trace p trace)))
             (and (lcp-state-p fin)
                  (<= (nth 2 fin) (nth 1 p))
                  (<= (nth 4 fin) (nth 0 p))
                  (implies (nth 5 p)
                           (and (equal (nth 5 fin) t)
                                (equal (nth 3 fin) 0)))))))

;;; ===========================================================================
;;; Part 4: `Deferred` & `Latch` (One-Shot Idempotence & Zero Lost Wakeups)
;;; ===========================================================================

(defun def-state-p (d)
  "3-tuple `(list completed-p exit-val waiters)` where `completed-p => waiters == nil`."
  (and (true-listp d)
       (equal (len d) 3)
       (booleanp (nth 0 d))
       (true-listp (nth 2 d))
       (implies (nth 0 d) (null (nth 2 d)))))

(defun def-completed-p (d) (nth 0 d))
(defun def-val         (d) (nth 1 d))
(defun def-waiters     (d) (nth 2 d))

(defun def-complete (d val)
  "Model of `deferred-complete`: first call wins, wakes all waiters with `val`, clears waiters;
subsequent calls return `won = nil` and leave state unchanged.
Returns `(list won-p next-d woken-waiters)`."
  (if (def-completed-p d)
      (list nil d nil)
    (list t (list t val nil) (def-waiters d))))

(defun def-register-waiter (d waiter-id)
  "Model of `deferred-register-waiter`: if already completed, wakes `waiter-id` immediately
with `(def-val d)`; otherwise queues `waiter-id`.
Returns `(list immediate-wake-p delivered-val next-d)`."
  (if (def-completed-p d)
      (list t (def-val d) d)
    (list nil nil (list nil (def-val d) (cons waiter-id (def-waiters d))))))

(defun def-step (d ev)
  (cond
    ((eq (car ev) :complete) (nth 1 (def-complete d (nth 1 ev))))
    ((eq (car ev) :register) (nth 2 (def-register-waiter d (nth 1 ev))))
    (t d)))

(defun def-run-trace (d trace)
  (if (atom trace) d (def-run-trace (def-step d (car trace)) (cdr trace))))

;; Theorem 4.1: `Deferred` one-shot idempotence & post-completion value immutability
;; across ANY arbitrary trace of completes and registrations.
(local
 (defthm def-completed-immutable-over-trace
   (implies (and (def-state-p d) (def-completed-p d))
            (equal (def-run-trace d trace) d))))

(defthm deferred-one-shot-idempotence-and-immutability
  (implies (and (def-state-p d) (not (def-completed-p d)))
           (let* ((r1  (def-complete d v1))
                  (d1  (nth 1 r1))
                  (fin (def-run-trace d1 trace))
                  (r2  (def-complete fin v2)))
             (and (equal (nth 0 r1) t)
                  (equal (nth 2 r1) (def-waiters d))
                  (equal (def-completed-p fin) t)
                  (equal (def-val fin) v1)
                  (equal (nth 0 r2) nil)
                  (equal (nth 1 r2) fin)
                  (null (nth 2 r2)))))
  :hints (("Goal"
           :use ((:instance def-completed-immutable-over-trace (d (nth 1 (def-complete d v1)))))
           :in-theory (disable def-completed-immutable-over-trace def-run-trace))))

;; Theorem 4.2: `Deferred` zero lost wakeups —
;; (a) Waiter registered BEFORE completion is in `woken` when completion runs;
;; (b) Waiter registered AFTER completion is woken IMMEDIATELY with the exact `exit-val`.
(defthm deferred-zero-lost-wakeups
  (implies (def-state-p d)
           (if (def-completed-p d)
               (let ((reg (def-register-waiter d wid)))
                 (and (equal (nth 0 reg) t)
                      (equal (nth 1 reg) (def-val d))))
             (let* ((reg (def-register-waiter d wid))
                    (d1  (nth 2 reg))
                    (cmp (def-complete d1 val)))
               (and (equal (nth 0 reg) nil)
                    (equal (nth 0 cmp) t)
                    (member-equal wid (nth 2 cmp)))))))

;;; Latch

(defun latch-state-p (l)
  "2-tuple `(list count waiters)` where `count == 0 => waiters == nil`."
  (and (true-listp l)
       (equal (len l) 2)
       (natp (nth 0 l))
       (true-listp (nth 1 l))
       (implies (equal (nth 0 l) 0) (null (nth 1 l)))))

(defun latch-count   (l) (nth 0 l))
(defun latch-waiters (l) (nth 1 l))

(defun latch-count-down (l)
  "Decrement `count` by 1; if it reaches `0`, wake all waiters once.
Returns `(list next-latch woken-waiters)`."
  (cond
    ((equal (latch-count l) 0)
     (list l nil))
    ((equal (latch-count l) 1)
     (list (list 0 nil) (latch-waiters l)))
    (t
     (list (list (- (latch-count l) 1) (latch-waiters l)) nil))))

(defun latch-open (l)
  "Open latch immediately; if previously closed, wake all waiters once.
Returns `(list next-latch woken-waiters)`."
  (if (equal (latch-count l) 0)
      (list l nil)
    (list (list 0 nil) (latch-waiters l))))

(defun latch-register-waiter (l wid)
  "Returns `(list immediate-wake-p next-latch)`."
  (if (equal (latch-count l) 0)
      (list t l)
    (list nil (list (latch-count l) (cons wid (latch-waiters l))))))

(defun latch-step (l ev)
  (cond
    ((eq (car ev) :count-down) (nth 0 (latch-count-down l)))
    ((eq (car ev) :open)       (nth 0 (latch-open l)))
    ((eq (car ev) :register)   (nth 1 (latch-register-waiter l (nth 1 ev))))
    (t l)))

(defun latch-run-trace (l trace)
  (if (atom trace) l (latch-run-trace (latch-step l (car trace)) (cdr trace))))

;; Theorem 4.3: `Latch` count is monotonically non-increasing across ANY trace,
;; once open (`count == 0`) stays open permanently with 0 duplicate wakeups,
;; and every waiter registered before or after opening wakes with zero lost wakeups.
(defthm latch-monotonic-and-open-stays-open
  (implies (latch-state-p l)
           (let ((fin (latch-run-trace l trace)))
             (and (latch-state-p fin)
                  (<= (latch-count fin) (latch-count l))
                  (implies (equal (latch-count l) 0)
                           (and (equal (latch-count fin) 0)
                                (null (latch-waiters fin))))))))

(defthm latch-one-shot-open-and-zero-lost-wakeups
  (implies (latch-state-p l)
           (and (if (equal (latch-count l) 0)
                    (and (equal (nth 0 (latch-register-waiter l wid)) t)
                         (null (nth 1 (latch-open l)))
                         (null (nth 1 (latch-count-down l))))
                  (let* ((reg (latch-register-waiter l wid))
                         (l1  (nth 1 reg))
                         (op  (latch-open l1)))
                    (and (equal (nth 0 reg) nil)
                         (equal (latch-count (nth 0 op)) 0)
                         (member-equal wid (nth 1 op))
                         (null (nth 1 (latch-open (nth 0 op))))))))))
