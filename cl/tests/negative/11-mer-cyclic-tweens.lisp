;;;; Negative Proof #11: Cyclic tween dependencies (`:tween-a :over :tween-b`, `:tween-b :over :tween-a`).
;;;;
;;;; Enforcing layer: `cl/mer/configurator.lisp` Phase-3 Kahn topological sorter.
;;;; Expected compile-time diagnostic substring: "Cycle detected in tween graph"

(cl:defpackage #:mandrill-neg-11
  (:use #:cl))

(cl:in-package #:mandrill-neg-11)

;; Deliberate compile-time error: cyclic tween ordering between `:tween-a` and `:tween-b`.
(mer:def-app *neg-11-cyclic-tweens-app*
  (:tweens
    (:name :tween-a :over :tween-b)
    (:name :tween-b :over :tween-a)))
