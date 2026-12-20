;;;; CFFI bindings for `crates/effect_server_web`:
;;;; Declarative Layer-1 web security (`CSP`, `HSTS`, `CORS`), `PinnedCatalog` i18n,
;;;; zero-alloc `HtmlSink` localized writes, Vite manifests, `FileRange` static assets,
;;;; and Prometheus counters/exposition.

(in-package #:mandrill-ffi)

;; Raw C-ABI Entrypoints (`c_api_web_html.rs`) --------------------------------

(def-rt-cfun "mandrill_web_configure" %web-configure ((runtime :pointer) (config :pointer)))

(def-rt-cfun "mandrill_web_generate_csp_header" %web-generate-csp-header
  ((runtime :pointer)
   (out-nonce-ptr :pointer) (out-nonce-cap mandrill-usize) (out-nonce-len :pointer)
   (out-header-ptr :pointer) (out-header-cap mandrill-usize) (out-header-len :pointer)))

(def-rt-cfun "mandrill_web_check_cors_origin" %web-check-cors-origin
  ((runtime :pointer) (origin-ptr :pointer) (origin-len mandrill-usize)))

(def-rt-cfun "mandrill_web_i18n_register" %web-i18n-register
  ((runtime :pointer)
   (locale-ptr :pointer) (locale-len mandrill-usize)
   (key-ptr :pointer) (key-len mandrill-usize)
   (message-ptr :pointer) (message-len mandrill-usize)))

(def-rt-cfun "mandrill_web_i18n_stage" %web-i18n-stage
  ((runtime :pointer)
   (locale-ptr :pointer) (locale-len mandrill-usize)
   (key-ptr :pointer) (key-len mandrill-usize)
   (message-ptr :pointer) (message-len mandrill-usize)))

(def-rt-cfun "mandrill_web_i18n_publish" %web-i18n-publish
  ((runtime :pointer) (out-generation-id :pointer)))

(def-rt-cfun "mandrill_web_i18n_load_dir" %web-i18n-load-dir
  ((runtime :pointer)
   (dir-ptr :pointer) (dir-len mandrill-usize)
   (out-generation-id :pointer) (out-entry-count :pointer)))

(def-rt-cfun "mandrill_web_i18n_pin_request" %web-i18n-pin-request
  ((runtime :pointer)
   (accept-language-ptr :pointer) (accept-language-len mandrill-usize)
   (explicit-locale-ptr :pointer) (explicit-locale-len mandrill-usize)
   (out-generation-id :pointer)
   (out-locale-ptr :pointer) (out-locale-cap mandrill-usize) (out-locale-len :pointer)))

(def-rt-cfun "mandrill_web_i18n_translate" %web-i18n-translate
  ((runtime :pointer)
   (accept-language-ptr :pointer) (accept-language-len mandrill-usize)
   (key-ptr :pointer) (key-len mandrill-usize)
   (out-locale-ptr :pointer) (out-locale-cap mandrill-usize) (out-locale-len :pointer)
   (out-text-ptr :pointer) (out-text-cap mandrill-usize) (out-text-len :pointer)))

(def-rt-cfun "mandrill_web_i18n_translate_args" %web-i18n-translate-args
  ((runtime :pointer) (generation-id :uint64)
   (locale-or-accept-ptr :pointer) (locale-or-accept-len mandrill-usize)
   (key-ptr :pointer) (key-len mandrill-usize)
   (args-ptr :pointer) (args-len mandrill-usize)
   (out-locale-ptr :pointer) (out-locale-cap mandrill-usize) (out-locale-len :pointer)
   (out-text-ptr :pointer) (out-text-cap mandrill-usize) (out-text-len :pointer)))

(def-rt-cfun "mandrill_web_i18n_write_html_sink" %web-i18n-write-html-sink
  ((runtime :pointer)
   (accept-language-ptr :pointer) (accept-language-len mandrill-usize)
   (key-ptr :pointer) (key-len mandrill-usize) (sink-id :uint64)))

(def-rt-cfun "mandrill_web_i18n_write_html_sink_args" %web-i18n-write-html-sink-args
  ((runtime :pointer) (generation-id :uint64)
   (locale-or-accept-ptr :pointer) (locale-or-accept-len mandrill-usize)
   (key-ptr :pointer) (key-len mandrill-usize)
   (args-ptr :pointer) (args-len mandrill-usize) (sink-id :uint64)))

(def-rt-cfun "mandrill_web_load_vite_manifest" %web-load-vite-manifest
  ((runtime :pointer) (dir-ptr :pointer) (dir-len mandrill-usize) (out-count :pointer)))

(def-rt-cfun "mandrill_web_resolve_vite_asset" %web-resolve-vite-asset
  ((runtime :pointer) (key-ptr :pointer) (key-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_web_read_static_file" %web-read-static-file
  ((runtime :pointer)
   (rel-ptr :pointer) (rel-len mandrill-usize)
   (range-ptr :pointer) (range-len mandrill-usize)
   (inm-ptr :pointer) (inm-len mandrill-usize)
   (out-status :pointer) (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_web_read_static_file_meta" %web-read-static-file-meta
  ((runtime :pointer)
   (rel-ptr :pointer) (rel-len mandrill-usize)
   (range-ptr :pointer) (range-len mandrill-usize)
   (inm-ptr :pointer) (inm-len mandrill-usize)
   (out-status :pointer) (out-total-size :pointer)
   (out-headers-ptr :pointer) (out-headers-cap mandrill-usize) (out-headers-len :pointer)
   (out-body-ptr :pointer) (out-body-cap mandrill-usize) (out-body-len :pointer)))

(def-rt-cfun "mandrill_web_prometheus_inc_counter" %web-prometheus-inc-counter
  ((runtime :pointer)
   (name-ptr :pointer) (name-len mandrill-usize)
   (help-ptr :pointer) (help-len mandrill-usize) (delta :uint64)))

(def-rt-cfun "mandrill_web_prometheus_scrape" %web-prometheus-scrape
  ((runtime :pointer) (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_web_canonicalize_locale" %web-canonicalize-locale
  ((raw-ptr :pointer) (raw-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_web_culture_primary_subtag" %web-culture-primary-subtag
  ((raw-ptr :pointer) (raw-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_web_negotiate_locale" %web-negotiate-locale
  ((accept-ptr :pointer) (accept-len mandrill-usize)
   (supported-ptr :pointer) (supported-count mandrill-usize)
   (default-ptr :pointer) (default-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_web_compute_etag" %web-compute-etag
  ((body-ptr :pointer) (body-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_web_if_none_match" %web-if-none-match
  ((header-ptr :pointer) (header-len mandrill-usize)
   (etag-ptr :pointer) (etag-len mandrill-usize)
   (out-matched :pointer)))

(def-rt-cfun "mandrill_web_read_static_file_full" %web-read-static-file-full
  ((runtime :pointer)
   (prefix-ptr :pointer) (prefix-len mandrill-usize)
   (root-dir-ptr :pointer) (root-dir-len mandrill-usize)
   (req-path-ptr :pointer) (req-path-len mandrill-usize)
   (range-ptr :pointer) (range-len mandrill-usize)
   (inm-ptr :pointer) (inm-len mandrill-usize)
   (max-age-secs :uint32) (immutable :uint8)
   (out-status :pointer)
   (out-headers-ptr :pointer) (out-headers-cap mandrill-usize) (out-headers-len :pointer)
   (out-body-ptr :pointer) (out-body-cap mandrill-usize) (out-body-len :pointer)))

;; Authoritative Protocol & `effect_server_web` ABI Output-Buffer Size Constants

;; Exact hex-encoded CSP nonce byte length (`crates/effect_server_web/src/csp.rs::ResponseNonce::HEX_NONCE_BYTES`).
(defconstant +csp-hex-nonce-bytes+ 32)

;; Exact strong RFC 9110 quoted SHA-256 ETag length (`"<64 hex>"` = `2 + 32 * 2 = 66` bytes,
;; emitted by `crates/mandrill_runtime/src/web.rs::compute_strong_etag`).
(defconstant +rfc9110-sha256-etag-bytes+ 66)

;; Public High-Level Wrappers -------------------------------------------------

(defun web-configure (runtime &key (feature-flags 0) (hsts-max-age-secs 0) (max-body-bytes 0)
                                   (csp-policy "") (cors-origin "") (static-dir "") (default-locale ""))
  (with-foreign-slices ((csp-ptr csp-len csp-policy) (cors-ptr cors-len cors-origin)
                        (dir-ptr dir-len static-dir) (loc-ptr loc-len default-locale))
    (cffi:with-foreign-object (cfg '(:struct mandrill-web-security-config))
      (set-foreign-slots! cfg mandrill-web-security-config
        (feature-flags feature-flags) (hsts-max-age-secs hsts-max-age-secs) (max-body-bytes max-body-bytes)
        (:slice csp-policy csp-ptr csp-len) (:slice cors-origin cors-ptr cors-len)
        (:slice static-dir dir-ptr dir-len) (:slice default-locale loc-ptr loc-len))
      (%web-configure runtime cfg))))

(defun web-generate-csp-header (runtime &optional (nonce-capacity 0) (header-capacity 0))
  "Generate a fresh CSPRNG per-request CSP nonce and rendered `Content-Security-Policy` header
via atomic two-phase sizing. Returns `(values status nonce header)`."
  (let ((n-cap (if (and nonce-capacity (plusp nonce-capacity))
                   nonce-capacity
                   +csp-hex-nonce-bytes+))
        (h-cap (or header-capacity 0)))
    (call-with-two-resizable-outs
     (lambda (n-ptr n-c out-n-len h-ptr h-c out-h-len)
       (%web-generate-csp-header runtime n-ptr n-c out-n-len h-ptr h-c out-h-len))
     :first-string t
     :second-string t
     :initial-cap1 n-cap
     :initial-cap2 h-cap)))

(defun web-check-cors-origin (runtime origin)
  (with-utf8-foreign-slice (o-ptr o-len origin) (%web-check-cors-origin runtime o-ptr o-len)))

(defun web-i18n-register (runtime locale key message)
  (with-foreign-slices ((l-ptr l-len locale) (k-ptr k-len key) (m-ptr m-len message))
    (%web-i18n-register runtime l-ptr l-len k-ptr k-len m-ptr m-len)))

(defun web-i18n-stage (runtime locale key message)
  "Stage a locale/key/message entry without publishing a catalog generation yet."
  (with-foreign-slices ((l-ptr l-len locale) (k-ptr k-len key) (m-ptr m-len message))
    (%web-i18n-stage runtime l-ptr l-len k-ptr k-len m-ptr m-len)))

(defun web-i18n-publish (runtime)
  "Atomically publish all staged i18n entries as a single new catalog generation."
  (with-out-scalar (out-gen :uint64)
    (%web-i18n-publish runtime out-gen)))

(defun web-i18n-load-dir (runtime dir-path)
  "Load all `<locale>.json` files from DIR-PATH in Rust and publish ONE atomic catalog generation."
  (with-utf8-foreign-slice (d-ptr d-len dir-path)
    (cffi:with-foreign-objects ((out-gen :uint64) (out-cnt 'mandrill-usize))
      (setf (cffi:mem-ref out-gen :uint64) 0
            (cffi:mem-ref out-cnt 'mandrill-usize) 0)
      (let ((status (%web-i18n-load-dir runtime d-ptr d-len out-gen out-cnt)))
        (values status
                (cffi:mem-ref out-gen :uint64)
                (cffi:mem-ref out-cnt 'mandrill-usize))))))

(defun web-i18n-pin-request (runtime &key (accept-language "") (explicit-locale "") (capacity 0))
  "Pin current Rust i18n catalog generation + resolved locale for a request."
  (with-foreign-slices ((al-ptr al-len (or accept-language ""))
                        (ex-ptr ex-len (or explicit-locale "")))
    (cffi:with-foreign-object (out-gen :uint64)
      (setf (cffi:mem-ref out-gen :uint64) 0)
      (multiple-value-bind (status locale)
          (call-with-resizable-out-string capacity
            (lambda (out-ptr out-cap out-len)
              (%web-i18n-pin-request runtime al-ptr al-len ex-ptr ex-len
                                     out-gen out-ptr out-cap out-len)))
        (values status (cffi:mem-ref out-gen :uint64) locale)))))

(defun web-i18n-translate-args (runtime accept-language key args
                                &key (generation-id 0) (locale-capacity 0) (text-capacity 0))
  "Format KEY with ARGS (`((name . val) ...)`) against GENERATION-ID (0 = active) via two-phase sizing.
Returns `(values status locale text)`."
  (with-foreign-slices ((al-ptr al-len (or accept-language "")) (k-ptr k-len key))
    (with-header-pairs (a-ptr a-count args)
      (call-with-two-resizable-outs
       (lambda (loc-ptr l-cap out-loc-len txt-ptr t-cap out-txt-len)
         (%web-i18n-translate-args
          runtime generation-id al-ptr al-len k-ptr k-len a-ptr a-count
          loc-ptr l-cap out-loc-len txt-ptr t-cap out-txt-len))
       :first-string t
       :second-string t
       :initial-cap1 locale-capacity
       :initial-cap2 text-capacity))))

(defun web-i18n-translate (runtime accept-language key &key (locale-capacity 0) (text-capacity 0))
  "Negotiate locale from ACCEPT-LANGUAGE and format KEY; probes exact capacities on underbudget."
  (web-i18n-translate-args runtime accept-language key nil
                           :generation-id 0 :locale-capacity locale-capacity :text-capacity text-capacity))

(defun web-i18n-write-html-sink-args (runtime accept-language key args sink-id &key (generation-id 0))
  "Format KEY with ARGS directly into Rust `HtmlSink` (HTML-escaped, checkpoint-rolled-back on error)."
  (with-foreign-slices ((al-ptr al-len (or accept-language "")) (k-ptr k-len key))
    (with-header-pairs (a-ptr a-count args)
      (%web-i18n-write-html-sink-args runtime generation-id al-ptr al-len k-ptr k-len a-ptr a-count sink-id))))

(defun web-i18n-write-html-sink (runtime accept-language key sink-id)
  (with-foreign-slices ((al-ptr al-len (or accept-language "")) (k-ptr k-len key))
    (%web-i18n-write-html-sink runtime al-ptr al-len k-ptr k-len sink-id)))

(defun web-load-vite-manifest (runtime static-dir)
  (with-utf8-foreign-slice (d-ptr d-len static-dir)
    (with-out-scalar (out-cnt 'mandrill-usize)
      (%web-load-vite-manifest runtime d-ptr d-len out-cnt))))

(defun web-resolve-vite-asset (runtime key &key (capacity 0))
  (with-utf8-foreign-slice (k-ptr k-len key)
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%web-resolve-vite-asset runtime k-ptr k-len out-ptr out-cap out-len)))))

(defun web-read-static-file (runtime rel-path &key (range-header "") (if-none-match "")
                                                   (capacity 0) (as-string nil))
  (with-foreign-slices ((r-ptr r-len rel-path)
                        (rng-ptr rng-len (or range-header ""))
                        (inm-ptr inm-len (or if-none-match "")))
    (cffi:with-foreign-object (out-http-status :uint16)
      (setf (cffi:mem-ref out-http-status :uint16) 0)
      (multiple-value-bind (status body)
          (call-with-resizable-out-decoded capacity as-string
            (lambda (out-ptr out-cap out-len)
              (%web-read-static-file runtime r-ptr r-len rng-ptr rng-len inm-ptr inm-len
                                     out-http-status out-ptr out-cap out-len)))
        (values status (cffi:mem-ref out-http-status :uint16) body)))))

(defun web-read-static-file-meta (runtime rel-path &key (range-header "") (if-none-match "")
                                                        (headers-capacity 0) (body-capacity 0)
                                                        (as-string nil))
  "Read path-safe static file + authoritative Rust `content-type`/`etag`/`cache-control` metadata
via two-phase sizing. Returns `(values status http-status total-size headers body)`."
  (with-foreign-slices ((r-ptr r-len rel-path)
                        (rng-ptr rng-len (or range-header ""))
                        (inm-ptr inm-len (or if-none-match "")))
    (cffi:with-foreign-objects ((out-http-status :uint16)
                                (out-total-size  :uint64))
      (setf (cffi:mem-ref out-http-status :uint16) 0
            (cffi:mem-ref out-total-size  :uint64) 0)
      (multiple-value-bind (status headers body)
          (call-with-two-resizable-outs
           (lambda (hdr-ptr h-cap out-hdr-len body-ptr b-cap out-body-len)
             (%web-read-static-file-meta
              runtime r-ptr r-len rng-ptr rng-len inm-ptr inm-len
              out-http-status out-total-size
              hdr-ptr h-cap out-hdr-len
              body-ptr b-cap out-body-len))
           :first-string t
           :second-string as-string
           :initial-cap1 headers-capacity
           :initial-cap2 body-capacity)
        (if (= status +mandrill-status-ok+)
            (values status
                    (cffi:mem-ref out-http-status :uint16)
                    (cffi:mem-ref out-total-size :uint64)
                    headers
                    body)
            (values status 0 0 nil nil))))))

(defun web-prometheus-inc-counter (runtime name help delta)
  (with-foreign-slices ((n-ptr n-len name) (h-ptr h-len help))
    (%web-prometheus-inc-counter runtime n-ptr n-len h-ptr h-len delta)))

(defun web-prometheus-scrape (runtime &key (capacity 0))
  (call-with-resizable-out-string capacity
    (lambda (out-ptr out-cap out-len) (%web-prometheus-scrape runtime out-ptr out-cap out-len))))

(defun web-canonicalize-locale (raw-locale &key (capacity 0))
  "Canonicalize a BCP-47 / RFC 5646 locale tag via Rust `CultureId`. Returns `(values status canonical)`."
  (with-utf8-foreign-slice (r-ptr r-len (or raw-locale ""))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%web-canonicalize-locale r-ptr r-len out-ptr out-cap out-len)))))

(defun web-culture-primary-subtag (raw-locale &key (capacity 0))
  "Extract the validated lowercase primary language subtag from a BCP-47 tag in Rust."
  (with-utf8-foreign-slice (r-ptr r-len (or raw-locale ""))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%web-culture-primary-subtag r-ptr r-len out-ptr out-cap out-len)))))

(defun web-negotiate-locale (accept-language supported-pairs default-locale &key (capacity 0))
  "Negotiate winning canonical locale from ACCEPT-LANGUAGE against SUPPORTED-PAIRS
(`((candidate . canonical) ...)`), falling back to DEFAULT-LOCALE."
  (with-foreign-slices ((a-ptr a-len (or accept-language ""))
                        (d-ptr d-len (or default-locale "")))
    (with-header-pairs (s-ptr s-count supported-pairs)
      (call-with-resizable-out-string capacity
        (lambda (out-ptr out-cap out-len)
          (%web-negotiate-locale a-ptr a-len s-ptr s-count d-ptr d-len out-ptr out-cap out-len))))))

(defun web-compute-etag (body &key (capacity 0))
  "Compute a strong RFC 9110 quoted SHA-256 `ETag` (`\"<64 hex>\"`) over BODY (octets or UTF-8 string)."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +rfc9110-sha256-etag-bytes+)))
    (with-bytes-foreign-slice (b-ptr b-len body)
      (call-with-resizable-out-string init-cap
        (lambda (out-ptr out-cap out-len)
          (%web-compute-etag b-ptr b-len out-ptr out-cap out-len))))))

(defun web-if-none-match (header etag)
  "Evaluate RFC 9110 §13.1.2 `If-None-Match` (weak comparison) against ETAG. Returns `(values status matched-p)`."
  (with-foreign-slices ((h-ptr h-len (or header "")) (e-ptr e-len (or etag "")))
    (multiple-value-bind (status matched)
        (with-out-scalar (out-m :uint8)
          (%web-if-none-match h-ptr h-len e-ptr e-len out-m))
      (values status (and (= status +mandrill-status-ok+) (not (zerop matched)))))))

(defun web-read-static-file-full (runtime req-path
                                  &key (prefix "") (root-dir "") (range-header "") (if-none-match "")
                                       (max-age-secs 0) (immutable nil)
                                       (headers-capacity 0) (body-capacity 0) (as-string nil))
  "Read path-safe static file with binary-packed RFC 9110 headers and body via atomic two-phase sizing.
Returns `(values status http-status header-alist body)`."
  (with-foreign-slices ((p-ptr p-len (or prefix ""))
                        (rd-ptr rd-len (or root-dir ""))
                        (rp-ptr rp-len (or req-path ""))
                        (rng-ptr rng-len (or range-header ""))
                        (inm-ptr inm-len (or if-none-match "")))
    (cffi:with-foreign-object (out-http-status :uint16)
      (setf (cffi:mem-ref out-http-status :uint16) 0)
      (multiple-value-bind (status packed-hdrs body)
          (call-with-two-resizable-outs
           (lambda (h-ptr h-cap h-len b-ptr b-cap b-len)
             (%web-read-static-file-full
              runtime p-ptr p-len rd-ptr rd-len rp-ptr rp-len rng-ptr rng-len inm-ptr inm-len
              max-age-secs (if immutable 1 0) out-http-status
              h-ptr h-cap h-len b-ptr b-cap b-len))
           :first-string nil
           :second-string as-string
           :initial-cap1 headers-capacity
           :initial-cap2 body-capacity)
        (if (= status +mandrill-status-ok+)
            (values status
                    (cffi:mem-ref out-http-status :uint16)
                    (unpack-header-pairs packed-hdrs)
                    body)
            (values status 0 nil nil))))))
