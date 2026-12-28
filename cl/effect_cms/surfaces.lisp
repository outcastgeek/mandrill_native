;;;; cl/effect_cms/surfaces.lisp
;;;;
;;;; 3-tier `maud`-free `@ui-sdk/web` surfaces, SEO/temporal/sitemap/layout Rust
;;;; bindings, reverse `CmsCapabilityCall` decoding via `ffi:cms-pending-capability-details`
;;;; (ZERO CL binary frame parsing!), and SBCL worker settlement over `EventRing`.

(in-package #:effect-cms)

;; Typed `effect-html` component for embedding attested `effect_cms` `SharedHtml`

(html:def-html cms-body ((body-html :string))
  "Embed attested `crates/effect_cms` `SharedHtml` markup inside a typed `def-html` / `def-page` / `def-layout`."
  (html:html-sink-trusted body-html))

;; Tier 3: pure View-Model structs ---------------------------------------------

(eff:def-record CmsBreadcrumbVM (:prefix cms-breadcrumb)
  (:label :string)
  (:href  :string))

(eff:def-record CmsSeoVM (:prefix cms-seo)
  (:title         :string)
  (:description   :string)
  (:canonical-url :string)
  (:robots        :string))

(eff:def-record CmsListItemVM (:prefix cms-list-item)
  (:id          :string)
  (:title       :string)
  (:slug        :string)
  (:summary     :string)
  (:detail-href :string)
  (:edit-href   :string)
  (:status      :string))

(eff:def-record CmsPaginationVM (:prefix cms-pagination)
  (:page        :u32)
  (:page-size   :u32)
  (:total-items :u64)
  (:total-pages :u64))

(eff:def-record CmsListPageVM (:prefix list-vm)
  (:kind        :string)
  (:title       :string)
  (:locale      :string)
  (:manage-view :bool :accessor list-vm-manage-view?)
  (:create-href (:opt :string))
  (:breadcrumbs (:list CmsBreadcrumbVM))
  (:items       (:list CmsListItemVM))
  (:pagination  CmsPaginationVM)
  (:seo         CmsSeoVM))

(eff:def-record CmsDetailPageVM (:prefix detail-vm)
  (:kind        :string)
  (:record-id   :string)
  (:title       :string)
  (:locale      :string)
  (:manage-view :bool :accessor detail-vm-manage-view?)
  (:edit-href   (:opt :string))
  (:back-href   :string)
  (:breadcrumbs (:list CmsBreadcrumbVM))
  (:fields      (:list CmsDetailField))
  (:seo         CmsSeoVM))

(eff:def-record CmsFormFieldVM (:prefix form-field)
  (:name       :string)
  (:label      :string)
  (:input-kind :string)
  (:value      :string)
  (:required   :bool :accessor form-field-required?)
  (:error      (:opt :string)))

(eff:def-record CmsFormPageVM (:prefix form-vm)
  (:kind            :string)
  (:mode            :string)
  (:title           :string)
  (:locale          :string)
  (:action-href     :string)
  (:cancel-href     :string)
  (:csrf-field-name :string)
  (:csrf-token      :string)
  (:breadcrumbs     (:list CmsBreadcrumbVM))
  (:fields          (:list CmsFormFieldVM)))

(eff:def-record CmsDashboardCardVM (:prefix dashboard-card)
  (:kind        :string)
  (:label       :string)
  (:count       :u64)
  (:list-href   :string)
  (:create-href (:opt :string)))

(eff:def-record CmsDashboardPageVM (:prefix dashboard-vm)
  (:title         :string)
  (:locale        :string)
  (:search-action :string)
  (:search-query  :string)
  (:cards         (:list CmsDashboardCardVM)))

(coalton-toplevel

  (declare %calc-total-pages (U64 * U32 -> U64))
  (define (%calc-total-pages total-items page-size)
    (lisp (-> U64) (total-items page-size)
      (cl:if (cl:or (cl:<= page-size 0) (cl:zerop total-items))
             0
             (cl:nth-value 0 (cl:ceiling total-items page-size)))))

  (declare %split-non-empty-lines (String -> (List String)))
  (define (%split-non-empty-lines raw)
    (lisp (-> (List String)) (raw)
      (cl:let ((acc cl:nil) (len (cl:length raw)) (start 0))
        (cl:loop :while (cl:< start len) :do
          (cl:let* ((nl (cl:position #\Newline raw :start start))
                    (end (cl:or nl len))
                    (line (cl:string-trim '(#\Return) (cl:subseq raw start end))))
            (cl:when (cl:plusp (cl:length line))
              (cl:push line acc))
            (cl:setf start (cl:if nl (cl:1+ nl) len))))
        (cl:nreverse acc))))

  (declare %join-csv ((List String) -> String))
  (define (%join-csv xs)
    (lisp (-> String) (xs) (cl:format cl:nil "~{~A~^,~}" xs)))

  (define (%model-display-str spec key fallback)
    (match (cms-resource-model-config spec)
      ((Some (eff:JsonObject pairs))
       (match (eff:find-key fst "display" pairs)
         ((Some (Tuple _ (eff:JsonObject dfields)))
          (let ((v (%json-obj-get-string key dfields)))
            (if (eff:str-blank? v) fallback v)))
         (_ fallback)))
      (_ fallback)))

  (declare cms-build-list-page-vm (CmsResourceSpec * CmsListResult * String * String * Boolean -> CmsListPageVM))
  (define (cms-build-list-page-vm spec result locale base-path manage-view)
    (let* ((kind          (cms-resource-kind spec))
           (title         (%model-display-str spec "list_title" (cms-resource-plural-label spec)))
           (dash-label    (%model-display-str spec "dashboard_title" ""))
           (resource-base (eff:cat base-path "/" kind))
           (create-href   (if manage-view (Some (eff:cat resource-base "/new")) None))
           (items         (map (fn (row)
                                 (let ((rid (cms-list-row-id row)))
                                   (CmsListItemVM rid (cms-list-row-title row) (cms-list-row-slug row)
                                                  (cms-list-row-summary row)
                                                  (eff:cat resource-base "/" rid)
                                                  (eff:cat resource-base "/" rid "/edit")
                                                  (cms-list-row-status row))))
                               (cms-list-result-items result)))
           (pagination    (CmsPaginationVM (cms-list-result-page result)
                                           (cms-list-result-page-size result)
                                           (cms-list-result-total-count result)
                                           (%calc-total-pages (cms-list-result-total-count result)
                                                              (cms-list-result-page-size result))))
           (breadcrumbs   (if (eff:str-blank? dash-label)
                              (make-list (CmsBreadcrumbVM title resource-base))
                              (make-list (CmsBreadcrumbVM dash-label base-path)
                                         (CmsBreadcrumbVM title resource-base))))
           (seo           (CmsSeoVM title "" resource-base
                                    (if manage-view "noindex,nofollow" "index,follow"))))
      (CmsListPageVM kind title locale manage-view create-href breadcrumbs items pagination seo)))

  (declare cms-build-detail-page-vm (CmsResourceSpec * CmsDetailResult * String * String * Boolean -> CmsDetailPageVM))
  (define (cms-build-detail-page-vm spec detail locale base-path manage-view)
    (let* ((kind        (cms-resource-kind spec))
           (dash-label  (%model-display-str spec "dashboard_title" ""))
           (list-href   (eff:cat base-path "/" kind))
           (rec-href    (eff:cat list-href "/" (cms-detail-result-id detail)))
           (edit-href   (if manage-view (Some (eff:cat rec-href "/edit")) None))
           (breadcrumbs (if (eff:str-blank? dash-label)
                            (make-list (CmsBreadcrumbVM (cms-resource-plural-label spec) list-href)
                                       (CmsBreadcrumbVM (cms-detail-result-title detail) rec-href))
                            (make-list (CmsBreadcrumbVM dash-label base-path)
                                       (CmsBreadcrumbVM (cms-resource-plural-label spec) list-href)
                                       (CmsBreadcrumbVM (cms-detail-result-title detail) rec-href))))
           (seo         (CmsSeoVM (cms-detail-result-title detail) "" rec-href
                                  (if manage-view "noindex,nofollow" "index,follow"))))
      (CmsDetailPageVM kind (cms-detail-result-id detail) (cms-detail-result-title detail)
                       locale manage-view edit-href list-href breadcrumbs
                       (cms-detail-result-fields detail) seo)))

  (define (%project-form-field f values errors)
    (let* ((key    (cms-form-field-key f))
           (fname  (if (eff:str-blank? (cms-form-field-name f)) key (cms-form-field-name f)))
           (flabel (if (eff:str-blank? (cms-form-field-label f)) fname (cms-form-field-label f)))
           (val    (eff:opt-or (cms-form-field-default-value f)
                               (eff:params-get fname values)))
           (err    (eff:params-get fname errors)))
      (CmsFormFieldVM fname flabel (cms-form-field-widget f) val (cms-form-field-required? f) err)))

  (define (%flatten-section-fields sections values errors)
    (match sections
      ((Nil) Nil)
      ((Cons sec rest)
       (append (map (fn (f) (%project-form-field f values errors))
                    (cms-form-section-fields sec))
               (%flatten-section-fields rest values errors)))))

  (declare cms-build-form-page-vm
           (CmsResourceSpec * String * String * String * String * String * String * eff:Params * eff:Params
            -> CmsFormPageVM))
  (define (cms-build-form-page-vm spec mode title locale action-href cancel-href csrf-token values errors)
    "Project a `CmsResourceSpec`'s declared per-field form schema (`:form`) into a Tier-3 `CmsFormPageVM`."
    (let* ((kind        (cms-resource-kind spec))
           (csrf-field  (%model-display-str spec "csrf_field_name" ""))
           (breadcrumbs (make-list (CmsBreadcrumbVM (cms-resource-plural-label spec) cancel-href)
                                   (CmsBreadcrumbVM title action-href)))
           (fields      (%flatten-section-fields (cms-resource-form-sections spec) values errors)))
      (CmsFormPageVM kind mode title locale action-href cancel-href csrf-field csrf-token breadcrumbs fields)))

  ;; Tier 1 & Tier 2: canonical + populated `@ui-sdk/web` render, async calls, & overrides

  (declare cms-render-canonical-page ((eff:HasCms :r) => String * CmsPageKind * String * String -> (eff:Effect :r CmsError String)))
  (define (cms-render-canonical-page kind page-kind title csrf-token)
    (do
      (eff:require (not (eff:str-blank? kind)) (CmsInvalidArg "cms-render-canonical-page: kind must not be empty"))
      (let pk-u32 = (cms-page-kind->u32 page-kind))
      (%cms-ffi "cms-render-canonical-page"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw kind pk-u32 title csrf-token)
                       (rt:ffi-result (ffi:cms-render-canonical-page rt-raw kind pk-u32 title csrf-token :capacity 0)))))))

  (declare cms-render-list-page ((eff:HasCms :r) => String * eff:JsonValue -> (eff:Effect :r CmsError String)))
  (define (cms-render-list-page kind payload)
    "Render a populated Tier-1/Tier-2 list page (real items, pagination, filters, search, featured split, CSRF)."
    (do
      (eff:require (not (eff:str-blank? kind)) (CmsInvalidArg "cms-render-list-page: kind must not be empty"))
      (json-str <- (%cms-encode-json payload))
      (%cms-ffi "cms-render-list-page"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw kind json-str)
                       (rt:ffi-result (ffi:cms-render-list-page-with-data rt-raw kind json-str :capacity 0)))))))

  (declare cms-render-detail-page ((eff:HasCms :r) => String * eff:JsonValue -> (eff:Effect :r CmsError String)))
  (define (cms-render-detail-page kind payload)
    "Render a populated Tier-1/Tier-2 detail page (record sections, sanitized body HTML, actions, CSRF)."
    (do
      (eff:require (not (eff:str-blank? kind)) (CmsInvalidArg "cms-render-detail-page: kind must not be empty"))
      (json-str <- (%cms-encode-json payload))
      (%cms-ffi "cms-render-detail-page"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw kind json-str)
                       (rt:ffi-result (ffi:cms-render-detail-page-with-data rt-raw kind json-str :capacity 0)))))))

  (declare cms-render-form-page ((eff:HasCms :r) => String * eff:JsonValue -> (eff:Effect :r CmsError String)))
  (define (cms-render-form-page kind payload)
    "Render a populated Tier-1/Tier-2 create/edit form page (values, validation issues, actions, localized tabs, media, relations)."
    (do
      (eff:require (not (eff:str-blank? kind)) (CmsInvalidArg "cms-render-form-page: kind must not be empty"))
      (json-str <- (%cms-encode-json payload))
      (%cms-ffi "cms-render-form-page"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw kind json-str)
                       (rt:ffi-result (ffi:cms-render-form-page-with-state rt-raw kind json-str :capacity 0)))))))

  (declare cms-render-dashboard-page ((eff:HasCms :r) => String * eff:JsonValue -> (eff:Effect :r CmsError String)))
  (define (cms-render-dashboard-page kind payload)
    "Render a populated Tier-1/Tier-2 dashboard page (metrics, sections, quick actions, search)."
    (do
      (json-str <- (%cms-encode-json payload))
      (%cms-ffi "cms-render-dashboard-page"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw kind json-str)
                       (rt:ffi-result (ffi:cms-render-dashboard-page-with-data rt-raw kind json-str :capacity 0)))))))

  (declare cms-render-search-sse ((eff:HasCms :r) => String * String * String * String * Boolean -> (eff:Effect :r CmsError String)))
  (define (cms-render-search-sse selector fragment-html url-signal next-url replace-mode?)
    "Render a Datastar v1 SSE live search/pagination patch (`datastar-patch-elements` + optional signal)."
    (do
      (eff:require (not (eff:str-blank? selector)) (CmsInvalidArg "cms-render-search-sse: selector must not be empty"))
      (%cms-ffi "cms-render-search-sse"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw selector fragment-html url-signal next-url replace-mode?)
                       (rt:ffi-result
                        (ffi:cms-render-search-sse rt-raw selector fragment-html url-signal next-url
                                                   :replace-mode replace-mode? :capacity 0)))))))

  (define (%cms-await-reply ctx submit-fn)
    (do
      (rt-raw <- (eff:asks-rt eff:cms-handle))
      (eff:eff-bracket
       (eff:eff-interruptible
        (eff:await-runtime-op
         (fn (e op-id) (submit-fn (eff:runtime-handle-raw (eff:cms-handle e)) op-id))))
       (fn (ev _exit)
         (let ((rid (eff:async-event-resource-id ev)))
           (if (== rid 0)
               (eff:eff-unit)
               (eff:eff-sync (fn () (progn (lisp (-> eff:RawVal) (rt-raw rid) (ffi:event-release-payload rt-raw rid)) Unit))))))
       (fn (ev)
         (do
           (let st = (eff:async-event-status ev))
           (eff:require (== st (lisp (-> I32) () ffi:+mandrill-status-ok+))
                        (cms-error-from-status st (eff:runtime-last-error-detail rt-raw st ctx)))
           (eff:require (== (eff:async-event-kind ev)
                            (lisp (-> U32) () ffi:+mandrill-event-cms-reply-complete+))
                        (CmsProtocolError (eff:cat ctx ": unexpected EventRing event kind")))
           (eff:eff-succeed (eff:async-event-read-utf8 ev)))))))

  (declare cms-request-list-page
           ((eff:HasCms :r) => String * String * String * String * Boolean -> (eff:Effect :r CmsError String)))
  (define (cms-request-list-page kind locale base-path csrf-token manage-view?)
    "Request a populated CMS list page asynchronously via reverse `QueryList` on `EventRing`."
    (do
      (eff:require (not (eff:str-blank? kind)) (CmsInvalidArg "cms-request-list-page: kind must not be empty"))
      (%cms-await-reply "cms-request-list-page"
        (fn (h-raw op-id)
          (lisp (-> I32) (h-raw op-id kind locale base-path csrf-token manage-view?)
            (ffi:cms-request-list-page h-raw op-id kind locale
                                       :base-path base-path :csrf-token csrf-token :manage-view manage-view?))))))

  (declare cms-request-detail-page
           ((eff:HasCms :r) => String * String * String * String * String * Boolean -> (eff:Effect :r CmsError String)))
  (define (cms-request-detail-page kind record-id locale base-path csrf-token manage-view?)
    "Request a populated CMS detail page asynchronously via reverse `QueryDetail` on `EventRing`."
    (do
      (eff:require (not (eff:str-blank? kind)) (CmsInvalidArg "cms-request-detail-page: kind must not be empty"))
      (eff:require (not (eff:str-blank? record-id)) (CmsInvalidArg "cms-request-detail-page: record-id must not be empty"))
      (%cms-await-reply "cms-request-detail-page"
        (fn (h-raw op-id)
          (lisp (-> I32) (h-raw op-id kind record-id locale base-path csrf-token manage-view?)
            (ffi:cms-request-detail-page h-raw op-id kind record-id locale
                                         :base-path base-path :csrf-token csrf-token :manage-view manage-view?))))))

  (declare cms-request-execute-command ((eff:HasCms :r) => String * eff:Octets -> (eff:Effect :r CmsError String)))
  (define (cms-request-execute-command kind payload)
    "Dispatch a reverse `ExecuteCommand` capability call on `EventRing` and return the settlement payload."
    (do
      (eff:require (not (eff:str-blank? kind)) (CmsInvalidArg "cms-request-execute-command: kind must not be empty"))
      (%cms-await-reply "cms-request-execute-command"
        (fn (h-raw op-id)
          (lisp (-> I32) (h-raw op-id kind payload)
            (ffi:cms-request-execute-command h-raw op-id kind payload))))))

  (declare cms-request-media-resolve ((eff:HasCms :r) => String * eff:Octets -> (eff:Effect :r CmsError String)))
  (define (cms-request-media-resolve kind payload)
    "Dispatch a reverse `MediaStore` capability call on `EventRing` and return the resolved media JSON."
    (do
      (eff:require (not (eff:str-blank? kind)) (CmsInvalidArg "cms-request-media-resolve: kind must not be empty"))
      (%cms-await-reply "cms-request-media-resolve"
        (fn (h-raw op-id)
          (lisp (-> I32) (h-raw op-id kind payload)
            (ffi:cms-request-media-resolve h-raw op-id kind payload))))))

  (declare cms-set-page-override ((eff:HasCms :r) => String * CmsPageKind * U64 -> (eff:Effect :r CmsError Unit)))
  (define (cms-set-page-override kind page-kind sink-id)
    (do
      (eff:require (not (eff:str-blank? kind)) (CmsInvalidArg "cms-set-page-override: kind must not be empty"))
      (eff:require (> sink-id 0) (CmsInvalidArg "cms-set-page-override: sink-id must be >= 1"))
      (let pk-u32 = (cms-page-kind->u32 page-kind))
      (%cms-ffi "cms-set-page-override"
        (fn (rt-raw) (lisp (-> (Result I32 Unit)) (rt-raw kind pk-u32 sink-id)
                       (rt:ffi-status (ffi:cms-set-page-override rt-raw kind pk-u32 sink-id)))))))

  ;; 9 Rust `effect_cms` permissions, SEO, temporal, sitemap, & layout ops -----

  (declare cms-list-synced-permissions ((eff:HasCms :r) => Void -> (eff:Effect :r CmsError (List String))))
  (define (cms-list-synced-permissions)
    "List all synced RBAC permissions (`<prefix>:{view,create,edit,delete}`) registered in Rust CMS."
    (eff:eff-map
     %split-non-empty-lines
     (%cms-ffi "cms-list-synced-permissions"
       (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw)
                      (rt:ffi-result (ffi:cms-list-synced-permissions rt-raw :capacity 0)))))))

  (declare cms-build-canonical-url ((eff:HasCms :r) => String * String * (List (Tuple String String)) -> (eff:Effect :r CmsError String)))
  (define (cms-build-canonical-url origin path query)
    "Build an RFC 3986 percent-encoded canonical URL from `origin`, `path`, and `query` pairs in Rust."
    (let ((query-alist (eff:pairs->cl-alist query)))
      (do
        (eff:require (not (eff:str-blank? origin)) (CmsInvalidArg "cms-build-canonical-url: origin must not be empty"))
        (%cms-ffi "cms-build-canonical-url"
          (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw origin path query-alist)
                         (rt:ffi-result (ffi:cms-build-canonical-url rt-raw origin path :query query-alist :capacity 0))))))))

  (declare cms-normalize-datetime ((eff:HasCms :r) => String * String -> (eff:Effect :r CmsError (Tuple String String))))
  (define (cms-normalize-datetime datetime-str tz)
    "Normalize form date/time + IANA zone in Rust, returning `(Tuple utc-rfc3339 canonical-iana-zone)`."
    (do
      (eff:require (not (eff:str-blank? datetime-str)) (CmsInvalidArg "cms-normalize-datetime: datetime must not be empty"))
      (eff:require (not (eff:str-blank? tz)) (CmsInvalidArg "cms-normalize-datetime: timezone must not be empty"))
      (%cms-ffi "cms-normalize-datetime"
        (fn (rt-raw)
          (let ((mk (the (String * String -> (Tuple String String)) Tuple)))
            (lisp (-> (Result I32 (Tuple String String))) (rt-raw datetime-str tz mk)
              (cl:multiple-value-bind (st utc-str canon-tz)
                  (ffi:cms-normalize-datetime rt-raw datetime-str tz)
                (cl:if (cl:zerop st)
                       (rt:make-result-ok (coalton:call-coalton-function mk (cl:or utc-str "") (cl:or canon-tz "")))
                       (rt:make-result-err st)))))))))

  (declare cms-format-unix-timestamp ((eff:HasCms :r) => I64 * String * Boolean * Boolean -> (eff:Effect :r CmsError String)))
  (define (cms-format-unix-timestamp unix-secs tz include-time? iso-date?)
    "Format `unix-secs` in explicit IANA timezone `tz` via Rust `effect_cms::temporal`."
    (do
      (eff:require (not (eff:str-blank? tz)) (CmsInvalidArg "cms-format-unix-timestamp: timezone must not be empty"))
      (%cms-ffi "cms-format-unix-timestamp"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw unix-secs tz include-time? iso-date?)
                       (rt:ffi-result
                        (ffi:cms-format-unix-timestamp
                         rt-raw unix-secs tz :include-time include-time? :iso-date iso-date? :capacity 0)))))))

  (declare cms-format-localized-datetime ((eff:HasCms :r) => String * String -> (eff:Effect :r CmsError String)))
  (define (cms-format-localized-datetime datetime-str tz)
    "Format stored `datetime-str` localized for IANA timezone `tz` via Rust `effect_cms::temporal`."
    (do
      (eff:require (not (eff:str-blank? datetime-str)) (CmsInvalidArg "cms-format-localized-datetime: datetime must not be empty"))
      (eff:require (not (eff:str-blank? tz)) (CmsInvalidArg "cms-format-localized-datetime: timezone must not be empty"))
      (%cms-ffi "cms-format-localized-datetime"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw datetime-str tz)
                       (rt:ffi-result (ffi:cms-format-localized-datetime rt-raw datetime-str tz :capacity 0)))))))

  (declare cms-render-seo-head ((eff:HasCms :r) => String * String * String * (List String) * String * String -> (eff:Effect :r CmsError String)))
  (define (cms-render-seo-head title description origin locales default-locale path-suffix)
    "Render `effect_cms::seo::seo_head` HTML tags with optional `hreflang` locales in Rust."
    (let ((locales-csv (%join-csv locales)))
      (do
        (eff:require (not (eff:str-blank? origin)) (CmsInvalidArg "cms-render-seo-head: origin must not be empty"))
        (%cms-ffi "cms-render-seo-head"
          (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw title description origin locales-csv default-locale path-suffix)
                         (rt:ffi-result
                          (ffi:cms-render-seo-head
                           rt-raw title description origin
                           :locales-csv locales-csv
                           :default-locale default-locale
                           :path-suffix path-suffix
                           :capacity 0))))))))

  (declare cms-build-sitemap-xml ((eff:HasCms :r) => String * (List String) * (Optional String) -> (eff:Effect :r CmsError String)))
  (define (cms-build-sitemap-xml origin paths lastmod)
    "Build an XML-escaped Sitemap 0.9 document for `paths` under `origin` in Rust."
    (let ((paths-csv   (%join-csv paths))
          (lastmod-str (eff:opt-or "" lastmod)))
      (do
        (eff:require (not (eff:str-blank? origin)) (CmsInvalidArg "cms-build-sitemap-xml: origin must not be empty"))
        (%cms-ffi "cms-build-sitemap-xml"
          (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw origin paths-csv lastmod-str)
                         (rt:ffi-result
                          (ffi:cms-build-sitemap-xml rt-raw origin paths-csv :lastmod lastmod-str :capacity 0))))))))

  (declare cms-set-document-layout ((eff:HasCms :r) => String * String -> (eff:Effect :r CmsError Unit)))
  (define (cms-set-document-layout lang site-name)
    "Install or clear an outer HTML5 document layout around `effect_cms` pages (empty `lang` clears)."
    (%cms-ffi "cms-set-document-layout"
      (fn (rt-raw) (lisp (-> (Result I32 Unit)) (rt-raw lang site-name)
                     (rt:ffi-status (ffi:cms-set-document-layout rt-raw lang site-name))))))

  (declare cms-clear-page-override ((eff:HasCms :r) => String * CmsPageKind -> (eff:Effect :r CmsError Unit)))
  (define (cms-clear-page-override kind page-kind)
    "Clear a previously registered per-page `SharedHtml` override in Rust."
    (do
      (eff:require (not (eff:str-blank? kind)) (CmsInvalidArg "cms-clear-page-override: kind must not be empty"))
      (let pk-u32 = (cms-page-kind->u32 page-kind))
      (%cms-ffi "cms-clear-page-override"
        (fn (rt-raw) (lisp (-> (Result I32 Unit)) (rt-raw kind pk-u32)
                       (rt:ffi-status (ffi:cms-clear-page-override rt-raw kind pk-u32))))))))

