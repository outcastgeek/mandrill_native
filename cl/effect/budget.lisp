;;;; cl/effect/budget.lisp
;;;;
;;;; Compile-time / macroexpansion-time memory budget verification macro
;;;; (`effect-budget:verified-budget`) standing strictly on Rust's authoritative
;;;; demand calculators via `mandrill-ffi:compute-demand` and
;;;; `mandrill-ffi:query-*-demand` (`libmandrill_comptime_v1`).
;;;;
;;;; ZERO magic minimums, ZERO silent clamps, and ZERO direct `cffi` usage
;;;; outside `cl/mandrill_ffi`: every required capacity and byte budget MUST be
;;;; explicitly provided by the consumer and is rejected at macroexpansion time
;;;; with `mandrill-ffi:mandrill-budget-compile-error` if below exact Rust demand.

(in-package #:effect-budget)

;;; ---------------------------------------------------------------------------
;;; Budget Inspection & Exact Per-Slot Capacity Derivation
;;; ---------------------------------------------------------------------------

(defun %require-nonneg-int (plist key label)
  (let ((val (getf plist key :%missing%)))
    (when (eq val :%missing%)
      (error 'mandrill-ffi:mandrill-budget-compile-error
             :diagnostic (format nil "Missing required budget parameter ~S (~A)" key label)))
    (unless (and (integerp val) (>= val 0))
      (error 'mandrill-ffi:mandrill-budget-compile-error
             :diagnostic (format nil "Budget parameter ~S (~A) must be a non-negative integer, got ~S"
                                 key label val)))
    val))

(defun budget-plist-get (budget-plist key)
  "Read `key` from a verified budget plist, signaling an error if absent."
  (let ((val (getf budget-plist key :%missing%)))
    (when (eq val :%missing%)
      (error "Missing key ~S in verified budget plist" key))
    val))

(defun budget-concurrency (budget-plist)
  "Return the verified concurrency divisor (`:tokio-task-admission`, guaranteed >= 1)."
  (let ((n (budget-plist-get budget-plist :tokio-task-admission)))
    (unless (and (integerp n) (>= n 1))
      (error 'mandrill-ffi:mandrill-budget-compile-error
             :diagnostic (format nil "Verified budget :tokio-task-admission must be >= 1, got ~S" n)))
    n))

(defun budget-per-slot-bytes (budget-plist region-key &key (divisor 1))
  "Derive an exact per-operation byte capacity `floor(region_bytes / (concurrency * divisor))`
   from `budget-plist` via the ACL2 guard-verified `budget-per-slot-kernel`
   (ZERO magic numbers, ZERO silent clamps)."
  (unless (and (integerp divisor) (>= divisor 1))
    (error "budget-per-slot-bytes divisor must be >= 1, got ~S" divisor))
  (let* ((region-bytes (budget-plist-get budget-plist region-key))
         (concurrency  (budget-concurrency budget-plist))
         (res (mandrill-formal-kernels:budget-per-slot-kernel region-bytes concurrency divisor)))
    (if (eq (car res) :ok)
        (cadr res)
        (error 'mandrill-ffi:mandrill-budget-compile-error
               :diagnostic (format nil "Derived per-slot capacity for ~S is 0 (region=~D bytes, slots=~D)"
                                   region-key region-bytes (* concurrency divisor))))))

(defun budget-html-cap-bytes (budget-plist &key (divisor 1))
  "Derive per-render HTML/SSE/Suspense byte capacity from `:html-bytes`."
  (budget-per-slot-bytes budget-plist :html-bytes :divisor divisor))

(defun budget-json-cap-bytes (budget-plist &key (divisor 1))
  "Derive per-encode JSON writer byte capacity from `:server-bytes` (or `:process-bytes` when server=0)."
  (let ((srv (budget-plist-get budget-plist :server-bytes)))
    (if (> srv 0)
        (budget-per-slot-bytes budget-plist :server-bytes :divisor divisor)
        (budget-per-slot-bytes budget-plist :process-bytes :divisor divisor))))

(defun budget-identity-cap-bytes (budget-plist &key (divisor 1))
  "Derive per-operation identity cookie/CSRF/session/flash byte capacity from `:identity-bytes`."
  (budget-per-slot-bytes budget-plist :identity-bytes :divisor divisor))

(defun budget-server-cap-bytes (budget-plist &key (divisor 1))
  "Derive per-request synthetic HTTP header/body byte capacity from `:server-bytes`."
  (budget-per-slot-bytes budget-plist :server-bytes :divisor divisor))

(defun budget-web-cap-bytes (budget-plist &key (divisor 1))
  "Derive per-request web security/i18n/CSP byte capacity from `:web-bytes`."
  (budget-per-slot-bytes budget-plist :web-bytes :divisor divisor))

;;; ---------------------------------------------------------------------------
;;; Authoritative Demand Verification (100% Delegated to `mandrill-ffi`)
;;; ---------------------------------------------------------------------------

(defun %assert-bridge-floor (label supplied-bytes min-bytes required-align)
  "Validate `supplied-bytes >= min-bytes` via the ACL2 guard-verified `budget-assert-floor-kernel`."
  (let ((res (mandrill-formal-kernels:budget-assert-floor-kernel supplied-bytes min-bytes)))
    (unless (eq (car res) :ok)
      (error 'mandrill-ffi:mandrill-budget-compile-error
             :diagnostic
             (format nil "~A budget (~D bytes) is below exact Rust demand (~D bytes, align ~D)"
                     label supplied-bytes min-bytes required-align))))
  (values min-bytes required-align))

(defun verify-budget-plist (raw-plist &key html-cap cms-cap tracing-cap
                                           otel-cap sql-cap identity-cap web-cap asgi-cap policy)
  "Validate every field of `raw-plist` via ACL2 Domain 16 `validate-budget-config-kernel`
(and optional `policy` via `validate-runtime-policy-kernel`) BEFORE crossing FFI, then cross-check
against exact Rust demand calculators via `mandrill-ffi:compute-demand` / `compute-demand-with-policy`
and `mandrill-ffi:query-*-demand`.
Signals `mandrill-ffi:mandrill-budget-compile-error` if any field is missing, invalid,
or underbudgeted. Returns a normalized immutable budget plist matching `MandrillBudgetConfig`."
  (let* ((process-bytes (%require-nonneg-int raw-plist :process-bytes "REGION_PROCESS"))
         (event-ring-capacity (%require-nonneg-int raw-plist :event-ring-capacity "event ring slots"))
         (event-ring-producers (%require-nonneg-int raw-plist :event-ring-producers "event ring producers"))
         (event-ring-takers (%require-nonneg-int raw-plist :event-ring-takers "event ring takers"))
         (panic-message-bytes (%require-nonneg-int raw-plist :panic-message-bytes "panic message bytes"))
         (event-ring-bytes (%require-nonneg-int raw-plist :event-ring-bytes "REGION_EVENT_RING"))
         (tokio-workers (%require-nonneg-int raw-plist :tokio-workers "Tokio worker threads"))
         (tokio-task-admission (%require-nonneg-int raw-plist :tokio-task-admission "Tokio task admission"))
         (tokio-blocking-admission (%require-nonneg-int raw-plist :tokio-blocking-admission "Tokio blocking admission"))
         (tokio-timers (%require-nonneg-int raw-plist :tokio-timers "PreparedTokioClock timers"))
         (tokio-bytes (%require-nonneg-int raw-plist :tokio-bytes "REGION_TOKIO"))
         (error-detail-bytes (%require-nonneg-int raw-plist :error-detail-bytes "error detail bytes"))
         (diagnostic-capacity (%require-nonneg-int raw-plist :diagnostic-capacity "diagnostic capacity"))
         ;; Optional subsystems explicitly default to 0 bytes (disabled, 0 bytes consumed per abi.rs)
         (rayon-workers (or (getf raw-plist :rayon-workers) 0))
         (rayon-admission (or (getf raw-plist :rayon-admission) 0))
         (rayon-bytes (or (getf raw-plist :rayon-bytes) 0))
         (server-bytes (or (getf raw-plist :server-bytes) 0))
         (html-bytes (or (getf raw-plist :html-bytes) 0))
         (cms-bytes (or (getf raw-plist :cms-bytes) 0))
         (sql-bytes (or (getf raw-plist :sql-bytes) 0))
         (identity-bytes (or (getf raw-plist :identity-bytes) 0))
         (web-bytes (or (getf raw-plist :web-bytes) 0))
         (otel-bytes (or (getf raw-plist :otel-bytes) 0))
         (tracing-bytes (or (getf raw-plist :tracing-bytes) 0))
         (normalized
           (list :process-bytes process-bytes
                 :event-ring-capacity event-ring-capacity
                 :event-ring-producers event-ring-producers
                 :event-ring-takers event-ring-takers
                 :panic-message-bytes panic-message-bytes
                 :event-ring-bytes event-ring-bytes
                 :tokio-workers tokio-workers
                 :tokio-task-admission tokio-task-admission
                 :tokio-blocking-admission tokio-blocking-admission
                 :tokio-timers tokio-timers
                 :tokio-bytes tokio-bytes
                 :rayon-workers rayon-workers
                 :rayon-admission rayon-admission
                 :rayon-bytes rayon-bytes
                 :server-bytes server-bytes
                 :html-bytes html-bytes
                 :cms-bytes cms-bytes
                 :sql-bytes sql-bytes
                 :identity-bytes identity-bytes
                 :web-bytes web-bytes
                 :otel-bytes otel-bytes
                 :tracing-bytes tracing-bytes
                 :error-detail-bytes error-detail-bytes
                 :diagnostic-capacity diagnostic-capacity)))

    ;; 0. Fail-closed ACL2 Domain 16 pre-FFI structural & policy validation (zero spec-vs-impl drift)
    (let ((pre-check (effect-internal:validate-budget-config-fields normalized)))
      (unless (eq (first pre-check) :ok)
        (error 'mandrill-ffi:mandrill-budget-compile-error
               :diagnostic (format nil "Budget config rejected by ACL2 validate-budget-config-kernel: ~S"
                                   (second pre-check)))))
    (when policy
      (let ((pol-check (effect-internal:validate-runtime-policy-fields policy)))
        (unless (eq (first pol-check) :ok)
          (error 'mandrill-ffi:mandrill-budget-compile-error
                 :diagnostic (format nil "Runtime policy rejected by ACL2 validate-runtime-policy-kernel: ~S"
                                     (second pol-check))))))

    ;; 1. Verify foundation demand via `compute-demand` (or `compute-demand-with-policy`)
    (let ((cfg-struct (apply #'mandrill-ffi:make-budget-config normalized)))
      (multiple-value-bind (status report)
          (if policy
              (mandrill-ffi:compute-demand-with-policy
               cfg-struct (effect-internal:ensure-runtime-policy-config policy))
              (mandrill-ffi:compute-demand cfg-struct))
        (unless (and (= status mandrill-ffi:+mandrill-status-ok+) report)
          (error 'mandrill-ffi:mandrill-budget-compile-error
                 :diagnostic (format nil "Rust compute-demand rejected budget config (status=~D)" status)))
        (let* ((min-process (mandrill-ffi:demand-report-min-process-bytes report))
               (min-ring (mandrill-ffi:demand-report-min-event-ring-bytes report))
               (min-tokio (mandrill-ffi:demand-report-min-tokio-bytes report))
               (min-rayon (mandrill-ffi:demand-report-min-rayon-bytes report))
               (align (mandrill-ffi:demand-report-required-alignment report))
               (floor-check (effect-internal:validate-budget-config-fields
                             normalized
                             :min-process min-process
                             :min-ring min-ring
                             :min-tokio min-tokio
                             :min-rayon min-rayon
                             :root-total 0)))
          (unless (eq (first floor-check) :ok)
            (error 'mandrill-ffi:mandrill-budget-compile-error
                   :diagnostic
                   (format nil "Budget is below exact Rust demand (failed ACL2 foundation-floor check ~S; min-process=~D, min-ring=~D, min-tokio=~D, min-rayon=~D, align=~D)"
                           (second floor-check) min-process min-ring min-tokio min-rayon align))))))

    ;; 2. Cross-check Tokio & Rayon through `libmandrill_comptime_v1` typed demand calculators
    (multiple-value-bind (min-bytes align)
        (mandrill-ffi:query-tokio-demand :tokio-workers tokio-workers
                                         :task-admission tokio-task-admission
                                         :blocking-admission tokio-blocking-admission
                                         :timers tokio-timers)
      (%assert-bridge-floor "Tokio" tokio-bytes min-bytes align))
    (multiple-value-bind (min-bytes align)
        (mandrill-ffi:query-rayon-demand :workers rayon-workers
                                         :admission rayon-admission)
      (%assert-bridge-floor "Rayon" rayon-bytes min-bytes align))

    ;; 3. Verify any caller-supplied optional bridge capacity plists against declared byte budgets
    (when html-cap
      (multiple-value-bind (min-bytes align)
          (apply #'mandrill-ffi:query-html-demand html-cap)
        (%assert-bridge-floor "HTML" html-bytes min-bytes align)))
    (when cms-cap
      (multiple-value-bind (min-bytes align)
          (apply #'mandrill-ffi:query-cms-demand cms-cap)
        (%assert-bridge-floor "CMS" cms-bytes min-bytes align)))
    (when tracing-cap
      (multiple-value-bind (min-bytes align)
          (apply #'mandrill-ffi:query-tracing-demand tracing-cap)
        (%assert-bridge-floor "Tracing" tracing-bytes min-bytes align)))
    (when otel-cap
      (multiple-value-bind (min-bytes align)
          (apply #'mandrill-ffi:query-otel-demand otel-cap)
        (%assert-bridge-floor "OTel" otel-bytes min-bytes align)))
    (when sql-cap
      (multiple-value-bind (min-bytes align)
          (apply #'mandrill-ffi:query-sql-demand sql-cap)
        (%assert-bridge-floor "SQL" sql-bytes min-bytes align)))
    (when identity-cap
      (multiple-value-bind (min-bytes align)
          (apply #'mandrill-ffi:query-identity-demand identity-cap)
        (%assert-bridge-floor "Identity" identity-bytes min-bytes align)))
    (when web-cap
      (multiple-value-bind (min-bytes align)
          (apply #'mandrill-ffi:query-web-demand web-cap)
        (%assert-bridge-floor "Web" web-bytes min-bytes align)))
    (when asgi-cap
      (multiple-value-bind (min-bytes align)
          (apply #'mandrill-ffi:query-asgi-demand asgi-cap)
        (%assert-bridge-floor "ASGI" server-bytes min-bytes align)))

    normalized))

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defconstant +max-budget-macroexpand-depth+ 16)

  (defun %eval-budget-expr (form &optional (depth 0))
    "Pure compile-time evaluator for budget constants, unit forms (`effect:bytes`, `effect:ms`, `effect:seconds`),
     keyword plists, quoted literals, bound constant symbols, and arithmetic expressions — ZERO `cl:eval`!"
    (when (> depth +max-budget-macroexpand-depth+)
      (error 'mandrill-ffi:mandrill-budget-compile-error
             :diagnostic (format nil "Budget expression exceeded max macroexpansion depth: ~S" form)))
    (cond
      ((or (integerp form) (keywordp form) (stringp form) (eq form t) (null form))
       form)
      ((symbolp form)
       (if (boundp form)
           (symbol-value form)
           (error 'mandrill-ffi:mandrill-budget-compile-error
                  :diagnostic (format nil "Unbound symbol ~S in verified-budget expression" form))))
      ((consp form)
       (let ((op (first form))
             (args (rest form)))
         (cond
           ((keywordp op)
            (unless (evenp (length form))
              (error 'mandrill-ffi:mandrill-budget-compile-error
                     :diagnostic (format nil "Expected even-length keyword plist in verified-budget, got ~S" form)))
            (loop for (sk sv) on form by #'cddr
                  append (list sk (%eval-budget-expr sv (1+ depth)))))
           ((eq op 'quote)
            (first args))
           ((eq op 'list)
            (mapcar (lambda (a) (%eval-budget-expr a (1+ depth))) args))
           ((member op '(+ - * floor ceiling truncate expt ash max min) :test #'eq)
            (apply (symbol-function op)
                   (mapcar (lambda (a) (%eval-budget-expr a (1+ depth))) args)))
           ((and (symbolp op) (macro-function op))
            (%eval-budget-expr (macroexpand-1 form) (1+ depth)))
           (t
            (error 'mandrill-ffi:mandrill-budget-compile-error
                   :diagnostic (format nil "Unsupported compile-time expression ~S in verified-budget (expected integer, `(effect:bytes ...)`, arithmetic, plist, or bound constant)" form))))))
      (t
       (error 'mandrill-ffi:mandrill-budget-compile-error
              :diagnostic (format nil "Unsupported value ~S in verified-budget" form)))))

  (defun %resolve-budget-val (v)
    (%eval-budget-expr v))

  (defun %declarative-budget-p (plist)
    "Return T when `plist` uses concise declarative `:memory` or subsystem clauses."
    (loop for (k nil) on plist by #'cddr
          thereis (member k '(:memory :server :html :sql :identity :web :cms
                              :otel :tracing :tokio :event-ring :rayon
                              :server-pct :html-pct :sql-pct :identity-pct
                              :web-pct :cms-pct :otel-pct :tracing-pct :rayon-pct)
                          :test #'eq)))

  (defun %require-budget-opt (label &rest candidates)
    "Return the first non-nil candidate or fail at compile time (zero hidden magic defaults)."
    (or (find-if-not #'null candidates)
        (error 'mandrill-ffi:mandrill-budget-compile-error
               :diagnostic (format nil "Declarative verified-budget requires explicit ~A" label))))

  (defun %has-capacity-keys-p (sub)
    "True when subsystem plist SUB carries explicit capacity keys beyond `:pct`, `:bytes`, and `:enabled`."
    (and (listp sub)
         (loop for (k nil) on sub by #'cddr
               thereis (not (member k '(:pct :bytes :enabled) :test #'eq)))))

  (defun %normalize-html-cap (sub panic-b)
    "Validate explicit HTML capacity fields in SUB with ZERO silent magic defaults."
    (list :max-concurrent-streams
          (%require-budget-opt ":html :max-concurrent-streams" (getf sub :max-concurrent-streams))
          :max-concurrent-suspense
          (%require-budget-opt ":html :max-concurrent-suspense" (getf sub :max-concurrent-suspense))
          :max-boundaries-per-suspense
          (%require-budget-opt ":html :max-boundaries-per-suspense" (getf sub :max-boundaries-per-suspense))
          :max-prefix-bytes
          (%require-budget-opt ":html :max-prefix-bytes" (getf sub :max-prefix-bytes))
          :max-suffix-bytes
          (%require-budget-opt ":html :max-suffix-bytes" (getf sub :max-suffix-bytes))
          :max-chunk-bytes
          (%require-budget-opt ":html :max-chunk-bytes" (getf sub :max-chunk-bytes))
          :max-sse-frame-bytes
          (%require-budget-opt ":html :max-sse-frame-bytes" (getf sub :max-sse-frame-bytes))
          :panic-message-bytes
          (%require-budget-opt ":html :panic-message-bytes" (getf sub :panic-message-bytes) panic-b)))

  (defun %normalize-cms-cap (sub)
    "Validate explicit CMS capacity fields in SUB with ZERO silent magic defaults."
    (list :forms
          (%require-budget-opt ":cms :forms" (or (getf sub :forms) (getf sub :forms-cap)))
          :form-fields
          (%require-budget-opt ":cms :form-fields" (getf sub :form-fields))
          :form-bytes
          (%require-budget-opt ":cms :form-bytes" (getf sub :form-bytes))
          :validation-results
          (%require-budget-opt ":cms :validation-results" (or (getf sub :validation-results) (getf sub :validation-cap)))
          :validation-issues
          (%require-budget-opt ":cms :validation-issues" (getf sub :validation-issues))
          :validation-bytes
          (%require-budget-opt ":cms :validation-bytes" (getf sub :validation-bytes))
          :localized-drafts
          (%require-budget-opt ":cms :localized-drafts" (or (getf sub :localized-drafts) (getf sub :drafts-cap)))
          :localized-draft-bytes
          (%require-budget-opt ":cms :localized-draft-bytes" (getf sub :localized-draft-bytes))
          :event-frames
          (%require-budget-opt ":cms :event-frames" (getf sub :event-frames))
          :event-frame-bytes
          (%require-budget-opt ":cms :event-frame-bytes" (getf sub :event-frame-bytes))))

  (defun %expand-declarative-budget (args)
    "Expand concise declarative budget clauses into a compile-time Rust-verified
`MandrillBudgetConfig` plist with ZERO hidden library byte cushions or silent clamps.

Consumer supplies `:memory` (total bytes), `:workers`, `:max-concurrency`,
`:panic-message-bytes`, and explicit `*-pct` / `*-bytes` partitions. Foundation
minimums (`event-ring`, `tokio`, `rayon`, `process`) are computed mathematically
via Rust's `mandrill-ffi:compute-demand`, and remaining bytes inside `:memory` are
partitioned strictly by the consumer's explicit percentages."
    (let* ((resolved (loop for (k v) on args by #'cddr
                           append (list k (%resolve-budget-val v))))
           (total-memory (%require-budget-opt ":memory total byte budget" (getf resolved :memory)))
           (workers (or (getf resolved :workers) (getf resolved :tokio-workers)))
           (max-conc (or (getf resolved :max-concurrency) (getf resolved :event-ring-capacity)))
           (ev-sub (getf resolved :event-ring))
           (tk-sub (getf resolved :tokio))
           (ry-sub (getf resolved :rayon))
           (srv-sub (getf resolved :server))
           (html-sub (getf resolved :html))
           (sql-sub (getf resolved :sql))
           (id-sub (getf resolved :identity))
           (web-sub (getf resolved :web))
           (cms-sub (getf resolved :cms))
           (otel-sub (getf resolved :otel))
           (tr-sub (getf resolved :tracing))
           (ev-cap (%require-budget-opt ":max-concurrency or :event-ring-capacity"
                                        (and (listp ev-sub) (getf ev-sub :capacity))
                                        (getf resolved :event-ring-capacity)
                                        max-conc))
           (ev-prod (%require-budget-opt ":workers or :event-ring-producers"
                                         (and (listp ev-sub) (getf ev-sub :producers))
                                         (getf resolved :event-ring-producers)
                                         workers))
           (ev-take (%require-budget-opt ":workers or :event-ring-takers"
                                         (and (listp ev-sub) (getf ev-sub :takers))
                                         (getf resolved :event-ring-takers)
                                         workers))
           (panic-b (%require-budget-opt ":panic-message-bytes"
                                         (and (listp ev-sub) (getf ev-sub :panic-message-bytes))
                                         (getf resolved :panic-message-bytes)))
           (tk-workers (%require-budget-opt ":workers or :tokio-workers"
                                            (and (listp tk-sub) (getf tk-sub :workers))
                                            (getf resolved :tokio-workers)
                                            workers))
           (tk-tasks (%require-budget-opt ":max-concurrency or :tokio-task-admission"
                                          (and (listp tk-sub) (getf tk-sub :task-admission))
                                          (getf resolved :tokio-task-admission)
                                          max-conc))
           (tk-block (%require-budget-opt ":workers or :tokio-blocking-admission"
                                          (and (listp tk-sub) (getf tk-sub :blocking-admission))
                                          (getf resolved :tokio-blocking-admission)
                                          workers))
           (tk-timers (%require-budget-opt ":max-concurrency or :tokio-timers"
                                           (and (listp tk-sub) (getf tk-sub :timers))
                                           (getf resolved :tokio-timers)
                                           max-conc))
           (ry-workers (or (and (listp ry-sub) (getf ry-sub :workers))
                           (getf resolved :rayon-workers)
                           0))
           (ry-adm (or (and (listp ry-sub) (getf ry-sub :admission))
                       (getf resolved :rayon-admission)
                       (if (> ry-workers 0) max-conc 0)))
           (err-bytes (or (getf resolved :error-detail-bytes) panic-b))
           (diag-cap (or (getf resolved :diagnostic-capacity) ev-cap))
           (html-cap (when (%has-capacity-keys-p html-sub)
                       (%normalize-html-cap html-sub panic-b)))
           (cms-cap (when (and (%has-capacity-keys-p cms-sub)
                               (or (not (member :enabled cms-sub)) (getf cms-sub :enabled)))
                      (%normalize-cms-cap cms-sub)))
           (pct-pairs (list (cons :server   (or (getf resolved :server-pct)   (and (listp srv-sub)  (getf srv-sub  :pct))))
                            (cons :html     (or (getf resolved :html-pct)     (and (listp html-sub) (getf html-sub :pct))))
                            (cons :sql      (or (getf resolved :sql-pct)      (and (listp sql-sub)  (getf sql-sub  :pct))))
                            (cons :identity (or (getf resolved :identity-pct) (and (listp id-sub)   (getf id-sub   :pct))))
                            (cons :web      (or (getf resolved :web-pct)      (and (listp web-sub)  (getf web-sub  :pct))))
                            (cons :cms      (or (getf resolved :cms-pct)      (and (listp cms-sub)  (getf cms-sub  :pct))))
                            (cons :otel     (or (getf resolved :otel-pct)     (and (listp otel-sub) (getf otel-sub :pct))))
                            (cons :tracing  (or (getf resolved :tracing-pct)  (and (listp tr-sub)   (getf tr-sub   :pct))))))
           (pct-sum (loop for (nil . p) in pct-pairs when p sum p)))
      (when (> pct-sum 100)
        (error 'mandrill-ffi:mandrill-budget-compile-error
               :diagnostic (format nil "Partition percentages sum to ~D% (> 100%)" pct-sum)))
      ;; Step 1: Validate probe via ACL2 Domain 16 kernel BEFORE querying Rust foundation demand
      (let* ((policy-plist (getf resolved :policy))
             (probe-plist
               (list :process-bytes 0
                     :event-ring-capacity ev-cap :event-ring-producers ev-prod
                     :event-ring-takers ev-take :panic-message-bytes panic-b
                     :event-ring-bytes 0
                     :tokio-workers tk-workers :tokio-task-admission tk-tasks
                     :tokio-blocking-admission tk-block :tokio-timers tk-timers
                     :tokio-bytes 0
                     :rayon-workers ry-workers :rayon-admission ry-adm :rayon-bytes 0
                     :error-detail-bytes err-bytes :diagnostic-capacity diag-cap))
             (probe-check (effect-internal:validate-budget-config-fields probe-plist)))
        (unless (eq (first probe-check) :ok)
          (error 'mandrill-ffi:mandrill-budget-compile-error
                 :diagnostic (format nil "Declarative budget rejected by ACL2 validate-budget-config-kernel: ~S"
                                     (second probe-check))))
        (when policy-plist
          (let ((pol-check (effect-internal:validate-runtime-policy-fields policy-plist)))
            (unless (eq (first pol-check) :ok)
              (error 'mandrill-ffi:mandrill-budget-compile-error
                     :diagnostic (format nil "Declarative budget :policy rejected by ACL2 validate-runtime-policy-kernel: ~S"
                                         (second pol-check))))))
        (let ((base-probe (apply #'mandrill-ffi:make-budget-config probe-plist)))
          (multiple-value-bind (status report)
              (if policy-plist
                  (mandrill-ffi:compute-demand-with-policy
                   base-probe (effect-internal:ensure-runtime-policy-config policy-plist))
                  (mandrill-ffi:compute-demand base-probe))
            (unless (and (= status mandrill-ffi:+mandrill-status-ok+) report)
              (error 'mandrill-ffi:mandrill-budget-compile-error
                     :diagnostic (format nil "Rust compute-demand rejected declarative budget (status=~D)" status)))
            (let* ((min-proc (mandrill-ffi:demand-report-min-process-bytes report))
                   (min-ring (mandrill-ffi:demand-report-min-event-ring-bytes report))
                   (min-tk   (mandrill-ffi:demand-report-min-tokio-bytes report))
                   (min-ry   (mandrill-ffi:demand-report-min-rayon-bytes report))
                   (ev-bytes (or (and (listp ev-sub) (getf ev-sub :bytes))
                                 (getf resolved :event-ring-bytes)
                                 min-ring))
                   (tk-bytes (or (and (listp tk-sub) (getf tk-sub :bytes))
                                 (getf resolved :tokio-bytes)
                                 min-tk))
                   (ry-bytes (or (and (listp ry-sub) (getf ry-sub :bytes))
                                 (getf resolved :rayon-bytes)
                                 min-ry))
                   (foundation (+ min-proc ev-bytes tk-bytes ry-bytes)))
              (when (< total-memory foundation)
                (error 'mandrill-ffi:mandrill-budget-compile-error
                       :diagnostic
                       (format nil "Total :memory (~D bytes) is below exact Rust foundation demand (~D bytes)"
                               total-memory foundation)))
              (let* ((distributable (- total-memory foundation))
                     (pct-ints (mapcar (lambda (pair) (or (cdr pair) 0)) pct-pairs))
                     (pct-res  (mandrill-formal-kernels:budget-pct-allocations-kernel distributable pct-ints)))
                (unless (eq (car pct-res) :ok)
                  (error 'mandrill-ffi:mandrill-budget-compile-error
                         :diagnostic (format nil "Partition percentages invalid (~S, sum=~D%)"
                                             (cadr pct-res) pct-sum)))
                (let ((pct-bytes-alist (mapcar (lambda (pair alloc)
                                                 (cons (car pair) (and (cdr pair) alloc)))
                                               pct-pairs (cadr pct-res))))
                  (flet ((sub-bytes (sub pct-key explicit-key)
                           (let ((explicit (or (and (listp sub) (getf sub :bytes))
                                               (getf resolved explicit-key)))
                                 (pct-alloc (cdr (assoc pct-key pct-bytes-alist))))
                             (cond
                               (explicit explicit)
                               (pct-alloc pct-alloc)
                               ((or (eq sub t)
                                    (and (listp sub) sub
                                         (or (not (member :enabled sub)) (getf sub :enabled))))
                                (error 'mandrill-ffi:mandrill-budget-compile-error
                                       :diagnostic
                                       (format nil "Enabled subsystem ~S requires explicit :bytes or ~A-pct"
                                               pct-key pct-key)))
                               (t 0)))))
                    (let* ((server-bytes   (sub-bytes srv-sub  :server   :server-bytes))
                           (html-bytes     (sub-bytes html-sub :html     :html-bytes))
                           (cms-bytes      (sub-bytes cms-sub  :cms      :cms-bytes))
                           (sql-bytes      (sub-bytes sql-sub  :sql      :sql-bytes))
                           (identity-bytes (sub-bytes id-sub   :identity :identity-bytes))
                           (web-bytes      (sub-bytes web-sub  :web      :web-bytes))
                           (otel-bytes     (sub-bytes otel-sub :otel     :otel-bytes))
                           (tracing-bytes  (sub-bytes tr-sub   :tracing  :tracing-bytes))
                           (subs-sum (+ server-bytes html-bytes cms-bytes sql-bytes
                                        identity-bytes web-bytes otel-bytes tracing-bytes))
                           (proc-bytes (or (getf resolved :process-bytes)
                                           (- total-memory (+ ev-bytes tk-bytes ry-bytes subs-sum)))))
                      (when (< proc-bytes min-proc)
                        (error 'mandrill-ffi:mandrill-budget-compile-error
                               :diagnostic
                               (format nil "Subsystem allocations (~D bytes) leave ~D process bytes (< Rust minimum ~D)"
                                       subs-sum proc-bytes min-proc)))
                      (verify-budget-plist
                       (list :process-bytes proc-bytes
                             :event-ring-capacity ev-cap :event-ring-producers ev-prod
                             :event-ring-takers ev-take :panic-message-bytes panic-b
                             :event-ring-bytes ev-bytes
                             :tokio-workers tk-workers :tokio-task-admission tk-tasks
                             :tokio-blocking-admission tk-block :tokio-timers tk-timers
                             :tokio-bytes tk-bytes
                             :rayon-workers ry-workers :rayon-admission ry-adm
                             :rayon-bytes ry-bytes
                             :server-bytes server-bytes :html-bytes html-bytes
                             :cms-bytes cms-bytes :sql-bytes sql-bytes
                             :identity-bytes identity-bytes :web-bytes web-bytes
                             :otel-bytes otel-bytes :tracing-bytes tracing-bytes
                             :error-detail-bytes err-bytes :diagnostic-capacity diag-cap)
                       :html-cap html-cap
                       :cms-cap cms-cap
                       :policy policy-plist))))))))))))

(effect-internal:defmacro! verified-budget (&rest plist-and-bridge-caps)
  "Compile-time budget verification macro (ZERO `cl:eval`).

Supports BOTH:
1. Concise declarative Mojo-style budgets:
   `(verified-budget :memory (effect:bytes 104 mb) :server-pct 80 :html-pct 20)`
   or subsystem blocks (`:server (...) :html (...) :sql (...) :identity (...) :cms (...)`)
   which automatically query Rust's exact demand calculators at macroexpansion time.
2. Low-level explicit byte budgets (`:process-bytes ... :event-ring-bytes ... :html-cap ...`).

In BOTH modes, any underbudgeted or invalid partition immediately fails compilation
with `mandrill-ffi:mandrill-budget-compile-error`."
  (unless (evenp (length plist-and-bridge-caps))
    (error 'mandrill-ffi:mandrill-budget-compile-error
           :diagnostic "verified-budget expects an even number of key/value arguments"))
  (if (%declarative-budget-p plist-and-bridge-caps)
      `',(%expand-declarative-budget plist-and-bridge-caps)
      (let ((budget-args nil)
            (html-cap nil)
            (cms-cap nil)
            (tracing-cap nil)
            (otel-cap nil)
            (sql-cap nil)
            (identity-cap nil)
            (web-cap nil)
            (asgi-cap nil)
            (policy nil))
        (loop for (k v) on plist-and-bridge-caps by #'cddr
              do (case k
                   (:html-cap     (setf html-cap (%eval-budget-expr v)))
                   (:cms-cap      (setf cms-cap (%eval-budget-expr v)))
                   (:tracing-cap  (setf tracing-cap (%eval-budget-expr v)))
                   (:otel-cap     (setf otel-cap (%eval-budget-expr v)))
                   (:sql-cap      (setf sql-cap (%eval-budget-expr v)))
                   (:identity-cap (setf identity-cap (%eval-budget-expr v)))
                   (:web-cap      (setf web-cap (%eval-budget-expr v)))
                   (:asgi-cap     (setf asgi-cap (%eval-budget-expr v)))
                   (:policy       (setf policy (%eval-budget-expr v)))
                   (otherwise
                    (let ((val (%eval-budget-expr v)))
                      (push val budget-args)
                      (push k budget-args)))))
        (let ((verified (verify-budget-plist budget-args
                                             :html-cap html-cap
                                             :cms-cap cms-cap
                                             :tracing-cap tracing-cap
                                             :otel-cap otel-cap
                                             :sql-cap sql-cap
                                             :identity-cap identity-cap
                                             :web-cap web-cap
                                             :asgi-cap asgi-cap
                                             :policy policy)))
          `',verified))))

;;; ---------------------------------------------------------------------------
;;; Lifted Coalton `effect:budget-cap` Macro (Zero `(lisp ...)` Leaks!)
;;; ---------------------------------------------------------------------------

(defun %resolve-budget-plist (target)
  "Resolve TARGET (a verified budget plist, MER app symbol, or MER app spec) to a budget plist."
  (cond
    ((and (consp target) (keywordp (car target)))
     target)
    (t
     (let* ((mer-pkg (find-package "MER"))
            (app-budget-sym (and mer-pkg (find-symbol "APP-BUDGET" mer-pkg))))
       (if (and app-budget-sym (fboundp app-budget-sym))
           (funcall (symbol-function app-budget-sym) target)
           (error "effect:budget-cap target ~S is not a verified budget plist and package MER is not loaded"
                  target))))))

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun %mer-registered-app-p (sym)
    (let* ((mer-pkg (find-package "MER"))
           (lookup-sym (and mer-pkg (find-symbol "LOOKUP-APP" mer-pkg))))
      (and lookup-sym (fboundp lookup-sym) (not (null (funcall (symbol-function lookup-sym) sym)))))))

(effect-internal:defmacro! effect:budget-cap (kind target &rest opts)
  "Derive a verified byte cap (`UFix`) from a verified budget plist (or Coalton `RawVal` binding)
   or a MER `def-app` symbol with ZERO `(lisp ...)` or `effect-budget:*` leaks:
     (eff:budget-cap :html verified-budget)
     (eff:budget-cap :json *cafe-app*)
     (eff:budget-cap :identity *cafe-app* :divisor 2)
     (eff:budget-cap :server verified-budget)
     (eff:budget-cap :web *editorial-cms-app*)
     (eff:budget-cap :per-slot verified-budget :event-ring-bytes)
     (eff:budget-cap :per-slot verified-budget :region :event-ring-bytes :divisor 4)"
  (let ((region-key nil)
        (divisor 1)
        (cap-fn nil))
    (cond
      ((eq kind :per-slot)
       (let ((rest opts))
         (when (and rest (keywordp (car rest)) (not (member (car rest) '(:region :divisor) :test #'eq)))
           (setf region-key (pop rest)))
         (unless (evenp (length rest))
           (error "effect:budget-cap :per-slot expects `[:region] <region-key> [:divisor n]`, got ~S" opts))
         (loop for (k v) on rest by #'cddr do
           (case k
             (:region  (setf region-key v))
             (:divisor (setf divisor v))
             (otherwise (error "effect:budget-cap :per-slot unknown option ~S" k))))
         (unless region-key
           (error "effect:budget-cap :per-slot requires an explicit region key (e.g. :event-ring-bytes)"))))
      (t
       (unless (evenp (length opts))
         (error "effect:budget-cap ~S expects keyword options `[:divisor n]`, got ~S" kind opts))
       (loop for (k v) on opts by #'cddr do
         (case k
           (:divisor (setf divisor v))
           (otherwise (error "effect:budget-cap ~S unknown option ~S (supported: :divisor)" kind k))))
       (setf cap-fn
             (case kind
               (:html     'effect-budget:budget-html-cap-bytes)
               (:json     'effect-budget:budget-json-cap-bytes)
               (:identity 'effect-budget:budget-identity-cap-bytes)
               (:server   'effect-budget:budget-server-cap-bytes)
               (:web      'effect-budget:budget-web-cap-bytes)
               (otherwise
                (error "effect:budget-cap unknown kind ~S (expected :html :json :identity :server :web :per-slot)"
                       kind))))))
    (flet ((emit-call (b-expr)
             (if (eq kind :per-slot)
                 `(effect-budget:budget-per-slot-bytes ,b-expr ,region-key :divisor ,divisor)
                 `(,cap-fn ,b-expr :divisor ,divisor))))
      (cond
        ((and (symbolp target) (%mer-registered-app-p target))
         `(coalton:lisp (coalton:-> coalton:UFix) ()
            ,(emit-call `(effect-budget::%resolve-budget-plist ',target))))
        ((and (symbolp target) (boundp target))
         `(coalton:lisp (coalton:-> coalton:UFix) ()
            ,(emit-call `(effect-budget::%resolve-budget-plist ,target))))
        ((symbolp target)
         `(coalton:lisp (coalton:-> coalton:UFix) (,target)
            ,(emit-call `(effect-budget::%resolve-budget-plist ,target))))
        (t
         `(coalton:let ((,g!budget ,target))
            (coalton:lisp (coalton:-> coalton:UFix) (,g!budget)
              ,(emit-call `(effect-budget::%resolve-budget-plist ,g!budget)))))))))
