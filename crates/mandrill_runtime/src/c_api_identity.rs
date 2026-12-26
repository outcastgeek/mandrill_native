//! Thin C-ABI exports for `crates/effect_server_identity` + `identity_rs` matching
//! `cl/mandrill_ffi/identity.lisp` 1-for-1 (all 31 symbols).

use crate::abi::{
    MandrillIdentityAuthCtx, MandrillIdentityConfig, MandrillRuntime, MandrillStatus,
    MandrillSubsystem,
};
use crate::ffi::{
    read_bytes, read_utf8, require_writable_out_buf, run_ffi_rt, write_out_bytes, write_out_scalar,
    write_out_str, write_two_out_bytes,
};
use crate::identity::{IdentityPolicyConfig, LiveAuthzRequest};

/// Initialize `effect_server_identity` over an open `effect_sql` pool and 32+ byte encryption key.
///
/// # Safety
/// `runtime` and `cookie_key_ptr..cookie_key_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_init(
    runtime: *mut MandrillRuntime,
    sql_pool_id: u64,
    cookie_key_ptr: *const u8,
    cookie_key_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let key = read_bytes(cookie_key_ptr, cookie_key_len)
                .map_err(|st| (st, "invalid cookie key"))?;
            rt.identity.init(rt, sql_pool_id, key)
        })
    }
}

/// Initialize `effect_server_identity` with explicit per-application cookie & policy configuration.
///
/// # Safety
/// `runtime`, `cookie_key_ptr..cookie_key_len`, and `config` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_init_with_config(
    runtime: *mut MandrillRuntime,
    sql_pool_id: u64,
    cookie_key_ptr: *const u8,
    cookie_key_len: usize,
    config: *const MandrillIdentityConfig,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            if config.is_null() {
                return Err((MandrillStatus::InvalidArg, "null identity config pointer"));
            }
            let key = read_bytes(cookie_key_ptr, cookie_key_len)
                .map_err(|st| (st, "invalid cookie key"))?;
            let policy = IdentityPolicyConfig::from_c_config(&*config)?;
            rt.identity.init_with_config(rt, sql_pool_id, key, policy)
        })
    }
}

/// Register an unprivileged user synchronously via framed `identity! { register(...) }`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_signup(
    runtime: *mut MandrillRuntime,
    email_ptr: *const u8,
    email_len: usize,
    password_ptr: *const u8,
    password_len: usize,
    out_user_id_ptr: *mut u8,
    out_user_id_cap: usize,
    out_user_id_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            require_writable_out_buf(out_user_id_ptr, out_user_id_cap, out_user_id_len)
                .map_err(|st| (st, "signup requires non-null output buffer with cap > 0"))?;
            let email = read_utf8(email_ptr, email_len).map_err(|st| (st, "invalid email"))?;
            let pw = read_utf8(password_ptr, password_len).map_err(|st| (st, "invalid password"))?;
            let eff = rt.identity.make_signup_effect(email, pw)?;
            let outcome = rt.identity.run_sync(&eff, "identity signup failed")?;
            write_out_bytes(&outcome.user_id, out_user_id_ptr, out_user_id_cap, out_user_id_len)
                .map_err(|st| (st, "signup user_id output underbudget"))
        })
    }
}

/// Authenticate credentials synchronously and emit an encrypted `Set-Cookie`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_login(
    runtime: *mut MandrillRuntime,
    email_ptr: *const u8,
    email_len: usize,
    password_ptr: *const u8,
    password_len: usize,
    out_cookie_ptr: *mut u8,
    out_cookie_cap: usize,
    out_cookie_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            require_writable_out_buf(out_cookie_ptr, out_cookie_cap, out_cookie_len)
                .map_err(|st| (st, "login requires non-null output buffer with cap > 0"))?;
            let email = read_utf8(email_ptr, email_len).map_err(|st| (st, "invalid email"))?;
            let pw = read_utf8(password_ptr, password_len).map_err(|st| (st, "invalid password"))?;
            let eff = rt.identity.make_login_effect(email, pw, false)?;
            let (set_cookie, _) = rt.identity.run_sync(&eff, "identity login failed")?;
            write_out_str(&set_cookie, out_cookie_ptr, out_cookie_cap, out_cookie_len)
                .map_err(|st| (st, "login Set-Cookie output underbudget"))
        })
    }
}

