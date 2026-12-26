;;;; cl/formal/models/budget-proofs.lisp
;;;;
;;;; Domain 5 Inductive Arithmetic Proofs over `cl/formal/kernels/budget-kernel.lisp`
;;;; using pre-certified `arithmetic-5/top`:
;;;; - Zero over-allocation (`concurrency * divisor * floor(R / (concurrency * divisor)) <= R`)
;;;; - Zero silent clamping (exact iff for `cap >= 1` vs `(:err :underbudget)`)
;;;; - Disjoint percentage partition non-overflow (`sum_i floor(R * p_i / 100) <= R`)
;;;; - Exact bridge floor validation (`supplied >= min_demand`)
;;;; - Per-slot monotonicity in region bytes, concurrency, and divisor
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/budget-kernel")
(include-book "arithmetic-3/bind-free/top" :dir :system)
(include-book "arithmetic-3/floor-mod/floor-mod" :dir :system)

;;; ===========================================================================
;;; Mandatory Domain 5 Theorems 1–5 (Plan Section 14.5)
;;; ===========================================================================

;; Theorem 1: Per-slot capacity NEVER over-allocates its region budget.
(defthm per-slot-zero-overallocation
  (implies (and (natp region-bytes)
                (posp concurrency)
                (posp divisor))
           (<= (* concurrency divisor (floor region-bytes (* concurrency divisor)))
               region-bytes)))

