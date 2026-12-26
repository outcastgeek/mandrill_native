//! Hot-swappable per-runtime `tracing::Dispatch`, exact `::`-boundary target filter,
//! and bounded diagnostic log sink backed by `effect::JsonWriter` and `effect::StandardConsole`.

use effect::memory::MetadataLock;
use effect::{Console, ConsoleChannel, JsonWriter, JsonWriterPolicy, StandardConsole};
use std::cell::RefCell;
use std::collections::VecDeque;
use std::fmt::Write as _;
use std::num::NonZeroUsize;
use std::sync::Arc;
use tracing::field::{Field, Visit};
use tracing::span::{Attributes, Id, Record};
use tracing::subscriber::Interest;
use tracing::{Dispatch, Event, Level, Metadata, Subscriber};

thread_local! {
    static WORKER_DISPATCH_GUARD: RefCell<Option<tracing::dispatcher::DefaultGuard>> =
        const { RefCell::new(None) };
}

/// Install `dispatch` as the thread-local default on a worker thread without touching
/// process-global subscriber state.
pub fn install_worker_dispatch(dispatch: &Dispatch) {
    let guard = tracing::dispatcher::set_default(dispatch);
    WORKER_DISPATCH_GUARD.with(|cell| {
        *cell.borrow_mut() = Some(guard);
    });
}

/// Clear the worker thread's thread-local default dispatch guard on thread shutdown.
pub fn clear_worker_dispatch() {
    WORKER_DISPATCH_GUARD.with(|cell| {
        let _ = cell.borrow_mut().take();
    });
}

/// Hot-swappable per-runtime `tracing::Dispatch` holder safe for live reloads and
/// deterministic provider teardown before `PreparedMemory::seal()`.
#[derive(Clone)]
pub struct SharedDispatch {
    inner: Arc<MetadataLock<Dispatch>>,
}

impl SharedDispatch {
    /// Construct an empty hot-swappable dispatch initialized to `Dispatch::none()`.
    #[must_use]
    pub fn new() -> Self {
        Self {
            inner: Arc::new(MetadataLock::new(Dispatch::none())),
        }
    }

    /// Atomically replace the active dispatch and rebuild `tracing`'s callsite interest cache.
    pub fn swap(&self, next: Dispatch) {
        let old = self.inner.with(|slot| core::mem::replace(slot, next));
        drop(old);
        tracing::callsite::rebuild_interest_cache();
    }

    /// Clear the active dispatch to `Dispatch::none()`, releasing any retained subscriber owners.
    pub fn clear(&self) {
        self.swap(Dispatch::none());
    }

    /// Return a `tracing::Dispatch` forwarding every subscriber hook to the current inner slot.
    #[must_use]
    pub fn as_dispatch(&self) -> Dispatch {
        Dispatch::new(SwappableSubscriber {
            slot: Arc::clone(&self.inner),
        })
    }
}

impl Default for SharedDispatch {
    fn default() -> Self {
        Self::new()
    }
}

/// Forwarding subscriber delegating all `tracing::Subscriber` calls to [`SharedDispatch`].
struct SwappableSubscriber {
    slot: Arc<MetadataLock<Dispatch>>,
}

impl SwappableSubscriber {
    fn current(&self) -> Dispatch {
        self.slot.with(|d| d.clone())
    }
}

impl Subscriber for SwappableSubscriber {
    fn enabled(&self, metadata: &Metadata<'_>) -> bool {
        self.current().enabled(metadata)
    }
    fn register_callsite(&self, metadata: &'static Metadata<'static>) -> Interest {
        self.current().register_callsite(metadata)
    }
    fn new_span(&self, span: &Attributes<'_>) -> Id {
        self.current().new_span(span)
    }
    fn record(&self, span: &Id, values: &Record<'_>) {
        self.current().record(span, values);
    }
    fn record_follows_from(&self, span: &Id, follows: &Id) {
        self.current().record_follows_from(span, follows);
    }
    fn event(&self, event: &Event<'_>) {
        self.current().event(event);
    }
    fn enter(&self, span: &Id) {
        self.current().enter(span);
    }
    fn exit(&self, span: &Id) {
        self.current().exit(span);
    }
    fn clone_span(&self, id: &Id) -> Id {
        self.current().clone_span(id)
    }
    fn try_close(&self, id: Id) -> bool {
        self.current().try_close(id)
    }
}

/// Failure returned when parsing a comma-separated `target=level` tracing directive string.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TargetFilterError {
    /// Empty directive item (e.g., leading, trailing, or consecutive commas).
    EmptyDirective,
    /// Invalid Rust-style `::` module target path (empty segment or illegal character).
    InvalidTarget,
    /// Unrecognized tracing level token.
    InvalidLevel,
}

impl std::fmt::Display for TargetFilterError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::EmptyDirective => f.write_str("empty tracing filter directive"),
            Self::InvalidTarget => f.write_str("invalid tracing filter target path"),
            Self::InvalidLevel => f.write_str("invalid tracing filter level"),
        }
    }
}

impl std::error::Error for TargetFilterError {}

