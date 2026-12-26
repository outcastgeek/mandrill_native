;;;; cl/formal/models/rpc-reactivity-proofs.lisp
;;;;
;;;; Domain 23 (Engine 8 + Schedule & Opt-In Budget): Inductive proofs over
;;;; `cl/formal/kernels/effect-engines-kernel.lisp` covering:
;;;;   1. RPC bounded envelope framing & stream cancellation linearity
;;;;   2. Reactivity acyclic depth-bounded invalidation propagation & hydration policies
;;;;   3. `PreparedSchedule` bounded attempt execution & zero-cost opt-in budgeting
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/effect-engines-kernel")
(include-book "arithmetic-3/bind-free/top" :dir :system)

;;; ===========================================================================
;;; Part 1: RPC Bounded Envelope Framing & Stream Cancellation Linearity
;;; ===========================================================================

(defthm rrx-rpc-envelope-valid-iff
  (iff (mandrill-formal-kernels::eng-rpc-envelope-valid-p
        kind version payload-bytes max-payload-bytes)
       (and (natp kind)
            (<= kind 4)
            (posp version)
            (natp payload-bytes)
            (natp max-payload-bytes)
            (<= payload-bytes max-payload-bytes))))

(defthm rrx-rpc-oversized-payload-always-rejected
  (implies (and (natp payload-bytes)
                (natp max-payload-bytes)
                (> payload-bytes max-payload-bytes))
           (equal (mandrill-formal-kernels::eng-rpc-envelope-valid-p
                   kind version payload-bytes max-payload-bytes)
                  nil)))

(defthm rrx-rpc-invalid-kind-or-version-rejected
  (and (equal (mandrill-formal-kernels::eng-rpc-envelope-valid-p 5 1 0 1024) nil)
       (equal (mandrill-formal-kernels::eng-rpc-envelope-valid-p 0 0 0 1024) nil)))

;;; RPC Stream Call state: `(list status active-streams chunks-delivered)`
;;; `status` in `{:open, :ended, :cancelled}`
(defun rrx-rpc-make (status active-streams chunks)
  (list status active-streams chunks))

(defun rrx-rpc-status (st) (nth 0 st))
(defun rrx-rpc-active-streams (st) (nth 1 st))
(defun rrx-rpc-chunks (st) (nth 2 st))

(defun rrx-rpc-initial ()
  (rrx-rpc-make :open 1 0))

(defun rrx-rpc-inv-p (st)
  (and (natp (rrx-rpc-chunks st))
       (or (and (equal (rrx-rpc-status st) :open)
                (equal (rrx-rpc-active-streams st) 1))
           (and (or (equal (rrx-rpc-status st) :ended)
                    (equal (rrx-rpc-status st) :cancelled))
                (equal (rrx-rpc-active-streams st) 0)))))

(defun rrx-rpc-step (st kind version payload-bytes max-payload-bytes)
  "Apply one RPC envelope to a stream call. Returns `(cons accepted-p next-st)`."
  (if (not (mandrill-formal-kernels::eng-rpc-envelope-valid-p
            kind version payload-bytes max-payload-bytes))
      (cons nil st)
    (cond
      ((equal kind (mandrill-formal-kernels::eng-rpc-stream-chunk))
       (if (equal (rrx-rpc-status st) :open)
           (cons t (rrx-rpc-make :open 1 (+ 1 (nfix (rrx-rpc-chunks st)))))
         (cons nil st)))
      ((equal kind (mandrill-formal-kernels::eng-rpc-stream-end))
       (if (equal (rrx-rpc-status st) :open)
           (cons t (rrx-rpc-make :ended 0 (rrx-rpc-chunks st)))
         (cons nil st)))
      ((equal kind (mandrill-formal-kernels::eng-rpc-cancel))
       (if (equal (rrx-rpc-status st) :open)
           (cons t (rrx-rpc-make :cancelled 0 (rrx-rpc-chunks st)))
         (cons nil st)))
      (t
       ;; Request / Response envelopes leave stream call state intact
       (cons t st)))))

