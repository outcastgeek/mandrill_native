;;;; cl/formal/models/request-lifecycle-proofs.lisp
;;;;
;;;; Domain 1 Inductive Proofs over `cl/formal/kernels/lifecycle-kernel.lisp`
;;;; (`crates/effect_server` <-> `EventRing` <-> `cl/effect_ring` HTTP / Stream /
;;;; WebSocket / Fiber lifecycle).
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/lifecycle-kernel")

;;; Local helpers for settlement linearity & trace induction ------------------

(defun settlement-action-p (act)
  (declare (xargs :guard t))
  (or (eq act :write-finite-response)
      (eq act :write-500-fallback)
      (eq act :write-stream-head)))

(defun count-settlement-actions (acts)
  (declare (xargs :guard (true-listp acts)))
  (if (atom acts)
      0
    (+ (if (settlement-action-p (car acts)) 1 0)
       (count-settlement-actions (cdr acts)))))

(defthm natp-of-count-settlement-actions
  (natp (count-settlement-actions acts))
  :rule-classes (:rewrite :type-prescription))

(defthm count-settlement-actions-of-append
  (equal (count-settlement-actions (append a b))
         (+ (count-settlement-actions a)
            (count-settlement-actions b))))

(defun lifecycle-wf-p (s)
  (declare (xargs :guard t))
  (and (mandrill-formal-kernels::lifecycle-state-p s)
       (if (or (eq (mandrill-formal-kernels::lifecycle-state-request-phase s) :unregistered)
               (eq (mandrill-formal-kernels::lifecycle-state-request-phase s) :live-pending))
           (equal (mandrill-formal-kernels::lifecycle-state-settled-count s) 0)
         (<= (mandrill-formal-kernels::lifecycle-state-settled-count s) 1))))

(local
 (in-theory (disable mandrill-formal-kernels::lifecycle-state-p
                     mandrill-formal-kernels::make-lifecycle-state
                     mandrill-formal-kernels::lifecycle-state-request-phase
                     mandrill-formal-kernels::lifecycle-state-fiber-phase
                     mandrill-formal-kernels::lifecycle-state-stream-wire
                     mandrill-formal-kernels::lifecycle-state-active-occupied-p
                     mandrill-formal-kernels::lifecycle-state-fiber-tracked-p
                     mandrill-formal-kernels::lifecycle-state-ws-open-p
                     mandrill-formal-kernels::lifecycle-state-settled-count
                     mandrill-formal-kernels::fiber-exit-channel->phase)))

(defthm lifecycle-state-p-when-wf
  (implies (lifecycle-wf-p s)
           (mandrill-formal-kernels::lifecycle-state-p s)))

(defthm settled-count-bound-when-wf
  (implies (lifecycle-wf-p s)
           (<= (mandrill-formal-kernels::lifecycle-state-settled-count s) 1))
  :rule-classes (:rewrite :linear))

(defthm lifecycle-wf-p-of-initial
  (lifecycle-wf-p (mandrill-formal-kernels::initial-lifecycle-state)))

(defthm lifecycle-step-preserves-wf-p
  (implies (and (lifecycle-wf-p s)
                (mandrill-formal-kernels::lifecycle-event-p ev))
           (lifecycle-wf-p (mandrill-formal-kernels::lifecycle-step-next-state s ev))))

(defthm lifecycle-step-settlement-accounting
  (implies (and (mandrill-formal-kernels::lifecycle-state-p s)
                (mandrill-formal-kernels::lifecycle-event-p ev))
           (equal (+ (mandrill-formal-kernels::lifecycle-state-settled-count s)
                     (count-settlement-actions
                      (mandrill-formal-kernels::lifecycle-step-actions s ev)))
                  (mandrill-formal-kernels::lifecycle-state-settled-count
                   (mandrill-formal-kernels::lifecycle-step-next-state s ev)))))

(local
 (defthm lifecycle-run-trace-preserves-wf-and-accounting
   (implies (and (lifecycle-wf-p s)
                 (mandrill-formal-kernels::lifecycle-event-list-p tr))
            (and (lifecycle-wf-p (car (mandrill-formal-kernels::lifecycle-run-trace s tr)))
                 (equal (+ (mandrill-formal-kernels::lifecycle-state-settled-count s)
                           (count-settlement-actions
                            (cdr (mandrill-formal-kernels::lifecycle-run-trace s tr))))
                        (mandrill-formal-kernels::lifecycle-state-settled-count
                         (car (mandrill-formal-kernels::lifecycle-run-trace s tr))))))
   :hints (("Goal" :induct (mandrill-formal-kernels::lifecycle-run-trace s tr)
                   :in-theory (disable mandrill-formal-kernels::lifecycle-step
                                       lifecycle-wf-p
                                       mandrill-formal-kernels::lifecycle-step-next-state
                                       mandrill-formal-kernels::lifecycle-step-actions))
           ("Subgoal *1/2"
            :use ((:instance lifecycle-step-preserves-wf-p (s s) (ev (car tr)))
                  (:instance lifecycle-step-settlement-accounting (s s) (ev (car tr))))
            :in-theory (e/d (mandrill-formal-kernels::lifecycle-step-next-state
                             mandrill-formal-kernels::lifecycle-step-actions)
                            (mandrill-formal-kernels::lifecycle-step
                             lifecycle-wf-p))))))

