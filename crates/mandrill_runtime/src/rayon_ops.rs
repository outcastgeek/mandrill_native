//! Thin C-ABI exports for `crates/effect_rayon` (`RayonCpu` regional parallel CPU pool).
//!
//! Dispatches strictly via `effect_try_cpu!` directly on `OpEnv` (using `MandrillRuntimeEnv`'s
//! `HasCpuExecutor`), delegates SHA-256 to `effect_server_web::security::compute_strong_etag`,
//! and uses `effect_server_web::native::zstd` (pinned `with-rust-allocator` for `ProgramAllocator`).

use crate::abi::{MandrillEvent, MandrillEventKind, MandrillRayonJobKind, MandrillStatus};
use crate::ffi::{BridgeResult, map_memory_status};
use crate::memory::{BASE_ALIGNMENT, REGION_RAYON, prepare_subregion_exact_bytes};
use crate::runtime::{
    MandrillRuntimeEnv, MandrillRuntimeInner, OpEnv, status_name, u64_to_i64_sat, usize_to_i64_sat,
};
use crate::tokio_ops::{await_with_prepared_timeout, map_clock_err};
use effect::memory::{FramePool, MemoryError, MemoryPolicy, PreparedMemory, RegionId};
use effect::prepared_provider::{
    PreparedCancellation, PreparedDiagnosticLease, PreparedReceipt, ProviderBudget,
    ProviderDiagnostic, ProviderDiagnosticSinkLease, ProviderDiagnosticSite, ProviderNativeEnvelope,
    ProviderRefusal, ProviderSettlement, ProviderStartupError, ProviderWorkingSet,
};
use effect::{Cancellation, Effect, Exit, LogLevel, effect_future, effect_try_cpu, effect_try_future};
use effect_rayon::RayonCpu;
use effect_server::native::http::HeaderValue;
use effect_server::partition_demand::frame_pool_demand;
use effect_server_web::native::zstd;
use effect_server_web::native::zstd::zstd_safe::{
    CONTENTSIZE_ERROR, CONTENTSIZE_UNKNOWN, get_frame_content_size,
};
use effect_server_web::security::compute_strong_etag;
use effect_tracing::SinkFieldValue;
use std::alloc::Layout;
use std::convert::Infallible;
use std::io::Read as _;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

const MIN_ZSTD_LEVEL: i32 = -7;
const MAX_ZSTD_LEVEL: i32 = 22;

const REGION_PREPARED_RAYON: RegionId = RegionId::named("mandrill.prepared.rayon");

struct PreparedWork;

// SAFETY: Zero-sized working set carrying zero native heap allocations.
unsafe impl ProviderWorkingSet for PreparedWork {
    const CONTRACT: &'static str = "mandrill regional prepared cpu worker";
}

/// Per-runtime atomic diagnostic counters for `RayonCpu::prepare` side-channel leases
/// (stored inside `MandrillRuntimeEnv`, zero process-global statics).
pub struct RayonDiagnosticCounters {
    notification: AtomicU64,
    worker_retirement: AtomicU64,
    execution_retirement: AtomicU64,
}

impl RayonDiagnosticCounters {
    #[must_use]
    pub(crate) const fn new() -> Self {
        Self {
            notification: AtomicU64::new(0),
            worker_retirement: AtomicU64::new(0),
            execution_retirement: AtomicU64::new(0),
        }
    }

    fn snapshot(&self) -> (u64, u64, u64) {
        (
            self.notification.load(Ordering::Acquire),
            self.worker_retirement.load(Ordering::Acquire),
            self.execution_retirement.load(Ordering::Acquire),
        )
    }

    fn total(&self) -> u64 {
        let (n, w, e) = self.snapshot();
        n.saturating_add(w).saturating_add(e)
    }
}

struct RegionalDiagSink(Arc<RayonDiagnosticCounters>);

// SAFETY: Regional diagnostic sink lease carrying a per-runtime `Arc<RayonDiagnosticCounters>`
// with non-empty contract identity and zero external allocations on `deliver`; increments
// per-runtime atomic counters by diagnostic site without panicking or formatting.
unsafe impl ProviderDiagnosticSinkLease for RegionalDiagSink {
    const CONTRACT: &'static str = "mandrill regional prepared cpu diagnostic sink";

