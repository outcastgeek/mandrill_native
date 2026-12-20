//! Shared C-ABI buffer reading, UTF-8 decoding, status codes, and diagnostic writing helpers
//! for `mandrill_comptime_v1`.

/// Status code: compile-time validation or resolution succeeded (`*err_len = 0` when non-null).
pub const COMPTIME_OK: i32 = 0;
/// Status code: invalid argument, null required pointer, invalid UTF-8/NUL, or validation failure.
pub const COMPTIME_ERR_INVALID_ARG: i32 = 1;
/// Status code: caller output buffer is smaller than required bytes; exact required length written to `*out*_len`.
pub const COMPTIME_ERR_BUFFER_TOO_SMALL: i32 = 2;
/// Status code: missing Vite static directory, `manifest.json`, or referenced asset file.
pub const COMPTIME_ERR_NOT_FOUND: i32 = 3;
/// Status code: malformed Vite `manifest.json`, symlink violation, or unsafe asset path.
pub const COMPTIME_ERR_BAD_MANIFEST: i32 = 4;
/// Status code: pipeline stage placed in an incompatible Layer-1 phase.
pub const COMPTIME_ERR_CONFLICT: i32 = 5;
/// Status code: caught internal Rust panic at the FFI boundary.
pub const COMPTIME_ERR_INTERNAL_PANIC: i32 = 6;
/// Status code: requested Vite logical key does not exist in `manifest.json`.
pub const COMPTIME_ERR_MISSING_KEY: i32 = 7;

/// Caller-supplied writable output byte buffer `(ptr, cap, len)`.
#[derive(Clone, Copy)]
pub struct OutBuf {
    /// Destination byte pointer (may be null when `cap == 0` for size probing).
    pub ptr: *mut u8,
    /// Writable capacity in bytes at `ptr`.
    pub cap: usize,
    /// Required pointer receiving written or required byte length.
    pub len: *mut usize,
}

/// Caller-supplied writable UTF-8 error diagnostic buffer `(ptr, cap, len)`.
#[derive(Clone, Copy)]
pub struct ErrBuf {
    /// Optional destination diagnostic byte pointer.
    pub ptr: *mut u8,
    /// Writable capacity in bytes at `ptr`.
    pub cap: usize,
    /// Optional pointer receiving written diagnostic byte count (`0` on success).
    pub len: *mut usize,
}

/// Read a caller-supplied immutable raw byte buffer (`u64` length) into a borrowed slice.
///
/// Rejects null pointers when `len > 0` or lengths exceeding `usize::MAX`.
///
/// # Safety
/// When `len > 0`, `ptr` must point to `len` initialized bytes readable for lifetime `'a`.
pub unsafe fn read_raw_bytes<'a>(ptr: *const u8, len: u64) -> Result<&'a [u8], &'static str> {
    if len == 0 {
        return Ok(&[]);
    }
    if ptr.is_null() {
        return Err("null input pointer with non-zero length");
    }
    let byte_len = usize::try_from(len).map_err(|_| "input byte length overflows usize")?;
    // SAFETY: caller guarantees `ptr` points to `byte_len` readable bytes for `'a`.
    Ok(unsafe { core::slice::from_raw_parts(ptr, byte_len) })
}

/// Read a caller-supplied immutable raw byte buffer (`usize` length) into a borrowed slice.
///
/// Rejects null pointers when `len > 0`.
///
/// # Safety
/// When `len > 0`, `ptr` must point to `len` initialized bytes readable for lifetime `'a`.
pub const unsafe fn read_raw_bytes_usize<'a>(
    ptr: *const u8,
    len: usize,
) -> Result<&'a [u8], &'static str> {
    if len == 0 {
        return Ok(&[]);
    }
    if ptr.is_null() {
        return Err("null input pointer with non-zero length");
    }
    // SAFETY: caller guarantees `ptr` points to `len` readable bytes for `'a`.
    Ok(unsafe { core::slice::from_raw_parts(ptr, len) })
}

