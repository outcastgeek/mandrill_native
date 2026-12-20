;;;; cl/mer/test-harness.lisp
;;;;
;;;; Flat zero-port in-process test harness (`with-test-app`, `with-test-db`,
;;;; `test-request!`, `test-login!`, `test-csrf!`, `def-smoke-check`, `assert-*`)
;;;; built on single-call `mandrill-ffi:http-request-snapshot` and 0-leak teardown.

(in-package #:mer-internal)

;;; 4. Flat Zero-Port In-Process Test Harness (`mer-testing:with-test-app`) ---

(defstruct (%test-app-client (:constructor %make-test-app-client))
  (app-spec nil)
  (runtime-handle nil)
  (scheduler nil)
  (router nil)
  (env nil)
  (default-context nil)
  (route-id->name (make-hash-table :test 'eql))
  (headers-cap 0 :type fixnum)
  (body-cap 0 :type fixnum))

(defstruct (%test-http-response (:constructor %make-test-http-response))
  (status 0 :type fixnum)
  (headers "" :type string)
  (headers-alist nil :type list)
  (body "" :type string))

(defun mer-testing:resp-status (resp)          (%test-http-response-status resp))
(defun mer-testing:resp-headers (resp)         (%test-http-response-headers resp))
(defun mer-testing:resp-header-alist (resp)    (%test-http-response-headers-alist resp))
(defun mer-testing:resp-header (resp name)
  "Lookup the first response header matching NAME (case-insensitive string or keyword), or NIL."
  (let ((target (if (keywordp name) (string-downcase (symbol-name name)) (princ-to-string name))))
    (cdr (assoc target (%test-http-response-headers-alist resp) :test #'string-equal))))
(defun mer-testing:resp-body (resp)            (%test-http-response-body resp))
(defun mer-testing:test-app-runtime (client)   (%test-app-client-runtime-handle client))
(defun mer-testing:test-app-router (client)    (%test-app-client-router client))
(defun mer-testing:test-app-policy (client)
  "Derive the verified `mer:IdentitySecurityPolicy` for `client`'s `def-app` budget."
  (%unwrap-coalton-result
   (coalton:call-coalton-function
    mer:identity-security-policy-from-budget
    (mer-app-spec-budget-plist (%test-app-client-app-spec client)))
   "test-app-policy"))

(defun %new-coalton-cancel-token ()
  (multiple-value-bind (tag tok)
      (effect-internal:inspect-exit
       (coalton:call-coalton-function
        effect:run-effect-sync
        (coalton:call-coalton-function effect:cancellation-new)
        effect-internal:*coalton-unit*))
    (if (eq tag :succeeded) tok (error "with-test-app: failed to create cancellation token"))))

(defun %call-with-test-app (app-spec body-fn &key (workers 2) (batch-size 16) (poll-timeout-ms 25)
                                                 headers-cap body-cap
                                                 (locale-default "en-US")
                                                 (default-context nil default-context-supplied)
                                                 router env-fn
                                                 db-config security-policy session-factory
                                                 locale-negotiator tweens derivers renderers subscribers
                                                 exception-views traverser root-factory
                                                 permits-fn csrf-verify-fn)
  "Flat lifecycle driver behind `mer-testing:with-test-app` with guaranteed 0-leak teardown."
  (let* ((budget (mer-app-spec-budget-plist app-spec))
         (srv-slice (effect-budget:budget-server-cap-bytes budget))
         (resolved-body-cap (or body-cap srv-slice))
         (resolved-headers-cap (or headers-cap srv-slice))
         (resolved-ctx (if default-context-supplied
                           default-context
                           (%resolve-app-default-context app-spec)))
         (rt-handle (%unwrap-coalton-result
                     (coalton:call-coalton-function effect:runtime-create budget)
                     (format nil "with-test-app (~S): runtime-create" (mer-app-spec-name app-spec))))
         (rt-raw (coalton:call-coalton-function effect:runtime-handle-raw rt-handle))
         (cancel-tok (%new-coalton-cancel-token))
         (route-id->name (make-hash-table :test 'eql))
         (sched nil))
    (unwind-protect
         (progn
           (%register-app-routes-and-pipeline! rt-raw app-spec route-id->name)
           (bootstrap-app-web-runtime! rt-raw app-spec)
           (bootstrap-app-cms-runtime! rt-handle cancel-tok app-spec)
           (setf sched (effect-internal:make-scheduler rt-raw workers batch-size poll-timeout-ms))
           (effect-internal:scheduler-start sched)
           (let* ((live-router (or router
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
                  (live-env (if env-fn
                                (funcall env-fn rt-handle cancel-tok)
                                (coalton:call-coalton-function
                                 mer::%make-mer-env rt-handle (%opt-none) cancel-tok locale-default)))
                  (client (%make-test-app-client
                           :app-spec app-spec :runtime-handle rt-handle
                           :scheduler sched :router live-router :env live-env
                           :default-context resolved-ctx
                           :route-id->name route-id->name
                           :headers-cap resolved-headers-cap :body-cap resolved-body-cap)))
             (funcall body-fn client)))
      (when sched
        (ignore-errors (effect-internal:scheduler-stop sched nil)))
      (let ((report (%unwrap-coalton-result
                     (coalton:call-coalton-function effect:runtime-destroy rt-handle)
                     (format nil "with-test-app (~S): runtime-destroy" (mer-app-spec-name app-spec)))))
        (unless (coalton:call-coalton-function effect:shutdown-report-clean? report)
          (error "with-test-app (~S): teardown leak detected (status=~D leaked=~D unsettled=~D)"
                 (mer-app-spec-name app-spec)
                 (coalton:call-coalton-function effect:shutdown-report-status report)
                 (coalton:call-coalton-function effect:shutdown-report-leaked-bytes report)
                 (coalton:call-coalton-function effect:shutdown-report-unsettled-handles report)))))))

(defun mer-testing:test-run-effect (client coalton-effect)
  "Run a Coalton `Effect` on `client`'s cooperative fiber scheduler."
  (let ((exit-val (effect-internal:scheduler-run-effect
                   (%test-app-client-scheduler client) coalton-effect (%test-app-client-env client))))
    (multiple-value-bind (tag payload) (effect-internal:inspect-exit exit-val)
      (if (eq tag :succeeded) payload (error "test-run-effect failed (~A): ~S" tag payload)))))

(defun mer-testing:test-call (client fn &rest args)
  "Invoke Coalton effect function FN with ARGS and run the resulting `Effect` on `client`."
  (let* ((callable (if (symbolp fn)
                       (if (boundp fn) (symbol-value fn) (symbol-function fn))
                       fn))
         (eff (apply #'coalton:call-coalton-function callable args)))
    (mer-testing:test-run-effect client eff)))

(defun %resolve-test-path (rt-raw path-or-route)
  "Resolve a raw path string OR typed route-keyword spec (`:home` or `(:create-order :lang :en)`)
   via Rust `mandrill-ffi:server-reverse-route-full` (ZERO hardcoded URLs in tests!)."
  (cond
    ((stringp path-or-route) path-or-route)
    ((keywordp path-or-route)
     (let ((rname (string-downcase (symbol-name path-or-route))))
       (multiple-value-bind (st url)
           (effect-server-internal:server-reverse-route-full rt-raw rname)
         (unless (= st effect-internal:+mandrill-status-ok+)
           (error "test route reverse failed for ~S (status=~D)" path-or-route st))
         url)))
    ((and (consp path-or-route) (keywordp (first path-or-route)))
     (let ((rname (string-downcase (symbol-name (first path-or-route))))
           (plist (rest path-or-route)))
       (unless (evenp (length plist))
         (error "Typed route spec ~S requires even capture key/value plist" path-or-route))
       (let ((pairs (loop for (k v) on plist by #'cddr
                          collect (cons (substitute #\_ #\- (string-downcase (symbol-name k)))
                                        (cond
                                          ((stringp v)  v)
                                          ((keywordp v) (string-downcase (symbol-name v)))
                                          (t            (princ-to-string v)))))))
         (multiple-value-bind (st url)
             (effect-server-internal:server-reverse-route-full rt-raw rname :params pairs)
           (unless (= st effect-internal:+mandrill-status-ok+)
             (error "test route reverse failed for ~S (status=~D)" path-or-route st))
           url))))
    (t (error "Expected path string or typed route spec (:route :k v ...), got ~S" path-or-route))))

(defun %normalize-test-header-value (hk v)
  (cond
    ((null v) nil)
    ((stringp v) v)
    ((keywordp v)
     (if (or (string-equal hk "accept-language")
             (string-equal hk "content-language")
             (search "locale" (string-downcase hk)))
         (effect-server-web:canonicalize-bcp47-keyword v)
         (string-downcase (symbol-name v))))
    (t (princ-to-string v))))

(defun %normalize-test-headers (headers)
  "Normalize either an alist `((name . val) ...)` OR a keyword plist `(:host \"...\" :accept-language :fr-FR)`."
  (cond
    ((null headers) nil)
    ((and (consp headers) (keywordp (first headers)))
     (unless (evenp (length headers))
       (error "test-request!: keyword :headers plist must have even length, got ~S" headers))
     (loop for (k v) on headers by #'cddr
           for hk = (if (keywordp k) (string-downcase (symbol-name k)) (princ-to-string k))
           for hv = (%normalize-test-header-value hk v)
           when hv collect (cons hk hv)))
    ((listp headers)
     (loop for pair in headers
           for k = (car pair)
           for v = (if (consp (cdr pair)) (cadr pair) (cdr pair))
           for hk = (if (keywordp k) (string-downcase (symbol-name k)) (princ-to-string k))
           for hv = (%normalize-test-header-value hk v)
           when hv collect (cons hk hv)))
    (t (error "test-request!: :headers must be an alist or keyword plist, got ~S" headers))))

(defun %format-header-alist (alist)
  (with-output-to-string (out)
    (dolist (pair alist)
      (format out "~A: ~A~C~C" (car pair) (cdr pair) #\Return #\Newline))))

(defun mer-testing:test-request! (client method path-or-route &key (query "") headers (body "")
                                                                   (context nil context-supplied))
  "Inject an in-process synthetic HTTP request through Rust Layer-1 `Pipeline` and `client`'s live router.
   Accepts a raw path string OR typed route spec (`:menu` / `'(:create-order :lang :en)`),
   and accepts `:headers` as an alist OR keyword plist `(:host \"...\" :accept-language :fr-FR)`."
  (let* ((rt-raw (coalton:call-coalton-function effect:runtime-handle-raw
                                                (%test-app-client-runtime-handle client)))
         (path (%resolve-test-path rt-raw path-or-route))
         (norm-headers (%normalize-test-headers headers))
         (eff-context (if context-supplied context (%test-app-client-default-context client)))
         (method-str (string-upcase (if (symbolp method) (symbol-name method) method)))
         (body-octets (if (stringp body) (effect-internal:string->octets body) body)))
    (multiple-value-bind (inj-st req-id)
        (effect-server-internal:server-inject-synthetic-request
         rt-raw method-str path :query query :headers norm-headers :body body-octets)
      (unless (= inj-st effect-internal:+mandrill-status-ok+)
        (error "test-request! (~A ~A): inject failed (status=~D)" method-str path inj-st))
      (multiple-value-bind (snap-st snap) (effect-server-internal:http-request-snapshot rt-raw req-id)
        (unless (= snap-st effect-internal:+mandrill-status-ok+)
          (error "test-request! (~A ~A): request-snapshot failed (status=~D)" method-str path snap-st))
        (let* ((mer-req (%snapshot->mer-request req-id snap (%test-app-client-route-id->name client) eff-context))
               (resp-val (mer-testing:test-run-effect
                          client
                          (coalton:call-coalton-function
                           mer:dispatch-mer-request (%test-app-client-router client) mer-req))))
          (mer-testing:test-run-effect
           client (coalton:call-coalton-function mer::%commit-mer-response-default req-id resp-val))
          (multiple-value-bind (rst status hdrs-alist body-bytes)
              (effect-server-internal:server-read-synthetic-response-packed
               rt-raw req-id
               :headers-capacity (%test-app-client-headers-cap client)
               :body-capacity (%test-app-client-body-cap client))
            (unless (= rst effect-internal:+mandrill-status-ok+)
              (error "test-request! (~A ~A): read-synthetic-response-packed failed (status=~D)" method-str path rst))
            (let ((body-str (if body-bytes
                                (let ((dec (effect-internal:octets->string-checked body-bytes)))
                                  (if (car dec) (cdr dec) ""))
                                "")))
              (%make-test-http-response :status status
                                        :headers (%format-header-alist hdrs-alist)
                                        :headers-alist hdrs-alist
                                        :body body-str))))))))

(defun mer-testing:test-get! (client path-or-route &key (query "") headers (context nil context-supplied))
  (if context-supplied
      (mer-testing:test-request! client :get path-or-route :query query :headers headers :context context)
      (mer-testing:test-request! client :get path-or-route :query query :headers headers)))

(defun mer-testing:test-post! (client path-or-route &key (query "") headers (body "") (context nil context-supplied))
  (if context-supplied
      (mer-testing:test-request! client :post path-or-route :query query :headers headers :body body :context context)
      (mer-testing:test-request! client :post path-or-route :query query :headers headers :body body)))

(defun mer-testing:assert-status (resp expected)
  (unless (= (mer-testing:resp-status resp) expected)
    (error "Expected HTTP status ~D, got ~D (body: ~S)"
           expected (mer-testing:resp-status resp) (mer-testing:resp-body resp)))
  t)

(defun mer-testing:assert-header (resp name expected-substr)
  "Assert response header NAME (string or keyword) contains EXPECTED-SUBSTR using parsed Rust header pairs."
  (let ((target (if (keywordp name) (string-downcase (symbol-name name)) (princ-to-string name)))
        (alist (%test-http-response-headers-alist resp)))
    (unless (some (lambda (pair)
                    (and (string-equal (car pair) target)
                         (search expected-substr (cdr pair))))
                  alist)
      (error "Expected header ~A containing ~S, got headers:~%~A"
             name expected-substr (mer-testing:resp-headers resp))))
  t)

(defun mer-testing:assert-body (resp expected-substr)
  (unless (search expected-substr (mer-testing:resp-body resp))
    (error "Expected response body containing ~S, got:~%~A"
           expected-substr (mer-testing:resp-body resp)))
  t)

(defun mer-testing:expect-http (resp &key status headers body not-body)
  "Assert HTTP status, header substrings, and body/not-body substrings in one call; returns RESP."
  (when status (mer-testing:assert-status resp status))
  (when headers
    (cond
      ((and (consp headers) (keywordp (first headers)))
       (loop for (k v) on headers by #'cddr
             do (mer-testing:assert-header resp k v)))
      ((listp headers)
       (dolist (pair headers)
         (mer-testing:assert-header resp (car pair) (if (consp (cdr pair)) (cadr pair) (cdr pair)))))))
  (when body
    (dolist (needle (if (listp body) body (list body)))
      (mer-testing:assert-body resp needle)))
  (when not-body
    (let ((b (mer-testing:resp-body resp)))
      (dolist (needle (if (listp not-body) not-body (list not-body)))
        (when (search needle b)
          (error "Expected response body NOT to contain ~S, got:~%~A" needle b)))))
  resp)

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
                           &key db-path (max-conns 4) (locale-default "en-US")
                                migrations identity-signing-key (cleanup-p nil cleanup-p-supplied)
                           &allow-other-keys)
  "Open a Turso MVCC pool inside `with-test-app`, optionally migrate & initialize `identity_rs`,
   and guarantee 0-leak teardown."
  (let* ((owned-p (if cleanup-p-supplied cleanup-p (null db-path)))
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
                                           (%test-app-client-runtime-handle client)))
                                  (pool-id (coalton:call-coalton-function effect-sql:sql-pool-id pool))
                                  (key-octets (if (stringp identity-signing-key)
                                                  (effect-internal:string->octets identity-signing-key)
                                                  identity-signing-key))
                                  (ist (effect-server-identity-internal:identity-init rt-raw pool-id key-octets)))
                             (unless (= ist effect-internal:+mandrill-status-ok+)
                               (error "with-test-db: identity-init failed (status=~D)" ist))))
                         (funcall body-fn client pool))
                    (when pool
                      (mer-testing:test-run-effect
                       client
                       (coalton:call-coalton-function #'mer-testing::%test-close-pool pool)))))
                :env-fn (lambda (rt cancel)
                          (let ((pair (coalton:call-coalton-function
                                       #'mer-testing::%test-open-mvcc-pool
                                       rt cancel resolved-db max-conns locale-default)))
                            (setf pool (coalton:call-coalton-function #'coalton-prelude:fst pair))
                            (coalton:call-coalton-function #'coalton-prelude:snd pair)))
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
                                                (%test-app-client-runtime-handle client)))
         (target-uri (%resolve-test-path rt-raw target-uri-or-route))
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
   `mer-cli:*skip-smoke-autorun*` (or `cl-user::*mer-skip-smoke-autorun*`) is true."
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
