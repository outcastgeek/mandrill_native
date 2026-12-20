;;;; cl/effect_server_web/security.lisp
;;;;
;;;; Declarative Layer-1 web security (`CSP` nonces, `HSTS`, `CORS`, `ETag`,
;;;; `OutputCache`, compression), runtime Vite manifest resolution, path-safe
;;;; `FileRange`/`ETag` static serving via binary-packed `web-read-static-file-full`,
;;;; RFC 5646 / BCP-47 locale negotiation, strong SHA-256 `ETag`/`If-None-Match`,
;;;; and Prometheus counters/scrape over `mandrill-ffi:web-*`.

(in-package #:effect-server-web)

;; Typed `WebError` ------------------------------------------------------------

(eff:def-status-error WebError (:unexpected WebUnexpectedStatus
                                :to-status web-error->status)
  (ffi:+mandrill-status-invalid-arg+        WebInvalidArg)
  (ffi:+mandrill-status-invalid-config+     WebInvalidConfig)
  (ffi:+mandrill-status-memory-underbudget+ WebMemoryUnderbudget)
  (ffi:+mandrill-status-no-slot+            WebNoSlot)
  (ffi:+mandrill-status-closed+             WebRuntimeClosed)
  (ffi:+mandrill-status-timeout+            WebTimeout)
  (ffi:+mandrill-status-cancelled+          WebCancelled)
  (ffi:+mandrill-status-not-found+          WebNotFound)
  (ffi:+mandrill-status-conflict+           WebConflict)
  (ffi:+mandrill-status-unauthorized+       WebUnauthorized)
  (ffi:+mandrill-status-forbidden+          WebForbidden)
  (ffi:+mandrill-status-io-error+           WebIoError)
  (ffi:+mandrill-status-protocol-error+     WebProtocolError)
  (ffi:+mandrill-status-internal-defect+    WebInternalDefect)
  (ffi:+mandrill-status-subsystem-disabled+ WebSubsystemDisabled))

(coalton-toplevel

  ;; Layer-1 feature flags & `WebSecurityConfig` -------------------------------

  (declare web-flag-none U32)
  (define web-flag-none 0)
  (declare web-flag-csp-nonce U32)
  (define web-flag-csp-nonce (lisp (-> U32) () ffi:+mandrill-web-flag-csp-nonce+))
  (declare web-flag-hsts U32)
  (define web-flag-hsts (lisp (-> U32) () ffi:+mandrill-web-flag-hsts+))
  (declare web-flag-compression U32)
  (define web-flag-compression (lisp (-> U32) () ffi:+mandrill-web-flag-compression+))
  (declare web-flag-cors U32)
  (define web-flag-cors (lisp (-> U32) () ffi:+mandrill-web-flag-cors+))
  (declare web-flag-etag U32)
  (define web-flag-etag (lisp (-> U32) () ffi:+mandrill-web-flag-etag+))
  (declare web-flag-output-cache U32)
  (define web-flag-output-cache (lisp (-> U32) () ffi:+mandrill-web-flag-output-cache+))

  (declare %u32-logand (U32 * U32 -> U32))
  (define (%u32-logand a b) (lisp (-> U32) (a b) (cl:logand a b)))

  (declare web-flags-or (U32 * U32 -> U32))
  (define (web-flags-or a b) (lisp (-> U32) (a b) (cl:logior a b)))

  (declare web-combine-flags ((List U32) -> U32))
  (define (web-combine-flags flags) (fold web-flags-or 0 flags)))

(eff:def-record WebSecurityConfig (:prefix web-config)
  (:feature-flags      :u32)
  (:hsts-max-age-secs  :u32)
  (:max-body-bytes     :u64)
  (:csp-policy         :string)
  (:cors-origin        :string)
  (:static-dir         :string)
  (:default-locale     :string))

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defun %fold-web-flags (flags)
    (cl:let ((mask 0))
      (cl:dolist (f flags mask)
        (cl:setf mask
                 (cl:logior mask
                            (cl:case f
                              (:none         0)
                              (:csp-nonce    ffi:+mandrill-web-flag-csp-nonce+)
                              (:hsts         ffi:+mandrill-web-flag-hsts+)
                              (:compression  ffi:+mandrill-web-flag-compression+)
                              (:cors         ffi:+mandrill-web-flag-cors+)
                              (:etag         ffi:+mandrill-web-flag-etag+)
                              (:output-cache ffi:+mandrill-web-flag-output-cache+)
                              (cl:otherwise
                               (cl:error "Unknown web-security-config flag ~S (supported: :none :csp-nonce :hsts :compression :cors :etag :output-cache)"
                                         f))))))))

  (cl:defun %csp-source-token (tok directive)
    (cl:cond
      ((cl:stringp tok) tok)
      ((cl:keywordp tok)
       (cl:case tok
         (:self             "'self'")
         (:none             "'none'")
         (:nonce            "'nonce'")
         (:unsafe-inline    "'unsafe-inline'")
         (:unsafe-eval      "'unsafe-eval'")
         (:strict-dynamic   "'strict-dynamic'")
         (:wasm-unsafe-eval "'wasm-unsafe-eval'")
         (:report-sample    "'report-sample'")
         (:data             "data:")
         (:blob             "blob:")
         (:https            "https:")
         (:http             "http:")
         (:ws               "ws:")
         (:wss              "wss:")
         (cl:otherwise
          (cl:error "web-security-config :csp directive ~S received unknown source keyword ~S"
                    directive tok))))
      (cl:t
       (cl:error "web-security-config :csp directive ~S source must be a keyword or string, got ~S"
                 directive tok))))

  (cl:defun %compile-csp-plist (plist)
    (cl:unless (cl:evenp (cl:length plist))
      (cl:error "web-security-config :csp plist must have even length, got ~S" plist))
    (cl:let ((clauses cl:nil))
      (cl:loop :for (dir sources) :on plist :by #'cl:cddr :do
        (cl:unless (cl:or (cl:keywordp dir) (cl:stringp dir))
          (cl:error "web-security-config :csp directive name must be a keyword or string, got ~S" dir))
        (cl:let* ((dir-name (cl:if (cl:keywordp dir)
                                   (cl:string-downcase (cl:symbol-name dir))
                                   dir))
                  (src-list (cl:cond
                              ((cl:or (cl:null sources) (cl:eq sources 'coalton:Nil)) cl:nil)
                              ((cl:listp sources) sources)
                              (cl:t (cl:list sources))))
                  (tokens (cl:mapcar (cl:lambda (tok) (%csp-source-token tok dir-name)) src-list)))
          (cl:push (cl:if tokens
                          (cl:format cl:nil "~A ~{~A~^ ~}" dir-name tokens)
                          dir-name)
                   clauses)))
      (cl:format cl:nil "~{~A~^; ~}" (cl:nreverse clauses)))))

(cl:defmacro web-security-config (cl:&rest opts)
  "Data-driven keyword constructor for `WebSecurityConfig` folding `:flags`, validating
   `:default-locale` via Rust `comptime-canonicalize-bcp47`, and compiling string or data-driven `:csp`:
     (web:web-security-config
       :flags (:csp-nonce :cors :etag :compression :output-cache)
       :max-body (eff:bytes 1 mb)
       :csp (:default-src (:self) :script-src (:self :nonce))
       :cors \"https://app.example\"
       :static-dir static-dir
       :default-locale :en-US)"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "web-security-config requires an even keyword plist, got ~S" opts))
  (cl:let ((flags 0)
           (hsts-max-age 0)
           (max-body cl:nil)
           (has-max-body cl:nil)
           (csp "")
           (cors-origin "")
           (static-dir "")
           (locale cl:nil)
           (has-locale cl:nil))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:flags
         (cl:setf flags
                  (cl:cond
                    ((cl:or (cl:null v) (cl:eq v 'coalton:Nil)) 0)
                    ((cl:listp v) (%fold-web-flags v))
                    (cl:t (cl:error "web-security-config :flags must be a static keyword list, got ~S" v)))))
        (:hsts-max-age (cl:setf hsts-max-age v))
        (:max-body     (cl:setf max-body v has-max-body cl:t))
        (:csp
         (cl:setf csp
                  (cl:if (cl:and (cl:consp v) (cl:keywordp (cl:first v)))
                         (%compile-csp-plist v)
                         v)))
        (:cors         (cl:setf cors-origin v))
        (:static-dir   (cl:setf static-dir v))
        (:default-locale
         (cl:setf locale
                  (cl:cond
                    ((cl:keywordp v)
                     (cl:multiple-value-bind (canon st diag)
                         (ffi:comptime-canonicalize-bcp47 (cl:symbol-name v))
                       (cl:unless (cl:= st ffi:+comptime-ok+)
                         (cl:error "web-security-config: invalid BCP-47 :default-locale ~S (~A)" v diag))
                       canon))
                    ((cl:and (cl:stringp v) (cl:plusp (cl:length v)))
                     (cl:multiple-value-bind (canon st diag)
                         (ffi:comptime-canonicalize-bcp47 v)
                       (cl:unless (cl:= st ffi:+comptime-ok+)
                         (cl:error "web-security-config: invalid BCP-47 :default-locale ~S (~A)" v diag))
                       canon))
                    (cl:t v))
                  has-locale cl:t))
        (cl:otherwise
         (cl:error "Unknown web-security-config option ~S (allowed: :flags :hsts-max-age :max-body :csp :cors :static-dir :default-locale)" k))))
    (cl:unless has-max-body
      (cl:error "web-security-config requires explicit :max-body (no magic byte default)"))
    (cl:unless has-locale
      (cl:error "web-security-config requires explicit :default-locale"))
    `(%make-web-security-config ,flags ,hsts-max-age ,max-body ,csp ,cors-origin ,static-dir ,locale)))

;; Value structs ---------------------------------------------------------------

(eff:def-record CspHeaderResult (:prefix csp-header)
  (:nonce  :string)
  (:header :string :accessor csp-header-value))

(eff:def-record StaticFileResponse (:prefix static-file)
  (:status        :u16)
  (:content-type  :string)
  (:etag          :string)
  (:cache-control :string)
  (:content-range (:opt :string))
  (:headers       (:list srv:HeaderPair))
  (:body          :octets))

(coalton-toplevel

  (declare %make-web-security-config (U32 * U32 * U64 * String * String * String * String -> (Result WebError WebSecurityConfig)))
  (define (%make-web-security-config feature-flags hsts-max-age-secs max-body-bytes
                                     csp-policy cors-origin static-dir default-locale)
    (let ((unknown-bits
            (lisp (-> U32) (feature-flags)
              (cl:logand feature-flags
                         (cl:lognot (cl:logior ffi:+mandrill-web-flag-csp-nonce+
                                               ffi:+mandrill-web-flag-hsts+
                                               ffi:+mandrill-web-flag-compression+
                                               ffi:+mandrill-web-flag-cors+
                                               ffi:+mandrill-web-flag-etag+
                                               ffi:+mandrill-web-flag-output-cache+)))))
          (nonce-on (not (== (%u32-logand feature-flags web-flag-csp-nonce) 0)))
          (hsts-on  (not (== (%u32-logand feature-flags web-flag-hsts) 0)))
          (cors-on  (not (== (%u32-logand feature-flags web-flag-cors) 0))))
      (cond
        ((not (== unknown-bits 0))
         (Err (WebInvalidConfig "web-security-config: unrecognized feature-flags bits set")))
        ((== max-body-bytes 0)
         (Err (WebInvalidConfig "web-security-config: max-body-bytes must be >= 1")))
        ((and nonce-on (eff:str-blank? csp-policy))
         (Err (WebInvalidConfig "web-security-config: csp-policy must be non-empty when CSP nonce flag is enabled")))
        ((and hsts-on (== hsts-max-age-secs 0))
         (Err (WebInvalidConfig "web-security-config: hsts-max-age-secs must be >= 1 when HSTS flag is enabled")))
        ((and cors-on (eff:str-blank? cors-origin))
         (Err (WebInvalidConfig "web-security-config: cors-origin must be non-empty when CORS flag is enabled")))
        (True
         (Ok (WebSecurityConfig feature-flags hsts-max-age-secs max-body-bytes
                                csp-policy cors-origin static-dir default-locale))))))

  (declare static-file-body-string (StaticFileResponse -> (Result String String)))
  (define (static-file-body-string r) (eff:octets->string (.body r)))

  ;; Pure Rust-Backed Locale & RFC 9110 ETag Pushdowns -------------------------

  (declare %map-web-string-result (String * (Result I32 String) -> (Result WebError String)))
  (define (%map-web-string-result ctx res)
    (match res
      ((Ok s)   (Ok s))
      ((Err st) (Err (web-error-from-status st ctx)))))

  (declare web-canonicalize-locale (String -> (Result WebError String)))
  (define (web-canonicalize-locale raw-locale)
    "Canonicalize an RFC 5646 / BCP-47 language tag via Rust `CultureId`."
    (%map-web-string-result
     "web-canonicalize-locale"
     (lisp (-> (Result I32 String)) (raw-locale)
       (rt:ffi-result (ffi:web-canonicalize-locale raw-locale)))))

  (declare web-culture-primary-subtag (String -> (Result WebError String)))
  (define (web-culture-primary-subtag raw-locale)
    "Extract the validated lowercase primary language subtag from a BCP-47 tag in Rust."
    (%map-web-string-result
     "web-culture-primary-subtag"
     (lisp (-> (Result I32 String)) (raw-locale)
       (rt:ffi-result (ffi:web-culture-primary-subtag raw-locale)))))

  (declare web-negotiate-locale (String * (List (Tuple String String)) * String -> (Result WebError String)))
  (define (web-negotiate-locale accept-language supported-pairs default-locale)
    "Negotiate winning canonical locale from `accept-language` against `(candidate, canonical)` pairs in Rust."
    (let ((sup-alist (eff:pairs->cl-alist supported-pairs)))
      (%map-web-string-result
       "web-negotiate-locale"
       (lisp (-> (Result I32 String)) (accept-language sup-alist default-locale)
         (rt:ffi-result (ffi:web-negotiate-locale accept-language sup-alist default-locale))))))

  (declare web-compute-etag (eff:Octets -> (Result WebError String)))
  (define (web-compute-etag body)
    "Compute a strong RFC 9110 quoted SHA-256 `ETag` (`\"<64 hex>\"`) over `body` in Rust."
    (%map-web-string-result
     "web-compute-etag"
     (lisp (-> (Result I32 String)) (body)
       (rt:ffi-result (ffi:web-compute-etag body)))))

  (declare web-if-none-match (String * String -> Boolean))
  (define (web-if-none-match header etag)
    "Evaluate RFC 9110 §13.1.2 `If-None-Match` (weak comparison) against `etag` in Rust."
    (lisp (-> Boolean) (header etag)
      (cl:multiple-value-bind (st matched-p)
          (ffi:web-if-none-match header etag)
        (cl:and (cl:= st ffi:+mandrill-status-ok+) (cl:not (cl:null matched-p))))))

  ;; Layer-1 security, Vite, static serving, & Prometheus effects --------------

  (define (%web-ffi ctx f)
    (do
      (rt-raw <- (eff:asks-rt eff:web-handle))
      (eff:from-ffi-rt web-error-from-status rt-raw ctx (fn () (f rt-raw)))))

  (declare web-configure ((eff:HasWeb :r) => WebSecurityConfig -> (eff:Effect :r WebError Unit)))
  (define (web-configure (WebSecurityConfig flags hsts max-body csp cors sdir dloc))
    (%web-ffi "web-configure"
      (fn (rt-raw)
        (lisp (-> (Result I32 Unit)) (rt-raw flags hsts max-body csp cors sdir dloc)
          (rt:ffi-status
           (ffi:web-configure rt-raw
                              :feature-flags flags :hsts-max-age-secs hsts
                              :max-body-bytes max-body :csp-policy csp
                              :cors-origin cors :static-dir sdir :default-locale dloc))))))

  (declare web-generate-csp-header ((eff:HasWeb :r) => Void -> (eff:Effect :r WebError CspHeaderResult)))
  (define (web-generate-csp-header)
    "Generate a fresh CSPRNG per-request CSP nonce and header with automatic Rust two-phase sizing."
    (%web-ffi "web-generate-csp-header"
      (fn (rt-raw)
        (let ((mk CspHeaderResult))
          (lisp (-> (Result I32 CspHeaderResult)) (rt-raw mk)
            (cl:multiple-value-bind (st nonce header)
                (ffi:web-generate-csp-header rt-raw)
              (cl:if (cl:zerop st)
                     (rt:make-result-ok (coalton:call-coalton-function mk (cl:or nonce "") (cl:or header "")))
                     (rt:make-result-err st))))))))

  (declare web-check-cors-origin ((eff:HasWeb :r) => String -> (eff:Effect :r WebError Boolean)))
  (define (web-check-cors-origin origin)
    (eff:eff-catch-some
     (eff:eff-map (fn (_) True)
       (%web-ffi "web-check-cors-origin"
         (fn (rt-raw) (lisp (-> (Result I32 Unit)) (rt-raw origin)
                        (rt:ffi-status (ffi:web-check-cors-origin rt-raw origin))))))
     (fn (err) (match err ((WebForbidden _) (Some (eff:eff-succeed False))) (_ None)))))

  (declare web-load-vite-manifest ((eff:HasWeb :r) => String -> (eff:Effect :r WebError UFix)))
  (define (web-load-vite-manifest static-dir)
    (do
      (eff:require (not (eff:str-blank? static-dir))
                   (WebInvalidArg "web-load-vite-manifest: static-dir must not be empty"))
      (%web-ffi "web-load-vite-manifest"
        (fn (rt-raw) (lisp (-> (Result I32 UFix)) (rt-raw static-dir)
                       (rt:ffi-result (ffi:web-load-vite-manifest rt-raw static-dir)))))))

  (declare web-resolve-vite-asset ((eff:HasWeb :r) => String -> (eff:Effect :r WebError String)))
  (define (web-resolve-vite-asset logical-key)
    (do
      (eff:require-non-empty logical-key (WebInvalidArg "web-resolve-vite-asset: logical-key must not be empty"))
      (%web-ffi "web-resolve-vite-asset"
        (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw logical-key)
                       (rt:ffi-result (ffi:web-resolve-vite-asset rt-raw logical-key)))))))

  (declare %decode-static-file-response (U16 * eff:RawVal * eff:RawVal -> StaticFileResponse))
  (define (%decode-static-file-response http-st hdr-alist raw-body)
    (let ((mk-hdr srv:make-header-pair)
          (empty-bytes (eff:octets-empty))
          (some-fn (the (String -> (Optional String)) Some))
          (none-val (the (Optional String) None)))
      (let ((ctype (lisp (-> String) (hdr-alist)
                     (cl:or (cl:cdr (cl:assoc "content-type" hdr-alist :test #'cl:string-equal))
                            "application/octet-stream")))
            (etag (lisp (-> String) (hdr-alist)
                    (cl:or (cl:cdr (cl:assoc "etag" hdr-alist :test #'cl:string-equal))
                           "")))
            (cache-ctl (lisp (-> String) (hdr-alist)
                         (cl:or (cl:cdr (cl:assoc "cache-control" hdr-alist :test #'cl:string-equal))
                                "")))
            (crange (lisp (-> (Optional String)) (hdr-alist some-fn none-val)
                      (cl:let ((pair (cl:assoc "content-range" hdr-alist :test #'cl:string-equal)))
                        (cl:if (cl:and pair (cl:plusp (cl:length (cl:cdr pair))))
                               (coalton:call-coalton-function some-fn (cl:cdr pair))
                               none-val))))
            (hdrs (lisp (-> (List srv:HeaderPair)) (hdr-alist mk-hdr)
                    (cl:mapcar (cl:lambda (p) (coalton:call-coalton-function mk-hdr (cl:car p) (cl:cdr p)))
                               hdr-alist)))
            (body (lisp (-> eff:Octets) (raw-body empty-bytes)
                    (cl:or raw-body empty-bytes))))
        (StaticFileResponse http-st ctype etag cache-ctl crange hdrs body))))

  (declare web-read-static-file-full
           ((eff:HasWeb :r)
            => (Optional String) * (Optional String) * String
               * (Optional String) * (Optional String) * U32 * Boolean
            -> (eff:Effect :r WebError StaticFileResponse)))
  (define (web-read-static-file-full prefix root-dir req-path range-header if-none-match max-age-secs immutable?)
    "Read a path-safe static file with binary-packed RFC 9110 headers (`Content-Type`, `ETag`,
     `Cache-Control`, `Accept-Ranges`, `Content-Range`) and body via `ffi:web-read-static-file-full`."
    (let ((pfx-str   (eff:opt-or "" prefix))
          (root-str  (eff:opt-or "" root-dir))
          (range-str (eff:opt-or "" range-header))
          (inm-str   (eff:opt-or "" if-none-match)))
      (%web-ffi "web-read-static-file-full"
        (fn (rt-raw)
          (let ((decode %decode-static-file-response))
            (lisp (-> (Result I32 StaticFileResponse))
                  (rt-raw pfx-str root-str req-path range-str inm-str max-age-secs immutable? decode)
              (cl:multiple-value-bind (st http-st hdr-alist body)
                  (ffi:web-read-static-file-full
                   rt-raw req-path
                   :prefix pfx-str
                   :root-dir root-str
                   :range-header range-str
                   :if-none-match inm-str
                   :max-age-secs max-age-secs
                   :immutable immutable?
                   :as-string cl:nil)
                (cl:if (cl:zerop st)
                       (rt:make-result-ok (coalton:call-coalton-function decode http-st hdr-alist body))
                       (rt:make-result-err st)))))))))

  (declare web-read-static-file ((eff:HasWeb :r) => String * (Optional String) * (Optional String) -> (eff:Effect :r WebError StaticFileResponse)))
  (define (web-read-static-file rel-path range-header if-none-match)
    "Read a path-safe static file relative to configured `:static-dir` via `ffi:web-read-static-file-full`."
    (web-read-static-file-full None None rel-path range-header if-none-match 0 False))

  (declare web-prometheus-inc-counter ((eff:HasWeb :r) => String * String * U64 -> (eff:Effect :r WebError Unit)))
  (define (web-prometheus-inc-counter name help delta)
    (do
      (eff:require (not (eff:str-blank? name)) (WebInvalidArg "web-prometheus-inc-counter: metric name must not be empty"))
      (eff:require (not (eff:str-blank? help)) (WebInvalidArg "web-prometheus-inc-counter: metric help must not be empty"))
      (%web-ffi "web-prometheus-inc-counter"
        (fn (rt-raw) (lisp (-> (Result I32 Unit)) (rt-raw name help delta)
                       (rt:ffi-status (ffi:web-prometheus-inc-counter rt-raw name help delta)))))))

  (declare web-prometheus-scrape ((eff:HasWeb :r) => Void -> (eff:Effect :r WebError String)))
  (define (web-prometheus-scrape)
    (%web-ffi "web-prometheus-scrape"
      (fn (rt-raw) (lisp (-> (Result I32 String)) (rt-raw)
                     (rt:ffi-result (ffi:web-prometheus-scrape rt-raw)))))))
