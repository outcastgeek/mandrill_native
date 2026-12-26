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
