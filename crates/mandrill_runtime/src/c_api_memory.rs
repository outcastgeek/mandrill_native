//! Thin C-ABI exports for Phase R9 memory telemetry, `Diagnostics`, `PreparedConsole`,
//! managed `MemoryScope`s (`BoundedAllocation` / `PreparedReuse`), `Buffer` / `SharedBuffer` /
//! `Text`, `SlotPool<Buffer>`, `FramePool`, and `NativeAllocationDomain`.

use crate::abi::{
    MANDRILL_REGION_PROCESS, MandrillMemoryReportFull, MandrillProgramAllocatorUsage,
    MandrillRegionUsage, MandrillRunFramesUsage, MandrillRuntime, MandrillSlotPoolUsage,
    MandrillStatus, MandrillSubsystem,
};
use crate::ffi::{
    BridgeResult, map_memory_status, read_bytes, read_utf8, run_ffi_rt, write_out_bytes,
    write_out_scalar, write_out_str,
};
use effect::{ConsoleChannel, Defect, PreparedConsoleError};

fn process_region_usage_fallback() -> BridgeResult<MandrillRegionUsage> {
    let pa = crate::runtime::MandrillRuntimeInner::program_allocator_usage_abi();
    if pa.process_reserved == 0 {
        return Err((MandrillStatus::NotFound, "process region not activated"));
    }
    Ok(MandrillRegionUsage {
        reserved: pa.process_reserved,
        committed: pa.process_reserved,
        retained_backing: 0,
        high_water_retained: 0,
        active_payload: pa.process_live_payload,
        active_backing: pa.process_live_payload,
        high_water_backing: pa.high_water_payload,
        active_allocations: pa
            .process_allocation_calls
            .saturating_sub(pa.deallocation_calls),
        rejected_allocations: pa.process_refused_calls,
    })
}

// ===========================================================================
// Runtime Memory & Allocator Telemetry
// ===========================================================================

/// Snapshot per-region usage for canonical partition index `0..=11`.
///
/// # Safety
/// `runtime` must be live and `out_usage` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_region_usage(
    runtime: *mut MandrillRuntime,
    region_idx: u32,
    out_usage: *mut MandrillRegionUsage,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let usage = match rt.region_usage(region_idx) {
                Ok(u) => u,
                Err(_) if region_idx == MANDRILL_REGION_PROCESS => process_region_usage_fallback()?,
                Err(err) => return Err(err),
            };
            write_out_scalar(out_usage, usage).map_err(|st| (st, "null out_usage pointer"))
        })
    }
}

/// Snapshot full startup layout accounting from `PreparedMemory::report()`.
///
/// # Safety
/// `runtime` must be live and `out_report` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_memory_report_full(
    runtime: *mut MandrillRuntime,
    out_report: *mut MandrillMemoryReportFull,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            write_out_scalar(out_report, rt.memory_report_full())
                .map_err(|st| (st, "null out_report pointer"))
        })
    }
}

/// Snapshot live `RunFrames` work, cleanup, and cancellation slot-pool counters.
///
/// # Safety
/// `runtime` must be live and `out_usage` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_run_frames_usage(
    runtime: *mut MandrillRuntime,
    out_usage: *mut MandrillRunFramesUsage,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            write_out_scalar(out_usage, rt.run_frames_usage())
                .map_err(|st| (st, "null out_usage pointer"))
        })
    }
}

/// Snapshot process-wide `ProgramAllocator` counters (bootstrap + activated process root).
///
/// # Safety
/// `runtime` must be live and `out_usage` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_program_allocator_usage(
    runtime: *mut MandrillRuntime,
    out_usage: *mut MandrillProgramAllocatorUsage,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |_rt| {
            write_out_scalar(
                out_usage,
                crate::runtime::MandrillRuntimeInner::program_allocator_usage_abi(),
            )
            .map_err(|st| (st, "null out_usage pointer"))
        })
    }
}

// ===========================================================================
// `effect::Diagnostics` & `effect::PreparedConsole`
// ===========================================================================

