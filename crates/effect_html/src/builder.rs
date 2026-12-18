//! Capability-scoped, re-entrant [`HtmlBuilder`] with zero ambient globals.
//!
//! Security and request capabilities (`NONCE`, `LOCALE`, `CSRF`, `DATASTAR`) are encoded
//! directly in the `const CAPS: u32` bitmask and enforced during type-checking via sealed
//! [`CapSet`] marker traits (as well as `const { assert!(...) }` guards). Calling a privileged
//! helper without the required capability bit fails **at type-check time**, and
//! [`HtmlBuilder::narrow`] statically prevents privilege widening.

use crate::attrs::{DatastarEventAttr, DynamicAttr, datastar_bind, datastar_event, datastar_signals};
use crate::elements::{
    CspNonceMetaNode, CsrfHiddenInputNode, NoncedScriptNode, NoncedScriptSrcNode, NoncedStyleNode,
    ScriptJsonNode,
};
use crate::error::HtmlError;
use serde::Serialize;

/// Pure inert HTML rendering — no nonce, locale, CSRF, or Datastar capabilities.
pub const HTML_CAP_NONE: u32 = 0;
/// Capability bit granting CSP per-response nonce emission (`csp_nonce_meta`, `script_src`, etc.).
pub const HTML_CAP_NONCE: u32 = 1 << 0;
/// Capability bit granting request locale access.
pub const HTML_CAP_LOCALE: u32 = 1 << 1;
/// Capability bit granting CSRF token emission (`csrf_hidden_input`).
pub const HTML_CAP_CSRF: u32 = 1 << 2;
/// Capability bit granting Datastar reactive attribute emission.
pub const HTML_CAP_DATASTAR: u32 = 1 << 3;
/// Combined bitmask granting all standard request capabilities.
pub const HTML_CAP_ALL: u32 =
    HTML_CAP_NONCE | HTML_CAP_LOCALE | HTML_CAP_CSRF | HTML_CAP_DATASTAR;

/// Zero-sized type-level carrier for a capability bitmask `CAPS` (checked at type-check time).
#[derive(Clone, Copy, Debug)]
pub struct CapSet<const CAPS: u32>;

mod sealed {
    pub trait Sealed {}
}

/// Marker trait witnessing that `CAPS` contains only known [`HtmlBuilder`] capability bits.
#[diagnostic::on_unimplemented(
    message = "HtmlBuilder capability bitmask `{Self}` contains unknown bits"
)]
pub trait ValidCapSet: sealed::Sealed {}

/// Marker trait witnessing that `CAPS` includes `HTML_CAP_NONCE`.
#[diagnostic::on_unimplemented(
    message = "HtmlBuilder requires HTML_CAP_NONCE for this operation"
)]
pub trait HasNonceCap: sealed::Sealed {}

/// Marker trait witnessing that `CAPS` includes `HTML_CAP_LOCALE`.
#[diagnostic::on_unimplemented(
    message = "HtmlBuilder requires HTML_CAP_LOCALE for this operation"
)]
pub trait HasLocaleCap: sealed::Sealed {}

/// Marker trait witnessing that `CAPS` includes `HTML_CAP_CSRF`.
#[diagnostic::on_unimplemented(
    message = "HtmlBuilder requires HTML_CAP_CSRF for this operation"
)]
pub trait HasCsrfCap: sealed::Sealed {}

/// Marker trait witnessing that `CAPS` includes `HTML_CAP_DATASTAR`.
#[diagnostic::on_unimplemented(
    message = "HtmlBuilder requires HTML_CAP_DATASTAR for this operation"
)]
pub trait HasDatastarCap: sealed::Sealed {}

/// Marker trait witnessing that narrowing `CAPS -> SUB` does not widen capabilities (`SUB ⊆ CAPS`).
#[diagnostic::on_unimplemented(
    message = "cannot widen HtmlBuilder capabilities in narrow::<SUB>()"
)]
pub trait CanNarrowTo<const SUB: u32>: sealed::Sealed {}

