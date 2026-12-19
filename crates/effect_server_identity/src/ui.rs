//! Unstyled `@ui-sdk/web` HTML renderer for `identity_rs` account flows over `effect_html`.
//!
//! Renders all 14 `IdentityUiPage` flows (including external-login MFA completion) using
//! light-DOM `@ui-sdk/web` (`0.1.0-beta.25`) custom elements, zero hardcoded CSS or utility
//! classes, zero inline `<script>` bodies, and consumer-owned regional memory (`Memory<'static>`
//! or `Request::take_prepared_output_buffer()`).

use axum::body::Bytes as AxumBytes;
use axum::response::{IntoResponse, Response};
use effect::Effect;
use effect::memory::{Buffer, Bytes, Memory, MemoryError, RegionId};
use effect_html::compose::{HtmlWriter, block};
use effect_html::server::html_content_type;
use effect_html::sink::HtmlSink;
use effect_html::ui_sdk::{
    UiAlertDialog, UiButton, UiCheckboxField, UiField, UiInput, UiNavigationMenu,
    UiNavigationMenuLink, UiOtpInput, UiPasswordInput, UiSdkCspMeta,
};
use effect_html::{
    HtmlAttrs, HtmlError, HtmlNode, HtmlRef, SharedHtml, html, html_component, render_to_buffer,
    reply_with_error,
};
use effect_server::{HasRequest, Reply, ServerError};
use http::StatusCode;
use http::header::CONTENT_TYPE;
use identity_rs::identity::axum::LocalReturnUrl;
use identity_rs::identity::ui::{IdentityUiPage, IdentityUiQuery, IdentityUiRenderer};
use std::fmt;
use std::sync::Arc;

/// Account navigation links matching `identity_rs::identity::ui::identity_ui_router`.
const NAV_LINKS: [(IdentityUiPage, &str, &str); 10] = [
    (IdentityUiPage::Login, "/identity/ui/login", "Login"),
    (
        IdentityUiPage::Register,
        "/identity/ui/register",
        "Register",
    ),
    (IdentityUiPage::ManageInfo, "/identity/ui/manage", "Account"),
    (
        IdentityUiPage::ManageTwoFactor,
        "/identity/ui/manage/two-factor",
        "2FA",
    ),
    (
        IdentityUiPage::ManagePasskeys,
        "/identity/ui/manage/passkeys",
        "Passkeys",
    ),
    (
        IdentityUiPage::ForgotPassword,
        "/identity/ui/forgot-password",
        "Reset password",
    ),
    (
        IdentityUiPage::ResendConfirmationEmail,
        "/identity/ui/resend-confirmation",
        "Confirm email",
    ),
    (
        IdentityUiPage::ManageExternalLogins,
        "/identity/ui/manage/external-logins",
        "External logins",
    ),
    (
        IdentityUiPage::ManagePersonalData,
        "/identity/ui/manage/personal-data",
        "Personal data",
    ),
    (IdentityUiPage::Logout, "/identity/ui/logout", "Logout"),
];

/// Consumer-owned configuration for [`EffectHtmlIdentityUiRenderer`].
///
/// All regional memory parameters (`memory`, `region`, `page_capacity`) and document language
/// (`lang`) are supplied explicitly by the consumer with zero implicit defaults or global-heap
/// fallbacks.
///
/// For `axum` routes via [`IdentityUiRenderer::render`], prepare `memory` with
/// `MemoryPolicy::BoundedAllocation` and a partition sized via
/// `effect_html::demand::HtmlRenderDemand::exact_fit(page_capacity)`.
/// For `effect_server` endpoints using [`EffectHtmlIdentityUiRenderer::page_reply`], pages render
/// directly into `Request::take_prepared_output_buffer()`.
#[derive(Clone)]
pub struct EffectHtmlIdentityUiConfig {
    /// Consumer's sealed regional `Memory<'static>` backing `IdentityUiRenderer::render`.
    pub memory: Arc<Memory<'static>>,
    /// Dedicated regional partition charged for rendered identity HTML pages.
    pub region: RegionId,
    /// Explicit per-page output byte budget (zero magic defaults or silent clamps).
    pub page_capacity: Bytes,
    /// BCP 47 document language tag emitted on `<html lang="...">` (for example `"en"`).
    pub lang: Arc<str>,
    /// Consumer-supplied `<head>` additions (stylesheets, `<link>` tags, metadata).
    pub head: SharedHtml,
    /// Optional `CSP` nonce emitted via [`UiSdkCspMeta`] and attached to external `<script>` tags.
    pub csp_nonce: Option<Arc<str>>,
    /// Optional external ES-module script URL for `@ui-sdk/web` custom-element definitions.
    pub ui_sdk_script_src: Option<Arc<str>>,
    /// Optional external script URL for the identity `JSON` form and passkey controller.
    pub controller_script_src: Option<Arc<str>>,
}