(defun rrx-rpc-trace (st frames max-payload-bytes)
  "Each frame is `(list kind version payload-bytes)`."
  (cond
    ((endp frames) st)
    (t (rrx-rpc-trace
        (cdr (rrx-rpc-step st
                           (nth 0 (car frames))
                           (nth 1 (car frames))
                           (nth 2 (car frames))
                           max-payload-bytes))
        (cdr frames)
        max-payload-bytes))))

(defthm rrx-rpc-initial-satisfies-inv
  (rrx-rpc-inv-p (rrx-rpc-initial)))

(defthm rrx-stream-closed-rejects-chunks
  (implies (or (equal (rrx-rpc-status st) :ended)
               (equal (rrx-rpc-status st) :cancelled))
           (let ((res (rrx-rpc-step st
                                    (mandrill-formal-kernels::eng-rpc-stream-chunk)
                                    version payload-bytes max-payload-bytes)))
             (and (equal (car res) nil)
                  (equal (cdr res) st)
                  (equal (rrx-rpc-chunks (cdr res)) (rrx-rpc-chunks st))))))

(defthm rrx-rpc-cancel-zeroes-active-streams
  (implies (and (rrx-rpc-inv-p st)
                (mandrill-formal-kernels::eng-rpc-envelope-valid-p
                 (mandrill-formal-kernels::eng-rpc-cancel)
                 version payload-bytes max-payload-bytes))
           (let ((next (cdr (rrx-rpc-step st
                                          (mandrill-formal-kernels::eng-rpc-cancel)
                                          version payload-bytes max-payload-bytes))))
             (and (equal (rrx-rpc-active-streams next) 0)
                  (not (equal (rrx-rpc-status next) :open))))))

(defthm rrx-rpc-step-preserves-inv
  (implies (rrx-rpc-inv-p st)
           (rrx-rpc-inv-p (cdr (rrx-rpc-step st kind version payload-bytes max-payload-bytes)))))

(defthm rrx-rpc-closed-remains-closed-across-any-trace
  (implies (and (rrx-rpc-inv-p st)
                (not (equal (rrx-rpc-status st) :open)))
           (let ((final (rrx-rpc-trace st frames max-payload-bytes)))
             (and (equal (rrx-rpc-status final) (rrx-rpc-status st))
                  (equal (rrx-rpc-active-streams final) 0)
                  (equal (rrx-rpc-chunks final) (rrx-rpc-chunks st))))))

(defthm rrx-rpc-trace-preserves-linearity-invariant
  (implies (rrx-rpc-inv-p st)
           (rrx-rpc-inv-p (rrx-rpc-trace st frames max-payload-bytes))))

;;; ===========================================================================
;;; Part 2: Reactivity Acyclic Invalidation Propagation & Hydration Consistency
;;; ===========================================================================

(defthm rrx-invalidation-step-strictly-increases-rev
  (< (nfix rev)
     (mandrill-formal-kernels::eng-reactivity-invalidation-step rev))
  :rule-classes (:rewrite :linear))

(defthm rrx-reactivity-depth-valid-iff
  (iff (mandrill-formal-kernels::eng-reactivity-depth-valid-p depth max-depth)
       (and (natp depth) (posp max-depth) (<= depth max-depth))))

(defthm rrx-hydration-policy-valid-iff
  (iff (mandrill-formal-kernels::eng-hydration-policy-valid-p p)
       (or (equal p 0) (equal p 1) (equal p 2))))

;;; Reactive node revision store: alist `((node . rev) ...)`
(defun rrx-rev-lookup (node revs)
  (cond
    ((atom revs) 0)
    ((and (consp (car revs)) (equal (caar revs) node))
     (nfix (cdar revs)))
    (t (rrx-rev-lookup node (cdr revs)))))

(defthm rrx-rev-lookup-natp
  (natp (rrx-rev-lookup node revs))
  :rule-classes (:rewrite :type-prescription))

