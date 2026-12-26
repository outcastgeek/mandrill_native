;;;; cl/formal/kernels/identity-policy-kernel.lisp
;;;;
;;;; Domain 8: Guard-verified pure ANSI-CL cross-FFI identity cookie policy
;;;; (RFC 6265 / RFC 6265bis), NIST SP 800-132 PBKDF2 + step-up TTL bounds,
;;;; CLI/env override merge safety, and single-source CSRF binding kernel.
;;;;
;;;; Certified in ACL2 8.7 (`:verify-guards t`, 0 `skip-proofs`, 0 ttags) and
;;;; executed natively in SBCL by `cl/mer/configurator.lisp` and
;;;; `cl/mer/router-compiler.lisp` (exact 1:1 twin of Rust `IdentityPolicyConfig`).

(in-package "MANDRILL-FORMAL-KERNELS")

;;; Defaults & Security Floors matching `crates/mandrill_runtime/src/identity.rs`

(defun default-auth-cookie-name ()     (declare (xargs :guard t :verify-guards t)) "mandrill_auth")
(defun default-flash-cookie-name ()    (declare (xargs :guard t :verify-guards t)) "mandrill_session")
(defun default-cookie-path ()          (declare (xargs :guard t :verify-guards t)) "/")
(defun default-session-ttl-secs ()     (declare (xargs :guard t :verify-guards t)) 86400)
(defun default-recent-window-secs ()   (declare (xargs :guard t :verify-guards t)) 900)
(defun min-pbkdf2-iterations ()        (declare (xargs :guard t :verify-guards t)) 10000)

;;; 1. RFC 6265 / RFC 6265bis Pure Character & Prefix Validators --------------

(defun rfc6265-tchar-code-p (code)
  "RFC 6265 §4.1.1 / RFC 9110 token byte: ASCII graphic (33..126) excluding separators."
  (declare (xargs :guard (natp code) :verify-guards t))
  (and (>= code 33)
       (<= code 126)
       (not (equal code 40))  ; (
       (not (equal code 41))  ; )
       (not (equal code 60))  ; <
       (not (equal code 62))  ; >
       (not (equal code 64))  ; @
       (not (equal code 44))  ; ,
       (not (equal code 59))  ; ;
       (not (equal code 58))  ; :
       (not (equal code 92))  ; \
       (not (equal code 34))  ; "
       (not (equal code 47))  ; /
       (not (equal code 91))  ; [
       (not (equal code 93))  ; ]
       (not (equal code 63))  ; ?
       (not (equal code 61))  ; =
       (not (equal code 123)) ; {
       (not (equal code 125)) ; }
       ))

(defun rfc6265-cookie-name-scan (s idx)
  (declare (xargs :guard (and (stringp s) (natp idx) (<= idx (length s)))
                  :measure (nfix (- (length s) (nfix idx)))
                  :verify-guards t))
  (if (not (and (stringp s) (natp idx) (< idx (length s))))
      t
    (and (rfc6265-tchar-code-p (char-code (char s idx)))
         (rfc6265-cookie-name-scan s (+ idx 1)))))

(defun valid-rfc6265-cookie-name-p (s)
  (declare (xargs :guard t :verify-guards t))
  (and (stringp s)
       (> (length s) 0)
       (rfc6265-cookie-name-scan s 0)))

(defun string-has-prefix-at-p (s prefix idx)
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
         (string-has-prefix-at-p s prefix (+ idx 1)))))

(defun string-starts-with-p (s prefix)
  (declare (xargs :guard (and (stringp s) (stringp prefix)) :verify-guards t))
  (and (<= (length prefix) (length s))
       (string-has-prefix-at-p s prefix 0)))

(defun host-prefixed-cookie-p (name)
  (declare (xargs :guard (stringp name) :verify-guards t))
  (string-starts-with-p name "__Host-"))

(defun secure-prefixed-cookie-p (name)
  (declare (xargs :guard (stringp name) :verify-guards t))
  (string-starts-with-p name "__Secure-"))

(defun cookie-path-chars-ok-p (s idx)
  (declare (xargs :guard (and (stringp s) (natp idx) (<= idx (length s)))
                  :measure (nfix (- (length s) (nfix idx)))
                  :verify-guards t))
  (if (not (and (stringp s) (natp idx) (< idx (length s))))
      t
    (let ((code (char-code (char s idx))))
      (and (not (equal code 59)) ; ;
           (not (equal code 13)) ; CR
           (not (equal code 10)) ; LF
           (cookie-path-chars-ok-p s (+ idx 1))))))

(defun valid-cookie-path-p (path)
  (declare (xargs :guard t :verify-guards t))
  (and (stringp path)
       (> (length path) 0)
       (equal (char path 0) #\/)
       (cookie-path-chars-ok-p path 0)))

(defun valid-same-site-p (ss)
  (declare (xargs :guard t :verify-guards t))
  (if (or (eq ss :lax) (eq ss :strict) (eq ss :none)) t nil))

;;; 2. Effective IdentityPolicyConfig Resolution & Fail-Closed Validation -----

(defun identity-policy-record-p (rec)
  "8-tuple `(auth-cookie flash-cookie cookie-path cookie-secure same-site session-ttl recent-window pbkdf2-iters)`."
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp rec)
       (equal (len rec) 8)
       (stringp (nth 0 rec))
       (stringp (nth 1 rec))
       (stringp (nth 2 rec))
       (booleanp (nth 3 rec))
       (valid-same-site-p (nth 4 rec))
       (integerp (nth 5 rec))
       (integerp (nth 6 rec))
       (integerp (nth 7 rec))))

