//! Phase R14 `effect_server_identity::workflows`, keyring rotation, scoped admin pagination,
//! and `EffectHtmlIdentityUiRenderer` operations on [`IdentityState`].

use crate::abi::{MandrillIdentityKeyringStatus, MandrillIdentityUiPage, MandrillStatus};
use crate::cms::{build_json_string, json_bool_field, json_str_field};
use crate::effect_ops::parse_json_value;
use crate::event_ring::StackFmt;
use crate::ffi::{BridgeResult, map_memory_status};
use crate::identity::{
    IdentityEngine, IdentityState, authenticate_cookie_session_effect,
    finish_login_outcome_effect, record_rejected_login_telemetry, validate_invocation_policies,
};
use crate::identity_config::{
    base64_url_decode, base64_url_encode, check_identity_result, log_identity_access_denied_sync,
    log_identity_csrf_rejected_sync, log_identity_delivery_failed_sync,
    log_identity_mfa_failed_sync, log_identity_session_revoked_sync, push_str, push_u32,
    record_identity_login_metric_sync, unprotect_session_from_header,
};
use crate::identity_keyring::{
    DurableRequestDoc, MandrillExternalEvidence, PersonalDataJobDoc, PreferenceDoc,
    protect_with_keyring, revoke_keyring_key_effect, rotate_keyring_effect, status_keyring_effect,
    unprotect_with_keyring,
};
use crate::memory::{REGION_IDENTITY, prepare_subregion_exact_bytes};
use effect::memory::{Bytes, MemoryPolicy, PreparedMemory, RegionId};
use effect::{
    Cancellation, JsonValue, JsonWriter, SchemaIssue, effect, effect_fail, effect_map,
    effect_try_future, memory_write,
};
use effect_html::demand::HtmlRenderDemand;
use effect_html::{SharedHtml, html, render_to_buffer};
use effect_server::Request as ServerRequest;
use effect_server::native::axum::body::{Body as ServerBody, to_bytes as body_to_bytes};
use effect_server::native::http::{
    self as server_http, HeaderMap, HeaderName, HeaderValue, Method,
};
use effect_server_identity::authority::{PermissionOperation, PermissionTarget, SelfGrant};
use effect_server_identity::definition::{LoginInput, LoginOutcome};
use effect_server_identity::native::http::StatusCode;
use effect_server_identity::native::identity::CompletedAuthentication;
use effect_server_identity::native::identity::models::{
    EmailAddress, IdentityUser, LoginProvider, PasskeyCredentialId, PasskeyName, PasskeyTransport,
    PhoneNumber, ProviderKey, RecoveryCode, RoleId, UserId, UserLoginInfo, UserName,
};
use effect_server_identity::native::identity::passkeys::{
    PasskeyAssertionResponse, PasskeyPolicy, PasskeyRegistrationResponse,
    PublicKeyCredentialCreationOptions, PublicKeyCredentialRequestOptions,
};
use effect_server_identity::native::identity::tokens::{
    TokenProviderName, bearer_login_provider, issue_bearer_tokens, refresh_token_hash,
    refresh_token_name,
};
use effect_server_identity::native::identity::ui::{IdentityUiPage, IdentityUiQuery};
use effect_server_identity::native::time::{Duration, OffsetDateTime};
use effect_server_identity::policies::{
    AuthenticatorSelection, EmailSelection, PasskeySelection, TokenSelection,
};
use effect_server_identity::presets::RoleClaimAuthorizationPolicy;
use effect_server_identity::store::accounts::{AccountSnapshot as StoredAccountSnapshot, AccountState};
use effect_server_identity::workflows::{
    AccountView, AuthenticatorCompletion, PasskeyEnrollment, PasswordRecovery,
    RecoveryCodeCompletion, RegistryFactorCompletion, RoleView,
};
use effect_server_identity::{
    EffectHtmlIdentityUiConfig, EffectHtmlIdentityUiRenderer, IdentityError,
    evaluate_actor_decision, evaluate_actor_policy, identity,
};
use std::num::{NonZeroU16, NonZeroUsize};
use std::sync::Arc;
use std::time::Instant;

const MAX_SCOPED_PAGE_LIMIT: u32 = 200;
const NATIVE_PAGE_CHUNK: u32 = 100;
const DEFAULT_RECOVERY_CODE_COUNT: usize = 8;
const MAX_RECOVERY_CODE_COUNT: usize = 64;
const MAX_ANTIFORGERY_BODY_BYTES: usize = 16 * 1024;
const UI_PAGE_CAPACITY_BYTES: usize = 64 * 1024;

/// Selector for grouped pending-factor completion workflows.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PendingFactorKind {
    ExternalAuthenticator,
    ExternalRecoveryCode,
    RegistryFactor,
    ExternalRegistryFactor,
}

/// Request payload for grouped pending-factor completion workflows.
pub struct PendingFactorRequest<'a> {
    pub kind: PendingFactorKind,
    pub pending_token: &'a str,
    pub provider: &'a str,
    pub code: &'a str,
    pub persistent: bool,
}

/// Request payload for durable user preference writes (`workflows::update_preferences`).
pub struct PreferencePutRequest<'a> {
    pub cookie_header: &'a str,
    pub key_uuid: &'a str,
    pub expected_rev: &'a str,
    pub expires_at_unix: i64,
    pub payload_json: &'a str,
}

/// Request payload for atomic account snapshot mutation (`workflows::mutate_account_snapshot`).
pub struct AccountSnapshotMutation<'a> {
    pub cookie_header: &'a str,
    pub expected_revision: i64,
    pub phone_number: &'a str,
    pub clear_phone: bool,
    pub lockout_mode: u32,
    pub reset_access_failed: bool,
}

/// Request payload for durable delivery/notification/job acceptance workflows.
pub struct DurableRequestInput<'a> {
    pub cookie_header: &'a str,
    pub request_id: &'a str,
    pub ttl_secs: i64,
    pub kind: &'a str,
    pub payload_json: &'a str,
}

/// Request headers for server-backed browser antiforgery/pending-login workflows.
pub struct BrowserPendingRequest<'a> {
    pub origin: &'a str,
    pub cookie_header: &'a str,
    pub csrf_token: &'a str,
}

/// Request payload for evaluating `effect_server_identity` HTTP pipeline stages.
pub struct IdentityStageCheckRequest<'a> {
    pub stage_kind: u32,
    pub method: &'a str,
    pub uri: &'a str,
    pub origin: &'a str,
    pub cookie: &'a str,
    pub authorization: &'a str,
    pub csrf: &'a str,
    pub required_policy: &'a str,
    pub max_header_bytes: usize,
}

struct SnapshotTransformInput {
    phone: Option<PhoneNumber>,
    clear_phone: bool,
    lockout_mode: u32,
    reset_access_failed: bool,
}

const fn map_ui_page(page_kind: u32) -> BridgeResult<IdentityUiPage> {
    let page = match page_kind {
        0 => MandrillIdentityUiPage::Register,
        1 => MandrillIdentityUiPage::Login,
        2 => MandrillIdentityUiPage::Logout,
        3 => MandrillIdentityUiPage::ForgotPassword,
        4 => MandrillIdentityUiPage::ResetPassword,
        5 => MandrillIdentityUiPage::ResendConfirmationEmail,
        6 => MandrillIdentityUiPage::ConfirmEmail,
        7 => MandrillIdentityUiPage::ManageInfo,
        8 => MandrillIdentityUiPage::ManageTwoFactor,
        9 => MandrillIdentityUiPage::ManagePasskeys,
        10 => MandrillIdentityUiPage::ManageExternalLogins,
        11 => MandrillIdentityUiPage::ManagePersonalData,
        12 => MandrillIdentityUiPage::Lockout,
        13 => MandrillIdentityUiPage::AccessDenied,
        _ => return Err((MandrillStatus::InvalidArg, "invalid MandrillIdentityUiPage discriminant")),
    };
    Ok(ui_page_from_enum(page))
}

/// Convert a typed [`MandrillIdentityUiPage`] to native [`IdentityUiPage`].
#[must_use]
pub const fn ui_page_from_enum(page: MandrillIdentityUiPage) -> IdentityUiPage {
    match page {
        MandrillIdentityUiPage::Register => IdentityUiPage::Register,
        MandrillIdentityUiPage::Login => IdentityUiPage::Login,
        MandrillIdentityUiPage::Logout => IdentityUiPage::Logout,
        MandrillIdentityUiPage::ForgotPassword => IdentityUiPage::ForgotPassword,
        MandrillIdentityUiPage::ResetPassword => IdentityUiPage::ResetPassword,
        MandrillIdentityUiPage::ResendConfirmationEmail => IdentityUiPage::ResendConfirmationEmail,
        MandrillIdentityUiPage::ConfirmEmail => IdentityUiPage::ConfirmEmail,
        MandrillIdentityUiPage::ManageInfo => IdentityUiPage::ManageInfo,
        MandrillIdentityUiPage::ManageTwoFactor => IdentityUiPage::ManageTwoFactor,
        MandrillIdentityUiPage::ManagePasskeys => IdentityUiPage::ManagePasskeys,
        MandrillIdentityUiPage::ManageExternalLogins => IdentityUiPage::ManageExternalLogins,
        MandrillIdentityUiPage::ManagePersonalData => IdentityUiPage::ManagePersonalData,
        MandrillIdentityUiPage::Lockout => IdentityUiPage::Lockout,
        MandrillIdentityUiPage::AccessDenied => IdentityUiPage::AccessDenied,
    }
}

impl IdentityState {
    // -----------------------------------------------------------------------
    // Keyring Rotation & DataProtection Operations
    // -----------------------------------------------------------------------

    pub fn keyring_rotate(&self) -> BridgeResult<String> {
        let engine = self.require_engine()?;
        let _ = engine.protected_store.inner().configuration();
        let eff = rotate_keyring_effect(engine.key_repo.clone(), Arc::clone(&self.env));
        drop(engine);
        self.run_sync(&eff, "identity keyring_rotate failed")
    }

    pub fn keyring_revoke(&self, key_id: &str) -> BridgeResult<()> {
        let engine = self.require_engine()?;
        let eff = revoke_keyring_key_effect(engine.key_repo.clone(), key_id.to_owned());
        self.run_sync(&eff, "identity keyring_revoke failed")
    }

    pub fn keyring_status(&self) -> BridgeResult<MandrillIdentityKeyringStatus> {
        let engine = self.require_engine()?;
        let eff = status_keyring_effect(engine.key_repo.clone());
        self.run_sync(&eff, "identity keyring_status failed")
    }

    pub fn keyring_protect(&self, plaintext: &[u8]) -> BridgeResult<String> {
        let engine = self.require_engine()?;
        protect_with_keyring(engine.key_repo.repo(), plaintext)
            .map_err(|st| (st, "identity keyring_protect failed"))
    }

    pub fn keyring_unprotect(&self, ciphertext: &str) -> BridgeResult<Vec<u8>> {
        let engine = self.require_engine()?;
        unprotect_with_keyring(engine.key_repo.repo(), ciphertext)
            .map_err(|st| (st, "identity keyring_unprotect failed"))
    }

    // -----------------------------------------------------------------------
    // Password Change & Email Confirmation Workflows
    // -----------------------------------------------------------------------

