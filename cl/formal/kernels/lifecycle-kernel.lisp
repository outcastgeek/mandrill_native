;;;; cl/formal/kernels/lifecycle-kernel.lisp
;;;;
;;;; Domain 1: Guard-verified pure ANSI-CL state-transition reducer modeling the
;;;; cross-boundary `crates/effect_server` <-> `EventRing` <-> `cl/effect_ring`
;;;; HTTP / Streaming / WebSocket / Fiber lifecycle.
;;;;
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; compiled natively in SBCL via `mandrill-formal-kernels.asd` with 0 bytes of ACL2.

(in-package "MANDRILL-FORMAL-KERNELS")

(defun request-phase-p (x)
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal x '(:unregistered :live-pending :live-streaming
                        :ws-open :finished-clean :abandoned))
      t
    nil))

(defun fiber-phase-p (x)
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal x '(:none :running :interrupt-sent
                        :exited-succeeded :exited-failed :exited-defected
                        :exited-interrupted :exited-fin-failed))
      t
    nil))

(defun stream-wire-p (x)
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal x '(:none :head-sent :chunks-sent
                        :eof-frame-sent :truncated-closed))
      t
    nil))

(defun exit-channel-p (x)
  (declare (xargs :guard t :verify-guards t))
  (if (member-equal x '(:succeeded :failed :defected :interrupted :fin-failed))
      t
    nil))

(defun lifecycle-state-p (s)
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp s)
       (equal (len s) 7)
       (request-phase-p (nth 0 s))
       (fiber-phase-p (nth 1 s))
       (stream-wire-p (nth 2 s))
       (booleanp (nth 3 s))
       (booleanp (nth 4 s))
       (booleanp (nth 5 s))
       (natp (nth 6 s))))

(defun make-lifecycle-state (req-phase fiber-phase stream-wire active-p fiber-tracked-p ws-open-p settled-count)
  (declare (xargs :guard (and (request-phase-p req-phase)
                              (fiber-phase-p fiber-phase)
                              (stream-wire-p stream-wire)
                              (booleanp active-p)
                              (booleanp fiber-tracked-p)
                              (booleanp ws-open-p)
                              (natp settled-count))
                  :verify-guards t))
  (list req-phase fiber-phase stream-wire active-p fiber-tracked-p ws-open-p settled-count))

(defun initial-lifecycle-state ()
  (declare (xargs :guard t :verify-guards t))
  (make-lifecycle-state :unregistered :none :none nil nil nil 0))

(defun lifecycle-state-request-phase (s)
  (declare (xargs :guard (lifecycle-state-p s) :verify-guards t))
  (nth 0 s))

(defun lifecycle-state-fiber-phase (s)
  (declare (xargs :guard (lifecycle-state-p s) :verify-guards t))
  (nth 1 s))

(defun lifecycle-state-stream-wire (s)
  (declare (xargs :guard (lifecycle-state-p s) :verify-guards t))
  (nth 2 s))

(defun lifecycle-state-active-occupied-p (s)
  (declare (xargs :guard (lifecycle-state-p s) :verify-guards t))
  (nth 3 s))

(defun lifecycle-state-fiber-tracked-p (s)
  (declare (xargs :guard (lifecycle-state-p s) :verify-guards t))
  (nth 4 s))

(defun lifecycle-state-ws-open-p (s)
  (declare (xargs :guard (lifecycle-state-p s) :verify-guards t))
  (nth 5 s))

(defun lifecycle-state-settled-count (s)
  (declare (xargs :guard (lifecycle-state-p s) :verify-guards t))
  (nth 6 s))

(defthm lifecycle-state-p-of-make-lifecycle-state
  (implies (and (request-phase-p req-phase)
                (fiber-phase-p fiber-phase)
                (stream-wire-p stream-wire)
                (booleanp active-p)
                (booleanp fiber-tracked-p)
                (booleanp ws-open-p)
                (natp settled-count))
           (lifecycle-state-p
            (make-lifecycle-state req-phase fiber-phase stream-wire
                                  active-p fiber-tracked-p ws-open-p settled-count))))

