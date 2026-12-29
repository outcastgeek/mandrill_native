//! Phase R14 Identity V1/V2 configuration validation (1:1 with ACL2 Domain 21),
//! RFC 6265 cookie helpers, session envelope codecs, RFC 4648 base64, and canonical error mapping.

use crate::abi::{
    MandrillCookieSameSite, MandrillIdentityConfig, MandrillIdentityConfigV2, MandrillStatus,
};
use crate::event_ring::StackFmt;
use crate::ffi::{BridgeResult, read_slice_utf8};
use crate::http_helpers::cookie_get;
use crate::runtime::MandrillRuntimeEnv;
use crate::sql::is_conflict_in_chain;
use crate::sql_telemetry::mandrill_status_code_str;
use effect::{LogLevel, MetricKind, MetricValue, memory_write};
use effect_tracing::SinkFieldValue;
use effect_server_identity::IdentityError;
use effect_server_identity::native::http::StatusCode;
use effect_server_identity::native::identity::options::{
    TokenProviderDescriptor, TokenProviderMap,
};
use effect_server_identity::native::identity::ticket::CookieSameSite;
use effect_server_identity::native::identity::tokens::TokenProviderName;
use effect_server_identity::presets::{
    ClaimType, ClaimValue, ClaimsIdentityOptions, DEFAULT_PERMISSION_CLAIM_TYPE,
    DefaultIdentityErrorDescriber, IdentityResult, NativeIdentityClaim, NativeIdentityOptions,
    PurposeProtector, is_conflict_result, is_not_found_result,
};
use effect_server_identity::store::records::RecordError;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::time::Duration as StdDuration;

pub const DEFAULT_AUTH_COOKIE_NAME: &str = "mandrill_auth";
pub const DEFAULT_FLASH_COOKIE_NAME: &str = "mandrill_session";
pub const DEFAULT_COOKIE_PATH: &str = "/";
pub const SESSION_PURPOSE: &[&str] = &["mandrill.session.v1"];
pub const FLASH_PURPOSE: &[&str] = &["mandrill.flash.v1"];
const SESSION_MAGIC_V1: &[u8; 4] = b"MSES";
const SESSION_MAGIC_V2: &[u8; 4] = b"MSE2";
const DEFAULT_SELF_GRANT_LIFETIME_SECS: i64 = 86_400;
const DEFAULT_RECENT_GRANT_LIFETIME_SECS: i64 = 900;
const MIN_PBKDF2_ITERATIONS: u32 = 10_000;
const DEFAULT_PBKDF2_ITERATIONS: u32 = 10_000;
const MIN_PASSWORD_LENGTH: u32 = 6;
const MAX_PASSWORD_LENGTH: u32 = 1024;
const MAX_LOCKOUT_SECS: i64 = 631_139_039_999;
const MAX_ALLOWED_USERNAME_CHARS_BYTES: usize = 4096;
const MAX_AUTHENTICATOR_ISSUER_BYTES: usize = 512;

const PW_REQ_DIGIT: u8 = 1 << 0;
const PW_REQ_LOWER: u8 = 1 << 1;
const PW_REQ_UPPER: u8 = 1 << 2;
const PW_REQ_NON_ALNUM: u8 = 1 << 3;
const PW_REQ_ALL: u8 = PW_REQ_DIGIT | PW_REQ_LOWER | PW_REQ_UPPER | PW_REQ_NON_ALNUM;

/// Password complexity policy options (`PasswordOptions`).
#[derive(Clone, Copy, Debug)]
pub struct PasswordPolicyConfig {
    pub min_length: usize,
    pub required_unique_chars: usize,
    pub char_flags: u8,
}

impl Default for PasswordPolicyConfig {
    fn default() -> Self {
        Self {
            min_length: 6,
            required_unique_chars: 1,
            char_flags: PW_REQ_ALL,
        }
    }
}

/// Account lockout policy options (`LockoutOptions`).
#[derive(Clone, Copy, Debug)]
pub struct LockoutPolicyConfig {
    pub on_failure: bool,
    pub allowed_for_new_users: bool,
    pub max_failed_attempts: u32,
    pub default_secs: i64,
}

impl Default for LockoutPolicyConfig {
    fn default() -> Self {
        Self {
            on_failure: true,
            allowed_for_new_users: true,
            max_failed_attempts: 5,
            default_secs: 300,
        }
    }
}

/// Sign-in and user confirmation requirements (`SignInOptions` / `UserOptions`).
#[derive(Clone, Copy, Debug, Default)]
pub struct SignInPolicyConfig {
    pub require_confirmed_email: bool,
    pub require_confirmed_phone: bool,
    pub require_unique_email: bool,
}

/// Token provider naming & lifespan configuration (`TokenOptions`).
#[derive(Clone, Debug, Default)]
pub struct TokenPolicyConfig {
    pub default_provider: Option<String>,
    pub email_confirmation_provider: Option<String>,
    pub change_email_provider: Option<String>,
    pub password_reset_provider: Option<String>,
    pub change_phone_provider: Option<String>,
    pub authenticator_provider: Option<String>,
    pub authenticator_issuer: Option<String>,
    pub token_lifespan_secs: Option<u64>,
}

impl TokenPolicyConfig {
    /// Validate and apply token provider overrides onto `NativeIdentityOptions::tokens`.
    pub fn apply_to(&self, opts: &mut NativeIdentityOptions) -> BridgeResult<()> {
        let mut custom_entries: Vec<(TokenProviderName, TokenProviderDescriptor)> = Vec::new();
        if let Some(ref raw) = self.default_provider {
            let name = parse_provider_name(raw, "invalid default_token_provider")?;
            opts.tokens.data_protection.name = name.clone();
            custom_entries.push((name, TokenProviderDescriptor::DataProtection));
        }
        if let Some(ref raw) = self.email_confirmation_provider {
            let name = parse_provider_name(raw, "invalid email_confirmation_token_provider")?;
            opts.tokens.email_confirmation_token_provider = name.clone();
            custom_entries.push((name, TokenProviderDescriptor::DataProtection));
        }
        if let Some(ref raw) = self.change_email_provider {
            let name = parse_provider_name(raw, "invalid change_email_token_provider")?;
            opts.tokens.change_email_token_provider = name.clone();
            custom_entries.push((name, TokenProviderDescriptor::DataProtection));
        }
        if let Some(ref raw) = self.password_reset_provider {
            let name = parse_provider_name(raw, "invalid password_reset_token_provider")?;
            opts.tokens.password_reset_token_provider = name.clone();
            custom_entries.push((name, TokenProviderDescriptor::DataProtection));
        }
        if let Some(ref raw) = self.change_phone_provider {
            let name = parse_provider_name(raw, "invalid change_phone_number_token_provider")?;
            opts.tokens.change_phone_number_token_provider = name.clone();
            custom_entries.push((name, TokenProviderDescriptor::Phone));
        }
        if let Some(ref raw) = self.authenticator_provider {
            let name = parse_provider_name(raw, "invalid authenticator_token_provider")?;
            opts.tokens.authenticator_token_provider = name.clone();
            custom_entries.push((name, TokenProviderDescriptor::Authenticator));
        }
        if !custom_entries.is_empty() {
            let mut map = TokenProviderMap::with_default_token_providers();
            for (name, desc) in custom_entries {
                let _ = map.insert(name, desc);
            }
            opts.tokens.provider_map = map;
        }
        if let Some(ref issuer) = self.authenticator_issuer {
            let trimmed = issuer.trim();
            if trimmed.is_empty()
                || trimmed.len() > MAX_AUTHENTICATOR_ISSUER_BYTES
                || trimmed.chars().any(char::is_control)
            {
                return Err((
                    MandrillStatus::InvalidConfig,
                    "invalid authenticator_issuer (1..=512 non-control bytes)",
                ));
            }
            trimmed.clone_into(&mut opts.tokens.authenticator_issuer);
        }
        if let Some(secs) = self.token_lifespan_secs {
            let max_secs = u64::try_from(MAX_LOCKOUT_SECS).unwrap_or(u64::MAX);
            if secs == 0 || secs > max_secs {
                return Err((
                    MandrillStatus::InvalidConfig,
                    "token_lifespan_secs must be > 0 and within bounds",
                ));
            }
            opts.tokens.data_protection.token_lifespan = StdDuration::from_secs(secs);
        }
        Ok(())
    }
}

