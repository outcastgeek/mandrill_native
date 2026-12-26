;;;; cl/mer/request.lisp
;;;;
;;;; Core MER error channel (`MerError`), 17-capability environment (`MerEnv`),
;;;; and Pyramid `MerRequest :ctx` built directly on `ring:RingRequest` and
;;;; `ring:RingResponse :r` (ZERO duplicate HTTP envelopes or transport parsers).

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

(cl:defun %mer-trim-http-ws (s)
  (cl:string-trim '(#\Space #\Tab #\Return #\Newline) s))

;;; ---------------------------------------------------------------------------
;;; Typed Pyramid Traversal `RingKey`s on `ring:RingRequest`
;;; ---------------------------------------------------------------------------

(ring:def-ring-key +key-mer-traversed+ :traversed (:list :string))
(ring:def-ring-key +key-mer-subpath+   :subpath   (:list :string))
(ring:def-ring-key +key-mer-view-name+ :view-name :string)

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
      (_ None)))

  (declare mer-error->ring-error (MerError -> ring:RingError))
  (define (mer-error->ring-error err)
    (match err
      ((HttpBadRequest m)           (ring:RingBadRequest m))
      ((HttpUnauthorized m)         (ring:RingUnauthorized m))
      ((HttpForbidden m)            (ring:RingForbidden m))
      ((HttpNotFound m)             (ring:RingNotFound m))
      ((HttpMethodNotAllowed m)     (ring:RingMethodNotAllowed m))
      ((HttpConflict m)             (ring:RingConflict m))
      ((HttpMvccConflict m)         (ring:RingConflict m))
      ((HttpPayloadTooLarge m)      (ring:RingPayloadTooLarge m))
      ((HttpUnsupportedMediaType m) (ring:RingUnsupportedMediaType m))
      ((HttpUnprocessableEntity m)  (ring:RingUnprocessableEntity m))
      ((HttpInternalServerError m)  (ring:RingInternalServerError m))
      ((HttpCommitOutcomeUnknown m) (ring:RingInternalServerError m))
      ((HttpServiceUnavailable m)   (ring:RingServiceUnavailable m))
      ((HttpRedirect code loc)      (ring:RingRedirect code loc))
      ((HttpCustomError code m)     (ring:RingCustomError code m))))

  (declare ring-error->mer-error (ring:RingError -> MerError))
  (define (ring-error->mer-error err)
    (match err
      ((ring:RingBadRequest m)           (HttpBadRequest m))
      ((ring:RingUnauthorized m)         (HttpUnauthorized m))
      ((ring:RingForbidden m)            (HttpForbidden m))
      ((ring:RingNotFound m)             (HttpNotFound m))
      ((ring:RingMethodNotAllowed m)     (HttpMethodNotAllowed m))
      ((ring:RingConflict m)             (HttpConflict m))
      ((ring:RingPayloadTooLarge m)      (HttpPayloadTooLarge m))
      ((ring:RingUnsupportedMediaType m) (HttpUnsupportedMediaType m))
      ((ring:RingUnprocessableEntity m)  (HttpUnprocessableEntity m))
      ((ring:RingTooManyRequests m)      (HttpCustomError 429 m))
      ((ring:RingInternalServerError m)  (HttpInternalServerError m))
      ((ring:RingServiceUnavailable m)   (HttpServiceUnavailable m))
      ((ring:RingRedirect code loc)      (HttpRedirect code loc))
      ((ring:RingCustomError code m)     (HttpCustomError code m))))

  (declare mer-error->response (MerError -> (ring:RingResponse :r)))
  (define (mer-error->response err)
    (ring:ring-error->response (mer-error->ring-error err)))

  (declare commit-mer-response
           ((eff:HasRuntime :r) (eff:HasHtml :r)
            => U64 * (ring:RingResponse :r)
            -> (eff:Effect :r srv:ServerError (Optional (Tuple (ring:WsListener :r) (Optional String))))))
  (define (commit-mer-response req-id resp)
    "Commit a `ring:RingResponse :r` directly through `ring:commit-ring-response`."
    (ring:commit-ring-response req-id resp)))

;;; Unified 17-Capability Environment -----------------------------------------

