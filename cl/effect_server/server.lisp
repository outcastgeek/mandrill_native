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

;; Phase R11 / Domain 18 ADTs, ACL2 Kernel Validation, & Coalton APIs --------

(coalton-toplevel

  (derive Eq)
  (define-type HttpProtocolMode
    ProtoHttp1
    ProtoHttp2
    ProtoHttp1And2)

  (declare http-protocol-mode-code (HttpProtocolMode -> U32))
  (define (http-protocol-mode-code mode)
    (match mode
      ((ProtoHttp1)     (lisp (-> U32) () ffi:+mandrill-http-proto-http1+))
      ((ProtoHttp2)     (lisp (-> U32) () ffi:+mandrill-http-proto-http2+))
      ((ProtoHttp1And2) (lisp (-> U32) () ffi:+mandrill-http-proto-http1-and-2+))))

  (declare http-protocol-mode-from-code (U32 -> (Optional HttpProtocolMode)))
  (define (http-protocol-mode-from-code code)
    (cond
      ((== code 0) (Some ProtoHttp1))
      ((== code 1) (Some ProtoHttp2))
      ((== code 2) (Some ProtoHttp1And2))
      (True        None)))

  (derive Eq)
  (define-type ValidatorDecision
    ValidatorProceed
    ValidatorNotModified
    ValidatorPreconditionFailed)

  (derive Eq)
  (define-type RepresentationSelection
    (RepresentationMatched UFix Boolean String String)
    RepresentationNotAcceptable)

  (derive Eq)
  (define-type ByteRangeResolution
    (ByteRangeFull U64 U64)
    (ByteRangePartial U64 U64 String)
    (ByteRangeUnsatisfiable String))

  (derive Eq)
  (define-type ReplyCookieSameSite
    ReplyCookieSameSiteLax
    ReplyCookieSameSiteStrict
    ReplyCookieSameSiteNone)

  (derive Eq)
  (define-type ReplyCookie
    (%ReplyCookie String)))

(eff:def-record ServerConfig (:prefix srv-cfg :builder server-config)
  (:srv-cfg-protocols                     HttpProtocolMode :accessor server-config-protocols                     :arg :protocols                     :default effect-server:ProtoHttp1And2)
  (:srv-cfg-has-http1-limits              :bool            :accessor server-config-has-http1-limits              :arg :has-http1-limits              :default coalton:False)
  (:srv-cfg-http1-max-headers             :u64             :accessor server-config-http1-max-headers             :arg :http1-max-headers             :default 0)
  (:srv-cfg-http1-read-buffer-bytes       :u64             :accessor server-config-http1-read-buffer-bytes       :arg :http1-read-buffer-bytes       :default 0)
  (:srv-cfg-has-http1-header-timeout      :bool            :accessor server-config-has-http1-header-timeout      :arg :has-http1-header-timeout      :default coalton:False)
  (:srv-cfg-http1-header-timeout-ms       :u64             :accessor server-config-http1-header-timeout-ms       :arg :http1-header-timeout-ms       :default 0)
  (:srv-cfg-has-http2-limits              :bool            :accessor server-config-has-http2-limits              :arg :has-http2-limits              :default coalton:False)
  (:srv-cfg-http2-max-header-list-bytes   :u32             :accessor server-config-http2-max-header-list-bytes   :arg :http2-max-header-list-bytes   :default 0)
  (:srv-cfg-http2-max-frame-bytes         :u32             :accessor server-config-http2-max-frame-bytes         :arg :http2-max-frame-bytes         :default 0)
  (:srv-cfg-http2-stream-window-bytes     :u32             :accessor server-config-http2-stream-window-bytes     :arg :http2-stream-window-bytes     :default 0)
  (:srv-cfg-http2-connection-window-bytes :u32             :accessor server-config-http2-connection-window-bytes :arg :http2-connection-window-bytes :default 0)
  (:srv-cfg-http2-max-send-buffer-bytes   :u64             :accessor server-config-http2-max-send-buffer-bytes   :arg :http2-max-send-buffer-bytes   :default 0)
  (:srv-cfg-has-http2-reset-limits        :bool            :accessor server-config-has-http2-reset-limits        :arg :has-http2-reset-limits        :default coalton:False)
  (:srv-cfg-http2-pending-accept-resets   :u64             :accessor server-config-http2-pending-accept-resets   :arg :http2-pending-accept-resets   :default 0)
  (:srv-cfg-http2-local-error-resets      :u64             :accessor server-config-http2-local-error-resets      :arg :http2-local-error-resets      :default 0)
  (:srv-cfg-has-first-head-timeout        :bool            :accessor server-config-has-first-head-timeout        :arg :has-first-head-timeout        :default coalton:False)
  (:srv-cfg-first-head-timeout-ms         :u64             :accessor server-config-first-head-timeout-ms         :arg :first-head-timeout-ms         :default 0)
  (:srv-cfg-has-idle-timeout              :bool            :accessor server-config-has-idle-timeout              :arg :has-idle-timeout              :default coalton:False)
  (:srv-cfg-idle-timeout-ms               :u64             :accessor server-config-idle-timeout-ms               :arg :idle-timeout-ms               :default 0)
  (:srv-cfg-body-frames                   :u64             :accessor server-config-body-frames                   :arg :body-frames                   :default 64)
  (:srv-cfg-body-chunk-bytes              :u64             :accessor server-config-body-chunk-bytes              :arg :body-chunk-bytes              :default (effect:bytes 64 kb))
  (:srv-cfg-drain-timeout-ms              :u64             :accessor server-config-drain-timeout-ms              :arg :drain-timeout-ms              :default (effect:ms 2 s))
  (:srv-cfg-has-response-limits           :bool            :accessor server-config-has-response-limits           :arg :has-response-limits           :default coalton:False)
  (:srv-cfg-resp-head-fields              :u64             :accessor server-config-resp-head-fields              :arg :resp-head-fields              :default 0)
  (:srv-cfg-resp-head-bytes               :u64             :accessor server-config-resp-head-bytes               :arg :resp-head-bytes               :default 0)
  (:srv-cfg-resp-data-frame-bytes         :u64             :accessor server-config-resp-data-frame-bytes         :arg :resp-data-frame-bytes         :default 0)
  (:srv-cfg-resp-trailer-fields           :u64             :accessor server-config-resp-trailer-fields           :arg :resp-trailer-fields           :default 0)
  (:srv-cfg-resp-trailer-bytes            :u64             :accessor server-config-resp-trailer-bytes            :arg :resp-trailer-bytes            :default 0)
  (:srv-cfg-has-overload-reply            :bool            :accessor server-config-has-overload-reply            :arg :has-overload-reply            :default coalton:False)
  (:srv-cfg-overload-status               :u16             :accessor server-config-overload-status               :arg :overload-status               :default 503)
  (:srv-cfg-overload-body-preset          :u32             :accessor server-config-overload-body-preset          :arg :overload-body-preset          :default 0)
  (:srv-cfg-has-host-capacity             :bool            :accessor server-config-has-host-capacity             :arg :has-host-capacity             :default coalton:False)
  (:srv-cfg-max-connections               :u64             :accessor server-config-max-connections               :arg :max-connections               :default 0)
  (:srv-cfg-requests-per-connection       :u64             :accessor server-config-requests-per-connection       :arg :requests-per-connection       :default 0)
  (:srv-cfg-children-per-connection       :u64             :accessor server-config-children-per-connection       :arg :children-per-connection       :default 0)
  (:srv-cfg-terminal-origins              :u64             :accessor server-config-terminal-origins              :arg :terminal-origins              :default 0)
  (:srv-cfg-has-request-queue             :bool            :accessor server-config-has-request-queue             :arg :has-request-queue             :default coalton:False)
  (:srv-cfg-queue-capacity                :u64             :accessor server-config-queue-capacity                :arg :queue-capacity                :default 0)
  (:srv-cfg-queue-waiters                 :u64             :accessor server-config-queue-waiters                 :arg :queue-waiters                 :default 0)
  (:srv-cfg-queue-wait-ms                 :u64             :accessor server-config-queue-wait-ms                 :arg :queue-wait-ms                 :default 0)
  (:srv-cfg-enable-body-channels          :bool            :accessor server-config-enable-body-channels          :arg :enable-body-channels          :default coalton:False)
  (:srv-cfg-enable-native-bytes-pool      :bool            :accessor server-config-enable-native-bytes-pool      :arg :enable-native-bytes-pool      :default coalton:False)
  (:srv-cfg-enable-json-writer-pool       :bool            :accessor server-config-enable-json-writer-pool       :arg :enable-json-writer-pool       :default coalton:False))

