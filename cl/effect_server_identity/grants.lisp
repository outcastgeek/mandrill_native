;;;; cl/effect_server_identity/grants.lisp
;;;;
;;;; Nominal `identity_rs` grant proof types (ALL constructors sealed via
;;;; `eff:def-record :sealed cl:t`!), `ConcurrencyStamp`, `PolicyRevision`,
;;;; `IdentityError`, `IdentityRoleOutcome`, and `IdentityAuthContext`.

(in-package #:effect-server-identity)

;; Exhaustive `IdentityError` --------------------------------------------------

(eff:def-status-error IdentityError (:unexpected IdentityUnexpectedStatus
                                     :to-status identity-error->status)
  (ffi:+mandrill-status-invalid-arg+        IdentityInvalidArg)
  (ffi:+mandrill-status-invalid-config+     IdentityInvalidConfig)
  (ffi:+mandrill-status-memory-underbudget+ IdentityMemoryUnderbudget)
  (ffi:+mandrill-status-closed+             IdentityClosed)
  (ffi:+mandrill-status-not-found+          IdentityNotFound)
  (ffi:+mandrill-status-conflict+           IdentityConflict)
  (ffi:+mandrill-status-unauthorized+       IdentityUnauthorized)
  (ffi:+mandrill-status-forbidden+          IdentityForbidden)
  (ffi:+mandrill-status-io-error+           IdentityIoError)
  (ffi:+mandrill-status-protocol-error+     IdentityProtocolError)
  (ffi:+mandrill-status-internal-defect+    IdentityInternalDefect)
  (ffi:+mandrill-status-subsystem-disabled+ IdentitySubsystemDisabled)
  (ffi:+mandrill-status-requires-two-factor+ IdentityRequiresTwoFactor)
  (ffi:+mandrill-status-missing-capability+ IdentityMissingCapability)
  (ffi:+mandrill-status-stale-grant+        IdentityStaleGrant))

(coalton-toplevel

  (declare identity-error-unauthorized? (IdentityError -> Boolean))
  (define (identity-error-unauthorized? err)
    (match err ((IdentityUnauthorized _) True) (_ False)))

  (declare identity-error-forbidden? (IdentityError -> Boolean))
  (define (identity-error-forbidden? err)
    (match err ((IdentityForbidden _) True) (_ False)))

  (declare identity-error-conflict? (IdentityError -> Boolean))
  (define (identity-error-conflict? err)
    (match err ((IdentityConflict _) True) (_ False)))

  (declare identity-error-requires-two-factor? (IdentityError -> Boolean))
  (define (identity-error-requires-two-factor? err)
    (match err ((IdentityRequiresTwoFactor _) True) (_ False)))

  (declare identity-error-missing-capability? (IdentityError -> Boolean))
  (define (identity-error-missing-capability? err)
    (match err ((IdentityMissingCapability _) True) (_ False)))

  (declare identity-error-stale-grant? (IdentityError -> Boolean))
  (define (identity-error-stale-grant? err)
    (match err ((IdentityStaleGrant _) True) (_ False)))

  ;; Wire grant bit indices (`MandrillIdentityGrantKind`) ----------------------

  (declare +grant-bit-self+ U32)
  (define +grant-bit-self+ (lisp (-> U32) () ffi:+mandrill-grant-self+))
  (declare +grant-bit-recent-self+ U32)
  (define +grant-bit-recent-self+ (lisp (-> U32) () ffi:+mandrill-grant-recent-self+))
  (declare +grant-bit-protected-request+ U32)
  (define +grant-bit-protected-request+ (lisp (-> U32) () ffi:+mandrill-grant-protected-request+))
  (declare +grant-bit-permission+ U32)
  (define +grant-bit-permission+ (lisp (-> U32) () ffi:+mandrill-grant-permission+))
  (declare +grant-bit-role+ U32)
  (define +grant-bit-role+ (lisp (-> U32) () ffi:+mandrill-grant-role+))
  (declare +grant-bit-scope+ U32)
  (define +grant-bit-scope+ (lisp (-> U32) () ffi:+mandrill-grant-scope+))

  ;; Nominal actor ID, optimistic-locking stamp, & TOCTOU policy revision ------

  (derive Eq Ord)
  (define-type IdentityUserId (IdentityUserId String))
  (declare identity-user-id-raw (IdentityUserId -> String))
  (define (identity-user-id-raw (IdentityUserId s)) s)

  (derive Eq)
  (define-type ConcurrencyStamp (%ConcurrencyStamp String))
  (declare concurrency-stamp-raw (ConcurrencyStamp -> String))
  (define (concurrency-stamp-raw (%ConcurrencyStamp s)) s)

  (declare make-concurrency-stamp (String -> (Result IdentityError ConcurrencyStamp)))
  (define (make-concurrency-stamp raw)
    (if (eff:str-empty? raw)
        (Err (IdentityInvalidArg "ConcurrencyStamp must not be empty"))
        (Ok (%ConcurrencyStamp raw))))

  (derive Eq Ord)
  (define-type PolicyRevision (%PolicyRevision U64))
  (declare policy-revision-value (PolicyRevision -> U64))
  (define (policy-revision-value (%PolicyRevision v)) v)

  (declare make-policy-revision (U64 -> (Result IdentityError PolicyRevision)))
  (define (make-policy-revision rev)
    (if (== rev 0)
        (Err (IdentityInvalidArg "PolicyRevision must be non-zero"))
        (Ok (%PolicyRevision rev)))))

;; Sealed nominal `identity_rs` grant proof types & role outcome ---------------

(eff:def-record SelfGrant (:prefix self-grant :sealed cl:t :eq cl:t)
  (:actor    IdentityUserId)
  (:revision :u64)
  (:stamp    ConcurrencyStamp))

(eff:def-record RecentSelfGrant (:prefix recent-self-grant :sealed cl:t :eq cl:t)
  (:self SelfGrant))

(eff:def-record ProtectedRequestGrant (:prefix protected-request :sealed cl:t :eq cl:t)
  (:actor    IdentityUserId)
  (:method   :string)
  (:uri      :string)
  (:revision :u64))

(eff:def-record PermissionGrant (:prefix permission-grant :sealed cl:t :eq cl:t)
  (:actor    IdentityUserId)
  (:name     :string)
  (:revision :u64))

(eff:def-record RoleGrant (:prefix role-grant :sealed cl:t :eq cl:t)
  (:actor    IdentityUserId)
  (:name     :string)
  (:revision :u64))

(eff:def-record ScopeGrant (:prefix scope-grant :sealed cl:t :eq cl:t)
  (:actor    IdentityUserId)
  (:name     :string)
  (:revision :u64))

(eff:def-record IdentityRoleOutcome (:prefix role-outcome :sealed cl:t :eq cl:t)
  (:id    :string)
  (:stamp ConcurrencyStamp))

(eff:def-record IdentityRoleRecord (:prefix role-record :sealed cl:t :eq cl:t)
  (:id    :string)
  (:name  :string)
  (:stamp :string))

(eff:def-record IdentityAccountRecord (:prefix account-record :sealed cl:t :eq cl:t)
  (:id         :string)
  (:username   :string)
  (:locked-out :bool :accessor account-record-locked-out?)
  (:stamp      :string))

;; Sealed live authenticated principal snapshot (with live DB roles & perms!) --

(eff:def-record IdentityAuthContext (:prefix auth-ctx :sealed cl:t :eq cl:t)
  (:authenticated     :bool             :accessor auth-ctx-authenticated?)
  (:grant-mask        :u32)
  (:policy-revision   :u64)
  (:user-id           IdentityUserId)
  (:username          :string)
  (:concurrency-stamp ConcurrencyStamp)
  (:csrf-token        :string)
  (:roles             (:list :string))
  (:permissions       (:list :string)))

(coalton-toplevel

  (declare recent-self-grant-actor (RecentSelfGrant -> IdentityUserId))
  (define (recent-self-grant-actor g) (self-grant-actor (recent-self-grant-self g)))

  (declare recent-self-grant-revision (RecentSelfGrant -> U64))
  (define (recent-self-grant-revision g) (self-grant-revision (recent-self-grant-self g)))

  (declare grant-actor (ProtectedRequestGrant -> IdentityUserId))
  (define (grant-actor g) (protected-request-actor g))

  (declare auth-ctx-has-grant-bit? (IdentityAuthContext * U32 -> Boolean))
  (define (auth-ctx-has-grant-bit? ctx grant-kind-bit)
    (let ((u32-width (lisp (-> U32) () (cl:integer-length #xffffffff))))
      (if (>= grant-kind-bit u32-width)
          False
          (let ((mask (auth-ctx-grant-mask ctx)))
            (lisp (-> Boolean) (grant-kind-bit mask)
              (cl:not (cl:null (cl:logbitp grant-kind-bit mask))))))))

  (declare auth-ctx-self-grant (IdentityAuthContext -> (Optional SelfGrant)))
  (define (auth-ctx-self-grant ctx)
    (if (and (auth-ctx-authenticated? ctx) (auth-ctx-has-grant-bit? ctx +grant-bit-self+))
        (Some (%SelfGrant (auth-ctx-user-id ctx)
                          (auth-ctx-policy-revision ctx)
                          (auth-ctx-concurrency-stamp ctx)))
        None))

  (declare auth-ctx-recent-self-grant (IdentityAuthContext -> (Optional RecentSelfGrant)))
  (define (auth-ctx-recent-self-grant ctx)
    (do
      (sg <- (auth-ctx-self-grant ctx))
      (if (auth-ctx-has-grant-bit? ctx +grant-bit-recent-self+)
          (Some (%RecentSelfGrant sg))
          None))))
