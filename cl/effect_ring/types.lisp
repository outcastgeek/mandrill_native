;;;; cl/effect_ring/types.lisp
;;;;
;;;; Core Ring Spec 1.5.1 types in Coalton 0.2 over `Effect :r :e :a`:
;;;; - `RingEnv` (all workspace capabilities in `R`)
;;;; - `RingError` + `IntoRingError` + transparent `LiftRing` / `IntoRingReturn`
;;;; - `RingScheme` (`:http`, `:https`, `:ws`, `:wss`)
;;;; - `RingKey :a` + `def-ring-key` (typed namespaced extension keys on `RingRequest`)
;;;; - `WsSocket`, `WsListener :r`, `WsUpgradeSpec :r` (Ring SPEC §3)
;;;; - `SseEvent`, `SseWriter :r`, `SseSpec :r` (Fast-Twitch & Datastar v1 SSE)
;;;; - `RingRequest` (Ring SPEC §1.4 immutable request map with header normalization)
;;;; - `RingBody :r` (closed ADT for Ring SPEC §1.6 + §3.1 + Rust zero-copy sinks)
;;;; - `RingResponse :r` (Ring SPEC §1.5 immutable response map)

(cl:in-package #:effect-ring-internal)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defvar *ring-ext-keys* (make-hash-table :test 'eq)
    "Compile-time registry mapping keyword -> key-symbol (of Coalton type `RingKey :a`).")

  (defun register-ring-ext-key (kw key-sym)
    (unless (keywordp kw)
      (error "def-ring-key expects a keyword tag, got ~S" kw))
    (setf (gethash kw *ring-ext-keys*) key-sym)
    kw)

  (defun lookup-ring-ext-key (kw)
    (gethash kw *ring-ext-keys*))

  (defun ring-key->string (k)
    "Canonicalize keyword or string to lowercase string (preserving namespace prefix for `foo/bar`)."
    (cond
      ((stringp k) k)
      ((keywordp k) (string-downcase (symbol-name k)))
      ((symbolp k) (string-downcase (symbol-name k)))
      (t (error "Expected keyword, symbol, or string key, got ~S" k))))

  (defun ring-header-key->string (k)
    "Canonicalize Ring header name to lowercase string per Ring SPEC §1.4 & §1.5."
    (cond
      ((stringp k) (string-downcase k))
      ((keywordp k) (string-downcase (symbol-name k)))
      ((symbolp k) (string-downcase (symbol-name k)))
      (t (error "Expected header name keyword or string, got ~S" k)))))

