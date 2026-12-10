//! Owned state for managed effectful object directions.
use super::internal::parser::PreparedObjectAssembly;
use super::prepared_alternatives::Budget;
use super::{
    JsonWriter, ParseContext, ParsePolicy, PreparedIssueMemory, PreparedJsonArray,
    PreparedJsonArrayBuilder, PreparedJsonString, PreparedJsonValidationPool, PreparedObjectEntry,
    PreparedObjectValue, SchemaIssue, SharedPreparedJsonValue,
};
use crate::memory::{
    Bytes, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotLease, SlotPool,
};
use std::sync::{Arc, Mutex};

/// Physical simultaneous effectful-map operations.
#[derive(Clone, Copy, Debug)]
pub struct PreparedMapOperationCapacity {
    /// Number of independently admitted run states.
    pub operations: usize,
}
impl PreparedMapOperationCapacity {
    /// Exact region slot and state-record storage; owned child pools are separate.
    ///
    /// # Errors
    /// Returns a memory error if the operation-slot storage layout cannot be represented.
    pub fn demand<A: Send + 'static>(self) -> Result<Bytes, MemoryError> {
        SlotPool::<Mutex<Option<RunState<A>>>>::storage_bytes(self.operations)
    }
}
/// Owned composite invocation state retained across suspended child codec callbacks.
struct RunState<A: Send + 'static> {
    /// Retained object fields or typed field definitions in the selected representation order.
    fields: Option<PreparedJsonArray<PreparedObjectEntry<SharedPreparedJsonValue>>>,
    /// Encoded field/property name used for selection, omission, and diagnostic paths.
    name: Option<PreparedJsonString>,
    /// Ordered child values or immutable path segments retained by this owner.
    values: Option<PreparedJsonArray<PreparedObjectEntry<A>>>,
    /// Admitted representation output owner retaining physical placement capacity through encoding.
    assembly: Option<PreparedObjectAssembly>,
    /// Selected direct/counting writer or genuine witness retained through this operation.
    writer: Option<JsonWriter>,
    /// Admitted issue builder or classification authority retained for this composite operation.
    errors: Option<PreparedJsonArrayBuilder<SchemaIssue>>,
    /// Invocation context retained across suspended child codec work.
    context: Option<ParseContext>,
    /// Caller-selected logical limits, field behavior, and error-accumulation policy.
    policy: ParsePolicy,
    /// Shared/local issue accounting reused by every child in this composite operation.
    budget: Budget,
    /// Issue-budget usage recorded before this composite operation begins.
    initial: usize,
    /// Issue-budget usage recorded before the current child callback.
    before: usize,
    /// Zero-based child position or retained node identity within the current traversal.
    index: usize,
    /// Number of children or bytes already charged to this container operation.
    count: usize,
    /// Terminal issue that prevents further child dispatch after resource or fail-fast termination.
    stop: Option<SchemaIssue>,
    /// Selected diagnostic backing or pre-admitted issue collection retained for this invocation.
    issues: Arc<PreparedIssueMemory>,
    /// Selected prepared representation and issue-counting scratch, admitted independently of output backing.
    validation: Arc<PreparedJsonValidationPool>,
}
/// Region-backed operation controls for owned managed map directions.
pub struct PreparedMapOperationPool<A: Send + 'static> {
    /// Provisioned operation records checked out before child callbacks begin.
    slots: SlotPool<'static, Mutex<Option<RunState<A>>>>,
}
impl<A: Send + 'static> PreparedMapOperationPool<A> {
    /// Prepare all operation records before descriptions are run.
    ///
    /// # Errors
    /// Returns a memory error if the selected region cannot prepare every map operation slot.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedMapOperationCapacity,
    ) -> Result<Self, MemoryError> {
        let _ = capacity.demand::<A>()?;
        Ok(Self {
            slots: memory.slots(region, capacity.operations, |_| Ok(Mutex::new(None)))?,
        })
    }
    /// Checks out physical operation or builder ownership before invoking child codecs or constructors.
    fn reserve(&self) -> Result<SlotLease<'static, Mutex<Option<RunState<A>>>>, MemoryError> {
        self.slots.checkout()
    }
    /// Installs initialized state/output into its already-admitted backing and transfers retained ownership to the returned handle.
    fn publish(
        slot: SlotLease<'static, Mutex<Option<RunState<A>>>>,
        value: RunState<A>,
    ) -> RunHandle<A> {
        let old = {
            let mut guard = slot
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            guard.replace(value)
        };
        drop(old);
        RunHandle {
            slot: Some(slot.share()),
        }
    }
}
/// Counted run-state generation whose last owner retires partial values and physical operation storage.
struct RunHandle<A: Send + 'static> {
    /// Retained operation-state generation that cannot be reused while a continuation owns it.
    slot: Option<SharedSlot<'static, Mutex<Option<RunState<A>>>>>,
}
impl<A: Send + 'static> RunHandle<A> {
    /// Fallibly retains the same operation-state generation without duplicating child payloads.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        let slot = self.slot.as_ref().ok_or(MemoryError::Closed)?.try_clone()?;
        Ok(Self { slot: Some(slot) })
    }
    /// Borrows or temporarily takes guarded operation state for synchronous work, retaining the same backing owner.
    fn with<T>(
        &self,
        f: impl FnOnce(&mut RunState<A>) -> Result<T, SchemaIssue>,
    ) -> Result<T, SchemaIssue> {
        let slot = self.slot.as_ref().ok_or_else(invalid)?;
        let mut state = {
            let mut guard = slot
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            guard.take().ok_or_else(invalid)?
        };
        let result = f(&mut state);
        {
            let mut guard = slot
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            *guard = Some(state);
        }
        result
    }
}
impl<A: Send + 'static> RunHandle<A> {
    /// Prepends the current child field/index/alternative location using selected issue backing, preserving physical cause.
    fn prefix(&self, issue: SchemaIssue) -> SchemaIssue {
        let mut original = Some(issue);
        let decorated = self.with(|state| {
            let selected = state
                .context
                .as_ref()
                .and_then(ParseContext::issue_memory)
                .or(Some(&state.issues));
            let name = state.name.as_ref().ok_or_else(invalid)?.as_str();
            let text =
                super::schema_issue::format_diagnostic_text(selected, format_args!("{name}"))?;
            let issue = original.take().ok_or_else(invalid)?;
            Ok(super::parse_context::selected_issue_at(
                selected,
                issue,
                super::IssueSegment::PreparedField(text),
            ))
        });
        match decorated {
            Ok(issue) => issue,
            Err(decoration) => match original {
                Some(issue)
                    if super::prepared_json_validation::physical_cause(&issue).is_some() =>
                {
                    issue
                }
                Some(_) | None => decoration,
            },
        }
    }
}
impl<A: Send + 'static> Drop for RunHandle<A> {
    fn drop(&mut self) {
        if let Some(slot) = self.slot.take()
            && let Some(slot) = slot.into_last()
        {
            let value = slot
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            drop(value);
            drop(slot);
        }
    }
}
/// Composite run-state seeds retaining admitted issue builders, context, and accounting.
type Seeds<A> = (RunHandle<A>, RunHandle<A>, RunHandle<A>);
/// Pre-retains the distinct state handles needed by execution, completion, and abandonment before child dispatch.
fn seeds<A: Send + 'static>(owner: RunHandle<A>) -> Result<Seeds<A>, SchemaIssue> {
    let guard = owner
        .try_clone()
        .map_err(super::prepared_alternatives::memory)?;
    let body = owner
        .try_clone()
        .map_err(super::prepared_alternatives::memory)?;
    Ok((owner, guard, body))
}
/// Constructs the existing invalid-definition issue for an inconsistent schema or consumed internal state.
const fn invalid() -> SchemaIssue {
    SchemaIssue::new(super::SchemaIssueKind::InvalidDefinition)
}
/// Removes and returns the last element in O(1) without shifting remaining entries.
fn pop_last<T: Send + 'static>(values: &mut PreparedJsonArray<T>) -> Option<T> {
    let last = values.as_slice().len().checked_sub(1)?;
    values.remove_at(last)
}
/// Removes the next entry for in-place validation in O(1).
fn take_validate_item<T: Send + 'static>(
    values: &mut PreparedJsonArray<T>,
    index: usize,
    failed: bool,
) -> Option<T> {
    let slice = values.as_mut_slice();
    let last = slice.len().checked_sub(1)?;
    if !failed && index < last {
        slice.swap(index, last);
    }
    values.remove_at(last)
}
/// Restores a validated entry back to its original position in O(1).
fn restore_validate_item<T: Send + 'static>(
    values: &mut PreparedJsonArray<T>,
    index: usize,
    value: T,
) -> Result<(), SchemaIssue> {
    values
        .push(value)
        .map_err(|_| super::prepared_alternatives::memory(MemoryError::NoSlot))?;
    let slice = values.as_mut_slice();
    if let Some(last) = slice.len().checked_sub(1)
        && index < last
    {
        slice.swap(index, last);
    }
    Ok(())
}
/// Switches remaining unvalidated entries to reversed-tail pop order on the first accumulated error.
fn enter_failed_validate<T: Send + 'static>(values: &mut PreparedJsonArray<T>, index: usize) {
    if let Some(tail) = values.as_mut_slice().get_mut(index..)
        && tail.len() > 1
    {
        tail.rotate_left(1);
        tail.reverse();
    }
}

