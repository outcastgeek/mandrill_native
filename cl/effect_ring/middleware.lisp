;;;; cl/effect_ring/middleware.lisp
;;;;
;;;; Complete Ring Spec 1.5.1 + Fast-Twitch middleware catalog backed 100% by
;;;; hardened Rust `crates/effect*` (`effect_server`, `effect_server_web`,
;;;; `effect_server_identity` / `identity_rs`, `effect_otel`, `effect`):
;;;; - Combinators: `compose-middleware`, `wrap-request`, `wrap-response`, `wrap-request-response`
;;;; - Params & Codecs: `wrap-params`, `wrap-keyword-params`, `wrap-json-body`, `wrap-json-response`
;;;; - Cookies/Session/Flash/CSRF/Identity: `wrap-cookies`, `wrap-session`, `wrap-flash`,
;;;;   `wrap-anti-forgery`, `wrap-identity`
;;;; - Web/Static/Caching/Observability/Timeout: `wrap-security-headers`, `wrap-static`,
;;;;   `wrap-not-modified`, `wrap-head`, `wrap-locale`, `wrap-otel`, `wrap-metrics`, `wrap-timeout`

(cl:in-package #:effect-ring)

;;; 1. Request-Scoped Encrypted Session (`RingSession` backed by `identity_rs`)

(eff:def-record %RingSessionState (:prefix %rss)
  (:cookie      :string)
  (:changed     :bool)
  (:invalidated :bool)
  (:set-cookie  (:opt :string)))

(eff:def-record RingSession (:prefix %rs)
  (:state            (eff:Ref %RingSessionState))
  (:max-msg-bytes    :ufix)
  (:max-cookie-bytes :ufix))

(def-ring-key +key-session+ :session RingSession)

(eff:def-record RingSessionFactory (:prefix %rsf)
  (:inner id:EncryptedCookieSessionFactory))

(eff:def-record RingCsrfConfig (:prefix ring-csrf :make %make-ring-csrf-config)
  (:header-name  :string)
  (:form-field   :string)
  (:check-origin :bool))

(eff:def-record RingSecurityConfig (:prefix ring-sec :make %make-ring-security-config)
  (:x-frame-options        :string)
  (:x-content-type-options :string)
  (:referrer-policy        :string)
  (:hsts-header            (:opt :string))
  (:csp-header             (:opt :string))
  (:cors-origin            (:opt :string)))

(eff:def-record RingStaticConfig (:prefix ring-static :make %make-ring-static-config)
  (:prefix        :string)
  (:dir           :string)
  (:cache-max-age :u32)
  (:immutable     :bool))

(cl:defmacro csrf-config (cl:&rest opts)
  "Data-driven `RingCsrfConfig` builder:
     (ring:csrf-config :header \"x-csrf-token\" :field \"_csrf_token\" :check-origin True)"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "ring:csrf-config requires an even keyword plist, got ~S" opts))
  (cl:let ((hdr "x-csrf-token") (fld "_csrf_token") (chk 'coalton:True))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:header       (cl:setf hdr v))
        (:field        (cl:setf fld v))
        (:check-origin (cl:setf chk (cl:if (rt:opt-true-p v) 'coalton:True 'coalton:False)))
        (cl:otherwise  (cl:error "Unknown ring:csrf-config key ~S" k))))
    `(%make-ring-csrf-config ,hdr ,fld ,chk)))

(cl:defmacro security-headers-config (cl:&rest opts)
  "Data-driven `RingSecurityConfig` builder:
     (ring:security-headers-config :frame-options \"DENY\" :content-type-options \"nosniff\"
                                   :referrer-policy \"strict-origin-when-cross-origin\"
                                   :hsts \"max-age=31536000; includeSubDomains\")"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "ring:security-headers-config requires an even keyword plist, got ~S" opts))
  (cl:let ((xfo "DENY")
           (xcto "nosniff")
           (refp "strict-origin-when-cross-origin")
           (hsts 'coalton-prelude:None)
           (csp  'coalton-prelude:None)
           (cors 'coalton-prelude:None))
    (cl:labels ((opt-s (v)
                  (cl:cond
                    ((cl:or (cl:null v) (cl:eq v 'coalton-prelude:None)) 'coalton-prelude:None)
                    ((cl:and (cl:consp v) (cl:eq (cl:first v) 'coalton-prelude:Some)) v)
                    (cl:t `(coalton-prelude:Some ,v)))))
      (cl:loop :for (k v) :on opts :by #'cl:cddr :do
        (cl:case k
          (:frame-options        (cl:setf xfo v))
          (:content-type-options (cl:setf xcto v))
          (:referrer-policy      (cl:setf refp v))
          (:hsts                 (cl:setf hsts (opt-s v)))
          (:csp                  (cl:setf csp  (opt-s v)))
          (:cors-origin          (cl:setf cors (opt-s v)))
          (cl:otherwise (cl:error "Unknown ring:security-headers-config key ~S" k)))))
    `(%make-ring-security-config ,xfo ,xcto ,refp ,hsts ,csp ,cors)))

(cl:defmacro static-config (cl:&rest opts)
  "Data-driven `RingStaticConfig` builder (zero magic defaults — requires `:prefix`, `:dir`, `:max-age`, `:immutable`):
     (ring:static-config :prefix \"/static\" :dir dir :max-age 3600 :immutable False)"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "ring:static-config requires an even keyword plist, got ~S" opts))
  (cl:let ((pfx cl:nil) (has-pfx cl:nil)
           (dir cl:nil) (has-dir cl:nil)
           (age cl:nil) (has-age cl:nil)
           (imm cl:nil) (has-imm cl:nil))
    (cl:loop :for (k v) :on opts :by #'cl:cddr :do
      (cl:case k
        (:prefix    (cl:setf pfx v has-pfx cl:t))
        (:dir       (cl:setf dir v has-dir cl:t))
        (:max-age   (cl:setf age v has-age cl:t))
        (:immutable (cl:setf imm (cl:if (rt:opt-true-p v) 'coalton:True 'coalton:False) has-imm cl:t))
        (cl:otherwise (cl:error "Unknown ring:static-config key ~S" k))))
    (cl:unless has-pfx (cl:error "ring:static-config requires :prefix"))
    (cl:unless has-dir (cl:error "ring:static-config requires :dir"))
    (cl:unless has-age (cl:error "ring:static-config requires explicit :max-age (zero magic defaults)"))
    (cl:unless has-imm (cl:error "ring:static-config requires explicit :immutable"))
    `(%make-ring-static-config ,pfx ,dir ,age ,imm)))

