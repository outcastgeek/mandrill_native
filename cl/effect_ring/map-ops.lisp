;;;; cl/effect_ring/map-ops.lisp
;;;;
;;;; Universal Clojure-style keywordized immutable map operations:
;;;;   (get m :key [default])
;;;;   (get-in m (:k1 :k2 ...) [default])
;;;;   (assoc m :k1 v1 :k2 v2 ...)
;;;;   (assoc-in m (:k1 :k2 ...) v)
;;;;   (dissoc m :k1 :k2 ...)
;;;;
;;;; Compiles statically in Coalton 0.2 across `RingRequest`, `RingResponse :r`,
;;;; `eff:Params`, `(List srv:HeaderPair)`, `(List (Tuple String String))`,
;;;; `eff:JsonValue`, and any typed `RingKey` registered via `def-ring-key`.

(cl:in-package #:effect-ring)

(coalton-toplevel

  ;; 1. Polymorphic `StringMap` Over Key-Value Collections --------------------

  (declare %params-remove-key (String * (List (Tuple String eff:JsonValue)) -> (List (Tuple String eff:JsonValue))))
  (define (%params-remove-key target xs)
    (match xs
      ((Nil) Nil)
      ((Cons (Tuple k v) rest)
       (if (== k target)
           (%params-remove-key target rest)
           (Cons (Tuple k v) (%params-remove-key target rest))))))

  (declare params-dissoc (String * eff:Params -> eff:Params))
  (define (params-dissoc key p)
    "Immutably remove `key` from `eff:Params`."
    (match (eff:params-from-json (eff:JsonObject (%params-remove-key key (eff:params-entries p))))
      ((Ok next) next)
      ((Err _)   p)))

  (declare %kebab->snake (String -> String))
  (define (%kebab->snake s)
    (lisp (-> String) (s) (cl:substitute #\_ #\- s)))

  (declare %params-lookup-smart (String * eff:Params -> (Optional String)))
  (define (%params-lookup-smart key p)
    (match (eff:params-get key p)
      ((Some v) (Some v))
      ((None)
       (let ((snake (%kebab->snake key)))
         (if (== snake key)
             None
             (eff:params-get snake p))))))

  (declare %headers-remove-ci (String * (List srv:HeaderPair) -> (List srv:HeaderPair)))
  (define (%headers-remove-ci lower-name hdrs)
    (match hdrs
      ((Nil) Nil)
      ((Cons pair rest)
       (if (== (str:downcase (srv:header-pair-name pair)) lower-name)
           (%headers-remove-ci lower-name rest)
           (Cons pair (%headers-remove-ci lower-name rest))))))

  (declare %assoc-list-get (String * (List (Tuple String String)) -> (Optional String)))
  (define (%assoc-list-get key xs)
    (match xs
      ((Nil) None)
      ((Cons (Tuple k v) rest) (if (== k key) (Some v) (%assoc-list-get key rest)))))

  (declare %assoc-list-put (String * String * (List (Tuple String String)) -> (List (Tuple String String))))
  (define (%assoc-list-put key val xs)
    (match xs
      ((Nil) (singleton (Tuple key val)))
      ((Cons (Tuple k v) rest)
       (if (== k key)
           (Cons (Tuple key val) rest)
           (Cons (Tuple k v) (%assoc-list-put key val rest))))))

  (declare %assoc-list-remove (String * (List (Tuple String String)) -> (List (Tuple String String))))
  (define (%assoc-list-remove key xs)
    (match xs
      ((Nil) Nil)
      ((Cons (Tuple k v) rest)
       (if (== k key)
           (%assoc-list-remove key rest)
           (Cons (Tuple k v) (%assoc-list-remove key rest))))))

  (declare %json-obj-get (String * (List (Tuple String eff:JsonValue)) -> (Optional eff:JsonValue)))
  (define (%json-obj-get key xs)
    (match xs
      ((Nil) None)
      ((Cons (Tuple k v) rest) (if (== k key) (Some v) (%json-obj-get key rest)))))

  (declare %json-obj-put (String * eff:JsonValue * (List (Tuple String eff:JsonValue)) -> (List (Tuple String eff:JsonValue))))
  (define (%json-obj-put key val xs)
    (match xs
      ((Nil) (singleton (Tuple key val)))
      ((Cons (Tuple k v) rest)
       (if (== k key)
           (Cons (Tuple key val) rest)
           (Cons (Tuple k v) (%json-obj-put key val rest))))))

  (define-class (StringMap :m :v (:m -> :v))
    (smap-get    (String * :m -> (Optional :v)))
    (smap-assoc  (String * :v * :m -> :m))
    (smap-dissoc (String * :m -> :m)))

  (define-instance (StringMap eff:Params String)
    (define (smap-get k p)      (%params-lookup-smart k p))
    (define (smap-assoc k v p)  (eff:params-set k v p))
    (define (smap-dissoc k p)   (params-dissoc k p)))

  (define-instance (StringMap (List srv:HeaderPair) String)
    (define (smap-get k hs)     (%find-header-exact (str:downcase k) hs))
    (define (smap-assoc k v hs)
      (let ((lower (str:downcase k)))
        (if (== lower "set-cookie")
            (append hs (singleton (srv:make-header-pair lower v)))
            (%upsert-response-header lower v hs))))
    (define (smap-dissoc k hs)  (%headers-remove-ci (str:downcase k) hs)))

  (define-instance (StringMap (List (Tuple String String)) String)
    (define (smap-get k xs)     (%assoc-list-get k xs))
    (define (smap-assoc k v xs) (%assoc-list-put k v xs))
    (define (smap-dissoc k xs)  (%assoc-list-remove k xs)))

  (define-instance (StringMap eff:JsonValue eff:JsonValue)
    (define (smap-get k jv)
      (match jv
        ((eff:JsonObject xs) (%json-obj-get k xs))
        (_                   None)))
    (define (smap-assoc k v jv)
      (match jv
        ((eff:JsonObject xs) (eff:JsonObject (%json-obj-put k v xs)))
        (_                   jv)))
    (define (smap-dissoc k jv)
      (match jv
        ((eff:JsonObject xs) (eff:JsonObject (%params-remove-key k xs)))
        (_                   jv))))

  (define-instance (StringMap (Optional eff:JsonValue) eff:JsonValue)
    (define (smap-get k opt-jv)
      (match opt-jv
        ((Some jv) (smap-get k jv))
        ((None)    None)))
    (define (smap-assoc k v opt-jv)
      (match opt-jv
        ((Some jv) (Some (smap-assoc k v jv)))
        ((None)    (Some (eff:JsonObject (singleton (Tuple k v)))))))
    (define (smap-dissoc k opt-jv)
      (match opt-jv
        ((Some jv) (Some (smap-dissoc k jv)))
        ((None)    None))))

  ;; 2. Shared Structural Field Typeclasses Across `RingRequest`, `MerRequest`, & `RingResponse`

  (define-class (HasRingRequest :m)
    (as-ring-request  (:m -> RingRequest))
    (map-ring-request ((RingRequest -> RingRequest) * :m -> :m)))

  (define-instance (HasRingRequest RingRequest)
    (define (as-ring-request r) r)
    (define (map-ring-request f r) (f r)))

  (declare req-headers (HasRingRequest :req => :req -> (List srv:HeaderPair)))
  (define (req-headers r)
    "Return normalized lowercase request headers for any `HasRingRequest` (`RingRequest` or `MerRequest`)."
    (%req-headers (as-ring-request r)))

  (declare req-header (HasRingRequest :req => :req * String -> (Optional String)))
  (define (req-header r name)
    "Case-insensitive header lookup for any `HasRingRequest` (`RingRequest` or `MerRequest`)."
    (%find-header-exact (str:downcase name) (%req-headers (as-ring-request r))))

  (declare req-body (HasRingRequest :req => :req -> eff:Octets))
  (define (req-body r)
    "Return raw request body bytes for any `HasRingRequest` (`RingRequest` or `MerRequest`)."
    (%req-body (as-ring-request r)))

  (define-class (HasContextField :m :ctx (:m -> :ctx))
    (%field-context     (:m -> :ctx))
    (%field-set-context (:m * :ctx -> :m)))

  (define-class (HasHeadersField :m)
    (%field-headers     (:m -> (List srv:HeaderPair)))
    (%field-set-headers (:m * (List srv:HeaderPair) -> :m)))

  (define-instance (HasHeadersField RingRequest)
    (define (%field-headers r)       (.headers r))
    (define (%field-set-headers r h) (req-with-headers r h)))

  (define-instance (HasHeadersField (RingResponse :r))
    (define (%field-headers r)       (.headers r))
    (define (%field-set-headers r h) (response-with-headers r h)))

  (define-class (HasBodyField :m :b (:m -> :b))
    (%field-body     (:m -> :b))
    (%field-set-body (:m * :b -> :m)))

  (define-instance (HasBodyField RingRequest eff:Octets)
    (define (%field-body r)       (.body r))
    (define (%field-set-body r b) (req-with-body r b)))

  (define-instance (HasBodyField (RingResponse :r) (RingBody :r))
    (define (%field-body r)       (.body r))
    (define (%field-set-body r b) (response-with-body r b)))

  (define-class (HasCookiesField :m :c (:m -> :c))
    (%field-cookies     (:m -> :c))
    (%field-set-cookies (:m * :c -> :m)))

  (define-instance (HasCookiesField RingRequest eff:Params)
    (define (%field-cookies r)       (.cookies r))
    (define (%field-set-cookies r c) (req-with-cookies r c)))

  (define-instance (HasCookiesField (RingResponse :r) (List String))
    (define (%field-cookies r)       (.cookies r))
    (define (%field-set-cookies r c) (response-with-cookies r c)))

  (define-class (HasFlashField :m)
    (%field-flash     (:m -> (Optional String)))
    (%field-set-flash (:m * (Optional String) -> :m)))

  (define-instance (HasFlashField RingRequest)
    (define (%field-flash r) (req-ext-get +key-flash+ r))
    (define (%field-set-flash r opt)
      (match opt
        ((Some s) (req-ext-assoc +key-flash+ s r))
        ((None)   (req-ext-dissoc +key-flash+ r)))))

  (define-instance (HasFlashField (RingResponse :r))
    (define (%field-flash r)       (.flash r))
    (define (%field-set-flash r f) (response-with-flash r f))))

;;; 3. Universal Keywordized Macros (`get`, `get-in`, `assoc`, `assoc-in`, `dissoc`)

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defparameter *ring-req-direct-readers*
    '((:server-port    . req-server-port)
      (:server-name    . req-server-name)
      (:remote-addr    . req-remote-addr)
      (:uri            . req-uri)
      (:scheme         . req-scheme)
      (:request-method . req-method)
      (:protocol       . req-protocol)
      (:request-id     . req-request-id)
      (:route-id       . req-route-id)
      (:is-websocket   . req-is-websocket)
      (:csp-nonce      . req-csp-nonce)
      (:locale         . req-locale)
      (:trace-id-hi    . req-trace-id-hi)
      (:trace-id-lo    . req-trace-id-lo)
      (:path-params    . req-path-params)
      (:query-params   . req-query-params)
      (:form-params    . req-form-params)
      (:body-params    . %req-body-params)
      (:params         . req-params))
    "Data table of direct Ring SPEC §1.4/§1.5 structural readers on `HasRingRequest`.")

  (cl:defparameter *ring-shared-field-readers*
    '((:headers . %field-headers)
      (:body    . %field-body)
      (:cookies . %field-cookies)
      (:context . %field-context)
      (:status  . response-status))
    "Data table of polymorphic field readers shared across `RingRequest`, `MerRequest`, and `RingResponse`.")

  (cl:defparameter *ring-req-field-setters*
    '((:server-port    . req-with-server-port)
      (:server-name    . req-with-server-name)
      (:remote-addr    . req-with-remote-addr)
      (:uri            . req-with-uri)
      (:scheme         . req-with-scheme)
      (:request-method . req-with-method)
      (:locale         . req-with-locale)
      (:path-params    . req-with-path-params)
      (:query-params   . req-with-query-params)
      (:form-params    . req-with-form-params)
      (:body-params    . req-with-body-params)
      (:params         . req-with-params))
    "Data table of immutable `HasRingRequest` field updaters.")

  (cl:defparameter *ring-shared-field-setters*
    '((:headers . %field-set-headers)
      (:body    . %field-set-body)
      (:cookies . %field-set-cookies)
      (:context . %field-set-context)
      (:status  . response-with-status))
    "Data table of polymorphic field updaters across `RingRequest`, `MerRequest`, and `RingResponse`.")

  (cl:defparameter *ring-string-map-subfields*
    '(:headers :path-params :query-params :form-params :body-params :params :cookies)
    "Fields whose value is a `StringMap` (`eff:Params` or `(List srv:HeaderPair)`), so nested keys always use `smap-get`/`smap-assoc`.")

  (cl:defun %ring-get-one (map-expr key-expr has-default default-expr cl:&optional force-smap-p)
    "Compile ONE `(get map-expr key-expr [default])` lookup into exact statically typed Coalton."
    (cl:labels ((wrap-default (opt-expr)
                  (cl:if has-default
                         `(eff:opt-or ,default-expr ,opt-expr)
                         opt-expr)))
      (cl:cond
        (force-smap-p
         (cl:let ((k-str (cl:if (cl:keywordp key-expr) (ri:ring-key->string key-expr) key-expr)))
           (wrap-default `(smap-get ,k-str ,map-expr))))
        ((cl:keywordp key-expr)
         (cl:let ((req-entry    (cl:assoc key-expr *ring-req-direct-readers* :test #'cl:eq))
                  (shared-entry (cl:assoc key-expr *ring-shared-field-readers* :test #'cl:eq)))
           (cl:cond
             (req-entry    `(,(cl:cdr req-entry) (as-ring-request ,map-expr)))
             (shared-entry `(,(cl:cdr shared-entry) ,map-expr))
             ((cl:eq key-expr :query-string)
              (wrap-default `(req-query-string (as-ring-request ,map-expr))))
             ((cl:eq key-expr :flash)
              (wrap-default `(%field-flash ,map-expr)))
             (cl:t
              (cl:let ((ext-sym (ri:lookup-ring-ext-key key-expr)))
                (cl:if ext-sym
                       (wrap-default `(req-ext-get ,ext-sym (as-ring-request ,map-expr)))
                       (wrap-default `(smap-get ,(ri:ring-key->string key-expr) ,map-expr))))))))
        (cl:t
         (wrap-default `(smap-get ,key-expr ,map-expr))))))

  (cl:defun %ring-assoc-one (map-expr key-expr val-expr cl:&optional force-smap-p)
    "Compile ONE immutable `(assoc map-expr key-expr val-expr)` update."
    (cl:cond
      (force-smap-p
       (cl:let ((k-str (cl:if (cl:keywordp key-expr) (ri:ring-key->string key-expr) key-expr)))
         `(smap-assoc ,k-str ,val-expr ,map-expr)))
      ((cl:keywordp key-expr)
       (cl:let ((req-entry    (cl:assoc key-expr *ring-req-field-setters* :test #'cl:eq))
                (shared-entry (cl:assoc key-expr *ring-shared-field-setters* :test #'cl:eq)))
         (cl:cond
           (req-entry
            `(map-ring-request (coalton:fn (r) (,(cl:cdr req-entry) r ,val-expr)) ,map-expr))
           (shared-entry
            `(,(cl:cdr shared-entry) ,map-expr ,val-expr))
           ((cl:eq key-expr :flash)
            `(%field-set-flash ,map-expr (coalton-prelude:Some ,val-expr)))
           (cl:t
            (cl:let ((ext-sym (ri:lookup-ring-ext-key key-expr)))
              (cl:if ext-sym
                     `(map-ring-request (coalton:fn (r) (req-ext-assoc ,ext-sym ,val-expr r)) ,map-expr)
                     `(smap-assoc ,(ri:ring-key->string key-expr) ,val-expr ,map-expr)))))))
      (cl:t
       `(smap-assoc ,key-expr ,val-expr ,map-expr))))

  (cl:defun %ring-dissoc-one (map-expr key-expr)
    "Compile ONE immutable `(dissoc map-expr key-expr)` removal."
    (cl:cond
      ((cl:keywordp key-expr)
       (cl:case key-expr
         (:flash `(%field-set-flash ,map-expr coalton-prelude:None))
         (cl:otherwise
          (cl:let ((ext-sym (ri:lookup-ring-ext-key key-expr)))
            (cl:if ext-sym
                   `(map-ring-request (coalton:fn (r) (req-ext-dissoc ,ext-sym r)) ,map-expr)
                   `(smap-dissoc ,(ri:ring-key->string key-expr) ,map-expr))))))
      (cl:t
       `(smap-dissoc ,key-expr ,map-expr))))

  (cl:defun %ring-assoc-in-chain (map-expr keys val-expr cl:&optional force-smap-p)
    (cl:cond
      ((cl:null keys) (cl:error "ring:assoc-in requires at least one key in path"))
      ((cl:null (cl:cdr keys))
       (%ring-assoc-one map-expr (cl:car keys) val-expr force-smap-p))
      (cl:t
       (cl:let* ((m-sym (cl:gensym "MAP-"))
                 (k     (cl:car keys))
                 (rest  (cl:cdr keys))
                 (next-smap-p (cl:or force-smap-p
                                     (cl:not (cl:null (cl:member k *ring-string-map-subfields* :test #'cl:eq))))))
         `(coalton:let ((,m-sym ,map-expr))
            ,(%ring-assoc-one
              m-sym k
              (%ring-assoc-in-chain (%ring-get-one m-sym k cl:nil cl:nil force-smap-p) rest val-expr next-smap-p)
              force-smap-p)))))))

(cl:defmacro get (map-expr key cl:&optional (default cl:nil default-supplied))
  "Clojure-style universal keywordized lookup across `RingRequest`, `RingResponse`,
   `eff:Params`, headers, `eff:JsonValue`, and typed `RingKey` extensions:
     (get req :uri)
     (get params :slug \"home\")"
  (%ring-get-one map-expr key default-supplied default))

(cl:defmacro get-in (map-expr path cl:&optional (default cl:nil default-supplied))
  "Clojure-style nested keywordized lookup:
     (get-in req (:headers :authorization) \"\")
     (get-in req (:path-params :id) \"0\")"
  (cl:unless (cl:and (cl:consp path) (cl:plusp (cl:length path)))
    (cl:error "ring:get-in expects a non-empty list of keys, got ~S" path))
  (cl:let ((cur map-expr)
           (in-smap-p cl:nil))
    (cl:loop :for cell :on path
             :for k = (cl:car cell)
             :for last? = (cl:null (cl:cdr cell))
             :do (cl:setf cur (%ring-get-one cur k (cl:and last? default-supplied) default in-smap-p))
                 (cl:when (cl:member k *ring-string-map-subfields* :test #'cl:eq)
                   (cl:setf in-smap-p cl:t)))
    cur))

(cl:defmacro assoc (map-expr cl:&rest kvs)
  "Clojure-style immutable update across `RingRequest`, `RingResponse`, `eff:Params`,
   headers, `eff:JsonValue`, and typed `RingKey` extensions:
     (assoc resp :status 201 :flash \"Saved\")"
  (cl:unless (cl:and (cl:plusp (cl:length kvs)) (cl:evenp (cl:length kvs)))
    (cl:error "ring:assoc requires one or more key/value pairs, got ~S" kvs))
  (cl:let ((cur map-expr))
    (cl:loop :for (k v) :on kvs :by #'cl:cddr :do
      (cl:setf cur (%ring-assoc-one cur k v)))
    cur))

(cl:defmacro assoc-in (map-expr path val-expr)
  "Clojure-style immutable nested update:
     (assoc-in resp (:headers :x-request-id) rid)"
  (cl:unless (cl:and (cl:consp path) (cl:plusp (cl:length path)))
    (cl:error "ring:assoc-in expects a non-empty list of keys, got ~S" path))
  (%ring-assoc-in-chain map-expr path val-expr))

(cl:defmacro dissoc (map-expr cl:&rest keys)
  "Clojure-style immutable key removal:
     (dissoc req :session)"
  (cl:let ((cur map-expr))
    (cl:dolist (k keys cur)
      (cl:setf cur (%ring-dissoc-one cur k)))))
