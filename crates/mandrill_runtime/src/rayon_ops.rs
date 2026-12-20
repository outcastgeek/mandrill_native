//! `crates/effect_rayon` regional CPU-pool job execution.
//!
//! Strictly enforces the Zero-Foreign-Thread-Callback invariant:
//! - CPU jobs dispatch onto `MandrillRuntimeEnv`'s optional `RayonCpu` pool via `effect_try_cpu!`
//!   (returning `MandrillStatus::SubsystemDisabled` when `rayon_cpu` is `None`).
//! - All 4 `MandrillRayonJobKind` operations (`Sha256`, `ZstdCompress`, `ZstdDecompress`,
//!   `ParallelHashBatch`) run strictly inside the regional Rayon thread pool (with `zstd` routed
//!   through `ProgramAllocator`), store output bytes inside `RayonOpsState`, and deliver
//!   `MandrillEventKind::RayonCpuComplete` onto `EventRing` (zero Rayon -> SBCL callbacks).

use crate::abi::{MandrillEvent, MandrillEventKind, MandrillRayonJobKind, MandrillStatus};
use crate::event_ring::EventRing;
use crate::runtime::MandrillRuntimeEnv;
use core::ops::Range;
use effect::memory::MemoryError;
use effect::{
    Cancellation, Defect, DefectKind, Effect, EffectEnvironment, Exit, LibraryDefect, effect,
    effect_try_cpu,
};
use effect_rayon::RayonCpu;
use effect_tokio::RuntimeOwner;
use rayon::prelude::{IntoParallelRefIterator as _, ParallelIterator as _};
use sha2::{Digest as _, Sha256};
use std::collections::BTreeMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

/// FIPS 180-4 SHA-256 digest length in bytes.
const SHA256_DIGEST_BYTES: usize = 32;
/// RFC 8878 section 3.1.1 standard Zstandard frame magic bytes (`0xFD2FB528` little-endian).
const ZSTD_FRAME_MAGIC: [u8; 4] = [0x28, 0xB5, 0x2F, 0xFD];
/// RFC 8878 section 3.1.2 skippable frame magic prefix (`0x184D2A50..=0x184D2A5F`).
const ZSTD_SKIPPABLE_MAGIC_MIN: u32 = 0x184D_2A50;
/// RFC 8878 section 3.1.2 skippable frame magic upper bound.
const ZSTD_SKIPPABLE_MAGIC_MAX: u32 = 0x184D_2A5F;
/// RFC 8878 section 3.1.1.1.4 fixed offset added to 2-byte `Frame_Content_Size`.
const ZSTD_TWO_BYTE_FCS_OFFSET: usize = 256;

/// Scoped `Effect` environment bridging `MandrillRuntimeEnv`'s optional `RayonCpu` into
/// `effect::HasCpuExecutor` while sharing the exact same `ProviderAdmission`, regional
/// `rayon::ThreadPool`, and root `Cancellation`.
#[derive(EffectEnvironment)]
#[effect_environment(
    cancellation = cancellation,
    cpu_executor(provider = RayonCpu, get = cpu),
)]
struct RayonJobEnv {
    /// Root cooperative cancellation handle shared with `MandrillRuntimeEnv`.
    cancellation: Cancellation,
    /// Cloned handle to `MandrillRuntimeEnv`'s regional `RayonCpu` pool and admission.
    cpu: RayonCpu,
}

/// Shared result store for completed `RayonCpu` outputs.
struct CpuResultStore {
    /// Monotonic handle allocator (`>= 1`).
    next_id: AtomicU64,
    /// Pinned immutable output byte slices keyed by `handle_id` so `MandrillEvent::payload_ptr`
    /// remains address-stable until `release_cpu_result`.
    results: Mutex<BTreeMap<u64, Box<[u8]>>>,
}

impl CpuResultStore {
    /// Create an empty CPU result store.
    const fn new() -> Self {
        Self {
            next_id: AtomicU64::new(1),
            results: Mutex::new(BTreeMap::new()),
        }
    }

