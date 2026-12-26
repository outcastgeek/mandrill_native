;;;; cl/formal/models/workflow-cluster-eventlog-proofs.lisp
;;;;
;;;; Domain 23 (Engines 5, 6, 7): Inductive proofs over
;;;; `cl/formal/kernels/effect-engines-kernel.lisp` covering:
;;;;   1. Workflow replay determinism, idempotent activity execution, & LIFO compensation
;;;;   2. Cluster `ActivationLease` single-owner generation fencing & expiry rejection
;;;;   3. EventLog monotonic sequence, dedup, atomic projection checkpoint, & compaction permit
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/effect-engines-kernel")
(include-book "arithmetic-3/bind-free/top" :dir :system)

;;; ===========================================================================
;;; Part 1: Workflow Replay Determinism, Idempotent Activity, & LIFO Compensation
;;; ===========================================================================

(defthm wce-wf-replay-policy-valid-iff
  (iff (mandrill-formal-kernels::eng-wf-replay-policy-valid-p max-steps max-history)
       (and (posp max-steps) (posp max-history))))

(defthm wce-wf-activity-idempotent-hit-iff
  (iff (mandrill-formal-kernels::eng-wf-activity-idempotent-hit-p recorded-p)
       (equal recorded-p t)))

;;; Workflow state: `(list status history exec-count comp-stack)`
;;; `history` is an alist `((key . result) ...)`
;;; `comp-stack` is a LIFO list of compensation keys (most recent at `car`)
(defun wce-wf-make (status history exec-count comp-stack)
  (list status history exec-count comp-stack))

(defun wce-wf-status (wf) (nth 0 wf))
(defun wce-wf-history (wf) (nth 1 wf))
(defun wce-wf-exec-count (wf) (nth 2 wf))
(defun wce-wf-comp-stack (wf) (nth 3 wf))

(defun wce-wf-initial ()
  (wce-wf-make (mandrill-formal-kernels::eng-wf-running) nil 0 nil))

(defun wce-wf-run-activity (wf key fresh-result comp-id)
  "Run or replay activity `key`. Returns `(cons result next-wf)`.
On recorded journal hit, returns the exact recorded result without executing (`exec-count` unchanged)."
  (let* ((entry (assoc-equal key (wce-wf-history wf)))
         (hit-p (mandrill-formal-kernels::eng-wf-activity-idempotent-hit-p
                 (if entry t nil))))
    (if hit-p
        (cons (cdr entry) wf)
      (cons fresh-result
            (wce-wf-make (wce-wf-status wf)
                         (cons (cons key fresh-result) (wce-wf-history wf))
                         (+ 1 (nfix (wce-wf-exec-count wf)))
                         (cons comp-id (wce-wf-comp-stack wf)))))))

(defthm wce-wf-replay-hit-returns-exact-recorded-result
  (implies (assoc-equal key (wce-wf-history wf))
           (equal (car (wce-wf-run-activity wf key fresh-result comp-id))
                  (cdr (assoc-equal key (wce-wf-history wf))))))

(defthm wce-wf-replay-hit-does-not-reexecute
  (implies (assoc-equal key (wce-wf-history wf))
           (and (equal (cdr (wce-wf-run-activity wf key fresh-result comp-id)) wf)
                (equal (wce-wf-exec-count
                        (cdr (wce-wf-run-activity wf key fresh-result comp-id)))
                       (wce-wf-exec-count wf)))))

(defthm wce-wf-run-twice-is-idempotent
  (implies (and (not (assoc-equal key (wce-wf-history wf)))
                (natp (wce-wf-exec-count wf)))
           (let* ((r1 (wce-wf-run-activity wf key res1 comp1))
                  (wf1 (cdr r1))
                  (r2 (wce-wf-run-activity wf1 key res2 comp2)))
             (and (equal (car r1) res1)
                  (equal (car r2) res1)
                  (equal (wce-wf-exec-count wf1) (+ 1 (wce-wf-exec-count wf)))
                  (equal (wce-wf-exec-count (cdr r2)) (wce-wf-exec-count wf1))
                  (equal (cdr r2) wf1)))))

;;; LIFO compensation ordering
(defun wce-wf-record-comps (comps stack)
  "Record compensations onto `stack` as activities succeed in forward order."
  (cond
    ((endp comps) stack)
    (t (wce-wf-record-comps (cdr comps) (cons (car comps) stack)))))

(defun wce-wf-drain-comps (stack)
  "Execute compensations from top of stack to bottom (LIFO)."
  (cond
    ((endp stack) nil)
    (t (cons (car stack) (wce-wf-drain-comps (cdr stack))))))

