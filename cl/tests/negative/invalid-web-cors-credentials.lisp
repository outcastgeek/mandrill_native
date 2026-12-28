;;;; Negative Proof #25: Wildcard CORS origin combined with credentials in `mer:def-app`.
;;;;
;;;; Enforcing layer: `cl/mer/configurator.lisp` ACL2 Domain 19 validator (`validate-cors-policy-p`).
;;;; Expected compile-time diagnostic substring: ":web CORS policy rejected by ACL2 Domain 19 validator"

(cl:defpackage #:mandrill-neg-25
  (:use #:cl))

(cl:in-package #:mandrill-neg-25)

;; Deliberate compile-time error: `:cors "*"` with `:cors-credentials True` violates CORS spec.
(mer:def-app *neg-25-invalid-web-cors-credentials-app*
  (:web :flags (:cors) :cors "*" :cors-credentials coalton:True))