/// Strictly additive extended identity configuration (`TokenOptions`, `UserOptions`, extra claims).
#[derive(Clone, Debug, Default)]
pub struct IdentityExtConfig {
    pub allowed_user_name_characters: Option<String>,
    pub tokens: TokenPolicyConfig,
    pub email_claim_type: Option<String>,
    pub security_stamp_claim_type: Option<String>,
}

fn parse_provider_name(raw: &str, err: &'static str) -> BridgeResult<TokenProviderName> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err((MandrillStatus::InvalidConfig, err));
    }
    TokenProviderName::parse(trimmed).map_err(|_| (MandrillStatus::InvalidConfig, err))
}

/// Per-application identity cookie, password, lockout, sign-in, claims, and prepared backing policy.
#[derive(Clone, Debug)]
pub struct IdentityPolicyConfig {
    pub auth_cookie_name: String,
    pub flash_cookie_name: String,
    pub cookie_path: String,
    pub cookie_secure: bool,
    pub cookie_http_only: bool,
    pub cookie_same_site: MandrillCookieSameSite,
    pub session_ttl_secs: i64,
    pub recent_auth_window_secs: i64,
    pub pbkdf2_iterations: u32,
    pub password: PasswordPolicyConfig,
    pub lockout: LockoutPolicyConfig,
    pub sign_in: SignInPolicyConfig,
    pub allowed_user_name_characters: Option<String>,
    pub tokens: TokenPolicyConfig,
    pub challenge_capacity: NonZeroUsize,
    pub admission_limit: NonZeroUsize,
    pub crypto_workers: NonZeroUsize,
    pub enable_durable_sessions: bool,
    pub role_claim_type: Option<String>,
    pub name_claim_type: Option<String>,
    pub user_id_claim_type: Option<String>,
    pub email_claim_type: Option<String>,
    pub security_stamp_claim_type: Option<String>,
    pub permission_claim_type: String,
}

impl Default for IdentityPolicyConfig {
    fn default() -> Self {
        Self {
            auth_cookie_name: String::from(DEFAULT_AUTH_COOKIE_NAME),
            flash_cookie_name: String::from(DEFAULT_FLASH_COOKIE_NAME),
            cookie_path: String::from(DEFAULT_COOKIE_PATH),
            cookie_secure: false,
            cookie_http_only: true,
            cookie_same_site: MandrillCookieSameSite::Lax,
            session_ttl_secs: DEFAULT_SELF_GRANT_LIFETIME_SECS,
            recent_auth_window_secs: DEFAULT_RECENT_GRANT_LIFETIME_SECS,
            pbkdf2_iterations: DEFAULT_PBKDF2_ITERATIONS,
            password: PasswordPolicyConfig::default(),
            lockout: LockoutPolicyConfig::default(),
            sign_in: SignInPolicyConfig::default(),
            allowed_user_name_characters: None,
            tokens: TokenPolicyConfig::default(),
            challenge_capacity: NonZeroUsize::MIN.saturating_add(31),
            admission_limit: NonZeroUsize::MIN.saturating_add(31),
            crypto_workers: NonZeroUsize::MIN.saturating_add(3),
            enable_durable_sessions: true,
            role_claim_type: None,
            name_claim_type: None,
            user_id_claim_type: None,
            email_claim_type: None,
            security_stamp_claim_type: None,
            permission_claim_type: String::from(DEFAULT_PERMISSION_CLAIM_TYPE),
        }
    }
}

const fn parse_bool_flag(val: u32, err: &'static str) -> BridgeResult<bool> {
    match val {
        0 => Ok(false),
        1 => Ok(true),
        _ => Err((MandrillStatus::InvalidConfig, err)),
    }
}

fn parse_nonzero_u32(val: u32, err: &'static str) -> BridgeResult<NonZeroUsize> {
    let n = usize::try_from(val).map_err(|_| (MandrillStatus::InvalidConfig, err))?;
    NonZeroUsize::new(n).ok_or((MandrillStatus::InvalidConfig, err))
}

pub fn parse_optional_claim_override_str(
    text: &str,
    err: &'static str,
) -> BridgeResult<Option<String>> {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return Ok(None);
    }
    let _ = ClaimType::parse(trimmed).map_err(|_| (MandrillStatus::InvalidConfig, err))?;
    Ok(Some(trimmed.to_owned()))
}

fn parse_optional_claim_override(
    raw: native_interop::BorrowedSlice<u8>,
    err: &'static str,
) -> BridgeResult<Option<String>> {
    // SAFETY: caller guarantees borrowed slice validity inside `MandrillIdentityConfigV2`.
    let text = unsafe { read_slice_utf8(raw) }.map_err(|st| (st, err))?;
    parse_optional_claim_override_str(text, err)
}

const fn validate_v2_numeric_bounds(raw: &MandrillIdentityConfigV2) -> BridgeResult<()> {
    if raw.password_min_length < MIN_PASSWORD_LENGTH
        || raw.password_min_length > MAX_PASSWORD_LENGTH
    {
        return Err((
            MandrillStatus::InvalidConfig,
            "password_min_length must be in 6..=1024",
        ));
    }
    if raw.password_required_unique_chars < 1
        || raw.password_required_unique_chars > raw.password_min_length
    {
        return Err((
            MandrillStatus::InvalidConfig,
            "password_required_unique_chars must be in 1..=password_min_length",
        ));
    }
    if raw.lockout_max_failed_attempts < 1 {
        return Err((
            MandrillStatus::InvalidConfig,
            "lockout_max_failed_attempts must be >= 1",
        ));
    }
    if raw.lockout_default_secs <= 0 || raw.lockout_default_secs > MAX_LOCKOUT_SECS {
        return Err((
            MandrillStatus::InvalidConfig,
            "lockout_default_secs must be > 0 and within bounds",
        ));
    }
    Ok(())
}

