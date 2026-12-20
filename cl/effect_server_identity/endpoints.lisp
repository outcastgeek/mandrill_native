;;;; cl/effect_server_identity/endpoints.lisp
;;;;
;;;; Declarative D19 auth route module (`d19-auth-routes`), unified D19 request
;;;; dispatcher (`d19-handle`) enforcing `ProtectedRequestGrant` / `RecentSelfGrant`,
;;;; and Encrypt-then-MAC `encrypted-cookie-session-factory` + unified
;;;; `identity-session-flash` over `SessionFlashOp` / `SessionFlashResult`.

(in-package #:effect-server-identity)

(coalton-toplevel

  ;; Declarative D19 auth route module specification ---------------------------

  (repr :enum)
  (derive Eq)
  (define-type D19EndpointKind D19Signup D19Login D19Logout D19Me D19Csrf)

  (derive Eq)
  (define-type D19Request
    "Immutable typed request ADT for the 5 hardened `identity_rs` D19 auth endpoints."
    (D19SignupRequest String String)                ; email password
    (D19LoginRequest  String String)                ; email password
    (D19LogoutRequest String ProtectedRequestGrant) ; cookie csrf-grant (sealed proof!)
    (D19MeRequest     String)                       ; cookie
    (D19CsrfRequest   String String String))        ; cookie target-method target-uri

  (derive Eq)
  (define-type D19Response
    "Immutable typed outcome ADT returned by `d19-handle`."
    (D19SignupResult IdentityUserId)
    (D19LoginResult  String)
    (D19LogoutResult String)
    (D19MeResult     IdentityAuthContext)
    (D19CsrfResult   String))

  (derive Eq)
  (define-type SessionFlashOp
    "Immutable operation ADT for Encrypt-then-MAC session cookie flash queues."
    (FlashPush String)
    FlashPop
    FlashPeek)

  (derive Eq)
  (define-type SessionFlashResult
    "Immutable typed outcome ADT returned by `identity-session-flash`."
    (FlashPushed String)
    (FlashPopped (Optional String) String)
    (FlashPeeked (Optional String))))

(eff:def-record D19RouteSpec (:prefix d19-route)
  (:name             :string)
  (:method           :string)
  (:path             :string)
  (:kind             D19EndpointKind)
  (:requires-auth    :bool :accessor d19-route-requires-auth?)
  (:requires-csrf    :bool :accessor d19-route-requires-csrf?)
  (:allows-anonymous :bool :accessor d19-route-allows-anonymous?))

(eff:def-record D19AuthModuleSpec (:prefix d19-module)
  (:name   :string)
  (:routes (:list D19RouteSpec)))

(eff:def-record EncryptedCookieSessionFactory (:prefix factory :eq cl:t)
  (:max-message-bytes :ufix)
  (:max-cookie-bytes  :ufix))

(coalton-toplevel

  (define (%join-route-prefix prefix path)
    (let ((plen (str:length prefix)))
      (if (== plen 0)
          path
          (let ((trimmed (if (== (str:substring prefix (- plen 1) plen) "/")
                             (str:substring prefix 0 (- plen 1))
                             prefix)))
            (eff:cat trimmed path)))))

  (declare d19-auth-routes-with-prefix (String -> D19AuthModuleSpec))
  (define (d19-auth-routes-with-prefix prefix)
    (D19AuthModuleSpec
     "effect-server-identity:d19-auth-routes"
     (make-list
      (D19RouteSpec "identity-signup" "POST" (%join-route-prefix prefix "/signup") D19Signup False False True)
      (D19RouteSpec "identity-login"  "POST" (%join-route-prefix prefix "/login")  D19Login  False False True)
      (D19RouteSpec "identity-logout" "POST" (%join-route-prefix prefix "/logout") D19Logout True  True  False)
      (D19RouteSpec "identity-me"     "GET"  (%join-route-prefix prefix "/me")     D19Me     True  False False)
      (D19RouteSpec "identity-csrf"   "POST" (%join-route-prefix prefix "/csrf")   D19Csrf   True  False False))))

  (declare d19-auth-routes D19AuthModuleSpec)
  (define d19-auth-routes (d19-auth-routes-with-prefix ""))

  ;; Unified D19 endpoint dispatcher & privileged role administration gates ----

  (declare d19-handle ((eff:HasIdentity :r) => D19Request -> (eff:Effect :r IdentityError D19Response)))
  (define (d19-handle req)
    "Dispatch any hardened `identity_rs` D19 auth endpoint (`signup`, `login`, `logout`, `me`, `csrf`)
     with automatic FFI sizing and compile-time + live actor `ProtectedRequestGrant` enforcement on logout."
    (match req
      ((D19SignupRequest email password)
       (eff:eff-map D19SignupResult (identity-signup email password)))
      ((D19LoginRequest email password)
       (eff:eff-map D19LoginResult (identity-login email password)))
      ((D19LogoutRequest cookie csrf-grant)
       (do
         (ctx <- (identity-authenticate-cookie cookie))
         (eff:require (== (auth-ctx-user-id ctx) (protected-request-actor csrf-grant))
                      (IdentityForbidden "d19-handle logout: ProtectedRequestGrant actor mismatch"))
         (eff:eff-map D19LogoutResult (identity-logout cookie))))
      ((D19MeRequest cookie)
       (eff:eff-map D19MeResult (identity-authenticate-cookie cookie)))
      ((D19CsrfRequest cookie target-method target-uri)
       (eff:eff-map D19CsrfResult (identity-mint-csrf cookie target-method target-uri)))))

  (declare identity-admin-grant-role-claim ((eff:HasIdentity :r) => RecentSelfGrant * ProtectedRequestGrant * IdentityUserId * String * String -> (eff:Effect :r IdentityError Unit)))
  (define (identity-admin-grant-role-claim recent-grant csrf-grant target-user-id role permission)
    (do
      (eff:require (== (recent-self-grant-actor recent-grant) (protected-request-actor csrf-grant))
                   (IdentityForbidden "admin grant rejected: RecentSelfGrant and ProtectedRequestGrant actor mismatch"))
      (identity-grant-role-claim target-user-id role permission)))

  (declare identity-admin-revoke-role-claim ((eff:HasIdentity :r) => RecentSelfGrant * ProtectedRequestGrant * IdentityUserId * String * String -> (eff:Effect :r IdentityError Unit)))
  (define (identity-admin-revoke-role-claim recent-grant csrf-grant target-user-id role permission)
    (do
      (eff:require (== (recent-self-grant-actor recent-grant) (protected-request-actor csrf-grant))
                   (IdentityForbidden "admin revoke rejected: RecentSelfGrant and ProtectedRequestGrant actor mismatch"))
      (identity-revoke-role-claim target-user-id role permission)))

  ;; Encrypt-then-MAC cookie session factory & unified flash dispatcher --------

  (declare encrypted-cookie-session-factory (UFix * UFix -> (Result IdentityError EncryptedCookieSessionFactory)))
  (define (encrypted-cookie-session-factory max-message-bytes max-cookie-bytes)
    (cond
      ((== max-message-bytes 0)
       (Err (IdentityInvalidConfig "encrypted-cookie-session-factory: max-message-bytes must be >= 1")))
      ((== max-cookie-bytes 0)
       (Err (IdentityInvalidConfig "encrypted-cookie-session-factory: max-cookie-bytes must be >= 1")))
      (True
       (Ok (EncryptedCookieSessionFactory max-message-bytes max-cookie-bytes)))))

  (declare flash-result-message (SessionFlashResult -> (Optional String)))
  (define (flash-result-message res)
    "Extract the flash message (if any) from a `SessionFlashResult`."
    (match res
      ((FlashPushed _)     None)
      ((FlashPopped msg _) msg)
      ((FlashPeeked msg)   msg)))

  (declare flash-result-set-cookie (SessionFlashResult -> (Optional String)))
  (define (flash-result-set-cookie res)
    "Extract the updated encrypted `Set-Cookie` header value (if any) from a `SessionFlashResult`."
    (match res
      ((FlashPushed ck)   (Some ck))
      ((FlashPopped _ ck) (Some ck))
      ((FlashPeeked _)    None)))

  (declare identity-session-flash ((eff:HasIdentity :r) => String * SessionFlashOp -> (eff:Effect :r IdentityError SessionFlashResult)))
  (define (identity-session-flash raw-cookie op)
    "Execute an Encrypt-then-MAC session flash operation (`FlashPush`, `FlashPop`, or `FlashPeek`)
     with automatic FFI output-buffer sizing (zero caller capacity arguments)."
    (match op
      ((FlashPush message)
       (do
         (eff:require-non-empty message (IdentityInvalidArg "identity-session-flash: push message must not be empty"))
         (set-cookie <- (%id-ffi "identity-session-flash-push"
                          (fn (rt-raw)
                            (lisp (-> (Result I32 String)) (rt-raw raw-cookie message)
                              (rt:ffi-result (ffi:identity-session-flash-push rt-raw raw-cookie message))))))
         (eff:eff-succeed (FlashPushed set-cookie))))
      ((FlashPop)
       (do
         (eff:require-non-empty raw-cookie (IdentityUnauthorized "identity-session-flash: cookie is empty"))
         (%id-ffi "identity-session-flash-pop"
           (fn (rt-raw)
             (let ((mk (fn (m c) (FlashPopped (if (eff:str-empty? m) None (Some m)) c))))
               (lisp (-> (Result I32 SessionFlashResult)) (rt-raw raw-cookie mk)
                 (cl:multiple-value-bind (st msg set-cookie)
                     (ffi:identity-session-flash-pop rt-raw raw-cookie)
                   (cl:if (cl:zerop st)
                          (rt:make-result-ok
                           (coalton:call-coalton-function mk (cl:or msg "") (cl:or set-cookie "")))
                          (rt:make-result-err st)))))))))
      ((FlashPeek)
       (do
         (rt-raw <- (eff:asks-rt eff:identity-handle))
         (eff:eff-map
          FlashPeeked
          (eff:from-ffi-rt-opt identity-error-from-status rt-raw "identity-session-flash-peek"
            (fn ()
              (lisp (-> (Result I32 String)) (rt-raw raw-cookie)
                (rt:ffi-result (ffi:identity-session-flash-peek rt-raw raw-cookie)))))))))))