impl EffectHtmlIdentityUiConfig {
    /// Construct a configuration from an owned regional [`Memory`] and explicit bounds.
    #[must_use]
    pub fn new(
        memory: Memory<'static>,
        region: RegionId,
        page_capacity: Bytes,
        lang: impl Into<Arc<str>>,
    ) -> Self {
        Self::with_shared_memory(Arc::new(memory), region, page_capacity, lang)
    }

    /// Construct a configuration sharing an existing `Arc<Memory<'static>>` handle.
    #[must_use]
    pub fn with_shared_memory(
        memory: Arc<Memory<'static>>,
        region: RegionId,
        page_capacity: Bytes,
        lang: impl Into<Arc<str>>,
    ) -> Self {
        Self {
            memory,
            region,
            page_capacity,
            lang: lang.into(),
            head: SharedHtml::empty(),
            csp_nonce: None,
            ui_sdk_script_src: None,
            controller_script_src: None,
        }
    }

    /// Attach consumer `<head>` nodes (such as stylesheet `<link>` elements).
    #[must_use]
    pub fn with_head(mut self, head: SharedHtml) -> Self {
        self.head = head;
        self
    }

    /// Configure the per-render `CSP` nonce emitted on [`UiSdkCspMeta`] and external `<script>` tags.
    #[must_use]
    pub fn with_csp_nonce(mut self, nonce: impl Into<Arc<str>>) -> Self {
        self.csp_nonce = Some(nonce.into());
        self
    }

    /// Configure the external `@ui-sdk/web` module script URL (`<script type="module" src=... defer>`).
    #[must_use]
    pub fn with_ui_sdk_script_src(mut self, src: impl Into<Arc<str>>) -> Self {
        self.ui_sdk_script_src = Some(src.into());
        self
    }

    /// Configure the external identity form/passkey controller script URL (`<script src=... defer>`).
    #[must_use]
    pub fn with_controller_script_src(mut self, src: impl Into<Arc<str>>) -> Self {
        self.controller_script_src = Some(src.into());
        self
    }
}

impl fmt::Debug for EffectHtmlIdentityUiConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("EffectHtmlIdentityUiConfig")
            .field("memory", &self.memory.report())
            .field("region", &self.region)
            .field("page_capacity", &self.page_capacity)
            .field("lang", &self.lang)
            .field("head", &self.head)
            .field("csp_nonce", &self.csp_nonce.as_ref().map(|_| "<redacted>"))
            .field("ui_sdk_script_src", &self.ui_sdk_script_src)
            .field("controller_script_src", &self.controller_script_src)
            .finish()
    }
}

/// Unstyled `@ui-sdk/web` renderer for all 14 `identity_rs` account flows over `effect_html`.
///
/// Rendering performs no authentication or account mutation; all untrusted [`IdentityUiQuery`]
/// fields are escaped through `effect_html` and `returnUrl` is gated by [`LocalReturnUrl::parse`].
#[derive(Clone, Debug)]
pub struct EffectHtmlIdentityUiRenderer {
    config: Arc<EffectHtmlIdentityUiConfig>,
}

