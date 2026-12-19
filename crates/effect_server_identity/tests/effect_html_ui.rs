//! Integration tests for `EffectHtmlIdentityUiRenderer` (`@ui-sdk/web` custom-element markup,
//! all 14 `IdentityUiPage` flows + `external_mfa`, XSS escaping, `LocalReturnUrl` validation,
//! CSP nonces & external scripts, zero inline CSS/JS, regional memory accounting, and
//! `identity_rs::identity::ui::identity_ui_router` Axum integration).

use axum::body::{Body, to_bytes};
use effect::memory::{Bytes, Memory, MemoryPlan, MemoryPolicy, Partition, RegionId};
use effect_html::demand::HtmlRenderDemand;
use effect_html::{HtmlError, SharedHtml, html, measure, render_to_buffer};
use effect_server::{RequestEnv, ServerError};
use effect_server_identity::{EffectHtmlIdentityUiConfig, EffectHtmlIdentityUiRenderer};
use http::header::CONTENT_TYPE;
use http::{Request as HttpRequest, StatusCode};
use identity_rs::identity::ui::{
    IdentityUiPage, IdentityUiQuery, IdentityUiRenderer, identity_ui_router,
};
use std::error::Error;
use tower::ServiceExt;

const PAGE_CAPACITY: Bytes = Bytes::new(32 * 1024);

fn ui_memory(page_capacity: Bytes) -> Result<(Memory<'static>, RegionId), Box<dyn Error>> {
    let region = RegionId::named("identity_ui_test");
    let demand = HtmlRenderDemand::exact_fit(page_capacity)?;
    let partitions = [Partition {
        id: region,
        capacity: demand.partition_bytes,
    }];
    let total = Bytes::new(demand.partition_bytes.get() + 64 * 1024);
    let plan = MemoryPlan::new(total, &partitions)?.policy(MemoryPolicy::BoundedAllocation);
    Ok((plan.prepare()?.seal(), region))
}

fn default_renderer(
    page_capacity: Bytes,
) -> Result<EffectHtmlIdentityUiRenderer, Box<dyn Error>> {
    let (memory, region) = ui_memory(page_capacity)?;
    let config = EffectHtmlIdentityUiConfig::new(memory, region, page_capacity, "en");
    Ok(EffectHtmlIdentityUiRenderer::new(config))
}

fn render_page_html(
    renderer: &EffectHtmlIdentityUiRenderer,
    page: IdentityUiPage,
    query: &IdentityUiQuery,
) -> Result<String, Box<dyn Error>> {
    let config = renderer.config();
    let buffer = render_to_buffer(
        config.memory.as_ref(),
        config.region,
        renderer.page_node(page, query),
        config.page_capacity,
    )?;
    Ok(std::str::from_utf8(buffer.as_slice())?.to_owned())
}

fn assert_no_inline_style_or_script(html: &str, label: &str) {
    assert!(!html.contains("<style"), "unexpected <style> in {label}");
    assert!(
        !html.contains("<script>"),
        "unexpected inline <script> in {label}"
    );
    for (idx, _) in html.match_indices("<script") {
        let Some(rest) = html.get(idx..) else {
            continue;
        };
        let Some(close_end) = rest.find("</script>") else {
            assert!(rest.contains("</script>"), "unclosed <script> in {label}");
            continue;
        };
        let Some(open_end) = rest.find('>') else {
            assert!(rest.contains('>'), "malformed <script> in {label}");
            continue;
        };
        let open_tag = rest.get(..=open_end).unwrap_or("");
        assert!(
            open_tag.contains("src=\""),
            "script tag missing src attribute in {label}: {open_tag}"
        );
        assert_eq!(
            open_end + 1,
            close_end,
            "inline script body forbidden in {label}"
        );
    }
}

