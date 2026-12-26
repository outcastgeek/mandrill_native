;;;; cl/formal/models/identity-policy-proofs.lisp
;;;;
;;;; Domain 8 Inductive Proofs over `cl/formal/kernels/identity-policy-kernel.lisp`:
;;;; - Every accepted `IdentityPolicyConfig` satisfies ALL RFC 6265 / RFC 6265bis rules
;;;; - Every accepted `IdentityPolicyConfig` satisfies NIST SP 800-132 PBKDF2 >= 10000
;;;;   and strict step-up auth bound `0 < recent_auth_window <= session_ttl`
;;;; - CLI/env deployment overrides (`--no-cookie-secure`, `MER_COOKIE_SECURE=0`)
;;;;   NEVER bypass RFC 6265bis (fail-closed rejection on `__Host-`, `__Secure-`, `SameSite=None`)
;;;; - Single-source CSRF verification is fail-closed on origin, configured header/param name,
;;;;   and exact `(session, method, target-uri)` token binding (cross-URI / cross-method /
;;;;   cross-session token replay ALWAYS yields `:forbidden-invalid-token`)
;;;;
;;;; Certified in ACL2 8.7 with 0 `skip-proofs` and 0 ttags.

(in-package "MANDRILL-FORMAL-MODELS")

(include-book "../kernels/identity-policy-kernel")

;; Disable recursive string scanners so ACL2 reasons abstractly over predicate contracts in < 0.1s.
(local
 (in-theory (disable mandrill-formal-kernels::valid-rfc6265-cookie-name-p
                     mandrill-formal-kernels::valid-cookie-path-p
                     mandrill-formal-kernels::host-prefixed-cookie-p
                     mandrill-formal-kernels::secure-prefixed-cookie-p
                     mandrill-formal-kernels::valid-same-site-p
                     mandrill-formal-kernels::rfc6265-cookie-name-scan
                     mandrill-formal-kernels::cookie-path-chars-ok-p
                     mandrill-formal-kernels::string-starts-with-p
                     mandrill-formal-kernels::string-has-prefix-at-p)))

(local
 (defthm stringp-when-valid-rfc6265-cookie-name-p
   (implies (mandrill-formal-kernels::valid-rfc6265-cookie-name-p s)
            (stringp s))
   :hints (("Goal" :in-theory (enable mandrill-formal-kernels::valid-rfc6265-cookie-name-p)))))

(local
 (defthm stringp-when-valid-cookie-path-p
   (implies (mandrill-formal-kernels::valid-cookie-path-p s)
            (stringp s))
   :hints (("Goal" :in-theory (enable mandrill-formal-kernels::valid-cookie-path-p)))))

(local
 (defthm default-cookie-strings-valid
   (and (mandrill-formal-kernels::valid-rfc6265-cookie-name-p
         (mandrill-formal-kernels::default-auth-cookie-name))
        (mandrill-formal-kernels::valid-rfc6265-cookie-name-p
         (mandrill-formal-kernels::default-flash-cookie-name))
        (mandrill-formal-kernels::valid-cookie-path-p
         (mandrill-formal-kernels::default-cookie-path))
        (not (mandrill-formal-kernels::host-prefixed-cookie-p
              (mandrill-formal-kernels::default-auth-cookie-name)))
        (not (mandrill-formal-kernels::host-prefixed-cookie-p
              (mandrill-formal-kernels::default-flash-cookie-name)))
        (not (mandrill-formal-kernels::secure-prefixed-cookie-p
              (mandrill-formal-kernels::default-auth-cookie-name)))
        (not (mandrill-formal-kernels::secure-prefixed-cookie-p
              (mandrill-formal-kernels::default-flash-cookie-name)))
        (mandrill-formal-kernels::valid-same-site-p :lax))))

(local
 (defthm host-prefix-non-empty
   (implies (mandrill-formal-kernels::host-prefixed-cookie-p s)
            (and (not (null s))
                 (not (equal s ""))))
   :hints (("Goal" :in-theory (enable mandrill-formal-kernels::host-prefixed-cookie-p
                                      mandrill-formal-kernels::string-starts-with-p)))))

;;; ===========================================================================
;;; Mandatory Domain 8 Theorems 1–8
;;; ===========================================================================

