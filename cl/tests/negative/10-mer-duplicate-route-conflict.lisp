;;;; Negative Proof #10: Conflicting route patterns at the same include level in `mer:def-app`.
;;;;
;;;; Enforcing layer: `cl/mer/configurator.lisp` Phase-2 route conflict detector.
;;;; Expected compile-time diagnostic substring: "Route conflict"

(cl:defpackage #:mandrill-neg-10
  (:use #:cl))

(cl:in-package #:mandrill-neg-10)

;; Deliberate compile-time error: `/items/{id}` and `/items/{slug}` collide on GET at level 0.
(mer:def-app *neg-10-route-conflict-app*
  (:route :item-by-id   "/items/{id}"   :get)
  (:route :item-by-slug "/items/{slug}" :get))
