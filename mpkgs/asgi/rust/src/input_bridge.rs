//! Structured form parsing, URL-encoded decoding, strict `Field` extraction, accounted multipart
//! field collection, and streaming `MultipartReader` bridged over untouched `effect_server::input`.
//!
//! All asynchronous request-body workflows run as scoped child `Effect<(), AsgiBridgeError, AsgiBridgeEnv>`
//! tasks inside the consumer's prepared regional `RunFrames` (`effect! { run_cancellable_with_frames; ... }`),
//! gated by `AsgiBridgeEnv::task_admission`, waking Mojo cooperatively via `WakeBridge`.

use crate::abi::{
    ASGI_FIELD_FLAG, ASGI_FIELD_MANY, ASGI_FIELD_NONEMPTY, ASGI_FIELD_OPTIONAL,
    ASGI_FIELD_REQUIRED, ASGI_FIELD_SOURCE_COOKIE, ASGI_FIELD_SOURCE_HEADER,
    ASGI_FIELD_SOURCE_QUERY, ASGI_INPUT_ERR_BODY_CLAIMED, ASGI_INPUT_ERR_CONFIG,
    ASGI_INPUT_ERR_DISCONNECTED, ASGI_INPUT_ERR_DUPLICATE, ASGI_INPUT_ERR_FORM_POLICY_CONFLICT,
    ASGI_INPUT_ERR_INVALID, ASGI_INPUT_ERR_LIMIT, ASGI_INPUT_ERR_MEMORY, ASGI_INPUT_ERR_MISSING,
    ASGI_INPUT_ERR_MULTIPART, ASGI_INPUT_ERR_NONE, ASGI_TEXT_UNIT_BYTES, ASGI_TEXT_UNIT_SCALARS,
    AsgiForeignBytes, AsgiSlice, AsgiStatus, CAsgiAccountedMultipartPolicy, CAsgiFormPolicy,
    CAsgiMultipartPartInfo, CAsgiMultipartPolicy,
};
use crate::bytes_bridge::{BridgeAllocatorCache, regional_into_raw};
use crate::extension_hooks::{AsgiBridgeEnv, AsgiBridgeError};
use crate::http_bridge::HttpInvocation;
use crate::memory_bridge::REGION_BRIDGE;
use crate::routing::write_bytes_to_out_buf;
use crate::server::layout_envelope;
use crate::tokio_runtime::map_admission_err;
use crate::wake_bridge::WakeBridge;
use effect::memory::{MemoryError, PreparedMemory, RegionAllocator, RegionalOwner};
use effect::{Effect, Exit, NativeContext, effect};
use effect_server::native::bytes::Bytes;
use effect_server::{
    BodyLimit, ByteFieldBounds, ByteFormPolicy, BytePairs, Field, FieldBounds, FieldSource,
    FormPolicy, MultipartFieldDestination, MultipartPart, MultipartPolicy, Request, Scalar,
    ServerError, TextUnit, decode_url_encoded_pairs, native_once_in_args,
    native_once_in_args_layouts,
};
use std::alloc::Layout;
use std::collections::BTreeMap;
use std::ffi::c_void;
use std::num::NonZeroUsize;
use std::sync::Arc;
use tokio::sync::{mpsc, oneshot};

/// Classify an `effect_server::ServerError` into `(AsgiStatus, ASGI_INPUT_ERR_*)` exhaustively.
#[must_use]
pub fn classify_input_error(err: &ServerError) -> (AsgiStatus, u8) {
    match err {
        ServerError::Missing(_) => (AsgiStatus::Invalid, ASGI_INPUT_ERR_MISSING),
        ServerError::Duplicate(_) => (AsgiStatus::Invalid, ASGI_INPUT_ERR_DUPLICATE),
        ServerError::Invalid(_) | ServerError::Schema(_) => {
            (AsgiStatus::Invalid, ASGI_INPUT_ERR_INVALID)
        }
        ServerError::Limit(_) | ServerError::OutputLimit(_) => {
            (AsgiStatus::OutputLimit, ASGI_INPUT_ERR_LIMIT)
        }
        ServerError::BodyClaimed => (AsgiStatus::Protocol, ASGI_INPUT_ERR_BODY_CLAIMED),
        ServerError::FormPolicyConflict => {
            (AsgiStatus::Protocol, ASGI_INPUT_ERR_FORM_POLICY_CONFLICT)
        }
        ServerError::Multipart(_) | ServerError::MultipartRejection(_) => {
            (AsgiStatus::Invalid, ASGI_INPUT_ERR_MULTIPART)
        }
        ServerError::Disconnected => (AsgiStatus::Disconnected, ASGI_INPUT_ERR_DISCONNECTED),
        ServerError::Memory(mem) => (AsgiStatus::from_memory(*mem), ASGI_INPUT_ERR_MEMORY),
        ServerError::Configuration(_) | ServerError::StaticConfiguration(_) => {
            (AsgiStatus::Config, ASGI_INPUT_ERR_CONFIG)
        }
        ServerError::SharedInput(inner) => classify_input_error(inner.as_ref()),
        ServerError::Provider(_)
        | ServerError::Transport(_)
        | ServerError::Io(_)
        | ServerError::WebSocketUpgrade(_) => (AsgiStatus::Defect, ASGI_INPUT_ERR_INVALID),
    }
}

/// Write an optional detail code pointer safely.
///
/// # Safety
/// `out_detail` must be null or a valid writable pointer.
#[inline]
pub const unsafe fn write_detail(out_detail: *mut u8, code: u8) {
    if !out_detail.is_null() {
        // SAFETY: caller supplied writable `out_detail`.
        unsafe { out_detail.write(code) };
    }
}

/// Parse and validate `CAsgiFormPolicy` strictly (zero silent clamps).
///
/// # Errors
/// Returns `AsgiStatus::Config` if any positive bound is zero or `text_unit` is unknown.
pub fn parse_form_policy(
    raw: &CAsgiFormPolicy,
) -> Result<(FormPolicy, ByteFormPolicy, bool), AsgiStatus> {
    let body = BodyLimit::new(NonZeroUsize::new(raw.max_body_bytes).ok_or(AsgiStatus::Config)?);
    let fields = NonZeroUsize::new(raw.max_fields).ok_or(AsgiStatus::Config)?;
    let count = NonZeroUsize::new(raw.max_values_per_field).ok_or(AsgiStatus::Config)?;
    let length = NonZeroUsize::new(raw.max_value_len).ok_or(AsgiStatus::Config)?;
    let unit = match raw.text_unit {
        ASGI_TEXT_UNIT_BYTES => TextUnit::Bytes,
        ASGI_TEXT_UNIT_SCALARS => TextUnit::Scalars,
        _ => return Err(AsgiStatus::Config),
    };
    let form_policy = FormPolicy {
        body,
        fields,
        values: FieldBounds {
            count,
            length,
            unit,
        },
    };
    let byte_policy = ByteFormPolicy {
        body,
        fields,
        values: ByteFieldBounds {
            count,
            bytes: length,
        },
    };
    Ok((form_policy, byte_policy, raw.reject_raw_semicolons != 0))
}