impl EffectHtmlIdentityUiRenderer {
    /// Create a renderer backed by `config`.
    #[must_use]
    pub fn new(config: EffectHtmlIdentityUiConfig) -> Self {
        Self {
            config: Arc::new(config),
        }
    }

    /// Borrow the active renderer configuration.
    #[must_use]
    pub fn config(&self) -> &EffectHtmlIdentityUiConfig {
        self.config.as_ref()
    }

    /// Build a zero-heap composable [`HtmlNode`] for `page` and `query`.
    #[must_use]
    pub fn page_node<'a>(
        &'a self,
        page: IdentityUiPage,
        query: &'a IdentityUiQuery,
    ) -> impl HtmlNode + 'a {
        let config = self.config.as_ref();
        html! {
            IdentityPageShell config=(config) page=(page) query=(query) {
                @match page {
                    IdentityUiPage::Register => {
                        RegisterForm query=(query);
                    }
                    IdentityUiPage::Login => {
                        LoginForm query=(query);
                    }
                    IdentityUiPage::Logout => {
                        (block(write_logout_form))
                    }
                    IdentityUiPage::ForgotPassword => {
                        ForgotPasswordForm query=(query);
                    }
                    IdentityUiPage::ResetPassword => {
                        ResetPasswordForm query=(query);
                    }
                    IdentityUiPage::ResendConfirmationEmail => {
                        ResendConfirmationForm query=(query);
                    }
                    IdentityUiPage::ConfirmEmail => {
                        ConfirmEmailForm query=(query);
                    }
                    IdentityUiPage::ManageInfo => {
                        ManageInfoForm query=(query);
                    }
                    IdentityUiPage::ManageTwoFactor => {
                        (block(write_two_factor_forms))
                    }
                    IdentityUiPage::ManagePasskeys => {
                        (block(write_passkey_forms))
                    }
                    IdentityUiPage::ManageExternalLogins => {
                        (block(write_external_login_forms))
                    }
                    IdentityUiPage::ManagePersonalData => {
                        (block(write_personal_data_forms))
                    }
                    IdentityUiPage::Lockout => {
                        StatusNotice message="Account locked out";
                    }
                    IdentityUiPage::AccessDenied => {
                        StatusNotice message="Access denied";
                    }
                }
            }
        }
    }

    /// Render `page` directly into the active request's prepared regional output buffer via
    /// `effect_html::reply_with_error` with zero intermediate heap `String`.
    pub fn page_reply<E, R>(
        &self,
        page: IdentityUiPage,
        query: IdentityUiQuery,
        on_error: impl Fn(HtmlError) -> E + Send + Sync + 'static,
    ) -> Effect<Reply<E, R>, E, R>
    where
        E: Send + 'static,
        R: HasRequest + Send + Sync + 'static,
    {
        let on_error = Arc::new(on_error);
        let on_server_error = Arc::clone(&on_error);
        self.page_reply_with_error(
            page,
            query,
            move |err| on_error(err),
            move |server_err| {
                let mem = if let ServerError::Memory(mem) = server_err {
                    mem
                } else {
                    MemoryError::UnsupportedRunContract
                };
                on_server_error(HtmlError::Memory(mem))
            },
        )
    }

    /// Render `page` directly into the active request's prepared regional output buffer with
    /// distinct [`HtmlError`] and [`ServerError`] error mappers.
    pub fn page_reply_with_error<E, R, FHtml, FServer>(
        &self,
        page: IdentityUiPage,
        query: IdentityUiQuery,
        on_html: FHtml,
        on_server: FServer,
    ) -> Effect<Reply<E, R>, E, R>
    where
        E: Send + 'static,
        R: HasRequest + Send + Sync + 'static,
        FHtml: Fn(HtmlError) -> E + Send + Sync + 'static,
        FServer: Fn(ServerError) -> E + Send + Sync + 'static,
    {
        reply_with_error(
            OwnedIdentityPage {
                renderer: self.clone(),
                page,
                query,
            },
            on_html,
            on_server,
        )
    }
}