/// Exact `::` module-boundary longest-prefix per-target tracing filter.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct TargetFilter {
    default_level: Option<Level>,
    rules: Vec<(String, Option<Level>)>,
}

impl TargetFilter {
    /// Parse a comma-separated `target=level` filter string (e.g. `"info,effect_sql=debug"`).
    ///
    /// # Errors
    /// Returns [`TargetFilterError`] on empty items, invalid target syntax, or unknown levels.
    pub fn parse(raw: &str) -> Result<Self, TargetFilterError> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Ok(Self::default());
        }
        let mut default_level = None;
        let mut rules: Vec<(String, Option<Level>)> = Vec::new();
        for part in trimmed.split(',') {
            let item = part.trim();
            if item.is_empty() {
                return Err(TargetFilterError::EmptyDirective);
            }
            if let Some((target, lvl_str)) = item.split_once('=') {
                let target = target.trim();
                validate_target_path(target)?;
                let parsed = parse_level_opt(lvl_str.trim())?;
                if let Some(existing) = rules.iter_mut().find(|(k, _)| k == target) {
                    existing.1 = parsed;
                } else {
                    rules.push((target.to_owned(), parsed));
                }
            } else {
                default_level = parse_level_opt(item)?;
            }
        }
        Ok(Self {
            default_level,
            rules,
        })
    }

    /// Evaluate whether `target` at `level` is permitted under longest exact-`::`-boundary match.
    #[must_use]
    pub fn allows(&self, target: &str, level: Level) -> bool {
        let mut matched: Option<(usize, Option<Level>)> = None;
        for (prefix, max_lvl) in &self.rules {
            let is_match = target == prefix
                || target
                    .strip_prefix(prefix.as_str())
                    .is_some_and(|rest| rest.starts_with("::"));
            if is_match && matched.is_none_or(|(best, _)| prefix.len() > best) {
                matched = Some((prefix.len(), *max_lvl));
            }
        }
        let limit = matched.map_or(self.default_level, |(_, lvl)| lvl);
        limit.is_some_and(|max_lvl| level <= max_lvl)
    }
}

fn validate_target_path(target: &str) -> Result<(), TargetFilterError> {
    if target.is_empty() {
        return Err(TargetFilterError::InvalidTarget);
    }
    for seg in target.split("::") {
        if seg.is_empty()
            || !seg
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
        {
            return Err(TargetFilterError::InvalidTarget);
        }
    }
    Ok(())
}

const fn parse_level_opt(raw: &str) -> Result<Option<Level>, TargetFilterError> {
    if raw.eq_ignore_ascii_case("off") || raw.eq_ignore_ascii_case("none") {
        Ok(None)
    } else if raw.eq_ignore_ascii_case("error") {
        Ok(Some(Level::ERROR))
    } else if raw.eq_ignore_ascii_case("warn") || raw.eq_ignore_ascii_case("warning") {
        Ok(Some(Level::WARN))
    } else if raw.eq_ignore_ascii_case("info") {
        Ok(Some(Level::INFO))
    } else if raw.eq_ignore_ascii_case("debug") {
        Ok(Some(Level::DEBUG))
    } else if raw.eq_ignore_ascii_case("trace") {
        Ok(Some(Level::TRACE))
    } else {
        Err(TargetFilterError::InvalidLevel)
    }
}

struct SinkState {
    filter: TargetFilter,
    console_output: bool,
    json_format: bool,
    max_logs: usize,
    recent_logs: VecDeque<String>,
}

/// Thread-safe per-target filter + bounded recent-log ring with optional stderr
/// (`effect::StandardConsole`) and JSON (`effect::JsonWriter`) formatting.
pub struct FilterLogSink {
    state: MetadataLock<SinkState>,
    is_redacted_field: fn(&str) -> bool,
}

impl FilterLogSink {
    /// Construct a bounded log sink retaining up to `max_logs` recent formatted lines.
    #[must_use]
    pub fn new(max_logs: usize, is_redacted_field: fn(&str) -> bool) -> Self {
        Self {
            state: MetadataLock::new(SinkState {
                filter: TargetFilter::default(),
                console_output: false,
                json_format: false,
                max_logs,
                recent_logs: VecDeque::new(),
            }),
            is_redacted_field,
        }
    }

    /// Check whether `target` at `level` is currently permitted by the active [`TargetFilter`].
    #[must_use]
    pub fn allows(&self, target: &str, level: Level) -> bool {
        self.state.with(|s| s.filter.allows(target, level))
    }

    /// Atomically apply a pre-validated [`TargetFilter`] and output formatting flags.
    pub fn apply_filter(&self, filter: TargetFilter, console_output: bool, json_format: bool) {
        self.state.with(|s| {
            s.filter = filter;
            s.console_output = console_output;
            s.json_format = json_format;
        });
    }

    /// Parse `directives` and atomically swap the active filter on success (leaving the prior
    /// filter completely unchanged on parse error).
    ///
    /// # Errors
    /// Returns [`TargetFilterError`] without modifying active rules if parsing fails.
    pub fn set_directives_atomic(
        &self,
        directives: &str,
        console_output: bool,
        json_format: bool,
    ) -> Result<(), TargetFilterError> {
        let parsed = TargetFilter::parse(directives)?;
        self.apply_filter(parsed, console_output, json_format);
        Ok(())
    }

