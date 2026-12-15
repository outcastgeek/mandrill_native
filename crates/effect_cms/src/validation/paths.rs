//! Validation path bindings and issue application.
//!
//! A consumer supplies path bindings that map a validated path (or a path segment) to the form
//! field identity and message key the presentation layer renders, and the owner
//! applies the best matching binding to an issue.
//!
//! # Matching rules
//!
//! - The lookup path is the issue path, falling back to the issue field.
//! - A binding whose resource or action is blank matches every resource or action;
//!   a non-blank one matches only its own.
//! - Matching bindings are ordered lexicographically by specificity: exact
//!   resource match before wildcard resource, exact action match before wildcard
//!   action, exact path equality before dotted/underscored segment prefix, and
//!   longer matching binding path before shorter. The first winner wins ties under
//!   a strict `specificity > best` comparison.
//! - Applying a binding replaces only non-blank members, and the message key is
//!   taken only when the issue has none.

use crate::definitions::{ResourceAction, ResourceKind};

use super::issues::{ValidationIssue, normalize};

/// One supplied path binding.
#[derive(Clone, Debug, Default)]
pub struct Binding {
    /// Resource kind this binding belongs to; blank matches every kind.
    pub resource: ResourceKind,
    /// Action this binding belongs to; blank matches every action.
    pub action: ResourceAction,
    /// Dotted path this binding covers.
    pub path: String,
    /// Field name to report.
    pub field: String,
    /// Input id to report.
    pub field_id: String,
    /// Field key to report.
    pub field_key: String,
    /// Section key to report.
    pub section_key: String,
    /// Message key to report.
    pub message_key: String,
}

/// The consumer-supplied binding catalog.
#[derive(Clone, Debug, Default)]
pub struct Catalog {
    /// Supplied bindings.
    pub bindings: Vec<Binding>,
}

/// The lookup subject for one catalog application.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct LookupOptions {
    /// Resource kind being rendered.
    pub resource: ResourceKind,
    /// Action being rendered.
    pub action: ResourceAction,
}

/// Lexicographic specificity ranking for a matching path binding.
#[derive(Clone, Copy, Debug, Eq, Ord, PartialEq, PartialOrd)]
struct MatchSpecificity {
    /// Whether the binding names the lookup resource explicitly rather than wildcard.
    exact_resource: bool,
    /// Whether the binding names the lookup action explicitly rather than wildcard.
    exact_action: bool,
    /// Whether the binding path equals the issue path rather than prefixing a segment.
    exact_path: bool,
    /// Byte length of the matched binding path.
    path_len: usize,
}

impl Catalog {
    /// The best binding for one issue, if the catalog supplies one.
    #[must_use]
    pub fn lookup(&self, issue: &ValidationIssue, options: &LookupOptions) -> Option<Binding> {
        let issue = normalize(issue.clone());
        let path = if issue.path.is_empty() {
            issue.field.trim().to_owned()
        } else {
            issue.path.trim().to_owned()
        };
        if path.is_empty() {
            return None;
        }
        let mut best: Option<(Binding, MatchSpecificity)> = None;
        for candidate in &self.bindings {
            let candidate = normalize_binding(candidate);
            if candidate.path.is_empty()
                || !resource_matches(&candidate.resource, &options.resource)
                || !action_matches(&candidate.action, &options.action)
            {
                continue;
            }
            let Some((exact_path, path_len)) = path_match(&candidate.path, &path) else {
                continue;
            };
            let specificity = MatchSpecificity {
                exact_resource: candidate.resource == options.resource,
                exact_action: candidate.action == options.action,
                exact_path,
                path_len,
            };
            let better = best
                .as_ref()
                .is_none_or(|(_binding, best_specificity)| specificity > *best_specificity);
            if better {
                best = Some((candidate, specificity));
            }
        }
        best.map(|(binding, _specificity)| binding)
    }

    /// Apply the best binding to one issue.
    #[must_use]
    pub fn apply(&self, issue: ValidationIssue, options: &LookupOptions) -> ValidationIssue {
        let issue = normalize(issue);
        let Some(binding) = self.lookup(&issue, options) else {
            return issue;
        };
        let mut issue = issue;
        if !binding.field.is_empty() {
            issue.field = binding.field;
        }
        if !binding.field_id.is_empty() {
            issue.field_id = binding.field_id;
        }
        if !binding.field_key.is_empty() {
            issue.field_key = binding.field_key;
        }
        if !binding.section_key.is_empty() {
            issue.section_key = binding.section_key;
        }
        if !binding.message_key.is_empty() && issue.message_key.is_empty() {
            issue.message_key = binding.message_key;
        }
        normalize(issue)
    }

    /// Apply the best binding to every issue.
    #[must_use]
    pub fn apply_all(
        &self,
        source: &[ValidationIssue],
        options: &LookupOptions,
    ) -> Vec<ValidationIssue> {
        source
            .iter()
            .cloned()
            .map(|issue| self.apply(issue, options))
            .collect()
    }
}

/// Trim a binding's members and fill its defaulted identity.
fn normalize_binding(binding: &Binding) -> Binding {
    let mut binding = binding.clone();
    binding.path = binding.path.trim().trim_matches('.').to_owned();
    binding.field = binding.field.trim().to_owned();
    binding.field_id = binding.field_id.trim().to_owned();
    binding.field_key = binding.field_key.trim().to_owned();
    binding.section_key = binding.section_key.trim().to_owned();
    binding.message_key = binding.message_key.trim().to_owned();
    if binding.field.is_empty() {
        binding.field = binding.field_key.clone();
    }
    if binding.field_id.is_empty() {
        binding.field_id = binding.field.clone();
    }
    binding
}

/// Whether a binding's resource selector admits the lookup resource.
fn resource_matches(binding: &ResourceKind, target: &ResourceKind) -> bool {
    binding.as_str().is_empty() || binding == target
}

/// Whether a binding's action selector admits the lookup action.
fn action_matches(binding: &ResourceAction, target: &ResourceAction) -> bool {
    binding.as_str().is_empty() || binding == target
}

/// Match a binding path against an issue path, returning `(exact_path, path_len)`.
fn path_match(binding_path: &str, issue_path: &str) -> Option<(bool, usize)> {
    let binding_path = binding_path.trim().trim_matches('.');
    let issue_path = issue_path.trim().trim_matches('.');
    if binding_path.is_empty() || issue_path.is_empty() {
        return None;
    }
    if binding_path == issue_path {
        return Some((true, binding_path.len()));
    }
    if issue_path
        .strip_prefix(binding_path)
        .is_some_and(|rest| rest.starts_with('.') || rest.starts_with('_'))
    {
        return Some((false, binding_path.len()));
    }
    None
}
