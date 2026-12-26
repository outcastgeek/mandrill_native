;;;; examples_cl/full_stack_cafe/handlers-admin.lisp
;;;;
;;;; All 10 Live `identity_rs` RBAC Admin API Endpoints on `cl/effect_ring`:
;;;; - `GET/POST /admin/roles`, `POST /admin/roles/{rename,delete,claims/add,claims/remove}`
;;;; - `GET /admin/accounts`, `POST /admin/accounts/{roles/assign,roles/revoke,claims/add,claims/remove}`
;;;;
;;;; Native browser form POSTs redirect with 303 + localized encrypted flash; JSON API
;;;; clients receive bare Ring keywordized JSON maps with exact HTTP status codes.

(cl:in-package #:full-stack-cafe)

;;; Malli Admin Input Schemas (Malli `:uuid`, `:trim`, `:default`, `:error`) --

(def-schema AdminCreateRoleInput
  (:map
    (:name     (:string :trim t :min 1 :error "missing_role_name"))
    (:password (:string :default ""))))

(def-schema AdminRenameRoleInput
  (:map
    (:role-id           (:uuid   :error "invalid_role_id"))
    (:new-name          (:string :trim t :min 1 :error "missing_new_name"))
    (:concurrency-stamp (:string :trim t :default ""))
    (:password          (:string :default ""))))

(def-schema AdminDeleteRoleInput
  (:map
    (:role-id           (:uuid   :error "invalid_role_id"))
    (:concurrency-stamp (:string :trim t :default ""))
    (:password          (:string :default ""))))

(def-schema AdminRoleClaimInput
  (:map
    (:role-id           (:uuid   :error "invalid_role_id"))
    (:claim-type        (:string :trim t :min 1 :default "permission" :error "missing_claim"))
    (:claim-value       (:string :trim t :min 1 :error "missing_claim"))
    (:concurrency-stamp (:string :trim t :default ""))))

(def-schema AdminUserRoleInput
  (:map
    (:user-id   (:uuid   :error "invalid_user_id"))
    (:role-name (:string :trim t :min 1 :error "missing_role_name"))))

(def-schema AdminUserClaimInput
  (:map
    (:user-id     (:uuid   :error "invalid_user_id"))
    (:claim-type  (:string :trim t :min 1 :default "permission" :error "missing_claim"))
    (:claim-value (:string :trim t :min 1 :error "missing_claim"))))

(def-fn %admin-lift ((eff-op (Effect MerEnv id:IdentityError :a)) -> (Effect MerEnv MerError :a))
  "Map `IdentityConflict` -> `concurrency_conflict` for client-facing admin optimistic locking."
  (eff:eff-map-error
   (fn (err)
     (match err
       ((id:IdentityConflict _) (mer:HttpConflict "concurrency_conflict"))
       (_                       (into-mer-error err))))
   eff-op))

(def-fn %admin-error-flash ((req (MerRequest CafeRootResource)) (err MerError)
                            -> (Effect MerEnv MerError :string))
  (match err
    ((mer:HttpUnauthorized msg)
     (cond
       ((str-contains? msg "stepup_password_required")
        (t! req :admin_flash_stepup_required))
       ((str-contains? msg "stepup_invalid_credentials")
        (t! req :admin_flash_stepup_invalid))
       (True
        (t! req :admin_flash_unauthorized))))
    ((mer:HttpConflict _)   (t! req :admin_flash_conflict))
    ((mer:HttpForbidden _)  (t! req :admin_flash_forbidden))
    ((mer:HttpNotFound _)   (t! req :admin_flash_not_found))
    ((mer:HttpBadRequest _) (t! req :admin_flash_bad_input))
    (_                      (t! req :admin_flash_generic))))

;;; Roles Admin (`GET/POST /admin/roles`, rename, delete, claims) -------------

(def-handler admin-list-roles-view (req)
  (let _ = req)
  (roles <- (id:identity-list-roles))
  (eff:eff-succeed
   (AdminRolesListJson
    (map (fn (r) (AdminRoleItemJson (id:role-record-id r) (id:role-record-name r) (id:role-record-stamp r)))
         roles)
    None)))

(def-handler admin-create-role-view (req)
  (let html? = (%html-form-request? req))
  (roles-url <- (url-path req :admin-roles-page))
  (eff:eff-catch-all
   (do
     (inp <- (decode-body AdminCreateRoleInput-schema req))
     (require-stepup-password! req (.password inp))
     (out <- (%admin-lift (id:identity-create-role (.name inp))))
     (if html?
         (do
           (msg <- (t! req :admin_flash_role_created :name (.name inp)))
           (flash-redirect! req roles-url msg))
         (:status 201
          :json (AdminRoleItemJson (id:role-outcome-id out) (.name inp)
                                   (id:concurrency-stamp-raw (id:role-outcome-stamp out))))))
   (fn (err)
     (if html?
         (do (msg <- (%admin-error-flash req err))
             (flash-redirect! req roles-url msg))
         (eff:eff-fail err)))))

(def-handler admin-rename-role-view (req)
  (let html? = (%html-form-request? req))
  (roles-url <- (url-path req :admin-roles-page))
  (eff:eff-catch-all
   (do
     (inp <- (decode-body AdminRenameRoleInput-schema req))
     (require-stepup-password! req (.password inp))
     (new-stamp <- (%admin-lift (id:identity-rename-role (.role-id inp) (.concurrency-stamp inp) (.new-name inp))))
     (if html?
         (do
           (msg <- (t! req :admin_flash_role_renamed :name (.new-name inp)))
           (flash-redirect! req roles-url msg))
         (:status 200 :json (AdminRoleItemJson (.role-id inp) (.new-name inp) (id:concurrency-stamp-raw new-stamp)))))
   (fn (err)
     (if html?
         (do (msg <- (%admin-error-flash req err))
             (flash-redirect! req roles-url msg))
         (eff:eff-fail err)))))

(def-handler admin-delete-role-view (req)
  (let html? = (%html-form-request? req))
  (roles-url <- (url-path req :admin-roles-page))
  (eff:eff-catch-all
   (do
     (inp <- (decode-body AdminDeleteRoleInput-schema req))
     (require-stepup-password! req (.password inp))
     (_ <- (%admin-lift (id:identity-delete-role (.role-id inp) (.concurrency-stamp inp))))
     (if html?
         (do
           (msg <- (t! req :admin_flash_role_deleted))
           (flash-redirect! req roles-url msg))
         (:status 200 :json (AdminActionJson True "delete_role" (.role-id inp)))))
   (fn (err)
     (if html?
         (do (msg <- (%admin-error-flash req err))
             (flash-redirect! req roles-url msg))
         (eff:eff-fail err)))))

(def-handler admin-add-role-claim-view (req)
  (let html? = (%html-form-request? req))
  (roles-url <- (url-path req :admin-roles-page))
  (eff:eff-catch-all
   (do
     (inp <- (decode-body AdminRoleClaimInput-schema req))
     (_ <- (%admin-lift (id:identity-add-role-claim (.role-id inp) (.concurrency-stamp inp)
                                                    (.claim-type inp) (.claim-value inp))))
     (if html?
         (do
           (msg <- (t! req :admin_flash_role_claim_added :value (.claim-value inp)))
           (flash-redirect! req roles-url msg))
         (:status 200 :json (AdminActionJson True "add_role_claim" (.claim-value inp)))))
   (fn (err)
     (if html?
         (do (msg <- (%admin-error-flash req err))
             (flash-redirect! req roles-url msg))
         (eff:eff-fail err)))))

(def-handler admin-remove-role-claim-view (req)
  (let html? = (%html-form-request? req))
  (roles-url <- (url-path req :admin-roles-page))
  (eff:eff-catch-all
   (do
     (inp <- (decode-body AdminRoleClaimInput-schema req))
     (_ <- (%admin-lift (id:identity-remove-role-claim (.role-id inp) (.concurrency-stamp inp)
                                                       (.claim-type inp) (.claim-value inp))))
     (if html?
         (do
           (msg <- (t! req :admin_flash_role_claim_removed :value (.claim-value inp)))
           (flash-redirect! req roles-url msg))
         (:status 200 :json (AdminActionJson True "remove_role_claim" (.claim-value inp)))))
   (fn (err)
     (if html?
         (do (msg <- (%admin-error-flash req err))
             (flash-redirect! req roles-url msg))
         (eff:eff-fail err)))))

;;; Accounts Admin (`GET /admin/accounts`, assign/revoke role, add/remove claim)

(def-handler admin-list-accounts-view (req)
  (let _ = req)
  (users <- (id:identity-list-users))
  (eff:eff-succeed
   (AdminAccountsListJson
    (map (fn (u)
           (AdminAccountItemJson (id:account-record-id u) (id:account-record-username u)
                                 (id:account-record-locked-out? u) (id:account-record-stamp u)))
         users)
    None)))

(def-handler admin-assign-user-role-view (req)
  (let html? = (%html-form-request? req))
  (accounts-url <- (url-path req :admin-accounts-page))
  (eff:eff-catch-all
   (do
     (inp <- (decode-body AdminUserRoleInput-schema req))
     (_ <- (%admin-lift (id:identity-assign-user-role (.user-id inp) (.role-name inp))))
     (if html?
         (do
           (msg <- (t! req :admin_flash_user_role_assigned :role (.role-name inp)))
           (flash-redirect! req accounts-url msg))
         (:status 200 :json (AdminActionJson True "assign_user_role" (.role-name inp)))))
   (fn (err)
     (if html?
         (do (msg <- (%admin-error-flash req err))
             (flash-redirect! req accounts-url msg))
         (eff:eff-fail err)))))

(def-handler admin-revoke-user-role-view (req)
  (let html? = (%html-form-request? req))
  (accounts-url <- (url-path req :admin-accounts-page))
  (eff:eff-catch-all
   (do
     (inp <- (decode-body AdminUserRoleInput-schema req))
     (_ <- (%admin-lift (id:identity-revoke-user-role (.user-id inp) (.role-name inp))))
     (if html?
         (do
           (msg <- (t! req :admin_flash_user_role_revoked :role (.role-name inp)))
           (flash-redirect! req accounts-url msg))
         (:status 200 :json (AdminActionJson True "revoke_user_role" (.role-name inp)))))
   (fn (err)
     (if html?
         (do (msg <- (%admin-error-flash req err))
             (flash-redirect! req accounts-url msg))
         (eff:eff-fail err)))))

(def-handler admin-add-user-claim-view (req)
  (let html? = (%html-form-request? req))
  (accounts-url <- (url-path req :admin-accounts-page))
  (eff:eff-catch-all
   (do
     (inp <- (decode-body AdminUserClaimInput-schema req))
     (_ <- (%admin-lift (id:identity-add-user-claim (.user-id inp) (.claim-type inp) (.claim-value inp))))
     (if html?
         (do
           (msg <- (t! req :admin_flash_user_claim_added :value (.claim-value inp)))
           (flash-redirect! req accounts-url msg))
         (:status 200 :json (AdminActionJson True "add_user_claim" (.claim-value inp)))))
   (fn (err)
     (if html?
         (do (msg <- (%admin-error-flash req err))
             (flash-redirect! req accounts-url msg))
         (eff:eff-fail err)))))

(def-handler admin-remove-user-claim-view (req)
  (let html? = (%html-form-request? req))
  (accounts-url <- (url-path req :admin-accounts-page))
  (eff:eff-catch-all
   (do
     (inp <- (decode-body AdminUserClaimInput-schema req))
     (_ <- (%admin-lift (id:identity-remove-user-claim (.user-id inp) (.claim-type inp) (.claim-value inp))))
     (if html?
         (do
           (msg <- (t! req :admin_flash_user_claim_removed :value (.claim-value inp)))
           (flash-redirect! req accounts-url msg))
         (:status 200 :json (AdminActionJson True "remove_user_claim" (.claim-value inp)))))
   (fn (err)
     (if html?
         (do (msg <- (%admin-error-flash req err))
             (flash-redirect! req accounts-url msg))
         (eff:eff-fail err)))))
