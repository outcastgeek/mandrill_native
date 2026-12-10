//! Analytics markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::ComponentInfo;
use maud::{Markup, html};
use serde_json::{Map, Value, json};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "analytics",
        name: "GoogleAnalyticsPartytownHead",
    },
    ComponentInfo {
        family: "unstyled",
        module: "analytics",
        name: "GoogleAnalyticsPartytown",
    },
];

/// Fallback global queue name used when the configured name is not a JavaScript identifier.
const DEFAULT_DATA_LAYER_NAME: &str = "dataLayer";
/// Fallback global analytics function name for invalid or empty identifiers.
const DEFAULT_GTAG_FUNCTION_NAME: &str = "gtag";
/// Default Google tag script endpoint before query parameters are appended.
const DEFAULT_GTAG_SCRIPT_BASE: &str = "https://www.googletagmanager.com/gtag/js";
/// Script MIME type that delegates analytics execution to Partytown.
const DEFAULT_WORKER_SCRIPT_TYPE: &str = "text/partytown";

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
/// Independent switches for omitting Partytown preload, loader, or configuration markup.
pub struct PartytownRendering {
    /// Whether to omit the loader script preload link.
    pub skip_partytown_preload: bool,
    /// Whether to omit the Partytown loader script element.
    pub skip_partytown_script: bool,
    /// Whether to omit the Partytown configuration script.
    pub skip_partytown_config: bool,
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
/// Independent switches for omitting the Google tag script or initialization markup.
pub struct GtagRendering {
    /// Whether to omit the Google tag worker script element.
    pub skip_gtag_script: bool,
    /// Whether to omit the Google tag initialization script.
    pub skip_gtag_init: bool,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
/// Configuration for rendering google analytics partytown markup.
pub struct GoogleAnalyticsPartytownProps {
    /// Gtag rendering used when rendering this component.
    pub gtag_rendering: GtagRendering,
    /// Partytown rendering used when rendering this component.
    pub partytown_rendering: PartytownRendering,
    /// Google Analytics measurement/tag ID sent in the script URL and initialization call.
    pub gtag_id: String,
    /// URL of the Partytown loader script; a blank URL suppresses all analytics markup.
    pub partytown_url: String,
    /// Source URL used to load the gtag script base.
    pub gtag_script_base_url: String,
    /// Global analytics queue identifier; invalid identifiers fall back to `dataLayer`.
    pub data_layer_name: String,
    /// Global analytics function identifier; invalid identifiers fall back to `gtag`.
    pub gtag_function_name: String,
    /// MIME type assigned to scripts executed by Partytown; defaults to `text/partytown`.
    pub worker_script_type: String,
    /// Global calls forwarded to the worker; an empty list defaults to the resolved data layer's `push`.
    pub forward: Vec<String>,
    /// Additional Partytown configuration; resolved forwarding replaces any `forward` key.
    pub partytown_config: Map<String, Value>,
    /// JSON object passed as the configuration argument to the Google tag initialization call.
    pub gtag_config_params: Map<String, Value>,
    /// Whether to suppress all analytics markup regardless of configured IDs and URLs.
    pub disable_rendering: bool,
    /// Named HTML attributes supplied for the partytown preload element.
    pub partytown_preload_attributes: BTreeMap<String, String>,
    /// Named HTML attributes supplied for the partytown script element.
    pub partytown_script_attributes: BTreeMap<String, String>,
    /// Named HTML attributes supplied for the partytown config element.
    pub partytown_config_attributes: BTreeMap<String, String>,
    /// Named HTML attributes supplied for the gtag script element.
    pub gtag_script_attributes: BTreeMap<String, String>,
    /// Named HTML attributes supplied for the gtag init element.
    pub gtag_init_attributes: BTreeMap<String, String>,
}

impl GoogleAnalyticsPartytownProps {
    #[must_use]
    /// Constructs this value from the supplied configuration.
    pub fn new(gtag_id: impl Into<String>, partytown_url: impl Into<String>) -> Self {
        Self {
            gtag_id: gtag_id.into(),
            partytown_url: partytown_url.into(),
            ..Self::default()
        }
    }