fn assert_shell_and_navigation(html: &str, expected_heading: &str, label: &str) {
    let nav_hrefs = [
        "/identity/ui/login",
        "/identity/ui/register",
        "/identity/ui/manage",
        "/identity/ui/manage/two-factor",
        "/identity/ui/manage/passkeys",
        "/identity/ui/forgot-password",
        "/identity/ui/resend-confirmation",
        "/identity/ui/manage/external-logins",
        "/identity/ui/manage/personal-data",
        "/identity/ui/logout",
    ];
    let required_shell = [
        "<!DOCTYPE html><html lang=\"en\">",
        "<meta charset=\"utf-8\">",
        "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">",
        "<a href=\"#identity-content\" data-identity-part=\"skip-link\">Skip to account content</a>",
        "<main data-identity-part=\"shell\">",
        "<ui-navigation-menu aria-label=\"Account navigation\" data-identity-part=\"nav\"><ui-navigation-menu-list>",
        "<section id=\"identity-content\" tabindex=\"-1\" data-identity-part=\"panel\">",
        "<p id=\"identity-status\" role=\"status\" aria-live=\"polite\"></p>",
        "<div id=\"identity-errors\" role=\"alert\" tabindex=\"-1\" hidden></div>",
        "<div id=\"identity-result\"></div>",
        "<noscript><p>Enable JavaScript to use account forms and passkeys.</p></noscript>",
    ];
    for fragment in required_shell {
        assert!(
            html.contains(fragment),
            "missing shell fragment {fragment:?} in {label}"
        );
    }
    assert!(
        html.contains(&format!("<title>{expected_heading}</title>")),
        "missing title {expected_heading:?} in {label}"
    );
    assert!(
        html.contains(&format!("<h1>{expected_heading}</h1>")),
        "missing h1 {expected_heading:?} in {label}"
    );
    for href in nav_hrefs {
        let expected_link =
            format!("<ui-navigation-menu-item><ui-navigation-menu-link><a href=\"{href}\"");
        assert!(
            html.contains(&expected_link),
            "missing navigation link {href:?} in {label}"
        );
    }
}

struct PageCheck<'a> {
    label: &'a str,
    page: IdentityUiPage,
    external_mfa: Option<bool>,
    heading: &'a str,
    fragments: &'a [&'a str],
}

fn populated_query(external_mfa: Option<bool>) -> IdentityUiQuery {
    IdentityUiQuery {
        email: Some("alice@example.com".to_owned()),
        code: Some("tok-123".to_owned()),
        user_id: Some("user-42".to_owned()),
        changed_email: Some("next@example.com".to_owned()),
        return_url: Some("/dashboard".to_owned()),
        message: Some("Ready".to_owned()),
        external_mfa,
    }
}

