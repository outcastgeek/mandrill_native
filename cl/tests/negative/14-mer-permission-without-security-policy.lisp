;;;; Negative Proof #14: View requiring `:permission` with no `:security-policy` configured.
;;;;
;;;; Enforcing layer: `cl/mer/configurator.lisp` Phase-4 security validation.
;;;; Expected compile-time diagnostic substring: "Missing ISecurityPolicy"

(cl:defpackage #:mandrill-neg-14
  (:use #:cl))

(cl:in-package #:mandrill-neg-14)

;; Deliberate compile-time error: `:admin-access` permission declared without `:security` policy.
(mer:def-app *neg-14-missing-policy-app*
  (:route :admin "/admin" :get 'admin-view :permission :admin-access))
