;;;; cl/formal/kernels/budget-kernel.lisp
;;;;
;;;; Domain 5: Guard-verified pure ANSI-CL regional memory budget algebra kernel
;;;; (per-slot capacity derivation, disjoint percentage partitioning, exact
;;;; bridge floor validation — ZERO magic numbers, ZERO silent clamps).
;;;;
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; executed natively in SBCL by `cl/effect/budget.lisp`.

(in-package "MANDRILL-FORMAL-KERNELS")

(defun budget-per-slot-kernel (region-bytes concurrency divisor)
  "Compute exact `floor(region-bytes / (concurrency * divisor))`, rejecting 0
with `(:err :underbudget)` (never silently clamping to 1)."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (natp region-bytes)) (list :err :invalid-region-bytes))
    ((not (posp concurrency))  (list :err :invalid-concurrency))
    ((not (posp divisor))      (list :err :invalid-divisor))
    (t (let* ((slots (* concurrency divisor))
              (cap   (floor region-bytes slots)))
         (if (equal cap 0)
             (list :err :underbudget)
           (list :ok cap))))))

(defun nat-list-p (xs)
  (declare (xargs :guard t :verify-guards t))
  (if (atom xs)
      (null xs)
    (and (natp (car xs))
         (nat-list-p (cdr xs)))))

(defun sum-nat-list (xs)
  (declare (xargs :guard (nat-list-p xs)
                  :measure (len xs)
                  :verify-guards t))
  (if (atom xs)
      0
    (+ (car xs) (sum-nat-list (cdr xs)))))

(local
 (defthm natp-of-sum-nat-list
   (implies (nat-list-p xs)
            (natp (sum-nat-list xs)))
   :rule-classes (:rewrite :type-prescription)))

(defun map-pct-allocations (distributable pcts)
  (declare (xargs :guard (and (natp distributable) (nat-list-p pcts))
                  :measure (len pcts)
                  :verify-guards t))
  (if (atom pcts)
      nil
    (cons (floor (* distributable (car pcts)) 100)
          (map-pct-allocations distributable (cdr pcts)))))

(defun budget-pct-allocations-kernel (distributable pcts)
  "Partition DISTRIBUTABLE bytes across non-negative integer percentages PCTS
whose sum is <= 100, returning `(:ok byte-list)` or `(:err reason)`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (natp distributable))         (list :err :invalid-distributable))
    ((not (nat-list-p pcts))            (list :err :invalid-percentages))
    ((> (sum-nat-list pcts) 100)        (list :err :pct-sum-exceeds-100))
    (t (list :ok (map-pct-allocations distributable pcts)))))

(defun budget-assert-floor-kernel (supplied min-demand)
  "Validate `supplied >= min-demand` without widening or shrinking `supplied`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (natp supplied))    (list :err :invalid-supplied))
    ((not (natp min-demand))  (list :err :invalid-min-demand))
    ((< supplied min-demand)  (list :err :underbudget))
    (t (list :ok supplied))))
