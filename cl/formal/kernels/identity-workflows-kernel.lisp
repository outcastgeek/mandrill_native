;;;; cl/formal/kernels/identity-workflows-kernel.lisp
;;;;
;;;; Domain 21: Guard-verified pure ANSI-CL `crates/effect_server_identity`
;;;; workflow, keyring lifecycle, MFA/recovery-code, durable session/stamp,
;;;; IdentityAuthority capability-fence, and scoped pagination kernel
;;;; (extending Domain 8 `identity-policy-kernel.lisp`).
;;;;
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; compiled natively in SBCL via `cl/formal/mandrill-formal-kernels.asd` with
;;;; ZERO ACL2 runtime packages loaded.

(in-package "MANDRILL-FORMAL-KERNELS")

;;; ===========================================================================
;;; 1. Domain 21 Constants (1:1 with `crates/effect_server_identity` & runtime)
;;; ===========================================================================

;;; Key lifecycle states

(defun idw-key-pending ()
  "Key lifecycle state tag for `Pending` (`0`)."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun idw-key-active ()
  "Key lifecycle state tag for `Active` (`1`)."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun idw-key-decrypt-only ()
  "Key lifecycle state tag for `DecryptOnly` (`2`)."
  (declare (xargs :guard t :verify-guards t))
  2)

(defun idw-key-revoked ()
  "Key lifecycle state tag for `Revoked` (`3`, terminal)."
  (declare (xargs :guard t :verify-guards t))
  3)

;;; Login outcome tags

(defun idw-login-rejected ()
  "Login outcome tag for `Rejected` (`0`)."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun idw-login-pending-2fa ()
  "Login outcome tag for `PendingTwoFactor` (`1`)."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun idw-login-completed ()
  "Login outcome tag for `Completed` (`2`, sole outcome permitted to mint a session)."
  (declare (xargs :guard t :verify-guards t))
  2)

(defun idw-login-locked-out ()
  "Login outcome tag for `LockedOut` (`3`)."
  (declare (xargs :guard t :verify-guards t))
  3)

;;; IdentityAuthority decision codes

(defun idw-auth-allow ()
  "IdentityAuthority decision code: `Allow` (`0`)."
  (declare (xargs :guard t :verify-guards t))
  0)

(defun idw-auth-missing-capability ()
  "IdentityAuthority decision code: `MissingCapability` (`1`)."
  (declare (xargs :guard t :verify-guards t))
  1)

(defun idw-auth-missing-grant ()
  "IdentityAuthority decision code: `MissingGrant` (`2`)."
  (declare (xargs :guard t :verify-guards t))
  2)

(defun idw-auth-stale-policy ()
  "IdentityAuthority decision code: `StalePolicy` (`3`)."
  (declare (xargs :guard t :verify-guards t))
  3)

(defun idw-auth-stale-concurrency ()
  "IdentityAuthority decision code: `StaleConcurrency` (`4`)."
  (declare (xargs :guard t :verify-guards t))
  4)

(defun idw-auth-missing-protected-req ()
  "IdentityAuthority decision code: `MissingProtectedRequest` (`5`)."
  (declare (xargs :guard t :verify-guards t))
  5)

(defun idw-auth-stale-grant ()
  "IdentityAuthority decision code: `StaleGrant` (`6`)."
  (declare (xargs :guard t :verify-guards t))
  6)

;;; Password & pagination bounds

(defun idw-min-password-len ()
  "Minimum permitted password length policy floor (`6`)."
  (declare (xargs :guard t :verify-guards t))
  6)

(defun idw-max-page-limit ()
  "Maximum permitted page limit for scoped account/role queries (`200`)."
  (declare (xargs :guard t :verify-guards t))
  200)

;;; ===========================================================================
;;; 2. Guard-Verified Executable Validators & Reducers
;;; ===========================================================================

(defun idw-validate-password-options-p (min-len req-unique)
  "Valid password options iff `min-len >= 6` and `1 <= req-unique <= min-len`."
  (declare (xargs :guard t :verify-guards t))
  (and (natp min-len)
       (>= min-len (idw-min-password-len))
       (natp req-unique)
       (>= req-unique 1)
       (<= req-unique min-len)))

(defun idw-validate-lockout-options-p (max-failed lockout-secs)
  "Valid lockout options iff both `max-failed` and `lockout-secs` are positive integers."
  (declare (xargs :guard t :verify-guards t))
  (and (posp max-failed)
       (posp lockout-secs)))

(defun idw-validate-storage-grant-policy-p (challenge-cap admission-limit crypto-workers)
  "Valid storage/grant capacity policy iff `challenge-cap`, `admission-limit`, and `crypto-workers` are all positive integers."
  (declare (xargs :guard t :verify-guards t))
  (and (posp challenge-cap)
       (posp admission-limit)
       (posp crypto-workers)))

