//! Shared zero-HTTP Rust FFI foundation for all sibling Mojo Effect packages.
//!
//! Provides consumer-owned `MojoRegionAllocator`, cross-runtime `WakeBridge` / `MojoWakeSlot`,
//! zero-copy `MojoBytesOwner`, regional handle placement (`regional_into_raw`/`regional_from_raw`),
//! and shared `SharedTokioHandle` / `StandaloneTokioRuntime` without pulling HTTP dependencies.

pub mod abi;
pub mod allocator;
pub mod tokio_runtime;
pub mod wake;

use crate::abi::{BridgeStatus, MojoAllocatorVTable, MojoTokioConfig};
use crate::allocator::{regional_as_ref, regional_from_raw, regional_into_raw};
use crate::tokio_runtime::{REGION_SHARED_TOKIO, SharedTokioHandle, StandaloneTokioRuntime};
use native_interop::catch_ffi;

/// Create a standalone regional `effect_tokio` runtime inside consumer's dedicated Mojo segment.
///
/// # Safety
/// `vtable` and `config` must be valid non-null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mojo_bridge_tokio_create(
    vtable: *const MojoAllocatorVTable,
    segment_bytes: usize,
    alignment: usize,
    config: *const MojoTokioConfig,
    out_status: *mut i32,
) -> *mut StandaloneTokioRuntime {
    let write_status = |st: BridgeStatus| {
        if !out_status.is_null() {
            // SAFETY: caller supplied writable `out_status`.
            unsafe { out_status.write(st.as_i32()) };
        }
    };
    catch_ffi(|| {
        if vtable.is_null() || config.is_null() {
            write_status(BridgeStatus::Invalid);
            return Ok(core::ptr::null_mut());
        }
        // SAFETY: validated non-null pointers.
        let (vt, cfg) = unsafe { (*vtable, *config) };
        match StandaloneTokioRuntime::create_raw(vt, segment_bytes, alignment, cfg) {
            Ok(rt) => {
                write_status(BridgeStatus::Ok);
                Ok(rt)
            }
            Err(st) => {
                write_status(st);
                Ok(core::ptr::null_mut())
            }
        }
    })
    .unwrap_or_else(|| {
        write_status(BridgeStatus::Defect);
        core::ptr::null_mut()
    })
}

/// Borrow a cloneable `SharedTokioHandle` from a `StandaloneTokioRuntime` for sibling packages.
///
/// Allocated directly inside the runtime's consumer-owned `REGION_SHARED_TOKIO` partition.
///
/// # Safety
/// `rt` must be a valid pointer returned by `mojo_bridge_tokio_create`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mojo_bridge_tokio_shared_handle(
    rt: *const StandaloneTokioRuntime,
) -> *mut SharedTokioHandle {
    catch_ffi(|| {
        // SAFETY: caller guarantees `rt` is a live handle from `mojo_bridge_tokio_create`.
        let Some(runtime) = (unsafe { regional_as_ref::<StandaloneTokioRuntime>(rt.cast()) })
        else {
            return Ok(core::ptr::null_mut());
        };
        let Ok(handle) = runtime.shared.try_clone() else {
            return Ok(core::ptr::null_mut());
        };
        let Ok(alloc) = runtime.memory.allocator(REGION_SHARED_TOKIO) else {
            return Ok(core::ptr::null_mut());
        };
        Ok(
            regional_into_raw(handle, alloc, REGION_SHARED_TOKIO).map_or(
                core::ptr::null_mut(),
                <*mut core::ffi::c_void>::cast::<SharedTokioHandle>,
            ),
        )
    })
    .unwrap_or(core::ptr::null_mut())
}

/// Destroy a cloned `SharedTokioHandle` allocated via `regional_into_raw`.
///
/// # Safety
/// `handle` must be null or a unique pointer returned by a `*_shared_handle` FFI function.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mojo_bridge_shared_tokio_destroy(handle: *mut SharedTokioHandle) {
    let _ = catch_ffi(|| {
        if !handle.is_null() {
            // SAFETY: caller transfers sole ownership of the regional `SharedTokioHandle`.
            drop(unsafe { regional_from_raw::<SharedTokioHandle>(handle.cast()) });
        }
        Ok(())
    });
}

