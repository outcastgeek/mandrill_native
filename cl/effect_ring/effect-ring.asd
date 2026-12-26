;;;; cl/effect_ring/effect-ring.asd
;;;;
;;;; Ring Spec 1.5.1 base HTTP/WebSocket/SSE server in SBCL 2.6 + Coalton 0.2,
;;;; built strictly on `cl/effect*` and `libmandrill_runtime` (`crates/effect*`).

(asdf:defsystem "effect-ring"
  :description "Authentic Ring Spec 1.5.1 + Fast-Twitch base server over Coalton 0.2 Effect :r :e :a and libmandrill_runtime."
  :version "0.1.0"
  :depends-on ("coalton"
               "mandrill-formal-kernels"
               "effect"
               "effect-tokio"
               "effect-server"
               "effect-html"
               "effect-server-identity"
               "effect-server-web"
               "effect-otel")
  :serial t
  :around-compile (lambda (next)
                    (let ((asdf:*compile-file-warnings-behaviour* :error)
                          (asdf:*compile-file-failure-behaviour* :error))
                      (funcall next)))
  :components
  ((:file "package")
   (:file "types")
   (:file "map-ops")
   (:file "websocket")
   (:file "sse")
   (:file "dsl")
   (:file "middleware")
   (:file "middleware-extras")
   (:file "routing")
   (:file "defaults")
   (:file "adapter")
   (:file "testing")))