    pub fn change_password(
        &self,
        cookie_header: &str,
        old_pw: &str,
        new_pw: &str,
    ) -> BridgeResult<()> {
        let (engine, actor) = self.authenticate_cookie_for_workflow(cookie_header)?;
        let old_owned = old_pw.to_owned();
        let new_owned = new_pw.to_owned();
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once((actor, old_owned, new_owned)),
            native |native, (actor, old_pw, new_pw), authority, policies| {
                let _ = validate_invocation_policies(&authority, &policies)?;
                let user = authority.revalidate(&actor).await?;
                let _ = native
                    .inner
                    .sign_in
                    .user_manager()
                    .change_password(user, &old_pw, &new_pw)
                    .await
                    .map_err(IdentityError::Native)?;
                Ok(())
            },
        };
        drop(engine);
        self.run_sync(&eff, "identity change_password failed")
    }

    /// Refresh a single-use `RecentSelfGrant` for an authenticated session cookie by
    /// re-verifying the current account password via `identity! { login(...) }`.
    pub fn step_up_password(&self, cookie_header: &str, password: &str) -> BridgeResult<()> {
        let engine = self.require_engine()?;
        let auth_eff = authenticate_cookie_session_effect(
            Arc::clone(&self.env),
            Arc::clone(&engine),
            cookie_header.to_owned(),
        );
        let (cookie_actor, session) =
            self.run_sync(&auth_eff, "identity step_up_password cookie auth failed")?;
        let user_name = session
            .0
            .user_name()
            .map(|u| u.as_str().to_owned())
            .ok_or((MandrillStatus::Unauthorized, "authenticated user has no username"))?;
        let session_id = session.1.session_id.clone();
        let subject_for_log = user_name.clone();
        let login_eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            login(LoginInput {
                user_name,
                password: password.to_owned(),
                persistent: false,
                lockout_on_failure: engine.policy.lockout.on_failure,
            }),
        };
        let engine_ref = Arc::clone(&engine);
        drop(engine);
        match self.run_sync(&login_eff, "identity step_up_password login failed")? {
            LoginOutcome::Completed { actor, recent, .. } => {
                if actor.user_id() != cookie_actor.user_id() {
                    drop(engine_ref);
                    return Err((MandrillStatus::Unauthorized, "step-up user mismatch"));
                }
                record_identity_login_metric_sync(&self.env, "succeeded", "step_up");
                drop(engine_ref);
                self.retain_recent_grant(&session_id, recent)
            }
            LoginOutcome::Pending(_) => {
                record_identity_login_metric_sync(
                    &self.env,
                    "pending_mfa",
                    "requires_two_factor",
                );
                drop(engine_ref);
                Err((
                    MandrillStatus::RequiresTwoFactor,
                    "step-up requires two-factor authentication",
                ))
            }
            LoginOutcome::Rejected(_) => {
                let rt_env = Arc::clone(&self.env);
                let rej_eff = effect_try_future! {
                    once;
                    body: move |_cancel| async move {
                        record_rejected_login_telemetry(&rt_env, &engine_ref, &subject_for_log).await;
                        Ok::<(), MandrillStatus>(())
                    },
                    on_error: core::convert::identity,
                };
                let _ = self.run_sync(&rej_eff, "identity step_up rejected telemetry");
                Err((MandrillStatus::Unauthorized, "invalid password"))
            }
        }
    }

    pub fn remove_password(&self, cookie_header: &str) -> BridgeResult<()> {
        let (engine, _sid, recent) = self.take_recent_grant_for_cookie(cookie_header)?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            remove_password(recent),
        };
        drop(engine);
        let _ = self.run_sync(&eff, "identity remove_password failed")?;
        Ok(())
    }

    pub fn password_recovery_token(&self, user_id: &str) -> BridgeResult<String> {
        let engine = self.require_engine()?;
        let uid = UserId::parse(user_id.trim())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid user_id"))?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            password_recovery_token(uid),
        };
        drop(engine);
        self.run_sync(&eff, "identity password_recovery_token failed")?
            .ok_or((MandrillStatus::NotFound, "user not found for password recovery"))
    }

    pub fn recover_password(
        &self,
        user_id: &str,
        token: &str,
        new_password: &str,
    ) -> BridgeResult<()> {
        let engine = self.require_engine()?;
        let uid = UserId::parse(user_id.trim())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid user_id"))?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            recover_password(PasswordRecovery {
                user_id: uid,
                token: token.to_owned(),
                new_password: new_password.to_owned(),
            }),
        };
        drop(engine);
        let _ = self.run_sync(&eff, "identity recover_password failed")?;
        Ok(())
    }

    pub fn generate_email_token(&self, user_id: &str) -> BridgeResult<String> {
        let engine = self.require_engine()?;
        let uid = UserId::parse(user_id)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid user_id"))?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once(uid),
            native |native, uid, authority, policies| {
                let _ = validate_invocation_policies(&authority, &policies)?;
                let user = native
                    .inner
                    .sign_in
                    .user_manager()
                    .find_by_id(&uid)
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Policy(StatusCode::NOT_FOUND))?;
                native
                    .inner
                    .sign_in
                    .user_manager()
                    .generate_email_confirmation_token(&user, policies.email_provider()?)
                    .await
                    .map_err(IdentityError::Native)
            },
        };
        drop(engine);
        self.run_sync(&eff, "identity generate_email_token failed")
    }

    pub fn confirm_email(&self, user_id: &str, token: &str) -> BridgeResult<()> {
        let engine = self.require_engine()?;
        let uid = UserId::parse(user_id)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid user_id"))?;
        let tok_owned = token.to_owned();
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            confirm_email(uid, tok_owned),
        };
        drop(engine);
        self.run_sync(&eff, "identity confirm_email failed")
    }

    // -----------------------------------------------------------------------
    // 2FA TOTP Enrollment & Step-Up Workflows
    // -----------------------------------------------------------------------

    pub fn mfa_enable_totp(&self, cookie_header: &str) -> BridgeResult<(String, String)> {
        let (engine, actor) = self.authenticate_cookie_for_workflow(cookie_header)?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once(actor),
            native |native, actor, authority, policies| {
                let _ = validate_invocation_policies(&authority, &policies)?;
                let _ = policies.authenticator_provider()?;
                let user = authority.revalidate(&actor).await?;
                let uid = user.id();
                check_identity_result(
                    native
                        .inner
                        .sign_in
                        .user_manager()
                        .reset_authenticator_key(user)
                        .await,
                )?;
                let current = native
                    .inner
                    .sign_in
                    .user_manager()
                    .find_by_id(&uid)
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Unauthorized)?;
                let key = native
                    .inner
                    .sign_in
                    .user_manager()
                    .generate_new_authenticator_key()
                    .map_err(IdentityError::Native)?;
                check_identity_result(
                    native
                        .inner
                        .sign_in
                        .user_manager()
                        .set_authenticator_key(&current, key)
                        .await,
                )?;
                let stored_key = native
                    .inner
                    .sign_in
                    .user_manager()
                    .get_authenticator_key(&current)
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Configuration("authenticator key missing"))?;
                check_identity_result(
                    native
                        .inner
                        .sign_in
                        .user_manager()
                        .set_two_factor_enabled(&current, true)
                        .await,
                )?;
                let reloaded = native
                    .inner
                    .sign_in
                    .user_manager()
                    .find_by_id(&uid)
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Unauthorized)?;
                let codes = native
                    .inner
                    .sign_in
                    .user_manager()
                    .generate_new_two_factor_recovery_codes(&reloaded, DEFAULT_RECOVERY_CODE_COUNT)
                    .await
                    .map_err(IdentityError::Native)?;
                let joined = codes
                    .iter()
                    .map(RecoveryCode::as_str)
                    .collect::<Vec<_>>()
                    .join("\n");
                Ok((stored_key.as_str().to_owned(), joined))
            },
        };
        drop(engine);
        self.run_sync(&eff, "identity mfa_enable_totp failed")
    }

    pub fn mfa_verify_totp(
        self: &Arc<Self>,
        pending_token: &str,
        code: &str,
    ) -> BridgeResult<String> {
        let pending = self.take_pending_login(pending_token)?;
        let res = {
            let engine = self.require_engine()?;
            let complete_eff = identity! {
                identity: &engine.definition,
                storage: &engine.backing.construction,
                complete_authenticator(AuthenticatorCompletion {
                    pending,
                    code: code.to_owned(),
                    persistent: false,
                }),
            };
            self.complete_step_up_to_cookie(engine, complete_eff, "identity mfa_verify_totp failed")
        };
        if res.is_err() {
            log_identity_mfa_failed_sync(&self.env, "totp", "invalid_code");
        }
        res
    }

    pub fn mfa_consume_recovery_code(
        self: &Arc<Self>,
        pending_token: &str,
        recovery_code: &str,
    ) -> BridgeResult<String> {
        let parsed_code = RecoveryCode::parse(recovery_code.trim()).map_err(|_| {
            log_identity_mfa_failed_sync(&self.env, "recovery_code", "invalid_format");
            (MandrillStatus::Unauthorized, "invalid recovery code format")
        })?;
        let pending = self.take_pending_login(pending_token)?;
        let res = {
            let engine = self.require_engine()?;
            let complete_eff = identity! {
                identity: &engine.definition,
                storage: &engine.backing.construction,
                complete_recovery_code(RecoveryCodeCompletion {
                    pending,
                    code: parsed_code,
                    persistent: false,
                }),
            };
            self.complete_step_up_to_cookie(
                engine,
                complete_eff,
                "identity mfa_consume_recovery_code failed",
            )
        };
        if res.is_err() {
            log_identity_mfa_failed_sync(&self.env, "recovery_code", "invalid_code");
        }
        res
    }

    pub fn complete_pending_factor(
        self: &Arc<Self>,
        req: &PendingFactorRequest<'_>,
    ) -> BridgeResult<String> {
        let pending = self.take_pending_login(req.pending_token)?;
        let stage = match req.kind {
            PendingFactorKind::ExternalAuthenticator => "external_totp",
            PendingFactorKind::ExternalRecoveryCode => "external_recovery_code",
            PendingFactorKind::RegistryFactor => "registry_factor",
            PendingFactorKind::ExternalRegistryFactor => "external_registry_factor",
        };
        let res = {
            let engine = self.require_engine()?;
            let (eff, ctx) = match req.kind {
            PendingFactorKind::ExternalAuthenticator => (
                identity! {
                    identity: &engine.definition,
                    storage: &engine.backing.construction,
                    complete_external_authenticator(AuthenticatorCompletion {
                        pending,
                        code: req.code.to_owned(),
                        persistent: req.persistent,
                    }),
                },
                "identity complete_external_authenticator failed",
            ),
            PendingFactorKind::ExternalRecoveryCode => {
                let parsed = RecoveryCode::parse(req.code.trim()).map_err(|_| {
                    log_identity_mfa_failed_sync(&self.env, stage, "invalid_format");
                    (MandrillStatus::Unauthorized, "invalid recovery code format")
                })?;
                (
                    identity! {
                        identity: &engine.definition,
                        storage: &engine.backing.construction,
                        complete_external_recovery_code(RecoveryCodeCompletion {
                            pending,
                            code: parsed,
                            persistent: req.persistent,
                        }),
                    },
                    "identity complete_external_recovery_code failed",
                )
            }
            PendingFactorKind::RegistryFactor => {
                let provider = TokenProviderName::parse(req.provider.trim())
                    .map_err(|_| (MandrillStatus::InvalidArg, "invalid factor provider name"))?;
                (
                    identity! {
                        identity: &engine.definition,
                        storage: &engine.backing.construction,
                        complete_registry_factor(RegistryFactorCompletion {
                            pending,
                            provider,
                            code: req.code.to_owned(),
                            persistent: req.persistent,
                        }),
                    },
                    "identity complete_registry_factor failed",
                )
            }
            PendingFactorKind::ExternalRegistryFactor => {
                let provider = TokenProviderName::parse(req.provider.trim())
                    .map_err(|_| (MandrillStatus::InvalidArg, "invalid factor provider name"))?;
                (
                    identity! {
                        identity: &engine.definition,
                        storage: &engine.backing.construction,
                        complete_external_registry_factor(RegistryFactorCompletion {
                            pending,
                            provider,
                            code: req.code.to_owned(),
                            persistent: req.persistent,
                        }),
                    },
                    "identity complete_external_registry_factor failed",
                )
            }
        };
        self.complete_step_up_to_cookie(engine, eff, ctx)
        };
        if res.is_err() {
            log_identity_mfa_failed_sync(&self.env, stage, "invalid_code");
        }
        res
    }

    pub fn pending_factor_providers(&self, pending_token: &str) -> BridgeResult<String> {
        let engine = self.require_engine()?;
        let pending = self.take_pending_login(pending_token)?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            pending_factor_providers(pending),
        };
        drop(engine);
        let (returned, providers) =
            self.run_sync(&eff, "identity pending_factor_providers failed")?;
        self.retain_pending_login_with_token(pending_token, returned)?;
        Ok(providers
            .iter()
            .map(TokenProviderName::as_str)
            .collect::<Vec<_>>()
            .join("\n"))
    }

    pub fn pending_factor_token(
        &self,
        pending_token: &str,
        provider: &str,
    ) -> BridgeResult<String> {
        let engine = self.require_engine()?;
        let provider_name = TokenProviderName::parse(provider.trim())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid factor provider name"))?;
        let pending = self.take_pending_login(pending_token)?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            pending_factor_token(pending, provider_name),
        };
        drop(engine);
        let (returned, token) = self.run_sync(&eff, "identity pending_factor_token failed")?;
        self.retain_pending_login_with_token(pending_token, returned)?;
        Ok(token)
    }

    pub fn reset_authenticator(&self, cookie_header: &str) -> BridgeResult<String> {
        let (engine, _sid, recent) = self.take_recent_grant_for_cookie(cookie_header)?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            reset_authenticator(recent),
        };
        drop(engine);
        let key = self.run_sync(&eff, "identity reset_authenticator failed")?;
        Ok(key.as_str().to_owned())
    }

    pub fn enable_authenticator(&self, cookie_header: &str, code: &str) -> BridgeResult<()> {
        let (engine, _sid, recent) = self.take_recent_grant_for_cookie(cookie_header)?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            enable_authenticator(recent, code.trim().to_owned()),
        };
        drop(engine);
        let res = self.run_sync(&eff, "identity enable_authenticator failed");
        if res.is_err() {
            log_identity_mfa_failed_sync(&self.env, "enable_authenticator", "invalid_code");
        }
        res
    }

    pub fn disable_two_factor(&self, cookie_header: &str) -> BridgeResult<()> {
        let (engine, _sid, recent) = self.take_recent_grant_for_cookie(cookie_header)?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            disable_two_factor(recent),
        };
        drop(engine);
        self.run_sync(&eff, "identity disable_two_factor failed")
    }

    pub fn regenerate_recovery_codes(
        &self,
        cookie_header: &str,
        count: u32,
    ) -> BridgeResult<String> {
        let count_usize = usize::try_from(count)
            .ok()
            .filter(|n| *n > 0 && *n <= MAX_RECOVERY_CODE_COUNT)
            .and_then(NonZeroUsize::new)
            .ok_or((MandrillStatus::InvalidArg, "recovery code count must be in 1..=64"))?;
        let (engine, _sid, recent) = self.take_recent_grant_for_cookie(cookie_header)?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            regenerate_recovery_codes(recent, count_usize),
        };
        drop(engine);
        let codes = self.run_sync(&eff, "identity regenerate_recovery_codes failed")?;
        Ok(codes
            .iter()
            .map(RecoveryCode::as_str)
            .collect::<Vec<_>>()
            .join("\n"))
    }

    // -----------------------------------------------------------------------
    // Passkeys & External Login Workflows
    // -----------------------------------------------------------------------

    pub fn passkey_login_options(&self, username_opt: &str) -> BridgeResult<String> {
        let engine = self.require_engine()?;
        let trimmed = username_opt.trim();
        let options = if trimmed.is_empty() {
            let eff = identity! {
                identity: &engine.definition,
                storage: &engine.backing.construction,
                passkey_login_options(None),
            };
            drop(engine);
            self.run_sync(&eff, "identity passkey_login_options failed")?
        } else {
            let uname = UserName::parse(trimmed)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid username"))?;
            let eff = identity! {
                identity: &engine.definition,
                storage: &engine.backing.construction,
                invoke_once(uname),
                native |native, uname, authority, policies| {
                    let _ = validate_invocation_policies(&authority, &policies)?;
                    let request = policies
                        .passkey_policy()?
                        .resolve(None)
                        .map_err(|_| IdentityError::Policy(StatusCode::FORBIDDEN))?;
                    let user = native
                        .inner
                        .sign_in
                        .user_manager()
                        .find_by_name(uname.as_str())
                        .await
                        .map_err(IdentityError::Native)?
                        .ok_or(IdentityError::Policy(StatusCode::NOT_FOUND))?;
                    native
                        .inner
                        .sign_in
                        .user_manager()
                        .generate_passkey_assertion_options(Some(&user), &request)
                        .await
                        .map_err(IdentityError::Native)
                },
            };
            drop(engine);
            self.run_sync(&eff, "identity passkey_login_options failed")?
        };
        serialize_passkey_request_options(&options)
    }

    pub fn passkey_login(self: &Arc<Self>, assertion_json: &str) -> BridgeResult<String> {
        let response = parse_passkey_assertion_json(assertion_json)?;
        let engine = self.require_engine()?;
        let login_eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            passkey_login(response),
        };
        self.complete_step_up_to_cookie(engine, login_eff, "identity passkey_login failed")
    }

    pub fn begin_passkey_enrollment(
        &self,
        cookie_header: &str,
        origin: &str,
    ) -> BridgeResult<(String, String)> {
        let (engine, _sid, recent) = self.take_recent_grant_for_cookie(cookie_header)?;
        let origin_opt = {
            let trimmed = origin.trim();
            (!trimmed.is_empty()).then(|| trimmed.to_owned())
        };
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            begin_passkey_enrollment(recent, origin_opt),
        };
        drop(engine);
        let (grant, options) = self.run_sync(&eff, "identity begin_passkey_enrollment failed")?;
        let options_json = serialize_passkey_creation_options(&options)?;
        let enrollment_token = self.retain_enrollment_grant(grant)?;
        Ok((enrollment_token, options_json))
    }

    pub fn enroll_passkey(
        &self,
        enrollment_token: &str,
        registration_json: &str,
        passkey_name: &str,
    ) -> BridgeResult<()> {
        let response = parse_passkey_registration_json(registration_json)?;
        let name = if passkey_name.trim().is_empty() {
            None
        } else {
            Some(
                PasskeyName::parse(passkey_name.trim())
                    .map_err(|_| (MandrillStatus::InvalidArg, "invalid passkey_name"))?,
            )
        };
        let engine = self.require_engine()?;
        let grant = self.take_enrollment_grant(enrollment_token)?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            enroll_passkey(PasskeyEnrollment {
                grant,
                response,
                name,
            }),
        };
        drop(engine);
        self.run_sync(&eff, "identity enroll_passkey failed")
    }

    pub fn remove_passkey(&self, cookie_header: &str, credential_id_b64: &str) -> BridgeResult<()> {
        let cred_bytes = base64_url_decode(credential_id_b64.trim())
            .map_err(|st| (st, "invalid base64url passkey credential_id"))?;
        let cred_id = PasskeyCredentialId::parse(cred_bytes)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid PasskeyCredentialId"))?;
        let (engine, _sid, recent) = self.take_recent_grant_for_cookie(cookie_header)?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            remove_passkey(recent, cred_id),
        };
        drop(engine);
        self.run_sync(&eff, "identity remove_passkey failed")
    }

    /// Fail-closed external login (legacy signature). `provider_key` must carry a
    /// cryptographically signed assertion for an allowlisted provider; unconfigured providers
    /// or unsigned strings are rejected with `Unauthorized`.
    pub fn external_login(
        self: &Arc<Self>,
        provider: &str,
        signed_assertion: &str,
        expected_email: &str,
    ) -> BridgeResult<String> {
        let parsed_provider = LoginProvider::parse(provider.trim())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid external provider"))?;
        let email_trimmed = expected_email.trim();
        let expected_email_opt = if email_trimmed.is_empty() {
            None
        } else {
            let _ = EmailAddress::parse(email_trimmed)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid external email"))?;
            Some(email_trimmed.to_owned())
        };
        self.run_verified_external_login(
            MandrillExternalEvidence {
                provider: parsed_provider.as_str().to_owned(),
                assertion: signed_assertion.trim().to_owned(),
                expected_key: None,
                expected_email: expected_email_opt,
            },
            false,
            "identity external_login failed",
        )
    }

    /// Fail-closed external login with an explicit signed assertion and persistence flag.
    pub fn external_login_verified(
        self: &Arc<Self>,
        provider: &str,
        signed_assertion: &str,
        persistent: bool,
    ) -> BridgeResult<String> {
        let parsed_provider = LoginProvider::parse(provider.trim())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid external provider"))?;
        self.run_verified_external_login(
            MandrillExternalEvidence {
                provider: parsed_provider.as_str().to_owned(),
                assertion: signed_assertion.trim().to_owned(),
                expected_key: None,
                expected_email: None,
            },
            persistent,
            "identity external_login_verified failed",
        )
    }

    fn run_verified_external_login(
        self: &Arc<Self>,
        evidence: MandrillExternalEvidence,
        persistent: bool,
        context: &'static str,
    ) -> BridgeResult<String> {
        let engine = self.require_engine()?;
        let verify_eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            verify_external(evidence),
        };
        let eng_login = Arc::clone(&engine);
        let ext_eff = effect! {
            bind;
            storage: &engine.backing.construction,
            program: verify_eff,
            body: move |verified_opt| {
                verified_opt.map_or_else(
                    || effect_fail! { error: MandrillStatus::Unauthorized, },
                    |verified| identity! {
                        identity: &eng_login.definition,
                        storage: &eng_login.backing.construction,
                        external_login(verified, persistent),
                    },
                )
            },
        };
        self.complete_step_up_to_cookie(engine, ext_eff, context)
    }

    pub fn link_external(
        &self,
        cookie_header: &str,
        provider: &str,
        signed_assertion: &str,
    ) -> BridgeResult<()> {
        let parsed_provider = LoginProvider::parse(provider.trim())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid external provider"))?;
        let (engine, _sid, recent) = self.take_recent_grant_for_cookie(cookie_header)?;
        let evidence = MandrillExternalEvidence {
            provider: parsed_provider.as_str().to_owned(),
            assertion: signed_assertion.trim().to_owned(),
            expected_key: None,
            expected_email: None,
        };
        let verify_eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            verify_external(evidence),
        };
        let verified = self
            .run_sync(&verify_eff, "identity verify_external failed")?
            .ok_or((MandrillStatus::Unauthorized, "external identity verification failed"))?;
        let link_eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            link_external(recent, verified),
        };
        drop(engine);
        self.run_sync(&link_eff, "identity link_external failed")
    }

    pub fn unlink_external(
        &self,
        cookie_header: &str,
        provider: &str,
        provider_key: &str,
    ) -> BridgeResult<()> {
        let parsed_provider = LoginProvider::parse(provider.trim())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid external provider"))?;
        let parsed_key = ProviderKey::parse(provider_key.trim())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid external provider_key"))?;
        let (engine, _sid, recent) = self.take_recent_grant_for_cookie(cookie_header)?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            unlink_external(recent, parsed_provider, parsed_key),
        };
        drop(engine);
        self.run_sync(&eff, "identity unlink_external failed")
    }

    // -----------------------------------------------------------------------
    // Contact Update Workflows (`set_email`, `set_phone_number`)
    // -----------------------------------------------------------------------

    pub fn set_email(&self, cookie_header: &str, email: &str) -> BridgeResult<()> {
        let email_opt = if email.trim().is_empty() {
            None
        } else {
            Some(
                EmailAddress::parse(email.trim())
                    .map_err(|_| (MandrillStatus::InvalidArg, "invalid email address"))?,
            )
        };
        let (engine, _sid, recent) = self.take_recent_grant_for_cookie(cookie_header)?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            set_email(recent, email_opt),
        };
        drop(engine);
        let _ = self.run_sync(&eff, "identity set_email failed")?;
        Ok(())
    }

    pub fn set_phone_number(&self, cookie_header: &str, phone: &str) -> BridgeResult<()> {
        let phone_opt = if phone.trim().is_empty() {
            None
        } else {
            Some(
                PhoneNumber::parse(phone.trim())
                    .map_err(|_| (MandrillStatus::InvalidArg, "invalid phone number"))?,
            )
        };
        let (engine, _sid, recent) = self.take_recent_grant_for_cookie(cookie_header)?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            set_phone_number(recent, phone_opt),
        };
        drop(engine);
        let _ = self.run_sync(&eff, "identity set_phone_number failed")?;
        Ok(())
    }

    // -----------------------------------------------------------------------
    // Bearer Token Issue / Refresh / Logout Workflows
    // -----------------------------------------------------------------------

    pub fn bearer_issue(&self, username: &str, password: &str) -> BridgeResult<(String, String)> {
        let engine = self.require_engine()?;
        let uname = UserName::parse(username)
            .map_err(|_| (MandrillStatus::Unauthorized, "invalid username"))?;
        let login_eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            login(LoginInput {
                user_name: uname.to_string(),
                password: password.to_owned(),
                persistent: false,
                lockout_on_failure: engine.policy.lockout.on_failure,
            }),
        };
        let outcome = self.run_sync(&login_eff, "identity bearer_issue login failed")?;
        let actor = match outcome {
            LoginOutcome::Completed { actor, .. } => {
                record_identity_login_metric_sync(&self.env, "succeeded", "bearer_issue");
                actor
            }
            LoginOutcome::Pending(_) => {
                record_identity_login_metric_sync(
                    &self.env,
                    "pending_mfa",
                    "requires_two_factor",
                );
                return Err((
                    MandrillStatus::RequiresTwoFactor,
                    "bearer_issue requires two-factor authentication",
                ));
            }
            LoginOutcome::Rejected(_) => {
                let rt_env = Arc::clone(&self.env);
                let engine_ref = Arc::clone(&engine);
                let subject_for_log = uname.to_string();
                let rej_eff = effect_try_future! {
                    once;
                    body: move |_cancel| async move {
                        record_rejected_login_telemetry(&rt_env, &engine_ref, &subject_for_log).await;
                        Ok::<(), MandrillStatus>(())
                    },
                    on_error: core::convert::identity,
                };
                let _ = self.run_sync(&rej_eff, "identity bearer_issue rejected telemetry");
                return Err((MandrillStatus::Unauthorized, "invalid bearer credentials"));
            }
        };
        let issue_eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once(actor),
            native |native, actor, authority, policies| {
                let _ = validate_invocation_policies(&authority, &policies)?;
                let user = authority.revalidate(&actor).await?;
                let tokens = issue_bearer_tokens(policies.token_provider()?, &user)
                    .await
                    .map_err(IdentityError::Bearer)?;
                let digest = refresh_token_hash(tokens.refresh_token())
                    .map_err(IdentityError::Bearer)?;
                authority.revalidate(&actor).await?;
                check_identity_result(
                    native
                        .inner
                        .sign_in
                        .user_manager()
                        .set_authentication_token(
                            &user,
                            bearer_login_provider(),
                            refresh_token_name(),
                            Some(digest),
                        )
                        .await,
                )?;
                Ok((
                    tokens.access_token().to_owned(),
                    tokens.refresh_token().to_owned(),
                ))
            },
        };
        drop(engine);
        self.run_sync(&issue_eff, "identity bearer_issue failed")
    }

    pub fn bearer_refresh(&self, refresh_token: &str) -> BridgeResult<(String, String)> {
        let engine = self.require_engine()?;
        let tok_owned = refresh_token.to_owned();
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once(tok_owned),
            native |native, token, authority, policies| {
                let _ = validate_invocation_policies(&authority, &policies)?;
                let (completed, expected) = CompletedAuthentication::verify_refresh(
                    native.inner.sign_in.user_manager(),
                    policies.token_provider()?,
                    &token,
                )
                .await
                .map_err(IdentityError::Native)?
                .ok_or(IdentityError::Unauthorized)?;
                let actor = authority.from_completed(&completed).await?;
                let tokens = issue_bearer_tokens(policies.token_provider()?, completed.user())
                    .await
                    .map_err(IdentityError::Bearer)?;
                let replacement = refresh_token_hash(tokens.refresh_token())
                    .map_err(IdentityError::Bearer)?;
                authority.revalidate(&actor).await?;
                let swapped = native
                    .inner
                    .sign_in
                    .user_manager()
                    .replace_authentication_token_if_matches(
                        completed.user(),
                        &bearer_login_provider(),
                        &refresh_token_name(),
                        &expected,
                        replacement,
                    )
                    .await
                    .map_err(IdentityError::Native)?;
                if !swapped {
                    return Err(IdentityError::Unauthorized);
                }
                Ok((
                    tokens.access_token().to_owned(),
                    tokens.refresh_token().to_owned(),
                ))
            },
        };
        drop(engine);
        self.run_sync(&eff, "identity bearer_refresh failed")
    }

    pub fn bearer_logout(&self, refresh_token: &str) -> BridgeResult<()> {
        let engine = self.require_engine()?;
        let tok_owned = refresh_token.to_owned();
        let verify_eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once(tok_owned),
            native |native, token, authority, policies| {
                let _ = validate_invocation_policies(&authority, &policies)?;
                let (completed, _expected) = CompletedAuthentication::verify_refresh(
                    native.inner.sign_in.user_manager(),
                    policies.token_provider()?,
                    &token,
                )
                .await
                .map_err(IdentityError::Native)?
                .ok_or(IdentityError::Unauthorized)?;
                authority.from_completed(&completed).await
            },
        };
        let actor = self.run_sync(&verify_eff, "identity bearer_logout verify failed")?;
        let actor_id = actor.user_id().to_string();
        let logout_eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            logout_bearer(actor),
        };
        drop(engine);
        self.run_sync(&logout_eff, "identity bearer_logout failed")?;
        log_identity_session_revoked_sync(&self.env, "bearer", &actor_id, "bearer_logout");
        Ok(())
    }

    // -----------------------------------------------------------------------
    // GDPR Personal Data Job Workflow (`workflows::personal_data_job`)
    // -----------------------------------------------------------------------

    pub fn personal_data_job(&self, cookie_header: &str) -> BridgeResult<String> {
        let (engine, actor) = self.authenticate_cookie_for_workflow(cookie_header)?;
        let export_actor = actor.clone();
        let collect_eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once(export_actor),
            native |native, actor, authority, policies| {
                let _ = validate_invocation_policies(&authority, &policies)?;
                let user = authority.revalidate(&actor).await?;
                let roles = native
                    .inner
                    .sign_in
                    .user_manager()
                    .get_roles(&user)
                    .await
                    .map_err(IdentityError::Native)?;
                let claims = native
                    .inner
                    .sign_in
                    .user_manager()
                    .get_claims(&user)
                    .await
                    .map_err(IdentityError::Native)?;
                let logins = native
                    .inner
                    .sign_in
                    .user_manager()
                    .get_logins(&user)
                    .await
                    .map_err(IdentityError::Native)?;
                Ok((user, roles, claims, logins))
            },
        };
        let (user, roles, claims, logins) =
            self.run_sync(&collect_eff, "identity personal_data collect failed")?;
        let export_json = encode_personal_data_json(&user, &roles, &claims, &logins)?;
        let job_id = UserId::new().as_uuid();
        let owner_str = user.id().to_string();
        let accept_eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_capability_once((owner_str, job_id, export_json)),
            native |storage, _native, (owner, id, json), authority, policies| {
                let _ = validate_invocation_policies(&authority, &policies)?;
                let _ = storage
                    .jobs()?
                    .accept(&owner, id, None, PersonalDataJobDoc { export_json: json })
                    .await
                    .map_err(|r| IdentityError::Record(Box::new(r)))?;
                Ok(())
            },
        };
        let eng_read = Arc::clone(&engine);
        let read_bound = effect! {
            bind;
            storage: &engine.backing.construction,
            program: accept_eff,
            body: move |()| {
                identity! {
                    identity: &eng_read.definition,
                    storage: &eng_read.backing.construction,
                    personal_data_job(actor.clone(), job_id),
                }
            },
        };
        drop(engine);
        let doc = self
            .run_sync(&read_bound, "identity personal_data_job failed")?
            .ok_or((MandrillStatus::NotFound, "personal data export job not found"))?;
        Ok(doc.value.export_json)
    }

    // -----------------------------------------------------------------------
    // Preferences, Atomic Account Snapshots, Deletion, & Durable Requests
    // -----------------------------------------------------------------------

    pub fn preferences_get(
        &self,
        cookie_header: &str,
        key_uuid: &str,
    ) -> BridgeResult<(String, String)> {
        let key = UserId::parse(key_uuid.trim())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid preference key UUID"))?
            .as_uuid();
        let (engine, actor) = self.authenticate_cookie_for_workflow(cookie_header)?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            preferences(actor, key),
        };
        drop(engine);
        let doc = self
            .run_sync(&eff, "identity preferences_get failed")?
            .ok_or((MandrillStatus::NotFound, "preference record not found"))?;
        Ok((doc.revision.to_string(), doc.value.payload_json))
    }

    pub fn preferences_put(&self, req: &PreferencePutRequest<'_>) -> BridgeResult<String> {
        let key = UserId::parse(req.key_uuid.trim())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid preference key UUID"))?
            .as_uuid();
        let expected = if req.expected_rev.trim().is_empty() {
            None
        } else {
            Some(
                UserId::parse(req.expected_rev.trim())
                    .map_err(|_| (MandrillStatus::InvalidArg, "invalid expected_rev UUID"))?
                    .as_uuid(),
            )
        };
        let expires_at = parse_optional_unix_expiry(req.expires_at_unix)?;
        let _ = parse_json_value(req.payload_json, 32)
            .map_err(|_| (MandrillStatus::InvalidArg, "preference payload must be valid JSON"))?;
        let (engine, actor) = self.authenticate_cookie_for_workflow(req.cookie_header)?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            update_preferences(
                actor,
                key,
                expected,
                expires_at,
                PreferenceDoc {
                    payload_json: req.payload_json.to_owned(),
                },
            ),
        };
        drop(engine);
        let rev = self.run_sync(&eff, "identity preferences_put failed")?;
        Ok(rev.to_string())
    }

    pub fn account_snapshot(&self, cookie_header: &str) -> BridgeResult<(i64, String)> {
        let (engine, actor) = self.authenticate_cookie_for_workflow(cookie_header)?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            account_snapshot(actor),
        };
        drop(engine);
        let versioned = self
            .run_sync(&eff, "identity account_snapshot failed")?
            .ok_or((MandrillStatus::NotFound, "account snapshot not found"))?;
        let summary_json = encode_account_snapshot_summary_json(&versioned.snapshot)?;
        Ok((versioned.revision.value(), summary_json))
    }

    pub fn mutate_account_snapshot(&self, req: &AccountSnapshotMutation<'_>) -> BridgeResult<i64> {
        if req.lockout_mode > 2 {
            return Err((
                MandrillStatus::InvalidArg,
                "invalid lockout_mode (0=unchanged, 1=enable, 2=disable)",
            ));
        }
        let phone = if !req.clear_phone && !req.phone_number.trim().is_empty() {
            Some(
                PhoneNumber::parse(req.phone_number.trim())
                    .map_err(|_| (MandrillStatus::InvalidArg, "invalid phone number"))?,
            )
        } else {
            None
        };
        if req.expected_revision >= 0 {
            let (current_rev, _) = self.account_snapshot(req.cookie_header)?;
            if current_rev != req.expected_revision {
                return Err((MandrillStatus::Conflict, "account snapshot revision mismatch"));
            }
        }
        let (engine, _sid, recent) = self.take_recent_grant_for_cookie(req.cookie_header)?;
        let input = SnapshotTransformInput {
            phone,
            clear_phone: req.clear_phone,
            lockout_mode: req.lockout_mode,
            reset_access_failed: req.reset_access_failed,
        };
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            mutate_account_snapshot(recent, input),
            transform |_native, mut snapshot, input| {
                let AccountState::Plain(user_box) = snapshot.user else {
                    return Err(IdentityError::Configuration(
                        "protected account snapshot mutation requires protected codec",
                    ));
                };
                let mut user = *user_box;
                if input.clear_phone {
                    user = user.with_phone_number(None);
                } else if let Some(phone_val) = input.phone {
                    user = user.with_phone_number(Some(phone_val));
                }
                match input.lockout_mode {
                    1 => user = user.with_lockout_enabled(true),
                    2 => user = user.with_lockout_enabled(false),
                    _ => {}
                }
                if input.reset_access_failed {
                    user = user.with_access_failed_count(0);
                }
                snapshot.user = AccountState::Plain(Box::new(user));
                Ok(snapshot)
            },
        };
        drop(engine);
        let rev = self.run_sync(&eff, "identity mutate_account_snapshot failed")?;
        Ok(rev.value())
    }

    pub fn delete_account(&self, cookie_header: &str) -> BridgeResult<()> {
        let (engine, sid, recent) = self.take_recent_grant_for_cookie(cookie_header)?;
        let actor_id =
            unprotect_session_from_header(&engine.protector, &engine.policy, cookie_header)
                .map_or_else(|_| String::new(), |e| e.user_id);
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            delete_account(recent),
        };
        drop(engine);
        self.run_sync(&eff, "identity delete_account failed")?;
        log_identity_session_revoked_sync(&self.env, &sid, &actor_id, "account_deleted");
        Ok(())
    }

    pub fn deliver_request(&self, req: &DurableRequestInput<'_>) -> BridgeResult<(String, String)> {
        let started = Instant::now();
        let (id, expires_at, doc) = parse_durable_request(req)?;
        let kind_label = doc.kind.clone();
        let (engine, actor) = self.authenticate_cookie_for_workflow(req.cookie_header)?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            deliver(actor, id.as_uuid(), expires_at, doc),
            transport |accepted| {
                Ok((accepted.id.to_string(), accepted.revision.to_string()))
            },
        };
        drop(engine);
        let res = self.run_sync(&eff, "identity deliver failed");
        if let Err((st, _)) = res {
            let dur_ms = started.elapsed().as_secs_f64() * 1_000.0;
            log_identity_delivery_failed_sync(&self.env, &kind_label, st, dur_ms);
        }
        res
    }

    pub fn notify_request(&self, req: &DurableRequestInput<'_>) -> BridgeResult<(String, String)> {
        let started = Instant::now();
        let (id, expires_at, doc) = parse_durable_request(req)?;
        let kind_label = doc.kind.clone();
        let (engine, actor) = self.authenticate_cookie_for_workflow(req.cookie_header)?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            notify(actor, id.as_uuid(), expires_at, doc),
            dispatch |accepted| {
                Ok((accepted.id.to_string(), accepted.revision.to_string()))
            },
        };
        drop(engine);
        let res = self.run_sync(&eff, "identity notify failed");
        if let Err((st, _)) = res {
            let dur_ms = started.elapsed().as_secs_f64() * 1_000.0;
            log_identity_delivery_failed_sync(&self.env, &kind_label, st, dur_ms);
        }
        res
    }

    pub fn request_personal_data_job(
        &self,
        req: &DurableRequestInput<'_>,
    ) -> BridgeResult<(String, String)> {
        let started = Instant::now();
        let id = parse_optional_uuid_or_new(req.request_id, "invalid personal_data_job UUID")?;
        let expires_at = parse_optional_ttl_expiry(req.ttl_secs)?;
        let export_json = if req.payload_json.trim().is_empty() {
            String::from("{}")
        } else {
            let _ = parse_json_value(req.payload_json, 32)
                .map_err(|_| (MandrillStatus::InvalidArg, "job payload must be valid JSON"))?;
            req.payload_json.to_owned()
        };
        let (engine, _sid, recent) = self.take_recent_grant_for_cookie(req.cookie_header)?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            request_personal_data_job(
                recent,
                id.as_uuid(),
                expires_at,
                PersonalDataJobDoc { export_json },
            ),
            accept |accepted| {
                Ok((accepted.id.to_string(), accepted.revision.to_string()))
            },
        };
        drop(engine);
        let res = self.run_sync(&eff, "identity request_personal_data_job failed");
        if let Err((st, _)) = res {
            let dur_ms = started.elapsed().as_secs_f64() * 1_000.0;
            log_identity_delivery_failed_sync(&self.env, "personal_data_job", st, dur_ms);
        }
        res
    }

    // -----------------------------------------------------------------------
    // Server-Backed Browser Antiforgery & Pending Login Workflows
    // -----------------------------------------------------------------------

    pub fn browser_issue_antiforgery(
        &self,
        origin: &str,
        cookie_header: &str,
    ) -> BridgeResult<(String, String)> {
        let engine = self.require_engine()?;
        let headers = build_browser_headers(origin, cookie_header, "")?;
        let issue_eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            issue_antiforgery(headers),
        };
        let parse_eff = effect! {
            bind;
            storage: &engine.backing.construction,
            program: issue_eff,
            body: move |resp| {
                effect_try_future! {
                    once;
                    body: move |_cancel| async move {
                        let status = resp.status();
                        if !status.is_success() {
                            return Err(map_http_status_to_mandrill(status));
                        }
                        let set_cookie = resp
                            .headers()
                            .get(server_http::header::SET_COOKIE)
                            .and_then(|v| v.to_str().ok())
                            .ok_or(MandrillStatus::InternalDefect)?
                            .to_owned();
                        let bytes = body_to_bytes(resp.into_body(), MAX_ANTIFORGERY_BODY_BYTES)
                            .await
                            .map_err(|_| MandrillStatus::IoError)?;
                        let text = core::str::from_utf8(&bytes)
                            .map_err(|_| MandrillStatus::InternalDefect)?;
                        let parsed = parse_json_value(text, 8)
                            .map_err(|_| MandrillStatus::InternalDefect)?;
                        let token = parsed
                            .get("token")
                            .and_then(JsonValue::as_str)
                            .ok_or(MandrillStatus::InternalDefect)?
                            .to_owned();
                        Ok((token, set_cookie))
                    },
                    on_error: core::convert::identity,
                }
            },
        };
        drop(engine);
        self.run_sync(&parse_eff, "identity browser_issue_antiforgery failed")
    }

    pub fn browser_retain_pending(
        &self,
        pending_token: &str,
        req: &BrowserPendingRequest<'_>,
    ) -> BridgeResult<()> {
        let engine = self.require_engine()?;
        let headers = build_browser_headers(req.origin, req.cookie_header, req.csrf_token)?;
        let pending = self.take_pending_login(pending_token)?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            retain_pending_browser(pending, headers),
        };
        drop(engine);
        self.run_sync(&eff, "identity browser_retain_pending failed")
    }

    pub fn browser_resume_pending(&self, req: &BrowserPendingRequest<'_>) -> BridgeResult<String> {
        let engine = self.require_engine()?;
        let headers = build_browser_headers(req.origin, req.cookie_header, req.csrf_token)?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            resume_pending_browser(headers),
        };
        drop(engine);
        let pending = self
            .run_sync(&eff, "identity browser_resume_pending failed")?
            .ok_or((MandrillStatus::NotFound, "no pending browser login retained"))?;
        self.retain_pending_login(pending)
    }

    // -----------------------------------------------------------------------
    // Server Stage Descriptors & Checks (`workflows::{cookie,bearer,antiforgery,authorization}_stage`)
    // -----------------------------------------------------------------------

    pub fn stage_check(&self, req: &IdentityStageCheckRequest<'_>) -> BridgeResult<bool> {
        let engine = self.require_engine()?;
        let server_req = build_stage_server_request(req)?;
        let (eff, ctx) = match req.stage_kind {
            0 => (
                identity! {
                    identity: &engine.definition,
                    storage: &engine.backing.construction,
                    cookie_stage(),
                }(server_req),
                "identity cookie_stage failed",
            ),
            1 => {
                let cap = parse_stage_header_cap(req.max_header_bytes)?;
                (
                    identity! {
                        identity: &engine.definition,
                        storage: &engine.backing.construction,
                        prepared_cookie_stage(cap),
                    }(server_req),
                    "identity prepared_cookie_stage failed",
                )
            }
            2 => (
                identity! {
                    identity: &engine.definition,
                    storage: &engine.backing.construction,
                    selected_bearer_stage(),
                }(server_req),
                "identity selected_bearer_stage failed",
            ),
            3 => {
                let cap = parse_stage_header_cap(req.max_header_bytes)?;
                (
                    identity! {
                        identity: &engine.definition,
                        storage: &engine.backing.construction,
                        prepared_bearer_stage(cap),
                    }(server_req),
                    "identity prepared_bearer_stage failed",
                )
            }
            4 => {
                self.install_stage_actor_if_present(&engine, &server_req, req)?;
                (
                    identity! {
                        identity: &engine.definition,
                        storage: &engine.backing.construction,
                        selected_antiforgery_stage(),
                    }(server_req),
                    "identity selected_antiforgery_stage failed",
                )
            }
            5 => return self.run_authorization_stage(engine, server_req, req),
            _ => {
                drop(engine);
                return Err((MandrillStatus::InvalidArg, "invalid identity stage_kind (0..=5)"));
            }
        };
        drop(engine);
        let res = self.run_sync(&eff, ctx);
        if req.stage_kind == 4 && matches!(res, Ok(false) | Err((MandrillStatus::Forbidden, _))) {
            log_identity_csrf_rejected_sync(
                &self.env,
                "antiforgery_stage_rejected",
                req.method,
            );
        }
        res
    }

    fn run_authorization_stage(
        &self,
        engine: Arc<IdentityEngine>,
        server_req: ServerRequest,
        req: &IdentityStageCheckRequest<'_>,
    ) -> BridgeResult<bool> {
        self.install_stage_actor_if_present(&engine, &server_req, req)?;
        let policy = parse_stage_authorization_policy(
            &engine.policy.permission_claim_type,
            req.required_policy,
        )?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            authorization_stage(policy),
        }(server_req);
        drop(engine);
        let res = self.run_sync(&eff, "identity authorization_stage failed");
        if let Err((MandrillStatus::Forbidden, _)) = res {
            log_identity_access_denied_sync(&self.env, "stage_authorization_denied", "");
        }
        res?;
        Ok(true)
    }

    fn install_stage_actor_if_present(
        &self,
        engine: &Arc<IdentityEngine>,
        server_req: &ServerRequest,
        req: &IdentityStageCheckRequest<'_>,
    ) -> BridgeResult<()> {
        if !req.authorization.trim().is_empty() {
            let cloned = server_req
                .try_clone()
                .map_err(|e| (map_memory_status(e), "stage request clone failed"))?;
            let stage = identity! {
                identity: &engine.definition,
                storage: &engine.backing.construction,
                selected_bearer_stage(),
            };
            let _ = self.run_sync(&stage(cloned), "stage bearer auth failed")?;
            return Ok(());
        }
        if !req.cookie.trim().is_empty() {
            let cloned = server_req
                .try_clone()
                .map_err(|e| (map_memory_status(e), "stage request clone failed"))?;
            let stage = identity! {
                identity: &engine.definition,
                storage: &engine.backing.construction,
                cookie_stage(),
            };
            if self.run_sync(&stage(cloned), "stage native cookie auth failed")? {
                return Ok(());
            }
            let auth_eff = authenticate_cookie_session_effect(
                Arc::clone(&self.env),
                Arc::clone(engine),
                req.cookie.to_owned(),
            );
            if let Ok((actor, _session)) =
                self.run_sync(&auth_eff, "stage session cookie auth failed")
            {
                server_req.insert_extension(actor);
            }
        }
        Ok(())
    }

    // -----------------------------------------------------------------------
    // Scoped Admin Pagination (`workflows::accounts_page` / `roles_page`)
    // -----------------------------------------------------------------------

    pub fn accounts_page_scoped(
        &self,
        actor_cookie: &str,
        after_cursor: &str,
        limit: u32,
        required_perm: &str,
    ) -> BridgeResult<Vec<u8>> {
        if limit == 0 || limit > MAX_SCOPED_PAGE_LIMIT {
            return Err((MandrillStatus::InvalidArg, "scoped page limit must be in 1..=200"));
        }
        let mut cursor = if after_cursor.trim().is_empty() {
            None
        } else {
            Some(
                UserId::parse(after_cursor.trim())
                    .map_err(|_| (MandrillStatus::InvalidArg, "invalid after_cursor user_id"))?,
            )
        };
        let (engine, actor) = self.authenticate_cookie_for_workflow(actor_cookie)?;
        let perm_owned = required_perm.trim().to_owned();
        let mut collected: Vec<AccountView> = Vec::new();
        let mut remaining = limit;
        let mut final_next: Option<UserId> = None;

        while remaining > 0 {
            let chunk = remaining.min(NATIVE_PAGE_CHUNK);
            let chunk_u16 = u16::try_from(chunk)
                .ok()
                .and_then(NonZeroU16::new)
                .ok_or((MandrillStatus::InvalidArg, "invalid page chunk"))?;
            let page = self.fetch_accounts_page_chunk(
                &engine,
                actor.clone(),
                cursor,
                chunk_u16,
                &perm_owned,
            )?;
            let next = page.next;
            collected.extend(page.accounts);
            final_next = next;
            remaining = remaining.saturating_sub(chunk);
            match next {
                Some(n) if remaining > 0 => cursor = Some(n),
                Some(_) | None => break,
            }
        }
        Ok(pack_accounts_page(&collected, final_next))
    }

    pub fn roles_page_scoped(
        &self,
        actor_cookie: &str,
        after_cursor: &str,
        limit: u32,
        required_perm: &str,
    ) -> BridgeResult<Vec<u8>> {
        if limit == 0 || limit > MAX_SCOPED_PAGE_LIMIT {
            return Err((MandrillStatus::InvalidArg, "scoped page limit must be in 1..=200"));
        }
        let mut cursor = if after_cursor.trim().is_empty() {
            None
        } else {
            Some(
                RoleId::parse(after_cursor.trim())
                    .map_err(|_| (MandrillStatus::InvalidArg, "invalid after_cursor role_id"))?,
            )
        };
        let (engine, actor) = self.authenticate_cookie_for_workflow(actor_cookie)?;
        let perm_owned = required_perm.trim().to_owned();
        let mut collected: Vec<RoleView> = Vec::new();
        let mut remaining = limit;
        let mut final_next: Option<RoleId> = None;

        while remaining > 0 {
            let chunk = remaining.min(NATIVE_PAGE_CHUNK);
            let chunk_u16 = u16::try_from(chunk)
                .ok()
                .and_then(NonZeroU16::new)
                .ok_or((MandrillStatus::InvalidArg, "invalid page chunk"))?;
            let page = self.fetch_roles_page_chunk(
                &engine,
                actor.clone(),
                cursor,
                chunk_u16,
                &perm_owned,
            )?;
            let next = page.next;
            collected.extend(page.roles);
            final_next = next;
            remaining = remaining.saturating_sub(chunk);
            match next {
                Some(n) if remaining > 0 => cursor = Some(n),
                Some(_) | None => break,
            }
        }
        Ok(pack_roles_page(&collected, final_next))
    }

    // -----------------------------------------------------------------------
    // UI Page Rendering (`EffectHtmlIdentityUiRenderer` over `effect_html`)
    // -----------------------------------------------------------------------

    pub fn render_ui_page(
        &self,
        memory: &PreparedMemory<'static>,
        page_kind: u32,
        csrf_token: &str,
        message: &str,
    ) -> BridgeResult<Vec<u8>> {
        let _ = self.require_engine()?;
        let page = map_ui_page(page_kind)?;
        let ui_region = RegionId::named("mandrill.identity.ui");
        let page_cap = Bytes::new(UI_PAGE_CAPACITY_BYTES);
        let demand = HtmlRenderDemand::exact_fit(page_cap)
            .map_err(|e| (map_memory_status(e), "identity UI demand overflow"))?;
        let ui_mem = prepare_subregion_exact_bytes(
            memory,
            REGION_IDENTITY,
            ui_region,
            demand.partition_bytes.get(),
            demand.required_alignment,
            MemoryPolicy::BoundedAllocation,
            "identity UI memory prepare failed",
        )?
        .seal();

        let mut cfg = EffectHtmlIdentityUiConfig::new(ui_mem, ui_region, page_cap, "en");
        if !csrf_token.is_empty() {
            let csrf_owned = Arc::<str>::from(csrf_token);
            cfg = cfg.with_head(SharedHtml::from_fn(move |writer| {
                let tok = csrf_owned.as_ref();
                writer.emit(&html! { meta name="csrf-token" content=(tok); });
            }));
        }
        let renderer = EffectHtmlIdentityUiRenderer::new(cfg);
        let query = IdentityUiQuery {
            message: (!message.is_empty()).then(|| message.to_owned()),
            ..IdentityUiQuery::default()
        };
        let buffer = render_to_buffer(
            renderer.config().memory.as_ref(),
            ui_region,
            renderer.page_node(page, &query),
            page_cap,
        )
        .map_err(|_| (MandrillStatus::MemoryUnderbudget, "identity UI render failed"))?;
        let bytes = buffer.as_slice().to_vec();
        drop(buffer);
        drop(renderer);
        Ok(bytes)
    }

    // -----------------------------------------------------------------------
    // Shared Internal Workflow Helpers
    // -----------------------------------------------------------------------

    fn authenticate_cookie_for_workflow(
        &self,
        cookie_header: &str,
    ) -> BridgeResult<(Arc<IdentityEngine>, SelfGrant)> {
        let engine = self.require_engine()?;
        let auth_eff = authenticate_cookie_session_effect(
            Arc::clone(&self.env),
            Arc::clone(&engine),
            cookie_header.to_owned(),
        );
        let actor_eff = effect_map! {
            program: auth_eff,
            map: |(actor, _session)| actor,
        };
        let actor = self.run_sync(&actor_eff, "identity cookie authentication failed")?;
        Ok((engine, actor))
    }

    fn complete_step_up_to_cookie(
        self: &Arc<Self>,
        engine: Arc<IdentityEngine>,
        login_eff: effect::Effect<
            effect_server_identity::definition::LoginOutcome,
            MandrillStatus,
            crate::runtime::MandrillRuntimeEnv,
        >,
        context: &'static str,
    ) -> BridgeResult<String> {
        let state = Arc::clone(self);
        let eng_for_body = Arc::clone(&engine);
        let bound = effect! {
            bind;
            storage: &engine.backing.construction,
            program: login_eff,
            body: move |outcome| {
                finish_login_outcome_effect(&state, Arc::clone(&eng_for_body), outcome, String::new())
            },
        };
        drop(engine);
        let (status, outcome) = self.run_sync(&bound, context)?;
        if status == MandrillStatus::RequiresTwoFactor {
            let _ = self.store_sync_auth_ctx(outcome);
            return Err((MandrillStatus::RequiresTwoFactor, "additional factor required"));
        }
        outcome
            .set_cookie
            .ok_or((MandrillStatus::Unauthorized, "login produced no session cookie"))
    }

    fn fetch_accounts_page_chunk(
        &self,
        engine: &Arc<IdentityEngine>,
        actor: SelfGrant,
        after: Option<UserId>,
        limit: NonZeroU16,
        required_perm: &str,
    ) -> BridgeResult<effect_server_identity::workflows::AccountViewPage> {
        let scope = self.authorize_collection_scope(
            engine,
            actor,
            CollectionScopeSpec {
                action: "accounts.read",
                resource: "accounts",
                required_perm,
                target: PermissionTarget::Accounts,
                operation: PermissionOperation::AccountsRead,
            },
        )?;
        let b_dec = engine.backend.clone();
        let c_dec = engine.claims_options.clone();
        let claim_type_dec = engine.policy.permission_claim_type.clone();
        let perm_val_dec = required_perm.to_owned();
        let decide_fn = move |actor_id: UserId, _a: Arc<str>, _r: Arc<str>| {
            let b = b_dec.clone();
            let c = c_dec.clone();
            let claim_type = claim_type_dec.clone();
            let perm_val = perm_val_dec.clone();
            async move {
                let policy = collection_access_policy(&claim_type, &perm_val);
                let expires_at = OffsetDateTime::now_utc() + Duration::seconds(300);
                evaluate_actor_decision(
                    &b,
                    actor_id,
                    &policy,
                    &c,
                    PermissionTarget::Accounts,
                    PermissionOperation::AccountsRead,
                    expires_at,
                )
                .await
            }
        };
        let b_allow = engine.backend.clone();
        let c_allow = engine.claims_options.clone();
        let claim_type_allow = engine.policy.permission_claim_type.clone();
        let perm_val_allow = required_perm.to_owned();
        let allow_fn = move |actor_id: UserId, target_id: UserId| {
            let b = b_allow.clone();
            let c = c_allow.clone();
            let claim_type = claim_type_allow.clone();
            let perm_val = perm_val_allow.clone();
            async move {
                if actor_id == target_id || perm_val.is_empty() {
                    return Ok(true);
                }
                let pol = RoleClaimAuthorizationPolicy::require_claim(claim_type, perm_val);
                evaluate_actor_policy(&b, actor_id, &pol, &c).await
            }
        };
        let page_eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            accounts_page(scope, after, limit),
            decide: decide_fn,
            allow: allow_fn,
        };
        self.run_sync(&page_eff, "identity accounts_page_scoped failed")
    }

    fn fetch_roles_page_chunk(
        &self,
        engine: &Arc<IdentityEngine>,
        actor: SelfGrant,
        after: Option<RoleId>,
        limit: NonZeroU16,
        required_perm: &str,
    ) -> BridgeResult<effect_server_identity::workflows::RoleViewPage> {
        let scope = self.authorize_collection_scope(
            engine,
            actor,
            CollectionScopeSpec {
                action: "roles.read",
                resource: "roles",
                required_perm,
                target: PermissionTarget::Roles,
                operation: PermissionOperation::RolesRead,
            },
        )?;
        let b_dec = engine.backend.clone();
        let c_dec = engine.claims_options.clone();
        let claim_type_dec = engine.policy.permission_claim_type.clone();
        let perm_val_dec = required_perm.to_owned();
        let decide_fn = move |actor_id: UserId, _a: Arc<str>, _r: Arc<str>| {
            let b = b_dec.clone();
            let c = c_dec.clone();
            let claim_type = claim_type_dec.clone();
            let perm_val = perm_val_dec.clone();
            async move {
                let policy = collection_access_policy(&claim_type, &perm_val);
                let expires_at = OffsetDateTime::now_utc() + Duration::seconds(300);
                evaluate_actor_decision(
                    &b,
                    actor_id,
                    &policy,
                    &c,
                    PermissionTarget::Roles,
                    PermissionOperation::RolesRead,
                    expires_at,
                )
                .await
            }
        };
        let b_allow = engine.backend.clone();
        let c_allow = engine.claims_options.clone();
        let claim_type_allow = engine.policy.permission_claim_type.clone();
        let perm_val_allow = required_perm.to_owned();
        let allow_fn = move |actor_id: UserId, _role_id: RoleId| {
            let b = b_allow.clone();
            let c = c_allow.clone();
            let claim_type = claim_type_allow.clone();
            let perm_val = perm_val_allow.clone();
            async move {
                if perm_val.is_empty() {
                    return Ok(true);
                }
                let pol = RoleClaimAuthorizationPolicy::require_claim(claim_type, perm_val);
                evaluate_actor_policy(&b, actor_id, &pol, &c).await
            }
        };
        let page_eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            roles_page(scope, after, limit),
            decide: decide_fn,
            allow: allow_fn,
        };
        self.run_sync(&page_eff, "identity roles_page_scoped failed")
    }

    fn authorize_collection_scope(
        &self,
        engine: &Arc<IdentityEngine>,
        actor: SelfGrant,
        spec: CollectionScopeSpec<'_>,
    ) -> BridgeResult<effect_server_identity::authority::ScopeGrant> {
        let actor_id = actor.user_id().to_string();
        let scope_eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            authorize_once(AuthorizeScopeInput {
                actor,
                backend: engine.backend.clone(),
                claims: engine.claims_options.clone(),
                perm_claim_type: engine.policy.permission_claim_type.clone(),
                required_perm: spec.required_perm.to_owned(),
                action: spec.action,
                resource: spec.resource,
                target: spec.target,
                operation: spec.operation,
            }),
            authorize |input, authority, policies| {
                let _ = validate_invocation_policies(&authority, &policies)?;
                let AuthorizeScopeInput {
                    actor,
                    backend,
                    claims,
                    perm_claim_type,
                    required_perm,
                    action,
                    resource,
                    target,
                    operation,
                } = input;
                let perm = authority
                    .permission(
                        &actor,
                        Arc::from(action),
                        Arc::from(resource),
                        move |actor_id, _a, _r| async move {
                            let policy = collection_access_policy(&perm_claim_type, &required_perm);
                            let expires_at = OffsetDateTime::now_utc() + Duration::seconds(300);
                            evaluate_actor_decision(
                                &backend,
                                actor_id,
                                &policy,
                                &claims,
                                target,
                                operation,
                                expires_at,
                            )
                            .await
                        },
                    )
                    .await
                    .map_err(|e| {
                        if matches!(e, IdentityError::Unauthorized) {
                            IdentityError::Policy(StatusCode::FORBIDDEN)
                        } else {
                            e
                        }
                    })?;
                authority.scope(perm)
            },
        };
        let res = self.run_sync(&scope_eff, "collection scope authorization denied");
        if let Err((MandrillStatus::Forbidden, _)) = res {
            log_identity_access_denied_sync(&self.env, "scope_denied", &actor_id);
        }
        res
    }
}

