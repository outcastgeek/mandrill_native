//! Dashboard data and search presentation helpers.

/// Projection of declared dashboard sections together with consumer-supplied state.
mod builders;
/// Dashboard action filtering and lookup helpers.
mod cards;
/// Effectful dashboard page assembly with fixed or page-derived section state.
mod page_builders;
/// Registered dashboard cards and pages, built lazily over consumer callbacks.
mod service;
pub use builders::*;
pub use page_builders::*;
pub use service::*;
/// Dashboard route, action, and search projection helpers.
mod helpers;
/// Dashboard page view models.
mod pages;
pub use cards::*;
pub use helpers::*;
pub use pages::*;

/// Search state displayed on a dashboard.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct DashboardSearchVM {
    /// Whether the search control is enabled by configuration.
    pub enabled: bool,
    /// Trimmed search input element ID supplied by the caller.
    pub id: String,
    /// Trimmed search form element ID supplied by the caller.
    pub form_id: String,
    /// Trimmed submitted search field name supplied by the caller.
    pub name: String,
    /// Byte-preserving search query, trimmed during construction.
    pub value: crate::commands::InputBytes,
    /// Search input placeholder text, trimmed during construction.
    pub placeholder: String,
    /// Accessible search label, with presenter fallback to the placeholder.
    pub aria_label: String,
    /// Search form destination; enabled presentation requires a nonblank value.
    pub action: String,
    /// Display label for the search keyboard shortcut.
    pub shortcut_label: String,
}

/// Inputs for constructing dashboard search state.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct DashboardSearchOptions {
    /// Whether the search control is enabled by configuration.
    pub enabled: bool,
    /// Search input element ID.
    pub id: String,
    /// Search form element ID.
    pub form_id: String,
    /// Submitted search field name.
    pub name: String,
    /// Byte-preserving search query, trimmed during construction.
    pub value: crate::commands::InputBytes,
    /// Search input placeholder text, trimmed during construction.
    pub placeholder: String,
    /// Accessible search label, with presenter fallback to the placeholder.
    pub aria_label: String,
    /// Search form destination; enabled presentation requires a nonblank value.
    pub action: String,
    /// Display label for the search keyboard shortcut.
    pub shortcut_label: String,
}

/// Short alias for the canonical dashboard search projection.
pub type VM = DashboardSearchVM;
/// Short alias for dashboard search construction options.
pub type SearchOptions = DashboardSearchOptions;

/// Construct search state, trimming whitespace without substituting hidden default identifiers.
#[must_use]
pub fn new_dashboard_search_vm(
    options: impl std::borrow::Borrow<DashboardSearchOptions>,
) -> DashboardSearchVM {
    let options: &DashboardSearchOptions = std::borrow::Borrow::borrow(&options);
    DashboardSearchVM {
        enabled: options.enabled,
        id: options.id.trim().to_owned(),
        form_id: options.form_id.trim().to_owned(),
        name: options.name.trim().to_owned(),
        value: options.value.trim(),
        placeholder: options.placeholder.trim().to_owned(),
        aria_label: options.aria_label.trim().to_owned(),
        action: options.action.trim().to_owned(),
        shortcut_label: options.shortcut_label.trim().to_owned(),
    }
}

/// Use the trimmed value when nonblank, otherwise return the trimmed fallback.
fn first_non_blank(value: &str, fallback: &str) -> String {
    if value.trim().is_empty() {
        fallback.trim().to_owned()
    } else {
        value.trim().to_owned()
    }
}

/// Whether search has an active destination.
#[must_use]
pub fn dashboard_search_enabled(search: &DashboardSearchVM) -> bool {
    search.enabled && !search.action.trim().is_empty()
}

/// Resolve the trimmed input name without substituting a hidden default.
#[must_use]
pub fn dashboard_search_name(search: &DashboardSearchVM) -> String {
    search.name.trim().to_owned()
}

/// Resolve the placeholder.
#[must_use]
pub fn dashboard_search_placeholder(search: &DashboardSearchVM, fallback: &str) -> String {
    first_non_blank(&search.placeholder, fallback)
}

/// Resolve the input label.
#[must_use]
pub fn dashboard_search_aria_label(search: &DashboardSearchVM, fallback: &str) -> String {
    if search.aria_label.trim().is_empty() {
        dashboard_search_placeholder(search, fallback)
    } else {
        search.aria_label.trim().to_owned()
    }
}

/// Resolve the shortcut label.
#[must_use]
pub fn dashboard_search_shortcut_label(search: &DashboardSearchVM, fallback: &str) -> String {
    first_non_blank(&search.shortcut_label, fallback)
}
