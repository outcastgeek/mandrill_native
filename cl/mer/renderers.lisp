;;;; cl/mer/renderers.lisp
;;;;
;;;; Pyramid Pluggable Renderer Protocol (`RendererInput`, `MerRenderer`, `NamedRenderer :r`,
;;;; `RendererRegistry :r` with 8 built-in renderers, `render-to-response`,
;;;; `render-with-before-render`, `ResponseAdapter :r :a`, RFC 9110 `negotiate-representation`),
;;;; producing `ring:RingResponse :r`, plus `#:mer-html` response helpers backed strictly by Rust.

(cl:in-package #:mer)

(cl:defun %mer-globals-bag-entries (bag)
  (cl:let ((acc cl:nil))
    (cl:maphash (cl:lambda (k v)
                  (cl:when (cl:and (cl:stringp k) (cl:stringp v))
                    (cl:push (cl:cons k v) acc)))
                (%mer-request-bag-props bag))
    (cl:nreverse acc)))

(eff:def-record RendererInput (:prefix renderer-input :make %make-renderer-input)
  (:value   :string)
  (:globals (:list (:tuple :string :string))))

(eff:def-record (NamedRenderer :r) (:prefix named-renderer :make %make-named-renderer)
  (:name :string)
  (:fn   (RendererInput -> (Result MerError (ring:RingResponse :r)))))

(eff:def-record (RendererRegistry :r) (:prefix %rr :accessors cl:nil)
  (:entries (:list (NamedRenderer :r))))

(eff:def-record (ResponseAdapter :r :a) (:prefix response-adapter :make %make-response-adapter :accessors cl:nil)
  (:name    :string)
  (:convert (:a -> (Result MerError (ring:RingResponse :r)))))

(cl:defmacro renderer-input (cl:&rest opts)
  "Data-driven Clojure/Malli builder for `RendererInput`:
     (mer:renderer-input :value \"hello\" :globals ((:site-name \"MER\")))
     (mer:renderer-input \"hello\" :globals ((:site-name \"MER\")))"
  (cl:let ((val-expr "")
           (globals-expr 'coalton:Nil)
           (rest opts))
    (cl:when (cl:and (cl:consp rest) (cl:not (cl:keywordp (cl:first rest))))
      (cl:setf val-expr (cl:pop rest)))
    (cl:unless (cl:evenp (cl:length rest))
      (cl:error "mer:renderer-input expects even keyword options, got ~S" opts))
    (cl:loop :for (k v) :on rest :by #'cl:cddr :do
      (cl:case k
        (:value (cl:setf val-expr v))
        (:globals
         (cl:setf globals-expr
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
        (cl:otherwise (cl:error "Unknown mer:renderer-input option ~S" k))))
    `(%make-renderer-input ,val-expr ,globals-expr)))

(cl:defmacro named-renderer (cl:&rest opts)
  "Data-driven Clojure/Malli builder for `NamedRenderer`:
     (mer:named-renderer :name :card :fn render-fn)"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "mer:named-renderer requires an even keyword plist, got ~S" opts))
  (cl:let ((name-expr cl:nil)
           (fn-expr cl:nil))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:name (cl:setf name-expr (cl:if (cl:keywordp v) (cl:string-downcase (cl:symbol-name v)) v)))
        (:fn   (cl:setf fn-expr v))
        (cl:otherwise (cl:error "Unknown mer:named-renderer option ~S" k))))
    (cl:unless name-expr (cl:error "mer:named-renderer requires :name"))
    (cl:unless fn-expr   (cl:error "mer:named-renderer requires :fn"))
    `(%make-named-renderer ,name-expr ,fn-expr)))

(cl:defmacro response-adapter (cl:&rest opts)
  "Data-driven Clojure/Malli builder for `ResponseAdapter`:
     (mer:response-adapter :name \"int->text\" :convert fn)"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "mer:response-adapter requires an even keyword plist, got ~S" opts))
  (cl:let ((name-expr cl:nil)
           (fn-expr cl:nil))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:name    (cl:setf name-expr (cl:if (cl:keywordp v) (cl:string-downcase (cl:symbol-name v)) v)))
        (:convert (cl:setf fn-expr v))
        (cl:otherwise (cl:error "Unknown mer:response-adapter option ~S (allowed: :name :convert)" k))))
    (cl:unless name-expr (cl:error "mer:response-adapter requires :name"))
    (cl:unless fn-expr   (cl:error "mer:response-adapter requires :convert"))
    `(%make-response-adapter ,name-expr ,fn-expr)))

(coalton-toplevel

  (define (%replace-global key val pairs)
    (match pairs
      ((Nil) (singleton (Tuple key val)))
      ((Cons (Tuple k v) rest)
       (if (== k key)
           (Cons (Tuple key val) rest)
           (Cons (Tuple k v) (%replace-global key val rest))))))

  (declare renderer-input-with-global (RendererInput * String * String -> RendererInput))
  (define (renderer-input-with-global input key val)
    (RendererInput (.value input) (%replace-global key val (.globals input))))

  (declare %lookup-renderer-global (String * String * (List (Tuple String String)) -> String))
  (define (%lookup-renderer-global key fallback pairs)
    (match pairs
      ((Nil) fallback)
      ((Cons (Tuple k v) rest) (if (== k key) v (%lookup-renderer-global key fallback rest)))))

  (declare request-renderer-global ((MerRequest :ctx) * String * String -> String))
  (define (request-renderer-global req key fallback)
    "Read a string global injected onto `req` by `BeforeRender` subscribers (or FALLBACK if absent)."
    (match (request-reified-get req "mer:render:globals")
      ((None) fallback)
      ((Some bag)
       (let ((pair (lisp (-> eff:RawVal) (bag key) (mi:request-bag-get bag key))))
         (if (lisp (-> Boolean) (pair) (cl:car pair))
             (lisp (-> String) (pair fallback)
               (cl:let ((v (cl:cdr pair))) (cl:if (cl:stringp v) v fallback)))
             fallback)))))

  (define-class (HasRendererGlobals :g)
    (%renderer-global (:g * String * String -> String)))

  (define-instance (HasRendererGlobals RendererInput)
    (define (%renderer-global input key fallback)
      (%lookup-renderer-global key fallback (.globals input))))

  (define-instance (HasRendererGlobals (MerRequest :ctx))
    (define (%renderer-global req key fallback)
      (request-renderer-global req key fallback)))

  ;; Typed Pyramid Render Payload (Deferred into `rendered` Deriver After `BeforeRender`)

  (define-type (RenderPayload :r)
    (RenderDeferred (Void -> (eff:Effect :r MerError (ring:RingResponse :r))))
    (RenderTextValue String))

  (declare request-in-rendered-deriver? ((MerRequest :ctx) -> Boolean))
  (define (request-in-rendered-deriver? req)
    (match (request-reified-get req "mer:in-rendered-deriver")
      ((Some raw) (lisp (-> Boolean) (raw) (cl:not (cl:null raw))))
      ((None)     False)))

  (declare request-set-render-payload!
           ((MerRequest :ctx) * (RenderPayload :r) -> (eff:Effect :r MerError Unit)))
  (define (request-set-render-payload! req payload)
    "Attach a typed deferred `RenderPayload :r` onto `req`, unifying `:r` with the enclosing handler."
    (eff:eff-sync
     (fn ()
       (request-reified-set req "mer:render-payload" (lisp (-> eff:RawVal) (payload) payload)))))

  (declare request-take-render-payload ((MerRequest :ctx) -> (Optional (RenderPayload :r))))
  (define (request-take-render-payload req)
    (match (request-reified-get req "mer:render-payload")
      ((None) None)
      ((Some raw)
       (if (lisp (-> Boolean) (raw) (cl:null raw))
           None
           (progn
             (request-reified-set req "mer:render-payload" (lisp (-> eff:RawVal) () cl:nil))
             (Some (lisp (-> (RenderPayload :r)) (raw) raw)))))))

  (declare renderer-globals-params (RendererInput -> eff:Params))
  (define (renderer-globals-params input)
    "Convert `RendererInput` globals into ONE immutable `eff:Params` for Malli `eff:params-decode`."
    (eff:params-from-pairs (.globals input)))

  (declare request-globals-params ((MerRequest :ctx) -> eff:Params))
  (define (request-globals-params req)
    "Read `BeforeRender` globals from `req` as ONE immutable `eff:Params` for Malli `eff:params-decode`."
    (match (request-reified-get req "mer:render:globals")
      ((None)     (eff:params-empty))
      ((Some bag) (eff:params-from-pairs (%read-globals-from-bag bag)))))

  (declare %req-budget-or-auto ((MerRequest :ctx) * String -> UFix))
  (define (%req-budget-or-auto req key)
    (match (request-reified-get req key)
      ((Some raw) (lisp (-> UFix) (raw) (cl:if (cl:and (cl:integerp raw) (cl:> raw 0)) raw 0)))
      ((None)     0)))

  (declare %ring-ct-response (U16 * String * String -> (ring:RingResponse :r)))
  (define (%ring-ct-response code ct text)
    (ring:%build-ring-response code
                               (singleton (srv:make-header-pair "content-type" ct))
                               (ring:BodyText text)
                               None Nil))

  (declare render-json-payload-now
           ((eff:HasRuntime :r) (eff:JsonEncode :a)
            => (MerRequest :ctx) * :a -> (eff:Effect :r MerError (ring:RingResponse :r))))
  (define (render-json-payload-now req payload)
    "Encode `payload` as HTTP JSON via Rust regional `JsonWriter` into a `ring:RingResponse`."
    (let ((cap (%req-budget-or-auto req "mer:cfg:max-json-bytes")))
      (eff:eff-map
       (fn (encoded) (%ring-ct-response 200 "application/json; charset=utf-8" encoded))
       (eff:eff-map-error
        (fn (e) (status-code->mer-error (eff:runtime-error->status e) (eff:runtime-error-message e)))
        (if (> cap 0)
            (eff:json-encode-string cap payload)
            (eff:json-encode payload))))))

  (declare render-html-payload-now
           (eff:HasHtml :r
            => (MerRequest :ctx) * (html:HtmlSink -> (eff:Effect :r html:HtmlError Unit))
            -> (eff:Effect :r MerError (ring:RingResponse :r))))
  (define (render-html-payload-now _req render-fn)
    "Render typed `def-html` / `def-page` node via Rust regional `HtmlSink` into a `ring:RingResponse`."
    (eff:eff-map
     (fn (html-str) (%ring-ct-response 200 "text/html; charset=utf-8" html-str))
     (eff:eff-map-error
      (fn (e) (status-code->mer-error (html:html-error->status e) (html:html-error-message e)))
      (html:render-html-to-string render-fn))))

  ;; MerRenderer Typeclass & RendererRegistry ----------------------------------

  (define-class (MerRenderer :ren :r (:ren -> :r))
    (renderer-name (:ren -> String))
    (render-value (:ren * RendererInput -> (Result MerError (ring:RingResponse :r)))))

  (define-instance (MerRenderer (NamedRenderer :r) :r)
    (define (renderer-name ren) (.name ren))
    (define (render-value ren input) ((.fn ren) input)))

  ;; RendererRegistry & 8 Built-In MER Renderers -------------------------------

  (declare empty-renderer-registry (Void -> (RendererRegistry :r)))
  (define (empty-renderer-registry) (RendererRegistry Nil))

  (declare %find-named-renderer (String * (List (NamedRenderer :r)) -> (Optional (NamedRenderer :r))))
  (define (%find-named-renderer name entries)
    (eff:find-key .name name entries))

  (declare registry-find-renderer ((RendererRegistry :r) * String -> (Optional (NamedRenderer :r))))
  (define (registry-find-renderer reg name)
    (%find-named-renderer name (.entries reg)))

  (declare registry-add-renderer ((RendererRegistry :r) * (NamedRenderer :r) -> (Result MerError (RendererRegistry :r))))
  (define (registry-add-renderer reg ren)
    (let ((name (.name ren)))
      (cond
        ((eff:str-empty? name)
         (Err (HttpInternalServerError "registry-add-renderer: renderer name must not be empty")))
        ((eff:opt-some? (registry-find-renderer reg name))
         (Err (HttpConflict (eff:cat "Duplicate renderer registration (use override-renderer): " name))))
        (True
         (Ok (RendererRegistry (Cons ren (.entries reg))))))))

  (declare %replace-named-renderer ((NamedRenderer :r) * (List (NamedRenderer :r)) -> (List (NamedRenderer :r))))
  (define (%replace-named-renderer ren entries)
    (match entries
      ((Nil) (singleton ren))
      ((Cons head rest)
       (if (== (.name head) (.name ren))
           (Cons ren rest)
           (Cons head (%replace-named-renderer ren rest))))))

  (declare registry-override-renderer ((RendererRegistry :r) * (NamedRenderer :r) -> (Result MerError (RendererRegistry :r))))
  (define (registry-override-renderer reg ren)
    (if (eff:str-empty? (.name ren))
        (Err (HttpInternalServerError "registry-override-renderer: renderer name must not be empty"))
        (Ok (RendererRegistry (%replace-named-renderer ren (.entries reg))))))

  (declare %render-text-builtin (RendererInput -> (Result MerError (ring:RingResponse :r))))
  (define (%render-text-builtin input)
    (Ok (%ring-ct-response 200 "text/plain; charset=utf-8" (.value input))))

  (declare %render-html-builtin (RendererInput -> (Result MerError (ring:RingResponse :r))))
  (define (%render-html-builtin input)
    (Ok (%ring-ct-response 200 "text/html; charset=utf-8" (.value input))))

  (declare %render-html-stream-builtin (RendererInput -> (Result MerError (ring:RingResponse :r))))
  (define (%render-html-stream-builtin input)
    (Ok (%ring-ct-response 200 "text/html; charset=utf-8" (.value input))))

  (declare %render-datastar-sse-builtin (RendererInput -> (Result MerError (ring:RingResponse :r))))
  (define (%render-datastar-sse-builtin input)
    (Ok (ring:%build-ring-response
         200
         (make-list (srv:make-header-pair "content-type" "text/event-stream; charset=utf-8")
                    (srv:make-header-pair "cache-control" "no-cache"))
         (ring:BodyText (.value input))
         None Nil)))

  (declare %render-json-builtin (RendererInput -> (Result MerError (ring:RingResponse :r))))
  (define (%render-json-builtin input)
    (let ((payload (.value input)))
      (if (eff:str-empty? payload)
          (Err (HttpInternalServerError
                "json renderer: empty JSON payload (serialize strictly via effect:json-encode)"))
          (Ok (%ring-ct-response 200 "application/json; charset=utf-8" payload)))))

  (declare default-renderer-registry (Void -> (RendererRegistry :r)))
  (define (default-renderer-registry)
    (RendererRegistry
     (make-list
      (NamedRenderer "text"          %render-text-builtin)
      (NamedRenderer "string"        %render-text-builtin)
      (NamedRenderer "html"          %render-html-builtin)
      (NamedRenderer "effect-html"   %render-html-builtin)
      (NamedRenderer "shared-html"   %render-html-builtin)
      (NamedRenderer "html-stream"   %render-html-stream-builtin)
      (NamedRenderer "html-suspense" %render-html-stream-builtin)
      (NamedRenderer "datastar-sse"  %render-datastar-sse-builtin)
      (NamedRenderer "json"          %render-json-builtin))))

  ;; Direct Rendering & BeforeRender Dispatch ----------------------------------

  (declare render-to-response ((RendererRegistry :r) * String * RendererInput -> (eff:Effect :r MerError (ring:RingResponse :r))))
  (define (render-to-response reg name input)
    (do
      (ren <- (eff:eff-from-optional
               (fn () (HttpInternalServerError (eff:cat "Unknown renderer: " name)))
               (registry-find-renderer reg name)))
      (eff:eff-from-result (render-value ren input))))

  (declare %put-globals-into-bag (eff:RawVal * (List (Tuple String String)) -> Unit))
  (define (%put-globals-into-bag bag pairs)
    (match pairs
      ((Nil) Unit)
      ((Cons (Tuple k v) rest)
       (progn
         (lisp (-> eff:RawVal) (bag k v) (mi:request-bag-put bag k v))
         (%put-globals-into-bag bag rest)))))

  (declare %read-globals-from-bag (eff:RawVal -> (List (Tuple String String))))
  (define (%read-globals-from-bag bag)
    (map (fn (pair)
           (Tuple (lisp (-> String) (pair) (cl:car pair))
                  (lisp (-> String) (pair) (cl:cdr pair))))
         (lisp (-> (List eff:RawVal)) (bag) (%mer-globals-bag-entries bag))))

  (declare render-with-before-render
           ((RendererRegistry :r) * (List (SubscriberEntry :r)) * (MerRequest :ctx) * String * RendererInput
            -> (eff:Effect :r MerError (ring:RingResponse :r))))
  (define (render-with-before-render reg subscribers req name input)
    (do
      (globals-bag <-
        (eff:eff-sync
         (fn ()
           (let ((bag (lisp (-> eff:RawVal) () (mi:make-request-bag))))
             (progn
               (%put-globals-into-bag bag (.globals input))
               (request-reified-set req "mer:render:globals" bag)
               bag)))))
      (_ <- (notify-subscribers subscribers (BeforeRenderEvent (%erase-req-ctx req) name globals-bag)))
      (merged-globals <- (eff:eff-sync (fn () (%read-globals-from-bag globals-bag))))
      (render-to-response reg name (RendererInput (.value input) merged-globals))))

  (declare %fire-before-render-bag ((List (SubscriberEntry :r)) * (MerRequest :ctx) * String -> (eff:Effect :r MerError eff:RawVal)))
  (define (%fire-before-render-bag subscribers req ren-name)
    (let ((base-globals
            (make-list (Tuple "route_name" (request-route-name req))
                       (Tuple "locale"     (request-locale-name req))
                       (Tuple "csp_nonce"  (request-csp-nonce req))
                       (Tuple "view_name"  (request-view-name req)))))
      (do
        (globals-bag <-
          (eff:eff-sync
           (fn ()
             (let ((bag (lisp (-> eff:RawVal) () (mi:make-request-bag))))
               (progn
                 (%put-globals-into-bag bag base-globals)
                 (request-reified-set req "mer:render:globals" bag)
                 bag)))))
        (_ <- (notify-subscribers subscribers (BeforeRenderEvent (%erase-req-ctx req) ren-name globals-bag)))
        (eff:eff-succeed globals-bag)))))

(eff:def-record %MerErrorJson (:derive (:eq :json) :accessors cl:nil)
  (:error :string))

(coalton-toplevel

  ;; Built-in Pyramid JSON Error Exception View (`{"error": "..."}`) -----------

  (declare json-error-exception-view ((MerRequest :ctx) * MerError -> (eff:Effect MerEnv MerError (ring:RingResponse MerEnv))))
  (define (json-error-exception-view req err)
    "Pyramid built-in JSON `EXCVIEW` exception view encoding `{\"error\": message}` via Rust `JsonWriter`."
    (let ((st (mer-error-status err))
          (msg (mer-error-message err)))
      (eff:eff-map
       (fn (resp) (ring:response-with-status resp st))
       (render-json-payload-now req (%MerErrorJson msg)))))

  ;; ResponseAdapter & RFC 9110 Content Negotiation ----------------------------

  (declare adapt-to-response ((ResponseAdapter :r :a) * :a -> (eff:Effect :r MerError (ring:RingResponse :r))))
  (define (adapt-to-response adapter value)
    (eff:eff-from-result ((.convert adapter) value)))

  (declare negotiate-representation ((MerRequest :ctx) * (List (srv:MediaRepresentation :a)) -> (eff:Effect :r MerError (srv:MediaRepresentation :a))))
  (define (negotiate-representation req offered)
    (eff:eff-from-optional
     (fn () (HttpCustomError 406
                             "Not Acceptable: no offered media representation matches Accept header"))
     (srv:negotiate-accept (eff:opt-or "" (req-header req "accept")) offered))))

(cl:defmacro renderer-global (input-expr key-expr fallback-expr)
  "Read a string global injected by `BeforeRender` (normalizing keyword `:site-name` -> `\"site_name\"`)."
  (cl:let ((k-expr (cl:if (cl:keywordp key-expr)
                          (cl:substitute #\_ #\- (cl:string-downcase (cl:symbol-name key-expr)))
                          key-expr)))
    `(%renderer-global ,input-expr ,k-expr ,fallback-expr)))

;;; ---------------------------------------------------------------------------
;;; `#:mer-html` Response Helpers (Backed Strictly by Rust `crates/effect_html`)
;;; ---------------------------------------------------------------------------

(cl:in-package #:mer-html)

(coalton-toplevel

  (define (%html-error->mer-error err)
    (mer:status-code->mer-error (effect-html:html-error->status err) (effect-html:html-error-message err)))

  (define (%sse-response sse-frame)
    (ring:%build-ring-response
     200
     (make-list (srv:make-header-pair "content-type" "text/event-stream; charset=utf-8")
                (srv:make-header-pair "cache-control" "no-cache"))
     (ring:BodyText sse-frame)
     None Nil))

  (declare render-html-response
           (eff:HasHtml :r
            => U16 * (HtmlSink -> (eff:Effect :r HtmlError Unit))
            -> (eff:Effect :r mer:MerError (ring:RingResponse :r))))
  (define (render-html-response status render-fn)
    (eff:eff-map
     (fn (html-str)
       (ring:%build-ring-response
        status
        (singleton (srv:make-header-pair "content-type" "text/html; charset=utf-8"))
        (ring:BodyText html-str)
        None Nil))
     (eff:eff-map-error %html-error->mer-error (render-html-to-string render-fn))))

  (declare render-datastar-patch-response
           (eff:HasHtml :r
            => String * DatastarMode * (HtmlSink -> (eff:Effect :r HtmlError Unit))
            -> (eff:Effect :r mer:MerError (ring:RingResponse :r))))
  (define (render-datastar-patch-response selector mode render-fn)
    (eff:eff-map
     %sse-response
     (eff:eff-map-error
      %html-error->mer-error
      (with-html-sink
        (fn (sink)
          (do
            (_ <- (render-fn sink))
            (datastar-patch-elements sink selector mode)))))))

  (declare render-datastar-signals-response
           ((eff:HasHtml :r) (eff:JsonEncode :a)
            => :a -> (eff:Effect :r mer:MerError (ring:RingResponse :r))))
  (define (render-datastar-signals-response signals)
    (eff:eff-map
     %sse-response
     (eff:eff-map-error
      %html-error->mer-error
      (datastar-patch-signals signals)))))
