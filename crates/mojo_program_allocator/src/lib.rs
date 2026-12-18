//! Optional unified executable-root `#[global_allocator]` shim for Mojo Effect consumers.
//!
//! NEVER linked by library crates or `.mojoc` packages. Only a final consumer executable that
//! explicitly opts into `mojo-effect-bundle`'s `program-allocator` (and optionally
//! `aws-lc-allocator`) feature links this crate to route Rust's residual global heap allocations
//! and AWS-LC native crypto allocations into a consumer-funded `R` process region.

use core::mem::{align_of, size_of};
use effect::memory::{
    Bytes, Memory, MemoryError, MemoryPlan, MemoryPolicy, Partition, ProgramAllocator,
    ProgramAllocatorError, ProgramAllocatorUsage, RegionId, StaticBootstrap,
};
#[cfg(feature = "aws-lc-allocator")]
use effect_sql::native_allocator::{
    AWS_LC_REQUIRED_ALIGNMENT, AwsLcAllocator, AwsLcInstallError, install_aws_lc_allocator,
};
use native_interop::catch_ffi;
use std::alloc::{AllocError, Allocator, Layout};
use std::ffi::c_void;
use std::ptr::NonNull;
use std::sync::OnceLock;

include!(concat!(env!("OUT_DIR"), "/bootstrap_config.rs"));

/// Partition identity used when activated through `asgi_activate_rust_global_allocator`.
const PROCESS_REGION: RegionId = RegionId::named("asgi.host.process");

/// Partition identity used when activated through `effect_sql_install_aws_lc_allocator`.
#[cfg(feature = "aws-lc-allocator")]
const AWS_LC_REGION: RegionId = RegionId::named("sql.aws_lc.process");

/// Status code: operation succeeded (`AsgiStatus::Ok` / `AWS_LC_OK`).
pub const STATUS_OK: i32 = 0;
/// Status code: invalid pointer, non-power-of-two alignment, zero size, or duplicate activation.
pub const STATUS_INVALID: i32 = 2;
/// Status code: region preparation refused due to layout/slot constraints.
pub const STATUS_MEMORY_NO_SLOT: i32 = 3;
/// Status code: consumer region budget insufficient for control + payload.
pub const STATUS_MEMORY_BUDGET: i32 = 5;
/// Status code: unexpected panic caught at the C-ABI boundary.
pub const STATUS_DEFECT: i32 = 12;

/// Status code returned by AWS-LC entrypoints on success.
#[cfg(feature = "aws-lc-allocator")]
pub const AWS_LC_OK: i32 = STATUS_OK;
/// Status code returned by AWS-LC entrypoints for invalid arguments.
#[cfg(feature = "aws-lc-allocator")]
pub const AWS_LC_ERR_INVALID: i32 = STATUS_INVALID;
/// Status code returned by AWS-LC entrypoints on targets outside audited macOS `aarch64`/`x86_64`.
#[cfg(feature = "aws-lc-allocator")]
pub const AWS_LC_ERR_UNSUPPORTED_TARGET: i32 = 3;
/// Status code returned when active or requested alignment is below `AWS_LC_REQUIRED_ALIGNMENT`.
#[cfg(feature = "aws-lc-allocator")]
pub const AWS_LC_ERR_INSUFFICIENT_ALIGNMENT: i32 = 4;
/// Status code returned when consumer region memory budget is exceeded.
#[cfg(feature = "aws-lc-allocator")]
pub const AWS_LC_ERR_MEMORY_BUDGET: i32 = STATUS_MEMORY_BUDGET;
/// Status code returned when activation or AWS-LC hook installation was already attempted.
#[cfg(feature = "aws-lc-allocator")]
pub const AWS_LC_ERR_ALREADY_ATTEMPTED: i32 = 6;
/// Status code returned when AWS-LC rejected `CRYPTO_set_mem_functions`.
#[cfg(feature = "aws-lc-allocator")]
pub const AWS_LC_ERR_NATIVE_REFUSED: i32 = 7;
/// Status code returned when `asgi_install_aws_lc_on_active_allocator` is called before activation.
#[cfg(feature = "aws-lc-allocator")]
pub const AWS_LC_ERR_NOT_ACTIVATED: i32 = 8;
/// Status code returned when an unexpected panic is caught at the AWS-LC C-ABI boundary.
#[cfg(feature = "aws-lc-allocator")]
pub const AWS_LC_ERR_DEFECT: i32 = STATUS_DEFECT;

