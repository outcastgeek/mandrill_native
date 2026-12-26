;;;; cl/formal/models/persistence-queue-ratelimit-proofs.lisp
;;;;
;;;; Domain 23 (Engines 2, 3, 4): Inductive proofs over
;;;; `cl/formal/kernels/effect-engines-kernel.lisp` covering:
;;;;   1. KV Persistence CAS linearizability & `Uncertain` non-retryability
;;;;   2. PersistedQueue claim-generation fencing & terminal state absorption
;;;;   3. RateLimiter bounded permits & adaptive window clamping
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/effect-engines-kernel")
(include-book "arithmetic-3/bind-free/top" :dir :system)

;;; ===========================================================================
;;; Part 1: KV Persistence CAS Linearizability & Uncertain Non-Retryability
;;; ===========================================================================

(defthm pqr-cas-matches-iff
  (iff (mandrill-formal-kernels::eng-cas-matches-p expected current)
       (and (natp expected)
            (natp current)
            (equal expected current))))

(defthm pqr-uncertain-never-retry-safe
  (equal (mandrill-formal-kernels::eng-persist-retry-safe-p
          (mandrill-formal-kernels::eng-persist-uncertain))
         nil))

(defthm pqr-ok-never-auto-retried
  (equal (mandrill-formal-kernels::eng-persist-retry-safe-p
          (mandrill-formal-kernels::eng-persist-ok))
         nil))

(defthm pqr-cas-mismatch-is-retry-safe
  (equal (mandrill-formal-kernels::eng-persist-retry-safe-p
          (mandrill-formal-kernels::eng-persist-cas-mismatch))
         t))

(defthm pqr-retry-safe-iff-cas-mismatch
  (iff (mandrill-formal-kernels::eng-persist-retry-safe-p outcome)
       (equal outcome (mandrill-formal-kernels::eng-persist-cas-mismatch))))

;;; KV state: `(list val rev)`
(defun pqr-kv-make (val rev) (list val rev))
(defun pqr-kv-val (st) (nth 0 st))
(defun pqr-kv-rev (st) (nth 1 st))
(defun pqr-kv-inv-p (st) (natp (pqr-kv-rev st)))

(defun pqr-cas (st expected-rev new-val uncertain-p)
  "Execute KV CAS. Returns `(cons outcome next-state)`."
  (cond
    (uncertain-p
     (cons (mandrill-formal-kernels::eng-persist-uncertain) st))
    ((mandrill-formal-kernels::eng-cas-matches-p expected-rev (pqr-kv-rev st))
     (cons (mandrill-formal-kernels::eng-persist-ok)
           (pqr-kv-make new-val (+ 1 (nfix (pqr-kv-rev st))))))
    (t
     (cons (mandrill-formal-kernels::eng-persist-cas-mismatch) st))))

(defthm pqr-cas-succeeds-iff-matching-and-certain
  (implies (pqr-kv-inv-p st)
           (iff (equal (car (pqr-cas st expected-rev new-val uncertain-p))
                       (mandrill-formal-kernels::eng-persist-ok))
                (and (not uncertain-p)
                     (natp expected-rev)
                     (equal expected-rev (pqr-kv-rev st))))))

(defthm pqr-cas-success-strictly-increments-revision
  (implies (and (pqr-kv-inv-p st)
                (equal (car (pqr-cas st expected-rev new-val uncertain-p))
                       (mandrill-formal-kernels::eng-persist-ok)))
           (and (equal (pqr-kv-rev (cdr (pqr-cas st expected-rev new-val uncertain-p)))
                       (+ 1 (pqr-kv-rev st)))
                (equal (pqr-kv-val (cdr (pqr-cas st expected-rev new-val uncertain-p)))
                       new-val))))

(defthm pqr-cas-mismatch-leaves-state-unchanged
  (implies (equal (car (pqr-cas st expected-rev new-val uncertain-p))
                  (mandrill-formal-kernels::eng-persist-cas-mismatch))
           (equal (cdr (pqr-cas st expected-rev new-val uncertain-p)) st)))

(defthm pqr-cas-uncertain-outcome-never-retryable
  (implies uncertain-p
           (and (equal (car (pqr-cas st expected-rev new-val uncertain-p))
                       (mandrill-formal-kernels::eng-persist-uncertain))
                (equal (mandrill-formal-kernels::eng-persist-retry-safe-p
                        (car (pqr-cas st expected-rev new-val uncertain-p)))
                       nil))))

