;;;; cl/mer/dsl.lisp
;;;;
;;;; Pyramid request-context ergonomics exported by `#:mer/dsl` built cleanly on
;;;; `cl/effect_ring`:
;;;; - Transparent `IntoMerError`, `LiftMer`, `IntoMerReturn`, `IntoHtmlPayload`, `IntoTextPayload`
;;;; - Request-bound Turso MVCC DB (`dbsession`, `db-query`, `db-query-one`, `db-query-opt`, `db-exec`, `with-cms-tx`)
;;;; - Request-bound encrypted sessions & flash (`pop-flash`, `flash!`, `flash-redirect!`)
;;;; - Request-bound live `identity_rs` & CSRF (`identity-ctx`, `authenticated-username`,
;;;;   `require-username`, `authenticated?`, `req-has-permission`, `maybe-csrf`, `remember!`, `forget!`)
;;;; - Request-pinned i18n (`effective-locale`, `locale-links`, `locale-href`, `t!`).

(cl:in-package #:mer/dsl)

(coalton-toplevel

  ;; Convenience Count Aliases -------------------------------------------------

  (declare count ((List :a) -> UFix))
  (define (count xs)     (eff:list-count xs))
  (declare count-i64 ((List :a) -> I64))
  (define (count-i64 xs) (eff:list-count-i64 xs))

  ;; Request-Pinned i18n & Locale Negotiation ----------------------------------

  (declare effective-locale ((mer:MerRequest :ctx) -> String))
  (define (effective-locale req)
    "Resolve the request's active BCP-47 locale via the router-bound `LocaleNegotiator` (or `:locale`)."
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

  (define (%html-err->mer err)
    (mer:status-code->mer-error (html:html-error->status err) (html:html-error-message err)))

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

  ;; Polymorphic `IntoMerError`, Transparent `LiftMer`, & `IntoMerReturn` -----

  (define-class (IntoMerError :e)
    (into-mer-error (:e -> mer:MerError)))

  (define-instance (IntoMerError mer:MerError)
    (define (into-mer-error e) e))

  (define-instance (IntoMerError ring:RingError)
    (define (into-mer-error e) (mer:ring-error->mer-error e)))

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

  (define-instance (IntoMerError eff:SchemaError)
    (define (into-mer-error e)
      (mer:HttpBadRequest (eff:schema-error-first-message e))))

  (define-instance (IntoMerError cms:CmsError)
    (define (into-mer-error e)
      (mer:status-code->mer-error (cms:cms-error->status e) (cms:cms-error-message e))))

  (define-instance (IntoMerError String)
    (define (into-mer-error s) (mer:HttpBadRequest s)))

  (declare lift-mer (IntoMerError :e => (eff:Effect :r :e :a) -> (eff:Effect :r mer:MerError :a)))
  (define (lift-mer eff-op)
    "Lift any subsystem `Effect :r :e :a` into `(Effect :r mer:MerError :a)` via `IntoMerError`."
    (eff:eff-map-error into-mer-error eff-op))

  (declare %mer-recent-logs (Void -> (eff:Effect mer:MerEnv eff:RuntimeError String)))
  (define (%mer-recent-logs) (otel:otel-read-recent-logs))

  (declare %mer-inflight-ops (Void -> (eff:Effect mer:MerEnv eff:RuntimeError String)))
  (define (%mer-inflight-ops) (otel:otel-inflight-ops))

  (declare %mer-inflight-fibers (Void -> (eff:Effect mer:MerEnv eff:RuntimeError (List eff:InFlightFiber))))
  (define (%mer-inflight-fibers) (eff:inflight-fibers))

  (define-class (IntoMerReturn :m :r)
    (into-mer-return (:m -> (eff:Effect :r mer:MerError (ring:RingResponse :r)))))

  (define-instance (IntoMerReturn (ring:RingResponse :r) :r)
    (define (into-mer-return resp) (eff:eff-succeed resp)))

  (define-instance (IntoMerError :e => IntoMerReturn (eff:Effect :r :e (ring:RingResponse :r)) :r)
    (define (into-mer-return eff-op) (eff:eff-map-error into-mer-error eff-op)))

  (define-instance (IntoMerError :e => IntoMerReturn (Result :e (ring:RingResponse :r)) :r)
    (define (into-mer-return res)
      (match res
        ((Ok v)  (eff:eff-succeed v))
        ((Err e) (eff:eff-fail (into-mer-error e))))))

  ;; Immutable Request Params --------------------------------------------------

  (declare req-body-params ((mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError eff:Params)))
  (define (req-body-params req) (mer:request-body-params req))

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
                       "dbsession: no MerDbConfig bound on router (configure :db or :db-config)"))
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
    "Map a typed Turso `SqlError` into `CmsError` for `CmsStoreHandlers` implementations."
    (match err
      ((sql:SqlRowAbsent m)         (cms:CmsNotFound m))
      ((sql:SqlMvccConflict m)      (cms:CmsConflict m))
      ((sql:SqlInvalidArg m)        (cms:CmsInvalidArg m))
      ((sql:SqlInvalidConfig m)     (cms:CmsInvalidConfig m))
      ((sql:SqlMemoryUnderbudget m) (cms:CmsMemoryUnderbudget m))
      ((sql:SqlSubsystemDisabled m) (cms:CmsSubsystemDisabled m))
      (_                            (cms:CmsIoError (sql:sql-error-message err)))))

  (declare with-cms-tx
           ((sql:SqlTx -> (eff:Effect mer:MerEnv sql:SqlError :a))
            -> (eff:Effect mer:MerEnv cms:CmsError :a)))
  (define (with-cms-tx body-fn)
    "Execute a Turso MVCC `BEGIN CONCURRENT` transaction against the active `MerEnv` pool,
     mapping all `SqlError` failures into `CmsError` for `cms:store-handlers`."
    (do
      (env <- (eff:eff-ask))
      (match (mer:mer-env-sql-pool env)
        ((None) (eff:eff-fail (cms:CmsSubsystemDisabled "database pool unavailable")))
        ((Some pool)
         (sql:with-tx-mapped pool sql:TxConcurrent sql-error->cms-error
           (fn (tx) (eff:eff-map-error sql-error->cms-error (body-fn tx))))))))

  ;; Request-Bound Encrypted Sessions & Flash ----------------------------------

  (declare %session ((mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError mer:MerSession)))
  (define (%session req)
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

  (declare flash-redirect! (eff:HasIdentity :r => (mer:MerRequest :ctx) * String * String -> (eff:Effect :r mer:MerError (ring:RingResponse :r))))
  (define (flash-redirect! req location msg)
    "Persist an encrypted session flash message and return HTTP 303 See Other `ring:RingResponse`."
    (do
      (_ <- (eff:eff-catch-all (eff:eff-void (flash! req msg)) (fn (_) (eff:eff-unit))))
      (let resp = (ring:redirect location))
      (eff:eff-succeed
       (if (eff:non-empty? msg)
           (ring:header resp "x-mer-flash" msg)
           resp))))

  ;; Request-Bound Live `identity_rs` & CSRF -----------------------------------

  (define (%req-policy req)
    (eff:eff-from-optional
     (fn () (mer:HttpInternalServerError
             "identity: no IdentitySecurityPolicy bound on router (configure :security :policy)"))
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
    (eff:eff-map
     (fn (ctx-opt)
       (match ctx-opt
         ((Some ctx) (Some (id:auth-ctx-username ctx)))
         ((None)     None)))
     (identity-ctx req)))

  (declare require-userid (eff:HasIdentity :r => (mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError id:IdentityUserId)))
  (define (require-userid req)
    (do
      (uid-opt <- (authenticated-userid req))
      (eff:eff-from-optional (fn () (mer:HttpUnauthorized "Authentication required")) uid-opt)))

  (declare require-username (eff:HasIdentity :r => (mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError String)))
  (define (require-username req)
    (do
      (u-opt <- (authenticated-username req))
      (eff:eff-from-optional (fn () (mer:HttpUnauthorized "unauthorized")) u-opt)))

  (declare effective-principals (eff:HasIdentity :r => (mer:MerRequest :ctx) -> (eff:Effect :r mer:MerError (List mer:Principal))))
  (define (effective-principals req)
    (do
      (pol <- (%req-policy req))
      (mer:policy-effective-principals pol req)))

  (declare require-stepup-password! (eff:HasIdentity :r => (mer:MerRequest :ctx) * String -> (eff:Effect :r mer:MerError Unit)))
  (define (require-stepup-password! req password)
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
                                               (ring:response-headers resp))
                       resp
                       (ring:response-with-header resp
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
      (eff:eff-succeed hdrs))))