    fn deliver(self, event: ProviderDiagnostic) {
        let counter = match event.site {
            ProviderDiagnosticSite::Notification => &self.0.notification,
            ProviderDiagnosticSite::WorkerRetirement => &self.0.worker_retirement,
            ProviderDiagnosticSite::ExecutionRetirement => &self.0.execution_retirement,
        };
        counter.fetch_add(1, Ordering::Release);
        drop(event.payload);
    }
}

const fn map_provider_refusal(err: ProviderRefusal) -> (MandrillStatus, &'static str) {
    match err {
        ProviderRefusal::Closed => (MandrillStatus::Closed, "prepared provider closed"),
        ProviderRefusal::Memory(m) => (map_memory_status(m), "prepared provider memory refused"),
        ProviderRefusal::InvalidEnvelope => {
            (MandrillStatus::InvalidConfig, "invalid prepared provider envelope")
        }
        ProviderRefusal::InsufficientWorkers => {
            (MandrillStatus::InvalidConfig, "prepared provider insufficient workers")
        }
    }
}

const fn map_startup_err(err: &ProviderStartupError) -> (MandrillStatus, &'static str) {
    match err {
        ProviderStartupError::Reservation(r) | ProviderStartupError::DuringStartup(r, _) => {
            map_provider_refusal(*r)
        }
        ProviderStartupError::Thread(_, _) => (
            MandrillStatus::InternalDefect,
            "prepared provider thread spawn failed",
        ),
        ProviderStartupError::Context(_, _) => (
            MandrillStatus::InternalDefect,
            "prepared provider worker context panicked",
        ),
        ProviderStartupError::WorkerStartupLost(_) => (
            MandrillStatus::InternalDefect,
            "prepared provider worker exited before startup completed",
        ),
    }
}

fn reserve_diag_budget(
    pool: &FramePool<'static>,
    counters: &Arc<RayonDiagnosticCounters>,
) -> Result<ProviderBudget<PreparedWork>, MemoryError> {
    let mk = || -> Result<PreparedDiagnosticLease, MemoryError> {
        let res = pool.reserve::<RegionalDiagSink>()?;
        PreparedDiagnosticLease::new(res, RegionalDiagSink(Arc::clone(counters)))
            .map_err(|_| MemoryError::NoSlot)
    };
    Ok(ProviderBudget {
        working_set: PreparedWork,
        notification: mk()?,
        worker_retirement: mk()?,
        execution_retirement: mk()?,
    })
}

fn prepare_diag_pool(
    memory: &PreparedMemory<'static>,
    region: RegionId,
    slots: usize,
) -> Result<FramePool<'static>, MemoryError> {
    memory.frames(region, slots, Layout::new::<RegionalDiagSink>())
}

/// Report configured worker count of `RayonCpu` (`0` when Rayon is disabled).
#[must_use]
pub fn worker_count(rt: &MandrillRuntimeInner) -> usize {
    rt.env.rayon_cpu.as_ref().map_or(0, RayonCpu::worker_count)
}

/// Report currently active jobs admitted to `RayonCpu` (`0` when Rayon is disabled).
#[must_use]
pub fn active(rt: &MandrillRuntimeInner) -> usize {
    rt.env.rayon_cpu.as_ref().map_or(0, RayonCpu::active)
}

fn require_rayon_enabled(rt: &MandrillRuntimeInner) -> BridgeResult<()> {
    if rt.env.rayon_cpu.as_ref().is_none() {
        return Err((
            MandrillStatus::SubsystemDisabled,
            "Rayon subsystem disabled (rayon_workers == 0)",
        ));
    }
    Ok(())
}

fn validate_zstd_level(level: i32) -> BridgeResult<()> {
    if !(MIN_ZSTD_LEVEL..=MAX_ZSTD_LEVEL).contains(&level) {
        return Err((
            MandrillStatus::InvalidArg,
            "zstd compression level must be in -7..=22",
        ));
    }
    Ok(())
}

struct SingleHeader(Option<HeaderValue>);

impl Extend<HeaderValue> for SingleHeader {
    fn extend<T: IntoIterator<Item = HeaderValue>>(&mut self, iter: T) {
        if self.0.is_none() {
            self.0 = iter.into_iter().next();
        }
    }
}

