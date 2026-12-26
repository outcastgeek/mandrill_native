;;;; cl/mer/mer.asd
;;;;
;;;; Complete Reference Pyramid-Faithful Web Framework (`cl/mer`) standing strictly on
;;;; `cl/effect*` -> `cl/mandrill_ffi` -> `libmandrill_runtime` in SBCL 2.6 + Coalton 0.2.

(asdf:defsystem "mer"
  :description "Complete Pyramid-faithful statically typed web framework (Configurator, Layer-1 Pipeline + Layer-2 Tweens, Reverse URLs, Resource-Tree Traversal, MultiViews & 8 Derivers, 6 Lifecycle Events, Pluggable Renderers, Pyramid 2.0 Security on identity_rs, Encrypted Sessions, Turso MVCC DB + Retry/TM Tweens, PinnedCatalog i18n, Static/Vite Views, CLI, Testing) in SBCL 2.6 + Coalton 0.2"
  :version "0.1.0"
  :depends-on ("coalton"
               "mandrill-formal-kernels"
               "effect"
               "effect-tokio"
               "effect-rayon"
               "effect-otel"
               "effect-server"
               "effect-html"
               "effect-sql"
               "effect-server-identity"
               "effect-server-web"
               "effect-cms"
               "effect-ring"
               "alexandria"
               "bordeaux-threads")
  :serial t
  :around-compile (lambda (next)
                    (let ((asdf:*compile-file-warnings-behaviour* :error)
                          (asdf:*compile-file-failure-behaviour* :error))
                      (funcall next)))
  :components
  ((:file "package")
   (:file "request")
   (:file "pipeline")
   (:file "urls")
   (:file "traversal")
   (:file "predicates")
   (:file "events")
   (:file "renderers")
   (:file "security")
   (:file "session")
   (:file "tweens")
   (:file "db")
   (:file "i18n")
   (:file "views")
   (:file "settings")
   (:file "static")
   (:file "cms-mount")
   (:file "route-patterns")
   (:file "topo-sort")
   (:file "configurator")
   (:file "router-compiler")
   (:file "cli")
   (:file "compile-check")
   (:file "testing")
   (:file "dsl")
   (:file "dsl-macros")
   (:file "resource-tree-macro")
   (:file "test-harness")))
