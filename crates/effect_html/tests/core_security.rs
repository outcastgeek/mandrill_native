//! Core HTML5 escaping, URL scheme sanitization, raw-text & comment breakout guards,
//! streaming `<script type="application/json">` safety, and transactional sink rollback tests.

use effect::memory::{Bytes, MemoryPlan, MemoryPolicy, Partition, RegionId};
use effect_html::attrs::{attr, href, name_attr};
use effect_html::elements::{
    HtmlNode, NoncedScriptNode, NoncedStyleNode, ScriptJsonWriter, comment, trusted_html,
};
use effect_html::error::HtmlError;
use effect_html::security::{
    contains_comment_breakout, contains_raw_text_breakout, is_safe_url, is_valid_html_attr,
    is_valid_html_tag,
};
use effect_html::sink::{HtmlSink, TrustedHtml};
use effect_html::tags::{a, custom_element, div, script_json, textarea};
use effect_html::{html, measure, render_into, render_to_buffer};
use serde::Serialize;
use std::error::Error;
use std::io::Write;

fn test_memory(bytes: usize) -> Result<(effect::memory::Memory<'static>, RegionId), Box<dyn Error>> {
    let region = RegionId(1);
    let partitions = [Partition {
        id: region,
        capacity: Bytes::new(bytes),
    }];
    let total = Bytes::new(bytes + 64 * 1024);
    let plan = MemoryPlan::new(total, &partitions)?.policy(MemoryPolicy::BoundedAllocation);
    let prepared = plan.prepare()?;
    Ok((prepared.seal(), region))
}

fn render_string(node: impl HtmlNode) -> Result<String, HtmlError> {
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

#[test]
fn html5_text_and_attribute_escaping_and_nul_rejection() -> Result<(), Box<dyn Error>> {
    let rendered = render_string(html! {
        div title="a\"b'c<d>&e" {
            "Hello <script>&\"'world"
        }
    })?;
    assert_eq!(
        rendered,
        "<div title=\"a&quot;b&#39;c&lt;d&gt;&amp;e\">Hello &lt;script&gt;&amp;&quot;&#39;world</div>"
    );

    assert_eq!(
        measure(html! { div { "ok\0bad" } }, Bytes::new(1024)),
        Err(HtmlError::NullByte)
    );
    assert_eq!(TrustedHtml::new("<b>\0</b>"), Err(HtmlError::NullByte));
    Ok(())
}

#[test]
fn url_scheme_sanitization_blocks_xss_via_typed_and_generic_attrs() {
    let unsafe_urls = [
        "javascript:alert(1)",
        "  JaVaScRiPt:alert(1)",
        "\tjavascript:void(0)",
        "vbscript:msgbox(1)",
        "data:text/html,<script>alert(1)</script>",
        "data:,alert(1)",
        "https://example.com/\x01bad",
        "https://example.com/\nfoo",
    ];
    for bad in unsafe_urls {
        assert!(!is_safe_url(bad), "expected unsafe URL to fail: {bad:?}");
        assert_eq!(
            measure(html! { a href=(bad) { "click" } }, Bytes::new(1024)),
            Err(HtmlError::UnsafeUrl)
        );
        // Generic attr("href", ...) MUST NOT bypass URL scheme sanitization!
        let generic = a().attr(attr("href", bad)).text("click");
        assert_eq!(measure(generic, Bytes::new(1024)), Err(HtmlError::UnsafeUrl));
    }

    let safe_urls = [
        "/orders/42",
        "relative/path?a=1&b=2",
        "#section-1",
        "https://example.com/path?x=1&y=2",
        "http://localhost:8080/",
        "mailto:ops@example.com",
        "tel:+15550199",
        "data:,",
    ];
    for ok in safe_urls {
        assert!(is_safe_url(ok), "expected safe URL to pass: {ok:?}");
        let node = a().attr(href(ok)).text("go");
        assert!(render_string(node).is_ok());
    }
}

#[test]
fn raw_text_comment_textarea_and_tag_attr_validation_guards() -> Result<(), Box<dyn Error>> {
    assert!(contains_raw_text_breakout("script", b"x = '</SCRIPT>'"));
    assert!(contains_raw_text_breakout("style", b"body{} </style >"));
    assert!(!contains_raw_text_breakout("script", b"const x = 1 < 2;"));

    let bad_script = NoncedScriptNode::new("nonce123", "alert(1)</script><script>evil()");
    assert_eq!(
        measure(bad_script, Bytes::new(1024)),
        Err(HtmlError::RawTextBreakout)
    );

    let bad_style = NoncedStyleNode::new("nonce123", "a{}</StYlE><script>");
    assert_eq!(
        measure(bad_style, Bytes::new(1024)),
        Err(HtmlError::RawTextBreakout)
    );

    // Controlled <textarea> escapes closing tags instead of allowing breakout.
    let rendered_ta = render_string(html! {
        textarea name="bio" { "safe </textarea><script>alert(1)</script>" }
    })?;
    assert_eq!(
        rendered_ta,
        "<textarea name=\"bio\">safe &lt;/textarea&gt;&lt;script&gt;alert(1)&lt;/script&gt;</textarea>"
    );
    let safe_ta = textarea()
        .attr(name_attr("bio"))
        .value("safe </textarea><script>alert(1)</script>");
    assert_eq!(render_string(safe_ta)?, rendered_ta);

    assert!(contains_comment_breakout(b"bad --> inject"));
    assert!(contains_comment_breakout(b"bad --!> inject"));
    assert!(contains_comment_breakout(b"nested <!-- comment"));
    assert_eq!(
        measure(comment("oops --> x"), Bytes::new(1024)),
        Err(HtmlError::CommentBreakout)
    );
    assert_eq!(
        render_string(html! { @comment(" safe note ") })?,
        "<!-- safe note -->"
    );

    assert!(!is_valid_html_tag("1bad"));
    assert!(!is_valid_html_tag("div onclick"));
    assert!(!is_valid_html_attr("bad=name"));
    assert!(!is_valid_html_attr("bad name"));
    assert_eq!(
        measure(custom_element("br"), Bytes::new(1024)),
        Err(HtmlError::InvalidTagName)
    );
    assert_eq!(
        measure(div().attr(attr("a=b", "1")), Bytes::new(1024)),
        Err(HtmlError::InvalidAttributeName)
    );
    Ok(())
}

#[derive(Serialize)]
struct BootstrapPayload<'a> {
    title: &'a str,
    note: &'a str,
    lines: &'a str,
}