/// Static bootstrap storage serving bounded pre-activation allocations using OS page alignment.
static BOOTSTRAP: StaticBootstrap<BOOTSTRAP_BYTES> = StaticBootstrap::new();

/// Single process-wide executable-root `ProgramAllocator` shared by Rust and optional AWS-LC hooks.
#[global_allocator]
static GLOBAL: ProgramAllocator = ProgramAllocator::with_bootstrap(&BOOTSTRAP);

/// Permanent sealed root `Memory<'static>` handle retained without `Box::leak`.
static ACTIVATED_MEMORY: OnceLock<Memory<'static>> = OnceLock::new();

/// Observation capability retained after one-time AWS-LC native hook installation.
#[cfg(feature = "aws-lc-allocator")]
static INSTALLED_AWS_LC_CAP: OnceLock<AwsLcAllocator> = OnceLock::new();

/// Callback vtable matching `AsgiAllocatorVTable` / `MojoAllocatorVTable`.
#[repr(C)]
pub struct ProgramRegionVTable {
    /// Opaque consumer region allocator context pointer.
    pub ctx: *mut c_void,
    /// Allocate `(size, align)` bytes from the consumer's dedicated region.
    pub allocate: unsafe extern "C" fn(*mut c_void, usize, usize, *mut i32) -> *mut u8,
    /// Return a previously allocated block to the consumer's dedicated region.
    pub deallocate: unsafe extern "C" fn(*mut c_void, *mut u8, usize, usize),
    /// Drop the consumer allocator context once all retained handles release.
    pub drop_ctx: unsafe extern "C" fn(*mut c_void),
}

/// Rust `Allocator` adapter forwarding root segment backing to the consumer's Mojo region.
struct ConsumerRegionAllocator {
    /// Copied C-ABI vtable callbacks for the consumer region.
    vtable: ProgramRegionVTable,
}

// SAFETY: Mojo's `RegionAllocator` synchronizes metadata under `BlockingSpinLock`.
#[allow(clippy::non_send_fields_in_send_ty)]
unsafe impl Send for ConsumerRegionAllocator {}
unsafe impl Sync for ConsumerRegionAllocator {}

unsafe impl Allocator for ConsumerRegionAllocator {
    fn allocate(&self, layout: Layout) -> Result<NonNull<[u8]>, AllocError> {
        if layout.size() == 0 {
            let align = core::num::NonZeroUsize::new(layout.align()).ok_or(AllocError)?;
            return Ok(NonNull::slice_from_raw_parts(
                NonNull::without_provenance(align),
                0,
            ));
        }
        let mut err: i32 = 0;
        // SAFETY: `self.vtable` callbacks and `ctx` remain valid for the lifetime of this allocator.
        let ptr = unsafe {
            (self.vtable.allocate)(self.vtable.ctx, layout.size(), layout.align(), &raw mut err)
        };
        let non_null = NonNull::new(ptr).ok_or(AllocError)?;
        Ok(NonNull::slice_from_raw_parts(non_null, layout.size()))
    }

    unsafe fn deallocate(&self, ptr: NonNull<u8>, layout: Layout) {
        if layout.size() == 0 {
            return;
        }
        // SAFETY: caller returns a live block originally allocated by `self.vtable.allocate`.
        unsafe {
            (self.vtable.deallocate)(self.vtable.ctx, ptr.as_ptr(), layout.size(), layout.align());
        }
    }
}

impl Drop for ConsumerRegionAllocator {
    fn drop(&mut self) {
        // SAFETY: `self` is the sole owner of this vtable context reference.
        unsafe { (self.vtable.drop_ctx)(self.vtable.ctx) };
    }
}