    /// Store output bytes in an address-stable `Box<[u8]>` and return `(handle_id, ptr)`.
    fn insert(&self, bytes: Vec<u8>) -> (u64, *const u8) {
        let mut id = self.next_id.fetch_add(1, Ordering::Relaxed);
        if id == 0 {
            id = self.next_id.fetch_add(1, Ordering::Relaxed);
        }
        let pinned = bytes.into_boxed_slice();
        let ptr = if pinned.is_empty() {
            core::ptr::null()
        } else {
            pinned.as_ptr()
        };
        let mut guard = self
            .results
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        guard.insert(id, pinned);
        drop(guard);
        (id, ptr)
    }

    /// Copy stored bytes for `handle_id` into caller-supplied `out_buf` without releasing `handle_id`.
    fn read_into(&self, handle_id: u64, out_buf: &mut [u8]) -> Result<usize, MandrillStatus> {
        let guard = self
            .results
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(bytes) = guard.get(&handle_id) else {
            drop(guard);
            return Err(MandrillStatus::NotFound);
        };
        let len = bytes.len();
        let Some(dest) = out_buf.get_mut(..len) else {
            drop(guard);
            return Err(MandrillStatus::MemoryUnderbudget);
        };
        dest.copy_from_slice(bytes);
        drop(guard);
        Ok(len)
    }

    /// Remove and drop the output buffer for `handle_id`.
    fn remove(&self, handle_id: u64) -> bool {
        let mut guard = self
            .results
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let removed = guard.remove(&handle_id).is_some();
        drop(guard);
        removed
    }

    /// Clear every retained output buffer during shutdown.
    fn clear(&self) {
        let mut guard = self
            .results
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        guard.clear();
        drop(guard);
    }
}

/// `effect_rayon` operational state owned inside `MandrillRuntimeInner`.
pub struct RayonOpsState {
    /// Completed CPU job output payloads awaiting host read/release.
    results: Arc<CpuResultStore>,
}

impl Default for RayonOpsState {
    fn default() -> Self {
        Self::new()
    }
}

impl RayonOpsState {
    /// Construct a fresh `RayonOpsState`.
    #[must_use]
    pub(crate) fn new() -> Self {
        Self {
            results: Arc::new(CpuResultStore::new()),
        }
    }

    /// Submit one parallel CPU job onto `MandrillRuntimeEnv`'s regional `RayonCpu` pool via
    /// `effect_try_cpu!`.
    ///
    /// Returns `MandrillStatus::SubsystemDisabled` immediately if `env.rayon_cpu` is `None`.
    /// Completion is delivered exclusively as `MandrillEventKind::RayonCpuComplete(op_id, handle_id)`
    /// onto `EventRing` (zero Rayon -> SBCL callbacks).
    ///
    /// `level` semantics by job kind:
    /// - `MandrillRayonJobKind::Sha256`: ignored; produces 32-byte raw SHA-256 digest.
    /// - `MandrillRayonJobKind::ZstdCompress`: Zstandard compression level passed to `zstd::bulk::Compressor::new`.
    /// - `MandrillRayonJobKind::ZstdDecompress`: when `> 0`, explicit caller maximum decompressed
    ///   byte cap; when `== 0`, uses the exact RFC 8878 `Frame_Content_Size` embedded in the
    ///   zstd frame header (rejecting unknown-size frames and negative values with `InvalidArg`).
    /// - `MandrillRayonJobKind::ParallelHashBatch`: ignored; `input` is a concatenation of
    ///   little-endian `u32`-length-prefixed frames (`[len: u32_le][payload: len bytes]...`),
    ///   hashed in parallel across the regional Rayon pool to concatenated 32-byte SHA-256 digests.
    pub(crate) fn submit_cpu_job(
        &self,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        op_id: u64,
        kind: MandrillRayonJobKind,
        input: &[u8],
        level: i32,
    ) -> MandrillStatus {
        let Some(rayon_cpu) = env.rayon_cpu.as_ref() else {
            return MandrillStatus::SubsystemDisabled;
        };
        if env.cancellation.is_requested() {
            return MandrillStatus::Cancelled;
        }
        if kind == MandrillRayonJobKind::ZstdDecompress && level < 0 {
            return MandrillStatus::InvalidArg;
        }

        let cpu = match rayon_cpu.try_clone() {
            Ok(c) => c,
            Err(err) => return map_memory_error(err),
        };
        let cancellation = match env.cancellation.try_clone() {
            Ok(c) => c,
            Err(err) => return map_memory_error(err),
        };
        let queue = match env.event_ring.try_clone_queue() {
            Ok(q) => q,
            Err(err) => return map_memory_error(err),
        };

        let mut input_owned = Vec::new();
        if !input.is_empty() {
            if input_owned.try_reserve_exact(input.len()).is_err() {
                return MandrillStatus::MemoryUnderbudget;
            }
            input_owned.extend_from_slice(input);
        }

        let job_env = Arc::new(RayonJobEnv { cancellation, cpu });
        let cpu_effect: Effect<Vec<u8>, MandrillStatus, RayonJobEnv> = effect_try_cpu! {
            once;
            body: move |cancel| execute_cpu_job(kind, &input_owned, level, &cancel),
        };

        self.spawn_cpu_effect(
            env,
            rt_owner,
            op_id,
            u64::from(kind as u32),
            job_env,
            queue,
            cpu_effect,
        )
    }

