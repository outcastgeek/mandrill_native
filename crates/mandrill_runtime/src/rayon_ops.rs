//! Thin C-ABI exports for `crates/effect_rayon` (`RayonCpu` regional parallel CPU pool).
//!
//! Dispatches strictly via `effect_try_cpu!`, delegates SHA-256 to `effect_server_web::security::compute_strong_etag`,
//! and uses `zstd::zstd_safe::get_frame_content_size` (1 line, zero hand-rolled Zstd parsers).

use crate::abi::{MandrillEvent, MandrillEventKind, MandrillRayonJobKind, MandrillStatus};
use crate::ffi::{BridgeResult, map_memory_status};
use crate::runtime::MandrillRuntimeInner;
use effect::{Cancellation, EffectEnvironment, Exit, effect, effect_try_cpu};
use effect_rayon::RayonCpu;
use effect_server_web::security::compute_strong_etag;
use rayon::prelude::*;
use std::sync::Arc;
use zstd::zstd_safe::{CONTENTSIZE_ERROR, CONTENTSIZE_UNKNOWN, get_frame_content_size};

/// Focused `EffectEnvironment` exposing `RayonCpu` as `HasCpuExecutor`.
#[derive(EffectEnvironment)]
#[effect_environment(
    cancellation = cancellation,
    cpu_executor(provider = RayonCpu, get = cpu),
)]
struct RayonJobEnv {
    cancellation: Cancellation,
    cpu: RayonCpu,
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

fn run_single_cpu_job(
    kind: MandrillRayonJobKind,
    input: &[u8],
    max_output_bytes: usize,
) -> Result<Vec<u8>, MandrillStatus> {
    match kind {
        MandrillRayonJobKind::Sha256 => Ok(sha256_digest(input)?.to_vec()),
        MandrillRayonJobKind::ZstdCompress => {
            zstd::bulk::compress(input, 3).map_err(|_| MandrillStatus::ProtocolError)
        }
        MandrillRayonJobKind::ZstdDecompress => {
            let content_size = get_frame_content_size(input)
                .map_err(|_| MandrillStatus::ProtocolError)?
                .unwrap_or(CONTENTSIZE_UNKNOWN);
            if content_size == CONTENTSIZE_ERROR {
                return Err(MandrillStatus::ProtocolError);
            }
            let bound = if content_size == CONTENTSIZE_UNKNOWN {
                max_output_bytes
            } else {
                let exact =
                    usize::try_from(content_size).map_err(|_| MandrillStatus::MemoryUnderbudget)?;
                if exact > max_output_bytes {
                    return Err(MandrillStatus::MemoryUnderbudget);
                }
                exact
            };
            zstd::bulk::decompress(input, bound).map_err(|_| MandrillStatus::ProtocolError)
        }
        MandrillRayonJobKind::ParallelHashBatch => Err(MandrillStatus::InvalidArg),
    }
}

fn clone_rayon_env(rt: &MandrillRuntimeInner) -> BridgeResult<Arc<RayonJobEnv>> {
    let Some(cpu) = rt.env.rayon_cpu.as_ref() else {
        return Err((
            MandrillStatus::SubsystemDisabled,
            "Rayon subsystem disabled (rayon_workers == 0)",
        ));
    };
    let cpu = cpu
        .try_clone()
        .map_err(|e| (map_memory_status(e), "RayonCpu clone refused"))?;
    let cancellation = rt
        .env
        .cancellation
        .try_clone()
        .map_err(|e| (map_memory_status(e), "Cancellation clone refused"))?;
    Ok(Arc::new(RayonJobEnv { cancellation, cpu }))
}

fn dispatch_rayon_effect(
    rt: &MandrillRuntimeInner,
    op_id: u64,
    label: &'static str,
    rayon_env: Arc<RayonJobEnv>,
    cpu_eff: effect::Effect<Vec<u8>, MandrillStatus, RayonJobEnv>,
) -> BridgeResult<()> {
    let (trace_id_hi, trace_id_lo, _) = rt.env.current_trace_ids();
    rt.spawn_tracked_driver(op_id, "rayon", label, 0, move |env| async move {
        let frames = env.run_frames.try_clone();
        let outcome = match frames {
            Ok(f) => Ok(effect! {
                run_with_frames;
                program: cpu_eff,
                environment: rayon_env,
                frames: f,
            }
            .await),
            Err(mem) => Err(mem),
        };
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
    let rayon_env = clone_rayon_env(rt)?;
    let max_out = usize::try_from(rt.config.event_ring_bytes).unwrap_or(65_536);
    let owned: Arc<[u8]> = Arc::from(input);
    let cpu_eff = effect_try_cpu! {
        body: move |_cancel| run_single_cpu_job(kind, &owned, max_out),
        on_error: core::convert::identity,
    };
    dispatch_rayon_effect(rt, op_id, "job", rayon_env, cpu_eff)
}

/// Submit a parallel SHA-256 hash batch over multiple slices via `effect_try_cpu!` + Rayon `par_iter`.
pub fn submit_hash_batch(
    rt: &MandrillRuntimeInner,
    op_id: u64,
    items: Vec<Vec<u8>>,
) -> BridgeResult<()> {
    let rayon_env = clone_rayon_env(rt)?;
    let items = Arc::new(items);
    let cpu_eff = effect_try_cpu! {
        body: move |_cancel| -> Result<Vec<u8>, MandrillStatus> {
            let digests: Result<Vec<[u8; 32]>, MandrillStatus> = items
                .par_iter()
                .map(|slice| sha256_digest(slice))
                .collect();
            let digests = digests?;
            let mut out = Vec::with_capacity(digests.len().saturating_mul(32));
            for d in digests {
                out.extend_from_slice(&d);
            }
            Ok(out)
        },
        on_error: core::convert::identity,
    };
    dispatch_rayon_effect(rt, op_id, "hash_batch", rayon_env, cpu_eff)
}
