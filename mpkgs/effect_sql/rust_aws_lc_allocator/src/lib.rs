//! Optional standalone executable-root AWS-LC + `ProgramAllocator` shim for `mpkgs/effect_sql`.
//!
//! NEVER linked by `effect_sql_bridge` (`libeffect_sql_bridge.a` or `effect_sql.mojoc`).
//! Only a final consumer executable that explicitly opts into `effect-sql/aws-lc-allocator`
//! (without already linking `asgi_rust_program_allocator` with feature `aws-lc-allocator`)
//! links this archive at process startup BEFORE creating crypto providers, sync connections,
//! or worker threads.
//!
//! Activates a consumer-funded `ProgramAllocator` (aligned to at least
//! `effect_sql::native_allocator::AWS_LC_REQUIRED_ALIGNMENT`) and installs
//! `effect_sql::native_allocator::install_aws_lc_allocator` on audited non-FIPS macOS
//! `aarch64`/`x86_64` (returning `AWS_LC_ERR_UNSUPPORTED_TARGET` cleanly on other targets).

use core::mem::{align_of, size_of};
use effect::memory::{
    Bytes, Memory, MemoryError, MemoryPlan, MemoryPolicy, Partition, ProgramAllocator,
    ProgramAllocatorUsage, RegionId, StaticBootstrap,
};
use effect_sql::native_allocator::{
    AWS_LC_REQUIRED_ALIGNMENT, AwsLcAllocator, AwsLcInstallError, install_aws_lc_allocator,
};
use native_interop::catch_ffi;
use std::alloc::{AllocError, Allocator, Layout};
use std::ffi::c_void;
use std::ptr::NonNull;
use std::sync::OnceLock;

include!(concat!(env!("OUT_DIR"), "/bootstrap_config.rs"));

/// Partition identity used by the standalone SQL AWS-LC process allocator.
const AWS_LC_REGION: RegionId = RegionId::named("sql.aws_lc.process");

/// Static bootstrap storage serving bounded pre-activation allocations using OS page alignment.
static BOOTSTRAP: StaticBootstrap<BOOTSTRAP_BYTES> = StaticBootstrap::new();

/// Process-wide executable-root `ProgramAllocator` funded from consumer `R`.
#[global_allocator]
static GLOBAL: ProgramAllocator = ProgramAllocator::with_bootstrap(&BOOTSTRAP);

/// Permanent sealed root `Memory<'static>` handle retained without `Box::leak`.
static ACTIVATED_MEMORY: OnceLock<Memory<'static>> = OnceLock::new();

/// Observation capability retained after one-time AWS-LC native hook installation.
static INSTALLED_CAP: OnceLock<AwsLcAllocator> = OnceLock::new();

/// Status code returned when activation and AWS-LC callback installation succeed.
pub const AWS_LC_OK: i32 = 0;
/// Status code returned for null pointers, zero budget, or non-power-of-two alignment.
pub const AWS_LC_ERR_INVALID: i32 = 2;
/// Status code returned on targets outside audited non-FIPS macOS `aarch64`/`x86_64`.
pub const AWS_LC_ERR_UNSUPPORTED_TARGET: i32 = 3;
/// Status code returned when `alignment < effect_sql::native_allocator::AWS_LC_REQUIRED_ALIGNMENT`.
pub const AWS_LC_ERR_INSUFFICIENT_ALIGNMENT: i32 = 4;
/// Status code returned when consumer region budget cannot fit control + backing.
pub const AWS_LC_ERR_MEMORY_BUDGET: i32 = 5;
/// Status code returned on duplicate activation or repeat AWS-LC installation attempt.
pub const AWS_LC_ERR_ALREADY_ATTEMPTED: i32 = 6;
/// Status code returned when AWS-LC rejected `CRYPTO_set_mem_functions`.
pub const AWS_LC_ERR_NATIVE_REFUSED: i32 = 7;
/// Status code returned when `ProgramAllocator` was not activated before AWS-LC installation.
pub const AWS_LC_ERR_NOT_ACTIVATED: i32 = 8;
/// Status code returned when an unexpected panic is caught at the C-ABI boundary.
pub const AWS_LC_ERR_DEFECT: i32 = 12;