struct AuthorizeScopeInput {
    actor: SelfGrant,
    backend: effect_server_identity::SqlxIdentityStore,
    claims: effect_server_identity::presets::ClaimsIdentityOptions,
    perm_claim_type: String,
    required_perm: String,
    action: &'static str,
    resource: &'static str,
    target: PermissionTarget,
    operation: PermissionOperation,
}

struct CollectionScopeSpec<'a> {
    action: &'static str,
    resource: &'static str,
    required_perm: &'a str,
    target: PermissionTarget,
    operation: PermissionOperation,
}

// ---------------------------------------------------------------------------
// Scoped Decision, Binary Packing, & Structured JSON Codecs
// ---------------------------------------------------------------------------

fn collection_access_policy(
    perm_claim_type: &str,
    required_perm: &str,
) -> RoleClaimAuthorizationPolicy {
    if required_perm.is_empty() {
        RoleClaimAuthorizationPolicy::require_authenticated_user()
    } else {
        RoleClaimAuthorizationPolicy::require_claim(
            perm_claim_type.to_owned(),
            required_perm.to_owned(),
        )
    }
}

fn pack_accounts_page(accounts: &[AccountView], next: Option<UserId>) -> Vec<u8> {
    let mut out = Vec::new();
    push_u32(&mut out, accounts.len());
    for acc in accounts {
        push_str(&mut out, &acc.id.to_string());
        push_str(&mut out, acc.user_name.as_deref().unwrap_or(""));
        push_str(&mut out, acc.email.as_deref().unwrap_or(""));
        out.push(u8::from(acc.email_confirmed));
        out.push(u8::from(acc.two_factor_enabled));
    }
    if let Some(n) = next {
        out.push(1);
        push_str(&mut out, &n.to_string());
    } else {
        out.push(0);
        push_str(&mut out, "");
    }
    out
}

