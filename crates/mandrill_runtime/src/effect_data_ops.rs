//! Core `crates/effect` data, calendar, configuration, metrics, schema, encoding,
//! and primary-key services standing strictly on `crates/effect` regional memory.

use crate::abi::MandrillStatus;
use crate::event_ring::StackFmt;
use crate::ffi::{BridgeResult, RegionalHandleTable, map_defect_status, map_memory_status};
use crate::memory::{BASE_ALIGNMENT, exact_payload_demand, prepare_subregion_with_alloc};
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner, status_name};
use effect::encoding::{
    BinaryError, BinaryIdentity, BinaryLimits, BlankLinePolicy, FRAME_HEADER_LENGTH, FinalLinePolicy,
    FrameDecoder, FrameError, FramePolicy, NdjsonDecoder, NdjsonError, NdjsonPolicy, NewlinePolicy,
    PreparedFrameError, SchemaBinary, encode_frame_into,
};
use effect::memory::{
    Bytes, Memory, MemoryError, MemoryPolicy, PreparedMemory, RegionAllocator, RegionId,
};
use effect::{
    CalendarOccurrence, CalendarTimeError, CalendarTransitionPolicy, CalendarZone, CheckedPattern,
    CivilDateTime, ConfigError, ConfigPath, Cron, CronEvalError, CronSearchBudget, DayMatch,
    Decimal, DuplicateFields, Effect, Exit, FixedOffsetZone, GapPolicy, GaugeValue,
    JsonExactNumber, JsonValue, JsonWriter, JsonWriterPolicy, KeyDomain, KeyError, KeyNamespace,
    KeySegmentRef, LocalResolution, LogLevel, MetricAggregate, MetricDescriptor, MetricDomain,
    MetricError, MetricKind, MetricLabels, MetricName, MetricSample, MetricValue,
    MissedOccurrencePolicy, OccurrencePhase, OverlapPolicy, ParseLimits, ParsePolicy,
    PatternPolicy, PreparedConfig, PreparedIssueMemory, PreparedIssueMemoryCapacity,
    PreparedJsonArrayCapacity, PreparedJsonKind, PreparedJsonParserCapacity,
    PreparedJsonParserPool, PreparedJsonValidationCapacity, PreparedJsonValidationPool,
    PreparedJsonValue, PreparedJsonWriterCapacity, PreparedJsonWriterPool, PreparedKeyError,
    PreparedKeyPool, PreparedMemoryConfigCapacity, PreparedMemoryConfigSource,
    PreparedMetricCapacity, PreparedMetricError, PreparedMetricRecorder,
    PreparedParseContextCapacity, PreparedParseContextPool, PrimitiveShape, RepresentationError,
    RepresentationLimits, SchemaAst, SchemaErrorMode, SchemaIssue, SchemaIssueKind, SchemaPolicy,
    SchemaProperty, SchemaShape, SharedPreparedJsonValue, StableKey, StringLengthUnit,
    StringPattern, UnknownFields, UtcMillis, codec, export_json_schema, memory_write,
};
use effect_tracing::SinkFieldValue;
use effect_server::partition_demand::{PartitionDemand, frame_pool_demand};
use std::alloc::Layout;
use std::cmp::Ordering;
use std::collections::BTreeMap;
use std::num::{NonZeroU64, NonZeroUsize};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering as AtomicOrdering};
use std::time::Duration;

const REGION_EFFECT_CONFIG: RegionId = RegionId::named("mandrill.effect.config");
const REGION_EFFECT_METRICS: RegionId = RegionId::named("mandrill.effect.metrics");
const REGION_EFFECT_JSON_PARSE: RegionId = RegionId::named("mandrill.effect.json_parse");
const REGION_EFFECT_FRAME: RegionId = RegionId::named("mandrill.effect.frame");
const REGION_EFFECT_KEYS: RegionId = RegionId::named("mandrill.effect.keys");

const CONFIG_DOC_MAX_BYTES: usize = 8192;
const CONFIG_DOC_NODES: usize = 256;
const CONFIG_DOC_DEPTH: usize = 32;
const CONFIG_DOC_NAMES: usize = 64;
const CONFIG_DOC_NAME_BYTES: usize = 4096;

// ===========================================================================
// Exact Regional Memory Demand Helpers (Zero Magic Cushions)
// ===========================================================================

/// Delegate directly to single-source `crate::memory::exact_payload_demand`.
pub fn demand_from_storage_bytes(
    payload: Bytes,
    allocations: usize,
    alignment: usize,
) -> Result<PartitionDemand, MemoryError> {
    exact_payload_demand(payload, allocations, alignment)
}

/// Prepare a single-partition regional `PreparedMemory<'static>` carved strictly inside `alloc`.
pub fn prepare_single_partition_memory(
    alloc: RegionAllocator<'static>,
    region: RegionId,
    demand: PartitionDemand,
    policy: MemoryPolicy,
) -> BridgeResult<PreparedMemory<'static>> {
    prepare_subregion_with_alloc(alloc, region, demand, policy, "regional PreparedMemory plan refused")
}

/// Exact `PartitionDemand` for a `PreparedJsonWriterPool` plus its sink frame pool.
pub fn json_writer_pool_demand(
    cap: PreparedJsonWriterCapacity,
    frame_count: usize,
    frame_layout: Layout,
) -> Result<PartitionDemand, MemoryError> {
    let raw = cap.storage_bytes()?;
    let allocs = 3usize
        .checked_add(cap.writers.checked_mul(5).ok_or(MemoryError::ArithmeticOverflow)?)
        .and_then(|n| n.checked_add(cap.boundaries))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let pool = demand_from_storage_bytes(raw, allocs, BASE_ALIGNMENT)?;
    let frames = frame_pool_demand(frame_count, frame_layout)?;
    pool.checked_add(frames)
}

/// Exact `PartitionDemand` for a `PreparedJsonParserPool` (excluding its writer pool).
pub fn json_parser_pool_demand(
    cap: PreparedJsonParserCapacity,
) -> Result<PartitionDemand, MemoryError> {
    let raw = cap.storage_bytes()?;
    let allocs = 1usize
        .checked_add(
            cap.documents
                .checked_mul(3)
                .ok_or(MemoryError::ArithmeticOverflow)?,
        )
        .ok_or(MemoryError::ArithmeticOverflow)?;
    demand_from_storage_bytes(raw, allocs, BASE_ALIGNMENT)
}

fn issue_memory_demand(cap: PreparedIssueMemoryCapacity) -> Result<PartitionDemand, MemoryError> {
    let demand = cap.demand()?;
    let allocs = 5usize
        .checked_add(cap.paths.arrays)
        .and_then(|n| n.checked_add(cap.children.arrays))
        .and_then(|n| n.checked_add(cap.text.arrays))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let pf = frame_pool_demand(demand.paths.frames, demand.paths.frame_layout)?;
    let cf = frame_pool_demand(demand.children.frames, demand.children.frame_layout)?;
    let tf = frame_pool_demand(demand.text.frames, demand.text.frame_layout)?;
    demand_from_storage_bytes(demand.region_bytes, allocs, BASE_ALIGNMENT)?
        .checked_add(pf)?
        .checked_add(cf)?
        .checked_add(tf)
}

fn prepare_issue_memory(
    mem: &PreparedMemory<'static>,
    region: RegionId,
    cap: PreparedIssueMemoryCapacity,
) -> Result<Arc<PreparedIssueMemory>, MemoryError> {
    let demand = cap.demand()?;
    let pf = mem.frames(region, demand.paths.frames, demand.paths.frame_layout)?;
    let cf = mem.frames(region, demand.children.frames, demand.children.frame_layout)?;
    let tf = mem.frames(region, demand.text.frames, demand.text.frame_layout)?;
    Ok(Arc::new(PreparedIssueMemory::prepare(
        mem, region, cap, pf, cf, tf,
    )?))
}

/// Map a typed `effect::SchemaIssue` into its canonical status and diagnostic text.
#[must_use]
pub const fn map_schema_issue(issue: &SchemaIssue) -> (MandrillStatus, &'static str) {
    match issue.kind() {
        SchemaIssueKind::Memory(mem) => (map_memory_status(*mem), "SchemaIssue: Memory"),
        SchemaIssueKind::LimitExceeded { .. }
        | SchemaIssueKind::ResourceDemand { .. }
        | SchemaIssueKind::PatternBudget => {
            (MandrillStatus::MemoryUnderbudget, "SchemaIssue: LimitExceeded")
        }
        SchemaIssueKind::JsonSyntax { .. } | SchemaIssueKind::PreparedJsonSyntax { .. } => {
            (MandrillStatus::ProtocolError, "SchemaIssue: JsonSyntax")
        }
        SchemaIssueKind::JsonEncoding { .. } | SchemaIssueKind::PreparedJsonEncoding { .. } => {
            (MandrillStatus::ProtocolError, "SchemaIssue: JsonEncoding")
        }
        SchemaIssueKind::DuplicateField(_) | SchemaIssueKind::PreparedDuplicateField(_) => {
            (MandrillStatus::ProtocolError, "SchemaIssue: DuplicateField")
        }
        SchemaIssueKind::UnknownField(_) | SchemaIssueKind::PreparedUnknownField(_) => {
            (MandrillStatus::ProtocolError, "SchemaIssue: UnknownField")
        }
        SchemaIssueKind::MissingField(_) | SchemaIssueKind::StaticMissingField(_) => {
            (MandrillStatus::ProtocolError, "SchemaIssue: MissingField")
        }
        SchemaIssueKind::TypeMismatch { .. } => {
            (MandrillStatus::ProtocolError, "SchemaIssue: TypeMismatch")
        }
        SchemaIssueKind::OutOfRange | SchemaIssueKind::NonFinite => {
            (MandrillStatus::InvalidArg, "SchemaIssue: OutOfRange")
        }
        SchemaIssueKind::InvalidDefinition => {
            (MandrillStatus::InvalidArg, "SchemaIssue: InvalidDefinition")
        }
        SchemaIssueKind::PatternMismatch
        | SchemaIssueKind::Constraint { .. }
        | SchemaIssueKind::LiteralMismatch
        | SchemaIssueKind::InvalidTag
        | SchemaIssueKind::VersionMismatch { .. }
        | SchemaIssueKind::LengthMismatch { .. }
        | SchemaIssueKind::InvalidValue { .. }
        | SchemaIssueKind::UnsupportedRepresentation { .. }
        | SchemaIssueKind::Multiple
        | SchemaIssueKind::InputConsumed
        | SchemaIssueKind::MissingValidator
        | SchemaIssueKind::MissingWriter
        | SchemaIssueKind::NoAlternative
        | SchemaIssueKind::AmbiguousAlternatives { .. }
        | SchemaIssueKind::MergeConflict => {
            (MandrillStatus::ProtocolError, "SchemaIssue: ValidationFailed")
        }
    }
}

/// Serialize a `JsonValue` strictly through `effect::JsonWriter::tree`.
pub fn write_json_value_bytes(
    val: &JsonValue,
    max_bytes: usize,
    max_depth: usize,
) -> BridgeResult<Vec<u8>> {
    let bytes = NonZeroUsize::new(max_bytes)
        .ok_or((MandrillStatus::InvalidConfig, "json writer max_bytes must be > 0"))?;
    let depth = NonZeroUsize::new(max_depth)
        .ok_or((MandrillStatus::InvalidConfig, "json writer max_depth must be > 0"))?;
    let mut writer = JsonWriter::new(JsonWriterPolicy { bytes, depth });
    writer.tree(val).map_err(|e| map_schema_issue(&e))?;
    writer.finish().map_err(|e| map_schema_issue(&e))
}

// ===========================================================================
// 1. Full `effect::Cron` (`occurrences_between`, `due`, synthetic DST zone)
// ===========================================================================

/// Validated parameters for `effect::Cron` occurrence evaluation.
pub struct CronEvalRequest<'a> {
    pub expr: &'a str,
    pub day_match: u32,
    pub offset_secs: i32,
    pub gap_policy: u32,
    pub overlap_policy: u32,
    pub max_days: usize,
    pub max_candidates: usize,
    pub after_ms: i64,
    pub through_ms: i64,
}

/// Validated parameters for synthetic single-transition DST `CalendarZone` evaluation.
pub struct DstWindowRequest<'a> {
    pub expr: &'a str,
    pub day_match: u32,
    pub before_offset_secs: i32,
    pub after_offset_secs: i32,
    pub transition_utc_ms: i64,
    pub gap_policy: u32,
    pub overlap_policy: u32,
    pub max_days: usize,
    pub max_candidates: usize,
    pub after_ms: i64,
    pub through_ms: i64,
}

