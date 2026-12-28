;;;; cl/mer/test-harness.lisp
;;;;
;;;; Flat zero-port in-process Pyramid test harness (`with-test-app`, `with-test-db`,
;;;; `test-request!`, `test-login!`, `test-csrf!`, `def-smoke-check`, `assert-*`)
;;;; standing strictly on `cl/effect_ring`'s `ring:with-test-server` & `ring:request!`
;;;; (ZERO duplicate synthetic transport, header normalization, or teardown plumbing).

(in-package #:mer-internal)

;;; 4. Flat Zero-Port In-Process Test Harness Over `ring:with-test-server` ----

(defstruct (%test-app-client (:constructor %make-test-app-client))
  (app-spec nil)
  (ring-client nil)
  (router nil)
  (default-context nil)
  (active-context-cell nil))

(defun mer-testing:test-app-runtime (client)
  (effect-ring-internal:ring-test-client-runtime-handle (%test-app-client-ring-client client)))
(defun mer-testing:test-app-router (client)
  (%test-app-client-router client))
(defun mer-testing:test-app-policy (client)
  "Derive the verified `mer:IdentitySecurityPolicy` for `client`'s `def-app` budget."
  (%unwrap-coalton-result
   (coalton:call-coalton-function
    mer:identity-security-policy-from-budget
    (mer-app-spec-budget-plist (%test-app-client-app-spec client)))
   "test-app-policy"))

(defun %call-with-test-app (app-spec body-fn &key (workers 2) (batch-size 16) (poll-timeout-ms 25)
                                                 headers-cap body-cap
                                                 (locale-default nil)
                                                 (default-context nil default-context-supplied)
                                                 router env-fn
                                                 db-config security-policy session-factory
                                                 locale-negotiator tweens derivers renderers subscribers
                                                 exception-views traverser root-factory
                                                 permits-fn csrf-verify-fn)
  "Flat lifecycle driver behind `mer-testing:with-test-app`, delegating synthetic HTTP
   and 0-leak teardown directly to `ring:with-test-server`."
  (let* ((budget (mer-app-spec-budget-plist app-spec))
         (eff-locale (derive-app-default-locale app-spec locale-default))
         (resolved-ctx (if default-context-supplied
                           default-context
                           (%resolve-app-default-context app-spec)))
         (active-ctx-cell (cons nil nil))
         (live-router nil))
    (effect-ring:with-test-server
        (rclient #'identity
                 :budget budget
                 :locale-default eff-locale
                 :workers workers
                 :batch-size batch-size
                 :poll-timeout-ms poll-timeout-ms
                 :headers-cap headers-cap
                 :body-cap body-cap
                 :bootstrap-fn (lambda (rt-handle rt-raw cancel-tok route-id->name)
                                 (bootstrap-app-telemetry-runtime! rt-raw app-spec)
                                 (bootstrap-app-server-runtime! rt-raw app-spec)
                                 (bootstrap-app-html-runtime! rt-raw app-spec)
                                 (%register-app-routes-and-pipeline! rt-raw app-spec route-id->name)
                                 (bootstrap-app-web-runtime! rt-raw app-spec)
                                 (bootstrap-app-cms-runtime! rt-handle cancel-tok app-spec))
                 :env-fn (lambda (rt-handle _rt-raw sched cancel-tok)
                           (declare (ignore _rt-raw))
                           (let ((tcfg (mer-app-spec-telemetry-config app-spec)))
                             (when (and tcfg (getf tcfg :trace-event-ring))
                               (effect-internal:scheduler-set-trace-fibers sched t)))
                           (setf live-router
                                 (or router
                                     (mer:compile-app-router
                                      app-spec
                                      :db-config db-config
                                      :security-policy security-policy
                                      :session-factory session-factory
                                      :locale-negotiator locale-negotiator
                                      :tweens tweens
                                      :derivers derivers
                                      :renderers renderers
                                      :subscribers subscribers
                                      :exception-views exception-views
                                      :traverser traverser
                                      :root-factory root-factory
                                      :permits-fn permits-fn
                                      :csrf-verify-fn csrf-verify-fn)))
                           (if env-fn
                               (funcall env-fn rt-handle cancel-tok)
                               (coalton:call-coalton-function
                                mer::%make-mer-env rt-handle (%opt-none) cancel-tok eff-locale)))
                 :dispatch-commit-fn (lambda (req-id ring-req)
                                       (let* ((ctx (if (car active-ctx-cell)
                                                       (cdr active-ctx-cell)
                                                       resolved-ctx))
                                              (mer-req (coalton:call-coalton-function
                                                        mer:request-from-ring ring-req ctx)))
                                         (coalton:call-coalton-function
                                          mer::%dispatch-and-commit-live-request live-router req-id mer-req))))
      (funcall body-fn
               (%make-test-app-client
                :app-spec app-spec
                :ring-client rclient
                :router live-router
                :default-context resolved-ctx
                :active-context-cell active-ctx-cell)))))

(defmethod effect-ring:test-run-effect ((client %test-app-client) coalton-effect)
  (effect-ring:test-run-effect (%test-app-client-ring-client client) coalton-effect))

(defmethod effect-ring:test-recent-logs ((client %test-app-client))
  (effect-ring:test-run-effect client (coalton:call-coalton-function mer/dsl::%mer-recent-logs)))

(defmethod effect-ring:test-inflight-ops ((client %test-app-client))
  (effect-ring:test-run-effect client (coalton:call-coalton-function mer/dsl::%mer-inflight-ops)))

(defmethod effect-ring:test-inflight-fibers ((client %test-app-client))
  (effect-ring:test-run-effect client (coalton:call-coalton-function mer/dsl::%mer-inflight-fibers)))

(defun mer-testing:test-call (client fn &rest args)
  "Invoke Coalton effect function FN with ARGS and run the resulting `Effect` on `client`."
  (let* ((callable (if (symbolp fn)
                       (if (boundp fn) (symbol-value fn) (symbol-function fn))
                       fn))
         (eff (apply #'coalton:call-coalton-function callable args)))
    (mer-testing:test-run-effect client eff)))

(defun mer-testing:test-request! (client method path-or-route &key (query "") headers (body "")
                                                                   (context nil context-supplied))
  "Inject an in-process synthetic HTTP request through Rust Layer-1 `Pipeline` and `client`'s
   live MER router via `ring:request!`."
  (let* ((cell (%test-app-client-active-context-cell client))
         (prev-has (car cell))
         (prev-ctx (cdr cell)))
    (setf (car cell) t
          (cdr cell) (if context-supplied context (%test-app-client-default-context client)))
    (unwind-protect
         (effect-ring:request! (%test-app-client-ring-client client)
                               method path-or-route
                               :query query :headers headers :body body)
      (setf (car cell) prev-has
            (cdr cell) prev-ctx))))

(defun mer-testing:test-get! (client path-or-route &key (query "") headers (context nil context-supplied))
  (if context-supplied
      (mer-testing:test-request! client :get path-or-route :query query :headers headers :context context)
      (mer-testing:test-request! client :get path-or-route :query query :headers headers)))

(defun mer-testing:test-post! (client path-or-route &key (query "") headers (body "") (context nil context-supplied))
  (if context-supplied
      (mer-testing:test-request! client :post path-or-route :query query :headers headers :body body :context context)
      (mer-testing:test-request! client :post path-or-route :query query :headers headers :body body)))

(defmacro mer-testing:with-test-app ((client-var app-spec &rest keys) &body body)
  `(%call-with-test-app ,app-spec
                        (lambda (,client-var)
                          ,@(when (and (symbolp client-var)
                                       (plusp (length (symbol-name client-var)))
                                       (char= (char (symbol-name client-var) 0) #\_))
                              `((declare (ignorable ,client-var))))
                          ,@body)
                        ,@keys))

;;; 5. First-Imposition Test DB, Auth/CSRF, & Smoke-Check Helpers -------------

(defun %cleanup-test-db-files (path)
  "Clean up Turso database file and MVCC sidecar (`\"\"` and `\"-mvcc\"` only)."
  (dolist (sfx '("" "-mvcc"))
    (let ((p (concatenate 'string path sfx)))
      (when (probe-file p) (ignore-errors (delete-file p))))))

(defmacro mer-testing:with-temp-db-path ((var &key (prefix "mer-test")) &body body)
  "Bind VAR to a fresh unique temporary Turso DB path and clean up DB + `-mvcc` sidecar on exit."
  `(let ((,var (format nil "/tmp/~A-~D-~D.db" ,prefix (get-universal-time) (random 1000000))))
     (unwind-protect
          (progn ,@body)
       (%cleanup-test-db-files ,var))))

(defun %filter-test-app-keys (plist)
  (loop for (k v) on plist by #'cddr
        unless (member k '(:db-path :max-conns :migrations :cleanup-p :identity-signing-key) :test #'eq)
          nconc (list k v)))

(defun %call-with-test-db (app-spec body-fn &rest keys
                           &key db-path (max-conns nil) (locale-default nil)
                                migrations identity-signing-key (cleanup-p nil cleanup-p-supplied)
                           &allow-other-keys)
  "Open a Turso MVCC pool inside `with-test-app`, optionally migrate & initialize `identity_rs`,
   and guarantee 0-leak teardown."
  (let* ((owned-p (if cleanup-p-supplied cleanup-p (null db-path)))
         (eff-locale (derive-app-default-locale app-spec locale-default))
         (eff-max-conns (or max-conns
                            (getf (mer-app-spec-db-config app-spec) :max-connections)
                            4))
         (resolved-db (or db-path
                          (format nil "/tmp/mer-test-~D-~D.db"
                                  (get-universal-time) (random 1000000))))
         (pool nil)
         (app-keys (%filter-test-app-keys keys)))
    (unwind-protect
         (apply #'%call-with-test-app
                app-spec
                (lambda (client)
                  (unwind-protect
                       (progn
                         (when migrations
                           (mer-testing:test-run-effect
                            client
                            (coalton:call-coalton-function
                             #'mer-testing::%test-migrate-up pool migrations)))
                         (when identity-signing-key
                           (let* ((rt-raw (coalton:call-coalton-function
                                           effect:runtime-handle-raw
                                           (mer-testing:test-app-runtime client)))
                                  (pool-id (coalton:call-coalton-function effect-sql:sql-pool-id pool))
                                  (key-octets (if (stringp identity-signing-key)
                                                  (effect-internal:string->octets identity-signing-key)
                                                  identity-signing-key))
                                  (ist (init-app-identity-runtime! rt-raw pool-id key-octets app-spec)))
                             (unless (= ist effect-internal:+mandrill-status-ok+)
                               (error "with-test-db: identity-init failed (status=~D)" ist))))
                         (funcall body-fn client pool))
                    (when pool
                      (mer-testing:test-run-effect
                       client
                       (coalton:call-coalton-function #'mer-testing::%test-close-pool pool)))))
                :env-fn (lambda (rt cancel)
                          (if (%db-config-extended-p (mer-app-spec-db-config app-spec))
                              (let* ((rt-raw (coalton:call-coalton-function effect:runtime-handle-raw rt))
                                     (opened (open-app-sql-pool! rt rt-raw app-spec resolved-db eff-max-conns :enable-mvcc t)))
                                (setf pool opened)
                                (coalton:call-coalton-function
                                 mer::%make-mer-env rt (%opt-some opened) cancel eff-locale))
                              (let ((pair (coalton:call-coalton-function
                                           #'mer-testing::%test-open-mvcc-pool
                                           rt cancel resolved-db eff-max-conns eff-locale)))
                                (setf pool (coalton:call-coalton-function #'coalton-prelude:fst pair))
                                (coalton:call-coalton-function #'coalton-prelude:snd pair))))
                app-keys)
      (when owned-p (%cleanup-test-db-files resolved-db)))))

(defmacro mer-testing:with-test-db ((client-var pool-var app-spec &rest keys) &body body)
  (let ((ign (loop for v in (list client-var pool-var)
                   when (and (symbolp v) (plusp (length (symbol-name v)))
                             (char= (char (symbol-name v) 0) #\_))
                     collect v)))
    `(%call-with-test-db ,app-spec
                         (lambda (,client-var ,pool-var)
                           ,@(when ign `((declare (ignorable ,@ign))))
                           ,@body)
                         ,@keys)))

(defun %claim->coalton-tuple (claim)
  (labels ((norm-role (r) (if (keywordp r) (string-downcase (symbol-name r)) (princ-to-string r)))
           (norm-perm (p) (%canonical-permission-name p)))
    (cond
      ((and (consp claim) (not (listp (cdr claim))))
       (coalton:call-coalton-function coalton-prelude:Tuple (norm-role (car claim)) (norm-perm (cdr claim))))
      ((and (consp claim) (= (length claim) 2))
       (coalton:call-coalton-function coalton-prelude:Tuple (norm-role (first claim)) (norm-perm (second claim))))
      (t (error "test-login!: claim must be (role . perm) or (role perm), got ~S" claim)))))

(defun mer-testing:test-login! (client email password &key (signup t) claims)
  "Optionally sign up EMAIL/PASSWORD, grant live DB RoleClaims (accepting keywords like
   `((:customer :order/create))`), login via `identity_rs`, and return `(values cookie-pair user-id)`."
  (let* ((budget (mer-app-spec-budget-plist (%test-app-client-app-spec client)))
         (ct-claims (%cl-list->coalton-list (mapcar #'%claim->coalton-tuple claims)))
         (ct-signup (if (effect-internal:opt-true-p signup)
                        (coalton:coalton coalton:True)
                        (coalton:coalton coalton:False)))
         (pair (mer-testing:test-run-effect
                client
                (coalton:call-coalton-function
                 #'mer-testing::%test-login-and-grant
                 budget email password ct-signup ct-claims))))
    (values (coalton:call-coalton-function #'coalton-prelude:fst pair)
            (coalton:call-coalton-function #'coalton-prelude:snd pair))))

(defun mer-testing:test-csrf! (client cookie method target-uri-or-route)
  "Mint a method+URI-bound `identity_rs` CSRF token for COOKIE against METHOD and
   TARGET-URI-OR-ROUTE (raw URI string OR typed route spec `'(:create-order :lang :en)`)."
  (let* ((rt-raw (coalton:call-coalton-function effect:runtime-handle-raw
                                                (mer-testing:test-app-runtime client)))
         (target-uri (effect-ring-internal::%resolve-ring-test-path rt-raw target-uri-or-route))
         (budget (mer-app-spec-budget-plist (%test-app-client-app-spec client)))
         (method-str (string-upcase (if (symbolp method) (symbol-name method) method))))
    (mer-testing:test-run-effect
     client
     (coalton:call-coalton-function
      #'mer-testing::%test-mint-csrf budget cookie method-str target-uri))))

(defmacro mer-testing:def-smoke-check (label &body body)
  "Run BODY and emit a standardized `[PASS] <label>` line upon success."
  `(progn
     ,@body
     (format t "  [PASS] ~A~%" ,label)
     (finish-output)
     t))

(defmacro mer-testing:def-smoke-suite (name (&rest lambda-list) &body body)
  "Define a smoke-test entrypoint NAME and auto-run it at load time unless
   `mer-cli:skip-smoke-autorun-p` is true."
  (let ((autorun-ok-p (or (null lambda-list)
                          (member (first lambda-list) '(&key &optional &rest) :test #'eq))))
    (effect-internal:maybe-wrap-export
     :auto (list name)
     `(progn
        (defun ,name (,@lambda-list)
          ,@body)
        ,@(when autorun-ok-p
            `((unless (mer-cli:skip-smoke-autorun-p)
                (,name))))))))

(defun mer-testing:run-gc-stress! (iterations fn &key (gc-every 25))
  "Execute `(funcall fn i)` for `ITERATIONS` cycles forcing full SBCL GC every `GC-EVERY` iterations."
  (unless (and (integerp iterations) (>= iterations 1))
    (error "run-gc-stress!: iterations must be >= 1, got ~S" iterations))
  (dotimes (i iterations)
    (funcall fn i)
    (when (and gc-every (plusp gc-every) (zerop (mod (1+ i) gc-every)))
      (sb-ext:gc :full t)))
  (sb-ext:gc :full t)
  t)

(defun mer-testing:assert-disabled-partitions (app-or-budget &rest partition-keywords)
  "Assert every listed subsystem partition (`:cms`, `:sql`, `:otel`, `:tracing`, `:web`,
   `:identity`, `:html`, `:server`, `:tokio`, `:rayon`) has 0 allocated bytes in APP-OR-BUDGET."
  (let ((bplist (mer:app-budget app-or-budget)))
    (dolist (kw partition-keywords t)
      (let* ((key (ecase kw
                    (:cms      :cms-bytes)
                    (:sql      :sql-bytes)
                    (:otel     :otel-bytes)
                    (:tracing  :tracing-bytes)
                    (:web      :web-bytes)
                    (:identity :identity-bytes)
                    (:html     :html-bytes)
                    (:server   :server-bytes)
                    (:tokio    :tokio-bytes)
                    (:rayon    :rayon-bytes)))
             (actual (getf bplist key 0)))
        (unless (zerop actual)
          (error "Expected disabled partition ~S (~S = 0), got ~D bytes" kw key actual))))))

(defun mer-testing:assert-tweens (app expected-tweens)
  "Assert `app`'s Kahn-sorted introspector tween list equals EXPECTED-TWEENS."
  (let ((actual (mer:introspector-tweens (mer:app-introspector app))))
    (unless (equal actual expected-tweens)
      (error "Expected tween order ~S, got ~S" expected-tweens actual))
    t))

(defun mer-testing:assert-routes (app expected-route-names)
  "Assert every route name (keyword or string) in EXPECTED-ROUTE-NAMES is registered on APP."
  (let ((actual (mapcar (lambda (r) (getf r :name))
                        (mer:introspector-routes (mer:app-introspector app)))))
    (dolist (raw expected-route-names t)
      (let ((rname (if (keywordp raw) (string-downcase (symbol-name raw)) (string-downcase (princ-to-string raw)))))
        (unless (member rname actual :test #'string=)
          (error "Expected route ~S to be registered on ~S (registered: ~S)" rname app actual))))))

(defun mer-testing:assert-reversible-migrations! (client pool migrations &key (target-version 0))
  "Verify reversible Turso migrations by rolling down to TARGET-VERSION and re-applying up cleanly."
  (let ((cat (mer-cli::%resolve-migration-catalog migrations)))
    (mer-testing:test-run-effect
     client (coalton:call-coalton-function #'mer-testing::%test-migrate-down pool cat target-version))
    (mer-testing:test-run-effect
     client (coalton:call-coalton-function #'mer-testing::%test-migrate-up pool cat))
    t))