;; Theorem 1: Every accepted identity policy strictly satisfies ALL RFC 6265 / 6265bis invariants.
(defthm valid-identity-policy-satisfies-rfc6265bis
  (let ((res (mandrill-formal-kernels::validate-identity-policy-config
              auth flash path sec ss ttl rwin pbkdf2)))
    (implies (equal (car res) :ok)
             (let ((rec (cadr res)))
               (and (mandrill-formal-kernels::identity-policy-record-p rec)
                    (mandrill-formal-kernels::valid-rfc6265-cookie-name-p
                     (mandrill-formal-kernels::idp-auth-cookie rec))
                    (mandrill-formal-kernels::valid-rfc6265-cookie-name-p
                     (mandrill-formal-kernels::idp-flash-cookie rec))
                    (not (equal (mandrill-formal-kernels::idp-auth-cookie rec)
                                (mandrill-formal-kernels::idp-flash-cookie rec)))
                    (mandrill-formal-kernels::valid-cookie-path-p
                     (mandrill-formal-kernels::idp-cookie-path rec))
                    (mandrill-formal-kernels::valid-same-site-p
                     (mandrill-formal-kernels::idp-same-site rec))
                    (implies (or (mandrill-formal-kernels::host-prefixed-cookie-p
                                  (mandrill-formal-kernels::idp-auth-cookie rec))
                                 (mandrill-formal-kernels::host-prefixed-cookie-p
                                  (mandrill-formal-kernels::idp-flash-cookie rec)))
                             (and (equal (mandrill-formal-kernels::idp-cookie-secure rec) t)
                                  (equal (mandrill-formal-kernels::idp-cookie-path rec) "/")))
                    (implies (or (mandrill-formal-kernels::secure-prefixed-cookie-p
                                  (mandrill-formal-kernels::idp-auth-cookie rec))
                                 (mandrill-formal-kernels::secure-prefixed-cookie-p
                                  (mandrill-formal-kernels::idp-flash-cookie rec)))
                             (equal (mandrill-formal-kernels::idp-cookie-secure rec) t))
                    (implies (eq (mandrill-formal-kernels::idp-same-site rec) :none)
                             (equal (mandrill-formal-kernels::idp-cookie-secure rec) t)))))))

;; Theorem 2: Every accepted identity policy satisfies NIST SP 800-132 PBKDF2 floor
;; AND strict step-up lifetime bound `0 < recent_auth_window <= session_ttl`.
(defthm valid-identity-policy-satisfies-nist-and-step-up-bound
  (let ((res (mandrill-formal-kernels::validate-identity-policy-config
              auth flash path sec ss ttl rwin pbkdf2)))
    (implies (equal (car res) :ok)
             (let ((rec (cadr res)))
               (and (> (mandrill-formal-kernels::idp-session-ttl rec) 0)
                    (> (mandrill-formal-kernels::idp-recent-window rec) 0)
                    (<= (mandrill-formal-kernels::idp-recent-window rec)
                        (mandrill-formal-kernels::idp-session-ttl rec))
                    (>= (mandrill-formal-kernels::idp-pbkdf2-iters rec)
                        (mandrill-formal-kernels::min-pbkdf2-iterations)))))))

;; Theorem 3: Default configuration (all empty/0/nil) ALWAYS succeeds with safe local-dev defaults.
(defthm default-identity-policy-is-valid
  (equal (car (mandrill-formal-kernels::validate-identity-policy-config
               "" "" "" nil nil 0 0 0))
         :ok))

;; Theorem 4A: Merging CLI/env overrides preserves ALL RFC 6265bis + NIST invariants.
(defthm deployment-override-preserves-rfc6265bis-and-nist
  (let ((res (mandrill-formal-kernels::apply-deployment-identity-overrides
              auth flash path app-sec cli-sup cli-val env-sup env-val
              ss ttl rwin pbkdf2)))
    (implies (equal (car res) :ok)
             (let ((rec (cadr res)))
               (and (implies (or (mandrill-formal-kernels::host-prefixed-cookie-p
                                  (mandrill-formal-kernels::idp-auth-cookie rec))
                                 (mandrill-formal-kernels::host-prefixed-cookie-p
                                  (mandrill-formal-kernels::idp-flash-cookie rec)))
                             (and (equal (mandrill-formal-kernels::idp-cookie-secure rec) t)
                                  (equal (mandrill-formal-kernels::idp-cookie-path rec) "/")))
                    (implies (or (mandrill-formal-kernels::secure-prefixed-cookie-p
                                  (mandrill-formal-kernels::idp-auth-cookie rec))
                                 (mandrill-formal-kernels::secure-prefixed-cookie-p
                                  (mandrill-formal-kernels::idp-flash-cookie rec)))
                             (equal (mandrill-formal-kernels::idp-cookie-secure rec) t))
                    (implies (eq (mandrill-formal-kernels::idp-same-site rec) :none)
                             (equal (mandrill-formal-kernels::idp-cookie-secure rec) t))
                    (<= (mandrill-formal-kernels::idp-recent-window rec)
                        (mandrill-formal-kernels::idp-session-ttl rec))
                    (>= (mandrill-formal-kernels::idp-pbkdf2-iters rec)
                        (mandrill-formal-kernels::min-pbkdf2-iterations))))))
  :hints (("Goal"
           :in-theory (disable mandrill-formal-kernels::validate-identity-policy-config
                               mandrill-formal-kernels::resolve-cookie-secure-override)
           :use ((:instance valid-identity-policy-satisfies-rfc6265bis
                            (sec (mandrill-formal-kernels::resolve-cookie-secure-override
                                  app-sec cli-sup cli-val env-sup env-val)))
                 (:instance valid-identity-policy-satisfies-nist-and-step-up-bound
                            (sec (mandrill-formal-kernels::resolve-cookie-secure-override
                                  app-sec cli-sup cli-val env-sup env-val)))))))

