//! Fresh traversal state. Immutable preparation belongs to `SchemaAst`, while
//! counters and paths belong to one invocation, including suspended invocations.

use super::{
    Codec, IssueSegment, JsonValue, ParsePolicy, SchemaAst, SchemaIssue, SchemaIssueKind,
    SchemaResource,
};
use crate::Effect;
use crate::{effect, effect_try_sync};
use std::num::NonZeroUsize;
use std::sync::{Arc, Mutex};
/// Bounds for one configured schema invocation, including its JSON representation.
///
/// Schema depth and JSON depth are independent: wrappers consume schema traversal
/// without necessarily adding JSON containers. All limits are caller supplied;
/// [`Codec::configured`] shares this policy with nested built-in compositions.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SchemaPolicy {
    /// Schema traversal, collection, byte and issue bounds, plus error and field policies.
    pub parse: ParsePolicy,
    /// Maximum JSON value depth; the root counts as one, independently of schema depth.
    pub json_depth: NonZeroUsize,
    /// Maximum Unicode scalar count in a JSON string or object property name; not UTF-8 bytes.
    pub string_length: NonZeroUsize,
    /// Maximum ASCII digit count in a JSON number token, including fractional and exponent digits.
    pub integer_digits: NonZeroUsize,
    /// Maximum cumulative pattern-search demand across all checked patterns in this invocation.
    pub pattern_steps: NonZeroUsize,
}
/// Issue-tree accounting shared by native field implementations within one invocation.
///
/// Counts both composite nodes and children. Nested compositions reuse the same
/// budget so already charged child issues are not counted twice. This hidden
/// public type is exposed for [`super::NativeFields`], not as a global allocator.
#[doc(hidden)]
#[derive(Clone)]
pub struct IssueBudget {
    /// Logical upper bound on this invocation's cumulative resource use.
    maximum: usize,
    /// Shared or local resource counter charged by this invocation.
    spent: IssueCounter,
}
#[derive(Clone)]
/// Native or prepared issue-count owner shared by nested invocation contexts.
enum IssueCounter {
    /// Native ownership or allocation backend preserving ordinary behavior.
    Ordinary(
        /** Shared invocation counter serialized across nested context clones. */ Arc<Mutex<usize>>,
    ),
    /// Caller-provisioned counted backing whose capacity and lifetime remain explicit.
    Prepared(
        /** Retained invocation-root identity sharing node, issue, and pattern counters. */
        super::prepared_parse_context::RootRef,
    ),
}
impl IssueCounter {
    /// Borrows or temporarily takes guarded operation state for synchronous work, propagating deferred ownership refusals.
    fn try_with<T>(&self, f: impl FnOnce(&mut usize) -> T) -> Result<T, SchemaIssue> {
        match self {
            Self::Ordinary(value) => Ok(f(&mut value
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner))),
            Self::Prepared(root) => {
                let mut counts = root
                    .try_lock()
                    .map_err(|error| SchemaIssue::new(SchemaIssueKind::Memory(error)))?;
                Ok(f(&mut counts.issues))
            }
        }
    }
}
impl IssueBudget {
    /// Charges newly produced issue nodes since the recorded baseline without double-counting child issues.
    pub(super) fn record_precounted(&self, before: usize, count: usize) -> Result<(), SchemaIssue> {
        self.spent
            .try_with(|spent| record_count(spent, self.maximum, before, count))?
    }
    /// Creates the typed descriptor or cursor from its supplied owners without invoking deferred child codec callbacks.
    pub(crate) fn new(maximum: NonZeroUsize) -> Self {
        Self {
            maximum: maximum.get(),
            spent: IssueCounter::Ordinary(Arc::new(Mutex::new(0))),
        }
    }
    /// Constructs invocation state over the already-retained prepared root and immutable path owners.
    pub(super) const fn prepared(
        maximum: NonZeroUsize,
        root: super::prepared_parse_context::RootRef,
    ) -> Self {
        Self {
            maximum: maximum.get(),
            spent: IssueCounter::Prepared(root),
        }
    }
    /// Return the number of issue-tree nodes already charged to this invocation.
    #[must_use]
    pub fn used(&self) -> usize {
        self.spent.try_with(|spent| *spent).unwrap_or(self.maximum)
    }
    /// Reject further issue accumulation when this invocation has no capacity left.
    ///
    /// # Errors
    /// Returns an issue-budget exhaustion issue if no further diagnostic can be admitted.
    pub fn available(&self) -> Result<(), SchemaIssue> {
        if self.spent.try_with(|spent| *spent)? >= self.maximum {
            Err(Self::exhausted())
        } else {
            Ok(())
        }
    }
    /// Charge newly produced issue-tree nodes since `before`, excluding previously charged children.
    ///
    /// # Errors
    /// Returns an issue accounting/validation refusal or issue-budget exhaustion issue.
    pub fn record(&self, before: usize, issue: &SchemaIssue) -> Result<(), SchemaIssue> {
        let count = match &self.spent {
            IssueCounter::Prepared(root) => match root.validation() {
                Some(validation) => validation.count_issue(issue)?,
                None => issue_count(issue),
            },
            IssueCounter::Ordinary(_) => issue_count(issue),
        };
        self.spent
            .try_with(|spent| record_count(spent, self.maximum, before, count))?
    }
    /// Constructs the logical issue-budget exhaustion issue for this invocation.
    pub(crate) const fn exhausted() -> SchemaIssue {
        SchemaIssue::new(SchemaIssueKind::LimitExceeded {
            resource: SchemaResource::Issues,
        })
    }
}
/// Charges only newly produced issue nodes, checking arithmetic and the selected total issue bound.
pub(super) fn record_count(
    spent: &mut usize,
    maximum: usize,
    before: usize,
    count: usize,
) -> Result<(), SchemaIssue> {
    let new = count.saturating_sub(spent.saturating_sub(before));
    *spent = spent.checked_add(new).ok_or_else(IssueBudget::exhausted)?;
    if *spent > maximum {
        Err(IssueBudget::exhausted())
    } else {
        Ok(())
    }
}
/// Count issues represented by the selected schema issue tree.
pub fn issue_count(issue: &SchemaIssue) -> usize {
    let mut count = 0usize;
    let mut pending = vec![issue];
    while let Some(issue) = pending.pop() {
        count = count.saturating_add(1);
        pending.extend(issue.children());
    }
    count
}
/// Owned traversal state for one configured decode, encode or validation.
///
/// Clones share node, pattern and issue counters; each child carries its own depth
/// and path. Keep this context with suspended effects and pass it to nested codecs.
/// Create a new root for each independent invocation, rather than reusing spent counters.
#[derive(Clone)]
pub struct ParseContext {
    /// Caller-selected logical limits, field behavior, and error-accumulation policy.
    policy: SchemaPolicy,
    /// Shared node and pattern accounting used by all nested context clones.
    counters: ContextCounters,
    /// Selected diagnostic backing or pre-admitted issue collection retained for this invocation.
    issues: IssueBudget,
    /// Current schema traversal depth, independent of encoded JSON container depth.
    depth: usize,
    /// Immutable current schema/issue path retained independently of shared invocation counters.
    path: ContextPath,
}
#[derive(Clone)]
/// Native or prepared shared node/pattern counters for one schema invocation.
enum ContextCounters {
    /// Native ownership or allocation backend preserving ordinary behavior.
    Ordinary {
        /// Arena nodes or shared invocation node counter retained for this operation.
        nodes: Arc<Mutex<usize>>,
        /// Cumulative pattern-work counter shared by this invocation's nested codecs.
        pattern: Arc<Mutex<usize>>,
    },
    /// Caller-provisioned counted backing whose capacity and lifetime remain explicit.
    Prepared(
        /** Retained invocation-root identity sharing node, issue, and pattern counters. */
        super::prepared_parse_context::RootRef,
    ),
}
#[derive(Clone)]
/// Owned immutable issue path retaining either native segments or a prepared snapshot loan.
enum ContextPath {
    /// Native ownership or allocation backend preserving ordinary behavior.
    Ordinary(/** Owned path segments retained in root-to-leaf order. */ Vec<IssueSegment>),
    /// Caller-provisioned counted backing whose capacity and lifetime remain explicit.
    Prepared(
        /** Immutable prepared path loan preventing segment storage reuse while borrowed. */
        super::prepared_parse_context::PathRef,
    ),
}
impl ParseContext {
    /// Borrow explicitly selected diagnostic backing, if present.
    #[must_use]
    pub fn issue_memory(&self) -> Option<&super::PreparedIssueMemory> {
        match &self.counters {
            ContextCounters::Prepared(root) => root.issue_memory(),
            ContextCounters::Ordinary { .. } => None,
        }
    }
    /// Create fresh counters at schema depth one using the supplied policy.
    #[must_use]
    pub fn new(policy: SchemaPolicy) -> Self {
        Self {
            policy,
            counters: ContextCounters::Ordinary {
                nodes: Arc::new(Mutex::new(0)),
                pattern: Arc::new(Mutex::new(0)),
            },
            issues: IssueBudget::new(policy.parse.limits.issues),
            depth: 1,
            path: ContextPath::Ordinary(Vec::new()),
        }
    }
    /// Constructs invocation state over the already-retained prepared root and immutable path owners.
    pub(super) const fn prepared(
        policy: SchemaPolicy,
        root: super::prepared_parse_context::RootRef,
        path: super::prepared_parse_context::PathRef,
        issues: IssueBudget,
    ) -> Self {
        Self {
            policy,
            counters: ContextCounters::Prepared(root),
            issues,
            depth: 1,
            path: ContextPath::Prepared(path),
        }
    }
    /// Updates the shared node counter under its selected native or prepared synchronization.
    fn with_nodes<T>(
        &self,
        f: impl FnOnce(&mut usize) -> Result<T, SchemaIssue>,
    ) -> Result<T, SchemaIssue> {
        match &self.counters {
            ContextCounters::Ordinary { nodes, .. } => f(&mut nodes
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)),
            ContextCounters::Prepared(root) => {
                let mut counts = root
                    .try_lock()
                    .map_err(|error| SchemaIssue::new(SchemaIssueKind::Memory(error)))?;
                f(&mut counts.nodes)
            }
        }
    }
    /// Updates the shared cumulative pattern-work counter under its selected synchronization.
    fn with_pattern<T>(
        &self,
        f: impl FnOnce(&mut usize) -> Result<T, SchemaIssue>,
    ) -> Result<T, SchemaIssue> {
        match &self.counters {
            ContextCounters::Ordinary { pattern, .. } => f(&mut pattern
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)),
            ContextCounters::Prepared(root) => {
                let mut counts = root
                    .try_lock()
                    .map_err(|error| SchemaIssue::new(SchemaIssueKind::Memory(error)))?;
                f(&mut counts.pattern)
            }
        }
    }
    /// Return the immutable limits and error policies governing this invocation.
    #[must_use]
    pub const fn policy(&self) -> SchemaPolicy {
        self.policy
    }
    /// Charge one schema visit and check the current schema depth.
    ///
    /// Returns [`SchemaIssueKind::ResourceDemand`] if the depth or cumulative node
    /// budget is exceeded. Returned issues are local to the current codec; composites
    /// add their field or index path once.
    ///
    /// # Errors
    /// Returns a depth or schema-visit budget exhaustion issue.
    pub fn visit(&self) -> Result<(), SchemaIssue> {
        if self.depth > self.policy.parse.limits.depth.get() {
            return Err(Self::demand(
                SchemaResource::Depth,
                self.policy.parse.limits.depth.get(),
                self.depth,
            ));
        }
        self.with_nodes(|nodes| {
            *nodes = nodes.checked_add(1).ok_or_else(|| {
                Self::demand(
                    SchemaResource::Steps,
                    self.policy.parse.limits.nodes.get(),
                    usize::MAX,
                )
            })?;
            if *nodes > self.policy.parse.limits.nodes.get() {
                Err(Self::demand(
                    SchemaResource::Steps,
                    self.policy.parse.limits.nodes.get(),
                    *nodes,
                ))
            } else {
                Ok(())
            }
        })
    }

    /// Create a child at the next schema depth with `segment` appended to its path.
    ///
    /// The child shares invocation counters. Depth arithmetic overflow fails here;
    /// the configured depth limit is checked when the child is visited.
    ///
    /// # Errors
    /// Returns a depth arithmetic/limit issue or selected path storage admission refusal.
    pub fn child(&self, segment: IssueSegment) -> Result<Self, SchemaIssue> {
        let depth = self.depth.checked_add(1).ok_or_else(|| {
            Self::demand(
                SchemaResource::Depth,
                self.policy.parse.limits.depth.get(),
                usize::MAX,
            )
        })?;
        let path = match &self.path {
            ContextPath::Ordinary(path) => {
                let mut path = path.clone();
                path.push(segment);
                ContextPath::Ordinary(path)
            }
            ContextPath::Prepared(path) => {
                ContextPath::Prepared(path.child(segment).map_err(|error| {
                    SchemaIssue::new(match error {
                        super::prepared_parse_context::PathError::Resource(resource) => {
                            SchemaIssueKind::LimitExceeded { resource }
                        }
                        super::prepared_parse_context::PathError::Memory(error) => {
                            SchemaIssueKind::Memory(error)
                        }
                    })
                })?)
            }
        };
        Ok(Self {
            policy: self.policy,
            counters: self.counters.clone(),
            issues: self.issues.clone(),
            depth,
            path,
        })
    }

    /// Computes the selected logical resource demand or concrete prepared scratch requirement before additional work.
    const fn demand(resource: SchemaResource, limit: usize, observed: usize) -> SchemaIssue {
        SchemaIssue::new(SchemaIssueKind::ResourceDemand {
            resource,
            limit,
            observed,
        })
    }
    /// Borrow an invocation-owned handle to the shared issue-tree budget.
    ///
    /// Clones share the same accounting state; creating a new root context starts
    /// fresh counters.
    #[must_use]
    pub fn issue_budget(&self) -> IssueBudget {
        self.issues.clone()
    }
    /// Creates a child context sharing invocation counters while incrementing schema depth and extending its immutable path.
    pub(crate) fn descend(&self) -> Result<Self, SchemaIssue> {
        let mut child = self.clone();
        child.depth = self.depth.checked_add(1).ok_or_else(|| {
            Self::demand(
                SchemaResource::Depth,
                self.policy.parse.limits.depth.get(),
                usize::MAX,
            )
        })?;
        Ok(child)
    }
    /// Charge bounded matcher demand to the shared invocation budget before running the search.
    pub(crate) fn charge_pattern(&self, demand: usize) -> Result<(), SchemaIssue> {
        self.with_pattern(|spent| {
            let observed = spent.checked_add(demand).ok_or_else(|| {
                Self::demand(
                    SchemaResource::PatternSteps,
                    self.policy.pattern_steps.get(),
                    usize::MAX,
                )
            })?;
            if observed > self.policy.pattern_steps.get() {
                return Err(Self::demand(
                    SchemaResource::PatternSteps,
                    self.policy.pattern_steps.get(),
                    observed,
                ));
            }
            *spent = observed;
            Ok(())
        })
    }

    /// Apply configured JSON bounds when `value` is a [`JsonValue`].
    ///
    /// `SharedPreparedJsonValue` uses explicitly selected prepared validation. Other
    /// representation types remain the responsibility of their explicit adapter;
    /// this method does not structurally validate arbitrary Rust values.
    ///
    /// # Errors
    /// Returns the applicable JSON representation validation issue when the value is a recognized JSON representation.
    pub fn check_representation<T: 'static>(&self, value: &T) -> Result<(), SchemaIssue> {
        if let Some(value) = (value as &dyn std::any::Any).downcast_ref::<JsonValue>() {
            self.check_json(value)?;
        } else if let Some(value) =
            (value as &dyn std::any::Any).downcast_ref::<super::SharedPreparedJsonValue>()
        {
            self.check_prepared_json(value)?;
        }
        Ok(())
    }
    /// Check an owned prepared JSON subtree using explicitly selected validation backing.
    /// No ordinary JSON tree conversion or unselected validation fallback is performed.
    ///
    /// # Errors
    /// Returns a prepared JSON validation issue or `UnsupportedRunContract` if no prepared validator is selected.
    pub fn check_prepared_json(
        &self,
        value: &super::SharedPreparedJsonValue,
    ) -> Result<(), SchemaIssue> {
        match &self.counters {
            ContextCounters::Prepared(root) => root.validation().map_or_else(
                || {
                    Err(SchemaIssue::new(SchemaIssueKind::Memory(
                        crate::memory::MemoryError::UnsupportedRunContract,
                    )))
                },
                |validation| {
                    validation.check_prepared(value.view(), self.policy, root.issue_memory())
                },
            ),
            ContextCounters::Ordinary { .. } => Err(SchemaIssue::new(SchemaIssueKind::Memory(
                crate::memory::MemoryError::UnsupportedRunContract,
            ))),
        }
    }
    /// Checks scalar string/digit limits in the active invocation without materializing a different representation.
    fn check_json_scalar(
        &self,
        value: &JsonValue,
        path: &[IssueSegment],
    ) -> Result<(), SchemaIssue> {
        let located = |resource, limit, observed| {
            let mut issue = Self::demand(resource, limit, observed);
            for segment in path.iter().rev() {
                issue = issue.at(segment.clone());
            }
            issue
        };
        match value {
            JsonValue::String(text) => {
                let count = text.chars().count();
                if count > self.policy.string_length.get() {
                    return Err(located(
                        SchemaResource::StringLength,
                        self.policy.string_length.get(),
                        count,
                    ));
                }
            }
            JsonValue::Number(number) => {
                let count = number
                    .to_string()
                    .bytes()
                    .filter(u8::is_ascii_digit)
                    .count();
                if count > self.policy.integer_digits.get() {
                    return Err(located(
                        SchemaResource::IntegerDigits,
                        self.policy.integer_digits.get(),
                        count,
                    ));
                }
            }
            JsonValue::Null | JsonValue::Bool(_) | JsonValue::Array(_) | JsonValue::Object(_) => {}
        }
        Ok(())
    }
    /// Check JSON depth, node count, collection width, Unicode length, numeric digits
    /// and encoded byte size without building an intermediate JSON string.
    ///
    /// Traversal failures retain field, index or property-name paths. These are
    /// representation checks; they do not consume the schema-visit counter or replace
    /// the codec's type and constraint validation.
    ///
    /// # Errors
    /// Returns a JSON representation/policy limit issue or a selected validation backing refusal.
    pub fn check_json(&self, value: &JsonValue) -> Result<(), SchemaIssue> {
        if let ContextCounters::Prepared(root) = &self.counters
            && let Some(validation) = root.validation()
        {
            return validation.check(value, self.policy, root.issue_memory());
        }
        let mut pending = vec![(value, 1usize, Vec::<IssueSegment>::new())];
        let mut nodes = 0usize;
        while let Some((value, depth, path)) = pending.pop() {
            nodes = nodes.checked_add(1).ok_or_else(|| {
                Self::demand(
                    SchemaResource::Steps,
                    self.policy.parse.limits.nodes.get(),
                    usize::MAX,
                )
            })?;
            let located = |resource, limit, observed| {
                let mut issue = Self::demand(resource, limit, observed);
                for segment in path.iter().rev() {
                    issue = issue.at(segment.clone());
                }
                issue
            };
            if depth > self.policy.json_depth.get() {
                return Err(located(
                    SchemaResource::JsonDepth,
                    self.policy.json_depth.get(),
                    depth,
                ));
            }
            if nodes > self.policy.parse.limits.nodes.get() {
                return Err(located(
                    SchemaResource::Steps,
                    self.policy.parse.limits.nodes.get(),
                    nodes,
                ));
            }
            match value {
                JsonValue::String(_) | JsonValue::Number(_) => {
                    self.check_json_scalar(value, &path)?;
                }
                JsonValue::Array(items) => {
                    if items.len() > self.policy.parse.limits.collection.get() {
                        return Err(located(
                            SchemaResource::Width,
                            self.policy.parse.limits.collection.get(),
                            items.len(),
                        ));
                    }
                    for (index, value) in items.iter().enumerate().rev() {
                        let mut child = path.clone();
                        child.push(IssueSegment::Index(index));
                        pending.push((value, depth.saturating_add(1), child));
                    }
                }
                JsonValue::Object(fields) => {
                    if fields.len() > self.policy.parse.limits.collection.get() {
                        return Err(located(
                            SchemaResource::Width,
                            self.policy.parse.limits.collection.get(),
                            fields.len(),
                        ));
                    }
                    for (name, value) in fields.iter().rev() {
                        let count = name.chars().count();
                        if count > self.policy.string_length.get() {
                            let mut issue = Self::demand(
                                SchemaResource::StringLength,
                                self.policy.string_length.get(),
                                count,
                            )
                            .at(IssueSegment::PropertyName(name.as_str().into()));
                            for segment in path.iter().rev() {
                                issue = issue.at(segment.clone());
                            }
                            return Err(issue);
                        }
                        let mut child = path.clone();
                        child.push(IssueSegment::Field(name.as_str().into()));
                        pending.push((value, depth.saturating_add(1), child));
                    }
                }
                JsonValue::Null | JsonValue::Bool(_) => {}
            }
        }
        // The checked writer computes bytes without allocating an intermediate JSON string.
        let mut writer = super::JsonWriter::new(super::JsonWriterPolicy {
            bytes: self.policy.parse.limits.bytes,
            depth: self.policy.json_depth,
        });
        writer.tree(value)?;
        Ok(())
    }
}