fn apply_v2_fields(
    cfg: &mut IdentityPolicyConfig,
    raw: &MandrillIdentityConfigV2,
) -> BridgeResult<()> {
    cfg.password.min_length = usize::try_from(raw.password_min_length)
        .map_err(|_| (MandrillStatus::InvalidConfig, "password_min_length overflow"))?;
    cfg.password.required_unique_chars = usize::try_from(raw.password_required_unique_chars)
        .map_err(|_| (MandrillStatus::InvalidConfig, "password_required_unique_chars overflow"))?;
    let mut pw_flags = 0_u8;
    if parse_bool_flag(raw.password_require_digit, "password_require_digit must be 0 or 1")? {
        pw_flags |= PW_REQ_DIGIT;
    }
    if parse_bool_flag(raw.password_require_lower, "password_require_lower must be 0 or 1")? {
        pw_flags |= PW_REQ_LOWER;
    }
    if parse_bool_flag(raw.password_require_upper, "password_require_upper must be 0 or 1")? {
        pw_flags |= PW_REQ_UPPER;
    }
    if parse_bool_flag(
        raw.password_require_non_alnum,
        "password_require_non_alnum must be 0 or 1",
    )? {
        pw_flags |= PW_REQ_NON_ALNUM;
    }
    cfg.password.char_flags = pw_flags;
    cfg.lockout.max_failed_attempts = raw.lockout_max_failed_attempts;
    cfg.lockout.default_secs = raw.lockout_default_secs;
    cfg.lockout.allowed_for_new_users = parse_bool_flag(
        raw.lockout_allowed_for_new_users,
        "lockout_allowed_for_new_users must be 0 or 1",
    )?;
    cfg.sign_in.require_confirmed_email =
        parse_bool_flag(raw.require_confirmed_email, "require_confirmed_email must be 0 or 1")?;
    cfg.sign_in.require_confirmed_phone =
        parse_bool_flag(raw.require_confirmed_phone, "require_confirmed_phone must be 0 or 1")?;
    cfg.sign_in.require_unique_email =
        parse_bool_flag(raw.require_unique_email, "require_unique_email must be 0 or 1")?;
    cfg.challenge_capacity =
        parse_nonzero_u32(raw.challenge_capacity, "challenge_capacity must be >= 1")?;
    cfg.admission_limit =
        parse_nonzero_u32(raw.admission_limit, "admission_limit must be >= 1")?;
    cfg.crypto_workers = parse_nonzero_u32(raw.crypto_workers, "crypto_workers must be >= 1")?;
    cfg.cookie_http_only =
        parse_bool_flag(raw.cookie_http_only, "cookie_http_only must be 0 or 1")?;
    cfg.enable_durable_sessions = parse_bool_flag(
        raw.enable_durable_sessions,
        "enable_durable_sessions must be 0 or 1",
    )?;
    cfg.role_claim_type =
        parse_optional_claim_override(raw.role_claim_type, "invalid role_claim_type")?;
    cfg.name_claim_type =
        parse_optional_claim_override(raw.name_claim_type, "invalid name_claim_type")?;
    cfg.user_id_claim_type =
        parse_optional_claim_override(raw.user_id_claim_type, "invalid user_id_claim_type")?;
    if let Some(perm_claim) =
        parse_optional_claim_override(raw.permission_claim_type, "invalid permission_claim_type")?
    {
        cfg.permission_claim_type = perm_claim;
    }
    Ok(())
}

impl IdentityPolicyConfig {
    /// Parse and strictly validate a C-ABI [`MandrillIdentityConfig`] (RFC 6265bis + NIST SP 800-132).
    ///
    /// # Safety
    /// Borrowed slices inside `raw` must be valid for the call duration.
    pub unsafe fn from_c_config(raw: &MandrillIdentityConfig) -> BridgeResult<Self> {
        // SAFETY: caller guarantees valid slices inside `raw`.
        let (auth_raw, flash_raw, path_raw) = unsafe {
            (
                read_slice_utf8(raw.auth_cookie_name)
                    .map_err(|st| (st, "invalid auth_cookie_name"))?,
                read_slice_utf8(raw.flash_cookie_name)
                    .map_err(|st| (st, "invalid flash_cookie_name"))?,
                read_slice_utf8(raw.cookie_path).map_err(|st| (st, "invalid cookie_path"))?,
            )
        };
        let auth_cookie_name = if auth_raw.trim().is_empty() {
            String::from(DEFAULT_AUTH_COOKIE_NAME)
        } else {
            auth_raw.trim().to_owned()
        };
        let flash_cookie_name = if flash_raw.trim().is_empty() {
            String::from(DEFAULT_FLASH_COOKIE_NAME)
        } else {
            flash_raw.trim().to_owned()
        };
        let cookie_path = if path_raw.trim().is_empty() {
            String::from(DEFAULT_COOKIE_PATH)
        } else {
            path_raw.trim().to_owned()
        };
        let cookie_same_site = match raw.cookie_same_site {
            0 => MandrillCookieSameSite::Lax,
            1 => MandrillCookieSameSite::Strict,
            2 => MandrillCookieSameSite::None,
            _ => return Err((MandrillStatus::InvalidConfig, "invalid cookie_same_site enum")),
        };
        let session_ttl_secs = match raw.session_ttl_secs.cmp(&0) {
            core::cmp::Ordering::Equal => DEFAULT_SELF_GRANT_LIFETIME_SECS,
            core::cmp::Ordering::Greater => raw.session_ttl_secs,
            core::cmp::Ordering::Less => {
                return Err((MandrillStatus::InvalidConfig, "session_ttl_secs must be > 0"));
            }
        };
        let recent_auth_window_secs = if raw.recent_auth_window_secs == 0 {
            DEFAULT_RECENT_GRANT_LIFETIME_SECS.min(session_ttl_secs)
        } else if raw.recent_auth_window_secs > 0 && raw.recent_auth_window_secs <= session_ttl_secs
        {
            raw.recent_auth_window_secs
        } else {
            return Err((
                MandrillStatus::InvalidConfig,
                "recent_auth_window_secs must be > 0 and <= session_ttl_secs",
            ));
        };
        let pbkdf2_iterations = if raw.pbkdf2_iterations == 0 {
            DEFAULT_PBKDF2_ITERATIONS
        } else if raw.pbkdf2_iterations >= MIN_PBKDF2_ITERATIONS {
            raw.pbkdf2_iterations
        } else {
            return Err((
                MandrillStatus::InvalidConfig,
                "pbkdf2_iterations must be >= 10000",
            ));
        };
        let cfg = Self {
            auth_cookie_name,
            flash_cookie_name,
            cookie_path,
            cookie_secure: raw.cookie_secure != 0,
            cookie_same_site,
            session_ttl_secs,
            recent_auth_window_secs,
            pbkdf2_iterations,
            lockout: LockoutPolicyConfig {
                on_failure: raw.lockout_on_failure != 0,
                ..LockoutPolicyConfig::default()
            },
            ..Self::default()
        };
        cfg.validate()?;
        Ok(cfg)
    }