/// Destroy a `StandaloneTokioRuntime` after draining all providers.
///
/// # Safety
/// `rt` must be null or a unique pointer returned by `mojo_bridge_tokio_create`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mojo_bridge_tokio_destroy(rt: *mut StandaloneTokioRuntime) {
    let _ = catch_ffi(|| {
        if !rt.is_null() {
            // SAFETY: caller transfers sole ownership of the regional `StandaloneTokioRuntime`.
            drop(unsafe { regional_from_raw::<StandaloneTokioRuntime>(rt.cast()) });
        }
        Ok(())
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use core::time::Duration;
    use std::alloc::{Global, Layout};
    use std::ffi::c_void;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct TestAllocState {
        allocs: AtomicUsize,
        deallocs: AtomicUsize,
        dropped: AtomicUsize,
    }

    unsafe extern "C" fn test_alloc(
        ctx: *mut c_void,
        size: usize,
        align: usize,
        err: *mut i32,
    ) -> *mut u8 {
        let state = unsafe { &*ctx.cast::<TestAllocState>() };
        let Ok(layout) = Layout::from_size_align(size, align) else {
            unsafe { *err = BridgeStatus::Invalid.as_i32() };
            return core::ptr::null_mut();
        };
        std::alloc::Allocator::allocate(&Global, layout).map_or_else(
            |_| {
                unsafe { *err = BridgeStatus::MemoryBudget.as_i32() };
                core::ptr::null_mut()
            },
            |ptr| {
                state.allocs.fetch_add(1, Ordering::SeqCst);
                ptr.as_ptr().cast::<u8>()
            },
        )
    }

    unsafe extern "C" fn test_dealloc(ctx: *mut c_void, ptr: *mut u8, size: usize, align: usize) {
        let state = unsafe { &*ctx.cast::<TestAllocState>() };
        if let (Some(nn), Ok(layout)) = (
            std::ptr::NonNull::new(ptr),
            Layout::from_size_align(size, align),
        ) {
            unsafe { std::alloc::Allocator::deallocate(&Global, nn, layout) };
            state.deallocs.fetch_add(1, Ordering::SeqCst);
        }
    }

    unsafe extern "C" fn test_drop_ctx(ctx: *mut c_void) {
        let state = unsafe { &*ctx.cast::<TestAllocState>() };
        state.dropped.fetch_add(1, Ordering::SeqCst);
    }

    fn valid_test_config(install_os_signal_cancel: u8) -> MojoTokioConfig {
        MojoTokioConfig {
            worker_threads: 2,
            max_blocking_threads: 2,
            task_admission_limit: 8,
            blocking_admission_limit: 4,
            prepared_timers: 4,
            install_os_signal_cancel,
            pad: [0; 3],
            diag_entries: 16,
            diag_messages: 16,
            diag_bytes_per_message: 128,
            diag_snapshots: 1,
        }
    }

    fn test_vtable(state: &TestAllocState) -> MojoAllocatorVTable {
        MojoAllocatorVTable {
            ctx: core::ptr::from_ref(state).cast_mut().cast::<c_void>(),
            allocate: test_alloc,
            deallocate: test_dealloc,
            drop_ctx: test_drop_ctx,
        }
    }

    #[test]
    fn standalone_tokio_runtime_allocates_and_reclaims_cleanly() {
        let state = Box::new(TestAllocState {
            allocs: AtomicUsize::new(0),
            deallocs: AtomicUsize::new(0),
            dropped: AtomicUsize::new(0),
        });
        let vtable = test_vtable(&state);
        let cfg = valid_test_config(1);
        let mut status = -1;
        let rt = unsafe {
            mojo_bridge_tokio_create(
                &raw const vtable,
                1024 * 1024,
                64,
                &raw const cfg,
                &raw mut status,
            )
        };
        assert_eq!(status, BridgeStatus::Ok.as_i32());
        assert!(!rt.is_null());
        let shared = unsafe { mojo_bridge_tokio_shared_handle(rt) };
        assert!(!shared.is_null());
        // Verify regional `TokioClock::sleep` via prepared timer frames + `block_on_safe`!
        let shared_ref = unsafe { &*shared };
        let cancel = shared_ref.cancellation.try_clone().ok();
        assert!(cancel.is_some());
        if let Some(cancel) = cancel {
            let slept = shared_ref.sleep(Duration::from_millis(1), cancel);
            assert!(slept.is_ok());
            if let Ok(fut) = slept {
                let tick = shared_ref.block_on_safe(fut);
                assert!(tick.is_ok());
            }
        }
        unsafe { mojo_bridge_shared_tokio_destroy(shared) };
        unsafe { mojo_bridge_tokio_destroy(rt) };
        assert_eq!(state.allocs.load(Ordering::SeqCst), 1);
        assert_eq!(state.deallocs.load(Ordering::SeqCst), 1);
        assert_eq!(state.dropped.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn early_config_error_still_runs_vtable_drop_ctx() {
        let base = valid_test_config(0);
        let bad_configs = [
            MojoTokioConfig {
                worker_threads: 1, // invalid (< 2)
                ..base
            },
            MojoTokioConfig {
                diag_entries: 0,
                ..base
            },
            MojoTokioConfig {
                diag_messages: 0,
                ..base
            },
            MojoTokioConfig {
                diag_bytes_per_message: 0,
                ..base
            },
            MojoTokioConfig {
                diag_snapshots: 0,
                ..base
            },
        ];
        for bad_cfg in bad_configs {
            let state = Box::new(TestAllocState {
                allocs: AtomicUsize::new(0),
                deallocs: AtomicUsize::new(0),
                dropped: AtomicUsize::new(0),
            });
            let vtable = test_vtable(&state);
            let mut status = -1;
            let rt = unsafe {
                mojo_bridge_tokio_create(
                    &raw const vtable,
                    1024 * 1024,
                    64,
                    &raw const bad_cfg,
                    &raw mut status,
                )
            };
            assert_eq!(status, BridgeStatus::Config.as_i32());
            assert!(rt.is_null());
            assert_eq!(state.allocs.load(Ordering::SeqCst), 0);
            assert_eq!(state.dropped.load(Ordering::SeqCst), 1);
        }
    }

    #[test]
    fn exact_floor_shared_tokio_demand_fits_and_rejects_one_byte_less() {
        let cfg = valid_test_config(0);
        let exact = StandaloneTokioRuntime::min_segment_bytes(&cfg, 64);
        assert!(exact.is_ok());
        let min_bytes = exact.unwrap_or(0);
        assert!(min_bytes > 0);

        // Exact-fit Rust `StandaloneTokioRuntime::create(..., min_bytes, ...)` succeeds.
        {
            let state = Box::new(TestAllocState {
                allocs: AtomicUsize::new(0),
                deallocs: AtomicUsize::new(0),
                dropped: AtomicUsize::new(0),
            });
            let created = StandaloneTokioRuntime::create(test_vtable(&state), min_bytes, 64, cfg);
            assert!(created.is_ok());
            if let Ok(rt) = created {
                let cloned = rt.shared.try_clone();
                assert!(cloned.is_ok());
                if let Ok(handle) = cloned {
                    let cancel = handle.cancellation.try_clone().ok();
                    assert!(cancel.is_some());
                    if let Some(cancel) = cancel {
                        let slept = handle.sleep(Duration::from_millis(1), cancel);
                        assert!(slept.is_ok());
                        if let Ok(fut) = slept {
                            assert!(handle.block_on_safe(fut).is_ok());
                        }
                    }
                    drop(handle);
                }
                drop(rt);
            }
            assert_eq!(state.allocs.load(Ordering::SeqCst), 1);
            assert_eq!(state.deallocs.load(Ordering::SeqCst), 1);
            assert_eq!(state.dropped.load(Ordering::SeqCst), 1);
        }

        // `min_bytes - 1` is refused cleanly with `BridgeStatus::MemoryBudget` and runs `drop_ctx`.
        {
            let state = Box::new(TestAllocState {
                allocs: AtomicUsize::new(0),
                deallocs: AtomicUsize::new(0),
                dropped: AtomicUsize::new(0),
            });
            let rejected =
                StandaloneTokioRuntime::create(test_vtable(&state), min_bytes - 1, 64, cfg);
            assert!(matches!(rejected, Err(BridgeStatus::MemoryBudget)));
            assert_eq!(state.allocs.load(Ordering::SeqCst), 0);
            assert_eq!(state.deallocs.load(Ordering::SeqCst), 0);
            assert_eq!(state.dropped.load(Ordering::SeqCst), 1);
        }

        // Exact-fit C-ABI `mojo_bridge_tokio_create` + `mojo_bridge_tokio_shared_handle` succeeds.
        {
            let state = Box::new(TestAllocState {
                allocs: AtomicUsize::new(0),
                deallocs: AtomicUsize::new(0),
                dropped: AtomicUsize::new(0),
            });
            let vtable = test_vtable(&state);
            let mut status = -1;
            let rt = unsafe {
                mojo_bridge_tokio_create(
                    &raw const vtable,
                    min_bytes,
                    64,
                    &raw const cfg,
                    &raw mut status,
                )
            };
            assert_eq!(status, BridgeStatus::Ok.as_i32());
            assert!(!rt.is_null());
            let shared = unsafe { mojo_bridge_tokio_shared_handle(rt) };
            assert!(!shared.is_null());
            unsafe { mojo_bridge_shared_tokio_destroy(shared) };
            unsafe { mojo_bridge_tokio_destroy(rt) };
            assert_eq!(state.allocs.load(Ordering::SeqCst), 1);
            assert_eq!(state.deallocs.load(Ordering::SeqCst), 1);
            assert_eq!(state.dropped.load(Ordering::SeqCst), 1);
        }
    }

    #[test]
    fn shared_tokio_demand_rejects_one_byte_less_zero_capacities_and_undersized_alignment() {
        assert_eq!(
            crate::tokio_runtime::timer_frame_layout(),
            Ok(effect_tokio::TokioClock::sleep_frame_layout())
        );

        let cfg = valid_test_config(0);
        let min_bytes = StandaloneTokioRuntime::min_segment_bytes(&cfg, 64).unwrap_or(0);
        assert!(min_bytes > 0);

        // C-ABI `min_bytes - 1` returns null + `BridgeStatus::MemoryBudget`.
        let state = Box::new(TestAllocState {
            allocs: AtomicUsize::new(0),
            deallocs: AtomicUsize::new(0),
            dropped: AtomicUsize::new(0),
        });
        let vtable = test_vtable(&state);
        let mut status = -1;
        let rt = unsafe {
            mojo_bridge_tokio_create(
                &raw const vtable,
                min_bytes - 1,
                64,
                &raw const cfg,
                &raw mut status,
            )
        };
        assert_eq!(status, BridgeStatus::MemoryBudget.as_i32());
        assert!(rt.is_null());
        assert_eq!(state.allocs.load(Ordering::SeqCst), 0);
        assert_eq!(state.dropped.load(Ordering::SeqCst), 1);

        // Zero capacity fields are rejected with `MemoryError::InvalidLayout`.
        let invalid_cfgs = [
            MojoTokioConfig {
                max_blocking_threads: 0,
                ..cfg
            },
            MojoTokioConfig {
                task_admission_limit: 0,
                ..cfg
            },
            MojoTokioConfig {
                blocking_admission_limit: 0,
                ..cfg
            },
            MojoTokioConfig {
                diag_entries: 0,
                ..cfg
            },
            MojoTokioConfig {
                diag_messages: 0,
                ..cfg
            },
            MojoTokioConfig {
                diag_bytes_per_message: 0,
                ..cfg
            },
            MojoTokioConfig {
                diag_snapshots: 0,
                ..cfg
            },
        ];
        for bad in invalid_cfgs {
            assert_eq!(
                StandaloneTokioRuntime::min_segment_bytes(&bad, 64),
                Err(effect::memory::MemoryError::InvalidLayout)
            );
        }

        // Undersized alignment is rejected explicitly with `UnsupportedAlignment`.
        assert!(matches!(
            StandaloneTokioRuntime::min_segment_bytes(&cfg, 1),
            Err(effect::memory::MemoryError::UnsupportedAlignment { .. })
        ));
    }
}