const fn parse_day_match(raw: u32) -> BridgeResult<DayMatch> {
    match raw {
        0 => Ok(DayMatch::Either),
        1 => Ok(DayMatch::Both),
        _ => Err((MandrillStatus::InvalidArg, "invalid cron day_match discriminant")),
    }
}

const fn parse_transitions(gap_raw: u32, overlap_raw: u32) -> BridgeResult<CalendarTransitionPolicy> {
    let gap = match gap_raw {
        0 => GapPolicy::Skip,
        1 => GapPolicy::Reject,
        _ => return Err((MandrillStatus::InvalidArg, "invalid cron gap_policy discriminant")),
    };
    let overlap = match overlap_raw {
        0 => OverlapPolicy::Earlier,
        1 => OverlapPolicy::Later,
        2 => OverlapPolicy::Both,
        3 => OverlapPolicy::Reject,
        _ => {
            return Err((
                MandrillStatus::InvalidArg,
                "invalid cron overlap_policy discriminant",
            ));
        }
    };
    Ok(CalendarTransitionPolicy { gap, overlap })
}

const fn parse_missed_policy(raw: u32) -> BridgeResult<MissedOccurrencePolicy> {
    match raw {
        0 => Ok(MissedOccurrencePolicy::Skip),
        1 => Ok(MissedOccurrencePolicy::Latest),
        2 => Ok(MissedOccurrencePolicy::All),
        _ => Err((
            MandrillStatus::InvalidArg,
            "invalid cron missed_policy discriminant",
        )),
    }
}

fn parse_cron_budget(max_days: usize, max_candidates: usize) -> BridgeResult<CronSearchBudget> {
    let days = NonZeroUsize::new(max_days)
        .ok_or((MandrillStatus::InvalidArg, "cron max_days must be > 0"))?;
    let candidates = NonZeroUsize::new(max_candidates)
        .ok_or((MandrillStatus::InvalidArg, "cron max_candidates must be > 0"))?;
    Ok(CronSearchBudget { days, candidates })
}

const fn map_cron_eval_err<Z>(err: &CronEvalError<Z>) -> (MandrillStatus, &'static str) {
    match err {
        CronEvalError::ReversedWindow => (MandrillStatus::InvalidArg, "cron reversed time window"),
        CronEvalError::TimeOutOfRange => (MandrillStatus::InvalidArg, "cron timestamp out of range"),
        CronEvalError::BudgetExceeded(_) => {
            (MandrillStatus::MemoryUnderbudget, "cron search budget exceeded")
        }
        CronEvalError::Gap(_) => (MandrillStatus::Conflict, "cron local time fell in DST gap"),
        CronEvalError::Overlap(_) => {
            (MandrillStatus::Conflict, "cron local time fell in DST overlap")
        }
        CronEvalError::InvalidZoneResolution | CronEvalError::Zone(_) => {
            (MandrillStatus::InvalidArg, "cron zone resolution invalid")
        }
    }
}

fn serialize_occurrences_json(occurrences: &[CalendarOccurrence]) -> BridgeResult<Vec<u8>> {
    let cap_bytes = occurrences
        .len()
        .saturating_mul(160)
        .saturating_add(128)
        .max(256);
    let bytes = NonZeroUsize::new(cap_bytes)
        .ok_or((MandrillStatus::InternalDefect, "cron json buffer invalid"))?;
    let depth = NonZeroUsize::MIN.saturating_add(7);
    let mut w = JsonWriter::new(JsonWriterPolicy { bytes, depth });
    let map_w = |e: SchemaIssue| map_schema_issue(&e);
    w.begin_array().map_err(map_w)?;
    for occ in occurrences {
        let (year, month, day, hour, minute, second) = occ.local.components();
        let phase = match occ.phase {
            OccurrencePhase::Unique => "unique",
            OccurrencePhase::Earlier => "earlier",
            OccurrencePhase::Later => "later",
        };
        w.begin_object().map_err(map_w)?;
        w.property("instant_ms").map_err(map_w)?;
        w.i64(occ.instant.value()).map_err(map_w)?;
        w.property("year").map_err(map_w)?;
        w.i64(i64::from(year)).map_err(map_w)?;
        w.property("month").map_err(map_w)?;
        w.u64(u64::from(month)).map_err(map_w)?;
        w.property("day").map_err(map_w)?;
        w.u64(u64::from(day)).map_err(map_w)?;
        w.property("hour").map_err(map_w)?;
        w.u64(u64::from(hour)).map_err(map_w)?;
        w.property("minute").map_err(map_w)?;
        w.u64(u64::from(minute)).map_err(map_w)?;
        w.property("second").map_err(map_w)?;
        w.u64(u64::from(second)).map_err(map_w)?;
        w.property("phase").map_err(map_w)?;
        w.string(phase).map_err(map_w)?;
        w.end_object().map_err(map_w)?;
    }
    w.end_array().map_err(map_w)?;
    w.finish().map_err(map_w)
}

/// Evaluate the next UTC occurrence strictly after `after_epoch_ms` using `effect::Cron`.
pub fn cron_next_utc(expr: &str, after_epoch_ms: i64) -> BridgeResult<i64> {
    let cron = Cron::parse(expr, DayMatch::Either)
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid cron expression"))?;
    let utc = FixedOffsetZone::east_seconds(0)
        .map_err(|_| (MandrillStatus::InternalDefect, "UTC offset invalid"))?;
    let transitions = CalendarTransitionPolicy {
        gap: GapPolicy::Skip,
        overlap: OverlapPolicy::Earlier,
    };
    let budget = CronSearchBudget {
        days: NonZeroUsize::MIN.saturating_add(1499),
        candidates: NonZeroUsize::MIN.saturating_add(1_999_999),
    };
    let after = after_epoch_ms
        .checked_add(1)
        .map(UtcMillis::new)
        .ok_or((MandrillStatus::InvalidArg, "cron timestamp overflow"))?;
    for span_days in [7_u64, 62, 366, 1466] {
        let window = Duration::from_hours(span_days.saturating_mul(24));
        let through = after
            .checked_add(window)
            .map_err(|_| (MandrillStatus::InvalidArg, "cron search window overflow"))?;
        let occurrences = cron
            .occurrences_between(after, through, &utc, transitions, budget)
            .map_err(|e| map_cron_eval_err(&e))?;
        if let Some(occ) = occurrences.first() {
            return Ok(occ.instant.value());
        }
    }
    Err((MandrillStatus::NotFound, "no upcoming cron occurrence"))
}

/// Enumerate occurrences in `(after_ms, through_ms]` formatted via `effect::JsonWriter`.
pub fn cron_occurrences_between(req: &CronEvalRequest<'_>) -> BridgeResult<Vec<u8>> {
    let day_match = parse_day_match(req.day_match)?;
    let cron = Cron::parse(req.expr, day_match)
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid cron expression"))?;
    let zone = FixedOffsetZone::east_seconds(req.offset_secs)
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid fixed UTC offset"))?;
    let transitions = parse_transitions(req.gap_policy, req.overlap_policy)?;
    let budget = parse_cron_budget(req.max_days, req.max_candidates)?;
    let occurrences = cron
        .occurrences_between(
            UtcMillis::new(req.after_ms),
            UtcMillis::new(req.through_ms),
            &zone,
            transitions,
            budget,
        )
        .map_err(|e| map_cron_eval_err(&e))?;
    serialize_occurrences_json(&occurrences)
}

/// Evaluate missed/due occurrences in `(after_ms, now_ms]` under `MissedOccurrencePolicy`.
pub fn cron_due(req: &CronEvalRequest<'_>, missed_raw: u32) -> BridgeResult<Vec<u8>> {
    let day_match = parse_day_match(req.day_match)?;
    let cron = Cron::parse(req.expr, day_match)
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid cron expression"))?;
    let zone = FixedOffsetZone::east_seconds(req.offset_secs)
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid fixed UTC offset"))?;
    let transitions = parse_transitions(req.gap_policy, req.overlap_policy)?;
    let missed = parse_missed_policy(missed_raw)?;
    let budget = parse_cron_budget(req.max_days, req.max_candidates)?;
    let occurrences = cron
        .due(
            UtcMillis::new(req.after_ms),
            UtcMillis::new(req.through_ms),
            &zone,
            transitions,
            missed,
            budget,
        )
        .map_err(|e| map_cron_eval_err(&e))?;
    serialize_occurrences_json(&occurrences)
}

/// Pure deterministic single-transition `CalendarZone` for exercising DST gaps and overlaps.
struct SyntheticDstZone {
    utc: FixedOffsetZone,
    before_offset_ms: i64,
    after_offset_ms: i64,
    transition_utc_ms: i64,
}

impl SyntheticDstZone {
    fn new(
        before_offset_secs: i32,
        after_offset_secs: i32,
        transition_utc_ms: i64,
    ) -> BridgeResult<Self> {
        let _ = FixedOffsetZone::east_seconds(before_offset_secs)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid before_offset_secs"))?;
        let _ = FixedOffsetZone::east_seconds(after_offset_secs)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid after_offset_secs"))?;
        let utc = FixedOffsetZone::east_seconds(0)
            .map_err(|_| (MandrillStatus::InternalDefect, "UTC offset invalid"))?;
        Ok(Self {
            utc,
            before_offset_ms: i64::from(before_offset_secs).saturating_mul(1000),
            after_offset_ms: i64::from(after_offset_secs).saturating_mul(1000),
            transition_utc_ms,
        })
    }
}

impl CalendarZone for SyntheticDstZone {
    type Error = CalendarTimeError;

    fn resolve(&self, local: CivilDateTime) -> Result<LocalResolution, Self::Error> {
        let local_as_utc = match self.utc.resolve(local)? {
            LocalResolution::Unique(ms) => ms.value(),
            LocalResolution::Gap | LocalResolution::Overlap { .. } => {
                return Err(CalendarTimeError::InvalidLocalDateTime);
            }
        };
        let t_before = local_as_utc
            .checked_sub(self.before_offset_ms)
            .ok_or(CalendarTimeError::OutOfRange)?;
        let t_after = local_as_utc
            .checked_sub(self.after_offset_ms)
            .ok_or(CalendarTimeError::OutOfRange)?;
        let before_valid = t_before < self.transition_utc_ms;
        let after_valid = t_after >= self.transition_utc_ms;
        Ok(match (before_valid, after_valid) {
            (false, false) => LocalResolution::Gap,
            (true, false) => LocalResolution::Unique(UtcMillis::new(t_before)),
            (false, true) => LocalResolution::Unique(UtcMillis::new(t_after)),
            (true, true) => LocalResolution::Overlap {
                earlier: UtcMillis::new(t_before.min(t_after)),
                later: UtcMillis::new(t_before.max(t_after)),
            },
        })
    }
}

/// Evaluate `effect::Cron` across a synthetic DST transition zone (`GapPolicy` / `OverlapPolicy`).
pub fn cron_eval_dst_window(req: &DstWindowRequest<'_>) -> BridgeResult<Vec<u8>> {
    let day_match = parse_day_match(req.day_match)?;
    let cron = Cron::parse(req.expr, day_match)
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid cron expression"))?;
    let zone = SyntheticDstZone::new(
        req.before_offset_secs,
        req.after_offset_secs,
        req.transition_utc_ms,
    )?;
    let transitions = parse_transitions(req.gap_policy, req.overlap_policy)?;
    let budget = parse_cron_budget(req.max_days, req.max_candidates)?;
    let occurrences = cron
        .occurrences_between(
            UtcMillis::new(req.after_ms),
            UtcMillis::new(req.through_ms),
            &zone,
            transitions,
            budget,
        )
        .map_err(|e| map_cron_eval_err(&e))?;
    serialize_occurrences_json(&occurrences)
}

// ===========================================================================
// 2. Full `effect::Config` (`PreparedMemoryConfigSource` + `PreparedConfig`)
// ===========================================================================

struct ManagedConfigStore {
    source: PreparedMemoryConfigSource,
    contexts: PreparedParseContextPool,
    parser: Arc<PreparedJsonParserPool>,
    writers: Arc<PreparedJsonWriterPool>,
    sealed_memory: Memory<'static>,
}

impl ManagedConfigStore {
    fn close_and_drop(self) {
        let Self {
            source,
            contexts,
            parser,
            writers,
            sealed_memory,
        } = self;
        drop(source);
        drop(contexts);
        drop(parser);
        drop(writers);
        sealed_memory.close();
        drop(sealed_memory);
    }

    fn parse_policy() -> BridgeResult<ParsePolicy> {
        let bytes = NonZeroUsize::new(CONFIG_DOC_MAX_BYTES)
            .ok_or((MandrillStatus::InternalDefect, "config doc bytes invalid"))?;
        let depth = NonZeroUsize::new(CONFIG_DOC_DEPTH)
            .ok_or((MandrillStatus::InternalDefect, "config doc depth invalid"))?;
        let nodes = NonZeroUsize::new(CONFIG_DOC_NODES)
            .ok_or((MandrillStatus::InternalDefect, "config doc nodes invalid"))?;
        Ok(ParsePolicy {
            limits: ParseLimits {
                bytes,
                depth,
                nodes,
                collection: nodes,
                issues: NonZeroUsize::MIN,
            },
            errors: SchemaErrorMode::First,
            unknown_fields: UnknownFields::Ignore,
            duplicate_fields: DuplicateFields::Reject,
        })
    }

