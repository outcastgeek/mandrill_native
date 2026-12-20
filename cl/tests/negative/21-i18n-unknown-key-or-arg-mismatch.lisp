;;;; Negative Proof #21: Unknown `MessageContract` key in `effect-server-web:i18n-check-message`.
;;;;
;;;; Enforcing layer: `cl/effect_server_web/i18n-macros.lisp` macroexpansion-time check.
;;;; Expected compile-time diagnostic substring: "Unknown message key"

(cl:defpackage #:mandrill-neg-21
  (:use #:cl))

(cl:in-package #:mandrill-neg-21)

(effect-server-web:def-i18n-catalog *neg-21-catalog*
  :default :en-US
  (:welcome :params (name (count :i64))
            :en-US "Welcome {name} ({count})"
            :fr-FR "Bienvenue {name} ({count})"))

;; Deliberate compile-time error: `:nonexistent-key` is not declared in `*neg-21-catalog*`.
(defun neg-21-unknown-message-key ()
  (effect-server-web:i18n-check-message *neg-21-catalog* :nonexistent-key))
