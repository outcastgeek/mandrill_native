;;;; cl/formal/models/otel-provider-lifecycle-proofs.lisp
;;;;
;;;; Domain 14 (Part 2) Inductive State-Machine Proofs over
;;;; `effect_otel::providers::{OwnedProviders, PreparedOwnedProviders}`:
;;;; - Partial-acquire rollback (`Metrics` failure tears down `Traces`;
;;;;   `Logs` failure tears down `Traces` + `Metrics`; zero live leaks on failure)
;;;; - Drain-before-shutdown (`active-permits == 0` strictly required before native close)
;;;; - Monotonic post-close `:provider-closed` rejection (no resurrection to `:open`)
;;;; - Exactly-once close execution with concurrent observer convergence
;;;; - Exhaustive ordered teardown `(:logs :traces :metrics)` even under
;;;;   `:sdk-err`, `:panic`, or `:budget-expired`
;;;; - Zero-leak `PreparedMemory::seal()` coupling after terminal close
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

;;; 1. Signal Outcomes & Exhaustive Ordered Teardown (`providers.rs`) ---------

(defun otel-signal-p (s)
  (declare (xargs :guard t))
  (if (member-equal s '(:traces :metrics :logs)) t nil))

(defun otel-outcome-p (o)
  "Model of `sdk_call` + `shutdown_one` outcomes in `crates/effect_otel/src/providers.rs`."
  (declare (xargs :guard t))
  (if (member-equal o '(:ok :sdk-err :panic :budget-expired :budget-expired-and-err))
      t
    nil))

(defun otel-record-signal-failures (signal phase outcome)
  "Exact failure emission of `shutdown_one` / `sdk_call` without aborting subsequent signals."
  (declare (xargs :guard (and (otel-signal-p signal) (otel-outcome-p outcome))))
  (cond
    ((eq outcome :ok) nil)
    ((eq outcome :budget-expired-and-err)
     (list (list signal phase :budget-expired)
           (list signal phase :sdk-err)))
    (t (list (list signal phase outcome)))))

(defun otel-remove-signal (sig live)
  (cond
    ((atom live) nil)
    ((equal (car live) sig) (otel-remove-signal sig (cdr live)))
    (t (cons (car live) (otel-remove-signal sig (cdr live))))))

(defun otel-teardown-list (signals phase outcomes live failures visited)
  "Exact model of `TERMINAL_SIGNALS` loop: ALWAYS attempts release of EVERY signal
in `signals` in order, even when an earlier signal fails, panics, or expires budget.
Returns `(list remaining-live collected-failures teardown-order)`."
  (if (atom signals)
      (list live failures visited)
    (let* ((sig   (car signals))
           (out   (car outcomes))
           (new-f (append failures (otel-record-signal-failures sig phase out)))
           (rem   (otel-remove-signal sig live))
           (vis   (append visited (list sig))))
      (otel-teardown-list (cdr signals) phase (cdr outcomes) rem new-f vis))))

(defun otel-shutdown-all (flush-p flush-outcomes shutdown-outcomes live)
  "Model of `flush_all` (optional) followed by `shutdown_all` over `(:logs :traces :metrics)`.
Returns `(list terminal-result remaining-live teardown-order)`."
  (let* ((flush-failures
          (if flush-p
              (append (otel-record-signal-failures :logs :flush (nth 0 flush-outcomes))
                      (otel-record-signal-failures :traces :flush (nth 1 flush-outcomes))
                      (otel-record-signal-failures :metrics :flush (nth 2 flush-outcomes)))
            nil))
         (sd-res (otel-teardown-list '(:logs :traces :metrics)
                                     :shutdown
                                     shutdown-outcomes
                                     live
                                     flush-failures
                                     nil))
         (rem-live (nth 0 sd-res))
         (all-fail (nth 1 sd-res))
         (order    (nth 2 sd-res))
         (term     (if (null all-fail) (list :ok nil) (list :err all-fail))))
    (list term rem-live order)))

;;; 2. Ordered Acquisition With Partial-Acquire Rollback (`build_providers`) --

(defun otel-acquire-providers (traces-ok-p metrics-ok-p logs-ok-p
                               traces-rb-out metrics-rb-out max-permits)
  "Exact model of `build_providers`:
1. Acquire `Traces`. Failure -> return `:err`, rolled-back=nil, live=nil.
2. Acquire `Metrics`. Failure -> shut down `Traces` -> return `:err`, rolled-back=(:traces), live=nil.
3. Acquire `Logs`. Failure -> shut down `Traces` + `Metrics` -> return `:err`, rolled-back=(:traces :metrics), live=nil.
4. All 3 succeed -> open provider state with `live=(:traces :metrics :logs)`.
Returns `(list tag payload rolled-back live-signals)`."
  (cond
    ((not traces-ok-p)
     (list :err
           (list (list :traces :acquire :native-err))
           nil
           nil))
    ((not metrics-ok-p)
     (let ((rb (otel-teardown-list '(:traces) :shutdown (list traces-rb-out)
                                   '(:traces)
                                   (list (list :metrics :acquire :native-err))
                                   nil)))
       (list :err (nth 1 rb) (nth 2 rb) (nth 0 rb))))
    ((not logs-ok-p)
     (let ((rb (otel-teardown-list '(:traces :metrics) :shutdown
                                   (list traces-rb-out metrics-rb-out)
                                   '(:traces :metrics)
                                   (list (list :logs :acquire :native-err))
                                   nil)))
       (list :err (nth 1 rb) (nth 2 rb) (nth 0 rb))))
    (t
     (list :ok
           (list :open 0 (if (posp max-permits) max-permits 1) 0 nil
                 '(:traces :metrics :logs) nil nil)
           nil
           '(:traces :metrics :logs)))))

;;; 3. Full `OwnedProviders` / `PreparedOwnedProviders` State Machine ---------

(defun otel-phase-p (p)
  (if (member-equal p '(:open :draining :closed)) t nil))

(defun otel-state-p (st)
  "8-tuple `(phase active-permits max-permits close-executions terminal-result
live-signals teardown-order observers-results)`."
  (and (true-listp st)
       (equal (len st) 8)
       (otel-phase-p (nth 0 st))
       (natp (nth 1 st))
       (posp (nth 2 st))
       (natp (nth 3 st))
       (true-listp (nth 5 st))
       (true-listp (nth 6 st))
       (true-listp (nth 7 st))))

(defun otel-st-phase       (st) (nth 0 st))
(defun otel-st-permits     (st) (nth 1 st))
(defun otel-st-max-permits (st) (nth 2 st))
(defun otel-st-close-execs (st) (nth 3 st))
(defun otel-st-term-result (st) (nth 4 st))
(defun otel-st-live        (st) (nth 5 st))
(defun otel-st-order       (st) (nth 6 st))
(defun otel-st-observers   (st) (nth 7 st))

(defun make-otel-state (phase permits max-permits close-execs term live order observers)
  (list phase permits max-permits close-execs term live order observers))

(defun otel-initial-open-state (max-permits)
  (make-otel-state :open 0 max-permits 0 nil '(:traces :metrics :logs) nil nil))

(defun otel-all-equal-p (xs target)
  (if (atom xs)
      t
    (and (equal (car xs) target)
         (otel-all-equal-p (cdr xs) target))))

(defun otel-state-invariant-p (st)
  "Inductive global safety invariant for `OwnedProviders` / `PreparedOwnedProviders`."
  (and (otel-state-p st)
       (<= (otel-st-permits st) (otel-st-max-permits st))
       (<= (otel-st-close-execs st) 1)
       (implies (not (eq (otel-st-phase st) :closed))
                (and (equal (otel-st-close-execs st) 0)
                     (equal (otel-st-live st) '(:traces :metrics :logs))
                     (equal (otel-st-order st) nil)
                     (equal (otel-st-observers st) nil)))
       (implies (eq (otel-st-phase st) :closed)
                (and (equal (otel-st-permits st) 0)
                     (equal (otel-st-close-execs st) 1)
                     (equal (otel-st-live st) nil)
                     (equal (otel-st-order st) '(:logs :traces :metrics))
                     (otel-all-equal-p (otel-st-observers st) (otel-st-term-result st))))))

(defun otel-admit-operation (st)
  "Admit a live SDK callback permit iff `:open` and below `max-permits`.
Once `:draining` or `:closed`, monotonically returns `(:err :provider-closed st)`."
  (cond
    ((not (eq (otel-st-phase st) :open))
     (list :err :provider-closed st))
    ((>= (otel-st-permits st) (otel-st-max-permits st))
     (list :err :capacity-refused st))
    (t
     (list :ok
           :admitted
           (make-otel-state :open
                            (+ (otel-st-permits st) 1)
                            (otel-st-max-permits st)
                            (otel-st-close-execs st)
                            (otel-st-term-result st)
                            (otel-st-live st)
                            (otel-st-order st)
                            (otel-st-observers st))))))

(defun otel-release-permit (st)
  (if (> (otel-st-permits st) 0)
      (make-otel-state (otel-st-phase st)
                       (- (otel-st-permits st) 1)
                       (otel-st-max-permits st)
                       (otel-st-close-execs st)
                       (otel-st-term-result st)
                       (otel-st-live st)
                       (otel-st-order st)
                       (otel-st-observers st))
    st))

(defun otel-begin-close (st)
  "First closer transitions `:open` -> `:draining` (revoking admission immediately);
concurrent closers join without starting a second shutdown."
  (if (eq (otel-st-phase st) :open)
      (list :started
            (make-otel-state :draining
                             (otel-st-permits st)
                             (otel-st-max-permits st)
                             (otel-st-close-execs st)
                             (otel-st-term-result st)
                             (otel-st-live st)
                             (otel-st-order st)
                             (otel-st-observers st)))
    (list :joined st)))

(defun otel-execute-shutdown-when-drained (st flush-p flush-outcomes shutdown-outcomes)
  "Execute native ordered shutdown ONLY when `:draining` and `active-permits == 0`
and `close-executions == 0`. Guarantees drain-before-shutdown and exactly-once close."
  (cond
    ((eq (otel-st-phase st) :closed)
     (list :already-closed st))
    ((not (eq (otel-st-phase st) :draining))
     (list :not-closing st))
    ((> (otel-st-permits st) 0)
     (list :waiting-drain st))
    ((not (equal (otel-st-close-execs st) 0))
     (list :already-closed st))
    (t
     (let* ((sd   (otel-shutdown-all flush-p flush-outcomes shutdown-outcomes
                                     (otel-st-live st)))
            (term (nth 0 sd))
            (rem  (nth 1 sd))
            (ord  (nth 2 sd)))
       (list :closed
             (make-otel-state :closed
                              0
                              (otel-st-max-permits st)
                              (+ (otel-st-close-execs st) 1)
                              term
                              rem
                              ord
                              (cons term (otel-st-observers st))))))))

(defun otel-observe-close (st)
  "Concurrent close observer joining canonical `Deferred` / `PreparedDeferred` completion."
  (if (eq (otel-st-phase st) :closed)
      (let ((term (otel-st-term-result st)))
        (list :observed
              term
              (make-otel-state :closed
                               (otel-st-permits st)
                               (otel-st-max-permits st)
                               (otel-st-close-execs st)
                               term
                               (otel-st-live st)
                               (otel-st-order st)
                               (cons term (otel-st-observers st)))))
    (list :pending nil st)))

(defun otel-step (st ev)
  "Single lifecycle transition driven by event `ev`:
`(:admit)`, `(:release)`, `(:begin-close)`, `(:try-shutdown flush-p f-outs sd-outs)`, `(:observe-close)`."
  (let ((tag (car ev)))
    (cond
      ((eq tag :admit)        (nth 2 (otel-admit-operation st)))
      ((eq tag :release)      (otel-release-permit st))
      ((eq tag :begin-close)  (nth 1 (otel-begin-close st)))
      ((eq tag :try-shutdown) (nth 1 (otel-execute-shutdown-when-drained
                                      st (nth 1 ev) (nth 2 ev) (nth 3 ev))))
      ((eq tag :observe-close) (nth 2 (otel-observe-close st)))
      (t st))))

(defun otel-run-trace (st events)
  (if (atom events)
      st
    (otel-run-trace (otel-step st (car events)) (cdr events))))

(defun otel-seal-memory-check (st)
  "Coupling to `PreparedMemory::seal()` zero-leak audit:
succeeds (`:sealed-ok`) iff `:closed`, 0 active permits, 0 live providers, and exactly 1 close."
  (if (and (eq (otel-st-phase st) :closed)
           (equal (otel-st-permits st) 0)
           (null (otel-st-live st))
           (equal (otel-st-close-execs st) 1))
      :sealed-ok
    :sealed-defect))

;;; ===========================================================================
;;; Mandatory Domain 14 (Lifecycle) Theorems 1–9
;;; ===========================================================================

;; Theorem 1: Partial-acquire `Metrics` failure rolls back `Traces` with 0 live leaks.
(defthm partial-acquire-metrics-failure-rolls-back-traces
  (let ((res (otel-acquire-providers t nil logs-ok-p traces-rb-out metrics-rb-out max-permits)))
    (and (equal (nth 0 res) :err)
         (equal (nth 2 res) '(:traces))
         (equal (nth 3 res) nil))))

;; Theorem 2: Partial-acquire `Logs` failure rolls back BOTH `Traces` and `Metrics` with 0 live leaks.
(defthm partial-acquire-logs-failure-rolls-back-traces-and-metrics
  (let ((res (otel-acquire-providers t t nil traces-rb-out metrics-rb-out max-permits)))
    (and (equal (nth 0 res) :err)
         (equal (nth 2 res) '(:traces :metrics))
         (equal (nth 3 res) nil))))

;; Theorem 3: ANY partial acquisition failure NEVER leaks live SDK providers.
(defthm partial-acquire-failure-zero-leaks
  (let ((res (otel-acquire-providers t-ok m-ok l-ok t-rb m-rb max-permits)))
    (implies (equal (nth 0 res) :err)
             (equal (nth 3 res) nil))))

(local
 (defthm otel-teardown-list-of-3
   (implies (equal live '(:traces :metrics :logs))
            (and (equal (nth 0 (otel-teardown-list '(:logs :traces :metrics)
                                                   :shutdown sd-outs live fail nil))
                        nil)
                 (equal (nth 2 (otel-teardown-list '(:logs :traces :metrics)
                                                   :shutdown sd-outs live fail nil))
                        '(:logs :traces :metrics))))))

;; Theorem 4: Exhaustive ordered teardown ALWAYS closes `(:logs :traces :metrics)`
;; leaving 0 live providers — even under `:sdk-err`, `:panic`, or `:budget-expired`!
(defthm ordered-teardown-exhaustive-logs-traces-metrics
  (let ((res (otel-shutdown-all flush-p
                                (list fl-l fl-t fl-m)
                                (list sd-l sd-t sd-m)
                                '(:traces :metrics :logs))))
    (and (equal (nth 1 res) nil)
         (equal (nth 2 res) '(:logs :traces :metrics))
         (implies (or (not (eq sd-l :ok))
                      (not (eq sd-t :ok))
                      (not (eq sd-m :ok)))
                  (and (equal (car (nth 0 res)) :err)
                       (consp (cadr (nth 0 res))))))))

(local
 (defthm otel-shutdown-all-summary
   (let ((res (otel-shutdown-all flush-p f-outs sd-outs '(:traces :metrics :logs))))
     (and (equal (nth 1 res) nil)
          (equal (nth 2 res) '(:logs :traces :metrics))))))

(local (in-theory (disable otel-shutdown-all)))

;; Theorem 5: Drain-before-shutdown — native shutdown CANNOT run while `active-permits > 0`.
(defthm drain-before-shutdown-requires-zero-active-permits
  (implies (and (otel-state-invariant-p st)
                (> (otel-st-permits st) 0))
           (let ((res (otel-execute-shutdown-when-drained st flush-p f-outs sd-outs)))
             (and (not (equal (nth 0 res) :closed))
                  (equal (nth 1 res) st)
                  (not (equal (otel-st-phase (nth 1 res)) :closed))
                  (equal (otel-st-close-execs (nth 1 res)) 0)))))

;; Theorem 6: Single step preserves global `OwnedProviders`/`PreparedOwnedProviders` invariant.
(defthm otel-step-preserves-invariant
  (implies (otel-state-invariant-p st)
           (otel-state-invariant-p (otel-step st ev))))

;; Theorem 7: Arbitrary interleaved trace preserves invariant (inductive safety across all traces).
(defthm otel-trace-preserves-invariant
  (implies (otel-state-invariant-p st)
           (otel-state-invariant-p (otel-run-trace st events)))
  :hints (("Goal" :induct (otel-run-trace st events)
                  :in-theory (disable otel-step otel-state-invariant-p))))

;; Theorem 8: Monotonic post-close `:provider-closed` — once closing begins (not `:open`),
;; admission ALWAYS returns `:provider-closed` and NO subsequent trace EVER returns to `:open`.
(local
 (defthm otel-step-never-reopens
   (implies (and (otel-state-invariant-p st)
                 (not (equal (otel-st-phase st) :open)))
            (not (equal (otel-st-phase (otel-step st ev)) :open)))))

(local
 (defthm otel-trace-never-reopens
   (implies (and (otel-state-invariant-p st)
                 (not (equal (otel-st-phase st) :open)))
            (not (equal (otel-st-phase (otel-run-trace st events)) :open)))
   :hints (("Goal" :induct (otel-run-trace st events)
                   :in-theory (disable otel-step otel-state-invariant-p otel-st-phase))
           ("Subgoal *1/2"
            :use ((:instance otel-step-preserves-invariant (ev (car events)))
                  (:instance otel-step-never-reopens (ev (car events))))))))

(defthm post-close-monotonic-provider-closed
  (implies (and (otel-state-invariant-p st)
                (not (eq (otel-st-phase st) :open)))
           (let* ((after (otel-run-trace st events))
                  (adm   (otel-admit-operation after)))
             (and (not (eq (otel-st-phase after) :open))
                  (equal (nth 0 adm) :err)
                  (equal (nth 1 adm) :provider-closed)
                  (equal (nth 2 adm) after))))
  :hints (("Goal" :in-theory (disable otel-run-trace otel-state-invariant-p otel-st-phase)
                  :use ((:instance otel-trace-never-reopens)))))

;; Theorem 9: Exactly-once close & concurrent observer convergence — once `:closed`,
;; native shutdown NEVER executes a second time (`close-executions == 1`), `terminal-result`
;; is immutable, and ALL concurrent observers receive the exact identical `terminal-result`.
(local
 (defthm otel-closed-phase-and-result-sticky-step
   (implies (and (otel-state-invariant-p st)
                 (equal (otel-st-phase st) :closed))
            (let ((st1 (otel-step st ev)))
              (and (equal (otel-st-phase st1) :closed)
                   (equal (otel-st-close-execs st1) 1)
                   (equal (otel-st-term-result st1) (otel-st-term-result st))
                   (otel-all-equal-p (otel-st-observers st1) (otel-st-term-result st)))))))

(defthm exactly-once-close-and-observer-convergence
  (implies (and (otel-state-invariant-p st)
                (eq (otel-st-phase st) :closed))
           (let ((after (otel-run-trace st events)))
             (and (eq (otel-st-phase after) :closed)
                  (equal (otel-st-close-execs after) 1)
                  (equal (otel-st-term-result after) (otel-st-term-result st))
                  (otel-all-equal-p (otel-st-observers after) (otel-st-term-result st)))))
  :hints (("Goal" :induct (otel-run-trace st events)
                  :in-theory (disable otel-step otel-state-invariant-p
                                      otel-st-phase otel-st-close-execs
                                      otel-st-term-result otel-st-observers))
          ("Subgoal *1/2"
           :use ((:instance otel-step-preserves-invariant (ev (car events)))
                 (:instance otel-closed-phase-and-result-sticky-step (ev (car events)))))
          ("Subgoal *1/1"
           :in-theory (enable otel-state-invariant-p))))

;; Theorem 10: Zero-leak `PreparedMemory::seal()` coupling — once closed (even under
;; `:sdk-err`, `:panic`, or `:budget-expired` on all 3 signals!), seal ALWAYS succeeds.
(defthm closed-provider-guarantees-zero-leak-seal
  (implies (and (otel-state-invariant-p st)
                (eq (otel-st-phase st) :closed))
           (equal (otel-seal-memory-check (otel-run-trace st events))
                  :sealed-ok))
  :hints (("Goal" :use ((:instance otel-trace-preserves-invariant)
                        (:instance exactly-once-close-and-observer-convergence))
                  :in-theory (disable otel-trace-preserves-invariant
                                      exactly-once-close-and-observer-convergence
                                      otel-run-trace))))
