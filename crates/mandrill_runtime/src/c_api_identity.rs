//! Thin C-ABI exports for `crates/effect_server_identity` + `identity_rs` matching
//! `cl/mandrill_ffi/identity.lisp` (32 existing + 24 Phase R14 exports).

use crate::abi::{
    MandrillIdentityAuthCtx, MandrillIdentityConfig, MandrillIdentityConfigV2,
    MandrillIdentityKeyringStatus, MandrillRuntime, MandrillStatus, MandrillSubsystem,
};
use crate::ffi::{
    OutBuf, read_bytes, read_utf8, require_writable_out_buf, run_ffi_rt, write_out_bytes,
    write_out_scalar, write_out_str, write_two_out_bytes,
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
/// Returns `MandrillStatus::RequiresTwoFactor` (21) with `*out_cookie_len = 0` when 2FA is required.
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
            let (status, outcome) = rt.identity.run_sync(&eff, "identity login failed")?;
            if status == MandrillStatus::RequiresTwoFactor {
                out_cookie_len.write(0);
                let _ = rt.identity.store_sync_auth_ctx(outcome);
                return Err((
                    MandrillStatus::RequiresTwoFactor,
                    "login requires two-factor authentication",
                ));
            }
            let set_cookie = outcome
                .set_cookie
                .as_deref()
                .ok_or((MandrillStatus::Unauthorized, "login produced no session cookie"))?;
            write_out_str(set_cookie, out_cookie_ptr, out_cookie_cap, out_cookie_len)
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
                &OutBuf {
                    src: msg.as_bytes(),
                    ptr: out_msg_ptr,
                    cap: out_msg_cap,
                    len: out_msg_len,
                },
                &OutBuf {
                    src: updated.as_bytes(),
                    ptr: out_cookie_ptr,
                    cap: out_cookie_cap,
                    len: out_cookie_len,
                },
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
                &OutBuf {
                    src: rid.as_bytes(),
                    ptr: out_role_id_ptr,
                    cap: out_role_id_cap,
                    len: out_role_id_len,
                },
                &OutBuf {
                    src: stamp.as_bytes(),
                    ptr: out_stamp_ptr,
                    cap: out_stamp_cap,
                    len: out_stamp_len,
                },
            )
            .map_err(|st| (st, "create_role output underbudget"))
        })
    }
}

/// Add a claim to an existing role with `ConcurrencyStamp` optimistic locking.
///
/// # Safety
/// All pointers and slice lengths must be valid.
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
/// Retains `Set-Cookie` on completion and `pending_2fa_token` with status `RequiresTwoFactor (21)` on 2FA.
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
                .spawn_identity_effect(op_id, eff, |state, (status, out)| {
                    (status, state.insert_outcome(out))
                })
        })
    }
}

/// Submit non-blocking session cookie authentication onto `EventRing`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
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

// ---------------------------------------------------------------------------
// Phase R14: Full `crates/effect_server_identity` C-ABI Exports
// ---------------------------------------------------------------------------

/// Initialize `effect_server_identity` with full V2 password, lockout, sign-in, claims,
/// durable sessions, keyring, and regional prepared backing configuration.
///
/// # Safety
/// `runtime`, `cookie_key_ptr..cookie_key_len`, and `config` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_init_with_config_v2(
    runtime: *mut MandrillRuntime,
    sql_pool_id: u64,
    cookie_key_ptr: *const u8,
    cookie_key_len: usize,
    config: *const MandrillIdentityConfigV2,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            if config.is_null() {
                return Err((MandrillStatus::InvalidArg, "null identity config_v2 pointer"));
            }
            let key = read_bytes(cookie_key_ptr, cookie_key_len)
                .map_err(|st| (st, "invalid cookie key"))?;
            let policy = IdentityPolicyConfig::from_c_config_v2(&*config)?;
            rt.identity.init_with_config(rt, sql_pool_id, key, policy)
        })
    }
}

/// Copy the `Set-Cookie` header retained on an async `outcome_id` (or `0` for last sync outcome).
///
/// # Safety
/// All pointers and buffer bounds must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_auth_outcome_cookie(
    runtime: *mut MandrillRuntime,
    outcome_id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let outcome = rt.identity.get_outcome(outcome_id)?;
            let cookie = outcome
                .set_cookie
                .as_deref()
                .ok_or((MandrillStatus::NotFound, "outcome carries no Set-Cookie"))?;
            write_out_str(cookie, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "outcome cookie output underbudget"))
        })
    }
}