macro_rules! impl_cap_trait {
    ($trait:ident for [$($mask:expr),* $(,)?]) => {
        $(
            impl $trait for CapSet<$mask> {}
        )*
    };
}

macro_rules! impl_sealed_and_valid {
    ([$($mask:expr),* $(,)?]) => {
        $(
            impl sealed::Sealed for CapSet<$mask> {}
            impl ValidCapSet for CapSet<$mask> {}
        )*
    };
}

macro_rules! impl_narrow_for {
    ($($caps:expr => [$($sub:expr),* $(,)?]);* $(;)?) => {
        $(
            $(
                impl CanNarrowTo<$sub> for CapSet<$caps> {}
            )*
        )*
    };
}

impl_sealed_and_valid!([0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15]);
impl_cap_trait!(HasNonceCap for [1, 3, 5, 7, 9, 11, 13, 15]);
impl_cap_trait!(HasLocaleCap for [2, 3, 6, 7, 10, 11, 14, 15]);
impl_cap_trait!(HasCsrfCap for [4, 5, 6, 7, 12, 13, 14, 15]);
impl_cap_trait!(HasDatastarCap for [8, 9, 10, 11, 12, 13, 14, 15]);
impl_narrow_for! {
    0 => [0];
    1 => [0, 1];
    2 => [0, 2];
    3 => [0, 1, 2, 3];
    4 => [0, 4];
    5 => [0, 1, 4, 5];
    6 => [0, 2, 4, 6];
    7 => [0, 1, 2, 3, 4, 5, 6, 7];
    8 => [0, 8];
    9 => [0, 1, 8, 9];
    10 => [0, 2, 8, 10];
    11 => [0, 1, 2, 3, 8, 9, 10, 11];
    12 => [0, 4, 8, 12];
    13 => [0, 1, 4, 5, 8, 9, 12, 13];
    14 => [0, 2, 4, 6, 8, 10, 12, 14];
    15 => [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15];
}

/// Re-entrant, zero-global capability-scoped HTML security and context builder.
#[derive(Clone, Copy, Debug)]
pub struct HtmlBuilder<'a, const CAPS: u32> {
    nonce: Option<&'a str>,
    locale: Option<&'a str>,
    csrf_field_name: Option<&'a str>,
    csrf_token: Option<&'a str>,
}

/// Pure inert builder (`HTML_CAP_NONE`) usable in static/reusable components anywhere.
#[must_use]
#[inline]
pub const fn inert_html() -> HtmlBuilder<'static, HTML_CAP_NONE> {
    HtmlBuilder {
        nonce: None,
        locale: None,
        csrf_field_name: None,
        csrf_token: None,
    }
}

impl HtmlBuilder<'static, HTML_CAP_NONE> {
    /// Construct a pure inert builder with zero capabilities.
    #[must_use]
    #[inline]
    pub const fn inert() -> Self {
        inert_html()
    }
}

impl<'a> HtmlBuilder<'a, HTML_CAP_NONCE> {
    /// Construct a builder carrying strictly the `HTML_CAP_NONCE` capability.
    #[must_use]
    #[inline]
    pub const fn with_nonce(nonce: &'a str) -> Self {
        Self {
            nonce: Some(nonce),
            locale: None,
            csrf_field_name: None,
            csrf_token: None,
        }
    }
}

impl<'a> HtmlBuilder<'a, HTML_CAP_LOCALE> {
    /// Construct a builder carrying strictly the `HTML_CAP_LOCALE` capability.
    #[must_use]
    #[inline]
    pub const fn with_locale(locale: &'a str) -> Self {
        Self {
            nonce: None,
            locale: Some(locale),
            csrf_field_name: None,
            csrf_token: None,
        }
    }
}

impl<'a> HtmlBuilder<'a, HTML_CAP_CSRF> {
    /// Construct a builder carrying strictly the `HTML_CAP_CSRF` capability.
    #[must_use]
    #[inline]
    pub const fn with_csrf(field_name: &'a str, token: &'a str) -> Self {
        Self {
            nonce: None,
            locale: None,
            csrf_field_name: Some(field_name),
            csrf_token: Some(token),
        }
    }
}

