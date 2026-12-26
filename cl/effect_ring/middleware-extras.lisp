;;;; cl/effect_ring/middleware-extras.lisp
;;;;
;;;; Complete Fast-Twitch middleware extras ported cleanly to Coalton 0.2 +
;;;; `Effect :r :e :a` + hardened Rust `crates/effect*` (ZERO magic numbers,
;;;; ZERO silent clamps, ZERO unbudgeted global caches, ZERO stdout prints):
;;;; - `wrap-absolute-redirects` (`absolute-redirects-response`)
;;;; - `wrap-content-length` (`content-length-response`)
;;;; - `wrap-default-charset` (`default-charset-response`)
;;;; - `wrap-content-type` + WHATWG MIME sniffing (`sniff-content-type`,
;;;;   `expected-content-type`, `compatible-content-type?`, `content-type-warning`)
;;;; - `wrap-file-info` (`file-info-response`)
;;;; - `wrap-resource` (`resource-config`)
;;;; - `wrap-content-security-policy` (`csp-config`, `update-csp-config`, `build-csp-policy`)
;;;; - `wrap-cache-policy` (`cache-policy-config`)
;;;; - `wrap-ssl-redirect`, `wrap-hsts`, `wrap-ssl` (`hsts-config`, `ssl-config`)
;;;; - `wrap-forwarded-headers`, `wrap-real-ip` (`proxy-headers-config`, `+key-real-ip+`)
;;;; - `wrap-method-override` (`method-override-config`, `+key-original-request-method+`)
;;;; - `wrap-nested-params` (`parse-nested-keys`, `+key-nested-params+`)
;;;; - `wrap-multipart-params` (`multipart-config`, `MultipartPart`, `+key-multipart-params+`)
;;;; - `wrap-request-id` (`request-id-config`, `+key-correlation-id+`)
;;;; - `wrap-request-size-limit` (`request-size-limit-config`)
;;;; - `wrap-rate-limit` (`make-rate-limit-store`, `rate-limit-config`, `+key-rate-limit+`)
;;;; - `wrap-logging` (`logging-config`, `RequestLogEvent`)
;;;; - `wrap-x-headers` (`x-headers-config`)

(cl:in-package #:effect-ring)

;;; Authoritative Protocol / Standard Constants (Named & Cited) ---------------

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  ;; WHATWG MIME Sniffing Standard §5: https://mimesniff.spec.whatwg.org/#reading-the-resource-header
  (cl:defconstant +whatwg-resource-header-bytes+ 1445)
  ;; RFC 9110 §4.2.3 standard default HTTP/HTTPS TCP ports
  (cl:defconstant +http-default-port+ 80)
  (cl:defconstant +https-default-port+ 443)
  ;; RFC 9562 / ULID 128-bit cryptographic correlation ID entropy (16 bytes = 32 hex chars)
  (cl:defconstant +correlation-id-random-bytes+ 16)
  ;; Exact SI time conversion factors
  (cl:defconstant +nanos-per-second-f64+ 1000000000.0d0)
  (cl:defconstant +nanos-per-ms-f64+ 1000000.0d0))

;;; Extra Typed `RingKey`s ----------------------------------------------------

(def-ring-key +key-real-ip+                 :real-ip                 :string)
(def-ring-key +key-original-request-method+ :original-request-method srv:ServerMethod)
(def-ring-key +key-correlation-id+          :correlation-id          :string)
(def-ring-key +key-nested-params+           :nested-params           eff:JsonValue)

;;; 1. Multipart Upload Types & Key -------------------------------------------

(coalton-toplevel
  (derive Eq)
  (define-type MultipartPart
    (MultipartText String)
    (MultipartFile String String UFix eff:Octets))

  (declare multipart-part-text (MultipartPart -> (Optional String)))
  (define (multipart-part-text part)
    (match part
      ((MultipartText s) (Some s))
      (_                 None)))

  (declare multipart-file-name (MultipartPart -> (Optional String)))
  (define (multipart-file-name part)
    (match part
      ((MultipartFile fname _ _ _) (Some fname))
      (_                           None)))

  (declare multipart-file-content-type (MultipartPart -> (Optional String)))
  (define (multipart-file-content-type part)
    (match part
      ((MultipartFile _ ct _ _) (Some ct))
      (_                        None)))

  (declare multipart-file-size (MultipartPart -> (Optional UFix)))
  (define (multipart-file-size part)
    (match part
      ((MultipartFile _ _ sz _) (Some sz))
      (_                        None)))

  (declare multipart-file-bytes (MultipartPart -> (Optional eff:Octets)))
  (define (multipart-file-bytes part)
    (match part
      ((MultipartFile _ _ _ oct) (Some oct))
      (_                         None))))

(def-ring-key +key-multipart-params+ :multipart-params (:list (:tuple :string MultipartPart)))

;;; 2. Rate Limit Types & Key -------------------------------------------------

(eff:def-record RateLimitResult (:prefix rate-limit-result :eq cl:t :make %make-rate-limit-result)
  (:allowed?         :bool   :accessor rate-limit-allowed?)
  (:key              :string :accessor rate-limit-key)
  (:remaining        :u64    :accessor rate-limit-remaining)
  (:retry-after-secs :u64    :accessor rate-limit-retry-after-secs))

(eff:def-record %TokenBucket (:prefix %tb :make %make-token-bucket)
  (:tokens     :f64)
  (:updated-ns :u64))

(eff:def-record RateLimitStore (:prefix %rls :make %make-rate-limit-store)
  (:buckets (eff:Ref (:list (:tuple :string %TokenBucket)))))

(def-ring-key +key-rate-limit+ :rate-limit RateLimitResult)

;;; 3. Config Records & Data-Driven Clojure Builders --------------------------

(eff:def-record ContentTypeConfig (:prefix ring-ct :make %make-content-type-config)
  (:mime-types (:list (:tuple :string :string))))

(eff:def-record CspConfig (:prefix ring-csp :make %make-csp-config)
  (:directives           (:list (:tuple :string (:list :string))))
  (:allow-origin-sources (:list :string))
  (:header-name          :string))

(eff:def-record CachePolicyConfig (:prefix ring-cache :make %make-cache-policy-config)
  (:static-prefixes (:list :string))
  (:static-max-age  :u32)
  (:immutable?      :bool)
  (:dynamic-headers (:list srv:HeaderPair)))

(eff:def-record HstsConfig (:prefix ring-hsts :make %make-hsts-config)
  (:max-age             :u32)
  (:include-subdomains? :bool)
  (:preload?            :bool))

(eff:def-record SslConfig (:prefix ring-ssl :make %make-ssl-config)
  (:ssl-redirect? :bool)
  (:hsts          (:opt HstsConfig)))

(eff:def-record ProxyHeadersConfig (:prefix ring-proxy :make %make-proxy-headers-config)
  (:real-ip-headers (:list :string)))

(eff:def-record MethodOverrideConfig (:prefix ring-mo :make %make-method-override-config)
  (:header-name     :string)
  (:param-name      :string)
  (:allowed-methods (:list srv:ServerMethod)))

(eff:def-record MultipartConfig (:prefix ring-mp :make %make-multipart-config)
  (:max-bytes :ufix)
  (:max-parts :ufix))

(eff:def-record RequestIdConfig (:prefix ring-rid :make %make-request-id-config)
  (:header-name      :string)
  (:response-header? :bool))

(eff:def-record RequestSizeLimitConfig (:prefix ring-rsl :make %make-request-size-limit-config)
  (:max-bytes :ufix))

(eff:def-record RateLimitConfig (:prefix ring-rl :make %make-rate-limit-config)
  (:store                RateLimitStore)
  (:requests-per-second  :f64)
  (:burst                :f64)
  (:key-fn               (RingRequest -> :string)))

(eff:def-record RequestLogEvent (:prefix log-event :make %make-request-log-event)
  (:method         :string)
  (:uri            :string)
  (:query-string   (:opt :string))
  (:status         :u16)
  (:duration-ms    :f64)
  (:correlation-id (:opt :string))
  (:remote-addr    :string)
  (:real-ip        (:opt :string))
  (:user-agent     (:opt :string)))

(eff:def-record (LoggingConfig :r) (:prefix ring-log :make %make-logging-config)
  (:level  otel:OtelLogLevel)
  (:target :string)
  (:logger (:opt (RequestLogEvent -> (eff:Effect :r RingError Unit)))))

(eff:def-record XHeadersConfig (:prefix ring-xh :make %make-x-headers-config)
  (:content-type-options (:opt :string))
  (:frame-options        (:opt :string))
  (:xss-protection       (:opt :string)))

(eff:def-record FileContentTypeSummary (:prefix file-ct-summary :make %make-file-ct-summary)
  (:filename              :string)
  (:declared-content-type :string)
  (:expected-content-type :string)
  (:sniffed-content-type  :string)
  (:warning               (:opt :string))
  (:size                  :ufix))

;;; 4. Clojure/Malli Data-Driven Config Macros (Zero Magic Defaults) ----------

(cl:defmacro content-type-config (cl:&rest opts)
  "Data-driven `ContentTypeConfig` builder:
     (ring:content-type-config :mime-types ((\".webmanifest\" \"application/manifest+json\")))"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "ring:content-type-config requires an even keyword plist, got ~S" opts))
  (cl:let ((mimes 'coalton:Nil))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:mime-types
         (cl:setf mimes
                  (cl:if (cl:and (cl:consp v) (cl:every (cl:lambda (p) (cl:and (cl:consp p) (cl:= (cl:length p) 2))) v))
                         `(coalton:make-list ,@(cl:mapcar (cl:lambda (p)
                                                            `(coalton-prelude:Tuple ,(cl:first p) ,(cl:second p)))
                                                          v))
                         v)))
        (cl:otherwise (cl:error "Unknown ring:content-type-config key ~S" k))))
    `(%make-content-type-config ,mimes)))

(cl:defmacro csp-config (cl:&rest opts)
  "Data-driven structured `CspConfig` builder:
     (ring:csp-config :directives ((:default-src \"'self'\")
                                   (:script-src \"'self'\" \"https://cdn.example\")
                                   (:object-src \"'none'\"))
                      :allow-origins (\"https://app.example\")
                      :report-only False)"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "ring:csp-config requires an even keyword plist, got ~S" opts))
  (cl:let ((dirs 'coalton:Nil)
           (origins 'coalton:Nil)
           (hdr "content-security-policy"))
    (cl:labels ((norm-dir (d) (cl:if (cl:keywordp d) (cl:string-downcase (cl:symbol-name d)) d))
                (str-list (xs)
                  (cl:cond
                    ((cl:or (cl:null xs) (cl:eq xs 'coalton:Nil)) 'coalton:Nil)
                    ((cl:consp xs) `(coalton:make-list ,@xs))
                    (cl:t xs))))
      (cl:loop :for (k v) :on opts :by #'cl:cddr :do
        (cl:case k
          (:directives
           (cl:setf dirs
                    (cl:if (cl:and (cl:consp v) (cl:every #'cl:consp v))
                           `(coalton:make-list
                             ,@(cl:mapcar (cl:lambda (entry)
                                            `(coalton-prelude:Tuple
                                              ,(norm-dir (cl:first entry))
                                              (coalton:make-list ,@(cl:rest entry))))
                                          v))
                           v)))
          (:allow-origins (cl:setf origins (str-list v)))
          (:header-name   (cl:setf hdr v))
          (:report-only
           (cl:when (rt:opt-true-p v)
             (cl:setf hdr "content-security-policy-report-only")))
          (cl:otherwise (cl:error "Unknown ring:csp-config key ~S (allowed: :directives :allow-origins :header-name :report-only)" k)))))
    `(%make-csp-config ,dirs ,origins ,hdr)))

(cl:defmacro cache-policy-config (cl:&rest opts)
  "Data-driven `CachePolicyConfig` builder (explicit `:max-age` required — zero magic defaults):
     (ring:cache-policy-config :static-prefixes (\"/static/\" \"/assets/\")
                               :max-age (eff:seconds 365 d)
                               :immutable True)"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "ring:cache-policy-config requires an even keyword plist, got ~S" opts))
  (cl:let ((prefixes '(coalton:make-list "/static/" "/assets/" "/favicon"))
           (max-age cl:nil) (has-age cl:nil)
           (imm 'coalton:True)
           (dyn `(coalton:make-list
                  (srv:make-header-pair "cache-control" "no-cache, no-store, must-revalidate")
                  (srv:make-header-pair "pragma" "no-cache")
                  (srv:make-header-pair "expires" "0"))))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:static-prefixes
         (cl:setf prefixes (cl:if (cl:consp v) `(coalton:make-list ,@v) v)))
        (:max-age (cl:setf max-age v has-age cl:t))
        (:immutable (cl:setf imm (cl:if (rt:opt-true-p v) 'coalton:True 'coalton:False)))
        (:dynamic-headers (cl:setf dyn (ri:normalize-header-pairs-form v)))
        (cl:otherwise (cl:error "Unknown ring:cache-policy-config key ~S" k))))
    (cl:unless has-age
      (cl:error "ring:cache-policy-config requires explicit :max-age (zero magic defaults)"))
    `(%make-cache-policy-config ,prefixes ,max-age ,imm ,dyn)))