    fn schema_policy() -> BridgeResult<SchemaPolicy> {
        let parse = Self::parse_policy()?;
        let str_len = NonZeroUsize::new(CONFIG_DOC_MAX_BYTES)
            .ok_or((MandrillStatus::InternalDefect, "config str limit invalid"))?;
        let digits = NonZeroUsize::new(128)
            .ok_or((MandrillStatus::InternalDefect, "config digit limit invalid"))?;
        let steps = NonZeroUsize::new(1024)
            .ok_or((MandrillStatus::InternalDefect, "config pattern limit invalid"))?;
        Ok(SchemaPolicy {
            parse,
            json_depth: parse.limits.depth,
            string_length: str_len,
            integer_digits: digits,
            pattern_steps: steps,
        })
    }
}

/// Owned regional `PreparedMemoryConfigSource` stores.
pub struct ConfigStoreTable {
    env: Arc<MandrillRuntimeEnv>,
    alloc: RegionAllocator<'static>,
    handle_capacity: usize,
    next_id: AtomicU64,
    stores: RegionalHandleTable<ManagedConfigStore>,
}

impl ConfigStoreTable {
    #[must_use]
    pub const fn new(
        env: Arc<MandrillRuntimeEnv>,
        alloc: RegionAllocator<'static>,
        handle_capacity: usize,
    ) -> Self {
        Self {
            env,
            alloc,
            handle_capacity,
            next_id: AtomicU64::new(1),
            stores: RegionalHandleTable::new(),
        }
    }

    pub fn shutdown(&self) {
        self.stores.drain_each(|_, store| {
            store.close_and_drop();
        });
    }

    pub fn create(
        &self,
        entries: usize,
        max_segments: usize,
        key_bytes: usize,
    ) -> BridgeResult<u64> {
        let alloc = crate::memory::clone_region_alloc(
            &self.alloc,
            "config store allocator clone refused",
        )?;
        let store =
            prepare_managed_config_store(alloc, entries, max_segments, key_bytes)?;
        let id = self.next_id.fetch_add(1, AtomicOrdering::Relaxed);
        match self.stores.try_insert_in(
            &self.alloc,
            self.handle_capacity,
            id,
            store,
            "config store table capacity exceeded",
        ) {
            Ok(prev) => {
                if let Some(old) = prev {
                    old.close_and_drop();
                }
                Ok(id)
            }
            Err((st, msg, rejected)) => {
                rejected.close_and_drop();
                Err((st, msg))
            }
        }
    }

    pub fn set_json(&self, id: u64, segments: &[String], json: &str) -> BridgeResult<()> {
        let path = build_config_path(segments)?;
        let policy = ManagedConfigStore::parse_policy()?;
        self.stores
            .get_with(&id, |store| {
                let doc = store.parser.parse(json, policy).map_err(|e| {
                    let mapped = map_schema_issue(&e);
                    self.env.otel_emit_borrowed(
                        LogLevel::Warn,
                        "effect::schema",
                        "schema.decode.failed",
                        &[
                            ("status", SinkFieldValue::Str(status_name(mapped.0))),
                            ("reason", SinkFieldValue::Str(mapped.1)),
                        ],
                    );
                    mapped
                })?;
                match store.source.try_set(&path, doc.share()) {
                    Ok(prev) => {
                        drop(prev);
                        Ok(())
                    }
                    Err((mem_err, rejected)) => {
                        drop(rejected);
                        Err((map_memory_status(mem_err), "config store set refused"))
                    }
                }
            })
            .ok_or((MandrillStatus::NotFound, "config store handle not found"))?
    }

    pub fn remove(&self, id: u64, segments: &[String]) -> BridgeResult<()> {
        let path = build_config_path(segments)?;
        self.stores
            .get_with(&id, |store| {
                store.source.remove(&path).map_or(
                    Err((MandrillStatus::NotFound, "config path not found")),
                    |old| {
                        drop(old);
                        Ok(())
                    },
                )
            })
            .ok_or((MandrillStatus::NotFound, "config store handle not found"))?
    }

    pub fn get(
        &self,
        id: u64,
        segments: &[String],
        default_json: Option<&str>,
    ) -> BridgeResult<Vec<u8>> {
        let path = build_config_path(segments)?;
        let schema_policy = ManagedConfigStore::schema_policy()?;
        let parse_policy = schema_policy.parse;
        self.stores
            .get_with(&id, |store| {
                let writers_for_decode = Arc::clone(&store.writers);
                let parser_for_encode = Arc::clone(&store.parser);
                let parser_for_validate = Arc::clone(&store.parser);
                let writer_policy = JsonWriterPolicy {
                    bytes: parse_policy.limits.bytes,
                    depth: parse_policy.limits.depth,
                };
                let json_bytes_codec = codec! {
                    pure;
                    decode: move |val: &SharedPreparedJsonValue| {
                        let mut w = writers_for_decode
                            .admit_buffered(writer_policy)
                            .map_err(|e| SchemaIssue::new(SchemaIssueKind::Memory(e)))?;
                        val.view().write_to(&mut w)?;
                        let out = w.finish_prepared()?;
                        Ok(out.as_bytes().to_vec())
                    },
                    encode: move |raw: &Vec<u8>| {
                        let doc = parser_for_encode.parse_bytes(raw, parse_policy)?;
                        Ok(doc.share())
                    },
                }
                .with_type_validator(move |raw: &Vec<u8>| {
                    let doc = parser_for_validate.parse_bytes(raw, parse_policy)?;
                    drop(doc);
                    Ok(())
                });
                let mut cfg = PreparedConfig::new(path, json_bytes_codec);
                if let Some(def) = default_json {
                    let owned = def.as_bytes().to_vec();
                    cfg = cfg.with_default(move || owned.clone());
                }
                let ctx = store
                    .contexts
                    .try_json_context(schema_policy)
                    .map_err(|e| (map_memory_status(e), "config parse context refused"))?;
                cfg.try_load(&store.source, &ctx).map_err(|err| match err {
                    ConfigError::Missing { .. } => {
                        (MandrillStatus::NotFound, "config path missing")
                    }
                    ConfigError::Source { error, .. } => {
                        let st = map_memory_status(error);
                        self.env.otel_emit_borrowed(
                            LogLevel::Warn,
                            "effect::config",
                            "config.lookup.invalid",
                            &[
                                ("source", SinkFieldValue::Str("memory_store")),
                                ("status", SinkFieldValue::Str(status_name(st))),
                            ],
                        );
                        (st, "config store source error")
                    }
                    ConfigError::Invalid { issue, .. } => {
                        let mapped = map_schema_issue(&issue);
                        self.env.otel_emit_borrowed(
                            LogLevel::Warn,
                            "effect::config",
                            "config.lookup.invalid",
                            &[
                                ("source", SinkFieldValue::Str("memory_store")),
                                ("status", SinkFieldValue::Str(status_name(mapped.0))),
                            ],
                        );
                        mapped
                    }
                })
            })
            .ok_or((MandrillStatus::NotFound, "config store handle not found"))?
    }

    pub fn destroy(&self, id: u64) -> BridgeResult<()> {
        let removed = self.stores.remove(&id);
        removed.map_or(
            Err((MandrillStatus::NotFound, "config store handle not found")),
            |store| {
                store.close_and_drop();
                Ok(())
            },
        )
    }
}

struct ConfigStoreCaps {
    cfg: PreparedMemoryConfigCapacity,
    writer: PreparedJsonWriterCapacity,
    parser: PreparedJsonParserCapacity,
    val: PreparedJsonValidationCapacity,
    ctx: PreparedParseContextCapacity,
}

fn config_store_caps(
    entries: usize,
    max_segments: usize,
    key_bytes: usize,
) -> BridgeResult<ConfigStoreCaps> {
    if entries == 0 || max_segments == 0 || key_bytes == 0 {
        return Err((
            MandrillStatus::InvalidConfig,
            "config store entries, max_segments, and key_bytes must be > 0",
        ));
    }
    let docs = entries
        .checked_add(2)
        .ok_or((MandrillStatus::InvalidConfig, "config store document count overflow"))?;
    Ok(ConfigStoreCaps {
        cfg: PreparedMemoryConfigCapacity {
            entries,
            segments_per_path: max_segments,
            key_bytes_per_path: key_bytes,
        },
        writer: PreparedJsonWriterCapacity {
            writers: 4,
            output_bytes: CONFIG_DOC_MAX_BYTES,
            name_bytes: CONFIG_DOC_NAME_BYTES,
            names: CONFIG_DOC_NAMES,
            depth: CONFIG_DOC_DEPTH,
            tree_frames: CONFIG_DOC_DEPTH + 1,
            boundaries: 4,
        },
        parser: PreparedJsonParserCapacity {
            documents: docs,
            nodes_per_document: CONFIG_DOC_NODES,
            text_bytes_per_document: CONFIG_DOC_MAX_BYTES,
            depth_per_document: CONFIG_DOC_DEPTH,
        },
        val: PreparedJsonValidationCapacity {
            checks: 2,
            depth: CONFIG_DOC_DEPTH + 1,
        },
        ctx: PreparedParseContextCapacity {
            roots: 2,
            paths: 16,
            segments_per_path: CONFIG_DOC_DEPTH,
        },
    })
}

fn prepare_managed_config_store(
    alloc: RegionAllocator<'static>,
    entries: usize,
    max_segments: usize,
    key_bytes: usize,
) -> BridgeResult<ManagedConfigStore> {
    let map_mem = |e| (map_memory_status(e), "PreparedMemoryConfigSource memory refused");
    let caps = config_store_caps(entries, max_segments, key_bytes)?;
    let cfg_allocs = 2usize
        .checked_add(entries.checked_mul(2).ok_or((
            MandrillStatus::InvalidConfig,
            "config store alloc count overflow",
        ))?)
        .ok_or((MandrillStatus::InvalidConfig, "config store alloc count overflow"))?;
    let frame_layout = Layout::new::<usize>();
    let total_demand = demand_from_storage_bytes(
        caps.cfg.demand().map_err(map_mem)?.region_bytes,
        cfg_allocs,
        BASE_ALIGNMENT,
    )
    .and_then(|d| d.checked_add(json_writer_pool_demand(caps.writer, 1, frame_layout)?))
    .and_then(|d| d.checked_add(json_parser_pool_demand(caps.parser)?))
    .and_then(|d| {
        d.checked_add(demand_from_storage_bytes(
            caps.val.storage_bytes()?,
            1 + caps.val.checks,
            BASE_ALIGNMENT,
        )?)
    })
    .and_then(|d| {
        d.checked_add(demand_from_storage_bytes(
            caps.ctx.demand()?.region_bytes,
            2 + caps.ctx.paths,
            BASE_ALIGNMENT,
        )?)
    })
    .map_err(map_mem)?;
    let mem = prepare_single_partition_memory(
        alloc,
        REGION_EFFECT_CONFIG,
        total_demand,
        MemoryPolicy::PreparedReuse,
    )?;
    let frames = mem
        .frames(REGION_EFFECT_CONFIG, 1, frame_layout)
        .map_err(map_mem)?;
    let writers = Arc::new(
        PreparedJsonWriterPool::prepare(&mem, REGION_EFFECT_CONFIG, caps.writer, frames)
            .map_err(map_mem)?,
    );
    let parser = Arc::new(
        PreparedJsonParserPool::prepare(
            &mem,
            REGION_EFFECT_CONFIG,
            caps.parser,
            Arc::clone(&writers),
        )
        .map_err(map_mem)?,
    );
    let validation = Arc::new(
        PreparedJsonValidationPool::prepare(
            &mem,
            REGION_EFFECT_CONFIG,
            caps.val,
            Arc::clone(&writers),
        )
        .map_err(map_mem)?,
    );
    let contexts = PreparedParseContextPool::prepare(&mem, REGION_EFFECT_CONFIG, caps.ctx)
        .map_err(map_mem)?
        .with_json_validation(validation);
    let source =
        PreparedMemoryConfigSource::prepare(&mem, REGION_EFFECT_CONFIG, caps.cfg).map_err(map_mem)?;
    Ok(ManagedConfigStore {
        source,
        contexts,
        parser,
        writers,
        sealed_memory: mem.seal(),
    })
}

