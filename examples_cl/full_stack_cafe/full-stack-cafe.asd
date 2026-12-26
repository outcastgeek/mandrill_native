;;;; examples_cl/full_stack_cafe/full-stack-cafe.asd
;;;;
;;;; Full-Stack Cafe reference application on SBCL + Coalton 0.2 + `cl/mer`:
;;;; 100% 1:1 visual, interactive, and functional parity with `examples/full_stack_cafe/`
;;;; (Vite + `@ui-sdk/web`, 3-locale BCP-47 `PinnedCatalog` i18n, Turso MVCC
;;;; `BEGIN CONCURRENT` + native `DROP COLUMN`, hardened `identity_rs` RBAC/TOCTOU/
;;;; step-up `RecentSelfGrant`/CSRF, Datastar SSE telemetry, RFC 6455 `/ws/orders`,
;;;; live SQL HTML5 DSD Suspense, Prometheus `/metrics`, & standalone binary CLI).

(asdf:defsystem "full-stack-cafe"
  :description "Full-Stack Cafe reference application on SBCL + Coalton + MER"
  :version "0.2.0"
  :depends-on ("mer"
               "effect"
               "effect-html"
               "effect-sql"
               "effect-server"
               "effect-ring"
               "effect-server-identity"
               "effect-server-web"
               "effect-otel"
               "effect-tokio"
               "effect-rayon")
  :serial t
  :components
  ((:file "package")
   (:file "migrations")
   (:file "domain")
   (:file "routes")
   (:file "views-chrome")
   (:file "views-storefront")
   (:file "views-ops")
   (:file "handlers-core")
   (:file "handlers-auth")
   (:file "handlers-orders")
   (:file "handlers-pages")
   (:file "handlers-admin")))