impl HtmlBuilder<'static, HTML_CAP_DATASTAR> {
    /// Construct a builder carrying strictly the `HTML_CAP_DATASTAR` capability.
    #[must_use]
    #[inline]
    pub const fn with_datastar() -> Self {
        Self {
            nonce: None,
            locale: None,
            csrf_field_name: None,
            csrf_token: None,
        }
    }
}

impl<'a> HtmlBuilder<'a, HTML_CAP_ALL> {
    /// Construct a full-capability request builder (`NONCE | LOCALE | CSRF | DATASTAR`).
    #[must_use]
    #[inline]
    pub const fn full(
        nonce: &'a str,
        locale: &'a str,
        csrf_field_name: &'a str,
        csrf_token: &'a str,
    ) -> Self {
        Self {
            nonce: Some(nonce),
            locale: Some(locale),
            csrf_field_name: Some(csrf_field_name),
            csrf_token: Some(csrf_token),
        }
    }
}

impl<'a, const CAPS: u32> HtmlBuilder<'a, CAPS> {
    /// Construct a builder with an explicit capability bitmask `CAPS`, verifying that every
    /// declared capability has its required non-empty backing value (no silent empty defaults).
    ///
    /// # Errors
    /// Returns [`HtmlError::InvalidAttributeName`] if a declared capability bit lacks its required value,
    /// or [`HtmlError::NullByte`] if any supplied string contains an interior NUL byte.
    pub fn from_parts(
        nonce: Option<&'a str>,
        locale: Option<&'a str>,
        csrf_field_name: Option<&'a str>,
        csrf_token: Option<&'a str>,
    ) -> Result<Self, HtmlError>
    where
        CapSet<CAPS>: ValidCapSet,
    {
        const {
            assert!(
                (CAPS & !HTML_CAP_ALL) == 0,
                "HtmlBuilder capability bitmask contains unknown bits"
            );
        }
        if (CAPS & HTML_CAP_NONCE) != 0 {
            let Some(n) = nonce else {
                return Err(HtmlError::InvalidAttributeName);
            };
            if n.is_empty() {
                return Err(HtmlError::InvalidAttributeName);
            }
            if n.as_bytes().contains(&0) {
                return Err(HtmlError::NullByte);
            }
        }
        if (CAPS & HTML_CAP_LOCALE) != 0 {
            let Some(l) = locale else {
                return Err(HtmlError::InvalidAttributeName);
            };
            if l.is_empty() {
                return Err(HtmlError::InvalidAttributeName);
            }
            if l.as_bytes().contains(&0) {
                return Err(HtmlError::NullByte);
            }
        }
        if (CAPS & HTML_CAP_CSRF) != 0 {
            let (Some(field), Some(tok)) = (csrf_field_name, csrf_token) else {
                return Err(HtmlError::InvalidAttributeName);
            };
            if field.is_empty() || tok.is_empty() {
                return Err(HtmlError::InvalidAttributeName);
            }
            if field.as_bytes().contains(&0) || tok.as_bytes().contains(&0) {
                return Err(HtmlError::NullByte);
            }
        }
        Ok(Self {
            nonce,
            locale,
            csrf_field_name,
            csrf_token,
        })
    }

    /// Covariantly narrow capabilities to a subset `SUB` (`SUB ⊆ CAPS`).
    ///
    /// Attempting to widen capabilities fails **at compile time**.
    #[must_use]
    #[inline]
    pub const fn narrow<const SUB: u32>(self) -> HtmlBuilder<'a, SUB>
    where
        CapSet<CAPS>: CanNarrowTo<SUB>,
    {
        const {
            assert!(
                (SUB & !CAPS) == 0,
                "cannot widen HtmlBuilder capabilities in narrow::<SUB>()"
            );
        }
        HtmlBuilder {
            nonce: if (SUB & HTML_CAP_NONCE) != 0 {
                self.nonce
            } else {
                None
            },
            locale: if (SUB & HTML_CAP_LOCALE) != 0 {
                self.locale
            } else {
                None
            },
            csrf_field_name: if (SUB & HTML_CAP_CSRF) != 0 {
                self.csrf_field_name
            } else {
                None
            },
            csrf_token: if (SUB & HTML_CAP_CSRF) != 0 {
                self.csrf_token
            } else {
                None
            },
        }
    }

