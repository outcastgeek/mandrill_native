;;;; cl/mer/urls.lisp
;;;;
;;;; Pyramid reverse URL generation delegating route reversal, authority resolution,
;;;; segment percent-encoding, and RFC 3986 URL assembly strictly to Rust
;;;; (`srv:server-reverse-route-full`, `srv:server-join-encoded-path`,
;;;; `srv:server-resolve-authority`, `srv:server-format-url`).

(cl:in-package #:mer)

;; UrlOptions & UrlPregenerator ------------------------------------------------

(eff:def-record UrlOptions (:prefix url-opt :make %make-url-options)
  (:query  (:list (:tuple :string :string)))
  (:anchor (:opt :string))
  (:scheme (:opt :string))
  (:host   (:opt :string))
  (:port   (:opt :u16)))

(eff:def-record UrlPregenerator (:prefix upreg :make %make-url-pregenerator :accessors cl:nil)
  (:name :string)
  (:fn   (String * (List (Tuple String String)) * UrlOptions
          -> (Tuple (List (Tuple String String)) UrlOptions))))

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defun %url-opt-wrap-some (val)
    (cl:cond
      ((cl:or (cl:null val) (cl:eq val 'coalton:Nil) (cl:eq val 'coalton:None)) 'coalton:None)
      ((cl:and (cl:consp val) (cl:eq (cl:car val) 'coalton:Some)) val)
      (cl:t `(coalton:Some ,val))))

  (cl:defun %url-opt-compile-query (raw-q)
    (cl:cond
      ((cl:or (cl:null raw-q) (cl:eq raw-q 'coalton:Nil)) 'coalton:Nil)
      ((cl:and (cl:consp raw-q)
               (cl:every (cl:lambda (pair)
                           (cl:and (cl:consp pair)
                                   (cl:= (cl:length pair) 2)
                                   (cl:or (cl:keywordp (cl:car pair))
                                          (cl:stringp (cl:car pair)))))
                         raw-q))
       `(coalton:make-list
         ,@(cl:loop for (qk qv) in raw-q
                    collect `(coalton-prelude:Tuple
                              ,(cl:if (cl:keywordp qk) (cl:string-downcase (cl:symbol-name qk)) qk)
                              ,qv))))
      (cl:t raw-q))))

(cl:defmacro url-opts (cl:&rest plist)
  "Data-driven `UrlOptions` builder:
   `(url-opts :query ((:tab \"a b\")) :anchor \"sec 1\" :scheme \"https\" :host \"example.com\" :port 8443)`."
  (cl:unless (cl:evenp (cl:length plist))
    (cl:error "mer:url-opts expects an even keyword plist, got ~S" plist))
  (cl:let ((q-expr 'coalton:Nil)
           (anchor-expr 'coalton:None)
           (scheme-expr 'coalton:None)
           (host-expr 'coalton:None)
           (port-expr 'coalton:None))
    (cl:loop for (k v) on plist by #'cl:cddr do
      (cl:case k
        (:query  (cl:setf q-expr (%url-opt-compile-query v)))
        (:anchor (cl:setf anchor-expr (%url-opt-wrap-some v)))
        (:scheme (cl:setf scheme-expr (%url-opt-wrap-some v)))
        (:host   (cl:setf host-expr (%url-opt-wrap-some v)))
        (:port   (cl:setf port-expr (%url-opt-wrap-some v)))
        (cl:otherwise
         (cl:error "Unknown mer:url-opts key ~S (allowed: :query :anchor :scheme :host :port)" k))))
    `(%make-url-options ,q-expr ,anchor-expr ,scheme-expr ,host-expr ,port-expr)))

(cl:defmacro url-pregenerator (cl:&rest opts)
  "Data-driven Clojure/Malli builder for `UrlPregenerator`:
     (mer:url-pregenerator :name \"i18n-lang\" :fn (fn (loc params opts) ...))"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "mer:url-pregenerator requires an even keyword plist, got ~S" opts))
  (cl:let ((name-expr cl:nil)
           (fn-expr cl:nil))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:name (cl:setf name-expr (cl:if (cl:keywordp v) (cl:string-downcase (cl:symbol-name v)) v)))
        (:fn   (cl:setf fn-expr v))
        (cl:otherwise (cl:error "Unknown mer:url-pregenerator option ~S" k))))
    (cl:unless name-expr (cl:error "mer:url-pregenerator requires :name"))
    (cl:unless fn-expr   (cl:error "mer:url-pregenerator requires :fn"))
    `(%make-url-pregenerator ,name-expr ,fn-expr)))

(coalton-toplevel

  (declare default-url-options (Void -> UrlOptions))
  (define (default-url-options) (UrlOptions Nil None None None None))

  (declare apply-pregenerator ((MerRequest :ctx) * UrlPregenerator * (List (Tuple String String)) * UrlOptions -> (Tuple (List (Tuple String String)) UrlOptions)))
  (define (apply-pregenerator req pregen params opts)
    ((.fn pregen) (request-locale-name req) params opts))

  ;; Rust-Backed Authority & RFC 3986 Query/Anchor Helpers ---------------------

  (declare append-query-and-anchor (String * (List (Tuple String String)) * (Optional String) -> String))
  (define (append-query-and-anchor base-url query anchor)
    (eff:result-or base-url (srv:server-format-url base-url query anchor None None None)))

  (declare %resolve-authority ((MerRequest :ctx) * UrlOptions -> (Result srv:ServerError String)))
  (define (%resolve-authority req opts)
    (srv:server-resolve-authority
     (req-header req "x-forwarded-host")
     (req-header req "host")
     (req-header req "x-forwarded-proto")
     (.scheme opts)
     (.host opts)
     (.port opts)))

  ;; Reversible Route URLs (Strictly via Rust `server-reverse-route-full`) -----

  (define (%find-route-pregenerator target entries)
    (match entries
      ((Nil) None)
      ((Cons (Tuple rname preg) rest)
       (if (== rname target) (Some preg) (%find-route-pregenerator target rest)))))

  (declare %lookup-route-pregenerator ((MerRequest :ctx) * String -> (Optional UrlPregenerator)))
  (define (%lookup-route-pregenerator req route-name)
    (match (request-reified-get req "mer:cfg:route-pregenerators")
      ((None) None)
      ((Some raw)
       (let ((entries (lisp (-> (List (Tuple String UrlPregenerator))) (raw) raw)))
         (%find-route-pregenerator route-name entries)))))

  (declare route-path
           (eff:HasRuntime :r => (MerRequest :ctx) * String * (List (Tuple String String))
            -> (eff:Effect :r srv:ServerError String)))
  (define (route-path req route-name params)
    (match (%lookup-route-pregenerator req route-name)
      ((None)
       (srv:server-reverse-route route-name params))
      ((Some pregen)
       (let* ((prepared (apply-pregenerator req pregen params (default-url-options)))
              (final-params (fst prepared))
              (final-opts (snd prepared)))
         (srv:server-reverse-route-full
          route-name final-params (.query final-opts) (.anchor final-opts) None None None)))))

  (declare route-url-with-options (eff:HasRuntime :r => (MerRequest :ctx) * String * (List (Tuple String String)) * (Optional UrlPregenerator) * UrlOptions -> (eff:Effect :r srv:ServerError String)))
  (define (route-url-with-options req route-name params pregen opts)
    (let* ((effective-pregen (match pregen
                               ((Some p) (Some p))
                               ((None)   (%lookup-route-pregenerator req route-name))))
           (prepared (match effective-pregen
                       ((None)   (Tuple params opts))
                       ((Some p) (apply-pregenerator req p params opts))))
           (final-params (fst prepared))
           (final-opts (snd prepared)))
      (do
        (prefix <- (eff:eff-from-result (%resolve-authority req final-opts)))
        (reversed <- (srv:server-reverse-route-full
                      route-name final-params (.query final-opts) (.anchor final-opts)
                      None None None))
        (eff:eff-succeed (eff:cat prefix reversed)))))

  (declare route-url (eff:HasRuntime :r => (MerRequest :ctx) * String * (List (Tuple String String)) -> (eff:Effect :r srv:ServerError String)))
  (define (route-url req route-name params)
    (route-url-with-options req route-name params None (default-url-options)))

  ;; Resource & Static Path / URL Builders (Strictly via Rust `server-join-encoded-path`)

  (declare resource-path ((List String) * (List String) * UrlOptions -> String))
  (define (resource-path resource-segments elements opts)
    (eff:result-or
     "/"
     (srv:server-join-encoded-path
      "" (append resource-segments elements) (.query opts) (.anchor opts) None None None)))

  (declare resource-url ((MerRequest :ctx) * (List String) * (List String) * UrlOptions -> String))
  (define (resource-url req resource-segments elements opts)
    (let ((path (resource-path resource-segments elements opts)))
      (eff:cat (eff:result-or "" (%resolve-authority req opts)) path)))

  (declare static-path (String * String * UrlOptions -> String))
  (define (static-path prefix subpath opts)
    (eff:result-or
     "/"
     (srv:server-join-encoded-path
      (eff:cat prefix "/" subpath) Nil (.query opts) (.anchor opts) None None None)))

  (declare static-url ((MerRequest :ctx) * String * String * UrlOptions -> String))
  (define (static-url req prefix subpath opts)
    (let ((path (static-path prefix subpath opts)))
      (eff:cat (eff:result-or "" (%resolve-authority req opts)) path)))

  ;; Current-Route Reversal ----------------------------------------------------

  (define (%assoc-contains-key? key pairs)
    (match pairs
      ((Nil) False)
      ((Cons (Tuple k _) rest)
       (or (== k key) (%assoc-contains-key? key rest)))))

  (define (%filter-overridden base overrides)
    (match base
      ((Nil) Nil)
      ((Cons (Tuple k v) rest)
       (if (%assoc-contains-key? k overrides)
           (%filter-overridden rest overrides)
           (Cons (Tuple k v) (%filter-overridden rest overrides))))))

  (define (%combine-matchdict-overrides base overrides)
    (append (%filter-overridden base overrides) overrides))

  (declare current-route-path (eff:HasRuntime :r => (MerRequest :ctx) * (List (Tuple String String)) * UrlOptions -> (eff:Effect :r srv:ServerError String)))
  (define (current-route-path req override-params opts)
    (let ((rname (request-route-name req)))
      (do
        (_ <- (eff:require-non-empty rname
                                     (srv:ServerInvalidArg "current-route-path: request has no matched route-name")))
        (srv:server-reverse-route-full
         rname (%combine-matchdict-overrides (request-matchdict req) override-params)
         (.query opts) (.anchor opts) None None None))))

  (declare current-route-url (eff:HasRuntime :r => (MerRequest :ctx) * (List (Tuple String String)) * UrlOptions -> (eff:Effect :r srv:ServerError String)))
  (define (current-route-url req override-params opts)
    (let ((rname (request-route-name req)))
      (do
        (_ <- (eff:require-non-empty rname
                                     (srv:ServerInvalidArg "current-route-url: request has no matched route-name")))
        (route-url-with-options
         req rname (%combine-matchdict-overrides (request-matchdict req) override-params) None opts))))

  ;; Error-Lifted Reverse URL Helpers for Handlers (`MerError`) & HTML (`HtmlError`)

  (declare %route-path-mer (eff:HasRuntime :r => (MerRequest :ctx) * String * (List (Tuple String String)) -> (eff:Effect :r MerError String)))
  (define (%route-path-mer req route-name params)
    (eff:eff-map-error (fn (e) (status-code->mer-error (srv:server-error->status e) (srv:server-error-message e)))
                       (route-path req route-name params)))

  (declare %route-url-mer (eff:HasRuntime :r => (MerRequest :ctx) * String * (List (Tuple String String)) -> (eff:Effect :r MerError String)))
  (define (%route-url-mer req route-name params)
    (eff:eff-map-error (fn (e) (status-code->mer-error (srv:server-error->status e) (srv:server-error-message e)))
                       (route-url req route-name params)))

  (declare %route-url-with-options-mer (eff:HasRuntime :r => (MerRequest :ctx) * String * (List (Tuple String String)) * (Optional UrlPregenerator) * UrlOptions -> (eff:Effect :r MerError String)))
  (define (%route-url-with-options-mer req route-name params pregen opts)
    (eff:eff-map-error (fn (e) (status-code->mer-error (srv:server-error->status e) (srv:server-error-message e)))
                       (route-url-with-options req route-name params pregen opts)))

  (declare %route-path-html (eff:HasRuntime :r => (MerRequest :ctx) * String * (List (Tuple String String)) -> (eff:Effect :r html:HtmlError String)))
  (define (%route-path-html req route-name params)
    (eff:eff-map-error (fn (e) (html:HtmlProtocolError (srv:server-error-message e)))
                       (route-path req route-name params)))

  (declare %route-url-html (eff:HasRuntime :r => (MerRequest :ctx) * String * (List (Tuple String String)) -> (eff:Effect :r html:HtmlError String)))
  (define (%route-url-html req route-name params)
    (eff:eff-map-error (fn (e) (html:HtmlProtocolError (srv:server-error-message e)))
                       (route-url req route-name params)))

  (declare %route-url-with-options-html (eff:HasRuntime :r => (MerRequest :ctx) * String * (List (Tuple String String)) * (Optional UrlPregenerator) * UrlOptions -> (eff:Effect :r html:HtmlError String)))
  (define (%route-url-with-options-html req route-name params pregen opts)
    (eff:eff-map-error (fn (e) (html:HtmlProtocolError (srv:server-error-message e)))
                       (route-url-with-options req route-name params pregen opts))))