const CORE_PAGE_CHECKS: &[PageCheck<'static>] = &[
    PageCheck {
        label: "register",
        page: IdentityUiPage::Register,
        external_mfa: None,
        heading: "Register",
        fragments: &[
            r#"<form method="post" action="/identity/register" data-identity-json-form data-identity-form>"#,
            r#"<ui-field name="email" required><ui-field-label>Email</ui-field-label>"#,
            r#"<ui-input><input type="email" name="email" value="alice@example.com" autocomplete="email" required></ui-input>"#,
            r#"<ui-password-input name="password" required><input type="password" name="password" autocomplete="new-password" required><ui-password-input-toggle>"#,
            r#"<ui-button><button type="submit">Register</button></ui-button>"#,
        ],
    },
    PageCheck {
        label: "login",
        page: IdentityUiPage::Login,
        external_mfa: None,
        heading: "Login",
        fragments: &[
            r#"<form method="post" action="/identity/login?useSessionCookies=true" data-identity-json-form data-identity-form>"#,
            r#"<ui-password-input name="password" required><input type="password" name="password" autocomplete="current-password" required>"#,
            r#"<ui-otp-input name="twoFactorCode" length="6"><ui-otp-input-group><ui-otp-input-slot index="0"></ui-otp-input-slot>"#,
            r#"<ui-otp-input-slot index="5"></ui-otp-input-slot>"#,
            r#"<input type="text" name="twoFactorRecoveryCode" autocomplete="off" data-agent-secret>"#,
            r#"<ui-field name="rememberMachine"><label><ui-checkbox name="rememberMachine"><ui-checkbox-indicator></ui-checkbox-indicator></ui-checkbox><span>Remember machine</span></label></ui-field>"#,
            r#"<input type="hidden" name="returnUrl" value="/dashboard">"#,
            r#"<ui-button><button type="submit">Login</button></ui-button>"#,
        ],
    },
    PageCheck {
        label: "login_external_mfa",
        page: IdentityUiPage::Login,
        external_mfa: Some(true),
        heading: "Complete external sign-in",
        fragments: &[
            r#"<form method="post" action="/identity/external/mfa" data-identity-form aria-describedby="external-factor-help">"#,
            r#"<p id="external-factor-help">"#,
            r#"<ui-otp-input name="twoFactorCode" length="6">"#,
            r#"<input type="text" name="twoFactorRecoveryCode" autocomplete="off" data-agent-secret>"#,
            r#"<ui-button><button type="submit">Complete sign-in</button></ui-button>"#,
        ],
    },
    PageCheck {
        label: "logout",
        page: IdentityUiPage::Logout,
        external_mfa: None,
        heading: "Logout",
        fragments: &[
            r#"<form method="post" action="/identity/logout" data-identity-json-form data-identity-form>"#,
            r#"<ui-button><button type="submit">Logout</button></ui-button>"#,
        ],
    },
    PageCheck {
        label: "forgot_password",
        page: IdentityUiPage::ForgotPassword,
        external_mfa: None,
        heading: "Forgot Password",
        fragments: &[
            r#"<form method="post" action="/identity/forgotPassword" data-identity-json-form data-identity-form>"#,
            r#"<ui-input><input type="email" name="email" value="alice@example.com" autocomplete="email" required></ui-input>"#,
            r#"<ui-button><button type="submit">Send reset code</button></ui-button>"#,
        ],
    },
    PageCheck {
        label: "reset_password",
        page: IdentityUiPage::ResetPassword,
        external_mfa: None,
        heading: "Reset Password",
        fragments: &[
            r#"<form method="post" action="/identity/resetPassword" data-identity-json-form data-identity-form>"#,
            r#"<input type="text" name="resetCode" value="tok-123" autocomplete="one-time-code" required data-agent-secret>"#,
            r#"<ui-password-input name="newPassword" required><input type="password" name="newPassword" autocomplete="new-password" required>"#,
            r#"<ui-button><button type="submit">Reset password</button></ui-button>"#,
        ],
    },
    PageCheck {
        label: "resend_confirmation",
        page: IdentityUiPage::ResendConfirmationEmail,
        external_mfa: None,
        heading: "Resend Confirmation",
        fragments: &[
            r#"<form method="post" action="/identity/resendConfirmationEmail" data-identity-json-form data-identity-form>"#,
            r#"<ui-input><input type="email" name="email" value="alice@example.com" autocomplete="email" required></ui-input>"#,
            r#"<ui-button><button type="submit">Resend confirmation</button></ui-button>"#,
        ],
    },
    PageCheck {
        label: "confirm_email",
        page: IdentityUiPage::ConfirmEmail,
        external_mfa: None,
        heading: "Confirm Email",
        fragments: &[
            r#"<form method="get" action="/identity/confirmEmail" data-identity-form>"#,
            r#"<input type="text" name="userId" value="user-42" required>"#,
            r#"<input type="text" name="code" value="tok-123" autocomplete="one-time-code" required data-agent-secret>"#,
            r#"<input type="text" name="changedEmail" value="next@example.com">"#,
            r#"<ui-button><button type="submit">Confirm email</button></ui-button>"#,
        ],
    },
];

