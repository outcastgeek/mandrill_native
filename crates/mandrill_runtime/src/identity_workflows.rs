//! Phase R14 `effect_server_identity::workflows`, keyring rotation, scoped admin pagination,
//! and `EffectHtmlIdentityUiRenderer` operations on [`IdentityState`].

use crate::abi::{MandrillIdentityKeyringStatus, MandrillIdentityUiPage, MandrillStatus};
use crate::cms::write_json_value_to_string;
use crate::effect_ops::parse_json_value;
use crate::ffi::{BridgeResult, map_memory_status};
use crate::identity::{
    IdentityEngine, IdentityState, authenticate_cookie_session, finish_login_outcome_effect,
    validate_invocation_policies,
};
use crate::identity_config::{
    base64_url_decode, base64_url_encode, check_identity_result, map_record_error, push_str,
    push_u32,
};
use crate::identity_keyring::{
    MandrillExternalEvidence, PersonalDataJobDoc, protect_with_keyring, revoke_keyring_key,
    rotate_keyring, status_keyring, unprotect_with_keyring,
};
use effect::memory::{Bytes, MemoryPlan, MemoryPolicy, Partition, RegionId};
use effect::{JsonValue, effect, effect_try_future};
use effect_html::{SharedHtml, html, render_to_buffer};
use effect_server_identity::authority::{
    PermissionDecision, PermissionOperation, PermissionTarget, SelfGrant,
};
use effect_server_identity::definition::{LoginInput, LoginOutcome};
use effect_server_identity::native::http::StatusCode;
use effect_server_identity::native::identity::CompletedAuthentication;
use effect_server_identity::native::identity::models::{
    EmailAddress, IdentityUser, LoginProvider, PasskeyCredentialId, ProviderKey, RecoveryCode,
    RoleId, UserId, UserLoginInfo, UserName,
};
use effect_server_identity::native::identity::passkeys::{
    PasskeyAssertionResponse, PasskeyPolicy, PublicKeyCredentialRequestOptions,
};
use effect_server_identity::native::identity::tokens::{
    bearer_login_provider, issue_bearer_tokens, refresh_token_hash, refresh_token_name,
};
use effect_server_identity::native::identity::ui::{IdentityUiPage, IdentityUiQuery};
use effect_server_identity::native::time::{Duration, OffsetDateTime};
use effect_server_identity::policies::{
    AuthenticatorSelection, EmailSelection, PasskeySelection, TokenSelection,
};
use effect_server_identity::presets::RoleClaimAuthorizationPolicy;
use effect_server_identity::workflows::{
    AccountView, AuthenticatorCompletion, RecoveryCodeCompletion, RoleView,
};
use effect_server_identity::{
    EffectHtmlIdentityUiConfig, EffectHtmlIdentityUiRenderer, IdentityError,
    evaluate_actor_decision, evaluate_actor_policy, identity,
};
use std::collections::BTreeMap;
use std::num::NonZeroU16;
use std::sync::Arc;

