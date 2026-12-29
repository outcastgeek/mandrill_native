//! Hot-swappable per-runtime `tracing::Dispatch`, exact `::`-boundary target filter,
//! lock-free max-level fast-path, protected high-severity log lane, span waterfall ring,
//! and regional (`PreparedMemory`) or ordinary diagnostic sink backed by `effect::JsonWriter`
//! and optional caller-injected `effect::Console`.

use effect::memory::{
    Buffer, Bytes, FixedVector, MemoryError, MetadataLock, PreparedMemory, RegionAllocator,
    RegionId,
};
use effect::{
    Console, ConsoleChannel, JsonValue, JsonWriter, JsonWriterPolicy, PureCodec, SchemaIssue,
    json_f64,
};
use std::alloc::Layout;
use std::cell::RefCell;
use std::collections::VecDeque;
use std::fmt::Write as _;
use std::num::NonZeroUsize;
use std::sync::atomic::{AtomicU8, AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::{SystemTime, UNIX_EPOCH};
use tracing::field::{Field, Visit};
use tracing::span::{Attributes, Id, Record};
use tracing::subscriber::Interest;
use tracing::{Dispatch, Event, Level, Metadata, Subscriber};

/// Lock-free rank encoding for `OFF`.
const LEVEL_OFF: u8 = 0;
/// Lock-free rank encoding for `ERROR`.
const LEVEL_ERROR: u8 = 1;
/// Lock-free rank encoding for `WARN`.
const LEVEL_WARN: u8 = 2;
/// Lock-free rank encoding for `INFO`.
const LEVEL_INFO: u8 = 3;
/// Lock-free rank encoding for `DEBUG`.
const LEVEL_DEBUG: u8 = 4;
/// Lock-free rank encoding for `TRACE`.
const LEVEL_TRACE: u8 = 5;

/// Bytes provisioned in the regional rule target text buffer per configured rule slot.
const RULE_TARGET_BYTES_PER_RULE: usize = 128;
/// Maximum fields captured from a single `tracing::Event` without heap allocation.
const MAX_EVENT_FIELDS: usize = 32;
/// Stack-allocated UTF-8 arena size for single-event field visiting.
const EVENT_ARENA_BYTES: usize = 4096;
/// Stack-allocated scratch size for structured `effect.annotations` unpacking.
const ANNOTATIONS_SCRATCH_BYTES: usize = 2048;
/// Stack-allocated scratch size for two-stage `effect.target` peeking.
const TARGET_PEEK_BYTES: usize = 128;
/// Stack-allocated buffer size for out-of-lock stderr console emission.
const CONSOLE_STACK_BYTES: usize = 4096;
/// Maximum field count tracked for JSON duplicate-key suppression.
const MAX_JSON_SEEN_KEYS: usize = 48;

/// Cached direct `f64` JSON codec delegating to `effect::JsonWriter`'s finite float formatter.
static JSON_F64_CODEC: OnceLock<PureCodec<f64, JsonValue>> = OnceLock::new();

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

/// Failure returned when parsing or applying a comma-separated `target=level` tracing directive string.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TargetFilterError {
    /// Empty directive item (e.g., leading, trailing, or consecutive commas).
    EmptyDirective,
    /// Invalid Rust-style `::` module target path (empty segment or illegal character).
    InvalidTarget,
    /// Unrecognized tracing level token.
    InvalidLevel,
    /// Directive rule count or rule target bytes exceed the sink's prepared regional budget.
    CapacityExceeded,
}

impl std::fmt::Display for TargetFilterError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::EmptyDirective => f.write_str("empty tracing filter directive"),
            Self::InvalidTarget => f.write_str("invalid tracing filter target path"),
            Self::InvalidLevel => f.write_str("invalid tracing filter level"),
            Self::CapacityExceeded => f.write_str("tracing filter rules exceed prepared capacity"),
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
            if matches_target_prefix(target, prefix.as_str())
                && matched.is_none_or(|(best, _)| prefix.len() > best)
            {
                matched = Some((prefix.len(), *max_lvl));
            }
        }
        let limit = matched.map_or(self.default_level, |(_, lvl)| lvl);
        limit.is_some_and(|max_lvl| level <= max_lvl)
    }

    /// Compute the maximum enabled level rank across `default_level` and every per-target rule.
    #[must_use]
    fn max_enabled_rank(&self) -> u8 {
        let mut max_rank = opt_level_rank(self.default_level);
        for (_, lvl) in &self.rules {
            let r = opt_level_rank(*lvl);
            if r > max_rank {
                max_rank = r;
            }
        }
        max_rank
    }
}

/// Return whether `target` equals `prefix` or starts with `<prefix>::`.
fn matches_target_prefix(target: &str, prefix: &str) -> bool {
    target == prefix
        || target
            .strip_prefix(prefix)
            .is_some_and(|rest| rest.starts_with("::"))
}

/// Convert a `tracing::Level` into its monotonic numeric rank (`1 = ERROR .. 5 = TRACE`).
const fn level_rank(level: Level) -> u8 {
    match level {
        Level::ERROR => LEVEL_ERROR,
        Level::WARN => LEVEL_WARN,
        Level::INFO => LEVEL_INFO,
        Level::DEBUG => LEVEL_DEBUG,
        Level::TRACE => LEVEL_TRACE,
    }
}

/// Convert an optional maximum `tracing::Level` (`None = OFF`) to its numeric rank (`0..=5`).
const fn opt_level_rank(level: Option<Level>) -> u8 {
    match level {
        None => LEVEL_OFF,
        Some(lvl) => level_rank(lvl),
    }
}

/// Return whether `level` belongs to the protected high-severity (`ERROR`/`WARN`) lane.
const fn is_protected_level(level: Level) -> bool {
    matches!(level, Level::ERROR | Level::WARN)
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

/// Typed structured field value preserved verbatim in SRE text and JSON envelopes.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum SinkFieldValue<'a> {
    /// Borrowed UTF-8 string value.
    Str(&'a str),
    /// Signed 64-bit integer value.
    I64(i64),
    /// Unsigned 64-bit integer value.
    U64(u64),
    /// IEEE-754 64-bit floating-point value (serialized as `null` in JSON if non-finite).
    F64(f64),
    /// Boolean value.
    Bool(bool),
}

/// Borrowed trace and span correlation context attached to events and span lifecycle records.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SinkTraceContext<'a> {
    /// Distributed W3C trace identifier (empty when absent).
    pub trace_id: &'a str,
    /// Active span identifier (empty when absent).
    pub span_id: &'a str,
    /// Parent span identifier (empty when root or absent).
    pub parent_span_id: &'a str,
    /// OpenTelemetry span kind label (e.g. `"server"`, `"client"`, `"internal"`).
    pub kind: &'a str,
    /// Active span name (empty when absent).
    pub span_name: &'a str,
}

/// Borrowed structured event payload submitted directly to [`FilterLogSink::record_structured_event`].
#[derive(Clone, Copy, Debug)]
pub struct SinkEventRecord<'a> {
    /// Event severity level.
    pub level: Level,
    /// Effective module or subsystem target evaluated against the active [`TargetFilter`].
    pub target: &'a str,
    /// Discrete structured event identifier (empty when unnamed).
    pub event: &'a str,
    /// Human-readable event message (empty when omitted).
    pub message: &'a str,
    /// Trace and active-span correlation fields.
    pub ctx: SinkTraceContext<'a>,
    /// Typed event fields redacted through the sink's redaction predicate before emission.
    pub fields: &'a [(&'a str, SinkFieldValue<'a>)],
}

/// Borrowed completed span summary submitted to [`FilterLogSink::record_span_close`].
#[derive(Clone, Copy, Debug)]
pub struct SinkSpanRecord<'a> {
    /// Span severity level evaluated against the active [`TargetFilter`].
    pub level: Level,
    /// Span target module/subsystem path.
    pub target: &'a str,
    /// Span name.
    pub name: &'a str,
    /// Span kind label (e.g. `"server"`, `"client"`, `"internal"`).
    pub kind: &'a str,
    /// Distributed W3C trace identifier.
    pub trace_id: &'a str,
    /// Span identifier.
    pub span_id: &'a str,
    /// Parent span identifier (empty for root spans).
    pub parent_span_id: &'a str,
    /// Elapsed span duration in milliseconds.
    pub dur_ms: f64,
    /// Completion status label (e.g. `"ok"`, `"error"`, `"cancelled"`).
    pub status: &'a str,
    /// Typed span attributes redacted before emission.
    pub fields: &'a [(&'a str, SinkFieldValue<'a>)],
}

/// Caller-selected regional storage bounds for [`FilterLogSink::prepare_in`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PreparedFilterLogSinkCapacity {
    /// Maximum low-severity (`INFO`/`DEBUG`/`TRACE`) log records retained in the regional ring.
    pub max_logs: usize,
    /// Maximum protected high-severity (`ERROR`/`WARN`) log records retained in the regional lane.
    pub max_protected_logs: usize,
    /// Maximum recent span waterfall records retained in the regional ring.
    pub max_spans: usize,
    /// Maximum UTF-8 bytes per retained log or span line buffer.
    pub line_bytes: Bytes,
    /// Maximum per-target filter rules retained in regional rule storage.
    pub max_rules: usize,
}

/// Exact checked regional demand for preparing a [`FilterLogSink`] via [`FilterLogSink::prepare_in`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PreparedFilterLogSinkDemand {
    /// Exact payload bytes in the sink region, excluding region allocator headers and rounding.
    pub storage_bytes: Bytes,
    /// Exact partition capacity in a fresh aligned sink region, including region allocator
    /// headers and block rounding for every internal allocation.
    pub partition_bytes: Bytes,
    /// Exact count of non-zero regional allocations made inside the sink region.
    pub allocations: usize,
}

impl PreparedFilterLogSinkCapacity {
    /// Actual regional payload bytes excluding allocator headers and block rounding.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the selected capacities cannot be represented.
    pub fn storage_bytes(self) -> Result<Bytes, MemoryError> {
        Ok(self.partition_demand()?.storage_bytes)
    }

    /// Exact partition capacity in a fresh aligned region, including region allocator headers
    /// and block rounding for every internal sink allocation.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the selected capacities cannot be represented.
    pub fn partition_bytes(self) -> Result<Bytes, MemoryError> {
        Ok(self.partition_demand()?.partition_bytes)
    }

    /// Complete regional demand (payload bytes, exact partition bytes, and allocation count)
    /// for preparing this capacity in a dedicated fresh aligned region.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the selected capacities cannot be represented.
    pub fn partition_demand(self) -> Result<PreparedFilterLogSinkDemand, MemoryError> {
        let total_slots = self
            .max_logs
            .checked_add(self.max_protected_logs)
            .and_then(|n| n.checked_add(self.max_spans))
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let slots_vec = Layout::array::<PreparedLineSlot>(total_slots)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let line_buf =
            Layout::array::<u8>(self.line_bytes.get()).map_err(|_| MemoryError::InvalidLayout)?;
        let rule_vec = Layout::array::<PreparedRuleEntry>(self.max_rules)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let rule_bytes_len = self
            .max_rules
            .checked_mul(RULE_TARGET_BYTES_PER_RULE)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let rule_text =
            Layout::array::<u8>(rule_bytes_len).map_err(|_| MemoryError::InvalidLayout)?;
        let total_line_bufs = total_slots
            .checked_add(1)
            .ok_or(MemoryError::ArithmeticOverflow)?;

        let mut acc = (Bytes::new(0), Bytes::new(0), 0_usize);
        acc = add_alloc(acc, slots_vec, 1)?;
        acc = add_alloc(acc, line_buf, total_line_bufs)?;
        acc = add_alloc(acc, rule_vec, 1)?;
        acc = add_alloc(acc, rule_text, 1)?;

        Ok(PreparedFilterLogSinkDemand {
            storage_bytes: acc.0,
            partition_bytes: acc.1,
            allocations: acc.2,
        })
    }
}

