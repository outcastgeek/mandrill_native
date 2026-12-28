;;;; cl/tests/mer-tests.lisp
;;;;
;;;; Comprehensive Phase 5 integration, unit, and compile-time negative-proof test
;;;; suite for `cl/mer` (`mer-tests:run-all-mer-tests`) standing strictly on live
;;;; `libmandrill_runtime` + host-only `libmandrill_comptime_v1`:
;;;;   1. Configurator 4-Phase Commit + read-only `Introspector` + `add-directive`
;;;;      + `include-module` with `:prefix` (user module, D19 auth, CMS ext)
;;;;      + compile-time `mer:checked-route-url`
;;;;   2. Layer-1 Pipeline (`before`/`after`) + Layer-2 Tweens (`INGRESS`/`EXCVIEW`/`MAIN`)
;;;;      + `invoke-subrequest` + zero-port `mer-testing:test-dispatch-synthetic`
;;;;   3. Reverse URLs (`route-url`, `route-path`, `route-url-with-options` RFC 3986,
;;;;      `UrlPregenerator`, `resource-url`, `static-url`, `current-route-url`)
;;;;   4. Resource-Tree Traversal (`lineage`, `find-root`, `find-resource`, `inside?`,
;;;;      `virtual-root` `X-Vhm-Root`, `traverse-resource-tree` `@@viewname`, `def-resource-tree`)
;;;;   5. All 8 built-in Pyramid View Derivers + custom deriver + MultiViews +
;;;;      `ExceptionViewTable` (`NotFound` / `Forbidden` / general `MerError`)
;;;;   6. All 6 Pyramid Lifecycle Events (`ApplicationCreated`, `NewRequest`,
;;;;      `BeforeTraversal`, `ContextFound`, `BeforeRender`, `NewResponse`) +
;;;;      FIFO response callbacks + LIFO finished callbacks (including on failure)
;;;;   7. Pluggable Renderers + `override-renderer` + `BeforeRender` globals +
;;;;      `ResponseAdapter` + RFC 9110 `negotiate-representation` + `mer-html`
;;;;      (`def-html` + Datastar v1 SSE elements & typed `JsonEncode` signals)
;;;;   8. Pyramid 2.0 `ISecurityPolicy` + `ACLHelper` + live DB `identity_rs` TOCTOU +
;;;;      live `PrincipalRole` ACL matching + header/form-body CSRF `ProtectedRequestGrant`
;;;;      + `protected-mutating-view` + encrypted cookie sessions
;;;;   9. `mer-db:tm-tween` + `mer-db:retry-tween` on live Turso MVCC `BEGIN CONCURRENT`
;;;;      (lazy reified `request-dbsession`, commit on success, async rollback on failure,
;;;;      explicit typed MVCC retry, ZERO retry on `CommitOutcomeUnknown`)
;;;;  10. `mer-i18n` (`PinnedCatalog` -> `HtmlSink`, `Localizer`, RFC 9110 `q=`-weighted
;;;;      `LocaleNegotiator`, `i18n-route-pregenerator`, `build-hreflang-links`),
;;;;      `mer:settings-spec`, Static Views (`FileRange`/traversal/`manifest.json`),
;;;;      `mer-vite:vite-cache-buster`, and explicit `mer-cli` (`migrate`/`migrate-down`/`seed`/`serve`)
;;;;  11. Request-bound `mer/dsl` (`dbsession`, `db-exec`, `db-query-one`, `flash!`, `pop-flash`,
;;;;      `authenticated?`, `remember!`), runtime `def-app` view `:predicates` + `:view-derivers`,
;;;;      inline `(:route ...)` in `mer:def-app`, and `mer-testing:with-test-db` end-to-end harness
;;;;  12. Compile-Time Negative Proofs (#10, #11, #12, #13, #14, #15, #16, #19, #22, #23)
;;;;      plus automated SBCL subprocess negative proof (`mer-testing:run-negative-proof`)
;;;;  13. Strict 0-leak / 0-unsettled-handle `MandrillShutdownReport` audit on every live run.

(defpackage #:mer-tests-ct
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff   #:effect)
   (#:srv   #:effect-server)
   (#:ring  #:effect-ring)
   (#:html  #:effect-html)
   (#:sql   #:effect-sql)
   (#:id    #:effect-server-identity)
   (#:web   #:effect-server-web)
   (#:cms   #:effect-cms)
   (#:otel  #:effect-otel)
   (#:mer   #:mer)
   (#:dsl   #:mer/dsl)
   (#:mdb   #:mer-db)
   (#:mhtml #:mer-html)
   (#:mi18n #:mer-i18n)
   (#:mvite #:mer-vite)
   (#:mtest #:mer-testing)
   (#:str   #:coalton/string))
  (:export
   #:*mer-test-i18n-catalog*
   #:*mer-test-migrations*
   #:encode-mer-vite-manifest
   #:extract-cookie-pair
   #:NonTraversableDummy
   #:make-non-traversable-dummy
   #:test-pipeline-tweens-and-synthetic
   #:test-reverse-urls-and-pregenerator
   #:test-resource-traversal-and-location
   #:test-views-derivers-and-exceptions
   #:test-lifecycle-events-and-callbacks
   #:test-renderers-and-mer-html
   #:test-security-acl-csrf-and-sessions
   #:test-db-tm-and-retry-tweens
   #:test-i18n-settings-static-and-vite
   #:test-subprocess-tween-cycle-proof
   ;; Request-bound `mer/dsl` + `with-test-db` views & derivers
   #:dsl-me-view
   #:dsl-login-view
   #:dsl-flash-set-view
   #:dsl-flash-pop-view
   #:dsl-create-order-view
   #:dsl-count-orders-view
   #:dsl-vip-view
   #:dsl-tag-deriver-fn
   #:dsl-not-found-view
   #:dsl-forbidden-view
   #:dsl-form-echo-view
   #:dsl-secret-view
   #:dsl-ws-msg-fn
   #:PyrCtx
   #:pyr-ctx-tag
   #:pyr-default-root
   #:pyr-custom-factory
   #:pyr-lang-pregenerator
   #:pyr-reified-stamp
   #:pyr-audit-subscriber
   #:pyr-factory-view
   #:pyr-gated-view
   #:pyr-reify-view
   #:pyr-pregen-view
   #:pyr-api-404
   #:pyr-html-404
   #:pyr-api-403
   #:pyr-html-403
   #:live-cms-ext
   #:live-cms-store
   #:auth-cookie-user-id
   #:grant-cms-perms-to-user
   #:ring-mw-echo-view
   #:ring-mw-body-perm-view
   #:grant-barista-ops-to-user
   #:f4-otel-dsl-view))

(in-package #:mer-tests-ct)

;;; ---------------------------------------------------------------------------
;;; Compile-Time Verified Fixtures (`def-i18n-catalog`, `def-migrations`, SQL)
;;; ---------------------------------------------------------------------------

(web:def-i18n-catalog *mer-test-i18n-catalog*
  :default :en-US
  (:welcome      :en-US "Welcome to MER"                  :fr-FR "Bienvenue sur MER")
  (:item-one     :en-US "1 item"                          :fr-FR "1 article")
  (:item-many    :en-US "Many items"                      :fr-FR "Plusieurs articles")
  (:xss-greeting :en-US "<script>alert(1)</script> & MER" :fr-FR "<script>alert(1)</script> & MER-FR"))

(sql:def-migrations *mer-test-migrations*
  (1 :create-mer-orders
     (:create-table :mer_orders
       (:id    :integer :pk :autoincrement)
       (:code  :text    :not-null :unique)
       (:cents :integer :not-null))))

;; ---------------------------------------------------------------------------
;; Domain Records, Vite Manifest Fixture, & Resource-Tree Traversal Types
;; ---------------------------------------------------------------------------

(eff:def-record MerOrderRow (:prefix mer-order :sql cl:t :accessors cl:nil)
  (:mo-id    :i64)
  (:mo-code  :string)
  (:mo-cents :i64))

(eff:def-record MerSignalPayload (:prefix mer-signal :json cl:t :accessors cl:nil)
  (:msp-count :i64    :json "count")
  (:msp-label :string :json "label")
  (:msp-ready :bool   :json "ready"))

(eff:def-record MerViteEntry (:prefix mer-vite-entry :json cl:t :accessors cl:nil)
  (:file     :string :json "file")
  (:is-entry :bool   :json "isEntry")
  (:name     :string :json "name"))

(eff:def-record MerViteManifest (:prefix mer-vite-manifest :accessors cl:nil)
  (:entry-key :string)
  (:entry     MerViteEntry))

(eff:def-record CafeFolderNode (:prefix cfn :eq cl:t :accessors cl:nil)
  (:cfn-name   :string)
  (:cfn-parent (:opt CafeFolderNode)))

(eff:def-record NonTraversableDummy (:prefix ntd :make make-non-traversable-dummy :accessors cl:nil)
  (:ntd-label :string))

(mer:def-resource-tree SampleShopTree
  (:root ShopRoot ((:title :string))
    :ctor ShopRootNode
    :acl ((:allow :everyone "shop:view"))
    :child (seg)
      (if (== seg "drinks") (Some (ShopSection "drinks")) None))
  (:leaf ShopSection ((:slug :string))
    :ctor ShopSectionNode
    :parent ShopRoot
    :name (.slug self)
    :acl ((:allow (:role :barista) "shop:manage"))))

(coalton-toplevel

  (define-instance (eff:JsonEncode MerViteManifest)
    (define (eff:json-write-into w manifest)
      (do
        (eff:json-writer-begin-object w)
        (eff:json-writer-key w (.entry-key manifest))
        (eff:json-write-into w (.entry manifest))
        (eff:json-writer-end-object w))))

  (define-instance (mer:ResourceNode CafeFolderNode)
    (define (mer:resource-parent n) (.cfn-parent n))
    (define (mer:resource-name n) (.cfn-name n)))

  (define-instance (mer:Traversable CafeFolderNode)
    (define (mer:child-resource n seg)
      (if (or (== seg "drinks") (== seg "espresso"))
          (eff:eff-succeed (Some (CafeFolderNode seg (Some n))))
          (eff:eff-succeed None)))))

(sql:with-migrations *mer-test-migrations*
  (sql:def-insert %insert-mer-order
    :table   :mer_orders
    :columns ((:code :string) (:cents :i64)))

  (sql:def-turso-query %count-mer-orders
    :row    :i64
    :select (:count :*)
    :from   :mer_orders)

  (sql:def-turso-query %select-mer-order-by-code
    :params ((:code :string))
    :row    MerOrderRow
    :select (:id :code :cents)
    :from   :mer_orders
    :where  (:= :code :$code)))

(coalton-toplevel

  ;; -------------------------------------------------------------------------
  ;; Shared Helpers & Scoped Live Runtime Harness (0-Leak Teardown Enforced!)
  ;; -------------------------------------------------------------------------

  (define (%header-has? hdrs name expected)
    (let ((target (str:downcase name)))
      (match hdrs
        ((Nil) False)
        ((Cons pair rest)
         (or (and (== (str:downcase (srv:header-pair-name pair)) target)
                  (== (srv:header-pair-value pair) expected))
             (%header-has? rest name expected))))))

  (define (%header-present? hdrs name)
    (let ((target (str:downcase name)))
      (match hdrs
        ((Nil) False)
        ((Cons pair rest)
         (or (== (str:downcase (srv:header-pair-name pair)) target)
             (%header-present? rest name))))))

  (define (%with-live-mer-runtime budget-plist workflow)
    (match (eff:run-budget :budget budget-plist
                           :scheduler (eff:scheduler-config :workers 2 :batch 16 :poll-ms 25)
                           :env (fn (rt cancel) (mer:mer-env :runtime rt :cancellation cancel :locale :en-US))
                           :effect workflow)
      ((Ok (Tuple (eff:Succeeded passed) report))
       (and passed (eff:shutdown-report-clean? report)))
      (_ False))))

(eff:def-fn encode-mer-vite-manifest
    ((budget-plist :raw) (entry-key :string) (asset-file :string) (entry-name :string) -> :string)
  (match (eff:run-budget
          :budget budget-plist
          :scheduler (eff:scheduler-config :workers 1 :batch 4 :poll-ms 10)
          :env eff:make-default-runtime-env
          :effect (eff:json-encode
                   (MerViteManifest entry-key (MerViteEntry asset-file True entry-name))))
    ((Ok (Tuple (eff:Succeeded json-str) report))
     (if (eff:shutdown-report-clean? report)
         json-str
         (error "encode-mer-vite-manifest: runtime teardown leak")))
    (_ (error "encode-mer-vite-manifest: failed to encode Vite manifest JSON"))))

(eff:def-fn extract-cookie-pair ((raw-set-cookie :string) -> :string)
  (mer:first-set-cookie-pair (srv:headers :set-cookie raw-set-cookie)))

;; ---------------------------------------------------------------------------
;; Group 1: Layer-1 Pipeline + Layer-2 Tweens + `invoke-subrequest` + Synthetic HTTP
;; ---------------------------------------------------------------------------

(eff:def-fn test-pipeline-tweens-and-synthetic ((budget-plist :raw) -> :bool)
  (let ((srv-cap (eff:budget-cap :server budget-plist)))
    (%with-live-mer-runtime
     budget-plist
     (do
       ;; 1. Validate misplaced Layer-1 pipeline stage fails cleanly
       (let bad-stage =
         (mer:pipeline-stage :phase :before :order 1 :name :compression :key "encoding" :value "zstd"))
       (let bad-stage-rejected =
         (match (mer:validate-pipeline-stage bad-stage)
           ((Err msg) (eff:str-contains? msg "Invalid pipeline stage"))
           ((Ok _) False)))

       ;; 2. Install Layer-1 Before + After stages into Rust `effect_server::Pipeline`
       (mer:install-pipeline-stages
        (make-list (mer:pipeline-before-security-headers 1)
                   (mer:pipeline-after-set-header 10 "x-mer-layer1" "active")))

       ;; 3. Register route & dispatch through synthetic HTTP with Layer-2 Tweens
       (srv:server-register-route
        (srv:route-spec :id 1 :name :ping :pattern "/ping" :method :get))

       (trace-ref <- (eff:ref-make (the (List String) Nil)))
       (let outer-tween =
         (mer:tween-spec
          :name :outer-audit :over (:inner-wrap) :under (:ingress)
          :factory (fn (next)
                     (fn (req)
                       (do
                         (eff:ref-update trace-ref (fn (xs) (Cons "outer:pre" xs)))
                         (resp <- (next req))
                         (eff:ref-update trace-ref (fn (xs) (Cons "outer:post" xs)))
                         (eff:eff-succeed (ring:header resp "x-outer-tween" "yes")))))))
       (let inner-tween =
         (mer:tween-spec
          :name :inner-wrap :over (:excview) :under (:outer-audit)
          :factory (fn (next)
                     (fn (req)
                       (do
                         (eff:ref-update trace-ref (fn (xs) (Cons "inner:pre" xs)))
                         (resp <- (next req))
                         (eff:ref-update trace-ref (fn (xs) (Cons "inner:post" xs)))
                         (eff:eff-succeed resp))))))
       (let composed =
         (mer:compose-tweens
          (make-list outer-tween inner-tween)
          (fn (_req)
            (do
              (eff:ref-update trace-ref (fn (xs) (Cons "main" xs)))
              (eff:eff-succeed (ring:response :status 200 :body "pong-from-mer"))))))

       (syn-resp    <- (mtest:test-dispatch-synthetic (mtest:test-request :get "/ping")
                                                      srv-cap srv-cap composed Unit))
       (trace-order <- (eff:eff-map reverse (eff:ref-get trace-ref)))
       (let tween-order-ok =
         (== trace-order (make-list "outer:pre" "inner:pre" "main" "inner:post" "outer:post")))
       (let syn-ok =
         (and (mtest:test-assert-status syn-resp 200)
              (mtest:test-assert-body-contains syn-resp "pong-from-mer")
              (%header-has? (srv:synthetic-response-headers syn-resp) "x-outer-tween" "yes")))

       ;; 4. First-class `invoke-subrequest` (with tweens vs bypassing tweens)
       (let sub-req = (mer:mer-req :get "/sub" :id 1 :route-id 1 :route :sub :nonce "nonce-1"))
       (sub-with-tweens <-
         (eff:eff-map-error
          (fn (e) (srv:ServerProtocolError (mer:mer-error-message e)))
          (mer:invoke-subrequest (fn (_) (eff:eff-succeed (ring:response :status 200 :body "sub-ok")))
                                 (singleton outer-tween) True sub-req)))
       (sub-no-tweens <-
         (eff:eff-map-error
          (fn (e) (srv:ServerProtocolError (mer:mer-error-message e)))
          (mer:invoke-subrequest (fn (_) (eff:eff-succeed (ring:response :status 200 :body "sub-direct")))
                                 (singleton outer-tween) False sub-req)))
       (let subreq-ok =
         (and (%header-has? (ring:response-headers sub-with-tweens) "x-outer-tween" "yes")
              (not (%header-present? (ring:response-headers sub-no-tweens) "x-outer-tween"))))

       (eff:eff-succeed (and bad-stage-rejected tween-order-ok syn-ok subreq-ok))))))

;; ---------------------------------------------------------------------------
;; Group 2: Reverse URLs (RFC 3986, Pregenerator, Resource/Static/Current URLs)
;; ---------------------------------------------------------------------------

(eff:def-fn test-reverse-urls-and-pregenerator ((budget-plist :raw) -> :bool)
  (%with-live-mer-runtime
   budget-plist
   (do
     (srv:server-register-route
      (srv:route-spec :id 1 :name :article-detail :pattern "/{lang}/articles/{slug}" :method :get))
     (let req =
       (mer:mer-req :get "/fr/articles/intro"
                :id 1 :route-id 1 :route :article-detail
                :headers ((:host "cafe.mandrill.test"))
                :path-params ((:lang "fr") (:slug "intro"))
                :locale "fr"))

     ;; RFC 3986 percent-encoding on path segment + query + anchor + authority
     (rel-path <- (mer:route-path req "article-detail"
                                  (make-list (Tuple "lang" "en") (Tuple "slug" "hello world/2026"))))
     (let opts =
       (mer:url-opts :query ((:tab "a b")) :anchor "sec 1" :scheme "https" :port 8443))
     (pregen-url <-
       (mer:route-url-with-options
        req "article-detail" (singleton (Tuple "slug" "cafe-latte"))
        (Some (mi18n:i18n-pregenerator :en)) opts))
     (cur-url <-
       (mer:current-route-url req (singleton (Tuple "slug" "updated")) (mer:default-url-options)))
     (let res-url =
       (mer:resource-url req (make-list "cafe" "orders") (singleton "edit") (mer:default-url-options)))
     (let st-url =
       (mer:static-url req "/static" "assets/app.js" (mer:default-url-options)))

     (eff:eff-succeed
      (and (== rel-path "/en/articles/hello%20world%2F2026")
           (== pregen-url "https://cafe.mandrill.test:8443/fr/articles/cafe-latte?tab=a%20b#sec%201")
           (== cur-url "http://cafe.mandrill.test/fr/articles/updated")
           (== res-url "http://cafe.mandrill.test/cafe/orders/edit")
           (== st-url "http://cafe.mandrill.test/static/assets/app.js"))))))

;; ---------------------------------------------------------------------------
;; Group 3: Resource-Tree Traversal, Location Utilities, `def-resource-tree`, & `X-Vhm-Root`
;; ---------------------------------------------------------------------------

(eff:def-fn test-resource-traversal-and-location (-> :bool)
  (let ((prog
          (do
            (let leaf = (mer:boxed-resource :name "order-42"))
            (let orders-node =
              (mer:boxed-resource
               :name "orders"
               :lookup (fn (seg)
                         (if (== seg "order-42")
                             (Some (mer:boxed-resource :name "order-42"))
                             None))))
            ;; Parent-linked CafeFolderNode tree for full lineage/inside?/find-root/virtual-root
            (let root-folder   = (CafeFolderNode "" None))
            (let drinks-folder = (CafeFolderNode "drinks" (Some root-folder)))
            (let espresso-node = (CafeFolderNode "espresso" (Some drinks-folder)))

            (let lineage-names = (map mer:resource-name (mer:lineage espresso-node)))
            (let root-ok = (== (mer:find-root espresso-node) root-folder))
            (let segs-ok = (== (mer:resource-path-segments espresso-node) (make-list "drinks" "espresso")))
            (let inside-ok =
              (and (mer:inside? espresso-node root-folder)
                   (mer:inside? espresso-node drinks-folder)
                   (not (mer:inside? drinks-folder espresso-node))))

            ;; find-resource absolute + relative `..`
            (found-abs    <- (mer:find-resource espresso-node "/drinks/espresso"))
            (found-parent <- (mer:find-resource espresso-node ".."))
            (let find-ok = (and (== found-abs (Some espresso-node))
                                (== found-parent (Some drinks-folder))))

            ;; virtual-root honoring X-Vhm-Root header
            (let vhm-req =
              (mer:mer-req :get "/espresso"
                       :id 1 :route-id 1 :nonce "nonce-1" :context root-folder
                       :headers ((:x-vhm-root "/drinks"))))
            (vroot <- (mer:virtual-root vhm-req root-folder))
            (let vhm-ok = (== vroot drinks-folder))

            ;; traverse-resource-tree + explicit @@viewname + subpath + traverse-typed-root
            (outcome <- (mer:traverse-typed-root root-folder "/drinks/espresso/@@edit/extra/1"))
            (let trav-ok =
              (and (== (mer:traversal-context outcome) espresso-node)
                   (== (mer:traversal-traversed outcome) (make-list "drinks" "espresso"))
                   (== (mer:traversal-view-name outcome) "edit")
                   (== (mer:traversal-subpath outcome) (make-list "extra" "1"))))

            ;; Declarative `mer:def-resource-tree` traversal + inherited ACL lineage
            (shop-outcome <- (mer:traverse-typed-root (ShopRootNode (ShopRoot "Mandrill")) "/drinks"))
            (let shop-ctx = (mer:traversal-context shop-outcome))
            (let tree-macro-ok =
              (and (== (mer:resource-name shop-ctx) "drinks")
                   (mer:acl-allowed? (mer:acl-permits-lineage? shop-ctx (singleton mer:Everyone) "shop:view"))
                   (mer:acl-allowed? (mer:acl-permits-lineage? shop-ctx (singleton (mer:PrincipalRole "barista")) "shop:manage"))
                   (not (mer:acl-allowed? (mer:acl-permits-lineage? shop-ctx (singleton mer:Everyone) "shop:manage")))))

            (let boxed-ok =
              (and (== (mer:boxed-resource-name leaf) "order-42")
                   (== (mer:boxed-resource-name orders-node) "orders")))

            (eff:eff-succeed
             (and (== lineage-names (make-list "espresso" "drinks" ""))
                  root-ok segs-ok inside-ok find-ok vhm-ok trav-ok tree-macro-ok boxed-ok)))))
    (== (eff:run-effect-sync prog Unit) (eff:Succeeded True))))

;; ---------------------------------------------------------------------------
;; Group 4: MultiViews, All 8 Built-In View Derivers, Custom Deriver, & Exception Views
;; ---------------------------------------------------------------------------

(eff:def-fn test-views-derivers-and-exceptions (-> :bool)
  (let ((prog
          (do
            (let eight-ok = (== (eff:list-count mer:built-in-deriver-names) 8))
            (let custom-deriver =
              (mer:view-deriver-spec
               :name :x-custom-tag :over (:user-view) :under (:decorated)
               :apply (fn (_cfg next)
                        (fn (req)
                          (eff:eff-map (fn (resp) (ring:header resp "x-deriver" "applied"))
                                       (next req))))))

            ;; Two MultiViews on same route differentiated by ViewPredMethod & ViewPredAccept
            (let json-view =
              (mer:view-spec :route :items :renderer :text :permission :public
                             :csrf cl:nil :http-cache (eff:seconds 1 m)
                             :predicates ((:method :get) (:accept "application/json"))
                             :handler (fn (_) (eff:eff-succeed (ring:response :status 200 :body "json-branch")))))
            (let html-view =
              (mer:view-spec :route :items :renderer :html :permission :public :csrf cl:nil
                             :predicates ((:method :get) (:accept "text/html"))
                             :handler (fn (_) (eff:eff-succeed (ring:response :status 200 :body "html-branch")))))
            (let secret-view =
              (mer:view-spec :route :secret :permission "admin:view" :csrf cl:nil
                             :handler (fn (_) (eff:eff-succeed (ring:response :status 200 :body "never-reached")))))

            (let exc-table =
              (mer:exception-views
               (:not-found (fn (_r _e) (eff:eff-succeed (ring:response :status 404 :body "json-404"))) :accept "application/json")
               (:not-found (fn (_r _e) (eff:eff-succeed (ring:response :status 404 :body "custom-404"))))
               (:forbidden (fn (_r _e) (eff:eff-succeed (ring:response :status 403 :body "custom-403"))))
               (:general   (fn (_r err) (eff:eff-succeed (ring:response :status 500 :body (mer:mer-error-message err)))))))

            (let router =
              (mer:router-state
               :views      (make-list json-view html-view secret-view)
               :derivers   (singleton custom-deriver)
               :exceptions exc-table))

            ;; Match json-view (with http-cache + custom deriver), html-view, 404, 403, & Ring handler adapter
            (r-json <- (mer:dispatch-mer-request
                        router (mer:mer-req :get "/items" :id 1 :route-id 1 :route :items :nonce "nonce-1"
                                        :headers ((:accept "application/json")))))
            (r-ring <- (eff:eff-map-error
                        mer:ring-error->mer-error
                        ((mer:router->ring-handler router (fn () Unit))
                         (ring:assoc
                          (ring:req :get "/items" :request-id 1 :route-id 1 :csp-nonce "nonce-1"
                                    :headers ((:accept "application/json")))
                          :route-name "items"))))
            (r-html <- (mer:dispatch-mer-request
                        router (mer:mer-req :get "/items" :id 1 :route-id 1 :route :items :nonce "nonce-1"
                                        :headers ((:accept "text/html")))))
            (r-404  <- (mer:dispatch-mer-request
                        router (mer:mer-req :get "/nope" :id 1 :route-id 1 :route :unknown :nonce "nonce-1")))
            (r-404j <- (mer:dispatch-mer-request
                        router (mer:mer-req :get "/nope" :id 1 :route-id 1 :route :unknown :nonce "nonce-1"
                                        :headers ((:accept "application/json")))))
            (r-403  <- (mer:dispatch-mer-request
                        router (mer:mer-req :get "/secret" :id 1 :route-id 1 :route :secret :nonce "nonce-1")))

            (eff:eff-succeed
             (and eight-ok
                  (== (ring:response-body-string r-json) (Ok "json-branch"))
                  (== (ring:response-body-string r-ring) (Ok "json-branch"))
                  (%header-has? (ring:response-headers r-json) "Cache-Control" "max-age=60")
                  (%header-has? (ring:response-headers r-json) "x-deriver" "applied")
                  (== (ring:response-body-string r-html) (Ok "html-branch"))
                  (== (ring:response-status r-404) 404)
                  (== (ring:response-body-string r-404) (Ok "custom-404"))
                  (== (ring:response-status r-404j) 404)
                  (== (ring:response-body-string r-404j) (Ok "json-404"))
                  (== (ring:response-status r-403) 403)
                  (== (ring:response-body-string r-403) (Ok "custom-403")))))))
    (== (eff:run-effect-sync prog Unit) (eff:Succeeded True))))

;; ---------------------------------------------------------------------------
;; Group 5: All 6 Pyramid Lifecycle Events + FIFO Response & LIFO Finished Callbacks
;; ---------------------------------------------------------------------------

(eff:def-fn test-lifecycle-events-and-callbacks (-> :bool)
  (let ((prog
          (do
            (log-ref <- (eff:ref-make (the (List String) Nil)))
            (let push-ev = (fn (tag) (eff:ref-update log-ref (fn (xs) (Cons tag xs)))))
            (let subs =
              (make-list
               (mer:subscriber :event :application-created :name :s-app
                 :handler (fn (_) (push-ev "ApplicationCreated")))
               (mer:subscriber :event :new-request :name :s-req
                 :handler (fn (_) (push-ev "NewRequest")))
               (mer:subscriber :event :before-traversal :name :s-btrav
                 :handler (fn (_) (push-ev "BeforeTraversal")))
               (mer:subscriber :event :context-found :name :s-ctx
                 :handler (fn (_) (push-ev "ContextFound")))
               (mer:subscriber :event :before-render :name :s-brend
                 :handler (fn (ev)
                            (do
                              (push-ev "BeforeRender")
                              (match ev
                                ((mer:BeforeRenderEvent _ _ bag)
                                 (eff:eff-sync (fn () (dsl::%before-render-set! bag "injected" "yes"))))
                                (_ (eff:eff-unit))))))
               (mer:subscriber :event :new-response :name :s-resp
                 :handler (fn (_) (push-ev "NewResponse")))))

            ;; 1. ApplicationCreated
            (mer:notify-subscribers subs (mer:ApplicationCreatedEvent "mer-test-app"))

            ;; 2. Full request lifecycle with FIFO response callbacks & LIFO finished callbacks
            (cb-ref <- (eff:ref-make (the (List String) Nil)))
            (let record-fin =
              (fn (tag)
                (fn (_)
                  (progn
                    (eff:run-effect-sync
                     (the (eff:Effect Unit mer:MerError Unit)
                          (eff:ref-update cb-ref (fn (xs) (Cons tag xs))))
                     Unit)
                    Unit))))
            (let view =
              (mer:view-spec :route :home :renderer :text :permission :public :csrf cl:nil
                :handler
                (fn (req)
                  (do
                    (eff:eff-sync
                     (fn ()
                       (progn
                         (mer:add-response-callback req (fn (_r resp) (ring:header resp "x-order" "first")))
                         (mer:add-response-callback req (fn (_r resp) (ring:header resp "x-order-2" "second")))
                         (mer:add-finished-callback req (record-fin "fin1"))
                         (mer:add-finished-callback req (record-fin "fin2"))
                         Unit)))
                    (eff:eff-succeed (ring:response :status 200 :body "lifecycle-ok"))))))
            (let router =
              (mer:router-state :views (singleton view) :subscribers subs))
            (resp         <- (mer:dispatch-mer-request
                              router (mer:mer-req :get "/" :id 1 :route-id 1 :route :home :nonce "nonce-1")))
            (events-fired <- (eff:eff-map reverse (eff:ref-get log-ref)))
            (fin-order    <- (eff:eff-map reverse (eff:ref-get cb-ref)))

            (eff:eff-succeed
             (and (== events-fired
                      (make-list "ApplicationCreated" "NewRequest" "BeforeTraversal"
                                 "ContextFound" "BeforeRender" "NewResponse"))
                  (== fin-order (make-list "fin2" "fin1"))
                  (%header-has? (ring:response-headers resp) "x-order" "first")
                  (%header-has? (ring:response-headers resp) "x-order-2" "second"))))))
    (== (eff:run-effect-sync prog Unit) (eff:Succeeded True))))

;; ---------------------------------------------------------------------------
;; Group 6: Pluggable Renderers, `override-renderer`, `BeforeRender`, & `mer-html`
;; ---------------------------------------------------------------------------

(eff:def-fn test-renderers-and-mer-html ((budget-plist :raw) -> :bool)
  (%with-live-mer-runtime
   budget-plist
   (do
     ;; 1. Custom renderer + duplicate rejection + override-renderer + BeforeRender globals
     (let base-reg = (mer:default-renderer-registry))
     (let custom-ren =
       (mer:named-renderer
        :name :card
        :fn (fn (inp) (Ok (ring:response :status 200 :body (eff:cat "v1:" (mer:renderer-input-value inp)))))))
     (reg1 <- (eff:eff-from-result (mer:registry-add-renderer base-reg custom-ren)))
     (let dup-rejected =
       (match (mer:registry-add-renderer reg1 custom-ren)
         ((Err (mer:HttpConflict _)) True)
         (_ False)))
     (let override-ren =
       (mer:named-renderer
        :name :card
        :fn (fn (inp)
              (let ((site (match (mer:renderer-input-globals inp)
                            ((Cons (Tuple k v) _) (eff:cat k "=" v))
                            ((Nil) "none"))))
                (Ok (ring:response :status 200 :body (eff:cat "v2:" (mer:renderer-input-value inp) ":" site)))))))
     (reg2 <- (eff:eff-from-result (mer:registry-override-renderer reg1 override-ren)))
     (let br-sub =
       (mer:subscriber
        :event :before-render :name :inject-site
        :handler (fn (ev)
                   (match ev
                     ((mer:BeforeRenderEvent _ _ bag)
                      (eff:eff-sync (fn () (dsl::%before-render-set! bag "site" "MER"))))
                     (_ (eff:eff-unit))))))
     (let req =
       (mer:mer-req :get "/" :id 1 :route-id 1 :route :r :nonce "nonce-1"
                :headers ((:accept "text/html;q=0.4, application/json;q=0.9"))))
     (rendered-resp <-
       (mer:render-with-before-render
        reg2 (singleton br-sub) req "card" (mer:renderer-input :value "hello")))
     (let render-ok =
       (and dup-rejected
            (== (ring:response-body-string rendered-resp) (Ok "v2:hello:site=MER"))))

     ;; 2. ResponseAdapter + RFC 9110 negotiate-representation
     (let adapter =
       (mer:response-adapter :name "int->text" :convert (fn (n) (Ok (ring:response :status 200 :body (eff:i64->string n))))))
     (adapted <- (mer:adapt-to-response adapter (the I64 99)))
     (rep     <- (mer:negotiate-representation
                  req
                  (make-list (srv:media-rep "text/html"        :tag "html")
                             (srv:media-rep "application/json" :tag "json"))))
     (let adapter-neg-ok =
       (and (== (ring:response-body-string adapted) (Ok "99"))
            (== (srv:media-representation-tag rep) "json")))

     ;; 3. `mer-html`: typed `html:html-frag` + Datastar v1 SSE elements & typed JsonEncode signals (0-cap)
     (html-resp <-
       (mhtml:render-html-response
        200
        (html:html-frag
          (:article :data-slot "card"
            (:h1 "Safe <script> & MER")))))
     (ds-patch <-
       (mhtml:render-datastar-patch-response
        "#box" mhtml:DatastarOuter
        (html:html-frag (:div :id "box" "Patched"))))
     (ds-sigs <-
       (mhtml:render-datastar-signals-response
        (MerSignalPayload 7 "orders" True)))
     (let html-ok =
       (match (do
                (h <- (ring:response-body-string html-resp))
                (p <- (ring:response-body-string ds-patch))
                (s <- (ring:response-body-string ds-sigs))
                (Ok (and (eff:str-contains? h "Safe &lt;script&gt; &amp; MER")
                         (not (eff:str-contains? h "<script>"))
                         (eff:str-contains? p "event: datastar-patch-elements")
                         (eff:str-contains? s "event: datastar-patch-signals")
                         (eff:str-contains? s "\"count\":7"))))
         ((Ok ok?) ok?)
         ((Err _) False)))

     (eff:eff-succeed (and render-ok adapter-neg-ok html-ok)))))

;; ---------------------------------------------------------------------------
;; Group 7: Pyramid 2.0 `ISecurityPolicy` + `ACLHelper` + Live DB TOCTOU +
;;          Live `PrincipalRole` ACL Matching + Header & Form-Body CSRF + Sessions
;; ---------------------------------------------------------------------------

(eff:def-fn test-security-acl-csrf-and-sessions ((budget-plist :raw) (db-url :string) -> :bool)
  (%with-live-mer-runtime
   budget-plist
   (sql:with-pool-spec (pool :url db-url :connections 4 :mvcc cl:t)
     (eff:eff-map-error
      (fn (e) (sql:SqlProtocolError (mer:mer-error-message e)))
      (do
        ;; 1. Pure Pyramid ACLHelper lineage & principals-allowed-by-permission
        (let parent-res =
          (mer:boxed-resource
           :name "docs"
           :acl ((:allow (:role :editor) "doc:edit")
                 (:allow (:role :admin)  :all))))
        (let child-res =
          (mer:boxed-resource
           :name "locked" :parent parent-res
           :acl ((:deny :everyone "doc:edit"))))
        (let role-only-res =
          (mer:boxed-resource
           :name "barista-counter"
           :acl ((:allow (:role :barista) "barista:counter"))))
        (let acl-ok =
          (and (mer:acl-allowed?
                (mer:acl-permits-lineage? parent-res (singleton (mer:PrincipalRole "editor")) "doc:edit"))
               (not (mer:acl-allowed?
                     (mer:acl-permits-lineage? child-res (singleton (mer:PrincipalRole "editor")) "doc:edit")))
               (== (eff:list-count (mer:principals-allowed-by-permission parent-res "doc:edit")) 2)))

        ;; 2. Live `identity_rs` + `IdentitySecurityPolicy`
        (eff:eff-map-error
         (fn (e) (mer:HttpInternalServerError (id:identity-error-message e)))
         (id:identity-init-with-key-string pool "abcdef0123456789abcdef0123456789"))
        (uid <- (eff:eff-map-error
                 (fn (e) (mer:HttpInternalServerError (id:identity-error-message e)))
                 (id:identity-signup "barista@mer.test" "Str0ng!Pass#2026")))
        (policy <- (eff:eff-from-result (mer:identity-security-policy-from-budget budget-plist)))
        (let anon-req = (mer:mer-req :post "/login" :id 1 :route-id 1 :route :login :nonce "nonce-1" :context parent-res))
        (rem-hdrs <- (mer:policy-remember policy anon-req "barista@mer.test" "Str0ng!Pass#2026"))
        (let cookie-val = (mer:first-set-cookie-pair rem-hdrs))
        (let authed-req =
          (mer:mer-req :post "/orders/advance" :id 1 :route-id 1 :route :order :nonce "nonce-1" :context parent-res
                   :headers ((:cookie cookie-val)
                             (:host "cafe.mer.test")
                             (:origin "https://cafe.mer.test"))))

        ;; Unprivileged signup -> denied live DB permission & denied role-based ACL
        (auth-ctx0       <- (mer:policy-identity policy authed-req))
        (let rev0 = (eff:opt-or 0 (map id:auth-ctx-policy-revision auth-ctx0)))
        (uid-opt         <- (mer:policy-authenticated-userid policy authed-req))
        (before-grant    <- (mer:has-permission policy authed-req parent-res "orders:advance"))
        (role-acl-before <- (mer:has-permission policy authed-req role-only-res "barista:counter"))

        ;; Grant live DB role claim -> policy_revision bumps -> stale rev0 rejected (TOCTOU!)
        ;; AND live uppercase DB role "BARISTA" matches lowercase `(PrincipalRole "barista")` in ACL!
        (eff:eff-map-error
         (fn (e) (mer:HttpInternalServerError (id:identity-error-message e)))
         (id:identity-grant-role-claim uid "barista" "orders:advance"))
        (stale-check <- (id:identity-check-permission cookie-val "orders:advance" rev0))
        (let toctou-ok =
          (match stale-check ((Err e) (id:identity-error-conflict? e)) ((Ok _) False)))
        (after-grant    <- (mer:has-permission policy authed-req parent-res "orders:advance"))
        (role-acl-after <- (mer:has-permission policy authed-req role-only-res "barista:counter"))
        (eff-principals <- (mer:policy-effective-principals policy authed-req))
        (let live-role-acl-ok =
          (and (not (mer:acl-allowed? role-acl-before))
               (mer:acl-allowed? role-acl-after)
               (eff:opt-some? (eff:find-by (fn (p) (== p (mer:PrincipalRole "barista"))) eff-principals))))

        ;; 3. Method+URI-bound CSRF (header + form-urlencoded body) & `protected-mutating-view`
        (csrf-tok <- (mer:get-csrf-token authed-req "POST" "/orders/advance"))
        (let csrf-req =
          (mer:mer-req :post "/orders/advance" :id 1 :route-id 1 :route :order :nonce "nonce-1" :context parent-res
                   :headers ((:cookie cookie-val)
                             (:host "cafe.mer.test")
                             (:origin "https://cafe.mer.test")
                             (:x-csrf-token csrf-tok))))
        (let bad-origin-req =
          (mer:mer-req :post "/orders/advance" :id 1 :route-id 1 :route :order :nonce "nonce-1" :context parent-res
                   :headers ((:cookie cookie-val)
                             (:host "cafe.mer.test")
                             (:origin "https://evil.example")
                             (:x-csrf-token csrf-tok))))
        (enc-csrf <- (eff:eff-map-error
                      (fn (e) (mer:HttpInternalServerError (srv:server-error-message e)))
                      (eff:eff-from-result (srv:server-encode-url-part srv:UrlPartQuery csrf-tok))))
        (let form-csrf-req =
          (mer:mer-req :post "/orders/advance" :id 1 :route-id 1 :route :order :nonce "nonce-1" :context parent-res
                   :headers ((:cookie cookie-val)
                             (:host "cafe.mer.test")
                             (:origin "https://cafe.mer.test")
                             (:content-type "application/x-www-form-urlencoded"))
                   :body (eff:octets-from-string (eff:cat "item=espresso&csrf_token=" enc-csrf))))
        (let bad-form-csrf-req =
          (mer:mer-req :post "/orders/advance" :id 1 :route-id 1 :route :order :nonce "nonce-1" :context parent-res
                   :headers ((:cookie cookie-val)
                             (:host "cafe.mer.test")
                             (:origin "https://cafe.mer.test")
                             (:content-type "application/x-www-form-urlencoded"))
                   :body "item=espresso&csrf_token=invalid-token"))
        (csrf-opts <- (eff:eff-from-result (mer:csrf-options :header "X-CSRF-Token" :check-origin cl:t)))
        (let protected-view =
          (mer:protected-mutating-view
           csrf-opts
           (fn (_r grant) (eff:eff-succeed (ring:response :status 200 :body (id:protected-request-uri grant))))))
        (csrf-ok-resp      <- (protected-view csrf-req))
        (csrf-bad-exit     <- (eff:eff-exit (protected-view bad-origin-req)))
        (form-csrf-ok-resp <- (protected-view form-csrf-req))
        (form-csrf-bad     <- (eff:eff-exit (protected-view bad-form-csrf-req)))
        ;; RFC 3986 IPv6 same-origin check via Rust (`[::1]:8443` ok, userinfo `@` rejected)
        (let ipv6-ok-req =
          (mer:mer-req :post "/orders/advance" :id 1 :route-id 1 :route :order :nonce "nonce-1" :context parent-res
                   :headers ((:host "[::1]:8443") (:origin "https://[::1]:8443"))))
        (let ipv6-userinfo-req =
          (mer:mer-req :post "/orders/advance" :id 1 :route-id 1 :route :order :nonce "nonce-1" :context parent-res
                   :headers ((:host "[::1]:8443") (:origin "https://evil@[::1]:8443"))))
        (ipv6-ok-exit   <- (eff:eff-exit (mer:check-csrf-origin ipv6-ok-req)))
        (ipv6-user-exit <- (eff:eff-exit (mer:check-csrf-origin ipv6-userinfo-req)))
        (let csrf-ok =
          (and (== (ring:response-body-string csrf-ok-resp) (Ok "/orders/advance"))
               (eff:exit-failed? csrf-bad-exit)
               (== (ring:response-body-string form-csrf-ok-resp) (Ok "/orders/advance"))
               (eff:exit-failed? form-csrf-bad)
               (eff:exit-succeeded? ipv6-ok-exit)
               (eff:exit-failed? ipv6-user-exit)))

        ;; 4. Encrypted Cookie Sessions + Flash + FIFO response callback
        (sess-fac <- (eff:eff-from-result (mer:mer-session-factory-from-budget budget-plist)))
        (let s-req1 = (mer:mer-req :post "/f" :id 1 :route-id 1 :route :f :nonce "nonce-1"))
        (sess1 <- (eff:eff-from-result (mer:request-session sess-fac s-req1)))
        (mer:session-flash sess1 "Order queued")
        (let committed-resp = (mer:run-response-callbacks s-req1 (ring:response :status 200 :body "ok")))
        (let flash-cookie = (mer:first-set-cookie-pair (ring:response-headers committed-resp)))
        (let s-req2 =
          (mer:mer-req :get "/f" :id 1 :route-id 1 :route :f :nonce "nonce-1"
                   :headers ((:cookie flash-cookie))))
        (sess2  <- (eff:eff-from-result (mer:request-session sess-fac s-req2)))
        (peeked <- (mer:session-peek-flash sess2))
        (popped <- (mer:session-pop-flash sess2))

        ;; Unrelated/stale host cookie from browser must return None (never 401 on public pages)
        (let foreign-req =
          (mer:mer-req :get "/f" :id 1 :route-id 1 :route :f :nonce "nonce-1"
                   :headers ((:cookie "other_localhost_cookie=stale_value"))))
        (foreign-sess <- (eff:eff-from-result (mer:request-session sess-fac foreign-req)))
        (foreign-pop  <- (mer:session-pop-flash foreign-sess))

        ;; Separate live login session invalidated via `mer:session-invalidate`
        (rem-hdrs2 <- (mer:policy-remember policy anon-req "barista@mer.test" "Str0ng!Pass#2026"))
        (let cookie-val2 = (mer:first-set-cookie-pair rem-hdrs2))
        (let s-req3 =
          (mer:mer-req :post "/logout" :id 1 :route-id 1 :route :logout :nonce "nonce-1"
                   :headers ((:cookie cookie-val2))))
        (sess3 <- (eff:eff-from-result (mer:request-session sess-fac s-req3)))
        (mer:session-invalidate sess3)
        (let sess-ok = (and (== peeked (Some "Order queued"))
                            (== popped (Some "Order queued"))
                            (== foreign-pop None)
                            (mer:session-invalidated? sess3)))

        ;; 5. Forget revokes live DB session
        (mer:policy-forget policy authed-req)
        (post-forget <- (mer:policy-identity policy authed-req))

        (eff:eff-succeed
         (and acl-ok
              (== uid-opt (Some uid))
              (not (mer:acl-allowed? before-grant))
              toctou-ok
              (mer:acl-allowed? after-grant)
              live-role-acl-ok
              csrf-ok
              sess-ok
              (not (eff:opt-some? post-forget)))))))))

;; ---------------------------------------------------------------------------
;; Group 8: `mer-db:tm-tween` & `mer-db:retry-tween` on Turso MVCC `BEGIN CONCURRENT`
;; ---------------------------------------------------------------------------

(eff:def-fn test-db-tm-and-retry-tweens ((budget-plist :raw) (db-url :string) -> :bool)
  (%with-live-mer-runtime
   budget-plist
   (sql:with-pool-spec (pool :url db-url :connections 4 :mvcc cl:t)
     (sql:migrate-up pool *mer-test-migrations*)
     (eff:eff-map-error
      (fn (e) (sql:SqlProtocolError (mer:mer-error-message e)))
      (do
        (db-cfg <- (eff:eff-from-result (mdb:db-config :pool pool :tx-mode :concurrent :retry-max-attempts 3 :read-only-safe-methods cl:t)))
        (let stack = (make-list (mdb:retry-tween db-cfg) (mdb:tm-tween db-cfg)))

        ;; 1. Route NOT calling request-dbsession performs zero DB work
        (let noop-handler =
          (mer:compose-tweens stack (fn (_) (eff:eff-succeed (ring:response :status 200 :body "no-db")))))
        (r-noop <- (noop-handler (mer:mer-req :get "/health" :id 1 :route-id 1 :route :health :nonce "nonce-1")))

        ;; 2. Commit on Succeeded + reification returns identical tx within same request
        (let commit-handler =
          (mer:compose-tweens
           stack
           (fn (req)
             (do
               (tx1 <- (mdb:request-dbsession db-cfg req))
               (tx2 <- (mdb:request-dbsession db-cfg req))
               (eff:eff-map-error mdb:sql-error->mer-error
                                  (sql:tx-exec tx1 %insert-mer-order :code "ORD-COMMIT" :cents (the I64 550)))
               (eff:eff-succeed
                (ring:response :status 200 :body (if (== (sql:sql-tx-id tx1) (sql:sql-tx-id tx2))
                                                     "same-tx" "diff-tx")))))))
        (r-commit <- (commit-handler (mer:mer-req :post "/orders" :id 1 :route-id 1 :route :ord :nonce "nonce-1")))

        ;; 3. Async rollback on Failed (row MUST NOT survive!)
        (let rollback-handler =
          (mer:compose-tweens
           stack
           (fn (req)
             (do
               (tx <- (mdb:request-dbsession db-cfg req))
               (eff:eff-map-error mdb:sql-error->mer-error
                                  (sql:tx-exec tx %insert-mer-order :code "ORD-ROLLBACK" :cents (the I64 999)))
               (eff:eff-fail (mer:HttpBadRequest "intentional rollback"))))))
        (rb-exit <- (eff:eff-exit
                     (rollback-handler (mer:mer-req :post "/orders" :id 1 :route-id 1 :route :ord :nonce "nonce-1"))))

        ;; 4. Typed MVCC conflict retried up to retry-max-attempts (3), clearing stale tx!
        (mvcc-attempts <- (eff:ref-make (the I64 0)))
        (let mvcc-handler =
          (mer:compose-tweens
           stack
           (fn (req)
             (do
               (n  <- (eff:ref-modify mvcc-attempts (fn (x) (Tuple (+ x 1) (+ x 1)))))
               (tx <- (mdb:request-dbsession db-cfg req))
               (if (< n 3)
                   (eff:eff-fail (mer:HttpMvccConflict "simulated write conflict"))
                   (do
                     (eff:eff-map-error mdb:sql-error->mer-error
                                        (sql:tx-exec tx %insert-mer-order :code "ORD-RETRIED" :cents (the I64 775)))
                     (eff:eff-succeed (ring:response :status 200 :body "retried-ok"))))))))
        (r-mvcc     <- (mvcc-handler (mer:mer-req :post "/orders" :id 1 :route-id 1 :route :ord :nonce "nonce-1")))
        (mvcc-tries <- (eff:ref-get mvcc-attempts))

        ;; 5. Typed CommitOutcomeUnknown MUST NEVER be retried (runs EXACTLY 1 time!)
        (unknown-attempts <- (eff:ref-make (the I64 0)))
        (let unknown-handler =
          (mer:compose-tweens
           stack
           (fn (_req)
             (do
               (eff:ref-update unknown-attempts (fn (x) (+ x 1)))
               (eff:eff-fail (mer:HttpCommitOutcomeUnknown "ambiguous"))))))
        (unk-exit  <- (eff:eff-exit
                       (unknown-handler (mer:mer-req :post "/orders" :id 1 :route-id 1 :route :ord :nonce "nonce-1"))))
        (unk-tries <- (eff:ref-get unknown-attempts))

        ;; Verify DB contains ONLY ORD-COMMIT and ORD-RETRIED (count == 2)
        (final-count <-
          (eff:eff-map-error mdb:sql-error->mer-error
                             (sql:with-tx pool (fn (tx) (sql:tx-query-one tx %count-mer-orders)))))

        (eff:eff-succeed
         (and (== (ring:response-body-string r-noop) (Ok "no-db"))
              (== (ring:response-body-string r-commit) (Ok "same-tx"))
              (eff:exit-failed? rb-exit)
              (== (ring:response-body-string r-mvcc) (Ok "retried-ok"))
              (== mvcc-tries 3)
              (eff:exit-failed? unk-exit)
              (== unk-tries 1)
              (== final-count 2))))))))

;; ---------------------------------------------------------------------------
;; Group 9: `mer-i18n` (RFC 9110 `q=`-Weighted Negotiation + HtmlSink),
;;          `mer:settings-spec`, Static Views, & `mer-vite` Cache Buster
;; ---------------------------------------------------------------------------

(eff:def-fn test-i18n-settings-static-and-vite ((budget-plist :raw) (static-dir :string) -> :bool)
  (let ((web-cap (eff:budget-cap :web budget-plist)))
    (%with-live-mer-runtime
     budget-plist
     (do
       ;; 1. Configure Layer-1 web + Vite manifest + PinnedCatalog i18n
       (web-cfg <- (eff:eff-from-result
                    (web:web-security-config
                     :flags (:csp-nonce :etag)
                     :max-body (eff:bytes 1 mb)
                     :csp "default-src 'self'; script-src 'self' 'nonce'"
                     :static-dir static-dir
                     :default-locale "en-US")))
       (web:web-configure web-cfg)
       (web:web-load-vite-manifest static-dir)
       (web:register-i18n-catalog *mer-test-i18n-catalog*)

       ;; 2. `mer-i18n`: Localizer, TranslationString, pluralize, `html:render-html`, RFC 9110 q=, hreflang
       (let req-fr =
         (mer:mer-req :get "/fr/menu"
                  :id 1 :route-id 1 :route :home
                  :headers ((:host "cafe.mer.test") (:accept-language "fr-FR,en-US;q=0.5"))
                  :locale "fr-FR"))
       (let loc = (mi18n:request-localizer req-fr))
       (let explicit-loc = (mi18n:localizer :locale :fr-FR :accept-language "en-US;q=0.1, fr-FR;q=0.9"))
       (tr-welcome  <- (mi18n:localizer-translate loc (mi18n:translation-string :welcome)))
       (tr-explicit <- (mi18n:localizer-translate explicit-loc (mi18n:translation-string :welcome)))
       (tr-pl1      <- (mi18n:localizer-pluralize loc "item-one" "item-many" 1))
       (tr-pl2      <- (mi18n:localizer-pluralize loc "item-one" "item-many" 5))
       (tr-xss      <- (mi18n:localizer-translate loc (mi18n:translation-string :xss-greeting)))
       (escaped-html <-
         (eff:eff-map-error
          (fn (e) (web:WebProtocolError (html:html-error-message e)))
          (html:render-html
            (:span (web:localized-text tr-xss)))))

       (let neg =
         (mi18n:locale-negotiator
          :default :en-US
          :map     ((:fr :fr-FR) (:fr-FR :fr-FR) (:en :en-US) (:en-US :en-US))
          :sources ((:header :x-app-locale) (:header :accept-language))))
       ;; RFC 9110 `q=`-weighted `Accept-Language` negotiation (higher q wins even when listed later!)
       (let req-q-fr =
         (mer:mer-req :get "/menu" :id 1 :route-id 1 :route :home :locale ""
                  :headers ((:host "cafe.mer.test")
                            (:accept-language "en-US;q=0.1, fr-FR;q=0.9"))))
       (let req-q-en =
         (mer:mer-req :get "/menu" :id 1 :route-id 1 :route :home :locale ""
                  :headers ((:host "cafe.mer.test")
                            (:accept-language "fr-FR;q=0.2, en-US;q=0.8"))))
       (let neg-ok =
         (and (== (mi18n:negotiate-request-locale neg req-fr) "fr-FR")
              (== (mi18n:negotiate-request-locale neg req-q-fr) "fr-FR")
              (== (mi18n:negotiate-request-locale neg req-q-en) "en-US")))

       (eff:eff-map-error
        (fn (e) (web:WebProtocolError (srv:server-error-message e)))
        (srv:server-register-route
         (srv:route-spec :id 1 :name :menu :pattern "/{lang}/menu" :method :get)))
       (hreflangs <-
         (eff:eff-map-error
          (fn (e) (web:WebProtocolError (srv:server-error-message e)))
          (mi18n:hreflang-links req-fr :menu :locales (:en :fr))))
       (let i18n-ok =
         (and (== (web:localized-text tr-welcome) "Bienvenue sur MER")
              (== (web:localized-text tr-explicit) "Bienvenue sur MER")
              (== (web:localized-text tr-pl1) "1 article")
              (== (web:localized-text tr-pl2) "Plusieurs articles")
              (eff:str-contains? escaped-html "&lt;script&gt;alert(1)&lt;/script&gt; &amp; MER-FR")
              (not (eff:str-contains? escaped-html "<script>"))
              neg-ok
              (== hreflangs
                  (make-list (mi18n:hreflang-link :lang :en :href "http://cafe.mer.test/en/menu")
                             (mi18n:hreflang-link :lang :fr :href "http://cafe.mer.test/fr/menu")))))

       ;; 3. `mer:settings-spec` + typed parsers + env fallback
       (settings   <- (eff:eff-map-error
                       (fn (_) (web:WebInvalidConfig "settings failed"))
                       (mer:settings-spec
                        :max-env-bytes web-cap
                        "app.name"  "MandrillMER"
                        "app.debug" "true"
                        "app.port"  "8080")))
       (s-name     <- (eff:eff-map-error (fn (_) (web:WebInvalidConfig "s-name"))
                                         (mer:setting-required settings "app.name")))
       (s-debug    <- (eff:eff-map-error (fn (_) (web:WebInvalidConfig "s-debug"))
                                         (mer:setting-bool settings "app.debug")))
       (s-port     <- (eff:eff-map-error (fn (_) (web:WebInvalidConfig "s-port"))
                                         (mer:setting-i64 settings "app.port")))
       (s-fallback <- (eff:eff-map-error (fn (_) (web:WebInvalidConfig "s-fallback"))
                                         (mer:setting-get-or settings "MANDRILL_UNSET_KEY_7731" "default-val")))
       (let settings-ok = (and (== s-name "MandrillMER") s-debug (== s-port 8080) (== s-fallback "default-val")))

       ;; 4. Static views (`FileRange`, `Cache-Control`, traversal/manifest rejection) + Vite CacheBuster
       (let static-spec = (mer:static-view :prefix "/static" :dir static-dir :max-age (eff:seconds 365 d) :immutable cl:t))
       (st-full <- (eff:eff-map-error
                    (fn (e) (web:WebProtocolError (mer:mer-error-message e)))
                    (mer:serve-static-request
                     static-spec (mer:mer-req :get "/static/assets/app-deadbeef.js" :id 1 :route-id 1 :nonce "nonce-1"))))
       (st-range <- (eff:eff-map-error
                     (fn (e) (web:WebProtocolError (mer:mer-error-message e)))
                     (mer:serve-static-request
                      static-spec (mer:mer-req :get "/static/assets/app-deadbeef.js" :id 1 :route-id 1 :nonce "nonce-1"
                                           :headers ((:range "bytes=0-6"))))))
       (st-trav-exit     <- (eff:eff-exit
                             (mer:serve-static-request
                              static-spec (mer:mer-req :get "/static/../secret.txt" :id 1 :route-id 1 :nonce "nonce-1"))))
       (st-manifest-exit <- (eff:eff-exit
                             (mer:serve-static-request
                              static-spec (mer:mer-req :get "/static/manifest.json" :id 1 :route-id 1 :nonce "nonce-1"))))

       (let vite-cb = (mvite:vite-cache-buster "/static"))
       (busted-url <- (mvite:cache-buster-resolve vite-cb "src/main.ts"))
       (let static-vite-ok =
         (and (== (ring:response-status st-full) 200)
              (%header-has? (ring:response-headers st-full)
                            "Cache-Control" "public, max-age=31536000, immutable")
              (== (ring:response-status st-range) 206)
              (== (ring:response-body-string st-range) (Ok "console"))
              (eff:exit-failed? st-trav-exit)
              (eff:exit-failed? st-manifest-exit)
              (== busted-url "/static/assets/app-deadbeef.js")))

       (eff:eff-succeed (and i18n-ok settings-ok static-vite-ok))))))

;; ---------------------------------------------------------------------------
;; Group 10 (Coalton Views & Deriver): Request-Bound `mer/dsl` + `with-test-db`
;; Zero `db-cfg` / `sess-fac` / `policy` threading!
;; ---------------------------------------------------------------------------

(mer:def-handler dsl-me-view ((req (mer:MerRequest Unit)))
  (authed? <- (dsl:authenticated? req))
  (:status 200 :body (if authed? "authed" "anon")))

(mer:def-handler dsl-login-view ((req (mer:MerRequest Unit)))
  (dsl:remember! req "dsl-barista@mer.test" "Str0ng!Pass#2026")
  (:status 200 :body "logged-in"))

(mer:def-handler dsl-flash-set-view ((req (mer:MerRequest Unit)))
  (dsl:flash! req "Saved via dsl")
  (:status 200 :body "flashed"))

(mer:def-handler dsl-flash-pop-view ((req (mer:MerRequest Unit)))
  (msg-opt <- (dsl:pop-flash req))
  (:status 200 :body (eff:opt-or "empty" msg-opt)))

(mer:def-handler dsl-create-order-view ((req (mer:MerRequest Unit)))
  (tx1 <- (dsl:dbsession req))
  (tx2 <- (dsl:dbsession req))
  (dsl:db-exec req %insert-mer-order :code "ORD-DSL" :cents (the I64 625))
  (:status 200 :body (if (== (sql:sql-tx-id tx1) (sql:sql-tx-id tx2)) "dsl-same-tx" "dsl-diff-tx")))

(mer:def-handler dsl-count-orders-view ((req (mer:MerRequest Unit)))
  (cnt <- (dsl:db-query-one req %count-mer-orders))
  (:status 200 :body (eff:cat "count=" (eff:i64->string cnt))))

(mer:def-handler dsl-vip-view ((_req (mer:MerRequest Unit)))
  (:status 200 :body "vip-ok"))

(mer:def-handler dsl-secret-view ((_req (mer:MerRequest Unit)))
  (:status 200 :body "secret-ok"))

(mer:def-handler ring-mw-echo-view ((req (mer:MerRequest Unit)))
  (let cid = (ring:get req :correlation-id "no-cid"))
  (let uname = (match (ring:get req :identity)
                 ((Some ctx) (id:auth-ctx-username ctx))
                 ((None)     "anon")))
  (:status 200 :headers (:x-seen-cid cid) :body (eff:cat "ring-mw:" uname)))

(mer:def-handler ring-mw-body-perm-view ((req (mer:MerRequest Unit)))
  (ctx <- (eff:eff-map-error mer:ring-error->mer-error (ring:require-permission req "ops:read")))
  (:status 200 :body (eff:cat "ring-body:" (id:auth-ctx-username ctx))))

(eff:def-fn grant-barista-ops-to-user ((uid :string) -> (eff:Effect mer:MerEnv id:IdentityError Unit))
  (id:identity-grant-role-claim (id:IdentityUserId uid) "barista" "ops:read"))

(mer:def-handler f4-otel-dsl-view ((req (mer:MerRequest Unit)))
  (let _ = req)
  (dsl:with-scope
   (fn (_sc)
     (do
       ;; Exercise all pure First-Imposition OTel `mer/dsl` exports
       (log-summary <-
         (dsl:with-span "mer.f4.root" :kind :server
           (dsl:log! :trace :target "mer.f4" "trace-msg-f4")
           (dsl:log! :debug :target "mer.f4" "debug-msg-f4")
           (dsl:log! :info  :target "mer.f4" "info-msg-f4")
           (dsl:log! :warn  :target "mer.f4" "warn-msg-f4")
           (dsl:log! :error :target "mer.f4" "error-msg-f4")
           (child-ok <-
             (dsl:with-span "mer.f4.child" :kind :internal
               (dsl:log! :info "child-span-info-f4")
               (eff:eff-succeed True)))
           (dsl:metric! :count :mer_f4_requests_total)
           (dsl:metric! :latency :mer_f4_latency_ms 12.5d0)
           (inflight <- (eff:eff-map-error dsl:into-mer-error (otel:otel-inflight-ops-parsed)))
           (logs <- (eff:eff-map-error dsl:into-mer-error (otel:otel-read-recent-logs)))
           (eff:eff-succeed
            (Tuple child-ok (Tuple (eff:list-count inflight) logs)))))
       ;; Exercise `mer/dsl` SQL `with-tx` + `with-savepoint`
       (env <- (eff:eff-ask))
       (db-count <-
         (match (mer:mer-env-sql-pool env)
           ((None) (eff:eff-fail (mer:HttpServiceUnavailable "missing sql pool")))
           ((Some pool)
            (eff:eff-map-error
             dsl:into-mer-error
             (dsl:with-tx
              pool
              (fn (tx)
                (do
                  (sql:tx-exec tx %insert-mer-order :code "ORD-F4-OUTER" :cents (the I64 100))
                  (dsl:with-savepoint
                   tx "sp_f4"
                   (fn (sp-tx)
                     (sql:tx-exec sp-tx %insert-mer-order :code "ORD-F4-SP" :cents (the I64 250))))
                  (sql:tx-query-one tx %count-mer-orders))))))))
       (match log-summary
         ((Tuple otel-ok (Tuple inflight-cnt recent-logs))
          (let ((has-info-log (eff:str-contains? recent-logs "info-msg-f4")))
            (eff:eff-succeed
             (ring:response :status 200
                            :body (eff:cat "otel=" (if otel-ok "t" "f")
                                           ";log=" (if has-info-log "t" "f")
                                           ";inflight>=0=" (if (>= inflight-cnt 0) "t" "f")
                                           ";db=" (eff:i64->string db-count)))))))))))

(mer:def-handler dsl-form-echo-view ((req (mer:MerRequest Unit)))
  (uname-opt <- (dsl:authenticated-username req))
  (pld       <- (dsl:req-body-params req))
  (let drink = (eff:opt-or "none" (eff:params-get "drink" pld)))
  (let rid = (ring:get req :request-id))
  (let streamed = (the (ring:RingResponse mer:MerEnv) (ring:response :already-streamed True)))
  (let flag-ok = (match (ring:response-body streamed) ((ring:BodyAlreadyStreamed) True) (_ False)))
  (:status 200
   :body (eff:cat "drink=" drink
                  ";user=" (eff:opt-or "anon" uname-opt)
                  ";rid>0=" (if (> rid 0) "t" "f")
                  ";streamed=" (if flag-ok "t" "f"))))

(mer:def-exception-handler dsl-not-found-view ((_req (mer:MerRequest Unit)) _err)
  (:status 404 :body "custom-404"))

(mer:def-exception-handler dsl-forbidden-view ((_req (mer:MerRequest Unit)) _err)
  (:status 403 :body "custom-403"))

(eff:def-fn dsl-ws-msg-fn
    ((conn-id U64) (text String)
     -> (eff:Effect mer:MerEnv mer:MerError Unit))
  (eff:eff-map-error (fn (e) (mer:HttpInternalServerError (srv:server-error-message e)))
                     (srv:server-ws-send-text conn-id (eff:cat "echo:" text))))

(eff:def-fn dsl-tag-deriver-fn
    ((_cfg (mer:ViewConfig mer:MerEnv Unit))
     (next ((mer:MerRequest Unit) -> (eff:Effect mer:MerEnv mer:MerError (ring:RingResponse mer:MerEnv))))
     -> ((mer:MerRequest Unit) -> (eff:Effect mer:MerEnv mer:MerError (ring:RingResponse mer:MerEnv))))
  (fn (req)
    (eff:eff-map (fn (resp) (ring:header resp "x-dsl-deriver" "wired"))
                 (next req))))

;;; Live Pyramid Hook Verification Fixtures (Group 16) ------------------------

(mer:def-acl-resource PyrCtx ((:tag :string))
  :name (.tag self)
  :acl  ((:allow :everyone :public)))

(eff:def-fn pyr-default-root (-> PyrCtx)
  (PyrCtx "app-root"))

(eff:def-fn pyr-custom-factory ((_req (mer:MerRequest PyrCtx)) -> (eff:Effect mer:MerEnv mer:MerError PyrCtx))
  (eff:eff-succeed (PyrCtx "route-factory-root")))

(coalton-toplevel
  (declare pyr-lang-pregenerator (Void -> mer:UrlPregenerator))
  (define (pyr-lang-pregenerator)
    (mer:url-pregenerator
     :name "pyr-lang"
     :fn (fn (_loc params opts)
           (Tuple (Cons (Tuple "lang" "fr-CA") params) opts)))))

(mer:def-request-method pyr-reified-stamp ((req (mer:MerRequest PyrCtx)) -> :string)
  :name :reified-stamp :reify True
  (let _ = req)
  (do
    (n <- (mer:runtime-counter-inc! "pyr-reify"))
    (eff:eff-succeed (eff:cat "stamp-" (eff:i64->string n)))))

(eff:def-fn pyr-audit-subscriber ((ev (mer:MerLifecycleEvent mer:MerEnv)) -> (eff:Effect mer:MerEnv mer:MerError Unit))
  (match ev
    ((mer:NewRequestEvent r)
     (eff:eff-sync (fn () (progn (mer:request-reified-set r "pyr:audited" (lisp (-> eff:RawVal) () "yes")) Unit))))
    (_ (eff:eff-unit))))

(mer:def-handler pyr-factory-view ((req (mer:MerRequest PyrCtx)))
  (let audited =
    (match (mer:request-reified-get req "pyr:audited")
      ((Some raw) (lisp (-> String) (raw) (cl:if (cl:stringp raw) raw "no")))
      ((None)     "no")))
  (:status 200 :body (eff:cat (.tag (mer:request-context req)) "|audit=" audited)))

(mer:def-handler pyr-gated-view ((req (mer:MerRequest PyrCtx)))
  (let _ = req)
  (:status 200 :body "gate-passed"))

(mer:def-handler pyr-reify-view ((req (mer:MerRequest PyrCtx)))
  (s1 <- (pyr-reified-stamp req))
  (s2 <- (pyr-reified-stamp req))
  (raw <- (mer:invoke-request-method req "reified_stamp"))
  (let s3 = (lisp (-> String) (raw) (cl:if (cl:stringp raw) raw "")))
  (:status 200 :body (eff:cat s1 "|" s2 "|" s3)))

(mer:def-handler pyr-pregen-view ((req (mer:MerRequest PyrCtx)))
  (p <- (mer:route-path req "pyr-locale" Nil))
  (:status 200 :body p))

(mer:def-exception-handler pyr-api-404 ((req (mer:MerRequest PyrCtx)) _err)
  (let _ = req)
  (:status 404 :body "pyr-api-404"))

(mer:def-exception-handler pyr-html-404 ((req (mer:MerRequest PyrCtx)) _err)
  (let _ = req)
  (:status 404 :body "pyr-html-404"))

(mer:def-exception-handler pyr-api-403 ((req (mer:MerRequest PyrCtx)) _err)
  (let _ = req)
  (:status 403 :body "pyr-api-403"))

(mer:def-exception-handler pyr-html-403 ((req (mer:MerRequest PyrCtx)) _err)
  (let _ = req)
  (:status 403 :body "pyr-html-403"))

(eff:def-fn test-subprocess-tween-cycle-proof (-> :bool)
  (let* ((spec (mtest:negative-proof
                :label "Negative Proof #11 (subprocess tween cycle)"
                :snippet "(cl:in-package #:cl-user)
                          (mer:def-app *subproc-cycle-app*
                            (:tweens
                              (:name :a :over :b)
                              (:name :b :over :a)))"
                :expected "Cycle detected in tween graph"))
         (outcome (mtest:run-negative-proof spec)))
    (and (mtest:proof-passed? outcome)
         (not (== (mtest:proof-exit-code outcome) 0)))))

;; Live MER CMS Extension Fixtures (Group 17 — Defect #3 end-to-end proof) ----

(eff:def-fn live-cms-ext (-> (Result cms:CmsError cms:CmsExtensionSpec))
  (do
    (art <- (cms:cms-resource
             :kind :articles :singular "Article" :plural "Articles"
             :permission-prefix :cms/articles :page-size 10
             :flags (:localized :public-seo)
             :sitemap (:enabled True :route-name "/sitemap-articles.xml")
             :form ((:section :main :title "Article"
                      (:field :title  :widget :text   :label "Title" :required True)
                      (:field :status :widget :select :label "Status" :default "draft"
                              :options (("draft" "Draft") ("published" "Published")))))))
    (cms:mer-extension "/admin/cms" (singleton art))))

(eff:def-fn live-cms-store (-> (cms:CmsStoreHandlers mer:MerEnv))
  (cms:store-handlers
   :list
   (fn (q)
     (eff:eff-succeed
      (cms:list-result
       :items (singleton (cms:list-row :id "art-1" :title "Live Mounted Article"
                                       :slug "live-mounted-article" :status :published))
       :query q)))
   :detail
   (fn (q)
     (eff:eff-succeed
      (cms:detail-result
       :id (cms:cms-detail-query-record-id q)
       :title "Live Mounted Article"
       :slug "live-mounted-article"
       :status :published
       :fields (cms:detail-fields (:summary "Summary" "Live mounted detail body")))))
   :command
   (fn (cmd)
     (let ((body (cms:command-payload-or cmd "")))
       (if (eff:str-contains? body "invalid=1")
           (eff:eff-fail (cms:CmsInvalidArg "Title is required"))
           (eff:eff-succeed
            (cms:command-result :record-id (eff:opt-or "art-2" (cms:cms-command-record-id cmd))
                                :redirect-path "/admin/cms/articles")))))))

(eff:def-fn auth-cookie-user-id ((cookie :string) -> (eff:Effect mer:MerEnv id:IdentityError :string))
  (eff:eff-map (fn (ctx) (id:identity-user-id-raw (id:auth-ctx-user-id ctx)))
               (id:identity-authenticate-cookie cookie)))

(eff:def-fn grant-cms-perms-to-user ((uid :string) -> (eff:Effect mer:MerEnv id:IdentityError Unit))
  (let ((user-id (id:IdentityUserId uid)))
    (do
      (_ <- (id:identity-grant-role-claim user-id "cms-editor" "cms:dashboard:view"))
      (_ <- (id:identity-grant-role-claim user-id "cms-editor" "cms:articles:view"))
      (_ <- (id:identity-grant-role-claim user-id "cms-editor" "cms:articles:create"))
      (_ <- (id:identity-grant-role-claim user-id "cms-editor" "cms:articles:edit"))
      (_ <- (id:identity-grant-role-claim user-id "cms-editor" "cms:articles:delete"))
      (eff:eff-unit))))

;;; ---------------------------------------------------------------------------
;;; Common Lisp Test Runner, Configurator 4-Phase Commit Tests, CLI Tests, &
;;; Compile-Time Negative Proof Suite (#10-#16, #19, #22, #23)
;;; ---------------------------------------------------------------------------

(defpackage #:mer-tests
  (:use #:cl)
  (:export #:run-all-mer-tests))

(in-package #:mer-tests)

(defconstant +mer-temp-nonce-bound+ 1000000)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defparameter *mer-test-budget*
    (effect-budget:verified-budget
     :memory               (effect:bytes 256 mb)
     :process-bytes        (effect:bytes 16 mb)
     :workers              2
     :max-concurrency      16
     :panic-message-bytes  (effect:bytes 256 b)
     :event-ring           (:capacity 64 :producers 8 :takers 2 :bytes (effect:bytes 2 mb))
     :tokio                (:blocking-admission 16)
     :error-detail-bytes   (effect:bytes 4 kb)
     :diagnostic-capacity  64
     :server-pct           38
     :html                 (:pct 10
                            :max-concurrent-streams 4
                            :max-concurrent-suspense 2
                            :max-boundaries-per-suspense 4
                            :max-prefix-bytes (effect:bytes 4 kb)
                            :max-suffix-bytes (effect:bytes 1 kb)
                            :max-chunk-bytes (effect:bytes 2 kb)
                            :max-sse-frame-bytes (effect:bytes 1 kb))
     :cms                  (:pct 10
                            :forms 4
                            :form-fields 32
                            :form-bytes (effect:bytes 4 kb)
                            :validation-results 4
                            :validation-issues 16
                            :validation-bytes (effect:bytes 2 kb)
                            :localized-drafts 4
                            :localized-draft-bytes (effect:bytes 4 kb)
                            :event-frames 8
                            :event-frame-bytes (effect:bytes 2 kb))
     :sql-pct              12
     :identity-pct         10
     :web-pct              10
     :otel-pct             5
     :tracing-pct          5)
    "Compile-time verified Phase 5 MER test budget checked against exact Rust demand calculators."))

(defun %assert-test (label passed)
  (unless passed
    (error "PHASE 5 MER TEST FAILED: ~A" label))
  (format t "  [PASS] ~A~%" label))

(defun %make-temp-dir (prefix)
  (let ((path (format nil "/tmp/~A-~D-~D/" prefix (get-universal-time) (random +mer-temp-nonce-bound+))))
    (ensure-directories-exist (merge-pathnames "sentinel" (pathname path)))
    path))

(defun %write-text-file (path content)
  (ensure-directories-exist path)
  (with-open-file (out path :direction :output :if-exists :supersede :if-does-not-exist :create
                            :external-format :utf-8)
    (write-string content out))
  path)

(defun %delete-file-if-exists (path)
  (when (probe-file path)
    (ignore-errors (delete-file path))))

(defun %setup-vite-fixture (verified-budget static-dir)
  "Populate a temporary static directory with a Rust `JsonWriter`-encoded Vite `manifest.json` and hashed JS asset."
  (let ((manifest-path (concatenate 'string static-dir "manifest.json"))
        (asset-path    (concatenate 'string static-dir "assets/app-deadbeef.js"))
        (manifest-json (coalton:call-coalton-function
                        #'mer-tests-ct:encode-mer-vite-manifest
                        verified-budget "src/main.ts" "assets/app-deadbeef.js" "main")))
    (%write-text-file asset-path "console.log('mer-phase5-vite');")
    (%write-text-file manifest-path manifest-json)
    (values manifest-path asset-path)))

(defun %response-cookie-pair (resp)
  "Extract the `name=value` cookie pair from RESP's `Set-Cookie` header via Rust `cookie::Cookie::parse`."
  (let ((raw (mer-testing:resp-header resp :set-cookie)))
    (if raw
        (coalton:call-coalton-function #'mer-tests-ct:extract-cookie-pair raw)
        "")))

;;; ---------------------------------------------------------------------------
;;; Configurator 4-Phase Commit + Introspector + Directives + Modules Test
;;; ---------------------------------------------------------------------------

(defun test-configurator-and-introspector ()
  "Verify 4-phase Configurator commit, `add-directive` via public `directive-add-permission!`,
data-driven `def-module` / `def-app`, `include-module` with `:prefix` (user module + D19 auth +
CMS extension), topological tween & deriver sorting, public `mer:introspector-*`, and
compile-time `mer:checked-route-url`."
  (eval '(mer:add-directive :mark-feature
           (lambda (state form)
             (when (second form)
               (mer:directive-add-permission! state (second form))))))
  (eval '(mer:def-module *mer-test-public-mod*
           (:route :menu-detail "/menu/{slug}" :get #'mer-tests-ct:dsl-me-view
                   :renderer :effect-html :public t)))
  (eval '(mer:def-app *mer-test-full-app*
           (:budget (list :server-bytes (effect:bytes 512 kb)
                          :cms-bytes    (effect:bytes 64 kb)))
           (:pipeline
             (:before        :security-headers)
             (:preconditions :etag-preconditions)
             (:after         (:compression :zstd t) (:set-header :x-app "mer"))
             (:on-exit       (:metrics :namespace "mer_test")))
           (:security
             :policy             :identity-policy
             :default-permission :authenticated)
           (:tweens
             (:name mer-db:retry-tween :over mer-db:tm-tween)
             (:name mer-db:tm-tween    :over mer:excview :under mer:ingress)
             (:name :audit-tween       :under mer:ingress :over mer-db:retry-tween))
           (:view-derivers
             (:name :telemetry-deriver :over :user-view :under :decorated))
           (:renderers
             (:custom-card :card-factory))
           (:override-renderers
             (:text :custom-text-factory))
           (:route :order-detail "/orders/{order_id}" :get #'mer-tests-ct:dsl-me-view
                   :renderer :custom-card :permission :orders-view)
           (:includes
             (:module *mer-test-public-mod*                  :prefix "/{lang}")
             (:module effect-server-identity:d19-auth-routes :prefix "/auth")
             (:module effect-cms:mer-extension               :prefix "/admin/cms"))
           (:mark-feature "custom:directive:perm")))
  (let* ((app           (mer:lookup-app '*mer-test-full-app*))
         (intro         (mer:app-introspector app))
         (tweens        (mer:introspector-tweens intro))
         (derivers      (mer:introspector-derivers intro))
         (routes        (mer:introspector-routes intro))
         (perms         (mer:introspector-permissions intro))
         (dirs          (mer:introspector-directives intro))
         (menu-route    (find "menu-detail" routes :key (lambda (r) (getf r :name)) :test #'string=))
         (login-route   (find "identity-login" routes :key (lambda (r) (getf r :name)) :test #'string=))
         (cms-route     (find "cms:dashboard" routes :key (lambda (r) (getf r :name)) :test #'string=))
         (url-expansion (macroexpand-1 '(mer:url-for req :order-detail :order_id "42"))))
    (and (mer:app-spec? app)
         (equal tweens '("INGRESS" "audit-tween" "mer-db:retry-tween" "mer-db:tm-tween" "EXCVIEW" "MAIN"))
         (= (length derivers) 9)
         (< (position "decorated" derivers :test #'string=)
            (position "telemetry-deriver" derivers :test #'string=))
         (< (position "telemetry-deriver" derivers :test #'string=)
            (position "user-view" derivers :test #'string=))
         menu-route  (string= (getf menu-route :pattern) "/{lang}/menu/{slug}")
         login-route (string= (getf login-route :pattern) "/auth/login")
         cms-route   (string= (getf cms-route :pattern) "/admin/cms")
         (member "mark-feature" dirs :test #'string=)
         (member "custom:directive:perm" perms :test #'string=)
         (consp url-expansion)
         (eq (first url-expansion) 'mer::%route-url-mer))))

;;; ---------------------------------------------------------------------------
;;; Request-Bound `mer/dsl` + Runtime `def-app` `:predicates` & `:view-derivers`
;;; + `mer-testing:with-test-db`
;;; ---------------------------------------------------------------------------

(defun test-request-bound-dsl-and-with-test-app (verified-budget db-url)
  "Exercise inline `(:route ...)` in `mer:def-app`, runtime `def-app` view `:predicates` and
`:view-derivers`, flat `mer-testing:with-test-db` with auto-wired Turso MVCC `:db` tween and
guaranteed 0-leak teardown, and request-bound `mer/dsl` helpers (`dbsession`, `db-exec`,
`db-query-one`, `flash!`, `pop-flash`, `authenticated?`, `remember!`)."
  (eval `(mer:def-app *mer-dsl-e2e-app*
           (:budget ',verified-budget)
           (:db :tx :concurrent :retries 3 :read-only-safe t)
           (:pipeline
             (:before :security-headers)
             (:after  (:set-header :x-mer-dsl "active")))
           (:security
             :policy             :from-budget
             :session            :from-budget
             :default-permission :authenticated)
           (:view-derivers
             (:name :x-dsl-deriver :over :user-view :under :decorated :fn #'mer-tests-ct:dsl-tag-deriver-fn))
           (:exceptions
             (:not-found #'mer-tests-ct:dsl-not-found-view)
             (:forbidden #'mer-tests-ct:dsl-forbidden-view))
           (:websocket :dsl-ws "/ws/dsl" :headers (:x-dsl-ws "ok") :on-message #'mer-tests-ct:dsl-ws-msg-fn)
           (:route :dsl-me        "/dsl/me"     :get  #'mer-tests-ct:dsl-me-view           :public t)
           (:route :dsl-login     "/dsl/login"  :post #'mer-tests-ct:dsl-login-view        :public t :csrf nil)
           (:route :dsl-flash-set "/dsl/flash"  :post #'mer-tests-ct:dsl-flash-set-view    :public t :csrf nil)
           (:route :dsl-flash-pop "/dsl/flash"  :get  #'mer-tests-ct:dsl-flash-pop-view    :public t)
           (:route :dsl-orders    "/dsl/orders" :post #'mer-tests-ct:dsl-create-order-view :public t :csrf nil)
           (:route :dsl-order-cnt "/dsl/orders" :get  #'mer-tests-ct:dsl-count-orders-view :public t)
           (:route :dsl-form      "/dsl/form"   :post #'mer-tests-ct:dsl-form-echo-view    :public t :csrf nil)
           (:route :dsl-secret    "/dsl/secret" :get  #'mer-tests-ct:dsl-secret-view       :permission :admin/only)
           (:route :dsl-vip       "/dsl/vip"    :get  #'mer-tests-ct:dsl-vip-view          :public t
                   :predicates ((:header (:x-mode "vip"))))))
  (let* ((app   (mer:lookup-app '*mer-dsl-e2e-app*))
         (intro (mer:app-introspector app))
         (ws-route (find "dsl-ws" (mer:introspector-routes intro)
                         :key (lambda (r) (getf r :name)) :test #'string=)))
    (assert (= (length (mer:introspector-routes intro)) 10))
    (assert (= (length (mer:introspector-views intro)) 10))
    (assert (find :not-found (mer-internal:mer-app-spec-exception-views app) :key (lambda (e) (getf e :kind))))
    (assert (find :forbidden (mer-internal:mer-app-spec-exception-views app) :key (lambda (e) (getf e :kind))))
    (assert (= (length (mer-internal:mer-app-spec-websockets app)) 1))
    (assert (and ws-route (plusp (logand (getf ws-route :flags) mandrill-ffi:+mandrill-route-flag-websocket+))))
    (mer-testing:with-test-db (client _pool app
                                      :db-path db-url
                                      :migrations mer-tests-ct:*mer-test-migrations*
                                      :identity-signing-key "abcdef0123456789abcdef0123456789")
      ;; Seed account cleanly via `test-login!` so `POST /dsl/login` can verify `dsl:remember!`
      (mer-testing:test-login! client "dsl-barista@mer.test" "Str0ng!Pass#2026" :signup t)

      ;; 1. Request-bound `authenticated?` / `authenticated-username` / `form-param` / `req-id`
      (let ((r-anon (mer-testing:test-get! client "/dsl/me")))
        (mer-testing:expect-http r-anon
                                 :status 200
                                 :headers '(:x-mer-dsl "active" :x-dsl-deriver "wired")
                                 :body "anon"))
      (let* ((r-login (mer-testing:test-post! client "/dsl/login"))
             (auth-cookie (%response-cookie-pair r-login)))
        (mer-testing:expect-http r-login :status 200 :body "logged-in")
        (assert (plusp (length auth-cookie)))
        (let ((r-authed (mer-testing:test-get! client "/dsl/me" :headers (list :cookie auth-cookie))))
          (mer-testing:expect-http r-authed :status 200 :body "authed"))
        (let ((r-form (mer-testing:test-post!
                       client "/dsl/form"
                       :headers (list :cookie auth-cookie
                                      :content-type "application/x-www-form-urlencoded")
                       :body "drink=cortado")))
          (mer-testing:expect-http r-form :status 200
                                   :body "drink=cortado;user=dsl-barista@mer.test;rid>0=t;streamed=t")))

      ;; 2. Runtime `def-app` view `:predicates`, `:view-derivers`, and declarative `:not-found` / `:forbidden`
      (let ((r-vip-ok (mer-testing:test-get! client "/dsl/vip" :headers '(:x-mode "vip")))
            (r-vip-no (mer-testing:test-get! client "/dsl/vip"))
            (r-forb   (mer-testing:test-get! client "/dsl/secret")))
        (mer-testing:expect-http r-vip-ok
                                 :status 200
                                 :headers '(:x-dsl-deriver "wired")
                                 :body "vip-ok")
        (mer-testing:expect-http r-vip-no :status 404 :body "custom-404")
        (mer-testing:expect-http r-forb   :status 403 :body "custom-403"))

      ;; 3. Request-bound `flash!` & `pop-flash` (empty -> push -> pop)
      (mer-testing:expect-http (mer-testing:test-get! client "/dsl/flash") :status 200 :body "empty")
      (let* ((r-flash (mer-testing:test-post! client "/dsl/flash"))
             (flash-cookie (%response-cookie-pair r-flash)))
        (mer-testing:expect-http r-flash :status 200 :body "flashed")
        (assert (plusp (length flash-cookie)))
        (mer-testing:expect-http
         (mer-testing:test-get! client "/dsl/flash" :headers (list :cookie flash-cookie))
         :status 200 :body "Saved via dsl"))

      ;; 4. Request-bound `dbsession` + `db-exec` + `db-query-one` via auto-wired `:db` MVCC tween
      (mer-testing:expect-http (mer-testing:test-post! client "/dsl/orders") :status 200 :body "dsl-same-tx")
      (mer-testing:expect-http (mer-testing:test-get!  client "/dsl/orders") :status 200 :body "count=1")
      t)))

;;; ---------------------------------------------------------------------------
;;; Compile-Time Negative Proofs (#10, #11, #12, #13, #14, #15, #16, #19, #22, #23)
;;; ---------------------------------------------------------------------------

(defun %expect-config-error (form expected-substring)
  (handler-case (progn (macroexpand-1 form) nil)
    (mer:mandrill-mer-config-error (e)
      (not (null (search expected-substring (mer:mer-config-error-diagnostic e)))))))

(defun %expect-url-error (form expected-substring)
  (handler-case (progn (macroexpand-1 form) nil)
    (mer:mandrill-mer-url-compile-error (e)
      (not (null (search expected-substring (mer:mer-url-error-diagnostic e)))))))

(defun test-negative-proofs-configurator-and-urls ()
  "Verify compile-time Negative Proofs #10, #11, #12, #13, #14, #16, #19, and #22."
  (eval '(mer:def-app *mer-neg16-url-fixture*
           (:route :neg16-order "/orders/{order_id}" :get)))
  (and
   ;; Negative Proof #10a: Duplicate route names at same include level
   (%expect-config-error
    '(mer:def-app *neg-10a*
       (:route :dup "/a" :get)
       (:route :dup "/b" :get))
    "Route conflict")
   ;; Negative Proof #10b: Conflicting `(method, normalized-pattern)` at same include level
   (%expect-config-error
    '(mer:def-app *neg-10b*
       (:route :item-by-id   "/items/{id}"   :get)
       (:route :item-by-slug "/items/{slug}" :get))
    "Route conflict")
   ;; Negative Proof #11: Cyclic tween graph
   (%expect-config-error
    '(mer:def-app *neg-11*
       (:tweens
         (:name :tween-a :over :tween-b)
         (:name :tween-b :over :tween-a)))
    "Cycle detected in tween graph")
   ;; Negative Proof #12: Cyclic view deriver ordering
   (%expect-config-error
    '(mer:def-app *neg-12*
       (:view-derivers
         (:name :drv-a :over :drv-b)
         (:name :drv-b :over :drv-a)))
    "Cycle detected in view derivers")
   ;; Negative Proof #13a: View referencing unknown route
   (%expect-config-error
    '(mer:def-app *neg-13a*
       (:route :home "/" :get)
       (:view :route :ghost-route :get #'mer-tests-ct:dsl-me-view :public t))
    "Unknown route")
   ;; Negative Proof #13b: View referencing unknown renderer
   (%expect-config-error
    '(mer:def-app *neg-13b*
       (:route :home "/" :get #'mer-tests-ct:dsl-me-view :renderer :bogus-renderer :public t))
    "Unknown renderer")
   ;; Negative Proof #14: View requiring permission with no `:security` policy
   (%expect-config-error
    '(mer:def-app *neg-14*
       (:route :admin "/admin" :get #'mer-tests-ct:dsl-me-view :permission :admin-access))
    "Missing ISecurityPolicy")
   ;; Negative Proof #16a/b/c: Reverse URL capture parameter & route checks
   (%expect-url-error '(mer:url-for req :neg16-order :wrong-param "42") "Unknown capture parameter")
   (%expect-url-error '(mer:url-for req :neg16-order) "Missing required capture parameter")
   (%expect-url-error '(mer:url-for req :nonexistent-route-999) "Unknown route")
   ;; Negative Proof #19a/b: Including `effect-cms:mer-extension` without enabled `:cms` budget
   (%expect-config-error
    '(mer:def-app *neg-19a*
       (:budget (list :server-bytes (effect:bytes 512 kb)))
       (:includes (:module effect-cms:mer-extension :prefix "/cms")))
    "Missing :cms budget")
   (%expect-config-error
    '(mer:def-app *neg-19b*
       (:budget (list :server-bytes (effect:bytes 512 kb) :cms (list :enabled nil)))
       (:includes (:module effect-cms:mer-extension :prefix "/cms")))
    "Missing :cms budget")
   ;; Negative Proof #22a/b: Invalid Layer-1 pipeline stage phase & duplicate conflict
   (%expect-config-error
    '(mer:def-app *neg-22a*
       (:pipeline (:before :compression)))
    "Invalid pipeline stage")
   (%expect-config-error
    '(mer:def-app *neg-22b*
       (:pipeline
         (:after :compression)
         (:after :compression)))
    "Conflicting pipeline stage")))

(defun test-negative-proofs-coalton-types ()
  "Verify Coalton 0.2 static Negative Proofs #15 (missing `ProtectedRequestGrant`)
and #23 (non-`Traversable` root passed to `traverse-typed-root`)."
  (let ((neg-15-ok
          (handler-case
              (let ((*package* (find-package '#:mer-tests-ct)))
                (eval
                 (read-from-string
                  "(cl:progn
                     (mer:def-handler %bad-mutating-handler ((_req (mer:MerRequest Unit)))
                       (:status 200 :body \"unprotected\"))
                     (eff:def-fn %bad-protected-wrap
                         ((req (mer:MerRequest Unit))
                          -> (eff:Effect mer:MerEnv mer:MerError (ring:RingResponse mer:MerEnv)))
                       ((mer:protected-mutating-view (mer:default-csrf-options) %bad-mutating-handler) req)))"))
                nil)
            (error (c)
              (let ((msg (string-upcase (princ-to-string c))))
                (not (null (or (search "TYPE MISMATCH" msg)
                               (search "UNIFY" msg)
                               (search "PROTECTEDREQUESTGRANT" msg))))))))
        (neg-23-ok
          (handler-case
              (let ((*package* (find-package '#:mer-tests-ct)))
                (eval
                 (read-from-string
                  "(eff:def-fn %bad-traverse-non-traversable
                       ((dummy NonTraversableDummy)
                        -> (eff:Effect mer:MerEnv mer:MerError (mer:TraversalOutcome NonTraversableDummy)))
                     (mer:traverse-typed-root dummy \"/a/b\"))"))
                nil)
            (error (c)
              (let ((msg (string-upcase (princ-to-string c))))
                (not (null (or (search "TRAVERSABLE" msg)
                               (search "UNKNOWN INSTANCE" msg)
                               (search "NO INSTANCE" msg)))))))))
    (and neg-15-ok neg-23-ok)))

(defun test-subprocess-negative-proof-runner ()
  "Verify `mer-testing:run-negative-proof` executes an isolated `sbcl --non-interactive --no-userinit`
subprocess compile check and verifies non-zero exit + expected diagnostic substring."
  (coalton:coalton (mer-tests-ct:test-subprocess-tween-cycle-proof)))

(defun test-mer-cli-explicit-commands (verified-budget db-url)
  "Verify explicit `mer-cli:migrate`, `mer-cli:migrate-down`, `mer-cli:seed`, and `mer-cli:serve`
(`:bind-addr \"127.0.0.1:0\" :shutdown-after-ready t`) with 0-leak teardown."
  (let ((seeded-pool-id nil)
        (bound-port nil))
    (eval `(mer:def-app *mer-cli-smoke-app*
             (:budget ',verified-budget)
             (:pipeline
               (:before :security-headers)
               (:after  (:set-header :x-cli-smoke "ok")))
             (:route :health "/health" :get #'mer-tests-ct:dsl-me-view :public t)))
    (mer-cli:migrate verified-budget db-url 'mer-tests-ct:*mer-test-migrations*)
    (mer-cli:cli-migrate-down verified-budget db-url 'mer-tests-ct:*mer-test-migrations* 0)
    (mer-cli:migrate verified-budget db-url 'mer-tests-ct:*mer-test-migrations*)
    (mer-cli:seed verified-budget db-url
                  (lambda (rt pool-id)
                    (declare (ignore rt))
                    (setf seeded-pool-id pool-id)
                    t))
    (setf bound-port (mer-cli:serve-app '*mer-cli-smoke-app*
                                    :bind-addr "127.0.0.1:0"
                                    :shutdown-after-ready t))
    (and (integerp seeded-pool-id) (plusp seeded-pool-id)
         (integerp bound-port) (plusp bound-port))))

;;; ---------------------------------------------------------------------------
;;; Unified Phase 5 Test Entrypoint (`mer-tests:run-all-mer-tests`)
;;; ---------------------------------------------------------------------------

(defun test-live-pyramid-hooks (verified-budget)
  "Verify every Pyramid Configurator hook runs LIVE at runtime:
   1. Per-route `:factory` overriding app `:root-context`
   2. Per-route `:pregenerator` auto-filling reverse URL capture params
   3. Per-route `:route-predicates` gating route match -> `404` -> MultiView `:exceptions`
   4. Subscriber `:predicates` (`:header`) filtering `NewRequest`
   5. User `(:request-methods ...)` + `def-request-method :reify True` (once-per-request memoization)
   6. MultiView `(:exceptions ...)` with RFC 9110 `:accept` predicates & typed `:context` matching."
  (eval `(mer:def-app *mer-pyramid-hooks-app*
           (:budget ',verified-budget)
           (:root-context mer-tests-ct:pyr-default-root)
           (:security :policy :from-budget :session :from-budget)
           (:request-methods mer-tests-ct:pyr-reified-stamp)
           (:subscribers
             (:new-request mer-tests-ct:pyr-audit-subscriber
              :predicates ((:header (:x-audit "1")))))
           (:exceptions
             (:not-found mer-tests-ct:pyr-api-404  :accept "application/json")
             (:not-found mer-tests-ct:pyr-html-404)
             (:forbidden mer-tests-ct:pyr-api-403  :accept "application/json")
             (:forbidden mer-tests-ct:pyr-html-403))
           (:route :pyr-default "/pyr/default" :get mer-tests-ct:pyr-factory-view :public t)
           (:route :pyr-factory "/pyr/factory" :get mer-tests-ct:pyr-factory-view :public t
                   :factory mer-tests-ct:pyr-custom-factory :context "PyrCtx")
           (:route :pyr-gated   "/pyr/gated"   :get mer-tests-ct:pyr-gated-view   :public t
                   :route-predicates ((:header (:x-gate "open"))))
           (:route :pyr-reify   "/pyr/reify"   :get mer-tests-ct:pyr-reify-view   :public t)
           (:route :pyr-locale  "/{lang}/shop" :get mer-tests-ct:pyr-pregen-view  :public t
                   :pregenerator mer-tests-ct:pyr-lang-pregenerator)
           (:route :pyr-secret  "/pyr/secret"  :get mer-tests-ct:pyr-gated-view   :permission :admin/only)))
  (let* ((app   (mer:lookup-app '*mer-pyramid-hooks-app*))
         (intro (mer:app-introspector app)))
    (assert (= (length (mer:introspector-request-methods intro)) 1))
    (assert (mer-internal:route-has-pregenerator-p :pyr-locale))
    (mer-testing:with-test-app (client app)
      ;; 1. App root context vs per-route :factory + subscriber :predicates (:header :x-audit "1")
      (mer-testing:expect-http (mer-testing:test-get! client "/pyr/default")
                               :status 200 :body "app-root|audit=no")
      (mer-testing:expect-http (mer-testing:test-get! client "/pyr/factory" :headers '(:x-audit "1"))
                               :status 200 :body "route-factory-root|audit=yes")
      ;; 2. Per-route :route-predicates + MultiView :exceptions (JSON vs HTML by Accept)
      (mer-testing:expect-http (mer-testing:test-get! client "/pyr/gated" :headers '(:x-gate "open"))
                               :status 200 :body "gate-passed")
      (mer-testing:expect-http (mer-testing:test-get! client "/pyr/gated")
                               :status 404 :body "pyr-html-404")
      (mer-testing:expect-http (mer-testing:test-get! client "/pyr/gated" :headers '(:accept "application/json"))
                               :status 404 :body "pyr-api-404")
      (mer-testing:expect-http (mer-testing:test-get! client "/pyr/secret")
                               :status 403 :body "pyr-html-403")
      (mer-testing:expect-http (mer-testing:test-get! client "/pyr/secret" :headers '(:accept "application/json"))
                               :status 403 :body "pyr-api-403")
      ;; 3. Request method :reify True computes ONCE per request, fresh on next request
      (mer-testing:expect-http (mer-testing:test-get! client "/pyr/reify")
                               :status 200 :body "stamp-1|stamp-1|stamp-1")
      (mer-testing:expect-http (mer-testing:test-get! client "/pyr/reify")
                               :status 200 :body "stamp-2|stamp-2|stamp-2")
      ;; 4. Route-attached :pregenerator auto-fills :lang -> /fr-CA/shop
      (mer-testing:expect-http (mer-testing:test-get! client "/en-US/shop")
                               :status 200 :body "/fr-CA/shop")))
  t)

(defun test-live-cms-mer-extension (verified-budget db-url)
  "End-to-end HTTP CRUD, RBAC, CSRF, Datastar SSE, 422 rehydration, and Sitemap XML proof
   for `(:includes (:module cms:mer-extension :prefix \"/admin/cms\" :extension ... :store ...))`."
  (eval `(mer:def-app *mer-live-cms-app*
           (:budget ',verified-budget)
           (:security :policy :identity-policy)
           (:includes
             (:module effect-cms:mer-extension
              :prefix "/admin/cms"
              :extension mer-tests-ct:live-cms-ext
              :store mer-tests-ct:live-cms-store))))
  (let ((app (mer:lookup-app '*mer-live-cms-app*)))
    (mer-testing:with-test-db (client _pool app
                                      :db-path db-url
                                      :migrations mer-tests-ct:*mer-test-migrations*
                                      :identity-signing-key "abcdef0123456789abcdef0123456789")
      ;; 1. Public sitemap works without authentication
      (let ((sm (mer-testing:test-get! client "/admin/cms/sitemap.xml"
                                       :headers '(:host "roastlog.test"))))
        (mer-testing:expect-http sm :status 200)
        (assert (search "<sitemapindex" (mer-testing:resp-body sm)))
        (assert (search "roastlog.test/sitemap-articles.xml" (mer-testing:resp-body sm))))
      ;; 2. Unauthenticated access to CMS admin routes fails closed (401/403)
      (assert (member (mer-testing:resp-status (mer-testing:test-get! client "/admin/cms")) '(401 403)))
      (assert (= (mer-testing:resp-status (mer-testing:test-get! client "/admin/cms/articles")) 401))
      ;; 3. Authenticated user WITHOUT CMS permissions is denied (403)
      (let* ((cookie (mer-testing:test-login! client "cms-editor@mer.test" "Str0ng!Pass#2026" :signup t))
             (uid (mer-testing:test-call client #'mer-tests-ct:auth-cookie-user-id cookie)))
        (assert (= (mer-testing:resp-status
                    (mer-testing:test-get! client "/admin/cms/articles" :headers (list :cookie cookie)))
                   403))
        ;; 4. Grant synced CMS permissions -> live DB TOCTOU immediately allows full CRUD
        (mer-testing:test-call client #'mer-tests-ct:grant-cms-perms-to-user uid)
        ;; Dashboard
        (let ((dash (mer-testing:test-get! client "/admin/cms" :headers (list :cookie cookie))))
          (mer-testing:expect-http dash :status 200)
          (assert (search "CMS Dashboard" (mer-testing:resp-body dash)))
          (assert (search "Articles" (mer-testing:resp-body dash))))
        ;; Populated List + Datastar SSE search mode
        (let ((lst (mer-testing:test-get! client "/admin/cms/articles" :headers (list :cookie cookie)))
              (sse (mer-testing:test-get! client "/admin/cms/articles" :query "patch=replace"
                                          :headers (list :cookie cookie))))
          (mer-testing:expect-http lst :status 200)
          (assert (search "Live Mounted Article" (mer-testing:resp-body lst)))
          (mer-testing:expect-http sse :status 200)
          (assert (search "datastar-patch-elements" (mer-testing:resp-body sse))))
        ;; New Form renders schema widgets + live CSRF
        (let ((nf (mer-testing:test-get! client "/admin/cms/articles/new" :headers (list :cookie cookie))))
          (mer-testing:expect-http nf :status 200)
          (assert (search "<ui-input" (mer-testing:resp-body nf)))
          (assert (search "<ui-select" (mer-testing:resp-body nf))))
        ;; POST create without CSRF fails 403; with valid method+URI CSRF returns 422 on invalid and 303 on valid!
        (assert (= (mer-testing:resp-status
                    (mer-testing:test-post! client "/admin/cms/articles"
                                            :headers (list :cookie cookie :host "localhost" :origin "http://localhost")
                                            :body "title=Bad"))
                   403))
        (let* ((csrf-create (mer-testing:test-csrf! client cookie "POST" "/admin/cms/articles"))
               (r-422 (mer-testing:test-post!
                       client "/admin/cms/articles"
                       :headers (list :cookie cookie :host "localhost" :origin "http://localhost"
                                      :x-csrf-token csrf-create
                                      :content-type "application/x-www-form-urlencoded")
                       :body "invalid=1&title=Draft"))
               (r-303 (mer-testing:test-post!
                       client "/admin/cms/articles"
                       :headers (list :cookie cookie :host "localhost" :origin "http://localhost"
                                      :x-csrf-token csrf-create
                                      :content-type "application/x-www-form-urlencoded")
                       :body "title=Published")))
          (mer-testing:expect-http r-422 :status 422)
          (assert (search "Title is required" (mer-testing:resp-body r-422)))
          (mer-testing:expect-http r-303 :status 303))
        ;; Detail, Edit Form, Update, & Delete
        (let* ((det (mer-testing:test-get! client "/admin/cms/articles/art-1" :headers (list :cookie cookie)))
               (edt (mer-testing:test-get! client "/admin/cms/articles/art-1/edit" :headers (list :cookie cookie)))
               (csrf-upd (mer-testing:test-csrf! client cookie "POST" "/admin/cms/articles/art-1"))
               (upd (mer-testing:test-post!
                     client "/admin/cms/articles/art-1"
                     :headers (list :cookie cookie :host "localhost" :origin "http://localhost"
                                    :x-csrf-token csrf-upd
                                    :content-type "application/x-www-form-urlencoded")
                     :body "title=Updated"))
               (csrf-del (mer-testing:test-csrf! client cookie "POST" "/admin/cms/articles/art-1/delete"))
               (del (mer-testing:test-post!
                     client "/admin/cms/articles/art-1/delete"
                     :headers (list :cookie cookie :host "localhost" :origin "http://localhost"
                                    :x-csrf-token csrf-del))))
          (mer-testing:expect-http det :status 200)
          (assert (search "Live Mounted Article" (mer-testing:resp-body det)))
          (mer-testing:expect-http edt :status 200)
          (assert (search "Live Mounted Article" (mer-testing:resp-body edt)))
          (mer-testing:expect-http upd :status 303)
          (mer-testing:expect-http del :status 303)))))
  t)

(mer:def-app *mer-ring-mw-app*
  (:budget *mer-test-budget*)
  (:security :policy :identity-policy)
  (:route :mw-body "/mw-body" :get mer-tests-ct:ring-mw-body-perm-view :public t)
  (:route :mw-perm "/mw-perm" :get mer-tests-ct:ring-mw-echo-view :public t
          :middleware ((effect-ring:wrap-request-id (effect-ring:request-id-config))
                       (effect-ring:wrap-permission "ops:read")))
  (:route :mw-role "/mw-role" :get mer-tests-ct:ring-mw-echo-view :public t
          :role :barista)
  (:scope "/ring-ops" :middleware ((effect-ring:wrap-role "barista")
                                   (effect-ring:wrap-anti-forgery (effect-ring:csrf-config)))
    (:route :ops-list "/list" :get mer-tests-ct:ring-mw-echo-view :public t)
    (:route :ops-act  "/act"  :post mer-tests-ct:ring-mw-echo-view :public t :csrf nil)))

(defun test-mer-ring-middleware-wrapping (verified-budget db-url)
  "End-to-end proof of Ring middleware wrapping MER routes, `:scope` groups, `:role`, and handler bodies."
  (declare (ignore verified-budget))
  (let ((app (mer:lookup-app '*mer-ring-mw-app*)))
    (mer-testing:with-test-db (client _pool app
                                      :db-path db-url
                                      :migrations mer-tests-ct:*mer-test-migrations*
                                      :identity-signing-key "abcdef0123456789abcdef0123456789")
      ;; 1. Unauthenticated fails closed 401 across body, route :middleware, :role, & :scope
      (mer-testing:expect-http (mer-testing:test-get!  client "/mw-body") :status 401)
      (mer-testing:expect-http (mer-testing:test-get!  client "/mw-perm") :status 401)
      (mer-testing:expect-http (mer-testing:test-get!  client "/mw-role") :status 401)
      (mer-testing:expect-http (mer-testing:test-get!  client "/ring-ops/list") :status 401)
      (mer-testing:expect-http (mer-testing:test-post! client "/ring-ops/act") :status 401)
      ;; 2. Authenticated user WITHOUT barista role / ops:read denied 403
      (let* ((cookie (mer-testing:test-login! client "ring-user@mer.test" "Str0ng!Pass#2026" :signup t))
             (uid    (mer-testing:test-call client #'mer-tests-ct:auth-cookie-user-id cookie)))
        (mer-testing:expect-http (mer-testing:test-get! client "/mw-body" :headers (list :cookie cookie)) :status 403)
        (mer-testing:expect-http (mer-testing:test-get! client "/mw-perm" :headers (list :cookie cookie)) :status 403)
        (mer-testing:expect-http (mer-testing:test-get! client "/mw-role" :headers (list :cookie cookie)) :status 403)
        (mer-testing:expect-http (mer-testing:test-get! client "/ring-ops/list" :headers (list :cookie cookie)) :status 403)
        ;; 3. Grant barista role + ops:read -> live DB TOCTOU immediately allows!
        (mer-testing:test-call client #'mer-tests-ct:grant-barista-ops-to-user uid)
        (mer-testing:expect-http (mer-testing:test-get! client "/mw-body" :headers (list :cookie cookie))
                                 :status 200 :body "ring-body:ring-user@mer.test")
        (mer-testing:expect-http (mer-testing:test-get! client "/mw-perm"
                                                        :headers (list :cookie cookie :x-request-id "mer-cid-9"))
                                 :status 200
                                 :headers '(:x-request-id "mer-cid-9" :x-seen-cid "mer-cid-9")
                                 :body "ring-mw:ring-user@mer.test")
        (mer-testing:expect-http (mer-testing:test-get! client "/mw-role" :headers (list :cookie cookie))
                                 :status 200 :body "ring-mw:ring-user@mer.test")
        (mer-testing:expect-http (mer-testing:test-get! client "/ring-ops/list" :headers (list :cookie cookie))
                                 :status 200 :body "ring-mw:ring-user@mer.test")
        ;; 4. Scoped POST enforces Ring CSRF (403 without token, 200 with valid method+URI token)
        (mer-testing:expect-http (mer-testing:test-post! client "/ring-ops/act" :headers (list :cookie cookie)) :status 403)
        (let ((csrf (mer-testing:test-csrf! client cookie "POST" "/ring-ops/act")))
          (mer-testing:expect-http (mer-testing:test-post! client "/ring-ops/act"
                                                           :headers (list :cookie cookie :host "localhost"
                                                                          :origin "http://localhost"
                                                                          :x-csrf-token csrf))
                                   :status 200 :body "ring-mw:ring-user@mer.test")))))
  t)

(mer:def-app *mer-custom-sec-app*
  (:budget *mer-test-budget*)
  (:db :tx :concurrent :retries 2 :read-only-safe t :max-connections 6)
  (:security
    :policy             :identity-policy
    :auth-cookie        "custom_app_auth"
    :flash-cookie       "custom_app_flash"
    :cookie-path        "/"
    :cookie-secure      nil
    :same-site          :strict
    :session-ttl        3600
    :recent-auth-window 300
    :pbkdf2-iterations  11000
    :lockout-on-failure nil
    :csrf               (:require t :check-origin t :header "X-Custom-CSRF" :param "_custom_csrf"))
  (:includes
    (:module effect-cms:mer-extension
     :prefix "/admin/cms"
     :extension mer-tests-ct:live-cms-ext
     :store mer-tests-ct:live-cms-store)))

(defun test-project-level-security-and-csrf-overrides (verified-budget db-url)
  "Verify per-app `:security` identity cookie/policy overrides, compile-time RFC 6265bis validation,
   `:db :max-connections`, and single-source `:csrf :param`/`:header` propagation into mounted CMS forms."
  (declare (ignore verified-budget))
  ;; 1. Compile-time RFC 6265bis & TTL rejections in `def-app`
  (flet ((expect-cfg-err (form)
           (handler-case (progn (macroexpand-1 form) nil)
             (error () t))))
    (assert (expect-cfg-err
             '(mer:def-app *bad-host-sec-app*
                (:budget *mer-test-budget*)
                (:security :auth-cookie "__Host-bad" :cookie-secure nil))))
    (assert (expect-cfg-err
             '(mer:def-app *bad-samesite-sec-app*
                (:budget *mer-test-budget*)
                (:security :same-site :none :cookie-secure nil))))
    (assert (expect-cfg-err
             '(mer:def-app *bad-ttl-sec-app*
                (:budget *mer-test-budget*)
                (:security :session-ttl 300 :recent-auth-window 600)))))
  ;; 2. Live per-app identity cookie & single-source CSRF overrides on mounted CMS
  (let ((app (mer:lookup-app '*mer-custom-sec-app*)))
    (assert (= (getf (mer-internal:mer-app-spec-db-config app) :max-connections) 6))
    (mer-testing:with-test-db (client _pool app
                                      :db-path db-url
                                      :migrations mer-tests-ct:*mer-test-migrations*
                                      :identity-signing-key "abcdef0123456789abcdef0123456789")
      (let* ((cookie (mer-testing:test-login! client "custom-sec@mer.test" "Str0ng!Pass#2026" :signup t))
             (uid    (mer-testing:test-call client #'mer-tests-ct:auth-cookie-user-id cookie)))
        (assert (and (>= (length cookie) 16)
                     (string= (subseq cookie 0 16) "custom_app_auth=")))
        (mer-testing:test-call client #'mer-tests-ct:grant-cms-perms-to-user uid)
        ;; Mounted CMS list & form MUST emit configured `_custom_csrf` field name (NOT hardcoded csrf_token/_csrf!)
        (let ((lst (mer-testing:test-get! client "/admin/cms/articles" :headers (list :cookie cookie)))
              (nf  (mer-testing:test-get! client "/admin/cms/articles/new" :headers (list :cookie cookie))))
          (mer-testing:expect-http lst :status 200)
          (assert (search "name=\"_custom_csrf\"" (mer-testing:resp-body lst)))
          (assert (not (search "name=\"csrf_token\"" (mer-testing:resp-body lst))))
          (mer-testing:expect-http nf :status 200)
          (assert (search "name=\"_custom_csrf\"" (mer-testing:resp-body nf))))
        ;; POST create rejects old default `X-CSRF-Token` header and accepts overridden `X-Custom-CSRF` + `_custom_csrf` form field
        (let ((csrf-create (mer-testing:test-csrf! client cookie "POST" "/admin/cms/articles")))
          (mer-testing:expect-http
           (mer-testing:test-post! client "/admin/cms/articles"
                                   :headers (list :cookie cookie :host "localhost" :origin "http://localhost"
                                                  :x-csrf-token csrf-create
                                                  :content-type "application/x-www-form-urlencoded")
                                   :body "title=WrongHeader")
           :status 403)
          (mer-testing:expect-http
           (mer-testing:test-post! client "/admin/cms/articles"
                                   :headers (list :cookie cookie :host "localhost" :origin "http://localhost"
                                                  :x-custom-csrf csrf-create
                                                  :content-type "application/x-www-form-urlencoded")
                                   :body "title=CustomHeaderOk")
           :status 303)
          (mer-testing:expect-http
           (mer-testing:test-post! client "/admin/cms/articles"
                                   :headers (list :cookie cookie :host "localhost" :origin "http://localhost"
                                                  :content-type "application/x-www-form-urlencoded")
                                   :body (format nil "title=CustomFormOk&_custom_csrf=~A" csrf-create))
           :status 303)))))
  t)

(defun test-f4-full-config-and-otel-dsl (verified-budget db-url)
  "Group 20: Verify F4 `def-app` `:server`, `:html`, extended `:db`, extended `:web`,
   extended `:security`, and `:telemetry` clauses plus ALL 17 newly exported `#:mer/dsl`
   OTel/scope/SQL functions with 0-leak teardown."
  (eval `(mer:def-app *mer-f4-test-app*
           (:budget ',verified-budget)
           (:server
             :protocols :http1-and-2
             :body-chunk-bytes (effect:bytes 32 kb)
             :drain-timeout-ms (effect:ms 2 s)
             :ws-max-frame-bytes (effect:bytes 32 kb))
           (:html
             :max-concurrent-streams 4
             :max-chunk-bytes (effect:bytes 32 kb))
           (:db
             :tx :concurrent
             :retries 2
             :read-only-safe t
             :max-connections 2
             :busy-timeout-ms (effect:ms 3 s))
           (:web
             :flags (:csp-nonce :compression)
             :compression-level 3
             :maintenance-mode :open)
           (:security
             :policy :from-budget
             :password-min-length 8
             :lockout-max-failed-attempts 5
             :enable-durable-sessions t)
           (:telemetry
             :service-name "mer-f4-test"
             :log-filter "info"
             :exporter :ring-only)
           (:route :f4-otel-dsl "/f4/otel-dsl" :post mer-tests-ct:f4-otel-dsl-view
                   :public t :csrf nil)))
  (let ((app (mer:lookup-app '*mer-f4-test-app*)))
    (assert (not (null (mer:mer-app-spec-server-config app))))
    (assert (not (null (mer:mer-app-spec-html-config app))))
    (mer-testing:with-test-db (client _pool app
                                      :db-path db-url
                                      :migrations mer-tests-ct:*mer-test-migrations*
                                      :identity-signing-key "abcdef0123456789abcdef0123456789")
      (let ((resp (mer-testing:test-post! client "/f4/otel-dsl")))
        (mer-testing:expect-http resp :status 200)
        (let ((body (mer-testing:resp-body resp)))
          (assert (search "otel=t" body))
          (assert (search "log=t" body))
          (assert (search "inflight>=0=t" body))
          (assert (search "db=2" body))))))
  t)

(defun run-all-mer-tests ()
  "Execute the complete Phase 5 `cl/mer` unit, live integration, CLI, DSL, and compile-time
negative-proof test suite."
  (format t "~%=== Running Phase 5 `cl/mer` Complete Framework Test Suite ===~%")
  (let* ((verified-budget *mer-test-budget*)
         (tmp-dir         (%make-temp-dir "mandrill-p5-mer"))
         (vite-dir        (concatenate 'string tmp-dir "static/")))
    (mer-testing:with-temp-db-path (id-db-file :prefix "mer-identity")
      (mer-testing:with-temp-db-path (tm-db-file :prefix "mer-tm")
        (mer-testing:with-temp-db-path (cli-db-file :prefix "mer-cli")
          (mer-testing:with-temp-db-path (dsl-db-file :prefix "mer-dsl")
            (mer-testing:with-temp-db-path (cms-db-file :prefix "mer-cms")
              (mer-testing:with-temp-db-path (ring-mw-db-file :prefix "mer-ring-mw")
                (mer-testing:with-temp-db-path (custom-sec-db-file :prefix "mer-custom-sec")
                  (mer-testing:with-temp-db-path (f4-db-file :prefix "mer-f4")
                    (multiple-value-bind (manifest-path asset-path) (%setup-vite-fixture verified-budget vite-dir)
                (unwind-protect
                     (progn
                       (%assert-test "1. Configurator 4-phase commit, Introspector, add-directive, include-module + :prefix, checked-route-url"
                                     (test-configurator-and-introspector))
                       (%assert-test "2. Layer-1 Pipeline before/after + Layer-2 Tweens INGRESS/EXCVIEW/MAIN + invoke-subrequest + synthetic HTTP + 0-leak teardown"
                                     (coalton:call-coalton-function
                                      #'mer-tests-ct:test-pipeline-tweens-and-synthetic verified-budget))
                       (%assert-test "3. Reverse URLs (RFC 3986 route-url/path, pregenerator, resource-url, static-url, current-route-url) + 0-leak teardown"
                                     (coalton:call-coalton-function
                                      #'mer-tests-ct:test-reverse-urls-and-pregenerator verified-budget))
                       (%assert-test "4. Resource-Tree Traversal (lineage, find-root/resource, inside?, X-Vhm-Root virtual-root, @@viewname, def-resource-tree)"
                                     (coalton:coalton (mer-tests-ct:test-resource-traversal-and-location)))
                       (%assert-test "5. All 8 built-in Pyramid View Derivers + custom deriver + MultiViews + NotFound/Forbidden/General Exception Views"
                                     (coalton:coalton (mer-tests-ct:test-views-derivers-and-exceptions)))
                       (%assert-test "6. All 6 Pyramid Lifecycle Events + FIFO response callbacks + LIFO finished callbacks"
                                     (coalton:coalton (mer-tests-ct:test-lifecycle-events-and-callbacks)))
                       (%assert-test "7. Pluggable Renderers + override-renderer + BeforeRender + ResponseAdapter + RFC 9110 Accept + mer-html/Datastar + 0-leak teardown"
                                     (coalton:call-coalton-function
                                      #'mer-tests-ct:test-renderers-and-mer-html verified-budget))
                       (%assert-test "8. Pyramid 2.0 ISecurityPolicy + ACLHelper + live PrincipalRole ACL + header/form-body CSRF + Encrypted Sessions + 0-leak teardown"
                                     (coalton:call-coalton-function
                                      #'mer-tests-ct:test-security-acl-csrf-and-sessions verified-budget id-db-file))
                       (%assert-test "9. mer-db:tm-tween + mer-db:retry-tween on live Turso MVCC BEGIN CONCURRENT (commit/rollback/typed MVCC retry/no retry on CommitOutcomeUnknown) + 0-leak teardown"
                                     (coalton:call-coalton-function
                                      #'mer-tests-ct:test-db-tm-and-retry-tweens verified-budget tm-db-file))
                       (%assert-test "10. mer-i18n (PinnedCatalog -> HtmlSink, RFC 9110 q= Accept-Language, hreflang), mer:settings-spec, Static Views, & mer-vite CacheBuster + 0-leak teardown"
                                     (coalton:call-coalton-function
                                      #'mer-tests-ct:test-i18n-settings-static-and-vite verified-budget vite-dir))
                       (%assert-test "11. Explicit mer-cli (migrate, migrate-down, seed, serve on 127.0.0.1:0) + 0-leak teardown"
                                     (test-mer-cli-explicit-commands verified-budget cli-db-file))
                       (%assert-test "12. Request-bound mer/dsl + runtime def-app :predicates/:view-derivers + inline (:route ...) + mer-testing:with-test-db + 0-leak teardown"
                                     (test-request-bound-dsl-and-with-test-app verified-budget dsl-db-file))
                       (%assert-test "13. Negative Proofs #10/#11/#12/#13/#14/#16/#19/#22: compile-time Configurator & reverse-URL rejections"
                                     (test-negative-proofs-configurator-and-urls))
                       (%assert-test "14. Negative Proofs #15/#23: Coalton 0.2 ProtectedRequestGrant & Traversable compile-time rejections"
                                     (test-negative-proofs-coalton-types))
                       (%assert-test "15. Automated SBCL subprocess negative compile-fail proof runner (mer-testing:run-negative-proof)"
                                     (test-subprocess-negative-proof-runner))
                       (%assert-test "16. Live Pyramid hooks (per-route :factory, :pregenerator, :route-predicates, subscriber :predicates, :request-methods :reify True, MultiView :exceptions)"
                                     (test-live-pyramid-hooks verified-budget))
                       (%assert-test "17. Live cms:mer-extension HTTP CRUD, RBAC, CSRF, Datastar SSE, 422 rehydration, & Sitemap XML + 0-leak teardown"
                                     (test-live-cms-mer-extension verified-budget cms-db-file))
                       (%assert-test "18. Ring middleware wrapping MER routes, :scope groups, :role, & handler bodies + 0-leak teardown"
                                     (test-mer-ring-middleware-wrapping verified-budget ring-mw-db-file))
                       (%assert-test "19. Per-app :security cookie/policy overrides, RFC 6265bis compile checks, :db :max-connections, & single-source CMS CSRF + 0-leak teardown"
                                     (test-project-level-security-and-csrf-overrides verified-budget custom-sec-db-file))
                       (%assert-test "20. F4 :server/:html/extended :db/:web/:security/:telemetry def-app + ALL 17 new mer/dsl OTel/scope/SQL exports + 0-leak teardown"
                                     (test-f4-full-config-and-otel-dsl verified-budget f4-db-file)))
                  (%delete-file-if-exists manifest-path)
                  (%delete-file-if-exists asset-path))))))))))))
  (format t "=== Phase 5 `cl/mer` Test Suite: ALL 20 GROUPS PASSED ===~%")
  t)