(defun pqr-cas-trace (st ops)
  "Apply sequence of `(expected-rev new-val uncertain-p)` CAS ops."
  (cond
    ((endp ops) st)
    (t (pqr-cas-trace
        (cdr (pqr-cas st
                      (nth 0 (car ops))
                      (nth 1 (car ops))
                      (nth 2 (car ops))))
        (cdr ops)))))

(defthm pqr-cas-preserves-inv
  (implies (pqr-kv-inv-p st)
           (pqr-kv-inv-p (cdr (pqr-cas st expected-rev new-val uncertain-p)))))

(defthm pqr-cas-trace-revision-monotonic
  (implies (pqr-kv-inv-p st)
           (and (pqr-kv-inv-p (pqr-cas-trace st ops))
                (<= (pqr-kv-rev st)
                    (pqr-kv-rev (pqr-cas-trace st ops))))))

;;; ===========================================================================
;;; Part 2: PersistedQueue Claim-Generation Fencing & Terminal Absorption
;;; ===========================================================================
;;;
;;; Queue record state: `(list status gen ack-count dlq-count)`
;;; Transitions:
;;;   Ready (0) --(:claim)--> Claimed (1, gen+1)
;;;   Claimed (1, g) --(:settle g 0/1/2)--> Acked (2) | Ready (0) | DeadLetter (3)

(defun pqr-q-make (status gen ack-count dlq-count)
  (list status gen ack-count dlq-count))

(defun pqr-q-status (q) (nth 0 q))
(defun pqr-q-gen (q) (nth 1 q))
(defun pqr-q-ack-count (q) (nth 2 q))
(defun pqr-q-dlq-count (q) (nth 3 q))

(defun pqr-q-initial ()
  (pqr-q-make (mandrill-formal-kernels::eng-qstate-ready) 0 0 0))

(defun pqr-q-status-valid-p (s)
  (or (equal s (mandrill-formal-kernels::eng-qstate-ready))
      (equal s (mandrill-formal-kernels::eng-qstate-claimed))
      (equal s (mandrill-formal-kernels::eng-qstate-acked))
      (equal s (mandrill-formal-kernels::eng-qstate-dead-letter))))

(defun pqr-q-inv-p (q)
  (and (pqr-q-status-valid-p (pqr-q-status q))
       (natp (pqr-q-gen q))
       (natp (pqr-q-ack-count q))
       (natp (pqr-q-dlq-count q))
       (<= (+ (pqr-q-ack-count q) (pqr-q-dlq-count q)) 1)
       (iff (equal (pqr-q-status q) (mandrill-formal-kernels::eng-qstate-acked))
            (equal (pqr-q-ack-count q) 1))
       (iff (equal (pqr-q-status q) (mandrill-formal-kernels::eng-qstate-dead-letter))
            (equal (pqr-q-dlq-count q) 1))))

(defun pqr-q-claim (q)
  "Attempt to claim a `Ready (0)` record. Returns `(cons ok-p next-q)`."
  (if (mandrill-formal-kernels::eng-queue-claim-valid-p (pqr-q-status q))
      (cons t (pqr-q-make (mandrill-formal-kernels::eng-qstate-claimed)
                          (+ 1 (nfix (pqr-q-gen q)))
                          (pqr-q-ack-count q)
                          (pqr-q-dlq-count q)))
    (cons nil q)))

(defun pqr-q-settle (q claim-gen action)
  "Attempt to settle a `Claimed (1)` record using `claim-gen` and `action` (0=ack,1=requeue,2=dlq)."
  (let ((next-st (mandrill-formal-kernels::eng-queue-next-state action)))
    (if (and (mandrill-formal-kernels::eng-queue-settle-allowed-p
              (pqr-q-status q) claim-gen (pqr-q-gen q))
             (not (null next-st)))
        (cons t
              (pqr-q-make next-st
                          (pqr-q-gen q)
                          (if (equal next-st (mandrill-formal-kernels::eng-qstate-acked))
                              (+ 1 (nfix (pqr-q-ack-count q)))
                            (pqr-q-ack-count q))
                          (if (equal next-st (mandrill-formal-kernels::eng-qstate-dead-letter))
                              (+ 1 (nfix (pqr-q-dlq-count q)))
                            (pqr-q-dlq-count q))))
      (cons nil q))))

