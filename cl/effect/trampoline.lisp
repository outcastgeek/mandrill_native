;;;; cl/effect/trampoline.lisp
;;;;
;;;; Iterative, heap-stack, stack-safe, cancellation-aware Effect trampoline,
;;;; cooperative cancellation tree, SBCL `sb-thread` fiber scheduler pulling Rust's
;;;; regional `PreparedQueue` event ring (ZERO foreign-thread callbacks), and Scope.

(in-package #:effect-internal)

;;; ---------------------------------------------------------------------------
;;; 4. Cooperative Cancellation Tree
;;; ---------------------------------------------------------------------------

(defstruct (cancellation-token (:constructor %make-cancellation-token))
  (lock (bt:make-lock "effect-cancel") :read-only t)
  (cancelled-p nil :type boolean)
  (children nil :type list)
  (listeners nil :type list)
  (next-listener-id 1 :type (integer 1 *)))

(defun make-cancellation-token ()
  (%make-cancellation-token))

(defun cancellation-cancelled-p (token)
  (bt:with-lock-held ((cancellation-token-lock token))
    (cancellation-token-cancelled-p token)))

(defun cancellation-child (parent)
  (let ((child (%make-cancellation-token)))
    (bt:with-lock-held ((cancellation-token-lock parent))
      (if (cancellation-token-cancelled-p parent)
          (setf (cancellation-token-cancelled-p child) t)
          (push child (cancellation-token-children parent))))
    child))

(defun cancellation-register-listener (token fn)
  "Register `fn` (0-arg) to fire on cancellation. Returns listener ID or NIL if already cancelled (calling `fn` immediately)."
  (let ((fire-now nil)
        (id nil))
    (bt:with-lock-held ((cancellation-token-lock token))
      (if (cancellation-token-cancelled-p token)
          (setf fire-now t)
          (progn
            (setf id (cancellation-token-next-listener-id token))
            (incf (cancellation-token-next-listener-id token))
            (push (cons id fn) (cancellation-token-listeners token)))))
    (when fire-now
      (ignore-errors (funcall fn)))
    id))

(defun cancellation-unregister-listener (token id)
  (when id
    (bt:with-lock-held ((cancellation-token-lock token))
      (setf (cancellation-token-listeners token)
            (delete id (cancellation-token-listeners token) :key #'car :test #'eql))))
  nil)

(defun cancellation-cancel (token)
  "Cancel `token`, firing all registered listeners and propagating recursively to all children."
  (let ((listeners nil)
        (children nil)
        (changed nil))
    (bt:with-lock-held ((cancellation-token-lock token))
      (unless (cancellation-token-cancelled-p token)
        (setf (cancellation-token-cancelled-p token) t
              changed t
              listeners (nreverse (cancellation-token-listeners token))
              children (nreverse (cancellation-token-children token))
              (cancellation-token-listeners token) nil
              (cancellation-token-children token) nil)))
    (when changed
      (dolist (entry listeners)
        (ignore-errors (funcall (cdr entry))))
      (dolist (child children)
        (cancellation-cancel child)))
    changed))

;;; ---------------------------------------------------------------------------
;;; 5. Effect AST Nodes & Continuation Frames (Heap-Allocated, Stack-Safe)
;;; ---------------------------------------------------------------------------

(defstruct (node-pure (:constructor ast-pure (value)))
  value)

(defstruct (node-fail (:constructor ast-fail (err)))
  err)

(defstruct (node-die (:constructor ast-die (message &optional defect-info)))
  message
  defect-info)

(defstruct (node-fin-failed (:constructor ast-fin-failed (message &optional fin-info)))
  message
  fin-info)

(defstruct (node-interrupt (:constructor ast-interrupt ())))

(defstruct (node-sync (:constructor ast-sync (thunk)))
  thunk)

(defstruct (node-ask-env (:constructor ast-ask-env ())))

(defstruct (node-provide (:constructor ast-provide (env effect)))
  env
  effect)

(defstruct (node-flat-map (:constructor ast-flat-map (source cont)))
  source
  cont)

(defstruct (node-fold-cause (:constructor ast-fold-cause (source on-exit)))
  source
  on-exit)

(defstruct (node-ensuring (:constructor ast-ensuring (source finalizer)))
  source
  finalizer)

(defstruct (node-uninterruptible (:constructor ast-uninterruptible (effect mask-p)))
  effect
  mask-p)

(defstruct (node-check-interrupt (:constructor ast-check-interrupt ())))

(defstruct (node-suspend-op (:constructor ast-suspend-op (submit-fn)))
  submit-fn)

(defstruct (node-suspend-wait (:constructor ast-suspend-wait (register-fn)))
  register-fn)

(defstruct (node-with-fiber-ctx (:constructor ast-with-fiber-ctx (fn)))
  fn)

(defstruct (node-with-span-ctx (:constructor ast-with-span-ctx (span-obj fsc-entry effect)))
  span-obj
  fsc-entry
  effect)

;; Continuation frames pushed onto the fiber's heap stack (O(1) Lisp stack depth!)
(defstruct k-flat-map cont)
(defstruct k-fold-cause on-exit)
(defstruct k-ensuring finalizer)
(defstruct k-ensuring-done primary-exit prev-depth)
(defstruct k-restore-env prev-env)
(defstruct k-restore-mask prev-depth)
(defstruct k-restore-spans prev-spans prev-quads)

;;; ---------------------------------------------------------------------------
;;; 6. Fiber & Cooperative `sb-thread` Scheduler
;;; ---------------------------------------------------------------------------

(defconstant +fiber-status-ready+     0)
(defconstant +fiber-status-running+   1)
(defconstant +fiber-status-suspended+ 2)
(defconstant +fiber-status-done+      3)

(defvar *global-fiber-id-lock* (bt:make-lock "effect-fiber-id"))
(defvar *global-next-fiber-id* 1)

(defun %next-fiber-id ()
  (bt:with-lock-held (*global-fiber-id-lock*)
    (prog1 *global-next-fiber-id*
      (incf *global-next-fiber-id*))))

(defstruct (fiber-state (:constructor %make-fiber-state))
  (id (%next-fiber-id) :type (integer 1 *) :read-only t)
  (started-at (get-internal-real-time) :read-only t)
  (lock (bt:make-lock "effect-fiber") :read-only t)
  (wake-cv (bt:make-condition-variable :name "effect-fiber-wake") :read-only t)
  (status :ready :type keyword) ; :ready :running :suspended :done
  (pending-op-id 0 :type (integer 0 *))
  current
  exit-val
  (stack nil :type list)
  env
  (active-spans nil :type list)
  (trace-quad-stack nil :type list)
  (uninterruptible-depth 0 :type fixnum)
  (cancel-token (make-cancellation-token))
  (scheduler nil)
  (result nil)
  (waiters nil :type list)
  (next-waiter-id 1 :type (integer 1 *)))

(defstruct pending-op
  fiber
  resume-once
  cancel-listener-id)

(defstruct (scheduler (:constructor %make-scheduler)
                      (:conc-name %sched-))
  (runtime-handle nil)
  (worker-count 1 :type (integer 1 *) :read-only t)
  (poll-batch-size 1 :type (integer 1 *) :read-only t)
  (poll-timeout-ms 1 :type (integer 1 *) :read-only t)
  (root-cancel (make-cancellation-token) :read-only t)
  (lock (bt:make-lock "effect-sched") :read-only t)
  (ready-cv (bt:make-condition-variable :name "effect-sched-ready") :read-only t)
  (ready-head nil :type list)
  (ready-tail nil :type list)
  (op-lock (bt:make-lock "effect-sched-ops") :read-only t)
  (op-table (make-hash-table :test 'eql) :read-only t)
  (fiber-lock (bt:make-lock "effect-sched-fibers") :read-only t)
  (active-fibers (make-hash-table :test 'eql) :read-only t)
  (next-op-id 1 :type (integer 1 *))
  (running-p nil :type boolean)
  (stop-requested-p nil :type boolean)
  (poller-thread nil)
  (worker-threads nil :type list)
  (unsolicited-handler nil)
  (otlp-handler nil))

(defun make-scheduler (runtime-handle worker-count poll-batch-size poll-timeout-ms)
  (unless (and (integerp worker-count) (>= worker-count 1))
    (error "scheduler worker-count must be >= 1, got ~S" worker-count))
  (unless (and (integerp poll-batch-size) (>= poll-batch-size 1))
    (error "scheduler poll-batch-size must be >= 1, got ~S" poll-batch-size))
  (unless (and (integerp poll-timeout-ms) (>= poll-timeout-ms 1))
    (error "scheduler poll-timeout-ms must be >= 1, got ~S" poll-timeout-ms))
  (%make-scheduler
   :runtime-handle runtime-handle
   :worker-count worker-count
   :poll-batch-size poll-batch-size
   :poll-timeout-ms poll-timeout-ms))

(defun scheduler-runtime-handle (sched)
  (%sched-runtime-handle sched))

(defun scheduler-root-cancel (sched)
  (%sched-root-cancel sched))

(defun scheduler-running-p (sched)
  (bt:with-lock-held ((%sched-lock sched))
    (%sched-running-p sched)))

(defun scheduler-register-unsolicited-handler (sched handler-fn)
  (bt:with-lock-held ((%sched-lock sched))
    (setf (%sched-unsolicited-handler sched) handler-fn))
  t)

(defun scheduler-register-otlp-handler (sched handler-fn)
  (bt:with-lock-held ((%sched-lock sched))
    (setf (%sched-otlp-handler sched) handler-fn))
  t)

(defun %fiber-trace-ids (fiber)
  (let* ((stack (fiber-active-fsc-stack fiber))
         (ids (mandrill-formal-kernels:fsc-active-trace-ids stack)))
    (values (or (first ids) 0) (or (second ids) 0))))

(defun %fiber-active-trace-quad (fiber)
  "Return `(values trace-hi trace-lo span-id parent-span-id)` for FIBER."
  (if (null fiber)
      (values 0 0 0 0)
      (let ((quads (fiber-state-trace-quad-stack fiber)))
        (if quads
            (let ((q (first quads)))
              (values (or (first q) 0)
                      (or (second q) 0)
                      (or (third q) 0)
                      (or (fourth q) 0)))
            (let ((stack (fiber-active-fsc-stack fiber)))
              (if (and (mandrill-formal-kernels:fsc-stack-p stack) (consp stack))
                  (let* ((top (first stack))
                         (ids (mandrill-formal-kernels:fsc-active-trace-ids stack)))
                    (values (or (first ids) 0)
                            (or (second ids) 0)
                            (or (mandrill-formal-kernels:fsc-entry-span-id top) 0)
                            0))
                  (values 0 0 0 0)))))))

(defun %fiber-push-span (fiber trace-hi trace-lo span-id &optional (parent-span-id 0 parent-supplied-p))
  "Push `(trace-hi trace-lo span-id parent-span-id)` onto FIBER's trace quad stack."
  (when fiber
    (bt:with-lock-held ((fiber-state-lock fiber))
      (let* ((prev (fiber-state-trace-quad-stack fiber))
             (parent-sid (if parent-supplied-p
                             (or parent-span-id 0)
                             (if prev (or (third (first prev)) 0) 0)))
             (quad (list (or trace-hi 0)
                         (or trace-lo 0)
                         (or span-id 0)
                         parent-sid)))
        (push quad (fiber-state-trace-quad-stack fiber))
        quad))))

(defun %fiber-pop-span (fiber)
  "Pop and return the innermost `(trace-hi trace-lo span-id parent-span-id)` quad from FIBER."
  (when fiber
    (bt:with-lock-held ((fiber-state-lock fiber))
      (pop (fiber-state-trace-quad-stack fiber)))))

(defun %scheduler-register-active-fiber (sched fiber)
  (when sched
    (bt:with-lock-held ((%sched-fiber-lock sched))
      (setf (gethash (fiber-state-id fiber) (%sched-active-fibers sched)) fiber))
    (let ((rt (%sched-runtime-handle sched)))
      (when (and rt (mandrill-ffi:otel-filter-allows
                     rt "effect::fiber" mandrill-ffi:+mandrill-otel-log-debug+))
        (multiple-value-bind (hi lo sid parent-sid) (%fiber-active-trace-quad fiber)
          (mandrill-ffi:otel-log-structured
           rt
           mandrill-ffi:+mandrill-otel-log-debug+
           "effect::fiber"
           "fiber.started"
           (format nil "fiber_id=~D" (fiber-state-id fiber))
           :trace-id-hi hi
           :trace-id-lo lo
           :span-id sid
           :parent-span-id parent-sid))))))

(defun %scheduler-unregister-active-fiber (sched fiber)
  (when sched
    (bt:with-lock-held ((%sched-fiber-lock sched))
      (remhash (fiber-state-id fiber) (%sched-active-fibers sched)))
    (let ((rt (%sched-runtime-handle sched)))
      (when (and rt (mandrill-ffi:otel-filter-allows
                     rt "effect::fiber" mandrill-ffi:+mandrill-otel-log-debug+))
        (multiple-value-bind (hi lo sid parent-sid) (%fiber-active-trace-quad fiber)
          (let ((age-ms (max 0 (floor (* 1000 (- (get-internal-real-time)
                                                 (fiber-state-started-at fiber)))
                                      internal-time-units-per-second))))
            (mandrill-ffi:otel-log-structured
             rt
             mandrill-ffi:+mandrill-otel-log-debug+
             "effect::fiber"
             "fiber.completed"
             (format nil "fiber_id=~D age_ms=~D" (fiber-state-id fiber) age-ms)
             :trace-id-hi hi
             :trace-id-lo lo
             :span-id sid
             :parent-span-id parent-sid)))))))

(defun scheduler-inflight-fibers (sched)
  "Snapshot all active in-flight CL fibers on SCHED as a list of
`(fid status-code pending-op-id age-ms trace-hi trace-lo span-depth)` tuples,
validated against ACL2 Domain 15 `mandrill-formal-kernels:ft-table-p`."
  (let ((now (get-internal-real-time))
        (fibers nil)
        (rows nil)
        (ft-tbl nil))
    (bt:with-lock-held ((%sched-fiber-lock sched))
      (maphash (lambda (_k f) (declare (ignore _k)) (push f fibers))
               (%sched-active-fibers sched)))
    (dolist (f fibers)
      (let ((fid (fiber-state-id f))
            (st-kw nil)
            (op-id 0)
            (span-depth 0))
        (bt:with-lock-held ((fiber-state-lock f))
          (setf st-kw (fiber-state-status f)
                op-id (fiber-state-pending-op-id f)
                span-depth (length (fiber-state-active-spans f))))
        (when (mandrill-formal-kernels:ft-status-p st-kw)
          (multiple-value-bind (hi lo) (%fiber-trace-ids f)
            (let ((tc (mandrill-formal-kernels:make-ert-trace-ctx hi lo 0))
                  (age-ms (max 0 (floor (* 1000 (- now (fiber-state-started-at f)))
                                        internal-time-units-per-second)))
                  (st-code (ecase st-kw
                             (:ready +fiber-status-ready+)
                             (:running +fiber-status-running+)
                             (:suspended +fiber-status-suspended+))))
              (setf ft-tbl (mandrill-formal-kernels:ft-register ft-tbl fid tc))
              (setf ft-tbl (mandrill-formal-kernels:ft-update ft-tbl fid st-kw op-id))
              (push (list fid st-code op-id age-ms hi lo span-depth) rows))))))
    (unless (mandrill-formal-kernels:ft-table-p ft-tbl)
      (error "Active CL fiber snapshot violated ACL2 ft-table-p"))
    (nreverse rows)))

(defun fiber-scheduler (fiber)
  (fiber-state-scheduler fiber))

(defun scheduler-next-op-id (sched)
  (bt:with-lock-held ((%sched-op-lock sched))
    (prog1 (%sched-next-op-id sched)
      (incf (%sched-next-op-id sched)))))

(defun %scheduler-enqueue-fiber (sched fiber)
  (let ((cell (cons fiber nil)))
    (bt:with-lock-held ((%sched-lock sched))
      (setf (fiber-state-status fiber) :ready)
      (if (null (%sched-ready-head sched))
          (setf (%sched-ready-head sched) cell
                (%sched-ready-tail sched) cell)
          (progn
            (setf (cdr (%sched-ready-tail sched)) cell
                  (%sched-ready-tail sched) cell)))
      (bt:condition-notify (%sched-ready-cv sched)))))

(defun %scheduler-pop-fiber (sched)
  (bt:with-lock-held ((%sched-lock sched))
    (loop
      (cond
        ((%sched-ready-head sched)
         (let ((fiber (car (%sched-ready-head sched))))
           (setf (%sched-ready-head sched) (cdr (%sched-ready-head sched)))
           (when (null (%sched-ready-head sched))
             (setf (%sched-ready-tail sched) nil))
           (return fiber)))
        ((%sched-stop-requested-p sched)
         (return nil))
        (t
         (bt:condition-wait (%sched-ready-cv sched) (%sched-lock sched)))))))

(defun fiber-id (fiber)
  (fiber-state-id fiber))

(defun fiber-status-code (fiber)
  (bt:with-lock-held ((fiber-state-lock fiber))
    (ecase (fiber-state-status fiber)
      (:ready     +fiber-status-ready+)
      (:running   +fiber-status-running+)
      (:suspended +fiber-status-suspended+)
      (:done      +fiber-status-done+))))

(defun fiber-result-if-done (fiber)
  (bt:with-lock-held ((fiber-state-lock fiber))
    (if (eq (fiber-state-status fiber) :done)
        (cons t (fiber-state-result fiber))
        (cons nil nil))))

(defun fiber-cancel-token (fiber)
  (fiber-state-cancel-token fiber))

(defun fiber-current-span (fiber)
  (caar (fiber-state-active-spans fiber)))

(defun fiber-active-fsc-stack (fiber)
  (mapcar #'cdr (fiber-state-active-spans fiber)))

(defun fiber-span-depth (fiber)
  (length (fiber-state-active-spans fiber)))

(defun fiber-interrupt (fiber)
  (cancellation-cancel (fiber-state-cancel-token fiber)))

(defun fiber-register-waiter (fiber fn)
  "Register 1-arg `fn` receiving final `Exit` when `fiber` finishes. Returns waiter-id or NIL if already done."
  (let ((done-p nil)
        (res nil)
        (id nil))
    (bt:with-lock-held ((fiber-state-lock fiber))
      (if (eq (fiber-state-status fiber) :done)
          (setf done-p t
                res (fiber-state-result fiber))
          (progn
            (setf id (fiber-state-next-waiter-id fiber))
            (incf (fiber-state-next-waiter-id fiber))
            (push (cons id fn) (fiber-state-waiters fiber)))))
    (when done-p
      (funcall fn res))
    id))

(defun fiber-unregister-waiter (fiber id)
  (when id
    (bt:with-lock-held ((fiber-state-lock fiber))
      (setf (fiber-state-waiters fiber)
            (delete id (fiber-state-waiters fiber) :key #'car :test #'eql))))
  nil)

(defun %fiber-complete (fiber final-exit)
  (let ((waiters nil)
        (sched (fiber-state-scheduler fiber)))
    (bt:with-lock-held ((fiber-state-lock fiber))
      (setf (fiber-state-status fiber) :done
            (fiber-state-pending-op-id fiber) 0
            (fiber-state-result fiber) final-exit
            waiters (nreverse (fiber-state-waiters fiber))
            (fiber-state-waiters fiber) nil)
      (bt:condition-notify (fiber-state-wake-cv fiber)))
    (when sched
      (let ((rt (%sched-runtime-handle sched)))
        (when rt
          (multiple-value-bind (tag payload) (inspect-exit final-exit)
            (when (or (eq tag :defected) (eq tag :finalization-failed))
              (multiple-value-bind (hi lo sid parent-sid) (%fiber-active-trace-quad fiber)
                (mandrill-ffi:otel-log-structured
                 rt
                 mandrill-ffi:+mandrill-otel-log-error+
                 "effect::fiber"
                 "fiber.defect"
                 (format nil "fiber_id=~D tag=~A error=~A"
                         (fiber-state-id fiber) tag payload)
                 :trace-id-hi hi
                 :trace-id-lo lo
                 :span-id sid
                 :parent-span-id parent-sid)))))))
    (%scheduler-unregister-active-fiber sched fiber)
    (dolist (entry waiters)
      (ignore-errors (funcall (cdr entry) final-exit)))
    final-exit))

(defun %fiber-resume-from-suspend (fiber outcome-kind payload)
  "Deliver suspended async/wait completion to `fiber` and re-enqueue or wake it."
  (let ((sched (fiber-state-scheduler fiber))
        (exit-val
          (ecase outcome-kind
            (:succeeded (make-exit-succeeded payload))
            (:failed (make-exit-failed payload))
            (:defected (make-exit-defected payload))
            (:interrupted (make-exit-interrupted))
            (:exit payload))))
    (bt:with-lock-held ((fiber-state-lock fiber))
      (setf (fiber-state-current fiber) nil
            (fiber-state-exit-val fiber) exit-val
            (fiber-state-pending-op-id fiber) 0
            (fiber-state-status fiber) :ready)
      (unless sched
        (bt:condition-notify (fiber-state-wake-cv fiber))))
    (when sched
      (%scheduler-enqueue-fiber sched fiber))))

(defun %make-once-resumer (fiber &optional on-win-cleanup)
  "Return an idempotent once-only resume closure `(lambda (outcome-kind payload) ...)`."
  (let ((gate-lock (bt:make-lock "effect-once"))
        (fired-p nil))
    (lambda (outcome-kind payload)
      (let ((won nil))
        (bt:with-lock-held (gate-lock)
          (unless fired-p
            (setf fired-p t
                  won t)))
        (when won
          (when on-win-cleanup
            (ignore-errors (funcall on-win-cleanup outcome-kind)))
          (%fiber-resume-from-suspend fiber outcome-kind payload))
        won))))

(defun %step-fiber (fiber)
  "Advance `fiber` iteratively on an explicit heap stack until `:done` or `:suspended`.
Returns `:done` or `:suspended`."
  (bt:with-lock-held ((fiber-state-lock fiber))
    (setf (fiber-state-status fiber) :running))
  (let ((current (fiber-state-current fiber))
        (exit-val (fiber-state-exit-val fiber))
        (stack (fiber-state-stack fiber)))
    (loop
      ;; Cooperative cancellation check on forward step when interruptible
      (when (and current
                 (zerop (fiber-state-uninterruptible-depth fiber))
                 (cancellation-cancelled-p (fiber-state-cancel-token fiber)))
        (setf current nil
              exit-val (make-exit-interrupted)))
      (cond
        (current
         (etypecase current
           (node-pure
            (setf exit-val (make-exit-succeeded (node-pure-value current))
                  current nil))
           (node-fail
            (setf exit-val (make-exit-failed (node-fail-err current))
                  current nil))
           (node-die
            (setf exit-val (make-exit-defected (node-die-message current)
                                               (node-die-defect-info current))
                  current nil))
           (node-fin-failed
            (setf exit-val (make-exit-finalization-failed (node-fin-failed-message current)
                                                          (node-fin-failed-fin-info current))
                  current nil))
           (node-interrupt
            (setf exit-val (make-exit-interrupted)
                  current nil))
           (node-ask-env
            (setf exit-val (make-exit-succeeded (fiber-state-env fiber))
                  current nil))
           (node-check-interrupt
            (if (and (zerop (fiber-state-uninterruptible-depth fiber))
                     (cancellation-cancelled-p (fiber-state-cancel-token fiber)))
                (setf exit-val (make-exit-interrupted)
                      current nil)
                (setf exit-val (make-exit-succeeded *coalton-unit*)
                      current nil)))
           (node-sync
            (handler-case
                (let ((val (coalton:call-coalton-function (node-sync-thunk current))))
                  (setf exit-val (make-exit-succeeded val)
                        current nil))
              (error (c)
                (setf exit-val (make-exit-defected (princ-to-string c))
                      current nil))))
           (node-with-fiber-ctx
            (handler-case
                (let ((next-eff (funcall (node-with-fiber-ctx-fn current) fiber)))
                  (setf current (unwrap-effect next-eff)
                        exit-val nil))
              (error (c)
                (setf exit-val (make-exit-defected (princ-to-string c))
                      current nil))))
           (node-provide
            (push (make-k-restore-env :prev-env (fiber-state-env fiber)) stack)
            (setf (fiber-state-env fiber) (node-provide-env current)
                  current (unwrap-effect (node-provide-effect current))))
           (node-with-span-ctx
            (let ((prev (fiber-state-active-spans fiber))
                  (prev-quads (fiber-state-trace-quad-stack fiber))
                  (entry (node-with-span-ctx-fsc-entry current))
                  (span-obj (node-with-span-ctx-span-obj current)))
              (push (make-k-restore-spans :prev-spans prev :prev-quads prev-quads) stack)
              (when (mandrill-formal-kernels:fsc-entry-p entry)
                (let* ((hi (mandrill-formal-kernels:fsc-entry-trace-hi entry))
                       (lo (mandrill-formal-kernels:fsc-entry-trace-lo entry))
                       (sid (mandrill-formal-kernels:fsc-entry-span-id entry))
                       (parent-sid (if prev-quads (or (third (first prev-quads)) 0) 0)))
                  (setf (fiber-state-active-spans fiber)
                        (cons (cons span-obj entry) prev))
                  (setf (fiber-state-trace-quad-stack fiber)
                        (cons (list hi lo sid parent-sid) prev-quads))))
              (setf current (unwrap-effect (node-with-span-ctx-effect current)))))
           (node-uninterruptible
            (push (make-k-restore-mask :prev-depth (fiber-state-uninterruptible-depth fiber)) stack)
            (if (node-uninterruptible-mask-p current)
                (incf (fiber-state-uninterruptible-depth fiber))
                (setf (fiber-state-uninterruptible-depth fiber) 0))
            (setf current (unwrap-effect (node-uninterruptible-effect current))))
           (node-flat-map
            (push (make-k-flat-map :cont (node-flat-map-cont current)) stack)
            (setf current (unwrap-effect (node-flat-map-source current))))
           (node-fold-cause
            (push (make-k-fold-cause :on-exit (node-fold-cause-on-exit current)) stack)
            (setf current (unwrap-effect (node-fold-cause-source current))))
           (node-ensuring
            (push (make-k-ensuring :finalizer (node-ensuring-finalizer current)) stack)
            (setf current (unwrap-effect (node-ensuring-source current))))
           (node-suspend-op
            (let ((sched (fiber-state-scheduler fiber))
                  (cancel-tok (fiber-state-cancel-token fiber))
                  (interruptible-p (zerop (fiber-state-uninterruptible-depth fiber))))
              (cond
                ((null sched)
                 (setf exit-val (make-exit-library-defect
                                 "missing_scheduler"
                                 "Async runtime operation requires an active FiberScheduler")
                       current nil))
                ;; ACL2 Domain 7 (`pre-cancelled-fiber-never-submits-ffi-op`):
                ;; never register or submit an FFI op when cancellation already fired!
                ((and interruptible-p (cancellation-cancelled-p cancel-tok))
                 (setf exit-val (make-exit-interrupted)
                       current nil))
                (t
                 (let* ((op-id (scheduler-next-op-id sched))
                        (rt-handle (%sched-runtime-handle sched))
                        (cancel-lid nil)
                        (submit-attempted-p nil)
                        (resume-once nil))
                   ;; Save trampoline state BEFORE exposing op-id to Rust EventRing!
                   (bt:with-lock-held ((fiber-state-lock fiber))
                     (setf (fiber-state-current fiber) nil
                           (fiber-state-exit-val fiber) nil
                           (fiber-state-stack fiber) stack
                           (fiber-state-pending-op-id fiber) op-id
                           (fiber-state-status fiber) :suspended))
                   (setf resume-once
                         (%make-once-resumer
                          fiber
                          (lambda (kind)
                            (declare (ignore kind))
                            (cancellation-unregister-listener cancel-tok cancel-lid)
                            (bt:with-lock-held ((%sched-op-lock sched))
                              (remhash op-id (%sched-op-table sched))))))
                   (let ((pending (make-pending-op :fiber fiber
                                                   :resume-once resume-once
                                                   :cancel-listener-id nil)))
                     ;; Register pending op BEFORE submitting to Rust so fast completions never race!
                     (bt:with-lock-held ((%sched-op-lock sched))
                       (setf (gethash op-id (%sched-op-table sched)) pending))
                     (when interruptible-p
                       (setf cancel-lid
                             (cancellation-register-listener
                              cancel-tok
                              (lambda ()
                                ;; Bidirectional Rust <-> CL cancellation: immediately cancel live Rust op_id
                                (when submit-attempted-p
                                  (ignore-errors (ffi-op-cancel rt-handle op-id)))
                                (funcall resume-once :interrupted nil))))
                       (setf (pending-op-cancel-listener-id pending) cancel-lid))
                     ;; Re-check cancellation in case cancel-tok fired synchronously during listener registration!
                     (unless (and interruptible-p (cancellation-cancelled-p cancel-tok))
                       (setf submit-attempted-p t)
                       (handler-case
                           (let ((status (funcall (node-suspend-op-submit-fn current)
                                                  (fiber-state-env fiber)
                                                  op-id)))
                             (cond
                               ((not (ffi-status-ok-p status))
                                (funcall resume-once :succeeded
                                         (%build-error-async-event op-id status)))
                               ((and interruptible-p (cancellation-cancelled-p cancel-tok))
                                ;; Cancellation raced concurrently during FFI submission: propagate cancel to Rust.
                                (ignore-errors (ffi-op-cancel rt-handle op-id)))))
                         (error (c)
                           (funcall resume-once :defected (princ-to-string c))))))
                   (return :suspended))))))
           (node-suspend-wait
            (let* ((cancel-tok (fiber-state-cancel-token fiber))
                   (interruptible-p (zerop (fiber-state-uninterruptible-depth fiber)))
                   (cleanup-hook nil)
                   (cancel-lid nil)
                   (resume-once nil))
              ;; Save trampoline state BEFORE registering waiter!
              (bt:with-lock-held ((fiber-state-lock fiber))
                (setf (fiber-state-current fiber) nil
                      (fiber-state-exit-val fiber) nil
                      (fiber-state-stack fiber) stack
                      (fiber-state-status fiber) :suspended))
              (setf resume-once
                    (%make-once-resumer
                     fiber
                     (lambda (kind)
                       (cancellation-unregister-listener cancel-tok cancel-lid)
                       (when cleanup-hook
                         (ignore-errors (funcall cleanup-hook kind))))))
              (handler-case
                  (setf cleanup-hook
                        (funcall (node-suspend-wait-register-fn current)
                                 resume-once
                                 fiber))
                (error (c)
                  (funcall resume-once :defected (princ-to-string c))))
              (when interruptible-p
                (setf cancel-lid
                      (cancellation-register-listener
                       cancel-tok
                       (lambda ()
                         (funcall resume-once :interrupted nil)))))
              (return :suspended)))))
        ;; No current node -> unwind `exit-val` against `stack`
        ((null stack)
         (setf (fiber-state-current fiber) nil
               (fiber-state-exit-val fiber) exit-val
               (fiber-state-stack fiber) nil)
         (%fiber-complete fiber exit-val)
         (return :done))
        (t
         (let ((frame (pop stack)))
           (etypecase frame
             (k-restore-env
              (setf (fiber-state-env fiber) (k-restore-env-prev-env frame)))
             (k-restore-spans
              (setf (fiber-state-active-spans fiber) (k-restore-spans-prev-spans frame)
                    (fiber-state-trace-quad-stack fiber) (k-restore-spans-prev-quads frame)))
             (k-restore-mask
              (setf (fiber-state-uninterruptible-depth fiber)
                    (k-restore-mask-prev-depth frame)))
             (k-flat-map
              (multiple-value-bind (tag payload) (inspect-exit exit-val)
                (when (eq tag :succeeded)
                  (handler-case
                      (let ((next-eff (coalton:call-coalton-function
                                       (k-flat-map-cont frame) payload)))
                        (setf current (unwrap-effect next-eff)
                              exit-val nil))
                    (error (c)
                      (setf exit-val (make-exit-defected (princ-to-string c))
                            current nil))))))
             (k-fold-cause
              (handler-case
                  (let ((next-eff (coalton:call-coalton-function
                                   (k-fold-cause-on-exit frame) exit-val)))
                    (setf current (unwrap-effect next-eff)
                          exit-val nil))
                (error (c)
                  (setf exit-val (make-exit-defected (princ-to-string c))
                        current nil))))
             (k-ensuring
              (let ((primary exit-val)
                    (prev-depth (fiber-state-uninterruptible-depth fiber)))
                (push (make-k-ensuring-done :primary-exit primary
                                            :prev-depth prev-depth)
                      stack)
                (incf (fiber-state-uninterruptible-depth fiber))
                (handler-case
                    (let ((fin-eff (coalton:call-coalton-function
                                    (k-ensuring-finalizer frame) primary)))
                      (setf current (unwrap-effect fin-eff)
                            exit-val nil))
                  (error (c)
                    (setf exit-val (make-exit-defected (princ-to-string c))
                          current nil)))))
             (k-ensuring-done
              (setf (fiber-state-uninterruptible-depth fiber)
                    (k-ensuring-done-prev-depth frame))
              (multiple-value-bind (tag _payload) (inspect-exit exit-val)
                (declare (ignore _payload))
                (if (eq tag :succeeded)
                    (setf exit-val (k-ensuring-done-primary-exit frame))
                    (setf exit-val
                          (build-ensuring-finalization-exit
                           (k-ensuring-done-primary-exit frame)
                           exit-val))))))))))))

(defun %drive-local-fiber-until-done (fiber)
  "Drive a standalone (non-scheduler) fiber synchronously on the current thread until `:done`."
  (loop
    (let ((state (%step-fiber fiber)))
      (when (eq state :done)
        (return (fiber-state-result fiber)))
      (bt:with-lock-held ((fiber-state-lock fiber))
        (loop while (eq (fiber-state-status fiber) :suspended)
              do (bt:condition-wait (fiber-state-wake-cv fiber)
                                    (fiber-state-lock fiber)))))))

(defun run-effect-sync-cancellable (eff env cancel-token)
  "Execute `eff` with environment `env` and explicit `cancel-token` on the calling thread."
  (let ((fiber (%make-fiber-state
                :current (unwrap-effect eff)
                :env env
                :cancel-token cancel-token
                :scheduler nil)))
    (%drive-local-fiber-until-done fiber)))

(defun run-effect-sync (eff env)
  "Execute `eff` synchronously with environment `env` and a fresh `CancellationToken`."
  (run-effect-sync-cancellable eff env (make-cancellation-token)))

(defun %release-orphaned-event-resource! (rt-handle kind flags op-id resource-id payload-len)
  "Release the exact Rust handle attached to an orphaned/cancelled async completion
using the ACL2 Domain 7 guard-verified kernel `orphan-event-cleanup-action`."
  (when rt-handle
    (let ((act (mandrill-formal-kernels:orphan-event-cleanup-action
                kind flags op-id resource-id payload-len)))
      (case act
        (:release-payload
         (ignore-errors (ffi-event-release-payload rt-handle resource-id)))
        (:release-http-client
         (ignore-errors (mandrill-ffi:effect-http-client-release rt-handle resource-id)))
        (:release-identity-outcome
         (ignore-errors (mandrill-ffi:identity-auth-outcome-release rt-handle resource-id)))
        (:release-sql-rowset
         (ignore-errors (mandrill-ffi:sql-rowset-release rt-handle resource-id)))
        (:rollback-sql-tx
         (ignore-errors (mandrill-ffi:sql-tx-rollback rt-handle resource-id)))
        (:take-sql-exec-summary
         (ignore-errors (mandrill-ffi:sql-take-exec-summary rt-handle op-id)))
        (:take-sql-migration-plan
         (ignore-errors (mandrill-ffi:sql-take-migration-plan rt-handle resource-id)))
        (otherwise nil)))))

(defun %validate-event-trace-ctx (ev)
  "Validate W3C trace context `(trace-hi trace-lo span-id)` on `ev` via ACL2 Domain 15
`ert-subsystem-p`, `make-ert-trace-ctx`, `ert-trace-ctx-p`, and `ert-event-trace-ctx`.
Returns `(values ok-p trace-hi trace-lo)` with stack-allocated temporary tuples (0 heap churn)."
  (let* ((op-id (mandrill-ffi:runtime-event-op-id ev))
         (kind (mandrill-ffi:runtime-event-kind ev))
         (flags (mandrill-ffi:runtime-event-flags ev))
         (resource-id (mandrill-ffi:runtime-event-resource-id ev))
         (payload-len (mandrill-ffi:runtime-event-payload-len ev))
         (hi (mandrill-ffi:runtime-event-trace-id-hi ev))
         (lo (mandrill-ffi:runtime-event-trace-id-lo ev)))
    (if (and (integerp op-id) (> op-id 0)
             (integerp kind) (>= kind 0)
             (integerp flags) (>= flags 0)
             (integerp resource-id) (>= resource-id 0)
             (integerp payload-len) (>= payload-len 0)
             (integerp hi) (>= hi 0)
             (integerp lo) (>= lo 0)
             (mandrill-formal-kernels:ert-subsystem-p :runtime))
        (let ((tc (mandrill-formal-kernels:make-ert-trace-ctx hi lo 0)))
          (declare (dynamic-extent tc))
          (if (mandrill-formal-kernels:ert-trace-ctx-p tc)
              (let ((ert-ev (list op-id :runtime kind flags resource-id payload-len nil tc)))
                (declare (dynamic-extent ert-ev))
                (let ((ctx (mandrill-formal-kernels:ert-event-trace-ctx ert-ev)))
                  (values t
                          (mandrill-formal-kernels:ert-trace-hi ctx)
                          (mandrill-formal-kernels:ert-trace-lo ctx))))
              (values nil 0 0)))
        (values nil 0 0))))

(defun %scheduler-dispatch-event (sched ev)
  (let ((kind (mandrill-ffi:runtime-event-kind ev))
        (flags (mandrill-ffi:runtime-event-flags ev))
        (op-id (mandrill-ffi:runtime-event-op-id ev))
        (resource-id (mandrill-ffi:runtime-event-resource-id ev))
        (payload-len (mandrill-ffi:runtime-event-payload-len ev)))
    (cond
      ((= kind mandrill-ffi:+mandrill-event-lifespan-shutdown+)
       (cancellation-cancel (%sched-root-cancel sched))
       (bt:with-lock-held ((%sched-lock sched))
         (setf (%sched-stop-requested-p sched) t)
         (loop repeat (length (%sched-worker-threads sched)) do
           (bt:condition-notify (%sched-ready-cv sched)))))
      ((= kind mandrill-ffi:+mandrill-event-otel-export-request+)
       ;; OTLP HTTP export requests settle via `effect-http-transport-settle-pending`.
       ;; Route to the dedicated scheduler OTLP handler (if registered), falling back to
       ;; the unsolicited host handler so pure `cl/effect` + `cl/effect_otel` AND `cl/effect_ring`/`cl/mer` all work.
       (let ((handler (bt:with-lock-held ((%sched-lock sched))
                        (or (%sched-otlp-handler sched)
                            (%sched-unsolicited-handler sched)))))
         (when handler
           (ignore-errors (funcall handler ev)))))
      ((= kind mandrill-ffi:+mandrill-event-cms-capability-call+)
       ;; Reverse CMS capability calls settle via `cms-complete-capability-call`.
       (let ((handler (bt:with-lock-held ((%sched-lock sched))
                        (%sched-unsolicited-handler sched))))
         (when handler
           (ignore-errors (funcall handler ev)))))
      ((> op-id 0)
       (multiple-value-bind (trace-ok-p _hi _lo) (%validate-event-trace-ctx ev)
         (declare (ignore _hi _lo))
         (if (not trace-ok-p)
             ;; Impossible/malformed EventRing trace context -> fail closed and release any attached handle.
             (%release-orphaned-event-resource!
              (%sched-runtime-handle sched) kind flags op-id resource-id payload-len)
             (let ((pending nil))
               (bt:with-lock-held ((%sched-op-lock sched))
                 (setf pending (gethash op-id (%sched-op-table sched)))
                 (when pending
                   (remhash op-id (%sched-op-table sched))))
               (if pending
                   (let ((async-ev (%build-coalton-async-event ev)))
                     (unless (funcall (pending-op-resume-once pending) :succeeded async-ev)
                       ;; Late completion after fiber already cancelled/interrupted -> exact typed Rust release!
                       (%release-orphaned-event-resource!
                        (%sched-runtime-handle sched) kind flags op-id resource-id payload-len)))
                   ;; Waiter already cancelled before event arrived -> exact typed Rust release!
                   (%release-orphaned-event-resource!
                    (%sched-runtime-handle sched) kind flags op-id resource-id payload-len))))))
      (t
       (let ((handler (bt:with-lock-held ((%sched-lock sched))
                        (%sched-unsolicited-handler sched))))
         (when handler
           (ignore-errors (funcall handler ev))))))))

(defun %scheduler-poller-loop (sched)
  "Single SBCL `sb-thread` pulling batches from Rust's regional `PreparedQueue` via `runtime-wait-batch`."
  (let ((rt-handle (%sched-runtime-handle sched))
        (batch-size (%sched-poll-batch-size sched))
        (timeout-ms (%sched-poll-timeout-ms sched)))
    (loop
      (when (bt:with-lock-held ((%sched-lock sched))
              (%sched-stop-requested-p sched))
        (return))
      (multiple-value-bind (status events)
          (mandrill-ffi:runtime-wait-batch rt-handle batch-size timeout-ms)
        (cond
          ((= status mandrill-ffi:+mandrill-status-ok+)
           (loop for ev across events
                 do (%scheduler-dispatch-event sched ev)))
          ((= status mandrill-ffi:+mandrill-status-timeout+)
           nil)
          ((or (= status mandrill-ffi:+mandrill-status-closed+)
               (= status mandrill-ffi:+mandrill-status-cancelled+))
           (cancellation-cancel (%sched-root-cancel sched))
           (bt:with-lock-held ((%sched-lock sched))
             (setf (%sched-stop-requested-p sched) t)
             (loop repeat (length (%sched-worker-threads sched)) do
               (bt:condition-notify (%sched-ready-cv sched))))
           (return))
          (t
           ;; Unexpected error status: yield briefly and re-check stop flag
           (bt:thread-yield)))))))

(defun %scheduler-worker-loop (sched)
  "SBCL `sb-thread` fiber worker stepping runnable Coalton Effect fibers."
  (loop
    (let ((fiber (%scheduler-pop-fiber sched)))
      (unless fiber
        (return))
      (%step-fiber fiber))))

(defun scheduler-start (sched)
  (unless (mandrill-formal-kernels:ert-ring-depth-valid-p
           (mandrill-formal-kernels:ert-initial-state))
    (error "EventRing initial state invariant rejected by ACL2 ert-ring-depth-valid-p"))
  (bt:with-lock-held ((%sched-lock sched))
    (when (%sched-running-p sched)
      (return-from scheduler-start nil))
    (setf (%sched-running-p sched) t
          (%sched-stop-requested-p sched) nil))
  (let ((workers nil))
    (dotimes (i (%sched-worker-count sched))
      (push (bt:make-thread
             (lambda () (%scheduler-worker-loop sched))
             :name (format nil "mandrill-effect-worker-~D" i))
            workers))
    (setf (%sched-worker-threads sched) (nreverse workers)))
  (when (%sched-runtime-handle sched)
    (setf (%sched-poller-thread sched)
          (bt:make-thread
           (lambda () (%scheduler-poller-loop sched))
           :name "mandrill-effect-ring-poller")))
  t)

(defun scheduler-stop (sched &optional (request-rt-shutdown nil))
  (let ((poller nil)
        (workers nil)
        (rt-handle (%sched-runtime-handle sched)))
    (bt:with-lock-held ((%sched-lock sched))
      (unless (%sched-running-p sched)
        (return-from scheduler-stop nil))
      (setf (%sched-stop-requested-p sched) t
            poller (%sched-poller-thread sched)
            workers (%sched-worker-threads sched)
            (%sched-poller-thread sched) nil
            (%sched-worker-threads sched) nil))
    (cancellation-cancel (%sched-root-cancel sched))
    ;; Wake every worker thread currently waiting on the ready queue (exact worker count)
    (bt:with-lock-held ((%sched-lock sched))
      (loop repeat (length workers) do
        (bt:condition-notify (%sched-ready-cv sched))))
    (when (and request-rt-shutdown rt-handle)
      (ignore-errors (ffi-runtime-request-shutdown rt-handle)))
    (when poller
      (bt:join-thread poller))
    (dolist (w workers)
      (bt:join-thread w))
    (let ((stopped-ert (mandrill-formal-kernels:ert-shutdown
                        (mandrill-formal-kernels:ert-initial-state))))
      (unless (and (eq (mandrill-formal-kernels:ert-phase stopped-ert) :shutdown)
                   (mandrill-formal-kernels:ert-ring-depth-valid-p stopped-ert))
        (error "EventRing shutdown invariant rejected by ACL2 ert-shutdown / ert-ring-depth-valid-p")))
    (bt:with-lock-held ((%sched-fiber-lock sched))
      (clrhash (%sched-active-fibers sched)))
    (bt:with-lock-held ((%sched-lock sched))
      (setf (%sched-running-p sched) nil))
    t))

(defun scheduler-fork-effect (sched eff env &optional parent-cancel inherited-spans inherited-quads)
  "Fork `eff` onto `sched` (linked to `parent-cancel` or `sched`'s root cancel) and return its `fiber-state`."
  (let* ((tok (cancellation-child (or parent-cancel (scheduler-root-cancel sched))))
         (fiber (%make-fiber-state
                 :current (unwrap-effect eff)
                 :env env
                 :active-spans inherited-spans
                 :trace-quad-stack inherited-quads
                 :cancel-token tok
                 :scheduler sched)))
    (%scheduler-register-active-fiber sched fiber)
    (%scheduler-enqueue-fiber sched fiber)
    fiber))

(defun current-or-local-fork (parent-fiber eff env)
  "Fork `eff` inheriting `parent-fiber`'s scheduler (or running a lightweight child thread when local)."
  (let* ((sched (fiber-state-scheduler parent-fiber))
         (parent-tok (fiber-state-cancel-token parent-fiber))
         (parent-spans (fiber-state-active-spans parent-fiber))
         (parent-quads (fiber-state-trace-quad-stack parent-fiber))
         (entry-stack (mapcar #'cdr parent-spans))
         (snap (and (mandrill-formal-kernels:fsc-stack-p entry-stack)
                    (mandrill-formal-kernels:fsc-fork-snapshot entry-stack)))
         (inherited (when snap parent-spans))
         (inherited-quads (when parent-quads (copy-list parent-quads))))
    (if sched
        (scheduler-fork-effect sched eff env parent-tok inherited inherited-quads)
        (let* ((tok (cancellation-child parent-tok))
               (child (%make-fiber-state
                       :current (unwrap-effect eff)
                       :env env
                       :active-spans inherited
                       :trace-quad-stack inherited-quads
                       :cancel-token tok
                       :scheduler nil)))
          (bt:make-thread
           (lambda () (%drive-local-fiber-until-done child))
           :name (format nil "effect-local-fiber-~D" (fiber-state-id child)))
          child))))

(defun scheduler-run-effect (sched eff env)
  "Submit `eff` to running `sched`, block calling thread until completion, and return Coalton `Exit`."
  (let* ((fiber (scheduler-fork-effect sched eff env))
         (done-lock (bt:make-lock "effect-sched-run"))
         (done-cv (bt:make-condition-variable :name "effect-sched-run-cv"))
         (done-p nil)
         (result nil))
    (fiber-register-waiter
     fiber
     (lambda (ex)
       (bt:with-lock-held (done-lock)
         (setf result ex
               done-p t)
         (bt:condition-notify done-cv))))
    (bt:with-lock-held (done-lock)
      (loop until done-p
            do (bt:condition-wait done-cv done-lock)))
    result))

(defun scheduler-submit-ping (sched aux-id)
  "Convenience test helper: submit ping on `sched`'s runtime handle."
  (let ((op-id (scheduler-next-op-id sched)))
    (values op-id (ffi-runtime-submit-ping (scheduler-runtime-handle sched) op-id aux-id))))

;;; ---------------------------------------------------------------------------
;;; 7. Scope State (Strict LIFO Finalizer Stack)
;;; ---------------------------------------------------------------------------

(defstruct (scope-state (:constructor make-scope-state ()))
  (lock (bt:make-lock "effect-scope") :read-only t)
  (closed-p nil :type boolean)
  (finalizers nil :type list))

(defun scope-closed-p (scope)
  (bt:with-lock-held ((scope-state-lock scope))
    (scope-state-closed-p scope)))

(defun scope-add-finalizer (scope fin-fn)
  "Push `fin-fn` onto `scope`'s LIFO stack. Returns T if registered, NIL if scope already closed."
  (bt:with-lock-held ((scope-state-lock scope))
    (if (scope-state-closed-p scope)
        nil
        (progn
          (push fin-fn (scope-state-finalizers scope))
          t))))

(defun scope-take-finalizers (scope)
  "Atomically mark `scope` closed and return all registered finalizers in strict LIFO order."
  (bt:with-lock-held ((scope-state-lock scope))
    (if (scope-state-closed-p scope)
        nil
        (prog1 (scope-state-finalizers scope)
          (setf (scope-state-closed-p scope) t
                (scope-state-finalizers scope) nil)))))