(defthm lifecycle-state-accessors-of-make
  (and (equal (lifecycle-state-request-phase
               (make-lifecycle-state r f w a t1 ws c)) r)
       (equal (lifecycle-state-fiber-phase
               (make-lifecycle-state r f w a t1 ws c)) f)
       (equal (lifecycle-state-stream-wire
               (make-lifecycle-state r f w a t1 ws c)) w)
       (equal (lifecycle-state-active-occupied-p
               (make-lifecycle-state r f w a t1 ws c)) a)
       (equal (lifecycle-state-fiber-tracked-p
               (make-lifecycle-state r f w a t1 ws c)) t1)
       (equal (lifecycle-state-ws-open-p
               (make-lifecycle-state r f w a t1 ws c)) ws)
       (equal (lifecycle-state-settled-count
               (make-lifecycle-state r f w a t1 ws c)) c)))

(defthm request-phase-p-of-lifecycle-state-request-phase
  (implies (lifecycle-state-p s)
           (request-phase-p (lifecycle-state-request-phase s))))

(defthm fiber-phase-p-of-lifecycle-state-fiber-phase
  (implies (lifecycle-state-p s)
           (fiber-phase-p (lifecycle-state-fiber-phase s))))

(defthm stream-wire-p-of-lifecycle-state-stream-wire
  (implies (lifecycle-state-p s)
           (stream-wire-p (lifecycle-state-stream-wire s))))

(defthm booleanp-of-lifecycle-state-active-occupied-p
  (implies (lifecycle-state-p s)
           (booleanp (lifecycle-state-active-occupied-p s))))

(defthm booleanp-of-lifecycle-state-fiber-tracked-p
  (implies (lifecycle-state-p s)
           (booleanp (lifecycle-state-fiber-tracked-p s))))

(defthm booleanp-of-lifecycle-state-ws-open-p
  (implies (lifecycle-state-p s)
           (booleanp (lifecycle-state-ws-open-p s))))

(defthm natp-of-lifecycle-state-settled-count
  (implies (lifecycle-state-p s)
           (natp (lifecycle-state-settled-count s)))
  :rule-classes (:rewrite :type-prescription))

(local
 (in-theory (disable lifecycle-state-p make-lifecycle-state
                     lifecycle-state-request-phase lifecycle-state-fiber-phase
                     lifecycle-state-stream-wire lifecycle-state-active-occupied-p
                     lifecycle-state-fiber-tracked-p lifecycle-state-ws-open-p
                     lifecycle-state-settled-count
                     request-phase-p fiber-phase-p stream-wire-p)))

(defun fiber-exit-channel->phase (ch)
  (declare (xargs :guard (exit-channel-p ch) :verify-guards t))
  (cond ((eq ch :succeeded)   :exited-succeeded)
        ((eq ch :failed)      :exited-failed)
        ((eq ch :defected)    :exited-defected)
        ((eq ch :interrupted) :exited-interrupted)
        (t                    :exited-fin-failed)))

(defthm fiber-exit-channel->phase-type
  (fiber-phase-p (fiber-exit-channel->phase ch)))

(local (in-theory (disable fiber-exit-channel->phase)))

(defun lifecycle-event-p (ev)
  (declare (xargs :guard t :verify-guards t))
  (and (consp ev)
       (true-listp ev)
       (let ((tag (car ev)))
         (cond ((member-equal tag '(:admit-http :admit-ws :stream-begin
                                    :stream-chunk :stream-chunk-io-err
                                    :stream-finish :stream-sender-dropped
                                    :ws-upgrade :ws-close
                                    :client-disconnect :server-shutdown))
                (equal (len ev) 1))
               ((eq tag :respond-finite)
                (and (equal (len ev) 2) (natp (cadr ev))))
               ((eq tag :fiber-exit)
                (and (equal (len ev) 2) (exit-channel-p (cadr ev))))
               (t nil)))))

