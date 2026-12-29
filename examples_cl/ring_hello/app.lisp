;;;; examples_cl/ring_hello/app.lisp
;;;;
;;;; Standalone pure Ring Spec 1.5.1 + Fast-Twitch application (ZERO MER dependency!):
;;;; demonstrates bare keywordized Ring response maps, Ring destructuring,
;;;; universal `get`/`get-in`/`assoc-in`, transparent `Effect`/`Result` lifting,
;;;; typed `@ui-sdk/web` HTML, Malli JSON schema + regional `JsonWriter`,
;;;; Ring & Fast-Twitch middleware extras (`wrap-request-id`, `wrap-x-headers`,
;;;; `wrap-content-length`, `wrap-default-charset`, `wrap-method-override`,
;;;; `wrap-nested-params`, `wrap-request-size-limit`, `wrap-cache-policy`,
;;;; `def-routes` `:context` & `:middleware`), SSE, and Ring SPEC §3 WebSockets.

(ring:def-ring-package #:ring-hello
  (:export #:ring-hello-budget #:ring-hello-telemetry #:*ring-hello-app* #:*ring-hello-routes*))

(cl:in-package #:ring-hello)

;;; 1. Verified Whole-Program Regional Budget (Zero Magic Budgets) ------------

(cl:defun ring-hello-budget ()
  "Return the compile-time Rust-verified whole-program regional budget."
  (effect-budget:verified-budget
   :memory (eff:bytes 128 mb)
   :process-bytes (eff:bytes 8 mb)
   :workers 2
   :max-concurrency 16
   :panic-message-bytes (eff:bytes 256 b)
   :server-pct 64
   :html-pct 20
   :otel-pct 8
   :tracing-pct 8))

(cl:defun ring-hello-telemetry ()
  "Return declarative telemetry spec validated by ACL2 Domain 14 on startup (quiet SRE defaults)."
  '(:service-name "ring-hello"
    :log-filter "warn,ring_hello=info"
    :console-output t
    :exporter :ring-only
    :trace-event-ring nil))

;;; 2. Typed Domain Records & Malli Request Schema ----------------------------

(eff:def-record EchoInput (:json cl:nil :sql cl:nil :html cl:nil)
  (:message :string)
  (:repeat  :i64))

(eff:def-schema echo-input-schema
  (:map EchoInput
    (:message (:string :trim cl:t :min 1 :max 200 :error "missing_message"))
    (:repeat  (:i64 :default 1 :min 1 :max 5 :error "invalid_repeat"))))

(eff:def-record EchoReply (:json cl:t :sql cl:nil :html cl:nil)
  (:echo   :string)
  (:count  :i64)
  (:method :string))

(eff:def-record HealthPayload (:json cl:t :sql cl:nil :html cl:nil)
  (:ok     :bool)
  (:server :string)
  (:port   :u16))

;;; 3. Typed HTML View (`effect_html`) ----------------------------------------

(html:def-html home-page ((greet-href :string) (sse-href :string))
  (:html :lang :en
    (:head (:meta :charset :utf-8) (:title "Ring Hello — Mandrill Native"))
    (:body
      (:main
        (:h1 "Hello from pure Ring Spec 1.5.1 on SBCL + Coalton!")
        (:p "Zero MER dependency — built directly on cl/effect_ring and Rust Effect<A, E, R>.")
        (:ul
          (:li (:a :href greet-href "Greet World"))
          (:li (:a :href sse-href "Live SSE Stream")))))))

;;; 4. Pure Ring Handlers (Bare Keywordized Response Maps + Destructuring) ----

(def-handler home-handler ((:keys (uri)))
  (greet-href <- (reverse-path "greet" (make-list (Tuple "who" "world")) Nil))
  (sse-href   <- (reverse-path "events" Nil Nil))
  (:status 200
   :headers (:x-ring-uri uri)
   :html (home-page greet-href sse-href)))

(def-handler greet-handler ((:keys (path-params query-params)))
  (let who = (get path-params :who "world"))
  (let salutation = (get query-params :greeting "Hello"))
  (with-span "ring_hello::greet" :kind :server
    (log! :info "greet requested for " who)
    (metric! :count :ring_hello_greets_total)
    (:status 200
     :headers (:content-type "text/plain")
     :body (eff:cat salutation ", " who "!"))))

(def-handler echo-handler ((:keys (request-method) :body (inp echo-input-schema)))
  (:status 201
   :json (EchoReply (.message inp) (.repeat inp) (srv:server-method->string request-method))))

(def-handler health-handler ((:keys (server-port)))
  (:status 200
   :json (HealthPayload True "effect-ring" server-port)))

(def-handler api-profile-handler (req)
  "Demonstrates Fast-Twitch `wrap-nested-params`, `wrap-method-override`, and `wrap-request-id`."
  (let nested-name = (match (get req :nested-params)
                       ((Some jv)
                        (match (get-in jv (:user :name))
                          ((Some (eff:JsonString s)) s)
                          (_ "guest")))
                       ((None) "guest")))
  (let cid = (get req :correlation-id "none"))
  (:status 200
   :headers (:x-profile-cid cid
             :x-effective-method (srv:server-method->string (get req :request-method)))
   :body (eff:cat "profile:" nested-name)))

(def-handler events-handler (_)
  (:sse (fn (sse)
          (do
            (sse-send-event sse (sse-event :event "ready" :id "1" :data "ring-sse-online"))
            (sse-send-data sse "done")))))

(def-handler ws-echo-handler ((:keys (is-websocket)))
  (if is-websocket
      (:ws-listener
       (ws-listener
        :on-open    (fn (sock) (ws-send-text sock "connected:ring-hello"))
        :on-message (fn (sock msg) (ws-send-text sock (eff:cat "echo:" msg)))
        :on-bytes   (fn (sock oct) (ws-send-bytes sock oct))))
      (:status 426 :body "WebSocket Upgrade Required")))

;;; 5. Declarative Data Routes, Scoped `:context`, & Fast-Twitch Middleware ---

(def-middleware wrap-powered-by (next req)
  (resp <- (next req))
  (assoc-in resp (:headers :x-powered-by) "mandrill-effect-ring"))

(def-middleware wrap-api-scope-tag (next req)
  (resp <- (next req))
  (assoc-in resp (:headers :x-api-scope) "v1"))

(def-routes *ring-hello-routes*
  (:get  "/"            home-handler    :name :home)
  (:get  "/hello/{who}" greet-handler   :name :greet)
  (:post "/echo"        echo-handler    :name :echo)
  (:get  "/health"      health-handler  :name :health)
  (:get  "/events"      events-handler  :name :events)
  (:get  "/ws/echo"     ws-echo-handler :name :ws-echo :websocket t)
  (:context "/api" :middleware (wrap-api-scope-tag)
    (:any "/profile" api-profile-handler :name :api-profile)))

(eff:def-const *ring-hello-app*
  (RingRequest -> (eff:Effect RingEnv RingError (RingResponse RingEnv)))
  (wrap-powered-by
   ((wrap-defaults
     (defaults-config
      :params True
      :nested-params True
      :method-override (method-override-config :header "x-http-method-override"
                                               :param "_method"
                                               :allowed (:put :patch :delete))
      :json-body True
      :json-response True
      :security-headers False
      :x-headers (x-headers-config :frame-options :deny
                                   :content-type-options "nosniff"
                                   :xss-protection "0")
      :cache-policy (cache-policy-config :static-prefixes ("/static/")
                                         :max-age (eff:seconds 1 d)
                                         :immutable True)
      :content-length True
      :default-charset "utf-8"
      :request-id (request-id-config :header "x-request-id" :response-header True)
      :request-size-limit (request-size-limit-config :max-bytes (eff:bytes 64 kb))
      :logging (logging-config :level :info :target "ring_hello")
      :not-modified True
      :head True))
    (routes-handler *ring-hello-routes*))))