;; Reverse `CmsCapabilityCall` event decoding & SBCL worker settlement ---------

(eff:def-record CmsCapabilityCallEvent (:prefix cms-cap-call)
  (id U64)
  (kind CmsCapabilityKind)
  (resource-kind String)
  (payload eff:Octets))

(coalton-toplevel

  (declare cms-cap-call-payload-string (CmsCapabilityCallEvent -> (Result String String)))
  (define (cms-cap-call-payload-string ev) (eff:octets->string (.payload ev)))

  (declare cms-decode-capability-event-rt (eff:RuntimeHandle * eff:RawVal -> (Result CmsError CmsCapabilityCallEvent)))
  (define (cms-decode-capability-event-rt rt-handle raw-ev)
    "Inspect a pending reverse `CmsCapabilityCall` via Rust `ffi:cms-pending-capability-details`."
    (let ((rt-raw (eff:runtime-handle-raw rt-handle))
          (empty-bytes (eff:octets-empty))
          (mk-ok (fn (cid cap-u32 kind body)
                   (map (fn (ck) (CmsCapabilityCallEvent cid ck kind body))
                        (cms-capability-kind-from-u32 cap-u32))))
          (mk-st-err (fn (st ctx)
                       (the (Result CmsError CmsCapabilityCallEvent)
                            (Err (cms-error-from-status st ctx)))))
          (mk-proto-err (fn (msg)
                          (the (Result CmsError CmsCapabilityCallEvent)
                               (Err (CmsProtocolError msg))))))
      (lisp (-> (Result CmsError CmsCapabilityCallEvent)) (rt-raw raw-ev empty-bytes mk-ok mk-st-err mk-proto-err)
        (cl:handler-case
            (cl:if (cl:/= (ffi:runtime-event-kind raw-ev) ffi:+mandrill-event-cms-capability-call+)
                   (coalton:call-coalton-function mk-proto-err "not a CmsCapabilityCall event")
                   (cl:let ((call-id (ffi:runtime-event-resource-id raw-ev)))
                     (cl:multiple-value-bind (st call-kind res-kind payload)
                         (ffi:cms-pending-capability-details rt-raw call-id :payload-as-string cl:nil)
                       (cl:if (cl:= st ffi:+mandrill-status-ok+)
                              (coalton:call-coalton-function
                               mk-ok call-id call-kind (cl:or res-kind "") (cl:or payload empty-bytes))
                              (coalton:call-coalton-function
                               mk-st-err st "cms-pending-capability-details")))))
          (cl:error (c) (coalton:call-coalton-function mk-proto-err (cl:princ-to-string c)))))))

  (declare cms-complete-capability-call ((eff:HasCms :r) => U64 * I32 * eff:Octets -> (eff:Effect :r CmsError Unit)))
  (define (cms-complete-capability-call call-id status payload)
    (do
      (eff:require (> call-id 0) (CmsInvalidArg "cms-complete-capability-call: call-id must be >= 1"))
      (%cms-ffi "cms-complete-capability-call"
        (fn (rt-raw) (lisp (-> (Result I32 Unit)) (rt-raw call-id status payload)
                       (rt:ffi-status (ffi:cms-complete-capability-call rt-raw call-id status payload)))))))

  (declare cms-complete-capability-ok ((eff:HasCms :r) => U64 * eff:Octets -> (eff:Effect :r CmsError Unit)))
  (define (cms-complete-capability-ok call-id payload)
    (cms-complete-capability-call call-id (lisp (-> I32) () ffi:+mandrill-status-ok+) payload))

  (declare cms-complete-capability-error ((eff:HasCms :r) => U64 * I32 -> (eff:Effect :r CmsError Unit)))
  (define (cms-complete-capability-error call-id status)
    (cms-complete-capability-call call-id status (eff:octets-empty)))

  (declare %complete-raw-cap-call (eff:RawVal * U64 * I32 * (Optional eff:Octets) -> Unit))
  (define (%complete-raw-cap-call rt-raw call-id status maybe-payload)
    (progn
      (match maybe-payload
        ((Some bs) (lisp (-> eff:RawVal) (rt-raw call-id status bs)
                     (ffi:cms-complete-capability-call rt-raw call-id status bs)))
        ((None)    (lisp (-> eff:RawVal) (rt-raw call-id status)
                     (ffi:cms-complete-capability-call rt-raw call-id status cl:nil))))
      Unit))

  (declare cms-install-capability-handler (eff:FiberScheduler * eff:RuntimeHandle * (CmsCapabilityCallEvent -> (eff:Effect :r CmsError eff:Octets)) * :r -> Unit))
  (define (cms-install-capability-handler sched rt-handle handler-fn env)
    (let ((rt-raw (eff:runtime-handle-raw rt-handle))
          (st-ok  (lisp (-> I32) () ffi:+mandrill-status-ok+))
          (st-def (lisp (-> I32) () ffi:+mandrill-status-internal-defect+)))
      (eff:scheduler-register-unsolicited-handler
       sched
       (fn (raw-ev)
         (match (cms-decode-capability-event-rt rt-handle raw-ev)
           ((Err _) Unit)
           ((Ok cap-ev)
            (let ((call-id (cms-cap-call-id cap-ev)))
              (match (eff:run-effect-sync (handler-fn cap-ev) env)
                ((eff:Succeeded resp) (%complete-raw-cap-call rt-raw call-id st-ok (Some resp)))
                ((eff:Failed e)       (%complete-raw-cap-call rt-raw call-id (cms-error->status e) None))
                (_                    (%complete-raw-cap-call rt-raw call-id st-def None))))))))))

  (declare cms-install-capability-queue-bridge (eff:FiberScheduler * eff:RuntimeHandle * (eff:Queue CmsCapabilityCallEvent) -> Unit))
  (define (cms-install-capability-queue-bridge sched rt-handle cap-queue)
    (let ((rt-raw     (eff:runtime-handle-raw rt-handle))
          (st-no-slot (lisp (-> I32) () ffi:+mandrill-status-no-slot+)))
      (eff:scheduler-register-unsolicited-handler
       sched
       (fn (raw-ev)
         (match (cms-decode-capability-event-rt rt-handle raw-ev)
           ((Err _) Unit)
           ((Ok cap-ev)
            (let ((call-id (cms-cap-call-id cap-ev)))
              (match (eff:run-effect-sync (the (eff:Effect Unit Unit Boolean) (eff:queue-try-offer cap-queue cap-ev)) Unit)
                ((eff:Succeeded offered?)
                 (if offered? Unit (%complete-raw-cap-call rt-raw call-id st-no-slot None)))
                (_ (%complete-raw-cap-call rt-raw call-id st-no-slot None))))))))))

  (define (%settle-capability-call cap-ev handler-fn)
    (let ((call-id (cms-cap-call-id cap-ev))
          (st-def  (lisp (-> I32) () ffi:+mandrill-status-internal-defect+)))
      (eff:eff-fold-cause
       (handler-fn cap-ev)
       (fn (ex)
         (match ex
           ((eff:Succeeded resp) (eff:eff-ignore (cms-complete-capability-ok call-id resp)))
           ((eff:Failed e)       (eff:eff-ignore (cms-complete-capability-error call-id (cms-error->status e))))
           (_                    (eff:eff-ignore (cms-complete-capability-error call-id st-def))))))))

  (declare cms-drain-capability-queue ((eff:HasCms :r) => (eff:Queue CmsCapabilityCallEvent) * (CmsCapabilityCallEvent -> (eff:Effect :r CmsError eff:Octets)) -> (eff:Effect :r CmsError Unit)))
  (define (cms-drain-capability-queue cap-queue handler-fn)
    (do
      (opt-ev <- (eff:queue-take cap-queue))
      (match opt-ev
        ((None) (eff:eff-unit))
        ((Some cap-ev)
         (do
           (eff:fork (%settle-capability-call cap-ev handler-fn))
           (cms-drain-capability-queue cap-queue handler-fn))))))

  (declare with-capability-worker
           ((eff:HasCms :r)
            => eff:FiberScheduler * UFix
               * (CmsCapabilityCallEvent -> (eff:Effect :r CmsError eff:Octets))
               * (eff:Effect :r CmsError :a)
            -> (eff:Effect :r CmsError :a)))
  (define (with-capability-worker sched queue-capacity handler-fn body)
    "Bracket reverse `CmsCapabilityCall` queue, EventRing bridge, background drainer fiber,
     and deterministic shutdown/join around `body` (zero Tokio -> SBCL callbacks)."
    (do
      (rt-h   <- (eff:eff-asks eff:cms-handle))
      (q      <- (eff:queue-bounded queue-capacity))
      (eff:eff-sync (fn () (cms-install-capability-queue-bridge sched rt-h q)))
      (worker <- (eff:fork (cms-drain-capability-queue q handler-fn)))
      (eff:eff-ensuring
       body
       (do
         (eff:queue-shutdown q)
         (eff:eff-ignore (eff:fiber-join worker))))))

  ;; Standard `CmsStoreCapability` dispatcher & budget-derived queue capacity --

  (declare %cms-map-json-error (eff:RuntimeError -> CmsError))
  (define (%cms-map-json-error err)
    (match err
      ((eff:RtMemoryUnderbudget m) (CmsMemoryUnderbudget m))
      ((eff:RtInvalidArg m)        (CmsInvalidArg m))
      ((eff:RtSubsystemDisabled m) (CmsSubsystemDisabled m))
      (_                           (CmsProtocolError (eff:runtime-error-message err)))))

  (declare cms-budget-queue-capacity (eff:RawVal -> (Result CmsError UFix)))
  (define (cms-budget-queue-capacity budget-plist-or-cfg)
    "Derive exact reverse-capability queue capacity from verified budget `:event-ring-capacity`."
    (let ((cap (lisp (-> I64) (budget-plist-or-cfg)
                 (cl:let ((resolved
                            (cl:cond
                              ((ffi:budget-config-p budget-plist-or-cfg) budget-plist-or-cfg)
                              ((cl:and (cl:consp budget-plist-or-cfg) (cl:keywordp (cl:car budget-plist-or-cfg)))
                               budget-plist-or-cfg)
                              (cl:t
                               (cl:let* ((mer-pkg (cl:find-package "MER"))
                                         (app-budget-sym (cl:and mer-pkg (cl:find-symbol "APP-BUDGET" mer-pkg))))
                                 (cl:when (cl:and app-budget-sym (cl:fboundp app-budget-sym))
                                   (cl:ignore-errors
                                     (cl:funcall (cl:symbol-function app-budget-sym) budget-plist-or-cfg))))))))
                   (cl:cond
                     ((ffi:budget-config-p resolved)
                      (ffi:budget-config-event-ring-capacity resolved))
                     ((cl:listp resolved)
                      (cl:let ((v (cl:getf resolved :event-ring-capacity 0)))
                        (cl:if (cl:integerp v) v -1)))
                     (cl:t -1))))))
      (if (> cap 0)
          (Ok (lisp (-> UFix) (cap) cap))
          (Err (CmsInvalidConfig "cms-budget-queue-capacity: budget missing positive :event-ring-capacity")))))

  (declare cms-dispatch-store-capability
           ((eff:HasCms :r) (CmsStoreCapability :r)
            => (String -> (Optional U32)) * CmsCapabilityCallEvent
            -> (eff:Effect :r CmsError eff:Octets)))
  (define (cms-dispatch-store-capability page-size-for-kind cap-ev)
    "Standard `CmsStoreCapability` dispatcher encoding full `CmsListResult`/`CmsDetailResult` via Rust `JsonWriter`."
    (let ((kind        (cms-cap-call-resource-kind cap-ev))
          (raw-payload (cms-cap-call-payload cap-ev)))
      (match (cms-cap-call-kind cap-ev)
        ((CmsCapQueryList)
         (do
           (ps <- (match (page-size-for-kind kind)
                    ((Some n) (eff:eff-succeed n))
                    ((None)   (eff:eff-fail
                               (CmsNotFound (eff:cat "cms-dispatch-store-capability: unknown CMS resource kind " kind))))))
           (let locale = (eff:octets->non-empty-string-or raw-payload ""))
           (q <- (eff:eff-from-result (%make-cms-list-query kind locale 1 ps "" Nil)))
           (res <- (cms-query-list q))
           (json-str <- (%cms-encode-json (to-json-value res)))
           (eff:eff-succeed (eff:octets-from-string json-str))))
        ((CmsCapQueryDetail)
         (do
           (let record-id = (eff:octets->non-empty-string-or raw-payload ""))
           (q <- (eff:eff-from-result (make-cms-detail-query kind record-id "")))
           (detail <- (cms-query-detail q))
           (json-str <- (%cms-encode-json (to-json-value detail)))
           (eff:eff-succeed (eff:octets-from-string json-str))))
        ((CmsCapExecuteCommand)
         (do
           (cmd <- (eff:eff-from-result (make-cms-command-input kind "execute" None "" raw-payload)))
           (res <- (cms-execute-command cmd))
           (eff:eff-succeed (cms-command-result-payload res))))
        (_
         (eff:eff-fail (CmsInvalidArg "cms-dispatch-store-capability: unsupported capability kind"))))))

  (declare cms-dispatch-media-capability
           ((eff:HasCms :r) (CmsMediaCapability :r)
            => CmsCapabilityCallEvent -> (eff:Effect :r CmsError eff:Octets)))
  (define (cms-dispatch-media-capability cap-ev)
    "Dispatch a `MediaStore` reverse capability call through `CmsMediaCapability`."
    (let ((asset-id (eff:octets->non-empty-string-or (cms-cap-call-payload cap-ev) "")))
      (do
        (q <- (eff:eff-from-result (make-cms-media-query asset-id "")))
        (asset <- (cms-media-resolve q))
        (json-str <- (%cms-encode-json (to-json-value asset)))
        (eff:eff-succeed (eff:octets-from-string json-str)))))

  (declare %cms-dispatch-translate-key
           ((eff:HasCms :r) => CmsCapabilityCallEvent -> (eff:Effect :r CmsError eff:Octets)))
  (define (%cms-dispatch-translate-key cap-ev)
    "Resolve a `TranslateKey` reverse capability call via `cms-authoring-translate-key` (sync op-id = 0).
     Payload format: `<locale>\\n<key>` or bare `<key>`."
    (let ((kind (cms-cap-call-resource-kind cap-ev))
          (raw  (eff:octets->non-empty-string-or (cms-cap-call-payload cap-ev) "")))
      (let ((split (lisp (-> (Tuple String String)) (raw)
                     (cl:let ((pos (cl:position #\Newline raw)))
                       (cl:if pos
                              (coalton-prelude:Tuple (cl:subseq raw 0 pos)
                                                     (cl:string-trim '(#\Return) (cl:subseq raw (cl:1+ pos))))
                              (coalton-prelude:Tuple "" raw))))))
        (let ((locale (fst split))
              (tkey   (snd split)))
          (do
            (translated <- (%cms-ffi "cms-authoring-translate-key"
                             (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw kind locale tkey)
                                            (rt:ffi-result
                                             (ffi:cms-authoring-translate-key rt-raw 0 kind locale tkey :capacity 0))))))
            (eff:eff-succeed (eff:octets-from-string translated)))))))

  (declare cms-dispatch-cms-capability
           ((eff:HasCms :r) (CmsStoreCapability :r) (CmsMediaCapability :r)
            => (String -> (Optional U32)) * CmsCapabilityCallEvent
            -> (eff:Effect :r CmsError eff:Octets)))
  (define (cms-dispatch-cms-capability page-size-for-kind cap-ev)
    "Unified dispatcher servicing `CmsStoreCapability`, `CmsMediaCapability`, and `CmsCapTranslateKey`."
    (match (cms-cap-call-kind cap-ev)
      ((CmsCapMediaStore)   (cms-dispatch-media-capability cap-ev))
      ((CmsCapTranslateKey) (%cms-dispatch-translate-key cap-ev))
      (_                    (cms-dispatch-store-capability page-size-for-kind cap-ev))))

  (declare %cms-set-html-override
           ((eff:HasHtml :r) (eff:HasCms :r)
            => String * CmsPageKind * (html:HtmlSink -> (eff:Effect :r html:HtmlError Unit))
            -> (eff:Effect :r CmsError Unit)))
  (define (%cms-set-html-override kind page-kind component)
    "Render `component` into a regional `HtmlSink` (sized from verified `R`) and freeze it as a Tier-2 override for `(kind, page-kind)`."
    (eff:eff-map-error
     (fn (he) (CmsProtocolError (html:html-error-message he)))
     (html:with-html-sink
       (fn (sink)
         (do
           (component sink)
           (eff:eff-map-error
            (fn (ce) (html:HtmlProtocolError (cms-error-message ce)))
            (cms-set-page-override kind page-kind (html:html-sink-id sink))))))))

  (declare cms-set-field-typed-editor ((eff:HasCms :r) => String * String * U64 -> (eff:Effect :r CmsError Unit)))
  (define (cms-set-field-typed-editor kind field-key sink-id)
    (do
      (eff:require (not (eff:str-blank? kind)) (CmsInvalidArg "cms-set-field-typed-editor: kind must not be empty"))
      (eff:require (not (eff:str-blank? field-key)) (CmsInvalidArg "cms-set-field-typed-editor: field-key must not be empty"))
      (eff:require (> sink-id 0) (CmsInvalidArg "cms-set-field-typed-editor: sink-id must be >= 1"))
      (%cms-ffi "cms-set-field-typed-editor"
        (fn (rt-raw) (lisp (-> (Result I32 Unit)) (rt-raw kind field-key sink-id)
                       (rt:ffi-status (ffi:cms-set-field-typed-editor rt-raw kind field-key sink-id)))))))

  (declare %cms-set-field-editor
           ((eff:HasHtml :r) (eff:HasCms :r)
            => String * String * (html:HtmlSink -> (eff:Effect :r html:HtmlError Unit))
            -> (eff:Effect :r CmsError Unit)))
  (define (%cms-set-field-editor kind field-key component)
    "Render a custom `:typed-value` editor `component` into a regional `HtmlSink` and bind it to `(kind, field-key)`."
    (eff:eff-map-error
     (fn (he) (CmsProtocolError (html:html-error-message he)))
     (html:with-html-sink
       (fn (sink)
         (do
           (component sink)
           (eff:eff-map-error
            (fn (ce) (html:HtmlProtocolError (cms-error-message ce)))
            (cms-set-field-typed-editor kind field-key (html:html-sink-id sink)))))))))

(rt:defmacro! set-html-override (kind page-kind html-component-expr)
  "Render a typed `def-html` / `html-frag` component into a regional `HtmlSink` (sized from verified `R`)
   and freeze it as a Tier-2 `SharedHtml` CMS override for `(kind, page-kind)` (`:list`, `:detail`, `:form`, `:dashboard`):
     (cms:set-html-override :articles :list (tier2-articles-override-page ...))
     (cms:set-html-override :articles :detail (tier2-article-detail-page ...))"
  `(%cms-set-html-override ,(%cms-kw-str kind) ,(%cms-page-kind-expr page-kind) ,html-component-expr))

(rt:defmacro! set-field-editor (kind field-key html-component-expr)
  "Render a custom typed `def-html` / `html-frag` editor into a regional `HtmlSink` and bind it
   onto a `:typed-value` form field declared in `cms:cms-resource`:
     (cms:set-field-editor :articles :rich-body (my-rich-editor ...))"
  `(%cms-set-field-editor ,(%cms-kw-str kind) ,(%cms-field-key-str field-key) ,html-component-expr))