(defun lifecycle-step (s ev)
  "Pure transition `(state, event) -> (cons next-state emitted-actions)`."
  (declare (xargs :guard (and (lifecycle-state-p s) (lifecycle-event-p ev))
                  :verify-guards t))
  (let* ((req-ph   (lifecycle-state-request-phase s))
         (fib-ph   (lifecycle-state-fiber-phase s))
         (wire     (lifecycle-state-stream-wire s))
         (active   (lifecycle-state-active-occupied-p s))
         (tracked  (lifecycle-state-fiber-tracked-p s))
         (ws-open  (lifecycle-state-ws-open-p s))
         (settled  (lifecycle-state-settled-count s))
         (tag      (car ev)))
    (cond
      ;; Admission: unregistered -> live-pending + running fiber
      ((and (or (eq tag :admit-http) (eq tag :admit-ws))
            (eq req-ph :unregistered))
       (cons (make-lifecycle-state :live-pending :running :none t t nil settled)
             nil))

      ;; Finite HTTP response (at most once, only from :live-pending)
      ((and (eq tag :respond-finite) (eq req-ph :live-pending))
       (cons (make-lifecycle-state :finished-clean fib-ph wire nil tracked ws-open (+ 1 settled))
             (list :write-finite-response :cleanup-active-request)))

      ;; Begin chunked / H2C / SSE stream (at most once, only from :live-pending)
      ((and (eq tag :stream-begin) (eq req-ph :live-pending))
       (cons (make-lifecycle-state :live-streaming fib-ph :head-sent t tracked ws-open (+ 1 settled))
             (list :write-stream-head)))

      ;; Push stream chunk while live-streaming
      ((and (eq tag :stream-chunk) (eq req-ph :live-streaming))
       (cons (make-lifecycle-state :live-streaming fib-ph :chunks-sent t tracked ws-open settled)
             (list :write-chunk)))

      ;; Clean stream completion: ONLY event that emits :write-chunked-eof
      ((and (eq tag :stream-finish) (eq req-ph :live-streaming))
       (cons (make-lifecycle-state :finished-clean fib-ph :eof-frame-sent nil tracked ws-open settled)
             (list :write-chunked-eof :cleanup-active-request)))

      ;; Abnormal stream drop or transport I/O error: NEVER emits :write-chunked-eof
      ((and (or (eq tag :stream-sender-dropped) (eq tag :stream-chunk-io-err))
            (eq req-ph :live-streaming))
       (cons (make-lifecycle-state :abandoned
                                   (if tracked :interrupt-sent fib-ph)
                                   :truncated-closed nil tracked ws-open settled)
             (if tracked
                 (list :cleanup-active-request :push-client-disconnect-event :interrupt-fiber)
               (list :cleanup-active-request :push-client-disconnect-event))))

      ;; WebSocket 101 upgrade from :live-pending
      ((and (eq tag :ws-upgrade) (eq req-ph :live-pending))
       (cons (make-lifecycle-state :ws-open fib-ph :none nil tracked t (+ 1 settled))
             (list :write-finite-response :cleanup-active-request)))

      ;; WebSocket clean close from :ws-open
      ((and (eq tag :ws-close) (eq req-ph :ws-open))
       (cons (make-lifecycle-state :finished-clean fib-ph wire nil tracked nil settled)
             nil))

      ;; Client disconnect or server shutdown while :live-streaming -> immediate 1-step cleanup
      ((and (or (eq tag :client-disconnect) (eq tag :server-shutdown))
            (eq req-ph :live-streaming))
       (cons (make-lifecycle-state :abandoned
                                   (if tracked :interrupt-sent fib-ph)
                                   :truncated-closed nil tracked nil settled)
             (if tracked
                 (list :cleanup-active-request :push-client-disconnect-event :interrupt-fiber)
               (list :cleanup-active-request :push-client-disconnect-event))))

      ;; Client disconnect or server shutdown while :live-pending -> immediate 1-step cleanup
      ((and (or (eq tag :client-disconnect) (eq tag :server-shutdown))
            (eq req-ph :live-pending))
       (cons (make-lifecycle-state :abandoned
                                   (if tracked :interrupt-sent fib-ph)
                                   wire nil tracked nil settled)
             (if tracked
                 (list :cleanup-active-request :push-client-disconnect-event :interrupt-fiber)
               (list :cleanup-active-request :push-client-disconnect-event))))

      ;; Server shutdown or client disconnect while :ws-open -> close WS immediately
      ((and (or (eq tag :client-disconnect) (eq tag :server-shutdown))
            (eq req-ph :ws-open))
       (cons (make-lifecycle-state :abandoned
                                   (if tracked :interrupt-sent fib-ph)
                                   wire nil tracked nil settled)
             (if tracked
                 (list :push-client-disconnect-event :interrupt-fiber)
               (list :push-client-disconnect-event))))

      ;; Server shutdown in any other phase clears any lingering active/ws flags
      ((eq tag :server-shutdown)
       (cons (make-lifecycle-state req-ph
                                   (if tracked :interrupt-sent fib-ph)
                                   wire nil tracked nil settled)
             (if tracked (list :interrupt-fiber) nil)))

      ;; Fiber exit: 5 Exit channels
      ((eq tag :fiber-exit)
       (let* ((ch (cadr ev))
              (next-fib (fiber-exit-channel->phase ch)))
         (cond
           ;; Interrupted or Succeeded NEVER emit :write-500-fallback or :log-error
           ((or (eq ch :interrupted) (eq ch :succeeded))
            (cons (make-lifecycle-state req-ph next-fib wire active nil ws-open settled)
                  (list :untrack-fiber)))
           ;; Failed/Defected/FinFailed while still unsettled (:live-pending): emit 500 fallback once
           ((eq req-ph :live-pending)
            (cons (make-lifecycle-state :finished-clean next-fib wire nil nil ws-open (+ 1 settled))
                  (list :untrack-fiber :log-error :write-500-fallback :cleanup-active-request)))
           ;; Failed/Defected/FinFailed after response/stream/abort already settled: log only, NO 500
           (t
            (cons (make-lifecycle-state req-ph next-fib wire active nil ws-open settled)
                  (list :untrack-fiber :log-error))))))

      ;; No-op for inapplicable events in terminal/unrelated phases
      (t (cons s nil)))))

