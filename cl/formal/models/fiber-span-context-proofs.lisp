;;;; cl/formal/models/fiber-span-context-proofs.lisp
;;;;
;;;; Domain 24 Inductive Proofs over
;;;; `cl/formal/kernels/fiber-span-context-kernel.lisp`:
;;;; - Stack well-formedness preservation across `fsc-push`, `fsc-pop`,
;;;;   `fsc-fork-snapshot`, and arbitrary inductive push/pop traces
;;;; - Exact LIFO restoration (`pop(push(e, s)) == s`, `current(push(e, s)) == e`)
;;;; - Span bracket exact stack restoration across ALL 5 `Exit` channels
;;;;   (`:succeeded`, `:failed`, `:defected`, `:interrupted`, `:finalization-failed`)
;;;; - Span bracket NEVER hijacks the business `Exit` value
;;;; - Best-effort / OTel-disabled mode preserves stack and emits `:none`
;;;; - Nested outer/inner bracket restoration
;;;; - Innermost active `(trace-hi, trace-lo)` correlation & empty `(0 0)` fallback
;;;; - Explicit-over-inherited `traceparent` resolution & root `""` fallback
;;;; - Fork snapshot active-context preservation & parent isolation under child
;;;;   push/pop mutations
;;;; - Exact `:ok` iff `:succeeded`, `:error` for all other 4 `Exit` channels
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/fiber-span-context-kernel")

;;; 1. Core Stack Invariants -------------------------------------------------

(defthm fsc-push-preserves-stack-p
  (mandrill-formal-kernels::fsc-stack-p
   (mandrill-formal-kernels::fsc-push entry stack)))

(defthm fsc-pop-preserves-stack-p
  (mandrill-formal-kernels::fsc-stack-p
   (mandrill-formal-kernels::fsc-pop stack)))

(defthm fsc-pop-of-push-restores-exact-stack
  (implies (and (mandrill-formal-kernels::fsc-entry-p entry)
                (mandrill-formal-kernels::fsc-stack-p stack))
           (equal (mandrill-formal-kernels::fsc-pop
                   (mandrill-formal-kernels::fsc-push entry stack))
                  stack)))

(defthm fsc-current-of-push-is-entry
  (implies (and (mandrill-formal-kernels::fsc-entry-p entry)
                (mandrill-formal-kernels::fsc-stack-p stack))
           (equal (mandrill-formal-kernels::fsc-current
                   (mandrill-formal-kernels::fsc-push entry stack))
                  entry)))

;;; 2. Bracket Lifecycle & All-5-Exit Guarantees -----------------------------

(defthm fsc-bracket-restores-exact-stack-all-5-exits
  (implies (and (mandrill-formal-kernels::fsc-stack-p stack)
                (mandrill-formal-kernels::fsc-exit-kind-p body-exit))
           (equal (nth 2 (mandrill-formal-kernels::fsc-bracket-step
                          start-ok-p entry stack body-exit))
                  stack)))

(defthm fsc-bracket-never-hijacks-business-exit
  (equal (nth 3 (mandrill-formal-kernels::fsc-bracket-step
                 start-ok-p entry stack body-exit))
         body-exit))

(defthm fsc-best-effort-preserves-stack-and-emits-no-end
  (implies (and (not start-ok-p)
                (mandrill-formal-kernels::fsc-stack-p stack))
           (and (equal (nth 0 (mandrill-formal-kernels::fsc-bracket-step
                               start-ok-p entry stack body-exit))
                       stack)
                (equal (nth 1 (mandrill-formal-kernels::fsc-bracket-step
                               start-ok-p entry stack body-exit))
                       :none)
                (equal (nth 2 (mandrill-formal-kernels::fsc-bracket-step
                               start-ok-p entry stack body-exit))
                       stack)
                (equal (nth 3 (mandrill-formal-kernels::fsc-bracket-step
                               start-ok-p entry stack body-exit))
                       body-exit))))

(defthm fsc-nested-bracket-restores-outer-span
  (implies (and (mandrill-formal-kernels::fsc-entry-p outer)
                (mandrill-formal-kernels::fsc-entry-p inner)
                (mandrill-formal-kernels::fsc-stack-p stack)
                (mandrill-formal-kernels::fsc-exit-kind-p inner-exit)
                (mandrill-formal-kernels::fsc-exit-kind-p outer-exit))
           (let* ((outer-step (mandrill-formal-kernels::fsc-bracket-step
                               t outer stack outer-exit))
                  (outer-body-stack (nth 0 outer-step))
                  (inner-step (mandrill-formal-kernels::fsc-bracket-step
                               t inner outer-body-stack inner-exit))
                  (inner-body-stack (nth 0 inner-step))
                  (inner-post-stack (nth 2 inner-step))
                  (outer-post-stack (nth 2 outer-step)))
             (and (equal (mandrill-formal-kernels::fsc-current inner-body-stack)
                         inner)
                  (equal inner-post-stack outer-body-stack)
                  (equal (mandrill-formal-kernels::fsc-current inner-post-stack)
                         outer)
                  (equal outer-post-stack stack)))))

