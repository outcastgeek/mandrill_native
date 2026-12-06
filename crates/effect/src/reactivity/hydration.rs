//! Versioned encoded export and import of registry state.

use super::{AtomId, AtomRef, AtomRefError, AtomRegistry};
use crate::persistence::RecordVersion;
use crate::{
    Effect, JsonValue, ParseLimits, PubSubError, PublishReport, PureCodec, SchemaIssue,
    SchemaIssueKind, SchemaResource,
};
use crate::{
    effect, effect_all, effect_map, effect_map_error, effect_resource, effect_sync,
    effect_try_sync, effect_uninterruptible,
};
use std::collections::{BTreeMap, BTreeSet};
use std::num::{NonZeroU64, NonZeroUsize};
use std::sync::{Arc, Mutex};

/// Bounded wire and snapshot ownership for the existing hydration protocol.
mod prepared;
pub use prepared::{
    PreparedHydrationBytes, PreparedHydrationCodec, PreparedHydrationError,
    PreparedHydrationImportPage, PreparedHydrationInputPage, PreparedHydrationPage,
    PreparedHydrationRecord, PreparedHydrationRecordResult, PreparedHydrationSchema,
    PreparedHydrationSet, PreparedHydrationSetCapacity,
};

/// Type alias for hydration export in reactivity hydration.
///
/// # Type parameters
/// - `R`: Environment type.
type HydrationExport<R> = dyn Fn() -> Effect<Arc<[u8]>, HydrationError, R> + Send + Sync;
/// Type alias for hydration import in reactivity hydration.
///
/// # Type parameters
/// - `R`: Environment type.
type HydrationImport<R> = dyn Fn(Arc<[u8]>, HydrationConflictPolicy) -> Effect<HydrationImportOutcome, HydrationError, R>
    + Send
    + Sync;

// These names form the versioned export format. No runtime object, callback,
// subscription, task or service can appear in a serialized record.
mod wire {
    /// Hydration property carrying the stable atom identity.
    pub const ATOM: &str = "atom";
    /// Hydration property carrying the hydration format version.
    pub const VERSION: &str = "version";
    /// Hydration property carrying the atom revision.
    pub const REVISION: &str = "revision";
    /// Hydration property carrying the encoded atom value.
    pub const VALUE: &str = "value";
    /// Complete property set of the atom hydration wire record.
    pub const FIELDS: &[&str] = &[ATOM, VERSION, REVISION, VALUE];
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// The decision when imported state conflicts with a newer local revision.
pub enum HydrationConflictPolicy {
    /// Apply only if the incoming revision is strictly newer.
    OnlyIfNewer,
    /// Apply an older/equal record but advance the local revision so a stale
    /// completion cannot later appear newer than the imported state.
    ForceMonotonic,
}

#[derive(Debug)]
/// A codec, source, or revision failure while exporting or importing reactive state.
pub enum HydrationError {
    /// The underlying source failed before the operation could settle. Retains the `AtomRefError` detail.
    Source(AtomRefError),
    /// The value failed schema validation. Retains the `SchemaIssue` detail.
    Schema(SchemaIssue),
    /// The record failed validation.
    InvalidRecord,
    /// The supplied atom does not match the required or recorded value.
    WrongAtom,
    /// The recorded version differs from the declared version.
    VersionMismatch,
    /// The supplied revision is older than current state.
    Stale {
        /// Current recorded value or position. Type: `NonZeroU64`.
        current: NonZeroU64,
        /// Revision supplied by the imported record. Type: `NonZeroU64`.
        incoming: NonZeroU64,
    },
    /// No further revision can be allocated without exceeding its range.
    RevisionExhausted,
    /// An owned input was already consumed.
    InputConsumed,
    /// The atom belongs to a different registry.
    ForeignRegistry,
    /// The atom already exists or occurred twice.
    DuplicateAtom,
    /// The record already exists or occurred twice.
    DuplicateRecord,
    /// The atom is not recognized.
    UnknownAtom,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// The state and publication decision after importing a hydration record.
pub struct HydrationImportOutcome {
    /// The recorded storage revision. Type: `NonZeroU64`.
    pub revision: NonZeroU64,
    /// Whether conflict policy forced replacement of newer local state. Type: `bool`.
    pub forced: bool,
    /// Accounting for invalidations published after import. Type: `PublishReport`.
    pub publication: PublishReport,
}

/// A typed export description; the codec is application-supplied and pure.
/// This record's compatibility version is separate from the atom key and the
/// codec's schema metadata.
///
/// # Type parameters
/// - `A`: Application value type.
pub struct HydrationSchema<A> {
    atom: AtomId,
    version: RecordVersion,
    codec: PureCodec<A, JsonValue>,
    limits: ParseLimits,
}

impl<A> Clone for HydrationSchema<A> {
    ///
    /// # Returns
    /// Type: `Self`.
    fn clone(&self) -> Self {
        Self {
            atom: self.atom.clone(),
            version: self.version.clone(),
            codec: self.codec.clone(),
            limits: self.limits,
        }
    }
}

impl<A: Send + 'static> HydrationSchema<A> {
    #[must_use]
    /// Construct a `HydrationSchema` from its required inputs and explicit policies.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `atom` (`AtomId`): The atom supplied to this operation.
    /// - `version` (`RecordVersion`): Registered schema, event, or workflow compatibility version.
    /// - `codec` (`PureCodec<A, JsonValue>`): The codec used to convert and validate values.
    /// - `limits` (`ParseLimits`): Explicit resource bounds enforced while processing this input.
    ///
    /// # Returns
    /// Type: `Self`.
    pub const fn new(
        atom: AtomId,
        version: RecordVersion,
        codec: PureCodec<A, JsonValue>,
        limits: ParseLimits,
    ) -> Self {
        Self {
            atom,
            version,
            codec,
            limits,
        }
    }