fn build_config_path(segments: &[String]) -> BridgeResult<ConfigPath> {
    if segments.is_empty() {
        return Err((MandrillStatus::InvalidArg, "config path must have >= 1 segment"));
    }
    let arcs: Vec<Arc<str>> = segments.iter().map(|s| Arc::<str>::from(s.as_str())).collect();
    ConfigPath::new(arcs).map_err(|_| (MandrillStatus::InvalidArg, "invalid config path segment"))
}

// ===========================================================================
// 3. Full `effect::metric` (`PreparedMetricRecorder` + `MemoryMetricRecorder`)
// ===========================================================================

struct ManagedMetricRecorder {
    recorder: PreparedMetricRecorder,
    sealed_memory: Memory<'static>,
}

impl ManagedMetricRecorder {
    fn close_and_drop(self) {
        let Self {
            recorder,
            sealed_memory,
        } = self;
        drop(recorder);
        sealed_memory.close();
        drop(sealed_memory);
    }
}

/// Validated parameters for recording a labeled metric sample.
pub struct MetricRecordRequest<'a> {
    pub recorder_id: u64,
    pub name: &'a str,
    pub kind_raw: u32,
    pub domain_raw: u32,
    pub labels: &'a [(String, String)],
    pub i128_lo: u64,
    pub i128_hi: i64,
    pub f64_val: f64,
    pub latency_ns: u64,
}

/// Owned regional `PreparedMetricRecorder` instances (`id >= 1`; `0` addresses runtime recorder).
pub struct MetricRecorderTable {
    alloc: RegionAllocator<'static>,
    handle_capacity: usize,
    next_id: AtomicU64,
    recorders: RegionalHandleTable<ManagedMetricRecorder>,
}

impl MetricRecorderTable {
    #[must_use]
    pub const fn new(alloc: RegionAllocator<'static>, handle_capacity: usize) -> Self {
        Self {
            alloc,
            handle_capacity,
            next_id: AtomicU64::new(1),
            recorders: RegionalHandleTable::new(),
        }
    }

    pub fn shutdown(&self) {
        self.recorders.drain_each(|_, rec| {
            rec.close_and_drop();
        });
    }

    pub fn create(
        &self,
        series_cap: usize,
        labels_per_series: usize,
        bytes_per_series: usize,
    ) -> BridgeResult<u64> {
        let series = NonZeroUsize::new(series_cap)
            .ok_or((MandrillStatus::InvalidConfig, "metric series_cap must be > 0"))?;
        if bytes_per_series == 0 {
            return Err((
                MandrillStatus::InvalidConfig,
                "metric bytes_per_series must be > 0",
            ));
        }
        let drafts = NonZeroUsize::MIN.saturating_add(1);
        let snapshots = NonZeroUsize::MIN.saturating_add(1);
        let cap = PreparedMetricCapacity {
            series,
            labels_per_series,
            bytes_per_series: Bytes::new(bytes_per_series),
            drafts,
            snapshots,
        };
        let map_mem = |e| (map_memory_status(e), "PreparedMetricRecorder memory refused");
        let raw = cap.storage_bytes().map_err(map_mem)?;
        let allocs = 4usize
            .checked_add(series.get().checked_mul(2).ok_or((
                MandrillStatus::InvalidConfig,
                "metric alloc count overflow",
            ))?)
            .and_then(|n| n.checked_add(drafts.get() * 2 + snapshots.get()))
            .ok_or((MandrillStatus::InvalidConfig, "metric alloc count overflow"))?;
        let demand = demand_from_storage_bytes(raw, allocs, BASE_ALIGNMENT).map_err(map_mem)?;
        let alloc = crate::memory::clone_region_alloc(
            &self.alloc,
            "metric recorder allocator clone refused",
        )?;
        let mem = prepare_single_partition_memory(
            alloc,
            REGION_EFFECT_METRICS,
            demand,
            MemoryPolicy::PreparedReuse,
        )?;
        let recorder =
            PreparedMetricRecorder::prepare(&mem, REGION_EFFECT_METRICS, cap).map_err(map_mem)?;
        let sealed_memory = mem.seal();
        let id = self.next_id.fetch_add(1, AtomicOrdering::Relaxed);
        let managed = ManagedMetricRecorder {
            recorder,
            sealed_memory,
        };
        match self.recorders.try_insert_in(
            &self.alloc,
            self.handle_capacity,
            id,
            managed,
            "metric recorder table capacity exceeded",
        ) {
            Ok(prev) => {
                if let Some(old) = prev {
                    old.close_and_drop();
                }
                Ok(id)
            }
            Err((st, msg, rejected)) => {
                rejected.close_and_drop();
                Err((st, msg))
            }
        }
    }

    pub fn record_labeled(
        &self,
        rt: &MandrillRuntimeInner,
        req: &MetricRecordRequest<'_>,
    ) -> BridgeResult<()> {
        let (kind, value) = decode_metric_kind_and_value(req)?;
        let domain = decode_metric_domain(req.domain_raw)?;
        if req.recorder_id == 0 {
            return record_on_runtime_metrics(rt, req.name, kind, domain, req.labels, value);
        }
        self.recorders
            .get_with(&req.recorder_id, |entry| {
                let mut draft = entry
                    .recorder
                    .reserve_series(format_args!("{}", req.name), kind, domain)
                    .map_err(map_prepared_metric_err)?;
                for (k, v) in req.labels {
                    draft
                        .push_label(k, format_args!("{v}"))
                        .map_err(map_prepared_metric_err)?;
                }
                entry
                    .recorder
                    .record_prepared(&draft, value)
                    .map_err(map_prepared_metric_err)
            })
            .ok_or((MandrillStatus::NotFound, "metric recorder handle not found"))?
    }

    pub fn series_count(
        &self,
        rt: &MandrillRuntimeInner,
        recorder_id: u64,
    ) -> BridgeResult<usize> {
        if recorder_id == 0 {
            return Ok(rt.env.metrics.series_count());
        }
        self.recorders
            .get_with(&recorder_id, |entry| entry.recorder.series_count())
            .ok_or((MandrillStatus::NotFound, "metric recorder handle not found"))
    }

    pub fn snapshot_json(
        &self,
        rt: &MandrillRuntimeInner,
        recorder_id: u64,
    ) -> BridgeResult<Vec<u8>> {
        if recorder_id == 0 {
            let snap = rt.env.metrics.snapshot();
            return serialize_memory_metrics_json(&snap);
        }
        self.recorders
            .get_with(&recorder_id, |entry| {
                let snap = entry
                    .recorder
                    .snapshot()
                    .map_err(map_prepared_metric_err)?;
                serialize_prepared_metrics_json(snap.series())
            })
            .ok_or((MandrillStatus::NotFound, "metric recorder handle not found"))?
    }

    pub(crate) fn destroy(&self, recorder_id: u64) -> BridgeResult<()> {
        if recorder_id == 0 {
            return Err((
                MandrillStatus::InvalidArg,
                "cannot destroy runtime default metric recorder 0",
            ));
        }
        let removed = self.recorders.remove(&recorder_id);
        removed.map_or(
            Err((MandrillStatus::NotFound, "metric recorder handle not found")),
            |rec| {
                rec.close_and_drop();
                Ok(())
            },
        )
    }
}

fn decode_metric_kind_and_value(
    req: &MetricRecordRequest<'_>,
) -> BridgeResult<(MetricKind, MetricValue)> {
    match req.kind_raw {
        0 => {
            if req.i128_hi != 0 {
                return Err((MandrillStatus::InvalidArg, "counter i128_hi must be 0"));
            }
            Ok((MetricKind::Counter, MetricValue::Counter(req.i128_lo)))
        }
        1 => {
            let val = (i128::from(req.i128_hi) << 64) | i128::from(req.i128_lo);
            Ok((MetricKind::Gauge, MetricValue::Gauge(GaugeValue::Integer(val))))
        }
        2 => {
            if !req.f64_val.is_finite() {
                return Err((MandrillStatus::InvalidArg, "gauge value must be finite"));
            }
            Ok((
                MetricKind::Gauge,
                MetricValue::Gauge(GaugeValue::Float(req.f64_val)),
            ))
        }
        3 => Ok((
            MetricKind::Latency,
            MetricValue::Latency(Duration::from_nanos(req.latency_ns)),
        )),
        _ => Err((MandrillStatus::InvalidArg, "invalid metric kind_raw")),
    }
}

const fn decode_metric_domain(raw: u32) -> BridgeResult<MetricDomain> {
    match raw {
        0 => Ok(MetricDomain::General),
        1 => Ok(MetricDomain::Queue),
        2 => Ok(MetricDomain::Retry),
        3 => Ok(MetricDomain::Commit),
        _ => Err((MandrillStatus::InvalidArg, "invalid metric domain_raw")),
    }
}

const fn map_metric_err(err: MetricError) -> (MandrillStatus, &'static str) {
    match err {
        MetricError::CapacityReached => (MandrillStatus::NoSlot, "metric series capacity reached"),
        MetricError::EmptyName => (MandrillStatus::InvalidArg, "metric name cannot be empty"),
        MetricError::EmptyLabel => (MandrillStatus::InvalidArg, "metric label key cannot be empty"),
        MetricError::WrongKind => (MandrillStatus::InvalidArg, "metric value kind mismatch"),
        MetricError::NonFiniteGauge => (MandrillStatus::InvalidArg, "metric gauge must be finite"),
        MetricError::Overflow => (MandrillStatus::InvalidArg, "metric counter/latency overflow"),
    }
}

const fn map_prepared_metric_err(err: PreparedMetricError) -> (MandrillStatus, &'static str) {
    match err {
        PreparedMetricError::Metric(e) => map_metric_err(e),
        PreparedMetricError::Memory(m) => {
            (map_memory_status(m), "PreparedMetricRecorder memory refused")
        }
        PreparedMetricError::Formatter(_) => {
            (MandrillStatus::ProtocolError, "metric label formatter failed")
        }
        PreparedMetricError::DuplicateLabel => {
            (MandrillStatus::Conflict, "duplicate metric label key")
        }
    }
}

fn record_on_runtime_metrics(
    rt: &MandrillRuntimeInner,
    name: &str,
    kind: MetricKind,
    domain: MetricDomain,
    labels: &[(String, String)],
    value: MetricValue,
) -> BridgeResult<()> {
    let metric_name = MetricName::new(name).map_err(map_metric_err)?;
    let mut map = BTreeMap::new();
    for (k, v) in labels {
        let key: Arc<str> = Arc::from(k.as_str());
        let val: Arc<str> = Arc::from(v.as_str());
        if map.insert(key, val).is_some() {
            return Err((MandrillStatus::Conflict, "duplicate metric label key"));
        }
    }
    let metric_labels = MetricLabels::new(map).map_err(map_metric_err)?;
    let desc = MetricDescriptor::new(metric_name, kind, domain);
    let sample = MetricSample::new(desc, metric_labels, value).map_err(map_metric_err)?;
    let eff = Effect::<(), MetricError, MandrillRuntimeEnv>::record_metric(sample);
    match rt.env.block_on_framed(&eff) {
        Ok(Exit::Success(())) => Ok(()),
        Ok(Exit::Fail(e)) => Err(map_metric_err(e)),
        Ok(Exit::Interrupted) => Err((MandrillStatus::Cancelled, "metric interrupted")),
        Ok(Exit::Die(d)) => Err((map_defect_status(&d), "metric defect")),
        Ok(Exit::FinalizationFailed(_)) => {
            Err((MandrillStatus::InternalDefect, "metric finalization failed"))
        }
        Err(mem) => Err((map_memory_status(mem), "metric frame refused")),
    }
}

const fn metric_kind_str(kind: MetricKind) -> &'static str {
    match kind {
        MetricKind::Counter => "counter",
        MetricKind::Gauge => "gauge",
        MetricKind::Latency => "latency",
    }
}

const fn metric_domain_str(domain: MetricDomain) -> &'static str {
    match domain {
        MetricDomain::General => "general",
        MetricDomain::Queue => "queue",
        MetricDomain::Retry => "retry",
        MetricDomain::Commit => "commit",
    }
}

fn write_metric_series_object<'a>(
    w: &mut JsonWriter,
    name: &str,
    kind: MetricKind,
    domain: MetricDomain,
    labels: impl Iterator<Item = (&'a str, &'a str)>,
    aggregate: MetricAggregate,
) -> Result<(), SchemaIssue> {
    w.begin_object()?;
    w.property("name")?;
    w.string(name)?;
    w.property("kind")?;
    w.string(metric_kind_str(kind))?;
    w.property("domain")?;
    w.string(metric_domain_str(domain))?;
    w.property("labels")?;
    w.begin_object()?;
    for (k, v) in labels {
        w.property(k)?;
        w.string(v)?;
    }
    w.end_object()?;
    w.property("aggregate")?;
    write_metric_aggregate(w, aggregate)?;
    w.end_object()
}

