;;;; cl/formal/models/identity-lifecycle-keyring-proofs.lisp
;;;;
;;;; Domain 21 Inductive Proofs over `cl/formal/kernels/identity-workflows-kernel.lisp`
;;;; extending Domain 8 (`identity-policy-proofs.lisp`) to full
;;;; `crates/effect_server_identity` guarantees:
;;;;   1. `NativeIdentityOptions` V2 fail-closed soundness
;;;;   2. MFA `PendingLoginGrant` non-bypass & inductive single-use recovery codes
;;;;   3. `KeyRepository` rotation & revocation inductive model
;;;;   4. Durable `StoredSessionStore` restart persistence & security-stamp rotation
;;;;   5. `IdentityAuthority` capability fence & admin mutation protection
;;;;   6. Scoped pagination (`accounts_page`/`roles_page`) recursive filter model
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/identity-workflows-kernel")
(include-book "arithmetic-3/bind-free/top" :dir :system)

;;; ===========================================================================
;;; Part 1: `NativeIdentityOptions` V2 Fail-Closed Soundness
;;; ===========================================================================

(defthm idw-password-options-iff
  (iff (mandrill-formal-kernels::idw-validate-password-options-p min-len req-unique)
       (and (natp min-len)
            (>= min-len 6)
            (natp req-unique)
            (>= req-unique 1)
            (<= req-unique min-len))))

(defthm idw-password-options-rejects-violations
  (and (implies (and (integerp min-len) (< min-len 6))
                (equal (mandrill-formal-kernels::idw-validate-password-options-p
                        min-len req-unique)
                       nil))
       (equal (mandrill-formal-kernels::idw-validate-password-options-p min-len 0)
              nil)
       (implies (and (natp min-len) (natp req-unique) (> req-unique min-len))
                (equal (mandrill-formal-kernels::idw-validate-password-options-p
                        min-len req-unique)
                       nil))))

(defthm idw-lockout-options-rejects-non-positive
  (and (equal (mandrill-formal-kernels::idw-validate-lockout-options-p 0 lockout-secs) nil)
       (equal (mandrill-formal-kernels::idw-validate-lockout-options-p max-failed 0) nil)
       (iff (mandrill-formal-kernels::idw-validate-lockout-options-p max-failed lockout-secs)
            (and (posp max-failed) (posp lockout-secs)))))

(defthm idw-storage-grant-policy-rejects-non-positive
  (and (equal (mandrill-formal-kernels::idw-validate-storage-grant-policy-p
               0 admission-limit crypto-workers)
              nil)
       (equal (mandrill-formal-kernels::idw-validate-storage-grant-policy-p
               challenge-cap 0 crypto-workers)
              nil)
       (equal (mandrill-formal-kernels::idw-validate-storage-grant-policy-p
               challenge-cap admission-limit 0)
              nil)
       (iff (mandrill-formal-kernels::idw-validate-storage-grant-policy-p
             challenge-cap admission-limit crypto-workers)
            (and (posp challenge-cap)
                 (posp admission-limit)
                 (posp crypto-workers)))))

(defthm idw-config-v2-rejects-invalid-base-domain-8
  (and (equal (mandrill-formal-kernels::idw-validate-config-v2-p
               nil min-len req-unique max-failed lockout-secs
               challenge-cap admission-limit crypto-workers)
              nil)
       (implies (not (equal base-valid-p t))
                (equal (mandrill-formal-kernels::idw-validate-config-v2-p
                        base-valid-p min-len req-unique max-failed lockout-secs
                        challenge-cap admission-limit crypto-workers)
                       nil))))

(defthm idw-config-v2-rejects-any-invalid-component
  (and (implies (not (mandrill-formal-kernels::idw-validate-password-options-p
                      min-len req-unique))
                (equal (mandrill-formal-kernels::idw-validate-config-v2-p
                        base-valid-p min-len req-unique max-failed lockout-secs
                        challenge-cap admission-limit crypto-workers)
                       nil))
       (implies (not (mandrill-formal-kernels::idw-validate-lockout-options-p
                      max-failed lockout-secs))
                (equal (mandrill-formal-kernels::idw-validate-config-v2-p
                        base-valid-p min-len req-unique max-failed lockout-secs
                        challenge-cap admission-limit crypto-workers)
                       nil))
       (implies (not (mandrill-formal-kernels::idw-validate-storage-grant-policy-p
                      challenge-cap admission-limit crypto-workers))
                (equal (mandrill-formal-kernels::idw-validate-config-v2-p
                        base-valid-p min-len req-unique max-failed lockout-secs
                        challenge-cap admission-limit crypto-workers)
                       nil))))

(defthm idw-config-v2-soundness-iff
  (iff (mandrill-formal-kernels::idw-validate-config-v2-p
        base-valid-p min-len req-unique max-failed lockout-secs
        challenge-cap admission-limit crypto-workers)
       (and (equal base-valid-p t)
            (mandrill-formal-kernels::idw-validate-password-options-p
             min-len req-unique)
            (mandrill-formal-kernels::idw-validate-lockout-options-p
             max-failed lockout-secs)
            (mandrill-formal-kernels::idw-validate-storage-grant-policy-p
             challenge-cap admission-limit crypto-workers))))

(defthm idw-config-v2-canonical-valid-accepted
  (equal (mandrill-formal-kernels::idw-validate-config-v2-p
          t 12 4 5 900 100 32 4)
         t))

;;; ===========================================================================
;;; Part 2: MFA `PendingLoginGrant` Non-Bypass & Single-Use Recovery Codes
;;; ===========================================================================