/// Compute exact worst-case regional storage bytes for a prepared text form via
/// `FormPolicy::prepared_storage_bytes`.
///
/// # Errors
/// Returns `AsgiStatus::Config` or mapped `MemoryError` on invalid bounds/overflow.
pub fn compute_form_prepared_storage_bytes(raw: &CAsgiFormPolicy) -> Result<usize, AsgiStatus> {
    let (form_policy, _, _) = parse_form_policy(raw)?;
    let bytes = form_policy
        .prepared_storage_bytes()
        .map_err(AsgiStatus::from_memory)?;
    Ok(bytes.get())
}

/// Parse and validate `CAsgiMultipartPolicy` strictly (zero silent clamps).
///
/// # Errors
/// Returns `AsgiStatus::Config` if any required positive bound is zero.
pub fn parse_multipart_policy(raw: &CAsgiMultipartPolicy) -> Result<MultipartPolicy, AsgiStatus> {
    Ok(MultipartPolicy {
        body: BodyLimit::new(NonZeroUsize::new(raw.max_body_bytes).ok_or(AsgiStatus::Config)?),
        part_bytes: NonZeroUsize::new(raw.max_part_bytes).ok_or(AsgiStatus::Config)?,
        header_bytes: NonZeroUsize::new(raw.max_header_bytes).ok_or(AsgiStatus::Config)?,
        max_headers: NonZeroUsize::new(raw.max_headers).ok_or(AsgiStatus::Config)?,
        parts: NonZeroUsize::new(raw.max_parts).ok_or(AsgiStatus::Config)?,
        field_bytes: NonZeroUsize::new(raw.max_field_bytes).ok_or(AsgiStatus::Config)?,
        memory_bytes: NonZeroUsize::new(raw.memory_bytes).ok_or(AsgiStatus::Config)?,
    })
}

/// Serialize `BytePairs` into canonical binary wire format:
/// `[u32_le pair_count]([u32_le key_len][key][u32_le val_len][val])*`.
///
/// # Errors
/// Returns `AsgiStatus::OutputLimit` if counts or byte lengths exceed `u32::MAX`.
pub fn encode_byte_pairs(pairs: &BytePairs) -> Result<Vec<u8>, AsgiStatus> {
    let mut total_pairs = 0usize;
    let mut total_bytes = 4usize;
    for (k, vals) in pairs {
        let _ = u32::try_from(k.len()).map_err(|_| AsgiStatus::OutputLimit)?;
        for v in vals {
            let _ = u32::try_from(v.len()).map_err(|_| AsgiStatus::OutputLimit)?;
            total_pairs = total_pairs.checked_add(1).ok_or(AsgiStatus::OutputLimit)?;
            total_bytes = total_bytes
                .checked_add(8)
                .and_then(|acc| acc.checked_add(k.len()))
                .and_then(|acc| acc.checked_add(v.len()))
                .ok_or(AsgiStatus::OutputLimit)?;
        }
    }
    let count_u32 = u32::try_from(total_pairs).map_err(|_| AsgiStatus::OutputLimit)?;
    let mut out = Vec::with_capacity(total_bytes);
    out.extend_from_slice(&count_u32.to_le_bytes());
    for (k, vals) in pairs {
        let klen = u32::try_from(k.len()).map_err(|_| AsgiStatus::OutputLimit)?;
        for v in vals {
            let vlen = u32::try_from(v.len()).map_err(|_| AsgiStatus::OutputLimit)?;
            out.extend_from_slice(&klen.to_le_bytes());
            out.extend_from_slice(k);
            out.extend_from_slice(&vlen.to_le_bytes());
            out.extend_from_slice(v);
        }
    }
    Ok(out)
}

/// Serialize a list of UTF-8 strings into binary format `[u32_le count]([u32_le len][bytes])*`.
fn encode_string_list(values: &[String]) -> Result<Vec<u8>, AsgiStatus> {
    let count_u32 = u32::try_from(values.len()).map_err(|_| AsgiStatus::OutputLimit)?;
    let mut total = 4usize;
    for v in values {
        let _ = u32::try_from(v.len()).map_err(|_| AsgiStatus::OutputLimit)?;
        total = total
            .checked_add(4)
            .and_then(|acc| acc.checked_add(v.len()))
            .ok_or(AsgiStatus::OutputLimit)?;
    }
    let mut out = Vec::with_capacity(total);
    out.extend_from_slice(&count_u32.to_le_bytes());
    for v in values {
        let vlen = u32::try_from(v.len()).map_err(|_| AsgiStatus::OutputLimit)?;
        out.extend_from_slice(&vlen.to_le_bytes());
        out.extend_from_slice(v.as_bytes());
    }
    Ok(out)
}

/// Pure synchronous URL-encoded pair decoder delegating directly to `decode_url_encoded_pairs`.
///
/// # Safety
/// `encoded` slice, writable `out_ptr` (`out_cap` bytes), `out_len`, and `out_detail` must be valid.
pub unsafe fn decode_url_encoded_to_buf(
    encoded: AsgiSlice,
    reject_raw_semicolons: bool,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    out_detail: *mut u8,
) -> AsgiStatus {
    unsafe { write_detail(out_detail, ASGI_INPUT_ERR_NONE) };
    // SAFETY: C-ABI slice valid for synchronous call duration.
    let Some(raw) = (unsafe { encoded.as_bytes() }) else {
        unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
        return AsgiStatus::Invalid;
    };
    let pairs = match decode_url_encoded_pairs(raw, reject_raw_semicolons) {
        Ok(p) => p,
        Err(err) => {
            let (st, det) = classify_input_error(&err);
            unsafe { write_detail(out_detail, det) };
            return st;
        }
    };
    match encode_byte_pairs(&pairs) {
        Ok(buf) => unsafe { write_bytes_to_out_buf(&buf, out_ptr, out_cap, out_len) },
        Err(st) => {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_LIMIT) };
            st
        }
    }
}

/// Encoded binary pairs payload or `(AsgiStatus, detail)` error produced by async input tasks.
type EncodedPairsOutcome = Result<Vec<u8>, (AsgiStatus, u8)>;

/// Oneshot receiver delivering an [`EncodedPairsOutcome`] from a scoped child Effect task.
type EncodedPairsRx = oneshot::Receiver<EncodedPairsOutcome>;

/// Write a `Field<String>` extraction failure to `out_detail` and return its mapped `AsgiStatus`.
unsafe fn map_field_err(err: &ServerError, out_detail: *mut u8) -> AsgiStatus {
    let (st, det) = classify_input_error(err);
    unsafe { write_detail(out_detail, det) };
    st
}

/// Write a list of extracted UTF-8 strings into the 2-phase exact output buffer.
unsafe fn write_encoded_string_list(
    vals: &[String],
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    out_detail: *mut u8,
) -> AsgiStatus {
    match encode_string_list(vals) {
        Ok(encoded) => unsafe { write_bytes_to_out_buf(&encoded, out_ptr, out_cap, out_len) },
        Err(st) => {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_LIMIT) };
            st
        }
    }
}