fn write_metric_aggregate(
    w: &mut JsonWriter,
    aggregate: MetricAggregate,
) -> Result<(), SchemaIssue> {
    w.begin_object()?;
    match aggregate {
        MetricAggregate::Counter(total) => {
            let mut buf = StackFmt::<48>::new();
            let _ = memory_write! { into: buf, format: format_args!("{total}"), };
            w.property("type")?;
            w.string("counter")?;
            w.property("total")?;
            w.number(buf.as_str())?;
        }
        MetricAggregate::Gauge(GaugeValue::Integer(val)) => {
            let mut buf = StackFmt::<48>::new();
            let _ = memory_write! { into: buf, format: format_args!("{val}"), };
            w.property("type")?;
            w.string("gauge_int")?;
            w.property("value")?;
            w.number(buf.as_str())?;
        }
        MetricAggregate::Gauge(GaugeValue::Float(val)) => {
            let mut buf = StackFmt::<384>::new();
            let _ = memory_write! { into: buf, format: format_args!("{val}"), };
            w.property("type")?;
            w.string("gauge_float")?;
            w.property("value")?;
            w.number(buf.as_str())?;
        }
        MetricAggregate::Latency {
            count,
            total,
            minimum,
            maximum,
        } => {
            let mut total_buf = StackFmt::<48>::new();
            let _ = memory_write! { into: total_buf, format: format_args!("{}", total.as_nanos()), };
            let mut min_buf = StackFmt::<48>::new();
            let _ = memory_write! { into: min_buf, format: format_args!("{}", minimum.as_nanos()), };
            let mut max_buf = StackFmt::<48>::new();
            let _ = memory_write! { into: max_buf, format: format_args!("{}", maximum.as_nanos()), };
            w.property("type")?;
            w.string("latency")?;
            w.property("count")?;
            w.u64(count)?;
            w.property("total_ns")?;
            w.number(total_buf.as_str())?;
            w.property("min_ns")?;
            w.number(min_buf.as_str())?;
            w.property("max_ns")?;
            w.number(max_buf.as_str())?;
        }
    }
    w.end_object()
}

fn serialize_memory_metrics_json(series: &[effect::MetricSeries]) -> BridgeResult<Vec<u8>> {
    let cap_bytes = series.len().saturating_mul(512).saturating_add(1024);
    let bytes = NonZeroUsize::new(cap_bytes)
        .ok_or((MandrillStatus::InternalDefect, "metric snapshot cap invalid"))?;
    let depth = NonZeroUsize::MIN.saturating_add(7);
    let mut w = JsonWriter::new(JsonWriterPolicy { bytes, depth });
    let map_w = |e: SchemaIssue| map_schema_issue(&e);
    w.begin_array().map_err(map_w)?;
    for item in series {
        write_metric_series_object(
            &mut w,
            item.descriptor.name().as_str(),
            item.descriptor.kind(),
            item.descriptor.domain(),
            item.labels
                .as_map()
                .iter()
                .map(|(k, v)| (k.as_ref(), v.as_ref())),
            item.aggregate,
        )
        .map_err(map_w)?;
    }
    w.end_array().map_err(map_w)?;
    w.finish().map_err(map_w)
}

fn serialize_prepared_metrics_json(
    series: &[effect::PreparedMetricSeries],
) -> BridgeResult<Vec<u8>> {
    let cap_bytes = series.len().saturating_mul(512).saturating_add(1024);
    let bytes = NonZeroUsize::new(cap_bytes)
        .ok_or((MandrillStatus::InternalDefect, "metric snapshot cap invalid"))?;
    let depth = NonZeroUsize::MIN.saturating_add(7);
    let mut w = JsonWriter::new(JsonWriterPolicy { bytes, depth });
    let map_w = |e: SchemaIssue| map_schema_issue(&e);
    w.begin_array().map_err(map_w)?;
    for item in series {
        write_metric_series_object(
            &mut w,
            item.name(),
            item.kind(),
            item.domain(),
            item.labels(),
            item.aggregate,
        )
        .map_err(map_w)?;
    }
    w.end_array().map_err(map_w)?;
    w.finish().map_err(map_w)
}

// ===========================================================================
// 4. Schema, `PreparedJsonParserPool`, `Decimal`, `JsonExactNumber`,
//    `export_json_schema`, `CheckedPattern`
// ===========================================================================

/// Strictly parse RFC 8259 JSON via `effect::PureCodec::parse_str`.
pub fn parse_json_value(raw: &str, max_depth: u32) -> Result<JsonValue, MandrillStatus> {
    let depth = usize::try_from(max_depth)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or(MandrillStatus::InvalidArg)?;
    let bytes_limit = NonZeroUsize::new(raw.len().max(1)).ok_or(MandrillStatus::InvalidArg)?;
    let nodes = NonZeroUsize::new(raw.len().saturating_add(16)).ok_or(MandrillStatus::InvalidArg)?;
    let policy = ParsePolicy {
        limits: ParseLimits {
            bytes: bytes_limit,
            depth,
            nodes,
            collection: nodes,
            issues: NonZeroUsize::MIN,
        },
        errors: SchemaErrorMode::First,
        unknown_fields: UnknownFields::Ignore,
        duplicate_fields: DuplicateFields::Reject,
    };
    let json_codec = codec! {
        pure;
        decode: |v: &JsonValue| Ok(v.clone()),
        encode: |v: &JsonValue| Ok(v.clone()),
    };
    json_codec
        .parse_str(raw, policy)
        .map_err(|_| MandrillStatus::ProtocolError)
}

/// Strictly parse RFC 8259 JSON via `effect::PureCodec::parse_str` into 7-tag binary TLV.
pub fn parse_json_to_tlv(raw: &str, max_depth: u32) -> Result<Vec<u8>, MandrillStatus> {
    let val = parse_json_value(raw, max_depth).map_err(|_| MandrillStatus::InvalidArg)?;
    let mut out = Vec::with_capacity(raw.len());
    encode_tlv(&val, &mut out)?;
    Ok(out)
}

fn encode_tlv(val: &JsonValue, out: &mut Vec<u8>) -> Result<(), MandrillStatus> {
    match val {
        JsonValue::Null => out.push(0),
        JsonValue::Bool(b) => {
            out.push(1);
            out.push(u8::from(*b));
        }
        JsonValue::Number(n) => {
            if let Some(i) = n.as_i64() {
                out.push(2);
                out.extend_from_slice(&i.to_le_bytes());
            } else if let Some(f) = n.as_f64() {
                out.push(3);
                out.extend_from_slice(&f.to_le_bytes());
            } else {
                return Err(MandrillStatus::ProtocolError);
            }
        }
        JsonValue::String(s) => {
            let len = u32::try_from(s.len()).map_err(|_| MandrillStatus::MemoryUnderbudget)?;
            out.push(4);
            out.extend_from_slice(&len.to_le_bytes());
            out.extend_from_slice(s.as_bytes());
        }
        JsonValue::Array(items) => {
            let len = u32::try_from(items.len()).map_err(|_| MandrillStatus::MemoryUnderbudget)?;
            out.push(5);
            out.extend_from_slice(&len.to_le_bytes());
            for item in items {
                encode_tlv(item, out)?;
            }
        }
        JsonValue::Object(map) => {
            let len = u32::try_from(map.len()).map_err(|_| MandrillStatus::MemoryUnderbudget)?;
            out.push(6);
            out.extend_from_slice(&len.to_le_bytes());
            for (k, v) in map {
                let klen = u32::try_from(k.len()).map_err(|_| MandrillStatus::MemoryUnderbudget)?;
                out.extend_from_slice(&klen.to_le_bytes());
                out.extend_from_slice(k.as_bytes());
                encode_tlv(v, out)?;
            }
        }
    }
    Ok(())
}

/// Parameters for `PreparedJsonParserPool`-backed JSON parsing to 7-tag binary TLV.
    pub struct JsonParseExRequest<'a> {
    pub raw: &'a str,
    pub max_bytes: usize,
    pub max_depth: u32,
    pub error_mode: u32,
    pub unknown_fields: u32,
    pub dup_fields: u32,
}

fn build_parse_policy(req: &JsonParseExRequest<'_>) -> BridgeResult<ParsePolicy> {
    let bytes = NonZeroUsize::new(req.max_bytes)
        .ok_or((MandrillStatus::InvalidConfig, "json parse max_bytes must be > 0"))?;
    let depth = usize::try_from(req.max_depth)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or((MandrillStatus::InvalidConfig, "json parse max_depth must be > 0"))?;
    let errors = match req.error_mode {
        0 => SchemaErrorMode::First,
        1 => SchemaErrorMode::Accumulate,
        _ => return Err((MandrillStatus::InvalidArg, "invalid SchemaErrorMode discriminant")),
    };
    let unknown_fields = match req.unknown_fields {
        0 => UnknownFields::Ignore,
        1 => UnknownFields::Reject,
        _ => return Err((MandrillStatus::InvalidArg, "invalid UnknownFields discriminant")),
    };
    let duplicate_fields = match req.dup_fields {
        0 => DuplicateFields::Reject,
        1 => DuplicateFields::KeepFirst,
        2 => DuplicateFields::KeepLast,
        _ => return Err((MandrillStatus::InvalidArg, "invalid DuplicateFields discriminant")),
    };
    let nodes = NonZeroUsize::new(req.max_bytes.saturating_add(16))
        .ok_or((MandrillStatus::InvalidConfig, "json parse nodes overflow"))?;
    Ok(ParsePolicy {
        limits: ParseLimits {
            bytes,
            depth,
            nodes,
            collection: nodes,
            issues: NonZeroUsize::MIN.saturating_add(7),
        },
        errors,
        unknown_fields,
        duplicate_fields,
    })
}

fn encode_prepared_tlv(val: PreparedJsonValue<'_>, out: &mut Vec<u8>) -> BridgeResult<()> {
    let kind = val
        .kind()
        .ok_or((MandrillStatus::InternalDefect, "prepared json node missing"))?;
    match kind {
        PreparedJsonKind::Null => out.push(0),
        PreparedJsonKind::Bool(b) => {
            out.push(1);
            out.push(u8::from(b));
        }
        PreparedJsonKind::Number => {
            let tok = val
                .number_token()
                .ok_or((MandrillStatus::ProtocolError, "missing number token"))?;
            if let Ok(i) = tok.parse::<i64>() {
                out.push(2);
                out.extend_from_slice(&i.to_le_bytes());
            } else if let Ok(f) = tok.parse::<f64>()
                && f.is_finite()
            {
                out.push(3);
                out.extend_from_slice(&f.to_le_bytes());
            } else {
                return Err((MandrillStatus::ProtocolError, "number out of i64/f64 range"));
            }
        }
        PreparedJsonKind::String => {
            let s = val
                .as_str()
                .ok_or((MandrillStatus::ProtocolError, "missing string payload"))?;
            let len = u32::try_from(s.len())
                .map_err(|_| (MandrillStatus::MemoryUnderbudget, "string too long for TLV"))?;
            out.push(4);
            out.extend_from_slice(&len.to_le_bytes());
            out.extend_from_slice(s.as_bytes());
        }
        PreparedJsonKind::Array => {
            let len = u32::try_from(val.len())
                .map_err(|_| (MandrillStatus::MemoryUnderbudget, "array too large for TLV"))?;
            out.push(5);
            out.extend_from_slice(&len.to_le_bytes());
            let mut child = val.first_child();
            while let Some(c) = child {
                encode_prepared_tlv(c, out)?;
                child = c.next_sibling();
            }
        }
        PreparedJsonKind::Object => {
            let len = u32::try_from(val.len())
                .map_err(|_| (MandrillStatus::MemoryUnderbudget, "object too large for TLV"))?;
            out.push(6);
            out.extend_from_slice(&len.to_le_bytes());
            let mut child = val.first_child();
            while let Some(c) = child {
                let k = c
                    .property_name()
                    .ok_or((MandrillStatus::ProtocolError, "object property name missing"))?;
                let klen = u32::try_from(k.len())
                    .map_err(|_| (MandrillStatus::MemoryUnderbudget, "key too long for TLV"))?;
                out.extend_from_slice(&klen.to_le_bytes());
                out.extend_from_slice(k.as_bytes());
                encode_prepared_tlv(c, out)?;
                child = c.next_sibling();
            }
        }
    }
    Ok(())
}

