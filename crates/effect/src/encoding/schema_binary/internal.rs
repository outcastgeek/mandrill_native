//! Private binary tags, widths, and parser mechanics.

use super::{BinaryError, BinaryLimits};
use crate::schema::{
    IssueSegment, JsonValue, PrimitiveShape, SchemaAst, SchemaIssue, SchemaIssueKind,
    SchemaResource, SchemaShape, StringLengthUnit, UnknownFields, ValueKind, value_kind,
};
use std::sync::Arc;

#[derive(Clone, Copy)]
/// Borrowed JSON view abstracting ordinary owned trees and prepared document nodes.
enum View<'a> {
    /// Use the ordinary owned JSON, vector, or diagnostic representation.
    Native(
        #[doc = "JSON value or borrowed prepared view retained for this traversal representation."]
        &'a JsonValue,
    ),
    /// Use a prepared document view, node index, or assembly while retaining its external backing.
    Managed(
        #[doc = "JSON value or borrowed prepared view retained for this traversal representation."]
        crate::schema::PreparedJsonValue<'a>,
    ),
}
/// Scalar content or collection width read without changing the source tree’s ownership.
enum ViewKind<'a> {
    /// JSON null with no scalar payload.
    Null,
    /// Borrowed or copied JSON boolean value.
    Bool(#[doc = "Boolean scalar copied from its borrowed JSON source."] bool),
    /// Borrowed numeric token preserving the source representation.
    Number(#[doc = "Borrowed or shared text retained for this value or diagnostic path."] &'a str),
    /// Borrowed UTF-8 JSON string content.
    String(#[doc = "Borrowed or shared text retained for this value or diagnostic path."] &'a str),
    /// Array width or iterator over its positional child values.
    Array(
        #[doc = "Collection width, node index, or positional path component retained by this variant."]
         usize,
    ),
    /// Object width, child iterator, or schema-field resume state.
    Object(
        #[doc = "Collection width, node index, or positional path component retained by this variant."]
         usize,
    ),
}
/// Borrowed child iterator over ordinary arrays, ordinary objects, or prepared sibling links.
enum Children<'a> {
    /// Array width or iterator over its positional child values.
    Array(
        #[doc = "JSON value or borrowed prepared view retained for this traversal representation."]
        std::slice::Iter<'a, JsonValue>,
    ),
    /// Object width, child iterator, or schema-field resume state.
    Object(
        #[doc = "Remaining borrowed children traversed without cloning their source values."]
        serde_json::map::Iter<'a>,
    ),
    /// Use a prepared document view, node index, or assembly while retaining its external backing.
    Managed(
        #[doc = "JSON value or borrowed prepared view retained for this traversal representation."]
        Option<crate::schema::PreparedJsonValue<'a>>,
    ),
    /// No child values remain because the source value is scalar.
    Empty,
}
/// Caller-selected binary traversal concurrency and physical frame count.
#[derive(Clone, Copy, Debug)]
pub struct PreparedBinaryTraversalCapacity {
    /// Concurrent admitted traversal stacks.
    pub traversals: usize,
    /// Actual control frames in each stack.
    pub frames_per_traversal: usize,
}
/// Startup-backed call-scoped binary traversal frame cells.
pub struct PreparedBinaryTraversalPool {
    /// Prepared vectors of uninitialized continuation cells, one lease per admitted traversal.
    cells: crate::memory::SlotPool<
        'static,
        crate::memory::FixedVector<'static, std::mem::MaybeUninit<ControlFrame<'static>>>,
    >,
}
/// Explicit traversal continuation replacing recursive encode, decode, and literal-comparison calls.
enum ControlFrame<'a> {
    /// Decode a schema-constrained value and charge its logical resource demand.
    DecodeShape {
        /// Shared schema definition retained until this continuation completes.
        shape: Arc<SchemaShape>,
        /// Current nesting depth checked against the explicit binary resource limit.
        depth: usize,
        /// Whether this continuation must charge a new logical value against the node budget.
        charge: bool,
    },
    /// Decode one unconstrained tagged JSON value.
    DecodeAny {
        /// Current nesting depth checked against the explicit binary resource limit.
        depth: usize,
        /// Whether this continuation must charge a new logical value against the node budget.
        charge: bool,
    },
    /// Resume schema sequence or tuple decoding after an appended child.
    DecodeSequence {
        /// Shared schema definition retained until this continuation completes.
        shape: Arc<SchemaShape>,
        /// Partially decoded parent collection retained while its child is decoded.
        parent: DecodeNode,
        /// Next array element, tuple member, or schema field to traverse.
        index: usize,
        /// Encoded or validated number of members expected in this collection.
        count: usize,
        /// Current nesting depth checked against the explicit binary resource limit.
        depth: usize,
        /// Whether positional members use distinct tuple shapes instead of one sequence element shape.
        tuple: bool,
    },
    /// Resume schema object decoding at the next field.
    DecodeObject {
        /// Shared schema definition retained until this continuation completes.
        shape: Arc<SchemaShape>,
        /// Partially decoded parent collection retained while its child is decoded.
        parent: DecodeNode,
        /// Next array element, tuple member, or schema field to traverse.
        index: usize,
        /// Current nesting depth checked against the explicit binary resource limit.
        depth: usize,
    },
    /// Resume unconstrained array or object decoding at the next member.
    DecodeAnyCollection {
        /// Partially decoded parent collection retained while its child is decoded.
        parent: DecodeNode,
        /// Next array element, tuple member, or schema field to traverse.
        index: usize,
        /// Encoded or validated number of members expected in this collection.
        count: usize,
        /// Current nesting depth checked against the explicit binary resource limit.
        depth: usize,
        /// Whether unconstrained collection members include encoded field names.
        object: bool,
    },
    /// Attach the current decoded child to its retained parent before restoring collection traversal.
    DecodeAppend {
        /// Partially decoded parent collection retained while its child is decoded.
        parent: DecodeNode,
        /// Optional borrowed-input or retained-schema field name associated with the decoded child.
        name: Option<DecodeName<'a>>,
        /// Owned field name moved into the ordinary object after child decoding succeeds.
        native_name: Option<String>,
        /// Whether append must reject a field already present in the decoded parent.
        duplicate: bool,
        /// Parent collection continuation restored after the child is appended.
        resume: DecodeResume,
    },
    /// Validate the completed node against its checked schema constraints.
    DecodeCheck {
        /// Shared schema definition retained until this continuation completes.
        shape: Arc<SchemaShape>,
    },
    /// Compare the completed node with its required schema literal.
    DecodeLiteral {
        /// Shared schema definition retained until this continuation completes.
        shape: Arc<SchemaShape>,
    },
    /// Retain a diagnostic path segment around one nested decode operation.
    DecodePath(
        #[doc = "Owned path segment retained until nested traversal completes or unwinds."]
        OwnedPath,
    ),
    /// Encode a schema-constrained source view and charge its resource demand.
    EncodeShape {
        /// Shared schema definition retained until this continuation completes.
        shape: Arc<SchemaShape>,
        /// Borrowed source value or current decoded node retained by this continuation.
        value: View<'a>,
        /// Current nesting depth checked against the explicit binary resource limit.
        depth: usize,
        /// Whether this continuation must charge a new logical value against the node budget.
        charge: bool,
    },
    /// Resume sequence or tuple encoding at the next borrowed child.
    EncodeSequence {
        /// Shared schema definition retained until this continuation completes.
        shape: Arc<SchemaShape>,
        /// Remaining collection members borrowed from the selected source representation.
        values: Children<'a>,
        /// Next array element, tuple member, or schema field to traverse.
        index: usize,
        /// Current nesting depth checked against the explicit binary resource limit.
        depth: usize,
        /// Whether positional members use distinct tuple shapes instead of one sequence element shape.
        tuple: bool,
    },
    /// Resume schema object encoding at its next field.
    EncodeObject {
        /// Shared schema definition retained until this continuation completes.
        shape: Arc<SchemaShape>,
        /// Borrowed source value or current decoded node retained by this continuation.
        value: View<'a>,
        /// Next array element, tuple member, or schema field to traverse.
        index: usize,
        /// Current nesting depth checked against the explicit binary resource limit.
        depth: usize,
    },
    /// Encode one unconstrained source value with its wire-format tag.
    EncodeAny {
        /// Borrowed source value or current decoded node retained by this continuation.
        value: View<'a>,
        /// Current nesting depth checked against the explicit binary resource limit.
        depth: usize,
        /// Whether this continuation must charge a new logical value against the node budget.
        charge: bool,
    },
    /// Resume unconstrained collection encoding with its remaining borrowed children.
    EncodeAnyChildren {
        /// Remaining collection members borrowed from the selected source representation.
        values: Children<'a>,
        /// Current nesting depth checked against the explicit binary resource limit.
        depth: usize,
        /// Whether unconstrained collection members include encoded field names.
        object: bool,
    },
    /// Retain a diagnostic path segment around one nested encode operation.
    EncodePath(
        #[doc = "Owned path segment retained until nested traversal completes or unwinds."]
        OwnedPath,
    ),
    /// Attempt the next union alternative while retaining earlier failures.
    EncodeUnionTry {
        /// Shared schema definition retained until this continuation completes.
        shape: Arc<SchemaShape>,
        /// Borrowed source value or current decoded node retained by this continuation.
        value: View<'a>,
        /// Current nesting depth checked against the explicit binary resource limit.
        depth: usize,
        /// Next union alternative index attempted after the current alternative fails.
        next: usize,
        /// Ordered failures from previously attempted union alternatives.
        failures: UnionFailures,
    },
    /// Retain output rollback position and retry state around one active union alternative.
    EncodeUnionWait {
        /// Shared schema definition retained until this continuation completes.
        shape: Arc<SchemaShape>,
        /// Borrowed source value or current decoded node retained by this continuation.
        value: View<'a>,
        /// Current nesting depth checked against the explicit binary resource limit.
        depth: usize,
        /// Next union alternative index attempted after the current alternative fails.
        next: usize,
        /// Ordered failures from previously attempted union alternatives.
        failures: UnionFailures,
        /// Output byte length restored before retrying a failed union alternative.
        start: usize,
    },
    /// Compare one source view with its required literal value.
    Compare {
        /// Borrowed source value or current decoded node retained by this continuation.
        value: View<'a>,
        /// Borrowed literal value used for exact schema comparison.
        literal: &'a JsonValue,
    },
    /// Compare the remaining positional source and literal children.
    CompareArray {
        /// Remaining collection members borrowed from the selected source representation.
        values: Children<'a>,
        /// Remaining literal members used by iterative collection comparison.
        literals: std::slice::Iter<'a, JsonValue>,
    },
    /// Compare an ordinary or managed source object against its remaining literal fields.
    CompareObject {
        /// Borrowed source value or current decoded node retained by this continuation.
        value: View<'a>,
        /// Remaining literal members used by iterative collection comparison.
        literals: serde_json::map::Iter<'a>,
    },
    /// Compare two ordinary objects using their ordered field iterators.
    CompareNativeObject {
        /// Remaining collection members borrowed from the selected source representation.
        values: serde_json::map::Iter<'a>,
        /// Remaining literal members used by iterative collection comparison.
        literals: serde_json::map::Iter<'a>,
    },
}
/// Retained path segment used to attach schema diagnostics while unwinding iterative traversal.
enum OwnedPath {
    /// Positional child index attached to a traversal failure.
    Index(
        #[doc = "Collection width, node index, or positional path component retained by this variant."]
         usize,
    ),
    /// Object-field name attached to a traversal failure.
    Field(#[doc = "Borrowed or shared text retained for this value or diagnostic path."] Arc<str>),
}
/// Collection continuation restored after a decoded child has been appended.
enum DecodeResume {
    /// Resume sequence or tuple decoding after the current child is appended.
    Sequence {
        /// Shared schema definition retained until this continuation completes.
        shape: Arc<SchemaShape>,
        /// Next array element, tuple member, or schema field to traverse.
        index: usize,
        /// Encoded or validated number of members expected in this collection.
        count: usize,
        /// Current nesting depth checked against the explicit binary resource limit.
        depth: usize,
        /// Whether positional members use distinct tuple shapes instead of one sequence element shape.
        tuple: bool,
    },
    /// Object width, child iterator, or schema-field resume state.
    Object {
        /// Shared schema definition retained until this continuation completes.
        shape: Arc<SchemaShape>,
        /// Next array element, tuple member, or schema field to traverse.
        index: usize,
        /// Current nesting depth checked against the explicit binary resource limit.
        depth: usize,
    },
    /// Resume unconstrained collection decoding after its current child is appended.
    Any {
        /// Next array element, tuple member, or schema field to traverse.
        index: usize,
        /// Encoded or validated number of members expected in this collection.
        count: usize,
        /// Current nesting depth checked against the explicit binary resource limit.
        depth: usize,
        /// Whether unconstrained collection members include encoded field names.
        object: bool,
    },
}
/// Object-field name borrowed from input or retained by the schema definition.
enum DecodeName<'a> {
    /// Field name borrowed directly from the current binary input.
    Input(#[doc = "Borrowed or shared text retained for this value or diagnostic path."] &'a str),
    /// Field name retained by the schema’s shared definition.
    Schema(#[doc = "Borrowed or shared text retained for this value or diagnostic path."] Arc<str>),
}
/// Selected ownership backing collecting failed union alternatives in their attempted order.
enum UnionFailures {
    /// Use the ordinary owned JSON, vector, or diagnostic representation.
    Native(
        #[doc = "Ordered alternative failures retained until the union succeeds or its aggregate failure is published."]
         Vec<BinaryError>,
    ),
    /// Use prepared byte, traversal, or diagnostic storage with explicit capacity admission.
    Prepared(
        #[doc = "Ordered alternative failures retained until the union succeeds or its aggregate failure is published."]
         crate::schema::PreparedJsonArrayBuilder<BinaryError>,
    ),
    /// Use the union-failure bank admitted before prepared encoding begins.
    Bank(
        #[doc = "Ordered alternative failures retained until the union succeeds or its aggregate failure is published."]
         super::bank::BankBuilder,
    ),
}
/// Fixed prepared storage containing uninitialized traversal-control cells.
type Cell = crate::memory::FixedVector<'static, std::mem::MaybeUninit<ControlFrame<'static>>>;
impl PreparedBinaryTraversalCapacity {
    /// Actual fixed region frame cells and pool metadata, excluding allocator overhead.
    ///
    /// # Errors
    /// Returns a memory error if traversal control layout or combined storage demand overflows.
    pub fn storage_bytes(self) -> Result<crate::memory::Bytes, crate::memory::MemoryError> {
        let layout = std::alloc::Layout::array::<std::mem::MaybeUninit<ControlFrame<'static>>>(
            self.frames_per_traversal,
        )
        .map_err(|_| crate::memory::MemoryError::InvalidLayout)?;
        crate::memory::SlotPool::<Cell>::storage_bytes(self.traversals)?
            .checked_add(crate::memory::Bytes::new(layout.size()).checked_mul(self.traversals)?)
    }
}
impl PreparedBinaryTraversalPool {
    /// Provision actual uninitialized cells for each caller-selected traversal.
    ///
    /// # Errors
    /// Returns a memory error if the selected region cannot prepare all traversal controls.
    pub fn prepare(
        memory: &crate::memory::PreparedMemory<'static>,
        region: crate::memory::RegionId,
        capacity: PreparedBinaryTraversalCapacity,
    ) -> Result<Self, crate::memory::MemoryError> {
        let _ = capacity.storage_bytes()?;
        let cells = memory.slots(region, capacity.traversals, |_| {
            let mut cells = crate::memory::FixedVector::prepare(
                memory.allocator(region)?,
                capacity.frames_per_traversal,
            )?;
            for _ in 0..capacity.frames_per_traversal {
                cells
                    .push(std::mem::MaybeUninit::uninit())
                    .map_err(|_| crate::memory::MemoryError::NoSlot)?;
            }
            Ok(cells)
        })?;
        Ok(Self { cells })
    }
    /// Check out a physical traversal cell vector before constructing control frames.
    pub(super) fn reserve(&self) -> Result<ReservedTraversal, crate::memory::MemoryError> {
        Ok(ReservedTraversal(self.cells.checkout()?))
    }
    /// Admit a traversal lease and initialize its empty call-scoped stack state.
    fn checkout<'input>(&self) -> Result<FrameStack<'input>, crate::memory::MemoryError> {
        Ok(self.reserve()?.into_stack())
    }
}
/// Exclusive traversal-stack lease admitted before value encoding begins.
pub(super) struct ReservedTraversal(
    #[doc = "Exclusive prepared traversal cells retained until every scoped frame is retired."]
    crate::memory::SlotLease<'static, Cell>,
);
impl ReservedTraversal {
    /// Convert the preadmitted lease into an empty stack tied to the caller’s input lifetime.
    fn into_stack<'input>(self) -> FrameStack<'input> {
        FrameStack {
            backing: StackBacking::Prepared(self.0),
            initialized: 0,
            scope: std::marker::PhantomData,
        }
    }
}
/// Ordinary growable or prepared fixed backing for lifetime-scoped traversal frames.
enum StackBacking {
    /// Use the ordinary owned JSON, vector, or diagnostic representation.
    Native(
        #[doc = "Prepared storage or scoped traversal state retained for the selected representation."]
         Vec<std::mem::MaybeUninit<ControlFrame<'static>>>,
    ),
    /// Use prepared byte, traversal, or diagnostic storage with explicit capacity admission.
    Prepared(
        #[doc = "Exclusive prepared traversal cells retained until every scoped frame is retired."]
        crate::memory::SlotLease<'static, Cell>,
    ),
}
/// Initialized-prefix stack whose private projections keep borrowed frame contents within their input scopes.
struct FrameStack<'input> {
    /// Ordinary growable or prepared fixed continuation storage retained by the stack.
    backing: StackBacking,
    /// Number of cells containing live frames that must retire before the input scope ends.
    initialized: usize,
    /// Lifetime marker preventing the input borrow from ending before its stack frames retire.
    scope: std::marker::PhantomData<&'input ()>,
}
impl<'input> FrameStack<'input> {
    /// Construct an empty ordinary stack whose capacity grows through checked vector reservation.
    const fn native() -> Self {
        Self {
            backing: StackBacking::Native(Vec::new()),
            initialized: 0,
            scope: std::marker::PhantomData,
        }
    }
    /// Select the next uninitialized cell, returning collection-reservation or `NoSlot` refusal before writing a frame.
    fn cell_for_push(
        &mut self,
    ) -> Result<&mut std::mem::MaybeUninit<ControlFrame<'static>>, BinaryError> {
        match &mut self.backing {
            StackBacking::Native(cells) => {
                if cells.len() == self.initialized {
                    cells.try_reserve(1).map_err(|_| {
                        BinaryError::Memory(crate::memory::MemoryError::CollectionReservationFailed)
                    })?;
                    cells.push(std::mem::MaybeUninit::uninit());
                }
                cells
                    .get_mut(self.initialized)
                    .ok_or(BinaryError::Memory(crate::memory::MemoryError::NoSlot))
            }
            StackBacking::Prepared(cells) => cells
                .as_mut_slice()
                .get_mut(self.initialized)
                .ok_or(BinaryError::Memory(crate::memory::MemoryError::NoSlot)),
        }
    }
    // SAFETY: callers must clear all frames of `frame`'s lifetime before it ends;
    // only an uninitialized cell is projected, with identical lifetime-only layout.
    /// Write one borrowed continuation into an uninitialized cell and advance the initialized prefix.
    ///
    /// # Safety
    /// Every frame borrowed for this lifetime must be removed or destroyed before that lifetime ends; the destination must remain an uninitialized cell.
    unsafe fn push_scoped<'frame>(
        &mut self,
        frame: ControlFrame<'frame>,
    ) -> Result<(), BinaryError> {
        let cell = self.cell_for_push()?;
        let destination = std::ptr::from_mut::<std::mem::MaybeUninit<ControlFrame<'static>>>(cell)
            .cast::<std::mem::MaybeUninit<ControlFrame<'frame>>>();
        unsafe {
            (*destination).write(frame);
        }
        self.initialized += 1;
        Ok(())
    }
    // SAFETY: the top frame was written for `frame`, and is removed before its
    // scope ends. The pre-decrement prevents duplicate drops even on unwind.
    /// Remove the top initialized frame before returning it, preventing repeated retirement if destruction unwinds.
    ///
    /// # Safety
    /// The top frame must have been initialized for the requested lifetime, and its owned borrows must remain live until it retires.
    unsafe fn pop_scoped<'frame>(&mut self) -> Option<ControlFrame<'frame>> {
        self.initialized = self.initialized.checked_sub(1)?;
        let cell = match &mut self.backing {
            StackBacking::Native(cells) => cells.get_mut(self.initialized)?,
            StackBacking::Prepared(cells) => cells.as_mut_slice().get_mut(self.initialized)?,
        };
        let source = std::ptr::from_mut::<std::mem::MaybeUninit<ControlFrame<'static>>>(cell)
            .cast::<std::mem::MaybeUninit<ControlFrame<'frame>>>();
        Some(unsafe { (*source).assume_init_read() })
    }
    // SAFETY: all frames above base belong to the same live scope. A guard
    // resumes retirement if one destructor unwinds, before this lease returns.
    /// Retire every initialized frame above the supplied base, resuming the sweep if a destructor unwinds.
    ///
    /// # Safety
    /// Every initialized frame above base must belong to the supplied live scope, and base must not exceed the initialized prefix.
    unsafe fn drain_scoped<'frame>(
        &mut self,
        base: usize,
        scope: std::marker::PhantomData<&'frame ()>,
    ) {
        while self.initialized > base {
            let Some(frame): Option<ControlFrame<'frame>> = (unsafe { self.pop_scoped() }) else {
                break;
            };
            let guard =
                std::mem::DropGuard::new((&mut *self, base, scope), |(stack, base, scope)| {
                    // SAFETY: unwinding remains within the same frame lifetime.
                    unsafe { stack.drain_scoped(base, scope) };
                });
            drop(frame);
            let _ = std::mem::DropGuard::dismiss(guard);
        }
    }
    /// Append one continuation to this scope’s initialized stack, preserving capacity refusal before publication.
    fn push(&mut self, frame: ControlFrame<'input>) -> Result<(), BinaryError> {
        // SAFETY: FrameStack drops every outer frame before its input scope ends.
        unsafe { self.push_scoped(frame) }
    }
    /// Remove this scope’s top continuation without accessing frames below an active suffix boundary.
    fn pop(&mut self) -> Option<ControlFrame<'input>> {
        // SAFETY: only outer frames are accessed without a live exclusive suffix.
        unsafe { self.pop_scoped() }
    }
    /// Borrow an exclusive stack suffix whose destructor retires only frames above the current initialized prefix.
    const fn suffix<'short>(&'short mut self) -> StackSuffix<'short, 'input> {
        let base = self.initialized;
        StackSuffix { stack: self, base }
    }
}
impl<'input> Drop for FrameStack<'input> {
    /// Retire this scope’s initialized frames or roll back uncommitted prepared output before releasing backing.
    fn drop(&mut self) {
        // SAFETY: no suffix can remain borrowed when the outer stack drops.
        unsafe { self.drain_scoped(0, std::marker::PhantomData::<&'input ()>) };
    }
}
/// Exclusive short-lived stack suffix that retires its frames before releasing the parent borrow.
struct StackSuffix<'short, 'input> {
    /// Exclusively borrowed parent traversal stack.
    stack: &'short mut FrameStack<'input>,
    /// Initialized-prefix boundary below which this suffix may not pop or destroy frames.
    base: usize,
}
impl<'short> StackSuffix<'short, '_> {
    /// Return the current byte count or number of frames owned by this suffix.
    const fn len(&self) -> usize {
        self.stack.initialized - self.base
    }
    /// Append one continuation to this scope’s initialized stack, preserving capacity refusal before publication.
    fn push(&mut self, frame: ControlFrame<'short>) -> Result<(), BinaryError> {
        // SAFETY: the suffix exclusively borrows its parent and clears its frames on Drop.
        unsafe { self.stack.push_scoped(frame) }
    }
    /// Remove this scope’s top continuation without accessing frames below an active suffix boundary.
    fn pop(&mut self) -> Option<ControlFrame<'short>> {
        if self.stack.initialized == self.base {
            return None;
        }
        // SAFETY: this suffix owns every frame above its saved base.
        unsafe { self.stack.pop_scoped() }
    }
}
impl<'short> Drop for StackSuffix<'short, '_> {
    /// Retire this scope’s initialized frames or roll back uncommitted prepared output before releasing backing.
    fn drop(&mut self) {
        // SAFETY: every cell above base was initialized for this suffix.
        unsafe {
            self.stack
                .drain_scoped(self.base, std::marker::PhantomData::<&'short ()>);
        };
    }
}

