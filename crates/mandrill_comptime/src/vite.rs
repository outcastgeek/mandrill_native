//! Compile-time Vite `manifest.json` URL resolution and deterministic static asset
//! enumeration for pure-Mojo `global_constant()` `.rodata` embedding.

use crate::ffi_util::{
    COMPTIME_ERR_BAD_MANIFEST, COMPTIME_ERR_INVALID_ARG, COMPTIME_ERR_MISSING_KEY,
    COMPTIME_ERR_NOT_FOUND, write_bytes_or_len,
};
use http::Uri;
use serde_json::Value;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::ffi::OsStr;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock, PoisonError};
use std::time::SystemTime;

/// Vite helper error: target directory, `manifest.json`, or referenced asset file is missing.
pub const VITE_ERR_MISSING_FILE: i64 = -1;
/// Vite helper error: malformed JSON, unsafe path (`..` or leading `/`), or symlink violation.
pub const VITE_ERR_BAD_JSON: i64 = -2;
/// Vite helper error: requested logical key or asset index does not exist.
pub const VITE_ERR_MISSING_KEY: i64 = -3;
/// Vite helper error: caller output buffer is non-zero but smaller than required bytes.
pub const VITE_ERR_BUFFER_TOO_SMALL: i64 = -4;
/// Vite helper error: null pointer, empty path/key, invalid UTF-8, or unknown `kind`.
pub const VITE_ERR_INVALID_ARGS: i64 = -5;

/// Asset query `kind`: total number of entries (physical static files + logical aliases).
pub const VITE_KIND_COUNT: u64 = 0;
/// Asset query `kind`: relative URL path without leading `/`.
pub const VITE_KIND_URL_PATH: u64 = 1;
/// Asset query `kind`: HTTP MIME `Content-Type` string.
pub const VITE_KIND_CONTENT_TYPE: u64 = 2;
/// Asset query `kind`: raw asset file bytes (`out_cap == 0` probes length).
pub const VITE_KIND_RAW_BYTES: u64 = 3;
/// Asset query `kind`: `1` if immutable hashed manifest output file, else `0`.
pub const VITE_KIND_IS_IMMUTABLE: u64 = 4;
/// Asset query `kind`: total byte sum of raw file bytes across all entries.
pub const VITE_KIND_TOTAL_RAW_BYTES: u64 = 5;
/// Asset query `kind`: total byte sum of all relative URL path strings across all entries.
pub const VITE_KIND_TOTAL_URL_BYTES: u64 = 6;
/// Asset query `kind`: total byte sum of all MIME strings across all entries.
pub const VITE_KIND_TOTAL_MIME_BYTES: u64 = 7;
/// Asset query `kind`: 18-byte quoted 64-bit FNV-1a `ETag` (`"<16 lowercase hex>"`).
pub const VITE_KIND_ETAG: u64 = 8;

/// FNV-1a 64-bit offset basis and prime (matching `effect_server_web::assets` `ETag` format).
const FNV1A_64_OFFSET_BASIS: u64 = 0xcbf2_9ce4_8422_2325;
const FNV1A_64_PRIME: u64 = 0x0100_0000_01b3;

/// Compute deterministic 18-byte quoted 64-bit FNV-1a `ETag` (`"<16 lowercase hex>"`).
fn compute_fnv1a_etag(bytes: &[u8]) -> [u8; 18] {
    let mut h = FNV1A_64_OFFSET_BASIS;
    for &b in bytes {
        h ^= u64::from(b);
        h = h.wrapping_mul(FNV1A_64_PRIME);
    }
    let mut out = [0_u8; 18];
    out[0] = b'"';
    for (i, slot) in out[1..17].iter_mut().enumerate() {
        let shift = (15 - i) * 4;
        let nibble = ((h >> shift) & 0xF) as u8;
        *slot = if nibble < 10 {
            b'0' + nibble
        } else {
            b'a' + (nibble - 10)
        };
    }
    out[17] = b'"';
    out
}

/// Lightweight file fingerprint used to refresh host caches if `manifest.json` changes in-place.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
struct FileFingerprint {
    len: u64,
    modified: Option<SystemTime>,
}

