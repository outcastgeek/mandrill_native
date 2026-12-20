;;;; Negative Proof #22: Invalid Layer-1 pipeline stage phase placement in `mer:def-app`.
;;;;
;;;; Enforcing layer: `cl/mer/configurator.lisp` Phase-2 Layer-1 `Pipeline` validator
;;;; (`compression` is allowed strictly in `:after`, never `:before`).
;;;; Expected compile-time diagnostic substring: "Invalid pipeline stage"

(cl:defpackage #:mandrill-neg-22
  (:use #:cl))

(cl:in-package #:mandrill-neg-22)

;; Deliberate compile-time error: `compression` placed in `:before` instead of `:after`.
(mer:def-app *neg-22-invalid-pipeline-app*
  (:pipeline
    (:before :compression)))
