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
