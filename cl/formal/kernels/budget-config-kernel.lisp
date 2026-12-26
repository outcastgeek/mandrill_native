;;;; cl/formal/kernels/budget-config-kernel.lisp
;;;;
;;;; Domain 16: Guard-verified pure ANSI-CL configuration & alignment kernel:
;;;; - Exact checked power-of-two alignment (`align-up-u64-checked`) with u64 overflow detection
;;;; - Complete 24-field `MandrillBudgetConfig` + foundation floor & root-total validator
;;;; - Extended R9 runtime policy validator (`validate-runtime-policy-kernel`)
;;;;
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; compiled natively in SBCL via `cl/formal/mandrill-formal-kernels.asd` with
;;;; ZERO ACL2 runtime packages loaded.

(in-package "MANDRILL-FORMAL-KERNELS")

(local (include-book "arithmetic-3/floor-mod/floor-mod" :dir :system))

;;; 1. Architecture & ABI Constants -------------------------------------------

(defun u64-max-const ()
  "Maximum unsigned 64-bit integer (`u64::MAX = 2^64 - 1`)."
  (declare (xargs :guard t :verify-guards t))
  18446744073709551615)

(defun u32-max-const ()
  "Maximum unsigned 32-bit integer (`u32::MAX = 2^32 - 1`)."
  (declare (xargs :guard t :verify-guards t))
  4294967295)

(defun base-alignment-min ()
  "Minimum cache-line / AWS-LC base alignment floor (64 bytes)."
  (declare (xargs :guard t :verify-guards t))
  64)

(defun min-worker-stack-bytes-const ()
  "Minimum explicit OS worker thread stack size when non-zero (64 KiB)."
  (declare (xargs :guard t :verify-guards t))
  65536)

;;; Internal width predicates (pure ANSI CL + `kernel-compat.lisp`)

(defun bc-u32-p (x)
  (declare (xargs :guard t :verify-guards t))
  (and (natp x) (<= x (u32-max-const))))

(defun bc-u64-p (x)
  (declare (xargs :guard t :verify-guards t))
  (and (natp x) (<= x (u64-max-const))))

;;; 2. Exact Power-of-Two Predicate & Checked u64 Alignment -------------------

(defun power-of-two-p (n)
  "Exact recursive power-of-two recognizer: T iff N is a positive integer 2^k."
  (declare (xargs :guard t
                  :measure (if (posp n) n 0)
                  :verify-guards t))
  (cond
    ((not (posp n)) nil)
    ((equal n 1) t)
    ((equal (mod n 2) 0) (power-of-two-p (floor n 2)))
    (t nil)))

(local
 (defthm bc-power-of-two-implies-posp
   (implies (power-of-two-p n)
            (posp n))
   :rule-classes (:rewrite :forward-chaining :compound-recognizer)))

(defun align-up-u64-checked (bytes align)
  "Round BYTES up to a multiple of power-of-two ALIGN without overflowing u64::MAX.
Returns `(:err :invalid-alignment)`, `(:err :invalid-bytes)`, `(:err :overflow)`,
or `(:ok aligned)`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (power-of-two-p align))
     (list :err :invalid-alignment))
    ((not (bc-u64-p bytes))
     (list :err :invalid-bytes))
    (t
     (let* ((rem     (mod bytes align))
            (aligned (if (equal rem 0)
                         bytes
                       (+ bytes (- align rem)))))
       (if (> aligned (u64-max-const))
           (list :err :overflow)
         (list :ok aligned))))))

;;; 3. Full 24-Field `MandrillBudgetConfig` Validator -------------------------

(defun budget-partition-sum
    (process-bytes event-ring-bytes tokio-bytes rayon-bytes
     server-bytes html-bytes cms-bytes sql-bytes
     identity-bytes web-bytes otel-bytes tracing-bytes)
  "Exact sum of all 12 configured regional byte partitions in `MandrillBudgetConfig`."
  (declare (xargs :guard (and (natp process-bytes)
                              (natp event-ring-bytes)
                              (natp tokio-bytes)
                              (natp rayon-bytes)
                              (natp server-bytes)
                              (natp html-bytes)
                              (natp cms-bytes)
                              (natp sql-bytes)
                              (natp identity-bytes)
                              (natp web-bytes)
                              (natp otel-bytes)
                              (natp tracing-bytes))
                  :verify-guards t))
  (+ process-bytes
     event-ring-bytes
     tokio-bytes
     rayon-bytes
     server-bytes
     html-bytes
     cms-bytes
     sql-bytes
     identity-bytes
     web-bytes
     otel-bytes
     tracing-bytes))