(eff:def-record MerEnv (:prefix "mer-env" :make %make-mer-env)
  (:runtime        eff:RuntimeHandle)
  (:sql-pool       (:opt sql:SqlPool))
  (:cancellation   eff:CancellationToken)
  (:locale-default :string))

(eff:def-capability-instances MerEnv :capabilities :all :rt .runtime :cancel .cancellation)

(coalton-toplevel
  (declare %commit-mer-response-default
           (U64 * (ring:RingResponse MerEnv)
            -> (eff:Effect MerEnv srv:ServerError (Optional (Tuple (ring:WsListener MerEnv) (Optional String))))))
  (define (%commit-mer-response-default req-id resp)
    (ring:commit-ring-response req-id resp)))

;;; Pyramid `MerRequest :ctx` — 3-Field Typed Wrapper Over `ring:RingRequest` -

(eff:def-record (MerRequest :ctx) (:prefix "request" :make %make-mer-request-raw)
  (ring-req ring:RingRequest :accessor request-ring)
  (context  :ctx             :accessor request-context)
  (bag      eff:RawVal       :accessor %request-bag))

(coalton-toplevel

  ;; Seamless `effect-ring` Universal Map Operations on `MerRequest :ctx` -----

  (define-instance (ring:HasRingRequest (MerRequest :ctx))
    (define (ring:as-ring-request req) (.ring-req req))
    (define (ring:map-ring-request f req)
      (%make-mer-request-raw (f (.ring-req req)) (.context req) (.bag req))))

  (define-instance (ring:HasContextField (MerRequest :ctx) :ctx)
    (define (ring:%field-context req) (.context req))
    (define (ring:%field-set-context req new-ctx)
      (%make-mer-request-raw (.ring-req req) new-ctx (.bag req))))

  (define-instance (ring:HasHeadersField (MerRequest :ctx))
    (define (ring:%field-headers req) (ring:req-headers (.ring-req req)))
    (define (ring:%field-set-headers req hdrs)
      (ring:map-ring-request (fn (r) (ring:req-with-headers r hdrs)) req)))

  (define-instance (ring:HasBodyField (MerRequest :ctx) eff:Octets)
    (define (ring:%field-body req) (ring:req-body (.ring-req req)))
    (define (ring:%field-set-body req b)
      (ring:map-ring-request (fn (r) (ring:req-with-body r b)) req)))

  (define-instance (ring:HasCookiesField (MerRequest :ctx) eff:Params)
    (define (ring:%field-cookies req) (ring:req-cookies (.ring-req req)))
    (define (ring:%field-set-cookies req c)
      (ring:map-ring-request (fn (r) (ring:req-with-cookies r c)) req)))

  (define-instance (ring:HasFlashField (MerRequest :ctx))
    (define (ring:%field-flash req) (ring:req-ext-get ring:+key-flash+ (.ring-req req)))
    (define (ring:%field-set-flash req opt)
      (ring:map-ring-request
       (fn (r)
         (match opt
           ((Some s) (ring:req-ext-assoc ring:+key-flash+ s r))
           ((None)   (ring:req-ext-dissoc ring:+key-flash+ r))))
       req)))

  ;; Request Construction & Thin Delegation Accessors -------------------------

  (declare %enrich-ring-request-params (ring:RingRequest -> ring:RingRequest))
  (define (%enrich-ring-request-params r)
    "Ensure `:query-params`, `:params`, and `:cookies` are populated via Rust `effect-ring`."
    (let* ((qp (ring::%parse-query-to-params (ring:req-query-string r)))
           (ck (match (ring:req-header r "cookie")
                 ((None) (eff:params-empty))
                 ((Some raw) (ring::%parse-cookies-header raw))))
           (merged (eff:params-merge (ring:req-path-params r) qp)))
      (ring:req-with-cookies
       (ring:req-with-params
        (ring:req-with-query-params r qp)
        merged)
       ck)))

  (declare request-from-ring (ring:RingRequest * :ctx -> (MerRequest :ctx)))
  (define (request-from-ring r ctx)
    "Wrap a `ring:RingRequest` and initial Pyramid `:ctx` into a `MerRequest :ctx`."
    (%make-mer-request-raw (%enrich-ring-request-params r)
                           ctx
                           (lisp (-> eff:RawVal) () (mi:make-request-bag))))

  (declare wrap-ring-middleware
           (((ring:RingRequest -> (eff:Effect :r ring:RingError (ring:RingResponse :r)))
             -> (ring:RingRequest -> (eff:Effect :r ring:RingError (ring:RingResponse :r))))
            * ((MerRequest :ctx) -> (eff:Effect :r MerError (ring:RingResponse :r)))
            -> ((MerRequest :ctx) -> (eff:Effect :r MerError (ring:RingResponse :r)))))
  (define (wrap-ring-middleware ring-mw mer-handler)
    "Wrap a MER view handler with any composable Ring middleware (`ring:wrap-permission`,
     `ring:wrap-role`, `ring:wrap-authenticated`, `ring:wrap-anti-forgery`, `ring:wrap-auth`,
     `ring:wrap-rate-limit`, `ring:wrap-request-id`, etc.), preserving `:ctx` and request bag."
    (fn (mer-req)
      (eff:eff-map-error
       ring-error->mer-error
       ((ring-mw
         (fn (next-ring-req)
           (eff:eff-map-error
            mer-error->ring-error
            (mer-handler (ring:map-ring-request (fn (_) next-ring-req) mer-req)))))
        (ring:as-ring-request mer-req)))))

  (declare %make-mer-request
           (U64 * U32 * String * srv:ServerMethod * String * String * (List srv:HeaderPair)
            * eff:Octets * (List (Tuple String String)) * String * String * U64 * U64 * :ctx
            -> (MerRequest :ctx)))
  (define (%make-mer-request req-id route-id route-name method path query headers body
                             matchdict csp-nonce locale-name trace-id-hi trace-id-lo context)
    (let* ((q-opt (if (eff:str-empty? query) None (Some query)))
           (base  (ring:%make-ring-request
                   80 "" "127.0.0.1" path q-opt ring:SchemeHttp method "HTTP/1.1"
                   headers body req-id route-id False csp-nonce locale-name
                   trace-id-hi trace-id-lo (eff:params-from-pairs matchdict)))
           (tagged (if (eff:non-empty? route-name)
                       (ring:req-ext-assoc ring:+key-route-name+ route-name base)
                       base)))
      (request-from-ring tagged context)))

  (declare request-id ((MerRequest :ctx) -> U64))
  (define (request-id r) (ring:req-request-id (.ring-req r)))

  (declare request-route-id ((MerRequest :ctx) -> U32))
  (define (request-route-id r) (ring:req-route-id (.ring-req r)))

  (declare request-route-name ((MerRequest :ctx) -> String))
  (define (request-route-name r) (eff:opt-or "" (ring:req-ext-get ring:+key-route-name+ (.ring-req r))))

  (declare request-method ((MerRequest :ctx) -> srv:ServerMethod))
  (define (request-method r) (ring:req-method (.ring-req r)))

  (declare request-path ((MerRequest :ctx) -> String))
  (define (request-path r) (ring:req-uri (.ring-req r)))

  (define-instance (ring:FromRingError MerError)
    (define (ring:from-ring-error e) (ring-error->mer-error e)))

  (declare request-query ((MerRequest :ctx) -> String))
  (define (request-query r) (eff:opt-or "" (ring:req-query-string (.ring-req r))))

  (declare request-cookie ((MerRequest :ctx) * String -> (Optional String)))
  (define (request-cookie r cookie-name) (ring:req-cookie (.ring-req r) cookie-name))

  (declare request-body-string ((MerRequest :ctx) -> (Result String String)))
  (define (request-body-string r) (ring:req-body-string (.ring-req r)))

  (declare request-matchdict ((MerRequest :ctx) -> (List (Tuple String String))))
  (define (request-matchdict r) (eff:params-to-pairs (ring:req-path-params (.ring-req r))))

  (declare request-match-param ((MerRequest :ctx) * String -> (Optional String)))
  (define (request-match-param r key) (eff:params-get key (ring:req-path-params (.ring-req r))))

  (declare request-query-param ((MerRequest :ctx) * String -> (Optional String)))
  (define (request-query-param r key)
    (match (ring:req-query-string (.ring-req r))
      ((None)   None)
      ((Some q) (srv:server-query-param q key))))

  (declare request-csp-nonce ((MerRequest :ctx) -> String))
  (define (request-csp-nonce r) (ring:req-csp-nonce (.ring-req r)))

  (declare request-locale-name ((MerRequest :ctx) -> String))
  (define (request-locale-name r) (ring:req-locale (.ring-req r)))

  (declare request-with-locale ((MerRequest :ctx) * String -> (MerRequest :ctx)))
  (define (request-with-locale r loc)
    (ring:map-ring-request (fn (rr) (ring:req-with-locale rr loc)) r))

  (declare request-trace-id-hi ((MerRequest :ctx) -> U64))
  (define (request-trace-id-hi r) (ring:req-trace-id-hi (.ring-req r)))

  (declare request-trace-id-lo ((MerRequest :ctx) -> U64))
  (define (request-trace-id-lo r) (ring:req-trace-id-lo (.ring-req r)))

  (declare request-traversed ((MerRequest :ctx) -> (List String)))
  (define (request-traversed r) (eff:opt-or Nil (ring:req-ext-get +key-mer-traversed+ (.ring-req r))))

  (declare request-subpath ((MerRequest :ctx) -> (List String)))
  (define (request-subpath r) (eff:opt-or Nil (ring:req-ext-get +key-mer-subpath+ (.ring-req r))))

  (declare request-view-name ((MerRequest :ctx) -> String))
  (define (request-view-name r) (eff:opt-or "" (ring:req-ext-get +key-mer-view-name+ (.ring-req r))))

  (declare request-with-context ((MerRequest :a) * :b -> (MerRequest :b)))
  (define (request-with-context req new-ctx)
    (%make-mer-request-raw (.ring-req req) new-ctx (.bag req)))

  (declare request-with-traversal
           ((MerRequest :a) * :b * (List String) * (List String) * String -> (MerRequest :b)))
  (define (request-with-traversal req new-ctx traversed subpath view-name)
    (let* ((r1 (ring:req-ext-assoc +key-mer-traversed+ traversed (.ring-req req)))
           (r2 (ring:req-ext-assoc +key-mer-subpath+ subpath r1))
           (r3 (ring:req-ext-assoc +key-mer-view-name+ view-name r2)))
      (%make-mer-request-raw r3 new-ctx (.bag req))))

  ;; Request-Scoped Reified Properties & Callbacks ----------------------------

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

  (declare add-response-callback
           ((MerRequest :ctx) * ((MerRequest :ctx) * (ring:RingResponse :r) -> (ring:RingResponse :r)) -> Unit))
  (define (add-response-callback req cb)
    (let ((bag (%request-bag req)))
      (progn (lisp (-> eff:RawVal) (bag cb) (mi:request-bag-add-response-callback bag cb)) Unit)))

  (declare run-response-callbacks ((MerRequest :ctx) * (ring:RingResponse :r) -> (ring:RingResponse :r)))
  (define (run-response-callbacks req resp)
    (let ((bag (%request-bag req)))
      (lisp (-> (ring:RingResponse :r)) (bag req resp)
        (mi:request-bag-run-response-callbacks bag req resp))))

  (declare add-finished-callback ((MerRequest :ctx) * ((MerRequest :ctx) -> Unit) -> Unit))
  (define (add-finished-callback req cb)
    (let ((bag (%request-bag req)))
      (progn (lisp (-> eff:RawVal) (bag cb) (mi:request-bag-add-finished-callback bag cb)) Unit)))

  (declare run-finished-callbacks ((MerRequest :ctx) -> Unit))
  (define (run-finished-callbacks req)
    (let ((bag (%request-bag req)))
      (progn (lisp (-> eff:RawVal) (bag req) (mi:request-bag-run-finished-callbacks bag req)) Unit)))

  ;; Pyramid `X-VHM-Root` Virtual Host Root -----------------------------------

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

  ;; Typed Parameter & Body Decoding Delegated Directly to `effect-ring` ------

  (declare request-query-params ((MerRequest :ctx) -> eff:Params))
  (define (request-query-params req) (ring:req-query-params (.ring-req req)))

  (declare request-match-params ((MerRequest :ctx) -> eff:Params))
  (define (request-match-params req) (ring:req-path-params (.ring-req req)))

  (declare request-json-body ((MerRequest :ctx) -> (eff:Effect :r MerError (List (Tuple String eff:JsonValue)))))
  (define (request-json-body req)
    "Pyramid `request.json_body`: parse and reify a JSON object body (415 on non-JSON, 400 on invalid JSON)."
    (match (request-reified-get req "mer:body:json")
      ((Some raw) (eff:eff-succeed (lisp (-> (List (Tuple String eff:JsonValue))) (raw) raw)))
      ((None)
       (let ((ct (ring::%ring-ct-lower (.ring-req req))))
         (if (not (ring::%ring-json-ct? ct))
             (eff:eff-fail (HttpUnsupportedMediaType "unsupported_media_type"))
             (match (request-body-string req)
               ((Err _) (eff:eff-fail (HttpBadRequest "invalid_utf8")))
               ((Ok raw)
                (let ((trimmed (eff:str-trim raw)))
                  (if (eff:str-empty? trimmed)
                      (eff:eff-succeed Nil)
                      (match (eff:json-parse-value 128 trimmed)
                        ((Err _) (eff:eff-fail (HttpBadRequest "invalid_json")))
                        ((Ok (eff:JsonObject xs))
                         (do
                           (_ <- (eff:eff-sync (fn () (request-reified-set req "mer:body:json"
                                                                           (lisp (-> eff:RawVal) (xs) xs)))))
                           (eff:eff-succeed xs)))
                        ((Ok _) (eff:eff-fail (HttpBadRequest "invalid_json_object")))))))))))))

  (declare request-body-params ((MerRequest :ctx) -> (eff:Effect :r MerError eff:Params)))
  (define (request-body-params req)
    "Parse and reify a JSON or URL-encoded form body into `eff:Params` via `effect-ring`."
    (match (request-reified-get req "mer:body:params")
      ((Some raw) (eff:eff-succeed (lisp (-> eff:Params) (raw) raw)))
      ((None)
       (match (ring::%parse-body-to-params (.ring-req req))
         ((Err e) (eff:eff-fail (ring-error->mer-error e)))
         ((Ok p)
          (do
            (_ <- (eff:eff-sync (fn () (request-reified-set req "mer:body:params"
                                                            (lisp (-> eff:RawVal) (p) p)))))
            (eff:eff-succeed p)))))))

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
;;; Data-Driven Keyword Request & Env Constructors (`mer:req`, `mer:mer-env`)
;;; ---------------------------------------------------------------------------

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defun %req-pair-list-p (form)
    (cl:and (cl:consp form)
            (cl:every (cl:lambda (entry)
                        (cl:and (cl:consp entry)
                                (cl:= (cl:length entry) 2)
                                (cl:or (cl:keywordp (cl:car entry))
                                       (cl:stringp (cl:car entry)))))
                      form))))