/// Record a diagnostic defect message into the runtime's bounded `effect::Diagnostics`.
///
/// # Safety
/// `runtime` and `msg_ptr..msg_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_diagnostics_record(
    runtime: *mut MandrillRuntime,
    msg_ptr: *const u8,
    msg_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let msg = read_utf8(msg_ptr, msg_len).map_err(|st| (st, "invalid diagnostic UTF-8"))?;
            rt.env.diagnostics.record(Defect::new(msg));
            Ok(())
        })
    }
}

/// Drain retained diagnostic messages as newline-delimited UTF-8 (lossless two-phase sizing).
///
/// # Safety
/// `runtime` and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_diagnostics_drain(
    runtime: *mut MandrillRuntime,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let bytes = rt.drain_diagnostics_bytes(out_cap);
            write_out_bytes(&bytes, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "diagnostics_drain output buffer underbudget"))
        })
    }
}

/// Read the saturating count of diagnostics discarded due to bounded capacity overflow.
///
/// # Safety
/// `runtime` and `out_discarded` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_diagnostics_discarded(
    runtime: *mut MandrillRuntime,
    out_discarded: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let count = u64::try_from(rt.env.diagnostics.discarded()).unwrap_or(u64::MAX);
            write_out_scalar(out_discarded, count)
                .map_err(|st| (st, "null out_discarded pointer"))
        })
    }
}

/// Write a UTF-8 message through `effect::PreparedConsole` + `StandardConsole`
/// (`channel`: `0 = stdout`, `1 = stderr`).
///
/// # Safety
/// `runtime` and `msg_ptr..msg_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_console_write(
    runtime: *mut MandrillRuntime,
    channel: u32,
    msg_ptr: *const u8,
    msg_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let ch = match channel {
                0 => ConsoleChannel::Output,
                1 => ConsoleChannel::Error,
                _ => return Err((MandrillStatus::InvalidArg, "invalid console channel")),
            };
            let msg = read_utf8(msg_ptr, msg_len).map_err(|st| (st, "invalid console UTF-8"))?;
            rt.env
                .prepared_console
                .write(&rt.env.console, ch, msg)
                .map_err(|err| match err {
                    PreparedConsoleError::Memory(m) => {
                        (map_memory_status(m), "PreparedConsole staging capacity refused")
                    }
                    PreparedConsoleError::Formatter(_) => {
                        (MandrillStatus::ProtocolError, "PreparedConsole formatting failed")
                    }
                    PreparedConsoleError::Output(_) => {
                        (MandrillStatus::IoError, "StandardConsole output write failed")
                    }
                })
        })
    }
}

// ===========================================================================
// Managed Regional `MemoryScope`
// ===========================================================================

/// Create a managed regional `MemoryScope` (`memory_policy`: `0 = BoundedAllocation`, `1 = PreparedReuse`).
///
/// # Safety
/// `runtime` and `out_scope_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_scope_create(
    runtime: *mut MandrillRuntime,
    bytes: u64,
    memory_policy: u32,
    alignment: u64,
    out_scope_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let id = rt
                .memory_pools
                .scope_create(&rt.memory, bytes, memory_policy, alignment)?;
            write_out_scalar(out_scope_id, id).map_err(|st| (st, "null out_scope_id pointer"))
        })
    }
}

/// Seal a `MemoryScope` (`PreparedMemory` -> `Memory`), enforcing `PreparedReuse` post-seal refusal.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_scope_seal(
    runtime: *mut MandrillRuntime,
    scope_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            rt.memory_pools.scope_seal(scope_id)
        })
    }
}

/// Read startup layout report for a managed `MemoryScope`.
///
/// # Safety
/// `runtime` and `out_report` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_scope_report(
    runtime: *mut MandrillRuntime,
    scope_id: u64,
    out_report: *mut MandrillMemoryReportFull,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let report = rt.memory_pools.scope_report(scope_id)?;
            write_out_scalar(out_report, report).map_err(|st| (st, "null out_report pointer"))
        })
    }
}