    #[must_use]
    /// Select the registered atom identified by this value.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    ///
    /// # Returns
    /// Type: `&AtomId`.
    pub const fn atom(&self) -> &AtomId {
        &self.atom
    }

    /// Encode the typed value using this definition’s declared representation.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `value` (`&A`): Value read, transformed, encoded, or stored by this operation.
    /// - `revision` (`NonZeroU64`): The revision supplied to this operation.
    ///
    /// # Returns
    /// Type: `Result<Arc<[u8]>, HydrationError>`.
    ///
    /// # Errors
    ///
    /// Returns codec encoding, wire serialization or selected schema/size-limit
    /// errors. No hydration record is returned on failure.
    pub fn encode(&self, value: &A, revision: NonZeroU64) -> Result<Arc<[u8]>, HydrationError> {
        let encoded = self
            .codec
            .encode_ref(value)
            .map_err(HydrationError::Schema)?;
        let atom = JsonValue::Array(
            self.atom
                .as_bytes()
                .iter()
                .copied()
                .map(|byte| JsonValue::Number(u64::from(byte).into()))
                .collect(),
        );
        let record = JsonValue::Object(serde_json::Map::from_iter([
            (wire::ATOM.to_owned(), atom),
            (
                wire::VERSION.to_owned(),
                JsonValue::String(self.version.as_str().to_owned()),
            ),
            (
                wire::REVISION.to_owned(),
                JsonValue::Number(revision.get().into()),
            ),
            (wire::VALUE.to_owned(), encoded),
        ]));
        let bytes = crate::schema::internal::parser::encode_json_bytes(&record, &self.limits)
            .map_err(HydrationError::Schema)?;
        Ok(Arc::from(bytes))
    }

