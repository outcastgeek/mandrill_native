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

(html:def-html %cms-default-doc ((locale :string) (nonce :string) (title :string) (body-html :string))
  "Default HTML5 document shell wrapping `effect_cms` pages when `:layout` is omitted."
  (:doctype)
  (:html :lang locale
    (:head
      (:meta :charset "utf-8")
      (:meta :name "viewport" :content "width=device-width, initial-scale=1")
      (html:ui-sdk-csp-meta :nonce nonce)
      (:title title))
    (:body :data-cms-page "admin"
      (:main :data-cms-part "layout-main"
        (cms:cms-body body-html)))))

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

  (define (%cms-csrf-field-name req)
    (csrf-param-name (request-csrf-options req)))

  (declare %cms-origin-from-request ((MerRequest :ctx) -> String))
  (define (%cms-origin-from-request req)
    (let ((scheme (match (ring:req-scheme (.ring-req req))
                    ((ring:SchemeHttps) "https")
                    (_                  "http"))))
      (match (req-header req "host")
        ((Some h)
         (if (eff:str-empty? h)
             (eff:cat scheme "://localhost")
             (if (lisp (-> Boolean) (h)
                   (cl:or (cl:and (cl:>= (cl:length h) 7) (cl:string-equal (cl:subseq h 0 7) "http://"))
                          (cl:and (cl:>= (cl:length h) 8) (cl:string-equal (cl:subseq h 0 8) "https://"))))
                 h
                 (eff:cat scheme "://" h))))
        ((None) (eff:cat scheme "://localhost")))))

  (define (%cms-response-with-ct status content-type body-str)
    (%ring-ct-response status content-type body-str))

  (define (%cms-html-response status html-str)
    (%ring-ct-response status "text/html; charset=utf-8" html-str))

  (define (%cms-html-error->mer-error err)
    (status-code->mer-error (html:html-error->status err) (html:html-error-message err)))

  (declare %cms-wrap-page
           ((Optional ((MerRequest :ctx) * U16 * String * String -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv))))
            * (MerRequest :ctx) * U16 * String * String
            -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv))))
  (define (%cms-wrap-page layout-opt req status title body-html)
    (match layout-opt
      ((Some layout-fn) (layout-fn req status title body-html))
      ((None)
       (let ((loc   (%cms-request-locale req))
             (nonce (request-csp-nonce req)))
         (eff:eff-map
          (fn (doc-html) (%cms-html-response status doc-html))
          (eff:eff-map-error
           %cms-html-error->mer-error
           (html:render-html-to-string (%cms-default-doc loc nonce title body-html))))))))

  (define (%cms-redirect-303 location)
    (ring:redirect location))

  (define (%cms-active-filters-from-req req filter-specs)
    (match filter-specs
      ((Nil) Nil)
      ((Cons (Tuple fkey fparam) rest)
       (let ((more (%cms-active-filters-from-req req rest)))
         (match (request-query-param req fparam)
           ((Some raw)
            (let ((trimmed (eff:str-trim raw)))
              (if (eff:str-empty? trimmed)
                  more
                  (Cons (Tuple fkey trimmed) more))))
           ((None) more))))))

  (define (%cms-active-filters->json pairs)
    (eff:JsonObject (map (fn (p) (Tuple (fst p) (eff:JsonString (snd p)))) pairs)))

  (define (%cms-enrich-list-items req pfx kind items)
    (match items
      ((Nil) (eff:eff-succeed Nil))
      ((Cons row rest)
       (let* ((rid        (cms:cms-list-row-id row))
              (delete-uri (eff:cat pfx "/" kind "/" rid "/delete")))
         (do
           (del-csrf <- (%cms-try-csrf req "POST" delete-uri))
           (more     <- (%cms-enrich-list-items req pfx kind rest))
           (let item-json =
             (eff:JsonObject
              (make-list
               (Tuple "id"                (eff:JsonString rid))
               (Tuple "title"             (eff:JsonString (cms:cms-list-row-title row)))
               (Tuple "slug"              (eff:JsonString (cms:cms-list-row-slug row)))
               (Tuple "summary"           (eff:JsonString (cms:cms-list-row-summary row)))
               (Tuple "status"            (eff:JsonString (cms:cms-list-row-status row)))
               (Tuple "updated_at"        (eff:JsonString (cms:cms-list-row-updated-at row)))
               (Tuple "delete_csrf_token" (eff:JsonString del-csrf)))))
           (eff:eff-succeed (Cons item-json more)))))))

  (define (%cms-search-param req)
    (match (request-query-param req "search")
      ((Some s) (eff:str-trim s))
      ((None)   (eff:str-trim (eff:opt-or "" (request-query-param req "q"))))))

  ;; 1. Dashboard (`GET <prefix>`) ---------------------------------------------

  (define (%cms-dashboard-section-for-resource ext store loc search-q spec)
    (let ((kind   (cms:cms-resource-kind spec))
          (plural (cms:cms-resource-plural-label spec))
          (pfx    (cms:cms-extension-route-prefix ext))
          (ps     (cms:cms-resource-default-page-size spec)))
      (do
        (q   <- (%lift-cms (eff:eff-from-result (cms:list-query :kind kind :locale loc :page 1 :page-size ps :search search-q))))
        (res <- (%lift-cms ((cms:cms-store-handlers-list store) q)))
        (let list-href = (eff:cat pfx "/" kind))
        (let new-href  = (eff:cat list-href "/new"))
        (let total-str = (lisp (-> String) (res)
                           (cl:princ-to-string (cms:cms-list-result-total-count res))))
        (let item-objs =
          (if (eff:str-empty? search-q)
              Nil
              (map (fn (row)
                     (let ((rid (cms:cms-list-row-id row)))
                       (eff:JsonObject
                        (make-list
                         (Tuple "id"          (eff:JsonString rid))
                         (Tuple "title"       (eff:JsonString (cms:cms-list-row-title row)))
                         (Tuple "summary"     (eff:JsonString (cms:cms-list-row-summary row)))
                         (Tuple "detail_href" (eff:JsonString (eff:cat list-href "/" rid)))
                         (Tuple "status"      (eff:JsonString (cms:cms-list-row-status row)))))))
                   (cms:cms-list-result-items res))))
        (eff:eff-succeed
         (cms:data
          :key kind
          :title plural
          :metrics ((:key "total" :label plural :value total-str))
          :items (eff:JsonArray item-objs)
          :actions ((:label (eff:cat "View " plural) :href list-href :location "section")
                    (:label (eff:cat "New " (cms:cms-resource-singular-label spec)) :href new-href :location "section")))))))

  (define (%cms-collect-dashboard-sections ext store loc search-q specs)
    (match specs
      ((Nil) (eff:eff-succeed Nil))
      ((Cons spec rest)
       (do
         (sec  <- (%cms-dashboard-section-for-resource ext store loc search-q spec))
         (more <- (%cms-collect-dashboard-sections ext store loc search-q rest))
         (eff:eff-succeed (Cons sec more))))))

  (declare make-cms-dashboard-handler
           (cms:CmsExtensionSpec * (cms:CmsStoreHandlers MerEnv)
            * (Optional ((MerRequest :ctx) * U16 * String * String -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv))))
            -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv)))))
  (define (make-cms-dashboard-handler ext store layout-opt)
    (fn (req)
      (let ((loc      (the String (%cms-request-locale req)))
            (pfx      (cms:cms-extension-route-prefix ext))
            (search-q (%cms-search-param req)))
        (do
          (csrf <- (%cms-try-csrf req "POST" pfx))
          (secs <- (%cms-collect-dashboard-sections ext store loc search-q (cms:cms-extension-resources ext)))
          (let payload =
            (cms:data
             :title "CMS Dashboard"
             :locale loc
             :base-path pfx
             :search-query search-q
             :csrf-token csrf
             :csrf-field-name (%cms-csrf-field-name req)
             :sections secs))
          (html-str <- (%lift-cms (cms:cms-render-dashboard-page "dashboard" payload)))
          (%cms-wrap-page layout-opt req 200 "CMS Dashboard" html-str)))))

  ;; 2. Public Sitemap Index (`GET <prefix>/sitemap.xml`) ----------------------

  (declare make-cms-sitemap-handler
           (cms:CmsExtensionSpec -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv)))))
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
            * (Optional ((MerRequest :ctx) * U16 * String * String -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv))))
            -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv)))))
  (define (make-cms-list-handler ext store layout-opt)
    (fn (req)
      (do
        (spec <- (%cms-lookup-spec ext req))
        (let kind     = (cms:cms-resource-kind spec))
        (let plural   = (cms:cms-resource-plural-label spec))
        (let perm     = (eff:cat (cms:cms-resource-permission-prefix spec) ":view"))
        (_            <- (%cms-require-permission req perm))
        (let loc      = (%cms-request-locale req))
        (let pfx      = (cms:cms-extension-route-prefix ext))
        (let q-str    = (%cms-search-param req))
        (let page-num = (%cms-parse-page-u32 (request-query-param req "page")))
        (let page-sz  = (cms:cms-resource-default-page-size spec))
        (let filters  = (%cms-active-filters-from-req req (cms:cms-resource-filter-specs spec)))
        (q            <- (%lift-cms (eff:eff-from-result
                                     (cms:list-query :kind kind :locale loc
                                                     :page page-num :page-size page-sz
                                                     :search q-str :filters filters))))
        (res          <- (%lift-cms ((cms:cms-store-handlers-list store) q)))
        (csrf         <- (%cms-try-csrf req "POST" (eff:cat pfx "/" kind)))
        (item-objs    <- (%cms-enrich-list-items req pfx kind (cms:cms-list-result-items res)))
        (let payload  =
          (cms:data
           :locale loc
           :base-path pfx
           :csrf-token csrf
           :csrf-field-name (%cms-csrf-field-name req)
           :manage-view True
           :search q-str
           :active-filters (%cms-active-filters->json filters)
           :page page-num
           :page-size page-sz
           :total-count (cms:cms-list-result-total-count res)
           :items (eff:JsonArray item-objs)))
        (html-str     <- (%lift-cms (cms:cms-render-list-page kind payload)))
        (match (request-query-param req "patch")
          ((Some mode)
           (if (or (== mode "replace") (== mode "append"))
               (do
                 (sse <- (%lift-cms (cms:cms-render-search-sse
                                     (eff:cat "#cms-list-" kind) html-str "cmsListUrl"
                                     (request-path req) (== mode "replace"))))
                 (eff:eff-succeed (%cms-response-with-ct 200 "text/event-stream; charset=utf-8" sse)))
               (%cms-wrap-page layout-opt req 200 plural html-str)))
          ((None)
           (%cms-wrap-page layout-opt req 200 plural html-str))))))

  ;; 4. New Form (`GET <prefix>/{kind}/new`) -----------------------------------

  (declare make-cms-new-form-handler
           (cms:CmsExtensionSpec
            * (Optional ((MerRequest :ctx) * U16 * String * String -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv))))
            -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv)))))
  (define (make-cms-new-form-handler ext layout-opt)
    (fn (req)
      (do
        (spec <- (%cms-lookup-spec ext req))
        (let kind   = (cms:cms-resource-kind spec))
        (let title  = (eff:cat "New " (cms:cms-resource-singular-label spec)))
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
           :csrf-field-name (%cms-csrf-field-name req)))
        (html-str   <- (%lift-cms (cms:cms-render-form-page kind payload)))
        (%cms-wrap-page layout-opt req 200 title html-str))))

  ;; 5. Create (`POST <prefix>/{kind}`) ----------------------------------------

  (define (%cms-render-rehydrated-form-422 layout-opt req ext spec mode record-id action-href err-msg)
    (let ((kind  (cms:cms-resource-kind spec))
          (title (eff:cat (if (== mode "edit") "Edit " "New ") (cms:cms-resource-singular-label spec)))
          (loc   (%cms-request-locale req))
          (pfx   (cms:cms-extension-route-prefix ext)))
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
           :csrf-field-name (%cms-csrf-field-name req)
           :values vals
           :status-message err-msg
           :issues ((:code "invalid_request" :field "" :message err-msg))))
        (html-str <- (%lift-cms (cms:cms-render-form-page kind payload)))
        (%cms-wrap-page layout-opt req 422 title html-str))))

  (declare make-cms-create-handler
           (cms:CmsExtensionSpec * (cms:CmsStoreHandlers MerEnv)
            * (Optional ((MerRequest :ctx) * U16 * String * String -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv))))
            -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv)))))
  (define (make-cms-create-handler ext store layout-opt)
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
           (eff:eff-succeed (%cms-redirect-303 (if (eff:str-empty? redir) action redir))))
         (fn (err)
           (match err
             ((HttpBadRequest m)          (%cms-render-rehydrated-form-422 layout-opt req ext spec "new" "" action m))
             ((HttpUnprocessableEntity m) (%cms-render-rehydrated-form-422 layout-opt req ext spec "new" "" action m))
             (_                           (eff:eff-fail err))))))))

  ;; 6. Detail (`GET <prefix>/{kind}/{id}`) ------------------------------------

  (declare make-cms-detail-handler
           (cms:CmsExtensionSpec * (cms:CmsStoreHandlers MerEnv)
            * (Optional ((MerRequest :ctx) * U16 * String * String -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv))))
            -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv)))))
  (define (make-cms-detail-handler ext store layout-opt)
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
        (let title = (cms:cms-detail-result-title detail))
        (let payload =
          (cms:data
           :id (cms:cms-detail-result-id detail)
           :title title
           :slug (cms:cms-detail-result-slug detail)
           :status (cms:cms-detail-result-status detail)
           :fields (cms:cms-detail-result-fields detail)
           :locale loc
           :base-path pfx
           :csrf-token csrf
           :csrf-field-name (%cms-csrf-field-name req)
           :manage-view True))
        (html-str <- (%lift-cms (cms:cms-render-detail-page kind payload)))
        (%cms-wrap-page layout-opt req 200 title html-str))))

  ;; 7. Edit Form (`GET <prefix>/{kind}/{id}/edit`) ----------------------------

  (define (%dedupe-json-pairs seen pairs)
    (match pairs
      ((Nil) Nil)
      ((Cons (Tuple k v) rest)
       (if (lst:member k seen)
           (%dedupe-json-pairs seen rest)
           (Cons (Tuple k v) (%dedupe-json-pairs (Cons k seen) rest))))))

  (define (%detail-fields->json-object detail)
    (eff:JsonObject
     (%dedupe-json-pairs
      Nil
      (Cons (Tuple "title"  (eff:JsonString (cms:cms-detail-result-title detail)))
            (Cons (Tuple "slug"   (eff:JsonString (cms:cms-detail-result-slug detail)))
                  (Cons (Tuple "status" (eff:JsonString (cms:cms-detail-result-status detail)))
                        (map (fn (f) (Tuple (cms:cms-detail-field-key f)
                                            (eff:JsonString (cms:cms-detail-field-value f))))
                             (cms:cms-detail-result-fields detail))))))))

  (declare make-cms-edit-form-handler
           (cms:CmsExtensionSpec * (cms:CmsStoreHandlers MerEnv)
            * (Optional ((MerRequest :ctx) * U16 * String * String -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv))))
            -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv)))))
  (define (make-cms-edit-form-handler ext store layout-opt)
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
        (let title  = (eff:cat "Edit " (cms:cms-detail-result-title detail)))
        (let payload =
          (cms:data
           :mode "edit"
           :record-id rid
           :locale loc
           :base-path pfx
           :action-href action
           :cancel-href action
           :csrf-token csrf
           :csrf-field-name (%cms-csrf-field-name req)
           :values (%detail-fields->json-object detail)))
        (html-str   <- (%lift-cms (cms:cms-render-form-page kind payload)))
        (%cms-wrap-page layout-opt req 200 title html-str))))

  ;; 8. Update (`POST <prefix>/{kind}/{id}`) -----------------------------------

  (declare make-cms-update-handler
           (cms:CmsExtensionSpec * (cms:CmsStoreHandlers MerEnv)
            * (Optional ((MerRequest :ctx) * U16 * String * String -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv))))
            -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv)))))
  (define (make-cms-update-handler ext store layout-opt)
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
           (eff:eff-succeed (%cms-redirect-303 (if (eff:str-empty? redir) action redir))))
         (fn (err)
           (match err
             ((HttpBadRequest m)          (%cms-render-rehydrated-form-422 layout-opt req ext spec "edit" rid action m))
             ((HttpUnprocessableEntity m) (%cms-render-rehydrated-form-422 layout-opt req ext spec "edit" rid action m))
             (_                           (eff:eff-fail err))))))))

  ;; 9. Delete (`POST <prefix>/{kind}/{id}/delete`) ----------------------------

  (declare make-cms-delete-handler
           (cms:CmsExtensionSpec * (cms:CmsStoreHandlers MerEnv)
            -> ((MerRequest :ctx) -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv)))))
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
        (eff:eff-succeed (%cms-redirect-303 (if (eff:str-empty? redir) (eff:cat pfx "/" kind) redir))))))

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
    (%register-cms-ext-resources (cms:cms-extension-resources ext)))

  (declare %bootstrap-cms-translations-sync
           ((List (Tuple String (List (Tuple String String))))
            -> (eff:Effect MerEnv cms:CmsError Unit)))
  (define (%bootstrap-cms-translations-sync entries-by-locale)
    (match entries-by-locale
      ((Nil) (eff:eff-unit))
      ((Cons (Tuple locale entries) rest)
       (do
        (_ <- (cms:cms-set-translations locale entries))
        (%bootstrap-cms-translations-sync rest)))))
  
  ;; Closing coalton-toplevel
  )