(defthm idw-2fa-login-never-mints-session-directly
  (and (equal (mandrill-formal-kernels::idw-login-step t nil t)
              (mandrill-formal-kernels::idw-login-pending-2fa))
       (equal (mandrill-formal-kernels::idw-login-mints-session-p
               (mandrill-formal-kernels::idw-login-step password-ok-p locked-out-p t))
              nil)))

(defthm idw-locked-out-and-bad-password-never-mint-session
  (and (equal (mandrill-formal-kernels::idw-login-step password-ok-p t mfa-enabled-p)
              (mandrill-formal-kernels::idw-login-locked-out))
       (equal (mandrill-formal-kernels::idw-login-mints-session-p
               (mandrill-formal-kernels::idw-login-step password-ok-p t mfa-enabled-p))
              nil)
       (equal (mandrill-formal-kernels::idw-login-step nil nil mfa-enabled-p)
              (mandrill-formal-kernels::idw-login-rejected))
       (equal (mandrill-formal-kernels::idw-login-mints-session-p
               (mandrill-formal-kernels::idw-login-step nil locked-out-p mfa-enabled-p))
              nil)))

(defthm idw-login-mints-session-only-on-completed
  (and (equal (mandrill-formal-kernels::idw-login-mints-session-p
               (mandrill-formal-kernels::idw-login-completed))
              t)
       (equal (mandrill-formal-kernels::idw-login-mints-session-p
               (mandrill-formal-kernels::idw-login-pending-2fa))
              nil)
       (equal (mandrill-formal-kernels::idw-login-mints-session-p
               (mandrill-formal-kernels::idw-login-rejected))
              nil)
       (equal (mandrill-formal-kernels::idw-login-mints-session-p
               (mandrill-formal-kernels::idw-login-locked-out))
              nil)
       (iff (mandrill-formal-kernels::idw-login-mints-session-p
             (mandrill-formal-kernels::idw-login-step password-ok-p locked-out-p mfa-enabled-p))
            (and password-ok-p
                 (not locked-out-p)
                 (not mfa-enabled-p)))))

(defthm idw-mfa-complete-requires-pending-grant-and-factor
  (and (equal (mandrill-formal-kernels::idw-mfa-complete-step nil factor-ok-p)
              (mandrill-formal-kernels::idw-login-rejected))
       (equal (mandrill-formal-kernels::idw-mfa-complete-step has-pending-grant-p nil)
              (mandrill-formal-kernels::idw-login-rejected))
       (iff (mandrill-formal-kernels::idw-login-mints-session-p
             (mandrill-formal-kernels::idw-mfa-complete-step has-pending-grant-p factor-ok-p))
            (and has-pending-grant-p factor-ok-p))))

;;; Inductive Recovery-Code Set Model
;;; State `reg` = `(list provisioned-codes used-codes)`

(defun idw-rc-make-state (provisioned used)
  (list provisioned used))

(defun idw-rc-provisioned (reg) (car reg))
(defun idw-rc-used        (reg) (cadr reg))

(defun idw-rc-exists-p (code reg)
  (if (member-equal code (idw-rc-provisioned reg)) t nil))

(defun idw-rc-already-used-p (code reg)
  (if (member-equal code (idw-rc-used reg)) t nil))

(defun idw-rc-can-use-p (code reg)
  (mandrill-formal-kernels::idw-recovery-code-usable-p
   (idw-rc-exists-p code reg)
   (idw-rc-already-used-p code reg)))

(defun idw-rc-consume (code reg)
  "Attempt to consume recovery code `code`. Returns `(list outcome next-reg)` where
`outcome` is `Completed (2)` on valid single-use consumption or `Rejected (0)`."
  (if (idw-rc-can-use-p code reg)
      (list (mandrill-formal-kernels::idw-login-completed)
            (idw-rc-make-state (idw-rc-provisioned reg)
                               (cons code (idw-rc-used reg))))
      (list (mandrill-formal-kernels::idw-login-rejected)
            reg)))

(defun idw-rc-run-trace (reg codes)
  (if (endp codes)
      reg
      (idw-rc-run-trace (cadr (idw-rc-consume (car codes) reg))
                        (cdr codes))))

(defthm recovery-code-unknown-always-rejected
  (implies (not (member-equal code (idw-rc-provisioned reg)))
           (and (equal (idw-rc-can-use-p code reg) nil)
                (equal (car (idw-rc-consume code reg))
                       (mandrill-formal-kernels::idw-login-rejected)))))

(defthm recovery-code-single-use-no-replay
  (let* ((res1 (idw-rc-consume code reg))
         (reg1 (cadr res1))
         (res2 (idw-rc-consume code reg1)))
    (implies (equal (car res1) (mandrill-formal-kernels::idw-login-completed))
             (and (equal (idw-rc-already-used-p code reg1) t)
                  (equal (idw-rc-can-use-p code reg1) nil)
                  (equal (car res2) (mandrill-formal-kernels::idw-login-rejected))
                  (equal (mandrill-formal-kernels::idw-login-mints-session-p (car res2))
                         nil)))))

(defthm recovery-code-used-preserved-by-consume
  (implies (idw-rc-already-used-p code reg)
           (idw-rc-already-used-p code (cadr (idw-rc-consume other reg)))))

(defthm recovery-code-used-preserved-by-trace
  (implies (idw-rc-already-used-p code reg)
           (idw-rc-already-used-p code (idw-rc-run-trace reg codes)))
  :hints (("Goal" :in-theory (disable idw-rc-consume idw-rc-already-used-p))))

