;;;; Negative Proof #19: Including `effect-cms:mer-extension` without an enabled `:cms` budget.
;;;;
;;;; Enforcing layer: `cl/mer/configurator.lisp` Phase-4 CMS budget cross-validation.
;;;; Expected compile-time diagnostic substring: "Missing :cms budget"

(cl:defpackage #:mandrill-neg-19
  (:use #:cl))

(cl:in-package #:mandrill-neg-19)

;; Deliberate compile-time error: `effect-cms:mer-extension` included with no `:cms` budget.
(mer:def-app *neg-19-missing-cms-budget-app*
  (:budget (list :server-bytes (effect:bytes 512 kb)))
  (:includes
    (:module effect-cms:mer-extension :prefix "/cms")))
