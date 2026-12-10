//! Prepared generic sequence codec using actual caller-selected representation owners.
use super::prepared_alternatives::Budget;
use super::prepared_sequence::{PreparedSequenceCursor, PreparedSequenceRepresentation};
use super::{
    JsonWriter, ParseContext, ParsePolicy, PreparedIssueMemory, PreparedJsonArray,
    PreparedJsonArrayBuilder, PreparedJsonValidationPool, SchemaIssue,
};
use crate::memory::{
    Bytes, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotLease, SlotPool,
};
use std::sync::{Arc, Mutex};

/// Physical simultaneous prepared-sequence operations.
#[derive(Clone, Copy, Debug)]
pub struct PreparedSequenceOperationCapacity {
    /// Number of independently admitted run states.
    pub operations: usize,
}
impl PreparedSequenceOperationCapacity {
    /// Exact region slot and state-record storage; owned child pools are separate.
    ///
    /// # Errors
    /// Returns a memory error if the operation-slot storage layout cannot be represented.
    pub fn demand<A: Send + 'static, I: Send + 'static, W: Send + 'static>(
        self,
    ) -> Result<Bytes, MemoryError> {
        SlotPool::<Mutex<Option<RunState<A, I, W>>>>::storage_bytes(self.operations)
    }
}
/// Owned composite invocation state retained across suspended child codec callbacks.
struct RunState<A: Send + 'static, I: Send + 'static, W: Send + 'static> {
    /// Owned encoded input or borrowed value cursor retained until its children are consumed.
    input: Option<I>,
    /// Ordered child values or immutable path segments retained by this owner.
    values: Option<PreparedJsonArray<A>>,
    /// Admitted representation output owner retaining physical placement capacity through encoding.
    assembly: Option<W>,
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
/// Mutex-protected optional run state taken for callback work and restored afterwards.
type StateCell<A, I, W> = Mutex<Option<RunState<A, I, W>>>;
/// Exclusive physical composite operation slot before sharing its initialized state.
type StateSlot<A, I, W> = SlotLease<'static, StateCell<A, I, W>>;
/// Counted composite operation slot retained through child continuation suspension.
type SharedStateSlot<A, I, W> = SharedSlot<'static, StateCell<A, I, W>>;
/// Region-backed operation controls for owned generic sequence directions.
pub struct PreparedSequenceOperationPool<A: Send + 'static, I: Send + 'static, W: Send + 'static> {
    /// Provisioned operation records checked out before child callbacks begin.
    slots: SlotPool<'static, Mutex<Option<RunState<A, I, W>>>>,
}
impl<A: Send + 'static, I: Send + 'static, W: Send + 'static>
    PreparedSequenceOperationPool<A, I, W>
{
    /// Prepare all operation records before descriptions are run.
    ///
    /// # Errors
    /// Returns a memory error if the selected region cannot prepare every sequence operation slot.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedSequenceOperationCapacity,
    ) -> Result<Self, MemoryError> {
        let _ = capacity.demand::<A, I, W>()?;
        Ok(Self {
            slots: memory.slots(region, capacity.operations, |_| Ok(Mutex::new(None)))?,
        })
    }
    /// Checks out physical operation or builder ownership before invoking child codecs or constructors.
    fn reserve(&self) -> Result<StateSlot<A, I, W>, MemoryError> {
        self.slots.checkout()
    }
    /// Installs initialized state/output into its already-admitted backing and transfers retained ownership to the returned handle.
    fn publish(slot: StateSlot<A, I, W>, value: RunState<A, I, W>) -> RunHandle<A, I, W> {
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
struct RunHandle<A: Send + 'static, I: Send + 'static, W: Send + 'static> {
    /// Retained operation-state generation that cannot be reused while a continuation owns it.
    slot: Option<SharedStateSlot<A, I, W>>,
}
impl<A: Send + 'static, I: Send + 'static, W: Send + 'static> RunHandle<A, I, W> {
    /// Fallibly retains the same operation-state generation without duplicating child payloads.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        let slot = self.slot.as_ref().ok_or(MemoryError::Closed)?.try_clone()?;
        Ok(Self { slot: Some(slot) })
    }
    /// Borrows or temporarily takes guarded operation state for synchronous work, retaining the same backing owner.
    fn with<T>(
        &self,
        f: impl FnOnce(&mut RunState<A, I, W>) -> Result<T, SchemaIssue>,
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
impl<A: Send + 'static, I: Send + 'static, W: Send + 'static> RunHandle<A, I, W> {
    /// Prepends the current child field/index/alternative location using selected issue backing, preserving physical cause.
    fn prefix(&self, issue: SchemaIssue, index: usize) -> SchemaIssue {
        let mut original = Some(issue);
        let result = self.with(|state| {
            let selected = state
                .context
                .as_ref()
                .and_then(ParseContext::issue_memory)
                .or(Some(&state.issues));
            let issue = original.take().ok_or_else(invalid)?;
            Ok(super::parse_context::selected_issue_at(
                selected,
                issue,
                super::IssueSegment::Index(index),
            ))
        });
        match result {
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
impl<A: Send + 'static, I: Send + 'static, W: Send + 'static> Drop for RunHandle<A, I, W> {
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
type Seeds<A, I, W> = (RunHandle<A, I, W>, RunHandle<A, I, W>, RunHandle<A, I, W>);
/// Pre-retains the distinct state handles needed by execution, completion, and abandonment before child dispatch.
fn seeds<A: Send + 'static, I: Send + 'static, W: Send + 'static>(
    owner: RunHandle<A, I, W>,
) -> Result<Seeds<A, I, W>, SchemaIssue> {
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
/// Removes the next element for in-place validation in O(1).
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
/// Restores a validated element back to its original position in O(1).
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
/// Switches remaining unvalidated elements to reversed-tail pop order on the first accumulated error.
fn enter_failed_validate<T: Send + 'static>(values: &mut PreparedJsonArray<T>, index: usize) {
    if let Some(tail) = values.as_mut_slice().get_mut(index..)
        && tail.len() > 1
    {
        tail.rotate_left(1);
        tail.reverse();
    }
}

impl<A: Send + 'static, I: Send + 'static, W: Send + 'static> RunState<A, I, W> {
    /// Reports whether any child failure has already been accumulated for this run.
    fn has_errors(&self) -> bool {
        self.errors
            .as_ref()
            .is_some_and(|errors| !errors.is_empty())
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

/// Actual selected owners for one generic prepared sequence codec.
pub struct PreparedSequenceCodecResources<A: Send + 'static, I: Send + 'static, W: Send + 'static> {
    /// Decoded value arrays and their retained frames.
    pub arrays: Arc<super::PreparedJsonArrayPool<A>>,
    /// Region records containing actual cursor and write-admission values.
    pub operations: Arc<PreparedSequenceOperationPool<A, I, W>>,
    /// Prepared path and error-tree backing.
    pub issues: Arc<PreparedIssueMemory>,
    /// Prepared issue traversal scratch.
    pub validation: Arc<PreparedJsonValidationPool>,
}
/// Owned effectful sequence over a caller-selected prepared representation.
pub struct PreparedSequenceCodec<
    C,
    R,
    A: Send + 'static,
    Encoded: Send + 'static,
    D: Send + Sync + 'static,
    E: Send + Sync + 'static,
    F = fn(SchemaIssue) -> SchemaIssue,
    G = fn(SchemaIssue) -> Result<SchemaIssue, SchemaIssue>,
> where
    R: PreparedSequenceRepresentation<Encoded>,
{
    /// Retained typed child codec invoked after local admission and shape checks.
    codec: Arc<C>,
    /// Actual representation adapter supplying owned cursors and admitted output backing.
    representation: Arc<R>,
    /// Explicitly selected input/output arrays, operation records, and diagnostic owners for this composition.
    resources: PreparedSequenceCodecResources<A, R::Cursor, R::WriteAdmission>,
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
    marker: std::marker::PhantomData<fn() -> Encoded>,
    /// Compile-time decode/encode environment witness; no environment is constructed here.
    environments: std::marker::PhantomData<fn() -> (D, E)>,
}
impl<C, R, A, Encoded, D, E> PreparedSequenceCodec<C, R, A, Encoded, D, E>
where
    A: Send + 'static,
    Encoded: Send + 'static,
    D: Send + Sync + 'static,
    E: Send + Sync + 'static,
    R: PreparedSequenceRepresentation<Encoded>,
    C: super::PreparedCodec<A, Encoded, D, E, Error = SchemaIssue>,
{
    /// Select the `SchemaIssue` root family and actual representation owners.
    pub fn new(
        codec: Arc<C>,
        representation: Arc<R>,
        policy: ParsePolicy,
        resources: PreparedSequenceCodecResources<A, R::Cursor, R::WriteAdmission>,
    ) -> Self {
        Self::new_mapped(
            codec,
            representation,
            policy,
            resources,
            std::convert::identity::<SchemaIssue>,
            Ok::<SchemaIssue, SchemaIssue>,
        )
    }
}
impl<C, R, A, Encoded, D, E, F, G> PreparedSequenceCodec<C, R, A, Encoded, D, E, F, G>
where
    A: Send + 'static,
    Encoded: Send + 'static,
    D: Send + Sync + 'static,
    E: Send + Sync + 'static,
    R: PreparedSequenceRepresentation<Encoded>,
{
    /// Select actual owners and the caller's root-error classification.
    pub fn new_mapped<X>(
        codec: Arc<C>,
        representation: Arc<R>,
        policy: ParsePolicy,
        resources: PreparedSequenceCodecResources<A, R::Cursor, R::WriteAdmission>,
        map: F,
        classify: G,
    ) -> Self
    where
        X: Send + 'static,
        C: super::PreparedCodec<A, Encoded, D, E, Error = X>,
        F: Fn(SchemaIssue) -> X + Send + Sync + 'static,
        G: Fn(X) -> Result<SchemaIssue, X> + Send + Sync + 'static,
    {
        let has_validator = codec.has_validator();
        let has_default_validator = codec.has_default_validator();
        let has_writer = codec.has_writer();
        let ast = super::SchemaAst::new(super::SchemaShape::Sequence {
            element: codec.ast().clone(),
            maximum: Some(policy.limits.collection),
        });
        Self {
            codec,
            representation,
            resources,
            policy,
            has_validator,
            has_default_validator,
            has_writer,
            ast,
            map,
            classify,
            marker: std::marker::PhantomData,
            environments: std::marker::PhantomData,
        }
    }
    /// Reserves input/result, run-state, and issue ownership before any child decoder is invoked.
    fn admit_decode(
        &self,
        slot: StateSlot<A, R::Cursor, R::WriteAdmission>,
        input: Encoded,
        context: Option<ParseContext>,
    ) -> Result<RunHandle<A, R::Cursor, R::WriteAdmission>, SchemaIssue> {
        let policy = sequence_policy::<Encoded>(context.as_ref(), self.policy);
        let cursor = self.representation.read(input, policy)?;
        let count = cursor.remaining();
        if count > policy.limits.collection.get() {
            return Err(SchemaIssue::new(super::SchemaIssueKind::LimitExceeded {
                resource: super::SchemaResource::Width,
            }));
        }
        let values = self
            .resources
            .arrays
            .reserve()
            .map_err(super::prepared_alternatives::memory)?;
        if values.capacity() < count {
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
        let budget = Budget::new(context.as_ref(), policy);
        let initial = budget.used();
        Ok(PreparedSequenceOperationPool::publish(
            slot,
            RunState {
                input: Some(cursor),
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
        slot: StateSlot<A, R::Cursor, R::WriteAdmission>,
        mut values: PreparedJsonArray<A>,
        context: Option<ParseContext>,
        direction: Direction,
        writer: Option<JsonWriter>,
    ) -> Result<RunHandle<A, R::Cursor, R::WriteAdmission>, SchemaIssue> {
        if matches!(direction, Direction::Validate) && !self.has_validator {
            return Err(SchemaIssue::new(super::SchemaIssueKind::MissingValidator));
        }
        if matches!(direction, Direction::Write) && !self.has_writer {
            return Err(SchemaIssue::new(super::SchemaIssueKind::MissingWriter));
        }
        let policy = sequence_policy::<Encoded>(context.as_ref(), self.policy);
        let count = values.as_slice().len();
        if count > policy.limits.collection.get() {
            return Err(SchemaIssue::new(super::SchemaIssueKind::LimitExceeded {
                resource: super::SchemaResource::Width,
            }));
        }
        let assembly = if matches!(direction, Direction::Encode) {
            Some(self.representation.admit_write(count, policy)?)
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
        if matches!(direction, Direction::Encode | Direction::Write) {
            values.as_mut_slice().reverse();
        }
        let budget = Budget::new(context.as_ref(), policy);
        let initial = budget.used();
        Ok(PreparedSequenceOperationPool::publish(
            slot,
            RunState {
                input: None,
                values: Some(values),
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
/// Selects the checked sequence policy used consistently by cursor admission and child execution.
fn sequence_policy<Encoded: 'static>(
    context: Option<&ParseContext>,
    fallback: ParsePolicy,
) -> ParsePolicy {
    context.map_or(fallback, |context| {
        let mut policy = context.policy().parse;
        if std::any::TypeId::of::<Encoded>()
            == std::any::TypeId::of::<super::SharedPreparedJsonValue>()
            || std::any::TypeId::of::<Encoded>() == std::any::TypeId::of::<super::JsonValue>()
        {
            policy.limits.depth = context.policy().json_depth;
        }
        policy
    })
}
impl<C, R, A, Encoded, D, E, F, G, X> super::PreparedCodec<PreparedJsonArray<A>, Encoded, D, E>
    for PreparedSequenceCodec<C, R, A, Encoded, D, E, F, G>
where
    A: Send + 'static,
    D: Send + Sync + 'static,
    E: Send + Sync + 'static,
    Encoded: Send + 'static,
    R: PreparedSequenceRepresentation<Encoded>,
    X: Send + 'static,
    F: Fn(SchemaIssue) -> X + Send + Sync + 'static,
    G: Fn(X) -> Result<SchemaIssue, X> + Send + Sync + 'static,
    C: super::PreparedCodec<A, Encoded, D, E, Error = X>,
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
    /// Reports whether this composition has genuine direct JSON-writing witnesses for its required children.
    fn has_writer(&self) -> bool {
        self.has_writer
    }
    /// Reports whether defaults can be checked with independent borrowed validation rather than encoding fallback.
    fn has_default_validator(&self) -> bool {
        self.has_default_validator
    }
    /// Checks a borrowed default using the selected independent witness and active invocation context.
    fn validate_default_ref(
        &self,
        values: &PreparedJsonArray<A>,
        context: Option<&ParseContext>,
    ) -> Result<(), X> {
        if !self.has_default_validator {
            return Err((self.map)(SchemaIssue::new(
                super::SchemaIssueKind::MissingValidator,
            )));
        }
        let policy = sequence_policy::<Encoded>(context, self.policy);
        let count = values.as_slice().len();
        if count > policy.limits.collection.get() {
            return Err((self.map)(SchemaIssue::new(
                super::SchemaIssueKind::LimitExceeded {
                    resource: super::SchemaResource::Width,
                },
            )));
        }
        if let Some(context) = context {
            context.visit().map_err(&self.map)?;
        }
        for (index, value) in values.iter().enumerate() {
            let selected = context
                .and_then(ParseContext::issue_memory)
                .or(Some(&self.resources.issues));
            let child = super::parse_context::child(context, super::IssueSegment::Index(index))
                .map_err(|issue| {
                    (self.map)(super::parse_context::selected_issue_at(
                        selected,
                        issue,
                        super::IssueSegment::Index(index),
                    ))
                })?;
            if let Err(error) = self.codec.validate_default_ref(value, child.as_ref()) {
                return Err(match (self.classify)(error) {
                    Ok(issue) => (self.map)(super::parse_context::selected_issue_at(
                        selected,
                        issue,
                        super::IssueSegment::Index(index),
                    )),
                    Err(error) => error,
                });
            }
        }
        Ok(())
    }
    /// Decodes selected child input into typed values while preserving invocation context and located schema failures.
    fn decode(
        self: Arc<Self>,
        input: Encoded,
        context: Option<ParseContext>,
    ) -> impl crate::__private::prepared_graph::Description<
        Value = PreparedJsonArray<A>,
        Error = X,
        Env = D,
    > {
        let build = Arc::clone(&self);
        let codec = Arc::clone(&self.codec);
        let body_codec = Arc::clone(&self);
        let capacity_codec = Arc::clone(&self);
        let final_codec = Arc::clone(&self);
        crate::effect_prepare! { description; program: effect! {
            let (handle,guard_seed,body_seed) = effect_try_sync! { once; body: move || {
                (|| -> Result<_,SchemaIssue> {
                    let slot=build.resources.operations.reserve().map_err(super::prepared_alternatives::memory)?;
                    seeds(build.admit_decode(slot,input,context)?)
                })().map_err(|issue| (build.map)(issue))
            }, }?;
            let _loop = effect! { while_loop;
                guard: { let selected=guard_seed; move || selected.with(|s| Ok(s.more())).unwrap_or(true) },
                body: { let selected=body_seed; let codec=Arc::clone(&codec); let body_codec=Arc::clone(&body_codec); move || {
                    let child_handle=selected.try_clone();
                    let codec=Arc::clone(&codec);
                    let prepare=Arc::clone(&body_codec);
                    let work_codec=Arc::clone(&body_codec);
                    let mapper_codec=Arc::clone(&body_codec);
                    let complete=Arc::clone(&body_codec); let capture_codec=Arc::clone(&body_codec);
                    effect! {
                        let (owner,work,mapper,index,value,capture)=effect_try_sync! { once; body: move || {
                            (|| -> Result<_,SchemaIssue> {
                                let owner=child_handle.map_err(super::prepared_alternatives::memory)?;
                                let (index,capture)=owner.with(|s| {let index=s.begin_child()?; Ok((index,s.policy.errors==super::SchemaErrorMode::Accumulate))})?;
                                let work=owner.try_clone().map_err(super::prepared_alternatives::memory)?;
                                let mapper=owner.try_clone().map_err(super::prepared_alternatives::memory)?;
                                let value=owner.with(|s| {
                                    let cursor=s.input.as_mut().ok_or_else(invalid)?;
                                    let before=cursor.remaining();
                                    if s.count.checked_sub(s.index)!=Some(before) { return Err(invalid()); }
                                    let value=cursor.take_next()?.ok_or_else(invalid)?;
                                    if before.checked_sub(1)!=Some(cursor.remaining()) { return Err(invalid()); }
                                    Ok(value)
                                }).map_err(|issue| owner.prefix(issue,index))?;
                                Ok((owner,work,mapper,index,value,capture))
                            })().map_err(|issue| (prepare.map)(issue))
                        }, }?;
                        let result=crate::effect_prepare! { description; program: effect_map_error! {
                            program: effect! {
                                let context=effect_try_sync! { once; body: move || work.with(|s| super::parse_context::child(s.context.as_ref(),super::IssueSegment::Index(s.index))).map_err(|issue| (work_codec.map)(issue)), }?;
                                let value=<C as super::PreparedCodec<A,Encoded,D,E>>::decode(codec,value,context)?;
                                value
                            },
                            map: move |error| match (mapper_codec.classify)(error) {
                                Ok(issue)=>(mapper_codec.map)(mapper.prefix(issue,index)),
                                Err(error)=>error,
                            },
                        }, capture_errors: capture, classify_error: move |error| (capture_codec.classify)(error), }?;
                        let _done=effect_try_sync! { once; body: move || match result {
                            Ok(value)=>owner.with(|s| { s.values.as_mut().ok_or_else(invalid)?.push(value).map_err(|_| super::prepared_alternatives::memory(MemoryError::NoSlot))?; s.index += 1; Ok(()) }).map_err(|issue| (complete.map)(issue)),
                            Err(issue) => owner.with(|s| s.record_failure(issue)).map_err(|issue| (complete.map)(issue)),
                        }, }?;
                        ()
                    }
                } },
                on_capacity: move |error| (capacity_codec.map)(super::prepared_alternatives::memory(error)),
            }?;
            let result=effect_try_sync! { once; body: move || handle.with(|s| { s.finish_errors()?; if s.input.as_ref().ok_or_else(invalid)?.remaining()!=0 { return Err(invalid()); } s.values.take().ok_or_else(invalid) }).map_err(|issue| (final_codec.map)(issue)), }?;
            result
        }, }
    }
    /// Encodes typed values into the selected owned representation while respecting omission and child failure paths.
    fn encode(
        self: Arc<Self>,
        values: PreparedJsonArray<A>,
        context: Option<ParseContext>,
    ) -> impl crate::__private::prepared_graph::Description<Value = Encoded, Error = X, Env = E>
    {
        let build = Arc::clone(&self);
        let codec = Arc::clone(&self.codec);
        let body_codec = Arc::clone(&self);
        let capacity_codec = Arc::clone(&self);
        let final_codec = Arc::clone(&self);
        crate::effect_prepare! { description; program: effect! {
            let (handle,guard_seed,body_seed) = effect_try_sync! { once; body: move || {
                (|| -> Result<_,SchemaIssue> {
                    let slot=build.resources.operations.reserve().map_err(super::prepared_alternatives::memory)?;
                    seeds(build.admit_values(slot,values,context,Direction::Encode,None)?)
                })().map_err(|issue| (build.map)(issue))
            }, }?;
            let _loop = effect! { while_loop;
                guard: { let selected=guard_seed; move || selected.with(|s| Ok(s.more())).unwrap_or(true) },
                body: { let selected=body_seed; let codec=Arc::clone(&codec); let body_codec=Arc::clone(&body_codec); move || {
                    let child_handle=selected.try_clone();
                    let codec=Arc::clone(&codec);
                    let prepare=Arc::clone(&body_codec);
                    let work_codec=Arc::clone(&body_codec);
                    let mapper_codec=Arc::clone(&body_codec);
                    let complete=Arc::clone(&body_codec); let capture_codec=Arc::clone(&body_codec);
                    effect! {
                        let (owner,work,mapper,index,capture)=effect_try_sync! { once; body: move || {
                            (|| -> Result<_,SchemaIssue> {
                                let owner=child_handle.map_err(super::prepared_alternatives::memory)?;
                                let (index,capture)=owner.with(|s| { let index = s.begin_child()?; prepare.representation.preflight(s.assembly.as_ref().ok_or_else(invalid)?)?; Ok((index,s.policy.errors==super::SchemaErrorMode::Accumulate)) })?;
                                let work=owner.try_clone().map_err(super::prepared_alternatives::memory)?;
                                let mapper=owner.try_clone().map_err(super::prepared_alternatives::memory)?;
                                Ok((owner,work,mapper,index,capture))
                            })().map_err(|issue| (prepare.map)(issue))
                        }, }?;
                        let result=crate::effect_prepare! { description; program: effect_map_error! {
                            program: effect! {
                                let (value,context)=effect_try_sync! { once; body: move || work.with(|s| { let context = super::parse_context::child(s.context.as_ref(),super::IssueSegment::Index(s.index))?; let value = pop_last(s.values.as_mut().ok_or_else(invalid)?).ok_or_else(invalid)?; Ok((value,context)) }).map_err(|issue| (work_codec.map)(issue)), }?;
                                let value=<C as super::PreparedCodec<A,Encoded,D,E>>::encode(codec,value,context)?;
                                value
                            },
                            map: move |error| match (mapper_codec.classify)(error) {
                                Ok(issue)=>(mapper_codec.map)(mapper.prefix(issue,index)),
                                Err(error)=>error,
                            },
                        }, capture_errors: capture, classify_error: move |error| (capture_codec.classify)(error), }?;
                        let _done=effect_try_sync! { once; body: move || match result {
                            Ok(value)=>owner.with(|s| { complete.representation.push(s.assembly.as_mut().ok_or_else(invalid)?,value)?; s.index += 1; Ok(()) }).map_err(|issue| (complete.map)(issue)),
                            Err(issue) => owner.with(|s| s.record_failure(issue)).map_err(|issue| (complete.map)(issue)),
                        }, }?;
                        ()
                    }
                } },
                on_capacity: move |error| (capacity_codec.map)(super::prepared_alternatives::memory(error)),
            }?;
            let result=effect_try_sync! { once; body: move || handle.with(|s| { s.finish_errors()?; final_codec.representation.finish(s.assembly.take().ok_or_else(invalid)?) }).map_err(|issue| (final_codec.map)(issue)), }?;
            result
        }, }
    }
    /// Checks borrowed typed values through independent validators without synthesizing encoded output.
    fn validate(
        self: Arc<Self>,
        values: PreparedJsonArray<A>,
        context: Option<ParseContext>,
    ) -> impl crate::__private::prepared_graph::Description<
        Value = PreparedJsonArray<A>,
        Error = X,
        Env = E,
    > {
        let build = Arc::clone(&self);
        let codec = Arc::clone(&self.codec);
        let body_codec = Arc::clone(&self);
        let capacity_codec = Arc::clone(&self);
        let final_codec = Arc::clone(&self);
        crate::effect_prepare! { description; program: effect! {
            let (handle,guard_seed,body_seed) = effect_try_sync! { once; body: move || {
                (|| -> Result<_,SchemaIssue> {
                    let slot=build.resources.operations.reserve().map_err(super::prepared_alternatives::memory)?;
                    seeds(build.admit_values(slot,values,context,Direction::Validate,None)?)
                })().map_err(|issue| (build.map)(issue))
            }, }?;
            let _loop = effect! { while_loop;
                guard: { let selected=guard_seed; move || selected.with(|s| Ok(s.more())).unwrap_or(true) },
                body: { let selected=body_seed; let codec=Arc::clone(&codec); let body_codec=Arc::clone(&body_codec); move || {
                    let child_handle=selected.try_clone();
                    let codec=Arc::clone(&codec);
                    let prepare=Arc::clone(&body_codec);
                    let work_codec=Arc::clone(&body_codec);
                    let mapper_codec=Arc::clone(&body_codec);
                    let complete=Arc::clone(&body_codec); let capture_codec=Arc::clone(&body_codec);
                    effect! {
                        let (owner,work,mapper,index,capture)=effect_try_sync! { once; body: move || {
                            (|| -> Result<_,SchemaIssue> {
                                let owner=child_handle.map_err(super::prepared_alternatives::memory)?;
                                let (index,capture)=owner.with(|s| {let index=s.begin_child()?; Ok((index,s.policy.errors==super::SchemaErrorMode::Accumulate))})?;
                                let work=owner.try_clone().map_err(super::prepared_alternatives::memory)?;
                                let mapper=owner.try_clone().map_err(super::prepared_alternatives::memory)?;
                                Ok((owner,work,mapper,index,capture))
                            })().map_err(|issue| (prepare.map)(issue))
                        }, }?;
                        let result=crate::effect_prepare! { description; program: effect_map_error! {
                            program: effect! {
                                let (value,context)=effect_try_sync! { once; body: move || work.with(|s| { let context = super::parse_context::child(s.context.as_ref(),super::IssueSegment::Index(s.index))?; let failed = s.has_errors(); let value = take_validate_item(s.values.as_mut().ok_or_else(invalid)?,s.index,failed).ok_or_else(invalid)?; Ok((value,context)) }).map_err(|issue| (work_codec.map)(issue)), }?;
                                let value=<C as super::PreparedCodec<A,Encoded,D,E>>::validate(codec,value,context)?;
                                value
                            },
                            map: move |error| match (mapper_codec.classify)(error) {
                                Ok(issue)=>(mapper_codec.map)(mapper.prefix(issue,index)),
                                Err(error)=>error,
                            },
                        }, capture_errors: capture, classify_error: move |error| (capture_codec.classify)(error), }?;
                        let _done=effect_try_sync! { once; body: move || match result {
                            Ok(value)=>owner.with(|s| { if !s.has_errors() { restore_validate_item(s.values.as_mut().ok_or_else(invalid)?,s.index,value)?; } s.index += 1; Ok(()) }).map_err(|issue| (complete.map)(issue)),
                            Err(issue) => owner.with(|s| { if !s.has_errors() { enter_failed_validate(s.values.as_mut().ok_or_else(invalid)?,s.index); } s.record_failure(issue) }).map_err(|issue| (complete.map)(issue)),
                        }, }?;
                        ()
                    }
                } },
                on_capacity: move |error| (capacity_codec.map)(super::prepared_alternatives::memory(error)),
            }?;
            let result=effect_try_sync! { once; body: move || handle.with(|s| { s.finish_errors()?; s.values.take().ok_or_else(invalid) }).map_err(|issue| (final_codec.map)(issue)), }?;
            result
        }, }
    }
    /// Writes the typed value through genuine direct witnesses using the caller's existing writer ownership.
    fn write(
        self: Arc<Self>,
        values: PreparedJsonArray<A>,
        writer: JsonWriter,
    ) -> impl crate::__private::prepared_graph::Description<Value = JsonWriter, Error = X, Env = E>
    {
        let build = Arc::clone(&self);
        let codec = Arc::clone(&self.codec);
        let body_codec = Arc::clone(&self);
        let capacity_codec = Arc::clone(&self);
        let final_codec = Arc::clone(&self);
        crate::effect_prepare! { description; program: effect! {
            let (handle,guard_seed,body_seed) = effect_try_sync! { once; body: move || {
                (|| -> Result<_,SchemaIssue> {
                    let slot=build.resources.operations.reserve().map_err(super::prepared_alternatives::memory)?;
                    { let owners = seeds(build.admit_values(slot,values,None,Direction::Write,Some(writer))?)?; owners.0.with(|s| s.writer.as_mut().ok_or_else(invalid)?.begin_array())?; Ok(owners) }
                })().map_err(|issue| (build.map)(issue))
            }, }?;
            let _loop = effect! { while_loop;
                guard: { let selected=guard_seed; move || selected.with(|s| Ok(s.more())).unwrap_or(true) },
                body: { let selected=body_seed; let codec=Arc::clone(&codec); let body_codec=Arc::clone(&body_codec); move || {
                    let child_handle=selected.try_clone();
                    let codec=Arc::clone(&codec);
                    let prepare=Arc::clone(&body_codec);
                    let work_codec=Arc::clone(&body_codec);
                    let mapper_codec=Arc::clone(&body_codec);
                    let complete=Arc::clone(&body_codec); let capture_codec=Arc::clone(&body_codec);
                    effect! {
                        let (owner,work,mapper,index,capture)=effect_try_sync! { once; body: move || {
                            (|| -> Result<_,SchemaIssue> {
                                let owner=child_handle.map_err(super::prepared_alternatives::memory)?;
                                let index=owner.with(|s| Ok(s.index))?; let capture=false;
                                let work=owner.try_clone().map_err(super::prepared_alternatives::memory)?;
                                let mapper=owner.try_clone().map_err(super::prepared_alternatives::memory)?;
                                Ok((owner,work,mapper,index,capture))
                            })().map_err(|issue| (prepare.map)(issue))
                        }, }?;
                        let result=crate::effect_prepare! { description; program: effect_map_error! {
                            program: effect! {
                                let (value,context)=effect_try_sync! { once; body: move || work.with(|s| { let value = pop_last(s.values.as_mut().ok_or_else(invalid)?).ok_or_else(invalid)?; let writer = s.writer.take().ok_or_else(invalid)?; Ok((value,writer)) }).map_err(|issue| (work_codec.map)(issue)), }?;
                                let value=<C as super::PreparedCodec<A,Encoded,D,E>>::write(codec,value,context)?;
                                value
                            },
                            map: move |error| match (mapper_codec.classify)(error) {
                                Ok(issue)=>(mapper_codec.map)(mapper.prefix(issue,index)),
                                Err(error)=>error,
                            },
                        }, capture_errors: capture, classify_error: move |error| (capture_codec.classify)(error), }?;
                        let _done=effect_try_sync! { once; body: move || match result {
                            Ok(value)=>owner.with(|s| { s.writer = Some(value); s.index += 1; Ok(()) }).map_err(|issue| (complete.map)(issue)),
                            Err(issue) => Err((complete.map)(issue)),
                        }, }?;
                        ()
                    }
                } },
                on_capacity: move |error| (capacity_codec.map)(super::prepared_alternatives::memory(error)),
            }?;
            let result=effect_try_sync! { once; body: move || handle.with(|s| { s.finish_errors()?; { let mut writer=s.writer.take().ok_or_else(invalid)?; writer.end_array()?; Ok(writer) } }).map_err(|issue| (final_codec.map)(issue)), }?;
            result
        }, }
    }
}
