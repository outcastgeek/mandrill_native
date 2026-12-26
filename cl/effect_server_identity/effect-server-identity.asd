;;;; cl/effect_server_identity/effect-server-identity.asd
;;;;
;;;; Hardened `identity_rs` + `crates/effect_server_identity` package in SBCL 2.6 + Coalton 0.2:
;;;; - Sealed nominal proof grants (`SelfGrant`, `RecentSelfGrant`, `ProtectedRequestGrant`,
;;;;   `PermissionGrant`, `RoleGrant`, `ScopeGrant`, `ConcurrencyStamp`)
;;;; - Live DB `effect_identity_role_claims` + TOCTOU `policy_revision` revalidation
;;;; - Unprivileged-only signup (ZERO self-minted admin roles/claims)
;;;; - Declarative D19 auth route module spec (`POST /signup`, `POST /login`, `POST /logout`,
;;;;   `GET /me`, `POST /csrf`) and Encrypt-then-MAC `encrypted-cookie-session-factory`.

(asdf:defsystem "effect-server-identity"
  :description "Hardened identity_rs grants, live DB RoleClaimAuthorizationPolicy with TOCTOU revision revalidation, method+URI-bound ProtectedRequestGrant CSRF, D19 auth routes, and encrypted cookie sessions in SBCL 2.6 + Coalton 0.2"
  :version "0.1.0"
  :depends-on ("coalton"
               "mandrill-ffi"
               "mandrill-formal-kernels"
               "effect"
               "effect-sql")
  :serial t
  :around-compile (lambda (next)
                    (let ((asdf:*compile-file-warnings-behaviour* :error)
                          (asdf:*compile-file-failure-behaviour* :error))
                      (funcall next)))
  :components
  ((:file "package")
   (:file "grants")
   (:file "policy")
   (:file "endpoints")
   (:file "workflows")))
