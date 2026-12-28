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

;; Phase R12 `crates/effect_server_web` Full Policy & Subsystem Bindings ------

(defstruct web-policy-config
  (feature-flags 0 :type (unsigned-byte 32))
  (hsts-include-subdomains nil :type boolean)
  (hsts-preload nil :type boolean)
  (cors-credentials nil :type boolean)
  (hsts-max-age-secs 0 :type (unsigned-byte 64))
  (max-body-bytes 0 :type (unsigned-byte 64))
  (cors-max-age-secs 0 :type (unsigned-byte 64))
  (forwarded-header-kind +mandrill-forwarded-none+ :type (unsigned-byte 32))
  (forwarded-max-hops 0 :type (unsigned-byte 32))
  (method-override-form-max-bytes 0 :type (unsigned-byte 64))
  (static-append-index nil :type boolean)
  (compression-level 0 :type (signed-byte 32))
  (csp-policy "" :type string)
  (referrer-policy "" :type string)
  (frame-options "" :type string)
  (cors-origins "" :type string)
  (cors-methods "" :type string)
  (cors-headers "" :type string)
  (cors-expose-headers "" :type string)
  (forwarded-peers "" :type string)
  (method-override-methods "" :type string)
  (method-override-header "" :type string)
  (method-override-form-field "" :type string)
  (static-prefix "" :type string)
  (static-dir "" :type string)
  (default-locale "" :type string))

(defstruct i18n-limits-config
  (max-resource-bytes (* 256 1024) :type (unsigned-byte 64))
  (max-depth 16 :type (unsigned-byte 32))
  (max-keys 2048 :type (unsigned-byte 32))
  (max-key-bytes 256 :type (unsigned-byte 32))
  (max-value-bytes 4096 :type (unsigned-byte 32))
  (max-message-bytes (* 64 1024) :type (unsigned-byte 32))
  (missing-policy +mandrill-missing-message-fail+ :type (unsigned-byte 32))
  (max-generations 4 :type (unsigned-byte 32))
  (max-resources 16 :type (unsigned-byte 32)))

(defstruct output-cache-config
  (name "" :type string)
  (vary-headers "" :type string)
  (response-bytes 0 :type (unsigned-byte 64))
  (key-bytes 0 :type (unsigned-byte 64))
  (entries 0 :type (unsigned-byte 32))
  (maximum-active 0 :type (unsigned-byte 32))
  (retain-ms 0 :type (unsigned-byte 64))
  (vary-query nil :type boolean)
  (max-dependencies 0 :type (unsigned-byte 32)))

(defstruct output-cache-stats
  (hits 0 :type (unsigned-byte 64))
  (misses 0 :type (unsigned-byte 64))
  (bypasses 0 :type (unsigned-byte 64))
  (invalidations 0 :type (unsigned-byte 64))
  (entries 0 :type (unsigned-byte 64))
  (generation 0 :type (unsigned-byte 64)))

(defstruct availability-probe-spec
  (name "" :type string)
  (role +mandrill-probe-readiness+ :type (unsigned-byte 32))
  (required t :type boolean)
  (initial-state +mandrill-signal-available+ :type (unsigned-byte 32))
  (simulated-delay-ms 0 :type (unsigned-byte 32)))

(defstruct availability-config
  (service "" :type string)
  (probes nil :type list)
  (per-probe-timeout-ms 0 :type (unsigned-byte 64))
  (overall-timeout-ms 0 :type (unsigned-byte 64))
  (parallelism 1 :type (unsigned-byte 32))
  (use-maintenance-traffic-ready nil :type boolean))

(defstruct diagnostics-snapshot
  (timestamp-unix-ms 0 :type (unsigned-byte 64))
  (process-id 0 :type (unsigned-byte 32))
  (cpu-available nil :type boolean)
  (cpu-us 0 :type (unsigned-byte 64))
  (peak-rss-available nil :type boolean)
  (working-set-available nil :type boolean)
  (peak-rss-bytes 0 :type (unsigned-byte 64))
  (working-set-bytes 0 :type (unsigned-byte 64))
  (active-operations 0 :type (unsigned-byte 64))
  (gc-collections-available nil :type boolean)
  (managed-thread-pool-available nil :type boolean))

(defstruct prometheus-host-config
  (bind-addr "127.0.0.1:0" :type string)
  (scrape-path "/metrics" :type string)
  (max-output-bytes (* 1024 1024) :type (unsigned-byte 64))
  (concurrent-scrapes 4 :type (unsigned-byte 32))
  (protocols +mandrill-http-proto-http1+ :type (unsigned-byte 32)))

;; 20 New Raw C-ABI Entrypoints (`c_api_web.rs`) ------------------------------

(def-rt-cfun "mandrill_web_configure_policy" %web-configure-policy
  ((runtime :pointer) (config :pointer)))

(def-rt-cfun "mandrill_web_resolve_forwarding" %web-resolve-forwarding
  ((runtime :pointer)
   (peer-ptr :pointer) (peer-len mandrill-usize)
   (headers-ptr :pointer) (headers-len mandrill-usize)
   (out-client-ptr :pointer) (out-client-cap mandrill-usize) (out-client-len :pointer)
   (out-scheme-ptr :pointer) (out-scheme-cap mandrill-usize) (out-scheme-len :pointer)
   (out-authority-ptr :pointer) (out-authority-cap mandrill-usize) (out-authority-len :pointer)))

(def-rt-cfun "mandrill_web_check_cors_preflight" %web-check-cors-preflight
  ((runtime :pointer)
   (origin-ptr :pointer) (origin-len mandrill-usize)
   (req-method-ptr :pointer) (req-method-len mandrill-usize)
   (req-headers-ptr :pointer) (req-headers-len mandrill-usize)
   (out-allowed :pointer)
   (out-headers-ptr :pointer) (out-headers-cap mandrill-usize) (out-headers-len :pointer)))

(def-rt-cfun "mandrill_web_i18n_configure_limits" %web-i18n-configure-limits
  ((runtime :pointer) (config :pointer)))

(def-rt-cfun "mandrill_web_i18n_reload" %web-i18n-reload
  ((runtime :pointer) (out-generation-id :pointer) (out-entry-count :pointer)))