(defun rrx-rev-bump (node revs)
  "Bump revision of `node` using `eng-reactivity-invalidation-step`."
  (cond
    ((atom revs)
     (list (cons node (mandrill-formal-kernels::eng-reactivity-invalidation-step 0))))
    ((and (consp (car revs)) (equal (caar revs) node))
     (cons (cons node
                 (mandrill-formal-kernels::eng-reactivity-invalidation-step (cdar revs)))
           (cdr revs)))
    (t (cons (car revs) (rrx-rev-bump node (cdr revs))))))

(defthm rrx-rev-lookup-of-bump
  (equal (rrx-rev-lookup k (rrx-rev-bump node revs))
         (if (equal k node)
             (+ 1 (rrx-rev-lookup node revs))
           (rrx-rev-lookup k revs))))

(defun rrx-dag-children (node dag)
  (let ((entry (assoc-equal node dag)))
    (if entry (cdr entry) nil)))

;;; Mutual recursion for depth-bounded acyclic DAG invalidation propagation
(mutual-recursion
 (defun rrx-propagate-node (node dag revs depth max-depth)
   (declare (xargs :measure (make-ord 1 (+ 1 (nfix (- (nfix max-depth) (nfix depth)))) 1)))
   (if (not (mandrill-formal-kernels::eng-reactivity-depth-valid-p depth max-depth))
       revs
     (let ((revs1 (rrx-rev-bump node revs)))
       (if (equal depth max-depth)
           revs1
         (rrx-propagate-list (rrx-dag-children node dag)
                             dag
                             revs1
                             (+ 1 depth)
                             max-depth)))))

 (defun rrx-propagate-list (nodes dag revs depth max-depth)
   (declare (xargs :measure (make-ord 1 (+ 1 (nfix (- (nfix max-depth) (nfix depth))))
                                      (+ 2 (len nodes)))))
   (cond
     ((endp nodes) revs)
     ((not (mandrill-formal-kernels::eng-reactivity-depth-valid-p depth max-depth))
      revs)
     (t (rrx-propagate-list
         (cdr nodes)
         dag
         (rrx-propagate-node (car nodes) dag revs depth max-depth)
         depth
         max-depth)))))

(defun rrx-propagate-flag (flag node nodes dag revs depth max-depth)
  (declare (xargs :measure
                  (if (equal flag :node)
                      (make-ord 1 (+ 1 (nfix (- (nfix max-depth) (nfix depth)))) 1)
                    (make-ord 1 (+ 1 (nfix (- (nfix max-depth) (nfix depth))))
                              (+ 2 (len nodes))))))
  (if (equal flag :node)
      (if (not (mandrill-formal-kernels::eng-reactivity-depth-valid-p depth max-depth))
          revs
        (let ((revs1 (rrx-rev-bump node revs)))
          (if (equal depth max-depth)
              revs1
            (rrx-propagate-flag :list nil (rrx-dag-children node dag)
                                dag revs1 (+ 1 depth) max-depth))))
    (cond
      ((endp nodes) revs)
      ((not (mandrill-formal-kernels::eng-reactivity-depth-valid-p depth max-depth))
       revs)
      (t (list (rrx-propagate-flag :node (car nodes) nil dag revs depth max-depth)
               (rrx-propagate-flag :list nil (cdr nodes) dag
                                   (rrx-propagate-node (car nodes) dag revs depth max-depth)
                                   depth max-depth))))))

(defthm rrx-propagate-monotone-flag
  (if (equal flag :node)
      (<= (rrx-rev-lookup k revs)
          (rrx-rev-lookup k (rrx-propagate-node node dag revs depth max-depth)))
    (<= (rrx-rev-lookup k revs)
        (rrx-rev-lookup k (rrx-propagate-list nodes dag revs depth max-depth))))
  :hints (("Goal" :induct (rrx-propagate-flag flag node nodes dag revs depth max-depth)))
  :rule-classes nil)

(defthm rrx-propagate-node-monotone-all-nodes
  (<= (rrx-rev-lookup k revs)
      (rrx-rev-lookup k (rrx-propagate-node node dag revs depth max-depth)))
  :hints (("Goal" :use ((:instance rrx-propagate-monotone-flag (flag :node)))))
  :rule-classes (:rewrite :linear))

