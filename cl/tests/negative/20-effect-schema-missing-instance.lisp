;;;; Negative Proof #20: Serializing a struct lacking an `effect:JsonEncode` instance.
;;;;
;;;; Enforcing layer: Coalton 0.2 typeclass resolver against `cl/effect/schema.lisp` (`JsonEncode`).
;;;; Expected compile-time diagnostic substring: "Unknown instance"

(cl:defpackage #:mandrill-neg-20
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff #:effect)))

(cl:in-package #:mandrill-neg-20)

(eff:def-record UnencodedPayload (:prefix up :accessors cl:nil)
  (:up-label :string))

;; Deliberate compile-time error: `UnencodedPayload` has no `effect:JsonEncode` instance.
(eff:def-fn bad-encode-payload ((env eff:DefaultRuntimeEnv) (payload UnencodedPayload)
                                -> (eff:Exit eff:RuntimeError :string))
  (eff:run-effect-sync (eff:json-encode-string (eff:bytes 256 b) payload) env))
