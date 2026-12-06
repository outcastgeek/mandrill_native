//! Resource pages: canonical values, Maud composition, publication and SSE.
mod prepared_reply;
/// Resource-specific renderer callbacks; all page and field DTOs remain canonical.
mod render_contracts;
mod render_dashboard;
mod render_form;
mod render_helpers;
mod render_list;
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
