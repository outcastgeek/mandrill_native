//! Thin C-ABI exports for `crates/effect_rayon` (`RayonCpu` regional parallel CPU pool).
//!
//! Dispatches strictly via `effect_try_cpu!` directly on `OpEnv` (using `MandrillRuntimeEnv`'s
//! `HasCpuExecutor`), delegates SHA-256 to `effect_server_web::security::compute_strong_etag`,
//! and uses `effect_server_web::native::zstd` (pinned `with-rust-allocator` for `ProgramAllocator`).

use crate::abi::{MandrillEvent, MandrillEventKind, MandrillRayonJobKind, MandrillStatus};
use crate::ffi::{BridgeResult, map_memory_status};
use crate::memory::{BASE_ALIGNMENT, align_up_usize, root_control_bytes};
use crate::runtime::{MandrillRuntimeInner, OpEnv};
use effect::memory::{Bytes, FramePool, MemoryError, MemoryPlan, MemoryPolicy, Partition, PreparedMemory, RegionId};
use effect::prepared_provider::{
    PreparedCancellation, PreparedDiagnosticLease, ProviderBudget, ProviderDiagnostic,
    ProviderDiagnosticSinkLease, ProviderNativeEnvelope, ProviderRefusal, ProviderSettlement,
    ProviderStartupError, ProviderWorkingSet,
};
use effect::{Cancellation, Effect, Exit, effect_try_cpu};
use effect_rayon::RayonCpu;
use effect_server::partition_demand::frame_pool_demand;
use effect_server_web::native::zstd;
use effect_server_web::native::zstd::zstd_safe::{
    CONTENTSIZE_ERROR, CONTENTSIZE_UNKNOWN, get_frame_content_size,
};
use effect_server_web::security::compute_strong_etag;
use std::alloc::{Layout, System};
use std::io::Read as _;
use std::sync::Arc;
use std::time::Duration;

const MIN_ZSTD_LEVEL: i32 = -7;
const MAX_ZSTD_LEVEL: i32 = 22;

const REGION_PREPARED_RAYON: RegionId = RegionId::named("mandrill.prepared.rayon");

struct PreparedWork;

// SAFETY: Zero-sized working set carrying zero native heap allocations.
unsafe impl ProviderWorkingSet for PreparedWork {
    const CONTRACT: &'static str = "mandrill regional prepared cpu worker";
}

struct RegionalDiagSink;

// SAFETY: Zero-sized no-op diagnostic sink lease with non-empty contract identity and zero external allocations.
unsafe impl ProviderDiagnosticSinkLease for RegionalDiagSink {
    const CONTRACT: &'static str = "mandrill regional prepared cpu diagnostic sink";