(defthm recovery-code-replay-always-fails-after-any-trace
  (let* ((res1 (idw-rc-consume code reg))
         (reg1 (cadr res1))
         (reg-after (idw-rc-run-trace reg1 subsequent-codes)))
    (implies (equal (car res1) (mandrill-formal-kernels::idw-login-completed))
             (and (equal (idw-rc-can-use-p code reg-after) nil)
                  (equal (mandrill-formal-kernels::idw-mfa-complete-step
                          has-pending-grant-p
                          (idw-rc-can-use-p code reg-after))
                         (mandrill-formal-kernels::idw-login-rejected))
                  (equal (mandrill-formal-kernels::idw-login-mints-session-p
                          (car (idw-rc-consume code reg-after)))
                         nil))))
  :hints (("Goal"
           :use ((:instance recovery-code-used-preserved-by-trace
                            (code code)
                            (reg (cadr (idw-rc-consume code reg)))
                            (codes subsequent-codes)))
           :in-theory (disable recovery-code-used-preserved-by-trace
                               idw-rc-run-trace))))

;;; ===========================================================================
;;; Part 3: `KeyRepository` Rotation & Revocation Inductive Model
;;; ===========================================================================

;;; Key entry = `(list id state expired-p)`
;;; Keyring   = list of key entries ordered newest-first.

(defun idw-key-entry (id key-state expired-p)
  (list id key-state (if expired-p t nil)))

(defun idw-k-id      (e) (car e))
(defun idw-k-state   (e) (cadr e))
(defun idw-k-expired (e) (if (caddr e) t nil))

(defun idw-keyring-has-id-p (id ring)
  (cond
    ((endp ring) nil)
    ((equal (idw-k-id (car ring)) id) t)
    (t (idw-keyring-has-id-p id (cdr ring)))))

(defun idw-find-key (id ring)
  (cond
    ((endp ring) nil)
    ((equal (idw-k-id (car ring)) id) (car ring))
    (t (idw-find-key id (cdr ring)))))

(defun idw-demote-active-keys (ring)
  "Demote every `Active (1)` key in `ring` to `DecryptOnly (2)`."
  (cond
    ((endp ring) nil)
    (t
     (let ((e (car ring)))
       (cons (if (eql (idw-k-state e) (mandrill-formal-kernels::idw-key-active))
                 (idw-key-entry (idw-k-id e)
                                (mandrill-formal-kernels::idw-key-decrypt-only)
                                (idw-k-expired e))
                 e)
             (idw-demote-active-keys (cdr ring)))))))

(defun idw-rotate-keyring (new-id ring)
  "Rotate keyring: demote all prior `Active` keys to `DecryptOnly` and prepend new non-expired `Active` key."
  (cons (idw-key-entry new-id (mandrill-formal-kernels::idw-key-active) nil)
        (idw-demote-active-keys ring)))

(defun idw-revoke-key (target-id ring)
  "Revoke every entry matching `target-id` in `ring`."
  (cond
    ((endp ring) nil)
    (t
     (let ((e (car ring)))
       (cons (if (equal (idw-k-id e) target-id)
                 (idw-key-entry (idw-k-id e)
                                (mandrill-formal-kernels::idw-key-revoked)
                                (idw-k-expired e))
                 e)
             (idw-revoke-key target-id (cdr ring)))))))

(defun idw-expire-key (target-id ring)
  "Mark every entry matching `target-id` in `ring` as expired."
  (cond
    ((endp ring) nil)
    (t
     (let ((e (car ring)))
       (cons (if (equal (idw-k-id e) target-id)
                 (idw-key-entry (idw-k-id e)
                                (idw-k-state e)
                                t)
                 e)
             (idw-expire-key target-id (cdr ring)))))))

(defun idw-select-encrypt-key (ring)
  "Select the newest key in `ring` permitted to encrypt (non-expired `Active`), or `nil`."
  (cond
    ((endp ring) nil)
    ((mandrill-formal-kernels::idw-key-can-encrypt-p
      (idw-k-state (car ring)) (idw-k-expired (car ring)))
     (car ring))
    (t (idw-select-encrypt-key (cdr ring)))))

(defun idw-can-encrypt-id-p (id ring)
  (let ((e (idw-find-key id ring)))
    (if (not e)
        nil
        (mandrill-formal-kernels::idw-key-can-encrypt-p
         (idw-k-state e) (idw-k-expired e)))))

(defun idw-can-decrypt-id-p (id ring)
  (let ((e (idw-find-key id ring)))
    (if (not e)
        nil
        (mandrill-formal-kernels::idw-key-can-decrypt-p
         (idw-k-state e) (idw-k-expired e)))))

(defun idw-all-matching-revoked-p (id ring)
  (cond
    ((endp ring) t)
    ((equal (idw-k-id (car ring)) id)
     (and (eql (idw-k-state (car ring)) (mandrill-formal-kernels::idw-key-revoked))
          (idw-all-matching-revoked-p id (cdr ring))))
    (t (idw-all-matching-revoked-p id (cdr ring)))))

(defun idw-id-revoked-in-ring-p (id ring)
  (and (idw-keyring-has-id-p id ring)
       (idw-all-matching-revoked-p id ring)))

(defun idw-keyring-step (ring ev)
  "Execute one keyring event: `(:rotate new-id)` (with fresh ID), `(:revoke id)`, or `(:expire id)`."
  (cond
    ((and (consp ev) (equal (car ev) :rotate))
     (if (idw-keyring-has-id-p (cadr ev) ring)
         ring
         (idw-rotate-keyring (cadr ev) ring)))
    ((and (consp ev) (equal (car ev) :revoke))
     (idw-revoke-key (cadr ev) ring))
    ((and (consp ev) (equal (car ev) :expire))
     (idw-expire-key (cadr ev) ring))
    (t ring)))