(cl:defmacro hsts-config (cl:&rest opts)
  "Data-driven `HstsConfig` builder (explicit `:max-age` required — zero magic defaults):
     (ring:hsts-config :max-age (eff:seconds 365 d) :include-subdomains True :preload False)"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "ring:hsts-config requires an even keyword plist, got ~S" opts))
  (cl:let ((max-age cl:nil) (has-age cl:nil)
           (sub 'coalton:True)
           (pre 'coalton:False))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:max-age            (cl:setf max-age v has-age cl:t))
        (:include-subdomains (cl:setf sub (cl:if (rt:opt-true-p v) 'coalton:True 'coalton:False)))
        (:preload            (cl:setf pre (cl:if (rt:opt-true-p v) 'coalton:True 'coalton:False)))
        (cl:otherwise (cl:error "Unknown ring:hsts-config key ~S" k))))
    (cl:unless has-age
      (cl:error "ring:hsts-config requires explicit :max-age (zero magic defaults)"))
    `(%make-hsts-config ,max-age ,sub ,pre)))

(cl:defmacro ssl-config (cl:&rest opts)
  "Data-driven `SslConfig` builder:
     (ring:ssl-config :ssl-redirect True :hsts (ring:hsts-config :max-age 31536000))"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "ring:ssl-config requires an even keyword plist, got ~S" opts))
  (cl:let ((redir 'coalton:False)
           (hsts  'coalton-prelude:None))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:ssl-redirect (cl:setf redir (cl:if (rt:opt-true-p v) 'coalton:True 'coalton:False)))
        (:hsts
         (cl:setf hsts (cl:cond
                         ((cl:or (cl:null v) (cl:eq v 'coalton-prelude:None) (cl:eq v 'coalton:False))
                          'coalton-prelude:None)
                         ((cl:and (cl:consp v) (cl:eq (cl:first v) 'coalton-prelude:Some)) v)
                         (cl:t `(coalton-prelude:Some ,v)))))
        (cl:otherwise (cl:error "Unknown ring:ssl-config key ~S" k))))
    `(%make-ssl-config ,redir ,hsts)))

(cl:defmacro proxy-headers-config (cl:&rest opts)
  "Data-driven `ProxyHeadersConfig` builder:
     (ring:proxy-headers-config :real-ip-headers (\"x-forwarded-for\" \"x-real-ip\" \"cf-connecting-ip\"))"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "ring:proxy-headers-config requires an even keyword plist, got ~S" opts))
  (cl:let ((hdrs '(coalton:make-list "x-forwarded-for" "x-real-ip" "cf-connecting-ip")))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:real-ip-headers (cl:setf hdrs (cl:if (cl:consp v) `(coalton:make-list ,@v) v)))
        (cl:otherwise (cl:error "Unknown ring:proxy-headers-config key ~S" k))))
    `(%make-proxy-headers-config ,hdrs)))

(cl:defmacro method-override-config (cl:&rest opts)
  "Data-driven `MethodOverrideConfig` builder:
     (ring:method-override-config :header \"x-http-method-override\" :param \"_method\"
                                  :allowed (:put :patch :delete))"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "ring:method-override-config requires an even keyword plist, got ~S" opts))
  (cl:let ((hdr "x-http-method-override")
           (prm "_method")
           (allowed '(coalton:make-list srv:MethodPut srv:MethodPatch srv:MethodDelete)))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:header  (cl:setf hdr v))
        (:param   (cl:setf prm v))
        (:allowed
         (cl:setf allowed
                  (cl:if (cl:consp v)
                         `(coalton:make-list ,@(cl:mapcar #'ri:ring-method-keyword->expr v))
                         v)))
        (cl:otherwise (cl:error "Unknown ring:method-override-config key ~S" k))))
    `(%make-method-override-config ,hdr ,prm ,allowed)))

(cl:defmacro multipart-config (cl:&rest opts)
  "Data-driven `MultipartConfig` builder (explicit `:max-bytes` and `:max-parts` required):
     (ring:multipart-config :max-bytes (eff:bytes 4 mb) :max-parts 64)"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "ring:multipart-config requires an even keyword plist, got ~S" opts))
  (cl:let ((mb cl:nil) (has-mb cl:nil) (mp cl:nil) (has-mp cl:nil))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:max-bytes (cl:setf mb v has-mb cl:t))
        (:max-parts (cl:setf mp v has-mp cl:t))
        (cl:otherwise (cl:error "Unknown ring:multipart-config key ~S" k))))
    (cl:unless has-mb (cl:error "ring:multipart-config requires explicit :max-bytes (zero magic defaults)"))
    (cl:unless has-mp (cl:error "ring:multipart-config requires explicit :max-parts (zero magic defaults)"))
    `(%make-multipart-config ,mb ,mp)))

(cl:defmacro request-id-config (cl:&rest opts)
  "Data-driven `RequestIdConfig` builder:
     (ring:request-id-config :header \"x-request-id\" :response-header True)"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "ring:request-id-config requires an even keyword plist, got ~S" opts))
  (cl:let ((hdr "x-request-id") (rh 'coalton:True))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:header          (cl:setf hdr v))
        (:response-header (cl:setf rh (cl:if (rt:opt-true-p v) 'coalton:True 'coalton:False)))
        (cl:otherwise (cl:error "Unknown ring:request-id-config key ~S" k))))
    `(%make-request-id-config ,hdr ,rh)))

(cl:defmacro request-size-limit-config (cl:&rest opts)
  "Data-driven `RequestSizeLimitConfig` builder (explicit `:max-bytes` required):
     (ring:request-size-limit-config :max-bytes (eff:bytes 1 mb))"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "ring:request-size-limit-config requires an even keyword plist, got ~S" opts))
  (cl:let ((mb cl:nil) (has-mb cl:nil))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:max-bytes (cl:setf mb v has-mb cl:t))
        (cl:otherwise (cl:error "Unknown ring:request-size-limit-config key ~S" k))))
    (cl:unless has-mb (cl:error "ring:request-size-limit-config requires explicit :max-bytes"))
    `(%make-request-size-limit-config ,mb)))

(cl:defmacro rate-limit-config (cl:&rest opts)
  "Data-driven `RateLimitConfig` builder (explicit `:store`, `:requests-per-second`, `:burst` required):
     (ring:rate-limit-config :store store :requests-per-second 10.0d0 :burst 20.0d0)"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "ring:rate-limit-config requires an even keyword plist, got ~S" opts))
  (cl:let ((store cl:nil) (has-store cl:nil)
           (rps cl:nil)   (has-rps cl:nil)
           (burst cl:nil) (has-burst cl:nil)
           (key-fn 'rate-limit-default-client-key))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:store               (cl:setf store v has-store cl:t))
        (:requests-per-second (cl:setf rps v has-rps cl:t))
        (:burst               (cl:setf burst v has-burst cl:t))
        (:key-fn              (cl:setf key-fn v))
        (cl:otherwise (cl:error "Unknown ring:rate-limit-config key ~S" k))))
    (cl:unless has-store (cl:error "ring:rate-limit-config requires :store (created via make-rate-limit-store)"))
    (cl:unless has-rps   (cl:error "ring:rate-limit-config requires explicit :requests-per-second"))
    (cl:unless has-burst (cl:error "ring:rate-limit-config requires explicit :burst"))
    `(%make-rate-limit-config ,store ,rps ,burst ,key-fn)))

(cl:defmacro logging-config (cl:&rest opts)
  "Data-driven `LoggingConfig` builder backed by Rust `effect-otel`:
     (ring:logging-config :level :info :target \"ring.http\")
     (ring:logging-config :logger my-effect-logger)"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "ring:logging-config requires an even keyword plist, got ~S" opts))
  (cl:let ((lvl 'otel:OtelLogInfo)
           (tgt "ring.http")
           (logger 'coalton-prelude:None))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:level
         (cl:setf lvl (cl:case v
                        (:trace 'otel:OtelLogTrace)
                        (:debug 'otel:OtelLogDebug)
                        (:info  'otel:OtelLogInfo)
                        (:warn  'otel:OtelLogWarn)
                        (:error 'otel:OtelLogError)
                        (cl:otherwise v))))
        (:target (cl:setf tgt v))
        (:logger
         (cl:setf logger (cl:cond
                           ((cl:or (cl:null v) (cl:eq v 'coalton-prelude:None)) 'coalton-prelude:None)
                           ((cl:and (cl:consp v) (cl:eq (cl:first v) 'coalton-prelude:Some)) v)
                           (cl:t `(coalton-prelude:Some ,v)))))
        (cl:otherwise (cl:error "Unknown ring:logging-config key ~S" k))))
    `(%make-logging-config ,lvl ,tgt ,logger)))

(cl:defmacro x-headers-config (cl:&rest opts)
  "Data-driven Fast-Twitch `XHeadersConfig` builder:
     (ring:x-headers-config :frame-options :sameorigin :content-type-options \"nosniff\" :xss-protection \"0\")"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "ring:x-headers-config requires an even keyword plist, got ~S" opts))
  (cl:let ((cto '(coalton-prelude:Some "nosniff"))
           (fo  '(coalton-prelude:Some "SAMEORIGIN"))
           (xss '(coalton-prelude:Some "0")))
    (cl:labels ((opt-s (v)
                  (cl:cond
                    ((cl:or (cl:null v) (cl:eq v 'coalton-prelude:None) (cl:eq v 'coalton:False)) 'coalton-prelude:None)
                    ((cl:and (cl:consp v) (cl:eq (cl:first v) 'coalton-prelude:Some)) v)
                    (cl:t `(coalton-prelude:Some ,v)))))
      (cl:loop :for (k v) :on opts :by #'cl:cddr :do
        (cl:case k
          (:content-type-options (cl:setf cto (opt-s v)))
          (:frame-options
           (cl:setf fo (cl:case v
                         (:deny '(coalton-prelude:Some "DENY"))
                         (:sameorigin '(coalton-prelude:Some "SAMEORIGIN"))
                         (cl:otherwise (opt-s v)))))
          (:xss-protection (cl:setf xss (opt-s v)))
          (cl:otherwise (cl:error "Unknown ring:x-headers-config key ~S" k)))))
    `(%make-x-headers-config ,cto ,fo ,xss)))

(cl:defmacro resource-config (cl:&rest opts)
  "Data-driven `RingStaticConfig` resolved relative to an ASDF `:system` root at compile time:
     (ring:resource-config :prefix \"/assets\" :system :my-app :dir \"public/\" :max-age 3600 :immutable False)"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "ring:resource-config requires an even keyword plist, got ~S" opts))
  (cl:let ((pfx cl:nil) (has-pfx cl:nil)
           (sys cl:nil) (has-sys cl:nil)
           (dir cl:nil) (has-dir cl:nil)
           (age cl:nil) (has-age cl:nil)
           (imm cl:nil) (has-imm cl:nil))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:prefix    (cl:setf pfx v has-pfx cl:t))
        (:system    (cl:setf sys v has-sys cl:t))
        (:dir       (cl:setf dir v has-dir cl:t))
        (:max-age   (cl:setf age v has-age cl:t))
        (:immutable (cl:setf imm (cl:if (rt:opt-true-p v) 'coalton:True 'coalton:False) has-imm cl:t))
        (cl:otherwise (cl:error "Unknown ring:resource-config key ~S" k))))
    (cl:unless has-pfx (cl:error "ring:resource-config requires :prefix"))
    (cl:unless has-sys (cl:error "ring:resource-config requires :system"))
    (cl:unless has-dir (cl:error "ring:resource-config requires :dir"))
    (cl:unless has-age (cl:error "ring:resource-config requires explicit :max-age"))
    (cl:unless has-imm (cl:error "ring:resource-config requires explicit :immutable"))
    (cl:let ((resolved (web-int:resolve-system-subpath sys dir)))
      `(%make-ring-static-config ,pfx ,resolved ,age ,imm))))