    /// Parse and strictly validate a C-ABI [`MandrillIdentityConfigV2`] fail-closed (1:1 ACL2 Domain 21).
    ///
    /// # Safety
    /// Borrowed slices inside `raw` must be valid for the call duration.
    pub unsafe fn from_c_config_v2(raw: &MandrillIdentityConfigV2) -> BridgeResult<Self> {
        // SAFETY: caller guarantees valid slices inside `raw.base`.
        let mut cfg = unsafe { Self::from_c_config(&raw.base)? };
        validate_v2_numeric_bounds(raw)?;
        apply_v2_fields(&mut cfg, raw)?;
        cfg.validate()?;
        let _ = cfg.build_native_identity_options()?;
        Ok(cfg)
    }

    /// Enforce RFC 6265 / RFC 6265bis cookie invariants fail-closed.
    pub fn validate(&self) -> BridgeResult<()> {
        if !is_valid_rfc6265_cookie_name(&self.auth_cookie_name)
            || !is_valid_rfc6265_cookie_name(&self.flash_cookie_name)
        {
            return Err((MandrillStatus::InvalidConfig, "invalid RFC 6265 cookie name"));
        }
        if self.auth_cookie_name == self.flash_cookie_name {
            return Err((
                MandrillStatus::InvalidConfig,
                "auth_cookie_name and flash_cookie_name must be distinct",
            ));
        }
        if !self.cookie_path.starts_with('/') || self.cookie_path.contains([';', '\r', '\n']) {
            return Err((MandrillStatus::InvalidConfig, "invalid cookie_path"));
        }
        for name in [&self.auth_cookie_name, &self.flash_cookie_name] {
            if name.starts_with("__Host-") && (!self.cookie_secure || self.cookie_path != "/") {
                return Err((
                    MandrillStatus::InvalidConfig,
                    "__Host- cookies require cookie_secure=true and cookie_path=\"/\" (RFC 6265bis)",
                ));
            }
            if name.starts_with("__Secure-") && !self.cookie_secure {
                return Err((
                    MandrillStatus::InvalidConfig,
                    "__Secure- cookies require cookie_secure=true (RFC 6265bis)",
                ));
            }
        }
        if self.cookie_same_site == MandrillCookieSameSite::None && !self.cookie_secure {
            return Err((
                MandrillStatus::InvalidConfig,
                "SameSite=None requires cookie_secure=true (RFC 6265bis)",
            ));
        }
        Ok(())
    }

    /// Apply validated extended configuration (`TokenOptions`, `UserOptions`, extra claim types).
    pub fn apply_ext_config(&mut self, ext: &IdentityExtConfig) -> BridgeResult<()> {
        if let Some(ref chars) = ext.allowed_user_name_characters {
            if chars.is_empty() || chars.len() > MAX_ALLOWED_USERNAME_CHARS_BYTES {
                return Err((
                    MandrillStatus::InvalidConfig,
                    "allowed_user_name_characters must be 1..=4096 bytes",
                ));
            }
            self.allowed_user_name_characters = Some(chars.clone());
        }
        if ext.tokens.default_provider.is_some() {
            self.tokens
                .default_provider
                .clone_from(&ext.tokens.default_provider);
        }
        if ext.tokens.email_confirmation_provider.is_some() {
            self.tokens
                .email_confirmation_provider
                .clone_from(&ext.tokens.email_confirmation_provider);
        }
        if ext.tokens.change_email_provider.is_some() {
            self.tokens
                .change_email_provider
                .clone_from(&ext.tokens.change_email_provider);
        }
        if ext.tokens.password_reset_provider.is_some() {
            self.tokens
                .password_reset_provider
                .clone_from(&ext.tokens.password_reset_provider);
        }
        if ext.tokens.change_phone_provider.is_some() {
            self.tokens
                .change_phone_provider
                .clone_from(&ext.tokens.change_phone_provider);
        }
        if ext.tokens.authenticator_provider.is_some() {
            self.tokens
                .authenticator_provider
                .clone_from(&ext.tokens.authenticator_provider);
        }
        if ext.tokens.authenticator_issuer.is_some() {
            self.tokens
                .authenticator_issuer
                .clone_from(&ext.tokens.authenticator_issuer);
        }
        if ext.tokens.token_lifespan_secs.is_some() {
            self.tokens.token_lifespan_secs = ext.tokens.token_lifespan_secs;
        }
        if let Some(ref ec) = ext.email_claim_type {
            self.email_claim_type = parse_optional_claim_override_str(ec, "invalid email_claim_type")?;
        }
        if let Some(ref sc) = ext.security_stamp_claim_type {
            self.security_stamp_claim_type =
                parse_optional_claim_override_str(sc, "invalid security_stamp_claim_type")?;
        }
        let _ = self.build_native_identity_options()?;
        Ok(())
    }

    /// Build validated `identity_rs::identity::IdentityOptions` from this policy.
    pub fn build_native_identity_options(&self) -> BridgeResult<NativeIdentityOptions> {
        let lockout_secs = u64::try_from(self.lockout.default_secs)
            .map_err(|_| (MandrillStatus::InvalidConfig, "lockout_default_secs must be > 0"))?;
        let mut opts = NativeIdentityOptions::default();
        opts.password.required_length = self.password.min_length;
        opts.password.required_unique_chars = self.password.required_unique_chars;
        opts.password.require_digit = (self.password.char_flags & PW_REQ_DIGIT) != 0;
        opts.password.require_lowercase = (self.password.char_flags & PW_REQ_LOWER) != 0;
        opts.password.require_uppercase = (self.password.char_flags & PW_REQ_UPPER) != 0;
        opts.password.require_non_alphanumeric = (self.password.char_flags & PW_REQ_NON_ALNUM) != 0;
        opts.lockout.max_failed_access_attempts = self.lockout.max_failed_attempts;
        opts.lockout.default_lockout_time_span = StdDuration::from_secs(lockout_secs);
        opts.lockout.allowed_for_new_users = self.lockout.allowed_for_new_users;
        opts.sign_in.require_confirmed_email = self.sign_in.require_confirmed_email;
        opts.sign_in.require_confirmed_phone_number = self.sign_in.require_confirmed_phone;
        opts.user.require_unique_email = self.sign_in.require_unique_email;
        if let Some(ref chars) = self.allowed_user_name_characters {
            if chars.is_empty() || chars.len() > MAX_ALLOWED_USERNAME_CHARS_BYTES {
                return Err((
                    MandrillStatus::InvalidConfig,
                    "allowed_user_name_characters must be 1..=4096 bytes",
                ));
            }
            opts.user.allowed_user_name_characters.clone_from(chars);
        }
        self.tokens.apply_to(&mut opts)?;
        opts.validate()
            .map_err(|_| (MandrillStatus::InvalidConfig, "identity_rs options validation failed"))?;
        Ok(opts)
    }

