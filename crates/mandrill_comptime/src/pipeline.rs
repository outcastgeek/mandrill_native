//! Compile-time Layer-1 `Pipeline` stage phase, canonical name (`snake_case` & `kebab-case`),
//! and key/value parameter validation matching `crates/mandrill_runtime/src/http.rs`.

use crate::ffi_util::{COMPTIME_ERR_CONFLICT, COMPTIME_ERR_INVALID_ARG};
use http::header::{HeaderName, HeaderValue};

/// Layer-1 pipeline phase code: `Before` (`0`).
pub const COMPTIME_PIPELINE_PHASE_BEFORE: u32 = 0;
/// Layer-1 pipeline phase code: `Preconditions` (`1`).
pub const COMPTIME_PIPELINE_PHASE_PRECONDITIONS: u32 = 1;
/// Layer-1 pipeline phase code: `After` (`2`).
pub const COMPTIME_PIPELINE_PHASE_AFTER: u32 = 2;
/// Layer-1 pipeline phase code: `OnExit` (`3`).
pub const COMPTIME_PIPELINE_PHASE_ON_EXIT: u32 = 3;

/// Validated Layer-1 pipeline phase discriminant.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum PipelinePhase {
    Before,
    Preconditions,
    After,
    OnExit,
}

impl PipelinePhase {
    const fn decode(raw: u32) -> Option<Self> {
        match raw {
            COMPTIME_PIPELINE_PHASE_BEFORE => Some(Self::Before),
            COMPTIME_PIPELINE_PHASE_PRECONDITIONS => Some(Self::Preconditions),
            COMPTIME_PIPELINE_PHASE_AFTER => Some(Self::After),
            COMPTIME_PIPELINE_PHASE_ON_EXIT => Some(Self::OnExit),
            _ => None,
        }
    }

    const fn label(self) -> &'static str {
        match self {
            Self::Before => "Before (0)",
            Self::Preconditions => "Preconditions (1)",
            Self::After => "After (2)",
            Self::OnExit => "OnExit (3)",
        }
    }
}

/// Allowed phase placement for one built-in stage name.
enum AllowedPhases {
    Single(PipelinePhase),
    BeforeOrAfter,
}

/// Map a canonical lowercase `snake_case` built-in stage name to its authoritative Layer-1 phase(s).
fn expected_phases_for_builtin(canonical_name: &str) -> Option<AllowedPhases> {
    match canonical_name {
        // `security_headers` is allowed in `Before` (MER shorthand expanding to `Before: csp_nonce`
        // + `After: security_headers`) and in `After` (direct Layer-1 `http.rs` registration).
        "security_headers" => Some(AllowedPhases::BeforeOrAfter),
        "pinned_localization" | "csp_nonce" | "locale_extract" | "body_limit" => {
            Some(AllowedPhases::Single(PipelinePhase::Before))
        }
        "etag_preconditions" => Some(AllowedPhases::Single(PipelinePhase::Preconditions)),
        "etag" | "compression" | "output_cache" | "cache_control" | "set_header" => {
            Some(AllowedPhases::Single(PipelinePhase::After))
        }
        "metrics" | "audit" | "access_log" => Some(AllowedPhases::Single(PipelinePhase::OnExit)),
        _ => None,
    }
}

/// Return whether `s` contains disallowed ASCII control characters (`0x00..=0x1F` except `HTAB`,
/// or `0x7F`), covering `NUL`, `CR`, and `LF`.
#[must_use]
fn contains_disallowed_ctl(s: &str) -> bool {
    s.bytes().any(|b| (b < 0x20 && b != b'\t') || b == 0x7F)
}

