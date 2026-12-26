;;;; cl/formal/models/stm-proofs.lisp
;;;;
;;;; Domain 23 (Engine 1): Inductive STM (Software Transactional Memory) proofs
;;;; over `cl/formal/kernels/effect-engines-kernel.lisp`:
;;;;   1. STM policy & read-set kernel soundness
;;;;   2. Read-set validation serializability (stale / concurrent write detection)
;;;;   3. Atomic commit / abort (no torn writes, strict version bump, untouched isolation)
;;;;   4. Retry-without-duplicate-effects (0 external effects until commit, <= 1 total)
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/effect-engines-kernel")
(include-book "arithmetic-3/bind-free/top" :dir :system)

;;; ===========================================================================
;;; Part 1: Kernel Policy & Version-Match Soundness
;;; ===========================================================================

(defthm stm-policy-valid-iff
  (iff (mandrill-formal-kernels::eng-stm-policy-valid-p
        max-retries max-read-set max-write-set)
       (and (posp max-retries)
            (posp max-read-set)
            (posp max-write-set))))

(defthm stm-policy-rejects-zero-bounds
  (and (equal (mandrill-formal-kernels::eng-stm-policy-valid-p 0 r w) nil)
       (equal (mandrill-formal-kernels::eng-stm-policy-valid-p m 0 w) nil)
       (equal (mandrill-formal-kernels::eng-stm-policy-valid-p m r 0) nil)))

(defthm stm-read-set-valid-iff
  (iff (mandrill-formal-kernels::eng-stm-read-set-valid-p obs cur)
       (and (natp obs)
            (natp cur)
            (equal obs cur))))

;;; ===========================================================================
;;; Part 2: STM Store Model (`alist` of `ref -> (val . ver)`)
;;; ===========================================================================

(defun stm-store-p (store)
  "Well-formed STM store: list of `(ref . (val . ver))` entries with `(natp ver)`."
  (cond
    ((atom store) (null store))
    (t (and (consp (car store))
            (consp (cdar store))
            (natp (cddar store))
            (stm-store-p (cdr store))))))

(defun stm-lookup-ver (ref store)
  "Current version of `ref` in `store` (`0` if absent)."
  (cond
    ((atom store) 0)
    ((and (consp (car store))
          (equal (caar store) ref))
     (if (consp (cdar store))
         (nfix (cddar store))
       0))
    (t (stm-lookup-ver ref (cdr store)))))

(defun stm-lookup-val (ref store)
  "Current value of `ref` in `store` (`nil` if absent)."
  (cond
    ((atom store) nil)
    ((and (consp (car store))
          (equal (caar store) ref))
     (if (consp (cdar store))
         (cadar store)
       nil))
    (t (stm-lookup-val ref (cdr store)))))

(defthm stm-lookup-ver-natp
  (natp (stm-lookup-ver ref store))
  :rule-classes (:rewrite :type-prescription))

(defun stm-set-ref (ref new-val store)
  "Update `ref` to `new-val` and strictly increment its version by 1."
  (cond
    ((atom store)
     (list (cons ref (cons new-val 1))))
    ((and (consp (car store))
          (equal (caar store) ref))
     (cons (cons ref
                 (cons new-val
                       (+ 1 (if (consp (cdar store))
                                (nfix (cddar store))
                              0))))
           (cdr store)))
    (t (cons (car store)
             (stm-set-ref ref new-val (cdr store))))))

(defthm stm-set-ref-preserves-store-p
  (implies (stm-store-p store)
           (stm-store-p (stm-set-ref ref new-val store))))

(defthm stm-lookup-val-of-set-ref
  (equal (stm-lookup-val k (stm-set-ref r v store))
         (if (equal k r)
             v
           (stm-lookup-val k store))))

(defthm stm-lookup-ver-of-set-ref
  (equal (stm-lookup-ver k (stm-set-ref r v store))
         (if (equal k r)
             (+ 1 (stm-lookup-ver r store))
           (stm-lookup-ver k store))))

;;; ===========================================================================
;;; Part 3: Read-Set Validation Serializability
;;; ===========================================================================