    /// Record a `tracing::Event`, evaluating `effect.target` override (if present) against the
    /// active filter, redacting forbidden fields, and emitting to ring + optional stderr.
    pub fn record_event(&self, event: &Event<'_>) {
        let meta = event.metadata();
        let mut visitor = EventFieldVisitor::new(self.is_redacted_field);
        event.record(&mut visitor);
        let (custom_target, custom_trace_id, body) = visitor.finish();
        let effective_target = custom_target.as_deref().unwrap_or_else(|| meta.target());
        let level_label = meta.level().as_str();
        let trace_id = custom_trace_id.as_deref();
        let console_line = self.state.with(|s| {
            if !s.filter.allows(effective_target, *meta.level()) {
                return None;
            }
            let line = if s.json_format {
                format_log_json(level_label, effective_target, trace_id, &body)
            } else if let Some(tid) = trace_id {
                format!("{level_label}\t{effective_target}\t{tid}\t{body}")
            } else {
                format!("{level_label}\t{effective_target}\t{body}")
            };
            if s.max_logs > 0 {
                while s.recent_logs.len() >= s.max_logs {
                    let _ = s.recent_logs.pop_front();
                }
                s.recent_logs.push_back(line.clone());
            }
            s.console_output.then_some(line)
        });
        if let Some(line) = console_line {
            let _ = StandardConsole.write(ConsoleChannel::Error, &line);
        }
    }

    /// Return all retained recent log lines separated by newlines.
    #[must_use]
    pub fn read_recent_logs(&self) -> String {
        self.state.with(|s| {
            let mut out = String::new();
            for (idx, line) in s.recent_logs.iter().enumerate() {
                if idx > 0 {
                    out.push('\n');
                }
                out.push_str(line);
            }
            out
        })
    }

    /// Clear retained recent log lines.
    pub fn clear_logs(&self) {
        self.state.with(|s| s.recent_logs.clear());
    }
}

struct EventFieldVisitor {
    is_redacted: fn(&str) -> bool,
    message: String,
    fields: String,
    custom_target: Option<String>,
    custom_trace_id: Option<String>,
}

impl EventFieldVisitor {
    const fn new(is_redacted: fn(&str) -> bool) -> Self {
        Self {
            is_redacted,
            message: String::new(),
            fields: String::new(),
            custom_target: None,
            custom_trace_id: None,
        }
    }

    fn finish(self) -> (Option<String>, Option<String>, String) {
        let body = if self.message.is_empty() {
            self.fields
        } else if self.fields.is_empty() {
            self.message
        } else {
            format!("{} {}", self.message, self.fields)
        };
        (self.custom_target, self.custom_trace_id, body)
    }
}

impl Visit for EventFieldVisitor {
    fn record_debug(&mut self, field: &Field, value: &dyn core::fmt::Debug) {
        match field.name() {
            "message" => {
                let _ = write!(self.message, "{value:?}");
            }
            "effect.target" | "effect.trace_id" => {}
            name if !(self.is_redacted)(name) => {
                if !self.fields.is_empty() {
                    self.fields.push(' ');
                }
                let _ = write!(self.fields, "{name}={value:?}");
            }
            _ => {}
        }
    }

    fn record_str(&mut self, field: &Field, value: &str) {
        match field.name() {
            "effect.target" => {
                if !value.is_empty() {
                    self.custom_target = Some(value.to_owned());
                }
            }
            "effect.trace_id" => {
                if !value.is_empty() {
                    self.custom_trace_id = Some(value.to_owned());
                }
            }
            "message" => self.message.push_str(value),
            name if !(self.is_redacted)(name) => {
                if !self.fields.is_empty() {
                    self.fields.push(' ');
                }
                let _ = write!(self.fields, "{name}={value}");
            }
            _ => {}
        }
    }
}

fn jw_str(w: &mut JsonWriter, key: &str, val: &str) -> Result<(), effect::SchemaIssue> {
    w.property(key)?;
    w.string(val)
}

fn format_log_json(level: &str, target: &str, trace_id: Option<&str>, message: &str) -> String {
    let cap = level
        .len()
        .saturating_add(target.len())
        .saturating_add(message.len())
        .saturating_add(256);
    let policy = JsonWriterPolicy {
        bytes: NonZeroUsize::new(cap).unwrap_or(NonZeroUsize::MIN),
        depth: NonZeroUsize::MIN.saturating_add(3),
    };
    let mut w = JsonWriter::new(policy);
    let ok = w.begin_object().is_ok()
        && jw_str(&mut w, "level", level).is_ok()
        && jw_str(&mut w, "target", target).is_ok()
        && trace_id.is_none_or(|tid| jw_str(&mut w, "trace_id", tid).is_ok())
        && jw_str(&mut w, "message", message).is_ok()
        && w.end_object().is_ok();
    if ok
        && let Ok(raw) = w.finish()
        && let Ok(s) = String::from_utf8(raw)
    {
        return s;
    }
    format!("{level}\t{target}\t{message}")
}