fn pack_roles_page(roles: &[RoleView], next: Option<RoleId>) -> Vec<u8> {
    let mut out = Vec::new();
    push_u32(&mut out, roles.len());
    for role in roles {
        push_str(&mut out, &role.id.to_string());
        push_str(&mut out, role.name.as_deref().unwrap_or(""));
    }
    if let Some(n) = next {
        out.push(1);
        push_str(&mut out, &n.to_string());
    } else {
        out.push(0);
        push_str(&mut out, "");
    }
    out
}

fn json_opt_str_field(
    w: &mut JsonWriter,
    key: &str,
    val: Option<&str>,
) -> Result<(), SchemaIssue> {
    w.property(key)?;
    match val {
        Some(s) => w.string(s),
        None => w.null(),
    }
}

fn serialize_passkey_request_options(
    options: &PublicKeyCredentialRequestOptions,
) -> BridgeResult<String> {
    let timeout_ms = u64::try_from(options.timeout().as_millis()).unwrap_or(300_000);
    let challenge = base64_url_encode(options.challenge().as_bytes());
    build_json_string(|w| {
        w.begin_object()?;
        json_str_field(w, "challenge", &challenge)?;
        w.property("timeout")?;
        w.u64(timeout_ms)?;
        json_str_field(w, "rpId", options.relying_party_id())?;
        json_str_field(w, "userVerification", options.user_verification().as_str())?;
        w.property("allowCredentials")?;
        w.begin_array()?;
        for desc in options.allow_credentials() {
            let cred_id = base64_url_encode(desc.id().as_bytes());
            w.begin_object()?;
            json_str_field(w, "id", &cred_id)?;
            json_str_field(w, "type", "public-key")?;
            w.end_object()?;
        }
        w.end_array()?;
        w.end_object()
    })
}