;; Theorem 2: No silent clamping — returns `(:ok cap)` with `cap >= 1` iff
;; `region-bytes >= (* concurrency divisor)`, otherwise `(:err :underbudget)`.
(defthm per-slot-no-silent-clamp-zero-rejection
  (implies (and (natp region-bytes)
                (posp concurrency)
                (posp divisor))
           (let ((res (mandrill-formal-kernels::budget-per-slot-kernel
                       region-bytes concurrency divisor)))
             (and (iff (equal (car res) :ok)
                       (>= region-bytes (* concurrency divisor)))
                  (implies (>= region-bytes (* concurrency divisor))
                           (and (equal (car res) :ok)
                                (posp (cadr res))
                                (equal (cadr res)
                                       (floor region-bytes (* concurrency divisor)))))
                  (implies (< region-bytes (* concurrency divisor))
                           (equal res '(:err :underbudget)))))))

;; Helper lemmas for Theorem 3 (percentage partition non-overflow)
(local
 (defthm nat-list-p-of-map-pct-allocations
   (implies (and (natp distributable)
                 (mandrill-formal-kernels::nat-list-p pcts))
            (mandrill-formal-kernels::nat-list-p
             (mandrill-formal-kernels::map-pct-allocations distributable pcts)))))

(local
 (defthm hundred-times-sum-pct-allocs-bounded
   (implies (and (natp distributable)
                 (mandrill-formal-kernels::nat-list-p pcts))
            (<= (* 100
                   (mandrill-formal-kernels::sum-nat-list
                    (mandrill-formal-kernels::map-pct-allocations distributable pcts)))
                (* distributable (mandrill-formal-kernels::sum-nat-list pcts))))))

(local
 (defthm natp-of-sum-nat-list-model
   (implies (mandrill-formal-kernels::nat-list-p xs)
            (natp (mandrill-formal-kernels::sum-nat-list xs)))
   :rule-classes (:rewrite :type-prescription)))

(local
 (defthm mul-le-100
   (implies (and (natp r) (natp s) (<= s 100))
            (<= (* r s) (* 100 r)))))

(local
 (defthm trans-div-100
   (implies (and (rationalp a) (rationalp b) (rationalp m)
                 (<= (* 100 a) m)
                 (<= m (* 100 b)))
            (<= a b))))

;; Theorem 3: For any non-negative percentage list summing to <= 100 and any
;; remaining budget `R >= 0`, every allocation is >= 0 and their sum is <= R.
(defthm percentage-partition-sum-bounded
  (implies (and (natp distributable)
                (mandrill-formal-kernels::nat-list-p pcts)
                (<= (mandrill-formal-kernels::sum-nat-list pcts) 100))
           (let ((res (mandrill-formal-kernels::budget-pct-allocations-kernel
                       distributable pcts)))
             (and (equal (car res) :ok)
                  (mandrill-formal-kernels::nat-list-p (cadr res))
                  (<= (mandrill-formal-kernels::sum-nat-list (cadr res))
                      distributable))))
  :hints (("Goal" :use (hundred-times-sum-pct-allocs-bounded
                        nat-list-p-of-map-pct-allocations
                        (:instance mul-le-100
                                   (r distributable)
                                   (s (mandrill-formal-kernels::sum-nat-list pcts)))
                        (:instance trans-div-100
                                   (a (mandrill-formal-kernels::sum-nat-list
                                       (mandrill-formal-kernels::map-pct-allocations distributable pcts)))
                                   (b distributable)
                                   (m (* distributable (mandrill-formal-kernels::sum-nat-list pcts)))))
                  :in-theory (disable hundred-times-sum-pct-allocs-bounded
                                      nat-list-p-of-map-pct-allocations
                                      mul-le-100
                                      trans-div-100
                                      mandrill-formal-kernels::sum-nat-list
                                      mandrill-formal-kernels::map-pct-allocations
                                      mandrill-formal-kernels::nat-list-p))))

;; Theorem 4: Bridge floor validation accepts iff `supplied >= min-demand`
;; without silently widening or shrinking `supplied`.
(defthm bridge-floor-check-exact
  (implies (and (natp supplied)
                (natp min-demand))
           (let ((res (mandrill-formal-kernels::budget-assert-floor-kernel
                       supplied min-demand)))
             (and (iff (equal (car res) :ok)
                       (>= supplied min-demand))
                  (implies (>= supplied min-demand)
                           (equal res (list :ok supplied)))
                  (implies (< supplied min-demand)
                           (equal res '(:err :underbudget)))))))

;; Theorem 5: Per-slot capacity is weakly increasing in `region-bytes` and
;; weakly decreasing in `concurrency` and `divisor`.
(local
 (defthm int-div-mono-core
   (implies (and (integerp q1) (integerp q2) (integerp d) (< 0 d)
                 (rationalp a) (rationalp b) (<= a b)
                 (<= (* d q1) a)
                 (< b (+ d (* d q2))))
            (<= q1 q2))
   :rule-classes nil
   :hints (("Goal" :nonlinearp t))))

(local
 (defthm floor-prod-le
   (implies (and (natp x) (posp d))
            (<= (* d (floor x d)) x))
   :rule-classes nil))

(local
 (defthm floor-prod-gt
   (implies (and (natp x) (posp d))
            (< x (+ d (* d (floor x d)))))
   :rule-classes nil))

(local
 (defthm floor-monotonic-numerator
   (implies (and (natp a) (natp b) (posp d) (<= a b))
            (<= (floor a d) (floor b d)))
   :rule-classes nil
   :hints (("Goal" :use ((:instance floor-prod-le (x a) (d d))
                         (:instance floor-prod-gt (x b) (d d))
                         (:instance int-div-mono-core
                                    (q1 (floor a d))
                                    (q2 (floor b d))
                                    (d d) (a a) (b b)))
                   :in-theory (disable floor acl2::floor-mod-elim-weak)))))

(local
 (defthm mul-nat-mono-left
   (implies (and (natp k) (posp d1) (posp d2) (<= d1 d2))
            (<= (* d1 k) (* d2 k)))
   :rule-classes nil
   :hints (("Goal" :nonlinearp t))))

(local
 (defthm floor-antimonotonic-denominator
   (implies (and (natp r) (posp d1) (posp d2) (<= d1 d2))
            (<= (floor r d2) (floor r d1)))
   :rule-classes nil
   :hints (("Goal" :nonlinearp t
                   :use ((:instance floor-prod-le (x r) (d d2))
                         (:instance floor-prod-gt (x r) (d d1))
                         (:instance int-div-mono-core
                                    (q1 (floor r d2))
                                    (q2 (floor r d1))
                                    (d d1) (a r) (b r)))
                   :in-theory (disable floor acl2::floor-mod-elim-weak)))))

(local
 (defthm mul-pos-mono-both
   (implies (and (posp c1) (posp c2) (posp d1) (posp d2)
                 (<= c1 c2) (<= d1 d2))
            (<= (* c1 d1) (* c2 d2)))
   :rule-classes nil
   :hints (("Goal" :nonlinearp t))))

(defthm per-slot-monotonicity
  (implies (and (natp r1) (natp r2)
                (posp c1) (posp c2)
                (posp d1) (posp d2)
                (<= r1 r2)
                (<= c1 c2)
                (<= d1 d2))
           (and (<= (floor r1 (* c1 d1)) (floor r2 (* c1 d1)))
                (<= (floor r1 (* c2 d2)) (floor r1 (* c1 d1)))))
  :hints (("Goal"
           :use ((:instance floor-monotonic-numerator (a r1) (b r2) (d (* c1 d1)))
                 (:instance mul-pos-mono-both (c1 c1) (c2 c2) (d1 d1) (d2 d2))
                 (:instance floor-antimonotonic-denominator (r r1) (d1 (* c1 d1)) (d2 (* c2 d2))))
           :in-theory (disable floor))))