impl<'a> Iterator for Children<'a> {
    /// Optional object-field name paired with the borrowed child value view.
    type Item = (Option<&'a str>, View<'a>);
    /// Advance the selected ordinary iterator or prepared sibling link and return one named or positional child.
    fn next(&mut self) -> Option<Self::Item> {
        match self {
            Self::Array(items) => items.next().map(|value| (None, View::Native(value))),
            Self::Object(items) => items
                .next()
                .map(|(name, value)| (Some(name.as_str()), View::Native(value))),
            Self::Managed(current) => {
                let value = current.take()?;
                *current = value.next_sibling();
                Some((value.property_name(), View::Managed(value)))
            }
            Self::Empty => None,
        }
    }
}
impl<'a> View<'a> {
    /// Select an iterator over the borrowed value’s children, returning an empty iterator for scalars.
    fn children(self) -> Children<'a> {
        match self {
            Self::Native(JsonValue::Array(items)) => Children::Array(items.iter()),
            Self::Native(JsonValue::Object(items)) => Children::Object(items.iter()),
            Self::Managed(value) => Children::Managed(value.first_child()),
            Self::Native(_) => Children::Empty,
        }
    }
    /// Read scalar content or collection width, rejecting malformed prepared document metadata.
    fn kind(self) -> Result<ViewKind<'a>, BinaryError> {
        use crate::schema::PreparedJsonKind as K;
        Ok(match self {
            Self::Native(JsonValue::Null) => ViewKind::Null,
            Self::Native(JsonValue::Bool(value)) => ViewKind::Bool(*value),
            Self::Native(JsonValue::Number(value)) => ViewKind::Number(value.as_str()),
            Self::Native(JsonValue::String(value)) => ViewKind::String(value),
            Self::Native(JsonValue::Array(value)) => ViewKind::Array(value.len()),
            Self::Native(JsonValue::Object(value)) => ViewKind::Object(value.len()),
            Self::Managed(value) => match value
                .kind()
                .ok_or_else(|| issue(SchemaIssueKind::InvalidDefinition))?
            {
                K::Null => ViewKind::Null,
                K::Bool(v) => ViewKind::Bool(v),
                K::Number => ViewKind::Number(
                    value
                        .number_token()
                        .ok_or_else(|| issue(SchemaIssueKind::InvalidDefinition))?,
                ),
                K::String => ViewKind::String(
                    value
                        .as_str()
                        .ok_or_else(|| issue(SchemaIssueKind::InvalidDefinition))?,
                ),
                K::Array => ViewKind::Array(value.len()),
                K::Object => ViewKind::Object(value.len()),
            },
        })
    }
    /// Borrow the child with this object-field name without allocating or moving the source value.
    fn get(self, name: &str) -> Option<Self> {
        match self {
            Self::Native(JsonValue::Object(v)) => v.get(name).map(Self::Native),
            Self::Managed(v) => v.get(name).map(Self::Managed),
            Self::Native(_) => None,
        }
    }
    /// Interpret the borrowed number as a signed integer using its native or managed numeric representation.
    fn as_i64(self) -> Option<i64> {
        match self {
            Self::Native(value) => value.as_i64(),
            Self::Managed(value) => {
                crate::schema::managed_number::ManagedNumber::parse(value.number_token()?)?.as_i64()
            }
        }
    }
    /// Interpret the borrowed number as an unsigned integer using its native or managed numeric representation.
    fn as_u64(self) -> Option<u64> {
        match self {
            Self::Native(value) => value.as_u64(),
            Self::Managed(value) => {
                crate::schema::managed_number::ManagedNumber::parse(value.number_token()?)?.as_u64()
            }
        }
    }
    /// Borrow UTF-8 text only when the selected value is a string.
    fn as_str(self) -> Option<&'a str> {
        if let ViewKind::String(value) = self.kind().ok()? {
            Some(value)
        } else {
            None
        }
    }
    /// Resolve the schema value-kind used in mismatch diagnostics for the selected representation.
    fn actual(self) -> Result<ValueKind, BinaryError> {
        match self {
            Self::Native(value) => Ok(value_kind(value)),
            Self::Managed(value) => {
                crate::schema::prepared_view_kind(value).map_err(BinaryError::Schema)
            }
        }
    }
}
/// Build a typed mismatch diagnostic while preserving errors from malformed prepared values.
fn view_mismatch(expected: ValueKind, actual: View<'_>) -> BinaryError {
    match actual.actual() {
        Ok(actual) => issue(SchemaIssueKind::TypeMismatch { expected, actual }),
        Err(error) => error,
    }
}
/// Compare one value against a literal and schedule collection continuations on the scoped stack.
fn compare_value_frame<'a>(
    value: View<'a>,
    literal: &'a JsonValue,
    stack: &mut StackSuffix<'a, '_>,
) -> Result<bool, BinaryError> {
    match (value.kind()?, literal) {
        (ViewKind::Null, JsonValue::Null) => {}
        (ViewKind::Bool(a), JsonValue::Bool(b)) if a == *b => {}
        (ViewKind::String(a), JsonValue::String(b)) if a == b => {}
        (ViewKind::Number(a), JsonValue::Number(b)) => {
            let equal = match value {
                View::Native(_) => a == b.as_str(),
                View::Managed(_) => normalized_equals(a, b.as_str())?,
            };
            if !equal {
                return Ok(false);
            }
        }
        (ViewKind::Array(count), JsonValue::Array(items)) if count == items.len() => {
            stack.push(ControlFrame::CompareArray {
                values: value.children(),
                literals: items.iter(),
            })?;
        }
        (ViewKind::Object(count), JsonValue::Object(items)) if count == items.len() => {
            match value {
                View::Native(JsonValue::Object(values)) => {
                    stack.push(ControlFrame::CompareNativeObject {
                        values: values.iter(),
                        literals: items.iter(),
                    })?;
                }
                View::Managed(_) => stack.push(ControlFrame::CompareObject {
                    value,
                    literals: items.iter(),
                })?,
                View::Native(_) => return Err(issue(SchemaIssueKind::InvalidDefinition)),
            }
        }
        _ => return Ok(false),
    }
    Ok(true)
}

