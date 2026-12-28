;;;; Negative Proof #27: Invalid empty literal span name in `otel:with-span`.
;;;;
;;;; Enforcing layer: `cl/effect_otel/otel.lisp` ACL2 `route-tracing-metadata` compile-time validator.
;;;; Expected compile-time diagnostic substring: "rejected by ACL2 route-tracing-metadata"

(cl:defpackage #:mandrill-neg-27
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff  #:effect)
   (#:otel #:effect-otel)))

(cl:in-package #:mandrill-neg-27)

;; Deliberate compile-time error: empty span name literal is rejected by ACL2 `route-tracing-metadata`.
(coalton-toplevel
  (declare bad-empty-span (eff:HasOtel :r => Void -> (eff:Effect :r :e Unit)))
  (define (bad-empty-span)
    (otel:with-span "" (eff:eff-unit))))