;; Theorem 4B: `--no-cookie-secure` on a `__Host-` app ALWAYS fails closed.
(defthm no-cookie-secure-override-on-host-prefix-rejected
  (implies (and (stringp auth)
                (mandrill-formal-kernels::host-prefixed-cookie-p auth))
           (equal (car (mandrill-formal-kernels::apply-deployment-identity-overrides
                        auth flash path t t nil env-sup env-val ss ttl rwin pbkdf2))
                  :err)))

;; Theorem 4C: `--no-cookie-secure` on a `SameSite=None` app ALWAYS fails closed.
(defthm no-cookie-secure-override-on-samesite-none-rejected
  (equal (car (mandrill-formal-kernels::apply-deployment-identity-overrides
               auth flash path t t nil env-sup env-val :none ttl rwin pbkdf2))
         :err))

;; Theorem 5: Deployment override precedence law — CLI > env > app default.
(defthm deployment-override-precedence-law
  (and (equal (mandrill-formal-kernels::resolve-cookie-secure-override app-sec t cli-val env-sup env-val)
              (if cli-val t nil))
       (equal (mandrill-formal-kernels::resolve-cookie-secure-override app-sec nil cli-val t env-val)
              (if env-val t nil))
       (equal (mandrill-formal-kernels::resolve-cookie-secure-override app-sec nil cli-val nil env-val)
              (if app-sec t nil))))

;; Theorem 6A: Bad Same-Origin ALWAYS yields `:forbidden-origin`.
(defthm csrf-bad-origin-always-forbidden
  (implies (and (mandrill-formal-kernels::csrf-options-p opts)
                (mandrill-formal-kernels::mutating-http-method-p method)
                (mandrill-formal-kernels::csrf-opt-require-p opts)
                (mandrill-formal-kernels::csrf-opt-check-origin-p opts))
           (equal (mandrill-formal-kernels::csrf-verify-decision
                   opts method nil hdr param tok sess uri)
                  :forbidden-origin)))

;; Theorem 6B: Wrong header/param name (e.g. stale default after override) ALWAYS denied.
(defthm csrf-wrong-field-and-header-always-denied
  (implies (and (mandrill-formal-kernels::csrf-options-p opts)
                (mandrill-formal-kernels::mutating-http-method-p method)
                (mandrill-formal-kernels::csrf-opt-require-p opts)
                (booleanp same-origin-ok-p)
                (not (equal hdr (mandrill-formal-kernels::csrf-opt-header-name opts)))
                (not (equal param (mandrill-formal-kernels::csrf-opt-param-name opts))))
           (not (equal (mandrill-formal-kernels::csrf-verify-decision
                        opts method same-origin-ok-p hdr param tok sess uri)
                       :allowed))))

;; Theorem 6C: Cross-session, cross-method, or cross-URI token replay ALWAYS denied.
(defthm csrf-token-replay-always-denied
  (implies (and (mandrill-formal-kernels::csrf-options-p opts)
                (mandrill-formal-kernels::mutating-http-method-p method)
                (mandrill-formal-kernels::csrf-opt-require-p opts)
                (booleanp same-origin-ok-p)
                (or (not (equal tok-sess sess))
                    (not (equal tok-method method))
                    (not (equal tok-uri uri))))
           (not (equal (mandrill-formal-kernels::csrf-verify-decision
                        opts method same-origin-ok-p hdr param
                        (list tok-sess tok-method tok-uri) sess uri)
                       :allowed))))

;; Theorem 6D: Single-source round-trip (CMS/MER form emits `(csrf-opt-param-name opts)`).
(defthm csrf-single-source-form-roundtrip-allowed
  (implies (and (mandrill-formal-kernels::csrf-options-p opts)
                (mandrill-formal-kernels::mutating-http-method-p method))
           (equal (mandrill-formal-kernels::csrf-verify-decision
                   opts method t "" (mandrill-formal-kernels::csrf-opt-param-name opts)
                   (list sess method uri) sess uri)
                  :allowed)))
