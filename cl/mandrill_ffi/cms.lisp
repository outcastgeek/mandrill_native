;;;; CFFI bindings for `maud`-free `crates/effect_cms` (on `effect_html` + `@ui-sdk/web`):
;;;; Resource registration, reverse `CmsCapabilityCall` completion (zero Tokio->SBCL callbacks),
;;;; `SharedHtml` page overrides, `html5ever` HTML sanitization, IANA `chrono-tz` validation,
;;;; and canonical `@ui-sdk/web` page rendering.

(in-package #:mandrill-ffi)

;; Raw C-ABI Entrypoints (`c_api_data.rs`) ------------------------------------

(def-rt-cfun "mandrill_cms_register_resource" %cms-register-resource
  ((runtime :pointer) (spec :pointer)))

(def-rt-cfun "mandrill_cms_request_list_page" %cms-request-list-page
  ((runtime :pointer) (op-id :uint64)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (locale-ptr :pointer) (locale-len mandrill-usize)))

(def-rt-cfun "mandrill_cms_complete_capability_call" %cms-complete-capability-call
  ((runtime :pointer) (call-id :uint64) (status :int32)
   (payload-ptr :pointer) (payload-len mandrill-usize)))

(def-rt-cfun "mandrill_cms_set_page_override" %cms-set-page-override
  ((runtime :pointer) (kind-ptr :pointer) (kind-len mandrill-usize) (sink-id :uint64)))

(def-rt-cfun "mandrill_cms_sanitize_html" %cms-sanitize-html
  ((runtime :pointer) (raw-ptr :pointer) (raw-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_validate_timezone" %cms-validate-timezone
  ((runtime :pointer) (tz-ptr :pointer) (tz-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_render_canonical_page" %cms-render-canonical-page
  ((runtime :pointer)
   (kind-ptr :pointer) (kind-len mandrill-usize) (page-kind :uint32)
   (title-ptr :pointer) (title-len mandrill-usize)
   (csrf-ptr :pointer) (csrf-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_pending_capability_details" %cms-pending-capability-details
  ((runtime :pointer) (call-id :uint64) (out-call-kind :pointer)
   (out-kind-ptr :pointer) (out-kind-cap mandrill-usize) (out-kind-len :pointer)
   (out-payload-ptr :pointer) (out-payload-cap mandrill-usize) (out-payload-len :pointer)))

(def-rt-cfun "mandrill_cms_list_synced_permissions" %cms-list-synced-permissions
  ((runtime :pointer) (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_build_canonical_url" %cms-build-canonical-url
  ((runtime :pointer)
   (origin-ptr :pointer) (origin-len mandrill-usize)
   (path-ptr :pointer) (path-len mandrill-usize)
   (query-ptr :pointer) (query-count mandrill-usize)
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

(def-rt-cfun "mandrill_cms_render_seo_head" %cms-render-seo-head
  ((runtime :pointer)
   (title-ptr :pointer) (title-len mandrill-usize)
   (desc-ptr :pointer) (desc-len mandrill-usize)
   (origin-ptr :pointer) (origin-len mandrill-usize)
   (locales-csv-ptr :pointer) (locales-csv-len mandrill-usize)
   (default-locale-ptr :pointer) (default-locale-len mandrill-usize)
   (path-suffix-ptr :pointer) (path-suffix-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_build_sitemap_xml" %cms-build-sitemap-xml
  ((runtime :pointer)
   (origin-ptr :pointer) (origin-len mandrill-usize)
   (paths-csv-ptr :pointer) (paths-csv-len mandrill-usize)
   (lastmod-ptr :pointer) (lastmod-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_cms_set_document_layout" %cms-set-document-layout
  ((runtime :pointer)
   (lang-ptr :pointer) (lang-len mandrill-usize)
   (site-name-ptr :pointer) (site-name-len mandrill-usize)))

(def-rt-cfun "mandrill_cms_clear_page_override" %cms-clear-page-override
  ((runtime :pointer)
   (kind-ptr :pointer) (kind-len mandrill-usize) (page-kind :uint32)))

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

(defun cms-request-list-page (runtime op-id kind locale)
  (with-foreign-slices ((k-ptr k-len kind) (l-ptr l-len locale))
    (%cms-request-list-page runtime op-id k-ptr k-len l-ptr l-len)))

(defun cms-complete-capability-call (runtime call-id status payload)
  (with-bytes-foreign-slice (p-ptr p-len payload)
    (%cms-complete-capability-call runtime call-id status p-ptr p-len)))

(defun cms-set-page-override (runtime kind sink-id)
  (with-utf8-foreign-slice (k-ptr k-len kind) (%cms-set-page-override runtime k-ptr k-len sink-id)))

(defun cms-sanitize-html (runtime raw-html &key (capacity 0))
  (with-utf8-foreign-slice (r-ptr r-len raw-html)
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%cms-sanitize-html runtime r-ptr r-len out-ptr out-cap out-len)))))

(defun cms-validate-timezone (runtime tz &key (capacity 0))
  (with-utf8-foreign-slice (tz-ptr tz-len tz)
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%cms-validate-timezone runtime tz-ptr tz-len out-ptr out-cap out-len)))))

(defun cms-render-canonical-page (runtime kind page-kind title csrf-token &key (capacity 0))
  (with-foreign-slices ((k-ptr k-len kind) (t-ptr t-len title) (c-ptr c-len csrf-token))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%cms-render-canonical-page runtime k-ptr k-len page-kind
                                    t-ptr t-len c-ptr c-len out-ptr out-cap out-len)))))

(defun cms-pending-capability-details (runtime call-id
                                       &key (kind-capacity 0) (payload-capacity 0) (payload-as-string nil))
  "Inspect a pending reverse `CmsCapabilityCall`. Returns `(values status call-kind resource-kind payload)`."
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

(defun cms-list-synced-permissions (runtime &key (capacity 0))
  "List all synced RBAC permissions (`<prefix>:{view,create,edit,delete}`) newline-delimited."
  (call-with-resizable-out-string capacity
    (lambda (out-ptr out-cap out-len)
      (%cms-list-synced-permissions runtime out-ptr out-cap out-len))))

(defun cms-build-canonical-url (runtime origin path &key query (capacity 0))
  "Build an RFC 3986 percent-encoded canonical URL from ORIGIN, PATH, and optional QUERY pairs."
  (with-foreign-slices ((o-ptr o-len origin) (p-ptr p-len path))
    (with-header-pairs (q-ptr q-count query)
      (call-with-resizable-out-string capacity
        (lambda (out-ptr out-cap out-len)
          (%cms-build-canonical-url runtime o-ptr o-len p-ptr p-len q-ptr q-count
                                    out-ptr out-cap out-len))))))

(defun cms-normalize-datetime (runtime datetime-str tz &key (utc-capacity 0) (tz-capacity 0))
  "Normalize form date/time + IANA zone into `(values status utc-rfc3339 canonical-iana-zone)`."
  (with-foreign-slices ((d-ptr d-len datetime-str) (t-ptr t-len tz))
    (call-with-two-resizable-outs
     (lambda (u-ptr u-cap u-len z-ptr z-cap z-len)
       (%cms-normalize-datetime runtime d-ptr d-len t-ptr t-len
                                u-ptr u-cap u-len z-ptr z-cap z-len))
     :first-string t
     :second-string t
     :initial-cap1 utc-capacity
     :initial-cap2 tz-capacity)))

(defun cms-format-unix-timestamp (runtime unix-secs tz &key (include-time t) (iso-date nil) (capacity 0))
  "Format UNIX-SECS in explicit IANA TZ via `effect_cms::temporal`."
  (with-utf8-foreign-slice (t-ptr t-len tz)
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%cms-format-unix-timestamp runtime unix-secs t-ptr t-len
                                    (if include-time 1 0) (if iso-date 1 0)
                                    out-ptr out-cap out-len)))))

(defun cms-format-localized-datetime (runtime datetime-str tz &key (capacity 0))
  "Format stored DATETIME-STR localized for IANA zone TZ via `effect_cms::temporal`."
  (with-foreign-slices ((d-ptr d-len datetime-str) (t-ptr t-len tz))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%cms-format-localized-datetime runtime d-ptr d-len t-ptr t-len out-ptr out-cap out-len)))))

(defun cms-render-seo-head (runtime title description origin
                            &key (locales-csv "") (default-locale "") (path-suffix "/") (capacity 0))
  "Render `effect_cms::seo::seo_head` HTML tags with optional comma-separated `hreflang` locales."
  (with-foreign-slices ((t-ptr t-len title)
                        (d-ptr d-len description)
                        (o-ptr o-len origin)
                        (l-ptr l-len (or locales-csv ""))
                        (dl-ptr dl-len (or default-locale ""))
                        (ps-ptr ps-len (or path-suffix "")))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%cms-render-seo-head runtime t-ptr t-len d-ptr d-len o-ptr o-len
                              l-ptr l-len dl-ptr dl-len ps-ptr ps-len
                              out-ptr out-cap out-len)))))

(defun cms-build-sitemap-xml (runtime origin paths-csv &key (lastmod "") (capacity 0))
  "Build an XML-escaped Sitemap 0.9 document for comma-separated PATHS-CSV under ORIGIN."
  (with-foreign-slices ((o-ptr o-len origin)
                        (p-ptr p-len paths-csv)
                        (lm-ptr lm-len (or lastmod "")))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%cms-build-sitemap-xml runtime o-ptr o-len p-ptr p-len lm-ptr lm-len
                                out-ptr out-cap out-len)))))

(defun cms-set-document-layout (runtime lang site-name)
  "Install or clear an outer HTML5 document layout around `effect_cms` pages (empty LANG clears)."
  (with-foreign-slices ((l-ptr l-len (or lang "")) (s-ptr s-len (or site-name "")))
    (%cms-set-document-layout runtime l-ptr l-len s-ptr s-len)))

(defun cms-clear-page-override (runtime kind page-kind)
  "Clear a previously registered per-page `SharedHtml` override (`+mandrill-cms-page-*+`)."
  (with-utf8-foreign-slice (k-ptr k-len kind)
    (%cms-clear-page-override runtime k-ptr k-len page-kind)))