(cl:in-package #:effect-ring)

;;; 1. Unified Ring Capability Environment (`RingEnv`) ------------------------

(eff:def-record RingEnv (:prefix "ring-env" :make %make-ring-env)
  (:runtime        eff:RuntimeHandle)
  (:cancellation   eff:CancellationToken)
  (:locale-default :string))

(eff:def-capability-instances RingEnv :capabilities :all :rt .runtime :cancel .cancellation)

(cl:defmacro ring-env (cl:&rest opts)
  "Data-driven Clojure/Malli builder for `RingEnv`:
     (ring:ring-env :runtime rt :cancellation tok :locale \"en-US\")"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "ring:ring-env requires an even keyword plist, got ~S" opts))
  (cl:let ((rt-expr cl:nil) (cancel-expr cl:nil) (loc-expr "en-US"))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:runtime      (cl:setf rt-expr v))
        (:cancellation (cl:setf cancel-expr v))
        (:locale       (cl:setf loc-expr (cl:if (cl:keywordp v) (web:canonicalize-bcp47-keyword v) v)))
        (cl:otherwise  (cl:error "Unknown ring:ring-env option ~S (allowed: :runtime :cancellation :locale)" k))))
    (cl:unless rt-expr     (cl:error "ring:ring-env requires :runtime"))
    (cl:unless cancel-expr (cl:error "ring:ring-env requires :cancellation"))
    `(%make-ring-env ,rt-expr ,cancel-expr ,loc-expr)))

;;; 2. Ring Scheme & Ring Error ADT + Transparent Auto-Lifting ----------------

(eff:def-enum RingScheme (:prefix ring-scheme :json cl:nil :sql cl:nil :html cl:nil)
  (SchemeHttp  :http)
  (SchemeHttps :https)
  (SchemeWs    :ws)
  (SchemeWss   :wss))

(coalton-toplevel

  (derive Eq)
  (define-type RingError
    (RingBadRequest String)
    (RingUnauthorized String)
    (RingForbidden String)
    (RingNotFound String)
    (RingMethodNotAllowed String)
    (RingConflict String)
    (RingPayloadTooLarge String)
    (RingUnsupportedMediaType String)
    (RingUnprocessableEntity String)
    (RingTooManyRequests String)
    (RingInternalServerError String)
    (RingServiceUnavailable String)
    (RingRedirect U16 String)
    (RingCustomError U16 String))

  (declare status-code->ring-error (I32 * String -> RingError))
  (define (status-code->ring-error code msg)
    "Map a canonical `MandrillStatus` wire status code and message into a typed `RingError`."
    (cond
      ((or (== code (lisp (-> I32) () rt:+mandrill-status-invalid-arg+))
           (== code (lisp (-> I32) () rt:+mandrill-status-protocol-error+)))
       (RingBadRequest msg))
      ((== code (lisp (-> I32) () rt:+mandrill-status-unauthorized+))
       (RingUnauthorized msg))
      ((== code (lisp (-> I32) () rt:+mandrill-status-forbidden+))
       (RingForbidden msg))
      ((== code (lisp (-> I32) () rt:+mandrill-status-not-found+))
       (RingNotFound msg))
      ((== code (lisp (-> I32) () rt:+mandrill-status-conflict+))
       (RingConflict msg))
      ((== code (lisp (-> I32) () rt:+mandrill-status-memory-underbudget+))
       (RingPayloadTooLarge msg))
      ((or (== code (lisp (-> I32) () rt:+mandrill-status-no-slot+))
           (== code (lisp (-> I32) () rt:+mandrill-status-closed+))
           (== code (lisp (-> I32) () rt:+mandrill-status-timeout+))
           (== code (lisp (-> I32) () rt:+mandrill-status-cancelled+))
           (== code (lisp (-> I32) () rt:+mandrill-status-io-error+))
           (== code (lisp (-> I32) () rt:+mandrill-status-subsystem-disabled+)))
       (RingServiceUnavailable msg))
      (True
       (RingInternalServerError msg))))

  (declare ring-error-status (RingError -> U16))
  (define (ring-error-status err)
    (match err
      ((RingBadRequest _)           400)
      ((RingUnauthorized _)         401)
      ((RingForbidden _)            403)
      ((RingNotFound _)             404)
      ((RingMethodNotAllowed _)     405)
      ((RingConflict _)             409)
      ((RingPayloadTooLarge _)      413)
      ((RingUnsupportedMediaType _) 415)
      ((RingUnprocessableEntity _)  422)
      ((RingTooManyRequests _)      429)
      ((RingInternalServerError _)  500)
      ((RingServiceUnavailable _)   503)
      ((RingRedirect code _)        code)
      ((RingCustomError code _)     code)))

  (declare ring-error-message (RingError -> String))
  (define (ring-error-message err)
    (match err
      ((RingBadRequest m)           m)
      ((RingUnauthorized m)         m)
      ((RingForbidden m)            m)
      ((RingNotFound m)             m)
      ((RingMethodNotAllowed m)     m)
      ((RingConflict m)             m)
      ((RingPayloadTooLarge m)      m)
      ((RingUnsupportedMediaType m) m)
      ((RingUnprocessableEntity m)  m)
      ((RingTooManyRequests m)      m)
      ((RingInternalServerError m)  m)
      ((RingServiceUnavailable m)   m)
      ((RingRedirect _ loc)         loc)
      ((RingCustomError _ m)        m)))

  (declare ring-error-location (RingError -> (Optional String)))
  (define (ring-error-location err)
    (match err
      ((RingRedirect _ loc) (Some loc))
      (_ None)))

  (define-instance (eff:HasErrorMessage RingError)
    (define (eff:error-message e) (ring-error-message e)))

  ;; Polymorphic `IntoRingError` & Transparent `LiftRing` ---------------------

  (define-class (IntoRingError :e)
    (into-ring-error (:e -> RingError)))

  (define-instance (IntoRingError RingError)
    (define (into-ring-error e) e))

  (define-instance (IntoRingError srv:ServerError)
    (define (into-ring-error e)
      (status-code->ring-error (srv:server-error->status e) (srv:server-error-message e))))

  (define-instance (IntoRingError web:WebError)
    (define (into-ring-error e)
      (status-code->ring-error (web:web-error->status e) (web:web-error-message e))))

  (define-instance (IntoRingError id:IdentityError)
    (define (into-ring-error e)
      (status-code->ring-error (id:identity-error->status e) (id:identity-error-message e))))

  (define-instance (IntoRingError html:HtmlError)
    (define (into-ring-error e)
      (status-code->ring-error (html:html-error->status e) (html:html-error-message e))))

  (define-instance (IntoRingError eff:RuntimeError)
    (define (into-ring-error e)
      (status-code->ring-error (eff:runtime-error->status e) (eff:runtime-error-message e))))

  (define-instance (IntoRingError eff:SchemaError)
    (define (into-ring-error e)
      (RingBadRequest (eff:schema-error-first-message e))))

  (define-instance (IntoRingError String)
    (define (into-ring-error s)
      (RingBadRequest s)))

  (define-class (FromRingError :e)
    (from-ring-error (RingError -> :e)))

  (define-instance (FromRingError RingError)
    (define (from-ring-error e) e))

  (declare lift-ring (IntoRingError :e => (eff:Effect :r :e :a) -> (eff:Effect :r RingError :a)))
  (define (lift-ring eff-op)
    "Lift any subsystem `Effect :r :e :a` into `(Effect :r RingError :a)` via `IntoRingError`."
    (eff:eff-map-error into-ring-error eff-op))

  (declare or-404 ((Optional :a) * String -> (eff:Effect :r RingError :a)))
  (define (or-404 opt msg)
    (match opt
      ((Some v) (eff:eff-succeed v))
      ((None)   (eff:eff-fail (RingNotFound msg)))))

  (declare or-400 ((Result :e :a) -> (eff:Effect :r RingError :a)))
  (define (or-400 res)
    (match res
      ((Ok v)  (eff:eff-succeed v))
      ((Err _) (eff:eff-fail (RingBadRequest "bad_request")))))

  ;; 3. Typed Namespaced Extension Keys (`RingKey :a`) ------------------------

  (define-type (RingKey :a) (%RingKey String))

  (declare make-ring-key (String -> (RingKey :a)))
  (define (make-ring-key name) (%RingKey name))

  (declare ring-key-name ((RingKey :a) -> String))
  (define (ring-key-name k) (match k ((%RingKey s) s))))

(rt:defmacro! def-ring-key (sym kw type-spec cl:&key (export :auto))
  "Define a statically typed Ring extension key `SYM :: (RingKey TYPE)` bound to keyword `KW`
   so `(get req KW)` / `(assoc req KW val)` / `(dissoc req KW)` are statically typechecked."
  (cl:unless (cl:and (cl:symbolp sym) (cl:keywordp kw))
    (cl:error "def-ring-key expects `(def-ring-key +key-name+ :keyword Type)`, got ~S ~S" sym kw))
  (cl:let ((resolved-ty (rt:resolve-type-spec type-spec))
           (key-str (ri:ring-key->string kw)))
    (ri:register-ring-ext-key kw sym)
    (rt:maybe-wrap-export
     export (cl:list sym)
     `(cl:progn
        (cl:eval-when (:compile-toplevel :load-toplevel :execute)
          (ri:register-ring-ext-key ,kw ',sym))
        (coalton:coalton-toplevel
          (coalton:declare ,sym (RingKey ,resolved-ty))
          (coalton:define ,sym (make-ring-key ,key-str)))))))

