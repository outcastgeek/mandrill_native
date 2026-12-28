;;;; cl/effect_ring/dsl.lisp
;;;;
;;;; Authentic Ring Spec 1.5.1 + Fast-Twitch First-Imposition DSL:
;;;; - `ring:def-ring-package` — clean standalone Ring app package
;;;; - `ring:response`, `status`, `header`, `content-type`, `redirect`
;;;; - Bare keywordized Ring response map compilation (`(:status 200 :body "Hi")`,
;;;;   `(:status 201 :json val)`, `(:html (page ...))`, `(:redirect "/..." :flash "...")`,
;;;;   `(:ws-listener ...)`) — ZERO forced `(response ...)` wrapper verb!
;;;; - Ring destructuring (`(:keys (...) :body (inp Schema) :query (q Schema) :path (p Schema) :as req)`)
;;;; - Transparent `LiftRing` on `<-` steps + `IntoRingReturn` on handler/middleware returns
;;;; - `ring:req` pure immutable `RingRequest` constructor for zero-server unit tests

(cl:in-package #:effect-ring)

(coalton-toplevel

  ;; Polymorphic `IntoRingBody` & `IntoCookieList` for frictionless `:body` / `:cookies`

  (define-class (IntoRingBody :b :r)
    (into-ring-body (:b -> (RingBody :r))))

  (define-instance (IntoRingBody (RingBody :r) :r)
    (define (into-ring-body b) b))

  (define-instance (IntoRingBody String :r)
    (define (into-ring-body s) (BodyText s)))

  (define-instance (IntoRingBody eff:Octets :r)
    (define (into-ring-body oct) (BodyBytes oct)))

  (define-instance (IntoRingBody Unit :r)
    (define (into-ring-body _) BodyEmpty))

  (define-instance (IntoRingBody web:StaticFileResponse :r)
    (define (into-ring-body f) (BodyFile f)))

  (define-instance (IntoRingBody (html:SuspenseDocument :r) :r)
    (define (into-ring-body doc) (BodySuspense doc)))

  (define-instance (IntoRingBody (SseSpec :r) :r)
    (define (into-ring-body spec) (BodySse spec)))

  (define-instance (IntoRingBody (WsUpgradeSpec :r) :r)
    (define (into-ring-body spec) (BodyWebSocket spec)))

  (define-class (IntoCookieList :c)
    (into-cookie-list (:c -> (List String))))

  (define-instance (IntoCookieList (List String))
    (define (into-cookie-list xs) xs))

  (define-instance (IntoCookieList String)
    (define (into-cookie-list s) (singleton s)))

  ;; Standard `ring.util.response` Functional Helpers -------------------------

  (declare status ((RingResponse :r) * U16 -> (RingResponse :r)))
  (define (status resp code)
    "Return an updated `RingResponse` with HTTP status `code` (`ring.util.response/status`)."
    (response-with-status resp code))

  (declare header ((RingResponse :r) * String * String -> (RingResponse :r)))
  (define (header resp name val)
    "Return an updated `RingResponse` with header `name` set to `val` (`ring.util.response/header`)."
    (response-with-header resp name val))

  (declare content-type ((RingResponse :r) * String -> (RingResponse :r)))
  (define (content-type resp mime)
    "Return an updated `RingResponse` with `content-type` set to `mime` (`ring.util.response/content-type`)."
    (response-with-header resp "content-type" mime))

  (declare redirect (String -> (RingResponse :r)))
  (define (redirect location)
    "Return a `303 See Other` redirect `RingResponse` (`ring.util.response/redirect`)."
    (%make-ring-response 303
                         (singleton (srv:make-header-pair "location" location))
                         BodyEmpty None Nil))

  (declare %default-content-type-for-body ((RingBody :r) -> (Optional String)))
  (define (%default-content-type-for-body b)
    (match b
      ((BodyEmpty)           None)
      ((BodyText _)          None)
      ((BodyBytes _)         None)
      ((BodyHtml _)          (Some "text/html; charset=utf-8"))
      ((BodyJson _)          (Some "application/json; charset=utf-8"))
      ((BodyFile _)          None)
      ((BodyStream _)        None)
      ((BodySuspense _)      (Some "text/html; charset=utf-8"))
      ((BodySse _)           (Some "text/event-stream; charset=utf-8"))
      ((BodyWebSocket _)     None)
      ((BodyAlreadyStreamed) None)))

  (declare %ensure-default-headers ((RingBody :r) * (List srv:HeaderPair) -> (List srv:HeaderPair)))
  (define (%ensure-default-headers body hdrs)
    (let* ((with-ct (match (%find-header-exact "content-type" hdrs)
                      ((Some _) hdrs)
                      ((None)
                       (match (%default-content-type-for-body body)
                         ((Some ct) (Cons (srv:make-header-pair "content-type" ct) hdrs))
                         ((None)    hdrs))))))
      (match body
        ((BodySse _)
         (match (%find-header-exact "cache-control" with-ct)
           ((Some _) with-ct)
           ((None)   (append with-ct (singleton (srv:make-header-pair "cache-control" "no-cache"))))))
        (_ with-ct))))

  (declare %build-ring-response
           (U16 * (List srv:HeaderPair) * (RingBody :r) * (Optional String) * (List String)
            -> (RingResponse :r)))
  (define (%build-ring-response status-code hdrs body flash-opt cookies)
    (%make-ring-response status-code (%ensure-default-headers body hdrs) body flash-opt cookies))

  ;; Typed Request Parameter & Body Decoding (`eff:Schema`) -------------------

  (declare %ring-ct-lower (RingRequest -> String))
  (define (%ring-ct-lower req)
    (str:downcase (eff:str-trim (eff:opt-or "" (req-header req "content-type")))))

  (declare %ring-json-ct? (String -> Boolean))
  (define (%ring-json-ct? ct)
    (or (eff:str-starts-with? ct "application/json")
        (eff:str-contains? ct "+json")))

  (declare %ring-form-ct? (String -> Boolean))
  (define (%ring-form-ct? ct)
    (eff:str-starts-with? ct "application/x-www-form-urlencoded"))

  (declare %ring-extract-urlencoded-keys (String -> (List String)))
  (define (%ring-extract-urlencoded-keys raw)
    (lisp (-> (List String)) (raw)
      (cl:let* ((trimmed (cl:if (cl:and (cl:plusp (cl:length raw))
                                        (cl:char= (cl:char raw 0) #\?))
                                (cl:subseq raw 1)
                                raw))
                (keys cl:nil)
                (pos 0)
                (len (cl:length trimmed)))
        (cl:loop :while (cl:< pos len) :do
          (cl:let* ((amp (cl:or (cl:position #\& trimmed :start pos) len))
                    (seg (cl:subseq trimmed pos amp))
                    (eqp (cl:position #\= seg))
                    (k   (cl:if eqp (cl:subseq seg 0 eqp) seg)))
            (cl:when (cl:plusp (cl:length k))
              (cl:pushnew k keys :test #'cl:string=))
            (cl:setf pos (cl:1+ amp))))
        (cl:let ((acc (coalton:coalton coalton:Nil)))
          (cl:dolist (k keys acc)
            (cl:setf acc (coalton:call-coalton-function coalton:Cons k acc)))))))

  (declare %ring-collect-pairs
           ((List String) * (String -> (Optional String)) * (List (Tuple String String))
            -> (List (Tuple String String))))
  (define (%ring-collect-pairs keys lookup-fn acc)
    (match keys
      ((Nil) (reverse acc))
      ((Cons k rest)
       (match (lookup-fn k)
         ((Some v) (%ring-collect-pairs rest lookup-fn (Cons (Tuple k v) acc)))
         ((None)   (%ring-collect-pairs rest lookup-fn acc))))))

  (declare %parse-query-to-params ((Optional String) -> eff:Params))
  (define (%parse-query-to-params q-opt)
    (match q-opt
      ((None) (eff:params-empty))
      ((Some q)
       (if (eff:str-empty? q)
           (eff:params-empty)
           (eff:params-from-pairs
            (%ring-collect-pairs (%ring-extract-urlencoded-keys q)
                                 (fn (k) (srv:server-query-param q k))
                                 Nil))))))

  (declare %parse-form-to-params (String * eff:Octets -> eff:Params))
  (define (%parse-form-to-params ct body-octs)
    (let ((raw (eff:result-or "" (eff:octets->string body-octs)))
          (eff-ct (if (eff:str-empty? ct) "application/x-www-form-urlencoded" ct)))
      (if (eff:str-empty? raw)
          (eff:params-empty)
          (eff:params-from-pairs
           (%ring-collect-pairs (%ring-extract-urlencoded-keys raw)
                                (fn (k) (srv:server-form-param eff-ct body-octs k))
                                Nil)))))

  (declare parse-query-params ((Optional String) -> eff:Params))
  (define (parse-query-params q-opt)
    "Parse an optional RFC 3986 query string into immutable `eff:Params` strictly via Rust."
    (%parse-query-to-params q-opt))

  (declare parse-form-params (String * eff:Octets -> eff:Params))
  (define (parse-form-params ct body-octs)
    "Parse an `application/x-www-form-urlencoded` body into immutable `eff:Params` strictly via Rust."
    (%parse-form-to-params ct body-octs))

  (declare %parse-body-to-params (RingRequest -> (Result RingError eff:Params)))
  (define (%parse-body-to-params req)
    (let ((ct (%ring-ct-lower req)))
      (cond
        ((%ring-json-ct? ct)
         (match (req-body-string req)
           ((Err _) (Err (RingBadRequest "invalid_utf8")))
           ((Ok raw)
            (let ((trimmed (eff:str-trim raw)))
              (if (eff:str-empty? trimmed)
                  (Ok (eff:params-empty))
                  ;; Authoritative `serde_json` default recursion depth limit (128).
                  (match (eff:json-parse-value 128 trimmed)
                    ((Err _) (Err (RingBadRequest "invalid_json")))
                    ((Ok jv)
                     (match (eff:params-from-json jv)
                       ((Ok p)  (Ok p))
                       ((Err _) (Err (RingBadRequest "invalid_json_object")))))))))))
        ((or (%ring-form-ct? ct) (eff:str-empty? ct))
         (Ok (%parse-form-to-params ct (.body req))))
        (True
         (Err (RingUnsupportedMediaType "unsupported_media_type"))))))

  (define-class (IntoSchema :s :a (:s -> :a))
    (into-schema (:s -> (eff:Schema :a))))

  (define-instance (IntoSchema (eff:Schema :a) :a)
    (define (into-schema s) s))

  (define-instance (IntoSchema (Void -> (eff:Schema :a)) :a)
    (define (into-schema f) (f)))

  (declare decode-params
           ((IntoSchema :s :a) (FromRingError :e) => :s * eff:Params -> (eff:Effect :r :e :a)))
  (define (decode-params sch p)
    "Decode immutable `eff:Params` through Malli `eff:Schema :a` (value or 0-arg thunk), returning a typed 400 error on failure."
    (match (eff:params-decode (into-schema sch) p)
      ((Ok v)   (eff:eff-succeed v))
      ((Err se) (eff:eff-fail (from-ring-error (RingBadRequest (eff:schema-error-first-message se)))))))

  (declare decode-body
           ((IntoSchema :s :a) (HasRingRequest :req) (FromRingError :e)
            => :s * :req -> (eff:Effect :r :e :a)))
  (define (decode-body sch req)
    "Parse `req` body (JSON or form-urlencoded, reusing `:body-params` if middleware populated it) and decode via `sch`."
    (let* ((rr (as-ring-request req))
           (existing (.body-params rr)))
      (match (eff:params-entries existing)
        ((Nil)
         (match (%parse-body-to-params rr)
           ((Err e) (eff:eff-fail (from-ring-error e)))
           ((Ok p)  (decode-params sch p))))
        (_ (decode-params sch existing)))))

  (declare decode-query
           ((IntoSchema :s :a) (HasRingRequest :req) (FromRingError :e)
            => :s * :req -> (eff:Effect :r :e :a)))
  (define (decode-query sch req)
    "Decode `req` query parameters through Malli `eff:Schema :a`."
    (let* ((rr (as-ring-request req))
           (existing (.query-params rr)))
      (match (eff:params-entries existing)
        ((Nil) (decode-params sch (%parse-query-to-params (.query-string rr))))
        (_     (decode-params sch existing)))))

  (declare decode-path
           ((IntoSchema :s :a) (HasRingRequest :req) (FromRingError :e)
            => :s * :req -> (eff:Effect :r :e :a)))
  (define (decode-path sch req)
    "Decode `req` path parameters through Malli `eff:Schema :a`."
    (decode-params sch (.path-params (as-ring-request req))))

  (declare %ring-recent-logs (Void -> (eff:Effect RingEnv eff:RuntimeError String)))
  (define (%ring-recent-logs) (otel:otel-read-recent-logs))

  (declare %ring-inflight-ops (Void -> (eff:Effect RingEnv eff:RuntimeError String)))
  (define (%ring-inflight-ops) (otel:otel-inflight-ops))

  (declare %ring-inflight-fibers (Void -> (eff:Effect RingEnv eff:RuntimeError (List eff:InFlightFiber))))
  (define (%ring-inflight-fibers) (eff:inflight-fibers)))

;;; Compile-Time Ring Response Map, Destructuring, & Handler/Middleware Compiler

(cl:in-package #:effect-ring-internal)

(eval-when (:compile-toplevel :load-toplevel :execute)

  (defparameter *ring-response-map-keys*
    '(:status :headers :content-type :body :text :bytes :html :json :file
      :stream :suspense :sse :redirect :ws-listener :ws-protocol
      :flash :cookies :already-streamed))

  (defparameter *ring-capability-alist*
    '((:runtime      . (effect:HasRuntime :r))
      (:clock        . (effect:HasClock :r))
      (:blocking     . (effect:HasBlocking :r))
      (:cpu          . (effect:HasCpu :r))
      (:cancellation . (effect:HasCancellation :r))
      (:config       . (effect:HasConfig :r))
      (:random       . (effect:HasRandom :r))
      (:metrics      . (effect:HasMetrics :r))
      (:http-client  . (effect:HasHttpClient :r))
      (:tracing      . (effect:HasTracing :r))
      (:otel         . (effect:HasOtel :r))
      (:sql          . (effect:HasSql :r))
      (:identity     . (effect:HasIdentity :r))
      (:html         . (effect:HasHtml :r))
      (:web          . (effect:HasWeb :r))
      (:cms          . (effect:HasCms :r))
      (:i18n         . (effect:HasI18n :r))))

  (defun %normalize-ring-caps (caps)
    (when caps
      (let ((xs (if (listp caps) caps (list caps))))
        (mapcar (lambda (c)
                  (cond
                    ((consp c) c)
                    ((keywordp c)
                     (or (cdr (assoc c *ring-capability-alist* :test #'eq))
                         (error "Unknown Ring capability keyword ~S" c)))
                    (t c)))
                xs))))

  (defun ring-method-keyword->expr (m)
    (if (keywordp m)
        (case m
          (:get     'effect-server:MethodGet)
          (:post    'effect-server:MethodPost)
          (:put     'effect-server:MethodPut)
          (:patch   'effect-server:MethodPatch)
          (:delete  'effect-server:MethodDelete)
          (:head    'effect-server:MethodHead)
          (:options 'effect-server:MethodOptions)
          (:any     'effect-server:MethodAny)
          (otherwise (error "Unknown HTTP method keyword ~S" m)))
        m))

  (defun ring-scheme-keyword->expr (s)
    (if (keywordp s)
        (case s
          (:http  'effect-ring:SchemeHttp)
          (:https 'effect-ring:SchemeHttps)
          (:ws    'effect-ring:SchemeWs)
          (:wss   'effect-ring:SchemeWss)
          (otherwise (error "Unknown Ring scheme keyword ~S (allowed: :http :https :ws :wss)" s)))
        s))

  (defun %pair-list-form-p (form)
    (and (consp form)
         (every (lambda (entry)
                  (and (consp entry)
                       (= (length entry) 2)
                       (or (keywordp (first entry)) (stringp (first entry)))))
                form)))

  (defun normalize-header-pairs-form (form)
    "Compile header spec in any of 3 shapes into `(List srv:HeaderPair)`:
       - keyword plist `(:x-app \"demo\" :content-type \"text/plain\")`
       - pair list     `((:x-app \"demo\") (\"x-b\" \"2\"))`
       - dynamic Coalton `(List srv:HeaderPair)` expression."
    (cond
      ((or (null form) (eq form 'coalton:Nil)) 'coalton:Nil)
      ((and (consp form) (keywordp (first form)))
       (unless (evenp (length form))
         (error "Header plist must have even length, got ~S" form))
       `(coalton:make-list
         ,@(loop for (k v) on form by #'cddr
                 collect `(effect-server:make-header-pair ,(ring-header-key->string k) ,v))))
      ((%pair-list-form-p form)
       `(coalton:make-list
         ,@(mapcar (lambda (pair)
                     `(effect-server:make-header-pair ,(ring-header-key->string (first pair))
                                                      ,(second pair)))
                   form)))
      (t form)))

  (defun ring-response-map-head-p (form)
    "True when FORM is a bare Clojure/Ring keywordized response map literal."
    (and (consp form)
         (keywordp (first form))
         (member (first form) *ring-response-map-keys* :test #'eq)))

  (defun expand-ring-response-map (plist)
    "Compile a keywordized Ring response map plist into typed `effect-ring:%build-ring-response`."
    (unless (evenp (length plist))
      (error "Ring response map requires an even keyword plist, got ~S" plist))
    (let ((status-expr nil)
          (hdrs-form 'coalton:Nil)
          (ct-expr nil)
          (body-kind nil)
          (body-expr nil)
          (ws-proto 'coalton-prelude:None)
          (flash-expr 'coalton-prelude:None)
          (cookies-expr 'coalton:Nil))
      (let ((body-keys '(:body :text :bytes :html :json :file :stream :suspense :sse :redirect :ws-listener)))
        (flet ((set-body (kind expr)
                 (when body-kind
                   (error "Ring response map specifies conflicting body keys ~S and ~S" body-kind kind))
                 (setf body-kind kind body-expr expr)))
          (loop for (k v) on plist by #'cddr do
            (cond
              ((member k body-keys :test #'eq)
               (set-body k v))
              (t
               (case k
                 (:status           (setf status-expr v))
                 (:headers          (setf hdrs-form (normalize-header-pairs-form v)))
                 (:content-type     (setf ct-expr v))
                 (:ws-protocol      (setf ws-proto (cond
                                                     ((or (null v) (eq v 'coalton-prelude:None)) 'coalton-prelude:None)
                                                     ((and (consp v) (eq (first v) 'coalton-prelude:Some)) v)
                                                     (t `(coalton-prelude:Some ,v)))))
                 (:already-streamed (when (effect-internal:opt-true-p v) (set-body :already-streamed t)))
                 (:flash            (setf flash-expr (cond
                                                       ((or (null v) (eq v 'coalton-prelude:None)) 'coalton-prelude:None)
                                                       ((and (consp v) (eq (first v) 'coalton-prelude:Some)) v)
                                                       (t `(coalton-prelude:Some ,v)))))
                 (:cookies          (setf cookies-expr `(effect-ring::into-cookie-list ,v)))
                 (otherwise
                  (error "Unknown Ring response map key ~S (allowed: ~{~S~^ ~})" k *ring-response-map-keys*))))))))
      (let* ((eff-status (or status-expr
                             (case body-kind
                               (:redirect 303)
                               (:ws-listener 101)
                               (otherwise 200))))
             (eff-body
               (case body-kind
                 ((nil)            'effect-ring:BodyEmpty)
                 (:body            `(effect-ring::into-ring-body ,body-expr))
                 (:text            `(effect-ring:BodyText ,body-expr))
                 (:bytes           `(effect-ring:BodyBytes ,body-expr))
                 (:html            `(effect-ring:BodyHtml ,body-expr))
                 (:json            (let ((w (gensym "JW-")))
                                     `(effect-ring:BodyJson
                                       (coalton:fn (,w) (effect:json-write-into ,w ,body-expr)))))
                 (:file            `(effect-ring:BodyFile ,body-expr))
                 (:stream          `(effect-ring:BodyStream ,body-expr))
                 (:suspense        `(effect-ring:BodySuspense ,body-expr))
                 (:sse             `(effect-ring:BodySse (effect-ring:make-sse-spec ,body-expr)))
                 (:redirect        'effect-ring:BodyEmpty)
                 (:ws-listener     `(effect-ring:BodyWebSocket
                                     (effect-ring:make-ws-upgrade-spec ,body-expr ,ws-proto)))
                 (:already-streamed 'effect-ring:BodyAlreadyStreamed)))
             (hdrs-with-loc
               (if (eq body-kind :redirect)
                   `(coalton:Cons (effect-server:make-header-pair "location" ,body-expr) ,hdrs-form)
                   hdrs-form))
             (hdrs-with-ct
               (if ct-expr
                   `(coalton:Cons (effect-server:make-header-pair "content-type" ,ct-expr) ,hdrs-with-loc)
                   hdrs-with-loc)))
        `(effect-ring::%build-ring-response ,eff-status ,hdrs-with-ct ,eff-body ,flash-expr ,cookies-expr))))

  (defparameter *ring-pure-response-heads*
    '(effect-ring:response
      effect-ring:status
      effect-ring:header
      effect-ring:content-type
      effect-ring:redirect
      effect-ring:ws-response
      effect-ring:sse-response
      effect-ring:datastar-sse-response
      effect-ring:response-with-status
      effect-ring:response-with-headers
      effect-ring:response-with-body
      effect-ring:response-with-flash
      effect-ring:response-with-cookies
      effect-ring:response-with-header
      effect-ring:response-add-header
      effect-ring:response-with-cookie
      effect-ring:ring-error->response
      effect-ring:assoc
      effect-ring:assoc-in
      effect-ring:dissoc))

  (defparameter *ring-error-poly-effect-names*
    '("EFF-SYNC" "EFF-SUCCEED" "EFF-UNIT" "EFF-ASK" "EFF-ASKS" "EFF-IGNORE"
      "EFF-FOLD" "EFF-FOLD-CAUSE" "EFF-EXIT" "EFF-EITHER" "EFF-OPTION"
      "REF-MAKE" "REF-GET" "REF-SET" "REF-MODIFY" "REF-UPDATE"
      "CANCELLATION-NEW" "CANCELLATION-CANCELLED?" "CANCELLATION-CANCEL"
      "SCOPE-ADD-FINALIZER"
      "WS-OPEN?"
      "DECODE-PARAMS" "DECODE-BODY" "DECODE-QUERY" "DECODE-PATH"
      "RUNTIME-COUNTER-INC!" "RUNTIME-COUNTER-GET" "REQUEST-SET-RENDER-PAYLOAD!"
      "LOG!" "METRIC!" "CURRENT-SPAN"))

  (defparameter *ring-known-effect-tail-names*
    '("EFF-MAP" "EFF-FLAT-MAP" "EFF-MAP-ERROR" "EFF-BRACKET" "EFF-ENSURING"
      "EFF-FROM-RESULT" "EFF-FROM-OPTIONAL"
      "RENDER-HTML-RESPONSE" "RENDER-DATASTAR-PATCH-RESPONSE" "RENDER-DATASTAR-SIGNALS-RESPONSE"
      "RENDER-JSON-PAYLOAD-NOW" "RENDER-HTML-PAYLOAD-NOW"
      "RENDER-TO-RESPONSE" "RENDER-WITH-BEFORE-RENDER"
      "FLASH-REDIRECT!" "STATIC-FILE-RESPONSE"))

  (defun %into-error-fn-for-lift (lift-step-fn)
    (let ((pkg (and (symbolp lift-step-fn) (symbol-package lift-step-fn))))
      (if (and pkg (string= (package-name pkg) "MER/DSL"))
          (find-symbol "INTO-MER-ERROR" pkg)
          'effect-ring:into-ring-error)))

  (defun %error-poly-effect-form-p (expr)
    (and (consp expr)
         (symbolp (first expr))
         (member (symbol-name (first expr)) *ring-error-poly-effect-names* :test #'string-equal)))

  (defun %do-bind-step-p (form)
    (and (consp form)
         (>= (length form) 3)
         (symbolp (second form))
         (string= (symbol-name (second form)) "<-")))

  (defun %do-let-step-p (form)
    (and (consp form)
         (>= (length form) 4)
         (symbolp (first form))
         (string-equal (symbol-name (first form)) "LET")
         (symbolp (third form))
         (string= (symbol-name (third form)) "=")))

  (defun %split-with-span-args (args)
    "Split `(cdr expr)` of `(effect-otel:with-span name ...)` into
     `(values span-name kw-opts body-forms)`, collecting leading keyword option
     pairs whose key is in `(:kind :level :parent :attrs)`."
    (let ((span-name (first args))
          (rest (rest args))
          (kw-opts nil))
      (loop while (and (consp rest)
                       (consp (cdr rest))
                       (member (first rest) '(:kind :level :parent :attrs) :test #'eq))
            do (let ((k (pop rest))
                     (v (pop rest)))
                 (push k kw-opts)
                 (push v kw-opts)))
      (values span-name (nreverse kw-opts) rest)))

  (defun %lift-body-steps (steps lift-step-fn)
    "Lift a sequence of `do` steps (`let x = ...`, `v <- rhs`, or bare statements)
     using LIFT-STEP-FN without forcing a `RingResponse` return type."
    (mapcar (lambda (step)
              (cond
                ((%do-let-step-p step) step)
                ((%do-bind-step-p step)
                 (let ((var (first step))
                       (rhs (third step)))
                   `(,var coalton:<- ,(%lift-step-rhs rhs lift-step-fn))))
                (t (%lift-step-rhs step lift-step-fn))))
            steps))

  (defun %lift-step-rhs (rhs lift-step-fn)
    "Wrap a `<-` RHS expression in LIFT-STEP-FN unless it is error-polymorphic (`eff-sync`, `ref-*`, etc.)."
    (cond
      ((%error-poly-effect-form-p rhs) rhs)
      ((and (consp rhs) (eq (first rhs) 'effect-otel:with-span))
       (multiple-value-bind (span-name kw-opts body-forms)
           (%split-with-span-args (rest rhs))
         `(effect-otel:with-span ,span-name ,@kw-opts
            ,@(%lift-body-steps body-forms lift-step-fn))))
      ((and (consp rhs) (eq (first rhs) 'effect:eff-when) (= (length rhs) 3))
       `(effect:eff-when ,(second rhs) ,(%lift-step-rhs (third rhs) lift-step-fn)))
      ((and (consp rhs) (eq (first rhs) 'effect:eff-unless) (= (length rhs) 3))
       `(effect:eff-unless ,(second rhs) ,(%lift-step-rhs (third rhs) lift-step-fn)))
      ((and (consp rhs) (eq (first rhs) 'effect:eff-void) (= (length rhs) 2))
       `(effect:eff-void ,(%lift-step-rhs (second rhs) lift-step-fn)))
      ((and (consp rhs) (eq (first rhs) 'effect:eff-fail) (= (length rhs) 2))
       `(effect:eff-fail (,(%into-error-fn-for-lift lift-step-fn) ,(second rhs))))
      ((and (consp rhs) (eq (first rhs) 'effect:eff-catch-all))
       rhs)
      (t `(,lift-step-fn ,rhs))))

  (defun %transform-tail-expr (expr lift-return-fn &optional (lift-step-fn 'effect-ring:lift-ring))
    "Rewrite bare keywordized Ring response maps in tail positions and wrap leaves with LIFT-RETURN-FN."
    (cond
      ((ring-response-map-head-p expr)
       `(effect:eff-succeed ,(expand-ring-response-map expr)))
      ((stringp expr)
       `(effect:eff-succeed ,expr))
      ((not (consp expr))
       `(,lift-return-fn ,expr))
      (t
       (let ((head (first expr)))
         (cond
           ((member head *ring-pure-response-heads* :test #'eq)
            `(effect:eff-succeed ,expr))
           ((and (symbolp head) (string-equal (symbol-name head) "MER-ERROR->RESPONSE"))
            `(effect:eff-succeed ,expr))
           ((eq head 'effect:eff-succeed)
            (let ((val (second expr)))
              (if (ring-response-map-head-p val)
                  `(effect:eff-succeed ,(expand-ring-response-map val))
                  expr)))
           ((eq head 'effect:eff-fail)
            `(effect:eff-fail (,(%into-error-fn-for-lift lift-step-fn) ,(second expr))))
           ((and (symbolp head)
                 (member (symbol-name head) *ring-known-effect-tail-names* :test #'string-equal))
            `(,lift-step-fn ,expr))
           ((eq head 'coalton:if)
            (destructuring-bind (op test then else) expr
              `(,op ,test
                    ,(%transform-tail-expr then lift-return-fn lift-step-fn)
                    ,(%transform-tail-expr else lift-return-fn lift-step-fn))))
           ((eq head 'coalton:cond)
            `(coalton:cond
               ,@(mapcar (lambda (clause)
                           (let ((test (first clause))
                                 (forms (rest clause)))
                             `(,test ,@(butlast forms)
                                     ,(%transform-tail-expr (car (last forms)) lift-return-fn lift-step-fn))))
                         (rest expr))))
           ((eq head 'coalton:match)
            `(coalton:match ,(second expr)
               ,@(mapcar (lambda (clause)
                           (let ((pat (first clause))
                                 (forms (rest clause)))
                             `(,pat ,@(butlast forms)
                                    ,(%transform-tail-expr (car (last forms)) lift-return-fn lift-step-fn))))
                         (cddr expr))))
           ((member head '(coalton:let coalton:let*) :test #'eq)
            (let ((bindings (second expr))
                  (forms (cddr expr)))
              `(,head ,bindings
                      ,@(butlast forms)
                      ,(%transform-tail-expr (car (last forms)) lift-return-fn lift-step-fn))))
           ((eq head 'coalton:progn)
            (let ((forms (rest expr)))
              `(coalton:progn
                 ,@(butlast forms)
                 ,(%transform-tail-expr (car (last forms)) lift-return-fn lift-step-fn))))
           ((eq head 'coalton:do)
            (transform-ring-body-exprs (rest expr)
                                       :lift-step-fn lift-step-fn
                                       :lift-return-fn lift-return-fn))
           ((eq head 'effect-otel:with-span)
            (multiple-value-bind (span-name kw-opts body-forms)
                (%split-with-span-args (rest expr))
              (let ((compiled-body (transform-ring-body-exprs body-forms
                                                               :lift-step-fn lift-step-fn
                                                               :lift-return-fn lift-return-fn)))
                `(effect-otel:with-span ,span-name ,@kw-opts ,compiled-body))))
           ((eq head 'effect:eff-catch-all)
            (destructuring-bind (op body-e handler-e) expr
              `(,op ,(%transform-tail-expr body-e lift-return-fn lift-step-fn)
                    ,(if (and (consp handler-e) (eq (first handler-e) 'coalton:fn) (>= (length handler-e) 3))
                         (let ((params (second handler-e))
                               (hforms (cddr handler-e)))
                           `(coalton:fn ,params
                              ,@(butlast hforms)
                              ,(%transform-tail-expr (car (last hforms)) lift-return-fn lift-step-fn)))
                         handler-e))))
           (t
            `(,lift-return-fn ,expr)))))))

  (defun transform-ring-body-exprs (forms &key (prefix-steps nil)
                                               (lift-step-fn 'effect-ring:lift-ring)
                                               (lift-return-fn 'effect-ring:into-ring-return))
    "Compile a sequence of handler/middleware body expressions with automatic `<-` error lifting,
     bare keywordized Ring response map compilation, and automatic return lifting."
    (unless forms
      (error "Handler/middleware body must not be empty"))
    (let* ((init-forms    (butlast forms))
           (last-form     (car (last forms)))
           (lifted-prefix (%lift-body-steps prefix-steps lift-step-fn))
           (lifted-init   (%lift-body-steps init-forms lift-step-fn))
           (lifted-last   (%transform-tail-expr last-form lift-return-fn lift-step-fn))
           (all-steps     (append lifted-prefix lifted-init (list lifted-last))))
      (if (= (length all-steps) 1)
          (first all-steps)
          `(coalton:do ,@all-steps))))

  (defun expand-ring-destructure (param-spec &key (default-type 'effect-ring:RingRequest)
                                                  (decode-body-fn 'effect-ring:decode-body)
                                                  (decode-query-fn 'effect-ring:decode-query)
                                                  (decode-path-fn 'effect-ring:decode-path))
    "Parse a Ring parameter spec into `(values req-var req-type prefix-do-steps)`.
     Supported forms:
       req
       (req Type)
       (:keys (uri request-method path-params ...) :body (inp Schema) :query (q Schema) :path (p Schema) :as req)"
    (cond
      ((symbolp param-spec)
       (values param-spec default-type nil))
      ((and (consp param-spec) (not (keywordp (first param-spec))))
       (values (first param-spec) (effect-internal:resolve-type-spec (second param-spec)) nil))
      ((and (consp param-spec) (keywordp (first param-spec)))
       (unless (evenp (length param-spec))
         (error "Ring parameter destructuring expects an even keyword plist, got ~S" param-spec))
       (let ((req-var (or (getf param-spec :as) (gensym "REQ-")))
             (req-ty  (or (let ((ty (getf param-spec :type)))
                            (when ty (effect-internal:resolve-type-spec ty)))
                          default-type))
             (steps nil))
         (loop for (k v) on param-spec by #'cddr do
           (case k
             (:as   nil)
             (:type nil)
             (:keys
              (dolist (sym v)
                (let ((kw (intern (symbol-name sym) :keyword)))
                  (push `(coalton:let ,sym coalton:= (effect-ring:get ,req-var ,kw)) steps))))
             (:body
              (unless (and (consp v) (= (length v) 2))
                (error ":body destructuring expects `(var Schema)`, got ~S" v))
              (push `(,(first v) coalton:<- (,decode-body-fn ,(second v) (effect-ring:as-ring-request ,req-var))) steps))
             (:query
              (unless (and (consp v) (= (length v) 2))
                (error ":query destructuring expects `(var Schema)`, got ~S" v))
              (push `(,(first v) coalton:<- (,decode-query-fn ,(second v) (effect-ring:as-ring-request ,req-var))) steps))
             (:path
              (unless (and (consp v) (= (length v) 2))
                (error ":path destructuring expects `(var Schema)`, got ~S" v))
              (push `(,(first v) coalton:<- (,decode-path-fn ,(second v) (effect-ring:as-ring-request ,req-var))) steps))
             (otherwise
              (error "Unknown Ring destructuring key ~S (allowed: :keys :body :query :path :as :type)" k))))
         (values req-var req-ty (nreverse steps))))
      (t (error "Invalid Ring parameter specification ~S" param-spec))))

  (defparameter *def-handler-hooks* nil
    "Compile-time `def-handler` extension hooks `(predicate . expander)` registered by higher layers (e.g., MER).")

  (defun register-def-handler-hook (predicate expander)
    "Register a compile-time `def-handler` specialization hook (replaces any hook with identical predicate)."
    (setf *def-handler-hooks*
          (cons (cons predicate expander)
                (remove predicate *def-handler-hooks* :key #'car :test #'eq))))

  (defun parse-ring-handler-options (clauses-and-body)
    (let ((env-type 'effect-ring:RingEnv)
          (has-env nil)
          (capabilities nil)
          (error-type 'effect-ring:RingError)
          (export-opt :auto)
          (body clauses-and-body))
      (loop while (and body (keywordp (first body))
                       (member (first body) '(:env :capabilities :error :export) :test #'eq))
            do (let ((k (pop body)) (v (pop body)))
                 (case k
                   (:env          (setf env-type v has-env t))
                   (:capabilities (setf capabilities (%normalize-ring-caps v)))
                   (:error        (setf error-type v))
                   (:export       (setf export-opt v)))))
      (values (if (and capabilities (not has-env)) :r env-type)
              capabilities error-type export-opt body)))

  (defun parse-ring-middleware-options (clauses-and-body)
    (let ((env-type 'effect-ring:RingEnv)
          (has-env nil)
          (capabilities nil)
          (error-type 'effect-ring:RingError)
          (export-opt :auto)
          (before-expr nil)
          (after-expr nil)
          (body clauses-and-body))
      (loop while (and body (keywordp (first body))
                       (member (first body) '(:env :capabilities :error :export :before :after) :test #'eq))
            do (let ((k (pop body)) (v (pop body)))
                 (case k
                   (:env          (setf env-type v has-env t))
                   (:capabilities (setf capabilities (%normalize-ring-caps v)))
                   (:error        (setf error-type v))
                   (:export       (setf export-opt v))
                   (:before       (setf before-expr v))
                   (:after        (setf after-expr v)))))
      (values (if (and capabilities (not has-env)) :r env-type)
              capabilities error-type export-opt before-expr after-expr body))))

(cl:in-package #:effect-ring)

;;; Public Ring Package, Response, Request, Handler, & Middleware Macros ------

(cl:defmacro def-ring-package (name cl:&rest extra-options)
  "Define a standalone Ring application package using `#:coalton`, `#:coalton-prelude`,
   and `#:effect-ring` (with auto-export enabled by default)."
  (cl:let ((auto-export-p cl:t)
           (pkg-clauses cl:nil)
           (rest extra-options))
    (cl:loop :while rest :do
      (cl:let ((item (cl:pop rest)))
        (cl:cond
          ((cl:eq item :auto-export)
           (cl:setf auto-export-p (rt:opt-true-p (cl:pop rest))))
          ((cl:and (cl:consp item) (cl:eq (cl:first item) :auto-export))
           (cl:setf auto-export-p (rt:opt-true-p (cl:second item))))
          (cl:t (cl:push item pkg-clauses)))))
    (cl:let ((defpkg-form
               `(cl:defpackage ,name
                  (:use #:coalton #:coalton-prelude #:effect-ring)
                  (:local-nicknames
                   (#:eff      #:effect)
                   (#:tok      #:effect-tokio)
                   (#:srv      #:effect-server)
                   (#:html     #:effect-html)
                   (#:id       #:effect-server-identity)
                   (#:web      #:effect-server-web)
                   (#:otel     #:effect-otel)
                   (#:ring     #:effect-ring)
                   (#:ring-mw  #:effect-ring-middleware)
                   (#:ring-ws  #:effect-ring-ws)
                   (#:rtest    #:effect-ring-testing)
                   (#:str      #:coalton/string))
                  ,@(cl:nreverse pkg-clauses))))
      (cl:if auto-export-p
             `(cl:eval-when (:compile-toplevel :load-toplevel :execute)
                (cl:unless (cl:find-package ',name)
                  ,defpkg-form)
                (rt:enable-auto-export ',name))
             defpkg-form))))

(cl:defmacro response (cl:&rest args)
  "Construct an immutable Ring Spec 1.5.1 `RingResponse`:
     (response \"Hello\")
     (response :status 201 :headers (:x-app \"demo\") :body \"Created\")
     (response :status 200 :json payload)
     (response :html (page ...))
     (response :redirect \"/login\" :flash \"Signed out\")
     (response :ws-listener listener)"
  (cl:cond
    ((cl:null args)
     `(%build-ring-response 200 coalton:Nil BodyEmpty coalton-prelude:None coalton:Nil))
    ((cl:and (cl:= (cl:length args) 1) (cl:not (cl:keywordp (cl:first args))))
     `(%build-ring-response 200 coalton:Nil (into-ring-body ,(cl:first args)) coalton-prelude:None coalton:Nil))
    (cl:t
     (ri:expand-ring-response-map args))))

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defparameter *ring-req-field-specs*
    (cl:list
     (cl:list :server-port  80                 #'cl:identity)
     (cl:list :server-name  ""                 #'cl:identity)
     (cl:list :remote-addr  "127.0.0.1"        #'cl:identity)
     (cl:list :uri          "/"                #'cl:identity)
     (cl:list :query-string 'coalton-prelude:None
              (cl:lambda (v)
                (cl:cond
                  ((cl:or (cl:null v) (cl:eq v 'coalton-prelude:None)) 'coalton-prelude:None)
                  ((cl:and (cl:stringp v) (cl:zerop (cl:length v))) 'coalton-prelude:None)
                  ((cl:and (cl:consp v) (cl:eq (cl:first v) 'coalton-prelude:Some)) v)
                  (cl:t `(coalton-prelude:Some ,v)))))
     (cl:list :scheme       'SchemeHttp        #'ri:ring-scheme-keyword->expr)
     (cl:list :request-method 'srv:MethodGet   #'ri:ring-method-keyword->expr)
     (cl:list :protocol     "HTTP/1.1"         #'cl:identity)
     (cl:list :headers      'coalton:Nil       #'ri:normalize-header-pairs-form)
     (cl:list :body         '(eff:octets-empty)
              (cl:lambda (v) (cl:if (cl:stringp v) `(eff:octets-from-string ,v) v)))
     (cl:list :request-id   0                  #'cl:identity)
     (cl:list :route-id     0                  #'cl:identity)
     (cl:list :is-websocket 'coalton:False
              (cl:lambda (v) (cl:if (rt:opt-true-p v) 'coalton:True 'coalton:False)))
     (cl:list :csp-nonce    ""                 #'cl:identity)
     (cl:list :locale       "en-US"
              (cl:lambda (v) (cl:if (cl:keywordp v) (web:canonicalize-bcp47-keyword v) v)))
     (cl:list :trace-hi     0                  #'cl:identity)
     (cl:list :trace-lo     0                  #'cl:identity)
     (cl:list :path-params  '(eff:params-empty)
              (cl:lambda (v)
                (cl:cond
                  ((cl:and (cl:consp v) (cl:keywordp (cl:first v)))
                   `(eff:params-from-pairs
                     (coalton:make-list
                      ,@(cl:loop :for (pk pv) :on v :by #'cl:cddr
                                 :collect `(coalton-prelude:Tuple ,(ri:ring-key->string pk) ,pv)))))
                  (cl:t v)))))))

(cl:defmacro req (cl:&rest args)
  "Data-driven Clojure/Ring pure `RingRequest` constructor for zero-server unit tests:
     (ring:req :request-method :get :uri \"/hello\" :headers (:accept \"application/json\"))
     (ring:req :post \"/orders\" :body \"{\\\"item\\\":\\\"latte\\\"}\" :headers (:content-type \"application/json\"))"
  (cl:let* ((positional-p (cl:and (cl:>= (cl:length args) 2)
                                  (cl:not (cl:assoc (cl:first args) *ring-req-field-specs* :test #'cl:eq))))
            (plist (cl:if positional-p
                          (cl:list* :request-method (cl:first args) :uri (cl:second args) (cl:cddr args))
                          args)))
    (cl:unless (cl:evenp (cl:length plist))
      (cl:error "ring:req expects an even keyword plist, got ~S" plist))
    (cl:let ((vals (cl:make-hash-table :test #'cl:eq)))
      (cl:dolist (spec *ring-req-field-specs*)
        (cl:setf (cl:gethash (cl:first spec) vals) (cl:second spec)))
      (cl:loop :for (k v) :on plist :by #'cl:cddr :do
        (cl:let ((spec (cl:assoc k *ring-req-field-specs* :test #'cl:eq)))
          (cl:unless spec
            (cl:error "Unknown ring:req option ~S" k))
          (cl:setf (cl:gethash k vals) (cl:funcall (cl:third spec) v))))
      `(%make-ring-request
        ,@(cl:mapcar (cl:lambda (spec) (cl:gethash (cl:first spec) vals))
                     *ring-req-field-specs*)))))

(rt:defmacro! def-handler (name (req-spec) cl:&body clauses-and-body)
  "Define a First-Imposition Ring Spec 1.5.1 (or MER) handler with:
   - Ring destructuring: `(def-handler greet ((:keys (uri path-params) :query (q Q) :as req)) ...)`
   - Bare keywordized Ring response maps: `(:status 200 :headers (:x-a \"1\") :body \"Hello\")`
   - Transparent `Effect`/`Result` auto-lifting on `<-` and pure `RingResponse` return lifting."
  (cl:dolist (hook ri:*def-handler-hooks*)
    (cl:when (cl:funcall (cl:car hook) name req-spec clauses-and-body)
      (cl:return-from def-handler (cl:funcall (cl:cdr hook) name req-spec clauses-and-body))))
  (cl:multiple-value-bind (env-type capabilities error-type export-opt body)
      (ri:parse-ring-handler-options clauses-and-body)
    (cl:let* ((docstring (cl:when (cl:and (cl:> (cl:length body) 1) (cl:stringp (cl:first body)))
                           (cl:pop body))))
      (cl:multiple-value-bind (req-var req-type prefix-steps)
          (ri:expand-ring-destructure req-spec)
        (cl:let* ((fn-sig `(,req-type coalton:-> (eff:Effect ,env-type ,error-type (RingResponse ,env-type))))
                  (full-sig (cl:if capabilities `(,@capabilities coalton:=> ,@fn-sig) fn-sig))
                  (compiled (ri:transform-ring-body-exprs body :prefix-steps prefix-steps)))
          (rt:maybe-wrap-export
           export-opt (cl:list name)
           `(coalton:coalton-toplevel
              (coalton:declare ,name ,full-sig)
              (coalton:define (,name ,req-var)
                ,@(cl:when docstring (cl:list docstring))
                ,compiled))))))))

(rt:defmacro! def-middleware (name lambda-args cl:&body clauses-and-body)
  "Define a First-Imposition Ring middleware in either around-style or declarative `:before`/`:after` style:
     (def-middleware wrap-trace (next req)
       (resp <- (next req))
       (assoc-in resp (:headers :x-traced) \"1\"))

     (def-middleware wrap-hdr ()
       :after (fn (_req resp) (assoc-in resp (:headers :x-app) \"demo\")))"
  (cl:multiple-value-bind (env-type capabilities error-type export-opt before-expr after-expr body)
      (ri:parse-ring-middleware-options clauses-and-body)
    (cl:let* ((handler-ty `(RingRequest coalton:-> (eff:Effect ,env-type ,error-type (RingResponse ,env-type))))
              (mw-sig `(,handler-ty coalton:-> ,handler-ty))
              (full-sig (cl:if capabilities `(,@capabilities coalton:=> ,@mw-sig) mw-sig)))
      (cl:cond
        ((cl:or before-expr after-expr)
         (cl:let ((body-expr
                    (cl:cond
                      ((cl:and before-expr after-expr) `(wrap-request-response ,before-expr ,after-expr))
                      (before-expr                     `(wrap-request ,before-expr))
                      (cl:t                            `(wrap-response ,after-expr)))))
           (rt:maybe-wrap-export
            export-opt (cl:list name)
            `(coalton:coalton-toplevel
               (coalton:declare ,name ,full-sig)
               (coalton:define ,name ,body-expr)))))
        (cl:t
         (cl:unless (cl:= (cl:length lambda-args) 2)
           (cl:error "def-middleware ~S expects `(next req-spec)` (or `()` with `:before`/`:after`), got ~S"
                     name lambda-args))
         (cl:let ((docstring (cl:when (cl:and (cl:> (cl:length body) 1) (cl:stringp (cl:first body)))
                               (cl:pop body)))
                  (next-var (cl:first lambda-args))
                  (req-spec (cl:second lambda-args)))
           (cl:multiple-value-bind (req-var _req-ty prefix-steps)
               (ri:expand-ring-destructure req-spec)
             (cl:declare (cl:ignore _req-ty))
             (cl:let ((compiled (ri:transform-ring-body-exprs body :prefix-steps prefix-steps)))
               (rt:maybe-wrap-export
                export-opt (cl:list name)
                `(coalton:coalton-toplevel
                   (coalton:declare ,name ,full-sig)
                   (coalton:define (,name ,next-var)
                     ,@(cl:when docstring (cl:list docstring))
                     (coalton:fn (,req-var)
                       ,compiled))))))))))))