/// C-ABI usage snapshot for the optional executable-root `ProgramAllocator`.
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct AsgiProgramAllocatorUsage {
    /// Total allocation attempts routed through `GLOBAL`.
    pub allocation_calls: usize,
    /// Total allocation attempts refused by bootstrap or active process region.
    pub refused_calls: usize,
    /// Total deallocations routed through `GLOBAL`.
    pub deallocation_calls: usize,
    /// Live requested payload bytes currently outstanding.
    pub live_payload_bytes: usize,
    /// Peak observed live requested payload bytes.
    pub high_water_payload_bytes: usize,
    /// Static bootstrap object capacity in bytes.
    pub bootstrap_reserved_bytes: usize,
    /// Activated consumer process partition allowance in bytes.
    pub process_reserved_bytes: usize,
}

/// C-ABI usage snapshot combining `ProgramAllocator` and native AWS-LC allocation counters.
#[cfg(feature = "aws-lc-allocator")]
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct SqlAwsLcAllocatorUsage {
    /// Total allocation attempts routed through `GLOBAL`.
    pub allocation_calls: usize,
    /// Total allocation attempts refused by bootstrap or active process region.
    pub refused_calls: usize,
    /// Total deallocations routed through `GLOBAL`.
    pub deallocation_calls: usize,
    /// Live requested payload bytes currently outstanding.
    pub live_payload_bytes: usize,
    /// Peak observed live requested payload bytes.
    pub high_water_payload_bytes: usize,
    /// Static bootstrap object capacity in bytes.
    pub bootstrap_reserved_bytes: usize,
    /// Activated consumer process partition allowance in bytes.
    pub process_reserved_bytes: usize,
    /// Native AWS-LC callback allocations admitted through `CRYPTO_set_mem_functions`.
    pub native_aws_lc_allocation_calls: usize,
}

/// Typed internal activation failure distinguished between budget, double-activation, and layout.
enum ActivateError {
    /// Consumer region budget was insufficient for `MemoryPlan` control + backing.
    Budget,
    /// `GLOBAL` was already activated by an earlier caller.
    AlreadyActivated,
    /// Region preparation failed due to layout, alignment, or consumer refusal.
    Memory,
}

/// Prepare and seal a single-partition `Memory<'static>` in the consumer's region and activate `GLOBAL`.
fn activate_global_region(
    vtable_ref: &ProgramRegionVTable,
    region: RegionId,
    total_bytes: usize,
    alignment: usize,
) -> Result<(), ActivateError> {
    let allocator = ConsumerRegionAllocator {
        vtable: ProgramRegionVTable {
            ctx: vtable_ref.ctx,
            allocate: vtable_ref.allocate,
            deallocate: vtable_ref.deallocate,
            drop_ctx: vtable_ref.drop_ctx,
        },
    };
    let partitions = [Partition {
        id: region,
        capacity: Bytes::new(total_bytes),
    }];
    let prepared = MemoryPlan::new(Bytes::new(total_bytes), &partitions)
        .and_then(|plan| {
            plan.policy(MemoryPolicy::BoundedAllocation)
                .alignment(alignment)
        })
        .and_then(|plan| plan.metadata(region))
        .and_then(|plan| plan.prepare_in(allocator));
    let memory = prepared
        .map_err(|err| {
            if matches!(err, MemoryError::BudgetExceeded { .. }) {
                ActivateError::Budget
            } else {
                ActivateError::Memory
            }
        })?
        .seal();
    match GLOBAL.activate(&memory, region) {
        Ok(()) => {
            let _ = ACTIVATED_MEMORY.set(memory);
            Ok(())
        }
        Err(ProgramAllocatorError::AlreadyActivated) => Err(ActivateError::AlreadyActivated),
        Err(ProgramAllocatorError::Memory(_)) => Err(ActivateError::Memory),
    }
}

/// Map `AwsLcInstallError` into stable C-ABI `AWS_LC_ERR_*` status codes.
#[cfg(feature = "aws-lc-allocator")]
const fn map_aws_lc_error(err: AwsLcInstallError) -> i32 {
    match err {
        AwsLcInstallError::NotActivated => AWS_LC_ERR_NOT_ACTIVATED,
        AwsLcInstallError::InsufficientAlignment { .. } => AWS_LC_ERR_INSUFFICIENT_ALIGNMENT,
        AwsLcInstallError::UnsupportedTarget => AWS_LC_ERR_UNSUPPORTED_TARGET,
        AwsLcInstallError::AlreadyAttempted => AWS_LC_ERR_ALREADY_ATTEMPTED,
        AwsLcInstallError::NativeRefused => AWS_LC_ERR_NATIVE_REFUSED,
    }
}

