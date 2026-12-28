;;;; cl/formal/kernels/fiber-span-context-kernel.lisp
;;;;
;;;; Domain 24: Guard-verified pure ANSI-CL Fiber-Local Active Span Context
;;;; Stack kernel.
;;;;
;;;; Models the fiber-local W3C trace/span context stack used to correlate
;;;; nested spans across fiber brackets, propagate active `(trace-hi, trace-lo)`
;;;; into logs/EventRing submissions, resolve explicit vs. inherited parent
;;;; `traceparent` headers, isolate forked child fiber snapshots, and guarantee
;;;; exact stack restoration + non-hijacking of business `Exit` values across
;;;; all 5 `Exit` channels (`:succeeded`, `:failed`, `:defected`,
;;;; `:interrupted`, `:finalization-failed`) as well as best-effort / OTel-off
;;;; degradation.
;;;;
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; compiled natively into SBCL via `kernel-compat.lisp` with ZERO ACL2
;;;; runtime dependencies.

(in-package "MANDRILL-FORMAL-KERNELS")

;;; 1. Constants & Span Context Entry Record ---------------------------------

(defun fsc-u64-limit ()
  "Exclusive upper bound `2^64` for unsigned 64-bit trace/span identifiers."
  (declare (xargs :guard t :verify-guards t))
  18446744073709551616)

(defun fsc-entry-p (entry)
  "5-tuple `(handle trace-hi trace-lo span-id traceparent)` representing one
   active span frame on a fiber-local span context stack."
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp entry)
       (equal (len entry) 5)
       (posp (nth 0 entry))
       (natp (nth 1 entry))
       (< (nth 1 entry) (fsc-u64-limit))
       (natp (nth 2 entry))
       (< (nth 2 entry) (fsc-u64-limit))
       (natp (nth 3 entry))
       (< (nth 3 entry) (fsc-u64-limit))
       (stringp (nth 4 entry))))

(defun make-fsc-entry (handle trace-hi trace-lo span-id traceparent)
  "Construct a validated 5-tuple fiber span context entry."
  (declare (xargs :guard (and (posp handle)
                              (natp trace-hi)
                              (< trace-hi (fsc-u64-limit))
                              (natp trace-lo)
                              (< trace-lo (fsc-u64-limit))
                              (natp span-id)
                              (< span-id (fsc-u64-limit))
                              (stringp traceparent))
                  :verify-guards t))
  (list handle trace-hi trace-lo span-id traceparent))

(defun fsc-entry-handle (entry)
  (declare (xargs :guard (fsc-entry-p entry) :verify-guards t))
  (nth 0 entry))

(defun fsc-entry-trace-hi (entry)
  (declare (xargs :guard (fsc-entry-p entry) :verify-guards t))
  (nth 1 entry))

(defun fsc-entry-trace-lo (entry)
  (declare (xargs :guard (fsc-entry-p entry) :verify-guards t))
  (nth 2 entry))

(defun fsc-entry-span-id (entry)
  (declare (xargs :guard (fsc-entry-p entry) :verify-guards t))
  (nth 3 entry))

(defun fsc-entry-traceparent (entry)
  (declare (xargs :guard (fsc-entry-p entry) :verify-guards t))
  (nth 4 entry))

;;; 2. Fiber-Local Span Context Stack Operations -----------------------------

(defun fsc-stack-p (stack)
  "Proper list of validated `fsc-entry-p` frames (innermost span at `car`)."
  (declare (xargs :guard t :verify-guards t))
  (if (atom stack)
      (null stack)
    (and (fsc-entry-p (car stack))
         (fsc-stack-p (cdr stack)))))

(local
 (defthm fsc-stack-p-car-entry
   (implies (and (fsc-stack-p stack) (consp stack))
            (fsc-entry-p (car stack)))))

(local
 (defthm fsc-stack-p-cdr-stack
   (implies (and (fsc-stack-p stack) (consp stack))
            (fsc-stack-p (cdr stack)))))

(defun fsc-push (entry stack)
  "Push `entry` onto `stack` when both are valid; otherwise preserve `stack`
   if valid or return `nil`."
  (declare (xargs :guard t :verify-guards t))
  (cond ((and (fsc-entry-p entry) (fsc-stack-p stack))
         (cons entry stack))
        ((fsc-stack-p stack)
         stack)
        (t nil)))

(defun fsc-pop (stack)
  "Pop the innermost span entry from `stack`, returning `nil` if empty/invalid."
  (declare (xargs :guard t :verify-guards t))
  (if (and (fsc-stack-p stack) (consp stack))
      (cdr stack)
    nil))

(defun fsc-current (stack)
  "Return the innermost active span entry on `stack`, or `nil` if empty/invalid."
  (declare (xargs :guard t :verify-guards t))
  (if (and (fsc-stack-p stack) (consp stack))
      (car stack)
    nil))

(defun fsc-active-trace-ids (stack)
  "Return `(trace-hi trace-lo)` of the innermost active span, or `(0 0)`."
  (declare (xargs :guard t :verify-guards t))
  (if (and (fsc-stack-p stack) (consp stack))
      (list (fsc-entry-trace-hi (car stack))
            (fsc-entry-trace-lo (car stack)))
    (list 0 0)))

(defun fsc-resolve-parent-traceparent (explicit-tp stack)
  "Resolve parent `traceparent`: prefer non-empty `explicit-tp`, else inherit
   from the innermost active span on `stack`, else return empty string `\"\"`."
  (declare (xargs :guard t :verify-guards t))
  (cond ((and (stringp explicit-tp) (> (length explicit-tp) 0))
         explicit-tp)
        ((and (fsc-stack-p stack) (consp stack))
         (fsc-entry-traceparent (car stack)))
        (t "")))

(defun fsc-fork-snapshot (parent-stack)
  "Snapshot `parent-stack` for a forked child fiber (persistent/immutable list
   sharing preserves parent context while isolating subsequent child mutations)."
  (declare (xargs :guard t :verify-guards t))
  (if (fsc-stack-p parent-stack)
      parent-stack
    nil))

;;; 3. Exit Classification & Span Bracket Transition -------------------------

(defun fsc-exit-kind-p (k)
  "All 5 `Effect` `Exit` outcome channels."
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal k '(:succeeded
                        :failed
                        :defected
                        :interrupted
                        :finalization-failed))
      t
    nil))

(defun fsc-span-end-status (exit-kind)
  "Map `Exit` channel to OTel span end status: `:ok` iff `:succeeded`, else `:error`."
  (declare (xargs :guard t :verify-guards t))
  (if (eq exit-kind :succeeded)
      :ok
    :error))

(defun fsc-bracket-step (start-ok-p entry stack body-exit)
  "Single span bracket lifecycle step returning the 4-tuple
   `(body-stack end-status post-stack returned-exit)`.
   - When `start-ok-p` holds and `entry`/`stack` are valid: body executes on
     `(cons entry stack)`, span ends with `(fsc-span-end-status body-exit)`,
     stack is restored to `stack`, and `body-exit` is returned unmodified.
   - Otherwise (best-effort / OTel disabled): body executes on unchanged
     `stack` (or `nil` if invalid), no span end is emitted (`:none`), stack
     remains unchanged, and `body-exit` is returned unmodified."
  (declare (xargs :guard t :verify-guards t))
  (if (and start-ok-p (fsc-entry-p entry) (fsc-stack-p stack))
      (list (cons entry stack)
            (fsc-span-end-status body-exit)
            stack
            body-exit)
    (let ((safe-stack (if (fsc-stack-p stack) stack nil)))
      (list safe-stack
            :none
            safe-stack
            body-exit))))