/// Owned lazy page node transferring the renderer and query into `effect_html::reply_with_error`.
struct OwnedIdentityPage {
    renderer: EffectHtmlIdentityUiRenderer,
    page: IdentityUiPage,
    query: IdentityUiQuery,
}

impl HtmlNode for OwnedIdentityPage {
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        self.renderer
            .page_node(self.page, &self.query)
            .render_into(sink);
    }
}

/// Zero-copy owner transferring an exact-fit regional [`Buffer`] into `axum::body::Bytes`.
struct RegionalBufferOwner(Buffer<'static>);

impl AsRef<[u8]> for RegionalBufferOwner {
    #[inline]
    fn as_ref(&self) -> &[u8] {
        self.0.as_slice()
    }
}

impl IdentityUiRenderer for EffectHtmlIdentityUiRenderer {
    type Output = Response;

    fn render(&self, page: IdentityUiPage, query: &IdentityUiQuery) -> Self::Output {
        render_to_buffer(
            self.config.memory.as_ref(),
            self.config.region,
            self.page_node(page, query),
            self.config.page_capacity,
        )
        .map_or_else(
            |_| {
                (
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "identity UI render failed",
                )
                    .into_response()
            },
            |buffer| {
                let body = AxumBytes::from_owner(RegionalBufferOwner(buffer));
                (
                    StatusCode::OK,
                    [(CONTENT_TYPE, html_content_type())],
                    body,
                )
                    .into_response()
            },
        )
    }
}

#[must_use]
const fn page_heading(page: IdentityUiPage, query: &IdentityUiQuery) -> &'static str {
    if matches!(page, IdentityUiPage::Login) && matches!(query.external_mfa, Some(true)) {
        "Complete external sign-in"
    } else {
        page.title()
    }
}

#[html_component]
fn IdentityPageShell<'a>(
    config: &'a EffectHtmlIdentityUiConfig,
    page: IdentityUiPage,
    query: &'a IdentityUiQuery,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    let heading = page_heading(page, query);
    html! {
        @doctype
        html lang=(config.lang) {
            head {
                meta charset="utf-8";
                meta name="viewport" content="width=device-width, initial-scale=1";
                title { (heading) }
                @if let Some(nonce) = config.csp_nonce.as_deref() {
                    UiSdkCspMeta nonce=(nonce);
                }
                (config.head)
                @if let Some(src) = config.ui_sdk_script_src.as_deref() {
                    script type="module" src=(src) nonce=[config.csp_nonce] defer;
                }
                @if let Some(src) = config.controller_script_src.as_deref() {
                    script src=(src) nonce=[config.csp_nonce] defer;
                }
            }
            body {
                a href="#identity-content" data-identity-part="skip-link" {
                    "Skip to account content"
                }
                main data-identity-part="shell" {
                    UiNavigationMenu label="Account navigation" data-identity-part="nav" {
                        @for (item_page, href, label) in NAV_LINKS {
                            @let current = (page == item_page).then_some("page");
                            UiNavigationMenuLink href=(href) aria-current=[current] {
                                (label)
                            }
                        }
                    }
                    section #identity-content tabindex="-1" data-identity-part="panel" {
                        h1 { (heading) }
                        @if let Some(message) = query.message.as_deref().filter(|msg| !msg.is_empty()) {
                            p role="status" data-identity-part="message" { (message) }
                        }
                        p #identity-status role="status" aria-live="polite" {}
                        div #identity-errors role="alert" tabindex="-1" hidden {}
                        div #identity-result {}
                        (children)
                        noscript {
                            p { "Enable JavaScript to use account forms and passkeys." }
                        }
                    }
                }
            }
        }
    }
}