(defun make-identity-policy-record (auth flash path secure ss ttl rwin pbkdf2)
  (declare (xargs :guard (and (stringp auth) (stringp flash) (stringp path)
                              (booleanp secure) (valid-same-site-p ss)
                              (integerp ttl) (integerp rwin) (integerp pbkdf2))
                  :verify-guards t))
  (list auth flash path secure ss ttl rwin pbkdf2))

(defun idp-auth-cookie   (r) (declare (xargs :guard (identity-policy-record-p r) :verify-guards t)) (nth 0 r))
(defun idp-flash-cookie  (r) (declare (xargs :guard (identity-policy-record-p r) :verify-guards t)) (nth 1 r))
(defun idp-cookie-path   (r) (declare (xargs :guard (identity-policy-record-p r) :verify-guards t)) (nth 2 r))
(defun idp-cookie-secure (r) (declare (xargs :guard (identity-policy-record-p r) :verify-guards t)) (nth 3 r))
(defun idp-same-site     (r) (declare (xargs :guard (identity-policy-record-p r) :verify-guards t)) (nth 4 r))
(defun idp-session-ttl   (r) (declare (xargs :guard (identity-policy-record-p r) :verify-guards t)) (nth 5 r))
(defun idp-recent-window (r) (declare (xargs :guard (identity-policy-record-p r) :verify-guards t)) (nth 6 r))
(defun idp-pbkdf2-iters  (r) (declare (xargs :guard (identity-policy-record-p r) :verify-guards t)) (nth 7 r))

(defun validate-identity-policy-config (auth-cookie flash-cookie cookie-path
                                        cookie-secure same-site
                                        session-ttl-secs recent-auth-window-secs
                                        pbkdf2-iterations)
  "Resolve defaults (empty string / 0 -> authoritative default) and enforce ALL
RFC 6265 / RFC 6265bis + NIST SP 800-132 + step-up TTL invariants fail-closed.
Returns `(:ok resolved-record)` or `(:err reason-keyword)`.
Exact 1:1 twin of Rust `IdentityPolicyConfig::from_c_config` + `validate`."
  (declare (xargs :guard t :verify-guards t))
  (let* ((eff-auth  (if (or (null auth-cookie) (equal auth-cookie ""))
                        (default-auth-cookie-name)
                      auth-cookie))
         (eff-flash (if (or (null flash-cookie) (equal flash-cookie ""))
                        (default-flash-cookie-name)
                      flash-cookie))
         (eff-path  (if (or (null cookie-path) (equal cookie-path ""))
                        (default-cookie-path)
                      cookie-path))
         (eff-sec   (if cookie-secure t nil))
         (eff-ss    (if (null same-site) :lax same-site)))
    (cond
      ((not (valid-rfc6265-cookie-name-p eff-auth))
       (list :err :invalid-auth-cookie-name))
      ((not (valid-rfc6265-cookie-name-p eff-flash))
       (list :err :invalid-flash-cookie-name))
      ((equal eff-auth eff-flash)
       (list :err :duplicate-cookie-names))
      ((not (valid-cookie-path-p eff-path))
       (list :err :invalid-cookie-path))
      ((not (valid-same-site-p eff-ss))
       (list :err :invalid-same-site))
      ((and (or (host-prefixed-cookie-p eff-auth)
                (host-prefixed-cookie-p eff-flash))
            (or (not eff-sec) (not (equal eff-path "/"))))
       (list :err :host-prefix-requires-secure-and-root-path))
      ((and (or (secure-prefixed-cookie-p eff-auth)
                (secure-prefixed-cookie-p eff-flash))
            (not eff-sec))
       (list :err :secure-prefix-requires-secure))
      ((and (eq eff-ss :none) (not eff-sec))
       (list :err :samesite-none-requires-secure))
      ((not (or (null session-ttl-secs) (integerp session-ttl-secs)))
       (list :err :invalid-session-ttl))
      ((and (integerp session-ttl-secs) (< session-ttl-secs 0))
       (list :err :non-positive-session-ttl))
      ((not (or (null recent-auth-window-secs) (integerp recent-auth-window-secs)))
       (list :err :invalid-recent-auth-window))
      ((and (integerp recent-auth-window-secs) (< recent-auth-window-secs 0))
       (list :err :non-positive-recent-auth-window))
      ((not (or (null pbkdf2-iterations) (integerp pbkdf2-iterations)))
       (list :err :invalid-pbkdf2-iterations))
      ((and (integerp pbkdf2-iterations)
            (not (equal pbkdf2-iterations 0))
            (< pbkdf2-iterations (min-pbkdf2-iterations)))
       (list :err :pbkdf2-below-nist-floor))
      (t
       (let* ((eff-ttl (if (or (null session-ttl-secs) (equal session-ttl-secs 0))
                           (default-session-ttl-secs)
                         session-ttl-secs))
              (default-rwin (if (<= (default-recent-window-secs) eff-ttl)
                                (default-recent-window-secs)
                              eff-ttl))
              (eff-rwin (if (or (null recent-auth-window-secs) (equal recent-auth-window-secs 0))
                            default-rwin
                          recent-auth-window-secs))
              (eff-pbkdf2 (if (or (null pbkdf2-iterations) (equal pbkdf2-iterations 0))
                              (min-pbkdf2-iterations)
                            pbkdf2-iterations)))
         (if (> eff-rwin eff-ttl)
             (list :err :recent-window-exceeds-session-ttl)
           (list :ok (make-identity-policy-record
                      eff-auth eff-flash eff-path eff-sec eff-ss
                      eff-ttl eff-rwin eff-pbkdf2))))))))

