;;;; Negative Proof #13: View referencing a nonexistent route in `mer:def-app`.
;;;;
;;;; Enforcing layer: `cl/mer/configurator.lisp` Phase-4 cross-validation.
;;;; Expected compile-time diagnostic substring: "Unknown route"

(cl:defpackage #:mandrill-neg-13
  (:use #:cl))

(cl:in-package #:mandrill-neg-13)

;; Deliberate compile-time error: `:ghost-route` is never registered in `:route`.
(mer:def-app *neg-13-unknown-route-app*
  (:route :home "/" :get)
  (:view :route :ghost-route :get 'ghost-view :public t))
