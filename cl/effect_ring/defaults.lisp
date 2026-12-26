;;;; cl/effect_ring/defaults.lisp
;;;;
;;;; Ring / Fast-Twitch declarative middleware bundles (`api-defaults`,
;;;; `site-defaults`, `defaults-config`, `wrap-defaults`) composing hardened
;;;; Rust-backed core middleware + Fast-Twitch extras in canonical Ring order.

(cl:in-package #:effect-ring)

(eff:def-record (RingDefaultsConfig :r) (:prefix ring-defaults :make %make-ring-defaults-config)
  (:params             :bool)
  (:nested-params      :bool)
  (:multipart          (:opt MultipartConfig))
  (:method-override    (:opt MethodOverrideConfig))
  (:json-body          :bool)
  (:json-response      :bool)
  (:cookies            :bool)
  (:session-factory    (:opt RingSessionFactory))
  (:flash              :bool)
  (:identity           :bool)
  (:anti-forgery       (:opt RingCsrfConfig))
  (:security-headers   (:opt RingSecurityConfig))
  (:x-headers          (:opt XHeadersConfig))
  (:csp                (:opt CspConfig))
  (:ssl                (:opt SslConfig))
  (:proxy-headers      (:opt ProxyHeadersConfig))
  (:absolute-redirects :bool)
  (:static             (:opt RingStaticConfig))
  (:cache-policy       (:opt CachePolicyConfig))
  (:content-type       (:opt ContentTypeConfig))
  (:content-length     :bool)
  (:default-charset    (:opt :string))
  (:not-modified       :bool)
  (:head               :bool)
  (:locale             (:opt (:tuple (:list (:tuple :string :string)) :string)))
  (:request-id         (:opt RequestIdConfig))
  (:request-size-limit (:opt RequestSizeLimitConfig))
  (:rate-limit         (:opt RateLimitConfig))
  (:logging            (:opt (LoggingConfig :r)))
  (:otel-prefix        (:opt :string))
  (:metrics-prefix     (:opt :string))
  (:timeout            (:opt eff:Duration)))

(coalton-toplevel

  (declare %default-api-security (Void -> RingSecurityConfig))
  (define (%default-api-security)
    (%make-ring-security-config "DENY" "nosniff" "no-referrer" None None None))

  (declare %default-site-security (Void -> RingSecurityConfig))
  (define (%default-site-security)
    (%make-ring-security-config "SAMEORIGIN" "nosniff" "strict-origin-when-cross-origin" None None None))

  (declare api-defaults (Void -> (RingDefaultsConfig :r)))
  (define (api-defaults)
    "Standard Ring/Fast-Twitch API defaults: params, JSON body/response, security headers, content-length, head, not-modified."
    (%make-ring-defaults-config
     True False None None True True False None False False None
     (Some (%default-api-security)) None None None None False None None None True None True True
     None None None None None None None None))

  (declare site-defaults (RingSessionFactory -> (RingDefaultsConfig :r)))
  (define (site-defaults session-factory)
    "Standard Ring/Fast-Twitch browser site defaults: params, nested params, cookies, encrypted `identity_rs`
     session, flash, identity, CSRF anti-forgery, security headers, content-length, head, not-modified."
    (%make-ring-defaults-config
     True True None None False False True (Some session-factory) True True
     (Some (%make-ring-csrf-config "x-csrf-token" "_csrf_token" True))
     (Some (%default-site-security)) None None None None False None None None True (Some "utf-8") True True
     None None None None None None None None))

  (declare %maybe-wrap
           (Boolean
            * ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
               -> (RingRequest -> (eff:Effect :r :e (RingResponse :r))))
            * (RingRequest -> (eff:Effect :r :e (RingResponse :r)))
            -> (RingRequest -> (eff:Effect :r :e (RingResponse :r)))))
  (define (%maybe-wrap enabled? mw handler)
    (if enabled? (mw handler) handler))

  (declare %maybe-wrap-opt
           ((Optional :cfg)
            * (:cfg -> ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
                        -> (RingRequest -> (eff:Effect :r :e (RingResponse :r)))))
            * (RingRequest -> (eff:Effect :r :e (RingResponse :r)))
            -> (RingRequest -> (eff:Effect :r :e (RingResponse :r)))))
  (define (%maybe-wrap-opt opt make-mw handler)
    (match opt
      ((Some cfg) ((make-mw cfg) handler))
      ((None)     handler)))

  (declare wrap-defaults
           ((eff:HasWeb :r) (eff:HasIdentity :r) (eff:HasOtel :r) (eff:HasClock :r) (eff:HasRandom :r)
            => (RingDefaultsConfig :r)
            -> ((RingRequest -> (eff:Effect :r RingError (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r RingError (RingResponse :r))))))
  (define (wrap-defaults cfg)
    "Compose enabled Rust-backed Ring + Fast-Twitch middleware in canonical order:
     otel -> metrics -> logging -> request-id -> proxy-headers -> ssl -> timeout ->
     rate-limit -> request-size-limit -> security-headers -> x-headers -> csp ->
     absolute-redirects -> head -> not-modified -> content-type -> content-length ->
     cache-policy -> default-charset -> static -> cookies -> session -> flash ->
     identity -> anti-forgery -> params -> multipart -> method-override ->
     nested-params -> json-body -> json-response -> locale -> handler."
    (fn (handler)
      (let* ((h1  (%maybe-wrap-opt (ring-defaults-locale cfg)
                                   (fn (pair) (match pair ((Tuple sup def) (wrap-locale sup def))))
                                   handler))
             (h2  (%maybe-wrap (ring-defaults-json-response cfg) wrap-json-response h1))
             (h3  (%maybe-wrap (ring-defaults-json-body cfg) wrap-json-body h2))
             (h4  (%maybe-wrap (ring-defaults-nested-params cfg) wrap-nested-params h3))
             (h5  (%maybe-wrap-opt (ring-defaults-method-override cfg) wrap-method-override h4))
             (h6  (%maybe-wrap-opt (ring-defaults-multipart cfg) wrap-multipart-params h5))
             (h7  (%maybe-wrap (ring-defaults-params cfg) wrap-params h6))
             (h8  (%maybe-wrap-opt (ring-defaults-anti-forgery cfg) wrap-anti-forgery h7))
             (h9  (%maybe-wrap (ring-defaults-identity cfg) wrap-identity h8))
             (h10 (%maybe-wrap (ring-defaults-flash cfg) wrap-flash h9))
             (h11 (%maybe-wrap-opt (ring-defaults-session-factory cfg) wrap-session h10))
             (h12 (%maybe-wrap (ring-defaults-cookies cfg) wrap-cookies h11))
             (h13 (%maybe-wrap-opt (ring-defaults-static cfg) wrap-static h12))
             (h14 (%maybe-wrap-opt (ring-defaults-default-charset cfg) wrap-default-charset h13))
             (h15 (%maybe-wrap-opt (ring-defaults-cache-policy cfg) wrap-cache-policy h14))
             (h16 (%maybe-wrap (ring-defaults-content-length cfg) wrap-content-length h15))
             (h17 (%maybe-wrap-opt (ring-defaults-content-type cfg) wrap-content-type h16))
             (h18 (%maybe-wrap (ring-defaults-not-modified cfg) wrap-not-modified h17))
             (h19 (%maybe-wrap (ring-defaults-head cfg) wrap-head h18))
             (h20 (%maybe-wrap (ring-defaults-absolute-redirects cfg) wrap-absolute-redirects h19))
             (h21 (%maybe-wrap-opt (ring-defaults-csp cfg) wrap-content-security-policy h20))
             (h22 (%maybe-wrap-opt (ring-defaults-x-headers cfg) wrap-x-headers h21))
             (h23 (%maybe-wrap-opt (ring-defaults-security-headers cfg) wrap-security-headers h22))
             (h24 (%maybe-wrap-opt (ring-defaults-request-size-limit cfg) wrap-request-size-limit h23))
             (h25 (%maybe-wrap-opt (ring-defaults-rate-limit cfg) wrap-rate-limit h24))
             (h26 (%maybe-wrap-opt (ring-defaults-timeout cfg) wrap-timeout h25))
             (h27 (%maybe-wrap-opt (ring-defaults-ssl cfg) wrap-ssl h26))
             (h28 (%maybe-wrap-opt (ring-defaults-proxy-headers cfg) wrap-forwarded-headers h27))
             (h29 (%maybe-wrap-opt (ring-defaults-request-id cfg) wrap-request-id h28))
             (h30 (%maybe-wrap-opt (ring-defaults-logging cfg) wrap-logging h29))
             (h31 (%maybe-wrap-opt (ring-defaults-metrics-prefix cfg) wrap-metrics h30))
             (h32 (%maybe-wrap-opt (ring-defaults-otel-prefix cfg) wrap-otel h31)))
        h32))))

