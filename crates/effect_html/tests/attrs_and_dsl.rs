//! Compact Maud-style `html!` (`Tag/Component + Attrs + Children`), zero-heap `#[html_component]`
//! inline composition, unstyled `@ui-sdk/web` components (`UiField`, `UiInput`, `UiDialog`,
//! `UiAlertDialog`, `UiCollapsible`, `UiTabs`), `SharedHtml`, dynamic `BTreeMap` attribute spreads,
//! `@ld_json` breakout escaping, deterministic `class`/`style`/`data-on:*` merging, and
//! capability-gated `HtmlBuilder<CAPS>`.

use effect::memory::{Bytes, MemoryPlan, MemoryPolicy, Partition, RegionId};
use effect_html::attrs::{AttrBag, AttrEntry};
use effect_html::builder::{
    HTML_CAP_CSRF, HTML_CAP_DATASTAR, HTML_CAP_LOCALE, HTML_CAP_NONCE, HtmlBuilder, inert_html,
};
use effect_html::error::HtmlError;
use effect_html::sink::TrustedHtml;
use effect_html::ui_sdk::{
    UiAlertDialog, UiButton, UiCollapsible, UiDialog, UiField, UiInput, UiTabs, UiTabsList,
    UiTabsPanel, UiTabsTab,
};
use effect_html::{
    HtmlAttrs, HtmlNode, HtmlRef, SharedHtml, html, html_attrs, html_component, render_to_buffer,
};
use serde::Serialize;
use std::collections::BTreeMap;
use std::error::Error;

fn render_str(node: impl HtmlNode) -> Result<String, HtmlError> {
    let region = RegionId(1);
    let partitions = [Partition {
        id: region,
        capacity: Bytes::new(64 * 1024),
    }];
    let plan = MemoryPlan::new(Bytes::new(128 * 1024), &partitions)?
        .policy(MemoryPolicy::BoundedAllocation);
    let mem = plan.prepare()?.seal();
    let buf = render_to_buffer(&mem, region, node, Bytes::new(32 * 1024))?;
    std::str::from_utf8(buf.as_slice())
        .map(ToOwned::to_owned)
        .map_err(|_| HtmlError::NullByte)
}

#[derive(Serialize)]
struct OrderBootstrap {
    id: u32,
}

struct Order {
    title: String,
    status: &'static str,
    badge: Option<&'static str>,
    tooltip: Option<String>,
    tags: Vec<&'static str>,
    qty: u32,
    locked: bool,
    bootstrap_payload: OrderBootstrap,
}

#[test]
fn maud_style_tags_attrs_merging_and_attr_bag_bounds() -> Result<(), Box<dyn Error>> {
    let mut bag: AttrBag<'_, 4> = AttrBag::new();
    bag.try_push(AttrEntry::class("btn-base"))?;
    bag.try_push(AttrEntry::style("color: red;"))?;
    bag.try_push(AttrEntry::datastar_event("click", "$open = false"))?;
    bag.try_push(AttrEntry::datastar_event("keydown", "$key = evt.key"))?;
    assert_eq!(
        bag.try_push(AttrEntry::new("data-extra", "nope")),
        Err(HtmlError::budget_exceeded(5, 4))
    );

    let extra_attrs = html_attrs! {
        data-source="extra"
        ..bag
    };
    let is_featured = true;
    let order = Order {
        title: "Espresso <Double>".to_owned(),
        status: "Ready",
        badge: Some("VIP"),
        tooltip: Some("Hot & fresh".to_owned()),
        tags: vec!["coffee", "hot"],
        qty: 3,
        locked: true,
        bootstrap_payload: OrderBootstrap { id: 42 },
    };
    let pre_sanitized_svg = TrustedHtml::new("<svg aria-hidden=\"true\"></svg>")?;

    let rendered = render_str(html! {
        article.card.card--featured[is_featured] #order-42
            style="padding:1rem"
            style="border:1px solid #ccc"
            data-on:click="$selected = true"
            data-on:click="track('card')"
            title=[order.tooltip]
            disabled[order.locked]
            ..extra_attrs
        {
            h2 { (order.title) }
            @if let Some(badge) = order.badge {
                span.badge { (badge) }
            }
            ul.tags {
                @for tag in &order.tags {
                    li { (*tag) }
                }
            }
            input #qty name="qty" type="number" min="1" value=(order.qty) required;
            @json(&order.bootstrap_payload)
            @trusted(pre_sanitized_svg)
        }
    })?;

    assert!(rendered.starts_with("<article id=\"order-42\" title=\"Hot &amp; fresh\" disabled data-source=\"extra\""));
    assert!(rendered.contains("class=\"card card--featured btn-base\""));
    assert!(rendered.contains("style=\"padding:1rem; border:1px solid #ccc; color: red\""));
    assert!(rendered.contains(
        "data-on:click=\"$selected = true; track(&#39;card&#39;); $open = false\""
    ));
    assert!(rendered.contains("data-on:keydown=\"$key = evt.key\""));
    assert!(rendered.contains("<h2>Espresso &lt;Double&gt;</h2><span class=\"badge\">VIP</span>"));
    assert!(rendered.contains("<ul class=\"tags\"><li>coffee</li><li>hot</li></ul>"));
    assert!(rendered.contains("<input id=\"qty\" name=\"qty\" type=\"number\" min=\"1\" value=\"3\" required>"));
    assert!(rendered.contains("<script type=\"application/json\">{\"id\":42}</script>"));
    assert!(rendered.ends_with("<svg aria-hidden=\"true\"></svg></article>"));

    // AttrBag overflow latches cleanly into the sink with BudgetExceeded.
    let overflowed = AttrBag::<1>::new()
        .with_attr("id", "ok")
        .with_attr("data-second", "overflow");
    assert_eq!(
        render_str(html! { div ..overflowed {} }),
        Err(HtmlError::budget_exceeded(2, 1))
    );
    Ok(())
}