(defun pqr-q-step (q ev)
  "Event is `(:claim)` or `(:settle claim-gen action)`."
  (cond
    ((equal (car ev) :claim)
     (pqr-q-claim q))
    ((equal (car ev) :settle)
     (pqr-q-settle q (nth 1 ev) (nth 2 ev)))
    (t (cons nil q))))

(defun pqr-q-trace (q events)
  (cond
    ((endp events) q)
    (t (pqr-q-trace (cdr (pqr-q-step q (car events)))
                    (cdr events)))))

(defthm pqr-q-initial-satisfies-inv
  (pqr-q-inv-p (pqr-q-initial)))

(defthm pqr-q-stale-claim-gen-always-fails
  (implies (and (natp claim-gen)
                (natp (pqr-q-gen q))
                (< claim-gen (pqr-q-gen q)))
           (and (equal (car (pqr-q-settle q claim-gen action)) nil)
                (equal (cdr (pqr-q-settle q claim-gen action)) q))))

(defthm pqr-q-mismatched-claim-gen-always-fails
  (implies (not (equal claim-gen (pqr-q-gen q)))
           (and (equal (car (pqr-q-settle q claim-gen action)) nil)
                (equal (cdr (pqr-q-settle q claim-gen action)) q))))

(defthm pqr-q-acked-is-terminal-absorbing-step
  (implies (equal (pqr-q-status q) (mandrill-formal-kernels::eng-qstate-acked))
           (and (equal (car (pqr-q-step q ev)) nil)
                (equal (cdr (pqr-q-step q ev)) q))))

(defthm pqr-q-dead-letter-is-terminal-absorbing-step
  (implies (equal (pqr-q-status q) (mandrill-formal-kernels::eng-qstate-dead-letter))
           (and (equal (car (pqr-q-step q ev)) nil)
                (equal (cdr (pqr-q-step q ev)) q))))

(defthm pqr-q-acked-cannot-be-reclaimed-across-any-trace
  (implies (equal (pqr-q-status q) (mandrill-formal-kernels::eng-qstate-acked))
           (equal (pqr-q-trace q events) q)))

(defthm pqr-q-dead-letter-cannot-be-reclaimed-across-any-trace
  (implies (equal (pqr-q-status q) (mandrill-formal-kernels::eng-qstate-dead-letter))
           (equal (pqr-q-trace q events) q)))

(defthm pqr-q-requeue-and-reclaim-fences-prior-worker
  (implies (and (pqr-q-inv-p q)
                (equal (pqr-q-status q) (mandrill-formal-kernels::eng-qstate-ready)))
           (let* ((q1 (cdr (pqr-q-claim q)))
                  (gen1 (pqr-q-gen q1))
                  (q2 (cdr (pqr-q-settle q1 gen1 (mandrill-formal-kernels::eng-qact-requeue))))
                  (q3 (cdr (pqr-q-claim q2))))
             (and (equal (pqr-q-status q3) (mandrill-formal-kernels::eng-qstate-claimed))
                  (< gen1 (pqr-q-gen q3))
                  (equal (car (pqr-q-settle q3 gen1 action)) nil)
                  (equal (cdr (pqr-q-settle q3 gen1 action)) q3)))))

(defthm pqr-q-step-preserves-inv
  (implies (pqr-q-inv-p q)
           (and (pqr-q-inv-p (cdr (pqr-q-step q ev)))
                (<= (pqr-q-gen q) (pqr-q-gen (cdr (pqr-q-step q ev)))))))

(defthm pqr-q-trace-preserves-inv-and-monotone-gen
  (implies (pqr-q-inv-p q)
           (and (pqr-q-inv-p (pqr-q-trace q events))
                (<= (pqr-q-gen q) (pqr-q-gen (pqr-q-trace q events))))))

;;; ===========================================================================
;;; Part 3: RateLimiter Bounded Permits & Adaptive Window Clamping
;;; ===========================================================================

(defthm pqr-ratelimit-policy-valid-iff
  (iff (mandrill-formal-kernels::eng-ratelimit-policy-valid-p limit window-ms)
       (and (posp limit) (posp window-ms))))