impl<A: Send + 'static> RunState<A> {
    /// Reports whether any child failure has already been accumulated for this run.
    fn has_errors(&self) -> bool {
        self.errors
            .as_ref()
            .is_some_and(|errors| !errors.is_empty())
    }
    /// Descends the invocation context with the selected field/index path before invoking a child codec.
    fn child_context(&self) -> Result<Option<ParseContext>, SchemaIssue> {
        let Some(context) = self.context.as_ref() else {
            return Ok(None);
        };
        let name = self.name.as_ref().ok_or_else(invalid)?.as_str();
        let memory = context.issue_memory().or(Some(&self.issues));
        let text = super::schema_issue::format_diagnostic_text(memory, format_args!("{name}"))?;
        context
            .child(super::IssueSegment::PreparedField(text))
            .map(Some)
    }

    /// Reports whether an unprocessed child remains and no terminal issue has stopped this run.
    const fn more(&self) -> bool {
        self.stop.is_none() && self.index < self.count
    }
    /// Checks issue availability and records the current child index and issue-budget baseline before child dispatch.
    fn begin_child(&mut self) -> Result<usize, SchemaIssue> {
        if self.policy.errors != super::SchemaErrorMode::First {
            self.budget.available()?;
        }
        self.before = self.budget.used();
        Ok(self.index)
    }
    /// Stops on fail-fast or resource failure; otherwise charges and retains the child issue in admitted storage.
    fn record_failure(&mut self, issue: SchemaIssue) -> Result<(), SchemaIssue> {
        if self.policy.errors == super::SchemaErrorMode::First
            || super::prepared_alternatives::root_resource(&issue)
        {
            self.stop = Some(issue);
        } else {
            let scan = self.validation.scan_issue(&issue)?;
            if scan.resource {
                self.stop = Some(issue);
            } else {
                self.budget.record(self.before, scan.count)?;
                self.errors
                    .as_mut()
                    .ok_or_else(invalid)?
                    .try_push(issue)
                    .map_err(|_| super::prepared_alternatives::memory(MemoryError::NoSlot))?;
            }
        }
        self.index += 1;
        Ok(())
    }
    /// Returns the terminal failure or combines admitted child issues after all permitted children complete.
    fn finish_errors(&mut self) -> Result<(), SchemaIssue> {
        if let Some(issue) = self.stop.take() {
            return Err(issue);
        }
        if let Some(mut errors) = self.errors.take()
            && !errors.is_empty()
        {
            let issue = if errors.len() == 1 {
                errors.remove_first().ok_or_else(invalid)?
            } else {
                SchemaIssue::new(super::SchemaIssueKind::Multiple)
                    .with_prepared_children(errors.publish())
            };
            let count = self.validation.count_issue(&issue)?;
            self.budget.record(self.initial, count)?;
            return Err(issue);
        }
        Ok(())
    }
}