/// Parse C-ABI `Field` configuration parameters without silent clamping.
fn parse_field_config(
    source_code: u8,
    max_count: usize,
    max_len: usize,
    text_unit_code: u8,
) -> Result<(FieldSource, FieldBounds), AsgiStatus> {
    let source = match source_code {
        ASGI_FIELD_SOURCE_QUERY => FieldSource::Query,
        ASGI_FIELD_SOURCE_HEADER => FieldSource::Header,
        ASGI_FIELD_SOURCE_COOKIE => FieldSource::Cookie,
        _ => return Err(AsgiStatus::Config),
    };
    let count = NonZeroUsize::new(max_count).ok_or(AsgiStatus::Config)?;
    let length = NonZeroUsize::new(max_len).ok_or(AsgiStatus::Config)?;
    let unit = match text_unit_code {
        ASGI_TEXT_UNIT_BYTES => TextUnit::Bytes,
        ASGI_TEXT_UNIT_SCALARS => TextUnit::Scalars,
        _ => return Err(AsgiStatus::Config),
    };
    Ok((
        source,
        FieldBounds {
            count,
            length,
            unit,
        },
    ))
}

/// Strict typed `Field<String>` extraction on Query, Header, or Cookie delegating directly
/// to `effect_server::Field::{required, optional, many, nonempty, flag}`.
///
/// # Safety
/// All output pointers (`out_ptr` when `out_cap > 0`, `out_len`, `out_present`, `out_detail`)
/// must be valid or null where optional.
#[allow(clippy::too_many_arguments)]
pub unsafe fn extract_request_field(
    request: &Request,
    source_code: u8,
    cardinality_code: u8,
    name_slice: AsgiSlice,
    max_count: usize,
    max_len: usize,
    text_unit_code: u8,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    out_present: *mut u8,
    out_detail: *mut u8,
) -> AsgiStatus {
    unsafe { write_detail(out_detail, ASGI_INPUT_ERR_NONE) };
    if !out_present.is_null() {
        // SAFETY: caller supplied writable `out_present`.
        unsafe { out_present.write(0) };
    }
    let (source, bounds) = match parse_field_config(source_code, max_count, max_len, text_unit_code)
    {
        Ok(cfg) => cfg,
        Err(st) => {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_CONFIG) };
            return st;
        }
    };
    // SAFETY: C-ABI slice valid for synchronous call duration.
    let Some(name_bytes) = (unsafe { name_slice.as_bytes() }) else {
        unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
        return AsgiStatus::Invalid;
    };
    let Ok(name) = core::str::from_utf8(name_bytes) else {
        unsafe { write_detail(out_detail, ASGI_INPUT_ERR_INVALID) };
        return AsgiStatus::Invalid;
    };

    let scalar = Scalar::new(|raw| Ok(raw.to_owned()), |val: &String| Ok(val.clone()));
    let field = Field::new(source, name, bounds, scalar);

    match cardinality_code {
        ASGI_FIELD_REQUIRED => match field.required(request, None) {
            Ok(val) => {
                if !out_present.is_null() {
                    unsafe { out_present.write(1) };
                }
                unsafe { write_bytes_to_out_buf(val.as_bytes(), out_ptr, out_cap, out_len) }
            }
            Err(err) => unsafe { map_field_err(&err, out_detail) },
        },
        ASGI_FIELD_OPTIONAL => match field.optional(request, None) {
            Ok(Some(val)) => {
                if !out_present.is_null() {
                    unsafe { out_present.write(1) };
                }
                unsafe { write_bytes_to_out_buf(val.as_bytes(), out_ptr, out_cap, out_len) }
            }
            Ok(None) => {
                if !out_len.is_null() {
                    unsafe { out_len.write(0) };
                }
                AsgiStatus::Ok
            }
            Err(err) => unsafe { map_field_err(&err, out_detail) },
        },
        ASGI_FIELD_MANY => match field.many(request, None) {
            Ok(vals) => {
                if !out_present.is_null() {
                    unsafe { out_present.write(u8::from(!vals.is_empty())) };
                }
                unsafe { write_encoded_string_list(&vals, out_ptr, out_cap, out_len, out_detail) }
            }
            Err(err) => unsafe { map_field_err(&err, out_detail) },
        },
        ASGI_FIELD_NONEMPTY => match field.nonempty(request, None) {
            Ok(vals) => {
                if !out_present.is_null() {
                    unsafe { out_present.write(1) };
                }
                unsafe { write_encoded_string_list(&vals, out_ptr, out_cap, out_len, out_detail) }
            }
            Err(err) => unsafe { map_field_err(&err, out_detail) },
        },
        ASGI_FIELD_FLAG => match field.flag(request, None) {
            Ok(flag) => {
                if !out_present.is_null() {
                    unsafe { out_present.write(u8::from(flag)) };
                }
                if !out_len.is_null() {
                    unsafe { out_len.write(0) };
                }
                AsgiStatus::Ok
            }
            Err(err) => unsafe { map_field_err(&err, out_detail) },
        },
        _ => {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_CONFIG) };
            AsgiStatus::Config
        }
    }
}

// ---------------------------------------------------------------------------
// Scoped child Effect task: asynchronous Request::read_byte_form
// ---------------------------------------------------------------------------

/// Policy compatibility key retained in [`FormReadSlot`].
#[derive(Clone, Copy, Eq, PartialEq)]
struct FormSlotKey {
    policy: ByteFormPolicy,
    reject_raw_semicolons: bool,
}

/// Arguments moved into the named `run_form_read_task` future.
struct FormReadTaskArgs {
    request: Request,
    policy: ByteFormPolicy,
    reject_raw_semicolons: bool,
    tx: oneshot::Sender<Result<Vec<u8>, (AsgiStatus, u8)>>,
    wake: Arc<WakeBridge>,
}

/// Named `async fn` executing `Request::read_byte_form[_rejecting_raw_semicolons]` inside the
/// consumer's prepared regional `RunFrames` (measured directly by `stored_future_layouts`).
async fn run_form_read_task(
    args: FormReadTaskArgs,
    _env: Arc<AsgiBridgeEnv>,
    _ctx: NativeContext,
) -> Exit<(), AsgiBridgeError> {
    let FormReadTaskArgs {
        request,
        policy,
        reject_raw_semicolons,
        tx,
        wake,
    } = args;
    let parsed = if reject_raw_semicolons {
        request
            .read_byte_form_rejecting_raw_semicolons(policy)
            .await
    } else {
        request.read_byte_form(policy).await
    };
    let outcome = match parsed {
        Ok(data) => encode_byte_pairs(&data.values).map_err(|st| (st, ASGI_INPUT_ERR_LIMIT)),
        Err(err) => Err(classify_input_error(&err)),
    };
    let _ = tx.send(outcome);
    wake.wake();
    Exit::Success(())
}

/// Non-blocking form-read state stored per [`HttpInvocation`].
pub(crate) struct FormReadSlot {
    key: FormSlotKey,
    rx: Option<EncodedPairsRx>,
    cached: Option<EncodedPairsOutcome>,
    task: Option<tokio::task::JoinHandle<()>>,
}

impl FormReadSlot {
    /// Cancel and detach any still-running background form reader on invocation finish.
    pub(crate) fn abort(mut self) {
        if let Some(handle) = self.task.take() {
            handle.abort();
        }
    }
}

