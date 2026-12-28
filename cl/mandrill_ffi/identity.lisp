;;;; CFFI bindings for `crates/effect_server_identity` + `identity_rs`:
;;;; Encrypted session cookies, signup/login/logout, live DB `effect_identity_role_claims`,
;;;; TOCTOU `policy_revision` revalidation, `ProtectedRequestGrant` CSRF, and session flash.

(in-package #:mandrill-ffi)

(defstruct identity-auth-ctx
  (authenticated-p nil :type boolean)
  (grant-mask 0 :type (unsigned-byte 32))
  (policy-revision 0 :type (unsigned-byte 64))
  (user-id "" :type string)
  (concurrency-stamp "" :type string)
  (csrf-token "" :type string))

;; Raw C-ABI Entrypoints (`c_api_data.rs`) ------------------------------------

(def-rt-cfun "mandrill_identity_init" %identity-init
  ((runtime :pointer) (sql-pool-id :uint64) (cookie-key-ptr :pointer) (cookie-key-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_init_with_config" %identity-init-with-config
  ((runtime :pointer) (sql-pool-id :uint64) (cookie-key-ptr :pointer) (cookie-key-len mandrill-usize)
   (config :pointer)))

(def-rt-cfun "mandrill_identity_signup" %identity-signup
  ((runtime :pointer)
   (email-ptr :pointer) (email-len mandrill-usize)
   (password-ptr :pointer) (password-len mandrill-usize)
   (out-user-id-ptr :pointer) (out-user-id-cap mandrill-usize) (out-user-id-len :pointer)))

(def-rt-cfun "mandrill_identity_login" %identity-login
  ((runtime :pointer)
   (email-ptr :pointer) (email-len mandrill-usize)
   (password-ptr :pointer) (password-len mandrill-usize)
   (out-cookie-ptr :pointer) (out-cookie-cap mandrill-usize) (out-cookie-len :pointer)))

(def-rt-cfun "mandrill_identity_logout" %identity-logout
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (out-cookie-ptr :pointer) (out-cookie-cap mandrill-usize) (out-cookie-len :pointer)))

(def-rt-cfun "mandrill_identity_authenticate_cookie" %identity-authenticate-cookie
  ((runtime :pointer) (cookie-ptr :pointer) (cookie-len mandrill-usize) (out-ctx :pointer)))

(def-rt-cfun "mandrill_identity_grant_role_claim" %identity-grant-role-claim
  ((runtime :pointer)
   (user-id-ptr :pointer) (user-id-len mandrill-usize)
   (role-ptr :pointer) (role-len mandrill-usize)
   (permission-ptr :pointer) (permission-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_revoke_role_claim" %identity-revoke-role-claim
  ((runtime :pointer)
   (user-id-ptr :pointer) (user-id-len mandrill-usize)
   (role-ptr :pointer) (role-len mandrill-usize)
   (permission-ptr :pointer) (permission-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_check_permission" %identity-check-permission
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (permission-ptr :pointer) (permission-len mandrill-usize)
   (expected-min-revision :uint64) (out-live-revision :pointer)))

(def-rt-cfun "mandrill_identity_mint_csrf" %identity-mint-csrf
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (method-ptr :pointer) (method-len mandrill-usize)
   (uri-ptr :pointer) (uri-len mandrill-usize)
   (out-token-ptr :pointer) (out-token-cap mandrill-usize) (out-token-len :pointer)))

(def-rt-cfun "mandrill_identity_verify_csrf" %identity-verify-csrf
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (method-ptr :pointer) (method-len mandrill-usize)
   (uri-ptr :pointer) (uri-len mandrill-usize)
   (token-ptr :pointer) (token-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_session_flash_push" %identity-session-flash-push
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (msg-ptr :pointer) (msg-len mandrill-usize)
   (out-cookie-ptr :pointer) (out-cookie-cap mandrill-usize) (out-cookie-len :pointer)))

(def-rt-cfun "mandrill_identity_session_flash_pop" %identity-session-flash-pop
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (out-msg-ptr :pointer) (out-msg-cap mandrill-usize) (out-msg-len :pointer)
   (out-cookie-ptr :pointer) (out-cookie-cap mandrill-usize) (out-cookie-len :pointer)))

(def-rt-cfun "mandrill_identity_session_flash_peek" %identity-session-flash-peek
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (out-msg-ptr :pointer) (out-msg-cap mandrill-usize) (out-msg-len :pointer)))

(def-rt-cfun "mandrill_identity_create_role" %identity-create-role
  ((runtime :pointer)
   (role-ptr :pointer) (role-len mandrill-usize)
   (out-role-id-ptr :pointer) (out-role-id-cap mandrill-usize) (out-role-id-len :pointer)
   (out-stamp-ptr :pointer) (out-stamp-cap mandrill-usize) (out-stamp-len :pointer)))

(def-rt-cfun "mandrill_identity_add_role_claim" %identity-add-role-claim
  ((runtime :pointer)
   (role-id-ptr :pointer) (role-id-len mandrill-usize)
   (expected-stamp-ptr :pointer) (expected-stamp-len mandrill-usize)
   (claim-type-ptr :pointer) (claim-type-len mandrill-usize)
   (claim-value-ptr :pointer) (claim-value-len mandrill-usize)
   (out-stamp-ptr :pointer) (out-stamp-cap mandrill-usize) (out-stamp-len :pointer)))

(def-rt-cfun "mandrill_identity_signup_async" %identity-signup-async
  ((runtime :pointer)
   (email-ptr :pointer) (email-len mandrill-usize)
   (password-ptr :pointer) (password-len mandrill-usize)
   (op-id :uint64)))

(def-rt-cfun "mandrill_identity_login_async" %identity-login-async
  ((runtime :pointer)
   (email-ptr :pointer) (email-len mandrill-usize)
   (password-ptr :pointer) (password-len mandrill-usize)
   (persistent :uint32) (op-id :uint64)))

(def-rt-cfun "mandrill_identity_authenticate_async" %identity-authenticate-async
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (method-ptr :pointer) (method-len mandrill-usize)
   (uri-ptr :pointer) (uri-len mandrill-usize)
   (op-id :uint64)))

(def-rt-cfun "mandrill_identity_authorize_live_async" %identity-authorize-live-async
  ((runtime :pointer)
   (user-id-ptr :pointer) (user-id-len mandrill-usize)
   (expected-revision :uint64)
   (perm-ptr :pointer) (perm-len mandrill-usize)
   (role-ptr :pointer) (role-len mandrill-usize)
   (require-recent-auth :uint32)
   (method-ptr :pointer) (method-len mandrill-usize)
   (uri-ptr :pointer) (uri-len mandrill-usize)
   (session-id-ptr :pointer) (session-id-len mandrill-usize)
   (csrf-ptr :pointer) (csrf-len mandrill-usize)
   (op-id :uint64)))

(def-rt-cfun "mandrill_identity_auth_outcome_ctx" %identity-auth-outcome-ctx
  ((runtime :pointer) (outcome-id :uint64) (out-ctx :pointer)))

(def-rt-cfun "mandrill_identity_auth_outcome_details" %identity-auth-outcome-details
  ((runtime :pointer) (outcome-id :uint64)
   (out-username-ptr :pointer) (out-username-cap mandrill-usize) (out-username-len :pointer)
   (out-roles-ptr :pointer) (out-roles-cap mandrill-usize) (out-roles-len :pointer)
   (out-perms-ptr :pointer) (out-perms-cap mandrill-usize) (out-perms-len :pointer)))

(def-rt-cfun "mandrill_identity_auth_outcome_release" %identity-auth-outcome-release
  ((runtime :pointer) (outcome-id :uint64)))

(def-rt-cfun "mandrill_identity_list_roles" %identity-list-roles
  ((runtime :pointer)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_identity_list_users" %identity-list-users
  ((runtime :pointer)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_identity_rename_role" %identity-rename-role
  ((runtime :pointer)
   (role-id-ptr :pointer) (role-id-len mandrill-usize)
   (stamp-ptr :pointer) (stamp-len mandrill-usize)
   (new-name-ptr :pointer) (new-name-len mandrill-usize)
   (out-stamp-ptr :pointer) (out-stamp-cap mandrill-usize) (out-stamp-len :pointer)))

(def-rt-cfun "mandrill_identity_delete_role" %identity-delete-role
  ((runtime :pointer)
   (role-id-ptr :pointer) (role-id-len mandrill-usize)
   (stamp-ptr :pointer) (stamp-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_remove_role_claim" %identity-remove-role-claim
  ((runtime :pointer)
   (role-id-ptr :pointer) (role-id-len mandrill-usize)
   (stamp-ptr :pointer) (stamp-len mandrill-usize)
   (claim-type-ptr :pointer) (claim-type-len mandrill-usize)
   (claim-val-ptr :pointer) (claim-val-len mandrill-usize)
   (out-stamp-ptr :pointer) (out-stamp-cap mandrill-usize) (out-stamp-len :pointer)))

(def-rt-cfun "mandrill_identity_assign_user_role" %identity-assign-user-role
  ((runtime :pointer)
   (user-id-ptr :pointer) (user-id-len mandrill-usize)
   (role-ptr :pointer) (role-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_add_user_claim" %identity-add-user-claim
  ((runtime :pointer)
   (user-id-ptr :pointer) (user-id-len mandrill-usize)
   (claim-type-ptr :pointer) (claim-type-len mandrill-usize)
   (claim-val-ptr :pointer) (claim-val-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_remove_user_claim" %identity-remove-user-claim
  ((runtime :pointer)
   (user-id-ptr :pointer) (user-id-len mandrill-usize)
   (claim-type-ptr :pointer) (claim-type-len mandrill-usize)
   (claim-val-ptr :pointer) (claim-val-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_verify_password" %identity-verify-password
  ((runtime :pointer)
   (username-ptr :pointer) (username-len mandrill-usize)
   (password-ptr :pointer) (password-len mandrill-usize)))

;; Authoritative Protocol & `identity_rs` ABI Output-Buffer Size Constants ----

;; RFC 4122 / RFC 9562 §4 canonical lowercase hyphenated UUID length (`uuid::fmt::Hyphenated::LENGTH`),
;; exact wire format of `identity_rs::models::{UserId, RoleId}` and generated `ConcurrencyStamp`.
(defconstant +rfc4122-uuid-bytes+ 36)

;; Maximum UTF-8 byte length permitted by `identity_rs::models::ConcurrencyStamp::parse`
;; (`identity_rs/src/identity/models/stamps.rs`: `value.len() > 256`). Sizing mutating
;; stamp-returning calls to this protocol ceiling guarantees first-try success without rotating
;; the DB concurrency stamp and conflicting on a sizing retry, while still auto-resizing cleanly.
(defconstant +identity-max-stamp-bytes+ 256)

;; Exact RFC 4648 §5 unpadded Base64url length of a 256-bit HMAC-SHA256 digest
;; (`ceil(32 * 4 / 3) = 43`), emitted by `crates/mandrill_runtime/src/identity.rs::compute_csrf_proof`.
(defconstant +identity-csrf-token-bytes+ 43)

;; RFC 6265 §6.1 minimum per-cookie storage guarantee (4096 bytes per cookie), used as initial
;; buffer capacity for `Set-Cookie` and session-flash endpoints so standard cookies succeed on
;; the first call (avoiding duplicate session rows on retry) while still auto-resizing cleanly.
(defconstant +rfc6265-max-cookie-bytes+ 4096)

;; Public High-Level Wrappers -------------------------------------------------

(defun identity-init (runtime sql-pool-id cookie-key)
  (with-bytes-foreign-slice (k-ptr k-len cookie-key)
    (%identity-init runtime sql-pool-id k-ptr k-len)))

(defun %normalize-same-site-code (same-site)
  (cond
    ((null same-site) +mandrill-cookie-same-site-lax+)
    ((integerp same-site) same-site)
    ((or (eq same-site :lax) (string-equal (string same-site) "lax")) +mandrill-cookie-same-site-lax+)
    ((or (eq same-site :strict) (string-equal (string same-site) "strict")) +mandrill-cookie-same-site-strict+)
    ((or (eq same-site :none) (string-equal (string same-site) "none")) +mandrill-cookie-same-site-none+)
    (t (error "identity-init-with-config: invalid :same-site ~S (expected :lax, :strict, or :none)" same-site))))

(defun identity-init-with-config (runtime sql-pool-id cookie-key
                                  &key (auth-cookie "") (flash-cookie "") (cookie-path "")
                                       (session-ttl-secs 0) (recent-auth-window-secs 0)
                                       (pbkdf2-iterations 0) (same-site :lax)
                                       (cookie-secure nil) (lockout-on-failure t))
  "Initialize `effect_server_identity` with explicit per-app cookie & policy overrides
   (RFC 6265bis + NIST SP 800-132 validated fail-closed in Rust)."
  (with-bytes-foreign-slice (k-ptr k-len cookie-key)
    (with-foreign-slices ((a-ptr a-len (or auth-cookie ""))
                          (f-ptr f-len (or flash-cookie ""))
                          (p-ptr p-len (or cookie-path "")))
      (cffi:with-foreign-object (cfg '(:struct mandrill-identity-config))
        (set-foreign-slots! cfg mandrill-identity-config
          (:slice auth-cookie-name a-ptr a-len)
          (:slice flash-cookie-name f-ptr f-len)
          (:slice cookie-path p-ptr p-len)
          (session-ttl-secs (or session-ttl-secs 0))
          (recent-auth-window-secs (or recent-auth-window-secs 0))
          (pbkdf2-iterations (or pbkdf2-iterations 0))
          (cookie-same-site (%normalize-same-site-code same-site))
          (cookie-secure (if cookie-secure 1 0))
          (lockout-on-failure (if lockout-on-failure 1 0)))
        (%identity-init-with-config runtime sql-pool-id k-ptr k-len cfg)))))

(defun identity-signup (runtime email password &optional (capacity 0))
  "Register a new unprivileged user via `identity_rs` with ACL2 Domain 9 pre-checked output buffer.
Returns `(values status user-id-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +rfc4122-uuid-bytes+)))
    (with-foreign-slices ((e-ptr e-len email) (p-ptr p-len password))
      (call-with-prechecked-mutating-out init-cap #'read-foreign-utf8-string
        (lambda (out-ptr out-cap out-len)
          (%identity-signup runtime e-ptr e-len p-ptr p-len out-ptr out-cap out-len))))))

(defun identity-login (runtime email password &optional (capacity 0))
  "Authenticate credentials via `identity_rs` and issue signed `Set-Cookie` with ACL2 Domain 9 pre-checked output buffer.
Returns `(values status set-cookie-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +rfc6265-max-cookie-bytes+)))
    (with-foreign-slices ((e-ptr e-len email) (p-ptr p-len password))
      (call-with-prechecked-mutating-out init-cap #'read-foreign-utf8-string
        (lambda (out-ptr out-cap out-len)
          (%identity-login runtime e-ptr e-len p-ptr p-len out-ptr out-cap out-len))))))

(defun identity-logout (runtime cookie &optional (capacity 0))
  "Revoke an active `identity_rs` session and emit a clearing `Set-Cookie` with ACL2 Domain 9 pre-checked output buffer.
Returns `(values status clear-cookie-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +rfc6265-max-cookie-bytes+)))
    (with-utf8-foreign-slice (c-ptr c-len cookie)
      (call-with-prechecked-mutating-out init-cap #'read-foreign-utf8-string
        (lambda (out-ptr out-cap out-len)
          (%identity-logout runtime c-ptr c-len out-ptr out-cap out-len))))))

(defun %read-foreign-identity-auth-ctx (ctx-ptr)
  (cffi:with-foreign-slots ((is-authenticated grant-mask policy-revision)
                            ctx-ptr (:struct mandrill-identity-auth-ctx))
    (make-identity-auth-ctx
     :authenticated-p (not (zerop is-authenticated))
     :grant-mask grant-mask
     :policy-revision policy-revision
     :user-id (read-foreign-slot-string ctx-ptr 'mandrill-identity-auth-ctx 'user-id)
     :concurrency-stamp (read-foreign-slot-string ctx-ptr 'mandrill-identity-auth-ctx 'concurrency-stamp)
     :csrf-token (read-foreign-slot-string ctx-ptr 'mandrill-identity-auth-ctx 'csrf-token))))

(defun identity-authenticate-cookie (runtime cookie)
  (with-utf8-foreign-slice (c-ptr c-len cookie)
    (cffi:with-foreign-object (ctx-ptr '(:struct mandrill-identity-auth-ctx))
      (let ((status (%identity-authenticate-cookie runtime c-ptr c-len ctx-ptr)))
        (if (= status +mandrill-status-ok+)
            (values status (%read-foreign-identity-auth-ctx ctx-ptr))
            (values status nil))))))

(defun identity-grant-role-claim (runtime user-id role permission)
  (with-foreign-slices ((u-ptr u-len user-id) (r-ptr r-len role) (p-ptr p-len permission))
    (%identity-grant-role-claim runtime u-ptr u-len r-ptr r-len p-ptr p-len)))

(defun identity-revoke-role-claim (runtime user-id role permission)
  (with-foreign-slices ((u-ptr u-len user-id) (r-ptr r-len role) (p-ptr p-len permission))
    (%identity-revoke-role-claim runtime u-ptr u-len r-ptr r-len p-ptr p-len)))

(defun identity-check-permission (runtime cookie permission &key (expected-min-revision 0))
  (with-foreign-slices ((c-ptr c-len cookie) (p-ptr p-len permission))
    (with-out-scalar (out-rev :uint64 :always-return t)
      (%identity-check-permission runtime c-ptr c-len p-ptr p-len expected-min-revision out-rev))))

(defun identity-mint-csrf (runtime cookie method uri &optional (capacity 0))
  "Mint a method+URI-bound `ProtectedRequestGrant` CSRF token with auto-resizing output buffer."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +identity-csrf-token-bytes+)))
    (with-foreign-slices ((c-ptr c-len cookie) (m-ptr m-len method) (u-ptr u-len uri))
      (call-with-resizable-out-string init-cap
        (lambda (out-ptr out-cap out-len)
          (%identity-mint-csrf runtime c-ptr c-len m-ptr m-len u-ptr u-len out-ptr out-cap out-len))))))

(defun identity-verify-csrf (runtime cookie method uri token)
  (with-foreign-slices ((c-ptr c-len cookie) (m-ptr m-len method) (u-ptr u-len uri) (t-ptr t-len token))
    (%identity-verify-csrf runtime c-ptr c-len m-ptr m-len u-ptr u-len t-ptr t-len)))

(defun identity-session-flash-push (runtime cookie message &optional (capacity 0))
  "Push a flash message onto the Encrypt-then-MAC session cookie with auto-resizing output buffer.
Returns `(values status set-cookie-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +rfc6265-max-cookie-bytes+)))
    (with-foreign-slices ((c-ptr c-len (or cookie "")) (m-ptr m-len message))
      (call-with-resizable-out-string init-cap
        (lambda (out-ptr out-cap out-len)
          (%identity-session-flash-push runtime c-ptr c-len m-ptr m-len out-ptr out-cap out-len))))))

(defun identity-session-flash-pop (runtime cookie &optional (msg-capacity 0) (cookie-capacity 0))
  "Pop the oldest flash message (FIFO) from the Encrypt-then-MAC session cookie with auto-resizing buffers.
Returns `(values status message-or-nil set-cookie-or-nil)`."
  (let ((m-cap (if (and msg-capacity (plusp msg-capacity)) msg-capacity +rfc6265-max-cookie-bytes+))
        (c-cap (if (and cookie-capacity (plusp cookie-capacity)) cookie-capacity +rfc6265-max-cookie-bytes+)))
    (with-utf8-foreign-slice (c-ptr c-len cookie)
      (call-with-two-resizable-outs
       (lambda (msg-ptr msg-cap out-msg-len ck-ptr ck-cap out-ck-len)
         (%identity-session-flash-pop runtime c-ptr c-len
                                      msg-ptr msg-cap out-msg-len
                                      ck-ptr ck-cap out-ck-len))
       :first-string t
       :second-string t
       :initial-cap1 m-cap
       :initial-cap2 c-cap))))

(defun identity-session-flash-peek (runtime cookie &key (capacity 0))
  "Peek the oldest flash message (FIFO) from the session cookie WITHOUT modifying the cookie.
Returns `(values status message-or-nil)` (`+mandrill-status-not-found+` if empty or invalid)."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +rfc6265-max-cookie-bytes+)))
    (with-utf8-foreign-slice (c-ptr c-len (or cookie ""))
      (call-with-resizable-out-string init-cap
        (lambda (out-ptr out-cap out-len)
          (%identity-session-flash-peek runtime c-ptr c-len out-ptr out-cap out-len))))))

(defun identity-create-role (runtime role-name &optional (role-id-capacity 0) (stamp-capacity 0))
  "Create a role via `identity_rs::RoleManager::create` with auto-resizing output buffers.
Returns `(values status role-id concurrency-stamp)`."
  (let ((id-cap (if (and role-id-capacity (plusp role-id-capacity))
                    role-id-capacity
                    +rfc4122-uuid-bytes+))
        (st-cap (if (and stamp-capacity (plusp stamp-capacity))
                    stamp-capacity
                    +identity-max-stamp-bytes+)))
    (with-utf8-foreign-slice (r-ptr r-len role-name)
      (call-with-two-resizable-outs
       (lambda (id-ptr c-id out-id-len st-ptr c-st out-st-len)
         (%identity-create-role runtime r-ptr r-len
                                id-ptr c-id out-id-len
                                st-ptr c-st out-st-len))
       :first-string t
       :second-string t
       :initial-cap1 id-cap
       :initial-cap2 st-cap))))

(defun identity-add-role-claim (runtime role-id expected-stamp claim-type claim-value &optional (stamp-capacity 0))
  "Add a claim to ROLE-ID with `ConcurrencyStamp` optimistic locking and auto-resizing output buffer.
Returns `(values status new-stamp)`."
  (let* ((stamp-str (or expected-stamp ""))
         (init-cap (if (and stamp-capacity (plusp stamp-capacity))
                       stamp-capacity
                       (max +identity-max-stamp-bytes+ (length stamp-str)))))
    (with-foreign-slices ((r-ptr r-len role-id)
                          (s-ptr s-len stamp-str)
                          (ct-ptr ct-len claim-type)
                          (cv-ptr cv-len claim-value))
      (call-with-resizable-out-string init-cap
        (lambda (out-ptr out-cap out-len)
          (%identity-add-role-claim runtime r-ptr r-len s-ptr s-len ct-ptr ct-len cv-ptr cv-len
                                    out-ptr out-cap out-len))))))

(defun identity-signup-async (runtime email password op-id)
  "Submit non-blocking user signup onto `EventRing` (`IdentityOpComplete` with `outcome-id`)."
  (with-foreign-slices ((e-ptr e-len email) (p-ptr p-len password))
    (%identity-signup-async runtime e-ptr e-len p-ptr p-len op-id)))

(defun identity-login-async (runtime email password op-id &key (persistent nil))
  "Submit non-blocking credential login onto `EventRing` (`IdentityOpComplete` with `outcome-id`)."
  (with-foreign-slices ((e-ptr e-len email) (p-ptr p-len password))
    (%identity-login-async runtime e-ptr e-len p-ptr p-len (if persistent 1 0) op-id)))

(defun identity-authenticate-async (runtime cookie method uri op-id)
  "Submit non-blocking cookie/bearer authentication onto `EventRing` (`IdentityOpComplete`)."
  (with-foreign-slices ((c-ptr c-len cookie) (m-ptr m-len method) (u-ptr u-len uri))
    (%identity-authenticate-async runtime c-ptr c-len m-ptr m-len u-ptr u-len op-id)))

(defun identity-authorize-live-async (runtime user-id expected-revision op-id
                                      &key (permission "") (role "") (require-recent-auth nil)
                                           (method "") (uri "") (session-id "") (csrf-token ""))
  "Submit non-blocking live DB TOCTOU + RBAC + CSRF authorization onto `EventRing`."
  (with-foreign-slices ((u-ptr u-len user-id)
                        (p-ptr p-len (or permission ""))
                        (r-ptr r-len (or role ""))
                        (m-ptr m-len (or method ""))
                        (uri-ptr uri-len (or uri ""))
                        (s-ptr s-len (or session-id ""))
                        (c-ptr c-len (or csrf-token "")))
    (%identity-authorize-live-async
     runtime u-ptr u-len expected-revision p-ptr p-len r-ptr r-len
     (if require-recent-auth 1 0) m-ptr m-len uri-ptr uri-len
     s-ptr s-len c-ptr c-len op-id)))

(defun identity-auth-outcome-ctx (runtime outcome-id)
  "Borrow `identity-auth-ctx` from a retained async OUTCOME-ID. Returns `(values status ctx-or-nil)`."
  (cffi:with-foreign-object (ctx-ptr '(:struct mandrill-identity-auth-ctx))
    (let ((status (%identity-auth-outcome-ctx runtime outcome-id ctx-ptr)))
      (if (= status +mandrill-status-ok+)
          (values status (%read-foreign-identity-auth-ctx ctx-ptr))
          (values status nil)))))

(defun identity-auth-outcome-details (runtime outcome-id
                                      &key (username-capacity 0) (roles-capacity 0) (perms-capacity 0))
  "Read `(username, newline-joined roles, newline-joined permissions)` for retained async OUTCOME-ID.
Probes exact capacities automatically when capacities are 0. Returns `(values status username roles perms)`."
  (cffi:with-foreign-objects ((out-u-len 'mandrill-usize)
                              (out-r-len 'mandrill-usize)
                              (out-p-len 'mandrill-usize))
    (let ((u-cap (or username-capacity 0))
          (r-cap (or roles-capacity 0))
          (p-cap (or perms-capacity 0)))
      (loop repeat 4 do
        (setf (cffi:mem-ref out-u-len 'mandrill-usize) 0
              (cffi:mem-ref out-r-len 'mandrill-usize) 0
              (cffi:mem-ref out-p-len 'mandrill-usize) 0)
        (with-foreign-out-buffer (u-ptr uc u-cap)
          (with-foreign-out-buffer (r-ptr rc r-cap)
            (with-foreign-out-buffer (p-ptr pc p-cap)
              (let ((status (%identity-auth-outcome-details
                             runtime outcome-id
                             u-ptr uc out-u-len
                             r-ptr rc out-r-len
                             p-ptr pc out-p-len)))
                (cond
                  ((= status +mandrill-status-ok+)
                   (return-from identity-auth-outcome-details
                     (values status
                             (read-foreign-utf8-string u-ptr (cffi:mem-ref out-u-len 'mandrill-usize))
                             (read-foreign-utf8-string r-ptr (cffi:mem-ref out-r-len 'mandrill-usize))
                             (read-foreign-utf8-string p-ptr (cffi:mem-ref out-p-len 'mandrill-usize)))))
                  ((= status +mandrill-status-memory-underbudget+)
                   (let ((need-u (cffi:mem-ref out-u-len 'mandrill-usize))
                         (need-r (cffi:mem-ref out-r-len 'mandrill-usize))
                         (need-p (cffi:mem-ref out-p-len 'mandrill-usize)))
                     (unless (or (> need-u u-cap) (> need-r r-cap) (> need-p p-cap))
                       (return-from identity-auth-outcome-details (values status nil nil nil)))
                     (setf u-cap (max u-cap need-u)
                           r-cap (max r-cap need-r)
                           p-cap (max p-cap need-p))))
                  (t
                   (return-from identity-auth-outcome-details (values status nil nil nil)))))))))
      (values +mandrill-status-memory-underbudget+ nil nil nil))))

(defun identity-auth-outcome-release (runtime outcome-id)
  "Release a retained async `IdentityAuthOutcome` handle."
  (%identity-auth-outcome-release runtime outcome-id))

;; RBAC Admin Enumeration, Role/User Claim CRUD, & Password Verification ------

(defun %unpack-identity-roles (octets)
  "Unpack `[count:u32_le]([id_len:u32][id][name_len:u32][name][stamp_len:u32][stamp])...`
into a list of `(id name stamp)` triples."
  (when (or (null octets) (zerop (length octets)))
    (return-from %unpack-identity-roles nil))
  (let* ((total (length octets))
         (pos 0)
         (count (%read-u32-le-checked octets pos total)))
    (incf pos 4)
    (labels ((take-str ()
               (let ((len (%read-u32-le-checked octets pos total)))
                 (incf pos 4)
                 (when (> (+ pos len) total)
                   (error "Truncated packed identity role string: need ~D bytes at offset ~D (length ~D)"
                          len pos total))
                 (prog1 (babel:octets-to-string octets :start pos :end (+ pos len) :encoding :utf-8)
                   (incf pos len)))))
      (loop repeat count
            collect (list (take-str) (take-str) (take-str))))))

(defun %unpack-identity-users (octets)
  "Unpack `[count:u32_le]([id_len:u32][id][uname_len:u32][uname][locked:u8][stamp_len:u32][stamp])...`
into a list of `(id username locked-p stamp)` tuples."
  (when (or (null octets) (zerop (length octets)))
    (return-from %unpack-identity-users nil))
  (let* ((total (length octets))
         (pos 0)
         (count (%read-u32-le-checked octets pos total)))
    (incf pos 4)
    (labels ((take-str ()
               (let ((len (%read-u32-le-checked octets pos total)))
                 (incf pos 4)
                 (when (> (+ pos len) total)
                   (error "Truncated packed identity user string: need ~D bytes at offset ~D (length ~D)"
                          len pos total))
                 (prog1 (babel:octets-to-string octets :start pos :end (+ pos len) :encoding :utf-8)
                   (incf pos len))))
             (take-bool ()
               (when (>= pos total)
                 (error "Truncated packed identity user locked flag at offset ~D (length ~D)"
                        pos total))
               (prog1 (not (zerop (aref octets pos)))
                 (incf pos 1))))
      (loop repeat count
            collect (list (take-str) (take-str) (take-bool) (take-str))))))

(defun identity-list-roles (runtime &key (capacity 0))
  "List all `identity_rs` roles ordered by `normalized_name ASC` via two-phase sizing.
Returns `(values status list-of-(id name stamp))`."
  (multiple-value-bind (status octets)
      (call-with-resizable-out-bytes capacity
        (lambda (out-ptr out-cap out-len)
          (%identity-list-roles runtime out-ptr out-cap out-len)))
    (if (= status +mandrill-status-ok+)
        (values status (%unpack-identity-roles octets))
        (values status nil))))

(defun identity-list-users (runtime &key (capacity 0))
  "List all `identity_rs` users ordered by `normalized_user_name ASC` via two-phase sizing.
Returns `(values status list-of-(id username locked-p stamp))`."
  (multiple-value-bind (status octets)
      (call-with-resizable-out-bytes capacity
        (lambda (out-ptr out-cap out-len)
          (%identity-list-users runtime out-ptr out-cap out-len)))
    (if (= status +mandrill-status-ok+)
        (values status (%unpack-identity-users octets))
        (values status nil))))

(defun identity-rename-role (runtime role-id expected-stamp new-name &key (capacity 0))
  "Rename an existing `identity_rs` role with `ConcurrencyStamp` optimistic locking and auto-resizing output buffer.
Returns `(values status new-stamp)`."
  (let* ((stamp-str (or expected-stamp ""))
         (init-cap (if (and capacity (plusp capacity))
                       capacity
                       (max +identity-max-stamp-bytes+ (length stamp-str)))))
    (with-foreign-slices ((r-ptr r-len role-id)
                          (s-ptr s-len stamp-str)
                          (n-ptr n-len new-name))
      (call-with-resizable-out-string init-cap
        (lambda (out-ptr out-cap out-len)
          (%identity-rename-role runtime r-ptr r-len s-ptr s-len n-ptr n-len
                                 out-ptr out-cap out-len))))))

(defun identity-delete-role (runtime role-id expected-stamp)
  "Delete an existing `identity_rs` role with `ConcurrencyStamp` optimistic-lock verification."
  (with-foreign-slices ((r-ptr r-len role-id)
                        (s-ptr s-len (or expected-stamp "")))
    (%identity-delete-role runtime r-ptr r-len s-ptr s-len)))

(defun identity-remove-role-claim (runtime role-id expected-stamp claim-type claim-value &key (capacity 0))
  "Remove a claim from an existing `identity_rs` role with `ConcurrencyStamp` optimistic locking and auto-resizing output buffer.
Returns `(values status new-stamp)`."
  (let* ((stamp-str (or expected-stamp ""))
         (init-cap (if (and capacity (plusp capacity))
                       capacity
                       (max +identity-max-stamp-bytes+ (length stamp-str)))))
    (with-foreign-slices ((r-ptr r-len role-id)
                          (s-ptr s-len stamp-str)
                          (ct-ptr ct-len claim-type)
                          (cv-ptr cv-len claim-value))
      (call-with-resizable-out-string init-cap
        (lambda (out-ptr out-cap out-len)
          (%identity-remove-role-claim runtime r-ptr r-len s-ptr s-len ct-ptr ct-len cv-ptr cv-len
                                       out-ptr out-cap out-len))))))

(defun identity-assign-user-role (runtime user-id role-name)
  "Assign an ALREADY-EXISTING `identity_rs` role to USER-ID (`NotFound` if role does not exist)."
  (with-foreign-slices ((u-ptr u-len user-id)
                        (r-ptr r-len role-name))
    (%identity-assign-user-role runtime u-ptr u-len r-ptr r-len)))

(defun identity-add-user-claim (runtime user-id claim-type claim-value)
  "Add a direct user claim in `effect_identity_user_claims` via `UserManager::add_claim`."
  (with-foreign-slices ((u-ptr u-len user-id)
                        (ct-ptr ct-len claim-type)
                        (cv-ptr cv-len claim-value))
    (%identity-add-user-claim runtime u-ptr u-len ct-ptr ct-len cv-ptr cv-len)))

(defun identity-remove-user-claim (runtime user-id claim-type claim-value)
  "Remove a direct user claim from `effect_identity_user_claims` via `UserManager::remove_claim`."
  (with-foreign-slices ((u-ptr u-len user-id)
                        (ct-ptr ct-len claim-type)
                        (cv-ptr cv-len claim-value))
    (%identity-remove-user-claim runtime u-ptr u-len ct-ptr ct-len cv-ptr cv-len)))

(defun identity-verify-password (runtime username password)
  "Verify USERNAME + PASSWORD via `SignInManager` without mutating session cookies."
  (with-foreign-slices ((u-ptr u-len username)
                        (p-ptr p-len password))
    (%identity-verify-password runtime u-ptr u-len p-ptr p-len)))

;; Phase R14: V2 Config, Keyring, MFA, Passkeys, External Login, Bearer, Scoped Pages, & UI ---

(defstruct identity-config-v2
  (auth-cookie "" :type string)
  (flash-cookie "" :type string)
  (cookie-path "" :type string)
  (session-ttl-secs 86400 :type integer)
  (recent-auth-window-secs 900 :type integer)
  (pbkdf2-iterations 10000 :type integer)
  (same-site :lax)
  (cookie-secure nil :type boolean)
  (lockout-on-failure t :type boolean)
  (password-min-length 6 :type integer)
  (password-require-digit t :type boolean)
  (password-require-lower t :type boolean)
  (password-require-upper t :type boolean)
  (password-require-non-alnum t :type boolean)
  (password-required-unique-chars 1 :type integer)
  (lockout-max-failed-attempts 5 :type integer)
  (lockout-allowed-for-new-users t :type boolean)
  (lockout-default-secs 300 :type integer)
  (require-confirmed-email nil :type boolean)
  (require-confirmed-phone nil :type boolean)
  (require-unique-email nil :type boolean)
  (challenge-capacity 32 :type integer)
  (admission-limit 32 :type integer)
  (crypto-workers 4 :type integer)
  (cookie-http-only t :type boolean)
  (enable-durable-sessions t :type boolean)
  (role-claim-type "" :type string)
  (name-claim-type "" :type string)
  (user-id-claim-type "" :type string)
  (permission-claim-type "" :type string))

(defstruct identity-keyring-status
  (active-key-id "" :type string)
  (active-count 0 :type (unsigned-byte 32))
  (decrypt-only-count 0 :type (unsigned-byte 32))
  (revoked-count 0 :type (unsigned-byte 32))
  (total-rotations 0 :type (unsigned-byte 64)))

(defstruct scoped-account-item
  (id "" :type string)
  (user-name "" :type string)
  (email "" :type string)
  (email-confirmed-p nil :type boolean)
  (two-factor-enabled-p nil :type boolean))

(defstruct scoped-accounts-page
  (items nil :type list)
  (has-next-p nil :type boolean)
  (next-cursor "" :type string))

(defstruct scoped-role-item
  (id "" :type string)
  (name "" :type string))

(defstruct scoped-roles-page
  (items nil :type list)
  (has-next-p nil :type boolean)
  (next-cursor "" :type string))

;; Raw Phase R14 C-ABI Entrypoints (24 exports)

(def-rt-cfun "mandrill_identity_init_with_config_v2" %identity-init-with-config-v2
  ((runtime :pointer) (sql-pool-id :uint64)
   (cookie-key-ptr :pointer) (cookie-key-len mandrill-usize)
   (config-v2 :pointer)))

(def-rt-cfun "mandrill_identity_auth_outcome_cookie" %identity-auth-outcome-cookie
  ((runtime :pointer) (outcome-id :uint64)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_identity_auth_outcome_pending_2fa" %identity-auth-outcome-pending-2fa
  ((runtime :pointer) (outcome-id :uint64)
   (out-is-pending :pointer)
   (out-token-ptr :pointer) (out-token-cap mandrill-usize) (out-token-len :pointer)))

(def-rt-cfun "mandrill_identity_keyring_rotate" %identity-keyring-rotate
  ((runtime :pointer)
   (out-key-id-ptr :pointer) (out-key-id-cap mandrill-usize) (out-key-id-len :pointer)))

(def-rt-cfun "mandrill_identity_keyring_revoke" %identity-keyring-revoke
  ((runtime :pointer) (key-id-ptr :pointer) (key-id-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_keyring_status" %identity-keyring-status
  ((runtime :pointer) (out-status :pointer)))

(def-rt-cfun "mandrill_identity_keyring_protect" %identity-keyring-protect
  ((runtime :pointer)
   (plaintext-ptr :pointer) (plaintext-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_identity_keyring_unprotect" %identity-keyring-unprotect
  ((runtime :pointer)
   (ciphertext-ptr :pointer) (ciphertext-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_identity_change_password" %identity-change-password
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (old-pw-ptr :pointer) (old-pw-len mandrill-usize)
   (new-pw-ptr :pointer) (new-pw-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_generate_email_token" %identity-generate-email-token
  ((runtime :pointer)
   (user-id-ptr :pointer) (user-id-len mandrill-usize)
   (out-token-ptr :pointer) (out-token-cap mandrill-usize) (out-token-len :pointer)))

(def-rt-cfun "mandrill_identity_confirm_email" %identity-confirm-email
  ((runtime :pointer)
   (user-id-ptr :pointer) (user-id-len mandrill-usize)
   (token-ptr :pointer) (token-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_mfa_enable_totp" %identity-mfa-enable-totp
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (out-shared-key-ptr :pointer) (out-shared-key-cap mandrill-usize) (out-shared-key-len :pointer)
   (out-recovery-codes-ptr :pointer) (out-recovery-codes-cap mandrill-usize) (out-recovery-codes-len :pointer)))

(def-rt-cfun "mandrill_identity_mfa_verify_totp" %identity-mfa-verify-totp
  ((runtime :pointer)
   (pending-token-ptr :pointer) (pending-token-len mandrill-usize)
   (code-ptr :pointer) (code-len mandrill-usize)
   (out-cookie-ptr :pointer) (out-cookie-cap mandrill-usize) (out-cookie-len :pointer)))

(def-rt-cfun "mandrill_identity_mfa_consume_recovery_code" %identity-mfa-consume-recovery-code
  ((runtime :pointer)
   (pending-token-ptr :pointer) (pending-token-len mandrill-usize)
   (recovery-code-ptr :pointer) (recovery-code-len mandrill-usize)
   (out-cookie-ptr :pointer) (out-cookie-cap mandrill-usize) (out-cookie-len :pointer)))

(def-rt-cfun "mandrill_identity_passkey_login_options" %identity-passkey-login-options
  ((runtime :pointer)
   (username-ptr :pointer) (username-len mandrill-usize)
   (out-json-ptr :pointer) (out-json-cap mandrill-usize) (out-json-len :pointer)))

(def-rt-cfun "mandrill_identity_passkey_login" %identity-passkey-login
  ((runtime :pointer)
   (assertion-json-ptr :pointer) (assertion-json-len mandrill-usize)
   (out-cookie-ptr :pointer) (out-cookie-cap mandrill-usize) (out-cookie-len :pointer)))

(def-rt-cfun "mandrill_identity_external_login" %identity-external-login
  ((runtime :pointer)
   (provider-ptr :pointer) (provider-len mandrill-usize)
   (provider-key-ptr :pointer) (provider-key-len mandrill-usize)
   (email-ptr :pointer) (email-len mandrill-usize)
   (out-cookie-ptr :pointer) (out-cookie-cap mandrill-usize) (out-cookie-len :pointer)))

(def-rt-cfun "mandrill_identity_bearer_issue" %identity-bearer-issue
  ((runtime :pointer)
   (username-ptr :pointer) (username-len mandrill-usize)
   (password-ptr :pointer) (password-len mandrill-usize)
   (out-access-ptr :pointer) (out-access-cap mandrill-usize) (out-access-len :pointer)
   (out-refresh-ptr :pointer) (out-refresh-cap mandrill-usize) (out-refresh-len :pointer)))

(def-rt-cfun "mandrill_identity_bearer_refresh" %identity-bearer-refresh
  ((runtime :pointer)
   (refresh-ptr :pointer) (refresh-len mandrill-usize)
   (out-access-ptr :pointer) (out-access-cap mandrill-usize) (out-access-len :pointer)
   (out-new-refresh-ptr :pointer) (out-new-refresh-cap mandrill-usize) (out-new-refresh-len :pointer)))

(def-rt-cfun "mandrill_identity_bearer_logout" %identity-bearer-logout
  ((runtime :pointer) (refresh-ptr :pointer) (refresh-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_personal_data_job" %identity-personal-data-job
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (out-json-ptr :pointer) (out-json-cap mandrill-usize) (out-json-len :pointer)))

(def-rt-cfun "mandrill_identity_accounts_page_scoped" %identity-accounts-page-scoped
  ((runtime :pointer)
   (actor-cookie-ptr :pointer) (actor-cookie-len mandrill-usize)
   (after-cursor-ptr :pointer) (after-cursor-len mandrill-usize)
   (limit :uint32)
   (required-perm-ptr :pointer) (required-perm-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_identity_roles_page_scoped" %identity-roles-page-scoped
  ((runtime :pointer)
   (actor-cookie-ptr :pointer) (actor-cookie-len mandrill-usize)
   (after-cursor-ptr :pointer) (after-cursor-len mandrill-usize)
   (limit :uint32)
   (required-perm-ptr :pointer) (required-perm-len mandrill-usize)
   (out-ptr :pointer) (out-cap mandrill-usize) (out-len :pointer)))

(def-rt-cfun "mandrill_identity_render_ui_page" %identity-render-ui-page
  ((runtime :pointer) (page-kind :uint32)
   (csrf-token-ptr :pointer) (csrf-token-len mandrill-usize)
   (message-ptr :pointer) (message-len mandrill-usize)
   (out-html-ptr :pointer) (out-html-cap mandrill-usize) (out-html-len :pointer)))

;; High-Level Phase R14 Wrappers

(defun identity-init-with-config-v2 (runtime sql-pool-id cookie-key config-v2)
  "Initialize `effect_server_identity` with full V2 password, lockout, sign-in, claims,
durable sessions, keyring, and regional prepared backing configuration."
  (let ((cfg-v2 (or config-v2 (make-identity-config-v2))))
    (with-bytes-foreign-slice (k-ptr k-len cookie-key)
      (with-foreign-slices ((a-ptr a-len (or (identity-config-v2-auth-cookie cfg-v2) ""))
                            (f-ptr f-len (or (identity-config-v2-flash-cookie cfg-v2) ""))
                            (p-ptr p-len (or (identity-config-v2-cookie-path cfg-v2) ""))
                            (rc-ptr rc-len (or (identity-config-v2-role-claim-type cfg-v2) ""))
                            (nc-ptr nc-len (or (identity-config-v2-name-claim-type cfg-v2) ""))
                            (uc-ptr uc-len (or (identity-config-v2-user-id-claim-type cfg-v2) ""))
                            (pc-ptr pc-len (or (identity-config-v2-permission-claim-type cfg-v2) "")))
        (cffi:with-foreign-object (raw '(:struct mandrill-identity-config-v2))
          (let ((base-ptr (cffi:foreign-slot-pointer raw '(:struct mandrill-identity-config-v2) 'base)))
            (set-foreign-slots! base-ptr mandrill-identity-config
              (:slice auth-cookie-name a-ptr a-len)
              (:slice flash-cookie-name f-ptr f-len)
              (:slice cookie-path p-ptr p-len)
              (session-ttl-secs (or (identity-config-v2-session-ttl-secs cfg-v2) 0))
              (recent-auth-window-secs (or (identity-config-v2-recent-auth-window-secs cfg-v2) 0))
              (pbkdf2-iterations (or (identity-config-v2-pbkdf2-iterations cfg-v2) 0))
              (cookie-same-site (%normalize-same-site-code (identity-config-v2-same-site cfg-v2)))
              (cookie-secure (if (identity-config-v2-cookie-secure cfg-v2) 1 0))
              (lockout-on-failure (if (identity-config-v2-lockout-on-failure cfg-v2) 1 0))))
          (set-foreign-slots! raw mandrill-identity-config-v2
            (password-min-length (identity-config-v2-password-min-length cfg-v2))
            (password-require-digit (if (identity-config-v2-password-require-digit cfg-v2) 1 0))
            (password-require-lower (if (identity-config-v2-password-require-lower cfg-v2) 1 0))
            (password-require-upper (if (identity-config-v2-password-require-upper cfg-v2) 1 0))
            (password-require-non-alnum (if (identity-config-v2-password-require-non-alnum cfg-v2) 1 0))
            (password-required-unique-chars (identity-config-v2-password-required-unique-chars cfg-v2))
            (lockout-max-failed-attempts (identity-config-v2-lockout-max-failed-attempts cfg-v2))
            (lockout-allowed-for-new-users (if (identity-config-v2-lockout-allowed-for-new-users cfg-v2) 1 0))
            (lockout-default-secs (identity-config-v2-lockout-default-secs cfg-v2))
            (require-confirmed-email (if (identity-config-v2-require-confirmed-email cfg-v2) 1 0))
            (require-confirmed-phone (if (identity-config-v2-require-confirmed-phone cfg-v2) 1 0))
            (require-unique-email (if (identity-config-v2-require-unique-email cfg-v2) 1 0))
            (challenge-capacity (identity-config-v2-challenge-capacity cfg-v2))
            (admission-limit (identity-config-v2-admission-limit cfg-v2))
            (crypto-workers (identity-config-v2-crypto-workers cfg-v2))
            (cookie-http-only (if (identity-config-v2-cookie-http-only cfg-v2) 1 0))
            (enable-durable-sessions (if (identity-config-v2-enable-durable-sessions cfg-v2) 1 0))
            (:slice role-claim-type rc-ptr rc-len)
            (:slice name-claim-type nc-ptr nc-len)
            (:slice user-id-claim-type uc-ptr uc-len)
            (:slice permission-claim-type pc-ptr pc-len))
          (%identity-init-with-config-v2 runtime sql-pool-id k-ptr k-len raw))))))

(defun identity-auth-outcome-cookie (runtime outcome-id &optional (capacity 0))
  "Copy the `Set-Cookie` header retained on OUTCOME-ID (or `0` for last sync outcome).
Returns `(values status set-cookie-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +rfc6265-max-cookie-bytes+)))
    (call-with-resizable-out-string init-cap
      (lambda (out-ptr out-cap out-len)
        (%identity-auth-outcome-cookie runtime outcome-id out-ptr out-cap out-len)))))

(defun identity-auth-outcome-pending-2fa (runtime outcome-id &optional (capacity 0))
  "Inspect whether OUTCOME-ID requires 2FA and copy its pending token.
Returns `(values status pending-p token-or-nil)`."
  (cffi:with-foreign-objects ((out-pending :uint32)
                              (out-len 'mandrill-usize))
    (let ((cap (if (and capacity (plusp capacity)) capacity 256))
          (retries-left 1))
      (loop
        (setf (cffi:mem-ref out-pending :uint32) 0
              (cffi:mem-ref out-len 'mandrill-usize) 0)
        (multiple-value-bind (st pending-p tok needed)
            (with-foreign-out-buffer (buf c cap)
              (let ((s (%identity-auth-outcome-pending-2fa
                        runtime outcome-id out-pending buf c out-len)))
                (let ((pend (not (zerop (cffi:mem-ref out-pending :uint32))))
                      (need (cffi:mem-ref out-len 'mandrill-usize)))
                  (if (= s +mandrill-status-ok+)
                      (values s pend (if pend (read-foreign-utf8-string buf need) nil) 0)
                      (values s pend nil need)))))
          (cond
            ((= st +mandrill-status-ok+)
             (return (values st pending-p tok)))
            ((and (plusp retries-left)
                  (= st +mandrill-status-memory-underbudget+)
                  (> needed cap))
             (decf retries-left)
             (setf cap needed))
            (t
             (return (values st pending-p nil)))))))))

(defun identity-keyring-rotate (runtime &optional (capacity 0))
  "Rotate the durable keyring with ACL2 Domain 9 pre-checked output buffer.
Returns `(values status active-key-id-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +rfc4122-uuid-bytes+)))
    (call-with-prechecked-mutating-out init-cap #'read-foreign-utf8-string
      (lambda (out-ptr out-cap out-len)
        (%identity-keyring-rotate runtime out-ptr out-cap out-len)))))

(defun identity-keyring-revoke (runtime key-id)
  "Revoke a keyring key by UUID (terminal `Revoked` state persisted in durable SQL)."
  (with-utf8-foreign-slice (k-ptr k-len key-id)
    (%identity-keyring-revoke runtime k-ptr k-len)))

(defun identity-keyring-status (runtime)
  "Inspect durable keyring status. Returns `(values status identity-keyring-status-or-nil)`."
  (cffi:with-foreign-object (st-ptr '(:struct mandrill-identity-keyring-status))
    (let ((st (%identity-keyring-status runtime st-ptr)))
      (if (= st +mandrill-status-ok+)
          (cffi:with-foreign-slots ((active-key-id-len active-count decrypt-only-count
                                     revoked-count total-rotations)
                                    st-ptr (:struct mandrill-identity-keyring-status))
            (let* ((key-bytes (cffi:foreign-slot-pointer
                               st-ptr '(:struct mandrill-identity-keyring-status) 'active-key-id))
                   (klen (min active-key-id-len +rfc4122-uuid-bytes+)))
              (values st
                      (make-identity-keyring-status
                       :active-key-id (read-foreign-utf8-string key-bytes klen)
                       :active-count active-count
                       :decrypt-only-count decrypt-only-count
                       :revoked-count revoked-count
                       :total-rotations total-rotations))))
          (values st nil)))))

(defun identity-keyring-protect (runtime plaintext &optional (capacity 0))
  "Encrypt PLAINTEXT (string or octet vector) under the newest `Active` keyring key.
Returns `(values status ciphertext-or-nil)`."
  (with-bytes-foreign-slice (p-ptr p-len plaintext)
    (call-with-resizable-out-string (if (and capacity (plusp capacity)) capacity 256)
      (lambda (out-ptr out-cap out-len)
        (%identity-keyring-protect runtime p-ptr p-len out-ptr out-cap out-len)))))

(defun identity-keyring-unprotect (runtime ciphertext &optional (capacity 0))
  "Decrypt CIPHERTEXT under any `Active` or `DecryptOnly` key; rejects `Revoked` keys.
Returns `(values status plaintext-octets-or-nil)`."
  (with-utf8-foreign-slice (c-ptr c-len ciphertext)
    (call-with-resizable-out-bytes (if (and capacity (plusp capacity)) capacity 256)
      (lambda (out-ptr out-cap out-len)
        (%identity-keyring-unprotect runtime c-ptr c-len out-ptr out-cap out-len)))))

(defun identity-change-password (runtime cookie old-pw new-pw)
  "Change password for the authenticated session, rotating `security_stamp` (`StaleGrant (23)` for prior sessions)."
  (with-foreign-slices ((c-ptr c-len cookie)
                        (o-ptr o-len old-pw)
                        (n-ptr n-len new-pw))
    (%identity-change-password runtime c-ptr c-len o-ptr o-len n-ptr n-len)))

(defun identity-generate-email-token (runtime user-id &optional (capacity 0))
  "Generate a purpose-bound email confirmation token for USER-ID.
Returns `(values status token-or-nil)`."
  (with-utf8-foreign-slice (u-ptr u-len user-id)
    (call-with-resizable-out-string (if (and capacity (plusp capacity)) capacity 256)
      (lambda (out-ptr out-cap out-len)
        (%identity-generate-email-token runtime u-ptr u-len out-ptr out-cap out-len)))))

(defun identity-confirm-email (runtime user-id token)
  "Confirm USER-ID's email using a purpose-bound confirmation token."
  (with-foreign-slices ((u-ptr u-len user-id)
                        (t-ptr t-len token))
    (%identity-confirm-email runtime u-ptr u-len t-ptr t-len)))

(defun identity-mfa-enable-totp (runtime cookie &optional (shared-key-cap 0) (recovery-codes-cap 0))
  "Enable TOTP 2FA and emit `(values status shared-key recovery-codes-nl)`."
  (let ((k-cap (if (and shared-key-cap (plusp shared-key-cap)) shared-key-cap 64))
        (r-cap (if (and recovery-codes-cap (plusp recovery-codes-cap)) recovery-codes-cap 512)))
    (with-utf8-foreign-slice (c-ptr c-len cookie)
      (call-with-two-resizable-outs
       (lambda (kp kc kl rp rc rl)
         (%identity-mfa-enable-totp runtime c-ptr c-len kp kc kl rp rc rl))
       :first-string t
       :second-string t
       :initial-cap1 k-cap
       :initial-cap2 r-cap))))

(defun identity-mfa-verify-totp (runtime pending-token code &optional (capacity 0))
  "Complete a pending 2FA login using a 6-digit TOTP code with ACL2 Domain 9 pre-checked output buffer.
Returns `(values status set-cookie-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +rfc6265-max-cookie-bytes+)))
    (with-foreign-slices ((p-ptr p-len pending-token)
                          (code-ptr code-len code))
      (call-with-prechecked-mutating-out init-cap #'read-foreign-utf8-string
        (lambda (out-ptr out-cap out-len)
          (%identity-mfa-verify-totp runtime p-ptr p-len code-ptr code-len out-ptr out-cap out-len))))))

(defun identity-mfa-consume-recovery-code (runtime pending-token recovery-code &optional (capacity 0))
  "Complete a pending 2FA login using a single-use recovery code with ACL2 Domain 9 pre-checked output buffer.
Returns `(values status set-cookie-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +rfc6265-max-cookie-bytes+)))
    (with-foreign-slices ((p-ptr p-len pending-token)
                          (r-ptr r-len recovery-code))
      (call-with-prechecked-mutating-out init-cap #'read-foreign-utf8-string
        (lambda (out-ptr out-cap out-len)
          (%identity-mfa-consume-recovery-code runtime p-ptr p-len r-ptr r-len out-ptr out-cap out-len))))))

(defun identity-passkey-login-options (runtime username &optional (capacity 0))
  "Generate WebAuthn passkey assertion options JSON. Returns `(values status json-or-nil)`."
  (with-utf8-foreign-slice (u-ptr u-len (or username ""))
    (call-with-resizable-out-string (if (and capacity (plusp capacity)) capacity 2048)
      (lambda (out-ptr out-cap out-len)
        (%identity-passkey-login-options runtime u-ptr u-len out-ptr out-cap out-len)))))

(defun identity-passkey-login (runtime assertion-json &optional (capacity 0))
  "Complete WebAuthn passkey assertion login with ACL2 Domain 9 pre-checked output buffer.
Returns `(values status set-cookie-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +rfc6265-max-cookie-bytes+)))
    (with-utf8-foreign-slice (a-ptr a-len assertion-json)
      (call-with-prechecked-mutating-out init-cap #'read-foreign-utf8-string
        (lambda (out-ptr out-cap out-len)
          (%identity-passkey-login runtime a-ptr a-len out-ptr out-cap out-len))))))

(defun identity-external-login (runtime provider provider-key email &optional (capacity 0))
  "Complete external provider login with ACL2 Domain 9 pre-checked output buffer.
Returns `(values status set-cookie-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +rfc6265-max-cookie-bytes+)))
    (with-foreign-slices ((prov-ptr prov-len provider)
                          (pk-ptr pk-len provider-key)
                          (em-ptr em-len email))
      (call-with-prechecked-mutating-out init-cap #'read-foreign-utf8-string
        (lambda (out-ptr out-cap out-len)
          (%identity-external-login runtime prov-ptr prov-len pk-ptr pk-len em-ptr em-len
                                    out-ptr out-cap out-len))))))

(defun identity-bearer-issue (runtime username password &optional (access-cap 0) (refresh-cap 0))
  "Issue a bearer `(access-token, refresh-token)` pair. Returns `(values status access refresh)`."
  (let ((a-cap (if (and access-cap (plusp access-cap)) access-cap 1024))
        (r-cap (if (and refresh-cap (plusp refresh-cap)) refresh-cap 1024)))
    (with-foreign-slices ((u-ptr u-len username)
                          (p-ptr p-len password))
      (call-with-two-resizable-outs
       (lambda (ap ac al rp rc rl)
         (%identity-bearer-issue runtime u-ptr u-len p-ptr p-len ap ac al rp rc rl))
       :first-string t
       :second-string t
       :initial-cap1 a-cap
       :initial-cap2 r-cap))))

(defun identity-bearer-refresh (runtime refresh-token &optional (access-cap 0) (new-refresh-cap 0))
  "Atomically rotate a bearer refresh token. Returns `(values status access new-refresh)`."
  (let ((a-cap (if (and access-cap (plusp access-cap)) access-cap 1024))
        (r-cap (if (and new-refresh-cap (plusp new-refresh-cap)) new-refresh-cap 1024)))
    (with-utf8-foreign-slice (rt-ptr rt-len refresh-token)
      (call-with-two-resizable-outs
       (lambda (ap ac al rp rc rl)
         (%identity-bearer-refresh runtime rt-ptr rt-len ap ac al rp rc rl))
       :first-string t
       :second-string t
       :initial-cap1 a-cap
       :initial-cap2 r-cap))))

(defun identity-bearer-logout (runtime refresh-token)
  "Revoke a bearer refresh token in SQL."
  (with-utf8-foreign-slice (rt-ptr rt-len refresh-token)
    (%identity-bearer-logout runtime rt-ptr rt-len)))

(defun identity-personal-data-job (runtime cookie &optional (capacity 0))
  "Export authenticated user personal data as structured JSON. Returns `(values status json-or-nil)`."
  (with-utf8-foreign-slice (c-ptr c-len cookie)
    (call-with-resizable-out-string (if (and capacity (plusp capacity)) capacity 4096)
      (lambda (out-ptr out-cap out-len)
        (%identity-personal-data-job runtime c-ptr c-len out-ptr out-cap out-len)))))

(defun %unpack-scoped-accounts-page (octets)
  "Unpack `[count:u32] { [id:len+utf8] [user-name:len+utf8] [email:len+utf8] [email-confirmed:u8] [two-factor-enabled:u8] }* [has-next:u8] [next-cursor:len+utf8]`."
  (when (or (null octets) (zerop (length octets)))
    (return-from %unpack-scoped-accounts-page (make-scoped-accounts-page)))
  (let* ((total (length octets))
         (pos 0)
         (count (%read-u32-le-checked octets pos total)))
    (incf pos 4)
    (labels ((take-str ()
               (let ((len (%read-u32-le-checked octets pos total)))
                 (incf pos 4)
                 (when (> (+ pos len) total)
                   (error "Truncated scoped accounts string: need ~D bytes at offset ~D (length ~D)"
                          len pos total))
                 (prog1 (babel:octets-to-string octets :start pos :end (+ pos len) :encoding :utf-8)
                   (incf pos len))))
             (take-bool ()
               (when (>= pos total)
                 (error "Truncated scoped accounts bool flag at offset ~D (length ~D)" pos total))
               (prog1 (not (zerop (aref octets pos)))
                 (incf pos 1))))
      (let* ((items (loop repeat count
                          collect (make-scoped-account-item
                                   :id (take-str)
                                   :user-name (take-str)
                                   :email (take-str)
                                   :email-confirmed-p (take-bool)
                                   :two-factor-enabled-p (take-bool))))
             (has-next (take-bool))
             (next-cursor (take-str)))
        (make-scoped-accounts-page
         :items items
         :has-next-p has-next
         :next-cursor next-cursor)))))

(defun %unpack-scoped-roles-page (octets)
  "Unpack `[count:u32] { [id:len+utf8] [name:len+utf8] }* [has-next:u8] [next-cursor:len+utf8]`."
  (when (or (null octets) (zerop (length octets)))
    (return-from %unpack-scoped-roles-page (make-scoped-roles-page)))
  (let* ((total (length octets))
         (pos 0)
         (count (%read-u32-le-checked octets pos total)))
    (incf pos 4)
    (labels ((take-str ()
               (let ((len (%read-u32-le-checked octets pos total)))
                 (incf pos 4)
                 (when (> (+ pos len) total)
                   (error "Truncated scoped roles string: need ~D bytes at offset ~D (length ~D)"
                          len pos total))
                 (prog1 (babel:octets-to-string octets :start pos :end (+ pos len) :encoding :utf-8)
                   (incf pos len))))
             (take-bool ()
               (when (>= pos total)
                 (error "Truncated scoped roles bool flag at offset ~D (length ~D)" pos total))
               (prog1 (not (zerop (aref octets pos)))
                 (incf pos 1))))
      (let* ((items (loop repeat count
                          collect (make-scoped-role-item
                                   :id (take-str)
                                   :name (take-str))))
             (has-next (take-bool))
             (next-cursor (take-str)))
        (make-scoped-roles-page
         :items items
         :has-next-p has-next
         :next-cursor next-cursor)))))

(defun identity-accounts-page-scoped (runtime actor-cookie after-cursor limit required-perm &optional (capacity 0))
  "Scoped bounded accounts pagination (`limit` in `1..=200`). Returns `(values status scoped-accounts-page-or-nil)`."
  (with-foreign-slices ((c-ptr c-len actor-cookie)
                        (cur-ptr cur-len (or after-cursor ""))
                        (p-ptr p-len (or required-perm "")))
    (multiple-value-bind (status octets)
        (call-with-resizable-out-bytes (if (and capacity (plusp capacity)) capacity 4096)
          (lambda (out-ptr out-cap out-len)
            (%identity-accounts-page-scoped
             runtime c-ptr c-len cur-ptr cur-len limit p-ptr p-len out-ptr out-cap out-len)))
      (if (= status +mandrill-status-ok+)
          (values status (%unpack-scoped-accounts-page octets))
          (values status nil)))))

(defun identity-roles-page-scoped (runtime actor-cookie after-cursor limit required-perm &optional (capacity 0))
  "Scoped bounded roles pagination (`limit` in `1..=200`). Returns `(values status scoped-roles-page-or-nil)`."
  (with-foreign-slices ((c-ptr c-len actor-cookie)
                        (cur-ptr cur-len (or after-cursor ""))
                        (p-ptr p-len (or required-perm "")))
    (multiple-value-bind (status octets)
        (call-with-resizable-out-bytes (if (and capacity (plusp capacity)) capacity 4096)
          (lambda (out-ptr out-cap out-len)
            (%identity-roles-page-scoped
             runtime c-ptr c-len cur-ptr cur-len limit p-ptr p-len out-ptr out-cap out-len)))
      (if (= status +mandrill-status-ok+)
          (values status (%unpack-scoped-roles-page octets))
          (values status nil)))))

(defun identity-render-ui-page (runtime page-kind csrf-token message &optional (capacity 0))
  "Render an account UI page (`+mandrill-identity-ui-*+`, `0..=13`) via `EffectHtmlIdentityUiRenderer`.
Returns `(values status html-string-or-nil)`."
  (with-foreign-slices ((csrf-ptr csrf-len (or csrf-token ""))
                        (msg-ptr msg-len (or message "")))
    (call-with-resizable-out-string (if (and capacity (plusp capacity)) capacity 8192)
      (lambda (out-ptr out-cap out-len)
        (%identity-render-ui-page
         runtime page-kind csrf-ptr csrf-len msg-ptr msg-len out-ptr out-cap out-len)))))

;; Feature 4B: Full-Surface `effect_server_identity` Config & Workflow Bindings ---

;; Named protocol/buffer size & enum constants (zero magic numbers in Layer-2 wrappers)
(defconstant +mandrill-passkey-uv-required+ 0)
(defconstant +mandrill-passkey-uv-preferred+ 1)
(defconstant +mandrill-passkey-uv-discouraged+ 2)

(defconstant +mandrill-lockout-unchanged+ 0)
(defconstant +mandrill-lockout-enable+ 1)
(defconstant +mandrill-lockout-disable+ 2)

(defconstant +mandrill-identity-stage-cookie+ 0)
(defconstant +mandrill-identity-stage-prepared-cookie+ 1)
(defconstant +mandrill-identity-stage-selected-bearer+ 2)
(defconstant +mandrill-identity-stage-prepared-bearer+ 3)
(defconstant +mandrill-identity-stage-selected-antiforgery+ 4)
(defconstant +mandrill-identity-stage-authorization+ 5)

(defconstant +identity-token-init-bytes+ 512)
(defconstant +identity-json-init-bytes+ 4096)
(defconstant +identity-assertion-init-bytes+ 1024)
(defconstant +identity-authenticator-key-init-bytes+ 128)
(defconstant +identity-recovery-codes-init-bytes+ 1024)
(defconstant +identity-passkey-options-init-bytes+ 4096)

;; Raw Feature 4B C-ABI Entrypoints (39 exports)

(def-rt-cfun "mandrill_identity_configure_ext" %identity-configure-ext
  ((runtime :pointer)
   (allowed-username-chars-ptr :pointer) (allowed-username-chars-len mandrill-usize)
   (default-provider-ptr :pointer) (default-provider-len mandrill-usize)
   (email-provider-ptr :pointer) (email-provider-len mandrill-usize)
   (change-email-provider-ptr :pointer) (change-email-provider-len mandrill-usize)
   (password-reset-provider-ptr :pointer) (password-reset-provider-len mandrill-usize)
   (change-phone-provider-ptr :pointer) (change-phone-provider-len mandrill-usize)
   (authenticator-provider-ptr :pointer) (authenticator-provider-len mandrill-usize)
   (authenticator-issuer-ptr :pointer) (authenticator-issuer-len mandrill-usize)
   (token-lifespan-secs :uint64)
   (email-claim-type-ptr :pointer) (email-claim-type-len mandrill-usize)
   (security-stamp-claim-type-ptr :pointer) (security-stamp-claim-type-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_configure_passkeys" %identity-configure-passkeys
  ((runtime :pointer)
   (rp-id-ptr :pointer) (rp-id-len mandrill-usize)
   (rp-name-ptr :pointer) (rp-name-len mandrill-usize)
   (origins-nl-ptr :pointer) (origins-nl-len mandrill-usize)
   (user-verification :uint32)))

(def-rt-cfun "mandrill_identity_configure_external_provider" %identity-configure-external-provider
  ((runtime :pointer)
   (provider-ptr :pointer) (provider-len mandrill-usize)
   (signing-key-ptr :pointer) (signing-key-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_sign_external_assertion" %identity-sign-external-assertion
  ((runtime :pointer)
   (provider-ptr :pointer) (provider-len mandrill-usize)
   (provider-key-ptr :pointer) (provider-key-len mandrill-usize)
   (email-ptr :pointer) (email-len mandrill-usize)
   (ttl-secs :int64)
   (out-assertion-ptr :pointer) (out-assertion-cap mandrill-usize) (out-assertion-len :pointer)))

(def-rt-cfun "mandrill_identity_configure_browser" %identity-configure-browser
  ((runtime :pointer)
   (origins-nl-ptr :pointer) (origins-nl-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_step_up_password" %identity-step-up-password
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (password-ptr :pointer) (password-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_remove_password" %identity-remove-password
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_password_recovery_token" %identity-password-recovery-token
  ((runtime :pointer)
   (user-id-ptr :pointer) (user-id-len mandrill-usize)
   (out-token-ptr :pointer) (out-token-cap mandrill-usize) (out-token-len :pointer)))

(def-rt-cfun "mandrill_identity_recover_password" %identity-recover-password
  ((runtime :pointer)
   (user-id-ptr :pointer) (user-id-len mandrill-usize)
   (token-ptr :pointer) (token-len mandrill-usize)
   (new-pw-ptr :pointer) (new-pw-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_mfa_complete_external_authenticator"
    %identity-mfa-complete-external-authenticator
  ((runtime :pointer)
   (pending-token-ptr :pointer) (pending-token-len mandrill-usize)
   (code-ptr :pointer) (code-len mandrill-usize)
   (persistent :uint32)
   (out-cookie-ptr :pointer) (out-cookie-cap mandrill-usize) (out-cookie-len :pointer)))

(def-rt-cfun "mandrill_identity_mfa_complete_external_recovery_code"
    %identity-mfa-complete-external-recovery-code
  ((runtime :pointer)
   (pending-token-ptr :pointer) (pending-token-len mandrill-usize)
   (code-ptr :pointer) (code-len mandrill-usize)
   (persistent :uint32)
   (out-cookie-ptr :pointer) (out-cookie-cap mandrill-usize) (out-cookie-len :pointer)))

(def-rt-cfun "mandrill_identity_mfa_complete_registry_factor"
    %identity-mfa-complete-registry-factor
  ((runtime :pointer)
   (pending-token-ptr :pointer) (pending-token-len mandrill-usize)
   (provider-ptr :pointer) (provider-len mandrill-usize)
   (code-ptr :pointer) (code-len mandrill-usize)
   (persistent :uint32)
   (out-cookie-ptr :pointer) (out-cookie-cap mandrill-usize) (out-cookie-len :pointer)))

(def-rt-cfun "mandrill_identity_mfa_complete_external_registry_factor"
    %identity-mfa-complete-external-registry-factor
  ((runtime :pointer)
   (pending-token-ptr :pointer) (pending-token-len mandrill-usize)
   (provider-ptr :pointer) (provider-len mandrill-usize)
   (code-ptr :pointer) (code-len mandrill-usize)
   (persistent :uint32)
   (out-cookie-ptr :pointer) (out-cookie-cap mandrill-usize) (out-cookie-len :pointer)))

(def-rt-cfun "mandrill_identity_mfa_pending_factor_providers"
    %identity-mfa-pending-factor-providers
  ((runtime :pointer)
   (pending-token-ptr :pointer) (pending-token-len mandrill-usize)
   (out-providers-ptr :pointer) (out-providers-cap mandrill-usize) (out-providers-len :pointer)))

(def-rt-cfun "mandrill_identity_mfa_pending_factor_token"
    %identity-mfa-pending-factor-token
  ((runtime :pointer)
   (pending-token-ptr :pointer) (pending-token-len mandrill-usize)
   (provider-ptr :pointer) (provider-len mandrill-usize)
   (out-token-ptr :pointer) (out-token-cap mandrill-usize) (out-token-len :pointer)))

(def-rt-cfun "mandrill_identity_mfa_reset_authenticator" %identity-mfa-reset-authenticator
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (out-key-ptr :pointer) (out-key-cap mandrill-usize) (out-key-len :pointer)))

(def-rt-cfun "mandrill_identity_mfa_enable_authenticator" %identity-mfa-enable-authenticator
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (code-ptr :pointer) (code-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_mfa_disable_two_factor" %identity-mfa-disable-two-factor
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_mfa_regenerate_recovery_codes"
    %identity-mfa-regenerate-recovery-codes
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (count :uint32)
   (out-codes-ptr :pointer) (out-codes-cap mandrill-usize) (out-codes-len :pointer)))

(def-rt-cfun "mandrill_identity_passkey_begin_enrollment" %identity-passkey-begin-enrollment
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (origin-ptr :pointer) (origin-len mandrill-usize)
   (out-token-ptr :pointer) (out-token-cap mandrill-usize) (out-token-len :pointer)
   (out-options-json-ptr :pointer) (out-options-json-cap mandrill-usize) (out-options-json-len :pointer)))

(def-rt-cfun "mandrill_identity_passkey_enroll" %identity-passkey-enroll
  ((runtime :pointer)
   (enrollment-token-ptr :pointer) (enrollment-token-len mandrill-usize)
   (registration-json-ptr :pointer) (registration-json-len mandrill-usize)
   (passkey-name-ptr :pointer) (passkey-name-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_passkey_remove" %identity-passkey-remove
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (credential-id-b64-ptr :pointer) (credential-id-b64-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_external_login_verified" %identity-external-login-verified
  ((runtime :pointer)
   (provider-ptr :pointer) (provider-len mandrill-usize)
   (signed-assertion-ptr :pointer) (signed-assertion-len mandrill-usize)
   (persistent :uint32)
   (out-cookie-ptr :pointer) (out-cookie-cap mandrill-usize) (out-cookie-len :pointer)))

(def-rt-cfun "mandrill_identity_external_link" %identity-external-link
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (provider-ptr :pointer) (provider-len mandrill-usize)
   (signed-assertion-ptr :pointer) (signed-assertion-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_external_unlink" %identity-external-unlink
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (provider-ptr :pointer) (provider-len mandrill-usize)
   (provider-key-ptr :pointer) (provider-key-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_set_email" %identity-set-email
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (email-ptr :pointer) (email-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_set_phone_number" %identity-set-phone-number
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (phone-ptr :pointer) (phone-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_preferences_get" %identity-preferences-get
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (key-uuid-ptr :pointer) (key-uuid-len mandrill-usize)
   (out-rev-ptr :pointer) (out-rev-cap mandrill-usize) (out-rev-len :pointer)
   (out-json-ptr :pointer) (out-json-cap mandrill-usize) (out-json-len :pointer)))

(def-rt-cfun "mandrill_identity_preferences_put" %identity-preferences-put
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (key-uuid-ptr :pointer) (key-uuid-len mandrill-usize)
   (expected-rev-ptr :pointer) (expected-rev-len mandrill-usize)
   (expires-at-unix :int64)
   (payload-json-ptr :pointer) (payload-json-len mandrill-usize)
   (out-rev-ptr :pointer) (out-rev-cap mandrill-usize) (out-rev-len :pointer)))

(def-rt-cfun "mandrill_identity_account_snapshot" %identity-account-snapshot
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (out-revision :pointer)
   (out-json-ptr :pointer) (out-json-cap mandrill-usize) (out-json-len :pointer)))

(def-rt-cfun "mandrill_identity_mutate_account_snapshot" %identity-mutate-account-snapshot
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (expected-revision :int64)
   (phone-ptr :pointer) (phone-len mandrill-usize)
   (clear-phone :uint32)
   (lockout-mode :uint32)
   (reset-access-failed :uint32)
   (out-revision :pointer)))

(def-rt-cfun "mandrill_identity_delete_account" %identity-delete-account
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_deliver" %identity-deliver
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (request-id-ptr :pointer) (request-id-len mandrill-usize)
   (ttl-secs :int64)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (payload-json-ptr :pointer) (payload-json-len mandrill-usize)
   (out-id-ptr :pointer) (out-id-cap mandrill-usize) (out-id-len :pointer)
   (out-rev-ptr :pointer) (out-rev-cap mandrill-usize) (out-rev-len :pointer)))

(def-rt-cfun "mandrill_identity_notify" %identity-notify
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (request-id-ptr :pointer) (request-id-len mandrill-usize)
   (ttl-secs :int64)
   (kind-ptr :pointer) (kind-len mandrill-usize)
   (payload-json-ptr :pointer) (payload-json-len mandrill-usize)
   (out-id-ptr :pointer) (out-id-cap mandrill-usize) (out-id-len :pointer)
   (out-rev-ptr :pointer) (out-rev-cap mandrill-usize) (out-rev-len :pointer)))

(def-rt-cfun "mandrill_identity_request_personal_data_job" %identity-request-personal-data-job
  ((runtime :pointer)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (job-id-ptr :pointer) (job-id-len mandrill-usize)
   (ttl-secs :int64)
   (payload-json-ptr :pointer) (payload-json-len mandrill-usize)
   (out-id-ptr :pointer) (out-id-cap mandrill-usize) (out-id-len :pointer)
   (out-rev-ptr :pointer) (out-rev-cap mandrill-usize) (out-rev-len :pointer)))

(def-rt-cfun "mandrill_identity_browser_issue_antiforgery" %identity-browser-issue-antiforgery
  ((runtime :pointer)
   (origin-ptr :pointer) (origin-len mandrill-usize)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (out-token-ptr :pointer) (out-token-cap mandrill-usize) (out-token-len :pointer)
   (out-set-cookie-ptr :pointer) (out-set-cookie-cap mandrill-usize) (out-set-cookie-len :pointer)))

(def-rt-cfun "mandrill_identity_browser_retain_pending" %identity-browser-retain-pending
  ((runtime :pointer)
   (pending-token-ptr :pointer) (pending-token-len mandrill-usize)
   (origin-ptr :pointer) (origin-len mandrill-usize)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (csrf-ptr :pointer) (csrf-len mandrill-usize)))

(def-rt-cfun "mandrill_identity_browser_resume_pending" %identity-browser-resume-pending
  ((runtime :pointer)
   (origin-ptr :pointer) (origin-len mandrill-usize)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (csrf-ptr :pointer) (csrf-len mandrill-usize)
   (out-pending-token-ptr :pointer) (out-pending-token-cap mandrill-usize) (out-pending-token-len :pointer)))

(def-rt-cfun "mandrill_identity_stage_check" %identity-stage-check
  ((runtime :pointer)
   (stage-kind :uint32)
   (method-ptr :pointer) (method-len mandrill-usize)
   (uri-ptr :pointer) (uri-len mandrill-usize)
   (origin-ptr :pointer) (origin-len mandrill-usize)
   (cookie-ptr :pointer) (cookie-len mandrill-usize)
   (authorization-ptr :pointer) (authorization-len mandrill-usize)
   (csrf-ptr :pointer) (csrf-len mandrill-usize)
   (required-policy-ptr :pointer) (required-policy-len mandrill-usize)
   (max-header-bytes mandrill-usize)
   (out-passed :pointer)))

;; High-Level Feature 4B Wrappers ---------------------------------------------

(defun identity-configure-ext (runtime
                               &key (allowed-user-name-characters "")
                                    (default-provider "")
                                    (email-confirmation-provider "")
                                    (change-email-provider "")
                                    (password-reset-provider "")
                                    (change-phone-provider "")
                                    (authenticator-provider "")
                                    (authenticator-issuer "")
                                    (token-lifespan-secs 0)
                                    (email-claim-type "")
                                    (security-stamp-claim-type ""))
  "Apply strictly additive extended identity configuration (`TokenOptions`, `UserOptions`, extra claims)."
  (with-foreign-slices ((a-ptr a-len (or allowed-user-name-characters ""))
                        (dp-ptr dp-len (or default-provider ""))
                        (ep-ptr ep-len (or email-confirmation-provider ""))
                        (ce-ptr ce-len (or change-email-provider ""))
                        (pr-ptr pr-len (or password-reset-provider ""))
                        (cp-ptr cp-len (or change-phone-provider ""))
                        (ap-ptr ap-len (or authenticator-provider ""))
                        (ai-ptr ai-len (or authenticator-issuer ""))
                        (ec-ptr ec-len (or email-claim-type ""))
                        (sc-ptr sc-len (or security-stamp-claim-type "")))
    (%identity-configure-ext
     runtime a-ptr a-len dp-ptr dp-len ep-ptr ep-len ce-ptr ce-len pr-ptr pr-len
     cp-ptr cp-len ap-ptr ap-len ai-ptr ai-len (or token-lifespan-secs 0)
     ec-ptr ec-len sc-ptr sc-len)))

(defun identity-configure-passkeys (runtime rp-id rp-name origins-nl
                                    &optional (user-verification +mandrill-passkey-uv-required+))
  "Configure explicit WebAuthn/Passkey RP ID, display name, newline-separated trusted origins, and UV policy."
  (with-foreign-slices ((id-ptr id-len rp-id)
                        (nm-ptr nm-len rp-name)
                        (or-ptr or-len origins-nl))
    (%identity-configure-passkeys runtime id-ptr id-len nm-ptr nm-len or-ptr or-len user-verification)))

(defun identity-configure-external-provider (runtime provider signing-key)
  "Register or rotate an allowlisted external identity provider with a >= 32-byte signing key."
  (with-utf8-foreign-slice (p-ptr p-len provider)
    (with-bytes-foreign-slice (k-ptr k-len signing-key)
      (%identity-configure-external-provider runtime p-ptr p-len k-ptr k-len))))

(defun identity-sign-external-assertion (runtime provider provider-key email ttl-secs &optional (capacity 0))
  "Mint a cryptographically signed, time-bounded external assertion for an allowlisted provider.
Returns `(values status assertion-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +identity-assertion-init-bytes+)))
    (with-foreign-slices ((p-ptr p-len provider)
                          (pk-ptr pk-len provider-key)
                          (em-ptr em-len (or email "")))
      (call-with-resizable-out-string init-cap
        (lambda (out-ptr out-cap out-len)
          (%identity-sign-external-assertion
           runtime p-ptr p-len pk-ptr pk-len em-ptr em-len ttl-secs out-ptr out-cap out-len))))))

(defun identity-configure-browser (runtime origins-nl)
  "Configure explicit newline-separated trusted browser origins for `BrowserSelection`."
  (with-utf8-foreign-slice (o-ptr o-len origins-nl)
    (%identity-configure-browser runtime o-ptr o-len)))

(defun identity-step-up-password (runtime cookie password)
  "Refresh a single-use `RecentSelfGrant` for COOKIE by re-verifying PASSWORD."
  (with-foreign-slices ((c-ptr c-len cookie) (p-ptr p-len password))
    (%identity-step-up-password runtime c-ptr c-len p-ptr p-len)))

(defun identity-remove-password (runtime cookie)
  "Remove the account password via `workflows::remove_password` (requires recent auth)."
  (with-utf8-foreign-slice (c-ptr c-len cookie)
    (%identity-remove-password runtime c-ptr c-len)))

(defun identity-password-recovery-token (runtime user-id &optional (capacity 0))
  "Generate a purpose-bound password recovery token. Returns `(values status token-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +identity-token-init-bytes+)))
    (with-utf8-foreign-slice (u-ptr u-len user-id)
      (call-with-resizable-out-string init-cap
        (lambda (out-ptr out-cap out-len)
          (%identity-password-recovery-token runtime u-ptr u-len out-ptr out-cap out-len))))))

(defun identity-recover-password (runtime user-id token new-password)
  "Complete purpose-bound password recovery via `workflows::recover_password`."
  (with-foreign-slices ((u-ptr u-len user-id)
                        (t-ptr t-len token)
                        (p-ptr p-len new-password))
    (%identity-recover-password runtime u-ptr u-len t-ptr t-len p-ptr p-len)))

(defun identity-mfa-complete-external-authenticator (runtime pending-token code
                                                     &key (persistent nil) (capacity 0))
  "Complete external primary proof with authenticator code. Returns `(values status set-cookie-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +rfc6265-max-cookie-bytes+)))
    (with-foreign-slices ((p-ptr p-len pending-token) (c-ptr c-len code))
      (call-with-prechecked-mutating-out init-cap #'read-foreign-utf8-string
        (lambda (out-ptr out-cap out-len)
          (%identity-mfa-complete-external-authenticator
           runtime p-ptr p-len c-ptr c-len (if persistent 1 0) out-ptr out-cap out-len))))))

(defun identity-mfa-complete-external-recovery-code (runtime pending-token recovery-code
                                                     &key (persistent nil) (capacity 0))
  "Complete external primary proof with recovery code. Returns `(values status set-cookie-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +rfc6265-max-cookie-bytes+)))
    (with-foreign-slices ((p-ptr p-len pending-token) (c-ptr c-len recovery-code))
      (call-with-prechecked-mutating-out init-cap #'read-foreign-utf8-string
        (lambda (out-ptr out-cap out-len)
          (%identity-mfa-complete-external-recovery-code
           runtime p-ptr p-len c-ptr c-len (if persistent 1 0) out-ptr out-cap out-len))))))

(defun identity-mfa-complete-registry-factor (runtime pending-token provider code
                                              &key (persistent nil) (capacity 0))
  "Complete pending login with a named registry factor. Returns `(values status set-cookie-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +rfc6265-max-cookie-bytes+)))
    (with-foreign-slices ((p-ptr p-len pending-token)
                          (pr-ptr pr-len provider)
                          (c-ptr c-len code))
      (call-with-prechecked-mutating-out init-cap #'read-foreign-utf8-string
        (lambda (out-ptr out-cap out-len)
          (%identity-mfa-complete-registry-factor
           runtime p-ptr p-len pr-ptr pr-len c-ptr c-len (if persistent 1 0)
           out-ptr out-cap out-len))))))

(defun identity-mfa-complete-external-registry-factor (runtime pending-token provider code
                                                       &key (persistent nil) (capacity 0))
  "Complete external pending login with a named registry factor. Returns `(values status set-cookie-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +rfc6265-max-cookie-bytes+)))
    (with-foreign-slices ((p-ptr p-len pending-token)
                          (pr-ptr pr-len provider)
                          (c-ptr c-len code))
      (call-with-prechecked-mutating-out init-cap #'read-foreign-utf8-string
        (lambda (out-ptr out-cap out-len)
          (%identity-mfa-complete-external-registry-factor
           runtime p-ptr p-len pr-ptr pr-len c-ptr c-len (if persistent 1 0)
           out-ptr out-cap out-len))))))

(defun identity-mfa-pending-factor-providers (runtime pending-token &optional (capacity 0))
  "List eligible registry two-factor providers (`\\n`-separated) for PENDING-TOKEN.
Returns `(values status providers-nl-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +identity-token-init-bytes+)))
    (with-utf8-foreign-slice (p-ptr p-len pending-token)
      (call-with-resizable-out-string init-cap
        (lambda (out-ptr out-cap out-len)
          (%identity-mfa-pending-factor-providers runtime p-ptr p-len out-ptr out-cap out-len))))))

(defun identity-mfa-pending-factor-token (runtime pending-token provider &optional (capacity 0))
  "Generate a factor delivery token for PROVIDER under PENDING-TOKEN.
Returns `(values status token-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +identity-token-init-bytes+)))
    (with-foreign-slices ((p-ptr p-len pending-token) (pr-ptr pr-len provider))
      (call-with-resizable-out-string init-cap
        (lambda (out-ptr out-cap out-len)
          (%identity-mfa-pending-factor-token
           runtime p-ptr p-len pr-ptr pr-len out-ptr out-cap out-len))))))

(defun identity-mfa-reset-authenticator (runtime cookie &optional (capacity 0))
  "Reset and install a fresh authenticator shared key. Returns `(values status key-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +identity-authenticator-key-init-bytes+)))
    (with-utf8-foreign-slice (c-ptr c-len cookie)
      (call-with-prechecked-mutating-out init-cap #'read-foreign-utf8-string
        (lambda (out-ptr out-cap out-len)
          (%identity-mfa-reset-authenticator runtime c-ptr c-len out-ptr out-cap out-len))))))

(defun identity-mfa-enable-authenticator (runtime cookie code)
  "Verify TOTP possession and enable authenticator MFA via `workflows::enable_authenticator`."
  (with-foreign-slices ((c-ptr c-len cookie) (k-ptr k-len code))
    (%identity-mfa-enable-authenticator runtime c-ptr c-len k-ptr k-len)))

(defun identity-mfa-disable-two-factor (runtime cookie)
  "Disable two-factor authentication via `workflows::disable_two_factor`."
  (with-utf8-foreign-slice (c-ptr c-len cookie)
    (%identity-mfa-disable-two-factor runtime c-ptr c-len)))

(defun identity-mfa-regenerate-recovery-codes (runtime cookie count &optional (capacity 0))
  "Regenerate COUNT (`1..=64`) recovery codes (`\\n`-separated). Returns `(values status codes-nl-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +identity-recovery-codes-init-bytes+)))
    (with-utf8-foreign-slice (c-ptr c-len cookie)
      (call-with-prechecked-mutating-out init-cap #'read-foreign-utf8-string
        (lambda (out-ptr out-cap out-len)
          (%identity-mfa-regenerate-recovery-codes
           runtime c-ptr c-len count out-ptr out-cap out-len))))))

(defun identity-passkey-begin-enrollment (runtime cookie &key (origin "") (token-cap 0) (options-cap 0))
  "Begin WebAuthn passkey enrollment. Returns `(values status enrollment-token options-json)`."
  (let ((t-cap (if (and token-cap (plusp token-cap)) token-cap +identity-token-init-bytes+))
        (o-cap (if (and options-cap (plusp options-cap)) options-cap +identity-passkey-options-init-bytes+)))
    (with-foreign-slices ((c-ptr c-len cookie) (or-ptr or-len (or origin "")))
      (call-with-two-resizable-outs
       (lambda (tp tc tl op oc ol)
         (%identity-passkey-begin-enrollment runtime c-ptr c-len or-ptr or-len tp tc tl op oc ol))
       :first-string t
       :second-string t
       :initial-cap1 t-cap
       :initial-cap2 o-cap))))

(defun identity-passkey-enroll (runtime enrollment-token registration-json &optional (passkey-name ""))
  "Complete WebAuthn passkey enrollment via `workflows::enroll_passkey`."
  (with-foreign-slices ((t-ptr t-len enrollment-token)
                        (r-ptr r-len registration-json)
                        (n-ptr n-len (or passkey-name "")))
    (%identity-passkey-enroll runtime t-ptr t-len r-ptr r-len n-ptr n-len)))

(defun identity-passkey-remove (runtime cookie credential-id-b64)
  "Remove an owned passkey credential (base64url ID) via `workflows::remove_passkey`."
  (with-foreign-slices ((c-ptr c-len cookie) (id-ptr id-len credential-id-b64))
    (%identity-passkey-remove runtime c-ptr c-len id-ptr id-len)))

(defun identity-external-login-verified (runtime provider signed-assertion
                                         &key (persistent nil) (capacity 0))
  "Complete fail-closed external login with a signed assertion. Returns `(values status set-cookie-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +rfc6265-max-cookie-bytes+)))
    (with-foreign-slices ((p-ptr p-len provider) (a-ptr a-len signed-assertion))
      (call-with-prechecked-mutating-out init-cap #'read-foreign-utf8-string
        (lambda (out-ptr out-cap out-len)
          (%identity-external-login-verified
           runtime p-ptr p-len a-ptr a-len (if persistent 1 0) out-ptr out-cap out-len))))))

(defun identity-external-link (runtime cookie provider signed-assertion)
  "Link a verified external identity onto a recently authenticated account."
  (with-foreign-slices ((c-ptr c-len cookie)
                        (p-ptr p-len provider)
                        (a-ptr a-len signed-assertion))
    (%identity-external-link runtime c-ptr c-len p-ptr p-len a-ptr a-len)))

(defun identity-external-unlink (runtime cookie provider provider-key)
  "Unlink an external identity from a recently authenticated account."
  (with-foreign-slices ((c-ptr c-len cookie)
                        (p-ptr p-len provider)
                        (k-ptr k-len provider-key))
    (%identity-external-unlink runtime c-ptr c-len p-ptr p-len k-ptr k-len)))

(defun identity-set-email (runtime cookie email)
  "Update (or clear when empty) the authenticated user's email via `workflows::set_email`."
  (with-foreign-slices ((c-ptr c-len cookie) (e-ptr e-len (or email "")))
    (%identity-set-email runtime c-ptr c-len e-ptr e-len)))

(defun identity-set-phone-number (runtime cookie phone)
  "Update (or clear when empty) the authenticated user's phone via `workflows::set_phone_number`."
  (with-foreign-slices ((c-ptr c-len cookie) (p-ptr p-len (or phone "")))
    (%identity-set-phone-number runtime c-ptr c-len p-ptr p-len)))

(defun identity-preferences-get (runtime cookie key-uuid &optional (rev-cap 0) (json-cap 0))
  "Read durable consent/preference document. Returns `(values status revision-or-nil json-or-nil)`."
  (let ((r-cap (if (and rev-cap (plusp rev-cap)) rev-cap +rfc4122-uuid-bytes+))
        (j-cap (if (and json-cap (plusp json-cap)) json-cap +identity-json-init-bytes+)))
    (with-foreign-slices ((c-ptr c-len cookie) (k-ptr k-len key-uuid))
      (call-with-two-resizable-outs
       (lambda (rp rc rl jp jc jl)
         (%identity-preferences-get runtime c-ptr c-len k-ptr k-len rp rc rl jp jc jl))
       :first-string t
       :second-string t
       :initial-cap1 r-cap
       :initial-cap2 j-cap))))

(defun identity-preferences-put (runtime cookie key-uuid payload-json
                                 &key (expected-rev "") (expires-at-unix 0) (capacity 0))
  "Write durable consent/preference document. Returns `(values status new-revision-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +rfc4122-uuid-bytes+)))
    (with-foreign-slices ((c-ptr c-len cookie)
                          (k-ptr k-len key-uuid)
                          (e-ptr e-len (or expected-rev ""))
                          (p-ptr p-len payload-json))
      (call-with-prechecked-mutating-out init-cap #'read-foreign-utf8-string
        (lambda (out-ptr out-cap out-len)
          (%identity-preferences-put
           runtime c-ptr c-len k-ptr k-len e-ptr e-len (or expires-at-unix 0)
           p-ptr p-len out-ptr out-cap out-len))))))

(defun identity-account-snapshot (runtime cookie &optional (capacity 0))
  "Read safe non-secret account snapshot metadata & counts plus aggregate revision.
Returns `(values status revision-or-nil summary-json-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +identity-json-init-bytes+)))
    (with-utf8-foreign-slice (c-ptr c-len cookie)
      (cffi:with-foreign-object (out-rev :int64)
        (setf (cffi:mem-ref out-rev :int64) 0)
        (multiple-value-bind (status json)
            (call-with-resizable-out-string init-cap
              (lambda (out-ptr out-cap out-len)
                (%identity-account-snapshot runtime c-ptr c-len out-rev out-ptr out-cap out-len)))
          (if (= status +mandrill-status-ok+)
              (values status (cffi:mem-ref out-rev :int64) json)
              (values status nil nil)))))))

(defun identity-mutate-account-snapshot (runtime cookie
                                         &key (expected-revision -1)
                                              (phone "")
                                              (clear-phone nil)
                                              (lockout-mode +mandrill-lockout-unchanged+)
                                              (reset-access-failed nil))
  "Atomically mutate safe account snapshot fields. Returns `(values status new-revision-or-nil)`."
  (with-foreign-slices ((c-ptr c-len cookie) (p-ptr p-len (or phone "")))
    (with-out-scalar (out-rev :int64)
      (%identity-mutate-account-snapshot
       runtime c-ptr c-len expected-revision p-ptr p-len
       (if clear-phone 1 0) lockout-mode (if reset-access-failed 1 0) out-rev))))

(defun identity-delete-account (runtime cookie)
  "Delete the authenticated account aggregate atomically via `workflows::delete_account`."
  (with-utf8-foreign-slice (c-ptr c-len cookie)
    (%identity-delete-account runtime c-ptr c-len)))

(defun identity-deliver (runtime cookie kind payload-json
                         &key (request-id "") (ttl-secs 0) (id-cap 0) (rev-cap 0))
  "Accept a durable delivery request via `workflows::deliver`. Returns `(values status id rev)`."
  (let ((ic (if (and id-cap (plusp id-cap)) id-cap +rfc4122-uuid-bytes+))
        (rc (if (and rev-cap (plusp rev-cap)) rev-cap +rfc4122-uuid-bytes+)))
    (with-foreign-slices ((c-ptr c-len cookie)
                          (r-ptr r-len (or request-id ""))
                          (k-ptr k-len kind)
                          (p-ptr p-len (or payload-json "")))
      (call-with-two-resizable-outs
       (lambda (ip icap il rp rcap rl)
         (%identity-deliver runtime c-ptr c-len r-ptr r-len (or ttl-secs 0)
                            k-ptr k-len p-ptr p-len ip icap il rp rcap rl))
       :first-string t
       :second-string t
       :initial-cap1 ic
       :initial-cap2 rc))))

(defun identity-notify (runtime cookie kind payload-json
                        &key (request-id "") (ttl-secs 0) (id-cap 0) (rev-cap 0))
  "Accept a durable notification request via `workflows::notify`. Returns `(values status id rev)`."
  (let ((ic (if (and id-cap (plusp id-cap)) id-cap +rfc4122-uuid-bytes+))
        (rc (if (and rev-cap (plusp rev-cap)) rev-cap +rfc4122-uuid-bytes+)))
    (with-foreign-slices ((c-ptr c-len cookie)
                          (r-ptr r-len (or request-id ""))
                          (k-ptr k-len kind)
                          (p-ptr p-len (or payload-json "")))
      (call-with-two-resizable-outs
       (lambda (ip icap il rp rcap rl)
         (%identity-notify runtime c-ptr c-len r-ptr r-len (or ttl-secs 0)
                           k-ptr k-len p-ptr p-len ip icap il rp rcap rl))
       :first-string t
       :second-string t
       :initial-cap1 ic
       :initial-cap2 rc))))

(defun identity-request-personal-data-job (runtime cookie payload-json
                                           &key (job-id "") (ttl-secs 0) (id-cap 0) (rev-cap 0))
  "Persist a durable GDPR personal-data job request via `workflows::request_personal_data_job`.
Returns `(values status id rev)`."
  (let ((ic (if (and id-cap (plusp id-cap)) id-cap +rfc4122-uuid-bytes+))
        (rc (if (and rev-cap (plusp rev-cap)) rev-cap +rfc4122-uuid-bytes+)))
    (with-foreign-slices ((c-ptr c-len cookie)
                          (j-ptr j-len (or job-id ""))
                          (p-ptr p-len (or payload-json "")))
      (call-with-two-resizable-outs
       (lambda (ip icap il rp rcap rl)
         (%identity-request-personal-data-job
          runtime c-ptr c-len j-ptr j-len (or ttl-secs 0)
          p-ptr p-len ip icap il rp rcap rl))
       :first-string t
       :second-string t
       :initial-cap1 ic
       :initial-cap2 rc))))

(defun identity-browser-issue-antiforgery (runtime origin cookie
                                           &key (token-cap 0) (cookie-cap 0))
  "Issue server-backed browser antiforgery context & token.
Returns `(values status token-or-nil set-cookie-or-nil)`."
  (let ((tc (if (and token-cap (plusp token-cap)) token-cap +identity-token-init-bytes+))
        (cc (if (and cookie-cap (plusp cookie-cap)) cookie-cap +rfc6265-max-cookie-bytes+)))
    (with-foreign-slices ((o-ptr o-len origin) (c-ptr c-len (or cookie "")))
      (call-with-two-resizable-outs
       (lambda (tp tcap tl cp ccap cl)
         (%identity-browser-issue-antiforgery runtime o-ptr o-len c-ptr c-len tp tcap tl cp ccap cl))
       :first-string t
       :second-string t
       :initial-cap1 tc
       :initial-cap2 cc))))

(defun identity-browser-retain-pending (runtime pending-token origin cookie csrf-token)
  "Seal a pending login grant into the server-backed browser context."
  (with-foreign-slices ((p-ptr p-len pending-token)
                        (o-ptr o-len origin)
                        (c-ptr c-len cookie)
                        (x-ptr x-len csrf-token))
    (%identity-browser-retain-pending
     runtime p-ptr p-len o-ptr o-len c-ptr c-len x-ptr x-len)))

(defun identity-browser-resume-pending (runtime origin cookie csrf-token &optional (capacity 0))
  "Consume a pending login grant from the server-backed browser context.
Returns `(values status pending-token-or-nil)`."
  (let ((init-cap (if (and capacity (plusp capacity)) capacity +identity-token-init-bytes+)))
    (with-foreign-slices ((o-ptr o-len origin)
                          (c-ptr c-len cookie)
                          (x-ptr x-len csrf-token))
      (call-with-prechecked-mutating-out init-cap #'read-foreign-utf8-string
        (lambda (out-ptr out-cap out-len)
          (%identity-browser-resume-pending
           runtime o-ptr o-len c-ptr c-len x-ptr x-len out-ptr out-cap out-len))))))

(defun identity-stage-check (runtime stage-kind
                             &key (method "GET") (uri "/") (origin "") (cookie "")
                                  (authorization "") (csrf "") (required-policy "")
                                  (max-header-bytes 0))
  "Evaluate an `effect_server_identity` HTTP pipeline stage (`+mandrill-identity-stage-*+`).
Returns `(values status passed-p)`."
  (with-foreign-slices ((m-ptr m-len (or method "GET"))
                        (u-ptr u-len (or uri "/"))
                        (o-ptr o-len (or origin ""))
                        (c-ptr c-len (or cookie ""))
                        (a-ptr a-len (or authorization ""))
                        (x-ptr x-len (or csrf ""))
                        (p-ptr p-len (or required-policy "")))
    (multiple-value-bind (status passed-u32)
        (with-out-scalar (out-passed :uint32)
          (%identity-stage-check
           runtime stage-kind m-ptr m-len u-ptr u-len o-ptr o-len c-ptr c-len
           a-ptr a-len x-ptr x-len p-ptr p-len (or max-header-bytes 0) out-passed))
      (if (= status +mandrill-status-ok+)
          (values status (not (zerop passed-u32)))
          (values status nil)))))