(eff:def-record WsOptions (:prefix ws-opt :builder ws-options)
  (:ws-opt-read-buffer-bytes      :u64            :accessor ws-options-read-buffer-bytes      :arg :read-buffer-bytes      :default (effect:bytes 64 kb))
  (:ws-opt-write-buffer-bytes     :u64            :accessor ws-options-write-buffer-bytes     :arg :write-buffer-bytes     :default (effect:bytes 64 kb))
  (:ws-opt-max-write-buffer-bytes :u64            :accessor ws-options-max-write-buffer-bytes :arg :max-write-buffer-bytes :default (effect:bytes 256 kb))
  (:ws-opt-max-frame-bytes        :u64            :accessor ws-options-max-frame-bytes        :arg :max-frame-bytes        :default (effect:bytes 64 kb))
  (:ws-opt-max-message-bytes      :u64            :accessor ws-options-max-message-bytes      :arg :max-message-bytes      :default (effect:bytes 64 kb))
  (:ws-opt-receive-buffer-bytes   :u64            :accessor ws-options-receive-buffer-bytes   :arg :receive-buffer-bytes   :default (effect:bytes 64 kb))
  (:ws-opt-close-timeout-ms       :u64            :accessor ws-options-close-timeout-ms       :arg :close-timeout-ms       :default (effect:ms 2 s))
  (:ws-opt-accept-unmasked-frames :bool           :accessor ws-options-accept-unmasked-frames :arg :accept-unmasked-frames :default coalton:False)
  (:ws-opt-protocols              (:list :string) :accessor ws-options-protocols              :arg :protocols              :default coalton:Nil))

(eff:def-record MultipartPolicy (:prefix mp-pol :builder multipart-policy)
  (:mp-pol-body-bytes   :u64 :accessor multipart-policy-body-bytes   :arg :body-bytes   :default (effect:bytes 10 mb))
  (:mp-pol-part-bytes   :u64 :accessor multipart-policy-part-bytes   :arg :part-bytes   :default (effect:bytes 5 mb))
  (:mp-pol-header-bytes :u64 :accessor multipart-policy-header-bytes :arg :header-bytes :default (effect:bytes 8 kb))
  (:mp-pol-max-headers  :u64 :accessor multipart-policy-max-headers  :arg :max-headers  :default 32)
  (:mp-pol-parts        :u64 :accessor multipart-policy-parts        :arg :parts        :default 32)
  (:mp-pol-field-bytes  :u64 :accessor multipart-policy-field-bytes  :arg :field-bytes  :default (effect:bytes 64 kb))
  (:mp-pol-memory-bytes :u64 :accessor multipart-policy-memory-bytes :arg :memory-bytes :default (effect:bytes 1 mb)))

(eff:def-record SsePolicy (:prefix sse-pol :builder sse-policy)
  (:sse-pol-frame-bytes  :u64 :accessor sse-policy-frame-bytes  :arg :frame-bytes  :default (effect:bytes 64 kb))
  (:sse-pol-cursor-bytes :u64 :accessor sse-policy-cursor-bytes :arg :cursor-bytes :default (effect:bytes 256 b)))

(eff:def-record ValidatorOutcome (:prefix val-out)
  (:val-out-decision ValidatorDecision :accessor validator-outcome-decision)
  (:val-out-status   :u16              :accessor validator-outcome-status)
  (:val-out-headers  :string           :accessor validator-outcome-headers))

(eff:def-record ServerMultipartPart (:prefix mp-part)
  (:mp-part-name         :string :accessor multipart-part-name)
  (:mp-part-filename     :string :accessor multipart-part-filename)
  (:mp-part-content-type :string :accessor multipart-part-content-type)
  (:mp-part-data         :octets :accessor multipart-part-data))

;; Pure RFC 6265 / 6265bis fail-closed cookie validation helpers ---------------