/// Non-blocking form read delegating to `Request::read_byte_form[_rejecting_raw_semicolons]`.
///
/// Spawns a scoped child `Effect` task inside `AsgiBridgeEnv` on first call, returns
/// `ASGI_PENDING` until complete (waking Mojo via `WakeBridge`), and caches the encoded pairs so
/// 2-phase exact regional buffer sizing in Mojo succeeds in 0 extra body reads.
///
/// # Safety
/// `out_ptr` (when `out_cap > 0`), `out_len`, and `out_detail` must be valid writable pointers.
pub unsafe fn poll_read_form(
    http: &HttpInvocation,
    raw_policy: &CAsgiFormPolicy,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    out_detail: *mut u8,
) -> AsgiStatus {
    unsafe { write_detail(out_detail, ASGI_INPUT_ERR_NONE) };
    let (_, byte_policy, reject_raw_semicolons) = match parse_form_policy(raw_policy) {
        Ok(parsed) => parsed,
        Err(st) => {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_CONFIG) };
            return st;
        }
    };
    let key = FormSlotKey {
        policy: byte_policy,
        reject_raw_semicolons,
    };

    let mut slot_guard = http
        .form_read_slot()
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let status = unsafe {
        poll_form_slot_locked(
            http,
            &mut slot_guard,
            key,
            out_ptr,
            out_cap,
            out_len,
            out_detail,
        )
    };
    drop(slot_guard);
    status
}

unsafe fn poll_form_slot_locked(
    http: &HttpInvocation,
    slot_opt: &mut Option<FormReadSlot>,
    key: FormSlotKey,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    out_detail: *mut u8,
) -> AsgiStatus {
    if slot_opt.is_none() {
        let permit = match http.env().task_admission.admit() {
            Ok(p) => p,
            Err(err) => {
                unsafe { write_detail(out_detail, ASGI_INPUT_ERR_MEMORY) };
                return map_admission_err(err);
            }
        };
        let req = match http.request().try_clone() {
            Ok(r) => r,
            Err(err) => {
                unsafe { write_detail(out_detail, ASGI_INPUT_ERR_MEMORY) };
                return AsgiStatus::from_memory(err);
            }
        };
        let run_frames = match http.frames().try_clone() {
            Ok(f) => f,
            Err(err) => {
                unsafe { write_detail(out_detail, ASGI_INPUT_ERR_MEMORY) };
                return AsgiStatus::from_memory(err);
            }
        };
        let env_for_run = Arc::clone(http.env());
        let wake = Arc::clone(http.wake_bridge());
        let (tx, rx) = oneshot::channel();
        let args = FormReadTaskArgs {
            request: req,
            policy: key.policy,
            reject_raw_semicolons: key.reject_raw_semicolons,
            tx,
            wake,
        };
        let program: Effect<(), AsgiBridgeError, AsgiBridgeEnv> =
            native_once_in_args(Some(http.construction()), args, run_form_read_task);
        let handle = http.env().runtime.spawn(async move {
            let _permit = permit;
            let _ = effect! {
                run_cancellable_with_frames;
                program: program,
                environment: env_for_run,
                frames: run_frames,
            }
            .await;
        });
        *slot_opt = Some(FormReadSlot {
            key,
            rx: Some(rx),
            cached: None,
            task: Some(handle),
        });
    }

    let Some(slot) = slot_opt.as_mut() else {
        return AsgiStatus::Defect;
    };
    if slot.key != key {
        unsafe { write_detail(out_detail, ASGI_INPUT_ERR_FORM_POLICY_CONFLICT) };
        return AsgiStatus::Protocol;
    }

    if slot.cached.is_none()
        && let Some(rx) = slot.rx.as_mut()
    {
        match rx.try_recv() {
            Ok(res) => {
                slot.rx = None;
                slot.task = None;
                slot.cached = Some(res);
            }
            Err(oneshot::error::TryRecvError::Empty) => return AsgiStatus::Pending,
            Err(oneshot::error::TryRecvError::Closed) => {
                slot.rx = None;
                slot.task = None;
                slot.cached = Some(Err((AsgiStatus::Disconnected, ASGI_INPUT_ERR_DISCONNECTED)));
            }
        }
    }

    match slot.cached.as_ref() {
        Some(Ok(bytes)) => unsafe { write_bytes_to_out_buf(bytes, out_ptr, out_cap, out_len) },
        Some(Err((st, det))) => {
            unsafe { write_detail(out_detail, *det) };
            *st
        }
        None => AsgiStatus::Pending,
    }
}

// ---------------------------------------------------------------------------
// Scoped child Effect task: accounted multipart fields via MultipartFieldDestination
// ---------------------------------------------------------------------------

/// Accounted `MultipartFieldDestination` enforcing distinct field counts, per-field repetition
/// counts, and byte lengths while accumulating canonical binary wire pairs directly.
struct RegionalBinaryFieldDestination {
    max_fields: NonZeroUsize,
    bounds: ByteFieldBounds,
    distinct_counts: BTreeMap<Vec<u8>, usize>,
    pending_name: Vec<u8>,
    pending_value: Vec<u8>,
    encoded: Vec<u8>,
    pair_count: u32,
}

impl RegionalBinaryFieldDestination {
    fn new(max_fields: NonZeroUsize, bounds: ByteFieldBounds) -> Self {
        Self {
            max_fields,
            bounds,
            distinct_counts: BTreeMap::new(),
            pending_name: Vec::new(),
            pending_value: Vec::new(),
            encoded: vec![0u8; 4],
            pair_count: 0,
        }
    }

    fn finish(mut self) -> Vec<u8> {
        if let Some(header) = self.encoded.get_mut(0..4) {
            header.copy_from_slice(&self.pair_count.to_le_bytes());
        }
        self.encoded
    }
}

impl MultipartFieldDestination for RegionalBinaryFieldDestination {
    fn begin_field(&mut self, name: &[u8]) -> Result<(), ServerError> {
        self.pending_name.clear();
        self.pending_name.extend_from_slice(name);
        self.pending_value.clear();
        Ok(())
    }

    fn append_field(&mut self, bytes: &[u8]) -> Result<(), ServerError> {
        let next_len = self
            .pending_value
            .len()
            .checked_add(bytes.len())
            .ok_or_else(|| ServerError::Limit("form field bytes".into()))?;
        if next_len > self.bounds.bytes.get() {
            return Err(ServerError::Limit("form field bytes".into()));
        }
        self.pending_value.extend_from_slice(bytes);
        Ok(())
    }

    fn finish_field(&mut self) -> Result<(), ServerError> {
        let count = self
            .distinct_counts
            .entry(self.pending_name.clone())
            .or_insert(0);
        *count = count
            .checked_add(1)
            .ok_or_else(|| ServerError::Limit("form field count".into()))?;
        if *count > self.bounds.count.get() {
            return Err(ServerError::Limit("form field count".into()));
        }
        if self.distinct_counts.len() > self.max_fields.get() {
            return Err(ServerError::Limit("form fields".into()));
        }
        let nlen = u32::try_from(self.pending_name.len())
            .map_err(|_| ServerError::Limit("form field name".into()))?;
        let vlen = u32::try_from(self.pending_value.len())
            .map_err(|_| ServerError::Limit("form field bytes".into()))?;
        self.pair_count = self
            .pair_count
            .checked_add(1)
            .ok_or_else(|| ServerError::Limit("form fields".into()))?;
        self.encoded.extend_from_slice(&nlen.to_le_bytes());
        self.encoded.extend_from_slice(&self.pending_name);
        self.encoded.extend_from_slice(&vlen.to_le_bytes());
        self.encoded.extend_from_slice(&self.pending_value);
        self.pending_name.clear();
        self.pending_value.clear();
        Ok(())
    }
}