(defun wce-wf-rev (lst)
  (cond
    ((endp lst) nil)
    (t (append (wce-wf-rev (cdr lst)) (list (car lst))))))

(defthm wce-wf-drain-comps-is-identity-on-true-list
  (implies (true-listp stack)
           (equal (wce-wf-drain-comps stack) stack)))

(defthm wce-wf-record-comps-is-revappend
  (equal (wce-wf-record-comps comps stack)
         (append (wce-wf-rev comps) stack)))

(defthm wce-wf-compensations-run-in-exact-lifo-reverse-order
  (equal (wce-wf-drain-comps (wce-wf-record-comps comps nil))
         (wce-wf-rev comps)))

(defun wce-wf-fail-and-compensate (wf)
  "Transition failed workflow to `Compensated (3)` after draining its compensation stack."
  (cons (wce-wf-drain-comps (wce-wf-comp-stack wf))
        (wce-wf-make (mandrill-formal-kernels::eng-wf-compensated)
                     (wce-wf-history wf)
                     (wce-wf-exec-count wf)
                     nil)))

(defthm wce-wf-fail-and-compensate-drains-stack-and-sets-compensated
  (and (equal (wce-wf-status (cdr (wce-wf-fail-and-compensate wf)))
              (mandrill-formal-kernels::eng-wf-compensated))
       (equal (wce-wf-comp-stack (cdr (wce-wf-fail-and-compensate wf)))
              nil)))

;;; ===========================================================================
;;; Part 2: Cluster `ActivationLease` Single-Owner Generation Fencing
;;; ===========================================================================

(defthm wce-cluster-lease-valid-iff
  (iff (mandrill-formal-kernels::eng-cluster-lease-valid-p
        owner-gen active-gen now-ms expires-ms)
       (and (posp owner-gen)
            (posp active-gen)
            (equal owner-gen active-gen)
            (natp now-ms)
            (natp expires-ms)
            (< now-ms expires-ms))))

(defthm wce-cluster-stale-generation-always-rejected
  (implies (and (integerp owner-gen)
                (integerp active-gen)
                (< owner-gen active-gen))
           (equal (mandrill-formal-kernels::eng-cluster-lease-valid-p
                   owner-gen active-gen now-ms expires-ms)
                  nil)))

(defthm wce-cluster-expired-lease-always-rejected
  (implies (and (natp now-ms)
                (natp expires-ms)
                (>= now-ms expires-ms))
           (equal (mandrill-formal-kernels::eng-cluster-lease-valid-p
                   owner-gen active-gen now-ms expires-ms)
                  nil)))

(defthm wce-cluster-single-owner-uniqueness
  (implies (and (mandrill-formal-kernels::eng-cluster-lease-valid-p
                 gen1 active-gen now1 exp1)
                (mandrill-formal-kernels::eng-cluster-lease-valid-p
                 gen2 active-gen now2 exp2))
           (equal gen1 gen2))
  :rule-classes nil)

;;; Cluster lease state: `(list active-gen owner-id expires-ms)`
(defun wce-lease-make (active-gen owner-id expires-ms)
  (list active-gen owner-id expires-ms))

(defun wce-lease-gen (l) (nth 0 l))
(defun wce-lease-owner (l) (nth 1 l))
(defun wce-lease-expires (l) (nth 2 l))

(defun wce-lease-inv-p (l)
  (and (posp (wce-lease-gen l))
       (natp (wce-lease-expires l))))

(defun wce-lease-transfer (l new-owner new-expires)
  "Transfer entity activation to `new-owner` by strictly bumping `active-gen`."
  (wce-lease-make (+ 1 (wce-lease-gen l))
                  new-owner
                  (nfix new-expires)))

(defun wce-lease-transfer-trace (l transfers)
  (cond
    ((endp transfers) l)
    (t (wce-lease-transfer-trace
        (wce-lease-transfer l (caar transfers) (cdar transfers))
        (cdr transfers)))))

(defthm wce-lease-transfer-invalidates-all-older-generations
  (implies (and (wce-lease-inv-p l)
                (integerp old-gen)
                (<= old-gen (wce-lease-gen l)))
           (let ((next-l (wce-lease-transfer l new-owner new-expires)))
             (and (wce-lease-inv-p next-l)
                  (< old-gen (wce-lease-gen next-l))
                  (equal (mandrill-formal-kernels::eng-cluster-lease-valid-p
                          old-gen (wce-lease-gen next-l) now-ms (wce-lease-expires next-l))
                         nil)))))