(defun resolve-cookie-secure-override (app-secure cli-override-supplied-p cli-override-val
                                       env-override-supplied-p env-override-val)
  "Authoritative deployment override precedence: CLI flag > MER_COOKIE_SECURE env > app def-app default."
  (declare (xargs :guard t :verify-guards t))
  (cond
    (cli-override-supplied-p (if cli-override-val t nil))
    (env-override-supplied-p (if env-override-val t nil))
    (t                       (if app-secure t nil))))

(defun apply-deployment-identity-overrides (auth-cookie flash-cookie cookie-path
                                            app-secure cli-supplied-p cli-val
                                            env-supplied-p env-val
                                            same-site session-ttl recent-window pbkdf2)
  "Apply CLI/env overrides and IMMEDIATELY re-validate through `validate-identity-policy-config`."
  (declare (xargs :guard t :verify-guards t))
  (let ((eff-sec (resolve-cookie-secure-override
                  app-secure cli-supplied-p cli-val env-supplied-p env-val)))
    (validate-identity-policy-config
     auth-cookie flash-cookie cookie-path eff-sec same-site
     session-ttl recent-window pbkdf2)))

;;; 3. Single-Source CSRF Binding & Mutating-Method Guard Kernel --------------

(defun mutating-http-method-p (m)
  (declare (xargs :guard t :verify-guards t))
  (if (or (eq m :post) (eq m :put) (eq m :patch) (eq m :delete)) t nil))

(defun csrf-options-p (opts)
  "4-tuple `(require-p check-origin-p header-name param-name)`."
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp opts)
       (equal (len opts) 4)
       (booleanp (nth 0 opts))
       (booleanp (nth 1 opts))
       (stringp (nth 2 opts))
       (> (length (nth 2 opts)) 0)
       (stringp (nth 3 opts))
       (> (length (nth 3 opts)) 0)))

(defun csrf-opt-require-p      (o) (declare (xargs :guard (csrf-options-p o) :verify-guards t)) (nth 0 o))
(defun csrf-opt-check-origin-p (o) (declare (xargs :guard (csrf-options-p o) :verify-guards t)) (nth 1 o))
(defun csrf-opt-header-name    (o) (declare (xargs :guard (csrf-options-p o) :verify-guards t)) (nth 2 o))
(defun csrf-opt-param-name     (o) (declare (xargs :guard (csrf-options-p o) :verify-guards t)) (nth 3 o))

(defun csrf-token-bound-matches-p (token-triple req-session req-method req-uri)
  "Exact model of HMAC-SHA256 `ProtectedRequestGrant` binding: token minted for
`(tok-sess tok-method tok-uri)` validates iff all 3 components match the request."
  (declare (xargs :guard t :verify-guards t))
  (and (true-listp token-triple)
       (equal (len token-triple) 3)
       (equal (nth 0 token-triple) req-session)
       (equal (nth 1 token-triple) req-method)
       (equal (nth 2 token-triple) req-uri)))

(defun csrf-verify-decision (opts method same-origin-ok-p supplied-header-name
                             supplied-param-name token-triple
                             req-session req-uri)
  "Fail-closed CSRF verification using single-source `CsrfOptions`:
- Safe methods (`GET`/`HEAD`/`OPTIONS`) pass.
- Mutating methods with `require-p=t` require Same-Origin (when `check-origin-p=t`),
  token delivered via the exact configured `header-name` or `param-name`,
  and exact `(req-session, method, req-uri)` token binding."
  (declare (xargs :guard (and (csrf-options-p opts)
                              (booleanp same-origin-ok-p))
                  :verify-guards t))
  (cond
    ((not (mutating-http-method-p method))
     :allowed)
    ((not (csrf-opt-require-p opts))
     :allowed)
    ((and (csrf-opt-check-origin-p opts) (not same-origin-ok-p))
     :forbidden-origin)
    ((not (or (equal supplied-header-name (csrf-opt-header-name opts))
              (equal supplied-param-name (csrf-opt-param-name opts))))
     :forbidden-missing-token)
    ((not (csrf-token-bound-matches-p token-triple req-session method req-uri))
     :forbidden-invalid-token)
    (t :allowed)))