#[test]
fn streaming_script_json_escapes_html_and_line_separators_even_across_utf8_chunk_splits()
-> Result<(), Box<dyn Error>> {
    let payload = BootstrapPayload {
        title: "</script><!--&\"'",
        note: "a>b<c&d",
        lines: "before\u{2028}mid\u{2029}after",
    };
    let node = script_json(Some("app-state"), Some("n1"), &payload);
    let rendered = render_string(node)?;
    assert!(rendered.starts_with("<script type=\"application/json\" id=\"app-state\" nonce=\"n1\">"));
    assert!(rendered.ends_with("</script>"));
    assert!(!rendered.contains("</script><"));
    assert!(rendered.contains("\\u003c/script\\u003e"));
    assert!(rendered.contains("\\u003c!--\\u0026"));
    assert!(rendered.contains("\\u2028"));
    assert!(rendered.contains("\\u2029"));

    // Directly test ScriptJsonWriter when UTF-8 U+2028 (E2 80 A8) and U+2029 (E2 80 A9)
    // are split byte-by-byte across write() calls!
    let (mem, region) = test_memory(4096)?;
    let mut buf = mem.buffer(region, Bytes::new(512))?;
    let mut sink = HtmlSink::writing(&mut buf);
    {
        let mut w = ScriptJsonWriter::new(&mut sink);
        for &byte in "\"x\u{2028}y\u{2029}z<&>\"".as_bytes() {
            w.write_all(&[byte])?;
        }
        w.finish();
    }
    sink.finish()?;
    assert_eq!(
        std::str::from_utf8(buf.as_slice())?,
        "\"x\\u2028y\\u2029z\\u003c\\u0026\\u003e\""
    );
    Ok(())
}

#[test]
fn sink_checkpoint_rollback_trusted_html_measure_and_render_into() -> Result<(), Box<dyn Error>> {
    let (mem, region) = test_memory(4096)?;
    let mut buf = mem.buffer(region, Bytes::new(64))?;
    let mut sink = HtmlSink::writing(&mut buf);
    sink.write_escaped_text("prefix:");
    let cp = sink.checkpoint();
    sink.write_escaped_text("transactional-temp");
    sink.rollback(cp);
    sink.write_trusted(TrustedHtml::new("<b>ok</b>")?);
    let metrics = sink.finish()?;
    assert_eq!(metrics.bytes, Bytes::new(16));
    assert_eq!(std::str::from_utf8(buf.as_slice())?, "prefix:<b>ok</b>");

    let trusted_node = trusted_html(TrustedHtml::new("<em>raw</em>")?);
    let measured = measure(trusted_node, Bytes::new(64))?;
    assert_eq!(measured.bytes, Bytes::new(12));

    let ticket = 42u32;
    let m2 = render_into(
        html! { article { h1 { "Receipt #" (ticket) } } },
        &mut buf,
    )?;
    assert_eq!(
        std::str::from_utf8(buf.as_slice())?,
        "<article><h1>Receipt #42</h1></article>"
    );
    assert_eq!(m2.bytes.get(), buf.len());
    Ok(())
}