(defthm wce-lease-transfer-trace-strictly-fences-prior-epochs
  (implies (and (wce-lease-inv-p l)
                (consp transfers)
                (integerp old-gen)
                (<= old-gen (wce-lease-gen l)))
           (let ((final-l (wce-lease-transfer-trace l transfers)))
             (and (wce-lease-inv-p final-l)
                  (< old-gen (wce-lease-gen final-l))
                  (equal (mandrill-formal-kernels::eng-cluster-lease-valid-p
                          old-gen (wce-lease-gen final-l) now-ms (wce-lease-expires final-l))
                         nil)))))

;;; ===========================================================================
;;; Part 3: EventLog Monotonic Seq, Dedup, Projection Checkpoint & Compaction
;;; ===========================================================================

(defthm wce-evlog-seq-monotonic-iff
  (iff (mandrill-formal-kernels::eng-eventlog-seq-monotonic-p prev-seq next-seq)
       (and (natp prev-seq)
            (natp next-seq)
            (equal next-seq (+ 1 prev-seq)))))

(defthm wce-evlog-compaction-allowed-iff
  (iff (mandrill-formal-kernels::eng-eventlog-compaction-allowed-p
        compact-up-to min-retained has-permit-p)
       (and (equal has-permit-p t)
            (natp compact-up-to)
            (natp min-retained)
            (<= compact-up-to min-retained))))

;;; EventLog state: `(list head-seq entries seen-ids proj-checkpoint min-retained)`
;;; `entries` is a list of `(seq . event-id)` stored newest-first (`car` has highest seq).
(defun wce-evlog-make (head-seq entries seen-ids proj-checkpoint min-retained)
  (list head-seq entries seen-ids proj-checkpoint min-retained))

(defun wce-evlog-head (st) (nth 0 st))
(defun wce-evlog-entries (st) (nth 1 st))
(defun wce-evlog-seen (st) (nth 2 st))
(defun wce-evlog-checkpoint (st) (nth 3 st))
(defun wce-evlog-min-retained (st) (nth 4 st))

(defun wce-evlog-entries-ordered-p (entries upper-bound)
  "True iff every `(seq . id)` in `entries` has strictly descending `seq` with `1 <= seq <= upper-bound`."
  (cond
    ((endp entries) (null entries))
    (t (and (consp (car entries))
            (posp (caar entries))
            (<= (caar entries) upper-bound)
            (wce-evlog-entries-ordered-p (cdr entries) (- (caar entries) 1))))))

(defthm wce-evlog-entries-ordered-monotone-bound
  (implies (and (wce-evlog-entries-ordered-p entries b1)
                (natp b1)
                (natp b2)
                (<= b1 b2))
           (wce-evlog-entries-ordered-p entries b2)))

(defun wce-evlog-inv-p (st)
  (and (natp (wce-evlog-head st))
       (wce-evlog-entries-ordered-p (wce-evlog-entries st) (wce-evlog-head st))
       (true-listp (wce-evlog-seen st))
       (natp (wce-evlog-checkpoint st))
       (<= (wce-evlog-checkpoint st) (wce-evlog-head st))
       (natp (wce-evlog-min-retained st))))

(defun wce-evlog-initial ()
  (wce-evlog-make 0 nil nil 0 0))

(defun wce-evlog-append (st event-id)
  "Append `event-id` with next monotonic sequence, or no-op if `event-id` was already seen."
  (if (member-equal event-id (wce-evlog-seen st))
      st
    (let ((next-seq (+ 1 (nfix (wce-evlog-head st)))))
      (wce-evlog-make next-seq
                      (cons (cons next-seq event-id) (wce-evlog-entries st))
                      (cons event-id (wce-evlog-seen st))
                      (wce-evlog-checkpoint st)
                      (wce-evlog-min-retained st)))))

(defun wce-evlog-advance-checkpoint (st target-seq)
  "Advance projection checkpoint monotonically up to `head-seq`."
  (if (and (natp target-seq)
           (<= (wce-evlog-checkpoint st) target-seq)
           (<= target-seq (wce-evlog-head st)))
      (wce-evlog-make (wce-evlog-head st)
                      (wce-evlog-entries st)
                      (wce-evlog-seen st)
                      target-seq
                      (wce-evlog-min-retained st))
    st))

(defun wce-evlog-filter-ge (entries cutoff)
  "Retain all entries with `seq >= cutoff`."
  (cond
    ((endp entries) nil)
    ((and (consp (car entries))
          (natp (caar entries))
          (>= (caar entries) cutoff))
     (cons (car entries) (wce-evlog-filter-ge (cdr entries) cutoff)))
    (t (wce-evlog-filter-ge (cdr entries) cutoff))))