/// Compute raw 32-byte SHA-256 digest via `effect_server_web::security::compute_strong_etag`.
pub fn sha256_digest(bytes: &[u8]) -> Result<[u8; 32], MandrillStatus> {
    use effect_server::native::headers::Header;
    let etag = compute_strong_etag(bytes).map_err(|_| MandrillStatus::InternalDefect)?;
    let mut encoded = SingleHeader(None);
    etag.encode(&mut encoded);
    let raw = encoded
        .0
        .as_ref()
        .and_then(|v| v.to_str().ok())
        .ok_or(MandrillStatus::InternalDefect)?;
    let hex = raw.trim_start_matches("W/").trim_matches('"');
    let hex_bytes = hex.as_bytes();
    if hex_bytes.len() != 64 {
        return Err(MandrillStatus::InternalDefect);
    }
    let hex_nibble = |b: u8| -> Result<u8, MandrillStatus> {
        match b {
            b'0'..=b'9' => Ok(b - b'0'),
            b'a'..=b'f' => Ok(b - b'a' + 10),
            b'A'..=b'F' => Ok(b - b'A' + 10),
            _ => Err(MandrillStatus::InternalDefect),
        }
    };
    let mut out = [0_u8; 32];
    for (idx, dst) in out.iter_mut().enumerate() {
        let hi = hex_nibble(*hex_bytes.get(idx * 2).ok_or(MandrillStatus::InternalDefect)?)?;
        let lo = hex_nibble(*hex_bytes.get(idx * 2 + 1).ok_or(MandrillStatus::InternalDefect)?)?;
        *dst = (hi << 4) | lo;
    }
    Ok(out)
}

fn zstd_compress_with_optional_dict(
    input: &[u8],
    level: i32,
    dict: &[u8],
) -> Result<Vec<u8>, MandrillStatus> {
    if !(MIN_ZSTD_LEVEL..=MAX_ZSTD_LEVEL).contains(&level) {
        return Err(MandrillStatus::InvalidArg);
    }
    if dict.is_empty() {
        zstd::bulk::compress(input, level).map_err(|_| MandrillStatus::ProtocolError)
    } else {
        let mut compressor = zstd::bulk::Compressor::with_dictionary(level, dict)
            .map_err(|_| MandrillStatus::ProtocolError)?;
        compressor
            .compress(input)
            .map_err(|_| MandrillStatus::ProtocolError)
    }
}

fn zstd_decompress_bounded(
    input: &[u8],
    max_output_bytes: usize,
    dict: &[u8],
) -> Result<Vec<u8>, MandrillStatus> {
    if input.is_empty() || max_output_bytes == 0 {
        return Err(MandrillStatus::ProtocolError);
    }
    let declared = get_frame_content_size(input).map_err(|_| MandrillStatus::ProtocolError)?;
    let bound = match declared {
        None | Some(CONTENTSIZE_UNKNOWN) => max_output_bytes,
        Some(CONTENTSIZE_ERROR) => return Err(MandrillStatus::ProtocolError),
        Some(size) => {
            let sz = usize::try_from(size).map_err(|_| MandrillStatus::MemoryUnderbudget)?;
            if sz > max_output_bytes {
                return Err(MandrillStatus::MemoryUnderbudget);
            }
            sz
        }
    };
    let mut decoder = if dict.is_empty() {
        zstd::stream::read::Decoder::with_buffer(input)
    } else {
        zstd::stream::read::Decoder::with_dictionary(input, dict)
    }
    .map_err(|_| MandrillStatus::ProtocolError)?;
    let mut out = if bound <= 64 * 1024 {
        Vec::with_capacity(bound)
    } else {
        Vec::new()
    };
    let mut chunk = [0_u8; 8192];
    loop {
        let n = decoder
            .read(&mut chunk)
            .map_err(|_| MandrillStatus::ProtocolError)?;
        if n == 0 {
            break;
        }
        if out.len().saturating_add(n) > max_output_bytes {
            return Err(MandrillStatus::MemoryUnderbudget);
        }
        if let Some(slice) = chunk.get(..n) {
            out.extend_from_slice(slice);
        }
    }
    Ok(out)
}

enum RayonOutput {
    Digest([u8; 32]),
    Bytes(Vec<u8>),
}

impl RayonOutput {
    const fn as_slice(&self) -> &[u8] {
        match self {
            Self::Digest(digest) => digest.as_slice(),
            Self::Bytes(bytes) => bytes.as_slice(),
        }
    }
}