(defthm rrx-propagate-list-monotone-all-nodes
  (<= (rrx-rev-lookup k revs)
      (rrx-rev-lookup k (rrx-propagate-list nodes dag revs depth max-depth)))
  :hints (("Goal" :use ((:instance rrx-propagate-monotone-flag (flag :list)))))
  :rule-classes (:rewrite :linear))

(defthm rrx-propagate-strictly-bumps-root
  (implies (mandrill-formal-kernels::eng-reactivity-depth-valid-p depth max-depth)
           (< (rrx-rev-lookup node revs)
              (rrx-rev-lookup node (rrx-propagate-node node dag revs depth max-depth))))
  :hints (("Goal" :expand ((rrx-propagate-node node dag revs depth max-depth))))
  :rule-classes (:rewrite :linear))

(defun rrx-list-member-induct (nodes dag revs depth max-depth)
  (cond
    ((endp nodes) revs)
    (t (rrx-list-member-induct
        (cdr nodes)
        dag
        (rrx-propagate-node (car nodes) dag revs depth max-depth)
        depth
        max-depth))))

(defthm rrx-propagate-list-bumps-member
  (implies (and (member-equal child nodes)
                (mandrill-formal-kernels::eng-reactivity-depth-valid-p depth max-depth))
           (< (rrx-rev-lookup child revs)
              (rrx-rev-lookup child (rrx-propagate-list nodes dag revs depth max-depth))))
  :hints (("Goal" :induct (rrx-list-member-induct nodes dag revs depth max-depth)))
  :rule-classes (:rewrite :linear))

(defthm rrx-propagate-bumps-direct-children
  (implies (and (natp depth)
                (posp max-depth)
                (< depth max-depth)
                (member-equal child (rrx-dag-children node dag)))
           (< (rrx-rev-lookup child revs)
              (rrx-rev-lookup child (rrx-propagate-node node dag revs depth max-depth))))
  :hints (("Goal"
           :expand ((rrx-propagate-node node dag revs depth max-depth))
           :use ((:instance rrx-propagate-list-bumps-member
                            (nodes (rrx-dag-children node dag))
                            (revs (rrx-rev-bump node revs))
                            (depth (+ 1 depth))))))
  :rule-classes (:rewrite :linear))

(defthm rrx-propagate-halts-beyond-max-depth
  (implies (and (natp depth)
                (posp max-depth)
                (> depth max-depth))
           (equal (rrx-propagate-node node dag revs depth max-depth) revs))
  :hints (("Goal" :expand ((rrx-propagate-node node dag revs depth max-depth)))))

;;; Hydration conflict resolution model
(defun rrx-resolve-hydration (policy local-val hydrated-val)
  "Deterministic hydration resolution returning `(cons status resolved-val)`."
  (cond
    ((not (mandrill-formal-kernels::eng-hydration-policy-valid-p policy))
     (cons :invalid-policy nil))
    ((equal local-val hydrated-val)
     (cons :ok local-val))
    ((equal policy (mandrill-formal-kernels::eng-hydr-keep-local))
     (cons :ok local-val))
    ((equal policy (mandrill-formal-kernels::eng-hydr-prefer-hydrated))
     (cons :ok hydrated-val))
    (t
     (cons :conflict nil))))

(defthm rrx-hydration-matching-values-always-consistent
  (implies (mandrill-formal-kernels::eng-hydration-policy-valid-p policy)
           (equal (rrx-resolve-hydration policy v v)
                  (cons :ok v))))

(defthm rrx-hydration-conflict-deterministic-policies
  (implies (not (equal local-val hydrated-val))
           (and (equal (rrx-resolve-hydration
                        (mandrill-formal-kernels::eng-hydr-keep-local)
                        local-val hydrated-val)
                       (cons :ok local-val))
                (equal (rrx-resolve-hydration
                        (mandrill-formal-kernels::eng-hydr-prefer-hydrated)
                        local-val hydrated-val)
                       (cons :ok hydrated-val))
                (equal (rrx-resolve-hydration
                        (mandrill-formal-kernels::eng-hydr-fail-on-conflict)
                        local-val hydrated-val)
                       (cons :conflict nil)))))

