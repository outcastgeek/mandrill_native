//! Completed reply descriptions, lazy representation selection and finite witnesses.

use crate::body::{BodyAdmission, BodySignal, BodySignalWait};
use crate::{
    BodyPolicy, BodyProgram, BodyStatus, ConditionalOutcome, Request, ResourceValidators,
    ServerError,
};
use crate::{
    effect_blocking, effect_die, effect_from_result, effect_map, effect_resource, effect_sync,
    effect_try_blocking, effect_try_future, stream,
};
use axum::body::Body;
use bytes::Bytes;
use effect::effect;
use effect::{Effect, Exit, Scope, memory::MetadataLock};
use headers::HeaderMapExt;
use http::{HeaderMap, HeaderName, HeaderValue, Method, StatusCode};

use std::num::NonZeroUsize;
use std::path::PathBuf;
use std::sync::Arc;
use tokio::io::{AsyncReadExt, AsyncSeekExt};

/// Negotiates a response representation, staging its metadata before selecting its body.
fn choose_response_body<E: Send + 'static, R: Send + Sync + 'static>(
    select: Box<RepresentationChooser<E, R>>,
    request: &Request,
    status: &mut StatusCode,
    headers: &mut HeaderMap,
    map_error: &Arc<dyn Fn(ServerError) -> E + Send + Sync>,
) -> Result<ReplyBody<E, R>, E> {
    append_response_header(
        headers,
        http::header::VARY,
        HeaderValue::from_static("Accept, Accept-Language"),
    )
    .map_err(|error| map_error(error))?;
    match select(request) {
        Ok(Some(selected)) => {
            insert_response_header(headers, http::header::CONTENT_TYPE, selected.media)
                .map_err(|error| map_error(error))?;
            if let Some(language) = selected.language {
                insert_response_header(headers, http::header::CONTENT_LANGUAGE, language)
                    .map_err(|error| map_error(error))?;
            }
            Ok(if request.method() == Method::HEAD {
                ReplyBody::Native(Body::empty())
            } else {
                ReplyBody::Render(selected.render)
            })
        }
        Ok(None) => {
            *status = StatusCode::NOT_ACCEPTABLE;
            Ok(ReplyBody::Finite(Bytes::new()))
        }
        Err(error) => Err(map_error(error)),
    }
}

/// Prepares a native body and converts admission failure to the endpoint's typed error.
#[allow(clippy::too_many_arguments)]
fn prepare_native_response<E: Send + 'static, R: Send + Sync + 'static>(
    body: Body,
    status: StatusCode,
    headers: HeaderMap,
    request: Request,
    map_error: Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    admission: Option<BodyAdmission<E>>,
    storage: Option<&effect::EffectConstruction<R, E>>,
    on_error: &Arc<dyn Fn(ServerError) -> E + Send + Sync>,
) -> Exit<PreparedReply<E, R>, E> {
    match native_prepared(
        body, status, headers, request, map_error, admission, storage,
    ) {
        Ok(prepared) => Exit::Success(prepared),
        Err(error) => Exit::Fail(on_error(ServerError::Memory(error))),
    }
}

/// Registers optional upgrade publication and appends retained native work to body finalization.
async fn finish_native_work<E: Send + 'static, R: Send + Sync + 'static>(
    work: Effect<(), E, R>,
    publication: Option<NativePublication<E, R>>,
    mut prepared: PreparedReply<E, R>,
    scope: &Scope<E>,
    env: &Arc<R>,
    context: effect::NativeContext,
    storage: Option<&effect::EffectConstruction<R, E>>,
) -> Exit<PreparedReply<E, R>, E> {
    #[cfg(not(feature = "websocket"))]
    let _ = (scope, env, &context);
    #[cfg(feature = "websocket")]
    let pending = if let Some(publication) = publication {
        let (pending, registration) = publication.register(scope);
        match effect::effect! { run_in_context; context: context, program: registration, environment: env.clone(), }.await {
                                           Exit::Success(()) => Some(pending),
                                           Exit::Fail(error) => return Exit::Fail(error),
                                           Exit::Die(defect) => return Exit::Die(defect),
                                           Exit::Interrupted => return Exit::Interrupted,
                                           Exit::FinalizationFailed(failed) => return Exit::FinalizationFailed(failed),
                                       }
    } else {
        None
    };
    #[cfg(not(feature = "websocket"))]
    let _ = publication;
    #[cfg(feature = "websocket")]
    if let Some(pending) = pending {
        prepared
            .response
            .extensions_mut()
            .insert(crate::host::PendingUpgradeExtension(Ok(pending)));
    }
    prepared.finish = if let Some(storage) = storage {
        effect! {
            bind; storage: storage,
            program: prepared.finish,
            body: move |()| work.clone(),
        }
    } else {
        effect! {
            bind;
            program: prepared.finish,
            body: move |()| work.clone(),
        }
    };
    Exit::Success(prepared)
}

/// Borrowed reply state used when preparing a response body producer.
struct ProgramReplyPreparation<'a, E: Send + 'static, R: Send + Sync + 'static> {
    /// Request whose method and cancellation determine body behavior.
    request: &'a Request,
    /// Scope that owns the body producer until delivery settles.
    scope: &'a Scope<E>,
    /// Selected limits and scheduling policy for delivering this body.
    policy: BodyPolicy,
    /// Mapping from transport and admission errors to the endpoint's error.
    map_error: &'a Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    /// Optional body reservation available to take during producer preparation.
    admission: &'a mut Option<BodyAdmission<E>>,
    /// Trailers staged for the producer's terminal delivery.
    trailers: &'a mut HeaderMap,
    /// Status selected for the final native response.
    status: StatusCode,
    /// Native header map being prepared for publication.
    headers: &'a mut HeaderMap,
    /// Optional prepared effect construction storage for framing body effects.
    storage: Option<&'a effect::EffectConstruction<R, E>>,
}

/// Chooses a body producer path based on whether channel capacity was admitted.
fn prepare_body_program<E: Send + 'static, R: Send + Sync + 'static>(
    program: &BodyProgram<E, R>,
    setup: &mut ProgramReplyPreparation<'_, E, R>,
) -> Exit<PreparedReply<E, R>, E> {
    if setup
        .admission
        .as_ref()
        .is_some_and(|admission| admission.channel.is_some())
    {
        prepare_admitted_body_program(program, setup)
    } else {
        prepare_ordinary_body_program(program, setup)
    }
}

/// Builds a producer using its preadmitted channel and typed cleanup controls.
fn prepare_admitted_body_program<E: Send + 'static, R: Send + Sync + 'static>(
    program: &BodyProgram<E, R>,
    setup: &mut ProgramReplyPreparation<'_, E, R>,
) -> Exit<PreparedReply<E, R>, E> {
    let Some(BodyAdmission {
        completion,
        wait,
        channel: Some(channel),
        resources: Some(resources),
    }) = setup.admission.take()
    else {
        return Exit::Die(effect::LibraryDefect::PreparedConstructionUnbound.into());
    };
    let completion = BodySignal::Prepared(completion);
    let delivery = match delivery_reservations(&completion) {
        Ok(delivery) => delivery,
        Err(error) => return Exit::Fail((setup.map_error)(ServerError::Memory(error))),
    };
    let channel_completion = match completion.try_clone() {
        Ok(completion) => completion,
        Err(error) => return Exit::Fail((setup.map_error)(ServerError::Memory(error))),
    };
    let finish_completion = match completion.try_clone() {
        Ok(completion) => completion,
        Err(error) => return Exit::Fail((setup.map_error)(ServerError::Memory(error))),
    };
    let program_scope = match setup.scope.try_clone() {
        Ok(scope) => scope,
        Err(error) => return Exit::Fail((setup.map_error)(ServerError::Memory(error))),
    };
    let writer_cleanup = match resources.config.try_clone() {
        Ok(cleanup) => cleanup,
        Err(error) => return Exit::Fail((setup.map_error)(ServerError::Memory(error))),
    };
    let writer_storage = match setup
        .storage
        .map(effect::EffectConstruction::try_clone)
        .transpose()
    {
        Ok(storage) => storage,
        Err(error) => return Exit::Fail((setup.map_error)(ServerError::Memory(error))),
    };
    let (body, writer, raw_writer, settlement) = match crate::body::prepared_channel(
        setup.policy,
        setup.map_error.clone(),
        channel_completion,
        channel,
        writer_cleanup,
        writer_storage,
    ) {
        Ok(channel) => channel,
        Err(error) => return Exit::Fail((setup.map_error)(ServerError::Memory(error))),
    };
    let close_writer = match raw_writer.try_clone() {
        Ok(writer) => writer,
        Err(error) => return Exit::Fail((setup.map_error)(ServerError::Memory(error))),
    };
    let trailers = std::mem::take(setup.trailers);
    let trailer_writer = writer.clone();
    let production = if let Some(storage) = setup.storage {
        effect! {
            bind; storage: storage,
            program: program.execute(writer, program_scope),
            body: move |()| trailer_writer.trailers(trailers.clone()),
        }
    } else {
        effect! {
            bind;
            program: program.execute(writer, program_scope),
            body: move |()| trailer_writer.trailers(trailers.clone()),
        }
    };
    let finish_map = setup.map_error.clone();
    let close = std::mem::DropGuard::new(close_writer, |writer| writer.finish());
    let finish =
        crate::endpoint::native_once_in(setup.storage, move |environment, context| async move {
            let produced = effect::effect! {
                run_in_context;
                context: context,
                program: production,
                environment: environment,
            }
            .await;
            if !matches!(produced, Exit::Success(())) {
                finish_completion.fail();
            }
            drop(close);
            let body_outcome = BodySignalWait::Prepared(wait).wait().await;
            settlement.await;
            finish_prepared_channel(produced, body_outcome, raw_writer, resources, &finish_map)
        });
    let mut response = http::Response::new(body);
    *response.status_mut() = setup.status;
    *response.headers_mut() = std::mem::take(setup.headers);
    Exit::Success(PreparedReply {
        response,
        finish,
        completion,
        delivery,
    })
}

/// Builds the ordinary native producer and completion gate.
fn prepare_ordinary_body_program<E: Send + 'static, R: Send + Sync + 'static>(
    program: &BodyProgram<E, R>,
    setup: &mut ProgramReplyPreparation<'_, E, R>,
) -> Exit<PreparedReply<E, R>, E> {
    let (completion, wait) = crate::body::admitted_signal(
        match setup.request.cancellation().try_clone() {
            Ok(token) => token,
            Err(error) => return Exit::Fail((setup.map_error)(ServerError::Memory(error))),
        },
        setup.admission.take(),
    );
    let delivery = match delivery_reservations(&completion) {
        Ok(delivery) => delivery,
        Err(error) => return Exit::Fail((setup.map_error)(ServerError::Memory(error))),
    };
    let close_completion = match completion.try_clone() {
        Ok(completion) => completion,
        Err(error) => return Exit::Fail((setup.map_error)(ServerError::Memory(error))),
    };
    let (body, writer, completion) =
        match crate::body::channel(setup.policy, setup.map_error.clone(), completion) {
            Ok(channel) => channel,
            Err(error) => return Exit::Fail((setup.map_error)(ServerError::Memory(error))),
        };
    let trailers = std::mem::take(setup.trailers);
    let trailer_writer = writer.clone();
    let production = effect! {
    bind;
    program: program
                                   .execute(writer.clone(), match setup.scope.try_clone() { Ok(scope) => scope, Err(error) => return Exit::Fail((setup.map_error)(ServerError::Memory(error))) }),
    body: move |()| trailer_writer.trailers(trailers.clone()),
    };
    let close_writer = writer;
    let finish = effect_resource! {
        ensuring;
        program: production,
        release: move |outcome| {
        if !matches!(outcome, effect::PrimaryOutcomeRef::Succeeded) {
            close_completion.fail();
        }
        let writer = close_writer.clone();
            effect_sync! {
                body: move || writer.finish(),
            }
        },
    };
    let wait = completion_wait_effect(wait, setup.map_error.clone(), setup.storage);
    let finish = effect! {
        bind; program: finish,
        body: move |()| wait.clone(),
    };
    let mut response = http::Response::new(body);
    *response.status_mut() = setup.status;
    *response.headers_mut() = std::mem::take(setup.headers);
    Exit::Success(PreparedReply {
        response,
        finish,
        completion,
        delivery,
    })
}

/// File reply selection that keeps the opened file through the chosen response path.
enum FileReplyBody<E: Send + 'static, R: Send + Sync + 'static> {
    /// Incremental reader for the selected file span.
    Stream(
        /// Scoped producer that owns the open file.
        BodyProgram<E, R>,
    ),
    /// No emitted body, while keeping the open file for orderly release.
    Empty(
        /// File checked while selecting headers and response status.
        tokio::fs::File,
    ),
}

/// Mutable response metadata needed to negotiate a file range.
struct FileReplyFields<'a> {
    /// Status updated for an unsatisfiable or partial selection.
    status: &'a mut StatusCode,
    /// Headers receiving file range and length metadata.
    headers: &'a mut HeaderMap,
}

