;;;; examples_cl/mer_traversal_cms/app.lisp
;;;;
;;;; ONE Single-Source-of-Truth Pyramid Configurator (`*cms-app*`) using strictly
;;;; ONE univocal data-driven First-Imposition grammar (`(:route ...)`, `(:exceptions ...)`,
;;;; `(:tweens ...)`, `(:renderers ...)`, `def-cli`).

(cl:in-package #:mer-traversal-cms)

(def-app *cms-app*
  (:budget
    :memory (bytes 256 mb) :process-bytes (bytes 16 mb)
    :workers 2 :max-concurrency 16 :panic-message-bytes (bytes 256 b)
    :event-ring (:producers 16 :takers 4 :bytes (bytes 4 mb))
    :tokio (:blocking-admission 16)
    :server-pct 32 :html-pct 12 :sql-pct 16
    :identity-pct 12 :web-pct 10 :cms-pct 10 :otel-pct 4 :tracing-pct 4)
  (:settings
    :sql-tx-mode :concurrent
    :app-name    "mer_traversal_cms")
  (:server
    :protocols        :http1-and-2
    :drain-timeout-ms (eff:ms 2 s))
  (:html
    :max-concurrent-streams 4
    :max-chunk-bytes        (bytes 32 kb))
  (:telemetry
    :service-name     "mer-traversal-cms"
    :log-filter       "warn,mer_traversal_cms=info"
    :console-output   True
    :trace-event-ring False
    :exporter         :ring-only)
  (:db
    :tx             :concurrent
    :retries        3
    :read-only-safe True)
  (:vite *cms-vite*)
  (:web
    :flags          (:csp-nonce :etag)
    :max-body       (bytes 1 mb)
    :default-locale :en-US
    :csp            (:default-src (:self)
                     :script-src  (:self :nonce)
                     :style-src   (:self :unsafe-inline)
                     :img-src     (:self :data)))
  (:static
    (:max-age (seconds 1 h) :immutable False :serve True))
  (:security
    :policy  :from-budget
    :session :from-budget
    :csrf    (:require True :check-origin True))
  (:pipeline
    (:before        :security-headers)
    (:preconditions :etag-preconditions))
  (:tweens
    (:name "cms-headers-tween" :over :mer-db/retry-tween :under :ingress :factory cms-headers-tween))
  (:renderers  (:markdown markdown-renderer))
  (:subscribers
    (:before-render cms-before-render))
  (:traverser    cms-traverse)
  (:root-context cms-default-context)
  (:exceptions
    (:not-found    cms-not-found-view)
    (:unauthorized cms-unauthorized-view)
    (:forbidden    cms-forbidden-view))
  (:permissions :view :edit :delete)
  (:includes
    (:module cms:mer-extension
     :prefix    "/admin/cms"
     :extension cms-admin-ext
     :store     cms-admin-store
     :layout    cms-admin-layout))

  ;; Public Workspace, Auth, Search MultiView, & DSD Suspense Stream
  (:route :home   "/"       :get  home-view        :public True :renderer :html)
  (:route :login  "/login"
    (:view :get  login-get-view  :public True :renderer :html)
    (:view :post login-post-view :public True :csrf False))
  (:route :logout "/logout" :post logout-post-view :public True :csrf True)
  (:route :search "/search"
    (:view :get search-html-view :accept "text/html"        :renderer :html :public True)
    (:view :get search-json-view :accept "application/json" :renderer :json :public True))
  (:route :stream "/stream" :get  stream-view      :public True)

  ;; Hierarchical Wiki Traversal + MultiView + Named Views (`@@edit`/`@@new`/`@@history`/`@@restore`/`@@delete`)
  (:route :wiki-traverse "/wiki/*traverse" :flags (:traversal)
    (:view :get  wiki-index-view        :context "CmsRoot" :name ""        :permission :view)
    (:view :get  wiki-html-view         :context "CmsNode" :name ""        :accept "text/html"        :renderer :html     :permission :view)
    (:view :get  wiki-markdown-view     :context "CmsNode" :name ""        :accept "text/markdown"    :renderer :markdown :permission :view)
    (:view :get  wiki-json-view         :context "CmsNode" :name ""        :accept "application/json" :renderer :json     :permission :view)
    (:view :get  wiki-edit-get-view     :context "CmsNode" :name "edit"    :renderer :html :permission :edit)
    (:view :post wiki-edit-post-view    :context "CmsNode" :name "edit"    :permission :edit   :csrf True)
    (:view :post wiki-new-post-view                        :name "new"     :permission :edit   :csrf True)
    (:view :get  wiki-history-view      :context "CmsNode" :name "history" :renderer :html :permission :view)
    (:view :post wiki-restore-post-view :context "CmsNode" :name "restore" :permission :edit   :csrf True)
    (:view :post wiki-delete-post-view  :context "CmsNode" :name "delete"  :permission :delete :csrf True)))

(mer-cli:def-cli cms
  :app            *cms-app*
  :migrations     *cms-migrations*
  :seed           seed-cms-data!
  :default-db-url "wiki.db")