/// Accumulate payload bytes, exact fresh-partition bytes, and allocation count for `count` copies of `layout`.
fn add_alloc(
    acc: (Bytes, Bytes, usize),
    layout: Layout,
    count: usize,
) -> Result<(Bytes, Bytes, usize), MemoryError> {
    if count == 0 || layout.size() == 0 {
        return Ok(acc);
    }
    let one_storage = Bytes::new(layout.size());
    let one_partition = RegionAllocator::fresh_partition_capacity(layout)?;
    let next_storage = acc.0.checked_add(one_storage.checked_mul(count)?)?;
    let next_partition = acc.1.checked_add(one_partition.checked_mul(count)?)?;
    let next_allocs = acc
        .2
        .checked_add(count)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    Ok((next_storage, next_partition, next_allocs))
}

/// One retained line slot inside a regional [`PreparedRingBank`].
struct PreparedLineSlot {
    seq: u64,
    bytes: Buffer<'static>,
}

/// Cursor tracking one contiguous ring partition inside [`PreparedRingBank::slots`].
#[derive(Clone, Copy)]
struct RingCursor {
    base: usize,
    cap: usize,
    head: usize,
    len: usize,
}

impl RingCursor {
    const fn new(base: usize, cap: usize) -> Self {
        Self {
            base,
            cap,
            head: 0,
            len: 0,
        }
    }

    fn clear(&mut self, slots: &mut [PreparedLineSlot]) {
        self.head = 0;
        self.len = 0;
        let end = self.base.saturating_add(self.cap);
        if let Some(slice) = slots.get_mut(self.base..end) {
            for slot in slice {
                slot.seq = 0;
                slot.bytes.clear();
            }
        }
    }

    /// Push one formatted UTF-8 line, returning `true` if an oldest entry was evicted.
    fn push(&mut self, slots: &mut [PreparedLineSlot], seq: u64, payload: &[u8]) -> bool {
        if self.cap == 0 {
            return false;
        }
        let evicted = self.len == self.cap;
        let rel = if evicted {
            let slot_idx = self.head;
            self.head = next_ring_index(self.head, self.cap);
            slot_idx
        } else {
            let slot_idx = (self.head + self.len) % self.cap;
            self.len += 1;
            slot_idx
        };
        if let Some(slot) = slots.get_mut(self.base.saturating_add(rel)) {
            slot.seq = seq;
            write_truncated_utf8(&mut slot.bytes, payload);
        }
        evicted
    }

    /// Borrow the `offset`-th oldest retained `(seq, text)` pair.
    fn get_ordered<'a>(
        &self,
        slots: &'a [PreparedLineSlot],
        offset: usize,
    ) -> Option<(u64, &'a str)> {
        if offset >= self.len || self.cap == 0 {
            return None;
        }
        let rel = (self.head + offset) % self.cap;
        let slot = slots.get(self.base.saturating_add(rel))?;
        let text = core::str::from_utf8(slot.bytes.as_slice()).unwrap_or("");
        Some((slot.seq, text))
    }
}

/// Consolidated regional ring bank storing low-severity logs, protected `ERROR`/`WARN` logs,
/// and span waterfall slots inside one `FixedVector` of preallocated regional `Buffer`s.
struct PreparedRingBank {
    slots: FixedVector<'static, PreparedLineSlot>,
    low_logs: RingCursor,
    protected_logs: RingCursor,
    spans: RingCursor,
}

impl PreparedRingBank {
    fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        cap: PreparedFilterLogSinkCapacity,
    ) -> Result<Self, MemoryError> {
        let total = cap
            .max_logs
            .checked_add(cap.max_protected_logs)
            .and_then(|n| n.checked_add(cap.max_spans))
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let mut slots = FixedVector::prepare(memory.allocator(region)?, total)?;
        for _ in 0..total {
            let bytes = memory.buffer(region, cap.line_bytes)?;
            slots
                .push(PreparedLineSlot { seq: 0, bytes })
                .map_err(|_| MemoryError::CollectionReservationFailed)?;
        }
        let prot_base = cap.max_logs;
        let span_base = prot_base.saturating_add(cap.max_protected_logs);
        Ok(Self {
            slots,
            low_logs: RingCursor::new(0, cap.max_logs),
            protected_logs: RingCursor::new(prot_base, cap.max_protected_logs),
            spans: RingCursor::new(span_base, cap.max_spans),
        })
    }

    const fn protected_log_count(&self) -> usize {
        self.protected_logs.len
    }

    fn clear_logs(&mut self) {
        let slice = self.slots.as_mut_slice();
        self.low_logs.clear(slice);
        self.protected_logs.clear(slice);
    }

    fn clear_spans(&mut self) {
        self.spans.clear(self.slots.as_mut_slice());
    }

    fn push(&mut self, dest: RecordLane, seq: u64, payload: &[u8]) -> bool {
        let slice = self.slots.as_mut_slice();
        match dest {
            RecordLane::Span => {
                let _ = self.spans.push(slice, seq, payload);
                false
            }
            RecordLane::Log(level) => {
                if is_protected_level(level) && self.protected_logs.cap > 0 {
                    let _ = self.protected_logs.push(slice, seq, payload);
                    false
                } else {
                    self.low_logs.push(slice, seq, payload)
                }
            }
        }
    }

    fn read_recent_logs(&self) -> String {
        let slice = self.slots.as_slice();
        merge_ordered_lines(
            self.low_logs.len,
            |i| self.low_logs.get_ordered(slice, i),
            self.protected_logs.len,
            |i| self.protected_logs.get_ordered(slice, i),
        )
    }

    fn read_recent_logs_into(&self, dst: &mut [u8]) -> Result<usize, usize> {
        let slice = self.slots.as_slice();
        merge_ordered_lines_into(
            dst,
            self.low_logs.len,
            |i| self.low_logs.get_ordered(slice, i),
            self.protected_logs.len,
            |i| self.protected_logs.get_ordered(slice, i),
        )
    }

    fn read_recent_spans(&self) -> String {
        let slice = self.slots.as_slice();
        let mut out = String::new();
        for idx in 0..self.spans.len {
            if let Some((_, text)) = self.spans.get_ordered(slice, idx) {
                if idx > 0 {
                    out.push('\n');
                }
                out.push_str(text);
            }
        }
        out
    }

    fn read_recent_spans_into(&self, dst: &mut [u8]) -> Result<usize, usize> {
        let slice = self.slots.as_slice();
        merge_ordered_lines_into(
            dst,
            self.spans.len,
            |i| self.spans.get_ordered(slice, i),
            0,
            |_| None,
        )
    }
}

const fn next_ring_index(index: usize, cap: usize) -> usize {
    let next = index + 1;
    if next >= cap { 0 } else { next }
}

/// Copy valid UTF-8 bytes into `dst`, truncating cleanly on a UTF-8 char boundary if oversized.
fn write_truncated_utf8(dst: &mut Buffer<'static>, src: &[u8]) {
    dst.clear();
    let cap = dst.capacity().get();
    if cap == 0 {
        return;
    }
    let slice = if src.len() <= cap {
        src
    } else {
        let mut end = cap;
        while end > 0 && core::str::from_utf8(src.get(..end).unwrap_or(&[])).is_err() {
            end -= 1;
        }
        src.get(..end).unwrap_or(&[])
    };
    let _ = dst.extend_from_slice(slice);
}

/// Regional descriptor for one per-target rule stored inside [`PreparedRuleStore`].
#[derive(Clone, Copy)]
struct PreparedRuleEntry {
    start: usize,
    len: usize,
    level: Option<Level>,
}

/// Regional per-target rule table backed strictly by `FixedVector` + `Buffer`.
struct PreparedRuleStore {
    default_level: Option<Level>,
    rules: FixedVector<'static, PreparedRuleEntry>,
    target_bytes: Buffer<'static>,
}

impl PreparedRuleStore {
    fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        max_rules: usize,
    ) -> Result<Self, MemoryError> {
        let rules = FixedVector::prepare(memory.allocator(region)?, max_rules)?;
        let text_len = max_rules
            .checked_mul(RULE_TARGET_BYTES_PER_RULE)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let target_bytes = memory.buffer(region, Bytes::new(text_len))?;
        Ok(Self {
            default_level: None,
            rules,
            target_bytes,
        })
    }

    fn allows(&self, target: &str, level: Level) -> bool {
        let mut matched: Option<(usize, Option<Level>)> = None;
        let raw = self.target_bytes.as_slice();
        for entry in self.rules.as_slice() {
            let end = entry.start.saturating_add(entry.len);
            let Some(prefix) = raw
                .get(entry.start..end)
                .and_then(|b| core::str::from_utf8(b).ok())
            else {
                continue;
            };
            if matches_target_prefix(target, prefix)
                && matched.is_none_or(|(best, _)| prefix.len() > best)
            {
                matched = Some((prefix.len(), entry.level));
            }
        }
        let limit = matched.map_or(self.default_level, |(_, lvl)| lvl);
        limit.is_some_and(|max_lvl| level <= max_lvl)
    }

    fn validate_filter(&self, filter: &TargetFilter) -> Result<(), TargetFilterError> {
        if filter.rules.len() > self.rules.capacity() {
            return Err(TargetFilterError::CapacityExceeded);
        }
        let mut total_bytes = 0_usize;
        for (target, _) in &filter.rules {
            total_bytes = total_bytes
                .checked_add(target.len())
                .ok_or(TargetFilterError::CapacityExceeded)?;
        }
        if total_bytes > self.target_bytes.capacity().get() {
            return Err(TargetFilterError::CapacityExceeded);
        }
        Ok(())
    }

    fn replace_from(&mut self, filter: &TargetFilter) -> Result<u8, TargetFilterError> {
        self.validate_filter(filter)?;
        self.rules.clear();
        self.target_bytes.clear();
        self.default_level = filter.default_level;
        for (target, lvl) in &filter.rules {
            let start = self.target_bytes.len();
            self.target_bytes
                .extend_from_slice(target.as_bytes())
                .map_err(|_| TargetFilterError::CapacityExceeded)?;
            self.rules
                .push(PreparedRuleEntry {
                    start,
                    len: target.len(),
                    level: *lvl,
                })
                .map_err(|_| TargetFilterError::CapacityExceeded)?;
        }
        Ok(filter.max_enabled_rank())
    }

    /// Zero-allocation two-pass validation and atomic swap directly from a directive string.
    fn replace_from_directives(&mut self, raw: &str) -> Result<u8, TargetFilterError> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            self.rules.clear();
            self.target_bytes.clear();
            self.default_level = None;
            return Ok(LEVEL_OFF);
        }
        // Pass 1: validate every directive item and check regional rule capacity before mutating.
        let mut unique_count = 0_usize;
        let mut total_bytes = 0_usize;
        for (seen_parts, part) in trimmed.split(',').enumerate() {
            let item = part.trim();
            if item.is_empty() {
                return Err(TargetFilterError::EmptyDirective);
            }
            if let Some((target, lvl_str)) = item.split_once('=') {
                let target = target.trim();
                validate_target_path(target)?;
                let _ = parse_level_opt(lvl_str.trim())?;
                if !is_earlier_directive_target(trimmed, seen_parts, target) {
                    unique_count = unique_count
                        .checked_add(1)
                        .ok_or(TargetFilterError::CapacityExceeded)?;
                    total_bytes = total_bytes
                        .checked_add(target.len())
                        .ok_or(TargetFilterError::CapacityExceeded)?;
                }
            } else {
                let _ = parse_level_opt(item)?;
            }
        }
        if unique_count > self.rules.capacity() || total_bytes > self.target_bytes.capacity().get()
        {
            return Err(TargetFilterError::CapacityExceeded);
        }

        // Pass 2: validated — write directly into regional rule storage with zero heap allocations.
        self.rules.clear();
        self.target_bytes.clear();
        self.default_level = None;
        for part in trimmed.split(',') {
            let item = part.trim();
            if let Some((target, lvl_str)) = item.split_once('=') {
                let target = target.trim();
                let parsed = parse_level_opt(lvl_str.trim())?;
                if let Some(existing_idx) = self.find_rule_index(target) {
                    if let Some(slot) = self.rules.as_mut_slice().get_mut(existing_idx) {
                        slot.level = parsed;
                    }
                } else {
                    let start = self.target_bytes.len();
                    self.target_bytes
                        .extend_from_slice(target.as_bytes())
                        .map_err(|_| TargetFilterError::CapacityExceeded)?;
                    self.rules
                        .push(PreparedRuleEntry {
                            start,
                            len: target.len(),
                            level: parsed,
                        })
                        .map_err(|_| TargetFilterError::CapacityExceeded)?;
                }
            } else {
                self.default_level = parse_level_opt(item)?;
            }
        }
        Ok(self.max_enabled_rank())
    }

    fn find_rule_index(&self, target: &str) -> Option<usize> {
        let raw = self.target_bytes.as_slice();
        self.rules.as_slice().iter().position(|entry| {
            let end = entry.start.saturating_add(entry.len);
            raw.get(entry.start..end) == Some(target.as_bytes())
        })
    }

    fn max_enabled_rank(&self) -> u8 {
        let mut max_rank = opt_level_rank(self.default_level);
        for entry in self.rules.as_slice() {
            let r = opt_level_rank(entry.level);
            if r > max_rank {
                max_rank = r;
            }
        }
        max_rank
    }
}