/// Compatibility key for [`AccountedMultipartSlot`].
#[derive(Clone, Copy, Eq, PartialEq)]
struct AccountedMultipartKey {
    policy: MultipartPolicy,
    max_fields: NonZeroUsize,
    bounds: ByteFieldBounds,
    file_memory_bytes: usize,
}

/// Arguments moved into `run_accounted_multipart_task`.
struct AccountedMultipartTaskArgs {
    request: Request,
    key: AccountedMultipartKey,
    tx: oneshot::Sender<Result<Vec<u8>, (AsgiStatus, u8)>>,
    wake: Arc<WakeBridge>,
}

/// Named `async fn` running untouched `Request::read_accounted_multipart_into` inside `RunFrames`.
async fn run_accounted_multipart_task(
    args: AccountedMultipartTaskArgs,
    _env: Arc<AsgiBridgeEnv>,
    _ctx: NativeContext,
) -> Exit<(), AsgiBridgeError> {
    let AccountedMultipartTaskArgs {
        request,
        key,
        tx,
        wake,
    } = args;
    let mut dest = RegionalBinaryFieldDestination::new(key.max_fields, key.bounds);
    let outcome = match request
        .read_accounted_multipart_into(
            key.policy,
            key.bounds.bytes,
            key.file_memory_bytes,
            &mut dest,
        )
        .await
    {
        Ok(()) => Ok(dest.finish()),
        Err(err) => Err(classify_input_error(&err)),
    };
    let _ = tx.send(outcome);
    wake.wake();
    Exit::Success(())
}

/// Non-blocking accounted-multipart slot stored per [`HttpInvocation`].
pub(crate) struct AccountedMultipartSlot {
    key: AccountedMultipartKey,
    rx: Option<EncodedPairsRx>,
    cached: Option<EncodedPairsOutcome>,
    task: Option<tokio::task::JoinHandle<()>>,
}

impl AccountedMultipartSlot {
    /// Cancel any still-running background accounted multipart task on invocation teardown.
    pub(crate) fn abort(mut self) {
        if let Some(handle) = self.task.take() {
            handle.abort();
        }
    }
}

fn parse_accounted_multipart_key(
    raw_policy: &CAsgiAccountedMultipartPolicy,
) -> Result<AccountedMultipartKey, AsgiStatus> {
    let policy = parse_multipart_policy(&raw_policy.multipart)?;
    let max_fields = NonZeroUsize::new(raw_policy.max_fields).ok_or(AsgiStatus::Config)?;
    let count = NonZeroUsize::new(raw_policy.max_values_per_field).ok_or(AsgiStatus::Config)?;
    let bytes = NonZeroUsize::new(raw_policy.max_value_bytes).ok_or(AsgiStatus::Config)?;
    Ok(AccountedMultipartKey {
        policy,
        max_fields,
        bounds: ByteFieldBounds { count, bytes },
        file_memory_bytes: raw_policy.file_memory_bytes,
    })
}

fn spawn_accounted_multipart_slot(
    http: &HttpInvocation,
    key: AccountedMultipartKey,
) -> Result<AccountedMultipartSlot, AsgiStatus> {
    let permit = http
        .env()
        .task_admission
        .admit()
        .map_err(map_admission_err)?;
    let req = http
        .request()
        .try_clone()
        .map_err(AsgiStatus::from_memory)?;
    let run_frames = http.frames().try_clone().map_err(AsgiStatus::from_memory)?;
    let env_for_run = Arc::clone(http.env());
    let wake = Arc::clone(http.wake_bridge());
    let (tx, rx) = oneshot::channel();
    let args = AccountedMultipartTaskArgs {
        request: req,
        key,
        tx,
        wake,
    };
    let program: Effect<(), AsgiBridgeError, AsgiBridgeEnv> = native_once_in_args(
        Some(http.construction()),
        args,
        run_accounted_multipart_task,
    );
    let handle = http.env().runtime.spawn(async move {
        let _permit = permit;
        let _ = effect! {
            run_cancellable_with_frames;
            program: program,
            environment: env_for_run,
            frames: run_frames,
        }
        .await;
    });
    Ok(AccountedMultipartSlot {
        key,
        rx: Some(rx),
        cached: None,
        task: Some(handle),
    })
}

unsafe fn poll_accounted_multipart_locked(
    http: &HttpInvocation,
    slot_opt: &mut Option<AccountedMultipartSlot>,
    key: AccountedMultipartKey,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    out_detail: *mut u8,
) -> AsgiStatus {
    if slot_opt.is_none() {
        match spawn_accounted_multipart_slot(http, key) {
            Ok(slot) => *slot_opt = Some(slot),
            Err(st) => {
                unsafe { write_detail(out_detail, ASGI_INPUT_ERR_MEMORY) };
                return st;
            }
        }
    }

    let Some(slot) = slot_opt.as_mut() else {
        return AsgiStatus::Defect;
    };
    if slot.key != key {
        unsafe { write_detail(out_detail, ASGI_INPUT_ERR_FORM_POLICY_CONFLICT) };
        return AsgiStatus::Protocol;
    }

    if slot.cached.is_none()
        && let Some(rx) = slot.rx.as_mut()
    {
        match rx.try_recv() {
            Ok(res) => {
                slot.rx = None;
                slot.task = None;
                slot.cached = Some(res);
            }
            Err(oneshot::error::TryRecvError::Empty) => return AsgiStatus::Pending,
            Err(oneshot::error::TryRecvError::Closed) => {
                slot.rx = None;
                slot.task = None;
                slot.cached = Some(Err((AsgiStatus::Disconnected, ASGI_INPUT_ERR_DISCONNECTED)));
            }
        }
    }

    match slot.cached.as_ref() {
        Some(Ok(bytes)) => unsafe { write_bytes_to_out_buf(bytes, out_ptr, out_cap, out_len) },
        Some(Err((st, det))) => {
            unsafe { write_detail(out_detail, *det) };
            *st
        }
        None => AsgiStatus::Pending,
    }
}

/// Non-blocking accounted multipart field reader delegating directly to
/// `Request::read_accounted_multipart_into` with [`RegionalBinaryFieldDestination`].
///
/// # Safety
/// `out_ptr` (when `out_cap > 0`), `out_len`, and `out_detail` must be valid writable pointers.
pub unsafe fn poll_read_accounted_multipart_fields(
    http: &HttpInvocation,
    raw_policy: &CAsgiAccountedMultipartPolicy,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    out_detail: *mut u8,
) -> AsgiStatus {
    unsafe { write_detail(out_detail, ASGI_INPUT_ERR_NONE) };
    let key = match parse_accounted_multipart_key(raw_policy) {
        Ok(k) => k,
        Err(st) => {
            unsafe { write_detail(out_detail, ASGI_INPUT_ERR_CONFIG) };
            return st;
        }
    };
    let mut slot_guard = http
        .accounted_multipart_slot()
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let status = unsafe {
        poll_accounted_multipart_locked(
            http,
            &mut slot_guard,
            key,
            out_ptr,
            out_cap,
            out_len,
            out_detail,
        )
    };
    drop(slot_guard);
    status
}