/// Revoke an active session and emit a clearing `Set-Cookie`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_logout(
    runtime: *mut MandrillRuntime,
    cookie_ptr: *const u8,
    cookie_len: usize,
    out_cookie_ptr: *mut u8,
    out_cookie_cap: usize,
    out_cookie_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            require_writable_out_buf(out_cookie_ptr, out_cookie_cap, out_cookie_len)
                .map_err(|st| (st, "logout requires non-null output buffer with cap > 0"))?;
            let cookie = read_utf8(cookie_ptr, cookie_len).map_err(|st| (st, "invalid cookie"))?;
            let clear = rt.identity.logout(cookie)?;
            write_out_str(&clear, out_cookie_ptr, out_cookie_cap, out_cookie_len)
                .map_err(|st| (st, "logout Set-Cookie output underbudget"))
        })
    }
}

/// Authenticate an encrypted session cookie synchronously and populate `*out_ctx`.
///
/// # Safety
/// `runtime`, `cookie_ptr`, and `out_ctx` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_authenticate_cookie(
    runtime: *mut MandrillRuntime,
    cookie_ptr: *const u8,
    cookie_len: usize,
    out_ctx: *mut MandrillIdentityAuthCtx,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let cookie = read_utf8(cookie_ptr, cookie_len).map_err(|st| (st, "invalid cookie"))?;
            let eff = rt.identity.make_authenticate_effect(cookie, "", "")?;
            let outcome = rt
                .identity
                .run_sync(&eff, "identity authenticate_cookie failed")?;
            let ctx = rt.identity.store_sync_auth_ctx(outcome);
            write_out_scalar(out_ctx, ctx).map_err(|st| (st, "null out_ctx"))
        })
    }
}

/// Grant a role permission claim and assign the role to `user_id`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_grant_role_claim(
    runtime: *mut MandrillRuntime,
    user_id_ptr: *const u8,
    user_id_len: usize,
    role_ptr: *const u8,
    role_len: usize,
    permission_ptr: *const u8,
    permission_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let uid = read_utf8(user_id_ptr, user_id_len).map_err(|st| (st, "invalid user_id"))?;
            let role = read_utf8(role_ptr, role_len).map_err(|st| (st, "invalid role"))?;
            let perm =
                read_utf8(permission_ptr, permission_len).map_err(|st| (st, "invalid perm"))?;
            rt.identity.grant_role_claim(uid, role, perm)
        })
    }
}

/// Revoke a role permission claim (or role membership when permission is empty).
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_revoke_role_claim(
    runtime: *mut MandrillRuntime,
    user_id_ptr: *const u8,
    user_id_len: usize,
    role_ptr: *const u8,
    role_len: usize,
    permission_ptr: *const u8,
    permission_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let uid = read_utf8(user_id_ptr, user_id_len).map_err(|st| (st, "invalid user_id"))?;
            let role = read_utf8(role_ptr, role_len).map_err(|st| (st, "invalid role"))?;
            let perm =
                read_utf8(permission_ptr, permission_len).map_err(|st| (st, "invalid perm"))?;
            rt.identity.revoke_role_claim(uid, role, perm)
        })
    }
}

/// Evaluate live DB `RoleClaimAuthorizationPolicy` + TOCTOU `policy_revision` check.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_check_permission(
    runtime: *mut MandrillRuntime,
    cookie_ptr: *const u8,
    cookie_len: usize,
    permission_ptr: *const u8,
    permission_len: usize,
    expected_min_revision: u64,
    out_live_revision: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let cookie = read_utf8(cookie_ptr, cookie_len).map_err(|st| (st, "invalid cookie"))?;
            let perm =
                read_utf8(permission_ptr, permission_len).map_err(|st| (st, "invalid perm"))?;
            match rt
                .identity
                .check_permission_cookie(cookie, perm, expected_min_revision)
            {
                Ok(live_rev) => {
                    if !out_live_revision.is_null() {
                        out_live_revision.write(live_rev);
                    }
                    Ok(())
                }
                Err((st, live_rev, msg)) => {
                    if !out_live_revision.is_null() {
                        out_live_revision.write(live_rev);
                    }
                    Err((st, msg))
                }
            }
        })
    }
}