(defun idw-validate-config-v2-p
    (base-valid-p min-len req-unique max-failed lockout-secs
     challenge-cap admission-limit crypto-workers)
  "Fail-closed `NativeIdentityOptions` V2 validator combining base Domain 8 validity with password, lockout, and storage/grant policy invariants."
  (declare (xargs :guard t :verify-guards t))
  (and (booleanp base-valid-p)
       base-valid-p
       (idw-validate-password-options-p min-len req-unique)
       (idw-validate-lockout-options-p max-failed lockout-secs)
       (idw-validate-storage-grant-policy-p
        challenge-cap admission-limit crypto-workers)))

(defun idw-key-state-valid-p (key-state)
  "True iff `key-state` is one of `{Pending(0), Active(1), DecryptOnly(2), Revoked(3)}`."
  (declare (xargs :guard t :verify-guards t))
  (or (eql key-state (idw-key-pending))
      (eql key-state (idw-key-active))
      (eql key-state (idw-key-decrypt-only))
      (eql key-state (idw-key-revoked))))

(defun idw-key-can-encrypt-p (key-state expired-p)
  "True iff a key may encrypt: ONLY non-expired `Active (1)` keys."
  (declare (xargs :guard t :verify-guards t))
  (and (eql key-state (idw-key-active))
       (not expired-p)))

(defun idw-key-can-decrypt-p (key-state expired-p)
  "True iff a key may decrypt: ONLY non-expired `Active (1)` or `DecryptOnly (2)` keys."
  (declare (xargs :guard t :verify-guards t))
  (and (or (eql key-state (idw-key-active))
           (eql key-state (idw-key-decrypt-only)))
       (not expired-p)))

(defun idw-key-transition-valid-p (from-state to-state)
  "Monotonic key lifecycle transitions: `Pending->Active|Revoked`, `Active->DecryptOnly|Revoked`, `DecryptOnly->Revoked`; `Revoked` is terminal."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((eql from-state (idw-key-pending))
     (or (eql to-state (idw-key-active))
         (eql to-state (idw-key-revoked))))
    ((eql from-state (idw-key-active))
     (or (eql to-state (idw-key-decrypt-only))
         (eql to-state (idw-key-revoked))))
    ((eql from-state (idw-key-decrypt-only))
     (eql to-state (idw-key-revoked)))
    (t nil)))

(defun idw-login-step (password-ok-p locked-out-p mfa-enabled-p)
  "Primary password login decision: `LockedOut (3)` > `Rejected (0)` > `PendingTwoFactor (1)` > `Completed (2)`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    (locked-out-p        (idw-login-locked-out))
    ((not password-ok-p) (idw-login-rejected))
    (mfa-enabled-p       (idw-login-pending-2fa))
    (t                   (idw-login-completed))))

(defun idw-login-mints-session-p (outcome)
  "True iff `outcome` is permitted to mint a session / `SelfGrant`: ONLY `Completed (2)`."
  (declare (xargs :guard t :verify-guards t))
  (eql outcome (idw-login-completed)))

(defun idw-mfa-complete-step (has-pending-grant-p factor-ok-p)
  "MFA step-up completion: returns `Completed (2)` iff both a valid `PendingLoginGrant` and verified second factor are present; otherwise `Rejected (0)`."
  (declare (xargs :guard t :verify-guards t))
  (if (and has-pending-grant-p factor-ok-p)
      (idw-login-completed)
      (idw-login-rejected)))

(defun idw-recovery-code-usable-p (code-exists-p code-already-used-p)
  "True iff recovery code exists in user's provisioned set and has NOT already been used."
  (declare (xargs :guard t :verify-guards t))
  (if (and code-exists-p (not code-already-used-p))
      t
      nil))

(defun idw-session-valid-p (session-exists-p session-revoked-p expired-p stamp-matches-p)
  "True iff durable session exists, is not revoked, is not expired, and matches the user's current security stamp."
  (declare (xargs :guard t :verify-guards t))
  (if (and session-exists-p
           (not session-revoked-p)
           (not expired-p)
           stamp-matches-p)
      t
      nil))

(defun idw-authority-decide
    (cap-slot-present-p has-grant-p policy-rev-match-p
     conc-stamp-match-p has-protected-req-p stamp-match-p)
  "Fail-closed `IdentityAuthority` capability-fence and mutation-guard decision:
1. Missing capability slot -> `MissingCapability (1)`
2. Stale security stamp -> `StaleGrant (6)`
3. Missing PermissionGrant/RoleGrant -> `MissingGrant (2)`
4. Stale policy_revision -> `StalePolicy (3)`
5. Stale ConcurrencyStamp -> `StaleConcurrency (4)`
6. Missing ProtectedRequestGrant -> `MissingProtectedRequest (5)`
7. Otherwise -> `Allow (0)`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not cap-slot-present-p)  (idw-auth-missing-capability))
    ((not stamp-match-p)       (idw-auth-stale-grant))
    ((not has-grant-p)         (idw-auth-missing-grant))
    ((not policy-rev-match-p)  (idw-auth-stale-policy))
    ((not conc-stamp-match-p)  (idw-auth-stale-concurrency))
    ((not has-protected-req-p) (idw-auth-missing-protected-req))
    (t                         (idw-auth-allow))))