    #[must_use]
    /// Returns true when rendering is enabled and both the tag ID and Partytown URL contain non-whitespace text.
    pub fn should_render(&self) -> bool {
        !self.disable_rendering
            && !self.gtag_id.trim().is_empty()
            && !self.partytown_url.trim().is_empty()
    }

    #[must_use]
    /// Trims surrounding whitespace from the configured Partytown loader URL.
    pub fn resolved_partytown_url(&self) -> String {
        self.partytown_url.trim().to_string()
    }

    /// Returns the trimmed valid JavaScript queue identifier or `dataLayer` without allocating.
    fn data_layer_name_str(&self) -> &str {
        let value = self.data_layer_name.trim();
        if is_js_identifier(value) {
            value
        } else {
            DEFAULT_DATA_LAYER_NAME
        }
    }

    /// Returns the trimmed valid JavaScript function identifier or `gtag` without allocating.
    fn gtag_function_name_str(&self) -> &str {
        let value = self.gtag_function_name.trim();
        if is_js_identifier(value) {
            value
        } else {
            DEFAULT_GTAG_FUNCTION_NAME
        }
    }

    /// Returns the trimmed worker script MIME type or `text/partytown` without allocating.
    fn worker_script_type_str(&self) -> &str {
        let value = self.worker_script_type.trim();
        if value.is_empty() {
            DEFAULT_WORKER_SCRIPT_TYPE
        } else {
            value
        }
    }

    #[must_use]
    /// Builds the tag script URL with an encoded tag ID and, for a custom queue name, an encoded `l` parameter. Preserves an existing query by appending with `&`.
    pub fn resolved_gtag_script_url(&self) -> String {
        let base = if self.gtag_script_base_url.trim().is_empty() {
            DEFAULT_GTAG_SCRIPT_BASE
        } else {
            self.gtag_script_base_url.trim()
        };
        let sep = if base.contains('?') { '&' } else { '?' };
        let gtag_id = self.gtag_id.trim();
        let data_layer = self.data_layer_name_str();
        let extra_len = if data_layer == DEFAULT_DATA_LAYER_NAME {
            0
        } else {
            3 + data_layer.len()
        };
        let mut url = String::with_capacity(base.len() + 4 + gtag_id.len() + extra_len);
        url.push_str(base);
        url.push(sep);
        url.push_str("id=");
        push_encoded_query(&mut url, gtag_id);
        if data_layer != DEFAULT_DATA_LAYER_NAME {
            url.push_str("&l=");
            push_encoded_query(&mut url, data_layer);
        }
        url
    }

    #[must_use]
    /// Clones the configuration object and replaces `forward` with the resolved forwarding list.
    pub fn resolved_partytown_config(&self) -> Value {
        let mut config = self.partytown_config.clone();
        config.insert("forward".to_string(), json!(self.resolved_forward()));
        Value::Object(config)
    }

    #[must_use]
    /// Trims forwarding entries and drops empty entries; defaults to the resolved queue's `push` when none remain.
    pub fn resolved_forward(&self) -> Vec<String> {
        let forward: Vec<String> = self
            .forward
            .iter()
            .map(|item| item.trim())
            .filter(|item| !item.is_empty())
            .map(ToString::to_string)
            .collect();
        if forward.is_empty() {
            vec![format!("{}.push", self.resolved_data_layer_name())]
        } else {
            forward
        }
    }

    #[must_use]
    /// Returns the trimmed MIME type or `text/partytown` when it is blank.
    pub fn resolved_worker_script_type(&self) -> String {
        if self.worker_script_type.trim().is_empty() {
            DEFAULT_WORKER_SCRIPT_TYPE.to_string()
        } else {
            self.worker_script_type.trim().to_string()
        }
    }

    #[must_use]
    /// Returns a valid trimmed JavaScript queue identifier, falling back to `dataLayer`.
    pub fn resolved_data_layer_name(&self) -> String {
        let value = self.data_layer_name.trim();
        if is_js_identifier(value) {
            value.to_string()
        } else {
            DEFAULT_DATA_LAYER_NAME.to_string()
        }
    }

    #[must_use]
    /// Returns a valid trimmed JavaScript function identifier, falling back to `gtag`.
    pub fn resolved_gtag_function_name(&self) -> String {
        let value = self.gtag_function_name.trim();
        if is_js_identifier(value) {
            value.to_string()
        } else {
            DEFAULT_GTAG_FUNCTION_NAME.to_string()
        }
    }

