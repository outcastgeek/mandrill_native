;;;; cl/mer/testing.lisp
;;;;
;;;; In-process zero-port Pyramid synthetic HTTP test harness (`TestRequestSpec`,
;;;; `test-dispatch-synthetic`, assertions) and automated SBCL subprocess negative
;;;; compile-fail proof runner (`run-negative-proof`).

(cl:in-package #:mer-testing)

(eff:def-record TestRequestSpec (:prefix trs :make %make-test-request-spec :accessors cl:nil)
  (method  srv:ServerMethod)
  (path    String)
  (query   String)
  (headers (List srv:HeaderPair))
  (body    eff:Octets))

(eff:def-record NegativeProofSpec (:prefix nps :make %make-negative-proof-spec :accessors cl:nil)
  (label              String)
  (snippet            String)
  (expected-substring String))

(eff:def-record NegativeProofOutcome (:prefix proof)
  (passed    Boolean :accessor proof-passed?)
  (exit-code I32)
  (output    String))

(cl:defmacro test-request (cl:&rest args)
  "Data-driven Clojure/Malli builder for `TestRequestSpec`:
     (mtest:test-request :get \"/menu\" :query \"a=1\" :headers ((:host \"app.test\")))
     (mtest:test-request :method :post :path \"/orders\" :body \"qty=2\")"
  (cl:labels
      ((method->ct (m)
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
                  (cl:otherwise `(srv:MethodCustom ,(cl:string-upcase (cl:symbol-name m)))))
                m))
       (compile-hdrs (raw)
         (cl:cond
           ((cl:or (cl:null raw) (cl:eq raw 'coalton:Nil)) 'coalton:Nil)
           ((cl:and (cl:consp raw) (cl:every #'cl:consp raw)
                    (cl:not (cl:symbolp (cl:first raw))))
            `(coalton:make-list
              ,@(cl:mapcar
                 (cl:lambda (pair)
                   (cl:let ((k (cl:first pair))
                            (v (cl:second pair)))
                     `(srv:make-header-pair
                       ,(cl:if (cl:keywordp k) (cl:string-downcase (cl:symbol-name k)) k)
                       ,v)))
                 raw)))
           (cl:t raw)))
       (compile-body (raw)
         (cl:cond
           ((cl:null raw) '(eff:octets-empty))
           ((cl:stringp raw) `(eff:octets-from-string ,raw))
           (cl:t raw))))
    (cl:let ((m-expr cl:nil) (has-m cl:nil)
             (p-expr cl:nil) (has-p cl:nil)
             (q-expr "")
             (h-expr 'coalton:Nil)
             (b-expr '(eff:octets-empty))
             (opts args))
      (cl:when (cl:and (cl:>= (cl:length opts) 2)
                       (cl:not (cl:member (cl:first opts)
                                          '(:method :path :query :headers :body) :test #'cl:eq)))
        (cl:setf m-expr (method->ct (cl:pop opts)) has-m cl:t
                 p-expr (cl:pop opts)              has-p cl:t))
      (cl:unless (cl:evenp (cl:length opts))
        (cl:error "mer-testing:test-request requires an even keyword plist, got ~S" opts))
      (cl:loop :for (k v) :on opts :by #'cl:cddr :do
        (cl:case k
          (:method  (cl:setf m-expr (method->ct v) has-m cl:t))
          (:path    (cl:setf p-expr v has-p cl:t))
          (:query   (cl:setf q-expr v))
          (:headers (cl:setf h-expr (compile-hdrs v)))
          (:body    (cl:setf b-expr (compile-body v)))
          (cl:otherwise
           (cl:error "Unknown mer-testing:test-request option ~S (allowed: :method :path :query :headers :body)" k))))
      (cl:unless has-m (cl:error "mer-testing:test-request requires :method"))
      (cl:unless has-p (cl:error "mer-testing:test-request requires :path"))
      `(%make-test-request-spec ,m-expr ,p-expr ,q-expr ,h-expr ,b-expr))))

(cl:defmacro negative-proof (cl:&rest opts)
  "Data-driven Clojure/Malli builder for `NegativeProofSpec`:
     (mtest:negative-proof :label \"NP#16\" :snippet \"...\" :expected \"Unknown route\")"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "mer-testing:negative-proof requires an even keyword plist, got ~S" opts))
  (cl:let ((lbl-expr cl:nil) (has-lbl cl:nil)
           (snp-expr cl:nil) (has-snp cl:nil)
           (exp-expr cl:nil) (has-exp cl:nil))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:label    (cl:setf lbl-expr v has-lbl cl:t))
        (:snippet  (cl:setf snp-expr v has-snp cl:t))
        (:expected (cl:setf exp-expr v has-exp cl:t))
        (cl:otherwise
         (cl:error "Unknown mer-testing:negative-proof option ~S (allowed: :label :snippet :expected)" k))))
    (cl:unless has-lbl (cl:error "mer-testing:negative-proof requires :label"))
    (cl:unless has-snp (cl:error "mer-testing:negative-proof requires :snippet"))
    (cl:unless has-exp (cl:error "mer-testing:negative-proof requires :expected"))
    `(%make-negative-proof-spec ,lbl-expr ,snp-expr ,exp-expr)))

(coalton-toplevel

  ;; In-Process Synthetic HTTP Test Harness ------------------------------------

  (declare test-get (String * String * (List srv:HeaderPair) -> TestRequestSpec))
  (define (test-get path query headers)
    (TestRequestSpec srv:MethodGet path query headers (eff:octets-empty)))

  (declare test-post (String * String * (List srv:HeaderPair) * eff:Octets -> TestRequestSpec))
  (define (test-post path query headers body)
    (TestRequestSpec srv:MethodPost path query headers body))

  (define (%commit-exit-and-finish req-id req handler-exit)
    (let ((resp (match handler-exit
                  ((eff:Succeeded ok-resp)       (mer:run-response-callbacks req ok-resp))
                  ((eff:Failed mer-err)          (mer:run-response-callbacks req (mer:mer-error->response mer-err)))
                  ((eff:Defected msg)            (ring:response :status 500 :body msg))
                  ((eff:Interrupted)             (ring:response :status 503 :body "Request interrupted"))
                  ((eff:FinalizationFailed msg)  (ring:response :status 500 :body msg)))))
      (eff:eff-ensuring
       (eff:eff-void (mer:commit-mer-response req-id resp))
       (eff:eff-sync (fn () (mer:run-finished-callbacks req))))))

  (declare test-dispatch-synthetic
           ((eff:HasRuntime :r) (eff:HasHtml :r)
            => TestRequestSpec * UFix * UFix
               * ((mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError (ring:RingResponse :r)))
               * :ctx
            -> (eff:Effect :r srv:ServerError srv:SyntheticResponse)))
  (define (test-dispatch-synthetic spec headers-capacity body-capacity handler initial-ctx)
    (do
      (_ <- (eff:require (> headers-capacity 0)
                         (srv:ServerInvalidArg "test-dispatch-synthetic: headers-capacity must be >= 1")))
      (_ <- (eff:require (> body-capacity 0)
                         (srv:ServerInvalidArg "test-dispatch-synthetic: body-capacity must be >= 1")))
      (req-id <- (srv:server-inject-synthetic-request
                  (.method spec) (.path spec) (.query spec)
                  (.headers spec) (.body spec)))
      (snap <- (srv:request-snapshot req-id))
      (let mer-req =
        (mer::%make-mer-request
         req-id (srv:request-snapshot-route-id snap) "" (srv:request-snapshot-method snap)
         (srv:request-snapshot-path snap) (srv:request-snapshot-query snap)
         (srv:request-snapshot-headers snap) (srv:request-snapshot-body snap)
         (srv:request-snapshot-captures snap)
         (srv:request-snapshot-csp-nonce snap) (srv:request-snapshot-locale-tag snap)
         (srv:request-snapshot-trace-id-hi snap) (srv:request-snapshot-trace-id-lo snap)
         initial-ctx))
      (handler-exit <- (eff:eff-exit (handler mer-req)))
      (_ <- (%commit-exit-and-finish req-id mer-req handler-exit))
      (srv:server-read-synthetic-response req-id)))

  (declare test-assert-status (srv:SyntheticResponse * U16 -> Boolean))
  (define (test-assert-status resp expected-status)
    (== (srv:synthetic-response-status resp) expected-status))

  (declare test-assert-body-contains (srv:SyntheticResponse * String -> Boolean))
  (define (test-assert-body-contains resp needle)
    (match (srv:synthetic-response-body-string resp)
      ((Err _) False)
      ((Ok body-str) (eff:str-contains? body-str needle))))

  ;; Automated SBCL Subprocess Negative Compile-Fail Proof Runner --------------

  (declare run-negative-proof (NegativeProofSpec -> NegativeProofOutcome))
  (define (run-negative-proof spec)
    (let* ((snippet (.snippet spec))
           (expected (.expected-substring spec))
           (triple (lisp (-> eff:RawVal) (snippet expected)
                     (cl:multiple-value-bind (passed-p exit-code output)
                         (mi:run-sbcl-compile-check snippet :expected-substring expected)
                       (cl:list passed-p exit-code output)))))
      (NegativeProofOutcome
       (lisp (-> Boolean) (triple) (cl:not (cl:null (cl:first triple))))
       (lisp (-> I32) (triple) (cl:second triple))
       (lisp (-> String) (triple) (cl:or (cl:third triple) "")))))

  ;; Monomorphic Coalton Test Helpers (Invoked by `test-harness.lisp`) ---------

  (declare %test-open-mvcc-pool
           (eff:RuntimeHandle * eff:CancellationToken * String * U32 * String
            -> (Tuple sql:SqlPool mer:MerEnv)))
  (define (%test-open-mvcc-pool rt cancel db-path max-conns locale)
    (let ((boot (mer::%make-mer-env rt None cancel locale)))
      (match (eff:run-effect-sync (sql:pool-open-mvcc db-path max-conns) boot)
        ((eff:Succeeded pool) (Tuple pool (mer::%make-mer-env rt (Some pool) cancel locale)))
        ((eff:Failed e)       (error (sql:sql-error-message e)))
        (_                    (error "with-test-db: failed to open Turso MVCC pool")))))

  (declare %test-close-pool (sql:SqlPool -> (eff:Effect mer:MerEnv sql:SqlError Unit)))
  (define (%test-close-pool pool) (sql:pool-close pool))

  (declare %test-migrate-up
           (sql:SqlPool * sql:MigrationCatalog -> (eff:Effect mer:MerEnv sql:SqlError Unit)))
  (define (%test-migrate-up pool migrations) (sql:migrate-up pool migrations))

  (declare %test-migrate-down
           (sql:SqlPool * sql:MigrationCatalog * I64 -> (eff:Effect mer:MerEnv sql:SqlError Unit)))
  (define (%test-migrate-down pool migrations target-ver)
    (sql:migrate-down pool migrations target-ver))

  (define (%grant-role-claims uid claims)
    (match claims
      ((Nil) (eff:eff-unit))
      ((Cons (Tuple role perm) rest)
       (do
         (id:identity-grant-role-claim uid role perm)
         (%grant-role-claims uid rest)))))

  (declare %test-login-and-grant
           (eff:RawVal * String * String * Boolean * (List (Tuple String String))
            -> (eff:Effect mer:MerEnv String (Tuple String id:IdentityUserId))))
  (define (%test-login-and-grant budget email password do-signup? claims)
    (do
      (pol <- (eff:result-err->string (mer:identity-security-policy-from-budget budget)))
      (signed-uid <-
        (if do-signup?
            (do
              (uid <- (eff:err->string (id:identity-signup email password)))
              (eff:err->string (%grant-role-claims uid claims))
              (eff:eff-succeed (Some uid)))
            (eff:eff-succeed None)))
      (let login-req = (mer:mer-req :post "/auth/login" :route :identity-login))
      (hdrs <- (eff:err->string (mer:policy-remember pol login-req email password)))
      (let cookie = (mer:first-set-cookie-pair hdrs))
      (resolved-uid <-
        (match signed-uid
          ((Some u) (eff:eff-succeed u))
          ((None)
           (do
             (let chk-req = (mer:mer-req :get "/" :headers ((:cookie cookie))))
             (uid-opt <- (eff:err->string (mer:policy-authenticated-userid pol chk-req)))
             (eff:eff-from-optional (fn () "test-login!: session cookie did not resolve user") uid-opt)))))
      (eff:eff-succeed (Tuple cookie resolved-uid))))

  (declare %test-mint-csrf
           (eff:RawVal * String * String * String -> (eff:Effect mer:MerEnv String String)))
  (define (%test-mint-csrf _budget cookie target-method target-uri)
    (let ((req (mer:mer-req :post target-uri :headers ((:cookie cookie)))))
      (eff:err->string (mer:get-csrf-token req target-method target-uri)))))