// ---------------------------------------------------------------------------
// Scoped child Effect task: streaming MultipartReader (1-slot backpressure)
// ---------------------------------------------------------------------------

/// Commands sent from non-blocking Mojo C-ABI polls into the scoped multipart child task.
enum MultipartCmd {
    NextPart,
    ReadChunk,
    FinishPart,
    Close,
}

/// Events sent from the scoped multipart child task back to Mojo via a 1-slot channel.
enum MultipartEvt {
    Opened,
    PartStart {
        name: Option<String>,
        file_name: Option<String>,
    },
    Chunk(Bytes),
    PartEnd,
    Eof,
    Error(AsgiStatus, u8),
}

/// Control decision returned from `effect_server::MultipartReader::next`'s callback.
enum PartLoopAction {
    /// Part reached EOF naturally (`PartEnd` already emitted inside callback).
    AlreadyEnded,
    /// Caller explicitly asked to drain remaining part bytes and report `PartEnd`.
    FinishPart,
    /// Caller requested the next part directly; drain unread tail then advance immediately.
    NextPartImmediately,
    /// Caller closed the reader.
    Close,
}

/// Arguments moved into the named `run_multipart_stream_task` future.
struct MultipartStreamTaskArgs {
    request: Request,
    policy: MultipartPolicy,
    cmd_rx: mpsc::Receiver<MultipartCmd>,
    evt_tx: mpsc::Sender<MultipartEvt>,
    wake: Arc<WakeBridge>,
}

/// Send one event on the 1-slot channel and wake the Mojo driver.
async fn send_mp_event(
    evt_tx: &mpsc::Sender<MultipartEvt>,
    wake: &WakeBridge,
    evt: MultipartEvt,
) -> bool {
    let ok = evt_tx.send(evt).await.is_ok();
    wake.wake();
    ok
}

/// Drive one live `MultipartPart` until the consumer reads through EOF, finishes, or closes.
async fn drive_multipart_part(
    mut part: MultipartPart<'_>,
    cmd_rx: Arc<tokio::sync::Mutex<mpsc::Receiver<MultipartCmd>>>,
    evt_tx: mpsc::Sender<MultipartEvt>,
    wake: Arc<WakeBridge>,
) -> Result<PartLoopAction, ServerError> {
    let name = part.name().map(str::to_owned);
    let file_name = part.file_name().map(str::to_owned);
    if !send_mp_event(&evt_tx, &wake, MultipartEvt::PartStart { name, file_name }).await {
        return Ok(PartLoopAction::Close);
    }
    loop {
        let cmd = cmd_rx.lock().await.recv().await;
        match cmd {
            Some(MultipartCmd::ReadChunk) => {
                if let Some(bytes) = part.chunk().await? {
                    if !send_mp_event(&evt_tx, &wake, MultipartEvt::Chunk(bytes)).await {
                        return Ok(PartLoopAction::Close);
                    }
                } else {
                    let _ = send_mp_event(&evt_tx, &wake, MultipartEvt::PartEnd).await;
                    return Ok(PartLoopAction::AlreadyEnded);
                }
            }
            Some(MultipartCmd::FinishPart) => return Ok(PartLoopAction::FinishPart),
            Some(MultipartCmd::NextPart) => return Ok(PartLoopAction::NextPartImmediately),
            Some(MultipartCmd::Close) | None => return Ok(PartLoopAction::Close),
        }
    }
}

/// Named `async fn` running untouched `Request::with_multipart` bridged across 1-slot channels.
///
/// Unread part tails are drained automatically by `effect_server::MultipartReader::next` under
/// `policy.part_bytes` before returning `PartEnd` or advancing to the next part.
async fn run_multipart_stream_task(
    args: MultipartStreamTaskArgs,
    _env: Arc<AsgiBridgeEnv>,
    _ctx: NativeContext,
) -> Exit<(), AsgiBridgeError> {
    let MultipartStreamTaskArgs {
        request,
        policy,
        cmd_rx,
        evt_tx,
        wake,
    } = args;
    let evt_tx_err = evt_tx.clone();
    let wake_err = Arc::clone(&wake);
    let result = request
        .with_multipart(policy, move |mut reader| async move {
            if !send_mp_event(&evt_tx, &wake, MultipartEvt::Opened).await {
                return Ok(());
            }
            let cmd_rx = Arc::new(tokio::sync::Mutex::new(cmd_rx));
            let mut auto_next = false;
            loop {
                if !auto_next {
                    let cmd = cmd_rx.lock().await.recv().await;
                    match cmd {
                        Some(MultipartCmd::NextPart) => {}
                        Some(MultipartCmd::FinishPart) => {
                            if !send_mp_event(&evt_tx, &wake, MultipartEvt::PartEnd).await {
                                return Ok(());
                            }
                            continue;
                        }
                        Some(MultipartCmd::ReadChunk) => {
                            let _ = send_mp_event(
                                &evt_tx,
                                &wake,
                                MultipartEvt::Error(AsgiStatus::Protocol, ASGI_INPUT_ERR_INVALID),
                            )
                            .await;
                            return Ok(());
                        }
                        Some(MultipartCmd::Close) | None => return Ok(()),
                    }
                }
                auto_next = false;

                let cmd_for_part = Arc::clone(&cmd_rx);
                let evt_for_part = evt_tx.clone();
                let wake_for_part = Arc::clone(&wake);
                let next_res = reader
                    .next(move |part: MultipartPart<'_>| {
                        Box::pin(drive_multipart_part(
                            part,
                            cmd_for_part,
                            evt_for_part,
                            wake_for_part,
                        ))
                    })
                    .await?;

                match next_res {
                    None => {
                        let _ = send_mp_event(&evt_tx, &wake, MultipartEvt::Eof).await;
                        return Ok(());
                    }
                    Some(PartLoopAction::AlreadyEnded) => {}
                    Some(PartLoopAction::FinishPart) => {
                        if !send_mp_event(&evt_tx, &wake, MultipartEvt::PartEnd).await {
                            return Ok(());
                        }
                    }
                    Some(PartLoopAction::NextPartImmediately) => {
                        auto_next = true;
                    }
                    Some(PartLoopAction::Close) => return Ok(()),
                }
            }
        })
        .await;

    if let Err(err) = result {
        let (st, det) = classify_input_error(&err);
        let _ = send_mp_event(&evt_tx_err, &wake_err, MultipartEvt::Error(st, det)).await;
    }
    Exit::Success(())
}

/// Phase tracking for non-blocking C-ABI polls on [`MultipartStreamHandle`].
#[derive(Clone, Copy, Eq, PartialEq)]
enum PendingMpOp {
    Opening,
    Idle,
    AwaitingNextPart,
    AwaitingChunk,
    AwaitingFinishPart,
    Done,
}