/// Opens the file and prepares the selected range without running a body for a head request.
async fn prepare_file<E: Send + 'static, R: Send + Sync + 'static>(
    path: PathBuf,
    request: &Request,
    policy: BodyPolicy,
    map_error: &Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    fields: &mut FileReplyFields<'_>,
) -> std::ops::ControlFlow<Exit<PreparedReply<E, R>, E>, FileReplyBody<E, R>> {
    use std::ops::ControlFlow::{Break, Continue};
    let file = match tokio::fs::File::open(path).await {
        Ok(file) => file,
        Err(error) => return Break(Exit::Fail(map_error(ServerError::Io(error)))),
    };
    let length = match file.metadata().await {
        Ok(metadata) => metadata.len(),
        Err(error) => return Break(Exit::Fail(map_error(ServerError::Io(error)))),
    };
    let (start, end, partial) = match file_range(request, fields.headers, length) {
        Ok(Some(range)) => range,
        Ok(None) => {
            *fields.status = StatusCode::RANGE_NOT_SATISFIABLE;
            if let Ok(value) = HeaderValue::try_from(format!("bytes */{length}"))
                && let Err(error) =
                    insert_response_header(fields.headers, http::header::CONTENT_RANGE, value)
            {
                return Break(Exit::Fail(map_error(error)));
            }
            return Continue(FileReplyBody::Empty(file));
        }
        Err(error) => return Break(Exit::Fail(map_error(error))),
    };
    let remaining = match Reply::<E, R>::apply_file_range_fields(
        fields.status,
        fields.headers,
        start,
        end,
        partial,
        length,
    ) {
        Ok(remaining) => remaining,
        Err(error) => return Break(Exit::Fail(map_error(error))),
    };
    if request.method() == Method::HEAD {
        return Continue(FileReplyBody::Empty(file));
    }
    Continue(FileReplyBody::Stream(file_body(
        file, start, remaining, policy, map_error,
    )))
}

/// Creates the incremental producer that reads the negotiated byte span from the open file.
fn file_body<E: Send + 'static, R: Send + Sync + 'static>(
    file: tokio::fs::File,
    start: u64,
    remaining: u64,
    policy: BodyPolicy,
    map_error: &Arc<dyn Fn(ServerError) -> E + Send + Sync>,
) -> BodyProgram<E, R> {
    let file = Arc::new(std::sync::Mutex::new(Some(file)));
    let map = map_error.clone();
    stream! {
        body: move |writer| {
        let file = file.clone();
        let map = map.clone();
        let storage = match writer.storage().map(effect::EffectConstruction::try_clone).transpose() {
            Ok(storage) => storage,
            Err(error) => {
                return crate::endpoint::from_result_in(
                    writer.storage(),
                    Err(map(ServerError::Memory(error))),
                );
            }
        };
        crate::endpoint::native_once_in(storage.as_ref(), move |env: Arc<R>, context| {
            let file = file.clone();
            let writer = writer.clone();
            let map = map.clone();
            async move {
                let Some(mut file) = file
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take()
                else {
                    return Exit::Die(effect::Defect::static_message(
                        "file reply already consumed",
                    ));
                };
                if let Err(error) =
                    file.seek(std::io::SeekFrom::Start(start)).await
                {
                    return Exit::Fail(map(ServerError::Io(error)));
                }
                let mut remaining = remaining;
                while remaining > 0 {
                    let size = usize::try_from(remaining)
                        .unwrap_or(usize::MAX)
                        .min(policy.chunk_bytes.get());
                    let mut bytes = Vec::new();
                    if bytes.try_reserve_exact(size).is_err() {
                        return Exit::Fail(map(ServerError::Memory(
                            effect::memory::MemoryError::CollectionReservationFailed,
                        )));
                    }
                    bytes.resize(size, 0);
                    let read =
                        match file.read(&mut bytes).await {
                            Ok(0) => return Exit::Fail(map(
                                ServerError::Invalid(
                                    "file truncated during delivery"
                                        .into(),
                                ),
                            )),
                            Ok(read) => read,
                            Err(error) => {
                                return Exit::Fail(map(
                                    ServerError::Io(error),
                                ));
                            }
                        };
                    bytes.truncate(read);
                    remaining = remaining.saturating_sub(read as u64);
                    let result = effect::effect! {
                        run_in_context;
                        context: context,
                        program: crate::stream! { write; writer: writer, bytes: Bytes::from(bytes), },
                        environment: env.clone(),
                    }
                        .await;
                    if !matches!(result, Exit::Success(())) {
                        return result;
                    }
                }
                Exit::Success(())
            }
        })
        },
    }
}

/// Explicit trusted markup; dynamic strings use `HtmlContent::text` escaping.
pub struct HtmlContent(
    /// Markup escaped on input or explicitly attested as trusted.
    String,
);
/// Return the HTML entity for an escaped ASCII character, if any.
const fn html_entity(byte: u8) -> Option<&'static str> {
    match byte {
        b'&' => Some("&amp;"),
        b'<' => Some("&lt;"),
        b'>' => Some("&gt;"),
        b'"' => Some("&quot;"),
        b'\'' => Some("&#39;"),
        _ => None,
    }
}
impl HtmlContent {
    /// Escape untrusted text for HTML text/attribute contexts.
    pub fn text(text: impl AsRef<str>) -> Self {
        let text = text.as_ref();
        let bytes = text.as_bytes();
        let Some(first) = bytes.iter().position(|&byte| html_entity(byte).is_some()) else {
            return Self(text.to_owned());
        };
        let mut escaped_len = text.len();
        if let Some(tail) = bytes.get(first..) {
            for &byte in tail {
                if let Some(entity) = html_entity(byte)
                    && let Some(next) = escaped_len.checked_add(entity.len() - 1)
                {
                    escaped_len = next;
                }
            }
        }
        let mut escaped = String::with_capacity(escaped_len);
        if let Some(prefix) = text.get(..first) {
            escaped.push_str(prefix);
        }
        let mut start = first;
        if let Some(tail) = bytes.get(first..) {
            for (offset, &byte) in tail.iter().enumerate() {
                let Some(entity) = html_entity(byte) else {
                    continue;
                };
                let index = first + offset;
                if let Some(chunk) = text.get(start..index) {
                    escaped.push_str(chunk);
                }
                escaped.push_str(entity);
                start = index + 1;
            }
        }
        if let Some(suffix) = text.get(start..) {
            escaped.push_str(suffix);
        }
        Self(escaped)
    }
    /// Mark caller-owned already trusted HTML. This is an explicit trust boundary.
    #[must_use]
    pub const fn trusted(html: String) -> Self {
        Self(html)
    }
    #[cfg(test)]
    pub(crate) const fn as_str(&self) -> &str {
        self.0.as_str()
    }
}
/// A validated serialized Set-Cookie field, preserving one field per cookie.
pub struct ReplyCookie(
    /// Validated native header value for exactly one cookie.
    HeaderValue,
);
impl ReplyCookie {
    /// Validate the native cookie serialization before staging response metadata.
    ///
    /// # Errors
    ///
    /// Returns `Invalid` if the cookie serialization cannot be represented as a
    /// native Set-Cookie header.
    pub fn new(
        cookie: impl std::borrow::Borrow<cookie::Cookie<'static>>,
    ) -> Result<Self, ServerError> {
        let cookie: &cookie::Cookie<'static> = std::borrow::Borrow::borrow(&cookie);
        HeaderValue::try_from(cookie.to_string())
            .map(Self)
            .map_err(|_| ServerError::Invalid("Set-Cookie".into()))
    }
    /// Construct a removal cookie using native expiry/max-age semantics and caller-selected scope.
    ///
    /// # Errors
    ///
    /// Returns `Invalid` if the removal cookie serialization cannot be represented
    /// as a native Set-Cookie header.
    pub fn deletion(mut cookie: cookie::Cookie<'static>) -> Result<Self, ServerError> {
        cookie.make_removal();
        Self::new(cookie)
    }
    /// Borrow the validated native `Set-Cookie` header value.
    #[must_use]
    pub const fn as_header_value(&self) -> &HeaderValue {
        &self.0
    }
}
/// A finite-response witness. Opaque/native/stream replies cannot acquire this witness implicitly.
#[derive(Clone)]
pub struct FiniteReply {
    /// Native response status, validated against body-forbidden codes.
    pub status: StatusCode,
    /// Staged native headers; cache selection must inspect authorization/cookie policy.
    pub headers: HeaderMap,
    /// Immutable shared bytes; cloning this witness does not copy the encoded payload.
    pub bytes: Bytes,
}
/// Ordered metadata operations apply to the final selected native response fields.
enum HeaderOperation {
    /// Replace every existing value, including terminal-generated metadata.
    Set(
        /// Target header name whose prior occurrences are replaced.
        HeaderName,
        /// Replacement field value.
        HeaderValue,
    ),
    /// Retain repeated fields in source order.
    Append(
        /// Target header name retaining its prior occurrences.
        HeaderName,
        /// Additional field value appended in source order.
        HeaderValue,
    ),
    /// Remove every existing terminal or previously staged field value.
    Remove(
        /// Header name whose staged occurrences are all deleted.
        HeaderName,
    ),
}
/// Maps native header map capacity refusal to the reply head-field limit.
const fn response_header_limit(_: http::header::MaxSizeReached) -> ServerError {
    ServerError::OutputLimit(crate::OutputLimit::HeadFields)
}

/// Replaces the named header and reports native header capacity refusal.
fn insert_response_header(
    headers: &mut HeaderMap,
    name: HeaderName,
    value: HeaderValue,
) -> Result<(), ServerError> {
    headers
        .try_insert(name, value)
        .map(|_| ())
        .map_err(response_header_limit)
}

/// Appends a header value while retaining any previously staged occurrences.
fn append_response_header(
    headers: &mut HeaderMap,
    name: HeaderName,
    value: HeaderValue,
) -> Result<(), ServerError> {
    headers
        .try_append(name, value)
        .map(|_| ())
        .map_err(response_header_limit)
}

/// Apply staged operations once to the actual selected response without reordering them.
fn apply_fields(fields: Vec<HeaderOperation>, headers: &mut HeaderMap) -> Result<(), ServerError> {
    for field in fields {
        match field {
            HeaderOperation::Set(name, value) => insert_response_header(headers, name, value)?,
            HeaderOperation::Append(name, value) => append_response_header(headers, name, value)?,
            HeaderOperation::Remove(name) => {
                headers.remove(name);
            }
        }
    }
    Ok(())
}

/// Sink for a typed header's encoded values, retaining the first capacity failure.
struct ResponseHeaderEncoder<'a> {
    /// Native map receiving the typed header values.
    headers: &'a mut HeaderMap,
    /// Name repeated for every encoded field value.
    name: HeaderName,
    /// Whether the next value replaces existing fields for this name.
    first: bool,
    /// Whether native capacity refused a field value.
    failed: bool,
}
impl Extend<HeaderValue> for ResponseHeaderEncoder<'_> {
    /// Stages typed values in order and stops on the first native capacity failure.
    fn extend<T: IntoIterator<Item = HeaderValue>>(&mut self, values: T) {
        for value in values {
            if self.failed {
                break;
            }
            self.failed = if self.first {
                self.headers.try_insert(self.name.clone(), value).is_err()
            } else {
                self.headers.try_append(self.name.clone(), value).is_err()
            };
            self.first = false;
        }
    }
}
/// Sink encoding `Cache-Control` values directly into staged header operations.
struct CacheControlEncoder<'a> {
    /// Staged header operation list receiving encoded `Cache-Control` values.
    fields: &'a mut Vec<HeaderOperation>,
}
impl Extend<HeaderValue> for CacheControlEncoder<'_> {
    /// Pushes each encoded `Cache-Control` value directly without an intermediate `Vec`.
    fn extend<T: IntoIterator<Item = HeaderValue>>(&mut self, values: T) {
        self.fields.extend(
            values
                .into_iter()
                .map(|value| HeaderOperation::Set(http::header::CACHE_CONTROL, value)),
        );
    }
}
/// Encodes a typed header into the destination without collecting intermediate values.
fn encode_response_header<H: headers::Header>(
    headers: &mut HeaderMap,
    value: &H,
) -> Result<(), ServerError> {
    let mut encoder = ResponseHeaderEncoder {
        headers,
        name: H::name().clone(),
        first: true,
        failed: false,
    };
    value.encode(&mut encoder);
    if encoder.failed {
        Err(ServerError::OutputLimit(crate::OutputLimit::HeadFields))
    } else {
        Ok(())
    }
}

/// Publishes any entity tag and last-modified validators as typed response headers.
fn write_response_validators(
    validators: &ResourceValidators,
    headers: &mut HeaderMap,
) -> Result<(), ServerError> {
    if let Some(etag) = &validators.etag {
        encode_response_header(headers, &etag.clone())?;
    }
    if let Some(modified) = validators.last_modified {
        encode_response_header(headers, &headers::LastModified::from(modified))?;
    }
    Ok(())
}

