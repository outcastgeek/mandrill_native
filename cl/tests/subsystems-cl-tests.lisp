;;;; cl/tests/subsystems-cl-tests.lisp
;;;;
;;;; Comprehensive Phase 4 integration, unit, and compile-time negative-proof test
;;;; suite covering ALL 10 Phase 4 CL + Coalton 0.2 subsystem packages over a live
;;;; Rust `libmandrill_runtime` + host-only `libmandrill_comptime_v1`:
;;;;   1. `effect-tokio`           (PreparedTokioClock, timers, timeout, TokioBlocking file read)
;;;;   2. `effect-rayon`           (RayonCpu SHA-256/Zstd/parallel-hash-batch + LispCpuPool)
;;;;   3. `effect-otel`            (unified tracing + W3C TraceContext spans, child spans, traceparent, async flush)
;;;;   5. `effect-server`          (reversible routes, Layer-1 pipeline, RFC 9110 Accept, synthetic HTTP)
;;;;   6. `effect-html`            (`def-html`, `@ui-sdk/web`, XSS/URL guards, DSD Suspense, Datastar SSE)
;;;;   7. `effect-sql`             (`def-migrations`, `def-turso-query`, `def-insert`, `def-update`,
;;;;                                Turso MVCC `BEGIN CONCURRENT`, savepoints, reversible up/down/up)
;;;;   8. `effect-server-identity` (`identity_rs` signup/login/cookie, live `effect_identity_role_claims`,
;;;;                                TOCTOU `policy_revision`, method+URI CSRF, Encrypt-then-MAC flash)
;;;;   9. `effect-server-web`      (CSP/HSTS/CORS, Vite runtime & comptime, static `FileRange`/traversal,
;;;;                                Prometheus exposition, `PinnedCatalog` + `LocalizedCatalog` i18n)
;;;;  10. `effect-cms`             (`maud`-free `@ui-sdk/web` 3-tier surfaces, `html5ever`, `chrono-tz`,
;;;;                                Tier-2 `SharedHtml` override, Tier-3 VMs, `mer-extension`,
;;;;                                reverse `CmsCapabilityCall` over `EventRing`)
;;;;  11. Compile-Time Negative Proofs (#1, #2, #2b, #3, #4, #6, #17, #19, #21)
;;;;
;;;; Asserts `effect:shutdown-report-clean?` (0 leaked bytes, 0 unsettled handles) on teardown.

(defpackage #:subsystems-cl-tests-ct
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff  #:effect)
   (#:tok  #:effect-tokio)
   (#:ray  #:effect-rayon)
   (#:otel #:effect-otel)
   (#:srv  #:effect-server)
   (#:html #:effect-html)
   (#:sql  #:effect-sql)
   (#:id   #:effect-server-identity)
   (#:web  #:effect-server-web)
   (#:cms  #:effect-cms)
   (#:str  #:coalton/string))
  (:export
   ;; Compile-time i18n catalog & fixtures
   #:*subsystems-i18n-catalog*
   #:*test-items-migrations*
   #:encode-vite-manifest-fixture
   ;; Test environments (also used by Negative Proof #19)
   #:FullSubsystemEnv
   #:make-full-subsystem-env
   #:NoStoreCmsEnv
   #:make-no-store-cms-env
   ;; Live subsystem test entrypoints
   #:test-tokio-subsystem
   #:test-rayon-subsystem
   #:test-tracing-and-otel-subsystems
   #:test-server-subsystem
   #:test-html-subsystem
   #:test-sql-subsystem
   #:test-identity-subsystem
   #:test-web-and-i18n-subsystems
   #:test-cms-subsystem
   #:test-cms-async-capability-roundtrip
   #:test-cms-zero-budget-rejected
   #:test-feature2-first-imposition
   #:test-feature3-first-imposition
   #:test-cross-ffi-observability-otlp-and-web-wrappers
   #:test-sql-stream-cursor-early-take
   #:test-a15-observability-helpers))

(in-package #:subsystems-cl-tests-ct)

;;; ---------------------------------------------------------------------------
;;; Compile-Time Verified Fixtures (`def-i18n-catalog`, `def-migrations`,
;;; `def-turso-query`, `def-insert`, `def-update`, `def-delete`, `def-html`)
;;; ---------------------------------------------------------------------------

(web:def-i18n-catalog *subsystems-i18n-catalog*
  :default :en-US
  (:greeting   :en-US "Hello from Mandrill"              :fr-FR "Bonjour de Mandrill")
  (:welcome    :params ((count :i64))
               :en-US "Welcome {name} ({count})"         :fr-FR "Bienvenue {name} ({count})")
  (:auto-order :en-US "Order #{id} for {customer}"       :fr-FR "Commande #{id} pour {customer}")
  (:xss-sample :en-US "<script>alert(1)</script> & cafe" :fr-FR "<script>alert(1)</script> & bistro"))

(sql:def-migrations *test-items-migrations*
  (1 :create-test-items
     (:create-table :test_items
       (:id    :integer :pk :autoincrement)
       (:slug  :text    :not-null :unique)
       (:title :text    :not-null)
       (:score :integer :not-null))))

;; ---------------------------------------------------------------------------
;; Domain Row, JSON Signal, & Vite Manifest Fixture Types (Zero Hand-Built JSON!)
;; ---------------------------------------------------------------------------

(eff:def-record TestItemRow (:prefix test-item :sql cl:t :accessors cl:nil)
  (:ti-id    :i64)
  (:ti-slug  :string)
  (:ti-title :string)
  (:ti-score :i64))

(eff:def-record CounterSignal (:prefix counter-signal :json cl:t :accessors cl:nil)
  (:sig-count  :i64    :json "count")
  (:sig-label  :string :json "label")
  (:sig-active :bool   :json "active"))

(eff:def-record ViteManifestEntry (:prefix vite-entry :json cl:t :accessors cl:nil)
  (:file     :string :json "file")
  (:is-entry :bool   :json "isEntry")
  (:name     :string :json "name"))

(eff:def-record TestViteManifest (:prefix test-vite-manifest :accessors cl:nil)
  (:entry-key :string)
  (:entry     ViteManifestEntry))

(coalton-toplevel
  (define-instance (eff:JsonEncode TestViteManifest)
    (define (eff:json-write-into w manifest)
      (do
        (eff:json-writer-begin-object w)
        (eff:json-writer-key w (.entry-key manifest))
        (eff:json-write-into w (.entry manifest))
        (eff:json-writer-end-object w)))))

(sql:with-migrations *test-items-migrations*
  (sql:def-insert %insert-test-item
    :table   :test_items
    :columns ((:slug :string) (:title :string) (:score :i64)))

  (sql:def-update %update-test-item-score
    :table :test_items
    :set   ((:score :i64))
    :where ((:slug :string)))

  (sql:def-delete %delete-test-item-by-slug
    :table :test_items
    :where ((:slug :string)))

  (sql:def-turso-query %select-test-item-by-slug
    :params ((:slug :string))
    :row    TestItemRow
    :select (:id :slug :title :score)
    :from   :test_items
    :where  (:= :slug :$slug))

  (sql:def-turso-query %count-test-items
    :row    :i64
    :select (:count :*)
    :from   :test_items)

  (sql:def-turso-query %select-all-test-items
    :row      TestItemRow
    :select   (:id :slug :title :score)
    :from     :test_items
    :order-by (:id :asc)))

(html:def-html %sample-card-component ((heading :string) (href :string) (items (:list :string)))
  (:section :data-slot "card"
    (html:ui-sdk-csp-meta :nonce "nonce-demo-1")
    (:h2 heading)
    (html:ui-link-button :href href "Open")
    (html:ui-field :name "title" :label "Title"
      (html:ui-input :type "text" :name "title" :value heading))
    (:ul
      (html:each (it items)
        (:li it)))
    (html:ui-button :type "submit" "Save")))

;; ---------------------------------------------------------------------------
;; Unified Capability Environments (`FullSubsystemEnv` & `NoStoreCmsEnv`)
;; ---------------------------------------------------------------------------

(eff:def-env FullSubsystemEnv ()
  :ctor make-full-subsystem-env
  :capabilities :all)

(eff:def-env NoStoreCmsEnv ()
  :ctor make-no-store-cms-env
  :capabilities (:runtime :cms :cancellation))

(cms:def-cms-store FullSubsystemEnv
  (:list (q)
    (eff:eff-succeed
     (cms:list-result
      :items (singleton (cms:list-row :id "art-1" :title "Hello CMS" :slug "hello-cms"
                                      :status :published :updated-at "2026-12-18"))
      :query q)))
  (:detail (q)
    (eff:eff-succeed
     (cms:detail-result
      :id (cms:cms-detail-query-record-id q)
      :title "Hello CMS" :slug "hello-cms" :status :published
      :fields ((:body "Body" "Clean content")))))
  (:command (cmd)
    (eff:eff-succeed
     (cms:command-result
      :record-id (eff:opt-or "art-new" (cms:cms-command-record-id cmd))
      :redirect-path "/cms/articles"))))

(cms:def-cms-media FullSubsystemEnv
  (:resolve (q)
    (eff:eff-succeed
     (cms:media-asset
      :id (cms:cms-media-query-asset-id q)
      :url "/assets/media/hero.webp"
      :content-type :image/webp
      :alt-text "Hero banner"
      :byte-size (eff:bytes 2 kb)))))

(coalton-toplevel

  (define (%run-bool-workflow budget-plist workflow)
    (match (eff:run-budget :budget budget-plist
                           :scheduler (eff:scheduler-config :workers 2 :batch 16 :poll-ms 25)
                           :env make-full-subsystem-env
                           :effect workflow)
      ((Ok (Tuple (eff:Succeeded passed) report))
       (and passed (eff:shutdown-report-clean? report)))
      (other
       (progn
         (lisp (-> Unit) (other)
           (cl:format cl:*error-output* "~&[subsystems-test] non-succeeded result: ~S~%" other)
           (cl:finish-output cl:*error-output*)
           coalton:Unit)
         False))))

  (define (%parse-cookie-pair raw-set-cookie)
    (eff:eff-map-error
     (fn (e) (id:IdentityProtocolError (srv:server-error-message e)))
     (eff:eff-from-result (srv:server-parse-set-cookie-pair raw-set-cookie)))))

(eff:def-fn encode-vite-manifest-fixture
    ((budget-plist :raw) (entry-key :string) (asset-file :string) (entry-name :string) -> :string)
  (match (eff:run-budget
          :budget budget-plist
          :scheduler (eff:scheduler-config :workers 1 :batch 4 :poll-ms 10)
          :env eff:make-default-runtime-env
          :effect (eff:json-encode
                   (TestViteManifest entry-key (ViteManifestEntry asset-file True entry-name))))
    ((Ok (Tuple (eff:Succeeded json-str) report))
     (if (eff:shutdown-report-clean? report)
         json-str
         (error "encode-vite-manifest-fixture: runtime teardown leak")))
    (_ (error "encode-vite-manifest-fixture: failed to encode Vite manifest JSON"))))

(eff:def-fn test-cms-zero-budget-rejected ((budget-plist :raw) -> :bool)
  (match (cms:cms-validate-budget-enabled budget-plist)
    ((Err (cms:CmsSubsystemDisabled _)) True)
    (_ False)))

;; ---------------------------------------------------------------------------
;; Group 1: `effect-tokio` (Clock, Sleep, Timeout, Blocking File Read)
;; ---------------------------------------------------------------------------

(eff:def-fn test-tokio-subsystem ((budget-plist :raw) (sample-file-path :string) -> :bool)
  (%run-bool-workflow
   budget-plist
   (do
     (t0       <- (eff:clock-now-ns))
     (measured <- (tok:tokio-measure (eff:clock-sleep (eff:duration-millis 15))))
     (t1       <- (eff:clock-now-ns))
     (let clock-ok = (and (> t1 t0) (> (eff:duration-as-nanos (fst measured)) 0)))

     ;; Fast operation beats timeout; slow operation times out cleanly with None
     (fast-res <- (eff:eff-timeout (eff:duration-millis 200) (eff:eff-succeed (the I64 7))))
     (slow-res <- (eff:eff-timeout (eff:duration-millis 10)
                                   (eff:eff-map (fn (_) (the I64 9))
                                                (eff:clock-sleep (eff:duration-millis 250)))))
     (let timeout-ok = (and (== fast-res (Some 7)) (== slow-res None)))

     ;; TokioBlocking bounded file read over EventRing
     (content <- (tok:blocking-read-file-utf8 sample-file-path (eff:budget-cap :server budget-plist)))
     (let blocking-ok = (== content "mandrill-phase4-blocking-ok"))

     (eff:eff-succeed (and clock-ok timeout-ok blocking-ok)))))

;; ---------------------------------------------------------------------------
;; Group 2: `effect-rayon` (Rust RayonCpu SHA-256/Zstd/Batch + LispCpuPool)
;; ---------------------------------------------------------------------------

(eff:def-fn test-rayon-subsystem ((budget-plist :raw) -> :bool)
  (%run-bool-workflow
   budget-plist
   (do
     ;; FIPS 180-4 SHA-256("abc")
     (sha-abc <- (ray:rayon-sha256-string "abc"))
     (let sha-ok = (== sha-abc "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"))

     ;; Zstd compress + decompress round-trip through ProgramAllocator
     (let raw-bytes = (eff:octets-from-string "Mandrill Phase 4 Zstandard round-trip payload!"))
     (compressed   <- (ray:rayon-zstd-compress raw-bytes))
     (decompressed <- (ray:rayon-zstd-decompress compressed))
     (let zstd-ok = (eff:octets-equal? raw-bytes decompressed))

     ;; Parallel batch SHA-256 preserving order
     (batch <- (ray:rayon-parallel-hash-strings (make-list "abc" "mandrill")))
     (let batch-ok =
       (match batch
         ((Cons h1 (Cons h2 (Nil))) (and (== h1 sha-abc) (== (str:length h2) 64)))
         (_ False)))

     ;; Dedicated bounded SBCL `sb-thread` pure-Lisp CPU worker pool
     (lisp-pool-res <-
       (eff:eff-map-error
        (fn (e) (eff:RtInternalDefect (ray:lisp-cpu-error-message e)))
        (do
          (cfg <- (eff:eff-from-result (ray:lisp-cpu-config :workers 2 :queue 8)))
          (ray:with-lisp-cpu-pool cfg
            (fn (cpu-pool)
              (ray:lisp-cpu-map-parallel cpu-pool (fn (n) (* n n))
                                         (make-list (the I64 2) 3 4 5)))))))
     (let lisp-pool-ok = (== lisp-pool-res (make-list (the I64 4) 9 16 25)))

     (eff:eff-succeed (and sha-ok zstd-ok batch-ok lisp-pool-ok)))))

;; ---------------------------------------------------------------------------
;; Group 3: `effect-tracing` & `effect-otel` (Spans, W3C Traceparent, Flush)
;; ---------------------------------------------------------------------------

(eff:def-fn test-tracing-and-otel-subsystems ((budget-plist :raw) -> :bool)
  (%run-bool-workflow
   budget-plist
   (do
     ;; Unified `effect-otel` internal tracing span + attrs + event + correlated log
     (let tr-opts = (otel:span-opts "phase4.tracing.root" :kind :internal :level :info))
     (tr-ok <-
       (otel:with-otel-span tr-opts
         (fn (sp)
           (do
             (otel:otel-span-set-attr sp "component" "subsystems-test")
             (otel:otel-span-add-event sp "checkpoint.reached")
             (otel:otel-log-in-span sp otel:OtelLogInfo "phase4.test" "correlated trace log")
             (eff:eff-succeed (otel:otel-span-correlated? sp))))))

     ;; effect-otel server span + child client span + W3C traceparent validation + async flush
     (let server-opts = (otel:span-opts "GET /phase4" :kind :server))
     (otel-ok <-
       (otel:with-otel-span server-opts
         (fn (root-sp)
           (do
             (otel:otel-span-set-attrs root-sp (otel:otel-attrs :http.route "/phase4"))
             (otel:otel-span-add-event root-sp "request.dispatched")
             (root-tp  <- (otel:otel-span-traceparent root-sp))
             (otel:otel-log-in-span root-sp otel:OtelLogInfo "phase4.otel" "root span log")
             (child-tp <-
               (otel:with-span "turso.query" :kind :client
                 (sp-opt <- (otel:current-span))
                 (match sp-opt
                   ((Some child-sp) (otel:otel-span-traceparent child-sp))
                   ((None) (eff:eff-succeed "")))))
             (eff:eff-from-result (otel:validate-traceparent root-tp))
             (eff:eff-from-result (otel:validate-traceparent child-tp))
             (let same-trace-id =
               (match (Tuple (eff:str-between "00-" "-" root-tp)
                             (eff:str-between "00-" "-" child-tp))
                 ((Tuple (Some (Tuple rt-id _)) (Some (Tuple ch-id _)))
                  (== rt-id ch-id))
                 (_ False)))
             (let bad-zero-rejected =
               (match (otel:validate-traceparent "00-00000000000000000000000000000000-00f067aa0ba902b7-01")
                 ((Err _) True)
                 ((Ok _) False)))
             (let bad-upper-rejected =
               (match (otel:validate-traceparent "00-4BF92F3577B34DA6A3CE929D0E0E4736-00f067aa0ba902b7-01")
                 ((Err _) True)
                 ((Ok _) False)))
             (eff:eff-succeed (and (not (== root-tp child-tp))
                                   same-trace-id
                                   bad-zero-rejected
                                   bad-upper-rejected))))))
     ;; Dynamic CL-configured Rust EnvFilter + EventRing in-flight TSV snapshot
     (otel:otel-configure-tracing "effect_server=debug,effect_sql=info" True)
     (inflight-tsv <- (otel:otel-inflight-ops))
     ;; First-Imposition `otel-config`, `otel-tracing-options`, & per-level logging helpers
     (let rt-cfg =
       (otel:otel-config :service-name "mandrill-phase4"
                         :log-filter "effect_server=debug"
                         :log-routing :native-events-as-logs
                         :exporter :ring-only
                         :trace-event-ring cl:t))
     (let rt-cfg-ok =
       (match (otel:validate-otel-config rt-cfg)
         ((Ok v) (== (otel:otel-config-service-name v) "mandrill-phase4"))
         ((Err _) False)))
     (let tr-opts-cfg = (otel:otel-tracing-options "trace" :trace-event-ring cl:t))
     (otel:otel-configure-tracing-full tr-opts-cfg)
     (otel:log! :trace :target "phase4.cl" "fi-log-trace")
     (otel:log! :debug :target "phase4.cl" "fi-log-debug")
     (otel:log! :info  :target "phase4.cl" "fi-log-info")
     (otel:log! :warn  :target "phase4.cl" "fi-log-warn")
     (otel:log! :error :target "phase4.cl" "fi-log-error")
     (otel:with-span "phase4.cl.span" :kind :internal
       (otel:log! :info  "fi-span-info")
       (otel:log! :warn  "fi-span-warn")
       (otel:log! :error "fi-span-error")
       (otel:metric! :count :phase4_cl_total)
       (otel:metric! :latency :phase4_cl_ms 4.5d0))
     (recent-logs <- (otel:otel-read-recent-logs))
     (let log-helpers-ok =
       (and (eff:str-contains? recent-logs "fi-log-trace")
            (eff:str-contains? recent-logs "fi-log-debug")
            (eff:str-contains? recent-logs "fi-log-info")
            (eff:str-contains? recent-logs "fi-log-warn")
            (eff:str-contains? recent-logs "fi-log-error")
            (eff:str-contains? recent-logs "fi-span-info")
            (eff:str-contains? recent-logs "fi-span-warn")
            (eff:str-contains? recent-logs "fi-span-error")))
     (otel:otel-configure-tracing "off" False)
     (let cfg-inflight-ok =
       (and (eff:str-contains? inflight-tsv "ring_depth=")
            (eff:str-contains? inflight-tsv "in_flight=")))

     (flush-summary <- (otel:otel-flush))
     (let flush-ok =
       (and (>= (otel:otel-flush-spans-ended flush-summary) 4)
            (>= (otel:otel-flush-logs-emitted flush-summary) 10)))

     (eff:eff-succeed (and tr-ok otel-ok rt-cfg-ok log-helpers-ok cfg-inflight-ok flush-ok)))))

;; ---------------------------------------------------------------------------
;; Group 4: `effect-server` (Routes, Reverse URLs, Pipeline, Accept, Synthetic)
;; ---------------------------------------------------------------------------

(eff:def-fn test-server-subsystem ((budget-plist :raw) -> :bool)
  (%run-bool-workflow
   budget-plist
   (do
     (srv:server-register-route
      (srv:route-spec :id 1 :name :article-detail :pattern "/articles/{slug}" :method :get))
     (rev-url <- (srv:server-reverse-route
                  "article-detail" (singleton (Tuple "slug" "hello world/2026"))))
     (let reverse-ok = (== rev-url "/articles/hello%20world%2F2026"))

     (srv:server-register-pipeline-stage
      (srv:pipeline-stage :phase :after :order 10 :name :test-header-stage
                          :key "x-phase4-stage" :value "active"))

     ;; RFC 9110 Accept content negotiation
     (let offered =
       (make-list (srv:media-rep "text/html; charset=utf-8" :tag "html")
                  (srv:media-rep "application/json"         :tag "json")))
     (let accept-ok =
       (match (srv:negotiate-accept "text/html;q=0.5, application/json;q=0.9" offered)
         ((Some rep) (== (srv:media-representation-tag rep) "json"))
         ((None) False)))

     ;; Zero-port synthetic request/response cycle
     (req-id   <- (srv:server-inject-synthetic-request
                   srv:MethodGet "/articles/mandrill-cl" "tab=overview"
                   (srv:headers :accept "text/plain")
                   (eff:octets-empty)))
     (head     <- (srv:request-head req-id))
     (slug-opt <- (srv:request-route-param req-id "slug"))
     (srv:respond-text req-id 200 Nil "synthetic-ok")
     (syn-resp <- (srv:server-read-synthetic-response req-id))
     (let syn-ok =
       (and (== (srv:request-head-path head) "/articles/mandrill-cl")
            (== slug-opt (Some "mandrill-cl"))
            (== (srv:synthetic-response-status syn-resp) 200)
            (== (srv:synthetic-response-body-string syn-resp) (Ok "synthetic-ok"))))

     (eff:eff-succeed (and reverse-ok accept-ok syn-ok)))))

;; ---------------------------------------------------------------------------
;; Group 5: `effect-html` (`def-html`, `@ui-sdk/web`, XSS/URL, Suspense, Datastar)
;; ---------------------------------------------------------------------------

(eff:def-fn test-html-subsystem ((budget-plist :raw) -> :bool)
  (%run-bool-workflow
   budget-plist
   (do
     ;; 1. Typed `def-html` + `@ui-sdk/web` rendering + XSS escaping
     (rendered <-
       (html:render-html-to-string
        (%sample-card-component
         "<script>bad()</script> & Title"
         "/articles/safe"
         (make-list "First" "Second"))))
     (let card-ok =
       (and (eff:str-contains? rendered "<ui-button>")
            (eff:str-contains? rendered "<ui-field")
            (eff:str-contains? rendered "&lt;script&gt;bad()&lt;/script&gt; &amp; Title")
            (not (eff:str-contains? rendered "<script>bad()</script>"))))

     ;; 2. Runtime URL sanitizer guard rejects dynamic `javascript:` hrefs
     (let bad-href = (eff:cat "java" "script:alert(1)"))
     (bad-url-exit <-
       (eff:eff-exit
        (html:render-html
          (:a :href bad-href "Click"))))
     (let url-guard-ok = (eff:exit-failed? bad-url-exit))

     ;; 3. Declarative balanced Hiccup HTML5 DSD Suspense document
     (suspense-html <-
       (html:render-suspense-document
        (html:html-suspense
          (:div :class "suspense-shell"
            (:suspense-slots
              (:slot "slow-slot" "Slow resolved")
              (:slot "fast-slot" "Fast resolved"))))))
     (let suspense-ok =
       (and (eff:str-contains? suspense-html "Slow resolved")
            (eff:str-contains? suspense-html "Fast resolved")))

     ;; 4. Datastar v1 SSE elements + signals (0-cap R-derived JsonWriter + HtmlSink)
     (ds-elem <-
       (html:datastar-patch :selector "#panel" :mode :outer
         (:div :id "panel" "Updated")))
     (ds-sig <-
       (html:datastar-patch :signals (CounterSignal 42 "items" True)))
     (let datastar-ok =
       (and (eff:str-contains? ds-elem "event: datastar-patch-elements")
            (eff:str-contains? ds-elem "Updated")
            (eff:str-contains? ds-sig "event: datastar-patch-signals")
            (eff:str-contains? ds-sig "\"count\":42")))

     ;; 5. `@ui-sdk/web` HTML5 boolean attributes (`focusable-when-disabled`, `data-agent-hidden`)
     (bool-attr-html <-
       (html:render-html
         (:ui-button :focusable-when-disabled cl:t :data-agent-hidden cl:t "Action")))
     (let bool-attr-ok =
       (and (eff:str-contains? bool-attr-html "focusable-when-disabled")
            (eff:str-contains? bool-attr-html "data-agent-hidden")))

     (eff:eff-succeed (and card-ok url-guard-ok suspense-ok datastar-ok bool-attr-ok)))))

;; ---------------------------------------------------------------------------
;; Group 6: `effect-sql` (Turso MVCC Pool, Migrations up/down/up, TX, Savepoint)
;; ---------------------------------------------------------------------------

(eff:def-fn test-sql-subsystem ((budget-plist :raw) (db-url :string) -> :bool)
  (%run-bool-workflow
   budget-plist
   (sql:with-pool-spec (pool :url db-url :connections 4 :mvcc cl:t)
     ;; Reversible up -> down -> up migration round-trip
     (sql:migrate-up pool *test-items-migrations*)
     (sql:migrate-down pool *test-items-migrations* 0)
     (sql:migrate-up pool *test-items-migrations*)

     ;; Scoped async MVCC transaction (`BEGIN CONCURRENT`) + savepoint rollback + def-delete
     (sql:with-tx pool
       (fn (tx)
         (do
           (sql:tx-exec tx %insert-test-item :slug "espresso" :title "Espresso" :score (the I64 10))
           (sql:tx-exec tx %insert-test-item :slug "ephemeral" :title "Temp" :score (the I64 1))
           (sql:tx-exec tx %delete-test-item-by-slug :slug "ephemeral")
           ;; Savepoint fails intentionally -> rolled back while outer insert survives!
           (eff:eff-exit
            (sql:with-savepoint tx "sp_rollback_test"
              (fn (sp-tx)
                (do
                  (sql:tx-exec sp-tx %insert-test-item :slug "rolled-back" :title "Ghost" :score (the I64 99))
                  (eff:eff-fail (sql:SqlInvalidArg "intentional savepoint abort"))))))
           (sql:tx-exec tx %update-test-item-score :score (the I64 25) :slug "espresso")
           (eff:eff-unit))))

     ;; Verify committed state + savepoint isolation via compile-time-verified queries
     (sql:with-tx pool
       (fn (tx)
         (do
           (row <- (sql:tx-query-one tx %select-test-item-by-slug :slug "espresso"))
           (cnt <- (sql:tx-query-one tx %count-test-items))
           (eff:eff-succeed
            (and (== (.ti-slug row) "espresso")
                 (== (.ti-title row) "Espresso")
                 (== (.ti-score row) 25)
                 (== cnt 1)))))))))

;; ---------------------------------------------------------------------------
;; Group 19: `eff:stream-bracket` / `eff:stream-ensuring` + `sql:stream-cursor`
;;           Early Termination (`stream-take 1`) Closes Cursor Deterministically
;; ---------------------------------------------------------------------------

(eff:def-fn test-sql-stream-cursor-early-take ((budget-plist :raw) -> :bool)
  (%run-bool-workflow
   budget-plist
   (sql:with-pool-spec (pool :url ":memory:" :connections 1 :mvcc cl:t)
     (sql:migrate-up pool *test-items-migrations*)
     (sql:with-tx pool
       (fn (tx)
         (do
           (sql:tx-exec tx %insert-test-item :slug "row-1" :title "One"   :score (the I64 1))
           (sql:tx-exec tx %insert-test-item :slug "row-2" :title "Two"   :score (the I64 2))
           (sql:tx-exec tx %insert-test-item :slug "row-3" :title "Three" :score (the I64 3))
           (eff:eff-unit))))
     ;; 1. `stream-take 1` on a 3-row tx `stream-cursor` must close the native cursor before commit
     ;;    (otherwise Rust `make_tx_settle_effect` rejects commit with `Conflict`).
     (tx-rows <-
       (sql:with-tx pool
         (fn (tx)
           (eff:stream-run-collect
            (eff:stream-take 1 (sql:stream-cursor tx %select-all-test-items Unit))))))
     (let tx-cursor-ok =
       (match tx-rows
         ((Cons r (Nil)) (== (.ti-slug r) "row-1"))
         (_              False)))
     ;; 2. `stream-take 1` on a 3-row `pool-stream-cursor` must close the cursor before `pool-close`
     ;;    (otherwise Rust `pool_close` rejects with `Conflict`).
     (pool-rows <-
       (eff:stream-run-collect
        (eff:stream-take 1 (sql:pool-stream-cursor pool %select-all-test-items Unit))))
     (let pool-cursor-ok =
       (match pool-rows
         ((Cons r (Nil)) (== (.ti-slug r) "row-1"))
         (_              False)))
     ;; 3. `eff:stream-ensuring` runs its release finalizer exactly once on early `stream-take 1`.
     (fin-ref <- (eff:ref-make (the UFix 0)))
     (ensured-items <-
       (eff:stream-run-collect
        (eff:stream-take
         1
         (eff:stream-ensuring
          (eff:stream-from-list (make-list (the I64 10) 20 30))
          (eff:ref-update fin-ref (fn (n) (+ n 1)))))))
     (fin-count <- (eff:ref-get fin-ref))
     (let ensuring-ok =
       (and (== fin-count 1)
            (match ensured-items
              ((Cons x (Nil)) (== x 10))
              (_              False))))
     (eff:eff-succeed (and tx-cursor-ok pool-cursor-ok ensuring-ok)))))

;; ---------------------------------------------------------------------------
;; Group 7: `effect-server-identity` (Auth, Live RBAC, TOCTOU, CSRF, Flash)
;; ---------------------------------------------------------------------------

(eff:def-fn test-identity-subsystem ((budget-plist :raw) (db-url :string) -> :bool)
  (%run-bool-workflow
   budget-plist
   (sql:with-pool-spec (pool :url db-url :connections 4 :mvcc cl:t)
     (eff:eff-map-error
      (fn (e) (sql:SqlProtocolError (id:identity-error-message e)))
      (do
        (id:identity-init-with-key-string pool "0123456789abcdef0123456789abcdef")
        (uid              <- (id:identity-signup "alice@mandrill.test" "Str0ng!Passw0rd#2026"))
        (login-set-cookie <- (id:identity-login "alice@mandrill.test" "Str0ng!Passw0rd#2026"))
        (cookie-hdr       <- (%parse-cookie-pair login-set-cookie))

        ;; Live authentication & unprivileged-by-default verification + auth-ctx-username + process stats
        (proc-stats  <- (eff:eff-map-error
                         (fn (e) (id:IdentityIoError (eff:runtime-error-message e)))
                         (eff:runtime-process-stats)))
        (let proc-ok = (and (> (eff:process-stats-pid proc-stats) 0)
                            (> (eff:process-stats-rss-bytes proc-stats) 0)))
        (ctx0        <- (id:identity-authenticate-cookie cookie-hdr))
        (let uname-ok = (== (id:auth-ctx-username ctx0) "alice@mandrill.test"))
        (let rev0 = (id:auth-ctx-policy-revision ctx0))
        (unpriv-chk  <- (id:identity-check-permission cookie-hdr "articles:edit" rev0))
        (let unpriv-denied =
          (match unpriv-chk ((Err e) (id:identity-error-forbidden? e)) ((Ok _) False)))

        ;; Verify password without mutating cookies (good succeeds, wrong fails)
        (id:identity-verify-password "alice@mandrill.test" "Str0ng!Passw0rd#2026")
        (bad-pw-exit <- (eff:eff-exit (id:identity-verify-password "alice@mandrill.test" "Wrong!Pass#9999")))
        (let verify-pw-ok = (eff:exit-failed? bad-pw-exit))

        ;; RBAC admin enumeration + role rename/claim/delete + user role/claim CRUD
        (role-out       <- (id:identity-create-role "barista"))
        (let role-id  = (id:role-outcome-id role-out))
        (let stamp-v1 = (id:concurrency-stamp-raw (id:role-outcome-stamp role-out)))
        (roles-before   <- (id:identity-list-roles))
        (users-listed   <- (id:identity-list-users))
        (let list-ok =
          (and (eff:opt-some? (eff:find-by (fn (r) (== (id:role-record-name r) "barista")) roles-before))
               (eff:opt-some? (eff:find-by (fn (u) (and (== (id:account-record-username u) "alice@mandrill.test")
                                                        (not (id:account-record-locked-out? u))))
                                           users-listed))))
        (stale-ren-exit <- (eff:eff-exit (id:identity-rename-role role-id "stale-stamp" "head_barista")))
        (stamp-v2       <- (id:identity-rename-role role-id stamp-v1 "head_barista"))
        (stamp-v3       <- (id:identity-add-role-claim role-id (id:concurrency-stamp-raw stamp-v2)
                                                       "permission" "orders:brew"))
        (id:identity-assign-user-role (id:identity-user-id-raw uid) "head_barista")
        (id:identity-add-user-claim (id:identity-user-id-raw uid) "department" "roastery")
        (id:identity-remove-user-claim (id:identity-user-id-raw uid) "department" "roastery")
        (stamp-v4       <- (id:identity-remove-role-claim role-id (id:concurrency-stamp-raw stamp-v3)
                                                          "permission" "orders:brew"))
        (id:identity-delete-role role-id (id:concurrency-stamp-raw stamp-v4))
        (roles-after    <- (id:identity-list-roles))
        (let rbac-admin-ok =
          (and list-ok
               (eff:exit-failed? stale-ren-exit)
               (not (== (id:concurrency-stamp-raw stamp-v2) stamp-v1))
               (eff:opt-none? (eff:find-by (fn (r) (== (id:role-record-id r) role-id)) roles-after))))

        ;; Grant role claim -> policy_revision bumps -> stale rev0 rejected (TOCTOU!)
        (id:identity-grant-role-claim uid "editor" "articles:edit")
        (stale-chk <- (id:identity-check-permission cookie-hdr "articles:edit" rev0))
        (let toctou-ok =
          (match stale-chk ((Err e) (id:identity-error-conflict? e)) ((Ok _) False)))

        ;; Fresh authentication sees live granted permission
        (ctx1        <- (id:identity-authenticate-cookie cookie-hdr))
        (let rev1 = (id:auth-ctx-policy-revision ctx1))
        (granted-chk <- (id:identity-check-permission cookie-hdr "articles:edit" rev1))
        (let granted-ok =
          (match granted-chk ((Ok live-rev) (== live-rev rev1)) ((Err _) False)))

        ;; Method+URI-bound ProtectedRequestGrant CSRF mint + verify + wrong-URI rejection
        (csrf-tok       <- (id:identity-mint-csrf cookie-hdr "POST" "/cms/articles"))
        (csrf-grant     <- (id:identity-verify-csrf cookie-hdr "POST" "/cms/articles" csrf-tok))
        (wrong-uri-exit <- (eff:eff-exit (id:identity-verify-csrf cookie-hdr "POST" "/cms/other" csrf-tok)))
        (let csrf-ok = (and (== (id:protected-request-uri csrf-grant) "/cms/articles")
                            (eff:exit-failed? wrong-uri-exit)))

        ;; Encrypt-then-MAC session flash push/pop round-trip
        (flash-push-res   <- (id:identity-session-flash "" (id:FlashPush "Saved article")))
        (flash-cookie-hdr <- (%parse-cookie-pair (eff:opt-or "" (id:flash-result-set-cookie flash-push-res))))
        (flash-pop-res    <- (id:identity-session-flash flash-cookie-hdr id:FlashPop))
        (let flash-ok = (== (id:flash-result-message flash-pop-res) (Some "Saved article")))

        ;; Logout revokes live DB session
        (id:identity-logout cookie-hdr)
        (post-logout-exit <- (eff:eff-exit (id:identity-authenticate-cookie cookie-hdr)))
        (let logout-ok = (eff:exit-failed? post-logout-exit))

        (eff:eff-succeed
         (and (id:auth-ctx-authenticated? ctx0)
              proc-ok uname-ok verify-pw-ok rbac-admin-ok
              unpriv-denied toctou-ok granted-ok csrf-ok flash-ok logout-ok)))))))

;; ---------------------------------------------------------------------------
;; Group 8: `effect-server-web` (CSP/CORS/Vite/Static/Prometheus/i18n)
;; ---------------------------------------------------------------------------

(eff:def-fn test-web-and-i18n-subsystems ((budget-plist :raw) (static-dir :string) -> :bool)
  (%run-bool-workflow
   budget-plist
   (do
     (cfg <- (eff:eff-from-result
              (web:web-security-config
               :flags (:csp-nonce :hsts :cors :etag)
               :hsts-max-age (eff:seconds 365 d)
               :max-body (eff:bytes 1 mb)
               :csp "default-src 'self'; script-src 'self' 'nonce'"
               :cors "https://app.mandrill.test"
               :static-dir static-dir
               :default-locale "en-US")))
     (web:web-configure cfg)

     ;; CSP nonce + rendered header
     (csp1 <- (web:web-generate-csp-header))
     (csp2 <- (web:web-generate-csp-header))
     (let csp-ok =
       (and (eff:non-empty? (web:csp-header-nonce csp1))
            (not (== (web:csp-header-nonce csp1) (web:csp-header-nonce csp2)))
            (eff:str-contains? (web:csp-header-value csp1) (web:csp-header-nonce csp1))))

     ;; CORS origin allow & deny
     (cors-allow <- (web:web-check-cors-origin "https://app.mandrill.test"))
     (cors-deny  <- (web:web-check-cors-origin "https://evil.example"))
     (let cors-ok = (and cors-allow (not cors-deny)))

     ;; Runtime Vite manifest load + asset resolve
     (entry-cnt <- (web:web-load-vite-manifest static-dir))
     (resolved  <- (web:web-resolve-vite-asset "src/main.ts"))
     (let vite-ok = (and (>= entry-cnt 1) (== resolved "assets/app-deadbeef.js")))

     ;; Static file serving: 200 full, 206 byte range, traversal & manifest.json forbidden
     (full-resp     <- (web:web-read-static-file "assets/app-deadbeef.js" None None))
     (range-resp    <- (web:web-read-static-file "assets/app-deadbeef.js" (Some "bytes=0-6") None))
     (trav-exit     <- (eff:eff-exit (web:web-read-static-file "../secret.txt" None None)))
     (manifest-exit <- (eff:eff-exit (web:web-read-static-file "manifest.json" None None)))
     (let static-ok =
       (and (== (web:static-file-status full-resp) 200)
            (== (web:static-file-status range-resp) 206)
            (== (web:static-file-body-string range-resp) (Ok "console"))
            (eff:exit-failed? trav-exit)
            (eff:exit-failed? manifest-exit)))

     ;; Prometheus counter + exposition scrape
     (web:web-prometheus-inc-counter "mandrill_phase4_requests_total" "Phase 4 test counter" 7)
     (scrape-txt <- (web:web-prometheus-scrape))
     (let prom-ok = (eff:str-contains? scrape-txt "mandrill_phase4_requests_total 7"))

     ;; PinnedCatalog + LocalizedCatalog + parameterized args + typed `html:render-html` escaping
     (reg-cnt     <- (web:register-i18n-catalog *subsystems-i18n-catalog*))
     (fr-pin      <- (web:i18n-pin-catalog "fr-FR,en-US;q=0.5"))
     (fr-tr       <- (web:catalog-translate fr-pin "greeting"))
     (en-tr       <- (web:i18n-translate "en-US" "greeting"))
     (fr-args     <- (web:translate fr-pin :welcome :name "Ada" :count 3))
     (fr-xss      <- (web:catalog-translate fr-pin "xss-sample"))
     (fr-xss-args <- (web:catalog-translate-args fr-pin "welcome"
                       (make-list (Tuple "name" "<b>Ada</b>") (Tuple "count" "3"))))
     (escaped-html <-
       (eff:eff-map-error
        (fn (e) (web:WebProtocolError (html:html-error-message e)))
        (html:render-html
          (:p (web:localized-text fr-xss))
          (:span (web:localized-text fr-xss-args)))))
     (let i18n-ok =
       (and (>= reg-cnt 4)
            (> (web:pinned-catalog-generation-id fr-pin) 0)
            (== (web:localized-locale fr-tr) "fr-FR")
            (== (web:localized-text fr-tr) "Bonjour de Mandrill")
            (== (web:localized-text en-tr) "Hello from Mandrill")
            (== (web:localized-text fr-args) "Bienvenue Ada (3)")
            (eff:str-contains? escaped-html "&lt;script&gt;alert(1)&lt;/script&gt; &amp; bistro")
            (eff:str-contains? escaped-html "Bienvenue &lt;b&gt;Ada&lt;/b&gt; (3)")
            (not (eff:str-contains? escaped-html "<script>"))
            (not (eff:str-contains? escaped-html "<b>Ada</b>"))))

     (eff:eff-succeed (and csp-ok cors-ok vite-ok static-ok prom-ok i18n-ok)))))

;; ---------------------------------------------------------------------------
;; Group 9: `effect-cms` (3-Tier `@ui-sdk/web`, Sanitizer, TZ, `mer-extension`)
;; ---------------------------------------------------------------------------

(eff:def-fn test-cms-subsystem ((budget-plist :raw) -> :bool)
  (%run-bool-workflow
   budget-plist
   (do
     ;; Full `contentmgmt2` resource definition: list layout, detail sections, dashboard, filters,
     ;; actions, localized widgets, validated relations, SEO, sitemap, AND per-field form widgets
     ;; (including `:localized`, `:media`, `:typed-value`, and relation-backed fields!)
     (art-spec <- (eff:eff-from-result
                   (cms:cms-resource
                    :kind              :articles
                    :singular          "Article"
                    :plural            "Articles"
                    :permission-prefix :cms/articles
                    :page-size         20
                    :flags             (:localized :attachments :public-seo)
                    :route-mode        :split
                    :list              (:layout :featured
                                        :sections (:featured :results)
                                        :item-meta ((:label "Author" :label-key "meta.author")))
                    :detail            (:sections
                                        ((:key :overview :title "Overview"
                                          :fields ((:key :author :label "Author")
                                                   (:key :reading_time :label "Reading Time")))))
                    :filters           ((:key :status :param "status" :mode :single :label "Status"
                                         :allowed ("draft" "published")
                                         :options ((:value "draft" :label "Draft")
                                                   (:value "published" :label "Published"))))
                    :actions           ("create" "update" "delete")
                    :widgets           ((:widget-key "body" :scope "article"))
                    :relations         ((:name :tags :cardinality :many-to-many :target :tags
                                         :keys ((:source :id :target :id :type :string))
                                         :editor (:control :multi-select :save-mode :patch
                                                  :label-field :name :minimum 0 :maximum 5)))
                    :seo               (:page-type :article
                                        :indexable-list True
                                        :indexable-filtered-list False
                                        :indexable-detail True)
                    :sitemap           (:enabled True :route-name "/sitemap-articles.xml"
                                        :change-frequency :weekly :priority 0.8)
                    :form
                    ((:section :identity :title "Identity"
                       (:field :title  :widget :text   :label "Title"  :required True :placeholder "Article title")
                       (:field :status :widget :select :label "Status" :required True :default "draft"
                               :options (("draft" "Draft") ("published" "Published")))
                       (:field :tags   :widget :tags   :label "Tags"))
                     (:section :content :title "Editorial Content"
                       (:field :summary   :widget :textarea    :label "Summary" :rows 4)
                       (:field :body      :widget :localized   :label "Localized Body" :rows 6)
                       (:field :gallery   :widget :media       :label "Media Gallery")
                       (:field :rich-body :widget :typed-value :label "Rich Body"))
                     (:section :publishing :title "Publishing"
                       (:field :publish-at :widget :datetime :label "Publish At"
                               :secondary-name "time_zone" :secondary-value "America/New_York")
                       (:field :read-mins  :widget :duration :label "Reading Time" :default "5")
                       (:field :featured   :widget :checkbox :label "Featured")
                       (:field :origin-tag :widget :hidden   :default "cms"))))))
     (ext           <- (eff:eff-from-result (cms:mer-extension "/admin/cms" (singleton art-spec))))
     (mounted-perms <- (cms:cms-mount-extension ext budget-plist))
     (cms:cms-set-translations "en-US" (make-list (Tuple "common.create" "Create Article")
                                                  (Tuple "common.update" "Save Changes")))
     (let ext-ok =
       (and (== (cms:cms-extension-route-prefix ext) "/admin/cms")
            (cms:cms-extension-requires-cms-budget? ext)
            (cms:cms-extension-requires-store-capability? ext)
            (== mounted-perms
                (make-list "cms:articles:view" "cms:articles:create"
                           "cms:articles:edit" "cms:articles:delete"))))

     ;; `html5ever` sanitizer + content formats (`markdown`/`org`/`edn`) + shortcodes + slugify
     (clean-html  <- (cms:cms-sanitize-html "<p>Hello</p><script>alert(1)</script><b>World</b>"))
     (cols-edn    <- (cms:cms-storage-columns-for-format "edn" "{:blocks [:hero]}"))
     (src-stored  <- (cms:cms-source-from-stored-fields (Some "edn:{:blocks [:hero]}") None))
     (sc-html     <- (cms:cms-render-shortcodes
                      "Intro [[callout tone=\"info\" title=\"Note\" body=\"Read carefully\"]] [[cta label=\"Shop\" href=\"/shop\"]] [[link id=\"a1\" label=\"Guide\"]]"
                      (cms:data "a1" (:href "/articles/a1" :label "Guide"))))
     (asset-url   <- (cms:cms-resolve-asset-url "https://cdn.roastlog.test" "images/hero.webp"))
     (slug-str    <- (cms:cms-slugify "Hello, Espresso World! 2026" 32))
     (let content-ok =
       (and (eff:str-contains? clean-html "Hello")
            (not (eff:str-contains? clean-html "<script>"))
            (eff:str-contains? cols-edn "\"suppress_rendered_html\":true")
            (eff:str-contains? src-stored "\"format\":\"edn\"")
            (eff:str-contains? sc-html "Read carefully")
            (eff:str-contains? sc-html "/shop")
            (eff:str-contains? sc-html "/articles/a1")
            (eff:str-contains? asset-url "hero.webp")
            (== slug-str "hello-espresso-world-2026")))

     ;; Attachments algebra, `[[media ...]]`, & `media::contentmedia` derivation
     (att-norm    <- (cms:cms-normalize-attachments
                      (cms:data ((:asset-id "m1" :role "gallery") (:asset-id "m2" :role "gallery")))
                      "promote" "m2" "hero"))
     (media-sc    <- (cms:cms-media-shortcode "m2" "hero"))
     (cmedia-json <- (cms:cms-content-media-from-attachments
                      (cms:data ((:asset-id "v1" :role "hero" :content-type "video/mp4"
                                  :url "https://cdn.roastlog.test/v1.mp4"
                                  :thumbnail-url "https://cdn.roastlog.test/v1.jpg"
                                  :title "Roast Demo")))))
     (let media-ok =
       (and (eff:str-contains? att-norm "\"asset_id\":\"m2\"")
            (eff:str-contains? media-sc "m2")
            (eff:str-contains? cmedia-json "\"items\":")
            (eff:str-contains? cmedia-json "\"video\":")))

     ;; Localized drafts, description JSON, & W13 authoring fence repair + SSE patch
     (loc-drafts  <- (cms:cms-collect-localized-drafts
                      (cms:data :description_en "English summary" :description_fr "Resume francais")
                      (make-list "en" "fr") "description" False))
     (desc-json   <- (cms:cms-serialize-localized-descriptions
                      (cms:data ((:language "en" :value "Hello") (:language "fr" :value "Bonjour")))))
     (desc-parsed <- (cms:cms-parse-localized-descriptions (make-list "en" "fr") desc-json))
     (repaired    <- (cms:cms-parse-authoring-fields-json "```json
{\"fields\":{\"title\":\"Bonjour\"}}
```"))
     (auth-sse    <- (cms:cms-build-authoring-sse-patch
                      (cms:data :mode "translated" :status-text "Done"
                                :translated-signals (:title_fr "Bonjour"))))
     (let loc-ok =
       (and (eff:str-contains? loc-drafts "English summary")
            (eff:str-contains? desc-json "Bonjour")
            (eff:str-contains? desc-parsed "Bonjour")
            (eff:str-contains? repaired "Bonjour")
            (eff:str-contains? auth-sse "datastar-patch-signals")))

     ;; Queries, filters, composite relations, builtin validation contracts, & actions
     (toks-json   <- (cms:cms-tokenize-search "single origin ethiopia" 4))
     (toggle-url  <- (cms:cms-filter-toggle-url "/admin/cms/articles?page=3" "status" "status" "single" "published" True))
     (tag1-tok    <- (eff:eff-map-error
                      (fn (e) (cms:CmsInvalidArg (eff:runtime-error-message e)))
                      (eff:json-encode (cms:data "Target" "tags" "Tag" ""
                                                 "Keys" (:arr (:obj "Field" "id" "Type" "string" "Text" "tag-1"))))))
     (tag2-tok    <- (eff:eff-map-error
                      (fn (e) (cms:CmsInvalidArg (eff:runtime-error-message e)))
                      (eff:json-encode (cms:data "Target" "tags" "Tag" ""
                                                 "Keys" (:arr (:obj "Field" "id" "Type" "string" "Text" "tag-2"))))))
     (rel-sel     <- (cms:cms-parse-relation-selection "articles" "tags" tag1-tok))
     (rel-val     <- (cms:cms-validate-relation-rows "articles" "tags"
                      (cms:data :rows ((:selection tag1-tok) (:selection tag2-tok)))))
     (contract-ok <- (cms:cms-validate-builtin-contract "#MutationResultVM"
                      (cms:data "Kind" "articles" "Action" "create" "RedirectRoute" "/admin/cms/articles")))
     (actions-new <- (cms:cms-resolve-actions "articles" "new" "en-US"))
     (let query-rel-ok =
       (and (eff:str-contains? toks-json "ethiopia")
            (eff:str-contains? toggle-url "status=published")
            (not (eff:str-contains? toggle-url "page=3"))
            (eff:str-contains? rel-sel "tag-1")
            (eff:str-contains? rel-val "\"valid\":true")
            (eff:str-contains? contract-ok "\"valid\":true")
            (eff:str-contains? actions-new "translate")))

     ;; Temporal: IANA tz, short date, duration breakdown, & temporal status
     (tz-valid        <- (cms:cms-validate-timezone "America/New_York"))
     (tz-invalid-exit <- (eff:eff-exit (cms:cms-validate-timezone "Mars/Olympus_Mons")))
     (short-date      <- (cms:cms-format-localized-date-short "2026-06-15T14:00:00Z" "America/New_York"))
     (dur-json        <- (cms:cms-normalize-duration "1h 30m"))
     (t-status        <- (cms:cms-temporal-status "2026-06-15T14:00:00Z" "2h" 1781535600))
     (let tz-ok =
       (and (== tz-valid "America/New_York")
            (eff:exit-failed? tz-invalid-exit)
            (eff:non-empty? short-date)
            (eff:str-contains? dur-json "\"minutes\":90")
            (== t-status "active")))

     ;; Full SEO head, Schema.org JSON-LD (object + video), filtered SEO, rich sitemap & `<sitemapindex>`
     (seo-full    <- (cms:cms-render-seo-head-full
                      (cms:data :title "RoastLog Journal" :description "Guides"
                                :url "https://roastlog.test/articles" :robots "index,follow"
                                :image "https://roastlog.test/og.png")))
     (jsonld-obj  <- (cms:cms-build-json-ld "object"
                      (cms:data :schema-type "Article" :name "Pour-Over Guide"
                                :url "https://roastlog.test/articles/pour-over")))
     (jsonld-vid  <- (cms:cms-build-json-ld "video"
                      (cms:data :title "Dial-In" :url "https://roastlog.test/v.mp4"
                                :thumbnail-url "https://roastlog.test/v.jpg"
                                :published-at "2026-06-01")))
     (filt-seo    <- (cms:cms-filtered-list-seo "articles"
                      (cms:data :origin "https://roastlog.test" :path "/articles"
                                :has-filters True)))
     (sm-rich     <- (cms:cms-build-sitemap-entries-xml
                      (cms:data ((:loc "https://roastlog.test/articles/a1"
                                  :lastmod "2026-06-15" :changefreq "weekly" :priority 0.8
                                  :alternates ((:lang "fr" :url "https://roastlog.test/fr/articles/a1")))))))
     (sm-index    <- (cms:cms-build-sitemap-index-xml "https://roastlog.test" 10))
     (let seo-ok =
       (and (eff:str-contains? seo-full "roastlog.test/og.png")
            (eff:str-contains? jsonld-obj "\"@type\":\"Article\"")
            (eff:str-contains? jsonld-vid "VideoObject")
            (eff:str-contains? filt-seo "\"robots\":\"noindex,follow\"")
            (eff:str-contains? sm-rich "<changefreq>weekly</changefreq>")
            (eff:str-contains? sm-rich "xhtml:link")
            (eff:str-contains? sm-index "<sitemapindex")))

     ;; Bind custom `:typed-value` editor and render POPULATED Tier-1 list, detail, form, dashboard, & SSE
     (cms:set-field-editor :articles :rich-body
       (html:html-frag
         (:div :data-custom-editor "prosemirror" (:textarea :name "rich_body"))))
     (pop-list <- (cms:cms-render-list-page "articles"
                   (cms:data :locale "en-US" :base-path "/admin/cms" :csrf-token "csrf-list-99"
                             :manage-view True :active-filters (:status "published")
                             :items ((:id "a1" :title "Ethiopian Washed" :slug "ethiopian-washed" :status "published")
                                     (:id "a2" :title "Kenya AA Notes" :slug "kenya-aa" :status "published")))))
     (pop-detail <- (cms:cms-render-detail-page "articles"
                     (cms:data :id "a1" :title "Ethiopian Washed" :slug "ethiopian-washed"
                               :status "published" :locale "en-US" :base-path "/admin/cms"
                               :csrf-token "csrf-det-99" :manage-view True
                               :body-html "<p>Bright citrus</p><script>bad()</script>"
                               :fields ((:key "author" :label "Author" :value "Ada")))))
     (pop-form <- (cms:cms-render-form-page "articles"
                   (cms:data :mode "edit" :record-id "a1" :locale "en-US" :base-path "/admin/cms"
                             :csrf-token "csrf-form-99"
                             :locales ("en-US" "fr-FR")
                             :authoring-stream-url "/admin/cms/articles/translate"
                             :values (:title "Ethiopian Washed" :status "published")
                             :localized-values (:body (:obj "en-US" (:value "Hello" :format "markdown")
                                                            "fr-FR" (:value "Bonjour" :format "org")))
                             :relations (:tags (:options ((:selection tag1-tok :label "Single Origin"))
                                                :selected ((:selection tag1-tok :label "Single Origin"))))
                             :issues ((:code "required" :field "summary" :message "Summary is required")))))
     (pop-dash <- (cms:cms-render-dashboard-page "dashboard"
                   (cms:data :title "RoastLog CMS" :base-path "/admin/cms"
                             :sections ((:key "articles" :title "Articles"
                                         :metrics ((:key "total" :label "Total" :value "42")))))))
     (search-sse <- (cms:cms-render-search-sse "#cms-list-articles" "<div>Row</div>" "listUrl" "/admin/cms/articles?q=washed" True))
     (let tier1-ok =
       (and (eff:str-contains? pop-list "Ethiopian Washed")
            (eff:str-contains? pop-list "csrf-list-99")
            (eff:str-contains? pop-detail "Ethiopian Washed")
            (eff:str-contains? pop-detail "Bright citrus")
            (not (eff:str-contains? pop-detail "<script>"))
            (eff:str-contains? pop-form "<ui-input")
            (eff:str-contains? pop-form "Ethiopian Washed")
            (eff:str-contains? pop-form "Summary is required")
            (eff:str-contains? pop-form "<ui-tabs")
            (eff:str-contains? pop-form "data-custom-editor=\"prosemirror\"")
            (eff:str-contains? pop-form "Save Changes")
            (eff:str-contains? pop-dash "RoastLog CMS")
            (eff:str-contains? pop-dash "42")
            (eff:str-contains? search-sse "datastar-patch-elements")
            (eff:str-contains? search-sse "datastar-patch-signals")))

     ;; Tier 3: Pure View-Model projection via `CmsStoreCapability` & `cms-build-form-page-vm`
     (q        <- (eff:eff-from-result (cms:list-query :kind :articles :locale :en-US :page 1 :page-size 20)))
     (list-res <- (cms:cms-query-list q))
     (let list-vm = (cms:cms-build-list-page-vm art-spec list-res "en-US" "/admin/cms" True))
     (let form-vm = (cms:cms-build-form-page-vm art-spec "new" "New Article" "en-US"
                                                "/admin/cms/articles" "/admin/cms/articles" "csrf-3"
                                                (eff:params-empty) (eff:params-empty)))
     (let tier3-ok =
       (and (== (cms:list-vm-kind list-vm) "articles")
            (== (cms:list-vm-create-href list-vm) (Some "/admin/cms/articles/new"))
            (== (cms:cms-pagination-total-pages (cms:list-vm-pagination list-vm)) 1)
            (== (eff:list-count (cms:form-vm-fields form-vm)) 11)))

     ;; Tier 2: Targeted `SharedHtml` overrides on ALL 4 page kinds (`:list`, `:detail`, `:form`, `:dashboard`)
     (cms:set-html-override :articles :list
       (html:html-frag (:main :data-tier "2-list" (:h1 "Override List"))))
     (cms:set-html-override :articles :detail
       (html:html-frag (:main :data-tier "2-detail" (:h1 "Override Detail"))))
     (cms:set-html-override :articles :form
       (html:html-frag (:main :data-tier "2-form" (:h1 "Override Form"))))
     (cms:set-html-override :articles :dashboard
       (html:html-frag (:main :data-tier "2-dash" (:h1 "Override Dashboard"))))
     (t2-list <- (cms:cms-render-canonical-page "articles" cms:CmsPageList "" ""))
     (t2-det  <- (cms:cms-render-canonical-page "articles" cms:CmsPageDetail "" ""))
     (t2-form <- (cms:cms-render-canonical-page "articles" cms:CmsPageForm "" ""))
     (t2-dash <- (cms:cms-render-canonical-page "articles" cms:CmsPageDashboard "" ""))
     (let tier2-ok =
       (and (eff:str-contains? t2-list "Override List")
            (eff:str-contains? t2-det  "Override Detail")
            (eff:str-contains? t2-form "Override Form")
            (eff:str-contains? t2-dash "Override Dashboard")))

     (eff:eff-succeed (and ext-ok content-ok media-ok loc-ok query-rel-ok tz-ok seo-ok tier1-ok tier3-ok tier2-ok)))))

;; ---------------------------------------------------------------------------
;; Group 10: `effect-cms` Reverse `CmsCapabilityCall` Async `EventRing` Flow
;; (ZERO Tokio -> SBCL Callbacks — Populated List, Detail, & Media Resolve!)
;; ---------------------------------------------------------------------------

(eff:def-fn test-cms-async-capability-roundtrip ((budget-plist :raw) -> :bool)
  (let ((res
          (do
            (let cfg = (eff:scheduler-config :workers 2 :batch 16 :poll-ms 25))
            (rt-h <- (eff:runtime-create budget-plist))
            (let cancel-tok =
              (match (eff:run-effect-sync (the (eff:Effect Unit Unit eff:CancellationToken)
                                               (eff:cancellation-new))
                                          Unit)
                ((eff:Succeeded tok) tok)
                (_ (error "failed to create test cancellation token"))))
            (let env = (make-full-subsystem-env rt-h cancel-tok))
            (let run-res =
              (do
                (sched <- (eff:scheduler-create rt-h cfg))
                (if (eff:scheduler-start sched)
                    (let* ((prog
                             (do
                               (spec <- (eff:eff-from-result
                                         (cms:cms-resource
                                          :kind :articles :singular "Article" :plural "Articles"
                                          :permission-prefix :cms/articles :page-size 20 :flags (:none))))
                               (ext  <- (eff:eff-from-result (cms:mer-extension "/admin/cms" (singleton spec))))
                               (cms:cms-register-resource spec)
                               (cms:with-cms-worker
                                sched budget-plist ext
                                (do
                                  ;; Defect #1 verification: consumer rows + real CSRF appear in rendered HTML!
                                  (list-html   <- (cms:cms-request-list-page "articles" "en-US" "/admin/cms" "real-csrf-tok-77" True))
                                  (detail-html <- (cms:cms-request-detail-page "articles" "art-1" "en-US" "/admin/cms" "real-csrf-det-88" True))
                                  (media-json  <- (cms:cms-request-media-resolve "articles" (eff:octets-from-string "asset-1")))
                                  (eff:eff-succeed
                                   (and (eff:str-contains? list-html "Hello CMS")
                                        (eff:str-contains? list-html "real-csrf-tok-77")
                                        (not (eff:str-contains? list-html "\"csrf_token\""))
                                        (eff:str-contains? detail-html "Hello CMS")
                                        (eff:str-contains? media-json "/assets/media/hero.webp")))))))
                           (ex (eff:scheduler-run-effect sched prog env))
                           (stopped? (eff:scheduler-stop sched False)))
                      (Ok (match ex
                            ((eff:Succeeded ok?) (and stopped? ok?))
                            (_ False))))
                    (Ok False))))
            (let destroy-res = (eff:runtime-destroy rt-h))
            (passed <- run-res)
            (report <- destroy-res)
            (Ok (and passed (eff:shutdown-report-clean? report))))))
    (match res
      ((Ok ok?) ok?)
      ((Err _) False))))

;; ---------------------------------------------------------------------------
;; Group 16: Feature 2 First-Imposition Builders, `web-static-file-meta`,
;;           & `with-prometheus-loopback`
;; ---------------------------------------------------------------------------

(eff:def-fn test-feature2-first-imposition ((budget-plist :raw) (static-dir :string) -> :bool)
  (%run-bool-workflow
   budget-plist
   (do
     ;; 1. `effect-server` First-Imposition builders (defaults + overrides + field accessors + runtime configure)
     (let srv-def = (srv:server-config))
     (let srv-cfg = (srv:server-config :protocols srv:ProtoHttp1And2 :drain-timeout-ms (eff:ms 3 s)))
     (let ws-def  = (srv:ws-options))
     (let ws-cfg  = (srv:ws-options :max-frame-bytes (eff:bytes 32 kb)))
     (let mp-def  = (srv:multipart-policy))
     (let mp-cfg  = (srv:multipart-policy :max-headers 16))
     (let sse-def = (srv:sse-policy))
     (let sse-cfg = (srv:sse-policy :frame-bytes (eff:bytes 32 kb)))
     (eff:eff-map-error
      (fn (e) (web:WebProtocolError (srv:server-error-message e)))
      (do
        (srv:server-configure srv-cfg)
        (srv:server-configure-ws-options ws-cfg)
        (srv:server-configure-multipart-policy mp-cfg)
        (srv:server-configure-sse-policy sse-cfg)))
     (let srv-ok =
       (and (== (srv:server-config-protocols srv-def) srv:ProtoHttp1And2)
            (== (srv:server-config-drain-timeout-ms srv-def) (eff:ms 2 s))
            (== (srv:server-config-protocols srv-cfg) srv:ProtoHttp1And2)
            (== (srv:server-config-drain-timeout-ms srv-cfg) (eff:ms 3 s))
            (== (srv:ws-options-max-frame-bytes ws-def) (eff:bytes 64 kb))
            (== (srv:ws-options-max-frame-bytes ws-cfg) (eff:bytes 32 kb))
            (== (srv:multipart-policy-max-headers mp-def) 32)
            (== (srv:multipart-policy-max-headers mp-cfg) 16)
            (== (srv:sse-policy-frame-bytes sse-def) (eff:bytes 64 kb))
            (== (srv:sse-policy-frame-bytes sse-cfg) (eff:bytes 32 kb))))

     ;; 2. `effect-server-web` First-Imposition builders + ACL2 validation
     (let wp-def   = (web:web-policy-config))
     (let wp-cfg   = (web:web-policy-config :hsts-max-age-secs (eff:seconds 1 d)))
     (let i18n-cfg = (web:i18n-limits-config :max-keys 500))
     (let oc-cfg   = (web:output-cache-config
                      :name "t"
                      :response-bytes (eff:bytes 16 kb)
                      :key-bytes (eff:bytes 256 b)
                      :entries 32
                      :maximum-active 4
                      :retain-ms (eff:ms 10 s)))
     (let prb      = (web:availability-probe :name "db"))
     (let av-cfg   = (web:availability-config
                      :service "svc"
                      :per-probe-timeout-ms (eff:ms 1 s)
                      :overall-timeout-ms (eff:ms 2 s)
                      :probes (make-list prb)))
     (let prom-cfg = (web:prometheus-host-config :bind-addr "127.0.0.1:0"))
     (let web-builders-ok =
       (and (== (web:web-policy-hsts-max-age-secs wp-def) 0)
            (== (web:web-policy-hsts-max-age-secs wp-cfg) (eff:seconds 1 d))
            (== (web:i18n-limits-max-keys i18n-cfg) 500)
            (== (web:output-cache-config-name oc-cfg) "t")
            (== (web:output-cache-config-response-bytes oc-cfg) (eff:bytes 16 kb))
            (== (web:output-cache-config-key-bytes oc-cfg) (eff:bytes 256 b))
            (== (web:output-cache-config-entries oc-cfg) 32)
            (== (web:output-cache-config-maximum-active oc-cfg) 4)
            (== (web:output-cache-config-retain-ms oc-cfg) (eff:ms 10 s))
            (== (web:availability-probe-name prb) "db")
            (== (web:availability-config-service av-cfg) "svc")
            (== (web:availability-config-per-probe-timeout-ms av-cfg) (eff:ms 1 s))
            (== (web:availability-config-overall-timeout-ms av-cfg) (eff:ms 2 s))
            (== (web:prometheus-host-bind-addr prom-cfg) "127.0.0.1:0")
            (match (web:validate-web-policy-config wp-cfg) ((Ok _) True) ((Err _) False))
            (match (web:validate-i18n-limits-config i18n-cfg) ((Ok _) True) ((Err _) False))
            (match (web:validate-output-cache-config oc-cfg) ((Ok _) True) ((Err _) False))
            (match (web:validate-availability-config av-cfg) ((Ok _) True) ((Err _) False))
            (match (web:validate-prometheus-host-config prom-cfg) ((Ok _) True) ((Err _) False))))

     ;; 3. `web:with-prometheus-loopback` bracket lifecycle
     (prom-ok <-
       (web:with-prometheus-loopback
        (web:prometheus-host-config :bind-addr "127.0.0.1:0")
        (fn (port) (eff:eff-succeed (> port 0)))))

     ;; 4. `web:web-static-file-meta` against the live Vite fixture directory
     (sec-cfg <- (eff:eff-from-result
                  (web:web-security-config
                   :flags (:etag)
                   :hsts-max-age (eff:seconds 1 d)
                   :max-body (eff:bytes 1 mb)
                   :static-dir static-dir
                   :default-locale "en-US")))
     (web:web-configure sec-cfg)
     (sf-meta <- (web:web-static-file-meta "assets/app-deadbeef.js" None None))
     (let sf-meta-ok =
       (and (== (web:static-file-meta-status sf-meta) 200)
            (> (web:static-file-meta-total-size sf-meta) 0)
            (eff:non-empty? (web:static-file-meta-headers sf-meta))
            (> (eff:octets-length (web:static-file-meta-body sf-meta)) 0)))

     ;; 5. `effect-sql` First-Imposition builders + ACL2 validation
     (let sql-def = (sql:sql-pool-open-config :url ":memory:"))
     (let sql-cfg = (sql:sql-pool-open-config :url ":memory:" :max-connections 2 :busy-timeout-ms (eff:ms 2 s)))
     (let mig-v2  = (sql:migration-spec-v2 :version 1 :up-sql "CREATE TABLE t (id INTEGER);"))
     (let vq      = (sql:sql-verification-query :name "q1" :sql "SELECT 1"))
     (let sql-ok =
       (and (== (sql:sql-pool-open-config-url sql-def) ":memory:")
            (== (sql:sql-pool-open-config-url sql-cfg) ":memory:")
            (== (sql:sql-pool-open-config-max-connections sql-cfg) 2)
            (== (sql:sql-pool-open-config-busy-timeout-ms sql-cfg) (eff:ms 2 s))
            (match (sql:validate-pool-open-config sql-def) ((Ok _) True) ((Err _) False))
            (match (sql:validate-pool-open-config sql-cfg) ((Ok _) True) ((Err _) False))
            (== (sql:migration-spec-v2-version mig-v2) 1)
            (== (sql:migration-spec-v2-up-sql mig-v2) "CREATE TABLE t (id INTEGER);")
            (== (sql:sql-verification-query-name vq) "q1")
            (== (sql:sql-verification-query-sql vq) "SELECT 1")))

     (eff:eff-succeed (and srv-ok web-builders-ok prom-ok sf-meta-ok sql-ok)))))

;; ---------------------------------------------------------------------------
;; Group 17: Feature 3 First-Imposition Builders & Scoped `with-*` Brackets
;;           (`effect-server-identity`, `effect-html`, `effect-cms`)
;; ---------------------------------------------------------------------------

(eff:def-fn test-feature3-first-imposition ((budget-plist :raw) -> :bool)
  (%run-bool-workflow
   budget-plist
   (do
     ;; 1. `effect-server-identity` First-Imposition builders & `==` parity with defaults
     (let id-def   = (id:identity-config))
     (let id-cfg   = (id:identity-config :cookie-path "/app" :session-ttl-secs (eff:seconds 2 h)))
     (let id2-def  = (id:identity-config-v2))
     (let id2-cfg  = (id:identity-config-v2 :password-min-length 10 :lockout-max-failed-attempts 3))
     (let id-ok =
       (and (== id-def (id:default-identity-config))
            (== id2-def (id:default-identity-config-v2))
            (== (id:identity-config-cookie-path id-def) "/")
            (== (id:identity-config-cookie-path id-cfg) "/app")
            (== (id:identity-config-session-ttl-secs id-cfg) (eff:seconds 2 h))
            (== (id:identity-config-v2-password-min-length id2-def) 6)
            (== (id:identity-config-v2-password-min-length id2-cfg) 10)
            (== (id:identity-config-v2-lockout-max-failed-attempts id2-def) 5)
            (== (id:identity-config-v2-lockout-max-failed-attempts id2-cfg) 3)))

     ;; 2. `effect-html` First-Imposition builders + `html-runtime-configure`
     (let hr-def   = (html:html-runtime-config))
     (let hr-cfg   = (html:html-runtime-config :max-concurrent-streams 8))
     (let susp-def = (html:html-suspense-config))
     (let susp-cfg = (html:html-suspense-config :max-boundaries 2 :shadow-mode html:ShadowRootClosed))
     (let slot-v2  = (html:html-suspense-slot-v2 :name "s1" :ok-markup "slot-ok"))
     (let ds-def   = (html:datastar-patch-options))
     (let ds-opts  = (html:datastar-patch-options :selector "#box" :use-view-transition True))
     (html:html-runtime-configure hr-cfg)
     (let html-builders-ok =
       (and (== (html:html-runtime-config-max-concurrent-streams hr-def) 4)
            (== (html:html-runtime-config-max-concurrent-streams hr-cfg) 8)
            (== (html:html-suspense-config-max-boundaries susp-def) 0)
            (== (html:shadow-root-mode->u32 (html:html-suspense-config-shadow-mode susp-def))
                (html:shadow-root-mode->u32 html:ShadowRootOpen))
            (== (html:html-suspense-config-max-boundaries susp-cfg) 2)
            (== (html:shadow-root-mode->u32 (html:html-suspense-config-shadow-mode susp-cfg))
                (html:shadow-root-mode->u32 html:ShadowRootClosed))
            (== (html:html-suspense-slot-v2-name slot-v2) "s1")
            (== (html:html-suspense-slot-v2-ok-markup slot-v2) "slot-ok")
            (== (html:datastar-patch-options-use-view-transition? ds-def) False)
            (== (html:datastar-patch-options-selector ds-opts) "#box")
            (== (html:datastar-patch-options-use-view-transition? ds-opts) True)))

     ;; 2b. `html:with-suspense-v2` bracket lifecycle (begin -> submit -> finish)
     (susp-doc <-
       (html:with-suspense-v2
        (html:html-suspense-config :max-boundaries 1 :shadow-mode html:ShadowRootOpen)
        (fn (h)
          (do
            (html:html-suspense-submit-slot-v2 h 0 slot-v2)
            (html:html-suspense-finish h)))))
     (let susp-v2-ok = (eff:str-contains? susp-doc "slot-ok"))

     ;; 2c. `html:with-http-suspense-v2` bracket lifecycle on a synthetic request
     (hs-req-id <-
       (eff:eff-map-error
        (fn (e) (html:HtmlProtocolError (srv:server-error-message e)))
        (do
          (srv:server-register-route
           (srv:route-spec :id 1701 :name :f3-http-suspense :pattern "/f3/http-suspense" :method :get))
          (srv:server-inject-synthetic-request
           srv:MethodGet "/f3/http-suspense" "" Nil (eff:octets-empty)))))
     (html:with-html-sink
       (fn (prefix-sink)
         (do
           (html:html-sink-open-tag prefix-sink "main" False)
           (html:html-sink-text prefix-sink "shell-pre")
           (html:with-html-sink
             (fn (suffix-sink)
               (do
                 (html:html-sink-text suffix-sink "shell-post")
                 (html:html-sink-close-tag suffix-sink "main")
                 (html:with-http-suspense-v2
                  hs-req-id prefix-sink suffix-sink 1
                  (html:html-suspense-config :max-boundaries 1 :shadow-mode html:ShadowRootOpen)
                  (fn (rid)
                    (html:with-html-sink
                      (fn (chunk-sink)
                        (do
                          (html:html-sink-text chunk-sink "http-slot-ok")
                          (eff:eff-void
                           (html:html-http-suspense-resolve-slot-v2
                            rid "s1" chunk-sink html:SlotFaultOk)))))))))))))
     (hs-resp <-
       (eff:eff-map-error
        (fn (e) (html:HtmlProtocolError (srv:server-error-message e)))
        (srv:server-read-synthetic-response hs-req-id)))
     (let http-susp-v2-ok =
       (and (== (srv:synthetic-response-status hs-resp) 200)
            (match (srv:synthetic-response-body-string hs-resp)
              ((Ok body) (eff:str-contains? body "http-slot-ok"))
              ((Err _) False))))

     ;; 2d. `html:with-progressive` bracket lifecycle on a synthetic request
     (prog-req-id <-
       (eff:eff-map-error
        (fn (e) (html:HtmlProtocolError (srv:server-error-message e)))
        (do
          (srv:server-register-route
           (srv:route-spec :id 1702 :name :f3-progressive :pattern "/f3/progressive" :method :get))
          (srv:server-inject-synthetic-request
           srv:MethodGet "/f3/progressive" "" Nil (eff:octets-empty)))))
     (html:with-html-sink
       (fn (shell-sink)
         (do
           (html:html-sink-open-tag shell-sink "main" False)
           (html:html-stream-outlet shell-sink)
           (html:html-sink-close-tag shell-sink "main")
           (html:with-progressive
            prog-req-id shell-sink
            (fn (h)
              (html:with-html-sink
                (fn (chunk-sink)
                  (do
                    (html:html-sink-text chunk-sink "outlet-chunk")
                    (html:html-progressive-emit-outlet h chunk-sink)))))))))
     (prog-resp <-
       (eff:eff-map-error
        (fn (e) (html:HtmlProtocolError (srv:server-error-message e)))
        (srv:server-read-synthetic-response prog-req-id)))
     (let prog-ok =
       (and (== (srv:synthetic-response-status prog-resp) 200)
            (match (srv:synthetic-response-body-string prog-resp)
              ((Ok body) (eff:str-contains? body "outlet-chunk"))
              ((Err _) False))))

     ;; 3. `effect-cms` First-Imposition builders + platform configure & checks
     (let cp-def   = (cms:cms-platform-config))
     (let cp-cfg   = (cms:cms-platform-config :route-mode cms:CmsRouteUnified :default-page-size 50))
     (let acc-req  = (cms:cms-access-check-request :kind "posts" :action cms:CmsActionView :is-authenticated True))
     (let dash-req = (cms:cms-dashboard-filter-request :is-authenticated True))
     (let rte-req  = (cms:cms-route-resolve-request :kind "posts"))
     (let up-spec  = (cms:cms-media-upload-spec :filename "hero.png" :size-bytes (eff:bytes 16 kb) :max-bytes (eff:bytes 1 mb)))
     (let mp-q     = (cms:cms-media-picker-query-spec :search "hero" :limit 10))
     (cms-checks-ok <-
       (eff:eff-map-error
        (fn (e) (html:HtmlProtocolError (cms:cms-error-message e)))
        (do
          (post-spec <- (eff:eff-from-result
                         (cms:cms-resource
                          :kind :posts :singular "Post" :plural "Posts"
                          :permission-prefix :cms/posts :page-size 20 :flags (:none))))
          (cms:cms-register-resource post-spec)
          (cms:cms-platform-configure cp-cfg)
          (acc-dec  <- (cms:cms-access-check-resource acc-req))
          (dash-res <- (cms:cms-dashboard-filter-resources dash-req))
          (rte-res  <- (cms:cms-route-set-resolve rte-req))
          (up-res   <- (cms:cms-media-validate-upload up-spec))
          (mp-res   <- (cms:cms-media-picker-query mp-q))
          (eff:eff-succeed
           (and (== (cms:cms-route-mode->u32 (cms:cms-platform-config-route-mode cp-def))
                    (cms:cms-route-mode->u32 cms:CmsRouteSplit))
                (== (cms:cms-route-mode->u32 (cms:cms-platform-config-route-mode cp-cfg))
                    (cms:cms-route-mode->u32 cms:CmsRouteUnified))
                (== (cms:cms-platform-config-default-page-size cp-cfg) 50)
                (== (cms:cms-access-check-request-kind acc-req) "posts")
                (== (cms:cms-access-action->u32 (cms:cms-access-check-request-action acc-req))
                    (cms:cms-access-action->u32 cms:CmsActionView))
                (cms:cms-access-check-request-is-authenticated? acc-req)
                (cms:cms-dashboard-filter-request-is-authenticated? dash-req)
                (== (cms:cms-route-resolve-request-kind rte-req) "posts")
                (== (cms:cms-media-upload-spec-filename up-spec) "hero.png")
                (== (cms:cms-media-upload-spec-size-bytes up-spec) (eff:bytes 16 kb))
                (== (cms:cms-media-upload-spec-max-bytes up-spec) (eff:bytes 1 mb))
                (== (cms:cms-media-picker-query-search mp-q) "hero")
                (== (cms:cms-media-picker-query-limit mp-q) 10)
                (>= (cms:cms-access-decision-http-status acc-dec) 200)
                (eff:non-empty? dash-res)
                (eff:non-empty? rte-res)
                (eff:non-empty? up-res)
                (eff:non-empty? mp-res))))))

     (eff:eff-succeed (and id-ok html-builders-ok susp-v2-ok http-susp-v2-ok prog-ok cms-checks-ok)))))

;; ---------------------------------------------------------------------------
;; Group 18: Universal Cross-FFI Rust Crate Logging, In-Flight Tracking,
;; Universal Non-MER OTLP Transport Handler, & Complete Web/i18n Wrappers
;; ---------------------------------------------------------------------------

(eff:def-fn test-cross-ffi-observability-otlp-and-web-wrappers ((budget-plist :raw) (vite-dir :string) -> :bool)
  (%run-bool-workflow
   budget-plist
   (do
     ;; 1. Real per-crate Rust runtime logging (`effect_sql::*`) + opt-in EventRing & CL fiber tracing from CL (ZERO MER!)
     (otel:otel-configure-tracing
      "off,effect_sql=debug,effect::fiber=debug,mandrill_runtime::event_ring=debug"
      True)
     ;; Verify live CL in-flight fiber/task snapshot (`eff:inflight-fibers`) + opt-in `effect::fiber` logs
     (fiber-obs-ok <-
       (otel:with-span "cl.cross_ffi.fibers" :kind :internal
         (do
           (latch <- (eff:latch-make 1))
           (child-fib <- (eff:fork (eff:latch-await latch)))
           (live-fibers <- (eff:inflight-fibers))
           (eff:latch-count-down latch)
           (_ <- (eff:fiber-join child-fib))
           (fib-logs <- (otel:otel-read-recent-logs))
           (let saw-child =
             (eff:opt-some?
              (eff:find-by (fn (f)
                             (== (eff:FiberId (eff:inflight-fiber-id f))
                                 (eff:fiber-id child-fib)))
                           live-fibers)))
           (eff:eff-succeed
            (and saw-child
                 (>= (length live-fibers) 2)
                 (eff:str-contains? fib-logs "effect::fiber")
                 (eff:str-contains? fib-logs "fiber.started")
                 (eff:str-contains? fib-logs "fiber.completed"))))))
     (sql-and-logs-ok <-
       (otel:with-span "cl.cross_ffi.sql" :kind :internal
         (do
           (sql-ok <-
             (eff:eff-map-error
              (fn (e) (eff:RtIoError (sql:sql-error-message e)))
              (sql:with-pool-spec (pool :url ":memory:" :connections 2 :mvcc cl:t)
                (do
                  (sql:migrate-up pool *test-items-migrations*)
                  (sql:with-tx pool
                    (fn (tx)
                      (do
                        (sql:tx-exec tx %insert-test-item :slug "ffi-obs" :title "FFI Obs" :score (the I64 1))
                        (eff:eff-succeed True))))))))
           (sql-logs <- (otel:otel-read-recent-logs))
           (eff:eff-succeed
            (and sql-ok
                 ;; Real Rust `crates/effect_sql` native tracing logs (not spoofed!)
                 (eff:str-contains? sql-logs "effect_sql::client")
                 (eff:str-contains? sql-logs "sql.pool.opened")
                 (eff:str-contains? sql-logs "effect_sql::kernel")
                 (eff:str-contains? sql-logs "sql.tx.begin")
                 (eff:str-contains? sql-logs "sql.tx.committed")
                 ;; Opt-in EventRing async in-flight traces
                 (eff:str-contains? sql-logs "mandrill_runtime::event_ring")
                 (eff:str-contains? sql-logs "subsystem=sql")
                 (eff:str-contains? sql-logs "event_ring.inflight.start")
                 (eff:str-contains? sql-logs "event_ring.inflight.complete"))))))

     ;; 2. Exercise `web:i18n-translate`, single-owner `html:html-write-localized`, & `web:resolve-vite-relative-url`
     ;; Switch back to quiet SRE mode first: zero ring/sync-FFI debug noise during HTML rendering!
     (otel:otel-configure-tracing "warn" False)
     (html-and-i18n-ok <-
       (otel:with-span "cl.cross_ffi.html" :kind :internal
         (do
           (_ <- (eff:eff-map-error
                  (fn (e) (eff:RtIoError (web:web-error-message e)))
                  (web:register-i18n-catalog *subsystems-i18n-catalog*)))
           (tr-en <- (eff:eff-map-error
                      (fn (e) (eff:RtIoError (web:web-error-message e)))
                      (web:i18n-translate "en-US" "greeting")))
           (pinned-fr <- (eff:eff-map-error
                          (fn (e) (eff:RtIoError (web:web-error-message e)))
                          (web:i18n-pin-catalog "fr-FR,en;q=0.5")))
           (let fr-gen = (web:pinned-catalog-generation-id pinned-fr))
           (rendered-i18n-html <-
             (eff:eff-map-error
              (fn (e) (eff:RtIoError (html:html-error-message e)))
              (html:render-html-to-string
               (fn (sink)
                 (do
                   (html:html-write-localized sink 0 "en-US" "greeting" Nil)
                   (html:html-write-localized sink 0 "en-US" "welcome"
                     (make-list (Tuple "name" "Ada") (Tuple "count" "7")))
                   (html:html-write-localized sink fr-gen "fr-FR" "xss-sample" Nil)
                   (html:html-write-localized sink fr-gen "fr-FR" "auto-order"
                     (make-list (Tuple "id" "9") (Tuple "customer" "Lisp"))))))))
           (let rel-vite =
             (lisp (-> String) (vite-dir)
               (web:resolve-vite-relative-url vite-dir "src/main.ts")))
           (eff:eff-succeed
            (and (== (web:localized-text tr-en) "Hello from Mandrill")
                 (eff:str-contains? rendered-i18n-html "Hello from Mandrill")
                 (eff:str-contains? rendered-i18n-html "Welcome Ada (7)")
                 (eff:str-contains? rendered-i18n-html "&lt;script&gt;alert(1)&lt;/script&gt;")
                 (eff:str-contains? rendered-i18n-html "Commande #9 pour Lisp")
                 (eff:str-contains? rel-vite "assets/app-deadbeef.js"))))))

     ;; 3. Verify `otel:otel-inflight-ops-parsed` decodes live Rust actor rows via ACL2 Domain 15
     (inflight-list <- (otel:otel-inflight-ops-parsed))
     (let inflight-parsed-ok =
       (eff:opt-some?
        (eff:find-by (fn (rec)
                       (and (== (otel:inflight-op-subsystem rec) "web")
                            (== (otel:inflight-op-label rec) "i18n_catalog_actor")))
                     inflight-list)))

     ;; 4. Universal non-MER OTLP transport handler directly inside `eff:run-budget`!
     (seen-ref <- (eff:ref-make (the (List (Tuple String String)) Nil)))
     (otel:otel-register-fiber-otlp-handler
      (fn (batch)
        (let ((url (otel:otlp-batch-url batch))
              (body-txt (match (eff:octets->string (otel:otlp-batch-body batch))
                          ((Ok s) s)
                          ((Err _) ""))))
          (progn
            (eff:run-effect-sync (the (eff:Effect Unit Unit Unit)
                                      (eff:ref-update seen-ref (fn (xs) (Cons (Tuple url body-txt) xs))))
                                 Unit)
            (otel:otlp-ok-response)))))
     (otel:otel-configure-runtime
      (otel:otel-config :service-name "effect-only-otlp"
                        :log-filter "info"
                        :exporter :otlp
                        :otlp-endpoint "https://otlp.effect-only.local:4318"
                        :shutdown-budget-ms 3000
                        :batch-queue 64
                        :batch-size 16))
     (otel:with-span "effect.only.otlp.span" :kind :internal
       (otel:log! :info "effect-only-otlp-log")
       (otel:metric! :count :effect_only_otlp_total))
     (_ <- (otel:otel-flush))
     (seen-batches <- (eff:ref-get seen-ref))
     (snap-json <- (otel:otel-export-snapshot))
     (otel:otel-shutdown-providers)
     (let otlp-ok =
       (and (eff:opt-some? (eff:find-by (fn (p)
                                          (match p
                                            ((Tuple u b)
                                             (and (eff:str-contains? u "/v1/traces")
                                                  (eff:str-contains? b "resourceSpans")
                                                  (eff:str-contains? b "effect-only-otlp")))))
                                        seen-batches))
            (eff:opt-some? (eff:find-by (fn (p)
                                          (match p
                                            ((Tuple u b)
                                             (and (eff:str-contains? u "/v1/logs")
                                                  (eff:str-contains? b "resourceLogs")
                                                  (eff:str-contains? b "effect-only-otlp")))))
                                        seen-batches))
            (eff:opt-some? (eff:find-by (fn (p)
                                          (match p
                                            ((Tuple u b)
                                             (and (eff:str-contains? u "/v1/metrics")
                                                  (eff:str-contains? b "resourceMetrics")
                                                  (eff:str-contains? b "effect-only-otlp")))))
                                        seen-batches))
            (eff:str-contains? snap-json "\"exporter_kind\":\"otlp\"")
            (not (eff:str-contains? snap-json "\"exported_trace_batches\":0"))
            (not (eff:str-contains? snap-json "\"exported_log_batches\":0"))
            (not (eff:str-contains? snap-json "\"exported_metric_batches\":0"))))

     (eff:eff-succeed (and fiber-obs-ok sql-and-logs-ok html-and-i18n-ok inflight-parsed-ok otlp-ok)))))

;; ---------------------------------------------------------------------------
;; Group 20: A15.3/A15.4 CL Observability Helpers (`otel-filter-allows?`,
;;           `otel-start-child-span`, `otel-log-structured`, `otel-recent-spans`,
;;           and single-gate `effect::fiber` filtering with `eff:inflight-fibers`)
;; ---------------------------------------------------------------------------

(eff:def-fn test-a15-observability-helpers ((budget-plist :raw) -> :bool)
  (%run-bool-workflow
   budget-plist
   (do
     (otel:otel-configure-tracing "warn,subsystems_probe=info,effect_otel=info" False)
     (quiet-fib-debug? <- (otel:otel-filter-allows? "effect::fiber" otel:OtelLogDebug))
     (quiet-app-info?  <- (otel:otel-filter-allows? "subsystems_probe" otel:OtelLogInfo))
     (parent-sp <- (otel:otel-span-start
                    (otel:span-opts "a15.cl.parent" :kind :internal :level :info)))
     (parent-tp <- (otel:otel-span-traceparent parent-sp))
     (child-sp  <- (otel:otel-start-child-span
                    (otel:span-opts "a15.cl.child" :kind :internal :parent (Some parent-tp) :level :info)
                    (otel:otel-span-id parent-sp)))
     (let same-trace? =
       (and (== (otel:otel-span-trace-id-hi child-sp) (otel:otel-span-trace-id-hi parent-sp))
            (== (otel:otel-span-trace-id-lo child-sp) (otel:otel-span-trace-id-lo parent-sp))
            (not (== (otel:otel-span-id child-sp) (otel:otel-span-id parent-sp)))))
     (otel:otel-log-structured
      otel:OtelLogInfo
      "subsystems_probe"
      "a15.cl.event"
      "ok=true"
      (otel:otel-span-trace-id-hi child-sp)
      (otel:otel-span-trace-id-lo child-sp)
      (otel:otel-span-id child-sp)
      (otel:otel-span-id parent-sp))
     (otel:otel-span-end child-sp otel:SpanStatusOk)
     (otel:otel-span-end parent-sp otel:SpanStatusOk)
     (spans-txt <- (otel:otel-recent-spans))
     (logs-quiet <- (otel:otel-read-recent-logs))
     (let quiet-ok =
       (and (not quiet-fib-debug?)
            quiet-app-info?
            same-trace?
            (eff:str-contains? logs-quiet "a15.cl.event")
            (not (eff:str-contains? logs-quiet "effect::fiber"))
            (eff:str-contains? spans-txt "a15.cl.child")
            (eff:str-contains? spans-txt "a15.cl.parent")))
     (otel:otel-configure-tracing "warn,effect::fiber=debug,subsystems_probe=info" True)
     (optin-fib-debug? <- (otel:otel-filter-allows? "effect::fiber" otel:OtelLogDebug))
     (latch <- (eff:latch-make 1))
     (child-fib <- (eff:fork (eff:latch-await latch)))
     (live-fibers <- (eff:inflight-fibers))
     (eff:latch-count-down latch)
     (_ <- (eff:fiber-join child-fib))
     (logs-optin <- (otel:otel-read-recent-logs))
     (let saw-child-fib? =
       (eff:opt-some?
        (eff:find-by (fn (f)
                       (== (eff:FiberId (eff:inflight-fiber-id f))
                           (eff:fiber-id child-fib)))
                     live-fibers)))
     (let optin-ok =
       (and optin-fib-debug?
            saw-child-fib?
            (eff:str-contains? logs-optin "effect::fiber")
            (eff:str-contains? logs-optin "fiber.started")
            (eff:str-contains? logs-optin "fiber.completed")))
     (eff:eff-succeed (and quiet-ok optin-ok)))))

;;; ---------------------------------------------------------------------------
;;; Common Lisp Runner, Fixture Management, & Compile-Time Negative Proof Suite
;;; ---------------------------------------------------------------------------

(defpackage #:subsystems-cl-tests
  (:use #:cl)
  (:export #:run-all-subsystems-tests))

(in-package #:subsystems-cl-tests)

(defconstant +temp-nonce-bound+ 1000000)

(defparameter *subsystems-test-budget*
  (effect-budget:verified-budget
   :memory               (effect:bytes 256 mb)
   :process-bytes        (effect:bytes 16 mb)
   :workers              2
   :max-concurrency      16
   :panic-message-bytes  (effect:bytes 256 b)
   :event-ring           (:capacity 64 :producers 8 :takers 2 :bytes (effect:bytes 8 mb))
   :tokio                (:blocking-admission 16 :bytes (effect:bytes 4 mb))
   :rayon                (:workers 2 :admission 16 :bytes (effect:bytes 2 mb))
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
  "Compile-time verified Phase 4 subsystems budget checked against exact Rust demand calculators.")

(defun %assert-test (label passed)
  (unless passed
    (error "PHASE 4 SUBSYSTEM TEST FAILED: ~A" label))
  (format t "  [PASS] ~A~%" label))

(defun %make-temp-dir-path (prefix)
  (let ((path (format nil "/tmp/~A-~D-~D/" prefix (get-universal-time) (random +temp-nonce-bound+))))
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

(defun %cleanup-turso-db-files (db-file)
  "Clean up Turso database file and native MVCC sidecar (`\"\"` and `\"-mvcc\"` only)."
  (dolist (sfx '("" "-mvcc"))
    (%delete-file-if-exists (concatenate 'string db-file sfx))))

(defun %setup-vite-fixture (verified-budget static-dir)
  "Populate a temporary static directory with a Rust `JsonWriter`-encoded Vite `manifest.json` and hashed JS asset."
  (let ((manifest-path (concatenate 'string static-dir "manifest.json"))
        (asset-path    (concatenate 'string static-dir "assets/app-deadbeef.js"))
        (manifest-json (coalton:call-coalton-function
                        #'subsystems-cl-tests-ct:encode-vite-manifest-fixture
                        verified-budget "src/main.ts" "assets/app-deadbeef.js" "main")))
    (%write-text-file asset-path "console.log('mandrill-phase4-vite');")
    (%write-text-file manifest-path manifest-json)
    (values manifest-path asset-path)))

;;; ---------------------------------------------------------------------------
;;; Compile-Time Negative Proof Tests (#1, #2, #2b, #3, #4, #6, #17, #19, #21)
;;; ---------------------------------------------------------------------------

(defun test-negative-proofs-sql ()
  "Negative Proofs #1, #2, #2b, #3, #4: `effect-sql` macros reject invalid SQL/migrations at macroexpansion time."
  (flet ((expect-sql-compile-error (form expected-substr)
           (handler-case (progn (macroexpand-1 form) nil)
             (mandrill-ffi:mandrill-sql-compile-error (e)
               (let ((diag (mandrill-ffi:sql-error-diagnostic e)))
                 (and (plusp (length diag))
                      (not (null (search expected-substr diag)))))))))
    (and
     ;; Negative Proof #1: unknown column rejected by Turso `sqlx::Executor::describe()`
     (expect-sql-compile-error
      '(effect-sql:def-turso-query %bad-col-query
         :migrations subsystems-cl-tests-ct:*test-items-migrations*
         :params ((:slug :string))
         :row effect-sql:SqlRow
         :select (:nonexistent-col)
         :from :test-items
         :where (:= :slug :$slug))
      "SQL describe failed")
     ;; Negative Proof #2: unknown `:param` rejected at macroexpansion time
     (expect-sql-compile-error
      '(effect-sql:def-turso-query %bad-param-query
         :migrations subsystems-cl-tests-ct:*test-items-migrations*
         :params ((:slug :string))
         :row effect-sql:SqlRow
         :select (:id)
         :from :test-items
         :where (:= :slug :$typo_param))
      "Unknown named SQL parameter :typo_param")
     ;; Negative Proof #2 (unused declared param)
     (expect-sql-compile-error
      '(effect-sql:def-turso-query %unused-param-query
         :migrations subsystems-cl-tests-ct:*test-items-migrations*
         :params ((:slug :string) (:extra :i64))
         :row effect-sql:SqlRow
         :select (:id)
         :from :test-items
         :where (:= :slug :$slug))
      "extra")
     ;; Negative Proof #2b: `def-insert` referencing nonexistent column
     (expect-sql-compile-error
      '(effect-sql:def-insert %bad-insert-col
         :migrations subsystems-cl-tests-ct:*test-items-migrations*
         :table :test-items
         :columns ((:bogus-column :string)))
      "SQL describe failed")
     ;; Negative Proof #3: broken `:down` SQL rejected by reversibility check
     (expect-sql-compile-error
      '(effect-sql:def-migrations %bad-down-migrations
         (1 :broken-down
            (:create-table :tmp-rev (:id :integer :pk))
            :down "DROP TABLE wrong_table_name"))
      "migration v1 (Apply)")
     ;; Negative Proof #4: non-monotonic migration versions rejected
     (expect-sql-compile-error
      '(effect-sql:def-migrations %non-monotonic-migrations
         (2 :second-first (:create-table :tmp-m2 (:id :integer :pk)))
         (1 :first-second (:create-table :tmp-m1 (:id :integer :pk))))
      "migration versions must be strictly increasing"))))

(defun test-negative-proof-vite-comptime (static-dir)
  "Positive + Negative Proof #6: `vite-asset-url` / `def-vite-manifest` / `asset-url` resolve valid
entries at macroexpansion time and signal `mandrill-vite-compile-error` with
`+comptime-vite-err-missing-key+` (`-3`) on missing keys."
  (let* ((resolved (macroexpand-1 `(effect-server-web:vite-asset-url ,static-dir "src/main.ts")))
         (prefixed (macroexpand-1 `(effect-server-web:vite-asset-url
                                    ,static-dir "src/main.ts" :url-prefix "/static")))
         (positive-ok (and (string= resolved "assets/app-deadbeef.js")
                           (string= prefixed "/static/assets/app-deadbeef.js")))
         (manifest-ok
           (progn
             (eval `(effect-server-web:def-vite-manifest *test-comptime-vite-manifest*
                      :dir ,static-dir :url-prefix "/"))
             (string=
              (eval '(effect-server-web:with-vite-manifest (*test-comptime-vite-manifest*)
                       (effect-server-web:asset-url "src/main.ts")))
              "/assets/app-deadbeef.js")))
         (negative-ok
           (handler-case
               (progn
                 (macroexpand-1 `(effect-server-web:vite-asset-url ,static-dir "src/missing-entry.ts"))
                 nil)
             (mandrill-ffi:mandrill-vite-compile-error (e)
               (and (= (mandrill-ffi:vite-error-code e) mandrill-ffi:+comptime-vite-err-missing-key+)
                    (plusp (length (mandrill-ffi:vite-error-diagnostic e))))))))
    (and positive-ok manifest-ok negative-ok)))

(defun test-negative-proof-html-comptime ()
  "Negative Proof #17: `effect-html` rejects malformed tags, forbidden hand-rolled ARIA widget
roles (`role=\"dialog\"`), and `(raw-html ...)` at macroexpansion time."
  (flet ((expect-html-compile-error (form)
           (handler-case (progn (macroexpand-1 form) nil)
             (effect-html:mandrill-html-compile-error (e)
               (plusp (length (effect-html:html-error-diagnostic e)))))))
    (and
     (expect-html-compile-error '(effect-html:html-frag (:div :role "dialog" "hand-rolled dialog")))
     (expect-html-compile-error '(effect-html:html-frag (:|div onclick=1| "injected tag")))
     (expect-html-compile-error '(effect-html:raw-html "<script>alert(1)</script>")))))

(defun test-negative-proof-cms-capability-and-budget ()
  "Negative Proof #19: missing `CmsStoreCapability` instance is rejected by Coalton 0.2 with
`Unknown instance`, AND `:cms-bytes 0` is rejected by `cms-validate-budget-enabled`."
  (let ((missing-instance-ok
          (handler-case
              (let ((*package* (find-package '#:subsystems-cl-tests-ct)))
                (eval
                 (read-from-string
                  "(eff:def-fn %bad-mount-without-store
                       ((ext cms:CmsExtensionSpec) (budget :raw) (env NoStoreCmsEnv)
                        -> (eff:Exit cms:CmsError (:list :string)))
                     (eff:run-effect-sync (cms:cms-mount-extension ext budget) env))"))
                nil)
            (error (c)
              (let ((msg (string-upcase (princ-to-string c))))
                (not (null (or (search "CMSSTORECAPABILITY" msg)
                               (search "UNKNOWN INSTANCE" msg)
                               (search "NO INSTANCE" msg))))))))
        (zero-budget-rejected-ok
          (coalton:call-coalton-function
           #'subsystems-cl-tests-ct:test-cms-zero-budget-rejected
           (list :cms-bytes 0))))
    (and missing-instance-ok zero-budget-rejected-ok)))

(defun test-negative-proof-i18n-comptime ()
  "Positive + Negative Proof #21: `i18n-check-message` accepts valid key/args and rejects
unknown key, missing required arg, extra unknown arg, and literal type mismatch at
macroexpansion time with `effect-server-web:mandrill-i18n-compile-error`."
  (flet ((expect-i18n-compile-error (form)
           (handler-case (progn (macroexpand-1 form) nil)
             (effect-server-web:mandrill-i18n-compile-error (e)
               (plusp (length (effect-server-web:i18n-error-diagnostic e)))))))
    (and
     (effect-server-web:bound-message-p
      (eval '(effect-server-web:i18n-check-message
              subsystems-cl-tests-ct:*subsystems-i18n-catalog*
              :welcome :name "Alice" :count 3)))
     ;; Unknown message key
     (expect-i18n-compile-error
      '(effect-server-web:i18n-check-message
        subsystems-cl-tests-ct:*subsystems-i18n-catalog* :does-not-exist))
     ;; Missing required `:count` parameter
     (expect-i18n-compile-error
      '(effect-server-web:i18n-check-message
        subsystems-cl-tests-ct:*subsystems-i18n-catalog* :welcome :name "Alice"))
     ;; Extra unknown `:unexpected` parameter
     (expect-i18n-compile-error
      '(effect-server-web:i18n-check-message
        subsystems-cl-tests-ct:*subsystems-i18n-catalog* :welcome :name "Alice" :count 3 :unexpected "x"))
     ;; Auto-inferred `{id}` & `{customer}` with ZERO `:params` clause still compile-time checked!
     (effect-server-web:bound-message-p
      (eval '(effect-server-web:i18n-check-message
              subsystems-cl-tests-ct:*subsystems-i18n-catalog*
              :auto-order :id 42 :customer "Ada")))
     (expect-i18n-compile-error
      '(effect-server-web:i18n-check-message
        subsystems-cl-tests-ct:*subsystems-i18n-catalog* :auto-order :id 42))
     (expect-i18n-compile-error
      '(effect-server-web:i18n-check-message
        subsystems-cl-tests-ct:*subsystems-i18n-catalog* :auto-order :id 42 :customer "Ada" :extra "x"))
     ;; Cross-locale placeholder drift rejected at macroexpansion time
     (expect-i18n-compile-error
      '(effect-server-web:def-i18n-catalog *bad-drift-catalog*
         :default :en-US
         (:drift :en-US "Hello {name}" :fr "Bonjour {nom}")))
     ;; Stale explicit :params not in template rejected at macroexpansion time
     (expect-i18n-compile-error
      '(effect-server-web:def-i18n-catalog *bad-stale-param-catalog*
         :default :en-US
         (:stale :params ((ghost :i64)) :en-US "Hello {name}" :fr "Bonjour {name}")))
     ;; Literal type mismatch (`:count` narrowed to `:i64`, given string)
     (expect-i18n-compile-error
      '(effect-server-web:i18n-check-message
        subsystems-cl-tests-ct:*subsystems-i18n-catalog* :welcome :name "Alice" :count "three")))))

(defun run-all-subsystems-tests ()
  "Execute the complete Phase 4 integration and compile-time negative-proof suite across all 10 subsystems."
  (format t "~%=== Running Phase 4 Subsystems Integration & Negative-Proof Suite ===~%")
  (let* ((verified-budget *subsystems-test-budget*)
         (tmp-dir         (%make-temp-dir-path "mandrill-p4-test"))
         (blocking-file   (concatenate 'string tmp-dir "blocking.txt"))
         (sql-db-file     (concatenate 'string tmp-dir "sql-test.db"))
         (id-db-file      (concatenate 'string tmp-dir "identity-test.db"))
         (vite-dir        (concatenate 'string tmp-dir "static/")))
    (unwind-protect
        (progn
          (%write-text-file blocking-file "mandrill-phase4-blocking-ok")
          (multiple-value-bind (manifest-path asset-path) (%setup-vite-fixture verified-budget vite-dir)
            (unwind-protect
                (progn
                  (%assert-test "1. effect-tokio (Clock, sleep, timeout, TokioBlocking file read + 0-leak teardown)"
                                (coalton:call-coalton-function
                                 #'subsystems-cl-tests-ct:test-tokio-subsystem verified-budget blocking-file))
                  (%assert-test "2. effect-rayon (RayonCpu SHA-256/Zstd/batch + LispCpuPool + 0-leak teardown)"
                                (coalton:call-coalton-function
                                 #'subsystems-cl-tests-ct:test-rayon-subsystem verified-budget))
                  (%assert-test "3. effect-tracing & effect-otel (spans, child W3C traceparent, async flush + 0-leak teardown)"
                                (coalton:call-coalton-function
                                 #'subsystems-cl-tests-ct:test-tracing-and-otel-subsystems verified-budget))
                  (%assert-test "4. effect-server (routes, reverse URL, pipeline, RFC 9110 Accept, synthetic HTTP + 0-leak teardown)"
                                (coalton:call-coalton-function
                                 #'subsystems-cl-tests-ct:test-server-subsystem verified-budget))
                  (%assert-test "5. effect-html (def-html, @ui-sdk/web, XSS/URL guards, DSD Suspense, Datastar SSE + 0-leak teardown)"
                                (coalton:call-coalton-function
                                 #'subsystems-cl-tests-ct:test-html-subsystem verified-budget))
                  (%assert-test "6. effect-sql (Turso MVCC pool, up/down/up migrations, BEGIN CONCURRENT, savepoint + 0-leak teardown)"
                                (coalton:call-coalton-function
                                 #'subsystems-cl-tests-ct:test-sql-subsystem verified-budget sql-db-file))
                  (%assert-test "7. effect-server-identity (signup/login/cookie, live RBAC, TOCTOU rev, CSRF, flash + 0-leak teardown)"
                                (coalton:call-coalton-function
                                 #'subsystems-cl-tests-ct:test-identity-subsystem verified-budget id-db-file))
                  (%assert-test "8. effect-server-web (CSP/CORS, Vite runtime, FileRange/traversal, Prometheus, PinnedCatalog i18n + 0-leak teardown)"
                                (coalton:call-coalton-function
                                 #'subsystems-cl-tests-ct:test-web-and-i18n-subsystems verified-budget vite-dir))
                  (%assert-test "9. effect-cms (3-tier @ui-sdk/web, html5ever, chrono-tz, Tier-2 SharedHtml, Tier-3 VMs, mer-extension + 0-leak teardown)"
                                (coalton:call-coalton-function
                                 #'subsystems-cl-tests-ct:test-cms-subsystem verified-budget))
                  (%assert-test "10. effect-cms reverse CmsCapabilityCall async EventRing round-trip (zero Tokio->SBCL callbacks + 0-leak teardown)"
                                (coalton:call-coalton-function
                                 #'subsystems-cl-tests-ct:test-cms-async-capability-roundtrip verified-budget))
                  (%assert-test "11. Negative Proofs #1/#2/#2b/#3/#4: compile-time Turso SQL & migration rejections"
                                (test-negative-proofs-sql))
                  (%assert-test "12. Negative Proof #6: compile-time Vite manifest & VITE_ERR_MISSING_KEY rejection"
                                (test-negative-proof-vite-comptime vite-dir))
                  (%assert-test "13. Negative Proof #17: compile-time HTML / @ui-sdk/web ARIA role & raw-html rejections"
                                (test-negative-proof-html-comptime))
                  (%assert-test "14. Negative Proof #19: Coalton missing CmsStoreCapability & zero :cms-bytes rejections"
                                (test-negative-proof-cms-capability-and-budget))
                  (%assert-test "15. Negative Proof #21: compile-time i18n MessageContract key/arg/type rejections"
                                (test-negative-proof-i18n-comptime))
                  (%assert-test "16. Feature 2 First-Imposition builders, web-static-file-meta, & with-prometheus-loopback"
                                (coalton:call-coalton-function
                                 #'subsystems-cl-tests-ct:test-feature2-first-imposition verified-budget vite-dir))
                  (%assert-test "17. Feature 3 First-Imposition builders & scoped with-* brackets (identity, html, cms)"
                                (coalton:call-coalton-function
                                 #'subsystems-cl-tests-ct:test-feature3-first-imposition verified-budget))
                  (%assert-test "18. Universal cross-FFI Rust crate logging, EventRing inflight, non-MER OTLP handler, & web/i18n wrappers"
                                (coalton:call-coalton-function
                                 #'subsystems-cl-tests-ct:test-cross-ffi-observability-otlp-and-web-wrappers verified-budget vite-dir))
                  (%assert-test "19. effect-sql stream-cursor + eff:stream-bracket early stream-take 1 closes cursor with 0 leaks"
                                (coalton:call-coalton-function
                                 #'subsystems-cl-tests-ct:test-sql-stream-cursor-early-take verified-budget))
                  (%assert-test "20. A15.3/A15.4 observability helpers (otel-filter-allows?, otel-start-child-span, otel-log-structured, otel-recent-spans, single-gate effect::fiber)"
                                (coalton:call-coalton-function
                                 #'subsystems-cl-tests-ct:test-a15-observability-helpers verified-budget)))
              (%delete-file-if-exists manifest-path)
              (%delete-file-if-exists asset-path))))
      (%delete-file-if-exists blocking-file)
      (%cleanup-turso-db-files sql-db-file)
      (%cleanup-turso-db-files id-db-file)))
  (format t "=== Phase 4 Subsystems Integration Suite: ALL 20 GROUPS PASSED ===~%")
  t)
