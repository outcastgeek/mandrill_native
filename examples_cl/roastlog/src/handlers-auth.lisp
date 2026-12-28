;;;; handlers-auth.lisp
(cl:in-package #:roastlog)

(def-schema CredentialsInput
  (:map
   (:username (:string :trim t :min 1 :error "missing_credentials"))
   (:password (:string :min 1 :error "missing_credentials"))))

(def-schema CsrfQueryInput
  (:map
   (:method (:string :trim t :default "POST"))
   (:uri    (:string :trim t :default ""))))

(def-handler auth-register-view ((req (MerRequest RoastRoot)))
  (inp <- (decode-body CredentialsInput-schema req))
  (res <- (eff:eff-fold (id:identity-signup (.username inp) (.password inp))
                        Err Ok))
  (match res
    ((Err (id:IdentityConflict _)) (eff:eff-fail (mer:HttpConflict "account_exists")))
    ((Err id-err) (eff:eff-fail (mer:HttpBadRequest
                                 (id:identity-error-message id-err))))
    ((Ok uid)
     (do
      ;; Strictly unprivileged role on public registration!
      (_ <- (id:identity-assign-user-role
             (id:identity-user-id-raw uid) "taster"))
      (:status 201 :json (RegisterOkJson True (.username inp) "taster"))))))

(def-handler auth-login-view ((req (MerRequest RoastRoot)))
  (inp <- (decode-body CredentialsInput-schema req))
  ;; remember! verifies PBKDF2 password hash, creates DB session + antiforgery secret,
  ;; attaches Set-Cookie: ...; HttpOnly; SameSite=Lax, and clears reified request identity.
  (hdrs <- (eff:eff-catch-all
            (remember! req (.username inp) (.password inp))
            (fn (_)
              (eff:eff-fail
               (mer:HttpUnauthorized "invalid_credentials")))))
  ;; Mint an initial method+URI-bound CSRF token bound to the newly issued session cookie
  (tok <- (csrf-token-for-headers req hdrs "POST" (mer:route-pattern :api-batches)))
  (:status 200
   :headers (:cache-control "no-store")
   :json (LoginOkJson True (.username inp) tok)))

(def-handler auth-csrf-view ((req (MerRequest RoastRoot)))
  (q   <- (decode-query CsrfQueryInput-schema req))
  )
