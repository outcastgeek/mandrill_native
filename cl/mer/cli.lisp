;;;; cl/mer/cli.lisp
;;;;
;;;; Explicit CLI subcommands (`mer-cli:serve`, `migrate`, `migrate-down`,
;;;; `migrate-recover`, `seed`, `dispatch-cli`). `serve` NEVER runs implicit
;;;; migrations or admin seeding and enforces 0-leak `MandrillShutdownReport`.

(in-package #:mer-cli)

(defun skip-smoke-autorun-p ()
  "Non-NIL when `mer-cli:build-app-binary` (or env `MANDRILL_SKIP_SMOKE_AUTORUN`) suppresses
   load-time execution of `def-smoke-suite`."
  (not (null (or (member :mandrill-skip-smoke-autorun *features* :test #'eq)
                 (let ((v (sb-ext:posix-getenv "MANDRILL_SKIP_SMOKE_AUTORUN")))
                   (and v (plusp (length v))))))))

(defstruct (mer-cli-command (:constructor make-mer-cli-command (&key name options)))
  (name "" :type string)
  (options nil :type list))

(defun %budget-plist->config (budget-plist-or-cfg)
  (etypecase budget-plist-or-cfg
    (effect-internal:budget-config budget-plist-or-cfg)
    (list (apply #'effect-internal:make-budget-config budget-plist-or-cfg))))

(defun %assert-clean-shutdown! (rt context-label)
  (multiple-value-bind (st report)
      (effect-internal:runtime-destroy rt)
    (unless (and (= st effect-internal:+mandrill-status-ok+)
                 report
                 (zerop (effect-internal:shutdown-report-leaked-bytes report))
                 (zerop (effect-internal:shutdown-report-unsettled-handles report))
                 (= (effect-internal:shutdown-report-status report) effect-internal:+mandrill-status-ok+))
      (error "mer-cli ~A teardown audit failed (status=~D, leaked=~A, unsettled=~A)"
             context-label st
             (when report (effect-internal:shutdown-report-leaked-bytes report))
             (when report (effect-internal:shutdown-report-unsettled-handles report))))
    report))

(defun %resolve-migration-specs (migrations)
  (cond
    ((symbolp migrations)
     (or (effect-sql:lookup-migrations migrations)
         (error "mer-cli: unknown migration catalog ~S" migrations)))
    ((listp migrations)
     (mapcar #'effect-sql-internal:normalize-migration-entry migrations))
    (t
     (error "mer-cli: migrations must be a catalog symbol or list of migration entries, got ~S"
            migrations))))

(defun %with-cli-runtime-and-pool (budget-plist db-url max-connections enable-mvcc label fn)
  (unless (and (stringp db-url) (plusp (length db-url)))
    (error "mer-cli ~A: db-url must be a non-empty string" label))
  (unless (and (integerp max-connections) (>= max-connections 1))
    (error "mer-cli ~A: max-connections must be >= 1, got ~S" label max-connections))
  (multiple-value-bind (st rt)
      (effect-internal:runtime-create (%budget-plist->config budget-plist))
    (unless (and (= st effect-internal:+mandrill-status-ok+) rt)
      (error "mer-cli ~A: runtime-create failed (status=~D)" label st))
    (let ((pool-id nil))
      (unwind-protect
           (progn
             (multiple-value-bind (pst pid)
                 (effect-sql-internal:sql-pool-open rt db-url max-connections :enable-mvcc enable-mvcc)
               (unless (= pst effect-internal:+mandrill-status-ok+)
                 (error "mer-cli ~A: sql-pool-open failed (status=~D)" label pst))
               (setf pool-id pid))
             (funcall fn rt pool-id))
        (when pool-id (effect-sql-internal:sql-pool-close rt pool-id))
        (%assert-clean-shutdown! rt label)))))

(defun %derive-app-default-locale (spec explicit)
  (mer-internal:derive-app-default-locale spec explicit))

(defun %derive-app-max-connections (spec explicit supplied-p)
  (cond
    (supplied-p explicit)
    ((and spec (integerp (getf (mer-internal:mer-app-spec-db-config spec) :max-connections)))
     (getf (mer-internal:mer-app-spec-db-config spec) :max-connections))
    (t 4)))

(defun %parse-env-bool (val)
  (cond
    ((or (null val) (zerop (length val))) (values nil nil))
    ((member val '("1" "true" "yes" "on") :test #'string-equal) (values t t))
    ((member val '("0" "false" "no" "off") :test #'string-equal) (values nil t))
    (t (error "Invalid boolean value ~S (expected true/false/1/0)" val))))

(defun %make-live-db-config (spec pool)
  (let ((db-spec (mer-internal:mer-app-spec-db-config spec)))
    (when db-spec
      (mer-internal::%unwrap-coalton-result
       (coalton:call-coalton-function
        mer-db::%make-mer-db-config
        pool
        (mer-internal::%db-tx-keyword->coalton (getf db-spec :tx-mode (getf db-spec :tx :concurrent)))
        (getf db-spec :retry-max-attempts (getf db-spec :retries 3))
        (if (getf db-spec :read-only-safe-methods (getf db-spec :read-only-safe))
            (coalton:coalton coalton:True)
            (coalton:coalton coalton:False)))
       "mer-cli:serve: %make-mer-db-config"))))

(defun serve-app (app-or-name &key (bind-addr "127.0.0.1:8080") (budget-override nil)
                                   (db-url nil) (max-connections 4 max-connections-supplied)
                                   (enable-mvcc t)
                               (identity-signing-key nil)
                               (cookie-secure nil cookie-secure-supplied)
                               (locale-default nil)
                               (log-filter nil log-filter-supplied)
                               (trace-event-ring nil trace-event-ring-supplied)
                               (console-logs nil console-logs-supplied)
                               (log-format nil log-format-supplied)
                               (otel-exporter nil otel-exporter-supplied)
                               (otlp-endpoint nil otlp-endpoint-supplied)
                               (otel-service-name nil otel-service-name-supplied)
                               (otel-log-routing nil otel-log-routing-supplied)
                               (otel-shutdown-budget-ms nil otel-shutdown-budget-ms-supplied)
                               (context nil context-supplied) (context-fn nil)
                               (workers 2) (batch-size 16) (poll-timeout-ms 25)
                               (reopen-runtime nil) (on-ready nil)
                               (request-handler nil) (shutdown-after-ready nil))
  "Start the live MER HTTP/1.1 + Streaming + SSE + WebSocket server for APP-OR-NAME,
   delegating the unified `EventRing` + `FiberScheduler` transport directly to
   `effect-ring:serve` with optional Turso MVCC `SqlPool` + `identity_rs` + OTel/Tracing
   initialization and deterministic 0-leak teardown (never runs implicit migrations or seeds)."
  (let* ((spec (if (mer-internal:mer-app-spec-p app-or-name) app-or-name (mer:lookup-app app-or-name)))
         (budget (or budget-override (and spec (mer-internal:mer-app-spec-budget-plist spec)))))
    (unless spec   (error "mer-cli:serve: unknown MER app ~S" app-or-name))
    (unless budget (error "mer-cli:serve: app ~S has no verified budget plist" (mer-internal:mer-app-spec-name spec)))
    (let* ((eff-locale    (%derive-app-default-locale spec locale-default))
           (eff-max-conns (%derive-app-max-connections spec max-connections max-connections-supplied))
           (sql-enabled-p (and (listp budget) (plusp (or (getf budget :sql-bytes) 0))))
           (id-enabled-p  (and (listp budget) (plusp (or (getf budget :identity-bytes) 0))))
           (telemetry-enabled-p (and (listp budget)
                                     (or (plusp (or (getf budget :otel-bytes) 0))
                                         (plusp (or (getf budget :tracing-bytes) 0)))))
           (telemetry-args
             (append
              (when log-filter-supplied             (list :log-filter log-filter))
              (when trace-event-ring-supplied       (list :trace-event-ring trace-event-ring))
              (when console-logs-supplied           (list :console-logs console-logs))
              (when log-format-supplied             (list :log-format log-format))
              (when otel-exporter-supplied          (list :exporter otel-exporter))
              (when otlp-endpoint-supplied          (list :otlp-endpoint otlp-endpoint))
              (when otel-service-name-supplied      (list :service-name otel-service-name))
              (when otel-log-routing-supplied       (list :log-routing otel-log-routing))
              (when otel-shutdown-budget-ms-supplied (list :shutdown-budget-ms otel-shutdown-budget-ms))))
           (banner-name   (string-downcase (string-trim '(#\*) (symbol-name (mer-internal:mer-app-spec-name spec)))))
           (ctx-fn        (cond
                            (context-fn context-fn)
                            (context-supplied (lambda () context))
                            (t (lambda () (mer-internal:%resolve-app-default-context spec)))))
           (rt-raw-ref    nil)
           (pool          nil)
           (pool-id       nil)
           (live-router   nil)
           (bootstrap-fn
             (lambda (rt-handle rt-raw cancel-tok route-id->name)
               (setf rt-raw-ref rt-raw)
               (apply #'mer-internal:bootstrap-app-telemetry-runtime! rt-raw spec telemetry-args)
               (mer-internal:bootstrap-app-server-runtime! rt-raw spec)
               (mer-internal:bootstrap-app-html-runtime! rt-raw spec)
               (mer-internal:%register-app-routes-and-pipeline! rt-raw spec route-id->name)
               (mer-internal:bootstrap-app-web-runtime! rt-raw spec)
               (mer-internal:bootstrap-app-cms-runtime! rt-handle cancel-tok spec)))
           (env-fn
             (lambda (rt-handle rt-raw sched cancel-tok)
               (let* ((tcfg (mer-internal:mer-app-spec-telemetry-config spec))
                      (eff-trace (if trace-event-ring-supplied
                                     (not (null trace-event-ring))
                                     (not (null (and tcfg (getf tcfg :trace-event-ring)))))))
                 (when eff-trace
                   (effect-internal:scheduler-set-trace-fibers sched t)))
               (when (and sql-enabled-p (stringp db-url) (plusp (length db-url)))
                 (if (mer-internal::%db-config-extended-p (mer-internal:mer-app-spec-db-config spec))
                     (let ((opened (mer-internal:open-app-sql-pool!
                                    rt-handle rt-raw spec db-url eff-max-conns :enable-mvcc enable-mvcc)))
                       (setf pool opened
                             pool-id (coalton:call-coalton-function effect-sql:sql-pool-id opened)))
                     (let* ((boot-env (coalton:call-coalton-function
                                       mer::%make-mer-env rt-handle (coalton:coalton coalton-prelude:None) cancel-tok eff-locale))
                            (ct-mvcc (if enable-mvcc (coalton:coalton coalton:True) (coalton:coalton coalton:False)))
                            (open-eff (coalton:call-coalton-function mer-db::%cli-pool-open db-url eff-max-conns ct-mvcc))
                            (open-exit (effect-internal:scheduler-run-effect sched open-eff boot-env)))
                       (multiple-value-bind (otag opened) (effect-internal:inspect-exit open-exit)
                         (unless (eq otag :succeeded)
                           (error "mer-cli:serve: sql-pool-open ~S failed (~A): ~S" db-url otag opened))
                         (setf pool opened
                               pool-id (coalton:call-coalton-function effect-sql:sql-pool-id opened)))))
                 (when id-enabled-p
                   (unless (and (stringp identity-signing-key) (plusp (length identity-signing-key)))
                     (unless shutdown-after-ready
                       (error "mer-cli:serve requires --identity-signing-key <key> (or MER_IDENTITY_SIGNING_KEY) when :identity budget is enabled")))
                   (when (and (stringp identity-signing-key) (plusp (length identity-signing-key)))
                     (let ((ist (if cookie-secure-supplied
                                    (mer-internal:init-app-identity-runtime!
                                     rt-raw pool-id (effect-internal:string->octets identity-signing-key) spec
                                     :cookie-secure-override cookie-secure)
                                    (mer-internal:init-app-identity-runtime!
                                     rt-raw pool-id (effect-internal:string->octets identity-signing-key) spec))))
                       (unless (= ist effect-internal:+mandrill-status-ok+)
                         (error "mer-cli:serve: identity-init failed (status=~D)" ist))))))
               (let* ((pool-opt (if pool
                                    (coalton:call-coalton-function coalton-prelude:Some pool)
                                    (coalton:coalton coalton-prelude:None)))
                      (db-cfg (when pool (%make-live-db-config spec pool))))
                 (setf live-router (mer:compile-app-router spec :db-config db-cfg))
                 (coalton:call-coalton-function
                  mer::%make-mer-env rt-handle pool-opt cancel-tok eff-locale))))
           (req-transform-fn
             (lambda (ring-req)
               (coalton:call-coalton-function mer:request-from-ring ring-req (funcall ctx-fn))))
           (dispatch-commit-fn
             (lambda (req-id mer-req)
               (coalton:call-coalton-function
                mer::%dispatch-and-commit-live-request live-router req-id mer-req)))
           (on-stop-fn
             (lambda ()
               (when (and rt-raw-ref pool-id)
                 (ignore-errors (effect-sql-internal:sql-pool-close rt-raw-ref pool-id)))
               (when (and rt-raw-ref telemetry-enabled-p)
                 (ignore-errors (effect-otel-internal:otel-shutdown-providers rt-raw-ref))))))
      (if shutdown-after-ready
          (effect-ring:with-server (srv nil
                                        :budget               budget
                                        :bind-addr            bind-addr
                                        :locale-default       eff-locale
                                        :workers              workers
                                        :batch-size           batch-size
                                        :poll-timeout-ms      poll-timeout-ms
                                        :reopen-runtime       reopen-runtime
                                        :bootstrap-fn         bootstrap-fn
                                        :env-fn               env-fn
                                        :request-transform-fn req-transform-fn
                                        :dispatch-commit-fn   dispatch-commit-fn
                                        :unsolicited-handler  request-handler
                                        :on-ready             on-ready
                                        :on-stop              on-stop-fn
                                        :banner-name          banner-name)
            (effect-ring:server-port srv))
          (effect-ring:serve nil
                             :budget               budget
                             :bind-addr            bind-addr
                             :locale-default       eff-locale
                             :workers              workers
                             :batch-size           batch-size
                             :poll-timeout-ms      poll-timeout-ms
                             :block                t
                             :reopen-runtime       reopen-runtime
                             :bootstrap-fn         bootstrap-fn
                             :env-fn               env-fn
                             :request-transform-fn req-transform-fn
                             :dispatch-commit-fn   dispatch-commit-fn
                             :unsolicited-handler  request-handler
                             :on-ready             on-ready
                             :on-stop              on-stop-fn
                             :banner-name          banner-name)))))

(defun migrate (budget-plist db-url migrations &key (max-connections 4) (enable-mvcc t))
  "Explicit CLI-only forward Turso migration runner (`sql-migrate-up`)."
  (let ((specs (%resolve-migration-specs migrations)))
    (%with-cli-runtime-and-pool
     budget-plist db-url max-connections enable-mvcc "migrate"
     (lambda (rt pool-id)
       (let ((st (effect-sql-internal:sql-migrate-up rt pool-id specs)))
         (unless (= st effect-internal:+mandrill-status-ok+)
           (error "mer-cli:migrate failed (status=~D)" st))
         t)))))

(defun cli-migrate-down (budget-plist db-url migrations target-version
                         &key (max-connections 4) (enable-mvcc t))
  "Explicit CLI-only reversible Turso down-migration runner (`sql-migrate-down`)."
  (unless (and (integerp target-version) (>= target-version 0))
    (error "mer-cli:cli-migrate-down: target-version must be a non-negative integer, got ~S" target-version))
  (let ((specs (%resolve-migration-specs migrations)))
    (%with-cli-runtime-and-pool
     budget-plist db-url max-connections enable-mvcc "migrate-down"
     (lambda (rt pool-id)
       (let ((st (effect-sql-internal:sql-migrate-down rt pool-id specs target-version)))
         (unless (= st effect-internal:+mandrill-status-ok+)
           (error "mer-cli:cli-migrate-down failed (status=~D)" st))
         t)))))

(defun %resolve-migration-catalog (migrations)
  "Resolve MIGRATIONS (a Coalton `MigrationCatalog`, `def-migrations` symbol, or entry list)
   to a typed Coalton `effect-sql:MigrationCatalog`."
  (cond
    ((typep migrations 'effect-sql:MigrationCatalog) migrations)
    ((and (symbolp migrations) (boundp migrations)
          (typep (symbol-value migrations) 'effect-sql:MigrationCatalog))
     (symbol-value migrations))
    (t
     (let* ((specs (%resolve-migration-specs migrations))
            (entries
              (mapcar (lambda (s)
                        (coalton:call-coalton-function
                         effect-sql:make-sql-migration-entry
                         (effect-sql-internal:sql-migration-spec-version s)
                         (effect-sql-internal:sql-migration-spec-description s)
                         (effect-sql-internal:sql-migration-spec-up-sql s)
                         (effect-sql-internal:sql-migration-spec-down-sql s)
                         (if (effect-sql-internal:sql-migration-spec-reversible s)
                             (coalton:coalton coalton:True)
                             (coalton:coalton coalton:False))
                         (if (effect-sql-internal:sql-migration-spec-no-tx s)
                             (coalton:coalton coalton:True)
                             (coalton:coalton coalton:False))))
                      specs)))
       (coalton:call-coalton-function
        effect-sql:make-migration-catalog
        (mer-internal::%cl-list->coalton-list entries))))))

(defun %with-cli-effect-pool (budget-plist db-url label fn
                              &key (max-connections 4) (enable-mvcc t)
                                   (workers 2) (batch-size 16) (poll-timeout-ms 25)
                                   (locale-default "en-US")
                                   (identity-signing-key nil)
                                   (app-spec nil)
                                   (init-identity nil))
  "Open a cooperative `FiberScheduler` + Turso MVCC `SqlPool`, run `(fn sched env pool)`,
   close the pool cooperatively, and enforce a 0-leak `MandrillShutdownReport`."
  (unless (and (stringp db-url) (plusp (length db-url)))
    (error "mer-cli:~A: db-url must be a non-empty string" label))
  (let* ((rt-res (coalton:call-coalton-function effect:runtime-create budget-plist))
         (rt-handle
           (multiple-value-bind (tag payload)
               (effect-internal:inspect-exit
                (coalton:call-coalton-function
                 effect:run-effect-sync
                 (coalton:call-coalton-function effect:eff-from-result rt-res)
                 effect-internal:*coalton-unit*))
             (if (eq tag :succeeded)
                 payload
                 (error "mer-cli:~A: runtime-create failed: ~S" label payload))))
         (rt-raw (coalton:call-coalton-function effect:runtime-handle-raw rt-handle))
         (cancel-tok
           (multiple-value-bind (tag tok)
               (effect-internal:inspect-exit
                (coalton:call-coalton-function
                 effect:run-effect-sync
                 (coalton:call-coalton-function effect:cancellation-new)
                 effect-internal:*coalton-unit*))
             (if (eq tag :succeeded) tok (error "mer-cli:~A: failed to allocate cancellation token" label))))
         (env (coalton:call-coalton-function
               mer::%make-mer-env rt-handle (coalton:coalton coalton-prelude:None) cancel-tok locale-default))
         (sched (effect-internal:make-scheduler rt-raw workers batch-size poll-timeout-ms))
         (started nil))
    (unwind-protect
         (progn
           (effect-internal:scheduler-start sched)
           (setf started t)
           (let* ((ct-mvcc (if enable-mvcc (coalton:coalton coalton:True) (coalton:coalton coalton:False)))
                  (open-eff (coalton:call-coalton-function mer-db::%cli-pool-open db-url max-connections ct-mvcc))
                  (open-exit (effect-internal:scheduler-run-effect sched open-eff env)))
             (multiple-value-bind (otag pool) (effect-internal:inspect-exit open-exit)
               (unless (eq otag :succeeded)
                 (error "mer-cli:~A: pool-open failed (~A): ~S" label otag pool))
               (unwind-protect
                    (progn
                      (when (and init-identity (listp budget-plist)
                                 (plusp (or (getf budget-plist :identity-bytes) 0)))
                        (unless (and (stringp identity-signing-key) (plusp (length identity-signing-key)))
                          (error "mer-cli:~A requires --identity-signing-key <key> (or MER_IDENTITY_SIGNING_KEY) when :identity budget is enabled" label))
                        (let* ((pid (coalton:call-coalton-function effect-sql:sql-pool-id pool))
                               (ist (mer-internal:init-app-identity-runtime!
                                     rt-raw pid (effect-internal:string->octets identity-signing-key) app-spec)))
                          (unless (= ist effect-internal:+mandrill-status-ok+)
                            (error "mer-cli:~A: identity-init failed (status=~D)" label ist))))
                      (funcall fn sched env pool))
                 (effect-internal:scheduler-run-effect
                  sched (coalton:call-coalton-function effect-sql:pool-close pool) env)))))
      (when started (effect-internal:scheduler-stop sched nil))
      (let ((destroy-res (coalton:call-coalton-function effect:runtime-destroy rt-handle)))
        (multiple-value-bind (dtag report)
            (effect-internal:inspect-exit
             (coalton:call-coalton-function
              effect:run-effect-sync
              (coalton:call-coalton-function effect:eff-from-result destroy-res)
              effect-internal:*coalton-unit*))
          (unless (and (eq dtag :succeeded)
                       (coalton:call-coalton-function effect:shutdown-report-clean? report))
            (error "mer-cli:~A: teardown leak detected (~A): ~S" label dtag report)))))))

(defun cli-migrate-recover (budget-plist db-url migrations step-applied-p
                            &key (max-connections 4) (enable-mvcc t)
                                 (workers 2) (batch-size 16) (poll-timeout-ms 25))
  "Explicit CLI-only dirty-migration recovery runner via cooperative `FiberScheduler` + `sql:migrate-recover`."
  (let ((catalog (%resolve-migration-catalog migrations))
        (ct-applied (if (effect-internal:opt-true-p step-applied-p)
                        (coalton:coalton coalton:True)
                        (coalton:coalton coalton:False))))
    (%with-cli-effect-pool
     budget-plist db-url "migrate-recover"
     (lambda (sched env pool)
       (let* ((eff (coalton:call-coalton-function mer-db::%cli-migrate-recover pool catalog ct-applied))
              (ex  (effect-internal:scheduler-run-effect sched eff env)))
         (multiple-value-bind (tag payload) (effect-internal:inspect-exit ex)
           (unless (eq tag :succeeded)
             (error "mer-cli:cli-migrate-recover failed (~A): ~S" tag payload))
           t)))
     :max-connections max-connections :enable-mvcc enable-mvcc
     :workers workers :batch-size batch-size :poll-timeout-ms poll-timeout-ms)))

(defun seed (budget-plist db-url seed-fn &key (max-connections 4) (enable-mvcc t))
  "Explicit CLI-only database/admin seed runner (never invoked by `serve`)."
  (unless (functionp seed-fn)
    (error "mer-cli:seed requires a function (lambda (rt pool-id) ...), got ~S" seed-fn))
  (%with-cli-runtime-and-pool budget-plist db-url max-connections enable-mvcc "seed" seed-fn))

(defun seed-effect (budget-plist db-url seed-effect-fn
                    &key (max-connections 4) (enable-mvcc t)
                         (workers 2) (batch-size 16) (poll-timeout-ms 25)
                         (locale-default nil)
                         (app-spec nil)
                         (identity-signing-key nil))
  "Explicit CLI-only typed Coalton seed runner: opens a Turso MVCC `SqlPool`, initializes
   `identity_rs` when `:identity` is budgeted, executes `(seed-effect-fn pool)` on the
   cooperative `FiberScheduler`, closes the pool, and enforces a 0-leak `MandrillShutdownReport`."
  (%with-cli-effect-pool
   budget-plist db-url "seed-effect"
   (lambda (sched env pool)
     (let* ((fn-val (if (symbolp seed-effect-fn)
                        (if (boundp seed-effect-fn)
                            (symbol-value seed-effect-fn)
                            (symbol-function seed-effect-fn))
                        seed-effect-fn))
            (eff (coalton:call-coalton-function fn-val pool))
            (ex (effect-internal:scheduler-run-effect sched eff env)))
       (multiple-value-bind (stag sval) (effect-internal:inspect-exit ex)
         (unless (eq stag :succeeded)
           (error "mer-cli:seed-effect: seed effect failed (~A): ~S" stag sval))
         sval)))
   :max-connections max-connections :enable-mvcc enable-mvcc
   :workers workers :batch-size batch-size :poll-timeout-ms poll-timeout-ms
   :locale-default (%derive-app-default-locale app-spec locale-default)
   :identity-signing-key identity-signing-key
   :app-spec app-spec
   :init-identity t))

(defun %find-flag-value (args flag)
  (loop for tail on args when (string= (first tail) flag) return (second tail)))

(defun dispatch-cli (argv &key app budget db-url migrations seed-fn seed-effect (shutdown-after-ready nil))
  "Parse CLI ARGV (`serve` | `migrate` | `migrate-down` | `migrate-recover` | `seed`) and dispatch."
  (when (null argv)
    (error "mer-cli:dispatch-cli requires a subcommand (serve | migrate | migrate-down | migrate-recover | seed)"))
  (let* ((cmd (string-downcase (first argv)))
         (rest-args (rest argv))
         (effective-db (or (%find-flag-value rest-args "--db-url") db-url)))
    (cond
      ((string= cmd "serve")
       (let* ((explicit-db (%find-flag-value rest-args "--db-url"))
              (serve-db (or explicit-db
                            (when (not shutdown-after-ready) db-url)))
              (id-key (or (%find-flag-value rest-args "--identity-signing-key")
                          (sb-ext:posix-getenv "MER_IDENTITY_SIGNING_KEY")))
              (max-conns-raw (%find-flag-value rest-args "--max-connections"))
              (has-sec-flag (not (null (member "--cookie-secure" rest-args :test #'string=))))
              (has-nosec-flag (not (null (member "--no-cookie-secure" rest-args :test #'string=))))
              (resolved-spec (cond
                               ((mer-internal:mer-app-spec-p app) app)
                               ((symbolp app) (mer:lookup-app app))
                               (t nil)))
              (eff-budget (or budget (and resolved-spec (mer-internal:mer-app-spec-budget-plist resolved-spec))))
              (telemetry-budgeted-p (and (listp eff-budget)
                                         (or (plusp (or (getf eff-budget :otel-bytes) 0))
                                             (plusp (or (getf eff-budget :tracing-bytes) 0)))))
              (flag-log-filter (%find-flag-value rest-args "--log-filter"))
              (env-mer-filter (sb-ext:posix-getenv "MER_LOG_FILTER"))
              (env-rust-log (sb-ext:posix-getenv "RUST_LOG"))
              (eff-log-filter (cond
                                (flag-log-filter flag-log-filter)
                                ((and env-mer-filter (plusp (length env-mer-filter))) env-mer-filter)
                                ((and telemetry-budgeted-p env-rust-log (plusp (length env-rust-log))) env-rust-log)
                                (t nil)))
              (has-trace-ring (not (null (member "--trace-event-ring" rest-args :test #'string=))))
              (has-no-trace-ring (not (null (member "--no-trace-event-ring" rest-args :test #'string=))))
              (has-console-logs (not (null (member "--console-logs" rest-args :test #'string=))))
              (has-no-console-logs (not (null (member "--no-console-logs" rest-args :test #'string=))))
              (log-format-raw (%find-flag-value rest-args "--log-format"))
              (exporter-raw (%find-flag-value rest-args "--otel-exporter"))
              (flag-endpoint (%find-flag-value rest-args "--otel-endpoint"))
              (env-endpoint (sb-ext:posix-getenv "OTEL_EXPORTER_OTLP_ENDPOINT"))
              (eff-endpoint (cond
                              (flag-endpoint flag-endpoint)
                              ((and telemetry-budgeted-p env-endpoint (plusp (length env-endpoint))) env-endpoint)
                              (t nil)))
              (flag-svc (%find-flag-value rest-args "--otel-service-name"))
              (env-svc (sb-ext:posix-getenv "OTEL_SERVICE_NAME"))
              (eff-svc (cond
                         (flag-svc flag-svc)
                         ((and telemetry-budgeted-p env-svc (plusp (length env-svc))) env-svc)
                         (t nil)))
              (log-routing-raw (%find-flag-value rest-args "--otel-log-routing"))
              (shutdown-budget-raw (%find-flag-value rest-args "--otel-shutdown-budget-ms")))
         (multiple-value-bind (env-csec env-csec-set)
             (%parse-env-bool (sb-ext:posix-getenv "MER_COOKIE_SECURE"))
           (multiple-value-bind (env-clogs env-clogs-set)
               (%parse-env-bool (sb-ext:posix-getenv "MER_CONSOLE_LOGS"))
             (apply #'serve-app app
                    :bind-addr (or (%find-flag-value rest-args "--bind") "127.0.0.1:8080")
                    :budget-override budget
                    :db-url serve-db
                    :identity-signing-key id-key
                    :reopen-runtime (not (null (member "--reopen-runtime" rest-args :test #'string=)))
                    :shutdown-after-ready shutdown-after-ready
                    (append
                     (when max-conns-raw (list :max-connections (parse-integer max-conns-raw)))
                     (when eff-log-filter (list :log-filter eff-log-filter))
                     (cond
                       (has-trace-ring    (list :trace-event-ring t))
                       (has-no-trace-ring (list :trace-event-ring nil)))
                     (cond
                       (has-console-logs    (list :console-logs t))
                       (has-no-console-logs (list :console-logs nil))
                       (env-clogs-set       (list :console-logs env-clogs)))
                     (when log-format-raw (list :log-format log-format-raw))
                     (when exporter-raw (list :otel-exporter exporter-raw))
                     (when eff-endpoint (list :otlp-endpoint eff-endpoint))
                     (when eff-svc (list :otel-service-name eff-svc))
                     (when log-routing-raw (list :otel-log-routing log-routing-raw))
                     (when shutdown-budget-raw (list :otel-shutdown-budget-ms (parse-integer shutdown-budget-raw)))
                     (cond
                       (has-sec-flag   (list :cookie-secure t))
                       (has-nosec-flag (list :cookie-secure nil))
                       (env-csec-set   (list :cookie-secure env-csec)))))))))
      ((string= cmd "migrate")
       (migrate budget effective-db migrations))
      ((string= cmd "migrate-down")
       (let ((target-raw (%find-flag-value rest-args "--target")))
         (unless target-raw (error "mer-cli:dispatch-cli migrate-down requires --target <version>"))
         (cli-migrate-down budget effective-db migrations (parse-integer target-raw))))
      ((string= cmd "migrate-recover")
       (let ((applied-raw (%find-flag-value rest-args "--step-applied")))
         (unless applied-raw (error "mer-cli:dispatch-cli migrate-recover requires --step-applied <true|false>"))
         (cli-migrate-recover budget effective-db migrations (string-equal applied-raw "true"))))
      ((string= cmd "seed")
       (let* ((id-key (or (%find-flag-value rest-args "--identity-signing-key")
                          (sb-ext:posix-getenv "MER_IDENTITY_SIGNING_KEY")))
              (resolved-spec (cond
                               ((mer-internal:mer-app-spec-p app) app)
                               ((symbolp app) (mer:lookup-app app))
                               (t nil))))
         (cond
           (seed-effect (seed-effect budget effective-db seed-effect
                                     :app-spec resolved-spec
                                     :identity-signing-key id-key))
           (seed-fn     (seed budget effective-db seed-fn))
           (t (error "mer-cli:dispatch-cli seed requires :seed-effect or :seed-fn")))))
      (t (error "mer-cli:dispatch-cli: unknown subcommand ~S" cmd)))))

(defmacro def-cli (prefix &key app budget migrations seed
                               (default-db-url "app.db")
                               (default-bind "127.0.0.1:8080")
                               (default-max-connections 4)
                               (export :auto))
  "Declaratively generate explicit `mer-cli` entrypoints (`<prefix>-migrate`, `<prefix>-migrate-down`,
   `<prefix>-migrate-recover`, `<prefix>-seed`, `<prefix>-serve`, `<prefix>-main`) for APP.
   `serve` NEVER runs implicit migrations or seeds."
  (unless (symbolp prefix)
    (error "mer-cli:def-cli expects a symbol prefix, got ~S" prefix))
  (unless app
    (error "mer-cli:def-cli ~S requires :app" prefix))
  (let* ((pkg         (or (symbol-package prefix) *package*))
         (migrate-fn  (effect-internal:symb-in pkg prefix "-MIGRATE"))
         (down-fn     (effect-internal:symb-in pkg prefix "-MIGRATE-DOWN"))
         (recover-fn  (effect-internal:symb-in pkg prefix "-MIGRATE-RECOVER"))
         (seed-fn     (effect-internal:symb-in pkg prefix "-SEED"))
         (serve-fn    (effect-internal:symb-in pkg prefix "-SERVE"))
         (main-fn     (effect-internal:symb-in pkg prefix "-MAIN"))
         (budget-expr (or budget `(mer:app-budget ',app)))
         (mig-sym     (if (and (consp migrations) (eq (first migrations) 'quote))
                          (second migrations)
                          migrations))
         (seed-sym    (if (and (consp seed) (eq (first seed) 'quote))
                          (second seed)
                          seed))
         (seed-arg    (if (and seed-sym (symbolp seed-sym)) `',seed-sym seed))
         (exported    (append (when mig-sym (list migrate-fn down-fn recover-fn))
                              (when seed (list seed-fn))
                              (list serve-fn main-fn))))
    (effect-internal:maybe-wrap-export
     export exported
     `(progn
        ,@(when mig-sym
            `((defun ,migrate-fn (db-url &key (max-connections ,default-max-connections))
                (mer-cli:migrate ,budget-expr db-url ',mig-sym
                                 :max-connections max-connections :enable-mvcc t))
              (defun ,down-fn (db-url target-version &key (max-connections ,default-max-connections))
                (mer-cli:cli-migrate-down ,budget-expr db-url ',mig-sym target-version
                                          :max-connections max-connections :enable-mvcc t))
              (defun ,recover-fn (db-url step-applied-p &key (max-connections ,default-max-connections))
                (mer-cli:cli-migrate-recover ,budget-expr db-url ',mig-sym step-applied-p
                                             :max-connections max-connections :enable-mvcc t))))
        ,@(when seed
            `((defun ,seed-fn (db-url &key (max-connections ,default-max-connections) (identity-signing-key nil))
                (mer-cli:seed-effect ,budget-expr db-url ,seed-arg
                                     :max-connections max-connections :enable-mvcc t
                                     :identity-signing-key identity-signing-key))))
        (defun ,serve-fn (&key (bind-addr ,default-bind) (db-url nil)
                               (identity-signing-key nil) (reopen-runtime nil)
                               (on-ready nil) (shutdown-after-ready nil))
          (mer-cli:serve-app ',app :bind-addr bind-addr :budget-override ,budget-expr
                         :db-url db-url :identity-signing-key identity-signing-key
                         :reopen-runtime reopen-runtime :on-ready on-ready
                         :shutdown-after-ready shutdown-after-ready))
        (defun ,main-fn (argv &key (default-db-url ,default-db-url) (shutdown-after-ready nil))
          (mer-cli:dispatch-cli argv :app ',app :budget ,budget-expr :db-url default-db-url
                                ,@(when mig-sym `(:migrations ',mig-sym))
                                ,@(when seed `(:seed-effect ,seed-arg))
                                :shutdown-after-ready shutdown-after-ready))))))

(defun build-executable (&key output name app migrations cli-main smoke-fn
                              (default-smoke nil) (usage nil)
                              (db-env nil) (default-db "app.db")
                              (compress nil))
  "Dump a standalone SBCL `save-lisp-and-die` binary at OUTPUT with clean CFFI library
   close/reopen, `--smoke`, optional `--help` usage, and explicit `mer-cli` dispatch."
  (unless output (error "mer-cli:build-executable requires :output pathname"))
  (let ((label (or name (pathname-name (pathname output)) "mer-app"))
        (out-path (pathname output)))
    (flet ((binary-toplevel ()
             (handler-case
                 (let* ((args (cdr sb-ext:*posix-argv*))
                        (shutdown-after-ready (not (null (member "--shutdown-after-ready" args :test #'string=))))
                        (clean-args (remove "--shutdown-after-ready" args :test #'string=)))
                   (when (and usage
                              (or (and (null args) (not default-smoke))
                                  (member (first args) '("-h" "--help" "help") :test #'string=)))
                     (write-string usage)
                     (finish-output)
                     (sb-ext:exit :code 0))
                   (effect-internal:reopen-runtime-library)
                   (cond
                     ((and smoke-fn
                           (or (member "--smoke" args :test #'string=)
                               (and default-smoke (null args))))
                      (funcall smoke-fn))
                     (cli-main
                      (funcall cli-main
                               clean-args
                               :default-db-url (or (and db-env (sb-ext:posix-getenv db-env)) default-db)
                               :shutdown-after-ready shutdown-after-ready))
                     (app
                      (dispatch-cli
                       clean-args
                       :app app
                       :budget (mer-internal:mer-app-spec-budget-plist app)
                       :migrations migrations
                       :db-url (or (and db-env (sb-ext:posix-getenv db-env)) default-db)
                       :shutdown-after-ready shutdown-after-ready))
                     (t
                      (error "~A: no :cli-main, :app, or :smoke-fn configured" label)))
                   (finish-output)
                   (sb-ext:exit :code 0))
               (error (c)
                 (format *error-output* "~&[~A] ERROR: ~A~%" label c)
                 (finish-output *error-output*)
                 (sb-ext:exit :code 1)))))
      (ensure-directories-exist out-path)
      (effect-internal:close-for-image-dump)
      (apply #'sb-ext:save-lisp-and-die
             out-path
             :toplevel #'binary-toplevel
             :executable t
             :save-runtime-options t
             (when compress
               #+sb-core-compression '(:compression t)
               #-sb-core-compression nil)))))

(defun %default-cli-usage (label has-smoke has-migrations has-seed)
  (with-output-to-string (out)
    (format out "Usage: ~A <subcommand> [options]~%" label)
    (when has-smoke
      (format out "  --smoke                                              Run standalone smoke verification~%"))
    (when has-migrations
      (format out "  migrate         --db-url <path>                      Apply pending Turso MVCC migrations~%")
      (format out "  migrate-down    --db-url <path> --target <ver>       Roll back migrations cleanly~%")
      (format out "  migrate-recover --db-url <path> --step-applied <t|f> Recover dirty migration~%"))
    (when has-seed
      (format out "  seed            --db-url <path> [--identity-signing-key <key>] Idempotently seed application data~%"))
    (format out "  serve           --bind <host:port> [--db-url <path>] [--max-connections <n>] [--identity-signing-key <key>] [--cookie-secure|--no-cookie-secure] [--log-filter <expr>] [--trace-event-ring] [--console-logs|--no-console-logs] [--log-format <text|json>] [--otel-exporter <ring-only|console|json|otlp>] [--otel-service-name <name>] [--otel-log-routing <native-events-as-logs|effect-logs-only>] [--otel-shutdown-budget-ms <ms>] [--shutdown-after-ready]~%")))

(defun build-app-binary (&key output name system app migrations cli-main
                              smoke-file smoke-fn (default-smoke nil)
                              (usage :auto) (db-env nil) (default-db "app.db")
                              (compress nil) (coalton-release nil)
                              (pass-message t))
  "High-level standalone SBCL executable builder handling optional `:coalton-release`,
   ASDF `:system` loading, `:smoke-file` loading without autorun (`*skip-smoke-autorun*`),
   standard `--help` usage generation, `[PASS]` reporting, and `build-executable`."
  (when coalton-release
    (pushnew :coalton-release *features*)
    (asdf:initialize-output-translations
     '(:output-translations
       (t ("/tmp/mandrill-coalton-release-fasls" :implementation))
       :ignore-inherited-configuration)))
  (when system
    (asdf:load-system system :verbose nil))
  (when smoke-file
    (let ((*features* (adjoin :mandrill-skip-smoke-autorun *features* :test #'eq)))
      (load smoke-file)))
  (let* ((label (or name (and output (pathname-name (pathname output)))
                    (and system (string-downcase (princ-to-string system)))
                    "mer-app"))
         (out-path (or output
                       (let* ((boot-pkg (find-package :mer-bootstrap))
                              (root-sym (and boot-pkg (find-symbol "*WORKSPACE-ROOT*" boot-pkg)))
                              (root (and root-sym (boundp root-sym) (symbol-value root-sym))))
                         (if root
                             (merge-pathnames (format nil "dist/bin/~A" label) root)
                             (pathname (format nil "dist/bin/~A" label))))))
         (resolved-app (cond
                         ((null app) nil)
                         ((mer-internal:mer-app-spec-p app) app)
                         ((symbolp app) (or (mer:lookup-app app) (and (boundp app) (symbol-value app))))
                         (t app)))
         (resolved-cli-main (cond
                              ((null cli-main) nil)
                              ((functionp cli-main) cli-main)
                              ((symbolp cli-main) (symbol-function cli-main))
                              ((and (consp cli-main) (= (length cli-main) 2))
                               (let ((pkg (first cli-main)) (sym (second cli-main)))
                                 (lambda (&rest args) (apply #'uiop:symbol-call pkg sym args))))
                              (t (error "mer-cli:build-app-binary: invalid :cli-main ~S" cli-main))))
         (resolved-smoke (when smoke-fn
                           (lambda ()
                             (cond
                               ((functionp smoke-fn) (funcall smoke-fn))
                               ((symbolp smoke-fn)   (funcall (symbol-function smoke-fn)))
                               ((and (consp smoke-fn) (= (length smoke-fn) 2))
                                (uiop:symbol-call (first smoke-fn) (second smoke-fn)))
                               (t (error "mer-cli:build-app-binary: invalid :smoke-fn ~S" smoke-fn)))
                             (when pass-message
                               (format t "[PASS] ~A standalone smoke check succeeded~%" label)
                               (finish-output)))))
         (resolved-usage (cond
                           ((eq usage :auto)
                            (%default-cli-usage label
                                                (not (null resolved-smoke))
                                                (not (null (or migrations resolved-cli-main)))
                                                (not (null resolved-cli-main))))
                           (t usage))))
    (build-executable
     :output out-path
     :name label
     :app resolved-app
     :migrations migrations
     :cli-main resolved-cli-main
     :smoke-fn resolved-smoke
     :default-smoke default-smoke
     :usage resolved-usage
     :db-env db-env
     :default-db default-db
     :compress compress)))
