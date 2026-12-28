;;;; examples_cl/ring_hello/ring-hello.asd
;;;;
;;;; Standalone pure Ring Spec 1.5.1 reference application:
;;;; depends ONLY on `effect-ring` (and core `effect*` subsystems) — ZERO MER dependency.

(asdf:defsystem "ring-hello"
  :description "Standalone pure Ring Spec 1.5.1 server on SBCL + Coalton Effect + libmandrill_runtime (zero MER dependency)."
  :version "0.1.0"
  :depends-on ("coalton"
               "mandrill-ffi"
               "effect"
               "effect-html"
               "effect-otel"
               "effect-ring")
  :serial t
  :components
  ((:file "app")))