/// Validate a Layer-1 pipeline stage's phase code, stage name (`snake_case` or `kebab-case`),
/// and key/value parameter constraints.
///
/// # Errors
/// Returns `(COMPTIME_ERR_INVALID_ARG | COMPTIME_ERR_CONFLICT, diagnostic)` when the phase code
/// is unknown, the stage name is malformed, the stage is placed in an incompatible phase, or
/// key/value parameters violate HTTP header / `body_limit` constraints.
pub fn validate_pipeline_stage(
    phase_code: u32,
    name: &str,
    key: &str,
    value: &str,
) -> Result<(), (i32, String)> {
    let Some(phase) = PipelinePhase::decode(phase_code) else {
        return Err((
            COMPTIME_ERR_INVALID_ARG,
            format!(
                "Invalid pipeline stage phase code {phase_code} (expected 0=before, 1=preconditions, 2=after, 3=on_exit)"
            ),
        ));
    };

    if name.is_empty() || name.bytes().any(|b| b <= 0x20 || b == 0x7F) {
        return Err((
            COMPTIME_ERR_INVALID_ARG,
            String::from(
                "Invalid pipeline stage name: must be a non-empty ASCII token without whitespace or control characters",
            ),
        ));
    }

    if contains_disallowed_ctl(key) || contains_disallowed_ctl(value) {
        return Err((
            COMPTIME_ERR_INVALID_ARG,
            format!(
                "Invalid pipeline stage key/value (CTL/NUL/CR/LF prohibited) for stage '{name}'"
            ),
        ));
    }

    let canonical = name.to_ascii_lowercase().replace('-', "_");

    if let Some(allowed) = expected_phases_for_builtin(&canonical) {
        match allowed {
            AllowedPhases::Single(required) if phase != required => {
                return Err((
                    COMPTIME_ERR_CONFLICT,
                    format!(
                        "Invalid pipeline stage placement: stage '{name}' belongs in phase {}, got {}",
                        required.label(),
                        phase.label()
                    ),
                ));
            }
            AllowedPhases::BeforeOrAfter
                if !matches!(phase, PipelinePhase::Before | PipelinePhase::After) =>
            {
                return Err((
                    COMPTIME_ERR_CONFLICT,
                    format!(
                        "Invalid pipeline stage placement: stage '{name}' is allowed in phase Before (0) or After (2), got {}",
                        phase.label()
                    ),
                ));
            }
            AllowedPhases::Single(_) | AllowedPhases::BeforeOrAfter => {}
        }
    }

    validate_stage_parameters(&canonical, name, key, value)
}

/// Validate one HTTP header/parameter key via `http::header::HeaderName`.
fn validate_header_name(raw_name: &str, key: &str) -> Result<(), (i32, String)> {
    HeaderName::from_bytes(key.as_bytes()).map(|_| ()).map_err(|_| {
        (
            COMPTIME_ERR_INVALID_ARG,
            format!("Invalid pipeline stage '{raw_name}': invalid HTTP header/parameter key '{key}'"),
        )
    })
}

/// Validate one HTTP header/parameter value via `http::header::HeaderValue`.
fn validate_header_value(raw_name: &str, value: &str) -> Result<(), (i32, String)> {
    HeaderValue::from_str(value).map(|_| ()).map_err(|_| {
        (
            COMPTIME_ERR_INVALID_ARG,
            format!("Invalid pipeline stage '{raw_name}': invalid HTTP header/parameter value"),
        )
    })
}

/// Validate per-stage key/value constraints matching `crates/mandrill_runtime/src/http.rs:validate_stage_parameters`.
fn validate_stage_parameters(
    canonical: &str,
    raw_name: &str,
    key: &str,
    value: &str,
) -> Result<(), (i32, String)> {
    match canonical {
        "set_header" => {
            if key.is_empty() {
                return Err((
                    COMPTIME_ERR_INVALID_ARG,
                    format!(
                        "Invalid pipeline stage '{raw_name}': header name key must not be empty"
                    ),
                ));
            }
            validate_header_name(raw_name, key)?;
            validate_header_value(raw_name, value)
        }
        "cache_control" => {
            if value.is_empty() {
                return Err((
                    COMPTIME_ERR_INVALID_ARG,
                    format!(
                        "Invalid pipeline stage '{raw_name}': Cache-Control directive value must not be empty"
                    ),
                ));
            }
            if !key.is_empty() {
                validate_header_name(raw_name, key)?;
            }
            validate_header_value(raw_name, value)
        }
        "body_limit" => {
            if !key.is_empty() {
                validate_header_name(raw_name, key)?;
            }
            let parsed = value.trim().parse::<u64>().map_err(|_| {
                (
                    COMPTIME_ERR_INVALID_ARG,
                    format!(
                        "Invalid pipeline stage '{raw_name}': byte limit '{value}' must be a positive u64 integer"
                    ),
                )
            })?;
            if parsed == 0 {
                return Err((
                    COMPTIME_ERR_INVALID_ARG,
                    format!(
                        "Invalid pipeline stage '{raw_name}': byte limit must be >= 1 (got 0)"
                    ),
                ));
            }
            Ok(())
        }
        _ => {
            if !key.is_empty() {
                validate_header_name(raw_name, key)?;
                validate_header_value(raw_name, value)?;
            }
            Ok(())
        }
    }
}
