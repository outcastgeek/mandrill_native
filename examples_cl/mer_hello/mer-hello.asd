;;;; examples_cl/mer_hello/mer-hello.asd
;;;;
;;;; Minimal single-file MER Pyramid reference application:
;;;; depends ONLY on `mer`, `effect-html`, `effect`, `mandrill-ffi`, and `coalton`
;;;; (zero DB, zero Identity, zero CMS, zero OTel, zero Rayon).

(asdf:defsystem "mer-hello"
  :description "Minimal single-file MER application (~30 LOC) with compile-time verified server + HTML budget"
  :version "0.1.0"
  :depends-on ("coalton"
               "mandrill-ffi"
               "effect"
               "effect-html"
               "mer")
  :serial t
  :components
  ((:file "app")))