(cl:defun %reply-cookie-ascii-alnum-p (ch)
  (cl:or (cl:char<= #\0 ch #\9)
         (cl:char<= #\A ch #\Z)
         (cl:char<= #\a ch #\z)))

(cl:defun %reply-cookie-token-valid-p (s)
  (cl:and (cl:stringp s)
          (cl:plusp (cl:length s))
          (cl:every (cl:lambda (ch)
                      (cl:or (%reply-cookie-ascii-alnum-p ch)
                             (cl:not (cl:null (cl:find ch "!#$%&'*+-.^_`|~")))))
                    s)))

(cl:defun %reply-cookie-octet-p (ch)
  (cl:and (cl:char<= #\! ch #\~)
          (cl:not (cl:member ch '(#\" #\, #\; #\\) :test #'cl:char=))))

(cl:defun %reply-cookie-value-valid-p (s)
  (cl:and (cl:stringp s)
          (cl:let ((len (cl:length s)))
            (cl:cond
              ((cl:zerop len) cl:t)
              ((cl:and (cl:>= len 2)
                       (cl:char= (cl:char s 0) #\")
                       (cl:char= (cl:char s (cl:1- len)) #\"))
               (cl:every #'%reply-cookie-octet-p (cl:subseq s 1 (cl:1- len))))
              (cl:t
               (cl:every #'%reply-cookie-octet-p s))))))

(cl:defun %reply-cookie-av-value-valid-p (s)
  (cl:and (cl:stringp s)
          (cl:every (cl:lambda (ch)
                      (cl:and (cl:char<= #\Space ch #\~)
                              (cl:char/= ch #\;)))
                    s)))

(cl:defun %reply-cookie-domain-valid-p (s)
  (cl:and (cl:stringp s)
          (cl:plusp (cl:length s))
          (cl:every (cl:lambda (ch)
                      (cl:and (cl:char<= #\! ch #\~)
                              (cl:char/= ch #\;)))
                    s)))

(cl:defun %reply-cookie-digits-p (s start)
  (cl:and (cl:< start (cl:length s))
          (cl:loop :for i :from start :below (cl:length s)
                   :always (cl:char<= #\0 (cl:char s i) #\9))))

(cl:defun %reply-cookie-max-age-valid-p (val)
  (cl:and (cl:stringp val)
          (cl:plusp (cl:length val))
          (cl:if (cl:char= (cl:char val 0) #\-)
                 (%reply-cookie-digits-p val 1)
                 (%reply-cookie-digits-p val 0))))

(cl:defun %reply-cookie-starts-with-p (s prefix)
  (cl:and (cl:>= (cl:length s) (cl:length prefix))
          (cl:string= s prefix :end1 (cl:length prefix))))

(cl:defun %reply-cookie-split-semicolons (s)
  (cl:loop :with len := (cl:length s)
           :for start := 0 :then (cl:1+ pos)
           :for pos := (cl:position #\; s :start start)
           :collect (cl:subseq s start (cl:or pos len))
           :while pos))

(cl:defun %reply-cookie-validate-fields (name value path domain secure same-site)
  (cl:cond
    ((cl:not (%reply-cookie-token-valid-p name))
     "reply-cookie: invalid RFC 6265 cookie name token")
    ((cl:not (%reply-cookie-value-valid-p value))
     "reply-cookie: invalid RFC 6265 cookie value")
    ((cl:not (%reply-cookie-av-value-valid-p path))
     "reply-cookie: invalid Path attribute")
    ((cl:and domain (cl:not (%reply-cookie-domain-valid-p domain)))
     "reply-cookie: invalid Domain attribute")
    ((cl:and same-site
             (cl:not (cl:or (cl:string-equal same-site "Lax")
                            (cl:string-equal same-site "Strict")
                            (cl:string-equal same-site "None"))))
     "reply-cookie: invalid SameSite attribute")
    ((cl:and same-site (cl:string-equal same-site "None") (cl:not secure))
     "reply-cookie: SameSite=None requires Secure")
    ((cl:and (%reply-cookie-starts-with-p name "__Secure-") (cl:not secure))
     "reply-cookie: __Secure- cookie requires Secure")
    ((cl:and (%reply-cookie-starts-with-p name "__Host-")
             (cl:or (cl:not secure) domain (cl:not (cl:string= path "/"))))
     "reply-cookie: __Host- cookie requires Secure, Path=/, and no Domain")
    (cl:t cl:nil)))

(cl:defun %reply-cookie-validate-raw (raw)
  (cl:let* ((ws '(#\Space #\Tab))
            (parts (%reply-cookie-split-semicolons raw))
            (first-part (cl:first parts))
            (eq-pos (cl:position #\= first-part)))
    (cl:cond
      ((cl:null eq-pos)
       "reply-cookie: Set-Cookie missing '='")
      (cl:t
       (cl:let ((name (cl:string-trim ws (cl:subseq first-part 0 eq-pos)))
                (val  (cl:string-trim ws (cl:subseq first-part (cl:1+ eq-pos))))
                (has-secure cl:nil)
                (has-domain cl:nil)
                (has-root-path cl:nil)
                (samesite-none cl:nil))
         (cl:cond
           ((cl:not (%reply-cookie-token-valid-p name))
            "reply-cookie: invalid RFC 6265 cookie name token")
           ((cl:not (%reply-cookie-value-valid-p val))
            "reply-cookie: invalid RFC 6265 cookie value")
           (cl:t
            (cl:dolist (raw-attr (cl:rest parts))
              (cl:let* ((attr (cl:string-trim ws raw-attr))
                        (apos (cl:position #\= attr)))
                (cl:when (cl:zerop (cl:length attr))
                  (cl:return-from %reply-cookie-validate-raw "reply-cookie: empty Set-Cookie attribute"))
                (cl:if (cl:null apos)
                       (cl:cond
                         ((cl:string-equal attr "Secure") (cl:setf has-secure cl:t))
                         ((cl:or (cl:string-equal attr "HttpOnly")
                                 (cl:string-equal attr "Partitioned")))
                         (cl:t
                          (cl:return-from %reply-cookie-validate-raw "reply-cookie: unknown Set-Cookie flag attribute")))
                       (cl:let ((aname (cl:string-trim ws (cl:subseq attr 0 apos)))
                                (aval  (cl:string-trim ws (cl:subseq attr (cl:1+ apos)))))
                         (cl:cond
                           ((cl:string-equal aname "Path")
                            (cl:unless (cl:and (cl:plusp (cl:length aval))
                                               (%reply-cookie-av-value-valid-p aval))
                              (cl:return-from %reply-cookie-validate-raw "reply-cookie: invalid Path attribute"))
                            (cl:setf has-root-path (cl:string= aval "/")))
                           ((cl:string-equal aname "Domain")
                            (cl:unless (%reply-cookie-domain-valid-p aval)
                              (cl:return-from %reply-cookie-validate-raw "reply-cookie: invalid Domain attribute"))
                            (cl:setf has-domain cl:t))
                           ((cl:string-equal aname "Max-Age")
                            (cl:unless (%reply-cookie-max-age-valid-p aval)
                              (cl:return-from %reply-cookie-validate-raw "reply-cookie: invalid Max-Age attribute")))
                           ((cl:string-equal aname "Expires")
                            (cl:unless (cl:and (cl:plusp (cl:length aval))
                                               (%reply-cookie-av-value-valid-p aval))
                              (cl:return-from %reply-cookie-validate-raw "reply-cookie: invalid Expires attribute")))
                           ((cl:string-equal aname "SameSite")
                            (cl:cond
                              ((cl:string-equal aval "None") (cl:setf samesite-none cl:t))
                              ((cl:or (cl:string-equal aval "Lax") (cl:string-equal aval "Strict")))
                              (cl:t
                               (cl:return-from %reply-cookie-validate-raw "reply-cookie: invalid SameSite attribute"))))
                           (cl:t
                            (cl:return-from %reply-cookie-validate-raw "reply-cookie: unsupported Set-Cookie attribute")))))))
            (cl:cond
              ((cl:and samesite-none (cl:not has-secure))
               "reply-cookie: SameSite=None requires Secure")
              ((cl:and (%reply-cookie-starts-with-p name "__Secure-") (cl:not has-secure))
               "reply-cookie: __Secure- cookie requires Secure")
              ((cl:and (%reply-cookie-starts-with-p name "__Host-")
                       (cl:or (cl:not has-secure) has-domain (cl:not has-root-path)))
               "reply-cookie: __Host- cookie requires Secure, Path=/, and no Domain")
              (cl:t cl:nil)))))))))

(coalton-toplevel

  (declare default-server-config (Void -> ServerConfig))
  (define (default-server-config)
    (server-config))

  (declare default-ws-options (Void -> WsOptions))
  (define (default-ws-options)
    (ws-options))

  (declare default-multipart-policy (Void -> MultipartPolicy))
  (define (default-multipart-policy)
    (multipart-policy))

  (declare default-sse-policy (Void -> SsePolicy))
  (define (default-sse-policy)
    (sse-policy))

  ;; Marshalling & ACL2 Domain 18 fail-closed validation helpers ---------------

  (declare %server-config->ffi (ServerConfig -> eff:RawVal))
  (define (%server-config->ffi cfg)
    (let ((proto-code (http-protocol-mode-code (server-config-protocols cfg))))
      (lisp (-> eff:RawVal) (cfg proto-code)
        (ffi:make-server-config
         :protocols proto-code
         :has-http1-limits (coalton:call-coalton-function #'server-config-has-http1-limits cfg)
         :http1-max-headers (coalton:call-coalton-function #'server-config-http1-max-headers cfg)
         :http1-read-buffer-bytes (coalton:call-coalton-function #'server-config-http1-read-buffer-bytes cfg)
         :has-http1-header-timeout (coalton:call-coalton-function #'server-config-has-http1-header-timeout cfg)
         :http1-header-timeout-ms (coalton:call-coalton-function #'server-config-http1-header-timeout-ms cfg)
         :has-http2-limits (coalton:call-coalton-function #'server-config-has-http2-limits cfg)
         :http2-max-header-list-bytes (coalton:call-coalton-function #'server-config-http2-max-header-list-bytes cfg)
         :http2-max-frame-bytes (coalton:call-coalton-function #'server-config-http2-max-frame-bytes cfg)
         :http2-stream-window-bytes (coalton:call-coalton-function #'server-config-http2-stream-window-bytes cfg)
         :http2-connection-window-bytes (coalton:call-coalton-function #'server-config-http2-connection-window-bytes cfg)
         :http2-max-send-buffer-bytes (coalton:call-coalton-function #'server-config-http2-max-send-buffer-bytes cfg)
         :has-http2-reset-limits (coalton:call-coalton-function #'server-config-has-http2-reset-limits cfg)
         :http2-pending-accept-resets (coalton:call-coalton-function #'server-config-http2-pending-accept-resets cfg)
         :http2-local-error-resets (coalton:call-coalton-function #'server-config-http2-local-error-resets cfg)
         :has-first-head-timeout (coalton:call-coalton-function #'server-config-has-first-head-timeout cfg)
         :first-head-timeout-ms (coalton:call-coalton-function #'server-config-first-head-timeout-ms cfg)
         :has-idle-timeout (coalton:call-coalton-function #'server-config-has-idle-timeout cfg)
         :idle-timeout-ms (coalton:call-coalton-function #'server-config-idle-timeout-ms cfg)
         :body-frames (coalton:call-coalton-function #'server-config-body-frames cfg)
         :body-chunk-bytes (coalton:call-coalton-function #'server-config-body-chunk-bytes cfg)
         :drain-timeout-ms (coalton:call-coalton-function #'server-config-drain-timeout-ms cfg)
         :has-response-limits (coalton:call-coalton-function #'server-config-has-response-limits cfg)
         :resp-head-fields (coalton:call-coalton-function #'server-config-resp-head-fields cfg)
         :resp-head-bytes (coalton:call-coalton-function #'server-config-resp-head-bytes cfg)
         :resp-data-frame-bytes (coalton:call-coalton-function #'server-config-resp-data-frame-bytes cfg)
         :resp-trailer-fields (coalton:call-coalton-function #'server-config-resp-trailer-fields cfg)
         :resp-trailer-bytes (coalton:call-coalton-function #'server-config-resp-trailer-bytes cfg)
         :has-overload-reply (coalton:call-coalton-function #'server-config-has-overload-reply cfg)
         :overload-status (coalton:call-coalton-function #'server-config-overload-status cfg)
         :overload-body-preset (coalton:call-coalton-function #'server-config-overload-body-preset cfg)
         :has-host-capacity (coalton:call-coalton-function #'server-config-has-host-capacity cfg)
         :max-connections (coalton:call-coalton-function #'server-config-max-connections cfg)
         :requests-per-connection (coalton:call-coalton-function #'server-config-requests-per-connection cfg)
         :children-per-connection (coalton:call-coalton-function #'server-config-children-per-connection cfg)
         :terminal-origins (coalton:call-coalton-function #'server-config-terminal-origins cfg)
         :has-request-queue (coalton:call-coalton-function #'server-config-has-request-queue cfg)
         :queue-capacity (coalton:call-coalton-function #'server-config-queue-capacity cfg)
         :queue-waiters (coalton:call-coalton-function #'server-config-queue-waiters cfg)
         :queue-wait-ms (coalton:call-coalton-function #'server-config-queue-wait-ms cfg)
         :enable-body-channels (coalton:call-coalton-function #'server-config-enable-body-channels cfg)
         :enable-native-bytes-pool (coalton:call-coalton-function #'server-config-enable-native-bytes-pool cfg)
         :enable-json-writer-pool (coalton:call-coalton-function #'server-config-enable-json-writer-pool cfg)))))

  (declare %decode-server-config (eff:RawVal -> ServerConfig))
  (define (%decode-server-config raw)
    (let ((pcode (lisp (-> U32) (raw) (ffi:server-config-protocols raw))))
      (ServerConfig
       (match (http-protocol-mode-from-code pcode)
         ((Some m) m)
         ((None)   ProtoHttp1And2))
       (lisp (-> Boolean) (raw) (ffi:server-config-has-http1-limits raw))
       (lisp (-> U64) (raw) (ffi:server-config-http1-max-headers raw))
       (lisp (-> U64) (raw) (ffi:server-config-http1-read-buffer-bytes raw))
       (lisp (-> Boolean) (raw) (ffi:server-config-has-http1-header-timeout raw))
       (lisp (-> U64) (raw) (ffi:server-config-http1-header-timeout-ms raw))
       (lisp (-> Boolean) (raw) (ffi:server-config-has-http2-limits raw))
       (lisp (-> U32) (raw) (ffi:server-config-http2-max-header-list-bytes raw))
       (lisp (-> U32) (raw) (ffi:server-config-http2-max-frame-bytes raw))
       (lisp (-> U32) (raw) (ffi:server-config-http2-stream-window-bytes raw))
       (lisp (-> U32) (raw) (ffi:server-config-http2-connection-window-bytes raw))
       (lisp (-> U64) (raw) (ffi:server-config-http2-max-send-buffer-bytes raw))
       (lisp (-> Boolean) (raw) (ffi:server-config-has-http2-reset-limits raw))
       (lisp (-> U64) (raw) (ffi:server-config-http2-pending-accept-resets raw))
       (lisp (-> U64) (raw) (ffi:server-config-http2-local-error-resets raw))
       (lisp (-> Boolean) (raw) (ffi:server-config-has-first-head-timeout raw))
       (lisp (-> U64) (raw) (ffi:server-config-first-head-timeout-ms raw))
       (lisp (-> Boolean) (raw) (ffi:server-config-has-idle-timeout raw))
       (lisp (-> U64) (raw) (ffi:server-config-idle-timeout-ms raw))
       (lisp (-> U64) (raw) (ffi:server-config-body-frames raw))
       (lisp (-> U64) (raw) (ffi:server-config-body-chunk-bytes raw))
       (lisp (-> U64) (raw) (ffi:server-config-drain-timeout-ms raw))
       (lisp (-> Boolean) (raw) (ffi:server-config-has-response-limits raw))
       (lisp (-> U64) (raw) (ffi:server-config-resp-head-fields raw))
       (lisp (-> U64) (raw) (ffi:server-config-resp-head-bytes raw))
       (lisp (-> U64) (raw) (ffi:server-config-resp-data-frame-bytes raw))
       (lisp (-> U64) (raw) (ffi:server-config-resp-trailer-fields raw))
       (lisp (-> U64) (raw) (ffi:server-config-resp-trailer-bytes raw))
       (lisp (-> Boolean) (raw) (ffi:server-config-has-overload-reply raw))
       (lisp (-> U16) (raw) (ffi:server-config-overload-status raw))
       (lisp (-> U32) (raw) (ffi:server-config-overload-body-preset raw))
       (lisp (-> Boolean) (raw) (ffi:server-config-has-host-capacity raw))
       (lisp (-> U64) (raw) (ffi:server-config-max-connections raw))
       (lisp (-> U64) (raw) (ffi:server-config-requests-per-connection raw))
       (lisp (-> U64) (raw) (ffi:server-config-children-per-connection raw))
       (lisp (-> U64) (raw) (ffi:server-config-terminal-origins raw))
       (lisp (-> Boolean) (raw) (ffi:server-config-has-request-queue raw))
       (lisp (-> U64) (raw) (ffi:server-config-queue-capacity raw))
       (lisp (-> U64) (raw) (ffi:server-config-queue-waiters raw))
       (lisp (-> U64) (raw) (ffi:server-config-queue-wait-ms raw))
       (lisp (-> Boolean) (raw) (ffi:server-config-enable-body-channels raw))
       (lisp (-> Boolean) (raw) (ffi:server-config-enable-native-bytes-pool raw))
       (lisp (-> Boolean) (raw) (ffi:server-config-enable-json-writer-pool raw)))))

  (declare %ws-options->ffi (WsOptions -> eff:RawVal))
  (define (%ws-options->ffi opts)
    (lisp (-> eff:RawVal) (opts)
      (ffi:make-ws-options
       :read-buffer-bytes (coalton:call-coalton-function #'ws-options-read-buffer-bytes opts)
       :write-buffer-bytes (coalton:call-coalton-function #'ws-options-write-buffer-bytes opts)
       :max-write-buffer-bytes (coalton:call-coalton-function #'ws-options-max-write-buffer-bytes opts)
       :max-frame-bytes (coalton:call-coalton-function #'ws-options-max-frame-bytes opts)
       :max-message-bytes (coalton:call-coalton-function #'ws-options-max-message-bytes opts)
       :receive-buffer-bytes (coalton:call-coalton-function #'ws-options-receive-buffer-bytes opts)
       :close-timeout-ms (coalton:call-coalton-function #'ws-options-close-timeout-ms opts)
       :accept-unmasked-frames (coalton:call-coalton-function #'ws-options-accept-unmasked-frames opts)
       :protocols (coalton:call-coalton-function #'ws-options-protocols opts))))

  (declare %multipart-policy->ffi (MultipartPolicy -> eff:RawVal))
  (define (%multipart-policy->ffi pol)
    (lisp (-> eff:RawVal) (pol)
      (ffi:make-multipart-policy
       :body-bytes (coalton:call-coalton-function #'multipart-policy-body-bytes pol)
       :part-bytes (coalton:call-coalton-function #'multipart-policy-part-bytes pol)
       :header-bytes (coalton:call-coalton-function #'multipart-policy-header-bytes pol)
       :max-headers (coalton:call-coalton-function #'multipart-policy-max-headers pol)
       :parts (coalton:call-coalton-function #'multipart-policy-parts pol)
       :field-bytes (coalton:call-coalton-function #'multipart-policy-field-bytes pol)
       :memory-bytes (coalton:call-coalton-function #'multipart-policy-memory-bytes pol))))

  (declare %sse-policy->ffi (SsePolicy -> eff:RawVal))
  (define (%sse-policy->ffi pol)
    (lisp (-> eff:RawVal) (pol)
      (ffi:make-sse-policy
       :frame-bytes (coalton:call-coalton-function #'sse-policy-frame-bytes pol)
       :cursor-bytes (coalton:call-coalton-function #'sse-policy-cursor-bytes pol))))

  (declare %validate-server-config-acl2 (ServerConfig -> (Result ServerError Unit)))
  (define (%validate-server-config-acl2 cfg)
    (let ((raw (%server-config->ffi cfg)))
      (match (lisp (-> (Result String Unit)) (raw)
               (cl:let* ((has-cap (ffi:server-config-has-host-capacity raw))
                         (conns (cl:if has-cap (ffi:server-config-max-connections raw) 0))
                         (rpc (cl:if has-cap (ffi:server-config-requests-per-connection raw) 0))
                         (cpc (cl:if has-cap (ffi:server-config-children-per-connection raw) 0))
                         (torig (cl:if has-cap (ffi:server-config-terminal-origins raw) 0))
                         (req-slots (cl:if (cl:and has-cap (cl:plusp conns) (cl:plusp rpc) (cl:plusp torig))
                                           (cl:max 1 (cl:* conns rpc))
                                           0))
                         (snap-slots (cl:* 4 req-slots))
                         (res (fk:validate-prepared-server-config
                               (ffi:server-config-protocols raw)
                               (ffi:server-config-has-http1-limits raw)
                               (ffi:server-config-http1-max-headers raw)
                               (ffi:server-config-http1-read-buffer-bytes raw)
                               (ffi:server-config-has-http1-header-timeout raw)
                               (ffi:server-config-http1-header-timeout-ms raw)
                               (ffi:server-config-has-http2-limits raw)
                               (ffi:server-config-http2-max-header-list-bytes raw)
                               (ffi:server-config-http2-max-frame-bytes raw)
                               (ffi:server-config-http2-stream-window-bytes raw)
                               (ffi:server-config-http2-connection-window-bytes raw)
                               (ffi:server-config-http2-max-send-buffer-bytes raw)
                               (ffi:server-config-has-http2-reset-limits raw)
                               (ffi:server-config-http2-pending-accept-resets raw)
                               (ffi:server-config-http2-local-error-resets raw)
                               (cl:if (ffi:server-config-has-first-head-timeout raw)
                                      (ffi:server-config-first-head-timeout-ms raw)
                                      cl:nil)
                               (cl:if (ffi:server-config-has-idle-timeout raw)
                                      (ffi:server-config-idle-timeout-ms raw)
                                      cl:nil)
                               (ffi:server-config-body-frames raw)
                               (ffi:server-config-body-chunk-bytes raw)
                               conns rpc cpc torig req-slots snap-slots
                               (ffi:server-config-has-request-queue raw)
                               (ffi:server-config-queue-wait-ms raw)
                               (cl:if (ffi:server-config-has-overload-reply raw)
                                      (ffi:server-config-overload-status raw)
                                      503))))
                 (cl:cond
                   ((cl:not (cl:eq (cl:car res) :ok))
                    (rt:make-result-err (cl:format cl:nil "server-configure: ~S" (cl:second res))))
                   ((cl:and has-cap
                            (cl:or (cl:zerop conns) (cl:zerop rpc) (cl:zerop cpc) (cl:zerop torig)
                                   (cl:> rpc (fk:srv-u32-max))))
                    (rt:make-result-err "server-configure: invalid explicit host capacity"))
                   ((cl:and (ffi:server-config-has-request-queue raw)
                            (cl:zerop (ffi:server-config-queue-capacity raw)))
                    (rt:make-result-err "server-configure: queue_capacity must be >= 1"))
                   (cl:t
                    (rt:make-result-ok coalton:Unit)))))
        ((Ok _)    (Ok Unit))
        ((Err msg) (Err (ServerInvalidConfig msg))))))

  (declare %validate-ws-options-acl2 (WsOptions -> (Result ServerError Unit)))
  (define (%validate-ws-options-acl2 opts)
    (let ((raw (%ws-options->ffi opts)))
      (match (lisp (-> (Result String Unit)) (raw)
               (cl:let* ((proto-bytes
                           (cl:mapcar (cl:lambda (s)
                                        (cl:coerce (babel:string-to-octets s :encoding :utf-8) 'cl:list))
                                      (ffi:ws-options-protocols raw)))
                         (res (fk:validate-websocket-options
                               (ffi:ws-options-read-buffer-bytes raw)
                               (ffi:ws-options-write-buffer-bytes raw)
                               (ffi:ws-options-max-write-buffer-bytes raw)
                               (ffi:ws-options-max-frame-bytes raw)
                               (ffi:ws-options-max-message-bytes raw)
                               (ffi:ws-options-receive-buffer-bytes raw)
                               proto-bytes)))
                 (cl:if (cl:eq (cl:car res) :ok)
                        (rt:make-result-ok coalton:Unit)
                        (rt:make-result-err (cl:format cl:nil "ws-options: ~S" (cl:second res))))))
        ((Ok _)    (Ok Unit))
        ((Err msg) (Err (ServerInvalidConfig msg))))))

  (declare %validate-multipart-policy-acl2 (MultipartPolicy -> (Result ServerError Unit)))
  (define (%validate-multipart-policy-acl2 pol)
    (let ((raw (%multipart-policy->ffi pol)))
      (match (lisp (-> (Result String Unit)) (raw)
               (cl:let ((res (fk:validate-multipart-policy
                              (ffi:multipart-policy-body-bytes raw)
                              (ffi:multipart-policy-part-bytes raw)
                              (ffi:multipart-policy-header-bytes raw)
                              (ffi:multipart-policy-max-headers raw)
                              (ffi:multipart-policy-parts raw)
                              (ffi:multipart-policy-field-bytes raw)
                              (ffi:multipart-policy-memory-bytes raw))))
                 (cl:if (cl:eq (cl:car res) :ok)
                        (rt:make-result-ok coalton:Unit)
                        (rt:make-result-err (cl:format cl:nil "multipart-policy: ~S" (cl:second res))))))
        ((Ok _)    (Ok Unit))
        ((Err msg) (Err (ServerInvalidConfig msg))))))

  (declare %validate-sse-policy-acl2 (SsePolicy -> (Result ServerError Unit)))
  (define (%validate-sse-policy-acl2 pol)
    (let ((raw (%sse-policy->ffi pol)))
      (match (lisp (-> (Result String Unit)) (raw)
               (cl:let ((res (fk:validate-sse-policy
                              (ffi:sse-policy-frame-bytes raw)
                              (ffi:sse-policy-cursor-bytes raw))))
                 (cl:if (cl:eq (cl:car res) :ok)
                        (rt:make-result-ok coalton:Unit)
                        (rt:make-result-err (cl:format cl:nil "sse-policy: ~S" (cl:second res))))))
        ((Ok _)    (Ok Unit))
        ((Err msg) (Err (ServerInvalidConfig msg))))))

  ;; Runtime configuration, route validators, OnExit log, trailers, & file delivery

  (declare server-configure (eff:HasRuntime :r => ServerConfig -> (eff:Effect :r ServerError Unit)))
  (define (server-configure cfg)
    (do
      (_ <- (eff:eff-from-result (%validate-server-config-acl2 cfg)))
      (rt <- (eff:asks-rt eff:runtime-handle))
      (let ((raw (%server-config->ffi cfg)))
        (eff:from-ffi-rt server-error-from-status rt "server-configure"
          (fn () (lisp (-> (Result I32 Unit)) (rt raw)
                   (cl:let ((st (ffi:server-configure rt raw)))
                     (cl:if (cl:zerop st) (rt:make-result-ok coalton:Unit) (rt:make-result-err st)))))))))

  (declare server-current-config (eff:HasRuntime :r => Void -> (eff:Effect :r ServerError ServerConfig)))
  (define (server-current-config)
    (do
      (rt <- (eff:asks-rt eff:runtime-handle))
      (eff:eff-map %decode-server-config
                   (eff:from-ffi-rt server-error-from-status rt "server-current-config"
                     (fn () (lisp (-> (Result I32 eff:RawVal)) (rt)
                              (rt:ffi-result (ffi:server-current-config rt))))))))

  (declare server-configure-ws-options (eff:HasRuntime :r => WsOptions -> (eff:Effect :r ServerError Unit)))
  (define (server-configure-ws-options opts)
    (do
      (_ <- (eff:eff-from-result (%validate-ws-options-acl2 opts)))
      (rt <- (eff:asks-rt eff:runtime-handle))
      (let ((raw (%ws-options->ffi opts)))
        (eff:from-ffi-rt server-error-from-status rt "server-configure-ws-options"
          (fn () (lisp (-> (Result I32 Unit)) (rt raw)
                   (cl:let ((st (ffi:server-configure-ws-options rt raw)))
                     (cl:if (cl:zerop st) (rt:make-result-ok coalton:Unit) (rt:make-result-err st)))))))))

  (declare server-configure-multipart-policy (eff:HasRuntime :r => MultipartPolicy -> (eff:Effect :r ServerError Unit)))
  (define (server-configure-multipart-policy pol)
    (do
      (_ <- (eff:eff-from-result (%validate-multipart-policy-acl2 pol)))
      (rt <- (eff:asks-rt eff:runtime-handle))
      (let ((raw (%multipart-policy->ffi pol)))
        (eff:from-ffi-rt server-error-from-status rt "server-configure-multipart-policy"
          (fn () (lisp (-> (Result I32 Unit)) (rt raw)
                   (cl:let ((st (ffi:server-configure-multipart-policy rt raw)))
                     (cl:if (cl:zerop st) (rt:make-result-ok coalton:Unit) (rt:make-result-err st)))))))))

  (declare server-configure-sse-policy (eff:HasRuntime :r => SsePolicy -> (eff:Effect :r ServerError Unit)))
  (define (server-configure-sse-policy pol)
    (do
      (_ <- (eff:eff-from-result (%validate-sse-policy-acl2 pol)))
      (rt <- (eff:asks-rt eff:runtime-handle))
      (let ((raw (%sse-policy->ffi pol)))
        (eff:from-ffi-rt server-error-from-status rt "server-configure-sse-policy"
          (fn () (lisp (-> (Result I32 Unit)) (rt raw)
                   (cl:let ((st (ffi:server-configure-sse-policy rt raw)))
                     (cl:if (cl:zerop st) (rt:make-result-ok coalton:Unit) (rt:make-result-err st)))))))))

  (declare server-register-route-validators
           (eff:HasRuntime :r => U32 * Boolean * (Optional String) * (Optional I64) -> (eff:Effect :r ServerError Unit)))
  (define (server-register-route-validators route-id exists etag last-modified-secs)
    (do
      (rt <- (eff:asks-rt eff:runtime-handle))
      (let ((etag-str (eff:opt-or "" etag))
            (lm-raw (match last-modified-secs
                      ((Some secs) (lisp (-> eff:RawVal) (secs) secs))
                      ((None)      (lisp (-> eff:RawVal) () cl:nil)))))
        (eff:from-ffi-rt server-error-from-status rt "server-register-route-validators"
          (fn () (lisp (-> (Result I32 Unit)) (rt route-id exists etag-str lm-raw)
                   (cl:let ((st (ffi:server-register-route-validators
                                 rt route-id exists
                                 :etag (cl:if (cl:plusp (cl:length etag-str)) etag-str cl:nil)
                                 :last-modified-unix-secs lm-raw)))
                     (cl:if (cl:zerop st) (rt:make-result-ok coalton:Unit) (rt:make-result-err st)))))))))

  (declare server-on-exit-count (eff:HasRuntime :r => Void -> (eff:Effect :r ServerError U64)))
  (define (server-on-exit-count)
    (do
      (rt <- (eff:asks-rt eff:runtime-handle))
      (eff:from-ffi-rt server-error-from-status rt "server-on-exit-count"
        (fn () (lisp (-> (Result I32 U64)) (rt)
                 (rt:ffi-result (ffi:server-on-exit-count rt)))))))

  (declare server-drain-on-exit-log (eff:HasRuntime :r => Void -> (eff:Effect :r ServerError String)))
  (define (server-drain-on-exit-log)
    (do
      (rt <- (eff:asks-rt eff:runtime-handle))
      (eff:from-ffi-rt server-error-from-status rt "server-drain-on-exit-log"
        (fn () (lisp (-> (Result I32 String)) (rt)
                 (rt:ffi-result (ffi:server-drain-on-exit-log rt)))))))

  (declare http-respond-with-trailers
           (eff:HasRuntime :r => U64 * ResponseHead * eff:Octets * (List HeaderPair) -> (eff:Effect :r ServerError Unit)))
  (define (http-respond-with-trailers request-id head body trailers)
    (do
      (rt <- (eff:asks-rt eff:runtime-handle))
      (let ((status (.resp-status head))
            (ctype (.resp-content-type head))
            (hdrs-alist (%headers-to-alist (.resp-headers head)))
            (flags (.resp-flags head))
            (tr-alist (%headers-to-alist trailers)))
        (eff:from-ffi-rt server-error-from-status rt "http-respond-with-trailers"
          (fn () (lisp (-> (Result I32 Unit)) (rt request-id status body hdrs-alist ctype flags tr-alist)
                   (cl:let ((st (ffi:http-respond-with-trailers
                                 rt request-id status body
                                 :headers hdrs-alist :content-type ctype :flags flags :trailers tr-alist)))
                     (cl:if (cl:zerop st) (rt:make-result-ok coalton:Unit) (rt:make-result-err st)))))))))

  (declare http-respond-file-path
           (eff:HasRuntime :r => U64 * String * String * (List HeaderPair) -> (eff:Effect :r ServerError Unit)))
  (define (http-respond-file-path request-id path content-type headers)
    (do
      (eff:require-non-empty path (ServerInvalidArg "http-respond-file-path: path must not be empty"))
      (rt <- (eff:asks-rt eff:runtime-handle))
      (let ((hdrs-alist (%headers-to-alist headers)))
        (eff:from-ffi-rt server-error-from-status rt "http-respond-file-path"
          (fn () (lisp (-> (Result I32 Unit)) (rt request-id path content-type hdrs-alist)
                   (cl:let ((st (ffi:http-respond-file-path
                                 rt request-id path content-type :headers hdrs-alist)))
                     (cl:if (cl:zerop st) (rt:make-result-ok coalton:Unit) (rt:make-result-err st)))))))))

  (declare http-stream-finish-with-trailers
           (eff:HasRuntime :r => U64 * (List HeaderPair) -> (eff:Effect :r ServerError Unit)))
  (define (http-stream-finish-with-trailers request-id trailers)
    (do
      (rt <- (eff:asks-rt eff:runtime-handle))
      (let ((tr-alist (%headers-to-alist trailers)))
        (eff:from-ffi-rt server-error-from-status rt "http-stream-finish-with-trailers"
          (fn () (lisp (-> (Result I32 Unit)) (rt request-id tr-alist)
                   (cl:let ((st (ffi:http-stream-finish-with-trailers rt request-id :trailers tr-alist)))
                     (cl:if (cl:zerop st) (rt:make-result-ok coalton:Unit) (rt:make-result-err st)))))))))

  ;; Status, Validator, Representation, SSE, Problem, Cookie, Byte-Range, & Multipart

  (declare %validate-status-with-acl2 (U32 * String * U16 -> (Result ServerError U16)))
  (define (%validate-status-with-acl2 kind ctx code)
    (match (lisp (-> (Result ServerError U16)) (kind ctx code)
             (cl:let ((acl2-res (cl:ecase kind
                                  (0 (fk:validate-body-status code))
                                  (1 (fk:validate-problem-status code))
                                  (2 (fk:validate-redirect-status code)))))
               (cl:if (cl:not (cl:eq (cl:car acl2-res) :ok))
                      (rt:make-result-err
                       (coalton:call-coalton-function #'ServerInvalidArg
                        (cl:format cl:nil "~A: ~S (~D)" ctx (cl:second acl2-res) code)))
                      (cl:let ((st (ffi:server-validate-status kind code)))
                        (cl:if (cl:zerop st)
                               (rt:make-result-ok code)
                               (rt:make-result-err
                                (coalton:call-coalton-function #'server-error-from-status st ctx)))))))
      ((Ok c)  (Ok c))
      ((Err e) (Err e))))

  (declare server-validate-body-status (U16 -> (Result ServerError U16)))
  (define (server-validate-body-status code)
    (%validate-status-with-acl2 0 "server-validate-body-status" code))

  (declare server-validate-problem-status (U16 -> (Result ServerError U16)))
  (define (server-validate-problem-status code)
    (%validate-status-with-acl2 1 "server-validate-problem-status" code))

  (declare server-validate-redirect-status (U16 -> (Result ServerError U16)))
  (define (server-validate-redirect-status code)
    (%validate-status-with-acl2 2 "server-validate-redirect-status" code))

  (declare server-evaluate-validators
           (ServerMethod * Boolean * (Optional String) * (Optional I64) * (List HeaderPair)
            -> (Result ServerError ValidatorOutcome)))
  (define (server-evaluate-validators method exists etag last-modified-secs req-headers)
    "Evaluate RFC 9110 §13.2.2 preconditions via Rust, cross-checked against ACL2 `evaluate-resource-validators`."
    (let ((method-str (server-method->string method))
          (etag-raw (match etag
                      ((Some s) (lisp (-> eff:RawVal) (s) s))
                      ((None)   (lisp (-> eff:RawVal) () cl:nil))))
          (lm-raw (match last-modified-secs
                    ((Some secs) (lisp (-> eff:RawVal) (secs) secs))
                    ((None)      (lisp (-> eff:RawVal) () cl:nil))))
          (hdrs-alist (%headers-to-alist req-headers))
          (mk-out ValidatorOutcome)
          (dec-proceed ValidatorProceed)
          (dec-not-mod ValidatorNotModified)
          (dec-pre-fail ValidatorPreconditionFailed))
      (lisp (-> (Result ServerError ValidatorOutcome))
            (method-str exists etag-raw lm-raw hdrs-alist mk-out dec-proceed dec-not-mod dec-pre-fail)
        (cl:multiple-value-bind (st dec http-st hdrs-text)
            (ffi:server-evaluate-validators
             method-str exists hdrs-alist :etag etag-raw :last-modified-secs lm-raw)
          (cl:if (cl:not (cl:zerop st))
                 (rt:make-result-err
                  (coalton:call-coalton-function #'server-error-from-status st "server-evaluate-validators"))
                 (cl:let* ((has-im (cl:not (cl:null (cl:assoc "if-match" hdrs-alist :test #'cl:string-equal))))
                           (has-ius (cl:not (cl:null (cl:assoc "if-unmodified-since" hdrs-alist :test #'cl:string-equal))))
                           (inm-cell (cl:assoc "if-none-match" hdrs-alist :test #'cl:string-equal))
                           (has-inm (cl:not (cl:null inm-cell)))
                           (inm-wild (cl:and has-inm
                                             (cl:string= (cl:string-trim '(#\Space #\Tab) (cl:cdr inm-cell)) "*")))
                           (has-ims (cl:not (cl:null (cl:assoc "if-modified-since" hdrs-alist :test #'cl:string-equal))))
                           (safe-p (cl:or (cl:string-equal method-str "GET")
                                          (cl:string-equal method-str "HEAD")))
                           (mismatch-p
                             (cl:cond
                               ((cl:not (cl:or has-im has-ius has-inm has-ims))
                                (cl:not (cl:eq (fk:evaluate-resource-validators
                                                safe-p exists cl:nil cl:nil cl:nil cl:nil cl:nil
                                                cl:nil cl:nil cl:nil cl:nil cl:nil)
                                               (cl:if (cl:= dec 0) :proceed :other))))
                               ((cl:and has-im (cl:not exists))
                                (cl:not (cl:eq (fk:evaluate-resource-validators
                                                safe-p cl:nil cl:t cl:nil cl:nil has-ius cl:nil
                                                has-inm inm-wild cl:nil has-ims cl:nil)
                                               (cl:if (cl:= dec 2) :precondition-failed :other))))
                               ((cl:and (cl:not has-im) (cl:not has-ius) inm-wild exists)
                                (cl:not (cl:eq (fk:evaluate-resource-validators
                                                safe-p cl:t cl:nil cl:nil cl:nil cl:nil cl:nil
                                                cl:t cl:t cl:nil has-ims cl:nil)
                                               (cl:case dec
                                                 (0 :proceed)
                                                 (1 :not-modified)
                                                 (2 :precondition-failed)
                                                 (cl:otherwise :other)))))
                               (cl:t cl:nil))))
                   (cl:cond
                     (mismatch-p
                      (rt:make-result-err
                       (coalton:call-coalton-function #'ServerProtocolError
                        "server-evaluate-validators: decision diverged from ACL2 kernel")))
                     (cl:t
                      (cl:let ((d (cl:case dec
                                    (0 dec-proceed)
                                    (1 dec-not-mod)
                                    (2 dec-pre-fail)
                                    (cl:otherwise cl:nil))))
                        (cl:if (cl:null d)
                               (rt:make-result-err
                                (coalton:call-coalton-function #'ServerProtocolError
                                 "server-evaluate-validators: unexpected decision code"))
                               (rt:make-result-ok
                                (coalton:call-coalton-function mk-out d http-st hdrs-text))))))))))))

  (declare server-negotiate-representation
           (ServerMethod * (List (Tuple String (Optional String))) * (List HeaderPair)
            -> (Result ServerError RepresentationSelection)))
  (define (server-negotiate-representation method offers req-headers)
    "Negotiate `Representations` (`Vary`, `HEAD` skip, `406`), validated by ACL2 `select-representation-decision`."
    (let ((method-str (server-method->string method))
          (is-head-p (== method MethodHead))
          (hdrs-alist (%headers-to-alist req-headers))
          (offers-ffi (eff:pairs->cl-alist
                       (map (fn (tup) (Tuple (fst tup) (eff:opt-or "" (snd tup)))) offers)))
          (mk-matched RepresentationMatched)
          (mk-not-acc RepresentationNotAcceptable))
      (lisp (-> (Result ServerError RepresentationSelection))
            (method-str is-head-p offers-ffi hdrs-alist mk-matched mk-not-acc)
        (cl:let* ((offers-acl2 (cl:mapcar (cl:lambda (p)
                                            (cl:cons (cl:car p)
                                                     (cl:if (cl:plusp (cl:length (cl:cdr p)))
                                                            (cl:cdr p)
                                                            cl:nil)))
                                          offers-ffi))
                  (ov (fk:validate-representation-offers offers-acl2)))
          (cl:if (cl:not (cl:eq (cl:car ov) :ok))
                 (rt:make-result-err
                  (coalton:call-coalton-function #'ServerInvalidArg
                   (cl:format cl:nil "server-negotiate-representation: ~S" (cl:second ov))))
                 (cl:multiple-value-bind (st matched-p idx suppress-p ct lang)
                     (ffi:server-negotiate-representation method-str offers-ffi hdrs-alist)
                   (cl:if (cl:not (cl:zerop st))
                          (rt:make-result-err
                           (coalton:call-coalton-function #'server-error-from-status st "server-negotiate-representation"))
                          (cl:let* ((dec (fk:select-representation-decision
                                          cl:t (cl:if matched-p idx cl:nil) is-head-p))
                                    (tag (fk:rep-decision-tag dec))
                                    (expect-suppress (cl:and matched-p
                                                             (cl:not (fk:rep-decision-invoke-renderer-p dec)))))
                            (cl:cond
                              ((cl:and (cl:not matched-p) (cl:eq tag :not-acceptable))
                               (rt:make-result-ok mk-not-acc))
                              ((cl:and matched-p (cl:eq tag :ok)
                                       (cl:eql idx (fk:rep-decision-index dec))
                                       (cl:eq (cl:not (cl:null suppress-p))
                                              (cl:not (cl:null expect-suppress))))
                               (rt:make-result-ok
                                (coalton:call-coalton-function mk-matched idx suppress-p ct lang)))
                              (cl:t
                               (rt:make-result-err
                                (coalton:call-coalton-function #'ServerProtocolError
                                 "server-negotiate-representation: decision diverged from ACL2 kernel"))))))))))))

  (declare server-encode-sse-record
           (SsePolicy * (Optional String) * (Optional String) * (Optional U64) * String
            -> (Result ServerError eff:Octets)))
  (define (server-encode-sse-record policy event id retry-ms data)
    "Encode a bounded SSE record via Rust after ACL2 `validate-sse-policy` / event / id checks."
    (do
      (_ <- (%validate-sse-policy-acl2 policy))
      (let ((raw-pol (%sse-policy->ffi policy))
            (ev-raw (match event
                      ((Some s) (lisp (-> eff:RawVal) (s) s))
                      ((None)   (lisp (-> eff:RawVal) () cl:nil))))
            (id-raw (match id
                      ((Some s) (lisp (-> eff:RawVal) (s) s))
                      ((None)   (lisp (-> eff:RawVal) () cl:nil))))
            (retry-raw (match retry-ms
                         ((Some ms) (lisp (-> eff:RawVal) (ms) ms))
                         ((None)    (lisp (-> eff:RawVal) () cl:nil)))))
        (lisp (-> (Result ServerError eff:Octets)) (raw-pol ev-raw id-raw retry-raw data)
          (cl:cond
            ((cl:and ev-raw
                     (cl:not (fk:sse-event-name-valid-p
                              (cl:coerce (babel:string-to-octets ev-raw :encoding :utf-8) 'cl:list))))
             (rt:make-result-err
              (coalton:call-coalton-function #'ServerInvalidArg "server-encode-sse-record: invalid event name")))
            ((cl:and id-raw
                     (cl:not (fk:sse-id-valid-p
                              (cl:coerce (babel:string-to-octets id-raw :encoding :utf-8) 'cl:list)
                              (ffi:sse-policy-cursor-bytes raw-pol))))
             (rt:make-result-err
              (coalton:call-coalton-function #'ServerInvalidArg "server-encode-sse-record: invalid SSE id")))
            (cl:t
             (cl:multiple-value-bind (st octets)
                 (ffi:server-encode-sse-record raw-pol data :event ev-raw :id id-raw :retry-ms retry-raw)
               (cl:if (cl:zerop st)
                      (rt:make-result-ok octets)
                      (rt:make-result-err
                       (coalton:call-coalton-function #'server-error-from-status st "server-encode-sse-record"))))))))))

  (declare server-extract-sse-cursor (SsePolicy * (List HeaderPair) -> (Result ServerError (Optional String))))
  (define (server-extract-sse-cursor policy req-headers)
    (do
      (_ <- (%validate-sse-policy-acl2 policy))
      (let ((raw-pol (%sse-policy->ffi policy))
            (hdrs-alist (%headers-to-alist req-headers)))
        (match (lisp (-> (Result I32 eff:RawVal)) (raw-pol hdrs-alist)
                 (cl:multiple-value-bind (st found-p cursor)
                     (ffi:server-extract-sse-cursor raw-pol hdrs-alist)
                   (cl:if (cl:zerop st)
                          (rt:make-result-ok (cl:if found-p cursor cl:nil))
                          (rt:make-result-err st))))
          ((Err st) (Err (server-error-from-status st "server-extract-sse-cursor")))
          ((Ok raw)
           (Ok (lisp (-> (Optional String)) (raw)
                 (cl:if raw
                        (coalton:call-coalton-function #'Some raw)
                        (coalton:coalton None)))))))))

  (declare server-format-http-problem
           (U16 * String * String * (Optional String) * (Optional String) -> (Result ServerError String)))
  (define (server-format-http-problem status type-uri title detail instance)
    (do
      (_ <- (server-validate-problem-status status))
      (let ((detail-raw (match detail
                          ((Some s) (lisp (-> eff:RawVal) (s) s))
                          ((None)   (lisp (-> eff:RawVal) () cl:nil))))
            (inst-raw (match instance
                        ((Some s) (lisp (-> eff:RawVal) (s) s))
                        ((None)   (lisp (-> eff:RawVal) () cl:nil)))))
        (%map-ffi-string-result
         "server-format-http-problem"
         (lisp (-> (Result I32 String)) (status type-uri title detail-raw inst-raw)
           (rt:ffi-result
            (ffi:server-format-http-problem
             status type-uri title :detail detail-raw :instance inst-raw :as-string cl:t)))))))

  (declare server-format-validation-problem
           (U16 * String * (List (Tuple String String)) -> (Result ServerError String)))
  (define (server-format-validation-problem status title errors)
    (do
      (_ <- (server-validate-problem-status status))
      (let ((errs-alist (eff:pairs->cl-alist errors)))
        (%map-ffi-string-result
         "server-format-validation-problem"
         (lisp (-> (Result I32 String)) (status title errs-alist)
           (rt:ffi-result
            (ffi:server-format-validation-problem status title errs-alist :as-string cl:t)))))))

  (declare server-validate-set-cookie (String -> (Result ServerError String)))
  (define (server-validate-set-cookie raw)
    (%map-ffi-string-result
     "server-validate-set-cookie"
     (lisp (-> (Result I32 String)) (raw)
       (rt:ffi-result (ffi:server-validate-set-cookie raw)))))

  (declare server-format-deletion-cookie
           (String * String * (Optional String) * Boolean * Boolean * (Optional String) -> (Result ServerError String)))
  (define (server-format-deletion-cookie name path domain secure http-only same-site)
    (let ((dom-raw (match domain
                     ((Some s) (lisp (-> eff:RawVal) (s) s))
                     ((None)   (lisp (-> eff:RawVal) () cl:nil))))
          (ss-raw (match same-site
                    ((Some s) (lisp (-> eff:RawVal) (s) s))
                    ((None)   (lisp (-> eff:RawVal) () cl:nil)))))
      (%map-ffi-string-result
       "server-format-deletion-cookie"
       (lisp (-> (Result I32 String)) (name path dom-raw secure http-only ss-raw)
         (rt:ffi-result
          (ffi:server-format-deletion-cookie
           name path :domain dom-raw :secure secure :http-only http-only :same-site ss-raw))))))

  (declare %reply-cookie-same-site->string (ReplyCookieSameSite -> String))
  (define (%reply-cookie-same-site->string same-site)
    (match same-site
      ((ReplyCookieSameSiteLax)    "Lax")
      ((ReplyCookieSameSiteStrict) "Strict")
      ((ReplyCookieSameSiteNone)   "None")))

  (declare reply-cookie-header-value (ReplyCookie -> String))
  (define (reply-cookie-header-value cookie)
    "Return the validated serialized RFC 6265 `Set-Cookie` header value."
    (match cookie
      ((%ReplyCookie raw) raw)))

  (declare reply-cookie-new
           (String * String * String * (Optional String) * (Optional U64) * Boolean * Boolean * (Optional ReplyCookieSameSite)
            -> (Result ServerError ReplyCookie)))
  (define (reply-cookie-new name value path domain max-age-secs secure http-only same-site)
    "Build and validate an RFC 6265 / 6265bis `ReplyCookie` fail-closed (validating name token, cookie value, attributes, `__Secure-`/`__Host-`, `SameSite=None`, and Rust `Set-Cookie` syntax)."
    (let ((dom-raw (match domain
                     ((Some s) (lisp (-> eff:RawVal) (s) s))
                     ((None)   (lisp (-> eff:RawVal) () cl:nil))))
          (max-age-raw (match max-age-secs
                         ((Some n) (lisp (-> eff:RawVal) (n) n))
                         ((None)   (lisp (-> eff:RawVal) () cl:nil))))
          (ss-raw (match same-site
                    ((Some ss) (let ((s (%reply-cookie-same-site->string ss)))
                                 (lisp (-> eff:RawVal) (s) s)))
                    ((None)    (lisp (-> eff:RawVal) () cl:nil))))
          (mk-cookie %ReplyCookie))
      (lisp (-> (Result ServerError ReplyCookie))
            (name value path dom-raw max-age-raw secure http-only ss-raw mk-cookie)
        (cl:let ((err-msg (%reply-cookie-validate-fields
                           name value path dom-raw secure ss-raw)))
          (cl:if err-msg
                 (rt:make-result-err (coalton:call-coalton-function #'ServerInvalidArg err-msg))
                 (cl:let ((formatted
                            (cl:with-output-to-string (out)
                              (cl:format out "~A=~A" name value)
                              (cl:when http-only (cl:write-string "; HttpOnly" out))
                              (cl:when ss-raw (cl:format out "; SameSite=~A" ss-raw))
                              (cl:when secure (cl:write-string "; Secure" out))
                              (cl:when (cl:plusp (cl:length path)) (cl:format out "; Path=~A" path))
                              (cl:when dom-raw (cl:format out "; Domain=~A" dom-raw))
                              (cl:when max-age-raw (cl:format out "; Max-Age=~D" max-age-raw)))))
                   (cl:multiple-value-bind (st validated)
                       (ffi:server-validate-set-cookie formatted)
                     (cl:if (cl:zerop st)
                            (rt:make-result-ok (coalton:call-coalton-function mk-cookie validated))
                            (rt:make-result-err
                             (coalton:call-coalton-function
                              #'server-error-from-status st "reply-cookie-new"))))))))))

  (declare reply-cookie-parse (String -> (Result ServerError ReplyCookie)))
  (define (reply-cookie-parse raw)
    "Parse and validate a serialized RFC 6265 / 6265bis `Set-Cookie` header fail-closed into a `ReplyCookie`."
    (let ((mk-cookie %ReplyCookie))
      (lisp (-> (Result ServerError ReplyCookie)) (raw mk-cookie)
        (cl:let ((err-msg (%reply-cookie-validate-raw raw)))
          (cl:if err-msg
                 (rt:make-result-err (coalton:call-coalton-function #'ServerInvalidArg err-msg))
                 (cl:multiple-value-bind (st validated)
                     (ffi:server-validate-set-cookie raw)
                   (cl:if (cl:zerop st)
                          (rt:make-result-ok (coalton:call-coalton-function mk-cookie validated))
                          (rt:make-result-err
                           (coalton:call-coalton-function
                            #'server-error-from-status st "reply-cookie-parse")))))))))

  (declare reply-cookie-deletion
           (String * String * (Optional String) * Boolean * Boolean * (Optional ReplyCookieSameSite)
            -> (Result ServerError ReplyCookie)))
  (define (reply-cookie-deletion name path domain secure http-only same-site)
    "Build a validated RFC 6265 / 6265bis deletion `ReplyCookie` (`Max-Age=0; Expires=Thu, 01 Jan 1970 00:00:00 GMT`)."
    (let ((dom-raw (match domain
                     ((Some s) (lisp (-> eff:RawVal) (s) s))
                     ((None)   (lisp (-> eff:RawVal) () cl:nil))))
          (ss-raw (match same-site
                    ((Some ss) (let ((s (%reply-cookie-same-site->string ss)))
                                 (lisp (-> eff:RawVal) (s) s)))
                    ((None)    (lisp (-> eff:RawVal) () cl:nil))))
          (mk-cookie %ReplyCookie))
      (lisp (-> (Result ServerError ReplyCookie))
            (name path dom-raw secure http-only ss-raw mk-cookie)
        (cl:let ((err-msg (%reply-cookie-validate-fields
                           name "" path dom-raw secure ss-raw)))
          (cl:if err-msg
                 (rt:make-result-err (coalton:call-coalton-function #'ServerInvalidArg err-msg))
                 (cl:multiple-value-bind (st formatted)
                     (ffi:server-format-deletion-cookie
                      name path :domain dom-raw :secure secure :http-only http-only :same-site ss-raw)
                   (cl:if (cl:zerop st)
                          (rt:make-result-ok (coalton:call-coalton-function mk-cookie formatted))
                          (rt:make-result-err
                           (coalton:call-coalton-function
                            #'server-error-from-status st "reply-cookie-deletion")))))))))

  (declare http-respond-with-cookies
           (eff:HasRuntime :r => U64 * ResponseHead * eff:Octets * (List ReplyCookie) * (List ReplyCookie)
            -> (eff:Effect :r ServerError Unit)))
  (define (http-respond-with-cookies request-id head body set-cookies delete-cookies)
    "Linearly settle `request-id` with `body` plus validated `set-cookies` and `delete-cookies` (`Set-Cookie` headers)."
    (do
      (rt <- (eff:asks-rt eff:runtime-handle))
      (let ((status (.resp-status head))
            (ctype (.resp-content-type head))
            (hdrs-alist (%headers-to-alist (.resp-headers head)))
            (flags (.resp-flags head))
            (set-list (map reply-cookie-header-value set-cookies))
            (del-list (map reply-cookie-header-value delete-cookies)))
        (eff:from-ffi-rt server-error-from-status rt "http-respond-with-cookies"
          (fn () (lisp (-> (Result I32 Unit))
                       (rt request-id status body hdrs-alist ctype flags set-list del-list)
                   (cl:let ((st (ffi:http-respond-with-cookies
                                 rt request-id status body
                                 :headers hdrs-alist :content-type ctype :flags flags
                                 :set-cookies set-list :delete-cookies del-list)))
                     (cl:if (cl:zerop st) (rt:make-result-ok coalton:Unit) (rt:make-result-err st)))))))))

  (declare server-resolve-byte-range
           (U64 * (Optional String) * (Optional String) * (Optional String) * (Optional I64)
            -> (Result ServerError ByteRangeResolution)))
  (define (server-resolve-byte-range total-len range if-range etag last-modified-secs)
    (let ((r-raw (match range
                   ((Some s) (lisp (-> eff:RawVal) (s) s))
                   ((None)   (lisp (-> eff:RawVal) () cl:nil))))
          (ir-raw (match if-range
                    ((Some s) (lisp (-> eff:RawVal) (s) s))
                    ((None)   (lisp (-> eff:RawVal) () cl:nil))))
          (e-raw (match etag
                   ((Some s) (lisp (-> eff:RawVal) (s) s))
                   ((None)   (lisp (-> eff:RawVal) () cl:nil))))
          (lm-raw (match last-modified-secs
                    ((Some secs) (lisp (-> eff:RawVal) (secs) secs))
                    ((None)      (lisp (-> eff:RawVal) () cl:nil))))
          (mk-full ByteRangeFull)
          (mk-part ByteRangePartial)
          (mk-unsat ByteRangeUnsatisfiable))
      (lisp (-> (Result ServerError ByteRangeResolution))
            (total-len r-raw ir-raw e-raw lm-raw mk-full mk-part mk-unsat)
        (cl:multiple-value-bind (st kind start end cr)
            (ffi:server-resolve-byte-range
             total-len :range r-raw :if-range ir-raw :etag e-raw :last-modified-secs lm-raw)
          (cl:if (cl:not (cl:zerop st))
                 (rt:make-result-err
                  (coalton:call-coalton-function #'server-error-from-status st "server-resolve-byte-range"))
                 (cl:case kind
                   (0 (rt:make-result-ok (coalton:call-coalton-function mk-full start end)))
                   (1 (rt:make-result-ok (coalton:call-coalton-function mk-part start end cr)))
                   (2 (rt:make-result-ok (coalton:call-coalton-function mk-unsat cr)))
                   (cl:otherwise
                    (rt:make-result-err
                     (coalton:call-coalton-function #'ServerProtocolError
                      "server-resolve-byte-range: unexpected range kind")))))))))

  (declare server-parse-multipart
           (eff:HasRuntime :r => MultipartPolicy * String * eff:Octets -> (eff:Effect :r ServerError (List ServerMultipartPart))))
  (define (server-parse-multipart policy content-type body)
    (do
      (_ <- (eff:eff-from-result (%validate-multipart-policy-acl2 policy)))
      (rt <- (eff:asks-rt eff:runtime-handle))
      (let ((raw-pol (%multipart-policy->ffi policy))
            (mk-part ServerMultipartPart))
        (eff:from-ffi-rt server-error-from-status rt "server-parse-multipart"
          (fn () (lisp (-> (Result I32 (List ServerMultipartPart))) (rt raw-pol content-type body mk-part)
                   (cl:multiple-value-bind (st parts)
                       (ffi:server-parse-multipart rt raw-pol content-type body)
                     (cl:if (cl:zerop st)
                            (rt:make-result-ok
                             (cl:mapcar (cl:lambda (p)
                                          (coalton:call-coalton-function
                                           mk-part
                                           (ffi:multipart-part-info-name p)
                                           (ffi:multipart-part-info-filename p)
                                           (ffi:multipart-part-info-content-type p)
                                           (ffi:multipart-part-info-data p)))
                                        parts))
                            (rt:make-result-err st))))))))))
