//! Resource pages: canonical values, `effect_html` composition, publication and SSE.
/// Prepared region-backed HTML reply helpers for definition pages.
mod prepared_reply;
/// Resource-specific renderer callbacks; all page and field DTOs remain canonical.
mod render_contracts;
/// Dashboard page content and preview components.
mod render_dashboard;
/// Resource form controls, validation feedback, and media preview components.
mod render_form;
/// Pure projections from resource page values to component props and attributes.
mod render_helpers;
/// List page and card components.
mod render_list;
/// Top-level resource page shell composition.
mod render_pages;
/// Concrete page publication over canonical page values and optional consumer shells.
mod renderer;
/// Form-value helpers over the canonical initialized form snapshot.
mod request;
/// Search replacement and ordered pagination patches over the native reply body.
mod search_sse;
pub use crate::dashboards::{ContentDashboardPageVM, ResourceDashboardPageVM};
pub use crate::forms::{
    ResourceFieldOptionVM, ResourceFieldVM, ResourceFormPageVM, ResourceFormSectionVM,
};
pub use crate::rendering::{
    ResourceDetailPageVM, ResourceDetailSectionVM, ResourceListItemVM, ResourceListPageVM,
    ResourceListSectionVM,
};
pub use prepared_reply::*;
pub use render_contracts::*;
pub use render_dashboard::*;
pub use render_form::*;
pub use render_helpers::*;
pub use render_list::*;
pub use render_pages::*;
pub use renderer::*;
pub use request::*;
pub use search_sse::*;
