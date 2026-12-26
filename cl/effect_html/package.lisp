;;;; cl/effect_html/package.lisp
;;;;
;;;; Package definitions for `#:effect-html` (public Coalton 0.2 types, runtime
;;;; `HtmlSink`/Suspense/Datastar/security operations, compile-time conditions,
;;;; HTML template macros, and `@ui-sdk/web` helpers) and `#:effect-html-internal`
;;;; (pure CL compile-time validator and macro compiler).

(defpackage #:effect-html
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff #:effect)
   (#:rt #:effect-internal)
   (#:ffi #:mandrill-ffi)
   (#:str #:coalton/string))
  (:export
   ;; Core Types, Errors, & Datastar / Suspense Handles (`types.lisp`)
   #:HtmlSink
   #:html-sink-id
   #:.sink-rt
   #:.sink-id

   #:HtmlError
   #:HtmlInvalidArg
   #:HtmlMemoryUnderbudget
   #:HtmlNoSlot
   #:HtmlClosed
   #:HtmlNotFound
   #:HtmlConflict
   #:HtmlProtocolError
   #:HtmlSubsystemDisabled
   #:HtmlJsonEncodeError
   #:HtmlInternalDefect
   #:HtmlUnexpectedStatus
   #:html-error-from-status
   #:html-error-message
   #:html-error->status

   #:DatastarMode
   #:DatastarOuter
   #:DatastarInner
   #:DatastarReplace
   #:DatastarPrepend
   #:DatastarAppend
   #:DatastarBefore
   #:DatastarAfter
   #:DatastarRemove
   #:datastar-mode->string
   #:datastar-mode-from-string
   #:datastar-mode-code
   #:datastar-mode-from-code

   #:SuspenseHandle
   #:suspense-stream-id
   #:suspense-boundary-count
   #:.suspense-rt
   #:.suspense-stream-id
   #:.suspense-boundary-count

   #:SuspenseDocument
   #:suspense-document-prefix
   #:suspense-document-suffix
   #:suspense-document-slots
   #:.suspense-prefix
   #:.suspense-suffix
   #:.suspense-slots

   #:SuspenseSlot
   #:suspense-slot-name
   #:suspense-slot-delay-ms
   #:suspense-slot-body

   #:HtmlText
   #:html-text-value
   #:html-then
   #:html-emit-script-json

   ;; Scoped Sink Acquisition & Rust `HtmlSink` Primitives (`types.lisp`)
   #:with-html-sink
   #:render-html-to-string
   #:html-sink-open-tag
   #:html-sink-attr
   #:html-sink-attr-val
   #:html-sink-bool-attr
   #:html-sink-url-attr
   #:html-sink-text
   #:html-sink-trusted
   #:html-sink-raw-script-json
   #:html-sink-close-tag
   #:html-sink-checkpoint
   #:html-sink-rollback
   #:html-doctype

   ;; Out-of-Order HTML5 DSD Suspense & Datastar v1 SSE (`types.lisp`)
   #:html-suspense-begin
   #:html-suspense-submit-slot
   #:html-suspense-finish
   #:render-suspense-slots
   #:html-http-suspense-begin
   #:html-http-suspense-resolve-slot
   #:html-http-suspense-abort
   #:with-http-suspense
   #:render-suspense-document
   #:stream-http-suspense
   #:datastar-patch-elements
   #:datastar-patch-signals

   ;; Compile-Time Verification Condition & Template Macros (`macros.lisp`)
   #:mandrill-html-compile-error
   #:html-error-diagnostic
   #:def-html
   #:def-layout
   #:html-frag
   #:render-html
   #:html-suspense
   #:datastar-patch
   #:each
   #:when-html
   #:script-json
   #:raw-html

   ;; Unstyled `@ui-sdk/web` Custom-Element Helpers (`ui-sdk.lisp`)
   #:ui-button
   #:ui-link-button
   #:ui-field
   #:ui-input
   #:ui-sdk-csp-meta

   ;; Security & Attribute Value Coercion Helpers (`security.lisp`)
   #:csrf-hidden-input
   #:I18nArg
   #:i18n-arg-str))

(defpackage #:effect-html-internal
  (:use #:cl)
  (:export #:register-html-expander
           #:register-html-attr-effect-expander
           #:register-html-component
           #:*form-csrf-req-expander*
           #:register-form-csrf-req-expander
           #:combine-html-steps
           #:html-compile-error
           #:compile-html-sequence
           #:parse-html-params
           #:build-html-fn-type)
  (:import-from #:effect-html
                #:mandrill-html-compile-error
                #:html-error-diagnostic
                #:def-html
                #:def-layout
                #:html-frag
                #:render-html
                #:html-suspense
                #:datastar-patch
                #:each
                #:when-html
                #:script-json
                #:raw-html
                #:ui-button
                #:ui-link-button
                #:ui-field
                #:ui-input
                #:ui-sdk-csp-meta))