    /// Build `ClaimsIdentityOptions` honoring all 5 claim-type overrides.
    #[must_use]
    pub fn build_claims_options(&self) -> ClaimsIdentityOptions {
        let mut opts = ClaimsIdentityOptions::default();
        if let Some(ref role) = self.role_claim_type {
            opts.role_claim_type.clone_from(role);
        }
        if let Some(ref name) = self.name_claim_type {
            opts.user_name_claim_type.clone_from(name);
        }
        if let Some(ref uid) = self.user_id_claim_type {
            opts.user_id_claim_type.clone_from(uid);
        }
        if let Some(ref email) = self.email_claim_type {
            opts.email_claim_type.clone_from(email);
        }
        if let Some(ref stamp) = self.security_stamp_claim_type {
            opts.security_stamp_claim_type.clone_from(stamp);
        }
        opts
    }

    #[must_use]
    pub const fn same_site_str(&self) -> &'static str {
        match self.cookie_same_site {
            MandrillCookieSameSite::Lax => "Lax",
            MandrillCookieSameSite::Strict => "Strict",
            MandrillCookieSameSite::None => "None",
        }
    }

    #[must_use]
    pub const fn cookie_same_site_native(&self) -> CookieSameSite {
        match self.cookie_same_site {
            MandrillCookieSameSite::Lax => CookieSameSite::Lax,
            MandrillCookieSameSite::Strict => CookieSameSite::Strict,
            MandrillCookieSameSite::None => CookieSameSite::None,
        }
    }

    #[must_use]
    pub fn format_set_cookie(&self, name: &str, value: &str, clear: bool) -> String {
        let mut out = format!("{name}={value}; Path={}; ", self.cookie_path);
        if clear {
            out.push_str("Max-Age=0; ");
        } else if self.session_ttl_secs > 0 {
            let _ = core::fmt::Write::write_fmt(
                &mut out,
                format_args!("Max-Age={}; ", self.session_ttl_secs),
            );
        }
        if self.cookie_http_only {
            out.push_str("HttpOnly; ");
        }
        out.push_str("SameSite=");
        out.push_str(self.same_site_str());
        if self.cookie_secure {
            out.push_str("; Secure");
        }
        out
    }
}

#[must_use]
pub fn is_valid_rfc6265_cookie_name(name: &str) -> bool {
    !name.is_empty()
        && name.bytes().all(|b| {
            b.is_ascii_graphic()
                && !matches!(
                    b,
                    b'(' | b')'
                        | b'<'
                        | b'>'
                        | b'@'
                        | b','
                        | b';'
                        | b':'
                        | b'\\'
                        | b'"'
                        | b'/'
                        | b'['
                        | b']'
                        | b'?'
                        | b'='
                        | b'{'
                        | b'}'
                )
        })
}

// ---------------------------------------------------------------------------
// Session Envelope, CSRF Proofs & Binary Packing Helpers
// ---------------------------------------------------------------------------

#[derive(Default, Clone)]
pub struct SessionEnvelope {
    pub session_id: String,
    pub session_rev: String,
    pub user_id: String,
    pub security_stamp: String,
    pub issued_unix: i64,
    pub flash: Vec<String>,
}

#[must_use]
pub fn encode_session_envelope(env: &SessionEnvelope) -> Vec<u8> {
    let mut out = Vec::with_capacity(96);
    out.extend_from_slice(SESSION_MAGIC_V2);
    push_str(&mut out, &env.session_id);
    push_str(&mut out, &env.session_rev);
    push_str(&mut out, &env.user_id);
    push_str(&mut out, &env.security_stamp);
    out.extend_from_slice(&env.issued_unix.to_le_bytes());
    push_u32(&mut out, env.flash.len());
    for f in &env.flash {
        push_str(&mut out, f);
    }
    out
}

pub fn decode_session_envelope(bytes: &[u8]) -> Result<SessionEnvelope, MandrillStatus> {
    let magic = bytes.get(..4);
    let is_v2 = match magic {
        Some(m) if m == SESSION_MAGIC_V2 => true,
        Some(m) if m == SESSION_MAGIC_V1 => false,
        _ => return Err(MandrillStatus::Unauthorized),
    };
    let mut pos = 4_usize;
    let session_id = take_str(bytes, &mut pos)?;
    let session_rev = if is_v2 {
        take_str(bytes, &mut pos)?
    } else {
        String::new()
    };
    let user_id = take_str(bytes, &mut pos)?;
    let security_stamp = if is_v2 {
        take_str(bytes, &mut pos)?
    } else {
        String::new()
    };
    let ts_slice = bytes.get(pos..pos + 8).ok_or(MandrillStatus::Unauthorized)?;
    let ts_arr: [u8; 8] = ts_slice.try_into().map_err(|_| MandrillStatus::Unauthorized)?;
    let issued_unix = i64::from_le_bytes(ts_arr);
    pos += 8;
    let flash_cnt =
        usize::try_from(take_u32(bytes, &mut pos)?).map_err(|_| MandrillStatus::Unauthorized)?;
    let mut flash = Vec::with_capacity(flash_cnt);
    for _ in 0..flash_cnt {
        flash.push(take_str(bytes, &mut pos)?);
    }
    if pos != bytes.len() {
        return Err(MandrillStatus::Unauthorized);
    }
    Ok(SessionEnvelope {
        session_id,
        session_rev,
        user_id,
        security_stamp,
        issued_unix,
        flash,
    })
}

pub fn protect_cookie_set_header(
    protector: &PurposeProtector,
    policy: &IdentityPolicyConfig,
    cookie_name: &str,
    purpose: &[&str],
    env: &SessionEnvelope,
) -> BridgeResult<String> {
    let plain = encode_session_envelope(env);
    let tok = protector
        .protect(purpose, &plain)
        .map_err(|_| (MandrillStatus::InternalDefect, "session encryption failed"))?;
    Ok(policy.format_set_cookie(cookie_name, &tok, false))
}

pub fn protect_session_set_cookie(
    protector: &PurposeProtector,
    policy: &IdentityPolicyConfig,
    env: &SessionEnvelope,
) -> BridgeResult<String> {
    protect_cookie_set_header(
        protector,
        policy,
        &policy.auth_cookie_name,
        SESSION_PURPOSE,
        env,
    )
}

