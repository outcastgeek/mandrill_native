;;;; cl/mer/package.lisp
;;;;
;;;; Unified package definitions for `cl/mer` built directly on `cl/effect_ring` (`ring:`):
;;;; `#:mer-internal`, `#:mer`, `#:mer-db`, `#:mer-html`, `#:mer-i18n`,
;;;; `#:mer-vite`, `#:mer-cli`, `#:mer-testing`, and `#:mer/dsl`.

(cl:in-package #:cl-user)

(cl:defpackage #:mer-internal
  (:use #:cl)
  (:export
   ;; Compile-time Configurator condition & introspection records
   #:mandrill-mer-config-error
   #:mer-config-error-diagnostic
   #:mandrill-mer-url-compile-error
   #:mer-url-error-diagnostic
   ;; Global registries (compile-time & runtime)
   #:*mer-apps*
   #:*mer-modules*
   #:*mer-directives*
   #:*mer-route-schemas*
   #:*mer-defined-renderers*
   #:*mer-defined-tweens*
   #:*mer-defined-request-methods*
   #:*mer-resource-tree-traversers*
   #:*mer-route-pregenerators*
   #:*mer-view-renderers*
   #:*mer-package-root-contexts*
   #:register-package-root-context
   #:lookup-package-root-context
   #:register-view-renderer
   #:lookup-view-renderer
   #:register-route-schema
   #:lookup-route-schema
   #:route-has-pregenerator-p
   #:parse-route-pattern-params
   #:register-defined-renderer
   #:register-defined-tween
   #:register-defined-request-method
   #:register-resource-tree-traverser
   #:%canonical-permission-name
   #:%compile-acl-principal
   #:%compile-acl-perm
   #:%compile-acl-entries
   #:%compile-acl-expr
   #:%parse-route-pattern-via-rust
   #:%expand-checked-route
   ;; Introspector & app spec structures
   #:mer-app-spec
   #:make-mer-app-spec
   #:mer-app-spec-p
   #:mer-app-spec-name
   #:mer-app-spec-budget-plist
   #:mer-app-spec-pipeline-stages
   #:mer-app-spec-security-policy
   #:mer-app-spec-session-factory
   #:mer-app-spec-default-permission
   #:mer-app-spec-default-csrf-options
   #:mer-app-spec-identity-config
   #:mer-app-spec-locale-negotiator
   #:mer-app-spec-db-config
   #:mer-app-spec-tweens-ordered
   #:mer-app-spec-derivers-ordered
   #:mer-app-spec-routes
   #:mer-app-spec-views
   #:mer-app-spec-renderers
   #:mer-app-spec-subscribers
   #:mer-app-spec-static-views
   #:mer-app-spec-cms-extensions
   #:mer-app-spec-settings
   #:mer-app-spec-web-config
   #:mer-app-spec-vite-manifest
   #:mer-app-spec-i18n-catalog
   #:mer-app-spec-i18n-locales
   #:mer-app-spec-probes
   #:mer-app-spec-metrics
   #:mer-app-spec-telemetry-config
   #:mer-app-spec-server-config
   #:mer-app-spec-html-config
   #:mer-app-spec-traverser
   #:mer-app-spec-root-context
   #:mer-app-spec-exception-views
   #:mer-app-spec-request-methods
   #:mer-app-spec-websockets
   #:mer-app-spec-introspector
   #:bootstrap-app-server-runtime!
   #:bootstrap-app-html-runtime!
   #:open-app-sql-pool!
   #:bootstrap-app-telemetry-runtime!
   #:bootstrap-app-web-runtime!
   #:bootstrap-app-cms-runtime!
   #:derive-app-default-locale
   #:init-app-identity-runtime!
   #:%register-app-routes-and-pipeline!
   #:%resolve-app-default-context
   #:mer-introspector
   #:make-mer-introspector
   #:mer-introspector-routes
   #:mer-introspector-views
   #:mer-introspector-tweens
   #:mer-introspector-derivers
   #:mer-introspector-renderers
   #:mer-introspector-pipeline
   #:mer-introspector-permissions
   #:mer-introspector-request-methods
   #:mer-introspector-directives
   ;; Topological sort & conflict helpers
   #:topo-sort-named-items
   #:normalize-route-pattern-signature
   #:validate-and-commit-config
   ;; Live-reload / direct-dispatch view wrapper
   #:resolve-view-callable
   ;; Request-scoped mutable box helpers (reified properties & callbacks)
   #:context-acl-lineage
   #:context-type-name
   #:make-request-bag
   #:request-bag-get
   #:request-bag-put
   #:request-bag-reify
   #:request-bag-add-response-callback
   #:request-bag-run-response-callbacks
   #:request-bag-add-finished-callback
   #:request-bag-run-finished-callbacks
   ;; Negative compile-fail subprocess runner helper
   #:run-sbcl-compile-check))

(cl:defpackage #:mer
  (:use #:coalton #:coalton-prelude)
  (:shadow #:Traversable)
  (:local-nicknames
   (#:mi   #:mer-internal)
   (#:eff  #:effect)
   (#:srv  #:effect-server)
   (#:ring #:effect-ring)
   (#:ri   #:effect-ring-internal)
   (#:html #:effect-html)
   (#:sql  #:effect-sql)
   (#:id   #:effect-server-identity)
   (#:web  #:effect-server-web)
   (#:cms  #:effect-cms)
   (#:otel #:effect-otel)
   (#:str  #:coalton/string)
   (#:lst  #:coalton/list)
   (#:opt  #:coalton/optional))
  (:import-from #:mer-internal
   #:mer-app-spec-server-config
   #:mer-app-spec-html-config
   #:bootstrap-app-server-runtime!
   #:bootstrap-app-html-runtime!
   #:open-app-sql-pool!)
  (:import-from #:effect-server
   #:PipelineStageSpec
   #:pipeline-stage
   #:pipeline-stage-phase
   #:pipeline-stage-order
   #:pipeline-stage-name
   #:pipeline-stage-key
   #:pipeline-stage-value)
  (:import-from #:effect-ring
   #:req-headers
   #:req-header
   #:req-body
   #:decode-params
   #:decode-body
   #:decode-query
   #:decode-path
   #:def-handler)
  (:export
   ;; --- Errors, Env, Request & Ring Interop (`request.lisp`) ---
   #:MerError
   #:HttpBadRequest
   #:HttpUnauthorized
   #:HttpForbidden
   #:HttpNotFound
   #:HttpMethodNotAllowed
   #:HttpConflict
   #:HttpMvccConflict
   #:HttpPayloadTooLarge
   #:HttpUnsupportedMediaType
   #:HttpUnprocessableEntity
   #:HttpInternalServerError
   #:HttpCommitOutcomeUnknown
   #:HttpServiceUnavailable
   #:HttpRedirect
   #:HttpCustomError
   #:status-code->mer-error
   #:mer-error-status
   #:mer-error-message
   #:mer-error-location
   #:mer-error->ring-error
   #:ring-error->mer-error
   #:mer-error->response
   #:MerEnv
   #:mer-env
   #:mer-env-runtime
   #:mer-env-sql-pool
   #:mer-env-cancellation
   #:mer-env-locale-default
   #:+key-mer-traversed+
   #:+key-mer-subpath+
   #:+key-mer-view-name+
   #:MerRequest
   #:mer-req
   #:request-ring
   #:request-from-ring
   #:wrap-ring-middleware
   #:request-id
   #:request-route-id
   #:request-route-name
   #:request-method
   #:request-path
   #:request-query
   #:req-headers
   #:req-header
   #:request-cookie
   #:req-body
   #:request-body-string
   #:request-matchdict
   #:request-match-param
   #:request-query-param
   #:request-csp-nonce
   #:request-locale-name
   #:request-vhm-root
   #:request-body-params
   #:request-query-params
   #:request-match-params
   #:request-json-body
   #:decode-params
   #:decode-body
   #:decode-query
   #:decode-path
   #:request-trace-id-hi
   #:request-trace-id-lo
   #:request-context
   #:request-with-context
   #:request-with-context-name
   #:request-with-locale
   #:request-traversed
   #:request-subpath
   #:request-view-name
   #:request-with-traversal
   #:request-reified-get
   #:request-reified-set
   #:request-reify
   #:add-response-callback
   #:run-response-callbacks
   #:add-finished-callback
   #:run-finished-callbacks
   #:NullableI64
   #:NullableNull
   #:NullableSome
   #:nullable-i64-from-opt
   #:runtime-counter-inc!
   #:runtime-counter-get
   #:commit-mer-response

   ;; --- Layer-1 Rust Pipeline (`pipeline.lisp`, unified with `#:effect-server`) ---
   #:PipelineStageSpec
   #:pipeline-stage
   #:pipeline-stage-phase
   #:pipeline-stage-order
   #:pipeline-stage-name
   #:pipeline-stage-key
   #:pipeline-stage-value
   #:pipeline-before-security-headers
   #:pipeline-before-pinned-localization
   #:pipeline-preconditions-etag
   #:pipeline-after-compression
   #:pipeline-after-output-cache
   #:pipeline-after-set-header
   #:pipeline-on-exit-metrics
   #:validate-pipeline-stage
   #:install-pipeline-stages

   ;; --- Reverse URLs (`urls.lisp` + `route-patterns.lisp`) ---
   #:UrlOptions
   #:default-url-options
   #:url-opts
   #:url-opt-query
   #:url-opt-anchor
   #:url-opt-scheme
   #:url-opt-host
   #:url-opt-port
   #:UrlPregenerator
   #:url-pregenerator
   #:apply-pregenerator
   #:route-path
   #:route-url
   #:route-url-with-options
   #:resource-path
   #:resource-url
   #:static-path
   #:static-url
   #:current-route-path
   #:current-route-url
   #:append-query-and-anchor
   #:url-path
   #:url-for
   #:route-pattern
   #:def-resource-tree

   ;; --- Resource-Tree Traversal & Location (`traversal.lisp`) ---
   #:ResourceNode
   #:resource-parent
   #:resource-name
   #:Traversable
   #:child-resource
   #:ITraverser
   #:traverse-from-root
   #:BoxedResource
   #:boxed-resource
   #:boxed-resource-name
   #:boxed-resource-parent
   #:boxed-resource-payload
   #:boxed-resource-acl
   #:boxed-resource-lookup
   #:TraversalOutcome
   #:traversal-context
   #:traversal-traversed
   #:traversal-subpath
   #:traversal-view-name
   #:traversal-root
   #:lineage
   #:find-root
   #:find-resource
   #:resource-path-segments
   #:inside?
   #:virtual-root
   #:traverse-resource-tree
   #:traverse-typed-root

   ;; --- Predicates (`predicates.lisp`) ---
   #:RoutePredicate
   #:PredMethod
   #:PredHeader
   #:PredQueryParam
   #:PredMatchParam
   #:PredXhr
   #:PredAccept
   #:PredCustom
   #:ViewPredicate
   #:ViewPredMethod
   #:ViewPredAccept
   #:ViewPredXhr
   #:ViewPredHeader
   #:ViewPredRequestParam
   #:ViewPredContextName
   #:ViewPredContainment
   #:ViewPredPermission
   #:ViewPredCheckCsrf
   #:ViewPredRouteName
   #:ViewPredPaths
   #:ViewPredCustom
   #:evaluate-route-predicate
   #:evaluate-route-predicates
   #:evaluate-view-predicate
   #:evaluate-view-predicates
   #:view-predicates

   ;; --- 6 Pyramid Lifecycle Events (`events.lisp`) ---
   #:MerEventKind
   #:EvtApplicationCreated
   #:EvtNewRequest
   #:EvtBeforeTraversal
   #:EvtContextFound
   #:EvtBeforeRender
   #:EvtNewResponse
   #:MerLifecycleEvent
   #:ApplicationCreatedEvent
   #:NewRequestEvent
   #:BeforeTraversalEvent
   #:ContextFoundEvent
   #:BeforeRenderEvent
   #:NewResponseEvent
   #:SubscriberEntry
   #:make-subscriber-entry
   #:make-subscriber-entry-with-predicates
   #:subscriber
   #:subscriber-event-kind
   #:subscriber-name
   #:subscriber-handler
   #:subscriber-predicates
   #:notify-subscribers

   ;; --- Pluggable Renderers (`renderers.lisp`) ---
   #:RendererInput
   #:renderer-input
   #:renderer-input-value
   #:renderer-input-globals
   #:renderer-input-with-global
   #:renderer-globals-params
   #:request-globals-params
   #:MerRenderer
   #:renderer-name
   #:render-value
   #:NamedRenderer
   #:named-renderer
   #:named-renderer-name
   #:named-renderer-fn
   #:RendererRegistry
   #:empty-renderer-registry
   #:default-renderer-registry
   #:registry-add-renderer
   #:registry-override-renderer
   #:registry-find-renderer
   #:renderer-global
   #:request-renderer-global
   #:def-renderer
   #:RenderPayload
   #:RenderDeferred
   #:RenderTextValue
   #:HasRendererGlobals
   #:request-set-render-payload!
   #:request-take-render-payload
   #:request-in-rendered-deriver?
   #:render-json-payload-now
   #:render-html-payload-now
   #:json-error-exception-view
   #:render-to-response
   #:render-with-before-render
   #:ResponseAdapter
   #:response-adapter
   #:adapt-to-response
   #:negotiate-representation

   ;; --- Pyramid 2.0 Security & ACL on `identity_rs` (`security.lisp`) ---
   #:Principal
   #:Everyone
   #:Authenticated
   #:PrincipalUser
   #:PrincipalRole
   #:PrincipalPermission
   #:AclAction
   #:Allow
   #:Deny
   #:AclPermission
   #:Perm
   #:AllPermissions
   #:AclAce
   #:make-ace
   #:acl-list
   #:ace-action
   #:ace-principal
   #:ace-permission
   #:HasAcl
   #:resource-acl
   #:AclDecision
   #:AclAllowed
   #:AclDenied
   #:acl-allowed?
   #:acl-permits?
   #:acl-permits-lineage?
   #:principals-allowed-by-permission
   #:ISecurityPolicy
   #:policy-identity
   #:policy-authenticated-userid
   #:policy-effective-principals
   #:policy-permits?
   #:policy-remember
   #:policy-forget
   #:IdentitySecurityPolicy
   #:identity-security-policy
   #:identity-security-policy-from-budget
   #:identity-policy-max-cookie-bytes
   #:identity-policy-max-token-bytes
   #:first-set-cookie-pair
   #:request-security-policy
   #:request-bind-security-policy
   #:has-permission
   #:CsrfOptions
   #:default-csrf-options
   #:request-bind-csrf-options
   #:request-csrf-options
   #:csrf-require?
   #:csrf-check-origin?
   #:csrf-header-name
   #:csrf-param-name
   #:check-csrf-origin
   #:check-csrf-token
   #:new-csrf-token
   #:get-csrf-token
   #:no-permission-required
   #:permission-is-anonymous?
   #:protected-mutating-view

   ;; --- Encrypted Cookie Sessions & Flash (`session.lisp`) ---
   #:ISessionFactory
   #:open-request-session
   #:MerSession
   #:make-mer-session
   #:session-cookie
   #:session-changed?
   #:session-invalidated?
   #:session-flash
   #:session-pop-flash
   #:session-peek-flash
   #:session-invalidate
   #:session-mark-changed
   #:session-set-cookie-header
   #:MerEncryptedSessionFactory
   #:session-factory
   #:mer-session-factory-from-budget
   #:request-session-factory
   #:request-bind-session-factory
   #:request-session

   ;; --- Layer-2 Tweens (`tweens.lisp`) ---
   #:tween-ingress
   #:tween-excview
   #:tween-main
   #:TweenSpec
   #:tween-spec
   #:tween-spec-name
   #:tween-spec-over
   #:tween-spec-under
   #:tween-spec-factory
   #:compose-tweens
   #:excview-tween-factory
   #:invoke-subrequest

   ;; --- Views & All 8 Built-In Pyramid Derivers (`views.lisp`) ---
   #:ViewDeriverSpec
   #:view-deriver-spec
   #:deriver-name
   #:deriver-over
   #:deriver-under
   #:deriver-apply
   #:built-in-deriver-names
   #:ViewConfig
   #:view-spec
   #:view-config-route-name
   #:view-config-context-name
   #:view-config-view-name
   #:view-config-renderer
   #:view-config-permission
   #:view-config-require-csrf?
   #:view-config-http-cache-secs
   #:view-config-predicates
   #:view-config-handler
   #:apply-view-derivers
   #:ExceptionKind
   #:ExcNotFound
   #:ExcForbidden
   #:ExcUnauthorized
   #:ExcBadRequest
   #:ExcConflict
   #:ExcGeneral
   #:ExceptionViewEntry
   #:make-exception-view-entry
   #:ExceptionViewTable
   #:make-exception-view-table
   #:empty-exception-view-table
   #:exception-views
   #:dispatch-exception-view
   #:RequestMethodSpec
   #:make-request-method-spec
   #:request-method-name
   #:request-method-reify?
   #:invoke-request-method
   #:MerRouterState
   #:router-state
   #:router->ring-handler
   #:HttpCacheSpec
   #:http-cache-spec
   #:make-probes-liveness-handler
   #:make-probes-readiness-handler
   #:make-metrics-scrape-handler
   #:dispatch-mer-request

   ;; --- Settings (`settings.lisp`) ---
   #:MerSettings
   #:get-settings
   #:setting-get
   #:setting-get-or
   #:setting-required
   #:setting-bool
   #:setting-i64

   ;; --- Static Views (`static.lisp`) ---
   #:StaticViewSpec
   #:static-view
   #:static-view-prefix
   #:static-view-dir
   #:static-view-cache-max-age
   #:static-view-immutable?
   #:serve-static-request

   ;; --- Declarative Configurator & Grammar Macros (`configurator.lisp` + `dsl-macros.lisp`) ---
   #:def-app-package
   #:def-handler
   #:def-exception-handler
   #:def-request-method
   #:def-page
   #:def-tween
   #:def-before-render
   #:def-acl-resource
   #:def-app
   #:def-module
   #:compile-app-router
   #:add-directive
   #:ingress
   #:excview
   #:main
   #:no-permission-required-token
   #:app-budget
   #:app-spec?
   #:app-static-dir
   #:directive-add-permission!
   #:app-introspector
   #:introspector-routes
   #:introspector-views
   #:introspector-tweens
   #:introspector-derivers
   #:introspector-renderers
   #:introspector-pipeline
   #:introspector-permissions
   #:introspector-request-methods
   #:introspector-directives
   #:csrf-options
   #:settings-spec
   #:lookup-app
   #:mer-app-spec-server-config
   #:mer-app-spec-html-config
   #:bootstrap-app-server-runtime!
   #:bootstrap-app-html-runtime!
   #:open-app-sql-pool!
   #:mandrill-mer-config-error
   #:mer-config-error-diagnostic
   #:mandrill-mer-url-compile-error
   #:mer-url-error-diagnostic))

(cl:defpackage #:mer-db
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff  #:effect)
   (#:sql  #:effect-sql)
   (#:srv  #:effect-server)
   (#:ring #:effect-ring)
   (#:mer  #:mer))
  (:export
   #:MerDbConfig
   #:db-config
   #:mer-db-pool
   #:mer-db-tx-mode
   #:mer-db-retry-max-attempts
   #:mer-db-read-only-safe-methods?
   #:sql-error->mer-error
   #:request-db-config
   #:request-bind-db-config
   #:request-dbsession
   #:tm-tween
   #:retry-tween
   #:mvcc-tween
   #:mvcc-tween-from-request
   #:mvcc-tween-from-env
   #:mvcc-tween-from-env-mode
   #:tm-tween-factory
   #:retry-tween-factory))

(cl:defpackage #:mer-html
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff  #:effect)
   (#:srv  #:effect-server)
   (#:ring #:effect-ring)
   (#:mer  #:mer))
  (:import-from #:effect-html
   #:HtmlSink
   #:HtmlError
   #:DatastarMode
   #:DatastarOuter
   #:DatastarInner
   #:DatastarReplace
   #:DatastarPrepend
   #:DatastarAppend
   #:DatastarBefore
   #:DatastarAfter
   #:DatastarRemove
   #:SuspenseHandle
   #:SuspenseDocument
   #:mandrill-html-compile-error
   #:html-error-diagnostic
   #:with-html-sink
   #:render-html-to-string
   #:html-suspense-begin
   #:html-suspense-submit-slot
   #:html-suspense-finish
   #:render-suspense-document
   #:stream-http-suspense
   #:datastar-patch-elements
   #:datastar-patch-signals
   #:def-html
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
   #:csrf-hidden-input)
  (:export
   #:HtmlSink
   #:HtmlError
   #:DatastarMode
   #:DatastarOuter
   #:DatastarInner
   #:DatastarReplace
   #:DatastarPrepend
   #:DatastarAppend
   #:DatastarBefore
   #:DatastarAfter
   #:DatastarRemove
   #:SuspenseHandle
   #:SuspenseDocument
   #:mandrill-html-compile-error
   #:html-error-diagnostic
   #:with-html-sink
   #:render-html-to-string
   #:html-suspense-begin
   #:html-suspense-submit-slot
   #:html-suspense-finish
   #:render-suspense-document
   #:stream-http-suspense
   #:datastar-patch-elements
   #:datastar-patch-signals
   #:def-html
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
   #:csrf-hidden-input
   #:render-datastar-patch-response
   #:render-datastar-signals-response
   #:render-html-response))

(cl:defpackage #:mer-i18n
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff  #:effect)
   (#:web  #:effect-server-web)
   (#:html #:effect-html)
   (#:str  #:coalton/string)
   (#:ring #:effect-ring)
   (#:mer  #:mer))
  (:import-from #:mer
   #:request-locale-name)
  (:export
   #:TranslationString
   #:translation-string
   #:translation-domain
   #:translation-msgid
   #:translation-default
   #:TranslationStringFactory
   #:make-translation-string-factory
   #:tsf-call
   #:Localizer
   #:localizer
   #:localizer-locale-name
   #:localizer-accept-language
   #:localizer-translate
   #:localizer-pluralize
   #:localizer-write-html-sink
   #:request-localizer
   #:request-pinned-catalog
   #:request-locale-name
   #:request-supported-locales
   #:request-bind-supported-locales
   #:make-locale-route-predicate
   #:request-locale-links
   #:locale-link-href
   #:LocaleNegotiator
   #:locale-negotiator
   #:request-locale-negotiator
   #:request-bind-locale-negotiator
   #:negotiate-request-locale
   #:i18n-route-pregenerator
   #:i18n-pregenerator
   #:HreflangLink
   #:hreflang-link
   #:hreflang-lang
   #:hreflang-href
   #:build-hreflang-links
   #:hreflang-links))

(cl:defpackage #:mer-vite
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff #:effect)
   (#:srv #:effect-server)
   (#:web #:effect-server-web))
  (:import-from #:mer-internal
   #:mer-app-spec-server-config
   #:mer-app-spec-html-config
   #:bootstrap-app-server-runtime!
   #:bootstrap-app-html-runtime!
   #:open-app-sql-pool!)
  (:import-from #:effect-server-web
   #:def-vite-manifest
   #:vite-asset-url
   #:asset-url
   #:with-vite-manifest
   #:find-vite-manifest
   #:system-subpath
   #:resolve-system-subpath
   #:static-file-size)
  (:export
   #:def-vite-manifest
   #:vite-asset-url
   #:asset-url
   #:with-vite-manifest
   #:find-vite-manifest
   #:system-subpath
   #:resolve-system-subpath
   #:static-file-size
   #:CacheBuster
   #:cache-buster-resolve
   #:vite-cache-buster))

(cl:defpackage #:mer-cli
  (:use #:cl)
  (:export
   #:skip-smoke-autorun-p
   #:mer-cli-command
   #:serve-app
   #:migrate
   #:cli-migrate-down
   #:cli-migrate-recover
   #:seed
   #:seed-effect
   #:dispatch-cli
   #:def-cli
   #:build-executable
   #:build-app-binary))

(cl:defpackage #:mer-testing
  (:use #:coalton #:coalton-prelude)
  (:import-from #:effect-ring
   #:resp-status
   #:resp-headers
   #:resp-header-alist
   #:resp-header
   #:resp-body
   #:assert-status
   #:assert-header
   #:assert-body
   #:expect-http
   #:test-run-effect
   #:test-recent-logs
   #:test-inflight-ops
   #:test-inflight-fibers)
  (:local-nicknames
   (#:mi   #:mer-internal)
   (#:eff  #:effect)
   (#:srv  #:effect-server)
   (#:ring #:effect-ring)
   (#:sql  #:effect-sql)
   (#:id   #:effect-server-identity)
   (#:str  #:coalton/string)
   (#:mer  #:mer))
  (:export
   #:TestRequestSpec
   #:test-request
   #:test-get
   #:test-post
   #:test-dispatch-synthetic
   #:test-assert-status
   #:test-assert-body-contains
   #:NegativeProofSpec
   #:negative-proof
   #:NegativeProofOutcome
   #:proof-passed?
   #:proof-exit-code
   #:proof-output
   #:run-negative-proof
   ;; Unified zero-port test harness (`test-harness.lisp`, standing on `ring:with-test-server`)
   #:with-test-app
   #:with-test-db
   #:with-temp-db-path
   #:test-request!
   #:test-get!
   #:test-post!
   #:test-run-effect
   #:test-recent-logs
   #:test-inflight-ops
   #:test-inflight-fibers
   #:test-login!
   #:test-csrf!
   #:test-call
   #:test-app-policy
   #:def-smoke-check
   #:def-smoke-suite
   #:def-effect-check
   #:expect-http
   #:run-gc-stress!
   #:test-app-runtime
   #:test-app-router
   #:resp-status
   #:resp-headers
   #:resp-header-alist
   #:resp-header
   #:resp-body
   #:assert-status
   #:assert-header
   #:assert-body
   #:assert-disabled-partitions
   #:assert-tweens
   #:assert-routes
   #:assert-reversible-migrations!))

;;; ---------------------------------------------------------------------------
;;; Unified Readable Business-App DSL Package (`#:mer/dsl`)
;;; Built directly on `cl/effect_ring` universal map ops + Ring responses
;;; Strictly <= 35 macros and <= 180 total exports (0 orphans, 0 firewall leaks)
;;; ---------------------------------------------------------------------------

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defmacro %define-reexporting-package (name cl:&body clauses)
    (cl:let ((std-clauses cl:nil)
             (reexport-syms cl:nil))
      (cl:dolist (c clauses)
        (cl:if (cl:eq (cl:car c) :reexport-from)
               (cl:let ((pkg (cl:second c))
                        (syms (cl:cddr c)))
                 (cl:push `(:import-from ,pkg ,@syms) std-clauses)
                 (cl:setf reexport-syms (cl:nconc reexport-syms (cl:copy-list syms))))
               (cl:push c std-clauses)))
      `(cl:defpackage ,name
         ,@(cl:nreverse std-clauses)
         (:export ,@reexport-syms)))))

(%define-reexporting-package #:mer/dsl
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff  #:effect)
   (#:srv  #:effect-server)
   (#:ring #:effect-ring)
   (#:html #:effect-html)
   (#:sql  #:effect-sql)
   (#:id   #:effect-server-identity)
   (#:web  #:effect-server-web)
   (#:cms  #:effect-cms)
   (#:otel #:effect-otel)
   (#:mer  #:mer)
   (#:mdb  #:mer-db)
   (#:mh   #:mer-html)
   (#:mi18 #:mer-i18n)
   (#:mv   #:mer-vite)
   (#:mt   #:mer-testing)
   (#:str  #:coalton/string))
  (:reexport-from #:effect
   #:Effect #:HasSql #:HasHtml #:HasI18n #:HasIdentity #:HasWeb #:HasCms
   #:HasOtel #:HasClock #:HasRuntime
   #:cat #:bytes #:seconds
   #:def-fn #:def-record #:def-schema
   #:with-scope
   #:Params #:SchemaError
   #:require #:str-empty? #:non-empty? #:str-trim
   #:str-contains? #:str-starts-with?
   #:parse-i64 #:i64->string #:u64->string
   #:opt-or #:opt-some? #:opt-none?
   #:find-by)
  (:reexport-from #:effect-ring
   #:RingRequest #:RingResponse #:RingBody #:RingKey
   #:get #:get-in #:assoc #:assoc-in
   #:response #:status #:header
   #:SseWriter #:sse-send-comment #:sse-send-retry
   #:sse-patch-elements #:sse-patch-signals)
  (:reexport-from #:effect-html
   #:def-html #:def-layout #:html-suspense
   #:each #:when-html #:script-json)
  (:reexport-from #:effect-sql
   #:def-migrations #:with-migrations #:def-turso-query
   #:with-tx #:with-savepoint
   #:TxConcurrent)
  (:reexport-from #:effect-otel
   #:with-span #:log! #:metric!)
  (:reexport-from #:effect-server-web
   #:def-i18n-catalog)
  (:reexport-from #:mer
   #:def-app #:def-handler #:def-exception-handler #:def-page
   #:url-path
   #:MerRequest #:MerError #:MerEnv
   #:Everyone #:acl-allowed? #:json-error-exception-view
   #:request-vhm-root
   #:decode-body #:decode-query
   #:NullableI64 #:nullable-i64-from-opt)
  (:reexport-from #:mer-i18n
   #:HreflangLink #:hreflang-lang #:hreflang-href)
  (:reexport-from #:mer-db
   #:sql-error->mer-error)
  (:export
   #:count #:count-i64 #:t!
   #:effective-locale #:locale-links #:locale-href
   #:IntoMerError #:into-mer-error
   #:IntoMerReturn
   #:req-body-params
   #:dbsession #:db-query #:db-query-one #:db-query-opt #:db-find-or-404 #:db-exec
   #:with-cms-tx
   #:pop-flash #:flash! #:flash-redirect!
   #:authenticated-username #:require-username
   #:authenticated? #:identity-ctx #:effective-principals #:require-stepup-password!
   #:req-has-permission
   #:maybe-csrf #:csrf-token-for-headers #:remember! #:forget!
   #:assert-true #:assert-eq))