(defun stm-validate-read-set (rset store)
  "Validate every `(ref . obs-ver)` entry in `rset` against `store`."
  (cond
    ((endp rset) t)
    ((and (consp (car rset))
          (mandrill-formal-kernels::eng-stm-read-set-valid-p
           (cdar rset)
           (stm-lookup-ver (caar rset) store)))
     (stm-validate-read-set (cdr rset) store))
    (t nil)))

(defthm stm-validate-read-set-implies-member-matches
  (implies (and (stm-validate-read-set rset store)
                (member-equal entry rset))
           (and (consp entry)
                (mandrill-formal-kernels::eng-stm-read-set-valid-p
                 (cdr entry)
                 (stm-lookup-ver (car entry) store))
                (equal (cdr entry)
                       (stm-lookup-ver (car entry) store)))))

(defthm stm-stale-read-invalidates-read-set
  (implies (and (member-equal entry rset)
                (consp entry)
                (not (equal (cdr entry)
                            (stm-lookup-ver (car entry) store))))
           (equal (stm-validate-read-set rset store) nil)))

(defthm stm-concurrent-write-invalidates-read-set
  (implies (and (member-equal (cons r (stm-lookup-ver r store)) rset))
           (equal (stm-validate-read-set rset (stm-set-ref r other-val store))
                  nil)))

;;; ===========================================================================
;;; Part 4: Atomic Commit / Abort (No Torn Writes & Strict Version Bumps)
;;; ===========================================================================

(defun stm-write-set-keys (wset)
  "List of refs targeted by write-set `wset`."
  (cond
    ((endp wset) nil)
    ((consp (car wset))
     (cons (caar wset) (stm-write-set-keys (cdr wset))))
    (t (stm-write-set-keys (cdr wset)))))

(defun stm-apply-writes (wset store)
  "Apply every `(ref . new-val)` entry in `wset` to `store`."
  (cond
    ((endp wset) store)
    ((consp (car wset))
     (stm-apply-writes (cdr wset)
                       (stm-set-ref (caar wset) (cdar wset) store)))
    (t (stm-apply-writes (cdr wset) store))))

(defthm stm-apply-writes-preserves-store-p
  (implies (stm-store-p store)
           (stm-store-p (stm-apply-writes wset store))))

(defthm stm-apply-writes-preserves-untouched-val
  (implies (not (member-equal k (stm-write-set-keys wset)))
           (equal (stm-lookup-val k (stm-apply-writes wset store))
                  (stm-lookup-val k store))))

(defthm stm-apply-writes-preserves-untouched-ver
  (implies (not (member-equal k (stm-write-set-keys wset)))
           (equal (stm-lookup-ver k (stm-apply-writes wset store))
                  (stm-lookup-ver k store))))

(defthm stm-apply-writes-ver-monotone
  (<= (stm-lookup-ver k store)
      (stm-lookup-ver k (stm-apply-writes wset store)))
  :rule-classes (:rewrite :linear))

(defthm stm-apply-writes-bumps-written-versions
  (implies (member-equal k (stm-write-set-keys wset))
           (< (stm-lookup-ver k store)
              (stm-lookup-ver k (stm-apply-writes wset store))))
  :rule-classes (:rewrite :linear))

(defun stm-commit-attempt (store rset wset)
  "Atomic STM commit attempt: returns `(cons committed-p next-store)`."
  (if (stm-validate-read-set rset store)
      (cons t (stm-apply-writes wset store))
    (cons nil store)))

(defthm stm-commit-succeeds-iff-read-set-valid
  (iff (car (stm-commit-attempt store rset wset))
       (stm-validate-read-set rset store)))

(defthm stm-abort-leaves-store-identical
  (implies (not (stm-validate-read-set rset store))
           (and (equal (car (stm-commit-attempt store rset wset)) nil)
                (equal (cdr (stm-commit-attempt store rset wset)) store))))

(defthm stm-stale-entry-causes-zero-torn-writes
  (implies (and (member-equal entry rset)
                (consp entry)
                (not (equal (cdr entry) (stm-lookup-ver (car entry) store))))
           (and (equal (car (stm-commit-attempt store rset wset)) nil)
                (equal (cdr (stm-commit-attempt store rset wset)) store))))