(defun validate-budget-config-kernel
    (process-bytes
     event-ring-capacity
     event-ring-producers
     event-ring-takers
     panic-message-bytes
     event-ring-bytes
     tokio-workers
     tokio-task-admission
     tokio-blocking-admission
     tokio-timers
     tokio-bytes
     rayon-workers
     rayon-admission
     rayon-bytes
     server-bytes
     html-bytes
     cms-bytes
     sql-bytes
     identity-bytes
     web-bytes
     otel-bytes
     tracing-bytes
     error-detail-bytes
     diagnostic-capacity
     min-process
     min-ring
     min-tokio
     min-rayon
     root-total)
  "Validate all 24 fields of `MandrillBudgetConfig` against exact foundation demand
floors `(min-process min-ring min-tokio min-rayon root-total)`.
Returns `(:ok :valid)` or `(:err reason-keyword)`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ;; 1. Exact ABI integer width & non-negativity checks (all 24 fields + 5 bounds)
    ((not (bc-u64-p process-bytes))            (list :err :invalid-process-bytes))
    ((not (bc-u32-p event-ring-capacity))      (list :err :invalid-event-ring-capacity))
    ((not (bc-u32-p event-ring-producers))     (list :err :invalid-event-ring-producers))
    ((not (bc-u32-p event-ring-takers))        (list :err :invalid-event-ring-takers))
    ((not (bc-u32-p panic-message-bytes))      (list :err :invalid-panic-message-bytes))
    ((not (bc-u64-p event-ring-bytes))         (list :err :invalid-event-ring-bytes))
    ((not (bc-u32-p tokio-workers))            (list :err :invalid-tokio-workers))
    ((not (bc-u32-p tokio-task-admission))     (list :err :invalid-tokio-task-admission))
    ((not (bc-u32-p tokio-blocking-admission)) (list :err :invalid-tokio-blocking-admission))
    ((not (bc-u32-p tokio-timers))             (list :err :invalid-tokio-timers))
    ((not (bc-u64-p tokio-bytes))              (list :err :invalid-tokio-bytes))
    ((not (bc-u32-p rayon-workers))            (list :err :invalid-rayon-workers))
    ((not (bc-u32-p rayon-admission))          (list :err :invalid-rayon-admission))
    ((not (bc-u64-p rayon-bytes))              (list :err :invalid-rayon-bytes))
    ((not (bc-u64-p server-bytes))             (list :err :invalid-server-bytes))
    ((not (bc-u64-p html-bytes))               (list :err :invalid-html-bytes))
    ((not (bc-u64-p cms-bytes))                (list :err :invalid-cms-bytes))
    ((not (bc-u64-p sql-bytes))                (list :err :invalid-sql-bytes))
    ((not (bc-u64-p identity-bytes))           (list :err :invalid-identity-bytes))
    ((not (bc-u64-p web-bytes))                (list :err :invalid-web-bytes))
    ((not (bc-u64-p otel-bytes))               (list :err :invalid-otel-bytes))
    ((not (bc-u64-p tracing-bytes))            (list :err :invalid-tracing-bytes))
    ((not (bc-u32-p error-detail-bytes))       (list :err :invalid-error-detail-bytes))
    ((not (bc-u32-p diagnostic-capacity))      (list :err :invalid-diagnostic-capacity))
    ((not (bc-u64-p min-process))              (list :err :invalid-min-process))
    ((not (bc-u64-p min-ring))                 (list :err :invalid-min-ring))
    ((not (bc-u64-p min-tokio))                (list :err :invalid-min-tokio))
    ((not (bc-u64-p min-rayon))                (list :err :invalid-min-rayon))
    ((not (bc-u64-p root-total))               (list :err :invalid-root-total))
    ;; 2. Minimum non-zero capacity invariants (zero silent clamping)
    ((< tokio-workers 2)                       (list :err :tokio-workers-too-low))
    ((< event-ring-capacity 1)                 (list :err :non-positive-event-ring-capacity))
    ((< event-ring-producers 1)                (list :err :non-positive-event-ring-producers))
    ((< event-ring-takers 1)                   (list :err :non-positive-event-ring-takers))
    ((< panic-message-bytes 1)                 (list :err :non-positive-panic-message-bytes))
    ((< tokio-task-admission 1)                (list :err :non-positive-tokio-task-admission))
    ((< tokio-blocking-admission 1)            (list :err :non-positive-tokio-blocking-admission))
    ((< tokio-timers 1)                        (list :err :non-positive-tokio-timers))
    ((< error-detail-bytes 1)                  (list :err :non-positive-error-detail-bytes))
    ((< diagnostic-capacity 1)                 (list :err :non-positive-diagnostic-capacity))
    ;; 3. Symmetric Rayon enable/disable invariant
    ((not (equal (> rayon-workers 0) (> rayon-admission 0)))
     (list :err :asymmetric-rayon-config))
    ((and (= rayon-workers 0) (> rayon-bytes 0))
     (list :err :asymmetric-rayon-bytes))
    ((and (> rayon-workers 0) (< rayon-bytes min-rayon))
     (list :err :rayon-underbudget))
    ;; 4. Exact foundation demand floors
    ((< process-bytes min-process)             (list :err :process-underbudget))
    ((< event-ring-bytes min-ring)             (list :err :event-ring-underbudget))
    ((< tokio-bytes min-tokio)                 (list :err :tokio-underbudget))
    ;; 5. Partition sum overflow & root-total containment check
    (t
     (let ((part-sum (budget-partition-sum
                      process-bytes event-ring-bytes tokio-bytes rayon-bytes
                      server-bytes html-bytes cms-bytes sql-bytes
                      identity-bytes web-bytes otel-bytes tracing-bytes)))
       (cond
         ((> part-sum (u64-max-const))
          (list :err :partition-sum-overflow))
         ((and (> root-total 0) (> part-sum root-total))
          (list :err :partition-sum-exceeds-root-total))
         (t
          (list :ok :valid)))))))