const MANAGEMENT_AND_STATUS_PAGE_CHECKS: &[PageCheck<'static>] = &[
    PageCheck {
        label: "manage_info",
        page: IdentityUiPage::ManageInfo,
        external_mfa: None,
        heading: "Account",
        fragments: &[
            r#"<form method="post" action="/identity/manage/info" data-identity-json-form data-identity-form>"#,
            r#"<input type="email" name="newEmail" value="alice@example.com" autocomplete="email">"#,
            r#"<ui-password-input name="oldPassword"><input type="password" name="oldPassword" autocomplete="current-password">"#,
            r#"<ui-password-input name="newPassword"><input type="password" name="newPassword" autocomplete="new-password">"#,
            r#"<ui-button><button type="submit">Save account</button></ui-button>"#,
        ],
    },
    PageCheck {
        label: "manage_two_factor",
        page: IdentityUiPage::ManageTwoFactor,
        external_mfa: None,
        heading: "Two-Factor",
        fragments: &[
            r#"<form method="post" action="/identity/manage/2fa" data-identity-json-form data-identity-form>"#,
            r#"<input type="hidden" name="enable" value="true" data-boolean>"#,
            r#"<ui-otp-input name="twoFactorCode" length="6" required>"#,
            r#"<input type="hidden" name="enable" value="false" data-boolean>"#,
            r#"<input type="hidden" name="resetRecoveryCodes" value="true" data-boolean>"#,
            r#"<input type="hidden" name="resetSharedKey" value="true" data-boolean>"#,
            r#"<input type="hidden" name="forgetMachine" value="true" data-boolean>"#,
            r#"<ui-alert-dialog><ui-alert-dialog-trigger><button type="button">Disable two-factor authentication</button></ui-alert-dialog-trigger><ui-alert-dialog-backdrop hidden></ui-alert-dialog-backdrop><ui-alert-dialog-content hidden>"#,
            r#"<ui-alert-dialog-close value="confirm"><button type="submit" data-agent-confirm="Disables two-factor authentication on this account">Confirm disabling 2FA</button></ui-alert-dialog-close>"#,
            r#"<ui-alert-dialog-close value="confirm"><button type="submit" data-agent-confirm="Invalidates existing recovery codes and issues new ones">Confirm replacing codes</button></ui-alert-dialog-close>"#,
            r#"<ui-alert-dialog-close value="confirm"><button type="submit" data-agent-confirm="Resets the authenticator shared key and invalidates existing authenticator setups">Confirm key reset</button></ui-alert-dialog-close>"#,
        ],
    },
    PageCheck {
        label: "manage_passkeys",
        page: IdentityUiPage::ManagePasskeys,
        external_mfa: None,
        heading: "Passkeys",
        fragments: &[
            r#"<form method="post" data-passkey="create">"#,
            r#"<input type="text" name="name">"#,
            r#"<form method="post" data-passkey="get">"#,
            r#"<form method="get" action="/identity/manage/passkeys" data-identity-form>"#,
            r#"<ui-button><button type="submit">List passkeys</button></ui-button>"#,
        ],
    },
    PageCheck {
        label: "manage_external_logins",
        page: IdentityUiPage::ManageExternalLogins,
        external_mfa: None,
        heading: "External Logins",
        fragments: &[
            r#"<form method="get" action="/identity/external/challenge" data-identity-form>"#,
            r#"<input type="text" name="provider" required>"#,
            r#"<input type="text" name="redirectUri" value="/identity/ui/manage/external-logins">"#,
            r#"<form method="get" action="/identity/manage/external-logins" data-identity-form>"#,
            r#"<form method="post" action="/identity/manage/external-logins" data-method="DELETE" data-identity-json-form data-identity-form data-destructive>"#,
            r#"<input type="text" name="loginProvider" required>"#,
            r#"<input type="text" name="providerKey" required>"#,
            r#"<ui-alert-dialog-close value="confirm"><button type="submit" data-agent-confirm="Removes the linked external login provider from this account">Unlink provider permanently</button></ui-alert-dialog-close>"#,
        ],
    },
    PageCheck {
        label: "manage_personal_data",
        page: IdentityUiPage::ManagePersonalData,
        external_mfa: None,
        heading: "Personal Data",
        fragments: &[
            r#"<form method="get" action="/identity/manage/personal-data" data-identity-form>"#,
            r#"<form method="post" action="/identity/manage/personal-data" data-method="DELETE" data-identity-json-form data-identity-form data-destructive>"#,
            r#"<ui-password-input name="password" required><input type="password" name="password" autocomplete="current-password" required>"#,
            r#"<ui-alert-dialog-close value="confirm"><button type="submit" data-agent-confirm="Permanently deletes this account and all associated personal data">Delete forever</button></ui-alert-dialog-close>"#,
        ],
    },
    PageCheck {
        label: "lockout",
        page: IdentityUiPage::Lockout,
        external_mfa: None,
        heading: "Locked Out",
        fragments: &[r#"<p data-identity-part="status">Account locked out</p>"#],
    },
    PageCheck {
        label: "access_denied",
        page: IdentityUiPage::AccessDenied,
        external_mfa: None,
        heading: "Access Denied",
        fragments: &[r#"<p data-identity-part="status">Access denied</p>"#],
    },
];

fn verify_page_checks(
    renderer: &EffectHtmlIdentityUiRenderer,
    checks: &[PageCheck<'_>],
) -> Result<(), Box<dyn Error>> {
    for check in checks {
        let label = check.label;
        let query = populated_query(check.external_mfa);
        let html = render_page_html(renderer, check.page, &query)?;
        assert_shell_and_navigation(&html, check.heading, label);
        assert_no_inline_style_or_script(&html, label);
        assert!(
            html.contains(r#"<p role="status" data-identity-part="message">Ready</p>"#),
            "missing status message in {label}"
        );
        for fragment in check.fragments {
            assert!(
                html.contains(fragment),
                "missing fragment {fragment:?} in {label}"
            );
        }
    }
    Ok(())
}

#[test]
fn all_14_pages_and_external_mfa_render_ui_sdk_markup_and_identity_contracts()
-> Result<(), Box<dyn Error>> {
    let renderer = default_renderer(PAGE_CAPACITY)?;
    verify_page_checks(&renderer, CORE_PAGE_CHECKS)?;
    verify_page_checks(&renderer, MANAGEMENT_AND_STATUS_PAGE_CHECKS)?;

    let usage = renderer.config().memory.usage(renderer.config().region)?;
    assert_eq!(usage.active_allocations, 0);
    assert_eq!(usage.active_backing, Bytes::new(0));
    assert!(usage.high_water_backing > Bytes::new(0));
    Ok(())
}

#[test]
fn untrusted_query_inputs_are_escaped_against_xss() -> Result<(), Box<dyn Error>> {
    let renderer = default_renderer(PAGE_CAPACITY)?;
    let hostile = r#""><script>alert(1)</script><img src=x onerror=alert(1)>"#;
    let escaped =
        "&quot;&gt;&lt;script&gt;alert(1)&lt;/script&gt;&lt;img src=x onerror=alert(1)&gt;";
    let query = IdentityUiQuery {
        email: Some(hostile.to_owned()),
        code: Some(hostile.to_owned()),
        user_id: Some(hostile.to_owned()),
        changed_email: Some(hostile.to_owned()),
        return_url: Some(hostile.to_owned()),
        message: Some(hostile.to_owned()),
        external_mfa: None,
    };

    for page in [
        IdentityUiPage::Register,
        IdentityUiPage::Login,
        IdentityUiPage::ResetPassword,
        IdentityUiPage::ConfirmEmail,
        IdentityUiPage::ManageInfo,
    ] {
        let html = render_page_html(&renderer, page, &query)?;
        assert!(!html.contains("<script>alert(1)</script>"));
        assert!(!html.contains("<img src=x onerror=alert(1)>"));
        assert!(html.contains(escaped));
        assert_no_inline_style_or_script(&html, page.title());
    }
    Ok(())
}

#[test]
fn login_return_url_enforces_local_return_url_validation() -> Result<(), Box<dyn Error>> {
    let renderer = default_renderer(PAGE_CAPACITY)?;

    let accepted = [
        ("/dashboard", r#"<input type="hidden" name="returnUrl" value="/dashboard">"#),
        (
            "/orders/42?tab=active&view=summary",
            r#"<input type="hidden" name="returnUrl" value="/orders/42?tab=active&amp;view=summary">"#,
        ),
    ];
    for (url, expected_input) in accepted {
        let query = IdentityUiQuery {
            return_url: Some(url.to_owned()),
            ..IdentityUiQuery::default()
        };
        let html = render_page_html(&renderer, IdentityUiPage::Login, &query)?;
        assert!(
            html.contains(expected_input),
            "expected local returnUrl {url:?} to render"
        );
    }

    let rejected = [
        "https://evil.example/steal",
        "//evil.example/path",
        r"/\evil.example",
        "/%2f%2fevil.example",
        "javascript:alert(1)",
        "relative/path",
        "/bad\nheader",
    ];
    for bad in rejected {
        let query = IdentityUiQuery {
            return_url: Some(bad.to_owned()),
            ..IdentityUiQuery::default()
        };
        let html = render_page_html(&renderer, IdentityUiPage::Login, &query)?;
        assert!(
            !html.contains(r#"name="returnUrl""#),
            "unsafe returnUrl {bad:?} must be omitted"
        );
    }
    Ok(())
}

#[test]
fn head_csp_nonce_and_external_scripts_render_without_inline_code() -> Result<(), Box<dyn Error>> {
    let (memory, region) = ui_memory(PAGE_CAPACITY)?;
    let custom_head = SharedHtml::from_node(html! {
        link rel="stylesheet" href="/assets/ui-sdk.css";
    });
    let config = EffectHtmlIdentityUiConfig::new(memory, region, PAGE_CAPACITY, "fr")
        .with_head(custom_head)
        .with_csp_nonce("nonce-test-42")
        .with_ui_sdk_script_src("/assets/ui-sdk.js")
        .with_controller_script_src("/assets/identity-controller.js");
    let renderer = EffectHtmlIdentityUiRenderer::new(config);

    let html = render_page_html(&renderer, IdentityUiPage::Login, &IdentityUiQuery::default())?;
    assert!(html.contains(r#"<html lang="fr">"#));
    assert!(html.contains(r#"<meta property="csp-nonce" nonce="nonce-test-42">"#));
    assert!(html.contains(r#"<link rel="stylesheet" href="/assets/ui-sdk.css">"#));
    assert!(html.contains(
        r#"<script type="module" src="/assets/ui-sdk.js" nonce="nonce-test-42" defer></script>"#
    ));
    assert!(html.contains(
        r#"<script src="/assets/identity-controller.js" nonce="nonce-test-42" defer></script>"#
    ));
    assert_no_inline_style_or_script(&html, "nonced login");

    // Without csp_nonce, omit csp-nonce meta and script nonce attributes.
    let (memory_no_nonce, region_no_nonce) = ui_memory(PAGE_CAPACITY)?;
    let config_no_nonce =
        EffectHtmlIdentityUiConfig::new(memory_no_nonce, region_no_nonce, PAGE_CAPACITY, "en")
            .with_ui_sdk_script_src("/assets/ui-sdk.js");
    let renderer_no_nonce = EffectHtmlIdentityUiRenderer::new(config_no_nonce);
    let html_no_nonce = render_page_html(
        &renderer_no_nonce,
        IdentityUiPage::Logout,
        &IdentityUiQuery::default(),
    )?;
    assert!(!html_no_nonce.contains("csp-nonce"));
    assert!(html_no_nonce.contains(r#"<script type="module" src="/assets/ui-sdk.js" defer></script>"#));
    assert_no_inline_style_or_script(&html_no_nonce, "unnonced logout");
    Ok(())
}

#[tokio::test]
async fn unsafe_script_url_and_budget_bounds_fail_closed_without_panicking()
-> Result<(), Box<dyn Error>> {
    // Unsafe script URL fails closed with HTTP 500 and zero leaked regional bytes.
    let (memory_bad_url, region_bad_url) = ui_memory(PAGE_CAPACITY)?;
    let bad_url_renderer = EffectHtmlIdentityUiRenderer::new(
        EffectHtmlIdentityUiConfig::new(memory_bad_url, region_bad_url, PAGE_CAPACITY, "en")
            .with_controller_script_src("javascript:alert(1)"),
    );
    let bad_url_resp = bad_url_renderer.render(IdentityUiPage::Login, &IdentityUiQuery::default());
    assert_eq!(bad_url_resp.status(), StatusCode::INTERNAL_SERVER_ERROR);
    let bad_url_body = to_bytes(bad_url_resp.into_body(), 4096).await?;
    assert_eq!(bad_url_body.as_ref(), b"identity UI render failed");
    assert_eq!(
        bad_url_renderer
            .config()
            .memory
            .usage(region_bad_url)?
            .active_allocations,
        0
    );

    // Explicit page_capacity refusal fails closed with HTTP 500 (never falls back to heap).
    let tiny_cap = Bytes::new(16);
    let tiny_renderer = default_renderer(tiny_cap)?;
    let tiny_resp = tiny_renderer.render(IdentityUiPage::Login, &IdentityUiQuery::default());
    assert_eq!(tiny_resp.status(), StatusCode::INTERNAL_SERVER_ERROR);
    assert_eq!(
        tiny_renderer
            .config()
            .memory
            .usage(tiny_renderer.config().region)?
            .active_allocations,
        0
    );

    // Exact measured byte budget succeeds with zero leftover regional bytes after response drop.
    let probe_renderer = default_renderer(PAGE_CAPACITY)?;
    let query = IdentityUiQuery::default();
    let measured = measure(probe_renderer.page_node(IdentityUiPage::Logout, &query), PAGE_CAPACITY)?;
    let exact_renderer = default_renderer(measured.bytes)?;
    {
        let ok_resp = exact_renderer.render(IdentityUiPage::Logout, &query);
        assert_eq!(ok_resp.status(), StatusCode::OK);
        let bytes = to_bytes(ok_resp.into_body(), measured.bytes.get() + 64).await?;
        assert_eq!(bytes.len(), measured.bytes.get());
    }
    let exact_usage = exact_renderer
        .config()
        .memory
        .usage(exact_renderer.config().region)?;
    assert_eq!(exact_usage.active_allocations, 0);
    assert_eq!(exact_usage.active_backing, Bytes::new(0));
    assert!(exact_usage.high_water_backing > Bytes::new(0));
    Ok(())
}

#[tokio::test]
async fn identity_ui_router_serves_all_15_routes_via_axum() -> Result<(), Box<dyn Error>> {
    let renderer = default_renderer(PAGE_CAPACITY)?;
    let app = identity_ui_router(renderer.clone());
    let routes = [
        ("/identity/ui/register?email=alice@example.com", r#"action="/identity/register""#),
        (
            "/identity/ui/login?email=alice@example.com&returnUrl=%2Fdashboard",
            r#"<input type="hidden" name="returnUrl" value="/dashboard">"#,
        ),
        (
            "/identity/ui/login?externalMfa=true",
            r#"action="/identity/external/mfa""#,
        ),
        ("/identity/ui/logout", r#"action="/identity/logout""#),
        (
            "/identity/ui/forgot-password?email=alice@example.com",
            r#"action="/identity/forgotPassword""#,
        ),
        (
            "/identity/ui/reset-password?email=alice@example.com&code=reset-99",
            r#"name="resetCode" value="reset-99""#,
        ),
        (
            "/identity/ui/resend-confirmation?email=alice@example.com",
            r#"action="/identity/resendConfirmationEmail""#,
        ),
        (
            "/identity/ui/confirm-email?userId=user-7&code=tok-1&changedEmail=next@example.com",
            r#"action="/identity/confirmEmail""#,
        ),
        (
            "/identity/ui/manage?email=next@example.com",
            r#"action="/identity/manage/info""#,
        ),
        ("/identity/ui/manage/two-factor", r#"action="/identity/manage/2fa""#),
        ("/identity/ui/manage/passkeys", r#"data-passkey="create""#),
        (
            "/identity/ui/manage/external-logins",
            r#"action="/identity/manage/external-logins""#,
        ),
        (
            "/identity/ui/manage/personal-data",
            r#"action="/identity/manage/personal-data""#,
        ),
        (
            "/identity/ui/lockout?message=Too+many+attempts",
            r#"<p data-identity-part="status">Account locked out</p>"#,
        ),
        (
            "/identity/ui/access-denied",
            r#"<p data-identity-part="status">Access denied</p>"#,
        ),
    ];

    for (path, expected) in routes {
        let req = HttpRequest::builder().uri(path).body(Body::empty())?;
        let response = app.clone().oneshot(req).await?;
        assert_eq!(response.status(), StatusCode::OK, "non-200 on {path}");
        let content_type = response
            .headers()
            .get(CONTENT_TYPE)
            .and_then(|value| value.to_str().ok())
            .ok_or("missing content-type header")?;
        assert_eq!(content_type, "text/html; charset=utf-8");
        let body = to_bytes(response.into_body(), PAGE_CAPACITY.get()).await?;
        let html = std::str::from_utf8(body.as_ref())?;
        assert!(html.contains(expected), "missing {expected:?} on {path}");
        assert!(html.contains("<ui-navigation-menu"));
        assert_no_inline_style_or_script(html, path);
    }

    let usage = renderer.config().memory.usage(renderer.config().region)?;
    assert_eq!(usage.active_allocations, 0);
    assert_eq!(usage.active_backing, Bytes::new(0));
    assert!(usage.high_water_backing > Bytes::new(0));
    Ok(())
}

enum TestReplyError {
    Html,
    Server,
}

#[test]
fn page_reply_constructs_typed_effects_for_effect_server() -> Result<(), Box<dyn Error>> {
    let renderer = default_renderer(PAGE_CAPACITY)?;
    let single_mapper = renderer.page_reply::<TestReplyError, RequestEnv<()>>(
        IdentityUiPage::Login,
        IdentityUiQuery::default(),
        |_err: HtmlError| TestReplyError::Html,
    );
    let split_mapper = renderer.page_reply_with_error::<TestReplyError, RequestEnv<()>, _, _>(
        IdentityUiPage::Register,
        IdentityUiQuery::default(),
        |_err: HtmlError| TestReplyError::Html,
        |_err: ServerError| TestReplyError::Server,
    );
    drop(single_mapper);
    drop(split_mapper);
    Ok(())
}
