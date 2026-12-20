;;;; cl/mer/cms-mount.lisp
;;;;
;;;; Live MER HTTP route handlers and startup resource bootstrap for
;;;; `(:includes (:module cms:mer-extension :prefix "/admin/cms" :extension ... :store ...))`.
;;;;
;;;; Preserves 100% of `identity_rs` live DB TOCTOU RBAC (`<prefix>:{view,create,edit,delete}`),
;;;; method+URI-bound `ProtectedRequestGrant` CSRF tokens, populated Tier-1/Tier-2
;;;; `crates/effect_cms` rendering (including Datastar SSE live search/pagination and
;;;; rehydrated 422 validation forms), and `<sitemapindex>` XML generation — ZERO hardcoded
;;;; HTML strings and ZERO string-concatenated JSON.

(in-package #:mer)

(coalton-toplevel

  ;; Error mapping & live `identity_rs` per-resource RBAC ----------------------

  (declare %cms-err->mer-err (cms:CmsError -> MerError))
  (define (%cms-err->mer-err err)
    (match err
      ((cms:CmsNotFound m)          (HttpNotFound m))
      ((cms:CmsInvalidArg m)        (HttpBadRequest m))
      ((cms:CmsInvalidConfig m)     (HttpUnprocessableEntity m))
      ((cms:CmsUnauthorized m)      (HttpUnauthorized m))
      ((cms:CmsForbidden m)         (HttpForbidden m))
      ((cms:CmsConflict m)          (HttpConflict m))
      ((cms:CmsSubsystemDisabled m) (HttpServiceUnavailable m))
      (_                            (HttpInternalServerError (cms:cms-error-message err)))))

  (define (%lift-cms eff)
    (eff:eff-map-error %cms-err->mer-err eff))

  (declare %cms-require-permission
           ((eff:HasIdentity :r)
            => (MerRequest :ctx) * String -> (eff:Effect :r MerError Unit)))
  (define (%cms-require-permission req permission)
    "Fail-closed live DB TOCTOU permission check (`effect_identity_role_claims`) for a dynamic CMS `{kind}` route."
    (do
      (auth-opt <- (%authenticate-request-optional req))
      (match auth-opt
        ((None) (eff:eff-fail (HttpUnauthorized (eff:cat "CMS route requires authentication for " permission))))
        ((Some ctx)
         (do
           (db-res <- (id:identity-authorize-live-permission
                       (id:auth-ctx-user-id ctx) permission (id:auth-ctx-policy-revision ctx)))
           (match db-res
             ((Ok _rev)                       (eff:eff-unit))
             ((Err (id:IdentityConflict m))   (eff:eff-fail (HttpConflict m)))
             ((Err (id:IdentityUnauthorized m)) (eff:eff-fail (HttpUnauthorized m)))
             ((Err (id:IdentityForbidden m))  (eff:eff-fail (HttpForbidden m)))
             ((Err other)                     (eff:eff-fail (%identity-error->mer-error other)))))))))

  (define (%cms-try-csrf req method uri)
    (eff:eff-catch-all
     (get-csrf-token req method uri)
     (fn (err)
       (match err
         ((HttpUnauthorized _) (eff:eff-succeed ""))
         (_                    (eff:eff-fail err))))))

  (define (%cms-lookup-spec ext req)
    (match (request-match-param req "kind")
      ((None) (eff:eff-fail (HttpNotFound "CMS route missing resource kind")))
      ((Some kind)
       (match (cms:cms-extension-resource ext kind)
         ((None)      (eff:eff-fail (HttpNotFound (eff:cat "Unknown CMS resource kind: " kind))))
         ((Some spec) (eff:eff-succeed spec))))))

  (define (%cms-parse-page-u32 raw-opt)
    (match raw-opt
      ((None) (the U32 1))
      ((Some s)
       (lisp (-> U32) (s)
         (cl:let ((n (cl:ignore-errors (cl:parse-integer s :junk-allowed cl:nil))))
           (cl:if (cl:and (cl:integerp n) (cl:> n 0)) n 1))))))

  (define (%cms-request-locale req)
    (let ((loc (request-locale-name req)))
      (if (eff:str-empty? loc) "en-US" loc)))

  (define (%cms-origin-from-request req)
    (match (req-header req "host")
      ((Some h)
       (if (eff:str-empty? h)
           "https://localhost"
           (if (lisp (-> Boolean) (h)
                 (cl:or (cl:and (cl:>= (cl:length h) 7) (cl:string-equal (cl:subseq h 0 7) "http://"))
                        (cl:and (cl:>= (cl:length h) 8) (cl:string-equal (cl:subseq h 0 8) "https://"))))
               h
               (eff:cat "https://" h))))
      ((None) "https://localhost")))

  (define (%cms-response-with-ct status content-type body-str)
    (MerResponse status content-type Nil (eff:octets-from-string body-str) 0))

  ;; 1. Dashboard (`GET <prefix>`) ---------------------------------------------

  (define (%cms-dashboard-section-for-resource ext store loc spec)
    (let ((kind   (cms:cms-resource-kind spec))
          (plural (cms:cms-resource-plural-label spec))
          (pfx    (cms:cms-extension-route-prefix ext))
          (ps     (cms:cms-resource-default-page-size spec)))
      (do
        (q   <- (%lift-cms (eff:eff-from-result (cms:list-query :kind kind :locale loc :page 1 :page-size ps :search ""))))
        (res <- (%lift-cms ((cms:cms-store-handlers-list store) q)))
        (let list-href = (eff:cat pfx "/" kind))
        (let new-href  = (eff:cat list-href "/new"))
        (let total-str = (lisp (-> String) (res)
                           (cl:princ-to-string (cms:cms-list-result-total-count res))))
        (eff:eff-succeed
         (cms:data
          :key kind
          :title plural
          :metrics ((:key "total" :label plural :value total-str))
          :actions ((:label (eff:cat "View " plural) :href list-href :location "section")
                    (:label (eff:cat "New " (cms:cms-resource-singular-label spec)) :href new-href :location "section")))))))

  (define (%cms-collect-dashboard-sections ext store loc specs)
    (match specs
      ((Nil) (eff:eff-succeed Nil))
      ((Cons spec rest)
       (do
         (sec  <- (%cms-dashboard-section-for-resource ext store loc spec))
         (more <- (%cms-collect-dashboard-sections ext store loc rest))
         (eff:eff-succeed (Cons sec more))))))

  (declare make-cms-dashboard-handler
           (cms:CmsExtensionSpec * (cms:CmsStoreHandlers MerEnv)
            -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError MerResponse))))
  (define (make-cms-dashboard-handler ext store)
    (fn (req)
      (let ((loc (the String (%cms-request-locale req)))
            (pfx (cms:cms-extension-route-prefix ext)))
        (do
          (csrf <- (%cms-try-csrf req "POST" pfx))
          (secs <- (%cms-collect-dashboard-sections ext store loc (cms:cms-extension-resources ext)))
          (let payload =
            (cms:data
             :title "CMS Dashboard"
             :locale loc
             :base-path pfx
             :csrf-token csrf
             :csrf-field-name "csrf_token"
             :sections secs))
          (html-str <- (%lift-cms (cms:cms-render-dashboard-page "dashboard" payload)))
          (eff:eff-succeed (response-html 200 html-str))))))

  ;; 2. Public Sitemap Index (`GET <prefix>/sitemap.xml`) ----------------------

  (declare make-cms-sitemap-handler
           (cms:CmsExtensionSpec -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError MerResponse))))
  (define (make-cms-sitemap-handler ext)
    (fn (req)
      (let* ((origin (the String (%cms-origin-from-request req)))
             (cnt    (eff:list-count (cms:cms-extension-resources ext)))
             (cap    (if (> cnt 0) cnt 1)))
        (do
          (xml <- (%lift-cms (cms:cms-build-sitemap-index-xml origin cap)))
          (eff:eff-succeed (%cms-response-with-ct 200 "application/xml; charset=utf-8" xml))))))

  ;; 3. Resource List + Datastar Live Search SSE (`GET <prefix>/{kind}`) -------

  (declare make-cms-list-handler
           (cms:CmsExtensionSpec * (cms:CmsStoreHandlers MerEnv)
            -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError MerResponse))))
  (define (make-cms-list-handler ext store)
    (fn (req)
      (do
        (spec <- (%cms-lookup-spec ext req))
        (let kind     = (cms:cms-resource-kind spec))
        (let perm     = (eff:cat (cms:cms-resource-permission-prefix spec) ":view"))
        (_            <- (%cms-require-permission req perm))
        (let loc      = (%cms-request-locale req))
        (let pfx      = (cms:cms-extension-route-prefix ext))
        (let q-str    = (eff:opt-or "" (request-query-param req "q")))
        (let page-num = (%cms-parse-page-u32 (request-query-param req "page")))
        (let page-sz  = (cms:cms-resource-default-page-size spec))
        (q            <- (%lift-cms (eff:eff-from-result
                                     (cms:list-query :kind kind :locale loc
                                                     :page page-num :page-size page-sz :search q-str))))
        (res          <- (%lift-cms ((cms:cms-store-handlers-list store) q)))
        (csrf         <- (%cms-try-csrf req "POST" (eff:cat pfx "/" kind)))
        (let payload  =
          (cms:data
           :locale loc
           :base-path pfx
           :csrf-token csrf
           :csrf-field-name "csrf_token"
           :manage-view True
           :search q-str
           :page page-num
           :page-size page-sz
           :total-count (cms:cms-list-result-total-count res)
           :items (cms:cms-list-result-items res)))
        (html-str     <- (%lift-cms (cms:cms-render-list-page kind payload)))
        (match (request-query-param req "patch")
          ((Some mode)
           (if (or (== mode "replace") (== mode "append"))
               (do
                 (sse <- (%lift-cms (cms:cms-render-search-sse
                                     (eff:cat "#cms-list-" kind) html-str "cmsListUrl"
                                     (request-path req) (== mode "replace"))))
                 (eff:eff-succeed (%cms-response-with-ct 200 "text/event-stream; charset=utf-8" sse)))
               (eff:eff-succeed (response-html 200 html-str))))
          ((None)
           (eff:eff-succeed (response-html 200 html-str)))))))

  ;; 4. New Form (`GET <prefix>/{kind}/new`) -----------------------------------

  (declare make-cms-new-form-handler
           (cms:CmsExtensionSpec -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError MerResponse))))
  (define (make-cms-new-form-handler ext)
    (fn (req)
      (do
        (spec <- (%cms-lookup-spec ext req))
        (let kind   = (cms:cms-resource-kind spec))
        (let perm   = (eff:cat (cms:cms-resource-permission-prefix spec) ":create"))
        (_          <- (%cms-require-permission req perm))
        (let loc    = (%cms-request-locale req))
        (let pfx    = (cms:cms-extension-route-prefix ext))
        (let action = (eff:cat pfx "/" kind))
        (csrf       <- (%cms-try-csrf req "POST" action))
        (let payload =
          (cms:data
           :mode "new"
           :locale loc
           :base-path pfx
           :action-href action
           :cancel-href action
           :csrf-token csrf
           :csrf-field-name "csrf_token"))
        (html-str   <- (%lift-cms (cms:cms-render-form-page kind payload)))
        (eff:eff-succeed (response-html 200 html-str)))))

  ;; 5. Create (`POST <prefix>/{kind}`) ----------------------------------------

  (define (%cms-render-rehydrated-form-422 req ext spec mode record-id action-href err-msg)
    (let ((kind (cms:cms-resource-kind spec))
          (loc  (%cms-request-locale req))
          (pfx  (cms:cms-extension-route-prefix ext)))
      (do
        (vals <- (eff:eff-catch-all (request-body-params req) (fn (_) (eff:eff-succeed (eff:params-empty)))))
        (csrf <- (%cms-try-csrf req "POST" action-href))
        (let payload =
          (cms:data
           :mode mode
           :record-id record-id
           :locale loc
           :base-path pfx
           :action-href action-href
           :cancel-href (eff:cat pfx "/" kind)
           :csrf-token csrf
           :csrf-field-name "csrf_token"
           :values vals
           :status-message err-msg
           :issues ((:code "invalid_request" :field "" :message err-msg))))
        (html-str <- (%lift-cms (cms:cms-render-form-page kind payload)))
        (eff:eff-succeed (response-html 422 html-str)))))

  (declare make-cms-create-handler
           (cms:CmsExtensionSpec * (cms:CmsStoreHandlers MerEnv)
            -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError MerResponse))))
  (define (make-cms-create-handler ext store)
    (fn (req)
      (do
        (spec <- (%cms-lookup-spec ext req))
        (let kind   = (cms:cms-resource-kind spec))
        (let perm   = (eff:cat (cms:cms-resource-permission-prefix spec) ":create"))
        (_          <- (%cms-require-permission req perm))
        (let loc    = (%cms-request-locale req))
        (let pfx    = (cms:cms-extension-route-prefix ext))
        (let action = (eff:cat pfx "/" kind))
        (cmd        <- (%lift-cms (eff:eff-from-result
                                   (cms:make-cms-command-input kind "create" None loc (req-body req)))))
        (eff:eff-catch-all
         (do
           (res <- (%lift-cms ((cms:cms-store-handlers-command store) cmd)))
           (let redir = (cms:cms-command-result-redirect-path res))
           (eff:eff-succeed (response-redirect 303 (if (eff:str-empty? redir) action redir))))
         (fn (err)
           (match err
             ((HttpBadRequest m)          (%cms-render-rehydrated-form-422 req ext spec "new" "" action m))
             ((HttpUnprocessableEntity m) (%cms-render-rehydrated-form-422 req ext spec "new" "" action m))
             (_                           (eff:eff-fail err))))))))

  ;; 6. Detail (`GET <prefix>/{kind}/{id}`) ------------------------------------

  (declare make-cms-detail-handler
           (cms:CmsExtensionSpec * (cms:CmsStoreHandlers MerEnv)
            -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError MerResponse))))
  (define (make-cms-detail-handler ext store)
    (fn (req)
      (do
        (spec <- (%cms-lookup-spec ext req))
        (let kind = (cms:cms-resource-kind spec))
        (let perm = (eff:cat (cms:cms-resource-permission-prefix spec) ":view"))
        (_        <- (%cms-require-permission req perm))
        (rid      <- (eff:eff-from-optional (fn () (HttpNotFound "CMS detail route missing id"))
                                            (request-match-param req "id")))
        (let loc  = (%cms-request-locale req))
        (let pfx  = (cms:cms-extension-route-prefix ext))
        (q        <- (%lift-cms (eff:eff-from-result (cms:make-cms-detail-query kind rid loc))))
        (detail   <- (%lift-cms ((cms:cms-store-handlers-detail store) q)))
        (csrf     <- (%cms-try-csrf req "POST" (eff:cat pfx "/" kind "/" rid "/delete")))
        (let payload =
          (cms:data
           :id (cms:cms-detail-result-id detail)
           :title (cms:cms-detail-result-title detail)
           :slug (cms:cms-detail-result-slug detail)
           :status (cms:cms-detail-result-status detail)
           :fields (cms:cms-detail-result-fields detail)
           :locale loc
           :base-path pfx
           :csrf-token csrf
           :csrf-field-name "csrf_token"
           :manage-view True))
        (html-str <- (%lift-cms (cms:cms-render-detail-page kind payload)))
        (eff:eff-succeed (response-html 200 html-str)))))

  ;; 7. Edit Form (`GET <prefix>/{kind}/{id}/edit`) ----------------------------

  (define (%detail-fields->json-object detail)
    (eff:JsonObject
     (Cons (Tuple "title"  (eff:JsonString (cms:cms-detail-result-title detail)))
           (Cons (Tuple "slug"   (eff:JsonString (cms:cms-detail-result-slug detail)))
                 (Cons (Tuple "status" (eff:JsonString (cms:cms-detail-result-status detail)))
                       (map (fn (f) (Tuple (cms:cms-detail-field-key f)
                                           (eff:JsonString (cms:cms-detail-field-value f))))
                            (cms:cms-detail-result-fields detail)))))))

  (declare make-cms-edit-form-handler
           (cms:CmsExtensionSpec * (cms:CmsStoreHandlers MerEnv)
            -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError MerResponse))))
  (define (make-cms-edit-form-handler ext store)
    (fn (req)
      (do
        (spec <- (%cms-lookup-spec ext req))
        (let kind   = (cms:cms-resource-kind spec))
        (let perm   = (eff:cat (cms:cms-resource-permission-prefix spec) ":edit"))
        (_          <- (%cms-require-permission req perm))
        (rid        <- (eff:eff-from-optional (fn () (HttpNotFound "CMS edit route missing id"))
                                              (request-match-param req "id")))
        (let loc    = (%cms-request-locale req))
        (let pfx    = (cms:cms-extension-route-prefix ext))
        (let action = (eff:cat pfx "/" kind "/" rid))
        (q          <- (%lift-cms (eff:eff-from-result (cms:make-cms-detail-query kind rid loc))))
        (detail     <- (%lift-cms ((cms:cms-store-handlers-detail store) q)))
        (csrf       <- (%cms-try-csrf req "POST" action))
        (let payload =
          (cms:data
           :mode "edit"
           :record-id rid
           :locale loc
           :base-path pfx
           :action-href action
           :cancel-href action
           :csrf-token csrf
           :csrf-field-name "csrf_token"
           :values (%detail-fields->json-object detail)))
        (html-str   <- (%lift-cms (cms:cms-render-form-page kind payload)))
        (eff:eff-succeed (response-html 200 html-str)))))

  ;; 8. Update (`POST <prefix>/{kind}/{id}`) -----------------------------------

  (declare make-cms-update-handler
           (cms:CmsExtensionSpec * (cms:CmsStoreHandlers MerEnv)
            -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError MerResponse))))
  (define (make-cms-update-handler ext store)
    (fn (req)
      (do
        (spec <- (%cms-lookup-spec ext req))
        (let kind   = (cms:cms-resource-kind spec))
        (let perm   = (eff:cat (cms:cms-resource-permission-prefix spec) ":edit"))
        (_          <- (%cms-require-permission req perm))
        (rid        <- (eff:eff-from-optional (fn () (HttpNotFound "CMS update route missing id"))
                                              (request-match-param req "id")))
        (let loc    = (%cms-request-locale req))
        (let pfx    = (cms:cms-extension-route-prefix ext))
        (let action = (eff:cat pfx "/" kind "/" rid))
        (cmd        <- (%lift-cms (eff:eff-from-result
                                   (cms:make-cms-command-input kind "update" (Some rid) loc (req-body req)))))
        (eff:eff-catch-all
         (do
           (res <- (%lift-cms ((cms:cms-store-handlers-command store) cmd)))
           (let redir = (cms:cms-command-result-redirect-path res))
           (eff:eff-succeed (response-redirect 303 (if (eff:str-empty? redir) action redir))))
         (fn (err)
           (match err
             ((HttpBadRequest m)          (%cms-render-rehydrated-form-422 req ext spec "edit" rid action m))
             ((HttpUnprocessableEntity m) (%cms-render-rehydrated-form-422 req ext spec "edit" rid action m))
             (_                           (eff:eff-fail err))))))))

  ;; 9. Delete (`POST <prefix>/{kind}/{id}/delete`) ----------------------------

  (declare make-cms-delete-handler
           (cms:CmsExtensionSpec * (cms:CmsStoreHandlers MerEnv)
            -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError MerResponse))))
  (define (make-cms-delete-handler ext store)
    (fn (req)
      (do
        (spec <- (%cms-lookup-spec ext req))
        (let kind = (cms:cms-resource-kind spec))
        (let perm = (eff:cat (cms:cms-resource-permission-prefix spec) ":delete"))
        (_        <- (%cms-require-permission req perm))
        (rid      <- (eff:eff-from-optional (fn () (HttpNotFound "CMS delete route missing id"))
                                            (request-match-param req "id")))
        (let loc  = (%cms-request-locale req))
        (let pfx  = (cms:cms-extension-route-prefix ext))
        (cmd      <- (%lift-cms (eff:eff-from-result
                                 (cms:make-cms-command-input kind "delete" (Some rid) loc (req-body req)))))
        (res      <- (%lift-cms ((cms:cms-store-handlers-command store) cmd)))
        (let redir = (cms:cms-command-result-redirect-path res))
        (eff:eff-succeed (response-redirect 303 (if (eff:str-empty? redir) (eff:cat pfx "/" kind) redir))))))

  ;; Startup helper registering all resources in `CmsExtensionSpec` ------------

  (define (%register-cms-ext-resources specs)
    (match specs
      ((Nil) (eff:eff-unit))
      ((Cons spec rest)
       (do
         (_ <- (cms:cms-register-resource spec))
         (%register-cms-ext-resources rest)))))

  (declare %bootstrap-cms-ext-sync (eff:RuntimeHandle * cms:CmsExtensionSpec -> (eff:Effect MerEnv cms:CmsError Unit)))
  (define (%bootstrap-cms-ext-sync _rt-h ext)
    (%register-cms-ext-resources (cms:cms-extension-resources ext))))