#[html_component]
fn IdentityForm<'a>(
    method: &'a str,
    #[prop(optional)] action: Option<&'a str>,
    #[prop(default)] json: bool,
    #[prop(optional)] override_method: Option<&'a str>,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    let destructive = override_method == Some("DELETE");
    html! {
        form
            method=(method)
            action=[action]
            data-method=[override_method]
            data-identity-json-form[json]
            data-identity-form
            data-destructive[destructive]
            ..attrs
        {
            (children)
        }
    }
}

#[html_component]
fn RegisterForm<'a>(query: &'a IdentityUiQuery) -> impl HtmlNode + 'a {
    html! {
        IdentityForm method="post" action="/identity/register" json {
            UiField name="email" label="Email" required {
                UiInput
                    name="email"
                    input-type="email"
                    value=[query.email]
                    autocomplete="email"
                    required;
            }
            UiField name="password" label="Password" required {
                UiPasswordInput
                    name="password"
                    autocomplete="new-password"
                    required;
            }
            UiButton button-type="submit" { "Register" }
        }
    }
}

#[html_component]
fn LoginForm<'a>(query: &'a IdentityUiQuery) -> impl HtmlNode + 'a {
    let is_external_mfa = query.external_mfa == Some(true);
    let safe_return = if is_external_mfa {
        None
    } else {
        query
            .return_url
            .as_deref()
            .filter(|value| LocalReturnUrl::parse(*value).is_ok())
    };
    html! {
        @if is_external_mfa {
            (block(write_external_mfa_form))
        } @else {
            IdentityForm method="post" action="/identity/login?useSessionCookies=true" json {
                UiField name="email" label="Email" required {
                    UiInput
                        name="email"
                        input-type="email"
                        value=[query.email]
                        autocomplete="email"
                        required;
                }
                UiField name="password" label="Password" required {
                    UiPasswordInput
                        name="password"
                        autocomplete="current-password"
                        required;
                }
                UiField name="twoFactorCode" label="Two-factor code" {
                    UiOtpInput name="twoFactorCode";
                }
                UiField name="twoFactorRecoveryCode" label="Recovery code" {
                    UiInput
                        name="twoFactorRecoveryCode"
                        input-type="text"
                        autocomplete="off"
                        data-agent-secret;
                }
                UiCheckboxField name="rememberMachine" label="Remember machine";
                @if let Some(return_url) = safe_return {
                    input type="hidden" name="returnUrl" value=(return_url);
                }
                UiButton button-type="submit" { "Login" }
            }
        }
    }
}

fn write_external_mfa_form(writer: &mut HtmlWriter<'_, '_>) {
    writer.emit(&html! {
        IdentityForm
            method="post"
            action="/identity/external/mfa"
            aria-describedby="external-factor-help"
        {
            p #external-factor-help {
                "Enter your authenticator code or one recovery code. If this attempt fails, start external sign-in again."
            }
            UiField name="twoFactorCode" label="Two-factor code (choose one)" {
                UiOtpInput name="twoFactorCode";
            }
            UiField name="twoFactorRecoveryCode" label="Recovery code (choose one)" {
                UiInput
                    name="twoFactorRecoveryCode"
                    input-type="text"
                    autocomplete="off"
                    data-agent-secret;
            }
            UiButton button-type="submit" { "Complete sign-in" }
        }
    });
}

fn write_logout_form(writer: &mut HtmlWriter<'_, '_>) {
    writer.emit(&html! {
        IdentityForm method="post" action="/identity/logout" json {
            UiButton button-type="submit" { "Logout" }
        }
    });
}

#[html_component]
fn ForgotPasswordForm<'a>(query: &'a IdentityUiQuery) -> impl HtmlNode + 'a {
    html! {
        IdentityForm method="post" action="/identity/forgotPassword" json {
            UiField name="email" label="Email" required {
                UiInput
                    name="email"
                    input-type="email"
                    value=[query.email]
                    autocomplete="email"
                    required;
            }
            UiButton button-type="submit" { "Send reset code" }
        }
    }
}