#[html_component]
fn AppShell<'a>(
    title: &'a str,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        @doctype
        html lang="en" {
            head {
                meta charset="utf-8";
                title { (title) }
                link rel="stylesheet" href="/app.css";
            }
            body ..attrs {
                header { nav { a href="/" { "Home" } a href="/orders" { "Orders" } } }
                main.container { (children) }
            }
        }
    }
}

#[html_component]
fn Card<'a>(
    heading: &'a str,
    #[prop(optional)] subtitle: Option<&'a str>,
    #[attrs] attrs: HtmlAttrs<'a>,
    children: HtmlRef<'a>,
) -> impl HtmlNode + 'a {
    html! {
        section.card ..attrs {
            h2.card-title { (heading) }
            @if let Some(sub) = subtitle { p.muted { (sub) } }
            div.card-body { (children) }
        }
    }
}

#[html_component]
fn Badge<'a>(text: &'a str, #[attrs] attrs: HtmlAttrs<'a>) -> impl HtmlNode + 'a {
    html! { span.badge ..attrs { (text) } }
}

#[test]
fn inline_html_components_compose_without_separate_variables() -> Result<(), Box<dyn Error>> {
    let orders = [
        Order {
            title: "Latte".to_owned(),
            status: "Brewing",
            badge: None,
            tooltip: None,
            tags: Vec::new(),
            qty: 1,
            locked: false,
            bootstrap_payload: OrderBootstrap { id: 1 },
        },
        Order {
            title: "Mocha".to_owned(),
            status: "Ready",
            badge: None,
            tooltip: None,
            tags: Vec::new(),
            qty: 2,
            locked: false,
            bootstrap_payload: OrderBootstrap { id: 2 },
        },
    ];

    let rendered = render_str(html! {
        AppShell.theme-light title="Orders" data-page="orders" {
            Card.featured #orders-card heading="Live Orders" subtitle="Updated just now"
                data-on:click="$active = true"
            {
                ul.rows {
                    @for o in &orders {
                        li {
                            (o.title)
                            Badge.pill text=(o.status);
                        }
                    }
                }
            }
        }
    })?;

    assert!(rendered.starts_with(
        "<!DOCTYPE html><html lang=\"en\"><head><meta charset=\"utf-8\"><title>Orders</title><link rel=\"stylesheet\" href=\"/app.css\"></head>"
    ));
    assert!(rendered.contains("<body data-page=\"orders\" class=\"theme-light\">"));
    assert!(rendered.contains(
        "<section id=\"orders-card\" class=\"card featured\" data-on:click=\"$active = true\">"
    ));
    assert!(rendered.contains("<h2 class=\"card-title\">Live Orders</h2><p class=\"muted\">Updated just now</p>"));
    assert!(rendered.contains(
        "<ul class=\"rows\"><li>Latte<span class=\"badge pill\">Brewing</span></li><li>Mocha<span class=\"badge pill\">Ready</span></li></ul>"
    ));
    assert!(rendered.ends_with("</section></main></body></html>"));
    Ok(())
}