(cl:defmacro mer-req (method path cl:&rest opts)
  "Data-driven keyword constructor for `MerRequest` built directly on `ring:req`:
     (mer:mer-req :post \"/en/orders\"
       :route :create-order
       :headers (:cookie cookie :host \"cafe.mandrill.test\")
       :path-params ((:lang \"en\"))
       :context root)"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "mer:mer-req requires an even keyword plist after METHOD and PATH, got ~S" opts))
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
        (:headers   (cl:setf headers (ri:normalize-header-pairs-form v)))
        (:body      (cl:setf body (cl:if (cl:stringp v) `(eff:octets-from-string ,v) v)))
        (:path-params
         (cl:setf matchdict
                  (cl:cond
                    ((cl:or (cl:null v) (cl:eq v 'coalton:Nil)) 'coalton:Nil)
                    ((cl:and (cl:consp v) (cl:keywordp (cl:first v)))
                     `(coalton:make-list
                       ,@(cl:loop :for (pk pv) :on v :by #'cl:cddr
                                  :collect `(coalton-prelude:Tuple
                                             ,(cl:substitute #\_ #\- (cl:string-downcase (cl:symbol-name pk)))
                                             ,pv))))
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
        (:locale    (cl:setf locale (cl:if (cl:keywordp v) (web:canonicalize-bcp47-keyword v) v)))
        (:trace-hi  (cl:setf trace-hi v))
        (:trace-lo  (cl:setf trace-lo v))
        (:context   (cl:setf context v))
        (cl:otherwise (cl:error "Unknown mer:mer-req option ~S" k))))
    `(%make-mer-request ,req-id ,route-id ,route ,(ri:ring-method-keyword->expr method) ,path ,query
                        ,headers ,body ,matchdict ,nonce ,locale ,trace-hi ,trace-lo ,context)))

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
