;;;; cl/effect_server_identity/package.lisp
;;;;
;;;; Package definitions for `#:effect-server-identity-internal` (Layer-2 CL-level
;;;; host re-exports over `mandrill-ffi` for Layer-3 `cl/mer/`) and
;;;; `#:effect-server-identity` (nicknamed `#:effect-identity`, mirroring
;;;; `crates/effect_server_identity` + `identity_rs`).
;;;;
;;;; Security invariant: raw constructors for `SelfGrant`, `RecentSelfGrant`,
;;;; `ProtectedRequestGrant`, `PermissionGrant`, `RoleGrant`, `ScopeGrant`,
;;;; `ConcurrencyStamp`, and `IdentityAuthContext` are intentionally NOT exported so
;;;; application code can NEVER forge authorization or antiforgery proof tokens.

(defpackage #:effect-server-identity-internal
  (:nicknames #:effect-identity-internal)
  (:use #:cl)
  (:import-from #:mandrill-ffi
   ;; Re-exported Layer-1 identity host lifecycle & grant constants so Layer-3 `cl/mer/`
   ;; never calls `mandrill-ffi:*` directly.
   #:identity-init
   #:identity-init-with-config
   #:+mandrill-status-ok+
   #:+mandrill-cookie-same-site-lax+
   #:+mandrill-cookie-same-site-strict+
   #:+mandrill-cookie-same-site-none+
   #:+mandrill-grant-self+
   #:+mandrill-grant-recent-self+
   #:+mandrill-grant-protected-request+
   #:+mandrill-grant-permission+
   #:+mandrill-grant-role+
   #:+mandrill-grant-scope+)
  (:export
   #:identity-init
   #:identity-init-with-config
   #:+mandrill-status-ok+
   #:+mandrill-cookie-same-site-lax+
   #:+mandrill-cookie-same-site-strict+
   #:+mandrill-cookie-same-site-none+
   #:+mandrill-grant-self+
   #:+mandrill-grant-recent-self+
   #:+mandrill-grant-protected-request+
   #:+mandrill-grant-permission+
   #:+mandrill-grant-role+
   #:+mandrill-grant-scope+))

(defpackage #:effect-server-identity
  (:nicknames #:effect-identity)
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff #:effect)
   (#:rt #:effect-internal)
   (#:sql #:effect-sql)
   (#:ffi #:mandrill-ffi)
   (#:str #:coalton/string))
  (:export
   ;; Nominal actor, optimistic-locking, & policy-revision types (`grants.lisp`)
   #:IdentityUserId
   #:identity-user-id-raw
   #:ConcurrencyStamp
   #:make-concurrency-stamp
   #:concurrency-stamp-raw
   #:PolicyRevision
   #:make-policy-revision
   #:policy-revision-value

   #:IdentityRoleOutcome
   #:role-outcome-id
   #:role-outcome-stamp
   #:IdentityRoleRecord
   #:role-record-id
   #:role-record-name
   #:role-record-stamp
   #:IdentityAccountRecord
   #:account-record-id
   #:account-record-username
   #:account-record-locked-out?
   #:account-record-stamp

   ;; Exhaustive `IdentityError` ADT (`grants.lisp`)
   #:IdentityError
   #:IdentityInvalidArg
   #:IdentityInvalidConfig
   #:IdentityMemoryUnderbudget
   #:IdentityClosed
   #:IdentityNotFound
   #:IdentityConflict
   #:IdentityUnauthorized
   #:IdentityForbidden
   #:IdentityIoError
   #:IdentityProtocolError
   #:IdentitySubsystemDisabled
   #:IdentityInternalDefect
   #:IdentityUnexpectedStatus
   #:identity-error-from-status
   #:identity-error-message
   #:identity-error->status
   #:identity-error-unauthorized?
   #:identity-error-forbidden?
   #:identity-error-conflict?

   ;; Distinct nominal `identity_rs` grant types (ALL constructors sealed!) (`grants.lisp`)
   #:SelfGrant
   #:self-grant-actor
   #:self-grant-revision
   #:self-grant-stamp
   #:RecentSelfGrant
   #:recent-self-grant-self
   #:recent-self-grant-actor
   #:recent-self-grant-revision
   #:ProtectedRequestGrant
   #:protected-request-actor
   #:protected-request-method
   #:protected-request-uri
   #:protected-request-revision
   #:grant-actor
   #:PermissionGrant
   #:permission-grant-actor
   #:permission-grant-name
   #:permission-grant-revision
   #:RoleGrant
   #:role-grant-actor
   #:role-grant-name
   #:role-grant-revision
   #:ScopeGrant
   #:scope-grant-actor
   #:scope-grant-name
   #:scope-grant-revision

   ;; Live authenticated principal context (`grants.lisp`)
   #:IdentityAuthContext
   #:auth-ctx-authenticated?
   #:auth-ctx-grant-mask
   #:auth-ctx-policy-revision
   #:auth-ctx-user-id
   #:auth-ctx-username
   #:auth-ctx-concurrency-stamp
   #:auth-ctx-csrf-token
   #:auth-ctx-roles
   #:auth-ctx-permissions
   #:auth-ctx-has-grant-bit?
   #:auth-ctx-self-grant
   #:auth-ctx-recent-self-grant

   ;; Core `identity_rs` operations, live TOCTOU authorization, & CSRF (`policy.lisp`)
   #:identity-init
   #:identity-init-with-key-string
   #:identity-init-pool-id
   #:identity-signup
   #:identity-login
   #:identity-login-async-ctx
   #:identity-logout
   #:identity-authenticate-cookie
   #:identity-authenticate-request
   #:identity-authenticate-self
   #:identity-authenticate-recent-self
   #:identity-create-role
   #:identity-add-role-claim
   #:identity-list-roles
   #:identity-list-users
   #:identity-rename-role
   #:identity-delete-role
   #:identity-remove-role-claim
   #:identity-assign-user-role
   #:identity-revoke-user-role
   #:identity-add-user-claim
   #:identity-remove-user-claim
   #:identity-verify-password
   #:identity-grant-role-claim
   #:identity-revoke-role-claim
   #:identity-check-permission
   #:identity-check-permission-or-fail
   #:identity-authorize-live-permission
   #:identity-require-permission
   #:identity-mint-csrf
   #:identity-verify-csrf

   ;; Live `RoleClaimAuthorizationPolicy` & `RoleClaimsPrincipalSource` (`policy.lisp`)
   #:AuthorizationRequirement
   #:RequireAuthenticated
   #:RequireRecentAuth
   #:RequirePermission
   #:RequireRole
   #:RequireScope
   #:RequireProtectedRequest
   #:RoleClaimAuthorizationPolicy
   #:policy-require-authenticated
   #:policy-requirements
   #:policy-evaluate
   #:RoleClaimsPrincipalSource
   #:make-role-claims-principal-source
   #:principal-source-label
   #:principal-source-load

   ;; D19 declarative auth module spec & unified hardened dispatcher (`endpoints.lisp`)
   #:D19EndpointKind
   #:D19Signup
   #:D19Login
   #:D19Logout
   #:D19Me
   #:D19Csrf
   #:D19RouteSpec
   #:d19-route-name
   #:d19-route-method
   #:d19-route-path
   #:d19-route-kind
   #:d19-route-requires-auth?
   #:d19-route-requires-csrf?
   #:d19-route-allows-anonymous?
   #:D19AuthModuleSpec
   #:d19-module-name
   #:d19-module-routes
   #:d19-auth-routes
   #:d19-auth-routes-with-prefix
   #:D19Request
   #:D19SignupRequest
   #:D19LoginRequest
   #:D19LogoutRequest
   #:D19MeRequest
   #:D19CsrfRequest
   #:D19Response
   #:D19SignupResult
   #:D19LoginResult
   #:D19LogoutResult
   #:D19MeResult
   #:D19CsrfResult
   #:d19-handle
   #:identity-admin-grant-role-claim
   #:identity-admin-revoke-role-claim

   ;; Encrypt-then-MAC cookie session factory & unified flash dispatcher (`endpoints.lisp`)
   #:EncryptedCookieSessionFactory
   #:factory-max-message-bytes
   #:factory-max-cookie-bytes
   #:encrypted-cookie-session-factory
   #:SessionFlashOp
   #:FlashPush
   #:FlashPop
   #:FlashPeek
   #:SessionFlashResult
   #:FlashPushed
   #:FlashPopped
   #:FlashPeeked
   #:flash-result-message
   #:flash-result-set-cookie
   #:identity-session-flash))