;;; 4. Ring SPEC §3 WebSocket & SSE Core Types --------------------------------

(eff:def-record WsSocket (:prefix ws :make %make-ws-socket)
  (:ws-conn-id     :u64            :accessor ws-conn-id)
  (:ws-open-ref    (eff:Ref :bool) :accessor %ws-open-ref)
  (:ws-subprotocol (:opt :string)  :accessor ws-subprotocol))

(eff:def-record (WsListener :r) (:prefix ws-listener :make %make-ws-listener)
  (:on-open    (:opt (WsSocket -> (eff:Effect :r RingError Unit))))
  (:on-message (:opt (WsSocket * String -> (eff:Effect :r RingError Unit))))
  (:on-bytes   (:opt (WsSocket * eff:Octets -> (eff:Effect :r RingError Unit))))
  (:on-ping    (:opt (WsSocket * eff:Octets -> (eff:Effect :r RingError Unit))))
  (:on-pong    (:opt (WsSocket * eff:Octets -> (eff:Effect :r RingError Unit))))
  (:on-error   (:opt (WsSocket * RingError -> (eff:Effect :r RingError Unit))))
  (:on-close   (:opt (WsSocket * U16 * String -> (eff:Effect :r RingError Unit)))))

(eff:def-record (WsUpgradeSpec :r) (:prefix ws-upgrade :make make-ws-upgrade-spec)
  (:listener (WsListener :r))
  (:protocol (:opt :string)))