/// Compare nested values iteratively using only this exclusive stack suffix.
fn equals_literal_scoped<'a>(
    value: View<'a>,
    literal: &'a JsonValue,
    stack: &mut StackSuffix<'a, '_>,
) -> Result<bool, BinaryError> {
    let initial = stack.len();
    stack.push(ControlFrame::Compare { value, literal })?;
    while stack.len() > initial {
        let Some(frame) = stack.pop() else {
            return Err(issue(SchemaIssueKind::InvalidDefinition));
        };
        match frame {
            ControlFrame::Compare { value, literal } => {
                if !compare_value_frame(value, literal, stack)? {
                    while stack.len() > initial {
                        drop(stack.pop());
                    }
                    return Ok(false);
                }
            }
            ControlFrame::CompareArray {
                mut values,
                mut literals,
            } => match (values.next(), literals.next()) {
                (None, None) => {}
                (Some((_, value)), Some(literal)) => {
                    stack.push(ControlFrame::CompareArray { values, literals })?;
                    stack.push(ControlFrame::Compare { value, literal })?;
                }
                _ => return Err(issue(SchemaIssueKind::InvalidDefinition)),
            },
            ControlFrame::CompareObject {
                value,
                mut literals,
            } => {
                if let Some((name, literal)) = literals.next() {
                    let Some(child) = value.get(name) else {
                        while stack.len() > initial {
                            drop(stack.pop());
                        }
                        return Ok(false);
                    };
                    stack.push(ControlFrame::CompareObject { value, literals })?;
                    stack.push(ControlFrame::Compare {
                        value: child,
                        literal,
                    })?;
                }
            }
            ControlFrame::CompareNativeObject {
                mut values,
                mut literals,
            } => match (values.next(), literals.next()) {
                (None, None) => {}
                (Some((left_name, value)), Some((right_name, literal)))
                    if left_name == right_name =>
                {
                    stack.push(ControlFrame::CompareNativeObject { values, literals })?;
                    stack.push(ControlFrame::Compare {
                        value: View::Native(value),
                        literal,
                    })?;
                }
                (Some(_), Some(_)) => {
                    while stack.len() > initial {
                        drop(stack.pop());
                    }
                    return Ok(false);
                }
                _ => return Err(issue(SchemaIssueKind::InvalidDefinition)),
            },
            ControlFrame::DecodeShape { .. }
            | ControlFrame::DecodeAny { .. }
            | ControlFrame::DecodeSequence { .. }
            | ControlFrame::DecodeObject { .. }
            | ControlFrame::DecodeAnyCollection { .. }
            | ControlFrame::DecodeAppend { .. }
            | ControlFrame::DecodeCheck { .. }
            | ControlFrame::DecodeLiteral { .. }
            | ControlFrame::DecodePath(_)
            | ControlFrame::EncodeShape { .. }
            | ControlFrame::EncodeSequence { .. }
            | ControlFrame::EncodeObject { .. }
            | ControlFrame::EncodeAny { .. }
            | ControlFrame::EncodeAnyChildren { .. }
            | ControlFrame::EncodePath(_)
            | ControlFrame::EncodeUnionTry { .. }
            | ControlFrame::EncodeUnionWait { .. } => {
                return Err(issue(SchemaIssueKind::InvalidDefinition));
            }
        }
    }
    Ok(true)
}

/// Compare managed number tokens with the canonical finite-float text representation.
fn normalized_equals(token: &str, expected: &str) -> Result<bool, BinaryError> {
    let number = crate::schema::managed_number::ManagedNumber::parse(token)
        .ok_or(BinaryError::InvalidNumber)?;
    let (a, b, c, d) = number.pieces();
    Ok(a.bytes()
        .chain(b.bytes())
        .chain(c.bytes())
        .chain(d.bytes())
        .eq(expected.bytes()))
}

// Format-1 discriminants. They are wire definitions, not tunable policy.
/// Format-1 wire discriminant for absent. This value is part of the binary representation.
const ABSENT: u8 = 0;
/// Format-1 wire discriminant for present. This value is part of the binary representation.
const PRESENT: u8 = 1;
/// Format-1 wire discriminant for false. This value is part of the binary representation.
const FALSE: u8 = 0;
/// Format-1 wire discriminant for true. This value is part of the binary representation.
const TRUE: u8 = 1;
/// Format-1 wire discriminant for signed. This value is part of the binary representation.
const SIGNED: u8 = 0;
/// Format-1 wire discriminant for unsigned. This value is part of the binary representation.
const UNSIGNED: u8 = 1;
/// Format-1 wire discriminant for float. This value is part of the binary representation.
const FLOAT: u8 = 2;
/// Format-1 wire discriminant for any null. This value is part of the binary representation.
const ANY_NULL: u8 = 0;
/// Format-1 wire discriminant for any false. This value is part of the binary representation.
const ANY_FALSE: u8 = 1;
/// Format-1 wire discriminant for any true. This value is part of the binary representation.
const ANY_TRUE: u8 = 2;
/// Format-1 wire discriminant for any signed. This value is part of the binary representation.
const ANY_SIGNED: u8 = 3;
/// Format-1 wire discriminant for any unsigned. This value is part of the binary representation.
const ANY_UNSIGNED: u8 = 4;
/// Format-1 wire discriminant for any float. This value is part of the binary representation.
const ANY_FLOAT: u8 = 5;
/// Format-1 wire discriminant for any string. This value is part of the binary representation.
const ANY_STRING: u8 = 6;
/// Format-1 wire discriminant for any array. This value is part of the binary representation.
const ANY_ARRAY: u8 = 7;
/// Format-1 wire discriminant for any object. This value is part of the binary representation.
const ANY_OBJECT: u8 = 8;

///
/// # Parameters
/// - `kind` (`SchemaIssueKind`): The kind supplied to this operation.
///
/// # Returns
/// Type: `BinaryError`.
/// Returns `BinaryError`.
const fn issue(kind: SchemaIssueKind) -> BinaryError {
    BinaryError::Schema(SchemaIssue::new(kind))
}

///
/// # Parameters
/// - `error` (`BinaryError`): Expected or provider error preserved in the returned outcome.
/// - `segment` (`IssueSegment`): The segment supplied to this operation.
///
/// # Returns
/// Type: `BinaryError`.
/// Returns `BinaryError`.
#[derive(Clone, Copy)]
enum Diagnostics<'a> {
    /// Use the ordinary owned JSON, vector, or diagnostic representation.
    Native,
    /// Use prepared byte, traversal, or diagnostic storage with explicit capacity admission.
    Prepared(
        #[doc = "Prepared storage or scoped traversal state retained for the selected representation."]
         Option<&'a crate::schema::PreparedIssueMemory>,
    ),
}
/// Borrowed diagnostic path segment converted using the selected ordinary or prepared issue storage.
enum BinaryPath<'a> {
    /// Positional child index attached to a traversal failure.
    Index(
        #[doc = "Collection width, node index, or positional path component retained by this variant."]
         usize,
    ),
    /// Object-field name attached to a traversal failure.
    Field(#[doc = "Borrowed or shared text retained for this value or diagnostic path."] &'a str),
}
/// Attach a path segment using selected diagnostic backing, preserving an existing physical failure if diagnostic retention also fails.
fn at(error: BinaryError, path: BinaryPath<'_>, diagnostics: Diagnostics<'_>) -> BinaryError {
    let BinaryError::Schema(issue) = error else {
        return error;
    };
    let segment = match (diagnostics, path) {
        (_, BinaryPath::Index(index)) => IssueSegment::Index(index),
        (Diagnostics::Native, BinaryPath::Field(name)) => IssueSegment::Field(Arc::from(name)),
        (Diagnostics::Prepared(memory), BinaryPath::Field(name)) => {
            match crate::schema::format_diagnostic_text(memory, format_args!("{name}")) {
                Ok(name) => IssueSegment::PreparedField(name),
                Err(error) => {
                    return if crate::schema::physical_cause(&issue).is_some() {
                        BinaryError::Schema(issue)
                    } else {
                        backing_error(error)
                    };
                }
            }
        }
    };
    match diagnostics {
        Diagnostics::Native => BinaryError::Schema(issue.at(segment)),
        Diagnostics::Prepared(memory) => {
            backing_error(crate::schema::selected_issue_at(memory, issue, segment))
        }
    }
}
/// Build unknown-field diagnostics using ordinary shared text or prepared diagnostic backing.
fn unknown_field(name: &str, diagnostics: Diagnostics<'_>) -> BinaryError {
    match diagnostics {
        Diagnostics::Native => issue(SchemaIssueKind::UnknownField(Arc::from(name))),
        Diagnostics::Prepared(memory) => {
            backing_error(crate::schema::prepared_unknown_field(None, memory, name))
        }
    }
}

///
/// # Parameters
/// - `depth` (`usize`): Nesting depth used to enforce a parser or schema bound.
///
/// # Returns
/// Type: `Result<usize, BinaryError>`.
fn child_depth(depth: usize) -> Result<usize, BinaryError> {
    depth
        .checked_add(1)
        .ok_or(BinaryError::LimitExceeded(SchemaResource::Depth))
}

///
/// # Parameters
/// - `value` (`&JsonValue`): Value read, transformed, encoded, or stored by this operation.
/// - `expected` (`ValueKind`): Value or revision required for the proposed state transition.
///
/// # Returns
/// Type: `Result<(u8, [u8; 8]), BinaryError>`.
fn number_parts(value: View<'_>, expected: ValueKind) -> Result<(u8, [u8; 8]), BinaryError> {
    let ViewKind::Number(token) = value.kind()? else {
        return Err(view_mismatch(expected, value));
    };
    if let Some(signed) = value.as_i64() {
        Ok((SIGNED, signed.to_be_bytes()))
    } else if let Some(unsigned) = value.as_u64() {
        Ok((UNSIGNED, unsigned.to_be_bytes()))
    } else if let Some(float) = match value {
        View::Native(v) => v.as_f64(),
        View::Managed(_) => crate::schema::managed_number::ManagedNumber::parse(token)
            .and_then(crate::schema::managed_number::ManagedNumber::as_f64),
    }
    .filter(|value| value.is_finite())
    {
        // Pinned zmij 1.0.23 bounds finite-f64 formatting to 24 bytes.
        let mut storage = [0u8; 24];
        let used = {
            let mut remaining = storage.as_mut_slice();
            serde_json::to_writer(&mut remaining, &float)
                .map_err(|_| BinaryError::InvalidNumber)?;
            24 - remaining.len()
        };
        let expected = std::str::from_utf8(storage.get(..used).ok_or(BinaryError::InvalidNumber)?)
            .map_err(|_| BinaryError::InvalidNumber)?;
        let equal = match value {
            View::Native(_) => token == expected,
            View::Managed(_) => normalized_equals(token, expected)?,
        };
        if !equal {
            return Err(BinaryError::InvalidNumber);
        }
        Ok((FLOAT, float.to_be_bytes()))
    } else {
        Err(issue(SchemaIssueKind::NonFinite))
    }
}

#[derive(Clone, Copy)]
/// Explicit resource bounds for encoding schema binary internal.
struct Budget {
    /// Explicit byte, node, step, collection-width, and depth bounds for this traversal.
    limits: BinaryLimits,
    /// Number of logical values already charged against the node limit.
    nodes: usize,
    /// Number of traversal operations already charged against the step limit.
    steps: usize,
}

impl Budget {
    ///
    /// # Parameters
    /// - `depth` (`usize`): Nesting depth used to enforce a parser or schema bound.
    ///
    /// # Returns
    /// Type: `Result<(), BinaryError>`.
    fn value(&mut self, depth: usize) -> Result<(), BinaryError> {
        if depth > self.limits.depth.get() {
            return Err(BinaryError::LimitExceeded(SchemaResource::Depth));
        }
        self.nodes = self
            .nodes
            .checked_add(1)
            .ok_or(BinaryError::LengthOverflow)?;
        if self.nodes > self.limits.nodes.get() {
            return Err(BinaryError::LimitExceeded(SchemaResource::Steps));
        }
        Ok(())
    }