/// Read live region usage counters for `scope_id` at `region_idx` (`0`).
///
/// # Safety
/// `runtime` and `out_usage` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_scope_usage(
    runtime: *mut MandrillRuntime,
    scope_id: u64,
    region_idx: u32,
    out_usage: *mut MandrillRegionUsage,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let usage = rt.memory_pools.scope_usage(scope_id, region_idx)?;
            write_out_scalar(out_usage, usage).map_err(|st| (st, "null out_usage pointer"))
        })
    }
}

/// Close admission on a managed `MemoryScope` while keeping live allocations releasable.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_scope_close(
    runtime: *mut MandrillRuntime,
    scope_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            rt.memory_pools.scope_close(scope_id)
        })
    }
}

/// Close and drop a managed `MemoryScope` handle.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_scope_destroy(
    runtime: *mut MandrillRuntime,
    scope_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            rt.memory_pools.scope_destroy(scope_id)
        })
    }
}

// ===========================================================================
// Regional `Buffer` / `SharedBuffer` / `Text`
// ===========================================================================

/// Allocate a bounded `effect::memory::Buffer` from `scope_id`.
///
/// # Safety
/// `runtime` and `out_buf_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_buffer_alloc(
    runtime: *mut MandrillRuntime,
    scope_id: u64,
    capacity: usize,
    out_buf_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let id = rt.memory_pools.buffer_alloc(scope_id, capacity)?;
            write_out_scalar(out_buf_id, id).map_err(|st| (st, "null out_buf_id pointer"))
        })
    }
}

/// Write bytes into a mutable `Buffer` or `BufferLease` (bounded by capacity).
///
/// # Safety
/// `runtime` and `data_ptr..data_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_buffer_write(
    runtime: *mut MandrillRuntime,
    buf_id: u64,
    data_ptr: *const u8,
    data_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let bytes = read_bytes(data_ptr, data_len).map_err(|st| (st, "invalid buffer data"))?;
            rt.memory_pools.buffer_write(buf_id, bytes)
        })
    }
}

/// Read visible bytes from a `Buffer`, `BufferLease`, or `SharedBuffer`.
///
/// # Safety
/// `runtime` and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_buffer_read(
    runtime: *mut MandrillRuntime,
    buf_id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let res = rt
                .memory_pools
                .buffer_read(buf_id, |slice| write_out_bytes(slice, out_ptr, out_cap, out_len))?;
            res.map_err(|st| (st, "buffer_read output buffer underbudget"))
        })
    }
}

/// Convert a `SlotPool` `BufferLease` into an immutable `SharedBuffer`.
///
/// # Safety
/// `runtime` and `out_shared_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_buffer_share(
    runtime: *mut MandrillRuntime,
    buf_id: u64,
    out_shared_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let id = rt.memory_pools.buffer_share(buf_id)?;
            write_out_scalar(out_shared_id, id).map_err(|st| (st, "null out_shared_id pointer"))
        })
    }
}

/// Clone a `SharedBuffer` handle without copying its underlying regional backing.
///
/// # Safety
/// `runtime` and `out_clone_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_buffer_share_clone(
    runtime: *mut MandrillRuntime,
    shared_id: u64,
    out_clone_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let id = rt.memory_pools.buffer_share_clone(shared_id)?;
            write_out_scalar(out_clone_id, id).map_err(|st| (st, "null out_clone_id pointer"))
        })
    }
}

/// Release a `Buffer`, `BufferLease`, or `SharedBuffer` handle.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_buffer_release(
    runtime: *mut MandrillRuntime,
    buf_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            rt.memory_pools.buffer_release(buf_id)
        })
    }
}

/// Allocate a bounded UTF-8 `effect::memory::Text` from `scope_id`.
///
/// # Safety
/// `runtime` and `out_text_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_text_alloc(
    runtime: *mut MandrillRuntime,
    scope_id: u64,
    capacity: usize,
    out_text_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let id = rt.memory_pools.text_alloc(scope_id, capacity)?;
            write_out_scalar(out_text_id, id).map_err(|st| (st, "null out_text_id pointer"))
        })
    }
}

/// Append validated UTF-8 text into `text_id` without truncation on overflow.
///
/// # Safety
/// `runtime` and `str_ptr..str_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_text_push(
    runtime: *mut MandrillRuntime,
    text_id: u64,
    str_ptr: *const u8,
    str_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let s = read_utf8(str_ptr, str_len).map_err(|st| (st, "invalid UTF-8 text input"))?;
            rt.memory_pools.text_push(text_id, s)
        })
    }
}