/// Actual selected owners for managed effectful map directions.
pub struct PreparedJsonMapCodecResources<A: Send + 'static> {
    /// Result entry arrays and their retained frames.
    pub entries: Arc<super::PreparedJsonArrayPool<PreparedObjectEntry<A>>>,
    /// Input field arrays retaining actual managed children.
    pub fields: Arc<super::PreparedJsonArrayPool<PreparedObjectEntry<SharedPreparedJsonValue>>>,
    /// Independent managed documents used to retain original property names.
    pub names: Arc<super::PreparedJsonParserPool>,
    /// Managed output object and counting writer backing.
    pub output: Arc<super::PreparedJsonParserPool>,
    /// Finite operation-state records.
    pub operations: Arc<PreparedMapOperationPool<A>>,
    /// Prepared issue text and child backing.
    pub issues: Arc<PreparedIssueMemory>,
    /// Representation and issue traversal scratch.
    pub validation: Arc<PreparedJsonValidationPool>,
}
/// Managed object codec using a genuine owned child codec and caller-selected errors.
pub struct PreparedJsonMapCodec<
    C,
    A: Send + 'static,
    D: Send + Sync + 'static,
    E: Send + Sync + 'static,
    F = fn(SchemaIssue) -> SchemaIssue,
    G = fn(SchemaIssue) -> Result<SchemaIssue, SchemaIssue>,