/// Parsed Vite manifest lookup tables (primary keys + Vite `"name"` aliases).
struct ManifestLookup {
    fingerprint: FileFingerprint,
    primary: BTreeMap<String, String>,
    by_name: BTreeMap<String, String>,
}

/// One deterministic static asset entry exposed by `mandrill_comptime_vite_read_asset_v1`.
struct AssetEntry {
    url_path: String,
    content_type: &'static str,
    bytes: Arc<[u8]>,
    etag: [u8; 18],
    is_immutable: bool,
}

/// Cached collection of all physical static files and logical manifest source aliases.
struct AssetBundle {
    manifest_fp: Option<FileFingerprint>,
    entries: Vec<AssetEntry>,
    total_raw_bytes: usize,
    total_url_bytes: usize,
    total_mime_bytes: usize,
}

/// Validate that a relative Vite file or URL path contains no `..`, leading/trailing `/`,
/// empty segment, backslash, or NUL byte.
fn is_safe_relative_path(path: &str) -> bool {
    if path.is_empty()
        || path.starts_with('/')
        || path.ends_with('/')
        || path.contains("..")
        || path.contains('\\')
        || path.contains('\0')
    {
        return false;
    }
    path.split('/')
        .all(|segment| !segment.is_empty() && segment != ".")
}

/// Lowercase extension-to-MIME table consulted case-insensitively by [`mime_for_path`].
const MIME_TABLE: &[(&str, &str)] = &[
    ("css", "text/css; charset=utf-8"),
    ("js", "application/javascript; charset=utf-8"),
    ("mjs", "application/javascript; charset=utf-8"),
    ("json", "application/json; charset=utf-8"),
    ("map", "application/json; charset=utf-8"),
    ("svg", "image/svg+xml"),
    ("png", "image/png"),
    ("jpg", "image/jpeg"),
    ("jpeg", "image/jpeg"),
    ("webp", "image/webp"),
    ("woff2", "font/woff2"),
    ("woff", "font/woff"),
    ("ico", "image/x-icon"),
    ("txt", "text/plain; charset=utf-8"),
    ("html", "text/html; charset=utf-8"),
    ("wasm", "application/wasm"),
];

/// Map a static file path's extension (case-insensitively) to its HTTP MIME `Content-Type`.
fn mime_for_path(path: &str) -> &'static str {
    let Some(ext) = Path::new(path).extension().and_then(OsStr::to_str) else {
        return "application/octet-stream";
    };
    MIME_TABLE
        .iter()
        .find(|(candidate, _)| ext.eq_ignore_ascii_case(candidate))
        .map_or("application/octet-stream", |(_, mime)| *mime)
}

/// Inspect `<static_dir>/manifest.json` without following symlinks on `manifest.json` itself.
fn inspect_manifest_file(manifest_path: &Path) -> Result<Option<FileFingerprint>, i64> {
    let meta = match fs::symlink_metadata(manifest_path) {
        Ok(meta) => meta,
        Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(_) => return Err(VITE_ERR_MISSING_FILE),
    };
    let ft = meta.file_type();
    if ft.is_symlink() || !ft.is_file() {
        return Err(VITE_ERR_BAD_JSON);
    }
    Ok(Some(FileFingerprint {
        len: meta.len(),
        modified: meta.modified().ok(),
    }))
}

