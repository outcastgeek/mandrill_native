//! Prepared merged query, URL-encoded, and multipart fields.

use effect::memory::{
    Buffer, Bytes, FixedVector, MemoryError, PreparedMemory, RegionId, SlotLease, SlotPool,
};
use effect::{Effect, effect_try_future};
use effect_server::{
    ByteFieldBounds, ByteFormPolicy, MultipartFieldDestination, Request, ServerError,
    append_decoded_url_encoded_component,
};
use std::alloc::Layout;
use std::num::NonZeroUsize;
use std::ops::Range;
use std::sync::Arc;

use crate::form_media::{InitializeForm, MergedFormPolicy};

/// Physical prepared request and decoded field capacity.
#[derive(Clone, Copy)]
pub struct MergedFormCapacity {
    /// Maximum simultaneously retained form snapshots.
    pub forms: NonZeroUsize,
    /// Maximum stored query and body pairs together.
    pub pairs: NonZeroUsize,
    /// Combined decoded key/value byte capacity.
    pub bytes: Bytes,
    /// Maximum encoded query segments examined.
    pub query_segments: NonZeroUsize,
    /// Maximum encoded URL-encoded body segments examined.
    pub body_segments: NonZeroUsize,
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
/// Sort precedence of a decoded pair: URL-encoded body, query, then multipart.
enum Source {
    /// A URL-encoded body field, ordered before query fields.
    Body,
    /// A URI query field, ordered between URL-encoded and multipart fields.
    Query,
    /// A multipart body field, ordered after query fields.
    Multipart,
}

/// Ranges into prepared decoded bytes, together with source and insertion order.
struct Pair {
    /// Decoded field-name range in the shared byte buffer.
    key: Range<usize>,
    /// Decoded field-value range in the shared byte buffer.
    value: Range<usize>,
    /// Origin determining precedence among values with the same key.
    source: Source,
    /// Insertion index preserving repeated-value order within a source.
    order: usize,
}

/// Prepared pair table and byte backing leased together for one snapshot.
struct FormStorage {
    /// Fixed-capacity decoded pair descriptors.
    pairs: FixedVector<'static, Pair>,
    /// Shared decoded key/value backing indexed by pair ranges.
    bytes: Buffer<'static>,
}

/// Actual region storage for merged byte-valued form snapshots.
pub struct PreparedMergedForms {
    /// Pool admitting concurrently retained merged form snapshots.
    slots: SlotPool<'static, FormStorage>,
    /// Physical pair, byte, and encoded-segment bounds provisioned at startup.
    capacity: MergedFormCapacity,
}

/// A retained merged form. Values borrow the prepared byte backing.
pub struct PreparedMergedForm {
    /// Lease keeping this snapshot's pair table and byte backing alive.
    cell: SlotLease<'static, FormStorage>,
    /// Recoverable parsing diagnostic retained with successfully decoded fields.
    diagnostic: Option<ServerError>,
    /// Whether validation should exclude the diagnostic because it came from multipart parsing.
    diagnostic_is_multipart: bool,
}

#[derive(Clone, Copy)]
/// Select full merged form semantics or validation-specific body handling.
enum ReadMode {
    /// Merged form parsing under the selected policy and initialization mode.
    Merge(MergedFormPolicy, InitializeForm),
    /// Validation parsing using URL-encoded limits and compatible retained form reuse.
    Validate(ByteFormPolicy),
}

#[derive(Clone, Copy)]
/// Body-reading policy recorded with a reusable request snapshot.
enum RetainedBody {
    /// The body was read as URL-encoded data under these bounds and optional caller segment limits.
    Urlencoded(ByteFormPolicy, Option<(NonZeroUsize, NonZeroUsize)>),
    /// The body was read as multipart data under this policy.
    Multipart(MergedFormPolicy),
    /// Native completed form fields were copied without reclaiming the body.
    Acknowledged(ByteFormPolicy),
}

#[derive(Clone)]
/// Request extension identifying the owner, URI, and policy of a shared form snapshot.
struct RetainedForm {
    /// Storage owner whose identity must match for snapshot reuse.
    owner: Arc<PreparedMergedForms>,
    /// Body policy used to establish compatibility with later readers.
    body: RetainedBody,
    /// URI whose query was included when the snapshot was built.
    uri: http::Uri,
    /// Shared lease-backed snapshot retained by the request extension.
    form: Arc<PreparedMergedForm>,
}

/// Validation snapshot ownership: local when unshared, or shared through a request extension.
pub enum ValidationFormRead {
    /// Snapshot owned directly by this validation read.
    Local(
        /// Merged form owned by this validation read.
        PreparedMergedForm,
    ),
    /// Snapshot sharing the request's existing regional lease.
    Shared(
        /// Retained reference to the request's merged form.
        Arc<PreparedMergedForm>,
    ),
}

impl std::ops::Deref for ValidationFormRead {
    /// Merged form projection exposed through either ownership variant.
    type Target = PreparedMergedForm;