;;; 4. Extended R9 Runtime Policy Validator -----------------------------------

(defun validate-runtime-policy-kernel
    (memory-policy
     custom-alignment
     provider-drain-observers
     event-ring-cleanup-entries
     run-frames-cancellation-listeners
     run-frames-child-groups
     panic-overflow
     inflight-capacity
     teardown-task-abort-ms
     teardown-drain-timeout-ms
     diagnostic-overflow
     tokio-max-blocking-threads
     tokio-worker-stack-bytes
     tokio-thread-keep-alive-ms
     install-os-signal-cancel
     rayon-stack-bytes)
  "Validate all 16 extended R9 runtime policy fields.
Returns `(:ok :valid)` or `(:err reason-keyword)`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (or (equal memory-policy 0) (equal memory-policy 1)))
     (list :err :invalid-memory-policy))
    ((not (or (equal custom-alignment 0)
              (and (bc-u64-p custom-alignment)
                   (power-of-two-p custom-alignment)
                   (>= custom-alignment (base-alignment-min)))))
     (list :err :invalid-custom-alignment))
    ((not (and (bc-u64-p provider-drain-observers)
               (>= provider-drain-observers 1)))
     (list :err :invalid-provider-drain-observers))
    ((not (and (bc-u64-p event-ring-cleanup-entries)
               (>= event-ring-cleanup-entries 1)))
     (list :err :invalid-event-ring-cleanup-entries))
    ((not (and (bc-u64-p run-frames-cancellation-listeners)
               (>= run-frames-cancellation-listeners 1)))
     (list :err :invalid-run-frames-cancellation-listeners))
    ((not (bc-u64-p run-frames-child-groups))
     (list :err :invalid-run-frames-child-groups))
    ((not (or (equal panic-overflow 0) (equal panic-overflow 1)))
     (list :err :invalid-panic-overflow))
    ((not (bc-u64-p inflight-capacity))
     (list :err :invalid-inflight-capacity))
    ((not (and (bc-u64-p teardown-task-abort-ms)
               (>= teardown-task-abort-ms 1)))
     (list :err :invalid-teardown-task-abort-ms))
    ((not (and (bc-u64-p teardown-drain-timeout-ms)
               (>= teardown-drain-timeout-ms 1)))
     (list :err :invalid-teardown-drain-timeout-ms))
    ((not (or (equal diagnostic-overflow 0) (equal diagnostic-overflow 1)))
     (list :err :invalid-diagnostic-overflow))
    ((not (bc-u64-p tokio-max-blocking-threads))
     (list :err :invalid-tokio-max-blocking-threads))
    ((not (or (equal tokio-worker-stack-bytes 0)
              (and (bc-u64-p tokio-worker-stack-bytes)
                   (>= tokio-worker-stack-bytes (min-worker-stack-bytes-const)))))
     (list :err :invalid-tokio-worker-stack-bytes))
    ((not (bc-u64-p tokio-thread-keep-alive-ms))
     (list :err :invalid-tokio-thread-keep-alive-ms))
    ((not (or (equal install-os-signal-cancel 0) (equal install-os-signal-cancel 1)))
     (list :err :invalid-install-os-signal-cancel))
    ((not (or (equal rayon-stack-bytes 0)
              (and (bc-u64-p rayon-stack-bytes)
                   (>= rayon-stack-bytes (min-worker-stack-bytes-const)))))
     (list :err :invalid-rayon-stack-bytes))
    (t
     (list :ok :valid))))
