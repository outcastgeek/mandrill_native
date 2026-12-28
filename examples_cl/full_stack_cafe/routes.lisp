;;;; examples_cl/full_stack_cafe/routes.lisp
;;;;
;;;; ONE Single-Source-of-Truth Pyramid Configurator (`*cafe-app*`):
;;;; - Declarative `:i18n` (`:route-param :lang` auto-wires `{lang}` validation & `:pregenerator`)
;;;; - Multi-mount `:static` (Vite assets + `/i18n` locale JSONs via Rust FileRange/ETag)
;;;; - Built-in `:probes` (`/live`, `/ready`, `/health`, `*z`) & `:metrics` (`/metrics`)
;;;; - Real Pyramid `:renderer :json` / `:renderer :html`, `BeforeRender`, `:http-cache`,
;;;;   `:request-methods`, and MultiView `EXCVIEW` `(:exceptions ...)` with `json-error-exception-view`.

(cl:in-package #:full-stack-cafe)

(def-app *cafe-app*
  (:budget
    :memory (bytes 256 mb) :process-bytes (bytes 16 mb)
    :workers 2 :max-concurrency 16 :panic-message-bytes (bytes 256 b)
    :event-ring (:producers 16 :takers 4 :bytes (bytes 4 mb))
    :tokio (:blocking-admission 16)
    :server-pct 38 :html-pct 14 :sql-pct 14
    :identity-pct 12 :web-pct 12 :otel-pct 5 :tracing-pct 5)
  (:settings
    :sql-tx-mode :concurrent
    :app-name    "full_stack_cafe")
  (:server
    :protocols         :http1-and-2
    :drain-timeout-ms  (eff:ms 2 s)
    :ws-max-frame-bytes (bytes 64 kb))
  (:html
    :max-concurrent-streams 4
    :max-prefix-bytes       (bytes 64 kb)
    :max-suffix-bytes       (bytes 32 kb)
    :max-chunk-bytes        (bytes 64 kb))
  (:telemetry
    :service-name     "full-stack-cafe"
    :log-filter       "warn,full_stack_cafe=info"
    :console-output   True
    :trace-event-ring False
    :log-routing      :native-events-as-logs
    :exporter         :ring-only)
  (:db
    :tx             :concurrent
    :retries        3
    :read-only-safe True)
  (:vite *cafe-vite*)
  (:web
    :flags          (:csp-nonce :cors :etag :compression :output-cache)
    :max-body       (bytes 1 mb)
    :default-locale :en-US
    :csp            (:default-src (:self)
                     :script-src  (:self :nonce)
                     :style-src   (:self :unsafe-inline)
                     :img-src     (:self :data)
                     :connect-src (:self))
    :cors           "https://cafe.local")
  (:i18n
    :catalog     *cafe-i18n*
    :route-param :lang
    :negotiator  (:locales (:en-US :fr :fr-CA)
                  :sources ((:match-param :lang) (:path-prefix)
                            (:header :x-cafe-locale) (:header :accept-language))))
  (:static
    (:max-age (seconds 365 d) :immutable True :serve True)
    (:prefix "/i18n" :dir "locales/" :system :full-stack-cafe :route-name :i18n-json
     :max-age (seconds 1 h) :immutable False :serve True))
  (:probes  :service "full-stack-cafe" :signal "orders-database" :readiness-check cafe-db-ready?)
  (:metrics :path "/metrics")
  (:security
    :policy  :from-budget
    :session :from-budget
    :csrf    (:require True :check-origin True))
  (:pipeline
    (:before        :security-headers :pinned-localization)
    (:preconditions :etag-preconditions)
    (:after         :compression)
    (:on-exit       :metrics))
  (:tweens
    (:name "cafe-obs-tween" :over :mer-db/retry-tween :under :ingress :factory cafe-obs-tween))
  (:subscribers
    (:before-render cafe-before-render))
  (:request-methods
    cafe-signed-in-user)
  (:root-context cafe-root-context)
  (:exceptions
    (:forbidden cafe-api-forbidden
      :paths ("/identity/" "/orders" "/orders/" "/pickup/" "/dashboard/" "/admin/" "/i18n/"
              "/live" "/livez" "/ready" "/readyz" "/health" "/healthz" "/metrics"))
    ((:not-found :unauthorized :bad-request :conflict :general) json-error-exception-view
      :paths ("/identity/" "/orders" "/orders/" "/pickup/" "/dashboard/" "/admin/" "/i18n/"
              "/live" "/livez" "/ready" "/readyz" "/health" "/healthz" "/metrics"))
    (:not-found    cafe-html-not-found    :renderer :html)
    (:forbidden    cafe-html-forbidden)
    (:unauthorized cafe-html-unauthorized :renderer :html))
  (:permissions
    :orders.read :orders.place :orders.cancel :orders.collect
    :dashboard.view :orders.advance
    :admin.roles.manage :admin.accounts.manage)
  (:websocket :ws-pickup-queue "/ws/pickup-queue"
    :headers    (:x-cafe-ws "pickup-queue")
    :on-message ws-pickup-queue-message)

  ;; Root Locale Redirect
  (:route :root-redirect "/" :get cafe-root-redirect :public True)

  ;; Identity Auth & Antiforgery API (immutable `RingResponse` with custom status/Cache-Control)
  (:route :identity-register "/identity/register" :post identity-register-view :public True :csrf False)
  (:route :identity-login    "/identity/login"    :post identity-login-view    :public True :csrf False)
  (:route :identity-csrf     "/identity/csrf"     :get  identity-csrf-view     :public True)
  (:route :identity-logout   "/identity/logout"   :post identity-logout-view   :public True :csrf True)

  ;; Orders, Pickup, Barista, & Datastar SSE Live Updates
  (:route :orders "/orders"
    (:view :get  list-orders-view :permission :orders.read  :csrf False :renderer :json)
    (:view :post place-order-view :permission :orders.place :csrf True))
  (:route :orders-cancel     "/orders/cancel"            :post cancel-order-view     :permission :orders.cancel  :csrf True :renderer :json)
  (:route :pickup-collect    "/pickup/collect"           :post collect-order-view    :permission :orders.collect :csrf True)
  (:route :pickup-orders-stream "/{lang}/pickup/orders/stream" :get pickup-orders-stream-view :permission :orders.read)
  (:route :pickup-board-stream  "/{lang}/pickup/board/stream"  :get pickup-board-stream-view  :permission :orders.read)
  (:route :dashboard-stream  "/dashboard/stream"         :get  dashboard-stream-view :permission :dashboard.view)
  (:route :dashboard-advance "/dashboard/orders/advance" :post advance-order-view    :permission :orders.advance :csrf True :renderer :json)

  ;; Live `identity_rs` RBAC Admin APIs (10 endpoints)
  (:route :admin-roles "/admin/roles"
    (:view :get  admin-list-roles-view  :permission :admin.roles.manage :csrf False :renderer :json)
    (:view :post admin-create-role-view :permission :admin.roles.manage :csrf True))
  (:route :admin-roles-rename           "/admin/roles/rename"           :post admin-rename-role-view       :permission :admin.roles.manage    :csrf True)
  (:route :admin-roles-delete           "/admin/roles/delete"           :post admin-delete-role-view       :permission :admin.roles.manage    :csrf True)
  (:route :admin-roles-claims-add       "/admin/roles/claims/add"       :post admin-add-role-claim-view    :permission :admin.roles.manage    :csrf True)
  (:route :admin-roles-claims-remove    "/admin/roles/claims/remove"    :post admin-remove-role-claim-view :permission :admin.roles.manage    :csrf True)
  (:route :admin-accounts               "/admin/accounts"               :get  admin-list-accounts-view     :permission :admin.accounts.manage :csrf False :renderer :json)
  (:route :admin-accounts-roles-assign  "/admin/accounts/roles/assign"  :post admin-assign-user-role-view  :permission :admin.accounts.manage :csrf True)
  (:route :admin-accounts-roles-revoke  "/admin/accounts/roles/revoke"  :post admin-revoke-user-role-view  :permission :admin.accounts.manage :csrf True)
  (:route :admin-accounts-claims-add    "/admin/accounts/claims/add"    :post admin-add-user-claim-view    :permission :admin.accounts.manage :csrf True)
  (:route :admin-accounts-claims-remove "/admin/accounts/claims/remove" :post admin-remove-user-claim-view :permission :admin.accounts.manage :csrf True)

  ;; Localized `@ui-sdk/web` SSR Pages (`:renderer :html`, auto `{lang}` predicate + pregenerator!)
  (:route :home                "/{lang}"                :get home-page-view           :public True :renderer :html)
  (:route :menu                "/{lang}/menu"           :get menu-page-view           :public True :renderer :html
          :http-cache (:seconds (seconds 60 s) :vary "Accept-Language, Cookie" :private-when-authenticated True))
  (:route :login-page          "/{lang}/login"          :get login-page-view          :public True :renderer :html)
  (:route :pickup-page         "/{lang}/pickup"         :get pickup-page-view         :permission :orders.read           :renderer :html)
  (:route :pickup-stream       "/{lang}/pickup/stream"  :get pickup-stream-view       :permission :orders.read)
  (:route :dashboard-page      "/{lang}/dashboard"      :get dashboard-page-view      :permission :dashboard.view        :renderer :html)
  (:route :admin-roles-page    "/{lang}/admin/roles"    :get admin-roles-page-view    :permission :admin.roles.manage    :renderer :html)
  (:route :admin-accounts-page "/{lang}/admin/accounts" :get admin-accounts-page-view :permission :admin.accounts.manage :renderer :html))

(mer-cli:def-cli cafe
  :app            *cafe-app*
  :migrations     *cafe-migrations*
  :seed           seed-cafe-data!
  :default-db-url "cafe.db")
