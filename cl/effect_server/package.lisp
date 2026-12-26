;;;; cl/effect_server/package.lisp
;;;;
;;;; Package definitions for `#:effect-server-internal` (Layer-2 CL-level host
;;;; bindings over `mandrill-ffi` for Layer-3 `cl/mer/`) and `#:effect-server`
;;;; (Coalton 0.2 HTTP transport, reversible routing, Layer-1 pipeline stages,
;;;; streaming responses, and RFC 9110 content negotiation backed by
;;;; `crates/effect_server`).

(defpackage #:effect-server-internal
  (:use #:cl)
  (:import-from #:mandrill-ffi
   ;; Re-exported Layer-1 HTTP/server comptime validators, runtime ops, snapshot accessors,
   ;; and pipeline/route/response constants so Layer-3 `cl/mer/` never calls `mandrill-ffi:*` directly.
   #:comptime-validate-pipeline-stage
   #:comptime-parse-route-pattern
   #:server-register-route
   #:server-register-pipeline-stage
   #:server-start-listener
   #:server-query-param
   #:server-cookie-get
   #:server-parse-traversal-segments
   #:server-reverse-route
   #:server-reverse-route-full
   #:server-inject-synthetic-request
   #:server-read-synthetic-response
   #:server-read-synthetic-response-packed
   #:http-request-snapshot
   #:http-request-snapshot-info
   #:http-request-snapshot-info-request-id
   #:http-request-snapshot-info-route-id
   #:http-request-snapshot-info-captures
   #:http-request-snapshot-info-headers
   #:http-request-snapshot-info-method
   #:http-request-snapshot-info-path
   #:http-request-snapshot-info-query
   #:http-request-snapshot-info-body
   #:http-request-snapshot-info-csp-nonce
   #:http-request-snapshot-info-locale-tag
   #:http-request-snapshot-info-trace-id-hi
   #:http-request-snapshot-info-trace-id-lo
   #:http-request-snapshot-info-server-port
   #:http-request-snapshot-info-is-websocket
   #:http-request-snapshot-info-secure-transport
   #:http-request-snapshot-info-remote-addr
   #:http-request-snapshot-info-protocol
   #:http-respond-bytes
   #:ws-send-text
   #:ws-send-bytes
   #:ws-send-ping
   #:ws-send-pong
   #:ws-close
   #:+mandrill-pipeline-before+
   #:+mandrill-pipeline-preconditions+
   #:+mandrill-pipeline-after+
   #:+mandrill-pipeline-on-exit+
   #:+mandrill-route-flag-traverse+
   #:+mandrill-route-flag-websocket+
   #:+comptime-route-flag-wildcard+
   #:+mandrill-response-flag-stream+
   #:+mandrill-response-flag-sse+
   #:+mandrill-response-flag-ws-custom-ping+)
  (:export
   #:comptime-validate-pipeline-stage
   #:comptime-parse-route-pattern
   #:server-register-route
   #:server-register-pipeline-stage
   #:server-start-listener
   #:server-query-param
   #:server-cookie-get
   #:server-parse-traversal-segments
   #:server-reverse-route
   #:server-reverse-route-full
   #:server-inject-synthetic-request
   #:server-read-synthetic-response
   #:server-read-synthetic-response-packed
   #:http-request-snapshot
   #:http-request-snapshot-info
   #:http-request-snapshot-info-request-id
   #:http-request-snapshot-info-route-id
   #:http-request-snapshot-info-captures
   #:http-request-snapshot-info-headers
   #:http-request-snapshot-info-method
   #:http-request-snapshot-info-path
   #:http-request-snapshot-info-query
   #:http-request-snapshot-info-body
   #:http-request-snapshot-info-csp-nonce
   #:http-request-snapshot-info-locale-tag
   #:http-request-snapshot-info-trace-id-hi
   #:http-request-snapshot-info-trace-id-lo
   #:http-request-snapshot-info-server-port
   #:http-request-snapshot-info-is-websocket
   #:http-request-snapshot-info-secure-transport
   #:http-request-snapshot-info-remote-addr
   #:http-request-snapshot-info-protocol
   #:http-respond-bytes
   #:ws-send-text
   #:ws-send-bytes
   #:ws-send-ping
   #:ws-send-pong
   #:ws-close
   #:+mandrill-pipeline-before+
   #:+mandrill-pipeline-preconditions+
   #:+mandrill-pipeline-after+
   #:+mandrill-pipeline-on-exit+
   #:+mandrill-route-flag-traverse+
   #:+mandrill-route-flag-websocket+
   #:+comptime-route-flag-wildcard+
   #:+mandrill-response-flag-stream+
   #:+mandrill-response-flag-sse+
   #:+mandrill-response-flag-ws-custom-ping+))

(defpackage #:effect-server
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff #:effect)
   (#:rt #:effect-internal)
   (#:ffi #:mandrill-ffi)
   (#:str #:coalton/string))
  (:export
   ;; Server HTTP Methods (`types.lisp`)
   #:ServerMethod
   #:MethodGet
   #:MethodPost
   #:MethodPut
   #:MethodPatch
   #:MethodDelete
   #:MethodHead
   #:MethodOptions
   #:MethodAny
   #:MethodCustom
   #:server-method->string
   #:server-method-from-string

   ;; Headers, Request/Response Heads, & Synthetic Responses (`types.lisp`)
   #:HeaderPair
   #:make-header-pair
   #:headers
   #:header-pair-name
   #:header-pair-value
   #:.header-name
   #:.header-value

   #:RequestHead
   #:request-head-id
   #:request-head-route-id
   #:request-head-header-count
   #:request-head-method
   #:request-head-path
   #:request-head-query
   #:request-head-csp-nonce
   #:request-head-locale-tag
   #:request-head-trace-id-hi
   #:request-head-trace-id-lo
   #:.req-id
   #:.req-route-id
   #:.req-header-count
   #:.req-method
   #:.req-path
   #:.req-query
   #:.req-csp-nonce
   #:.req-locale-tag
   #:.req-trace-id-hi
   #:.req-trace-id-lo

   #:RequestSnapshot
   #:request-snapshot-id
   #:request-snapshot-route-id
   #:request-snapshot-method
   #:request-snapshot-path
   #:request-snapshot-query
   #:request-snapshot-csp-nonce
   #:request-snapshot-locale-tag
   #:request-snapshot-trace-id-hi
   #:request-snapshot-trace-id-lo
   #:request-snapshot-headers
   #:request-snapshot-captures
   #:request-snapshot-body
   #:request-snapshot-server-port
   #:request-snapshot-is-websocket
   #:request-snapshot-secure-transport
   #:request-snapshot-remote-addr
   #:request-snapshot-protocol

   #:ResponseHead
   #:response-head
   #:response-head-status
   #:response-head-content-type
   #:response-head-headers
   #:response-head-flags
   #:.resp-status
   #:.resp-content-type
   #:.resp-headers
   #:.resp-flags
   #:+response-flag-none+
   #:+response-flag-stream+
   #:+response-flag-sse+
   #:+response-flag-ws-custom-ping+
   #:+response-flag-streamed-handled+

   #:RouteSpec
   #:route-spec
   #:route-spec-id
   #:route-spec-name
   #:route-spec-pattern
   #:route-spec-method
   #:route-spec-flags
   #:.route-id
   #:.route-name
   #:.route-pattern
   #:.route-method
   #:.route-flags
   #:+route-flag-none+
   #:+route-flag-traverse+
   #:+route-flag-websocket+

   #:PipelinePhase
   #:PhaseBefore
   #:PhasePreconditions
   #:PhaseAfter
   #:PhaseOnExit
   #:pipeline-phase->string
   #:pipeline-phase-from-string
   #:pipeline-phase-code
   #:pipeline-phase-from-code

   #:UrlPartMode
   #:UrlPartSegment
   #:UrlPartQuery
   #:UrlPartFragment
   #:url-part-mode->string
   #:url-part-mode-from-string

   #:PipelineStageSpec
   #:pipeline-stage
   #:pipeline-stage-phase
   #:pipeline-stage-order
   #:pipeline-stage-name
   #:pipeline-stage-key
   #:pipeline-stage-value
   #:.stage-phase
   #:.stage-order
   #:.stage-name
   #:.stage-key
   #:.stage-value

   #:SyntheticResponse
   #:synthetic-response-status
   #:synthetic-response-headers
   #:synthetic-response-body
   #:synthetic-response-body-string
   #:.syn-status
   #:.syn-headers
   #:.syn-body

   ;; Typed Server Errors (`types.lisp`)
   #:ServerError
   #:ServerInvalidArg
   #:ServerInvalidConfig
   #:ServerMemoryUnderbudget
   #:ServerNoSlot
   #:ServerClosed
   #:ServerTimeout
   #:ServerCancelled
   #:ServerNotFound
   #:ServerConflict
   #:ServerIoError
   #:ServerProtocolError
   #:ServerSubsystemDisabled
   #:ServerJsonEncodeError
   #:ServerInternalDefect
   #:ServerUnexpectedStatus
   #:server-error-from-status
   #:server-error-message
   #:server-error->status

   ;; RFC 9110 Content Negotiation (`types.lisp`)
   #:MediaRepresentation
   #:make-media-representation
   #:media-rep
   #:media-representation-type
   #:media-representation-subtype
   #:media-representation-content-type
   #:media-representation-tag
   #:.media-type
   #:.media-subtype
   #:.media-content-type
   #:.media-tag
   #:negotiate-accept

   ;; Server Lifecycle, Routing, Pipeline, Request Inspection, Responses & Streaming (`server.lisp`)
   #:server-register-route
   #:server-reverse-route
   #:server-reverse-route-full
   #:server-join-encoded-path
   #:server-resolve-authority
   #:server-form-param
   #:server-accept-matches
   #:server-parse-set-cookie-pair
   #:server-encode-url-part
   #:server-format-url
   #:server-query-param
   #:server-cookie-get
   #:server-check-same-origin
   #:server-parse-traversal-segments
   #:server-register-pipeline-stage
   ;; Canonical Layer-1 Pipeline stage identifier symbols
   #:etag-preconditions
   #:metrics
   #:server-start-listener
   #:server-inject-synthetic-request
   #:server-read-synthetic-response
   #:request-head
   #:request-snapshot
   #:request-header
   #:request-headers
   #:request-route-param
   #:request-body
   #:respond-bytes
   #:respond-text
   #:respond-html
   #:respond-json
   #:stream-begin
   #:stream-push-chunk
   #:stream-finish
   #:with-response-stream
   #:server-ws-send-text
   #:server-ws-send-bytes
   #:ws-send-ping
   #:ws-send-pong
   #:server-ws-close))
