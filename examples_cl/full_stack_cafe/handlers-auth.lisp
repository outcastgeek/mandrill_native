;;;; examples_cl/full_stack_cafe/handlers-auth.lisp
;;;;
;;;; Hardened `identity_rs` Auth & Antiforgery API on `cl/effect_ring`:
;;;; - `POST /identity/register` — unprivileged signup + `"customer"` role only
;;;; - `POST /identity/login`    — `remember!` signed cookie + fresh method+URI CSRF token
;;;; - `GET  /identity/csrf`     — method+URI-bound `ProtectedRequestGrant` CSRF token (`?method=&uri=`)
;;;; - `POST /identity/logout`   — `forget!` session revocation + cookie clearing
;;;;
;;;; Native browser form POSTs (urlencoded) redirect with 303; JSON API clients get bare Ring JSON maps.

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

(def-fn %auth-error-flash ((req (MerRequest CafeRootResource)) (err MerError) -> (Effect MerEnv MerError :string))
  (match err
    ((mer:HttpConflict _)     (t! req :auth_flash_account_exists))
    ((mer:HttpUnauthorized _) (t! req :auth_flash_invalid_credentials))
    ((mer:HttpBadRequest _)   (t! req :auth_flash_invalid_input))
    (_                        (t! req :auth_flash_generic_error))))

(def-fn %login-destination ((req (MerRequest CafeRootResource)) (hdrs (:list srv:HeaderPair)) -> (Effect MerEnv MerError :string))
  "Choose the post-login landing page from the minted session cookie's live permissions."
  (let ((next (get-in req (:query-params :next) "")))
    (if (and (str-starts-with? next "/") (not (str-starts-with? next "//")))
        (eff:eff-succeed next)
        (do
          (pickup-url <- (url-path req :pickup-page))
          (dash-url   <- (url-path req :dashboard-page))
          (let ((cookie-pair (mer:first-set-cookie-pair hdrs)))
            (if (str-empty? cookie-pair)
                (eff:eff-succeed pickup-url)
                (eff:eff-catch-all
                 (do
                   (ctx <- (id:identity-authenticate-cookie cookie-pair))
                   (eff:eff-succeed
                    (if (cafe-list-member? "dashboard.view" (id:auth-ctx-permissions ctx))
                        dash-url
                        pickup-url)))
                 (fn (_) (eff:eff-succeed pickup-url)))))))))

(def-handler identity-register-view (req)
  (let html? = (%html-form-request? req))
  (eff:eff-catch-all
   (do
     (login-url <- (url-path req :login-page))
     (inp <- (decode-body AuthCredentialsInput-schema req))
     (let username = (.username inp))
     (let password = (.password inp))
     (signup-res <- (eff:eff-fold (id:identity-signup username password) Err Ok))
     (uid <- (match signup-res
               ((Err id-err)
                (if (%identity-conflict? id-err)
                    (eff:eff-fail (mer:HttpConflict "account_exists"))
                    (eff:eff-fail (mer:HttpBadRequest (id:identity-error-message id-err)))))
               ((Ok uid) (eff:eff-succeed uid))))
     ;; Public registration strictly assigns unprivileged `"customer"` role only.
     (_ <- (id:identity-assign-user-role (id:identity-user-id-raw uid) "customer"))
     (if html?
         (do
           (msg <- (t! req :auth_flash_registered :user username))
           (flash-redirect! req login-url msg))
         (:status 201 :json (AuthRegisterJson True username "customer"))))
   (fn (err)
     (if html?
         (do
           (login-url <- (url-path req :login-page))
           (msg <- (%auth-error-flash req err))
           (flash-redirect! req login-url msg))
         (eff:eff-fail err)))))

(def-handler identity-login-view (req)
  (let html? = (%html-form-request? req))
  (eff:eff-catch-all
   (do
     (inp  <- (decode-body AuthCredentialsInput-schema req))
     (hdrs <- (eff:eff-catch-all (remember! req (.username inp) (.password inp))
                                 (fn (_) (eff:eff-fail (mer:HttpUnauthorized "invalid_credentials")))))
     (dest <- (%login-destination req hdrs))
     (if html?
         (:status 303 :redirect dest)
         (do
           (tok <- (csrf-token-for-headers req hdrs "POST" (mer:route-pattern :orders)))
           (:status 200
            :headers (:cache-control "no-store")
            :json (AuthLoginJson True (.username inp) tok dest)))))
   (fn (err)
     (if html?
         (do
           (login-url <- (url-path req :login-page))
           (msg <- (%auth-error-flash req err))
           (flash-redirect! req login-url msg))
         (eff:eff-fail err)))))

(def-handler identity-csrf-view ((:query (q CsrfQueryInput-schema) :as req))
  (let raw-method = (str:upcase (.method q)))
  (let raw-uri    = (.uri q))
  (tok <- (maybe-csrf req
                      (if (str-empty? raw-method) "POST" raw-method)
                      (if (str-empty? raw-uri) (mer:route-pattern :orders) raw-uri)))
  (require (non-empty? tok) (mer:HttpUnauthorized "unauthorized"))
  (:status 200 :headers (:cache-control "no-store") :json (CsrfJson tok)))

(def-handler identity-logout-view (req)
  (authed? <- (authenticated? req))
  (require authed? (mer:HttpUnauthorized "unauthorized"))
  (_ <- (forget! req))
  (:status 200 :headers (:cache-control "no-store") :json (LogoutJson True)))
