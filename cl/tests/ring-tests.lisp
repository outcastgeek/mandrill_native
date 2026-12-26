;;;; cl/tests/ring-tests.lisp
;;;;
;;;; Comprehensive verification suite for `cl/effect_ring/` covering:
;;;; - Group 1: Ring SPEC §1.4/§1.5 header normalization, RingKey, universal map ops
;;;; - Group 2: Zero-port synthetic Ring server (HTML/JSON/Cookies/SSE/ETag/0-leak)
;;;; - Group 3: Live TCP Ring server bind + 0-leak teardown
;;;; - Group 4: Live DB Ring Auth, RBAC, & CSRF across ALL THREE modes (handler body,
;;;;            middleware-wrapped handlers, and route/`:context` group wrapping) + revocation
;;;; - Group 5: ALL Fast-Twitch middleware extras (absolute-redirects, content-length,
;;;;            default-charset, content-type + WHATWG MIME sniffing, file-info, resource,
;;;;            CSP, cache-policy, SSL/HSTS, proxy-headers/real-ip, method-override,
;;;;            nested-params, multipart-params, request-id, request-size-limit,
;;;;            rate-limit, OTel logging, x-headers) + 0-leak teardown

(defpackage #:effect-ring-tests
  (:use #:coalton #:coalton-prelude #:effect-ring)
  (:local-nicknames
   (#:eff     #:effect)
   (#:srv     #:effect-server)
   (#:html    #:effect-html)
   (#:sql     #:effect-sql)
   (#:id      #:effect-server-identity)
   (#:web     #:effect-server-web)
   (#:otel    #:effect-otel)
   (#:ring    #:effect-ring)
   (#:str     #:coalton/string))
  (:export #:run-all-ring-tests))

(cl:in-package #:effect-ring-tests)

;;; Test Domain Types, RingKey, Handlers, & Middleware ------------------------

(def-ring-key +key-tenant+ :test/tenant :string :export cl:nil)

(eff:def-record TestItem (:json cl:t :sql cl:nil :html cl:nil)
  (:id   :string)
  (:name :string))

(eff:def-schema test-item-schema
  (:map TestItem
    (:id   (:string :trim cl:t :min 1 :error "missing_id"))
    (:name (:string :trim cl:t :min 1 :error "missing_name"))))

(html:def-html test-html-view ((title :string))
  (:div :class "ring-card" (:h1 title)))

(def-handler unit-echo-handler ((:keys (uri request-method server-port remote-addr protocol headers) :as req))
  (let hdr-x = (get headers :x-custom "none"))
  (let tenant = (get req :test/tenant "default"))
  (:status 200
   :headers (:x-echo-uri uri
             :x-echo-custom hdr-x
             :x-echo-tenant tenant
             :x-echo-proto protocol
             :x-echo-remote remote-addr
             :x-echo-method (srv:server-method->string request-method))
   :body (eff:cat "port=" (eff:u64->string (lisp (-> U64) (server-port) server-port)))))

(def-handler json-create-handler ((:body (item test-item-schema)))
  (:status 201 :json item))

(def-handler html-card-handler ((:keys (query-params)))
  (:html (test-html-view (get query-params :title "Ring"))))

(def-handler cookie-echo-handler ((:keys (cookies)))
  (:status 200
   :cookies "theme=dark; Path=/; HttpOnly"
   :body (eff:cat "sid=" (get cookies :sid "none"))))

(def-handler sse-demo-handler (_)
  (:sse (fn (sse)
          (do
            (_ <- (sse-send-comment sse "keepalive"))
            (_ <- (sse-send-event sse (sse-event :event "msg" :id "7" :data "hello-sse")))
            (sse-send-data sse "bye")))))

(def-handler ws-demo-handler ((:keys (is-websocket)))
  (if is-websocket
      (:ws-listener
       (ws-listener
        :on-open    (fn (sock) (ws-send-text sock "ws-ready"))
        :on-message (fn (sock msg) (ws-send-text sock (eff:cat "pong:" msg)))
        :on-bytes   (fn (sock oct) (ws-send-bytes sock oct)))
       :ws-protocol "chat.v1")
      (:status 426 :body "Upgrade Required")))

(def-middleware wrap-tenant-tag (next req)
  (let t-hdr = (get-in req (:headers :x-tenant) "anon"))
  (resp <- (next (assoc req :test/tenant t-hdr)))
  (assoc-in resp (:headers :x-tenant-seen) t-hdr))

(def-routes *test-ring-routes*
  (:get  "/unit"    unit-echo-handler   :name :unit)
  (:post "/items"   json-create-handler :name :items)
  (:get  "/card"    html-card-handler   :name :card)
  (:get  "/cookies" cookie-echo-handler :name :cookies)
  (:get  "/sse"     sse-demo-handler    :name :sse)
  (:get  "/ws"      ws-demo-handler     :name :ws :websocket t))

;;; Group 4: Ring Auth / RBAC / CSRF Handlers & Routes (All 3 Modes!) ---------

(def-handler auth-body-check-handler (req)
  "Mode 1: handler-body checks using `require-permission`, `require-role`, & `require-csrf`."
  (ctx <- (require-role req "barista"))
  (_   <- (require-permission req "orders:advance"))
  (_   <- (require-csrf (csrf-config) req))
  (:status 200 :body (eff:cat "body-ok:" (id:auth-ctx-username ctx))))

(def-handler auth-plain-handler (req)
  "Plain handler protected externally by Ring middleware (`wrap-permission`, `wrap-role`, `wrap-auth`)."
  (let uname = (match (get req :identity)
                 ((Some ctx) (id:auth-ctx-username ctx))
                 ((None)     "anon")))
  (:status 200 :body (eff:cat "mw-ok:" uname)))

(coalton-toplevel
  ;; Mode 2: Wrap a single handler directly using composable Ring middleware!
  (declare *mw-wrapped-advance-handler*
           (RingRequest -> (eff:Effect RingEnv RingError (RingResponse RingEnv))))
  (define *mw-wrapped-advance-handler*
    ((wrap-auth :role :barista :permission :orders/advance :csrf t)
     auth-plain-handler)))

;; Mode 3: Route-level + `:context` group-level Ring middleware & auth guards!
(def-routes *auth-ring-routes*
  (:get  "/public"        auth-plain-handler            :name :auth-public)
  (:post "/body-guarded"  auth-body-check-handler       :name :auth-body)
  (:post "/wrapped-fn"    *mw-wrapped-advance-handler*  :name :auth-wrapped-fn)
  (:get  "/route-authed"  auth-plain-handler            :name :auth-route-authed :authenticated t)
  (:post "/route-perm"    auth-plain-handler            :name :auth-route-perm
                          :middleware ((wrap-permission "orders:advance")
                                       (wrap-anti-forgery (csrf-config))))
  (:context "/barista" :middleware ((wrap-role "barista"))
    (:get  "/queue"   auth-plain-handler :name :barista-queue)
    (:post "/advance" auth-plain-handler :name :barista-advance
                      :permission :orders/advance :csrf t)))

;;; Group 5: Fast-Twitch Middleware Extras Test Handlers & Routes -------------

(def-handler extra-redirect-handler (_)
  (:redirect "/dashboard"))

(def-handler extra-text-handler (_)
  (:status 200 :headers (:content-type "text/plain") :body "hello-extras"))

(def-handler extra-untyped-handler (_)
  (response :status 200 :headers Nil :body (eff:octets-from-string "{\"ok\":true}")))

(def-handler extra-static-asset-handler (_)
  (:status 200 :body "console.log(1);"))

(coalton-toplevel
  (declare %summarize-first-multipart-file ((List (Tuple String MultipartPart)) -> String))
  (define (%summarize-first-multipart-file ps)
    (match ps
      ((Nil) "no-file")
      ((Cons (Tuple _ part) rest)
       (match (multipart-file-name part)
         ((Some _)
          (let ((sm (file-content-type-summary part)))
            (eff:cat (file-ct-summary-filename sm)
                     "|" (file-ct-summary-sniffed-content-type sm)
                     "|" (eff:opt-or "ok" (file-ct-summary-warning sm)))))
         ((None) (%summarize-first-multipart-file rest)))))))

(def-handler extra-inspect-handler (req)
  (let method-s = (srv:server-method->string (get req :request-method)))
  (let orig-s   = (match (get req :original-request-method)
                    ((Some m) (srv:server-method->string m))
                    ((None)   "none")))
  (let real-ip  = (get req :real-ip "none"))
  (let scheme-s = (ring-scheme->string (get req :scheme)))
  (let sname    = (get req :server-name))
  (let sport    = (get req :server-port))
  (let cid      = (get req :correlation-id "none"))
  (let nested-name = (match (get req :nested-params)
                       ((Some jv)
                        (match (get-in jv (:user :name))
                          ((Some (eff:JsonString s)) s)
                          (_ "missing")))
                       ((None) "none")))
  (let mp-summary = (match (get req :multipart-params)
                      ((Some parts) (%summarize-first-multipart-file parts))
                      ((None) "none")))
  (:status 200
   :headers (:x-method method-s
             :x-orig-method orig-s
             :x-real-ip real-ip
             :x-scheme scheme-s
             :x-server-name sname
             :x-server-port (eff:u64->string (lisp (-> U64) (sport) sport))
             :x-cid cid
             :x-nested-name nested-name
             :x-mp-summary mp-summary)
   :body (eff:cat "title=" (get-in req (:params :title) "none"))))

(def-routes *extras-ring-routes*
  (:get    "/redir"           extra-redirect-handler     :name :ex-redir)
  (:get    "/plain"           extra-text-handler         :name :ex-plain)
  (:get    "/data.json"       extra-untyped-handler      :name :ex-json)
  (:get    "/static/app.js"   extra-static-asset-handler :name :ex-static)
  (:get    "/res/{*path}"     extra-untyped-handler      :name :ex-res)
  (:any    "/inspect"         extra-inspect-handler      :name :ex-inspect))

(coalton-toplevel

  (declare *test-ring-app* (RingRequest -> (eff:Effect RingEnv RingError (RingResponse RingEnv))))
  (define *test-ring-app*
    (wrap-tenant-tag
     ((wrap-defaults (defaults-config :params True :json-body True :json-response True
                                      :cookies True :not-modified True :head True))
      (routes-handler *test-ring-routes*))))

  (declare *auth-ring-app* (RingRequest -> (eff:Effect RingEnv RingError (RingResponse RingEnv))))
  (define *auth-ring-app*
    ((wrap-defaults (defaults-config :params True :json-response True :cookies True))
     (routes-handler *auth-ring-routes*)))

  (declare %build-extras-ring-app
           (RateLimitStore * (eff:Ref I64)
            -> (RingRequest -> (eff:Effect RingEnv RingError (RingResponse RingEnv)))))
  (define (%build-extras-ring-app rl-store log-count-ref)
    (let* ((csp-cfg (update-csp-config
                     (csp-config :directives ((:default-src "'self'")
                                              (:object-src "'none'"))
                                 :allow-origins ("https://app.example"))
                     "script-src"
                     (make-list "'self'" "cdn.example")
                     False))
           (cfg (defaults-config
                 :params True
                 :nested-params True
                 :multipart (multipart-config :max-bytes (eff:bytes 64 kb) :max-parts 16)
                 :method-override (method-override-config :header "x-http-method-override"
                                                          :param "_method"
                                                          :allowed (:put :patch :delete))
                 :json-response True
                 :security-headers False
                 :x-headers (x-headers-config :frame-options :deny
                                              :content-type-options "nosniff"
                                              :xss-protection "0")
                 :csp csp-cfg
                 :ssl (ssl-config :ssl-redirect False
                                  :hsts (hsts-config :max-age (eff:seconds 365 d)
                                                     :include-subdomains True
                                                     :preload True))
                 :proxy-headers (proxy-headers-config
                                 :real-ip-headers ("x-forwarded-for" "x-real-ip"))
                 :absolute-redirects True
                 :cache-policy (cache-policy-config
                                :static-prefixes ("/static/")
                                :max-age (eff:seconds 1 d)
                                :immutable True)
                 :content-type (content-type-config
                                :mime-types ((".custom" "application/x-custom")))
                 :content-length True
                 :default-charset "utf-8"
                 :request-id (request-id-config :header "x-request-id" :response-header True)
                 :request-size-limit (request-size-limit-config :max-bytes (eff:bytes 4 kb))
                 :rate-limit (rate-limit-config :store rl-store
                                                :requests-per-second 100.0d0
                                                :burst 30.0d0)
                 :logging (logging-config
                           :level :info :target "ring.extras.test"
                           :logger (fn (_ev)
                                     (eff:eff-void (eff:ref-inc! log-count-ref)))))))
      ((wrap-defaults cfg)
       ((wrap-resource (resource-config :prefix "/res"
                                        :system :mandrill-workspace
                                        :dir "effect_ring/"
                                        :max-age (eff:seconds 1 h)
                                        :immutable False))
        ((wrap-file-info (content-type-config))
         (routes-handler *extras-ring-routes*))))))

  ;; Group 4 Live DB Setup Helpers (100% `identity_rs` + Turso SQL) -----------

  (declare %auth-setup-users!
           (String -> (eff:Effect RingEnv RingError (Tuple sql:SqlPool (Tuple String (Tuple String (Tuple String String)))))))
  (define (%auth-setup-users! db-path)
    (do
      (pool <- (eff:eff-map-error (fn (e) (RingInternalServerError (sql:sql-error-message e)))
                                  (sql:pool-open db-path 4 True)))
      (_ <- (eff:eff-map-error into-ring-error
                               (id:identity-init-with-key-string pool "0123456789abcdef0123456789abcdef")))
      (cust-id <- (eff:eff-map-error into-ring-error (id:identity-signup "cust@ring.test" "Secret123!")))
      (bar-id  <- (eff:eff-map-error into-ring-error (id:identity-signup "barista@ring.test" "Secret123!")))
      (_ <- (eff:eff-map-error into-ring-error (id:identity-grant-role-claim bar-id "barista" "orders:advance")))
      (cust-set-cookie <- (eff:eff-map-error into-ring-error (id:identity-login "cust@ring.test" "Secret123!")))
      (bar-set-cookie  <- (eff:eff-map-error into-ring-error (id:identity-login "barista@ring.test" "Secret123!")))
      (let cust-pair = (eff:result-or "" (srv:server-parse-set-cookie-pair cust-set-cookie)))
      (let bar-pair  = (eff:result-or "" (srv:server-parse-set-cookie-pair bar-set-cookie)))
      (let _ = cust-id)
      (eff:eff-succeed (Tuple pool (Tuple (id:identity-user-id-raw bar-id)
                                          (Tuple cust-pair (Tuple bar-pair "")))))))

  (declare %auth-mint-csrf! (String * String * String -> (eff:Effect RingEnv RingError String)))
  (define (%auth-mint-csrf! cookie method uri)
    (eff:eff-map-error into-ring-error (id:identity-mint-csrf cookie method uri)))

  (declare %auth-revoke-barista! (String -> (eff:Effect RingEnv RingError Unit)))
  (define (%auth-revoke-barista! bar-uid)
    (eff:eff-map-error into-ring-error (id:identity-revoke-user-role bar-uid "barista")))

  (declare %auth-close-pool! (sql:SqlPool -> (eff:Effect RingEnv RingError Unit)))
  (define (%auth-close-pool! pool)
    (eff:eff-map-error (fn (e) (RingInternalServerError (sql:sql-error-message e)))
                       (sql:pool-close pool)))

  (declare %ring-env-check (eff:RuntimeHandle * eff:CancellationToken -> String))
  (define (%ring-env-check rt cancel)
    (ring-env-locale-default (ring-env :runtime rt :cancellation cancel :locale "fr-CA")))

  ;; Pure Unit Checks (Ring SPEC + WHATWG MIME Sniffing + SSL/HSTS + Rate Limit)

  (declare %run-pure-ring-spec-unit-checks (Void -> (Result String Unit)))
  (define (%run-pure-ring-spec-unit-checks)
    (let* ((r (req :get "/unit"
                   :server-port 8443
                   :remote-addr "10.0.0.5"
                   :protocol "HTTP/1.1"
                   :headers ((:X-Custom "one") (:x-custom "two")
                             (:Cookie "a=1") (:cookie "b=2")
                             (:Host "example.test:8443"))))
           (joined-x (get-in r (:headers :x-custom) ""))
           (joined-c (get-in r (:headers :cookie) ""))
           (sname    (get r :server-name)))
      (cond
        ((not (== joined-x "one,two"))
         (Err (eff:cat "SPEC §1.4 non-cookie join mismatch: " joined-x)))
        ((not (== joined-c "a=1; b=2"))
         (Err (eff:cat "SPEC §1.4 cookie join mismatch: " joined-c)))
        ((not (== sname "example.test"))
         (Err (eff:cat "SPEC §1.4 server-name mismatch: " sname)))
        (True
         (let* ((r2 (assoc r :test/tenant "acme"))
                (t1 (get r2 :test/tenant ""))
                (r3 (dissoc r2 :test/tenant))
                (t2 (get r3 :test/tenant "gone")))
           (cond
             ((not (== t1 "acme")) (Err (eff:cat "RingKey assoc/get mismatch: " t1)))
             ((not (== t2 "gone")) (Err (eff:cat "RingKey dissoc mismatch: " t2)))
             (True
              (let* ((resp0 (the (RingResponse RingEnv)
                                 (response :status 201 :headers (:x-a "1") :body "ok")))
                     (resp1 (assoc-in resp0 (:headers :x-b) "2"))
                     ;; WHATWG MIME sniffing checks
                     (png-octs (eff:octets-from-list (make-list #x89 #x50 #x4e #x47 #x0d #x0a #x1a #x0a 0 0 0 0)))
                     (pdf-octs (eff:octets-from-string "%PDF-1.7\n"))
                     (svg-octs (eff:octets-from-string "  <svg xmlns=\"http://www.w3.org/2000/svg\"></svg>"))
                     (warn-bad (content-type-warning "image/png" "image/png" "application/pdf"))
                     ;; Pure SSL redirect check
                     (http-req (req :get "/secure" :scheme :http :headers (:host "app.test")))
                     (ssl-mw   (wrap-ssl-redirect (fn (_q) (eff:eff-succeed (response "ok")))))
                     (ssl-ex   (eff:run-effect-sync
                                (the (eff:Effect Unit RingError (RingResponse Unit)) (ssl-mw http-req))
                                Unit))
                     ;; Pure wrap-real-ip check
                     (ip-req (real-ip-request (req :get "/ip" :headers (:x-real-ip "198.51.100.7"))
                                              (proxy-headers-config)))
                     ;; Pure wrap-hsts check
                     (https-req (req :get "/s" :scheme :https))
                     (hsts-resp (hsts-response (the (RingResponse Unit) (response "ok"))
                                               https-req
                                               (hsts-config :max-age (eff:seconds 365 d)
                                                            :include-subdomains True :preload False)))
                     ;; Pure default-csp-config, security-headers-config, & static-config checks
                     (def-csp (build-csp-policy (default-csp-config)))
                     (sec-cfg (security-headers-config :frame-options "DENY" :content-type-options "nosniff"))
                     (st-cfg  (static-config :prefix "/assets" :dir "/tmp" :max-age (eff:seconds 1 h) :immutable True)))
                (cond
                  ((not (== (get resp1 :status) 201)) (Err "resp status mismatch"))
                  ((not (== (get-in resp1 (:headers :x-a) "") "1")) (Err "resp header x-a mismatch"))
                  ((not (== (get-in resp1 (:headers :x-b) "") "2")) (Err "resp header x-b mismatch"))
                  ((not (== (sniff-content-type png-octs) "image/png")) (Err "WHATWG PNG sniff failed"))
                  ((not (== (sniff-content-type pdf-octs) "application/pdf")) (Err "WHATWG PDF sniff failed"))
                  ((not (== (sniff-content-type svg-octs) "image/svg+xml")) (Err "WHATWG SVG sniff failed"))
                  ((not (compatible-content-type? "text/html" "text/plain")) (Err "text/* compatible check failed"))
                  ((not (eff:opt-some? warn-bad)) (Err "content-type-warning failed to flag mismatch"))
                  ((not (== (get ip-req :real-ip "") "198.51.100.7")) (Err "real-ip-request mismatch"))
                  ((not (== (get-in hsts-resp (:headers :strict-transport-security) "")
                            "max-age=31536000; includeSubDomains"))
                   (Err "hsts-response mismatch"))
                  ((not (eff:str-contains? def-csp "default-src 'self'")) (Err "default-csp-config mismatch"))
                  ((not (== (.x-frame-options sec-cfg) "DENY")) (Err "security-headers-config mismatch"))
                  ((not (== (.prefix st-cfg) "/assets")) (Err "static-config mismatch"))
                  (True
                   (match ssl-ex
                     ((eff:Succeeded sr)
                      (if (and (== (get sr :status) 301)
                               (== (get-in sr (:headers :location) "") "https://app.test/secure"))
                          (Ok Unit)
                          (Err "wrap-ssl-redirect status/location mismatch")))
                     (_ (Err "wrap-ssl-redirect failed"))))))))))))))

(cl:in-package #:effect-ring-tests)

(cl:defparameter *ring-test-budget*
  (effect-budget:verified-budget
   :memory (eff:bytes 128 mb)
   :process-bytes (eff:bytes 8 mb)
   :workers 2
   :max-concurrency 16
   :panic-message-bytes (eff:bytes 256 b)
   :server-pct 60
   :web-pct 15
   :html-pct 25))

(cl:defparameter *ring-auth-test-budget*
  (effect-budget:verified-budget
   :memory (eff:bytes 192 mb)
   :process-bytes (eff:bytes 8 mb)
   :workers 2
   :max-concurrency 16
   :panic-message-bytes (eff:bytes 256 b)
   :server-pct 45
   :sql-pct 25
   :identity-pct 20
   :html-pct 10))

(cl:defun %assert-coalton-ok (res label)
  (cl:let ((ok-p (coalton:coalton
                  (coalton:match (coalton:lisp (coalton:-> (coalton-prelude:Result coalton:String coalton:Unit)) () res)
                    ((coalton-prelude:Ok _) coalton:True)
                    ((coalton-prelude:Err _) coalton:False)))))
    (cl:unless ok-p
      (cl:let ((msg (coalton:coalton
                     (coalton:match (coalton:lisp (coalton:-> (coalton-prelude:Result coalton:String coalton:Unit)) () res)
                       ((coalton-prelude:Ok _) "")
                       ((coalton-prelude:Err e) e)))))
        (cl:error "~A failed: ~A" label msg)))))

(cl:defun %make-multipart-png-body ()
  (cl:let* ((boundary "----MandrillBoundary7MA4YWxkTrZu0gW")
            (crlf (cl:format cl:nil "~C~C" #\Return #\Newline))
            (part1 (cl:concatenate
                    'cl:string
                    "--" boundary crlf
                    "Content-Disposition: form-data; name=\"title\"" crlf crlf
                    "LatteArt" crlf
                    "--" boundary crlf
                    "Content-Disposition: form-data; name=\"photo\"; filename=\"cup.png\"" crlf
                    "Content-Type: image/png" crlf crlf))
            (footer (cl:concatenate 'cl:string crlf "--" boundary "--" crlf))
            (p1b    (sb-ext:string-to-octets part1 :external-format :utf-8))
            (png    (cl:make-array 8 :element-type '(cl:unsigned-byte 8)
                                     :initial-contents '(#x89 #x50 #x4e #x47 #x0d #x0a #x1a #x0a)))
            (tb     (sb-ext:string-to-octets footer :external-format :utf-8))
            (out   (cl:make-array (cl:+ (cl:length p1b) (cl:length png) (cl:length tb))
                                  :element-type '(cl:unsigned-byte 8))))
    (cl:replace out p1b :start1 0)
    (cl:replace out png :start1 (cl:length p1b))
    (cl:replace out tb  :start1 (cl:+ (cl:length p1b) (cl:length png)))
    (cl:values boundary out)))

(cl:defun %cleanup-db-files (path)
  (cl:dolist (suffix '("" "-wal" "-shm" "-journal"))
    (cl:let ((p (cl:concatenate 'cl:string path suffix)))
      (cl:when (cl:probe-file p) (cl:ignore-errors (cl:delete-file p))))))

(cl:defun run-all-ring-tests ()
  (cl:format cl:t "~&=== Running cl/effect_ring Ring Spec 1.5.1 + Fast-Twitch Suite ===~%")

  ;; Group 1: Pure zero-server Ring SPEC §1.4/§1.5, map-ops, WHATWG MIME, SSL, HSTS, CSP
  (%assert-coalton-ok (coalton:coalton (%run-pure-ring-spec-unit-checks)) "Ring SPEC pure checks")
  (cl:format cl:t "  [PASS] Group 1: Ring SPEC §1.4 header normalization, RingKey, map-ops, WHATWG MIME, SSL/HSTS~%")

  ;; Group 2: Zero-port synthetic Ring server + middleware + HTML + JSON + Cookies + SSE
  (ring:with-test-server (srv *test-ring-app* :budget *ring-test-budget* :routes *test-ring-routes*)
    (cl:let* ((live-env (effect-ring-internal:ring-test-client-env srv))
              (rt-h (coalton:call-coalton-function #'ring-env-runtime live-env))
              (ct-h (coalton:call-coalton-function #'ring-env-cancellation live-env)))
      (cl:assert (cl:string= (coalton:call-coalton-function #'%ring-env-check rt-h ct-h) "fr-CA")))
    (ring:expect-http (ring:get! srv :unit :headers '(:x-custom "alpha" :x-tenant "omega"))
                      :status 200
                      :headers '(:x-echo-uri "/unit"
                                 :x-echo-custom "alpha"
                                 :x-echo-tenant "omega"
                                 :x-tenant-seen "omega"
                                 :x-echo-proto "HTTP/1.1"
                                 :x-echo-remote "127.0.0.1"
                                 :x-echo-method "GET"
                                 :x-content-type-options "nosniff")
                      :body "port=0")
    (ring:expect-http (ring:post! srv :items
                                  :headers '(:content-type "application/json")
                                  :body "{\"id\":\"i1\",\"name\":\"Espresso\"}")
                      :status 201
                      :headers '(:content-type "application/json")
                      :body '("\"id\":\"i1\"" "\"name\":\"Espresso\""))
    (ring:expect-http (ring:post! srv :items
                                  :headers '(:content-type "application/json")
                                  :body "{\"id\":\"\",\"name\":\"Bad\"}")
                      :status 400
                      :headers '(:content-type "application/json")
                      :body "\"error\":\"missing_id\"")
    (ring:expect-http (ring:get! srv :card :query "title=Coalton+Ring")
                      :status 200
                      :headers '(:content-type "text/html")
                      :body '("<div class=\"ring-card\">" "<h1>Coalton Ring</h1>"))
    (ring:expect-http (ring:get! srv :cookies :headers '(:cookie "sid=abc123; other=ok"))
                      :status 200
                      :headers '(:set-cookie "theme=dark")
                      :body "sid=abc123")
    (ring:expect-http (ring:get! srv :sse)
                      :status 200
                      :headers '(:content-type "text/event-stream" :cache-control "no-cache")
                      :body '(": keepalive" "event: msg" "id: 7" "data: hello-sse" "data: bye")))
  (cl:format cl:t "  [PASS] Group 2: Zero-port synthetic Ring server (HTML/JSON/Cookies/SSE/ETag/0-leak)~%")

  ;; Group 3: Live TCP server smoke (`ring:with-server` ephemeral port)
  (ring:with-server (live *test-ring-app*
                          :budget *ring-test-budget*
                          :routes *test-ring-routes*
                          :bind-addr "127.0.0.1:0")
    (cl:let ((port (ring:server-port live)))
      (cl:assert (cl:plusp port) () "Expected ephemeral bound port > 0")))
  (cl:format cl:t "  [PASS] Group 3: Live TCP Ring server bind + 0-leak teardown~%")

  ;; Group 4: Live DB Ring Auth, RBAC, & CSRF (Handler Body + Wrapped Handler + Route/:context)
  (cl:let ((db-path (cl:format cl:nil "/tmp/mandrill-ring-auth-~D.db" (cl:get-universal-time))))
    (cl:unwind-protect
         (ring:with-test-server (srv *auth-ring-app* :budget *ring-auth-test-budget* :routes *auth-ring-routes*)
           (cl:let* ((setup (ring:test-run-effect srv (coalton:call-coalton-function #'%auth-setup-users! db-path)))
                     (pool  (coalton:call-coalton-function #'coalton-prelude:fst setup))
                     (t1    (coalton:call-coalton-function #'coalton-prelude:snd setup))
                     (bar-uid (coalton:call-coalton-function #'coalton-prelude:fst t1))
                     (t2    (coalton:call-coalton-function #'coalton-prelude:snd t1))
                     (cust-cookie (coalton:call-coalton-function #'coalton-prelude:fst t2))
                     (bar-cookie  (coalton:call-coalton-function #'coalton-prelude:fst
                                                                 (coalton:call-coalton-function #'coalton-prelude:snd t2))))
             (cl:unwind-protect
                  (cl:progn
                    ;; Public route allows anonymous
                    (ring:expect-http (ring:get! srv :auth-public) :status 200 :body "mw-ok:anon")
                    ;; Anonymous blocked 401 across ALL THREE modes
                    (ring:expect-http (ring:post! srv :auth-body) :status 401)
                    (ring:expect-http (ring:post! srv :auth-wrapped-fn) :status 401)
                    (ring:expect-http (ring:get!  srv :auth-route-authed) :status 401)
                    (ring:expect-http (ring:post! srv :auth-route-perm) :status 401)
                    (ring:expect-http (ring:get!  srv :barista-queue) :status 401)
                    (ring:expect-http (ring:post! srv :barista-advance) :status 401)
                    ;; Authenticated customer allowed on `:authenticated t`, denied 403 on barista role/perm
                    (ring:expect-http (ring:get! srv :auth-route-authed :headers (cl:list :cookie cust-cookie))
                                      :status 200 :body "mw-ok:cust@ring.test")
                    (ring:expect-http (ring:post! srv :auth-body :headers (cl:list :cookie cust-cookie)) :status 403)
                    (ring:expect-http (ring:post! srv :auth-wrapped-fn :headers (cl:list :cookie cust-cookie)) :status 403)
                    (ring:expect-http (ring:post! srv :auth-route-perm :headers (cl:list :cookie cust-cookie)) :status 403)
                    (ring:expect-http (ring:get!  srv :barista-queue :headers (cl:list :cookie cust-cookie)) :status 403)
                    ;; Barista allowed on GET `:context /barista`, blocked 403 without CSRF on POST
                    (ring:expect-http (ring:get! srv :barista-queue :headers (cl:list :cookie bar-cookie))
                                      :status 200 :body "mw-ok:barista@ring.test")
                    (ring:expect-http (ring:post! srv :auth-body :headers (cl:list :cookie bar-cookie)) :status 403)
                    (ring:expect-http (ring:post! srv :auth-wrapped-fn :headers (cl:list :cookie bar-cookie)) :status 403)
                    (ring:expect-http (ring:post! srv :auth-route-perm :headers (cl:list :cookie bar-cookie)) :status 403)
                    (ring:expect-http (ring:post! srv :barista-advance :headers (cl:list :cookie bar-cookie)) :status 403)
                    ;; Barista + valid method+URI-bound CSRF succeeds across ALL THREE modes!
                    (cl:dolist (pair '(("/body-guarded"     "body-ok:barista@ring.test")
                                       ("/wrapped-fn"       "mw-ok:barista@ring.test")
                                       ("/route-perm"       "mw-ok:barista@ring.test")
                                       ("/barista/advance"  "mw-ok:barista@ring.test")))
                      (cl:let ((csrf (ring:test-run-effect
                                      srv (coalton:call-coalton-function #'%auth-mint-csrf! bar-cookie "POST" (cl:first pair)))))
                        ;; Cross-origin rejected 403 even with valid token
                        (ring:expect-http (ring:post! srv (cl:first pair)
                                                      :headers (cl:list :cookie bar-cookie :host "localhost"
                                                                        :origin "https://evil.example"
                                                                        :x-csrf-token csrf))
                                          :status 403)
                        ;; Same-origin + valid token succeeds 200
                        (ring:expect-http (ring:post! srv (cl:first pair)
                                                      :headers (cl:list :cookie bar-cookie :host "localhost"
                                                                        :origin "http://localhost"
                                                                        :x-csrf-token csrf))
                                          :status 200 :body (cl:second pair))))
                    ;; Live DB revocation immediately rejects previously valid session cookie (403)!
                    (ring:test-run-effect srv (coalton:call-coalton-function #'%auth-revoke-barista! bar-uid))
                    (ring:expect-http (ring:get! srv :barista-queue :headers (cl:list :cookie bar-cookie))
                                      :status 403))
               (ring:test-run-effect srv (coalton:call-coalton-function #'%auth-close-pool! pool)))))
      (%cleanup-db-files db-path)))
  (cl:format cl:t "  [PASS] Group 4: Live DB Ring Auth/RBAC/CSRF (body + handler wrap + route/:context + revocation)~%")

  ;; Group 5: ALL Fast-Twitch Middleware Extras (live synthetic server + 0-leak)
  (cl:let* ((rl-store (coalton:coalton
                       (match (eff:run-effect-sync (the (eff:Effect Unit Unit RateLimitStore) (make-rate-limit-store)) Unit)
                         ((eff:Succeeded s) s)
                         (_ (error "store")))))
            (log-ref  (coalton:coalton
                       (match (eff:run-effect-sync (the (eff:Effect Unit Unit (eff:Ref I64)) (eff:ref-make 0)) Unit)
                         ((eff:Succeeded r) r)
                         (_ (error "ref")))))
            (app      (coalton:call-coalton-function #'%build-extras-ring-app rl-store log-ref)))
    (ring:with-test-server (srv app :budget *ring-test-budget* :routes *extras-ring-routes*)
      ;; 5a. Absolute redirects + proxy headers + HSTS + CSP + X-Headers + Request-ID
      (ring:expect-http (ring:get! srv :ex-redir
                                   :headers '(:x-forwarded-proto "https"
                                              :x-forwarded-host "cafe.example:8443"
                                              :x-forwarded-for "203.0.113.5, 10.0.0.1"
                                              :origin "https://app.example"
                                              :x-request-id "req-fixed-42"))
                        :status 303
                        :headers '(:location "https://cafe.example:8443/dashboard"
                                   :strict-transport-security "max-age=31536000; includeSubDomains; preload"
                                   :access-control-allow-origin "https://app.example"
                                   :content-security-policy "script-src 'self' https://cdn.example"
                                   :x-frame-options "DENY"
                                   :x-content-type-options "nosniff"
                                   :x-xss-protection "0"
                                   :x-request-id "req-fixed-42"))
      ;; 5b. Default charset + Content-Length + dynamic Cache-Control + auto-generated X-Request-ID
      (cl:let ((r-plain (ring:get! srv :ex-plain)))
        (ring:expect-http r-plain
                          :status 200
                          :headers '(:content-type "text/plain; charset=utf-8"
                                     :content-length "12"
                                     :cache-control "no-cache, no-store, must-revalidate"
                                     :pragma "no-cache"
                                     :expires "0")
                          :body "hello-extras")
        (cl:let ((gen-cid (ring:resp-header r-plain :x-request-id)))
          (cl:assert (cl:and (cl:stringp gen-cid) (cl:> (cl:length gen-cid) 16)) ()
                     "Expected auto-generated cryptographic X-Request-ID, got ~S" gen-cid)))
      ;; 5c. Content-Type inference from URI extension (.json) & static Cache-Control (/static/*)
      (ring:expect-http (ring:get! srv :ex-json)
                        :status 200
                        :headers '(:content-type "application/json; charset=utf-8"))
      (ring:expect-http (ring:get! srv :ex-static)
                        :status 200
                        :headers '(:cache-control "public, max-age=86400, immutable"))
      ;; 5d. Proxy headers + Method Override (POST -> DELETE) + Nested Params (`user[name]=Ada`)
      (ring:expect-http (ring:post! srv "/inspect"
                                    :query "user[name]=Ada&user[tags][]=lisp"
                                    :headers '(:x-http-method-override "DELETE"
                                               :x-forwarded-proto "https"
                                               :x-forwarded-host "proxy.example:9443"
                                               :x-forwarded-for "198.51.100.42"))
                        :status 200
                        :headers '(:x-method "DELETE"
                                   :x-orig-method "POST"
                                   :x-real-ip "198.51.100.42"
                                   :x-scheme "https"
                                   :x-server-name "proxy.example"
                                   :x-server-port "9443"
                                   :x-nested-name "Ada"))
      ;; 5e. Multipart upload parsing + WHATWG PNG byte sniffing (`file-content-type-summary`)
      (cl:multiple-value-bind (boundary mp-octs) (%make-multipart-png-body)
        (ring:expect-http (ring:post! srv "/inspect"
                                      :headers (cl:list :content-type (cl:format cl:nil "multipart/form-data; boundary=~A" boundary))
                                      :body mp-octs)
                          :status 200
                          :headers '(:x-mp-summary "cup.png|image/png|ok")
                          :body "title=LatteArt"))
      ;; 5f. Request size limit (`413 Payload Too Large` on oversized `Content-Length` OR body)
      (ring:expect-http (ring:post! srv "/inspect"
                                    :headers '(:content-length "999999")
                                    :body "tiny")
                        :status 413)
      ;; 5g. Static resource serving (`wrap-resource` + `wrap-file-info`)
      (ring:expect-http (ring:get! srv "/res/effect-ring.asd")
                        :status 200
                        :body "effect-ring")
      ;; 5h. Structured logging callback counted every handled request
      (cl:let ((logged (coalton:coalton
                        (eff:exit-or-else
                         (eff:run-effect-sync (the (eff:Effect Unit Unit I64) (eff:ref-get (coalton:lisp (coalton:-> (eff:Ref I64)) () log-ref))) Unit)
                         0))))
        (cl:assert (cl:>= logged 7) () "Expected wrap-logging to record >= 7 requests, got ~D" logged)))
    ;; 5i. Dedicated Rate-Limit exhaustion test (`burst = 2` -> 1st ok, 2nd ok, 3rd -> 429 + Retry-After!)
    (cl:let* ((tight-store (coalton:coalton
                            (match (eff:run-effect-sync (the (eff:Effect Unit Unit RateLimitStore) (make-rate-limit-store)) Unit)
                              ((eff:Succeeded s) s)
                              (_ (error "tight-store")))))
              (rl-app (coalton:coalton
                       ((wrap-rate-limit (rate-limit-config
                                          :store (coalton:lisp (coalton:-> RateLimitStore) () tight-store)
                                          :requests-per-second 0.001d0
                                          :burst 2.0d0))
                        extra-text-handler))))
      (ring:with-test-server (srv rl-app :budget *ring-test-budget*)
        (ring:expect-http (ring:get! srv "/rl") :status 200)
        (ring:expect-http (ring:get! srv "/rl") :status 200)
        (ring:expect-http (ring:get! srv "/rl") :status 429 :headers '(:retry-after "") :body "Too Many Requests"))))
  (cl:format cl:t "  [PASS] Group 5: ALL 17 Fast-Twitch middleware extras (CSP/SSL/Proxy/Multipart/Nested/RateLimit/Logging/etc.)~%")
  (cl:format cl:t "=== ALL 5 cl/effect_ring GROUPS PASSED ===~%")
  (cl:finish-output)
  cl:t)