    /// Submit a parallel SHA-256 batch directly over borrowed slices without binary framing,
    /// writing contiguous `slices.len() * 32` digest bytes to the `RayonCpuComplete` payload.
    pub(crate) fn submit_hash_batch(
        &self,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        op_id: u64,
        slices: &[&[u8]],
    ) -> MandrillStatus {
        let Some(rayon_cpu) = env.rayon_cpu.as_ref() else {
            return MandrillStatus::SubsystemDisabled;
        };
        if env.cancellation.is_requested() {
            return MandrillStatus::Cancelled;
        }

        let cpu = match rayon_cpu.try_clone() {
            Ok(c) => c,
            Err(err) => return map_memory_error(err),
        };
        let cancellation = match env.cancellation.try_clone() {
            Ok(c) => c,
            Err(err) => return map_memory_error(err),
        };
        let queue = match env.event_ring.try_clone_queue() {
            Ok(q) => q,
            Err(err) => return map_memory_error(err),
        };

        let mut total_bytes: usize = 0;
        for slice in slices {
            let Some(next) = total_bytes.checked_add(slice.len()) else {
                return MandrillStatus::MemoryUnderbudget;
            };
            total_bytes = next;
        }
        let mut flat_data = Vec::new();
        if total_bytes > 0 && flat_data.try_reserve_exact(total_bytes).is_err() {
            return MandrillStatus::MemoryUnderbudget;
        }
        let mut ranges: Vec<Range<usize>> = Vec::new();
        if !slices.is_empty() && ranges.try_reserve_exact(slices.len()).is_err() {
            return MandrillStatus::MemoryUnderbudget;
        }
        for slice in slices {
            let start = flat_data.len();
            flat_data.extend_from_slice(slice);
            let end = flat_data.len();
            ranges.push(start..end);
        }

        let job_env = Arc::new(RayonJobEnv { cancellation, cpu });
        let cpu_effect: Effect<Vec<u8>, MandrillStatus, RayonJobEnv> = effect_try_cpu! {
            once;
            body: move |cancel| run_parallel_hash_slices(&flat_data, &ranges, &cancel),
        };

        self.spawn_cpu_effect(
            env,
            rt_owner,
            op_id,
            u64::from(MandrillRayonJobKind::ParallelHashBatch as u32),
            job_env,
            queue,
            cpu_effect,
        )
    }