/// Read a caller-supplied UTF-8 string argument (`u64` length), rejecting null pointers,
/// invalid UTF-8, and embedded NUL bytes.
///
/// # Safety
/// When `len > 0`, `ptr` must point to `len` initialized bytes readable for lifetime `'a`.
pub unsafe fn read_utf8_arg<'a>(ptr: *const u8, len: u64) -> Result<&'a str, &'static str> {
    // SAFETY: forwarded from caller contract.
    let bytes = unsafe { read_raw_bytes(ptr, len) }?;
    let text = core::str::from_utf8(bytes).map_err(|_| "invalid UTF-8 argument")?;
    if text.as_bytes().contains(&0) {
        return Err("NUL byte not permitted in string argument");
    }
    Ok(text)
}

/// Read a caller-supplied UTF-8 string argument (`usize` length), rejecting null pointers,
/// invalid UTF-8, and embedded NUL bytes.
///
/// # Safety
/// When `len > 0`, `ptr` must point to `len` initialized bytes readable for lifetime `'a`.
pub unsafe fn read_utf8_usize<'a>(ptr: *const u8, len: usize) -> Result<&'a str, &'static str> {
    // SAFETY: forwarded from caller contract.
    let bytes = unsafe { read_raw_bytes_usize(ptr, len) }?;
    let text = core::str::from_utf8(bytes).map_err(|_| "invalid UTF-8 argument")?;
    if text.as_bytes().contains(&0) {
        return Err("NUL byte not permitted in string argument");
    }
    Ok(text)
}

/// Return the longest valid UTF-8 byte prefix of `msg` with length at most `max_bytes`.
fn truncate_utf8_prefix(msg: &str, max_bytes: usize) -> &[u8] {
    let bytes = msg.as_bytes();
    if bytes.len() <= max_bytes {
        return bytes;
    }
    let mut end = max_bytes;
    while end > 0 && !msg.is_char_boundary(end) {
        end -= 1;
    }
    bytes.get(..end).unwrap_or(&[])
}

/// Write a UTF-8 error diagnostic into caller-provided `err_ptr..err_cap` and return
/// the strictly positive number of bytes written, or `-1` if no diagnostic bytes could
/// be written.
///
/// # Safety
/// When `err_ptr` is non-null and `err_cap > 0`, `err_ptr` must be valid for writing up to
/// `err_cap` bytes.
pub unsafe fn write_error_diagnostic(err_ptr: *mut u8, err_cap: u64, msg: &str) -> i64 {
    if err_ptr.is_null() || err_cap == 0 {
        return -1;
    }
    let cap = usize::try_from(err_cap).unwrap_or(usize::MAX);
    let prefix = truncate_utf8_prefix(msg, cap);
    if prefix.is_empty() {
        return -1;
    }
    let Ok(written) = i64::try_from(prefix.len()) else {
        return -1;
    };
    // SAFETY: caller guarantees `err_ptr` is writable for `cap >= prefix.len()` bytes
    // and does not overlap our local `msg` slice.
    unsafe {
        core::ptr::copy_nonoverlapping(prefix.as_ptr(), err_ptr, prefix.len());
    }
    written
}

/// Set `*err.len = 0` when non-null to clear stale diagnostic lengths on success.
///
/// # Safety
/// When `err.len` is non-null, it must be valid for writing a `usize`.
pub const unsafe fn clear_err_len(err: ErrBuf) {
    if !err.len.is_null() {
        // SAFETY: caller guarantees `err.len` is writable when non-null.
        unsafe {
            core::ptr::write_unaligned(err.len, 0);
        }
    }
}

/// Write a UTF-8 error diagnostic into `err` (`ptr`, `cap`, `len`), truncating cleanly at a
/// `UTF-8` character boundary when `msg.len() > err.cap`, and return `status`.
///
/// # Safety
/// - When `err.ptr` is non-null and `err.cap > 0`, `err.ptr` must be writable for `err.cap` bytes.
/// - When `err.len` is non-null, it must be writable for one `usize`.
pub unsafe fn fail_with_error(err: ErrBuf, status: i32, msg: &str) -> i32 {
    let written = if err.ptr.is_null() || err.cap == 0 {
        0
    } else {
        let prefix = truncate_utf8_prefix(msg, err.cap);
        if !prefix.is_empty() {
            // SAFETY: caller guarantees `err.ptr` is writable for `err.cap >= prefix.len()` bytes.
            unsafe {
                core::ptr::copy_nonoverlapping(prefix.as_ptr(), err.ptr, prefix.len());
            }
        }
        prefix.len()
    };
    if !err.len.is_null() {
        // SAFETY: caller guarantees `err.len` is writable when non-null.
        unsafe {
            core::ptr::write_unaligned(err.len, written);
        }
    }
    status
}