    /// Borrow the active CSP nonce — compile error without `HTML_CAP_NONCE`.
    #[must_use]
    #[inline]
    pub const fn nonce(&self) -> &'a str
    where
        CapSet<CAPS>: HasNonceCap,
    {
        const {
            assert!(
                (CAPS & HTML_CAP_NONCE) != 0,
                "HtmlBuilder::nonce requires HTML_CAP_NONCE"
            );
        }
        match self.nonce {
            Some(n) => n,
            None => "",
        }
    }

    /// Emit `<meta name="csp-nonce" content="...">` — compile error without `HTML_CAP_NONCE`.
    #[must_use]
    #[inline]
    pub const fn csp_nonce_meta(&self) -> CspNonceMetaNode<'a>
    where
        CapSet<CAPS>: HasNonceCap,
    {
        const {
            assert!(
                (CAPS & HTML_CAP_NONCE) != 0,
                "HtmlBuilder::csp_nonce_meta requires HTML_CAP_NONCE"
            );
        }
        CspNonceMetaNode(self.nonce())
    }

    /// Emit a CSP-nonced external `<script src="..." nonce="..."></script>` — compile error without `HTML_CAP_NONCE`.
    #[must_use]
    #[inline]
    pub const fn script_src(
        &self,
        src: &'a str,
        is_module: bool,
        defer: bool,
    ) -> NoncedScriptSrcNode<'a>
    where
        CapSet<CAPS>: HasNonceCap,
    {
        const {
            assert!(
                (CAPS & HTML_CAP_NONCE) != 0,
                "HtmlBuilder::script_src requires HTML_CAP_NONCE"
            );
        }
        NoncedScriptSrcNode::new(self.nonce(), src, is_module, defer)
    }