fn run_single_cpu_job(
    kind: MandrillRayonJobKind,
    input: &[u8],
    max_output_bytes: usize,
    cancel: &Cancellation,
) -> Result<RayonOutput, MandrillStatus> {
    if cancel.is_requested() {
        return Err(MandrillStatus::Cancelled);
    }
    let result = match kind {
        MandrillRayonJobKind::Sha256 => Ok(RayonOutput::Digest(sha256_digest(input)?)),
        MandrillRayonJobKind::ZstdCompress => {
            zstd_compress_with_optional_dict(input, 3, &[]).map(RayonOutput::Bytes)
        }
        MandrillRayonJobKind::ZstdDecompress => {
            zstd_decompress_bounded(input, max_output_bytes, &[]).map(RayonOutput::Bytes)
        }
        MandrillRayonJobKind::ParallelHashBatch => Err(MandrillStatus::InvalidArg),
    }?;
    if cancel.is_requested() {
        return Err(MandrillStatus::Cancelled);
    }
    Ok(result)
}

fn build_rayon_event(
    env: &MandrillRuntimeEnv,
    op_id: u64,
    trace_id_hi: u64,
    trace_id_lo: u64,
    outcome: Result<Exit<RayonOutput, MandrillStatus>, MemoryError>,
) -> MandrillEvent {
    let mut event = match outcome {
        Ok(Exit::Success(output)) => match env.payloads.pin(output.as_slice()) {
            Ok((resource_id, payload_ptr, payload_len)) => MandrillEvent {
                kind: MandrillEventKind::RayonCpuComplete as u32,
                status: MandrillStatus::Ok.as_i32(),
                op_id,
                resource_id,
                payload_len,
                payload_ptr,
                ..MandrillEvent::empty()
            },
            Err(st) => MandrillEvent {
                kind: MandrillEventKind::RayonCpuComplete as u32,
                status: st.as_i32(),
                op_id,
                ..MandrillEvent::empty()
            },
        },
        Ok(Exit::Fail(st)) => MandrillEvent {
            kind: MandrillEventKind::RayonCpuComplete as u32,
            status: st.as_i32(),
            op_id,
            ..MandrillEvent::empty()
        },
        Ok(Exit::Interrupted) => MandrillEvent {
            kind: MandrillEventKind::RayonCpuComplete as u32,
            status: MandrillStatus::Cancelled.as_i32(),
            op_id,
            ..MandrillEvent::empty()
        },
        Ok(Exit::Die(_) | Exit::FinalizationFailed(_)) => {
            let active = env.rayon_cpu.as_ref().map_or(0, RayonCpu::active);
            let workers = env.rayon_cpu.as_ref().map_or(0, RayonCpu::worker_count);
            env.otel_emit_borrowed(
                LogLevel::Warn,
                "effect_rayon::pool",
                "rayon.admission.rejected",
                &[
                    ("op_id", SinkFieldValue::U64(op_id)),
                    ("active", SinkFieldValue::I64(usize_to_i64_sat(active))),
                    ("workers", SinkFieldValue::I64(usize_to_i64_sat(workers))),
                ],
            );
            MandrillEvent {
                kind: MandrillEventKind::RayonCpuComplete as u32,
                status: MandrillStatus::InternalDefect.as_i32(),
                op_id,
                ..MandrillEvent::empty()
            }
        }
        Err(mem) => {
            let st = map_memory_status(mem);
            if st == MandrillStatus::NoSlot {
                let active = env.rayon_cpu.as_ref().map_or(0, RayonCpu::active);
                let workers = env.rayon_cpu.as_ref().map_or(0, RayonCpu::worker_count);
                env.otel_emit_borrowed(
                    LogLevel::Warn,
                    "effect_rayon::pool",
                    "rayon.admission.rejected",
                    &[
                        ("op_id", SinkFieldValue::U64(op_id)),
                        ("active", SinkFieldValue::I64(usize_to_i64_sat(active))),
                        ("workers", SinkFieldValue::I64(usize_to_i64_sat(workers))),
                    ],
                );
            }
            MandrillEvent {
                kind: MandrillEventKind::RayonCpuComplete as u32,
                status: st.as_i32(),
                op_id,
                ..MandrillEvent::empty()
            }
        }
    };
    event.trace_id_hi = trace_id_hi;
    event.trace_id_lo = trace_id_lo;
    event
}

