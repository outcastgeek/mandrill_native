;;;; cl/mer/views.lisp
;;;;
;;;; Pyramid MultiView dispatch, all 8 built-in Pyramid view derivers in canonical
;;;; outer-to-inner order (`predicated -> secured -> csrf -> wrapper -> http-cache ->
;;;; rendered -> decorated -> user-view`) plus custom `ViewDeriverSpec` composition,
;;;; `ExceptionViewTable`, `MerRouterState` with request-bound services, and complete
;;;; `dispatch-mer-request` lifecycle execution.

(cl:in-package #:mer)

;;; ViewConfig, ViewDeriverSpec, ExceptionViewTable, & MerRouterState ---------

(eff:def-record HttpCacheSpec (:prefix %hcs :make %make-http-cache-spec :accessors cl:nil)
  (:seconds                     :u64)
  (:vary                        :string)
  (:private-when-authenticated? :bool))

(coalton-toplevel
  (declare http-cache-spec (U64 * String * Boolean -> HttpCacheSpec))
  (define (http-cache-spec secs vary priv?)
    "Construct an immutable `HttpCacheSpec` (max-age seconds, Vary header, private-when-authenticated?)."
    (%make-http-cache-spec secs vary priv?)))

(eff:def-record (ViewConfig :r :ctx) (:make %make-view-config)
  (:vc-route-name      :string               :accessor view-config-route-name)
  (:vc-context-name    :string               :accessor view-config-context-name)
  (:vc-view-name       :string               :accessor view-config-view-name)
  (:vc-renderer        (:opt :string)        :accessor view-config-renderer)
  (:vc-permission      (:opt :string)        :accessor view-config-permission)
  (:vc-require-csrf    (:opt :bool)          :accessor view-config-require-csrf?)
  (:vc-http-cache      (:opt HttpCacheSpec))
  (:vc-predicates      (:list ViewPredicate) :accessor view-config-predicates)
  (:vc-handler         ((MerRequest :ctx) -> (eff:Effect :r MerError (ring:RingResponse :r)))
                       :accessor view-config-handler))

(eff:def-record (ViewDeriverSpec :r :ctx) (:make %make-view-deriver-spec)
  (:vds-name  :string         :accessor deriver-name)
  (:vds-over  (:list :string) :accessor deriver-over)
  (:vds-under (:list :string) :accessor deriver-under)
  (:vds-apply ((ViewConfig :r :ctx)
               * ((MerRequest :ctx) -> (eff:Effect :r MerError (ring:RingResponse :r)))
               -> ((MerRequest :ctx) -> (eff:Effect :r MerError (ring:RingResponse :r))))
              :accessor deriver-apply))

(coalton-toplevel

  (repr :enum)
  (derive Eq)
  (define-type ExceptionKind
    ExcNotFound
    ExcForbidden
    ExcUnauthorized
    ExcBadRequest
    ExcConflict
    ExcGeneral))

(eff:def-record (ExceptionViewEntry :r :ctx) (:make make-exception-view-entry :accessors cl:nil)
  (:ev-kind       ExceptionKind)
  (:ev-predicates (:list ViewPredicate))
  (:ev-handler    ((MerRequest :ctx) * MerError -> (eff:Effect :r MerError (ring:RingResponse :r)))))

(eff:def-record (ExceptionViewTable :r :ctx) (:make make-exception-view-table :accessors cl:nil)
  (:evt-entries (:list (ExceptionViewEntry :r :ctx))))

(eff:def-record (RequestMethodSpec :r :ctx) (:make make-request-method-spec :accessors cl:nil)
  (:rms-name  :string :accessor request-method-name)
  (:rms-reify :bool   :accessor request-method-reify?)
  (:rms-fn    ((MerRequest :ctx) -> (eff:Effect :r MerError eff:RawVal))))

(eff:def-record (MerRouterState :r :ctx) (:accessors cl:nil)
  (:mrs-views               (:list (ViewConfig :r :ctx)))
  (:mrs-tweens              (:list (TweenSpec :r :ctx)))
  (:mrs-derivers            (:list (ViewDeriverSpec :r :ctx)))
  (:mrs-renderers           (RendererRegistry :r))
  (:mrs-subscribers         (:list (SubscriberEntry :r)))
  (:mrs-exc-views           (ExceptionViewTable :r :ctx))
  (:mrs-default-permission  (:opt :string))
  (:mrs-csrf-opts           CsrfOptions)
  (:mrs-permits-fn          (:opt ((MerRequest :ctx) * String -> (eff:Effect :r MerError AclDecision)))
                            :with-some %router-with-permits-fn)
  (:mrs-csrf-verify-fn      (:opt (CsrfOptions * (MerRequest :ctx) -> (eff:Effect :r MerError Unit)))
                            :with-some %router-with-csrf-verify-fn)
  (:mrs-traverser           (:opt ((MerRequest :ctx) -> (eff:Effect :r MerError (MerRequest :ctx))))
                            :with-some %router-with-traverser)
  (:mrs-db-config           (:opt mer-db:MerDbConfig)
                            :with-some %router-with-db-config)
  (:mrs-security-policy     (:opt IdentitySecurityPolicy)
                            :with-some %router-with-security-policy)
  (:mrs-session-factory     (:opt MerEncryptedSessionFactory)
                            :with-some %router-with-session-factory)
  (:mrs-locale-negotiator   (:opt mer-i18n:LocaleNegotiator)
                            :with-some %router-with-locale-negotiator)
  (:mrs-root-factory        (:opt :raw)
                            :with-some %router-with-root-factory)
  (:mrs-render-budget       (:opt :ufix) :with %router-with-render-budget)
  (:mrs-json-budget         (:opt :ufix) :with %router-with-json-budget)
  (:mrs-route-factories     (:list (:tuple :string ((MerRequest :ctx) -> (eff:Effect :r MerError :ctx))))
                            :with %router-with-route-factories)
  (:mrs-route-pregenerators (:list (:tuple :string UrlPregenerator))
                            :with %router-with-route-pregenerators)
  (:mrs-route-predicates    (:list (:tuple :string (:list RoutePredicate)))
                            :with %router-with-route-predicates)
  (:mrs-request-methods     (:list (RequestMethodSpec :r :ctx))
                            :with %router-with-request-methods)
  (:mrs-i18n-locales        (:list :string)
                            :with %router-with-i18n-locales))

(cl:defmacro view-deriver-spec (cl:&rest opts)
  "Data-driven Clojure/Malli builder for `ViewDeriverSpec`:
     (mer:view-deriver-spec :name :telemetry :over (:user-view) :under (:decorated) :apply fn)"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "mer:view-deriver-spec requires an even keyword plist, got ~S" opts))
  (cl:labels ((norm-name (x)
                (cl:if (cl:keywordp x)
                       (cl:substitute #\- #\_ (cl:string-downcase (cl:symbol-name x)))
                       x))
              (norm-list (v)
                (cl:cond
                  ((cl:or (cl:null v) (cl:eq v 'coalton:Nil)) 'coalton:Nil)
                  ((cl:consp v) `(coalton:make-list ,@(cl:mapcar #'norm-name v)))
                  (cl:t `(coalton:make-list ,(norm-name v))))))
    (cl:let ((name-expr cl:nil)
             (over-expr 'coalton:Nil)
             (under-expr 'coalton:Nil)
             (fn-expr cl:nil))
      (cl:loop :for (k v) :on opts :by #'cl:cddr :do
        (cl:case k
          (:name  (cl:setf name-expr (norm-name v)))
          (:over  (cl:setf over-expr (norm-list v)))
          (:under (cl:setf under-expr (norm-list v)))
          (:apply (cl:setf fn-expr v))
          (cl:otherwise (cl:error "Unknown mer:view-deriver-spec option ~S (allowed: :name :over :under :apply)" k))))
      (cl:unless name-expr (cl:error "mer:view-deriver-spec requires :name"))
      (cl:unless fn-expr   (cl:error "mer:view-deriver-spec requires :apply"))
      `(%make-view-deriver-spec ,name-expr ,over-expr ,under-expr ,fn-expr))))

(cl:defmacro exception-views (cl:&body clauses)
  "Data-driven MultiView builder for `ExceptionViewTable`:
     (mer:exception-views
       (:not-found    api-nf-fn  :accept \"application/json\")
       (:not-found    html-nf-fn)
       (:forbidden    fb-fn)
       (:unauthorized un-fn)
       (:bad-request  br-fn)
       (:conflict     cf-fn)
       (:general      gen-fn))"
  (cl:labels ((kind-sym (k)
                (cl:case k
                  (:not-found    'ExcNotFound)
                  (:forbidden    'ExcForbidden)
                  (:unauthorized 'ExcUnauthorized)
                  (:bad-request  'ExcBadRequest)
                  (:conflict     'ExcConflict)
                  (:general      'ExcGeneral)
                  (cl:otherwise
                   (cl:error "Unknown mer:exception-views kind ~S (allowed: :not-found :forbidden :unauthorized :bad-request :conflict :general)" k))))
              (compile-entry (clause)
                (cl:unless (cl:and (cl:consp clause) (cl:keywordp (cl:first clause)) (cl:>= (cl:length clause) 2))
                  (cl:error "mer:exception-views entry must be `(:kind handler [:accept ...] [:predicates (...)])`, got ~S" clause))
                (cl:let* ((ksym    (kind-sym (cl:first clause)))
                          (handler (cl:second clause))
                          (opts    (cl:cddr clause))
                          (accept  cl:nil)
                          (preds   cl:nil))
                  (cl:unless (cl:evenp (cl:length opts))
                    (cl:error "mer:exception-views options for ~S must be an even keyword plist, got ~S" (cl:first clause) opts))
                  (cl:loop :for (opt-k opt-v) :on opts :by #'cl:cddr :do
                    (cl:case opt-k
                      (:accept     (cl:setf accept opt-v))
                      (:predicates (cl:setf preds opt-v))
                      (cl:otherwise
                       (cl:error "Unknown mer:exception-views option ~S (allowed: :accept :predicates)" opt-k))))
                  (cl:let* ((all-clauses (cl:append (cl:when accept (cl:list (cl:list :accept accept)))
                                                    (cl:if (cl:and (cl:consp preds) (cl:consp (cl:first preds))
                                                                   (cl:keywordp (cl:caar preds)))
                                                           preds
                                                           cl:nil)))
                            (preds-expr (cl:cond
                                          (all-clauses `(view-predicates ,@all-clauses))
                                          (preds       preds)
                                          (cl:t        'coalton:Nil))))
                    `(make-exception-view-entry ,ksym ,preds-expr ,handler)))))
    (cl:if (cl:null clauses)
           '(empty-exception-view-table)
           `(make-exception-view-table (coalton:make-list ,@(cl:mapcar #'compile-entry clauses))))))

(cl:defmacro view-spec (cl:&rest opts)
  "Data-driven Clojure/Malli builder for `ViewConfig` (ONE univocal keyword set):
     (mer:view-spec :route :home :renderer :effect-html :permission :public
                    :predicates ((:method :get)) :handler home-view)"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "mer:view-spec requires an even keyword plist, got ~S" opts))
  (cl:let ((route "") (context "") (view "") (renderer 'coalton-prelude:None)
           (perm 'coalton-prelude:None) (csrf 'coalton-prelude:None)
           (cache 'coalton-prelude:None) (preds 'coalton:Nil) (handler cl:nil))
    (cl:labels ((norm-str (v) (cl:if (cl:keywordp v) (cl:string-downcase (cl:symbol-name v)) v))
                (norm-perm (v) (mi:%canonical-permission-name v))
                (norm-opt (v)
                  (cl:cond
                    ((cl:or (cl:null v) (cl:eq v 'coalton:Nil) (cl:eq v 'coalton-prelude:None)) 'coalton-prelude:None)
                    ((cl:and (cl:consp v) (cl:eq (cl:first v) 'coalton-prelude:Some)) v)
                    (cl:t `(coalton-prelude:Some ,(norm-str v)))))
                (norm-perm-opt (v)
                  (cl:cond
                    ((cl:or (cl:null v) (cl:eq v 'coalton:Nil) (cl:eq v 'coalton-prelude:None)) 'coalton-prelude:None)
                    ((cl:and (cl:consp v) (cl:eq (cl:first v) 'coalton-prelude:Some)) v)
                    (cl:t `(coalton-prelude:Some ,(norm-perm v)))))
                (norm-bool-opt (v)
                  (cl:cond
                    ((cl:eq v 'coalton-prelude:None) 'coalton-prelude:None)
                    ((cl:member v '(cl:t coalton:True :true) :test #'cl:eq) '(coalton-prelude:Some coalton:True))
                    ((cl:member v '(cl:nil coalton:Nil coalton:False :false) :test #'cl:eq) '(coalton-prelude:Some coalton:False))
                    (cl:t v))))
      (cl:loop :for (k v) :on opts :by #'cl:cddr :do
        (cl:case k
          (:route      (cl:setf route (norm-str v)))
          (:context    (cl:setf context (norm-str v)))
          (:name       (cl:setf view (norm-str v)))
          (:renderer   (cl:setf renderer (norm-opt v)))
          (:public     (cl:when (effect-internal:opt-true-p v)
                         (cl:setf perm '(coalton-prelude:Some no-permission-required))))
          (:permission
           (cl:setf perm (cl:if (cl:member v '(:public :no-permission-required))
                                '(coalton-prelude:Some no-permission-required)
                                (norm-perm-opt v))))
          (:csrf       (cl:setf csrf (norm-bool-opt v)))
          (:http-cache
           (cl:setf cache (cl:cond
                            ((cl:or (cl:null v) (cl:eq v 'coalton-prelude:None)) 'coalton-prelude:None)
                            ((cl:and (cl:consp v) (cl:eq (cl:first v) 'coalton-prelude:Some)) v)
                            ((cl:and (cl:consp v) (cl:keywordp (cl:first v)))
                             (cl:let ((secs 0) (vary "") (priv 'coalton:False))
                               (cl:loop :for (hk hv) :on v :by #'cl:cddr :do
                                 (cl:case hk
                                   (:seconds (cl:setf secs hv))
                                   (:vary (cl:setf vary hv))
                                   (:private-when-authenticated
                                    (cl:setf priv (cl:if (effect-internal:opt-true-p hv) 'coalton:True 'coalton:False)))
                                   (cl:otherwise (cl:error "Unknown :http-cache option ~S" hk))))
                               `(coalton-prelude:Some (%make-http-cache-spec ,secs ,vary ,priv))))
                            (cl:t
                             `(coalton-prelude:Some (%make-http-cache-spec ,v "" coalton:False))))))
          (:predicates
           (cl:setf preds (cl:cond
                            ((cl:or (cl:null v) (cl:eq v 'coalton:Nil)) 'coalton:Nil)
                            ((cl:and (cl:consp v) (cl:consp (cl:first v)) (cl:keywordp (cl:caar v)))
                             `(view-predicates ,@v))
                            (cl:t v))))
          (:handler    (cl:setf handler v))
          (cl:otherwise
           (cl:error "mer:view-spec: unknown option ~S (allowed: :route :context :name :renderer :public :permission :csrf :http-cache :predicates :handler)" k))))
      (cl:unless handler (cl:error "mer:view-spec requires :handler"))
      `(%make-view-config ,route ,context ,view ,renderer ,perm ,csrf ,cache ,preds ,handler))))

(cl:defmacro router-state (cl:&key ((:views views-opt) 'coalton:Nil)
                                   ((:tweens tweens-opt) 'coalton:Nil)
                                   ((:derivers derivers-opt) 'coalton:Nil)
                                   ((:renderers renderers-opt) '(default-renderer-registry))
                                   ((:subscribers subs-opt) 'coalton:Nil)
                                   ((:exceptions exc-opt) '(empty-exception-view-table))
                                   ((:default-permission def-perm-opt) 'coalton-prelude:None)
                                   ((:csrf csrf-opt) '(default-csrf-options))
                                   ((:permits permits-opt) 'coalton-prelude:None)
                                   ((:csrf-verify csrf-ver-opt) 'coalton-prelude:None)
                                   ((:traverser trav-opt) 'coalton-prelude:None)
                                   ((:db-config db-opt) cl:nil)
                                   ((:security-policy sec-opt) cl:nil)
                                   ((:identity-policy id-pol-opt) cl:nil)
                                   ((:session-factory sess-opt) cl:nil)
                                   ((:locale-negotiator loc-opt) cl:nil)
                                   ((:route-factories rfac-opt) cl:nil)
                                   ((:route-pregenerators rpreg-opt) cl:nil)
                                   ((:route-predicates rpred-opt) cl:nil)
                                   ((:request-methods rmeth-opt) cl:nil)
                                   ((:i18n-locales iloc-opt) cl:nil)
                                   ((:render-budget rbud-opt) cl:nil)
                                   ((:json-budget jbud-opt) cl:nil))
  "Data-driven Clojure/Malli builder for `MerRouterState` (ONE flat immutable spec, zero builder chains)."
  (cl:let* ((dp (cl:cond
                  ((cl:or (cl:null def-perm-opt) (cl:eq def-perm-opt 'coalton-prelude:None))
                   'coalton-prelude:None)
                  ((cl:member def-perm-opt '(:public :no-permission-required))
                   '(coalton-prelude:Some no-permission-required))
                  ((cl:stringp def-perm-opt)
                   `(coalton-prelude:Some ,def-perm-opt))
                  ((cl:keywordp def-perm-opt)
                   `(coalton-prelude:Some ,(mi:%canonical-permission-name def-perm-opt)))
                  (cl:t def-perm-opt)))
            (form `(%make-mer-router-state ,views-opt ,tweens-opt ,derivers-opt ,renderers-opt ,subs-opt
                                           ,exc-opt ,dp ,csrf-opt ,permits-opt ,csrf-ver-opt ,trav-opt)))
    (cl:when db-opt     (cl:setf form `(%router-with-db-config ,form ,db-opt)))
    (cl:when sec-opt    (cl:setf form `(%router-with-security-policy ,form ,sec-opt)))
    (cl:when id-pol-opt (cl:setf form `(%router-with-identity-policy ,form ,id-pol-opt)))
    (cl:when sess-opt   (cl:setf form `(%router-with-session-factory ,form ,sess-opt)))
    (cl:when loc-opt    (cl:setf form `(%router-with-locale-negotiator ,form ,loc-opt)))
    (cl:when rfac-opt   (cl:setf form `(%router-with-route-factories ,form ,rfac-opt)))
    (cl:when rpreg-opt  (cl:setf form `(%router-with-route-pregenerators ,form ,rpreg-opt)))
    (cl:when rpred-opt  (cl:setf form `(%router-with-route-predicates ,form ,rpred-opt)))
    (cl:when rmeth-opt  (cl:setf form `(%router-with-request-methods ,form ,rmeth-opt)))
    (cl:when iloc-opt   (cl:setf form `(%router-with-i18n-locales ,form ,iloc-opt)))
    (cl:when (cl:or rbud-opt jbud-opt)
      (cl:setf form `(%router-with-response-budgets
                      ,form
                      ,(cl:if rbud-opt `(coalton-prelude:Some ,rbud-opt) 'coalton-prelude:None)
                      ,(cl:if jbud-opt `(coalton-prelude:Some ,jbud-opt) 'coalton-prelude:None))))
    form))

(coalton-toplevel

  (declare view-config-http-cache-secs ((ViewConfig :r :ctx) -> (Optional U64)))
  (define (view-config-http-cache-secs cfg)
    (map (fn (s) (.seconds s)) (.vc-http-cache cfg)))

  ;; Canonical 8 Built-In Pyramid View Deriver Names ---------------------------

  (declare built-in-deriver-names (List String))
  (define built-in-deriver-names
    (make-list "predicated" "secured" "csrf" "wrapper"
               "http-cache" "rendered" "decorated" "user-view"))

  ;; MultiView Exception Views Dispatch (With Full Pyramid View Predicates!) ---

  (declare empty-exception-view-table (Void -> (ExceptionViewTable :r :ctx)))
  (define (empty-exception-view-table)
    (make-exception-view-table Nil))

  (define (%error->exception-kind err)
    (match err
      ((HttpNotFound _)     ExcNotFound)
      ((HttpForbidden _)    ExcForbidden)
      ((HttpUnauthorized _) ExcUnauthorized)
      ((HttpBadRequest _)   ExcBadRequest)
      ((HttpConflict _)     ExcConflict)
      ((HttpMvccConflict _) ExcConflict)
      (_                    ExcGeneral)))

  (declare %find-matching-exception-entry
           (ExceptionKind * (List (ExceptionViewEntry :r :ctx)) * (MerRequest :ctx)
            -> (Optional ((MerRequest :ctx) * MerError -> (eff:Effect :r MerError (ring:RingResponse :r))))))
  (define (%find-matching-exception-entry target-kind entries req)
    (match entries
      ((Nil) None)
      ((Cons entry rest)
       (if (and (== (.ev-kind entry) target-kind)
                (evaluate-view-predicates (.ev-predicates entry) req))
           (Some (.ev-handler entry))
           (%find-matching-exception-entry target-kind rest req)))))

  (declare dispatch-exception-view ((ExceptionViewTable :r :ctx) * (MerRequest :ctx) * MerError -> (eff:Effect :r MerError (ring:RingResponse :r))))
  (define (dispatch-exception-view table req err)
    (let ((target-kind (%error->exception-kind err))
          (entries (.evt-entries table))
          (invoke-exc
            (fn (hfn)
              (do
                (_ <- (eff:eff-sync (fn () (request-reified-set req "mer:in-rendered-deriver"
                                                                (lisp (-> eff:RawVal) () cl:t)))))
                (resp0 <- (hfn req err))
                (_ <- (eff:eff-sync (fn () (request-reified-set req "mer:in-rendered-deriver"
                                                                (lisp (-> eff:RawVal) () cl:nil)))))
                (resp1 <-
                  (match (request-take-render-payload req)
                    ((Some (RenderDeferred render-thunk))
                     (do
                       (let subs = (match (request-reified-get req "mer:cfg:subscribers")
                                     ((Some raw) (lisp (-> (List (SubscriberEntry :r))) (raw) raw))
                                     ((None)     Nil)))
                       (_ <- (%fire-before-render-bag subs req "exception"))
                       (r-ren <- (render-thunk))
                       (eff:eff-succeed
                        (if (== (ring:response-status r-ren) 200)
                            (ring:response-with-status r-ren (mer-error-status err))
                            r-ren))))
                    (_ (eff:eff-succeed resp0))))
                (eff:eff-succeed resp1)))))
      (match (%find-matching-exception-entry target-kind entries req)
        ((Some handler-fn) (invoke-exc handler-fn))
        ((None)
         (if (== target-kind ExcGeneral)
             (eff:eff-succeed (mer-error->response err))
             (match (%find-matching-exception-entry ExcGeneral entries req)
               ((Some gen-fn) (invoke-exc gen-fn))
               ((None)        (eff:eff-succeed (mer-error->response err)))))))))

  ;; User-Defined Request Methods (`config.add_request_method(..., reify=True)`)

  (declare %find-request-method-spec
           (String * (List (RequestMethodSpec :r :ctx)) -> (Optional (RequestMethodSpec :r :ctx))))
  (define (%find-request-method-spec target specs)
    (match specs
      ((Nil) None)
      ((Cons spec rest)
       (if (== (.rms-name spec) target) (Some spec) (%find-request-method-spec target rest)))))

  (declare invoke-request-method ((MerRequest :ctx) * String -> (eff:Effect :r MerError eff:RawVal)))
  (define (invoke-request-method req method-name)
    "Invoke a registered Pyramid request method by name on `req`, memoizing once when `:reify True`."
    (match (request-reified-get req "mer:cfg:request-methods")
      ((None)
       (eff:eff-fail (HttpInternalServerError (eff:cat "No request methods registered on router (requested: " method-name ")"))))
      ((Some raw-specs)
       (let ((specs (lisp (-> (List (RequestMethodSpec :r :ctx))) (raw-specs) raw-specs)))
         (match (%find-request-method-spec method-name specs)
           ((None)
            (eff:eff-fail (HttpInternalServerError (eff:cat "Unknown request method: " method-name))))
           ((Some spec)
            (if (.rms-reify spec)
                (let ((cache-key (eff:cat "mer:rm:" method-name)))
                  (match (request-reified-get req cache-key)
                    ((Some cached) (eff:eff-succeed cached))
                    ((None)
                     (do
                       (computed <- ((.rms-fn spec) req))
                       (_ <- (eff:eff-sync (fn () (progn (request-reified-set req cache-key computed) Unit))))
                       (eff:eff-succeed computed)))))
                ((.rms-fn spec) req))))))))

  ;; Unified Runtime Router State & Request-Bound Service Builders -------------

  (declare %make-mer-router-state ((List (ViewConfig :r :ctx)) * (List (TweenSpec :r :ctx)) * (List (ViewDeriverSpec :r :ctx)) * (RendererRegistry :r) * (List (SubscriberEntry :r)) * (ExceptionViewTable :r :ctx) * (Optional String) * CsrfOptions * (Optional ((MerRequest :ctx) * String -> (eff:Effect :r MerError AclDecision))) * (Optional (CsrfOptions * (MerRequest :ctx) -> (eff:Effect :r MerError Unit))) * (Optional ((MerRequest :ctx) -> (eff:Effect :r MerError (MerRequest :ctx)))) -> (MerRouterState :r :ctx)))
  (define (%make-mer-router-state views tweens derivers renderers subscribers exc-views
                                  default-permission csrf-opts permits-fn csrf-verify-fn traverser)
    (MerRouterState views tweens derivers renderers subscribers exc-views
                    default-permission csrf-opts permits-fn csrf-verify-fn traverser
                    None None None None None None None
                    Nil Nil Nil Nil Nil))

  (declare %router-with-response-budgets
           ((MerRouterState :r :ctx) * (Optional UFix) * (Optional UFix) -> (MerRouterState :r :ctx)))
  (define (%router-with-response-budgets r html-bytes json-bytes)
    (%router-with-json-budget (%router-with-render-budget r html-bytes) json-bytes))

  (declare %router-with-identity-policy
           ((eff:HasIdentity :r) (ResourceNode :ctx) (HasAcl :ctx)
            => (MerRouterState :r :ctx) * IdentitySecurityPolicy -> (MerRouterState :r :ctx)))
  (define (%router-with-identity-policy router pol)
    "Bind `pol` on `router` and wire live `identity_rs` `secured` + `csrf` derivers."
    (%router-with-csrf-verify-fn
     (%router-with-permits-fn
      (%router-with-security-policy router pol)
      (fn (req perm) (has-permission pol req (request-context req) perm)))
     (fn (opts req) (eff:eff-void (check-csrf-token opts req)))))

  (declare %router-with-default-identity-policy
           ((MerRouterState MerEnv :ctx) * IdentitySecurityPolicy -> (MerRouterState MerEnv :ctx)))
  (define (%router-with-default-identity-policy router pol)
    "CL-callable `MerEnv` helper wiring `pol`, live `identity_rs` RBAC/TOCTOU, and CSRF verification."
    (%router-with-csrf-verify-fn
     (%router-with-permits-fn
      (%router-with-security-policy router pol)
      (fn (req perm)
        (let ((acl-lineage
                (match (request-reified-get req "mer:ctx:acl-lineage")
                  ((Some raw) (lisp (-> (List (List AclAce))) (raw) raw))
                  ((None)
                   (let ((ctx (request-context req)))
                     (lisp (-> (List (List AclAce))) (ctx)
                       (mi:context-acl-lineage ctx)))))))
          (policy-permits? pol req acl-lineage perm))))
     (fn (opts req) (eff:eff-void (check-csrf-token opts req)))))

  ;; All 8 Built-In Pyramid View Derivers + Custom Derivers --------------------

  (define (%method-is-mutating? method)
    (match method
      ((srv:MethodGet) False)
      ((srv:MethodHead) False)
      ((srv:MethodOptions) False)
      (_ True)))

  (define (%find-pred-permission preds)
    (match preds
      ((Nil) None)
      ((Cons (ViewPredPermission p) _) (Some p))
      ((Cons _ rest) (%find-pred-permission rest))))

  (define (%find-pred-check-csrf preds)
    (match preds
      ((Nil) None)
      ((Cons (ViewPredCheckCsrf b) _) (Some b))
      ((Cons _ rest) (%find-pred-check-csrf rest))))

  (declare %resolve-view-permission ((MerRouterState :r :ctx) * (ViewConfig :r :ctx) -> (Optional String)))
  (define (%resolve-view-permission router cfg)
    (match (.vc-permission cfg)
      ((Some p) (Some p))
      ((None)
       (match (%find-pred-permission (.vc-predicates cfg))
         ((Some p) (Some p))
         ((None)   (.mrs-default-permission router))))))

  (declare %resolve-view-require-csrf? ((MerRouterState :r :ctx) * (ViewConfig :r :ctx) * (MerRequest :ctx) -> Boolean))
  (define (%resolve-view-require-csrf? router cfg req)
    (match (.vc-require-csrf cfg)
      ((Some req?) req?)
      ((None)
       (match (%find-pred-check-csrf (.vc-predicates cfg))
         ((Some req?) req?)
         ((None) (and (csrf-require? (.mrs-csrf-opts router))
                      (%method-is-mutating? (request-method req))))))))

  (define (%append-response-headers resp extra-headers)
    (match extra-headers
      ((Nil) resp)
      ((Cons pair rest)
       (%append-response-headers
        (if (== (str:downcase (srv:header-pair-name pair)) "content-type")
            resp
            (ring:response-with-header resp (srv:header-pair-name pair) (srv:header-pair-value pair)))
        rest))))

  (define (%append-response-cookies resp extra-cookies)
    (match extra-cookies
      ((Nil) resp)
      ((Cons ck rest)
       (%append-response-cookies (ring:response-with-cookie resp ck) rest))))

  (declare %built-in-deriver-specs ((MerRouterState :r :ctx) -> (List (ViewDeriverSpec :r :ctx))))
  (define (%built-in-deriver-specs router)
    (make-list
     ;; 1. predicated
     (ViewDeriverSpec
      "predicated" (singleton "secured") Nil
      (fn (cfg next)
        (fn (req)
          (if (evaluate-view-predicates (.vc-predicates cfg) req)
              (next req)
              (eff:eff-fail (HttpNotFound "View predicates did not match request"))))))

     ;; 2. secured (fail-closed if permission is required without ISecurityPolicy)
     (ViewDeriverSpec
      "secured" (singleton "csrf") (singleton "predicated")
      (fn (cfg next)
        (fn (req)
          (match (%resolve-view-permission router cfg)
            ((None) (next req))
            ((Some req-perm)
             (if (permission-is-anonymous? req-perm)
                 (next req)
                 (match (.mrs-permits-fn router)
                   ((None)
                    (eff:eff-fail
                     (HttpForbidden
                      (eff:cat "Authorization required for permission '" req-perm
                               "' but no ISecurityPolicy is configured"))))
                   ((Some permits-fn)
                    (do
                      (decision <- (permits-fn req req-perm))
                      (match decision
                        ((AclAllowed) (next req))
                        ((AclDenied)
                         (eff:eff-fail
                          (HttpForbidden (eff:cat "Access denied for permission: " req-perm))))))))))))))

     ;; 3. csrf (origin check + live identity_rs ProtectedRequestGrant, fail-closed)
     (ViewDeriverSpec
      "csrf" (singleton "wrapper") (singleton "secured")
      (fn (cfg next)
        (fn (req)
          (if (%resolve-view-require-csrf? router cfg req)
              (let ((opts (.mrs-csrf-opts router)))
                (do
                  (_ <- (if (csrf-check-origin? opts) (check-csrf-origin req) (eff:eff-unit)))
                  (_ <- (match (.mrs-csrf-verify-fn router)
                          ((None)
                           (eff:eff-fail
                            (HttpForbidden
                             "CSRF protection required but no identity CSRF verifier is configured")))
                          ((Some verify-fn) (verify-fn opts req))))
                  (next req)))
              (next req)))))

     ;; 4. wrapper
     (ViewDeriverSpec "wrapper" (singleton "http-cache") (singleton "csrf") (fn (_cfg next) next))

     ;; 5. http-cache (supports :seconds, :vary, :private-when-authenticated, preserves explicit Cache-Control)
     (ViewDeriverSpec
      "http-cache" (singleton "rendered") (singleton "wrapper")
      (fn (cfg next)
        (match (.vc-http-cache cfg)
          ((None) next)
          ((Some raw-spec)
           (let ((secs  (.seconds (the HttpCacheSpec raw-spec)))
                 (vary  (.vary (the HttpCacheSpec raw-spec)))
                 (priv? (.private-when-authenticated? (the HttpCacheSpec raw-spec))))
             (fn (req)
               (eff:eff-map
                (fn (resp)
                  (let* ((has-cc? (eff:opt-some?
                                   (eff:find-by (fn (h) (== (str:downcase (srv:header-pair-name h)) "cache-control"))
                                                (ring:response-headers resp))))
                         (has-vary? (eff:opt-some?
                                     (eff:find-by (fn (h) (== (str:downcase (srv:header-pair-name h)) "vary"))
                                                  (ring:response-headers resp))))
                         (has-auth? (or (eff:opt-some? (req-header req "cookie"))
                                        (eff:opt-some? (req-header req "authorization"))))
                         (cc-val (cond
                                   ((and priv? has-auth?) "private, no-store")
                                   ((== secs 0)           "no-cache, no-store, must-revalidate")
                                   (True                  (eff:cat "max-age=" (eff:u64->string secs)))))
                         (resp1 (if has-cc? resp (ring:response-with-header resp "cache-control" cc-val))))
                    (if (and (eff:non-empty? vary) (not has-vary?))
                        (ring:response-with-header resp1 "vary" vary)
                        resp1)))
                (next req))))))))

     ;; 6. rendered (fires BeforeRenderEvent ONCE, executes typed RenderPayload or NamedRenderer, applies request.response)
     (ViewDeriverSpec
      "rendered" (singleton "decorated") (singleton "http-cache")
      (fn (cfg next)
        (match (.vc-renderer cfg)
          ((None) next)
          ((Some ren-name)
           (fn (req)
             (do
               (_ <- (eff:eff-sync (fn () (request-reified-set req "mer:in-rendered-deriver"
                                                               (lisp (-> eff:RawVal) () cl:t)))))
               (raw-resp <- (next req))
               (_ <- (eff:eff-sync (fn () (request-reified-set req "mer:in-rendered-deriver"
                                                               (lisp (-> eff:RawVal) () cl:nil)))))
               (globals-bag <- (%fire-before-render-bag (.mrs-subscribers router) req ren-name))
               (rendered-resp <-
                 (match (request-take-render-payload req)
                   ((Some (RenderDeferred render-thunk))
                    (render-thunk))
                   ((Some (RenderTextValue txt))
                    (do
                      (merged <- (eff:eff-sync (fn () (%read-globals-from-bag globals-bag))))
                      (render-to-response (.mrs-renderers router) ren-name (RendererInput txt merged))))
                   ((None)
                    (match (ring:response-body-string raw-resp)
                      ((Ok body-str)
                       (do
                         (merged <- (eff:eff-sync (fn () (%read-globals-from-bag globals-bag))))
                         (render-to-response (.mrs-renderers router) ren-name (RendererInput body-str merged))))
                      ((Err _)
                       (eff:eff-succeed raw-resp))))))
               (let status-preserved =
                 (if (== (ring:response-status raw-resp) 200)
                     rendered-resp
                     (ring:response-with-status rendered-resp (ring:response-status raw-resp))))
               (let with-raw-hdrs =
                 (%append-response-cookies
                  (%append-response-headers status-preserved (ring:response-headers raw-resp))
                  (ring:response-cookies raw-resp)))
               (eff:eff-succeed with-raw-hdrs)))))))

     ;; 7. decorated & 8. user-view
     (ViewDeriverSpec "decorated" (singleton "user-view") (singleton "rendered") (fn (_cfg next) next))
     (ViewDeriverSpec "user-view" Nil (singleton "decorated") (fn (_cfg next) next))))

  (define (%string-in-list? target xs)
    (match xs
      ((Nil) False)
      ((Cons head rest) (or (== head target) (%string-in-list? target rest)))))

  (declare %deriver-list-has-name? (String * (List (ViewDeriverSpec :r :ctx)) -> Boolean))
  (define (%deriver-list-has-name? name ds)
    (match ds
      ((Nil) False)
      ((Cons d rest) (or (== (.vds-name d) name) (%deriver-list-has-name? name rest)))))

  (declare %deriver-list-replace ((ViewDeriverSpec :r :ctx) * (List (ViewDeriverSpec :r :ctx)) -> (List (ViewDeriverSpec :r :ctx))))
  (define (%deriver-list-replace target ds)
    (match ds
      ((Nil) (singleton target))
      ((Cons d rest)
       (if (== (.vds-name d) (.vds-name target))
           (Cons target rest)
           (Cons d (%deriver-list-replace target rest))))))

  (declare %insert-before-any ((ViewDeriverSpec :r :ctx) * (List String) * (List (ViewDeriverSpec :r :ctx)) -> (List (ViewDeriverSpec :r :ctx))))
  (define (%insert-before-any item anchors ds)
    (match ds
      ((Nil) (singleton item))
      ((Cons d rest)
       (if (%string-in-list? (.vds-name d) anchors)
           (Cons item (Cons d rest))
           (Cons d (%insert-before-any item anchors rest))))))

  (define (%insert-after-last-any item anchors ds)
    (reverse (%insert-before-any item anchors (reverse ds))))

  (declare %first-anchor-idx ((List String) * (List (ViewDeriverSpec :r :ctx)) * UFix -> (Optional UFix)))
  (define (%first-anchor-idx anchors ds idx)
    (match ds
      ((Nil) None)
      ((Cons d rest)
       (if (%string-in-list? (.vds-name d) anchors)
           (Some idx)
           (%first-anchor-idx anchors rest (+ idx 1))))))

  (declare %last-anchor-after-idx ((List String) * (List (ViewDeriverSpec :r :ctx)) * UFix * (Optional UFix) -> (Optional UFix)))
  (define (%last-anchor-after-idx anchors ds idx best)
    (match ds
      ((Nil) best)
      ((Cons d rest)
       (let ((next-best (if (%string-in-list? (.vds-name d) anchors) (Some (+ idx 1)) best)))
         (%last-anchor-after-idx anchors rest (+ idx 1) next-best)))))

  (declare %insert-at-idx (UFix * (ViewDeriverSpec :r :ctx) * (List (ViewDeriverSpec :r :ctx)) -> (List (ViewDeriverSpec :r :ctx))))
  (define (%insert-at-idx idx item ds)
    (if (== idx 0)
        (Cons item ds)
        (match ds
          ((Nil) (singleton item))
          ((Cons d rest) (Cons d (%insert-at-idx (- idx 1) item rest))))))

  (declare %merge-custom-deriver ((ViewDeriverSpec :r :ctx) * (List (ViewDeriverSpec :r :ctx)) -> (List (ViewDeriverSpec :r :ctx))))
  (define (%merge-custom-deriver custom ds)
    "Insert or replace `custom` respecting BOTH `:over` and `:under` placement constraints."
    (if (%deriver-list-has-name? (.vds-name custom) ds)
        (%deriver-list-replace custom ds)
        (let ((has-over?  (match (.vds-over custom)  ((Nil) False) ((Cons _ _) True)))
              (has-under? (match (.vds-under custom) ((Nil) False) ((Cons _ _) True))))
          (cond
            ((and has-over? has-under?)
             (let ((min-opt (%last-anchor-after-idx (.vds-under custom) ds 0 None))
                   (max-opt (%first-anchor-idx (.vds-over custom) ds 0)))
               (match (Tuple min-opt max-opt)
                 ((Tuple (Some min-pos) (Some max-pos))
                  (%insert-at-idx (if (<= min-pos max-pos) max-pos min-pos) custom ds))
                 ((Tuple (Some min-pos) (None))
                  (%insert-at-idx min-pos custom ds))
                 ((Tuple (None) (Some max-pos))
                  (%insert-at-idx max-pos custom ds))
                 ((Tuple (None) (None))
                  (%insert-before-any custom (singleton "user-view") ds)))))
            (has-over?
             (%insert-before-any custom (.vds-over custom) ds))
            (has-under?
             (%insert-after-last-any custom (.vds-under custom) ds))
            (True
             (%insert-before-any custom (singleton "user-view") ds))))))

  (define (%merge-custom-derivers customs base)
    (match customs
      ((Nil) base)
      ((Cons c rest) (%merge-custom-derivers rest (%merge-custom-deriver c base)))))

  (declare %fold-derivers ((List (ViewDeriverSpec :r :ctx)) * (ViewConfig :r :ctx) * ((MerRequest :ctx) -> (eff:Effect :r MerError (ring:RingResponse :r))) -> ((MerRequest :ctx) -> (eff:Effect :r MerError (ring:RingResponse :r)))))
  (define (%fold-derivers ordered-derivers cfg inner-handler)
    (match ordered-derivers
      ((Nil) inner-handler)
      ((Cons d rest) ((.vds-apply d) cfg (%fold-derivers rest cfg inner-handler)))))

  (declare apply-view-derivers ((MerRouterState :r :ctx) * (ViewConfig :r :ctx) -> ((MerRequest :ctx) -> (eff:Effect :r MerError (ring:RingResponse :r)))))
  (define (apply-view-derivers router cfg)
    (%fold-derivers (%merge-custom-derivers (.mrs-derivers router) (%built-in-deriver-specs router))
                    cfg (.vc-handler cfg)))

  ;; MultiView Candidate Selection & Complete Pyramid Request Dispatch ---------

  (define (%context-name-matches? expected-ctx-name req)
    (if (eff:str-empty? expected-ctx-name)
        True
        (let ((exp-lc (str:downcase expected-ctx-name)))
          (match (request-reified-get req "__mer_context_name__")
            ((Some raw-name)
             (== (str:downcase (lisp (-> String) (raw-name) (cl:if (cl:stringp raw-name) raw-name "")))
                 exp-lc))
            ((None)
             (let ((ctx (request-context req)))
               (let ((ctx-ty (lisp (-> String) (ctx) (mi:context-type-name ctx))))
                 (or (== (str:downcase ctx-ty) exp-lc)
                     (== (str:downcase (%last-string-or-empty (request-traversed req))) exp-lc)))))))))

  (declare %view-matches-request? ((ViewConfig :r :ctx) * (MerRequest :ctx) -> Boolean))
  (define (%view-matches-request? vc req)
    (and (or (eff:str-empty? (.vc-route-name vc))
             (== (.vc-route-name vc) (request-route-name req)))
         (== (.vc-view-name vc) (request-view-name req))
         (%context-name-matches? (.vc-context-name vc) req)
         (evaluate-view-predicates (.vc-predicates vc) req)))

  (define (%select-matching-view candidates req)
    (match candidates
      ((Nil)
       (eff:eff-fail
        (HttpNotFound
         (eff:cat "No matching view found for route '" (request-route-name req)
                  "' path '" (request-path req)
                  "' view '" (request-view-name req) "'"))))
      ((Cons vc rest)
       (if (%view-matches-request? vc req)
           (eff:eff-succeed vc)
           (%select-matching-view rest req)))))

  (define (%tweens-contain-name? target tweens)
    (match tweens
      ((Nil) False)
      ((Cons tw rest) (or (== (tween-spec-name tw) target) (%tweens-contain-name? target rest)))))

  (define (%split-tweens-around-excview remaining over-acc under-acc)
    (match remaining
      ((Nil) (Tuple (reverse over-acc) (reverse under-acc)))
      ((Cons tw rest)
       (if (%string-in-list? tween-excview (tween-spec-under tw))
           (%split-tweens-around-excview rest over-acc (Cons tw under-acc))
           (%split-tweens-around-excview rest (Cons tw over-acc) under-acc)))))

  (declare %build-router-tween-chain ((MerRouterState :r :ctx) * ((MerRequest :ctx) -> (eff:Effect :r MerError (ring:RingResponse :r))) -> ((MerRequest :ctx) -> (eff:Effect :r MerError (ring:RingResponse :r)))))
  (define (%build-router-tween-chain router main-handler)
    (let ((tweens (.mrs-tweens router)))
      (if (%tweens-contain-name? tween-excview tweens)
          (compose-tweens tweens main-handler)
          (let* ((exc-table (.mrs-exc-views router))
                 (exc-spec (%make-tween-spec
                            tween-excview (singleton tween-main) (singleton tween-ingress)
                            (excview-tween-factory
                             (fn (r err) (dispatch-exception-view exc-table r err))))))
            (match (%split-tweens-around-excview tweens Nil Nil)
              ((Tuple over-exc under-exc)
               (compose-tweens (append over-exc (Cons exc-spec under-exc)) main-handler)))))))

  (declare %bind-router-services ((MerRouterState :r :ctx) * (MerRequest :ctx) -> (MerRequest :ctx)))
  (define (%bind-router-services router req)
    (progn
      (match (.mrs-db-config router)
        ((Some cfg) (mer-db:request-bind-db-config req cfg))
        ((None) Unit))
      (request-bind-csrf-options req (.mrs-csrf-opts router))
      (match (.mrs-security-policy router)
        ((Some pol) (request-bind-security-policy req pol))
        ((None) Unit))
      (match (.mrs-session-factory router)
        ((Some fac) (request-bind-session-factory req fac))
        ((None) Unit))
      (match (.mrs-root-factory router)
        ((Some rf) (request-reified-set req "mer:cfg:root-factory" rf))
        ((None) Unit))
      (match (.mrs-render-budget router)
        ((Some nb) (request-reified-set req "mer:cfg:max-render-bytes" (lisp (-> eff:RawVal) (nb) nb)))
        ((None) Unit))
      (match (.mrs-json-budget router)
        ((Some nb) (request-reified-set req "mer:cfg:max-json-bytes" (lisp (-> eff:RawVal) (nb) nb)))
        ((None) Unit))
      (let ((pregens (.mrs-route-pregenerators router)))
        (request-reified-set req "mer:cfg:route-pregenerators" (lisp (-> eff:RawVal) (pregens) pregens)))
      (let ((rmethods (.mrs-request-methods router)))
        (request-reified-set req "mer:cfg:request-methods" (lisp (-> eff:RawVal) (rmethods) rmethods)))
      (let ((subs (.mrs-subscribers router)))
        (request-reified-set req "mer:cfg:subscribers" (lisp (-> eff:RawVal) (subs) subs)))
      (let ((locales (.mrs-i18n-locales router)))
        (mer-i18n:request-bind-supported-locales req locales))
      (match (.mrs-locale-negotiator router)
        ((Some neg)
         (progn
           (mer-i18n:request-bind-locale-negotiator req neg)
           (request-with-locale req (mer-i18n:negotiate-request-locale neg req))))
        ((None) req))))

  (define (%find-by-route-key target pairs)
    (match pairs
      ((Nil) None)
      ((Cons (Tuple rname val) rest)
       (if (== rname target) (Some val) (%find-by-route-key target rest)))))

  (define (%run-finished-callbacks-eff req)
    (eff:eff-sync (fn () (run-finished-callbacks req))))

  (declare dispatch-mer-request ((MerRouterState :r :ctx) * (MerRequest :ctx) -> (eff:Effect :r MerError (ring:RingResponse :r))))
  (define (dispatch-mer-request router req)
    "Bind router services onto `req`, run full Pyramid lifecycle (`NewRequest` -> tweens ->
route predicates -> per-route root `:factory` -> `BeforeTraversal` -> traversal -> `ContextFound`
-> MultiView + 8 derivers -> response callbacks -> `NewResponse` -> guaranteed LIFO finished callbacks)."
    (let* ((subscribers (.mrs-subscribers router))
           (main-handler
             (fn (r)
               (do
                 ;; 1. Enforce matched route's `:route-predicates` (if declared)
                 (_ <- (match (%find-by-route-key (request-route-name r) (.mrs-route-predicates router))
                         ((None) (eff:eff-unit))
                         ((Some rpreds)
                          (if (evaluate-route-predicates rpreds r)
                              (eff:eff-unit)
                              (eff:eff-fail
                               (HttpNotFound
                                (eff:cat "Route predicates did not match route '" (request-route-name r) "'")))))))
                 ;; 2. Apply matched route's per-route root `:factory` (if declared) BEFORE traversal
                 (r-with-root <- (match (%find-by-route-key (request-route-name r) (.mrs-route-factories router))
                                   ((None) (eff:eff-succeed r))
                                   ((Some factory-fn)
                                    (do
                                      (new-ctx <- (factory-fn r))
                                      (eff:eff-succeed (request-with-context r new-ctx))))))
                 ;; 3. BeforeTraversal -> ITraverser -> ContextFound -> MultiView + 8 View Derivers
                 (_ <- (notify-subscribers subscribers (BeforeTraversalEvent (%erase-req-ctx r-with-root))))
                 (traversed-req <- (match (.mrs-traverser router)
                                     ((None) (eff:eff-succeed r-with-root))
                                     ((Some traverse-fn) (traverse-fn r-with-root))))
                 (_ <- (notify-subscribers subscribers (ContextFoundEvent (%erase-req-ctx traversed-req))))
                 (matched-view <- (%select-matching-view (.mrs-views router) traversed-req))
                 ((apply-view-derivers router matched-view) traversed-req))))
           (pipeline-handler (%build-router-tween-chain router main-handler)))
      (eff:eff-ensuring
       (do
         (req1 <- (eff:eff-sync (fn () (%bind-router-services router req))))
         (_ <- (notify-subscribers subscribers (NewRequestEvent (%erase-req-ctx req1))))
         (resp0 <- (pipeline-handler req1))
         (resp1 <- (eff:eff-sync (fn () (run-response-callbacks req1 resp0))))
         (_ <- (notify-subscribers subscribers (NewResponseEvent (%erase-req-ctx req1) resp1)))
         (resp2 <- (eff:eff-sync (fn () (run-response-callbacks req1 resp1))))
         (eff:eff-succeed resp2))
       (%run-finished-callbacks-eff req)))))

(eff:def-record %ProbeSignalJson (:derive (:eq :json) :accessors cl:nil)
  (:name     :string)
  (:required :bool)
  (:state    :string))

(eff:def-record %ProbeResponseJson (:derive (:eq :json) :accessors cl:nil)
  (:service           :string)
  (:role              :string)
  (:status            :string)
  (:accepting-traffic :bool)
  (:degraded          :bool)
  (:signals           (:list %ProbeSignalJson)))

(coalton-toplevel

  (declare router->ring-handler
           ((MerRouterState :r :ctx) * (Void -> :ctx)
            -> (ring:RingRequest -> (eff:Effect :r ring:RingError (ring:RingResponse :r)))))
  (define (router->ring-handler router make-ctx)
    "Lift a compiled Pyramid `MerRouterState` into a standard Ring Spec 1.5.1 `RingHandler`."
    (fn (ring-req)
      (eff:eff-map-error mer-error->ring-error
                         (dispatch-mer-request router (request-from-ring ring-req (make-ctx))))))

  ;; Built-In Availability Probes, Prometheus Metrics, & WebSocket Handlers ----

  (declare make-probes-liveness-handler (String -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv)))))
  (define (make-probes-liveness-handler service-name)
    "Built-in MER liveness probe returning structured JSON via Rust `JsonWriter`."
    (fn (req)
      (let ((signals (make-list (%ProbeSignalJson "request-loop" True "available"))))
        (render-json-payload-now req
          (%ProbeResponseJson service-name "liveness" "ok" True False signals)))))

  (declare make-probes-readiness-handler
           (String * String * (Optional ((MerRequest :ctx) -> (eff:Effect MerEnv MerError Boolean)))
            -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv)))))
  (define (make-probes-readiness-handler service-name signal-name check-opt)
    "Built-in MER readiness probe running optional `check-opt` and returning HTTP 200 or 503 JSON."
    (fn (req)
      (do
        (ok? <- (match check-opt
                  ((None) (eff:eff-succeed True))
                  ((Some check-fn)
                   (eff:eff-catch-all (check-fn req) (fn (_) (eff:eff-succeed False))))))
        (let signals =
          (match check-opt
            ((None) (make-list (%ProbeSignalJson "request-loop" True "available")))
            ((Some _)
             (make-list (%ProbeSignalJson "request-loop" True "available")
                        (%ProbeSignalJson signal-name True (if ok? "available" "unavailable"))))))
        (resp <- (render-json-payload-now req
                   (%ProbeResponseJson service-name "readiness"
                                       (if ok? "ok" "unavailable")
                                       ok? (not ok?) signals)))
        (eff:eff-succeed (if ok? resp (ring:response-with-status resp 503))))))

  (declare make-metrics-scrape-handler (Void -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv)))))
  (define (make-metrics-scrape-handler)
    "Built-in MER Prometheus `/metrics` scrape handler backed by Rust `web:web-prometheus-scrape`."
    (fn (_req)
      (do
        (body <- (eff:eff-map-error
                  (fn (e) (status-code->mer-error (web:web-error->status e) (web:web-error-message e)))
                  (web:web-prometheus-scrape)))
        (eff:eff-succeed (%ring-ct-response 200 "text/plain; version=0.0.4; charset=utf-8" body)))))

  (declare make-mer-ws-view-handler
           ((List srv:HeaderPair)
            * (Optional (U64 -> (eff:Effect MerEnv MerError Unit)))
            * (Optional (U64 * String -> (eff:Effect MerEnv MerError Unit)))
            * (Optional (U64 -> (eff:Effect MerEnv MerError Unit)))
            -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv)))))
  (define (make-mer-ws-view-handler hdrs on-conn-opt on-msg-opt on-cls-opt)
    "Compile declarative `(:websocket ...)` callbacks into a standard Ring SPEC §3 `BodyWebSocket` response."
    (let* ((ring-open (map (fn (f) (fn (sock) (eff:eff-map-error mer-error->ring-error (f (ring:ws-conn-id sock))))) on-conn-opt))
           (ring-msg  (map (fn (f) (fn (sock txt) (eff:eff-map-error mer-error->ring-error (f (ring:ws-conn-id sock) txt)))) on-msg-opt))
           (ring-cls  (map (fn (f) (fn (sock _code _reason) (eff:eff-map-error mer-error->ring-error (f (ring:ws-conn-id sock))))) on-cls-opt))
           (listener  (ring::%make-ws-listener ring-open ring-msg None None None None ring-cls)))
      (fn (_req)
        (eff:eff-succeed
         (ring:%build-ring-response
          101 hdrs (ring:BodyWebSocket (ring:make-ws-upgrade-spec listener None)) None Nil)))))

  (declare %dispatch-and-commit-live-request
           ((MerRouterState MerEnv :ctx) * U64 * (MerRequest :ctx)
            -> (eff:Effect MerEnv srv:ServerError
                           (Optional (Tuple (ring:WsListener MerEnv) (Optional String))))))
  (define (%dispatch-and-commit-live-request router req-id req)
    "Execute full Pyramid dispatch for a live/synthetic HTTP or WebSocket request and commit via `ring:commit-ring-response`."
    (eff:eff-flat-map
     (eff:eff-catch-all
      (dispatch-mer-request router req)
      (fn (err) (eff:eff-succeed (mer-error->response err))))
     (fn (resp) (ring:commit-ring-response req-id resp)))))
