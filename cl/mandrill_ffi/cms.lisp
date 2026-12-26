;;;; CFFI bindings for `maud`-free `crates/effect_cms` (on `effect_html` + `@ui-sdk/web`):
;;;; Resource & full `contentmgmt2` model/relation registration, per-field form widgets,
;;;; populated Tier-1/Tier-2/Tier-3 rendering (`list`, `detail`, `form`, `dashboard`, Datastar
;;;; search SSE), per-page `SharedHtml` overrides across all 4 page kinds, reverse
;;;; `CmsCapabilityCall` workflows (`QueryList`, `QueryDetail`, `ExecuteCommand`, `MediaStore`),
;;;; and domain engines (`content`, `attachments`/`contentmedia`, `localization`/`authoring`,
;;;; `queries`/`validation`/`commands`, `seo`/JSON-LD/sitemaps, `temporal`).

(in-package #:mandrill-ffi)

;; Raw C-ABI Entrypoints (`c_api_cms.rs`) -------------------------------------

(def-rt-cfun "mandrill_cms_register_resource" %cms-register-resource
  ((runtime :pointer) (spec :pointer)))

(def-rt-cfun "mandrill_cms_set_resource_form_schema" %cms-set-resource-form-schema
  ((runtime :pointer)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (fields-ptr :pointer) (fields-len mandrill-usize)))

(def-rt-cfun "mandrill_cms_set_field_typed_editor" %cms-set-field-typed-editor
  ((runtime :pointer)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (field-key-ptr :pointer) (field-key-len mandrill-usize)
   (sink-id :uint64)))

(def-rt-cfun "mandrill_cms_configure_resource_model" %cms-configure-resource-model
  ((runtime :pointer)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (model-ptr :pointer) (model-len mandrill-usize)))

(def-rt-cfun "mandrill_cms_set_translations" %cms-set-translations
  ((runtime :pointer)
   (locale-ptr :pointer) (locale-len mandrill-usize)
   (entries-ptr :pointer) (entries-len mandrill-usize)))

(def-rt-cfun "mandrill_cms_list_synced_permissions" %cms-list-synced-permissions
  ((runtime :pointer) (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_set_page_override" %cms-set-page-override
  ((runtime :pointer)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (page-kind :uint32) (sink-id :uint64)))

(def-rt-cfun "mandrill_cms_clear_page_override" %cms-clear-page-override
  ((runtime :pointer)
   (kind-ptr :pointer) (kind-len mandrill-usize) (page-kind :uint32)))

(def-rt-cfun "mandrill_cms_set_document_layout" %cms-set-document-layout
  ((runtime :pointer)
   (lang-ptr :pointer) (lang-len mandrill-usize)
   (site-name-ptr :pointer) (site-name-len mandrill-usize)))

;; Rendering & Async Capability Calls -----------------------------------------

(def-rt-cfun "mandrill_cms_render_canonical_page" %cms-render-canonical-page
  ((runtime :pointer)
   (kind-ptr :pointer) (kind-len mandrill-usize) (page-kind :uint32)
   (title-ptr :pointer) (title-len mandrill-usize)
   (csrf-ptr :pointer) (csrf-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_render_list_page_with_data" %cms-render-list-page-with-data
  ((runtime :pointer)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (payload-ptr :pointer) (payload-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_render_detail_page_with_data" %cms-render-detail-page-with-data
  ((runtime :pointer)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (payload-ptr :pointer) (payload-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_render_form_page_with_state" %cms-render-form-page-with-state
  ((runtime :pointer)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (payload-ptr :pointer) (payload-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_render_dashboard_page_with_data" %cms-render-dashboard-page-with-data
  ((runtime :pointer)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (payload-ptr :pointer) (payload-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_render_search_sse" %cms-render-search-sse
  ((runtime :pointer)
   (selector-ptr :pointer) (selector-len mandrill-usize)
   (fragment-ptr :pointer) (fragment-len mandrill-usize)
   (signal-ptr :pointer) (signal-len mandrill-usize)
   (next-url-ptr :pointer) (next-url-len mandrill-usize)
   (replace-mode :uint32)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_request_list_page" %cms-request-list-page
  ((runtime :pointer) (op-id :uint64)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (locale-ptr :pointer) (locale-len mandrill-usize)
   (base-path-ptr :pointer) (base-path-len mandrill-usize)
   (csrf-ptr :pointer) (csrf-len mandrill-usize)
   (manage-view :uint32)))

(def-rt-cfun "mandrill_cms_request_detail_page" %cms-request-detail-page
  ((runtime :pointer) (op-id :uint64)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (record-id-ptr :pointer) (record-id-len mandrill-usize)
   (locale-ptr :pointer) (locale-len mandrill-usize)
   (base-path-ptr :pointer) (base-path-len mandrill-usize)
   (csrf-ptr :pointer) (csrf-len mandrill-usize)
   (manage-view :uint32)))

(def-rt-cfun "mandrill_cms_request_execute_command" %cms-request-execute-command
  ((runtime :pointer) (op-id :uint64)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (payload-ptr :pointer) (payload-len mandrill-usize)))

(def-rt-cfun "mandrill_cms_request_media_resolve" %cms-request-media-resolve
  ((runtime :pointer) (op-id :uint64)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (payload-ptr :pointer) (payload-len mandrill-usize)))

(def-rt-cfun "mandrill_cms_complete_capability_call" %cms-complete-capability-call
  ((runtime :pointer) (call-id :uint64) (status :int32)
   (payload-ptr :pointer) (payload-len mandrill-usize)))

(def-rt-cfun "mandrill_cms_pending_capability_details" %cms-pending-capability-details
  ((runtime :pointer) (call-id :uint64) (out-call-kind :pointer)
   (out-kind-ptr :pointer) (out-kind-cap mandrill-usize) (out-kind-len :pointer)
   (out-payload-ptr :pointer) (out-payload-cap mandrill-usize) (out-payload-len :pointer)))

;; Content, Shortcodes, Attachments, Media, Localization & Authoring ----------

(def-rt-cfun "mandrill_cms_sanitize_html" %cms-sanitize-html
  ((runtime :pointer) (raw-ptr :pointer) (raw-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_storage_columns_for_format" %cms-storage-columns-for-format
  ((runtime :pointer)
   (fmt-ptr :pointer) (fmt-len mandrill-usize)
   (body-ptr :pointer) (body-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_source_from_stored_fields" %cms-source-from-stored-fields
  ((runtime :pointer)
   (md-ptr :pointer) (md-len mandrill-usize)
   (org-ptr :pointer) (org-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_render_shortcodes" %cms-render-shortcodes
  ((runtime :pointer)
   (text-ptr :pointer) (text-len mandrill-usize)
   (targets-ptr :pointer) (targets-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_resolve_asset_url" %cms-resolve-asset-url
  ((runtime :pointer)
   (base-ptr :pointer) (base-len mandrill-usize)
   (path-ptr :pointer) (path-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_slugify" %cms-slugify
  ((runtime :pointer)
   (title-ptr :pointer) (title-len mandrill-usize) (max-chars mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_normalize_attachments" %cms-normalize-attachments
  ((runtime :pointer)
   (inputs-ptr :pointer) (inputs-len mandrill-usize)
   (action-ptr :pointer) (action-len mandrill-usize)
   (asset-id-ptr :pointer) (asset-id-len mandrill-usize)
   (role-ptr :pointer) (role-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_media_shortcode" %cms-media-shortcode
  ((runtime :pointer)
   (asset-id-ptr :pointer) (asset-id-len mandrill-usize)
   (role-ptr :pointer) (role-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_content_media_from_attachments" %cms-content-media-from-attachments
  ((runtime :pointer)
   (att-ptr :pointer) (att-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_collect_localized_drafts" %cms-collect-localized-drafts
  ((runtime :pointer)
   (form-ptr :pointer) (form-len mandrill-usize)
   (locales-ptr :pointer) (locales-len mandrill-usize)
   (prefix-ptr :pointer) (prefix-len mandrill-usize)
   (is-content :uint32)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_serialize_localized_descriptions" %cms-serialize-localized-descriptions
  ((runtime :pointer)
   (drafts-ptr :pointer) (drafts-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_parse_localized_descriptions" %cms-parse-localized-descriptions
  ((runtime :pointer)
   (locales-ptr :pointer) (locales-len mandrill-usize)
   (raw-ptr :pointer) (raw-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_parse_authoring_fields_json" %cms-parse-authoring-fields-json
  ((runtime :pointer)
   (raw-ptr :pointer) (raw-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_build_authoring_sse_patch" %cms-build-authoring-sse-patch
  ((runtime :pointer)
   (payload-ptr :pointer) (payload-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

;; Queries, Filters, Relations, Validation & Actions --------------------------

(def-rt-cfun "mandrill_cms_tokenize_search" %cms-tokenize-search
  ((runtime :pointer)
   (query-ptr :pointer) (query-len mandrill-usize) (max-tokens mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_filter_toggle_url" %cms-filter-toggle-url
  ((runtime :pointer)
   (url-ptr :pointer) (url-len mandrill-usize)
   (key-ptr :pointer) (key-len mandrill-usize)
   (param-ptr :pointer) (param-len mandrill-usize)
   (mode-ptr :pointer) (mode-len mandrill-usize)
   (val-ptr :pointer) (val-len mandrill-usize)
   (reset-page :uint32)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_parse_relation_selection" %cms-parse-relation-selection
  ((runtime :pointer)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (rel-ptr :pointer) (rel-len mandrill-usize)
   (token-ptr :pointer) (token-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_validate_relation_rows" %cms-validate-relation-rows
  ((runtime :pointer)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (rel-ptr :pointer) (rel-len mandrill-usize)
   (payload-ptr :pointer) (payload-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_validate_builtin_contract" %cms-validate-builtin-contract
  ((runtime :pointer)
   (selector-ptr :pointer) (selector-len mandrill-usize)
   (payload-ptr :pointer) (payload-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_resolve_actions" %cms-resolve-actions
  ((runtime :pointer)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (mode-ptr :pointer) (mode-len mandrill-usize)
   (locale-ptr :pointer) (locale-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

;; Temporal & SEO / Sitemaps --------------------------------------------------

(def-rt-cfun "mandrill_cms_validate_timezone" %cms-validate-timezone
  ((runtime :pointer) (tz-ptr :pointer) (tz-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_normalize_datetime" %cms-normalize-datetime
  ((runtime :pointer)
   (dt-ptr :pointer) (dt-len mandrill-usize)
   (tz-ptr :pointer) (tz-len mandrill-usize)
   (out-utc-ptr :pointer) (out-utc-cap mandrill-usize) (out-utc-len :pointer)
   (out-tz-ptr :pointer) (out-tz-cap mandrill-usize) (out-tz-len :pointer)))

(def-rt-cfun "mandrill_cms_format_unix_timestamp" %cms-format-unix-timestamp
  ((runtime :pointer) (unix-secs :int64)
   (tz-ptr :pointer) (tz-len mandrill-usize)
   (include-time :uint32) (iso-date :uint32)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_format_localized_datetime" %cms-format-localized-datetime
  ((runtime :pointer)
   (dt-ptr :pointer) (dt-len mandrill-usize)
   (tz-ptr :pointer) (tz-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_format_localized_date_short" %cms-format-localized-date-short
  ((runtime :pointer)
   (dt-ptr :pointer) (dt-len mandrill-usize)
   (tz-ptr :pointer) (tz-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_normalize_duration" %cms-normalize-duration
  ((runtime :pointer)
   (raw-ptr :pointer) (raw-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_temporal_status" %cms-temporal-status
  ((runtime :pointer)
   (start-ptr :pointer) (start-len mandrill-usize)
   (dur-ptr :pointer) (dur-len mandrill-usize)
   (now-unix-secs :int64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_build_canonical_url" %cms-build-canonical-url
  ((runtime :pointer)
   (origin-ptr :pointer) (origin-len mandrill-usize)
   (path-ptr :pointer) (path-len mandrill-usize)
   (query-ptr :pointer) (query-count mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_render_seo_head" %cms-render-seo-head
  ((runtime :pointer)
   (title-ptr :pointer) (title-len mandrill-usize)
   (desc-ptr :pointer) (desc-len mandrill-usize)
   (origin-ptr :pointer) (origin-len mandrill-usize)
   (locales-csv-ptr :pointer) (locales-csv-len mandrill-usize)
   (default-locale-ptr :pointer) (default-locale-len mandrill-usize)
   (path-suffix-ptr :pointer) (path-suffix-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_render_seo_head_full" %cms-render-seo-head-full
  ((runtime :pointer)
   (props-ptr :pointer) (props-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_build_json_ld" %cms-build-json-ld
  ((runtime :pointer)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (payload-ptr :pointer) (payload-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_filtered_list_seo" %cms-filtered-list-seo
  ((runtime :pointer)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (payload-ptr :pointer) (payload-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_build_sitemap_xml" %cms-build-sitemap-xml
  ((runtime :pointer)
   (origin-ptr :pointer) (origin-len mandrill-usize)
   (paths-csv-ptr :pointer) (paths-csv-len mandrill-usize)
   (lastmod-ptr :pointer) (lastmod-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_build_sitemap_entries_xml" %cms-build-sitemap-entries-xml
  ((runtime :pointer)
   (entries-ptr :pointer) (entries-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_build_sitemap_index_xml" %cms-build-sitemap-index-xml
  ((runtime :pointer)
   (origin-ptr :pointer) (origin-len mandrill-usize) (max-entries mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

;; Shared Out-String FFI Call Helpers -----------------------------------------

(defun %cms-call-1->str (cfn runtime s1 capacity)
  (with-utf8-foreign-slice (p1 l1 (or s1 ""))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (funcall cfn runtime p1 l1 out-ptr out-cap out-len)))))

(defun %cms-call-2->str (cfn runtime s1 s2 capacity)
  (with-foreign-slices ((p1 l1 (or s1 "")) (p2 l2 (or s2 "")))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (funcall cfn runtime p1 l1 p2 l2 out-ptr out-cap out-len)))))

(defun %cms-call-3->str (cfn runtime s1 s2 s3 capacity)
  (with-foreign-slices ((p1 l1 (or s1 "")) (p2 l2 (or s2 "")) (p3 l3 (or s3 "")))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (funcall cfn runtime p1 l1 p2 l2 p3 l3 out-ptr out-cap out-len)))))

;; Public High-Level Wrappers -------------------------------------------------

(defun cms-register-resource (runtime kind singular-label plural-label
                              permission-prefix default-page-size &key (flags 0))
  (with-foreign-slices ((k-ptr k-len kind) (s-ptr s-len singular-label)
                        (p-ptr p-len plural-label) (perm-ptr perm-len permission-prefix))
    (cffi:with-foreign-object (spec '(:struct mandrill-cms-resource-spec))
      (set-foreign-slots! spec mandrill-cms-resource-spec
        (:slice kind k-ptr k-len) (:slice singular-label s-ptr s-len)
        (:slice plural-label p-ptr p-len) (:slice permission-prefix perm-ptr perm-len)
        (default-page-size default-page-size) (flags flags))
      (%cms-register-resource runtime spec))))

(defun cms-configure-resource-model (runtime kind model-json)
  (with-foreign-slices ((k-ptr k-len kind) (m-ptr m-len model-json))
    (%cms-configure-resource-model runtime k-ptr k-len m-ptr m-len)))

(defun cms-set-translations (runtime locale pairs)
  (with-utf8-foreign-slice (l-ptr l-len (or locale ""))
    (with-header-pairs (e-ptr e-len pairs)
      (%cms-set-translations runtime l-ptr l-len e-ptr e-len))))

(defun cms-list-synced-permissions (runtime &key (capacity 0))
  (call-with-resizable-out-string capacity
    (lambda (out-ptr out-cap out-len)
      (%cms-list-synced-permissions runtime out-ptr out-cap out-len))))

(defun cms-set-page-override (runtime kind page-kind sink-id)
  (with-utf8-foreign-slice (k-ptr k-len kind)
    (%cms-set-page-override runtime k-ptr k-len page-kind sink-id)))

(defun cms-clear-page-override (runtime kind page-kind)
  (with-utf8-foreign-slice (k-ptr k-len kind)
    (%cms-clear-page-override runtime k-ptr k-len page-kind)))

(defun cms-set-document-layout (runtime lang site-name)
  (with-foreign-slices ((l-ptr l-len (or lang "")) (s-ptr s-len (or site-name "")))
    (%cms-set-document-layout runtime l-ptr l-len s-ptr s-len)))

(defun cms-set-field-typed-editor (runtime kind field-key sink-id)
  (with-foreign-slices ((k-ptr k-len kind) (f-ptr f-len field-key))
    (%cms-set-field-typed-editor runtime k-ptr k-len f-ptr f-len sink-id)))

(defun cms-render-canonical-page (runtime kind page-kind title csrf-token &key (capacity 0))
  (with-foreign-slices ((k-ptr k-len kind) (t-ptr t-len title) (c-ptr c-len csrf-token))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%cms-render-canonical-page runtime k-ptr k-len page-kind
                                    t-ptr t-len c-ptr c-len out-ptr out-cap out-len)))))

(defun cms-render-list-page-with-data (runtime kind payload-json &key (capacity 0))
  (%cms-call-2->str #'%cms-render-list-page-with-data runtime kind payload-json capacity))

(defun cms-render-detail-page-with-data (runtime kind payload-json &key (capacity 0))
  (%cms-call-2->str #'%cms-render-detail-page-with-data runtime kind payload-json capacity))

(defun cms-render-form-page-with-state (runtime kind payload-json &key (capacity 0))
  (%cms-call-2->str #'%cms-render-form-page-with-state runtime kind payload-json capacity))

(defun cms-render-dashboard-page-with-data (runtime kind payload-json &key (capacity 0))
  (%cms-call-2->str #'%cms-render-dashboard-page-with-data runtime kind payload-json capacity))

(defun cms-render-search-sse (runtime selector fragment-html url-signal next-url
                              &key (replace-mode t) (capacity 0))
  (with-foreign-slices ((s-ptr s-len selector) (f-ptr f-len fragment-html)
                        (g-ptr g-len (or url-signal "")) (u-ptr u-len (or next-url "")))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%cms-render-search-sse runtime s-ptr s-len f-ptr f-len g-ptr g-len u-ptr u-len
                                (if replace-mode 1 0) out-ptr out-cap out-len)))))

(defun cms-request-list-page (runtime op-id kind locale
                              &key (base-path "/admin/cms") (csrf-token "") (manage-view t))
  (with-foreign-slices ((k-ptr k-len kind) (l-ptr l-len (or locale ""))
                        (b-ptr b-len (or base-path "")) (c-ptr c-len (or csrf-token "")))
    (%cms-request-list-page runtime op-id k-ptr k-len l-ptr l-len
                            b-ptr b-len c-ptr c-len (if manage-view 1 0))))

(defun cms-request-detail-page (runtime op-id kind record-id locale
                                &key (base-path "/admin/cms") (csrf-token "") (manage-view t))
  (with-foreign-slices ((k-ptr k-len kind) (r-ptr r-len record-id) (l-ptr l-len (or locale ""))
                        (b-ptr b-len (or base-path "")) (c-ptr c-len (or csrf-token "")))
    (%cms-request-detail-page runtime op-id k-ptr k-len r-ptr r-len l-ptr l-len
                              b-ptr b-len c-ptr c-len (if manage-view 1 0))))

(defun cms-request-execute-command (runtime op-id kind payload)
  (with-utf8-foreign-slice (k-ptr k-len kind)
    (with-bytes-foreign-slice (p-ptr p-len payload)
      (%cms-request-execute-command runtime op-id k-ptr k-len p-ptr p-len))))

(defun cms-request-media-resolve (runtime op-id kind payload)
  (with-utf8-foreign-slice (k-ptr k-len kind)
    (with-bytes-foreign-slice (p-ptr p-len payload)
      (%cms-request-media-resolve runtime op-id k-ptr k-len p-ptr p-len))))

(defun cms-complete-capability-call (runtime call-id status payload)
  (with-bytes-foreign-slice (p-ptr p-len payload)
    (%cms-complete-capability-call runtime call-id status p-ptr p-len)))

(defun cms-pending-capability-details (runtime call-id
                                       &key (kind-capacity 0) (payload-capacity 0) (payload-as-string nil))
  (cffi:with-foreign-object (out-ck :uint32)
    (setf (cffi:mem-ref out-ck :uint32) 0)
    (multiple-value-bind (status resource-kind payload)
        (call-with-two-resizable-outs
         (lambda (k-ptr k-cap k-len p-ptr p-cap p-len)
           (%cms-pending-capability-details
            runtime call-id out-ck k-ptr k-cap k-len p-ptr p-cap p-len))
         :first-string t
         :second-string payload-as-string
         :initial-cap1 kind-capacity
         :initial-cap2 payload-capacity)
      (if (= status +mandrill-status-ok+)
          (values status (cffi:mem-ref out-ck :uint32) resource-kind payload)
          (values status 0 nil nil)))))

;; Content, Shortcodes, Attachments, Media, Localization, Authoring -----------

(defun cms-sanitize-html (runtime raw-html &key (capacity 0))
  (%cms-call-1->str #'%cms-sanitize-html runtime raw-html capacity))

(defun cms-storage-columns-for-format (runtime format body &key (capacity 0))
  (%cms-call-2->str #'%cms-storage-columns-for-format runtime format body capacity))

(defun cms-source-from-stored-fields (runtime markdown org &key (capacity 0))
  (%cms-call-2->str #'%cms-source-from-stored-fields runtime (or markdown "") (or org "") capacity))

(defun cms-render-shortcodes (runtime text &key (targets-json "") (capacity 0))
  (%cms-call-2->str #'%cms-render-shortcodes runtime text targets-json capacity))

(defun cms-resolve-asset-url (runtime base-url path &key (capacity 0))
  (%cms-call-2->str #'%cms-resolve-asset-url runtime base-url path capacity))

(defun cms-slugify (runtime title max-chars &key (capacity 0))
  (with-utf8-foreign-slice (t-ptr t-len title)
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%cms-slugify runtime t-ptr t-len max-chars out-ptr out-cap out-len)))))

(defun cms-normalize-attachments (runtime inputs-json action &key (asset-id "") (role "") (capacity 0))
  (with-foreign-slices ((i-ptr i-len inputs-json) (a-ptr a-len action)
                        (id-ptr id-len (or asset-id "")) (r-ptr r-len (or role "")))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%cms-normalize-attachments runtime i-ptr i-len a-ptr a-len id-ptr id-len r-ptr r-len
                                    out-ptr out-cap out-len)))))

(defun cms-media-shortcode (runtime asset-id &key (role "") (capacity 0))
  (%cms-call-2->str #'%cms-media-shortcode runtime asset-id role capacity))

(defun cms-content-media-from-attachments (runtime attachments-json &key (capacity 0))
  (%cms-call-1->str #'%cms-content-media-from-attachments runtime attachments-json capacity))

(defun cms-collect-localized-drafts (runtime form-json locales-csv field-prefix
                                     &key (is-content nil) (capacity 0))
  (with-foreign-slices ((f-ptr f-len form-json) (l-ptr l-len locales-csv) (p-ptr p-len field-prefix))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%cms-collect-localized-drafts runtime f-ptr f-len l-ptr l-len p-ptr p-len
                                       (if is-content 1 0) out-ptr out-cap out-len)))))

(defun cms-serialize-localized-descriptions (runtime drafts-json &key (capacity 0))
  (%cms-call-1->str #'%cms-serialize-localized-descriptions runtime drafts-json capacity))

(defun cms-parse-localized-descriptions (runtime locales-csv raw-json &key (capacity 0))
  (%cms-call-2->str #'%cms-parse-localized-descriptions runtime locales-csv raw-json capacity))

(defun cms-parse-authoring-fields-json (runtime raw &key (capacity 0))
  (%cms-call-1->str #'%cms-parse-authoring-fields-json runtime raw capacity))

(defun cms-build-authoring-sse-patch (runtime payload-json &key (capacity 0))
  (%cms-call-1->str #'%cms-build-authoring-sse-patch runtime payload-json capacity))

;; Queries, Filters, Relations, Validation & Actions --------------------------

(defun cms-tokenize-search (runtime query &key (max-tokens 0) (capacity 0))
  (with-utf8-foreign-slice (q-ptr q-len query)
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%cms-tokenize-search runtime q-ptr q-len max-tokens out-ptr out-cap out-len)))))

(defun cms-filter-toggle-url (runtime current-url filter-key filter-param filter-mode value
                              &key (reset-page t) (capacity 0))
  (with-foreign-slices ((u-ptr u-len current-url) (k-ptr k-len filter-key)
                        (p-ptr p-len filter-param) (m-ptr m-len filter-mode) (v-ptr v-len value))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%cms-filter-toggle-url runtime u-ptr u-len k-ptr k-len p-ptr p-len m-ptr m-len v-ptr v-len
                                (if reset-page 1 0) out-ptr out-cap out-len)))))

(defun cms-parse-relation-selection (runtime kind relation-name raw-token &key (capacity 0))
  (%cms-call-3->str #'%cms-parse-relation-selection runtime kind relation-name raw-token capacity))

(defun cms-validate-relation-rows (runtime kind relation-name payload-json &key (capacity 0))
  (%cms-call-3->str #'%cms-validate-relation-rows runtime kind relation-name payload-json capacity))

(defun cms-validate-builtin-contract (runtime selector payload-json &key (capacity 0))
  (%cms-call-2->str #'%cms-validate-builtin-contract runtime selector payload-json capacity))

(defun cms-resolve-actions (runtime kind mode &key (locale "") (capacity 0))
  (%cms-call-3->str #'%cms-resolve-actions runtime kind mode locale capacity))

;; Temporal & SEO / Sitemaps --------------------------------------------------

(defun cms-validate-timezone (runtime tz &key (capacity 0))
  (%cms-call-1->str #'%cms-validate-timezone runtime tz capacity))

(defun cms-normalize-datetime (runtime datetime-str tz &key (utc-capacity 0) (tz-capacity 0))
  (with-foreign-slices ((d-ptr d-len datetime-str) (t-ptr t-len tz))
    (call-with-two-resizable-outs
     (lambda (u-ptr u-cap u-len z-ptr z-cap z-len)
       (%cms-normalize-datetime runtime d-ptr d-len t-ptr t-len
                                u-ptr u-cap u-len z-ptr z-cap z-len))
     :first-string t :second-string t
     :initial-cap1 utc-capacity :initial-cap2 tz-capacity)))

(defun cms-format-unix-timestamp (runtime unix-secs tz &key (include-time t) (iso-date nil) (capacity 0))
  (with-utf8-foreign-slice (t-ptr t-len tz)
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%cms-format-unix-timestamp runtime unix-secs t-ptr t-len
                                    (if include-time 1 0) (if iso-date 1 0)
                                    out-ptr out-cap out-len)))))

(defun cms-format-localized-datetime (runtime datetime-str tz &key (capacity 0))
  (%cms-call-2->str #'%cms-format-localized-datetime runtime datetime-str tz capacity))

(defun cms-format-localized-date-short (runtime datetime-str tz &key (capacity 0))
  (%cms-call-2->str #'%cms-format-localized-date-short runtime datetime-str tz capacity))

(defun cms-normalize-duration (runtime raw-value &key (capacity 0))
  (%cms-call-1->str #'%cms-normalize-duration runtime raw-value capacity))

(defun cms-temporal-status (runtime start-rfc3339 duration-raw now-unix-secs &key (capacity 0))
  (with-foreign-slices ((s-ptr s-len start-rfc3339) (d-ptr d-len duration-raw))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%cms-temporal-status runtime s-ptr s-len d-ptr d-len now-unix-secs
                              out-ptr out-cap out-len)))))

(defun cms-build-canonical-url (runtime origin path &key query (capacity 0))
  (with-foreign-slices ((o-ptr o-len origin) (p-ptr p-len path))
    (with-header-pairs (q-ptr q-count query)
      (call-with-resizable-out-string capacity
        (lambda (out-ptr out-cap out-len)
          (%cms-build-canonical-url runtime o-ptr o-len p-ptr p-len q-ptr q-count
                                    out-ptr out-cap out-len))))))

(defun cms-render-seo-head (runtime title description origin
                            &key (locales-csv "") (default-locale "") (path-suffix "/") (capacity 0))
  (with-foreign-slices ((t-ptr t-len title) (d-ptr d-len description)
                        (o-ptr o-len origin) (l-ptr l-len (or locales-csv ""))
                        (dl-ptr dl-len (or default-locale "")) (ps-ptr ps-len (or path-suffix "")))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%cms-render-seo-head runtime t-ptr t-len d-ptr d-len o-ptr o-len
                              l-ptr l-len dl-ptr dl-len ps-ptr ps-len
                              out-ptr out-cap out-len)))))

(defun cms-render-seo-head-full (runtime props-json &key (capacity 0))
  (%cms-call-1->str #'%cms-render-seo-head-full runtime props-json capacity))

(defun cms-build-json-ld (runtime kind payload-json &key (capacity 0))
  (%cms-call-2->str #'%cms-build-json-ld runtime kind payload-json capacity))

(defun cms-filtered-list-seo (runtime kind payload-json &key (capacity 0))
  (%cms-call-2->str #'%cms-filtered-list-seo runtime kind payload-json capacity))

(defun cms-build-sitemap-xml (runtime origin paths-csv &key (lastmod "") (capacity 0))
  (%cms-call-3->str #'%cms-build-sitemap-xml runtime origin paths-csv lastmod capacity))

(defun cms-build-sitemap-entries-xml (runtime entries-json &key (capacity 0))
  (%cms-call-1->str #'%cms-build-sitemap-entries-xml runtime entries-json capacity))

(defun cms-build-sitemap-index-xml (runtime origin max-entries &key (capacity 0))
  (with-utf8-foreign-slice (o-ptr o-len origin)
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%cms-build-sitemap-index-xml runtime o-ptr o-len max-entries out-ptr out-cap out-len)))))

;; Binary C-ABI Form Schema Registration (`MandrillCmsFormFieldSpec`) ----------

(defun cms-set-resource-form-schema (runtime kind fields)
  "Register ordered per-field form widget specs for CMS resource KIND."
  (let ((count (length fields))
        (allocs nil))
    (labels ((alloc-utf8 (str)
               (let* ((s (or str ""))
                      (octets (sb-ext:string-to-octets s :external-format :utf-8))
                      (n (length octets)))
                 (if (zerop n)
                     (values (cffi:null-pointer) 0)
                     (let ((buf (cffi:foreign-alloc :uint8 :count n)))
                       (push buf allocs)
                       (loop :for i :from 0 :below n :do
                         (setf (cffi:mem-aref buf :uint8 i) (aref octets i)))
                       (values buf n)))))
             (set-slice! (entry slot str)
               (multiple-value-bind (ptr len) (alloc-utf8 str)
                 (let ((sl (cffi:foreign-slot-pointer
                            entry '(:struct mandrill-cms-form-field-spec) slot)))
                   (setf (cffi:foreign-slot-value sl '(:struct mandrill-borrowed-slice) 'data) ptr
                         (cffi:foreign-slot-value sl '(:struct mandrill-borrowed-slice) 'length) len))))
             (alloc-options (opts)
               (let ((n (length opts)))
                 (if (zerop n)
                     (values (cffi:null-pointer) 0)
                     (let ((arr (cffi:foreign-alloc '(:struct mandrill-header-pair) :count n)))
                       (push arr allocs)
                       (loop :for idx :from 0
                             :for pair :in opts
                             :do (let ((item (cffi:mem-aptr arr '(:struct mandrill-header-pair) idx)))
                                   (multiple-value-bind (vp vl) (alloc-utf8 (car pair))
                                     (let ((sl (cffi:foreign-slot-pointer
                                                item '(:struct mandrill-header-pair) 'name)))
                                       (setf (cffi:foreign-slot-value sl '(:struct mandrill-borrowed-slice) 'data) vp
                                             (cffi:foreign-slot-value sl '(:struct mandrill-borrowed-slice) 'length) vl)))
                                   (multiple-value-bind (lp ll) (alloc-utf8 (cdr pair))
                                     (let ((sl (cffi:foreign-slot-pointer
                                                item '(:struct mandrill-header-pair) 'value)))
                                       (setf (cffi:foreign-slot-value sl '(:struct mandrill-borrowed-slice) 'data) lp
                                             (cffi:foreign-slot-value sl '(:struct mandrill-borrowed-slice) 'length) ll)))))
                       (values arr n))))))
      (unwind-protect
           (with-utf8-foreign-slice (k-ptr k-len kind)
             (if (zerop count)
                 (%cms-set-resource-form-schema runtime k-ptr k-len (cffi:null-pointer) 0)
                 (let ((arr (cffi:foreign-alloc '(:struct mandrill-cms-form-field-spec) :count count)))
                   (push arr allocs)
                   (loop :for idx :from 0
                         :for f :in fields
                         :do (let ((entry (cffi:mem-aptr arr '(:struct mandrill-cms-form-field-spec) idx)))
                               (set-slice! entry 'section-key         (getf f :section-key ""))
                               (set-slice! entry 'section-title       (getf f :section-title ""))
                               (set-slice! entry 'section-description (getf f :section-description ""))
                               (set-slice! entry 'key                 (getf f :key ""))
                               (set-slice! entry 'field-kind          (getf f :field-kind ""))
                               (set-slice! entry 'name                (getf f :name ""))
                               (set-slice! entry 'input-id            (getf f :input-id ""))
                               (set-slice! entry 'label               (getf f :label ""))
                               (set-slice! entry 'placeholder         (getf f :placeholder ""))
                               (set-slice! entry 'help-text           (getf f :help-text ""))
                               (set-slice! entry 'description         (getf f :description ""))
                               (set-slice! entry 'secondary-name      (getf f :secondary-name ""))
                               (set-slice! entry 'secondary-id        (getf f :secondary-id ""))
                               (set-slice! entry 'default-value       (getf f :default-value ""))
                               (set-slice! entry 'secondary-value     (getf f :secondary-value ""))
                               (multiple-value-bind (optr olen) (alloc-options (getf f :options nil))
                                 (setf (cffi:foreign-slot-value entry '(:struct mandrill-cms-form-field-spec) 'options-ptr) optr
                                       (cffi:foreign-slot-value entry '(:struct mandrill-cms-form-field-spec) 'options-len) olen
                                       (cffi:foreign-slot-value entry '(:struct mandrill-cms-form-field-spec) 'rows) (or (getf f :rows) 0)
                                       (cffi:foreign-slot-value entry '(:struct mandrill-cms-form-field-spec) 'required) (if (getf f :required) 1 0)
                                       (cffi:foreign-slot-value entry '(:struct mandrill-cms-form-field-spec) 'reserved) 0
                                       (cffi:foreign-slot-value entry '(:struct mandrill-cms-form-field-spec) 'editor-sink-id) (or (getf f :editor-sink-id) 0)))))
                   (%cms-set-resource-form-schema runtime k-ptr k-len arr count))))
        (dolist (p allocs)
          (cffi:foreign-free p))))))

;; Phase R15b Full `crates/effect_cms` Platform C-ABI Bindings (16 new exports)

(def-rt-cfun "mandrill_cms_memory_stats" %cms-memory-stats
  ((runtime :pointer) (out-stats :pointer)))

(def-rt-cfun "mandrill_cms_platform_configure" %cms-platform-configure
  ((runtime :pointer) (config :pointer)))

(def-rt-cfun "mandrill_cms_access_check_resource" %cms-access-check-resource
  ((runtime :pointer) (req :pointer) (out-decision :pointer)))

(def-rt-cfun "mandrill_cms_dashboard_filter_resources" %cms-dashboard-filter-resources
  ((runtime :pointer) (req :pointer)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_validate_action_multi" %cms-validate-action-multi
  ((runtime :pointer)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (action-ptr :pointer) (action-len mandrill-usize)
   (payload-ptr :pointer) (payload-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_validate_relations_v2" %cms-validate-relations-v2
  ((runtime :pointer)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (rel-ptr :pointer) (rel-len mandrill-usize)
   (payload-ptr :pointer) (payload-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_route_set_resolve" %cms-route-set-resolve
  ((runtime :pointer) (req :pointer)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_execute_command_checked" %cms-execute-command-checked
  ((runtime :pointer)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (action-ptr :pointer) (action-len mandrill-usize)
   (payload-ptr :pointer) (payload-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_mutate_relations" %cms-mutate-relations
  ((runtime :pointer)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (rel-ptr :pointer) (rel-len mandrill-usize)
   (payload-ptr :pointer) (payload-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_media_promote_hero" %cms-media-promote-hero
  ((runtime :pointer)
   (attachments-ptr :pointer) (attachments-len mandrill-usize)
   (asset-id-ptr :pointer) (asset-id-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_media_validate_upload" %cms-media-validate-upload
  ((runtime :pointer) (spec :pointer)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_media_picker_query" %cms-media-picker-query
  ((runtime :pointer) (req :pointer)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_form_evaluate" %cms-form-evaluate
  ((runtime :pointer)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (payload-ptr :pointer) (payload-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_authoring_translate_key" %cms-authoring-translate-key
  ((runtime :pointer) (op-id :uint64)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (locale-ptr :pointer) (locale-len mandrill-usize)
   (key-ptr :pointer) (key-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_render_shortcodes_prepared" %cms-render-shortcodes-prepared
  ((runtime :pointer)
   (payload-ptr :pointer) (payload-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_dashboard_summary" %cms-dashboard-summary
  ((runtime :pointer) (req :pointer)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

;; CL Mirror Structs (Phase R15b) ---------------------------------------------

(defstruct cms-memory-stats
  (reserved-bytes            0 :type (unsigned-byte 64))
  (committed-bytes           0 :type (unsigned-byte 64))
  (active-payload-bytes      0 :type (unsigned-byte 64))
  (active-backing-bytes      0 :type (unsigned-byte 64))
  (active-allocations        0 :type (unsigned-byte 64))
  (rejected-allocations      0 :type (unsigned-byte 64))
  (cms-prepared-demand-bytes 0 :type (unsigned-byte 64))
  (shortcode-demand-bytes    0 :type (unsigned-byte 64))
  (registered-resources      0 :type (unsigned-byte 32))
  (pending-capability-calls  0 :type (unsigned-byte 32))
  (prepared                  0 :type (unsigned-byte 32)))

(defstruct cms-platform-config
  (csrf-field-name          "_csrf"      :type string)
  (default-base-path        "/admin/cms" :type string)
  (default-dashboard-title  "Dashboard"  :type string)
  (unauthorized-message-key ""           :type string)
  (forbidden-message-key    ""           :type string)
  (freshness-week-secs      604800       :type (signed-byte 64))
  (freshness-month-secs     2592000      :type (signed-byte 64))
  (route-mode               +mandrill-cms-route-mode-split+ :type (unsigned-byte 32))
  (default-page-size        20           :type (unsigned-byte 32))
  (max-filter-values        0            :type (unsigned-byte 32))
  (max-query-segments       0            :type (unsigned-byte 32)))

(defstruct cms-access-check-request
  (kind                "" :type string)
  (user-id             "" :type string)
  (granted-permissions "" :type string)
  (submitted-csrf      "" :type string)
  (expected-csrf       "" :type string)
  (expected-revision   0  :type (unsigned-byte 64))
  (observed-revision   0  :type (unsigned-byte 64))
  (action              +mandrill-cms-access-view+ :type (unsigned-byte 32))
  (is-authenticated    nil)
  (is-managed          t)
  (require-csrf        nil)
  (flags               0  :type (unsigned-byte 32)))

(defstruct cms-access-decision
  (decision      0   :type (unsigned-byte 32))
  (http-status   0   :type (unsigned-byte 32))
  (allowed       nil)
  (requires-csrf nil))

(defstruct cms-dashboard-filter-request
  (user-id             "" :type string)
  (granted-permissions "" :type string)
  (locale              "" :type string)
  (base-path           "" :type string)
  (now-unix-secs       0  :type (signed-byte 64))
  (is-authenticated    nil))

(defstruct cms-route-resolve-request
  (kind        "" :type string)
  (surface     "" :type string)
  (record-id   "" :type string)
  (base-path   "" :type string)
  (locale      "" :type string)
  (route-mode  +mandrill-cms-route-mode-default+ :type (unsigned-byte 32))
  (manage-view t))

(defstruct cms-media-upload-spec
  (filename     "" :type string)
  (content-type "" :type string)
  (url          "" :type string)
  (kind         "" :type string)
  (source-kind  "" :type string)
  (provider     "" :type string)
  (size-bytes   0  :type (unsigned-byte 64))
  (max-bytes    0  :type (unsigned-byte 64)))

(defstruct cms-media-picker-query
  (search "" :type string)
  (kind   "" :type string)
  (status "" :type string)
  (sort   "" :type string)
  (limit  20 :type (signed-byte 64))
  (offset 0  :type (signed-byte 64)))

;; Public High-Level Wrappers (Phase R15b) ------------------------------------

(defun cms-memory-stats (runtime)
  "Snapshot `REGION_CMS` usage and prepared demand. Returns `(values status stats-or-nil)`."
  (cffi:with-foreign-object (raw '(:struct mandrill-cms-memory-stats))
    (let ((st (%cms-memory-stats runtime raw)))
      (if (= st +mandrill-status-ok+)
          (cffi:with-foreign-slots ((reserved-bytes committed-bytes active-payload-bytes
                                     active-backing-bytes active-allocations rejected-allocations
                                     cms-prepared-demand-bytes shortcode-demand-bytes
                                     registered-resources pending-capability-calls prepared)
                                    raw (:struct mandrill-cms-memory-stats))
            (values st (make-cms-memory-stats
                        :reserved-bytes reserved-bytes
                        :committed-bytes committed-bytes
                        :active-payload-bytes active-payload-bytes
                        :active-backing-bytes active-backing-bytes
                        :active-allocations active-allocations
                        :rejected-allocations rejected-allocations
                        :cms-prepared-demand-bytes cms-prepared-demand-bytes
                        :shortcode-demand-bytes shortcode-demand-bytes
                        :registered-resources registered-resources
                        :pending-capability-calls pending-capability-calls
                        :prepared prepared)))
          (values st nil)))))

(defun cms-platform-configure (runtime config)
  (with-foreign-slices ((cs-ptr cs-len (or (cms-platform-config-csrf-field-name config) ""))
                        (bp-ptr bp-len (or (cms-platform-config-default-base-path config) ""))
                        (dt-ptr dt-len (or (cms-platform-config-default-dashboard-title config) ""))
                        (uk-ptr uk-len (or (cms-platform-config-unauthorized-message-key config) ""))
                        (fk-ptr fk-len (or (cms-platform-config-forbidden-message-key config) "")))
    (cffi:with-foreign-object (raw '(:struct mandrill-cms-platform-config))
      (set-foreign-slots! raw mandrill-cms-platform-config
        (:slice csrf-field-name cs-ptr cs-len)
        (:slice default-base-path bp-ptr bp-len)
        (:slice default-dashboard-title dt-ptr dt-len)
        (:slice unauthorized-message-key uk-ptr uk-len)
        (:slice forbidden-message-key fk-ptr fk-len)
        (freshness-week-secs  (cms-platform-config-freshness-week-secs config))
        (freshness-month-secs (cms-platform-config-freshness-month-secs config))
        (route-mode           (cms-platform-config-route-mode config))
        (default-page-size    (cms-platform-config-default-page-size config))
        (max-filter-values    (cms-platform-config-max-filter-values config))
        (max-query-segments   (cms-platform-config-max-query-segments config)))
      (%cms-platform-configure runtime raw))))

(defun cms-access-check-resource (runtime req)
  "Check per-resource CMS access (auth, RBAC, TOCTOU, CSRF). Returns `(values status decision-or-nil)`."
  (with-foreign-slices ((k-ptr k-len (or (cms-access-check-request-kind req) ""))
                        (u-ptr u-len (or (cms-access-check-request-user-id req) ""))
                        (p-ptr p-len (or (cms-access-check-request-granted-permissions req) ""))
                        (sc-ptr sc-len (or (cms-access-check-request-submitted-csrf req) ""))
                        (ec-ptr ec-len (or (cms-access-check-request-expected-csrf req) "")))
    (cffi:with-foreign-object (raw '(:struct mandrill-cms-access-check-request))
      (cffi:with-foreign-object (out '(:struct mandrill-cms-access-decision))
        (set-foreign-slots! raw mandrill-cms-access-check-request
          (:slice kind k-ptr k-len)
          (:slice user-id u-ptr u-len)
          (:slice granted-permissions p-ptr p-len)
          (:slice submitted-csrf sc-ptr sc-len)
          (:slice expected-csrf ec-ptr ec-len)
          (expected-revision (cms-access-check-request-expected-revision req))
          (observed-revision (cms-access-check-request-observed-revision req))
          (action            (cms-access-check-request-action req))
          (is-authenticated  (if (cms-access-check-request-is-authenticated req) 1 0))
          (is-managed        (if (cms-access-check-request-is-managed req) 1 0))
          (require-csrf      (if (cms-access-check-request-require-csrf req) 1 0))
          (flags             (cms-access-check-request-flags req))
          (pad               0))
        (let ((st (%cms-access-check-resource runtime raw out)))
          (if (= st +mandrill-status-ok+)
              (cffi:with-foreign-slots ((decision http-status allowed requires-csrf)
                                        out (:struct mandrill-cms-access-decision))
                (values st (make-cms-access-decision
                            :decision decision
                            :http-status http-status
                            :allowed (not (zerop allowed))
                            :requires-csrf (not (zerop requires-csrf)))))
              (values st nil)))))))

(defun %with-cms-dashboard-filter-req (req fn)
  (with-foreign-slices ((u-ptr u-len (or (cms-dashboard-filter-request-user-id req) ""))
                        (p-ptr p-len (or (cms-dashboard-filter-request-granted-permissions req) ""))
                        (l-ptr l-len (or (cms-dashboard-filter-request-locale req) ""))
                        (b-ptr b-len (or (cms-dashboard-filter-request-base-path req) "")))
    (cffi:with-foreign-object (raw '(:struct mandrill-cms-dashboard-filter-request))
      (set-foreign-slots! raw mandrill-cms-dashboard-filter-request
        (:slice user-id u-ptr u-len)
        (:slice granted-permissions p-ptr p-len)
        (:slice locale l-ptr l-len)
        (:slice base-path b-ptr b-len)
        (now-unix-secs    (cms-dashboard-filter-request-now-unix-secs req))
        (is-authenticated (if (cms-dashboard-filter-request-is-authenticated req) 1 0))
        (pad              0))
      (funcall fn raw))))

(defun cms-dashboard-filter-resources (runtime req &key (capacity 0))
  (%with-cms-dashboard-filter-req req
    (lambda (raw)
      (call-with-resizable-out-string capacity
        (lambda (out-ptr out-cap out-len)
          (%cms-dashboard-filter-resources runtime raw out-ptr out-cap out-len))))))

(defun cms-validate-action-multi (runtime kind action payload-json &key (capacity 0))
  (%cms-call-3->str #'%cms-validate-action-multi runtime kind action payload-json capacity))

(defun cms-validate-relations-v2 (runtime kind relation-name payload-json &key (capacity 0))
  (%cms-call-3->str #'%cms-validate-relations-v2 runtime kind relation-name payload-json capacity))

(defun cms-route-set-resolve (runtime req &key (capacity 0))
  (with-foreign-slices ((k-ptr k-len (or (cms-route-resolve-request-kind req) ""))
                        (s-ptr s-len (or (cms-route-resolve-request-surface req) ""))
                        (r-ptr r-len (or (cms-route-resolve-request-record-id req) ""))
                        (b-ptr b-len (or (cms-route-resolve-request-base-path req) ""))
                        (l-ptr l-len (or (cms-route-resolve-request-locale req) "")))
    (cffi:with-foreign-object (raw '(:struct mandrill-cms-route-resolve-request))
      (set-foreign-slots! raw mandrill-cms-route-resolve-request
        (:slice kind k-ptr k-len)
        (:slice surface s-ptr s-len)
        (:slice record-id r-ptr r-len)
        (:slice base-path b-ptr b-len)
        (:slice locale l-ptr l-len)
        (route-mode  (cms-route-resolve-request-route-mode req))
        (manage-view (if (cms-route-resolve-request-manage-view req) 1 0)))
      (call-with-resizable-out-string capacity
        (lambda (out-ptr out-cap out-len)
          (%cms-route-set-resolve runtime raw out-ptr out-cap out-len))))))

(defun cms-execute-command-checked (runtime kind action payload-json &key (capacity 0))
  (%cms-call-3->str #'%cms-execute-command-checked runtime kind action payload-json capacity))

(defun cms-mutate-relations (runtime kind relation-name payload-json &key (capacity 0))
  (%cms-call-3->str #'%cms-mutate-relations runtime kind relation-name payload-json capacity))

(defun cms-media-promote-hero (runtime attachments-json asset-id &key (capacity 0))
  (%cms-call-2->str #'%cms-media-promote-hero runtime attachments-json asset-id capacity))

(defun cms-media-validate-upload (runtime spec &key (capacity 0))
  (with-foreign-slices ((fn-ptr fn-len (or (cms-media-upload-spec-filename spec) ""))
                        (ct-ptr ct-len (or (cms-media-upload-spec-content-type spec) ""))
                        (ur-ptr ur-len (or (cms-media-upload-spec-url spec) ""))
                        (kd-ptr kd-len (or (cms-media-upload-spec-kind spec) ""))
                        (sk-ptr sk-len (or (cms-media-upload-spec-source-kind spec) ""))
                        (pr-ptr pr-len (or (cms-media-upload-spec-provider spec) "")))
    (cffi:with-foreign-object (raw '(:struct mandrill-cms-media-upload-spec))
      (set-foreign-slots! raw mandrill-cms-media-upload-spec
        (:slice filename fn-ptr fn-len)
        (:slice content-type ct-ptr ct-len)
        (:slice url ur-ptr ur-len)
        (:slice kind kd-ptr kd-len)
        (:slice source-kind sk-ptr sk-len)
        (:slice provider pr-ptr pr-len)
        (size-bytes (cms-media-upload-spec-size-bytes spec))
        (max-bytes  (cms-media-upload-spec-max-bytes spec)))
      (call-with-resizable-out-string capacity
        (lambda (out-ptr out-cap out-len)
          (%cms-media-validate-upload runtime raw out-ptr out-cap out-len))))))

(defun cms-media-picker-query (runtime req &key (capacity 0))
  (with-foreign-slices ((s-ptr s-len (or (cms-media-picker-query-search req) ""))
                        (k-ptr k-len (or (cms-media-picker-query-kind req) ""))
                        (st-ptr st-len (or (cms-media-picker-query-status req) ""))
                        (so-ptr so-len (or (cms-media-picker-query-sort req) "")))
    (cffi:with-foreign-object (raw '(:struct mandrill-cms-media-picker-query))
      (set-foreign-slots! raw mandrill-cms-media-picker-query
        (:slice search s-ptr s-len)
        (:slice kind k-ptr k-len)
        (:slice status st-ptr st-len)
        (:slice sort so-ptr so-len)
        (limit  (cms-media-picker-query-limit req))
        (offset (cms-media-picker-query-offset req)))
      (call-with-resizable-out-string capacity
        (lambda (out-ptr out-cap out-len)
          (%cms-media-picker-query runtime raw out-ptr out-cap out-len))))))

(defun cms-form-evaluate (runtime kind payload-json &key (capacity 0))
  (%cms-call-2->str #'%cms-form-evaluate runtime kind payload-json capacity))

(defun cms-authoring-translate-key (runtime op-id kind locale key &key (capacity 0))
  (with-foreign-slices ((k-ptr k-len (or kind ""))
                        (l-ptr l-len (or locale ""))
                        (ky-ptr ky-len (or key "")))
    (if (zerop op-id)
        (call-with-resizable-out-string capacity
          (lambda (out-ptr out-cap out-len)
            (%cms-authoring-translate-key runtime 0 k-ptr k-len l-ptr l-len ky-ptr ky-len
                                          out-ptr out-cap out-len)))
        (values (%cms-authoring-translate-key runtime op-id k-ptr k-len l-ptr l-len ky-ptr ky-len
                                              (cffi:null-pointer) 0 (cffi:null-pointer))
                ""))))

(defun cms-render-shortcodes-prepared (runtime payload-json &key (capacity 0))
  (%cms-call-1->str #'%cms-render-shortcodes-prepared runtime payload-json capacity))

(defun cms-dashboard-summary (runtime req &key (capacity 0))
  (%with-cms-dashboard-filter-req req
    (lambda (raw)
      (call-with-resizable-out-string capacity
        (lambda (out-ptr out-cap out-len)
          (%cms-dashboard-summary runtime raw out-ptr out-cap out-len))))))