/// Read validated UTF-8 contents from `text_id`.
///
/// # Safety
/// `runtime` and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_text_read(
    runtime: *mut MandrillRuntime,
    text_id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let res = rt
                .memory_pools
                .text_read(text_id, |s| write_out_str(s, out_ptr, out_cap, out_len))?;
            res.map_err(|st| (st, "text_read output buffer underbudget"))
        })
    }
}

/// Release a `Text` handle back to its owning scope region.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_text_release(
    runtime: *mut MandrillRuntime,
    text_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            rt.memory_pools.text_release(text_id)
        })
    }
}

// ===========================================================================
// Regional `SlotPool<Buffer<'static>>`
// ===========================================================================

/// Prepare a `SlotPool<Buffer>` inside an unsealed `MemoryScope`.
///
/// # Safety
/// `runtime` and `out_pool_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_slot_pool_create(
    runtime: *mut MandrillRuntime,
    scope_id: u64,
    count: usize,
    buf_bytes: usize,
    out_pool_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let id = rt.memory_pools.slot_pool_create(scope_id, count, buf_bytes)?;
            write_out_scalar(out_pool_id, id).map_err(|st| (st, "null out_pool_id pointer"))
        })
    }
}

/// Check out a `BufferLease` from `pool_id` (usable with `mandrill_memory_buffer_*`).
///
/// # Safety
/// `runtime` and `out_buf_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_slot_pool_checkout(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    out_buf_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let id = rt.memory_pools.slot_pool_checkout(pool_id)?;
            write_out_scalar(out_buf_id, id).map_err(|st| (st, "null out_buf_id pointer"))
        })
    }
}

/// Read `MandrillSlotPoolUsage` counters for `pool_id`.
///
/// # Safety
/// `runtime` and `out_usage` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_slot_pool_usage(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    out_usage: *mut MandrillSlotPoolUsage,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let usage = rt.memory_pools.slot_pool_usage(pool_id)?;
            write_out_scalar(out_usage, usage).map_err(|st| (st, "null out_usage pointer"))
        })
    }
}

/// Close future checkouts on `pool_id`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_slot_pool_close(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            rt.memory_pools.slot_pool_close(pool_id)
        })
    }
}

/// Close and drop `pool_id`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_slot_pool_destroy(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            rt.memory_pools.slot_pool_destroy(pool_id)
        })
    }
}

// ===========================================================================
// Regional `FramePool<'static>`
// ===========================================================================

/// Prepare a typed `FramePool` inside an unsealed `MemoryScope`.
///
/// # Safety
/// `runtime` and `out_pool_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_frame_pool_create(
    runtime: *mut MandrillRuntime,
    scope_id: u64,
    count: usize,
    frame_bytes: usize,
    frame_align: usize,
    out_pool_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let id = rt
                .memory_pools
                .frame_pool_create(scope_id, count, frame_bytes, frame_align)?;
            write_out_scalar(out_pool_id, id).map_err(|st| (st, "null out_pool_id pointer"))
        })
    }
}

/// Reserve a pinned frame from `pool_id`.
///
/// # Safety
/// `runtime` and `out_frame_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_frame_pool_reserve(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    out_frame_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let id = rt.memory_pools.frame_pool_reserve(pool_id)?;
            write_out_scalar(out_frame_id, id).map_err(|st| (st, "null out_frame_id pointer"))
        })
    }
}

/// Write payload bytes into a reserved pinned frame.
///
/// # Safety
/// `runtime` and `data_ptr..data_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_frame_write(
    runtime: *mut MandrillRuntime,
    frame_id: u64,
    data_ptr: *const u8,
    data_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let bytes = read_bytes(data_ptr, data_len).map_err(|st| (st, "invalid frame data"))?;
            rt.memory_pools.frame_write(frame_id, bytes)
        })
    }
}