(defun idw-keyring-run-trace (ring events)
  (if (endp events)
      ring
      (idw-keyring-run-trace (idw-keyring-step ring (car events))
                             (cdr events))))

;;; Key lifecycle transition theorems

(defthm idw-key-all-4-states-valid
  (and (mandrill-formal-kernels::idw-key-state-valid-p (mandrill-formal-kernels::idw-key-pending))
       (mandrill-formal-kernels::idw-key-state-valid-p (mandrill-formal-kernels::idw-key-active))
       (mandrill-formal-kernels::idw-key-state-valid-p (mandrill-formal-kernels::idw-key-decrypt-only))
       (mandrill-formal-kernels::idw-key-state-valid-p (mandrill-formal-kernels::idw-key-revoked))
       (not (mandrill-formal-kernels::idw-key-state-valid-p 4))))

(defthm revoked-is-terminal
  (equal (mandrill-formal-kernels::idw-key-transition-valid-p
          (mandrill-formal-kernels::idw-key-revoked)
          to-state)
         nil))

(defthm idw-key-transitions-strictly-monotonic
  (and (mandrill-formal-kernels::idw-key-transition-valid-p
        (mandrill-formal-kernels::idw-key-pending)
        (mandrill-formal-kernels::idw-key-active))
       (mandrill-formal-kernels::idw-key-transition-valid-p
        (mandrill-formal-kernels::idw-key-pending)
        (mandrill-formal-kernels::idw-key-revoked))
       (mandrill-formal-kernels::idw-key-transition-valid-p
        (mandrill-formal-kernels::idw-key-active)
        (mandrill-formal-kernels::idw-key-decrypt-only))
       (mandrill-formal-kernels::idw-key-transition-valid-p
        (mandrill-formal-kernels::idw-key-active)
        (mandrill-formal-kernels::idw-key-revoked))
       (mandrill-formal-kernels::idw-key-transition-valid-p
        (mandrill-formal-kernels::idw-key-decrypt-only)
        (mandrill-formal-kernels::idw-key-revoked))
       ;; Backward and self transitions forbidden
       (not (mandrill-formal-kernels::idw-key-transition-valid-p
             (mandrill-formal-kernels::idw-key-active)
             (mandrill-formal-kernels::idw-key-pending)))
       (not (mandrill-formal-kernels::idw-key-transition-valid-p
             (mandrill-formal-kernels::idw-key-decrypt-only)
             (mandrill-formal-kernels::idw-key-active)))
       (not (mandrill-formal-kernels::idw-key-transition-valid-p
             (mandrill-formal-kernels::idw-key-decrypt-only)
             (mandrill-formal-kernels::idw-key-pending)))
       (not (mandrill-formal-kernels::idw-key-transition-valid-p
             (mandrill-formal-kernels::idw-key-pending)
             (mandrill-formal-kernels::idw-key-decrypt-only)))))

(defthm revoked-never-encrypts-or-decrypts
  (and (equal (mandrill-formal-kernels::idw-key-can-encrypt-p
               (mandrill-formal-kernels::idw-key-revoked) expired-p)
              nil)
       (equal (mandrill-formal-kernels::idw-key-can-decrypt-p
               (mandrill-formal-kernels::idw-key-revoked) expired-p)
              nil)
       (equal (mandrill-formal-kernels::idw-key-can-encrypt-p
               (mandrill-formal-kernels::idw-key-pending) expired-p)
              nil)
       (equal (mandrill-formal-kernels::idw-key-can-decrypt-p
               (mandrill-formal-kernels::idw-key-pending) expired-p)
              nil)
       (equal (mandrill-formal-kernels::idw-key-can-encrypt-p key-state t)
              nil)
       (equal (mandrill-formal-kernels::idw-key-can-decrypt-p key-state t)
              nil)))

;;; Keyring rotation & revocation inductive theorems

(defthm encrypt-uses-newest-active
  (let ((selected (idw-select-encrypt-key (idw-rotate-keyring new-id ring))))
    (and (equal (idw-k-id selected) new-id)
         (equal (idw-k-state selected) (mandrill-formal-kernels::idw-key-active))
         (equal (idw-k-expired selected) nil))))

(defthm idw-select-encrypt-key-only-active-non-expired
  (let ((selected (idw-select-encrypt-key ring)))
    (implies selected
             (and (equal (idw-k-state selected) (mandrill-formal-kernels::idw-key-active))
                  (equal (idw-k-expired selected) nil)))))

(local
 (defthm idw-find-key-of-demote-active-keys
   (equal (idw-find-key id (idw-demote-active-keys ring))
          (let ((e (idw-find-key id ring)))
            (if (not e)
                nil
                (if (eql (idw-k-state e) (mandrill-formal-kernels::idw-key-active))
                    (idw-key-entry (idw-k-id e)
                                   (mandrill-formal-kernels::idw-key-decrypt-only)
                                   (idw-k-expired e))
                    e))))))

(defthm decrypt-accepts-retained-decrypt-only
  (implies (and (not (equal old-id new-id))
                (idw-can-decrypt-id-p old-id ring))
           (and (equal (idw-can-decrypt-id-p old-id (idw-rotate-keyring new-id ring))
                       t)
                (equal (idw-can-encrypt-id-p old-id (idw-rotate-keyring new-id ring))
                       nil))))

(local
 (defthm idw-keyring-has-id-of-demote
   (equal (idw-keyring-has-id-p id (idw-demote-active-keys ring))
          (idw-keyring-has-id-p id ring))))

(local
 (defthm idw-keyring-has-id-of-revoke
   (equal (idw-keyring-has-id-p id (idw-revoke-key target-id ring))
          (idw-keyring-has-id-p id ring))))