/// Install the pinned AWS-LC native allocator hook onto the already-activated `GLOBAL`.
#[cfg(feature = "aws-lc-allocator")]
unsafe fn install_aws_lc_on_global() -> i32 {
    // SAFETY: caller satisfies process-startup precondition before any AWS-LC allocation.
    match unsafe { install_aws_lc_allocator(&GLOBAL) } {
        Ok(cap) => {
            let _ = INSTALLED_AWS_LC_CAP.set(cap);
            AWS_LC_OK
        }
        Err(err) => map_aws_lc_error(err),
    }
}

/// Activate the executable-root `ProgramAllocator` inside a consumer-funded Mojo `R` segment.
///
/// Returns `0` on success, or a non-zero error code on refusal / double-activation.
///
/// # Safety
/// `vtable` must be a valid non-null pointer to an initialized `ProgramRegionVTable`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_activate_rust_global_allocator(
    vtable: *const ProgramRegionVTable,
    total_bytes: usize,
    alignment: usize,
) -> i32 {
    let Some(code) = catch_ffi(|| {
        // SAFETY: caller guarantees `vtable` is readable if non-null.
        let Some(vtable_ref) = (unsafe { vtable.as_ref() }) else {
            return Ok(STATUS_INVALID);
        };
        if total_bytes == 0 || !alignment.is_power_of_two() {
            return Ok(STATUS_INVALID);
        }
        match activate_global_region(vtable_ref, PROCESS_REGION, total_bytes, alignment) {
            Ok(()) => Ok(STATUS_OK),
            Err(ActivateError::Budget) => Ok(STATUS_MEMORY_BUDGET),
            Err(ActivateError::AlreadyActivated) => Ok(STATUS_INVALID),
            Err(ActivateError::Memory) => Ok(STATUS_MEMORY_NO_SLOT),
        }
    }) else {
        return STATUS_DEFECT;
    };
    code
}

/// Snapshot global allocator counters for unified memory reporting.
///
/// # Safety
/// `out_usage` must be a valid writable pointer to `AsgiProgramAllocatorUsage`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_rust_global_allocator_usage(
    out_usage: *mut AsgiProgramAllocatorUsage,
) -> i32 {
    let Some(code) = catch_ffi(|| {
        // SAFETY: caller guarantees `out_usage` is writable if non-null.
        let Some(out) = (unsafe { out_usage.as_mut() }) else {
            return Ok(STATUS_INVALID);
        };
        let usage: ProgramAllocatorUsage = GLOBAL.usage();
        *out = AsgiProgramAllocatorUsage {
            allocation_calls: usage.allocation_calls,
            refused_calls: usage.refused_calls,
            deallocation_calls: usage.deallocation_calls,
            live_payload_bytes: usage.live_payload.get(),
            high_water_payload_bytes: usage.high_water_payload.get(),
            bootstrap_reserved_bytes: usage.bootstrap_reserved.get(),
            process_reserved_bytes: usage.process_reserved.get(),
        };
        Ok(STATUS_OK)
    }) else {
        return STATUS_DEFECT;
    };
    code
}

/// Install the pinned AWS-LC native allocator callback onto the ALREADY-activated `GLOBAL`
/// `ProgramAllocator` without re-activating it.
///
/// Requires `asgi_activate_rust_global_allocator` to have succeeded with
/// `alignment >= effect_sql::native_allocator::AWS_LC_REQUIRED_ALIGNMENT`.
///
/// # Safety
/// Must be called ONCE at executable startup BEFORE any AWS-LC crypto, TLS, or SQL sync
/// allocations occur.
#[cfg(feature = "aws-lc-allocator")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_install_aws_lc_on_active_allocator() -> i32 {
    let Some(code) = catch_ffi(|| {
        // SAFETY: caller satisfies process-startup precondition before any AWS-LC allocation.
        Ok(unsafe { install_aws_lc_on_global() })
    }) else {
        return AWS_LC_ERR_DEFECT;
    };
    code
}