    ///
    /// # Returns
    /// Type: `Result<(), BinaryError>`.
    fn step(&mut self) -> Result<(), BinaryError> {
        self.steps = self
            .steps
            .checked_add(1)
            .ok_or(BinaryError::LengthOverflow)?;
        if self.steps > self.limits.steps.get() {
            return Err(BinaryError::LimitExceeded(SchemaResource::Steps));
        }
        Ok(())
    }

    ///
    /// # Parameters
    /// - `count` (`usize`): Caller-selected number of iterations, values, or permits.
    ///
    /// # Returns
    /// Type: `Result<(), BinaryError>`.
    const fn collection(&self, count: usize) -> Result<(), BinaryError> {
        if count > self.limits.collection.get() {
            Err(BinaryError::LimitExceeded(SchemaResource::Width))
        } else {
            Ok(())
        }
    }
}

/// Typed output used by encoding schema binary internal.
enum Destination<'a, 'b> {
    /// Use the ordinary owned JSON, vector, or diagnostic representation.
    Native(
        #[doc = "Prepared storage or scoped traversal state retained for the selected representation."]
         &'a mut Vec<u8>,
    ),
    /// Use prepared byte, traversal, or diagnostic storage with explicit capacity admission.
    Prepared(
        #[doc = "Prepared storage or scoped traversal state retained for the selected representation."]
         &'a mut crate::memory::Buffer<'b>,
    ),
}
/// Transactional binary writer retaining its initial byte length, traversal budget, and diagnostic backing.
pub(super) struct Output<'a, 'b> {
    /// Selected ordinary or prepared destination receiving encoded binary bytes.
    bytes: Destination<'a, 'b>,
    /// Mutable resource accounting retained for this encode or decode traversal.
    budget: Budget,
    /// Destination byte length restored if this prepared transaction does not commit.
    initial: usize,
    /// Optional prepared arrays retaining failed union alternative diagnostics.
    errors: Option<&'a crate::schema::PreparedJsonArrayPool<BinaryError>>,
    /// Optional preadmitted union-failure bank shared with the prepared codec operation.
    bank: Option<&'a super::bank::Bank>,
    /// Selected ordinary or prepared backing used to attach schema diagnostic paths.
    diagnostics: Diagnostics<'a>,
    /// Optional prepared traversal pool required by the managed route.
    traversal: Option<&'a PreparedBinaryTraversalPool>,
    /// Whether completed output must survive this transaction guard’s destruction.
    committed: bool,
}

impl<'a, 'b> Output<'a, 'b> {
    /// # Parameters
    /// - `limits` (`BinaryLimits`): Explicit resource bounds enforced while processing this input.
    ///
    /// # Returns
    /// Type: `Self`.
    pub(super) const fn new(limits: BinaryLimits, bytes: &'a mut Vec<u8>) -> Self {
        Self {
            bytes: Destination::Native(bytes),
            budget: Budget {
                limits,
                nodes: 0,
                steps: 0,
            },
            initial: 0,
            errors: None,
            bank: None,
            diagnostics: Diagnostics::Native,
            traversal: None,
            committed: false,
        }
    }
    /// Begin a prepared-output transaction retaining initial length and explicit error, issue, and traversal storage.
    pub(super) const fn prepared(
        limits: BinaryLimits,
        bytes: &'a mut crate::memory::Buffer<'b>,
        errors: &'a crate::schema::PreparedJsonArrayPool<BinaryError>,
        issues: Option<&'a crate::schema::PreparedIssueMemory>,
        traversal: Option<&'a PreparedBinaryTraversalPool>,
    ) -> Self {
        let initial = bytes.len();
        Self {
            bytes: Destination::Prepared(bytes),
            budget: Budget {
                limits,
                nodes: 0,
                steps: 0,
            },
            initial,
            errors: Some(errors),
            bank: None,
            diagnostics: Diagnostics::Prepared(issues),
            traversal,
            committed: false,
        }
    }
    /// Attach the already admitted union-failure bank to this encoding transaction.
    pub(super) const fn with_bank(mut self, bank: &'a super::bank::Bank) -> Self {
        self.bank = Some(bank);
        self
    }
    /// Return the current byte count or number of frames owned by this suffix.
    const fn len(&self) -> usize {
        match &self.bytes {
            Destination::Native(bytes) => bytes.len(),
            Destination::Prepared(bytes) => bytes.len(),
        }
    }
    /// Roll output back to the supplied byte length for failed union attempts or uncommitted transactions.
    fn truncate(&mut self, len: usize) {
        match &mut self.bytes {
            Destination::Native(bytes) => bytes.truncate(len),
            Destination::Prepared(bytes) => bytes.truncate(len),
        }
    }
    /// Keep this transaction’s completed bytes when the output guard is dropped.
    pub(super) const fn commit(&mut self) {
        self.committed = true;
    }

    ///
    /// # Parameters
    /// - `bytes` (`&[u8]`): Encoded bytes to validate, decode, write, or transfer.
    ///
    /// # Returns
    /// Type: `Result<(), BinaryError>`.
    fn raw(&mut self, bytes: &[u8]) -> Result<(), BinaryError> {
        let next = self
            .len()
            .saturating_sub(self.initial)
            .checked_add(bytes.len())
            .ok_or(BinaryError::LengthOverflow)?;
        if next > self.budget.limits.bytes.get() {
            return Err(BinaryError::LimitExceeded(SchemaResource::Bytes));
        }
        match &mut self.bytes {
            Destination::Native(output) => output.extend_from_slice(bytes),
            Destination::Prepared(output) => output
                .extend_from_slice(bytes)
                .map_err(BinaryError::Memory)?,
        }
        Ok(())
    }

    /// # Parameters
    /// - `byte` (`u8`): The byte supplied to this operation.
    ///
    /// # Returns
    /// Type: `Result<(), BinaryError>`.
    pub(super) fn byte(&mut self, byte: u8) -> Result<(), BinaryError> {
        self.raw(&[byte])
    }

    /// # Parameters
    /// - `value` (`u64`): Value read, transformed, encoded, or stored by this operation.
    ///
    /// # Returns
    /// Type: `Result<(), BinaryError>`.
    pub(super) fn u64(&mut self, value: u64) -> Result<(), BinaryError> {
        self.raw(&value.to_be_bytes())
    }

    ///
    /// # Parameters
    /// - `length` (`usize`): The length supplied to this operation.
    ///
    /// # Returns
    /// Type: `Result<(), BinaryError>`.
    fn length(&mut self, length: usize) -> Result<(), BinaryError> {
        self.u64(u64::try_from(length).map_err(|_| BinaryError::LengthOverflow)?)
    }

    /// # Parameters
    /// - `text` (`&str`): Input text parsed or emitted by this operation.
    ///
    /// # Returns
    /// Type: `Result<(), BinaryError>`.
    pub(super) fn text(&mut self, text: &str) -> Result<(), BinaryError> {
        self.length(text.len())?;
        self.raw(text.as_bytes())
    }