/// Mint a method+URI+session-bound `ProtectedRequestGrant` CSRF proof.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_mint_csrf(
    runtime: *mut MandrillRuntime,
    cookie_ptr: *const u8,
    cookie_len: usize,
    method_ptr: *const u8,
    method_len: usize,
    uri_ptr: *const u8,
    uri_len: usize,
    out_token_ptr: *mut u8,
    out_token_cap: usize,
    out_token_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let cookie = read_utf8(cookie_ptr, cookie_len).map_err(|st| (st, "invalid cookie"))?;
            let method = read_utf8(method_ptr, method_len).map_err(|st| (st, "invalid method"))?;
            let uri = read_utf8(uri_ptr, uri_len).map_err(|st| (st, "invalid uri"))?;
            let tok = rt.identity.mint_csrf(cookie, method, uri)?;
            write_out_str(&tok, out_token_ptr, out_token_cap, out_token_len)
                .map_err(|st| (st, "CSRF token output underbudget"))
        })
    }
}

/// Verify a method+URI+session-bound `ProtectedRequestGrant` CSRF proof.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_verify_csrf(
    runtime: *mut MandrillRuntime,
    cookie_ptr: *const u8,
    cookie_len: usize,
    method_ptr: *const u8,
    method_len: usize,
    uri_ptr: *const u8,
    uri_len: usize,
    token_ptr: *const u8,
    token_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let cookie = read_utf8(cookie_ptr, cookie_len).map_err(|st| (st, "invalid cookie"))?;
            let method = read_utf8(method_ptr, method_len).map_err(|st| (st, "invalid method"))?;
            let uri = read_utf8(uri_ptr, uri_len).map_err(|st| (st, "invalid uri"))?;
            let tok = read_utf8(token_ptr, token_len).map_err(|st| (st, "invalid token"))?;
            rt.identity.verify_csrf(cookie, method, uri, tok)
        })
    }
}

/// Push a flash message onto the encrypted session cookie.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_session_flash_push(
    runtime: *mut MandrillRuntime,
    cookie_ptr: *const u8,
    cookie_len: usize,
    msg_ptr: *const u8,
    msg_len: usize,
    out_cookie_ptr: *mut u8,
    out_cookie_cap: usize,
    out_cookie_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            require_writable_out_buf(out_cookie_ptr, out_cookie_cap, out_cookie_len)
                .map_err(|st| (st, "flash_push requires non-null output buffer with cap > 0"))?;
            let cookie = read_utf8(cookie_ptr, cookie_len).map_err(|st| (st, "invalid cookie"))?;
            let msg = read_utf8(msg_ptr, msg_len).map_err(|st| (st, "invalid flash message"))?;
            let updated = rt.identity.session_flash_push(cookie, msg)?;
            write_out_str(&updated, out_cookie_ptr, out_cookie_cap, out_cookie_len)
                .map_err(|st| (st, "flash push cookie output underbudget"))
        })
    }
}

/// Pop the oldest FIFO flash message from the encrypted session cookie.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_session_flash_pop(
    runtime: *mut MandrillRuntime,
    cookie_ptr: *const u8,
    cookie_len: usize,
    out_msg_ptr: *mut u8,
    out_msg_cap: usize,
    out_msg_len: *mut usize,
    out_cookie_ptr: *mut u8,
    out_cookie_cap: usize,
    out_cookie_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            require_writable_out_buf(out_msg_ptr, out_msg_cap, out_msg_len)
                .map_err(|st| (st, "flash_pop requires non-null msg buffer with cap > 0"))?;
            require_writable_out_buf(out_cookie_ptr, out_cookie_cap, out_cookie_len)
                .map_err(|st| (st, "flash_pop requires non-null cookie buffer with cap > 0"))?;
            let cookie = read_utf8(cookie_ptr, cookie_len).map_err(|st| (st, "invalid cookie"))?;
            let (msg, updated) = rt.identity.session_flash_pop(cookie)?;
            write_two_out_bytes(
                msg.as_bytes(),
                out_msg_ptr,
                out_msg_cap,
                out_msg_len,
                updated.as_bytes(),
                out_cookie_ptr,
                out_cookie_cap,
                out_cookie_len,
            )
            .map_err(|st| (st, "flash pop output underbudget"))
        })
    }
}