/// Inspect whether `outcome_id` (or `0` for last sync outcome) requires 2FA and copy its pending token.
///
/// # Safety
/// All pointers and buffer bounds must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_auth_outcome_pending_2fa(
    runtime: *mut MandrillRuntime,
    outcome_id: u64,
    out_is_pending: *mut u32,
    out_token_ptr: *mut u8,
    out_token_cap: usize,
    out_token_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            if out_is_pending.is_null() || out_token_len.is_null() {
                return Err((MandrillStatus::InvalidArg, "null pending_2fa out pointer"));
            }
            let outcome = rt.identity.get_outcome(outcome_id)?;
            let Some(tok) = outcome.pending_2fa_token.as_deref() else {
                out_is_pending.write(0);
                out_token_len.write(0);
                return Ok(());
            };
            out_is_pending.write(1);
            write_out_str(tok, out_token_ptr, out_token_cap, out_token_len)
                .map_err(|st| (st, "pending 2FA token output underbudget"))
        })
    }
}

/// Rotate the durable `KeyRepository` / `DataProtectionKeyRing`, demoting previous active keys
/// to `DecryptOnly` and activating a freshly generated CSPRNG key.
///
/// # Safety
/// All pointers and buffer bounds must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_keyring_rotate(
    runtime: *mut MandrillRuntime,
    out_active_key_id_ptr: *mut u8,
    out_active_key_id_cap: usize,
    out_active_key_id_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            require_writable_out_buf(
                out_active_key_id_ptr,
                out_active_key_id_cap,
                out_active_key_id_len,
            )
            .map_err(|st| (st, "keyring_rotate requires non-null output buffer with cap > 0"))?;
            let active_id = rt.identity.keyring_rotate()?;
            write_out_str(
                &active_id,
                out_active_key_id_ptr,
                out_active_key_id_cap,
                out_active_key_id_len,
            )
            .map_err(|st| (st, "keyring_rotate active_key_id output underbudget"))
        })
    }
}

/// Revoke a keyring key by UUID (terminal `Revoked` state persisted in durable SQL).
///
/// # Safety
/// `runtime` and `key_id_ptr..key_id_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_keyring_revoke(
    runtime: *mut MandrillRuntime,
    key_id_ptr: *const u8,
    key_id_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let key_id = read_utf8(key_id_ptr, key_id_len).map_err(|st| (st, "invalid key_id"))?;
            rt.identity.keyring_revoke(key_id)
        })
    }
}

/// Inspect durable keyring status (`active_key_id`, `active_count`, `decrypt_only_count`,
/// `revoked_count`, `total_rotations`).
///
/// # Safety
/// `runtime` and `out_status` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_keyring_status(
    runtime: *mut MandrillRuntime,
    out_status: *mut MandrillIdentityKeyringStatus,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let status = rt.identity.keyring_status()?;
            write_out_scalar(out_status, status).map_err(|st| (st, "null out_status pointer"))
        })
    }
}

/// Encrypt `plaintext` strictly under the newest `Active` key in the durable keyring.
///
/// # Safety
/// All pointers and buffer bounds must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_keyring_protect(
    runtime: *mut MandrillRuntime,
    plaintext_ptr: *const u8,
    plaintext_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let plain =
                read_bytes(plaintext_ptr, plaintext_len).map_err(|st| (st, "invalid plaintext"))?;
            let cipher = rt.identity.keyring_protect(plain)?;
            write_out_str(&cipher, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "keyring_protect output underbudget"))
        })
    }
}

/// Decrypt `ciphertext` under any `Active` or `DecryptOnly` key; rejects `Revoked` keys.
///
/// # Safety
/// All pointers and buffer bounds must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_keyring_unprotect(
    runtime: *mut MandrillRuntime,
    ciphertext_ptr: *const u8,
    ciphertext_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let cipher = read_utf8(ciphertext_ptr, ciphertext_len)
                .map_err(|st| (st, "invalid ciphertext"))?;
            let plain = rt.identity.keyring_unprotect(cipher)?;
            write_out_bytes(&plain, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "keyring_unprotect output underbudget"))
        })
    }
}