    /// Validate the encoded input and reconstruct its typed value.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `bytes` (`&[u8]`): Encoded bytes to validate, decode, write, or transfer.
    ///
    /// # Returns
    /// Type: `Result<(A, NonZeroU64), HydrationError>`.
    ///
    /// # Errors
    ///
    /// Returns malformed/oversized wire data, wrong atom/version/revision or
    /// the codec's schema decoding error.
    pub fn decode(&self, bytes: &[u8]) -> Result<(A, NonZeroU64), HydrationError> {
        if bytes.len() > self.limits.bytes.get() {
            return Err(HydrationError::Schema(SchemaIssue::new(
                SchemaIssueKind::LimitExceeded {
                    resource: SchemaResource::Bytes,
                },
            )));
        }
        let record = crate::schema::internal::parser::parse_json_bytes(
            bytes,
            crate::schema::internal::parser::strict_wire_policy(self.limits),
        )
        .map_err(HydrationError::Schema)?;
        let JsonValue::Object(mut fields) = record else {
            return Err(HydrationError::InvalidRecord);
        };
        if fields.len() != wire::FIELDS.len()
            || fields
                .keys()
                .any(|field| !wire::FIELDS.contains(&field.as_str()))
        {
            return Err(HydrationError::InvalidRecord);
        }
        let atom = fields
            .remove(wire::ATOM)
            .ok_or(HydrationError::InvalidRecord)?;
        let JsonValue::Array(atom_bytes) = atom else {
            return Err(HydrationError::InvalidRecord);
        };
        if atom_bytes.len() != self.atom.as_bytes().len()
            || atom_bytes
                .iter()
                .zip(self.atom.as_bytes())
                .any(|(item, expected)| item.as_u64() != Some(u64::from(*expected)))
        {
            return Err(HydrationError::WrongAtom);
        }
        let version = fields
            .remove(wire::VERSION)
            .and_then(|value| value.as_str().map(str::to_owned))
            .ok_or(HydrationError::InvalidRecord)?;
        if version != self.version.as_str() {
            return Err(HydrationError::VersionMismatch);
        }
        let revision = fields
            .remove(wire::REVISION)
            .and_then(|value| value.as_u64())
            .and_then(NonZeroU64::new)
            .ok_or(HydrationError::InvalidRecord)?;
        let encoded = fields
            .remove(wire::VALUE)
            .ok_or(HydrationError::InvalidRecord)?;
        let value = self
            .codec
            .decode_ref(&encoded)
            .map_err(HydrationError::Schema)?;
        Ok((value, revision))
    }
}

/// The result of processing one atom record in a hydration batch.
pub struct HydrationRecordResult {
    /// Stable identity of the atom involved in this record. Type: `AtomId`.
    pub atom: AtomId,
    /// The recorded outcome of this operation. Type: `Result<HydrationImportOutcome, HydrationError>`.
    pub outcome: Result<HydrationImportOutcome, HydrationError>,
}

/// Typed binding used by reactivity hydration.
///
/// # Type parameters
/// - `R`: Environment type. Bound or type: `Send + Sync + 'static`.
struct Binding<R: Send + Sync + 'static> {
    atom: AtomId,
    export: Arc<HydrationExport<R>>,
    import: Arc<HydrationImport<R>>,
}

impl<R: Send + Sync + 'static> Clone for Binding<R> {
    ///
    /// # Returns
    /// Type: `Self`.
    fn clone(&self) -> Self {
        Self {
            atom: self.atom.clone(),
            export: Arc::clone(&self.export),
            import: Arc::clone(&self.import),
        }
    }
}

/// Heterogeneous registration erases only the already-typed Effect factories.
/// Values are never downcast; each binding retains its own `PureCodec<A>`.
///
/// # Type parameters
/// - `R`: Environment type. Bound or type: `Send + Sync + 'static`.
pub struct HydrationSet<R: Send + Sync + 'static> {
    registry: AtomRegistry,
    routing_limits: ParseLimits,
    bindings: BTreeMap<Arc<[u8]>, Binding<R>>,
}