pub fn extract_named_cookie_token(
    cookie_name: &str,
    raw_header: &str,
) -> Result<String, MandrillStatus> {
    let trimmed = raw_header.trim();
    if trimmed.is_empty() {
        return Err(MandrillStatus::Unauthorized);
    }
    if let Ok(val) = cookie_get(trimmed, cookie_name)
        && !val.is_empty()
    {
        return Ok(val);
    }
    if let Some(first) = trimmed.split(';').next()
        && let Some((k, v)) = first.split_once('=')
        && k.trim() == cookie_name
        && !v.trim().is_empty()
    {
        return Ok(v.trim().to_owned());
    }
    Err(MandrillStatus::Unauthorized)
}

pub fn unprotect_cookie_from_header(
    protector: &PurposeProtector,
    cookie_name: &str,
    purpose: &[&str],
    raw_header: &str,
) -> Result<SessionEnvelope, MandrillStatus> {
    let tok = extract_named_cookie_token(cookie_name, raw_header)?;
    let plain = protector
        .unprotect(purpose, &tok)
        .map_err(|_| MandrillStatus::Unauthorized)?;
    decode_session_envelope(&plain)
}

pub fn unprotect_session_from_header(
    protector: &PurposeProtector,
    policy: &IdentityPolicyConfig,
    raw_header: &str,
) -> Result<SessionEnvelope, MandrillStatus> {
    unprotect_cookie_from_header(protector, &policy.auth_cookie_name, SESSION_PURPOSE, raw_header)
}

pub fn mint_csrf_proof(
    protector: &PurposeProtector,
    session_id: &str,
    user_id: &str,
    method: &str,
    uri: &str,
) -> BridgeResult<String> {
    let m = method.trim().to_ascii_uppercase();
    let purposes = ["mandrill.csrf.v1", m.as_str(), uri, user_id, session_id];
    protector
        .protect(&purposes, b"csrf")
        .map_err(|_| (MandrillStatus::InternalDefect, "CSRF proof encryption failed"))
}

pub fn verify_csrf_proof(
    protector: &PurposeProtector,
    session_id: &str,
    user_id: &str,
    method: &str,
    uri: &str,
    token: &str,
) -> BridgeResult<()> {
    let m = method.trim().to_ascii_uppercase();
    let purposes = ["mandrill.csrf.v1", m.as_str(), uri, user_id, session_id];
    let plain = protector
        .unprotect(&purposes, token.trim())
        .map_err(|_| (MandrillStatus::Forbidden, "CSRF proof rejected for method/URI"))?;
    if plain == b"csrf" {
        Ok(())
    } else {
        Err((MandrillStatus::Forbidden, "invalid CSRF proof payload"))
    }
}

pub fn make_identity_claim(
    claim_type: &str,
    claim_value: &str,
) -> Result<NativeIdentityClaim, IdentityError> {
    let ct = ClaimType::parse(claim_type)
        .map_err(|_| IdentityError::Configuration("invalid claim type"))?;
    let cv = ClaimValue::parse(claim_value)
        .map_err(|_| IdentityError::Configuration("invalid claim value"))?;
    Ok(NativeIdentityClaim::new(ct, cv))
}

pub fn check_identity_result(res: IdentityResult) -> Result<(), IdentityError> {
    if res.succeeded() {
        Ok(())
    } else {
        Err(IdentityError::Native(res))
    }
}

#[must_use]
pub fn conflict_identity_err() -> IdentityError {
    IdentityError::Native(IdentityResult::failed(vec![
        DefaultIdentityErrorDescriber::concurrency_failure(),
    ]))
}

#[must_use]
pub fn map_record_error(err: &RecordError) -> MandrillStatus {
    match err {
        RecordError::WrongConfiguration => MandrillStatus::InvalidConfig,
        RecordError::Bound => MandrillStatus::MemoryUnderbudget,
        RecordError::Corrupt | RecordError::Codec(_) => MandrillStatus::ProtocolError,
        RecordError::Conflict => MandrillStatus::Conflict,
        RecordError::Sql(sql_e) => crate::sql::map_sql_error(sql_e),
    }
}

#[must_use]
pub fn map_identity_error_ref(err: &IdentityError) -> MandrillStatus {
    match err {
        IdentityError::Unauthorized | IdentityError::Bearer(_) | IdentityError::Ticket(_) => {
            MandrillStatus::Unauthorized
        }
        IdentityError::StaleGrant => MandrillStatus::StaleGrant,
        IdentityError::MissingCapability(_) | IdentityError::MissingPolicy(_) => {
            MandrillStatus::MissingCapability
        }
        IdentityError::Policy(status) => match *status {
            StatusCode::UNAUTHORIZED => MandrillStatus::Unauthorized,
            StatusCode::FORBIDDEN => MandrillStatus::Forbidden,
            StatusCode::NOT_FOUND => MandrillStatus::NotFound,
            StatusCode::CONFLICT => MandrillStatus::Conflict,
            _ => MandrillStatus::InvalidArg,
        },
        IdentityError::Configuration(_) | IdentityError::WrongConfiguration => {
            MandrillStatus::InvalidArg
        }
        IdentityError::Native(res) => {
            if res.errors().iter().any(|e| e.code() == "PasswordMismatch") {
                MandrillStatus::Unauthorized
            } else if is_conflict_result(res) {
                MandrillStatus::Conflict
            } else if is_not_found_result(res) {
                MandrillStatus::NotFound
            } else {
                MandrillStatus::InvalidArg
            }
        }
        IdentityError::Store(se) => {
            if is_conflict_in_chain(se) {
                MandrillStatus::Conflict
            } else {
                MandrillStatus::IoError
            }
        }
        IdentityError::Sql(sql_e) => crate::sql::map_sql_error(sql_e),
        IdentityError::Admission(_) => MandrillStatus::NoSlot,
        IdentityError::Record(re) => map_record_error(re),
        IdentityError::Input(_) | IdentityError::Token(_) => MandrillStatus::ProtocolError,
    }
}

#[must_use]
pub fn uuid_bytes_to_u64(bytes: &[u8; 16]) -> u64 {
    let arr = bytes.first_chunk::<8>().copied().unwrap_or([1; 8]);
    let val = u64::from_le_bytes(arr);
    if val == 0 { 1 } else { val }
}

pub fn push_u32(out: &mut Vec<u8>, n: usize) {
    let v = u32::try_from(n).unwrap_or(u32::MAX);
    out.extend_from_slice(&v.to_le_bytes());
}

pub fn push_str(out: &mut Vec<u8>, s: &str) {
    push_u32(out, s.len());
    out.extend_from_slice(s.as_bytes());
}

