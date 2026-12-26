;;;; cl/effect_server/effect-server.asd
;;;;
;;;; Statically typed Coalton 0.2 HTTP/1.1, WebSocket, SSE streaming, reversible
;;;; `Route<A>`, Layer-1 `Pipeline` stages, RFC 9110 content negotiation, and
;;;; zero-port synthetic request/response library mirroring `crates/effect_server`.
;;;; All transport, framing, routing, and JSON serialization route strictly
;;;; through `mandrill-ffi` -> `libmandrill_runtime` and `effect:JsonEncode`.

(asdf:defsystem "effect-server"
  :description "Statically typed Effect :r :e :a HTTP server, reversible routes, Layer-1 pipeline stages, streaming responses, and content negotiation over crates/effect_server."
  :version "0.1.0"
  :depends-on ("coalton"
               "mandrill-formal-kernels"
               "mandrill-ffi"
               "effect")
  :serial t
  :around-compile (lambda (next)
                    (let ((asdf:*compile-file-warnings-behaviour* :error)
                          (asdf:*compile-file-failure-behaviour* :error))
                      (funcall next)))
  :components
  ((:file "package")
   (:file "types")
   (:file "server")))