    /// Borrow the same merged form regardless of its local or shared ownership.
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Local(form) => form,
            Self::Shared(form) => form,
        }
    }
}

impl ReadMode {
    /// Check whether a retained body policy satisfies this read mode, including multipart-specific rules.
    fn accepts(self, body: RetainedBody) -> bool {
        match (self, body) {
            (
                Self::Validate(requested),
                RetainedBody::Urlencoded(saved, _) | RetainedBody::Acknowledged(saved),
            ) => requested == saved,
            (Self::Validate(_), RetainedBody::Multipart(_)) => true,
            (Self::Merge(requested, _), RetainedBody::Urlencoded(saved, saved_segments)) => {
                requested.urlencoded == saved
                    && saved_segments.is_none_or(|(query, body)| {
                        requested.query_segments == query && requested.body_segments == body
                    })
            }
            (Self::Merge(requested, _), RetainedBody::Acknowledged(saved)) => {
                requested.urlencoded == saved
            }
            (Self::Merge(requested, InitializeForm::FormValue), RetainedBody::Multipart(saved)) => {
                requested.multipart == saved.multipart
                    && requested.multipart_fields == saved.multipart_fields
                    && requested.multipart_values == saved.multipart_values
                    && requested.file_memory == saved.file_memory
                    && requested.query_segments == saved.query_segments
                    && requested.body_segments == saved.body_segments
            }
            (Self::Merge(_, InitializeForm::ParseForm), RetainedBody::Multipart(_)) => false,
        }
    }
}

impl PreparedMergedForms {
    /// Calculate payload and slot-table demand. The memory plan accounts for allocator overhead.
    ///
    /// # Errors
    /// Returns a memory error if pair-table layout or combined form storage demand overflows.
    pub fn storage_bytes(capacity: MergedFormCapacity) -> Result<Bytes, MemoryError> {
        let pair_bytes = Layout::array::<Pair>(capacity.pairs.get())
            .map_err(|_| MemoryError::InvalidLayout)?
            .size();
        let each = Bytes::new(pair_bytes).checked_add(capacity.bytes)?;
        SlotPool::<FormStorage>::storage_bytes(capacity.forms.get())?
            .checked_add(each.checked_mul(capacity.forms.get())?)
    }