#[html_component]
fn ResetPasswordForm<'a>(query: &'a IdentityUiQuery) -> impl HtmlNode + 'a {
    html! {
        IdentityForm method="post" action="/identity/resetPassword" json {
            UiField name="email" label="Email" required {
                UiInput
                    name="email"
                    input-type="email"
                    value=[query.email]
                    autocomplete="email"
                    required;
            }
            UiField name="resetCode" label="Reset code" required {
                UiInput
                    name="resetCode"
                    input-type="text"
                    value=[query.code]
                    autocomplete="one-time-code"
                    required
                    data-agent-secret;
            }
            UiField name="newPassword" label="New password" required {
                UiPasswordInput
                    name="newPassword"
                    autocomplete="new-password"
                    required;
            }
            UiButton button-type="submit" { "Reset password" }
        }
    }
}

#[html_component]
fn ResendConfirmationForm<'a>(query: &'a IdentityUiQuery) -> impl HtmlNode + 'a {
    html! {
        IdentityForm method="post" action="/identity/resendConfirmationEmail" json {
            UiField name="email" label="Email" required {
                UiInput
                    name="email"
                    input-type="email"
                    value=[query.email]
                    autocomplete="email"
                    required;
            }
            UiButton button-type="submit" { "Resend confirmation" }
        }
    }
}

#[html_component]
fn ConfirmEmailForm<'a>(query: &'a IdentityUiQuery) -> impl HtmlNode + 'a {
    html! {
        IdentityForm method="get" action="/identity/confirmEmail" {
            UiField name="userId" label="User ID" required {
                UiInput
                    name="userId"
                    input-type="text"
                    value=[query.user_id]
                    required;
            }
            UiField name="code" label="Code" required {
                UiInput
                    name="code"
                    input-type="text"
                    value=[query.code]
                    autocomplete="one-time-code"
                    required
                    data-agent-secret;
            }
            UiField name="changedEmail" label="Changed email" {
                UiInput
                    name="changedEmail"
                    input-type="text"
                    value=[query.changed_email];
            }
            UiButton button-type="submit" { "Confirm email" }
        }
    }
}

#[html_component]
fn ManageInfoForm<'a>(query: &'a IdentityUiQuery) -> impl HtmlNode + 'a {
    html! {
        IdentityForm method="post" action="/identity/manage/info" json {
            UiField name="newEmail" label="New email" {
                UiInput
                    name="newEmail"
                    input-type="email"
                    value=[query.email]
                    autocomplete="email";
            }
            UiField name="oldPassword" label="Current password" {
                UiPasswordInput
                    name="oldPassword"
                    autocomplete="current-password";
            }
            UiField name="newPassword" label="New password" {
                UiPasswordInput
                    name="newPassword"
                    autocomplete="new-password";
            }
            UiButton button-type="submit" { "Save account" }
        }
    }
}

fn write_two_factor_forms(writer: &mut HtmlWriter<'_, '_>) {
    writer.emit(&html! {
        p {
            "First show setup, add the shared key to your authenticator, then enable with its current code. Save recovery codes in a safe place."
        }
        IdentityForm method="post" action="/identity/manage/2fa" json {
            UiButton button-type="submit" { "Show setup and status" }
        }
        IdentityForm method="post" action="/identity/manage/2fa" json {
            input type="hidden" name="enable" value="true" data-boolean;
            UiField name="twoFactorCode" label="Authenticator code" required {
                UiOtpInput name="twoFactorCode" required;
            }
            UiButton button-type="submit" { "Enable two-factor authentication" }
        }
        IdentityForm method="post" action="/identity/manage/2fa" json {
            input type="hidden" name="enable" value="false" data-boolean;
            UiAlertDialog
                trigger-label="Disable two-factor authentication"
                title="Disable two-factor authentication?"
                description="Removes authenticator verification from sign-in until you re-enable it."
                confirm-label="Confirm disabling 2FA"
                confirm-prompt="Disables two-factor authentication on this account";
        }
        IdentityForm method="post" action="/identity/manage/2fa" json {
            input type="hidden" name="resetRecoveryCodes" value="true" data-boolean;
            UiAlertDialog
                trigger-label="Replace recovery codes"
                title="Replace recovery codes?"
                description="Generates a new set of recovery codes and invalidates all previous recovery codes."
                confirm-label="Confirm replacing codes"
                confirm-prompt="Invalidates existing recovery codes and issues new ones";
        }
        IdentityForm method="post" action="/identity/manage/2fa" json {
            input type="hidden" name="resetSharedKey" value="true" data-boolean;
            UiAlertDialog
                trigger-label="Reset authenticator key"
                title="Reset authenticator key?"
                description="Replaces the shared authenticator secret and disables existing authenticator apps until reconfigured."
                confirm-label="Confirm key reset"
                confirm-prompt="Resets the authenticator shared key and invalidates existing authenticator setups";
        }
        IdentityForm method="post" action="/identity/manage/2fa" json {
            input type="hidden" name="forgetMachine" value="true" data-boolean;
            UiButton button-type="submit" { "Forget this browser" }
        }
    });
}