;;; Data-Driven Clojure Builder (`ring:defaults-config`) ----------------------

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defparameter *ring-defaults-fields*
    '((:params             :bool coalton:True)
      (:nested-params      :bool coalton:False)
      (:multipart          :opt  coalton-prelude:None)
      (:method-override    :opt  coalton-prelude:None)
      (:json-body          :bool coalton:False)
      (:json-response      :bool coalton:False)
      (:cookies            :bool coalton:False)
      (:session-factory    :opt  coalton-prelude:None)
      (:flash              :bool coalton:False)
      (:identity           :bool coalton:False)
      (:anti-forgery       :opt  coalton-prelude:None)
      (:security-headers   :opt  (coalton-prelude:Some (%default-api-security)))
      (:x-headers          :opt  coalton-prelude:None)
      (:csp                :opt  coalton-prelude:None)
      (:ssl                :opt  coalton-prelude:None)
      (:proxy-headers      :opt  coalton-prelude:None)
      (:absolute-redirects :bool coalton:False)
      (:static             :opt  coalton-prelude:None)
      (:cache-policy       :opt  coalton-prelude:None)
      (:content-type       :opt  coalton-prelude:None)
      (:content-length     :bool coalton:False)
      (:default-charset    :opt  coalton-prelude:None)
      (:not-modified       :bool coalton:True)
      (:head               :bool coalton:True)
      (:locale             :opt  coalton-prelude:None)
      (:request-id         :opt  coalton-prelude:None)
      (:request-size-limit :opt  coalton-prelude:None)
      (:rate-limit         :opt  coalton-prelude:None)
      (:logging            :opt  coalton-prelude:None)
      (:otel-prefix        :opt  coalton-prelude:None)
      (:metrics-prefix     :opt  coalton-prelude:None)
      (:timeout            :opt  coalton-prelude:None))
    "Data-driven field table for `ring:defaults-config` (key, kind, default)."))