    /// Prepare the record tables and byte buffers under the supplied pair, byte, and segment limits.
    ///
    /// # Errors
    /// Returns a memory error if the selected region cannot prepare every form record and byte buffer.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: MergedFormCapacity,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes(capacity)?;
        let slots = memory.slots(region, capacity.forms.get(), |_| {
            Ok(FormStorage {
                pairs: FixedVector::prepare(memory.allocator(region)?, capacity.pairs.get())?,
                bytes: memory.buffer(region, capacity.bytes)?,
            })
        })?;
        Ok(Self { slots, capacity })
    }

    /// Admit a complete snapshot before parsing query and eligible form body data.
    /// URL-encoded body values precede query values with the same name.
    pub fn read<E: Send + 'static, R: Send + Sync + 'static>(
        self: &Arc<Self>,
        request: &Request,
        policy: MergedFormPolicy,
        mode: InitializeForm,
        on_error: impl Fn(ServerError) -> E + Send + Sync + 'static,
    ) -> Effect<PreparedMergedForm, E, R> {
        let storage = self.clone();
        let request = request.try_clone();
        effect_try_future! {
            body: move |_| {
                let storage = storage.clone();
                let request = request.as_ref().map_err(|error| *error).and_then(Request::try_clone);
                async move { let request = request.map_err(ServerError::Memory)?; storage.read_request(&request, policy, mode).await }
            },
            on_error: on_error,
        }
    }

    /// Build a merged snapshot and return its retained partial-parse diagnostic with the fields.
    pub(crate) async fn read_request(
        &self,
        request: &Request,
        policy: MergedFormPolicy,
        mode: InitializeForm,
    ) -> Result<PreparedMergedForm, ServerError> {
        let (form, _) = self
            .read_inner(request, ReadMode::Merge(policy, mode))
            .await?;
        Ok(form)
    }

    /// Claim a snapshot slot and decode only URI query pairs under the startup segment bound.
    pub(crate) fn read_query(&self, request: &Request) -> Result<PreparedMergedForm, ServerError> {
        let mut cell = self.slots.checkout().map_err(ServerError::Memory)?;
        cell.pairs.clear();
        cell.bytes.clear();
        let query = request.uri().query().map_or(&[][..], str::as_bytes);
        let diagnostic =
            cell.append_pairs(query, self.capacity.query_segments, None, Source::Query)?;
        cell.sort_pairs();
        Ok(PreparedMergedForm {
            cell,
            diagnostic,
            diagnostic_is_multipart: false,
        })
    }

    /// Read or reuse a compatible validation snapshot under the supplied URL-encoded policy.
    pub(crate) async fn read_validation(
        self: &Arc<Self>,
        request: &Request,
        policy: ByteFormPolicy,
    ) -> Result<ValidationFormRead, ServerError> {
        self.read_shared(request, ReadMode::Validate(policy)).await
    }

    /// Share the actual body-bearing snapshot with validation and other compatible
    /// readers on this request. One native shared owner retains the existing
    /// regional lease; repeated body values and diagnostics stay in the snapshot.
    /// Incompatible policies or storage owners yield `FormPolicyConflict`.
    pub fn read_reusing_validation<E: Send + 'static, R: Send + Sync + 'static>(
        self: &Arc<Self>,
        request: &Request,
        policy: MergedFormPolicy,
        mode: InitializeForm,
        on_error: impl Fn(ServerError) -> E + Send + Sync + 'static,
    ) -> Effect<Arc<PreparedMergedForm>, E, R> {
        let storage = self.clone();
        let request = request.try_clone();
        effect_try_future! {
            body: move |_| {
                let storage = storage.clone();
                let request = request.as_ref().map_err(|error| *error).and_then(Request::try_clone);
                async move {
                    let request = request.map_err(ServerError::Memory)?;
                    let form = storage.read_shared(&request, ReadMode::Merge(policy, mode)).await?;
                    Ok(match form {
                        ValidationFormRead::Local(form) => Arc::new(form),
                        ValidationFormRead::Shared(form) => form,
                    })
                }
            },
            on_error: on_error,
        }
    }

    /// Reuse a compatible request extension or publish the newly built body-bearing snapshot.
    async fn read_shared(
        self: &Arc<Self>,
        request: &Request,
        mode: ReadMode,
    ) -> Result<ValidationFormRead, ServerError> {
        if let Some(form) = self.retained_form(request, mode)? {
            return Ok(ValidationFormRead::Shared(form));
        }
        let (form, body) = self.read_inner(request, mode).await?;
        let Some(body) = body else {
            return Ok(ValidationFormRead::Local(form));
        };
        let form = Arc::new(form);
        let retained = RetainedForm {
            owner: self.clone(),
            body,
            uri: request.uri().clone(),
            form: form.clone(),
        };
        match request.try_insert_extension(retained) {
            Ok(()) => Ok(ValidationFormRead::Shared(form)),
            Err(unpublished) => {
                drop(unpublished);
                drop(form);
                self.retained_form(request, mode)?
                    .map(ValidationFormRead::Shared)
                    .ok_or(ServerError::FormPolicyConflict)
            }
        }
    }

    /// Return an existing snapshot only when storage identity, URI, and body policy agree.
    fn retained_form(
        self: &Arc<Self>,
        request: &Request,
        mode: ReadMode,
    ) -> Result<Option<Arc<PreparedMergedForm>>, ServerError> {
        let Some(retained) =
            request.with_extensions(|extensions| extensions.get::<RetainedForm>().cloned())
        else {
            return Ok(None);
        };
        if !Arc::ptr_eq(self, &retained.owner)
            || retained.uri != *request.uri()
            || !mode.accepts(retained.body)
        {
            return Err(ServerError::FormPolicyConflict);
        }
        Ok(Some(retained.form))
    }

    /// Claim prepared storage, decode query and eligible body fields, and retain recoverable syntax failures.
    async fn read_inner(
        &self,
        request: &Request,
        mode: ReadMode,
    ) -> Result<(PreparedMergedForm, Option<RetainedBody>), ServerError> {
        let (urlencoded, multipart, policy_segments, validation) = match mode {
            ReadMode::Merge(policy, mode) => (
                policy.urlencoded,
                matches!(mode, InitializeForm::FormValue).then_some(policy),
                Some((policy.query_segments, policy.body_segments)),
                false,
            ),
            ReadMode::Validate(policy) => (policy, None, None, true),
        };
        let mut cell = self.slots.checkout().map_err(ServerError::Memory)?;
        cell.pairs.clear();
        cell.bytes.clear();
        let query = request.uri().query().map_or(&[][..], str::as_bytes);
        let mut diagnostic = cell.append_pairs(
            query,
            self.capacity.query_segments,
            policy_segments.map(|(query_limit, _)| query_limit),
            Source::Query,
        )?;
        let mut diagnostic_is_multipart = false;
        if validation
            && request
                .visit_completed_form_fields(|key, value| cell.append_decoded_pair(key, value))?
        {
            cell.sort_pairs();
            return Ok((
                PreparedMergedForm {
                    cell,
                    diagnostic,
                    diagnostic_is_multipart,
                },
                Some(RetainedBody::Acknowledged(urlencoded)),
            ));
        }
        let content_type = request.headers().get(http::header::CONTENT_TYPE);
        let (reads_body, media_error) = classify_urlencoded_body(request, content_type, validation);
        let mut body_policy = None;
        if reads_body {
            body_policy = Some(RetainedBody::Urlencoded(urlencoded, policy_segments));
            let rollback = cell.checkpoint();
            let result = self
                .read_urlencoded(
                    request,
                    &mut cell,
                    urlencoded,
                    policy_segments.map(|(_, body_limit)| body_limit),
                    rollback.0,
                )
                .await;
            if let Some(error) =
                reconcile_urlencoded_outcome(&mut cell, rollback, result, media_error, validation)?
            {
                diagnostic = Some(error);
            }
        } else if let Some(error) = media_error {
            return Err(ServerError::Invalid(error.into()));
        } else if let Some(policy) = multipart
            && content_type
                .and_then(|value| value.to_str().ok())
                .and_then(|value| value.split(';').next())
                .is_some_and(|value| value.trim().eq_ignore_ascii_case("multipart/form-data"))
        {
            body_policy = Some(RetainedBody::Multipart(policy));
            if let Some(error) = Self::read_multipart(request, &mut cell, policy).await?
                && diagnostic.is_none()
            {
                diagnostic = Some(error);
                diagnostic_is_multipart = true;
            }
        }
        cell.sort_pairs();
        Ok((
            PreparedMergedForm {
                cell,
                diagnostic,
                diagnostic_is_multipart,
            },
            body_policy,
        ))
    }

    /// Read the bounded prepared body, decode its pairs, and enforce body field/repetition limits.
    async fn read_urlencoded(
        &self,
        request: &Request,
        cell: &mut FormStorage,
        policy: ByteFormPolicy,
        policy_limit: Option<NonZeroUsize>,
        first_body_pair: usize,
    ) -> Result<Option<ServerError>, ServerError> {
        let body = request.read_prepared_bytes_limited(policy.body).await?;
        let issue = cell.append_pairs(
            body.as_ref(),
            self.capacity.body_segments,
            policy_limit,
            Source::Body,
        )?;
        cell.check_fields(first_body_pair, policy.fields, policy.values)?;
        Ok(issue)
    }

    /// Stream multipart fields into prepared storage, rolling back recoverable failures to the entry checkpoint.
    async fn read_multipart(
        request: &Request,
        cell: &mut FormStorage,
        policy: MergedFormPolicy,
    ) -> Result<Option<ServerError>, ServerError> {
        let rollback = cell.checkpoint();
        let result = request
            .read_accounted_multipart_into(
                policy.multipart,
                policy.multipart_values.bytes,
                policy.file_memory,
                &mut MultipartFields {
                    storage: cell,
                    fields: policy.multipart_fields,
                    values: policy.multipart_values,
                    open_key: 0..0,
                    field_count: 0,
                },
            )
            .await;
        if let Err(error) = result {
            if matches!(
                error,
                ServerError::Memory(_) | ServerError::BodyClaimed | ServerError::FormPolicyConflict
            ) {
                return Err(error);
            }
            cell.restore(rollback);
            return Ok(Some(error));
        }
        Ok(None)
    }
}