/// Parse `<static_dir>/manifest.json` into sorted primary and `"name"` lookup maps.
fn parse_manifest_lookup(
    manifest_path: &Path,
    fingerprint: FileFingerprint,
) -> Result<ManifestLookup, i64> {
    let raw = fs::read(manifest_path).map_err(|_| VITE_ERR_MISSING_FILE)?;
    let parsed: Value = serde_json::from_slice(&raw).map_err(|_| VITE_ERR_BAD_JSON)?;
    let Some(root_obj) = parsed.as_object() else {
        return Err(VITE_ERR_BAD_JSON);
    };

    let mut keys: Vec<&str> = root_obj.keys().map(String::as_str).collect();
    keys.sort_unstable();

    let mut primary = BTreeMap::new();
    let mut by_name = BTreeMap::new();

    for key in keys {
        let Some(entry_obj) = root_obj.get(key).and_then(Value::as_object) else {
            return Err(VITE_ERR_BAD_JSON);
        };
        let Some(file_str) = entry_obj.get("file").and_then(Value::as_str) else {
            return Err(VITE_ERR_BAD_JSON);
        };
        if !is_safe_relative_path(file_str) {
            return Err(VITE_ERR_BAD_JSON);
        }
        primary.insert(key.to_owned(), file_str.to_owned());

        if let Some(name_str) = entry_obj.get("name").and_then(Value::as_str)
            && !name_str.is_empty()
        {
            by_name
                .entry(name_str.to_owned())
                .or_insert_with(|| file_str.to_owned());
        }
    }

    Ok(ManifestLookup {
        fingerprint,
        primary,
        by_name,
    })
}

type ManifestCache = Mutex<HashMap<PathBuf, Arc<ManifestLookup>>>;

fn manifest_cache() -> &'static ManifestCache {
    static CACHE: OnceLock<ManifestCache> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

fn lookup_cached_manifest(
    manifest_path: &Path,
    fingerprint: FileFingerprint,
) -> Option<Arc<ManifestLookup>> {
    let guard = manifest_cache()
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    guard
        .get(manifest_path)
        .filter(|entry| entry.fingerprint == fingerprint)
        .map(Arc::clone)
}

fn store_cached_manifest(
    manifest_path: PathBuf,
    lookup: Arc<ManifestLookup>,
) -> Arc<ManifestLookup> {
    let prev = {
        let mut guard = manifest_cache()
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        guard.insert(manifest_path, Arc::clone(&lookup))
    };
    drop(prev);
    lookup
}

fn lookup_manifest_key(manifest: &ManifestLookup, logical_key: &str) -> Result<String, i64> {
    manifest
        .primary
        .get(logical_key)
        .or_else(|| manifest.by_name.get(logical_key))
        .cloned()
        .ok_or(VITE_ERR_MISSING_KEY)
}

/// Resolve `logical_key` inside `<static_dir>/manifest.json` to its relative built file path.
pub fn resolve_vite_url(static_dir: &str, logical_key: &str) -> Result<String, i64> {
    if static_dir.is_empty() || logical_key.is_empty() {
        return Err(VITE_ERR_INVALID_ARGS);
    }
    let manifest_path = Path::new(static_dir).join("manifest.json");
    let Some(fingerprint) = inspect_manifest_file(&manifest_path)? else {
        return Err(VITE_ERR_MISSING_FILE);
    };

    if let Some(cached) = lookup_cached_manifest(&manifest_path, fingerprint) {
        return lookup_manifest_key(&cached, logical_key);
    }
    let parsed = Arc::new(parse_manifest_lookup(&manifest_path, fingerprint)?);
    let stored = store_cached_manifest(manifest_path, parsed);
    lookup_manifest_key(&stored, logical_key)
}

/// Return whether `byte` is an unencoded RFC 3986 §3.3 `pchar` byte
/// (`unreserved / sub-delims / ":" / "@"`).
#[must_use]
const fn is_rfc3986_pchar_unencoded(byte: u8) -> bool {
    byte.is_ascii_alphanumeric()
        || matches!(
            byte,
            b'-' | b'.'
                | b'_'
                | b'~'
                | b'!'
                | b'$'
                | b'&'
                | b'\''
                | b'('
                | b')'
                | b'*'
                | b'+'
                | b','
                | b';'
                | b'='
                | b':'
                | b'@'
        )
}