(defun lifecycle-step-next-state (s ev)
  (declare (xargs :guard (and (lifecycle-state-p s) (lifecycle-event-p ev))
                  :verify-guards t))
  (car (lifecycle-step s ev)))

(defun lifecycle-step-actions (s ev)
  (declare (xargs :guard (and (lifecycle-state-p s) (lifecycle-event-p ev))
                  :verify-guards t))
  (cdr (lifecycle-step s ev)))

(defun lifecycle-step-valid-p (prev-state ev next-state actions)
  "Runtime trace conformance predicate executable natively in SBCL."
  (declare (xargs :guard (and (lifecycle-state-p prev-state) (lifecycle-event-p ev))
                  :verify-guards t))
  (let ((res (lifecycle-step prev-state ev)))
    (and (equal (car res) next-state)
         (equal (cdr res) actions))))

(defun lifecycle-event-list-p (tr)
  (declare (xargs :guard t :verify-guards t))
  (if (atom tr)
      (null tr)
    (and (lifecycle-event-p (car tr))
         (lifecycle-event-list-p (cdr tr)))))

(defun lifecycle-step-preserves-state-p-aux (s ev)
  (declare (xargs :guard (and (lifecycle-state-p s) (lifecycle-event-p ev))
                  :verify-guards t))
  (lifecycle-state-p (lifecycle-step-next-state s ev)))

(defthm lifecycle-step-next-state-is-state
  (implies (and (lifecycle-state-p s)
                (lifecycle-event-p ev))
           (lifecycle-state-p (lifecycle-step-next-state s ev))))

(defthm car-lifecycle-step-is-state
  (implies (and (lifecycle-state-p s)
                (lifecycle-event-p ev))
           (lifecycle-state-p (car (lifecycle-step s ev))))
  :hints (("Goal" :use lifecycle-step-next-state-is-state
                  :in-theory (disable lifecycle-step-next-state-is-state
                                      lifecycle-step))))

(local (in-theory (disable lifecycle-step lifecycle-event-p)))

(defun lifecycle-run-trace (s tr)
  "Execute a finite event trace TR from state S, returning `(cons final-state all-actions)`."
  (declare (xargs :guard (and (lifecycle-state-p s) (lifecycle-event-list-p tr))
                  :measure (len tr)
                  :verify-guards t))
  (if (atom tr)
      (cons s nil)
    (let* ((step-res (lifecycle-step s (car tr)))
           (rest-res (lifecycle-run-trace (car step-res) (cdr tr))))
      (cons (car rest-res)
            (append (cdr step-res) (cdr rest-res))))))
