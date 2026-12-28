;;;; Negative Proof #26: Weak V2 `:password-min-length` in `mer:def-app`.
;;;;
;;;; Enforcing layer: `cl/mer/configurator.lisp` ACL2 Domain 21 validator (`idw-validate-config-v2-p`).
;;;; Expected compile-time diagnostic substring: ":security V2 identity policy rejected by ACL2 Domain 21 validator"

(cl:defpackage #:mandrill-neg-26
  (:use #:cl))

(cl:in-package #:mandrill-neg-26)

;; Deliberate compile-time error: `:password-min-length 3` is below ACL2 Domain 21 minimum.
(mer:def-app *neg-26-invalid-security-v2-password-app*
  (:security :password-min-length 3))