    /// # Parameters
    /// - `ast` (`&SchemaAst`): Representation tree used for schema inspection or export.
    /// - `value` (`&JsonValue`): Value read, transformed, encoded, or stored by this operation.
    /// - `depth` (`usize`): Nesting depth used to enforce a parser or schema bound.
    ///
    /// # Returns
    /// Type: `Result<(), BinaryError>`.
    pub(super) fn value(
        &mut self,
        ast: &SchemaAst,
        value: &JsonValue,
        depth: usize,
    ) -> Result<(), BinaryError> {
        self.value_view(ast, View::Native(value), depth)
    }
    /// Encode a managed JSON view through the selected schema and prepared traversal backing.
    pub(super) fn prepared_value(
        &mut self,
        ast: &SchemaAst,
        value: crate::schema::PreparedJsonValue<'_>,
        depth: usize,
    ) -> Result<(), BinaryError> {
        self.value_view(ast, View::Managed(value), depth)
    }
    /// Encode a managed JSON view using the traversal stack admitted before upstream codec work.
    pub(super) fn prepared_value_reserved(
        &mut self,
        ast: &SchemaAst,
        value: crate::schema::PreparedJsonValue<'_>,
        depth: usize,
        reserved: ReservedTraversal,
    ) -> Result<(), BinaryError> {
        let mut stack = reserved.into_stack();
        self.value_view_with_stack(ast, View::Managed(value), depth, &mut stack)
    }
    /// Select the ordinary or prepared traversal stack before entering iterative schema encoding.
    fn value_view(
        &mut self,
        ast: &SchemaAst,
        value: View<'_>,
        depth: usize,
    ) -> Result<(), BinaryError> {
        let mut stack = match self.diagnostics {
            Diagnostics::Native => FrameStack::native(),
            Diagnostics::Prepared(_) => self
                .traversal
                .ok_or(BinaryError::Memory(
                    crate::memory::MemoryError::UnsupportedRunContract,
                ))?
                .checkout()
                .map_err(BinaryError::Memory)?,
        };
        self.value_view_with_stack(ast, value, depth, &mut stack)
    }
    /// Roll back failed-alternative bytes and retain its error before retrying, while making limit and prepared-memory failures terminal.
    fn recover_union_failure<'input>(
        &mut self,
        frame: ControlFrame<'input>,
        error: BinaryError,
        stack: &mut FrameStack<'input>,
        failure: &mut Option<BinaryError>,
    ) -> Result<(), BinaryError> {
        let ControlFrame::EncodeUnionWait {
            shape,
            value,
            depth,
            next,
            mut failures,
            start,
        } = frame
        else {
            return Err(issue(SchemaIssueKind::InvalidDefinition));
        };
        if matches!(error, BinaryError::LimitExceeded(_))
            || ((self.errors.is_some() || self.bank.is_some())
                && matches!(error, BinaryError::Memory(_)))
        {
            *failure = Some(error);
            return Ok(());
        }
        self.truncate(start);
        let retained = match &mut failures {
            UnionFailures::Native(values) => values
                .try_reserve(1)
                .map_err(|_| {
                    BinaryError::Memory(crate::memory::MemoryError::CollectionReservationFailed)
                })
                .map(|()| values.push(error)),
            UnionFailures::Prepared(values) => values
                .try_push(error)
                .map_err(|_| BinaryError::Memory(crate::memory::MemoryError::NoSlot)),
            UnionFailures::Bank(values) => values
                .try_push(error)
                .map_err(|_| BinaryError::Memory(crate::memory::MemoryError::NoSlot)),
        };
        if let Err(error) = retained {
            *failure = Some(error);
            return Ok(());
        }
        let SchemaShape::Union(values) = shape.as_ref() else {
            return Err(issue(SchemaIssueKind::InvalidDefinition));
        };
        let count = values.len();
        if next == count {
            *failure = Some(match failures {
                UnionFailures::Native(values) => BinaryError::NoUnionVariant(values),
                UnionFailures::Prepared(values) => {
                    BinaryError::PreparedNoUnionVariant(values.publish())
                }
                UnionFailures::Bank(values) => match values.publish() {
                    Ok(values) => BinaryError::PreparedNoUnionVariant(values),
                    Err(error) => BinaryError::Memory(error),
                },
            });
        } else if let Err(error) = stack.push(ControlFrame::EncodeUnionTry {
            shape,
            value,
            depth,
            next,
            failures,
        }) {
            *failure = Some(error);
        }
        Ok(())
    }

    /// Attach path context or recover a union alternative while unwinding failed encoding continuations.
    fn encode_unwind_frame<'input>(
        &mut self,
        frame: ControlFrame<'input>,
        mut error: BinaryError,
        stack: &mut FrameStack<'input>,
        failure: &mut Option<BinaryError>,
    ) -> Result<(), BinaryError> {
        match frame {
            ControlFrame::EncodePath(path) => {
                error = match path {
                    OwnedPath::Index(index) => {
                        at(error, BinaryPath::Index(index), self.diagnostics)
                    }
                    OwnedPath::Field(name) => at(error, BinaryPath::Field(&name), self.diagnostics),
                };
                *failure = Some(error);
            }
            frame @ ControlFrame::EncodeUnionWait { .. } => {
                self.recover_union_failure(frame, error, stack, failure)?;
            }
            ControlFrame::DecodeShape { .. }
            | ControlFrame::DecodeAny { .. }
            | ControlFrame::DecodeSequence { .. }
            | ControlFrame::DecodeObject { .. }
            | ControlFrame::DecodeAnyCollection { .. }
            | ControlFrame::DecodeAppend { .. }
            | ControlFrame::DecodeCheck { .. }
            | ControlFrame::DecodeLiteral { .. }
            | ControlFrame::DecodePath(_)
            | ControlFrame::EncodeShape { .. }
            | ControlFrame::EncodeSequence { .. }
            | ControlFrame::EncodeObject { .. }
            | ControlFrame::EncodeAny { .. }
            | ControlFrame::EncodeAnyChildren { .. }
            | ControlFrame::EncodeUnionTry { .. }
            | ControlFrame::Compare { .. }
            | ControlFrame::CompareArray { .. }
            | ControlFrame::CompareObject { .. }
            | ControlFrame::CompareNativeObject { .. } => *failure = Some(error),
        }
        Ok(())
    }

    /// Dispatch one encode continuation, rejecting decode or comparison frames in the encoding lane.
    fn encode_frame<'input>(
        &mut self,
        frame: ControlFrame<'input>,
        stack: &mut FrameStack<'input>,
    ) -> Result<(), BinaryError> {
        match frame {
            frame @ ControlFrame::EncodeShape { .. } => self.encode_shape_frame(frame, stack),
            frame @ ControlFrame::EncodeSequence { .. } => {
                Self::encode_sequence_frame(frame, stack)
            }
            frame @ ControlFrame::EncodeObject { .. } => self.encode_object_frame(frame, stack),
            ControlFrame::EncodeAny {
                value,
                depth,
                charge,
            } => self.encode_any_frame(value, depth, charge, stack),
            frame @ ControlFrame::EncodeAnyChildren { .. } => {
                self.encode_any_children_frame(frame, stack)
            }
            frame @ ControlFrame::EncodeUnionTry { .. } => {
                self.encode_union_try_frame(frame, stack)
            }
            ControlFrame::EncodePath(_) | ControlFrame::EncodeUnionWait { .. } => Ok(()),
            ControlFrame::DecodeShape { .. }
            | ControlFrame::DecodeAny { .. }
            | ControlFrame::DecodeSequence { .. }
            | ControlFrame::DecodeObject { .. }
            | ControlFrame::DecodeAnyCollection { .. }
            | ControlFrame::DecodeAppend { .. }
            | ControlFrame::DecodeCheck { .. }
            | ControlFrame::DecodeLiteral { .. }
            | ControlFrame::DecodePath(_)
            | ControlFrame::Compare { .. }
            | ControlFrame::CompareArray { .. }
            | ControlFrame::CompareObject { .. }
            | ControlFrame::CompareNativeObject { .. } => {
                Err(issue(SchemaIssueKind::InvalidDefinition))
            }
        }
    }

    /// Validate collection type and width before writing its length and scheduling element traversal.
    fn encode_collection_shape<'input>(
        &mut self,
        shape: Arc<SchemaShape>,
        value: View<'input>,
        depth: usize,
        stack: &mut FrameStack<'input>,
    ) -> Result<(), BinaryError> {
        match shape.as_ref() {
            SchemaShape::Sequence { maximum, .. } => {
                let ViewKind::Array(count) = value.kind()? else {
                    return Err(view_mismatch(ValueKind::Sequence, value));
                };
                self.budget.collection(count)?;
                if maximum.is_some_and(|limit| count > limit.get()) {
                    return Err(BinaryError::LimitExceeded(SchemaResource::Width));
                }
                self.length(count)?;
                let depth = child_depth(depth)?;
                stack.push(ControlFrame::EncodeSequence {
                    shape,
                    values: value.children(),
                    index: 0,
                    depth,
                    tuple: false,
                })
            }
            SchemaShape::Tuple(parts) => {
                let ViewKind::Array(count) = value.kind()? else {
                    return Err(view_mismatch(ValueKind::Sequence, value));
                };
                self.budget.collection(parts.len())?;
                if count != parts.len() {
                    return Err(issue(SchemaIssueKind::LengthMismatch {
                        expected: parts.len(),
                        actual: count,
                    }));
                }
                let depth = child_depth(depth)?;
                stack.push(ControlFrame::EncodeSequence {
                    shape,
                    values: value.children(),
                    index: 0,
                    depth,
                    tuple: true,
                })
            }
            SchemaShape::Object {
                properties,
                unknown_fields,
            } => {
                let ViewKind::Object(count) = value.kind()? else {
                    return Err(view_mismatch(ValueKind::Record, value));
                };
                self.budget.collection(count)?;
                self.budget.collection(properties.len())?;
                if *unknown_fields == UnknownFields::Reject {
                    for (name, _) in value.children() {
                        let name = name.ok_or_else(|| issue(SchemaIssueKind::InvalidDefinition))?;
                        if !properties.iter().any(|p| p.name() == name) {
                            return Err(unknown_field(name, self.diagnostics));
                        }
                    }
                }
                let depth = child_depth(depth)?;
                stack.push(ControlFrame::EncodeObject {
                    shape,
                    value,
                    index: 0,
                    depth,
                })
            }

            SchemaShape::Opaque
            | SchemaShape::Primitive(_)
            | SchemaShape::Literal(_)
            | SchemaShape::Union(_)
            | SchemaShape::Reference(_)
            | SchemaShape::Checked { .. }
            | SchemaShape::EncodedView(_)
            | SchemaShape::IntegerRange { .. }
            | SchemaShape::UnsignedRange { .. }
            | SchemaShape::StringLength { .. }
            | SchemaShape::StringPattern { .. } => Err(issue(SchemaIssueKind::InvalidDefinition)),
        }
    }

    /// Admit ordered alternative-failure storage and schedule the first union encoding attempt.
    fn encode_union_shape<'input>(
        &self,
        shape: Arc<SchemaShape>,
        value: View<'input>,
        depth: usize,
        stack: &mut FrameStack<'input>,
    ) -> Result<(), BinaryError> {
        match shape.as_ref() {
            SchemaShape::Union(variants) => {
                self.budget.collection(variants.len())?;
                let failures = if let Some(bank) = self.bank {
                    let failures = bank.checkout().map_err(BinaryError::Memory)?;
                    if failures.capacity() < variants.len() {
                        let requested = std::alloc::Layout::array::<BinaryError>(variants.len())
                            .map_err(|_| {
                                BinaryError::Memory(crate::memory::MemoryError::InvalidLayout)
                            })?
                            .size();
                        let capacity =
                            std::alloc::Layout::array::<BinaryError>(failures.capacity())
                                .map_err(|_| {
                                    BinaryError::Memory(crate::memory::MemoryError::InvalidLayout)
                                })?
                                .size();
                        return Err(BinaryError::Memory(
                            crate::memory::MemoryError::ValueTooLarge {
                                requested: crate::memory::Bytes::new(requested),
                                capacity: crate::memory::Bytes::new(capacity),
                            },
                        ));
                    }
                    UnionFailures::Bank(failures)
                } else if let Some(pool) = self.errors {
                    let failures = pool.reserve_shared().map_err(BinaryError::Memory)?;
                    if failures.capacity() < variants.len() {
                        let requested = std::alloc::Layout::array::<BinaryError>(variants.len())
                            .map_err(|_| {
                                BinaryError::Memory(crate::memory::MemoryError::InvalidLayout)
                            })?
                            .size();
                        let capacity =
                            std::alloc::Layout::array::<BinaryError>(failures.capacity())
                                .map_err(|_| {
                                    BinaryError::Memory(crate::memory::MemoryError::InvalidLayout)
                                })?
                                .size();
                        return Err(BinaryError::Memory(
                            crate::memory::MemoryError::ValueTooLarge {
                                requested: crate::memory::Bytes::new(requested),
                                capacity: crate::memory::Bytes::new(capacity),
                            },
                        ));
                    }
                    UnionFailures::Prepared(failures)
                } else {
                    UnionFailures::Native(Vec::new())
                };
                if variants.is_empty() {
                    return Err(match failures {
                        UnionFailures::Native(values) => BinaryError::NoUnionVariant(values),
                        UnionFailures::Prepared(values) => {
                            BinaryError::PreparedNoUnionVariant(values.publish())
                        }
                        UnionFailures::Bank(values) => match values.publish() {
                            Ok(values) => BinaryError::PreparedNoUnionVariant(values),
                            Err(error) => BinaryError::Memory(error),
                        },
                    });
                }
                stack.push(ControlFrame::EncodeUnionTry {
                    shape,
                    value,
                    depth,
                    next: 0,
                    failures,
                })
            }

            SchemaShape::Opaque
            | SchemaShape::Primitive(_)
            | SchemaShape::Literal(_)
            | SchemaShape::Sequence { .. }
            | SchemaShape::Tuple(_)
            | SchemaShape::Object { .. }
            | SchemaShape::Reference(_)
            | SchemaShape::Checked { .. }
            | SchemaShape::EncodedView(_)
            | SchemaShape::IntegerRange { .. }
            | SchemaShape::UnsignedRange { .. }
            | SchemaShape::StringLength { .. }
            | SchemaShape::StringPattern { .. } => Err(issue(SchemaIssueKind::InvalidDefinition)),
        }
    }

    /// Validate supported range, pattern, and string-length constraints before scheduling the underlying shape.
    fn encode_checked_shape<'input>(
        shape: &SchemaShape,
        value: View<'input>,
        depth: usize,
        stack: &mut FrameStack<'input>,
    ) -> Result<(), BinaryError> {
        match shape {
            SchemaShape::IntegerRange {
                source,
                minimum,
                maximum,
            } => {
                let number = value
                    .as_i64()
                    .ok_or_else(|| view_mismatch(ValueKind::Integer, value))?;
                if number < *minimum || number > *maximum {
                    return Err(issue(SchemaIssueKind::OutOfRange));
                }
                stack.push(ControlFrame::EncodeShape {
                    shape: source.shape_owner(),
                    value,
                    depth,
                    charge: false,
                })
            }
            SchemaShape::UnsignedRange {
                source,
                minimum,
                maximum,
            } => {
                let number = value
                    .as_u64()
                    .ok_or_else(|| view_mismatch(ValueKind::Integer, value))?;
                if number < *minimum || number > *maximum {
                    return Err(issue(SchemaIssueKind::OutOfRange));
                }
                stack.push(ControlFrame::EncodeShape {
                    shape: source.shape_owner(),
                    value,
                    depth,
                    charge: false,
                })
            }
            SchemaShape::StringLength {
                source,
                minimum,
                maximum,
                unit,
            } => {
                check_view_string_length(value, *minimum, *maximum, *unit)?;
                stack.push(ControlFrame::EncodeShape {
                    shape: source.shape_owner(),
                    value,
                    depth,
                    charge: false,
                })
            }
            SchemaShape::StringPattern { source, pattern } => {
                let text = value
                    .as_str()
                    .ok_or_else(|| view_mismatch(ValueKind::String, value))?;
                if !pattern.matches(text) {
                    return Err(issue(SchemaIssueKind::PatternMismatch));
                }
                stack.push(ControlFrame::EncodeShape {
                    shape: source.shape_owner(),
                    value,
                    depth,
                    charge: false,
                })
            }
            SchemaShape::Opaque
            | SchemaShape::Primitive(_)
            | SchemaShape::Literal(_)
            | SchemaShape::Sequence { .. }
            | SchemaShape::Tuple(_)
            | SchemaShape::Object { .. }
            | SchemaShape::Union(_)
            | SchemaShape::Reference(_)
            | SchemaShape::Checked { .. }
            | SchemaShape::EncodedView(_) => Err(issue(SchemaIssueKind::InvalidDefinition)),
        }
    }

    /// Resolve one schema shape, charge its resource budget, and emit scalar data or schedule its continuation.
    fn encode_shape_frame<'input>(
        &mut self,
        frame: ControlFrame<'input>,
        stack: &mut FrameStack<'input>,
    ) -> Result<(), BinaryError> {
        let ControlFrame::EncodeShape {
            shape,
            value,
            depth,
            charge,
        } = frame
        else {
            return Err(issue(SchemaIssueKind::InvalidDefinition));
        };
        if charge {
            self.budget.value(depth)?;
        }
        self.budget.step()?;
        match shape.as_ref() {
            SchemaShape::Opaque => Err(BinaryError::UnsupportedOpaque),
            SchemaShape::Primitive(PrimitiveShape::Any) => stack.push(ControlFrame::EncodeAny {
                value,
                depth,
                charge: false,
            }),
            SchemaShape::Primitive(primitive) => self.primitive(*primitive, value, depth),
            SchemaShape::Literal(literal) => {
                let equal = {
                    let mut suffix = stack.suffix();
                    equals_literal_scoped(value, literal.as_ref(), &mut suffix)?
                };
                if !equal {
                    return Err(issue(SchemaIssueKind::LiteralMismatch));
                }
                stack.push(ControlFrame::EncodeAny {
                    value,
                    depth,
                    charge: false,
                })
            }
            SchemaShape::Sequence { .. } | SchemaShape::Tuple(_) | SchemaShape::Object { .. } => {
                self.encode_collection_shape(shape, value, depth, stack)
            }
            SchemaShape::Union(_) => self.encode_union_shape(shape, value, depth, stack),
            SchemaShape::Reference(reference) => {
                let target = reference
                    .shape_owner()
                    .ok_or(BinaryError::UnresolvedReference)?;
                stack.push(ControlFrame::EncodeShape {
                    shape: target,
                    value,
                    depth,
                    charge: false,
                })
            }
            SchemaShape::Checked { source, .. } | SchemaShape::EncodedView(source) => {
                stack.push(ControlFrame::EncodeShape {
                    shape: source.shape_owner(),
                    value,
                    depth,
                    charge: false,
                })
            }
            SchemaShape::IntegerRange { .. }
            | SchemaShape::UnsignedRange { .. }
            | SchemaShape::StringLength { .. }
            | SchemaShape::StringPattern { .. } => {
                Self::encode_checked_shape(shape.as_ref(), value, depth, stack)
            }
        }
    }

    /// Schedule the next sequence or tuple child with its indexed diagnostic path and resume state.
    fn encode_sequence_frame<'input>(
        frame: ControlFrame<'input>,
        stack: &mut FrameStack<'input>,
    ) -> Result<(), BinaryError> {
        let ControlFrame::EncodeSequence {
            shape,
            mut values,
            index,
            depth,
            tuple,
        } = frame
        else {
            return Err(issue(SchemaIssueKind::InvalidDefinition));
        };
        if let Some((_, value)) = values.next() {
            let child = if let SchemaShape::Sequence { element, .. } = shape.as_ref()
                && !tuple
            {
                element.shape_owner()
            } else if let SchemaShape::Tuple(parts) = shape.as_ref()
                && tuple
            {
                parts
                    .get(index)
                    .ok_or_else(|| issue(SchemaIssueKind::InvalidDefinition))?
                    .shape_owner()
            } else {
                return Err(issue(SchemaIssueKind::InvalidDefinition));
            };
            stack.push(ControlFrame::EncodeSequence {
                shape,
                values,
                index: index + 1,
                depth,
                tuple,
            })?;
            stack.push(ControlFrame::EncodePath(OwnedPath::Index(index)))?;
            stack.push(ControlFrame::EncodeShape {
                shape: child,
                value,
                depth,
                charge: true,
            })?;
        }
        Ok(())
    }

    /// Schedule the next schema object field while preserving optional-field presence and field-path diagnostics.
    fn encode_object_frame<'input>(
        &mut self,
        frame: ControlFrame<'input>,
        stack: &mut FrameStack<'input>,
    ) -> Result<(), BinaryError> {
        let ControlFrame::EncodeObject {
            shape,
            value,
            index,
            depth,
        } = frame
        else {
            return Err(issue(SchemaIssueKind::InvalidDefinition));
        };
        let SchemaShape::Object { properties, .. } = shape.as_ref() else {
            return Err(issue(SchemaIssueKind::InvalidDefinition));
        };
        if let Some(property) = properties.get(index) {
            let name = property.shared_name();
            let child = property.schema().shape_owner();
            let found = value.get(property.name());
            let required = property.required() && property.pure_default().is_none();
            stack.push(ControlFrame::EncodeObject {
                shape,
                value,
                index: index + 1,
                depth,
            })?;
            match found {
                Some(value) => {
                    self.byte(PRESENT)?;
                    stack.push(ControlFrame::EncodePath(OwnedPath::Field(name)))?;
                    stack.push(ControlFrame::EncodeShape {
                        shape: child,
                        value,
                        depth,
                        charge: true,
                    })?;
                }
                None if required => {
                    return Err(issue(SchemaIssueKind::MissingField(name)));
                }
                None => self.byte(ABSENT)?,
            }
        }
        Ok(())
    }

    /// Emit a tagged unconstrained JSON value and schedule nested children under the traversal budget.
    fn encode_any_frame<'input>(
        &mut self,
        value: View<'input>,
        depth: usize,
        charge: bool,
        stack: &mut FrameStack<'input>,
    ) -> Result<(), BinaryError> {
        if charge {
            self.budget.value(depth)?;
        }
        self.budget.step()?;
        match value.kind()? {
            ViewKind::Null => self.byte(ANY_NULL),
            ViewKind::Bool(false) => self.byte(ANY_FALSE),
            ViewKind::Bool(true) => self.byte(ANY_TRUE),
            ViewKind::Number(_) => {
                let (kind, bytes) = number_parts(value, ValueKind::Number)?;
                let tag = match kind {
                    SIGNED => ANY_SIGNED,
                    UNSIGNED => ANY_UNSIGNED,
                    FLOAT => ANY_FLOAT,
                    _ => return Err(BinaryError::InvalidTag(kind)),
                };
                self.byte(tag)?;
                self.raw(&bytes)
            }
            ViewKind::String(text) => {
                self.byte(ANY_STRING)?;
                self.text(text)
            }
            ViewKind::Array(count) | ViewKind::Object(count) => {
                self.budget.collection(count)?;
                let object = matches!(value.kind()?, ViewKind::Object(_));
                self.byte(if object { ANY_OBJECT } else { ANY_ARRAY })?;
                self.length(count)?;
                stack.push(ControlFrame::EncodeAnyChildren {
                    values: value.children(),
                    depth: child_depth(depth)?,
                    object,
                })
            }
        }
    }

    /// Write the next unconstrained object key or array element and schedule its remaining children.
    fn encode_any_children_frame<'input>(
        &mut self,
        frame: ControlFrame<'input>,
        stack: &mut FrameStack<'input>,
    ) -> Result<(), BinaryError> {
        let ControlFrame::EncodeAnyChildren {
            mut values,
            depth,
            object,
        } = frame
        else {
            return Err(issue(SchemaIssueKind::InvalidDefinition));
        };
        if let Some((name, value)) = values.next() {
            if object {
                self.text(name.ok_or_else(|| issue(SchemaIssueKind::InvalidDefinition))?)?;
            }
            stack.push(ControlFrame::EncodeAnyChildren {
                values,
                depth,
                object,
            })?;
            stack.push(ControlFrame::EncodeAny {
                value,
                depth,
                charge: true,
            })?;
        }
        Ok(())
    }

    /// Write the selected alternative index and schedule rollback state around that alternative’s encoding.
    fn encode_union_try_frame<'input>(
        &mut self,
        frame: ControlFrame<'input>,
        stack: &mut FrameStack<'input>,
    ) -> Result<(), BinaryError> {
        let ControlFrame::EncodeUnionTry {
            shape,
            value,
            depth,
            next,
            failures,
        } = frame
        else {
            return Err(issue(SchemaIssueKind::InvalidDefinition));
        };
        let SchemaShape::Union(variants) = shape.as_ref() else {
            return Err(issue(SchemaIssueKind::InvalidDefinition));
        };
        let variant = variants
            .get(next)
            .ok_or_else(|| issue(SchemaIssueKind::InvalidDefinition))?
            .shape_owner();
        let start = self.len();
        stack.push(ControlFrame::EncodeUnionWait {
            shape,
            value,
            depth,
            next: next + 1,
            failures,
            start,
        })?;
        self.length(next)?;
        stack.push(ControlFrame::EncodeShape {
            shape: variant,
            value,
            depth,
            charge: false,
        })
    }

    /// Drive encode continuations and diagnostic unwind using the supplied admitted stack until one terminal result remains.
    fn value_view_with_stack<'input>(
        &mut self,
        ast: &SchemaAst,
        value: View<'input>,
        depth: usize,
        stack: &mut FrameStack<'input>,
    ) -> Result<(), BinaryError> {
        stack.push(ControlFrame::EncodeShape {
            shape: ast.shape_owner(),
            value,
            depth,
            charge: true,
        })?;
        let mut failure = None;
        while let Some(frame) = stack.pop() {
            if let Some(error) = failure.take() {
                self.encode_unwind_frame(frame, error, stack, &mut failure)?;
                continue;
            }
            let result = self.encode_frame(frame, stack);
            if let Err(error) = result {
                failure = Some(error);
            }
        }
        failure.map_or_else(|| Ok(()), Err)
    }

    /// Validate and encode a primitive schema value using the format’s fixed tags and numeric widths.
    fn primitive(
        &mut self,
        shape: PrimitiveShape,
        value: View<'_>,
        _depth: usize,
    ) -> Result<(), BinaryError> {
        match shape {
            PrimitiveShape::Any => Err(issue(SchemaIssueKind::InvalidDefinition)),
            PrimitiveShape::Null if matches!(value.kind()?, ViewKind::Null) => Ok(()),
            PrimitiveShape::Null => Err(view_mismatch(ValueKind::Null, value)),
            PrimitiveShape::Boolean => {
                if let ViewKind::Bool(boolean) = value.kind()? {
                    self.byte(u8::from(boolean))
                } else {
                    Err(view_mismatch(ValueKind::Boolean, value))
                }
            }
            PrimitiveShape::String => {
                if let ViewKind::String(text) = value.kind()? {
                    self.text(text)
                } else {
                    Err(view_mismatch(ValueKind::String, value))
                }
            }
            PrimitiveShape::Integer => {
                let (tag, bytes) = number_parts(value, ValueKind::Integer)?;
                if tag == FLOAT {
                    return Err(view_mismatch(ValueKind::Integer, value));
                }
                self.byte(tag)?;
                self.raw(&bytes)
            }
            PrimitiveShape::Number => {
                let (tag, bytes) = number_parts(value, ValueKind::Number)?;
                self.byte(tag)?;
                self.raw(&bytes)
            }
            PrimitiveShape::Binary => {
                let ViewKind::Array(count) = value.kind()? else {
                    return Err(view_mismatch(ValueKind::Binary, value));
                };
                self.budget.collection(count)?;
                self.length(count)?;
                for (index, (_, item)) in value.children().enumerate() {
                    let byte = item
                        .as_u64()
                        .and_then(|number| u8::try_from(number).ok())
                        .ok_or_else(|| {
                            at(
                                issue(SchemaIssueKind::OutOfRange),
                                BinaryPath::Index(index),
                                self.diagnostics,
                            )
                        })?;
                    self.byte(byte)?;
                }
                Ok(())
            }
        }
    }
}
impl Drop for Output<'_, '_> {
    /// Retire this scope’s initialized frames or roll back uncommitted prepared output before releasing backing.
    fn drop(&mut self) {
        if !self.committed && matches!(self.bytes, Destination::Prepared(_)) {
            self.truncate(self.initial);
        }
    }
}