/// Classify whether this request carries a URL-encoded form body and any header media-type diagnostic.
fn classify_urlencoded_body(
    request: &Request,
    content_type: Option<&http::HeaderValue>,
    validation: bool,
) -> (bool, Option<&'static str>) {
    let raw_type = content_type.map_or(&[][..], http::HeaderValue::as_bytes);
    match request.method().as_str() {
        "POST" | "PUT" | "PATCH" if validation => {
            crate::form_media::prepared_form_media_type(raw_type)
        }
        "POST" | "PUT" | "PATCH" => (
            crate::form_media::recognizes_prepared_urlencoded(raw_type),
            None,
        ),
        _ => (false, None),
    }
}

/// Reconcile a URL-encoded body read outcome with header diagnostics and rollback rules.
fn reconcile_urlencoded_outcome(
    cell: &mut FormStorage,
    rollback: (usize, usize),
    result: Result<Option<ServerError>, ServerError>,
    media_error: Option<&'static str>,
    validation: bool,
) -> Result<Option<ServerError>, ServerError> {
    if let Some(error) = media_error
        && !matches!(
            &result,
            Err(ServerError::Memory(_)
                | ServerError::Limit(_)
                | ServerError::BodyClaimed
                | ServerError::FormPolicyConflict)
        )
    {
        return Err(ServerError::Invalid(error.into()));
    }
    match result {
        Ok(diagnostic) => Ok(diagnostic),
        Err(
            error @ (ServerError::Memory(_)
            | ServerError::BodyClaimed
            | ServerError::FormPolicyConflict),
        ) => Err(error),
        Err(error @ ServerError::Limit(_)) if validation => Err(error),
        Err(error) => {
            cell.restore(rollback);
            Ok(Some(error))
        }
    }
}