fn parse_passkey_assertion_json(raw: &str) -> BridgeResult<PasskeyAssertionResponse> {
    let val = parse_json_value(raw, 16)
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid passkey assertion JSON"))?;
    let cred_b64 = val
        .get("credential_id")
        .or_else(|| val.get("id"))
        .and_then(JsonValue::as_str)
        .ok_or((MandrillStatus::InvalidArg, "missing credential_id in passkey assertion"))?;
    let client_b64 = val
        .get("client_data_json")
        .or_else(|| val.get("clientDataJSON"))
        .and_then(JsonValue::as_str)
        .ok_or((MandrillStatus::InvalidArg, "missing client_data_json in passkey assertion"))?;
    let auth_b64 = val
        .get("authenticator_data")
        .or_else(|| val.get("authenticatorData"))
        .and_then(JsonValue::as_str)
        .ok_or((MandrillStatus::InvalidArg, "missing authenticator_data in passkey assertion"))?;
    let sig_b64 = val
        .get("signature")
        .and_then(JsonValue::as_str)
        .ok_or((MandrillStatus::InvalidArg, "missing signature in passkey assertion"))?;
    let user_handle = match val
        .get("user_handle")
        .or_else(|| val.get("userHandle"))
        .and_then(JsonValue::as_str)
    {
        Some(h) if !h.is_empty() => Some(
            base64_url_decode(h)
                .map_err(|st| (st, "invalid base64url user_handle in passkey assertion"))?,
        ),
        Some(_) | None => None,
    };
    let cred_bytes = base64_url_decode(cred_b64)
        .map_err(|st| (st, "invalid base64url credential_id in passkey assertion"))?;
    let cred_id = PasskeyCredentialId::parse(cred_bytes)
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid PasskeyCredentialId"))?;
    let client_data = base64_url_decode(client_b64)
        .map_err(|st| (st, "invalid base64url client_data_json"))?;
    let auth_data = base64_url_decode(auth_b64)
        .map_err(|st| (st, "invalid base64url authenticator_data"))?;
    let signature =
        base64_url_decode(sig_b64).map_err(|st| (st, "invalid base64url signature"))?;
    Ok(PasskeyAssertionResponse::new(
        cred_id,
        client_data,
        auth_data,
        signature,
        user_handle,
    ))
}