(defthm pqr-ratelimit-admit-iff
  (iff (mandrill-formal-kernels::eng-ratelimit-admit-p used limit)
       (and (natp used) (posp limit) (< used limit))))

(defthm pqr-adaptive-window-valid-iff
  (iff (mandrill-formal-kernels::eng-adaptive-window-valid-p min-l cur-l max-l)
       (and (posp min-l) (posp cur-l) (posp max-l)
            (<= min-l cur-l) (<= cur-l max-l))))

;;; RateLimiter state: `(list used limit window-ms)`
(defun pqr-rl-make (used limit window-ms) (list used limit window-ms))
(defun pqr-rl-used (rl) (nth 0 rl))
(defun pqr-rl-limit (rl) (nth 1 rl))
(defun pqr-rl-window-ms (rl) (nth 2 rl))

(defun pqr-rl-inv-p (rl)
  (and (natp (pqr-rl-used rl))
       (mandrill-formal-kernels::eng-ratelimit-policy-valid-p
        (pqr-rl-limit rl) (pqr-rl-window-ms rl))
       (<= (pqr-rl-used rl) (pqr-rl-limit rl))))

(defun pqr-rl-step (rl op)
  "RateLimiter step: `:acquire` admits iff `eng-ratelimit-admit-p`; `:reset` zeroes `used`."
  (cond
    ((equal op :acquire)
     (if (mandrill-formal-kernels::eng-ratelimit-admit-p (pqr-rl-used rl) (pqr-rl-limit rl))
         (pqr-rl-make (+ 1 (pqr-rl-used rl)) (pqr-rl-limit rl) (pqr-rl-window-ms rl))
       rl))
    ((equal op :reset)
     (pqr-rl-make 0 (pqr-rl-limit rl) (pqr-rl-window-ms rl)))
    (t rl)))

(defun pqr-rl-trace (rl ops)
  (cond
    ((endp ops) rl)
    (t (pqr-rl-trace (pqr-rl-step rl (car ops)) (cdr ops)))))

(defthm pqr-rl-at-limit-rejects-acquire
  (implies (and (pqr-rl-inv-p rl)
                (equal (pqr-rl-used rl) (pqr-rl-limit rl)))
           (and (equal (mandrill-formal-kernels::eng-ratelimit-admit-p
                        (pqr-rl-used rl) (pqr-rl-limit rl))
                       nil)
                (equal (pqr-rl-step rl :acquire) rl))))

(defthm pqr-rl-step-preserves-inv
  (implies (pqr-rl-inv-p rl)
           (pqr-rl-inv-p (pqr-rl-step rl op))))

(defthm pqr-rl-trace-never-exceeds-limit
  (implies (pqr-rl-inv-p rl)
           (and (pqr-rl-inv-p (pqr-rl-trace rl ops))
                (<= (pqr-rl-used (pqr-rl-trace rl ops))
                    (pqr-rl-limit rl)))))

;;; Adaptive feedback window clamping
(defun pqr-adaptive-clamp (proposed min-l max-l)
  "Clamp integer `proposed` strictly into `[min-l, max-l]`."
  (cond
    ((< (ifix proposed) min-l) min-l)
    ((> (ifix proposed) max-l) max-l)
    (t (ifix proposed))))

(defun pqr-adaptive-apply-deltas (cur-l deltas min-l max-l)
  "Apply arbitrary sequence of positive/negative feedback `deltas` with clamping."
  (cond
    ((endp deltas) cur-l)
    (t (pqr-adaptive-apply-deltas
        (pqr-adaptive-clamp (+ (ifix cur-l) (ifix (car deltas))) min-l max-l)
        (cdr deltas)
        min-l
        max-l))))

(defthm pqr-adaptive-clamp-always-valid
  (implies (and (posp min-l) (posp max-l) (<= min-l max-l))
           (mandrill-formal-kernels::eng-adaptive-window-valid-p
            min-l
            (pqr-adaptive-clamp proposed min-l max-l)
            max-l)))

(defthm pqr-adaptive-trace-always-within-bounds
  (implies (mandrill-formal-kernels::eng-adaptive-window-valid-p min-l cur-l max-l)
           (mandrill-formal-kernels::eng-adaptive-window-valid-p
            min-l
            (pqr-adaptive-apply-deltas cur-l deltas min-l max-l)
            max-l)))
