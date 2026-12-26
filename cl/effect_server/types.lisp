;;;; cl/effect_server/types.lisp
;;;;
;;;; HTTP methods, headers, request/response heads, reversible routes, Layer-1
;;;; pipeline stages, `ServerError`, and RFC 9110 §12.5.1 `Accept` negotiation.

(in-package #:effect-server)

(coalton-toplevel

  ;; Server HTTP methods (9-variant lossless ADT including wildcard & custom) --

  (derive Eq)
  (define-type ServerMethod
    MethodGet MethodPost MethodPut MethodPatch MethodDelete
    MethodHead MethodOptions MethodAny (MethodCustom String))

  (declare server-method->string (ServerMethod -> String))
  (define (server-method->string method)
    (match method
      ((MethodGet)        "GET")     ((MethodPost)    "POST")
      ((MethodPut)        "PUT")     ((MethodPatch)   "PATCH")
      ((MethodDelete)     "DELETE")  ((MethodHead)    "HEAD")
      ((MethodOptions)    "OPTIONS") ((MethodAny)     "*")
      ((MethodCustom raw) raw)))

  (declare server-method-from-string (String -> ServerMethod))
  (define (server-method-from-string raw)
    (let ((upper (lisp (-> String) (raw)
                   (cl:string-upcase (cl:string-trim '(#\Space #\Tab #\Return #\Newline) raw)))))
      (cond
        ((== upper "GET")     MethodGet)     ((== upper "POST")    MethodPost)
        ((== upper "PUT")     MethodPut)     ((== upper "PATCH")   MethodPatch)
        ((== upper "DELETE")  MethodDelete)  ((== upper "HEAD")    MethodHead)
        ((== upper "OPTIONS") MethodOptions) ((== upper "*")       MethodAny)
        (True                 (MethodCustom upper)))))

  ;; Response/route flags & Layer-1 pipeline phases ----------------------------

  (declare +response-flag-none+ U16)
  (define +response-flag-none+ 0)
  (declare +response-flag-stream+ U16)
  (define +response-flag-stream+ (lisp (-> U16) () ffi:+mandrill-response-flag-stream+))
  (declare +response-flag-sse+ U16)
  (define +response-flag-sse+ (lisp (-> U16) () ffi:+mandrill-response-flag-sse+))
  (declare +response-flag-ws-custom-ping+ U16)
  (define +response-flag-ws-custom-ping+ (lisp (-> U16) () ffi:+mandrill-response-flag-ws-custom-ping+))
  (declare +response-flag-streamed-handled+ U16)
  (define +response-flag-streamed-handled+ (the U16 8))

  (declare +route-flag-none+ U32)
  (define +route-flag-none+ 0)
  (declare +route-flag-traverse+ U32)
  (define +route-flag-traverse+ (lisp (-> U32) () ffi:+mandrill-route-flag-traverse+))
  (declare +route-flag-websocket+ U32)
  (define +route-flag-websocket+ (lisp (-> U32) () ffi:+mandrill-route-flag-websocket+)))

(eff:def-enum PipelinePhase (:prefix pipeline-phase
                             :code-type :u32
                             :code-fn pipeline-phase-code
                             :from-code pipeline-phase-from-code
                             :json cl:nil :sql cl:nil :html cl:nil)
  (PhaseBefore        :before        :code ffi:+mandrill-pipeline-before+)
  (PhasePreconditions :preconditions :code ffi:+mandrill-pipeline-preconditions+)
  (PhaseAfter         :after         :code ffi:+mandrill-pipeline-after+)
  (PhaseOnExit        :on-exit       :code ffi:+mandrill-pipeline-on-exit+))

(eff:def-enum UrlPartMode (:prefix url-part-mode
                           :json cl:nil :sql cl:nil :html cl:nil)
  (UrlPartSegment  :segment)
  (UrlPartQuery    :query)
  (UrlPartFragment :fragment))

;; Headers, request/response heads, routes, pipeline stages, & responses -------

(eff:def-record HeaderPair (:prefix header-pair :eq cl:t :make make-header-pair)
  (:header-name  :string :accessor header-pair-name)
  (:header-value :string :accessor header-pair-value))

(rt:defmacro! headers (cl:&rest plist)
  "Data-driven Clojure/Malli builder for `(List HeaderPair)`:
     (srv:headers :content-type \"text/html\" :cache-control \"no-cache\")"
  (cl:unless (cl:evenp (cl:length plist))
    (cl:error "srv:headers requires an even number of name/value pairs, got ~S" plist))
  (cl:if (cl:null plist)
         'coalton:Nil
         `(coalton:make-list
           ,@(cl:loop :for (k v) :on plist :by #'cl:cddr
                      :collect `(make-header-pair
                                 ,(cl:if (cl:keywordp k)
                                         (cl:string-downcase (cl:symbol-name k))
                                         k)
                                 ,v)))))

(eff:def-record RequestHead (:prefix request-head)
  (:req-id           :u64         :accessor request-head-id)
  (:req-route-id     :u32         :accessor request-head-route-id)
  (:req-header-count :u32         :accessor request-head-header-count)
  (:req-method       ServerMethod :accessor request-head-method)
  (:req-path         :string      :accessor request-head-path)
  (:req-query        :string      :accessor request-head-query)
  (:req-csp-nonce    :string      :accessor request-head-csp-nonce)
  (:req-locale-tag   :string      :accessor request-head-locale-tag)
  (:req-trace-id-hi  :u64         :accessor request-head-trace-id-hi)
  (:req-trace-id-lo  :u64         :accessor request-head-trace-id-lo))

(eff:def-record RequestSnapshot (:prefix request-snapshot)
  (:snap-id               :u64                           :accessor request-snapshot-id)
  (:snap-route-id         :u32                           :accessor request-snapshot-route-id)
  (:snap-method           ServerMethod                   :accessor request-snapshot-method)
  (:snap-path             :string                        :accessor request-snapshot-path)
  (:snap-query            :string                        :accessor request-snapshot-query)
  (:snap-csp-nonce        :string                        :accessor request-snapshot-csp-nonce)
  (:snap-locale-tag       :string                        :accessor request-snapshot-locale-tag)
  (:snap-trace-id-hi      :u64                           :accessor request-snapshot-trace-id-hi)
  (:snap-trace-id-lo      :u64                           :accessor request-snapshot-trace-id-lo)
  (:snap-headers          (:list HeaderPair)             :accessor request-snapshot-headers)
  (:snap-captures         (:list (:tuple :string :string)) :accessor request-snapshot-captures)
  (:snap-body             :octets                        :accessor request-snapshot-body)
  (:snap-server-port      :u16                           :accessor request-snapshot-server-port)
  (:snap-is-websocket     :bool                          :accessor request-snapshot-is-websocket)
  (:snap-secure-transport :bool                          :accessor request-snapshot-secure-transport)
  (:snap-remote-addr      :string                        :accessor request-snapshot-remote-addr)
  (:snap-protocol         :string                        :accessor request-snapshot-protocol))

(eff:def-record ResponseHead (:prefix response-head :make response-head)
  (:resp-status       :u16               :accessor response-head-status)
  (:resp-content-type :string            :accessor response-head-content-type)
  (:resp-headers      (:list HeaderPair) :accessor response-head-headers)
  (:resp-flags        :u16               :accessor response-head-flags))

(eff:def-record RouteSpec (:prefix route-spec :make %make-route-spec)
  (:route-id      :u32         :accessor route-spec-id)
  (:route-name    :string      :accessor route-spec-name)
  (:route-pattern :string      :accessor route-spec-pattern)
  (:route-method  ServerMethod :accessor route-spec-method)
  (:route-flags   :u32         :accessor route-spec-flags))

(rt:defmacro! route-spec (cl:&key ((:id route-id) cl:nil)
                                  ((:name route-name) cl:nil)
                                  ((:pattern route-pattern) cl:nil)
                                  ((:method route-method) :get)
                                  ((:flags route-flags) cl:nil))
  "Data-driven Clojure/Malli builder for `RouteSpec`:
     (srv:route-spec :id 1 :name :article-detail :pattern \"/articles/{slug}\" :method :get :flags (:traversal))"
  (cl:unless (cl:and route-id route-name route-pattern)
    (cl:error "srv:route-spec requires :id, :name, and :pattern"))
  (cl:let* ((name-str (cl:if (cl:keywordp route-name) (cl:string-downcase (cl:symbol-name route-name)) route-name))
            (m-expr (cl:case route-method
                      (:get 'MethodGet) (:post 'MethodPost) (:put 'MethodPut)
                      (:patch 'MethodPatch) (:delete 'MethodDelete) (:head 'MethodHead)
                      (:options 'MethodOptions) (:any 'MethodAny)
                      (:connect '(MethodCustom "CONNECT")) (:trace '(MethodCustom "TRACE"))
                      (cl:otherwise (cl:if (cl:keywordp route-method)
                                           (cl:error "srv:route-spec: unknown method ~S" route-method)
                                           route-method))))
            (flag-mask
              (cl:cond
                ((cl:or (cl:null route-flags) (cl:eq route-flags 'coalton:Nil)) 0)
                ((cl:integerp route-flags) route-flags)
                ((cl:listp route-flags)
                 (cl:let ((acc 0))
                   (cl:dolist (f route-flags acc)
                     (cl:setf acc (cl:logior acc
                                             (cl:case f
                                               (:none      0)
                                               (:traversal ffi:+mandrill-route-flag-traverse+)
                                               (:websocket ffi:+mandrill-route-flag-websocket+)
                                               (cl:otherwise
                                                (cl:error "srv:route-spec: unknown flag ~S" f))))))))
                (cl:t route-flags))))
    `(%make-route-spec ,route-id ,name-str ,route-pattern ,m-expr ,flag-mask)))

(eff:def-record PipelineStageSpec (:prefix pipeline-stage :make %make-pipeline-stage-spec)
  (:stage-phase PipelinePhase :accessor pipeline-stage-phase)
  (:stage-order :u32          :accessor pipeline-stage-order)
  (:stage-name  :string       :accessor pipeline-stage-name)
  (:stage-key   :string       :accessor pipeline-stage-key)
  (:stage-value :string       :accessor pipeline-stage-value))

(rt:defmacro! pipeline-stage (cl:&key ((:phase stage-phase) cl:nil)
                                      ((:order stage-order) cl:nil)
                                      ((:name stage-name) cl:nil)
                                      ((:key stage-key) cl:nil)
                                      ((:value stage-value) cl:nil))
  "Data-driven Clojure/Malli builder for `PipelineStageSpec`:
     (srv:pipeline-stage :phase :after :order 10 :name :test-header :key \"x-stage\" :value \"active\")"
  (cl:unless (cl:and stage-phase stage-order stage-name stage-key stage-value)
    (cl:error "srv:pipeline-stage requires :phase, :order, :name, :key, and :value"))
  (cl:let ((ph-expr (cl:case stage-phase
                      (:before        'PhaseBefore)
                      (:preconditions 'PhasePreconditions)
                      (:after         'PhaseAfter)
                      (:on-exit       'PhaseOnExit)
                      (cl:otherwise (cl:if (cl:keywordp stage-phase)
                                           (cl:error "srv:pipeline-stage: unknown :phase ~S" stage-phase)
                                           stage-phase))))
           (name-str (cl:if (cl:keywordp stage-name) (cl:string-downcase (cl:symbol-name stage-name)) stage-name))
           (key-str  (cl:if (cl:keywordp stage-key)  (cl:string-downcase (cl:symbol-name stage-key))  stage-key)))
    `(%make-pipeline-stage-spec ,ph-expr ,stage-order ,name-str ,key-str ,stage-value)))

(eff:def-record SyntheticResponse (:prefix synthetic-response)
  (:syn-status  :u16               :accessor synthetic-response-status)
  (:syn-headers (:list HeaderPair) :accessor synthetic-response-headers)
  (:syn-body    :octets            :accessor synthetic-response-body))

(coalton-toplevel

  (declare synthetic-response-body-string (SyntheticResponse -> (Result String String)))
  (define (synthetic-response-body-string r) (eff:octets->string (.syn-body r))))

;; Typed server errors ---------------------------------------------------------

(eff:def-status-error ServerError (:unexpected ServerUnexpectedStatus
                                   :to-status server-error->status)
  (ffi:+mandrill-status-invalid-arg+        ServerInvalidArg)
  (ffi:+mandrill-status-invalid-config+     ServerInvalidConfig)
  (ffi:+mandrill-status-memory-underbudget+ ServerMemoryUnderbudget)
  (ffi:+mandrill-status-no-slot+            ServerNoSlot)
  (ffi:+mandrill-status-closed+             ServerClosed)
  (ffi:+mandrill-status-timeout+            ServerTimeout)
  (ffi:+mandrill-status-cancelled+          ServerCancelled)
  (ffi:+mandrill-status-not-found+          ServerNotFound)
  (ffi:+mandrill-status-conflict+           ServerConflict)
  (ffi:+mandrill-status-io-error+           ServerIoError)
  (ffi:+mandrill-status-protocol-error+     ServerProtocolError)
  (ffi:+mandrill-status-subsystem-disabled+ ServerSubsystemDisabled)
  (cl:nil                                   ServerJsonEncodeError)
  (ffi:+mandrill-status-internal-defect+    ServerInternalDefect))

;; RFC 9110 §12.5.1 content negotiation ----------------------------------------

(eff:def-record (MediaRepresentation :a) (:prefix media-representation)
  (:media-type         :string :accessor media-representation-type)
  (:media-subtype      :string :accessor media-representation-subtype)
  (:media-content-type :string :accessor media-representation-content-type)
  (:media-tag          :a      :accessor media-representation-tag))

(rt:defmacro! media-rep (content-type cl:&key tag)
  "Data-driven Clojure/Malli builder for `MediaRepresentation`:
     (srv:media-rep \"text/html; charset=utf-8\" :tag \"html\")"
  (cl:unless (cl:and (cl:stringp content-type) tag)
    (cl:error "srv:media-rep requires a string CONTENT-TYPE (\"type/subtype[; params]\") and :tag"))
  (cl:let* ((semi (cl:position #\; content-type))
            (essence (cl:string-trim '(#\Space #\Tab) (cl:if semi (cl:subseq content-type 0 semi) content-type)))
            (slash (cl:position #\/ essence)))
    (cl:unless (cl:and slash (cl:> slash 0) (cl:< slash (cl:1- (cl:length essence))))
      (cl:error "srv:media-rep invalid media type ~S (expected type/subtype)" content-type))
    `(make-media-representation ,(cl:subseq essence 0 slash)
                                ,(cl:subseq essence (cl:1+ slash))
                                ,content-type
                                ,tag)))

(coalton-toplevel

  (declare make-media-representation (String * String * String * :a -> (MediaRepresentation :a)))
  (define (make-media-representation media-type media-subtype content-type tag)
    (MediaRepresentation (str:downcase media-type) (str:downcase media-subtype) content-type tag))

  (declare %list-nth-optional ((List :a) * IFix -> (Optional :a)))
  (define (%list-nth-optional xs idx)
    (if (< idx 0)
        None
        (match xs
          ((Nil) None)
          ((Cons head rest) (if (== idx 0) (Some head) (%list-nth-optional rest (- idx 1)))))))

  (declare negotiate-accept (String * (List (MediaRepresentation :a)) -> (Optional (MediaRepresentation :a))))
  (define (negotiate-accept accept-header offered)
    "RFC 9110 §12.5.1 content negotiation delegated strictly to Rust `mandrill_server_negotiate_accept`."
    (match offered
      ((Nil) None)
      (_
       (let* ((pairs (eff:pairs->cl-alist
                      (map (fn (rep)
                             (Tuple (str:downcase (.media-type rep))
                                    (str:downcase (.media-subtype rep))))
                           offered)))
              (winning-idx
                (lisp (-> IFix) (accept-header pairs)
                  (cl:multiple-value-bind (st idx)
                      (ffi:server-negotiate-accept accept-header pairs)
                    (cl:if (cl:= st ffi:+mandrill-status-ok+) idx -1)))))
         (%list-nth-optional offered winning-idx))))))