> {
    /// Retained typed child codec invoked after local admission and shape checks.
    codec: Arc<C>,
    /// Explicitly selected input/output arrays, operation records, and diagnostic owners for this composition.
    resources: PreparedJsonMapCodecResources<A>,
    /// Caller-selected logical limits, field behavior, and error-accumulation policy.
    policy: ParsePolicy,
    /// Whether every required child supplies an independent validation witness.
    has_validator: bool,
    /// Whether independent borrowed validation is available for application defaults.
    has_default_validator: bool,
    /// Whether all required children supply genuine direct-writing witnesses.
    has_writer: bool,
    /// Encoded representation metadata retained with the codec; it is not an unchecked constructor for the application type.
    ast: super::SchemaAst,
    /// Explicit conversion of schema issues into the application error channel.
    map: F,
    /// Explicit classifier recovering schema issues from application errors while preserving unrelated failures.
    classify: G,
    /// Compile-time application, encoded, future, or environment type witness without an extra runtime payload.
    marker: std::marker::PhantomData<fn() -> (D, E)>,
}
impl<C, A, D, E> PreparedJsonMapCodec<C, A, D, E>
where
    A: Send + 'static,
    D: Send + Sync + 'static,
    E: Send + Sync + 'static,
    C: super::PreparedCodec<A, SharedPreparedJsonValue, D, E, Error = SchemaIssue>,
{
    /// Select the standard `SchemaIssue` family.
    pub fn new(
        codec: Arc<C>,
        policy: ParsePolicy,
        resources: PreparedJsonMapCodecResources<A>,
    ) -> Self {
        Self::new_mapped(
            codec,
            policy,
            resources,
            std::convert::identity::<SchemaIssue>,
            Ok::<SchemaIssue, SchemaIssue>,
        )
    }
}
impl<C, A, D, E, F, G> PreparedJsonMapCodec<C, A, D, E, F, G>
where
    A: Send + 'static,
    D: Send + Sync + 'static,
    E: Send + Sync + 'static,
{
    /// Select the application error mapper and explicit schema-issue classifier.
    pub fn new_mapped<X>(
        codec: Arc<C>,
        policy: ParsePolicy,
        resources: PreparedJsonMapCodecResources<A>,
        map: F,
        classify: G,
    ) -> Self
    where
        X: Send + 'static,
        C: super::PreparedCodec<A, SharedPreparedJsonValue, D, E, Error = X>,
        F: Fn(SchemaIssue) -> X + Send + Sync + 'static,
        G: Fn(X) -> Result<SchemaIssue, X> + Send + Sync + 'static,
    {
        let has_validator = codec.has_validator();
        let has_default_validator = codec.has_default_validator();
        let has_writer = codec.has_writer();
        Self {
            codec,
            resources,
            policy,
            has_validator,
            has_default_validator,
            has_writer,
            ast: super::SchemaAst::opaque(),
            map,
            classify,
            marker: std::marker::PhantomData,
        }
    }
    /// Reserves input/result, run-state, and issue ownership before any child decoder is invoked.
    fn admit_decode(
        &self,
        slot: SlotLease<'static, Mutex<Option<RunState<A>>>>,
        input: &SharedPreparedJsonValue,
        context: Option<ParseContext>,
    ) -> Result<RunHandle<A>, SchemaIssue> {
        let policy = super::parse_context::policy(context.as_ref(), self.policy);
        self.resources
            .validation
            .check_parse_limits(input, &policy.limits)?;
        if input.view().kind() != Some(super::PreparedJsonKind::Object) {
            return Err(SchemaIssue::new(super::SchemaIssueKind::TypeMismatch {
                expected: super::ValueKind::Record,
                actual: super::prepared_view_kind(input.view())?,
            }));
        }
        let count = input.view().len();
        if count > policy.limits.collection.get() {
            return Err(SchemaIssue::new(super::SchemaIssueKind::LimitExceeded {
                resource: super::SchemaResource::Width,
            }));
        }
        let values = self
            .resources
            .entries
            .reserve()
            .map_err(super::prepared_alternatives::memory)?;
        let mut fields = self
            .resources
            .fields
            .reserve()
            .map_err(super::prepared_alternatives::memory)?;
        if values.capacity() < count || fields.capacity() < count {
            return Err(super::prepared_alternatives::memory(MemoryError::NoSlot));
        }
        let errors = if count == 0 || policy.errors == super::SchemaErrorMode::First {
            None
        } else {
            Some(super::prepared_alternatives::error_array(
                &self.resources.issues,
                count.min(policy.limits.issues.get()),
            )?)
        };
        let mut current = input
            .try_first_child()
            .map_err(super::prepared_alternatives::memory)?;
        let mut seen = 0usize;
        while let Some(child) = current {
            let next = child
                .try_next_sibling()
                .map_err(super::prepared_alternatives::memory)?;
            let name = child.view().property_name().ok_or_else(invalid)?;
            if fields.as_slice().iter().any(|entry| entry.name() == name) {
                let memory = context
                    .as_ref()
                    .and_then(ParseContext::issue_memory)
                    .or(Some(&self.resources.issues));
                return Err(super::schema_issue::prepared_duplicate_field(memory, name));
            }
            let name = PreparedJsonString::copy_from(name, &self.resources.names, policy)?;
            fields
                .push(PreparedObjectEntry::new(name, child))
                .map_err(|_| super::prepared_alternatives::memory(MemoryError::NoSlot))?;
            seen = seen.checked_add(1).ok_or_else(|| {
                super::prepared_alternatives::memory(MemoryError::ArithmeticOverflow)
            })?;
            current = next;
        }
        if seen != count {
            return Err(invalid());
        }
        fields.as_mut_slice().reverse();
        let budget = Budget::new(context.as_ref(), policy);
        let initial = budget.used();
        Ok(PreparedMapOperationPool::publish(
            slot,
            RunState {
                fields: Some(fields),
                name: None,
                values: Some(values),
                assembly: None,
                writer: None,
                errors,
                context,
                policy,
                budget,
                initial,
                before: 0,
                index: 0,
                count,
                stop: None,
                issues: Arc::clone(&self.resources.issues),
                validation: Arc::clone(&self.resources.validation),
            },
        ))
    }
    /// Reserves output/validation/write ownership before splitting values or invoking child encoders.
    fn admit_values(
        &self,
        slot: SlotLease<'static, Mutex<Option<RunState<A>>>>,
        values: PreparedObjectValue<A>,
        context: Option<ParseContext>,
        direction: Direction,
        writer: Option<JsonWriter>,
    ) -> Result<RunHandle<A>, SchemaIssue> {
        if matches!(direction, Direction::Validate) && !self.has_validator {
            return Err(SchemaIssue::new(super::SchemaIssueKind::MissingValidator));
        }
        if matches!(direction, Direction::Write) && !self.has_writer {
            return Err(SchemaIssue::new(super::SchemaIssueKind::MissingWriter));
        }
        let policy = super::parse_context::policy(context.as_ref(), self.policy);
        let count = values.entries().len();
        if count > policy.limits.collection.get() {
            return Err(SchemaIssue::new(super::SchemaIssueKind::LimitExceeded {
                resource: super::SchemaResource::Width,
            }));
        }
        let assembly = if matches!(direction, Direction::Encode) {
            Some(self.resources.output.admit_object(policy)?)
        } else {
            None
        };
        let errors = if count == 0
            || matches!(direction, Direction::Write)
            || policy.errors == super::SchemaErrorMode::First
        {
            None
        } else {
            Some(super::prepared_alternatives::error_array(
                &self.resources.issues,
                count.min(policy.limits.issues.get()),
            )?)
        };
        let mut entries = values.into_entries();
        if matches!(direction, Direction::Encode | Direction::Write) {
            entries.as_mut_slice().reverse();
        }
        let budget = Budget::new(context.as_ref(), policy);
        let initial = budget.used();
        Ok(PreparedMapOperationPool::publish(
            slot,
            RunState {
                fields: None,
                name: None,
                values: Some(entries),
                assembly,
                writer,
                errors,
                context,
                policy,
                budget,
                initial,
                before: 0,
                index: 0,
                count,
                stop: None,
                issues: Arc::clone(&self.resources.issues),
                validation: Arc::clone(&self.resources.validation),
            },
        ))
    }
}
#[derive(Clone, Copy)]
/// Selected decode, encode, validation, or direct-writing operation for the same typed codec.
enum Direction {
    /// Encodes the owned application value into the selected admitted representation.
    Encode,
    /// Checks borrowed typed values using independent child validation witnesses.
    Validate,
    /// Writes typed values directly into the caller-selected writer through genuine child witnesses.
    Write,
}