(defthm stm-commit-bumps-written-versions
  (implies (and (stm-validate-read-set rset store)
                (member-equal k (stm-write-set-keys wset)))
           (< (stm-lookup-ver k store)
              (stm-lookup-ver k (cdr (stm-commit-attempt store rset wset)))))
  :rule-classes (:rewrite :linear))

(defthm stm-commit-leaves-untouched-refs-identical
  (implies (not (member-equal k (stm-write-set-keys wset)))
           (and (equal (stm-lookup-val k (cdr (stm-commit-attempt store rset wset)))
                       (stm-lookup-val k store))
                (equal (stm-lookup-ver k (cdr (stm-commit-attempt store rset wset)))
                       (stm-lookup-ver k store)))))

(defthm stm-commit-attempt-preserves-store-p
  (implies (stm-store-p store)
           (stm-store-p (cdr (stm-commit-attempt store rset wset)))))

;;; ===========================================================================
;;; Part 5: Retry-Without-Duplicate-Effects Inductive Model
;;; ===========================================================================
;;;
;;; Runner state: `(list store attempts max-retries external-effects committed-p)`
;;; Attempt trace element: `(list rset wset)`

(defun stm-runner-make (store attempts max-retries external-effects committed-p)
  (list store attempts max-retries external-effects committed-p))

(defun stm-runner-store (st) (nth 0 st))
(defun stm-runner-attempts (st) (nth 1 st))
(defun stm-runner-max-retries (st) (nth 2 st))
(defun stm-runner-effects (st) (nth 3 st))
(defun stm-runner-committed-p (st) (nth 4 st))

(defun stm-runner-inv-p (st)
  (and (stm-store-p (stm-runner-store st))
       (natp (stm-runner-attempts st))
       (posp (stm-runner-max-retries st))
       (<= (stm-runner-attempts st) (stm-runner-max-retries st))
       (natp (stm-runner-effects st))
       (booleanp (stm-runner-committed-p st))
       (equal (stm-runner-effects st)
              (if (stm-runner-committed-p st) 1 0))))

(defun stm-runner-step (st rset wset)
  "Single retryable STM execution attempt. Emits 0 external effects on conflict/retry;
emits exactly 1 external effect ONLY upon transitioning from uncommitted -> committed."
  (cond
    ((stm-runner-committed-p st)
     st)
    ((not (< (stm-runner-attempts st) (stm-runner-max-retries st)))
     st)
    (t
     (let ((res (stm-commit-attempt (stm-runner-store st) rset wset)))
       (if (car res)
           (stm-runner-make (cdr res)
                            (+ 1 (stm-runner-attempts st))
                            (stm-runner-max-retries st)
                            (+ 1 (stm-runner-effects st))
                            t)
         (stm-runner-make (stm-runner-store st)
                          (+ 1 (stm-runner-attempts st))
                          (stm-runner-max-retries st)
                          (stm-runner-effects st)
                          nil))))))

(defun stm-runner-trace (st trace)
  (cond
    ((endp trace) st)
    ((consp (car trace))
     (stm-runner-trace
      (stm-runner-step st (caar trace) (cdar trace))
      (cdr trace)))
    (t (stm-runner-trace st (cdr trace)))))

(defthm stm-runner-step-preserves-inv
  (implies (stm-runner-inv-p st)
           (stm-runner-inv-p (stm-runner-step st rset wset))))

(defthm stm-runner-trace-preserves-inv
  (implies (stm-runner-inv-p st)
           (stm-runner-inv-p (stm-runner-trace st trace))))

(defthm stm-retry-without-commit-emits-zero-effects
  (implies (and (stm-runner-inv-p st)
                (not (stm-runner-committed-p (stm-runner-trace st trace))))
           (equal (stm-runner-effects (stm-runner-trace st trace)) 0)))

(defthm stm-retry-trace-at-most-one-external-effect
  (implies (stm-runner-inv-p st)
           (and (<= (stm-runner-effects (stm-runner-trace st trace)) 1)
                (equal (stm-runner-effects (stm-runner-trace st trace))
                       (if (stm-runner-committed-p (stm-runner-trace st trace))
                           1
                         0)))))

(defthm stm-retry-trace-bounded-by-max-retries
  (implies (stm-runner-inv-p st)
           (<= (stm-runner-attempts (stm-runner-trace st trace))
               (stm-runner-max-retries st))))