(rt:defmacro! defaults-config (cl:&rest opts)
  "Data-driven Clojure/Malli builder for `RingDefaultsConfig` (zero hidden magic budgets):
     (ring:defaults-config :params True :json-body True :json-response True
                           :security-headers (ring:security-headers-config)
                           :request-id (ring:request-id-config)
                           :not-modified True :head True)"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "ring:defaults-config requires an even keyword plist, got ~S" opts))
  (cl:let ((vals (cl:make-hash-table :test 'cl:eq)))
    (cl:dolist (entry *ring-defaults-fields*)
      (cl:setf (cl:gethash (cl:first entry) vals) (cl:third entry)))
    (cl:labels ((bool-v (v)
                  (cl:cond
                    ((cl:member v '(cl:t coalton:True :true) :test #'cl:eq) 'coalton:True)
                    ((cl:member v '(cl:nil coalton:Nil coalton:False :false) :test #'cl:eq) 'coalton:False)
                    (cl:t v)))
                (opt-v (v)
                  (cl:cond
                    ((cl:or (cl:null v) (cl:eq v 'coalton-prelude:None) (cl:eq v 'coalton:False)) 'coalton-prelude:None)
                    ((cl:and (cl:consp v) (cl:eq (cl:first v) 'coalton-prelude:Some)) v)
                    (cl:t `(coalton-prelude:Some ,v)))))
      (cl:loop :for (k v) :on opts :by #'cl:cddr :do
        (cl:let ((desc (cl:assoc k *ring-defaults-fields* :test #'cl:eq)))
          (cl:unless desc
            (cl:error "Unknown ring:defaults-config key ~S" k))
          (cl:setf (cl:gethash k vals)
                   (cl:if (cl:eq (cl:second desc) :bool) (bool-v v) (opt-v v))))))
    `(%make-ring-defaults-config
      ,@(cl:mapcar (cl:lambda (entry) (cl:gethash (cl:first entry) vals))
                   *ring-defaults-fields*))))