fn build_rayon_dispatch_effect(
    env: Arc<MandrillRuntimeEnv>,
    op_cancel: Cancellation,
    cpu_eff: Effect<RayonOutput, MandrillStatus, OpEnv>,
    op_id: u64,
    trace_id_hi: u64,
    trace_id_lo: u64,
) -> Effect<(), Infallible, MandrillRuntimeEnv> {
    effect_future! {
        once;
        body: move |_cancel| async move {
            let outcome = env.run_cancellable_framed(op_cancel, cpu_eff).await;
            let event = build_rayon_event(&env, op_id, trace_id_hi, trace_id_lo, outcome);
            let pinned_id = if event.status == MandrillStatus::Ok.as_i32() {
                event.resource_id
            } else {
                0
            };
            let pushed = env.event_ring.push_async(&env, event).await.is_ok();
            if !pushed && pinned_id > 0 {
                let _ = env.payloads.release(pinned_id);
            }
        },
    }
}

fn dispatch_rayon_effect(
    rt: &MandrillRuntimeInner,
    op_id: u64,
    label: &'static str,
    cpu_eff: Effect<RayonOutput, MandrillStatus, OpEnv>,
) -> BridgeResult<()> {
    let (trace_id_hi, trace_id_lo, _) = crate::otel::call_trace_triplet();
    let op_cancel = rt.env.register_op_cancellation(op_id)?;
    let eff = build_rayon_dispatch_effect(
        Arc::clone(&rt.env),
        op_cancel,
        cpu_eff,
        op_id,
        trace_id_hi,
        trace_id_lo,
    );
    let res = rt.spawn_tracked_effect(op_id, "rayon", label, 0, eff);
    if res.is_err() {
        rt.env.unregister_op_cancellation(op_id);
    }
    res
}

/// Submit a single parallel CPU job (`Sha256`, `ZstdCompress`, `ZstdDecompress`) via `effect_try_cpu!`.
pub fn submit_job(
    rt: &MandrillRuntimeInner,
    op_id: u64,
    kind_raw: u32,
    input: &[u8],
) -> BridgeResult<()> {
    let kind = match kind_raw {
        0 => MandrillRayonJobKind::Sha256,
        1 => MandrillRayonJobKind::ZstdCompress,
        2 => MandrillRayonJobKind::ZstdDecompress,
        _ => return Err((MandrillStatus::InvalidArg, "unsupported Rayon job kind")),
    };
    require_rayon_enabled(rt)?;
    let max_out = usize::try_from(rt.config.event_ring_bytes).unwrap_or(65_536);
    let owned: Arc<[u8]> = Arc::from(input);
    let in_bytes = owned.len();
    let env_obs = Arc::clone(&rt.env);
    let cpu_eff = effect_try_cpu! {
        body: move |cancel| {
            let res = run_single_cpu_job(kind, &owned, max_out, &cancel);
            if matches!(kind, MandrillRayonJobKind::ZstdDecompress)
                && let Err(err) = res
                && matches!(err, MandrillStatus::MemoryUnderbudget | MandrillStatus::ProtocolError)
            {
                env_obs.otel_emit_borrowed(
                    LogLevel::Warn,
                    "effect_rayon::zstd",
                    "rayon.zstd.cap_exceeded",
                    &[
                        ("op", SinkFieldValue::Str("zstd_decompress")),
                        ("in_bytes", SinkFieldValue::I64(usize_to_i64_sat(in_bytes))),
                        ("max_out_bytes", SinkFieldValue::I64(usize_to_i64_sat(max_out))),
                        ("err", SinkFieldValue::Str(status_name(err))),
                    ],
                );
            }
            res
        },
        on_error: core::convert::identity,
    };
    dispatch_rayon_effect(rt, op_id, "job", cpu_eff)
}

/// Submit a cancel-aware Zstd compression job with explicit level (`-7..=22`) and optional dictionary.
pub fn submit_zstd_compress_ex(
    rt: &MandrillRuntimeInner,
    op_id: u64,
    input: &[u8],
    level: i32,
    dict: &[u8],
) -> BridgeResult<()> {
    validate_zstd_level(level)?;
    require_rayon_enabled(rt)?;
    let owned: Arc<[u8]> = Arc::from(input);
    let dict_owned: Arc<[u8]> = Arc::from(dict);
    let cpu_eff = effect_try_cpu! {
        body: move |cancel| {
            if cancel.is_requested() {
                return Err(MandrillStatus::Cancelled);
            }
            let out = zstd_compress_with_optional_dict(&owned, level, &dict_owned)?;
            if cancel.is_requested() {
                return Err(MandrillStatus::Cancelled);
            }
            Ok(RayonOutput::Bytes(out))
        },
        on_error: core::convert::identity,
    };
    dispatch_rayon_effect(rt, op_id, "zstd_compress_ex", cpu_eff)
}