/// Upgrade publication awaiting registration in the request scope.
#[cfg(feature = "websocket")]
type NativePublication<E, R> = crate::websocket::UpgradeReply<E, R>;
/// Type marker for a build without WebSocket publication.
#[cfg(not(feature = "websocket"))]
type NativePublication<E, R> = std::marker::PhantomData<(E, R)>;
/// Response body ownership category; lazy renderers run only after selection/preconditions.
enum ReplyBody<E: Send + 'static, R: Send + Sync + 'static> {
    /// A finite, already encoded value.
    Finite(
        /// Shared byte contents already encoded for delivery.
        Bytes,
    ),
    /// Native opaque body retains its resource owner through terminal polling.
    Native(
        /// Opaque body polled by the native transport.
        Body,
    ),
    /// Native handshake/body plus a core-owned continuation retained through session completion.
    NativeOwned(
        /// Native response body accompanying the owner.
        Body,
        /// Work registered in the request scope through session completion.
        Effect<(), E, R>,
        /// Optional publication awaiting native upgrade commitment.
        Option<NativePublication<E, R>>,
    ),
    /// Incremental Effect producer connected to a bounded native sink.
    Program(
        /// Body producer and its delivery instructions.
        BodyProgram<E, R>,
    ),
    /// Negotiated renderer selection retains A until a single request chooses an alternative.
    Choose(
        /// One-shot callback retaining the value used for negotiation.
        Box<RepresentationChooser<E, R>>,
    ),
    /// Selected renderer, constructed only when the request's negotiation permits it.
    Render(
        /// Effect producing the chosen typed reply.
        Effect<Reply<E, R>, E, R>,
    ),
    /// Native file range reader retaining its file until body completion.
    File(
        /// Path opened when request metadata selects the file reply.
        PathBuf,
    ),
}
/// A completed response description. Values move into one request; descriptions are not reusable bodies.
pub struct Reply<E: Send + 'static, R: Send + Sync + 'static> {
    /// Validated native status.
    pub(crate) status: StatusCode,
    /// Explicit status override from a validated draft; selected renderer statuses otherwise survive.
    status_override: bool,
    /// Metadata staged before response commitment.
    pub(crate) headers: HeaderMap,
    /// Ordered native metadata mutations retained through lazy selection/rendering.
    fields: Vec<HeaderOperation>,
    /// Body ownership is consumed once at the native boundary.
    body: ReplyBody<E, R>,
    /// Optional validators evaluated before any body renderer.
    validators: Option<ResourceValidators>,
    /// Trailers are emitted after producer completion under the same scope.
    trailers: HeaderMap,
    /// Whether native header capacity refused a staged trailer.
    trailers_exhausted: bool,
}
/// Draft metadata has no terminal body. Macro syntax enforces exactly one terminal operation.
pub struct ReplyDraft {
    /// Only a validated body-bearing status may accompany a terminal body.
    status: BodyStatus,
    /// Whether the caller selected a status override rather than the named OK protocol baseline.
    explicit_status: bool,
    /// Source-ordered fields apply to the final selected terminal metadata.
    fields: Vec<HeaderOperation>,
    /// Conditional validators evaluated before production.
    validators: Option<ResourceValidators>,
    /// Trailers retained for the terminal body stream.
    trailers: HeaderMap,
    /// Whether trailer staging exhausted native header capacity.
    trailers_exhausted: bool,
}
impl Default for ReplyDraft {
    /// The named HTTP OK protocol status is the reply grammar's success status.
    fn default() -> Self {
        Self::new()
    }
}
impl ReplyDraft {
    /// Start a metadata-only draft; no renderer, body or native I/O runs.
    #[must_use]
    pub fn new() -> Self {
        Self {
            status: BodyStatus::Ok,
            explicit_status: false,
            fields: Vec::new(),
            validators: None,
            trailers: HeaderMap::new(),
            trailers_exhausted: false,
        }
    }
    /// Stage a validated body-bearing status.
    #[must_use]
    pub const fn status(mut self, status: BodyStatus) -> Self {
        self.status = status;
        self.explicit_status = true;
        self
    }
    /// Replace a native validated field.
    #[must_use]
    pub fn header(mut self, name: HeaderName, value: HeaderValue) -> Self {
        self.fields.push(HeaderOperation::Set(name, value));
        self
    }
    /// Append a native field, retaining repeated values such as Set-Cookie.
    #[must_use]
    pub fn append_header(mut self, name: HeaderName, value: HeaderValue) -> Self {
        self.fields.push(HeaderOperation::Append(name, value));
        self
    }
    /// Remove every existing value for this native field.
    #[must_use]
    pub fn remove_header(mut self, name: HeaderName) -> Self {
        self.fields.push(HeaderOperation::Remove(name));
        self
    }
    /// Stage a validated redirect/resource location.
    #[must_use]
    pub fn location(self, value: HeaderValue) -> Self {
        self.header(http::header::LOCATION, value)
    }
    /// Stage created-resource status and location.
    #[must_use]
    pub fn created(self, value: HeaderValue) -> Self {
        self.status(BodyStatus::Created).location(value)
    }
    /// Stage content language selected by the caller or negotiation engine.
    #[must_use]
    pub fn content_language(self, value: HeaderValue) -> Self {
        self.header(http::header::CONTENT_LANGUAGE, value)
    }
    /// Preserve native structured Cache-Control semantics.
    #[must_use]
    pub fn cache_control(mut self, value: impl std::borrow::Borrow<headers::CacheControl>) -> Self {
        let value: &headers::CacheControl = std::borrow::Borrow::borrow(&value);
        let mut encoder = CacheControlEncoder {
            fields: &mut self.fields,
        };
        <headers::CacheControl as headers::Header>::encode(value, &mut encoder);
        self
    }
    /// Stage a native validated Vary field; repeated fields remain protocol-compatible.
    #[must_use]
    pub fn vary(self, value: HeaderValue) -> Self {
        self.append_header(http::header::VARY, value)
    }
    /// Stage response validators and evaluate request preconditions before body generation.
    #[must_use]
    pub fn validators(mut self, validators: ResourceValidators) -> Self {
        self.validators = Some(validators);
        self
    }
    /// Conditional GET uses the same protocol-order preconditions before rendering.
    #[must_use]
    pub fn conditional_get(self, validators: ResourceValidators) -> Self {
        self.validators(validators)
    }
    /// Stage a native trailer, emitted under the request's body scope.
    #[must_use]
    pub fn trailer(mut self, name: HeaderName, value: HeaderValue) -> Self {
        if self.trailers.try_append(name, value).is_err() {
            self.trailers_exhausted = true;
        }
        self
    }
    /// Append one validated native cookie without coalescing Set-Cookie values.
    #[must_use]
    pub fn set_cookie(self, cookie: ReplyCookie) -> Self {
        self.append_header(http::header::SET_COOKIE, cookie.0)
    }
    /// Append a validated deletion cookie with the caller's original path/domain scope.
    #[must_use]
    pub fn delete_cookie(self, cookie: ReplyCookie) -> Self {
        self.set_cookie(cookie)
    }
    /// Apply metadata to a bodyless terminal while preserving its required native status.
    pub fn finish_bodyless<E: Send + 'static, R: Send + Sync + 'static>(
        self,
        mut reply: Reply<E, R>,
    ) -> Reply<E, R> {
        reply.fields.extend(self.fields);
        reply.validators = self.validators.or(reply.validators);
        reply.trailers = self.trailers;
        reply.trailers_exhausted |= self.trailers_exhausted;
        reply
    }
    /// Merge this draft into exactly one completed terminal reply.
    pub fn finish<E: Send + 'static, R: Send + Sync + 'static>(
        self,
        mut reply: Reply<E, R>,
    ) -> Reply<E, R> {
        if self.explicit_status {
            reply.status = self.status.native();
            reply.status_override = true;
        }
        reply.fields.extend(self.fields);
        reply.validators = self.validators.or(reply.validators);
        reply.trailers = self.trailers;
        reply.trailers_exhausted |= self.trailers_exhausted;
        reply
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Reply<E, R> {
    /// Complete a finite UTF-8 text reply without running application work.
    #[must_use]
    pub fn text(text: String) -> Self {
        Self::bytes(
            Bytes::from(text),
            HeaderValue::from_static("text/plain; charset=utf-8"),
        )
    }
    /// Complete trusted/escaped HTML; conversion transfers the encoded string.
    #[must_use]
    pub fn html(html: HtmlContent) -> Self {
        Self::bytes(
            Bytes::from(html.0),
            HeaderValue::from_static("text/html; charset=utf-8"),
        )
    }
    /// Complete a finite encoded body with an explicit native media type.
    pub fn bytes(bytes: Bytes, media: HeaderValue) -> Self {
        let mut reply = Self::empty();
        reply.headers.insert(http::header::CONTENT_TYPE, media);
        reply.body = ReplyBody::Finite(bytes);
        reply
    }
    /// Transfer a region byte owner into the response without copying the bytes.
    /// The native Bytes bridge allocates one owner control.
    pub fn lease(view: effect::memory::BufferView<'static>, media: HeaderValue) -> Self {
        Self::bytes(Bytes::from_owner(view), media)
    }
    /// Transfer prepared native bytes directly into the response.
    pub fn frame(frame: crate::PreparedNativeFrame, media: HeaderValue) -> Self {
        Self::bytes(frame.into_bytes(), media)
    }
    /// Complete an incremental body; producer evaluation remains lazy.
    pub fn stream(body: BodyProgram<E, R>, media: HeaderValue) -> Self {
        let mut reply = Self::empty();
        reply.headers.insert(http::header::CONTENT_TYPE, media);
        reply.body = ReplyBody::Program(body);
        reply
    }
    /// Complete an SSE body using the named SSE media protocol.
    #[must_use]
    pub fn sse(body: BodyProgram<E, R>) -> Self {
        Self::stream(body, crate::body::sse_content_type())
    }
    /// Complete a handwritten JSON body producer connected to the same bounded sink.
    #[must_use]
    pub fn json(body: BodyProgram<E, R>) -> Self {
        Self::stream(body, HeaderValue::from_static("application/json"))
    }
    /// Complete an extracted renderer; it runs inside the existing request context.
    #[must_use]
    pub fn render(effect: Effect<Self, E, R>) -> Self {
        let mut reply = Self::empty();
        reply.body = ReplyBody::Render(effect);
        reply
    }
    /// Complete a native response while retaining its opaque body ownership.
    #[must_use]
    pub fn native(response: http::Response<Body>) -> Self {
        let (parts, body) = response.into_parts();
        Self {
            status: parts.status,
            status_override: false,
            headers: parts.headers,
            fields: Vec::new(),
            body: ReplyBody::Native(body),
            validators: None,
            trailers: HeaderMap::new(),
            trailers_exhausted: false,
        }
    }
    /// Transfer a native response and its Effect-owned continuation into one request scope.
    /// A native 101 upgrade retains this continuation through the duplex session's settlement.
    #[must_use]
    pub fn native_owned(response: http::Response<Body>, work: Effect<(), E, R>) -> Self {
        let (parts, body) = response.into_parts();
        Self {
            status: parts.status,
            status_override: false,
            headers: parts.headers,
            fields: Vec::new(),
            body: ReplyBody::NativeOwned(body, work, None),
            validators: None,
            trailers: HeaderMap::new(),
            trailers_exhausted: false,
        }
    }
    #[cfg(feature = "websocket")]
    /// Stages a native upgrade reply and its pending publication for host registration.
    pub(crate) fn native_upgrade(
        response: http::Response<Body>,
        work: Effect<(), E, R>,
        publication: crate::websocket::UpgradeReply<E, R>,
    ) -> Self {
        let mut reply = crate::reply! { native_owned(response, work), };
        if let ReplyBody::NativeOwned(_, _, slot) = &mut reply.body {
            *slot = Some(publication);
        }
        reply
    }
    /// Complete an explicit empty OK response.
    #[must_use]
    pub fn empty() -> Self {
        Self {
            status: StatusCode::OK,
            status_override: false,
            headers: HeaderMap::new(),
            fields: Vec::new(),
            body: ReplyBody::Finite(Bytes::new()),
            validators: None,
            trailers: HeaderMap::new(),
            trailers_exhausted: false,
        }
    }
    /// Complete a body-forbidden 204 reply; the DSL rejects additional body/status operations.
    #[must_use]
    pub fn no_content() -> Self {
        let mut reply = Self::empty();
        reply.status = StatusCode::NO_CONTENT;
        reply
    }
    /// Complete a validated redirect. Its empty body never requires renderer evaluation.
    pub fn redirect(status: RedirectStatus, location: HeaderValue) -> Self {
        let mut reply = Self::empty();
        reply.status = status.0;
        reply.headers.insert(http::header::LOCATION, location);
        reply
    }
    /// Describe file delivery with native seek/read and protocol range handling.
    pub fn file_path(path: PathBuf, media: HeaderValue) -> Self {
        let mut reply = Self::empty();
        reply.body = ReplyBody::File(path);
        reply.headers.insert(http::header::CONTENT_TYPE, media);
        reply
    }
    /// Obtain a finite witness under the caller's encoded-byte limit; no streaming collection occurs.
    ///
    /// # Errors
    ///
    /// Returns `Limit` if a finite body exceeds the selected limit or carries
    /// trailers, or `Invalid` if this reply is not a finite-body reply.
    pub fn into_finite(mut self, bytes: NonZeroUsize) -> Result<FiniteReply, ServerError> {
        if self.trailers_exhausted {
            return Err(ServerError::OutputLimit(crate::OutputLimit::TrailerFields));
        }
        apply_fields(std::mem::take(&mut self.fields), &mut self.headers)?;
        match self.body {
            ReplyBody::Finite(body) if body.len() <= bytes.get() && self.trailers.is_empty() => {
                Ok(FiniteReply {
                    status: self.status,
                    headers: self.headers,
                    bytes: body,
                })
            }
            ReplyBody::Finite(_) => Err(ServerError::Limit("finite response".into())),
            ReplyBody::Native(_)
            | ReplyBody::NativeOwned(_, _, _)
            | ReplyBody::Program(_)
            | ReplyBody::Render(_)
            | ReplyBody::Choose(_)
            | ReplyBody::File(_) => Err(ServerError::Invalid(
                "finite-response witness required".into(),
            )),
        }
    }
    /// Restore a checked finite witness; immutable bytes are shared without payload copies.
    pub fn from_finite(finite: FiniteReply) -> Self {
        Self {
            status: finite.status,
            status_override: false,
            headers: finite.headers,
            fields: Vec::new(),
            body: ReplyBody::Finite(finite.bytes),
            validators: None,
            trailers: HeaderMap::new(),
            trailers_exhausted: false,
        }
    }
    /// Select the renderer lazily using media/language quality and exclusions.
    pub fn negotiate<A: Send + 'static>(choices: Representations<A, E, R>, value: A) -> Self
    where
        R: crate::HasRequest,
    {
        let mut reply = Self::empty();
        reply.body = ReplyBody::Choose(Box::new(move |request| match choices.select(request)? {
            Some(index) => match choices.items.into_iter().nth(index) {
                Some(item) => Ok(Some(ChosenReply {
                    media: item.media,
                    language: item.language,
                    render: {
                        let render = item.render;
                        let value = MetadataLock::new(Some(value));
                        effect! {
                            defer; body: move || {
                                let value = value.with(Option::take);
                                value.map_or_else(|| effect_die! {
                                    defect: effect::Defect::static_message("selected renderer value consumed"),
                                }, |value| render(value))
                            },
                        }
                    },
                })),
                None => Ok(None),
            },
            None => Ok(None),
        }));
        reply
    }

    /// Overlays rendered header values and appends trailers to the selected response.
    fn merge_rendered_fields(
        &mut self,
        headers: &HeaderMap,
        trailers: &HeaderMap,
    ) -> Result<(), ServerError> {
        if self.trailers_exhausted {
            return Err(ServerError::OutputLimit(crate::OutputLimit::TrailerFields));
        }
        for name in headers.keys() {
            self.headers.remove(name);
            for value in headers.get_all(name) {
                append_response_header(&mut self.headers, name.clone(), value.clone())?;
            }
        }
        for (name, value) in trailers {
            self.trailers
                .try_append(name.clone(), value.clone())
                .map_err(|_| ServerError::OutputLimit(crate::OutputLimit::TrailerFields))?;
        }
        Ok(())
    }

    /// Updates response length and partial-range fields for the selected file span.
    fn apply_file_range_fields(
        status: &mut StatusCode,
        headers: &mut HeaderMap,
        start: u64,
        end: u64,
        partial: bool,
        length: u64,
    ) -> Result<u64, ServerError> {
        let remaining = end.saturating_sub(start);
        if partial {
            *status = StatusCode::PARTIAL_CONTENT;
            if let Ok(range) =
                HeaderValue::try_from(format!("bytes {start}-{}/{length}", end.saturating_sub(1)))
            {
                insert_response_header(headers, http::header::CONTENT_RANGE, range)?;
            }
        }
        insert_response_header(
            headers,
            http::header::ACCEPT_RANGES,
            HeaderValue::from_static("bytes"),
        )?;
        insert_response_header(
            headers,
            http::header::CONTENT_LENGTH,
            HeaderValue::from(remaining),
        )?;
        Ok(remaining)
    }

    /// Applies request preconditions before starting a response producer.
    fn apply_response_conditions(&mut self, request: &Request) -> Result<bool, ServerError> {
        if self.trailers_exhausted {
            return Err(ServerError::OutputLimit(crate::OutputLimit::TrailerFields));
        }
        if !matches!(&self.body, ReplyBody::Render(_) | ReplyBody::Choose(_)) {
            apply_fields(std::mem::take(&mut self.fields), &mut self.headers)?;
        }
        if let Some(validators) = &self.validators {
            write_response_validators(validators, &mut self.headers)?;
            match validators.evaluate(request) {
                Ok(ConditionalOutcome::Proceed) => {}
                Ok(ConditionalOutcome::NotModified) => {
                    self.status = StatusCode::NOT_MODIFIED;
                    self.body = ReplyBody::Finite(Bytes::new());
                }
                Ok(ConditionalOutcome::PreconditionFailed) => {
                    self.status = StatusCode::PRECONDITION_FAILED;
                    self.body = ReplyBody::Finite(Bytes::new());
                }
                Err(error) => return Err(error),
            }
        }
        let upgrade = self.status == StatusCode::SWITCHING_PROTOCOLS
            && matches!(&self.body, ReplyBody::NativeOwned(_, _, _));
        if self.status.is_informational() && !upgrade {
            return Err(ServerError::Invalid(
                "informational status is not a terminal reply".into(),
            ));
        }
        Ok(upgrade
            || matches!(
                self.status,
                StatusCode::NO_CONTENT | StatusCode::RESET_CONTENT | StatusCode::NOT_MODIFIED
            ))
    }

    /// Applies the draft overlay to the selected response without restarting selection.
    fn apply_rendered_overlay(
        &mut self,
        headers: &HeaderMap,
        trailers: &HeaderMap,
        fields: &mut Vec<HeaderOperation>,
        status: StatusCode,
        status_override: bool,
    ) -> Result<(), ServerError> {
        self.merge_rendered_fields(headers, trailers)?;
        self.fields.try_reserve_exact(fields.len()).map_err(|_| {
            ServerError::Memory(effect::memory::MemoryError::CollectionReservationFailed)
        })?;
        self.fields.extend(std::mem::take(fields));
        if status_override {
            self.status = status;
            self.status_override = true;
        }
        Ok(())
    }

    /// Prepares and validates the native response headers before publication.
    fn prepare_response_headers(&mut self, request: &Request) -> Result<(), ServerError> {
        let body_forbidden = self.apply_response_conditions(request)?;
        if body_forbidden {
            self.body = match std::mem::replace(&mut self.body, ReplyBody::Finite(Bytes::new())) {
                ReplyBody::NativeOwned(_, work, publication) => {
                    ReplyBody::NativeOwned(Body::empty(), work, publication)
                }
                ReplyBody::Finite(_)
                | ReplyBody::Native(_)
                | ReplyBody::Program(_)
                | ReplyBody::Choose(_)
                | ReplyBody::Render(_)
                | ReplyBody::File(_) => ReplyBody::Finite(Bytes::new()),
            };
            self.trailers.clear();
            self.headers.remove(http::header::TRANSFER_ENCODING);
            if self.status == StatusCode::NO_CONTENT {
                self.headers.remove(http::header::CONTENT_LENGTH);
            }
        }
        if !body_forbidden
            && request.method() == Method::HEAD
            && !matches!(&self.body, ReplyBody::Choose(_) | ReplyBody::File(_))
        {
            if let ReplyBody::Finite(bytes) = &self.body {
                insert_response_header(
                    &mut self.headers,
                    http::header::CONTENT_LENGTH,
                    HeaderValue::from(bytes.len()),
                )?;
            }
            self.body = ReplyBody::Finite(Bytes::new());
        }
        if !matches!(&self.body, ReplyBody::Render(_) | ReplyBody::Choose(_)) {
            apply_fields(std::mem::take(&mut self.fields), &mut self.headers)?;
        }
        Ok(())
    }

    /// Prepare one reply under its existing owner. The returned producer still waits for delivery.
    /// Extract a plain in-memory `http::Response<Body>` with zero background producer,
    /// zero conditional validators, zero staged header operations, and zero trailers.
    /// Returns `Some(len)` alongside the response only when the body is a guaranteed-trailerless
    /// single-chunk finite/empty payload whose exact byte length is known, and `None` for
    /// arbitrary native bodies.
    /// Returns `Err(self)` unchanged for any reply that needs the full `Reply::prepare` path.
    #[allow(clippy::result_large_err)] // Returns original owned Reply without allocating when deferred.
    pub(crate) fn try_into_immediate_native(
        mut self,
    ) -> Result<(http::Response<Body>, Option<usize>), Self> {
        if !self.fields.is_empty()
            || self.validators.is_some()
            || !self.trailers.is_empty()
            || self.trailers_exhausted
        {
            return Err(self);
        }
        match self.body {
            ReplyBody::Native(body) => {
                let mut response = http::Response::new(body);
                *response.status_mut() = self.status;
                *response.headers_mut() = self.headers;
                Ok((response, None))
            }
            ReplyBody::Finite(bytes) => {
                let len = bytes.len();
                let body = if bytes.is_empty() {
                    Body::empty()
                } else {
                    Body::from(bytes)
                };
                let mut response = http::Response::new(body);
                *response.status_mut() = self.status;
                *response.headers_mut() = self.headers;
                Ok((response, Some(len)))
            }
            other @ (ReplyBody::NativeOwned(..)
            | ReplyBody::Program(_)
            | ReplyBody::Choose(_)
            | ReplyBody::Render(_)
            | ReplyBody::File(_)) => {
                self.body = other;
                Err(self)
            }
        }
    }
    #[allow(clippy::too_many_lines)]
    pub(crate) fn prepare(
        self,
        request: Request,
        scope: Scope<E>,
        policy: BodyPolicy,
        map_error: Arc<dyn Fn(ServerError) -> E + Send + Sync>,
        body_admission: Option<BodyAdmission<E>>,
        storage: Option<&effect::EffectConstruction<R, E>>,
    ) -> Effect<PreparedReply<E, R>, E, R> {
        let storage_owned = match storage
            .map(effect::EffectConstruction::try_clone)
            .transpose()
        {
            Ok(owned) => owned,
            Err(error) => {
                return crate::endpoint::from_result_in(
                    storage,
                    Err(map_error(ServerError::Memory(error))),
                );
            }
        };
        crate::endpoint::native_once_in(storage, move |env: Arc<R>, context| async move {
            let mut reply = self;
            let mut body_admission = body_admission;
            let storage = storage_owned.as_ref();
            loop {
                if let Err(error) = reply.prepare_response_headers(&request) {
                    return Exit::Fail(map_error(error));
                }
                match reply.body {
                    ReplyBody::Render(render) => match effect::effect! {
                        run_in_context;
                        context: context,
                        program: render,
                        environment: env.clone(),
                    }
                    .await
                    .into_failure()
                    {
                        Ok(mut selected) => {
                            if let Err(error) = selected.apply_rendered_overlay(
                                &reply.headers,
                                &reply.trailers,
                                &mut reply.fields,
                                reply.status,
                                reply.status_override,
                            ) {
                                return Exit::Fail(map_error(error));
                            }
                            reply = selected;
                        }
                        Err(failure) => return failure,
                    },
                    ReplyBody::Choose(select) => {
                        reply.body = match choose_response_body(
                            select,
                            &request,
                            &mut reply.status,
                            &mut reply.headers,
                            &map_error,
                        ) {
                            Ok(body) => body,
                            Err(error) => return Exit::Fail(error),
                        };
                    }
                    ReplyBody::Program(program) => {
                        return prepare_body_program(
                            &program,
                            &mut ProgramReplyPreparation {
                                request: &request,
                                scope: &scope,
                                policy,
                                map_error: &map_error,
                                admission: &mut body_admission,
                                trailers: &mut reply.trailers,
                                status: reply.status,
                                headers: &mut reply.headers,
                                storage,
                            },
                        );
                    }
                    ReplyBody::File(path) => {
                        match prepare_file(
                            path,
                            &request,
                            policy,
                            &map_error,
                            &mut FileReplyFields {
                                status: &mut reply.status,
                                headers: &mut reply.headers,
                            },
                        )
                        .await
                        {
                            std::ops::ControlFlow::Break(exit) => return exit,
                            std::ops::ControlFlow::Continue(FileReplyBody::Stream(program)) => {
                                reply.body = ReplyBody::Program(program);
                            }
                            std::ops::ControlFlow::Continue(FileReplyBody::Empty(_file)) => {
                                return prepare_native_response(
                                    Body::empty(),
                                    reply.status,
                                    reply.headers,
                                    request,
                                    map_error.clone(),
                                    body_admission.take(),
                                    storage,
                                    &map_error,
                                );
                            }
                        }
                    }
                    ReplyBody::Finite(bytes) => {
                        let body = crate::body::with_trailers(Body::from(bytes), reply.trailers);
                        return prepare_native_response(
                            body,
                            reply.status,
                            reply.headers,
                            request,
                            map_error.clone(),
                            body_admission.take(),
                            storage,
                            &map_error,
                        );
                    }
                    ReplyBody::Native(body) => {
                        return prepare_native_response(
                            crate::body::with_trailers(body, reply.trailers),
                            reply.status,
                            reply.headers,
                            request,
                            map_error.clone(),
                            body_admission.take(),
                            storage,
                            &map_error,
                        );
                    }
                    ReplyBody::NativeOwned(body, work, publication) => {
                        let prepared = match native_prepared(
                            crate::body::with_trailers(body, reply.trailers),
                            reply.status,
                            reply.headers,
                            request,
                            map_error.clone(),
                            body_admission.take(),
                            storage,
                        ) {
                            Ok(prepared) => prepared,
                            Err(error) => return Exit::Fail(map_error(ServerError::Memory(error))),
                        };
                        return finish_native_work(
                            work,
                            publication,
                            prepared,
                            &scope,
                            &env,
                            context,
                            storage,
                        )
                        .await;
                    }
                }
            }
        })
    }
}
/// Redirect codes are selected explicitly and validated separately from body statuses.
#[derive(Clone, Copy)]
pub struct RedirectStatus(
    /// Status validated against the supported HTTP redirect codes.
    StatusCode,
);
impl RedirectStatus {
    /// Validate a native 301/302/303/307/308 redirect status.
    ///
    /// # Errors
    ///
    /// Returns `Invalid` unless status is one of the supported redirect statuses.
    pub fn new(status: StatusCode) -> Result<Self, ServerError> {
        if matches!(
            status,
            StatusCode::MOVED_PERMANENTLY
                | StatusCode::FOUND
                | StatusCode::SEE_OTHER
                | StatusCode::TEMPORARY_REDIRECT
                | StatusCode::PERMANENT_REDIRECT
        ) {
            Ok(Self(status))
        } else {
            Err(ServerError::Invalid("redirect status".into()))
        }
    }
}
/// Selected native representation metadata plus an unevaluated renderer.
struct ChosenReply<E: Send + 'static, R: Send + Sync + 'static> {
    /// Concrete selected media type.
    media: HeaderValue,
    /// Selected language tag when declared.
    language: Option<HeaderValue>,
    /// Lazy renderer receives the moved application value only after selection.
    render: Effect<Reply<E, R>, E, R>,
}
/// An interpreted response plus remaining owned producer/delivery work.
pub struct PreparedReply<E: Send + 'static, R: Send + Sync + 'static> {
    /// Response transfers into axum once; constructing it is not completion.
    pub(crate) response: http::Response<Body>,
    /// Managed body program and delivery gate run before request scope closure.
    pub(crate) finish: Effect<(), E, R>,
    /// Native boundary state for completion observers.
    pub(crate) completion: BodySignal,
    /// Separate completion owners reserved for delivery tracking.
    pub(crate) delivery: [BodySignal; 2],
}
/// A concrete media/language representation with a lazy typed renderer.
pub struct Representation<A, E: Send + 'static, R: Send + Sync + 'static> {
    /// Checked native concrete media type.
    media: HeaderValue,
    /// Optional validated language tag.
    language: Option<HeaderValue>,
    /// Selected renderer moves A once; alternatives never run eagerly.
    render: Arc<RepresentationRenderer<A, E, R>>,
}
impl<A, E: Send + 'static, R: Send + Sync + 'static> Representation<A, E, R> {
    /// Validate concrete media/language metadata before serving; no renderer is invoked.
    ///
    /// # Errors
    ///
    /// Returns `Invalid` for non-text or malformed/wildcard media metadata, or
    /// invalid language metadata, before any renderer is invoked.
    pub fn new(
        media: HeaderValue,
        language: Option<HeaderValue>,
        render: impl Fn(A) -> Effect<Reply<E, R>, E, R> + Send + Sync + 'static,
    ) -> Result<Self, ServerError> {
        let text = media
            .to_str()
            .map_err(|_| ServerError::Invalid("media type".into()))?;
        let base = text.split(';').next().unwrap_or("");
        let mut values = std::iter::once(&media);
        <headers::ContentType as headers::Header>::decode(&mut values)
            .map_err(|_| ServerError::Invalid("media type".into()))?;
        if !base.contains('/') || base.contains('*') {
            return Err(ServerError::Invalid("concrete media type".into()));
        }
        if let Some(language) = &language {
            let text = language
                .to_str()
                .map_err(|_| ServerError::Invalid("language".into()))?;
            if text.is_empty()
                || !text.split('-').all(|part| {
                    !part.is_empty()
                        && part
                            .chars()
                            .all(|character| character.is_ascii_alphanumeric())
                })
            {
                return Err(ServerError::Invalid("language".into()));
            }
        }
        Ok(Self {
            media,
            language,
            render: Arc::new(render),
        })
    }
}
/// Ordered nonempty representation alternatives checked once at registration time.
pub struct Representations<A, E: Send + 'static, R: Send + Sync + 'static> {
    /// Declaration order breaks otherwise equal preferences.
    items: Vec<Representation<A, E, R>>,
}
impl<A, E: Send + 'static, R: Send + Sync + 'static> Representations<A, E, R> {
    /// Reject empty/duplicate alternatives without evaluating renderers.
    ///
    /// # Errors
    ///
    /// Returns `Configuration` for an empty or duplicate representation set, or
    /// propagates invalid media metadata or a memory refusal while reserving duplicate
    /// tracking. No renderer runs during construction.
    pub fn new(items: Vec<Representation<A, E, R>>) -> Result<Self, ServerError> {
        if items.is_empty() {
            return Err(ServerError::Configuration("empty representations".into()));
        }
        let mut seen: Vec<(MediaParts<'_>, Option<&str>)> = Vec::new();
        seen.try_reserve_exact(items.len()).map_err(|_| {
            ServerError::Memory(effect::memory::MemoryError::CollectionReservationFailed)
        })?;
        for item in &items {
            let media = media_parts(
                item.media
                    .to_str()
                    .map_err(|_| ServerError::Invalid("media type".into()))?,
            )?;
            let language = item
                .language
                .as_ref()
                .and_then(|language| language.to_str().ok());
            if seen.iter().any(|(previous, previous_language)| {
                previous.equivalent(&media)
                    && match (previous_language, language) {
                        (Some(previous), Some(language)) => previous.eq_ignore_ascii_case(language),
                        (None, None) => true,
                        _ => false,
                    }
            }) {
                return Err(ServerError::Configuration(
                    "duplicate representation".into(),
                ));
            }
            seen.push((media, language));
        }
        drop(seen);
        Ok(Self { items })
    }
    /// Select by most-specific range, then quality; exclusions override less-specific wildcards.
    ///
    /// # Errors
    ///
    /// Returns `Invalid` if the request `Accept` / `Accept-Language` headers or an offered
    /// representation media type cannot be parsed.
    pub fn select(&self, request: &Request) -> Result<Option<usize>, ServerError> {
        select_representation_from_headers_iter(
            self.items
                .iter()
                .map(|item| (&item.media, item.language.as_ref())),
            request.headers(),
        )
    }
}

/// Select the highest-ranked `(media_type, optional_language)` offer against RFC 9110
/// `Accept` and `Accept-Language` request headers.
///
/// # Errors
///
/// Returns `Invalid` if the request headers or an offered media type cannot be parsed.
pub fn select_representation_from_headers(
    offers: &[(HeaderValue, Option<HeaderValue>)],
    headers: &HeaderMap,
) -> Result<Option<usize>, ServerError> {
    select_representation_from_headers_iter(
        offers
            .iter()
            .map(|(media, language)| (media, language.as_ref())),
        headers,
    )
}

fn select_representation_from_headers_iter<'a>(
    offers: impl Iterator<Item = (&'a HeaderValue, Option<&'a HeaderValue>)>,
    headers: &HeaderMap,
) -> Result<Option<usize>, ServerError> {
    let media = preferences(headers, http::header::ACCEPT)?;
    let languages = preferences(headers, http::header::ACCEPT_LANGUAGE)?;
    let mut winner = None;
    let mut best = None;
    for (index, (item_media, item_language)) in offers.enumerate() {
        let concrete = media_parts(
            item_media
                .to_str()
                .map_err(|_| ServerError::Invalid("media type".into()))?,
        )?;
        let media_match = choose_preference(&media, |preference| {
            let range = preference.range;
            let specificity = if range == "*/*" {
                0
            } else if range.ends_with("/*")
                && concrete
                    .base
                    .get(..range.len().saturating_sub(1))
                    .is_some_and(|base| base.eq_ignore_ascii_case(range.trim_end_matches('*')))
            {
                1
            } else if range.eq_ignore_ascii_case(concrete.base) {
                2
            } else {
                return None;
            };
            if !preference
                .parameters
                .iter()
                .all(|parameter| concrete.matches_parameter(parameter))
            {
                return None;
            }
            Some((specificity, preference.parameters.len()))
        });
        let language_match = item_language
            .and_then(|value| value.to_str().ok())
            .filter(|value| !value.is_empty())
            .map_or_else(
                || {
                    // RFC 9110 §12.5.4: A language-neutral offer (no Content-Language) honors
                    // an explicit `*` range in `Accept-Language` (including `*;q=0`) when present,
                    // and otherwise stays acceptable at minimum positive quality (`0.001` = 1)
                    // so explicit language-tagged offers still outrank it.
                    if languages.is_empty() {
                        Some((1000, (0, 0)))
                    } else {
                        choose_preference(&languages, |preference| {
                            (preference.range == "*").then_some((0, 0))
                        })
                        .or(Some((1, (0, 0))))
                    }
                },
                |language| {
                    choose_preference(&languages, |preference| {
                        let range = preference.range;
                        if range == "*" {
                            Some((0, 0))
                        } else if language.eq_ignore_ascii_case(range)
                            || (language
                                .get(..range.len())
                                .is_some_and(|head| head.eq_ignore_ascii_case(range))
                                && language
                                    .get(range.len()..)
                                    .is_some_and(|tail| tail.starts_with('-')))
                        {
                            Some((range.len(), 0))
                        } else {
                            None
                        }
                    })
                },
            );
        if let (Some((mq, ms)), Some((lq, ls))) = (media_match, language_match) {
            if mq == 0 || lq == 0 {
                continue;
            }
            let score = (mq, lq, ms, ls);
            if best.is_none_or(|best| score > best) {
                best = Some(score);
                winner = Some(index);
            }
        }
    }
    Ok(winner)
}
/// Native Accept family range and integer thousandths quality, avoiding float ordering ambiguity.
struct Preference<'a> {
    /// Media/language range borrowed from the request, matched without case.
    range: &'a str,
    /// RFC quality in thousandths, inclusive 0..1000.
    quality: u16,
    /// Media parameters before q contribute to both matching and specificity.
    parameters: Vec<MediaParameter<'a>>,
}
/// Parse repeated Accept-family fields with protocol quality bounds and exclusion preservation.
fn preferences(headers: &HeaderMap, name: HeaderName) -> Result<Vec<Preference<'_>>, ServerError> {
    let is_media = name == http::header::ACCEPT;
    let mut output = Vec::new();
    for value in headers.get_all(name) {
        let value = value
            .to_str()
            .map_err(|_| ServerError::Invalid("negotiation header".into()))?;
        for entry in split_quoted(value, ',')? {
            let mut parts = QuotedParts::new(entry, ';');
            let range = parts.next().transpose()?.unwrap_or("").trim();
            if is_media {
                range
                    .parse::<headers::ContentType>()
                    .map_err(|_| ServerError::Invalid("negotiation media range".into()))?;
            } else if range != "*"
                && (range.is_empty()
                    || !range.split('-').all(|part| {
                        !part.is_empty()
                            && part
                                .chars()
                                .all(|character| character.is_ascii_alphanumeric())
                    }))
            {
                return Err(ServerError::Invalid("negotiation language range".into()));
            }
            let mut quality = 1000;
            let mut seen_quality = false;
            let mut parameters = Vec::<MediaParameter<'_>>::new();
            for parameter in parts {
                let parameter = parameter?;
                let (name, value) = parameter
                    .trim()
                    .split_once('=')
                    .ok_or_else(|| ServerError::Invalid("negotiation parameter".into()))?;
                if name.trim().eq_ignore_ascii_case("q") {
                    if seen_quality {
                        return Err(ServerError::Invalid("duplicate quality".into()));
                    }
                    seen_quality = true;
                    quality = parse_quality(value.trim())?;
                } else if !seen_quality && is_media {
                    let parameter = MediaParameter::parse(parameter)?;
                    if parameters
                        .iter()
                        .any(|previous| previous.name.eq_ignore_ascii_case(parameter.name))
                    {
                        return Err(ServerError::Duplicate("media parameter".into()));
                    }
                    parameters.push(parameter);
                } else if !is_media {
                    return Err(ServerError::Invalid("language parameter".into()));
                }
            }
            output.push(Preference {
                range,
                quality,
                parameters,
            });
        }
    }
    Ok(output)
}
/// Split native header lists while retaining delimiters inside escaped quoted strings.
fn split_quoted(text: &str, separator: char) -> Result<Vec<&str>, ServerError> {
    let mut output = Vec::new();
    let mut quoted = false;
    let mut escaped = false;
    let mut start = 0;
    for (index, character) in text.char_indices() {
        if escaped {
            escaped = false;
            continue;
        }
        if quoted && character == '\\' {
            escaped = true;
            continue;
        }
        if character == '"' {
            quoted.toggle();
        } else if character == separator && !quoted {
            output.push(text.get(start..index).unwrap_or(""));
            start = index.saturating_add(character.len_utf8());
        }
    }
    if quoted || escaped {
        return Err(ServerError::Invalid("quoted media parameter".into()));
    }
    output.push(text.get(start..).unwrap_or(""));
    Ok(output)
}
/// A borrowed view of native-validated MIME metadata. Parameter order is irrelevant;
/// duplicate names are refused before any lookup, including on the actual media type.
pub struct MediaParts<'a> {
    /// Original validated media metadata from which parameter slices are borrowed.
    text: &'a str,
    /// Borrowed media type and subtype before any parameters.
    base: &'a str,
}