    /// Execute a prepared `RayonJobEnv` `Effect` on Tokio/Rayon and post `RayonCpuComplete` onto `EventRing`.
    #[allow(clippy::too_many_arguments)]
    fn spawn_cpu_effect(
        &self,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        op_id: u64,
        aux_id: u64,
        job_env: Arc<RayonJobEnv>,
        queue: effect::PreparedQueue<MandrillEvent>,
        cpu_effect: Effect<Vec<u8>, MandrillStatus, RayonJobEnv>,
    ) -> MandrillStatus {
        let store = Arc::clone(&self.results);
        env.spawn_tracked(rt_owner, async move {
            let outcome = effect! {
                run_cancellable;
                program: cpu_effect,
                environment: job_env,
            }
            .await;

            let (event, stored_handle) = match outcome {
                Exit::Success(bytes) => {
                    let payload_len = u32::try_from(bytes.len()).unwrap_or(u32::MAX);
                    let (handle_id, payload_ptr) = store.insert(bytes);
                    (
                        MandrillEvent {
                            kind: MandrillEventKind::RayonCpuComplete as u32,
                            status: MandrillStatus::Ok.as_i32(),
                            op_id,
                            resource_id: handle_id,
                            aux_id,
                            flags: 0,
                            payload_len,
                            payload_ptr,
                            trace_id_hi: 0,
                            trace_id_lo: 0,
                        },
                        Some(handle_id),
                    )
                }
                Exit::Fail(status) => (cpu_error_event(op_id, aux_id, status), None),
                Exit::Interrupted => {
                    (cpu_error_event(op_id, aux_id, MandrillStatus::Cancelled), None)
                }
                Exit::Die(defect) => (
                    cpu_error_event(op_id, aux_id, map_defect_status(&defect)),
                    None,
                ),
                Exit::FinalizationFailed(_) => (
                    cpu_error_event(op_id, aux_id, MandrillStatus::InternalDefect),
                    None,
                ),
            };

            let pushed = EventRing::push_async(queue, event).await;
            if pushed != MandrillStatus::Ok
                && let Some(handle_id) = stored_handle
            {
                let _ = store.remove(handle_id);
            }
        })
    }

    /// Copy the completed CPU job output bytes for `handle_id` into caller-owned `out_buf`.
    ///
    /// Leaves `handle_id` retained until [`Self::release_cpu_result`] or [`Self::clear_all`] is
    /// called. Returns `Err(MandrillStatus::MemoryUnderbudget)` if `out_buf` is too small.
    pub(crate) fn read_cpu_result(
        &self,
        handle_id: u64,
        out_buf: &mut [u8],
    ) -> Result<usize, MandrillStatus> {
        self.results.read_into(handle_id, out_buf)
    }

    /// Release a completed CPU job output handle and free its stored bytes.
    pub(crate) fn release_cpu_result(&self, handle_id: u64) -> MandrillStatus {
        if self.results.remove(handle_id) {
            MandrillStatus::Ok
        } else {
            MandrillStatus::NotFound
        }
    }

    /// Deterministically drop every retained CPU output buffer during runtime teardown.
    pub(crate) fn clear_all(&self) {
        self.results.clear();
    }
}

/// Dispatch one CPU job on the regional `RayonCpu` worker thread.
fn execute_cpu_job(
    kind: MandrillRayonJobKind,
    input: &[u8],
    level: i32,
    cancel: &Cancellation,
) -> Result<Vec<u8>, MandrillStatus> {
    if cancel.is_requested() {
        return Err(MandrillStatus::Cancelled);
    }
    match kind {
        MandrillRayonJobKind::Sha256 => run_sha256(input),
        MandrillRayonJobKind::ZstdCompress => run_zstd_compress(input, level),
        MandrillRayonJobKind::ZstdDecompress => run_zstd_decompress(input, level),
        MandrillRayonJobKind::ParallelHashBatch => run_parallel_hash_batch(input, cancel),
    }
}

/// Compute a single raw 32-byte SHA-256 digest.
fn run_sha256(input: &[u8]) -> Result<Vec<u8>, MandrillStatus> {
    let digest = Sha256::digest(input);
    let mut out = Vec::new();
    out.try_reserve_exact(SHA256_DIGEST_BYTES)
        .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
    out.extend_from_slice(digest.as_slice());
    Ok(out)
}

