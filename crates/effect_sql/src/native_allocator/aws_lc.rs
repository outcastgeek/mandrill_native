//! Static callback implementation for explicit AWS-LC startup installation.
use effect::memory::ProgramAllocator;
use std::alloc::{GlobalAlloc, Layout};
use std::ffi::{c_char, c_int, c_void};
use std::ptr;
use std::sync::atomic::{AtomicPtr, AtomicU8, AtomicUsize, Ordering};

/// Process-lifetime allocator pointer published before native callbacks are installed.
static ALLOCATOR: AtomicPtr<ProgramAllocator> = AtomicPtr::new(ptr::null_mut());
/// One-attempt installation state: unattempted, installing, installed, or native refusal.
static INSTALL: AtomicU8 = AtomicU8::new(0);
/// Successful native allocation call count used to verify callback routing.
static NATIVE_ALLOCATIONS: AtomicUsize = AtomicUsize::new(0);

/// Observe the successful native allocation count without synchronizing payload access.
pub(super) fn allocation_calls() -> usize {
    NATIVE_ALLOCATIONS.load(Ordering::Relaxed)
}
/// Authoritative C11 `alignof(max_align_t)` on macOS `aarch64` and `x86_64`
/// (Apple ARM64 ABI / System V AMD64 ABI).
///
/// AWS-LC's `CRYPTO_set_mem_functions` (`aws-lc/crypto/mem.c`) requires standard C `malloc`
/// alignment (its built-in `OPENSSL_malloc` returns `malloc(size + 8) + 8`).
const MACOS_MAX_ALIGN_T: usize = 16;