/// The same quoted delimiter grammar used by negotiation, without a collected Vec.
struct QuotedParts<'a> {
    /// Wire text yet to be traversed.
    remaining: Option<&'a str>,
    /// Delimiter recognized outside quoted text.
    separator: char,
}
impl<'a> QuotedParts<'a> {
    /// Starts a borrowed iterator over quote-aware fields separated by the selected delimiter.
    const fn new(text: &'a str, separator: char) -> Self {
        Self {
            remaining: Some(text),
            separator,
        }
    }
}
impl<'a> Iterator for QuotedParts<'a> {
    /// Borrowed field or malformed quoting error.
    type Item = Result<&'a str, ServerError>;
    /// Yields the next field, ignoring escaped and quoted delimiters.
    fn next(&mut self) -> Option<Self::Item> {
        let text = self.remaining.take()?;
        let mut quoted = false;
        let mut escaped = false;
        for (index, character) in text.char_indices() {
            if escaped {
                escaped = false;
            } else if quoted && character == '\\' {
                escaped = true;
            } else if character == '"' {
                quoted.toggle();
            } else if character == self.separator && !quoted {
                self.remaining = text.get(index + character.len_utf8()..);
                return Some(Ok(text.get(..index).unwrap_or("")));
            }
        }
        Some(if quoted || escaped {
            Err(ServerError::Invalid("quoted media parameter".into()))
        } else {
            Ok(text)
        })
    }
}