(defthm rrx-hydration-invalid-policy-fails-closed
  (implies (not (mandrill-formal-kernels::eng-hydration-policy-valid-p policy))
           (equal (rrx-resolve-hydration policy local-val hydrated-val)
                  (cons :invalid-policy nil))))

;;; ===========================================================================
;;; Part 3: `PreparedSchedule` Bounded Attempts & Zero-Cost Opt-In Budgeting
;;; ===========================================================================

(defthm rrx-schedule-attempt-allowed-iff
  (iff (mandrill-formal-kernels::eng-schedule-attempt-allowed-p attempt max-attempts)
       (and (natp attempt) (posp max-attempts) (< attempt max-attempts))))

(defun rrx-sched-step (attempts max-attempts)
  (if (mandrill-formal-kernels::eng-schedule-attempt-allowed-p attempts max-attempts)
      (+ 1 attempts)
    attempts))

(defun rrx-sched-run-n (n attempts max-attempts)
  (cond
    ((zp n) attempts)
    (t (rrx-sched-run-n (- n 1)
                        (rrx-sched-step attempts max-attempts)
                        max-attempts))))

(defthm rrx-schedule-at-max-attempts-always-rejected
  (implies (posp max-attempts)
           (and (equal (mandrill-formal-kernels::eng-schedule-attempt-allowed-p
                        max-attempts max-attempts)
                       nil)
                (equal (rrx-sched-step max-attempts max-attempts)
                       max-attempts))))

(defthm rrx-schedule-never-exceeds-max-attempts
  (implies (and (natp attempts)
                (posp max-attempts)
                (<= attempts max-attempts))
           (and (natp (rrx-sched-run-n n attempts max-attempts))
                (<= (rrx-sched-run-n n attempts max-attempts) max-attempts))))

;;; Zero-cost opt-in engine allocation
(defthm rrx-optin-zero-cost-iff
  (iff (mandrill-formal-kernels::eng-optin-zero-cost-p enabled-p allocated-bytes)
       (and (booleanp enabled-p)
            (natp allocated-bytes)
            (or enabled-p (equal allocated-bytes 0)))))

(defthm rrx-optin-disabled-nonzero-allocation-rejected
  (implies (posp allocated-bytes)
           (equal (mandrill-formal-kernels::eng-optin-zero-cost-p nil allocated-bytes)
                  nil)))

(defun rrx-optin-alloc (enabled-p requested-bytes)
  "Allocate `requested-bytes` ONLY when opt-in engine `enabled-p` is `t`; strictly `0` otherwise."
  (if (and (booleanp enabled-p) enabled-p)
      (nfix requested-bytes)
    0))

(defun rrx-optin-total-alloc (engine-specs)
  "Sum allocations across a list of `(enabled-p . requested-bytes)` engine specs."
  (cond
    ((endp engine-specs) 0)
    (t (+ (rrx-optin-alloc (caar engine-specs) (cdar engine-specs))
          (rrx-optin-total-alloc (cdr engine-specs))))))

(defun rrx-all-disabled-p (engine-specs)
  (cond
    ((endp engine-specs) t)
    (t (and (equal (caar engine-specs) nil)
            (rrx-all-disabled-p (cdr engine-specs))))))

(defthm rrx-optin-disabled-allocates-strictly-zero
  (and (equal (rrx-optin-alloc nil requested-bytes) 0)
       (equal (mandrill-formal-kernels::eng-optin-zero-cost-p
               nil (rrx-optin-alloc nil requested-bytes))
              t)))

(defthm rrx-optin-total-allocation-zero-when-all-disabled
  (implies (rrx-all-disabled-p engine-specs)
           (equal (rrx-optin-total-alloc engine-specs) 0)))
