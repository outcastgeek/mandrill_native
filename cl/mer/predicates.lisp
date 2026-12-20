;;;; cl/mer/predicates.lisp
;;;;
;;;; Pyramid Route and View predicate ADTs and evaluators delegating RFC 9110
;;;; `Accept` matching (`srv:server-accept-matches`) and `application/x-www-form-urlencoded`
;;;; body parsing (`srv:server-form-param`) strictly to Rust.

(cl:in-package #:mer)

(coalton-toplevel

  ;; Predicate ADTs ------------------------------------------------------------

  (define-type RoutePredicate
    (PredMethod srv:ServerMethod)
    (PredHeader String (Optional String))
    (PredQueryParam String (Optional String))
    (PredMatchParam String String)
    (PredXhr Boolean)
    (PredAccept String)
    (PredCustom String ((MerRequest eff:RawVal) -> Boolean)))

  (define-type ViewPredicate
    (ViewPredMethod srv:ServerMethod)
    (ViewPredAccept String)
    (ViewPredXhr Boolean)
    (ViewPredHeader String (Optional String))
    (ViewPredRequestParam String (Optional String))
    (ViewPredContextName String)
    (ViewPredContainment String)
    (ViewPredPermission String)
    (ViewPredCheckCsrf Boolean)
    (ViewPredRouteName String)
    (ViewPredPaths (List String))
    (ViewPredCustom String ((MerRequest eff:RawVal) -> Boolean)))

  ;; Shared Helpers ------------------------------------------------------------

  (declare %erase-req-ctx ((MerRequest :ctx) -> (MerRequest eff:RawVal)))
  (define (%erase-req-ctx req)
    (let ((ctx (request-context req)))
      (request-with-context req (lisp (-> eff:RawVal) (ctx) ctx))))

  (define (%method-matches? expected actual)
    (match expected
      ((srv:MethodAny) True)
      (_ (== expected actual))))

  (define (%optional-value-matches? opt-actual opt-expected)
    (match (Tuple opt-actual opt-expected)
      ((Tuple (None) _)                 False)
      ((Tuple (Some _) (None))          True)
      ((Tuple (Some actual) (Some exp)) (== actual exp))))

  (define (%header-matches? req name opt-expected)
    (%optional-value-matches? (req-header req name) opt-expected))

  (define (%query-param-matches? req key opt-expected)
    (%optional-value-matches? (request-query-param req key) opt-expected))

  (declare %form-param-matches? ((MerRequest :ctx) * String * (Optional String) -> Boolean))
  (define (%form-param-matches? req key opt-expected)
    (match (req-header req "content-type")
      ((None) False)
      ((Some ct)
       (%optional-value-matches? (srv:server-form-param ct (req-body req) key) opt-expected))))

  (define (%request-is-xhr? req)
    (match (req-header req "x-requested-with")
      ((None) False)
      ((Some val)
       (== (str:downcase (lisp (-> String) (val) (%mer-trim-http-ws val))) "xmlhttprequest"))))

  (declare %accept-matches? ((MerRequest :ctx) * String -> Boolean))
  (define (%accept-matches? req media-type)
    (match (req-header req "accept")
      ((None)     (or (== media-type "*/*") (== media-type "text/html")))
      ((Some hdr) (srv:server-accept-matches hdr media-type))))

  (declare %path-pattern-matches? (String * String -> Boolean))
  (define (%path-pattern-matches? pat actual)
    (if (eff:str-empty? pat)
        (eff:str-empty? actual)
        (match (str:strip-suffix "*" pat)
          ((Some prefix)
           (or (eff:str-starts-with? actual prefix)
               (if (eff:str-empty? prefix)
                   False
                   (match (str:strip-suffix "/" prefix)
                     ((Some bare) (== actual bare))
                     ((None)      False)))))
          ((None)
           (if (and (not (== pat "/")) (eff:opt-some? (str:strip-suffix "/" pat)))
               (eff:str-starts-with? actual pat)
               (== actual pat))))))

  (declare %paths-match? ((List String) * String -> Boolean))
  (define (%paths-match? patterns actual)
    (match patterns
      ((Nil) False)
      ((Cons pat rest)
       (or (%path-pattern-matches? pat actual)
           (%paths-match? rest actual)))))

  (define (%last-string-or-empty xs)
    (match xs
      ((Nil) "")
      ((Cons head (Nil)) head)
      ((Cons _ rest) (%last-string-or-empty rest))))

  (define (%string-list-contains? target xs)
    (match xs
      ((Nil) False)
      ((Cons head rest) (or (== head target) (%string-list-contains? target rest)))))

  ;; Route & View Predicate Evaluators -----------------------------------------

  (declare evaluate-route-predicate (RoutePredicate * (MerRequest :ctx) -> Boolean))
  (define (evaluate-route-predicate pred req)
    (match pred
      ((PredMethod expected)         (%method-matches? expected (request-method req)))
      ((PredHeader name opt-val)     (%header-matches? req name opt-val))
      ((PredQueryParam key opt-val)  (%query-param-matches? req key opt-val))
      ((PredMatchParam key expected) (%optional-value-matches? (request-match-param req key) (Some expected)))
      ((PredXhr expected?)           (== (%request-is-xhr? req) expected?))
      ((PredAccept media-type)       (%accept-matches? req media-type))
      ((PredCustom _ pred-fn)        (pred-fn (%erase-req-ctx req)))))

  (declare evaluate-route-predicates ((List RoutePredicate) * (MerRequest :ctx) -> Boolean))
  (define (evaluate-route-predicates preds req)
    (match preds
      ((Nil) True)
      ((Cons pred rest)
       (and (evaluate-route-predicate pred req)
            (evaluate-route-predicates rest req)))))

  (declare evaluate-view-predicate (ViewPredicate * (MerRequest :ctx) -> Boolean))
  (define (evaluate-view-predicate pred req)
    "Evaluate a `ViewPredicate` (`ViewPredPermission` & `ViewPredCheckCsrf` are enforced post-selection)."
    (match pred
      ((ViewPredMethod expected)          (%method-matches? expected (request-method req)))
      ((ViewPredAccept media-type)        (%accept-matches? req media-type))
      ((ViewPredXhr expected?)            (== (%request-is-xhr? req) expected?))
      ((ViewPredHeader name opt-val)      (%header-matches? req name opt-val))
      ((ViewPredRequestParam key opt-val) (or (%query-param-matches? req key opt-val)
                                              (%form-param-matches? req key opt-val)))
      ((ViewPredContextName expected-name)
       (match (request-reified-get req "__mer_context_name__")
         ((Some raw-name)
          (== (str:downcase (lisp (-> String) (raw-name) (cl:if (cl:stringp raw-name) raw-name "")))
              (str:downcase expected-name)))
         ((None)
          (let ((ctx (request-context req)))
            (let ((ctx-ty (lisp (-> String) (ctx) (mi:context-type-name ctx))))
              (or (== (str:downcase ctx-ty) (str:downcase expected-name))
                  (== (str:downcase (%last-string-or-empty (request-traversed req)))
                      (str:downcase expected-name))))))))
      ((ViewPredContainment ancestor-name)
       (or (eff:str-empty? ancestor-name)
           (%string-list-contains? ancestor-name (request-traversed req))))
      ((ViewPredPermission perm)          (eff:non-empty? perm))
      ((ViewPredCheckCsrf _)              True)
      ((ViewPredRouteName expected-route) (== (request-route-name req) expected-route))
      ((ViewPredPaths patterns)           (%paths-match? patterns (request-path req)))
      ((ViewPredCustom _ pred-fn)         (pred-fn (%erase-req-ctx req)))))

  (declare evaluate-view-predicates ((List ViewPredicate) * (MerRequest :ctx) -> Boolean))
  (define (evaluate-view-predicates preds req)
    (match preds
      ((Nil) True)
      ((Cons pred rest)
       (and (evaluate-view-predicate pred req)
            (evaluate-view-predicates rest req))))))

;;; Data-Driven Clojure/Malli Predicate Builders (`view-predicates` / `route-predicates`)

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defun %pred-resolve-method (raw)
    (cl:case raw
      (:get     'srv:MethodGet)
      (:post    'srv:MethodPost)
      (:put     'srv:MethodPut)
      (:patch   'srv:MethodPatch)
      (:delete  'srv:MethodDelete)
      (:head    'srv:MethodHead)
      (:options 'srv:MethodOptions)
      (:any     'srv:MethodAny)
      (cl:otherwise
       (cl:if (cl:keywordp raw)
              (cl:error "Unknown HTTP method keyword ~S in predicate (allowed: :get :post :put :patch :delete :head :options :any)" raw)
              raw))))

  (cl:defun %pred-resolve-bool (raw)
    (cl:cond
      ((cl:member raw '(cl:t coalton:True :true) :test #'cl:eq) 'coalton:True)
      ((cl:member raw '(cl:nil coalton:Nil coalton:False :false) :test #'cl:eq) 'coalton:False)
      (cl:t raw)))

  (cl:defun %pred-key-str (raw)
    (cl:if (cl:keywordp raw) (cl:string-downcase (cl:symbol-name raw)) raw))

  (cl:defun %pred-perm-str (raw)
    (cl:if (cl:keywordp raw)
           (cl:substitute #\: #\/ (cl:string-downcase (cl:symbol-name raw)))
           raw))

  (cl:defun %pred-opt-str (args label)
    (cl:case (cl:length args)
      (1 'coalton:None)
      (2 (cl:let ((v (cl:second args)))
           (cl:cond
             ((cl:or (cl:null v) (cl:eq v 'coalton:Nil) (cl:eq v 'coalton:None)) 'coalton:None)
             ((cl:and (cl:consp v) (cl:eq (cl:car v) 'coalton:Some)) v)
             (cl:t `(coalton:Some ,v)))))
      (cl:otherwise
       (cl:error "Predicate ~S expects 1 or 2 arguments (name [value]), got ~S" label args))))

  (cl:defun %compile-view-pred-clause (clause)
    (cl:unless (cl:and (cl:consp clause) (cl:keywordp (cl:car clause)))
      (cl:error "view-predicates entry must be a keyword clause like (:method :post), got ~S" clause))
    (cl:let ((tag (cl:car clause))
             (args (cl:cdr clause)))
      (cl:case tag
        (:method      `(ViewPredMethod ,(%pred-resolve-method (cl:first args))))
        (:accept      `(ViewPredAccept ,(cl:first args)))
        (:xhr         `(ViewPredXhr ,(%pred-resolve-bool (cl:first args))))
        (:header        `(ViewPredHeader ,(%pred-key-str (cl:first args)) ,(%pred-opt-str args :header)))
        (:request-param `(ViewPredRequestParam ,(%pred-key-str (cl:first args)) ,(%pred-opt-str args :request-param)))
        (:context       `(ViewPredContextName ,(%pred-key-str (cl:first args))))
        (:containment   `(ViewPredContainment ,(%pred-key-str (cl:first args))))
        (:permission    `(ViewPredPermission ,(%pred-perm-str (cl:first args))))
        (:csrf          `(ViewPredCheckCsrf ,(%pred-resolve-bool (cl:first args))))
        (:route         `(ViewPredRouteName ,(%pred-key-str (cl:first args))))
        (:paths         `(ViewPredPaths
                          ,(cl:if (cl:and (cl:= (cl:length args) 1) (cl:listp (cl:first args)))
                                  `(coalton:make-list ,@(cl:first args))
                                  `(coalton:make-list ,@args))))
        (:custom        (cl:unless (cl:= (cl:length args) 2)
                          (cl:error "(:custom name fn) expects 2 arguments, got ~S" args))
                        `(ViewPredCustom ,(%pred-key-str (cl:first args)) ,(cl:second args)))
        (cl:otherwise
         (cl:error "Unknown view predicate clause ~S (allowed: :method :accept :xhr :header :request-param :context :containment :permission :csrf :route :paths :custom)" tag)))))

  (cl:defun %compile-route-pred-clause (clause)
    (cl:unless (cl:and (cl:consp clause) (cl:keywordp (cl:car clause)))
      (cl:error "route-predicates entry must be a keyword clause like (:method :get), got ~S" clause))
    (cl:let ((tag (cl:car clause))
             (args (cl:cdr clause)))
      (cl:case tag
        (:method `(PredMethod ,(%pred-resolve-method (cl:first args))))
        (:header `(PredHeader ,(%pred-key-str (cl:first args)) ,(%pred-opt-str args :header)))
        (:query  `(PredQueryParam ,(%pred-key-str (cl:first args)) ,(%pred-opt-str args :query)))
        (:match  (cl:unless (cl:= (cl:length args) 2)
                   (cl:error "(:match key expected) expects 2 arguments, got ~S" args))
                 `(PredMatchParam ,(%pred-key-str (cl:first args)) ,(cl:second args)))
        (:xhr    `(PredXhr ,(%pred-resolve-bool (cl:first args))))
        (:accept `(PredAccept ,(cl:first args)))
        (:custom (cl:unless (cl:= (cl:length args) 2)
                   (cl:error "(:custom name fn) expects 2 arguments, got ~S" args))
                 `(PredCustom ,(%pred-key-str (cl:first args)) ,(cl:second args)))
        (cl:otherwise
         (cl:error "Unknown route predicate clause ~S (allowed: :method :header :query :match :xhr :accept :custom)" tag))))))

(cl:defmacro view-predicates (cl:&body clauses)
  "Data-driven `ViewPredicate` list builder:
   `(view-predicates (:method :post) (:xhr True) (:header \"X-Custom\" \"1\") (:accept \"application/json\") (:paths \"/api/*\"))`."
  (cl:if (cl:null clauses)
         'coalton:Nil
         `(coalton:make-list ,@(cl:mapcar #'%compile-view-pred-clause clauses))))