/// Borrowed media parameter with its wire quoting state.
struct MediaParameter<'a> {
    /// Trimmed parameter name used for case-insensitive comparison.
    name: &'a str,
    /// Borrowed parameter value with any matching outer quotes removed.
    value: &'a str,
    /// Whether quoted escapes must be decoded when comparing the value.
    quoted: bool,
}
impl<'a> MediaParameter<'a> {
    /// Splits, trims, and checks a nonempty name and value from wire text.
    fn parse(text: &'a str) -> Result<Self, ServerError> {
        let (name, value) = text
            .trim()
            .split_once('=')
            .ok_or_else(|| ServerError::Invalid("media parameter".into()))?;
        let (name, value) = (name.trim(), value.trim());
        if name.is_empty() || value.is_empty() {
            return Err(ServerError::Invalid("media parameter".into()));
        }
        let quoted = value
            .strip_prefix('"')
            .and_then(|value| value.strip_suffix('"'));
        Ok(Self {
            name,
            value: quoted.unwrap_or(value),
            quoted: quoted.is_some(),
        })
    }
    /// Iterates over value bytes with quoted escapes consumed.
    fn decoded(&self) -> impl Iterator<Item = u8> + '_ {
        let mut bytes = self.value.bytes();
        std::iter::from_fn(move || match bytes.next() {
            Some(b'\\') if self.quoted => bytes.next(),
            byte => byte,
        })
    }
    /// Compares parameter names and decoded values using the parameter's case rules.
    fn equivalent(&self, other: &Self) -> bool {
        let insensitive = self.name.eq_ignore_ascii_case("charset");
        self.name.eq_ignore_ascii_case(other.name)
            && self
                .decoded()
                .map(|byte| {
                    if insensitive {
                        byte.to_ascii_lowercase()
                    } else {
                        byte
                    }
                })
                .eq(other.decoded().map(|byte| {
                    if insensitive {
                        byte.to_ascii_lowercase()
                    } else {
                        byte
                    }
                }))
    }
}
impl MediaParts<'_> {
    /// Iterates over parsed parameters following the media type.
    fn parameters(&self) -> impl Iterator<Item = Result<MediaParameter<'_>, ServerError>> {
        QuotedParts::new(self.text, ';')
            .skip(1)
            .map(|part| part.and_then(MediaParameter::parse))
    }
    /// Finds a wire parameter equivalent to the selected expected parameter.
    fn matches_parameter(&self, expected: &MediaParameter<'_>) -> bool {
        self.parameters()
            .filter_map(Result::ok)
            .any(|parameter| parameter.equivalent(expected))
    }
    /// Verifies that every expected parameter occurs in this borrowed media type.
    fn contains_parameters(&self, expected: &Self) -> bool {
        expected
            .parameters()
            .all(|parameter| parameter.is_ok_and(|expected| self.matches_parameter(&expected)))
    }
    /// Compares base type and complete parameter sets independently of parameter order.
    fn equivalent(&self, other: &Self) -> bool {
        self.base.eq_ignore_ascii_case(other.base)
            && self.parameters().count() == other.parameters().count()
            && self.contains_parameters(other)
    }
    /// Checks that actual metadata matches the expected base type and required parameters.
    pub(crate) fn accepts(&self, actual: &Self) -> bool {
        self.base.eq_ignore_ascii_case(actual.base) && actual.contains_parameters(self)
    }
}