(defthm wce-evlog-filter-ge-preserves-ordered
  (implies (and (wce-evlog-entries-ordered-p entries upper)
                (natp upper))
           (wce-evlog-entries-ordered-p (wce-evlog-filter-ge entries cutoff) upper)))

(defthm wce-evlog-filter-ge-keeps-entries-at-or-above-cutoff
  (implies (and (member-equal e entries)
                (consp e)
                (natp (car e))
                (natp cutoff)
                (>= (car e) cutoff))
           (member-equal e (wce-evlog-filter-ge entries cutoff))))

(defun wce-evlog-compact (st compact-up-to has-permit-p)
  "Compact entries strictly below `compact-up-to` ONLY if `eng-eventlog-compaction-allowed-p`."
  (if (mandrill-formal-kernels::eng-eventlog-compaction-allowed-p
       compact-up-to (wce-evlog-min-retained st) has-permit-p)
      (wce-evlog-make (wce-evlog-head st)
                      (wce-evlog-filter-ge (wce-evlog-entries st) compact-up-to)
                      (wce-evlog-seen st)
                      (wce-evlog-checkpoint st)
                      (wce-evlog-min-retained st))
    st))

(defthm wce-evlog-initial-satisfies-inv
  (wce-evlog-inv-p (wce-evlog-initial)))

(defthm wce-evlog-append-new-advances-seq-monotonically
  (implies (and (wce-evlog-inv-p st)
                (not (member-equal event-id (wce-evlog-seen st))))
           (let ((next (wce-evlog-append st event-id)))
             (and (wce-evlog-inv-p next)
                  (mandrill-formal-kernels::eng-eventlog-seq-monotonic-p
                   (wce-evlog-head st) (wce-evlog-head next))
                  (equal (len (wce-evlog-entries next))
                         (+ 1 (len (wce-evlog-entries st))))))))

(defthm wce-evlog-append-duplicate-is-idempotent
  (implies (member-equal event-id (wce-evlog-seen st))
           (and (equal (wce-evlog-append st event-id) st)
                (equal (len (wce-evlog-entries (wce-evlog-append st event-id)))
                       (len (wce-evlog-entries st))))))

(defthm wce-evlog-advance-checkpoint-preserves-inv-and-monotonicity
  (implies (wce-evlog-inv-p st)
           (let ((next (wce-evlog-advance-checkpoint st target-seq)))
             (and (wce-evlog-inv-p next)
                  (<= (wce-evlog-checkpoint st) (wce-evlog-checkpoint next))
                  (<= (wce-evlog-checkpoint next) (wce-evlog-head next))))))

(defthm wce-evlog-compact-without-permit-is-noop
  (equal (wce-evlog-compact st compact-up-to nil) st))

(defthm wce-evlog-compact-preserves-inv
  (implies (wce-evlog-inv-p st)
           (wce-evlog-inv-p (wce-evlog-compact st compact-up-to has-permit-p))))

(defthm wce-evlog-compact-never-deletes-above-min-retained
  (implies (and (wce-evlog-inv-p st)
                (member-equal e (wce-evlog-entries st))
                (consp e)
                (natp (car e))
                (>= (car e) (wce-evlog-min-retained st)))
           (member-equal e
                         (wce-evlog-entries
                          (wce-evlog-compact st compact-up-to has-permit-p)))))

;;; Combined EventLog trace invariant
(defun wce-evlog-step (st ev)
  (cond
    ((equal (car ev) :append)
     (wce-evlog-append st (nth 1 ev)))
    ((equal (car ev) :checkpoint)
     (wce-evlog-advance-checkpoint st (nth 1 ev)))
    ((equal (car ev) :compact)
     (wce-evlog-compact st (nth 1 ev) (nth 2 ev)))
    (t st)))

(defun wce-evlog-trace (st events)
  (cond
    ((endp events) st)
    (t (wce-evlog-trace (wce-evlog-step st (car events)) (cdr events)))))

(defthm wce-evlog-step-preserves-inv-and-monotonicity
  (implies (wce-evlog-inv-p st)
           (let ((next (wce-evlog-step st ev)))
             (and (wce-evlog-inv-p next)
                  (<= (wce-evlog-head st) (wce-evlog-head next))
                  (<= (wce-evlog-checkpoint st) (wce-evlog-checkpoint next))))))

(defthm wce-evlog-trace-preserves-inv-and-monotonicity
  (implies (wce-evlog-inv-p st)
           (let ((final (wce-evlog-trace st events)))
             (and (wce-evlog-inv-p final)
                  (<= (wce-evlog-head st) (wce-evlog-head final))
                  (<= (wce-evlog-checkpoint st) (wce-evlog-checkpoint final))
                  (<= (wce-evlog-checkpoint final) (wce-evlog-head final))))))