const MAX_SCOPED_PAGE_LIMIT: u32 = 200;
const NATIVE_PAGE_CHUNK: u32 = 100;
const DEFAULT_RECOVERY_CODE_COUNT: usize = 8;
const UI_PAGE_CAPACITY_BYTES: usize = 64 * 1024;
const UI_REGION_CAPACITY_BYTES: usize = 128 * 1024;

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
        let eff = effect_try_future! {
            once;
            body: move |_cancel| async move {
                let _ = engine.protected_store.inner().configuration();
                rotate_keyring(engine.key_repo.repo()).await
            },
            on_error: core::convert::identity,
        };
        self.run_sync(&eff, "identity keyring_rotate failed")
    }

    pub fn keyring_revoke(&self, key_id: &str) -> BridgeResult<()> {
        let engine = self.require_engine()?;
        let key_owned = key_id.to_owned();
        let eff = effect_try_future! {
            once;
            body: move |_cancel| async move {
                revoke_keyring_key(engine.key_repo.repo(), &key_owned).await
            },
            on_error: core::convert::identity,
        };
        self.run_sync(&eff, "identity keyring_revoke failed")
    }

    pub fn keyring_status(&self) -> BridgeResult<MandrillIdentityKeyringStatus> {
        let engine = self.require_engine()?;
        let eff = effect_try_future! {
            once;
            body: move |_cancel| async move { status_keyring(engine.key_repo.repo()).await },
            on_error: core::convert::identity,
        };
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
        let engine = self.require_engine()?;
        let pending = self.take_pending_login(pending_token)?;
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
    }

    pub fn mfa_consume_recovery_code(
        self: &Arc<Self>,
        pending_token: &str,
        recovery_code: &str,
    ) -> BridgeResult<String> {
        let engine = self.require_engine()?;
        let parsed_code = RecoveryCode::parse(recovery_code.trim())
            .map_err(|_| (MandrillStatus::Unauthorized, "invalid recovery code format"))?;
        let pending = self.take_pending_login(pending_token)?;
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

    pub fn external_login(
        self: &Arc<Self>,
        provider: &str,
        provider_key: &str,
        email: &str,
    ) -> BridgeResult<String> {
        let parsed_provider = LoginProvider::parse(provider.trim())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid external provider"))?;
        let parsed_key = ProviderKey::parse(provider_key.trim())
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid external provider_key"))?;
        let email_trimmed = email.trim();
        let parsed_email = if email_trimmed.is_empty() {
            None
        } else {
            Some(
                EmailAddress::parse(email_trimmed)
                    .map_err(|_| (MandrillStatus::InvalidArg, "invalid external email"))?,
            )
        };
        let engine = self.require_engine()?;
        let evidence = MandrillExternalEvidence {
            provider: parsed_provider.as_str().to_owned(),
            provider_key: parsed_key.as_str().to_owned(),
            email: email_trimmed.to_owned(),
        };
        let ensure_eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once((parsed_provider, parsed_key, parsed_email)),
            native |native, (provider, key, email_opt), authority, policies| {
                let _ = validate_invocation_policies(&authority, &policies)?;
                let um = native.inner.sign_in.user_manager();
                if um.find_by_login(&provider, &key).await.map_err(IdentityError::Native)?.is_some()
                {
                    return Ok(());
                }
                let Some(email_addr) = email_opt else {
                    return Ok(());
                };
                let user = if let Some(existing) =
                    um.find_by_name(email_addr.as_str()).await.map_err(IdentityError::Native)?
                {
                    existing
                } else {
                    let uname = UserName::parse(email_addr.as_str())
                        .map_err(|_| IdentityError::Configuration("invalid external username"))?;
                    let fresh = IdentityUser::with_user_name(uname).with_email(Some(email_addr));
                    um.create(fresh).await.map_err(IdentityError::Native)?
                };
                let info = UserLoginInfo::new(provider.clone(), key, Some(provider.as_str().to_owned()));
                check_identity_result(um.add_login(&user, info).await)
            },
        };
        self.run_sync(&ensure_eff, "identity external_login account link failed")?;

        let verify_eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            verify_external(evidence),
        };
        let verified = self
            .run_sync(&verify_eff, "identity verify_external failed")?
            .ok_or((MandrillStatus::Unauthorized, "external identity verification rejected"))?;
        let ext_eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            external_login(verified, false),
        };
        self.complete_step_up_to_cookie(engine, ext_eff, "identity external_login failed")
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
            LoginOutcome::Completed { actor, .. } => actor,
            LoginOutcome::Pending(_) => {
                return Err((
                    MandrillStatus::RequiresTwoFactor,
                    "bearer_issue requires two-factor authentication",
                ));
            }
            LoginOutcome::Rejected(_) => {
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
        let logout_eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            logout_bearer(actor),
        };
        drop(engine);
        self.run_sync(&logout_eff, "identity bearer_logout failed")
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
        let eng_accept = Arc::clone(&engine);
        let accept_eff = effect_try_future! {
            once;
            body: move |_cancel| async move {
                let _ = eng_accept
                    .jobs
                    .accept(&owner_str, job_id, None, PersonalDataJobDoc { export_json })
                    .await
                    .map_err(|e| map_record_error(&e))?;
                Ok::<(), MandrillStatus>(())
            },
            on_error: core::convert::identity,
        };
        self.run_sync(&accept_eff, "identity personal_data accept failed")?;

        let read_eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            personal_data_job(actor, job_id),
        };
        drop(engine);
        let doc = self
            .run_sync(&read_eff, "identity personal_data_job read failed")?
            .ok_or((MandrillStatus::NotFound, "personal data export job not found"))?;
        Ok(doc.value.export_json)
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
        page_kind: u32,
        csrf_token: &str,
        message: &str,
    ) -> BridgeResult<Vec<u8>> {
        let _ = self.require_engine()?;
        let page = map_ui_page(page_kind)?;
        let ui_region = RegionId::named("mandrill.identity.ui");
        let page_cap = Bytes::new(UI_PAGE_CAPACITY_BYTES);
        let region_cap = Bytes::new(UI_REGION_CAPACITY_BYTES);
        let ui_mem = MemoryPlan::new(
            region_cap,
            &[Partition {
                id: ui_region,
                capacity: region_cap,
            }],
        )
        .map(|plan| plan.policy(MemoryPolicy::BoundedAllocation))
        .and_then(|plan| plan.metadata(ui_region))
        .and_then(|plan| plan.alignment(64))
        .and_then(MemoryPlan::prepare)
        .map_err(|e| (map_memory_status(e), "identity UI memory prepare failed"))?
        .seal();

        let mut cfg = EffectHtmlIdentityUiConfig::new(ui_mem, ui_region, page_cap, "en");
        if !csrf_token.is_empty() {
            let csrf_owned = csrf_token.to_owned();
            cfg = cfg.with_head(SharedHtml::from_fn(move |writer| {
                let tok = csrf_owned.as_str();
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
        let env = Arc::clone(&self.env);
        let eng_clone = Arc::clone(&engine);
        let cookie_owned = cookie_header.to_owned();
        let eff = effect_try_future! {
            once;
            body: move |_cancel| async move {
                let (actor, _user, _env_data) =
                    authenticate_cookie_session(&env, &eng_clone, &cookie_owned).await?;
                Ok::<SelfGrant, MandrillStatus>(actor)
            },
            on_error: core::convert::identity,
        };
        let actor = self.run_sync(&eff, "identity cookie authentication failed")?;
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
                finish_login_outcome_effect(&state, Arc::clone(&eng_for_body), outcome)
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
                decide_collection_access(
                    &b,
                    actor_id,
                    &c,
                    &claim_type,
                    &perm_val,
                    PermissionTarget::Accounts,
                    PermissionOperation::AccountsRead,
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
                decide_collection_access(
                    &b,
                    actor_id,
                    &c,
                    &claim_type,
                    &perm_val,
                    PermissionTarget::Roles,
                    PermissionOperation::RolesRead,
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
                            decide_collection_access(
                                &backend,
                                actor_id,
                                &claims,
                                &perm_claim_type,
                                &required_perm,
                                target,
                                operation,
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
        self.run_sync(&scope_eff, "collection scope authorization denied")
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

async fn decide_collection_access(
    backend: &effect_server_identity::SqlxIdentityStore,
    actor_id: UserId,
    claims_options: &effect_server_identity::presets::ClaimsIdentityOptions,
    perm_claim_type: &str,
    required_perm: &str,
    target: PermissionTarget,
    operation: PermissionOperation,
) -> Result<PermissionDecision, IdentityError> {
    let expires_at = OffsetDateTime::now_utc() + Duration::seconds(300);
    if required_perm.is_empty() {
        let policy = RoleClaimAuthorizationPolicy::require_authenticated_user();
        return evaluate_actor_decision(
            backend,
            actor_id,
            &policy,
            claims_options,
            target,
            operation,
            expires_at,
        )
        .await;
    }
    let policy = RoleClaimAuthorizationPolicy::require_claim(
        perm_claim_type.to_owned(),
        required_perm.to_owned(),
    );
    evaluate_actor_decision(
        backend,
        actor_id,
        &policy,
        claims_options,
        target,
        operation,
        expires_at,
    )
    .await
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

fn serialize_passkey_request_options(
    options: &PublicKeyCredentialRequestOptions,
) -> BridgeResult<String> {
    let mut root: BTreeMap<String, JsonValue> = BTreeMap::new();
    let _ = root.insert(
        String::from("challenge"),
        JsonValue::String(base64_url_encode(options.challenge().as_bytes())),
    );
    let timeout_ms = u64::try_from(options.timeout().as_millis()).unwrap_or(300_000);
    let _ = root.insert(String::from("timeout"), JsonValue::from(timeout_ms));
    let _ = root.insert(
        String::from("rpId"),
        JsonValue::String(options.relying_party_id().to_owned()),
    );
    let _ = root.insert(
        String::from("userVerification"),
        JsonValue::String(options.user_verification().as_str().to_owned()),
    );
    let allow: Vec<JsonValue> = options
        .allow_credentials()
        .iter()
        .map(|desc| {
            let mut item: BTreeMap<String, JsonValue> = BTreeMap::new();
            let _ = item.insert(
                String::from("id"),
                JsonValue::String(base64_url_encode(desc.id().as_bytes())),
            );
            let _ = item.insert(
                String::from("type"),
                JsonValue::String(String::from("public-key")),
            );
            JsonValue::Object(item.into_iter().collect())
        })
        .collect();
    let _ = root.insert(String::from("allowCredentials"), JsonValue::Array(allow));
    write_json_value_to_string(&JsonValue::Object(root.into_iter().collect()))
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

fn encode_personal_data_json(
    user: &IdentityUser,
    roles: &[String],
    claims: &[effect_server_identity::presets::NativeIdentityClaim],
    logins: &[UserLoginInfo],
) -> BridgeResult<String> {
    let mut root: BTreeMap<String, JsonValue> = BTreeMap::new();
    let _ = root.insert(String::from("user_id"), JsonValue::String(user.id().to_string()));
    let _ = root.insert(
        String::from("user_name"),
        user.user_name()
            .map_or(JsonValue::Null, |u| JsonValue::String(u.to_string())),
    );
    let _ = root.insert(
        String::from("email"),
        user.email()
            .map_or(JsonValue::Null, |e| JsonValue::String(e.to_string())),
    );
    let _ = root.insert(
        String::from("email_confirmed"),
        JsonValue::Bool(user.email_confirmed()),
    );
    let _ = root.insert(
        String::from("phone_number"),
        user.phone_number()
            .map_or(JsonValue::Null, |p| JsonValue::String(p.to_string())),
    );
    let _ = root.insert(
        String::from("phone_number_confirmed"),
        JsonValue::Bool(user.phone_number_confirmed()),
    );
    let _ = root.insert(
        String::from("two_factor_enabled"),
        JsonValue::Bool(user.two_factor_enabled()),
    );
    let role_vals = roles
        .iter()
        .map(|r| JsonValue::String(r.clone()))
        .collect::<Vec<_>>();
    let _ = root.insert(String::from("roles"), JsonValue::Array(role_vals));
    let claim_vals = claims
        .iter()
        .map(|c| {
            let mut obj: BTreeMap<String, JsonValue> = BTreeMap::new();
            let _ = obj.insert(
                String::from("type"),
                JsonValue::String(c.claim_type().as_str().to_owned()),
            );
            let _ = obj.insert(
                String::from("value"),
                JsonValue::String(c.claim_value().as_str().to_owned()),
            );
            JsonValue::Object(obj.into_iter().collect())
        })
        .collect::<Vec<_>>();
    let _ = root.insert(String::from("claims"), JsonValue::Array(claim_vals));
    let login_vals = logins
        .iter()
        .map(|l| {
            let mut obj: BTreeMap<String, JsonValue> = BTreeMap::new();
            let _ = obj.insert(
                String::from("provider"),
                JsonValue::String(l.login_provider().as_str().to_owned()),
            );
            let _ = obj.insert(
                String::from("provider_key"),
                JsonValue::String(l.provider_key().as_str().to_owned()),
            );
            JsonValue::Object(obj.into_iter().collect())
        })
        .collect::<Vec<_>>();
    let _ = root.insert(String::from("external_logins"), JsonValue::Array(login_vals));
    write_json_value_to_string(&JsonValue::Object(root.into_iter().collect()))
}