/// Validate a single non-empty RFC 3986 §3.3 path segment (`segment-nz` or `segment-nz-nc`).
fn validate_rfc3986_segment(segment: &str, allow_colon: bool, label: &str) -> Result<(), String> {
    if segment.is_empty() || segment == "." || segment == ".." {
        return Err(format!("invalid {label} path segment '{segment}'"));
    }
    let bytes = segment.as_bytes();
    let mut i = 0_usize;
    while let Some(&byte) = bytes.get(i) {
        if byte == b'%' {
            let valid_hex = bytes.get(i + 1).is_some_and(u8::is_ascii_hexdigit)
                && bytes.get(i + 2).is_some_and(u8::is_ascii_hexdigit);
            if !valid_hex {
                return Err(format!(
                    "malformed percent-encoding in {label} path segment '{segment}'"
                ));
            }
            i += 3;
        } else if is_rfc3986_pchar_unencoded(byte) && (allow_colon || byte != b':') {
            i += 1;
        } else {
            return Err(format!(
                "invalid RFC 3986 character in {label} path segment '{segment}'"
            ));
        }
    }
    Ok(())
}

/// Validate an absolute `http://` or `https://` CDN URL prefix and join `rel_path`.
fn join_origin_prefix(prefix: &str, rel_path: &str) -> Result<String, (i32, String)> {
    let uri = prefix.parse::<Uri>().map_err(|_| {
        (
            COMPTIME_ERR_INVALID_ARG,
            format!("invalid Vite URL prefix URI '{prefix}'"),
        )
    })?;
    let Some(scheme) = uri.scheme_str() else {
        return Err((
            COMPTIME_ERR_INVALID_ARG,
            format!("Vite URL prefix '{prefix}' missing URI scheme"),
        ));
    };
    if !(scheme.eq_ignore_ascii_case("http") || scheme.eq_ignore_ascii_case("https")) {
        return Err((
            COMPTIME_ERR_INVALID_ARG,
            format!("unsupported Vite URL prefix scheme '{scheme}' (expected http or https)"),
        ));
    }
    let Some(authority) = uri.authority() else {
        return Err((
            COMPTIME_ERR_INVALID_ARG,
            format!("Vite URL prefix '{prefix}' missing authority host"),
        ));
    };
    if authority.as_str().contains('@') {
        return Err((
            COMPTIME_ERR_INVALID_ARG,
            format!("Vite URL prefix '{prefix}' must not contain userinfo '@'"),
        ));
    }
    if uri.query().is_some() {
        return Err((
            COMPTIME_ERR_INVALID_ARG,
            format!("Vite URL prefix '{prefix}' must not contain a query string"),
        ));
    }

    let scheme_lower = scheme.to_ascii_lowercase();
    let raw_path = uri.path();
    if raw_path.is_empty() || raw_path == "/" {
        return Ok(format!("{scheme_lower}://{authority}/{rel_path}"));
    }

    let trimmed = raw_path.strip_suffix('/').unwrap_or(raw_path);
    let Some(without_root) = trimmed.strip_prefix('/') else {
        return Err((
            COMPTIME_ERR_INVALID_ARG,
            format!("invalid path in Vite URL prefix '{prefix}'"),
        ));
    };
    for seg in without_root.split('/') {
        validate_rfc3986_segment(seg, true, "Vite URL prefix")
            .map_err(|msg| (COMPTIME_ERR_INVALID_ARG, msg))?;
    }
    Ok(format!("{scheme_lower}://{authority}{trimmed}/{rel_path}"))
}