/// Callback vtable matching `MojoAllocatorVTable` in `include/effect_sql_bridge.h`.
#[repr(C)]
pub struct AwsLcRegionVTable {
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
    vtable: AwsLcRegionVTable,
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

/// C-ABI usage snapshot for the optional executable-root AWS-LC + `ProgramAllocator` shim.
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

/// Map `AwsLcInstallError` into stable C-ABI `AWS_LC_ERR_*` status codes.
const fn map_aws_lc_error(err: AwsLcInstallError) -> i32 {
    match err {
        AwsLcInstallError::NotActivated => AWS_LC_ERR_NOT_ACTIVATED,
        AwsLcInstallError::InsufficientAlignment { .. } => AWS_LC_ERR_INSUFFICIENT_ALIGNMENT,
        AwsLcInstallError::UnsupportedTarget => AWS_LC_ERR_UNSUPPORTED_TARGET,
        AwsLcInstallError::AlreadyAttempted => AWS_LC_ERR_ALREADY_ATTEMPTED,
        AwsLcInstallError::NativeRefused => AWS_LC_ERR_NATIVE_REFUSED,
    }
}

/// Activate the consumer-funded `ProgramAllocator` and install the AWS-LC native allocator callback.
///
/// Requires alignment of at least `effect_sql::native_allocator::AWS_LC_REQUIRED_ALIGNMENT` and
/// installs `volatile_zero` on free on macOS non-FIPS targets.
///
/// Returns `0` on success, `AWS_LC_ERR_UNSUPPORTED_TARGET` (3) on non-macOS targets,
/// or a typed refusal code on alignment/budget/double-install failure.
///
/// # Safety
/// Must be called ONCE at executable startup BEFORE any AWS-LC crypto, TLS, or SQL sync
/// allocations occur. `vtable` must be a valid non-null pointer to `AwsLcRegionVTable`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn effect_sql_install_aws_lc_allocator(
    vtable: *const AwsLcRegionVTable,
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
        let allocator = ConsumerRegionAllocator {
            vtable: AwsLcRegionVTable {
                ctx: vtable_ref.ctx,
                allocate: vtable_ref.allocate,
                deallocate: vtable_ref.deallocate,
                drop_ctx: vtable_ref.drop_ctx,
            },
        };
        let partitions = [Partition {
            id: AWS_LC_REGION,
            capacity: Bytes::new(total_bytes),
        }];
        let prepared = MemoryPlan::new(Bytes::new(total_bytes), &partitions)
            .and_then(|plan| {
                plan.policy(MemoryPolicy::BoundedAllocation)
                    .alignment(alignment)
            })
            .and_then(|plan| plan.metadata(AWS_LC_REGION))
            .and_then(|plan| plan.prepare_in(allocator));
        let memory = match prepared {
            Ok(prepared) => prepared.seal(),
            Err(MemoryError::BudgetExceeded { .. }) => return Ok(AWS_LC_ERR_MEMORY_BUDGET),
            Err(_) => return Ok(AWS_LC_ERR_INVALID),
        };
        if GLOBAL.activate(&memory, AWS_LC_REGION).is_err() {
            return Ok(AWS_LC_ERR_ALREADY_ATTEMPTED);
        }
        let _ = ACTIVATED_MEMORY.set(memory);
        // SAFETY: caller satisfies process-startup precondition before any AWS-LC call.
        match unsafe { install_aws_lc_allocator(&GLOBAL) } {
            Ok(cap) => {
                let _ = INSTALLED_CAP.set(cap);
                Ok(AWS_LC_OK)
            }
            Err(err) => Ok(map_aws_lc_error(err)),
        }
    }) else {
        return AWS_LC_ERR_DEFECT;
    };
    code
}

/// Snapshot unified `ProgramAllocator` and native AWS-LC allocation counters.
///
/// # Safety
/// `out_usage` must be a valid writable pointer to `SqlAwsLcAllocatorUsage`.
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
        let native_calls = INSTALLED_CAP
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

/// Compile-time C-ABI layout verification for SQL AWS-LC allocator structs.
const _: () = {
    const PTR: usize = size_of::<usize>();
    assert!(size_of::<AwsLcRegionVTable>() == 4 * PTR);
    assert!(align_of::<AwsLcRegionVTable>() == align_of::<usize>());
    assert!(size_of::<SqlAwsLcAllocatorUsage>() == 8 * PTR);
    assert!(align_of::<SqlAwsLcAllocatorUsage>() == align_of::<usize>());
};