(def-rt-cfun "mandrill_web_output_cache_configure" %web-output-cache-configure
  ((runtime :pointer) (config :pointer)))

(def-rt-cfun "mandrill_web_output_cache_stats" %web-output-cache-stats
  ((runtime :pointer) (out-stats :pointer)))

(def-rt-cfun "mandrill_web_cache_invalidate_dependency" %web-cache-invalidate-dependency
  ((runtime :pointer) (dep-ptr :pointer) (dep-len mandrill-usize)))

(def-rt-cfun "mandrill_web_maintenance_init" %web-maintenance-init
  ((runtime :pointer) (initial-mode :uint32) (retry-after-secs :uint64)))

(def-rt-cfun "mandrill_web_maintenance_set_mode" %web-maintenance-set-mode
  ((runtime :pointer) (mode :uint32)))

(def-rt-cfun "mandrill_web_maintenance_get_mode" %web-maintenance-get-mode
  ((runtime :pointer) (out-mode :pointer)))

(def-rt-cfun "mandrill_web_maintenance_check" %web-maintenance-check
  ((runtime :pointer) (admission-class :uint32) (out-admitted :pointer)
   (out-headers-ptr :pointer) (out-headers-cap mandrill-usize) (out-headers-len :pointer)))

(def-rt-cfun "mandrill_web_availability_configure" %web-availability-configure
  ((runtime :pointer) (config :pointer)))

(def-rt-cfun "mandrill_web_availability_report" %web-availability-report
  ((runtime :pointer) (role :uint32)
   (out-http-status :pointer) (out-accepting-traffic :pointer) (out-degraded :pointer)
   (out-json-ptr :pointer) (out-json-cap mandrill-usize) (out-json-len :pointer)))

(def-rt-cfun "mandrill_web_diagnostics_snapshot" %web-diagnostics-snapshot
  ((runtime :pointer) (out-snapshot :pointer)))

(def-rt-cfun "mandrill_web_prometheus_inc_counter_labeled" %web-prometheus-inc-counter-labeled
  ((runtime :pointer)
   (name-ptr :pointer) (name-len mandrill-usize)
   (help-ptr :pointer) (help-len mandrill-usize)
   (labels-ptr :pointer) (labels-len mandrill-usize)
   (delta :uint64)))

(def-rt-cfun "mandrill_web_prometheus_set_gauge" %web-prometheus-set-gauge
  ((runtime :pointer)
   (name-ptr :pointer) (name-len mandrill-usize)
   (help-ptr :pointer) (help-len mandrill-usize)
   (labels-ptr :pointer) (labels-len mandrill-usize)
   (value :double)))

(def-rt-cfun "mandrill_web_prometheus_observe_histogram" %web-prometheus-observe-histogram
  ((runtime :pointer)
   (name-ptr :pointer) (name-len mandrill-usize)
   (help-ptr :pointer) (help-len mandrill-usize)
   (labels-ptr :pointer) (labels-len mandrill-usize)
   (buckets-ptr :pointer) (buckets-len mandrill-usize)
   (value :double)))

(def-rt-cfun "mandrill_web_prometheus_start_loopback" %web-prometheus-start-loopback
  ((runtime :pointer) (config :pointer) (out-bound-port :pointer)))

(def-rt-cfun "mandrill_web_prometheus_stop_loopback" %web-prometheus-stop-loopback
  ((runtime :pointer)))

;; Private Marshalling Helpers ------------------------------------------------