/// Strictly parse JSON via regional `PreparedJsonParserPool` + `ParsePolicy` into 7-tag binary TLV.
pub fn parse_json_ex_to_tlv(
    alloc: RegionAllocator<'static>,
    req: &JsonParseExRequest<'_>,
) -> BridgeResult<Vec<u8>> {
    let policy = build_parse_policy(req)?;
    let map_mem = |e| (map_memory_status(e), "PreparedJsonParserPool memory refused");
    let text_bytes = req.max_bytes.max(64);
    let nodes = req.max_bytes.saturating_add(16).max(32);
    let depth = policy.limits.depth.get().saturating_add(1);
    let writer_cap = PreparedJsonWriterCapacity {
        writers: 1,
        output_bytes: text_bytes,
        name_bytes: text_bytes,
        names: req.max_bytes / 4 + 16,
        depth,
        tree_frames: depth.saturating_add(1),
        boundaries: 1,
    };
    let parser_cap = PreparedJsonParserCapacity {
        documents: 1,
        nodes_per_document: nodes,
        text_bytes_per_document: text_bytes,
        depth_per_document: depth,
    };
    let issue_cap = PreparedIssueMemoryCapacity {
        paths: PreparedJsonArrayCapacity {
            arrays: 4,
            elements: depth,
        },
        children: PreparedJsonArrayCapacity {
            arrays: 2,
            elements: 8,
        },
        text: PreparedJsonArrayCapacity {
            arrays: 4,
            elements: text_bytes,
        },
        match_lists: 1,
        matches_per_list: 4,
        records: 4,
    };
    let frame_layout = Layout::new::<usize>();
    let total_demand = json_writer_pool_demand(writer_cap, 1, frame_layout)
        .and_then(|d| d.checked_add(json_parser_pool_demand(parser_cap)?))
        .and_then(|d| d.checked_add(issue_memory_demand(issue_cap)?))
        .map_err(map_mem)?;
    let mem = prepare_single_partition_memory(
        alloc,
        REGION_EFFECT_JSON_PARSE,
        total_demand,
        MemoryPolicy::PreparedReuse,
    )?;
    let issues = prepare_issue_memory(&mem, REGION_EFFECT_JSON_PARSE, issue_cap).map_err(map_mem)?;
    let frames = mem
        .frames(REGION_EFFECT_JSON_PARSE, 1, frame_layout)
        .map_err(map_mem)?;
    let writers = Arc::new(
        PreparedJsonWriterPool::prepare(&mem, REGION_EFFECT_JSON_PARSE, writer_cap, frames)
            .map_err(map_mem)?
            .with_issue_memory(issues),
    );
    let parser =
        PreparedJsonParserPool::prepare(&mem, REGION_EFFECT_JSON_PARSE, parser_cap, writers)
            .map_err(map_mem)?;
    let sealed = mem.seal();
    let result = parser
        .parse(req.raw, policy)
        .map_err(|e| map_schema_issue(&e))
        .and_then(|doc| {
            let mut tlv = Vec::with_capacity(req.raw.len());
            encode_prepared_tlv(doc.root(), &mut tlv)?;
            drop(doc);
            Ok(tlv)
        });
    drop(parser);
    sealed.close();
    drop(sealed);
    result
}

/// Validate and canonically normalize an exact decimal via `effect::Decimal::parse`.
pub fn decimal_validate(text: &str) -> BridgeResult<String> {
    Decimal::parse(text)
        .map(|d| d.as_str().to_owned())
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid exact decimal syntax"))
}

/// Compare two arbitrary-precision JSON numbers via `effect::JsonExactNumber`.
pub fn exact_number_compare(a: &str, b: &str, max_digits: usize) -> BridgeResult<i32> {
    let limit = NonZeroUsize::new(max_digits)
        .ok_or((MandrillStatus::InvalidConfig, "max_digits must be > 0"))?;
    let na = JsonExactNumber::parse(a, limit).map_err(|e| map_schema_issue(&e))?;
    let nb = JsonExactNumber::parse(b, limit).map_err(|e| map_schema_issue(&e))?;
    Ok(match na.compare(&nb) {
        Ordering::Less => -1,
        Ordering::Equal => 0,
        Ordering::Greater => 1,
    })
}

/// Test exact decimal divisibility via `effect::JsonExactNumber::multiple_of`.
pub fn exact_number_multiple_of(
    val: &str,
    div: &str,
    max_digits: usize,
) -> BridgeResult<bool> {
    let limit = NonZeroUsize::new(max_digits)
        .ok_or((MandrillStatus::InvalidConfig, "max_digits must be > 0"))?;
    let nval = JsonExactNumber::parse(val, limit).map_err(|e| map_schema_issue(&e))?;
    let ndiv = JsonExactNumber::parse(div, limit).map_err(|e| map_schema_issue(&e))?;
    nval.multiple_of(&ndiv).map_err(|e| map_schema_issue(&e))
}

/// Evaluate a bounded `PikeVM` regex via `effect::CheckedPattern`.
pub fn pattern_matches(
    pattern: &str,
    text: &str,
    max_bytes: usize,
    max_depth: usize,
    max_steps: usize,
) -> BridgeResult<bool> {
    let compiled_bytes = NonZeroUsize::new(max_bytes)
        .ok_or((MandrillStatus::InvalidConfig, "pattern max_bytes must be > 0"))?;
    let syntax_depth = NonZeroUsize::new(max_depth)
        .ok_or((MandrillStatus::InvalidConfig, "pattern max_depth must be > 0"))?;
    let steps = NonZeroUsize::new(max_steps)
        .ok_or((MandrillStatus::InvalidConfig, "pattern max_steps must be > 0"))?;
    let compiled = CheckedPattern::new(
        pattern,
        PatternPolicy {
            compiled_bytes,
            syntax_depth,
            steps,
        },
    )
    .map_err(|e| map_schema_issue(&e))?;
    compiled.matches(text).map_err(|e| map_schema_issue(&e))
}

fn json_obj_str<'a>(obj: &'a JsonValue, key: &str) -> BridgeResult<&'a str> {
    obj.get(key)
        .and_then(JsonValue::as_str)
        .ok_or((MandrillStatus::InvalidArg, "missing required string field in schema spec"))
}

fn json_obj_usize(obj: &JsonValue, key: &str) -> BridgeResult<usize> {
    obj.get(key)
        .and_then(JsonValue::as_u64)
        .and_then(|v| usize::try_from(v).ok())
        .ok_or((MandrillStatus::InvalidArg, "missing required integer field in schema spec"))
}

fn build_object_schema_ast(spec: &JsonValue, depth: usize) -> BridgeResult<SchemaAst> {
    let unknown = match spec.get("unknown_fields").and_then(JsonValue::as_str) {
        None | Some("ignore") => UnknownFields::Ignore,
        Some("reject") => UnknownFields::Reject,
        Some(_) => return Err((MandrillStatus::InvalidArg, "invalid unknown_fields in schema spec")),
    };
    let props_arr = spec
        .get("properties")
        .and_then(JsonValue::as_array)
        .ok_or((MandrillStatus::InvalidArg, "object schema missing properties array"))?;
    let mut properties = Vec::with_capacity(props_arr.len());
    for prop in props_arr {
        let name = json_obj_str(prop, "name")?;
        let child_spec = prop
            .get("schema")
            .ok_or((MandrillStatus::InvalidArg, "object property missing schema"))?;
        let child_ast = build_schema_ast_from_json(child_spec, depth + 1)?;
        let required = prop
            .get("required")
            .and_then(JsonValue::as_bool)
            .unwrap_or(true);
        let default_val = prop.get("default").cloned().map(Arc::new);
        properties.push(
            SchemaProperty::new(name, child_ast, required, default_val)
                .map_err(|e| map_schema_issue(&e))?,
        );
    }
    SchemaAst::object(properties, unknown).map_err(|e| map_schema_issue(&e))
}

fn build_constrained_schema_ast(kind: &str, spec: &JsonValue) -> BridgeResult<Option<SchemaAst>> {
    match kind {
        "integer_range" => {
            let minimum = spec
                .get("minimum")
                .and_then(JsonValue::as_i64)
                .ok_or((MandrillStatus::InvalidArg, "integer_range missing minimum"))?;
            let maximum = spec
                .get("maximum")
                .and_then(JsonValue::as_i64)
                .ok_or((MandrillStatus::InvalidArg, "integer_range missing maximum"))?;
            Ok(Some(SchemaAst::new(SchemaShape::IntegerRange {
                source: SchemaAst::primitive(PrimitiveShape::Integer),
                minimum,
                maximum,
            })))
        }
        "unsigned_range" => {
            let minimum = spec
                .get("minimum")
                .and_then(JsonValue::as_u64)
                .ok_or((MandrillStatus::InvalidArg, "unsigned_range missing minimum"))?;
            let maximum = spec
                .get("maximum")
                .and_then(JsonValue::as_u64)
                .ok_or((MandrillStatus::InvalidArg, "unsigned_range missing maximum"))?;
            Ok(Some(SchemaAst::new(SchemaShape::UnsignedRange {
                source: SchemaAst::primitive(PrimitiveShape::Integer),
                minimum,
                maximum,
            })))
        }
        "string_length" => {
            let minimum = json_obj_usize(spec, "minimum")?;
            let maximum = json_obj_usize(spec, "maximum")?;
            let unit = match spec.get("unit").and_then(JsonValue::as_str) {
                None | Some("scalars") => StringLengthUnit::UnicodeScalars,
                Some("utf8_bytes") => StringLengthUnit::Utf8Bytes,
                Some("graphemes") => StringLengthUnit::Graphemes,
                Some(_) => return Err((MandrillStatus::InvalidArg, "invalid string_length unit")),
            };
            Ok(Some(SchemaAst::new(SchemaShape::StringLength {
                source: SchemaAst::primitive(PrimitiveShape::String),
                minimum,
                maximum,
                unit,
            })))
        }
        "string_pattern" => {
            let text = Arc::<str>::from(json_obj_str(spec, "pattern")?);
            let pattern = match json_obj_str(spec, "mode")? {
                "prefix" => StringPattern::Prefix(text),
                "contains" => StringPattern::Contains(text),
                "suffix" => StringPattern::Suffix(text),
                "exact" => StringPattern::Exact(text),
                _ => return Err((MandrillStatus::InvalidArg, "invalid string_pattern mode")),
            };
            Ok(Some(SchemaAst::new(SchemaShape::StringPattern {
                source: SchemaAst::primitive(PrimitiveShape::String),
                pattern,
            })))
        }
        _ => Ok(None),
    }
}

fn build_composite_schema_ast(
    kind: &str,
    spec: &JsonValue,
    depth: usize,
) -> BridgeResult<SchemaAst> {
    if let Some(constrained) = build_constrained_schema_ast(kind, spec)? {
        return Ok(constrained);
    }
    match kind {
        "literal" => {
            let val = spec
                .get("value")
                .ok_or((MandrillStatus::InvalidArg, "literal schema missing value"))?;
            Ok(SchemaAst::new(SchemaShape::Literal(Arc::new(val.clone()))))
        }
        "array" => {
            let item_spec = spec
                .get("items")
                .ok_or((MandrillStatus::InvalidArg, "array schema missing items"))?;
            let element = build_schema_ast_from_json(item_spec, depth + 1)?;
            let maximum = match spec.get("max_items") {
                Some(v) => {
                    let n = v
                        .as_u64()
                        .and_then(|u| usize::try_from(u).ok())
                        .and_then(NonZeroUsize::new)
                        .ok_or((MandrillStatus::InvalidArg, "array max_items must be > 0"))?;
                    Some(n)
                }
                None => None,
            };
            Ok(SchemaAst::new(SchemaShape::Sequence { element, maximum }))
        }
        "tuple" => {
            let arr = spec
                .get("items")
                .and_then(JsonValue::as_array)
                .ok_or((MandrillStatus::InvalidArg, "tuple schema missing items array"))?;
            let mut items = Vec::with_capacity(arr.len());
            for item in arr {
                items.push(build_schema_ast_from_json(item, depth + 1)?);
            }
            Ok(SchemaAst::new(SchemaShape::Tuple(items)))
        }
        "union" => {
            let arr = spec
                .get("variants")
                .and_then(JsonValue::as_array)
                .ok_or((MandrillStatus::InvalidArg, "union schema missing variants array"))?;
            let mut variants = Vec::with_capacity(arr.len());
            for item in arr {
                variants.push(build_schema_ast_from_json(item, depth + 1)?);
            }
            Ok(SchemaAst::new(SchemaShape::Union(variants)))
        }
        "object" => build_object_schema_ast(spec, depth),
        "recursive" => {
            let name = json_obj_str(spec, "name")?;
            let field = spec
                .get("field")
                .and_then(JsonValue::as_str)
                .unwrap_or("next")
                .to_owned();
            SchemaAst::recursive(name, |reference| {
                let next_prop = SchemaProperty::new(
                    field,
                    SchemaAst::new(SchemaShape::Reference(reference)),
                    false,
                    None,
                );
                let props = next_prop.into_iter().collect();
                SchemaShape::Object {
                    properties: props,
                    unknown_fields: UnknownFields::Reject,
                }
            })
            .map_err(|e| map_schema_issue(&e))
        }
        _ => Err((MandrillStatus::InvalidArg, "unknown schema kind in spec")),
    }
}