pub fn take_u32(bytes: &[u8], pos: &mut usize) -> Result<u32, MandrillStatus> {
    let sl = bytes
        .get(*pos..*pos + 4)
        .ok_or(MandrillStatus::Unauthorized)?;
    let arr: [u8; 4] = sl.try_into().map_err(|_| MandrillStatus::Unauthorized)?;
    *pos += 4;
    Ok(u32::from_le_bytes(arr))
}

pub fn take_str(bytes: &[u8], pos: &mut usize) -> Result<String, MandrillStatus> {
    let len = usize::try_from(take_u32(bytes, pos)?).map_err(|_| MandrillStatus::Unauthorized)?;
    let end = pos.checked_add(len).ok_or(MandrillStatus::Unauthorized)?;
    let sl = bytes.get(*pos..end).ok_or(MandrillStatus::Unauthorized)?;
    *pos = end;
    core::str::from_utf8(sl)
        .map(ToOwned::to_owned)
        .map_err(|_| MandrillStatus::Unauthorized)
}

// ---------------------------------------------------------------------------
// Pure RFC 4648 Base64 (Standard & URL-safe unpadded, zero direct deps)
// ---------------------------------------------------------------------------

const B64_STD: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
const B64_URL: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

fn encode_base64_with(input: &[u8], table: &[u8; 64], pad: bool) -> String {
    let mut out = String::with_capacity(input.len().div_ceil(3).saturating_mul(4));
    for chunk in input.chunks(3) {
        let b0 = chunk.first().copied().unwrap_or(0);
        let b1 = chunk.get(1).copied().unwrap_or(0);
        let b2 = chunk.get(2).copied().unwrap_or(0);
        let n = (u32::from(b0) << 16) | (u32::from(b1) << 8) | u32::from(b2);
        let i0 = usize::try_from((n >> 18) & 0x3F).unwrap_or(0);
        let i1 = usize::try_from((n >> 12) & 0x3F).unwrap_or(0);
        let i2 = usize::try_from((n >> 6) & 0x3F).unwrap_or(0);
        let i3 = usize::try_from(n & 0x3F).unwrap_or(0);
        if let Some(&c) = table.get(i0) {
            out.push(char::from(c));
        }
        if let Some(&c) = table.get(i1) {
            out.push(char::from(c));
        }
        if chunk.len() > 1 {
            if let Some(&c) = table.get(i2) {
                out.push(char::from(c));
            }
        } else if pad {
            out.push('=');
        }
        if chunk.len() > 2 {
            if let Some(&c) = table.get(i3) {
                out.push(char::from(c));
            }
        } else if pad {
            out.push('=');
        }
    }
    out
}

#[must_use]
pub fn base64_std_encode(input: &[u8]) -> String {
    encode_base64_with(input, B64_STD, true)
}

#[must_use]
pub fn base64_url_encode(input: &[u8]) -> String {
    encode_base64_with(input, B64_URL, false)
}

const fn b64_val(byte: u8) -> Option<u8> {
    match byte {
        b'A'..=b'Z' => Some(byte - b'A'),
        b'a'..=b'z' => Some(byte - b'a' + 26),
        b'0'..=b'9' => Some(byte - b'0' + 52),
        b'+' | b'-' => Some(62),
        b'/' | b'_' => Some(63),
        _ => None,
    }
}

pub fn base64_url_decode(input: &str) -> Result<Vec<u8>, MandrillStatus> {
    let trimmed = input.trim().trim_end_matches('=');
    let bytes = trimmed.as_bytes();
    if bytes.len() % 4 == 1 {
        return Err(MandrillStatus::InvalidArg);
    }
    let mut out = Vec::with_capacity((bytes.len() / 4) * 3 + 3);
    for chunk in bytes.chunks(4) {
        let mut vals = [0_u8; 4];
        for (slot, &b) in vals.iter_mut().zip(chunk.iter()) {
            *slot = b64_val(b).ok_or(MandrillStatus::InvalidArg)?;
        }
        let Some(&v0) = vals.first() else {
            return Err(MandrillStatus::InvalidArg);
        };
        let Some(&v1) = vals.get(1) else {
            return Err(MandrillStatus::InvalidArg);
        };
        out.push((v0 << 2) | (v1 >> 4));
        if let Some(&v2) = vals.get(2)
            && chunk.len() > 2
        {
            out.push((v1 << 4) | (v2 >> 2));
            if let Some(&v3) = vals.get(3)
                && chunk.len() > 3
            {
                out.push((v2 << 6) | v3);
            }
        }
    }
    Ok(out)
}

// ---------------------------------------------------------------------------
// Strictly Redacted Effect-Native OTel Helpers (`effect_server_identity::*`)
// ---------------------------------------------------------------------------

/// Compute a 64-bit FNV-1a hex hash of an identifier (NEVER logs raw emails/usernames/PII).
#[must_use]
pub fn redact_subject_hash(raw: &str) -> StackFmt<16> {
    const FNV_OFFSET: u64 = 0xcbf2_9ce4_8422_2325;
    const FNV_PRIME: u64 = 0x0100_0000_01b3;
    let mut hash = FNV_OFFSET;
    for b in raw.trim().bytes() {
        hash ^= u64::from(b.to_ascii_lowercase());
        hash = hash.wrapping_mul(FNV_PRIME);
    }
    let mut buf = StackFmt::<16>::new();
    let _ = memory_write! {
        into: buf,
        format: format_args!("{hash:016x}"),
    };
    buf
}

/// Truncate an opaque identifier or security stamp to at most 8 UTF-8 bytes
/// (NEVER logs raw tokens, cookies, passwords, or full credentials).
#[must_use]
pub fn redact_opaque_id(raw: &str) -> StackFmt<8> {
    let trimmed = raw.trim();
    let mut buf = StackFmt::<8>::new();
    if trimmed.is_empty() {
        let _ = memory_write! {
            into: buf,
            format: format_args!("missing"),
        };
        return buf;
    }
    let mut end = trimmed.len().min(8);
    while end > 0 && !trimmed.is_char_boundary(end) {
        end -= 1;
    }
    let slice = if end == 0 {
        "missing"
    } else {
        trimmed.get(..end).unwrap_or("missing")
    };
    let _ = memory_write! {
        into: buf,
        format: format_args!("{slice}"),
    };
    buf
}

fn format_method_upper(method: &str) -> StackFmt<16> {
    let mut buf = StackFmt::<16>::new();
    for ch in method.trim().chars() {
        let upper = ch.to_ascii_uppercase();
        if memory_write! {
            into: buf,
            format: format_args!("{upper}"),
        }
        .is_err()
        {
            break;
        }
    }
    buf
}

/// Emit `identity.capability.missing` (`WARN`) on target `effect_server_identity::capabilities`.
pub fn log_identity_capability_missing(
    env: &Arc<MandrillRuntimeEnv>,
    capability: &'static str,
    context: &'static str,
) {
    env.otel_emit_borrowed(
        LogLevel::Warn,
        "effect_server_identity::capabilities",
        "identity.capability.missing",
        &[
            ("capability", SinkFieldValue::Str(capability)),
            ("context", SinkFieldValue::Str(context)),
        ],
    );
}