/// Peek the oldest FIFO flash message without modifying the session cookie.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_session_flash_peek(
    runtime: *mut MandrillRuntime,
    cookie_ptr: *const u8,
    cookie_len: usize,
    out_msg_ptr: *mut u8,
    out_msg_cap: usize,
    out_msg_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let cookie = read_utf8(cookie_ptr, cookie_len).map_err(|st| (st, "invalid cookie"))?;
            let msg = rt.identity.session_flash_peek(cookie)?;
            write_out_str(&msg, out_msg_ptr, out_msg_cap, out_msg_len)
                .map_err(|st| (st, "flash peek output underbudget"))
        })
    }
}

/// Create a role via `identity_rs::RoleLifecycleManager::create`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_create_role(
    runtime: *mut MandrillRuntime,
    role_ptr: *const u8,
    role_len: usize,
    out_role_id_ptr: *mut u8,
    out_role_id_cap: usize,
    out_role_id_len: *mut usize,
    out_stamp_ptr: *mut u8,
    out_stamp_cap: usize,
    out_stamp_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            require_writable_out_buf(out_role_id_ptr, out_role_id_cap, out_role_id_len)
                .map_err(|st| (st, "create_role requires non-null role_id buffer with cap > 0"))?;
            require_writable_out_buf(out_stamp_ptr, out_stamp_cap, out_stamp_len)
                .map_err(|st| (st, "create_role requires non-null stamp buffer with cap > 0"))?;
            let role = read_utf8(role_ptr, role_len).map_err(|st| (st, "invalid role name"))?;
            let (rid, stamp) = rt.identity.create_role(role)?;
            write_two_out_bytes(
                rid.as_bytes(),
                out_role_id_ptr,
                out_role_id_cap,
                out_role_id_len,
                stamp.as_bytes(),
                out_stamp_ptr,
                out_stamp_cap,
                out_stamp_len,
            )
            .map_err(|st| (st, "create_role output underbudget"))
        })
    }
}

/// Add a claim to an existing role with `ConcurrencyStamp` optimistic locking.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_add_role_claim(
    runtime: *mut MandrillRuntime,
    role_id_ptr: *const u8,
    role_id_len: usize,
    expected_stamp_ptr: *const u8,
    expected_stamp_len: usize,
    claim_type_ptr: *const u8,
    claim_type_len: usize,
    claim_value_ptr: *const u8,
    claim_value_len: usize,
    out_stamp_ptr: *mut u8,
    out_stamp_cap: usize,
    out_stamp_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            require_writable_out_buf(out_stamp_ptr, out_stamp_cap, out_stamp_len)
                .map_err(|st| (st, "add_role_claim requires non-null stamp buffer with cap > 0"))?;
            let rid = read_utf8(role_id_ptr, role_id_len).map_err(|st| (st, "invalid role_id"))?;
            let stamp = read_utf8(expected_stamp_ptr, expected_stamp_len)
                .map_err(|st| (st, "invalid stamp"))?;
            let ct =
                read_utf8(claim_type_ptr, claim_type_len).map_err(|st| (st, "invalid claim_type"))?;
            let cv = read_utf8(claim_value_ptr, claim_value_len)
                .map_err(|st| (st, "invalid claim_value"))?;
            let next_stamp = rt.identity.mutate_role_claim(rid, stamp, ct, cv, true)?;
            write_out_str(&next_stamp, out_stamp_ptr, out_stamp_cap, out_stamp_len)
                .map_err(|st| (st, "add_role_claim stamp output underbudget"))
        })
    }
}

/// Submit non-blocking user signup onto `EventRing`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_signup_async(
    runtime: *mut MandrillRuntime,
    email_ptr: *const u8,
    email_len: usize,
    password_ptr: *const u8,
    password_len: usize,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let email = read_utf8(email_ptr, email_len).map_err(|st| (st, "invalid email"))?;
            let pw = read_utf8(password_ptr, password_len).map_err(|st| (st, "invalid password"))?;
            let eff = rt.identity.make_signup_effect(email, pw)?;
            rt.identity.spawn_identity_effect(op_id, eff, |state, out| {
                (MandrillStatus::Ok, state.insert_outcome(out))
            })
        })
    }
}

