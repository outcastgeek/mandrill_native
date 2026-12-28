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
   #:identity-init-with-config-v2
   #:identity-configure-ext
   #:identity-configure-passkeys
   #:identity-configure-external-provider
   #:identity-sign-external-assertion
   #:identity-configure-browser
   #:identity-config-v2
   #:make-identity-config-v2
   #:identity-keyring-status
   #:+mandrill-passkey-uv-required+
   #:+mandrill-passkey-uv-preferred+
   #:+mandrill-passkey-uv-discouraged+
   #:+mandrill-lockout-unchanged+
   #:+mandrill-lockout-enable+
   #:+mandrill-lockout-disable+
   #:+mandrill-identity-stage-cookie+
   #:+mandrill-identity-stage-prepared-cookie+
   #:+mandrill-identity-stage-selected-bearer+
   #:+mandrill-identity-stage-prepared-bearer+
   #:+mandrill-identity-stage-selected-antiforgery+
   #:+mandrill-identity-stage-authorization+
   #:+mandrill-status-ok+
   #:+mandrill-status-requires-two-factor+
   #:+mandrill-status-missing-capability+
   #:+mandrill-status-stale-grant+
   #:+mandrill-cookie-same-site-lax+
   #:+mandrill-cookie-same-site-strict+
   #:+mandrill-cookie-same-site-none+
   #:+mandrill-grant-self+
   #:+mandrill-grant-recent-self+
   #:+mandrill-grant-protected-request+
   #:+mandrill-grant-permission+
   #:+mandrill-grant-role+
   #:+mandrill-grant-scope+
   #:+mandrill-identity-ui-register+
   #:+mandrill-identity-ui-login+
   #:+mandrill-identity-ui-logout+
   #:+mandrill-identity-ui-forgot-password+
   #:+mandrill-identity-ui-reset-password+
   #:+mandrill-identity-ui-resend-confirmation-email+
   #:+mandrill-identity-ui-confirm-email+
   #:+mandrill-identity-ui-manage-info+
   #:+mandrill-identity-ui-manage-two-factor+
   #:+mandrill-identity-ui-manage-passkeys+
   #:+mandrill-identity-ui-manage-external-logins+
   #:+mandrill-identity-ui-manage-personal-data+
   #:+mandrill-identity-ui-lockout+
   #:+mandrill-identity-ui-access-denied+)
  (:export
   #:identity-init
   #:identity-init-with-config
   #:identity-init-with-config-v2
   #:identity-configure-ext
   #:identity-configure-passkeys
   #:identity-configure-external-provider
   #:identity-sign-external-assertion
   #:identity-configure-browser
   #:identity-config-v2
   #:make-identity-config-v2
   #:identity-keyring-status
   #:+mandrill-passkey-uv-required+
   #:+mandrill-passkey-uv-preferred+
   #:+mandrill-passkey-uv-discouraged+
   #:+mandrill-lockout-unchanged+
   #:+mandrill-lockout-enable+
   #:+mandrill-lockout-disable+
   #:+mandrill-identity-stage-cookie+
   #:+mandrill-identity-stage-prepared-cookie+
   #:+mandrill-identity-stage-selected-bearer+
   #:+mandrill-identity-stage-prepared-bearer+
   #:+mandrill-identity-stage-selected-antiforgery+
   #:+mandrill-identity-stage-authorization+
   #:+mandrill-status-ok+
   #:+mandrill-status-requires-two-factor+
   #:+mandrill-status-missing-capability+
   #:+mandrill-status-stale-grant+
   #:+mandrill-cookie-same-site-lax+
   #:+mandrill-cookie-same-site-strict+
   #:+mandrill-cookie-same-site-none+
   #:+mandrill-grant-self+
   #:+mandrill-grant-recent-self+
   #:+mandrill-grant-protected-request+
   #:+mandrill-grant-permission+
   #:+mandrill-grant-role+
   #:+mandrill-grant-scope+
   #:+mandrill-identity-ui-register+
   #:+mandrill-identity-ui-login+
   #:+mandrill-identity-ui-logout+
   #:+mandrill-identity-ui-forgot-password+
   #:+mandrill-identity-ui-reset-password+
   #:+mandrill-identity-ui-resend-confirmation-email+
   #:+mandrill-identity-ui-confirm-email+
   #:+mandrill-identity-ui-manage-info+
   #:+mandrill-identity-ui-manage-two-factor+
   #:+mandrill-identity-ui-manage-passkeys+
   #:+mandrill-identity-ui-manage-external-logins+
   #:+mandrill-identity-ui-manage-personal-data+
   #:+mandrill-identity-ui-lockout+
   #:+mandrill-identity-ui-access-denied+))

(defpackage #:effect-server-identity
  (:nicknames #:effect-identity)
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames
   (#:eff #:effect)
   (#:rt #:effect-internal)
   (#:sql #:effect-sql)
   (#:ffi #:mandrill-ffi)
   (#:fk #:mandrill-formal-kernels)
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
   #:IdentityRequiresTwoFactor
   #:IdentityMissingCapability
   #:IdentityStaleGrant
   #:IdentityUnexpectedStatus
   #:identity-error-from-status
   #:identity-error-message
   #:identity-error->status
   #:identity-error-unauthorized?
   #:identity-error-forbidden?
   #:identity-error-conflict?
   #:identity-error-requires-two-factor?
   #:identity-error-missing-capability?
   #:identity-error-stale-grant?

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
   #:identity-session-flash

   ;; Phase R14 + Domain 21 ACL2-certified workflows (`workflows.lisp`)
   #:IdentitySameSite
   #:SameSiteLax
   #:SameSiteStrict
   #:SameSiteNone
   #:IdentityConfig
   #:identity-config
   #:default-identity-config
   #:identity-config-auth-cookie
   #:identity-config-flash-cookie
   #:identity-config-cookie-path
   #:identity-config-session-ttl-secs
   #:identity-config-recent-auth-window-secs
   #:identity-config-pbkdf2-iterations
   #:identity-config-same-site
   #:identity-config-cookie-secure?
   #:identity-config-lockout-on-failure?
   #:IdentityConfigV2
   #:identity-config-v2
   #:default-identity-config-v2
   #:identity-config-v2-base
   #:identity-config-v2-password-min-length
   #:identity-config-v2-password-require-digit?
   #:identity-config-v2-password-require-lower?
   #:identity-config-v2-password-require-upper?
   #:identity-config-v2-password-require-non-alnum?
   #:identity-config-v2-password-required-unique-chars
   #:identity-config-v2-lockout-max-failed-attempts
   #:identity-config-v2-lockout-allowed-for-new-users?
   #:identity-config-v2-lockout-default-secs
   #:identity-config-v2-require-confirmed-email?
   #:identity-config-v2-require-confirmed-phone?
   #:identity-config-v2-require-unique-email?
   #:identity-config-v2-challenge-capacity
   #:identity-config-v2-admission-limit
   #:identity-config-v2-crypto-workers
   #:identity-config-v2-cookie-http-only?
   #:identity-config-v2-enable-durable-sessions?
   #:identity-config-v2-role-claim-type
   #:identity-config-v2-name-claim-type
   #:identity-config-v2-user-id-claim-type
   #:identity-config-v2-permission-claim-type
   #:validate-identity-config
   #:validate-identity-config-v2
   #:identity-init-with-config
   #:identity-init-with-config-v2

   #:IdentityKeyState
   #:KeyPending
   #:KeyActive
   #:KeyDecryptOnly
   #:KeyRevoked
   #:identity-key-state-valid?
   #:identity-key-can-encrypt?
   #:identity-key-can-decrypt?
   #:identity-key-transition-valid?

   #:IdentityLoginOutcome
   #:LoginRejected
   #:LoginPendingTwoFactor
   #:LoginCompleted
   #:LoginLockedOut
   #:identity-login-step
   #:identity-login-mints-session?
   #:identity-mfa-complete-step
   #:identity-recovery-code-usable?
   #:identity-session-valid?

   #:IdentityAuthorityDecision
   #:AuthAllow
   #:AuthMissingCapability
   #:AuthMissingGrant
   #:AuthStalePolicy
   #:AuthStaleConcurrency
   #:AuthMissingProtectedRequest
   #:AuthStaleGrant
   #:identity-authority-decide
   #:identity-page-limit-valid?
   #:identity-scoped-record-emitted?

   ;; Sealed R14 outcome/enrollment/bearer records (raw constructors NOT exported!)
   #:IdentityKeyringStatus
   #:keyring-status-active-key-id
   #:keyring-status-active-count
   #:keyring-status-decrypt-only-count
   #:keyring-status-revoked-count
   #:keyring-status-total-rotations
   #:IdentityPending2fa
   #:pending-2fa-token
   #:MfaEnrollment
   #:mfa-enrollment-shared-key
   #:mfa-enrollment-recovery-codes
   #:BearerTokens
   #:bearer-access-token
   #:bearer-refresh-token

   #:ScopedAccountItem
   #:scoped-account-id
   #:scoped-account-username
   #:scoped-account-email
   #:scoped-account-email-confirmed?
   #:scoped-account-two-factor-enabled?
   #:ScopedAccountsPage
   #:scoped-accounts-items
   #:scoped-accounts-has-next?
   #:scoped-accounts-next-cursor
   #:ScopedRoleItem
   #:scoped-role-id
   #:scoped-role-name
   #:ScopedRolesPage
   #:scoped-roles-items
   #:scoped-roles-has-next?
   #:scoped-roles-next-cursor

   #:IdentityUiPage
   #:UiRegister
   #:UiLogin
   #:UiLogout
   #:UiForgotPassword
   #:UiResetPassword
   #:UiResendConfirmationEmail
   #:UiConfirmEmail
   #:UiManageInfo
   #:UiManageTwoFactor
   #:UiManagePasskeys
   #:UiManageExternalLogins
   #:UiManagePersonalData
   #:UiLockout
   #:UiAccessDenied
   #:identity-ui-page-code

   ;; R14 workflow `Effect` operations
   #:identity-auth-outcome-cookie
   #:identity-auth-outcome-pending-2fa
   #:identity-keyring-rotate
   #:identity-keyring-revoke
   #:identity-keyring-status
   #:identity-keyring-protect
   #:identity-keyring-unprotect
   #:identity-change-password
   #:identity-generate-email-token
   #:identity-confirm-email
   #:identity-mfa-enable-totp
   #:identity-mfa-verify-totp
   #:identity-mfa-consume-recovery-code
   #:identity-passkey-login-options
   #:identity-passkey-login
   #:identity-external-login
   #:identity-bearer-issue
   #:identity-bearer-refresh
   #:identity-bearer-logout
   #:identity-personal-data-job
   #:identity-accounts-page-scoped
   #:identity-roles-page-scoped
   #:identity-render-ui-page

   ;; Feature 4B enums, records, sealed outcomes, configuration, & full workflows (`workflows.lisp`)
   #:IdentityPasskeyUserVerification
   #:PasskeyUvRequired
   #:PasskeyUvPreferred
   #:PasskeyUvDiscouraged
   #:IdentityLockoutMutation
   #:LockoutUnchanged
   #:LockoutEnable
   #:LockoutDisable
   #:IdentityStageKind
   #:StageCookie
   #:StagePreparedCookie
   #:StageSelectedBearer
   #:StagePreparedBearer
   #:StageSelectedAntiforgery
   #:StageAuthorization
   #:identity-stage-kind-code

   #:IdentityExtConfig
   #:default-identity-ext-config
   #:identity-ext-config-allowed-user-name-characters
   #:identity-ext-config-default-provider
   #:identity-ext-config-email-confirmation-provider
   #:identity-ext-config-change-email-provider
   #:identity-ext-config-password-reset-provider
   #:identity-ext-config-change-phone-provider
   #:identity-ext-config-authenticator-provider
   #:identity-ext-config-authenticator-issuer
   #:identity-ext-config-token-lifespan-secs
   #:identity-ext-config-email-claim-type
   #:identity-ext-config-security-stamp-claim-type

   #:IdentitySnapshotMutation
   #:default-identity-snapshot-mutation
   #:identity-snapshot-mutation-expected-revision
   #:identity-snapshot-mutation-phone
   #:identity-snapshot-mutation-clear-phone?
   #:identity-snapshot-mutation-lockout-mode
   #:identity-snapshot-mutation-reset-access-failed?

   #:IdentityStageCheckRequest
   #:default-identity-stage-check-request
   #:identity-stage-req-stage
   #:identity-stage-req-method
   #:identity-stage-req-uri
   #:identity-stage-req-origin
   #:identity-stage-req-cookie
   #:identity-stage-req-authorization
   #:identity-stage-req-csrf
   #:identity-stage-req-required-policy
   #:identity-stage-req-max-header-bytes

   ;; Sealed Feature 4B outcome records (raw constructors NOT exported!)
   #:PasskeyEnrollmentChallenge
   #:passkey-enrollment-token
   #:passkey-enrollment-options-json
   #:IdentityPreferenceDoc
   #:preference-doc-revision
   #:preference-doc-payload-json
   #:IdentityAccountSnapshot
   #:account-snapshot-revision
   #:account-snapshot-summary-json
   #:IdentityDurableReceipt
   #:durable-receipt-id
   #:durable-receipt-revision
   #:IdentityBrowserAntiforgery
   #:browser-antiforgery-token
   #:browser-antiforgery-set-cookie

   ;; Feature 4B runtime config, step-up, & workflow `Effect` operations
   #:identity-configure-ext
   #:identity-configure-passkeys
   #:identity-configure-external-provider
   #:identity-sign-external-assertion
   #:identity-configure-browser
   #:identity-step-up-password
   #:identity-remove-password
   #:identity-password-recovery-token
   #:identity-recover-password
   #:identity-mfa-complete-external-authenticator
   #:identity-mfa-complete-external-recovery-code
   #:identity-mfa-complete-registry-factor
   #:identity-mfa-complete-external-registry-factor
   #:identity-mfa-pending-factor-providers
   #:identity-mfa-pending-factor-token
   #:identity-mfa-reset-authenticator
   #:identity-mfa-enable-authenticator
   #:identity-mfa-disable-two-factor
   #:identity-mfa-regenerate-recovery-codes
   #:identity-passkey-begin-enrollment
   #:identity-passkey-enroll
   #:identity-passkey-remove
   #:identity-external-login-verified
   #:identity-external-link
   #:identity-external-unlink
   #:identity-set-email
   #:identity-set-phone-number
   #:identity-preferences-get
   #:identity-preferences-put
   #:identity-account-snapshot
   #:identity-mutate-account-snapshot
   #:identity-delete-account
   #:identity-deliver
   #:identity-notify
   #:identity-request-personal-data-job
   #:identity-browser-issue-antiforgery
   #:identity-browser-retain-pending
   #:identity-browser-resume-pending
   #:identity-stage-check))