    #[must_use]
    /// Computes trimmed gtag id for the component's markup or client-side bindings.
    pub fn trimmed_gtag_id(&self) -> String {
        self.gtag_id.trim().to_string()
    }

    #[must_use]
    /// Returns gtag config params for the current component configuration.
    pub fn resolved_gtag_config_params(&self) -> Value {
        Value::Object(self.gtag_config_params.clone())
    }
}

#[must_use]
/// Renders default google analytics partytown props markup.
pub fn DefaultGoogleAnalyticsPartytownProps(
    gtag_id: impl Into<String>,
    partytown_url: impl Into<String>,
) -> GoogleAnalyticsPartytownProps {
    GoogleAnalyticsPartytownProps::new(gtag_id, partytown_url)
}

#[must_use]
/// Checks that a nonempty identifier begins with an ASCII letter, underscore, or dollar sign and continues with those characters or digits.
pub fn is_js_identifier(value: &str) -> bool {
    let mut chars = value.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    if !(first.is_ascii_alphabetic() || first == '_' || first == '$') {
        return false;
    }
    chars.all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '$')
}

/// Returns the uppercase ASCII hexadecimal byte for the low 4 bits of `nibble`.
const fn hex_upper_byte(nibble: u8) -> u8 {
    let value = nibble & 0x0F;
    if value < 10 {
        b'0' + value
    } else {
        b'A' + (value - 10)
    }
}

/// Appends percent-encoded `value` into `output` in a single byte scan.
fn push_encoded_query(output: &mut String, value: &str) {
    let mut last = 0;
    for (index, byte) in value.bytes().enumerate() {
        if matches!(
            byte,
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~'
        ) {
            continue;
        }
        if index > last
            && let Some(chunk) = value.get(last..index)
        {
            output.push_str(chunk);
        }
        output.push('%');
        output.push(char::from(hex_upper_byte(byte >> 4)));
        output.push(char::from(hex_upper_byte(byte)));
        last = index + 1;
    }
    if let Some(tail) = value.get(last..) {
        output.push_str(tail);
    }
}

#[must_use]
/// Percent-encodes bytes outside the unreserved ASCII set for use in query parameters.
pub fn encode_query(value: &str) -> String {
    let mut output = String::with_capacity(value.len());
    push_encoded_query(&mut output, value);
    output
}

/// Escapes `<`, `>`, and `&` in serialized JSON in a single pass, returning `raw` untouched when clean.
fn escape_json_for_script(raw: String) -> String {
    if !raw.bytes().any(|byte| matches!(byte, b'<' | b'>' | b'&')) {
        return raw;
    }
    let mut output = String::with_capacity(raw.len() + 16);
    let mut last = 0;
    for (index, byte) in raw.bytes().enumerate() {
        let escaped = match byte {
            b'<' => "\\u003c",
            b'>' => "\\u003e",
            b'&' => "\\u0026",
            _ => continue,
        };
        if index > last
            && let Some(chunk) = raw.get(last..index)
        {
            output.push_str(chunk);
        }
        output.push_str(escaped);
        last = index + 1;
    }
    if let Some(tail) = raw.get(last..) {
        output.push_str(tail);
    }
    output
}

#[must_use]
/// Serializes JSON and escapes HTML delimiters so values cannot terminate the enclosing script element.
pub fn json_for_script(value: &Value) -> String {
    escape_json_for_script(value.to_string())
}

#[must_use]
/// Encodes a string as a JSON literal with script-safe delimiter escaping.
fn json_string_for_script(value: &str) -> String {
    escape_json_for_script(serde_json::to_string(value).unwrap_or_default())
}

#[must_use]
/// Computes attr for the component's markup or client-side bindings.
fn attr<'a>(attrs: &'a BTreeMap<String, String>, name: &str) -> Option<&'a str> {
    crate::components::shared::attr_value(attrs, name)
}

