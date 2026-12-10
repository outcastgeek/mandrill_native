//! Lazy recursive schema preparation.

use crate::schema::{
    ParseLimits, SchemaAst, SchemaIssue, SchemaIssueKind, SchemaResource, SchemaShape,
};
use std::collections::BTreeSet;

#[derive(Clone, Copy)]
/// Typed prepared structure used by schema internal preparation.
pub struct PreparedStructure {
    /// Arena nodes or shared invocation node counter retained for this operation.
    nodes: usize,
    /// Current schema traversal depth, independent of encoded JSON container depth.
    depth: usize,
}

impl PreparedStructure {
    /// # Parameters
    /// - `limits` (`ParseLimits`): Explicit resource bounds enforced while processing this input.
    ///
    /// # Returns
    /// Type: `Result<(), SchemaIssue>`.
    pub(crate) const fn within(self, limits: ParseLimits) -> Result<(), SchemaIssue> {
        if self.nodes > limits.nodes.get() {
            return Err(SchemaIssue::new(SchemaIssueKind::LimitExceeded {
                resource: SchemaResource::Steps,
            }));
        }
        if self.depth > limits.depth.get() {
            return Err(SchemaIssue::new(SchemaIssueKind::LimitExceeded {
                resource: SchemaResource::Depth,
            }));
        }
        Ok(())
    }
}

/// Variants of frame used by schema internal preparation.
enum Frame {
    /// Preparation traversal first entering a schema node before its children.
    Enter(
        /** Preparation traversal first entering a schema node before its children. */ SchemaAst,
        /** Recorded count or zero-based position used by this structural traversal branch. */
        usize,
    ),
    /// Preparation traversal leaving a node after all its children have been processed.
    Leave(
        /** Recorded count or zero-based position used by this structural traversal branch. */
        usize,
    ),
}

/// Preparation counts every acyclic occurrence, including shared nodes.
/// A back-edge terminates at the recursive reference; value parsing still
/// applies its depth and node limits to each actual recursive value.
///
/// # Parameters
/// - `root` (`&SchemaAst`): The root supplied to this operation.
/// - `limits` (`ParseLimits`): Explicit resource bounds enforced while processing this input.
///
/// # Returns
/// Type: `Result<PreparedStructure, SchemaIssue>`.
pub fn prepare_structure(
    root: &SchemaAst,
    limits: ParseLimits,
) -> Result<PreparedStructure, SchemaIssue> {
    let mut stack = vec![Frame::Enter(root.clone(), 1)];
    let mut active = BTreeSet::new();
    let mut nodes = 0usize;
    let mut depth = 0usize;
    while let Some(frame) = stack.pop() {
        match frame {
            Frame::Leave(identity) => {
                active.remove(&identity);
            }
            Frame::Enter(schema, current_depth) => {
                nodes = nodes
                    .checked_add(1)
                    .ok_or_else(|| limit(SchemaResource::Steps))?;
                if nodes > limits.nodes.get() {
                    return Err(limit(SchemaResource::Steps));
                }
                if current_depth > limits.depth.get() {
                    return Err(limit(SchemaResource::Depth));
                }
                depth = depth.max(current_depth);
                let identity = schema.identity();
                if !active.insert(identity) {
                    continue;
                }
                stack.push(Frame::Leave(identity));
                let has_children = has_child_schemas(&schema);
                let child_depth = if has_children {
                    current_depth
                        .checked_add(1)
                        .ok_or_else(|| limit(SchemaResource::Depth))?
                } else {
                    current_depth
                };
                push_child_schemas(&schema, child_depth, &mut stack)?;
            }
        }
    }
    Ok(PreparedStructure { nodes, depth })
}

/// Adds direct encoded-side child schemas to the explicit preparation traversal.
fn push_child_schemas(
    schema: &SchemaAst,
    child_depth: usize,
    stack: &mut Vec<Frame>,
) -> Result<(), SchemaIssue> {
    match schema.shape() {
        SchemaShape::Opaque | SchemaShape::Primitive(_) | SchemaShape::Literal(_) => {}
        SchemaShape::Sequence { element, .. } => {
            stack.push(Frame::Enter(element.clone(), child_depth));
        }
        SchemaShape::Tuple(elements) | SchemaShape::Union(elements) => {
            for element in elements.iter().rev() {
                stack.push(Frame::Enter(element.clone(), child_depth));
            }
        }
        SchemaShape::Object { properties, .. } => {
            let mut names = BTreeSet::new();
            for property in properties.iter().rev() {
                if !names.insert(property.name()) {
                    return Err(SchemaIssue::new(SchemaIssueKind::InvalidDefinition));
                }
                stack.push(Frame::Enter(property.schema().clone(), child_depth));
            }
        }
        SchemaShape::Reference(reference) => {
            let target = reference
                .resolve()
                .ok_or_else(|| SchemaIssue::new(SchemaIssueKind::InvalidDefinition))?;
            stack.push(Frame::Enter(target, child_depth));
        }
        SchemaShape::Checked { source, name } => {
            if name.is_empty() {
                return Err(SchemaIssue::new(SchemaIssueKind::InvalidDefinition));
            }
            stack.push(Frame::Enter(source.clone(), child_depth));
        }
        SchemaShape::IntegerRange {
            source,
            minimum,
            maximum,
        } => {
            if minimum > maximum {
                return Err(SchemaIssue::new(SchemaIssueKind::InvalidDefinition));
            }
            stack.push(Frame::Enter(source.clone(), child_depth));
        }
        SchemaShape::UnsignedRange {
            source,
            minimum,
            maximum,
        } => {
            if minimum > maximum {
                return Err(SchemaIssue::new(SchemaIssueKind::InvalidDefinition));
            }
            stack.push(Frame::Enter(source.clone(), child_depth));
        }
        SchemaShape::StringLength {
            source,
            minimum,
            maximum,
            ..
        } => {
            if minimum > maximum {
                return Err(SchemaIssue::new(SchemaIssueKind::InvalidDefinition));
            }
            stack.push(Frame::Enter(source.clone(), child_depth));
        }
        SchemaShape::StringPattern { source, .. } | SchemaShape::EncodedView(source) => {
            stack.push(Frame::Enter(source.clone(), child_depth));
        }
    }
    Ok(())
}

/// Reports whether the selected encoded shape contains nested schemas requiring traversal.
fn has_child_schemas(schema: &SchemaAst) -> bool {
    if matches!(
        schema.shape(),
        SchemaShape::Opaque | SchemaShape::Primitive(_) | SchemaShape::Literal(_)
    ) {
        false
    } else if let SchemaShape::Tuple(items) | SchemaShape::Union(items) = schema.shape() {
        !items.is_empty()
    } else if let SchemaShape::Object { properties, .. } = schema.shape() {
        !properties.is_empty()
    } else {
        true
    }
}

///
/// # Parameters
/// - `resource` (`SchemaResource`): The resource supplied to this operation.
///
/// # Returns
/// Type: `SchemaIssue`.
/// Returns `SchemaIssue`.
const fn limit(resource: SchemaResource) -> SchemaIssue {
    SchemaIssue::new(SchemaIssueKind::LimitExceeded { resource })
}