impl<C, A, D, E, F, G, X>
    super::PreparedCodec<PreparedObjectValue<A>, SharedPreparedJsonValue, D, E>
    for PreparedJsonMapCodec<C, A, D, E, F, G>
where
    A: Send + 'static,
    D: Send + Sync + 'static,
    E: Send + Sync + 'static,
    X: Send + 'static,
    F: Fn(SchemaIssue) -> X + Send + Sync + 'static,
    G: Fn(X) -> Result<SchemaIssue, X> + Send + Sync + 'static,
    C: super::PreparedCodec<A, SharedPreparedJsonValue, D, E, Error = X>,
{
    /// Declared application failure channel selected for this prepared codec.
    type Error = X;
    /// Borrows the encoded-side schema metadata retained with this typed codec.
    fn ast(&self) -> &super::SchemaAst {
        &self.ast
    }
    /// Applies the explicit schema-to-application error mapper without converting unrelated application failures.
    fn map_schema_issue(&self, issue: SchemaIssue) -> X {
        (self.map)(issue)
    }
    /// Reports whether this composition has genuine independent borrowed validation for its required children.
    fn has_validator(&self) -> bool {
        self.has_validator
    }
    /// Reports whether defaults can be checked with independent borrowed validation rather than encoding fallback.
    fn has_default_validator(&self) -> bool {
        self.has_default_validator
    }
    /// Reports whether this composition has genuine direct JSON-writing witnesses for its required children.
    fn has_writer(&self) -> bool {
        self.has_writer
    }
    /// Checks a borrowed default using the selected independent witness and active invocation context.
    fn validate_default_ref(
        &self,
        values: &PreparedObjectValue<A>,
        context: Option<&ParseContext>,
    ) -> Result<(), X> {
        if !self.has_default_validator {
            return Err((self.map)(SchemaIssue::new(
                super::SchemaIssueKind::MissingValidator,
            )));
        }
        let policy = super::parse_context::policy(context, self.policy);
        if values.entries().len() > policy.limits.collection.get() {
            return Err((self.map)(SchemaIssue::new(
                super::SchemaIssueKind::LimitExceeded {
                    resource: super::SchemaResource::Width,
                },
            )));
        }
        if let Some(context) = context {
            context.visit().map_err(&self.map)?;
        }
        for entry in values.entries() {
            let name = entry.name();
            let selected = context
                .and_then(ParseContext::issue_memory)
                .or(Some(&self.resources.issues));
            let segment = || {
                super::schema_issue::format_diagnostic_text(selected, format_args!("{name}"))
                    .map(super::IssueSegment::PreparedField)
            };
            let decorate = |issue: SchemaIssue| match segment() {
                Ok(segment) => super::parse_context::selected_issue_at(selected, issue, segment),
                Err(decoration) => {
                    if super::prepared_json_validation::physical_cause(&issue).is_some() {
                        issue
                    } else {
                        decoration
                    }
                }
            };
            let child = match context {
                Some(context) => Some(
                    context
                        .child(segment().map_err(&self.map)?)
                        .map_err(|issue| (self.map)(decorate(issue)))?,
                ),
                None => None,
            };
            if let Err(error) = self
                .codec
                .validate_default_ref(entry.value(), child.as_ref())
            {
                return Err(match (self.classify)(error) {
                    Ok(issue) => (self.map)(decorate(issue)),
                    Err(error) => error,
                });
            }
        }
        Ok(())
    }
    /// Decodes selected child input into typed values while preserving invocation context and located schema failures.
    fn decode(
        self: Arc<Self>,
        input: SharedPreparedJsonValue,
        context: Option<ParseContext>,
    ) -> impl crate::__private::prepared_graph::Description<
        Value = PreparedObjectValue<A>,
        Error = X,
        Env = D,
    > {
        let build = Arc::clone(&self);
        let codec = Arc::clone(&self.codec);
        let body_codec = Arc::clone(&self);
        let capacity_codec = Arc::clone(&self);
        let final_codec = Arc::clone(&self);
        crate::effect_prepare! { description; program: effect! {
            let (handle,guard_seed,body_seed)=effect_try_sync! { once; body: move || {
                (|| -> Result<_, SchemaIssue> {
                    let slot = build.resources.operations.reserve()
                        .map_err(super::prepared_alternatives::memory)?;
                    let admitted = build.admit_decode(slot, &input, context);
                    drop(input);
                    seeds(admitted?)
                })().map_err(|issue| (build.map)(issue))
            }, }?;
            let _loop=effect! { while_loop;
                guard: { let selected=guard_seed; move || selected.with(|s| Ok(s.more())).unwrap_or(true) },
                body: { let selected=body_seed; let codec=Arc::clone(&codec); let body_codec=Arc::clone(&body_codec); move || {
                    let child_handle=selected.try_clone(); let codec=Arc::clone(&codec); let prepare=Arc::clone(&body_codec); let work_codec=Arc::clone(&body_codec); let mapper_codec=Arc::clone(&body_codec); let complete=Arc::clone(&body_codec); let capture_codec=Arc::clone(&body_codec);
                    effect! {
                        let (owner,work,mapper,value,capture)=effect_try_sync! { once; body: move || {
                            (|| -> Result<_,SchemaIssue> {
                                let owner=child_handle.map_err(super::prepared_alternatives::memory)?;
                                let (value,capture)=owner.with(|s| {
                                    let _index=s.begin_child()?;
                                    let capture=s.policy.errors==super::SchemaErrorMode::Accumulate;
                                    let (name,value)=pop_last(s.fields.as_mut().ok_or_else(invalid)?).ok_or_else(invalid)?.into_parts();
                                    s.name=Some(name);
                                    Ok((value,capture))
                                })?;
                                let work=owner.try_clone().map_err(super::prepared_alternatives::memory)?;
                                let mapper=owner.try_clone().map_err(super::prepared_alternatives::memory)?;
                                Ok((owner,work,mapper,value,capture))
                            })().map_err(|issue| (prepare.map)(issue))
                        }, }?;
                        let result=crate::effect_prepare! { description; program: effect_map_error! {
                            program: effect! { let context=effect_try_sync! { once; body: move || work.with(|s| s.child_context()).map_err(|issue| (work_codec.map)(issue)), }?;
                                let value=<C as super::PreparedCodec<A,SharedPreparedJsonValue,D,E>>::decode(codec,value,context)?; value },
                            map: move |error| match (mapper_codec.classify)(error) { Ok(issue)=>(mapper_codec.map)(mapper.prefix(issue)),Err(error)=>error },
                        }, capture_errors: capture, classify_error: move |error| (capture_codec.classify)(error), }?;
                        let _done=effect_try_sync! { once; body: move || match result {
                            Ok(value)=>owner.with(|s| { let name=s.name.take().ok_or_else(invalid)?; s.values.as_mut().ok_or_else(invalid)?.push(PreparedObjectEntry::new(name,value)).map_err(|_| super::prepared_alternatives::memory(MemoryError::NoSlot))?; s.index+=1; Ok(()) }).map_err(|issue| (complete.map)(issue)),
                            Err(issue) => owner.with(|s| { drop(s.name.take()); s.record_failure(issue) }).map_err(|issue| (complete.map)(issue)),
                        }, }?;
                        ()
                    }
                } },
                on_capacity: move |error| (capacity_codec.map)(super::prepared_alternatives::memory(error)),
            }?;
            let result=effect_try_sync! { once; body: move || handle.with(|s| { s.finish_errors()?; Ok(PreparedObjectValue::from_entries(s.values.take().ok_or_else(invalid)?)) }).map_err(|issue| (final_codec.map)(issue)), }?;
            result
        }, }
    }
    /// Encodes typed values into the selected owned representation while respecting omission and child failure paths.
    fn encode(
        self: Arc<Self>,
        values: PreparedObjectValue<A>,
        context: Option<ParseContext>,
    ) -> impl crate::__private::prepared_graph::Description<
        Value = SharedPreparedJsonValue,
        Error = X,
        Env = E,
    > {
        let build = Arc::clone(&self);
        let codec = Arc::clone(&self.codec);
        let body_codec = Arc::clone(&self);
        let capacity_codec = Arc::clone(&self);
        let final_codec = Arc::clone(&self);
        crate::effect_prepare! { description; program: effect! {
            let (handle,guard_seed,body_seed)=effect_try_sync! { once; body: move || {
                (|| -> Result<_,SchemaIssue> { let slot=build.resources.operations.reserve().map_err(super::prepared_alternatives::memory)?; seeds(build.admit_values(slot,values,context,Direction::Encode,None)?) })().map_err(|issue| (build.map)(issue))
            }, }?;
            let _loop=effect! { while_loop;
                guard: { let selected=guard_seed; move || selected.with(|s| Ok(s.more())).unwrap_or(true) },
                body: { let selected=body_seed; let codec=Arc::clone(&codec); let body_codec=Arc::clone(&body_codec); move || {
                    let child_handle=selected.try_clone(); let codec=Arc::clone(&codec); let prepare=Arc::clone(&body_codec); let work_codec=Arc::clone(&body_codec); let mapper_codec=Arc::clone(&body_codec); let complete=Arc::clone(&body_codec); let capture_codec=Arc::clone(&body_codec);
                    effect! {
                        let (owner,work,mapper,value,capture)=effect_try_sync! { once; body: move || {
                            (|| -> Result<_,SchemaIssue> {
                                let owner=child_handle.map_err(super::prepared_alternatives::memory)?;
                                let (value,capture)=owner.with(|s| {
                                    let _index=s.begin_child()?;
                                    let capture=s.policy.errors==super::SchemaErrorMode::Accumulate;
                                    let (name,value)=pop_last(s.values.as_mut().ok_or_else(invalid)?).ok_or_else(invalid)?.into_parts();
                                    s.assembly.as_ref().ok_or_else(invalid)?.preflight(name.as_str())?;
                                    s.name=Some(name);
                                    Ok((value,capture))
                                })?;
                                let work=owner.try_clone().map_err(super::prepared_alternatives::memory)?;
                                let mapper=owner.try_clone().map_err(super::prepared_alternatives::memory)?;
                                Ok((owner,work,mapper,value,capture))
                            })().map_err(|issue| (prepare.map)(issue))
                        }, }?;
                        let result=crate::effect_prepare! { description; program: effect_map_error! {
                            program: effect! { let context=effect_try_sync! { once; body: move || work.with(|s| s.child_context()).map_err(|issue| (work_codec.map)(issue)), }?;
                                let value=<C as super::PreparedCodec<A,SharedPreparedJsonValue,D,E>>::encode(codec,value,context)?; value },
                            map: move |error| match (mapper_codec.classify)(error) { Ok(issue)=>(mapper_codec.map)(mapper.prefix(issue)),Err(error)=>error },
                        }, capture_errors: capture, classify_error: move |error| (capture_codec.classify)(error), }?;
                        let _done=effect_try_sync! { once; body: move || match result {
                            Ok(value)=>owner.with(|s| { let name=s.name.take().ok_or_else(invalid)?; s.assembly.as_mut().ok_or_else(invalid)?.insert_value(name.as_str(),value)?; s.index+=1; Ok(()) }).map_err(|issue| (complete.map)(issue)),
                            Err(issue) => owner.with(|s| { drop(s.name.take()); s.record_failure(issue) }).map_err(|issue| (complete.map)(issue)),
                        }, }?;
                        ()
                    }
                } },
                on_capacity: move |error| (capacity_codec.map)(super::prepared_alternatives::memory(error)),
            }?;
            let result=effect_try_sync! { once; body: move || handle.with(|s| { s.finish_errors()?; s.assembly.take().ok_or_else(invalid)?.finish() }).map_err(|issue| (final_codec.map)(issue)), }?;
            result
        }, }
    }
    /// Checks borrowed typed values through independent validators without synthesizing encoded output.
    fn validate(
        self: Arc<Self>,
        values: PreparedObjectValue<A>,
        context: Option<ParseContext>,
    ) -> impl crate::__private::prepared_graph::Description<
        Value = PreparedObjectValue<A>,
        Error = X,
        Env = E,
    > {
        let build = Arc::clone(&self);
        let codec = Arc::clone(&self.codec);
        let body_codec = Arc::clone(&self);
        let capacity_codec = Arc::clone(&self);
        let final_codec = Arc::clone(&self);
        crate::effect_prepare! { description; program: effect! {
            let (handle,guard_seed,body_seed)=effect_try_sync! { once; body: move || {
                (|| -> Result<_,SchemaIssue> { let slot=build.resources.operations.reserve().map_err(super::prepared_alternatives::memory)?; seeds(build.admit_values(slot,values,context,Direction::Validate,None)?) })().map_err(|issue| (build.map)(issue))
            }, }?;
            let _loop=effect! { while_loop;
                guard: { let selected=guard_seed; move || selected.with(|s| Ok(s.more())).unwrap_or(true) },
                body: { let selected=body_seed; let codec=Arc::clone(&codec); let body_codec=Arc::clone(&body_codec); move || {
                    let child_handle=selected.try_clone(); let codec=Arc::clone(&codec); let prepare=Arc::clone(&body_codec); let work_codec=Arc::clone(&body_codec); let mapper_codec=Arc::clone(&body_codec); let complete=Arc::clone(&body_codec); let capture_codec=Arc::clone(&body_codec);
                    effect! {
                        let (owner,work,mapper,value,capture)=effect_try_sync! { once; body: move || {
                            (|| -> Result<_,SchemaIssue> {
                                let owner=child_handle.map_err(super::prepared_alternatives::memory)?;
                                let (value,capture)=owner.with(|s| {
                                    let _index=s.begin_child()?;
                                    let capture=s.policy.errors==super::SchemaErrorMode::Accumulate;
                                    let failed=s.has_errors();
                                    let (name,value)=take_validate_item(s.values.as_mut().ok_or_else(invalid)?,s.index,failed).ok_or_else(invalid)?.into_parts();
                                    s.name=Some(name);
                                    Ok((value,capture))
                                })?;
                                let work=owner.try_clone().map_err(super::prepared_alternatives::memory)?;
                                let mapper=owner.try_clone().map_err(super::prepared_alternatives::memory)?;
                                Ok((owner,work,mapper,value,capture))
                            })().map_err(|issue| (prepare.map)(issue))
                        }, }?;
                        let result=crate::effect_prepare! { description; program: effect_map_error! {
                            program: effect! { let context=effect_try_sync! { once; body: move || work.with(|s| s.child_context()).map_err(|issue| (work_codec.map)(issue)), }?;
                                let value=<C as super::PreparedCodec<A,SharedPreparedJsonValue,D,E>>::validate(codec,value,context)?; value },
                            map: move |error| match (mapper_codec.classify)(error) { Ok(issue)=>(mapper_codec.map)(mapper.prefix(issue)),Err(error)=>error },
                        }, capture_errors: capture, classify_error: move |error| (capture_codec.classify)(error), }?;
                        let _done=effect_try_sync! { once; body: move || match result {
                            Ok(value)=>owner.with(|s| { let name=s.name.take().ok_or_else(invalid)?; if !s.has_errors() { restore_validate_item(s.values.as_mut().ok_or_else(invalid)?,s.index,PreparedObjectEntry::new(name,value))?; } s.index+=1; Ok(()) }).map_err(|issue| (complete.map)(issue)),
                            Err(issue) => owner.with(|s| { drop(s.name.take()); if !s.has_errors() { enter_failed_validate(s.values.as_mut().ok_or_else(invalid)?,s.index); } s.record_failure(issue) }).map_err(|issue| (complete.map)(issue)),
                        }, }?;
                        ()
                    }
                } },
                on_capacity: move |error| (capacity_codec.map)(super::prepared_alternatives::memory(error)),
            }?;
            let result=effect_try_sync! { once; body: move || handle.with(|s| { s.finish_errors()?; Ok(PreparedObjectValue::from_entries(s.values.take().ok_or_else(invalid)?)) }).map_err(|issue| (final_codec.map)(issue)), }?;
            result
        }, }
    }
    /// Writes the typed value through genuine direct witnesses using the caller's existing writer ownership.
    fn write(
        self: Arc<Self>,
        values: PreparedObjectValue<A>,
        writer: JsonWriter,
    ) -> impl crate::__private::prepared_graph::Description<Value = JsonWriter, Error = X, Env = E>
    {
        let build = Arc::clone(&self);
        let codec = Arc::clone(&self.codec);
        let body_codec = Arc::clone(&self);
        let capacity_codec = Arc::clone(&self);
        let final_codec = Arc::clone(&self);
        crate::effect_prepare! { description; program: effect! {
            let (handle,guard_seed,body_seed)=effect_try_sync! { once; body: move || {
                (|| -> Result<_,SchemaIssue> { let slot=build.resources.operations.reserve().map_err(super::prepared_alternatives::memory)?; { let owners=seeds(build.admit_values(slot,values,None,Direction::Write,Some(writer))?)?; owners.0.with(|s| s.writer.as_mut().ok_or_else(invalid)?.begin_object())?; Ok(owners) } })().map_err(|issue| (build.map)(issue))
            }, }?;
            let _loop=effect! { while_loop;
                guard: { let selected=guard_seed; move || selected.with(|s| Ok(s.more())).unwrap_or(true) },
                body: { let selected=body_seed; let codec=Arc::clone(&codec); let body_codec=Arc::clone(&body_codec); move || {
                    let child_handle=selected.try_clone(); let codec=Arc::clone(&codec); let prepare=Arc::clone(&body_codec); let mapper_codec=Arc::clone(&body_codec); let complete=Arc::clone(&body_codec); let capture_codec=Arc::clone(&body_codec);
                    effect! {
                        let (owner,mapper,value,writer,capture)=effect_try_sync! { once; body: move || {
                            (|| -> Result<_,SchemaIssue> {
                                let owner=child_handle.map_err(super::prepared_alternatives::memory)?;
                                let capture=false;
                                let (value,writer)=owner.with(|s| { let (name,value)=pop_last(s.values.as_mut().ok_or_else(invalid)?).ok_or_else(invalid)?.into_parts(); let mut writer=s.writer.take().ok_or_else(invalid)?; writer.property(name.as_str())?; s.name=Some(name); Ok((value,writer)) })?;
                                let mapper=owner.try_clone().map_err(super::prepared_alternatives::memory)?;
                                Ok((owner,mapper,value,writer,capture))
                            })().map_err(|issue| (prepare.map)(issue))
                        }, }?;
                        let result=crate::effect_prepare! { description; program: effect_map_error! {
                            program: effect! {
                                let value=<C as super::PreparedCodec<A,SharedPreparedJsonValue,D,E>>::write(codec,value,writer)?; value },
                            map: move |error| match (mapper_codec.classify)(error) { Ok(issue)=>(mapper_codec.map)(mapper.prefix(issue)),Err(error)=>error },
                        }, capture_errors: capture, classify_error: move |error| (capture_codec.classify)(error), }?;
                        let _done=effect_try_sync! { once; body: move || match result {
                            Ok(value)=>owner.with(|s| { drop(s.name.take()); s.writer=Some(value); s.index+=1; Ok(()) }).map_err(|issue| (complete.map)(issue)),
                            Err(issue)=>Err((complete.map)(issue)),
                        }, }?;
                        ()
                    }
                } },
                on_capacity: move |error| (capacity_codec.map)(super::prepared_alternatives::memory(error)),
            }?;
            let result=effect_try_sync! { once; body: move || handle.with(|s| { s.finish_errors()?; { let mut writer=s.writer.take().ok_or_else(invalid)?; writer.end_object()?; Ok(writer) } }).map_err(|issue| (final_codec.map)(issue)), }?;
            result
        }, }
    }
}