(defun %call-with-three-resizable-out-strings (fn &key (initial-cap1 0) (initial-cap2 0) (initial-cap3 0))
  "Invoke `(FN p1 c1 l1 p2 c2 l2 p3 c3 l3)` with automatic sizing retry across three UTF-8 output buffers."
  (declare (type function fn))
  (let ((cap1 (or initial-cap1 0))
        (cap2 (or initial-cap2 0))
        (cap3 (or initial-cap3 0))
        (retries-left 2))
    (cffi:with-foreign-objects ((l1 'mandrill-usize) (l2 'mandrill-usize) (l3 'mandrill-usize))
      (loop
        (setf (cffi:mem-ref l1 'mandrill-usize) 0
              (cffi:mem-ref l2 'mandrill-usize) 0
              (cffi:mem-ref l3 'mandrill-usize) 0)
        (multiple-value-bind (status o1 o2 o3 n1 n2 n3)
            (with-foreign-out-buffer (p1 c1 cap1)
              (with-foreign-out-buffer (p2 c2 cap2)
                (with-foreign-out-buffer (p3 c3 cap3)
                  (let ((st (funcall fn p1 c1 l1 p2 c2 l2 p3 c3 l3)))
                    (if (= st +mandrill-status-ok+)
                        (values st
                                (read-foreign-utf8-string p1 (cffi:mem-ref l1 'mandrill-usize))
                                (read-foreign-utf8-string p2 (cffi:mem-ref l2 'mandrill-usize))
                                (read-foreign-utf8-string p3 (cffi:mem-ref l3 'mandrill-usize))
                                0 0 0)
                        (values st nil nil nil
                                (cffi:mem-ref l1 'mandrill-usize)
                                (cffi:mem-ref l2 'mandrill-usize)
                                (cffi:mem-ref l3 'mandrill-usize)))))))
          (cond
            ((= status +mandrill-status-ok+)
             (return (values status o1 o2 o3)))
            ((and (plusp retries-left)
                  (= status +mandrill-status-memory-underbudget+)
                  (or (> n1 cap1) (> n2 cap2) (> n3 cap3)))
             (decf retries-left)
             (setf cap1 (max cap1 n1)
                   cap2 (max cap2 n2)
                   cap3 (max cap3 n3)))
            (t
             (return (values status nil nil nil)))))))))

(defun %call-with-f64-array (buckets fn)
  (declare (type function fn))
  (let ((count (length buckets)))
    (if (zerop count)
        (funcall fn (cffi:null-pointer) 0)
        (cffi:with-foreign-object (arr :double count)
          (let ((i 0))
            (map nil (lambda (x)
                       (setf (cffi:mem-aref arr :double i) (coerce x 'double-float))
                       (incf i))
                 buckets))
          (funcall fn arr count)))))

(defun %call-with-availability-probes (probes fn)
  (declare (type function fn))
  (let ((count (length probes)))
    (if (zerop count)
        (funcall fn (cffi:null-pointer) 0)
        (let ((acquired nil))
          (unwind-protect
               (cffi:with-foreign-object (arr '(:struct mandrill-availability-probe-spec) count)
                 (let ((idx 0))
                   (dolist (spec probes)
                     (let* ((elem (cffi:mem-aptr arr '(:struct mandrill-availability-probe-spec) idx))
                            (octs (let ((nm (availability-probe-spec-name spec)))
                                    (if (and nm (plusp (length nm)))
                                        (babel:string-to-octets nm :encoding :utf-8)
                                        nil))))
                       (if (and octs (plusp (length octs)))
                           (let* ((len (length octs))
                                  (buf (acquire-scratch-buffer len)))
                             (push buf acquired)
                             (copy-octets-to-foreign octs (car buf) len)
                             (set-foreign-slots! elem mandrill-availability-probe-spec
                               (:slice name (car buf) len)
                               (role (availability-probe-spec-role spec))
                               (required (if (availability-probe-spec-required spec) 1 0))
                               (initial-state (availability-probe-spec-initial-state spec))
                               (simulated-delay-ms (availability-probe-spec-simulated-delay-ms spec))))
                           (set-foreign-slots! elem mandrill-availability-probe-spec
                             (:slice name (cffi:null-pointer) 0)
                             (role (availability-probe-spec-role spec))
                             (required (if (availability-probe-spec-required spec) 1 0))
                             (initial-state (availability-probe-spec-initial-state spec))
                             (simulated-delay-ms (availability-probe-spec-simulated-delay-ms spec)))))
                     (incf idx)))
                 (funcall fn arr count))
            (dolist (buf acquired)
              (release-scratch-buffer buf)))))))

;; 20 New High-Level Wrappers -------------------------------------------------

(defun web-configure-policy (runtime config)
  "Configure full Layer-1 `effect_server_web` policy from `web-policy-config`."
  (with-foreign-slices ((csp-p csp-l (web-policy-config-csp-policy config))
                        (ref-p ref-l (web-policy-config-referrer-policy config))
                        (frm-p frm-l (web-policy-config-frame-options config))
                        (co-p co-l (web-policy-config-cors-origins config))
                        (cm-p cm-l (web-policy-config-cors-methods config))
                        (ch-p ch-l (web-policy-config-cors-headers config))
                        (ce-p ce-l (web-policy-config-cors-expose-headers config))
                        (fp-p fp-l (web-policy-config-forwarded-peers config))
                        (mom-p mom-l (web-policy-config-method-override-methods config))
                        (moh-p moh-l (web-policy-config-method-override-header config))
                        (mof-p mof-l (web-policy-config-method-override-form-field config))
                        (sp-p sp-l (web-policy-config-static-prefix config))
                        (sd-p sd-l (web-policy-config-static-dir config))
                        (dl-p dl-l (web-policy-config-default-locale config)))
    (cffi:with-foreign-object (raw '(:struct mandrill-web-policy-config))
      (set-foreign-slots! raw mandrill-web-policy-config
        (feature-flags (web-policy-config-feature-flags config))
        (hsts-include-subdomains (if (web-policy-config-hsts-include-subdomains config) 1 0))
        (hsts-preload (if (web-policy-config-hsts-preload config) 1 0))
        (cors-credentials (if (web-policy-config-cors-credentials config) 1 0))
        (hsts-max-age-secs (web-policy-config-hsts-max-age-secs config))
        (max-body-bytes (web-policy-config-max-body-bytes config))
        (cors-max-age-secs (web-policy-config-cors-max-age-secs config))
        (forwarded-header-kind (web-policy-config-forwarded-header-kind config))
        (forwarded-max-hops (web-policy-config-forwarded-max-hops config))
        (method-override-form-max-bytes (web-policy-config-method-override-form-max-bytes config))
        (static-append-index (if (web-policy-config-static-append-index config) 1 0))
        (compression-level (web-policy-config-compression-level config))
        (:slice csp-policy csp-p csp-l)
        (:slice referrer-policy ref-p ref-l)
        (:slice frame-options frm-p frm-l)
        (:slice cors-origins co-p co-l)
        (:slice cors-methods cm-p cm-l)
        (:slice cors-headers ch-p ch-l)
        (:slice cors-expose-headers ce-p ce-l)
        (:slice forwarded-peers fp-p fp-l)
        (:slice method-override-methods mom-p mom-l)
        (:slice method-override-header moh-p moh-l)
        (:slice method-override-form-field mof-p mof-l)
        (:slice static-prefix sp-p sp-l)
        (:slice static-dir sd-p sd-l)
        (:slice default-locale dl-p dl-l))
      (%web-configure-policy runtime raw))))

(defun web-resolve-forwarding (runtime peer-addr headers
                               &key (client-capacity 0) (scheme-capacity 0) (authority-capacity 0))
  "Resolve effective client IP, scheme, and authority via configured `TrustedForwarding`.
Returns `(values status client scheme authority)`."
  (with-utf8-foreign-slice (peer-p peer-l (or peer-addr ""))
    (with-header-pairs (h-ptr h-count headers)
      (%call-with-three-resizable-out-strings
       (lambda (cp cc cl sp sc sl ap ac al)
         (%web-resolve-forwarding runtime peer-p peer-l h-ptr h-count
                                  cp cc cl sp sc sl ap ac al))
       :initial-cap1 client-capacity
       :initial-cap2 scheme-capacity
       :initial-cap3 authority-capacity))))

(defun web-check-cors-preflight (runtime origin req-method req-headers &key (headers-capacity 0))
  "Evaluate a CORS preflight request via `CorsPolicy::native()`.
Returns `(values status allowed-p header-alist)`."
  (with-foreign-slices ((o-p o-l (or origin ""))
                        (m-p m-l (or req-method ""))
                        (h-p h-l (or req-headers "")))
    (cffi:with-foreign-object (out-allowed :uint8)
      (setf (cffi:mem-ref out-allowed :uint8) 0)
      (multiple-value-bind (status packed)
          (call-with-resizable-out-bytes headers-capacity
            (lambda (out-ptr out-cap out-len)
              (%web-check-cors-preflight runtime o-p o-l m-p m-l h-p h-l
                                         out-allowed out-ptr out-cap out-len)))
        (if (= status +mandrill-status-ok+)
            (values status
                    (not (zerop (cffi:mem-ref out-allowed :uint8)))
                    (unpack-header-pairs packed))
            (values status nil nil))))))

(defun web-i18n-configure-limits (runtime config)
  "Configure bounded i18n `CatalogLimits`, `MissingMessagePolicy`, and generation retention."
  (cffi:with-foreign-object (raw '(:struct mandrill-i18n-limits-config))
    (set-foreign-slots! raw mandrill-i18n-limits-config
      (max-resource-bytes (i18n-limits-config-max-resource-bytes config))
      (max-depth (i18n-limits-config-max-depth config))
      (max-keys (i18n-limits-config-max-keys config))
      (max-key-bytes (i18n-limits-config-max-key-bytes config))
      (max-value-bytes (i18n-limits-config-max-value-bytes config))
      (max-message-bytes (i18n-limits-config-max-message-bytes config))
      (missing-policy (i18n-limits-config-missing-policy config))
      (max-generations (i18n-limits-config-max-generations config))
      (max-resources (i18n-limits-config-max-resources config)))
    (%web-i18n-configure-limits runtime raw)))

(defun web-i18n-reload (runtime)
  "Atomically reload the last loaded i18n directory. Returns `(values status generation-id entry-count)`."
  (cffi:with-foreign-objects ((out-gen :uint64) (out-cnt 'mandrill-usize))
    (setf (cffi:mem-ref out-gen :uint64) 0
          (cffi:mem-ref out-cnt 'mandrill-usize) 0)
    (let ((st (%web-i18n-reload runtime out-gen out-cnt)))
      (values st
              (cffi:mem-ref out-gen :uint64)
              (cffi:mem-ref out-cnt 'mandrill-usize)))))

(defun web-output-cache-configure (runtime config)
  "Configure partition-isolated regional `OutputCache` + `DependentReadThrough`."
  (with-foreign-slices ((n-p n-l (output-cache-config-name config))
                        (v-p v-l (output-cache-config-vary-headers config)))
    (cffi:with-foreign-object (raw '(:struct mandrill-output-cache-config))
      (set-foreign-slots! raw mandrill-output-cache-config
        (:slice name n-p n-l)
        (:slice vary-headers v-p v-l)
        (response-bytes (output-cache-config-response-bytes config))
        (key-bytes (output-cache-config-key-bytes config))
        (entries (output-cache-config-entries config))
        (maximum-active (output-cache-config-maximum-active config))
        (retain-ms (output-cache-config-retain-ms config))
        (vary-query (if (output-cache-config-vary-query config) 1 0))
        (max-dependencies (output-cache-config-max-dependencies config)))
      (%web-output-cache-configure runtime raw))))

(defun web-output-cache-stats (runtime)
  "Snapshot regional `OutputCache` stats. Returns `(values status output-cache-stats)`."
  (cffi:with-foreign-object (raw '(:struct mandrill-output-cache-stats))
    (let ((st (%web-output-cache-stats runtime raw)))
      (if (= st +mandrill-status-ok+)
          (cffi:with-foreign-slots ((hits misses bypasses invalidations entries generation)
                                    raw (:struct mandrill-output-cache-stats))
            (values st
                    (make-output-cache-stats
                     :hits hits :misses misses :bypasses bypasses
                     :invalidations invalidations :entries entries :generation generation)))
          (values st nil)))))

(defun web-cache-invalidate-dependency (runtime dep)
  "Monotonically invalidate a dependency tag in `DependentReadThrough`."
  (with-utf8-foreign-slice (d-p d-l (or dep ""))
    (%web-cache-invalidate-dependency runtime d-p d-l)))

(defun web-maintenance-init (runtime initial-mode retry-after-secs)
  "Initialize `effect_server_web::admission::Maintenance` in `REGION_WEB`."
  (%web-maintenance-init runtime initial-mode retry-after-secs))

(defun web-maintenance-set-mode (runtime mode)
  "Atomically set active `MaintenanceMode` (`0=Open`, `1=ReadOnly`, `2=Draining`)."
  (%web-maintenance-set-mode runtime mode))

(defun web-maintenance-get-mode (runtime)
  "Read active `MaintenanceMode`. Returns `(values status mode)`."
  (with-out-scalar (out-mode :uint32)
    (%web-maintenance-get-mode runtime out-mode)))

(defun web-maintenance-check (runtime admission-class &key (headers-capacity 0))
  "Evaluate `Maintenance::decision(admission-class)`. Returns `(values status admitted-p header-alist)`."
  (cffi:with-foreign-object (out-admitted :uint8)
    (setf (cffi:mem-ref out-admitted :uint8) 0)
    (multiple-value-bind (status packed)
        (call-with-resizable-out-bytes headers-capacity
          (lambda (out-ptr out-cap out-len)
            (%web-maintenance-check runtime admission-class out-admitted out-ptr out-cap out-len)))
      (if (= status +mandrill-status-ok+)
          (values status
                  (not (zerop (cffi:mem-ref out-admitted :uint8)))
                  (unpack-header-pairs packed))
          (values status nil nil)))))

(defun web-availability-configure (runtime config)
  "Configure `effect_server_web::availability::Availability` + `PreparedAvailability`."
  (with-utf8-foreign-slice (svc-p svc-l (availability-config-service config))
    (%call-with-availability-probes (availability-config-probes config)
      (lambda (probes-ptr probes-len)
        (cffi:with-foreign-object (raw '(:struct mandrill-availability-config))
          (set-foreign-slots! raw mandrill-availability-config
            (:slice service svc-p svc-l)
            (probes-ptr probes-ptr)
            (probes-len probes-len)
            (per-probe-timeout-ms (availability-config-per-probe-timeout-ms config))
            (overall-timeout-ms (availability-config-overall-timeout-ms config))
            (parallelism (availability-config-parallelism config))
            (use-maintenance-traffic-ready
             (if (availability-config-use-maintenance-traffic-ready config) 1 0)))
          (%web-availability-configure runtime raw))))))

(defun web-availability-report (runtime role &key (json-capacity 0))
  "Run availability probes for ROLE (`0=Health`, `1=Readiness`, `2=Liveness`).
Returns `(values status http-status accepting-traffic-p degraded-p json)`."
  (cffi:with-foreign-objects ((out-status :uint16)
                              (out-accepting :uint8)
                              (out-degraded :uint8))
    (setf (cffi:mem-ref out-status :uint16) 0
          (cffi:mem-ref out-accepting :uint8) 0
          (cffi:mem-ref out-degraded :uint8) 0)
    (multiple-value-bind (status json)
        (call-with-resizable-out-string json-capacity
          (lambda (out-ptr out-cap out-len)
            (%web-availability-report runtime role out-status out-accepting out-degraded
                                      out-ptr out-cap out-len)))
      (if (= status +mandrill-status-ok+)
          (values status
                  (cffi:mem-ref out-status :uint16)
                  (not (zerop (cffi:mem-ref out-accepting :uint8)))
                  (not (zerop (cffi:mem-ref out-degraded :uint8)))
                  json)
          (values status 0 nil nil nil)))))

(defun web-diagnostics-snapshot (runtime)
  "Capture a real OS process telemetry snapshot. Returns `(values status diagnostics-snapshot)`."
  (cffi:with-foreign-object (raw '(:struct mandrill-diagnostics-snapshot))
    (let ((st (%web-diagnostics-snapshot runtime raw)))
      (if (= st +mandrill-status-ok+)
          (cffi:with-foreign-slots ((timestamp-unix-ms process-id cpu-available cpu-us
                                     peak-rss-available working-set-available
                                     peak-rss-bytes working-set-bytes active-operations
                                     gc-collections-available managed-thread-pool-available)
                                    raw (:struct mandrill-diagnostics-snapshot))
            (values st
                    (make-diagnostics-snapshot
                     :timestamp-unix-ms timestamp-unix-ms
                     :process-id process-id
                     :cpu-available (not (zerop cpu-available))
                     :cpu-us cpu-us
                     :peak-rss-available (not (zerop peak-rss-available))
                     :working-set-available (not (zerop working-set-available))
                     :peak-rss-bytes peak-rss-bytes
                     :working-set-bytes working-set-bytes
                     :active-operations active-operations
                     :gc-collections-available (not (zerop gc-collections-available))
                     :managed-thread-pool-available (not (zerop managed-thread-pool-available)))))
          (values st nil)))))

(defun web-prometheus-inc-counter-labeled (runtime name help labels delta)
  "Increment a labeled Prometheus `IntCounterVec` (or unlabeled `IntCounter` when LABELS is NIL)."
  (with-foreign-slices ((n-p n-l (or name "")) (h-p h-l (or help "")))
    (with-header-pairs (lbl-p lbl-len labels)
      (%web-prometheus-inc-counter-labeled runtime n-p n-l h-p h-l lbl-p lbl-len delta))))

(defun web-prometheus-set-gauge (runtime name help labels value)
  "Set a Prometheus `Gauge` or labeled `GaugeVec` value."
  (with-foreign-slices ((n-p n-l (or name "")) (h-p h-l (or help "")))
    (with-header-pairs (lbl-p lbl-len labels)
      (%web-prometheus-set-gauge runtime n-p n-l h-p h-l lbl-p lbl-len (coerce value 'double-float)))))

(defun web-prometheus-observe-histogram (runtime name help labels buckets value)
  "Observe a sample on a Prometheus `Histogram` or labeled `HistogramVec`."
  (with-foreign-slices ((n-p n-l (or name "")) (h-p h-l (or help "")))
    (with-header-pairs (lbl-p lbl-len labels)
      (%call-with-f64-array buckets
        (lambda (b-ptr b-len)
          (%web-prometheus-observe-histogram runtime n-p n-l h-p h-l lbl-p lbl-len
                                             b-ptr b-len (coerce value 'double-float)))))))

(defun web-prometheus-start-loopback (runtime config)
  "Start isolated loopback Prometheus exporter. Returns `(values status bound-port)`."
  (with-foreign-slices ((ba-p ba-l (prometheus-host-config-bind-addr config))
                        (sp-p sp-l (prometheus-host-config-scrape-path config)))
    (cffi:with-foreign-object (raw '(:struct mandrill-prometheus-host-config))
      (set-foreign-slots! raw mandrill-prometheus-host-config
        (:slice bind-addr ba-p ba-l)
        (:slice scrape-path sp-p sp-l)
        (max-output-bytes (prometheus-host-config-max-output-bytes config))
        (concurrent-scrapes (prometheus-host-config-concurrent-scrapes config))
        (protocols (prometheus-host-config-protocols config)))
      (with-out-scalar (out-port :uint16)
        (%web-prometheus-start-loopback runtime raw out-port)))))

(defun web-prometheus-stop-loopback (runtime)
  "Stop isolated loopback Prometheus exporter and release `REGION_WEB` handles."
  (%web-prometheus-stop-loopback runtime))

;; Feature 3B: Full-Surface `crates/effect_server_web` Parity Bindings --------

(defconstant +mandrill-web-rate-allowed+ 0)
(defconstant +mandrill-web-rate-denied+ 1)
(defconstant +mandrill-web-rate-impossible-cost+ 2)
(defconstant +mandrill-web-rate-adaptation-required+ 3)

(defconstant +mandrill-web-identity-stage-verified-bearer+ 0)
(defconstant +mandrill-web-identity-stage-prepared-verified-bearer+ 1)
(defconstant +mandrill-web-identity-stage-verified-cookie+ 2)
(defconstant +mandrill-web-identity-stage-prepared-verified-cookie+ 3)
(defconstant +mandrill-web-identity-stage-server-antiforgery+ 4)

(def-rt-cfun "mandrill_web_i18n_preferences_init" %web-i18n-preferences-init
  ((runtime :pointer) (buffered :uint32) (maximum-offers :uint32) (offer-deadline-ms :uint64)))

(def-rt-cfun "mandrill_web_i18n_preferences_submit" %web-i18n-preferences-submit
  ((runtime :pointer)
   (user-ptr :pointer) (user-len mandrill-usize)
   (locale-ptr :pointer) (locale-len mandrill-usize)
   (out-accepted :pointer)))

(def-rt-cfun "mandrill_web_i18n_preferences_status" %web-i18n-preferences-status
  ((runtime :pointer)
   (out-has-persisted :pointer) (out-has-failure :pointer)
   (out-user-ptr :pointer) (out-user-cap mandrill-usize) (out-user-len :pointer)
   (out-locale-ptr :pointer) (out-locale-cap mandrill-usize) (out-locale-len :pointer)))

(def-rt-cfun "mandrill_web_i18n_resolve_cultures" %web-i18n-resolve-cultures
  ((runtime :pointer)
   (user-ptr :pointer) (user-len mandrill-usize)
   (accept-language-ptr :pointer) (accept-language-len mandrill-usize)
   (explicit-ui-ptr :pointer) (explicit-ui-len mandrill-usize)
   (explicit-fmt-ptr :pointer) (explicit-fmt-len mandrill-usize)
   (out-ui-ptr :pointer) (out-ui-cap mandrill-usize) (out-ui-len :pointer)
   (out-fmt-ptr :pointer) (out-fmt-cap mandrill-usize) (out-fmt-len :pointer)))

(def-rt-cfun "mandrill_web_session_admission_init" %web-session-admission-init
  ((runtime :pointer) (maximum :uint32)))

(def-rt-cfun "mandrill_web_session_acquire" %web-session-acquire
  ((runtime :pointer) (out-session-id :pointer)))

(def-rt-cfun "mandrill_web_session_release" %web-session-release
  ((runtime :pointer) (session-id :uint64)))

(def-rt-cfun "mandrill_web_session_active" %web-session-active
  ((runtime :pointer) (out-active :pointer)))

(def-rt-cfun "mandrill_web_session_admission_shutdown" %web-session-admission-shutdown
  ((runtime :pointer)))

(def-rt-cfun "mandrill_web_rate_limit_init" %web-rate-limit-init
  ((runtime :pointer) (capacity :uint64) (period-ms :uint64) (max-partitions :uint32)))

(def-rt-cfun "mandrill_web_rate_limit_enforce" %web-rate-limit-enforce
  ((runtime :pointer)
   (partition-ptr :pointer) (partition-len mandrill-usize)
   (cost :uint64) (now-utc-ms :int64)
   (out-allowed :pointer) (out-decision-code :pointer)
   (out-remaining :pointer) (out-retry-after-ms :pointer)))

(def-rt-cfun "mandrill_web_application_describe" %web-application-describe
  ((runtime :pointer)
   (listen-addr-ptr :pointer) (listen-addr-len mandrill-usize)
   (protocols :uint32)
   (out-startup-frames :pointer) (out-per-request-frames :pointer)
   (out-recipe-bytes :pointer) (out-work-bytes :pointer)
   (out-has-static-assets :pointer)))

(def-rt-cfun "mandrill_web_observability_configure" %web-observability-configure
  ((runtime :pointer) (enabled :uint8)
   (span-name-ptr :pointer) (span-name-len mandrill-usize)
   (max-concurrent-spans :uint32)))

(def-rt-cfun "mandrill_web_observability_status" %web-observability-status
  ((runtime :pointer)
   (out-enabled :pointer) (out-max-spans :pointer)
   (out-span-name-ptr :pointer) (out-span-name-cap mandrill-usize) (out-span-name-len :pointer)))

(def-rt-cfun "mandrill_web_dashboard_configure" %web-dashboard-configure
  ((runtime :pointer)
   (page-path-ptr :pointer) (page-path-len mandrill-usize)
   (live-path-ptr :pointer) (live-path-len mandrill-usize)
   (compat-path-ptr :pointer) (compat-path-len mandrill-usize)
   (html-bytes :uint64) (sse-frame-bytes :uint64) (max-sessions :uint32)
   (required-role-ptr :pointer) (required-role-len mandrill-usize)))

(def-rt-cfun "mandrill_web_dashboard_check_access" %web-dashboard-check-access
  ((runtime :pointer)
   (role-ptr :pointer) (role-len mandrill-usize)
   (out-allowed :pointer)
   (out-fragment-target-ptr :pointer) (out-fragment-target-cap mandrill-usize) (out-fragment-target-len :pointer)
   (out-snapshot :pointer)))

(def-rt-cfun "mandrill_web_database_status" %web-database-status
  ((runtime :pointer) (pool-id :uint64) (prepared-readiness :uint8)
   (out-ready :pointer) (out-sync-available :pointer)
   (out-cdc-ops :pointer) (out-main-wal-bytes :pointer) (out-revert-wal-bytes :pointer)
   (out-net-sent-bytes :pointer) (out-net-recv-bytes :pointer)))

(def-rt-cfun "mandrill_web_identity_stage_check" %web-identity-stage-check
  ((runtime :pointer) (stage-kind :uint32) (max-concurrent :uint32) (header-bytes mandrill-usize)
   (header-value-ptr :pointer) (header-value-len mandrill-usize)
   (out-admitted :pointer)))

(def-rt-cfun "mandrill_web_render_escaped_html" %web-render-escaped-html
  ((runtime :pointer)
   (prefix-markup-ptr :pointer) (prefix-markup-len mandrill-usize)
   (text-ptr :pointer) (text-len mandrill-usize)
   (suffix-markup-ptr :pointer) (suffix-markup-len mandrill-usize)
   (buffer-bytes mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(defun web-i18n-preferences-init (runtime buffered maximum-offers offer-deadline-ms)
  "Initialize a scoped `LocalePreferences` worker backed strictly by `REGION_WEB`."
  (%web-i18n-preferences-init runtime buffered maximum-offers offer-deadline-ms))

(defun web-i18n-preferences-submit (runtime user locale)
  "Submit an immutable `(user, locale)` update through `LocalePreferences::submit`.
Returns `(values status accepted-p)`."
  (with-foreign-slices ((u-p u-l (or user "")) (l-p l-l (or locale "")))
    (multiple-value-bind (st accepted)
        (with-out-scalar (out-acc :uint8)
          (%web-i18n-preferences-submit runtime u-p u-l l-p l-l out-acc))
      (values st (and (= st +mandrill-status-ok+) (not (zerop accepted)))))))

(defun web-i18n-preferences-status (runtime &key (user-capacity 0) (locale-capacity 0))
  "Inspect `LocalePreferences::status()`. Returns `(values status has-persisted-p has-failure-p user locale)`."
  (cffi:with-foreign-objects ((out-pers :uint8) (out-fail :uint8))
    (setf (cffi:mem-ref out-pers :uint8) 0
          (cffi:mem-ref out-fail :uint8) 0)
    (multiple-value-bind (st user locale)
        (call-with-two-resizable-outs
         (lambda (u-ptr u-cap u-len l-ptr l-cap l-len)
           (%web-i18n-preferences-status runtime out-pers out-fail u-ptr u-cap u-len l-ptr l-cap l-len))
         :first-string t
         :second-string t
         :initial-cap1 user-capacity
         :initial-cap2 locale-capacity)
      (if (= st +mandrill-status-ok+)
          (values st
                  (not (zerop (cffi:mem-ref out-pers :uint8)))
                  (not (zerop (cffi:mem-ref out-fail :uint8)))
                  user
                  locale)
          (values st nil nil nil nil)))))

(defun web-i18n-resolve-cultures (runtime &key (user "") (accept-language "")
                                               (explicit-ui "") (explicit-fmt "")
                                               (ui-capacity 0) (fmt-capacity 0))
  "Resolve effective UI and formatting cultures with preference precedence.
Returns `(values status ui-culture formatting-culture)`."
  (with-foreign-slices ((u-p u-l (or user ""))
                        (al-p al-l (or accept-language ""))
                        (eui-p eui-l (or explicit-ui ""))
                        (efmt-p efmt-l (or explicit-fmt "")))
    (call-with-two-resizable-outs
     (lambda (ui-ptr ui-cap ui-len fmt-ptr fmt-cap fmt-len)
       (%web-i18n-resolve-cultures runtime u-p u-l al-p al-l eui-p eui-l efmt-p efmt-l
                                   ui-ptr ui-cap ui-len fmt-ptr fmt-cap fmt-len))
     :first-string t
     :second-string t
     :initial-cap1 ui-capacity
     :initial-cap2 fmt-capacity)))

(defun web-session-admission-init (runtime maximum)
  "Initialize bounded `effect_server_web::admission::SessionAdmission` in `REGION_WEB`."
  (%web-session-admission-init runtime maximum))

(defun web-session-acquire (runtime)
  "Acquire one scoped `SessionAdmission` permit. Returns `(values status session-id)`."
  (with-out-scalar (out-sid :uint64)
    (%web-session-acquire runtime out-sid)))

(defun web-session-release (runtime session-id)
  "Release a previously acquired `SessionAdmission` permit handle."
  (%web-session-release runtime session-id))

(defun web-session-active (runtime)
  "Read active live session count from `SessionAdmission::active`. Returns `(values status active)`."
  (with-out-scalar (out-act 'mandrill-usize)
    (%web-session-active runtime out-act)))

(defun web-session-admission-shutdown (runtime)
  "Close new session admission and drain active permits via `SessionAdmission::shutdown`."
  (%web-session-admission-shutdown runtime))

(defun web-rate-limit-init (runtime capacity period-ms max-partitions)
  "Initialize `effect_server_web::admission::enforce_rate` backing in `REGION_WEB`."
  (%web-rate-limit-init runtime capacity period-ms max-partitions))

(defun web-rate-limit-enforce (runtime partition cost &key (now-utc-ms 0))
  "Evaluate `effect_server_web::admission::enforce_rate`.
Returns `(values status allowed-p decision-code remaining retry-after-ms)`."
  (with-utf8-foreign-slice (p-p p-l (or partition ""))
    (cffi:with-foreign-objects ((out-allowed :uint8)
                                (out-code :uint32)
                                (out-rem :uint64)
                                (out-retry :uint64))
      (setf (cffi:mem-ref out-allowed :uint8) 0
            (cffi:mem-ref out-code :uint32) 0
            (cffi:mem-ref out-rem :uint64) 0
            (cffi:mem-ref out-retry :uint64) 0)
      (let ((st (%web-rate-limit-enforce runtime p-p p-l cost now-utc-ms
                                         out-allowed out-code out-rem out-retry)))
        (if (= st +mandrill-status-ok+)
            (values st
                    (not (zerop (cffi:mem-ref out-allowed :uint8)))
                    (cffi:mem-ref out-code :uint32)
                    (cffi:mem-ref out-rem :uint64)
                    (cffi:mem-ref out-retry :uint64))
            (values st nil 0 0 0))))))

(defun web-application-describe (runtime listen-addr protocols)
  "Assemble an inert `PreparedWeb` via `web!` and query compiler-derived hook frame demands.
Returns `(values status startup-frames per-request-frames recipe-bytes work-bytes has-static-assets-p)`."
  (with-utf8-foreign-slice (l-p l-l (or listen-addr ""))
    (cffi:with-foreign-objects ((out-sf 'mandrill-usize)
                                (out-prf 'mandrill-usize)
                                (out-rb 'mandrill-usize)
                                (out-wb 'mandrill-usize)
                                (out-static :uint8))
      (setf (cffi:mem-ref out-sf 'mandrill-usize) 0
            (cffi:mem-ref out-prf 'mandrill-usize) 0
            (cffi:mem-ref out-rb 'mandrill-usize) 0
            (cffi:mem-ref out-wb 'mandrill-usize) 0
            (cffi:mem-ref out-static :uint8) 0)
      (let ((st (%web-application-describe runtime l-p l-l protocols
                                           out-sf out-prf out-rb out-wb out-static)))
        (if (= st +mandrill-status-ok+)
            (values st
                    (cffi:mem-ref out-sf 'mandrill-usize)
                    (cffi:mem-ref out-prf 'mandrill-usize)
                    (cffi:mem-ref out-rb 'mandrill-usize)
                    (cffi:mem-ref out-wb 'mandrill-usize)
                    (not (zerop (cffi:mem-ref out-static :uint8))))
            (values st 0 0 0 0 nil))))))

(defun web-observability-configure (runtime enabled span-name max-concurrent-spans)
  "Configure `effect_server_web::observability::Observability` policy in `REGION_WEB`."
  (with-utf8-foreign-slice (s-p s-l (or span-name ""))
    (%web-observability-configure runtime (if enabled 1 0) s-p s-l max-concurrent-spans)))

(defun web-observability-status (runtime &key (capacity 0))
  "Inspect active `Observability` policy. Returns `(values status enabled-p max-spans span-name)`."
  (cffi:with-foreign-objects ((out-en :uint8) (out-max :uint32))
    (setf (cffi:mem-ref out-en :uint8) 0
          (cffi:mem-ref out-max :uint32) 0)
    (multiple-value-bind (st span-name)
        (call-with-resizable-out-string capacity
          (lambda (out-ptr out-cap out-len)
            (%web-observability-status runtime out-en out-max out-ptr out-cap out-len)))
      (if (= st +mandrill-status-ok+)
          (values st
                  (not (zerop (cffi:mem-ref out-en :uint8)))
                  (cffi:mem-ref out-max :uint32)
                  span-name)
          (values st nil 0 nil)))))

(defun web-dashboard-configure (runtime page-path live-path compat-path
                                html-bytes sse-frame-bytes max-sessions required-role)
  "Configure `ProtectedDashboard` + `OperatorAccess` + `PreparedDashboardOutput` in `REGION_WEB`."
  (with-foreign-slices ((pp-p pp-l (or page-path ""))
                        (lp-p lp-l (or live-path ""))
                        (cp-p cp-l (or compat-path ""))
                        (rr-p rr-l (or required-role "")))
    (%web-dashboard-configure runtime pp-p pp-l lp-p lp-l cp-p cp-l
                              html-bytes sse-frame-bytes max-sessions rr-p rr-l)))

(defun web-dashboard-check-access (runtime role &key (target-capacity 0))
  "Evaluate `OperatorAccess` role check and capture dashboard snapshot + `FRAGMENT_TARGET`.
Returns `(values status allowed-p fragment-target diagnostics-snapshot)`."
  (with-utf8-foreign-slice (r-p r-l (or role ""))
    (cffi:with-foreign-objects ((out-allowed :uint8)
                                (raw '(:struct mandrill-diagnostics-snapshot)))
      (setf (cffi:mem-ref out-allowed :uint8) 0)
      (multiple-value-bind (st target)
          (call-with-resizable-out-string target-capacity
            (lambda (out-ptr out-cap out-len)
              (%web-dashboard-check-access runtime r-p r-l out-allowed
                                           out-ptr out-cap out-len raw)))
        (if (= st +mandrill-status-ok+)
            (cffi:with-foreign-slots ((timestamp-unix-ms process-id cpu-available cpu-us
                                       peak-rss-available working-set-available
                                       peak-rss-bytes working-set-bytes active-operations
                                       gc-collections-available managed-thread-pool-available)
                                      raw (:struct mandrill-diagnostics-snapshot))
              (values st
                      (not (zerop (cffi:mem-ref out-allowed :uint8)))
                      target
                      (make-diagnostics-snapshot
                       :timestamp-unix-ms timestamp-unix-ms
                       :process-id process-id
                       :cpu-available (not (zerop cpu-available))
                       :cpu-us cpu-us
                       :peak-rss-available (not (zerop peak-rss-available))
                       :working-set-available (not (zerop working-set-available))
                       :peak-rss-bytes peak-rss-bytes
                       :working-set-bytes working-set-bytes
                       :active-operations active-operations
                       :gc-collections-available (not (zerop gc-collections-available))
                       :managed-thread-pool-available (not (zerop managed-thread-pool-available)))))
            (values st nil nil nil))))))

(defun web-database-status (runtime pool-id &key (prepared-readiness nil))
  "Evaluate `effect_server_web::database::{readiness, readiness_prepared, sync_panel}`.
Returns `(values status ready-p sync-available-p cdc-ops main-wal-bytes revert-wal-bytes net-sent-bytes net-recv-bytes)`."
  (cffi:with-foreign-objects ((out-ready :uint8)
                              (out-sync :uint8)
                              (out-cdc :int64)
                              (out-mwal :uint64)
                              (out-rwal :uint64)
                              (out-sent 'mandrill-usize)
                              (out-recv 'mandrill-usize))
    (setf (cffi:mem-ref out-ready :uint8) 0
          (cffi:mem-ref out-sync :uint8) 0
          (cffi:mem-ref out-cdc :int64) 0
          (cffi:mem-ref out-mwal :uint64) 0
          (cffi:mem-ref out-rwal :uint64) 0
          (cffi:mem-ref out-sent 'mandrill-usize) 0
          (cffi:mem-ref out-recv 'mandrill-usize) 0)
    (let ((st (%web-database-status runtime pool-id (if prepared-readiness 1 0)
                                    out-ready out-sync out-cdc out-mwal out-rwal out-sent out-recv)))
      (if (= st +mandrill-status-ok+)
          (values st
                  (not (zerop (cffi:mem-ref out-ready :uint8)))
                  (not (zerop (cffi:mem-ref out-sync :uint8)))
                  (cffi:mem-ref out-cdc :int64)
                  (cffi:mem-ref out-mwal :uint64)
                  (cffi:mem-ref out-rwal :uint64)
                  (cffi:mem-ref out-sent 'mandrill-usize)
                  (cffi:mem-ref out-recv 'mandrill-usize))
          (values st nil nil 0 0 0 0 0)))))

(defun web-identity-stage-check (runtime stage-kind max-concurrent header-bytes header-value)
  "Evaluate `effect_server_web::identity` admitted stage check. Returns `(values status admitted-p)`."
  (with-utf8-foreign-slice (h-p h-l (or header-value ""))
    (multiple-value-bind (st admitted)
        (with-out-scalar (out-adm :uint8)
          (%web-identity-stage-check runtime stage-kind max-concurrent header-bytes h-p h-l out-adm))
      (values st (and (= st +mandrill-status-ok+) (not (zerop admitted)))))))

(defun web-render-escaped-html (runtime text buffer-bytes
                                &key (prefix-markup "") (suffix-markup "") (capacity 0))
  "Render escaped HTML via `PreparedHtmlWriter` into a regional `REGION_WEB` buffer.
Returns `(values status html-string)`."
  (with-foreign-slices ((p-p p-l (or prefix-markup ""))
                        (t-p t-l (or text ""))
                        (s-p s-l (or suffix-markup "")))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%web-render-escaped-html runtime p-p p-l t-p t-l s-p s-l
                                  buffer-bytes out-ptr out-cap out-len)))))