/// Submit non-blocking credential login onto `EventRing`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_login_async(
    runtime: *mut MandrillRuntime,
    email_ptr: *const u8,
    email_len: usize,
    password_ptr: *const u8,
    password_len: usize,
    persistent: u32,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let email = read_utf8(email_ptr, email_len).map_err(|st| (st, "invalid email"))?;
            let pw = read_utf8(password_ptr, password_len).map_err(|st| (st, "invalid password"))?;
            let eff = rt.identity.make_login_effect(email, pw, persistent != 0)?;
            rt.identity
                .spawn_identity_effect(op_id, eff, |state, (_cookie, out)| {
                    (MandrillStatus::Ok, state.insert_outcome(out))
                })
        })
    }
}

/// Submit non-blocking session cookie authentication onto `EventRing`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_authenticate_async(
    runtime: *mut MandrillRuntime,
    cookie_ptr: *const u8,
    cookie_len: usize,
    method_ptr: *const u8,
    method_len: usize,
    uri_ptr: *const u8,
    uri_len: usize,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let cookie = read_utf8(cookie_ptr, cookie_len).map_err(|st| (st, "invalid cookie"))?;
            let method = read_utf8(method_ptr, method_len).map_err(|st| (st, "invalid method"))?;
            let uri = read_utf8(uri_ptr, uri_len).map_err(|st| (st, "invalid uri"))?;
            let eff = rt.identity.make_authenticate_effect(cookie, method, uri)?;
            rt.identity.spawn_identity_effect(op_id, eff, |state, out| {
                (MandrillStatus::Ok, state.insert_outcome(out))
            })
        })
    }
}

/// Submit non-blocking live DB TOCTOU + RBAC + CSRF authorization onto `EventRing`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_authorize_live_async(
    runtime: *mut MandrillRuntime,
    user_id_ptr: *const u8,
    user_id_len: usize,
    expected_revision: u64,
    perm_ptr: *const u8,
    perm_len: usize,
    role_ptr: *const u8,
    role_len: usize,
    require_recent_auth: u32,
    method_ptr: *const u8,
    method_len: usize,
    uri_ptr: *const u8,
    uri_len: usize,
    session_id_ptr: *const u8,
    session_id_len: usize,
    csrf_ptr: *const u8,
    csrf_len: usize,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let req = LiveAuthzRequest {
                user_id: read_utf8(user_id_ptr, user_id_len)
                    .map_err(|st| (st, "invalid user_id"))?
                    .to_owned(),
                expected_revision,
                permission: read_utf8(perm_ptr, perm_len)
                    .map_err(|st| (st, "invalid permission"))?
                    .to_owned(),
                role: read_utf8(role_ptr, role_len)
                    .map_err(|st| (st, "invalid role"))?
                    .to_owned(),
                require_recent_auth: require_recent_auth != 0,
                method: read_utf8(method_ptr, method_len)
                    .map_err(|st| (st, "invalid method"))?
                    .to_owned(),
                uri: read_utf8(uri_ptr, uri_len)
                    .map_err(|st| (st, "invalid uri"))?
                    .to_owned(),
                session_id: read_utf8(session_id_ptr, session_id_len)
                    .map_err(|st| (st, "invalid session_id"))?
                    .to_owned(),
                csrf_token: read_utf8(csrf_ptr, csrf_len)
                    .map_err(|st| (st, "invalid csrf_token"))?
                    .to_owned(),
            };
            let eff = rt.identity.make_authorize_live_effect(req)?;
            rt.identity
                .spawn_identity_effect(op_id, eff, |_, (st, live_rev)| (st, live_rev))
        })
    }
}

/// Borrow `MandrillIdentityAuthCtx` from a retained async `outcome_id`.
///
/// # Safety
/// `runtime` and `out_ctx` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_auth_outcome_ctx(
    runtime: *mut MandrillRuntime,
    outcome_id: u64,
    out_ctx: *mut MandrillIdentityAuthCtx,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let outcome = rt.identity.get_outcome(outcome_id)?;
            write_out_scalar(out_ctx, outcome.as_abi_ctx()).map_err(|st| (st, "null out_ctx"))
        })
    }
}