/// Regional C-ABI streaming multipart handle living inside consumer's `REGION_BRIDGE`.
pub struct MultipartStreamHandle {
    memory: RegionalOwner<PreparedMemory<'static>, RegionAllocator<'static>>,
    bridge_allocator: BridgeAllocatorCache,
    cmd_tx: Option<mpsc::Sender<MultipartCmd>>,
    evt_rx: mpsc::Receiver<MultipartEvt>,
    task: Option<tokio::task::JoinHandle<()>>,
    op: PendingMpOp,
    in_part: bool,
    active_name: Option<String>,
    active_file_name: Option<String>,
    terminal_error: Option<(AsgiStatus, u8)>,
}

impl MultipartStreamHandle {
    /// Open a streaming multipart session backed by a scoped child `Effect` task and allocate
    /// the handle inside `REGION_BRIDGE` via `regional_into_raw`.
    ///
    /// # Errors
    /// Returns `(AsgiStatus, ASGI_INPUT_ERR_*)` on invalid policy, admission refusal, or memory error.
    pub fn open_raw(
        http: &HttpInvocation,
        raw_policy: &CAsgiMultipartPolicy,
    ) -> Result<*mut Self, (AsgiStatus, u8)> {
        let policy =
            parse_multipart_policy(raw_policy).map_err(|st| (st, ASGI_INPUT_ERR_CONFIG))?;
        let permit = http
            .env()
            .task_admission
            .admit()
            .map_err(|err| (map_admission_err(err), ASGI_INPUT_ERR_MEMORY))?;
        let req = http
            .request()
            .try_clone()
            .map_err(|err| (AsgiStatus::from_memory(err), ASGI_INPUT_ERR_MEMORY))?;
        let run_frames = http
            .frames()
            .try_clone()
            .map_err(|err| (AsgiStatus::from_memory(err), ASGI_INPUT_ERR_MEMORY))?;
        let handle_memory = http
            .env()
            .memory
            .try_clone()
            .map_err(|err| (AsgiStatus::from_memory(err), ASGI_INPUT_ERR_MEMORY))?;
        let handle_alloc = http
            .memory()
            .allocator(REGION_BRIDGE)
            .map_err(|err| (AsgiStatus::from_memory(err), ASGI_INPUT_ERR_MEMORY))?;

        let (cmd_tx, cmd_rx) = mpsc::channel(1);
        let (evt_tx, evt_rx) = mpsc::channel(1);
        let wake = Arc::clone(http.wake_bridge());
        let env_for_run = Arc::clone(http.env());
        let args = MultipartStreamTaskArgs {
            request: req,
            policy,
            cmd_rx,
            evt_tx,
            wake,
        };
        let program: Effect<(), AsgiBridgeError, AsgiBridgeEnv> =
            native_once_in_args(Some(http.construction()), args, run_multipart_stream_task);
        let task = http.env().runtime.spawn(async move {
            let _permit = permit;
            let _ = effect! {
                run_cancellable_with_frames;
                program: program,
                environment: env_for_run,
                frames: run_frames,
            }
            .await;
        });

        let handle = Self {
            memory: handle_memory,
            bridge_allocator: BridgeAllocatorCache::new(),
            cmd_tx: Some(cmd_tx),
            evt_rx,
            task: Some(task),
            op: PendingMpOp::Opening,
            in_part: false,
            active_name: None,
            active_file_name: None,
            terminal_error: None,
        };
        let raw: *mut c_void = regional_into_raw(handle, handle_alloc, REGION_BRIDGE)
            .map_err(|err| (AsgiStatus::from_memory(err), ASGI_INPUT_ERR_MEMORY))?;
        Ok(raw.cast::<Self>())
    }

    /// Poll until `Multipart::from_request` validates headers/boundary and claims the body.
    ///
    /// # Errors
    /// Returns `(AsgiStatus, detail)` if the multipart header/boundary is invalid, rejected, or disconnected.
    pub fn poll_open(&mut self) -> Result<AsgiStatus, (AsgiStatus, u8)> {
        if let Some(err) = self.terminal_error {
            return Err(err);
        }
        if self.op != PendingMpOp::Opening {
            return Ok(AsgiStatus::Ok);
        }
        match self.evt_rx.try_recv() {
            Ok(MultipartEvt::Opened) => {
                self.op = PendingMpOp::Idle;
                Ok(AsgiStatus::Ok)
            }
            Ok(MultipartEvt::Error(st, det)) => {
                self.op = PendingMpOp::Done;
                self.terminal_error = Some((st, det));
                Err((st, det))
            }
            Ok(
                MultipartEvt::PartStart { .. }
                | MultipartEvt::Chunk(_)
                | MultipartEvt::PartEnd
                | MultipartEvt::Eof,
            ) => Err((AsgiStatus::Defect, ASGI_INPUT_ERR_MULTIPART)),
            Err(mpsc::error::TryRecvError::Empty) => Ok(AsgiStatus::Pending),
            Err(mpsc::error::TryRecvError::Disconnected) => {
                self.op = PendingMpOp::Done;
                Err((AsgiStatus::Disconnected, ASGI_INPUT_ERR_DISCONNECTED))
            }
        }
    }

    /// Non-blocking advance to the next multipart part (draining any unread tail of the previous
    /// part under `policy.part_bytes`).
    ///
    /// # Errors
    /// Returns `(AsgiStatus, detail)` on protocol misuse, limit violation, or multipart parse error.
    pub fn poll_next_part(
        &mut self,
    ) -> Result<Option<Option<CAsgiMultipartPartInfo>>, (AsgiStatus, u8)> {
        if let Some(err) = self.terminal_error {
            return Err(err);
        }
        match self.op {
            PendingMpOp::Opening => {
                if self.poll_open()? == AsgiStatus::Pending {
                    return Ok(None);
                }
            }
            PendingMpOp::Done => return Ok(Some(None)),
            PendingMpOp::Idle | PendingMpOp::AwaitingNextPart => {}
            PendingMpOp::AwaitingChunk | PendingMpOp::AwaitingFinishPart => {
                return Err((AsgiStatus::Protocol, ASGI_INPUT_ERR_INVALID));
            }
        }

        if self.op == PendingMpOp::Idle {
            let Some(tx) = self.cmd_tx.as_ref() else {
                self.op = PendingMpOp::Done;
                return Ok(Some(None));
            };
            match tx.try_send(MultipartCmd::NextPart) {
                Ok(()) => {
                    self.op = PendingMpOp::AwaitingNextPart;
                    self.active_name = None;
                    self.active_file_name = None;
                }
                Err(mpsc::error::TrySendError::Full(_)) => return Ok(None),
                Err(mpsc::error::TrySendError::Closed(_)) => {
                    self.op = PendingMpOp::Done;
                    return Ok(Some(None));
                }
            }
        }

        match self.evt_rx.try_recv() {
            Ok(MultipartEvt::PartStart { name, file_name }) => {
                self.active_name = name;
                self.active_file_name = file_name;
                self.in_part = true;
                self.op = PendingMpOp::Idle;
                let info = CAsgiMultipartPartInfo {
                    has_name: u8::from(self.active_name.is_some()),
                    has_file_name: u8::from(self.active_file_name.is_some()),
                    pad: [0; 6],
                    name: self
                        .active_name
                        .as_deref()
                        .map_or_else(AsgiSlice::empty, |s| AsgiSlice::from_bytes(s.as_bytes())),
                    file_name: self
                        .active_file_name
                        .as_deref()
                        .map_or_else(AsgiSlice::empty, |s| AsgiSlice::from_bytes(s.as_bytes())),
                };
                Ok(Some(Some(info)))
            }
            Ok(MultipartEvt::Eof) | Err(mpsc::error::TryRecvError::Disconnected) => {
                self.in_part = false;
                self.op = PendingMpOp::Done;
                Ok(Some(None))
            }
            Ok(MultipartEvt::Error(st, det)) => {
                self.in_part = false;
                self.op = PendingMpOp::Done;
                self.terminal_error = Some((st, det));
                Err((st, det))
            }
            Ok(MultipartEvt::Opened | MultipartEvt::Chunk(_) | MultipartEvt::PartEnd) => {
                Err((AsgiStatus::Defect, ASGI_INPUT_ERR_MULTIPART))
            }
            Err(mpsc::error::TryRecvError::Empty) => Ok(None),
        }
    }

