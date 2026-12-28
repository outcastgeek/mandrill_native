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

(rt:defmacro! web-security-config (cl:&rest opts)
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

(eff:def-record StaticFileMeta (:prefix static-file-meta)
  (:status     :u16)
  (:total-size :u64)
  (:headers    :string)
  (:body       :octets))

(coalton-toplevel

  (declare %make-web-security-config (U32 * U32 * U64 * String * String * String * String -> (Result WebError WebSecurityConfig)))
  (define (%make-web-security-config feature-flags hsts-max-age-secs max-body-bytes
                                     csp-policy cors-origin static-dir default-locale)
    (let ((flags-valid?
            (lisp (-> Boolean) (feature-flags)
              (fk:web-feature-flags-valid-p feature-flags)))
          (nonce-on (not (== (%u32-logand feature-flags web-flag-csp-nonce) 0)))
          (hsts-on  (not (== (%u32-logand feature-flags web-flag-hsts) 0)))
          (cors-on  (not (== (%u32-logand feature-flags web-flag-cors) 0)))
          (hsts-ok?
            (lisp (-> Boolean) (hsts-max-age-secs)
              (fk:validate-hsts-policy-p hsts-max-age-secs cl:t cl:nil)))
          (cors-ok?
            (lisp (-> Boolean) ()
              (fk:validate-cors-policy-p cl:nil cl:nil cl:t cl:nil cl:nil cl:nil 0))))
      (cond
        ((not flags-valid?)
         (Err (WebInvalidConfig "web-security-config: unrecognized feature-flags bits set")))
        ((== max-body-bytes 0)
         (Err (WebInvalidConfig "web-security-config: max-body-bytes must be >= 1")))
        ((and nonce-on (eff:str-blank? csp-policy))
         (Err (WebInvalidConfig "web-security-config: csp-policy must be non-empty when CSP nonce flag is enabled")))
        ((and hsts-on (not hsts-ok?))
         (Err (WebInvalidConfig "web-security-config: hsts-max-age-secs must be >= 1 when HSTS flag is enabled")))
        ((and cors-on (or (eff:str-blank? cors-origin) (not cors-ok?)))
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

  (declare web-static-file-meta
           ((eff:HasWeb :r)
            => String * (Optional String) * (Optional String)
            -> (eff:Effect :r WebError StaticFileMeta)))
  (define (web-static-file-meta rel-path range-header if-none-match)
    "Read a path-safe static file with authoritative HTTP status, total byte size,
     text header block (`Name: Value\\n`), and body bytes via `ffi:web-read-static-file-meta`."
    (let ((range-str (eff:opt-or "" range-header))
          (inm-str   (eff:opt-or "" if-none-match)))
      (%web-ffi "web-read-static-file-meta"
        (fn (rt-raw)
          (let ((mk StaticFileMeta)
                (empty-bytes (eff:octets-empty)))
            (lisp (-> (Result I32 StaticFileMeta))
                  (rt-raw rel-path range-str inm-str mk empty-bytes)
              (cl:multiple-value-bind (st http-st total-size headers body)
                  (ffi:web-read-static-file-meta
                   rt-raw rel-path
                   :range-header range-str
                   :if-none-match inm-str
                   :as-string cl:nil)
                (cl:if (cl:zerop st)
                       (rt:make-result-ok
                        (coalton:call-coalton-function
                         mk http-st total-size (cl:or headers "") (cl:or body empty-bytes)))
                       (rt:make-result-err st)))))))))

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

;; Phase R12 / Domain 19 Full Policy, TrustedForwarding, & CORS Preflight ------

(eff:def-enum ForwardedHeaderKind (:prefix forwarded-header-kind
                                   :code-type :u32
                                   :code-fn forwarded-header-kind-code
                                   :from-code forwarded-header-kind-from-code
                                   :json cl:nil :sql cl:nil :html cl:nil)
  (ForwardedNone     :none     :code ffi:+mandrill-forwarded-none+)
  (ForwardedStandard :standard :code ffi:+mandrill-forwarded-standard+)
  (ForwardedLegacy   :legacy   :code ffi:+mandrill-forwarded-legacy+))

(eff:def-record WebPolicyConfig (:prefix web-policy :builder web-policy-config)
  (:feature-flags                  :u32                :default 0)
  (:hsts-include-subdomains        :bool               :default coalton:False)
  (:hsts-preload                   :bool               :default coalton:False)
  (:cors-credentials               :bool               :default coalton:False)
  (:hsts-max-age-secs              :u64                :default 0)
  (:max-body-bytes                 :u64                :default 0)
  (:cors-max-age-secs              :u64                :default 0)
  (:forwarded-header-kind          ForwardedHeaderKind :default effect-server-web:ForwardedNone)
  (:forwarded-max-hops             :u32                :default 0)
  (:method-override-form-max-bytes :u64                :default 0)
  (:static-append-index            :bool               :default coalton:False)
  (:compression-level              :i32                :default 0)
  (:csp-policy                     :string             :default "")
  (:referrer-policy                :string             :default "")
  (:frame-options                  :string             :default "")
  (:cors-origins                   :string             :default "")
  (:cors-methods                   :string             :default "")
  (:cors-headers                   :string             :default "")
  (:cors-expose-headers            :string             :default "")
  (:forwarded-peers                :string             :default "")
  (:method-override-methods        :string             :default "")
  (:method-override-header         :string             :default "")
  (:method-override-form-field     :string             :default "")
  (:static-prefix                  :string             :default "")
  (:static-dir                     :string             :default "")
  (:default-locale                 :string             :default ""))

(eff:def-record ForwardingResolution (:prefix forwarding-resolution)
  (:client    :string)
  (:scheme    :string)
  (:authority :string))

(eff:def-record CorsPreflightResult (:prefix cors-preflight)
  (:allowed :bool)
  (:headers (:list srv:HeaderPair)))

(cl:defun %split-csv-tokens (raw)
  "Split comma-separated RAW string into trimmed non-empty token strings."
  (cl:when (cl:and (cl:stringp raw) (cl:plusp (cl:length raw)))
    (cl:let ((out cl:nil)
             (start 0)
             (len (cl:length raw)))
      (cl:loop :for idx :from 0 :to len
               :when (cl:or (cl:= idx len) (cl:char= (cl:char raw idx) #\,))
               :do (cl:let ((tok (cl:string-trim '(#\Space #\Tab #\Return #\Newline)
                                                 (cl:subseq raw start idx))))
                     (cl:when (cl:plusp (cl:length tok))
                       (cl:push tok out)))
                   (cl:setf start (cl:1+ idx)))
      (cl:nreverse out))))

(cl:defun %csv-has-wildcard-p (raw)
  (cl:member "*" (%split-csv-tokens raw) :test #'cl:string=))

(cl:defun %csv-has-safe-method-p (raw)
  (cl:some (cl:lambda (tok)
             (cl:member (cl:string-upcase tok) '("GET" "HEAD" "OPTIONS" "TRACE")
                        :test #'cl:string=))
           (%split-csv-tokens raw)))

(cl:defun %web-policy-config->ffi (cfg)
  (ffi:make-web-policy-config
   :feature-flags (web-policy-feature-flags cfg)
   :hsts-include-subdomains (web-policy-hsts-include-subdomains cfg)
   :hsts-preload (web-policy-hsts-preload cfg)
   :cors-credentials (web-policy-cors-credentials cfg)
   :hsts-max-age-secs (web-policy-hsts-max-age-secs cfg)
   :max-body-bytes (web-policy-max-body-bytes cfg)
   :cors-max-age-secs (web-policy-cors-max-age-secs cfg)
   :forwarded-header-kind (forwarded-header-kind-code (web-policy-forwarded-header-kind cfg))
   :forwarded-max-hops (web-policy-forwarded-max-hops cfg)
   :method-override-form-max-bytes (web-policy-method-override-form-max-bytes cfg)
   :static-append-index (web-policy-static-append-index cfg)
   :compression-level (web-policy-compression-level cfg)
   :csp-policy (web-policy-csp-policy cfg)
   :referrer-policy (web-policy-referrer-policy cfg)
   :frame-options (web-policy-frame-options cfg)
   :cors-origins (web-policy-cors-origins cfg)
   :cors-methods (web-policy-cors-methods cfg)
   :cors-headers (web-policy-cors-headers cfg)
   :cors-expose-headers (web-policy-cors-expose-headers cfg)
   :forwarded-peers (web-policy-forwarded-peers cfg)
   :method-override-methods (web-policy-method-override-methods cfg)
   :method-override-header (web-policy-method-override-header cfg)
   :method-override-form-field (web-policy-method-override-form-field cfg)
   :static-prefix (web-policy-static-prefix cfg)
   :static-dir (web-policy-static-dir cfg)
   :default-locale (web-policy-default-locale cfg)))

(coalton-toplevel

  (declare validate-web-policy-config (WebPolicyConfig -> (Result WebError WebPolicyConfig)))
  (define (validate-web-policy-config cfg)
    "Validate `WebPolicyConfig` against certified ACL2 Domain 19 `mandrill-formal-kernels` predicates."
    (let ((flags     (.feature-flags cfg))
          (hsts-sub  (.hsts-include-subdomains cfg))
          (hsts-pre  (.hsts-preload cfg))
          (hsts-age  (.hsts-max-age-secs cfg))
          (max-body  (.max-body-bytes cfg))
          (cors-cred (.cors-credentials cfg))
          (cors-age  (.cors-max-age-secs cfg))
          (c-orig    (.cors-origins cfg))
          (c-meth    (.cors-methods cfg))
          (c-hdrs    (.cors-headers cfg))
          (c-exp     (.cors-expose-headers cfg))
          (fwd-kind  (.forwarded-header-kind cfg))
          (fwd-hops  (.forwarded-max-hops cfg))
          (fwd-peers (.forwarded-peers cfg))
          (mo-meth   (.method-override-methods cfg))
          (mo-field  (.method-override-form-field cfg))
          (mo-max    (.method-override-form-max-bytes cfg)))
      (let ((hsts-on  (not (== (%u32-logand flags web-flag-hsts) 0)))
            (cors-on  (not (== (%u32-logand flags web-flag-cors) 0)))
            (fk-kind  (match fwd-kind
                        ((ForwardedNone)     (the I32 -1))
                        ((ForwardedStandard) (lisp (-> I32) () (fk:web-fwd-standard)))
                        ((ForwardedLegacy)   (lisp (-> I32) () (fk:web-fwd-legacy))))))
        (let ((flags-ok (lisp (-> Boolean) (flags) (fk:web-feature-flags-valid-p flags)))
              (hsts-ok  (lisp (-> Boolean) (hsts-on hsts-age hsts-sub hsts-pre)
                          (cl:if (cl:and (cl:not hsts-on) (cl:zerop hsts-age))
                                 cl:t
                                 (fk:validate-hsts-policy-p hsts-age hsts-sub hsts-pre))))
              (cors-ok  (lisp (-> Boolean) (cors-on c-orig cors-cred c-meth c-hdrs c-exp cors-age)
                          (cl:let ((orig-toks (%split-csv-tokens c-orig))
                                   (wc-orig   (%csv-has-wildcard-p c-orig)))
                            (cl:if (cl:and (cl:not cors-on) (cl:not wc-orig) (cl:null orig-toks))
                                   cl:t
                                   (cl:let ((meth-toks (%split-csv-tokens c-meth)))
                                     (fk:validate-cors-policy-p
                                      wc-orig cors-cred
                                      (cl:not (cl:null meth-toks))
                                      (%csv-has-wildcard-p c-meth)
                                      (%csv-has-wildcard-p c-hdrs)
                                      (%csv-has-wildcard-p c-exp)
                                      cors-age))))))
              (fwd-ok   (lisp (-> Boolean) (fk-kind fwd-peers fwd-hops)
                          (cl:if (cl:< fk-kind 0)
                                 cl:t
                                 (fk:validate-trusted-forwarding-p
                                  (cl:length (%split-csv-tokens fwd-peers))
                                  fwd-hops fk-kind))))
              (mo-ok    (lisp (-> Boolean) (mo-meth mo-field mo-max max-body)
                          (cl:let ((meth-toks (%split-csv-tokens mo-meth)))
                            (cl:if (cl:null meth-toks)
                                   cl:t
                                   (cl:let ((eff-form (cl:if (cl:plusp mo-max) mo-max 1))
                                            (eff-lim  (cl:if (cl:plusp max-body) max-body (cl:max 1 mo-max)))
                                            (eff-fld  (cl:if (cl:plusp (cl:length (cl:string-trim '(#\Space #\Tab) mo-field)))
                                                             mo-field
                                                             "_method")))
                                     (fk:validate-method-override-p
                                      cl:nil
                                      (%csv-has-safe-method-p mo-meth)
                                      (cl:zerop (cl:length eff-fld))
                                      eff-form
                                      eff-lim)))))))
          (cond
            ((not flags-ok)
             (Err (WebInvalidConfig "web-configure-policy: unrecognized feature-flags bits set")))
            ((not hsts-ok)
             (Err (WebInvalidConfig "web-configure-policy: invalid HSTS policy (max-age > 0; preload requires includeSubDomains)")))
            ((not cors-ok)
             (Err (WebInvalidConfig "web-configure-policy: invalid CORS policy (non-empty methods; credentials forbids wildcards)")))
            ((not fwd-ok)
             (Err (WebInvalidConfig "web-configure-policy: invalid TrustedForwarding policy (trusted peers and max-hops must be > 0)")))
            ((not mo-ok)
             (Err (WebInvalidConfig "web-configure-policy: invalid MethodOverride policy (no safe methods; form <= max_body_bytes)")))
            (True
             (Ok cfg)))))))

  (declare web-configure-policy ((eff:HasWeb :r) => WebPolicyConfig -> (eff:Effect :r WebError Unit)))
  (define (web-configure-policy cfg)
    "Validate and apply full Layer-1 `WebPolicyConfig` (CSP, HSTS, CORS, TrustedForwarding, MethodOverride, compression, static, i18n)."
    (do
      (valid <- (eff:eff-from-result (validate-web-policy-config cfg)))
      (%web-ffi "web-configure-policy"
        (fn (rt-raw)
          (lisp (-> (Result I32 Unit)) (rt-raw valid)
            (rt:ffi-status (ffi:web-configure-policy rt-raw (%web-policy-config->ffi valid))))))))

  (declare web-resolve-forwarding
           ((eff:HasWeb :r) => String * (List srv:HeaderPair)
            -> (eff:Effect :r WebError ForwardingResolution)))
  (define (web-resolve-forwarding peer-addr headers)
    "Resolve effective client IP, scheme, and authority via configured `TrustedForwarding`."
    (let ((hdr-alist (eff:pairs->cl-alist
                      (map (fn (pair) (Tuple (srv:header-pair-name pair) (srv:header-pair-value pair)))
                           headers))))
      (%web-ffi "web-resolve-forwarding"
        (fn (rt-raw)
          (let ((mk ForwardingResolution))
            (lisp (-> (Result I32 ForwardingResolution)) (rt-raw peer-addr hdr-alist mk)
              (cl:multiple-value-bind (st client scheme authority)
                  (ffi:web-resolve-forwarding rt-raw peer-addr hdr-alist)
                (cl:if (cl:zerop st)
                       (rt:make-result-ok
                        (coalton:call-coalton-function mk
                                                       (cl:or client "")
                                                       (cl:or scheme "")
                                                       (cl:or authority "")))
                       (rt:make-result-err st)))))))))

  (declare web-check-cors-preflight
           ((eff:HasWeb :r) => String * String * String
            -> (eff:Effect :r WebError CorsPreflightResult)))
  (define (web-check-cors-preflight origin req-method req-headers)
    "Evaluate a CORS preflight request via Rust `CorsPolicy::native()`."
    (%web-ffi "web-check-cors-preflight"
      (fn (rt-raw)
        (let ((mk CorsPreflightResult)
              (mk-hdr srv:make-header-pair))
          (lisp (-> (Result I32 CorsPreflightResult)) (rt-raw origin req-method req-headers mk mk-hdr)
            (cl:multiple-value-bind (st allowed-p hdr-alist)
                (ffi:web-check-cors-preflight rt-raw origin req-method req-headers)
              (cl:if (cl:zerop st)
                     (rt:make-result-ok
                      (coalton:call-coalton-function
                       mk
                       (cl:not (cl:null allowed-p))
                       (cl:mapcar (cl:lambda (p)
                                    (coalton:call-coalton-function mk-hdr (cl:car p) (cl:cdr p)))
                                  hdr-alist)))
                     (rt:make-result-err st)))))))))
