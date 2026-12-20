;;;; Negative Proof #12: Cyclic view deriver ordering (`:drv-a :over :drv-b`, `:drv-b :over :drv-a`).
;;;;
;;;; Enforcing layer: `cl/mer/configurator.lisp` Phase-3 Kahn topological sorter.
;;;; Expected compile-time diagnostic substring: "Cycle detected in view derivers"

(cl:defpackage #:mandrill-neg-12
  (:use #:cl))

(cl:in-package #:mandrill-neg-12)

;; Deliberate compile-time error: cyclic view deriver ordering between `:drv-a` and `:drv-b`.
(mer:def-app *neg-12-cyclic-derivers-app*
  (:view-derivers
    (:name :drv-a :over :drv-b)
    (:name :drv-b :over :drv-a)))