#[must_use]
/// Renders the configured preload, Partytown loader/configuration, and Google tag worker scripts. Returns empty markup when required configuration is absent or rendering is disabled.
pub fn GoogleAnalyticsPartytownHead(props: &GoogleAnalyticsPartytownProps) -> Markup {
    if !props.should_render() {
        return html! {};
    }

    let partytown_url = props.partytown_url.trim();
    let gtag_url = props.resolved_gtag_script_url();
    let worker_type = props.worker_script_type_str();
    let data_layer = json_string_for_script(props.data_layer_name_str());
    let gtag_fn = json_string_for_script(props.gtag_function_name_str());
    let partytown_config = json_for_script(&props.resolved_partytown_config());
    let gtag_id = json_string_for_script(props.gtag_id.trim());
    let gtag_config = escape_json_for_script(
        serde_json::to_string(&props.gtag_config_params).unwrap_or_default(),
    );
    let partytown_config_script = format!(
        "window[{data_layer}] = window[{data_layer}] || [];\nwindow.partytown = Object.assign({{}}, window.partytown || {{}}, {partytown_config});"
    );
    let gtag_init_script = format!(
        "window[{data_layer}] = window[{data_layer}] || [];\nwindow[{gtag_fn}] = window[{gtag_fn}] || function(){{window[{data_layer}].push(arguments);}};\nwindow[{gtag_fn}]('js', new Date());\nwindow[{gtag_fn}]('config', {gtag_id}, {gtag_config});"
    );

    html! {
        @if !props.partytown_rendering.skip_partytown_preload {
            link
                rel="preload"
                href=(partytown_url)
                as="script"
                id=[attr(&props.partytown_preload_attributes, "id")]
                data-testid=[attr(&props.partytown_preload_attributes, "data-testid")]
            {}
        }
        @if !props.partytown_rendering.skip_partytown_script {
            script
                src=(partytown_url)
                defer
                id=[attr(&props.partytown_script_attributes, "id")]
                data-testid=[attr(&props.partytown_script_attributes, "data-testid")]
            {}
        }
        @if !props.partytown_rendering.skip_partytown_config {
            script
                defer
                id=[attr(&props.partytown_config_attributes, "id")]
                data-testid=[attr(&props.partytown_config_attributes, "data-testid")]
            {
                (partytown_config_script)
            }
        }
        @if !props.gtag_rendering.skip_gtag_script {
            script
                type=(worker_type)
                src=(gtag_url)
                id=[attr(&props.gtag_script_attributes, "id")]
                data-testid=[attr(&props.gtag_script_attributes, "data-testid")]
            {}
        }
        @if !props.gtag_rendering.skip_gtag_init {
            script
                type=(worker_type)
                defer
                id=[attr(&props.gtag_init_attributes, "id")]
                data-testid=[attr(&props.gtag_init_attributes, "data-testid")]
            {
                (gtag_init_script)
            }
        }
    }
}