    /// Non-blocking pull of the next chunk from the active multipart part, leased zero-copy in
    /// `REGION_BRIDGE` as `AsgiForeignBytes`. Returns `Ok(None)` while pending, `Ok(Some(Some(chunk)))`
    /// for data, or `Ok(Some(None))` on end-of-part.
    ///
    /// # Errors
    /// Returns `(AsgiStatus, detail)` on protocol misuse, region exhaustion, or multipart error.
    pub fn poll_read_chunk(
        &mut self,
    ) -> Result<Option<Option<AsgiForeignBytes>>, (AsgiStatus, u8)> {
        if let Some(err) = self.terminal_error {
            return Err(err);
        }
        if !self.in_part && self.op != PendingMpOp::AwaitingChunk {
            return Err((AsgiStatus::Protocol, ASGI_INPUT_ERR_INVALID));
        }
        if self.op == PendingMpOp::Idle {
            let Some(tx) = self.cmd_tx.as_ref() else {
                self.in_part = false;
                self.op = PendingMpOp::Done;
                return Ok(Some(None));
            };
            match tx.try_send(MultipartCmd::ReadChunk) {
                Ok(()) => self.op = PendingMpOp::AwaitingChunk,
                Err(mpsc::error::TrySendError::Full(_)) => return Ok(None),
                Err(mpsc::error::TrySendError::Closed(_)) => {
                    self.in_part = false;
                    self.op = PendingMpOp::Done;
                    return Err((AsgiStatus::Disconnected, ASGI_INPUT_ERR_DISCONNECTED));
                }
            }
        }

        match self.evt_rx.try_recv() {
            Ok(MultipartEvt::Chunk(bytes)) => {
                self.op = PendingMpOp::Idle;
                let foreign = self
                    .bridge_allocator
                    .lease(&self.memory, bytes)
                    .map_err(|st| (st, ASGI_INPUT_ERR_MEMORY))?;
                Ok(Some(Some(foreign)))
            }
            Ok(MultipartEvt::PartEnd) => {
                self.in_part = false;
                self.op = PendingMpOp::Idle;
                Ok(Some(None))
            }
            Ok(MultipartEvt::Error(st, det)) => {
                self.in_part = false;
                self.op = PendingMpOp::Done;
                self.terminal_error = Some((st, det));
                Err((st, det))
            }
            Ok(MultipartEvt::Opened | MultipartEvt::PartStart { .. } | MultipartEvt::Eof) => {
                Err((AsgiStatus::Defect, ASGI_INPUT_ERR_MULTIPART))
            }
            Err(mpsc::error::TryRecvError::Empty) => Ok(None),
            Err(mpsc::error::TryRecvError::Disconnected) => {
                self.in_part = false;
                self.op = PendingMpOp::Done;
                Err((AsgiStatus::Disconnected, ASGI_INPUT_ERR_DISCONNECTED))
            }
        }
    }

    /// Explicitly drain any unread remainder of the active part under `policy.part_bytes`.
    ///
    /// # Errors
    /// Returns `(AsgiStatus, detail)` if draining exceeds part limits or encounters a stream error.
    pub fn poll_finish_part(&mut self) -> Result<AsgiStatus, (AsgiStatus, u8)> {
        if let Some(err) = self.terminal_error {
            return Err(err);
        }
        if !self.in_part && self.op != PendingMpOp::AwaitingFinishPart {
            return Ok(AsgiStatus::Ok);
        }
        if self.op == PendingMpOp::Idle {
            let Some(tx) = self.cmd_tx.as_ref() else {
                self.in_part = false;
                self.op = PendingMpOp::Done;
                return Ok(AsgiStatus::Ok);
            };
            match tx.try_send(MultipartCmd::FinishPart) {
                Ok(()) => self.op = PendingMpOp::AwaitingFinishPart,
                Err(mpsc::error::TrySendError::Full(_)) => return Ok(AsgiStatus::Pending),
                Err(mpsc::error::TrySendError::Closed(_)) => {
                    self.in_part = false;
                    self.op = PendingMpOp::Done;
                    return Ok(AsgiStatus::Ok);
                }
            }
        }
        match self.evt_rx.try_recv() {
            Ok(MultipartEvt::PartEnd | MultipartEvt::Eof) => {
                self.in_part = false;
                self.op = PendingMpOp::Idle;
                Ok(AsgiStatus::Ok)
            }
            Ok(MultipartEvt::Error(st, det)) => {
                self.in_part = false;
                self.op = PendingMpOp::Done;
                self.terminal_error = Some((st, det));
                Err((st, det))
            }
            Ok(MultipartEvt::Opened | MultipartEvt::PartStart { .. } | MultipartEvt::Chunk(_)) => {
                Err((AsgiStatus::Defect, ASGI_INPUT_ERR_MULTIPART))
            }
            Err(mpsc::error::TryRecvError::Empty) => Ok(AsgiStatus::Pending),
            Err(mpsc::error::TryRecvError::Disconnected) => {
                self.in_part = false;
                self.op = PendingMpOp::Done;
                Ok(AsgiStatus::Ok)
            }
        }
    }
}

impl Drop for MultipartStreamHandle {
    fn drop(&mut self) {
        if let Some(tx) = self.cmd_tx.take() {
            let _ = tx.try_send(MultipartCmd::Close);
        }
        if let Some(handle) = self.task.take() {
            handle.abort();
        }
    }
}

/// Compiler-derived `(recipe_layout, work_layout)` envelope covering all child input `Effect` tasks.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` if layout envelope construction fails.
pub(crate) fn input_child_task_layouts() -> Result<(Layout, Layout), MemoryError> {
    let (form_r, [form_w0, form_w1]) = native_once_in_args_layouts(run_form_read_task);
    let (acc_r, [acc_w0, acc_w1]) = native_once_in_args_layouts(run_accounted_multipart_task);
    let (mp_r, [mp_w0, mp_w1]) = native_once_in_args_layouts(run_multipart_stream_task);
    let recipe = layout_envelope(&[form_r, acc_r, mp_r])?;
    let work = layout_envelope(&[form_w0, form_w1, acc_w0, acc_w1, mp_w0, mp_w1])?;
    Ok((recipe, work))
}
