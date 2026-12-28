;;;; cl/effect_server_identity/workflows.lisp
;;;;
;;;; Phase R14 + ACL2 Domain 21 (`mandrill-formal-kernels:idw-*`) production
;;;; Coalton ADTs, validators, keyring, MFA/recovery-code, passkey, external login,
;;;; bearer tokens, personal-data export, scoped pagination, and UI page renderer.
;;;;
;;;; Security invariant: raw constructors for `IdentityPending2fa`,
;;;; `IdentityKeyringStatus`, `MfaEnrollment`, and `BearerTokens` are SEALED
;;;; (`:sealed cl:t`) and never exported outside `effect-server-identity`.

(in-package #:effect-server-identity)

;; Enums & Pure Domain 21 ACL2-Backed Types -----------------------------------

(coalton-toplevel

  (repr :enum)
  (derive Eq)
  (define-type IdentitySameSite
    SameSiteLax
    SameSiteStrict
    SameSiteNone)

  (repr :enum)
  (derive Eq)
  (define-type IdentityKeyState
    KeyPending
    KeyActive
    KeyDecryptOnly
    KeyRevoked)

  (repr :enum)
  (derive Eq)
  (define-type IdentityLoginOutcome
    LoginRejected
    LoginPendingTwoFactor
    LoginCompleted
    LoginLockedOut)

  (repr :enum)
  (derive Eq)
  (define-type IdentityAuthorityDecision
    AuthAllow
    AuthMissingCapability
    AuthMissingGrant
    AuthStalePolicy
    AuthStaleConcurrency
    AuthMissingProtectedRequest
    AuthStaleGrant)

  (repr :enum)
  (derive Eq)
  (define-type IdentityUiPage
    UiRegister
    UiLogin
    UiLogout
    UiForgotPassword
    UiResetPassword
    UiResendConfirmationEmail
    UiConfirmEmail
    UiManageInfo
    UiManageTwoFactor
    UiManagePasskeys
    UiManageExternalLogins
    UiManagePersonalData
    UiLockout
    UiAccessDenied))

;; Public Configuration & Scoped Pagination Records ---------------------------

(eff:def-record IdentityConfig (:prefix identity-config :builder identity-config :eq cl:t)
  (:auth-cookie             :string          :default "")
  (:flash-cookie            :string          :default "")
  (:cookie-path             :string          :default "/")
  (:session-ttl-secs        :i64             :default (effect:seconds 1 d))
  (:recent-auth-window-secs :i64             :default (effect:seconds 15 m))
  (:pbkdf2-iterations       :u32             :default 10000)
  (:same-site               IdentitySameSite :default effect-server-identity:SameSiteLax)
  (:cookie-secure           :bool            :accessor identity-config-cookie-secure? :default coalton:False)
  (:lockout-on-failure      :bool            :accessor identity-config-lockout-on-failure? :default coalton:True))

(eff:def-record IdentityConfigV2 (:prefix identity-config-v2 :builder identity-config-v2 :eq cl:t)
  (:base                           IdentityConfig :default (effect-server-identity:default-identity-config))
  (:password-min-length            :u32           :default 6)
  (:password-require-digit         :bool          :accessor identity-config-v2-password-require-digit? :default coalton:True)
  (:password-require-lower         :bool          :accessor identity-config-v2-password-require-lower? :default coalton:True)
  (:password-require-upper         :bool          :accessor identity-config-v2-password-require-upper? :default coalton:True)
  (:password-require-non-alnum     :bool          :accessor identity-config-v2-password-require-non-alnum? :default coalton:True)
  (:password-required-unique-chars :u32           :default 1)
  (:lockout-max-failed-attempts    :u32           :default 5)
  (:lockout-allowed-for-new-users  :bool          :accessor identity-config-v2-lockout-allowed-for-new-users? :default coalton:True)
  (:lockout-default-secs           :i64           :default (effect:seconds 5 m))
  (:require-confirmed-email        :bool          :accessor identity-config-v2-require-confirmed-email? :default coalton:False)
  (:require-confirmed-phone        :bool          :accessor identity-config-v2-require-confirmed-phone? :default coalton:False)
  (:require-unique-email           :bool          :accessor identity-config-v2-require-unique-email? :default coalton:False)
  (:challenge-capacity             :u32           :default 32)
  (:admission-limit                :u32           :default 32)
  (:crypto-workers                 :u32           :default 4)
  (:cookie-http-only               :bool          :accessor identity-config-v2-cookie-http-only? :default coalton:True)
  (:enable-durable-sessions        :bool          :accessor identity-config-v2-enable-durable-sessions? :default coalton:True)
  (:role-claim-type                :string        :default "")
  (:name-claim-type                :string        :default "")
  (:user-id-claim-type             :string        :default "")
  (:permission-claim-type          :string        :default ""))

(eff:def-record ScopedAccountItem (:prefix scoped-account :eq cl:t)
  (:id                 :string)
  (:username           :string)
  (:email              :string)
  (:email-confirmed    :bool :accessor scoped-account-email-confirmed?)
  (:two-factor-enabled :bool :accessor scoped-account-two-factor-enabled?))

(eff:def-record ScopedAccountsPage (:prefix scoped-accounts :eq cl:t)
  (:items       (:list ScopedAccountItem))
  (:has-next    :bool :accessor scoped-accounts-has-next?)
  (:next-cursor :string))

(eff:def-record ScopedRoleItem (:prefix scoped-role :eq cl:t)
  (:id   :string)
  (:name :string))

(eff:def-record ScopedRolesPage (:prefix scoped-roles :eq cl:t)
  (:items       (:list ScopedRoleItem))
  (:has-next    :bool :accessor scoped-roles-has-next?)
  (:next-cursor :string))

;; Sealed Workflow Outcome Records (raw constructors NOT exported!) -----------

(eff:def-record IdentityKeyringStatus (:prefix keyring-status :sealed cl:t :eq cl:t)
  (:active-key-id      :string)
  (:active-count       :u32)
  (:decrypt-only-count :u32)
  (:revoked-count      :u32)
  (:total-rotations    :u64))

(eff:def-record IdentityPending2fa (:prefix pending-2fa :sealed cl:t :eq cl:t)
  (:token :string))

(eff:def-record MfaEnrollment (:prefix mfa-enrollment :sealed cl:t :eq cl:t)
  (:shared-key     :string)
  (:recovery-codes (:list :string)))

(eff:def-record BearerTokens (:prefix bearer :sealed cl:t :eq cl:t)
  (:access-token  :string)
  (:refresh-token :string))

;; Pure Domain 21 ACL2 Kernel Adapters & Config Defaults ----------------------

(coalton-toplevel

  (declare %same-site->keyword (IdentitySameSite -> eff:RawVal))
  (define (%same-site->keyword ss)
    (match ss
      ((SameSiteLax)    (lisp (-> eff:RawVal) () :lax))
      ((SameSiteStrict) (lisp (-> eff:RawVal) () :strict))
      ((SameSiteNone)   (lisp (-> eff:RawVal) () :none))))

  (declare %key-state->code (IdentityKeyState -> U32))
  (define (%key-state->code st)
    (match st
      ((KeyPending)     (lisp (-> U32) () (fk:idw-key-pending)))
      ((KeyActive)      (lisp (-> U32) () (fk:idw-key-active)))
      ((KeyDecryptOnly) (lisp (-> U32) () (fk:idw-key-decrypt-only)))
      ((KeyRevoked)     (lisp (-> U32) () (fk:idw-key-revoked)))))

  (declare %login-outcome->code (IdentityLoginOutcome -> U32))
  (define (%login-outcome->code out)
    (match out
      ((LoginRejected)         (lisp (-> U32) () (fk:idw-login-rejected)))
      ((LoginPendingTwoFactor) (lisp (-> U32) () (fk:idw-login-pending-2fa)))
      ((LoginCompleted)        (lisp (-> U32) () (fk:idw-login-completed)))
      ((LoginLockedOut)        (lisp (-> U32) () (fk:idw-login-locked-out)))))

  (declare %code->login-outcome (U32 -> IdentityLoginOutcome))
  (define (%code->login-outcome code)
    (cond
      ((== code (lisp (-> U32) () (fk:idw-login-completed)))   LoginCompleted)
      ((== code (lisp (-> U32) () (fk:idw-login-pending-2fa))) LoginPendingTwoFactor)
      ((== code (lisp (-> U32) () (fk:idw-login-locked-out)))  LoginLockedOut)
      (True                                                    LoginRejected)))

  (declare %code->authority-decision (U32 -> IdentityAuthorityDecision))
  (define (%code->authority-decision code)
    (cond
      ((== code (lisp (-> U32) () (fk:idw-auth-allow)))                 AuthAllow)
      ((== code (lisp (-> U32) () (fk:idw-auth-missing-capability)))    AuthMissingCapability)
      ((== code (lisp (-> U32) () (fk:idw-auth-missing-grant)))         AuthMissingGrant)
      ((== code (lisp (-> U32) () (fk:idw-auth-stale-policy)))          AuthStalePolicy)
      ((== code (lisp (-> U32) () (fk:idw-auth-stale-concurrency)))     AuthStaleConcurrency)
      ((== code (lisp (-> U32) () (fk:idw-auth-missing-protected-req))) AuthMissingProtectedRequest)
      (True                                                             AuthStaleGrant)))

  (declare identity-ui-page-code (IdentityUiPage -> U32))
  (define (identity-ui-page-code page)
    (match page
      ((UiRegister)                (lisp (-> U32) () ffi:+mandrill-identity-ui-register+))
      ((UiLogin)                   (lisp (-> U32) () ffi:+mandrill-identity-ui-login+))
      ((UiLogout)                  (lisp (-> U32) () ffi:+mandrill-identity-ui-logout+))
      ((UiForgotPassword)          (lisp (-> U32) () ffi:+mandrill-identity-ui-forgot-password+))
      ((UiResetPassword)           (lisp (-> U32) () ffi:+mandrill-identity-ui-reset-password+))
      ((UiResendConfirmationEmail) (lisp (-> U32) () ffi:+mandrill-identity-ui-resend-confirmation-email+))
      ((UiConfirmEmail)            (lisp (-> U32) () ffi:+mandrill-identity-ui-confirm-email+))
      ((UiManageInfo)              (lisp (-> U32) () ffi:+mandrill-identity-ui-manage-info+))
      ((UiManageTwoFactor)         (lisp (-> U32) () ffi:+mandrill-identity-ui-manage-two-factor+))
      ((UiManagePasskeys)          (lisp (-> U32) () ffi:+mandrill-identity-ui-manage-passkeys+))
      ((UiManageExternalLogins)    (lisp (-> U32) () ffi:+mandrill-identity-ui-manage-external-logins+))
      ((UiManagePersonalData)      (lisp (-> U32) () ffi:+mandrill-identity-ui-manage-personal-data+))
      ((UiLockout)                 (lisp (-> U32) () ffi:+mandrill-identity-ui-lockout+))
      ((UiAccessDenied)            (lisp (-> U32) () ffi:+mandrill-identity-ui-access-denied+))))

  (declare default-identity-config (Void -> IdentityConfig))
  (define (default-identity-config)
    (identity-config))

  (declare default-identity-config-v2 (Void -> IdentityConfigV2))
  (define (default-identity-config-v2)
    (identity-config-v2))

  ;; Guard-verified Domain 21 Keyring, Login/MFA, Session, Authority, & Pagination Helpers

  (declare identity-key-state-valid? (U32 -> Boolean))
  (define (identity-key-state-valid? state-code)
    (lisp (-> Boolean) (state-code)
      (cl:if (fk:idw-key-state-valid-p state-code) coalton:True coalton:False)))

  (declare identity-key-can-encrypt? (IdentityKeyState * Boolean -> Boolean))
  (define (identity-key-can-encrypt? st expired?)
    (let ((code (%key-state->code st)))
      (lisp (-> Boolean) (code expired?)
        (cl:if (fk:idw-key-can-encrypt-p code expired?) coalton:True coalton:False))))

  (declare identity-key-can-decrypt? (IdentityKeyState * Boolean -> Boolean))
  (define (identity-key-can-decrypt? st expired?)
    (let ((code (%key-state->code st)))
      (lisp (-> Boolean) (code expired?)
        (cl:if (fk:idw-key-can-decrypt-p code expired?) coalton:True coalton:False))))

  (declare identity-key-transition-valid? (IdentityKeyState * IdentityKeyState -> Boolean))
  (define (identity-key-transition-valid? from-st to-st)
    (let ((fc (%key-state->code from-st))
          (tc (%key-state->code to-st)))
      (lisp (-> Boolean) (fc tc)
        (cl:if (fk:idw-key-transition-valid-p fc tc) coalton:True coalton:False))))

  (declare identity-login-step (Boolean * Boolean * Boolean -> IdentityLoginOutcome))
  (define (identity-login-step password-ok? locked-out? mfa-enabled?)
    (%code->login-outcome
     (lisp (-> U32) (password-ok? locked-out? mfa-enabled?)
       (fk:idw-login-step password-ok? locked-out? mfa-enabled?))))

  (declare identity-login-mints-session? (IdentityLoginOutcome -> Boolean))
  (define (identity-login-mints-session? outcome)
    (let ((code (%login-outcome->code outcome)))
      (lisp (-> Boolean) (code)
        (cl:if (fk:idw-login-mints-session-p code) coalton:True coalton:False))))

  (declare identity-mfa-complete-step (Boolean * Boolean -> IdentityLoginOutcome))
  (define (identity-mfa-complete-step has-pending-grant? factor-ok?)
    (%code->login-outcome
     (lisp (-> U32) (has-pending-grant? factor-ok?)
       (fk:idw-mfa-complete-step has-pending-grant? factor-ok?))))

  (declare identity-recovery-code-usable? (Boolean * Boolean -> Boolean))
  (define (identity-recovery-code-usable? exists? already-used?)
    (lisp (-> Boolean) (exists? already-used?)
      (cl:if (fk:idw-recovery-code-usable-p exists? already-used?) coalton:True coalton:False)))

  (declare identity-session-valid? (Boolean * Boolean * Boolean * Boolean -> Boolean))
  (define (identity-session-valid? exists? revoked? expired? stamp-matches?)
    (lisp (-> Boolean) (exists? revoked? expired? stamp-matches?)
      (cl:if (fk:idw-session-valid-p exists? revoked? expired? stamp-matches?) coalton:True coalton:False)))

  (declare identity-authority-decide
           (Boolean * Boolean * Boolean * Boolean * Boolean * Boolean -> IdentityAuthorityDecision))
  (define (identity-authority-decide
           cap-slot-present? has-grant? policy-rev-match?
           conc-stamp-match? has-protected-req? stamp-match?)
    (%code->authority-decision
     (lisp (-> U32) (cap-slot-present? has-grant? policy-rev-match?
                     conc-stamp-match? has-protected-req? stamp-match?)
       (fk:idw-authority-decide cap-slot-present? has-grant? policy-rev-match?
                                conc-stamp-match? has-protected-req? stamp-match?))))

  (declare identity-page-limit-valid? (U32 -> Boolean))
  (define (identity-page-limit-valid? limit)
    (lisp (-> Boolean) (limit)
      (cl:if (fk:idw-page-limit-valid-p limit) coalton:True coalton:False)))

  (declare identity-scoped-record-emitted? (Boolean * Boolean -> Boolean))
  (define (identity-scoped-record-emitted? decide-ok? record-allowed?)
    (lisp (-> Boolean) (decide-ok? record-allowed?)
      (cl:if (fk:idw-scoped-record-emitted-p decide-ok? record-allowed?) coalton:True coalton:False)))

  ;; Fail-closed Domain 8 + Domain 21 V1 / V2 config validators

  (declare validate-identity-config (IdentityConfig -> (Result IdentityError IdentityConfig)))
  (define (validate-identity-config cfg)
    (let ((auth   (identity-config-auth-cookie cfg))
          (flash  (identity-config-flash-cookie cfg))
          (path   (identity-config-cookie-path cfg))
          (sec    (identity-config-cookie-secure? cfg))
          (ss-kw  (%same-site->keyword (identity-config-same-site cfg)))
          (ttl    (identity-config-session-ttl-secs cfg))
          (rwin   (identity-config-recent-auth-window-secs cfg))
          (pbkdf2 (identity-config-pbkdf2-iterations cfg)))
      (let ((ok? (lisp (-> Boolean) (auth flash path sec ss-kw ttl rwin pbkdf2)
                   (cl:if (cl:eq (cl:first (fk:validate-identity-policy-config
                                            auth flash path sec ss-kw ttl rwin pbkdf2))
                                 :ok)
                          coalton:True
                          coalton:False))))
        (if ok?
            (Ok cfg)
            (Err (IdentityInvalidConfig "identity-config rejected by ACL2 Domain 8 policy kernel"))))))

  (declare validate-identity-config-v2 (IdentityConfigV2 -> (Result IdentityError IdentityConfigV2)))
  (define (validate-identity-config-v2 cfg)
    (let ((base-ok? (match (validate-identity-config (identity-config-v2-base cfg))
                      ((Ok _) True)
                      ((Err _) False)))
          (min-len   (identity-config-v2-password-min-length cfg))
          (req-uniq  (identity-config-v2-password-required-unique-chars cfg))
          (max-fail  (identity-config-v2-lockout-max-failed-attempts cfg))
          (lock-secs (identity-config-v2-lockout-default-secs cfg))
          (chal-cap  (identity-config-v2-challenge-capacity cfg))
          (adm-lim   (identity-config-v2-admission-limit cfg))
          (workers   (identity-config-v2-crypto-workers cfg)))
      (cond
        ((not (lisp (-> Boolean) (min-len req-uniq)
                (cl:if (fk:idw-validate-password-options-p min-len req-uniq)
                       coalton:True coalton:False)))
         (Err (IdentityInvalidConfig "identity-config-v2: invalid password options (ACL2 Domain 21)")))
        ((not (lisp (-> Boolean) (max-fail lock-secs)
                (cl:if (fk:idw-validate-lockout-options-p max-fail lock-secs)
                       coalton:True coalton:False)))
         (Err (IdentityInvalidConfig "identity-config-v2: invalid lockout options (ACL2 Domain 21)")))
        ((not (lisp (-> Boolean) (chal-cap adm-lim workers)
                (cl:if (fk:idw-validate-storage-grant-policy-p chal-cap adm-lim workers)
                       coalton:True coalton:False)))
         (Err (IdentityInvalidConfig "identity-config-v2: invalid storage/grant policy capacities (ACL2 Domain 21)")))
        ((not (lisp (-> Boolean) (base-ok? min-len req-uniq max-fail lock-secs chal-cap adm-lim workers)
                (cl:if (fk:idw-validate-config-v2-p
                        base-ok? min-len req-uniq max-fail lock-secs chal-cap adm-lim workers)
                       coalton:True coalton:False)))
         (Err (IdentityInvalidConfig "identity-config-v2: rejected by ACL2 Domain 8 + 21 validator")))
        (True (Ok cfg)))))

  ;; V1 & V2 Store Initialization Effects -------------------------------------

  (declare identity-init-with-config
           ((eff:HasIdentity :r) => sql:SqlPool * eff:Octets * IdentityConfig -> (eff:Effect :r IdentityError Unit)))
  (define (identity-init-with-config pool cookie-key cfg)
    (do
      (eff:require (>= (eff:octets-length cookie-key)
                       (lisp (-> UFix) () +min-signing-key-bytes+))
                   (IdentityInvalidConfig "identity-init-with-config: cookie-key must be >= 32 bytes"))
      (validated <- (eff:eff-from-result (validate-identity-config cfg)))
      (let pool-id = (sql:sql-pool-id pool))
      (let auth   = (identity-config-auth-cookie validated))
      (let flash  = (identity-config-flash-cookie validated))
      (let path   = (identity-config-cookie-path validated))
      (let ttl    = (identity-config-session-ttl-secs validated))
      (let rwin   = (identity-config-recent-auth-window-secs validated))
      (let pbkdf2 = (identity-config-pbkdf2-iterations validated))
      (let ss-kw  = (%same-site->keyword (identity-config-same-site validated)))
      (let sec    = (identity-config-cookie-secure? validated))
      (let lock   = (identity-config-lockout-on-failure? validated))
      (%id-ffi "identity-init-with-config"
        (fn (rt-raw)
          (lisp (-> (Result I32 Unit))
                (rt-raw pool-id cookie-key auth flash path ttl rwin pbkdf2 ss-kw sec lock)
            (rt:ffi-status
             (ffi:identity-init-with-config
              rt-raw pool-id cookie-key
              :auth-cookie auth :flash-cookie flash :cookie-path path
              :session-ttl-secs ttl :recent-auth-window-secs rwin
              :pbkdf2-iterations pbkdf2 :same-site ss-kw
              :cookie-secure sec :lockout-on-failure lock)))))))

  (declare identity-init-with-config-v2
           ((eff:HasIdentity :r) => sql:SqlPool * eff:Octets * IdentityConfigV2 -> (eff:Effect :r IdentityError Unit)))
  (define (identity-init-with-config-v2 pool cookie-key cfg-v2)
    (do
      (eff:require (>= (eff:octets-length cookie-key)
                       (lisp (-> UFix) () +min-signing-key-bytes+))
                   (IdentityInvalidConfig "identity-init-with-config-v2: cookie-key must be >= 32 bytes"))
      (validated <- (eff:eff-from-result (validate-identity-config-v2 cfg-v2)))
      (let pool-id = (sql:sql-pool-id pool))
      (let base = (identity-config-v2-base validated))
      (let auth   = (identity-config-auth-cookie base))
      (let flash  = (identity-config-flash-cookie base))
      (let path   = (identity-config-cookie-path base))
      (let ttl    = (identity-config-session-ttl-secs base))
      (let rwin   = (identity-config-recent-auth-window-secs base))
      (let pbkdf2 = (identity-config-pbkdf2-iterations base))
      (let ss-kw  = (%same-site->keyword (identity-config-same-site base)))
      (let sec    = (identity-config-cookie-secure? base))
      (let lock   = (identity-config-lockout-on-failure? base))
      (let pw-min    = (identity-config-v2-password-min-length validated))
      (let pw-digit  = (identity-config-v2-password-require-digit? validated))
      (let pw-lower  = (identity-config-v2-password-require-lower? validated))
      (let pw-upper  = (identity-config-v2-password-require-upper? validated))
      (let pw-sym    = (identity-config-v2-password-require-non-alnum? validated))
      (let pw-uniq   = (identity-config-v2-password-required-unique-chars validated))
      (let lo-max    = (identity-config-v2-lockout-max-failed-attempts validated))
      (let lo-new    = (identity-config-v2-lockout-allowed-for-new-users? validated))
      (let lo-secs   = (identity-config-v2-lockout-default-secs validated))
      (let req-em    = (identity-config-v2-require-confirmed-email? validated))
      (let req-ph    = (identity-config-v2-require-confirmed-phone? validated))
      (let uniq-em   = (identity-config-v2-require-unique-email? validated))
      (let chal-cap  = (identity-config-v2-challenge-capacity validated))
      (let adm-lim   = (identity-config-v2-admission-limit validated))
      (let workers   = (identity-config-v2-crypto-workers validated))
      (let http-only = (identity-config-v2-cookie-http-only? validated))
      (let durable   = (identity-config-v2-enable-durable-sessions? validated))
      (let rc        = (identity-config-v2-role-claim-type validated))
      (let nc        = (identity-config-v2-name-claim-type validated))
      (let uc        = (identity-config-v2-user-id-claim-type validated))
      (let pc        = (identity-config-v2-permission-claim-type validated))
      (%id-ffi "identity-init-with-config-v2"
        (fn (rt-raw)
          (lisp (-> (Result I32 Unit))
                (rt-raw pool-id cookie-key auth flash path ttl rwin pbkdf2 ss-kw sec lock
                 pw-min pw-digit pw-lower pw-upper pw-sym pw-uniq
                 lo-max lo-new lo-secs req-em req-ph uniq-em
                 chal-cap adm-lim workers http-only durable rc nc uc pc)
            (cl:let ((ffi-cfg (ffi:make-identity-config-v2
                               :auth-cookie auth :flash-cookie flash :cookie-path path
                               :session-ttl-secs ttl :recent-auth-window-secs rwin
                               :pbkdf2-iterations pbkdf2 :same-site ss-kw
                               :cookie-secure sec :lockout-on-failure lock
                               :password-min-length pw-min
                               :password-require-digit pw-digit
                               :password-require-lower pw-lower
                               :password-require-upper pw-upper
                               :password-require-non-alnum pw-sym
                               :password-required-unique-chars pw-uniq
                               :lockout-max-failed-attempts lo-max
                               :lockout-allowed-for-new-users lo-new
                               :lockout-default-secs lo-secs
                               :require-confirmed-email req-em
                               :require-confirmed-phone req-ph
                               :require-unique-email uniq-em
                               :challenge-capacity chal-cap
                               :admission-limit adm-lim
                               :crypto-workers workers
                               :cookie-http-only http-only
                               :enable-durable-sessions durable
                               :role-claim-type rc
                               :name-claim-type nc
                               :user-id-claim-type uc
                               :permission-claim-type pc)))
              (rt:ffi-status
               (ffi:identity-init-with-config-v2 rt-raw pool-id cookie-key ffi-cfg))))))))

  ;; Retained Outcome Cookie & Pending 2FA Extraction -------------------------

  (declare identity-auth-outcome-cookie
           ((eff:HasIdentity :r) => U64 -> (eff:Effect :r IdentityError String)))
  (define (identity-auth-outcome-cookie outcome-id)
    (%id-ffi "identity-auth-outcome-cookie"
      (fn (rt-raw)
        (lisp (-> (Result I32 String)) (rt-raw outcome-id)
          (rt:ffi-result (ffi:identity-auth-outcome-cookie rt-raw outcome-id))))))

  (declare identity-auth-outcome-pending-2fa
           ((eff:HasIdentity :r) => U64 -> (eff:Effect :r IdentityError (Optional IdentityPending2fa))))
  (define (identity-auth-outcome-pending-2fa outcome-id)
    (%id-ffi "identity-auth-outcome-pending-2fa"
      (fn (rt-raw)
        (let ((mk (fn (tok) (%IdentityPending2fa tok))))
          (lisp (-> (Result I32 (Optional IdentityPending2fa))) (rt-raw outcome-id mk)
            (cl:multiple-value-bind (st pending-p tok)
                (ffi:identity-auth-outcome-pending-2fa rt-raw outcome-id)
              (cl:if (cl:zerop st)
                     (rt:make-result-ok
                      (cl:if (cl:and pending-p tok (cl:plusp (cl:length tok)))
                             (coalton-prelude:Some (coalton:call-coalton-function mk tok))
                             coalton-prelude:None))
                     (rt:make-result-err st))))))))

  ;; Keyring Management & Encryption ------------------------------------------

  (declare identity-keyring-rotate
           ((eff:HasIdentity :r) => Void -> (eff:Effect :r IdentityError String)))
  (define (identity-keyring-rotate)
    (%id-ffi "identity-keyring-rotate"
      (fn (rt-raw)
        (lisp (-> (Result I32 String)) (rt-raw)
          (rt:ffi-result (ffi:identity-keyring-rotate rt-raw))))))

  (declare identity-keyring-status
           ((eff:HasIdentity :r) => Void -> (eff:Effect :r IdentityError IdentityKeyringStatus)))
  (define (identity-keyring-status)
    (%id-ffi "identity-keyring-status"
      (fn (rt-raw)
        (let ((mk %IdentityKeyringStatus))
          (lisp (-> (Result I32 IdentityKeyringStatus)) (rt-raw mk)
            (cl:multiple-value-bind (st ks)
                (ffi:identity-keyring-status rt-raw)
              (cl:if (cl:zerop st)
                     (rt:make-result-ok
                      (coalton:call-coalton-function
                       mk
                       (ffi:identity-keyring-status-active-key-id ks)
                       (ffi:identity-keyring-status-active-count ks)
                       (ffi:identity-keyring-status-decrypt-only-count ks)
                       (ffi:identity-keyring-status-revoked-count ks)
                       (ffi:identity-keyring-status-total-rotations ks)))
                     (rt:make-result-err st))))))))

  ;; MFA Enrollment & Scoped Pagination Effects -------------------------------

  (declare identity-mfa-enable-totp
           ((eff:HasIdentity :r) => String -> (eff:Effect :r IdentityError MfaEnrollment)))
  (define (identity-mfa-enable-totp cookie)
    (do
      (eff:require-non-empty cookie (IdentityUnauthorized "identity-mfa-enable-totp: cookie is empty"))
      (%id-ffi "identity-mfa-enable-totp"
        (fn (rt-raw)
          (let ((mk (fn (sk codes-nl) (%MfaEnrollment sk (%split-non-empty-lines codes-nl)))))
            (lisp (-> (Result I32 MfaEnrollment)) (rt-raw cookie mk)
              (cl:multiple-value-bind (st sk codes-nl)
                  (ffi:identity-mfa-enable-totp rt-raw cookie)
                (cl:if (cl:zerop st)
                       (rt:make-result-ok
                        (coalton:call-coalton-function mk (cl:or sk "") (cl:or codes-nl "")))
                       (rt:make-result-err st)))))))))

  (declare identity-mfa-verify-totp
           ((eff:HasIdentity :r) => IdentityPending2fa * String -> (eff:Effect :r IdentityError String)))
  (define (identity-mfa-verify-totp pending code)
    (do
      (eff:require-non-empty (pending-2fa-token pending)
                             (IdentityInvalidArg "identity-mfa-verify-totp: empty pending token"))
      (eff:require-non-empty code (IdentityInvalidArg "identity-mfa-verify-totp: empty TOTP code"))
      (let tok = (pending-2fa-token pending))
      (%id-ffi "identity-mfa-verify-totp"
        (fn (rt-raw)
          (lisp (-> (Result I32 String)) (rt-raw tok code)
            (rt:ffi-result (ffi:identity-mfa-verify-totp rt-raw tok code)))))))

  (declare identity-mfa-consume-recovery-code
           ((eff:HasIdentity :r) => IdentityPending2fa * String -> (eff:Effect :r IdentityError String)))
  (define (identity-mfa-consume-recovery-code pending recovery-code)
    (do
      (eff:require-non-empty (pending-2fa-token pending)
                             (IdentityInvalidArg "identity-mfa-consume-recovery-code: empty pending token"))
      (eff:require-non-empty recovery-code
                             (IdentityInvalidArg "identity-mfa-consume-recovery-code: empty recovery code"))
      (let tok = (pending-2fa-token pending))
      (%id-ffi "identity-mfa-consume-recovery-code"
        (fn (rt-raw)
          (lisp (-> (Result I32 String)) (rt-raw tok recovery-code)
            (rt:ffi-result (ffi:identity-mfa-consume-recovery-code rt-raw tok recovery-code)))))))

  (declare identity-bearer-issue
           ((eff:HasIdentity :r) => String * String -> (eff:Effect :r IdentityError BearerTokens)))
  (define (identity-bearer-issue username password)
    (do
      (eff:require-non-empty username (IdentityUnauthorized "identity-bearer-issue: empty username"))
      (eff:require-non-empty password (IdentityUnauthorized "identity-bearer-issue: empty password"))
      (%id-ffi "identity-bearer-issue"
        (fn (rt-raw)
          (let ((mk %BearerTokens))
            (lisp (-> (Result I32 BearerTokens)) (rt-raw username password mk)
              (cl:multiple-value-bind (st access refresh)
                  (ffi:identity-bearer-issue rt-raw username password)
                (cl:if (cl:zerop st)
                       (rt:make-result-ok
                        (coalton:call-coalton-function mk (cl:or access "") (cl:or refresh "")))
                       (rt:make-result-err st)))))))))

  (declare identity-bearer-refresh
           ((eff:HasIdentity :r) => String -> (eff:Effect :r IdentityError BearerTokens)))
  (define (identity-bearer-refresh refresh-token)
    (do
      (eff:require-non-empty refresh-token (IdentityUnauthorized "identity-bearer-refresh: empty refresh token"))
      (%id-ffi "identity-bearer-refresh"
        (fn (rt-raw)
          (let ((mk %BearerTokens))
            (lisp (-> (Result I32 BearerTokens)) (rt-raw refresh-token mk)
              (cl:multiple-value-bind (st access next-refresh)
                  (ffi:identity-bearer-refresh rt-raw refresh-token)
                (cl:if (cl:zerop st)
                       (rt:make-result-ok
                        (coalton:call-coalton-function mk (cl:or access "") (cl:or next-refresh "")))
                       (rt:make-result-err st)))))))))

  (declare identity-accounts-page-scoped
           ((eff:HasIdentity :r) => String * String * U32 * String -> (eff:Effect :r IdentityError ScopedAccountsPage)))
  (define (identity-accounts-page-scoped actor-cookie after-cursor limit required-perm)
    (do
      (eff:require-non-empty actor-cookie (IdentityUnauthorized "identity-accounts-page-scoped: empty cookie"))
      (eff:require (identity-page-limit-valid? limit)
                   (IdentityInvalidArg "identity-accounts-page-scoped: limit must be in 1..=200 (ACL2 Domain 21)"))
      (%id-ffi "identity-accounts-page-scoped"
        (fn (rt-raw)
          (let ((mk-item ScopedAccountItem)
                (mk-page ScopedAccountsPage))
            (lisp (-> (Result I32 ScopedAccountsPage))
                  (rt-raw actor-cookie after-cursor limit required-perm mk-item mk-page)
              (cl:multiple-value-bind (st page)
                  (ffi:identity-accounts-page-scoped rt-raw actor-cookie after-cursor limit required-perm)
                (cl:if (cl:zerop st)
                       (rt:make-result-ok
                        (coalton:call-coalton-function
                         mk-page
                         (cl:mapcar (cl:lambda (it)
                                      (coalton:call-coalton-function
                                       mk-item
                                       (ffi:scoped-account-item-id it)
                                       (ffi:scoped-account-item-user-name it)
                                       (ffi:scoped-account-item-email it)
                                       (cl:if (ffi:scoped-account-item-email-confirmed-p it)
                                              coalton:True coalton:False)
                                       (cl:if (ffi:scoped-account-item-two-factor-enabled-p it)
                                              coalton:True coalton:False)))
                                    (ffi:scoped-accounts-page-items page))
                         (cl:if (ffi:scoped-accounts-page-has-next-p page)
                                coalton:True coalton:False)
                         (ffi:scoped-accounts-page-next-cursor page)))
                       (rt:make-result-err st)))))))))

  (declare identity-roles-page-scoped
           ((eff:HasIdentity :r) => String * String * U32 * String -> (eff:Effect :r IdentityError ScopedRolesPage)))
  (define (identity-roles-page-scoped actor-cookie after-cursor limit required-perm)
    (do
      (eff:require-non-empty actor-cookie (IdentityUnauthorized "identity-roles-page-scoped: empty cookie"))
      (eff:require (identity-page-limit-valid? limit)
                   (IdentityInvalidArg "identity-roles-page-scoped: limit must be in 1..=200 (ACL2 Domain 21)"))
      (%id-ffi "identity-roles-page-scoped"
        (fn (rt-raw)
          (let ((mk-item ScopedRoleItem)
                (mk-page ScopedRolesPage))
            (lisp (-> (Result I32 ScopedRolesPage))
                  (rt-raw actor-cookie after-cursor limit required-perm mk-item mk-page)
              (cl:multiple-value-bind (st page)
                  (ffi:identity-roles-page-scoped rt-raw actor-cookie after-cursor limit required-perm)
                (cl:if (cl:zerop st)
                       (rt:make-result-ok
                        (coalton:call-coalton-function
                         mk-page
                         (cl:mapcar (cl:lambda (it)
                                      (coalton:call-coalton-function
                                       mk-item
                                       (ffi:scoped-role-item-id it)
                                       (ffi:scoped-role-item-name it)))
                                    (ffi:scoped-roles-page-items page))
                         (cl:if (ffi:scoped-roles-page-has-next-p page)
                                coalton:True coalton:False)
                         (ffi:scoped-roles-page-next-cursor page)))
                       (rt:make-result-err st)))))))))

  (declare identity-render-ui-page
           ((eff:HasIdentity :r) => IdentityUiPage * String * String -> (eff:Effect :r IdentityError String)))
  (define (identity-render-ui-page page csrf-token message)
    (let ((code (identity-ui-page-code page)))
      (%id-ffi "identity-render-ui-page"
        (fn (rt-raw)
          (lisp (-> (Result I32 String)) (rt-raw code csrf-token message)
            (rt:ffi-result (ffi:identity-render-ui-page rt-raw code csrf-token message))))))))

;; Remaining Direct `def-ffi-effect` Phase R14 Operations ---------------------

(eff:def-ffi-effect identity-keyring-revoke ((key-id String) -> Unit)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-keyring-revoke" :status t
  :validate ((eff:require-non-empty key-id (IdentityInvalidArg "identity-keyring-revoke: key-id must not be empty")))
  :lisp (ffi:identity-keyring-revoke rt-raw key-id))

(eff:def-ffi-effect identity-keyring-protect ((plaintext eff:Octets) -> String)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-keyring-protect"
  :lisp (ffi:identity-keyring-protect rt-raw plaintext))

(eff:def-ffi-effect identity-keyring-unprotect ((ciphertext String) -> eff:Octets)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-keyring-unprotect"
  :validate ((eff:require-non-empty ciphertext (IdentityInvalidArg "identity-keyring-unprotect: ciphertext must not be empty")))
  :lisp (ffi:identity-keyring-unprotect rt-raw ciphertext))

(eff:def-ffi-effect identity-change-password ((cookie String) (old-pw String) (new-pw String) -> Unit)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-change-password" :status t
  :validate ((eff:require-non-empty cookie (IdentityUnauthorized "identity-change-password: cookie is empty"))
             (eff:require-non-empty old-pw (IdentityInvalidArg "identity-change-password: old-pw must not be empty"))
             (eff:require-non-empty new-pw (IdentityInvalidArg "identity-change-password: new-pw must not be empty")))
  :lisp (ffi:identity-change-password rt-raw cookie old-pw new-pw))

(eff:def-ffi-effect identity-generate-email-token ((user-id IdentityUserId) -> String)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-generate-email-token"
  :validate ((eff:require-non-empty (identity-user-id-raw user-id) (IdentityInvalidArg "identity-generate-email-token: user-id must not be empty")))
  :let-binds ((uid-str (identity-user-id-raw user-id)))
  :lisp (ffi:identity-generate-email-token rt-raw uid-str))

(eff:def-ffi-effect identity-confirm-email ((user-id IdentityUserId) (token String) -> Unit)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-confirm-email" :status t
  :validate ((eff:require-non-empty (identity-user-id-raw user-id) (IdentityInvalidArg "identity-confirm-email: user-id must not be empty"))
             (eff:require-non-empty token (IdentityInvalidArg "identity-confirm-email: token must not be empty")))
  :let-binds ((uid-str (identity-user-id-raw user-id)))
  :lisp (ffi:identity-confirm-email rt-raw uid-str token))

(eff:def-ffi-effect identity-passkey-login-options ((username String) -> String)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-passkey-login-options"
  :lisp (ffi:identity-passkey-login-options rt-raw username))

(eff:def-ffi-effect identity-passkey-login ((assertion-json String) -> String)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-passkey-login"
  :validate ((eff:require-non-empty assertion-json (IdentityInvalidArg "identity-passkey-login: assertion-json must not be empty")))
  :lisp (ffi:identity-passkey-login rt-raw assertion-json))

(eff:def-ffi-effect identity-external-login ((provider String) (provider-key String) (email String) -> String)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-external-login"
  :validate ((eff:require-non-empty provider (IdentityInvalidArg "identity-external-login: provider must not be empty"))
             (eff:require-non-empty provider-key (IdentityInvalidArg "identity-external-login: provider-key must not be empty"))
             (eff:require-non-empty email (IdentityInvalidArg "identity-external-login: email must not be empty")))
  :lisp (ffi:identity-external-login rt-raw provider provider-key email))

(eff:def-ffi-effect identity-bearer-logout ((refresh-token String) -> Unit)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-bearer-logout" :status t
  :validate ((eff:require-non-empty refresh-token (IdentityInvalidArg "identity-bearer-logout: refresh-token must not be empty")))
  :lisp (ffi:identity-bearer-logout rt-raw refresh-token))

(eff:def-ffi-effect identity-personal-data-job ((cookie String) -> String)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-personal-data-job"
  :validate ((eff:require-non-empty cookie (IdentityUnauthorized "identity-personal-data-job: cookie is empty")))
  :lisp (ffi:identity-personal-data-job rt-raw cookie))