/// Join a validated `url_prefix` and resolved manifest relative path with canonical slash
/// normalization and RFC 3986 §3.3 path-segment validation.
fn normalize_and_join_vite_url(prefix: &str, rel_path: &str) -> Result<String, (i32, String)> {
    for seg in rel_path.split('/') {
        validate_rfc3986_segment(seg, true, "Vite manifest asset")
            .map_err(|msg| (COMPTIME_ERR_BAD_MANIFEST, msg))?;
    }

    if prefix.is_empty() {
        return Ok(rel_path.to_owned());
    }
    if prefix
        .bytes()
        .any(|b| b <= 0x20 || b == 0x7F || matches!(b, b'\\' | b'?' | b'#'))
    {
        return Err((
            COMPTIME_ERR_INVALID_ARG,
            format!(
                "invalid Vite URL prefix '{prefix}': whitespace, controls, '\\', '?', and '#' are prohibited"
            ),
        ));
    }

    let is_http_origin = prefix
        .get(..7)
        .is_some_and(|head| head.eq_ignore_ascii_case("http://"))
        || prefix
            .get(..8)
            .is_some_and(|head| head.eq_ignore_ascii_case("https://"));
    if is_http_origin {
        return join_origin_prefix(prefix, rel_path);
    }

    if prefix.starts_with("//") {
        return Err((
            COMPTIME_ERR_INVALID_ARG,
            format!("protocol-relative Vite URL prefix '{prefix}' is prohibited"),
        ));
    }

    if let Some(after_slash) = prefix.strip_prefix('/') {
        if after_slash.is_empty() {
            return Ok(format!("/{rel_path}"));
        }
        let trimmed = prefix.strip_suffix('/').unwrap_or(prefix);
        let Some(without_root) = trimmed.strip_prefix('/') else {
            return Err((
                COMPTIME_ERR_INVALID_ARG,
                format!("invalid Vite URL prefix '{prefix}'"),
            ));
        };
        for seg in without_root.split('/') {
            validate_rfc3986_segment(seg, true, "Vite URL prefix")
                .map_err(|msg| (COMPTIME_ERR_INVALID_ARG, msg))?;
        }
        return Ok(format!("{trimmed}/{rel_path}"));
    }

    let trimmed = prefix.strip_suffix('/').unwrap_or(prefix);
    for (idx, seg) in trimmed.split('/').enumerate() {
        validate_rfc3986_segment(seg, idx > 0, "Vite URL prefix")
            .map_err(|msg| (COMPTIME_ERR_INVALID_ARG, msg))?;
    }
    Ok(format!("{trimmed}/{rel_path}"))
}

/// Verify `<static_dir>/manifest.json`, resolve `logical_key`, and join `url_prefix` + resolved
/// relative asset path with canonical slash normalization and RFC 3986 path-segment validation.
///
/// # Errors
/// Returns `(COMPTIME_ERR_*, diagnostic)` when inputs are invalid, `manifest.json` is missing
/// or malformed, `logical_key` is absent, or `url_prefix`/asset segments fail RFC 3986 validation.
pub fn resolve_vite_full_url(
    static_dir: &str,
    url_prefix: &str,
    logical_key: &str,
) -> Result<String, (i32, String)> {
    if static_dir.is_empty() {
        return Err((
            COMPTIME_ERR_INVALID_ARG,
            String::from("Vite static_dir must not be empty"),
        ));
    }
    if logical_key.is_empty() {
        return Err((
            COMPTIME_ERR_INVALID_ARG,
            String::from("Vite logical_key must not be empty"),
        ));
    }
    let rel_path = resolve_vite_url(static_dir, logical_key).map_err(|code| match code {
        VITE_ERR_MISSING_FILE => (
            COMPTIME_ERR_NOT_FOUND,
            format!("Vite manifest.json or static directory not found in '{static_dir}'"),
        ),
        VITE_ERR_BAD_JSON => (
            COMPTIME_ERR_BAD_MANIFEST,
            format!("malformed Vite manifest.json, symlink violation, or unsafe asset path in '{static_dir}'"),
        ),
        VITE_ERR_MISSING_KEY => (
            COMPTIME_ERR_MISSING_KEY,
            format!("Vite manifest key '{logical_key}' not found in '{static_dir}/manifest.json'"),
        ),
        _ => (
            COMPTIME_ERR_INVALID_ARG,
            format!("invalid Vite resolve arguments for '{static_dir}' / '{logical_key}'"),
        ),
    })?;
    normalize_and_join_vite_url(url_prefix, &rel_path)
}

/// Extracted manifest metadata used while assembling an [`AssetBundle`].
struct ManifestAssetMeta {
    hashed_files: HashSet<String>,
    logical_aliases: Vec<(String, String)>,
}

/// Extract any optional `"css"` array entries from one Vite manifest object.
fn collect_entry_css(
    entry_obj: &serde_json::Map<String, Value>,
    hashed_files: &mut HashSet<String>,
) -> Result<(), i64> {
    let Some(css_items) = entry_obj.get("css").and_then(Value::as_array) else {
        return Ok(());
    };
    for css_item in css_items {
        let Some(css_file) = css_item.as_str() else {
            return Err(VITE_ERR_BAD_JSON);
        };
        if !is_safe_relative_path(css_file) {
            return Err(VITE_ERR_BAD_JSON);
        }
        hashed_files.insert(css_file.to_owned());
    }
    Ok(())
}

