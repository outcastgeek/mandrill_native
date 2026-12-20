;;;; examples_cl/full_stack_cafe/handlers-admin.lisp
;;;;
;;;; All 10 Live `identity_rs` RBAC Admin API Endpoints (`:renderer :json` + `EXCVIEW` +
;;;; `require-stepup-password!` + `id:identity-create-role-auto` + `mer-lift`):
;;;; - `GET/POST /admin/roles`, `POST /admin/roles/{rename,delete,claims/add,claims/remove}`
;;;; - `GET /admin/accounts`, `POST /admin/accounts/{roles/assign,roles/revoke,claims/add,claims/remove}`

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

;;; Roles Admin (`GET/POST /admin/roles`, rename, delete, claims) -------------

(def-handler admin-list-roles-view ((req (MerRequest CafeRootResource)))
  (let _ = req)
  (roles <- (mer-lift (id:identity-list-roles)))
  (eff:eff-succeed
   (AdminRolesListJson
    (map (fn (r) (AdminRoleItemJson (id:role-record-id r) (id:role-record-name r) (id:role-record-stamp r)))
         roles)
    None)))

(def-handler admin-create-role-view ((req (MerRequest CafeRootResource)))
  (inp <- (decode-body AdminCreateRoleInput-schema req))
  (require-stepup-password! req (.password inp))
  (out <- (%admin-lift (id:identity-create-role (.name inp))))
  (resp <- (render-json req
             (AdminRoleItemJson (id:role-outcome-id out) (.name inp)
                                (id:concurrency-stamp-raw (id:role-outcome-stamp out)))))
  (eff:eff-succeed (with-status resp 201)))

(def-handler admin-rename-role-view ((req (MerRequest CafeRootResource)))
  (inp <- (decode-body AdminRenameRoleInput-schema req))
  (require-stepup-password! req (.password inp))
  (new-stamp <- (%admin-lift (id:identity-rename-role (.role-id inp) (.concurrency-stamp inp) (.new-name inp))))
  (eff:eff-succeed (AdminRoleItemJson (.role-id inp) (.new-name inp) (id:concurrency-stamp-raw new-stamp))))

(def-handler admin-delete-role-view ((req (MerRequest CafeRootResource)))
  (inp <- (decode-body AdminDeleteRoleInput-schema req))
  (require-stepup-password! req (.password inp))
  (_ <- (%admin-lift (id:identity-delete-role (.role-id inp) (.concurrency-stamp inp))))
  (eff:eff-succeed (AdminActionJson True "delete_role" (.role-id inp))))

(def-handler admin-add-role-claim-view ((req (MerRequest CafeRootResource)))
  (inp <- (decode-body AdminRoleClaimInput-schema req))
  (_ <- (%admin-lift (id:identity-add-role-claim (.role-id inp) (.concurrency-stamp inp)
                                                 (.claim-type inp) (.claim-value inp))))
  (eff:eff-succeed (AdminActionJson True "add_role_claim" (.claim-value inp))))

(def-handler admin-remove-role-claim-view ((req (MerRequest CafeRootResource)))
  (inp <- (decode-body AdminRoleClaimInput-schema req))
  (_ <- (%admin-lift (id:identity-remove-role-claim (.role-id inp) (.concurrency-stamp inp)
                                                    (.claim-type inp) (.claim-value inp))))
  (eff:eff-succeed (AdminActionJson True "remove_role_claim" (.claim-value inp))))

;;; Accounts Admin (`GET /admin/accounts`, assign/revoke role, add/remove claim)

(def-handler admin-list-accounts-view ((req (MerRequest CafeRootResource)))
  (let _ = req)
  (users <- (mer-lift (id:identity-list-users)))
  (eff:eff-succeed
   (AdminAccountsListJson
    (map (fn (u)
           (AdminAccountItemJson (id:account-record-id u) (id:account-record-username u)
                                 (id:account-record-locked-out? u) (id:account-record-stamp u)))
         users)
    None)))

(def-handler admin-assign-user-role-view ((req (MerRequest CafeRootResource)))
  (inp <- (decode-body AdminUserRoleInput-schema req))
  (_ <- (%admin-lift (id:identity-assign-user-role (.user-id inp) (.role-name inp))))
  (eff:eff-succeed (AdminActionJson True "assign_user_role" (.role-name inp))))

(def-handler admin-revoke-user-role-view ((req (MerRequest CafeRootResource)))
  (inp <- (decode-body AdminUserRoleInput-schema req))
  (_ <- (%admin-lift (id:identity-revoke-user-role (.user-id inp) (.role-name inp))))
  (eff:eff-succeed (AdminActionJson True "revoke_user_role" (.role-name inp))))

(def-handler admin-add-user-claim-view ((req (MerRequest CafeRootResource)))
  (inp <- (decode-body AdminUserClaimInput-schema req))
  (_ <- (%admin-lift (id:identity-add-user-claim (.user-id inp) (.claim-type inp) (.claim-value inp))))
  (eff:eff-succeed (AdminActionJson True "add_user_claim" (.claim-value inp))))

(def-handler admin-remove-user-claim-view ((req (MerRequest CafeRootResource)))
  (inp <- (decode-body AdminUserClaimInput-schema req))
  (_ <- (%admin-lift (id:identity-remove-user-claim (.user-id inp) (.claim-type inp) (.claim-value inp))))
  (eff:eff-succeed (AdminActionJson True "remove_user_claim" (.claim-value inp))))