/// Compress `input` using `zstd::bulk::Compressor` (routed through `ProgramAllocator`).
fn run_zstd_compress(input: &[u8], level: i32) -> Result<Vec<u8>, MandrillStatus> {
    let mut compressor =
        zstd::bulk::Compressor::new(level).map_err(|_| MandrillStatus::InvalidArg)?;
    let bound = zstd::zstd_safe::compress_bound(input.len());
    if bound == 0 && !input.is_empty() {
        return Err(MandrillStatus::InvalidArg);
    }
    let mut out = Vec::new();
    out.try_reserve_exact(bound)
        .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
    out.resize(bound, 0);
    let written = compressor
        .compress_to_buffer(input, out.as_mut_slice())
        .map_err(|_| MandrillStatus::IoError)?;
    out.truncate(written);
    Ok(out)
}

/// Decompress `input` using `zstd::bulk::Decompressor` within an explicit bound.
fn run_zstd_decompress(input: &[u8], max_bytes_param: i32) -> Result<Vec<u8>, MandrillStatus> {
    if input.is_empty() {
        return Err(MandrillStatus::ProtocolError);
    }
    let caller_cap = match max_bytes_param.cmp(&0) {
        core::cmp::Ordering::Greater => {
            Some(usize::try_from(max_bytes_param).map_err(|_| MandrillStatus::InvalidArg)?)
        }
        core::cmp::Ordering::Equal => None,
        core::cmp::Ordering::Less => return Err(MandrillStatus::InvalidArg),
    };

    let frame_size = parse_zstd_frame_content_size(input)?;
    let initial_cap = match (frame_size, caller_cap) {
        (Some(fcs), Some(cap)) => {
            if fcs > cap {
                return Err(MandrillStatus::MemoryUnderbudget);
            }
            fcs
        }
        (Some(fcs), None) => fcs,
        (None, Some(cap)) => cap,
        (None, None) => return Err(MandrillStatus::InvalidArg),
    };

    let mut decompressor =
        zstd::bulk::Decompressor::new().map_err(|_| MandrillStatus::MemoryUnderbudget)?;

    let mut out = Vec::new();
    out.try_reserve_exact(initial_cap)
        .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
    out.resize(initial_cap, 0);

    if let Ok(written) = decompressor.decompress_to_buffer(input, out.as_mut_slice()) {
        out.truncate(written);
        return Ok(out);
    }

    // If input contains concatenated zstd frames whose combined size exceeds the first frame's
    // content size but still fits within an explicit `caller_cap`, retry once at `caller_cap`.
    if let Some(cap) = caller_cap
        && initial_cap < cap
    {
        out.clear();
        out.try_reserve_exact(cap)
            .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
        out.resize(cap, 0);
        let written = decompressor
            .decompress_to_buffer(input, out.as_mut_slice())
            .map_err(|_| MandrillStatus::ProtocolError)?;
        out.truncate(written);
        return Ok(out);
    }

    Err(MandrillStatus::ProtocolError)
}

