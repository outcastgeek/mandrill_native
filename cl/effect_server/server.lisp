;;;; cl/effect_server/server.lisp
;;;;
;;;; Reversible routing, Layer-1 pipeline stages, listener startup, zero-port
;;;; synthetic request/response execution, request inspection, linear replies
;;;; (`respond-bytes`/`-text`/`-html`/`-json`), and scoped streaming.

(in-package #:effect-server)

(coalton-toplevel

  ;; Internal marshalling & decoding helpers -----------------------------------

  (declare %headers-to-alist ((List HeaderPair) -> eff:RawVal))
  (define (%headers-to-alist headers)
    (eff:pairs->cl-alist
     (map (fn (pair) (Tuple (.header-name pair) (.header-value pair))) headers)))

  (declare %alist-to-headers (eff:RawVal -> (List HeaderPair)))
  (define (%alist-to-headers alist)
    (let ((mk-hdr HeaderPair))
      (lisp (-> (List HeaderPair)) (alist mk-hdr)
        (cl:mapcar (cl:lambda (p) (coalton:call-coalton-function mk-hdr (cl:car p) (cl:cdr p)))
                   alist))))

  (declare %ensure-simple-octets (eff:RawVal -> eff:Octets))
  (define (%ensure-simple-octets raw)
    (lisp (-> eff:Octets) (raw)
      (cl:cond
        ((cl:null raw) (cl:make-array 0 :element-type '(cl:unsigned-byte 8)))
        ((cl:typep raw '(cl:simple-array (cl:unsigned-byte 8) (cl:*))) raw)
        (cl:t (cl:let ((out (cl:make-array (cl:length raw) :element-type '(cl:unsigned-byte 8))))
                (cl:replace out raw)
                out)))))

  (declare %decode-request-head (eff:RawVal -> RequestHead))
  (define (%decode-request-head info)
    (RequestHead
     (lisp (-> U64) (info) (ffi:http-request-head-info-request-id info))
     (lisp (-> U32) (info) (ffi:http-request-head-info-route-id info))
     (lisp (-> U32) (info) (ffi:http-request-head-info-header-count info))
     (server-method-from-string (lisp (-> String) (info) (ffi:http-request-head-info-method info)))
     (lisp (-> String) (info) (ffi:http-request-head-info-path info))
     (lisp (-> String) (info) (ffi:http-request-head-info-query info))
     (lisp (-> String) (info) (ffi:http-request-head-info-csp-nonce info))
     (lisp (-> String) (info) (ffi:http-request-head-info-locale-tag info))
     (lisp (-> U64) (info) (ffi:http-request-head-info-trace-id-hi info))
     (lisp (-> U64) (info) (ffi:http-request-head-info-trace-id-lo info))))

  (declare %decode-request-snapshot (eff:RawVal -> RequestSnapshot))
  (define (%decode-request-snapshot info)
    (let ((mk-hdr HeaderPair)
          (mk-tup (the (String * String -> (Tuple String String)) Tuple)))
      (RequestSnapshot
       (lisp (-> U64) (info) (ffi:http-request-snapshot-info-request-id info))
       (lisp (-> U32) (info) (ffi:http-request-snapshot-info-route-id info))
       (server-method-from-string (lisp (-> String) (info) (ffi:http-request-snapshot-info-method info)))
       (lisp (-> String) (info) (ffi:http-request-snapshot-info-path info))
       (lisp (-> String) (info) (ffi:http-request-snapshot-info-query info))
       (lisp (-> String) (info) (ffi:http-request-snapshot-info-csp-nonce info))
       (lisp (-> String) (info) (ffi:http-request-snapshot-info-locale-tag info))
       (lisp (-> U64) (info) (ffi:http-request-snapshot-info-trace-id-hi info))
       (lisp (-> U64) (info) (ffi:http-request-snapshot-info-trace-id-lo info))
       (lisp (-> (List HeaderPair)) (info mk-hdr)
         (cl:mapcar (cl:lambda (p) (coalton:call-coalton-function mk-hdr (cl:car p) (cl:cdr p)))
                    (ffi:http-request-snapshot-info-headers info)))
       (lisp (-> (List (Tuple String String))) (info mk-tup)
         (cl:mapcar (cl:lambda (p) (coalton:call-coalton-function mk-tup (cl:car p) (cl:cdr p)))
                    (ffi:http-request-snapshot-info-captures info)))
       (%ensure-simple-octets (lisp (-> eff:RawVal) (info) (ffi:http-request-snapshot-info-body info)))
       (lisp (-> U16) (info) (ffi:http-request-snapshot-info-server-port info))
       (lisp (-> Boolean) (info) (cl:not (cl:null (ffi:http-request-snapshot-info-is-websocket info))))
       (lisp (-> Boolean) (info) (cl:not (cl:null (ffi:http-request-snapshot-info-secure-transport info))))
       (lisp (-> String) (info) (ffi:http-request-snapshot-info-remote-addr info))
       (lisp (-> String) (info) (ffi:http-request-snapshot-info-protocol info)))))

  (define (%not-found->none eff-op)
    (eff:eff-catch-all
     (eff:eff-map Some eff-op)
     (fn (err)
       (match err
         ((ServerNotFound _) (eff:eff-succeed None))
         (_                  (eff:eff-fail err)))))))

;; Reversible route registry, Layer-1 pipeline, & listener harness -------------

(eff:def-ffi-effect server-register-route ((spec RouteSpec) -> Unit)
  :cap eff:HasRuntime :handle eff:runtime-handle
  :err ServerError :err-fn server-error-from-status :ctx "server-register-route" :status t
  :validate ((eff:require (> (.route-id spec) 0) (ServerInvalidArg "server-register-route: route-id must be >= 1"))
             (eff:require-non-empty (.route-name spec) (ServerInvalidArg "server-register-route: route name must not be empty"))
             (eff:require-non-empty (.route-pattern spec) (ServerInvalidArg "server-register-route: route pattern must not be empty")))
  :let-binds ((rid (.route-id spec))
              (name (.route-name spec))
              (pattern (.route-pattern spec))
              (method-str (server-method->string (.route-method spec)))
              (flags (.route-flags spec)))
  :lisp (ffi:server-register-route rt-raw rid name pattern method-str :flags flags))

(eff:def-ffi-effect server-reverse-route ((route-name String) (params (List (Tuple String String))) -> String)
  :cap eff:HasRuntime :handle eff:runtime-handle
  :err ServerError :err-fn server-error-from-status :ctx "server-reverse-route"
  :validate ((eff:require-non-empty route-name (ServerInvalidArg "server-reverse-route: route-name must not be empty")))
  :let-binds ((params-alist (eff:pairs->cl-alist params)))
  :lisp (ffi:server-reverse-route rt-raw route-name :params params-alist))

(eff:def-ffi-effect server-reverse-route-full
    ((route-name String)
     (params (List (Tuple String String)))
     (query (List (Tuple String String)))
     (anchor (Optional String))
     (scheme (Optional String))
     (host (Optional String))
     (port (Optional U16))
     -> String)
  :cap eff:HasRuntime :handle eff:runtime-handle
  :err ServerError :err-fn server-error-from-status :ctx "server-reverse-route-full"
  :validate ((eff:require-non-empty route-name (ServerInvalidArg "server-reverse-route-full: route-name must not be empty")))
  :let-binds ((params-alist (eff:pairs->cl-alist params))
              (query-alist  (eff:pairs->cl-alist query))
              (anchor-str   (eff:opt-or "" anchor))
              (scheme-str   (eff:opt-or "" scheme))
              (host-str     (eff:opt-or "" host))
              (port-u16     (eff:opt-or 0 port)))
  :lisp (ffi:server-reverse-route-full
         rt-raw route-name :params params-alist :query query-alist
         :anchor anchor-str :scheme scheme-str :host host-str :port port-u16))

(coalton-toplevel

  ;; Pure Rust-Backed HTTP/URL/Cookie/Form/Accept Pushdowns --------------------

  (declare %map-ffi-string-result (String * (Result I32 String) -> (Result ServerError String)))
  (define (%map-ffi-string-result ctx res)
    (match res
      ((Ok s)   (Ok s))
      ((Err st) (Err (server-error-from-status st ctx)))))

  (declare server-join-encoded-path
           (String * (List String) * (List (Tuple String String))
            * (Optional String) * (Optional String) * (Optional String) * (Optional U16)
            -> (Result ServerError String)))
  (define (server-join-encoded-path prefix segments query anchor scheme host port)
    "Split `prefix` on '/', percent-encode non-empty `segments`, and assemble a validated RFC 3986 URL in Rust."
    (let ((query-alist (eff:pairs->cl-alist query))
          (anchor-str  (eff:opt-or "" anchor))
          (scheme-str  (eff:opt-or "" scheme))
          (host-str    (eff:opt-or "" host))
          (port-u16    (eff:opt-or 0 port)))
      (%map-ffi-string-result
       "server-join-encoded-path"
       (lisp (-> (Result I32 String)) (prefix segments query-alist anchor-str scheme-str host-str port-u16)
         (rt:ffi-result
          (ffi:server-join-encoded-path
           prefix segments :query query-alist :anchor anchor-str
           :scheme scheme-str :host host-str :port port-u16))))))

  (declare server-resolve-authority
           ((Optional String) * (Optional String) * (Optional String)
            * (Optional String) * (Optional String) * (Optional U16)
            -> (Result ServerError String)))
  (define (server-resolve-authority x-forwarded-host host x-forwarded-proto override-scheme override-host override-port)
    "Resolve and validate an HTTP authority (`scheme://host[:port]`) via Rust `http::uri::Authority`."
    (let ((xfh-str (eff:opt-or "" x-forwarded-host))
          (h-str   (eff:opt-or "" host))
          (xfp-str (eff:opt-or "" x-forwarded-proto))
          (s-str   (eff:opt-or "" override-scheme))
          (oh-str  (eff:opt-or "" override-host))
          (p-u16   (eff:opt-or 0 override-port)))
      (%map-ffi-string-result
       "server-resolve-authority"
       (lisp (-> (Result I32 String)) (xfh-str h-str xfp-str s-str oh-str p-u16)
         (rt:ffi-result
          (ffi:server-resolve-authority
           :x-forwarded-host xfh-str :host h-str :x-forwarded-proto xfp-str
           :scheme s-str :override-host oh-str :port p-u16))))))

  (declare server-form-param (String * eff:Octets * String -> (Optional String)))
  (define (server-form-param content-type body-octets key)
    "Extract decoded form parameter `key` from an `application/x-www-form-urlencoded` body in Rust."
    (match (lisp (-> (Result I32 String)) (content-type body-octets key)
             (rt:ffi-result (ffi:server-form-param content-type body-octets key)))
      ((Ok val) (Some val))
      ((Err _)  None)))

  (declare server-accept-matches (String * String -> Boolean))
  (define (server-accept-matches accept-header media-type)
    "Check whether `media-type` is acceptable under RFC 9110 `accept-header` in Rust."
    (lisp (-> Boolean) (accept-header media-type)
      (cl:multiple-value-bind (st matched-p)
          (ffi:server-accept-matches accept-header media-type)
        (cl:and (cl:= st ffi:+mandrill-status-ok+) (cl:not (cl:null matched-p))))))

  (declare server-parse-set-cookie-pair (String -> (Result ServerError String)))
  (define (server-parse-set-cookie-pair set-cookie-header)
    "Parse an RFC 6265 `Set-Cookie` header via Rust `cookie::Cookie::parse` into `\"name=value\"`."
    (%map-ffi-string-result
     "server-parse-set-cookie-pair"
     (lisp (-> (Result I32 String)) (set-cookie-header)
       (rt:ffi-result (ffi:server-parse-set-cookie-pair set-cookie-header)))))

  (declare server-encode-url-part (UrlPartMode * String -> (Result ServerError String)))
  (define (server-encode-url-part mode input)
    "RFC 3986 percent-encode `input` in Rust (`UrlPartSegment`, `UrlPartQuery`, or `UrlPartFragment`)."
    (let ((mode-kw (match mode
                     ((UrlPartSegment)  (lisp (-> eff:RawVal) () :segment))
                     ((UrlPartQuery)    (lisp (-> eff:RawVal) () :query))
                     ((UrlPartFragment) (lisp (-> eff:RawVal) () :fragment)))))
      (%map-ffi-string-result
       "server-encode-url-part"
       (lisp (-> (Result I32 String)) (mode-kw input)
         (rt:ffi-result (ffi:server-encode-url-part mode-kw input))))))

  (declare server-format-url
           (String * (List (Tuple String String)) * (Optional String)
            * (Optional String) * (Optional String) * (Optional U16)
            -> (Result ServerError String)))
  (define (server-format-url base-path query anchor scheme host port)
    "Assemble a validated RFC 3986 URL (`scheme://host[:port] + base-path + ?query + #anchor`) in Rust."
    (let ((query-alist (eff:pairs->cl-alist query))
          (anchor-str  (eff:opt-or "" anchor))
          (scheme-str  (eff:opt-or "" scheme))
          (host-str    (eff:opt-or "" host))
          (port-raw    (match port
                         ((Some p) (lisp (-> eff:RawVal) (p) p))
                         ((None)   (lisp (-> eff:RawVal) () cl:nil)))))
      (%map-ffi-string-result
       "server-format-url"
       (lisp (-> (Result I32 String)) (base-path query-alist anchor-str scheme-str host-str port-raw)
         (rt:ffi-result
          (ffi:server-format-url
           base-path :query query-alist :anchor anchor-str
           :scheme scheme-str :host host-str :port port-raw))))))

  (declare server-query-param (String * String -> (Optional String)))
  (define (server-query-param raw-query key)
    "Look up decoded parameter `key` in RFC 3986 / form-urlencoded `raw-query` in Rust."
    (match (lisp (-> (Result I32 String)) (raw-query key)
             (rt:ffi-result (ffi:server-query-param raw-query key)))
      ((Ok val) (Some val))
      ((Err _)  None)))

  (declare server-cookie-get (String * String -> (Optional String)))
  (define (server-cookie-get cookie-header target-name)
    "Extract RFC 6265 cookie `target-name` from `cookie-header` in Rust."
    (match (lisp (-> (Result I32 String)) (cookie-header target-name)
             (rt:ffi-result (ffi:server-cookie-get cookie-header target-name)))
      ((Ok val) (Some val))
      ((Err _)  None)))

  (declare server-check-same-origin (String * String -> Boolean))
  (define (server-check-same-origin host-header origin-or-referer)
    "Validate CSRF same-origin per RFC 3986 authority rules in Rust."
    (lisp (-> Boolean) (host-header origin-or-referer)
      (cl:= (ffi:server-check-same-origin host-header origin-or-referer)
            ffi:+mandrill-status-ok+)))

  (declare server-parse-traversal-segments (String -> (Result ServerError (List String))))
  (define (server-parse-traversal-segments path)
    "Split and strictly RFC 3986 percent-decode `path` in Rust into a list of UTF-8 segment strings."
    (match (lisp (-> (Result I32 (List String))) (path)
             (rt:ffi-result (ffi:server-parse-traversal-segments path)))
      ((Ok segs) (Ok segs))
      ((Err st)  (Err (server-error-from-status st "server-parse-traversal-segments"))))))

(eff:def-ffi-effect server-register-pipeline-stage ((spec PipelineStageSpec) -> Unit)
  :cap eff:HasRuntime :handle eff:runtime-handle
  :err ServerError :err-fn server-error-from-status :ctx "server-register-pipeline-stage" :status t
  :validate ((eff:require-non-empty (.stage-name spec) (ServerInvalidArg "server-register-pipeline-stage: stage-name must not be empty")))
  :let-binds ((phase-code (pipeline-phase-code (.stage-phase spec)))
              (order (.stage-order spec))
              (name (.stage-name spec))
              (key (.stage-key spec))
              (val (.stage-value spec)))
  :lisp (ffi:server-register-pipeline-stage rt-raw phase-code order name :key key :value val))

(eff:def-ffi-effect server-start-listener ((bind-addr String) -> U16)
  :cap eff:HasRuntime :handle eff:runtime-handle
  :err ServerError :err-fn server-error-from-status :ctx "server-start-listener"
  :validate ((eff:require-non-empty bind-addr (ServerInvalidArg "server-start-listener: bind-addr must not be empty")))
  :lisp (ffi:server-start-listener rt-raw bind-addr))

(eff:def-ffi-effect server-inject-synthetic-request
    ((method ServerMethod) (path String) (query String) (headers (List HeaderPair)) (body eff:Octets) -> U64)
  :cap eff:HasRuntime :handle eff:runtime-handle
  :err ServerError :err-fn server-error-from-status :ctx "server-inject-synthetic-request"
  :validate ((eff:require-non-empty path (ServerInvalidArg "server-inject-synthetic-request: path must not be empty")))
  :let-binds ((method-str (server-method->string method))
              (hdrs-alist (%headers-to-alist headers)))
  :lisp (ffi:server-inject-synthetic-request rt-raw method-str path :query query :headers hdrs-alist :body body))

(coalton-toplevel

  (declare server-read-synthetic-response (eff:HasRuntime :r => U64 -> (eff:Effect :r ServerError SyntheticResponse)))
  (define (server-read-synthetic-response request-id)
    "Read a settled synthetic HTTP response via binary-packed `ffi:server-read-synthetic-response-packed` with automatic two-phase buffer sizing."
    (let ((mk (fn (code hdr-alist body)
                (SyntheticResponse code
                                   (%alist-to-headers hdr-alist)
                                   (%ensure-simple-octets body)))))
      (do
        (rt <- (eff:asks-rt eff:runtime-handle))
        (eff:from-ffi-rt server-error-from-status rt "server-read-synthetic-response"
          (fn () (lisp (-> (Result I32 SyntheticResponse))
                       (rt request-id mk)
                   (cl:multiple-value-bind (st code hdr-alist body)
                       (ffi:server-read-synthetic-response-packed
                        rt request-id :body-as-string cl:nil)
                     (cl:if (cl:zerop st)
                            (rt:make-result-ok (coalton:call-coalton-function mk code hdr-alist body))
                            (rt:make-result-err st)))))))))

  ;; Active inbound request inspection -----------------------------------------

  (declare request-head (eff:HasRuntime :r => U64 -> (eff:Effect :r ServerError RequestHead)))
  (define (request-head request-id)
    (do
      (rt <- (eff:asks-rt eff:runtime-handle))
      (eff:eff-map %decode-request-head
                   (eff:from-ffi-rt server-error-from-status rt "request-head"
                     (fn () (lisp (-> (Result I32 eff:RawVal)) (rt request-id)
                              (rt:ffi-result (ffi:http-request-head rt request-id))))))))

  (declare request-snapshot (eff:HasRuntime :r => U64 -> (eff:Effect :r ServerError RequestSnapshot)))
  (define (request-snapshot request-id)
    "Fetch head, headers, all route captures (including `*traverse`), and body in ONE Rust FFI call."
    (do
      (rt <- (eff:asks-rt eff:runtime-handle))
      (eff:eff-map %decode-request-snapshot
                   (eff:from-ffi-rt server-error-from-status rt "request-snapshot"
                     (fn () (lisp (-> (Result I32 eff:RawVal)) (rt request-id)
                              (rt:ffi-result (ffi:http-request-snapshot rt request-id))))))))

  (declare request-header (eff:HasRuntime :r => U64 * U32 -> (eff:Effect :r ServerError (Optional HeaderPair))))
  (define (request-header request-id index)
    (let ((mk HeaderPair))
      (%not-found->none
       (do
         (rt <- (eff:asks-rt eff:runtime-handle))
         (eff:from-ffi-rt server-error-from-status rt "request-header"
           (fn () (lisp (-> (Result I32 HeaderPair)) (rt request-id index mk)
                    (cl:multiple-value-bind (st name val)
                        (ffi:http-request-header rt request-id index :as-octets cl:nil)
                      (cl:if (cl:zerop st)
                             (rt:make-result-ok (coalton:call-coalton-function mk name val))
                             (rt:make-result-err st))))))))))

  (define (%collect-headers-loop request-id idx count acc)
    (if (>= idx count)
        (eff:eff-succeed (reverse acc))
        (do
          (opt <- (request-header request-id idx))
          (match opt
            ((None)      (eff:eff-succeed (reverse acc)))
            ((Some pair) (%collect-headers-loop request-id (+ idx 1) count (Cons pair acc)))))))

  (declare request-headers (eff:HasRuntime :r => U64 -> (eff:Effect :r ServerError (List HeaderPair))))
  (define (request-headers request-id)
    (do
      (head <- (request-head request-id))
      (%collect-headers-loop request-id 0 (.req-header-count head) Nil)))

  (declare request-route-param (eff:HasRuntime :r => U64 * String -> (eff:Effect :r ServerError (Optional String))))
  (define (request-route-param request-id key)
    (do
      (eff:require-non-empty key (ServerInvalidArg "request-route-param: key must not be empty"))
      (%not-found->none
       (do
         (rt <- (eff:asks-rt eff:runtime-handle))
         (eff:from-ffi-rt server-error-from-status rt "request-route-param"
           (fn () (lisp (-> (Result I32 String)) (rt request-id key)
                    (rt:ffi-result (ffi:http-request-route-param rt request-id key)))))))))

  (declare request-body (eff:HasRuntime :r => U64 -> (eff:Effect :r ServerError eff:Octets)))
  (define (request-body request-id)
    (do
      (rt <- (eff:asks-rt eff:runtime-handle))
      (eff:eff-map %ensure-simple-octets
                   (eff:from-ffi-rt server-error-from-status rt "request-body"
                     (fn () (lisp (-> (Result I32 eff:RawVal)) (rt request-id)
                              (rt:ffi-result (ffi:http-request-body rt request-id :as-string cl:nil)))))))))

;; Linear finite HTTP responses ------------------------------------------------

(eff:def-ffi-effect respond-bytes ((request-id U64) (head ResponseHead) (body eff:Octets) -> Unit)
  :cap eff:HasRuntime :handle eff:runtime-handle
  :err ServerError :err-fn server-error-from-status :ctx "respond-bytes" :status t
  :let-binds ((status (.resp-status head))
              (ctype (.resp-content-type head))
              (hdrs-alist (%headers-to-alist (.resp-headers head)))
              (flags (.resp-flags head)))
  :lisp (ffi:http-respond-bytes rt-raw request-id status body :headers hdrs-alist :content-type ctype :flags flags))

(coalton-toplevel

  (declare respond-text (eff:HasRuntime :r => U64 * U16 * (List HeaderPair) * String -> (eff:Effect :r ServerError Unit)))
  (define (respond-text request-id status headers text)
    (respond-bytes request-id
                   (ResponseHead status "text/plain; charset=utf-8" headers +response-flag-none+)
                   (eff:octets-from-string text)))

  (declare respond-html (eff:HasRuntime :r => U64 * U16 * (List HeaderPair) * String -> (eff:Effect :r ServerError Unit)))
  (define (respond-html request-id status headers html-body)
    (respond-bytes request-id
                   (ResponseHead status "text/html; charset=utf-8" headers +response-flag-none+)
                   (eff:octets-from-string html-body)))

  (define (%map-json-runtime-error err)
    (match err
      ((eff:RtMemoryUnderbudget msg) (ServerMemoryUnderbudget msg))
      ((eff:RtInvalidArg msg)        (ServerInvalidArg msg))
      ((eff:RtSubsystemDisabled msg) (ServerSubsystemDisabled msg))
      (_                             (ServerJsonEncodeError (eff:runtime-error-message err)))))

  (declare respond-json ((eff:HasRuntime :r) (eff:JsonEncode :a) => U64 * U16 * (List HeaderPair) * UFix * :a -> (eff:Effect :r ServerError Unit)))
  (define (respond-json request-id status headers max-json-bytes payload)
    "Serialize `payload` via Rust's regional `JsonWriter` (`max-json-bytes == 0` derives exact per-slot cap from `R`) and send JSON response."
    (do
      (encoded <- (eff:eff-map-error %map-json-runtime-error (eff:json-encode-string max-json-bytes payload)))
      (respond-bytes request-id
                     (ResponseHead status "application/json; charset=utf-8" headers +response-flag-none+)
                     (eff:octets-from-string encoded)))))

;; Chunked streaming & SSE responses -------------------------------------------

(eff:def-ffi-effect stream-begin ((request-id U64) (head ResponseHead) -> Unit)
  :cap eff:HasRuntime :handle eff:runtime-handle
  :err ServerError :err-fn server-error-from-status :ctx "stream-begin" :status t
  :let-binds ((status (.resp-status head))
              (ctype (.resp-content-type head))
              (hdrs-alist (%headers-to-alist (.resp-headers head)))
              (raw-flags (.resp-flags head)))
  :lisp (ffi:http-stream-begin
         rt-raw request-id status :headers hdrs-alist :content-type ctype
         :flags (cl:logior raw-flags ffi:+mandrill-response-flag-stream+)))

(eff:def-ffi-effect stream-push-chunk ((request-id U64) (chunk eff:Octets) -> Unit)
  :cap eff:HasRuntime :handle eff:runtime-handle
  :err ServerError :err-fn server-error-from-status :ctx "stream-push-chunk" :status t
  :lisp (ffi:http-stream-push-chunk rt-raw request-id chunk))

(eff:def-ffi-effect stream-finish ((request-id U64) -> Unit)
  :cap eff:HasRuntime :handle eff:runtime-handle
  :err ServerError :err-fn server-error-from-status :ctx "stream-finish" :status t
  :lisp (ffi:http-stream-finish rt-raw request-id))

(coalton-toplevel

  (declare with-response-stream (eff:HasRuntime :r => U64 * ResponseHead * ((eff:Octets -> (eff:Effect :r ServerError Unit)) -> (eff:Effect :r ServerError :a)) -> (eff:Effect :r ServerError :a)))
  (define (with-response-stream request-id head use-fn)
    (eff:eff-bracket
     (do
       (stream-begin request-id head)
       (eff:ref-make False))
     (fn (done-ref _)
       (do
         (already-done? <- (eff:ref-modify done-ref (fn (d) (Tuple d True))))
         (if already-done? (eff:eff-unit) (eff:eff-ignore (stream-finish request-id)))))
     (fn (done-ref)
       (do
         (result <- (use-fn (fn (chunk) (stream-push-chunk request-id chunk))))
         (eff:eff-uninterruptible
          (do
            (eff:ref-set done-ref True)
            (stream-finish request-id)
            (eff:eff-succeed result))))))))

;; Full-duplex RFC 6455 WebSocket outbound frames ------------------------------

(eff:def-ffi-effect server-ws-send-text ((conn-id U64) (text String) -> Unit)
  :cap eff:HasRuntime :handle eff:runtime-handle
  :err ServerError :err-fn server-error-from-status :ctx "server-ws-send-text" :status t
  :lisp (ffi:ws-send-text rt-raw conn-id text))

(eff:def-ffi-effect server-ws-send-bytes ((conn-id U64) (data eff:Octets) -> Unit)
  :cap eff:HasRuntime :handle eff:runtime-handle
  :err ServerError :err-fn server-error-from-status :ctx "server-ws-send-bytes" :status t
  :lisp (ffi:ws-send-bytes rt-raw conn-id data))

(eff:def-ffi-effect ws-send-ping ((conn-id U64) (data eff:Octets) -> Unit)
  :cap eff:HasRuntime :handle eff:runtime-handle
  :err ServerError :err-fn server-error-from-status :ctx "ws-send-ping" :status t
  :lisp (ffi:ws-send-ping rt-raw conn-id data))

(eff:def-ffi-effect ws-send-pong ((conn-id U64) (data eff:Octets) -> Unit)
  :cap eff:HasRuntime :handle eff:runtime-handle
  :err ServerError :err-fn server-error-from-status :ctx "ws-send-pong" :status t
  :lisp (ffi:ws-send-pong rt-raw conn-id data))

(eff:def-ffi-effect server-ws-close ((conn-id U64) (close-code U16) (reason String) -> Unit)
  :cap eff:HasRuntime :handle eff:runtime-handle
  :err ServerError :err-fn server-error-from-status :ctx "server-ws-close" :status t
  :lisp (ffi:ws-close rt-raw conn-id close-code reason))