/// Submit a cancel-aware bounded Zstd decompression job with strict `max_output_bytes` and optional dictionary.
pub fn submit_zstd_decompress_ex(
    rt: &MandrillRuntimeInner,
    op_id: u64,
    input: &[u8],
    max_output_bytes: usize,
    dict: &[u8],
) -> BridgeResult<()> {
    if max_output_bytes == 0 {
        return Err((
            MandrillStatus::InvalidArg,
            "max_output_bytes must be > 0",
        ));
    }
    require_rayon_enabled(rt)?;
    let owned: Arc<[u8]> = Arc::from(input);
    let dict_owned: Arc<[u8]> = Arc::from(dict);
    let in_bytes = owned.len();
    let env_obs = Arc::clone(&rt.env);
    let cpu_eff = effect_try_cpu! {
        body: move |cancel| {
            if cancel.is_requested() {
                return Err(MandrillStatus::Cancelled);
            }
            let out = match zstd_decompress_bounded(&owned, max_output_bytes, &dict_owned) {
                Ok(v) => v,
                Err(err) => {
                    if matches!(err, MandrillStatus::MemoryUnderbudget | MandrillStatus::ProtocolError) {
                        env_obs.otel_emit_borrowed(
                            LogLevel::Warn,
                            "effect_rayon::zstd",
                            "rayon.zstd.cap_exceeded",
                            &[
                                ("op", SinkFieldValue::Str("zstd_decompress_ex")),
                                ("in_bytes", SinkFieldValue::I64(usize_to_i64_sat(in_bytes))),
                                (
                                    "max_out_bytes",
                                    SinkFieldValue::I64(usize_to_i64_sat(max_output_bytes)),
                                ),
                                ("err", SinkFieldValue::Str(status_name(err))),
                            ],
                        );
                    }
                    return Err(err);
                }
            };
            if cancel.is_requested() {
                return Err(MandrillStatus::Cancelled);
            }
            Ok(RayonOutput::Bytes(out))
        },
        on_error: core::convert::identity,
    };
    dispatch_rayon_effect(rt, op_id, "zstd_decompress_ex", cpu_eff)
}

/// Submit a cancel-aware parallel SHA-256 hash batch over multiple slices via `effect_try_cpu!`.
pub fn submit_hash_batch(
    rt: &MandrillRuntimeInner,
    op_id: u64,
    items: Vec<Vec<u8>>,
) -> BridgeResult<()> {
    require_rayon_enabled(rt)?;
    let item_count = items.len();
    let in_bytes: usize = items.iter().fold(0_usize, |acc, v| acc.saturating_add(v.len()));
    let items = Arc::new(items);
    let env_obs = Arc::clone(&rt.env);
    let cpu_eff = effect_try_cpu! {
        body: move |cancel| -> Result<RayonOutput, MandrillStatus> {
            let started = Instant::now();
            let cap = items
                .len()
                .checked_mul(32)
                .ok_or(MandrillStatus::MemoryUnderbudget)?;
            let mut out = Vec::new();
            out.try_reserve_exact(cap)
                .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
            for slice in items.iter() {
                if cancel.is_requested() {
                    return Err(MandrillStatus::Cancelled);
                }
                let digest = sha256_digest(slice)?;
                out.extend_from_slice(&digest);
            }
            if cancel.is_requested() {
                return Err(MandrillStatus::Cancelled);
            }
            let dur_ms = u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX);
            env_obs.otel_emit_borrowed(
                LogLevel::Debug,
                "effect_rayon::batch",
                "rayon.batch.completed",
                &[
                    ("op", SinkFieldValue::Str("hash_batch")),
                    ("items", SinkFieldValue::I64(usize_to_i64_sat(item_count))),
                    ("in_bytes", SinkFieldValue::I64(usize_to_i64_sat(in_bytes))),
                    ("dur_ms", SinkFieldValue::I64(u64_to_i64_sat(dur_ms))),
                ],
            );
            Ok(RayonOutput::Bytes(out))
        },
        on_error: core::convert::identity,
    };
    dispatch_rayon_effect(rt, op_id, "hash_batch", cpu_eff)
}

