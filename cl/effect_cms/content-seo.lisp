;;;; cl/effect_cms/content-seo.lisp
;;;;
;;;; Complete Coalton bindings over `crates/effect_cms` domain engines:
;;;; - `content`: storage formats (`markdown`/`org`/`edn`), shortcodes (`callout`/`cta`/`link`),
;;;;   asset URL resolution, `slugify`
;;;; - `attachments` & `media::contentmedia`: attachment algebra, `[[media ...]]`, derived media/video
;;;; - `localization` & W13 `authoring`: localized drafts, description JSON, provider fence repair,
;;;;   Datastar SSE authoring translation patches
;;;; - `queries`, `validation`, `commands`: search tokens, filter toggle URLs, composite/polymorphic
;;;;   relation selection & row validation, builtin contracts, mode-filtered action resolution
;;;; - `seo`: full `SEOProps` head, Schema.org JSON-LD (`object`/`collection`/`item_list`/
;;;;   `collection_blocks`/`video`), filtered-list SEO, rich sitemap entries & `<sitemapindex>`
;;;; - `temporal`: short localized dates, duration normalization/breakdown, temporal status

(in-package #:effect-cms)

(coalton-toplevel

  ;; 1. Content Formats, Shortcodes, Assets, & Slugify -------------------------

  (declare cms-storage-columns-for-format ((eff:HasCms :r) => String * String -> (eff:Effect :r CmsError String)))
  (define (cms-storage-columns-for-format fmt body)
    "Normalize content format (`markdown`/`org`/`edn`) and compute stored columns JSON."
    (%cms-ffi "cms-storage-columns-for-format"
      (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw fmt body)
                     (rt:ffi-result (ffi:cms-storage-columns-for-format rt-raw fmt body :capacity 0))))))

  (declare cms-source-from-stored-fields ((eff:HasCms :r) => (Optional String) * (Optional String) -> (eff:Effect :r CmsError String)))
  (define (cms-source-from-stored-fields markdown-col org-col)
    "Reconstruct `{format, source}` JSON from stored `content_markdown` and `content_org` columns."
    (let ((md  (eff:opt-or "" markdown-col))
          (org (eff:opt-or "" org-col)))
      (%cms-ffi "cms-source-from-stored-fields"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw md org)
                       (rt:ffi-result (ffi:cms-source-from-stored-fields rt-raw md org :capacity 0)))))))

  (declare cms-render-shortcodes ((eff:HasCms :r) => String * eff:JsonValue -> (eff:Effect :r CmsError String)))
  (define (cms-render-shortcodes text link-targets)
    "Expand `[[callout ...]]`, `[[cta ...]]`, and `[[link ...]]` shortcodes into safe HTML."
    (do
      (targets-json <- (%cms-encode-json link-targets))
      (%cms-ffi "cms-render-shortcodes"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw text targets-json)
                       (rt:ffi-result (ffi:cms-render-shortcodes rt-raw text :targets-json targets-json :capacity 0)))))))

  (declare cms-resolve-asset-url ((eff:HasCms :r) => String * String -> (eff:Effect :r CmsError String)))
  (define (cms-resolve-asset-url base-url path)
    "Resolve a content asset URL against `base-url`."
    (%cms-ffi "cms-resolve-asset-url"
      (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw base-url path)
                     (rt:ffi-result (ffi:cms-resolve-asset-url rt-raw base-url path :capacity 0))))))

  (declare cms-slugify ((eff:HasCms :r) => String * UFix -> (eff:Effect :r CmsError String)))
  (define (cms-slugify title max-chars)
    "Slugify `title` enforcing an explicit positive `max-chars` length limit."
    (do
      (eff:require (> max-chars 0) (CmsInvalidArg "cms-slugify: max-chars must be >= 1"))
      (%cms-ffi "cms-slugify"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw title max-chars)
                       (rt:ffi-result (ffi:cms-slugify rt-raw title max-chars :capacity 0)))))))

  ;; 2. Attachments & `media::contentmedia` ------------------------------------

  (declare cms-normalize-attachments ((eff:HasCms :r) => eff:JsonValue * String * String * String -> (eff:Effect :r CmsError String)))
  (define (cms-normalize-attachments inputs action asset-id role)
    "Run attachment algebra (`dedupe`, `attach`, `promote`, `remove`) over typed JSON inputs."
    (do
      (inputs-json <- (%cms-encode-json inputs))
      (%cms-ffi "cms-normalize-attachments"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw inputs-json action asset-id role)
                       (rt:ffi-result
                        (ffi:cms-normalize-attachments rt-raw inputs-json action
                                                       :asset-id asset-id :role role :capacity 0)))))))

  (declare cms-media-shortcode ((eff:HasCms :r) => String * String -> (eff:Effect :r CmsError String)))
  (define (cms-media-shortcode asset-id role)
    "Build a canonical `[[media ...]]` shortcode."
    (do
      (eff:require (not (eff:str-blank? asset-id)) (CmsInvalidArg "cms-media-shortcode: asset-id must not be empty"))
      (%cms-ffi "cms-media-shortcode"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw asset-id role)
                       (rt:ffi-result (ffi:cms-media-shortcode rt-raw asset-id :role role :capacity 0)))))))

  (declare cms-content-media-from-attachments ((eff:HasCms :r) => eff:JsonValue -> (eff:Effect :r CmsError String)))
  (define (cms-content-media-from-attachments attachments)
    "Derive `ContentMediaItem[]` and primary `ContentVideo` JSON from attachment items."
    (do
      (att-json <- (%cms-encode-json attachments))
      (%cms-ffi "cms-content-media-from-attachments"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw att-json)
                       (rt:ffi-result (ffi:cms-content-media-from-attachments rt-raw att-json :capacity 0)))))))

  ;; 3. Localization Drafts & W13 Authoring Translation ------------------------

  (declare cms-collect-localized-drafts
           ((eff:HasCms :r) => eff:JsonValue * (List String) * String * Boolean -> (eff:Effect :r CmsError String)))
  (define (cms-collect-localized-drafts form-values locales field-prefix is-content?)
    "Extract localized text or content drafts from submitted form values across `locales`."
    (let ((locales-csv (%join-csv locales)))
      (do
        (form-json <- (%cms-encode-json form-values))
        (%cms-ffi "cms-collect-localized-drafts"
          (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw form-json locales-csv field-prefix is-content?)
                         (rt:ffi-result
                          (ffi:cms-collect-localized-drafts rt-raw form-json locales-csv field-prefix
                                                            :is-content is-content? :capacity 0))))))))

  (declare cms-serialize-localized-descriptions ((eff:HasCms :r) => eff:JsonValue -> (eff:Effect :r CmsError String)))
  (define (cms-serialize-localized-descriptions drafts)
    "Serialize localized text drafts into compact canonical description JSON."
    (do
      (drafts-json <- (%cms-encode-json drafts))
      (%cms-ffi "cms-serialize-localized-descriptions"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw drafts-json)
                       (rt:ffi-result (ffi:cms-serialize-localized-descriptions rt-raw drafts-json :capacity 0)))))))

  (declare cms-parse-localized-descriptions ((eff:HasCms :r) => (List String) * String -> (eff:Effect :r CmsError String)))
  (define (cms-parse-localized-descriptions locales raw-json)
    "Parse stored description JSON into ordered localized drafts across `locales`."
    (let ((locales-csv (%join-csv locales)))
      (%cms-ffi "cms-parse-localized-descriptions"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw locales-csv raw-json)
                       (rt:ffi-result (ffi:cms-parse-localized-descriptions rt-raw locales-csv raw-json :capacity 0)))))))

  (declare cms-parse-authoring-fields-json ((eff:HasCms :r) => String -> (eff:Effect :r CmsError String)))
  (define (cms-parse-authoring-fields-json raw)
    "Parse provider-returned authoring translation JSON (stripping Markdown fences & repairing escapes)."
    (%cms-ffi "cms-parse-authoring-fields-json"
      (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw raw)
                     (rt:ffi-result (ffi:cms-parse-authoring-fields-json rt-raw raw :capacity 0))))))

  (declare cms-build-authoring-sse-patch ((eff:HasCms :r) => eff:JsonValue -> (eff:Effect :r CmsError String)))
  (define (cms-build-authoring-sse-patch payload)
    "Build a Datastar v1 SSE authoring translation patch (`status`/`failure`/`unavailable`/`translated`)."
    (do
      (payload-json <- (%cms-encode-json payload))
      (%cms-ffi "cms-build-authoring-sse-patch"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw payload-json)
                       (rt:ffi-result (ffi:cms-build-authoring-sse-patch rt-raw payload-json :capacity 0)))))))

  ;; 4. Queries, Filters, Relations, Validation Contracts & Actions ------------

  (declare cms-tokenize-search ((eff:HasCms :r) => String * UFix -> (eff:Effect :r CmsError String)))
  (define (cms-tokenize-search query max-tokens)
    "Tokenize a search query string (0 for unbounded) into JSON string array."
    (%cms-ffi "cms-tokenize-search"
      (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw query max-tokens)
                     (rt:ffi-result (ffi:cms-tokenize-search rt-raw query :max-tokens max-tokens :capacity 0))))))

  (declare cms-filter-toggle-url
           ((eff:HasCms :r) => String * String * String * String * String * Boolean -> (eff:Effect :r CmsError String)))
  (define (cms-filter-toggle-url current-url filter-key filter-param filter-mode value reset-page?)
    "Compute a toggled filter URL (`single` or `multi_all`) preserving unrelated query parameters."
    (%cms-ffi "cms-filter-toggle-url"
      (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw current-url filter-key filter-param filter-mode value reset-page?)
                     (rt:ffi-result
                      (ffi:cms-filter-toggle-url rt-raw current-url filter-key filter-param filter-mode value
                                                 :reset-page reset-page? :capacity 0))))))

  (declare cms-parse-relation-selection ((eff:HasCms :r) => String * String * String -> (eff:Effect :r CmsError String)))
  (define (cms-parse-relation-selection kind relation-name raw-token)
    "Parse a composite or polymorphic relation selection token against a registered relation."
    (%cms-ffi "cms-parse-relation-selection"
      (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw kind relation-name raw-token)
                     (rt:ffi-result (ffi:cms-parse-relation-selection rt-raw kind relation-name raw-token :capacity 0))))))

  (declare cms-validate-relation-rows ((eff:HasCms :r) => String * String * eff:JsonValue -> (eff:Effect :r CmsError String)))
  (define (cms-validate-relation-rows kind relation-name payload)
    "Validate submitted relation rows against the registered `ResourceRelationDescriptor`."
    (do
      (payload-json <- (%cms-encode-json payload))
      (%cms-ffi "cms-validate-relation-rows"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw kind relation-name payload-json)
                       (rt:ffi-result (ffi:cms-validate-relation-rows rt-raw kind relation-name payload-json :capacity 0)))))))

  (declare cms-validate-builtin-contract ((eff:HasCms :r) => String * eff:JsonValue -> (eff:Effect :r CmsError String)))
  (define (cms-validate-builtin-contract selector payload)
    "Validate a JSON payload against a built-in `effect_cms::validation` contract selector."
    (do
      (payload-json <- (%cms-encode-json payload))
      (%cms-ffi "cms-validate-builtin-contract"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw selector payload-json)
                       (rt:ffi-result (ffi:cms-validate-builtin-contract rt-raw selector payload-json :capacity 0)))))))

  (declare cms-resolve-actions ((eff:HasCms :r) => String * String * String -> (eff:Effect :r CmsError String)))
  (define (cms-resolve-actions kind mode locale)
    "Resolve mode-filtered `SubmitActionVM` buttons (auto-adding `translate` when localized widgets declared)."
    (%cms-ffi "cms-resolve-actions"
      (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw kind mode locale)
                     (rt:ffi-result (ffi:cms-resolve-actions rt-raw kind mode :locale locale :capacity 0))))))

  ;; 5. Extended Temporal (Short Date, Durations, Temporal Status) -------------

  (declare cms-format-localized-date-short ((eff:HasCms :r) => String * String -> (eff:Effect :r CmsError String)))
  (define (cms-format-localized-date-short datetime-str tz)
    "Format stored `datetime-str` as a short localized date for IANA timezone `tz`."
    (do
      (eff:require (not (eff:str-blank? datetime-str)) (CmsInvalidArg "cms-format-localized-date-short: datetime must not be empty"))
      (eff:require (not (eff:str-blank? tz)) (CmsInvalidArg "cms-format-localized-date-short: timezone must not be empty"))
      (%cms-ffi "cms-format-localized-date-short"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw datetime-str tz)
                       (rt:ffi-result (ffi:cms-format-localized-date-short rt-raw datetime-str tz :capacity 0)))))))

  (declare cms-normalize-duration ((eff:HasCms :r) => String -> (eff:Effect :r CmsError String)))
  (define (cms-normalize-duration raw-value)
    "Parse, normalize, break down, and format a duration expression (`\"90m\"`, `\"2h 30m\"`, `\"1d\"`)."
    (%cms-ffi "cms-normalize-duration"
      (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw raw-value)
                     (rt:ffi-result (ffi:cms-normalize-duration rt-raw raw-value :capacity 0))))))

  (declare cms-temporal-status ((eff:HasCms :r) => String * String * I64 -> (eff:Effect :r CmsError String)))
  (define (cms-temporal-status start-rfc3339 duration-raw now-unix-secs)
    "Compute temporal status (`\"upcoming\"`, `\"ongoing\"`, `\"past\"`) at `now-unix-secs`."
    (%cms-ffi "cms-temporal-status"
      (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw start-rfc3339 duration-raw now-unix-secs)
                     (rt:ffi-result (ffi:cms-temporal-status rt-raw start-rfc3339 duration-raw now-unix-secs :capacity 0))))))

  ;; 6. Full SEO Head, Schema.org JSON-LD, Filtered SEO & Rich Sitemaps --------

  (declare cms-render-seo-head-full ((eff:HasCms :r) => eff:JsonValue -> (eff:Effect :r CmsError String)))
  (define (cms-render-seo-head-full props)
    "Render full `effect_cms::seo::SEOProps` head HTML (robots, og_image, jsonld_blocks, hreflangs, meta)."
    (do
      (props-json <- (%cms-encode-json props))
      (%cms-ffi "cms-render-seo-head-full"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw props-json)
                       (rt:ffi-result (ffi:cms-render-seo-head-full rt-raw props-json :capacity 0)))))))

  (declare cms-build-json-ld ((eff:HasCms :r) => String * eff:JsonValue -> (eff:Effect :r CmsError String)))
  (define (cms-build-json-ld kind payload)
    "Generate Schema.org JSON-LD (`object`, `collection`, `item_list`, `collection_blocks`, `video`)."
    (do
      (payload-json <- (%cms-encode-json payload))
      (%cms-ffi "cms-build-json-ld"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw kind payload-json)
                       (rt:ffi-result (ffi:cms-build-json-ld rt-raw kind payload-json :capacity 0)))))))

  (declare cms-filtered-list-seo ((eff:HasCms :r) => String * eff:JsonValue -> (eff:Effect :r CmsError String)))
  (define (cms-filtered-list-seo kind payload)
    "Compute filtered-list SEO (`robots`, `canonical_url`, `indexable`) honoring resource policy."
    (do
      (payload-json <- (%cms-encode-json payload))
      (%cms-ffi "cms-filtered-list-seo"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw kind payload-json)
                       (rt:ffi-result (ffi:cms-filtered-list-seo rt-raw kind payload-json :capacity 0)))))))

  (declare cms-build-sitemap-entries-xml ((eff:HasCms :r) => eff:JsonValue -> (eff:Effect :r CmsError String)))
  (define (cms-build-sitemap-entries-xml entries)
    "Build a Sitemap 0.9 XML document from rich entries (`loc`, `lastmod`, `changefreq`, `priority`, `alternates`)."
    (do
      (entries-json <- (%cms-encode-json entries))
      (%cms-ffi "cms-build-sitemap-entries-xml"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw entries-json)
                       (rt:ffi-result (ffi:cms-build-sitemap-entries-xml rt-raw entries-json :capacity 0)))))))

  (declare cms-build-sitemap-index-xml ((eff:HasCms :r) => String * UFix -> (eff:Effect :r CmsError String)))
  (define (cms-build-sitemap-index-xml origin max-entries)
    "Build a `<sitemapindex>` XML document enumerating all sitemap-enabled registered resources."
    (do
      (eff:require (not (eff:str-blank? origin)) (CmsInvalidArg "cms-build-sitemap-index-xml: origin must not be empty"))
      (eff:require (> max-entries 0) (CmsInvalidArg "cms-build-sitemap-index-xml: max-entries must be >= 1"))
      (%cms-ffi "cms-build-sitemap-index-xml"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw origin max-entries)
                       (rt:ffi-result (ffi:cms-build-sitemap-index-xml rt-raw origin max-entries :capacity 0))))))))
