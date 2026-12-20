;;;; cl/effect_server_identity/policy.lisp
;;;;
;;;; Hardened `identity_rs` operations over `mandrill-ffi:identity-*`:
;;;; unprivileged non-blocking async `identity-signup` / `identity-authenticate-*`
;;;; / `policy-evaluate` over `EventRing` (ZERO blocking `rt.block_on` & ZERO
;;;; `event_payloads` leaks), live DB `effect_identity_role_claims` + TOCTOU
;;;; `policy_revision` revalidation, role CRUD with `ConcurrencyStamp` optimistic
;;;; locking, SOLE `ProtectedRequestGrant` mint via `identity-verify-csrf`,
;;;; `RoleClaimAuthorizationPolicy`, and `RoleClaimsPrincipalSource`.

(in-package #:effect-server-identity)

;; Cryptographic invariant mirroring `crates/mandrill_runtime/src/identity.rs::MIN_SIGNING_KEY_BYTES`
;; (256-bit minimum key size for HMAC-SHA256 / Encrypt-then-MAC cookies).
(cl:eval-when (:compile-toplevel :load-toplevel :execute)
  (cl:defconstant +min-signing-key-bytes+ 32))

;; Store initialization & unprivileged account lifecycle -----------------------

(eff:def-ffi-effect identity-init-pool-id ((pool-id U64) (cookie-key eff:Octets) -> Unit)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-init" :status t
  :validate ((eff:require (>= (eff:octets-length cookie-key)
                              (lisp (-> UFix) () +min-signing-key-bytes+))
                          (IdentityInvalidConfig "identity-init: cookie-key must be >= 32 bytes")))
  :lisp (ffi:identity-init rt-raw pool-id cookie-key))

(coalton-toplevel

  (define (%id-ffi ctx f)
    (do
      (rt-raw <- (eff:asks-rt eff:identity-handle))
      (eff:from-ffi-rt identity-error-from-status rt-raw ctx (fn () (f rt-raw)))))

  (declare %split-non-empty-lines (String -> (List String)))
  (define (%split-non-empty-lines raw)
    (lisp (-> (List String)) (raw)
      (cl:let ((acc cl:nil)
               (len (cl:length raw))
               (start 0))
        (cl:loop :while (cl:< start len) :do
          (cl:let* ((nl   (cl:position #\Newline raw :start start))
                    (end  (cl:or nl len))
                    (line (cl:string-trim '(#\Return) (cl:subseq raw start end))))
            (cl:when (cl:plusp (cl:length line))
              (cl:push line acc))
            (cl:setf start (cl:if nl (cl:1+ nl) len))))
        (cl:nreverse acc))))

  (declare %decode-ffi-auth-ctx (eff:RawVal * String * (List String) * (List String) -> (Result IdentityError IdentityAuthContext)))
  (define (%decode-ffi-auth-ctx raw-ctx username roles permissions)
    (let ((authed?   (lisp (-> Boolean) (raw-ctx) (cl:not (cl:null (ffi:identity-auth-ctx-authenticated-p raw-ctx)))))
          (mask      (lisp (-> U32) (raw-ctx) (ffi:identity-auth-ctx-grant-mask raw-ctx)))
          (rev       (lisp (-> U64) (raw-ctx) (ffi:identity-auth-ctx-policy-revision raw-ctx)))
          (uid-str   (lisp (-> String) (raw-ctx) (ffi:identity-auth-ctx-user-id raw-ctx)))
          (stamp-str (lisp (-> String) (raw-ctx) (ffi:identity-auth-ctx-concurrency-stamp raw-ctx)))
          (csrf-str  (lisp (-> String) (raw-ctx) (ffi:identity-auth-ctx-csrf-token raw-ctx))))
      (cond
        ((not authed?)            (Err (IdentityUnauthorized "session cookie is not authenticated")))
        ((eff:str-empty? uid-str) (Err (IdentityProtocolError "authenticated context returned empty user-id")))
        (True (Ok (%IdentityAuthContext authed? mask rev
                                        (IdentityUserId uid-str)
                                        username
                                        (%ConcurrencyStamp stamp-str)
                                        csrf-str
                                        roles
                                        permissions))))))

  (define (%with-async-auth-outcome ctx submit-fn use-outcome)
    "Submit a non-blocking async identity op onto `EventRing` returning an `outcome_id`, run
     `use-outcome`, and uninterruptibly release `outcome_id` via `ffi:identity-auth-outcome-release`."
    (do
      (rt-raw <- (eff:asks-rt eff:identity-handle))
      (eff:eff-bracket
       (eff:eff-interruptible
        (eff:await-runtime-op
         (fn (e op-id)
           (submit-fn (eff:runtime-handle-raw (eff:identity-handle e)) op-id))))
       (fn (ev _exit)
         (let ((oid (eff:async-event-resource-id ev)))
           (if (== oid 0)
               (eff:eff-unit)
               (eff:eff-sync
                (fn ()
                  (progn
                    (lisp (-> eff:RawVal) (rt-raw oid)
                      (ffi:identity-auth-outcome-release rt-raw oid))
                    Unit))))))
       (fn (ev)
         (do
           (let st = (eff:async-event-status ev))
           (eff:require (== st (lisp (-> I32) () ffi:+mandrill-status-ok+))
                        (identity-error-from-status st (eff:runtime-last-error-detail rt-raw st ctx)))
           (let oid = (eff:async-event-resource-id ev))
           (eff:require (> oid 0)
                        (IdentityProtocolError (eff:cat ctx ": missing retained auth outcome handle")))
           (use-outcome rt-raw oid))))))

  (declare %read-retained-auth-context (eff:RawVal * U64 * String -> (eff:Effect :r IdentityError IdentityAuthContext)))
  (define (%read-retained-auth-context rt-raw oid ctx)
    (do
      (raw-ctx <- (eff:from-ffi-rt identity-error-from-status rt-raw ctx
                    (fn () (lisp (-> (Result I32 eff:RawVal)) (rt-raw oid)
                             (rt:ffi-result (ffi:identity-auth-outcome-ctx rt-raw oid))))))
      ((Tuple uname-raw (Tuple roles-raw perms-raw)) <-
        (eff:from-ffi-rt identity-error-from-status rt-raw ctx
          (fn ()
            (let ((mk (fn (u r p) (Tuple u (Tuple r p)))))
              (lisp (-> (Result I32 (Tuple String (Tuple String String)))) (rt-raw oid mk)
                (cl:multiple-value-bind (st uname roles-nl perms-nl)
                    (ffi:identity-auth-outcome-details rt-raw oid)
                  (cl:if (cl:zerop st)
                         (rt:make-result-ok
                          (coalton:call-coalton-function mk (cl:or uname "") (cl:or roles-nl "") (cl:or perms-nl "")))
                         (rt:make-result-err st))))))))
      (eff:eff-from-result
       (%decode-ffi-auth-ctx raw-ctx
                             uname-raw
                             (%split-non-empty-lines roles-raw)
                             (%split-non-empty-lines perms-raw)))))

  (declare identity-init ((eff:HasIdentity :r) => sql:SqlPool * eff:Octets -> (eff:Effect :r IdentityError Unit)))
  (define (identity-init pool cookie-key)
    (identity-init-pool-id (sql:sql-pool-id pool) cookie-key))

  (declare identity-init-with-key-string ((eff:HasIdentity :r) => sql:SqlPool * String -> (eff:Effect :r IdentityError Unit)))
  (define (identity-init-with-key-string pool cookie-key-str)
    (identity-init pool (eff:octets-from-string cookie-key-str)))

  (declare identity-signup ((eff:HasIdentity :r) => String * String -> (eff:Effect :r IdentityError IdentityUserId)))
  (define (identity-signup email password)
    "Non-blocking unprivileged user signup via `EventRing` returning nominal `IdentityUserId`."
    (do
      (eff:require-non-empty email (IdentityInvalidArg "identity-signup: email must not be empty"))
      (eff:require-non-empty password (IdentityInvalidArg "identity-signup: password must not be empty"))
      (%with-async-auth-outcome
       "identity-signup"
       (fn (h-raw op-id)
         (lisp (-> I32) (h-raw email password op-id)
           (ffi:identity-signup-async h-raw email password op-id)))
       (fn (rt-raw oid)
         (do
           (raw-ctx <- (eff:from-ffi-rt identity-error-from-status rt-raw "identity-signup"
                         (fn () (lisp (-> (Result I32 eff:RawVal)) (rt-raw oid)
                                  (rt:ffi-result (ffi:identity-auth-outcome-ctx rt-raw oid))))))
           (let uid = (lisp (-> String) (raw-ctx) (ffi:identity-auth-ctx-user-id raw-ctx)))
           (eff:require-non-empty uid (IdentityProtocolError "identity-signup: empty user-id in outcome"))
           (eff:eff-succeed (IdentityUserId uid)))))))

  (declare identity-login-async-ctx ((eff:HasIdentity :r) => String * String * Boolean -> (eff:Effect :r IdentityError IdentityAuthContext)))
  (define (identity-login-async-ctx email password persistent?)
    "Non-blocking credential login over `EventRing` returning the live `IdentityAuthContext` (with DB roles & permissions)."
    (do
      (eff:require-non-empty email (IdentityUnauthorized "identity-login: email must not be empty"))
      (eff:require-non-empty password (IdentityUnauthorized "identity-login: password must not be empty"))
      (%with-async-auth-outcome
       "identity-login-async"
       (fn (h-raw op-id)
         (lisp (-> I32) (h-raw email password persistent? op-id)
           (ffi:identity-login-async h-raw email password op-id :persistent persistent?)))
       (fn (rt-raw oid)
         (%read-retained-auth-context rt-raw oid "identity-login-async"))))))

;; Synchronous `Set-Cookie`-returning login/logout (`mandrill_identity_login_async`'s
;; retained `IdentityAuthOutcome` does not expose `set_cookie` via `outcome_ctx`/`details`).

(eff:def-ffi-effect identity-login ((email String) (password String) -> String)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-login"
  :validate ((eff:require-non-empty email (IdentityUnauthorized "identity-login: email must not be empty"))
             (eff:require-non-empty password (IdentityUnauthorized "identity-login: password must not be empty")))
  :lisp (ffi:identity-login rt-raw email password))

(eff:def-ffi-effect identity-logout ((cookie String) -> String)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-logout"
  :lisp (ffi:identity-logout rt-raw cookie))

(coalton-toplevel

  ;; Non-blocking live session authentication & grant extraction ---------------

  (declare identity-authenticate-request ((eff:HasIdentity :r) => String * String * String -> (eff:Effect :r IdentityError IdentityAuthContext)))
  (define (identity-authenticate-request cookie method uri)
    "Non-blocking cookie/bearer authentication over `EventRing`, populating live DB `roles` and `permissions`."
    (do
      (eff:require-non-empty cookie (IdentityUnauthorized "identity-authenticate-request: cookie is empty"))
      (%with-async-auth-outcome
       "identity-authenticate-request"
       (fn (h-raw op-id)
         (lisp (-> I32) (h-raw cookie method uri op-id)
           (ffi:identity-authenticate-async h-raw cookie method uri op-id)))
       (fn (rt-raw oid)
         (%read-retained-auth-context rt-raw oid "identity-authenticate-request")))))

  (declare identity-authenticate-cookie ((eff:HasIdentity :r) => String -> (eff:Effect :r IdentityError IdentityAuthContext)))
  (define (identity-authenticate-cookie cookie)
    "Non-blocking session cookie authentication over `EventRing` (populating live DB `roles` & `permissions`)."
    (identity-authenticate-request cookie "GET" "/"))

  (declare identity-authenticate-self ((eff:HasIdentity :r) => String -> (eff:Effect :r IdentityError SelfGrant)))
  (define (identity-authenticate-self cookie)
    (do
      (ctx <- (identity-authenticate-cookie cookie))
      (eff:eff-from-optional (fn () (IdentityUnauthorized "missing SelfGrant on live session"))
                             (auth-ctx-self-grant ctx))))

  (declare identity-authenticate-recent-self ((eff:HasIdentity :r) => String -> (eff:Effect :r IdentityError RecentSelfGrant)))
  (define (identity-authenticate-recent-self cookie)
    (do
      (ctx <- (identity-authenticate-cookie cookie))
      (eff:eff-from-optional (fn () (IdentityUnauthorized "recent re-authentication required (RecentSelfGrant expired)"))
                             (auth-ctx-recent-self-grant ctx)))))

;; Live DB role CRUD, role-claim mutations, & TOCTOU `policy_revision` ---------

(coalton-toplevel

  (declare identity-create-role ((eff:HasIdentity :r) => String -> (eff:Effect :r IdentityError IdentityRoleOutcome)))
  (define (identity-create-role role-name)
    "Create a role via `identity_rs::RoleManager::create`, returning sealed `IdentityRoleOutcome` with automatic FFI sizing."
    (do
      (eff:require-non-empty role-name (IdentityInvalidArg "identity-create-role: role-name must not be empty"))
      (%id-ffi "identity-create-role"
        (fn (rt-raw)
          (let ((mk (fn (rid st) (%IdentityRoleOutcome rid (%ConcurrencyStamp st)))))
            (lisp (-> (Result I32 IdentityRoleOutcome)) (rt-raw role-name mk)
              (cl:multiple-value-bind (st rid stamp)
                  (ffi:identity-create-role rt-raw role-name)
                (cl:if (cl:zerop st)
                       (rt:make-result-ok (coalton:call-coalton-function mk (cl:or rid "") (cl:or stamp "")))
                       (rt:make-result-err st)))))))))

  (declare identity-add-role-claim ((eff:HasIdentity :r) => String * String * String * String -> (eff:Effect :r IdentityError ConcurrencyStamp)))
  (define (identity-add-role-claim role-id expected-stamp claim-type claim-value)
    "Add a claim to `role-id` with optional `ConcurrencyStamp` optimistic locking and automatic FFI sizing, returning refreshed `ConcurrencyStamp`."
    (do
      (eff:require-non-empty role-id (IdentityInvalidArg "identity-add-role-claim: role-id must not be empty"))
      (eff:require-non-empty claim-type (IdentityInvalidArg "identity-add-role-claim: claim-type must not be empty"))
      (eff:require-non-empty claim-value (IdentityInvalidArg "identity-add-role-claim: claim-value must not be empty"))
      (new-stamp <- (%id-ffi "identity-add-role-claim"
                      (fn (rt-raw)
                        (lisp (-> (Result I32 String)) (rt-raw role-id expected-stamp claim-type claim-value)
                          (rt:ffi-result
                           (ffi:identity-add-role-claim
                            rt-raw role-id expected-stamp claim-type claim-value))))))
      (eff:eff-succeed (%ConcurrencyStamp new-stamp))))

  (declare identity-list-roles ((eff:HasIdentity :r) => Void -> (eff:Effect :r IdentityError (List IdentityRoleRecord))))
  (define (identity-list-roles)
    "List all `identity_rs` roles ordered by `normalized_name ASC`."
    (%id-ffi "identity-list-roles"
      (fn (rt-raw)
        (let ((mk %IdentityRoleRecord))
          (lisp (-> (Result I32 (List IdentityRoleRecord))) (rt-raw mk)
            (cl:multiple-value-bind (st rows) (ffi:identity-list-roles rt-raw)
              (cl:if (cl:zerop st)
                     (rt:make-result-ok
                      (cl:mapcar (cl:lambda (row)
                                   (coalton:call-coalton-function mk (cl:first row) (cl:second row) (cl:third row)))
                                 rows))
                     (rt:make-result-err st))))))))

  (declare identity-list-users ((eff:HasIdentity :r) => Void -> (eff:Effect :r IdentityError (List IdentityAccountRecord))))
  (define (identity-list-users)
    "List all `identity_rs` user accounts ordered by `normalized_user_name ASC`."
    (%id-ffi "identity-list-users"
      (fn (rt-raw)
        (let ((mk %IdentityAccountRecord))
          (lisp (-> (Result I32 (List IdentityAccountRecord))) (rt-raw mk)
            (cl:multiple-value-bind (st rows) (ffi:identity-list-users rt-raw)
              (cl:if (cl:zerop st)
                     (rt:make-result-ok
                      (cl:mapcar (cl:lambda (row)
                                   (coalton:call-coalton-function
                                    mk
                                    (cl:first row)
                                    (cl:second row)
                                    (cl:if (cl:third row) (coalton:coalton coalton:True) (coalton:coalton coalton:False))
                                    (cl:fourth row)))
                                 rows))
                     (rt:make-result-err st))))))))

  (declare identity-rename-role ((eff:HasIdentity :r) => String * String * String -> (eff:Effect :r IdentityError ConcurrencyStamp)))
  (define (identity-rename-role role-id expected-stamp new-name)
    "Rename an existing `identity_rs` role with optional `ConcurrencyStamp` optimistic locking."
    (do
      (eff:require-non-empty role-id (IdentityInvalidArg "identity-rename-role: role-id must not be empty"))
      (eff:require-non-empty new-name (IdentityInvalidArg "identity-rename-role: new-name must not be empty"))
      (new-stamp <- (%id-ffi "identity-rename-role"
                      (fn (rt-raw)
                        (lisp (-> (Result I32 String)) (rt-raw role-id expected-stamp new-name)
                          (rt:ffi-result
                           (ffi:identity-rename-role rt-raw role-id expected-stamp new-name))))))
      (eff:eff-succeed (%ConcurrencyStamp new-stamp))))

  (declare identity-remove-role-claim ((eff:HasIdentity :r) => String * String * String * String -> (eff:Effect :r IdentityError ConcurrencyStamp)))
  (define (identity-remove-role-claim role-id expected-stamp claim-type claim-value)
    "Remove a claim from an existing `identity_rs` role with optional `ConcurrencyStamp` optimistic locking."
    (do
      (eff:require-non-empty role-id (IdentityInvalidArg "identity-remove-role-claim: role-id must not be empty"))
      (eff:require-non-empty claim-type (IdentityInvalidArg "identity-remove-role-claim: claim-type must not be empty"))
      (eff:require-non-empty claim-value (IdentityInvalidArg "identity-remove-role-claim: claim-value must not be empty"))
      (new-stamp <- (%id-ffi "identity-remove-role-claim"
                      (fn (rt-raw)
                        (lisp (-> (Result I32 String)) (rt-raw role-id expected-stamp claim-type claim-value)
                          (rt:ffi-result
                           (ffi:identity-remove-role-claim rt-raw role-id expected-stamp claim-type claim-value))))))
      (eff:eff-succeed (%ConcurrencyStamp new-stamp)))))

(eff:def-ffi-effect identity-delete-role ((role-id String) (expected-stamp String) -> Unit)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-delete-role" :status t
  :validate ((eff:require-non-empty role-id (IdentityInvalidArg "identity-delete-role: role-id must not be empty")))
  :lisp (ffi:identity-delete-role rt-raw role-id expected-stamp))

(eff:def-ffi-effect identity-assign-user-role ((user-id String) (role-name String) -> Unit)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-assign-user-role" :status t
  :validate ((eff:require-non-empty user-id (IdentityInvalidArg "identity-assign-user-role: user-id must not be empty"))
             (eff:require-non-empty role-name (IdentityInvalidArg "identity-assign-user-role: role-name must not be empty")))
  :lisp (ffi:identity-assign-user-role rt-raw user-id role-name))

(eff:def-ffi-effect identity-revoke-user-role ((user-id String) (role-name String) -> Unit)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-revoke-user-role" :status t
  :validate ((eff:require-non-empty user-id (IdentityInvalidArg "identity-revoke-user-role: user-id must not be empty"))
             (eff:require-non-empty role-name (IdentityInvalidArg "identity-revoke-user-role: role-name must not be empty")))
  :lisp (ffi:identity-revoke-role-claim rt-raw user-id role-name ""))

(eff:def-ffi-effect identity-add-user-claim ((user-id String) (claim-type String) (claim-value String) -> Unit)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-add-user-claim" :status t
  :validate ((eff:require-non-empty user-id (IdentityInvalidArg "identity-add-user-claim: user-id must not be empty"))
             (eff:require-non-empty claim-type (IdentityInvalidArg "identity-add-user-claim: claim-type must not be empty"))
             (eff:require-non-empty claim-value (IdentityInvalidArg "identity-add-user-claim: claim-value must not be empty")))
  :lisp (ffi:identity-add-user-claim rt-raw user-id claim-type claim-value))

(eff:def-ffi-effect identity-remove-user-claim ((user-id String) (claim-type String) (claim-value String) -> Unit)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-remove-user-claim" :status t
  :validate ((eff:require-non-empty user-id (IdentityInvalidArg "identity-remove-user-claim: user-id must not be empty"))
             (eff:require-non-empty claim-type (IdentityInvalidArg "identity-remove-user-claim: claim-type must not be empty"))
             (eff:require-non-empty claim-value (IdentityInvalidArg "identity-remove-user-claim: claim-value must not be empty")))
  :lisp (ffi:identity-remove-user-claim rt-raw user-id claim-type claim-value))

(eff:def-ffi-effect identity-verify-password ((username String) (password String) -> Unit)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-verify-password" :status t
  :validate ((eff:require-non-empty username (IdentityUnauthorized "identity-verify-password: username must not be empty"))
             (eff:require-non-empty password (IdentityUnauthorized "identity-verify-password: password must not be empty")))
  :lisp (ffi:identity-verify-password rt-raw username password))

(eff:def-ffi-effect identity-grant-role-claim ((user-id IdentityUserId) (role String) (permission String) -> Unit)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-grant-role-claim" :status t
  :validate ((eff:require-non-empty (identity-user-id-raw user-id) (IdentityInvalidArg "identity-grant-role-claim: user-id must not be empty"))
             (eff:require-non-empty role (IdentityInvalidArg "identity-grant-role-claim: role must not be empty"))
             (eff:require-non-empty permission (IdentityInvalidArg "identity-grant-role-claim: permission must not be empty")))
  :let-binds ((uid-str (identity-user-id-raw user-id)))
  :lisp (ffi:identity-grant-role-claim rt-raw uid-str role permission))

(eff:def-ffi-effect identity-revoke-role-claim ((user-id IdentityUserId) (role String) (permission String) -> Unit)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-revoke-role-claim" :status t
  :validate ((eff:require-non-empty (identity-user-id-raw user-id) (IdentityInvalidArg "identity-revoke-role-claim: user-id must not be empty"))
             (eff:require-non-empty role (IdentityInvalidArg "identity-revoke-role-claim: role must not be empty")))
  :let-binds ((uid-str (identity-user-id-raw user-id)))
  :lisp (ffi:identity-revoke-role-claim rt-raw uid-str role permission))

(coalton-toplevel

  (declare %authorize-live-async
           ((eff:HasIdentity :r)
            => String * U64 * String * String * Boolean * String * String * String * String
            -> (eff:Effect :r IdentityError U64)))
  (define (%authorize-live-async user-id expected-rev perm role require-recent method uri session-id csrf-tok)
    "Non-blocking live DB TOCTOU `policy_revision` + RBAC (`effect_identity_role_claims` / `user_roles`) check via `EventRing`."
    (do
      (rt-raw <- (eff:asks-rt eff:identity-handle))
      (ev <- (eff:await-runtime-op
              (fn (e op-id)
                (let ((h-raw (eff:runtime-handle-raw (eff:identity-handle e))))
                  (lisp (-> I32) (h-raw user-id expected-rev op-id perm role require-recent method uri session-id csrf-tok)
                    (ffi:identity-authorize-live-async
                     h-raw user-id expected-rev op-id
                     :permission perm
                     :role role
                     :require-recent-auth require-recent
                     :method method
                     :uri uri
                     :session-id session-id
                     :csrf-token csrf-tok))))))
      (let st = (eff:async-event-status ev))
      (let live-rev = (eff:async-event-resource-id ev))
      (cond
        ((== st (lisp (-> I32) () ffi:+mandrill-status-ok+))
         (eff:eff-succeed live-rev))
        ((== st (lisp (-> I32) () ffi:+mandrill-status-conflict+))
         (eff:eff-fail
          (IdentityConflict
           (eff:cat "TOCTOU policy_revision conflict (expected "
                    (eff:u64->string expected-rev) ")"))))
        ((== st (lisp (-> I32) () ffi:+mandrill-status-forbidden+))
         (eff:eff-fail
          (IdentityForbidden
           (eff:cat "live DB RoleClaimAuthorizationPolicy denied"
                    (if (eff:non-empty? perm) (eff:cat " permission: " perm) "")
                    (if (eff:non-empty? role) (eff:cat " role: " role) "")))))
        ((== st (lisp (-> I32) () ffi:+mandrill-status-unauthorized+))
         (eff:eff-fail
          (IdentityUnauthorized "identity-authorize-live: session unauthorized or expired")))
        (True
         (eff:eff-fail
          (identity-error-from-status st (eff:runtime-last-error-detail rt-raw st "identity-authorize-live")))))))

  (declare identity-check-permission-or-fail ((eff:HasIdentity :r) => String * String * U64 -> (eff:Effect :r IdentityError U64)))
  (define (identity-check-permission-or-fail cookie permission expected-min-revision)
    "Non-blocking live DB TOCTOU `policy_revision` + `effect_identity_role_claims` permission check over `EventRing`."
    (do
      (eff:require-non-empty cookie (IdentityUnauthorized "identity-check-permission: cookie is empty"))
      (eff:require-non-empty permission (IdentityInvalidArg "identity-check-permission: permission must not be empty"))
      (ctx <- (identity-authenticate-cookie cookie))
      (let check-rev = (if (== expected-min-revision 0) (auth-ctx-policy-revision ctx) expected-min-revision))
      (%authorize-live-async (identity-user-id-raw (auth-ctx-user-id ctx))
                             check-rev
                             permission "" False "GET" "/" "" "")))

  (declare identity-check-permission ((eff:HasIdentity :r) => String * String * U64 -> (eff:Effect :r :e (Result IdentityError U64))))
  (define (identity-check-permission cookie permission expected-min-revision)
    (eff:eff-fold (identity-check-permission-or-fail cookie permission expected-min-revision)
                  Err Ok))

  (declare identity-authorize-live-permission
           ((eff:HasIdentity :r) => IdentityUserId * String * U64 -> (eff:Effect :r :e (Result IdentityError U64))))
  (define (identity-authorize-live-permission user-id permission expected-revision)
    "Non-blocking live DB TOCTOU `policy_revision` + `effect_identity_role_claims` check for an
     already-authenticated `IdentityUserId` without re-authenticating the session cookie."
    (eff:eff-fold
     (do
       (eff:require-non-empty permission (IdentityInvalidArg "identity-authorize-live-permission: permission must not be empty"))
       (%authorize-live-async (identity-user-id-raw user-id)
                              expected-revision
                              permission "" False "GET" "/" "" ""))
     Err Ok))

  (declare identity-require-permission ((eff:HasIdentity :r) => String * String * U64 -> (eff:Effect :r IdentityError PermissionGrant)))
  (define (identity-require-permission cookie permission expected-min-revision)
    (do
      (eff:require-non-empty permission (IdentityInvalidArg "identity-require-permission: permission must not be empty"))
      (ctx <- (identity-authenticate-cookie cookie))
      (let check-rev = (if (== expected-min-revision 0) (auth-ctx-policy-revision ctx) expected-min-revision))
      (live-rev <- (%authorize-live-async (identity-user-id-raw (auth-ctx-user-id ctx))
                                          check-rev
                                          permission "" False "GET" "/" "" ""))
      (eff:eff-succeed (%PermissionGrant (auth-ctx-user-id ctx) permission live-rev)))))

;; Method+URI-bound antiforgery (`ProtectedRequestGrant` SOLE mint path!) ------

(eff:def-ffi-effect identity-mint-csrf ((cookie String) (method String) (uri String) -> String)
  :cap eff:HasIdentity :handle eff:identity-handle
  :err IdentityError :err-fn identity-error-from-status :ctx "identity-mint-csrf"
  :validate ((eff:require-non-empty cookie (IdentityUnauthorized "identity-mint-csrf: cookie is empty"))
             (eff:require-non-empty method (IdentityInvalidArg "identity-mint-csrf: method must not be empty"))
             (eff:require-non-empty uri (IdentityInvalidArg "identity-mint-csrf: uri must not be empty")))
  :lisp (ffi:identity-mint-csrf rt-raw cookie method uri))

(coalton-toplevel

  (declare identity-verify-csrf ((eff:HasIdentity :r) => String * String * String * String -> (eff:Effect :r IdentityError ProtectedRequestGrant)))
  (define (identity-verify-csrf cookie method uri token)
    (do
      (eff:require-non-empty cookie (IdentityUnauthorized "identity-verify-csrf: cookie is empty"))
      (eff:require-non-empty method (IdentityInvalidArg "identity-verify-csrf: method must not be empty"))
      (eff:require-non-empty uri (IdentityInvalidArg "identity-verify-csrf: uri must not be empty"))
      (eff:require-non-empty token (IdentityForbidden "identity-verify-csrf: missing CSRF token"))
      (%id-ffi "identity-verify-csrf"
        (fn (rt-raw) (lisp (-> (Result I32 Unit)) (rt-raw cookie method uri token)
                       (rt:ffi-status (ffi:identity-verify-csrf rt-raw cookie method uri token)))))
      (ctx <- (identity-authenticate-cookie cookie))
      (eff:eff-succeed (%ProtectedRequestGrant (auth-ctx-user-id ctx) method uri (auth-ctx-policy-revision ctx)))))

  ;; Immutable `RoleClaimAuthorizationPolicy` & `RoleClaimsPrincipalSource` ----

  (derive Eq)
  (define-type AuthorizationRequirement
    RequireAuthenticated
    RequireRecentAuth
    (RequirePermission String)
    (RequireRole String)
    (RequireScope String)
    (RequireProtectedRequest String String String)))

(eff:def-record RoleClaimAuthorizationPolicy (:prefix policy :eq cl:t)
  (:reqs (:list AuthorizationRequirement) :accessor policy-requirements))

(eff:def-record RoleClaimsPrincipalSource (:prefix principal-source :make make-role-claims-principal-source)
  (:label :string))

(coalton-toplevel

  (declare policy-require-authenticated (Void -> RoleClaimAuthorizationPolicy))
  (define (policy-require-authenticated) (RoleClaimAuthorizationPolicy (singleton RequireAuthenticated)))

  (define (%eval-live-perm-role-pairs uid expected-rev perms roles)
    (match (Tuple perms roles)
      ((Tuple (Nil) (Nil)) (eff:eff-unit))
      ((Tuple (Cons p ps) (Cons r rs))
       (do
         (eff:require-non-empty p (IdentityInvalidArg "RequirePermission: permission name must not be empty"))
         (eff:require-non-empty r (IdentityInvalidArg "RequireRole: role name must not be empty"))
         (eff:eff-void (%authorize-live-async uid expected-rev p r False "GET" "/" "" ""))
         (%eval-live-perm-role-pairs uid expected-rev ps rs)))
      ((Tuple (Cons p ps) (Nil))
       (do
         (eff:require-non-empty p (IdentityInvalidArg "RequirePermission: permission name must not be empty"))
         (eff:eff-void (%authorize-live-async uid expected-rev p "" False "GET" "/" "" ""))
         (%eval-live-perm-role-pairs uid expected-rev ps Nil)))
      ((Tuple (Nil) (Cons r rs))
       (do
         (eff:require-non-empty r (IdentityInvalidArg "RequireRole: role name must not be empty"))
         (eff:eff-void (%authorize-live-async uid expected-rev "" r False "GET" "/" "" ""))
         (%eval-live-perm-role-pairs uid expected-rev Nil rs)))))

  (define (%collect-policy-perms reqs)
    (match reqs
      ((Nil) Nil)
      ((Cons (RequirePermission p) rest) (Cons p (%collect-policy-perms rest)))
      ((Cons _ rest) (%collect-policy-perms rest))))

  (define (%collect-policy-roles reqs)
    (match reqs
      ((Nil) Nil)
      ((Cons (RequireRole r) rest) (Cons r (%collect-policy-roles rest)))
      ((Cons _ rest) (%collect-policy-roles rest))))

  (define (%eval-non-rbac-req req cookie ctx uid effective-rev)
    (match req
      ((RequireAuthenticated)
       (eff:eff-void
        (eff:eff-from-optional (fn () (IdentityUnauthorized "authenticated principal required"))
                               (auth-ctx-self-grant ctx))))
      ((RequireRecentAuth)
       (eff:eff-void
        (eff:eff-from-optional (fn () (IdentityUnauthorized "RecentSelfGrant required for sensitive operation"))
                               (auth-ctx-recent-self-grant ctx))))
      ((RequireScope scope)
       (do
         (eff:require-non-empty scope (IdentityInvalidArg "RequireScope: scope name must not be empty"))
         (eff:require (auth-ctx-has-grant-bit? ctx +grant-bit-scope+)
                      (IdentityForbidden (eff:cat "missing required scope: " scope)))
         (eff:eff-void (%authorize-live-async uid effective-rev (eff:cat "scope:" scope) "" False "GET" "/" "" ""))))
      ((RequireProtectedRequest method uri token)
       (eff:eff-void (identity-verify-csrf cookie method uri token)))
      (_ (eff:eff-unit))))

  (declare policy-evaluate ((eff:HasIdentity :r) => RoleClaimAuthorizationPolicy * String * U64 -> (eff:Effect :r IdentityError IdentityAuthContext)))
  (define (policy-evaluate policy cookie expected-min-revision)
    "Evaluate `RoleClaimAuthorizationPolicy` non-blockingly over `EventRing` using a single
     `ffi:identity-authorize-live-async` call for live DB RBAC + TOCTOU `policy_revision` checks."
    (do
      (ctx <- (identity-authenticate-cookie cookie))
      (let live-rev = (auth-ctx-policy-revision ctx))
      (eff:require (or (== expected-min-revision 0) (== live-rev expected-min-revision))
                   (IdentityConflict
                    (eff:cat "TOCTOU policy_revision mismatch (expected "
                             (eff:u64->string expected-min-revision) ", live "
                             (eff:u64->string live-rev) ")")))
      (let effective-rev = (if (== expected-min-revision 0) live-rev expected-min-revision))
      (let uid = (identity-user-id-raw (auth-ctx-user-id ctx)))
      (let ordered = (.reqs policy))
      (let perms = (%collect-policy-perms ordered))
      (let roles = (%collect-policy-roles ordered))
      (eff:eff-for-each ordered (fn (req) (%eval-non-rbac-req req cookie ctx uid effective-rev)))
      (match (Tuple perms roles)
        ((Tuple (Nil) (Nil))
         (eff:eff-void (%authorize-live-async uid effective-rev "" "" False "GET" "/" "" "")))
        (_
         (%eval-live-perm-role-pairs uid effective-rev perms roles)))
      (eff:eff-succeed ctx)))

  (declare principal-source-load ((eff:HasIdentity :r) => RoleClaimsPrincipalSource * String -> (eff:Effect :r IdentityError IdentityAuthContext)))
  (define (principal-source-load _src cookie) (identity-authenticate-cookie cookie)))
