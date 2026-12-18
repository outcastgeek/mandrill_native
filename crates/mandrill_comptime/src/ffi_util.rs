//! Shared C-ABI buffer reading, UTF-8 decoding, and diagnostic writing helpers
//! for `mandrill_comptime_v1`.

/// Read a caller-supplied immutable raw byte buffer into a borrowed slice.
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

/// Read a caller-supplied UTF-8 string argument, rejecting null pointers, invalid UTF-8,
/// and embedded NUL bytes.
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