/// Keep native MIME validation, then compare borrowed wire fields. There is no
/// formatted MIME String, split Vec, parameter `BTreeMap`, or copied name/value.
///
/// # Errors
///
/// Propagates native media or quoted-parameter syntax errors, or returns
/// `Duplicate` for repeated media parameter names.
pub fn media_parts(text: &str) -> Result<MediaParts<'_>, ServerError> {
    text.parse::<headers::ContentType>()
        .map_err(|_| ServerError::Invalid("media type".into()))?;
    let base = QuotedParts::new(text, ';')
        .next()
        .transpose()?
        .unwrap_or("")
        .trim();
    // Native MIME normalization removes an entirely empty parameter list.
    // Preserve that rule without formatting its owned representation. A trailing
    // empty part AFTER a real parameter remains visible, matching the previous
    // parser's validation; native validation above still rejects interior gaps.
    let text = match text.split_once(';') {
        Some((_, parameters)) if parameters.trim().is_empty() => base,
        _ => text,
    };
    let media = MediaParts { text, base };
    for (index, parameter) in media.parameters().enumerate() {
        let parameter = parameter?;
        for previous in media.parameters().take(index) {
            if previous?.name.eq_ignore_ascii_case(parameter.name) {
                return Err(ServerError::Duplicate("media parameter".into()));
            }
        }
    }
    Ok(media)
}
/// RFC 9110 qvalue precision is at most three decimal digits and never exceeds one.
fn parse_quality(text: &str) -> Result<u16, ServerError> {
    let (whole, fraction) = text.split_once('.').unwrap_or((text, ""));
    if !matches!(whole, "0" | "1")
        || fraction.len() > 3
        || !fraction.bytes().all(|byte| byte.is_ascii_digit())
        || (whole == "1" && fraction.bytes().any(|byte| byte != b'0'))
    {
        return Err(ServerError::Invalid("quality".into()));
    }
    if whole == "1" {
        return Ok(1000);
    }
    let value = fraction
        .bytes()
        .fold(0u16, |value, digit| value * 10 + u16::from(digit - b'0'));
    Ok(match fraction.len() {
        0 => 0,
        1 => value * 100,
        2 => value * 10,
        _ => value,
    })
}
/// Match specificity before quality, so a specific q=0 excludes a wildcard q=1.
fn choose_preference(
    preferences: &[Preference<'_>],
    matches: impl Fn(&Preference<'_>) -> Option<(usize, usize)>,
) -> Option<(u16, (usize, usize))> {
    if preferences.is_empty() {
        return Some((1000, (0, 0)));
    }
    preferences
        .iter()
        .filter_map(|preference| {
            matches(preference).map(|specificity| (preference.quality, specificity))
        })
        .max_by_key(|(quality, specificity)| (*specificity, *quality))
}

// Both aliases remain local until all retains succeed. Refusal on the second
// retain drops the first alias and leaves the original completion owner intact.
/// Reserves both delivery owners before any of them can escape the preparation path.
fn delivery_reservations(
    completion: &BodySignal,
) -> Result<[BodySignal; 2], effect::memory::MemoryError> {
    Ok([completion.try_clone()?, completion.try_clone()?])
}

/// Wrap a native finite/opaque body and await actual body delivery under its request owner.
fn native_prepared<E: Send + 'static, R: Send + Sync + 'static>(
    body: Body,
    status: StatusCode,
    headers: HeaderMap,
    request: impl std::borrow::Borrow<Request>,
    map: Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    body_admission: Option<BodyAdmission<E>>,
    storage: Option<&effect::EffectConstruction<R, E>>,
) -> Result<PreparedReply<E, R>, effect::memory::MemoryError> {
    let request: &Request = request.borrow();
    let (completion, wait) =
        crate::body::admitted_signal(request.cancellation().try_clone()?, body_admission);
    let delivery = delivery_reservations(&completion)?;
    let observed_completion = completion.try_clone()?;
    let observed = crate::body::ObservedBody {
        body,
        completion: observed_completion,
        limits: None,
        failed: false,
    };
    let mut response = http::Response::new(Body::new(observed));
    *response.status_mut() = status;
    *response.headers_mut() = headers;
    let finish = completion_wait_effect(wait, map, storage);
    Ok(PreparedReply {
        response,
        finish,
        completion,
        delivery,
    })
}
// Aggregate the physically retained channel outcomes in publication order.
/// Aggregates retained producer and delivery failures in publication order.
fn finish_prepared_channel<E: Send + 'static>(
    produced: Exit<(), E>,
    body: crate::BodyOutcome,
    writer: crate::prepared_streaming_channel::Writer,
    resources: crate::prepared_body_completion::PreparedBodyExitResources<E>,
    map: &Arc<dyn Fn(ServerError) -> E + Send + Sync>,
) -> Exit<(), E> {
    use crate::prepared_streaming_channel::{BodyChannelFailure as Failure, FailurePhase};
    let mut failures = [
        writer.take_failure(),
        writer.take_failure(),
        writer.take_failure(),
    ];
    let mut promoted = false;
    let mut primary = produced;
    if matches!(primary, Exit::Success(())) {
        if let Some(slot) = failures
            .iter_mut()
            .find(|item| matches!(item, Some((FailurePhase::Native, _))))
            && let Some((_, failure)) = slot.take()
        {
            let (next_primary, remaining) = match failure {
                Failure::Memory(error) => (Exit::Fail(map(ServerError::Memory(error))), None),
                Failure::MemoryWithCleanup { primary, cleanup } => (
                    Exit::Fail(map(ServerError::Memory(primary))),
                    Some(Failure::Queue(cleanup)),
                ),
                Failure::Queue(Exit::FinalizationFailed(details)) => {
                    let effect::Finalization {
                        primary,
                        first,
                        rest,
                    } = details;
                    let primary = match primary {
                        effect::PrimaryOutcome::Succeeded => Exit::Success(()),
                        effect::PrimaryOutcome::Failed(_) => {
                            Exit::Fail(map(ServerError::Disconnected))
                        }
                        effect::PrimaryOutcome::Defected(defect) => Exit::Die(defect),
                        effect::PrimaryOutcome::WasInterrupted => Exit::Interrupted,
                    };
                    let cleanup = Exit::FinalizationFailed(effect::Finalization {
                        primary: effect::PrimaryOutcome::Succeeded,
                        first,
                        rest,
                    });
                    (primary, Some(Failure::Queue(cleanup)))
                }
                Failure::Queue(Exit::Success(())) => (Exit::Success(()), None),
                Failure::Queue(Exit::Fail(_)) => (Exit::Fail(map(ServerError::Disconnected)), None),
                Failure::Queue(Exit::Die(defect)) => (Exit::Die(defect), None),
                Failure::Queue(Exit::Interrupted) => (Exit::Interrupted, None),
            };
            primary = next_primary;
            *slot = remaining.map(|failure| (FailurePhase::Native, failure));
            promoted = true;
        }
        if !promoted && !matches!(body, crate::BodyOutcome::Completed) {
            primary = Exit::Fail(map(ServerError::Disconnected));
        }
    }
    let mut accumulator =
        effect::PreparedCleanupAccumulator::from_reserved(primary, resources.cleanup);
    for (failure, mapper) in failures.into_iter().zip(resources.mappers) {
        if let Some((_, failure)) = failure {
            match failure {
                Failure::Queue(exit) => {
                    accumulator.append_cleanup(
                        effect::effect_future! { exit_mapper_map; mapper: mapper, outcome: exit, on_error: |_| map(ServerError::Disconnected), },
                    );
                }
                Failure::Memory(error) => {
                    accumulator.append_cleanup(Exit::Fail(map(ServerError::Memory(error))));
                }
                Failure::MemoryWithCleanup { primary, cleanup } => {
                    accumulator.append_cleanup(Exit::Fail(map(ServerError::Memory(primary))));
                    accumulator.append_cleanup(
                        effect::effect_future! { exit_mapper_map; mapper: mapper, outcome: cleanup, on_error: |_| map(ServerError::Disconnected), },
                    );
                }
            }
        }
    }
    let outcome = accumulator.finish();
    // Retain the channel owner through complete outcome aggregation, then
    // release config before writer at the original parameter drop boundary.
    drop(resources.config);
    drop(writer);
    outcome
}
/// Turns completion into a managed wait that maps incomplete delivery to a typed error.
fn completion_wait_effect<E: Send + 'static, R: Send + Sync + 'static>(
    wait: BodySignalWait,
    map: Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    storage: Option<&effect::EffectConstruction<R, E>>,
) -> Effect<(), E, R> {
    match wait {
        BodySignalWait::Ordinary(gate) => effect_try_future! {
            body: move |_| { let gate = gate.clone(); async move {
                match gate.wait().await { crate::BodyOutcome::Completed => Ok(()), crate::BodyOutcome::Open | crate::BodyOutcome::Failed | crate::BodyOutcome::Disconnected => Err(ServerError::Disconnected) }
            } }, on_error: move |error| map(error),
        },
        BodySignalWait::Prepared(wait) => {
            if let Some(storage) = storage {
                effect_try_future! {
                    once; storage: storage, body: move |_| async move {
                        match wait.await { crate::BodyOutcome::Completed => Ok(()), crate::BodyOutcome::Open | crate::BodyOutcome::Failed | crate::BodyOutcome::Disconnected => Err(ServerError::Disconnected) }
                    }, on_error: move |error| map(error),
                }
            } else {
                effect_try_future! {
                    once; body: move |_| async move {
                        match wait.await { crate::BodyOutcome::Completed => Ok(()), crate::BodyOutcome::Open | crate::BodyOutcome::Failed | crate::BodyOutcome::Disconnected => Err(ServerError::Disconnected) }
                    }, on_error: move |error| map(error),
                }
            }
        }
    }
}
/// Outcome of resolving a single RFC 9110 §14.2 `Range` request against a representation length.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ByteRangeOutcome {
    /// Serve the complete representation (`200 OK`).
    Full,
    /// Serve the inclusive byte slice `[start..=end_inclusive]` (`206 Partial Content`).
    Partial {
        /// Inclusive zero-based start offset.
        start: u64,
        /// Inclusive zero-based end offset (`>= start`, `< total_size`).
        end_inclusive: u64,
    },
    /// The requested range cannot be satisfied (`416 Range Not Satisfiable`).
    Unsatisfiable,
}