/// Parse the optional RFC 8878 section 3.1.1.1 `Frame_Content_Size` of a Zstandard frame header
/// without allocating.
fn parse_zstd_frame_content_size(input: &[u8]) -> Result<Option<usize>, MandrillStatus> {
    let Some(magic) = input.get(..4) else {
        return Err(MandrillStatus::ProtocolError);
    };
    if magic != ZSTD_FRAME_MAGIC {
        let magic_arr: [u8; 4] = magic
            .try_into()
            .map_err(|_| MandrillStatus::ProtocolError)?;
        let magic_u32 = u32::from_le_bytes(magic_arr);
        if (ZSTD_SKIPPABLE_MAGIC_MIN..=ZSTD_SKIPPABLE_MAGIC_MAX).contains(&magic_u32) {
            return Ok(None);
        }
        return Err(MandrillStatus::ProtocolError);
    }

    let Some(&fhd) = input.get(4) else {
        return Err(MandrillStatus::ProtocolError);
    };
    let fcs_flag = fhd >> 6;
    let single_segment = (fhd & 0x20) != 0;
    let dict_flag = fhd & 0x03;

    let window_bytes = usize::from(!single_segment);
    let dict_bytes: usize = match dict_flag {
        0 => 0,
        1 => 1,
        2 => 2,
        _ => 4,
    };
    let offset = 5usize
        .checked_add(window_bytes)
        .and_then(|n| n.checked_add(dict_bytes))
        .ok_or(MandrillStatus::ProtocolError)?;

    match fcs_flag {
        0 => {
            if !single_segment {
                return Ok(None);
            }
            let &byte = input.get(offset).ok_or(MandrillStatus::ProtocolError)?;
            Ok(Some(usize::from(byte)))
        }
        1 => {
            let end = offset.checked_add(2).ok_or(MandrillStatus::ProtocolError)?;
            let slice = input.get(offset..end).ok_or(MandrillStatus::ProtocolError)?;
            let arr: [u8; 2] = slice
                .try_into()
                .map_err(|_| MandrillStatus::ProtocolError)?;
            let size = usize::from(u16::from_le_bytes(arr))
                .checked_add(ZSTD_TWO_BYTE_FCS_OFFSET)
                .ok_or(MandrillStatus::MemoryUnderbudget)?;
            Ok(Some(size))
        }
        2 => {
            let end = offset.checked_add(4).ok_or(MandrillStatus::ProtocolError)?;
            let slice = input.get(offset..end).ok_or(MandrillStatus::ProtocolError)?;
            let arr: [u8; 4] = slice
                .try_into()
                .map_err(|_| MandrillStatus::ProtocolError)?;
            let size = usize::try_from(u32::from_le_bytes(arr))
                .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
            Ok(Some(size))
        }
        _ => {
            let end = offset.checked_add(8).ok_or(MandrillStatus::ProtocolError)?;
            let slice = input.get(offset..end).ok_or(MandrillStatus::ProtocolError)?;
            let arr: [u8; 8] = slice
                .try_into()
                .map_err(|_| MandrillStatus::ProtocolError)?;
            let size = usize::try_from(u64::from_le_bytes(arr))
                .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
            Ok(Some(size))
        }
    }
}

/// Parse concatenated little-endian `u32`-length-prefixed frames and compute their SHA-256
/// digests in parallel across the current regional Rayon pool.
fn run_parallel_hash_batch(
    input: &[u8],
    cancel: &Cancellation,
) -> Result<Vec<u8>, MandrillStatus> {
    let mut frames: Vec<&[u8]> = Vec::new();
    let mut cursor = input;
    while !cursor.is_empty() {
        let Some((len_bytes, rest)) = cursor.split_at_checked(4) else {
            return Err(MandrillStatus::ProtocolError);
        };
        let len_arr: [u8; 4] = len_bytes
            .try_into()
            .map_err(|_| MandrillStatus::ProtocolError)?;
        let frame_len =
            usize::try_from(u32::from_le_bytes(len_arr)).map_err(|_| MandrillStatus::InvalidArg)?;
        let Some((payload, tail)) = rest.split_at_checked(frame_len) else {
            return Err(MandrillStatus::ProtocolError);
        };
        frames
            .try_reserve(1)
            .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
        frames.push(payload);
        cursor = tail;
    }

    let digests: Result<Vec<[u8; SHA256_DIGEST_BYTES]>, MandrillStatus> = frames
        .par_iter()
        .map(|&frame| {
            if cancel.is_requested() {
                return Err(MandrillStatus::Cancelled);
            }
            let hash = Sha256::digest(frame);
            let mut out = [0_u8; SHA256_DIGEST_BYTES];
            out.copy_from_slice(hash.as_slice());
            Ok(out)
        })
        .collect();
    let digests = digests?;

    let total_bytes = digests
        .len()
        .checked_mul(SHA256_DIGEST_BYTES)
        .ok_or(MandrillStatus::MemoryUnderbudget)?;
    let mut flat = Vec::new();
    flat.try_reserve_exact(total_bytes)
        .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
    for digest in digests {
        flat.extend_from_slice(&digest);
    }
    Ok(flat)
}