/// Copy `(username, newline-joined roles, newline-joined perms)` for a retained `outcome_id`.
///
/// # Safety
/// All output pointers and capacities must be valid.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_auth_outcome_details(
    runtime: *mut MandrillRuntime,
    outcome_id: u64,
    out_username_ptr: *mut u8,
    out_username_cap: usize,
    out_username_len: *mut usize,
    out_roles_ptr: *mut u8,
    out_roles_cap: usize,
    out_roles_len: *mut usize,
    out_perms_ptr: *mut u8,
    out_perms_cap: usize,
    out_perms_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let out = rt.identity.get_outcome(outcome_id)?;
            if out_username_len.is_null() || out_roles_len.is_null() || out_perms_len.is_null() {
                return Err((MandrillStatus::InvalidArg, "null out_*_len pointer"));
            }
            let u = out.username.as_bytes();
            let r = out.roles_nl.as_bytes();
            let p = out.perms_nl.as_bytes();
            out_username_len.write(u.len());
            out_roles_len.write(r.len());
            out_perms_len.write(p.len());
            if out_username_cap < u.len() || out_roles_cap < r.len() || out_perms_cap < p.len() {
                return Err((MandrillStatus::MemoryUnderbudget, "outcome details underbudget"));
            }
            write_out_bytes(u, out_username_ptr, out_username_cap, out_username_len)
                .map_err(|st| (st, "username write failed"))?;
            write_out_bytes(r, out_roles_ptr, out_roles_cap, out_roles_len)
                .map_err(|st| (st, "roles write failed"))?;
            write_out_bytes(p, out_perms_ptr, out_perms_cap, out_perms_len)
                .map_err(|st| (st, "perms write failed"))
        })
    }
}

/// Release a retained async `outcome_id`.
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_auth_outcome_release(
    runtime: *mut MandrillRuntime,
    outcome_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            rt.identity.release_outcome(outcome_id)
        })
    }
}

/// List all `identity_rs` roles in packed binary format (`[count:u32](id, name, stamp)...`).
///
/// # Safety
/// `runtime` and output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_list_roles(
    runtime: *mut MandrillRuntime,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let packed = rt.identity.list_roles_packed()?;
            write_out_bytes(&packed, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "list_roles output underbudget"))
        })
    }
}

/// List all `identity_rs` users in packed binary format (`[count:u32](id, uname, locked, stamp)...`).
///
/// # Safety
/// `runtime` and output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_list_users(
    runtime: *mut MandrillRuntime,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let packed = rt.identity.list_users_packed()?;
            write_out_bytes(&packed, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "list_users output underbudget"))
        })
    }
}

/// Rename an existing role with `ConcurrencyStamp` optimistic locking.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_rename_role(
    runtime: *mut MandrillRuntime,
    role_id_ptr: *const u8,
    role_id_len: usize,
    stamp_ptr: *const u8,
    stamp_len: usize,
    new_name_ptr: *const u8,
    new_name_len: usize,
    out_stamp_ptr: *mut u8,
    out_stamp_cap: usize,
    out_stamp_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            require_writable_out_buf(out_stamp_ptr, out_stamp_cap, out_stamp_len)
                .map_err(|st| (st, "rename_role requires non-null stamp buffer with cap > 0"))?;
            let rid = read_utf8(role_id_ptr, role_id_len).map_err(|st| (st, "invalid role_id"))?;
            let stamp = read_utf8(stamp_ptr, stamp_len).map_err(|st| (st, "invalid stamp"))?;
            let new_name =
                read_utf8(new_name_ptr, new_name_len).map_err(|st| (st, "invalid new_name"))?;
            let next = rt.identity.rename_role(rid, stamp, new_name)?;
            write_out_str(&next, out_stamp_ptr, out_stamp_cap, out_stamp_len)
                .map_err(|st| (st, "rename_role stamp output underbudget"))
        })
    }
}

/// Delete an existing role with `ConcurrencyStamp` optimistic locking.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_delete_role(
    runtime: *mut MandrillRuntime,
    role_id_ptr: *const u8,
    role_id_len: usize,
    stamp_ptr: *const u8,
    stamp_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let rid = read_utf8(role_id_ptr, role_id_len).map_err(|st| (st, "invalid role_id"))?;
            let stamp = read_utf8(stamp_ptr, stamp_len).map_err(|st| (st, "invalid stamp"))?;
            rt.identity.delete_role(rid, stamp)
        })
    }
}

