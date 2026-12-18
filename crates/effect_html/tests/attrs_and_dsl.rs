//! Compact Maud-style `html!` (`Tag/Component + Attrs + Children`), zero-heap `#[html_component]`
//! inline composition, inline accessible UI components (`TextField`, `Dialog`, `Disclosure`,
//! `Tabs`/`Tab`/`TabPanel`), deterministic `class`/`style`/`data-on:*` merging, and
//! capability-gated `HtmlBuilder<CAPS>`.

use effect::memory::{Bytes, MemoryPlan, MemoryPolicy, Partition, RegionId};
use effect_html::attrs::{AttrBag, AttrEntry};
use effect_html::builder::{
    HTML_CAP_CSRF, HTML_CAP_DATASTAR, HTML_CAP_LOCALE, HTML_CAP_NONCE, HtmlBuilder, inert_html,
};
use effect_html::error::HtmlError;
use effect_html::sink::TrustedHtml;
use effect_html::{
    Dialog, Disclosure, HtmlAttrs, HtmlNode, HtmlRef, Tab, TabPanel, Tabs, TextField, html,
    html_attrs, html_component, render_to_buffer,
};
use serde::Serialize;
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
fn inline_accessible_components_render_and_merge_events_zero_heap() -> Result<(), Box<dyn Error>> {
    let rendered = render_str(html! {
        form.signup action="/signup" method="post" {
            TextField.inp #email name="email" type="email" label="Email"
                value="ops@example.com" placeholder="you@example.com"
                autocomplete="email" description="Required"
                required invalid style="width:100%";

            Dialog #confirm-dlg title="Confirm" description="Proceed?"
                close-label="Close" modal open data-on:close="$open = false" {
                p { "Delete this order permanently?" }
                button.btn-danger data-on:click="log('closed')" { "Confirm" }
            }

            Disclosure summary="Advanced options" open {
                p { "Verbose logging enabled" }
            }

            Tabs #settings-tabs label="Settings" {
                Tab #tab-general controls="panel-general" selected { "General" }
                Tab #tab-security controls="panel-security" { "Security" }
            }
            TabPanel #panel-general labelled-by="tab-general" {
                p { "General settings" }
            }
            TabPanel #panel-security labelled-by="tab-security" hidden {
                p { "Security settings" }
            }
        }
    })?;

    assert!(rendered.contains("<label for=\"email\">Email</label>"));
    assert!(rendered.contains(
        "<input id=\"email\" name=\"email\" type=\"email\" value=\"ops@example.com\" placeholder=\"you@example.com\" autocomplete=\"email\" aria-invalid=\"true\" required aria-describedby=\"email-desc\" class=\"inp\" style=\"width:100%\">"
    ));
    assert!(rendered.contains("<p id=\"email-desc\">Required</p>"));

    assert!(rendered.contains(
        "<dialog id=\"confirm-dlg\" role=\"dialog\" aria-modal=\"true\" open aria-labelledby=\"confirm-dlg-title\" aria-describedby=\"confirm-dlg-desc\">"
    ));
    assert!(rendered.contains("<h2 id=\"confirm-dlg-title\">Confirm</h2><p id=\"confirm-dlg-desc\">Proceed?</p>"));
    assert!(rendered.contains("<p>Delete this order permanently?</p>"));
    assert!(rendered.contains(
        "<button type=\"button\" aria-label=\"Close\" data-on:click=\"$open = false\">×</button>"
    ));
    assert!(rendered.contains("<details open><summary>Advanced options</summary><p>Verbose logging enabled</p></details>"));
    assert!(rendered.contains("role=\"tablist\" aria-label=\"Settings\""));
    assert!(rendered.contains("role=\"tab\" id=\"tab-general\" aria-controls=\"panel-general\" aria-selected=\"true\" tabindex=\"0\""));
    assert!(rendered.contains("role=\"tabpanel\" id=\"panel-security\" aria-labelledby=\"tab-security\" hidden"));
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