;;; ===========================================================================
;;; Mandatory Domain 1 Theorems (Plan Section 14.5)
;;; ===========================================================================

;; Theorem 1: Interrupted fiber NEVER emits 500 fallback or error log, ALWAYS untracks.
(defthm interrupted-never-emits-500-or-error-log
  (implies (mandrill-formal-kernels::lifecycle-state-p s)
           (let ((acts (mandrill-formal-kernels::lifecycle-step-actions
                        s '(:fiber-exit :interrupted))))
             (and (not (member-equal :write-500-fallback acts))
                  (not (member-equal :log-error acts))
                  (member-equal :untrack-fiber acts)))))

;; Theorem 2: Disconnect OR shutdown while :live-streaming cleans up in 1 step.
(defthm stream-disconnect-and-shutdown-immediate-cleanup
  (implies (and (mandrill-formal-kernels::lifecycle-state-p s)
                (eq (mandrill-formal-kernels::lifecycle-state-request-phase s) :live-streaming)
                (or (equal ev '(:client-disconnect))
                    (equal ev '(:server-shutdown))))
           (let ((ns   (mandrill-formal-kernels::lifecycle-step-next-state s ev))
                 (acts (mandrill-formal-kernels::lifecycle-step-actions s ev)))
             (and (eq (mandrill-formal-kernels::lifecycle-state-request-phase ns) :abandoned)
                  (not (mandrill-formal-kernels::lifecycle-state-active-occupied-p ns))
                  (member-equal :cleanup-active-request acts)
                  (member-equal :push-client-disconnect-event acts)
                  (implies (mandrill-formal-kernels::lifecycle-state-fiber-tracked-p s)
                           (member-equal :interrupt-fiber acts))))))

;; Theorem 3: At most 1 settlement action across any finite trace from initial state.
(defthm single-settlement-linearity
  (implies (mandrill-formal-kernels::lifecycle-event-list-p tr)
           (<= (count-settlement-actions
                (cdr (mandrill-formal-kernels::lifecycle-run-trace
                      (mandrill-formal-kernels::initial-lifecycle-state) tr)))
               1))
  :hints (("Goal"
           :use ((:instance lifecycle-run-trace-preserves-wf-and-accounting
                            (s (mandrill-formal-kernels::initial-lifecycle-state))
                            (tr tr)))
           :in-theory (disable lifecycle-run-trace-preserves-wf-and-accounting
                               mandrill-formal-kernels::lifecycle-run-trace
                               mandrill-formal-kernels::lifecycle-step))))

(local
 (defthm cdr-nil-when-true-listp-and-len-1
   (implies (and (true-listp x) (equal (len x) 1))
            (equal (cdr x) nil))))

;; Theorem 4: Clean chunked EOF emitted iff :stream-finish occurs while :live-streaming.
(defthm stream-termination-soundness
  (implies (and (mandrill-formal-kernels::lifecycle-state-p s)
                (mandrill-formal-kernels::lifecycle-event-p ev))
           (iff (member-equal :write-chunked-eof
                              (mandrill-formal-kernels::lifecycle-step-actions s ev))
                (and (eq (mandrill-formal-kernels::lifecycle-state-request-phase s)
                         :live-streaming)
                     (equal ev '(:stream-finish))))))

;; Theorem 5: After :server-shutdown + draining fiber exit, 0 active/tracked/ws leaks.
(defthm shutdown-zero-leak-quiescence
  (implies (and (mandrill-formal-kernels::lifecycle-state-p s)
                (mandrill-formal-kernels::exit-channel-p ch))
           (let* ((s1 (mandrill-formal-kernels::lifecycle-step-next-state
                       s '(:server-shutdown)))
                  (s2 (if (mandrill-formal-kernels::lifecycle-state-fiber-tracked-p s1)
                          (mandrill-formal-kernels::lifecycle-step-next-state
                           s1 (list :fiber-exit ch))
                        s1)))
             (and (not (mandrill-formal-kernels::lifecycle-state-active-occupied-p s1))
                  (not (mandrill-formal-kernels::lifecycle-state-ws-open-p s1))
                  (not (mandrill-formal-kernels::lifecycle-state-active-occupied-p s2))
                  (not (mandrill-formal-kernels::lifecycle-state-fiber-tracked-p s2))
                  (not (mandrill-formal-kernels::lifecycle-state-ws-open-p s2))))))
