;;;; Negative Proof #16: Reverse URL capture parameter mismatch in `mer:url-for`.
;;;;
;;;; Enforcing layer: `cl/mer/configurator.lisp` compile-time `*mer-route-schemas*` check.
;;;; Expected compile-time diagnostic substring: "Unknown capture parameter"

(cl:defpackage #:mandrill-neg-16
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff #:effect)
   (#:mer #:mer)))

(cl:in-package #:mandrill-neg-16)

(mer:def-app *neg-16-url-app*
  (:route :neg16-order-detail "/orders/{order_id}" :get))

;; Deliberate compile-time error: route `:neg16-order-detail` expects `:order_id`, not `:wrong-param`.
(eff:def-fn bad-order-url ((req (mer:MerRequest Unit))
                           -> (eff:Effect mer:MerEnv mer:MerError :string))
  (mer:url-for req :neg16-order-detail :wrong-param "42"))
