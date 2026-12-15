//! Explicit native allocator capabilities selected by the final composition root.
//!
//! Enable `aws-lc-allocator` to install the pinned AWS-LC callback route. This
//! module never initializes crypto or changes an allocator automatically. The
//! available native hook is process-wide, one-time and recommended for debugging
//! by the upstream header. Its safe startup ordering cannot be inferred from an
//! existing connection, provider or runtime handle.
use effect::memory::{ProgramAllocator, ProgramAllocatorUsage};
#[cfg(all(
    target_os = "macos",
    any(target_arch = "aarch64", target_arch = "x86_64")
))]
mod aws_lc;

/// Minimum process-region alignment required by [`install_aws_lc_allocator`], derived from
/// `max(max_align_t, align_of::<Header>())` on supported macOS `aarch64`/`x86_64` targets.
#[cfg(all(
    target_os = "macos",
    any(target_arch = "aarch64", target_arch = "x86_64")
))]
pub const AWS_LC_REQUIRED_ALIGNMENT: usize = aws_lc::REQUIRED_ALIGNMENT;

/// Minimum process-region alignment constant on unsupported targets.
#[cfg(not(all(
    target_os = "macos",
    any(target_arch = "aarch64", target_arch = "x86_64")
)))]
pub const AWS_LC_REQUIRED_ALIGNMENT: usize = std::mem::align_of::<usize>();

/// Explicit startup refusal; installation performs no heap-backed diagnostics.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum AwsLcInstallError {
    /// The selected adapter has no activated bounded process region.
    NotActivated,
    /// The process region cannot support this native callback's aligned payload.
    InsufficientAlignment {
        /// Byte alignment guaranteed by the activated process region.
        supported: usize,
        /// Minimum byte alignment required by the native allocator callbacks.
        required: usize,
    },
    /// Only non-FIPS macOS `aarch64`/`x86_64` has been audited by this capability.
    UnsupportedTarget,
    /// This first-party adapter already attempted one-time installation.
    AlreadyAttempted,
    /// Native code rejected callbacks (for example, another allocator hook exists).
    NativeRefused,
}
impl std::fmt::Display for AwsLcInstallError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::NotActivated => formatter
                .write_str("activate bounded program memory before AWS-LC allocation hooks"),
            Self::InsufficientAlignment {
                supported,
                required,
            } => write!(
                formatter,
                "AWS-LC allocator callbacks require at least {required}-byte region alignment (supported {supported})"
            ),
            Self::UnsupportedTarget => {
                formatter.write_str("AWS-LC allocator capability is unsupported on this target")
            }
            Self::AlreadyAttempted => {
                formatter.write_str("AWS-LC allocator hook already attempted")
            }
            Self::NativeRefused => formatter.write_str("AWS-LC rejected allocator callbacks"),
        }
    }
}
impl std::error::Error for AwsLcInstallError {}

/// Observation capability returned after explicit native hook installation.
///
/// The adapter reference is static; callbacks retain their own allocation
/// provenance through free/realloc. Retaining or dropping this value does not
/// install, replace, undo or transfer the process-global native hook. It does not
/// prove private ownership of all native pointer domains or provider initialization.
pub struct AwsLcAllocator {
    /// Process-lifetime program allocator selected for native callback installation.
    allocator: &'static ProgramAllocator,
}
impl AwsLcAllocator {
    /// Sample the selected program adapter's counters, including native traffic.
    /// These counters also include other clients of the same adapter.
    #[must_use]
    pub fn usage(&self) -> ProgramAllocatorUsage {
        self.allocator.usage()
    }

    /// Count allocations admitted by the installed native callbacks. This
    /// excludes unrelated Rust allocations charged to the same program budget.
    #[must_use]
    pub fn native_allocation_calls(&self) -> usize {
        #[cfg(all(
            target_os = "macos",
            any(target_arch = "aarch64", target_arch = "x86_64")
        ))]
        {
            aws_lc::allocation_calls()
        }
        #[cfg(not(all(
            target_os = "macos",
            any(target_arch = "aarch64", target_arch = "x86_64")
        )))]
        {
            0
        }
    }
}

/// Route the pinned native AWS-LC heap into already-activated program memory.
///
/// Call at the composition root after preparing/sealing R's static backing and
/// activating its `ProgramAllocator` with a region supporting at least
/// [`AWS_LC_REQUIRED_ALIGNMENT`]-byte alignment, before creating crypto providers, clients,
/// SQL sync connections or worker threads that can use AWS-LC. A startup refusal
/// must be propagated; continuing with the old native heap would violate the
/// requested budget. No native allocator is changed on an unsupported target.
///
/// # Errors
/// Returns [`AwsLcInstallError::NotActivated`] if no bounded program region is active,
/// [`AwsLcInstallError::InsufficientAlignment`] if active alignment is below
/// [`AWS_LC_REQUIRED_ALIGNMENT`], [`AwsLcInstallError::AlreadyAttempted`] on repeat installation,
/// [`AwsLcInstallError::NativeRefused`] if AWS-LC rejects the callbacks, or
/// [`AwsLcInstallError::UnsupportedTarget`] on targets outside macOS `aarch64`/`x86_64`.
///
/// # Safety
/// This must precede **any** allocation through AWS-LC, including allocations
/// since freed. No other component may install allocator hooks, and all concurrent
/// native use must be excluded during installation. Audit linked initializers:
/// the covered non-FIPS macOS constructor configures CPUID only; FIPS and other
/// targets are outside this capability. Do not use this API in a FIPS linkage.
/// The program adapter must not call AWS-LC, a crypto-dependent library or
/// allocation-backed synchronization from its allocation methods. Callbacks may
/// execute under native locks and in thread destructors. The caller must ensure
/// every subsequent allocation/free uses this unchanged callback set; the returned
/// capability cannot validate other native users or undo installation.
pub unsafe fn install_aws_lc_allocator(
    allocator: &'static ProgramAllocator,
) -> Result<AwsLcAllocator, AwsLcInstallError> {
    #[cfg(all(
        target_os = "macos",
        any(target_arch = "aarch64", target_arch = "x86_64")
    ))]
    {
        match allocator.active_alignment() {
            None => return Err(AwsLcInstallError::NotActivated),
            Some(supported) if supported < AWS_LC_REQUIRED_ALIGNMENT => {
                return Err(AwsLcInstallError::InsufficientAlignment {
                    supported,
                    required: AWS_LC_REQUIRED_ALIGNMENT,
                });
            }
            Some(_) => {}
        }
        // SAFETY: the public caller provides the stronger native startup contract.
        unsafe {
            aws_lc::install(allocator)?;
        }
        Ok(AwsLcAllocator { allocator })
    }
    #[cfg(not(all(
        target_os = "macos",
        any(target_arch = "aarch64", target_arch = "x86_64")
    )))]
    {
        let _ = allocator;
        Err(AwsLcInstallError::UnsupportedTarget)
    }
}