(local
 (defthm idw-keyring-has-id-of-expire
   (equal (idw-keyring-has-id-p id (idw-expire-key target-id ring))
          (idw-keyring-has-id-p id ring))))

(local
 (defthm idw-all-matching-revoked-of-demote
   (implies (idw-all-matching-revoked-p id ring)
            (idw-all-matching-revoked-p id (idw-demote-active-keys ring)))))

(local
 (defthm idw-all-matching-revoked-of-revoke-same
   (idw-all-matching-revoked-p id (idw-revoke-key id ring))))

(local
 (defthm idw-all-matching-revoked-of-revoke-any
   (implies (idw-all-matching-revoked-p id ring)
            (idw-all-matching-revoked-p id (idw-revoke-key target-id ring)))))

(local
 (defthm idw-all-matching-revoked-of-expire
   (implies (idw-all-matching-revoked-p id ring)
            (idw-all-matching-revoked-p id (idw-expire-key target-id ring)))))

(local
 (defthm idw-find-key-revoked-when-all-matching-revoked
   (implies (and (idw-all-matching-revoked-p id ring)
                 (idw-find-key id ring))
            (equal (idw-k-state (idw-find-key id ring))
                   (mandrill-formal-kernels::idw-key-revoked)))))

(defthm idw-revoke-marks-id-revoked
  (implies (idw-keyring-has-id-p id ring)
           (idw-id-revoked-in-ring-p id (idw-revoke-key id ring))))

(defthm idw-keyring-step-preserves-revoked
  (implies (idw-id-revoked-in-ring-p id ring)
           (idw-id-revoked-in-ring-p id (idw-keyring-step ring ev))))

(defthm idw-keyring-trace-revoked-is-terminal
  (implies (idw-id-revoked-in-ring-p id ring)
           (idw-id-revoked-in-ring-p id (idw-keyring-run-trace ring events)))
  :hints (("Goal" :in-theory (disable idw-keyring-step idw-id-revoked-in-ring-p))))

(defthm idw-keyring-revoked-never-encrypts-or-decrypts-over-trace
  (implies (idw-id-revoked-in-ring-p id ring)
           (let ((ring-after (idw-keyring-run-trace ring events)))
             (and (equal (idw-can-encrypt-id-p id ring-after) nil)
                  (equal (idw-can-decrypt-id-p id ring-after) nil))))
  :hints (("Goal"
           :use ((:instance idw-keyring-trace-revoked-is-terminal
                            (id id) (ring ring) (events events))
                 (:instance idw-find-key-revoked-when-all-matching-revoked
                            (id id)
                            (ring (idw-keyring-run-trace ring events))))
           :in-theory (disable idw-keyring-trace-revoked-is-terminal
                               idw-find-key-revoked-when-all-matching-revoked
                               idw-keyring-run-trace))))

(local
 (defthm idw-find-key-of-expire-same
   (implies (idw-find-key id ring)
            (equal (idw-k-expired (idw-find-key id (idw-expire-key id ring)))
                   t))))

(defthm idw-expired-key-in-ring-never-encrypts-or-decrypts
  (let ((ring1 (idw-expire-key id ring)))
    (and (equal (idw-can-encrypt-id-p id ring1) nil)
         (equal (idw-can-decrypt-id-p id ring1) nil))))

;;; ===========================================================================
;;; Part 4: Durable `StoredSessionStore` Restart Persistence & Stamp Rotation
;;; ===========================================================================

;;; Session record = `(list uid revoked-p expired-p minted-stamp)`
;;; Store state    = `(list volatile-cache durable-store user-stamps)`

(defun idw-make-srec (uid revoked-p expired-p minted-stamp)
  (list uid (if revoked-p t nil) (if expired-p t nil) (nfix minted-stamp)))

(defun idw-srec-uid     (r) (car r))
(defun idw-srec-revoked (r) (if (cadr r) t nil))
(defun idw-srec-expired (r) (if (caddr r) t nil))
(defun idw-srec-stamp   (r) (nfix (cadddr r)))

(defun idw-make-sess-state (volatile-cache durable-store user-stamps)
  (list volatile-cache durable-store user-stamps))

(defun idw-sess-volatile    (st) (car st))
(defun idw-sess-durable     (st) (cadr st))
(defun idw-sess-user-stamps (st) (caddr st))

(defun idw-initial-sess-state ()
  (idw-make-sess-state nil nil nil))

(defun idw-current-stamp (uid user-stamps)
  (let ((pair (assoc-equal uid user-stamps)))
    (if pair (nfix (cdr pair)) 0)))

(defun idw-lookup-session (st sid)
  "Read-through lookup: volatile cache first, falling back to authoritative durable store."
  (let ((cached (assoc-equal sid (idw-sess-volatile st))))
    (if cached
        cached
        (assoc-equal sid (idw-sess-durable st)))))

(defun idw-check-session-valid-p (st sid)
  "Evaluate session validity using certified kernel `idw-session-valid-p`."
  (let ((entry (idw-lookup-session st sid)))
    (if (not entry)
        nil
        (let* ((rec (cdr entry))
               (uid (idw-srec-uid rec))
               (cur-stamp (idw-current-stamp uid (idw-sess-user-stamps st))))
          (mandrill-formal-kernels::idw-session-valid-p
           t
           (idw-srec-revoked rec)
           (idw-srec-expired rec)
           (equal (idw-srec-stamp rec) cur-stamp))))))

(defun idw-mint-session (st sid uid)
  "Mint a new session under `uid`'s current `security_stamp` in both volatile cache and durable store."
  (let* ((stamp (idw-current-stamp uid (idw-sess-user-stamps st)))
         (rec   (idw-make-srec uid nil nil stamp))
         (pair  (cons sid rec)))
    (idw-make-sess-state (cons pair (idw-sess-volatile st))
                         (cons pair (idw-sess-durable st))
                         (idw-sess-user-stamps st))))