impl<R: Send + Sync + 'static> HydrationSet<R> {
    #[must_use]
    /// Construct a `HydrationSet` from its required inputs and explicit policies.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `registry` (`AtomRegistry`): Registry that owns definitions and rejects identity conflicts.
    /// - `routing_limits` (`ParseLimits`): The routing limits supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub const fn new(registry: AtomRegistry, routing_limits: ParseLimits) -> Self {
        Self {
            registry,
            routing_limits,
            bindings: BTreeMap::new(),
        }
    }

    /// Register the supplied definition, rejecting an identity or compatibility conflict.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `A`: Application value type. Bounds: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `source` (`AtomRef<A>`): Underlying provider or input from which values are read.
    /// - `schema` (`HydrationSchema<A>`): Codec and validation rules for the application value.
    ///
    /// # Returns
    /// Type: `Result<(), HydrationError>`.
    ///
    /// # Errors
    ///
    /// Returns a foreign-registry, wrong-atom or duplicate binding error before
    /// registering the source.
    pub fn register<A: Send + Sync + 'static>(
        &mut self,
        source: AtomRef<A>,
        schema: HydrationSchema<A>,
    ) -> Result<(), HydrationError> {
        if !self.registry.same_instance(&source.registry) {
            return Err(HydrationError::ForeignRegistry);
        }
        if source.id != schema.atom {
            return Err(HydrationError::WrongAtom);
        }
        let key: Arc<[u8]> = Arc::from(source.id.as_bytes());
        if self.bindings.contains_key(&key) {
            return Err(HydrationError::DuplicateAtom);
        }
        let export_source = source.try_clone().map_err(|error| {
            HydrationError::Source(AtomRefError::Publication(PubSubError::Memory(error)))
        })?;
        let import_source = source;
        let export_schema = schema.clone();
        let import_schema = schema;
        self.bindings.insert(
            key,
            Binding {
                atom: export_source.id.clone(),
                export: Arc::new(move || export_source.export(export_schema.clone())),
                import: Arc::new(move |bytes, policy| {
                    import_source.import(import_schema.clone(), bytes, policy)
                }),
            },
        );
        Ok(())
    }

    /// Encode a consistent set of registered atom values for hydration.
    ///
    /// # Type parameters
    /// - `R`: Environment type.
    ///
    /// # Returns
    /// Type: `Effect<Vec<Arc<[u8]>>, HydrationError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn export_all(&self) -> Effect<Vec<Arc<[u8]>>, HydrationError, R> {
        let programs = self
            .bindings
            .values()
            .map(|binding| (binding.export)())
            .collect();
        effect_all! { items: programs, }
    }

    /// Validate routing identities and duplicates for the entire batch before
    /// issuing any mutation. After that boundary each record has its own
    /// outcome; there is no invented multi-atom transaction guarantee.
    ///
    /// # Type parameters
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `records` (`Vec<Arc<[u8]>>`): The records supplied to this operation.
    /// - `policy` (`HydrationConflictPolicy`): The caller-supplied behavior policy.
    ///
    /// # Returns
    /// Type: `Effect<Vec<HydrationRecordResult>, HydrationError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn import_all(
        &self,
        records: Vec<Arc<[u8]>>,
        policy: HydrationConflictPolicy,
    ) -> Effect<Vec<HydrationRecordResult>, HydrationError, R> {
        let records = Mutex::new(Some(records));
        let bindings = self.bindings.clone();
        let limits = self.routing_limits;
        {
            let __dsl_program = effect_try_sync! {
            body: move || {
                let records = records
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take()
                    .ok_or(HydrationError::InputConsumed)?;
                let mut seen = BTreeSet::new();
                let mut selected = Vec::with_capacity(records.len());
                for record in records {
                    let key = routing_key(&record, limits)?;
                    if !seen.insert(Arc::clone(&key)) {
                        return Err(HydrationError::DuplicateRecord);
                    }
                    let binding = bindings.get(&key).ok_or(HydrationError::UnknownAtom)?;
                    selected.push((binding.clone(), record));
                }
                Ok(selected)
            }, on_error: std::convert::identity, };
            effect! {
                    let selected = __dsl_program.clone()?; {
                let programs = selected
                    .into_iter()
                    .map(|(binding, record)| {
                        let atom = binding.atom.clone();
                        effect_map! {
                            program: crate::effect! { either; program: (binding.import)(record, policy), }, map: move |outcome| HydrationRecordResult {
                                atom: atom.clone(),
                                outcome,
                            }, }
                    })
                    .collect();
                effect_all! { items: programs, }
            }? }
        }
    }
}