/// Construct a `SchemaAst` from a structured JSON descriptor.
pub fn build_schema_ast_from_json(spec: &JsonValue, depth: usize) -> BridgeResult<SchemaAst> {
    if depth > 64 {
        return Err((MandrillStatus::MemoryUnderbudget, "schema spec nesting exceeded"));
    }
    let kind = json_obj_str(spec, "kind")?;
    let mut ast = match kind {
        "any" => SchemaAst::primitive(PrimitiveShape::Any),
        "null" => SchemaAst::primitive(PrimitiveShape::Null),
        "boolean" => SchemaAst::primitive(PrimitiveShape::Boolean),
        "string" => SchemaAst::primitive(PrimitiveShape::String),
        "integer" => SchemaAst::primitive(PrimitiveShape::Integer),
        "number" => SchemaAst::primitive(PrimitiveShape::Number),
        "binary" => SchemaAst::primitive(PrimitiveShape::Binary),
        "opaque" => SchemaAst::opaque(),
        _ => build_composite_schema_ast(kind, spec, depth)?,
    };
    if let Some(title) = spec.get("title").and_then(JsonValue::as_str) {
        ast = ast.annotate("title", title).map_err(|e| map_schema_issue(&e))?;
    }
    if let Some(desc) = spec.get("description").and_then(JsonValue::as_str) {
        ast = ast
            .annotate("description", desc)
            .map_err(|e| map_schema_issue(&e))?;
    }
    Ok(ast)
}

const fn map_representation_err(err: &RepresentationError) -> (MandrillStatus, &'static str) {
    match err {
        RepresentationError::DepthLimit => {
            (MandrillStatus::MemoryUnderbudget, "JSON Schema depth limit exceeded")
        }
        RepresentationError::NodeLimit => {
            (MandrillStatus::MemoryUnderbudget, "JSON Schema node limit exceeded")
        }
        RepresentationError::DefinitionLimit => {
            (MandrillStatus::MemoryUnderbudget, "JSON Schema defs limit exceeded")
        }
        RepresentationError::UnresolvedReference(_) => {
            (MandrillStatus::InvalidArg, "JSON Schema unresolved reference")
        }
        RepresentationError::ConflictingReference(_) => {
            (MandrillStatus::Conflict, "JSON Schema conflicting reference")
        }
        RepresentationError::InvalidRange => {
            (MandrillStatus::InvalidArg, "JSON Schema invalid range")
        }
        RepresentationError::InvalidDefinition => {
            (MandrillStatus::InvalidArg, "JSON Schema invalid definition")
        }
    }
}

/// Export Draft 2020-12 JSON Schema via `effect::export_json_schema` + `effect::JsonWriter::tree`.
pub fn schema_export_json_schema(
    kind_spec_json: &str,
    max_depth: usize,
    max_nodes: usize,
    max_defs: usize,
) -> BridgeResult<Vec<u8>> {
    let depth = NonZeroUsize::new(max_depth)
        .ok_or((MandrillStatus::InvalidConfig, "schema export max_depth must be > 0"))?;
    let nodes = NonZeroUsize::new(max_nodes)
        .ok_or((MandrillStatus::InvalidConfig, "schema export max_nodes must be > 0"))?;
    let definitions = NonZeroUsize::new(max_defs)
        .ok_or((MandrillStatus::InvalidConfig, "schema export max_defs must be > 0"))?;
    let spec_val = parse_json_value(kind_spec_json, 64)
        .map_err(|st| (st, "invalid JSON in schema spec"))?;
    let ast = build_schema_ast_from_json(&spec_val, 1)?;
    let doc = export_json_schema(
        &ast,
        RepresentationLimits {
            depth,
            nodes,
            definitions,
        },
    )
    .map_err(|e| map_representation_err(&e))?;
    let out_cap = max_nodes.saturating_mul(256).saturating_add(2048);
    let out_depth = max_depth.saturating_add(16);
    write_json_value_bytes(doc.value(), out_cap, out_depth)
}

// ===========================================================================
// 5. `effect::encoding` (`encode_frame_into`, `FrameDecoder`, `NdjsonDecoder`, `SchemaBinary`)
// ===========================================================================

fn pack_byte_frames(frames: &[Vec<u8>]) -> BridgeResult<Vec<u8>> {
    let count = u32::try_from(frames.len())
        .map_err(|_| (MandrillStatus::MemoryUnderbudget, "frame count exceeds u32"))?;
    let total_payload: usize = frames.iter().map(Vec::len).sum();
    let mut out = Vec::with_capacity(
        4usize
            .saturating_add(frames.len().saturating_mul(4))
            .saturating_add(total_payload),
    );
    out.extend_from_slice(&count.to_le_bytes());
    for frame in frames {
        let len = u32::try_from(frame.len())
            .map_err(|_| (MandrillStatus::MemoryUnderbudget, "frame length exceeds u32"))?;
        out.extend_from_slice(&len.to_le_bytes());
        out.extend_from_slice(frame);
    }
    Ok(out)
}

const fn map_frame_err(err: FrameError) -> (MandrillStatus, &'static str) {
    match err {
        FrameError::PayloadTooLarge { .. } => {
            (MandrillStatus::MemoryUnderbudget, "frame payload exceeds max_payload")
        }
        FrameError::UnsupportedVersion(_) => {
            (MandrillStatus::ProtocolError, "unsupported frame version")
        }
        FrameError::LengthOverflow | FrameError::InternalBounds => {
            (MandrillStatus::ProtocolError, "frame length overflow")
        }
        FrameError::Truncated { .. } => (MandrillStatus::ProtocolError, "truncated frame"),
    }
}

/// Encode one length-prefixed frame via regional `Buffer` + `effect::encoding::encode_frame_into`.
pub fn frame_encode(
    alloc: RegionAllocator<'static>,
    payload: &[u8],
    max_payload: usize,
) -> BridgeResult<Vec<u8>> {
    let maximum_payload = NonZeroUsize::new(max_payload)
        .ok_or((MandrillStatus::InvalidConfig, "frame max_payload must be > 0"))?;
    let buf_cap = FRAME_HEADER_LENGTH
        .checked_add(payload.len())
        .ok_or((MandrillStatus::InvalidArg, "frame length overflow"))?;
    let demand = demand_from_storage_bytes(Bytes::new(buf_cap.max(1)), 1, BASE_ALIGNMENT)
        .map_err(|e| (map_memory_status(e), "frame demand overflow"))?;
    let mem = prepare_single_partition_memory(
        alloc,
        REGION_EFFECT_FRAME,
        demand,
        MemoryPolicy::BoundedAllocation,
    )?;
    let mut buf = mem
        .buffer(REGION_EFFECT_FRAME, Bytes::new(buf_cap))
        .map_err(|e| (map_memory_status(e), "frame regional buffer refused"))?;
    let sealed = mem.seal();
    let res = encode_frame_into(payload, &mut buf, FramePolicy { maximum_payload })
        .map(|()| buf.as_slice().to_vec())
        .map_err(|e| match e {
            PreparedFrameError::Framing(fe) => map_frame_err(fe),
            PreparedFrameError::Memory(me) => (map_memory_status(me), "frame buffer refused"),
        });
    drop(buf);
    sealed.close();
    drop(sealed);
    res
}

/// Decode one or more length-prefixed frames via `effect::encoding::FrameDecoder`.
pub fn frame_decode(bytes: &[u8], max_payload: usize) -> BridgeResult<Vec<u8>> {
    let maximum_payload = NonZeroUsize::new(max_payload)
        .ok_or((MandrillStatus::InvalidConfig, "frame max_payload must be > 0"))?;
    let mut decoder = FrameDecoder::new(FramePolicy { maximum_payload });
    let frames = decoder.push(bytes).map_err(|f| map_frame_err(f.error))?;
    decoder.finish().map_err(map_frame_err)?;
    pack_byte_frames(&frames)
}

const fn map_ndjson_err(err: NdjsonError) -> (MandrillStatus, &'static str) {
    match err {
        NdjsonError::LineTooLong { .. } => {
            (MandrillStatus::MemoryUnderbudget, "NDJSON line exceeds max_line")
        }
        NdjsonError::LengthOverflow | NdjsonError::InternalBounds => {
            (MandrillStatus::ProtocolError, "NDJSON length overflow")
        }
        NdjsonError::BlankLine => (MandrillStatus::ProtocolError, "NDJSON blank line rejected"),
        NdjsonError::InvalidCarriageReturn => {
            (MandrillStatus::ProtocolError, "NDJSON invalid carriage return")
        }
        NdjsonError::TruncatedLine => {
            (MandrillStatus::ProtocolError, "NDJSON truncated final line")
        }
    }
}

/// Decode NDJSON records via `effect::encoding::NdjsonDecoder` with explicit flag policies.
pub fn ndjson_decode(bytes: &[u8], max_line: usize, flags: u32) -> BridgeResult<Vec<u8>> {
    if (flags & !0x7) != 0 {
        return Err((MandrillStatus::InvalidArg, "unknown NDJSON policy flag bits"));
    }
    let maximum_line = NonZeroUsize::new(max_line)
        .ok_or((MandrillStatus::InvalidConfig, "NDJSON max_line must be > 0"))?;
    let policy = NdjsonPolicy {
        maximum_line,
        newline: if (flags & 0x1) != 0 {
            NewlinePolicy::AcceptCrLf
        } else {
            NewlinePolicy::Lf
        },
        blank: if (flags & 0x2) != 0 {
            BlankLinePolicy::Skip
        } else {
            BlankLinePolicy::Reject
        },
        final_line: if (flags & 0x4) != 0 {
            FinalLinePolicy::AcceptEof
        } else {
            FinalLinePolicy::RequireNewline
        },
    };
    let mut decoder = NdjsonDecoder::new(policy);
    let mut lines = decoder.push(bytes).map_err(|f| map_ndjson_err(f.error))?;
    if let Some(last) = decoder.finish().map_err(map_ndjson_err)? {
        lines.push(last);
    }
    pack_byte_frames(&lines)
}

/// Validated parameters for `effect::encoding::SchemaBinary` operations.
pub struct SchemaBinaryRequest<'a> {
    pub schema_spec_json: &'a str,
    pub schema_name: &'a str,
    pub schema_version: u64,
    pub payload: &'a [u8],
    pub max_bytes: usize,
}

const fn map_binary_err(err: &BinaryError) -> (MandrillStatus, &'static str) {
    match err {
        BinaryError::EmptySchemaName
        | BinaryError::UnsupportedOpaque
        | BinaryError::UnsupportedGraphemeLength
        | BinaryError::UnresolvedReference => {
            (MandrillStatus::InvalidArg, "SchemaBinary invalid schema definition")
        }
        BinaryError::LimitExceeded(_) => {
            (MandrillStatus::MemoryUnderbudget, "SchemaBinary limit exceeded")
        }
        BinaryError::Memory(m) => (map_memory_status(*m), "SchemaBinary memory error"),
        BinaryError::Schema(issue) => map_schema_issue(issue),
        BinaryError::UnsupportedFormat(_)
        | BinaryError::SchemaNameMismatch
        | BinaryError::SchemaVersionMismatch { .. }
        | BinaryError::CodecSchemaMismatch
        | BinaryError::InvalidTag(_)
        | BinaryError::InvalidUnionIndex(_)
        | BinaryError::InvalidUtf8
        | BinaryError::InvalidNumber
        | BinaryError::DuplicateKey(_)
        | BinaryError::PreparedDuplicateKey(_)
        | BinaryError::Truncated { .. }
        | BinaryError::TrailingBytes { .. }
        | BinaryError::LengthOverflow
        | BinaryError::NoUnionVariant(_)
        | BinaryError::PreparedNoUnionVariant(_) => {
            (MandrillStatus::ProtocolError, "SchemaBinary wire protocol error")
        }
    }
}

fn build_schema_binary(req: &SchemaBinaryRequest<'_>) -> BridgeResult<SchemaBinary> {
    let version = NonZeroU64::new(req.schema_version)
        .ok_or((MandrillStatus::InvalidConfig, "schema_version must be > 0"))?;
    let bytes = NonZeroUsize::new(req.max_bytes)
        .ok_or((MandrillStatus::InvalidConfig, "SchemaBinary max_bytes must be > 0"))?;
    let spec_val = parse_json_value(req.schema_spec_json, 64)
        .map_err(|st| (st, "invalid JSON in SchemaBinary spec"))?;
    let ast = build_schema_ast_from_json(&spec_val, 1)?;
    let identity = BinaryIdentity::new(req.schema_name, version)
        .map_err(|e| map_binary_err(&e))?;
    let depth = NonZeroUsize::MIN.saturating_add(63);
    let nodes = NonZeroUsize::new(req.max_bytes.saturating_add(64))
        .ok_or((MandrillStatus::InvalidConfig, "SchemaBinary nodes overflow"))?;
    let steps = NonZeroUsize::new(req.max_bytes.saturating_mul(4).saturating_add(256))
        .ok_or((MandrillStatus::InvalidConfig, "SchemaBinary steps overflow"))?;
    let limits = BinaryLimits {
        bytes,
        depth,
        nodes,
        collection: nodes,
        steps,
    };
    Ok(SchemaBinary::new(ast, identity, limits))
}