(defun idw-revoke-session (st sid)
  "Revoke session `sid` durably (and in volatile cache), recording a revoked tombstone even if absent."
  (let* ((existing (assoc-equal sid (idw-sess-durable st)))
         (rev-rec (if existing
                      (let ((old-rec (cdr existing)))
                        (idw-make-srec (idw-srec-uid old-rec)
                                       t
                                       (idw-srec-expired old-rec)
                                       (idw-srec-stamp old-rec)))
                      (idw-make-srec nil t nil 0)))
         (pair (cons sid rev-rec)))
    (idw-make-sess-state (cons pair (idw-sess-volatile st))
                         (cons pair (idw-sess-durable st))
                         (idw-sess-user-stamps st))))

(defun idw-rotate-security-stamp (st uid)
  "Monotonically increment `uid`'s `security_stamp` in durable state."
  (let ((next-stamp (+ 1 (idw-current-stamp uid (idw-sess-user-stamps st)))))
    (idw-make-sess-state (idw-sess-volatile st)
                         (idw-sess-durable st)
                         (cons (cons uid next-stamp)
                               (idw-sess-user-stamps st)))))

(defun idw-runtime-restart (st)
  "Simulate process restart: wipes `volatile-cache` to `nil` while preserving `durable-store` and `user-stamps`."
  (idw-make-sess-state nil
                       (idw-sess-durable st)
                       (idw-sess-user-stamps st)))

(defun idw-sess-durable-revoked-p (st sid)
  (let ((entry (assoc-equal sid (idw-sess-durable st))))
    (and entry (idw-srec-revoked (cdr entry)))))

(defun idw-sess-step-for-other-mints (st ev protected-sid)
  "Session store transition trace where `protected-sid` is never re-minted."
  (cond
    ((and (consp ev) (equal (car ev) :mint) (not (equal (cadr ev) protected-sid)))
     (idw-mint-session st (cadr ev) (caddr ev)))
    ((and (consp ev) (equal (car ev) :revoke))
     (idw-revoke-session st (cadr ev)))
    ((and (consp ev) (equal (car ev) :rotate-stamp))
     (idw-rotate-security-stamp st (cadr ev)))
    ((equal ev :restart)
     (idw-runtime-restart st))
    (t st)))

(defun idw-sess-run-trace (st events protected-sid)
  (if (endp events)
      st
      (idw-sess-run-trace
       (idw-sess-step-for-other-mints st (car events) protected-sid)
       (cdr events)
       protected-sid)))

(defthm durable-revocation-survives-restart
  (let* ((st-rev     (idw-revoke-session st sid))
         (st-restart (idw-runtime-restart st-rev)))
    (and (equal (idw-check-session-valid-p st-rev sid) nil)
         (equal (idw-check-session-valid-p st-restart sid) nil))))

(defthm idw-valid-session-survives-restart
  (let* ((st1 (idw-mint-session st sid uid))
         (st2 (idw-runtime-restart st1)))
    (and (equal (idw-check-session-valid-p st1 sid) t)
         (equal (idw-check-session-valid-p st2 sid) t))))

(defthm idw-durable-revocation-preserved-by-step
  (implies (idw-sess-durable-revoked-p st sid)
           (idw-sess-durable-revoked-p
            (idw-sess-step-for-other-mints st ev sid)
            sid)))

(defthm idw-durable-revocation-preserved-by-trace
  (implies (idw-sess-durable-revoked-p st sid)
           (idw-sess-durable-revoked-p
            (idw-sess-run-trace st events sid)
            sid))
  :hints (("Goal" :in-theory (disable idw-sess-step-for-other-mints
                                      idw-sess-durable-revoked-p))))

(defthm idw-durable-revocation-invalid-after-trace-and-restart
  (let* ((st-rev (idw-revoke-session st sid))
         (st-after (idw-sess-run-trace st-rev events sid))
         (st-restart (idw-runtime-restart st-after)))
    (equal (idw-check-session-valid-p st-restart sid) nil))
  :hints (("Goal"
           :use ((:instance idw-durable-revocation-preserved-by-trace
                            (st (idw-revoke-session st sid))
                            (events events)
                            (sid sid)))
           :in-theory (disable idw-durable-revocation-preserved-by-trace
                               idw-sess-run-trace))))

(defthm security-stamp-rotation-invalidates-stale-grants
  (let* ((entry (idw-lookup-session st sid))
         (st-rot (idw-rotate-security-stamp st uid))
         (st-rot-restart (idw-runtime-restart st-rot)))
    (implies (and entry
                  (equal (idw-srec-uid (cdr entry)) uid)
                  (<= (idw-srec-stamp (cdr entry))
                      (idw-current-stamp uid (idw-sess-user-stamps st)))
                  (equal (assoc-equal sid (idw-sess-durable st)) entry))
             (and (equal (idw-check-session-valid-p st-rot sid) nil)
                  (equal (idw-check-session-valid-p st-rot-restart sid) nil)))))

(defthm security-stamp-rotation-invalidates-freshly-minted-session
  (let* ((st1 (idw-mint-session st sid uid))
         (st2 (idw-rotate-security-stamp st1 uid))
         (st3 (idw-runtime-restart st2)))
    (and (equal (idw-check-session-valid-p st1 sid) t)
         (equal (idw-check-session-valid-p st2 sid) nil)
         (equal (idw-check-session-valid-p st3 sid) nil))))