#[test]
fn ui_sdk_components_shared_html_dynamic_attr_spread_and_ld_json() -> Result<(), Box<dyn Error>> {
    let mut dynamic_attrs = BTreeMap::new();
    dynamic_attrs.insert("data-source".to_owned(), "cms\"quote".to_owned());
    dynamic_attrs.insert("class".to_owned(), "consumer-hook".to_owned());
    dynamic_attrs.insert("data-on:click".to_owned(), "log('spread')".to_owned());

    let shared_slot = SharedHtml::from_fn(|w| {
        w.emit(&html! { span data-shared="yes" { "Reusable <fragment>" } });
    });
    let ld_json = r#"{"@type":"WebPage","name":"</script><script>alert(1)</script>"}"#;

    let rendered = render_str(html! {
        form action="/signup" method="post" {
            @ld_json(ld_json)
            UiField name="email" label="Email" description="Required" required invalid {
                UiInput #email name="email" input-type="email"
                    value="ops@example.com" placeholder="you@example.com"
                    autocomplete="email" required ..dynamic_attrs;
            }

            UiDialog #confirm-dlg title="Confirm" description="Proceed?" close-label="Close" open {
                p { "Delete this order permanently?" }
                (shared_slot.clone())
                UiButton button-type="submit" data-on:click="log('closed')" { "Confirm" }
            }

            UiAlertDialog
                trigger-label="Delete"
                title="Delete item?"
                description="This cannot be undone."
                confirm-label="Yes, delete"
                confirm-prompt="Delete this item permanently?"
                confirm-on-click="@delete('/items/1')";

            UiCollapsible trigger-label="Advanced options" open {
                p { "Verbose logging enabled" }
            }

            UiTabs #settings-tabs default-value="general" {
                UiTabsList label="Settings" {
                    UiTabsTab #tab-general value="general" controls="panel-general" { "General" }
                    UiTabsTab #tab-security value="security" controls="panel-security" { "Security" }
                }
                UiTabsPanel #panel-general value="general" labelled-by="tab-general" {
                    p { "General settings" }
                }
                UiTabsPanel #panel-security value="security" labelled-by="tab-security" {
                    p { "Security settings" }
                }
            }
        }
    })?;

    assert!(rendered.contains(
        "<script type=\"application/ld+json\">{\"@type\":\"WebPage\",\"name\":\"\\u003c/script\\u003e\\u003cscript\\u003ealert(1)\\u003c/script\\u003e\"}</script>"
    ));
    assert!(!rendered.contains("</script><script>"));
    assert!(rendered.contains("<ui-field name=\"email\" invalid required><ui-field-label>Email</ui-field-label>"));
    assert!(rendered.contains("<ui-input><input type=\"email\" id=\"email\" name=\"email\" value=\"ops@example.com\" placeholder=\"you@example.com\" autocomplete=\"email\" required data-source=\"cms&quot;quote\" class=\"consumer-hook\" data-on:click=\"log(&#39;spread&#39;)\"></ui-input>"));
    assert!(rendered.contains("<ui-field-description>Required</ui-field-description><ui-field-error></ui-field-error></ui-field>"));
    assert!(rendered.contains("<ui-dialog default-open id=\"confirm-dlg\"><ui-dialog-backdrop></ui-dialog-backdrop><ui-dialog-content><ui-dialog-title>Confirm</ui-dialog-title><ui-dialog-description>Proceed?</ui-dialog-description>"));
    assert!(rendered.contains("<span data-shared=\"yes\">Reusable &lt;fragment&gt;</span>"));
    assert!(rendered.contains("<ui-alert-dialog-close value=\"confirm\"><button type=\"submit\" data-agent-confirm=\"Delete this item permanently?\" data-on:click=\"@delete(&#39;/items/1&#39;)\">Yes, delete</button></ui-alert-dialog-close>"));
    assert!(rendered.contains("<ui-collapsible default-open><ui-collapsible-trigger><button type=\"button\">Advanced options</button></ui-collapsible-trigger><ui-collapsible-panel><p>Verbose logging enabled</p></ui-collapsible-panel></ui-collapsible>"));
    assert!(rendered.contains("<ui-tabs default-value=\"general\" orientation=\"horizontal\" id=\"settings-tabs\"><ui-tabs-list aria-label=\"Settings\"><ui-tabs-tab value=\"general\"><button type=\"button\" id=\"tab-general\" aria-controls=\"panel-general\">General</button></ui-tabs-tab>"));

    // Dynamic BTreeMap spread rejects invalid attribute names and unsafe URLs with typed errors.
    let mut bad_name = BTreeMap::new();
    bad_name.insert("bad name".to_owned(), "1".to_owned());
    assert_eq!(
        render_str(html! { div ..bad_name {} }),
        Err(HtmlError::InvalidAttributeName)
    );
    let mut bad_url = BTreeMap::new();
    bad_url.insert("href".to_owned(), "javascript:alert(1)".to_owned());
    assert_eq!(
        render_str(html! { a ..bad_url { "click" } }),
        Err(HtmlError::UnsafeUrl)
    );
    Ok(())
}

