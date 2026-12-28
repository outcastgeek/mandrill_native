;;;; cl/mer/dsl-macros.lisp
;;;;
;;;; High-level Common Lisp macros for business applications & zero-port tests:
;;;; - `mer:def-app-package`      — clean package declaration using `#:mer/dsl`
;;;; - `mer:def-view`             — concise typed Coalton view macro
;;;; - `mer:compile-app-router`   — compiles a live `MerRouterState` straight from ONE
;;;;                                `mer:def-app` Configurator with request-bound services
;;;; - `mer-testing:with-test-app` — flat in-process test harness with guaranteed 0-leak teardown

(in-package #:mer-internal)

;;; 1. Business-App Package Macro (`mer:def-app-package`) ---------------------

(defmacro mer:def-app-package (name &rest extra-options)
  "Define a business application package using `#:coalton`, `#:coalton-prelude`, and `#:mer/dsl`.
   Auto-export is ENABLED by default (`:auto-export t`); optional `:context RootType` registers
   the package's default Pyramid context type so `def-handler` / `def-exception-handler` omit type ceremony."
  (let ((auto-export-p t)
        (root-ctx nil)
        (pkg-clauses nil)
        (rest extra-options))
    (loop while rest do
      (let ((item (pop rest)))
        (cond
          ((eq item :auto-export)
           (setf auto-export-p (effect-internal:opt-true-p (pop rest))))
          ((and (consp item) (eq (first item) :auto-export))
           (setf auto-export-p (effect-internal:opt-true-p (second item))))
          ((eq item :context)
           (setf root-ctx (pop rest)))
          ((and (consp item) (eq (first item) :context))
           (setf root-ctx (second item)))
          (t (push item pkg-clauses)))))
    (let ((defpkg-form
            `(cl:defpackage ,name
               (:use #:coalton #:coalton-prelude #:mer/dsl)
               (:local-nicknames
                (#:eff      #:effect)
                (#:srv      #:effect-server)
                (#:ring     #:effect-ring)
                (#:ring-mw  #:effect-ring-middleware)
                (#:ring-ws  #:effect-ring-ws)
                (#:html     #:effect-html)
                (#:sql      #:effect-sql)
                (#:id       #:effect-server-identity)
                (#:web      #:effect-server-web)
                (#:cms      #:effect-cms)
                (#:otel     #:effect-otel)
                (#:tok      #:effect-tokio)
                (#:ray      #:effect-rayon)
                (#:mer      #:mer)
                (#:mer-db   #:mer-db)
                (#:mer-html #:mer-html)
                (#:mer-i18n #:mer-i18n)
                (#:mer-vite #:mer-vite)
                (#:mer-cli  #:mer-cli)
                (#:mtest    #:mer-testing)
                (#:str      #:coalton/string))
               ,@(nreverse pkg-clauses))))
      `(cl:eval-when (:compile-toplevel :load-toplevel :execute)
         (cl:unless (cl:find-package ',name)
           ,defpkg-form)
         ,@(when auto-export-p `((effect-internal:enable-auto-export ',name)))
         ,@(when root-ctx `((mer-internal:register-package-root-context ',name ',root-ctx)))))))

;;; 2. First-Imposition MER Grammar Macros (`def-view`, `def-handler`, --------
;;;    `def-protected-handler`, `def-page`, `def-tween`, `def-before-render`,
;;;    `def-acl-resource`) — Built with `effect-internal:defmacro!`

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defvar *mer-resource-tree-ctors* (make-hash-table :test 'eq)
    "Compile-time map from `def-resource-tree` constructor symbol -> tree ADT type symbol.")

  (defun register-resource-tree-ctor (ctor-sym tree-sym)
    (setf (gethash ctor-sym *mer-resource-tree-ctors*) tree-sym)
    ctor-sym)

  (defparameter *capability-keyword-alist*
    '((:runtime      . (effect:HasRuntime :r))
      (:clock        . (effect:HasClock :r))
      (:blocking     . (effect:HasBlocking :r))
      (:cpu          . (effect:HasCpu :r))
      (:cancellation . (effect:HasCancellation :r))
      (:config       . (effect:HasConfig :r))
      (:random       . (effect:HasRandom :r))
      (:metrics      . (effect:HasMetrics :r))
      (:http-client  . (effect:HasHttpClient :r))
      (:tracing      . (effect:HasTracing :r))
      (:otel         . (effect:HasOtel :r))
      (:sql          . (effect:HasSql :r))
      (:identity     . (effect:HasIdentity :r))
      (:html         . (effect:HasHtml :r))
      (:web          . (effect:HasWeb :r))
      (:cms          . (effect:HasCms :r))
      (:i18n         . (effect:HasI18n :r))))

  (defun %normalize-capability-entry (c)
    (cond
      ((consp c) c)
      ((keywordp c)
       (or (cdr (assoc c *capability-keyword-alist* :test #'eq))
           (error "Unknown capability keyword ~S" c)))
      (t c)))

  (defun %normalize-capability-list (caps)
    (when caps
      (let ((items (if (listp caps) caps (list caps))))
        (mapcar #'%normalize-capability-entry items))))

  (defun %dedup-capabilities (caps)
    (let ((seen (make-hash-table :test 'equal))
          (out nil))
      (dolist (c caps (nreverse out))
        (let ((key (if (consp c) (format nil "~A:~A" (first c) (second c)) (princ-to-string c))))
          (unless (gethash key seen)
            (setf (gethash key seen) t)
            (push c out))))))

  (defun %tree-uses-sym-p (expr sym)
    (cond
      ((eq expr sym) t)
      ((consp expr) (or (%tree-uses-sym-p (car expr) sym) (%tree-uses-sym-p (cdr expr) sym)))
      (t nil)))

  (defun %tree-free-sym-p (expr sym)
    "Conservative free-occurrence check for Coalton expressions so auto-bindings never shadow or trigger unused warnings."
    (cond
      ((eq expr sym) t)
      ((not (consp expr)) nil)
      (t
       (let ((head (car expr)))
         (cond
           ((and (symbolp head) (string-equal (symbol-name head) "FN") (consp (cdr expr)) (listp (cadr expr)))
            (if (member sym (cadr expr) :test #'eq)
                nil
                (some (lambda (sub) (%tree-free-sym-p sub sym)) (cddr expr))))
           ((and (symbolp head) (string-equal (symbol-name head) "LET") (consp (cdr expr)) (listp (cadr expr)))
            (let ((bindings (cadr expr))
                  (bound-here nil))
              (or (loop for b in bindings
                        when (consp b)
                          do (when (%tree-free-sym-p (cadr b) sym) (return t))
                             (when (eq (car b) sym) (setf bound-here t))
                        finally (return nil))
                  (and (not bound-here)
                       (some (lambda (sub) (%tree-free-sym-p sub sym)) (cddr expr))))))
           (t (or (%tree-free-sym-p (car expr) sym)
                  (%tree-free-sym-p (cdr expr) sym))))))))

  (defun %form-action-checked-route-kind (form)
    (when (and (consp form) (symbolp (first form)))
      (case (first form)
        (mer:url-path :path)
        (mer:url-for  :url)
        (otherwise nil))))

  (effect-html-internal:register-form-csrf-req-expander
   (lambda (&key sink-var req-expr method-expr action-expr field-expr attr-steps child-steps)
     (let* ((req-sym    (gensym "FORM-REQ-"))
            (action-sym (gensym "FORM-ACTION-"))
            (csrf-sym   (gensym "FORM-CSRF-"))
            (err-sym    (gensym "FORM-ERR-"))
            (method-upper (if (stringp method-expr)
                              (string-upcase method-expr)
                              `(coalton/string:upcase ,method-expr)))
            (route-kind (%form-action-checked-route-kind action-expr))
            (emit-form-steps
              (effect-html-internal:combine-html-steps
               (append
                (list `(effect-html:html-sink-open-tag ,sink-var "form" coalton:False))
                (when action-expr
                  (list `(effect-html:html-sink-url-attr ,sink-var "action" ,action-sym)))
                attr-steps
                (list `(effect:eff-when (effect:non-empty? ,csrf-sym)
                         (effect-html:csrf-hidden-input ,sink-var ,field-expr ,csrf-sym)))
                child-steps
                (list `(effect-html:html-sink-close-tag ,sink-var "form")))))
            (mint-and-emit
              `(effect:eff-flat-map
                (effect:eff-map-error
                 (coalton:fn (,err-sym) (effect-html:HtmlProtocolError (mer:mer-error-message ,err-sym)))
                 (mer/dsl:maybe-csrf ,req-sym ,method-upper ,action-sym))
                (coalton:fn (,csrf-sym) ,emit-form-steps))))
       `(coalton:let ((,req-sym ,req-expr))
          ,(cond
             (route-kind
              (destructuring-bind (op route-req route-name &rest param-plist) action-expr
                (let ((eff-expr (%expand-checked-route
                                 (string-downcase (symbol-name op))
                                 route-req route-name param-plist route-kind :html)))
                  `(effect:eff-flat-map ,eff-expr (coalton:fn (,action-sym) ,mint-and-emit)))))
             (action-expr
              `(coalton:let ((,action-sym ,action-expr)) ,mint-and-emit))
             (t
              `(coalton:let ((,action-sym (mer:request-path ,req-sym))) ,mint-and-emit))))))))

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun %parse-handler-options (clauses-and-body macro-name name)
    (let ((env-type 'mer:MerEnv)
          (has-env nil)
          (capabilities nil)
          (error-type 'mer:MerError)
          (csrf-opts '(mer:default-csrf-options))
          (context-pat nil)
          (not-found-msg "Resource not found")
          (renderer-opt :%auto%)
          (export-opt :auto)
          (body clauses-and-body))
      (loop while (and body (keywordp (first body))) do
        (let ((k (pop body)) (v (pop body)))
          (case k
            (:env          (setf env-type v has-env t))
            (:capabilities (setf capabilities (%normalize-capability-list v)))
            (:error        (setf error-type v))
            (:csrf-options (setf csrf-opts v))
            (:context      (setf context-pat v))
            (:not-found    (setf not-found-msg v))
            (:renderer     (setf renderer-opt (cond
                                                ((null v) nil)
                                                ((keywordp v) (string-downcase (symbol-name v)))
                                                (t (princ-to-string v)))))
            (:export       (setf export-opt v))
            (otherwise     (error "Unknown option ~S in ~A ~S" k macro-name name)))))
      (let ((resolved-renderer
              (cond
                ((eq renderer-opt :%auto%) (lookup-view-renderer name))
                ((and (stringp renderer-opt) (string= renderer-opt "response")) nil)
                (t renderer-opt))))
        (values (if (and capabilities (not has-env)) :r env-type)
                capabilities error-type csrf-opts context-pat not-found-msg resolved-renderer export-opt body))))

  (defun %wrap-handler-renderer (req-var renderer body-form)
    "Adapt a Pyramid handler body returning typed JSON, HTML, or text/custom-renderer values
     into a deferred `RenderPayload` executed by the `rendered` deriver AFTER `BeforeRenderEvent`."
    (cond
      ((null renderer) body-form)
      ((string= renderer "json")
       (let ((val-sym (gensym "JSON-VAL-")))
         `(coalton:do
            (,val-sym coalton:<- ,body-form)
            (coalton:if (mer:request-in-rendered-deriver? ,req-var)
              (coalton:do
                (coalton:_ coalton:<-
                 (mer:request-set-render-payload!
                  ,req-var
                  (mer:RenderDeferred (coalton:fn () (mer:render-json-payload-now ,req-var ,val-sym)))))
                (effect:eff-succeed (effect-ring:response "")))
              (mer:render-json-payload-now ,req-var ,val-sym)))))
      ((member renderer '("html" "effect-html" "shared-html") :test #'string=)
       (let ((page-sym (gensym "HTML-PAGE-")))
         `(coalton:do
            (,page-sym coalton:<- ,body-form)
            (coalton:if (mer:request-in-rendered-deriver? ,req-var)
              (coalton:do
                (coalton:_ coalton:<-
                 (mer:request-set-render-payload!
                  ,req-var
                  (mer:RenderDeferred (coalton:fn () (mer:render-html-payload-now ,req-var ,page-sym)))))
                (effect:eff-succeed (effect-ring:response "")))
              (mer:render-html-payload-now ,req-var ,page-sym)))))
      (t
       ;; `"text"`, `"string"`, or custom named renderer (e.g., `"markdown"`): body yields String
       (let ((txt-sym (gensym "REN-TXT-")))
         `(coalton:do
            (,txt-sym coalton:<- ,body-form)
            (coalton:if (mer:request-in-rendered-deriver? ,req-var)
              (coalton:do
                (coalton:_ coalton:<-
                 (mer:request-set-render-payload! ,req-var (mer:RenderTextValue ,txt-sym)))
                (effect:eff-succeed (effect-ring:response "")))
              (effect:eff-succeed (effect-ring:response ,txt-sym))))))))

  (defun %resolve-mer-default-req-type (context-pat pkg)
    "Resolve default `MerRequest` type from `:context` pattern or package `:context`."
    (cond
      ((and context-pat (consp context-pat) (symbolp (first context-pat)))
       (let ((tree-ty (gethash (first context-pat) *mer-resource-tree-ctors*)))
         (if tree-ty `(mer:MerRequest ,tree-ty) '(mer:MerRequest :ctx))))
      ((let ((pkg-ctx (lookup-package-root-context pkg)))
         (when pkg-ctx
           `(mer:MerRequest ,(intern (symbol-name pkg-ctx) pkg)))))
      (t '(mer:MerRequest :ctx))))

  (defun %compile-mer-handler-body (req-var prefix-steps context-pat not-found-msg renderer body)
    "Compile handler body with transparent `LiftMer` on `<-` steps, bare Ring response maps,
     and automatic `IntoMerReturn` / Pyramid renderer payload lifting."
    (let* ((last-form (car (last body)))
           (bare-ring-map-p (effect-ring-internal:ring-response-map-head-p last-form))
           (effective-renderer (if bare-ring-map-p nil renderer))
           (tail-lift-fn (cond
                           ((null effective-renderer) 'mer/dsl::into-mer-return)
                           ((member effective-renderer '("html" "effect-html" "shared-html") :test #'string=)
                            'effect:eff-succeed)
                           (t 'mer/dsl::lift-mer)))
           (inner-body (effect-ring-internal:transform-ring-body-exprs
                        body
                        :prefix-steps (if context-pat nil prefix-steps)
                        :lift-step-fn 'mer/dsl::lift-mer
                        :lift-return-fn tail-lift-fn))
           (ctx-body (if context-pat
                         (let ((match-form
                                 `(coalton:match (mer:request-context ,req-var)
                                    (,context-pat ,inner-body)
                                    (coalton:_ (effect:eff-fail (mer:HttpNotFound ,not-found-msg))))))
                           (if prefix-steps
                               (effect-ring-internal:transform-ring-body-exprs
                                (list match-form)
                                :prefix-steps prefix-steps
                                :lift-step-fn 'mer/dsl::lift-mer
                                :lift-return-fn 'mer/dsl::into-mer-return)
                               match-form))
                         inner-body)))
      (%wrap-handler-renderer req-var effective-renderer ctx-body))))

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun %req-spec-has-mer-request-p (spec)
    (cond
      ((symbolp spec) (eq spec 'mer:MerRequest))
      ((consp spec) (or (%req-spec-has-mer-request-p (car spec))
                        (%req-spec-has-mer-request-p (cdr spec))))
      (t nil)))

  (defun %mer-def-handler-applies-p (name req-spec clauses-and-body)
    (let* ((pkg (or (symbol-package name) *package*))
           (uses (package-use-list pkg))
           (mer-dsl-pkg (find-package '#:mer/dsl))
           (mer-pkg (find-package '#:mer)))
      (or (member mer-dsl-pkg uses :test #'eq)
          (member mer-pkg uses :test #'eq)
          (%req-spec-has-mer-request-p req-spec)
          (lookup-view-renderer name)
          (loop for tail on clauses-and-body by #'cddr
                while (keywordp (first tail))
                thereis (member (first tail) '(:renderer :context :not-found :csrf-options) :test #'eq)))))

  (defun %expand-mer-def-handler (name req clauses-and-body)
    (multiple-value-bind (env-type capabilities error-type _csrf context-pat not-found-msg renderer export-opt body)
        (%parse-handler-options clauses-and-body 'def-handler name)
      (declare (ignore _csrf))
      (let* ((pkg (or (symbol-package name) *package*))
             (def-req-ty (%resolve-mer-default-req-type context-pat pkg)))
        (multiple-value-bind (req-var req-type prefix-steps)
            (effect-ring-internal:expand-ring-destructure
             req
             :default-type def-req-ty
             :decode-body-fn 'effect-ring:decode-body
             :decode-query-fn 'effect-ring:decode-query
             :decode-path-fn 'effect-ring:decode-path)
          (let* ((fn-sig `(,req-type coalton:-> (effect:Effect ,env-type ,error-type (effect-ring:RingResponse ,env-type))))
                 (full-sig (if capabilities `(,@capabilities coalton:=> ,@fn-sig) fn-sig))
                 (wrapped (%compile-mer-handler-body req-var prefix-steps context-pat not-found-msg renderer body)))
            (effect-internal:maybe-wrap-export
             export-opt (list name)
             `(coalton:coalton-toplevel
                (coalton:declare ,name ,full-sig)
                (coalton:define (,name ,req-var)
                  ,wrapped))))))))

  (effect-ring-internal:register-def-handler-hook
   #'%mer-def-handler-applies-p
   #'%expand-mer-def-handler))

(effect-internal:defmacro! mer:def-exception-handler (name (req err) &body clauses-and-body)
  "Define a First-Imposition Pyramid MultiView exception handler `(req err)` built on `cl/effect_ring`
   with Ring destructuring, bare keywordized Ring response maps, transparent `LiftMer`, and `:renderer` support."
  (multiple-value-bind (env-type capabilities error-type _csrf _ctx _nf renderer export-opt body)
      (%parse-handler-options clauses-and-body 'def-exception-handler name)
    (declare (ignore _csrf _ctx _nf))
    (let* ((pkg (or (symbol-package name) *package*))
           (def-req-ty (%resolve-mer-default-req-type nil pkg)))
      (multiple-value-bind (req-var req-type prefix-steps)
          (effect-ring-internal:expand-ring-destructure
           req
           :default-type def-req-ty
           :decode-body-fn 'effect-ring:decode-body
           :decode-query-fn 'effect-ring:decode-query
           :decode-path-fn 'effect-ring:decode-path)
        (let* ((err-var  (if (consp err) (first err) err))
               (err-type (if (consp err) (second err) 'mer:MerError))
               (fn-sig   `(,req-type coalton-prelude:* ,err-type
                                     coalton:-> (effect:Effect ,env-type ,error-type (effect-ring:RingResponse ,env-type))))
               (full-sig (if capabilities `(,@capabilities coalton:=> ,@fn-sig) fn-sig))
               (wrapped  (%compile-mer-handler-body req-var prefix-steps nil "Resource not found" renderer body)))
          (effect-internal:maybe-wrap-export
           export-opt (list name)
           `(coalton:coalton-toplevel
              (coalton:declare ,name ,full-sig)
              (coalton:define (,name ,req-var ,err-var)
                ,wrapped))))))))

(effect-internal:defmacro! mer:def-request-method (name params-and-ret &body clauses-and-body)
  "Define a statically typed Pyramid request method (`config.add_request_method(..., reify=True)`)
   with automatic per-request memoization when `:reify True` and compile-time registration for `def-app`:
     (def-request-method cafe-roast-batch ((req (MerRequest CafeRootResource)) -> :string)
       :name :roast-batch :reify True
       (eff:eff-succeed \"2026-Q4-Single-Origin-Ethiopia\"))"
  (let* ((arrow-pos (position-if (lambda (x) (and (symbolp x) (string= (symbol-name x) "->"))) params-and-ret))
         (req-param (first params-and-ret))
         (ret-spec  (when arrow-pos (nth (1+ arrow-pos) params-and-ret)))
         (pkg       (or (symbol-package name) *package*))
         (mname     (%canonical-param-key name "Request method"))
         (reify-p   nil)
         (env-type  'mer:MerEnv)
         (has-env   nil)
         (capabilities nil)
         (export-opt :auto)
         (body      clauses-and-body))
    (unless (and arrow-pos (= arrow-pos 1) ret-spec)
      (error "def-request-method ~S expects `((req [Type]) -> ReturnType)`, got ~S" name params-and-ret))
    (loop while (and body (keywordp (first body))) do
      (let ((k (pop body)) (v (pop body)))
        (case k
          (:name         (setf mname (%canonical-param-key v "Request method")))
          (:reify        (setf reify-p (effect-internal:opt-true-p v)))
          (:env          (setf env-type v has-env t))
          (:capabilities (setf capabilities (%normalize-capability-list v)))
          (:export       (setf export-opt v))
          (otherwise     (error "Unknown option ~S in def-request-method ~S (allowed: :name :reify :env :capabilities :export)" k name)))))
    (let* ((req-var    (if (consp req-param) (first req-param) req-param))
           (req-type   (if (consp req-param) (effect-internal:resolve-type-spec (second req-param)) '(mer:MerRequest :ctx)))
           (ret-type   (effect-internal:resolve-type-spec ret-spec))
           (eff-env    (if (and capabilities (not has-env)) :r env-type))
           (fn-sig     `(,req-type coalton:-> (effect:Effect ,eff-env mer:MerError ,ret-type)))
           (full-sig   (if capabilities `(,@capabilities coalton:=> ,@fn-sig) fn-sig))
           (cache-key  (concatenate 'string "mer:rm:" mname))
           (erased-sym (effect-internal:symb-in pkg "%" name "-ERASED"))
           (erased-sig `(,req-type coalton:-> (effect:Effect ,eff-env mer:MerError effect:RawVal)))
           (full-erased-sig (if capabilities `(,@capabilities coalton:=> ,@erased-sig) erased-sig))
           (compute-body `(coalton:do ,@body))
           (final-body
             (if reify-p
                 `(coalton:match (mer:request-reified-get ,req-var ,cache-key)
                    ((coalton-prelude:Some ,g!cached)
                     (effect:eff-succeed (coalton:lisp (coalton:-> ,ret-type) (,g!cached) ,g!cached)))
                    ((coalton-prelude:None)
                     (coalton:do
                       (,g!val coalton:<- ,compute-body)
                       (coalton:_ coalton:<-
                        (effect:eff-sync
                         (coalton:fn ()
                           (coalton:progn
                             (mer:request-reified-set ,req-var ,cache-key
                                                      (coalton:lisp (coalton:-> effect:RawVal) (,g!val) ,g!val))
                             coalton:Unit))))
                       (effect:eff-succeed ,g!val))))
                 compute-body)))
      (register-defined-request-method name mname reify-p erased-sym)
      (effect-internal:maybe-wrap-export
       export-opt (list name)
       `(progn
          (eval-when (:compile-toplevel :load-toplevel :execute)
            (register-defined-request-method ',name ,mname ,(not (null reify-p)) ',erased-sym))
          (coalton:coalton-toplevel
            (coalton:declare ,name ,full-sig)
            (coalton:define (,name ,req-var) ,final-body)
            (coalton:declare ,erased-sym ,full-erased-sig)
            (coalton:define (,erased-sym ,g!r)
              (effect:eff-map (coalton:fn (,g!v) (coalton:lisp (coalton:-> effect:RawVal) (,g!v) ,g!v))
                              (,name ,g!r)))))))))

(effect-internal:defmacro! mer:def-page (name params &body body)
  "Define a typed `@ui-sdk/web` MER page returning `(HtmlSink -> (Effect :r HtmlError Unit))`.
   Automatically types bare `req` parameters as `(MerRequest :ctx)`, provides `(HasRuntime :r)`
   + `(HasI18n :r)` (and `(HasIdentity :r)` when `:csrf-req` is used), supports keyword
   `:capabilities (:html ...)`, and auto-binds free `locale`, `lang`, and `nonce` from `req`."
  (unless (symbolp name)
    (error "def-page expects a symbol name, got ~S" name))
  (let ((pkg (or (symbol-package name) *package*))
        (extra-caps nil)
        (export-opt :auto)
        (html-body body))
    (loop while (and (consp html-body) (keywordp (car html-body))) do
      (case (car html-body)
        (:capabilities (setf extra-caps (%normalize-capability-list (second html-body))
                             html-body (cddr html-body)))
        (:export       (setf export-opt (second html-body) html-body (cddr html-body)))
        (otherwise     (return))))
    (multiple-value-bind (constraints define-params pos-types key-sigs)
        (effect-html-internal:parse-html-params
         params 'def-page
         :untyped-resolver (lambda (sym)
                             (declare (ignore sym))
                             '(mer:MerRequest :ctx)))
      (let* ((needs-identity (%tree-uses-sym-p html-body :csrf-req))
             (base-caps (append '((effect:HasRuntime :r) (effect:HasI18n :r))
                                (when needs-identity '((effect:HasIdentity :r)))))
             (all-caps (%dedup-capabilities
                        (if (or constraints extra-caps)
                            (append constraints extra-caps
                                    (when needs-identity '((effect:HasIdentity :r))))
                            base-caps)))
             (ret-type '(effect-html:HtmlSink coalton:-> (effect:Effect :r effect-html:HtmlError coalton:Unit)))
             (full-type (effect-html-internal:build-html-fn-type all-caps pos-types key-sigs ret-type))
             (compiled-body (effect-html-internal:compile-html-sequence g!sink html-body))
             ;; Locate first `MerRequest` parameter so free `locale`/`lang`/`nonce` can be auto-bound cleanly
             (param-names (loop for p in define-params
                                unless (member p '(coalton:&key &key) :test #'eq)
                                  collect (if (consp p) (first p) p)))
             (req-param (loop for p in param-names
                              for ty in pos-types
                              when (and (consp ty) (eq (first ty) 'mer:MerRequest))
                                return p))
             (auto-bindings
               (when req-param
                 (let ((loc-sym   (intern "LOCALE" pkg))
                       (lang-sym  (intern "LANG" pkg))
                       (nonce-sym (intern "NONCE" pkg))
                       (binds nil))
                   (when (and (not (member loc-sym param-names :test #'eq))
                              (%tree-free-sym-p compiled-body loc-sym))
                     (push `(,loc-sym (mer/dsl:effective-locale ,req-param)) binds))
                   (when (and (not (member lang-sym param-names :test #'eq))
                              (%tree-free-sym-p compiled-body lang-sym))
                     (push `(,lang-sym (mer/dsl::req-lang ,req-param)) binds))
                   (when (and (not (member nonce-sym param-names :test #'eq))
                              (%tree-free-sym-p compiled-body nonce-sym))
                     (push `(,nonce-sym (effect-ring:get ,req-param :csp-nonce)) binds))
                   (nreverse binds))))
             (final-body (if auto-bindings
                             `(coalton:let ,auto-bindings ,compiled-body)
                             compiled-body)))
        (effect-internal:maybe-wrap-export
         export-opt (list name)
         `(progn
            (eval-when (:compile-toplevel :load-toplevel :execute)
              (effect-html-internal:register-html-component ',name))
            (coalton:coalton-toplevel
              (coalton:declare ,name ,full-type)
              (coalton:define (,name ,@define-params)
                (coalton:fn (,g!sink) ,final-body)))))))))

(effect-internal:defmacro! mer:def-tween (name (next req) &body clauses-and-body)
  "Define a typed MER Pyramid tween spec `(Void -> (TweenSpec Env :ctx))` with implicit `coalton:do`.
   Registers compile-time metadata so `def-app (:tweens name)` needs no duplicate `:over`/`:under`/`:factory`."
  (labels ((norm-tween-ref (x)
             (cond
               ((eq x :ingress) 'mer:tween-ingress)
               ((eq x :excview) 'mer:tween-excview)
               ((eq x :main)    'mer:tween-main)
               ((keywordp x)    (substitute #\: #\/ (string-downcase (symbol-name x))))
               (t x))))
    (let ((pkg         (or (symbol-package name) *package*))
          (tween-name  (%canonical-tween-name name))
          (over-raw    '(:excview))
          (under-raw   '(:ingress))
          (over-list   '(mer:tween-excview))
          (under-list  '(mer:tween-ingress))
          (env-type    'mer:MerEnv)
          (capabilities nil)
          (has-env     nil)
          (export-opt  :auto)
          (body        clauses-and-body))
      (loop while (and body (keywordp (first body))) do
        (let ((k (pop body)) (v (pop body)))
          (case k
            (:name         (setf tween-name (%canonical-tween-name v)))
            (:over         (let ((items (if (listp v) v (list v))))
                             (setf over-raw items
                                   over-list (mapcar #'norm-tween-ref items))))
            (:under        (let ((items (if (listp v) v (list v))))
                             (setf under-raw items
                                   under-list (mapcar #'norm-tween-ref items))))
            (:env          (setf env-type v has-env t))
            (:capabilities (setf capabilities (%normalize-capability-list v)))
            (:export       (setf export-opt v))
            (otherwise     (error "Unknown option ~S in def-tween ~S" k name)))))
      (let* ((over-canon  (%as-name-list over-raw #'%canonical-tween-name))
             (under-canon (%as-name-list under-raw #'%canonical-tween-name))
             (eff-env     (if (and capabilities (not has-env)) :r env-type))
             (void-sym    (intern "VOID" pkg))
             (fn-sig      `(,void-sym coalton:-> (mer:TweenSpec ,eff-env :ctx)))
             (full-sig    (if capabilities `(,@capabilities coalton:=> ,@fn-sig) fn-sig))
             (compiled    (effect-ring-internal:transform-ring-body-exprs
                           body
                           :lift-step-fn 'mer/dsl::lift-mer
                           :lift-return-fn 'mer/dsl::into-mer-return)))
        (register-defined-tween name tween-name over-canon under-canon)
        (effect-internal:maybe-wrap-export
         export-opt (list name)
         `(progn
            (eval-when (:compile-toplevel :load-toplevel :execute)
              (register-defined-tween ',name ,tween-name ',over-canon ',under-canon))
            (coalton:coalton-toplevel
              (coalton:declare ,name ,full-sig)
              (coalton:define (,name)
                (mer::%make-tween-spec
                 ,tween-name
                 (coalton:make-list ,@over-list)
                 (coalton:make-list ,@under-list)
                 (coalton:fn (,next)
                   (coalton:fn (,req)
                     ,compiled)))))))))))

(effect-internal:defmacro! mer:def-before-render (name (req) &body clauses-and-bindings)
  "Define a declarative `BeforeRender` subscriber binding `(key value-expr)` pairs into renderer globals
   (defaulting `:env MerEnv`, optionally filtered by `:renderer :name` and preceded by `:do (...)`)."
  (let ((pkg      (or (symbol-package name) *package*))
        (renderer nil)
        (env-type 'mer:MerEnv)
        (do-steps nil)
        (export-opt :auto)
        (bindings clauses-and-bindings))
    (loop while (and bindings (keywordp (first bindings))) do
      (let ((k (pop bindings)) (v (pop bindings)))
        (case k
          (:renderer (setf renderer (if (keywordp v) (string-downcase (symbol-name v)) v)))
          (:env      (setf env-type v))
          (:do       (setf do-steps v))
          (:export   (setf export-opt v))
          (otherwise (error "Unknown option ~S in def-before-render ~S" k name)))))
    (let* ((req-used (or (some (lambda (b) (%tree-uses-sym-p (second b) req)) bindings)
                         (some (lambda (s) (%tree-uses-sym-p s req)) do-steps)))
           (req-bind (if req-used req 'coalton:_))
           (ren-bind (if renderer g!ren 'coalton:_))
           (sub-name (string-downcase (symbol-name name)))
           (void-sym (intern "VOID" pkg))
           (set-step `(effect:eff-sync
                       (coalton:fn ()
                         (coalton:progn
                           ,@(mapcar (lambda (b)
                                       (let* ((bk (first b))
                                              (k-str (if (keywordp bk)
                                                         (substitute #\_ #\- (string-downcase (symbol-name bk)))
                                                         bk)))
                                         `(mer/dsl::%before-render-set! ,g!bag ,k-str ,(second b))))
                                     bindings)
                           coalton:Unit))))
           (action-body (if do-steps
                            `(coalton:do ,@do-steps ,set-step)
                            set-step))
           (guarded-body (if renderer
                             `(coalton:if (coalton-prelude:== ,g!ren ,renderer)
                                          ,action-body
                                          (effect:eff-unit))
                             action-body)))
      (effect-internal:maybe-wrap-export
       export-opt (list name)
       `(coalton:coalton-toplevel
          (coalton:declare ,name (,void-sym coalton:-> (mer:SubscriberEntry ,env-type)))
          (coalton:define (,name)
            (mer:make-subscriber-entry
             mer:EvtBeforeRender ,sub-name
             (coalton:fn (,g!ev)
               (coalton:match ,g!ev
                 ((mer:BeforeRenderEvent ,req-bind ,ren-bind ,g!bag) ,guarded-body)
                 (coalton:_ (effect:eff-unit)))))))))))

(effect-internal:defmacro! mer:def-acl-resource (type-name fields &key (name nil has-name) acl
                                                                       (parent 'coalton-prelude:None)
                                                                       (prefix nil) (eq t) (export :auto))
  "Define a First-Imposition Pyramid ACL resource struct with `ResourceNode` & `HasAcl` instances.
   Binds a single Coalton-typed `self` anaphor inside `:name`, `:parent`, and `:acl` clauses."
  (let* ((pkg        (or (symbol-package type-name) *package*))
         (self-sym   (intern "SELF" pkg))
         (lineage-fn (effect-internal:symb-in pkg "%ACL-LINEAGE-" type-name))
         (n-expr     (if has-name name (string-downcase (symbol-name type-name))))
         (acl-code   (%compile-acl-expr acl))
         (self-in-n  (%tree-uses-sym-p n-expr self-sym))
         (self-in-a  (%tree-uses-sym-p acl-code self-sym))
         (self-in-p  (%tree-uses-sym-p parent self-sym)))
    `(progn
       (effect:def-record ,type-name (:prefix ,(or prefix (effect-internal:camel->kebab type-name))
                                      :eq ,eq :export ,export)
         ,@fields)
       (coalton:coalton-toplevel
         (coalton:define-instance (mer:ResourceNode ,type-name)
           (coalton:define (mer:resource-parent ,(if self-in-p self-sym 'coalton:_)) ,parent)
           (coalton:define (mer:resource-name   ,(if self-in-n self-sym 'coalton:_)) ,n-expr))
         (coalton:define-instance (mer:HasAcl ,type-name)
           (coalton:define (mer:resource-acl    ,(if self-in-a self-sym 'coalton:_)) ,acl-code))
         (coalton:declare ,lineage-fn (,type-name coalton:-> (coalton:List (coalton:List mer:AclAce))))
         (coalton:define (,lineage-fn ,g!ctx)
           (coalton-prelude:map mer:resource-acl (mer:lineage ,g!ctx))))
       (cl:defmethod mer-internal:context-acl-lineage ((,g!ctx ,type-name))
         (coalton:call-coalton-function ,lineage-fn ,g!ctx))
       (cl:defmethod mer-internal:context-type-name ((,g!ctx ,type-name))
         ,(symbol-name type-name)))))

;;; 2b. Declarative Pyramid Resource-Tree Macro (`mer:def-resource-tree`) -----

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun %parse-resource-clause (clause pkg)
    (let ((kind (first clause))
          (struct-name (second clause))
          (fields (third clause))
          (rest (cdddr clause))
          (ctor nil) (parent nil) (name-expr nil) (has-name nil)
          (acl-expr nil) (child-params nil) (child-body nil) (child-async nil))
      (unless (member kind '(:root :node :leaf) :test #'eq)
        (error 'mer:mandrill-mer-config-error
               :diagnostic (format nil "def-resource-tree expects :root, :node, or :leaf, got ~S" kind)))
      (loop while rest do
        (let ((kw (pop rest)))
          (case kw
            (:ctor   (setf ctor (pop rest)))
            (:parent (setf parent (pop rest)))
            (:name   (setf name-expr (pop rest) has-name t))
            (:acl    (setf acl-expr (pop rest)))
            (:child
             (setf child-params (pop rest) child-body (pop rest) child-async nil))
            (:async-child
             (setf child-params (pop rest) child-body (pop rest) child-async t))
            (otherwise
             (error 'mer:mandrill-mer-config-error
                    :diagnostic (format nil "Unknown option ~S in def-resource-tree node ~S" kw struct-name))))))
      (when (and (eq kind :root) parent)
        (error 'mer:mandrill-mer-config-error
               :diagnostic (format nil "def-resource-tree :root ~S cannot specify :parent" struct-name)))
      (when (and (not (eq kind :root)) (null parent))
        (error 'mer:mandrill-mer-config-error
               :diagnostic (format nil "def-resource-tree ~S ~S requires :parent" kind struct-name)))
      (when (and (not (eq kind :root)) (not has-name))
        (error 'mer:mandrill-mer-config-error
               :diagnostic (format nil "def-resource-tree ~S ~S requires :name" kind struct-name)))
      (list :kind kind
            :struct struct-name
            :fields fields
            :ctor (or ctor (intern (format nil "~A-NODE" (symbol-name struct-name)) pkg))
            :parent parent
            :name-expr (if has-name name-expr "")
            :acl-expr acl-expr
            :child-params child-params
            :child-body child-body
            :child-async child-async))))

;;; 2c. Declarative Custom Renderer Macro (`mer:def-renderer`) & Checked `t!` -

(effect-internal:defmacro! mer:def-renderer (name params &body clauses-and-body)
  "Define a custom MER `NamedRenderer` and its `<name>-registry` builder in one declarative form.
   Options: `:name :wire-name`, `:registry-fn fn-sym`, `:override cl:t`, `:export :auto`."
  (unless (and (consp params) (null (rest params)))
    (error "def-renderer ~S expects exactly one RendererInput parameter, got ~S" name params))
  (let* ((pkg         (or (symbol-package name) *package*))
         (input-param (first params))
         (input-var   (if (consp input-param) (first input-param) input-param))
         (ren-name    (string-downcase (symbol-name name)))
         (reg-fn      (effect-internal:symb-in pkg name "-REGISTRY"))
         (override-p  nil)
         (export-opt  :auto)
         (body        clauses-and-body))
    (loop while (and body (keywordp (first body))) do
      (let ((k (pop body)) (v (pop body)))
        (case k
          (:name        (setf ren-name (if (keywordp v) (string-downcase (symbol-name v)) v)))
          (:registry-fn (setf reg-fn v))
          (:override    (setf override-p (effect-internal:opt-true-p v)))
          (:export      (setf export-opt v))
          (otherwise    (error "Unknown option ~S in def-renderer ~S" k name)))))
    (when (null body)
      (error "def-renderer ~S requires a body expression returning (Result MerError (RingResponse :r)) or a bare Ring response map" name))
    (let* ((void-sym  (intern "VOID" pkg))
           (raw-last  (car (last body)))
           (body-form (cond
                        ((and (null (cdr body)) (effect-ring-internal:ring-response-map-head-p raw-last))
                         `(coalton-prelude:Ok ,(effect-ring-internal:expand-ring-response-map raw-last)))
                        ((null (cdr body)) raw-last)
                        (t `(coalton:progn ,@body))))
           (add-op    (if override-p 'mer:registry-override-renderer 'mer:registry-add-renderer)))
      (register-defined-renderer name ren-name reg-fn override-p)
      (effect-internal:maybe-wrap-export
       export-opt (list name reg-fn)
       `(progn
          (eval-when (:compile-toplevel :load-toplevel :execute)
            (register-defined-renderer ',name ,ren-name ',reg-fn ,(not (null override-p))))
          (coalton:coalton-toplevel
            (coalton:declare ,name (,void-sym coalton:-> (mer:NamedRenderer :r)))
            (coalton:define (,name)
              (mer::%make-named-renderer ,ren-name
                (coalton:fn (,input-var) ,body-form)))
            (coalton:declare ,reg-fn (,void-sym coalton:-> (mer:RendererRegistry :r)))
            (coalton:define (,reg-fn)
              (coalton:match (,add-op (mer:default-renderer-registry) (,name))
                ((coalton-prelude:Ok ,g!reg) ,g!reg)
                ((coalton-prelude:Err coalton:_) (mer:default-renderer-registry))))))))))

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun %parse-and-validate-t!-args (args)
    (unless (>= (length args) 2)
      (effect-html-internal:html-compile-error
       "t! expects `(t! req-or-locale :message-key [:catalog cat] [:param expr ...])`, got ~S" args))
    (let* ((raw-src   (first args))
           (key-desig (second args))
           (rest      (cddr args))
           (catalog   nil)
           (arg-plist nil))
      (unless (evenp (length rest))
        (effect-html-internal:html-compile-error
         "Malformed keyword arguments in `(t! ~S ~S ...)`: ~S" raw-src key-desig rest))
      (loop for (k v) on rest by #'cddr do
        (cond
          ((and (eq k :catalog) (symbolp v) (effect-server-web-internal:find-i18n-catalog v))
           (setf catalog v))
          (t
           (push k arg-plist)
           (push v arg-plist))))
      (multiple-value-bind (canonical-key validated-pairs)
          (effect-server-web-internal:validate-i18n-call
           key-desig (nreverse arg-plist) :catalog catalog :package *package*)
        (let ((args-expr
                (if (null validated-pairs)
                    'coalton:Nil
                    `(coalton:make-list
                      ,@(mapcar (lambda (p)
                                  `(coalton-prelude:Tuple ,(car p)
                                                          (effect-html:i18n-arg-str ,(cdr p))))
                                validated-pairs)))))
          (values raw-src canonical-key args-expr)))))

  (effect-html-internal:register-html-expander
   'mer/dsl:t!
   (lambda (sink-var args)
     (multiple-value-bind (src-expr canonical-key args-expr) (%parse-and-validate-t!-args args)
       `(mer/dsl::%t-into-sink ,sink-var ,src-expr ,canonical-key ,args-expr))))

  (effect-html-internal:register-html-attr-effect-expander
   'mer/dsl:t!
   (lambda (sink-var attr-name form)
     (multiple-value-bind (src-expr canonical-key args-expr) (%parse-and-validate-t!-args (cdr form))
       `(mer/dsl::%t-into-attr ,sink-var ,attr-name ,src-expr ,canonical-key ,args-expr)))))

(defmacro mer/dsl:t! (src key &rest args)
  "Compile-time checked request-pinned i18n translation (`(Effect :r MerError String)` in Coalton `do`;
   also intercepted directly in `def-html` / `def-page` text children AND HTML attributes)."
  (multiple-value-bind (src-expr canonical-key args-expr)
      (%parse-and-validate-t!-args (list* src key args))
    `(mer/dsl::%t-text ,src-expr ,canonical-key ,args-expr)))

;;; 2d. Compile-Time-Checked Named SQL Parameter Macros (`db-query`, `db-exec`, ...)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun %expand-db-op (fn-sym req query args label)
    (cond
      ((null args)
       `(,fn-sym ,req ,query coalton:Unit))
      ((and (= (length args) 1) (not (keywordp (first args))))
       `(,fn-sym ,req ,query ,(first args)))
      ((keywordp (first args))
       `(,fn-sym ,req ,query ,(effect-sql-internal:expand-named-sql-params query args label)))
      (t
       `(,fn-sym ,req ,query ,(effect-sql-internal:expand-variadic-sql-params args))))))

(defmacro mer/dsl:db-query (req query &rest args)
  "Execute verified query in `req`'s Turso MVCC transaction.
   Accepts 0 args `(db-query req list-all-orders)`, named params
   `(db-query req list-active-drinks :category-id cat-opt)`, or positional params."
  (%expand-db-op 'mer/dsl::%db-query req query args "db-query"))

(defmacro mer/dsl:db-query-one (req query &rest args)
  "Execute verified single-row query in `req`'s Turso MVCC transaction."
  (%expand-db-op 'mer/dsl::%db-query-one req query args "db-query-one"))

(defmacro mer/dsl:db-query-opt (req query &rest args)
  "Execute verified optional-row query in `req`'s Turso MVCC transaction."
  (%expand-db-op 'mer/dsl::%db-query-opt req query args "db-query-opt"))

(defmacro mer/dsl:db-exec (req query &rest args)
  "Execute verified DML statement (`def-insert`/`def-update`/`def-turso-query`) with compile-time-checked named params."
  (%expand-db-op 'mer/dsl::%db-exec req query args "db-exec"))

(defmacro mer/dsl:db-find-or-404 (req query &rest args)
  "Query a single row in `req`'s Turso MVCC tx or fail with 404 Not Found.
   Accepts named form `(db-find-or-404 req drink-by-slug :slug s :not-found \"...\")`
   or positional form `(db-find-or-404 req drink-by-slug s \"...\")`."
  (cond
    ((and (= (length args) 2) (not (keywordp (first args))))
     `(mer/dsl::%db-find-or-404 ,req ,query ,(first args) ,(second args)))
    ((and (consp args) (keywordp (first args)))
     (unless (evenp (length args))
       (error "db-find-or-404 keyword form requires even key/value pairs, got ~S" args))
     (let ((msg-expr nil) (param-kv nil))
       (loop for (k v) on args by #'cddr do
         (if (member k '(:not-found :message) :test #'eq)
             (setf msg-expr v)
             (progn (push k param-kv) (push v param-kv))))
       (unless msg-expr
         (error "db-find-or-404 named form requires :not-found \"message\", got ~S" args))
       (let* ((ordered-kv (nreverse param-kv))
              (params-form (if ordered-kv
                               (effect-sql-internal:expand-named-sql-params query ordered-kv "db-find-or-404")
                               'coalton:Unit)))
         `(mer/dsl::%db-find-or-404 ,req ,query ,params-form ,msg-expr))))
    (t
     (error "db-find-or-404 expects `(db-find-or-404 req q :param v :not-found msg)` or `(db-find-or-404 req q params msg)`, got ~S" args))))

;;; 2e. Effect Verification Check Macro (`mer-testing:def-effect-check`) ------

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defparameter *check-lift-skip-heads*
    '("LET" "IF" "MATCH" "COND" "DO" "PROGN" "WHEN" "UNLESS"
      "EFF-ASK" "EFF-ASKS" "EFF-SUCCEED" "EFF-UNIT" "EFF-SYNC" "EFF-EXIT"
      "EFF-FAIL" "EFF-WHEN" "EFF-UNLESS" "EFF-VOID" "EFF-IGNORE"
      "EFF-BRACKET" "EFF-ENSURING" "EFF-FLAT-MAP" "EFF-MAP"
      "EFF-CATCH-ALL" "EFF-CATCH-SOME" "EFF-FROM-EXIT" "EFF-FROM-RESULT"
      "EFF-FROM-OPTIONAL" "EFF-SLEEP" "EFF-FORK" "EFF-JOIN" "EFF-AWAIT"
      "EFF-PAR-ZIP" "EFF-RACE" "EFF-CHECK-INTERRUPT" "EFF-INTERRUPTIBLE"
      "EFF-UNINTERRUPTIBLE" "EFF-FOLD-CAUSE"
      "REQUIRE" "REQUIRE-NON-EMPTY" "ERR->STRING" "RESULT-ERR->STRING" "CHECK-LIFT"
      "ASSERT-TRUE" "ASSERT-EQ" "ASSERT-CONTAINS" "ASSERT-ALLOWED" "ASSERT-DENIED"
      "REF-NEW" "REF-GET" "REF-SET" "REF-MODIFY" "REF-UPDATE" "REF-INC!"
      "DEFERRED-NEW" "DEFERRED-COMPLETE" "DEFERRED-AWAIT"
      "LATCH-NEW" "LATCH-COUNT-DOWN" "LATCH-AWAIT"
      "QUEUE-NEW" "QUEUE-OFFER" "QUEUE-TAKE"
      "WATCH-NEW" "WATCH-SEND" "WATCH-BORROW" "WATCH-CHANGED"
      "SUB-REF-NEW" "SUB-REF-GET" "SUB-REF-MODIFY" "SUB-REF-CHANGES"
      "IDENTITY-CHECK-PERMISSION"
      "LOG!" "METRIC!" "CURRENT-SPAN"))

  (defun %should-check-lift-p (expr)
    (cond
      ((not (consp expr)) nil)
      ((symbolp (first expr))
       (not (member (string-upcase (symbol-name (first expr)))
                    *check-lift-skip-heads* :test #'string=)))
      (t t)))

  (defun %classify-coalton-return-kind (sym)
    "Inspect public `coalton:describe-type-of` for SYM to distinguish `:effect`, `:result`, or NIL."
    (when (and (symbolp sym) (not (keywordp sym)))
      (let ((desc (ignore-errors
                    (with-output-to-string (*standard-output*)
                      (coalton:describe-type-of sym)))))
        (when (and (stringp desc) (plusp (length desc)))
          (let* ((arrow-pos (or (search "→" desc :from-end t)
                                (search "->" desc :from-end t)))
                 (tail (string-trim '(#\Space #\Tab #\Newline #\Return #\()
                                    (if arrow-pos
                                        (subseq desc (+ arrow-pos (if (search "→" desc :from-end t) 1 2)))
                                        desc))))
            (cond
              ((or (search "EFFECT:EFFECT " tail) (search ":EFFECT " tail)
                   (and (>= (length tail) 7) (string= (subseq tail 0 7) "EFFECT ")))
               :effect)
              ((or (search "COALTON/CLASSES:RESULT " tail) (search ":RESULT " tail)
                   (and (>= (length tail) 7) (string= (subseq tail 0 7) "RESULT ")))
               :result)
              (t nil)))))))

  (defun %wrap-check-lift (expr)
    "Lift EXPR cleanly into `(Effect :r String :a)` preserving full Hindley-Milner `:r` unification."
    (let* ((probe (if (and (consp expr) (symbolp (first expr)) (macro-function (first expr)))
                      (or (ignore-errors (macroexpand-1 expr)) expr)
                      expr))
           (head (when (consp probe) (first probe)))
           (kind (cond
                   ((symbolp head) (%classify-coalton-return-kind head))
                   ((and (consp head) (symbolp (first head)))
                    (%classify-coalton-return-kind (first head)))
                   (t nil))))
      (case kind
        (:effect `(effect:err->string ,expr))
        (:result `(effect:result-err->string ,expr))
        (otherwise `(mer/dsl::%check-lift ,expr)))))

  (defun %transform-with-span-form (form)
    (let* ((span-name (second form))
           (rest (cddr form))
           (kw-opts nil))
      (loop while (and rest (consp (cdr rest))
                       (member (first rest) '(:kind :level :parent :attrs) :test #'eq))
            do (push (pop rest) kw-opts)
               (push (pop rest) kw-opts))
      `(effect-otel:with-span ,span-name
         ,@(nreverse kw-opts)
         ,@(mapcar #'%transform-check-step rest))))

  (defun %transform-check-step (step)
    (cond
      ((and (consp step) (symbolp (first step))
            (string-equal (symbol-name (first step)) "LET"))
       step)
      ((and (consp step) (eq (first step) 'effect-otel:with-span) (consp (cdr step)))
       (%transform-with-span-form step))
      ((and (consp step) (>= (length step) 3) (symbolp (second step))
            (string= (symbol-name (second step)) "<-"))
       (let ((rhs (third step)))
         `(,(first step) ,(second step)
           ,(cond
              ((and (consp rhs) (eq (first rhs) 'effect-otel:with-span) (consp (cdr rhs)))
               (%transform-with-span-form rhs))
              ((%should-check-lift-p rhs) (%wrap-check-lift rhs))
              (t rhs)))))
      ((%should-check-lift-p step)
       (%wrap-check-lift step))
      (t step))))

(effect-internal:defmacro! mer-testing:def-effect-check (name params &body clauses-and-body)
  "Define a typed Coalton smoke/integration check in `#:mer-testing` returning
   `(Effect MerEnv String Unit)` with implicit `do` that automatically lifts
   `HasErrorMessage` `Effect`s and `Result`s via `mer/dsl::%check-lift`:
     (def-effect-check verify-auth ((budget :raw))
       (pol <- (mer:identity-security-policy-from-budget budget))
       (uid <- (id:identity-signup \"a@b.test\" \"StrongPass123!\" (budget-cap :identity *app*)))
       (assert-true (non-empty? (id:identity-user-id-raw uid)) \"empty uid\"))"
  (let ((pkg (or (symbol-package name) *package*))
        (env-type 'mer:MerEnv)
        (has-env nil)
        (capabilities nil)
        (ret-type 'coalton:Unit)
        (export-opt :auto)
        (body clauses-and-body))
    (loop while (and body (keywordp (first body))) do
      (let ((k (pop body)) (v (pop body)))
        (case k
          (:env          (setf env-type v has-env t))
          (:capabilities (setf capabilities (%normalize-capability-list v)))
          (:return       (setf ret-type (effect-internal:resolve-type-spec v)))
          (:export       (setf export-opt v))
          (otherwise     (error "Unknown option ~S in def-effect-check ~S" k name)))))
    (let* ((eff-env (if (and capabilities (not has-env)) :r env-type))
           (void-sym (intern "VOID" pkg))
           (param-vars nil)
           (param-types nil))
      (dolist (p params)
        (unless (and (consp p) (= (length p) 2) (symbolp (first p)))
          (error "def-effect-check ~S parameter must be (var type), got ~S" name p))
        (push (first p) param-vars)
        (push (effect-internal:resolve-type-spec (second p)) param-types))
      (setf param-vars (nreverse param-vars)
            param-types (nreverse param-types))
      (let* ((lhs-types (if param-types
                            (loop for ty in param-types
                                  for i from 0
                                  when (> i 0) collect 'coalton-prelude:*
                                  collect ty)
                            (list void-sym)))
             (fn-sig `(,@lhs-types coalton:-> (effect:Effect ,eff-env coalton:String ,ret-type)))
             (full-sig (if capabilities `(,@capabilities coalton:=> ,@fn-sig) fn-sig))
             (steps (mapcar #'%transform-check-step body)))
        (effect-internal:maybe-wrap-export
         export-opt (list name)
         `(coalton:coalton-toplevel
            (coalton:declare ,name ,full-sig)
            (coalton:define (,name ,@param-vars)
              (coalton:do ,@steps))))))))