/// Submit a cancel-aware parallel Zstd compression batch framed as
/// `[count: u32 LE][len_0: u32 LE][bytes_0]...[len_n: u32 LE][bytes_n]`.
pub fn submit_compress_batch(
    rt: &MandrillRuntimeInner,
    op_id: u64,
    items: Vec<Vec<u8>>,
    level: i32,
) -> BridgeResult<()> {
    validate_zstd_level(level)?;
    require_rayon_enabled(rt)?;
    let item_count = items.len();
    let in_bytes: usize = items.iter().fold(0_usize, |acc, v| acc.saturating_add(v.len()));
    let items = Arc::new(items);
    let env_obs = Arc::clone(&rt.env);
    let cpu_eff = effect_try_cpu! {
        body: move |cancel| -> Result<RayonOutput, MandrillStatus> {
            let started = Instant::now();
            let mut compressed = Vec::new();
            compressed
                .try_reserve_exact(items.len())
                .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
            for slice in items.iter() {
                if cancel.is_requested() {
                    return Err(MandrillStatus::Cancelled);
                }
                compressed.push(zstd_compress_with_optional_dict(slice, level, &[])?);
            }
            if cancel.is_requested() {
                return Err(MandrillStatus::Cancelled);
            }
            let count_u32 = u32::try_from(compressed.len()).map_err(|_| MandrillStatus::InvalidArg)?;
            let total_bytes: usize = compressed
                .iter()
                .try_fold(4_usize, |acc, b| acc.checked_add(4)?.checked_add(b.len()))
                .ok_or(MandrillStatus::MemoryUnderbudget)?;
            let mut out = Vec::new();
            out.try_reserve_exact(total_bytes)
                .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
            out.extend_from_slice(&count_u32.to_le_bytes());
            for item in compressed {
                let len_u32 = u32::try_from(item.len()).map_err(|_| MandrillStatus::InvalidArg)?;
                out.extend_from_slice(&len_u32.to_le_bytes());
                out.extend_from_slice(&item);
            }
            let dur_ms = u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX);
            env_obs.otel_emit_borrowed(
                LogLevel::Debug,
                "effect_rayon::batch",
                "rayon.batch.completed",
                &[
                    ("op", SinkFieldValue::Str("compress_batch")),
                    ("items", SinkFieldValue::I64(usize_to_i64_sat(item_count))),
                    ("in_bytes", SinkFieldValue::I64(usize_to_i64_sat(in_bytes))),
                    ("dur_ms", SinkFieldValue::I64(u64_to_i64_sat(dur_ms))),
                ],
            );
            Ok(RayonOutput::Bytes(out))
        },
        on_error: core::convert::identity,
    };
    dispatch_rayon_effect(rt, op_id, "compress_batch", cpu_eff)
}

type PreparedCpuJob = Box<dyn FnOnce(PreparedCancellation) -> u64 + Send>;

fn settle_prepared_receipt<J: Send + 'static>(
    rt: &MandrillRuntimeInner,
    receipt: PreparedReceipt<J, u64, PreparedWork>,
    timeout: Duration,
) -> BridgeResult<u64> {
    let sleep = rt
        .env
        .prepared_clock
        .reserve_sleep(timeout)
        .map_err(|err| (map_clock_err(&err), "RayonCpu::prepare timeout sleep refused"))?;
    let eff: Effect<u64, MandrillStatus, MandrillRuntimeEnv> = effect_try_future! {
        once;
        body: move |cancel| async move {
            let mut receipt = receipt;
            let outcome = await_with_prepared_timeout(receipt.settled(), sleep, cancel).await;
            let result = match outcome {
                Ok(()) => receipt
                    .result()
                    .and_then(|r| {
                        r.settlement().and_then(|s| match s {
                            ProviderSettlement::Returned(v) => Some(*v),
                            ProviderSettlement::Panicked(_) => None,
                        })
                    })
                    .ok_or(MandrillStatus::InternalDefect),
                Err(st) => Err(st),
            };
            drop(receipt);
            result
        },
        on_error: core::convert::identity,
    };
    let res = rt.run_sync_effect(&eff, "RayonCpu::prepare failed");
    drop(eff);
    res
}