/// Check whether `target` already appeared in an earlier comma-separated directive before `index`.
fn is_earlier_directive_target(trimmed: &str, index: usize, target: &str) -> bool {
    trimmed
        .split(',')
        .take(index)
        .filter_map(|p| p.trim().split_once('='))
        .any(|(t, _)| t.trim() == target)
}

/// Ordinary heap-backed filter and bounded rings used by [`FilterLogSink::new`].
struct OrdinarySinkStorage {
    filter: TargetFilter,
    low_logs: VecDeque<(u64, String)>,
    protected_logs: VecDeque<(u64, String)>,
    spans: VecDeque<(u64, String)>,
    max_logs: usize,
    max_protected_logs: usize,
    max_spans: usize,
}

impl OrdinarySinkStorage {
    /// Push one formatted line into the selected ring; returns `true` only on low-severity eviction.
    fn push(&mut self, dest: RecordLane, seq: u64, payload: &str) -> bool {
        match dest {
            RecordLane::Span => {
                if self.max_spans > 0 {
                    while self.spans.len() >= self.max_spans {
                        let _ = self.spans.pop_front();
                    }
                    self.spans.push_back((seq, payload.to_owned()));
                }
                false
            }
            RecordLane::Log(level) => {
                if is_protected_level(level) && self.max_protected_logs > 0 {
                    while self.protected_logs.len() >= self.max_protected_logs {
                        let _ = self.protected_logs.pop_front();
                    }
                    self.protected_logs.push_back((seq, payload.to_owned()));
                    false
                } else if self.max_logs > 0 {
                    let mut evicted = false;
                    while self.low_logs.len() >= self.max_logs {
                        let _ = self.low_logs.pop_front();
                        evicted = true;
                    }
                    self.low_logs.push_back((seq, payload.to_owned()));
                    evicted
                } else {
                    false
                }
            }
        }
    }
}

/// Backing storage selected at [`FilterLogSink`] construction (ordinary heap rings or regional prepared rings).
enum SinkStorage {
    Ordinary(OrdinarySinkStorage),
    Prepared {
        rules: PreparedRuleStore,
        rings: PreparedRingBank,
        scratch: Buffer<'static>,
    },
}

struct SinkState {
    storage: SinkStorage,
    console: Option<Arc<dyn Console>>,
    console_output: bool,
    json_format: bool,
    next_seq: u64,
}

impl SinkState {
    fn filter_allows(&self, target: &str, level: Level) -> bool {
        match &self.storage {
            SinkStorage::Ordinary(o) => o.filter.allows(target, level),
            SinkStorage::Prepared { rules, .. } => rules.allows(target, level),
        }
    }

    fn protected_log_count(&self) -> usize {
        match &self.storage {
            SinkStorage::Ordinary(o) => o.protected_logs.len(),
            SinkStorage::Prepared { rings, .. } => rings.protected_log_count(),
        }
    }

    fn clear_logs(&mut self) {
        match &mut self.storage {
            SinkStorage::Ordinary(o) => {
                o.low_logs.clear();
                o.protected_logs.clear();
            }
            SinkStorage::Prepared { rings, .. } => rings.clear_logs(),
        }
    }

    fn clear_spans(&mut self) {
        match &mut self.storage {
            SinkStorage::Ordinary(o) => o.spans.clear(),
            SinkStorage::Prepared { rings, .. } => rings.clear_spans(),
        }
    }

    const fn alloc_seq(&mut self) -> u64 {
        let seq = self.next_seq;
        self.next_seq = self.next_seq.wrapping_add(1);
        seq
    }

    fn read_recent_logs(&self) -> String {
        match &self.storage {
            SinkStorage::Ordinary(o) => merge_ordered_lines(
                o.low_logs.len(),
                |i| o.low_logs.get(i).map(|(s, text)| (*s, text.as_str())),
                o.protected_logs.len(),
                |i| o.protected_logs.get(i).map(|(s, text)| (*s, text.as_str())),
            ),
            SinkStorage::Prepared { rings, .. } => rings.read_recent_logs(),
        }
    }

    fn read_recent_logs_into(&self, dst: &mut [u8]) -> Result<usize, usize> {
        match &self.storage {
            SinkStorage::Ordinary(o) => merge_ordered_lines_into(
                dst,
                o.low_logs.len(),
                |i| o.low_logs.get(i).map(|(s, text)| (*s, text.as_str())),
                o.protected_logs.len(),
                |i| o.protected_logs.get(i).map(|(s, text)| (*s, text.as_str())),
            ),
            SinkStorage::Prepared { rings, .. } => rings.read_recent_logs_into(dst),
        }
    }

    fn read_recent_spans(&self) -> String {
        match &self.storage {
            SinkStorage::Ordinary(o) => {
                let mut out = String::new();
                for (idx, (_, text)) in o.spans.iter().enumerate() {
                    if idx > 0 {
                        out.push('\n');
                    }
                    out.push_str(text);
                }
                out
            }
            SinkStorage::Prepared { rings, .. } => rings.read_recent_spans(),
        }
    }

    fn read_recent_spans_into(&self, dst: &mut [u8]) -> Result<usize, usize> {
        match &self.storage {
            SinkStorage::Ordinary(o) => merge_ordered_lines_into(
                dst,
                o.spans.len(),
                |i| o.spans.get(i).map(|(s, text)| (*s, text.as_str())),
                0,
                |_| None,
            ),
            SinkStorage::Prepared { rings, .. } => rings.read_recent_spans_into(dst),
        }
    }
}