(defun idw-page-limit-valid-p (limit)
  "True iff pagination limit is within `1..200`."
  (declare (xargs :guard t :verify-guards t))
  (and (posp limit)
       (<= limit (idw-max-page-limit))))

(defun idw-scoped-record-emitted-p (decide-ok-p record-allowed-p)
  "True iff a scoped page query may emit a record: requires BOTH query-level authorization and per-record authorization."
  (declare (xargs :guard t :verify-guards t))
  (if (and decide-ok-p record-allowed-p)
      t
      nil))

(defun idw-prefix-at-p (s prefix idx)
  "True iff string `s` matches `prefix` starting at index `idx`."
  (declare (xargs :guard (and (stringp s) (stringp prefix)
                              (natp idx)
                              (<= idx (length prefix))
                              (<= (length prefix) (length s)))
                  :measure (nfix (- (length prefix) (nfix idx)))
                  :verify-guards t))
  (if (not (and (stringp s) (stringp prefix) (natp idx)
                (< idx (length prefix)) (< idx (length s))))
      t
      (and (equal (char s idx) (char prefix idx))
           (idw-prefix-at-p s prefix (+ idx 1)))))

(defun idw-starts-with-p (s prefix)
  "True iff string `s` begins with `prefix`."
  (declare (xargs :guard (and (stringp s) (stringp prefix)) :verify-guards t))
  (if (and (<= (length prefix) (length s))
           (idw-prefix-at-p s prefix 0))
      t
      nil))

(defun idw-passkey-origin-valid-p (origin)
  "True iff `origin` is a string starting with `https://`, `http://localhost`, or `http://127.0.0.1`."
  (declare (xargs :guard t :verify-guards t))
  (if (and (stringp origin)
           (or (idw-starts-with-p origin "https://")
               (idw-starts-with-p origin "http://localhost")
               (idw-starts-with-p origin "http://127.0.0.1")))
      t
      nil))

(defun idw-passkey-origins-valid-p (origins)
  "True iff `origins` is a proper list where every element satisfies `idw-passkey-origin-valid-p`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((atom origins) (null origins))
    (t (and (idw-passkey-origin-valid-p (car origins))
            (idw-passkey-origins-valid-p (cdr origins))))))

(defun idw-validate-passkey-rp-p (rp-id rp-name origins)
  "Fail-closed WebAuthn Passkey RP validator: non-empty `rp-id`, non-empty `rp-name`, and non-empty `origins` list where every origin starts with `https://`, `http://localhost`, or `http://127.0.0.1`."
  (declare (xargs :guard t :verify-guards t))
  (if (and (stringp rp-id)
           (> (length rp-id) 0)
           (stringp rp-name)
           (> (length rp-name) 0)
           (consp origins)
           (idw-passkey-origins-valid-p origins))
      t
      nil))

(defun idw-string-in-list-p (needle haystack)
  "True iff string `needle` appears in list `haystack`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((atom haystack) nil)
    ((and (stringp (car haystack))
          (equal (car haystack) needle))
     t)
    (t (idw-string-in-list-p needle (cdr haystack)))))

(defun idw-external-provider-allowed-p (provider configured-providers assertion-verified-p)
  "Fail-closed external login policy: `provider` must be a non-empty string present in `configured-providers` AND `assertion-verified-p` must be `t`."
  (declare (xargs :guard t :verify-guards t))
  (if (and (stringp provider)
           (> (length provider) 0)
           (string-listp configured-providers)
           (idw-string-in-list-p provider configured-providers)
           (equal assertion-verified-p t))
      t
      nil))

(defun idw-cookie-max-age-valid-p (clear-p ttl-secs emitted-max-age-secs)
  "Valid Set-Cookie Max-Age policy: `clear-p = t` requires `emitted-max-age-secs = 0`; `clear-p = nil` requires `ttl-secs > 0` and `emitted-max-age-secs = ttl-secs`."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((not (booleanp clear-p)) nil)
    (clear-p
     (equal emitted-max-age-secs 0))
    (t
     (and (posp ttl-secs)
          (equal emitted-max-age-secs ttl-secs)))))

(defun idw-optional-nonempty-strings-p (items)
  "True iff `items` is a proper list where each entry is either `nil` (omitted) or a non-empty string."
  (declare (xargs :guard t :verify-guards t))
  (cond
    ((atom items) (null items))
    (t (and (or (null (car items))
                (and (stringp (car items))
                     (> (length (car items)) 0)))
            (idw-optional-nonempty-strings-p (cdr items))))))

(defun idw-token-options-valid-p (providers lifespan-secs)
  "Valid `TokenOptions` policy: every supplied provider name in `providers` is a non-empty string (omitted entries are `nil`) and `lifespan-secs` is non-negative."
  (declare (xargs :guard t :verify-guards t))
  (if (and (idw-optional-nonempty-strings-p providers)
           (natp lifespan-secs))
      t
      nil))