;;; 3. Active Trace Correlation & Parent Traceparent Resolution --------------

(defthm fsc-active-trace-ids-correlates-with-innermost-span
  (implies (and (mandrill-formal-kernels::fsc-entry-p entry)
                (mandrill-formal-kernels::fsc-stack-p stack))
           (equal (mandrill-formal-kernels::fsc-active-trace-ids
                   (mandrill-formal-kernels::fsc-push entry stack))
                  (list (mandrill-formal-kernels::fsc-entry-trace-hi entry)
                        (mandrill-formal-kernels::fsc-entry-trace-lo entry)))))

(defthm fsc-active-trace-ids-zero-when-empty
  (equal (mandrill-formal-kernels::fsc-active-trace-ids nil)
         (list 0 0)))

(defthm fsc-resolve-parent-prefers-explicit-over-inherited
  (implies (and (stringp explicit-tp)
                (> (length explicit-tp) 0))
           (equal (mandrill-formal-kernels::fsc-resolve-parent-traceparent
                   explicit-tp stack)
                  explicit-tp)))

(defthm fsc-resolve-parent-inherits-active-when-empty
  (implies (and (mandrill-formal-kernels::fsc-entry-p entry)
                (mandrill-formal-kernels::fsc-stack-p stack))
           (equal (mandrill-formal-kernels::fsc-resolve-parent-traceparent
                   "" (mandrill-formal-kernels::fsc-push entry stack))
                  (mandrill-formal-kernels::fsc-entry-traceparent entry))))

(defthm fsc-resolve-parent-empty-when-root
  (equal (mandrill-formal-kernels::fsc-resolve-parent-traceparent "" nil)
         ""))

;;; 4. Fork Snapshot Preservation & Child Isolation --------------------------

(defthm fsc-fork-snapshot-preserves-active-context-and-isolates-child
  (implies (and (mandrill-formal-kernels::fsc-stack-p parent-stack)
                (mandrill-formal-kernels::fsc-entry-p child-entry))
           (let* ((child-init (mandrill-formal-kernels::fsc-fork-snapshot parent-stack))
                  (child-pushed (mandrill-formal-kernels::fsc-push child-entry child-init))
                  (child-popped (mandrill-formal-kernels::fsc-pop child-pushed)))
             (and (mandrill-formal-kernels::fsc-stack-p child-init)
                  (equal child-init parent-stack)
                  (equal (mandrill-formal-kernels::fsc-current child-init)
                         (mandrill-formal-kernels::fsc-current parent-stack))
                  (equal (mandrill-formal-kernels::fsc-active-trace-ids child-init)
                         (mandrill-formal-kernels::fsc-active-trace-ids parent-stack))
                  (equal (mandrill-formal-kernels::fsc-current child-pushed)
                         child-entry)
                  (equal child-popped parent-stack)))))

;;; 5. Exact Span End Status Across All 5 Exit Channels ----------------------

(defthm fsc-span-end-status-exact-for-all-5-exits
  (and (equal (mandrill-formal-kernels::fsc-span-end-status :succeeded) :ok)
       (equal (mandrill-formal-kernels::fsc-span-end-status :failed) :error)
       (equal (mandrill-formal-kernels::fsc-span-end-status :defected) :error)
       (equal (mandrill-formal-kernels::fsc-span-end-status :interrupted) :error)
       (equal (mandrill-formal-kernels::fsc-span-end-status :finalization-failed) :error)
       (implies (mandrill-formal-kernels::fsc-exit-kind-p k)
                (equal (equal (mandrill-formal-kernels::fsc-span-end-status k) :ok)
                       (equal k :succeeded)))))

;;; 6. Inductive Multi-Depth Bracket Trace Preservation ----------------------

(defun fsc-run-bracket-trace (ops stack)
  "Inductively execute a sequence of `(start-ok-p entry body-exit)` bracket steps."
  (if (atom ops)
      stack
    (let* ((op (car ops))
           (start-ok-p (nth 0 op))
           (entry (nth 1 op))
           (body-exit (nth 2 op))
           (step (mandrill-formal-kernels::fsc-bracket-step
                  start-ok-p entry stack body-exit))
           (post-stack (nth 2 step)))
      (fsc-run-bracket-trace (cdr ops) post-stack))))

(defthm fsc-bracket-trace-restores-exact-stack
  (implies (mandrill-formal-kernels::fsc-stack-p stack)
           (equal (fsc-run-bracket-trace ops stack)
                  stack)))