(eff:def-record SseEvent (:prefix sse-event :make %make-sse-event)
  (:name  (:opt :string))
  (:id    (:opt :string))
  (:retry (:opt :u32))
  (:data  :string))

(eff:def-record (SseWriter :r) (:prefix %sse-writer :make %make-sse-writer :accessors cl:nil)
  (:push (eff:Octets -> (eff:Effect :r srv:ServerError Unit))))

(eff:def-record (SseSpec :r) (:prefix sse-spec :make make-sse-spec)
  (:run ((SseWriter :r) -> (eff:Effect :r RingError Unit))))

;;; 5. Ring SPEC §1.4 Immutable `RingRequest` ---------------------------------

(eff:def-record RingRequest (:prefix req :make %make-ring-request-raw)
  (:server-port  :u16                 :accessor req-server-port  :with req-with-server-port)
  (:server-name  :string              :accessor req-server-name  :with req-with-server-name)
  (:remote-addr  :string              :accessor req-remote-addr  :with req-with-remote-addr)
  (:uri          :string              :accessor req-uri          :with req-with-uri)
  (:query-string (:opt :string)       :accessor req-query-string)
  (:scheme       RingScheme           :accessor req-scheme       :with req-with-scheme)
  (:method       srv:ServerMethod     :accessor req-method       :with req-with-method)
  (:protocol     :string              :accessor req-protocol)
  (:headers      (:list srv:HeaderPair) :accessor %req-headers   :with req-with-headers)
  (:body         :octets              :accessor %req-body        :with req-with-body)
  (:request-id   :u64                 :accessor req-request-id)
  (:route-id     :u32                 :accessor req-route-id)
  (:is-websocket :bool                :accessor req-is-websocket)
  (:csp-nonce    :string              :accessor req-csp-nonce)
  (:locale       :string              :accessor req-locale       :with req-with-locale)
  (:trace-id-hi  :u64                 :accessor req-trace-id-hi)
  (:trace-id-lo  :u64                 :accessor req-trace-id-lo)
  (:path-params  eff:Params           :accessor req-path-params  :with req-with-path-params)
  (:query-params eff:Params           :accessor req-query-params :with req-with-query-params)
  (:form-params  eff:Params           :accessor req-form-params  :with req-with-form-params)
  (:body-params  eff:Params           :accessor %req-body-params :with req-with-body-params)
  (:params       eff:Params           :accessor req-params       :with req-with-params)
  (:cookies      eff:Params           :accessor req-cookies      :with req-with-cookies)
  (:ext          (:list (:tuple :string :raw)) :accessor req-ext :with %req-with-ext))