impl FormStorage {
    /// Append already decoded name/value bytes as a body pair, propagating prepared capacity refusal.
    fn append_decoded_pair(&mut self, key: &[u8], value: &[u8]) -> Result<(), ServerError> {
        let start = self.bytes.len();
        self.bytes
            .extend_from_slice(key)
            .map_err(ServerError::Memory)?;
        let middle = self.bytes.len();
        self.bytes
            .extend_from_slice(value)
            .map_err(ServerError::Memory)?;
        self.pairs
            .push(Pair {
                key: start..middle,
                value: middle..self.bytes.len(),
                source: Source::Body,
                order: self.pairs.len(),
            })
            .map_err(|_| ServerError::Memory(MemoryError::NoSlot))
    }

    /// Capture pair and byte lengths for rolling back a body parse attempt.
    const fn checkpoint(&self) -> (usize, usize) {
        (self.pairs.len(), self.bytes.len())
    }

    /// Discard pair descriptors and bytes written after the supplied checkpoint.
    fn restore(&mut self, (pairs, bytes): (usize, usize)) {
        while self.pairs.len() > pairs {
            let _ = self.pairs.pop();
        }
        self.bytes.truncate(bytes);
    }
    /// Decode bounded ampersand-separated segments, retaining valid pairs alongside a syntax diagnostic.
    /// `source` determines the new pairs' precedence among values with the same key.
    fn append_pairs(
        &mut self,
        encoded: &[u8],
        maximum_segments: NonZeroUsize,
        policy_limit: Option<NonZeroUsize>,
        source: Source,
    ) -> Result<Option<ServerError>, ServerError> {
        let mut diagnostic = None;
        for (index, segment) in encoded.split(|byte| *byte == b'&').enumerate() {
            if index >= maximum_segments.get()
                || policy_limit.is_some_and(|limit| index >= limit.get())
            {
                return Err(ServerError::Limit("form segments".into()));
            }
            if segment.contains(&b';') {
                diagnostic = Some(ServerError::Invalid("form separator".into()));
                continue;
            }
            if segment.is_empty() {
                continue;
            }
            let (key, value) = segment.iter().position(|byte| *byte == b'=').map_or_else(
                || (segment, &[][..]),
                |separator| {
                    let (key, tail) = segment.split_at(separator);
                    (key, tail.strip_prefix(b"=").map_or(&[][..], |value| value))
                },
            );
            let checkpoint = self.bytes.len();
            let parsed = self.append_pair(key, value, source);
            if let Err(error) = parsed {
                self.bytes.truncate(checkpoint);
                if matches!(error, ServerError::Invalid(_)) {
                    if diagnostic.is_none() {
                        diagnostic = Some(error);
                    }
                } else {
                    return Err(error);
                }
            }
        }
        Ok(diagnostic)
    }