/// Activate the shared `ProgramAllocator` (`alignment >= AWS_LC_REQUIRED_ALIGNMENT`) and install
/// the pinned AWS-LC native allocator callback on the SAME `GLOBAL` allocator.
///
/// Returns `0` on success, `AWS_LC_ERR_UNSUPPORTED_TARGET` (3) on unsupported targets, or a typed
/// refusal code on alignment, budget, or double-install failure.
///
/// # Safety
/// Must be called ONCE at executable startup BEFORE any AWS-LC crypto, TLS, or SQL sync
/// allocations occur. `vtable` must be a valid non-null pointer to `ProgramRegionVTable`.
#[cfg(feature = "aws-lc-allocator")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_install_aws_lc_allocator(
    vtable: *const ProgramRegionVTable,
    total_bytes: usize,
    alignment: usize,
) -> i32 {
    let Some(code) = catch_ffi(|| {
        // SAFETY: caller guarantees `vtable` is readable if non-null.
        let Some(vtable_ref) = (unsafe { vtable.as_ref() }) else {
            return Ok(AWS_LC_ERR_INVALID);
        };
        if total_bytes == 0 || !alignment.is_power_of_two() {
            return Ok(AWS_LC_ERR_INVALID);
        }
        if alignment < AWS_LC_REQUIRED_ALIGNMENT {
            return Ok(AWS_LC_ERR_INSUFFICIENT_ALIGNMENT);
        }
        match activate_global_region(vtable_ref, AWS_LC_REGION, total_bytes, alignment) {
            Ok(()) => {}
            Err(ActivateError::Budget) => return Ok(AWS_LC_ERR_MEMORY_BUDGET),
            Err(ActivateError::AlreadyActivated) => return Ok(AWS_LC_ERR_ALREADY_ATTEMPTED),
            Err(ActivateError::Memory) => return Ok(AWS_LC_ERR_INVALID),
        }
        // SAFETY: caller satisfies process-startup precondition before any AWS-LC allocation.
        Ok(unsafe { install_aws_lc_on_global() })
    }) else {
        return AWS_LC_ERR_DEFECT;
    };
    code
}

/// Snapshot unified `ProgramAllocator` and native AWS-LC allocation counters from `GLOBAL`.
///
/// # Safety
/// `out_usage` must be a valid writable pointer to `SqlAwsLcAllocatorUsage`.
#[cfg(feature = "aws-lc-allocator")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_aws_lc_allocator_usage(
    out_usage: *mut SqlAwsLcAllocatorUsage,
) -> i32 {
    let Some(code) = catch_ffi(|| {
        // SAFETY: caller guarantees `out_usage` is writable if non-null.
        let Some(out) = (unsafe { out_usage.as_mut() }) else {
            return Ok(AWS_LC_ERR_INVALID);
        };
        let usage: ProgramAllocatorUsage = GLOBAL.usage();
        let native_calls = INSTALLED_AWS_LC_CAP
            .get()
            .map_or(0, AwsLcAllocator::native_allocation_calls);
        *out = SqlAwsLcAllocatorUsage {
            allocation_calls: usage.allocation_calls,
            refused_calls: usage.refused_calls,
            deallocation_calls: usage.deallocation_calls,
            live_payload_bytes: usage.live_payload.get(),
            high_water_payload_bytes: usage.high_water_payload.get(),
            bootstrap_reserved_bytes: usage.bootstrap_reserved.get(),
            process_reserved_bytes: usage.process_reserved.get(),
            native_aws_lc_allocation_calls: native_calls,
        };
        Ok(AWS_LC_OK)
    }) else {
        return AWS_LC_ERR_DEFECT;
    };
    code
}

/// Compile-time C-ABI layout verification for allocator structs.
const _: () = {
    const PTR: usize = size_of::<usize>();
    assert!(size_of::<ProgramRegionVTable>() == 4 * PTR);
    assert!(align_of::<ProgramRegionVTable>() == align_of::<usize>());
    assert!(size_of::<AsgiProgramAllocatorUsage>() == 7 * PTR);
    assert!(align_of::<AsgiProgramAllocatorUsage>() == align_of::<usize>());
    #[cfg(feature = "aws-lc-allocator")]
    {
        assert!(size_of::<SqlAwsLcAllocatorUsage>() == 8 * PTR);
        assert!(align_of::<SqlAwsLcAllocatorUsage>() == align_of::<usize>());
    }
};
