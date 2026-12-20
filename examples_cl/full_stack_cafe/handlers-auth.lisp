;;;; examples_cl/full_stack_cafe/handlers-auth.lisp
;;;;
;;;; Hardened `identity_rs` Auth & Antiforgery API (`:renderer :json` + `EXCVIEW`):
;;;; - `POST /identity/register` — unprivileged signup + `"customer"` role only
;;;; - `POST /identity/login`    — `remember!` signed cookie + fresh method+URI CSRF token
;;;; - `GET  /identity/csrf`     — method+URI-bound `ProtectedRequestGrant` CSRF token (`?method=&uri=`)
;;;; - `POST /identity/logout`   — `forget!` session revocation + cookie clearing

(cl:in-package #:full-stack-cafe)

(def-schema AuthCredentialsInput
  (:map
    (:username (:string :trim t :min 1 :error "missing_credentials"))
    (:password (:string :min 1 :error "missing_credentials"))))

(def-schema CsrfQueryInput
  (:map
    (:method (:string :trim t :default "POST"))
    (:uri    (:string :trim t :default ""))))

(def-fn %identity-conflict? ((err id:IdentityError) -> :bool)
  (match err
    ((id:IdentityConflict _) True)
    (_                       False)))

(def-handler identity-register-view ((req (MerRequest CafeRootResource)))
  (inp <- (decode-body AuthCredentialsInput-schema req))
  (let username = (.username inp))
  (let password = (.password inp))
  (signup-res <- (eff:eff-fold (id:identity-signup username password) Err Ok))
  (match signup-res
    ((Err id-err)
     (if (%identity-conflict? id-err)
         (eff:eff-fail (mer:HttpConflict "account_exists"))
         (eff:eff-fail (mer:HttpBadRequest (id:identity-error-message id-err)))))
    ((Ok uid)
     (do
       ;; Public registration strictly assigns unprivileged `"customer"` role only.
       (_ <- (mer-lift (id:identity-assign-user-role (id:identity-user-id-raw uid) "customer")))
       (resp <- (render-json req (AuthRegisterJson True username "customer")))
       (eff:eff-succeed (with-status resp 201))))))

(def-handler identity-login-view ((req (MerRequest CafeRootResource)))
  (inp  <- (decode-body AuthCredentialsInput-schema req))
  (hdrs <- (eff:eff-catch-all (remember! req (.username inp) (.password inp))
                              (fn (_) (eff:eff-fail (mer:HttpUnauthorized "invalid_credentials")))))
  (tok  <- (csrf-token-for-headers req hdrs "POST" (mer:route-pattern :orders)))
  (resp <- (render-json req (AuthLoginJson True (.username inp) tok)))
  (eff:eff-succeed (with-header resp :cache-control "no-store")))

(def-handler identity-csrf-view ((req (MerRequest CafeRootResource)))
  (q <- (decode-query CsrfQueryInput-schema req))
  (let raw-method = (str:upcase (.method q)))
  (let raw-uri    = (.uri q))
  (tok <- (maybe-csrf req
                      (if (str-empty? raw-method) "POST" raw-method)
                      (if (str-empty? raw-uri) (mer:route-pattern :orders) raw-uri)))
  (require (non-empty? tok) (mer:HttpUnauthorized "unauthorized"))
  (resp <- (render-json req (CsrfJson tok)))
  (eff:eff-succeed (with-header resp :cache-control "no-store")))

(def-handler identity-logout-view ((req (MerRequest CafeRootResource)))
  (authed? <- (authenticated? req))
  (require authed? (mer:HttpUnauthorized "unauthorized"))
  (_ <- (forget! req))
  (resp <- (render-json req (LogoutJson True)))
  (eff:eff-succeed (with-header resp :cache-control "no-store")))