/// Resolve a validated single RFC 9110 `bytes=...` range header (including suffix ranges,
/// clamping, and optional `If-Range` precondition check).
///
/// Multiple comma-separated ranges fall back to [`ByteRangeOutcome::Full`] as HTTP allows.
///
/// # Errors
/// Returns `ServerError::Invalid("Range")` when the `Range` header is malformed.
pub fn resolve_single_byte_range(
    range_header: Option<&HeaderValue>,
    if_range: Option<&HeaderValue>,
    etag: Option<&headers::ETag>,
    last_modified: Option<&headers::LastModified>,
    length: u64,
) -> Result<ByteRangeOutcome, ServerError> {
    let Some(range_hv) = range_header else {
        return Ok(ByteRangeOutcome::Full);
    };
    // Validate via native `headers::Range` parser first.
    let mut hdrs = HeaderMap::new();
    hdrs.insert(http::header::RANGE, range_hv.clone());
    if hdrs
        .typed_try_get::<headers::Range>()
        .map_err(|_| ServerError::Invalid("Range".into()))?
        .is_none()
    {
        return Ok(ByteRangeOutcome::Full);
    }
    if let Some(if_range_hv) = if_range {
        let mut ir_hdrs = HeaderMap::new();
        ir_hdrs.insert(http::header::IF_RANGE, if_range_hv.clone());
        let matches = ir_hdrs
            .typed_try_get::<headers::IfRange>()
            .ok()
            .flatten()
            .is_some_and(|condition| !condition.is_modified(etag, last_modified));
        if !matches {
            return Ok(ByteRangeOutcome::Full);
        }
    }
    let text = range_hv
        .to_str()
        .map_err(|_| ServerError::Invalid("Range".into()))?;
    let Some(spec) = text.strip_prefix("bytes=") else {
        return Ok(ByteRangeOutcome::Full);
    };
    if spec.contains(',') {
        return Ok(ByteRangeOutcome::Full);
    }
    let (start_s, end_s) = spec
        .trim()
        .split_once('-')
        .ok_or_else(|| ServerError::Invalid("Range".into()))?;
    let parse = |s: &str| {
        s.parse::<u64>()
            .map_err(|_| ServerError::Invalid("Range".into()))
    };
    let (start, end) = if start_s.is_empty() {
        let suffix = parse(end_s)?;
        if suffix == 0 {
            return Ok(ByteRangeOutcome::Unsatisfiable);
        }
        (length.saturating_sub(suffix), length)
    } else {
        let start = parse(start_s)?;
        let end = if end_s.is_empty() {
            length
        } else {
            let last = parse(end_s)?;
            if last < start {
                return Err(ServerError::Invalid("Range".into()));
            }
            last.saturating_add(1).min(length)
        };
        (start, end)
    };
    if start >= length || end <= start {
        Ok(ByteRangeOutcome::Unsatisfiable)
    } else {
        Ok(ByteRangeOutcome::Partial {
            start,
            end_inclusive: end - 1,
        })
    }
}

/// Resolve a native validated single byte range, including suffix/clamping/If-Range.
/// Multiple ranges deliberately fall back to the complete representation as HTTP allows;
/// callers requiring multipart/byteranges can supply a native body without collection.
fn file_range(
    request: &Request,
    response: &HeaderMap,
    length: u64,
) -> Result<Option<(u64, u64, bool)>, ServerError> {
    if request.method() != Method::GET {
        return Ok(Some((0, length, false)));
    }
    let etag = response.typed_get::<headers::ETag>();
    let last_modified = response.typed_get::<headers::LastModified>();
    match resolve_single_byte_range(
        request.headers().get(http::header::RANGE),
        request.headers().get(http::header::IF_RANGE),
        etag.as_ref(),
        last_modified.as_ref(),
        length,
    )? {
        ByteRangeOutcome::Full => Ok(Some((0, length, false))),
        ByteRangeOutcome::Partial {
            start,
            end_inclusive,
        } => Ok(Some((start, end_inclusive.saturating_add(1), true))),
        ByteRangeOutcome::Unsatisfiable => Ok(None),
    }
}

/// Checked direct-writer witness. A plain codec without a writer cannot enter the HTTP body path.
pub struct JsonWriterCodec<A: Send + 'static> {
    /// Pure direct codec callbacks execute on the selected blocking provider.
    codec: effect::PureCodec<A, effect::JsonValue>,
}
impl<A: Send + 'static> Clone for JsonWriterCodec<A> {
    /// Share writer descriptions without cloning A or encoded data.
    fn clone(&self) -> Self {
        Self {
            codec: self.codec.clone(),
        }
    }
}
impl<A: Send + 'static> JsonWriterCodec<A> {
    /// Check direct native-writer support at setup; no JSON DOM/serialization fallback is installed.
    ///
    /// # Errors
    ///
    /// Returns `Configuration` if the codec does not provide the required direct
    /// JSON writer witness.
    pub fn require(codec: effect::PureCodec<A, effect::JsonValue>) -> Result<Self, ServerError> {
        if codec.has_writer() {
            Ok(Self { codec })
        } else {
            Err(ServerError::Configuration(
                "direct JSON writer witness required".into(),
            ))
        }
    }
}
impl<E, R> Reply<E, R>
where
    E: Send + 'static,
    R: effect::HasBlockingExecutor + Send + Sync + 'static,
{
    /// Encode one finite value directly into the bounded native sink on R's selected blocking worker.
    /// The witness preserves native codec checks; it does not build a JSON DOM or collect output.
    pub fn json_codec<A: Send + 'static>(
        codec: JsonWriterCodec<A>,
        value: A,
        policy: effect::JsonWriterPolicy,
    ) -> Self
    where
        R: crate::HasServerError<Error = E>,
    {
        let value = Arc::new(std::sync::Mutex::new(Some(value)));
        let body = stream! {
            body: move |writer| {
                let value = value.clone();
                let codec = codec.clone();
                if let Some(sink) = crate::body::NativeJsonSink::ordinary_from_writer(&writer) {
                    return crate::endpoint::native_once(move |env: Arc<R>, context| async move {
                        let mapper = env.clone();
                        let encode = effect_try_blocking! {
                            once; body: move |_| {
                                let value = value.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take().ok_or_else(|| effect::SchemaIssue::new(effect::SchemaIssueKind::InvalidDefinition))?;
                                let mut writer = effect::JsonWriter::with_sink(policy, sink);
                                codec.codec.write_into(&value, &mut writer)?;
                                writer.finish_sink()
                            },
                            on_error: move |issue| mapper.server_error(ServerError::Schema(issue)),
                        };
                        effect::effect! { run_in_context; context: context, program: encode, environment: env, }.await
                    });
                }
                let storage = match writer.storage().map(effect::EffectConstruction::try_clone).transpose() {
                    Ok(storage) => storage,
                    Err(error) => {
                        return crate::endpoint::native_once_in(writer.storage(), move |env: Arc<R>, _| async move {
                            Exit::Fail(env.server_error(ServerError::Memory(error)))
                        });
                    }
                };
                crate::endpoint::native_once_in(storage.as_ref(), move |env: Arc<R>, context| async move {
                    let reservation = match writer.reserve_json_writer(policy) {
                        Ok(reservation) => reservation,
                        Err(error) => return Exit::Fail(env.server_error(ServerError::Memory(error))),
                    };
                    let (sink, witness) = match crate::body::NativeJsonSink::from_writer(&writer) {
                        Ok(admitted) => admitted,
                        Err(error) => return Exit::Fail(env.server_error(ServerError::Memory(error))),
                    };
                    let mut json_writer = reservation.publish(sink);
                    let encode = effect_blocking! { once; body: move |_| {
                        let value = value.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take().ok_or_else(|| effect::SchemaIssue::new(effect::SchemaIssueKind::InvalidDefinition))?;
                        codec.codec.write_into(&value, &mut json_writer)?;
                        json_writer.finish_sink()
                    }, };
                    let worker = effect::effect! {
                        run_in_context;
                        context: context,
                        program: encode,
                        environment: env.clone(),
                    }.await;
                    match witness {
                        None => match worker { Exit::Success(Ok(())) => Exit::Success(()), Exit::Success(Err(issue)) => Exit::Fail(env.server_error(ServerError::Schema(issue))), Exit::Fail(error) => Exit::Fail(error), Exit::Die(defect) => Exit::Die(defect), Exit::Interrupted => Exit::Interrupted, Exit::FinalizationFailed(failure) => Exit::FinalizationFailed(failure) },
                        Some(witness) => {
                            let failure = witness.receiver.await.ok();
                            let primary = match worker {
                                Exit::Success(result) if failure.is_some() => { drop(result); Exit::Success(()) },
                                Exit::Success(Ok(())) => Exit::Success(()),
                                Exit::Success(Err(issue)) => Exit::Fail(env.server_error(ServerError::Schema(issue))),
                                Exit::Fail(error) => Exit::Fail(error), Exit::Die(defect) => Exit::Die(defect), Exit::Interrupted => Exit::Interrupted, Exit::FinalizationFailed(failure) => Exit::FinalizationFailed(failure),
                            };
                            match failure {
                                None => primary,
                                Some(failure) => {
                                    let native = match failure {
                                        crate::prepared_streaming_channel::RawBlockingFailure::Memory(error) => Exit::Fail(env.server_error(ServerError::Memory(error))),
                                        crate::prepared_streaming_channel::RawBlockingFailure::Disconnected => Exit::Fail(env.server_error(ServerError::Disconnected)),
                                        crate::prepared_streaming_channel::RawBlockingFailure::Queue(exit) => effect::effect_future! { exit_mapper_map; mapper: witness.mapper, outcome: exit, on_error: |_| env.server_error(ServerError::Disconnected), },
                                    };
                                    if matches!(primary, Exit::Success(())) { native } else { let mut combined = effect::PreparedCleanupAccumulator::from_reserved(primary, witness.cleanup); combined.append_cleanup(native); combined.finish() }
                                }
                            }
                        }
                    }
                })
            },
        };
        Self::json(body)
    }
}
/// Applications select the native error mapping through their original R for generated writer APIs.
pub trait HasServerError {
    /// Typed application failure associated with this environment.
    type Error: Send + 'static;
    /// Map native input/body failures without a global exception-erasing contract.
    fn server_error(&self, error: ServerError) -> Self::Error;
}

impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Representation<A, E, R> {
    /// Add a checked language tag to an existing lazy alternative.
    ///
    /// # Errors
    ///
    /// Returns `Invalid` if the language header is not valid text or is empty
    /// or contains an empty/non-alphanumeric hyphen-separated component.
    pub fn language(mut self, language: HeaderValue) -> Result<Self, ServerError> {
        let text = language
            .to_str()
            .map_err(|_| ServerError::Invalid("language".into()))?;
        if text.is_empty()
            || !text.split('-').all(|part| {
                !part.is_empty()
                    && part
                        .chars()
                        .all(|character| character.is_ascii_alphanumeric())
            })
        {
            return Err(ServerError::Invalid("language".into()));
        }
        self.language = Some(language);
        Ok(self)
    }
    /// Lazy UTF-8 text alternative; the selected callback alone produces the text.
    pub fn text(render: impl Fn(A) -> Effect<String, E, R> + Send + Sync + 'static) -> Self {
        Self {
            media: HeaderValue::from_static("text/plain; charset=utf-8"),
            language: None,
            render: Arc::new(
                move |value| effect_map! { program: render(value), map: Reply::text, },
            ),
        }
    }
    /// Lazy escaped/trusted HTML alternative with an extracted application renderer.
    pub fn html(render: impl Fn(A) -> Effect<HtmlContent, E, R> + Send + Sync + 'static) -> Self {
        Self {
            media: HeaderValue::from_static("text/html; charset=utf-8"),
            language: None,
            render: Arc::new(
                move |value| effect_map! { program: render(value), map: Reply::html, },
            ),
        }
    }
    /// Incremental representation with an explicit concrete native media type.
    ///
    /// # Errors
    ///
    /// Propagates concrete media metadata validation failure before the
    /// stream renderer is invoked.
    pub fn stream(
        media: HeaderValue,
        render: impl Fn(A) -> Effect<BodyProgram<E, R>, E, R> + Send + Sync + 'static,
    ) -> Result<Self, ServerError> {
        let reply_media = media.clone();
        Self::new(media, None, move |value| {
            let media = reply_media.clone();
            effect_map! { program: render(value), map: move |body| Reply::stream(body, media.clone()), }
        })
    }
}
impl<A, E, R> Representation<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: effect::HasBlockingExecutor + HasServerError<Error = E> + Send + Sync + 'static,
{
    /// Direct checked JSON alternative; no renderer runs during media/language selection.
    #[must_use]
    pub fn json_codec(codec: JsonWriterCodec<A>, policy: effect::JsonWriterPolicy) -> Self {
        Self {
            media: HeaderValue::from_static("application/json"),
            language: None,
            render: Arc::new(move |value| {
                effect_from_result! { once; result: Ok(Reply::json_codec(codec.clone(), value, policy)), }
            }),
        }
    }
}
/// Validated RFC 9457 problem payload. Secret/internal error values never serialize implicitly.
pub struct HttpProblem {
    /// Caller-selected problem type URI.
    pub type_uri: String,
    /// Safe human-readable summary.
    pub title: String,
    /// Named native HTTP error status.
    pub status: ProblemStatus,
    /// Optional selected safe detail.
    pub detail: Option<String>,
    /// Optional selected resource instance URI.
    pub instance: Option<String>,
}
/// Validated HTTP 4xx/5xx status for RFC 9457 problem responses.
#[derive(Clone, Copy)]
pub struct ProblemStatus(
    /// Native status validated as an HTTP client or server error.
    StatusCode,
);
impl ProblemStatus {
    /// Reject successful/informational statuses for error problem responses.
    ///
    /// # Errors
    ///
    /// Returns `Invalid` unless the selected problem status is a client or
    /// server error status.
    pub fn new(status: StatusCode) -> Result<Self, ServerError> {
        if status.is_client_error() || status.is_server_error() {
            Ok(Self(status))
        } else {
            Err(ServerError::Invalid("problem status".into()))
        }
    }
    /// Return the validated HTTP 4xx/5xx status code.
    #[must_use]
    pub const fn status_code(self) -> StatusCode {
        self.0
    }
}

impl HttpProblem {
    /// Serialize this RFC 9457 problem payload into any byte writer without building a DOM.
    ///
    /// # Errors
    ///
    /// Returns `Invalid` on JSON string serialization failure or `Io` if writing fails.
    pub fn write_json<W: std::io::Write>(&self, writer: &mut W) -> Result<(), ServerError> {
        let fields = [
            ("type", Some(self.type_uri.as_str())),
            ("title", Some(self.title.as_str())),
            ("detail", self.detail.as_deref()),
            ("instance", self.instance.as_deref()),
        ];
        writer.write_all(b"{").map_err(ServerError::Io)?;
        let mut first = true;
        for (name, value) in fields {
            if let Some(value) = value {
                if !first {
                    writer.write_all(b",").map_err(ServerError::Io)?;
                }
                first = false;
                write!(writer, "\"{name}\":").map_err(ServerError::Io)?;
                serde_json::to_writer(&mut *writer, value)
                    .map_err(|_| ServerError::Invalid("problem string encoding".into()))?;
            }
        }
        write!(writer, ",\"status\":{}}}", self.status.0.as_u16()).map_err(ServerError::Io)
    }
}

impl ValidationProblem {
    /// Serialize this RFC 9457 validation problem payload into any byte writer without building a DOM.
    ///
    /// # Errors
    ///
    /// Returns `Invalid` on JSON string serialization failure or `Io` if writing fails.
    pub fn write_json<W: std::io::Write>(&self, writer: &mut W) -> Result<(), ServerError> {
        writer.write_all(b"{\"title\":").map_err(ServerError::Io)?;
        serde_json::to_writer(&mut *writer, self.title.as_str())
            .map_err(|_| ServerError::Invalid("validation encoding".into()))?;
        write!(
            writer,
            ",\"status\":{},\"errors\":{{",
            self.status.0.as_u16()
        )
        .map_err(ServerError::Io)?;
        for (field_idx, (name, errors)) in self.errors.iter().enumerate() {
            if field_idx != 0 {
                writer.write_all(b",").map_err(ServerError::Io)?;
            }
            serde_json::to_writer(&mut *writer, name.as_str())
                .map_err(|_| ServerError::Invalid("validation field".into()))?;
            writer.write_all(b":[").map_err(ServerError::Io)?;
            for (err_idx, error) in errors.iter().enumerate() {
                if err_idx != 0 {
                    writer.write_all(b",").map_err(ServerError::Io)?;
                }
                serde_json::to_writer(&mut *writer, error.as_str())
                    .map_err(|_| ServerError::Invalid("validation message".into()))?;
            }
            writer.write_all(b"]").map_err(ServerError::Io)?;
        }
        writer.write_all(b"}}").map_err(ServerError::Io)
    }
}
/// Safe validation-problem fields, with explicit caller-selected error messages.
pub struct ValidationProblem {
    /// Validated native error status.
    pub status: ProblemStatus,
    /// Safe problem title.
    pub title: String,
    /// Ordered field error messages; no raw application error dump occurs.
    pub errors: std::collections::BTreeMap<String, Vec<String>>,
}
impl<E, R> Reply<E, R>
where
    E: Send + 'static,
    R: HasServerError<Error = E> + Send + Sync + 'static,
{
    /// Write RFC 9457 fields incrementally through the same native sink, without building a JSON DOM.
    #[must_use]
    pub fn problem(problem: HttpProblem) -> Self {
        let status = problem.status.0;
        let problem = Arc::new(std::sync::Mutex::new(Some(problem)));
        let body = stream! {
            body: move |writer| {
                let problem = problem.clone();
                let storage = match writer.storage().map(effect::EffectConstruction::try_clone).transpose() {
                    Ok(storage) => storage,
                    Err(error) => {
                        return crate::endpoint::native_once_in(writer.storage(), move |env: Arc<R>, _| async move {
                            Exit::Fail(env.server_error(ServerError::Memory(error)))
                        });
                    }
                };
                crate::endpoint::native_once_in(storage.as_ref(), move |env: Arc<R>, context| async move {
                    let Some(problem) = problem
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .take()
                    else {
                        return Exit::Die(effect::Defect::static_message("problem body already consumed"));
                    };
                    let fields = [
                        ("type", Some(problem.type_uri)),
                        ("title", Some(problem.title)),
                        ("detail", problem.detail),
                        ("instance", problem.instance),
                    ];
                    let begin = effect::effect! {
                        run_in_context;
                        context: context,
                        program: crate::stream! { write; writer: writer, bytes: Bytes::from_static(b"{"), },
                        environment: env.clone(),
                    }
                        .await;
                    if !matches!(begin, Exit::Success(())) {
                        return begin;
                    }
                    let mut first = true;
                    for (name, value) in fields {
                        if let Some(value) = value {
                            let prefix = if first { "" } else { "," };
                            first = false;
                            let Ok(value) = serde_json::to_string(&value) else {
                                return Exit::Fail(env.server_error(ServerError::Invalid(
                                    "problem string encoding".into(),
                                )));
                            };
                            let chunk = Bytes::from(format!("{prefix}\"{name}\":{value}"));
                            let result = effect::effect! {
                                run_in_context;
                                context: context,
                                program: crate::stream! { write; writer: writer, bytes: chunk, },
                                environment: env.clone(),
                            }.await;
                            if !matches!(result, Exit::Success(())) {
                                return result;
                            }
                        }
                    }
                    effect::effect! {
                        run_in_context;
                        context: context,
                        program: crate::stream! {
                            write;
                            writer: writer,
                            bytes: Bytes::from(format!(
                                ",\"status\":{}}}",
                                problem.status.0.as_u16()
                            )),
                        },
                        environment: env,
                    }
                        .await
                })
            },
        };
        let mut reply = Self::stream(body, HeaderValue::from_static("application/problem+json"));
        reply.status = status;
        reply
    }
    /// Write selected field messages as a validation problem through an incremental body program.
    #[must_use]
    #[allow(clippy::too_many_lines)]
    pub fn validation(problem: ValidationProblem) -> Self {
        let status = problem.status.0;
        let problem = Arc::new(std::sync::Mutex::new(Some(problem)));
        let body = stream! {
            body: move |writer| {
                let problem = problem.clone();
                let storage = match writer.storage().map(effect::EffectConstruction::try_clone).transpose() {
                    Ok(storage) => storage,
                    Err(error) => {
                        return crate::endpoint::native_once_in(writer.storage(), move |env: Arc<R>, _| async move {
                            Exit::Fail(env.server_error(ServerError::Memory(error)))
                        });
                    }
                };
                crate::endpoint::native_once_in(storage.as_ref(), move |env: Arc<R>, context| async move {
                    let Some(problem) = problem
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .take()
                    else {
                        return Exit::Die(effect::Defect::static_message("validation body consumed"));
                    };
                    let Ok(title) = serde_json::to_string(&problem.title) else {
                        return Exit::Fail(
                            env.server_error(ServerError::Invalid("validation encoding".into())),
                        );
                    };
                    let result = effect::effect! {
                        run_in_context;
                        context: context,
                        program: crate::stream! {
                            write;
                            writer: writer,
                            bytes: Bytes::from(format!(
                                "{{\"title\":{title},\"status\":{},\"errors\":{{",
                                status.as_u16()
                            )),
                        },
                        environment: env.clone(),
                    }
                        .await;
                    if !matches!(result, Exit::Success(())) {
                        return result;
                    }
                    let mut first_field = true;
                    for (name, errors) in problem.errors {
                        let Ok(name) = serde_json::to_string(&name) else {
                            return Exit::Fail(
                                env.server_error(ServerError::Invalid("validation field".into())),
                            );
                        };
                        let prefix = if first_field { "" } else { "," };
                        first_field = false;
                        let result = effect::effect! {
                            run_in_context;
                            context: context,
                            program: crate::stream! { write; writer: writer, bytes: Bytes::from(format!("{prefix}{name}:[")), },
                            environment: env.clone(),
                        }
                            .await;
                        if !matches!(result, Exit::Success(())) {
                            return result;
                        }
                        let mut first = true;
                        for error in errors {
                            let Ok(error) = serde_json::to_string(&error) else {
                                return Exit::Fail(env.server_error(ServerError::Invalid(
                                    "validation message".into(),
                                )));
                            };
                            let prefix = if first { "" } else { "," };
                            first = false;
                            let result = effect::effect! {
                                run_in_context;
                                context: context,
                                program: crate::stream! { write; writer: writer, bytes: Bytes::from(format!("{prefix}{error}")), },
                                environment: env.clone(),
                            }
                                .await;
                            if !matches!(result, Exit::Success(())) {
                                return result;
                            }
                        }
                        let result = effect::effect! {
                            run_in_context;
                            context: context,
                            program: crate::stream! { write; writer: writer, bytes: Bytes::from_static(b"]"), },
                            environment: env.clone(),
                        }
                            .await;
                        if !matches!(result, Exit::Success(())) {
                            return result;
                        }
                    }
                    effect::effect! {
                        run_in_context;
                        context: context,
                        program: crate::stream! { write; writer: writer, bytes: Bytes::from_static(b"}}"), },
                        environment: env,
                    }
                        .await
                })
            },
        };
        let mut reply = Self::stream(body, HeaderValue::from_static("application/problem+json"));
        reply.status = status;
        reply
    }
}

/// One-shot negotiation that moves only the selected reply.
type RepresentationChooser<E, R> =
    dyn FnOnce(&Request) -> Result<Option<ChosenReply<E, R>>, ServerError> + Send;

/// Lazy representation renderer consuming its application value.
type RepresentationRenderer<A, E, R> = dyn Fn(A) -> Effect<Reply<E, R>, E, R> + Send + Sync;

/// Checks prepared response output ownership, limits, and completion.
#[cfg(test)]
mod prepared_output_tests;