/// Read payload bytes from a reserved pinned frame.
///
/// # Safety
/// `runtime` and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_frame_read(
    runtime: *mut MandrillRuntime,
    frame_id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let res = rt
                .memory_pools
                .frame_read(frame_id, |slice| write_out_bytes(slice, out_ptr, out_cap, out_len))?;
            res.map_err(|st| (st, "frame_read output buffer underbudget"))
        })
    }
}

/// Release a reserved pinned frame back to its `FramePool`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_frame_release(
    runtime: *mut MandrillRuntime,
    frame_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            rt.memory_pools.frame_release(frame_id)
        })
    }
}

/// Read `MandrillSlotPoolUsage` counters for `FramePool` `pool_id`.
///
/// # Safety
/// `runtime` and `out_usage` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_frame_pool_usage(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
    out_usage: *mut MandrillSlotPoolUsage,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let usage = rt.memory_pools.frame_pool_usage(pool_id)?;
            write_out_scalar(out_usage, usage).map_err(|st| (st, "null out_usage pointer"))
        })
    }
}

/// Close future reservations on `FramePool` `pool_id`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_frame_pool_close(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            rt.memory_pools.frame_pool_close(pool_id)
        })
    }
}

/// Close and drop `FramePool` `pool_id`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_frame_pool_destroy(
    runtime: *mut MandrillRuntime,
    pool_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            rt.memory_pools.frame_pool_destroy(pool_id)
        })
    }
}

// ===========================================================================
// Regional `NativeAllocationDomain`
// ===========================================================================

/// Prepare a class-bounded `NativeAllocationDomain` inside an unsealed `MemoryScope`.
///
/// # Safety
/// `runtime` and `out_domain_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_native_domain_create(
    runtime: *mut MandrillRuntime,
    scope_id: u64,
    class_bytes: usize,
    class_align: usize,
    slots: usize,
    out_domain_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let id = rt
                .memory_pools
                .native_domain_create(scope_id, class_bytes, class_align, slots)?;
            write_out_scalar(out_domain_id, id).map_err(|st| (st, "null out_domain_id pointer"))
        })
    }
}

/// Allocate a raw class-bounded `NativeAllocation` from `domain_id`.
///
/// # Safety
/// `runtime` and `out_alloc_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_native_domain_alloc(
    runtime: *mut MandrillRuntime,
    domain_id: u64,
    bytes: usize,
    align: usize,
    out_alloc_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let id = rt.memory_pools.native_domain_alloc(domain_id, bytes, align)?;
            write_out_scalar(out_alloc_id, id).map_err(|st| (st, "null out_alloc_id pointer"))
        })
    }
}

/// Write bytes into a `NativeAllocation`.
///
/// # Safety
/// `runtime` and `data_ptr..data_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_native_alloc_write(
    runtime: *mut MandrillRuntime,
    alloc_id: u64,
    data_ptr: *const u8,
    data_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let bytes =
                read_bytes(data_ptr, data_len).map_err(|st| (st, "invalid native alloc data"))?;
            rt.memory_pools.native_alloc_write(alloc_id, bytes)
        })
    }
}

/// Read bytes from a `NativeAllocation`.
///
/// # Safety
/// `runtime` and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_native_alloc_read(
    runtime: *mut MandrillRuntime,
    alloc_id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            let res = rt
                .memory_pools
                .native_alloc_read(alloc_id, |s| write_out_bytes(s, out_ptr, out_cap, out_len))?;
            res.map_err(|st| (st, "native_alloc_read output buffer underbudget"))
        })
    }
}

/// Release a `NativeAllocation` back to its `NativeAllocationDomain`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_native_alloc_release(
    runtime: *mut MandrillRuntime,
    alloc_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            rt.memory_pools.native_alloc_release(alloc_id)
        })
    }
}

/// Close admission on `NativeAllocationDomain` `domain_id`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_native_domain_close(
    runtime: *mut MandrillRuntime,
    domain_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            rt.memory_pools.native_domain_close(domain_id)
        })
    }
}

/// Close and drop `NativeAllocationDomain` `domain_id`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_memory_native_domain_destroy(
    runtime: *mut MandrillRuntime,
    domain_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            rt.memory_pools.native_domain_destroy(domain_id)
        })
    }
}