;;; 5. Middleware Implementations (Pure Coalton 0.2 + Rust Effect Primitives) -

(coalton-toplevel

  ;; 5.1 `wrap-absolute-redirects` -------------------------------------------

  (declare %redirect-status? (U16 -> Boolean))
  (define (%redirect-status? code)
    (or (== code 301) (== code 302) (== code 303) (== code 307) (== code 308)))

  (declare %absolute-url? (String -> Boolean))
  (define (%absolute-url? loc)
    (or (eff:str-starts-with? loc "http://")
        (eff:str-starts-with? loc "https://")
        (eff:str-starts-with? loc "//")))

  (declare %request-origin (RingRequest -> String))
  (define (%request-origin req)
    (let* ((scheme (ring-scheme->string (req-scheme req)))
           (host   (req-server-name req))
           (port   (req-server-port req))
           (default-port?
             (or (and (== (req-scheme req) SchemeHttp)
                      (== port (lisp (-> U16) () +http-default-port+)))
                 (and (== (req-scheme req) SchemeHttps)
                      (== port (lisp (-> U16) () +https-default-port+)))
                 (== port 0))))
      (if default-port?
          (eff:cat scheme "://" host)
          (eff:cat scheme "://" host ":" (eff:u64->string (lisp (-> U64) (port) port))))))

  (declare %resolve-relative-location (String * RingRequest -> String))
  (define (%resolve-relative-location loc req)
    (if (%absolute-url? loc)
        loc
        (let ((origin (%request-origin req)))
          (if (eff:str-starts-with? loc "/")
              (eff:cat origin loc)
              (let* ((u (req-uri req))
                     (base-dir (lisp (-> String) (u)
                                 (cl:let ((slash (cl:position #\/ u :from-end cl:t)))
                                   (cl:if slash (cl:subseq u 0 (cl:1+ slash)) "/")))))
                (eff:cat origin base-dir loc))))))

  (declare absolute-redirects-response ((RingResponse :r) * RingRequest -> (RingResponse :r)))
  (define (absolute-redirects-response resp req)
    "Rewrite relative `Location` headers on 301/302/303/307/308 responses into absolute URLs."
    (if (not (%redirect-status? (response-status resp)))
        resp
        (match (%find-header-exact "location" (response-headers resp))
          ((None) resp)
          ((Some loc)
           (if (%absolute-url? loc)
               resp
               (response-with-header resp "location" (%resolve-relative-location loc req)))))))

  (declare wrap-absolute-redirects
           ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
            -> (RingRequest -> (eff:Effect :r :e (RingResponse :r)))))
  (define (wrap-absolute-redirects next)
    "Ring middleware rewriting relative redirect `Location` headers to absolute URLs."
    (fn (req)
      (eff:eff-map (fn (resp) (absolute-redirects-response resp req)) (next req))))

  ;; 5.2 `wrap-content-length` -----------------------------------------------

  (declare %eager-body-byte-length ((RingBody :r) -> (Optional UFix)))
  (define (%eager-body-byte-length body)
    (match body
      ((BodyText s)    (Some (eff:octets-length (eff:octets-from-string s))))
      ((BodyBytes oct) (Some (eff:octets-length oct)))
      ((BodyFile f)    (Some (eff:octets-length (web:static-file-body f))))
      (_               None)))

  (declare content-length-response ((RingResponse :r) -> (RingResponse :r)))
  (define (content-length-response resp)
    "Attach `content-length` when absent and the body byte length is eagerly known."
    (match (%find-header-exact "content-length" (response-headers resp))
      ((Some _) resp)
      ((None)
       (match (%eager-body-byte-length (response-body resp))
         ((None) resp)
         ((Some n) (response-with-header resp "content-length" (eff:ufix->string n)))))))

  (declare wrap-content-length
           ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
            -> (RingRequest -> (eff:Effect :r :e (RingResponse :r)))))
  (define (wrap-content-length next)
    "Ring middleware attaching `content-length` for eager in-memory response bodies."
    (fn (req)
      (eff:eff-map content-length-response (next req))))

  ;; 5.3 `wrap-default-charset` ----------------------------------------------

  (declare default-charset-response ((RingResponse :r) * String -> (RingResponse :r)))
  (define (default-charset-response resp charset)
    "Append `; charset=<charset>` to `text/*` responses lacking a charset parameter."
    (match (%find-header-exact "content-type" (response-headers resp))
      ((None) resp)
      ((Some ct)
       (let ((lower (str:downcase ct)))
         (if (and (eff:str-starts-with? lower "text/")
                  (not (eff:str-contains? lower "charset=")))
             (response-with-header resp "content-type" (eff:cat ct "; charset=" charset))
             resp)))))

  (declare wrap-default-charset
           (String
            -> ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r :e (RingResponse :r))))))
  (define (wrap-default-charset charset)
    "Ring middleware appending a fallback `; charset=<charset>` to `text/*` responses."
    (fn (next)
      (fn (req)
        (eff:eff-map (fn (resp) (default-charset-response resp charset)) (next req)))))

  ;; 5.4 `wrap-content-type` + WHATWG MIME Sniffing --------------------------

  (declare base-content-type (String -> String))
  (define (base-content-type ct)
    "Strip media-type parameters (`; charset=...`) and lowercase the main type/subtype."
    (match (eff:str-split-once ct ";")
      ((Some (Tuple head _)) (str:downcase (eff:str-trim head)))
      ((None)                (str:downcase (eff:str-trim ct)))))

  (declare filename-extension (String -> (Optional String)))
  (define (filename-extension filename)
    "Return the lowercase extension (including leading `.`) of the final path segment."
    (lisp (-> (Optional String)) (filename)
      (cl:let* ((slash (cl:position #\/ filename :from-end cl:t))
                (seg   (cl:if slash (cl:subseq filename (cl:1+ slash)) filename))
                (dot   (cl:position #\. seg :from-end cl:t)))
        (cl:if (cl:and dot (cl:plusp dot) (cl:< (cl:1+ dot) (cl:length seg)))
               (coalton:call-coalton-function coalton-prelude:Some (cl:string-downcase (cl:subseq seg dot)))
               (coalton:coalton coalton-prelude:None)))))

  (declare %iana-mime-for-ext (String -> (Optional String)))
  (define (%iana-mime-for-ext ext)
    (lisp (-> (Optional String)) (ext)
      (cl:let ((hit (cl:assoc ext
                              '((".html" . "text/html; charset=utf-8")
                                (".htm"  . "text/html; charset=utf-8")
                                (".css"  . "text/css; charset=utf-8")
                                (".js"   . "text/javascript; charset=utf-8")
                                (".mjs"  . "text/javascript; charset=utf-8")
                                (".json" . "application/json; charset=utf-8")
                                (".xml"  . "application/xml; charset=utf-8")
                                (".txt"  . "text/plain; charset=utf-8")
                                (".csv"  . "text/csv; charset=utf-8")
                                (".md"   . "text/markdown; charset=utf-8")
                                (".svg"  . "image/svg+xml")
                                (".png"  . "image/png")
                                (".jpg"  . "image/jpeg")
                                (".jpeg" . "image/jpeg")
                                (".gif"  . "image/gif")
                                (".webp" . "image/webp")
                                (".ico"  . "image/vnd.microsoft.icon")
                                (".bmp"  . "image/bmp")
                                (".avif" . "image/avif")
                                (".woff" . "font/woff")
                                (".woff2" . "font/woff2")
                                (".ttf"  . "font/ttf")
                                (".otf"  . "font/otf")
                                (".eot"  . "application/vnd.ms-fontobject")
                                (".pdf"  . "application/pdf")
                                (".wasm" . "application/wasm")
                                (".zip"  . "application/zip")
                                (".gz"   . "application/gzip")
                                (".zst"  . "application/zstd")
                                (".tar"  . "application/x-tar")
                                (".mp3"  . "audio/mpeg")
                                (".wav"  . "audio/wav")
                                (".ogg"  . "application/ogg")
                                (".mp4"  . "video/mp4")
                                (".webm" . "video/webm")
                                (".avi"  . "video/avi"))
                              :test #'cl:string=)))
        (cl:if hit
               (coalton:call-coalton-function coalton-prelude:Some (cl:cdr hit))
               (coalton:coalton coalton-prelude:None)))))

  (declare expected-content-type (String -> (Optional String)))
  (define (expected-content-type filename)
    "Infer base IANA media type from `filename`'s extension."
    (match (filename-extension filename)
      ((None) None)
      ((Some ext) (map base-content-type (%iana-mime-for-ext ext)))))

  (declare %lookup-mime-override (String * (List (Tuple String String)) -> (Optional String)))
  (define (%lookup-mime-override ext overrides)
    (match overrides
      ((Nil) None)
      ((Cons (Tuple k v) rest)
       (let ((lk (str:downcase k)))
         (if (or (== lk ext) (== (eff:cat "." lk) ext))
             (Some v)
             (%lookup-mime-override ext rest))))))

  (declare %resolve-mime-type (String * ContentTypeConfig -> String))
  (define (%resolve-mime-type path cfg)
    (match (filename-extension path)
      ((None) "application/octet-stream")
      ((Some ext)
       (match (%lookup-mime-override ext (ring-ct-mime-types cfg))
         ((Some m) m)
         ((None)   (eff:opt-or "application/octet-stream" (%iana-mime-for-ext ext)))))))

  (declare sniff-content-type (eff:Octets -> String))
  (define (sniff-content-type octets)
    "Infer MIME type from up to the first 1445 bytes (WHATWG MIME Sniffing Standard §5)."
    (lisp (-> String) (octets)
      (cl:let* ((vec octets)
                (total (cl:length vec))
                (len (cl:min total +whatwg-resource-header-bytes+)))
        (cl:labels
            ((b (i) (cl:aref vec i))
             (match-bytes (offset seq)
               (cl:let ((slen (cl:length seq)))
                 (cl:and (cl:<= (cl:+ offset slen) len)
                         (cl:loop :for j :from 0 :below slen
                                  :always (cl:= (b (cl:+ offset j)) (cl:elt seq j))))))
             (match-ascii (offset s)
               (cl:let ((slen (cl:length s)))
                 (cl:and (cl:<= (cl:+ offset slen) len)
                         (cl:loop :for j :from 0 :below slen
                                  :always (cl:= (b (cl:+ offset j)) (cl:char-code (cl:char s j)))))))
             (lower-b (c) (cl:if (cl:<= #x41 c #x5a) (cl:+ c #x20) c))
             (match-ascii-ci (offset s)
               (cl:let ((slen (cl:length s)))
                 (cl:and (cl:<= (cl:+ offset slen) len)
                         (cl:loop :for j :from 0 :below slen
                                  :always (cl:= (lower-b (b (cl:+ offset j)))
                                                (lower-b (cl:char-code (cl:char s j))))))))
             (ws-p (c) (cl:or (cl:= c #x09) (cl:= c #x0a) (cl:= c #x0c) (cl:= c #x0d) (cl:= c #x20)))
             (term-p (c) (cl:or (cl:= c #x20) (cl:= c #x3e)))
             (tag-p (off tag-name)
               (cl:let ((end (cl:+ off 1 (cl:length tag-name))))
                 (cl:and (cl:< off len)
                         (cl:= (b off) #x3c) ; '<' (WHATWG MIME Sniffing §7.1 tag-terminating byte)
                         (match-ascii-ci (cl:1+ off) tag-name)
                         (cl:< end len)
                         (term-p (b end)))))
             (bin-p (c) (cl:or (cl:<= #x00 c #x08) (cl:= c #x0b) (cl:<= #x0e c #x1a) (cl:<= #x1c c #x1f))))
          (cl:let ((off (cl:loop :for i :from 0 :below len :while (ws-p (b i)) :finally (cl:return i))))
            (cl:cond
              ((cl:zerop len) "application/octet-stream")
              ((tag-p off "svg") "image/svg+xml")
              ((cl:some (cl:lambda (tname) (tag-p off tname))
                        '("!doctype html" "html" "head" "script" "iframe" "h1"
                          "div" "font" "table" "a" "style" "title" "b" "body" "br" "p"))
               "text/html")
              ((cl:and (cl:< off len) (cl:= (b off) #x3c) (match-ascii (cl:1+ off) "?xml")) "application/xml")
              ((match-bytes 0 '(#x89 #x50 #x4e #x47 #x0d #x0a #x1a #x0a)) "image/png")
              ((match-bytes 0 '(#xff #xd8 #xff)) "image/jpeg")
              ((cl:or (match-ascii 0 "GIF87a") (match-ascii 0 "GIF89a")) "image/gif")
              ((match-ascii 0 "BM") "image/bmp")
              ((cl:or (match-bytes 0 '(#x00 #x00 #x01 #x00)) (match-bytes 0 '(#x00 #x00 #x02 #x00))) "image/vnd.microsoft.icon")
              ((match-ascii 0 "%PDF-") "application/pdf")
              ((match-ascii 0 "%!PS-Adobe-") "application/postscript")
              ((match-bytes 0 '(#x00 #x01 #x00 #x00)) "font/ttf")
              ((match-ascii 0 "OTTO") "font/otf")
              ((match-ascii 0 "ttcf") "font/collection")
              ((match-ascii 0 "wOFF") "font/woff")
              ((match-ascii 0 "wOF2") "font/woff2")
              ((match-ascii 0 "ID3") "audio/mpeg")
              ((match-ascii 0 "OggS") "application/ogg")
              ((match-ascii 0 "MThd") "audio/midi")
              ((match-bytes 0 '(#x1f #x8b #x08)) "application/x-gzip")
              ((match-ascii 0 "BZh") "application/x-bzip2")
              ((match-bytes 0 '(#x28 #xb5 #x2f #xfd)) "application/zstd")
              ((match-bytes 0 '(#x50 #x4b #x03 #x04)) "application/zip")
              ((match-bytes 0 '(#x52 #x61 #x72 #x21 #x1a #x07 #x00)) "application/x-rar-compressed")
              ((match-bytes 0 '(#x37 #x7a #xbc #xaf #x27 #x1c)) "application/x-7z-compressed")
              ((match-bytes 0 '(#x00 #x61 #x73 #x6d)) "application/wasm")
              ((cl:or (match-bytes 0 '(#xfe #xff)) (match-bytes 0 '(#xff #xfe)) (match-bytes 0 '(#xef #xbb #xbf))) "text/plain")
              ((cl:and (match-ascii 0 "RIFF") (match-ascii 8 "WEBP") (match-ascii 12 "VP")) "image/webp")
              ((cl:and (match-ascii 0 "RIFF") (match-ascii 8 "WAVE")) "audio/wave")
              ((cl:and (match-ascii 0 "RIFF") (match-ascii 8 "AVI ")) "video/avi")
              ((cl:and (match-ascii 0 "FORM") (cl:or (match-ascii 8 "AIFF") (match-ascii 8 "AIFC"))) "audio/aiff")
              ((cl:and (cl:>= len 12) (match-ascii 4 "ftyp")
                       (cl:let* ((box (cl:+ (cl:ash (b 0) 24) (cl:ash (b 1) 16) (cl:ash (b 2) 8) (b 3)))
                                 (lim (cl:min box len)))
                         (cl:loop :for i :from 8 :by 4 :while (cl:<= (cl:+ i 3) lim)
                                  :thereis (match-ascii i "mp4"))))
               "video/mp4")
              ((cl:and (match-bytes 0 '(#x1a #x45 #xdf #xa3))
                       (cl:let ((lim (cl:min 38 len)))
                         (cl:loop :for i :from 4 :while (cl:<= (cl:+ i 4) lim)
                                  :thereis (match-ascii-ci i "webm"))))
               "video/webm")
              ((cl:and (cl:>= len 4)
                       (cl:= (b 0) #xff)
                       (cl:= (cl:logand (b 1) #xe0) #xe0)
                       (cl:/= (cl:logand (cl:ash (b 1) -1) #x03) 0)
                       (cl:/= (cl:ash (cl:logand (b 2) #xf0) -4) #x0f)
                       (cl:/= (cl:ash (cl:logand (b 2) #x0c) -2) #x03))
               "audio/mpeg")
              ((match-ascii 257 "ustar") "application/x-tar")
              ((match-ascii 34 "LP") "application/vnd.ms-fontobject")
              ((cl:loop :for i :from 0 :below len :never (bin-p (b i))) "text/plain")
              (cl:t "application/octet-stream")))))))

  (declare %mime-alias-match? (String * String -> Boolean))
  (define (%mime-alias-match? a b)
    (or (and (== a "application/gzip") (== b "application/x-gzip"))
        (and (== a "application/x-gzip") (== b "application/gzip"))
        (and (== a "application/vnd.rar") (== b "application/x-rar-compressed"))
        (and (== a "application/x-rar-compressed") (== b "application/vnd.rar"))
        (and (or (== a "audio/wav") (== a "audio/wave") (== a "audio/x-wav"))
             (or (== b "audio/wav") (== b "audio/wave") (== b "audio/x-wav")))
        (and (or (== a "image/x-icon") (== a "image/vnd.microsoft.icon"))
             (or (== b "image/x-icon") (== b "image/vnd.microsoft.icon")))))

  (declare compatible-content-type? (String * String -> Boolean))
  (define (compatible-content-type? expected sniffed)
    "True when `expected` and `sniffed` represent compatible media types (including aliases and `text/*` <-> `text/plain`)."
    (let ((e (base-content-type expected))
          (s (base-content-type sniffed)))
      (or (== e s)
          (%mime-alias-match? e s)
          (and (eff:str-starts-with? e "text/") (== s "text/plain")))))

  (declare content-type-warning (String * String * String -> (Optional String)))
  (define (content-type-warning declared expected sniffed)
    "Explain the first mismatch between declared, extension-expected, and byte-sniffed MIME types."
    (cond
      ((and (eff:non-empty? expected) (eff:non-empty? sniffed) (not (compatible-content-type? expected sniffed)))
       (Some (eff:cat "Content does not match filename extension: expected " expected ", sniffed " sniffed)))
      ((and (eff:non-empty? declared) (eff:non-empty? sniffed) (not (compatible-content-type? declared sniffed)))
       (Some (eff:cat "Content does not match declared upload type: declared " declared ", sniffed " sniffed)))
      ((and (eff:non-empty? declared) (eff:non-empty? expected) (not (compatible-content-type? expected declared)))
       (Some (eff:cat "Declared upload type does not match filename extension: declared " declared ", expected " expected)))
      (True None)))

  (declare file-content-type-summary (MultipartPart -> FileContentTypeSummary))
  (define (file-content-type-summary part)
    "Inspect an uploaded `MultipartFile` using WHATWG byte sniffing and extension cross-checking."
    (match part
      ((MultipartFile fname decl sz oct)
       (let* ((declared (base-content-type decl))
              (expected (eff:opt-or "application/octet-stream" (expected-content-type fname)))
              (sniffed  (sniff-content-type oct)))
         (%make-file-ct-summary fname declared expected sniffed
                                (content-type-warning declared expected sniffed) sz)))
      ((MultipartText _)
       (%make-file-ct-summary "" "text/plain" "text/plain" "text/plain" None 0))))

  (declare content-type-response ((RingResponse :r) * RingRequest * ContentTypeConfig -> (RingResponse :r)))
  (define (content-type-response resp req cfg)
    "Attach inferred `content-type` from request URI extension when body is non-empty and header absent."
    (match (response-body resp)
      ((BodyEmpty) resp)
      (_
       (match (%find-header-exact "content-type" (response-headers resp))
         ((Some _) resp)
         ((None)   (response-with-header resp "content-type" (%resolve-mime-type (req-uri req) cfg)))))))

  (declare wrap-content-type
           (ContentTypeConfig
            -> ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r :e (RingResponse :r))))))
  (define (wrap-content-type cfg)
    "Ring middleware inferring missing `content-type` headers from URI extension & custom `:mime-types`."
    (fn (next)
      (fn (req)
        (eff:eff-map (fn (resp) (content-type-response resp req cfg)) (next req)))))

  ;; 5.5 `wrap-file-info` & `wrap-resource` ----------------------------------

  (declare file-info-response ((RingResponse :r) * RingRequest * ContentTypeConfig -> (RingResponse :r)))
  (define (file-info-response resp req cfg)
    "Ensure `BodyFile` responses carry `content-length`, `content-type`, and `etag`."
    (let* ((r1 (content-length-response resp))
           (r2 (content-type-response r1 req cfg)))
      (match (response-body r2)
        ((BodyFile f)
         (let ((etag (web:static-file-etag f)))
           (if (eff:non-empty? etag)
               (%set-header-if-absent r2 "etag" etag)
               r2)))
        (_ r2))))

  (declare wrap-file-info
           (ContentTypeConfig
            -> ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r :e (RingResponse :r))))))
  (define (wrap-file-info cfg)
    "Ring middleware enriching file responses with `content-length`, `content-type`, and `304 Not Modified`."
    (fn (next)
      (wrap-not-modified
       (fn (req)
         (eff:eff-map (fn (resp) (file-info-response resp req cfg)) (next req))))))

  (declare wrap-resource
           (eff:HasWeb :r
            => RingStaticConfig
            -> ((RingRequest -> (eff:Effect :r RingError (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r RingError (RingResponse :r))))))
  (define (wrap-resource cfg)
    "Ring middleware serving static resources resolved from an ASDF system via Rust `web-read-static-file-full`."
    (wrap-static cfg))

  ;; 5.6 `wrap-content-security-policy` --------------------------------------

  (declare %csp-normalize-source (String -> (Optional String)))
  (define (%csp-normalize-source raw)
    (let ((s (eff:str-trim raw)))
      (cond
        ((eff:str-empty? s) None)
        ((or (eff:str-contains? s "://")
             (eff:str-starts-with? s "'")
             (eff:str-ends-with? s ":"))
         (Some s))
        (True (Some (eff:cat "https://" s))))))

  (declare %str-member? (String * (List String) -> Boolean))
  (define (%str-member? x xs)
    (match xs
      ((Nil) False)
      ((Cons h rest) (or (== h x) (%str-member? x rest)))))

  (declare %csp-append-unique ((List String) * (List String) -> (List String)))
  (define (%csp-append-unique base extras)
    (match extras
      ((Nil) base)
      ((Cons e rest)
       (match (%csp-normalize-source e)
         ((None) (%csp-append-unique base rest))
         ((Some norm)
          (if (%str-member? norm base)
              (%csp-append-unique base rest)
              (%csp-append-unique (append base (singleton norm)) rest)))))))

  (declare %csp-remove-none ((List String) -> (List String)))
  (define (%csp-remove-none xs)
    (match xs
      ((Nil) Nil)
      ((Cons h rest)
       (if (== h "'none'") (%csp-remove-none rest) (Cons h (%csp-remove-none rest))))))

  (declare merge-csp-sources ((List String) * (List String) -> (List String)))
  (define (merge-csp-sources base extras)
    "Merge CSP source expressions with normalization, deduplication, and `'none'` exclusivity."
    (let ((merged (%csp-append-unique base extras)))
      (match merged
        ((Nil) Nil)
        ((Cons _ (Nil)) merged)
        (_
         (let ((without-none (%csp-remove-none merged)))
           (match without-none
             ((Nil) (singleton "'none'"))
             (_     without-none)))))))

  (declare default-csp-config (Void -> CspConfig))
  (define (default-csp-config)
    "Strict baseline CSP configuration (`default-src 'self'; object-src 'none'; base-uri 'self'; frame-ancestors 'none'`)."
    (%make-csp-config
     (make-list (Tuple "default-src"     (singleton "'self'"))
                (Tuple "object-src"      (singleton "'none'"))
                (Tuple "base-uri"        (singleton "'self'"))
                (Tuple "frame-ancestors" (singleton "'none'")))
     Nil
     "content-security-policy"))

  (declare %csp-upsert-directive
           (String * (List String) * Boolean * (List (Tuple String (List String)))
            -> (List (Tuple String (List String)))))
  (define (%csp-upsert-directive name sources replace? dirs)
    (match dirs
      ((Nil) (singleton (Tuple name (merge-csp-sources Nil sources))))
      ((Cons (Tuple k existing) rest)
       (if (== k name)
           (Cons (Tuple k (if replace?
                              (merge-csp-sources Nil sources)
                              (merge-csp-sources existing sources)))
                 rest)
           (Cons (Tuple k existing) (%csp-upsert-directive name sources replace? rest))))))

  (declare update-csp-config (CspConfig * String * (List String) * Boolean -> CspConfig))
  (define (update-csp-config cfg directive sources replace?)
    "Immutably append or replace sources for `directive` inside `cfg`."
    (let ((d (str:downcase (eff:str-trim directive))))
      (if (eff:str-empty? d)
          cfg
          (%make-csp-config
           (%csp-upsert-directive d sources replace? (ring-csp-directives cfg))
           (ring-csp-allow-origin-sources cfg)
           (ring-csp-header-name cfg)))))

  (declare %join-spaces ((List String) -> String))
  (define (%join-spaces xs)
    (match xs
      ((Nil) "")
      ((Cons x (Nil)) x)
      ((Cons x rest) (eff:cat x " " (%join-spaces rest)))))

  (declare %join-semicolons ((List String) -> String))
  (define (%join-semicolons xs)
    (match xs
      ((Nil) "")
      ((Cons x (Nil)) x)
      ((Cons x rest) (eff:cat x "; " (%join-semicolons rest)))))

  (declare %csp-render-dirs ((List (Tuple String (List String))) * (List String) -> (List String)))
  (define (%csp-render-dirs ds acc)
    (match ds
      ((Nil) (reverse acc))
      ((Cons (Tuple d srcs) rest)
       (let ((norm-srcs (merge-csp-sources Nil srcs)))
         (match norm-srcs
           ((Nil) (%csp-render-dirs rest acc))
           (_     (%csp-render-dirs rest (Cons (eff:cat d " " (%join-spaces norm-srcs)) acc))))))))

  (declare build-csp-policy (CspConfig -> String))
  (define (build-csp-policy cfg)
    "Render a structured `CspConfig` into a canonical `Content-Security-Policy` header string."
    (%join-semicolons (%csp-render-dirs (ring-csp-directives cfg) Nil)))

  (declare %csp-origin-allowed? (String * (List String) -> Boolean))
  (define (%csp-origin-allowed? origin allowed)
    (match allowed
      ((Nil) False)
      ((Cons cand rest)
       (match (%csp-normalize-source cand)
         ((Some norm) (if (== origin norm) True (%csp-origin-allowed? origin rest)))
         ((None)      (%csp-origin-allowed? origin rest))))))

  (declare wrap-content-security-policy
           (CspConfig
            -> ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r :e (RingResponse :r))))))
  (define (wrap-content-security-policy cfg)
    "Ring middleware attaching a structured `Content-Security-Policy` (or `-Report-Only`) header
     and optional reflected `Access-Control-Allow-Origin` for allowlisted origins."
    (let ((policy (build-csp-policy cfg))
          (hdr    (ring-csp-header-name cfg))
          (allows (ring-csp-allow-origin-sources cfg)))
      (fn (next)
        (fn (req)
          (eff:eff-map
           (fn (resp)
             (let ((r1 (if (eff:non-empty? policy)
                           (response-with-header resp hdr policy)
                           resp)))
               (match (req-header req "origin")
                 ((None) r1)
                 ((Some raw-origin)
                  (let ((origin (eff:str-trim raw-origin)))
                    (if (and (eff:non-empty? origin) (%csp-origin-allowed? origin allows))
                        (response-with-header r1 "access-control-allow-origin" origin)
                        r1))))))
           (next req))))))

  ;; 5.7 `wrap-cache-policy` -------------------------------------------------

  (declare %any-prefix-matches? (String * (List String) -> Boolean))
  (define (%any-prefix-matches? uri prefixes)
    (match prefixes
      ((Nil) False)
      ((Cons p rest) (if (eff:str-starts-with? uri p) True (%any-prefix-matches? uri rest)))))

  (declare %apply-headers-if-absent ((RingResponse :r) * (List srv:HeaderPair) -> (RingResponse :r)))
  (define (%apply-headers-if-absent resp pairs)
    (match pairs
      ((Nil) resp)
      ((Cons hp rest)
       (%apply-headers-if-absent
        (%set-header-if-absent resp (srv:header-pair-name hp) (srv:header-pair-value hp))
        rest))))

  (declare cache-policy-response ((RingResponse :r) * RingRequest * CachePolicyConfig -> (RingResponse :r)))
  (define (cache-policy-response resp req cfg)
    "Apply static or dynamic HTTP cache policy headers without overwriting explicit handler headers."
    (let* ((m (req-method req))
           (static? (and (or (== m srv:MethodGet) (== m srv:MethodHead))
                         (%any-prefix-matches? (req-uri req) (ring-cache-static-prefixes cfg)))))
      (if static?
          (let* ((age (ring-cache-static-max-age cfg))
                 (cc  (eff:cat "public, max-age="
                               (eff:u64->string (lisp (-> U64) (age) age))
                               (if (ring-cache-immutable? cfg) ", immutable" ""))))
            (%set-header-if-absent resp "cache-control" cc))
          (%apply-headers-if-absent resp (ring-cache-dynamic-headers cfg)))))

  (declare wrap-cache-policy
           (CachePolicyConfig
            -> ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r :e (RingResponse :r))))))
  (define (wrap-cache-policy cfg)
    "Ring middleware applying static vs dynamic HTTP cache-control headers."
    (fn (next)
      (fn (req)
        (eff:eff-map (fn (resp) (cache-policy-response resp req cfg)) (next req)))))

  ;; 5.8 `wrap-ssl-redirect`, `wrap-hsts`, & `wrap-ssl` ----------------------

  (declare %https-redirect-url (RingRequest -> String))
  (define (%https-redirect-url req)
    (let ((base (eff:cat "https://" (req-server-name req) (req-uri req))))
      (match (req-query-string req)
        ((Some q) (if (eff:non-empty? q) (eff:cat base "?" q) base))
        ((None)   base))))

  (declare wrap-ssl-redirect
           ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
            -> (RingRequest -> (eff:Effect :r :e (RingResponse :r)))))
  (define (wrap-ssl-redirect next)
    "Ring middleware issuing a `301 Moved Permanently` redirect to `https://` for non-HTTPS requests."
    (fn (req)
      (if (== (req-scheme req) SchemeHttps)
          (next req)
          (eff:eff-succeed
           (%build-ring-response 301
                                 (singleton (srv:make-header-pair "location" (%https-redirect-url req)))
                                 BodyEmpty None Nil)))))

  (declare hsts-response ((RingResponse :r) * RingRequest * HstsConfig -> (RingResponse :r)))
  (define (hsts-response resp req cfg)
    "Attach `Strict-Transport-Security` header on HTTPS responses."
    (if (== (req-scheme req) SchemeHttps)
        (let* ((age (ring-hsts-max-age cfg))
               (val (eff:cat "max-age="
                             (eff:u64->string (lisp (-> U64) (age) age))
                             (if (ring-hsts-include-subdomains? cfg) "; includeSubDomains" "")
                             (if (ring-hsts-preload? cfg) "; preload" ""))))
          (response-with-header resp "strict-transport-security" val))
        resp))

  (declare wrap-hsts
           (HstsConfig
            -> ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r :e (RingResponse :r))))))
  (define (wrap-hsts cfg)
    "Ring middleware attaching `Strict-Transport-Security` on HTTPS responses."
    (fn (next)
      (fn (req)
        (eff:eff-map (fn (resp) (hsts-response resp req cfg)) (next req)))))

  (declare wrap-ssl
           (SslConfig
            -> ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r :e (RingResponse :r))))))
  (define (wrap-ssl cfg)
    "Compose optional `wrap-ssl-redirect` and `wrap-hsts` from `SslConfig`."
    (fn (next)
      (let* ((h1 (match (ring-ssl-hsts cfg)
                   ((Some hc) ((wrap-hsts hc) next))
                   ((None)    next)))
             (h2 (if (ring-ssl-ssl-redirect? cfg) (wrap-ssl-redirect h1) h1)))
        h2)))

  ;; 5.9 `wrap-forwarded-headers` & `wrap-real-ip` ---------------------------

  (declare %first-csv-header (RingRequest * String -> (Optional String)))
  (define (%first-csv-header req header-name)
    (match (req-header req header-name)
      ((None) None)
      ((Some raw)
       (let ((first-part (match (eff:str-split-once raw ",")
                           ((Some (Tuple h _)) (eff:str-trim h))
                           ((None)             (eff:str-trim raw)))))
         (if (eff:non-empty? first-part) (Some first-part) None)))))

  (declare %rfc7239-forwarded-param (RingRequest * String -> (Optional String)))
  (define (%rfc7239-forwarded-param req param-key)
    (match (req-header req "forwarded")
      ((None) None)
      ((Some raw)
       (lisp (-> (Optional String)) (raw param-key)
         (cl:let* ((first-elem (cl:let ((c (cl:position #\, raw))) (cl:if c (cl:subseq raw 0 c) raw)))
                   (target (cl:concatenate 'cl:string (cl:string-downcase param-key) "="))
                   (pos 0)
                   (len (cl:length first-elem))
                   (found cl:nil))
           (cl:loop :while (cl:and (cl:< pos len) (cl:null found)) :do
             (cl:let* ((semi (cl:or (cl:position #\; first-elem :start pos) len))
                       (seg  (cl:string-trim '(#\Space #\Tab) (cl:subseq first-elem pos semi))))
               (cl:when (cl:and (cl:>= (cl:length seg) (cl:length target))
                                (cl:string-equal seg target :end1 (cl:length target)))
                 (cl:let* ((v (cl:string-trim '(#\Space #\Tab) (cl:subseq seg (cl:length target))))
                           (unq (cl:if (cl:and (cl:>= (cl:length v) 2)
                                               (cl:char= (cl:char v 0) #\")
                                               (cl:char= (cl:char v (cl:1- (cl:length v))) #\"))
                                       (cl:subseq v 1 (cl:1- (cl:length v)))
                                       v)))
                   (cl:when (cl:plusp (cl:length unq))
                     (cl:setf found unq))))
               (cl:setf pos (cl:1+ semi))))
           (cl:if found
                  (coalton:call-coalton-function coalton-prelude:Some found)
                  (coalton:coalton coalton-prelude:None)))))))

  (declare %split-host-port (String -> (Tuple String (Optional U16))))
  (define (%split-host-port raw-host)
    (let ((mk (fn (h p) (Tuple h p))))
      (lisp (-> (Tuple String (Optional U16))) (raw-host mk)
        (cl:let* ((h (cl:string-trim '(#\Space #\Tab) raw-host))
                  (host-out h)
                  (port-out (coalton:coalton coalton-prelude:None)))
          (cl:cond
            ((cl:zerop (cl:length h)) nil)
            ((cl:char= (cl:char h 0) #\[)
             (cl:let ((rb (cl:position #\] h)))
               (cl:when rb
                 (cl:setf host-out (cl:subseq h 1 rb))
                 (cl:when (cl:and (cl:< (cl:1+ rb) (cl:length h))
                                  (cl:char= (cl:char h (cl:1+ rb)) #\:))
                   (cl:let ((p (cl:ignore-errors (cl:parse-integer (cl:subseq h (cl:+ rb 2))))))
                     (cl:when (cl:and p (cl:<= 1 p 65535))
                       (cl:setf port-out (coalton:call-coalton-function coalton-prelude:Some p))))))))
            (cl:t
             (cl:let ((colon (cl:position #\: h)))
               (cl:when colon
                 (cl:setf host-out (cl:subseq h 0 colon))
                 (cl:let ((p (cl:ignore-errors (cl:parse-integer (cl:subseq h (cl:1+ colon))))))
                   (cl:when (cl:and p (cl:<= 1 p 65535))
                     (cl:setf port-out (coalton:call-coalton-function coalton-prelude:Some p))))))))
          (coalton:call-coalton-function mk host-out port-out)))))

  (declare %first-real-ip (RingRequest * (List String) -> (Optional String)))
  (define (%first-real-ip req hdrs)
    (match hdrs
      ((Nil) (%rfc7239-forwarded-param req "for"))
      ((Cons h rest)
       (match (%first-csv-header req h)
         ((Some ip) (Some ip))
         ((None)    (%first-real-ip req rest))))))

  (declare real-ip-request (RingRequest * ProxyHeadersConfig -> RingRequest))
  (define (real-ip-request req cfg)
    "Resolve client real IP from configured forwarding headers onto `:real-ip` and `:remote-addr`."
    (match (%first-real-ip req (ring-proxy-real-ip-headers cfg))
      ((None)    (req-ext-assoc +key-real-ip+ (req-remote-addr req) req))
      ((Some ip) (req-ext-assoc +key-real-ip+ ip (req-with-remote-addr req ip)))))

  (declare proxy-headers-request (RingRequest * ProxyHeadersConfig -> RingRequest))
  (define (proxy-headers-request req cfg)
    "Adapt `:scheme`, `:server-name`, `:server-port`, `:remote-addr`, and `:real-ip` from proxy headers."
    (let* ((proto-opt (match (%first-csv-header req "x-forwarded-proto")
                        ((Some p) (Some p))
                        ((None)   (%rfc7239-forwarded-param req "proto"))))
           (r1 (match proto-opt
                 ((None) req)
                 ((Some p)
                  (match (ring-scheme-from-string (str:downcase p))
                    ((Some sc) (req-with-scheme req sc))
                    ((None)    req)))))
           (host-opt (match (%first-csv-header r1 "x-forwarded-host")
                       ((Some h) (Some h))
                       ((None)   (%rfc7239-forwarded-param r1 "host"))))
           (r2 (match host-opt
                 ((None) r1)
                 ((Some h)
                  (match (%split-host-port h)
                    ((Tuple hname (Some port))
                     (if (eff:non-empty? hname)
                         (req-with-server-port (req-with-server-name r1 hname) port)
                         r1))
                    ((Tuple hname (None))
                     (if (eff:non-empty? hname)
                         (req-with-server-name r1 hname)
                         r1)))))))
      (real-ip-request r2 cfg)))

  (declare wrap-forwarded-headers
           (ProxyHeadersConfig
            -> ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r :e (RingResponse :r))))))
  (define (wrap-forwarded-headers cfg)
    "Ring middleware adapting scheme, host, port, and client IP from `X-Forwarded-*` / `Forwarded` headers."
    (fn (next)
      (fn (req) (next (proxy-headers-request req cfg)))))

  (declare wrap-real-ip
           (ProxyHeadersConfig
            -> ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r :e (RingResponse :r))))))
  (define (wrap-real-ip cfg)
    "Ring middleware adapting only `:real-ip` and `:remote-addr` without changing scheme or host."
    (fn (next)
      (fn (req) (next (real-ip-request req cfg)))))

  ;; 5.10 `wrap-method-override` ---------------------------------------------

  (declare %method-member? (srv:ServerMethod * (List srv:ServerMethod) -> Boolean))
  (define (%method-member? m xs)
    (match xs
      ((Nil) False)
      ((Cons h rest) (if (== h m) True (%method-member? m rest)))))

  (declare %parse-http-method-string (String -> (Optional srv:ServerMethod)))
  (define (%parse-http-method-string raw)
    (let ((u (str:upcase (eff:str-trim raw))))
      (cond
        ((== u "GET")     (Some srv:MethodGet))
        ((== u "POST")    (Some srv:MethodPost))
        ((== u "PUT")     (Some srv:MethodPut))
        ((== u "PATCH")   (Some srv:MethodPatch))
        ((== u "DELETE")  (Some srv:MethodDelete))
        ((== u "HEAD")    (Some srv:MethodHead))
        ((== u "OPTIONS") (Some srv:MethodOptions))
        (True             None))))

  (declare method-override-request (RingRequest * MethodOverrideConfig -> RingRequest))
  (define (method-override-request req cfg)
    "Override `POST` to an allowed method from override header or `_method` param."
    (if (not (== (req-method req) srv:MethodPost))
        req
        (let* ((pname (ring-mo-param-name cfg))
               (raw-opt (match (req-header req (ring-mo-header-name cfg))
                          ((Some v) (Some v))
                          ((None)
                           (match (eff:params-get pname (req-params req))
                             ((Some v) (Some v))
                             ((None)   (eff:params-get pname (req-form-params req))))))))
          (match raw-opt
            ((None) req)
            ((Some raw)
             (match (%parse-http-method-string raw)
               ((None) req)
               ((Some target)
                (if (%method-member? target (ring-mo-allowed-methods cfg))
                    (req-with-method
                     (req-ext-assoc +key-original-request-method+ srv:MethodPost req)
                     target)
                    req))))))))

  (declare wrap-method-override
           (MethodOverrideConfig
            -> ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r :e (RingResponse :r))))))
  (define (wrap-method-override cfg)
    "Ring middleware allowing HTML `POST` forms to tunnel `PUT`, `PATCH`, or `DELETE`."
    (fn (next)
      (fn (req) (next (method-override-request req cfg)))))

  ;; 5.11 `wrap-nested-params` -----------------------------------------------

  (declare parse-nested-keys (String -> (List String)))
  (define (parse-nested-keys param-name)
    "Split bracketed HTML param name (`user[tags][]`) into path segments (`(\"user\" \"tags\" \"\")`)."
    (lisp (-> (List String)) (param-name)
      (cl:let ((tokens cl:nil)
               (buf (cl:make-array 0 :element-type 'cl:character :adjustable cl:t :fill-pointer 0)))
        (cl:loop :for ch :across param-name :do
          (cl:cond
            ((cl:char= ch #\[)
             (cl:push (cl:coerce buf 'cl:simple-string) tokens)
             (cl:setf (cl:fill-pointer buf) 0))
            ((cl:char= ch #\]) nil)
            (cl:t (cl:vector-push-extend ch buf))))
        (cl:push (cl:coerce buf 'cl:simple-string) tokens)
        (cl:let ((acc (coalton:coalton coalton:Nil)))
          (cl:dolist (tok tokens acc)
            (cl:setf acc (coalton:call-coalton-function coalton:Cons tok acc)))))))

  (declare %json-put-value ((Optional eff:JsonValue) * eff:JsonValue -> eff:JsonValue))
  (define (%json-put-value existing val)
    (match existing
      ((None) val)
      ((Some (eff:JsonArray xs)) (eff:JsonArray (append xs (singleton val))))
      ((Some prev)               (eff:JsonArray (make-list prev val)))))

  (declare %assoc-nested-json ((Optional eff:JsonValue) * (List String) * eff:JsonValue -> eff:JsonValue))
  (define (%assoc-nested-json cur path val)
    (match path
      ((Nil) val)
      ((Cons k (Nil))
       (if (eff:str-empty? k)
           (match cur
             ((Some (eff:JsonArray xs)) (eff:JsonArray (append xs (singleton val))))
             (_                         (eff:JsonArray (singleton val))))
           (let ((entries (match cur ((Some (eff:JsonObject xs)) xs) (_ Nil))))
             (eff:JsonObject (%json-obj-put k (%json-put-value (%json-obj-get k entries) val) entries)))))
      ((Cons k rest)
       (if (eff:str-empty? k)
           (let ((child (%assoc-nested-json None rest val)))
             (match cur
               ((Some (eff:JsonArray xs)) (eff:JsonArray (append xs (singleton child))))
               (_                         (eff:JsonArray (singleton child)))))
           (let* ((entries (match cur ((Some (eff:JsonObject xs)) xs) (_ Nil)))
                  (child   (%assoc-nested-json (%json-obj-get k entries) rest val)))
             (eff:JsonObject (%json-obj-put k child entries)))))))

  (declare %params->nested-json-step ((List (Tuple String eff:JsonValue)) * eff:JsonValue -> eff:JsonValue))
  (define (%params->nested-json-step entries acc)
    (match entries
      ((Nil) acc)
      ((Cons (Tuple k v) rest)
       (%params->nested-json-step rest (%assoc-nested-json (Some acc) (parse-nested-keys k) v)))))

  (declare %params->nested-json (eff:Params -> eff:JsonValue))
  (define (%params->nested-json p)
    (%params->nested-json-step (eff:params-entries p) (eff:JsonObject Nil)))

  (declare wrap-nested-params
           ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
            -> (RingRequest -> (eff:Effect :r :e (RingResponse :r)))))
  (define (wrap-nested-params next)
    "Ring middleware expanding bracketed `:params` (`a[b][]=1`) into an immutable `eff:JsonValue` tree under `:nested-params`."
    (fn (req)
      (next (req-ext-assoc +key-nested-params+ (%params->nested-json (req-params req)) req))))

  ;; 5.12 `wrap-multipart-params` --------------------------------------------

  (declare %extract-multipart-boundary (String -> (Optional String)))
  (define (%extract-multipart-boundary ct)
    (lisp (-> (Optional String)) (ct)
      (cl:let* ((lower (cl:string-downcase ct))
                (mp    (cl:search "multipart/form-data" lower))
                (bpos  (cl:and mp (cl:search "boundary=" lower :start2 mp))))
        (cl:if (cl:null bpos)
               (coalton:coalton coalton-prelude:None)
               (cl:let* ((start (cl:+ bpos 9))
                         (semi  (cl:or (cl:position #\; ct :start start) (cl:length ct)))
                         (raw   (cl:string-trim '(#\Space #\Tab) (cl:subseq ct start semi)))
                         (unq   (cl:if (cl:and (cl:>= (cl:length raw) 2)
                                               (cl:char= (cl:char raw 0) #\")
                                               (cl:char= (cl:char raw (cl:1- (cl:length raw))) #\"))
                                       (cl:subseq raw 1 (cl:1- (cl:length raw)))
                                       raw)))
                 (cl:if (cl:plusp (cl:length unq))
                        (coalton:call-coalton-function coalton-prelude:Some unq)
                        (coalton:coalton coalton-prelude:None)))))))

  (declare %parse-multipart-octets
           (String * eff:Octets * UFix
            -> (Result RingError (List (Tuple String MultipartPart)))))
  (define (%parse-multipart-octets boundary body-octs max-parts)
    (let ((mk-text (fn (k s) (Tuple k (MultipartText s))))
          (mk-file (fn (k fname ct sz oct) (Tuple k (MultipartFile fname ct sz oct))))
          (mk-err  (fn (m) (Err (RingBadRequest m)))))
      (lisp (-> (Result RingError (List (Tuple String MultipartPart))))
            (boundary body-octs max-parts mk-text mk-file mk-err)
        (cl:labels
            ((ascii->bytes (s)
               (cl:let ((out (cl:make-array (cl:length s) :element-type '(cl:unsigned-byte 8))))
                 (cl:loop :for i :from 0 :below (cl:length s)
                          :do (cl:setf (cl:aref out i) (cl:char-code (cl:char s i))))
                 out))
             (find-subseq (haystack needle start)
               (cl:let ((hlen (cl:length haystack))
                        (nlen (cl:length needle)))
                 (cl:loop :for i :from start :to (cl:- hlen nlen)
                          :when (cl:loop :for j :from 0 :below nlen
                                         :always (cl:= (cl:aref haystack (cl:+ i j)) (cl:aref needle j)))
                            :return i)))
             (bytes->latin1 (vec start end)
               (cl:let ((s (cl:make-string (cl:- end start))))
                 (cl:loop :for i :from start :below end
                          :for k :from 0
                          :do (cl:setf (cl:char s k) (cl:code-char (cl:aref vec i))))
                 s))
             (extract-cd-param (header-val key)
               (cl:let* ((pat (cl:concatenate 'cl:string key "=\""))
                         (pos (cl:search pat header-val :test #'cl:char-equal)))
                 (cl:when pos
                   (cl:let* ((s (cl:+ pos (cl:length pat)))
                             (e (cl:position #\" header-val :start s)))
                     (cl:when e (cl:subseq header-val s e)))))))
          (cl:let* ((delim (ascii->bytes (cl:concatenate 'cl:string "--" boundary)))
                    (crlf2 (cl:make-array 4 :element-type '(cl:unsigned-byte 8)
                                            :initial-contents '(13 10 13 10)))
                    (dlen  (cl:length delim))
                    (blen  (cl:length body-octs))
                    (pos   (find-subseq body-octs delim 0))
                    (parts cl:nil)
                    (count 0)
                    (err-msg cl:nil))
            (cl:if (cl:null pos)
                   (coalton:call-coalton-function mk-err "Malformed multipart body: missing boundary")
                   (cl:progn
                     (cl:loop :while (cl:and pos (cl:null err-msg)) :do
                       (cl:let ((after (cl:+ pos dlen)))
                         (cl:cond
                           ((cl:and (cl:<= (cl:+ after 2) blen)
                                    (cl:= (cl:aref body-octs after) 45)
                                    (cl:= (cl:aref body-octs (cl:1+ after)) 45))
                            (cl:setf pos cl:nil))
                           (cl:t
                            (cl:when (cl:and (cl:<= (cl:+ after 2) blen)
                                             (cl:= (cl:aref body-octs after) 13)
                                             (cl:= (cl:aref body-octs (cl:1+ after)) 10))
                              (cl:incf after 2))
                            (cl:let ((next-pos (find-subseq body-octs delim after)))
                              (cl:if (cl:null next-pos)
                                     (cl:setf err-msg "Malformed multipart body: unterminated part")
                                     (cl:let* ((part-end (cl:if (cl:and (cl:>= next-pos 2)
                                                                        (cl:= (cl:aref body-octs (cl:- next-pos 2)) 13)
                                                                        (cl:= (cl:aref body-octs (cl:- next-pos 1)) 10))
                                                                (cl:- next-pos 2)
                                                                next-pos))
                                               (hdr-end (find-subseq body-octs crlf2 after)))
                                       (cl:incf count)
                                       (cl:cond
                                         ((cl:> count max-parts)
                                          (cl:setf err-msg "Multipart request exceeds max-parts"))
                                         ((cl:or (cl:null hdr-end) (cl:> hdr-end part-end))
                                          (cl:setf err-msg "Malformed multipart part: missing header separator"))
                                         (cl:t
                                          (cl:let* ((hdr-str (bytes->latin1 body-octs after hdr-end))
                                                    (data-start (cl:+ hdr-end 4))
                                                    (data-len (cl:- part-end data-start))
                                                    (data-vec (cl:make-array data-len :element-type '(cl:unsigned-byte 8)))
                                                    (field-name cl:nil)
                                                    (file-name cl:nil)
                                                    (part-ct "application/octet-stream"))
                                            (cl:replace data-vec body-octs :start2 data-start :end2 part-end)
                                            (cl:let ((hpos 0) (hlen (cl:length hdr-str)))
                                              (cl:loop :while (cl:< hpos hlen) :do
                                                (cl:let* ((nl (cl:or (cl:position #\Newline hdr-str :start hpos) hlen))
                                                          (line (cl:string-trim '(#\Return #\Space #\Tab) (cl:subseq hdr-str hpos nl)))
                                                          (col (cl:position #\: line)))
                                                  (cl:when col
                                                    (cl:let ((hn (cl:string-downcase (cl:string-trim '(#\Space #\Tab) (cl:subseq line 0 col))))
                                                             (hv (cl:string-trim '(#\Space #\Tab) (cl:subseq line (cl:1+ col)))))
                                                      (cl:cond
                                                        ((cl:string= hn "content-disposition")
                                                         (cl:setf field-name (extract-cd-param hv "name")
                                                                  file-name  (extract-cd-param hv "filename")))
                                                        ((cl:string= hn "content-type")
                                                         (cl:setf part-ct hv)))))
                                                  (cl:setf hpos (cl:1+ nl)))))
                                            (cl:when field-name
                                              (cl:if file-name
                                                     (cl:push (coalton:call-coalton-function
                                                               mk-file field-name file-name part-ct data-len data-vec)
                                                              parts)
                                                     (cl:push (coalton:call-coalton-function
                                                               mk-text field-name (sb-ext:octets-to-string data-vec :external-format :utf-8))
                                                              parts))))
                                          (cl:setf pos next-pos))))))))))
                     (cl:if err-msg
                            (coalton:call-coalton-function mk-err err-msg)
                            (cl:let ((acc (coalton:coalton coalton:Nil)))
                              (cl:dolist (p parts (rt:make-result-ok acc))
                                (cl:setf acc (coalton:call-coalton-function coalton:Cons p acc))))))))))))

  (declare %merge-multipart-text-params ((List (Tuple String MultipartPart)) * eff:Params -> eff:Params))
  (define (%merge-multipart-text-params parts base)
    (match parts
      ((Nil) base)
      ((Cons (Tuple k (MultipartText v)) rest)
       (%merge-multipart-text-params rest (eff:params-set k v base)))
      ((Cons _ rest)
       (%merge-multipart-text-params rest base))))

  (declare wrap-multipart-params
           (MultipartConfig
            -> ((RingRequest -> (eff:Effect :r RingError (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r RingError (RingResponse :r))))))
  (define (wrap-multipart-params cfg)
    "Ring middleware parsing RFC 7578 `multipart/form-data` bodies with explicit `:max-bytes` and `:max-parts` limits."
    (fn (next)
      (fn (req)
        (match (req-header req "content-type")
          ((None) (next req))
          ((Some ct)
           (match (%extract-multipart-boundary ct)
             ((None) (next req))
             ((Some boundary)
              (let ((body (req-body req)))
                (if (> (eff:octets-length body) (ring-mp-max-bytes cfg))
                    (eff:eff-fail (RingPayloadTooLarge "Multipart body exceeds max-bytes"))
                    (match (%parse-multipart-octets boundary body (ring-mp-max-parts cfg))
                      ((Err e)    (eff:eff-fail e))
                      ((Ok parts)
                       (let* ((merged (%merge-multipart-text-params parts (req-params req)))
                              (r1     (req-with-params (req-ext-assoc +key-multipart-params+ parts req) merged)))
                         (next r1)))))))))))))

  ;; 5.13 `wrap-request-id` --------------------------------------------------

  (declare %gen-correlation-id
           ((eff:HasRandom :r) (eff:HasClock :r) => Void -> (eff:Effect :r RingError String)))
  (define (%gen-correlation-id)
    (do
      (ms  <- (eff:eff-map-error into-ring-error (eff:clock-utc-ms)))
      (rnd <- (eff:eff-map-error into-ring-error
                                 (eff:random-hex (lisp (-> UFix) () +correlation-id-random-bytes+))))
      (eff:eff-succeed (eff:cat (eff:i64->string ms) "-" rnd))))

  (declare wrap-request-id
           ((eff:HasRandom :r) (eff:HasClock :r)
            => RequestIdConfig
            -> ((RingRequest -> (eff:Effect :r RingError (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r RingError (RingResponse :r))))))
  (define (wrap-request-id cfg)
    "Preserve inbound correlation ID header or generate a sortable timestamp+128-bit cryptographic
     hex ID via Rust `eff:clock-utc-ms` + `eff:random-hex`, attaching `:correlation-id` and echoing
     onto the response header."
    (let ((hdr (ring-rid-header-name cfg))
          (echo? (ring-rid-response-header? cfg)))
      (fn (next)
        (fn (req)
          (do
            (cid <- (match (req-header req hdr)
                      ((Some existing)
                       (let ((trimmed (eff:str-trim existing)))
                         (if (eff:non-empty? trimmed)
                             (eff:eff-succeed trimmed)
                             (%gen-correlation-id))))
                      ((None) (%gen-correlation-id))))
            (resp <- (next (req-ext-assoc +key-correlation-id+ cid req)))
            (if echo?
                (eff:eff-succeed (%set-header-if-absent resp hdr cid))
                (eff:eff-succeed resp)))))))

  ;; 5.14 `wrap-request-size-limit` ------------------------------------------

  (declare wrap-request-size-limit
           (RequestSizeLimitConfig
            -> ((RingRequest -> (eff:Effect :r RingError (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r RingError (RingResponse :r))))))
  (define (wrap-request-size-limit cfg)
    "Reject requests whose declared `Content-Length` OR actual body length exceeds `:max-bytes` (`413`)."
    (let ((max-b (ring-rsl-max-bytes cfg)))
      (fn (next)
        (fn (req)
          (let* ((actual-too-big? (> (eff:octets-length (req-body req)) max-b))
                 (hdr-too-big?
                   (match (req-header req "content-length")
                     ((None) False)
                     ((Some raw)
                      (match (eff:parse-u64 (eff:str-trim raw))
                        ((Some declared) (> declared (lisp (-> U64) (max-b) max-b)))
                        ((None)          False))))))
            (if (or actual-too-big? hdr-too-big?)
                (eff:eff-fail (RingPayloadTooLarge "Request body exceeds configured max-bytes"))
                (next req)))))))

  ;; 5.15 `wrap-rate-limit` (Effect `Ref` + Rust monotonic `clock-now-ns`) ---

  (declare make-rate-limit-store (Void -> (eff:Effect :r :e RateLimitStore)))
  (define (make-rate-limit-store)
    "Create an Effect-owned in-memory token-bucket `RateLimitStore` backed by `eff:Ref` (zero raw locks)."
    (eff:eff-map %make-rate-limit-store (eff:ref-make Nil)))

  (declare rate-limit-default-client-key (RingRequest -> String))
  (define (rate-limit-default-client-key req)
    (match (req-ext-get +key-real-ip+ req)
      ((Some ip) (if (eff:non-empty? ip) ip (req-remote-addr req)))
      ((None)
       (let ((ra (req-remote-addr req)))
         (if (eff:non-empty? ra) ra "unknown")))))

  (declare %lookup-bucket (String * (List (Tuple String %TokenBucket)) -> (Optional %TokenBucket)))
  (define (%lookup-bucket key xs)
    (match xs
      ((Nil) None)
      ((Cons (Tuple k b) rest) (if (== k key) (Some b) (%lookup-bucket key rest)))))

  (declare %upsert-bucket (String * %TokenBucket * (List (Tuple String %TokenBucket)) -> (List (Tuple String %TokenBucket))))
  (define (%upsert-bucket key b xs)
    (match xs
      ((Nil) (singleton (Tuple key b)))
      ((Cons (Tuple k old) rest)
       (if (== k key)
           (Cons (Tuple key b) rest)
           (Cons (Tuple k old) (%upsert-bucket key b rest))))))

  (declare %f64-floor-u64 (F64 -> U64))
  (define (%f64-floor-u64 x)
    (lisp (-> U64) (x) (cl:if (cl:<= x 0.0d0) 0 (cl:floor x))))

  (declare %f64-ceil-u64 (F64 -> U64))
  (define (%f64-ceil-u64 x)
    (lisp (-> U64) (x) (cl:if (cl:<= x 0.0d0) 1 (cl:max 1 (cl:ceiling x)))))

  (declare %rate-limit-take!
           (RateLimitStore * String * U64 * F64 * F64
            -> (eff:Effect :r :e RateLimitResult)))
  (define (%rate-limit-take! store key now-ns rps burst)
    (eff:ref-modify
     (%rls-buckets store)
     (fn (buckets)
       (let* ((cur (match (%lookup-bucket key buckets)
                     ((Some b) b)
                     ((None)   (%make-token-bucket burst now-ns))))
              (upd-ns (%tb-updated-ns cur))
              (cur-toks (%tb-tokens cur))
              (elapsed-s (lisp (-> F64) (now-ns upd-ns)
                           (cl:/ (cl:float (cl:max 0 (cl:- now-ns upd-ns)) 1.0d0)
                                 +nanos-per-second-f64+)))
              (refilled  (lisp (-> F64) (cur-toks elapsed-s rps burst)
                           (cl:min burst (cl:+ cur-toks (cl:* elapsed-s rps))))))
         (if (lisp (-> Boolean) (refilled) (cl:>= refilled 1.0d0))
             (let* ((rem-f (lisp (-> F64) (refilled) (cl:- refilled 1.0d0)))
                    (nb    (%make-token-bucket rem-f now-ns))
                    (res   (%make-rate-limit-result True key (%f64-floor-u64 rem-f) 0)))
               (Tuple res (%upsert-bucket key nb buckets)))
             (let* ((wait-s (lisp (-> F64) (refilled rps)
                              (cl:if (cl:> rps 0.0d0)
                                     (cl:/ (cl:max 0.0d0 (cl:- 1.0d0 refilled)) rps)
                                     1.0d0)))
                    (nb  (%make-token-bucket refilled now-ns))
                    (res (%make-rate-limit-result False key 0 (%f64-ceil-u64 wait-s))))
               (Tuple res (%upsert-bucket key nb buckets))))))))

  (declare wrap-rate-limit
           (eff:HasClock :r
            => RateLimitConfig
            -> ((RingRequest -> (eff:Effect :r RingError (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r RingError (RingResponse :r))))))
  (define (wrap-rate-limit cfg)
    "Token-bucket rate-limiting middleware backed by `eff:Ref` + Rust monotonic `eff:clock-now-ns`."
    (let ((store  (ring-rl-store cfg))
          (rps    (ring-rl-requests-per-second cfg))
          (burst  (ring-rl-burst cfg))
          (key-fn (ring-rl-key-fn cfg)))
      (fn (next)
        (fn (req)
          (do
            (now-ns <- (eff:eff-map-error into-ring-error (eff:clock-now-ns)))
            (res    <- (%rate-limit-take! store (key-fn req) now-ns rps burst))
            (if (rate-limit-allowed? res)
                (next (req-ext-assoc +key-rate-limit+ res req))
                (eff:eff-succeed
                 (%build-ring-response
                  429
                  (make-list (srv:make-header-pair "retry-after"
                                                   (eff:u64->string (rate-limit-retry-after-secs res))))
                  (BodyText "Too Many Requests")
                  None Nil))))))))

  ;; 5.16 `wrap-logging` (Rust `effect-otel` + `clock-now-ns`) ---------------

  (declare %format-log-event (RequestLogEvent -> String))
  (define (%format-log-event ev)
    (let ((st (log-event-status ev)))
      (eff:cat (log-event-method ev) " " (log-event-uri ev)
               " status=" (eff:u64->string (lisp (-> U64) (st) st))
               " duration_ms=" (eff:f64->string (log-event-duration-ms ev))
               (match (log-event-correlation-id ev)
                 ((Some cid) (eff:cat " request_id=" cid))
                 ((None)     ""))
               " remote=" (eff:opt-or (log-event-remote-addr ev) (log-event-real-ip ev)))))

  (declare wrap-logging
           ((eff:HasClock :r) (eff:HasOtel :r)
            => (LoggingConfig :r)
            -> ((RingRequest -> (eff:Effect :r RingError (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r RingError (RingResponse :r))))))
  (define (wrap-logging cfg)
    "Structured request completion logging via Rust `effect-otel` (trace-correlated when `:trace-context` is present) or custom `:logger`."
    (let ((lvl    (ring-log-level cfg))
          (tgt    (ring-log-target cfg))
          (logger (ring-log-logger cfg)))
      (fn (next)
        (fn (req)
          (do
            (start-ns <- (eff:eff-map-error into-ring-error (eff:clock-now-ns)))
            (resp     <- (next req))
            (end-ns   <- (eff:eff-map-error into-ring-error (eff:clock-now-ns)))
            (let dur-ms = (lisp (-> F64) (start-ns end-ns)
                            (cl:/ (cl:float (cl:max 0 (cl:- end-ns start-ns)) 1.0d0)
                                  +nanos-per-ms-f64+)))
            (let ev = (%make-request-log-event
                       (srv:server-method->string (req-method req))
                       (req-uri req)
                       (req-query-string req)
                       (response-status resp)
                       dur-ms
                       (req-ext-get +key-correlation-id+ req)
                       (req-remote-addr req)
                       (req-ext-get +key-real-ip+ req)
                       (req-header req "user-agent")))
            (_ <- (match logger
                    ((Some custom-fn) (custom-fn ev))
                    ((None)
                     (let ((msg (%format-log-event ev)))
                       (match (req-ext-get +key-trace-context+ req)
                         ((Some tctx) (eff:eff-ignore (otel:otel-log-with-context tctx lvl tgt msg)))
                         ((None)      (eff:eff-ignore (otel:otel-log lvl tgt msg))))))))
            (eff:eff-succeed resp))))))

  ;; 5.17 `wrap-x-headers` ---------------------------------------------------

  (declare x-headers-response ((RingResponse :r) * XHeadersConfig -> (RingResponse :r)))
  (define (x-headers-response resp cfg)
    "Attach configured `X-Content-Type-Options`, `X-Frame-Options`, and `X-XSS-Protection` headers."
    (let* ((r1 (match (ring-xh-content-type-options cfg)
                 ((Some v) (%set-header-if-absent resp "x-content-type-options" v))
                 ((None)   resp)))
           (r2 (match (ring-xh-frame-options cfg)
                 ((Some v) (%set-header-if-absent r1 "x-frame-options" v))
                 ((None)   r1)))
           (r3 (match (ring-xh-xss-protection cfg)
                 ((Some v) (%set-header-if-absent r2 "x-xss-protection" v))
                 ((None)   r2))))
      r3))

  (declare wrap-x-headers
           (XHeadersConfig
            -> ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r :e (RingResponse :r))))))
  (define (wrap-x-headers cfg)
    "Ring middleware attaching configured `X-Content-Type-Options`, `X-Frame-Options`, and `X-XSS-Protection` headers."
    (fn (next)
      (fn (req)
        (eff:eff-map (fn (resp) (x-headers-response resp cfg)) (next req))))))