fn write_passkey_forms(writer: &mut HtmlWriter<'_, '_>) {
    writer.emit(&html! {
        p { "Use your device's passkey prompt to create a passkey or sign in." }
        form method="post" data-passkey="create" {
            UiField name="name" label="Passkey name" {
                UiInput name="name" input-type="text";
            }
            UiButton button-type="submit" { "Create a passkey" }
        }
        form method="post" data-passkey="get" {
            UiButton button-type="submit" { "Sign in with a passkey" }
        }
        IdentityForm method="get" action="/identity/manage/passkeys" {
            UiButton button-type="submit" { "List passkeys" }
        }
    });
}

fn write_external_login_forms(writer: &mut HtmlWriter<'_, '_>) {
    writer.emit(&html! {
        IdentityForm method="get" action="/identity/external/challenge" {
            UiField name="provider" label="Provider" required {
                UiInput name="provider" input-type="text" required;
            }
            UiField name="redirectUri" label="Return path" {
                UiInput
                    name="redirectUri"
                    input-type="text"
                    value="/identity/ui/manage/external-logins";
            }
            UiButton button-type="submit" { "Challenge" }
        }
        IdentityForm method="get" action="/identity/manage/external-logins" {
            UiButton button-type="submit" { "List external logins" }
        }
        IdentityForm
            method="post"
            action="/identity/manage/external-logins"
            json
            override-method="DELETE"
        {
            UiField name="loginProvider" label="Login provider" required {
                UiInput name="loginProvider" input-type="text" required;
            }
            UiField name="providerKey" label="Provider key" required {
                UiInput name="providerKey" input-type="text" required;
            }
            UiAlertDialog
                trigger-label="Remove login"
                title="Remove external login?"
                description="Unlinks this external login provider from your account."
                confirm-label="Unlink provider permanently"
                confirm-prompt="Removes the linked external login provider from this account";
        }
    });
}

fn write_personal_data_forms(writer: &mut HtmlWriter<'_, '_>) {
    writer.emit(&html! {
        IdentityForm method="get" action="/identity/manage/personal-data" {
            UiButton button-type="submit" { "Download personal data" }
        }
        IdentityForm
            method="post"
            action="/identity/manage/personal-data"
            json
            override-method="DELETE"
        {
            UiField name="password" label="Password" required {
                UiPasswordInput
                    name="password"
                    autocomplete="current-password"
                    required;
            }
            UiAlertDialog
                trigger-label="Delete account"
                title="Delete your account?"
                description="Permanently deletes your account and all associated personal data."
                confirm-label="Delete forever"
                confirm-prompt="Permanently deletes this account and all associated personal data";
        }
    });
}

#[html_component]
fn StatusNotice<'a>(message: &'a str) -> impl HtmlNode + 'a {
    html! {
        p data-identity-part="status" { (message) }
    }
}
