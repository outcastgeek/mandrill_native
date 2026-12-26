;;;; Negative Proof #15: Protected mutating view handler missing `ProtectedRequestGrant`.
;;;;
;;;; Enforcing layer: Coalton 0.2 HM typechecker against `mer:protected-mutating-view`.
;;;; Expected compile-time diagnostic substring: "Type mismatch"

(cl:defpackage #:mandrill-neg-15
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff  #:effect)
   (#:ring #:effect-ring)
   (#:mer  #:mer)))

(cl:in-package #:mandrill-neg-15)

(mer:def-handler bad-mutating-handler ((_req (mer:MerRequest Unit)))
  (:status 200 :body "unprotected"))

;; Deliberate compile-time error: `bad-mutating-handler` omits `effect-server-identity:ProtectedRequestGrant`.
(eff:def-fn bad-protected-wrap ((req (mer:MerRequest Unit))
                                -> (eff:Effect mer:MerEnv mer:MerError (ring:RingResponse mer:MerEnv)))
  ((mer:protected-mutating-view (mer:default-csrf-options) bad-mutating-handler) req))