/// Merge two monotonically-sequenced line streams directly into `dst` separated by `\n`
/// without heap allocation, returning `Ok(written)` or `Err(required_bytes)` if too small.
fn merge_ordered_lines_into<'a>(
    dst: &mut [u8],
    a_len: usize,
    get_a: impl Fn(usize) -> Option<(u64, &'a str)>,
    b_len: usize,
    get_b: impl Fn(usize) -> Option<(u64, &'a str)>,
) -> Result<usize, usize> {
    let mut required = 0_usize;
    let mut overflow = false;
    let mut i = 0_usize;
    let mut j = 0_usize;
    let mut emitted = false;
    while i < a_len || j < b_len {
        let next_line = match (get_a(i), get_b(j)) {
            (Some((sa, la)), Some((sb, lb))) => {
                if sa <= sb {
                    i += 1;
                    la
                } else {
                    j += 1;
                    lb
                }
            }
            (Some((_, la)), None) => {
                i += 1;
                la
            }
            (None, Some((_, lb))) => {
                j += 1;
                lb
            }
            (None, None) => break,
        };
        if emitted {
            if !overflow {
                if let Some(slot) = dst.get_mut(required) {
                    *slot = b'\n';
                } else {
                    overflow = true;
                }
            }
            required = required.saturating_add(1);
        }
        let bytes = next_line.as_bytes();
        let next_end = required.saturating_add(bytes.len());
        if !overflow {
            if let Some(slice) = dst.get_mut(required..next_end) {
                slice.copy_from_slice(bytes);
            } else {
                overflow = true;
            }
        }
        required = next_end;
        emitted = true;
    }
    if overflow {
        Err(required)
    } else {
        Ok(required)
    }
}

/// Merge two monotonically-sequenced line streams into chronological newline-delimited text.
fn merge_ordered_lines<'a>(
    a_len: usize,
    get_a: impl Fn(usize) -> Option<(u64, &'a str)>,
    b_len: usize,
    get_b: impl Fn(usize) -> Option<(u64, &'a str)>,
) -> String {
    let mut out = String::new();
    let mut i = 0_usize;
    let mut j = 0_usize;
    let mut emitted = false;
    while i < a_len || j < b_len {
        let next_line = match (get_a(i), get_b(j)) {
            (Some((sa, la)), Some((sb, lb))) => {
                if sa <= sb {
                    i += 1;
                    la
                } else {
                    j += 1;
                    lb
                }
            }
            (Some((_, la)), None) => {
                i += 1;
                la
            }
            (None, Some((_, lb))) => {
                j += 1;
                lb
            }
            (None, None) => break,
        };
        if emitted {
            out.push('\n');
        }
        out.push_str(next_line);
        emitted = true;
    }
    out
}

/// Thread-safe per-target tracing filter with bounded log and span waterfall rings.
///
/// Retains a protected high-severity (`ERROR`/`WARN`) lane isolated from low-severity
/// (`INFO`/`DEBUG`/`TRACE`) eviction, supports lock-free global max-level fast-path rejection,
/// and formats records as structured text or typed JSON (`effect::JsonWriter` / regional
/// zero-heap JSON buffer writer) with optional caller-injected `effect::Console` mirroring.
pub struct FilterLogSink {
    max_enabled_level: AtomicU8,
    generation: AtomicU64,
    evicted_low_severity_count: AtomicU64,
    state: MetadataLock<SinkState>,
    is_redacted_field: fn(&str) -> bool,
}

impl FilterLogSink {
    /// Construct a bounded log and span sink retaining up to `max_logs` recent low-severity logs,
    /// `max_logs` protected `ERROR`/`WARN` logs, and `max_logs` recent span waterfall lines.
    #[must_use]
    pub fn new(max_logs: usize, is_redacted_field: fn(&str) -> bool) -> Self {
        Self {
            max_enabled_level: AtomicU8::new(LEVEL_OFF),
            generation: AtomicU64::new(0),
            evicted_low_severity_count: AtomicU64::new(0),
            state: MetadataLock::new(SinkState {
                storage: SinkStorage::Ordinary(OrdinarySinkStorage {
                    filter: TargetFilter::default(),
                    low_logs: VecDeque::new(),
                    protected_logs: VecDeque::new(),
                    spans: VecDeque::new(),
                    max_logs,
                    max_protected_logs: max_logs,
                    max_spans: max_logs,
                }),
                console: None,
                console_output: false,
                json_format: false,
                next_seq: 0,
            }),
            is_redacted_field,
        }
    }

    /// Provision a regionally-backed [`FilterLogSink`] strictly inside `region` using `cap`
    /// with zero retained global-heap ring buffers.
    ///
    /// # Errors
    /// Returns [`MemoryError`] if `cap` overflows layout arithmetic or `region` cannot satisfy
    /// [`PreparedFilterLogSinkCapacity::partition_demand`].
    pub fn prepare_in(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        cap: PreparedFilterLogSinkCapacity,
        is_redacted_field: fn(&str) -> bool,
    ) -> Result<Self, MemoryError> {
        let _ = cap.partition_demand()?;
        let rings = PreparedRingBank::prepare(memory, region, cap)?;
        let rules = PreparedRuleStore::prepare(memory, region, cap.max_rules)?;
        let scratch = memory.buffer(region, cap.line_bytes)?;
        Ok(Self {
            max_enabled_level: AtomicU8::new(LEVEL_OFF),
            generation: AtomicU64::new(0),
            evicted_low_severity_count: AtomicU64::new(0),
            state: MetadataLock::new(SinkState {
                storage: SinkStorage::Prepared {
                    rules,
                    rings,
                    scratch,
                },
                console: None,
                console_output: false,
                json_format: false,
                next_seq: 0,
            }),
            is_redacted_field,
        })
    }

    /// Attach a caller-provided [`effect::Console`] used for error-channel mirroring whenever
    /// console output is enabled on this sink.
    #[must_use]
    pub fn with_console(self, console: Arc<dyn Console>) -> Self {
        self.state.with(|s| {
            s.console = Some(console);
        });
        self
    }

    /// Replace or clear the caller-provided [`effect::Console`] used when console output is
    /// enabled (safe to call through `Arc<FilterLogSink>`).
    pub fn set_console(&self, console: Option<Arc<dyn Console>>) {
        let previous = self
            .state
            .with(|s| core::mem::replace(&mut s.console, console));
        drop(previous);
    }

    /// Return whether `key` is redacted by this sink's configured redaction predicate.
    #[must_use]
    pub fn is_redacted(&self, key: &str) -> bool {
        (self.is_redacted_field)(key)
    }

    /// Lock-free check whether `level` could possibly pass the currently active filter.
    #[inline]
    fn fast_level_enabled(&self, level: Level) -> bool {
        level_rank(level) <= self.max_enabled_level.load(Ordering::Relaxed)
    }

    /// Check whether `target` at `level` is currently permitted by the active [`TargetFilter`].
    #[must_use]
    pub fn allows(&self, target: &str, level: Level) -> bool {
        if !self.fast_level_enabled(level) {
            return false;
        }
        self.state.with(|s| s.filter_allows(target, level))
    }

    /// Return the monotonic hot-reload generation counter incremented strictly on validated reloads.
    #[must_use]
    pub fn generation(&self) -> u64 {
        self.generation.load(Ordering::Acquire)
    }

    /// Return the monotonic count of low-severity (`INFO`/`DEBUG`/`TRACE`) log records evicted
    /// due to ring wrap-around. Protected `ERROR`/`WARN` records never increment this counter.
    #[must_use]
    pub fn evicted_low_severity_count(&self) -> u64 {
        self.evicted_low_severity_count.load(Ordering::Relaxed)
    }

    /// Return the number of `ERROR`/`WARN` log records currently retained in the protected lane.
    #[must_use]
    pub fn protected_log_count(&self) -> usize {
        self.state.with(|s| s.protected_log_count())
    }

    /// Atomically apply a pre-validated [`TargetFilter`] and output formatting flags.
    ///
    /// On a prepared sink whose regional rule budget is exceeded by `filter`, the previous rules
    /// remain intact and [`Self::generation`] is unchanged; prefer [`Self::try_apply_filter`] or
    /// [`Self::set_directives_atomic`] when prepared rule-capacity errors must be observed.
    pub fn apply_filter(&self, filter: TargetFilter, console_output: bool, json_format: bool) {
        let _ = self.try_apply_filter(filter, console_output, json_format);
    }

    /// Atomically apply a pre-validated [`TargetFilter`] and output formatting flags, returning
    /// [`TargetFilterError::CapacityExceeded`] without mutating state if prepared rule storage
    /// cannot hold `filter`.
    ///
    /// # Errors
    /// Returns [`TargetFilterError::CapacityExceeded`] when prepared rule slots or target bytes
    /// cannot accommodate `filter`.
    pub fn try_apply_filter(
        &self,
        filter: TargetFilter,
        console_output: bool,
        json_format: bool,
    ) -> Result<(), TargetFilterError> {
        let max_rank = self.state.with(|s| {
            let rank = match &mut s.storage {
                SinkStorage::Ordinary(o) => {
                    let r = filter.max_enabled_rank();
                    o.filter = filter;
                    r
                }
                SinkStorage::Prepared { rules, .. } => rules.replace_from(&filter)?,
            };
            s.console_output = console_output;
            s.json_format = json_format;
            self.max_enabled_level.store(rank, Ordering::Release);
            let _ = self.generation.fetch_add(1, Ordering::AcqRel);
            Ok(rank)
        })?;
        let _ = max_rank;
        Ok(())
    }

    /// Parse `directives` and atomically swap the active filter on success (leaving the prior
    /// filter and [`Self::generation`] completely unchanged on parse or capacity error).
    ///
    /// # Errors
    /// Returns [`TargetFilterError`] without modifying active rules if parsing fails or prepared
    /// rule storage cannot hold all directives.
    pub fn set_directives_atomic(
        &self,
        directives: &str,
        console_output: bool,
        json_format: bool,
    ) -> Result<(), TargetFilterError> {
        // Validate syntax up-front outside the lock.
        let is_prepared = self
            .state
            .with(|s| matches!(s.storage, SinkStorage::Prepared { .. }));
        if is_prepared {
            self.state.with(|s| {
                let rank = match &mut s.storage {
                    SinkStorage::Prepared { rules, .. } => {
                        rules.replace_from_directives(directives)?
                    }
                    SinkStorage::Ordinary(o) => {
                        let parsed = TargetFilter::parse(directives)?;
                        let r = parsed.max_enabled_rank();
                        o.filter = parsed;
                        r
                    }
                };
                s.console_output = console_output;
                s.json_format = json_format;
                self.max_enabled_level.store(rank, Ordering::Release);
                let _ = self.generation.fetch_add(1, Ordering::AcqRel);
                Ok(())
            })
        } else {
            let parsed = TargetFilter::parse(directives)?;
            self.try_apply_filter(parsed, console_output, json_format)
        }
    }

    /// Record a `tracing::Event`, evaluating `effect.target` override (if present) against the
    /// active filter, redacting forbidden fields, and emitting to ring + optional stderr.
    pub fn record_event(&self, event: &Event<'_>) {
        self.record_event_with_context(event, &SinkTraceContext::default());
    }

    /// Record a `tracing::Event` enriched with active span/trace correlation context.
    ///
    /// Executes a lock-free `AtomicU8` global max-level check first (~1 ns, 0 locks, 0 visitor
    /// calls), then gates non-`"effect::log"` targets before visiting fields and runs a
    /// zero-allocation two-stage `TargetPeekVisitor` for `"effect::log"` events.
    pub fn record_event_with_context(&self, event: &Event<'_>, ctx: &SinkTraceContext<'_>) {
        let meta = event.metadata();
        let level = *meta.level();
        if !self.fast_level_enabled(level) {
            return;
        }
        let meta_target = meta.target();
        if meta_target == "effect::log" {
            let mut peek = TargetPeekVisitor::new();
            event.record(&mut peek);
            if !peek.overflowed {
                let effective = peek.as_str().unwrap_or(meta_target);
                if !self.allows(effective, level) {
                    return;
                }
            }
        } else if !self.allows(meta_target, level) {
            return;
        }

        let mut visitor = TypedEventVisitor::new(self.is_redacted_field);
        event.record(&mut visitor);

        let effective_target = visitor.custom_target().unwrap_or(meta_target);
        let trace_id = if ctx.trace_id.is_empty() {
            visitor.custom_trace_id().unwrap_or("")
        } else {
            ctx.trace_id
        };
        let span_id = if ctx.span_id.is_empty() {
            visitor.custom_span_id().unwrap_or("")
        } else {
            ctx.span_id
        };
        let parent_span_id = if ctx.parent_span_id.is_empty() {
            visitor.custom_parent_span_id().unwrap_or("")
        } else {
            ctx.parent_span_id
        };
        let kind = if ctx.kind.is_empty() {
            visitor.custom_kind().unwrap_or("")
        } else {
            ctx.kind
        };
        let event_name = visitor.custom_event().unwrap_or("");
        let message = visitor.message();

        let mut fields_buf = [("", SinkFieldValue::Bool(false)); MAX_EVENT_FIELDS];
        let field_len = visitor.collect_fields(&mut fields_buf);
        let fields = fields_buf.get(..field_len).unwrap_or(&[]);

        let rec = SinkEventRecord {
            level,
            target: effective_target,
            event: event_name,
            message,
            ctx: SinkTraceContext {
                trace_id,
                span_id,
                parent_span_id,
                kind,
                span_name: ctx.span_name,
            },
            fields,
        };
        self.record_structured_event(&rec);
    }

    /// Record a pre-structured typed event into the log ring (routing `ERROR`/`WARN` to the
    /// protected lane) and optional stderr output.
    pub fn record_structured_event(&self, rec: &SinkEventRecord<'_>) {
        if !self.fast_level_enabled(rec.level) {
            return;
        }
        let env = EnvelopeInput {
            level: rec.level,
            target: rec.target,
            trace_id: rec.ctx.trace_id,
            span_id: rec.ctx.span_id,
            parent_span_id: rec.ctx.parent_span_id,
            kind: rec.ctx.kind,
            span_name: rec.ctx.span_name,
            event: rec.event,
            message: rec.message,
            dur_ms: None,
            status: "",
            fields: rec.fields,
        };
        self.emit_envelope(RecordLane::Log(rec.level), &env, rec.level);
    }

    /// Record a span-open lifecycle marker into the recent-span waterfall ring.
    pub fn record_span_open(
        &self,
        level: Level,
        target: &str,
        ctx: &SinkTraceContext<'_>,
        fields: &[(&str, SinkFieldValue<'_>)],
    ) {
        if !self.fast_level_enabled(level) {
            return;
        }
        let env = EnvelopeInput {
            level,
            target,
            trace_id: ctx.trace_id,
            span_id: ctx.span_id,
            parent_span_id: ctx.parent_span_id,
            kind: ctx.kind,
            span_name: ctx.span_name,
            event: "span.open",
            message: "",
            dur_ms: None,
            status: "",
            fields,
        };
        self.emit_envelope(RecordLane::Span, &env, level);
    }

    /// Record late-bound span attributes into the recent-span waterfall ring.
    pub fn record_span_record(
        &self,
        level: Level,
        target: &str,
        span_id: &str,
        fields: &[(&str, SinkFieldValue<'_>)],
    ) {
        if !self.fast_level_enabled(level) {
            return;
        }
        let env = EnvelopeInput {
            level,
            target,
            trace_id: "",
            span_id,
            parent_span_id: "",
            kind: "",
            span_name: "",
            event: "span.record",
            message: "",
            dur_ms: None,
            status: "",
            fields,
        };
        self.emit_envelope(RecordLane::Span, &env, level);
    }

    /// Record a named in-span event into the recent-span waterfall ring.
    pub fn record_span_event(
        &self,
        level: Level,
        target: &str,
        event_name: &str,
        ctx: &SinkTraceContext<'_>,
        fields: &[(&str, SinkFieldValue<'_>)],
    ) {
        if !self.fast_level_enabled(level) {
            return;
        }
        let ev = if event_name.is_empty() {
            "span.event"
        } else {
            event_name
        };
        let env = EnvelopeInput {
            level,
            target,
            trace_id: ctx.trace_id,
            span_id: ctx.span_id,
            parent_span_id: ctx.parent_span_id,
            kind: ctx.kind,
            span_name: ctx.span_name,
            event: ev,
            message: "",
            dur_ms: None,
            status: "",
            fields,
        };
        self.emit_envelope(RecordLane::Span, &env, level);
    }

    /// Record a completed span summary (duration, status, and typed attributes) into the
    /// recent-span waterfall ring.
    pub fn record_span_close(&self, rec: &SinkSpanRecord<'_>) {
        if !self.fast_level_enabled(rec.level) {
            return;
        }
        let env = EnvelopeInput {
            level: rec.level,
            target: rec.target,
            trace_id: rec.trace_id,
            span_id: rec.span_id,
            parent_span_id: rec.parent_span_id,
            kind: rec.kind,
            span_name: rec.name,
            event: "span.close",
            message: "",
            dur_ms: Some(rec.dur_ms),
            status: rec.status,
            fields: rec.fields,
        };
        self.emit_envelope(RecordLane::Span, &env, rec.level);
    }

    /// Core envelope routing, formatting, ring insertion, eviction accounting, and optional
    /// caller-injected console delivery.
    fn emit_envelope(&self, dest: RecordLane, env: &EnvelopeInput<'_>, gate_level: Level) {
        let ts_buf = format_utc_rfc3339_us_now();
        let ts = core::str::from_utf8(&ts_buf).unwrap_or("1970-01-01T00:00:00.000000Z");
        let is_redacted = self.is_redacted_field;
        let mut console_buf = ConsoleCapture::new();

        let (evicted_low, console_target) = self.state.with(|s| {
            if !s.filter_allows(env.target, gate_level) {
                return (false, None);
            }
            let seq = s.alloc_seq();
            let console_target = if s.console_output {
                s.console.as_ref().map(Arc::clone)
            } else {
                None
            };
            let json_format = s.json_format;
            let evicted = match &mut s.storage {
                SinkStorage::Ordinary(o) => {
                    let formatted = if json_format {
                        format_envelope_json_ordinary(ts, env, is_redacted)
                    } else {
                        let mut text = String::new();
                        format_envelope_text(&mut text, ts, env, is_redacted);
                        text
                    };
                    let evicted = o.push(dest, seq, &formatted);
                    if console_target.is_some() {
                        console_buf.capture(&formatted);
                    }
                    evicted
                }
                SinkStorage::Prepared { rings, scratch, .. } => {
                    scratch.clear();
                    if json_format {
                        format_envelope_json_into_buffer(scratch, ts, env, is_redacted);
                    } else {
                        let mut writer = BufferTextWriter { buf: scratch };
                        format_envelope_text(&mut writer, ts, env, is_redacted);
                    }
                    let payload = scratch.as_slice();
                    let evicted = rings.push(dest, seq, payload);
                    if console_target.is_some() {
                        console_buf.capture(core::str::from_utf8(payload).unwrap_or(""));
                    }
                    evicted
                }
            };
            (evicted, console_target)
        });

        if evicted_low {
            let _ = self
                .evicted_low_severity_count
                .fetch_add(1, Ordering::Relaxed);
        }
        if let (Some(console), Some(output)) = (console_target, console_buf.as_str()) {
            let _ = console.write(ConsoleChannel::Error, output);
        }
    }

    /// Return all retained recent log lines (merged chronologically across protected and
    /// low-severity lanes) separated by newlines.
    #[must_use]
    pub fn read_recent_logs(&self) -> String {
        self.state.with(|s| s.read_recent_logs())
    }

    /// Copy all retained recent log lines (merged chronologically across protected and
    /// low-severity lanes, separated by `\n`) directly into `dst` without heap allocation.
    ///
    /// # Errors
    /// Returns `Err(required_bytes)` if `dst` is smaller than the merged UTF-8 payload.
    pub fn read_recent_logs_into(&self, dst: &mut [u8]) -> Result<usize, usize> {
        self.state.with(|s| s.read_recent_logs_into(dst))
    }

    /// Clear all retained recent log lines across both protected and low-severity lanes.
    pub fn clear_logs(&self) {
        self.state.with(SinkState::clear_logs);
    }

    /// Return all retained recent span waterfall lines separated by newlines.
    #[must_use]
    pub fn read_recent_spans(&self) -> String {
        self.state.with(|s| s.read_recent_spans())
    }

    /// Copy all retained recent span waterfall lines (separated by `\n`) directly into `dst`
    /// without heap allocation.
    ///
    /// # Errors
    /// Returns `Err(required_bytes)` if `dst` is smaller than the merged UTF-8 payload.
    pub fn read_recent_spans_into(&self, dst: &mut [u8]) -> Result<usize, usize> {
        self.state.with(|s| s.read_recent_spans_into(dst))
    }

    /// Clear all retained recent span waterfall lines.
    pub fn clear_spans(&self) {
        self.state.with(SinkState::clear_spans);
    }
}

/// Destination ring lane for a formatted envelope.
#[derive(Clone, Copy)]
enum RecordLane {
    Log(Level),
    Span,
}

/// Unified borrowed envelope fields rendered into SRE text or typed JSON wire format.
struct EnvelopeInput<'a> {
    level: Level,
    target: &'a str,
    trace_id: &'a str,
    span_id: &'a str,
    parent_span_id: &'a str,
    kind: &'a str,
    span_name: &'a str,
    event: &'a str,
    message: &'a str,
    dur_ms: Option<f64>,
    status: &'a str,
    fields: &'a [(&'a str, SinkFieldValue<'a>)],
}

/// Out-of-lock strictly bounded stack console capture buffer (zero heap allocations;
/// truncates oversized lines cleanly on a UTF-8 char boundary).
struct ConsoleCapture {
    inline: StackStr<CONSOLE_STACK_BYTES>,
    active: bool,
}

impl ConsoleCapture {
    const fn new() -> Self {
        Self {
            inline: StackStr::new(),
            active: false,
        }
    }

    fn capture(&mut self, text: &str) {
        self.active = true;
        self.inline.push_str_lossy(text);
    }

    fn as_str(&self) -> Option<&str> {
        self.active.then(|| self.inline.as_str())
    }
}

/// Fixed-capacity stack-allocated UTF-8 string builder (zero heap allocations).
struct StackStr<const N: usize> {
    buf: [u8; N],
    len: usize,
    overflowed: bool,
}

impl<const N: usize> StackStr<N> {
    const fn new() -> Self {
        Self {
            buf: [0; N],
            len: 0,
            overflowed: false,
        }
    }

    fn as_str(&self) -> &str {
        core::str::from_utf8(self.buf.get(..self.len).unwrap_or(&[])).unwrap_or("")
    }

    fn slice(&self, start: usize, len: usize) -> &str {
        let end = start.saturating_add(len);
        core::str::from_utf8(self.buf.get(start..end).unwrap_or(&[])).unwrap_or("")
    }

    fn try_push_str(&mut self, s: &str) -> bool {
        let bytes = s.as_bytes();
        let Some(end) = self.len.checked_add(bytes.len()) else {
            self.overflowed = true;
            return false;
        };
        if let Some(dst) = self.buf.get_mut(self.len..end) {
            dst.copy_from_slice(bytes);
            self.len = end;
            true
        } else {
            self.overflowed = true;
            false
        }
    }

    /// Append as many complete UTF-8 characters from `s` as fit in the remaining capacity.
    fn push_str_lossy(&mut self, s: &str) {
        let avail = N.saturating_sub(self.len);
        if avail == 0 {
            if !s.is_empty() {
                self.overflowed = true;
            }
            return;
        }
        let bytes = s.as_bytes();
        if bytes.len() <= avail {
            let _ = self.try_push_str(s);
            return;
        }
        self.overflowed = true;
        let mut end = avail;
        while end > 0 && !s.is_char_boundary(end) {
            end -= 1;
        }
        if let Some(prefix) = s.get(..end) {
            let _ = self.try_push_str(prefix);
        }
    }

    fn push_byte(&mut self, b: u8) -> bool {
        if let Some(slot) = self.buf.get_mut(self.len) {
            *slot = b;
            self.len += 1;
            true
        } else {
            self.overflowed = true;
            false
        }
    }
}

impl<const N: usize> core::fmt::Write for StackStr<N> {
    fn write_str(&mut self, s: &str) -> core::fmt::Result {
        self.push_str_lossy(s);
        Ok(())
    }
}

/// `fmt::Write` adapter truncating cleanly at UTF-8 char boundaries into a regional [`Buffer`].
struct BufferTextWriter<'a> {
    buf: &'a mut Buffer<'static>,
}

impl core::fmt::Write for BufferTextWriter<'_> {
    fn write_str(&mut self, s: &str) -> core::fmt::Result {
        let avail = self.buf.capacity().get().saturating_sub(self.buf.len());
        if avail == 0 {
            return Ok(());
        }
        if s.len() <= avail {
            let _ = self.buf.extend_from_slice(s.as_bytes());
            return Ok(());
        }
        let mut end = avail;
        while end > 0 && !s.is_char_boundary(end) {
            end -= 1;
        }
        if let Some(prefix) = s.get(..end) {
            let _ = self.buf.extend_from_slice(prefix.as_bytes());
        }
        Ok(())
    }
}

/// Zero-allocation first-stage visitor peeking only `effect.target` on `"effect::log"` events.
struct TargetPeekVisitor {
    target: StackStr<TARGET_PEEK_BYTES>,
    overflowed: bool,
}

impl TargetPeekVisitor {
    const fn new() -> Self {
        Self {
            target: StackStr::new(),
            overflowed: false,
        }
    }

    fn as_str(&self) -> Option<&str> {
        let s = self.target.as_str();
        (!s.is_empty()).then_some(s)
    }
}

impl Visit for TargetPeekVisitor {
    fn record_debug(&mut self, field: &Field, value: &dyn core::fmt::Debug) {
        if field.name() == "effect.target" && self.target.len == 0 && !self.overflowed {
            let _ = write!(self.target, "{value:?}");
            if self.target.overflowed {
                self.overflowed = true;
            }
        }
    }

    fn record_str(&mut self, field: &Field, value: &str) {
        if field.name() == "effect.target" && !value.is_empty() {
            self.target = StackStr::new();
            if !self.target.try_push_str(value) {
                self.overflowed = true;
            }
        }
    }
}

/// Arena range identifying a stored string slice inside [`TypedEventVisitor`].
#[derive(Clone, Copy)]
struct ArenaRange {
    start: usize,
    len: usize,
}

/// Field key stored either as a static `tracing::Field` name or an unpacked annotation key slice.
#[derive(Clone, Copy)]
enum VisitorKey {
    Static(&'static str),
    Arena(ArenaRange),
}

/// Typed field value stored inline inside [`TypedEventVisitor`] without heap allocation.
#[derive(Clone, Copy)]
enum VisitorValue {
    Str(ArenaRange),
    I64(i64),
    U64(u64),
    F64(f64),
    Bool(bool),
}

/// Stack-backed full typed event visitor preserving `i64`, `u64`, `f64`, `bool`, `str`, and `debug`
/// values plus unpacking structured `effect.annotations` fields without heap allocation.
struct TypedEventVisitor {
    is_redacted: fn(&str) -> bool,
    arena: StackStr<EVENT_ARENA_BYTES>,
    message: Option<ArenaRange>,
    custom_target: Option<ArenaRange>,
    custom_trace_id: Option<ArenaRange>,
    custom_span_id: Option<ArenaRange>,
    custom_parent_span_id: Option<ArenaRange>,
    custom_kind: Option<ArenaRange>,
    custom_event: Option<ArenaRange>,
    fields: [Option<(VisitorKey, VisitorValue)>; MAX_EVENT_FIELDS],
    field_count: usize,
}

impl TypedEventVisitor {
    const fn new(is_redacted: fn(&str) -> bool) -> Self {
        Self {
            is_redacted,
            arena: StackStr::new(),
            message: None,
            custom_target: None,
            custom_trace_id: None,
            custom_span_id: None,
            custom_parent_span_id: None,
            custom_kind: None,
            custom_event: None,
            fields: [None; MAX_EVENT_FIELDS],
            field_count: 0,
        }
    }

    fn store_str(&mut self, value: &str) -> ArenaRange {
        let start = self.arena.len;
        self.arena.push_str_lossy(value);
        ArenaRange {
            start,
            len: self.arena.len.saturating_sub(start),
        }
    }

    fn store_debug(&mut self, value: &dyn core::fmt::Debug) -> ArenaRange {
        let start = self.arena.len;
        let _ = write!(self.arena, "{value:?}");
        ArenaRange {
            start,
            len: self.arena.len.saturating_sub(start),
        }
    }

    fn store_error(&mut self, value: &(dyn std::error::Error + 'static)) -> ArenaRange {
        let start = self.arena.len;
        let _ = write!(self.arena, "{value}");
        ArenaRange {
            start,
            len: self.arena.len.saturating_sub(start),
        }
    }

    fn push_field(&mut self, key: VisitorKey, value: VisitorValue) {
        if let Some(slot) = self.fields.get_mut(self.field_count) {
            *slot = Some((key, value));
            self.field_count += 1;
        }
    }

    fn range_str(&self, range: Option<ArenaRange>) -> Option<&str> {
        let r = range?;
        let s = self.arena.slice(r.start, r.len);
        (!s.is_empty()).then_some(s)
    }

    fn custom_target(&self) -> Option<&str> {
        self.range_str(self.custom_target)
    }

    fn custom_trace_id(&self) -> Option<&str> {
        self.range_str(self.custom_trace_id)
    }

    fn custom_span_id(&self) -> Option<&str> {
        self.range_str(self.custom_span_id)
    }

    fn custom_parent_span_id(&self) -> Option<&str> {
        self.range_str(self.custom_parent_span_id)
    }

    fn custom_kind(&self) -> Option<&str> {
        self.range_str(self.custom_kind)
    }

    fn custom_event(&self) -> Option<&str> {
        self.range_str(self.custom_event)
    }

    fn message(&self) -> &str {
        self.range_str(self.message).unwrap_or("")
    }

    fn collect_fields<'a>(&'a self, out: &mut [(&'a str, SinkFieldValue<'a>)]) -> usize {
        let mut count = 0_usize;
        for entry in self.fields.iter().take(self.field_count) {
            let Some((key, val)) = *entry else {
                continue;
            };
            let key_str = match key {
                VisitorKey::Static(s) => s,
                VisitorKey::Arena(r) => self.arena.slice(r.start, r.len),
            };
            let typed = match val {
                VisitorValue::Str(r) => SinkFieldValue::Str(self.arena.slice(r.start, r.len)),
                VisitorValue::I64(n) => SinkFieldValue::I64(n),
                VisitorValue::U64(n) => SinkFieldValue::U64(n),
                VisitorValue::F64(f) => SinkFieldValue::F64(f),
                VisitorValue::Bool(b) => SinkFieldValue::Bool(b),
            };
            if let Some(dst) = out.get_mut(count) {
                *dst = (key_str, typed);
                count += 1;
            }
        }
        count
    }

    fn record_special_str(&mut self, name: &str, value: &str) -> bool {
        match name {
            "effect.target" => {
                if !value.is_empty() {
                    self.custom_target = Some(self.store_str(value));
                }
                true
            }
            "effect.trace_id" => {
                if !value.is_empty() {
                    self.custom_trace_id = Some(self.store_str(value));
                }
                true
            }
            "effect.span_id" => {
                if !value.is_empty() {
                    self.custom_span_id = Some(self.store_str(value));
                }
                true
            }
            "effect.parent_span_id" => {
                if !value.is_empty() {
                    self.custom_parent_span_id = Some(self.store_str(value));
                }
                true
            }
            "effect.kind" => {
                if !value.is_empty() {
                    self.custom_kind = Some(self.store_str(value));
                }
                true
            }
            "effect.event" => {
                if !value.is_empty() {
                    self.custom_event = Some(self.store_str(value));
                }
                true
            }
            "message" => {
                self.message = Some(self.store_str(value));
                true
            }
            _ => false,
        }
    }

    /// Unpack structured `k=v` pairs produced by `TracingBackend` `effect.annotations` into
    /// first-class typed fields while honoring `self.is_redacted`.
    fn unpack_structured_annotations(&mut self, encoded: &str) {
        let bytes = encoded.as_bytes();
        let mut pos = 0_usize;
        while pos < bytes.len() {
            while bytes.get(pos).is_some_and(u8::is_ascii_whitespace) {
                pos += 1;
            }
            if pos >= bytes.len() {
                break;
            }
            let key_start = pos;
            while bytes
                .get(pos)
                .is_some_and(|b| *b != b'=' && !b.is_ascii_whitespace())
            {
                pos += 1;
            }
            let key = encoded.get(key_start..pos).unwrap_or("");
            if bytes.get(pos) != Some(&b'=') {
                while bytes.get(pos).is_some_and(|b| !b.is_ascii_whitespace()) {
                    pos += 1;
                }
                continue;
            }
            pos += 1; // skip '='
            let (val_range, quoted) = if bytes.get(pos) == Some(&b'"') {
                pos += 1;
                let range = self.read_quoted_annotation_value(encoded, &mut pos);
                (range, true)
            } else {
                let val_start = pos;
                while bytes.get(pos).is_some_and(|b| !b.is_ascii_whitespace()) {
                    pos += 1;
                }
                let raw_val = encoded.get(val_start..pos).unwrap_or("");
                (self.store_str(raw_val), false)
            };
            if key.is_empty() || (self.is_redacted)(key) {
                continue;
            }
            let typed = if quoted {
                VisitorValue::Str(val_range)
            } else {
                classify_annotation_token(self.arena.slice(val_range.start, val_range.len))
                    .unwrap_or(VisitorValue::Str(val_range))
            };
            let key_range = self.store_str(key);
            self.push_field(VisitorKey::Arena(key_range), typed);
        }
    }

    fn read_quoted_annotation_value(&mut self, encoded: &str, pos: &mut usize) -> ArenaRange {
        let bytes = encoded.as_bytes();
        let start = self.arena.len;
        while let Some(&b) = bytes.get(*pos) {
            *pos += 1;
            if b == b'"' {
                break;
            }
            if b == b'\\' {
                if let Some(&esc) = bytes.get(*pos) {
                    *pos += 1;
                    let decoded = match esc {
                        b'n' => b'\n',
                        b'r' => b'\r',
                        b't' => b'\t',
                        other => other,
                    };
                    let _ = self.arena.push_byte(decoded);
                }
            } else {
                let _ = self.arena.push_byte(b);
            }
        }
        ArenaRange {
            start,
            len: self.arena.len.saturating_sub(start),
        }
    }
}

/// Classify an unquoted `effect.annotations` value token into a typed scalar when unambiguous.
fn classify_annotation_token(token: &str) -> Option<VisitorValue> {
    if token == "true" {
        return Some(VisitorValue::Bool(true));
    }
    if token == "false" {
        return Some(VisitorValue::Bool(false));
    }
    let bytes = token.as_bytes();
    if bytes.is_empty() {
        return None;
    }
    if bytes.first() == Some(&b'-') {
        let rest = bytes.get(1..)?;
        if rest.is_empty() || (rest.len() > 1 && rest.first() == Some(&b'0') && !rest.contains(&b'.'))
        {
            return None;
        }
        if rest.iter().all(u8::is_ascii_digit) {
            return token.parse::<i64>().ok().map(VisitorValue::I64);
        }
        if rest.contains(&b'.') {
            return token
                .parse::<f64>()
                .ok()
                .filter(|f| f.is_finite())
                .map(VisitorValue::F64);
        }
        return None;
    }
    if bytes.iter().all(u8::is_ascii_digit) {
        if bytes.len() > 1 && bytes.first() == Some(&b'0') {
            return None;
        }
        return token.parse::<u64>().ok().map(VisitorValue::U64);
    }
    if bytes.contains(&b'.')
        && bytes
            .iter()
            .all(|b| b.is_ascii_digit() || *b == b'.' || *b == b'e' || *b == b'E' || *b == b'+' || *b == b'-')
    {
        return token
            .parse::<f64>()
            .ok()
            .filter(|f| f.is_finite())
            .map(VisitorValue::F64);
    }
    None
}

impl Visit for TypedEventVisitor {
    fn record_f64(&mut self, field: &Field, value: f64) {
        let name = field.name();
        if !is_reserved_effect_field(name) && !(self.is_redacted)(name) {
            self.push_field(VisitorKey::Static(name), VisitorValue::F64(value));
        }
    }

    fn record_i64(&mut self, field: &Field, value: i64) {
        let name = field.name();
        if !is_reserved_effect_field(name) && !(self.is_redacted)(name) {
            self.push_field(VisitorKey::Static(name), VisitorValue::I64(value));
        }
    }

    fn record_u64(&mut self, field: &Field, value: u64) {
        let name = field.name();
        if !is_reserved_effect_field(name) && !(self.is_redacted)(name) {
            self.push_field(VisitorKey::Static(name), VisitorValue::U64(value));
        }
    }

    fn record_i128(&mut self, field: &Field, value: i128) {
        let name = field.name();
        if is_reserved_effect_field(name) || (self.is_redacted)(name) {
            return;
        }
        if let Ok(narrow) = i64::try_from(value) {
            self.push_field(VisitorKey::Static(name), VisitorValue::I64(narrow));
        } else {
            let r = self.store_debug(&value);
            self.push_field(VisitorKey::Static(name), VisitorValue::Str(r));
        }
    }

    fn record_u128(&mut self, field: &Field, value: u128) {
        let name = field.name();
        if is_reserved_effect_field(name) || (self.is_redacted)(name) {
            return;
        }
        if let Ok(narrow) = u64::try_from(value) {
            self.push_field(VisitorKey::Static(name), VisitorValue::U64(narrow));
        } else {
            let r = self.store_debug(&value);
            self.push_field(VisitorKey::Static(name), VisitorValue::Str(r));
        }
    }

    fn record_bool(&mut self, field: &Field, value: bool) {
        let name = field.name();
        if !is_reserved_effect_field(name) && !(self.is_redacted)(name) {
            self.push_field(VisitorKey::Static(name), VisitorValue::Bool(value));
        }
    }

    fn record_str(&mut self, field: &Field, value: &str) {
        let name = field.name();
        if self.record_special_str(name, value) {
            return;
        }
        if name == "effect.annotations" {
            self.unpack_structured_annotations(value);
            return;
        }
        if !(self.is_redacted)(name) {
            let r = self.store_str(value);
            self.push_field(VisitorKey::Static(name), VisitorValue::Str(r));
        }
    }

    fn record_error(&mut self, field: &Field, value: &(dyn std::error::Error + 'static)) {
        let name = field.name();
        if !is_reserved_effect_field(name) && !(self.is_redacted)(name) {
            let r = self.store_error(value);
            self.push_field(VisitorKey::Static(name), VisitorValue::Str(r));
        }
    }

    fn record_debug(&mut self, field: &Field, value: &dyn core::fmt::Debug) {
        let name = field.name();
        match name {
            "message" => {
                self.message = Some(self.store_debug(value));
            }
            "effect.target" => {
                let r = self.store_debug(value);
                if r.len > 0 {
                    self.custom_target = Some(r);
                }
            }
            "effect.trace_id" => {
                let r = self.store_debug(value);
                if r.len > 0 {
                    self.custom_trace_id = Some(r);
                }
            }
            "effect.span_id" => {
                let r = self.store_debug(value);
                if r.len > 0 {
                    self.custom_span_id = Some(r);
                }
            }
            "effect.parent_span_id" => {
                let r = self.store_debug(value);
                if r.len > 0 {
                    self.custom_parent_span_id = Some(r);
                }
            }
            "effect.kind" => {
                let r = self.store_debug(value);
                if r.len > 0 {
                    self.custom_kind = Some(r);
                }
            }
            "effect.event" => {
                let r = self.store_debug(value);
                if r.len > 0 {
                    self.custom_event = Some(r);
                }
            }
            "effect.annotations" => {
                let mut scratch = StackStr::<ANNOTATIONS_SCRATCH_BYTES>::new();
                let _ = write!(scratch, "{value:?}");
                self.unpack_structured_annotations(scratch.as_str());
            }
            other if !(self.is_redacted)(other) => {
                let r = self.store_debug(value);
                self.push_field(VisitorKey::Static(other), VisitorValue::Str(r));
            }
            _ => {}
        }
    }
}

/// Return whether `name` is an internal projection field consumed into envelope metadata.
fn is_reserved_effect_field(name: &str) -> bool {
    matches!(
        name,
        "message"
            | "effect.target"
            | "effect.trace_id"
            | "effect.span_id"
            | "effect.parent_span_id"
            | "effect.kind"
            | "effect.event"
            | "effect.annotations"
    )
}

/// Format the current wall-clock UTC time into a stack-allocated 27-byte RFC 3339 microsecond
/// timestamp (`YYYY-MM-DDTHH:MM:SS.uuuuuuZ`) using Howard Hinnant's civil-from-days algorithm.
fn format_utc_rfc3339_us_now() -> [u8; 27] {
    let dur = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    format_utc_rfc3339_us(dur.as_secs(), dur.subsec_micros())
}

/// Pure deterministic Howard Hinnant civil-from-days formatter producing `YYYY-MM-DDTHH:MM:SS.uuuuuuZ`.
const fn format_utc_rfc3339_us(unix_secs: u64, subsec_micros: u32) -> [u8; 27] {
    let days = unix_secs / 86_400;
    let rem = unix_secs % 86_400;
    let hour = rem / 3_600;
    let minute = (rem % 3_600) / 60;
    let second = rem % 60;

    let z = days.saturating_add(719_468);
    let era = z / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if month <= 2 { y + 1 } else { y };
    let yr = if year > 9_999 { 9_999 } else { year };
    let us = subsec_micros as u64;

    [
        ascii_digit(yr / 1_000),
        ascii_digit((yr / 100) % 10),
        ascii_digit((yr / 10) % 10),
        ascii_digit(yr % 10),
        b'-',
        ascii_digit((month / 10) % 10),
        ascii_digit(month % 10),
        b'-',
        ascii_digit((day / 10) % 10),
        ascii_digit(day % 10),
        b'T',
        ascii_digit((hour / 10) % 10),
        ascii_digit(hour % 10),
        b':',
        ascii_digit((minute / 10) % 10),
        ascii_digit(minute % 10),
        b':',
        ascii_digit((second / 10) % 10),
        ascii_digit(second % 10),
        b'.',
        ascii_digit((us / 100_000) % 10),
        ascii_digit((us / 10_000) % 10),
        ascii_digit((us / 1_000) % 10),
        ascii_digit((us / 100) % 10),
        ascii_digit((us / 10) % 10),
        ascii_digit(us % 10),
        b'Z',
    ]
}

const fn ascii_digit(n: u64) -> u8 {
    match n % 10 {
        0 => b'0',
        1 => b'1',
        2 => b'2',
        3 => b'3',
        4 => b'4',
        5 => b'5',
        6 => b'6',
        7 => b'7',
        8 => b'8',
        _ => b'9',
    }
}

/// Write a sanitized single-line text token (replacing tab/CR/LF with spaces) or `"-"` when empty.
fn write_text_col(out: &mut impl core::fmt::Write, value: &str) {
    if value.is_empty() {
        let _ = out.write_char('-');
        return;
    }
    write_sanitized_text(out, value);
}

fn write_sanitized_text(out: &mut impl core::fmt::Write, value: &str) {
    for ch in value.chars() {
        let clean = match ch {
            '\t' | '\r' | '\n' => ' ',
            other => other,
        };
        let _ = out.write_char(clean);
    }
}

/// Format an SRE envelope in structured TSV text wire format:
/// `<ts_rfc3339_us>\t<LEVEL>\t<target>\t<trace_id|->\t<span_id|->\t<parent_span_id|->\t<kind|->\t<event_or_span>\t<k=v ...>`
fn format_envelope_text(
    out: &mut impl core::fmt::Write,
    ts: &str,
    env: &EnvelopeInput<'_>,
    is_redacted: fn(&str) -> bool,
) {
    let _ = out.write_str(ts);
    let _ = out.write_char('\t');
    let _ = out.write_str(env.level.as_str());
    let _ = out.write_char('\t');
    write_text_col(out, env.target);
    let _ = out.write_char('\t');
    write_text_col(out, env.trace_id);
    let _ = out.write_char('\t');
    write_text_col(out, env.span_id);
    let _ = out.write_char('\t');
    write_text_col(out, env.parent_span_id);
    let _ = out.write_char('\t');
    write_text_col(out, env.kind);
    let _ = out.write_char('\t');
    let event_or_span = if env.event.is_empty() {
        env.span_name
    } else {
        env.event
    };
    write_text_col(out, event_or_span);
    let _ = out.write_char('\t');

    let mut first = true;
    if !env.span_name.is_empty() && !env.event.is_empty() && env.span_name != env.event {
        push_kv_sep(out, &mut first);
        let _ = out.write_str("span=");
        write_sanitized_text(out, env.span_name);
    }
    if let Some(dur_ms) = env.dur_ms {
        push_kv_sep(out, &mut first);
        let _ = write!(out, "dur_ms={dur_ms}");
    }
    if !env.status.is_empty() {
        push_kv_sep(out, &mut first);
        let _ = out.write_str("status=");
        write_sanitized_text(out, env.status);
    }
    if !env.message.is_empty() {
        push_kv_sep(out, &mut first);
        let _ = out.write_str("msg=");
        write_sanitized_text(out, env.message);
    }
    for &(key, val) in env.fields {
        if key.is_empty() || is_redacted(key) {
            continue;
        }
        push_kv_sep(out, &mut first);
        write_sanitized_text(out, key);
        let _ = out.write_char('=');
        match val {
            SinkFieldValue::Str(s) => write_sanitized_text(out, s),
            SinkFieldValue::I64(n) => {
                let _ = write!(out, "{n}");
            }
            SinkFieldValue::U64(n) => {
                let _ = write!(out, "{n}");
            }
            SinkFieldValue::F64(f) => {
                let _ = write!(out, "{f}");
            }
            SinkFieldValue::Bool(b) => {
                let _ = out.write_str(if b { "true" } else { "false" });
            }
        }
    }
}

fn push_kv_sep(out: &mut impl core::fmt::Write, first: &mut bool) {
    if *first {
        *first = false;
    } else {
        let _ = out.write_char(' ');
    }
}

/// Common typed JSON object output target implemented for both `effect::JsonWriter`
/// (ordinary mode) and zero-heap regional [`BufferJsonWriter`] (prepared mode).
trait EnvelopeJsonTarget {
    type Error;
    fn begin_object(&mut self) -> Result<(), Self::Error>;
    fn end_object(&mut self) -> Result<(), Self::Error>;
    fn property(&mut self, key: &str) -> Result<(), Self::Error>;
    fn string(&mut self, value: &str) -> Result<(), Self::Error>;
    fn i64(&mut self, value: i64) -> Result<(), Self::Error>;
    fn u64(&mut self, value: u64) -> Result<(), Self::Error>;
    fn f64(&mut self, value: f64) -> Result<(), Self::Error>;
    fn boolean(&mut self, value: bool) -> Result<(), Self::Error>;
}

impl EnvelopeJsonTarget for JsonWriter {
    type Error = SchemaIssue;

    fn begin_object(&mut self) -> Result<(), Self::Error> {
        Self::begin_object(self)
    }
    fn end_object(&mut self) -> Result<(), Self::Error> {
        Self::end_object(self)
    }
    fn property(&mut self, key: &str) -> Result<(), Self::Error> {
        Self::property(self, key)
    }
    fn string(&mut self, value: &str) -> Result<(), Self::Error> {
        Self::string(self, value)
    }
    fn i64(&mut self, value: i64) -> Result<(), Self::Error> {
        Self::i64(self, value)
    }
    fn u64(&mut self, value: u64) -> Result<(), Self::Error> {
        Self::u64(self, value)
    }
    fn f64(&mut self, value: f64) -> Result<(), Self::Error> {
        if !value.is_finite() {
            return self.null();
        }
        let codec = JSON_F64_CODEC.get_or_init(json_f64);
        codec.write_into(&value, self)
    }
    fn boolean(&mut self, value: bool) -> Result<(), Self::Error> {
        Self::boolean(self, value)
    }
}

/// Capacity exhaustion marker for zero-heap regional JSON encoding into `Buffer<'static>`.
struct BufferFull;

/// Strict capacity-checked `fmt::Write` adapter over a regional [`Buffer`].
struct CheckedBufferFmt<'a> {
    buf: &'a mut Buffer<'static>,
}

impl core::fmt::Write for CheckedBufferFmt<'_> {
    fn write_str(&mut self, s: &str) -> core::fmt::Result {
        self.buf
            .extend_from_slice(s.as_bytes())
            .map_err(|_| core::fmt::Error)
    }
}

/// Zero-heap RFC 8259 typed JSON object writer streaming directly into a regional [`Buffer`].
struct BufferJsonWriter<'a> {
    buf: &'a mut Buffer<'static>,
    first_field: bool,
}

impl<'a> BufferJsonWriter<'a> {
    const fn new(buf: &'a mut Buffer<'static>) -> Self {
        Self {
            buf,
            first_field: true,
        }
    }

    fn push_bytes(&mut self, bytes: &[u8]) -> Result<(), BufferFull> {
        self.buf.extend_from_slice(bytes).map_err(|_| BufferFull)
    }

    fn quoted(&mut self, value: &str) -> Result<(), BufferFull> {
        self.push_bytes(b"\"")?;
        for ch in value.chars() {
            match ch {
                '"' => self.push_bytes(b"\\\"")?,
                '\\' => self.push_bytes(b"\\\\")?,
                '\n' => self.push_bytes(b"\\n")?,
                '\r' => self.push_bytes(b"\\r")?,
                '\t' => self.push_bytes(b"\\t")?,
                c if c <= '\u{001f}' => {
                    let mut escaped = *b"\\u0000";
                    let code = u32::from(c);
                    let hex = b"0123456789abcdef";
                    if let (Some([hi, lo]), Some(&h), Some(&l)) = (
                        escaped.get_mut(4..),
                        hex.get(usize::try_from(code >> 4).unwrap_or_default()),
                        hex.get(usize::try_from(code & 0x0f).unwrap_or_default()),
                    ) {
                        *hi = h;
                        *lo = l;
                    }
                    self.push_bytes(&escaped)?;
                }
                c => {
                    let mut utf8 = [0_u8; 4];
                    self.push_bytes(c.encode_utf8(&mut utf8).as_bytes())?;
                }
            }
        }
        self.push_bytes(b"\"")
    }
}

impl EnvelopeJsonTarget for BufferJsonWriter<'_> {
    type Error = BufferFull;

    fn begin_object(&mut self) -> Result<(), Self::Error> {
        self.first_field = true;
        self.push_bytes(b"{")
    }
    fn end_object(&mut self) -> Result<(), Self::Error> {
        self.push_bytes(b"}")
    }
    fn property(&mut self, key: &str) -> Result<(), Self::Error> {
        if self.first_field {
            self.first_field = false;
        } else {
            self.push_bytes(b",")?;
        }
        self.quoted(key)?;
        self.push_bytes(b":")
    }
    fn string(&mut self, value: &str) -> Result<(), Self::Error> {
        self.quoted(value)
    }
    fn i64(&mut self, value: i64) -> Result<(), Self::Error> {
        let mut fmt = CheckedBufferFmt { buf: self.buf };
        write!(&mut fmt, "{value}").map_err(|_| BufferFull)
    }
    fn u64(&mut self, value: u64) -> Result<(), Self::Error> {
        let mut fmt = CheckedBufferFmt { buf: self.buf };
        write!(&mut fmt, "{value}").map_err(|_| BufferFull)
    }
    fn f64(&mut self, value: f64) -> Result<(), Self::Error> {
        if !value.is_finite() {
            return self.push_bytes(b"null");
        }
        let mut fmt = CheckedBufferFmt { buf: self.buf };
        write!(&mut fmt, "{value}").map_err(|_| BufferFull)
    }
    fn boolean(&mut self, value: bool) -> Result<(), Self::Error> {
        self.push_bytes(if value { b"true" } else { b"false" })
    }
}

fn jw_str<W: EnvelopeJsonTarget>(w: &mut W, key: &str, val: &str) -> Result<(), W::Error> {
    w.property(key)?;
    w.string(val)
}

/// Fixed-capacity duplicate-key tracker preventing JSON duplicate keys when user fields repeat
/// an already-emitted envelope key or duplicate another field name.
struct SeenJsonKeys<'a> {
    keys: [&'a str; MAX_JSON_SEEN_KEYS],
    len: usize,
}

impl<'a> SeenJsonKeys<'a> {
    const fn new() -> Self {
        Self {
            keys: [""; MAX_JSON_SEEN_KEYS],
            len: 0,
        }
    }

    fn contains(&self, key: &str) -> bool {
        self.keys.iter().take(self.len).any(|&k| k == key)
    }

    fn insert(&mut self, key: &'a str) -> bool {
        if self.contains(key) {
            return false;
        }
        if let Some(slot) = self.keys.get_mut(self.len) {
            *slot = key;
            self.len += 1;
            true
        } else {
            false
        }
    }
}

fn write_envelope_json_doc<W: EnvelopeJsonTarget>(
    w: &mut W,
    ts: &str,
    env: &EnvelopeInput<'_>,
    is_redacted: fn(&str) -> bool,
) -> Result<(), W::Error> {
    let mut seen = SeenJsonKeys::new();
    w.begin_object()?;
    seen.insert("ts");
    jw_str(w, "ts", ts)?;
    seen.insert("level");
    jw_str(w, "level", env.level.as_str())?;
    seen.insert("target");
    jw_str(w, "target", env.target)?;

    if !env.trace_id.is_empty() {
        seen.insert("trace_id");
        jw_str(w, "trace_id", env.trace_id)?;
    }
    if !env.span_id.is_empty() {
        seen.insert("span_id");
        jw_str(w, "span_id", env.span_id)?;
    }
    if !env.parent_span_id.is_empty() {
        seen.insert("parent_span_id");
        jw_str(w, "parent_span_id", env.parent_span_id)?;
    }
    if !env.kind.is_empty() {
        seen.insert("kind");
        jw_str(w, "kind", env.kind)?;
    }
    if !env.span_name.is_empty() {
        seen.insert("span");
        jw_str(w, "span", env.span_name)?;
    }
    if !env.event.is_empty() {
        seen.insert("event");
        jw_str(w, "event", env.event)?;
    }
    if let Some(dur_ms) = env.dur_ms {
        seen.insert("dur_ms");
        w.property("dur_ms")?;
        w.f64(dur_ms)?;
    }
    if !env.status.is_empty() {
        seen.insert("status");
        jw_str(w, "status", env.status)?;
    }
    if !env.message.is_empty() {
        seen.insert("message");
        jw_str(w, "message", env.message)?;
    }

    for &(key, val) in env.fields {
        if key.is_empty() || is_redacted(key) || !seen.insert(key) {
            continue;
        }
        w.property(key)?;
        match val {
            SinkFieldValue::Str(s) => w.string(s)?,
            SinkFieldValue::I64(n) => w.i64(n)?,
            SinkFieldValue::U64(n) => w.u64(n)?,
            SinkFieldValue::F64(f) => w.f64(f)?,
            SinkFieldValue::Bool(b) => w.boolean(b)?,
        }
    }
    w.end_object()
}

fn estimate_json_bytes(env: &EnvelopeInput<'_>) -> usize {
    let mut cap = 384_usize
        .saturating_add(env.target.len().saturating_mul(2))
        .saturating_add(env.trace_id.len())
        .saturating_add(env.span_id.len())
        .saturating_add(env.parent_span_id.len())
        .saturating_add(env.kind.len())
        .saturating_add(env.span_name.len().saturating_mul(2))
        .saturating_add(env.event.len().saturating_mul(2))
        .saturating_add(env.status.len())
        .saturating_add(env.message.len().saturating_mul(2));
    for &(key, val) in env.fields {
        cap = cap.saturating_add(key.len().saturating_mul(2).saturating_add(16));
        if let SinkFieldValue::Str(s) = val {
            cap = cap.saturating_add(s.len().saturating_mul(2));
        } else {
            cap = cap.saturating_add(32);
        }
    }
    cap
}

/// Format an SRE envelope directly into a regional scratch [`Buffer`] with zero heap allocation.
fn format_envelope_json_into_buffer(
    scratch: &mut Buffer<'static>,
    ts: &str,
    env: &EnvelopeInput<'_>,
    is_redacted: fn(&str) -> bool,
) {
    scratch.clear();
    let cap = scratch.capacity().get();
    if cap == 0 {
        return;
    }
    if write_envelope_json_doc(&mut BufferJsonWriter::new(scratch), ts, env, is_redacted).is_ok() {
        return;
    }

    // Compact JSON retry directly into regional scratch if full fields exceeded `line_bytes`.
    scratch.clear();
    if cap >= 64 {
        let compact = EnvelopeInput {
            level: env.level,
            target: env.target,
            trace_id: env.trace_id,
            span_id: env.span_id,
            parent_span_id: env.parent_span_id,
            kind: env.kind,
            span_name: env.span_name,
            event: env.event,
            message: "",
            dur_ms: env.dur_ms,
            status: env.status,
            fields: &[("truncated", SinkFieldValue::Bool(true))],
        };
        if write_envelope_json_doc(
            &mut BufferJsonWriter::new(scratch),
            ts,
            &compact,
            is_redacted,
        )
        .is_ok()
        {
            return;
        }
    }

    // Final bounded text fallback directly into regional scratch (zero heap allocation).
    scratch.clear();
    let mut text_writer = BufferTextWriter { buf: scratch };
    format_envelope_text(&mut text_writer, ts, env, is_redacted);
}

/// Format an SRE envelope for ordinary heap-backed sinks via `effect::JsonWriter`.
fn format_envelope_json_ordinary(
    ts: &str,
    env: &EnvelopeInput<'_>,
    is_redacted: fn(&str) -> bool,
) -> String {
    let estimated = estimate_json_bytes(env);
    let Some(bytes) = NonZeroUsize::new(estimated) else {
        return String::new();
    };
    let policy = JsonWriterPolicy {
        bytes,
        depth: NonZeroUsize::MIN.saturating_add(3),
    };
    let mut w = JsonWriter::new(policy);
    if write_envelope_json_doc(&mut w, ts, env, is_redacted).is_ok()
        && let Ok(raw) = w.finish()
        && let Ok(s) = String::from_utf8(raw)
    {
        return s;
    }
    let mut fallback = String::new();
    format_envelope_text(&mut fallback, ts, env, is_redacted);
    fallback
}