/// Change password for the authenticated session, enforcing `PasswordOptions` and rotating
/// `security_stamp` so prior sessions become `MandrillStatus::StaleGrant (23)`.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_change_password(
    runtime: *mut MandrillRuntime,
    cookie_ptr: *const u8,
    cookie_len: usize,
    old_pw_ptr: *const u8,
    old_pw_len: usize,
    new_pw_ptr: *const u8,
    new_pw_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let cookie = read_utf8(cookie_ptr, cookie_len).map_err(|st| (st, "invalid cookie"))?;
            let old_pw = read_utf8(old_pw_ptr, old_pw_len).map_err(|st| (st, "invalid old_pw"))?;
            let new_pw = read_utf8(new_pw_ptr, new_pw_len).map_err(|st| (st, "invalid new_pw"))?;
            rt.identity.change_password(cookie, old_pw, new_pw)
        })
    }
}

/// Generate a purpose-bound email confirmation token for `user_id`.
///
/// # Safety
/// All pointers and buffer bounds must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_generate_email_token(
    runtime: *mut MandrillRuntime,
    user_id_ptr: *const u8,
    user_id_len: usize,
    out_token_ptr: *mut u8,
    out_token_cap: usize,
    out_token_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let uid = read_utf8(user_id_ptr, user_id_len).map_err(|st| (st, "invalid user_id"))?;
            let tok = rt.identity.generate_email_token(uid)?;
            write_out_str(&tok, out_token_ptr, out_token_cap, out_token_len)
                .map_err(|st| (st, "email token output underbudget"))
        })
    }
}

/// Confirm `user_id`'s email using a purpose-bound confirmation token.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_confirm_email(
    runtime: *mut MandrillRuntime,
    user_id_ptr: *const u8,
    user_id_len: usize,
    token_ptr: *const u8,
    token_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let uid = read_utf8(user_id_ptr, user_id_len).map_err(|st| (st, "invalid user_id"))?;
            let tok = read_utf8(token_ptr, token_len).map_err(|st| (st, "invalid token"))?;
            rt.identity.confirm_email(uid, tok)
        })
    }
}

/// Enable TOTP two-factor authentication and emit `(shared_key, newline-separated recovery codes)`.
///
/// # Safety
/// All pointers and buffer bounds must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_mfa_enable_totp(
    runtime: *mut MandrillRuntime,
    cookie_ptr: *const u8,
    cookie_len: usize,
    out_shared_key_ptr: *mut u8,
    out_shared_key_cap: usize,
    out_shared_key_len: *mut usize,
    out_recovery_codes_ptr: *mut u8,
    out_recovery_codes_cap: usize,
    out_recovery_codes_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            require_writable_out_buf(out_shared_key_ptr, out_shared_key_cap, out_shared_key_len)
                .map_err(|st| (st, "mfa_enable_totp requires non-null shared_key buffer"))?;
            require_writable_out_buf(
                out_recovery_codes_ptr,
                out_recovery_codes_cap,
                out_recovery_codes_len,
            )
            .map_err(|st| (st, "mfa_enable_totp requires non-null recovery_codes buffer"))?;
            let cookie = read_utf8(cookie_ptr, cookie_len).map_err(|st| (st, "invalid cookie"))?;
            let (shared_key, codes_nl) = rt.identity.mfa_enable_totp(cookie)?;
            write_two_out_bytes(
                &OutBuf {
                    src: shared_key.as_bytes(),
                    ptr: out_shared_key_ptr,
                    cap: out_shared_key_cap,
                    len: out_shared_key_len,
                },
                &OutBuf {
                    src: codes_nl.as_bytes(),
                    ptr: out_recovery_codes_ptr,
                    cap: out_recovery_codes_cap,
                    len: out_recovery_codes_len,
                },
            )
            .map_err(|st| (st, "mfa_enable_totp output underbudget"))
        })
    }
}