(defthm security-stamp-rotation-preserves-other-users
  (implies (not (equal uid1 uid2))
           (equal (idw-current-stamp uid2
                                     (idw-sess-user-stamps
                                      (idw-rotate-security-stamp st uid1)))
                  (idw-current-stamp uid2 (idw-sess-user-stamps st)))))

;;; ===========================================================================
;;; Part 5: `IdentityAuthority` Capability Fence & Admin Mutation Protection
;;; ===========================================================================

(defthm idw-auth-missing-capability-always-blocks
  (equal (mandrill-formal-kernels::idw-authority-decide
          nil has-grant-p policy-rev-match-p
          conc-stamp-match-p has-protected-req-p stamp-match-p)
         (mandrill-formal-kernels::idw-auth-missing-capability)))

(defthm idw-auth-stale-grant-blocked
  (implies cap-slot-present-p
           (equal (mandrill-formal-kernels::idw-authority-decide
                   cap-slot-present-p has-grant-p policy-rev-match-p
                   conc-stamp-match-p has-protected-req-p nil)
                  (mandrill-formal-kernels::idw-auth-stale-grant))))

(defthm idw-auth-missing-grant-blocked
  (implies (and cap-slot-present-p stamp-match-p)
           (equal (mandrill-formal-kernels::idw-authority-decide
                   cap-slot-present-p nil policy-rev-match-p
                   conc-stamp-match-p has-protected-req-p stamp-match-p)
                  (mandrill-formal-kernels::idw-auth-missing-grant))))

(defthm idw-auth-stale-policy-blocked
  (implies (and cap-slot-present-p stamp-match-p has-grant-p)
           (equal (mandrill-formal-kernels::idw-authority-decide
                   cap-slot-present-p has-grant-p nil
                   conc-stamp-match-p has-protected-req-p stamp-match-p)
                  (mandrill-formal-kernels::idw-auth-stale-policy))))

(defthm idw-auth-stale-concurrency-blocked
  (implies (and cap-slot-present-p stamp-match-p has-grant-p policy-rev-match-p)
           (equal (mandrill-formal-kernels::idw-authority-decide
                   cap-slot-present-p has-grant-p policy-rev-match-p
                   nil has-protected-req-p stamp-match-p)
                  (mandrill-formal-kernels::idw-auth-stale-concurrency))))

(defthm idw-auth-missing-protected-req-blocked
  (implies (and cap-slot-present-p stamp-match-p has-grant-p
                policy-rev-match-p conc-stamp-match-p)
           (equal (mandrill-formal-kernels::idw-authority-decide
                   cap-slot-present-p has-grant-p policy-rev-match-p
                   conc-stamp-match-p nil stamp-match-p)
                  (mandrill-formal-kernels::idw-auth-missing-protected-req))))

(defthm idw-auth-allow-iff-all-six-preconditions
  (iff (equal (mandrill-formal-kernels::idw-authority-decide
               cap-slot-present-p has-grant-p policy-rev-match-p
               conc-stamp-match-p has-protected-req-p stamp-match-p)
              (mandrill-formal-kernels::idw-auth-allow))
       (and cap-slot-present-p
            has-grant-p
            policy-rev-match-p
            conc-stamp-match-p
            has-protected-req-p
            stamp-match-p)))

(defthm idw-auth-decision-codes-pairwise-distinct
  (let ((c0 (mandrill-formal-kernels::idw-auth-allow))
        (c1 (mandrill-formal-kernels::idw-auth-missing-capability))
        (c2 (mandrill-formal-kernels::idw-auth-missing-grant))
        (c3 (mandrill-formal-kernels::idw-auth-stale-policy))
        (c4 (mandrill-formal-kernels::idw-auth-stale-concurrency))
        (c5 (mandrill-formal-kernels::idw-auth-missing-protected-req))
        (c6 (mandrill-formal-kernels::idw-auth-stale-grant)))
    (and (not (equal c0 c1)) (not (equal c0 c2)) (not (equal c0 c3))
         (not (equal c0 c4)) (not (equal c0 c5)) (not (equal c0 c6))
         (not (equal c1 c2)) (not (equal c1 c3)) (not (equal c1 c4))
         (not (equal c1 c5)) (not (equal c1 c6))
         (not (equal c2 c3)) (not (equal c2 c4)) (not (equal c2 c5))
         (not (equal c2 c6))
         (not (equal c3 c4)) (not (equal c3 c5)) (not (equal c3 c6))
         (not (equal c4 c5)) (not (equal c4 c6))
         (not (equal c5 c6)))))

;;; ===========================================================================
;;; Part 6: Scoped Pagination (`accounts_page`/`roles_page`) Recursive Filter
;;; ===========================================================================

;;; Record = `(cons record-id allowed-p)`

(defun idw-rec-allowed-p (r)
  (if (and (consp r) (cdr r)) t nil))

(defun idw-filter-scoped-page (decide-ok records limit)
  "Recursive scoped pagination filter emitting at most `limit` records, each passing `idw-scoped-record-emitted-p`."
  (cond
    ((not decide-ok) nil)
    ((not (posp limit)) nil)
    ((endp records) nil)
    ((mandrill-formal-kernels::idw-scoped-record-emitted-p
      decide-ok (idw-rec-allowed-p (car records)))
     (cons (car records)
           (idw-filter-scoped-page decide-ok (cdr records) (- limit 1))))
    (t
     (idw-filter-scoped-page decide-ok (cdr records) limit))))

(defun idw-all-records-authorized-p (decide-ok recs)
  (if (endp recs)
      t
      (and (mandrill-formal-kernels::idw-scoped-record-emitted-p
            decide-ok (idw-rec-allowed-p (car recs)))
           (idw-all-records-authorized-p decide-ok (cdr recs)))))