fn serialize_passkey_creation_options(
    options: &PublicKeyCredentialCreationOptions,
) -> BridgeResult<String> {
    let timeout_ms = u64::try_from(options.timeout().as_millis()).unwrap_or(300_000);
    let challenge = base64_url_encode(options.challenge().as_bytes());
    let user_id = base64_url_encode(options.user().id());
    build_json_string(|w| {
        w.begin_object()?;
        json_str_field(w, "challenge", &challenge)?;
        w.property("timeout")?;
        w.u64(timeout_ms)?;
        w.property("rp")?;
        w.begin_object()?;
        json_str_field(w, "id", options.relying_party().id())?;
        json_str_field(w, "name", options.relying_party().name())?;
        w.end_object()?;
        w.property("user")?;
        w.begin_object()?;
        json_str_field(w, "id", &user_id)?;
        json_str_field(w, "name", options.user().name())?;
        json_str_field(w, "displayName", options.user().display_name())?;
        w.end_object()?;
        w.property("pubKeyCredParams")?;
        w.begin_array()?;
        for param in options.public_key_credential_parameters() {
            w.begin_object()?;
            json_str_field(w, "type", param.credential_type())?;
            w.property("alg")?;
            w.i64(i64::from(param.algorithm()))?;
            w.end_object()?;
        }
        w.end_array()?;
        w.property("excludeCredentials")?;
        w.begin_array()?;
        for desc in options.exclude_credentials() {
            let cred_id = base64_url_encode(desc.id().as_bytes());
            w.begin_object()?;
            json_str_field(w, "id", &cred_id)?;
            json_str_field(w, "type", desc.credential_type())?;
            w.end_object()?;
        }
        w.end_array()?;
        w.property("authenticatorSelection")?;
        w.begin_object()?;
        json_str_field(w, "residentKey", options.authenticator_selection().resident_key())?;
        json_bool_field(
            w,
            "requireResidentKey",
            options.authenticator_selection().require_resident_key(),
        )?;
        json_str_field(
            w,
            "userVerification",
            options.authenticator_selection().user_verification().as_str(),
        )?;
        w.end_object()?;
        json_str_field(w, "attestation", options.attestation())?;
        w.end_object()
    })
}

