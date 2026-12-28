;;;; cl/mer/router-compiler.lisp
;;;;
;;;; Single-source-of-truth live router builder (`mer:compile-app-router`)
;;;; wiring routes, views, tweens, renderers, subscribers, ACL/security, and
;;;; mathematically derived HTML/JSON response budgets from `def-app`.

(in-package #:mer-internal)

;;; 3. Single-Source-of-Truth Live Router Builder (`mer:compile-app-router`) --

(defun %method-keyword->coalton-method (kw)
  (let ((name (string-upcase (if (symbolp kw) (symbol-name kw) (princ-to-string kw)))))
    (cond
      ((string= name "GET")     (coalton:coalton effect-server:MethodGet))
      ((string= name "POST")    (coalton:coalton effect-server:MethodPost))
      ((string= name "PUT")     (coalton:coalton effect-server:MethodPut))
      ((string= name "PATCH")   (coalton:coalton effect-server:MethodPatch))
      ((string= name "DELETE")  (coalton:coalton effect-server:MethodDelete))
      ((string= name "HEAD")    (coalton:coalton effect-server:MethodHead))
      ((string= name "OPTIONS") (coalton:coalton effect-server:MethodOptions))
      ((or (string= name "*") (string= name "ANY")) (coalton:coalton effect-server:MethodAny))
      (t (coalton:call-coalton-function effect-server:MethodCustom name)))))

(defun %unwrap-handler-symbol (h)
  (if (and (consp h) (member (first h) '(quote function))) (second h) h))

(defun %resolve-coalton-view-fn (handler-designator)
  (let ((sym (%unwrap-handler-symbol handler-designator)))
    (cond
      ((and (consp sym) (eq (first sym) :static-view))
       (destructuring-bind (_tag prefix dir max-age imm) sym
         (declare (ignore _tag))
         (let ((spec (coalton:call-coalton-function
                      mer::%make-static-view-spec prefix dir max-age (not (null imm)))))
           (coalton:call-coalton-function mer::make-mer-static-view-handler spec))))
      ((and (consp sym) (eq (first sym) :probes-liveness))
       (coalton:call-coalton-function mer:make-probes-liveness-handler (second sym)))
      ((and (consp sym) (eq (first sym) :probes-readiness))
       (let ((svc (second sym))
             (sig (third sym))
             (chk (fourth sym)))
         (coalton:call-coalton-function
          mer:make-probes-readiness-handler
          svc
          sig
          (if chk (%opt-some (%resolve-coalton-view-fn chk)) (%opt-none)))))
      ((and (consp sym) (eq (first sym) :metrics-scrape))
       (coalton:call-coalton-function mer:make-metrics-scrape-handler))
      ((and (consp sym) (eq (first sym) :ws-view))
       (destructuring-bind (_tag hdrs-alist on-conn on-msg on-cls) sym
         (declare (ignore _tag))
         (let ((ct-hdrs (%cl-list->coalton-list
                         (loop for (hn . hv) in hdrs-alist
                               collect (coalton:call-coalton-function effect-server:make-header-pair hn hv))))
               (c-opt (if on-conn (%opt-some (%resolve-coalton-view-fn on-conn)) (%opt-none)))
               (m-opt (if on-msg  (%opt-some (%resolve-coalton-view-fn on-msg))  (%opt-none)))
               (x-opt (if on-cls  (%opt-some (%resolve-coalton-view-fn on-cls))  (%opt-none))))
           (coalton:call-coalton-function mer::make-mer-ws-view-handler ct-hdrs c-opt m-opt x-opt))))
      ((and (consp sym) (eq (first sym) :cms-view))
       (destructuring-bind (_tag vkind ext-desig store-desig &optional layout-desig media-desig) sym
         (declare (ignore _tag))
         (let* ((ext   (%resolve-cms-extension-value ext-desig))
                (store (%resolve-cms-store-value store-desig))
                (media (%resolve-cms-media-store-value media-desig))
                (lay   (if layout-desig
                           (%opt-some (%resolve-coalton-view-fn layout-desig))
                           (%opt-none)))
                (handler
                  (ecase vkind
                    (:dashboard (coalton:call-coalton-function mer::make-cms-dashboard-handler ext store lay))
                    (:sitemap   (coalton:call-coalton-function mer::make-cms-sitemap-handler ext))
                    (:list      (coalton:call-coalton-function mer::make-cms-list-handler ext store lay))
                    (:new       (coalton:call-coalton-function mer::make-cms-new-form-handler ext lay))
                    (:create    (coalton:call-coalton-function mer::make-cms-create-handler ext store lay))
                    (:detail    (coalton:call-coalton-function mer::make-cms-detail-handler ext store lay))
                    (:edit      (coalton:call-coalton-function mer::make-cms-edit-form-handler ext store lay))
                    (:update    (coalton:call-coalton-function mer::make-cms-update-handler ext store lay))
                    (:delete    (coalton:call-coalton-function mer::make-cms-delete-handler ext store)))))
           (if media
               (lambda (req)
                 (coalton:call-coalton-function
                  mer:request-reified-set req "mer:cms:media-store" media)
                 (coalton:call-coalton-function handler req))
               handler))))
      ((and (symbolp sym) (boundp sym))  (symbol-value sym))
      ((and (symbolp sym) (fboundp sym)) (symbol-function sym))
      ((functionp sym)                   sym)
      (t (error "mer:compile-app-router: cannot resolve view handler ~S" handler-designator)))))

(defun %opt-some (val) (coalton:call-coalton-function coalton-prelude:Some val))
(defun %opt-none ()    (coalton:coalton coalton-prelude:None))

(defun %cl-list->coalton-list (items)
  (let ((acc (coalton:coalton coalton:Nil)))
    (dolist (item (reverse items) acc)
      (setf acc (coalton:call-coalton-function coalton:Cons item acc)))))

(defun %unwrap-coalton-result (res context)
  (multiple-value-bind (tag payload)
      (effect-internal:inspect-exit
       (coalton:call-coalton-function
        effect:run-effect-sync
        (coalton:call-coalton-function effect:eff-from-result res)
        effect-internal:*coalton-unit*))
    (if (eq tag :succeeded)
        payload
        (error "~A failed: ~S" context payload))))

(defun %coalton-callable-p (val)
  (or (functionp val)
      (let ((ty (type-of val)))
        (and (symbolp ty) (string-equal (symbol-name ty) "FUNCTION-ENTRY")))))

(defun %resolve-optional-coalton-value (designator)
  "Resolve a Coalton value or 0-arg Coalton thunk symbol/designator from `def-app` clauses.
   Returns NIL when `designator` is a keyword sentinel or a function requiring arguments."
  (let ((sym (%unwrap-handler-symbol designator)))
    (cond
      ((null sym) nil)
      ((keywordp sym) nil)
      ((and (symbolp sym) (boundp sym))
       (let ((val (symbol-value sym)))
         (if (%coalton-callable-p val)
             (handler-case (coalton:call-coalton-function val)
               (error () nil))
             val)))
      ((and (symbolp sym) (fboundp sym))
       (handler-case (funcall (symbol-function sym))
         (error () nil)))
      ((functionp sym)
       (handler-case (funcall sym)
         (error () nil)))
      (t nil))))

(defun %derive-default-security-policy (app-spec budget)
  (let ((declared (mer-app-spec-security-policy app-spec))
        (id-bytes (and (listp budget) (getf budget :identity-bytes 0))))
    (when declared
      (or (let ((resolved (%resolve-optional-coalton-value declared)))
            (cond
              ((null resolved) nil)
              ((typep resolved 'mer:IdentitySecurityPolicy) resolved)
              (t (handler-case
                     (let ((unwrapped (%unwrap-coalton-result resolved "compile-app-router: :security-policy")))
                       (when (typep unwrapped 'mer:IdentitySecurityPolicy) unwrapped))
                   (error () nil)))))
          (when (and (integerp id-bytes) (> id-bytes 0))
            (%unwrap-coalton-result
             (coalton:call-coalton-function mer:identity-security-policy-from-budget budget)
             "compile-app-router: identity-security-policy-from-budget"))))))

(defun %derive-default-session-factory (app-spec budget)
  (let ((declared (mer-app-spec-session-factory app-spec))
        (id-bytes (and (listp budget) (getf budget :identity-bytes 0))))
    (when declared
      (or (let ((resolved (%resolve-optional-coalton-value declared)))
            (cond
              ((null resolved) nil)
              ((typep resolved 'mer:MerEncryptedSessionFactory) resolved)
              (t (handler-case
                     (let ((unwrapped (%unwrap-coalton-result resolved "compile-app-router: :session-factory")))
                       (when (typep unwrapped 'mer:MerEncryptedSessionFactory) unwrapped))
                   (error () nil)))))
          (when (and (integerp id-bytes) (> id-bytes 0))
            (%unwrap-coalton-result
             (coalton:call-coalton-function mer:mer-session-factory-from-budget budget)
             "compile-app-router: mer-session-factory-from-budget"))))))

(defun %db-tx-keyword->coalton (kw)
  (ecase kw
    (:concurrent (coalton:coalton effect-sql:TxConcurrent))
    (:deferred   (coalton:coalton effect-sql:TxDeferred))
    (:immediate  (coalton:coalton effect-sql:TxImmediate))
    (:exclusive  (coalton:coalton effect-sql:TxExclusive))))

(defun %derive-declared-tweens (app-spec)
  (loop for tw in (mer-app-spec-tweens-ordered app-spec)
        for fac = (getf tw :factory)
        for val = (cond
                    ((null fac) nil)
                    ((and (consp fac) (eq (first fac) :db-mvcc))
                     (let ((cfg (second fac)))
                       (coalton:call-coalton-function
                        mer-db:mvcc-tween-from-env-mode
                        (%db-tx-keyword->coalton (getf cfg :tx))
                        (getf cfg :retries)
                        (if (getf cfg :read-only-safe)
                            (coalton:coalton coalton:True)
                            (coalton:coalton coalton:False)))))
                    (t (%resolve-optional-coalton-value fac)))
        when (and val (not (%coalton-callable-p val))) collect val))

(defun %derive-declared-derivers (app-spec)
  (let ((out nil))
    (dolist (dr (mer-app-spec-derivers-ordered app-spec) (nreverse out))
      (unless (getf dr :built-in)
        (let ((fn-desig (getf dr :fn)))
          (when fn-desig
            (let* ((val (%resolve-optional-coalton-value fn-desig))
                   (resolved
                     (if (and val (typep val 'mer:ViewDeriverSpec))
                         val
                         (let ((fn-val (%resolve-coalton-view-fn fn-desig)))
                           (coalton:call-coalton-function
                            mer::%make-view-deriver-spec
                            (getf dr :name)
                            (%cl-list->coalton-list (or (getf dr :over) nil))
                            (%cl-list->coalton-list (or (getf dr :under) nil))
                            fn-val)))))
              (when resolved (push resolved out)))))))))

(defun %compile-single-runtime-view-predicate (kind val)
  (labels ((norm-hdr (k) (if (keywordp k) (string-downcase (symbol-name k)) (princ-to-string k)))
           (norm-param (k) (if (keywordp k) (substitute #\_ #\- (string-downcase (symbol-name k))) (princ-to-string k)))
           (pair->name-opt (spec norm-fn)
             (cond
               ((consp spec)
                (values (funcall norm-fn (first spec))
                        (if (and (cdr spec) (second spec))
                            (%opt-some (princ-to-string (second spec)))
                            (%opt-none))))
               (t (values (funcall norm-fn spec) (%opt-none))))))
    (case kind
      (:method
       (coalton:call-coalton-function mer:ViewPredMethod (%method-keyword->coalton-method val)))
      (:accept
       (coalton:call-coalton-function mer:ViewPredAccept (princ-to-string val)))
      (:xhr
       (coalton:call-coalton-function mer:ViewPredXhr
                                      (if (effect-internal:opt-true-p val)
                                          (coalton:coalton coalton:True)
                                          (coalton:coalton coalton:False))))
      (:header
       (multiple-value-bind (k opt) (pair->name-opt val #'norm-hdr)
         (coalton:call-coalton-function mer:ViewPredHeader k opt)))
      (:request-param
       (multiple-value-bind (k opt) (pair->name-opt val #'norm-param)
         (coalton:call-coalton-function mer:ViewPredRequestParam k opt)))
      (:context
       (coalton:call-coalton-function mer:ViewPredContextName (princ-to-string val)))
      (:containment
       (coalton:call-coalton-function mer:ViewPredContainment (princ-to-string val)))
      (:permission
       (coalton:call-coalton-function mer:ViewPredPermission (%canonical-permission-config-name val)))
      (:csrf
       (coalton:call-coalton-function mer:ViewPredCheckCsrf
                                      (if (effect-internal:opt-true-p val)
                                          (coalton:coalton coalton:True)
                                          (coalton:coalton coalton:False))))
      (:route
       (coalton:call-coalton-function mer:ViewPredRouteName
                                      (if (keywordp val) (string-downcase (symbol-name val)) (princ-to-string val))))
      (:paths
       (coalton:call-coalton-function mer:ViewPredPaths
                                      (%cl-list->coalton-list
                                       (mapcar #'princ-to-string (if (listp val) val (list val))))))
      (:i18n-locale-param
       (unless (and (consp val) (= (length val) 2))
         (error "compile-app-router: :i18n-locale-param expects (param locales), got ~S" val))
       (coalton:call-coalton-function
        mer-i18n:make-locale-route-predicate
        (%cl-list->coalton-list (second val))
        (first val)))
      (:custom
       (unless (and (consp val) (= (length val) 2))
         (error "compile-app-router: :custom view predicate expects (name fn), got ~S" val))
       (coalton:call-coalton-function mer:ViewPredCustom
                                      (if (keywordp (first val))
                                          (string-downcase (symbol-name (first val)))
                                          (princ-to-string (first val)))
                                      (%resolve-coalton-view-fn (second val))))
      (otherwise
       (error "compile-app-router: unknown view predicate key ~S (allowed: :method :accept :xhr :header :request-param :context :containment :permission :csrf :route :paths :custom)" kind)))))

(defun %compile-single-runtime-route-predicate (kind val)
  (labels ((norm-hdr (k) (if (keywordp k) (string-downcase (symbol-name k)) (princ-to-string k)))
           (norm-param (k) (if (keywordp k) (substitute #\_ #\- (string-downcase (symbol-name k))) (princ-to-string k)))
           (pair->name-opt (spec norm-fn)
             (cond
               ((consp spec)
                (values (funcall norm-fn (first spec))
                        (if (and (cdr spec) (second spec))
                            (%opt-some (princ-to-string (second spec)))
                            (%opt-none))))
               (t (values (funcall norm-fn spec) (%opt-none))))))
    (case kind
      (:method
       (coalton:call-coalton-function mer:PredMethod (%method-keyword->coalton-method val)))
      (:header
       (multiple-value-bind (k opt) (pair->name-opt val #'norm-hdr)
         (coalton:call-coalton-function mer:PredHeader k opt)))
      (:query
       (multiple-value-bind (k opt) (pair->name-opt val #'norm-param)
         (coalton:call-coalton-function mer:PredQueryParam k opt)))
      (:match
       (unless (and (consp val) (= (length val) 2))
         (error "compile-app-router: :match route predicate expects (key expected), got ~S" val))
       (coalton:call-coalton-function mer:PredMatchParam (norm-param (first val)) (princ-to-string (second val))))
      (:xhr
       (coalton:call-coalton-function mer:PredXhr
                                      (if (effect-internal:opt-true-p val)
                                          (coalton:coalton coalton:True)
                                          (coalton:coalton coalton:False))))
      (:accept
       (coalton:call-coalton-function mer:PredAccept (princ-to-string val)))
      (:i18n-locale-param
       (unless (and (consp val) (= (length val) 2))
         (error "compile-app-router: :i18n-locale-param expects (param locales), got ~S" val))
       (coalton:call-coalton-function
        mer-i18n:make-locale-route-predicate
        (%cl-list->coalton-list (second val))
        (first val)))
      (:custom
       (unless (and (consp val) (= (length val) 2))
         (error "compile-app-router: :custom route predicate expects (name fn), got ~S" val))
       (coalton:call-coalton-function mer:PredCustom
                                      (if (keywordp (first val))
                                          (string-downcase (symbol-name (first val)))
                                          (princ-to-string (first val)))
                                      (%resolve-coalton-view-fn (second val))))
      (otherwise
       (error "compile-app-router: unknown route predicate key ~S (allowed: :method :header :query :match :xhr :accept :custom)" kind)))))

(defun %compile-runtime-route-predicates (raw-preds)
  (cond
    ((null raw-preds) nil)
    ((typep raw-preds 'mer:RoutePredicate) (list raw-preds))
    ((and (consp raw-preds) (every #'consp raw-preds) (every (lambda (c) (keywordp (first c))) raw-preds))
     (loop for clause in raw-preds
           for k = (first clause)
           for tail = (rest clause)
           collect (%compile-single-runtime-route-predicate k (if (= (length tail) 1) (first tail) tail))))
    (t
     (let ((resolved (%resolve-optional-coalton-value raw-preds)))
       (cond
         ((null resolved) nil)
         ((typep resolved 'mer:RoutePredicate) (list resolved))
         ((listp resolved) resolved)
         (t nil))))))

(defun %compile-runtime-view-predicates (raw-preds)
  "Compile declarative `def-app` view `:predicates` into a CL list of Coalton `mer:ViewPredicate` values."
  (cond
    ((null raw-preds) nil)
    ((typep raw-preds 'mer:ViewPredicate) (list raw-preds))
    ((and (consp raw-preds) (keywordp (first raw-preds)) (evenp (length raw-preds)))
     (loop for (k v) on raw-preds by #'cddr
           collect (%compile-single-runtime-view-predicate k v)))
    ((and (consp raw-preds) (every #'consp raw-preds) (every (lambda (c) (keywordp (first c))) raw-preds))
     (loop for clause in raw-preds
           for k = (first clause)
           for tail = (rest clause)
           collect (%compile-single-runtime-view-predicate k (if (= (length tail) 1) (first tail) tail))))
    (t
     (let ((resolved (%resolve-optional-coalton-value raw-preds)))
       (cond
         ((null resolved) nil)
         ((typep resolved 'mer:ViewPredicate) (list resolved))
         ((listp resolved) resolved)
         (t nil))))))

(defun %event-symbol->coalton (ev-sym)
  (case ev-sym
    (mer:EvtApplicationCreated (coalton:coalton mer:EvtApplicationCreated))
    (mer:EvtNewRequest         (coalton:coalton mer:EvtNewRequest))
    (mer:EvtBeforeTraversal    (coalton:coalton mer:EvtBeforeTraversal))
    (mer:EvtContextFound       (coalton:coalton mer:EvtContextFound))
    (mer:EvtBeforeRender       (coalton:coalton mer:EvtBeforeRender))
    (mer:EvtNewResponse        (coalton:coalton mer:EvtNewResponse))
    (otherwise (error "compile-app-router: unknown subscriber event symbol ~S" ev-sym))))

(defun %derive-declared-subscribers (app-spec)
  (let ((out nil))
    (dolist (sub (mer-app-spec-subscribers app-spec) (nreverse out))
      (let* ((handler (getf sub :handler))
             (preds-cl (%compile-runtime-view-predicates (getf sub :predicates)))
             (preds-ct (%cl-list->coalton-list preds-cl))
             (val (when handler (%resolve-optional-coalton-value handler))))
        (cond
          ((and val (typep val 'mer:SubscriberEntry))
           (if preds-cl
               (push (coalton:call-coalton-function
                      mer:make-subscriber-entry-with-predicates
                      (coalton:call-coalton-function mer:subscriber-event-kind val)
                      (coalton:call-coalton-function mer:subscriber-name val)
                      preds-ct
                      (coalton:call-coalton-function mer:subscriber-handler val))
                     out)
               (push val out)))
          (handler
           (let ((fn-val (%resolve-coalton-view-fn handler))
                 (ev-ct  (%event-symbol->coalton (getf sub :event)))
                 (sname  (or (getf sub :name)
                             (if (symbolp handler) (string-downcase (symbol-name handler)) "subscriber"))))
             (push (coalton:call-coalton-function
                    mer:make-subscriber-entry-with-predicates ev-ct sname preds-ct fn-val)
                   out))))))))

(defun %derive-declared-renderers (app-spec base-reg)
  (let ((reg base-reg))
    (dolist (rn (mer-app-spec-renderers app-spec) reg)
      (let ((fac (getf rn :factory)))
        (when fac
          (let ((rval (%resolve-optional-coalton-value fac)))
            (cond
              ((null rval) nil)
              ((typep rval 'mer:RendererRegistry)
               (setf reg rval))
              ((typep rval 'mer:NamedRenderer)
               (setf reg
                     (%unwrap-coalton-result
                      (coalton:call-coalton-function mer:registry-override-renderer reg rval)
                      (format nil "compile-app-router: register renderer ~S" (getf rn :name))))))))))))

(defun %exc-kind-keyword->coalton (kw)
  (ecase kw
    (:not-found    (coalton:coalton mer:ExcNotFound))
    (:forbidden    (coalton:coalton mer:ExcForbidden))
    (:unauthorized (coalton:coalton mer:ExcUnauthorized))
    (:bad-request  (coalton:coalton mer:ExcBadRequest))
    (:conflict     (coalton:coalton mer:ExcConflict))
    (:general      (coalton:coalton mer:ExcGeneral))))

(defun %derive-declared-exception-views (app-spec)
  (let ((entries
          (loop for ex in (mer-app-spec-exception-views app-spec)
                for k = (%exc-kind-keyword->coalton (getf ex :kind))
                for preds = (%cl-list->coalton-list (%compile-runtime-view-predicates (getf ex :predicates)))
                for h = (%resolve-coalton-view-fn (getf ex :handler))
                collect (coalton:call-coalton-function mer:make-exception-view-entry k preds h))))
    (coalton:call-coalton-function mer:make-exception-view-table (%cl-list->coalton-list entries))))

(defun %derive-declared-route-factories (app-spec)
  (loop for r in (mer-app-spec-routes app-spec)
        for fac = (getf r :factory)
        when fac
          collect (coalton:call-coalton-function
                   coalton-prelude:Tuple (getf r :name) (%resolve-coalton-view-fn fac))))

(defun %derive-declared-route-pregenerators (app-spec)
  (loop for r in (mer-app-spec-routes app-spec)
        for pregen-desig = (getf r :pregenerator)
        when pregen-desig
          collect (let ((val (if (and (consp pregen-desig) (eq (first pregen-desig) :i18n-pregen))
                                 (coalton:call-coalton-function mer-i18n:i18n-route-pregenerator (second pregen-desig))
                                 (%resolve-optional-coalton-value pregen-desig))))
                    (unless (and val (typep val 'mer:UrlPregenerator))
                      (error "compile-app-router: :pregenerator ~S on route ~S did not resolve to a mer:UrlPregenerator"
                             pregen-desig (getf r :name)))
                    (coalton:call-coalton-function coalton-prelude:Tuple (getf r :name) val))))

(defun %derive-declared-route-predicates (app-spec)
  (loop for r in (mer-app-spec-routes app-spec)
        for raw-preds = (getf r :predicates)
        for compiled = (when raw-preds (%compile-runtime-route-predicates raw-preds))
        when compiled
          collect (coalton:call-coalton-function
                   coalton-prelude:Tuple (getf r :name) (%cl-list->coalton-list compiled))))

(defun %derive-declared-request-methods (app-spec)
  (loop for rm in (mer-app-spec-request-methods app-spec)
        collect (coalton:call-coalton-function
                 mer:make-request-method-spec
                 (getf rm :name)
                 (if (getf rm :reify) (coalton:coalton coalton:True) (coalton:coalton coalton:False))
                 (%resolve-coalton-view-fn (getf rm :fn)))))

(defun mer:compile-app-router (app-spec &key db-config security-policy session-factory
                                             locale-negotiator tweens derivers renderers subscribers
                                             exception-views traverser root-factory
                                             permits-fn csrf-verify-fn)
  "Compile a live `mer:MerRouterState` directly from ONE `mer:def-app` spec (single source of truth).
   Automatically wires declared `:security-policy`, `:session-factory`, `:locale-negotiator`,
   `:db`, `:tweens`, Kahn-sorted `:view-derivers`, view `:predicates`, `:renderers`, `:subscribers`,
   and budget-derived HTML/JSON/identity capacities from `def-app`'s verified `:budget`, while
   allowing explicit keyword overrides."
  (unless (mer-app-spec-p app-spec)
    (error "mer:compile-app-router expects a mer-app-spec, got ~S" app-spec))
  (let ((route-methods (make-hash-table :test 'equal))
        (view-configs nil)
        (bplist (mer-app-spec-budget-plist app-spec)))
    (dolist (r (mer-app-spec-routes app-spec))
      (setf (gethash (getf r :name) route-methods) (or (getf r :method) "*")))
    (dolist (v (mer-app-spec-views app-spec))
      (let* ((rname (or (getf v :route-name) ""))
             (cname (or (getf v :context-name) ""))
             (vname (or (getf v :view-name) ""))
             (renderer (if (getf v :renderer) (%opt-some (getf v :renderer)) (%opt-none)))
             (raw-perm (getf v :permission))
             (perm-opt (cond
                         ((or (null raw-perm) (eq raw-perm :%inherit%)) (%opt-none))
                         ((%permission-is-anonymous-p raw-perm)
                          (%opt-some (coalton:coalton mer:no-permission-required)))
                         (t (%opt-some (%canonical-permission-config-name raw-perm)))))
             (csrf-opt (if (getf v :has-require-csrf)
                           (%opt-some (if (effect-internal:opt-true-p (getf v :require-csrf))
                                          (coalton:coalton coalton:True)
                                          (coalton:coalton coalton:False)))
                           (%opt-none)))
             (cache-opt (let ((raw-hc (getf v :http-cache-secs)))
                          (cond
                            ((null raw-hc) (%opt-none))
                            ((integerp raw-hc)
                             (%opt-some (coalton:call-coalton-function
                                         mer::%make-http-cache-spec raw-hc "" (coalton:coalton coalton:False))))
                            ((and (consp raw-hc) (keywordp (first raw-hc)))
                             (%opt-some (coalton:call-coalton-function
                                         mer::%make-http-cache-spec
                                         (or (getf raw-hc :seconds) 0)
                                         (or (getf raw-hc :vary) "")
                                         (if (effect-internal:opt-true-p (getf raw-hc :private-when-authenticated))
                                             (coalton:coalton coalton:True)
                                             (coalton:coalton coalton:False)))))
                            (t (%opt-none)))))
             (method-str (string-upcase (princ-to-string (gethash rname route-methods "*"))))
             (method-preds (if (and (plusp (length rname)) (not (string= method-str "*")) (not (string= method-str "ANY")))
                               (list (coalton:call-coalton-function
                                      mer:ViewPredMethod (%method-keyword->coalton-method method-str)))
                               nil))
             (view-preds (%compile-runtime-view-predicates (getf v :predicates)))
             (preds (%cl-list->coalton-list (append method-preds view-preds)))
             (base-handler (%resolve-coalton-view-fn (getf v :handler)))
             (handler-fn
               (let ((cur base-handler))
                 (dolist (mw-ref (reverse (getf v :middleware)) cur)
                   (let ((mw-fn
                           (cond
                             ((and (consp mw-ref) (eq (first mw-ref) :mw-thunk))
                              (coalton:call-coalton-function (%resolve-coalton-view-fn (second mw-ref))))
                             ((and (consp mw-ref) (eq (first mw-ref) :mw-fn))
                              (%resolve-coalton-view-fn (second mw-ref)))
                             (t (%resolve-coalton-view-fn mw-ref)))))
                     (setf cur (coalton:call-coalton-function mer:wrap-ring-middleware mw-fn cur)))))))
        (push (coalton:call-coalton-function
               mer::%make-view-config
               rname cname vname renderer perm-opt csrf-opt cache-opt preds handler-fn)
              view-configs)))
    (let* ((def-perm (let ((dp (mer-app-spec-default-permission app-spec)))
                       (cond
                         ((null dp) (%opt-none))
                         ((%permission-is-anonymous-p dp)
                          (%opt-some (coalton:coalton mer:no-permission-required)))
                         (t (%opt-some (%canonical-permission-config-name dp))))))
           (csrf-opts (let ((raw (mer-app-spec-default-csrf-options app-spec)))
                        (if (and (listp raw) (evenp (length raw)) raw)
                            (%unwrap-coalton-result
                             (coalton:call-coalton-function
                              mer::%make-csrf-options
                              (if (if (member :require raw) (effect-internal:opt-true-p (getf raw :require)) t)
                                  (coalton:coalton coalton:True)
                                  (coalton:coalton coalton:False))
                              (if (if (member :check-origin raw) (effect-internal:opt-true-p (getf raw :check-origin)) t)
                                  (coalton:coalton coalton:True)
                                  (coalton:coalton coalton:False))
                              (or (getf raw :header) (getf raw :header-name) "X-CSRF-Token")
                              (or (getf raw :param)  (getf raw :param-name)  "csrf_token"))
                             "compile-app-router: default-csrf-options")
                            (coalton:call-coalton-function mer:default-csrf-options))))
           (exc-tbl (or exception-views (%derive-declared-exception-views app-spec)))
           (reg (or renderers
                    (%derive-declared-renderers
                     app-spec (coalton:call-coalton-function mer:default-renderer-registry))))
           (resolved-tweens   (or tweens (%derive-declared-tweens app-spec)))
           (resolved-derivers (or derivers (%derive-declared-derivers app-spec)))
           (resolved-subs     (or subscribers (%derive-declared-subscribers app-spec)))
           (resolved-policy   (or security-policy (%derive-default-security-policy app-spec bplist)))
           (resolved-sess     (or session-factory (%derive-default-session-factory app-spec bplist)))
           (resolved-locale   (or locale-negotiator
                                  (%resolve-optional-coalton-value (mer-app-spec-locale-negotiator app-spec))))
           (router (coalton:call-coalton-function
                    mer::%make-mer-router-state
                    (%cl-list->coalton-list (nreverse view-configs))
                    (%cl-list->coalton-list resolved-tweens)
                    (%cl-list->coalton-list resolved-derivers)
                    reg
                    (%cl-list->coalton-list resolved-subs)
                    exc-tbl
                    def-perm
                    csrf-opts
                    (%opt-none)
                    (%opt-none)
                    (%opt-none))))
      (when db-config
        (setf router (coalton:call-coalton-function mer::%router-with-db-config router db-config)))
      (when resolved-sess
        (setf router (coalton:call-coalton-function mer::%router-with-session-factory router resolved-sess)))
      (when resolved-locale
        (setf router (coalton:call-coalton-function mer::%router-with-locale-negotiator router resolved-locale)))
      (when resolved-policy
        (setf router (coalton:call-coalton-function mer::%router-with-default-identity-policy router resolved-policy)))
      (when permits-fn
        (setf router (coalton:call-coalton-function mer::%router-with-permits-fn router permits-fn)))
      (when csrf-verify-fn
        (setf router (coalton:call-coalton-function mer::%router-with-csrf-verify-fn router csrf-verify-fn)))
      (let ((resolved-traverser (or traverser
                                    (let ((decl (mer-app-spec-traverser app-spec)))
                                      (when decl (%resolve-coalton-view-fn decl))))))
        (when resolved-traverser
          (setf router (coalton:call-coalton-function mer::%router-with-traverser router resolved-traverser))))
      (when root-factory
        (setf router (coalton:call-coalton-function mer::%router-with-root-factory router root-factory)))
      ;; Wire per-route Pyramid hooks (:factory, :pregenerator, :route-predicates), :request-methods, & :i18n locales
      (let ((rfacs  (%derive-declared-route-factories app-spec))
            (rpregs (%derive-declared-route-pregenerators app-spec))
            (rpreds (%derive-declared-route-predicates app-spec))
            (rmeths (%derive-declared-request-methods app-spec))
            (ilobs  (mer-app-spec-i18n-locales app-spec)))
        (when rfacs
          (setf router (coalton:call-coalton-function mer::%router-with-route-factories router (%cl-list->coalton-list rfacs))))
        (when rpregs
          (setf router (coalton:call-coalton-function mer::%router-with-route-pregenerators router (%cl-list->coalton-list rpregs))))
        (when rpreds
          (setf router (coalton:call-coalton-function mer::%router-with-route-predicates router (%cl-list->coalton-list rpreds))))
        (when rmeths
          (setf router (coalton:call-coalton-function mer::%router-with-request-methods router (%cl-list->coalton-list rmeths))))
        (when ilobs
          (setf router (coalton:call-coalton-function mer::%router-with-i18n-locales router (%cl-list->coalton-list ilobs)))))
      ;; Derive per-request HTML & JSON response budgets mathematically from `def-app`'s verified `:budget`
      (let* ((html-b (and (listp bplist) (getf bplist :html-bytes 0)))
             (srv-b  (and (listp bplist) (getf bplist :server-bytes 0)))
             (per-html (when (and (integerp html-b) (plusp html-b))
                         (effect-budget:budget-html-cap-bytes bplist)))
             (per-json (when (and (integerp srv-b) (plusp srv-b))
                         (effect-budget:budget-json-cap-bytes bplist))))
        (setf router (coalton:call-coalton-function
                      mer::%router-with-response-budgets
                      router
                      (if per-html (%opt-some per-html) (%opt-none))
                      (if per-json (%opt-some per-json) (%opt-none)))))
      router)))

;;; Shared Runtime Bootstrap & Inbound Request Snapshot Helpers ---------------

(defun %register-app-routes-and-pipeline! (rt-raw app-spec route-id->name)
  "Register all `def-app` routes and Layer-1 pipeline stages into Rust and populate ROUTE-ID->NAME."
  (loop for r in (mer-app-spec-routes app-spec)
        for fallback-rid from 1
        do (let* ((rid (or (getf r :route-id) fallback-rid))
                  (rname (getf r :name))
                  (pattern (getf r :pattern))
                  (method-str (string-upcase (princ-to-string (or (getf r :method) :get))))
                  (flags (or (getf r :flags) 0))
                  (st (effect-server-internal:server-register-route rt-raw rid rname pattern method-str :flags flags)))
             (unless (= st effect-internal:+mandrill-status-ok+)
               (error "register-app-routes (~S): failed to register route ~S (~A ~A): status=~D"
                      (mer-app-spec-name app-spec) rname method-str pattern st))
             (when route-id->name
               (setf (gethash rid route-id->name) rname))))
  (loop for stage in (mer-app-spec-pipeline-stages app-spec)
        for idx from 1
        do (let* ((phase-kw (getf stage :phase))
                  (order (or (getf stage :order) idx))
                  (wire-name (substitute #\_ #\- (or (getf stage :name) (getf stage :stage) "")))
                  (key (or (getf stage :key) ""))
                  (val (or (getf stage :value) ""))
                  (pst (effect-server-internal:server-register-pipeline-stage
                        rt-raw (%pipeline-phase->code phase-kw) order wire-name :key key :value val)))
             (unless (= pst effect-internal:+mandrill-status-ok+)
               (error "register-app-pipeline (~S): failed to register pipeline stage ~S (status=~D)"
                      (mer-app-spec-name app-spec) wire-name pst)))))

(defun bootstrap-app-telemetry-runtime! (rt-raw app-spec
                                         &key (log-filter nil log-filter-supplied)
                                              (trace-event-ring nil trace-event-ring-supplied)
                                              (console-logs nil console-logs-supplied)
                                              (log-format nil log-format-supplied)
                                              (exporter nil exporter-supplied)
                                              (otlp-endpoint nil otlp-endpoint-supplied)
                                              (service-name nil service-name-supplied)
                                              (log-routing nil log-routing-supplied)
                                              (shutdown-budget-ms nil shutdown-budget-ms-supplied))
  "Merge APP-SPEC's `(:telemetry ...)` config with CLI/env overrides, re-validate
   strictly via ACL2 Domain 14 `validate-telemetry-config`, and configure Rust
   `effect_otel` + `effect_tracing` via `effect-otel-internal:otel-configure-runtime`."
  (let* ((tcfg (and app-spec (mer-app-spec-telemetry-config app-spec)))
         (any-override (or log-filter-supplied trace-event-ring-supplied console-logs-supplied
                           log-format-supplied exporter-supplied otlp-endpoint-supplied
                           service-name-supplied log-routing-supplied shutdown-budget-ms-supplied)))
    (when (and (null tcfg) (not any-override))
      (return-from bootstrap-app-telemetry-runtime! effect-internal:+mandrill-status-ok+))
    (let* ((default-svc (if app-spec
                            (string-downcase (string-trim '(#\*) (symbol-name (mer-app-spec-name app-spec))))
                            "mandrill"))
           (eff-service (if (and service-name-supplied service-name (plusp (length service-name)))
                            service-name
                            (or (getf tcfg :service-name) default-svc)))
           (eff-filter  (if (and log-filter-supplied log-filter)
                            log-filter
                            (or (getf tcfg :log-filter) "")))
           (eff-trace   (if trace-event-ring-supplied
                            (not (null trace-event-ring))
                            (not (null (getf tcfg :trace-event-ring)))))
           (eff-console (if console-logs-supplied
                            (not (null console-logs))
                            (not (null (getf tcfg :console-output)))))
           (eff-format  (if (and log-format-supplied log-format)
                            (%normalize-telemetry-log-format log-format "bootstrap-app-telemetry-runtime!")
                            (or (getf tcfg :log-format) :text)))
           (eff-export  (if (and exporter-supplied exporter)
                            (%normalize-telemetry-exporter exporter "bootstrap-app-telemetry-runtime!")
                            (or (getf tcfg :exporter) :ring-only)))
           (eff-ep      (if (and otlp-endpoint-supplied otlp-endpoint)
                            otlp-endpoint
                            (or (getf tcfg :otlp-endpoint) "")))
           (eff-routing (if (and log-routing-supplied log-routing)
                            (%normalize-telemetry-log-routing log-routing "bootstrap-app-telemetry-runtime!")
                            (or (getf tcfg :log-routing) :native-events-as-logs)))
           (eff-budget  (if (and shutdown-budget-ms-supplied shutdown-budget-ms)
                            (if (stringp shutdown-budget-ms)
                                (parse-integer shutdown-budget-ms)
                                shutdown-budget-ms)
                            (or (getf tcfg :shutdown-budget-ms)
                                effect-otel-internal:+default-otel-shutdown-budget-ms+)))
           (eff-queue   (or (getf tcfg :batch-queue)
                            effect-otel-internal:+default-otel-batch-queue+))
           (eff-bsize   (or (getf tcfg :batch-size)
                            effect-otel-internal:+default-otel-batch-size+))
           (check       (mandrill-formal-kernels:validate-telemetry-config
                         eff-service eff-filter eff-routing eff-export
                         eff-budget eff-queue eff-bsize
                         effect-otel-internal:+default-otel-record-bytes+
                         effect-otel-internal:+default-otel-max-concurrent-exports+
                         effect-otel-internal:+default-otel-metric-interval-ms+
                         effect-otel-internal:+default-otel-metric-series+)))
      (unless (eq (first check) :ok)
        (error "bootstrap-app-telemetry-runtime! (~S): effective telemetry config rejected (~S)"
               (and app-spec (mer-app-spec-name app-spec)) (second check)))
      (let ((ep-check (mandrill-formal-kernels:validate-otlp-exporter-endpoint
                       eff-export eff-ep)))
        (unless (eq (first ep-check) :ok)
          (error "bootstrap-app-telemetry-runtime! (~S): invalid :otlp-endpoint (~S), got ~S"
                 (and app-spec (mer-app-spec-name app-spec)) (second ep-check) eff-ep))
        (let ((st (effect-otel-internal:otel-configure-runtime
                   rt-raw
                   :service-name eff-service
                   :filter-directives eff-filter
                   :otlp-endpoint (second ep-check)
                   :log-routing eff-routing
                   :exporter-kind eff-export
                   :shutdown-budget-ms eff-budget
                   :batch-queue eff-queue
                   :batch-size eff-bsize
                   :trace-event-ring eff-trace
                   :console-output eff-console
                   :json-format (eq eff-format :json)
                   :flush-before-shutdown t)))
          (unless (= st effect-internal:+mandrill-status-ok+)
            (error "bootstrap-app-telemetry-runtime! (~S): otel-configure-runtime failed (status=~D)"
                   (and app-spec (mer-app-spec-name app-spec)) st))
          st)))))

(defun bootstrap-app-server-runtime! (rt-raw app-spec)
  "Configure Rust `effect_server` (`PreparedServerConfig` and optional `WebSocketOptions`)
   from APP-SPEC's `:server` clause via `effect-server-internal`."
  (let ((scfg (and app-spec (mer-app-spec-server-config app-spec))))
    (when scfg
      (let* ((cfg (effect-server-internal:make-server-config
                   :protocols (getf scfg :protocols effect-server-internal:+mandrill-http-proto-http1-and-2+)
                   :has-http1-limits (not (null (getf scfg :has-http1-limits)))
                   :http1-max-headers (or (getf scfg :http1-max-headers) 0)
                   :http1-read-buffer-bytes (or (getf scfg :http1-read-buffer-bytes) 0)
                   :has-http1-header-timeout (not (null (getf scfg :has-http1-header-timeout)))
                   :http1-header-timeout-ms (or (getf scfg :http1-header-timeout-ms) 0)
                   :has-http2-limits (not (null (getf scfg :has-http2-limits)))
                   :http2-max-header-list-bytes (or (getf scfg :http2-max-header-list-bytes) 0)
                   :http2-max-frame-bytes (or (getf scfg :http2-max-frame-bytes) 0)
                   :http2-stream-window-bytes (or (getf scfg :http2-stream-window-bytes) 0)
                   :http2-connection-window-bytes (or (getf scfg :http2-connection-window-bytes) 0)
                   :http2-max-send-buffer-bytes (or (getf scfg :http2-max-send-buffer-bytes) 0)
                   :has-first-head-timeout (not (null (getf scfg :has-first-head-timeout)))
                   :first-head-timeout-ms (or (getf scfg :first-head-timeout-ms) 0)
                   :has-idle-timeout (not (null (getf scfg :has-idle-timeout)))
                   :idle-timeout-ms (or (getf scfg :idle-timeout-ms) 0)
                   :body-frames (or (getf scfg :body-frames) 64)
                   :body-chunk-bytes (or (getf scfg :body-chunk-bytes) (effect:bytes 64 kb))
                   :drain-timeout-ms (or (getf scfg :drain-timeout-ms) (effect:ms 2 s))
                   :has-overload-reply (not (null (getf scfg :has-overload-reply)))
                   :overload-status (or (getf scfg :overload-status) 503)))
             (st (effect-server-internal:server-configure rt-raw cfg)))
        (unless (= st effect-internal:+mandrill-status-ok+)
          (error "bootstrap-app-server-runtime! (~S): server-configure failed (status=~D)"
                 (mer-app-spec-name app-spec) st))
        (when (getf scfg :has-ws-options)
          (let* ((ws-opts (effect-server-internal:make-ws-options
                           :max-frame-bytes (or (getf scfg :ws-max-frame-bytes) (effect:bytes 64 kb))
                           :max-message-bytes (or (getf scfg :ws-max-message-bytes) (effect:bytes 64 kb))
                           :close-timeout-ms (or (getf scfg :ws-close-timeout-ms) (effect:ms 2 s))))
                 (wst (effect-server-internal:server-configure-ws-options rt-raw ws-opts)))
            (unless (= wst effect-internal:+mandrill-status-ok+)
              (error "bootstrap-app-server-runtime! (~S): server-configure-ws-options failed (status=~D)"
                     (mer-app-spec-name app-spec) wst))))))
    effect-internal:+mandrill-status-ok+))

(defun bootstrap-app-html-runtime! (rt-raw app-spec)
  "Configure Rust `effect_html` (`HtmlRuntimeConfig`) from APP-SPEC's `:html` clause
   when `:html` is configured and `:html-bytes > 0` in the app's budget."
  (let* ((hcfg (and app-spec (mer-app-spec-html-config app-spec)))
         (bplist (and app-spec (mer-app-spec-budget-plist app-spec)))
         (html-bytes (and (listp bplist) (getf bplist :html-bytes 0))))
    (when (and hcfg (integerp html-bytes) (> html-bytes 0))
      (let* ((cfg (effect-html-internal:make-html-runtime-config
                   :max-concurrent-streams (or (getf hcfg :max-concurrent-streams) 4)
                   :max-concurrent-suspense (or (getf hcfg :max-concurrent-suspense) 2)
                   :max-boundaries-per-suspense (or (getf hcfg :max-boundaries-per-suspense) 4)
                   :max-prefix-bytes (or (getf hcfg :max-prefix-bytes) (effect:bytes 16 kb))
                   :max-suffix-bytes (or (getf hcfg :max-suffix-bytes) (effect:bytes 4 kb))
                   :max-chunk-bytes (or (getf hcfg :max-chunk-bytes) (effect:bytes 64 kb))
                   :max-sse-frame-bytes (or (getf hcfg :max-sse-frame-bytes) (effect:bytes 16 kb))
                   :panic-message-bytes (or (getf hcfg :panic-message-bytes) (effect:bytes 256 b))))
             (st (effect-html-internal:html-runtime-configure rt-raw cfg)))
        (unless (= st effect-internal:+mandrill-status-ok+)
          (error "bootstrap-app-html-runtime! (~S): html-runtime-configure failed (status=~D)"
                 (mer-app-spec-name app-spec) st))))
    effect-internal:+mandrill-status-ok+))

(defun %db-config-extended-p (db-cfg)
  (and (listp db-cfg) (not (null (getf db-cfg :has-extended-config)))))

(defun open-app-sql-pool! (rt-handle rt-raw app-spec db-url max-connections &key (enable-mvcc t))
  "Open a Turso SQL pool using APP-SPEC's extended `:db` options via
   `effect-sql-internal:sql-pool-open-with-config` + `make-sql-pool-open-config`,
   returning a typed Coalton `effect-sql:SqlPool`."
  (let* ((db-cfg (and app-spec (mer-app-spec-db-config app-spec)))
         (read-only (not (null (getf db-cfg :read-only))))
         (eff-mvcc (and enable-mvcc (not read-only)))
         (flags (logior
                 effect-sql-internal:+mandrill-sql-flag-foreign-keys+
                 (if eff-mvcc effect-sql-internal:+mandrill-sql-flag-mvcc+ 0)
                 (if read-only
                     effect-sql-internal:+mandrill-sql-flag-read-only+
                     effect-sql-internal:+mandrill-sql-flag-create-if-missing+)
                 (if (getf db-cfg :log-statements)
                     effect-sql-internal:+mandrill-sql-flag-log-statements+ 0)
                 (if (getf db-cfg :log-slow-statements)
                     effect-sql-internal:+mandrill-sql-flag-log-slow-statements+ 0)))
         (cfg (effect-sql-internal:make-sql-pool-open-config
               :url db-url
               :max-connections max-connections
               :min-connections (or (getf db-cfg :min-connections) 0)
               :busy-timeout-ms (or (getf db-cfg :busy-timeout-ms) (effect:ms 5 s))
               :acquire-timeout-ms (or (getf db-cfg :acquire-timeout-ms) 0)
               :idle-timeout-ms (or (getf db-cfg :idle-timeout-ms) 0)
               :max-lifetime-ms (or (getf db-cfg :max-lifetime-ms) 0)
               :encryption-cipher (or (getf db-cfg :encryption-cipher) "")
               :encryption-hexkey (or (getf db-cfg :encryption-hexkey) "")
               :sync-remote-url (or (getf db-cfg :sync-remote-url) "")
               :flags flags)))
    (multiple-value-bind (st pid)
        (effect-sql-internal:sql-pool-open-with-config rt-raw cfg)
      (unless (= st effect-internal:+mandrill-status-ok+)
        (error "open-app-sql-pool! (~S): sql-pool-open-with-config ~S failed (status=~D)"
               (and app-spec (mer-app-spec-name app-spec)) db-url st))
      (coalton:call-coalton-function
       effect-sql::%SqlPool
       rt-handle pid db-url
       (if eff-mvcc (coalton:coalton coalton:True) (coalton:coalton coalton:False))
       (if read-only (coalton:coalton coalton:True) (coalton:coalton coalton:False))))))

(defun bootstrap-app-web-runtime! (rt-raw app-spec)
  "Automatically bootstrap declared `def-app` `:web` security config, `:vite` manifest,
   and `:i18n` catalog (via single `load_dir` or atomic `stage`+`publish`) into Rust."
  (let ((web-cfg (mer-app-spec-web-config app-spec))
        (vite-sym (mer-app-spec-vite-manifest app-spec))
        (i18n-sym (mer-app-spec-i18n-catalog app-spec)))
    (when web-cfg
      (if (getf web-cfg :has-policy-v2)
          (let* ((pcfg (effect-server-web-internal:make-web-policy-config
                        :feature-flags (or (getf web-cfg :feature-flags) 0)
                        :hsts-max-age-secs (or (getf web-cfg :hsts-max-age-secs) 0)
                        :hsts-include-subdomains (not (null (getf web-cfg :hsts-include-subdomains)))
                        :hsts-preload (not (null (getf web-cfg :hsts-preload)))
                        :max-body-bytes (or (getf web-cfg :max-body-bytes) 0)
                        :csp-policy (or (getf web-cfg :csp-policy) "")
                        :cors-origins (or (getf web-cfg :cors-origin) "")
                        :cors-credentials (not (null (getf web-cfg :cors-credentials)))
                        :cors-methods (or (getf web-cfg :cors-methods) "")
                        :cors-headers (or (getf web-cfg :cors-headers) "")
                        :cors-max-age-secs (or (getf web-cfg :cors-max-age-secs) 0)
                        :compression-level (or (getf web-cfg :compression-level) 0)
                        :static-dir (or (getf web-cfg :static-dir) "")
                        :default-locale (or (getf web-cfg :default-locale) "")))
                 (st (effect-server-web-internal:web-configure-policy rt-raw pcfg)))
            (unless (= st effect-internal:+mandrill-status-ok+)
              (error "bootstrap-app-web-runtime! (~S): web-configure-policy failed (status=~D)"
                     (mer-app-spec-name app-spec) st)))
          (let ((st (effect-server-web-internal:web-configure
                     rt-raw
                     :feature-flags (or (getf web-cfg :feature-flags) 0)
                     :hsts-max-age-secs (or (getf web-cfg :hsts-max-age-secs) 0)
                     :max-body-bytes (or (getf web-cfg :max-body-bytes) 0)
                     :csp-policy (or (getf web-cfg :csp-policy) "")
                     :cors-origin (or (getf web-cfg :cors-origin) "")
                     :static-dir (or (getf web-cfg :static-dir) "")
                     :default-locale (or (getf web-cfg :default-locale) ""))))
            (unless (= st effect-internal:+mandrill-status-ok+)
              (error "bootstrap-app-web-runtime! (~S): web-configure failed (status=~D)"
                     (mer-app-spec-name app-spec) st))))
      (when (member :maintenance-mode web-cfg :test #'eq)
        (let ((mst (effect-server-web-internal:web-maintenance-init
                    rt-raw (getf web-cfg :maintenance-mode) (effect:seconds 30 s))))
          (unless (= mst effect-internal:+mandrill-status-ok+)
            (error "bootstrap-app-web-runtime! (~S): web-maintenance-init failed (status=~D)"
                   (mer-app-spec-name app-spec) mst)))))
    (when vite-sym
      (let* ((mspec (or (effect-server-web-internal:find-vite-manifest vite-sym)
                        (and (symbolp vite-sym) (boundp vite-sym) (symbol-value vite-sym))))
             (sdir  (and mspec (effect-server-web-internal:vite-manifest-spec-static-dir mspec))))
        (unless sdir
          (error "bootstrap-app-web-runtime! (~S): unknown :vite manifest ~S"
                 (mer-app-spec-name app-spec) vite-sym))
        (multiple-value-bind (st _cnt) (effect-server-web-internal:web-load-vite-manifest rt-raw sdir)
          (declare (ignore _cnt))
          (unless (= st effect-internal:+mandrill-status-ok+)
            (error "bootstrap-app-web-runtime! (~S): web-load-vite-manifest ~S failed (status=~D)"
                   (mer-app-spec-name app-spec) sdir st)))))
    (when i18n-sym
      (let* ((cspec (or (effect-server-web-internal:find-i18n-catalog i18n-sym)
                        (and (symbolp i18n-sym) (boundp i18n-sym) (symbol-value i18n-sym))))
             (dir   (and cspec (effect-server-web-internal:i18n-catalog-spec-dir cspec))))
        (unless cspec
          (error "bootstrap-app-web-runtime! (~S): unknown :i18n catalog ~S"
                 (mer-app-spec-name app-spec) i18n-sym))
        (if dir
            (multiple-value-bind (st _gen _cnt) (effect-server-web-internal:web-i18n-load-dir rt-raw dir)
              (declare (ignore _gen _cnt))
              (unless (= st effect-internal:+mandrill-status-ok+)
                (error "bootstrap-app-web-runtime! (~S): web-i18n-load-dir ~S failed (status=~D)"
                       (mer-app-spec-name app-spec) dir st)))
            (progn
              (dolist (triple (effect-server-web-internal:i18n-catalog-entries cspec))
                (let ((st (effect-server-web-internal:web-i18n-stage rt-raw (first triple) (second triple) (third triple))))
                  (unless (= st effect-internal:+mandrill-status-ok+)
                    (error "bootstrap-app-web-runtime! (~S): web-i18n-stage failed (status=~D)"
                           (mer-app-spec-name app-spec) st))))
              (multiple-value-bind (pst _gen) (effect-server-web-internal:web-i18n-publish rt-raw)
                (declare (ignore _gen))
                (unless (= pst effect-internal:+mandrill-status-ok+)
                  (error "bootstrap-app-web-runtime! (~S): web-i18n-publish failed (status=~D)"
                         (mer-app-spec-name app-spec) pst)))))))))

(defun %resolve-cms-extension-value (designator)
  "Resolve a `CmsExtensionSpec` from a Coalton variable, 0-arg thunk, or `(Result CmsError CmsExtensionSpec)`."
  (let ((raw (%resolve-optional-coalton-value designator)))
    (unless raw
      (error "mer CMS mount: cannot resolve :extension ~S" designator))
    (if (typep raw 'effect-cms:CmsExtensionSpec)
        raw
        (%unwrap-coalton-result raw (format nil "mer CMS mount: :extension ~S" designator)))))

(defun %resolve-cms-store-value (designator)
  "Resolve a `CmsStoreHandlers` from a Coalton variable or 0-arg thunk."
  (let ((raw (%resolve-optional-coalton-value designator)))
    (unless raw
      (error "mer CMS mount: cannot resolve :store ~S" designator))
    raw))

(defun %resolve-cms-media-store-value (designator)
  "Resolve an optional `:media-store` from a Coalton variable or 0-arg thunk."
  (when designator
    (let ((raw (%resolve-optional-coalton-value designator)))
      (unless raw
        (error "mer CMS mount: cannot resolve :media-store ~S" designator))
      raw)))

(defun %cl-cms-translations->coalton (tmap)
  (labels ((pair->tuple (pair)
             (coalton:call-coalton-function coalton-prelude:Tuple
                                            (car pair)
                                            (if (consp (cdr pair)) (second pair) (cdr pair))))
           (pairs->list (pairs)
             (%cl-list->coalton-list (mapcar #'pair->tuple pairs)))
           (locale->tuple (loc-entry)
             (coalton:call-coalton-function coalton-prelude:Tuple
                                            (car loc-entry)
                                            (pairs->list (cdr loc-entry)))))
    (%cl-list->coalton-list (mapcar #'locale->tuple tmap))))

(defun %default-cms-translations ()
  "Default fallback UI message labels supplied by MER for canonical `effect_cms` pages.
Any app-provided `:translations` entries override these defaults per locale and key."
  '((""
     ("common.filter" . "Filter")
     ("common.search" . "Search")
     ("common.clear" . "Clear")
     ("common.search_shortcut" . "/")
     ("common.cancel" . "Cancel")
     ("common.confirm" . "Confirm")
     ("common.save" . "Save")
     ("common.create" . "Create")
     ("common.update" . "Update")
     ("common.edit" . "Edit")
     ("common.delete" . "Delete")
     ("common.back" . "Back")
     ("common.remove" . "Remove")
     ("common.actions" . "Actions")
     ("common.new" . "New")
     ("common.previous" . "Previous")
     ("common.next" . "Next")
     ("common.pagination.label" . "Pagination")
     ("common.pagination.previous" . "Previous")
     ("common.pagination.next" . "Next")
     ("common.pagination.page_label" . "Page")
     ("common.pagination.showing_range" . "Showing results")
     ("common.status" . "Status")
     ("common.dashboard" . "Dashboard")
     ("common.updated" . "Updated")
     ("common.details" . "Details")
     ("common.content" . "Content")
     ("common.empty_title" . "No items found")
     ("common.empty_description" . "Try adjusting your search or filter criteria.")
     ("component.dialog.close_aria_label" . "Close")
     ("component.tabs.aria_label" . "Localized content")
     ("component.datetimepicker.use_24_hour" . "true")
     ("component.datetimepicker.week_starts_on" . "monday"))))

(defun derive-app-default-locale (app-spec &optional explicit)
  "Resolve the effective default locale for APP-SPEC from EXPLICIT, `:web :default-locale`,
   `:settings` `\"default-locale\"`, or fallback `\"en-US\"`."
  (or (when (and (stringp explicit) (plusp (length explicit))) explicit)
      (let ((wloc (and app-spec (getf (mer-app-spec-web-config app-spec) :default-locale))))
        (when (and (stringp wloc) (plusp (length wloc))) wloc))
      (let ((sloc (and app-spec
                       (cdr (assoc "default-locale" (mer-app-spec-settings app-spec) :test #'string-equal)))))
        (when (and (stringp sloc) (plusp (length sloc))) sloc))
      "en-US"))

(defun init-app-identity-runtime! (rt-raw pool-id key-octets app-spec
                                   &key (cookie-secure-override nil cookie-secure-supplied)
                                        (env-cookie-secure nil env-cookie-secure-supplied))
  "Initialize Rust `effect_server_identity` using APP-SPEC's `:security` overrides
   and optional deployment-time CLI/env `:cookie-secure-override`, atomically applied
   and pre-validated by the ACL2 Domain 8 guard-verified kernel
   `apply-deployment-identity-overrides` before crossing FFI."
  (let* ((id-cfg (and app-spec (mer-app-spec-identity-config app-spec)))
         (auth-c (or (getf id-cfg :auth-cookie) ""))
         (flash-c (or (getf id-cfg :flash-cookie) ""))
         (cpath (or (getf id-cfg :cookie-path) ""))
         (sttl (or (getf id-cfg :session-ttl-secs) 0))
         (rwin (or (getf id-cfg :recent-auth-window-secs) 0))
         (pbkdf2 (or (getf id-cfg :pbkdf2-iterations) 0))
         (ss (or (getf id-cfg :same-site) :lax))
         (lockout (if (member :lockout-on-failure id-cfg :test #'eq)
                      (not (null (getf id-cfg :lockout-on-failure)))
                      t))
         (check (mandrill-formal-kernels:apply-deployment-identity-overrides
                 auth-c flash-c cpath
                 (not (null (getf id-cfg :cookie-secure)))
                 (not (null cookie-secure-supplied)) (not (null cookie-secure-override))
                 (not (null env-cookie-secure-supplied)) (not (null env-cookie-secure))
                 ss sttl rwin pbkdf2)))
    (unless (eq (first check) :ok)
      (error "init-app-identity-runtime!: effective identity policy rejected (~S)" (second check)))
    (let ((csec (mandrill-formal-kernels:idp-cookie-secure (second check))))
      (if (getf id-cfg :has-v2-config)
          (let ((cfg-v2 (effect-server-identity-internal:make-identity-config-v2
                         :auth-cookie auth-c
                         :flash-cookie flash-c
                         :cookie-path cpath
                         :session-ttl-secs (if (> sttl 0) sttl (effect:seconds 1 d))
                         :recent-auth-window-secs (if (> rwin 0) rwin (effect:seconds 15 m))
                         :pbkdf2-iterations (if (> pbkdf2 0) pbkdf2 10000)
                         :same-site ss
                         :cookie-secure csec
                         :lockout-on-failure lockout
                         :password-min-length (if (member :password-min-length id-cfg :test #'eq)
                                                  (getf id-cfg :password-min-length) 6)
                         :password-required-unique-chars (if (member :password-required-unique-chars id-cfg :test #'eq)
                                                             (getf id-cfg :password-required-unique-chars) 1)
                         :lockout-max-failed-attempts (if (member :lockout-max-failed-attempts id-cfg :test #'eq)
                                                          (getf id-cfg :lockout-max-failed-attempts) 5)
                         :lockout-default-secs (if (member :lockout-default-secs id-cfg :test #'eq)
                                                   (getf id-cfg :lockout-default-secs) (effect:seconds 5 m))
                         :require-confirmed-email (not (null (getf id-cfg :require-confirmed-email)))
                         :require-unique-email (not (null (getf id-cfg :require-unique-email)))
                         :enable-durable-sessions (if (member :enable-durable-sessions id-cfg :test #'eq)
                                                      (not (null (getf id-cfg :enable-durable-sessions)))
                                                      t))))
            (effect-server-identity-internal:identity-init-with-config-v2
             rt-raw pool-id key-octets cfg-v2))
          (effect-server-identity-internal:identity-init-with-config
           rt-raw pool-id key-octets
           :auth-cookie auth-c
           :flash-cookie flash-c
           :cookie-path cpath
           :session-ttl-secs sttl
           :recent-auth-window-secs rwin
           :pbkdf2-iterations pbkdf2
           :same-site ss
           :cookie-secure csec
           :lockout-on-failure lockout)))))

(defun bootstrap-app-cms-runtime! (rt-handle cancel-tok app-spec)
  "Automatically register all declared `(:includes (:module cms:mer-extension ... :extension ...))`
   resources (base specs, `:form` widgets, full `contentmgmt2` models/relations, default UI labels,
   and optional `:translations` overrides) into Rust `CmsSubsystemState` during app startup."
  (let ((exts (mer-app-spec-cms-extensions app-spec)))
    (when exts
      (let ((boot-env (coalton:call-coalton-function
                       mer::%make-mer-env rt-handle (%opt-none) cancel-tok
                       (derive-app-default-locale app-spec))))
        (let* ((def-eff (coalton:call-coalton-function
                         mer::%bootstrap-cms-translations-sync
                         (%cl-cms-translations->coalton (%default-cms-translations))))
               (def-ex (coalton:call-coalton-function effect:run-effect-sync def-eff boot-env)))
          (multiple-value-bind (tag payload) (effect-internal:inspect-exit def-ex)
            (unless (eq tag :succeeded)
              (error "bootstrap-app-cms-runtime! (~S): default CMS translations failed (~A): ~S"
                     (mer-app-spec-name app-spec) tag payload))))
        (dolist (entry exts)
          (let ((ext-desig (getf entry :extension))
                (trans-desig (getf entry :translations)))
            (when ext-desig
              (let* ((ext (%resolve-cms-extension-value ext-desig))
                     (eff (coalton:call-coalton-function mer::%bootstrap-cms-ext-sync rt-handle ext))
                     (ex  (coalton:call-coalton-function effect:run-effect-sync eff boot-env)))
                (multiple-value-bind (tag payload) (effect-internal:inspect-exit ex)
                  (unless (eq tag :succeeded)
                    (error "bootstrap-app-cms-runtime! (~S): CMS resource registration failed (~A): ~S"
                           (mer-app-spec-name app-spec) tag payload)))))
            (when trans-desig
              (let* ((tmap (%resolve-optional-coalton-value trans-desig))
                     (eff (coalton:call-coalton-function
                           mer::%bootstrap-cms-translations-sync
                           (%cl-cms-translations->coalton (if (listp tmap) tmap nil))))
                     (ex (coalton:call-coalton-function effect:run-effect-sync eff boot-env)))
                (multiple-value-bind (tag payload) (effect-internal:inspect-exit ex)
                  (unless (eq tag :succeeded)
                    (error "bootstrap-app-cms-runtime! (~S): CMS translations failed (~A): ~S"
                           (mer-app-spec-name app-spec) tag payload)))))
            ))))))

(defun %resolve-app-default-context (app-spec)
  "Resolve `def-app`'s optional `(:root-context ...)` thunk/value, defaulting to Coalton `Unit`."
  (let ((decl (mer-app-spec-root-context app-spec)))
    (or (when decl (%resolve-optional-coalton-value decl))
        (coalton:coalton coalton:Unit))))

