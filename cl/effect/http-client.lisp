;;;; cl/effect/http-client.lisp
;;;;
;;;; Typed outbound HTTP client routed strictly through Rust's `libmandrill_runtime`
;;;; (`mandrill-ffi:effect-http-client-submit` -> `EventRing` `HttpClientComplete`).

(in-package #:effect)

(def-enum HttpMethod (:prefix http-method
                      :to-string http-method-string
                      :from-string http-method-from-string
                      :sql cl:nil :html cl:nil)
  (HttpGet     "GET")
  (HttpPost    "POST")
  (HttpPut     "PUT")
  (HttpPatch   "PATCH")
  (HttpDelete  "DELETE")
  (HttpHead    "HEAD")
  (HttpOptions "OPTIONS"))

(def-record HttpHeader (:eq cl:t :make make-http-header)
  (:hdr-name  :string :accessor http-header-name)
  (:hdr-value :string :accessor http-header-value))

(def-record HttpClientRequest (:accessors cl:nil)
  (:hreq-method             HttpMethod)
  (:hreq-url                :string)
  (:hreq-headers            (:list HttpHeader))
  (:hreq-body               Octets)
  (:hreq-timeout-ms         :u32)
  (:hreq-max-response-bytes :ufix))

(def-record HttpClientResponse ()
  (:hresp-status      :u16               :accessor http-response-status)
  (:hresp-resource-id :u64               :accessor http-response-resource-id)
  (:hresp-headers     (:list HttpHeader) :accessor http-response-headers)
  (:hresp-body-length :u32               :accessor http-response-body-length)
  (:hresp-body-octets Octets             :accessor http-response-body-octets))

(def-status-error HttpClientError
  (:from-status %http-error-from-status
   :message %http-error-message
   :unexpected HttpUnexpectedStatus)
  (ffi:+mandrill-status-invalid-arg+        HttpInvalidArg)
  (ffi:+mandrill-status-memory-underbudget+ HttpUnderbudget)
  (ffi:+mandrill-status-closed+             HttpRuntimeClosed :unit "runtime closed")
  (ffi:+mandrill-status-timeout+            HttpTimeout)
  (ffi:+mandrill-status-cancelled+          HttpCancelled     :unit "cancelled")
  (ffi:+mandrill-status-io-error+           HttpIoError)
  (ffi:+mandrill-status-protocol-error+     HttpProtocolError))

(rt:defmacro! http-request (method url cl:&rest opts)
  "Data-driven Clojure/Malli builder for `HttpClientRequest` (requires explicit `:timeout` & `:max-bytes`):
     (eff:http-request :post url :headers ((\"X-Trace\" tp)) :body octets :timeout (ms 5 s) :max-bytes cap)"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "http-request expects keyword options after METHOD and URL, got ~S" opts))
  (cl:let* ((m-expr (cl:case method
                      (:get     'effect:HttpGet)
                      (:post    'effect:HttpPost)
                      (:put     'effect:HttpPut)
                      (:patch   'effect:HttpPatch)
                      (:delete  'effect:HttpDelete)
                      (:head    'effect:HttpHead)
                      (:options 'effect:HttpOptions)
                      (cl:otherwise
                       (cl:if (cl:keywordp method)
                              (cl:error "http-request: unknown HTTP method keyword ~S" method)
                              method))))
            (headers cl:nil) (body '(effect:octets-empty)) (timeout cl:nil) (max-bytes cl:nil))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:headers   (cl:setf headers v))
        (:body      (cl:setf body v))
        (:timeout   (cl:setf timeout v))
        (:max-bytes (cl:setf max-bytes v))
        (cl:otherwise (cl:error "http-request: unknown option ~S (supported: :headers :body :timeout :max-bytes)" k))))
    (cl:unless timeout   (cl:error "http-request requires explicit :timeout (zero magic defaults)"))
    (cl:unless max-bytes (cl:error "http-request requires explicit :max-bytes (zero magic defaults)"))
    (cl:let ((hdr-expr (cl:if (cl:null headers)
                              'coalton:Nil
                              `(coalton:make-list
                                ,@(cl:mapcar (cl:lambda (h)
                                               (cl:if (cl:and (cl:consp h) (cl:= (cl:length h) 2))
                                                      (cl:let ((hk (cl:if (cl:keywordp (cl:first h))
                                                                          (cl:string-downcase (cl:symbol-name (cl:first h)))
                                                                          (cl:first h))))
                                                        `(effect:make-http-header ,hk ,(cl:second h)))
                                                      h))
                                             headers)))))
      `(effect::%make-http-client-request ,m-expr ,url ,hdr-expr ,body ,timeout ,max-bytes))))

(coalton-toplevel

  (declare http-response-body-string (HttpClientResponse -> (Result String String)))
  (define (http-response-body-string r) (octets->string (.hresp-body-octets r)))

  (declare %make-http-client-request (HttpMethod * String * (List HttpHeader) * Octets * U32 * UFix -> (Result HttpClientError HttpClientRequest)))
  (define (%make-http-client-request method url headers body timeout-ms max-response-bytes)
    (cond
      ((str-empty? url)          (Err (HttpInvalidArg "http-client request url must not be empty")))
      ((== timeout-ms 0)         (Err (HttpInvalidArg "http-client request timeout-ms must be >= 1")))
      ((== max-response-bytes 0) (Err (HttpInvalidArg "http-client request max-response-bytes must be >= 1")))
      (True (Ok (HttpClientRequest method url headers body timeout-ms max-response-bytes)))))

  (declare %headers-to-alist ((List HttpHeader) -> RawVal))
  (define (%headers-to-alist hdrs)
    (pairs->cl-alist (map (fn (h) (Tuple (.hdr-name h) (.hdr-value h))) hdrs)))

  (declare %alist-to-headers (RawVal -> (List HttpHeader)))
  (define (%alist-to-headers alist)
    (if (lisp (-> Boolean) (alist) (cl:null alist))
        Nil
        (let ((name (lisp (-> String) (alist) (cl:caar alist)))
              (val  (lisp (-> String) (alist) (cl:cdar alist)))
              (rest (lisp (-> RawVal) (alist) (cl:cdr alist))))
          (Cons (make-http-header name val) (%alist-to-headers rest)))))

  ;; Async Outbound HTTP Send via `EventRing` (`HttpClientComplete`) ----------

  (declare http-client-send (HasHttpClient :r => HttpClientRequest -> (Effect :r HttpClientError HttpClientResponse)))
  (define (http-client-send req)
    "Submit an async outbound HTTP request to Rust `libmandrill_runtime`, read headers + body via `effect-http-client-take-response`, and release any unconsumed handle uninterruptibly."
    (let ((timeout-ms (.hreq-timeout-ms req))
          (max-resp (.hreq-max-response-bytes req)))
      (do
        (require (> timeout-ms 0) (HttpInvalidArg "http-client-send: timeout-ms must be >= 1"))
        (require (> max-resp 0)   (HttpInvalidArg "http-client-send: max-response-bytes must be >= 1"))
        (let method-str    = (http-method-string (.hreq-method req)))
        (let url           = (.hreq-url req))
        (let headers-alist = (%headers-to-alist (.hreq-headers req)))
        (let body          = (.hreq-body req))
        (rt-h <- (eff-asks http-client-handle))
        (let rt-raw = (runtime-handle-raw rt-h))
        (ev   <- (await-runtime-op
                  (fn (_ op-id)
                    (lisp (-> I32) (rt-raw op-id method-str url headers-alist body timeout-ms max-resp)
                      (rt:ffi-http-client-submit
                       rt-raw op-id method-str url headers-alist body timeout-ms max-resp)))))
        (let st        = (.event-status ev))
        (let handle-id = (.event-resource-id ev))
        (eff-ensuring
         (if (== st 0)
             (if (== handle-id 0)
                 (let* ((aux (.event-aux-id ev))
                        (http-status (lisp (-> U16) (aux) (cl:logand aux #xffff))))
                   (eff-succeed (HttpClientResponse http-status
                                                    handle-id
                                                    Nil
                                                    (.event-payload-len ev)
                                                    (async-event-read-octets ev))))
                 (do
                   (raw-resp <- (from-ffi-rt %http-error-from-status rt-raw "http-client-take-response"
                                  (fn () (lisp (-> (Result I32 RawVal)) (rt-raw handle-id)
                                           (rt:ffi-result (rt:ffi-http-client-take-response rt-raw handle-id))))))
                   (let http-status = (lisp (-> U16) (raw-resp) (cl:first raw-resp)))
                   (let hdrs        = (%alist-to-headers (lisp (-> RawVal) (raw-resp) (cl:second raw-resp))))
                   (let resp-body   = (lisp (-> Octets) (raw-resp) (cl:third raw-resp)))
                   (let resp-len    = (lisp (-> U32) (resp-body) (cl:length resp-body)))
                   (eff-succeed (HttpClientResponse http-status handle-id hdrs resp-len resp-body))))
             (eff-fail (%http-error-from-status st (runtime-last-error-detail rt-raw st "http-client-send"))))
         (if (== handle-id 0)
             (eff-unit)
             (eff-sync (fn () (lisp (-> Unit) (rt-raw handle-id)
                                (cl:progn (rt:ffi-http-client-release rt-raw handle-id) rt:*coalton-unit*)))))))))

  (declare http-client-get (HasHttpClient :r => String * (List HttpHeader) * U32 * UFix -> (Effect :r HttpClientError HttpClientResponse)))
  (define (http-client-get url headers timeout-ms max-response-bytes)
    (do
      (req <- (eff-from-result (%make-http-client-request HttpGet url headers (octets-empty)
                                                          timeout-ms max-response-bytes)))
      (http-client-send req)))

  (declare http-client-post-bytes (HasHttpClient :r => String * (List HttpHeader) * Octets * U32 * UFix -> (Effect :r HttpClientError HttpClientResponse)))
  (define (http-client-post-bytes url headers body timeout-ms max-response-bytes)
    (do
      (req <- (eff-from-result (%make-http-client-request HttpPost url headers body
                                                          timeout-ms max-response-bytes)))
      (http-client-send req)))

  (declare http-client-post-json ((HasRuntime :r) (HasHttpClient :r) (JsonEncode :a) => String * (List HttpHeader) * UFix * :a * U32 * UFix -> (Effect :r HttpClientError HttpClientResponse)))
  (define (http-client-post-json url headers max-json-bytes payload timeout-ms max-response-bytes)
    "Serialize `payload` via Rust's regional `JsonWriter` and send as HTTP POST `application/json`."
    (do
      (json-body <-
        (eff-map-error (fn (rt-err) (HttpProtocolError (runtime-error-message rt-err)))
                       (json-encode-string max-json-bytes payload)))
      (http-client-post-bytes url
                              (Cons (make-http-header "Content-Type" "application/json") headers)
                              (octets-from-string json-body)
                              timeout-ms max-response-bytes))))

;; Phase R10 `HttpTransport` Settlement / Loopback & Outbound `WebSocketTransport`

(def-record PendingHttpRequest (:eq cl:t :prefix pending-http)
  (:method       :string)
  (:url          :string)
  (:headers      (:list HttpHeader))
  (:body         Octets)
  (:synth-req-id :u64))

(def-id WsClientConn :u64 :sealed cl:t :raw ws-client-conn-id :str cl:nil :sql cl:nil :html cl:nil :json cl:nil)

(def-enum WsClientSendKind (:prefix ws-client-send-kind :code-type :u32
                            :json cl:nil :sql cl:nil :html cl:nil)
  (WsSendText   :text   :code 0)
  (WsSendBinary :binary :code 1))

(def-enum WsClientPeerFrameKind (:prefix ws-client-peer-frame-kind :code-type :u32
                                 :json cl:nil :sql cl:nil :html cl:nil)
  (WsPeerText         :text         :code 0)
  (WsPeerBinary       :binary       :code 1)
  (WsPeerContinuation :continuation :code 2)
  (WsPeerClose        :close        :code 3))

(coalton-toplevel
  (derive Eq)
  (define-type WsClientMessage
    "Received message or close frame from an outbound `WebSocketTransport` connection."
    (WsClientText String)
    (WsClientBinary Octets)
    (WsClientClosed U16 String)))

(def-ffi-effect http-transport-complete-loopback ((op-id :u64) -> :unit)
  :cap HasHttpClient :handle http-client-handle :status cl:t
  :err HttpClientError :err-fn %http-error-from-status :ctx "http-transport-complete-loopback"
  :lisp (ffi:effect-http-transport-complete-loopback rt-raw op-id))

(def-ffi-effect ws-client-release ((conn WsClientConn) -> :unit)
  :cap HasHttpClient :handle http-client-handle :status cl:t
  :err HttpClientError :err-fn %http-error-from-status :ctx "ws-client-release"
  :let-binds ((cid (ws-client-conn-id conn)))
  :lisp (ffi:effect-ws-client-release rt-raw cid))

(coalton-toplevel

  ;; Outbound `HttpTransport` Settlement & Inspection -------------------------

  (declare http-transport-pending-inspect (HasHttpClient :r => U64 -> (Effect :r HttpClientError PendingHttpRequest)))
  (define (http-transport-pending-inspect op-id)
    "Inspect a pending outbound `HttpTransport` request (including W3C `traceparent` header)."
    (do
      (rt-raw <- (asks-rt http-client-handle))
      (packed <- (from-ffi-rt %http-error-from-status rt-raw "http-transport-pending-inspect"
                   (fn () (lisp (-> (Result I32 Octets)) (rt-raw op-id)
                            (rt:ffi-result (ffi:effect-http-transport-pending-inspect rt-raw op-id))))))
      (decoded <- (eff-from-result
                   (match (lisp (-> (Result String RawVal)) (packed)
                            (cl:handler-case
                                (cl:multiple-value-bind (m u hdrs b sid)
                                    (ffi:unpack-pending-http-request packed)
                                  (rt:make-result-ok (cl:list m u hdrs b sid)))
                              (cl:error (c)
                                (rt:make-result-err (cl:princ-to-string c)))))
                     ((Ok v)    (Ok v))
                     ((Err msg) (Err (HttpProtocolError msg))))))
      (eff-succeed (PendingHttpRequest
                    (lisp (-> String) (decoded) (cl:first decoded))
                    (lisp (-> String) (decoded) (cl:second decoded))
                    (%alist-to-headers (lisp (-> RawVal) (decoded) (cl:third decoded)))
                    (lisp (-> Octets) (decoded) (cl:fourth decoded))
                    (lisp (-> U64) (decoded) (cl:fifth decoded))))))

  (declare http-transport-settle-pending
           (HasHttpClient :r => U64 * U16 * (List HttpHeader) * Octets -> (Effect :r HttpClientError Unit)))
  (define (http-transport-settle-pending op-id status-code headers body)
    "Settle a pending CL-handled `HttpTransport` request `op-id` with HTTP status, headers, and body."
    (let ((hdr-alist (%headers-to-alist headers)))
      (do
        (rt-raw <- (asks-rt http-client-handle))
        (from-ffi-rt %http-error-from-status rt-raw "http-transport-settle-pending"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw op-id status-code hdr-alist body)
                   (rt:ffi-status (ffi:effect-http-transport-settle-pending
                                   rt-raw op-id status-code :headers hdr-alist :body body))))))))

  ;; Outbound `WebSocketTransport` Client (`effect_socket!`) ------------------

  (declare ws-client-connect
           (HasHttpClient :r => U64 * String * (List String) * UFix * UFix * U64
            -> (Effect :r HttpClientError WsClientConn)))
  (define (ws-client-connect op-id uri subprotocols max-message-bytes receive-buffer-bytes close-timeout-ms)
    "Connect an outbound WebSocket client via `effect_socket!` and `WebSocketTransport`."
    (do
      (require (non-empty? uri)           (HttpInvalidArg "ws-client-connect: uri must not be empty"))
      (require (> max-message-bytes 0)    (HttpInvalidArg "ws-client-connect: max-message-bytes must be >= 1"))
      (require (> receive-buffer-bytes 0) (HttpInvalidArg "ws-client-connect: receive-buffer-bytes must be >= 1"))
      (require (> close-timeout-ms 0)     (HttpInvalidArg "ws-client-connect: close-timeout-ms must be >= 1"))
      (rt-raw <- (asks-rt http-client-handle))
      (cid <- (from-ffi-rt %http-error-from-status rt-raw "ws-client-connect"
                (fn () (lisp (-> (Result I32 U64))
                             (rt-raw op-id uri subprotocols max-message-bytes receive-buffer-bytes close-timeout-ms)
                         (rt:ffi-result (ffi:effect-ws-client-connect
                                         rt-raw op-id uri
                                         :subprotocols subprotocols
                                         :max-message-bytes max-message-bytes
                                         :receive-buffer-bytes receive-buffer-bytes
                                         :close-timeout-ms close-timeout-ms))))))
      (eff-succeed (%WsClientConn cid))))

  (declare ws-client-send (HasHttpClient :r => WsClientConn * WsClientSendKind * Octets -> (Effect :r HttpClientError Unit)))
  (define (ws-client-send conn kind payload)
    (let ((cid (ws-client-conn-id conn))
          (kcode (ws-client-send-kind-code kind)))
      (do
        (rt-raw <- (asks-rt http-client-handle))
        (from-ffi-rt %http-error-from-status rt-raw "ws-client-send"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw cid kcode payload)
                   (rt:ffi-status (ffi:effect-ws-client-send rt-raw cid kcode payload))))))))

  (declare ws-client-send-text (HasHttpClient :r => WsClientConn * String -> (Effect :r HttpClientError Unit)))
  (define (ws-client-send-text conn text)
    (ws-client-send conn WsSendText (octets-from-string text)))

  (declare ws-client-send-bytes (HasHttpClient :r => WsClientConn * Octets -> (Effect :r HttpClientError Unit)))
  (define (ws-client-send-bytes conn bytes)
    (ws-client-send conn WsSendBinary bytes))

  (declare ws-client-recv (HasHttpClient :r => WsClientConn * U64 -> (Effect :r HttpClientError WsClientMessage)))
  (define (ws-client-recv conn timeout-ms)
    "Receive the next assembled Text/Binary message or Closed notification from `conn`."
    (let ((cid (ws-client-conn-id conn)))
      (do
        (rt-raw <- (asks-rt http-client-handle))
        (raw <- (from-ffi-rt %http-error-from-status rt-raw "ws-client-recv"
                  (fn () (lisp (-> (Result I32 RawVal)) (rt-raw cid timeout-ms)
                           (cl:multiple-value-bind (st kind close-code octets)
                               (ffi:effect-ws-client-recv rt-raw cid :timeout-ms timeout-ms :capacity 0)
                             (cl:if (rt:ffi-status-ok-p st)
                                    (rt:make-result-ok (cl:list kind close-code octets))
                                    (rt:make-result-err st)))))))
        (let kind = (lisp (-> U32) (raw) (cl:first raw)))
        (let close-code = (lisp (-> U16) (raw) (cl:second raw)))
        (let payload = (lisp (-> Octets) (raw) (cl:third raw)))
        (cond
          ((== kind 0)
           (match (octets->string payload)
             ((Ok txt)  (eff-succeed (WsClientText txt)))
             ((Err msg) (eff-fail (HttpProtocolError msg)))))
          ((== kind 1)
           (eff-succeed (WsClientBinary payload)))
          (True
           (match (octets->string payload)
             ((Ok desc) (eff-succeed (WsClientClosed close-code desc)))
             ((Err _)   (eff-succeed (WsClientClosed close-code "")))))))))

  (declare ws-client-close (HasHttpClient :r => WsClientConn * U16 * String -> (Effect :r HttpClientError Unit)))
  (define (ws-client-close conn code reason)
    (let ((cid (ws-client-conn-id conn)))
      (do
        (rt-raw <- (asks-rt http-client-handle))
        (from-ffi-rt %http-error-from-status rt-raw "ws-client-close"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw cid code reason)
                   (rt:ffi-status (ffi:effect-ws-client-close rt-raw cid code reason))))))))

  (declare ws-client-subprotocol (HasHttpClient :r => WsClientConn -> (Effect :r HttpClientError (Optional String))))
  (define (ws-client-subprotocol conn)
    (let ((cid (ws-client-conn-id conn)))
      (do
        (rt-raw <- (asks-rt http-client-handle))
        (raw <- (from-ffi-rt %http-error-from-status rt-raw "ws-client-subprotocol"
                  (fn () (lisp (-> (Result I32 RawVal)) (rt-raw cid)
                           (rt:ffi-result (ffi:effect-ws-client-subprotocol rt-raw cid))))))
        (if (lisp (-> Boolean) (raw) (cl:stringp raw))
            (eff-succeed (Some (lisp (-> String) (raw) raw)))
            (eff-succeed None)))))

  (declare ws-client-peer-push
           (HasHttpClient :r => WsClientConn * WsClientPeerFrameKind * Boolean * U16 * Octets
            -> (Effect :r HttpClientError Unit)))
  (define (ws-client-peer-push conn kind is-end? close-code data)
    "Push a peer inbound frame into `conn` to drive real `effect::websocket` reassembly."
    (let ((cid (ws-client-conn-id conn))
          (kcode (ws-client-peer-frame-kind-code kind)))
      (do
        (rt-raw <- (asks-rt http-client-handle))
        (from-ffi-rt %http-error-from-status rt-raw "ws-client-peer-push"
          (fn () (lisp (-> (Result I32 Unit)) (rt-raw cid kcode is-end? close-code data)
                   (rt:ffi-status (ffi:effect-ws-client-peer-push
                                   rt-raw cid kcode is-end? close-code data))))))))

  (declare with-ws-client
           (HasHttpClient :r => U64 * String * (List String) * UFix * UFix * U64 *
            (WsClientConn -> (Effect :r HttpClientError :a)) -> (Effect :r HttpClientError :a)))
  (define (with-ws-client op-id uri subprotocols max-message-bytes receive-buffer-bytes close-timeout-ms use-fn)
    "Bracket connecting an outbound `WsClientConn` and releasing it uninterruptibly on every `Exit`."
    (eff-bracket
     (ws-client-connect op-id uri subprotocols max-message-bytes receive-buffer-bytes close-timeout-ms)
     (fn (conn _) (eff-ignore (ws-client-release conn)))
     use-fn)))