/// Emit `identity.csrf.rejected` (`WARN`) and increment `identity_csrf_rejections_total`.
pub fn log_identity_csrf_rejected_sync(
    env: &Arc<MandrillRuntimeEnv>,
    reason: &'static str,
    method: &str,
) {
    env.otel_record_metric_once(
        "identity_csrf_rejections_total",
        MetricKind::Counter,
        &[("reason", reason)],
        MetricValue::Counter(1),
    );
    let method_upper = format_method_upper(method);
    env.otel_emit_borrowed(
        LogLevel::Warn,
        "effect_server_identity::authority",
        "identity.csrf.rejected",
        &[
            ("reason", SinkFieldValue::Str(reason)),
            ("method", SinkFieldValue::Str(method_upper.as_str())),
        ],
    );
}

/// Emit `identity.grant.stale` (`WARN`) and increment `identity_stale_grants_total`.
pub fn log_identity_grant_stale_sync(
    env: &Arc<MandrillRuntimeEnv>,
    expected_stamp: &str,
    actual_stamp: &str,
    reason: &'static str,
) {
    env.otel_record_metric_once(
        "identity_stale_grants_total",
        MetricKind::Counter,
        &[("reason", reason)],
        MetricValue::Counter(1),
    );
    let expected = redact_opaque_id(expected_stamp);
    let actual = redact_opaque_id(actual_stamp);
    env.otel_emit_borrowed(
        LogLevel::Warn,
        "effect_server_identity::authority",
        "identity.grant.stale",
        &[
            ("expected_stamp", SinkFieldValue::Str(expected.as_str())),
            ("actual_stamp", SinkFieldValue::Str(actual.as_str())),
            ("reason", SinkFieldValue::Str(reason)),
        ],
    );
}

/// Emit `identity.access.denied` (`WARN`, `status=403`) and increment `identity_rbac_denials_total`.
pub fn log_identity_access_denied_sync(
    env: &Arc<MandrillRuntimeEnv>,
    reason: &'static str,
    actor_id: &str,
) {
    env.otel_record_metric_once(
        "identity_rbac_denials_total",
        MetricKind::Counter,
        &[("reason", reason)],
        MetricValue::Counter(1),
    );
    let actor = redact_opaque_id(actor_id);
    env.otel_emit_borrowed(
        LogLevel::Warn,
        "effect_server_identity::endpoints",
        "identity.access.denied",
        &[
            ("status", SinkFieldValue::I64(403_i64)),
            ("reason", SinkFieldValue::Str(reason)),
            ("actor", SinkFieldValue::Str(actor.as_str())),
        ],
    );
}

/// Emit `identity.login.failed` (and `identity.login.locked` when locked) + Golden Signal metrics.
pub fn log_identity_login_failed_sync(
    env: &Arc<MandrillRuntimeEnv>,
    subject_raw: &str,
    reason: &'static str,
    attempts: u32,
    locked: bool,
) {
    env.otel_record_metric_once(
        "identity_logins_total",
        MetricKind::Counter,
        &[("outcome", "failed"), ("reason", reason)],
        MetricValue::Counter(1),
    );
    let subject_hash = redact_subject_hash(subject_raw);
    if locked {
        env.otel_record_metric_once(
            "identity_lockouts_total",
            MetricKind::Counter,
            &[("reason", "account_locked")],
            MetricValue::Counter(1),
        );
        env.otel_emit_borrowed(
            LogLevel::Warn,
            "effect_server_identity::workflows",
            "identity.login.locked",
            &[
                ("subject_hash", SinkFieldValue::Str(subject_hash.as_str())),
                ("attempts", SinkFieldValue::I64(i64::from(attempts))),
                ("locked", SinkFieldValue::Bool(true)),
                ("reason", SinkFieldValue::Str("account_locked")),
            ],
        );
    }
    env.otel_emit_borrowed(
        LogLevel::Warn,
        "effect_server_identity::workflows",
        "identity.login.failed",
        &[
            ("subject_hash", SinkFieldValue::Str(subject_hash.as_str())),
            ("reason", SinkFieldValue::Str(reason)),
            ("attempts", SinkFieldValue::I64(i64::from(attempts))),
            ("locked", SinkFieldValue::Bool(locked)),
        ],
    );
}

/// Record `identity_logins_total` for succeeded / pending-MFA logins.
pub fn record_identity_login_metric_sync(
    env: &Arc<MandrillRuntimeEnv>,
    outcome: &'static str,
    reason: &'static str,
) {
    env.otel_record_metric_once(
        "identity_logins_total",
        MetricKind::Counter,
        &[("outcome", outcome), ("reason", reason)],
        MetricValue::Counter(1),
    );
}

/// Emit `identity.mfa.failed` (`WARN`) on target `effect_server_identity::workflows`.
pub fn log_identity_mfa_failed_sync(
    env: &Arc<MandrillRuntimeEnv>,
    stage: &'static str,
    reason: &'static str,
) {
    env.otel_emit_borrowed(
        LogLevel::Warn,
        "effect_server_identity::workflows",
        "identity.mfa.failed",
        &[
            ("stage", SinkFieldValue::Str(stage)),
            ("reason", SinkFieldValue::Str(reason)),
        ],
    );
}

/// Emit `identity.session.revoked` (`INFO`) on target `effect_server_identity::workflows`.
pub fn log_identity_session_revoked_sync(
    env: &Arc<MandrillRuntimeEnv>,
    session_id: &str,
    actor_id: &str,
    reason: &'static str,
) {
    let sid = redact_opaque_id(session_id);
    let actor = redact_opaque_id(actor_id);
    env.otel_emit_borrowed(
        LogLevel::Info,
        "effect_server_identity::workflows",
        "identity.session.revoked",
        &[
            ("sid", SinkFieldValue::Str(sid.as_str())),
            ("actor", SinkFieldValue::Str(actor.as_str())),
            ("reason", SinkFieldValue::Str(reason)),
        ],
    );
}

/// Emit `identity.delivery.failed` (`ERROR`) on target `effect_server_identity::services`.
pub fn log_identity_delivery_failed_sync(
    env: &Arc<MandrillRuntimeEnv>,
    kind: &str,
    status: MandrillStatus,
    dur_ms: f64,
) {
    let err = mandrill_status_code_str(status);
    env.otel_emit_borrowed(
        LogLevel::Error,
        "effect_server_identity::services",
        "identity.delivery.failed",
        &[
            ("kind", SinkFieldValue::Str(kind)),
            ("err", SinkFieldValue::Str(err)),
            ("dur_ms", SinkFieldValue::F64(dur_ms)),
        ],
    );
}