fn parse_passkey_registration_json(raw: &str) -> BridgeResult<PasskeyRegistrationResponse> {
    let val = parse_json_value(raw, 16)
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid passkey registration JSON"))?;
    let client_b64 = val
        .get("client_data_json")
        .or_else(|| val.get("clientDataJSON"))
        .and_then(JsonValue::as_str)
        .ok_or((
            MandrillStatus::InvalidArg,
            "missing client_data_json in passkey registration",
        ))?;
    let attest_b64 = val
        .get("attestation_object")
        .or_else(|| val.get("attestationObject"))
        .and_then(JsonValue::as_str)
        .ok_or((
            MandrillStatus::InvalidArg,
            "missing attestation_object in passkey registration",
        ))?;
    let client_data = base64_url_decode(client_b64)
        .map_err(|st| (st, "invalid base64url client_data_json"))?;
    let attestation = base64_url_decode(attest_b64)
        .map_err(|st| (st, "invalid base64url attestation_object"))?;
    let transports = match val.get("transports").and_then(JsonValue::as_array) {
        Some(items) => {
            let mut parsed = Vec::with_capacity(items.len());
            for item in items {
                let s = item
                    .as_str()
                    .ok_or((MandrillStatus::InvalidArg, "passkey transport must be string"))?;
                let tr = PasskeyTransport::parse(s)
                    .map_err(|_| (MandrillStatus::InvalidArg, "invalid passkey transport"))?;
                parsed.push(tr);
            }
            Some(parsed)
        }
        None => None,
    };
    Ok(PasskeyRegistrationResponse::new(
        client_data,
        attestation,
        transports,
    ))
}