(coalton-toplevel

  ;; Ring SPEC §1.4 Header Normalization (lowercased; duplicate joining: `;` for cookie, `,` otherwise)

  (declare %upsert-normalized-header (String * String * (List srv:HeaderPair) -> (List srv:HeaderPair)))
  (define (%upsert-normalized-header lower-name val acc)
    (match acc
      ((Nil) (singleton (srv:make-header-pair lower-name val)))
      ((Cons pair rest)
       (if (== (srv:header-pair-name pair) lower-name)
           (let ((sep (if (== lower-name "cookie") "; " ",")))
             (Cons (srv:make-header-pair lower-name (eff:cat (srv:header-pair-value pair) sep val))
                   rest))
           (Cons pair (%upsert-normalized-header lower-name val rest))))))

  (declare %normalize-headers-loop ((List srv:HeaderPair) * (List srv:HeaderPair) -> (List srv:HeaderPair)))
  (define (%normalize-headers-loop hdrs acc)
    (match hdrs
      ((Nil) acc)
      ((Cons pair rest)
       (%normalize-headers-loop
        rest
        (%upsert-normalized-header (str:downcase (srv:header-pair-name pair))
                                   (srv:header-pair-value pair)
                                   acc)))))

  (declare normalize-ring-request-headers ((List srv:HeaderPair) -> (List srv:HeaderPair)))
  (define (normalize-ring-request-headers hdrs)
    "Normalize request headers per Ring SPEC §1.4 (lowercase names; join duplicates with `; ` for cookie and `,` otherwise)."
    (%normalize-headers-loop hdrs Nil))

  (declare %find-header-exact (String * (List srv:HeaderPair) -> (Optional String)))
  (define (%find-header-exact target-lower hdrs)
    (match hdrs
      ((Nil) None)
      ((Cons pair rest)
       (if (== (str:downcase (srv:header-pair-name pair)) target-lower)
           (Some (srv:header-pair-value pair))
           (%find-header-exact target-lower rest)))))

  (declare %extract-server-name ((List srv:HeaderPair) -> String))
  (define (%extract-server-name hdrs)
    (match (%find-header-exact "host" hdrs)
      ((None) "localhost")
      ((Some raw-host)
       (lisp (-> String) (raw-host)
         (cl:let ((trimmed (cl:string-trim '(#\Space #\Tab) raw-host)))
           (cl:cond
             ((cl:zerop (cl:length trimmed)) "localhost")
             ((cl:char= (cl:char trimmed 0) #\[)
              (cl:let ((rb (cl:position #\] trimmed)))
                (cl:if rb (cl:subseq trimmed 0 (cl:1+ rb)) trimmed)))
             (cl:t
              (cl:let ((colon (cl:position #\: trimmed)))
                (cl:if colon (cl:subseq trimmed 0 colon) trimmed)))))))))

  (declare %make-ring-request
           (U16 * String * String * String * (Optional String) * RingScheme * srv:ServerMethod
            * String * (List srv:HeaderPair) * eff:Octets * U64 * U32 * Boolean
            * String * String * U64 * U64 * eff:Params
            -> RingRequest))
  (define (%make-ring-request server-port server-name remote-addr uri query-string scheme method
                              protocol headers body request-id route-id is-websocket
                              csp-nonce locale trace-id-hi trace-id-lo path-params)
    (let* ((norm-hdrs (normalize-ring-request-headers headers))
           (eff-host  (if (eff:non-empty? server-name) server-name (%extract-server-name norm-hdrs))))
      (%make-ring-request-raw
       server-port eff-host remote-addr uri query-string scheme method protocol
       norm-hdrs body request-id route-id is-websocket csp-nonce locale trace-id-hi trace-id-lo
       path-params (eff:params-empty) (eff:params-empty) (eff:params-empty)
       path-params (eff:params-empty) Nil)))

  (declare req-body-string (RingRequest -> (Result String String)))
  (define (req-body-string r) (eff:octets->string (.body r)))

  (declare req-cookie (RingRequest * String -> (Optional String)))
  (define (req-cookie req cookie-name)
    "Look up RFC 6265 cookie `cookie-name` via Rust `srv:server-cookie-get`."
    (match (%find-header-exact "cookie" (.headers req))
      ((None) None)
      ((Some raw) (srv:server-cookie-get raw cookie-name))))

  ;; Typed Extension Map Operations (`RingKey :a` on `RingRequest`) -----------

  (declare %ext-lookup (String * (List (Tuple String eff:RawVal)) -> (Optional eff:RawVal)))
  (define (%ext-lookup key xs)
    (match xs
      ((Nil) None)
      ((Cons (Tuple k v) rest) (if (== k key) (Some v) (%ext-lookup key rest)))))

  (declare %ext-upsert (String * eff:RawVal * (List (Tuple String eff:RawVal)) -> (List (Tuple String eff:RawVal))))
  (define (%ext-upsert key val xs)
    (match xs
      ((Nil) (singleton (Tuple key val)))
      ((Cons (Tuple k v) rest)
       (if (== k key)
           (Cons (Tuple key val) rest)
           (Cons (Tuple k v) (%ext-upsert key val rest))))))

  (declare %ext-remove (String * (List (Tuple String eff:RawVal)) -> (List (Tuple String eff:RawVal))))
  (define (%ext-remove key xs)
    (match xs
      ((Nil) Nil)
      ((Cons (Tuple k v) rest)
       (if (== k key)
           (%ext-remove key rest)
           (Cons (Tuple k v) (%ext-remove key rest))))))

  (declare req-ext-get ((RingKey :a) * RingRequest -> (Optional :a)))
  (define (req-ext-get key req)
    (match (%ext-lookup (ring-key-name key) (.ext req))
      ((None)     None)
      ((Some raw) (Some (lisp (-> :a) (raw) raw)))))

  (declare req-ext-assoc ((RingKey :a) * :a * RingRequest -> RingRequest))
  (define (req-ext-assoc key val req)
    (%req-with-ext req (%ext-upsert (ring-key-name key) (lisp (-> eff:RawVal) (val) val) (.ext req))))

  (declare req-ext-dissoc ((RingKey :a) * RingRequest -> RingRequest))
  (define (req-ext-dissoc key req)
    (%req-with-ext req (%ext-remove (ring-key-name key) (.ext req))))

  ;; 6. Ring SPEC §1.5 & §1.6 `RingBody :r` & `RingResponse :r` ---------------

  (define-type (RingBody :r)
    BodyEmpty
    (BodyText String)
    (BodyBytes eff:Octets)
    (BodyHtml (html:HtmlSink -> (eff:Effect :r html:HtmlError Unit)))
    (BodyJson (eff:JsonWriter -> (eff:Effect :r eff:RuntimeError Unit)))
    (BodyFile web:StaticFileResponse)
    (BodyStream ((eff:Octets -> (eff:Effect :r srv:ServerError Unit)) -> (eff:Effect :r srv:ServerError Unit)))
    (BodySuspense (html:SuspenseDocument :r))
    (BodySse (SseSpec :r))
    (BodyWebSocket (WsUpgradeSpec :r))
    BodyAlreadyStreamed))

(eff:def-record (RingResponse :r) (:prefix response :make %make-ring-response)
  (:status  :u16                  :accessor response-status  :with response-with-status)
  (:headers (:list srv:HeaderPair) :accessor response-headers :with response-with-headers)
  (:body    (RingBody :r)         :accessor response-body    :with response-with-body)
  (:flash   (:opt :string)        :accessor response-flash   :with response-with-flash)
  (:cookies (:list :string)       :accessor response-cookies :with response-with-cookies))

(coalton-toplevel

  (declare %upsert-response-header (String * String * (List srv:HeaderPair) -> (List srv:HeaderPair)))
  (define (%upsert-response-header lower-name val hdrs)
    (match hdrs
      ((Nil) (singleton (srv:make-header-pair lower-name val)))
      ((Cons pair rest)
       (if (== (str:downcase (srv:header-pair-name pair)) lower-name)
           (Cons (srv:make-header-pair lower-name val) rest)
           (Cons pair (%upsert-response-header lower-name val rest))))))

  (declare response-with-header ((RingResponse :r) * String * String -> (RingResponse :r)))
  (define (response-with-header resp name value)
    "Immutably set header `name` (case-insensitive) to `value` on `resp` (appending for `set-cookie`)."
    (let ((lower (str:downcase name)))
      (if (== lower "set-cookie")
          (response-add-header resp lower value)
          (response-with-headers resp (%upsert-response-header lower value (.headers resp))))))

  (declare response-add-header ((RingResponse :r) * String * String -> (RingResponse :r)))
  (define (response-add-header resp name value)
    "Immutably append header `(name, value)` without overwriting existing entries (Ring SPEC §1.5 multi-value headers)."
    (response-with-headers
     resp
     (append (.headers resp) (singleton (srv:make-header-pair (str:downcase name) value)))))

  (declare response-with-cookie ((RingResponse :r) * String -> (RingResponse :r)))
  (define (response-with-cookie resp set-cookie-value)
    "Immutably append a `Set-Cookie` header value onto `resp`."
    (response-with-cookies resp (append (.cookies resp) (singleton set-cookie-value))))

  (declare response-body-string ((RingResponse :r) -> (Result String String)))
  (define (response-body-string resp)
    "Extract UTF-8 string from finite in-memory response bodies (`BodyEmpty`, `BodyText`, `BodyBytes`, `BodyFile`)."
    (match (.body resp)
      ((BodyEmpty)     (Ok ""))
      ((BodyText s)    (Ok s))
      ((BodyBytes oct) (eff:octets->string oct))
      ((BodyFile f)    (web:static-file-body-string f))
      (_               (Err "response-body-string: non-materialized streaming/sink body"))))

  (declare ring-error->response (RingError -> (RingResponse :r)))
  (define (ring-error->response err)
    (match err
      ((RingRedirect code loc)
       (%make-ring-response code
                            (singleton (srv:make-header-pair "location" loc))
                            BodyEmpty None Nil))
      (_
       (%make-ring-response (ring-error-status err)
                            (singleton (srv:make-header-pair "content-type" "text/plain; charset=utf-8"))
                            (BodyText (ring-error-message err))
                            None Nil))))

  ;; Transparent Return Lifting (`RingResponse`, `Effect`, or `Result`) -------

  (define-class (IntoRingReturn :m :r)
    (into-ring-return (:m -> (eff:Effect :r RingError (RingResponse :r)))))

  (define-instance (IntoRingReturn (RingResponse :r) :r)
    (define (into-ring-return resp) (eff:eff-succeed resp)))

  (define-instance (IntoRingError :e => IntoRingReturn (eff:Effect :r :e (RingResponse :r)) :r)
    (define (into-ring-return eff-op) (eff:eff-map-error into-ring-error eff-op)))

  (define-instance (IntoRingError :e => IntoRingReturn (Result :e (RingResponse :r)) :r)
    (define (into-ring-return res)
      (match res
        ((Ok v)  (eff:eff-succeed v))
        ((Err e) (eff:eff-fail (into-ring-error e)))))))

;;; 7. Standard Built-In Typed `RingKey`s -------------------------------------

(def-ring-key +key-flash+         :flash         :string)
(def-ring-key +key-identity+      :identity      id:IdentityAuthContext)
(def-ring-key +key-csrf-token+    :csrf-token    :string)
(def-ring-key +key-json-body+     :json-body     eff:JsonValue)
(def-ring-key +key-route-name+    :route-name    :string)
(def-ring-key +key-trace-context+ :trace-context otel:TraceContext)