(defthm idw-page-limit-bounds
  (and (iff (mandrill-formal-kernels::idw-page-limit-valid-p limit)
            (and (posp limit) (<= limit 200)))
       (equal (mandrill-formal-kernels::idw-page-limit-valid-p 0) nil)
       (equal (mandrill-formal-kernels::idw-page-limit-valid-p 1) t)
       (equal (mandrill-formal-kernels::idw-page-limit-valid-p 200) t)
       (equal (mandrill-formal-kernels::idw-page-limit-valid-p 201) nil)))

(defthm scoped-page-denied-emits-empty
  (equal (idw-filter-scoped-page nil records limit) nil))

(defthm scoped-page-zero-limit-emits-empty
  (equal (idw-filter-scoped-page decide-ok records 0) nil))

(defthm scoped-page-all-emitted-authorized
  (idw-all-records-authorized-p
   decide-ok
   (idw-filter-scoped-page decide-ok records limit)))

(defthm scoped-page-emits-only-authorized-records
  (implies (member-equal r (idw-filter-scoped-page decide-ok records limit))
           (and decide-ok
                (idw-rec-allowed-p r)
                (mandrill-formal-kernels::idw-scoped-record-emitted-p
                 decide-ok (idw-rec-allowed-p r))))
  :rule-classes nil)

(defthm scoped-page-emitted-records-subset-of-input
  (implies (member-equal r (idw-filter-scoped-page decide-ok records limit))
           (member-equal r records)))

(defthm scoped-page-respects-limit
  (implies (natp limit)
           (<= (len (idw-filter-scoped-page decide-ok records limit))
               limit)))

(defthm scoped-page-valid-limit-bounded-by-200
  (implies (mandrill-formal-kernels::idw-page-limit-valid-p limit)
           (<= (len (idw-filter-scoped-page decide-ok records limit))
               (mandrill-formal-kernels::idw-max-page-limit)))
  :hints (("Goal"
           :use ((:instance scoped-page-respects-limit
                            (decide-ok decide-ok)
                            (records records)
                            (limit limit)))
           :in-theory (disable scoped-page-respects-limit
                               idw-filter-scoped-page))))

;;; ===========================================================================
;;; Part 7: Fail-Closed External Login, Passkey RP, Cookie Max-Age & Token Policy
;;; ===========================================================================

(defthm idw-external-unconfigured-always-denied
  (and (equal (mandrill-formal-kernels::idw-external-provider-allowed-p
               provider nil assertion-verified-p)
              nil)
       (implies (not (mandrill-formal-kernels::idw-string-in-list-p
                      provider configured-providers))
                (equal (mandrill-formal-kernels::idw-external-provider-allowed-p
                        provider configured-providers assertion-verified-p)
                       nil))))

(defthm idw-external-unsigned-always-denied
  (and (equal (mandrill-formal-kernels::idw-external-provider-allowed-p
               provider configured-providers nil)
              nil)
       (implies (not (equal assertion-verified-p t))
                (equal (mandrill-formal-kernels::idw-external-provider-allowed-p
                        provider configured-providers assertion-verified-p)
                       nil))))

(defthm idw-passkey-empty-origins-rejected
  (and (equal (mandrill-formal-kernels::idw-validate-passkey-rp-p rp-id rp-name nil)
              nil)
       (implies (not (consp origins))
                (equal (mandrill-formal-kernels::idw-validate-passkey-rp-p
                        rp-id rp-name origins)
                       nil))
       (equal (mandrill-formal-kernels::idw-validate-passkey-rp-p
               "example.com" "Example" (list "https://example.com"))
              t)
       (equal (mandrill-formal-kernels::idw-validate-passkey-rp-p
               "localhost" "Local" (list "http://localhost:8080"))
              t)
       (equal (mandrill-formal-kernels::idw-validate-passkey-rp-p
               "127.0.0.1" "Loopback" (list "http://127.0.0.1:8080"))
              t)
       (equal (mandrill-formal-kernels::idw-validate-passkey-rp-p
               "example.com" "Example" (list "http://example.com"))
              nil)))

(defthm idw-cookie-clear-always-zero-max-age
  (and (iff (mandrill-formal-kernels::idw-cookie-max-age-valid-p t ttl-secs emitted-max-age-secs)
            (equal emitted-max-age-secs 0))
       (implies (not (equal emitted-max-age-secs 0))
                (equal (mandrill-formal-kernels::idw-cookie-max-age-valid-p
                        t ttl-secs emitted-max-age-secs)
                       nil))))

(defthm idw-cookie-active-emits-ttl-max-age
  (and (iff (mandrill-formal-kernels::idw-cookie-max-age-valid-p nil ttl-secs emitted-max-age-secs)
            (and (posp ttl-secs)
                 (equal emitted-max-age-secs ttl-secs)))
       (implies (posp ttl-secs)
                (equal (mandrill-formal-kernels::idw-cookie-max-age-valid-p
                        nil ttl-secs ttl-secs)
                       t))
       (equal (mandrill-formal-kernels::idw-cookie-max-age-valid-p nil 0 emitted-max-age-secs)
              nil)))

(defthm idw-token-options-rejects-empty-or-negative
  (and (equal (mandrill-formal-kernels::idw-token-options-valid-p nil 0) t)
       (equal (mandrill-formal-kernels::idw-token-options-valid-p (list "Default" nil "Email") 3600) t)
       (equal (mandrill-formal-kernels::idw-token-options-valid-p (list "") 3600) nil)
       (equal (mandrill-formal-kernels::idw-token-options-valid-p (list "Default") -1) nil)))