/// Typed cursor used by encoding schema binary internal.
///
/// # Type parameters
/// - `'a`: Lifetime parameter.
pub(super) struct Cursor<'a> {
    /// Borrowed complete binary input retained while decoding its values.
    input: &'a [u8],
    /// Current byte position advanced only after the required input range is checked.
    pub(super) offset: usize,
    /// Mutable resource accounting retained for this encode or decode traversal.
    budget: Budget,
}
/// Decoded ordinary JSON value or index into the selected prepared document assembly.
pub(super) enum DecodeNode {
    /// Use the ordinary owned JSON, vector, or diagnostic representation.
    Native(
        #[doc = "JSON value or borrowed prepared view retained for this traversal representation."]
        JsonValue,
    ),
    /// Use a prepared document view, node index, or assembly while retaining its external backing.
    Managed(
        #[doc = "Collection width, node index, or positional path component retained by this variant."]
         usize,
    ),
}
impl DecodeNode {
    /// Extract the prepared document root index, rejecting a native node supplied to the managed route.
    pub(super) fn managed_root(self) -> Result<usize, BinaryError> {
        match self {
            Self::Managed(root) => Ok(root),
            Self::Native(_) => Err(issue(SchemaIssueKind::InvalidDefinition)),
        }
    }
}
/// Selected native-tree or prepared-assembly construction route for decoded values.
pub(super) enum DecodeBackend<'a> {
    /// Use the ordinary owned JSON, vector, or diagnostic representation.
    Native,
    /// Use a prepared document view, node index, or assembly while retaining its external backing.
    Managed {
        /// Exclusive prepared document assembly receiving decoded nodes and child links.
        owner: &'a mut crate::schema::internal::parser::PreparedDocumentAssembly,
        /// Optional prepared schema-issue storage used by managed diagnostic construction.
        issues: Option<&'a crate::schema::PreparedIssueMemory>,
    },
}
/// Preserve schema memory and resource-limit causes as their corresponding binary error families.
pub(super) fn backing_error(error: SchemaIssue) -> BinaryError {
    if let SchemaIssueKind::Memory(value) = error.kind() {
        return BinaryError::Memory(*value);
    }
    if let SchemaIssueKind::LimitExceeded { resource } = error.kind() {
        return BinaryError::LimitExceeded(*resource);
    }
    BinaryError::Schema(error)
}
impl DecodeBackend<'_> {
    /// Select ordinary or prepared diagnostic construction from the decoding backend.
    const fn diagnostics(&self) -> Diagnostics<'_> {
        match self {
            Self::Native => Diagnostics::Native,
            Self::Managed { issues, .. } => Diagnostics::Prepared(*issues),
        }
    }
    /// Borrow a decoded node through its matching backend, rejecting native and managed representation mismatches.
    fn view<'a>(&'a self, value: &'a DecodeNode) -> Result<View<'a>, BinaryError> {
        match (self, value) {
            (Self::Native, DecodeNode::Native(value)) => Ok(View::Native(value)),
            (Self::Managed { owner, .. }, DecodeNode::Managed(index)) => {
                owner.view(*index).map(View::Managed).map_err(backing_error)
            }
            (Self::Native, DecodeNode::Managed(_))
            | (Self::Managed { .. }, DecodeNode::Native(_)) => {
                Err(issue(SchemaIssueKind::InvalidDefinition))
            }
        }
    }
    /// Construct one native JSON value or prepared assembly node and preserve its allocation or numeric failure.
    fn make(
        &mut self,
        kind: crate::schema::internal::parser::AssemblyKind<'_>,
        depth: usize,
    ) -> Result<DecodeNode, BinaryError> {
        use crate::schema::internal::parser::AssemblyKind as K;
        match self {
            Self::Managed { owner, .. } => owner
                .node(kind, depth)
                .map(DecodeNode::Managed)
                .map_err(backing_error),
            Self::Native => Ok(DecodeNode::Native(match kind {
                K::Null => JsonValue::Null,
                K::Bool(value) => JsonValue::Bool(value),
                K::String(value) => JsonValue::String(value.to_owned()),
                K::Array => JsonValue::Array(Vec::new()),
                K::Object => JsonValue::Object(serde_json::Map::new()),
                K::Number(text) => {
                    JsonValue::Number(text.parse().map_err(|_| BinaryError::InvalidNumber)?)
                }
            })),
        }
    }
    /// Attach a decoded child to the matching collection backend with an optional object-field name.
    fn append(
        &mut self,
        parent: &mut DecodeNode,
        child: DecodeNode,
        name: Option<&str>,
    ) -> Result<(), BinaryError> {
        match (self, parent, child, name) {
            (
                Self::Native,
                DecodeNode::Native(JsonValue::Array(values)),
                DecodeNode::Native(child),
                None,
            ) => {
                values.push(child);
                Ok(())
            }
            (
                Self::Native,
                DecodeNode::Native(JsonValue::Object(values)),
                DecodeNode::Native(child),
                Some(name),
            ) => {
                values.insert(name.to_owned(), child);
                Ok(())
            }
            (
                Self::Managed { owner, .. },
                DecodeNode::Managed(parent),
                DecodeNode::Managed(child),
                name,
            ) => owner.append(*parent, child, name).map_err(backing_error),
            _ => Err(issue(SchemaIssueKind::InvalidDefinition)),
        }
    }
    /// Move an already owned field name into a native object without allocating another copy.
    fn append_owned_name(
        &self,
        parent: &mut DecodeNode,
        child: DecodeNode,
        name: String,
    ) -> Result<(), BinaryError> {
        match (self, parent, child) {
            (
                Self::Native,
                DecodeNode::Native(JsonValue::Object(values)),
                DecodeNode::Native(child),
            ) => {
                values.insert(name, child);
                Ok(())
            }
            _ => Err(issue(SchemaIssueKind::InvalidDefinition)),
        }
    }
}

impl<'a> Cursor<'a> {
    /// # Type parameters
    /// - `'a`: Lifetime parameter.
    ///
    /// # Parameters
    /// - `input` (`&'a [u8]`): The input value or factory consumed by this operation.
    /// - `limits` (`BinaryLimits`): Explicit resource bounds enforced while processing this input.
    ///
    /// # Returns
    /// Type: `Result<Self, BinaryError>`.
    pub(super) const fn new(input: &'a [u8], limits: BinaryLimits) -> Result<Self, BinaryError> {
        if input.len() > limits.bytes.get() {
            return Err(BinaryError::LimitExceeded(SchemaResource::Bytes));
        }
        Ok(Self {
            input,
            offset: 0,
            budget: Budget {
                limits,
                nodes: 0,
                steps: 0,
            },
        })
    }