/// Compute parallel SHA-256 digests over contiguous slice ranges on the current Rayon pool.
fn run_parallel_hash_slices(
    data: &[u8],
    ranges: &[Range<usize>],
    cancel: &Cancellation,
) -> Result<Vec<u8>, MandrillStatus> {
    if cancel.is_requested() {
        return Err(MandrillStatus::Cancelled);
    }
    let digests: Result<Vec<[u8; SHA256_DIGEST_BYTES]>, MandrillStatus> = ranges
        .par_iter()
        .map(|range| {
            if cancel.is_requested() {
                return Err(MandrillStatus::Cancelled);
            }
            let frame = data
                .get(range.clone())
                .ok_or(MandrillStatus::InternalDefect)?;
            let hash = Sha256::digest(frame);
            let mut out = [0_u8; SHA256_DIGEST_BYTES];
            out.copy_from_slice(hash.as_slice());
            Ok(out)
        })
        .collect();
    let digests = digests?;

    let total_bytes = digests
        .len()
        .checked_mul(SHA256_DIGEST_BYTES)
        .ok_or(MandrillStatus::MemoryUnderbudget)?;
    let mut flat = Vec::new();
    if total_bytes > 0 {
        flat.try_reserve_exact(total_bytes)
            .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
    }
    for digest in digests {
        flat.extend_from_slice(&digest);
    }
    Ok(flat)
}

/// Construct an error `RayonCpuComplete` event with zero resource handle.
const fn cpu_error_event(op_id: u64, aux_id: u64, status: MandrillStatus) -> MandrillEvent {
    MandrillEvent {
        kind: MandrillEventKind::RayonCpuComplete as u32,
        status: status.as_i32(),
        op_id,
        resource_id: 0,
        aux_id,
        flags: 0,
        payload_len: 0,
        payload_ptr: core::ptr::null(),
        trace_id_hi: 0,
        trace_id_lo: 0,
    }
}

/// Map an `Effect` defect (including provider admission saturation or shutdown) to `MandrillStatus`.
fn map_defect_status(defect: &Defect) -> MandrillStatus {
    let kind = defect.kind();
    if kind == DefectKind::Library(LibraryDefect::ProviderCapacityFull) {
        MandrillStatus::NoSlot
    } else if kind == DefectKind::Library(LibraryDefect::ProviderClosed) {
        MandrillStatus::Closed
    } else if let Some(mem_err) = defect.memory_error() {
        map_memory_error(mem_err)
    } else {
        MandrillStatus::InternalDefect
    }
}

/// Exhaustively map `effect::memory::MemoryError` into a stable `MandrillStatus`.
const fn map_memory_error(err: MemoryError) -> MandrillStatus {
    match err {
        MemoryError::BudgetExceeded { .. }
        | MemoryError::Exhausted { .. }
        | MemoryError::ValueTooLarge { .. }
        | MemoryError::BackingAllocationFailed
        | MemoryError::BackingExceedsBudget { .. }
        | MemoryError::CollectionReservationFailed => MandrillStatus::MemoryUnderbudget,
        MemoryError::NoSlot | MemoryError::OwnerLimit | MemoryError::CapacityExceeded { .. } => {
            MandrillStatus::NoSlot
        }
        MemoryError::Closed => MandrillStatus::Closed,
        MemoryError::InvalidLayout
        | MemoryError::InvalidRange
        | MemoryError::InvalidUtf8Boundary
        | MemoryError::ArithmeticOverflow => MandrillStatus::InvalidArg,
        MemoryError::Busy => MandrillStatus::Conflict,
        MemoryError::MissingRuntimeStorage
        | MemoryError::UnsupportedRunContract
        | MemoryError::ConstructionAlreadyBound
        | MemoryError::ConstructionUnbound
        | MemoryError::ConstructionDuplicateKey(_)
        | MemoryError::ConstructionMissingKey(_)
        | MemoryError::ConstructionTypeMismatch(_)
        | MemoryError::ConstructionAlreadyClaimed(_)
        | MemoryError::ControlPoolAlias
        | MemoryError::DuplicateRegion(_)
        | MemoryError::UnknownRegion(_)
        | MemoryError::UnsupportedAlignment { .. }
        | MemoryError::Sealed
        | MemoryError::NotSealed
        | MemoryError::PreparedOnly => MandrillStatus::InternalDefect,
    }
}
