;;;; cl/effect_ring/routing.lisp
;;;;
;;;; Lightweight Fast-Twitch-style declarative data route table (`ring:def-routes`,
;;;; `ring:routes-handler`, `ring:url-path`) for standalone pure-Ring applications
;;;; (ZERO dependency on `cl/mer`). Backed by Rust `srv:server-register-route`
;;;; on live/synthetic servers AND pure pattern matching for zero-server unit tests.

(cl:in-package #:effect-ring)

(eff:def-record (RingRouteEntry :r :e) (:prefix ring-route :make %make-ring-route-entry)
  (:id         :u32             :accessor ring-route-id)
  (:name       :string          :accessor ring-route-name)
  (:method     srv:ServerMethod :accessor ring-route-method)
  (:pattern    :string          :accessor ring-route-pattern)
  (:websocket? :bool            :accessor ring-route-websocket?)
  (:handler    (RingRequest -> (eff:Effect :r :e (RingResponse :r))) :accessor ring-route-handler))

(eff:def-record (RingRouteTable :r :e) (:prefix ring-route-table :make %make-ring-route-table)
  (:entries (:list (RingRouteEntry :r :e)) :accessor ring-route-table-entries))

(coalton-toplevel

  ;; Pure Segment Matcher (used for zero-server unit tests when route-id == 0)

  (declare %split-path-segments (String -> (List String)))
  (define (%split-path-segments path)
    (lisp (-> (List String)) (path)
      (cl:let ((segs cl:nil)
               (start 0)
               (len (cl:length path)))
        (cl:loop :while (cl:< start len) :do
          (cl:let* ((slash (cl:or (cl:position #\/ path :start start) len))
                    (seg   (cl:subseq path start slash)))
            (cl:when (cl:plusp (cl:length seg))
              (cl:push seg segs))
            (cl:setf start (cl:1+ slash))))
        (cl:let ((acc (coalton:coalton coalton:Nil)))
          (cl:dolist (s segs acc)
            (cl:setf acc (coalton:call-coalton-function coalton:Cons s acc)))))))

  (declare %join-segments ((List String) -> String))
  (define (%join-segments segs)
    (match segs
      ((Nil) "")
      ((Cons s (Nil)) s)
      ((Cons s rest) (eff:cat s "/" (%join-segments rest)))))

  (declare %match-pattern-segs
           ((List String) * (List String) * (List (Tuple String String))
            -> (Optional (List (Tuple String String)))))
  (define (%match-pattern-segs pat-segs req-segs caps)
    (match (Tuple pat-segs req-segs)
      ((Tuple (Nil) (Nil)) (Some (reverse caps)))
      ((Tuple (Cons p p-rest) r-all)
       (cond
         ((and (eff:str-starts-with? p "{*") (eff:str-ends-with? p "}"))
          (let ((cname (str:substring p 2 (- (str:length p) 1))))
            (Some (reverse (Cons (Tuple cname (%join-segments r-all)) caps)))))
         ((and (eff:str-starts-with? p "{") (eff:str-ends-with? p "}"))
          (match r-all
            ((Nil) None)
            ((Cons r r-rest)
             (let ((cname (str:substring p 1 (- (str:length p) 1))))
               (%match-pattern-segs p-rest r-rest (Cons (Tuple cname r) caps))))))
         (True
          (match r-all
            ((Nil) None)
            ((Cons r r-rest)
             (if (== p r)
                 (%match-pattern-segs p-rest r-rest caps)
                 None))))))
      (_ None)))

  (declare %method-matches? (srv:ServerMethod * srv:ServerMethod -> Boolean))
  (define (%method-matches? route-m req-m)
    (or (== route-m srv:MethodAny)
        (== route-m req-m)
        (and (== route-m srv:MethodGet) (== req-m srv:MethodHead))))

  (declare %find-route-by-id (U32 * (List (RingRouteEntry :r :e)) -> (Optional (RingRouteEntry :r :e))))
  (define (%find-route-by-id rid entries)
    (match entries
      ((Nil) None)
      ((Cons e rest)
       (if (== (ring-route-id e) rid) (Some e) (%find-route-by-id rid rest)))))

  (declare %find-route-by-path
           (RingRequest * (List String) * (List (RingRouteEntry :r :e)) * (List String)
            -> (Tuple (Optional (Tuple (RingRouteEntry :r :e) (List (Tuple String String))))
                      (List String))))
  (define (%find-route-by-path req req-segs entries allowed-methods)
    (match entries
      ((Nil) (Tuple None (reverse allowed-methods)))
      ((Cons entry rest)
       (if (not (== (ring-route-websocket? entry) (req-is-websocket req)))
           (%find-route-by-path req req-segs rest allowed-methods)
           (match (%match-pattern-segs (%split-path-segments (ring-route-pattern entry)) req-segs Nil)
             ((None) (%find-route-by-path req req-segs rest allowed-methods))
             ((Some caps)
              (if (%method-matches? (ring-route-method entry) (req-method req))
                  (Tuple (Some (Tuple entry caps)) Nil)
                  (%find-route-by-path
                   req req-segs rest
                   (Cons (srv:server-method->string (ring-route-method entry)) allowed-methods)))))))))

  (declare %join-comma ((List String) -> String))
  (define (%join-comma xs)
    (match xs
      ((Nil) "")
      ((Cons x (Nil)) x)
      ((Cons x rest) (eff:cat x ", " (%join-comma rest)))))

  (declare routes-handler ((RingRouteTable :r RingError) -> (RingRequest -> (eff:Effect :r RingError (RingResponse :r)))))
  (define (routes-handler table)
    "Compile a declarative `RingRouteTable` into a standard `RingHandler` supporting
     Rust `route-id` dispatch, pure segment matching, automatic `:path-params` population,
     `:route-name` extension tagging, `404 Not Found`, and RFC 9110 `405 Method Not Allowed`."
    (let ((entries (ring-route-table-entries table)))
      (fn (req)
        (let ((rid (req-route-id req)))
          (match (if (> rid 0) (%find-route-by-id rid entries) None)
            ((Some entry)
             ((ring-route-handler entry) (req-ext-assoc +key-route-name+ (ring-route-name entry) req)))
            ((None)
             (match (%find-route-by-path req (%split-path-segments (req-uri req)) entries Nil)
               ((Tuple (Some (Tuple entry caps)) _)
                (let* ((pp (eff:params-from-pairs caps))
                       (merged (eff:params-merge (req-params req) pp))
                       (next-req (req-ext-assoc +key-route-name+ (ring-route-name entry)
                                                (req-with-params (req-with-path-params req pp) merged))))
                  ((ring-route-handler entry) next-req)))
               ((Tuple (None) allowed)
                (match allowed
                  ((Nil)
                   (eff:eff-succeed
                    (%build-ring-response 404 Nil (BodyText "Not Found") None Nil)))
                  (_
                   (eff:eff-succeed
                    (%build-ring-response
                     405
                     (singleton (srv:make-header-pair "allow" (%join-comma allowed)))
                     (BodyText "Method Not Allowed")
                     None Nil))))))))))))

  ;; Rust-Backed Reverse URL Generation (`ring:reverse-path`) -----------------

  (declare reverse-path
           (eff:HasRuntime :r => String * (List (Tuple String String)) * (List (Tuple String String))
            -> (eff:Effect :r RingError String)))
  (define (reverse-path route-name params query)
    "Generate a validated RFC 3986 reverse URL via Rust `srv:server-reverse-route-full`."
    (eff:eff-map-error
     into-ring-error
     (srv:server-reverse-route-full route-name params query None None None None))))

;;; First-Imposition Declarative Route Table Macro (`ring:def-routes`) --------

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defun %join-route-path (prefix pattern)
    (cl:cond
      ((cl:or (cl:null prefix) (cl:zerop (cl:length prefix))) pattern)
      ((cl:string= pattern "/") prefix)
      (cl:t
       (cl:let ((p (cl:string-right-trim "/" prefix))
                (s (cl:if (cl:and (cl:plusp (cl:length pattern)) (cl:char= (cl:char pattern 0) #\/))
                          pattern
                          (cl:concatenate 'cl:string "/" pattern))))
         (cl:concatenate 'cl:string p s)))))

  (cl:defun %single-mw-call-expr-p (form)
    "True when FORM is a single middleware factory expression like `(wrap-role \"barista\")`
     rather than a list of middleware functions like `(wrap-a wrap-b)` or `(wrap-a)`."
    (cl:and (cl:consp form)
            (cl:symbolp (cl:first form))
            (cl:not (cl:null (cl:rest form)))
            (cl:let ((n (cl:symbol-name (cl:first form))))
              (cl:or (cl:string-equal n "COMPOSE-MIDDLEWARE")
                     (cl:string-equal n "FN")
                     (cl:string-equal n "COALTON:FN")
                     (cl:and (cl:>= (cl:length n) 5)
                             (cl:string-equal n "WRAP-" :end1 5)
                             (cl:not (cl:every (cl:lambda (x)
                                                 (cl:and (cl:symbolp x)
                                                         (cl:not (cl:keywordp x))
                                                         (cl:>= (cl:length (cl:symbol-name x)) 5)
                                                         (cl:string-equal (cl:symbol-name x) "WRAP-" :end1 5)))
                                               (cl:rest form))))))))

  (cl:defun %normalize-mw-list (raw-mw)
    (cl:cond
      ((cl:null raw-mw) cl:nil)
      ((cl:and (cl:consp raw-mw) (cl:not (%single-mw-call-expr-p raw-mw))) raw-mw)
      (cl:t (cl:list raw-mw))))

  (cl:defun %extract-route-mw-and-auth (opts)
    "Extract `:middleware` plus route-level auth/RBAC/CSRF guards into an ordered list of Ring middleware forms."
    (cl:let ((user-mws cl:nil)
             (auth-opts cl:nil))
      (cl:loop :for (k v) :on opts :by #'cl:cddr :do
        (cl:cond
          ((cl:eq k :middleware)
           (cl:setf user-mws (cl:append user-mws (%normalize-mw-list v))))
          ((cl:member k '(:authenticated :recent-auth :role :roles :permission :permissions :scope :scopes :csrf) :test #'cl:eq)
           (cl:setf auth-opts (cl:append auth-opts (cl:list k v))))
          ((cl:member k '(:name :websocket) :test #'cl:eq)
           cl:nil)
          (cl:t
           (cl:error "Unknown ring:def-routes option ~S (allowed: :name :websocket :middleware :authenticated :recent-auth :role :roles :permission :permissions :scope :scopes :csrf)" k))))
      (cl:append user-mws (cl:when auth-opts (ri:expand-auth-middleware-forms auth-opts)))))

  (cl:defun %wrap-handler-with-mws (handler mws)
    (cl:cond
      ((cl:null mws) handler)
      ((cl:= (cl:length mws) 1) `(,(cl:first mws) ,handler))
      (cl:t `((compose-middleware (coalton:make-list ,@mws)) ,handler)))))

(rt:defmacro! def-routes (name cl:&body clauses)
  "Define a Fast-Twitch-style declarative `RingRouteTable` with per-route `:middleware`,
   route-level `:authenticated`/`:role`/`:permission`/`:csrf`, and scoped `(:context ...)` groups:
     (ring:def-routes app-routes
       (:get  \"/\"            home-handler :name :home)
       (:post \"/orders\"      place-order  :name :place-order
                             :permission :orders/place :csrf t)
       (:context \"/admin\" :middleware ((ring:wrap-role \"admin\")
                                         (ring:wrap-anti-forgery (ring:csrf-config)))
         (:get  \"/roles\" list-roles :name :admin-roles)
         (:post \"/roles\" create-role :name :admin-create-role :permission :roles/manage)))"
  (cl:let ((env-type 'RingEnv)
           (error-type 'RingError)
           (export-opt :auto)
           (route-forms nil)
           (next-id 1))
    (cl:loop :while (cl:and clauses (cl:keywordp (cl:first clauses))) :do
      (cl:let ((k (cl:pop clauses)) (v (cl:pop clauses)))
        (cl:case k
          (:env    (cl:setf env-type v))
          (:error  (cl:setf error-type v))
          (:export (cl:setf export-opt v))
          (cl:otherwise (cl:error "Unknown ring:def-routes option ~S" k)))))
    (cl:labels
        ((emit-entries (items prefix inherited-mws)
           (cl:dolist (entry items)
             (cl:unless (cl:and (cl:consp entry) (cl:keywordp (cl:first entry)))
               (cl:error "ring:def-routes entry must start with a method keyword or :context, got ~S" entry))
             (cl:if (cl:eq (cl:first entry) :context)
                    (cl:let ((sub-prefix (cl:second entry))
                             (ctx-tail (cl:cddr entry))
                             (ctx-opts cl:nil))
                      (cl:unless (cl:stringp sub-prefix)
                        (cl:error "ring:def-routes :context expects `(:context \"/prefix\" [options...] <routes...>)`, got ~S" entry))
                      (cl:loop :while (cl:and ctx-tail (cl:keywordp (cl:first ctx-tail))) :do
                        (cl:when (cl:null (cl:cdr ctx-tail))
                          (cl:error "ring:def-routes :context option ~S is missing its value" (cl:first ctx-tail)))
                        (cl:let ((ck (cl:pop ctx-tail)) (cv (cl:pop ctx-tail)))
                          (cl:setf ctx-opts (cl:append ctx-opts (cl:list ck cv)))))
                      (cl:let ((group-mws (cl:append inherited-mws (%extract-route-mw-and-auth ctx-opts))))
                        (emit-entries ctx-tail (%join-route-path prefix sub-prefix) group-mws)))
                    (cl:progn
                      (cl:unless (cl:>= (cl:length entry) 3)
                        (cl:error "ring:def-routes entry expects `(method pattern handler &key name websocket middleware authenticated role permission csrf)`, got ~S" entry))
                      (cl:let* ((method-kw (cl:first entry))
                                (pattern   (%join-route-path prefix (cl:second entry)))
                                (handler   (cl:third entry))
                                (opts      (cl:cdddr entry))
                                (rname-raw (cl:getf opts :name))
                                (ws-p      (rt:opt-true-p (cl:getf opts :websocket)))
                                (rname     (cl:cond
                                             ((cl:stringp rname-raw) rname-raw)
                                             ((cl:keywordp rname-raw) (cl:string-downcase (cl:symbol-name rname-raw)))
                                             ((cl:symbolp rname-raw) (cl:string-downcase (cl:symbol-name rname-raw)))
                                             (cl:t (cl:format cl:nil "route-~D" next-id))))
                                (all-mws   (cl:append inherited-mws (%extract-route-mw-and-auth opts)))
                                (wrapped   (%wrap-handler-with-mws handler all-mws))
                                (rid       next-id))
                        (cl:incf next-id)
                        (cl:push `(%make-ring-route-entry
                                   ,rid ,rname ,(ri:ring-method-keyword->expr method-kw)
                                   ,pattern ,(cl:if ws-p 'coalton:True 'coalton:False)
                                   ,wrapped)
                                 route-forms)))))))
      (emit-entries clauses "" cl:nil))
    (rt:maybe-wrap-export
     export-opt (cl:list name)
     `(coalton:coalton-toplevel
        (coalton:declare ,name (RingRouteTable ,env-type ,error-type))
        (coalton:define ,name
          (%make-ring-route-table (coalton:make-list ,@(cl:nreverse route-forms))))))))