///
/// # Parameters
/// - `record` (`&[u8]`): The record supplied to this operation.
/// - `limits` (`ParseLimits`): Explicit resource bounds enforced while processing this input.
///
/// # Returns
/// Type: `Result<Arc<[u8]>, HydrationError>`.
fn routing_key(record: &[u8], limits: ParseLimits) -> Result<Arc<[u8]>, HydrationError> {
    if record.len() > limits.bytes.get() {
        return Err(HydrationError::Schema(SchemaIssue::new(
            SchemaIssueKind::LimitExceeded {
                resource: SchemaResource::Bytes,
            },
        )));
    }
    let value = crate::schema::internal::parser::parse_json_bytes(
        record,
        crate::schema::internal::parser::strict_wire_policy(limits),
    )
    .map_err(HydrationError::Schema)?;
    let fields = value.as_object().ok_or(HydrationError::InvalidRecord)?;
    let items = fields
        .get(wire::ATOM)
        .and_then(JsonValue::as_array)
        .ok_or(HydrationError::InvalidRecord)?;
    let bytes = items
        .iter()
        .map(|item| {
            item.as_u64()
                .and_then(|value| u8::try_from(value).ok())
                .ok_or(HydrationError::InvalidRecord)
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(Arc::from(bytes))
}

impl<A: Send + Sync + 'static> AtomRef<A> {
    fn hydrate_permit<R: Send + Sync + 'static>(
        &self,
    ) -> Effect<crate::SemaphorePermit, crate::SemaphoreError, R> {
        self.mutation.acquire(NonZeroUsize::MIN)
    }

    /// The mutation gate keeps the value and revision from different commits
    /// from being combined into one exported record.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `schema` (`HydrationSchema<A>`): Codec and validation rules for the application value.
    ///
    /// # Returns
    /// Type: `Effect<Arc<[u8]>, HydrationError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn export<R: Send + Sync + 'static>(
        &self,
        schema: HydrationSchema<A>,
    ) -> Effect<Arc<[u8]>, HydrationError, R> {
        if schema.atom != self.id {
            return crate::effect_from_result! { once; result: Err(HydrationError::WrongAtom), };
        }
        let source = match (self).try_clone() {
            Ok(owner) => owner,
            Err(error) => {
                return crate::effect_fail! { error: HydrationError::Source(
                    AtomRefError::Publication(PubSubError::Memory(error))
                ), };
            }
        };
        {
            let __dsl_program = effect_map_error! {
            program: self.hydrate_permit(), map: |error| HydrationError::Source(AtomRefError::Admission(error)), };
            effect! {
                let __dsl_program = __dsl_program.clone();
                let schema = schema.clone();
                let source = source.try_clone().map_err(|error| HydrationError::Source(AtomRefError::Publication(PubSubError::Memory(error))));
                let source = crate::effect_from_result! { once; result: source, }?;
                let permit = __dsl_program?; {
                let snapshot = {
                    let __dsl_program = effect_map_error! {
                    program: source
                    .value
                    .read(), map: |error| HydrationError::Source(AtomRefError::Publication(error)), }; effect! {
                        let __dsl_program = __dsl_program.clone();
                        let schema = schema.clone();
                        let source = source.try_clone().map_err(|error| HydrationError::Source(AtomRefError::Publication(PubSubError::Memory(error))));
                        let source = crate::effect_from_result! { once; result: source, }?;
                        let value = __dsl_program?; {
                        let revision = *source
                            .revision
                            .lock();
                        crate::effect_from_result! { once; result: schema.encode(&value, revision), }
                    }? } };
                { let __dsl_cleanup = effect_sync! { once; body: move || drop(permit), }; effect_resource! { acquire: effect_sync! { body: || (), }, release: move |(), _| __dsl_cleanup.clone(), body: move |_| snapshot.clone(), } }
            }? }
        }
    }

    /// Decode and apply hydration records under the selected conflict policy.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    ///
    /// # Parameters
    /// - `schema` (`HydrationSchema<A>`): Codec and validation rules for the application value.
    /// - `bytes` (`Arc<[u8]>`): Encoded bytes to validate, decode, write, or transfer.
    /// - `policy` (`HydrationConflictPolicy`): The caller-supplied behavior policy.
    ///
    /// # Returns
    /// Type: `Effect<HydrationImportOutcome, HydrationError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn import<R: Send + Sync + 'static>(
        &self,
        schema: HydrationSchema<A>,
        bytes: Arc<[u8]>,
        policy: HydrationConflictPolicy,
    ) -> Effect<HydrationImportOutcome, HydrationError, R> {
        if schema.atom != self.id {
            return crate::effect_from_result! { once; result: Err(HydrationError::WrongAtom), };
        }
        let bytes = Mutex::new(Some(bytes));
        let decoded = effect_try_sync! {
        body: move || {
            let bytes = bytes
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take()
                .ok_or(HydrationError::InputConsumed)?;
            schema.decode(&bytes)
        }, on_error: std::convert::identity, };
        self.apply_decoded_hydration(decoded, policy)
    }

    fn apply_decoded_hydration<E, R>(
        &self,
        __dsl_program: Effect<(A, NonZeroU64), E, R>,
        policy: HydrationConflictPolicy,
    ) -> Effect<HydrationImportOutcome, E, R>
    where
        E: From<HydrationError> + Send + 'static,
        R: Send + Sync + 'static,
    {
        let source = match (self).try_clone() {
            Ok(owner) => owner,
            Err(error) => {
                return crate::effect_fail! { error: E::from(HydrationError::Source(
                    AtomRefError::Publication(PubSubError::Memory(error))
                )), };
            }
        };
        {
            effect! {
                           let __dsl_program = __dsl_program.clone();
                           let source = source.try_clone().map_err(|error| E::from(HydrationError::Source(AtomRefError::Publication(PubSubError::Memory(error)))));
                           let source = crate::effect_from_result! { once; result: source, }?;
                           let (value, incoming) = __dsl_program?; {
                       let value = Mutex::new(Some(value));
                       effect! {
            bind;
            program: effect_map_error! {
                program: source.hydrate_permit(), map: |error| E::from(HydrationError::Source(AtomRefError::Admission(error))), },
            body: move |permit| {
                               let value = value
                                   .lock()
                                   .unwrap_or_else(std::sync::PoisonError::into_inner)
                                   .take();
                               let Some(value) = value else {
                                   return crate::effect_from_result! { once; result: Err(E::from(HydrationError::InputConsumed)), };
                               };
                               let current = *source
                                   .revision
                                   .lock();
                               let (revision, forced) = match policy {
                                   HydrationConflictPolicy::OnlyIfNewer if incoming <= current => {
                                       return crate::effect_from_result! { once; result: Err(E::from(HydrationError::Stale {
                                           current,
                                           incoming,
                                       })), };
                                   }
                                   HydrationConflictPolicy::OnlyIfNewer => (incoming, false),
                                   HydrationConflictPolicy::ForceMonotonic if incoming > current => {
                                       (incoming, true)
                                   }
                                   HydrationConflictPolicy::ForceMonotonic => {
                                       let Some(revision) =
                                           current.get().checked_add(1).and_then(NonZeroU64::new)
                                       else {
                                           return crate::effect_from_result! { once; result: Err(
                                               E::from(HydrationError::RevisionExhausted),
                                           ), };
                                       };
                                       (revision, true)
                                   }
                               };
                               let revision_state = match source.revision.try_clone() {
                                   Ok(revision) => revision,
                                   Err(error) => return crate::effect_fail! { error: E::from(HydrationError::Source(AtomRefError::Publication(PubSubError::Memory(error)))), },
                               };
                               let registry = match (source.registry).try_clone() { Ok(owner) => owner, Err(error) => return crate::effect_fail! { error: E::from(HydrationError::Source(AtomRefError::Publication(PubSubError::Memory(error)))), }, };
                               let id = source.id.clone();
                               let imported = {
                                   let __dsl_program = effect_map_error! {
                                   program: source
                                   .value
                                   .set_with_commit(value, move |_| {
                                       *revision_state
                                           .lock() = revision;
                                   }), map: |error: PubSubError| {
                                       E::from(HydrationError::Source(AtomRefError::Publication(error)))
                                   }, }; effect! {
                                       let __dsl_program = __dsl_program.clone();
                                       let id = id.clone();
                                       let registry = registry.try_clone().map_err(|error| E::from(HydrationError::Source(AtomRefError::Publication(PubSubError::Memory(error)))));
                                       let registry = crate::effect_from_result! { once; result: registry, }?;
                                       let publication = __dsl_program?; {
                                       effect_map! {
                                           program: effect_map_error! {
                                           program: registry
                                           .changed(id.clone()), map: |error| {
                                               E::from(HydrationError::Source(
                                                   AtomRefError::CommittedWithoutInvalidation(error),
                                               ))
                                           }, }, map: move |()| HydrationImportOutcome {
                                               revision,
                                               forced,
                                               publication,
                                           }, }
                                   }? } };
                               { let __dsl_program = effect_uninterruptible! { program: imported, }; let __dsl_cleanup = effect_sync! { once; body: move || drop(permit), }; effect_resource! { acquire: effect_sync! { body: || (), }, release: move |(), _| __dsl_cleanup.clone(), body: move |_| __dsl_program.clone(), } }
                           },
            }
                   }? }
        }
    }
}