/// Complete a pending 2FA login using a 6-digit TOTP code and emit an encrypted `Set-Cookie`.
///
/// # Safety
/// All pointers and buffer bounds must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_mfa_verify_totp(
    runtime: *mut MandrillRuntime,
    pending_token_ptr: *const u8,
    pending_token_len: usize,
    code_ptr: *const u8,
    code_len: usize,
    out_cookie_ptr: *mut u8,
    out_cookie_cap: usize,
    out_cookie_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            require_writable_out_buf(out_cookie_ptr, out_cookie_cap, out_cookie_len)
                .map_err(|st| (st, "mfa_verify_totp requires non-null cookie buffer"))?;
            let pending = read_utf8(pending_token_ptr, pending_token_len)
                .map_err(|st| (st, "invalid pending_token"))?;
            let code = read_utf8(code_ptr, code_len).map_err(|st| (st, "invalid TOTP code"))?;
            let cookie = rt.identity.mfa_verify_totp(pending, code)?;
            write_out_str(&cookie, out_cookie_ptr, out_cookie_cap, out_cookie_len)
                .map_err(|st| (st, "mfa_verify_totp cookie output underbudget"))
        })
    }
}

/// Complete a pending 2FA login using a single-use recovery code and emit an encrypted `Set-Cookie`.
///
/// # Safety
/// All pointers and buffer bounds must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_mfa_consume_recovery_code(
    runtime: *mut MandrillRuntime,
    pending_token_ptr: *const u8,
    pending_token_len: usize,
    recovery_code_ptr: *const u8,
    recovery_code_len: usize,
    out_cookie_ptr: *mut u8,
    out_cookie_cap: usize,
    out_cookie_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            require_writable_out_buf(out_cookie_ptr, out_cookie_cap, out_cookie_len)
                .map_err(|st| (st, "mfa_consume_recovery_code requires non-null cookie buffer"))?;
            let pending = read_utf8(pending_token_ptr, pending_token_len)
                .map_err(|st| (st, "invalid pending_token"))?;
            let code = read_utf8(recovery_code_ptr, recovery_code_len)
                .map_err(|st| (st, "invalid recovery_code"))?;
            let cookie = rt.identity.mfa_consume_recovery_code(pending, code)?;
            write_out_str(&cookie, out_cookie_ptr, out_cookie_cap, out_cookie_len)
                .map_err(|st| (st, "mfa_consume_recovery_code cookie output underbudget"))
        })
    }
}

/// Generate WebAuthn passkey assertion options JSON (persisting a one-use challenge in SQL).
///
/// # Safety
/// All pointers and buffer bounds must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_passkey_login_options(
    runtime: *mut MandrillRuntime,
    username_ptr: *const u8,
    username_len: usize,
    out_json_ptr: *mut u8,
    out_json_cap: usize,
    out_json_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let username =
                read_utf8(username_ptr, username_len).map_err(|st| (st, "invalid username"))?;
            let json = rt.identity.passkey_login_options(username)?;
            write_out_str(&json, out_json_ptr, out_json_cap, out_json_len)
                .map_err(|st| (st, "passkey_login_options JSON output underbudget"))
        })
    }
}

/// Complete WebAuthn passkey assertion login and emit an encrypted `Set-Cookie`.
///
/// # Safety
/// All pointers and buffer bounds must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_passkey_login(
    runtime: *mut MandrillRuntime,
    assertion_json_ptr: *const u8,
    assertion_json_len: usize,
    out_cookie_ptr: *mut u8,
    out_cookie_cap: usize,
    out_cookie_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            require_writable_out_buf(out_cookie_ptr, out_cookie_cap, out_cookie_len)
                .map_err(|st| (st, "passkey_login requires non-null cookie buffer"))?;
            let assertion = read_utf8(assertion_json_ptr, assertion_json_len)
                .map_err(|st| (st, "invalid assertion_json"))?;
            let cookie = rt.identity.passkey_login(assertion)?;
            write_out_str(&cookie, out_cookie_ptr, out_cookie_cap, out_cookie_len)
                .map_err(|st| (st, "passkey_login cookie output underbudget"))
        })
    }
}