/// Remove a claim from an existing role with `ConcurrencyStamp` optimistic locking.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_remove_role_claim(
    runtime: *mut MandrillRuntime,
    role_id_ptr: *const u8,
    role_id_len: usize,
    stamp_ptr: *const u8,
    stamp_len: usize,
    claim_type_ptr: *const u8,
    claim_type_len: usize,
    claim_val_ptr: *const u8,
    claim_val_len: usize,
    out_stamp_ptr: *mut u8,
    out_stamp_cap: usize,
    out_stamp_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            require_writable_out_buf(out_stamp_ptr, out_stamp_cap, out_stamp_len)
                .map_err(|st| (st, "remove_role_claim requires non-null stamp buffer with cap > 0"))?;
            let rid = read_utf8(role_id_ptr, role_id_len).map_err(|st| (st, "invalid role_id"))?;
            let stamp = read_utf8(stamp_ptr, stamp_len).map_err(|st| (st, "invalid stamp"))?;
            let ct =
                read_utf8(claim_type_ptr, claim_type_len).map_err(|st| (st, "invalid claim_type"))?;
            let cv =
                read_utf8(claim_val_ptr, claim_val_len).map_err(|st| (st, "invalid claim_val"))?;
            let next = rt.identity.mutate_role_claim(rid, stamp, ct, cv, false)?;
            write_out_str(&next, out_stamp_ptr, out_stamp_cap, out_stamp_len)
                .map_err(|st| (st, "remove_role_claim stamp output underbudget"))
        })
    }
}

/// Assign an existing role to `user_id` (`NotFound` if role does not exist).
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_assign_user_role(
    runtime: *mut MandrillRuntime,
    user_id_ptr: *const u8,
    user_id_len: usize,
    role_ptr: *const u8,
    role_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let uid = read_utf8(user_id_ptr, user_id_len).map_err(|st| (st, "invalid user_id"))?;
            let role = read_utf8(role_ptr, role_len).map_err(|st| (st, "invalid role"))?;
            rt.identity.assign_user_role(uid, role)
        })
    }
}

/// Add a direct user claim via `identity_rs::UserClaimManager::add_claim`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_add_user_claim(
    runtime: *mut MandrillRuntime,
    user_id_ptr: *const u8,
    user_id_len: usize,
    claim_type_ptr: *const u8,
    claim_type_len: usize,
    claim_val_ptr: *const u8,
    claim_val_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let uid = read_utf8(user_id_ptr, user_id_len).map_err(|st| (st, "invalid user_id"))?;
            let ct =
                read_utf8(claim_type_ptr, claim_type_len).map_err(|st| (st, "invalid claim_type"))?;
            let cv =
                read_utf8(claim_val_ptr, claim_val_len).map_err(|st| (st, "invalid claim_val"))?;
            rt.identity.mutate_user_claim(uid, ct, cv, true)
        })
    }
}

/// Remove a direct user claim via `identity_rs::UserClaimManager::remove_claim`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_remove_user_claim(
    runtime: *mut MandrillRuntime,
    user_id_ptr: *const u8,
    user_id_len: usize,
    claim_type_ptr: *const u8,
    claim_type_len: usize,
    claim_val_ptr: *const u8,
    claim_val_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let uid = read_utf8(user_id_ptr, user_id_len).map_err(|st| (st, "invalid user_id"))?;
            let ct =
                read_utf8(claim_type_ptr, claim_type_len).map_err(|st| (st, "invalid claim_type"))?;
            let cv =
                read_utf8(claim_val_ptr, claim_val_len).map_err(|st| (st, "invalid claim_val"))?;
            rt.identity.mutate_user_claim(uid, ct, cv, false)
        })
    }
}

/// Verify step-up password via `identity_rs::UserManager::check_password`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_verify_password(
    runtime: *mut MandrillRuntime,
    username_ptr: *const u8,
    username_len: usize,
    password_ptr: *const u8,
    password_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let uname = read_utf8(username_ptr, username_len)
                .map_err(|st| (st, "invalid username"))?;
            let pw = read_utf8(password_ptr, password_len).map_err(|st| (st, "invalid password"))?;
            rt.identity.verify_password(uname, pw)
        })
    }
}
