;;;; cl/mer/request.lisp
;;;;
;;;; Core MER error channel (`MerError`), 17-capability environment (`MerEnv`),
;;;; immutable request snapshot (`MerRequest :ctx`) with reification/callbacks,
;;;; and linear HTTP response value (`MerResponse`).

(cl:in-package #:mer)

(cl:defgeneric mi:context-acl-lineage (ctx)
  (:documentation "Resolve Coalton `(List (List AclAce))` lineage for a `def-acl-resource` or `def-resource-tree` context.")
  (:method ((ctx cl:t))
    (coalton:coalton coalton:Nil)))

(cl:defgeneric mi:context-type-name (ctx)
  (:documentation "Return the canonical context type name for Pyramid view `:context` matching.")
  (:method ((ctx cl:t))
    (cl:let* ((cls (cl:class-of ctx))
              (nm  (cl:and cls (cl:class-name cls))))
      (cl:if (cl:and (cl:symbolp nm) (cl:not (cl:eq nm 'cl:null)))
             (cl:let* ((s (cl:symbol-name nm))
                       (slash (cl:position #\/ s :from-end cl:t)))
               (cl:if slash (cl:subseq s (cl:1+ slash)) s))
             ""))))

;;; ---------------------------------------------------------------------------
;;; Request-Scoped Mutable Bag (`#:mer-internal`)
;;; ---------------------------------------------------------------------------

(cl:defstruct (%mer-request-bag (:constructor mi:make-request-bag ()))
  (props (cl:make-hash-table :test #'cl:equal) :type cl:hash-table)
  (response-callbacks cl:nil :type cl:list)
  (finished-callbacks cl:nil :type cl:list))

(cl:defun mi:request-bag-get (bag key)
  (cl:multiple-value-bind (val found-p)
      (cl:gethash key (%mer-request-bag-props bag))
    (cl:cons found-p val)))

(cl:defun mi:request-bag-put (bag key val)
  (cl:setf (cl:gethash key (%mer-request-bag-props bag)) val))

(cl:defun mi:request-bag-reify (bag key compute-fn)
  (cl:multiple-value-bind (existing found-p)
      (cl:gethash key (%mer-request-bag-props bag))
    (cl:if found-p
           existing
           (cl:let ((computed (cl:if (cl:functionp compute-fn)
                                     (cl:funcall compute-fn)
                                     (coalton:call-coalton-function compute-fn))))
             (cl:setf (cl:gethash key (%mer-request-bag-props bag)) computed)
             computed))))

(cl:defun mi:request-bag-add-response-callback (bag cb)
  (cl:setf (%mer-request-bag-response-callbacks bag)
           (cl:nconc (%mer-request-bag-response-callbacks bag) (cl:list cb)))
  bag)

(cl:defun mi:request-bag-run-response-callbacks (bag req resp)
  (cl:let ((current resp))
    (cl:loop while (%mer-request-bag-response-callbacks bag)
             do (cl:let ((cb (cl:pop (%mer-request-bag-response-callbacks bag))))
                  (cl:setf current (cl:if (cl:functionp cb)
                                          (cl:funcall cb req current)
                                          (coalton:call-coalton-function cb req current)))))
    current))

(cl:defun mi:request-bag-add-finished-callback (bag cb)
  (cl:push cb (%mer-request-bag-finished-callbacks bag))
  bag)

(cl:defun mi:request-bag-run-finished-callbacks (bag req)
  (cl:loop while (%mer-request-bag-finished-callbacks bag)
           do (cl:let ((cb (cl:pop (%mer-request-bag-finished-callbacks bag))))
                (cl:if (cl:functionp cb)
                       (cl:funcall cb req)
                       (coalton:call-coalton-function cb req))))
  cl:t)

;;; ---------------------------------------------------------------------------
;;; Cookie & URL-Encoded Query Parsing Helpers
;;; ---------------------------------------------------------------------------

(cl:defun %mer-trim-http-ws (s)
  (cl:string-trim '(#\Space #\Tab #\Return #\Newline) s))

(cl:defun %mer-find-query-param (query target-key)
  "Look up decoded parameter TARGET-KEY in QUERY strictly via Rust `server-query-param`."
  (cl:let ((trimmed (cl:if (cl:and (cl:plusp (cl:length query))
                                   (cl:char= (cl:char query 0) #\?))
                           (cl:subseq query 1)
                           query)))
    (cl:multiple-value-bind (st val)
        (effect-server-internal:server-query-param trimmed target-key)
      (cl:if (cl:= st effect-internal:+mandrill-status-ok+)
             (cl:cons cl:t (cl:or val ""))
             (cl:cons cl:nil "")))))

(cl:defun %mer-extract-urlencoded-keys (raw)
  "Extract unique raw parameter keys from a `k=v&k2=v2` query or form string."
  (cl:let ((trimmed (cl:if (cl:and (cl:plusp (cl:length raw)) (cl:char= (cl:char raw 0) #\?))
                           (cl:subseq raw 1)
                           raw))
           (keys cl:nil)
           (pos 0)
           (len 0))
    (cl:setf len (cl:length trimmed))
    (cl:loop :while (cl:< pos len) :do
      (cl:let* ((amp (cl:or (cl:position #\& trimmed :start pos) len))
                (seg (cl:subseq trimmed pos amp))
                (eqp (cl:position #\= seg))
                (k   (cl:if eqp (cl:subseq seg 0 eqp) seg)))
        (cl:when (cl:plusp (cl:length k))
          (cl:pushnew k keys :test #'cl:string=))
        (cl:setf pos (cl:1+ amp))))
    (cl:nreverse keys)))

(cl:defun %mer-find-cookie-in-header (header-val target-name)
  "Extract RFC 6265 cookie TARGET-NAME from HEADER-VAL strictly via Rust `server-cookie-get`."
  (cl:multiple-value-bind (st val)
      (effect-server-internal:server-cookie-get header-val target-name)
    (cl:if (cl:= st effect-internal:+mandrill-status-ok+)
           (cl:cons cl:t (cl:or val ""))
           (cl:cons cl:nil ""))))

(coalton-toplevel

  ;; Typed MER Error ADT -------------------------------------------------------

  (derive Eq)
  (define-type MerError
    (HttpBadRequest String)
    (HttpUnauthorized String)
    (HttpForbidden String)
    (HttpNotFound String)
    (HttpMethodNotAllowed String)
    (HttpConflict String)
    (HttpMvccConflict String)
    (HttpPayloadTooLarge String)
    (HttpUnsupportedMediaType String)
    (HttpUnprocessableEntity String)
    (HttpInternalServerError String)
    (HttpCommitOutcomeUnknown String)
    (HttpServiceUnavailable String)
    (HttpRedirect U16 String)
    (HttpCustomError U16 String))

  (declare status-code->mer-error (I32 * String -> MerError))
  (define (status-code->mer-error code msg)
    "Map a canonical `MandrillStatus` wire status code and message into a typed `MerError`."
    (cond
      ((or (== code (lisp (-> I32) () effect-internal:+mandrill-status-invalid-arg+))
           (== code (lisp (-> I32) () effect-internal:+mandrill-status-protocol-error+)))
       (HttpBadRequest msg))
      ((== code (lisp (-> I32) () effect-internal:+mandrill-status-unauthorized+))
       (HttpUnauthorized msg))
      ((== code (lisp (-> I32) () effect-internal:+mandrill-status-forbidden+))
       (HttpForbidden msg))
      ((== code (lisp (-> I32) () effect-internal:+mandrill-status-not-found+))
       (HttpNotFound msg))
      ((== code (lisp (-> I32) () effect-internal:+mandrill-status-conflict+))
       (HttpConflict msg))
      ((== code (lisp (-> I32) () effect-internal:+mandrill-status-commit-outcome-unknown+))
       (HttpCommitOutcomeUnknown msg))
      ((== code (lisp (-> I32) () effect-internal:+mandrill-status-memory-underbudget+))
       (HttpPayloadTooLarge msg))
      ((or (== code (lisp (-> I32) () effect-internal:+mandrill-status-no-slot+))
           (== code (lisp (-> I32) () effect-internal:+mandrill-status-closed+))
           (== code (lisp (-> I32) () effect-internal:+mandrill-status-timeout+))
           (== code (lisp (-> I32) () effect-internal:+mandrill-status-cancelled+))
           (== code (lisp (-> I32) () effect-internal:+mandrill-status-io-error+))
           (== code (lisp (-> I32) () effect-internal:+mandrill-status-subsystem-disabled+)))
       (HttpServiceUnavailable msg))
      (True
       (HttpInternalServerError msg))))

  (declare mer-error-status (MerError -> U16))
  (define (mer-error-status err)
    (match err
      ((HttpBadRequest _)           400)
      ((HttpUnauthorized _)         401)
      ((HttpForbidden _)            403)
      ((HttpNotFound _)             404)
      ((HttpMethodNotAllowed _)     405)
      ((HttpConflict _)             409)
      ((HttpMvccConflict _)         409)
      ((HttpPayloadTooLarge _)      413)
      ((HttpUnsupportedMediaType _) 415)
      ((HttpUnprocessableEntity _)  422)
      ((HttpInternalServerError _)  500)
      ((HttpCommitOutcomeUnknown _) 500)
      ((HttpServiceUnavailable _)   503)
      ((HttpRedirect code _)        code)
      ((HttpCustomError code _)     code)))

  (declare mer-error-message (MerError -> String))
  (define (mer-error-message err)
    (match err
      ((HttpBadRequest m)           m)
      ((HttpUnauthorized m)         m)
      ((HttpForbidden m)            m)
      ((HttpNotFound m)             m)
      ((HttpMethodNotAllowed m)     m)
      ((HttpConflict m)             m)
      ((HttpMvccConflict m)         m)
      ((HttpPayloadTooLarge m)      m)
      ((HttpUnsupportedMediaType m) m)
      ((HttpUnprocessableEntity m)  m)
      ((HttpInternalServerError m)  m)
      ((HttpCommitOutcomeUnknown m) m)
      ((HttpServiceUnavailable m)   m)
      ((HttpRedirect _ loc)         loc)
      ((HttpCustomError _ m)        m)))

  (define-instance (effect:HasErrorMessage MerError)
    (define (effect:error-message e) (mer-error-message e)))

  (declare mer-error-location (MerError -> (Optional String)))
  (define (mer-error-location err)
    (match err
      ((HttpRedirect _ loc) (Some loc))
      (_ None))))

;;; Unified 17-Capability Environment -----------------------------------------

(eff:def-record MerEnv (:prefix "mer-env" :make %make-mer-env)
  (:runtime        eff:RuntimeHandle)
  (:sql-pool       (:opt sql:SqlPool))
  (:cancellation   eff:CancellationToken)
  (:locale-default :string))

(eff:def-capability-instances MerEnv :capabilities :all :rt .runtime :cancel .cancellation)

;;; Linear HTTP Response Value ------------------------------------------------

(eff:def-record MerResponse (:prefix "response" :make %make-mer-response)
  (:status       :u16 :with response-with-status)
  (:content-type :string)
  (:headers      (:list srv:HeaderPair))
  (:body         :octets)
  (:flags        :u16))

(coalton-toplevel

  (declare response-body-string (MerResponse -> (Result String String)))
  (define (response-body-string r)  (eff:octets->string (.body r)))

  (declare response-with-header (MerResponse * String * String -> MerResponse))
  (define (response-with-header resp name value)
    (MerResponse (.status resp) (.content-type resp)
                 (append (.headers resp) (singleton (srv:make-header-pair name value)))
                 (.body resp) (.flags resp)))

  (declare response-with-cookie (MerResponse * String -> MerResponse))
  (define (response-with-cookie resp set-cookie-value)
    (response-with-header resp "Set-Cookie" set-cookie-value))

  (declare response-text (U16 * String -> MerResponse))
  (define (response-text status text)
    (MerResponse status "text/plain; charset=utf-8" Nil
                 (eff:octets-from-string text) srv:+response-flag-none+))

  (declare response-ok (String -> MerResponse))
  (define (response-ok text) (response-text 200 text))

  (declare response-html (U16 * String -> MerResponse))
  (define (response-html status html-str)
    (MerResponse status "text/html; charset=utf-8" Nil
                 (eff:octets-from-string html-str) srv:+response-flag-none+))

  (declare response-json ((eff:HasRuntime :r) (eff:JsonEncode :a) => U16 * UFix * :a -> (eff:Effect :r MerError MerResponse)))
  (define (response-json status max-json-bytes payload)
    "Serialize `payload` via Rust regional `JsonWriter` bounded by explicit `max-json-bytes`."
    (do
      (_ <- (eff:require (> max-json-bytes 0)
                         (HttpInternalServerError "response-json: max-json-bytes must be >= 1")))
      (encoded <- (eff:eff-map-error
                   (fn (e) (HttpInternalServerError (eff:runtime-error-message e)))
                   (eff:json-encode-string max-json-bytes payload)))
      (eff:eff-succeed
       (MerResponse status "application/json; charset=utf-8" Nil
                    (eff:octets-from-string encoded) srv:+response-flag-none+))))

  (declare response-redirect (U16 * String -> MerResponse))
  (define (response-redirect status location)
    (MerResponse status "text/plain; charset=utf-8"
                 (singleton (srv:make-header-pair "Location" location))
                 (eff:octets-empty) srv:+response-flag-none+))

  (declare response-error (U16 * String -> MerResponse))
  (define (response-error status message) (response-text status message))

  (declare response-already-streamed (Void -> MerResponse))
  (define (response-already-streamed)
    "Sentinel response indicating the handler already streamed and finished its HTTP response directly."
    (MerResponse 200 "" Nil (eff:octets-empty) srv:+response-flag-streamed-handled+))

  (declare mer-error->response (MerError -> MerResponse))
  (define (mer-error->response err)
    (match err
      ((HttpRedirect code loc) (response-redirect code loc))
      (_ (response-error (mer-error-status err) (mer-error-message err)))))

  (declare commit-mer-response (eff:HasRuntime :r => U64 * MerResponse -> (eff:Effect :r srv:ServerError Unit)))
  (define (commit-mer-response req-id resp)
    (let ((flags (.flags resp)))
      (if (lisp (-> Boolean) (flags) (cl:not (cl:null (cl:logbitp 3 flags))))
          (eff:eff-unit)
          (srv:respond-bytes
           req-id
           (srv:response-head (.status resp) (.content-type resp) (.headers resp) flags)
           (.body resp)))))

  (declare %commit-mer-response-default (U64 * MerResponse -> (eff:Effect MerEnv srv:ServerError Unit)))
  (define (%commit-mer-response-default req-id resp)
    (commit-mer-response req-id resp)))

;;; Immutable Request Snapshot & Request-Scoped Bag API -----------------------

(eff:def-record (MerRequest :ctx) (:prefix "request")
  (req-id      U64                          :accessor request-id)
  (route-id    U32)
  (route-name  String)
  (method      srv:ServerMethod)
  (path        String)
  (query       String)
  (headers     (List srv:HeaderPair)        :accessor req-headers)
  (body        eff:Octets                   :accessor req-body)
  (matchdict   (List (Tuple String String)))
  (csp-nonce   String)
  (locale-name String :with request-with-locale)
  (trace-id-hi U64)
  (trace-id-lo U64)
  (context     :ctx)
  (traversed   (List String))
  (subpath     (List String))
  (view-name   String)
  (bag         eff:RawVal                   :accessor %request-bag))

(coalton-toplevel

  (declare request-body-string ((MerRequest :ctx) -> (Result String String)))
  (define (request-body-string r) (eff:octets->string (.body r)))

  (declare %make-mer-request (U64 * U32 * String * srv:ServerMethod * String * String * (List srv:HeaderPair) * eff:Octets * (List (Tuple String String)) * String * String * U64 * U64 * :ctx -> (MerRequest :ctx)))
  (define (%make-mer-request req-id route-id route-name method path query headers body
                             matchdict csp-nonce locale-name trace-id-hi trace-id-lo context)
    (MerRequest req-id route-id route-name method path query headers body
                matchdict csp-nonce locale-name trace-id-hi trace-id-lo context
                Nil Nil "" (lisp (-> eff:RawVal) () (mi:make-request-bag))))

  (define (%find-header-ci target-lower hdrs)
    (match hdrs
      ((Nil) None)
      ((Cons pair rest)
       (if (== (str:downcase (srv:header-pair-name pair)) target-lower)
           (Some (srv:header-pair-value pair))
           (%find-header-ci target-lower rest)))))

  (declare req-header ((MerRequest :ctx) * String -> (Optional String)))
  (define (req-header req name)
    (%find-header-ci (str:downcase name) (.headers req)))

  (declare %find-cookie-across-headers (String * (List srv:HeaderPair) -> (Optional String)))
  (define (%find-cookie-across-headers cookie-name hdrs)
    (match hdrs
      ((Nil) None)
      ((Cons pair rest)
       (if (== (str:downcase (srv:header-pair-name pair)) "cookie")
           (let* ((hval (srv:header-pair-value pair))
                  (res (lisp (-> eff:RawVal) (hval cookie-name)
                         (%mer-find-cookie-in-header hval cookie-name))))
             (if (lisp (-> Boolean) (res) (cl:car res))
                 (Some (lisp (-> String) (res) (cl:cdr res)))
                 (%find-cookie-across-headers cookie-name rest)))
           (%find-cookie-across-headers cookie-name rest)))))

  (declare request-cookie ((MerRequest :ctx) * String -> (Optional String)))
  (define (request-cookie req cookie-name)
    (%find-cookie-across-headers cookie-name (.headers req)))

  (define (%lookup-assoc-string key pairs)
    (match pairs
      ((Nil) None)
      ((Cons (Tuple k v) rest)
       (if (== k key) (Some v) (%lookup-assoc-string key rest)))))

  (declare request-match-param ((MerRequest :ctx) * String -> (Optional String)))
  (define (request-match-param req key)
    (%lookup-assoc-string key (.matchdict req)))

  (declare request-query-param ((MerRequest :ctx) * String -> (Optional String)))
  (define (request-query-param req key)
    (let* ((q (.query req))
           (res (lisp (-> eff:RawVal) (q key) (%mer-find-query-param q key))))
      (if (lisp (-> Boolean) (res) (cl:car res))
          (Some (lisp (-> String) (res) (cl:cdr res)))
          None)))

  (declare request-with-context ((MerRequest :a) * :b -> (MerRequest :b)))
  (define (request-with-context req new-ctx)
    (MerRequest (.req-id req) (.route-id req) (.route-name req) (.method req)
                (.path req) (.query req) (.headers req) (.body req)
                (.matchdict req) (.csp-nonce req) (.locale-name req)
                (.trace-id-hi req) (.trace-id-lo req) new-ctx
                (.traversed req) (.subpath req) (.view-name req) (.bag req)))

  (declare request-with-traversal ((MerRequest :a) * :b * (List String) * (List String) * String -> (MerRequest :b)))
  (define (request-with-traversal req new-ctx traversed subpath view-name)
    (MerRequest (.req-id req) (.route-id req) (.route-name req) (.method req)
                (.path req) (.query req) (.headers req) (.body req)
                (.matchdict req) (.csp-nonce req) (.locale-name req)
                (.trace-id-hi req) (.trace-id-lo req) new-ctx
                traversed subpath view-name (.bag req)))

  (declare request-reified-get ((MerRequest :ctx) * String -> (Optional eff:RawVal)))
  (define (request-reified-get req key)
    (let* ((bag (%request-bag req))
           (pair (lisp (-> eff:RawVal) (bag key) (mi:request-bag-get bag key))))
      (if (lisp (-> Boolean) (pair) (cl:car pair))
          (Some (lisp (-> eff:RawVal) (pair) (cl:cdr pair)))
          None)))

  (declare request-reified-set ((MerRequest :ctx) * String * eff:RawVal -> Unit))
  (define (request-reified-set req key val)
    (let ((bag (%request-bag req)))
      (progn (lisp (-> eff:RawVal) (bag key val) (mi:request-bag-put bag key val)) Unit)))

  (declare request-reify ((MerRequest :ctx) * String * (Void -> :a) -> :a))
  (define (request-reify req key compute-fn)
    (let ((bag (%request-bag req)))
      (lisp (-> :a) (bag key compute-fn)
        (mi:request-bag-reify bag key
                              (cl:lambda () (coalton:call-coalton-function compute-fn))))))

  (declare add-response-callback ((MerRequest :ctx) * ((MerRequest :ctx) * MerResponse -> MerResponse) -> Unit))
  (define (add-response-callback req cb)
    (let ((bag (%request-bag req)))
      (progn (lisp (-> eff:RawVal) (bag cb) (mi:request-bag-add-response-callback bag cb)) Unit)))

  (declare run-response-callbacks ((MerRequest :ctx) * MerResponse -> MerResponse))
  (define (run-response-callbacks req resp)
    (let ((bag (%request-bag req)))
      (lisp (-> MerResponse) (bag req resp) (mi:request-bag-run-response-callbacks bag req resp))))

  (declare add-finished-callback ((MerRequest :ctx) * ((MerRequest :ctx) -> Unit) -> Unit))
  (define (add-finished-callback req cb)
    (let ((bag (%request-bag req)))
      (progn (lisp (-> eff:RawVal) (bag cb) (mi:request-bag-add-finished-callback bag cb)) Unit)))

  (declare run-finished-callbacks ((MerRequest :ctx) -> Unit))
  (define (run-finished-callbacks req)
    (let ((bag (%request-bag req)))
      (progn (lisp (-> eff:RawVal) (bag req) (mi:request-bag-run-finished-callbacks bag req)) Unit)))

  ;; Pyramid `X-VHM-Root` Virtual Host Root & `request.response` Overrides ----

  (declare %normalize-vhm-root (String -> String))
  (define (%normalize-vhm-root raw)
    (let ((trimmed (eff:str-trim raw)))
      (if (or (eff:str-empty? trimmed) (== trimmed "/"))
          ""
          (let ((with-slash (if (eff:str-starts-with? trimmed "/") trimmed (eff:cat "/" trimmed))))
            (if (eff:str-ends-with? with-slash "/")
                (str:substring with-slash 0 (- (str:length with-slash) 1))
                with-slash)))))

  (declare request-vhm-root ((MerRequest :ctx) -> String))
  (define (request-vhm-root req)
    "Return the normalized `X-VHM-Root` virtual host root prefix (or `\"\"` when unset)."
    (%normalize-vhm-root (eff:opt-or "" (req-header req "x-vhm-root"))))

  ;; Unified Immutable `eff:Params` + Malli `decode-params` / `decode-body` ----
  ;; Authoritative `serde_json` default recursion limit (128).

  (declare %ct-lower ((MerRequest :ctx) -> String))
  (define (%ct-lower req)
    (str:downcase (eff:str-trim (eff:opt-or "" (req-header req "content-type")))))

  (declare %is-json-ct? (String -> Boolean))
  (define (%is-json-ct? ct)
    (or (eff:str-starts-with? ct "application/json")
        (eff:str-contains? ct "+json")))

  (declare %is-form-ct? (String -> Boolean))
  (define (%is-form-ct? ct)
    (eff:str-starts-with? ct "application/x-www-form-urlencoded"))

  (declare %parse-json-object-strict ((MerRequest :ctx) -> (Result MerError (List (Tuple String eff:JsonValue)))))
  (define (%parse-json-object-strict req)
    (match (request-body-string req)
      ((Err _) (Err (HttpBadRequest "invalid_utf8")))
      ((Ok raw)
       (let ((trimmed (eff:str-trim raw)))
         (if (eff:str-empty? trimmed)
             (Ok Nil)
             (match (eff:json-parse-value 128 trimmed)
               ((Err _)                  (Err (HttpBadRequest "invalid_json")))
               ((Ok (eff:JsonObject xs)) (Ok xs))
               ((Ok _)                   (Err (HttpBadRequest "invalid_json_object")))))))))

  (declare %collect-decoded-pairs ((List String) * (String -> (Optional String)) * (List (Tuple String String)) -> (List (Tuple String String))))
  (define (%collect-decoded-pairs keys lookup-fn acc)
    (match keys
      ((Nil) (reverse acc))
      ((Cons k rest)
       (match (lookup-fn k)
         ((Some v) (%collect-decoded-pairs rest lookup-fn (Cons (Tuple k v) acc)))
         ((None)   (%collect-decoded-pairs rest lookup-fn acc))))))

  (declare %raw-keys->coalton (String -> (List String)))
  (define (%raw-keys->coalton raw)
    (lisp (-> (List String)) (raw)
      (cl:let ((acc (coalton:coalton coalton:Nil)))
        (cl:dolist (k (cl:reverse (%mer-extract-urlencoded-keys raw)) acc)
          (cl:setf acc (coalton:call-coalton-function coalton:Cons k acc))))))

  (declare request-query-params ((MerRequest :ctx) -> eff:Params))
  (define (request-query-params req)
    "Decode all URL query parameters on `req` into ONE immutable `eff:Params`."
    (let ((q (.query req)))
      (eff:params-from-pairs
       (%collect-decoded-pairs (%raw-keys->coalton q) (fn (k) (request-query-param req k)) Nil))))

  (declare request-match-params ((MerRequest :ctx) -> eff:Params))
  (define (request-match-params req)
    "Expose route matchdict captures on `req` as ONE immutable `eff:Params`."
    (eff:params-from-pairs (.matchdict req)))

  (declare request-json-body ((MerRequest :ctx) -> (eff:Effect :r MerError (List (Tuple String eff:JsonValue)))))
  (define (request-json-body req)
    "Pyramid `request.json_body`: parse and reify a JSON object request body (415 on non-JSON, 400 on invalid JSON)."
    (match (request-reified-get req "mer:body:json")
      ((Some raw) (eff:eff-succeed (lisp (-> (List (Tuple String eff:JsonValue))) (raw) raw)))
      ((None)
       (let ((ct (%ct-lower req)))
         (if (not (%is-json-ct? ct))
             (eff:eff-fail (HttpUnsupportedMediaType "unsupported_media_type"))
             (match (%parse-json-object-strict req)
               ((Err e) (eff:eff-fail e))
               ((Ok xs)
                (do
                  (_ <- (eff:eff-sync (fn () (request-reified-set req "mer:body:json" (lisp (-> eff:RawVal) (xs) xs)))))
                  (eff:eff-succeed xs)))))))))

  (declare request-body-params ((MerRequest :ctx) -> (eff:Effect :r MerError eff:Params)))
  (define (request-body-params req)
    "Parse and reify a JSON or URL-encoded form body into ONE immutable `eff:Params` (415 on unsupported media type)."
    (match (request-reified-get req "mer:body:params")
      ((Some raw) (eff:eff-succeed (lisp (-> eff:Params) (raw) raw)))
      ((None)
       (let ((ct (%ct-lower req)))
         (cond
           ((%is-json-ct? ct)
            (match (%parse-json-object-strict req)
              ((Err e) (eff:eff-fail e))
              ((Ok xs)
               (match (eff:params-from-json (eff:JsonObject xs))
                 ((Err se) (eff:eff-fail (HttpBadRequest (eff:schema-error-first-message se))))
                 ((Ok p)
                  (do
                    (_ <- (eff:eff-sync (fn () (request-reified-set req "mer:body:params" (lisp (-> eff:RawVal) (p) p)))))
                    (eff:eff-succeed p)))))))
           ((or (%is-form-ct? ct) (eff:str-empty? ct))
            (let* ((octs (.body req))
                   (raw  (eff:result-or "" (eff:octets->string octs)))
                   (eff-ct (if (eff:str-empty? ct) "application/x-www-form-urlencoded" ct))
                   (p (eff:params-from-pairs
                       (%collect-decoded-pairs
                        (%raw-keys->coalton raw)
                        (fn (k) (srv:server-form-param eff-ct octs k))
                        Nil))))
              (do
                (_ <- (eff:eff-sync (fn () (request-reified-set req "mer:body:params" (lisp (-> eff:RawVal) (p) p)))))
                (eff:eff-succeed p))))
           (True
            (eff:eff-fail (HttpUnsupportedMediaType "unsupported_media_type"))))))))

  (declare decode-params ((eff:Schema :a) * eff:Params -> (eff:Effect :r MerError :a)))
  (define (decode-params schema params)
    "Decode ONE immutable `eff:Params` through ONE Malli `Schema :a`, mapping validation issues to `HttpBadRequest`."
    (match (eff:params-decode schema params)
      ((Ok val) (eff:eff-succeed val))
      ((Err se) (eff:eff-fail (HttpBadRequest (eff:schema-error-first-message se))))))

  (declare decode-body ((eff:Schema :a) * (MerRequest :ctx) -> (eff:Effect :r MerError :a)))
  (define (decode-body schema req)
    "Parse `req` body (JSON or form-urlencoded) into `eff:Params` and decode through ONE Malli `Schema :a`."
    (do
      (params <- (request-body-params req))
      (decode-params schema params)))

  (declare decode-query ((eff:Schema :a) * (MerRequest :ctx) -> (eff:Effect :r MerError :a)))
  (define (decode-query schema req)
    "Decode URL query params on `req` through ONE Malli `Schema :a`."
    (decode-params schema (request-query-params req)))

  (declare request-with-context-name ((MerRequest :ctx) * String -> (MerRequest :ctx)))
  (define (request-with-context-name req ctx-name)
    "Attach explicit Pyramid traversal context type name for `:context` view predicate matching."
    (progn
      (request-reified-set req "__mer_context_name__" (lisp (-> eff:RawVal) (ctx-name) ctx-name))
      req))

  ;; Explicit JSON Nullable I64 (always emits `"field":null` when absent)
  (derive Eq)
  (define-type NullableI64
    NullableNull
    (NullableSome I64))

  (define-instance (eff:JsonFieldEncode NullableI64)
    (define (eff:json-write-field w k v)
      (match v
        ((NullableNull)   (eff:json-writer-field-null w k))
        ((NullableSome n) (eff:json-writer-field-i64 w k n)))))

  (declare nullable-i64-from-opt ((Optional I64) -> NullableI64))
  (define (nullable-i64-from-opt opt)
    (match opt
      ((Some n) (if (== n 0) NullableNull (NullableSome n)))
      ((None)   NullableNull)))

  ;; Runtime-Scoped Telemetry Counters (Effect-owned per `RuntimeHandle`, zero process globals)
  (declare runtime-counter-inc! (eff:HasRuntime :r => String -> (eff:Effect :r :e I64)))
  (define (runtime-counter-inc! name)
    (do
      (rt <- (eff:eff-asks eff:runtime-handle))
      (eff:eff-sync
       (fn ()
         (let ((raw (eff:runtime-handle-raw rt)))
           (lisp (-> I64) (raw name)
             (effect-internal:ffi-runtime-counter-inc raw name)))))))

  (declare runtime-counter-get (eff:HasRuntime :r => String -> (eff:Effect :r :e I64)))
  (define (runtime-counter-get name)
    (do
      (rt <- (eff:eff-asks eff:runtime-handle))
      (eff:eff-sync
       (fn ()
         (let ((raw (eff:runtime-handle-raw rt)))
           (lisp (-> I64) (raw name)
             (effect-internal:ffi-runtime-counter-get raw name))))))))

;;; ---------------------------------------------------------------------------
;;; Data-Driven Keyword Request Constructor (`mer:req`)
;;; ---------------------------------------------------------------------------

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defun %req-header-key->string (k)
    (cl:cond
      ((cl:stringp k) k)
      ((cl:keywordp k)
       (cl:case k
         (:cookie          "Cookie")
         (:host            "Host")
         (:origin          "Origin")
         (:accept-language "Accept-Language")
         (:x-csrf-token    "X-CSRF-Token")
         (:content-type    "Content-Type")
         (:authorization   "Authorization")
         (:accept          "Accept")
         (:traceparent     "traceparent")
         (cl:otherwise     (cl:string-downcase (cl:symbol-name k)))))
      (cl:t (cl:error "mer:req header key must be a keyword or string, got ~S" k))))

  (cl:defun %req-method->expr (m)
    (cl:if (cl:keywordp m)
           (cl:case m
             (:get     'srv:MethodGet)
             (:post    'srv:MethodPost)
             (:put     'srv:MethodPut)
             (:patch   'srv:MethodPatch)
             (:delete  'srv:MethodDelete)
             (:head    'srv:MethodHead)
             (:options 'srv:MethodOptions)
             (:any     'srv:MethodAny)
             (cl:otherwise (cl:error "Unknown HTTP method keyword ~S in mer:req" m)))
           m))

  (cl:defun %req-pair-list-p (form)
    (cl:and (cl:consp form)
            (cl:every (cl:lambda (entry)
                        (cl:and (cl:consp entry)
                                (cl:= (cl:length entry) 2)
                                (cl:or (cl:keywordp (cl:car entry))
                                       (cl:stringp (cl:car entry)))))
                      form))))

(cl:defmacro req (method path cl:&rest opts)
  "Data-driven keyword constructor for `MerRequest`:
     (mer:req :post \"/en/orders\"
       :route :create-order
       :headers ((:cookie cookie) (:host \"cafe.mandrill.test\"))
       :matchdict ((:lang \"en\"))
       :context root)"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "mer:req requires an even keyword plist after METHOD and PATH, got ~S" opts))
  (cl:let ((req-id 0) (route-id 0) (route "") (query "")
           (headers 'coalton:Nil) (body '(eff:octets-empty))
           (matchdict 'coalton:Nil) (nonce "") (locale "en-US")
           (trace-hi 0) (trace-lo 0) (context 'coalton:Unit))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:id        (cl:setf req-id v))
        (:route-id  (cl:setf route-id v))
        (:route     (cl:setf route (cl:if (cl:keywordp v) (cl:string-downcase (cl:symbol-name v)) v)))
        (:query     (cl:setf query v))
        (:headers
         (cl:setf headers
                  (cl:cond
                    ((cl:or (cl:null v) (cl:eq v 'coalton:Nil)) 'coalton:Nil)
                    ((%req-pair-list-p v)
                     `(coalton:make-list
                       ,@(cl:mapcar (cl:lambda (pair)
                                      `(srv:make-header-pair ,(%req-header-key->string (cl:first pair))
                                                             ,(cl:second pair)))
                                    v)))
                    (cl:t v))))
        (:body      (cl:setf body (cl:if (cl:stringp v) `(eff:octets-from-string ,v) v)))
        (:matchdict
         (cl:setf matchdict
                  (cl:cond
                    ((cl:or (cl:null v) (cl:eq v 'coalton:Nil)) 'coalton:Nil)
                    ((%req-pair-list-p v)
                     `(coalton:make-list
                       ,@(cl:mapcar (cl:lambda (pair)
                                      `(coalton-prelude:Tuple
                                        ,(cl:if (cl:keywordp (cl:first pair))
                                                (cl:substitute #\_ #\- (cl:string-downcase (cl:symbol-name (cl:first pair))))
                                                (cl:first pair))
                                        ,(cl:second pair)))
                                    v)))
                    (cl:t v))))
        (:nonce     (cl:setf nonce v))
        (:locale    (cl:setf locale v))
        (:trace-hi  (cl:setf trace-hi v))
        (:trace-lo  (cl:setf trace-lo v))
        (:context   (cl:setf context v))
        (cl:otherwise (cl:error "Unknown mer:req option ~S" k))))
    `(%make-mer-request ,req-id ,route-id ,route ,(%req-method->expr method) ,path ,query
                        ,headers ,body ,matchdict ,nonce ,locale ,trace-hi ,trace-lo ,context)))

(cl:defmacro resp (cl:&rest opts)
  "Data-driven Clojure/Malli builder for `MerResponse`:
     (mer:resp :status 201 :content-type \"text/plain; charset=utf-8\" :headers ((:x-a \"1\")) :body \"ok\")
     (mer:resp 200 \"ok\")"
  (cl:if (cl:and (cl:= (cl:length opts) 2) (cl:not (cl:keywordp (cl:first opts))))
         `(response-text ,(cl:first opts) ,(cl:second opts))
         (cl:progn
           (cl:unless (cl:evenp (cl:length opts))
             (cl:error "mer:resp requires an even keyword plist (or positional status body), got ~S" opts))
           (cl:let ((status 200)
                    (ctype "text/plain; charset=utf-8")
                    (hdrs 'coalton:Nil)
                    (body '(eff:octets-empty))
                    (flags 'srv:+response-flag-none+))
             (cl:loop :for (k v) :on opts :by #'cl:cddr :do
               (cl:case k
                 (:status       (cl:setf status v))
                 (:content-type (cl:setf ctype v))
                 (:headers
                  (cl:setf hdrs
                           (cl:cond
                             ((cl:or (cl:null v) (cl:eq v 'coalton:Nil)) 'coalton:Nil)
                             ((%req-pair-list-p v)
                              `(coalton:make-list
                                ,@(cl:mapcar (cl:lambda (pair)
                                               `(srv:make-header-pair
                                                 ,(%req-header-key->string (cl:first pair))
                                                 ,(cl:second pair)))
                                             v)))
                             (cl:t v))))
                 (:body  (cl:setf body (cl:if (cl:stringp v) `(eff:octets-from-string ,v) v)))
                 (:flags (cl:setf flags v))
                 (cl:otherwise (cl:error "Unknown mer:resp option ~S (allowed: :status :content-type :headers :body :flags)" k))))
             `(%make-mer-response ,status ,ctype ,hdrs ,body ,flags)))))

(cl:defmacro mer-env (cl:&rest opts)
  "Data-driven Clojure/Malli builder for `MerEnv`:
     (mer:mer-env :runtime rt :sql-pool pool :cancellation cancel :locale \"en-US\")"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "mer:mer-env requires an even keyword plist, got ~S" opts))
  (cl:let ((rt-expr cl:nil)
           (pool-expr 'coalton-prelude:None)
           (cancel-expr cl:nil)
           (loc-expr "en-US"))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:runtime (cl:setf rt-expr v))
        (:sql-pool
         (cl:setf pool-expr
                  (cl:cond
                    ((cl:or (cl:null v) (cl:eq v 'coalton-prelude:None)) 'coalton-prelude:None)
                    ((cl:and (cl:consp v) (cl:eq (cl:first v) 'coalton-prelude:Some)) v)
                    (cl:t `(coalton-prelude:Some ,v)))))
        (:cancellation (cl:setf cancel-expr v))
        (:locale
         (cl:setf loc-expr (cl:if (cl:keywordp v) (web:canonicalize-bcp47-keyword v) v)))
        (cl:otherwise (cl:error "Unknown mer:mer-env option ~S (allowed: :runtime :sql-pool :cancellation :locale)" k))))
    (cl:unless rt-expr     (cl:error "mer:mer-env requires :runtime"))
    (cl:unless cancel-expr (cl:error "mer:mer-env requires :cancellation"))
    `(%make-mer-env ,rt-expr ,pool-expr ,cancel-expr ,loc-expr)))