/// Parse `<static_dir>/manifest.json` into hashed output paths and logical source aliases.
fn parse_manifest_asset_meta(manifest_path: &Path) -> Result<ManifestAssetMeta, i64> {
    let raw = fs::read(manifest_path).map_err(|_| VITE_ERR_MISSING_FILE)?;
    let parsed: Value = serde_json::from_slice(&raw).map_err(|_| VITE_ERR_BAD_JSON)?;
    let Some(root_obj) = parsed.as_object() else {
        return Err(VITE_ERR_BAD_JSON);
    };

    let mut keys: Vec<&str> = root_obj.keys().map(String::as_str).collect();
    keys.sort_unstable();

    let mut hashed_files = HashSet::new();
    let mut logical_aliases = Vec::new();

    for key in keys {
        let Some(entry_obj) = root_obj.get(key).and_then(Value::as_object) else {
            return Err(VITE_ERR_BAD_JSON);
        };
        let Some(file_str) = entry_obj.get("file").and_then(Value::as_str) else {
            return Err(VITE_ERR_BAD_JSON);
        };
        if !is_safe_relative_path(file_str) {
            return Err(VITE_ERR_BAD_JSON);
        }
        hashed_files.insert(file_str.to_owned());

        if is_safe_relative_path(key) && key != file_str {
            logical_aliases.push((key.to_owned(), file_str.to_owned()));
        }
        collect_entry_css(entry_obj, &mut hashed_files)?;
    }

    Ok(ManifestAssetMeta {
        hashed_files,
        logical_aliases,
    })
}

/// Validate one single-segment directory entry name while walking `<static_dir>`.
fn is_safe_entry_name(name: &str) -> bool {
    !name.is_empty()
        && name != "."
        && !name.contains("..")
        && !name.contains('/')
        && !name.contains('\\')
        && !name.contains('\0')
}

/// Recursively walk `root/rel_prefix`, rejecting symlinks and unsafe path segments,
/// excluding root `manifest.json`, and storing every file deterministically.
fn walk_static_dir(
    root: &Path,
    rel_prefix: &str,
    out: &mut BTreeMap<String, Arc<[u8]>>,
) -> Result<(), i64> {
    let dir_path = if rel_prefix.is_empty() {
        root.to_path_buf()
    } else {
        root.join(rel_prefix)
    };
    let read_dir = fs::read_dir(&dir_path).map_err(|_| VITE_ERR_MISSING_FILE)?;
    let mut dir_entries = Vec::new();
    for entry_res in read_dir {
        dir_entries.push(entry_res.map_err(|_| VITE_ERR_MISSING_FILE)?);
    }
    dir_entries.sort_by_key(fs::DirEntry::file_name);

    for entry in dir_entries {
        let os_name = entry.file_name();
        let Some(name) = os_name.to_str() else {
            return Err(VITE_ERR_BAD_JSON);
        };
        if !is_safe_entry_name(name) {
            return Err(VITE_ERR_BAD_JSON);
        }
        let full_path = entry.path();
        let meta = fs::symlink_metadata(&full_path).map_err(|_| VITE_ERR_MISSING_FILE)?;
        let file_type = meta.file_type();
        if file_type.is_symlink() {
            return Err(VITE_ERR_BAD_JSON);
        }
        let rel_path = if rel_prefix.is_empty() {
            name.to_owned()
        } else {
            format!("{rel_prefix}/{name}")
        };
        if file_type.is_dir() {
            walk_static_dir(root, &rel_path, out)?;
        } else if file_type.is_file() && rel_path != "manifest.json" {
            let bytes = fs::read(&full_path).map_err(|_| VITE_ERR_MISSING_FILE)?;
            out.insert(rel_path, Arc::from(bytes));
        }
    }

    Ok(())
}

