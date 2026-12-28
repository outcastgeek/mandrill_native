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
   (#:fk #:mandrill-formal-kernels)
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
   #:HtmlMissingCapability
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

   ;; Phase R15 HTML Runtime, Security, Shadow DOM, Progressive & Datastar V2 (`types.lisp`)
   #:ShadowRootMode
   #:ShadowRootOpen
   #:ShadowRootClosed
   #:shadow-root-mode->u32
   #:SlotFaultKind
   #:SlotFaultOk
   #:SlotFaultExpectedError
   #:SlotFaultTimeout
   #:SlotFaultDie
   #:SlotFaultMemoryError
   #:SlotFaultInterrupted
   #:slot-fault-kind->u32
   #:slot-fault-isolates?
   #:HtmlRuntimeConfig
   #:html-runtime-config
   #:html-runtime-config-max-concurrent-streams
   #:html-runtime-config-max-concurrent-suspense
   #:html-runtime-config-max-boundaries-per-suspense
   #:html-runtime-config-max-prefix-bytes
   #:html-runtime-config-max-suffix-bytes
   #:html-runtime-config-max-chunk-bytes
   #:html-runtime-config-max-sse-frame-bytes
   #:html-runtime-config-panic-message-bytes
   #:html-runtime-chunk-slot-demand
   #:HtmlRuntimeStats
   #:html-runtime-stats-configured
   #:html-runtime-stats-required-alignment
   #:html-runtime-stats-total-partition-bytes
   #:html-runtime-stats-suspense-run-frames
   #:html-runtime-stats-chunk-pool-capacity
   #:html-runtime-stats-chunk-pool-active
   #:html-runtime-stats-chunk-pool-high-water
   #:html-runtime-stats-suspense-lanes-capacity
   #:html-runtime-stats-suspense-lanes-active
   #:html-runtime-stats-active-progressive-streams
   #:html-runtime-stats-active-suspense-sessions
   #:html-runtime-stats-active-http-suspense-sessions
   #:HtmlSuspenseConfig
   #:html-suspense-config
   #:default-html-suspense-config
   #:html-suspense-config-shadow-mode
   #:html-suspense-config-delegates-focus?
   #:html-suspense-config-clonable?
   #:html-suspense-config-serializable?
   #:html-suspense-config-timeout-ms
   #:html-suspense-config-max-boundaries
   #:HtmlSuspenseSlotV2
   #:html-suspense-slot-v2
   #:html-suspense-slot-v2-fault-kind
   #:html-suspense-slot-v2-delay-ms
   #:html-suspense-slot-v2-timeout-ms
   #:html-suspense-slot-v2-name
   #:html-suspense-slot-v2-ok-markup
   #:html-suspense-slot-v2-err-markup
   #:html-suspense-slot-v2-timeout-markup
   #:DatastarPatchOptions
   #:datastar-patch-options
   #:datastar-patch-options-mode
   #:datastar-patch-options-use-view-transition?
   #:datastar-patch-options-only-if-missing?
   #:datastar-patch-options-selector
   #:datastar-patch-options-event-id
   #:datastar-patch-options-if-missing-policy
   #:ProgressiveHandle
   #:progressive-stream-id
   #:html-runtime-configure
   #:html-runtime-stats
   #:html-write-comment
   #:html-write-raw-text
   #:html-write-ld-json
   #:html-write-shadow-root
   #:html-stream-outlet
   #:html-write-localized
   #:html-write-ui-sdk-csp-meta
   #:html-check-safe-url
   #:html-is-url-attr
   #:html-ui-sdk-component-count
   #:html-ui-sdk-component-name
   #:html-suspense-begin-v2
   #:html-suspense-submit-slot-v2
   #:html-suspense-abort
   #:with-suspense-v2
   #:html-suspense-v2
   #:html-http-suspense-begin-v2
   #:with-http-suspense-v2
   #:html-http-suspense-resolve-slot-v2
   #:html-progressive-begin
   #:html-progressive-emit-outlet
   #:html-progressive-finish
   #:html-progressive-abort
   #:with-progressive
   #:html-progressive-page
   #:datastar-patch-elements-v2
   #:datastar-patch-signals-v2
   #:datastar-remove-elements

   ;; Capability-Typed `HtmlBuilder<CAPS>` (`types.lisp`)
   #:+html-cap-none+
   #:+html-cap-nonce+
   #:+html-cap-locale+
   #:+html-cap-csrf+
   #:+html-cap-datastar+
   #:+html-cap-all+
   #:HtmlBuilder
   #:html-builder-caps
   #:inert-html
   #:html-builder-with-nonce
   #:html-builder-with-locale
   #:html-builder-with-csrf
   #:html-builder-with-datastar
   #:html-builder-full
   #:html-builder-check-caps
   #:html-builder-narrow
   #:html-builder-nonce
   #:html-builder-locale
   #:html-builder-inert-text
   #:html-builder-csp-nonce-meta
   #:html-builder-script-src
   #:html-builder-inline-script
   #:html-builder-inline-style
   #:html-builder-csrf-hidden-input
   #:html-builder-write-locale
   #:html-builder-datastar-on
   #:html-builder-datastar-bind
   #:html-builder-datastar-signals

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

   ;; Unstyled `@ui-sdk/web` Custom-Element Helpers (34/34 parity) (`ui-sdk.lisp`)
   #:ui-sdk-csp-meta
   #:ui-button
   #:ui-link-button
   #:ui-field
   #:ui-input
   #:ui-input-group
   #:ui-input-clear
   #:ui-textarea
   #:ui-password-input
   #:ui-otp-input
   #:ui-checkbox
   #:ui-checkbox-field
   #:ui-select
   #:ui-select-item
   #:ui-number-input
   #:ui-date-picker
   #:ui-time-input
   #:ui-token-input
   #:ui-tabs
   #:ui-tabs-list
   #:ui-tabs-tab
   #:ui-tabs-panel
   #:ui-dialog
   #:ui-alert-dialog
   #:ui-drawer
   #:ui-collapsible
   #:ui-carousel
   #:ui-carousel-item
   #:ui-pagination
   #:ui-stepper
   #:ui-toolbar
   #:ui-separator
   #:ui-navigation-menu
   #:ui-navigation-menu-link

   ;; Security & Attribute Value Coercion Helpers (`security.lisp`)
   #:csrf-hidden-input
   #:I18nArg
   #:i18n-arg-str))

(defpackage #:effect-html-internal
  (:use #:cl)
  (:import-from #:mandrill-ffi
                #:make-html-runtime-config
                #:html-runtime-configure)
  (:export #:register-html-expander
           #:register-html-attr-effect-expander
           #:register-html-component
           #:*form-csrf-req-expander*
           #:register-form-csrf-req-expander
           #:combine-html-steps
           #:html-compile-error
           #:compile-html-sequence
           #:parse-html-params
           #:build-html-fn-type
           ;; Layer-2 HTML runtime bootstrap re-exports for Layer-3 `cl/mer/`
           #:make-html-runtime-config
           #:html-runtime-configure)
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
                #:ui-sdk-csp-meta
                #:ui-input-group
                #:ui-input-clear
                #:ui-textarea
                #:ui-password-input
                #:ui-otp-input
                #:ui-checkbox
                #:ui-checkbox-field
                #:ui-select
                #:ui-select-item
                #:ui-number-input
                #:ui-date-picker
                #:ui-time-input
                #:ui-token-input
                #:ui-tabs
                #:ui-tabs-list
                #:ui-tabs-tab
                #:ui-tabs-panel
                #:ui-dialog
                #:ui-alert-dialog
                #:ui-drawer
                #:ui-collapsible
                #:ui-carousel
                #:ui-carousel-item
                #:ui-pagination
                #:ui-stepper
                #:ui-toolbar
                #:ui-separator
                #:ui-navigation-menu
                #:ui-navigation-menu-link))