fn report_rayon_provider_diagnostics(
    env: &MandrillRuntimeEnv,
    before: (u64, u64, u64),
    after: (u64, u64, u64),
) {
    let sites = [
        (LogLevel::Warn, "notification", after.0.saturating_sub(before.0)),
        (
            LogLevel::Error,
            "worker_retirement",
            after.1.saturating_sub(before.1),
        ),
        (
            LogLevel::Error,
            "execution_retirement",
            after.2.saturating_sub(before.2),
        ),
    ];
    for (level, site, count) in sites {
        if count > 0 {
            env.otel_emit_borrowed(
                level,
                "effect_rayon::pool",
                "rayon.provider.diagnostic",
                &[
                    ("site", SinkFieldValue::Str(site)),
                    ("count", SinkFieldValue::I64(u64_to_i64_sat(count))),
                ],
            );
        }
    }
}

/// Execute one regional fixed-worker job via `effect_rayon::RayonCpu::prepare`
/// and cleanly stop/join/close its regional storage.
pub fn prepared_rayon_run(rt: &MandrillRuntimeInner, input: u64) -> BridgeResult<u64> {
    require_rayon_enabled(rt)?;
    let map_mem = |e| (map_memory_status(e), "RayonCpu::prepare memory refused");
    let diag_bytes = frame_pool_demand(3, Layout::new::<RegionalDiagSink>())
        .map_err(map_mem)?
        .bytes
        .get();
    let part_cap = diag_bytes.saturating_add(64 * 1024);
    let mem = prepare_subregion_exact_bytes(
        &rt.memory,
        REGION_RAYON,
        REGION_PREPARED_RAYON,
        part_cap,
        BASE_ALIGNMENT,
        MemoryPolicy::PreparedReuse,
        "RayonCpu::prepare memory refused",
    )?;
    let diag = prepare_diag_pool(&mem, REGION_PREPARED_RAYON, 3).map_err(map_mem)?;
    let envelope = ProviderNativeEnvelope {
        workers: 1,
        stack_bytes: 512 * 1024,
        contract: "mandrill regional prepared cpu worker",
    };
    let mut provider = RayonCpu::prepare::<PreparedCpuJob, u64, PreparedWork>(
        &mem,
        REGION_PREPARED_RAYON,
        1,
        envelope,
    )
    .map_err(|err| map_startup_err(&err))?;
    let sealed = mem.seal();
    let submitter = provider.submitter().map_err(map_mem)?;
    let accepted = submitter.reserve().map_err(|err| {
        observe_rayon_admission_rejected(&rt.env, 0, active(rt), worker_count(rt));
        map_provider_refusal(err)
    })?;
    let counters = Arc::clone(&rt.env.rayon_diagnostics);
    let counters_for_submit = Arc::clone(&counters);
    let receipt = accepted
        .submit(
            || reserve_diag_budget(&diag, &counters_for_submit),
            |_, cancel| {
                effect::prepared_provider::SynchronousJob::new(
                    Box::new(move |c: PreparedCancellation| {
                        if c.is_requested() { 0 } else { input }
                    }) as PreparedCpuJob,
                    cancel,
                )
            },
        )
        .map_err(|_| {
            observe_rayon_admission_rejected(&rt.env, 0, active(rt), worker_count(rt));
            (MandrillStatus::NoSlot, "RayonCpu::prepare submit refused")
        })?;
    let before = counters.snapshot();
    let before_diag = counters.total();
    let timeout = Duration::from_millis(u64::from(rt.env.policy.teardown_drain_timeout_ms));
    let result = settle_prepared_receipt(rt, receipt, timeout);
    drop(submitter);
    provider.stop();
    provider.join();
    drop(diag);
    drop(provider);
    sealed.close();
    drop(sealed);
    report_rayon_provider_diagnostics(&rt.env, before, counters.snapshot());
    if counters.total() > before_diag && result.is_ok() {
        return Err((
            MandrillStatus::InternalDefect,
            "RayonCpu::prepare side-channel provider diagnostic recorded",
        ));
    }
    result
}

fn observe_rayon_admission_rejected(
    env: &MandrillRuntimeEnv,
    op_id: u64,
    active_jobs: usize,
    workers: usize,
) {
    env.otel_emit_borrowed(
        LogLevel::Warn,
        "effect_rayon::pool",
        "rayon.admission.rejected",
        &[
            ("op_id", SinkFieldValue::U64(op_id)),
            ("active", SinkFieldValue::I64(usize_to_i64_sat(active_jobs))),
            ("workers", SinkFieldValue::I64(usize_to_i64_sat(workers))),
        ],
    );
}
