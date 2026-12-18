//! Typed error surface for `effect_html` security, budget, streaming, and regional memory refusals.

use effect::EffectErrorLabel;
use effect::memory::{Bytes, MemoryError};
use std::error::Error;

/// Typed failure channel for HTML rendering, security validation, streaming, and regional memory.
#[derive(Clone, Copy, Debug, PartialEq, Eq, EffectErrorLabel)]
pub enum HtmlError {
    /// Regional memory refusal from `effect::memory` (never falls back to global heap).
    #[effect_error_label("HTML regional memory refusal")]
    Memory(MemoryError),
    /// Output or fixed-capacity container exceeded the consumer-supplied explicit bound.
    #[effect_error_label("HTML budget exceeded")]
    BudgetExceeded {
        /// Bytes or slots required by the rejected operation.
        requested: Bytes,
        /// Explicit caller-supplied capacity limit.
        limit: Bytes,
    },
    /// Invalid HTML5 / SVG / Custom Element tag name syntax.
    #[effect_error_label("invalid HTML tag name")]
    InvalidTagName,
    /// Invalid HTML5 / SVG / Datastar attribute name syntax.
    #[effect_error_label("invalid HTML attribute name")]
    InvalidAttributeName,
    /// URL rejected by scheme sanitizer (`javascript:`, `vbscript:`, unsafe `data:`, or control chars).
    #[effect_error_label("unsafe URL scheme")]
    UnsafeUrl,
    /// Raw-text element (`<script>`, `<style>`, `<title>`, `<textarea>`) contained closing-tag breakout.
    #[effect_error_label("HTML raw-text breakout rejected")]
    RawTextBreakout,
    /// `<script type="application/json">` serialization failed or exceeded bounds.
    #[effect_error_label("HTML script JSON serialization failed")]
    ScriptJson {
        /// Constant diagnostic label describing the JSON failure class.
        message: &'static str,
    },
    /// HTML comment contained `-->`, `--!>`, or `<!--` breakout sequence.
    #[effect_error_label("HTML comment breakout rejected")]
    CommentBreakout,
    /// Input contained an interior NUL byte (`0x00`).
    #[effect_error_label("interior NUL byte rejected")]
    NullByte,
    /// Single-tree split rendering requires exactly one `stream_outlet()` marker.
    #[effect_error_label("invalid stream outlet count")]
    StreamOutletCount {
        /// Total `stream_outlet()` markers encountered during single-tree validation.
        found: usize,
    },
    /// SSE control field (`selector`, `mode`, `event_id`) contained CR, LF, or NUL.
    #[effect_error_label("invalid SSE control field")]
    InvalidSseField,
    /// `core::fmt::Display` formatting failed before completion.
    #[effect_error_label("HTML text formatting failed")]
    Format,
    /// Localized message formatting failed under `effect_server_web::localization`.
    #[effect_error_label("HTML localized message formatting failed")]
    Localization,
    /// A fault-isolated Suspense boundary failed during resource finalization.
    #[effect_error_label("HTML Suspense boundary finalization failed")]
    BoundaryFinalizationFailed,
}

impl HtmlError {
    /// Wrap a regional `MemoryError` without losing its original variant.
    #[must_use]
    pub const fn memory(error: MemoryError) -> Self {
        Self::Memory(error)
    }

    /// Construct a typed budget-exceeded refusal with explicit requested and limit counts.
    #[must_use]
    pub const fn budget_exceeded(requested: usize, limit: usize) -> Self {
        Self::BudgetExceeded {
            requested: Bytes::new(requested),
            limit: Bytes::new(limit),
        }
    }
}

impl From<MemoryError> for HtmlError {
    fn from(error: MemoryError) -> Self {
        Self::Memory(error)
    }
}

impl Error for HtmlError {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::Memory(error) => Some(error),
            Self::BudgetExceeded { .. }
            | Self::InvalidTagName
            | Self::InvalidAttributeName
            | Self::UnsafeUrl
            | Self::RawTextBreakout
            | Self::ScriptJson { .. }
            | Self::CommentBreakout
            | Self::NullByte
            | Self::StreamOutletCount { .. }
            | Self::InvalidSseField
            | Self::Format
            | Self::Localization
            | Self::BoundaryFinalizationFailed => None,
        }
    }
}
