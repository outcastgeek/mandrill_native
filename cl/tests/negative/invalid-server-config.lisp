;;;; Negative Proof #24: Invalid `:server` HTTP/1 read buffer size in `mer:def-app`.
;;;;
;;;; Enforcing layer: `cl/mer/configurator.lisp` ACL2 Domain 18 validator (`validate-prepared-server-config`).
;;;; Expected compile-time diagnostic substring: ":server config rejected by ACL2 Domain 18 validator"

(cl:defpackage #:mandrill-neg-24
  (:use #:cl))

(cl:in-package #:mandrill-neg-24)

;; Deliberate compile-time error: `:h1-read-buffer-bytes 100` is below ACL2 Domain 18 minimum.
(mer:def-app *neg-24-invalid-server-config-app*
  (:server :protocols :http1 :h1-read-buffer-bytes 100))