#[test]
fn capability_gated_builder_shadow_dom_control_flow_and_custom_elements()
-> Result<(), Box<dyn Error>> {
    let builder = HtmlBuilder::full("nonce-abc", "en-US", "_csrf", "tok-999");
    let nonce_only = builder.narrow::<HTML_CAP_NONCE>();
    let csrf_only = builder.narrow::<HTML_CAP_CSRF>();
    let ds_only = builder.narrow::<HTML_CAP_DATASTAR>();
    let locale_only = builder.narrow::<HTML_CAP_LOCALE>();
    assert_eq!(locale_only.locale(), "en-US");
    let _inert = inert_html();

    let mode = 2u8;
    let show_footer = true;
    let click_attr = ds_only.datastar_on("click", "$step += 1");

    let rendered = render_str(html! {
        @doctype
        html lang="en" {
            head {
                meta charset="utf-8";
                @nonce_meta(&nonce_only)
                @script_src(&nonce_only, "/static/app.js", true, true)
                @inline_style(&nonce_only, "body { margin: 0 }")
            }
            body {
                main.page {
                    @let heading = "Control Flow";
                    h1 { (heading) }
                    @match mode {
                        1 => p { "One" },
                        2 => p { "Two" },
                        _ => p { "Other" },
                    }
                    form action="/submit" method="post" {
                        @csrf(&csrf_only)
                        textarea name="notes" { "Initial <notes>" }
                        button type="submit" ..click_attr { "Go" }
                    }
                    @shadow(open, delegates_focus) {
                        slot name="content" { "Loading..." }
                    }
                    my-widget data-kind="kpi" { "42" }
                    .shorthand-div #auto-id { "Shorthand" }
                    @if show_footer {
                        footer { "Done" }
                    }
                }
            }
        }
    })?;

    assert!(rendered.contains("<meta name=\"csp-nonce\" content=\"nonce-abc\">"));
    assert!(rendered.contains(
        "<script type=\"module\" src=\"/static/app.js\" nonce=\"nonce-abc\" defer></script>"
    ));
    assert!(rendered.contains("<style nonce=\"nonce-abc\">body { margin: 0 }</style>"));
    assert!(rendered.contains("<h1>Control Flow</h1><p>Two</p>"));
    assert!(rendered.contains("<input type=\"hidden\" name=\"_csrf\" value=\"tok-999\">"));
    assert!(rendered.contains("<textarea name=\"notes\">Initial &lt;notes&gt;</textarea>"));
    assert!(rendered.contains("data-on:click=\"$step += 1\""));
    assert!(rendered.contains(
        "<template shadowrootmode=\"open\" shadowrootdelegatesfocus><slot name=\"content\">Loading...</slot></template>"
    ));
    assert!(rendered.contains("<my-widget data-kind=\"kpi\">42</my-widget>"));
    assert!(rendered.contains("<div id=\"auto-id\" class=\"shorthand-div\">Shorthand</div>"));
    assert!(rendered.ends_with("<footer>Done</footer></main></body></html>"));
    Ok(())
}
