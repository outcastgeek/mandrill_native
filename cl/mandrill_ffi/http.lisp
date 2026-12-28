;;;; CFFI bindings for `crates/effect_server` HTTP/1.1, WebSocket, SSE streaming,
;;;; reversible `Route<A>`, Layer-1 `Pipeline` stages, and zero-port synthetic requests.

(in-package #:mandrill-ffi)

(defstruct http-request-head-info
  (request-id 0 :type (unsigned-byte 64))
  (route-id 0 :type (unsigned-byte 32))
  (header-count 0 :type (unsigned-byte 32))
  (method "" :type string)
  (path "" :type string)
  (query "" :type string)
  (csp-nonce "" :type string)
  (locale-tag "" :type string)
  (trace-id-hi 0 :type (unsigned-byte 64))
  (trace-id-lo 0 :type (unsigned-byte 64)))

(defstruct http-request-snapshot-info
  (request-id 0 :type (unsigned-byte 64))
  (route-id 0 :type (unsigned-byte 32))
  (method "" :type string)
  (path "" :type string)
  (query "" :type string)
  (csp-nonce "" :type string)
  (locale-tag "" :type string)
  (trace-id-hi 0 :type (unsigned-byte 64))
  (trace-id-lo 0 :type (unsigned-byte 64))
  (headers nil :type list)
  (captures nil :type list)
  (body (make-array 0 :element-type '(unsigned-byte 8)) :type (simple-array (unsigned-byte 8) (*)))
  (server-port 0 :type (unsigned-byte 16))
  (is-websocket nil :type boolean)
  (secure-transport nil :type boolean)
  (remote-addr "" :type string)
  (protocol "HTTP/1.1" :type string))

;; Raw C-ABI Entrypoints (`c_api_web_html.rs`) --------------------------------

(def-rt-cfun "mandrill_server_register_route" %server-register-route
  ((runtime :pointer) (spec :pointer)))

(def-rt-cfun "mandrill_server_reverse_route" %server-reverse-route
  ((runtime :pointer) (name-ptr :pointer) (name-len mandrill-usize)
   (params-ptr :pointer) (param-count mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_server_reverse_route_full" %server-reverse-route-full
  ((runtime :pointer) (name-ptr :pointer) (name-len mandrill-usize)
   (params-ptr :pointer) (param-count mandrill-usize)
   (query-ptr :pointer) (query-count mandrill-usize)
   (anchor-ptr :pointer) (anchor-len mandrill-usize)
   (scheme-ptr :pointer) (scheme-len mandrill-usize)
   (host-ptr :pointer) (host-len mandrill-usize)
   (port :uint16)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_server_join_encoded_path" %server-join-encoded-path
  ((prefix-ptr :pointer) (prefix-len mandrill-usize)
   (segments-ptr :pointer) (seg-count mandrill-usize)
   (query-ptr :pointer) (query-count mandrill-usize)
   (anchor-ptr :pointer) (anchor-len mandrill-usize)
   (scheme-ptr :pointer) (scheme-len mandrill-usize)
   (host-ptr :pointer) (host-len mandrill-usize)
   (port :uint16)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_server_resolve_authority" %server-resolve-authority
  ((x-forwarded-host-ptr :pointer) (x-forwarded-host-len mandrill-usize)
   (host-ptr :pointer) (host-len mandrill-usize)
   (x-forwarded-proto-ptr :pointer) (x-forwarded-proto-len mandrill-usize)
   (override-scheme-ptr :pointer) (override-scheme-len mandrill-usize)
   (override-host-ptr :pointer) (override-host-len mandrill-usize)
   (override-port :uint16)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_server_form_param" %server-form-param
  ((content-type-ptr :pointer) (content-type-len mandrill-usize)
   (body-ptr :pointer) (body-len mandrill-usize)
   (key-ptr :pointer) (key-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_server_accept_matches" %server-accept-matches
  ((accept-ptr :pointer) (accept-len mandrill-usize)
   (media-type-ptr :pointer) (media-type-len mandrill-usize)
   (out-matched :pointer)))

(def-rt-cfun "mandrill_server_parse_set_cookie_pair" %server-parse-set-cookie-pair
  ((set-cookie-ptr :pointer) (set-cookie-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_server_encode_url_part" %server-encode-url-part
  ((mode :uint32) (in-ptr :pointer) (in-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_server_format_url" %server-format-url
  ((base-ptr :pointer) (base-len mandrill-usize)
   (query-ptr :pointer) (query-count mandrill-usize)
   (anchor-ptr :pointer) (anchor-len mandrill-usize)
   (scheme-ptr :pointer) (scheme-len mandrill-usize)
   (host-ptr :pointer) (host-len mandrill-usize)
   (port :uint16) (has-port :uint8)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_server_query_param" %server-query-param
  ((raw-ptr :pointer) (raw-len mandrill-usize)
   (key-ptr :pointer) (key-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_server_parse_traversal_segments" %server-parse-traversal-segments
  ((path-ptr :pointer) (path-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_server_cookie_get" %server-cookie-get
  ((header-ptr :pointer) (header-len mandrill-usize)
   (name-ptr :pointer) (name-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_server_negotiate_accept" %server-negotiate-accept
  ((accept-ptr :pointer) (accept-len mandrill-usize)
   (offered-ptr :pointer) (offered-len mandrill-usize)
   (out-index :pointer)))

(def-rt-cfun "mandrill_server_check_same_origin" %server-check-same-origin
  ((host-ptr :pointer) (host-len mandrill-usize)
   (origin-ptr :pointer) (origin-len mandrill-usize)))

(def-rt-cfun "mandrill_http_request_snapshot" %http-request-snapshot
  ((runtime :pointer) (request-id :uint64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_server_register_pipeline_stage" %server-register-pipeline-stage
  ((runtime :pointer) (spec :pointer)))

(def-rt-cfun "mandrill_server_start_listener" %server-start-listener
  ((runtime :pointer) (addr-ptr :pointer) (addr-len mandrill-usize) (out-bound-port :pointer)))

(def-rt-cfun "mandrill_server_inject_synthetic_request" %server-inject-synthetic-request
  ((runtime :pointer)
   (method-ptr :pointer) (method-len mandrill-usize)
   (path-ptr :pointer) (path-len mandrill-usize)
   (query-ptr :pointer) (query-len mandrill-usize)
   (headers-ptr :pointer) (header-count mandrill-usize)
   (body-ptr :pointer) (body-len mandrill-usize)
   (out-request-id :pointer)))

(def-rt-cfun "mandrill_server_read_synthetic_response" %server-read-synthetic-response
  ((runtime :pointer) (request-id :uint64) (out-status :pointer)
   (out-headers-ptr :pointer) (out-headers-cap mandrill-usize) (out-headers-len :pointer)
   (out-body-ptr :pointer) (out-body-cap mandrill-usize) (out-body-len :pointer)))

(def-rt-cfun "mandrill_server_read_synthetic_response_packed" %server-read-synthetic-response-packed
  ((runtime :pointer) (request-id :uint64) (out-status :pointer)
   (out-headers-ptr :pointer) (out-headers-cap mandrill-usize) (out-headers-len :pointer)
   (out-body-ptr :pointer) (out-body-cap mandrill-usize) (out-body-len :pointer)))

(def-rt-cfun "mandrill_http_request_head" %http-request-head
  ((runtime :pointer) (request-id :uint64) (out-head :pointer)))

(def-rt-cfun "mandrill_http_request_header" %http-request-header
  ((runtime :pointer) (request-id :uint64) (index :uint32) (out-pair :pointer)))

(def-rt-cfun "mandrill_http_request_route_param" %http-request-route-param
  ((runtime :pointer) (request-id :uint64)
   (key-ptr :pointer) (key-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_http_request_body" %http-request-body
  ((runtime :pointer) (request-id :uint64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_http_respond_bytes" %http-respond-bytes
  ((runtime :pointer) (request-id :uint64) (head :pointer)
   (body-ptr :pointer) (body-len mandrill-usize)))

(def-rt-cfun "mandrill_http_stream_begin" %http-stream-begin
  ((runtime :pointer) (request-id :uint64) (head :pointer)))

(def-rt-cfun "mandrill_http_stream_push_chunk" %http-stream-push-chunk
  ((runtime :pointer) (request-id :uint64) (data-ptr :pointer) (data-len mandrill-usize)))

(def-rt-cfun "mandrill_http_stream_finish" %http-stream-finish
  ((runtime :pointer) (request-id :uint64)))

(def-rt-cfun "mandrill_ws_send_text" %ws-send-text
  ((runtime :pointer) (conn-id :uint64) (text-ptr :pointer) (text-len mandrill-usize)))

(def-rt-cfun "mandrill_ws_send_bytes" %ws-send-bytes
  ((runtime :pointer) (conn-id :uint64) (data-ptr :pointer) (data-len mandrill-usize)))

(def-rt-cfun "mandrill_ws_send_ping" %ws-send-ping
  ((runtime :pointer) (conn-id :uint64) (data-ptr :pointer) (data-len mandrill-usize)))

(def-rt-cfun "mandrill_ws_send_pong" %ws-send-pong
  ((runtime :pointer) (conn-id :uint64) (data-ptr :pointer) (data-len mandrill-usize)))

(def-rt-cfun "mandrill_ws_close" %ws-close
  ((runtime :pointer) (conn-id :uint64) (close-code :uint16)
   (reason-ptr :pointer) (reason-len mandrill-usize)))

;; Public High-Level Wrappers -------------------------------------------------

(defmacro %with-http-response-head ((head-var status-code flags headers content-type) &body body)
  (let ((h-ptr (gensym "HPTR")) (h-cnt (gensym "HCNT"))
        (ct-ptr (gensym "CTPTR")) (ct-len (gensym "CTLEN")))
    `(with-header-pairs (,h-ptr ,h-cnt ,headers)
       (with-utf8-foreign-slice (,ct-ptr ,ct-len ,content-type)
         (cffi:with-foreign-object (,head-var '(:struct mandrill-http-response-head))
           (set-foreign-slots! ,head-var mandrill-http-response-head
             (status-code ,status-code) (flags ,flags)
             (header-count ,h-cnt) (headers-ptr ,h-ptr)
             (:slice content-type ,ct-ptr ,ct-len))
           ,@body)))))

(defun server-register-route (runtime route-id name pattern method &key (flags 0))
  (with-foreign-slices ((n-ptr n-len name) (p-ptr p-len pattern) (m-ptr m-len method))
    (cffi:with-foreign-object (spec '(:struct mandrill-route-spec))
      (set-foreign-slots! spec mandrill-route-spec
        (route-id route-id) (flags flags)
        (:slice name n-ptr n-len) (:slice pattern p-ptr p-len) (:slice method m-ptr m-len))
      (%server-register-route runtime spec))))

(defun server-reverse-route (runtime name &key params (capacity 0))
  (with-utf8-foreign-slice (n-ptr n-len name)
    (with-header-pairs (p-ptr p-count params)
      (call-with-resizable-out-string capacity
        (lambda (out-ptr out-cap out-len)
          (%server-reverse-route runtime n-ptr n-len p-ptr p-count out-ptr out-cap out-len))))))

(defun server-reverse-route-full (runtime name
                                  &key params query (anchor "") (scheme "") (host "") (port 0) (capacity 0))
  "Generate a complete RFC 3986 reverse URL (captures + query + anchor + authority) in ONE FFI call."
  (with-foreign-slices ((n-ptr n-len name)
                        (a-ptr a-len (or anchor ""))
                        (s-ptr s-len (or scheme ""))
                        (h-ptr h-len (or host "")))
    (with-header-pairs (p-ptr p-count params)
      (with-header-pairs (q-ptr q-count query)
        (call-with-resizable-out-string capacity
          (lambda (out-ptr out-cap out-len)
            (%server-reverse-route-full
             runtime n-ptr n-len p-ptr p-count q-ptr q-count
             a-ptr a-len s-ptr s-len h-ptr h-len (or port 0)
             out-ptr out-cap out-len)))))))

(defun server-join-encoded-path (prefix segments
                                 &key query (anchor "") (scheme "") (host "") (port 0) (capacity 0))
  "Split PREFIX on '/', append non-empty SEGMENTS percent-encoded, and assemble full RFC 3986 URL."
  (with-foreign-slices ((p-ptr p-len (or prefix ""))
                        (a-ptr a-len (or anchor ""))
                        (s-ptr s-len (or scheme ""))
                        (h-ptr h-len (or host "")))
    (with-borrowed-slices (seg-ptr seg-count segments)
      (with-header-pairs (q-ptr q-count query)
        (call-with-resizable-out-string capacity
          (lambda (out-ptr out-cap out-len)
            (%server-join-encoded-path
             p-ptr p-len seg-ptr seg-count q-ptr q-count
             a-ptr a-len s-ptr s-len h-ptr h-len (or port 0)
             out-ptr out-cap out-len)))))))

(defun server-resolve-authority (&key (x-forwarded-host "") (host "") (x-forwarded-proto "")
                                      (scheme "") (override-host "") (port 0) (capacity 0))
  "Resolve and validate an HTTP authority (`scheme://host[:port]`) via Rust `http::uri::Authority`."
  (with-foreign-slices ((xfh-ptr xfh-len (or x-forwarded-host ""))
                        (h-ptr h-len (or host ""))
                        (xfp-ptr xfp-len (or x-forwarded-proto ""))
                        (s-ptr s-len (or scheme ""))
                        (oh-ptr oh-len (or override-host "")))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%server-resolve-authority
         xfh-ptr xfh-len h-ptr h-len xfp-ptr xfp-len
         s-ptr s-len oh-ptr oh-len (or port 0)
         out-ptr out-cap out-len)))))

(defun server-form-param (content-type body-octets key &key (capacity 0))
  "Extract a decoded form parameter KEY from an `application/x-www-form-urlencoded` body in Rust."
  (with-foreign-slices ((ct-ptr ct-len (or content-type ""))
                        (b-ptr b-len body-octets :bytes)
                        (k-ptr k-len key))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%server-form-param ct-ptr ct-len b-ptr b-len k-ptr k-len out-ptr out-cap out-len)))))

(defun server-accept-matches (accept-header media-type)
  "Check whether MEDIA-TYPE is acceptable under RFC 9110 ACCEPT-HEADER. Returns `(values status matched-p)`."
  (with-foreign-slices ((a-ptr a-len (or accept-header ""))
                        (m-ptr m-len media-type))
    (multiple-value-bind (status matched)
        (with-out-scalar (out-m :uint8)
          (%server-accept-matches a-ptr a-len m-ptr m-len out-m))
      (values status (and (= status +mandrill-status-ok+) (not (zerop matched)))))))

(defun server-parse-set-cookie-pair (set-cookie-header &key (capacity 0))
  "Parse an RFC 6265 `Set-Cookie` header via Rust `cookie::Cookie::parse` into `\"name=value\"`."
  (with-utf8-foreign-slice (sc-ptr sc-len (or set-cookie-header ""))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%server-parse-set-cookie-pair sc-ptr sc-len out-ptr out-cap out-len)))))

(defun server-encode-url-part (mode input &key (capacity 0))
  "RFC 3986 percent-encode INPUT in Rust (`:segment`=0, `:query`=1, `:fragment`=2)."
  (let ((code (ecase mode (:segment 0) (:query 1) (:fragment 2))))
    (with-utf8-foreign-slice (in-ptr in-len input)
      (call-with-resizable-out-string capacity
        (lambda (out-ptr out-cap out-len)
          (%server-encode-url-part code in-ptr in-len out-ptr out-cap out-len))))))

(defun server-format-url (base-path &key query (anchor "") (scheme "") (host "") port (capacity 0))
  "Assemble a validated RFC 3986 URL in Rust (`scheme://host[:port] + base-path + ?query + #anchor`)."
  (with-foreign-slices ((b-ptr b-len base-path)
                        (a-ptr a-len (or anchor ""))
                        (s-ptr s-len (or scheme ""))
                        (h-ptr h-len (or host "")))
    (with-header-pairs (q-ptr q-count query)
      (call-with-resizable-out-string capacity
        (lambda (out-ptr out-cap out-len)
          (%server-format-url b-ptr b-len q-ptr q-count a-ptr a-len
                              s-ptr s-len h-ptr h-len
                              (if port port 0) (if port 1 0)
                              out-ptr out-cap out-len))))))

(defun server-query-param (raw-query key &key (capacity 0))
  "Look up decoded parameter KEY in RFC 3986 / form-urlencoded RAW-QUERY in Rust."
  (with-foreign-slices ((r-ptr r-len raw-query) (k-ptr k-len key))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%server-query-param r-ptr r-len k-ptr k-len out-ptr out-cap out-len)))))

(defun server-parse-traversal-segments (path &key (capacity 0))
  "Split and strictly RFC 3986 percent-decode PATH in Rust into a CL list of UTF-8 segment strings."
  (with-utf8-foreign-slice (p-ptr p-len path)
    (multiple-value-bind (status octets)
        (call-with-resizable-out-decoded capacity nil
          (lambda (out-ptr out-cap out-len)
            (%server-parse-traversal-segments p-ptr p-len out-ptr out-cap out-len)))
      (if (= status +mandrill-status-ok+)
          (let ((pos 4)
                (count (%read-u32-le octets 0)))
            (values status
                    (loop repeat count
                          for len = (prog1 (%read-u32-le octets pos) (incf pos 4))
                          collect (prog1 (babel:octets-to-string octets :start pos :end (+ pos len) :encoding :utf-8)
                                    (incf pos len)))))
          (values status nil)))))

(defun server-cookie-get (header-val target-name &key (capacity 0))
  "Extract RFC 6265 cookie TARGET-NAME from HEADER-VAL in Rust (unquoting outer quotes)."
  (with-foreign-slices ((h-ptr h-len header-val) (n-ptr n-len target-name))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%server-cookie-get h-ptr h-len n-ptr n-len out-ptr out-cap out-len)))))

(defun server-negotiate-accept (accept-header offered-pairs)
  "Negotiate winning 0-based index among OFFERED-PAIRS (`((type . subtype) ...)`) per RFC 9110 §12.5.1 in Rust."
  (with-utf8-foreign-slice (a-ptr a-len accept-header)
    (with-header-pairs (o-ptr o-count offered-pairs)
      (with-out-scalar (out-idx :int64)
        (%server-negotiate-accept a-ptr a-len o-ptr o-count out-idx)))))

(defun server-check-same-origin (host-header origin-or-referer)
  "Validate CSRF same-origin per RFC 3986 authority rules in Rust; returns `+mandrill-status-ok+` or `+mandrill-status-forbidden+`."
  (with-foreign-slices ((h-ptr h-len host-header) (o-ptr o-len origin-or-referer))
    (%server-check-same-origin h-ptr h-len o-ptr o-len)))

(defun %read-u16-le (octets pos)
  (logior (aref octets pos)
          (ash (aref octets (+ pos 1)) 8)))

(defun %read-u32-le (octets pos)
  (logior (aref octets pos)
          (ash (aref octets (+ pos 1)) 8)
          (ash (aref octets (+ pos 2)) 16)
          (ash (aref octets (+ pos 3)) 24)))

(defun %read-u64-le (octets pos)
  (logior (%read-u32-le octets pos)
          (ash (%read-u32-le octets (+ pos 4)) 32)))

(defun %decode-request-snapshot (octets)
  (let ((pos 0))
    (labels ((take-u8 ()
               (prog1 (aref octets pos) (incf pos 1)))
             (take-u16 ()
               (prog1 (%read-u16-le octets pos) (incf pos 2)))
             (take-u32 ()
               (prog1 (%read-u32-le octets pos) (incf pos 4)))
             (take-u64 ()
               (prog1 (%read-u64-le octets pos) (incf pos 8)))
             (take-bytes ()
               (let* ((len (take-u32))
                      (out (make-array len :element-type '(unsigned-byte 8))))
                 (replace out octets :start2 pos :end2 (+ pos len))
                 (incf pos len)
                 out))
             (take-str ()
               (let ((len (take-u32)))
                 (prog1 (babel:octets-to-string octets :start pos :end (+ pos len) :encoding :utf-8)
                   (incf pos len))))
             (take-pairs ()
               (let ((count (take-u32)))
                 (loop repeat count collect (cons (take-str) (take-str))))))
      (let* ((req-id (take-u64))
             (route-id (take-u32))
             (trace-hi (take-u64))
             (trace-lo (take-u64))
             (method (take-str))
             (path (take-str))
             (query (take-str))
             (csp-nonce (take-str))
             (locale-tag (take-str))
             (headers (take-pairs))
             (captures (take-pairs))
             (body (take-bytes))
             (server-port (take-u16))
             (is-websocket (not (zerop (take-u8))))
             (secure-transport (not (zerop (take-u8))))
             (remote-addr (take-str))
             (protocol (take-str)))
        (make-http-request-snapshot-info
         :request-id req-id :route-id route-id :method method :path path :query query
         :csp-nonce csp-nonce :locale-tag locale-tag
         :trace-id-hi trace-hi :trace-id-lo trace-lo
         :headers headers :captures captures :body body
         :server-port server-port :is-websocket is-websocket
         :secure-transport secure-transport :remote-addr remote-addr :protocol protocol)))))

(defun http-request-snapshot (runtime request-id &key (capacity 0))
  "Fetch entire active HTTP request (`head` + `headers` + `captures` + `body`) in ONE Rust FFI call."
  (multiple-value-bind (status octets)
      (call-with-resizable-out-decoded capacity nil
        (lambda (out-ptr out-cap out-len)
          (%http-request-snapshot runtime request-id out-ptr out-cap out-len)))
    (if (= status +mandrill-status-ok+)
        (values status (%decode-request-snapshot octets))
        (values status nil))))

(defun server-register-pipeline-stage (runtime phase order stage-name &key (key "") (value ""))
  (with-foreign-slices ((s-ptr s-len stage-name) (k-ptr k-len key) (v-ptr v-len value))
    (cffi:with-foreign-object (spec '(:struct mandrill-pipeline-stage-spec))
      (set-foreign-slots! spec mandrill-pipeline-stage-spec
        (phase phase) (order order)
        (:slice stage-name s-ptr s-len) (:slice key k-ptr k-len) (:slice value v-ptr v-len))
      (%server-register-pipeline-stage runtime spec))))

(defun server-start-listener (runtime addr)
  (with-utf8-foreign-slice (a-ptr a-len addr)
    (with-out-scalar (out-port :uint16)
      (%server-start-listener runtime a-ptr a-len out-port))))

(defun server-inject-synthetic-request (runtime method path &key (query "") headers body)
  (with-foreign-slices ((m-ptr m-len method) (p-ptr p-len path) (q-ptr q-len query) (b-ptr b-len body :bytes))
    (with-header-pairs (h-ptr h-count headers)
      (with-out-scalar (out-req-id :uint64)
        (%server-inject-synthetic-request
         runtime m-ptr m-len p-ptr p-len q-ptr q-len h-ptr h-count b-ptr b-len out-req-id)))))

(defun server-read-synthetic-response (runtime request-id
                                       &key (headers-capacity 0) (body-capacity 0) (body-as-string nil))
  "Read the settled synthetic HTTP response for REQUEST-ID via atomic two-phase sizing.
Returns `(values status http-status headers-text body)`."
  (cffi:with-foreign-object (out-http-status :uint16)
    (setf (cffi:mem-ref out-http-status :uint16) 0)
    (multiple-value-bind (status headers body)
        (call-with-two-resizable-outs
         (lambda (hdr-ptr hdr-cap hdr-len body-ptr body-cap body-len)
           (%server-read-synthetic-response
            runtime request-id out-http-status
            hdr-ptr hdr-cap hdr-len body-ptr body-cap body-len))
         :first-string t
         :second-string body-as-string
         :initial-cap1 headers-capacity
         :initial-cap2 body-capacity)
      (if (= status +mandrill-status-ok+)
          (values status (cffi:mem-ref out-http-status :uint16) headers body)
          (values status 0 nil nil)))))

(defun server-read-synthetic-response-packed (runtime request-id
                                              &key (headers-capacity 0) (body-capacity 0) (body-as-string nil))
  "Read a settled synthetic HTTP response with binary-packed headers via atomic two-phase sizing.
Returns `(values status http-status header-alist body)`."
  (cffi:with-foreign-object (out-http-status :uint16)
    (setf (cffi:mem-ref out-http-status :uint16) 0)
    (multiple-value-bind (status packed-hdrs body)
        (call-with-two-resizable-outs
         (lambda (h-ptr h-cap h-len b-ptr b-cap b-len)
           (%server-read-synthetic-response-packed
            runtime request-id out-http-status h-ptr h-cap h-len b-ptr b-cap b-len))
         :first-string nil
         :second-string body-as-string
         :initial-cap1 headers-capacity
         :initial-cap2 body-capacity)
      (if (= status +mandrill-status-ok+)
          (values status
                  (cffi:mem-ref out-http-status :uint16)
                  (unpack-header-pairs packed-hdrs)
                  body)
          (values status 0 nil nil)))))

(defun http-request-head (runtime request-id)
  (cffi:with-foreign-object (head-ptr '(:struct mandrill-http-request-head))
    (let ((status (%http-request-head runtime request-id head-ptr)))
      (if (= status +mandrill-status-ok+)
          (cffi:with-foreign-slots ((request-id route-id header-count trace-id-hi trace-id-lo)
                                    head-ptr (:struct mandrill-http-request-head))
            (values status
                    (make-http-request-head-info
                     :request-id request-id :route-id route-id :header-count header-count
                     :method (read-foreign-slot-string head-ptr 'mandrill-http-request-head 'method)
                     :path (read-foreign-slot-string head-ptr 'mandrill-http-request-head 'path)
                     :query (read-foreign-slot-string head-ptr 'mandrill-http-request-head 'query)
                     :csp-nonce (read-foreign-slot-string head-ptr 'mandrill-http-request-head 'csp-nonce)
                     :locale-tag (read-foreign-slot-string head-ptr 'mandrill-http-request-head 'locale-tag)
                     :trace-id-hi trace-id-hi :trace-id-lo trace-id-lo)))
          (values status nil)))))

(defun http-request-header (runtime request-id index &key (as-octets nil))
  (cffi:with-foreign-object (pair-ptr '(:struct mandrill-header-pair))
    (let ((status (%http-request-header runtime request-id index pair-ptr)))
      (if (= status +mandrill-status-ok+)
          (values status
                  (read-foreign-slot-string pair-ptr 'mandrill-header-pair 'name)
                  (if as-octets
                      (read-foreign-slot-octets pair-ptr 'mandrill-header-pair 'value)
                      (read-foreign-slot-string pair-ptr 'mandrill-header-pair 'value)))
          (values status nil nil)))))

(defun http-request-route-param (runtime request-id key &key (capacity 0))
  (with-utf8-foreign-slice (k-ptr k-len key)
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%http-request-route-param runtime request-id k-ptr k-len out-ptr out-cap out-len)))))

(defun http-request-body (runtime request-id &key (capacity 0) (as-string nil))
  (call-with-resizable-out-decoded capacity as-string
    (lambda (out-ptr out-cap out-len)
      (%http-request-body runtime request-id out-ptr out-cap out-len))))

(defun http-respond-bytes (runtime request-id status-code body &key headers (content-type "") (flags 0))
  (%with-http-response-head (head status-code flags headers content-type)
    (with-bytes-foreign-slice (b-ptr b-len body)
      (%http-respond-bytes runtime request-id head b-ptr b-len))))

(defun http-stream-begin (runtime request-id status-code
                          &key headers (content-type "") (flags +mandrill-response-flag-stream+))
  (%with-http-response-head (head status-code flags headers content-type)
    (%http-stream-begin runtime request-id head)))

(defun http-stream-push-chunk (runtime request-id chunk)
  (with-bytes-foreign-slice (c-ptr c-len chunk)
    (%http-stream-push-chunk runtime request-id c-ptr c-len)))

(defun http-stream-finish (runtime request-id) (%http-stream-finish runtime request-id))

(defun ws-send-text (runtime conn-id text)
  "Queue an outbound RFC 6455 UTF-8 text frame on upgraded WebSocket session CONN-ID."
  (with-utf8-foreign-slice (t-ptr t-len text)
    (%ws-send-text runtime conn-id t-ptr t-len)))

(defun ws-send-bytes (runtime conn-id octets)
  "Queue an outbound RFC 6455 binary frame on upgraded WebSocket session CONN-ID."
  (with-bytes-foreign-slice (d-ptr d-len octets)
    (%ws-send-bytes runtime conn-id d-ptr d-len)))

(defun ws-send-ping (runtime conn-id &optional octets)
  "Queue an outbound RFC 6455 Ping control frame (<= 125 bytes) on CONN-ID."
  (with-bytes-foreign-slice (d-ptr d-len (or octets (make-array 0 :element-type '(unsigned-byte 8))))
    (%ws-send-ping runtime conn-id d-ptr d-len)))

(defun ws-send-pong (runtime conn-id &optional octets)
  "Queue an outbound RFC 6455 Pong control frame (<= 125 bytes) on CONN-ID."
  (with-bytes-foreign-slice (d-ptr d-len (or octets (make-array 0 :element-type '(unsigned-byte 8))))
    (%ws-send-pong runtime conn-id d-ptr d-len)))

(defun ws-close (runtime conn-id close-code &optional (reason ""))
  "Queue an outbound RFC 6455 Close control frame (CLOSE-CODE + UTF-8 REASON) on CONN-ID."
  (with-utf8-foreign-slice (r-ptr r-len (or reason ""))
    (%ws-close runtime conn-id close-code r-ptr r-len)))

;; Phase R11 Server Policy Structs & 22 C-ABI Bindings -----------------------

(defstruct server-config
  "CL mirror of `MandrillServerConfig` populated with canonical defaults."
  (protocols +mandrill-http-proto-http1-and-2+ :type (unsigned-byte 32))
  (has-http1-limits nil :type boolean)
  (http1-max-headers 0 :type (integer 0 *))
  (http1-read-buffer-bytes 0 :type (integer 0 *))
  (has-http1-header-timeout nil :type boolean)
  (http1-header-timeout-ms 0 :type (unsigned-byte 64))
  (has-http2-limits nil :type boolean)
  (http2-max-header-list-bytes 0 :type (unsigned-byte 32))
  (http2-max-frame-bytes 0 :type (unsigned-byte 32))
  (http2-stream-window-bytes 0 :type (unsigned-byte 32))
  (http2-connection-window-bytes 0 :type (unsigned-byte 32))
  (http2-max-send-buffer-bytes 0 :type (integer 0 *))
  (has-http2-reset-limits nil :type boolean)
  (http2-pending-accept-resets 0 :type (integer 0 *))
  (http2-local-error-resets 0 :type (integer 0 *))
  (has-first-head-timeout nil :type boolean)
  (first-head-timeout-ms 0 :type (unsigned-byte 64))
  (has-idle-timeout nil :type boolean)
  (idle-timeout-ms 0 :type (unsigned-byte 64))
  (body-frames 64 :type (integer 0 *))
  (body-chunk-bytes 65536 :type (integer 0 *))
  (drain-timeout-ms 2000 :type (unsigned-byte 64))
  (has-response-limits nil :type boolean)
  (resp-head-fields 0 :type (integer 0 *))
  (resp-head-bytes 0 :type (integer 0 *))
  (resp-data-frame-bytes 0 :type (integer 0 *))
  (resp-trailer-fields 0 :type (integer 0 *))
  (resp-trailer-bytes 0 :type (integer 0 *))
  (has-overload-reply nil :type boolean)
  (overload-status 503 :type (unsigned-byte 16))
  (overload-body-preset +mandrill-overload-body-service-unavailable+ :type (unsigned-byte 32))
  (has-host-capacity nil :type boolean)
  (max-connections 0 :type (integer 0 *))
  (requests-per-connection 0 :type (integer 0 *))
  (children-per-connection 0 :type (integer 0 *))
  (terminal-origins 0 :type (integer 0 *))
  (has-request-queue nil :type boolean)
  (queue-capacity 0 :type (integer 0 *))
  (queue-waiters 0 :type (integer 0 *))
  (queue-wait-ms 0 :type (unsigned-byte 64))
  (enable-body-channels nil :type boolean)
  (enable-native-bytes-pool nil :type boolean)
  (enable-json-writer-pool nil :type boolean))

(defstruct ws-options
  "CL mirror of `MandrillWsOptions` populated with canonical defaults."
  (read-buffer-bytes 65536 :type (integer 0 *))
  (write-buffer-bytes 65536 :type (integer 0 *))
  (max-write-buffer-bytes 262144 :type (integer 0 *))
  (max-frame-bytes 65536 :type (integer 0 *))
  (max-message-bytes 65536 :type (integer 0 *))
  (receive-buffer-bytes 65536 :type (integer 0 *))
  (close-timeout-ms 2000 :type (unsigned-byte 64))
  (accept-unmasked-frames nil :type boolean)
  (protocols nil :type list))

(defstruct multipart-policy
  "CL mirror of `MandrillMultipartPolicy`."
  (body-bytes 10485760 :type (integer 0 *))
  (part-bytes 5242880 :type (integer 0 *))
  (header-bytes 8192 :type (integer 0 *))
  (max-headers 32 :type (integer 0 *))
  (parts 32 :type (integer 0 *))
  (field-bytes 65536 :type (integer 0 *))
  (memory-bytes 1048576 :type (integer 0 *)))

(defstruct sse-policy
  "CL mirror of `MandrillSsePolicy`."
  (frame-bytes 65536 :type (integer 0 *))
  (cursor-bytes 256 :type (integer 0 *)))

(defstruct multipart-part-info
  "Decoded part returned by `server-parse-multipart`."
  (name "" :type string)
  (filename "" :type string)
  (content-type "" :type string)
  (data (make-array 0 :element-type '(unsigned-byte 8)) :type (simple-array (unsigned-byte 8) (*))))

(def-rt-cfun "mandrill_server_configure" %server-configure
  ((runtime :pointer) (config :pointer)))

(def-rt-cfun "mandrill_server_current_config" %server-current-config
  ((runtime :pointer) (out-config :pointer)))

(def-rt-cfun "mandrill_server_configure_ws_options" %server-configure-ws-options
  ((runtime :pointer) (opts :pointer)))

(def-rt-cfun "mandrill_server_configure_multipart_policy" %server-configure-multipart-policy
  ((runtime :pointer) (policy :pointer)))

(def-rt-cfun "mandrill_server_configure_sse_policy" %server-configure-sse-policy
  ((runtime :pointer) (policy :pointer)))

(def-rt-cfun "mandrill_server_register_route_validators" %server-register-route-validators
  ((runtime :pointer) (route-id :uint32) (exists :uint32)
   (etag-ptr :pointer) (etag-len mandrill-usize)
   (has-last-modified :uint32) (last-modified-unix-secs :int64)))

(def-rt-cfun "mandrill_server_on_exit_count" %server-on-exit-count
  ((runtime :pointer) (out-count :pointer)))

(def-rt-cfun "mandrill_server_drain_on_exit_log" %server-drain-on-exit-log
  ((runtime :pointer) (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_http_respond_with_trailers" %http-respond-with-trailers
  ((runtime :pointer) (request-id :uint64) (head :pointer)
   (body-ptr :pointer) (body-len mandrill-usize)
   (trailers-ptr :pointer) (trailer-count mandrill-usize)))

(def-rt-cfun "mandrill_http_respond_with_cookies" %http-respond-with-cookies
  ((runtime :pointer) (request-id :uint64) (head :pointer)
   (body-ptr :pointer) (body-len mandrill-usize)
   (set-cookies-ptr :pointer) (set-cookie-count mandrill-usize)
   (delete-cookies-ptr :pointer) (delete-cookie-count mandrill-usize)))

(def-rt-cfun "mandrill_http_respond_file_path" %http-respond-file-path
  ((runtime :pointer) (request-id :uint64)
   (path-ptr :pointer) (path-len mandrill-usize)
   (ct-ptr :pointer) (ct-len mandrill-usize)
   (headers-ptr :pointer) (header-count mandrill-usize)))

(def-rt-cfun "mandrill_http_stream_finish_with_trailers" %http-stream-finish-with-trailers
  ((runtime :pointer) (request-id :uint64)
   (trailers-ptr :pointer) (trailer-count mandrill-usize)))

(def-rt-cfun "mandrill_server_validate_status" %server-validate-status
  ((kind :uint32) (code :uint16)))

(def-rt-cfun "mandrill_server_evaluate_validators" %server-evaluate-validators
  ((method-ptr :pointer) (method-len mandrill-usize)
   (exists :uint32)
   (etag-ptr :pointer) (etag-len mandrill-usize)
   (has-lm :uint32) (lm-secs :int64)
   (req-headers-ptr :pointer) (req-header-count mandrill-usize)
   (out-decision :pointer) (out-status :pointer)
   (out-headers-ptr :pointer) (out-headers-cap mandrill-usize) (out-headers-len :pointer)))

(def-rt-cfun "mandrill_server_negotiate_representation" %server-negotiate-representation
  ((method-ptr :pointer) (method-len mandrill-usize)
   (offers-ptr :pointer) (offer-count mandrill-usize)
   (req-headers-ptr :pointer) (req-header-count mandrill-usize)
   (out-matched :pointer) (out-index :pointer) (out-suppress-body :pointer)
   (out-ct-ptr :pointer) (out-ct-cap mandrill-usize) (out-ct-len :pointer)
   (out-lang-ptr :pointer) (out-lang-cap mandrill-usize) (out-lang-len :pointer)))

(def-rt-cfun "mandrill_server_encode_sse_record" %server-encode-sse-record
  ((policy :pointer)
   (has-event :uint32) (event-ptr :pointer) (event-len mandrill-usize)
   (has-id :uint32) (id-ptr :pointer) (id-len mandrill-usize)
   (has-retry :uint32) (retry-ms :uint64)
   (data-ptr :pointer) (data-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_server_extract_sse_cursor" %server-extract-sse-cursor
  ((policy :pointer)
   (req-headers-ptr :pointer) (req-header-count mandrill-usize)
   (out-found :pointer)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_server_format_http_problem" %server-format-http-problem
  ((status :uint16)
   (type-ptr :pointer) (type-len mandrill-usize)
   (title-ptr :pointer) (title-len mandrill-usize)
   (has-detail :uint32) (detail-ptr :pointer) (detail-len mandrill-usize)
   (has-instance :uint32) (instance-ptr :pointer) (instance-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_server_format_validation_problem" %server-format-validation-problem
  ((status :uint16)
   (title-ptr :pointer) (title-len mandrill-usize)
   (errors-ptr :pointer) (error-count mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_server_validate_set_cookie" %server-validate-set-cookie
  ((raw-ptr :pointer) (raw-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_server_format_deletion_cookie" %server-format-deletion-cookie
  ((name-ptr :pointer) (name-len mandrill-usize)
   (path-ptr :pointer) (path-len mandrill-usize)
   (has-domain :uint32) (domain-ptr :pointer) (domain-len mandrill-usize)
   (secure :uint32) (http-only :uint32)
   (has-same-site :uint32) (same-site-ptr :pointer) (same-site-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_server_resolve_byte_range" %server-resolve-byte-range
  ((has-range :uint32) (range-ptr :pointer) (range-len mandrill-usize)
   (has-if-range :uint32) (if-range-ptr :pointer) (if-range-len mandrill-usize)
   (has-etag :uint32) (etag-ptr :pointer) (etag-len mandrill-usize)
   (has-lm :uint32) (lm-secs :int64)
   (total-len :uint64)
   (out-kind :pointer) (out-start :pointer) (out-end :pointer)
   (out-cr-ptr :pointer) (out-cr-cap mandrill-usize) (out-cr-len :pointer)))

(def-rt-cfun "mandrill_server_parse_multipart" %server-parse-multipart
  ((runtime :pointer) (policy :pointer)
   (ct-ptr :pointer) (ct-len mandrill-usize)
   (body-ptr :pointer) (body-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(defun %write-server-config! (ptr cfg)
  (set-foreign-slots! ptr mandrill-server-config
    (protocols (server-config-protocols cfg))
    (has-http1-limits (if (server-config-has-http1-limits cfg) 1 0))
    (http1-max-headers (server-config-http1-max-headers cfg))
    (http1-read-buffer-bytes (server-config-http1-read-buffer-bytes cfg))
    (has-http1-header-timeout (if (server-config-has-http1-header-timeout cfg) 1 0))
    (http1-header-timeout-ms (server-config-http1-header-timeout-ms cfg))
    (has-http2-limits (if (server-config-has-http2-limits cfg) 1 0))
    (http2-max-header-list-bytes (server-config-http2-max-header-list-bytes cfg))
    (http2-max-frame-bytes (server-config-http2-max-frame-bytes cfg))
    (http2-stream-window-bytes (server-config-http2-stream-window-bytes cfg))
    (http2-connection-window-bytes (server-config-http2-connection-window-bytes cfg))
    (http2-max-send-buffer-bytes (server-config-http2-max-send-buffer-bytes cfg))
    (has-http2-reset-limits (if (server-config-has-http2-reset-limits cfg) 1 0))
    (http2-pending-accept-resets (server-config-http2-pending-accept-resets cfg))
    (http2-local-error-resets (server-config-http2-local-error-resets cfg))
    (has-first-head-timeout (if (server-config-has-first-head-timeout cfg) 1 0))
    (first-head-timeout-ms (server-config-first-head-timeout-ms cfg))
    (has-idle-timeout (if (server-config-has-idle-timeout cfg) 1 0))
    (idle-timeout-ms (server-config-idle-timeout-ms cfg))
    (body-frames (server-config-body-frames cfg))
    (body-chunk-bytes (server-config-body-chunk-bytes cfg))
    (drain-timeout-ms (server-config-drain-timeout-ms cfg))
    (has-response-limits (if (server-config-has-response-limits cfg) 1 0))
    (resp-head-fields (server-config-resp-head-fields cfg))
    (resp-head-bytes (server-config-resp-head-bytes cfg))
    (resp-data-frame-bytes (server-config-resp-data-frame-bytes cfg))
    (resp-trailer-fields (server-config-resp-trailer-fields cfg))
    (resp-trailer-bytes (server-config-resp-trailer-bytes cfg))
    (has-overload-reply (if (server-config-has-overload-reply cfg) 1 0))
    (overload-status (server-config-overload-status cfg))
    (pad0 0)
    (overload-body-preset (server-config-overload-body-preset cfg))
    (has-host-capacity (if (server-config-has-host-capacity cfg) 1 0))
    (max-connections (server-config-max-connections cfg))
    (requests-per-connection (server-config-requests-per-connection cfg))
    (children-per-connection (server-config-children-per-connection cfg))
    (terminal-origins (server-config-terminal-origins cfg))
    (has-request-queue (if (server-config-has-request-queue cfg) 1 0))
    (queue-capacity (server-config-queue-capacity cfg))
    (queue-waiters (server-config-queue-waiters cfg))
    (queue-wait-ms (server-config-queue-wait-ms cfg))
    (enable-body-channels (if (server-config-enable-body-channels cfg) 1 0))
    (enable-native-bytes-pool (if (server-config-enable-native-bytes-pool cfg) 1 0))
    (enable-json-writer-pool (if (server-config-enable-json-writer-pool cfg) 1 0))
    (pad1 0)))

(defun %read-server-config (ptr)
  (cffi:with-foreign-slots
      ((protocols has-http1-limits http1-max-headers http1-read-buffer-bytes
        has-http1-header-timeout http1-header-timeout-ms
        has-http2-limits http2-max-header-list-bytes http2-max-frame-bytes
        http2-stream-window-bytes http2-connection-window-bytes http2-max-send-buffer-bytes
        has-http2-reset-limits http2-pending-accept-resets http2-local-error-resets
        has-first-head-timeout first-head-timeout-ms has-idle-timeout idle-timeout-ms
        body-frames body-chunk-bytes drain-timeout-ms
        has-response-limits resp-head-fields resp-head-bytes
        resp-data-frame-bytes resp-trailer-fields resp-trailer-bytes
        has-overload-reply overload-status overload-body-preset
        has-host-capacity max-connections requests-per-connection
        children-per-connection terminal-origins
        has-request-queue queue-capacity queue-waiters queue-wait-ms
        enable-body-channels enable-native-bytes-pool enable-json-writer-pool)
       ptr (:struct mandrill-server-config))
    (make-server-config
     :protocols protocols
     :has-http1-limits (not (zerop has-http1-limits))
     :http1-max-headers http1-max-headers
     :http1-read-buffer-bytes http1-read-buffer-bytes
     :has-http1-header-timeout (not (zerop has-http1-header-timeout))
     :http1-header-timeout-ms http1-header-timeout-ms
     :has-http2-limits (not (zerop has-http2-limits))
     :http2-max-header-list-bytes http2-max-header-list-bytes
     :http2-max-frame-bytes http2-max-frame-bytes
     :http2-stream-window-bytes http2-stream-window-bytes
     :http2-connection-window-bytes http2-connection-window-bytes
     :http2-max-send-buffer-bytes http2-max-send-buffer-bytes
     :has-http2-reset-limits (not (zerop has-http2-reset-limits))
     :http2-pending-accept-resets http2-pending-accept-resets
     :http2-local-error-resets http2-local-error-resets
     :has-first-head-timeout (not (zerop has-first-head-timeout))
     :first-head-timeout-ms first-head-timeout-ms
     :has-idle-timeout (not (zerop has-idle-timeout))
     :idle-timeout-ms idle-timeout-ms
     :body-frames body-frames
     :body-chunk-bytes body-chunk-bytes
     :drain-timeout-ms drain-timeout-ms
     :has-response-limits (not (zerop has-response-limits))
     :resp-head-fields resp-head-fields
     :resp-head-bytes resp-head-bytes
     :resp-data-frame-bytes resp-data-frame-bytes
     :resp-trailer-fields resp-trailer-fields
     :resp-trailer-bytes resp-trailer-bytes
     :has-overload-reply (not (zerop has-overload-reply))
     :overload-status overload-status
     :overload-body-preset overload-body-preset
     :has-host-capacity (not (zerop has-host-capacity))
     :max-connections max-connections
     :requests-per-connection requests-per-connection
     :children-per-connection children-per-connection
     :terminal-origins terminal-origins
     :has-request-queue (not (zerop has-request-queue))
     :queue-capacity queue-capacity
     :queue-waiters queue-waiters
     :queue-wait-ms queue-wait-ms
     :enable-body-channels (not (zerop enable-body-channels))
     :enable-native-bytes-pool (not (zerop enable-native-bytes-pool))
     :enable-json-writer-pool (not (zerop enable-json-writer-pool)))))

(defmacro %with-multipart-policy ((var policy) &body body)
  (let ((p (gensym "MPOL")))
    `(let ((,p ,policy))
       (cffi:with-foreign-object (,var '(:struct mandrill-multipart-policy))
         (set-foreign-slots! ,var mandrill-multipart-policy
           (body-bytes (multipart-policy-body-bytes ,p))
           (part-bytes (multipart-policy-part-bytes ,p))
           (header-bytes (multipart-policy-header-bytes ,p))
           (max-headers (multipart-policy-max-headers ,p))
           (parts (multipart-policy-parts ,p))
           (field-bytes (multipart-policy-field-bytes ,p))
           (memory-bytes (multipart-policy-memory-bytes ,p)))
         ,@body))))

(defmacro %with-sse-policy ((var policy) &body body)
  (let ((p (gensym "SPOL")))
    `(let ((,p ,policy))
       (cffi:with-foreign-object (,var '(:struct mandrill-sse-policy))
         (set-foreign-slots! ,var mandrill-sse-policy
           (frame-bytes (sse-policy-frame-bytes ,p))
           (cursor-bytes (sse-policy-cursor-bytes ,p)))
         ,@body))))

(defun server-configure (runtime config)
  (cffi:with-foreign-object (raw '(:struct mandrill-server-config))
    (%write-server-config! raw config)
    (%server-configure runtime raw)))

(defun server-current-config (runtime)
  (cffi:with-foreign-object (out '(:struct mandrill-server-config))
    (let ((st (%server-current-config runtime out)))
      (if (= st +mandrill-status-ok+)
          (values st (%read-server-config out))
          (values st nil)))))

(defun server-configure-ws-options (runtime opts)
  (with-borrowed-slices (p-ptr p-count (ws-options-protocols opts))
    (cffi:with-foreign-object (raw '(:struct mandrill-ws-options))
      (set-foreign-slots! raw mandrill-ws-options
        (read-buffer-bytes (ws-options-read-buffer-bytes opts))
        (write-buffer-bytes (ws-options-write-buffer-bytes opts))
        (max-write-buffer-bytes (ws-options-max-write-buffer-bytes opts))
        (max-frame-bytes (ws-options-max-frame-bytes opts))
        (max-message-bytes (ws-options-max-message-bytes opts))
        (receive-buffer-bytes (ws-options-receive-buffer-bytes opts))
        (close-timeout-ms (ws-options-close-timeout-ms opts))
        (accept-unmasked-frames (if (ws-options-accept-unmasked-frames opts) 1 0))
        (protocol-count p-count)
        (protocols-ptr p-ptr))
      (%server-configure-ws-options runtime raw))))

(defun server-configure-multipart-policy (runtime policy)
  (%with-multipart-policy (raw policy)
    (%server-configure-multipart-policy runtime raw)))

(defun server-configure-sse-policy (runtime policy)
  (%with-sse-policy (raw policy)
    (%server-configure-sse-policy runtime raw)))

(defun server-register-route-validators (runtime route-id exists
                                         &key etag last-modified-unix-secs)
  (with-utf8-foreign-slice (e-ptr e-len (or etag ""))
    (%server-register-route-validators
     runtime route-id (if exists 1 0) e-ptr e-len
     (if last-modified-unix-secs 1 0) (or last-modified-unix-secs 0))))

(defun server-on-exit-count (runtime)
  (with-out-scalar (out-cnt :uint64)
    (%server-on-exit-count runtime out-cnt)))

(defun server-drain-on-exit-log (runtime &key (capacity 0))
  (call-with-resizable-out-string capacity
    (lambda (out-ptr out-cap out-len)
      (%server-drain-on-exit-log runtime out-ptr out-cap out-len))))

(defun http-respond-with-trailers (runtime request-id status-code body
                                   &key headers (content-type "") (flags 0) trailers)
  (%with-http-response-head (head status-code flags headers content-type)
    (with-bytes-foreign-slice (b-ptr b-len body)
      (with-header-pairs (t-ptr t-cnt trailers)
        (%http-respond-with-trailers runtime request-id head b-ptr b-len t-ptr t-cnt)))))

(defun http-respond-with-cookies (runtime request-id status-code body
                                  &key headers (content-type "") (flags 0)
                                       set-cookies delete-cookies)
  "Linearly settle REQUEST-ID with BODY plus validated SET-COOKIES and DELETE-COOKIES headers."
  (%with-http-response-head (head status-code flags headers content-type)
    (with-bytes-foreign-slice (b-ptr b-len body)
      (with-borrowed-slices (sc-ptr sc-cnt set-cookies)
        (with-borrowed-slices (dc-ptr dc-cnt delete-cookies)
          (%http-respond-with-cookies
           runtime request-id head b-ptr b-len sc-ptr sc-cnt dc-ptr dc-cnt))))))

(defun http-respond-file-path (runtime request-id path content-type &key headers)
  (with-foreign-slices ((p-ptr p-len path) (ct-ptr ct-len (or content-type "")))
    (with-header-pairs (h-ptr h-cnt headers)
      (%http-respond-file-path runtime request-id p-ptr p-len ct-ptr ct-len h-ptr h-cnt))))

(defun http-stream-finish-with-trailers (runtime request-id &key trailers)
  (with-header-pairs (t-ptr t-cnt trailers)
    (%http-stream-finish-with-trailers runtime request-id t-ptr t-cnt)))

(defun server-validate-status (kind code)
  (%server-validate-status kind code))

(defun server-evaluate-validators (method exists req-headers
                                   &key etag last-modified-secs (capacity 0))
  "Returns `(values status decision http-status headers-text)`."
  (with-foreign-slices ((m-ptr m-len method) (e-ptr e-len (or etag "")))
    (with-header-pairs (h-ptr h-cnt req-headers)
      (cffi:with-foreign-objects ((out-dec :uint32) (out-st :uint16))
        (setf (cffi:mem-ref out-dec :uint32) 0
              (cffi:mem-ref out-st :uint16) 0)
        (multiple-value-bind (status hdrs-text)
            (call-with-resizable-out-string capacity
              (lambda (out-ptr out-cap out-len)
                (%server-evaluate-validators
                 m-ptr m-len (if exists 1 0) e-ptr e-len
                 (if last-modified-secs 1 0) (or last-modified-secs 0)
                 h-ptr h-cnt out-dec out-st out-ptr out-cap out-len)))
          (if (= status +mandrill-status-ok+)
              (values status (cffi:mem-ref out-dec :uint32) (cffi:mem-ref out-st :uint16) hdrs-text)
              (values status 0 0 nil)))))))

(defun server-negotiate-representation (method offers req-headers
                                        &key (ct-capacity 0) (lang-capacity 0))
  "Returns `(values status matched-p index suppress-body-p content-type content-language)`."
  (with-utf8-foreign-slice (m-ptr m-len method)
    (with-header-pairs (o-ptr o-cnt offers)
      (with-header-pairs (h-ptr h-cnt req-headers)
        (cffi:with-foreign-objects ((out-m :uint32) (out-idx 'mandrill-usize) (out-sup :uint32))
          (setf (cffi:mem-ref out-m :uint32) 0
                (cffi:mem-ref out-idx 'mandrill-usize) 0
                (cffi:mem-ref out-sup :uint32) 0)
          (multiple-value-bind (status ct lang)
              (call-with-two-resizable-outs
               (lambda (ct-ptr ct-cap ct-len lang-ptr lang-cap lang-len)
                 (%server-negotiate-representation
                  m-ptr m-len o-ptr o-cnt h-ptr h-cnt
                  out-m out-idx out-sup
                  ct-ptr ct-cap ct-len lang-ptr lang-cap lang-len))
               :first-string t :second-string t
               :initial-cap1 ct-capacity :initial-cap2 lang-capacity)
            (if (= status +mandrill-status-ok+)
                (values status
                        (not (zerop (cffi:mem-ref out-m :uint32)))
                        (cffi:mem-ref out-idx 'mandrill-usize)
                        (not (zerop (cffi:mem-ref out-sup :uint32)))
                        ct lang)
                (values status nil 0 nil nil nil))))))))

(defun server-encode-sse-record (policy data &key event id retry-ms (capacity 0) (as-string nil))
  (%with-sse-policy (raw-pol policy)
    (with-foreign-slices ((e-ptr e-len (or event ""))
                          (i-ptr i-len (or id ""))
                          (d-ptr d-len (or data "")))
      (call-with-resizable-out-decoded capacity as-string
        (lambda (out-ptr out-cap out-len)
          (%server-encode-sse-record
           raw-pol
           (if event 1 0) e-ptr e-len
           (if id 1 0) i-ptr i-len
           (if retry-ms 1 0) (or retry-ms 0)
           d-ptr d-len out-ptr out-cap out-len))))))

(defun server-extract-sse-cursor (policy req-headers &key (capacity 0))
  "Returns `(values status found-p cursor-or-nil)`."
  (%with-sse-policy (raw-pol policy)
    (with-header-pairs (h-ptr h-cnt req-headers)
      (cffi:with-foreign-object (out-found :uint32)
        (setf (cffi:mem-ref out-found :uint32) 0)
        (multiple-value-bind (status cursor)
            (call-with-resizable-out-string capacity
              (lambda (out-ptr out-cap out-len)
                (%server-extract-sse-cursor raw-pol h-ptr h-cnt out-found out-ptr out-cap out-len)))
          (if (= status +mandrill-status-ok+)
              (let ((found-p (not (zerop (cffi:mem-ref out-found :uint32)))))
                (values status found-p (if found-p cursor nil)))
              (values status nil nil)))))))

(defun server-format-http-problem (status type-uri title
                                   &key detail instance (capacity 0) (as-string t))
  (with-foreign-slices ((t-ptr t-len type-uri)
                        (ti-ptr ti-len title)
                        (d-ptr d-len (or detail ""))
                        (in-ptr in-len (or instance "")))
    (call-with-resizable-out-decoded capacity as-string
      (lambda (out-ptr out-cap out-len)
        (%server-format-http-problem
         status t-ptr t-len ti-ptr ti-len
         (if detail 1 0) d-ptr d-len
         (if instance 1 0) in-ptr in-len
         out-ptr out-cap out-len)))))

(defun server-format-validation-problem (status title errors &key (capacity 0) (as-string t))
  (with-utf8-foreign-slice (ti-ptr ti-len title)
    (with-header-pairs (e-ptr e-cnt errors)
      (call-with-resizable-out-decoded capacity as-string
        (lambda (out-ptr out-cap out-len)
          (%server-format-validation-problem status ti-ptr ti-len e-ptr e-cnt out-ptr out-cap out-len))))))

(defun server-validate-set-cookie (raw &key (capacity 0))
  (with-utf8-foreign-slice (r-ptr r-len raw)
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%server-validate-set-cookie r-ptr r-len out-ptr out-cap out-len)))))

(defun server-format-deletion-cookie (name path &key domain (secure t) (http-only t) same-site (capacity 0))
  (with-foreign-slices ((n-ptr n-len name)
                        (p-ptr p-len path)
                        (d-ptr d-len (or domain ""))
                        (s-ptr s-len (or same-site "")))
    (call-with-resizable-out-string capacity
      (lambda (out-ptr out-cap out-len)
        (%server-format-deletion-cookie
         n-ptr n-len p-ptr p-len
         (if domain 1 0) d-ptr d-len
         (if secure 1 0) (if http-only 1 0)
         (if same-site 1 0) s-ptr s-len
         out-ptr out-cap out-len)))))

(defun server-resolve-byte-range (total-len &key range if-range etag last-modified-secs (capacity 0))
  "Returns `(values status kind start end content-range)`."
  (with-foreign-slices ((r-ptr r-len (or range ""))
                        (ir-ptr ir-len (or if-range ""))
                        (e-ptr e-len (or etag "")))
    (cffi:with-foreign-objects ((out-kind :uint32) (out-start :uint64) (out-end :uint64))
      (setf (cffi:mem-ref out-kind :uint32) 0
            (cffi:mem-ref out-start :uint64) 0
            (cffi:mem-ref out-end :uint64) 0)
      (multiple-value-bind (status content-range)
          (call-with-resizable-out-string capacity
            (lambda (out-ptr out-cap out-len)
              (%server-resolve-byte-range
               (if range 1 0) r-ptr r-len
               (if if-range 1 0) ir-ptr ir-len
               (if etag 1 0) e-ptr e-len
               (if last-modified-secs 1 0) (or last-modified-secs 0)
               total-len out-kind out-start out-end out-ptr out-cap out-len)))
        (if (= status +mandrill-status-ok+)
            (values status
                    (cffi:mem-ref out-kind :uint32)
                    (cffi:mem-ref out-start :uint64)
                    (cffi:mem-ref out-end :uint64)
                    content-range)
            (values status 0 0 0 nil))))))

(defun %decode-multipart-parts (octets)
  (let ((total (length octets))
        (pos 0))
    (labels ((take-u32 ()
               (prog1 (%read-u32-le-checked octets pos total) (incf pos 4)))
             (take-bytes ()
               (let ((len (take-u32)))
                 (when (> (+ pos len) total)
                   (error "Truncated multipart part bytes: need ~D at offset ~D (len ~D)" len pos total))
                 (let ((out (make-array len :element-type '(unsigned-byte 8))))
                   (replace out octets :start2 pos :end2 (+ pos len))
                   (incf pos len)
                   out)))
             (take-str ()
               (let ((len (take-u32)))
                 (when (> (+ pos len) total)
                   (error "Truncated multipart part string: need ~D at offset ~D (len ~D)" len pos total))
                 (prog1 (babel:octets-to-string octets :start pos :end (+ pos len) :encoding :utf-8)
                   (incf pos len)))))
      (let ((count (take-u32)))
        (loop repeat count
              collect (make-multipart-part-info
                       :name (take-str)
                       :filename (take-str)
                       :content-type (take-str)
                       :data (take-bytes)))))))

(defun server-parse-multipart (runtime policy content-type body &key (capacity 0))
  "Parse `multipart/form-data` payload under POLICY and return `(values status parts-list)`."
  (%with-multipart-policy (raw-pol policy)
    (with-foreign-slices ((ct-ptr ct-len content-type)
                          (b-ptr b-len body :bytes))
      (multiple-value-bind (status octets)
          (call-with-resizable-out-bytes capacity
            (lambda (out-ptr out-cap out-len)
              (%server-parse-multipart runtime raw-pol ct-ptr ct-len b-ptr b-len out-ptr out-cap out-len)))
        (if (= status +mandrill-status-ok+)
            (values status (%decode-multipart-parts octets))
            (values status nil))))))