/// Complete external provider login via `verify_external` + `external_login` and emit `Set-Cookie`.
///
/// # Safety
/// All pointers and buffer bounds must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_external_login(
    runtime: *mut MandrillRuntime,
    provider_ptr: *const u8,
    provider_len: usize,
    provider_key_ptr: *const u8,
    provider_key_len: usize,
    email_ptr: *const u8,
    email_len: usize,
    out_cookie_ptr: *mut u8,
    out_cookie_cap: usize,
    out_cookie_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            require_writable_out_buf(out_cookie_ptr, out_cookie_cap, out_cookie_len)
                .map_err(|st| (st, "external_login requires non-null cookie buffer"))?;
            let provider =
                read_utf8(provider_ptr, provider_len).map_err(|st| (st, "invalid provider"))?;
            let pkey = read_utf8(provider_key_ptr, provider_key_len)
                .map_err(|st| (st, "invalid provider_key"))?;
            let email = read_utf8(email_ptr, email_len).map_err(|st| (st, "invalid email"))?;
            let cookie = rt.identity.external_login(provider, pkey, email)?;
            write_out_str(&cookie, out_cookie_ptr, out_cookie_cap, out_cookie_len)
                .map_err(|st| (st, "external_login cookie output underbudget"))
        })
    }
}

/// Issue a bearer `(access_token, refresh_token)` pair and persist the refresh digest in SQL.
///
/// # Safety
/// All pointers and buffer bounds must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_bearer_issue(
    runtime: *mut MandrillRuntime,
    username_ptr: *const u8,
    username_len: usize,
    password_ptr: *const u8,
    password_len: usize,
    out_access_ptr: *mut u8,
    out_access_cap: usize,
    out_access_len: *mut usize,
    out_refresh_ptr: *mut u8,
    out_refresh_cap: usize,
    out_refresh_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            require_writable_out_buf(out_access_ptr, out_access_cap, out_access_len)
                .map_err(|st| (st, "bearer_issue requires non-null access buffer"))?;
            require_writable_out_buf(out_refresh_ptr, out_refresh_cap, out_refresh_len)
                .map_err(|st| (st, "bearer_issue requires non-null refresh buffer"))?;
            let uname =
                read_utf8(username_ptr, username_len).map_err(|st| (st, "invalid username"))?;
            let pw = read_utf8(password_ptr, password_len).map_err(|st| (st, "invalid password"))?;
            let (access, refresh) = rt.identity.bearer_issue(uname, pw)?;
            write_two_out_bytes(
                &OutBuf {
                    src: access.as_bytes(),
                    ptr: out_access_ptr,
                    cap: out_access_cap,
                    len: out_access_len,
                },
                &OutBuf {
                    src: refresh.as_bytes(),
                    ptr: out_refresh_ptr,
                    cap: out_refresh_cap,
                    len: out_refresh_len,
                },
            )
            .map_err(|st| (st, "bearer_issue output underbudget"))
        })
    }
}

/// Atomically rotate a bearer refresh token and issue a fresh `(access_token, new_refresh_token)`.
///
/// # Safety
/// All pointers and buffer bounds must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_bearer_refresh(
    runtime: *mut MandrillRuntime,
    refresh_ptr: *const u8,
    refresh_len: usize,
    out_access_ptr: *mut u8,
    out_access_cap: usize,
    out_access_len: *mut usize,
    out_new_refresh_ptr: *mut u8,
    out_new_refresh_cap: usize,
    out_new_refresh_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            require_writable_out_buf(out_access_ptr, out_access_cap, out_access_len)
                .map_err(|st| (st, "bearer_refresh requires non-null access buffer"))?;
            require_writable_out_buf(out_new_refresh_ptr, out_new_refresh_cap, out_new_refresh_len)
                .map_err(|st| (st, "bearer_refresh requires non-null new_refresh buffer"))?;
            let tok = read_utf8(refresh_ptr, refresh_len)
                .map_err(|st| (st, "invalid refresh_token"))?;
            let (access, next_refresh) = rt.identity.bearer_refresh(tok)?;
            write_two_out_bytes(
                &OutBuf {
                    src: access.as_bytes(),
                    ptr: out_access_ptr,
                    cap: out_access_cap,
                    len: out_access_len,
                },
                &OutBuf {
                    src: next_refresh.as_bytes(),
                    ptr: out_new_refresh_ptr,
                    cap: out_new_refresh_cap,
                    len: out_new_refresh_len,
                },
            )
            .map_err(|st| (st, "bearer_refresh output underbudget"))
        })
    }
}

/// Revoke a bearer refresh token in SQL via `workflows::logout_bearer`.
///
/// # Safety
/// `runtime` and `refresh_ptr..refresh_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_bearer_logout(
    runtime: *mut MandrillRuntime,
    refresh_ptr: *const u8,
    refresh_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let tok = read_utf8(refresh_ptr, refresh_len)
                .map_err(|st| (st, "invalid refresh_token"))?;
            rt.identity.bearer_logout(tok)
        })
    }
}