/// Collect all physical files under `static_dir` plus logical manifest aliases into one
/// lexicographically sorted [`AssetBundle`].
fn build_asset_bundle(
    static_dir: &Path,
    manifest_fp: Option<FileFingerprint>,
) -> Result<AssetBundle, i64> {
    let dir_meta = fs::metadata(static_dir).map_err(|_| VITE_ERR_MISSING_FILE)?;
    if !dir_meta.is_dir() {
        return Err(VITE_ERR_MISSING_FILE);
    }

    let manifest_meta = if manifest_fp.is_some() {
        parse_manifest_asset_meta(&static_dir.join("manifest.json"))?
    } else {
        ManifestAssetMeta {
            hashed_files: HashSet::new(),
            logical_aliases: Vec::new(),
        }
    };

    let mut physical_files = BTreeMap::new();
    walk_static_dir(static_dir, "", &mut physical_files)?;

    let mut combined: BTreeMap<String, AssetEntry> = BTreeMap::new();
    for (rel_path, bytes) in &physical_files {
        let is_immutable = manifest_meta.hashed_files.contains(rel_path);
        let content_type = mime_for_path(rel_path);
        let etag = compute_fnv1a_etag(bytes);
        combined.insert(
            rel_path.clone(),
            AssetEntry {
                url_path: rel_path.clone(),
                content_type,
                bytes: Arc::clone(bytes),
                etag,
                is_immutable,
            },
        );
    }

    for (alias_key, target_file) in manifest_meta.logical_aliases {
        let Some(target_bytes) = physical_files.get(&target_file) else {
            return Err(VITE_ERR_MISSING_FILE);
        };
        let etag = compute_fnv1a_etag(target_bytes);
        combined.entry(alias_key.clone()).or_insert_with(|| AssetEntry {
            url_path: alias_key,
            content_type: mime_for_path(&target_file),
            bytes: Arc::clone(target_bytes),
            etag,
            is_immutable: false,
        });
    }

    let entries: Vec<AssetEntry> = combined.into_values().collect();
    let mut total_raw_bytes = 0_usize;
    let mut total_url_bytes = 0_usize;
    let mut total_mime_bytes = 0_usize;

    for entry in &entries {
        total_raw_bytes = total_raw_bytes
            .checked_add(entry.bytes.len())
            .ok_or(VITE_ERR_BAD_JSON)?;
        total_url_bytes = total_url_bytes
            .checked_add(entry.url_path.len())
            .ok_or(VITE_ERR_BAD_JSON)?;
        total_mime_bytes = total_mime_bytes
            .checked_add(entry.content_type.len())
            .ok_or(VITE_ERR_BAD_JSON)?;
    }

    Ok(AssetBundle {
        manifest_fp,
        entries,
        total_raw_bytes,
        total_url_bytes,
        total_mime_bytes,
    })
}

type AssetBundleCache = Mutex<HashMap<PathBuf, Arc<AssetBundle>>>;

fn asset_bundle_cache() -> &'static AssetBundleCache {
    static CACHE: OnceLock<AssetBundleCache> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

fn lookup_cached_bundle(
    static_dir: &Path,
    manifest_fp: Option<FileFingerprint>,
) -> Option<Arc<AssetBundle>> {
    let guard = asset_bundle_cache()
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    guard
        .get(static_dir)
        .filter(|bundle| bundle.manifest_fp == manifest_fp)
        .map(Arc::clone)
}

fn store_cached_bundle(static_dir: PathBuf, bundle: Arc<AssetBundle>) -> Arc<AssetBundle> {
    let prev = {
        let mut guard = asset_bundle_cache()
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        guard.insert(static_dir, Arc::clone(&bundle))
    };
    drop(prev);
    bundle
}

fn load_asset_bundle(static_dir: &str) -> Result<Arc<AssetBundle>, i64> {
    if static_dir.is_empty() {
        return Err(VITE_ERR_INVALID_ARGS);
    }
    let dir_path = Path::new(static_dir);
    let manifest_fp = inspect_manifest_file(&dir_path.join("manifest.json"))?;
    if let Some(cached) = lookup_cached_bundle(dir_path, manifest_fp) {
        return Ok(cached);
    }
    let built = Arc::new(build_asset_bundle(dir_path, manifest_fp)?);
    Ok(store_cached_bundle(dir_path.to_path_buf(), built))
}

