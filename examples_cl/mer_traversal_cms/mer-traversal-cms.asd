;;;; examples_cl/mer_traversal_cms/mer-traversal-cms.asd
;;;;
;;;; Mer Traversal CMS on SBCL + Coalton 0.2 + `cl/mer`:
;;;; 100% 1:1 visual, interactive, and functional parity with `examples/mer_traversal_cms/`:
;;;; Turso MVCC `BEGIN CONCURRENT` hierarchical wiki, child-to-root Pyramid ACL lineage,
;;;; MultiView negotiation (HTML / custom Markdown renderer / JSON + `X-VHM-Root`),
;;;; `identity_rs` live RBAC & method+URI-bound CSRF, Vite + `@ui-sdk/web` frontend,
;;;; HTTP-streamed HTML5 DSD Suspense, and `effect-cms:mer-extension` at `/admin/cms`.

(asdf:defsystem "mer-traversal-cms"
  :description "Mer Traversal CMS on SBCL + Coalton + MER: Turso MVCC hierarchical wiki, Pyramid Traversal + ACLs, MultiView, identity_rs RBAC/CSRF, Vite @ui-sdk/web, DSD Suspense"
  :version "0.1.0"
  :depends-on ("coalton"
               "mandrill-ffi"
               "effect"
               "effect-html"
               "effect-sql"
               "effect-server"
               "effect-ring"
               "effect-server-identity"
               "effect-server-web"
               "effect-cms"
               "mer")
  :serial t
  :components
  ((:file "package")
   (:file "migrations")
   (:file "domain")
   (:file "markdown")
   (:file "app")
   (:file "cms-admin")
   (:file "views")
   (:file "handlers")))