/// Encode JSON according to `SchemaBinary`.
pub fn schema_binary_encode(req: &SchemaBinaryRequest<'_>) -> BridgeResult<Vec<u8>> {
    let binary = build_schema_binary(req)?;
    let json_str = core::str::from_utf8(req.payload)
        .map_err(|_| (MandrillStatus::InvalidArg, "SchemaBinary input JSON must be UTF-8"))?;
    let val = parse_json_value(json_str, 64)
        .map_err(|st| (st, "invalid input JSON for SchemaBinary"))?;
    binary.encode_json(&val).map_err(|e| map_binary_err(&e))
}

/// Decode `SchemaBinary` bytes into canonical JSON strictly via `effect::JsonWriter::tree`.
pub fn schema_binary_decode(req: &SchemaBinaryRequest<'_>) -> BridgeResult<Vec<u8>> {
    let binary = build_schema_binary(req)?;
    let val = binary
        .decode_json(req.payload)
        .map_err(|e| map_binary_err(&e))?;
    let out_cap = req.max_bytes.saturating_mul(4).saturating_add(1024);
    write_json_value_bytes(&val, out_cap, 64)
}

/// Round-trip JSON -> `SchemaBinary` -> JSON strictly via `SchemaBinary` + `JsonWriter::tree`.
pub fn schema_binary_roundtrip(req: &SchemaBinaryRequest<'_>) -> BridgeResult<Vec<u8>> {
    let binary = build_schema_binary(req)?;
    let json_str = core::str::from_utf8(req.payload)
        .map_err(|_| (MandrillStatus::InvalidArg, "SchemaBinary input JSON must be UTF-8"))?;
    let val = parse_json_value(json_str, 64)
        .map_err(|st| (st, "invalid input JSON for SchemaBinary"))?;
    let encoded = binary.encode_json(&val).map_err(|e| map_binary_err(&e))?;
    let decoded = binary.decode_json(&encoded).map_err(|e| map_binary_err(&e))?;
    let out_cap = req.max_bytes.saturating_mul(4).saturating_add(1024);
    write_json_value_bytes(&decoded, out_cap, 64)
}

// ===========================================================================
// 6. `effect::primary_key` (`PreparedKeyPool` + `StableKey`)
// ===========================================================================

macro_rules! define_key_domains {
    ($($name:ident => $tag:literal),* $(,)?) => {
        $(
            struct $name;
            impl KeyDomain for $name {
                const TAG: &'static str = $tag;
            }
        )*
    };
}

define_key_domains! {
    DomainMandrill => "mandrill",
    DomainApp => "app",
    DomainCache => "cache",
    DomainSession => "session",
    DomainEntity => "entity",
    DomainWorkflow => "workflow",
    DomainEvent => "event",
    DomainRpc => "rpc",
    DomainQueue => "queue",
    DomainCluster => "cluster",
    DomainCms => "cms",
    DomainSql => "sql",
    DomainIdentity => "identity",
    DomainWeb => "web",
    DomainTest => "test",
    DomainOrders => "orders",
    DomainUsers => "users",
    DomainCustom => "mandrill.custom",
}

const fn map_key_err(err: KeyError) -> (MandrillStatus, &'static str) {
    match err {
        KeyError::EmptyDomain => (MandrillStatus::InvalidArg, "primary key domain is empty"),
        KeyError::EmptyNamespace => (MandrillStatus::InvalidArg, "primary key namespace is empty"),
        KeyError::LengthOverflow => {
            (MandrillStatus::MemoryUnderbudget, "primary key length overflow")
        }
        KeyError::AllocationFailed => {
            (MandrillStatus::MemoryUnderbudget, "primary key allocation failed")
        }
        KeyError::WrongDomain => (MandrillStatus::InvalidArg, "primary key domain mismatch"),
        KeyError::Truncated
        | KeyError::UnsupportedVersion
        | KeyError::InvalidUtf8
        | KeyError::InvalidSegment
        | KeyError::TrailingBytes => {
            (MandrillStatus::ProtocolError, "invalid encoded primary key")
        }
    }
}

const fn map_prepared_key_err(err: PreparedKeyError) -> (MandrillStatus, &'static str) {
    match err {
        PreparedKeyError::Key(k) => map_key_err(k),
        PreparedKeyError::Memory(m) => (map_memory_status(m), "PreparedKeyPool memory refused"),
    }
}

fn encode_with_domain<D: KeyDomain>(
    alloc: RegionAllocator<'static>,
    namespace: &str,
    segments: &[KeySegmentRef<'_>],
) -> BridgeResult<Vec<u8>> {
    let ns = KeyNamespace::<D>::new(namespace).map_err(map_key_err)?;
    let mut est = 1usize
        .saturating_add(8 + D::TAG.len())
        .saturating_add(8 + namespace.len())
        .saturating_add(8);
    for seg in segments {
        let len = match seg {
            KeySegmentRef::Text(t) => t.len(),
            KeySegmentRef::Binary(b) => b.len(),
            KeySegmentRef::Unsigned(_) => 8,
        };
        est = est.saturating_add(9).saturating_add(len);
    }
    let map_mem = |e| (map_memory_status(e), "PreparedKeyPool memory refused");
    let raw = PreparedKeyPool::storage_bytes(NonZeroUsize::MIN, Bytes::new(est.max(64)))
        .map_err(map_mem)?;
    let demand = demand_from_storage_bytes(raw, 2, BASE_ALIGNMENT).map_err(map_mem)?;
    let mem = prepare_single_partition_memory(
        alloc,
        REGION_EFFECT_KEYS,
        demand,
        MemoryPolicy::BoundedAllocation,
    )?;
    let pool =
        PreparedKeyPool::prepare(&mem, REGION_EFFECT_KEYS, NonZeroUsize::MIN, Bytes::new(est.max(64)))
            .map_err(map_mem)?;
    let sealed = mem.seal();
    let res = pool
        .encode(&ns, segments)
        .map(|k| k.as_bytes().to_vec())
        .map_err(map_prepared_key_err);
    drop(pool);
    sealed.close();
    drop(sealed);
    res
}

fn validate_custom_domain_tag(encoded: &[u8], expected_tag: &str) -> BridgeResult<()> {
    let _ = StableKey::<DomainCustom>::from_encoded(Arc::from(encoded)).map_err(map_key_err)?;
    // Skip version (1), domain (8 + len), namespace (8 + len), seg_count (8), seg0 kind (1), seg0 len (8).
    let read_u64 = |pos: usize| -> BridgeResult<usize> {
        let slice = encoded
            .get(pos..pos.saturating_add(8))
            .ok_or((MandrillStatus::ProtocolError, "truncated primary key"))?;
        let arr: [u8; 8] = slice
            .try_into()
            .map_err(|_| (MandrillStatus::ProtocolError, "truncated primary key word"))?;
        usize::try_from(u64::from_be_bytes(arr))
            .map_err(|_| (MandrillStatus::ProtocolError, "primary key length overflow"))
    };
    let mut pos = 1usize;
    let dom_len = read_u64(pos)?;
    pos = pos.saturating_add(8).saturating_add(dom_len);
    let ns_len = read_u64(pos)?;
    pos = pos.saturating_add(8).saturating_add(ns_len);
    let seg_count = read_u64(pos)?;
    pos = pos.saturating_add(8);
    if seg_count == 0 {
        return Err((MandrillStatus::InvalidArg, "primary key domain mismatch"));
    }
    let seg0_kind = encoded.get(pos).copied();
    pos = pos.saturating_add(1);
    let seg0_len = read_u64(pos)?;
    pos = pos.saturating_add(8);
    let seg0 = encoded
        .get(pos..pos.saturating_add(seg0_len))
        .ok_or((MandrillStatus::ProtocolError, "truncated primary key"))?;
    if seg0_kind == Some(1) && seg0 == expected_tag.as_bytes() {
        Ok(())
    } else {
        Err((MandrillStatus::InvalidArg, "primary key domain mismatch"))
    }
}

/// Encode a canonical stable key via regional `PreparedKeyPool` / `StableKey`.
pub fn primary_key_encode(
    alloc: RegionAllocator<'static>,
    domain_tag: &str,
    namespace: &str,
    segments: &[KeySegmentRef<'_>],
) -> BridgeResult<Vec<u8>> {
    if domain_tag.trim().is_empty() {
        return Err((MandrillStatus::InvalidArg, "primary key domain is empty"));
    }
    match domain_tag {
        "mandrill" => encode_with_domain::<DomainMandrill>(alloc, namespace, segments),
        "app" => encode_with_domain::<DomainApp>(alloc, namespace, segments),
        "cache" => encode_with_domain::<DomainCache>(alloc, namespace, segments),
        "session" => encode_with_domain::<DomainSession>(alloc, namespace, segments),
        "entity" => encode_with_domain::<DomainEntity>(alloc, namespace, segments),
        "workflow" => encode_with_domain::<DomainWorkflow>(alloc, namespace, segments),
        "event" => encode_with_domain::<DomainEvent>(alloc, namespace, segments),
        "rpc" => encode_with_domain::<DomainRpc>(alloc, namespace, segments),
        "queue" => encode_with_domain::<DomainQueue>(alloc, namespace, segments),
        "cluster" => encode_with_domain::<DomainCluster>(alloc, namespace, segments),
        "cms" => encode_with_domain::<DomainCms>(alloc, namespace, segments),
        "sql" => encode_with_domain::<DomainSql>(alloc, namespace, segments),
        "identity" => encode_with_domain::<DomainIdentity>(alloc, namespace, segments),
        "web" => encode_with_domain::<DomainWeb>(alloc, namespace, segments),
        "test" => encode_with_domain::<DomainTest>(alloc, namespace, segments),
        "orders" => encode_with_domain::<DomainOrders>(alloc, namespace, segments),
        "users" => encode_with_domain::<DomainUsers>(alloc, namespace, segments),
        other => {
            let mut prefixed = Vec::with_capacity(segments.len().saturating_add(1));
            prefixed.push(KeySegmentRef::Text(other));
            prefixed.extend_from_slice(segments);
            encode_with_domain::<DomainCustom>(alloc, namespace, &prefixed)
        }
    }
}

/// Validate canonical stable-key bytes against `domain_tag` via `StableKey::from_encoded`.
pub fn primary_key_validate(domain_tag: &str, encoded: &[u8]) -> BridgeResult<()> {
    if domain_tag.trim().is_empty() {
        return Err((MandrillStatus::InvalidArg, "primary key domain is empty"));
    }
    let bytes: Arc<[u8]> = Arc::from(encoded);
    match domain_tag {
        "mandrill" => StableKey::<DomainMandrill>::from_encoded(bytes).map(|_| ()),
        "app" => StableKey::<DomainApp>::from_encoded(bytes).map(|_| ()),
        "cache" => StableKey::<DomainCache>::from_encoded(bytes).map(|_| ()),
        "session" => StableKey::<DomainSession>::from_encoded(bytes).map(|_| ()),
        "entity" => StableKey::<DomainEntity>::from_encoded(bytes).map(|_| ()),
        "workflow" => StableKey::<DomainWorkflow>::from_encoded(bytes).map(|_| ()),
        "event" => StableKey::<DomainEvent>::from_encoded(bytes).map(|_| ()),
        "rpc" => StableKey::<DomainRpc>::from_encoded(bytes).map(|_| ()),
        "queue" => StableKey::<DomainQueue>::from_encoded(bytes).map(|_| ()),
        "cluster" => StableKey::<DomainCluster>::from_encoded(bytes).map(|_| ()),
        "cms" => StableKey::<DomainCms>::from_encoded(bytes).map(|_| ()),
        "sql" => StableKey::<DomainSql>::from_encoded(bytes).map(|_| ()),
        "identity" => StableKey::<DomainIdentity>::from_encoded(bytes).map(|_| ()),
        "web" => StableKey::<DomainWeb>::from_encoded(bytes).map(|_| ()),
        "test" => StableKey::<DomainTest>::from_encoded(bytes).map(|_| ()),
        "orders" => StableKey::<DomainOrders>::from_encoded(bytes).map(|_| ()),
        "users" => StableKey::<DomainUsers>::from_encoded(bytes).map(|_| ()),
        other => return validate_custom_domain_tag(encoded, other),
    }
    .map_err(map_key_err)
}