/// Payload alignment derived mathematically from `max(MACOS_MAX_ALIGN_T, align_of::<Header>())`.
pub(super) const REQUIRED_ALIGNMENT: usize = {
    let header_align = std::mem::align_of::<Header>();
    if MACOS_MAX_ALIGN_T > header_align {
        MACOS_MAX_ALIGN_T
    } else {
        header_align
    }
};
#[derive(Clone, Copy)]
/// Private prefix retaining allocation origin, exact layout, and payload bytes to clear on release.
struct Header {
    /// Original allocation address returned by the installed program allocator.
    base: *mut u8,
    /// Exact original allocation layout required for matching deallocation.
    layout: Layout,
    /// Requested payload byte count cleared before returning native backing.
    payload: usize,
}
/// Native process mutation requires the public startup function's contract.
pub(super) unsafe fn install(
    allocator: &'static ProgramAllocator,
) -> Result<(), super::AwsLcInstallError> {
    INSTALL
        .compare_exchange(0, 1, Ordering::AcqRel, Ordering::Acquire)
        .map_err(|_| super::AwsLcInstallError::AlreadyAttempted)?;
    ALLOCATOR.store(ptr::from_ref(allocator).cast_mut(), Ordering::Release);
    // SAFETY: public caller establishes exclusive startup before native use.
    let installed = unsafe {
        aws_lc_sys::CRYPTO_set_mem_functions(Some(allocate), Some(reallocate), Some(deallocate))
    };
    INSTALL.store(if installed == 1 { 2 } else { 3 }, Ordering::Release);
    if installed == 1 {
        Ok(())
    } else {
        Err(super::AwsLcInstallError::NativeRefused)
    }
}
/// Allocate an aligned native payload with a private origin header; return null on invalid layout or refusal.
///
/// # Safety
/// The installed allocator must remain live for every allocation and matching release.
unsafe extern "C" fn allocate(size: usize, _file: *const c_char, _line: c_int) -> *mut c_void {
    let allocator = ALLOCATOR.load(Ordering::Acquire);
    if allocator.is_null() {
        return ptr::null_mut();
    }
    let Ok(payload) = Layout::from_size_align(size.max(1), REQUIRED_ALIGNMENT) else {
        return ptr::null_mut();
    };
    let Ok((layout, offset)) = Layout::new::<Header>().extend(payload) else {
        return ptr::null_mut();
    };
    let layout = layout.pad_to_align();
    // SAFETY: checked layout; installed adapter is static and never replaced.
    let base = unsafe { (&*allocator).alloc(layout) };
    if base.is_null() {
        return ptr::null_mut();
    }
    NATIVE_ALLOCATIONS.fetch_add(1, Ordering::Relaxed);
    // SAFETY: extend reserved aligned payload and a disjoint Header-sized prefix.
    #[expect(
        clippy::cast_ptr_alignment,
        reason = "output is aligned to REQUIRED_ALIGNMENT >= align_of::<Header>() and size_of::<Header>() is a multiple of align_of::<Header>()"
    )]
    unsafe {
        let output = base.add(offset);
        output
            .sub(std::mem::size_of::<Header>())
            .cast::<Header>()
            .write(Header {
                base,
                layout,
                payload: size,
            });
        output.cast()
    }
}
/// Clear `remaining` payload bytes with volatile writes so dead-store elimination cannot remove them.
///
/// # Safety
/// `pointer` must be valid for exclusive writes of `remaining` contiguous bytes.
unsafe fn volatile_zero(pointer: *mut c_void, mut remaining: usize) {
    const WORD: usize = std::mem::size_of::<u64>();
    let mut byte_ptr = pointer.cast::<u8>();
    let prefix = byte_ptr
        .align_offset(std::mem::align_of::<u64>())
        .min(remaining);
    for offset in 0..prefix {
        // SAFETY: `offset < prefix <= remaining`, within the live exclusive payload range.
        unsafe { byte_ptr.add(offset).write_volatile(0) };
    }
    // SAFETY: `prefix <= remaining`, staying within or one-past the live payload allocation.
    byte_ptr = unsafe { byte_ptr.add(prefix) };
    remaining -= prefix;

    let words = remaining / WORD;
    #[allow(clippy::cast_ptr_alignment)]
    let word_ptr = byte_ptr.cast::<u64>();
    for index in 0..words {
        // SAFETY: when `words > 0`, `prefix` aligned `byte_ptr` to `align_of::<u64>()` and
        // `(index + 1) * WORD <= remaining`, within the live exclusive payload range.
        unsafe { word_ptr.add(index).write_volatile(0) };
    }
    let cleared = words * WORD;
    // SAFETY: `cleared <= remaining`, staying within or one-past the live payload allocation.
    byte_ptr = unsafe { byte_ptr.add(cleared) };
    remaining -= cleared;

    for offset in 0..remaining {
        // SAFETY: `offset < remaining`, within the live exclusive payload range.
        unsafe { byte_ptr.add(offset).write_volatile(0) };
    }
}
/// Clear native payload bytes and return the complete allocation through its recorded origin.
///
/// # Safety
/// A non-null pointer must be a live exclusive payload returned by this adapter.
unsafe extern "C" fn deallocate(pointer: *mut c_void, _file: *const c_char, _line: c_int) {
    if pointer.is_null() {
        return;
    }
    let allocator = ALLOCATOR.load(Ordering::Acquire);
    // SAFETY: caller guarantees a live pointer from allocate; matching layout
    // and origin are retained in its private prefix, including zero-sized calls.
    #[expect(
        clippy::cast_ptr_alignment,
        reason = "pointer was aligned to REQUIRED_ALIGNMENT >= align_of::<Header>() and size_of::<Header>() is a multiple of align_of::<Header>()"
    )]
    let header = unsafe {
        pointer
            .cast::<u8>()
            .sub(std::mem::size_of::<Header>())
            .cast::<Header>()
            .read()
    };
    // Preserve the native free contract's clearing obligation without calling
    // crypto or using an allocation/formatting/synchronization-dependent helper.
    // SAFETY: live exclusive payload range owned by this allocation.
    unsafe { volatile_zero(pointer, header.payload) };
    // SAFETY: static origin allocator and exact original allocation layout.
    unsafe { (&*allocator).dealloc(header.base, header.layout) };
}
/// Allocate replacement backing before copying and clearing the original; refusal leaves it live.
///
/// # Safety
/// A non-null pointer must be a live exclusive payload returned by this adapter.
unsafe extern "C" fn reallocate(
    pointer: *mut c_void,
    size: usize,
    file: *const c_char,
    line: c_int,
) -> *mut c_void {
    if pointer.is_null() {
        return unsafe { allocate(size, file, line) };
    }
    // SAFETY: caller supplies a live pointer returned by this adapter.
    #[expect(
        clippy::cast_ptr_alignment,
        reason = "pointer was aligned to REQUIRED_ALIGNMENT >= align_of::<Header>() and size_of::<Header>() is a multiple of align_of::<Header>()"
    )]
    let previous = unsafe {
        pointer
            .cast::<u8>()
            .sub(std::mem::size_of::<Header>())
            .cast::<Header>()
            .read()
    };
    // SAFETY: checked allocation; failure leaves the original payload/header live.
    let output = unsafe { allocate(size, file, line) };
    if output.is_null() {
        return output;
    }
    // SAFETY: disjoint live allocations with copied range bounded by both payloads.
    unsafe {
        ptr::copy_nonoverlapping(
            pointer.cast::<u8>(),
            output.cast::<u8>(),
            previous.payload.min(size),
        );
        deallocate(pointer, file, line);
    }
    output
}