    fn deliver(self, _event: ProviderDiagnostic) {}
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

fn reserve_diag_budget(pool: &FramePool<'static>) -> Result<ProviderBudget<PreparedWork>, MemoryError> {
    let mk = || -> Result<PreparedDiagnosticLease, MemoryError> {
        let res = pool.reserve::<RegionalDiagSink>()?;
        PreparedDiagnosticLease::new(res, RegionalDiagSink).map_err(|_| MemoryError::NoSlot)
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

/// Compute raw 32-byte SHA-256 digest via `effect_server_web::security::compute_strong_etag`.
pub fn sha256_digest(bytes: &[u8]) -> Result<[u8; 32], MandrillStatus> {
    use effect_server::native::headers::Header;
    let etag = compute_strong_etag(bytes).map_err(|_| MandrillStatus::InternalDefect)?;
    let mut encoded = Vec::with_capacity(1);
    etag.encode(&mut encoded);
    let raw = encoded
        .first()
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

fn run_single_cpu_job(
    kind: MandrillRayonJobKind,
    input: &[u8],
    max_output_bytes: usize,
    cancel: &Cancellation,
) -> Result<Vec<u8>, MandrillStatus> {
    if cancel.is_requested() {
        return Err(MandrillStatus::Cancelled);
    }
    let result = match kind {
        MandrillRayonJobKind::Sha256 => Ok(sha256_digest(input)?.to_vec()),
        MandrillRayonJobKind::ZstdCompress => zstd_compress_with_optional_dict(input, 3, &[]),
        MandrillRayonJobKind::ZstdDecompress => {
            zstd_decompress_bounded(input, max_output_bytes, &[])
        }
        MandrillRayonJobKind::ParallelHashBatch => Err(MandrillStatus::InvalidArg),
    }?;
    if cancel.is_requested() {
        return Err(MandrillStatus::Cancelled);
    }
    Ok(result)
}

fn dispatch_rayon_effect(
    rt: &MandrillRuntimeInner,
    op_id: u64,
    label: &'static str,
    cpu_eff: Effect<Vec<u8>, MandrillStatus, OpEnv>,
) -> BridgeResult<()> {
    let (trace_id_hi, trace_id_lo, _) = rt.env.current_trace_ids();
    rt.spawn_cancellable_driver(op_id, "rayon", label, 0, move |env, op_cancel| async move {
        let outcome = env.run_cancellable_framed(op_cancel, cpu_eff).await;
        let mut event = match outcome {
            Ok(Exit::Success(bytes)) => match env.payloads.pin(&bytes) {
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
            Ok(Exit::Die(_) | Exit::FinalizationFailed(_)) => MandrillEvent {
                kind: MandrillEventKind::RayonCpuComplete as u32,
                status: MandrillStatus::InternalDefect.as_i32(),
                op_id,
                ..MandrillEvent::empty()
            },
            Err(mem) => MandrillEvent {
                kind: MandrillEventKind::RayonCpuComplete as u32,
                status: map_memory_status(mem).as_i32(),
                op_id,
                ..MandrillEvent::empty()
            },
        };
        event.trace_id_hi = trace_id_hi;
        event.trace_id_lo = trace_id_lo;
        let pinned_id = if event.status == MandrillStatus::Ok.as_i32() {
            event.resource_id
        } else {
            0
        };
        if env.event_ring.push_async(event).await.is_err() && pinned_id > 0 {
            let _ = env.payloads.release(pinned_id);
        }
    })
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
    let cpu_eff = effect_try_cpu! {
        body: move |cancel| run_single_cpu_job(kind, &owned, max_out, &cancel),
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
            Ok(out)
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
    let cpu_eff = effect_try_cpu! {
        body: move |cancel| {
            if cancel.is_requested() {
                return Err(MandrillStatus::Cancelled);
            }
            let out = zstd_decompress_bounded(&owned, max_output_bytes, &dict_owned)?;
            if cancel.is_requested() {
                return Err(MandrillStatus::Cancelled);
            }
            Ok(out)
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
    let items = Arc::new(items);
    let cpu_eff = effect_try_cpu! {
        body: move |cancel| -> Result<Vec<u8>, MandrillStatus> {
            let mut out = Vec::with_capacity(items.len().saturating_mul(32));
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
            Ok(out)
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
    let items = Arc::new(items);
    let cpu_eff = effect_try_cpu! {
        body: move |cancel| -> Result<Vec<u8>, MandrillStatus> {
            let mut compressed = Vec::with_capacity(items.len());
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
            let mut out = Vec::with_capacity(total_bytes);
            out.extend_from_slice(&count_u32.to_le_bytes());
            for item in compressed {
                let len_u32 = u32::try_from(item.len()).map_err(|_| MandrillStatus::InvalidArg)?;
                out.extend_from_slice(&len_u32.to_le_bytes());
                out.extend_from_slice(&item);
            }
            Ok(out)
        },
        on_error: core::convert::identity,
    };
    dispatch_rayon_effect(rt, op_id, "compress_batch", cpu_eff)
}

type PreparedCpuJob = Box<dyn FnOnce(PreparedCancellation) -> u64 + Send>;

/// Execute one regional fixed-worker job via `effect_rayon::RayonCpu::prepare`
/// and cleanly stop/join/close its regional storage.
pub fn prepared_rayon_run(rt: &MandrillRuntimeInner, input: u64) -> BridgeResult<u64> {
    let map_mem = |e| (map_memory_status(e), "RayonCpu::prepare memory refused");
    let diag_bytes = frame_pool_demand(3, Layout::new::<RegionalDiagSink>())
        .map_err(map_mem)?
        .bytes
        .get();
    let part_cap =
        align_up_usize(diag_bytes.saturating_add(512 * 1024), BASE_ALIGNMENT).map_err(map_mem)?;
    let ctrl = root_control_bytes(1, BASE_ALIGNMENT).map_err(map_mem)?;
    let total = align_up_usize(ctrl.saturating_add(part_cap), BASE_ALIGNMENT).map_err(map_mem)?;
    let partitions = [Partition {
        id: REGION_PREPARED_RAYON,
        capacity: Bytes::new(part_cap),
    }];
    let mem = MemoryPlan::new(Bytes::new(total), &partitions)
        .and_then(|p| p.policy(MemoryPolicy::PreparedReuse).alignment(BASE_ALIGNMENT))
        .and_then(|p| p.prepare_in(System))
        .map_err(map_mem)?;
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
    let accepted = submitter.reserve().map_err(map_provider_refusal)?;
    let mut receipt = accepted
        .submit(
            || reserve_diag_budget(&diag),
            |_, cancel| {
                effect::prepared_provider::SynchronousJob::new(
                    Box::new(move |c: PreparedCancellation| {
                        if c.is_requested() { 0 } else { input }
                    }) as PreparedCpuJob,
                    cancel,
                )
            },
        )
        .map_err(|_| (MandrillStatus::NoSlot, "RayonCpu::prepare submit refused"))?;
    let timeout = Duration::from_millis(u64::from(rt.env.policy.teardown_drain_timeout_ms));
    let settled = rt.env.block_on_timeout(timeout, receipt.settled());
    let result = match settled {
        Ok(()) => receipt
            .result()
            .and_then(|r| {
                r.settlement().and_then(|s| match s {
                    ProviderSettlement::Returned(v) => Some(*v),
                    ProviderSettlement::Panicked(_) => None,
                })
            })
            .ok_or((MandrillStatus::InternalDefect, "RayonCpu::prepare job panicked")),
        Err(_) => Err((MandrillStatus::Timeout, "RayonCpu::prepare timed out")),
    };
    drop(receipt);
    drop(submitter);
    provider.stop();
    provider.join();
    drop(diag);
    drop(provider);
    sealed.close();
    drop(sealed);
    result
}