(coalton-toplevel

  ;; 2. Core Middleware Combinators -------------------------------------------

  (declare compose-middleware
           ((List ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
                   -> (RingRequest -> (eff:Effect :r :e (RingResponse :r)))))
            -> ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r :e (RingResponse :r))))))
  (define (compose-middleware mws)
    "Compose a list of Ring middleware outermost-first: `(compose-middleware (make-list mw1 mw2))` runs `mw1` outside `mw2`."
    (match mws
      ((Nil) (fn (handler) handler))
      ((Cons mw rest)
       (fn (handler)
         (mw ((compose-middleware rest) handler))))))

  (declare wrap-request
           ((RingRequest -> (eff:Effect :r :e RingRequest))
            -> ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r :e (RingResponse :r))))))
  (define (wrap-request req-fn)
    "Build a Ring middleware transforming the inbound `RingRequest` before calling `next`."
    (fn (next)
      (fn (req)
        (do
          (next-req <- (req-fn req))
          (next next-req)))))

  (declare wrap-response
           ((RingRequest * (RingResponse :r) -> (eff:Effect :r :e (RingResponse :r)))
            -> ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r :e (RingResponse :r))))))
  (define (wrap-response resp-fn)
    "Build a Ring middleware transforming the outbound `RingResponse` after calling `next`."
    (fn (next)
      (fn (req)
        (do
          (resp <- (next req))
          (resp-fn req resp)))))

  (declare wrap-request-response
           ((RingRequest -> (eff:Effect :r :e RingRequest))
            * (RingRequest * (RingResponse :r) -> (eff:Effect :r :e (RingResponse :r)))
            -> ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r :e (RingResponse :r))))))
  (define (wrap-request-response req-fn resp-fn)
    "Build a Ring middleware transforming both inbound `RingRequest` and outbound `RingResponse`."
    (fn (next)
      (fn (req)
        (do
          (next-req <- (req-fn req))
          (resp <- (next next-req))
          (resp-fn next-req resp)))))

  ;; 3. Params & JSON Body/Response Middleware --------------------------------

  (declare wrap-params
           ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
            -> (RingRequest -> (eff:Effect :r :e (RingResponse :r)))))
  (define (wrap-params next)
    "Parse URL query string and `application/x-www-form-urlencoded` body strictly via Rust
     (`srv:server-query-param` / `srv:server-form-param`) into `:query-params`, `:form-params`,
     and merged `:params`."
    (fn (req)
      (let* ((qp     (%parse-query-to-params (req-query-string req)))
             (ct     (%ring-ct-lower req))
             (fp     (if (%ring-form-ct? ct) (%parse-form-to-params ct (req-body req)) (eff:params-empty)))
             (merged (eff:params-merge (eff:params-merge (req-params req) qp) fp))
             (r1     (req-with-params (req-with-form-params (req-with-query-params req qp) fp) merged)))
        (next r1))))

  (declare wrap-keyword-params
           ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
            -> (RingRequest -> (eff:Effect :r :e (RingResponse :r)))))
  (define (wrap-keyword-params next)
    "Ring/Fast-Twitch compatibility middleware: `eff:Params` + `ring:get` natively resolves keywords."
    next)

  (declare wrap-json-body
           ((RingRequest -> (eff:Effect :r RingError (RingResponse :r)))
            -> (RingRequest -> (eff:Effect :r RingError (RingResponse :r)))))
  (define (wrap-json-body next)
    "Parse `application/json` request bodies via Rust TLV parser (`eff:json-parse-value 128`),
     attaching `:json-body` (`eff:JsonValue`), `:body-params` (`eff:Params`), and merging into `:params`."
    (fn (req)
      (if (not (%ring-json-ct? (%ring-ct-lower req)))
          (next req)
          (match (req-body-string req)
            ((Err _) (eff:eff-fail (RingBadRequest "invalid_utf8")))
            ((Ok raw)
             (let ((trimmed (eff:str-trim raw)))
               (if (eff:str-empty? trimmed)
                   (next req)
                   (match (eff:json-parse-value 128 trimmed)
                     ((Err _) (eff:eff-fail (RingBadRequest "invalid_json")))
                     ((Ok jv)
                      (let ((r1 (req-ext-assoc +key-json-body+ jv req)))
                        (match (eff:params-from-json jv)
                          ((Ok bp)
                           (let ((merged (eff:params-merge (req-params r1) bp)))
                             (next (req-with-params (req-with-body-params r1 bp) merged))))
                          ((Err _) (next r1)))))))))))))

  (declare %json-error-body (RingError -> (RingBody :r)))
  (define (%json-error-body err)
    (let ((code (ring-error-status err)))
      (BodyJson
       (fn (w)
         (do
           (eff:json-writer-begin-object w)
           (eff:json-writer-field-str w "error" (ring-error-message err))
           (eff:json-writer-field-i64 w "status" (lisp (-> I64) (code) code))
           (eff:json-writer-end-object w))))))

  (declare wrap-json-response
           ((RingRequest -> (eff:Effect :r RingError (RingResponse :r)))
            -> (RingRequest -> (eff:Effect :r RingError (RingResponse :r)))))
  (define (wrap-json-response next)
    "Ensure `BodyJson` responses carry `application/json; charset=utf-8` and render caught
     `RingError` failures as structured JSON strictly via Rust `JsonWriter`."
    (fn (req)
      (eff:eff-catch-all
       (next req)
       (fn (err)
         (match err
           ((RingRedirect code loc)
            (eff:eff-succeed
             (%build-ring-response code (singleton (srv:make-header-pair "location" loc))
                                   BodyEmpty None Nil)))
           (_
            (eff:eff-succeed
             (%build-ring-response (ring-error-status err) Nil (%json-error-body err) None Nil))))))))

  ;; 4. Cookies, Encrypted Sessions, Flash, Antiforgery, & Identity -----------

  (declare %extract-cookie-names (String -> (List String)))
  (define (%extract-cookie-names raw)
    (lisp (-> (List String)) (raw)
      (cl:let ((names cl:nil)
               (pos 0)
               (len (cl:length raw)))
        (cl:loop :while (cl:< pos len) :do
          (cl:let* ((semi (cl:or (cl:position #\; raw :start pos) len))
                    (seg  (cl:string-trim '(#\Space #\Tab) (cl:subseq raw pos semi)))
                    (eqp  (cl:position #\= seg)))
            (cl:when (cl:and eqp (cl:plusp eqp))
              (cl:let ((nm (cl:string-trim '(#\Space #\Tab) (cl:subseq seg 0 eqp))))
                (cl:when (cl:plusp (cl:length nm))
                  (cl:pushnew nm names :test #'cl:string=))))
            (cl:setf pos (cl:1+ semi))))
        (cl:let ((acc (coalton:coalton coalton:Nil)))
          (cl:dolist (n names acc)
            (cl:setf acc (coalton:call-coalton-function coalton:Cons n acc)))))))

  (declare %parse-cookies-header (String -> eff:Params))
  (define (%parse-cookies-header raw)
    (if (eff:str-empty? raw)
        (eff:params-empty)
        (eff:params-from-pairs
         (%ring-collect-pairs (%extract-cookie-names raw)
                              (fn (k) (srv:server-cookie-get raw k))
                              Nil))))

  (declare wrap-cookies
           ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
            -> (RingRequest -> (eff:Effect :r :e (RingResponse :r)))))
  (define (wrap-cookies next)
    "Parse `Cookie` request header via Rust `srv:server-cookie-get` into `:cookies` on `RingRequest`."
    (fn (req)
      (let ((parsed (match (req-header req "cookie")
                      ((None) (eff:params-empty))
                      ((Some raw) (%parse-cookies-header raw)))))
        (next (req-with-cookies req parsed)))))

  (declare make-ring-session (String * UFix * UFix -> (Result RingError RingSession)))
  (define (make-ring-session raw-cookie max-msg-bytes max-cookie-bytes)
    (cond
      ((== max-msg-bytes 0)
       (Err (RingInternalServerError "make-ring-session: max-msg-bytes must be >= 1")))
      ((== max-cookie-bytes 0)
       (Err (RingInternalServerError "make-ring-session: max-cookie-bytes must be >= 1")))
      (True
       (match (eff:run-effect-sync
               (the (eff:Effect Unit Unit (eff:Ref %RingSessionState))
                    (eff:ref-make (%RingSessionState raw-cookie False False None)))
               Unit)
         ((eff:Succeeded state-ref)
          (Ok (RingSession state-ref max-msg-bytes max-cookie-bytes)))
         (_
          (Err (RingInternalServerError "make-ring-session: failed to initialize session state")))))))

  (declare %read-ring-session-state (RingSession -> %RingSessionState))
  (define (%read-ring-session-state sess)
    (match (eff:run-effect-sync
            (the (eff:Effect Unit Unit %RingSessionState) (eff:ref-get (%rs-state sess)))
            Unit)
      ((eff:Succeeded st) st)
      (_ (%RingSessionState "" False False None))))

  (declare ring-session-cookie (RingSession -> String))
  (define (ring-session-cookie sess) (%rss-cookie (%read-ring-session-state sess)))

  (declare ring-session-changed? (RingSession -> Boolean))
  (define (ring-session-changed? sess) (%rss-changed (%read-ring-session-state sess)))

  (declare ring-session-invalidated? (RingSession -> Boolean))
  (define (ring-session-invalidated? sess) (%rss-invalidated (%read-ring-session-state sess)))

  (declare ring-session-set-cookie (RingSession -> (Optional String)))
  (define (ring-session-set-cookie sess) (%rss-set-cookie (%read-ring-session-state sess)))

  (declare %ring-session-commit! (RingSession * String * Boolean -> (eff:Effect :r :e Unit)))
  (define (%ring-session-commit! sess new-cookie invalidated?)
    (eff:ref-set (%rs-state sess)
                 (%RingSessionState (if invalidated? "" new-cookie)
                                    True
                                    invalidated?
                                    (Some new-cookie))))

  (declare ring-session-flash (eff:HasIdentity :r => RingSession * String -> (eff:Effect :r RingError String)))
  (define (ring-session-flash sess msg)
    (do
      (st <- (eff:ref-get (%rs-state sess)))
      (res <- (eff:eff-map-error into-ring-error
                                 (id:identity-session-flash (%rss-cookie st) (id:FlashPush msg))))
      (match res
        ((id:FlashPushed set-cookie)
         (do
           (_ <- (%ring-session-commit! sess set-cookie False))
           (eff:eff-succeed set-cookie)))
        (_ (eff:eff-fail (RingInternalServerError "ring-session-flash: unexpected flash result"))))))

  (declare ring-session-pop-flash (eff:HasIdentity :r => RingSession -> (eff:Effect :r RingError (Optional String))))
  (define (ring-session-pop-flash sess)
    (do
      (st <- (eff:ref-get (%rs-state sess)))
      (let raw = (%rss-cookie st))
      (if (or (%rss-invalidated st) (eff:str-empty? raw))
          (eff:eff-succeed None)
          (eff:eff-catch-all
           (do
             (res <- (eff:eff-map-error into-ring-error
                                        (id:identity-session-flash raw id:FlashPop)))
             (match res
               ((id:FlashPopped msg-opt set-cookie)
                (do
                  (_ <- (%ring-session-commit! sess set-cookie False))
                  (eff:eff-succeed msg-opt)))
               (_ (eff:eff-fail (RingInternalServerError "ring-session-pop-flash: unexpected result")))))
           (fn (err)
             (match err
               ((RingUnauthorized _) (eff:eff-succeed None))
               (_                    (eff:eff-fail err))))))))

  (declare ring-session-peek-flash (eff:HasIdentity :r => RingSession -> (eff:Effect :r RingError (Optional String))))
  (define (ring-session-peek-flash sess)
    (do
      (st <- (eff:ref-get (%rs-state sess)))
      (let raw = (%rss-cookie st))
      (if (or (%rss-invalidated st) (eff:str-empty? raw))
          (eff:eff-succeed None)
          (eff:eff-map id:flash-result-message
                       (eff:eff-map-error into-ring-error
                                          (id:identity-session-flash raw id:FlashPeek))))))

  (declare ring-session-invalidate (eff:HasIdentity :r => RingSession -> (eff:Effect :r RingError String)))
  (define (ring-session-invalidate sess)
    (do
      (st <- (eff:ref-get (%rs-state sess)))
      (clear-cookie <- (eff:eff-map-error into-ring-error (id:identity-logout (%rss-cookie st))))
      (_ <- (%ring-session-commit! sess clear-cookie True))
      (eff:eff-succeed clear-cookie)))

  (declare session-factory-from-budget (eff:RawVal -> (Result RingError RingSessionFactory)))
  (define (session-factory-from-budget budget-plist)
    "Derive `RingSessionFactory` message & cookie byte caps mathematically from `verified-budget`."
    (let ((msg-cap    (lisp (-> UFix) (budget-plist)
                        (effect-budget:budget-identity-cap-bytes budget-plist :divisor 2)))
          (cookie-cap (lisp (-> UFix) (budget-plist)
                        (effect-budget:budget-identity-cap-bytes budget-plist))))
      (match (id:encrypted-cookie-session-factory msg-cap cookie-cap)
        ((Err e)    (Err (into-ring-error e)))
        ((Ok inner) (Ok (RingSessionFactory inner))))))

  (declare wrap-session
           (RingSessionFactory
            -> ((RingRequest -> (eff:Effect :r RingError (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r RingError (RingResponse :r))))))
  (define (wrap-session factory)
    "Open a request-scoped `identity_rs` Encrypt-then-MAC `RingSession` under `:session`
     and commit any changed/invalidated `Set-Cookie` header onto the outbound `RingResponse`."
    (let ((inner (%rsf-inner factory)))
      (fn (next)
        (fn (req)
          (let ((raw-cookie (eff:opt-or "" (req-header req "cookie"))))
            (do
              (sess <- (eff:eff-from-result
                        (make-ring-session raw-cookie
                                           (id:factory-max-message-bytes inner)
                                           (id:factory-max-cookie-bytes inner))))
              (resp <- (next (req-ext-assoc +key-session+ sess req)))
              (if (or (ring-session-changed? sess) (ring-session-invalidated? sess))
                  (match (ring-session-set-cookie sess)
                    ((Some hdr) (eff:eff-succeed (response-with-cookie resp hdr)))
                    ((None)     (eff:eff-succeed resp)))
                  (eff:eff-succeed resp))))))))

  (declare wrap-flash
           (eff:HasIdentity :r
            => ((RingRequest -> (eff:Effect :r RingError (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r RingError (RingResponse :r))))))
  (define (wrap-flash next)
    "Pop incoming encrypted flash message onto `(get req :flash)` and persist any outgoing
     `(:flash resp)` via `identity_rs` `FlashPush` (requires `wrap-session` outside)."
    (fn (req)
      (match (req-ext-get +key-session+ req)
        ((None) (next req))
        ((Some sess)
         (do
           (in-flash <- (ring-session-pop-flash sess))
           (let next-req = (match in-flash
                             ((Some msg) (req-ext-assoc +key-flash+ msg req))
                             ((None)     req)))
           (resp <- (next next-req))
           (match (response-flash resp)
             ((Some out-msg)
              (do
                (_ <- (ring-session-flash sess out-msg))
                (eff:eff-succeed (response-with-flash resp None))))
             ((None) (eff:eff-succeed resp))))))))

  (declare %unsafe-http-method? (srv:ServerMethod -> Boolean))
  (define (%unsafe-http-method? m)
    (not (or (== m srv:MethodGet) (== m srv:MethodHead) (== m srv:MethodOptions))))

  (declare %ring-auth-credential (RingRequest -> (Optional String)))
  (define (%ring-auth-credential req)
    (match (req-header req "cookie")
      ((Some c) (if (eff:str-empty? c) (req-header req "authorization") (Some c)))
      ((None)   (req-header req "authorization"))))

  (declare %ring-authenticate-live
           (eff:HasIdentity :r => RingRequest -> (eff:Effect :r RingError id:IdentityAuthContext)))
  (define (%ring-authenticate-live req)
    "Resolve live `IdentityAuthContext` from `:identity` extension or non-blocking `identity_rs` cookie check."
    (match (req-ext-get +key-identity+ req)
      ((Some ctx)
       (if (id:auth-ctx-authenticated? ctx)
           (eff:eff-succeed ctx)
           (eff:eff-fail (RingUnauthorized "Session is not authenticated"))))
      ((None)
       (match (%ring-auth-credential req)
         ((None) (eff:eff-fail (RingUnauthorized "Authentication required")))
         ((Some cred)
          (if (eff:str-empty? cred)
              (eff:eff-fail (RingUnauthorized "Authentication required"))
              (eff:eff-map-error
               into-ring-error
               (id:identity-authenticate-request
                cred
                (srv:server-method->string (req-method req))
                (req-uri req)))))))))

  ;; Handler-Body Auth / RBAC / CSRF Helpers (work on BOTH `RingRequest` & `MerRequest :ctx`!)

  (declare require-authenticated
           ((eff:HasIdentity :r) (HasRingRequest :req)
            => :req -> (eff:Effect :r RingError id:IdentityAuthContext)))
  (define (require-authenticated req-like)
    "Enforce an active `identity_rs` authenticated session (`401` if anonymous/expired)."
    (%ring-authenticate-live (as-ring-request req-like)))

  (declare require-permission
           ((eff:HasIdentity :r) (HasRingRequest :req)
            => :req * String -> (eff:Effect :r RingError id:IdentityAuthContext)))
  (define (require-permission req-like permission)
    "Enforce live DB `effect_identity_role_claims` + TOCTOU `policy_revision` permission check
     (`401` unauthenticated, `403` forbidden, `409` TOCTOU conflict)."
    (let ((req (as-ring-request req-like)))
      (do
        (_ <- (eff:require-non-empty permission (RingBadRequest "require-permission: permission must not be empty")))
        (ctx <- (%ring-authenticate-live req))
        (db-res <- (id:identity-authorize-live-permission
                    (id:auth-ctx-user-id ctx)
                    permission
                    (id:auth-ctx-policy-revision ctx)))
        (match db-res
          ((Ok _)       (eff:eff-succeed ctx))
          ((Err id-err) (eff:eff-fail (into-ring-error id-err)))))))

  (declare require-role
           ((eff:HasIdentity :r) (HasRingRequest :req)
            => :req * String -> (eff:Effect :r RingError id:IdentityAuthContext)))
  (define (require-role req-like role)
    "Enforce live DB `identity_rs` role membership + TOCTOU `policy_revision` check
     (`401` unauthenticated, `403` forbidden, `409` TOCTOU conflict)."
    (let ((req (as-ring-request req-like)))
      (do
        (_ <- (eff:require-non-empty role (RingBadRequest "require-role: role must not be empty")))
        (ctx <- (%ring-authenticate-live req))
        (cred <- (eff:eff-from-optional (fn () (RingUnauthorized "Authentication required"))
                                        (%ring-auth-credential req)))
        (eff:eff-map-error
         into-ring-error
         (id:policy-evaluate
          (id:RoleClaimAuthorizationPolicy (singleton (id:RequireRole role)))
          cred
          (id:auth-ctx-policy-revision ctx))))))

  (declare require-policy
           ((eff:HasIdentity :r) (HasRingRequest :req)
            => :req * id:RoleClaimAuthorizationPolicy -> (eff:Effect :r RingError id:IdentityAuthContext)))
  (define (require-policy req-like policy)
    "Evaluate a live DB `identity_rs` `RoleClaimAuthorizationPolicy` (authenticated, recent-auth,
     roles, permissions, scopes, TOCTOU `policy_revision`) against `req-like`."
    (let ((req (as-ring-request req-like)))
      (do
        (ctx <- (%ring-authenticate-live req))
        (cred <- (eff:eff-from-optional (fn () (RingUnauthorized "Authentication required"))
                                        (%ring-auth-credential req)))
        (eff:eff-map-error
         into-ring-error
         (id:policy-evaluate policy cred (id:auth-ctx-policy-revision ctx))))))

  (declare require-csrf
           ((eff:HasIdentity :r) (HasRingRequest :req)
            => RingCsrfConfig * :req -> (eff:Effect :r RingError id:ProtectedRequestGrant)))
  (define (require-csrf cfg req-like)
    "Enforce RFC 3986 same-origin (`srv:server-check-same-origin`) and method+URI-bound
     `identity_rs` `ProtectedRequestGrant` (`id:identity-verify-csrf`), returning the sealed grant."
    (let* ((req        (as-ring-request req-like))
           (host       (eff:opt-or "" (req-header req "host")))
           (origin-opt (match (req-header req "origin")
                         ((Some o) (Some o))
                         ((None)   (req-header req "referer"))))
           (origin-ok  (if (ring-csrf-check-origin cfg)
                           (match origin-opt
                             ((None) True)
                             ((Some o) (srv:server-check-same-origin host o)))
                           True))
           (cookie     (eff:opt-or "" (%ring-auth-credential req)))
           (method-str (srv:server-method->string (req-method req)))
           (uri        (req-uri req))
           (tok-opt    (match (req-header req (ring-csrf-header-name cfg))
                         ((Some t) (Some t))
                         ((None)
                          (match (eff:params-get (ring-csrf-form-field cfg) (req-params req))
                            ((Some t) (Some t))
                            ((None)
                             (srv:server-form-param (%ring-ct-lower req) (req-body req) (ring-csrf-form-field cfg))))))))
      (do
        (_ <- (eff:require origin-ok (RingForbidden "CSRF same-origin check failed")))
        (token <- (eff:eff-from-optional (fn () (RingForbidden "Missing CSRF token")) tok-opt))
        (eff:eff-map-error into-ring-error
                           (id:identity-verify-csrf cookie method-str uri token)))))

  ;; Composable Ring Auth / RBAC / CSRF Middleware ----------------------------

  (declare wrap-authenticated
           (eff:HasIdentity :r
            => ((RingRequest -> (eff:Effect :r RingError (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r RingError (RingResponse :r))))))
  (define (wrap-authenticated next)
    "Ring middleware requiring a live authenticated `identity_rs` session (`401` if anonymous)
     and attaching `:identity` onto the downstream `RingRequest`."
    (fn (req)
      (do
        (ctx <- (require-authenticated req))
        (next (req-ext-assoc +key-identity+ ctx req)))))

  (declare wrap-permission
           (eff:HasIdentity :r
            => String
            -> ((RingRequest -> (eff:Effect :r RingError (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r RingError (RingResponse :r))))))
  (define (wrap-permission permission)
    "Ring middleware enforcing live DB `effect_identity_role_claims` + TOCTOU `policy_revision`
     for `permission` (`401` unauthenticated, `403` forbidden, `409` TOCTOU conflict)."
    (fn (next)
      (fn (req)
        (do
          (ctx <- (require-permission req permission))
          (next (req-ext-assoc +key-identity+ ctx req))))))

  (declare wrap-role
           (eff:HasIdentity :r
            => String
            -> ((RingRequest -> (eff:Effect :r RingError (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r RingError (RingResponse :r))))))
  (define (wrap-role role)
    "Ring middleware enforcing live DB `identity_rs` role membership + TOCTOU `policy_revision`
     for `role` (`401` unauthenticated, `403` forbidden, `409` TOCTOU conflict)."
    (fn (next)
      (fn (req)
        (do
          (ctx <- (require-role req role))
          (next (req-ext-assoc +key-identity+ ctx req))))))

  (declare wrap-policy
           (eff:HasIdentity :r
            => id:RoleClaimAuthorizationPolicy
            -> ((RingRequest -> (eff:Effect :r RingError (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r RingError (RingResponse :r))))))
  (define (wrap-policy policy)
    "Ring middleware enforcing a live DB `identity_rs` `RoleClaimAuthorizationPolicy`
     (combining auth, recent-auth, roles, permissions, scopes, & TOCTOU `policy_revision`)."
    (fn (next)
      (fn (req)
        (do
          (ctx <- (require-policy req policy))
          (next (req-ext-assoc +key-identity+ ctx req))))))

  (declare wrap-anti-forgery
           (eff:HasIdentity :r
            => RingCsrfConfig
            -> ((RingRequest -> (eff:Effect :r RingError (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r RingError (RingResponse :r))))))
  (define (wrap-anti-forgery cfg)
    "Enforce RFC 3986 same-origin (`srv:server-check-same-origin`) and method+URI-bound
     `identity_rs` `ProtectedRequestGrant` (`id:identity-verify-csrf`) on unsafe methods."
    (fn (next)
      (fn (req)
        (if (not (%unsafe-http-method? (req-method req)))
            (next req)
            (do
              (_ <- (require-csrf cfg req))
              (let tok = (eff:opt-or ""
                           (match (req-header req (ring-csrf-header-name cfg))
                             ((Some t) (Some t))
                             ((None)
                              (match (eff:params-get (ring-csrf-form-field cfg) (req-params req))
                                ((Some t) (Some t))
                                ((None)
                                 (srv:server-form-param (%ring-ct-lower req) (req-body req) (ring-csrf-form-field cfg))))))))
              (next (req-ext-assoc +key-csrf-token+ tok req)))))))

  (declare wrap-identity
           (eff:HasIdentity :r
            => ((RingRequest -> (eff:Effect :r RingError (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r RingError (RingResponse :r))))))
  (define (wrap-identity next)
    "Authenticate inbound session cookie via non-blocking `identity_rs` `identity-authenticate-request`
     (loading live `effect_identity_role_claims` and TOCTOU policy revision) onto `:identity`."
    (fn (req)
      (match (req-header req "cookie")
        ((None) (next req))
        ((Some raw-cookie)
         (if (eff:str-empty? raw-cookie)
             (next req)
             (do
               (auth-opt <- (eff:eff-catch-all
                             (eff:eff-map Some
                                          (eff:eff-map-error
                                           into-ring-error
                                           (id:identity-authenticate-request
                                            raw-cookie
                                            (srv:server-method->string (req-method req))
                                            (req-uri req))))
                             (fn (err)
                               (match err
                                 ((RingUnauthorized _) (eff:eff-succeed None))
                                 (_                    (eff:eff-fail err))))))
               (match auth-opt
                 ((Some ctx) (next (req-ext-assoc +key-identity+ ctx req)))
                 ((None)     (next req)))))))))

  ;; 5. Security Headers, Static Files, Not-Modified, Head, Locale, OTel, Metrics, Timeout

  (declare %set-header-if-absent ((RingResponse :r) * String * String -> (RingResponse :r)))
  (define (%set-header-if-absent resp name val)
    (if (eff:str-empty? val)
        resp
        (match (%find-header-exact (str:downcase name) (response-headers resp))
          ((Some _) resp)
          ((None)   (response-with-header resp name val)))))

  (declare wrap-security-headers
           (RingSecurityConfig
            -> ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r :e (RingResponse :r))))))
  (define (wrap-security-headers cfg)
    "Attach standard browser security headers (`X-Frame-Options`, `X-Content-Type-Options`,
     `Referrer-Policy`, optional HSTS/CSP/CORS) without overriding explicit handler headers."
    (fn (next)
      (fn (req)
        (eff:eff-map
         (fn (resp)
           (let* ((r1 (%set-header-if-absent resp "x-frame-options" (ring-sec-x-frame-options cfg)))
                  (r2 (%set-header-if-absent r1 "x-content-type-options" (ring-sec-x-content-type-options cfg)))
                  (r3 (%set-header-if-absent r2 "referrer-policy" (ring-sec-referrer-policy cfg)))
                  (r4 (match (ring-sec-hsts-header cfg)
                        ((Some h) (%set-header-if-absent r3 "strict-transport-security" h))
                        ((None)   r3)))
                  (r5 (match (ring-sec-csp-header cfg)
                        ((Some c) (%set-header-if-absent r4 "content-security-policy" c))
                        ((None)   r4)))
                  (r6 (match (ring-sec-cors-origin cfg)
                        ((Some o) (%set-header-if-absent r5 "access-control-allow-origin" o))
                        ((None)   r5))))
             r6))
         (next req)))))

  (declare wrap-static
           (eff:HasWeb :r
            => RingStaticConfig
            -> ((RingRequest -> (eff:Effect :r RingError (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r RingError (RingResponse :r))))))
  (define (wrap-static cfg)
    "Serve static files under `.prefix` from `.dir` strictly via Rust `web:web-read-static-file-full`
     (path-traversal safe, RFC 9110 `ETag`, `304 Not Modified`, `Range` / `206 Partial Content`),
     falling through to `next` when the URI does not match `.prefix` or file is not found."
    (fn (next)
      (fn (req)
        (let ((uri (req-uri req))
              (pfx (ring-static-prefix cfg))
              (m   (req-method req)))
          (if (and (or (== m srv:MethodGet) (== m srv:MethodHead))
                   (eff:str-starts-with? uri pfx))
              (eff:eff-catch-all
               (eff:eff-map
                (fn (file-resp)
                  (%make-ring-response (web:static-file-status file-resp)
                                       Nil
                                       (BodyFile file-resp)
                                       None Nil))
                (eff:eff-map-error
                 into-ring-error
                 (web:web-read-static-file-full
                  (Some pfx) (Some (ring-static-dir cfg)) uri
                  (req-header req "range")
                  (req-header req "if-none-match")
                  (ring-static-cache-max-age cfg)
                  (ring-static-immutable cfg))))
               (fn (err)
                 (match err
                   ((RingNotFound _) (next req))
                   (_                (eff:eff-fail err)))))
              (next req))))))

  (declare %finite-body-octets ((RingBody :r) -> (Optional eff:Octets)))
  (define (%finite-body-octets body)
    (match body
      ((BodyText s)    (Some (eff:octets-from-string s)))
      ((BodyBytes oct) (Some oct))
      (_               None)))

  (declare wrap-not-modified
           ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
            -> (RingRequest -> (eff:Effect :r :e (RingResponse :r)))))
  (define (wrap-not-modified next)
    "Compute strong RFC 9110 SHA-256 `ETag` via Rust `web:web-compute-etag` on `200` GET/HEAD
     responses and short-circuit `304 Not Modified` via `web:web-if-none-match`."
    (fn (req)
      (let ((m (req-method req)))
        (if (not (or (== m srv:MethodGet) (== m srv:MethodHead)))
            (next req)
            (eff:eff-map
             (fn (resp)
               (if (not (== (response-status resp) 200))
                   resp
                   (let ((etag-opt
                           (match (%find-header-exact "etag" (response-headers resp))
                             ((Some existing) (Some existing))
                             ((None)
                              (match (%finite-body-octets (response-body resp))
                                ((None) None)
                                ((Some octs)
                                 (match (web:web-compute-etag octs)
                                   ((Ok tag) (Some tag))
                                   ((Err _)  None))))))))
                     (match etag-opt
                       ((None) resp)
                       ((Some etag)
                        (let ((with-etag (response-with-header resp "etag" etag)))
                          (match (req-header req "if-none-match")
                            ((Some inm)
                             (if (web:web-if-none-match inm etag)
                                 (response-with-body (response-with-status with-etag 304) BodyEmpty)
                                 with-etag))
                            ((None) with-etag))))))))
             (next req))))))

  (declare wrap-head
           ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
            -> (RingRequest -> (eff:Effect :r :e (RingResponse :r)))))
  (define (wrap-head next)
    "Convert `HEAD` requests to `GET` downstream and suppress the response body while preserving headers."
    (fn (req)
      (if (== (req-method req) srv:MethodHead)
          (eff:eff-map (fn (resp) (response-with-body resp BodyEmpty))
                       (next (req-with-method req srv:MethodGet)))
          (next req))))

  (declare wrap-locale
           ((List (Tuple String String)) * String
            -> ((RingRequest -> (eff:Effect :r :e (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r :e (RingResponse :r))))))
  (define (wrap-locale supported-pairs default-locale)
    "Negotiate canonical BCP-47 locale from `Accept-Language` via Rust `web:web-negotiate-locale`."
    (fn (next)
      (fn (req)
        (let* ((accept-lang (eff:opt-or "" (req-header req "accept-language")))
               (chosen (match (web:web-negotiate-locale accept-lang supported-pairs default-locale)
                         ((Ok loc) loc)
                         ((Err _)  default-locale))))
          (eff:eff-map
           (fn (resp) (%set-header-if-absent resp "content-language" chosen))
           (next (req-with-locale req chosen)))))))

  (declare wrap-otel
           (eff:HasOtel :r
            => String
            -> ((RingRequest -> (eff:Effect :r RingError (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r RingError (RingResponse :r))))))
  (define (wrap-otel span-prefix)
    "Wrap each request in a W3C `SpanServer` span via `effect-otel`, attaching `:trace-context`
     on `RingRequest` and `traceparent` on `RingResponse`."
    (fn (next)
      (fn (req)
        (let ((span-name (eff:cat span-prefix " " (srv:server-method->string (req-method req)) " " (req-uri req)))
              (inbound-tp (req-header req "traceparent")))
          (do
            (opts <- (eff:eff-map-error
                      into-ring-error
                      (eff:eff-from-result (otel:span-opts span-name :parent inbound-tp :kind :server))))
            (otel:with-otel-span-in
             opts
             into-ring-error
             (fn (sp)
               (do
                 (tp <- (eff:eff-map-error into-ring-error (otel:otel-span-traceparent sp)))
                 (ctx <- (eff:eff-map-error into-ring-error (otel:otel-span-context sp)))
                 (resp <- (next (req-ext-assoc +key-trace-context+ ctx req)))
                 (eff:eff-succeed (%set-header-if-absent resp "traceparent" tp))))))))))

  (declare wrap-metrics
           ((eff:HasClock :r) (eff:HasOtel :r)
            => String
            -> ((RingRequest -> (eff:Effect :r RingError (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r RingError (RingResponse :r))))))
  (define (wrap-metrics metric-prefix)
    "Record per-request count and latency histogram via Rust `effect_otel` + `clock-now-ns`."
    (fn (next)
      (fn (req)
        (do
          (start-ns <- (eff:eff-map-error into-ring-error (eff:clock-now-ns)))
          (resp <- (next req))
          (end-ns <- (eff:eff-map-error into-ring-error (eff:clock-now-ns)))
          (let elapsed-ms = (lisp (-> F64) (start-ns end-ns)
                              (cl:/ (cl:float (cl:max 0 (cl:- end-ns start-ns)) 1.0d0) 1000000.0d0)))
          (_ <- (eff:eff-ignore (otel:otel-record-counter (eff:cat metric-prefix "_requests_total") "Total HTTP requests" 1)))
          (_ <- (eff:eff-ignore (otel:otel-record-latency-ms (eff:cat metric-prefix "_duration_ms") elapsed-ms)))
          (eff:eff-succeed resp)))))

  (declare wrap-timeout
           (eff:HasClock :r
            => eff:Duration
            -> ((RingRequest -> (eff:Effect :r RingError (RingResponse :r)))
                -> (RingRequest -> (eff:Effect :r RingError (RingResponse :r))))))
  (define (wrap-timeout timeout-dur)
    "Race downstream handler against Rust `PreparedTokioClock` timer `timeout-dur`, returning
     `503 Service Unavailable` and cooperatively cancelling the fiber on expiry."
    (fn (next)
      (fn (req)
        (do
          (outcome <- (eff:race-either (next req)
                                       (eff:eff-map-error into-ring-error (eff:clock-sleep timeout-dur))))
          (match outcome
            ((Ok resp) (eff:eff-succeed resp))
            ((Err _)   (eff:eff-fail (RingServiceUnavailable "Request timeout")))))))))

;;; 6. Unified Data-Driven Security Middleware Macro (`ring:wrap-auth`) -------

(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defun ri:normalize-auth-name (v cl:&optional permission-p)
    (cl:if (cl:keywordp v)
           (cl:let ((s (cl:string-downcase (cl:symbol-name v))))
             (cl:if permission-p (cl:substitute #\: #\/ s) s))
           v))

  (cl:defun ri:expand-auth-middleware-forms (opts)
    "Compile declarative security keywords (`:authenticated`, `:recent-auth`, `:role`, `:roles`,
     `:permission`, `:permissions`, `:scope`, `:scopes`, `:csrf`) into a CL list of Coalton
     Ring middleware expressions (outermost first), backed 100% by `identity_rs` live DB checks."
    (cl:let ((req-forms cl:nil)
             (csrf-form cl:nil)
             (need-auth cl:nil)
             (has-role-or-perm cl:nil))
      (cl:labels ((as-list (x)
                    (cl:if (cl:and (cl:consp x) (cl:not (cl:member (cl:first x) '(cl:quote coalton:fn) :test #'cl:eq)))
                           x
                           (cl:list x))))
        (cl:loop :for (k v) :on opts :by #'cl:cddr :do
          (cl:case k
            (:authenticated
             (cl:when (rt:opt-true-p v)
               (cl:setf need-auth cl:t)
               (cl:push 'id:RequireAuthenticated req-forms)))
            (:recent-auth
             (cl:when (rt:opt-true-p v)
               (cl:setf need-auth cl:t has-role-or-perm cl:t)
               (cl:push 'id:RequireRecentAuth req-forms)))
            (:role
             (cl:setf need-auth cl:t has-role-or-perm cl:t)
             (cl:push `(id:RequireRole ,(ri:normalize-auth-name v cl:nil)) req-forms))
            (:roles
             (cl:dolist (r (as-list v))
               (cl:setf need-auth cl:t has-role-or-perm cl:t)
               (cl:push `(id:RequireRole ,(ri:normalize-auth-name r cl:nil)) req-forms)))
            (:permission
             (cl:setf need-auth cl:t has-role-or-perm cl:t)
             (cl:push `(id:RequirePermission ,(ri:normalize-auth-name v cl:t)) req-forms))
            (:permissions
             (cl:dolist (p (as-list v))
               (cl:setf need-auth cl:t has-role-or-perm cl:t)
               (cl:push `(id:RequirePermission ,(ri:normalize-auth-name p cl:t)) req-forms)))
            (:scope
             (cl:setf need-auth cl:t has-role-or-perm cl:t)
             (cl:push `(id:RequireScope ,(ri:normalize-auth-name v cl:nil)) req-forms))
            (:scopes
             (cl:dolist (s (as-list v))
               (cl:setf need-auth cl:t has-role-or-perm cl:t)
               (cl:push `(id:RequireScope ,(ri:normalize-auth-name s cl:nil)) req-forms)))
            (:csrf
             (cl:cond
               ((cl:or (cl:null v) (cl:eq v 'coalton:False) (cl:eq v :false)
                       (cl:and (cl:symbolp v) (cl:string-equal (cl:symbol-name v) "FALSE")))
                (cl:setf csrf-form cl:nil))
               ((rt:opt-true-p v)
                (cl:setf csrf-form '(wrap-anti-forgery (csrf-config))))
               (cl:t
                (cl:setf csrf-form `(wrap-anti-forgery ,v)))))
            (cl:otherwise
             (cl:error "Unknown ring:wrap-auth option ~S (allowed: :authenticated :recent-auth :role :roles :permission :permissions :scope :scopes :csrf)" k)))))
      (cl:let ((mws cl:nil))
        (cl:when need-auth
          (cl:if (cl:not has-role-or-perm)
                 (cl:push 'wrap-authenticated mws)
                 (cl:push `(wrap-policy (id:RoleClaimAuthorizationPolicy (coalton:make-list ,@(cl:nreverse req-forms))))
                          mws)))
        (cl:when csrf-form
          (cl:push csrf-form mws))
        (cl:nreverse mws)))))

(cl:defmacro wrap-auth (cl:&rest opts)
  "Data-driven Clojure/Malli Ring authentication, RBAC, & CSRF middleware combinator
   backed 100% by `identity_rs` live DB + TOCTOU `policy_revision` + `ProtectedRequestGrant`:
     (ring:wrap-auth :authenticated t)
     (ring:wrap-auth :role :barista :permission :orders/advance :csrf t)
     (ring:wrap-auth :roles (:admin) :recent-auth t :csrf (ring:csrf-config :header \"x-csrf-token\"))"
  (cl:unless (cl:evenp (cl:length opts))
    (cl:error "ring:wrap-auth requires an even keyword plist, got ~S" opts))
  (cl:let ((mws (ri:expand-auth-middleware-forms opts)))
    (cl:cond
      ((cl:null mws) (cl:error "ring:wrap-auth requires at least one guard (:authenticated, :role, :permission, :scope, :recent-auth, or :csrf)"))
      ((cl:= (cl:length mws) 1) (cl:first mws))
      (cl:t `(compose-middleware (coalton:make-list ,@mws))))))