#[must_use]
/// Renders the same analytics head markup as `GoogleAnalyticsPartytownHead`.
pub fn GoogleAnalyticsPartytown(props: &GoogleAnalyticsPartytownProps) -> Markup {
    GoogleAnalyticsPartytownHead(props)
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    /// Asserts contains in rendered HTML, reporting the output on failure.
    fn assert_contains(html: &str, expected: &str) {
        assert!(html.contains(expected), "missing `{expected}` in `{html}`");
    }

    #[test]
    /// Verifies analytics helpers cover defaults custom values and invalid identifiers.
    fn analytics_helpers_cover_defaults_custom_values_and_invalid_identifiers() {
        let props =
            DefaultGoogleAnalyticsPartytownProps(" G-NVR7S8D4JP ", " /~partytown/partytown.js ");
        assert!(props.should_render());
        assert_eq!(props.resolved_partytown_url(), "/~partytown/partytown.js");
        assert_eq!(props.resolved_worker_script_type(), "text/partytown");
        assert_eq!(props.resolved_data_layer_name(), "dataLayer");
        assert_eq!(props.resolved_gtag_function_name(), "gtag");
        assert_eq!(props.trimmed_gtag_id(), "G-NVR7S8D4JP");
        assert_eq!(props.resolved_forward(), vec!["dataLayer.push"]);
        assert_eq!(
            props.resolved_gtag_script_url(),
            "https://www.googletagmanager.com/gtag/js?id=G-NVR7S8D4JP"
        );
        assert!(is_js_identifier("$layer_1"));
        assert!(!is_js_identifier("1layer"));
        assert_eq!(encode_query("G A&B"), "G%20A%26B");

        let mut custom = GoogleAnalyticsPartytownProps::new("G CUSTOM", "/p.js");
        custom.gtag_script_base_url = "https://tags.example/script?debug=1".to_string();
        custom.data_layer_name = "customLayer".to_string();
        custom.gtag_function_name = "sendTag".to_string();
        custom.worker_script_type = "text/custom".to_string();
        custom.forward = vec![" ".to_string(), "customLayer.push".to_string()];
        custom
            .partytown_config
            .insert("debug".to_string(), json!(true));
        custom
            .gtag_config_params
            .insert("send_page_view".to_string(), json!(false));
        assert_eq!(custom.resolved_forward(), vec!["customLayer.push"]);
        assert_eq!(
            custom.resolved_gtag_script_url(),
            "https://tags.example/script?debug=1&id=G%20CUSTOM&l=customLayer"
        );
        assert_eq!(custom.resolved_worker_script_type(), "text/custom");
        assert_contains(
            &json_for_script(&json!("</script>&")),
            "\\u003c/script\\u003e\\u0026",
        );

        custom.data_layer_name = "bad-name".to_string();
        custom.gtag_function_name = "bad-name".to_string();
        assert_eq!(custom.resolved_data_layer_name(), "dataLayer");
        assert_eq!(custom.resolved_gtag_function_name(), "gtag");
        custom.disable_rendering = true;
        assert!(!custom.should_render());
    }

    #[test]
    /// Verifies analytics renders defaults custom skips alias and escaping.
    fn analytics_renders_defaults_custom_skips_alias_and_escaping() {
        let html = GoogleAnalyticsPartytownHead(&DefaultGoogleAnalyticsPartytownProps(
            "G-NVR7S8D4JP",
            "/~partytown/partytown.js",
        ))
        .into_string();
        assert_contains(
            &html,
            r#"<link rel="preload" href="/~partytown/partytown.js" as="script">"#,
        );
        assert_contains(
            &html,
            r#"<script src="/~partytown/partytown.js" defer></script>"#,
        );
        assert_contains(
            &html,
            r#"window[&quot;dataLayer&quot;] = window[&quot;dataLayer&quot;] || [];"#,
        );
        assert_contains(&html, r#"&quot;forward&quot;:[&quot;dataLayer.push&quot;]"#);
        assert_contains(&html, r#"type="text/partytown""#);
        assert_contains(
            &html,
            r#"src="https://www.googletagmanager.com/gtag/js?id=G-NVR7S8D4JP""#,
        );
        assert_contains(
            &html,
            r#"window[&quot;gtag&quot;]('config', &quot;G-NVR7S8D4JP&quot;, {});"#,
        );

        let mut custom = GoogleAnalyticsPartytownProps::new(
            r#"G-ABC</script><script>alert("x")</script>"#,
            "/assets/partytown.js",
        );
        custom.data_layer_name = "customLayer".to_string();
        custom.gtag_function_name = "sendTag".to_string();
        custom.forward = vec!["customLayer.push".to_string(), "sendTag".to_string()];
        custom
            .partytown_config
            .insert("debug".to_string(), json!(true));
        custom
            .gtag_config_params
            .insert("groups".to_string(), json!("default"));
        custom
            .gtag_init_attributes
            .insert("data-testid".to_string(), "ga-init".to_string());
        let custom_html = GoogleAnalyticsPartytown(&custom).into_string();
        assert_contains(&custom_html, r#"href="/assets/partytown.js""#);
        assert_contains(&custom_html, r#"l=customLayer"#);
        assert_contains(&custom_html, r#"data-testid="ga-init""#);
        assert_contains(&custom_html, r#"\u003c/script\u003e"#);
        assert!(!custom_html.contains("</script><script>alert"));

        custom.partytown_rendering.skip_partytown_preload = true;
        custom.partytown_rendering.skip_partytown_script = true;
        custom.partytown_rendering.skip_partytown_config = true;
        custom.gtag_rendering.skip_gtag_script = true;
        custom.gtag_rendering.skip_gtag_init = true;
        assert_eq!(GoogleAnalyticsPartytownHead(&custom).into_string(), "");
        assert_eq!(
            GoogleAnalyticsPartytownHead(&GoogleAnalyticsPartytownProps::new("G", " "))
                .into_string(),
            ""
        );
    }
}