fn parse_optional_uuid_or_new(
    raw: &str,
    err: &'static str,
) -> BridgeResult<effect_server_identity::native::identity::models::UserId> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        Ok(UserId::new())
    } else {
        UserId::parse(trimmed).map_err(|_| (MandrillStatus::InvalidArg, err))
    }
}

fn parse_optional_unix_expiry(unix_secs: i64) -> BridgeResult<Option<OffsetDateTime>> {
    if unix_secs == 0 {
        return Ok(None);
    }
    if unix_secs < 0 {
        return Err((MandrillStatus::InvalidArg, "expires_at_unix must be >= 0"));
    }
    OffsetDateTime::from_unix_timestamp(unix_secs)
        .map(Some)
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid expires_at_unix timestamp"))
}

fn parse_optional_ttl_expiry(ttl_secs: i64) -> BridgeResult<Option<OffsetDateTime>> {
    if ttl_secs == 0 {
        return Ok(None);
    }
    if ttl_secs < 0 {
        return Err((MandrillStatus::InvalidArg, "ttl_secs must be >= 0"));
    }
    OffsetDateTime::now_utc()
        .checked_add(Duration::seconds(ttl_secs))
        .map(Some)
        .ok_or((MandrillStatus::InvalidArg, "ttl_secs expiry overflow"))
}

fn parse_durable_request(
    req: &DurableRequestInput<'_>,
) -> BridgeResult<(
    effect_server_identity::native::identity::models::UserId,
    Option<OffsetDateTime>,
    DurableRequestDoc,
)> {
    let id = parse_optional_uuid_or_new(req.request_id, "invalid durable request UUID")?;
    let expires_at = parse_optional_ttl_expiry(req.ttl_secs)?;
    let kind = req.kind.trim();
    if kind.is_empty() || kind.len() > 128 {
        return Err((MandrillStatus::InvalidArg, "durable request kind must be 1..=128 bytes"));
    }
    let payload_json = if req.payload_json.trim().is_empty() {
        String::from("{}")
    } else {
        let _ = parse_json_value(req.payload_json, 32)
            .map_err(|_| (MandrillStatus::InvalidArg, "durable payload must be valid JSON"))?;
        req.payload_json.to_owned()
    };
    Ok((
        id,
        expires_at,
        DurableRequestDoc {
            kind: kind.to_owned(),
            payload_json,
        },
    ))
}

fn encode_account_snapshot_summary_json(snapshot: &StoredAccountSnapshot) -> BridgeResult<String> {
    let user = snapshot.user.metadata();
    let is_protected = matches!(snapshot.user, AccountState::Protected(_));
    let mut uid_buf = StackFmt::<64>::new();
    let _ = memory_write! {
        into: uid_buf,
        format: format_args!("{}", user.id()),
    };
    build_json_string(|w| {
        w.begin_object()?;
        json_str_field(w, "user_id", uid_buf.as_str())?;
        json_opt_str_field(w, "user_name", user.user_name().map(UserName::as_str))?;
        json_opt_str_field(w, "email", user.email().map(EmailAddress::as_str))?;
        json_bool_field(w, "email_confirmed", user.email_confirmed())?;
        json_opt_str_field(w, "phone_number", user.phone_number().map(PhoneNumber::as_str))?;
        json_bool_field(w, "phone_number_confirmed", user.phone_number_confirmed())?;
        json_bool_field(w, "two_factor_enabled", user.two_factor_enabled())?;
        json_bool_field(w, "lockout_enabled", user.lockout_enabled())?;
        json_bool_field(w, "is_protected", is_protected)?;
        w.property("access_failed_count")?;
        w.u64(u64::from(user.access_failed_count()))?;
        w.property("role_count")?;
        w.u64(u64::try_from(snapshot.roles.len()).unwrap_or(0))?;
        w.property("claim_count")?;
        w.u64(u64::try_from(snapshot.claims.len()).unwrap_or(0))?;
        w.property("login_count")?;
        w.u64(u64::try_from(snapshot.logins.len()).unwrap_or(0))?;
        w.property("token_count")?;
        w.u64(u64::try_from(snapshot.tokens.len()).unwrap_or(0))?;
        w.property("recovery_hash_count")?;
        w.u64(u64::try_from(snapshot.recovery_hashes.len()).unwrap_or(0))?;
        w.property("passkey_count")?;
        w.u64(u64::try_from(snapshot.passkeys.len()).unwrap_or(0))?;
        w.end_object()
    })
}

fn build_browser_headers(
    origin: &str,
    cookie_header: &str,
    csrf_token: &str,
) -> BridgeResult<HeaderMap> {
    let mut headers = HeaderMap::new();
    if !origin.trim().is_empty() {
        let hv = HeaderValue::from_str(origin.trim())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid browser origin header"))?;
        let _ = headers.insert(server_http::header::ORIGIN, hv);
    }
    if !cookie_header.trim().is_empty() {
        let hv = HeaderValue::from_str(cookie_header.trim())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid browser cookie header"))?;
        let _ = headers.insert(server_http::header::COOKIE, hv);
    }
    if !csrf_token.trim().is_empty() {
        let hv = HeaderValue::from_str(csrf_token.trim())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid browser csrf header"))?;
        let _ = headers.insert(HeaderName::from_static("x-identity-csrf"), hv);
    }
    Ok(headers)
}

fn build_stage_server_request(req: &IdentityStageCheckRequest<'_>) -> BridgeResult<ServerRequest> {
    let method_str = if req.method.trim().is_empty() {
        "GET"
    } else {
        req.method.trim()
    };
    let method = Method::from_bytes(method_str.as_bytes())
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid HTTP method for identity stage"))?;
    let uri = if req.uri.trim().is_empty() {
        "/"
    } else {
        req.uri.trim()
    };
    let mut builder = server_http::Request::builder().method(method).uri(uri);
    if !req.origin.trim().is_empty() {
        let hv = HeaderValue::from_str(req.origin.trim())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid stage origin header"))?;
        builder = builder.header(server_http::header::ORIGIN, hv);
    }
    if !req.cookie.trim().is_empty() {
        let hv = HeaderValue::from_str(req.cookie.trim())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid stage cookie header"))?;
        builder = builder.header(server_http::header::COOKIE, hv);
    }
    if !req.authorization.trim().is_empty() {
        let hv = HeaderValue::from_str(req.authorization.trim())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid stage authorization header"))?;
        builder = builder.header(server_http::header::AUTHORIZATION, hv);
    }
    if !req.csrf.trim().is_empty() {
        let hv = HeaderValue::from_str(req.csrf.trim())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid stage csrf header"))?;
        builder = builder.header(HeaderName::from_static("x-identity-csrf"), hv);
    }
    let http_req = builder
        .body(ServerBody::empty())
        .map_err(|_| (MandrillStatus::InvalidArg, "failed building identity stage request"))?;
    let cancel = Cancellation::try_new()
        .map_err(|e| (map_memory_status(e), "identity stage cancellation failed"))?;
    ServerRequest::from_native(http_req, cancel)
        .map_err(|_| (MandrillStatus::InternalDefect, "identity stage Request wrap failed"))
}

fn parse_stage_authorization_policy(
    perm_claim_type: &str,
    required_policy: &str,
) -> BridgeResult<RoleClaimAuthorizationPolicy> {
    let trimmed = required_policy.trim();
    if trimmed.is_empty() {
        return Ok(RoleClaimAuthorizationPolicy::require_authenticated_user());
    }
    if let Some(role) = trimmed.strip_prefix("role:") {
        let r = role.trim();
        if r.is_empty() {
            return Err((MandrillStatus::InvalidArg, "empty role: authorization requirement"));
        }
        return Ok(RoleClaimAuthorizationPolicy::require_role(r.to_owned()));
    }
    if let Some(claim_spec) = trimmed.strip_prefix("claim:") {
        let Some((ct, cv)) = claim_spec.split_once('=') else {
            return Err((
                MandrillStatus::InvalidArg,
                "claim: authorization policy requires claim:<type>=<value>",
            ));
        };
        if ct.trim().is_empty() || cv.trim().is_empty() {
            return Err((MandrillStatus::InvalidArg, "empty claim type or value"));
        }
        return Ok(RoleClaimAuthorizationPolicy::require_claim(
            ct.trim().to_owned(),
            cv.trim().to_owned(),
        ));
    }
    Ok(RoleClaimAuthorizationPolicy::require_claim(
        perm_claim_type.to_owned(),
        trimmed.to_owned(),
    ))
}

fn parse_stage_header_cap(max_header_bytes: usize) -> BridgeResult<NonZeroUsize> {
    NonZeroUsize::new(max_header_bytes).ok_or((
        MandrillStatus::InvalidConfig,
        "prepared identity stage max_header_bytes must be > 0",
    ))
}

const fn map_http_status_to_mandrill(status: StatusCode) -> MandrillStatus {
    match status {
        StatusCode::BAD_REQUEST => MandrillStatus::InvalidArg,
        StatusCode::UNAUTHORIZED => MandrillStatus::Unauthorized,
        StatusCode::FORBIDDEN => MandrillStatus::Forbidden,
        StatusCode::NOT_FOUND => MandrillStatus::NotFound,
        StatusCode::CONFLICT => MandrillStatus::Conflict,
        _ => MandrillStatus::IoError,
    }
}

fn encode_personal_data_json(
    user: &IdentityUser,
    roles: &[String],
    claims: &[effect_server_identity::presets::NativeIdentityClaim],
    logins: &[UserLoginInfo],
) -> BridgeResult<String> {
    let mut uid_buf = StackFmt::<64>::new();
    let _ = memory_write! {
        into: uid_buf,
        format: format_args!("{}", user.id()),
    };
    build_json_string(|w| {
        w.begin_object()?;
        json_str_field(w, "user_id", uid_buf.as_str())?;
        json_opt_str_field(w, "user_name", user.user_name().map(UserName::as_str))?;
        json_opt_str_field(w, "email", user.email().map(EmailAddress::as_str))?;
        json_bool_field(w, "email_confirmed", user.email_confirmed())?;
        json_opt_str_field(w, "phone_number", user.phone_number().map(PhoneNumber::as_str))?;
        json_bool_field(w, "phone_number_confirmed", user.phone_number_confirmed())?;
        json_bool_field(w, "two_factor_enabled", user.two_factor_enabled())?;
        w.property("roles")?;
        w.begin_array()?;
        for role in roles {
            w.string(role)?;
        }
        w.end_array()?;
        w.property("claims")?;
        w.begin_array()?;
        for claim in claims {
            w.begin_object()?;
            json_str_field(w, "type", claim.claim_type().as_str())?;
            json_str_field(w, "value", claim.claim_value().as_str())?;
            w.end_object()?;
        }
        w.end_array()?;
        w.property("external_logins")?;
        w.begin_array()?;
        for login in logins {
            w.begin_object()?;
            json_str_field(w, "provider", login.login_provider().as_str())?;
            json_str_field(w, "provider_key", login.provider_key().as_str())?;
            w.end_object()?;
        }
        w.end_array()?;
        w.end_object()
    })
}