/// Copy `src` into `out` (`ptr`, `cap`, `len`), writing the exact required length into `*out.len`
/// even when `out.cap < src.len()` (enabling two-pass size probing with `cap == 0`).
///
/// # Safety
/// - `out.len` must be writable when non-null.
/// - When `out.cap > 0` and `out.ptr` is non-null, `out.ptr` must be writable for `out.cap` bytes.
/// - `err` pointers must satisfy [`fail_with_error`] / [`clear_err_len`].
pub unsafe fn write_out_bytes_usize(src: &[u8], out: OutBuf, err: ErrBuf) -> i32 {
    if out.len.is_null() {
        // SAFETY: forwarded from caller contract.
        return unsafe {
            fail_with_error(err, COMPTIME_ERR_INVALID_ARG, "output length pointer is null")
        };
    }
    if src.len() > out.cap {
        // SAFETY: `out.len` validated non-null above.
        unsafe {
            core::ptr::write_unaligned(out.len, src.len());
        }
        let msg = format!(
            "output buffer too small: need {} bytes, capacity is {}",
            src.len(),
            out.cap
        );
        // SAFETY: forwarded from caller contract.
        return unsafe { fail_with_error(err, COMPTIME_ERR_BUFFER_TOO_SMALL, &msg) };
    }
    if !src.is_empty() {
        if out.ptr.is_null() {
            // SAFETY: `out.len` validated non-null above.
            unsafe {
                core::ptr::write_unaligned(out.len, 0);
            }
            // SAFETY: forwarded from caller contract.
            return unsafe {
                fail_with_error(
                    err,
                    COMPTIME_ERR_INVALID_ARG,
                    "output buffer pointer is null with non-zero capacity",
                )
            };
        }
        // SAFETY: `out.ptr` non-null and `out.cap >= src.len()`.
        unsafe {
            core::ptr::copy_nonoverlapping(src.as_ptr(), out.ptr, src.len());
        }
    }
    // SAFETY: `out.len` validated non-null above.
    unsafe {
        core::ptr::write_unaligned(out.len, src.len());
        clear_err_len(err);
    }
    COMPTIME_OK
}

/// Copy `bytes` into `out_ptr..out_cap`, or return the required byte length when `out_cap == 0`.
///
/// Returns `err_too_small` if `out_cap > 0 && out_cap < bytes.len()`, or `err_invalid` if
/// `out_cap > 0 && out_ptr.is_null()` or if `bytes.len()` exceeds `i64::MAX`.
///
/// # Safety
/// When `out_cap > 0` and `out_ptr` is non-null, `out_ptr` must be valid for writing up to
/// `out_cap` bytes.
pub unsafe fn write_bytes_or_len(
    bytes: &[u8],
    out_ptr: *mut u8,
    out_cap: u64,
    err_too_small: i64,
    err_invalid: i64,
) -> i64 {
    let Ok(len_i64) = i64::try_from(bytes.len()) else {
        return err_invalid;
    };
    if out_cap == 0 {
        return len_i64;
    }
    if out_ptr.is_null() {
        return err_invalid;
    }
    let cap = usize::try_from(out_cap).unwrap_or(usize::MAX);
    if cap < bytes.len() {
        return err_too_small;
    }
    if !bytes.is_empty() {
        // SAFETY: caller guarantees `out_ptr` is writable for `cap >= bytes.len()` bytes.
        unsafe {
            core::ptr::copy_nonoverlapping(bytes.as_ptr(), out_ptr, bytes.len());
        }
    }
    len_i64
}
