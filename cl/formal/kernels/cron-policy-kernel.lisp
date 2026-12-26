;;;; cl/formal/kernels/cron-policy-kernel.lisp
;;;;
;;;; Domain 17: Guard-verified pure ANSI-CL `effect::Cron` policy validation,
;;;; fixed UTC offset bounds (`|offset-secs| < 86400`), DST gap/overlap resolution,
;;;; bounded search stepping, and strict `next > after` monotonicity kernel.
;;;;
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; compiled natively in SBCL via `cl/formal/mandrill-formal-kernels.asd` with
;;;; ZERO ACL2 runtime packages loaded.

(in-package "MANDRILL-FORMAL-KERNELS")

;;; 1. Policy Predicates & Constants ------------------------------------------

(defun cron-max-offset-secs-excl ()
  "Exclusive upper magnitude bound (seconds per 24-hour day = 86400) for `FixedOffsetZone`."
  (declare (xargs :guard t :verify-guards t))
  86400)

(defun cron-offset-valid-p (offset-secs)
  "T iff `offset-secs` is an integer strictly within `(-86400, +86400)`."
  (declare (xargs :guard t :verify-guards t))
  (if (and (integerp offset-secs)
           (< (- (cron-max-offset-secs-excl)) offset-secs)
           (< offset-secs (cron-max-offset-secs-excl)))
      t
    nil))

(defun cron-day-match-p (day-match)
  "Valid `DayMatch` variants: `:either` or `:both`."
  (declare (xargs :guard t :verify-guards t))
  (if (or (eq day-match :either)
          (eq day-match :both))
      t
    nil))

(defun cron-gap-policy-p (gap-policy)
  "Valid DST `GapPolicy` variants: `:skip`, `:push-forward`, or `:error`."
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal gap-policy '(:skip :push-forward :error))
      t
    nil))

(defun cron-overlap-policy-p (overlap-policy)
  "Valid DST `OverlapPolicy` variants: `:first`, `:second`, `:both`, or `:error`."
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal overlap-policy '(:first :second :both :error))
      t
    nil))

(defun cron-missed-policy-p (missed-policy)
  "Valid `MissedOccurrencePolicy` variants: `:skip`, `:coalesce`, or `:catch-up`."
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal missed-policy '(:skip :coalesce :catch-up))
      t
    nil))

;;; 2. Complete Cron Policy Validator -----------------------------------------

(defun validate-cron-policy-kernel
    (day-match fixed-offset-secs gap-policy overlap-policy
     missed-policy max-search-steps max-occurrences)
  "Validate complete `effect::Cron` evaluation policy:
- `day-match`: `:either` | `:both`
- `fixed-offset-secs`: integer with `|offset-secs| < 86400`
- `gap-policy`: `:skip` | `:push-forward` | `:error`
- `overlap-policy`: `:first` | `:second` | `:both` | `:error`
- `missed-policy`: `:skip` | `:coalesce` | `:catch-up`
- `max-search-steps`: strictly positive integer (`> 0`)
- `max-occurrences`: strictly positive integer (`> 0`)
Returns `(:ok (list ...))` or `(:err reason-keyword)`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (cron-day-match-p day-match))
     (list :err :invalid-day-match))
    ((not (cron-offset-valid-p fixed-offset-secs))
     (list :err :invalid-fixed-offset))
    ((not (cron-gap-policy-p gap-policy))
     (list :err :invalid-gap-policy))
    ((not (cron-overlap-policy-p overlap-policy))
     (list :err :invalid-overlap-policy))
    ((not (cron-missed-policy-p missed-policy))
     (list :err :invalid-missed-policy))
    ((not (posp max-search-steps))
     (list :err :non-positive-max-search-steps))
    ((not (posp max-occurrences))
     (list :err :non-positive-max-occurrences))
    (t
     (list :ok (list day-match fixed-offset-secs gap-policy overlap-policy
                     missed-policy max-search-steps max-occurrences)))))

;;; 3. Occurrence Monotonicity & DST Transition Resolution --------------------

(defun cron-occurrence-monotonic-p (after next)
  "T iff both `after` and `next` are integers and `next` is strictly later (`next > after`)."
  (declare (xargs :guard t :verify-guards t))
  (if (and (integerp after)
           (integerp next)
           (> next after))
      t
    nil))

(defun cron-resolve-local-gap (gap-policy pushed-instant)
  "Resolve a nonexistent DST spring-forward local time according to `gap-policy`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (and (cron-gap-policy-p gap-policy) (integerp pushed-instant)))
     (list :err :invalid-arg))
    ((eq gap-policy :skip)
     (list :skip))
    ((eq gap-policy :push-forward)
     (list :emit (list pushed-instant)))
    (t
     (list :err :dst-gap))))

(defun cron-resolve-local-overlap (overlap-policy earlier later)
  "Resolve an ambiguous DST fall-back local time (`earlier <= later`) according to `overlap-policy`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (and (cron-overlap-policy-p overlap-policy)
               (integerp earlier)
               (integerp later)
               (<= earlier later)))
     (list :err :invalid-arg))
    ((eq overlap-policy :first)
     (list :emit (list earlier)))
    ((eq overlap-policy :second)
     (list :emit (list later)))
    ((eq overlap-policy :both)
     (list :emit (list earlier later)))
    (t
     (list :err :dst-overlap))))

;;; 4. Bounded Search Step (`CronSearchBudget` Termination + Monotonicity) ----

(defun cron-int-list-p (xs)
  (declare (xargs :guard t :verify-guards t))
  (if (atom xs)
      (null xs)
    (and (integerp (car xs))
         (cron-int-list-p (cdr xs)))))

(defun cron-bounded-search-aux (after candidates remaining-steps used)
  (declare (xargs :guard (and (integerp after)
                              (cron-int-list-p candidates)
                              (natp remaining-steps)
                              (natp used))
                  :measure (nfix remaining-steps)
                  :verify-guards t))
  (cond
    ((atom candidates)
     (list :not-found used))
    ((not (posp remaining-steps))
     (list :budget-exhausted used))
    ((> (car candidates) after)
     (list :found (car candidates) (+ used 1)))
    (t
     (cron-bounded-search-aux after
                              (cdr candidates)
                              (- remaining-steps 1)
                              (+ used 1)))))

(defun cron-bounded-search-step (after candidates max-search-steps)
  "Search `candidates` for the first instant strictly `> after`, consuming at most
`max-search-steps` steps (`CronSearchBudget`).
Returns `(:found next steps-used)`, `(:not-found steps-used)`,
`(:budget-exhausted steps-used)`, or `(:err :invalid-arg)`."
  (declare (xargs :guard t :verify-guards t))
  (if (not (and (integerp after)
                (cron-int-list-p candidates)
                (posp max-search-steps)))
      (list :err :invalid-arg)
    (cron-bounded-search-aux after candidates max-search-steps 0)))