/// Export authenticated user personal data as structured JSON via `workflows::personal_data_job`.
///
/// # Safety
/// All pointers and buffer bounds must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_personal_data_job(
    runtime: *mut MandrillRuntime,
    cookie_ptr: *const u8,
    cookie_len: usize,
    out_json_ptr: *mut u8,
    out_json_cap: usize,
    out_json_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let cookie = read_utf8(cookie_ptr, cookie_len).map_err(|st| (st, "invalid cookie"))?;
            let json = rt.identity.personal_data_job(cookie)?;
            write_out_str(&json, out_json_ptr, out_json_cap, out_json_len)
                .map_err(|st| (st, "personal_data_job JSON output underbudget"))
        })
    }
}

/// Scoped bounded accounts pagination (`limit` in `1..=200`) enforcing `IdentityAuthority`
/// `decide` + per-record `allow` via `workflows::accounts_page`.
///
/// # Safety
/// All pointers and buffer bounds must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_accounts_page_scoped(
    runtime: *mut MandrillRuntime,
    actor_cookie_ptr: *const u8,
    actor_cookie_len: usize,
    after_cursor_ptr: *const u8,
    after_cursor_len: usize,
    limit: u32,
    required_perm_ptr: *const u8,
    required_perm_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let cookie = read_utf8(actor_cookie_ptr, actor_cookie_len)
                .map_err(|st| (st, "invalid actor_cookie"))?;
            let cursor = read_utf8(after_cursor_ptr, after_cursor_len)
                .map_err(|st| (st, "invalid after_cursor"))?;
            let perm = read_utf8(required_perm_ptr, required_perm_len)
                .map_err(|st| (st, "invalid required_perm"))?;
            let packed = rt
                .identity
                .accounts_page_scoped(cookie, cursor, limit, perm)?;
            write_out_bytes(&packed, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "accounts_page_scoped output underbudget"))
        })
    }
}

/// Scoped bounded roles pagination (`limit` in `1..=200`) enforcing `IdentityAuthority`
/// `decide` + per-record `allow` via `workflows::roles_page`.
///
/// # Safety
/// All pointers and buffer bounds must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_roles_page_scoped(
    runtime: *mut MandrillRuntime,
    actor_cookie_ptr: *const u8,
    actor_cookie_len: usize,
    after_cursor_ptr: *const u8,
    after_cursor_len: usize,
    limit: u32,
    required_perm_ptr: *const u8,
    required_perm_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let cookie = read_utf8(actor_cookie_ptr, actor_cookie_len)
                .map_err(|st| (st, "invalid actor_cookie"))?;
            let cursor = read_utf8(after_cursor_ptr, after_cursor_len)
                .map_err(|st| (st, "invalid after_cursor"))?;
            let perm = read_utf8(required_perm_ptr, required_perm_len)
                .map_err(|st| (st, "invalid required_perm"))?;
            let packed = rt
                .identity
                .roles_page_scoped(cookie, cursor, limit, perm)?;
            write_out_bytes(&packed, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "roles_page_scoped output underbudget"))
        })
    }
}

/// Render an account UI page (`MandrillIdentityUiPage`, `0..=13`) via `EffectHtmlIdentityUiRenderer`.
///
/// # Safety
/// All pointers and buffer bounds must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_identity_render_ui_page(
    runtime: *mut MandrillRuntime,
    page_kind: u32,
    csrf_token_ptr: *const u8,
    csrf_token_len: usize,
    message_ptr: *const u8,
    message_len: usize,
    out_html_ptr: *mut u8,
    out_html_cap: usize,
    out_html_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Identity, |rt| {
            let csrf = read_utf8(csrf_token_ptr, csrf_token_len)
                .map_err(|st| (st, "invalid csrf_token"))?;
            let msg = read_utf8(message_ptr, message_len).map_err(|st| (st, "invalid message"))?;
            let html_bytes = rt.identity.render_ui_page(&rt.memory, page_kind, csrf, msg)?;
            write_out_bytes(&html_bytes, out_html_ptr, out_html_cap, out_html_len)
                .map_err(|st| (st, "render_ui_page HTML output underbudget"))
        })
    }
}