/// Project a single entry-scoped `kind` (`1..=4`) from `entry`.
///
/// # Safety
/// When `out_cap > 0` and `out_ptr` is non-null, `out_ptr` must be writable for `out_cap` bytes.
unsafe fn read_entry_field(
    entry: &AssetEntry,
    kind: u64,
    out_ptr: *mut u8,
    out_cap: u64,
) -> i64 {
    match kind {
        VITE_KIND_URL_PATH => {
            // SAFETY: forwarded from caller contract.
            unsafe {
                write_bytes_or_len(
                    entry.url_path.as_bytes(),
                    out_ptr,
                    out_cap,
                    VITE_ERR_BUFFER_TOO_SMALL,
                    VITE_ERR_INVALID_ARGS,
                )
            }
        }
        VITE_KIND_CONTENT_TYPE => {
            // SAFETY: forwarded from caller contract.
            unsafe {
                write_bytes_or_len(
                    entry.content_type.as_bytes(),
                    out_ptr,
                    out_cap,
                    VITE_ERR_BUFFER_TOO_SMALL,
                    VITE_ERR_INVALID_ARGS,
                )
            }
        }
        VITE_KIND_RAW_BYTES => {
            // SAFETY: forwarded from caller contract.
            unsafe {
                write_bytes_or_len(
                    &entry.bytes,
                    out_ptr,
                    out_cap,
                    VITE_ERR_BUFFER_TOO_SMALL,
                    VITE_ERR_INVALID_ARGS,
                )
            }
        }
        VITE_KIND_IS_IMMUTABLE => i64::from(entry.is_immutable),
        VITE_KIND_ETAG => {
            // SAFETY: forwarded from caller contract.
            unsafe {
                write_bytes_or_len(
                    &entry.etag,
                    out_ptr,
                    out_cap,
                    VITE_ERR_BUFFER_TOO_SMALL,
                    VITE_ERR_INVALID_ARGS,
                )
            }
        }
        _ => VITE_ERR_INVALID_ARGS,
    }
}

/// Execute `mandrill_comptime_vite_read_asset_v1` over the cached asset bundle for `static_dir`.
///
/// # Safety
/// When `out_cap > 0` and `out_ptr` is non-null, `out_ptr` must be valid for writing up to
/// `out_cap` bytes.
pub unsafe fn read_vite_asset(
    static_dir: &str,
    index: u64,
    kind: u64,
    out_ptr: *mut u8,
    out_cap: u64,
) -> i64 {
    let bundle = match load_asset_bundle(static_dir) {
        Ok(bundle) => bundle,
        Err(code) => return code,
    };

    match kind {
        VITE_KIND_COUNT => i64::try_from(bundle.entries.len()).unwrap_or(VITE_ERR_INVALID_ARGS),
        VITE_KIND_TOTAL_RAW_BYTES => {
            i64::try_from(bundle.total_raw_bytes).unwrap_or(VITE_ERR_INVALID_ARGS)
        }
        VITE_KIND_TOTAL_URL_BYTES => {
            i64::try_from(bundle.total_url_bytes).unwrap_or(VITE_ERR_INVALID_ARGS)
        }
        VITE_KIND_TOTAL_MIME_BYTES => {
            i64::try_from(bundle.total_mime_bytes).unwrap_or(VITE_ERR_INVALID_ARGS)
        }
        VITE_KIND_URL_PATH
        | VITE_KIND_CONTENT_TYPE
        | VITE_KIND_RAW_BYTES
        | VITE_KIND_IS_IMMUTABLE
        | VITE_KIND_ETAG => {
            let Ok(idx) = usize::try_from(index) else {
                return VITE_ERR_MISSING_KEY;
            };
            let Some(entry) = bundle.entries.get(idx) else {
                return VITE_ERR_MISSING_KEY;
            };
            // SAFETY: forwarded from caller contract.
            unsafe { read_entry_field(entry, kind, out_ptr, out_cap) }
        }
        _ => VITE_ERR_INVALID_ARGS,
    }
}