    /// Emit a CSP-nonced inline `<script nonce="...">...</script>` — compile error without `HTML_CAP_NONCE`.
    #[must_use]
    #[inline]
    pub const fn inline_script(&self, code: &'a str) -> NoncedScriptNode<'a>
    where
        CapSet<CAPS>: HasNonceCap,
    {
        const {
            assert!(
                (CAPS & HTML_CAP_NONCE) != 0,
                "HtmlBuilder::inline_script requires HTML_CAP_NONCE"
            );
        }
        NoncedScriptNode::new(self.nonce(), code)
    }

    /// Emit a CSP-nonced inline `<style nonce="...">...</style>` — compile error without `HTML_CAP_NONCE`.
    #[must_use]
    #[inline]
    pub const fn inline_style(&self, css: &'a str) -> NoncedStyleNode<'a>
    where
        CapSet<CAPS>: HasNonceCap,
    {
        const {
            assert!(
                (CAPS & HTML_CAP_NONCE) != 0,
                "HtmlBuilder::inline_style requires HTML_CAP_NONCE"
            );
        }
        NoncedStyleNode::new(self.nonce(), css)
    }

    /// Emit a CSP-nonced `<script type="application/json" nonce="...">` — compile error without `HTML_CAP_NONCE`.
    #[must_use]
    #[inline]
    pub const fn script_json_data<T: Serialize>(
        &self,
        id: Option<&'a str>,
        value: &'a T,
    ) -> ScriptJsonNode<'a, T>
    where
        CapSet<CAPS>: HasNonceCap,
    {
        const {
            assert!(
                (CAPS & HTML_CAP_NONCE) != 0,
                "HtmlBuilder::script_json_data requires HTML_CAP_NONCE"
            );
        }
        ScriptJsonNode::new(id, Some(self.nonce()), value)
    }

    /// Borrow the active request locale tag — compile error without `HTML_CAP_LOCALE`.
    #[must_use]
    #[inline]
    pub const fn locale(&self) -> &'a str
    where
        CapSet<CAPS>: HasLocaleCap,
    {
        const {
            assert!(
                (CAPS & HTML_CAP_LOCALE) != 0,
                "HtmlBuilder::locale requires HTML_CAP_LOCALE"
            );
        }
        match self.locale {
            Some(l) => l,
            None => "",
        }
    }

    /// Borrow the active CSRF form field name — compile error without `HTML_CAP_CSRF`.
    #[must_use]
    #[inline]
    pub const fn csrf_field_name(&self) -> &'a str
    where
        CapSet<CAPS>: HasCsrfCap,
    {
        const {
            assert!(
                (CAPS & HTML_CAP_CSRF) != 0,
                "HtmlBuilder::csrf_field_name requires HTML_CAP_CSRF"
            );
        }
        match self.csrf_field_name {
            Some(f) => f,
            None => "",
        }
    }

    /// Borrow the active CSRF token — compile error without `HTML_CAP_CSRF`.
    #[must_use]
    #[inline]
    pub const fn csrf_token(&self) -> &'a str
    where
        CapSet<CAPS>: HasCsrfCap,
    {
        const {
            assert!(
                (CAPS & HTML_CAP_CSRF) != 0,
                "HtmlBuilder::csrf_token requires HTML_CAP_CSRF"
            );
        }
        match self.csrf_token {
            Some(t) => t,
            None => "",
        }
    }

    /// Emit `<input type="hidden" name="..." value="...">` — compile error without `HTML_CAP_CSRF`.
    #[must_use]
    #[inline]
    pub const fn csrf_hidden_input(&self) -> CsrfHiddenInputNode<'a>
    where
        CapSet<CAPS>: HasCsrfCap,
    {
        const {
            assert!(
                (CAPS & HTML_CAP_CSRF) != 0,
                "HtmlBuilder::csrf_hidden_input requires HTML_CAP_CSRF"
            );
        }
        CsrfHiddenInputNode::new(self.csrf_field_name(), self.csrf_token())
    }

    /// Emit a Datastar `data-on:<event>="..."` attribute — compile error without `HTML_CAP_DATASTAR`.
    #[must_use]
    #[inline]
    pub const fn datastar_on<'b>(&self, event: &'b str, expr: &'b str) -> DatastarEventAttr<'b>
    where
        CapSet<CAPS>: HasDatastarCap,
    {
        const {
            assert!(
                (CAPS & HTML_CAP_DATASTAR) != 0,
                "HtmlBuilder::datastar_on requires HTML_CAP_DATASTAR"
            );
        }
        datastar_event(event, expr)
    }

    /// Emit a Datastar `data-bind="..."` attribute — compile error without `HTML_CAP_DATASTAR`.
    #[must_use]
    #[inline]
    pub const fn datastar_bind<'b>(&self, signal: &'b str) -> DynamicAttr<'b>
    where
        CapSet<CAPS>: HasDatastarCap,
    {
        const {
            assert!(
                (CAPS & HTML_CAP_DATASTAR) != 0,
                "HtmlBuilder::datastar_bind requires HTML_CAP_DATASTAR"
            );
        }
        datastar_bind(signal)
    }

    /// Emit a Datastar `data-signals="..."` attribute — compile error without `HTML_CAP_DATASTAR`.
    #[must_use]
    #[inline]
    pub const fn datastar_signals<'b>(&self, json: &'b str) -> DynamicAttr<'b>
    where
        CapSet<CAPS>: HasDatastarCap,
    {
        const {
            assert!(
                (CAPS & HTML_CAP_DATASTAR) != 0,
                "HtmlBuilder::datastar_signals requires HTML_CAP_DATASTAR"
            );
        }
        datastar_signals(json)
    }
}