/// Prefix an issue using its invocation's selected diagnostic backing.
#[doc(hidden)]
#[must_use]
pub fn prepared_issue_at(
    context: Option<&ParseContext>,
    issue: SchemaIssue,
    segment: IssueSegment,
) -> SchemaIssue {
    match context {
        Some(ParseContext {
            counters: ContextCounters::Prepared(root),
            ..
        }) => selected_issue_at(root.issue_memory(), issue, segment),
        _ => issue.at(segment),
    }
}
/// Attach a path segment using selected diagnostic storage while preserving physical failures.
pub fn selected_issue_at(
    memory: Option<&super::PreparedIssueMemory>,
    issue: SchemaIssue,
    segment: IssueSegment,
) -> SchemaIssue {
    selected_issue_at_control(memory, issue, segment).0
}
/// Prepends the selected path segment while separately reporting prepared diagnostic backing refusal.
pub(super) fn selected_issue_at_control(
    memory: Option<&super::PreparedIssueMemory>,
    issue: SchemaIssue,
    segment: IssueSegment,
) -> (SchemaIssue, bool) {
    match memory {
        Some(memory) => match issue.try_at_prepared(segment, memory) {
            Ok(issue) => (issue, false),
            Err((error, original)) => (
                if super::prepared_json_validation::physical_cause(&original).is_some() {
                    original
                } else {
                    SchemaIssue::new(SchemaIssueKind::Memory(error))
                },
                true,
            ),
        },
        None => (
            if super::prepared_json_validation::physical_cause(&issue).is_some() {
                issue
            } else {
                SchemaIssue::new(SchemaIssueKind::Memory(
                    crate::memory::MemoryError::UnsupportedRunContract,
                ))
            },
            true,
        ),
    }
}
/// A reusable codec description with explicit limits for each directional call.
///
/// Each operation creates fresh [`ParseContext`] state. Decode uses `D`; encode
/// and owned validation use `E`. Cloning or configuring a codec does not select
/// an executor or clone its application payloads.
pub struct ConfiguredCodec<
    A: Send + 'static,
    Encoded: Send + 'static,
    D: Send + Sync + 'static,
    E: Send + Sync + 'static,
