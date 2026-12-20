;;;; cl/mer/dsl.lisp
;;;;
;;;; Pyramid request-context ergonomics exported by `#:mer/dsl`:
;;;; - Concise request accessors (`match-param`, `match-i64`, `query-param`, `query-i64`, ...)
;;;; - Request-bound Turso MVCC DB (`dbsession`, `db-query`, `db-query-one`, `db-query-opt`, `db-exec`)
;;;; - Request-bound encrypted sessions & flash (`session`, `pop-flash`, `flash!`)
;;;; - Request-bound live `identity_rs` & CSRF (`identity-ctx`, `authenticated-userid`,
;;;;   `authenticated?`, `has-permission`, `csrf-token`, `remember!`, `forget!`)
;;;; - Crisp explicitly bounded responses (`html-ok`, `html-status`, `text-ok`, `json-ok`, ...)

(cl:in-package #:mer/dsl)

(coalton-toplevel

  ;; Convenience Count Aliases -------------------------------------------------

  (declare count ((List :a) -> UFix))
  (define (count xs)     (eff:list-count xs))
  (declare count-i64 ((List :a) -> I64))
  (define (count-i64 xs) (eff:list-count-i64 xs))

  ;; Request Accessors (Pure Coalton Functions — Zero Wrapper Macros) ----------

  (declare match-param ((mer:MerRequest :ctx) * String -> (Optional String)))
  (define (match-param req key)             (mer:request-match-param req key))

  (declare query-param ((mer:MerRequest :ctx) * String -> (Optional String)))
  (define (query-param req key)             (mer:request-query-param req key))

  (declare from-result-with ((:e -> mer:MerError) * (Result :e :a) -> (eff:Effect :r mer:MerError :a)))
  (define (from-result-with err-fn res)
    "Lift a pure `(Result :e :a)` into `(Effect :r MerError :a)` mapping `Err` via `err-fn`."
    (match res
      ((Ok v)  (eff:eff-succeed v))
      ((Err e) (eff:eff-fail (err-fn e)))))

  (declare effective-locale ((mer:MerRequest :ctx) -> String))
  (define (effective-locale req)
    "Resolve the request's active BCP-47 locale via the router-bound `LocaleNegotiator` (or `req-locale`)."
    (match (mi18:request-locale-negotiator req)
      ((Some neg) (mi18:negotiate-request-locale neg req))
      ((None)
       (let ((loc (mer:request-locale-name req)))
         (if (eff:non-empty? loc) loc "en-US")))))

  (declare locale->lang (String -> String))
  (define (locale->lang locale)
    "Extract the lowercase primary language subtag from a BCP-47 locale via Rust `web:web-culture-primary-subtag`."
    (eff:result-or "" (web:web-culture-primary-subtag locale)))

  (declare req-lang ((mer:MerRequest :ctx) -> String))
  (define (req-lang req)
    "Extract the lowercase primary language tag for `req`'s active negotiated locale."
    (locale->lang (effective-locale req)))

  (define-class (PinnedLocaleSource :a :r)
    (%resolve-pinned-locale (:a -> (eff:Effect :r html:HtmlError (Tuple U64 String)))))

  (define-instance (PinnedLocaleSource String :r)
    (define (%resolve-pinned-locale s) (eff:eff-succeed (Tuple 0 s))))

  (define-instance (eff:HasI18n :r => PinnedLocaleSource (mer:MerRequest :ctx) :r)
    (define (%resolve-pinned-locale req)
      (eff:eff-map
       (fn (pc) (Tuple (web:pinned-catalog-generation-id pc) (web:pinned-catalog-accept-language pc)))
       (eff:eff-map-error
        (fn (e) (html:html-error-from-status (web:web-error->status e) (web:web-error-message e)))
        (mi18:request-pinned-catalog req)))))

  (declare %translate-pinned-html
           ((eff:HasI18n :r) (PinnedLocaleSource :src :r)
            => :src * String * (List (Tuple String String))
            -> (eff:Effect :r html:HtmlError String)))
  (define (%translate-pinned-html src key args)
    (do
      ((Tuple gen-id loc) <- (%resolve-pinned-locale src))
      (eff:eff-map-error
       (fn (e) (html:html-error-from-status (web:web-error->status e) (web:web-error-message e)))
       (eff:eff-map
        web:localized-text
        (do
          (rt <- (eff:eff-asks eff:i18n-handle))
          (let pc = (web:make-pinned-catalog rt gen-id loc))
          (match args
            ((Nil) (web:catalog-translate pc key))
            (_     (web:catalog-translate-args pc key args))))))))

  (declare %t-into-sink
           ((eff:HasI18n :r) (PinnedLocaleSource :src :r)
            => html:HtmlSink * :src * String * (List (Tuple String String))
            -> (eff:Effect :r html:HtmlError Unit)))
  (define (%t-into-sink sink src key args)
    (do
      (txt <- (%translate-pinned-html src key args))
      (html:html-sink-text sink txt)))

  (declare %t-into-attr
           ((eff:HasI18n :r) (PinnedLocaleSource :src :r)
            => html:HtmlSink * String * :src * String * (List (Tuple String String))
            -> (eff:Effect :r html:HtmlError Unit)))
  (define (%t-into-attr sink attr-name src key args)
    (do
      (txt <- (%translate-pinned-html src key args))
      (html:html-sink-attr sink attr-name txt)))

  (declare %t-text
           ((eff:HasI18n :r) (PinnedLocaleSource :src :r)
            => :src * String * (List (Tuple String String))
            -> (eff:Effect :r mer:MerError String)))
  (define (%t-text src key args)
    (do
      ((Tuple gen-id loc) <- (eff:eff-map-error %html-err->mer (%resolve-pinned-locale src)))
      (eff:eff-map-error
       (fn (e) (mer:status-code->mer-error (web:web-error->status e) (web:web-error-message e)))
       (eff:eff-map
        web:localized-text
        (do
          (rt <- (eff:eff-asks eff:i18n-handle))
          (let pc = (web:make-pinned-catalog rt gen-id loc))
          (match args
            ((Nil) (web:catalog-translate pc key))
            (_     (web:catalog-translate-args pc key args))))))))

  (declare locale-links
           (eff:HasRuntime :r => (mer:MerRequest :ctx) * String -> (eff:Effect :r mer:MerError (List mi18:HreflangLink))))
  (define (locale-links req fallback-route)
    "Build locale-switch `HreflangLink`s for ALL configured `:i18n` `:locales` on the active route."
    (mi18:request-locale-links req fallback-route))

  (declare locale-href ((List mi18:HreflangLink) * String -> String))
  (define (locale-href links lang)
    (mi18:locale-link-href links lang))

  ;; Polymorphic `IntoMerError` & Pyramid HTTP Exceptions ----------------------

  (define-class (IntoMerError :e)
    (into-mer-error (:e -> mer:MerError)))

  (define-instance (IntoMerError mer:MerError)
    (define (into-mer-error e) e))

  (define-instance (IntoMerError sql:SqlError)
    (define (into-mer-error e) (mdb:sql-error->mer-error e)))

  (define-instance (IntoMerError id:IdentityError)
    (define (into-mer-error e)
      (mer:status-code->mer-error (id:identity-error->status e) (id:identity-error-message e))))

  (define-instance (IntoMerError web:WebError)
    (define (into-mer-error e)
      (mer:status-code->mer-error (web:web-error->status e) (web:web-error-message e))))

  (define-instance (IntoMerError html:HtmlError)
    (define (into-mer-error e)
      (mer:status-code->mer-error (html:html-error->status e) (html:html-error-message e))))

  (define-instance (IntoMerError srv:ServerError)
    (define (into-mer-error e)
      (mer:status-code->mer-error (srv:server-error->status e) (srv:server-error-message e))))

  (define-instance (IntoMerError eff:RuntimeError)
    (define (into-mer-error e)
      (mer:status-code->mer-error (eff:runtime-error->status e) (eff:runtime-error-message e))))

  (define-instance (IntoMerError cms:CmsError)
    (define (into-mer-error e)
      (mer:status-code->mer-error (cms:cms-error->status e) (cms:cms-error-message e))))

  (declare mer-lift (IntoMerError :e => (eff:Effect :r :e :a) -> (eff:Effect :r mer:MerError :a)))
  (define (mer-lift eff-op)
    "Lift any typed Effect subsystem error (`SqlError`/`IdentityError`/`WebError`/`HtmlError`/`ServerError`/`RuntimeError`/`CmsError`) into `MerError`."
    (eff:eff-map-error into-mer-error eff-op))

  ;; Immutable Request Params & JSON Body Decoding -----------------------------

  (declare req-body-params ((mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError eff:Params)))
  (define (req-body-params req) (mer:request-body-params req))

  (declare req-json-body ((mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError (List (Tuple String eff:JsonValue)))))
  (define (req-json-body req) (mer:request-json-body req))

  ;; Effect/Result Auto-Lifting & Assertion Helpers for `def-effect-check` -----

  (define-class (%CheckLift :m :r :a (:m -> :a))
    (%check-lift (:m -> (eff:Effect :r String :a))))

  (define-instance (eff:HasErrorMessage :e => %CheckLift (eff:Effect :r :e :a) :r :a)
    (define (%check-lift eff-op) (eff:err->string eff-op)))

  (define-instance (eff:HasErrorMessage :e => %CheckLift (Result :e :a) :r :a)
    (define (%check-lift res) (eff:result-err->string res)))

  (declare assert-true (Boolean * String -> (eff:Effect :r String Unit)))
  (define (assert-true ok? msg)
    (eff:require ok? msg))

  (declare assert-eq (Eq :a => :a * :a * String -> (eff:Effect :r String Unit)))
  (define (assert-eq actual expected msg)
    (eff:require (== actual expected) msg))

  (declare assert-contains (String * String * String -> (eff:Effect :r String Unit)))
  (define (assert-contains haystack needle msg)
    (eff:require (eff:str-contains? haystack needle) msg))

  (declare assert-allowed (mer:AclDecision * String -> (eff:Effect :r String Unit)))
  (define (assert-allowed dec msg)
    (eff:require (mer:acl-allowed? dec) msg))

  (declare assert-denied (mer:AclDecision * String -> (eff:Effect :r String Unit)))
  (define (assert-denied dec msg)
    (eff:require (not (mer:acl-allowed? dec)) msg))

  (declare req-id ((mer:MerRequest :ctx) -> U64))
  (define (req-id req)            (mer:request-id req))
  (declare req-path ((mer:MerRequest :ctx) -> String))
  (define (req-path req)          (mer:request-path req))
  (declare req-body ((mer:MerRequest :ctx) -> eff:Octets))
  (define (req-body req)          (mer:req-body req))
  (declare req-body-string ((mer:MerRequest :ctx) -> (Result String String)))
  (define (req-body-string req)   (mer:request-body-string req))
  (declare req-context ((mer:MerRequest :ctx) -> :ctx))
  (define (req-context req)       (mer:request-context req))
  (declare req-locale ((mer:MerRequest :ctx) -> String))
  (define (req-locale req)        (mer:request-locale-name req))
  (declare req-csp-nonce ((mer:MerRequest :ctx) -> String))
  (define (req-csp-nonce req)     (mer:request-csp-nonce req))

  (declare %before-render-set! (eff:RawVal * String * String -> Unit))
  (define (%before-render-set! globals-bag key val)
    (progn (lisp (-> eff:RawVal) (globals-bag key val)
             (mer-internal:request-bag-put globals-bag key val))
           Unit))

  ;; Request-Bound Turso MVCC DB (Zero `db-cfg` Threading!) --------------------

  (declare dbsession (eff:HasSql :r => (mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError sql:SqlTx)))
  (define (dbsession req)
    "Lazily open and reify ONE Turso MVCC `SqlTx` from the router-bound `MerDbConfig`."
    (do
      (cfg <- (eff:eff-from-optional
               (fn () (mer:HttpInternalServerError
                       "dbsession: no MerDbConfig bound on router (configure :db-config or router-with-db-config)"))
               (mdb:request-db-config req)))
      (mdb:request-dbsession cfg req)))

  (declare %db-query ((eff:HasSql :r) (sql:ToSqlParams :params) (sql:RowDecoder :row) => (mer:MerRequest :ctx) * (sql:VerifiedQuery :params :row) * :params -> (eff:Effect :r mer:MerError (List :row))))
  (define (%db-query req query params)
    (do
      (tx <- (dbsession req))
      (eff:eff-map-error mdb:sql-error->mer-error (sql:exec-query tx query params))))

  (declare %db-query-one ((eff:HasSql :r) (sql:ToSqlParams :params) (sql:RowDecoder :row) => (mer:MerRequest :ctx) * (sql:VerifiedQuery :params :row) * :params -> (eff:Effect :r mer:MerError :row)))
  (define (%db-query-one req query params)
    (do
      (tx <- (dbsession req))
      (eff:eff-map-error mdb:sql-error->mer-error (sql:exec-query-one tx query params))))

  (declare %db-query-opt ((eff:HasSql :r) (sql:ToSqlParams :params) (sql:RowDecoder :row) => (mer:MerRequest :ctx) * (sql:VerifiedQuery :params :row) * :params -> (eff:Effect :r mer:MerError (Optional :row))))
  (define (%db-query-opt req query params)
    (do
      (tx <- (dbsession req))
      (eff:eff-map-error mdb:sql-error->mer-error (sql:exec-query-optional tx query params))))

  (declare %db-find-or-404 ((eff:HasSql :r) (sql:ToSqlParams :params) (sql:RowDecoder :row) => (mer:MerRequest :ctx) * (sql:VerifiedQuery :params :row) * :params * String -> (eff:Effect :r mer:MerError :row)))
  (define (%db-find-or-404 req query params not-found-msg)
    "Query a single optional row in `req`'s Turso MVCC transaction, failing with 404 Not Found if absent."
    (do
      (opt <- (%db-query-opt req query params))
      (eff:eff-from-optional (fn () (mer:HttpNotFound not-found-msg)) opt)))

  (declare %db-exec ((eff:HasSql :r) (sql:ToSqlParams :params) => (mer:MerRequest :ctx) * (sql:VerifiedQuery :params :row) * :params -> (eff:Effect :r mer:MerError sql:SqlExecResult)))
  (define (%db-exec req query params)
    (do
      (tx <- (dbsession req))
      (eff:eff-map-error mdb:sql-error->mer-error (sql:exec-statement tx query params))))

  (declare sql-error->cms-error (sql:SqlError -> cms:CmsError))
  (define (sql-error->cms-error err)
    "Map a typed Turso `SqlError` into `CmsError` for `CmsStoreCapability` implementations."
    (match err
      ((sql:SqlRowAbsent m)         (cms:CmsNotFound m))
      ((sql:SqlMvccConflict m)      (cms:CmsConflict m))
      ((sql:SqlInvalidArg m)        (cms:CmsInvalidArg m))
      ((sql:SqlInvalidConfig m)     (cms:CmsInvalidConfig m))
      ((sql:SqlMemoryUnderbudget m) (cms:CmsMemoryUnderbudget m))
      ((sql:SqlSubsystemDisabled m) (cms:CmsSubsystemDisabled m))
      (_                            (cms:CmsIoError (sql:sql-error-message err)))))

  (declare with-cms-tx
           (eff:HasSql :r => mdb:MerDbConfig * (sql:SqlTx -> (eff:Effect :r sql:SqlError :a))
            -> (eff:Effect :r cms:CmsError :a)))
  (define (with-cms-tx cfg body-fn)
    "Execute a Turso MVCC transaction from `cfg` mapping all `SqlError` failures into `CmsError`."
    (sql:with-tx-mapped (mdb:mer-db-pool cfg) (mdb:mer-db-tx-mode cfg) sql-error->cms-error
      (fn (tx) (eff:eff-map-error sql-error->cms-error (body-fn tx)))))

  ;; Request-Bound Encrypted Sessions & Flash (Zero `sess-fac` Threading!) -----

  (declare %session ((mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError mer:MerSession)))
  (define (%session req)
    "Reify the encrypted cookie `MerSession` from the router-bound session factory."
    (do
      (fac <- (eff:eff-from-optional
               (fn () (mer:HttpInternalServerError
                       "session: no MerEncryptedSessionFactory bound on router (configure :security :session)"))
               (mer:request-session-factory req)))
      (eff:eff-from-result (mer:request-session fac req))))

  (declare pop-flash (eff:HasIdentity :r => (mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError (Optional String))))
  (define (pop-flash req)
    "Pop the oldest encrypted flash message; `session.lisp` owns ONE idempotent `Set-Cookie` callback."
    (do
      (sess <- (%session req))
      (mer:session-pop-flash sess)))

  (declare flash! (eff:HasIdentity :r => (mer:MerRequest :ctx) * String -> (eff:Effect :r mer:MerError String)))
  (define (flash! req message)
    "Push an encrypted flash message; `session.lisp` owns ONE idempotent `Set-Cookie` callback."
    (do
      (sess <- (%session req))
      (mer:session-flash sess message)))

  (declare flash-redirect! (eff:HasIdentity :r => (mer:MerRequest :ctx) * String * String -> (eff:Effect :r mer:MerError mer:MerResponse)))
  (define (flash-redirect! req location msg)
    "Persist an encrypted session flash message and return HTTP 303 See Other redirect."
    (do
      (_ <- (eff:eff-catch-all (eff:eff-void (flash! req msg)) (fn (_) (eff:eff-unit))))
      (let resp = (mer:response-redirect 303 location))
      (eff:eff-succeed
       (if (eff:non-empty? msg)
           (mer:response-with-header resp "X-Mer-Flash" msg)
           resp))))

  ;; Request-Bound Live `identity_rs` & CSRF (Zero `policy` Threading!) --------

  (define (%req-policy req)
    (eff:eff-from-optional
     (fn () (mer:HttpInternalServerError
             "identity: no IdentitySecurityPolicy bound on router (configure :security-policy or router-with-identity-policy)"))
     (mer:request-security-policy req)))

  (declare identity-ctx (eff:HasIdentity :r => (mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError (Optional id:IdentityAuthContext))))
  (define (identity-ctx req)
    (do
      (pol <- (%req-policy req))
      (mer:policy-identity pol req)))

  (declare authenticated-userid (eff:HasIdentity :r => (mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError (Optional id:IdentityUserId))))
  (define (authenticated-userid req)
    (do
      (pol <- (%req-policy req))
      (mer:policy-authenticated-userid pol req)))

  (declare authenticated-username (eff:HasIdentity :r => (mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError (Optional String))))
  (define (authenticated-username req)
    "Return the live authenticated username (from `IdentityAuthContext`) if signed in, or `None`."
    (eff:eff-map
     (fn (ctx-opt)
       (match ctx-opt
         ((Some ctx) (Some (id:auth-ctx-username ctx)))
         ((None)     None)))
     (identity-ctx req)))

  (declare require-userid (eff:HasIdentity :r => (mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError id:IdentityUserId)))
  (define (require-userid req)
    "Return the live authenticated `IdentityUserId`, failing with 401 Unauthorized if anonymous."
    (do
      (uid-opt <- (authenticated-userid req))
      (eff:eff-from-optional (fn () (mer:HttpUnauthorized "Authentication required")) uid-opt)))

  (declare require-username (eff:HasIdentity :r => (mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError String)))
  (define (require-username req)
    "Return the live authenticated username, failing with 401 Unauthorized if anonymous."
    (do
      (u-opt <- (authenticated-username req))
      (eff:eff-from-optional (fn () (mer:HttpUnauthorized "unauthorized")) u-opt)))

  (declare effective-principals (eff:HasIdentity :r => (mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError (List mer:Principal))))
  (define (effective-principals req)
    "Pyramid `request.effective_principals`: live principals (`Everyone`, `Authenticated`, user, DB roles & role-claim permissions)."
    (do
      (pol <- (%req-policy req))
      (mer:policy-effective-principals pol req)))

  (declare require-stepup-password! (eff:HasIdentity :r => (mer:MerRequest :ctx) * String -> (eff:Effect :r mer:MerError Unit)))
  (define (require-stepup-password! req password)
    "Enforce `identity_rs` step-up password verification (`RecentSelfGrant`) for privileged mutations (401 on missing/invalid)."
    (if (eff:str-empty? password)
        (eff:eff-fail (mer:HttpUnauthorized "stepup_password_required"))
        (do
          (username <- (require-username req))
          (res <- (eff:eff-fold (id:identity-verify-password username password) Err Ok))
          (match res
            ((Ok _)  (eff:eff-unit))
            ((Err _) (eff:eff-fail (mer:HttpUnauthorized "stepup_invalid_credentials")))))))

  (declare csrf-token-for-headers
           (eff:HasIdentity :r => (mer:MerRequest :ctx) * (List srv:HeaderPair) * String * String -> (eff:Effect :r mer:MerError String)))
  (define (csrf-token-for-headers _req set-cookie-hdrs method uri)
    "Mint a method+URI-bound CSRF token for the newly-issued `Set-Cookie` headers returned by `remember!`."
    (let ((pair (mer:first-set-cookie-pair set-cookie-hdrs)))
      (if (eff:str-empty? pair)
          (eff:eff-succeed "")
          (eff:eff-catch-all
           (id:identity-mint-csrf pair method uri)
           (fn (_) (eff:eff-succeed ""))))))

  (declare authenticated? (eff:HasIdentity :r => (mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError Boolean)))
  (define (authenticated? req)
    (eff:eff-map eff:opt-some? (authenticated-userid req)))

  (declare req-has-permission ((eff:HasIdentity :r) (mer:ResourceNode :ctx) (mer:HasAcl :ctx) => (mer:MerRequest :ctx) * String -> (eff:Effect :r mer:MerError mer:AclDecision)))
  (define (req-has-permission req permission)
    (do
      (pol <- (%req-policy req))
      (mer:has-permission pol req (mer:request-context req) permission)))

  (declare csrf-token (eff:HasIdentity :r => (mer:MerRequest :ctx) * String * String -> (eff:Effect :r mer:MerError String)))
  (define (csrf-token req target-method target-uri)
    (mer:get-csrf-token req target-method target-uri))

  (declare maybe-csrf (eff:HasIdentity :r => (mer:MerRequest :ctx) * String * String -> (eff:Effect :r mer:MerError String)))
  (define (maybe-csrf req target-method target-uri)
    "Mint a method+URI-bound CSRF token when authenticated, or return `\"\"` when anonymous."
    (eff:eff-catch-all
     (csrf-token req target-method target-uri)
     (fn (err)
       (match err
         ((mer:HttpUnauthorized _) (eff:eff-succeed ""))
         (_                        (eff:eff-fail err))))))

  (define (%header-value-present? name val hdrs)
    (match hdrs
      ((Nil) False)
      ((Cons h rest)
       (or (and (== (str:downcase (srv:header-pair-name h)) (str:downcase name))
                (== (srv:header-pair-value h) val))
           (%header-value-present? name val rest)))))

  (define (%append-unique-headers resp hdrs)
    (match hdrs
      ((Nil) resp)
      ((Cons h rest)
       (let ((next (if (%header-value-present? (srv:header-pair-name h)
                                               (srv:header-pair-value h)
                                               (mer:response-headers resp))
                       resp
                       (mer:response-with-header resp
                                                 (srv:header-pair-name h)
                                                 (srv:header-pair-value h)))))
         (%append-unique-headers next rest)))))

  (declare remember! (eff:HasIdentity :r => (mer:MerRequest :ctx) * String * String -> (eff:Effect :r mer:MerError (List srv:HeaderPair))))
  (define (remember! req email password)
    "Verify credentials via `identity_rs`, register signed `Set-Cookie` headers on response, and return them."
    (do
      (pol <- (%req-policy req))
      (hdrs <- (mer:policy-remember pol req email password))
      (_ <- (eff:eff-sync (fn () (mer:add-response-callback req (fn (_r resp) (%append-unique-headers resp hdrs))))))
      (eff:eff-succeed hdrs)))

  (declare forget! (eff:HasIdentity :r => (mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError (List srv:HeaderPair))))
  (define (forget! req)
    "Revoke active DB session via `identity_rs`, register clearing `Set-Cookie` headers on response, and return them."
    (do
      (pol <- (%req-policy req))
      (hdrs <- (mer:policy-forget pol req))
      (_ <- (eff:eff-sync (fn () (mer:add-response-callback req (fn (_r resp) (%append-unique-headers resp hdrs))))))
      (eff:eff-succeed hdrs)))

  ;; Request-Bound OTel Spans & Metrics (Zero `eff-map-error` Ceremony!) -------

  (define (%html-err->mer err)
    (mer:status-code->mer-error (html:html-error->status err) (html:html-error-message err)))

  ;; Crisp Budget-Bound Responses (Zero Random Magic Byte Numbers in Handlers!)

  (declare %req-budget-ufix ((mer:MerRequest :ctx) * String * String -> (eff:Effect :r mer:MerError UFix)))
  (define (%req-budget-ufix req key label)
    (match (mer:request-reified-get req key)
      ((Some raw)
       (let ((n (lisp (-> UFix) (raw) raw)))
         (if (> n 0)
             (eff:eff-succeed n)
             (eff:eff-fail (mer:HttpInternalServerError (eff:cat label ": response budget must be > 0"))))))
      ((None)
       (eff:eff-fail (mer:HttpInternalServerError
                      (eff:cat label ": no response budget bound on router (compile via mer:compile-app-router)"))))))

  (declare html-ok (eff:HasHtml :r => (mer:MerRequest :ctx) * (html:HtmlSink -> (eff:Effect :r html:HtmlError Unit)) -> (eff:Effect :r mer:MerError mer:MerResponse)))
  (define (html-ok _req render-fn)
    "Render typed `def-html` node into HTTP 200 HTML backed by Rust's regional HTML sink."
    (mh:render-html-response 200 render-fn))

  (declare html-status (eff:HasHtml :r => (mer:MerRequest :ctx) * U16 * (html:HtmlSink -> (eff:Effect :r html:HtmlError Unit)) -> (eff:Effect :r mer:MerError mer:MerResponse)))
  (define (html-status _req status render-fn)
    "Render typed `def-html` node with explicit HTTP `status` backed by Rust's regional HTML sink."
    (mh:render-html-response status render-fn))

  (declare render-json ((eff:HasRuntime :r) (eff:JsonEncode :a) => (mer:MerRequest :ctx) * :a -> (eff:Effect :r mer:MerError mer:MerResponse)))
  (define (render-json req payload)
    "Serialize `payload` via Rust regional `JsonWriter` using `req`'s verified app budget."
    (do
      (max-bytes <- (%req-budget-ufix req "mer:cfg:max-json-bytes" "render-json"))
      (mer:response-json 200 max-bytes payload)))

  (declare stream-suspense-response
           (eff:HasHtml :r => (mer:MerRequest :ctx) * (html:SuspenseDocument :r)
            -> (eff:Effect :r mer:MerError mer:MerResponse)))
  (define (stream-suspense-response req doc)
    "Unified HTML5 DSD Suspense response from an immutable `(html:html-suspense ...)` document:
     streams chunked out-of-order slots on live HTTP requests (`req-id > 0`), and renders the
     complete DSD document directly in `TestApp` (`req-id == 0`)."
    (if (== (req-id req) 0)
        (do
          (body <- (eff:eff-map-error %html-err->mer (html:render-suspense-document doc)))
          (eff:eff-succeed
           (mer::%make-mer-response 200 "text/html; charset=utf-8" Nil
                                    (eff:octets-from-string body) srv:+response-flag-stream+)))
        (do
          (_ <- (eff:eff-map-error %html-err->mer (html:stream-http-suspense (req-id req) doc)))
          (eff:eff-succeed (mer:response-already-streamed)))))

  (declare %render-sse-patches-loop
           (eff:HasHtml :r => (List (Tuple String (html:HtmlSink -> (eff:Effect :r html:HtmlError Unit)))) * String
            -> (eff:Effect :r html:HtmlError String)))
  (define (%render-sse-patches-loop patches acc)
    (match patches
      ((Nil) (eff:eff-succeed acc))
      ((Cons (Tuple selector render-fn) rest)
       (do
         (chunk <- (html:with-html-sink
                     (fn (sink)
                       (do
                         (render-fn sink)
                         (html:datastar-patch-elements sink selector html:DatastarOuter)))))
         (%render-sse-patches-loop rest (eff:cat acc chunk))))))

  (declare render-datastar-sse
           ((eff:HasRuntime :r) (eff:HasHtml :r) (eff:JsonEncode :a)
            => (mer:MerRequest :ctx) * U64
               * (List (Tuple String (html:HtmlSink -> (eff:Effect :r html:HtmlError Unit))))
               * :a
            -> (eff:Effect :r mer:MerError mer:MerResponse)))
  (define (render-datastar-sse _req retry-ms patches signals)
    "Render a multi-event Datastar v1 SSE response (`retry:` + `datastar-patch-elements` + `datastar-patch-signals`)."
    (let ((sse-nl2 (lisp (-> String) () (cl:format cl:nil "~%~%"))))
      (do
        (patches-str <- (eff:eff-map-error %html-err->mer (%render-sse-patches-loop patches "")))
        (signals-str <- (eff:eff-map-error %html-err->mer (html:datastar-patch-signals signals)))
        (let body = (eff:cat "retry: " (eff:u64->string retry-ms) sse-nl2 patches-str signals-str))
        (eff:eff-succeed
         (mer:response-with-header
          (mer:response-with-header
           (mer::%make-mer-response 200 "text/event-stream; charset=utf-8" Nil
                                    (eff:octets-from-string body) srv:+response-flag-sse+)
           "cache-control" "no-cache")
          "x-accel-buffering" "no")))))

  (declare text-ok (String -> (eff:Effect :r mer:MerError mer:MerResponse)))
  (define (text-ok body)                        (eff:eff-succeed (mer:response-ok body)))
  (declare text-status (U16 * String -> (eff:Effect :r mer:MerError mer:MerResponse)))
  (define (text-status status body)             (eff:eff-succeed (mer:response-text status body)))

  (declare redirect-response (U16 * String -> (eff:Effect :r mer:MerError mer:MerResponse)))
  (define (redirect-response status location)   (eff:eff-succeed (mer:response-redirect status location)))

  (declare with-status (mer:MerResponse * U16 -> mer:MerResponse))
  (define (with-status resp status)             (mer:response-with-status resp status))
  (declare %with-header (mer:MerResponse * String * String -> mer:MerResponse))
  (define (%with-header resp name value)        (mer:response-with-header resp name value))
  (declare with-cookie (mer:MerResponse * String -> mer:MerResponse))
  (define (with-cookie resp set-cookie-header)  (mer:response-with-cookie resp set-cookie-header))

  (declare with-header-pairs (mer:MerResponse * (List srv:HeaderPair) -> mer:MerResponse))
  (define (with-header-pairs resp hdrs)
    (match hdrs
      ((Nil) resp)
      ((Cons h rest)
       (with-header-pairs (mer:response-with-header resp (srv:header-pair-name h) (srv:header-pair-value h))
                          rest)))))

;;; Keyword-Normalizing `#:mer/dsl` Macro (`with-header`) ---------------------

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defun %dsl-norm-header (k)
    (cl:if (cl:keywordp k) (cl:string-downcase (cl:symbol-name k)) k)))

(cl:defmacro with-header (resp-expr hdr-expr val-expr)
  `(%with-header ,resp-expr ,(%dsl-norm-header hdr-expr) ,val-expr))
