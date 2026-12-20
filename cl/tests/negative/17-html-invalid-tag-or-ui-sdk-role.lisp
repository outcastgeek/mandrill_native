;;;; Negative Proof #17: Forbidden hand-rolled ARIA widget `role` in `effect-html:def-html`.
;;;;
;;;; Enforcing layer: `cl/effect_html/macros.lisp` (`validate-role-attribute` enforcing
;;;; the `@ui-sdk/web` widget contract at macroexpansion time).
;;;; Expected compile-time diagnostic substring: "Forbidden hand-rolled ARIA widget role"

(cl:defpackage #:mandrill-neg-17
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:html #:effect-html)))

(cl:in-package #:mandrill-neg-17)

;; Deliberate compile-time error: hand-rolling `role="dialog"` instead of `effect-html:ui-dialog`.
(html:def-html neg-17-bad-dialog-card ((title :string))
  (:div :role "dialog"
    (:h2 title)))