> {
    /// Retained typed child codec invoked after local admission and shape checks.
    codec: Codec<A, Encoded, D, E>,
    /// Caller-selected logical limits, field behavior, and error-accumulation policy.
    policy: SchemaPolicy,
    /// Optional selected pool producing a fresh root and path snapshot per configured invocation.
    context_pool: Option<Arc<super::PreparedParseContextPool>>,
}
impl<A: Send + 'static, Encoded: Send + 'static, D: Send + Sync + 'static, E: Send + Sync + 'static>
    ConfiguredCodec<A, Encoded, D, E>
{
    /// Select physical invocation contexts; ordinary Effect continuations remain separately allocated.
    #[must_use]
    pub fn with_context_pool(mut self, pool: Arc<super::PreparedParseContextPool>) -> Self {
        self.context_pool = Some(pool);
        self
    }
    /// Borrow the underlying immutable schema description; configuration does not rewrite it.
    #[must_use]
    pub const fn ast(&self) -> &SchemaAst {
        self.codec.ast()
    }
    /// Create a lazy decode in `D` with fresh counters, consuming `input` on its first execution.
    pub fn decode_once(&self, input: Encoded) -> Effect<A, SchemaIssue, D> {
        if let Some(pool) = &self.context_pool {
            let pool = Arc::clone(pool);
            let policy = self.policy;
            let codec = self.codec.clone();
            let prelude = effect_try_sync! { once; body: move || {
                let context = pool.try_context(policy).map_err(|error| SchemaIssue::new(SchemaIssueKind::Memory(error)))?;
                Ok((input, context))
            }, on_error: std::convert::identity, };
            return effect! { let codec = codec.clone(); let (input, context) = prelude.clone()?; codec.decode_in(input, Some(context))? };
        }
        self.codec
            .decode_in(input, Some(ParseContext::new(self.policy)))
    }
    /// Create a lazy encode in `E` with fresh counters, consuming the typed input on its first execution.
    pub fn encode_once(&self, input: A) -> Effect<Encoded, SchemaIssue, E> {
        if let Some(pool) = &self.context_pool {
            let pool = Arc::clone(pool);
            let policy = self.policy;
            let codec = self.codec.clone();
            let prelude = effect_try_sync! { once; body: move || {
                let context = pool.try_context(policy).map_err(|error| SchemaIssue::new(SchemaIssueKind::Memory(error)))?;
                Ok((input, context))
            }, on_error: std::convert::identity, };
            return effect! { let codec = codec.clone(); let (input, context) = prelude.clone()?; codec.encode_in(input, Some(context))? };
        }
        self.codec
            .encode_in(input, Some(ParseContext::new(self.policy)))
    }
    /// Create lazy owned type validation in `E` with fresh counters.
    ///
    /// Returns the validated typed value. A codec without a usable validation path
    /// returns its schema error; validation is not automatically a direct-writer witness.
    pub fn validate_once(&self, input: A) -> Effect<A, SchemaIssue, E> {
        if let Some(pool) = &self.context_pool {
            let pool = Arc::clone(pool);
            let policy = self.policy;
            let codec = self.codec.clone();
            let prelude = effect_try_sync! { once; body: move || {
                let context = pool.try_context(policy).map_err(|error| SchemaIssue::new(SchemaIssueKind::Memory(error)))?;
                Ok((input, context))
            }, on_error: std::convert::identity, };
            return effect! { let codec = codec.clone(); let (input, context) = prelude.clone()?; codec.validate_in(input, Some(context))? };
        }
        self.codec
            .validate_in(input, Some(ParseContext::new(self.policy)))
    }
}
impl<A: Send + 'static, D: Send + Sync + 'static, E: Send + Sync + 'static>
    ConfiguredCodec<A, JsonValue, D, E>
{
    /// Lazily parse JSON text and decode it in `D` with fresh state on every execution.
    ///
    /// Enforces `json_depth` while parsing, then configured representation bounds and
    /// schema constraints. Shared text can be reused; decoded values are created anew.
    pub fn parse(&self, text: impl Into<Arc<str>>) -> Effect<A, SchemaIssue, D> {
        let text = text.into();
        let policy = self.policy;
        let codec = self.codec.clone();
        let pool = self.context_pool.clone();
        let parsed = effect_try_sync! { body: move || {
            let context = match &pool { Some(pool) => pool.try_context(policy).map_err(|error| SchemaIssue::new(SchemaIssueKind::Memory(error)))?, None => ParseContext::new(policy) };
            let mut parse = policy.parse;
            parse.limits.depth = policy.json_depth;
            let value = super::internal::parser::parse_json(&text, parse).map_err(|issue| {
                if matches!(
                    issue.kind(),
                    SchemaIssueKind::LimitExceeded {
                        resource: SchemaResource::Depth
                    }
                ) {
                    let mut located = SchemaIssue::new(SchemaIssueKind::LimitExceeded {
                        resource: SchemaResource::JsonDepth,
                    });
                    for segment in issue.path().iter().rev() {
                        located = located.at(segment.clone());
                    }
                    located
                } else {
                    issue
                }
            })?;
            context.check_json(&value)?;
            Ok((value, context))
        }, };
        effect! {
            bind;
            program: parsed,
            body: move |(value, context)| codec.decode_in(value, Some(context)),
        }
    }
    /// Lazily check an owned JSON tree against configured representation bounds,
    /// then decode it in `D`. The returned effect consumes the input once.
    pub fn decode_json_once(&self, input: JsonValue) -> Effect<A, SchemaIssue, D> {
        if let Some(pool) = &self.context_pool {
            let pool = Arc::clone(pool);
            let policy = self.policy;
            let codec = self.codec.clone();
            let prelude = effect_try_sync! { once; body: move || {
                let context = pool.try_context(policy).map_err(|error| SchemaIssue::new(SchemaIssueKind::Memory(error)))?;
                context.check_json(&input)?;
                Ok((input, context))
            }, on_error: std::convert::identity, };
            return effect! { let codec = codec.clone(); let (input, context) = prelude.clone()?; codec.decode_in(input, Some(context))? };
        }
        let context = ParseContext::new(self.policy);
        let codec = self.codec.clone();
        {
            let __dsl_program = effect_try_sync! { once; body: move || {
                context.check_json(&input)?;
                Ok((input, context))
            }, on_error: std::convert::identity, };
            effect! { let codec = codec.clone(); let (input , context) = __dsl_program.clone()?; codec.decode_in(input, Some(context))? }
        }
    }
}
impl<A: Send + 'static, D: Send + Sync + 'static, E: Send + Sync + 'static>
    ConfiguredCodec<A, super::SharedPreparedJsonValue, D, E>
{
    /// Reusably parse managed JSON with a fresh selected context on each execution.
    /// Ordinary Effect continuation storage and native diagnostic allocations remain separate.
    pub fn parse_prepared(
        &self,
        parser: Arc<super::PreparedJsonParserPool>,
        text: impl Into<Arc<str>>,
    ) -> Effect<A, SchemaIssue, D> {
        let text = text.into();
        let policy = self.policy;
        let pool = self.context_pool.clone();
        let codec = self.codec.clone();
        let prelude = effect_try_sync! { body: move || {
            let pool = pool.as_ref().ok_or_else(|| SchemaIssue::new(SchemaIssueKind::Memory(crate::memory::MemoryError::UnsupportedRunContract)))?;
            let context = pool.try_json_context(policy).map_err(|error| SchemaIssue::new(SchemaIssueKind::Memory(error)))?;
            let mut parse = policy.parse; parse.limits.depth = policy.json_depth;
            let value = parser.parse(&text, parse).map_err(map_json_depth)?.share();
            context.check_prepared_json(&value)?;
            Ok((value, context))
        }, on_error: std::convert::identity, };
        effect! { let codec = codec.clone(); let (value, context) = prelude.clone()?; codec.decode_in(value, Some(context))? }
    }
}
/// Translates JSON representation depth failure into the invocation's structured resource issue.
fn map_json_depth(issue: SchemaIssue) -> SchemaIssue {
    if matches!(
        issue.kind(),
        SchemaIssueKind::LimitExceeded {
            resource: SchemaResource::Depth
        }
    ) {
        let mut located = SchemaIssue::new(SchemaIssueKind::LimitExceeded {
            resource: SchemaResource::JsonDepth,
        });
        for segment in issue.path().iter().rev() {
            located = located.at(segment.clone());
        }
        located
    } else {
        issue
    }
}
impl<A: Send + 'static, Encoded: Send + 'static, D: Send + Sync + 'static, E: Send + Sync + 'static>
    Codec<A, Encoded, D, E>
{
    /// Prepare this codec's AST under `policy.parse.limits` and return a configured description.
    ///
    /// Preparation is eager and may reject invalid or over-budget metadata. Directional
    /// callbacks remain lazy and receive fresh traversal state for each operation.
    ///
    /// # Errors
    /// Returns a schema definition or parse-limit preparation issue.
    pub fn configured(
        &self,
        policy: SchemaPolicy,
    ) -> Result<ConfiguredCodec<A, Encoded, D, E>, SchemaIssue> {
        self.ast().prepare(policy.parse.limits)?;
        Ok(ConfiguredCodec {
            codec: self.clone(),
            policy,
            context_pool: None,
        })
    }
}

/// Derive a nested parse context for the supplied issue path segment.
pub fn child(
    context: Option<&ParseContext>,
    segment: IssueSegment,
) -> Result<Option<ParseContext>, SchemaIssue> {
    context.map(|context| context.child(segment)).transpose()
}
/// Charge a nested traversal step against the active context limits.
pub fn descend(context: Option<&ParseContext>) -> Result<Option<ParseContext>, SchemaIssue> {
    context.map(ParseContext::descend).transpose()
}
/// Select the context parsing policy and effective depth limit, or use the supplied fallback.
pub fn policy(context: Option<&ParseContext>, fallback: ParsePolicy) -> ParsePolicy {
    context.map_or(fallback, |context| {
        let mut policy = context.policy().parse;
        policy.limits.depth = context.policy().json_depth;
        policy
    })
}
/// Share the context issue budget or create a fresh budget from the fallback policy.
pub fn budget(context: Option<&ParseContext>, policy: ParsePolicy) -> IssueBudget {
    context.map_or_else(
        || IssueBudget::new(policy.limits.issues),
        ParseContext::issue_budget,
    )
}
