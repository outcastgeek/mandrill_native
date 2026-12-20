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