    ///
    /// # Parameters
    /// - `count` (`usize`): Caller-selected number of iterations, values, or permits.
    ///
    /// # Returns
    /// Type: `Result<&'a [u8], BinaryError>`.
    fn raw(&mut self, count: usize) -> Result<&'a [u8], BinaryError> {
        let end = self
            .offset
            .checked_add(count)
            .ok_or(BinaryError::LengthOverflow)?;
        let bytes = self
            .input
            .get(self.offset..end)
            .ok_or(BinaryError::Truncated {
                offset: self.offset,
                needed: count,
            })?;
        self.offset = end;
        Ok(bytes)
    }

    /// # Type parameters
    /// - `'a`: Lifetime parameter.
    ///
    /// # Returns
    /// Type: `Result<u8, BinaryError>`.
    pub(super) fn byte(&mut self) -> Result<u8, BinaryError> {
        let offset = self.offset;
        self.raw(1)?
            .first()
            .copied()
            .ok_or(BinaryError::Truncated { offset, needed: 1 })
    }

    /// # Type parameters
    /// - `'a`: Lifetime parameter.
    ///
    /// # Returns
    /// Type: `Result<u64, BinaryError>`.
    pub(super) fn u64(&mut self) -> Result<u64, BinaryError> {
        let mut bytes = [0; size_of::<u64>()];
        let length = bytes.len();
        bytes.copy_from_slice(self.raw(length)?);
        Ok(u64::from_be_bytes(bytes))
    }

    ///
    /// # Returns
    /// Type: `Result<usize, BinaryError>`.
    fn length(&mut self) -> Result<usize, BinaryError> {
        usize::try_from(self.u64()?).map_err(|_| BinaryError::LengthOverflow)
    }

    /// # Type parameters
    /// - `'a`: Lifetime parameter.
    ///
    /// # Returns
    /// Type: `Result<&'a str, BinaryError>`.
    pub(super) fn text(&mut self) -> Result<&'a str, BinaryError> {
        let count = self.length()?;
        std::str::from_utf8(self.raw(count)?).map_err(|_| BinaryError::InvalidUtf8)
    }

    /// # Type parameters
    /// - `'a`: Lifetime parameter.
    ///
    /// # Parameters
    /// - `ast` (`&SchemaAst`): Representation tree used for schema inspection or export.
    /// - `depth` (`usize`): Nesting depth used to enforce a parser or schema bound.
    ///
    /// # Returns
    /// Type: `Result<JsonValue, BinaryError>`.
    pub(super) fn value(
        &mut self,
        ast: &SchemaAst,
        depth: usize,
    ) -> Result<JsonValue, BinaryError> {
        match self.value_node(ast, depth, &mut DecodeBackend::Native, None)? {
            DecodeNode::Native(value) => Ok(value),
            DecodeNode::Managed(_) => Err(issue(SchemaIssueKind::InvalidDefinition)),
        }
    }
    /// Dispatch one decoding continuation and maintain the current decoded node and collection resume state.
    fn decode_frame(
        &mut self,
        frame: ControlFrame<'a>,
        backend: &mut DecodeBackend<'_>,
        value: &mut Option<DecodeNode>,
        stack: &mut FrameStack<'a>,
    ) -> Result<(), BinaryError> {
        match frame {
            frame @ ControlFrame::DecodeShape { .. } => {
                return self.decode_shape_frame(frame, backend, value, stack);
            }
            frame @ ControlFrame::DecodeSequence { .. } => {
                return Self::decode_sequence_frame(frame, value, stack);
            }
            frame @ ControlFrame::DecodeObject { .. } => {
                return self.decode_object_frame(frame, value, stack);
            }
            ControlFrame::DecodeAny { depth, charge } => {
                return self.decode_any_frame(depth, charge, backend, value, stack);
            }
            frame @ ControlFrame::DecodeAnyCollection { .. } => {
                return self.decode_any_collection_frame(frame, backend, value, stack);
            }
            frame @ ControlFrame::DecodeAppend { .. } => {
                return Self::decode_append_frame(frame, backend, value, stack);
            }
            frame @ ControlFrame::DecodeCheck { .. } => {
                return Self::decode_check_frame(frame, backend, value.as_ref());
            }
            frame @ ControlFrame::DecodeLiteral { .. } => {
                return Self::decode_literal_frame(frame, backend, value.as_ref(), stack);
            }
            ControlFrame::DecodePath(_) => {}
            ControlFrame::EncodeShape { .. }
            | ControlFrame::EncodeSequence { .. }
            | ControlFrame::EncodeObject { .. }
            | ControlFrame::EncodeAny { .. }
            | ControlFrame::EncodeAnyChildren { .. }
            | ControlFrame::EncodePath(_)
            | ControlFrame::EncodeUnionTry { .. }
            | ControlFrame::EncodeUnionWait { .. }
            | ControlFrame::Compare { .. }
            | ControlFrame::CompareArray { .. }
            | ControlFrame::CompareObject { .. }
            | ControlFrame::CompareNativeObject { .. } => {
                return Err(issue(SchemaIssueKind::InvalidDefinition));
            }
        }
        Ok(())
    }

    /// Validate encoded collection width and initialize the matching backend collection before scheduling children.
    fn decode_collection_shape(
        &mut self,
        shape: Arc<SchemaShape>,
        depth: usize,
        backend: &mut DecodeBackend<'_>,
        stack: &mut FrameStack<'a>,
    ) -> Result<(), BinaryError> {
        use crate::schema::internal::parser::AssemblyKind as K;
        match shape.as_ref() {
            SchemaShape::Sequence { maximum, .. } => {
                let count = self.length()?;
                self.budget.collection(count)?;
                if maximum.is_some_and(|limit| count > limit.get()) {
                    return Err(BinaryError::LimitExceeded(SchemaResource::Width));
                }
                let parent = backend.make(K::Array, depth)?;
                let depth = child_depth(depth)?;
                stack.push(ControlFrame::DecodeSequence {
                    shape,
                    parent,
                    index: 0,
                    count,
                    depth,
                    tuple: false,
                })?;
            }
            SchemaShape::Tuple(parts) => {
                let count = parts.len();
                self.budget.collection(count)?;
                let parent = backend.make(K::Array, depth)?;
                let depth = child_depth(depth)?;
                stack.push(ControlFrame::DecodeSequence {
                    shape,
                    parent,
                    index: 0,
                    count,
                    depth,
                    tuple: true,
                })?;
            }
            SchemaShape::Object { properties, .. } => {
                self.budget.collection(properties.len())?;
                let parent = backend.make(K::Object, depth)?;
                let depth = child_depth(depth)?;
                stack.push(ControlFrame::DecodeObject {
                    shape,
                    parent,
                    index: 0,
                    depth,
                })?;
            }
            SchemaShape::Opaque
            | SchemaShape::Primitive(_)
            | SchemaShape::Literal(_)
            | SchemaShape::Union(_)
            | SchemaShape::Reference(_)
            | SchemaShape::Checked { .. }
            | SchemaShape::EncodedView(_)
            | SchemaShape::IntegerRange { .. }
            | SchemaShape::UnsignedRange { .. }
            | SchemaShape::StringLength { .. }
            | SchemaShape::StringPattern { .. } => {
                return Err(issue(SchemaIssueKind::InvalidDefinition));
            }
        }
        Ok(())
    }

    /// Decode one schema shape under the resource budget and schedule any collection or validation continuations.
    fn decode_shape_frame(
        &mut self,
        frame: ControlFrame<'a>,
        backend: &mut DecodeBackend<'_>,
        value: &mut Option<DecodeNode>,
        stack: &mut FrameStack<'a>,
    ) -> Result<(), BinaryError> {
        let ControlFrame::DecodeShape {
            shape,
            depth,
            charge,
        } = frame
        else {
            return Err(issue(SchemaIssueKind::InvalidDefinition));
        };
        if charge {
            self.budget.value(depth)?;
        }
        self.budget.step()?;
        match shape.as_ref() {
            SchemaShape::Opaque => return Err(BinaryError::UnsupportedOpaque),
            SchemaShape::Primitive(PrimitiveShape::Any) => {
                stack.push(ControlFrame::DecodeAny {
                    depth,
                    charge: false,
                })?;
            }
            SchemaShape::Primitive(primitive) => {
                *value = Some(self.primitive(*primitive, depth, backend)?);
            }
            SchemaShape::Literal(_) => {
                stack.push(ControlFrame::DecodeLiteral { shape })?;
                stack.push(ControlFrame::DecodeAny {
                    depth,
                    charge: false,
                })?;
            }
            SchemaShape::Sequence { .. } | SchemaShape::Tuple(_) | SchemaShape::Object { .. } => {
                self.decode_collection_shape(shape, depth, backend, stack)?;
            }
            SchemaShape::Union(variants) => {
                self.budget.collection(variants.len())?;
                let index = self.u64()?;
                let n =
                    usize::try_from(index).map_err(|_| BinaryError::InvalidUnionIndex(index))?;
                let target = variants
                    .get(n)
                    .ok_or(BinaryError::InvalidUnionIndex(index))?
                    .shape_owner();
                stack.push(ControlFrame::DecodeShape {
                    shape: target,
                    depth,
                    charge: false,
                })?;
            }
            SchemaShape::Reference(reference) => {
                let target = reference
                    .shape_owner()
                    .ok_or(BinaryError::UnresolvedReference)?;
                stack.push(ControlFrame::DecodeShape {
                    shape: target,
                    depth,
                    charge: false,
                })?;
            }
            SchemaShape::Checked { source, .. } | SchemaShape::EncodedView(source) => {
                let target = source.shape_owner();
                stack.push(ControlFrame::DecodeShape {
                    shape: target,
                    depth,
                    charge: false,
                })?;
            }
            SchemaShape::IntegerRange { source, .. }
            | SchemaShape::UnsignedRange { source, .. }
            | SchemaShape::StringLength { source, .. }
            | SchemaShape::StringPattern { source, .. } => {
                let target = source.shape_owner();
                stack.push(ControlFrame::DecodeCheck { shape })?;
                stack.push(ControlFrame::DecodeShape {
                    shape: target,
                    depth,
                    charge: false,
                })?;
            }
        }
        Ok(())
    }

    /// Decode the next array or tuple element under its indexed path and schedule append and resume states.
    fn decode_sequence_frame(
        frame: ControlFrame<'a>,
        value: &mut Option<DecodeNode>,
        stack: &mut FrameStack<'a>,
    ) -> Result<(), BinaryError> {
        let ControlFrame::DecodeSequence {
            shape,
            parent,
            index,
            count,
            depth,
            tuple,
        } = frame
        else {
            return Err(issue(SchemaIssueKind::InvalidDefinition));
        };
        if index == count {
            *value = Some(parent);
        } else {
            let target = if let SchemaShape::Sequence { element, .. } = shape.as_ref()
                && !tuple
            {
                element.shape_owner()
            } else if let SchemaShape::Tuple(parts) = shape.as_ref()
                && tuple
            {
                parts
                    .get(index)
                    .ok_or_else(|| issue(SchemaIssueKind::InvalidDefinition))?
                    .shape_owner()
            } else {
                return Err(issue(SchemaIssueKind::InvalidDefinition));
            };
            stack.push(ControlFrame::DecodeAppend {
                parent,
                name: None,
                native_name: None,
                duplicate: false,
                resume: DecodeResume::Sequence {
                    shape,
                    index: index + 1,
                    count,
                    depth,
                    tuple,
                },
            })?;
            stack.push(ControlFrame::DecodePath(OwnedPath::Index(index)))?;
            stack.push(ControlFrame::DecodeShape {
                shape: target,
                depth,
                charge: true,
            })?;
        }
        Ok(())
    }

    /// Decode schema object-field presence and schedule named child decoding with its retained field path.
    fn decode_object_frame(
        &mut self,
        frame: ControlFrame<'a>,
        value: &mut Option<DecodeNode>,
        stack: &mut FrameStack<'a>,
    ) -> Result<(), BinaryError> {
        let ControlFrame::DecodeObject {
            shape,
            parent,
            index,
            depth,
        } = frame
        else {
            return Err(issue(SchemaIssueKind::InvalidDefinition));
        };
        let SchemaShape::Object { properties, .. } = shape.as_ref() else {
            return Err(issue(SchemaIssueKind::InvalidDefinition));
        };
        if let Some(property) = properties.get(index) {
            match self.byte()? {
                ABSENT if property.required() && property.pure_default().is_none() => {
                    return Err(issue(SchemaIssueKind::MissingField(property.shared_name())));
                }
                ABSENT => stack.push(ControlFrame::DecodeObject {
                    shape,
                    parent,
                    index: index + 1,
                    depth,
                })?,
                PRESENT => {
                    let name = property.shared_name();
                    let target = property.schema().shape_owner();
                    stack.push(ControlFrame::DecodeAppend {
                        parent,
                        name: Some(DecodeName::Schema(Arc::clone(&name))),
                        native_name: None,
                        duplicate: false,
                        resume: DecodeResume::Object {
                            shape,
                            index: index + 1,
                            depth,
                        },
                    })?;
                    stack.push(ControlFrame::DecodePath(OwnedPath::Field(name)))?;
                    stack.push(ControlFrame::DecodeShape {
                        shape: target,
                        depth,
                        charge: true,
                    })?;
                }
                tag => return Err(BinaryError::InvalidTag(tag)),
            }
        } else {
            *value = Some(parent);
        }
        Ok(())
    }

    /// Read an unconstrained value tag, construct its scalar node, or schedule collection decoding.
    fn decode_any_frame(
        &mut self,
        depth: usize,
        charge: bool,
        backend: &mut DecodeBackend<'_>,
        value: &mut Option<DecodeNode>,
        stack: &mut FrameStack<'a>,
    ) -> Result<(), BinaryError> {
        use crate::schema::internal::parser::AssemblyKind as K;
        if charge {
            self.budget.value(depth)?;
        }
        self.budget.step()?;
        match self.byte()? {
            ANY_NULL => *value = Some(backend.make(K::Null, depth)?),
            ANY_FALSE => *value = Some(backend.make(K::Bool(false), depth)?),
            ANY_TRUE => *value = Some(backend.make(K::Bool(true), depth)?),
            ANY_SIGNED => {
                *value = Some(self.number_payload(SIGNED, true, depth, backend)?);
            }
            ANY_UNSIGNED => {
                *value = Some(self.number_payload(UNSIGNED, true, depth, backend)?);
            }
            ANY_FLOAT => {
                *value = Some(self.number_payload(FLOAT, true, depth, backend)?);
            }
            ANY_STRING => {
                *value = Some(backend.make(K::String(self.text()?), depth)?);
            }
            tag @ (ANY_ARRAY | ANY_OBJECT) => {
                let count = self.length()?;
                self.budget.collection(count)?;
                let object = tag == ANY_OBJECT;
                let parent = backend.make(if object { K::Object } else { K::Array }, depth)?;
                let depth = child_depth(depth)?;
                stack.push(ControlFrame::DecodeAnyCollection {
                    parent,
                    index: 0,
                    count,
                    depth,
                    object,
                })?;
            }
            tag => return Err(BinaryError::InvalidTag(tag)),
        }
        Ok(())
    }

    /// Read the next unconstrained collection member and schedule its decoded-child append continuation.
    fn decode_any_collection_frame(
        &mut self,
        frame: ControlFrame<'a>,
        backend: &DecodeBackend<'_>,
        value: &mut Option<DecodeNode>,
        stack: &mut FrameStack<'a>,
    ) -> Result<(), BinaryError> {
        let ControlFrame::DecodeAnyCollection {
            parent,
            index,
            count,
            depth,
            object,
        } = frame
        else {
            return Err(issue(SchemaIssueKind::InvalidDefinition));
        };
        if index == count {
            *value = Some(parent);
        } else {
            let name = if object { Some(self.text()?) } else { None };
            let native_name = if matches!(backend, DecodeBackend::Native) {
                name.map(|name| {
                    let mut owned = String::new();
                    owned.try_reserve_exact(name.len()).map_err(|_| {
                        BinaryError::Memory(crate::memory::MemoryError::CollectionReservationFailed)
                    })?;
                    owned.push_str(name);
                    Ok::<_, BinaryError>(owned)
                })
                .transpose()?
            } else {
                None
            };
            stack.push(ControlFrame::DecodeAppend {
                parent,
                name: name.map(DecodeName::Input),
                native_name,
                duplicate: object,
                resume: DecodeResume::Any {
                    index: index + 1,
                    count,
                    depth,
                    object,
                },
            })?;
            stack.push(ControlFrame::DecodeAny {
                depth,
                charge: true,
            })?;
        }
        Ok(())
    }

    /// Reject prohibited duplicate fields, append the decoded child, and restore the parent collection continuation.
    fn decode_append_frame(
        frame: ControlFrame<'a>,
        backend: &mut DecodeBackend<'_>,
        value: &mut Option<DecodeNode>,
        stack: &mut FrameStack<'a>,
    ) -> Result<(), BinaryError> {
        let ControlFrame::DecodeAppend {
            mut parent,
            name,
            native_name,
            duplicate,
            resume,
        } = frame
        else {
            return Err(issue(SchemaIssueKind::InvalidDefinition));
        };
        let child = value
            .take()
            .ok_or_else(|| issue(SchemaIssueKind::InvalidDefinition))?;
        let name = name.as_ref().map(|name| match name {
            DecodeName::Input(name) => *name,
            DecodeName::Schema(name) => name.as_ref(),
        });
        if duplicate
            && let Some(name) = name
            && backend.view(&parent)?.get(name).is_some()
        {
            return Err(match backend.diagnostics() {
                Diagnostics::Native => {
                    BinaryError::DuplicateKey(native_name.unwrap_or_else(|| name.to_owned()))
                }
                Diagnostics::Prepared(memory) => {
                    match crate::schema::format_diagnostic_text(memory, format_args!("{name}")) {
                        Ok(name) => BinaryError::PreparedDuplicateKey(name),
                        Err(issue) => backing_error(issue),
                    }
                }
            });
        }
        if let Some(name) = native_name {
            backend.append_owned_name(&mut parent, child, name)?;
        } else {
            backend.append(&mut parent, child, name)?;
        }
        stack.push(match resume {
            DecodeResume::Sequence {
                shape,
                index,
                count,
                depth,
                tuple,
            } => ControlFrame::DecodeSequence {
                shape,
                parent,
                index,
                count,
                depth,
                tuple,
            },
            DecodeResume::Object {
                shape,
                index,
                depth,
            } => ControlFrame::DecodeObject {
                shape,
                parent,
                index,
                depth,
            },
            DecodeResume::Any {
                index,
                count,
                depth,
                object,
            } => ControlFrame::DecodeAnyCollection {
                parent,
                index,
                count,
                depth,
                object,
            },
        })?;
        Ok(())
    }

    /// Validate the decoded value against range, string length, or pattern constraints without decoding it again.
    fn decode_check_frame(
        frame: ControlFrame<'a>,
        backend: &DecodeBackend<'_>,
        value: Option<&DecodeNode>,
    ) -> Result<(), BinaryError> {
        let ControlFrame::DecodeCheck { shape } = frame else {
            return Err(issue(SchemaIssueKind::InvalidDefinition));
        };
        let current = value.ok_or_else(|| issue(SchemaIssueKind::InvalidDefinition))?;
        let view = backend.view(current)?;
        match shape.as_ref() {
            SchemaShape::IntegerRange {
                minimum, maximum, ..
            } => {
                let n = view
                    .as_i64()
                    .ok_or_else(|| view_mismatch(ValueKind::Integer, view))?;
                if n < *minimum || n > *maximum {
                    return Err(issue(SchemaIssueKind::OutOfRange));
                }
            }
            SchemaShape::UnsignedRange {
                minimum, maximum, ..
            } => {
                let n = view
                    .as_u64()
                    .ok_or_else(|| view_mismatch(ValueKind::Integer, view))?;
                if n < *minimum || n > *maximum {
                    return Err(issue(SchemaIssueKind::OutOfRange));
                }
            }
            SchemaShape::StringLength {
                minimum,
                maximum,
                unit,
                ..
            } => check_view_string_length(view, *minimum, *maximum, *unit)?,
            SchemaShape::StringPattern { pattern, .. } => {
                let text = view
                    .as_str()
                    .ok_or_else(|| view_mismatch(ValueKind::String, view))?;
                if !pattern.matches(text) {
                    return Err(issue(SchemaIssueKind::PatternMismatch));
                }
            }
            SchemaShape::Opaque
            | SchemaShape::Primitive(_)
            | SchemaShape::Literal(_)
            | SchemaShape::Sequence { .. }
            | SchemaShape::Tuple(_)
            | SchemaShape::Object { .. }
            | SchemaShape::Union(_)
            | SchemaShape::Reference(_)
            | SchemaShape::Checked { .. }
            | SchemaShape::EncodedView(_) => {
                return Err(issue(SchemaIssueKind::InvalidDefinition));
            }
        }
        Ok(())
    }

    /// Compare the decoded node to its literal using an exclusive traversal suffix and return a literal mismatch when unequal.
    fn decode_literal_frame(
        frame: ControlFrame<'a>,
        backend: &DecodeBackend<'_>,
        value: Option<&DecodeNode>,
        stack: &mut FrameStack<'a>,
    ) -> Result<(), BinaryError> {
        let ControlFrame::DecodeLiteral { shape } = frame else {
            return Err(issue(SchemaIssueKind::InvalidDefinition));
        };
        let SchemaShape::Literal(literal) = shape.as_ref() else {
            return Err(issue(SchemaIssueKind::InvalidDefinition));
        };
        let current = value.ok_or_else(|| issue(SchemaIssueKind::InvalidDefinition))?;
        let equal = {
            let mut suffix = stack.suffix();
            equals_literal_scoped(backend.view(current)?, literal, &mut suffix)?
        };
        if !equal {
            return Err(issue(SchemaIssueKind::LiteralMismatch));
        }
        Ok(())
    }

    /// Drive iterative schema decoding with selected backend and traversal backing, attaching path diagnostics during failure unwind.
    pub(super) fn value_node(
        &mut self,
        ast: &SchemaAst,
        depth: usize,
        backend: &mut DecodeBackend,
        traversal: Option<&PreparedBinaryTraversalPool>,
    ) -> Result<DecodeNode, BinaryError> {
        let mut stack = if matches!(backend, DecodeBackend::Native) {
            FrameStack::native()
        } else {
            traversal
                .ok_or(BinaryError::Memory(
                    crate::memory::MemoryError::UnsupportedRunContract,
                ))?
                .checkout()
                .map_err(BinaryError::Memory)?
        };
        stack.push(ControlFrame::DecodeShape {
            shape: ast.shape_owner(),
            depth,
            charge: true,
        })?;
        let mut value: Option<DecodeNode> = None;
        let mut failure: Option<BinaryError> = None;
        while let Some(frame) = stack.pop() {
            if let Some(error) = failure.take() {
                failure = Some(if let ControlFrame::DecodePath(path) = frame {
                    match path {
                        OwnedPath::Index(index) => {
                            at(error, BinaryPath::Index(index), backend.diagnostics())
                        }
                        OwnedPath::Field(name) => {
                            at(error, BinaryPath::Field(&name), backend.diagnostics())
                        }
                    }
                } else {
                    error
                });
                continue;
            }
            let result = self.decode_frame(frame, backend, &mut value, &mut stack);
            if let Err(error) = result {
                failure = Some(error);
            }
        }
        if let Some(error) = failure {
            return Err(error);
        }
        value.ok_or_else(|| issue(SchemaIssueKind::InvalidDefinition))
    }

    ///
    /// # Parameters
    /// - `shape` (`PrimitiveShape`): Encoded-side structure required by this schema.
    /// - `depth` (`usize`): Nesting depth used to enforce a parser or schema bound.
    ///
    /// # Returns
    /// Type: `Result<JsonValue, BinaryError>`.
    fn primitive(
        &mut self,
        shape: PrimitiveShape,
        depth: usize,
        backend: &mut DecodeBackend,
    ) -> Result<DecodeNode, BinaryError> {
        use crate::schema::internal::parser::AssemblyKind as K;
        match shape {
            PrimitiveShape::Any => Err(issue(SchemaIssueKind::InvalidDefinition)),
            PrimitiveShape::Null => backend.make(K::Null, depth),
            PrimitiveShape::Boolean => match self.byte()? {
                FALSE => backend.make(K::Bool(false), depth),
                TRUE => backend.make(K::Bool(true), depth),
                tag => Err(BinaryError::InvalidTag(tag)),
            },
            PrimitiveShape::String => backend.make(K::String(self.text()?), depth),
            PrimitiveShape::Integer => self.number(false, depth, backend),
            PrimitiveShape::Number => self.number(true, depth, backend),
            PrimitiveShape::Binary => {
                let count = self.length()?;
                self.budget.collection(count)?;
                let bytes = self.raw(count)?;
                if matches!(backend, DecodeBackend::Native) {
                    return Ok(DecodeNode::Native(JsonValue::Array(
                        bytes
                            .iter()
                            .map(|byte| {
                                JsonValue::Number(serde_json::Number::from(u64::from(*byte)))
                            })
                            .collect(),
                    )));
                }
                let mut array = backend.make(K::Array, depth)?;
                for byte in bytes {
                    let child = child_depth(depth)?;
                    let mut buffer = std::fmt::NumBuffer::new();
                    let value = backend.make(K::Number(byte.format_into(&mut buffer)), child)?;
                    backend.append(&mut array, value, None)?;
                }
                Ok(array)
            }
        }
    }
    /// Read and decode the next numeric discriminant and its fixed-width payload.
    fn number(
        &mut self,
        allow_float: bool,
        depth: usize,
        backend: &mut DecodeBackend,
    ) -> Result<DecodeNode, BinaryError> {
        let tag = self.byte()?;
        self.number_payload(tag, allow_float, depth, backend)
    }
    /// Convert the selected signed, unsigned, or floating payload into the backend’s numeric node.
    fn number_payload(
        &mut self,
        tag: u8,
        allow_float: bool,
        depth: usize,
        backend: &mut DecodeBackend,
    ) -> Result<DecodeNode, BinaryError> {
        if tag > FLOAT || (tag == FLOAT && !allow_float) {
            return Err(BinaryError::InvalidTag(tag));
        }
        let mut bytes = [0; size_of::<u64>()];
        let length = bytes.len();
        bytes.copy_from_slice(self.raw(length)?);
        if matches!(backend, DecodeBackend::Native) {
            let number = match tag {
                SIGNED => serde_json::Number::from(i64::from_be_bytes(bytes)),
                UNSIGNED => serde_json::Number::from(u64::from_be_bytes(bytes)),
                FLOAT if allow_float => serde_json::Number::from_f64(f64::from_be_bytes(bytes))
                    .ok_or(BinaryError::InvalidNumber)?,
                _ => return Err(BinaryError::InvalidTag(tag)),
            };
            return Ok(DecodeNode::Native(JsonValue::Number(number)));
        }
        let mut signed_buffer = std::fmt::NumBuffer::new();
        let mut unsigned_buffer = std::fmt::NumBuffer::new();
        let mut float_buffer = [0u8; 24];
        let text = match tag {
            SIGNED => i64::from_be_bytes(bytes).format_into(&mut signed_buffer),
            UNSIGNED => u64::from_be_bytes(bytes).format_into(&mut unsigned_buffer),
            FLOAT if allow_float => {
                let float = f64::from_be_bytes(bytes);
                if !float.is_finite() {
                    return Err(BinaryError::InvalidNumber);
                }
                let mut remaining = float_buffer.as_mut_slice();
                serde_json::to_writer(&mut remaining, &float)
                    .map_err(|_| BinaryError::InvalidNumber)?;
                let used = 24 - remaining.len();
                std::str::from_utf8(float_buffer.get(..used).ok_or(BinaryError::InvalidNumber)?)
                    .map_err(|_| BinaryError::InvalidNumber)?
            }
            _ => return Err(BinaryError::InvalidTag(tag)),
        };
        backend.make(
            crate::schema::internal::parser::AssemblyKind::Number(text),
            depth,
        )
    }
}

///
/// # Parameters
/// - `value` (`&JsonValue`): Value read, transformed, encoded, or stored by this operation.
/// - `minimum` (`usize`): Lower bound enforced by this policy.
/// - `maximum` (`usize`): Upper bound enforced by this policy.
/// - `unit` (`StringLengthUnit`): The unit supplied to this operation.
///
/// # Returns
/// Type: `Result<(), BinaryError>`.
fn check_view_string_length(
    value: View<'_>,
    minimum: usize,
    maximum: usize,
    unit: StringLengthUnit,
) -> Result<(), BinaryError> {
    let text = value
        .as_str()
        .ok_or_else(|| view_mismatch(ValueKind::String, value))?;
    let length = match unit {
        StringLengthUnit::Utf8Bytes => text.len(),
        StringLengthUnit::UnicodeScalars => text.chars().count(),
        StringLengthUnit::Graphemes => return Err(BinaryError::UnsupportedGraphemeLength),
    };
    if length < minimum || length > maximum {
        Err(issue(SchemaIssueKind::OutOfRange))
    } else {
        Ok(())
    }
}
