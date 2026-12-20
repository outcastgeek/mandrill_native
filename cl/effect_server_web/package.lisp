;;;; cl/effect_server_web/package.lisp
;;;;
;;;; Package definitions for `#:effect-server-web-internal` (Common Lisp compile-time
;;;; Vite & i18n `MessageContract` macros and conditions) and `#:effect-server-web`
;;;; (public Coalton 0.2 + macro API over Rust `crates/effect_server_web`).

(defpackage #:effect-server-web-internal
  (:use #:cl)
  (:import-from #:mandrill-ffi
   ;; Re-exported Layer-1 web/Vite/i18n host ops & flags so Layer-3 `cl/mer/`
   ;; never calls `mandrill-ffi:web-*` directly.
   #:web-configure
   #:web-load-vite-manifest
   #:web-i18n-load-dir
   #:web-i18n-stage
   #:web-i18n-publish
   #:+mandrill-web-flag-csp-nonce+
   #:+mandrill-web-flag-hsts+
   #:+mandrill-web-flag-compression+
   #:+mandrill-web-flag-cors+
   #:+mandrill-web-flag-etag+
   #:+mandrill-web-flag-output-cache+)
  (:export
   ;; Re-exported Layer-1 web/Vite/i18n host ops & flags for Layer-3 `cl/mer/`
   #:web-configure
   #:web-load-vite-manifest
   #:web-i18n-load-dir
   #:web-i18n-stage
   #:web-i18n-publish
   #:+mandrill-web-flag-csp-nonce+
   #:+mandrill-web-flag-hsts+
   #:+mandrill-web-flag-compression+
   #:+mandrill-web-flag-cors+
   #:+mandrill-web-flag-etag+
   #:+mandrill-web-flag-output-cache+

   ;; Compile-time Vite manifest structs, registry, & macros (`vite.lisp`)
   #:vite-manifest-spec
   #:make-vite-manifest-spec
   #:vite-manifest-spec-p
   #:vite-manifest-spec-name
   #:vite-manifest-spec-static-dir
   #:vite-manifest-spec-url-prefix
   #:vite-manifest-spec-entry-count
   #:vite-manifest-url-prefix
   #:vite-manifest-static-dir
   #:def-vite-manifest
   #:vite-asset-url
   #:asset-url
   #:vite-stylesheet
   #:vite-script
   #:with-vite-manifest
   #:find-vite-manifest
   #:resolve-vite-asset-comptime
   #:resolve-system-subpath
   #:system-subpath
   #:resolve-static-file-size
   #:static-file-size

   ;; Compile-time i18n `MessageContract` condition, structs, & macros (`i18n-macros.lisp`)
   #:canonicalize-bcp47-keyword
   #:mandrill-i18n-compile-error
   #:i18n-error-diagnostic
   #:i18n-error-catalog-name
   #:i18n-error-message-key
   #:i18n-message-contract
   #:i18n-message-contract-p
   #:i18n-message-contract-key
   #:i18n-message-contract-params
   #:i18n-message-contract-messages
   #:i18n-catalog-spec
   #:i18n-catalog-spec-p
   #:i18n-catalog-spec-name
   #:i18n-catalog-spec-default-locale
   #:i18n-catalog-spec-dir
   #:i18n-catalog-spec-contracts
   #:i18n-catalog-entries
   #:bound-message
   #:make-bound-message
   #:bound-message-p
   #:bound-message-catalog-name
   #:bound-message-key
   #:bound-message-args
   #:def-i18n-catalog
   #:i18n-check-message
   #:find-i18n-catalog
   #:find-package-i18n-catalog
   #:validate-i18n-key
   #:validate-i18n-call))

(defpackage #:effect-server-web
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff #:effect)
   (#:rt #:effect-internal)
   (#:ffi #:mandrill-ffi)
   (#:srv #:effect-server)
   (#:web-int #:effect-server-web-internal)
   (#:str #:coalton/string))
  (:import-from #:effect-server-web-internal
   #:vite-manifest-spec
   #:make-vite-manifest-spec
   #:vite-manifest-spec-p
   #:vite-manifest-spec-name
   #:vite-manifest-spec-static-dir
   #:vite-manifest-spec-url-prefix
   #:vite-manifest-spec-entry-count
   #:vite-manifest-url-prefix
   #:vite-manifest-static-dir
   #:def-vite-manifest
   #:vite-asset-url
   #:asset-url
   #:vite-stylesheet
   #:vite-script
   #:with-vite-manifest
   #:find-vite-manifest
   #:resolve-vite-asset-comptime
   #:resolve-system-subpath
   #:system-subpath
   #:static-file-size
   #:canonicalize-bcp47-keyword
   #:mandrill-i18n-compile-error
   #:i18n-error-diagnostic
   #:i18n-error-catalog-name
   #:i18n-error-message-key
   #:i18n-message-contract
   #:i18n-message-contract-p
   #:i18n-message-contract-key
   #:i18n-message-contract-params
   #:i18n-message-contract-messages
   #:i18n-catalog-spec
   #:i18n-catalog-spec-p
   #:i18n-catalog-spec-name
   #:i18n-catalog-spec-default-locale
   #:i18n-catalog-spec-dir
   #:i18n-catalog-spec-contracts
   #:i18n-catalog-entries
   #:bound-message
   #:make-bound-message
   #:bound-message-p
   #:bound-message-catalog-name
   #:bound-message-key
   #:bound-message-args
   #:def-i18n-catalog
   #:i18n-check-message
   #:find-i18n-catalog)
  (:export
   ;; Typed Web error (`security.lisp`)
   #:WebError
   #:WebInvalidArg
   #:WebInvalidConfig
   #:WebMemoryUnderbudget
   #:WebNoSlot
   #:WebRuntimeClosed
   #:WebTimeout
   #:WebCancelled
   #:WebNotFound
   #:WebConflict
   #:WebUnauthorized
   #:WebForbidden
   #:WebIoError
   #:WebProtocolError
   #:WebInternalDefect
   #:WebSubsystemDisabled
   #:WebUnexpectedStatus
   #:web-error-from-status
   #:web-error-message
   #:web-error->status

   ;; Feature flags & Layer-1 security configuration (`security.lisp`)
   #:web-flag-none
   #:web-flag-csp-nonce
   #:web-flag-hsts
   #:web-flag-compression
   #:web-flag-cors
   #:web-flag-etag
   #:web-flag-output-cache
   #:web-flags-or
   #:web-combine-flags
   #:WebSecurityConfig
   #:web-security-config
   #:web-config-feature-flags
   #:web-config-hsts-max-age-secs
   #:web-config-max-body-bytes
   #:web-config-csp-policy
   #:web-config-cors-origin
   #:web-config-static-dir
   #:web-config-default-locale
   #:CspHeaderResult
   #:csp-header-nonce
   #:csp-header-value
   #:StaticFileResponse
   #:static-file-status
   #:static-file-content-type
   #:static-file-etag
   #:static-file-cache-control
   #:static-file-content-range
   #:static-file-headers
   #:static-file-body
   #:static-file-body-string
   #:web-configure
   #:web-generate-csp-header
   #:web-check-cors-origin
   #:web-load-vite-manifest
   #:web-resolve-vite-asset
   #:web-read-static-file
   #:web-read-static-file-full
   #:web-canonicalize-locale
   #:web-culture-primary-subtag
   #:web-negotiate-locale
   #:web-compute-etag
   #:web-if-none-match
   #:web-prometheus-inc-counter
   #:web-prometheus-scrape
   ;; Canonical Layer-1 Pipeline stage identifier symbols
   #:security-headers
   #:pinned-localization
   #:compression
   #:output-cache

   ;; Compile-time Vite manifest verification (`vite.lisp`)
   #:vite-manifest-spec
   #:make-vite-manifest-spec
   #:vite-manifest-spec-p
   #:vite-manifest-spec-name
   #:vite-manifest-spec-static-dir
   #:vite-manifest-spec-url-prefix
   #:vite-manifest-spec-entry-count
   #:vite-manifest-url-prefix
   #:vite-manifest-static-dir
   #:def-vite-manifest
   #:vite-asset-url
   #:asset-url
   #:vite-stylesheet
   #:vite-script
   #:with-vite-manifest
   #:find-vite-manifest
   #:resolve-vite-asset-comptime
   #:resolve-system-subpath
   #:system-subpath
   #:static-file-size

   ;; Compile-time i18n `MessageContract` validation (`i18n-macros.lisp`)
   #:canonicalize-bcp47-keyword
   #:mandrill-i18n-compile-error
   #:i18n-error-diagnostic
   #:i18n-error-catalog-name
   #:i18n-error-message-key
   #:i18n-message-contract
   #:i18n-message-contract-p
   #:i18n-message-contract-key
   #:i18n-message-contract-params
   #:i18n-message-contract-messages
   #:i18n-catalog-spec
   #:i18n-catalog-spec-p
   #:i18n-catalog-spec-name
   #:i18n-catalog-spec-default-locale
   #:i18n-catalog-spec-dir
   #:i18n-catalog-spec-contracts
   #:i18n-catalog-entries
   #:bound-message
   #:make-bound-message
   #:bound-message-p
   #:bound-message-catalog-name
   #:bound-message-key
   #:bound-message-args
   #:def-i18n-catalog
   #:i18n-check-message
   #:find-i18n-catalog

   ;; Runtime `PinnedCatalog` + `LocalizedCatalog` over Rust `WebSubsystemState` (`i18n.lisp`)
   #:PinnedCatalog
   #:make-pinned-catalog
   #:pinned-catalog-generation-id
   #:pinned-catalog-accept-language
   #:pinned-catalog-runtime
   #:LocalizedTranslation
   #:localized-locale
   #:localized-text
   #:LocalizedCatalog
   #:catalog-accept-language
   #:catalog-translate
   #:catalog-translate-args
   #:I18nParamValue
   #:i18n-param->string
   #:i18n-register
   #:i18n-register-catalog
   #:register-i18n-catalog
   #:i18n-pin-catalog
   #:i18n-translate
   #:i18n-translate-args
   #:translate))