    /// Percent-decode a name/value pair into prepared bytes and append its descriptor.
    fn append_pair(&mut self, key: &[u8], value: &[u8], source: Source) -> Result<(), ServerError> {
        let start = self.bytes.len();
        append_decoded_url_encoded_component(key, &mut self.bytes)?;
        let middle = self.bytes.len();
        append_decoded_url_encoded_component(value, &mut self.bytes)?;
        self.pairs
            .push(Pair {
                key: start..middle,
                value: middle..self.bytes.len(),
                source,
                order: self.pairs.len(),
            })
            .map_err(|_| ServerError::Memory(MemoryError::NoSlot))
    }

    /// Sort all descriptors by decoded key, source precedence, and insertion order.
    fn sort_pairs(&mut self) {
        self.sort_from(0);
    }

    /// Sort a suffix of descriptors while retaining the preceding pairs unchanged.
    fn sort_from(&mut self, first: usize) {
        let bytes = self.bytes.as_slice();
        if let Some(pairs) = self.pairs.as_mut_slice().get_mut(first..) {
            pairs.sort_unstable_by(|left, right| {
                bytes
                    .get(left.key.clone())
                    .cmp(&bytes.get(right.key.clone()))
                    .then_with(|| left.source.cmp(&right.source))
                    .then_with(|| left.order.cmp(&right.order))
            });
        }
    }

    /// Sort the selected suffix and enforce unique-field, repetition, and value-byte limits.
    fn check_fields(
        &mut self,
        first: usize,
        field_limit: NonZeroUsize,
        bounds: ByteFieldBounds,
    ) -> Result<(), ServerError> {
        self.sort_from(first);
        let bytes = self.bytes.as_slice();
        let mut fields = 0;
        let mut count = 0;
        let mut previous = None;
        for entry in self.pairs.as_slice().iter().skip(first) {
            let key = bytes
                .get(entry.key.clone())
                .ok_or(ServerError::Memory(MemoryError::InvalidRange))?;
            if previous != Some(key) {
                fields += 1;
                if fields > field_limit.get() {
                    return Err(ServerError::Limit("form fields".into()));
                }
                previous = Some(key);
                count = 0;
            }
            count += 1;
            if count > bounds.count.get() {
                return Err(ServerError::Limit("form field count".into()));
            }
            if entry.value.len() > bounds.bytes.get() {
                return Err(ServerError::Limit("form field bytes".into()));
            }
        }
        Ok(())
    }
}

/// Streaming multipart destination writing into the active prepared form lease.
struct MultipartFields<'a> {
    /// Prepared destination receiving decoded names and streamed field bytes.
    storage: &'a mut FormStorage,
    /// Maximum distinct multipart field names accepted.
    fields: NonZeroUsize,
    /// Per-name repetition and per-value byte bounds.
    values: ByteFieldBounds,
    /// Range of the multipart field name currently being streamed.
    open_key: Range<usize>,
    /// Distinct multipart field names completed so far.
    field_count: usize,
}

