;;;; cl/mer/configurator.lisp
;;;;
;;;; ONE Compile-Time Pyramid Configurator (`mer:def-app` including inline `(:route ...)` +
;;;; `:public`, `mer:def-module`, `mer:add-directive`), 4-Phase Commit
;;;; (`validate-and-commit-config`), read-only `mer-introspector`, `mer-app-spec`,
;;;; and DEV live-reload vs `#+coalton-release` direct dispatch (`resolve-view-callable`).

(cl:in-package #:mer-internal)

;; Compile-Time Registries & Sentinel ----------------------------------------

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defconstant mer:no-permission-required-token :no-permission-required)

  (defvar *mer-apps*                     (make-hash-table :test 'eq))
  (defvar *mer-modules*                  (make-hash-table :test 'eq))
  (defvar *mer-directives*               (make-hash-table :test 'equal))
  (defvar *mer-defined-renderers*        (make-hash-table :test 'eq))
  (defvar *mer-defined-tweens*           (make-hash-table :test 'eq))
  (defvar *mer-defined-request-methods*  (make-hash-table :test 'eq))
  (defvar *mer-resource-tree-traversers* (make-hash-table :test 'eq))
  (defvar *mer-view-renderers*           (make-hash-table :test 'eq))
  (defvar *mer-package-root-contexts*    (make-hash-table :test 'eq))
  (defvar *mer-scope-middlewares*        nil)
  (defparameter *built-in-renderer-names*
    '("effect-html" "shared-html" "html-stream" "html-suspense"
      "datastar-sse" "json" "text" "string" "html"))
  (defparameter *route-method-keywords*
    '(:get :post :put :patch :delete :head :options :any)))

  (defun register-package-root-context (pkg-designator ctx-type)
    "Register default Pyramid context type CTX-TYPE for package PKG-DESIGNATOR so `def-handler` omits type ceremony."
    (let ((pkg (find-package pkg-designator)))
      (when (and pkg ctx-type)
        (setf (gethash pkg *mer-package-root-contexts*) ctx-type)))
    ctx-type)

  (defun lookup-package-root-context (&optional (pkg *package*))
    (when pkg
      (gethash (if (packagep pkg) pkg (find-package pkg)) *mer-package-root-contexts*)))

  (defun register-view-renderer (handler-sym renderer-name)
    "Record the Pyramid `:renderer` declared for HANDLER-SYM in `def-app` so `def-handler`/`def-exception-handler` automatically adapts."
    (when (and (symbolp handler-sym) (not (keywordp handler-sym)) (stringp renderer-name) (plusp (length renderer-name)))
      (setf (gethash handler-sym *mer-view-renderers*) renderer-name))
    handler-sym)

  (defun lookup-view-renderer (handler-sym)
    (when (symbolp handler-sym)
      (gethash handler-sym *mer-view-renderers*)))

  (defun register-defined-request-method (sym method-name reify-p erased-fn-sym)
    "Register compile-time metadata for a `def-request-method` symbol so `def-app (:request-methods sym)` works."
    (setf (gethash sym *mer-defined-request-methods*)
          (list :name method-name :reify (not (null reify-p)) :fn erased-fn-sym))
    sym)

  (defun register-defined-renderer (sym wire-name factory-sym override-p)
    "Register compile-time metadata for a `def-renderer` symbol so `def-app (:renderers sym)` works."
    (setf (gethash sym *mer-defined-renderers*)
          (list :name wire-name :factory factory-sym :override (not (null override-p))))
    sym)

  (defun register-defined-tween (sym tween-name over-list under-list)
    "Register compile-time metadata for a `def-tween` symbol so `def-app (:tweens sym)` works."
    (setf (gethash sym *mer-defined-tweens*)
          (list :name tween-name :over over-list :under under-list :factory sym))
    sym)

  (defun register-resource-tree-traverser (tree-sym traverser-sym)
    "Register compile-time traverser factory for a `def-resource-tree` type so `def-traverser` needs no `:using`."
    (setf (gethash tree-sym *mer-resource-tree-traversers*) traverser-sym)
    tree-sym)

  ;; Read-Only Introspector & Committed App Spec -------------------------------

  (defstruct (mer-introspector
              (:constructor make-mer-introspector
                  (&key routes views tweens derivers renderers pipeline permissions request-methods directives)))
    (routes nil :read-only t)
    (views nil :read-only t)
    (tweens nil :read-only t)
    (derivers nil :read-only t)
    (renderers nil :read-only t)
    (pipeline nil :read-only t)
    (permissions nil :read-only t)
    (request-methods nil :read-only t)
    (directives nil :read-only t))

  (defstruct (mer-app-spec
              (:constructor make-mer-app-spec
                  (&key name budget-plist pipeline-stages security-policy session-factory
                        default-permission default-csrf-options identity-config locale-negotiator db-config
                        tweens-ordered derivers-ordered routes views renderers subscribers
                        static-views cms-extensions settings
                        web-config vite-manifest i18n-catalog i18n-locales probes metrics
                        telemetry-config server-config html-config traverser root-context
                        exception-views request-methods websockets introspector)))
    (name nil :type symbol)
    (budget-plist nil)
    (pipeline-stages nil :type list)
    (security-policy nil)
    (session-factory nil)
    (default-permission nil)
    (default-csrf-options nil)
    (identity-config nil :type list)
    (locale-negotiator nil)
    (db-config nil :type list)
    (tweens-ordered nil :type list)
    (derivers-ordered nil :type list)
    (routes nil :type list)
    (views nil :type list)
    (renderers nil :type list)
    (subscribers nil :type list)
    (static-views nil :type list)
    (cms-extensions nil :type list)
    (settings nil :type list)
    (web-config nil :type list)
    (vite-manifest nil)
    (i18n-catalog nil)
    (i18n-locales nil :type list)
    (probes nil :type list)
    (metrics nil :type list)
    (telemetry-config nil :type list)
    (server-config nil :type list)
    (html-config nil :type list)
    (traverser nil)
    (root-context nil)
    (exception-views nil :type list)
    (request-methods nil :type list)
    (websockets nil :type list)
    (introspector nil))

  (defun mer:lookup-app (name) (gethash name *mer-apps*))

  (defun mer:app-spec? (x)
    "Return T iff X is a committed `def-app` specification."
    (mer-app-spec-p x))

  (defun mer:app-static-dir (app-or-name)
    "Return the configured static directory string for APP-OR-NAME (from `:web`, `:static`, or `:vite`), or NIL."
    (let ((spec (if (mer-app-spec-p app-or-name) app-or-name (mer:lookup-app app-or-name))))
      (unless spec (%config-error "Unknown MER app ~S when querying mer:app-static-dir" app-or-name))
      (let ((web-dir (getf (mer-app-spec-web-config spec) :static-dir))
            (sv-dir  (getf (first (mer-app-spec-static-views spec)) :dir))
            (vite-sym (mer-app-spec-vite-manifest spec)))
        (cond
          ((and (stringp web-dir) (plusp (length web-dir))) web-dir)
          ((and (stringp sv-dir)  (plusp (length sv-dir)))  sv-dir)
          (vite-sym
           (let ((mspec (or (effect-server-web-internal:find-vite-manifest vite-sym)
                            (and (symbolp vite-sym) (boundp vite-sym) (symbol-value vite-sym)))))
             (when mspec (effect-server-web-internal:vite-manifest-spec-static-dir mspec))))
          (t nil)))))

  (defun mer:app-budget (app-or-name-or-plist)
    "Public accessor returning the verified budget plist for a `def-app` spec, app symbol, or budget plist."
    (cond
      ((mer-app-spec-p app-or-name-or-plist) (mer-app-spec-budget-plist app-or-name-or-plist))
      ((and (symbolp app-or-name-or-plist) (mer:lookup-app app-or-name-or-plist))
       (mer-app-spec-budget-plist (mer:lookup-app app-or-name-or-plist)))
      ((and (listp app-or-name-or-plist) (keywordp (first app-or-name-or-plist)))
       app-or-name-or-plist)
      (t (%config-error "Unknown MER app or budget ~S when querying mer:app-budget" app-or-name-or-plist))))

  (defun mer:app-introspector (app-or-name)
    (let ((spec (if (mer-app-spec-p app-or-name) app-or-name (mer:lookup-app app-or-name))))
      (unless spec (%config-error "Unknown MER app ~S when querying app-introspector" app-or-name))
      (mer-app-spec-introspector spec)))

  (defun %coerce-introspector (x)
    (if (mer-introspector-p x) x (mer:app-introspector x)))

  (defun mer:introspector-routes      (x) (mer-introspector-routes      (%coerce-introspector x)))
  (defun mer:introspector-views       (x) (mer-introspector-views       (%coerce-introspector x)))
  (defun mer:introspector-tweens      (x) (mer-introspector-tweens      (%coerce-introspector x)))
  (defun mer:introspector-derivers    (x) (mer-introspector-derivers    (%coerce-introspector x)))
  (defun mer:introspector-renderers   (x) (mer-introspector-renderers   (%coerce-introspector x)))
  (defun mer:introspector-pipeline    (x) (mer-introspector-pipeline    (%coerce-introspector x)))
  (defun mer:introspector-permissions     (x) (mer-introspector-permissions     (%coerce-introspector x)))
  (defun mer:introspector-request-methods (x) (mer-introspector-request-methods (%coerce-introspector x)))
  (defun mer:introspector-directives      (x) (mer-introspector-directives      (%coerce-introspector x)))

  ;; Layer-1 Pipeline Stage Validation (Negative Proof #22, via Rust) ----------

  (defun %pipeline-phase->code (phase)
    (ecase phase
      (:before        effect-server-internal:+mandrill-pipeline-before+)
      (:preconditions effect-server-internal:+mandrill-pipeline-preconditions+)
      (:after         effect-server-internal:+mandrill-pipeline-after+)
      (:on-exit       effect-server-internal:+mandrill-pipeline-on-exit+)))

  (defun %pipeline-key-string (raw-key)
    (cond
      ((null raw-key) "")
      ((keywordp raw-key) (string-downcase (symbol-name raw-key)))
      ((stringp raw-key) raw-key)
      (t (princ-to-string raw-key))))

  (defun %validate-pipeline-stages (raw-stages)
    (let ((resolved-by-key (make-hash-table :test 'equal))
          (ordered-keys nil))
      (dolist (st raw-stages)
        (let* ((phase (getf st :phase))
               (name (getf st :name))
               (level (getf st :level 0))
               (opts (getf st :options))
               (raw-stage (substitute #\- #\_ name))
               (key-str (%pipeline-key-string (getf opts :key)))
               (val-str (let ((vv (getf opts :value))) (if vv (princ-to-string vv) ""))))
          (multiple-value-bind (ok-p _st diag)
              (effect-server-internal:comptime-validate-pipeline-stage
               (%pipeline-phase->code phase) raw-stage key-str val-str)
            (declare (ignore _st))
            (unless ok-p
              (%config-error "Invalid pipeline stage ~S in phase ~S: ~A" name phase diag)))
          (let* ((header-key (if (string= raw-stage "set-header") (string-downcase key-str) ""))
                 (conflict-key (if (string= raw-stage "set-header")
                                   (format nil "~A:~A:~A" phase raw-stage header-key)
                                   (format nil "~A:~A" phase raw-stage)))
                 (existing (gethash conflict-key resolved-by-key)))
            (cond
              ((null existing)
               (setf (gethash conflict-key resolved-by-key) st)
               (push conflict-key ordered-keys))
              ((= level (getf existing :level 0))
               (%config-error "Conflicting pipeline stage ~S declared multiple times in phase ~S at include level ~D"
                              name phase level))
              ((< level (getf existing :level 0))
               (setf (gethash conflict-key resolved-by-key) st))))))
      (loop for k in (nreverse ordered-keys)
            for idx from 1
            for st = (gethash k resolved-by-key)
            for opts = (getf st :options)
            collect (list :phase (getf st :phase)
                          :order (or (getf opts :order) idx)
                          :name (getf st :name)
                          :key (%pipeline-key-string (getf opts :key))
                          :value (let ((vv (getf opts :value))) (if vv (princ-to-string vv) ""))
                          :options opts))))

  ;; Budget CMS Check (Negative Proof #19) & Permission Helpers ----------------

  (defun %canonical-permission-config-name (designator)
    (let ((val (%unwrap-quote designator)))
      (cond
        ((keywordp val) (%canonical-permission-name val))
        ((stringp val)
         (when (zerop (length val)) (%config-error "Permission name must not be empty"))
         (string-downcase val))
        ((and (symbolp val) (not (null val)))
         (substitute #\: #\/ (string-downcase (symbol-name val))))
        (t (%config-error "Permission name must be a symbol, keyword, or string, got ~S" designator)))))

  (defun %budget-enables-cms-p (budget-raw budget-eval)
    (labels ((check-plist (pl)
               (when (and (listp pl) (evenp (length pl)))
                 (let ((cms-bytes (getf pl :cms-bytes :%missing%))
                       (cms-section (getf pl :cms :%missing%)))
                   (cond
                     ((not (eq cms-bytes :%missing%)) (and (integerp cms-bytes) (> cms-bytes 0)))
                     ((not (eq cms-section :%missing%))
                      (cond
                        ((null cms-section) nil)
                        ((and (listp cms-section) (member :enabled cms-section))
                         (effect-internal:opt-true-p (getf cms-section :enabled)))
                        ((and (listp cms-section) (member :cms-bytes cms-section))
                         (let ((b (getf cms-section :cms-bytes))) (and (integerp b) (> b 0))))
                        ((integerp cms-section) (> cms-section 0))
                        (t t))))))))
      (cond
        ((effect-budget:budget-config-p budget-eval) (> (effect-budget:budget-config-cms-bytes budget-eval) 0))
        ((and (listp budget-eval) (check-plist budget-eval)) t)
        ((and (consp budget-raw) (eq (first budget-raw) 'quote) (listp (second budget-raw)))
         (check-plist (second budget-raw)))
        ((and (consp budget-raw) (symbolp (first budget-raw))
              (string-equal (symbol-name (first budget-raw)) "VERIFIED-BUDGET"))
         (check-plist (rest budget-raw)))
        ((and (listp budget-raw) (keywordp (first budget-raw))) (check-plist budget-raw))
        (t nil))))

  (defun %budget-enables-telemetry-p (budget-raw budget-eval)
    "Return T iff the app's budget allocates non-zero `:otel-bytes` or `:tracing-bytes`."
    (labels ((section-enabled-p (sec)
               (cond
                 ((null sec) nil)
                 ((integerp sec) (> sec 0))
                 ((and (listp sec) (member :enabled sec)) (effect-internal:opt-true-p (getf sec :enabled)))
                 ((and (listp sec) (member :bytes sec))   (let ((b (getf sec :bytes))) (and (integerp b) (> b 0))))
                 ((and (listp sec) (member :pct sec))     (let ((p (getf sec :pct))) (and (integerp p) (> p 0))))
                 (t t)))
             (check-plist (pl)
               (when (and (listp pl) (evenp (length pl)))
                 (let ((ob (getf pl :otel-bytes :%missing%))
                       (tb (getf pl :tracing-bytes :%missing%))
                       (op (getf pl :otel-pct :%missing%))
                       (tp (getf pl :tracing-pct :%missing%))
                       (os (getf pl :otel :%missing%))
                       (ts (getf pl :tracing :%missing%)))
                   (or (and (not (eq ob :%missing%)) (integerp ob) (> ob 0))
                       (and (not (eq tb :%missing%)) (integerp tb) (> tb 0))
                       (and (not (eq op :%missing%)) (integerp op) (> op 0))
                       (and (not (eq tp :%missing%)) (integerp tp) (> tp 0))
                       (and (not (eq os :%missing%)) (section-enabled-p os))
                       (and (not (eq ts :%missing%)) (section-enabled-p ts)))))))
      (cond
        ((effect-budget:budget-config-p budget-eval)
         (or (> (effect-otel-internal:budget-config-otel-bytes budget-eval) 0)
             (> (effect-otel-internal:budget-config-tracing-bytes budget-eval) 0)))
        ((and (listp budget-eval) (check-plist budget-eval)) t)
        ((and (consp budget-raw) (eq (first budget-raw) 'quote) (listp (second budget-raw)))
         (check-plist (second budget-raw)))
        ((and (consp budget-raw) (symbolp (first budget-raw))
              (string-equal (symbol-name (first budget-raw)) "VERIFIED-BUDGET"))
         (check-plist (rest budget-raw)))
        ((and (listp budget-raw) (keywordp (first budget-raw))) (check-plist budget-raw))
        (t nil))))

  (defun %permission-is-anonymous-p (perm)
    (let ((v (%unwrap-quote perm)))
      (or (null v)
          (eq v :no-permission-required)
          (eq v :public)
          (eq v 'mer:no-permission-required-token)
          (eq v 'mer:no-permission-required)
          (and (symbolp v)
               (member (string-upcase (symbol-name v))
                       '("NO-PERMISSION-REQUIRED" "NO_PERMISSION_REQUIRED"
                         "NO-PERMISSION-REQUIRED-TOKEN" "PUBLIC")
                       :test #'string=))
          (and (stringp v)
               (member (string-upcase v)
                       '("NO-PERMISSION-REQUIRED" "NO_PERMISSION_REQUIRED" "PUBLIC" "")
                       :test #'string=)))))

  ;; Phase-1 Mutable Configurator State & Clause Processing --------------------

  (defstruct (%cfg-state (:constructor %make-cfg-state (app-name)))
    (app-name nil :type symbol)
    (budget-raw nil) (budget-eval nil)
    (pipeline nil :type list)
    (security-policy nil) (session-factory nil)
    (default-permission nil) (default-csrf-options nil) (identity-config nil :type list)
    (locale-negotiator nil)
    (db-config nil :type list)
    (tweens nil :type list) (explicit-tweens nil :type list) (has-explicit-tweens nil :type boolean)
    (derivers nil :type list)
    (renderers nil :type list) (override-renderers nil :type list)
    (subscribers nil :type list)
    (routes nil :type list) (views nil :type list)
    (static-views nil :type list)
    (permissions nil :type list) (cms-extensions nil :type list)
    (settings nil :type list)
    (web-config nil :type list) (vite-manifest nil) (i18n-catalog nil)
    (i18n-route-param nil) (i18n-locales nil :type list)
    (probes nil :type list) (metrics nil :type list)
    (telemetry-config nil :type list)
    (server-config nil :type list)
    (html-config nil :type list)
    (traverser nil) (root-context nil)
    (exception-views nil :type list) (request-methods nil :type list) (websockets nil :type list)
    (directives-used nil :type list))

  (defun mer:directive-add-permission! (state perm)
    "Public helper for `mer:add-directive` handlers to register a canonical permission onto configurator STATE."
    (pushnew (%canonical-permission-config-name perm)
             (%cfg-state-permissions state) :test #'string=))

  (defun %eval-comptime-data-expr (form)
    "Evaluate pure compile-time unit/path macros (`seconds`, `bytes`, `ms`, `kb`, `mb`,
     `system-subpath`, `static-file-size`) inside declarative `def-app` clauses without `#.(...)`."
    (if (and (consp form) (symbolp (first form))
             (member (string-upcase (symbol-name (first form)))
                     '("SECONDS" "BYTES" "MS" "KB" "MB" "SYSTEM-SUBPATH"
                       "RESOLVE-SYSTEM-SUBPATH" "STATIC-FILE-SIZE")
                     :test #'string=))
        (eval form)
        form))

  (defun %web-flags->bitmask (raw-flags)
    (cond
      ((null raw-flags) 0)
      ((integerp raw-flags) raw-flags)
      ((listp raw-flags)
       (reduce #'logior
               (mapcar (lambda (kw)
                         (case kw
                           (:csp-nonce    effect-server-web-internal:+mandrill-web-flag-csp-nonce+)
                           (:hsts         effect-server-web-internal:+mandrill-web-flag-hsts+)
                           (:compression  effect-server-web-internal:+mandrill-web-flag-compression+)
                           (:cors         effect-server-web-internal:+mandrill-web-flag-cors+)
                           (:etag         effect-server-web-internal:+mandrill-web-flag-etag+)
                           (:output-cache effect-server-web-internal:+mandrill-web-flag-output-cache+)
                           (otherwise (%config-error "Unknown :web :flags keyword ~S" kw))))
                       raw-flags)
               :initial-value 0))
      (t (%config-error "Invalid :web :flags value ~S" raw-flags))))

  (defun %normalize-comma-list-string (val context)
    (cond
      ((stringp val) val)
      ((keywordp val) (string-upcase (symbol-name val)))
      ((listp val)
       (format nil "~{~A~^,~}"
               (mapcar (lambda (x)
                         (cond
                           ((stringp x) x)
                           ((keywordp x) (symbol-name x))
                           (t (princ-to-string x))))
                       val)))
      (t (%config-error "~A expects a string or list of strings/keywords, got ~S" context val))))

  (defun %maintenance-mode->code (kw)
    (case kw
      (:open      0)
      (:read-only 1)
      (:draining  2)
      (otherwise (%config-error ":web :maintenance-mode must be :open, :read-only, or :draining, got ~S" kw))))

  (defun %validate-loopback-bind-addr (addr)
    (unless (and (stringp addr) (plusp (length addr)))
      (%config-error ":web :prometheus-bind-addr must be a non-empty string, got ~S" addr))
    (let* ((is-loopback
             (or (and (>= (length addr) 10) (string= addr "127.0.0.1:" :end1 10))
                 (and (>= (length addr) 6)  (string= addr "[::1]:" :end1 6))
                 (and (>= (length addr) 10) (string-equal addr "localhost:" :end1 10))))
           (colon-pos (position #\: addr :from-end t))
           (port-str (when (and colon-pos (< (1+ colon-pos) (length addr)))
                       (subseq addr (1+ colon-pos))))
           (port (when (and port-str (every #'digit-char-p port-str))
                   (ignore-errors (parse-integer port-str))))
           (port-valid-p (and (integerp port) (>= port 1) (<= port 65535))))
      (unless (mandrill-formal-kernels:validate-loopback-exposure-p
               (not (null is-loopback)) (not (null port-valid-p)))
        (%config-error ":web :prometheus-bind-addr ~S rejected by ACL2 Domain 19 loopback validator (must be 127.0.0.1:<port>, [::1]:<port>, or localhost:<port>)" addr))
      addr))

  (defun %parse-web-config-clause (opts)
    (unless (evenp (length opts))
      (%config-error ":web expects a keyword plist, got ~S" opts))
    (let ((flags 0) (hsts 0) (has-hsts-max-age nil)
          (max-body 0) (csp "") (cors "") (static-dir "") (def-loc "")
          (hsts-include-subdomains nil) (hsts-preload nil)
          (cors-credentials nil) (cors-methods "") (has-cors-methods nil)
          (cors-headers "") (cors-max-age-secs 0)
          (compression-level 0)
          (maintenance-mode nil) (has-maintenance-mode nil)
          (prometheus-bind-addr nil)
          (has-policy-v2 nil) (has-cors-opts nil))
      (loop for (k v) on opts by #'cddr do
        (case k
          (:flags        (setf flags (%web-flags->bitmask v)))
          (:hsts-max-age
           (let ((n (%eval-comptime-data-expr v)))
             (unless (and (integerp n) (>= n 0))
               (%config-error ":web :hsts-max-age must be an integer >= 0, got ~S" v))
             (setf hsts n has-hsts-max-age t)))
          (:hsts-include-subdomains
           (setf hsts-include-subdomains (effect-internal:opt-true-p v) has-policy-v2 t))
          (:hsts-preload
           (setf hsts-preload (effect-internal:opt-true-p v) has-policy-v2 t))
          (:max-body     (setf max-body (%eval-comptime-data-expr v)))
          (:csp
           (setf csp (if (and (consp v) (keywordp (first v)))
                         (effect-server-web::%compile-csp-plist v)
                         (%eval-comptime-data-expr v))))
          (:cors         (setf cors (%eval-comptime-data-expr v)))
          (:cors-credentials
           (setf cors-credentials (effect-internal:opt-true-p v) has-policy-v2 t has-cors-opts t))
          (:cors-methods
           (setf cors-methods (%normalize-comma-list-string (%eval-comptime-data-expr v) ":web :cors-methods")
                 has-cors-methods t has-policy-v2 t has-cors-opts t))
          (:cors-headers
           (setf cors-headers (%normalize-comma-list-string (%eval-comptime-data-expr v) ":web :cors-headers")
                 has-policy-v2 t has-cors-opts t))
          (:cors-max-age-secs
           (let ((n (%eval-comptime-data-expr v)))
             (unless (and (integerp n) (>= n 0))
               (%config-error ":web :cors-max-age-secs must be an integer >= 0, got ~S" v))
             (setf cors-max-age-secs n has-policy-v2 t has-cors-opts t)))
          (:compression-level
           (let ((n (%eval-comptime-data-expr v)))
             (unless (integerp n)
               (%config-error ":web :compression-level must be an integer, got ~S" v))
             (setf compression-level n has-policy-v2 t)))
          (:maintenance-mode
           (setf maintenance-mode (%maintenance-mode->code v) has-maintenance-mode t))
          (:prometheus-bind-addr
           (setf prometheus-bind-addr (%validate-loopback-bind-addr (%eval-comptime-data-expr v))))
          (:static-dir   (setf static-dir (%eval-comptime-data-expr v)))
          (:default-locale
           (setf def-loc (if (or (keywordp v) (and (stringp v) (plusp (length v))))
                             (effect-server-web:canonicalize-bcp47-keyword v)
                             (princ-to-string v))))
          (otherwise (%config-error "Unknown :web option ~S (allowed: :flags :hsts-max-age :hsts-include-subdomains :hsts-preload :max-body :csp :cors :cors-credentials :cors-methods :cors-headers :cors-max-age-secs :compression-level :maintenance-mode :prometheus-bind-addr :static-dir :default-locale)" k))))
      ;; ACL2 Domain 19 validation
      (unless (mandrill-formal-kernels:web-feature-flags-valid-p flags)
        (%config-error ":web :flags ~S rejected by ACL2 Domain 19 validator" flags))
      (when (or hsts-include-subdomains hsts-preload (and has-hsts-max-age (> hsts 0)))
        (unless (mandrill-formal-kernels:validate-hsts-policy-p
                 hsts (not (null hsts-include-subdomains)) (not (null hsts-preload)))
          (%config-error ":web HSTS policy (max-age=~D include-subdomains=~S preload=~S) rejected by ACL2 Domain 19 validator"
                         hsts hsts-include-subdomains hsts-preload)))
      (when has-cors-opts
        (let* ((wild-origin (and (stringp cors) (not (null (search "*" cors)))))
               (eff-methods (if has-cors-methods cors-methods "GET,HEAD,POST,PUT,PATCH,DELETE,OPTIONS"))
               (methods-nonempty (plusp (length (string-trim '(#\Space #\Tab #\,) eff-methods))))
               (wild-method (and (stringp cors-methods) (not (null (search "*" cors-methods)))))
               (wild-header (and (stringp cors-headers) (not (null (search "*" cors-headers))))))
          (unless (mandrill-formal-kernels:validate-cors-policy-p
                   (not (null wild-origin))
                   (not (null cors-credentials))
                   (not (null methods-nonempty))
                   (not (null wild-method))
                   (not (null wild-header))
                   nil
                   cors-max-age-secs)
            (%config-error ":web CORS policy rejected by ACL2 Domain 19 validator (credentials=~S origin=~S methods=~S headers=~S max-age=~D)"
                           cors-credentials cors cors-methods cors-headers cors-max-age-secs))))
      (when has-maintenance-mode
        (unless (mandrill-formal-kernels:validate-maintenance-config-p
                 maintenance-mode (effect:seconds 1 m))
          (%config-error ":web :maintenance-mode ~S rejected by ACL2 Domain 19 validator" maintenance-mode)))
      (append
       (list :feature-flags flags :hsts-max-age-secs hsts :max-body-bytes max-body
             :csp-policy csp :cors-origin cors :static-dir static-dir :default-locale def-loc)
       (when has-policy-v2
         (list :has-policy-v2 t
               :hsts-include-subdomains (not (null hsts-include-subdomains))
               :hsts-preload (not (null hsts-preload))
               :cors-credentials (not (null cors-credentials))
               :cors-methods cors-methods
               :cors-headers cors-headers
               :cors-max-age-secs cors-max-age-secs
               :compression-level compression-level))
       (when has-maintenance-mode
         (list :maintenance-mode maintenance-mode))
       (when prometheus-bind-addr
         (list :prometheus-bind-addr prometheus-bind-addr)))))

  (defun %parse-server-config-clause (opts)
    "Parse and eagerly validate `(:server ...)` via ACL2 Domain 18 `validate-prepared-server-config`
     and `validate-websocket-options`."
    (unless (evenp (length opts))
      (%config-error ":server expects a keyword plist, got ~S" opts))
    (let ((protocols effect-server-internal:+mandrill-http-proto-http1-and-2+)
          (has-h1-limits nil) (h1-max-headers 0) (h1-read-buf (mandrill-formal-kernels:srv-http1-min-read-buffer-bytes))
          (has-h1-hdr-timeout nil) (h1-hdr-timeout-ms 0)
          (has-h2-limits nil) (h2-max-hdr-list (effect:bytes 16 kb))
          (h2-max-frame (mandrill-formal-kernels:srv-http2-min-frame-bytes))
          (h2-stream-win (effect:bytes 64 kb)) (h2-conn-win (effect:bytes 64 kb))
          (h2-max-send (effect:bytes 256 kb))
          (has-first-head nil) (first-head-ms nil)
          (has-idle nil) (idle-ms nil)
          (body-frames 64) (body-chunk-bytes (effect:bytes 64 kb))
          (drain-timeout-ms (effect:ms 2 s))
          (has-overload nil) (overload-status 503)
          (has-ws nil)
          (ws-max-frame (effect:bytes 64 kb))
          (ws-max-msg (effect:bytes 64 kb))
          (ws-close-ms (effect:ms 2 s)))
      (loop for (k v) on opts by #'cddr do
        (case k
          (:protocols
           (setf protocols
                 (case v
                   (:http1        effect-server-internal:+mandrill-http-proto-http1+)
                   (:http2        effect-server-internal:+mandrill-http-proto-http2+)
                   (:http1-and-2  effect-server-internal:+mandrill-http-proto-http1-and-2+)
                   (otherwise (%config-error ":server :protocols must be :http1, :http2, or :http1-and-2, got ~S" v)))))
          (:h1-max-headers
           (setf h1-max-headers (%eval-comptime-data-expr v) has-h1-limits t))
          (:h1-read-buffer-bytes
           (setf h1-read-buf (%eval-comptime-data-expr v) has-h1-limits t))
          (:h1-header-timeout-ms
           (setf h1-hdr-timeout-ms (%eval-comptime-data-expr v) has-h1-hdr-timeout t))
          (:h2-max-header-list-bytes
           (setf h2-max-hdr-list (%eval-comptime-data-expr v) has-h2-limits t))
          (:h2-max-frame-bytes
           (setf h2-max-frame (%eval-comptime-data-expr v) has-h2-limits t))
          (:h2-stream-window-bytes
           (setf h2-stream-win (%eval-comptime-data-expr v) has-h2-limits t))
          (:h2-connection-window-bytes
           (setf h2-conn-win (%eval-comptime-data-expr v) has-h2-limits t))
          (:h2-max-send-buffer-bytes
           (setf h2-max-send (%eval-comptime-data-expr v) has-h2-limits t))
          (:first-head-timeout-ms
           (setf first-head-ms (%eval-comptime-data-expr v) has-first-head t))
          (:idle-timeout-ms
           (setf idle-ms (%eval-comptime-data-expr v) has-idle t))
          (:body-frames
           (setf body-frames (%eval-comptime-data-expr v)))
          (:body-chunk-bytes
           (setf body-chunk-bytes (%eval-comptime-data-expr v)))
          (:drain-timeout-ms
           (let ((n (%eval-comptime-data-expr v)))
             (unless (and (integerp n) (>= n 0))
               (%config-error ":server :drain-timeout-ms must be an integer >= 0, got ~S" v))
             (setf drain-timeout-ms n)))
          (:overload-status
           (setf overload-status (%eval-comptime-data-expr v) has-overload t))
          (:ws-max-frame-bytes
           (setf ws-max-frame (%eval-comptime-data-expr v) has-ws t))
          (:ws-max-message-bytes
           (setf ws-max-msg (%eval-comptime-data-expr v) has-ws t))
          (:ws-close-timeout-ms
           (let ((n (%eval-comptime-data-expr v)))
             (unless (and (integerp n) (>= n 0))
               (%config-error ":server :ws-close-timeout-ms must be an integer >= 0, got ~S" v))
             (setf ws-close-ms n has-ws t)))
          (otherwise
           (%config-error "Unknown :server option ~S (allowed: :protocols :h1-max-headers :h1-read-buffer-bytes :h1-header-timeout-ms :h2-max-header-list-bytes :h2-max-frame-bytes :h2-stream-window-bytes :h2-connection-window-bytes :h2-max-send-buffer-bytes :first-head-timeout-ms :idle-timeout-ms :body-frames :body-chunk-bytes :drain-timeout-ms :overload-status :ws-max-frame-bytes :ws-max-message-bytes :ws-close-timeout-ms)" k))))
      (let ((check (mandrill-formal-kernels:validate-prepared-server-config
                    protocols
                    has-h1-limits h1-max-headers h1-read-buf
                    has-h1-hdr-timeout h1-hdr-timeout-ms
                    has-h2-limits h2-max-hdr-list h2-max-frame h2-stream-win h2-conn-win h2-max-send
                    nil 0 0
                    first-head-ms idle-ms
                    body-frames body-chunk-bytes
                    0 0 0 0 0 0
                    nil 0
                    overload-status)))
        (unless (eq (first check) :ok)
          (%config-error ":server config rejected by ACL2 Domain 18 validator (~S)" (second check))))
      (when has-ws
        (let ((ws-check (mandrill-formal-kernels:validate-websocket-options
                         (effect:bytes 64 kb) (effect:bytes 64 kb) (effect:bytes 256 kb)
                         ws-max-frame ws-max-msg (effect:bytes 64 kb) nil)))
          (unless (eq (first ws-check) :ok)
            (%config-error ":server WebSocket options rejected by ACL2 Domain 18 validator (~S)" (second ws-check)))))
      (list :protocols protocols
            :has-http1-limits has-h1-limits
            :http1-max-headers h1-max-headers
            :http1-read-buffer-bytes h1-read-buf
            :has-http1-header-timeout has-h1-hdr-timeout
            :http1-header-timeout-ms h1-hdr-timeout-ms
            :has-http2-limits has-h2-limits
            :http2-max-header-list-bytes h2-max-hdr-list
            :http2-max-frame-bytes h2-max-frame
            :http2-stream-window-bytes h2-stream-win
            :http2-connection-window-bytes h2-conn-win
            :http2-max-send-buffer-bytes h2-max-send
            :has-first-head-timeout has-first-head
            :first-head-timeout-ms (or first-head-ms 0)
            :has-idle-timeout has-idle
            :idle-timeout-ms (or idle-ms 0)
            :body-frames body-frames
            :body-chunk-bytes body-chunk-bytes
            :drain-timeout-ms drain-timeout-ms
            :has-overload-reply has-overload
            :overload-status overload-status
            :has-ws-options has-ws
            :ws-max-frame-bytes ws-max-frame
            :ws-max-message-bytes ws-max-msg
            :ws-close-timeout-ms ws-close-ms)))

  (defun %parse-html-config-clause (opts)
    "Parse and eagerly validate `(:html ...)` via positive-integer checks and ACL2 Domain 22
     `hsusp-chunk-slot-demand`."
    (unless (evenp (length opts))
      (%config-error ":html expects a keyword plist, got ~S" opts))
    (let ((max-streams 4)
          (max-suspense 2)
          (max-boundaries 4)
          (max-prefix (effect:bytes 16 kb))
          (max-suffix (effect:bytes 4 kb))
          (max-chunk (effect:bytes 64 kb))
          (max-sse (effect:bytes 16 kb))
          (panic-bytes (effect:bytes 256 b)))
      (flet ((req-pos (key val)
               (let ((n (%eval-comptime-data-expr val)))
                 (unless (and (integerp n) (> n 0))
                   (%config-error ":html ~S must be a positive integer (> 0), got ~S" key val))
                 n)))
        (loop for (k v) on opts by #'cddr do
          (case k
            (:max-concurrent-streams      (setf max-streams (req-pos k v)))
            (:max-concurrent-suspense     (setf max-suspense (req-pos k v)))
            (:max-boundaries-per-suspense (setf max-boundaries (req-pos k v)))
            (:max-prefix-bytes            (setf max-prefix (req-pos k v)))
            (:max-suffix-bytes            (setf max-suffix (req-pos k v)))
            (:max-chunk-bytes             (setf max-chunk (req-pos k v)))
            (:max-sse-frame-bytes         (setf max-sse (req-pos k v)))
            (:panic-message-bytes         (setf panic-bytes (req-pos k v)))
            (otherwise
             (%config-error "Unknown :html option ~S (allowed: :max-concurrent-streams :max-concurrent-suspense :max-boundaries-per-suspense :max-prefix-bytes :max-suffix-bytes :max-chunk-bytes :max-sse-frame-bytes :panic-message-bytes)" k)))))
      (let ((check (mandrill-formal-kernels:validate-html-runtime-config
                    max-streams max-suspense max-boundaries
                    max-prefix max-suffix max-chunk max-sse panic-bytes)))
        (unless (eq (first check) :ok)
          (%config-error ":html config rejected by ACL2 Domain 22 validator (~S)" (second check))))
      (list :max-concurrent-streams max-streams
            :max-concurrent-suspense max-suspense
            :max-boundaries-per-suspense max-boundaries
            :max-prefix-bytes max-prefix
            :max-suffix-bytes max-suffix
            :max-chunk-bytes max-chunk
            :max-sse-frame-bytes max-sse
            :panic-message-bytes panic-bytes)))

  (defun %parse-db-config-clause (opts)
    (unless (evenp (length opts))
      (%config-error ":db expects a keyword plist, got ~S" opts))
    (let ((tx nil) (has-tx nil)
          (retries nil) (has-retries nil)
          (read-only-safe nil) (has-ro nil)
          (max-conns nil)
          (min-conns 0)
          (busy-timeout-ms (effect:ms 5 s))
          (acquire-timeout-ms 0)
          (idle-timeout-ms 0)
          (max-lifetime-ms 0)
          (read-only nil)
          (encryption-cipher "")
          (encryption-hexkey "")
          (sync-remote-url "")
          (log-statements nil)
          (log-slow-statements nil)
          (has-extended nil))
      (flet ((req-nonneg (key val)
               (let ((n (%eval-comptime-data-expr val)))
                 (unless (and (integerp n) (>= n 0))
                   (%config-error ":db ~S must be an integer >= 0, got ~S" key val))
                 n))
             (req-str (key val)
               (let ((s (%eval-comptime-data-expr val)))
                 (unless (stringp s)
                   (%config-error ":db ~S must be a string, got ~S" key val))
                 s)))
        (loop for (k v) on opts by #'cddr do
          (case k
            (:tx
             (unless (member v '(:concurrent :deferred :immediate :exclusive) :test #'eq)
               (%config-error ":db :tx must be :concurrent, :deferred, :immediate, or :exclusive, got ~S" v))
             (setf tx v has-tx t))
            (:retries
             (unless (and (integerp v) (>= v 1))
               (%config-error ":db :retries must be an integer >= 1, got ~S" v))
             (setf retries v has-retries t))
            (:read-only-safe
             (setf read-only-safe (effect-internal:opt-true-p v) has-ro t))
            (:max-connections
             (let ((mc (%eval-comptime-data-expr v)))
               (unless (and (integerp mc) (>= mc 1))
                 (%config-error ":db :max-connections must be an integer >= 1, got ~S" v))
               (setf max-conns mc)))
            (:min-connections
             (setf min-conns (req-nonneg k v) has-extended t))
            (:busy-timeout-ms
             (setf busy-timeout-ms (req-nonneg k v) has-extended t))
            (:acquire-timeout-ms
             (setf acquire-timeout-ms (req-nonneg k v) has-extended t))
            (:idle-timeout-ms
             (setf idle-timeout-ms (req-nonneg k v) has-extended t))
            (:max-lifetime-ms
             (setf max-lifetime-ms (req-nonneg k v) has-extended t))
            (:read-only
             (setf read-only (effect-internal:opt-true-p v) has-extended t))
            (:encryption-cipher
             (setf encryption-cipher (req-str k v) has-extended t))
            (:encryption-hexkey
             (setf encryption-hexkey (req-str k v) has-extended t))
            (:sync-remote-url
             (setf sync-remote-url (req-str k v) has-extended t))
            (:log-statements
             (setf log-statements (effect-internal:opt-true-p v) has-extended t))
            (:log-slow-statements
             (setf log-slow-statements (effect-internal:opt-true-p v) has-extended t))
            (otherwise
             (%config-error "Unknown :db option ~S (allowed: :tx :retries :read-only-safe :max-connections :min-connections :busy-timeout-ms :acquire-timeout-ms :idle-timeout-ms :max-lifetime-ms :read-only :encryption-cipher :encryption-hexkey :sync-remote-url :log-statements :log-slow-statements)" k)))))
      (unless has-tx (%config-error ":db requires explicit :tx (:concurrent/:deferred/:immediate/:exclusive)"))
      (unless has-retries (%config-error ":db requires explicit :retries (>= 1)"))
      (unless has-ro (%config-error ":db requires explicit :read-only-safe (True/False)"))
      ;; ACL2 Domain 20 pool/connect/encryption/sync validation
      (let* ((eff-max (or max-conns 4))
             (flags (logior
                     effect-sql-internal:+mandrill-sql-flag-foreign-keys+
                     (if read-only
                         effect-sql-internal:+mandrill-sql-flag-read-only+
                         (logior effect-sql-internal:+mandrill-sql-flag-create-if-missing+
                                 effect-sql-internal:+mandrill-sql-flag-mvcc+))
                     (if log-statements effect-sql-internal:+mandrill-sql-flag-log-statements+ 0)
                     (if log-slow-statements effect-sql-internal:+mandrill-sql-flag-log-slow-statements+ 0)))
             (cipher-p (plusp (length encryption-cipher)))
             (hexkey-p (plusp (length encryption-hexkey)))
             (hexkey-valid-p (every (lambda (ch) (not (null (digit-char-p ch 16)))) encryption-hexkey))
             (sync-p (plusp (length sync-remote-url))))
        (unless (mandrill-formal-kernels:sqlcfg-validate-pool-config-p
                 t nil min-conns eff-max idle-timeout-ms max-lifetime-ms
                 flags 0 cipher-p hexkey-p hexkey-valid-p (length encryption-hexkey) sync-p)
          (%config-error ":db pool config rejected by ACL2 Domain 20 validator (min=~D max=~D idle=~D max-lifetime=~D read-only=~S cipher=~S sync=~S)"
                         min-conns eff-max idle-timeout-ms max-lifetime-ms read-only cipher-p sync-p)))
      (append (list :tx tx :retries retries :read-only-safe read-only-safe)
              (when max-conns (list :max-connections max-conns))
              (when has-extended
                (list :has-extended-config t
                      :min-connections min-conns
                      :busy-timeout-ms busy-timeout-ms
                      :acquire-timeout-ms acquire-timeout-ms
                      :idle-timeout-ms idle-timeout-ms
                      :max-lifetime-ms max-lifetime-ms
                      :read-only read-only
                      :encryption-cipher encryption-cipher
                      :encryption-hexkey encryption-hexkey
                      :sync-remote-url sync-remote-url
                      :log-statements log-statements
                      :log-slow-statements log-slow-statements)))))

  (defun %normalize-telemetry-log-format (val context)
    (let ((kw (cond
                ((keywordp val) val)
                ((stringp val) (intern (string-upcase val) "KEYWORD"))
                (t val))))
      (unless (member kw '(:text :json) :test #'eq)
        (%config-error "~A: :log-format must be :text or :json, got ~S" context val))
      kw))

  (defun %normalize-telemetry-exporter (val context)
    (let ((kw (cond
                ((keywordp val) val)
                ((stringp val) (intern (string-upcase val) "KEYWORD"))
                (t val))))
      (unless (member kw '(:ring-only :console :json :otlp) :test #'eq)
        (%config-error "~A: :exporter must be :ring-only, :console, :json, or :otlp, got ~S" context val))
      kw))

  (defun %normalize-telemetry-log-routing (val context)
    (let ((kw (cond
                ((keywordp val) val)
                ((stringp val) (intern (string-upcase val) "KEYWORD"))
                (t val))))
      (unless (member kw '(:native-events-as-logs :effect-logs-only) :test #'eq)
        (%config-error "~A: :log-routing must be :native-events-as-logs or :effect-logs-only, got ~S" context val))
      kw))

  (defun %parse-telemetry-config-clause (opts app-name)
    "Parse and eagerly validate `(:telemetry ...)` via ACL2 Domain 14 `validate-telemetry-config`."
    (unless (evenp (length opts))
      (%config-error ":telemetry expects a keyword plist, got ~S" opts))
    (let ((service-name (string-downcase (string-trim '(#\*) (symbol-name app-name))))
          (log-filter "")
          (trace-event-ring nil)
          (console-output nil)
          (log-format :text)
          (exporter :ring-only)
          (otlp-endpoint "")
          (log-routing :native-events-as-logs)
          (shutdown-budget-ms effect-otel-internal:+default-otel-shutdown-budget-ms+)
          (batch-queue effect-otel-internal:+default-otel-batch-queue+)
          (batch-size effect-otel-internal:+default-otel-batch-size+))
      (loop for (k v) on opts by #'cddr do
        (case k
          (:service-name
           (let ((s (%eval-comptime-data-expr v)))
             (unless (and (stringp s) (plusp (length s)))
               (%config-error ":telemetry :service-name must be a non-empty string, got ~S" v))
             (setf service-name s)))
          (:log-filter
           (let ((s (%eval-comptime-data-expr v)))
             (unless (stringp s)
               (%config-error ":telemetry :log-filter must be a string, got ~S" v))
             (setf log-filter s)))
          (:trace-event-ring
           (setf trace-event-ring (effect-internal:opt-true-p v)))
          (:console-output
           (setf console-output (effect-internal:opt-true-p v)))
          (:log-format
           (setf log-format (%normalize-telemetry-log-format v ":telemetry")))
          (:exporter
           (setf exporter (%normalize-telemetry-exporter v ":telemetry")))
          (:otlp-endpoint
           (let ((s (%eval-comptime-data-expr v)))
             (unless (stringp s)
               (%config-error ":telemetry :otlp-endpoint must be a string, got ~S" v))
             (let ((ep-check (mandrill-formal-kernels:validate-otlp-exporter-endpoint :ring-only s)))
               (unless (eq (first ep-check) :ok)
                 (%config-error ":telemetry :otlp-endpoint rejected by ACL2 validator (~S): ~S"
                                (second ep-check) s))
               (setf otlp-endpoint (second ep-check)))))
          (:log-routing
           (setf log-routing (%normalize-telemetry-log-routing v ":telemetry")))
          (:shutdown-budget-ms
           (let ((n (%eval-comptime-data-expr v)))
             (unless (and (integerp n) (> n 0))
               (%config-error ":telemetry :shutdown-budget-ms must be an integer > 0, got ~S" v))
             (setf shutdown-budget-ms n)))
          (:batch-queue
           (let ((n (%eval-comptime-data-expr v)))
             (unless (and (integerp n) (>= n 1))
               (%config-error ":telemetry :batch-queue must be an integer >= 1, got ~S" v))
             (setf batch-queue n)))
          (:batch-size
           (let ((n (%eval-comptime-data-expr v)))
             (unless (and (integerp n) (>= n 1))
               (%config-error ":telemetry :batch-size must be an integer >= 1, got ~S" v))
             (setf batch-size n)))
          (otherwise
           (%config-error "Unknown :telemetry option ~S (allowed: :service-name :log-filter :trace-event-ring :console-output :log-format :exporter :otlp-endpoint :log-routing :shutdown-budget-ms :batch-queue :batch-size)" k))))
      (let ((check (mandrill-formal-kernels:validate-telemetry-config
                    service-name log-filter log-routing exporter
                    shutdown-budget-ms batch-queue batch-size
                    effect-otel-internal:+default-otel-record-bytes+
                    effect-otel-internal:+default-otel-max-concurrent-exports+
                    effect-otel-internal:+default-otel-metric-interval-ms+
                    effect-otel-internal:+default-otel-metric-series+))
            (ep-check (mandrill-formal-kernels:validate-otlp-exporter-endpoint
                       exporter otlp-endpoint)))
        (unless (eq (first check) :ok)
          (%config-error ":telemetry config rejected by ACL2 validator (~S)" (second check)))
        (unless (eq (first ep-check) :ok)
          (%config-error ":telemetry :otlp-endpoint rejected by ACL2 validator (~S)"
                         (second ep-check)))
        (setf otlp-endpoint (second ep-check)))
      (list :service-name service-name
            :log-filter log-filter
            :trace-event-ring trace-event-ring
            :console-output console-output
            :log-format log-format
            :exporter exporter
            :otlp-endpoint otlp-endpoint
            :log-routing log-routing
            :shutdown-budget-ms shutdown-budget-ms
            :batch-queue batch-queue
            :batch-size batch-size)))

  (defun %head-name-eq (form expected)
    (and (consp form) (symbolp (first form)) (string-equal (symbol-name (first form)) expected)))

  (defun %is-cms-extension-symbol-p (sym)
    (and (symbolp sym) (string-equal (symbol-name sym) "MER-EXTENSION")
         (let ((pkg (symbol-package sym))) (and pkg (string-equal (package-name pkg) "EFFECT-CMS")))))

  (defun %is-d19-auth-module-symbol-p (sym)
    (and (symbolp sym) (string-equal (symbol-name sym) "D19-AUTH-ROUTES")
         (let ((pkg (symbol-package sym)))
           (and pkg (or (string-equal (package-name pkg) "EFFECT-SERVER-IDENTITY")
                        (string-equal (package-name pkg) "EFFECT-IDENTITY"))))))

  (defun %route-flags->bitmask (raw-flags)
    (cond
      ((null raw-flags) 0)
      ((integerp raw-flags) raw-flags)
      ((listp raw-flags)
       (reduce #'logior
               (mapcar (lambda (kw)
                         (case kw
                           (:none      0)
                           (:traversal effect-server-internal:+mandrill-route-flag-traverse+)
                           (:websocket effect-server-internal:+mandrill-route-flag-websocket+)
                           (otherwise (%config-error "Unknown :route :flags keyword ~S (allowed: :traversal :websocket)" kw))))
                       raw-flags)
               :initial-value 0))
      (t (%config-error "Invalid :route :flags value ~S" raw-flags))))

  (defun %register-route-entry! (state name pattern opts prefix level)
    (multiple-value-bind (full-pat sig params comptime-flags)
        (%parse-route-pattern-via-rust prefix pattern)
      (let* ((rname (%canonical-simple-name name "Route"))
             (method (%canonical-method (getf opts :method)))
             (base-flags (%route-flags->bitmask (getf opts :flags)))
             (auto-trav (if (plusp (logand comptime-flags effect-server-internal:+comptime-route-flag-wildcard+))
                            effect-server-internal:+mandrill-route-flag-traverse+
                            0)))
        (push (list :name rname :pattern full-pat :signature sig :method method :params params
                    :factory (getf opts :factory) :pregenerator (getf opts :pregenerator)
                    :predicates (getf opts :predicates)
                    :flags (logior base-flags auto-trav) :level level)
              (%cfg-state-routes state)))))

  (defun %normalize-view-perm-value (raw)
    (cond
      ((eq raw :%inherit%) raw)
      ((%permission-is-anonymous-p raw) :no-permission-required)
      (t (%canonical-permission-config-name raw))))

  (defun %normalize-mer-mw-list (raw)
    (effect-ring::%normalize-mw-list raw))

  (defun %register-view-entry! (state opts level)
    (unless (and (listp opts) (evenp (length opts)))
      (%config-error ":view expects keyword arguments, got ~S" opts))
    (let* ((rname (let ((r (getf opts :route-name))) (when r (%canonical-simple-name r "View :route"))))
           (renderer (let ((rn (getf opts :renderer))) (when rn (%canonical-simple-name rn "View :renderer"))))
           (perm (cond
                   ((effect-internal:opt-true-p (getf opts :public)) :no-permission-required)
                   ((member :permission opts) (%normalize-view-perm-value (getf opts :permission)))
                   (t :%inherit%)))
           (has-csrf (not (null (member :csrf opts))))
           (req-csrf (effect-internal:opt-true-p (getf opts :csrf)))
           (mws (append *mer-scope-middlewares*
                        (%normalize-mer-mw-list (getf opts :middleware))))
           (http-cache (when (member :http-cache opts)
                         (let ((raw-hc (getf opts :http-cache)))
                           (if (and (consp raw-hc) (keywordp (first raw-hc)))
                               (loop for (hk hv) on raw-hc by #'cddr
                                     nconc (list hk (if (eq hk :seconds) (%eval-comptime-data-expr hv) hv)))
                               (%eval-comptime-data-expr raw-hc))))))
      (push (list :route-name rname :context-name (getf opts :context)
                  :view-name (or (getf opts :name) "") :renderer renderer
                  :permission perm :require-csrf req-csrf
                  :has-require-csrf has-csrf
                  :middleware mws
                  :http-cache-secs http-cache :predicates (getf opts :predicates)
                  :handler (getf opts :handler) :level level)
            (%cfg-state-views state))))

  (defun %register-tween-entry! (state name opts level)
    (unless (and (listp opts) (evenp (length opts)))
      (%config-error ":tweens entry expects keyword arguments, got ~S" opts))
    (push (list :name (%canonical-tween-name name)
                :over (%as-name-list (getf opts :over) #'%canonical-tween-name)
                :under (%as-name-list (getf opts :under) #'%canonical-tween-name)
                :factory (getf opts :factory) :level level)
          (%cfg-state-tweens state)))

  (defun %register-deriver-entry! (state name opts level)
    (unless (and (listp opts) (evenp (length opts)))
      (%config-error ":view-derivers entry expects keyword arguments, got ~S" opts))
    (push (list :name (%canonical-deriver-name name)
                :over (%as-name-list (getf opts :over) #'%canonical-deriver-name)
                :under (%as-name-list (getf opts :under) #'%canonical-deriver-name)
                :fn (getf opts :fn) :level level)
          (%cfg-state-derivers state)))

  (defun %register-pipeline-entry! (state phase stage-form level)
    (unless (and (consp stage-form) (>= (length stage-form) 2))
      (%config-error "Malformed pipeline stage clause ~S" stage-form))
    (let* ((stage-name (%canonical-simple-name (second stage-form) "Pipeline stage"))
           (raw-opts (cddr stage-form))
           (raw-stage (substitute #\- #\_ stage-name))
           (opts (cond
                   ((and (string= raw-stage "set-header")
                         (>= (length raw-opts) 2)
                         (evenp (length raw-opts))
                         (not (member (first raw-opts) '(:key :value :order) :test #'eq)))
                    (list* :key (first raw-opts) :value (second raw-opts) (cddr raw-opts)))
                   (t raw-opts))))
      (unless (evenp (length opts))
        (%config-error "Pipeline stage ~S options must be a keyword plist, got ~S" stage-name opts))
      (push (list :phase phase :name stage-name :options opts :level level)
            (%cfg-state-pipeline state))))

  (defun %expand-include-module! (state mod-sym opts prefix level)
    (let* ((sub-prefix (or (getf opts :prefix) ""))
           (combined-prefix (if (plusp (length sub-prefix)) (%join-route-prefix prefix sub-prefix) prefix))
           (next-level (1+ level)))
      (unless (evenp (length opts))
        (%config-error ":includes module ~S options must be a keyword plist, got ~S" mod-sym opts))
      (cond
        ((%is-cms-extension-symbol-p mod-sym)
         (loop for (k nil) on opts by #'cddr do
           (unless (member k '(:prefix :extension :store :media-store :translations :layout) :test #'eq)
             (%config-error "Unknown :module cms:mer-extension option ~S (allowed: :prefix :extension :store :media-store :translations :layout)" k)))
         (let ((ext-desig    (getf opts :extension))
               (store-desig  (getf opts :store))
               (media-desig  (getf opts :media-store))
               (trans-desig  (getf opts :translations))
               (layout-desig (getf opts :layout)))
           (push (list :module mod-sym :route-prefix combined-prefix
                       :extension ext-desig :store store-desig
                       :media-store media-desig :translations trans-desig
                       :layout layout-desig
                       :level next-level)
                 (%cfg-state-cms-extensions state))
           (%register-route-entry! state "cms:dashboard" "/" '(:method :get) combined-prefix next-level)
           (pushnew "cms:dashboard:view" (%cfg-state-permissions state) :test #'string=)
           (when (and ext-desig store-desig)
             (%register-route-entry! state "cms:sitemap"    "/sitemap.xml"      '(:method :get)  combined-prefix next-level)
             (%register-route-entry! state "cms:collection" "/{kind}"           '(:method :any)  combined-prefix next-level)
             (%register-route-entry! state "cms:new"        "/{kind}/new"       '(:method :get)  combined-prefix next-level)
             (%register-route-entry! state "cms:item"       "/{kind}/{id}"      '(:method :any)  combined-prefix next-level)
             (%register-route-entry! state "cms:edit"       "/{kind}/{id}/edit" '(:method :get)  combined-prefix next-level)
             (%register-route-entry! state "cms:delete"     "/{kind}/{id}/delete" '(:method :post) combined-prefix next-level)
             (%register-view-entry! state
               (list :route-name "cms:dashboard" :permission "cms:dashboard:view"
                     :media-store media-desig
                     :handler (list :cms-view :dashboard ext-desig store-desig layout-desig media-desig))
               next-level)
             (%register-view-entry! state
               (list :route-name "cms:sitemap" :public t
                     :media-store media-desig
                     :handler (list :cms-view :sitemap ext-desig store-desig layout-desig media-desig))
               next-level)
             (%register-view-entry! state
               (list :route-name "cms:collection" :public t :predicates '((:method :get))
                     :media-store media-desig
                     :handler (list :cms-view :list ext-desig store-desig layout-desig media-desig))
               next-level)
             (%register-view-entry! state
               (list :route-name "cms:collection" :public t :csrf t :predicates '((:method :post))
                     :media-store media-desig
                     :handler (list :cms-view :create ext-desig store-desig layout-desig media-desig))
               next-level)
             (%register-view-entry! state
               (list :route-name "cms:new" :public t
                     :media-store media-desig
                     :handler (list :cms-view :new ext-desig store-desig layout-desig media-desig))
               next-level)
             (%register-view-entry! state
               (list :route-name "cms:item" :public t :predicates '((:method :get))
                     :media-store media-desig
                     :handler (list :cms-view :detail ext-desig store-desig layout-desig media-desig))
               next-level)
             (%register-view-entry! state
               (list :route-name "cms:item" :public t :csrf t :predicates '((:method :post))
                     :media-store media-desig
                     :handler (list :cms-view :update ext-desig store-desig layout-desig media-desig))
               next-level)
             (%register-view-entry! state
               (list :route-name "cms:edit" :public t
                     :media-store media-desig
                     :handler (list :cms-view :edit ext-desig store-desig layout-desig media-desig))
               next-level)
             (%register-view-entry! state
               (list :route-name "cms:delete" :public t :csrf t
                     :media-store media-desig
                     :handler (list :cms-view :delete ext-desig store-desig layout-desig media-desig))
               next-level))))
        ((%is-d19-auth-module-symbol-p mod-sym)
         (%register-route-entry! state "identity-signup" "/signup" '(:method :post) combined-prefix next-level)
         (%register-route-entry! state "identity-login"  "/login"  '(:method :post) combined-prefix next-level)
         (%register-route-entry! state "identity-logout" "/logout" '(:method :post) combined-prefix next-level)
         (%register-route-entry! state "identity-me"     "/me"     '(:method :get)  combined-prefix next-level)
         (%register-route-entry! state "identity-csrf"   "/csrf"   '(:method :post) combined-prefix next-level))
        ((and (symbolp mod-sym) (gethash mod-sym *mer-modules*))
         (dolist (clause (gethash mod-sym *mer-modules*))
           (%process-clause! state clause combined-prefix next-level)))
        (t (%config-error "Unknown module ~S in :includes (define it first with mer:def-module)"
                          mod-sym)))))

  (defun %merge-view-predicates (method accept extra-preds)
    "Merge method, :accept, and any extra :predicates into ONE uniform list of predicate clauses."
    (let ((clauses
            (cond
              ((null extra-preds) nil)
              ((and (consp extra-preds) (keywordp (first extra-preds)) (evenp (length extra-preds)))
               (loop for (k v) on extra-preds by #'cddr collect (list k v)))
              ((and (consp extra-preds) (every #'consp extra-preds))
               (copy-list extra-preds))
              (t (list extra-preds)))))
      (when (and accept (not (find :accept clauses :key #'car :test #'eq)))
        (push (list :accept accept) clauses))
      (when (and method (not (eq method :any)) (not (find :method clauses :key #'car :test #'eq)))
        (push (list :method method) clauses))
      clauses))

  (defun %process-view-spec! (state enclosing-route args level)
    "Parse ONE canonical data-driven view form:
       (:view [:route rname] [:get|:post|...] handler [:public True | :permission :p]
              [:csrf True|False] [:accept \"text/html\"] [:renderer :markdown]
              [:context \"CmsNode\"] [:name \"edit\"] [:http-cache ...] [:predicates (...)])"
    (let ((tail args)
          (rname enclosing-route)
          (method nil)
          (handler nil))
      (when (and (null enclosing-route) (consp tail) (eq (first tail) :route))
        (setf rname (second tail)
              tail  (cddr tail)))
      (when (and (consp tail) (keywordp (first tail))
                 (member (first tail) *route-method-keywords* :test #'eq))
        (setf method (pop tail)))
      (when (and (consp tail) (not (keywordp (first tail))))
        (setf handler (pop tail)))
      (unless (evenp (length tail))
        (%config-error ":view ~S options must be a keyword plist, got ~S" (or rname handler) tail))
      (let ((view-opts (list :route-name rname :handler handler))
            (accept nil)
            (extra-preds nil)
            (mws nil))
        (loop for (k v) on tail by #'cddr do
          (case k
            (:route
             (when enclosing-route
               (%config-error "Nested :view inside (:route ~S ...) must not specify :route" enclosing-route))
             (setf (getf view-opts :route-name) v))
            (:public     (setf (getf view-opts :public) v))
            (:permission (setf (getf view-opts :permission) v))
            (:role       (setf mws (append mws (list `(effect-ring:wrap-role ,(effect-ring-internal:normalize-auth-name v nil))))))
            (:middleware (setf mws (append mws (%normalize-mer-mw-list v))))
            (:csrf       (setf (getf view-opts :csrf) v))
            (:renderer   (setf (getf view-opts :renderer) v))
            (:http-cache (setf (getf view-opts :http-cache) v))
            (:context    (setf (getf view-opts :context) v))
            (:name       (setf (getf view-opts :name) v))
            (:accept     (setf accept v))
            (:predicates (setf extra-preds v))
            (otherwise
             (%config-error "Unknown :view option ~S (allowed: :route :public :permission :role :middleware :csrf :renderer :http-cache :context :name :accept :predicates)" k))))
        (when mws
          (setf (getf view-opts :middleware) mws))
        (let ((merged-preds (%merge-view-predicates method accept extra-preds)))
          (when merged-preds
            (setf (getf view-opts :predicates) merged-preds)))
        (%register-view-entry! state view-opts level)
        method)))

  (defun %infer-route-method (explicit-method nested-methods)
    (cond
      (explicit-method explicit-method)
      ((null nested-methods) :get)
      (t
       (let ((uniq (remove-duplicates (remove nil nested-methods) :test #'eq)))
         (cond
           ((null uniq) :get)
           ((= (length uniq) 1) (first uniq))
           (t :any))))))

  (defun %process-inline-route! (state args prefix level)
    "Parse ONE unified data-driven `(:route ...)` form supporting single views,
     multi-method/multi-accept views, and traversal named views:
       (:route :home \"/\" :get home-view :public True)
       (:route :orders \"/orders\"
         (:view :get  list-orders-view :permission :orders.read)
         (:view :post place-order-view :permission :orders.place :csrf True))
       (:route :wiki-traverse \"/wiki/*traverse\" :flags (:traversal)
         (:view :get wiki-index-view :context \"CmsRoot\" :name \"\" :permission :view) ...)"
    (unless (>= (length args) 2)
      (%config-error ":route expects (:route name pattern ...), got ~S" args))
    (let* ((rname (first args))
           (pattern (second args))
           (tail (cddr args))
           (explicit-method nil)
           (handler nil)
           (nested-views nil)
           (rest-opts nil))
      (when (and tail (keywordp (first tail))
                 (member (first tail) *route-method-keywords* :test #'eq))
        (setf explicit-method (pop tail)))
      (when (and tail (not (keywordp (first tail)))
                 (not (and (consp (first tail)) (eq (caar tail) :view))))
        (setf handler (pop tail)))
      (loop while tail do
        (cond
          ((and (consp (first tail)) (eq (caar tail) :view))
           (push (cdr (pop tail)) nested-views))
          ((keywordp (first tail))
           (when (null (cdr tail))
             (%config-error ":route ~S option ~S is missing its value" rname (first tail)))
           (let ((k (pop tail)) (v (pop tail)))
             (push k rest-opts)
             (push v rest-opts)))
          (t
           (%config-error "Unexpected form ~S inside (:route ~S ...)" (first tail) rname))))
      (setf nested-views (nreverse nested-views)
            rest-opts    (nreverse rest-opts))
      (when (and handler nested-views)
        (%config-error ":route ~S cannot combine an inline handler with nested (:view ...) clauses" rname))
      (let ((route-flags nil) (route-factory nil) (route-pregen nil) (route-preds nil)
            (view-opts nil) (accept nil) (extra-preds nil) (route-mws nil))
        (loop for (k v) on rest-opts by #'cddr do
          (case k
            (:flags            (setf route-flags v))
            (:factory          (setf route-factory v))
            (:pregenerator     (setf route-pregen v))
            (:route-predicates (setf route-preds v))
            (:public           (setf (getf view-opts :public) v))
            (:permission       (setf (getf view-opts :permission) v))
            (:role             (setf route-mws (append route-mws (list `(effect-ring:wrap-role ,(effect-ring-internal:normalize-auth-name v nil))))))
            (:middleware       (setf route-mws (append route-mws (%normalize-mer-mw-list v))))
            (:csrf             (setf (getf view-opts :csrf) v))
            (:renderer         (setf (getf view-opts :renderer) v))
            (:http-cache       (setf (getf view-opts :http-cache) v))
            (:context          (setf (getf view-opts :context) v))
            (:name             (setf (getf view-opts :name) v))
            (:accept           (setf accept v))
            (:predicates       (setf extra-preds v))
            (otherwise
             (%config-error "Unknown :route option ~S on ~S (allowed: :flags :factory :pregenerator :route-predicates :public :permission :role :middleware :csrf :renderer :http-cache :context :name :accept :predicates)"
                            k rname))))
        (if nested-views
            (progn
              (when (or view-opts accept extra-preds)
                (%config-error ":route ~S with nested (:view ...) clauses must place view options on each (:view ...)" rname))
              (let* ((*mer-scope-middlewares* (append *mer-scope-middlewares* route-mws))
                     (nested-methods
                       (mapcar (lambda (vargs) (%process-view-spec! state rname vargs level))
                               nested-views)))
                (%register-route-entry!
                 state rname pattern
                 (list :method (%infer-route-method explicit-method nested-methods)
                       :factory route-factory :pregenerator route-pregen
                       :predicates route-preds :flags route-flags)
                 prefix level)))
            (let ((method (or explicit-method :get)))
              (%register-route-entry!
               state rname pattern
               (list :method method :factory route-factory :pregenerator route-pregen
                     :predicates route-preds :flags route-flags)
               prefix level)
              (when (or handler view-opts accept extra-preds route-mws)
                (when route-mws
                  (setf (getf view-opts :middleware) route-mws))
                (let ((full-vopts (list* :route-name rname :handler handler view-opts))
                      (merged (%merge-view-predicates method accept extra-preds)))
                  (when merged (setf (getf full-vopts :predicates) merged))
                  (%register-view-entry! state full-vopts level))))))))

  (defun %normalize-ws-headers (raw-hdrs)
    "Accept ONE canonical Clojure keyword plist `(:x-cafe-ws \"orders\")` for WebSocket handshake headers."
    (cond
      ((null raw-hdrs) nil)
      ((and (consp raw-hdrs) (keywordp (first raw-hdrs)) (evenp (length raw-hdrs)))
       (loop for (k v) on raw-hdrs by #'cddr
             collect (cons (string-downcase (symbol-name k)) (princ-to-string v))))
      (t (%config-error ":websocket :headers must be a keyword plist `(:x-foo \"bar\")`, got ~S" raw-hdrs))))

  (defun %process-websocket-clause! (state args prefix level)
    "Parse declarative `(:websocket :ws-name \"/ws/path\" :headers (...) :on-message #'fn [:on-connect #'fn] [:on-close #'fn])`."
    (unless (>= (length args) 2)
      (%config-error ":websocket expects (:websocket name pattern &key :headers :on-message :on-connect :on-close), got ~S" args))
    (let* ((raw-name (first args))
           (pattern  (second args))
           (opts     (cddr args))
           (rname    (%canonical-simple-name raw-name "WebSocket route")))
      (unless (evenp (length opts))
        (%config-error ":websocket ~S options must be a keyword plist, got ~S" raw-name opts))
      (let ((headers nil)
            (on-message nil)
            (on-connect nil)
            (on-close nil)
            (extra-flags nil)
            (predicates nil))
        (loop for (k v) on opts by #'cddr do
          (case k
            (:headers          (setf headers (%normalize-ws-headers v)))
            (:on-message       (setf on-message v))
            (:on-connect       (setf on-connect v))
            (:on-close         (setf on-close v))
            (:flags            (setf extra-flags v))
            (:route-predicates (setf predicates v))
            (otherwise
             (%config-error "Unknown :websocket option ~S (supported: :headers :on-message :on-connect :on-close :flags :route-predicates)" k))))
        (%register-route-entry! state raw-name pattern
                                (list :method :get
                                      :flags (if extra-flags
                                                 (cons :websocket (if (listp extra-flags) extra-flags (list extra-flags)))
                                                 '(:websocket))
                                      :predicates predicates)
                                prefix level)
        (%register-view-entry! state
          (list :route-name rname :public t
                :handler (list :ws-view headers on-connect on-message on-close))
          level)
        (push (list :name rname
                    :pattern (%join-route-prefix prefix pattern)
                    :headers headers
                    :on-message on-message
                    :on-connect on-connect
                    :on-close on-close
                    :level level)
              (%cfg-state-websockets state)))))

  (defun %dispatch-custom-directive! (state item)
    (let* ((dname (when (and (consp item) (symbolp (first item))) (string-downcase (symbol-name (first item)))))
           (handler (when dname (gethash dname *mer-directives*))))
      (if handler
          (progn (pushnew dname (%cfg-state-directives-used state) :test #'string=)
                 (funcall handler state item))
          (%config-error "Unknown Configurator clause or directive ~S" item))))

  (defun %process-pipeline-item! (state item level)
    (unless (and (consp item) (member (first item) '(:before :preconditions :after :on-exit)))
      (%config-error ":pipeline expects (:before ...), (:preconditions ...), (:after ...), or (:on-exit ...), got ~S" item))
    (let ((phase (first item)))
      (dolist (stage (rest item))
        (if (consp stage)
            (%register-pipeline-entry! state phase (list* 'pipeline-stage (first stage) (rest stage)) level)
            (%register-pipeline-entry! state phase (list 'pipeline-stage stage) level)))))

  (defun %process-tween-item! (state item level)
    (cond
      ((and (symbolp item) (not (keywordp item)))
       (let ((meta (gethash item *mer-defined-tweens*)))
         (if meta
             (push (list :name (getf meta :name)
                         :over (getf meta :over)
                         :under (getf meta :under)
                         :factory item
                         :level level)
                   (%cfg-state-tweens state))
             (%register-tween-entry! state item (list :factory item) level))))
      ((and (consp item) (keywordp (first item)) (evenp (length item)) (member :name item))
       (%register-tween-entry! state (getf item :name) (alexandria:remove-from-plist item :name) level))
      (t (%config-error ":tweens entry must be a def-tween symbol or (:name ... [:over ...] [:under ...] [:factory ...]), got ~S" item))))

  (defun %process-deriver-item! (state item level)
    (unless (and (consp item) (keywordp (first item)) (evenp (length item)) (member :name item))
      (%config-error ":view-derivers entry requires (:name ... [:over ...] [:under ...] [:fn ...]), got ~S" item))
    (%register-deriver-entry! state (getf item :name) (alexandria:remove-from-plist item :name) level))

  (defun %process-renderer-item! (state item override-p level)
    (cond
      ((and (symbolp item) (not (keywordp item)))
       (let* ((meta (gethash item *mer-defined-renderers*))
              (rname (if meta (getf meta :name) (%canonical-simple-name item "Renderer")))
              (fac   (if meta (getf meta :factory) item))
              (ovr   (or override-p (and meta (getf meta :override))))
              (entry (list :name rname :factory fac :level level)))
         (if ovr
             (push entry (%cfg-state-override-renderers state))
             (push entry (%cfg-state-renderers state)))))
      ((and (consp item) (keywordp (first item)) (= (length item) 2))
       (let ((entry (list :name (%canonical-simple-name (first item) "Renderer")
                          :factory (second item) :level level)))
         (if override-p
             (push entry (%cfg-state-override-renderers state))
             (push entry (%cfg-state-renderers state)))))
      (t (%config-error ":renderers entry must be a def-renderer symbol or (:name factory), got ~S" item))))

  (defun %keyword->event-symbol (kw)
    (case kw
      (:application-created 'mer:EvtApplicationCreated)
      (:new-request         'mer:EvtNewRequest)
      (:before-traversal    'mer:EvtBeforeTraversal)
      (:context-found       'mer:EvtContextFound)
      (:before-render       'mer:EvtBeforeRender)
      (:new-response        'mer:EvtNewResponse)
      (otherwise (%config-error "Unknown subscriber event keyword ~S (allowed: :application-created :new-request :before-traversal :context-found :before-render :new-response)" kw))))

  (defun %process-subscriber-item! (state item level)
    "Parse ONE canonical subscriber entry:
       (:before-render fn [:name \"...\"] [:predicates ((:method :get) (:route :home))])
     or a `def-before-render` symbol."
    (cond
      ((and (symbolp item) (not (keywordp item)))
       (push (list :event 'mer:EvtBeforeRender :handler item :name (string-downcase (symbol-name item))
                   :predicates nil :level level)
             (%cfg-state-subscribers state)))
      ((and (consp item) (keywordp (first item)) (>= (length item) 2))
       (let ((ev-sym (%keyword->event-symbol (first item)))
             (handler (second item))
             (opts (cddr item))
             (sname nil)
             (preds nil))
         (unless (evenp (length opts))
           (%config-error ":subscribers entry ~S options must be a keyword plist, got ~S" item opts))
         (loop for (k v) on opts by #'cddr do
           (case k
             (:name       (setf sname (%canonical-simple-name v "Subscriber")))
             (:predicates (setf preds v))
             (otherwise
              (%config-error "Unknown :subscribers option ~S (allowed: :name :predicates)" k))))
         (push (list :event ev-sym :handler handler :name sname :predicates preds :level level)
               (%cfg-state-subscribers state))))
      (t
       (%config-error ":subscribers entry requires (:event-kind handler [:name ...] [:predicates (...)]) or def-before-render symbol, got ~S" item))))

  (defun %process-exception-item! (state item level)
    "Parse ONE canonical MultiView exception entry (single kind OR list of kinds):
       (:not-found handler [:accept \"application/json\"] [:paths (\"/api/\")] [:renderer :json|:html] [:predicates (...)])
       ((:not-found :forbidden :unauthorized :bad-request :conflict :general) handler :paths (...) :renderer :json)"
    (unless (and (consp item)
                 (or (keywordp (first item))
                     (and (consp (first item)) (every #'keywordp (first item))))
                 (>= (length item) 2))
      (%config-error ":exceptions entry requires (:kind|(:kind ...) handler [:accept ...] [:paths ...] [:renderer ...] [:predicates (...)]), got ~S" item))
    (let ((kinds (if (consp (first item)) (first item) (list (first item))))
          (handler (second item))
          (opts (cddr item))
          (accept nil)
          (paths nil)
          (renderer nil)
          (preds nil))
      (dolist (kind kinds)
        (unless (member kind '(:not-found :forbidden :unauthorized :bad-request :conflict :general) :test #'eq)
          (%config-error "Unknown :exceptions kind ~S (allowed: :not-found :forbidden :unauthorized :bad-request :conflict :general)" kind)))
      (unless (evenp (length opts))
        (%config-error ":exceptions ~S options must be an even keyword plist, got ~S" kinds opts))
      (loop for (k v) on opts by #'cddr do
        (case k
          (:accept     (setf accept v))
          (:paths      (setf paths v))
          (:renderer   (setf renderer (%canonical-simple-name v "Exception :renderer")))
          (:predicates (setf preds v))
          (otherwise
           (%config-error "Unknown :exceptions option ~S on ~S (allowed: :accept :paths :renderer :predicates)" k kinds))))
      (let ((merged-preds (append (when accept (list (list :accept accept)))
                                  (when paths  (list (list :paths paths)))
                                  (if (and (consp preds) (consp (first preds)) (keywordp (caar preds)))
                                      preds
                                      nil))))
        (dolist (kind kinds)
          (push (list :kind kind :handler handler :renderer renderer
                      :predicates (or merged-preds preds) :level level)
                (%cfg-state-exception-views state))))))

  (defun %process-request-method-item! (state item level)
    "Parse ONE canonical Pyramid `add_request_method` entry:
       def-request-method-symbol
       (:name fn [:reify True|False])"
    (cond
      ((and (symbolp item) (not (keywordp item)))
       (let ((meta (gethash item *mer-defined-request-methods*)))
         (unless meta
           (%config-error "Unknown def-request-method symbol ~S in :request-methods" item))
         (push (list :name (getf meta :name)
                     :fn (getf meta :fn)
                     :reify (getf meta :reify)
                     :level level)
               (%cfg-state-request-methods state))))
      ((and (consp item) (keywordp (first item)) (>= (length item) 2))
       (let ((mname (%canonical-param-key (first item) "Request method"))
             (fn-desig (second item))
             (opts (cddr item))
             (reify-p nil))
         (unless (evenp (length opts))
           (%config-error ":request-methods entry ~S options must be an even keyword plist, got ~S" item opts))
         (loop for (k v) on opts by #'cddr do
           (case k
             (:reify (setf reify-p (effect-internal:opt-true-p v)))
             (otherwise
              (%config-error "Unknown :request-methods option ~S (allowed: :reify)" k))))
         (push (list :name mname :fn fn-desig :reify reify-p :level level)
               (%cfg-state-request-methods state))))
      (t
       (%config-error ":request-methods entry must be a def-request-method symbol or (:name fn [:reify True|False]), got ~S" item))))

  (defun %process-static-item! (state item prefix level)
    (unless (and (consp item) (keywordp (first item)) (evenp (length item)))
      (%config-error ":static entry must be a keyword plist `([:prefix ...] [:dir ...] [:system ...] [:max-age ...] [:immutable ...] [:serve ...])`, got ~S" item))
    (loop for (k nil) on item by #'cddr do
      (unless (member k '(:prefix :dir :system :max-age :immutable :serve :route-name) :test #'eq)
        (%config-error "Unknown :static option ~S (allowed: :prefix :dir :system :max-age :immutable :serve :route-name)" k)))
    (let* ((sprefix (getf item :prefix))
           (sdir    (getf item :dir))
           (ssys    (getf item :system))
           (joined  (when sprefix (%join-route-prefix prefix sprefix)))
           (rdir    (cond
                      ((and ssys sdir)
                       (effect-server-web-internal:resolve-system-subpath ssys sdir))
                      (sdir (%eval-comptime-data-expr sdir))
                      (t nil)))
           (max-age (%eval-comptime-data-expr (or (getf item :max-age) 0)))
           (imm     (effect-internal:opt-true-p (getf item :immutable)))
           (serve-p (effect-internal:opt-true-p (getf item :serve))))
      (push (list :prefix joined :prefix-base prefix :dir rdir
                  :cache-max-age max-age :immutable imm
                  :serve serve-p :route-name (getf item :route-name)
                  :level level)
            (%cfg-state-static-views state))))

  (defun %process-include-item! (state item prefix level)
    (unless (and (consp item) (keywordp (first item)) (evenp (length item)) (member :module item))
      (%config-error ":includes entry requires (:module mod [:prefix \"...\"]), got ~S" item))
    (let* ((mod  (%unwrap-quote (getf item :module)))
           (rest (alexandria:remove-from-plist item :module)))
      (%expand-include-module! state mod rest prefix level)))

  (defun %process-clause! (state clause prefix level)
    (unless (consp clause) (%config-error "Configurator clause must be a list, got ~S" clause))
    (case (first clause)
      (:budget
       (let ((raw (if (keywordp (second clause))
                      (cons 'effect-budget:verified-budget (rest clause))
                      (second clause))))
         (setf (%cfg-state-budget-raw state) raw)
         (setf (%cfg-state-budget-eval state)
               (cond
                 ((and (consp raw) (symbolp (first raw))
                       (string-equal (symbol-name (first raw)) "VERIFIED-BUDGET")
                       (fboundp (first raw)))
                  (let ((expanded (macroexpand-1 raw)))
                    (if (and (consp expanded) (eq (first expanded) 'quote)) (second expanded) expanded)))
                 ((and (consp raw) (eq (first raw) 'quote)) (second raw))
                 ((and (listp raw) (keywordp (first raw))) raw)
                 (t (ignore-errors (eval raw)))))))
      (:db
       (setf (%cfg-state-db-config state) (%parse-db-config-clause (rest clause))))
      (:server
       (setf (%cfg-state-server-config state) (%parse-server-config-clause (rest clause))))
      (:html
       (setf (%cfg-state-html-config state) (%parse-html-config-clause (rest clause))))
      (:pipeline
       (dolist (item (rest clause)) (%process-pipeline-item! state item level)))
      (:tweens
       (dolist (item (rest clause)) (%process-tween-item! state item level)))
      (:explicit-tweens
       (setf (%cfg-state-has-explicit-tweens state) t
             (%cfg-state-explicit-tweens state) (mapcar #'%canonical-tween-name (rest clause))))
      (:view-derivers
       (dolist (item (rest clause)) (%process-deriver-item! state item level)))
      (:renderers
       (dolist (item (rest clause)) (%process-renderer-item! state item nil level)))
      (:override-renderers
       (dolist (item (rest clause)) (%process-renderer-item! state item t level)))
      (:subscribers
       (dolist (item (rest clause)) (%process-subscriber-item! state item level)))
      (:static
       (dolist (item (rest clause)) (%process-static-item! state item prefix level)))
      (:includes
       (dolist (item (rest clause)) (%process-include-item! state item prefix level)))
      (:route               (%process-inline-route! state (rest clause) prefix level))
      (:view                (%process-view-spec! state nil (rest clause) level))
      (:scope
       (let ((sub-prefix (second clause))
             (tail (cddr clause))
             (scope-mws nil)
             (auth-opts nil))
         (unless (stringp sub-prefix)
           (%config-error ":scope expects `(:scope \"/prefix\" [:middleware ...] [:role ...] [:permission ...] [:csrf ...] <clauses...>)`, got ~S" clause))
         (loop while (and tail (keywordp (first tail))) do
           (when (null (cdr tail))
             (%config-error ":scope ~S option ~S is missing its value" sub-prefix (first tail)))
           (let ((sk (pop tail)) (sv (pop tail)))
             (cond
               ((eq sk :middleware)
                (setf scope-mws (append scope-mws (%normalize-mer-mw-list sv))))
               ((member sk '(:authenticated :recent-auth :role :roles :permission :permissions :scope :scopes :csrf) :test #'eq)
                (setf auth-opts (append auth-opts (list sk sv))))
               (t
                (%config-error "Unknown :scope option ~S (allowed: :middleware :authenticated :recent-auth :role :roles :permission :permissions :scope :scopes :csrf)" sk)))))
         (let* ((combined-prefix (%join-route-prefix prefix sub-prefix))
                (*mer-scope-middlewares*
                  (append *mer-scope-middlewares*
                          scope-mws
                          (when auth-opts (effect-ring-internal:expand-auth-middleware-forms auth-opts)))))
           (dolist (inner tail)
             (%process-clause! state inner combined-prefix level)))))
      (:websocket           (%process-websocket-clause! state (rest clause) prefix level))
      (:exceptions
       (dolist (item (rest clause)) (%process-exception-item! state item level)))
      (:request-methods
       (dolist (item (rest clause)) (%process-request-method-item! state item level)))
      (:security
       (let ((opts (rest clause))
             (id-cfg (copy-list (%cfg-state-identity-config state))))
         (unless (evenp (length opts))
           (%config-error ":security expects a keyword plist, got ~S" opts))
         (loop for (k v) on opts by #'cddr do
           (case k
             (:policy             (setf (%cfg-state-security-policy state) v))
             (:session            (setf (%cfg-state-session-factory state) v))
             (:default-permission (setf (%cfg-state-default-permission state) (%normalize-view-perm-value v)))
             (:csrf               (setf (%cfg-state-default-csrf-options state) v))
             (:auth-cookie
              (let ((s (%eval-comptime-data-expr v)))
                (unless (and (stringp s) (plusp (length s)))
                  (%config-error ":security :auth-cookie must be a non-empty string, got ~S" v))
                (setf (getf id-cfg :auth-cookie) s)))
             (:flash-cookie
              (let ((s (%eval-comptime-data-expr v)))
                (unless (and (stringp s) (plusp (length s)))
                  (%config-error ":security :flash-cookie must be a non-empty string, got ~S" v))
                (setf (getf id-cfg :flash-cookie) s)))
             (:cookie-path
              (let ((s (%eval-comptime-data-expr v)))
                (unless (and (stringp s) (plusp (length s)) (char= (char s 0) #\/))
                  (%config-error ":security :cookie-path must start with '/', got ~S" v))
                (setf (getf id-cfg :cookie-path) s)))
             (:cookie-secure
              (setf (getf id-cfg :cookie-secure) (effect-internal:opt-true-p v)))
             (:same-site
              (unless (member v '(:lax :strict :none) :test #'eq)
                (%config-error ":security :same-site must be :lax, :strict, or :none, got ~S" v))
              (setf (getf id-cfg :same-site) v))
             (:session-ttl
              (let ((n (%eval-comptime-data-expr v)))
                (unless (and (integerp n) (> n 0))
                  (%config-error ":security :session-ttl must be an integer > 0 seconds, got ~S" v))
                (setf (getf id-cfg :session-ttl-secs) n)))
             (:recent-auth-window
              (let ((n (%eval-comptime-data-expr v)))
                (unless (and (integerp n) (> n 0))
                  (%config-error ":security :recent-auth-window must be an integer > 0 seconds, got ~S" v))
                (setf (getf id-cfg :recent-auth-window-secs) n)))
             (:pbkdf2-iterations
              (let ((n (%eval-comptime-data-expr v)))
                (unless (and (integerp n) (>= n 10000))
                  (%config-error ":security :pbkdf2-iterations must be an integer >= 10000, got ~S" v))
                (setf (getf id-cfg :pbkdf2-iterations) n)))
             (:lockout-on-failure
              (setf (getf id-cfg :lockout-on-failure) (effect-internal:opt-true-p v)))
             (:password-min-length
              (let ((n (%eval-comptime-data-expr v)))
                (unless (integerp n)
                  (%config-error ":security :password-min-length must be an integer, got ~S" v))
                (setf (getf id-cfg :password-min-length) n
                      (getf id-cfg :has-v2-config) t)))
             (:password-required-unique-chars
              (let ((n (%eval-comptime-data-expr v)))
                (unless (integerp n)
                  (%config-error ":security :password-required-unique-chars must be an integer, got ~S" v))
                (setf (getf id-cfg :password-required-unique-chars) n
                      (getf id-cfg :has-v2-config) t)))
             (:lockout-max-failed-attempts
              (let ((n (%eval-comptime-data-expr v)))
                (unless (integerp n)
                  (%config-error ":security :lockout-max-failed-attempts must be an integer, got ~S" v))
                (setf (getf id-cfg :lockout-max-failed-attempts) n
                      (getf id-cfg :has-v2-config) t)))
             (:lockout-default-secs
              (let ((n (%eval-comptime-data-expr v)))
                (unless (integerp n)
                  (%config-error ":security :lockout-default-secs must be an integer, got ~S" v))
                (setf (getf id-cfg :lockout-default-secs) n
                      (getf id-cfg :has-v2-config) t)))
             (:require-confirmed-email
              (setf (getf id-cfg :require-confirmed-email) (effect-internal:opt-true-p v)
                    (getf id-cfg :has-v2-config) t))
             (:require-unique-email
              (setf (getf id-cfg :require-unique-email) (effect-internal:opt-true-p v)
                    (getf id-cfg :has-v2-config) t))
             (:enable-durable-sessions
              (setf (getf id-cfg :enable-durable-sessions) (effect-internal:opt-true-p v)
                    (getf id-cfg :has-v2-config) t))
             (otherwise
              (%config-error "Unknown :security option ~S (allowed: :policy :session :default-permission :csrf :auth-cookie :flash-cookie :cookie-path :cookie-secure :same-site :session-ttl :recent-auth-window :pbkdf2-iterations :lockout-on-failure :password-min-length :password-required-unique-chars :lockout-max-failed-attempts :lockout-default-secs :require-confirmed-email :require-unique-email :enable-durable-sessions)" k))))
         ;; Eager compile-time RFC 6265bis + NIST SP 800-132 + TTL validation via ACL2 Domain 8 & Domain 21 kernels
         (let ((check (mandrill-formal-kernels:validate-identity-policy-config
                       (or (getf id-cfg :auth-cookie) "")
                       (or (getf id-cfg :flash-cookie) "")
                       (or (getf id-cfg :cookie-path) "")
                       (not (null (getf id-cfg :cookie-secure)))
                       (or (getf id-cfg :same-site) :lax)
                       (or (getf id-cfg :session-ttl-secs) 0)
                       (or (getf id-cfg :recent-auth-window-secs) 0)
                       (or (getf id-cfg :pbkdf2-iterations) 0))))
           (unless (eq (first check) :ok)
             (%config-error ":security identity policy rejected by RFC 6265bis/NIST validator (~S)" (second check)))
           (unless (mandrill-formal-kernels:idw-validate-config-v2-p
                    t
                    (if (member :password-min-length id-cfg :test #'eq)
                        (getf id-cfg :password-min-length) 6)
                    (if (member :password-required-unique-chars id-cfg :test #'eq)
                        (getf id-cfg :password-required-unique-chars) 1)
                    (if (member :lockout-max-failed-attempts id-cfg :test #'eq)
                        (getf id-cfg :lockout-max-failed-attempts) 5)
                    (if (member :lockout-default-secs id-cfg :test #'eq)
                        (getf id-cfg :lockout-default-secs) (effect:seconds 5 m))
                    32 32 4)
             (%config-error ":security V2 identity policy rejected by ACL2 Domain 21 validator")))
         (setf (%cfg-state-identity-config state) id-cfg)))
      (:web
       (setf (%cfg-state-web-config state) (%parse-web-config-clause (rest clause))))
      (:vite
       (unless (= (length clause) 2)
         (%config-error ":vite expects (:vite *manifest-sym*), got ~S" clause))
       (setf (%cfg-state-vite-manifest state) (%unwrap-quote (second clause))))
      (:i18n
       (let ((opts (rest clause)))
         (unless (evenp (length opts))
           (%config-error ":i18n expects a keyword plist (:catalog *cat* [:route-param :lang] [:negotiator ...]), got ~S" opts))
         (loop for (k v) on opts by #'cddr do
           (case k
             (:catalog     (setf (%cfg-state-i18n-catalog state) (%unwrap-quote v)))
             (:route-param (setf (%cfg-state-i18n-route-param state) (%canonical-param-key v ":i18n :route-param")))
             (:negotiator  (setf (%cfg-state-locale-negotiator state) v))
             (otherwise    (%config-error "Unknown :i18n option ~S (allowed: :catalog :route-param :negotiator)" k))))))
      (:probes
       (let ((opts (rest clause)))
         (unless (evenp (length opts))
           (%config-error ":probes expects a keyword plist (:service \"name\" [:signal \"name\"] [:readiness-check fn]), got ~S" opts))
         (loop for (k nil) on opts by #'cddr do
           (unless (member k '(:service :signal :readiness-check) :test #'eq)
             (%config-error "Unknown :probes option ~S (allowed: :service :signal :readiness-check)" k)))
         (unless (getf opts :service)
           (%config-error ":probes requires explicit :service \"service-name\""))
         (setf (%cfg-state-probes state) opts)))
      (:metrics
       (let ((opts (rest clause)))
         (unless (evenp (length opts))
           (%config-error ":metrics expects a keyword plist ([:path \"/metrics\"]), got ~S" opts))
         (loop for (k nil) on opts by #'cddr do
           (unless (member k '(:path) :test #'eq)
             (%config-error "Unknown :metrics option ~S (allowed: :path)" k)))
         (setf (%cfg-state-metrics state) (list :path (or (getf opts :path) "/metrics")))))
      (:telemetry
       (setf (%cfg-state-telemetry-config state)
             (%parse-telemetry-config-clause (rest clause) (%cfg-state-app-name state))))
      (:traverser
       (unless (= (length clause) 2)
         (%config-error ":traverser expects (:traverser fn-sym), got ~S" clause))
       (setf (%cfg-state-traverser state) (%unwrap-quote (second clause))))
      (:root-context
       (unless (= (length clause) 2)
         (%config-error ":root-context expects (:root-context fn-or-val-sym), got ~S" clause))
       (setf (%cfg-state-root-context state) (%unwrap-quote (second clause))))
      (:permissions
       (dolist (item (rest clause))
         (pushnew (%canonical-permission-config-name item) (%cfg-state-permissions state) :test #'string=)))
      (:settings
       (let ((items (rest clause)))
         (unless (evenp (length items))
           (%config-error ":settings expects a flat keyword plist `(:key val ...)`, got ~S" items))
         (loop for (k v) on items by #'cddr
               do (push (cons (%canonical-simple-name k "Setting") v) (%cfg-state-settings state)))))
      (otherwise (%dispatch-custom-directive! state clause))))

  ;; Phases 2-4: Conflict Resolution, Topo-Sort, & Cross-Validation ------------

  (defun %methods-conflict-p (m1 m2)
    (or (string= m1 "*") (string= m2 "*") (string= m1 m2)))

  (defun %resolve-routes-phase2 (raw-routes)
    "Resolve route overrides and reject same-level duplicates or pattern conflicts (Negative Proof #10)."
    (let ((by-name (make-hash-table :test 'equal))
          (name-order nil))
      (dolist (r (reverse raw-routes))
        (let* ((name (getf r :name)) (lvl (getf r :level 0)) (existing (gethash name by-name)))
          (cond
            ((null existing) (setf (gethash name by-name) r) (push name name-order))
            ((= lvl (getf existing :level 0))
             (%config-error "Route conflict: duplicate route name ~S (patterns ~S and ~S) at include level ~D"
                            name (getf existing :pattern) (getf r :pattern) lvl))
            ((< lvl (getf existing :level 0)) (setf (gethash name by-name) r)))))
      (let ((resolved nil))
        (dolist (rname (nreverse name-order))
          (let* ((cand (gethash rname by-name))
                 (c-sig (getf cand :signature)) (c-meth (getf cand :method)) (c-lvl (getf cand :level 0))
                 (skip-cand nil) (next-resolved nil))
            (dolist (prev resolved)
              (let ((p-sig (getf prev :signature)) (p-meth (getf prev :method)) (p-lvl (getf prev :level 0)))
                (if (and (string= c-sig p-sig) (%methods-conflict-p c-meth p-meth))
                    (cond
                      ((= c-lvl p-lvl)
                       (%config-error
                        "Route conflict: routes ~S (~A ~A) and ~S (~A ~A) share conflicting pattern signature ~S at include level ~D"
                        (getf prev :name) p-meth (getf prev :pattern)
                        (getf cand :name) c-meth (getf cand :pattern) c-sig c-lvl))
                      ((< c-lvl p-lvl) nil)
                      (t (setf skip-cand t) (push prev next-resolved)))
                    (push prev next-resolved))))
            (setf resolved (nreverse next-resolved))
            (unless skip-cand (setf resolved (append resolved (list cand))))))
        (loop for r in resolved for rid from 1 collect (list* :route-id rid r)))))

  (defun %resolve-request-methods-phase2 (raw-methods)
    "Resolve Pyramid request-method overrides across include levels; reject same-level duplicates."
    (let ((by-name (make-hash-table :test 'equal))
          (order nil))
      (dolist (rm (reverse raw-methods))
        (let* ((name (getf rm :name)) (lvl (getf rm :level 0)) (existing (gethash name by-name)))
          (cond
            ((null existing)
             (setf (gethash name by-name) rm)
             (push name order))
            ((= lvl (getf existing :level 0))
             (%config-error "Request-method conflict: duplicate :request-methods entry ~S at include level ~D" name lvl))
            ((< lvl (getf existing :level 0))
             (setf (gethash name by-name) rm)))))
      (loop for n in (nreverse order) collect (gethash n by-name))))

  (defun %resolve-renderers-phase2 (raw-add raw-override)
    (let ((table (make-hash-table :test 'equal))
          (names nil))
      (dolist (b *built-in-renderer-names*)
        (setf (gethash b table) (list :name b :factory :built-in :level 999))
        (push b names))
      (dolist (r (reverse raw-add))
        (let* ((name (getf r :name)) (lvl (getf r :level 0)) (existing (gethash name table)))
          (cond
            ((or (null existing) (< lvl (getf existing :level 999)))
             (unless existing (push name names))
             (setf (gethash name table) r))
            ((= lvl (getf existing :level 999))
             (%config-error "Renderer conflict: duplicate add-renderer ~S at include level ~D (use override-renderer to replace)"
                            name lvl)))))
      (dolist (ovr (reverse raw-override))
        (let ((name (getf ovr :name)))
          (unless (gethash name table) (push name names))
          (setf (gethash name table) ovr)))
      (loop for n in (nreverse names) collect (gethash n table))))

  (defun %sort-tweens-phase3 (state)
    (if (%cfg-state-has-explicit-tweens state)
        (let ((seen (make-hash-table :test 'equal)) (ordered (%cfg-state-explicit-tweens state)))
          (dolist (tname ordered)
            (when (gethash tname seen) (%config-error "Duplicate tween ~S in set-explicit-tweens" tname))
            (setf (gethash tname seen) t))
          (mapcar (lambda (n) (list :name n)) ordered))
        (let ((nodes (list (list :name "INGRESS" :over '("EXCVIEW") :under nil :anchor t)
                           (list :name "EXCVIEW" :over '("MAIN") :under '("INGRESS") :anchor t)
                           (list :name "MAIN" :over nil :under '("EXCVIEW") :anchor t)))
              (custom-by-name (make-hash-table :test 'equal))
              (custom-order nil))
          (dolist (tw (reverse (%cfg-state-tweens state)))
            (let* ((tname (getf tw :name)) (lvl (getf tw :level 0)) (existing (gethash tname custom-by-name)))
              (when (member tname '("INGRESS" "EXCVIEW" "MAIN") :test #'string=)
                (%config-error "Cannot redefine built-in tween anchor ~S" tname))
              (cond
                ((null existing) (setf (gethash tname custom-by-name) tw) (push tname custom-order))
                ((= lvl (getf existing :level 0))
                 (%config-error "Duplicate tween ~S at include level ~D" tname lvl))
                ((< lvl (getf existing :level 0)) (setf (gethash tname custom-by-name) tw)))))
          (dolist (tname (nreverse custom-order))
            (let* ((tw (gethash tname custom-by-name))
                   (over (getf tw :over)) (under (getf tw :under)))
              (unless (or over under) (setf under '("INGRESS") over '("MAIN")))
              (setf nodes (append nodes (list (list :name tname :over over :under under
                                                    :factory (getf tw :factory)))))))
          (topo-sort-named-items nodes :kind :tween))))

  (defun %sort-derivers-phase3 (state)
    (let ((nodes (loop for d in *built-in-deriver-chain*
                       for idx from 0
                       for prev = (when (> idx 0) (nth (1- idx) *built-in-deriver-chain*))
                       for next = (when (< (1+ idx) (length *built-in-deriver-chain*))
                                    (nth (1+ idx) *built-in-deriver-chain*))
                       collect (list :name d :over (when next (list next))
                                     :under (when prev (list prev)) :built-in t)))
          (custom-by-name (make-hash-table :test 'equal))
          (custom-order nil))
      (dolist (drv (reverse (%cfg-state-derivers state)))
        (let* ((dname (getf drv :name)) (lvl (getf drv :level 0)) (existing (gethash dname custom-by-name)))
          (when (member dname *built-in-deriver-chain* :test #'string=)
            (%config-error "Cannot redefine built-in view deriver ~S" dname))
          (cond
            ((null existing) (setf (gethash dname custom-by-name) drv) (push dname custom-order))
            ((= lvl (getf existing :level 0))
             (%config-error "Duplicate view deriver ~S at include level ~D" dname lvl))
            ((< lvl (getf existing :level 0)) (setf (gethash dname custom-by-name) drv)))))
      (dolist (dname (nreverse custom-order))
        (let* ((drv (gethash dname custom-by-name))
               (over (getf drv :over)) (under (getf drv :under)))
          (unless (or over under) (setf under '("rendered") over '("user-view")))
          (setf nodes (append nodes (list (list :name dname :over over :under under :fn (getf drv :fn)))))))
      (topo-sort-named-items nodes :kind :deriver)))

  (defun %apply-cross-clause-inheritance! (state)
    "Resolve cross-clause defaults (`:vite` -> `:static`/`:web`, `:static` -> `:web`,
     `:i18n :catalog` -> `:web`/`:negotiator`, `:db` -> auto `retry-tween`/`tm-tween`)
     and expand `:static :serve True` routes before Phase 2 commit."
    (let* ((vite-sym (%cfg-state-vite-manifest state))
           (vite-spec (when vite-sym
                        (or (effect-server-web-internal:find-vite-manifest vite-sym)
                            (and (symbolp vite-sym) (boundp vite-sym) (symbol-value vite-sym)))))
           (vite-sdir (when vite-spec (effect-server-web-internal:vite-manifest-spec-static-dir vite-spec)))
           (vite-pfx  (when vite-spec (effect-server-web-internal:vite-manifest-spec-url-prefix vite-spec)))
           (i18n-sym  (%cfg-state-i18n-catalog state))
           (i18n-spec (when i18n-sym
                        (or (effect-server-web-internal:find-i18n-catalog i18n-sym)
                            (and (symbolp i18n-sym) (boundp i18n-sym) (symbol-value i18n-sym)))))
           (cat-loc   (when i18n-spec (effect-server-web-internal:i18n-catalog-spec-default-locale i18n-spec)))
           (resolved-statics nil))
      ;; 1. Resolve static entries (inheriting :prefix / :dir from :vite when omitted) + :serve routes
      (dolist (sv (reverse (%cfg-state-static-views state)))
        (let* ((pfx-base (or (getf sv :prefix-base) ""))
               (joined   (or (getf sv :prefix)
                             (when (and vite-pfx (plusp (length vite-pfx)))
                               (%join-route-prefix pfx-base vite-pfx))))
               (rdir     (or (getf sv :dir)
                             (when (and vite-sdir (plusp (length vite-sdir))) vite-sdir)))
               (max-age  (getf sv :cache-max-age 0))
               (imm      (getf sv :immutable))
               (serve-p  (getf sv :serve))
               (level    (getf sv :level 0)))
          (unless (and joined rdir)
            (%config-error "Data-driven :static entry requires :prefix and :root/:dir (or :vite manifest), got ~S" sv))
          (push (list :prefix joined :dir rdir :cache-max-age max-age :immutable imm :level level)
                resolved-statics)
          (when serve-p
            (let* ((clean-pfx (string-right-trim "/" joined))
                   (rname (or (getf sv :route-name)
                              (concatenate 'string "static-" (string-left-trim "/" clean-pfx))))
                   (pat   (concatenate 'string clean-pfx "/*subpath")))
              (%register-route-entry! state rname pat '(:method :get :flags (:traversal)) "" level)
              (%register-view-entry! state
                                     (list :route-name rname
                                           :permission :no-permission-required
                                           :handler (list :static-view joined rdir max-age imm))
                                     level)))))
      (setf (%cfg-state-static-views state) resolved-statics)
      ;; 2. Inherit :web :static-dir (from :static or :vite) & :web :default-locale (from :i18n :catalog)
      (let ((wcfg (%cfg-state-web-config state)))
        (when wcfg
          (let ((cur-sdir (getf wcfg :static-dir ""))
                (cur-loc  (getf wcfg :default-locale ""))
                (first-sv-dir (getf (first (reverse resolved-statics)) :dir)))
            (when (zerop (length cur-sdir))
              (let ((inherited-dir (or first-sv-dir vite-sdir)))
                (when (and inherited-dir (plusp (length inherited-dir)))
                  (setf (getf wcfg :static-dir) inherited-dir))))
            (when (and (zerop (length cur-loc)) cat-loc (plusp (length cat-loc)))
              (setf (getf wcfg :default-locale) cat-loc)))))
      ;; 3. Inherit :i18n :negotiator :default, extract :locales, & wire auto {lang} pregenerator + route predicate
      (let ((raw-neg (%cfg-state-locale-negotiator state)))
        (when (and (consp raw-neg) (keywordp (first raw-neg)))
          (when (and (not (member :default raw-neg)) cat-loc (plusp (length cat-loc)))
            (setf raw-neg (list* :default cat-loc raw-neg)
                  (%cfg-state-locale-negotiator state) raw-neg))
          (let ((raw-locs (getf raw-neg :locales)))
            (when (and (listp raw-locs) raw-locs)
              (let ((canon-locs (mapcar #'effect-server-web:canonicalize-bcp47-keyword raw-locs)))
                (setf (%cfg-state-i18n-locales state) canon-locs)
                (let ((rparam (%cfg-state-i18n-route-param state))
                      (def-loc (or cat-loc (first canon-locs))))
                  (when rparam
                    (setf (%cfg-state-routes state)
                          (mapcar (lambda (r)
                                    (if (member rparam (getf r :params) :test #'string=)
                                        (let* ((copy (copy-list r))
                                               (existing-preds (getf copy :predicates))
                                               (loc-pred (list :i18n-locale-param rparam canon-locs)))
                                          (unless (getf copy :pregenerator)
                                            (setf (getf copy :pregenerator) (list :i18n-pregen def-loc)))
                                          (setf (getf copy :predicates)
                                                (append (if (and (consp existing-preds) (consp (first existing-preds)))
                                                            existing-preds
                                                            nil)
                                                        (list loc-pred)))
                                          copy)
                                        r))
                                  (%cfg-state-routes state))))))))))
      ;; 3b. Expand declarative :probes & :metrics literal routes BEFORE user parameterized routes
      (let ((probes (%cfg-state-probes state))
            (metrics (%cfg-state-metrics state)))
        (when (or probes metrics)
          (let ((prior-routes (%cfg-state-routes state)))
            (setf (%cfg-state-routes state) nil)
            (when probes
              (let ((svc (getf probes :service))
                    (sig (or (getf probes :signal) "readiness-check"))
                    (chk (getf probes :readiness-check)))
                (dolist (pair '(("live" "/live") ("livez" "/livez")))
                  (%register-route-entry! state (first pair) (second pair) '(:method :get) "" 0)
                  (%register-view-entry! state
                                         (list :route-name (first pair)
                                               :permission :no-permission-required
                                               :handler (list :probes-liveness svc))
                                         0))
                (dolist (pair '(("ready" "/ready") ("readyz" "/readyz") ("health" "/health") ("healthz" "/healthz")))
                  (%register-route-entry! state (first pair) (second pair) '(:method :get) "" 0)
                  (%register-view-entry! state
                                         (list :route-name (first pair)
                                               :permission :no-permission-required
                                               :handler (list :probes-readiness svc sig chk))
                                         0))))
            (when metrics
              (%register-route-entry! state "metrics" (or (getf metrics :path) "/metrics") '(:method :get) "" 0)
              (%register-view-entry! state
                                     (list :route-name "metrics"
                                           :permission :no-permission-required
                                           :handler '(:metrics-scrape))
                                     0))
            (setf (%cfg-state-routes state) (nconc prior-routes (%cfg-state-routes state))))))
      ;; 4. Auto-wire :db MVCC retry-tween + tm-tween unless already declared or explicit tweens
      (let ((db-cfg (%cfg-state-db-config state)))
        (when (and db-cfg (not (%cfg-state-has-explicit-tweens state)))
          (let ((has-tm    (find "mer-db:tm-tween"    (%cfg-state-tweens state)
                                 :key (lambda (tw) (getf tw :name)) :test #'string=))
                (has-retry (find "mer-db:retry-tween" (%cfg-state-tweens state)
                                 :key (lambda (tw) (getf tw :name)) :test #'string=)))
            (unless has-tm
              (push (list :name "mer-db:tm-tween"
                          :over '("EXCVIEW") :under '("INGRESS")
                          :factory (list :db-mvcc db-cfg)
                          :level 0)
                    (%cfg-state-tweens state)))
            (unless has-retry
              (push (list :name "mer-db:retry-tween"
                          :over '("mer-db:tm-tween") :under '("INGRESS")
                          :factory nil
                          :level 0)
                    (%cfg-state-tweens state))))))))

  (defun validate-and-commit-config (app-name clauses)
    "Execute the 4-Phase Pyramid Configurator Commit at macroexpansion time."
    (unless (and (symbolp app-name) (not (keywordp app-name)))
      (%config-error "def-app name must be a non-keyword symbol, got ~S" app-name))
    (let ((state (%make-cfg-state app-name)))
      (dolist (clause clauses) (%process-clause! state clause "" 0))
      (%apply-cross-clause-inheritance! state)
      (let* ((routes (%resolve-routes-phase2 (%cfg-state-routes state)))
             (pipeline (%validate-pipeline-stages (reverse (%cfg-state-pipeline state))))
             (renderers (%resolve-renderers-phase2 (%cfg-state-renderers state)
                                                   (%cfg-state-override-renderers state)))
             (request-methods (%resolve-request-methods-phase2 (%cfg-state-request-methods state)))
             (exception-views (reverse (%cfg-state-exception-views state)))
             (tweens-ordered (%sort-tweens-phase3 state))
             (derivers-ordered (%sort-derivers-phase3 state))
             (route-set (make-hash-table :test 'equal))
             (renderer-set (make-hash-table :test 'equal))
             (views (reverse (%cfg-state-views state)))
             (has-security-policy (not (null (%cfg-state-security-policy state))))
             (default-perm (%cfg-state-default-permission state))
             (cms-exts (reverse (%cfg-state-cms-extensions state)))
             (permissions (copy-list (reverse (%cfg-state-permissions state)))))
        (dolist (r routes)    (setf (gethash (getf r :name) route-set) r))
        (dolist (rn renderers) (setf (gethash (getf rn :name) renderer-set) rn))
        (when cms-exts
          (unless (%budget-enables-cms-p (%cfg-state-budget-raw state) (%cfg-state-budget-eval state))
            (%config-error
             "Missing :cms budget: app ~S includes effect-cms:mer-extension without an enabled :cms budget (:cms-bytes > 0 or :cms (:enabled t))"
             app-name)))
        (let ((tcfg (%cfg-state-telemetry-config state)))
          (when (and tcfg
                     (or (not (eq (getf tcfg :exporter :ring-only) :ring-only))
                         (getf tcfg :console-output)
                         (plusp (length (or (getf tcfg :otlp-endpoint) "")))))
            (unless (%budget-enables-telemetry-p (%cfg-state-budget-raw state) (%cfg-state-budget-eval state))
              (%config-error
               "Missing :otel / :tracing budget: app ~S enables :telemetry exporter ~S without :otel-bytes > 0 or :tracing-bytes > 0"
               app-name (getf tcfg :exporter)))))
        (dolist (v views)
          (let ((rname (getf v :route-name))
                (renderer (getf v :renderer))
                (raw-perm (getf v :permission)))
            (when (and rname (not (gethash rname route-set)))
              (%config-error "Unknown route ~S referenced by view ~S in app ~S" rname v app-name))
            (when (and renderer (not (gethash renderer renderer-set)))
              (%config-error "Unknown renderer ~S referenced by view ~S in app ~S" renderer v app-name))
            (let ((effective-perm (if (eq raw-perm :%inherit%) default-perm raw-perm)))
              (unless (%permission-is-anonymous-p effective-perm)
                (pushnew (%canonical-permission-config-name effective-perm) permissions :test #'string=)
                (unless has-security-policy
                  (%config-error
                   "Missing ISecurityPolicy: view ~S requires permission ~S in app ~S, but no :security-policy is configured"
                   (or rname (getf v :view-name) v) effective-perm app-name))))))
        (dolist (r routes)
          (register-route-schema (getf r :name) (getf r :pattern) (getf r :params)
                                 (not (null (getf r :pregenerator)))))
        (dolist (v views)
          (let ((h (getf v :handler))
                (rn (getf v :renderer)))
            (when (and rn (symbolp h) (not (keywordp h)))
              (register-view-renderer h rn))))
        (dolist (ex exception-views)
          (let ((h (getf ex :handler))
                (rn (getf ex :renderer)))
            (when (and rn (symbolp h) (not (keywordp h)))
              (register-view-renderer h rn))))
        (let* ((introspector
                 (make-mer-introspector
                  :routes routes :views views
                  :tweens (mapcar (lambda (tw) (getf tw :name)) tweens-ordered)
                  :derivers (mapcar (lambda (dr) (getf dr :name)) derivers-ordered)
                  :renderers (mapcar (lambda (rn) (getf rn :name)) renderers)
                  :pipeline pipeline :permissions (nreverse permissions)
                  :request-methods request-methods
                  :directives (reverse (%cfg-state-directives-used state))))
               (spec
                 (make-mer-app-spec
                  :name app-name :budget-plist (%cfg-state-budget-eval state)
                  :pipeline-stages pipeline :security-policy (%cfg-state-security-policy state)
                  :session-factory (%cfg-state-session-factory state)
                  :default-permission default-perm
                  :default-csrf-options (%cfg-state-default-csrf-options state)
                  :identity-config (%cfg-state-identity-config state)
                  :locale-negotiator (%cfg-state-locale-negotiator state)
                  :db-config (%cfg-state-db-config state)
                  :tweens-ordered tweens-ordered :derivers-ordered derivers-ordered
                  :routes routes :views views :renderers renderers
                  :subscribers (reverse (%cfg-state-subscribers state))
                  :static-views (reverse (%cfg-state-static-views state))
                  :cms-extensions cms-exts :settings (reverse (%cfg-state-settings state))
                  :web-config (%cfg-state-web-config state)
                  :vite-manifest (%cfg-state-vite-manifest state)
                  :i18n-catalog (%cfg-state-i18n-catalog state)
                  :i18n-locales (%cfg-state-i18n-locales state)
                  :probes (%cfg-state-probes state)
                  :metrics (%cfg-state-metrics state)
                  :telemetry-config (%cfg-state-telemetry-config state)
                  :server-config (%cfg-state-server-config state)
                  :html-config (%cfg-state-html-config state)
                  :traverser (%cfg-state-traverser state)
                  :root-context (%cfg-state-root-context state)
                  :exception-views exception-views
                  :request-methods request-methods
                  :websockets (reverse (%cfg-state-websockets state))
                  :introspector introspector)))
          (setf (gethash app-name *mer-apps*) spec)
          (values spec (%cfg-state-budget-raw state))))))

  ;; DEV Live-Reload vs Release Direct Dispatch --------------------------------

  (defun resolve-view-callable (fn-or-sym)
    #+coalton-release
    (etypecase fn-or-sym (function fn-or-sym) (symbol (symbol-function fn-or-sym)))
    #-coalton-release
    (etypecase fn-or-sym
      (function fn-or-sym)
      (symbol (lambda (&rest args) (apply (symbol-function fn-or-sym) args)))))

  ;; Module & Custom Directive Registration ------------------------------------

  (defun %register-module! (name clauses)
    (unless (and (symbolp name) (not (keywordp name)))
      (%config-error "def-module name must be a non-keyword symbol, got ~S" name))
    (setf (gethash name *mer-modules*) clauses)
    name)

  (defun %register-directive! (name handler-fn)
    (let ((key (%canonical-simple-name name "Directive")))
      (unless (functionp handler-fn)
        (%config-error "add-directive ~S handler must be a function, got ~S" name handler-fn))
      (setf (gethash key *mer-directives*) handler-fn)
      key))

;;; Declarative Configurator Macros -------------------------------------------

(defmacro mer:add-directive (name handler-fn)
  (let ((key (%canonical-simple-name name "Directive")))
    `(eval-when (:compile-toplevel :load-toplevel :execute)
       (%register-directive! ,key ,handler-fn))))

(defmacro mer:def-module (name &body clauses)
  (%register-module! name clauses)
  (effect-internal:maybe-wrap-export
   :auto (list name)
   `(eval-when (:compile-toplevel :load-toplevel :execute)
      (%register-module! ',name ',clauses))))

(defmacro mer:def-app (name &body clauses)
  "Declare, validate (4-Phase Commit at macroexpansion time), and bind a committed `mer-app-spec`."
  (multiple-value-bind (spec budget-raw)
      (validate-and-commit-config name clauses)
    (let* ((routes (mer-app-spec-routes spec))
           (route-schema-forms
             (mapcar (lambda (r)
                       `(register-route-schema ,(getf r :name) ,(getf r :pattern) ',(getf r :params)
                                               ,(not (null (getf r :pregenerator)))))
                     routes))
           (view-renderer-forms
             (append
              (loop for v in (mer-app-spec-views spec)
                    for h = (getf v :handler)
                    for rn = (getf v :renderer)
                    when (and rn (symbolp h) (not (keywordp h)))
                      collect `(register-view-renderer ',h ,rn))
              (loop for ex in (mer-app-spec-exception-views spec)
                    for h = (getf ex :handler)
                    for rn = (getf ex :renderer)
                    when (and rn (symbolp h) (not (keywordp h)))
                      collect `(register-view-renderer ',h ,rn))))
           (raw-neg (mer-app-spec-locale-negotiator spec))
           (inline-neg-p (and (consp raw-neg) (keywordp (first raw-neg))))
           (pkg *package*)
           (neg-sym (when inline-neg-p
                      (effect-internal:symb-in pkg "%" (string-trim '(#\*) (symbol-name name)) "-LOCALE-NEGOTIATOR")))
           (void-sym (intern "VOID" pkg))
           (effective-neg (if inline-neg-p neg-sym raw-neg))
           (mw-thunk-defs nil)
           (mw-idx 0)
           (compiled-views
             (loop for v in (mer-app-spec-views spec)
                   for raw-mws = (getf v :middleware)
                   collect
                   (if (null raw-mws)
                       v
                       (let* ((copy (copy-list v))
                              (refs
                                (loop for mw in raw-mws
                                      collect
                                      (if (and (symbolp mw) (not (keywordp mw)))
                                          (list :mw-fn mw)
                                          (let* ((idx (incf mw-idx))
                                                 (tsym (effect-internal:symb-in
                                                        pkg "%" (string-trim '(#\*) (symbol-name name))
                                                        "-MW-" (princ-to-string idx))))
                                            (push
                                             `(coalton:coalton-toplevel
                                                (coalton:declare ,tsym
                                                  (,void-sym coalton:->
                                                    ((effect-ring:RingRequest coalton:->
                                                      (effect:Effect mer:MerEnv effect-ring:RingError (effect-ring:RingResponse mer:MerEnv)))
                                                     coalton:->
                                                     (effect-ring:RingRequest coalton:->
                                                      (effect:Effect mer:MerEnv effect-ring:RingError (effect-ring:RingResponse mer:MerEnv))))))
                                                (coalton:define (,tsym) ,mw))
                                             mw-thunk-defs)
                                            (list :mw-thunk tsym))))))
                         (setf (getf copy :middleware) refs)
                         copy))))
           (budget-expr (cond
                          ((mer-app-spec-budget-plist spec) `',(mer-app-spec-budget-plist spec))
                          (budget-raw budget-raw)
                          (t nil))))
      (effect-internal:maybe-wrap-export
       :auto (list name)
        `(progn
          (declaim (special ,name))
          ,@(when inline-neg-p
              `((coalton:coalton-toplevel
                  (coalton:declare ,neg-sym (,void-sym coalton:-> mer-i18n:LocaleNegotiator))
                  (coalton:define (,neg-sym) (mer-i18n:locale-negotiator ,@raw-neg)))))
          ,@(nreverse mw-thunk-defs)
          (eval-when (:compile-toplevel :load-toplevel :execute)
            ,@route-schema-forms
            ,@view-renderer-forms
            (let* ((intro (make-mer-introspector
                           :routes ',(mer-introspector-routes (mer-app-spec-introspector spec))
                           :views ',compiled-views
                           :tweens ',(mer-introspector-tweens (mer-app-spec-introspector spec))
                           :derivers ',(mer-introspector-derivers (mer-app-spec-introspector spec))
                           :renderers ',(mer-introspector-renderers (mer-app-spec-introspector spec))
                           :pipeline ',(mer-introspector-pipeline (mer-app-spec-introspector spec))
                           :permissions ',(mer-introspector-permissions (mer-app-spec-introspector spec))
                           :request-methods ',(mer-introspector-request-methods (mer-app-spec-introspector spec))
                           :directives ',(mer-introspector-directives (mer-app-spec-introspector spec))))
                   (app (make-mer-app-spec
                         :name ',name :budget-plist ,budget-expr
                         :pipeline-stages ',(mer-app-spec-pipeline-stages spec)
                         :security-policy ',(mer-app-spec-security-policy spec)
                         :session-factory ',(mer-app-spec-session-factory spec)
                         :default-permission ',(mer-app-spec-default-permission spec)
                         :default-csrf-options ',(mer-app-spec-default-csrf-options spec)
                         :identity-config ',(mer-app-spec-identity-config spec)
                         :locale-negotiator ',effective-neg
                         :db-config ',(mer-app-spec-db-config spec)
                         :tweens-ordered ',(mer-app-spec-tweens-ordered spec)
                         :derivers-ordered ',(mer-app-spec-derivers-ordered spec)
                         :routes ',routes :views ',compiled-views
                         :renderers ',(mer-app-spec-renderers spec)
                         :subscribers ',(mer-app-spec-subscribers spec)
                         :static-views ',(mer-app-spec-static-views spec)
                         :cms-extensions ',(mer-app-spec-cms-extensions spec)
                         :settings ',(mer-app-spec-settings spec)
                         :web-config ',(mer-app-spec-web-config spec)
                         :vite-manifest ',(mer-app-spec-vite-manifest spec)
                         :i18n-catalog ',(mer-app-spec-i18n-catalog spec)
                         :i18n-locales ',(mer-app-spec-i18n-locales spec)
                         :probes ',(mer-app-spec-probes spec)
                         :metrics ',(mer-app-spec-metrics spec)
                         :telemetry-config ',(mer-app-spec-telemetry-config spec)
                         :server-config ',(mer-app-spec-server-config spec)
                         :html-config ',(mer-app-spec-html-config spec)
                         :traverser ',(mer-app-spec-traverser spec)
                         :root-context ',(mer-app-spec-root-context spec)
                         :exception-views ',(mer-app-spec-exception-views spec)
                         :request-methods ',(mer-app-spec-request-methods spec)
                         :websockets ',(mer-app-spec-websockets spec)
                         :introspector intro)))
              (setf (gethash ',name *mer-apps*) app
                    (symbol-value ',name) app))))))))