impl MultipartFieldDestination for MultipartFields<'_> {
    /// Append the next multipart name and remember its range before streaming its value.
    fn begin_field(&mut self, name: &[u8]) -> Result<(), ServerError> {
        let start = self.storage.bytes.len();
        self.storage
            .bytes
            .extend_from_slice(name)
            .map_err(ServerError::Memory)?;
        self.open_key = start..self.storage.bytes.len();
        Ok(())
    }

    /// Append streamed multipart value bytes, propagating prepared destination refusal.
    fn append_field(&mut self, bytes: &[u8]) -> Result<(), ServerError> {
        self.storage
            .bytes
            .extend_from_slice(bytes)
            .map_err(ServerError::Memory)
    }

    /// Check multipart name/repetition bounds and publish the completed field descriptor.
    fn finish_field(&mut self) -> Result<(), ServerError> {
        let bytes = self.storage.bytes.as_slice();
        let key = bytes.get(self.open_key.clone());
        let repetitions = self
            .storage
            .pairs
            .as_slice()
            .iter()
            .filter(|pair| pair.source == Source::Multipart && bytes.get(pair.key.clone()) == key)
            .count();
        if repetitions >= self.values.count.get() {
            return Err(ServerError::Limit("form field count".into()));
        }
        if repetitions == 0 {
            self.field_count += 1;
            if self.field_count > self.fields.get() {
                return Err(ServerError::Limit("form fields".into()));
            }
        }
        let order = self.storage.pairs.len();
        self.storage
            .pairs
            .push(Pair {
                key: self.open_key.clone(),
                value: self.open_key.end..bytes.len(),
                source: Source::Multipart,
                order,
            })
            .map_err(|_| ServerError::Memory(MemoryError::NoSlot))
    }
}

impl PreparedMergedForm {
    /// Remove and return the retained recoverable parsing diagnostic.
    pub(crate) const fn take_diagnostic(&mut self) -> Option<ServerError> {
        self.diagnostic.take()
    }

    /// Valid decoded fields in sorted-key order, preserving repetitions and precedence.
    pub fn pairs(&self) -> impl Iterator<Item = (&[u8], &[u8])> {
        self.borrow_pairs(true)
    }

    /// Borrow decoded pairs while excluding multipart-origin fields.
    pub(crate) fn validation_pairs(&self) -> impl Iterator<Item = (&[u8], &[u8])> {
        self.borrow_pairs(false)
    }

    /// Borrow byte ranges from retained storage, optionally including multipart fields.
    fn borrow_pairs(&self, multipart: bool) -> impl Iterator<Item = (&[u8], &[u8])> {
        let bytes = self.cell.bytes.as_slice();
        self.cell.pairs.as_slice().iter().filter_map(move |pair| {
            if multipart || pair.source != Source::Multipart {
                Some((bytes.get(pair.key.clone())?, bytes.get(pair.value.clone())?))
            } else {
                None
            }
        })
    }

    /// Decoded values for the named field, in form precedence order.
    pub fn values<'a>(&'a self, name: &'a [u8]) -> impl Iterator<Item = &'a [u8]> + 'a {
        self.pairs()
            .filter_map(move |(key, value)| (key == name).then_some(value))
    }

    /// Borrow only query-origin values matching the supplied byte field name.
    pub(crate) fn query_values<'a>(
        &'a self,
        name: &'a [u8],
    ) -> impl Iterator<Item = &'a [u8]> + 'a {
        let bytes = self.cell.bytes.as_slice();
        self.cell.pairs.as_slice().iter().filter_map(move |pair| {
            if pair.source == Source::Query && bytes.get(pair.key.clone()) == Some(name) {
                bytes.get(pair.value.clone())
            } else {
                None
            }
        })
    }

    /// Syntax diagnostic retained alongside valid partial fields.
    #[must_use]
    pub const fn diagnostic(&self) -> Option<&ServerError> {
        self.diagnostic.as_ref()
    }

    /// Expose a retained diagnostic to validation unless it originated in multipart parsing.
    pub(crate) const fn validation_diagnostic(&self) -> Option<&ServerError> {
        if self.diagnostic_is_multipart {
            None
        } else {
            self.diagnostic()
        }
    }
}
