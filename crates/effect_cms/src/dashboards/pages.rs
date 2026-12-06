//! Dashboard presentation records shared by definition-backed and content-specific pages.

use super::DashboardSearchVM;
use crate::definitions::{
    DashboardActionLocation, ResourceKind, ResourceRouteSet, ResourceSectionKey, ResourceViewMode,
    SharedList,
};
use crate::rendering::{ListPaginationVM, ResourceItemActionKind, ResourceListItemVM};
use crate::routing::{ManagementBreadcrumbVM, ManagementPageMeta};

#[derive(Clone, Debug, Default)]
/// Navigable dashboard action with a consumer-selected placement.
pub struct ActionVM {
    /// Display text presented to the reader.
    pub label: String,
    /// Destination URL for this navigation control.
    pub href: String,
    /// Icon selector interpreted by the dashboard presenter.
    pub icon: String,
    /// Placement selected for this action.
    pub location: DashboardActionLocation,
}
/// Dashboard-facing alias for a navigable action.
pub type DashboardActionVM = ActionVM;
#[derive(Clone, Debug, Default, Eq, Hash, Ord, PartialEq, PartialOrd)]
/// Open icon identifier used by dashboard statistic presenters.
pub struct DashboardStatIcon(
    /// Icon key supplied to the dashboard presenter.
    pub String,
);
#[derive(Clone, Debug, Default)]
/// Already formatted label and value for one dashboard statistic.
pub struct DashboardStatVM {
    /// Stable identifier used to correlate this projected value with its definition.
    pub key: String,
    /// Display text presented to the reader.
    pub label: String,
    /// Already formatted value for display.
    pub value: String,
    /// Icon selector interpreted by the dashboard presenter.
    pub icon: DashboardStatIcon,
}
/// Presenter icon key for the calendar statistic.
pub const DASHBOARD_STAT_ICON_CALENDAR: &str = "calendar";
/// Presenter icon key for the check statistic.
pub const DASHBOARD_STAT_ICON_CHECK: &str = "check";
/// Presenter icon key for the comment statistic.
pub const DASHBOARD_STAT_ICON_COMMENT: &str = "comment";
/// Presenter icon key for the draft statistic.
pub const DASHBOARD_STAT_ICON_DRAFT: &str = "draft";
/// Presenter icon key for the media statistic.
pub const DASHBOARD_STAT_ICON_MEDIA: &str = "media";
/// Presenter icon key for the settings statistic.
pub const DASHBOARD_STAT_ICON_SETTINGS: &str = "settings";
#[derive(Clone, Debug, Default, Eq, Hash, Ord, PartialEq, PartialOrd)]
/// Open layout selector interpreted by dashboard renderers.
pub struct DashboardLayout(
    /// Layout key supplied to the dashboard renderer.
    pub String,
);
/// Empty selector requesting the default dashboard layout.
pub const DASHBOARD_LAYOUT_DEFAULT: &str = "";
/// Layout selector requesting the media workbench presentation.
pub const DASHBOARD_LAYOUT_MEDIA_WORKBENCH: &str = "media-workbench";
#[derive(Clone, Debug, Default, Eq, Hash, Ord, PartialEq, PartialOrd)]
/// Open styling selector for a badge attached to a dashboard row.
pub struct DashboardRowBadgeVariant(
    /// Badge styling key supplied to the row presenter.
    pub String,
);
/// Badge styling selector carrying the "status-positive" presentation value.
pub const DASHBOARD_ROW_BADGE_VARIANT_STATUS_POSITIVE: &str = "status-positive";
/// Badge styling selector carrying the "status-muted" presentation value.
pub const DASHBOARD_ROW_BADGE_VARIANT_STATUS_MUTED: &str = "status-muted";
/// Badge styling selector carrying the "outline" presentation value.
pub const DASHBOARD_ROW_BADGE_VARIANT_OUTLINE: &str = "outline";
/// Badge styling selector carrying the "secondary" presentation value.
pub const DASHBOARD_ROW_BADGE_VARIANT_SECONDARY: &str = "secondary";
#[derive(Clone, Debug, Default)]
/// Pagination state carrying the destination base and query parameter.
pub struct DashboardPaginationVM {
    /// Base destination used when building page links.
    pub base_href: String,
    /// Query parameter carrying the selected page.
    pub page_param: String,
    /// Selected page number.
    pub current_page: i64,
    /// Number of available pages.
    pub total_pages: i64,
}
#[derive(Clone, Debug, Default)]
/// Row section including its empty state, action, and pagination.
pub struct DashboardListSectionVM {
    /// Heading displayed for this dashboard content.
    pub title: String,
    /// Section-level navigation action.
    pub action: ActionVM,
    /// Heading displayed when the row collection has no content.
    pub empty_title: String,
    /// Explanation displayed with the empty-state heading.
    pub empty_description: String,
    /// Page navigation state for this collection.
    pub pagination: DashboardPaginationVM,
    /// Shared presented rows when a collection is supplied.
    pub rows: Option<SharedList<DashboardRowVM>>,
}
#[derive(Clone, Debug, Default)]
/// One label/value pair in a dashboard summary.
pub struct DashboardSummaryRowVM {
    /// Display text presented to the reader.
    pub label: String,
    /// Already formatted value for display.
    pub value: String,
}
#[derive(Clone, Debug, Default)]
/// Titled collection of summary label/value pairs.
pub struct DashboardSummarySectionVM {
    /// Heading displayed for this dashboard content.
    pub title: String,
    /// Shared presented rows when a collection is supplied.
    pub rows: Option<SharedList<DashboardSummaryRowVM>>,
}
#[derive(Clone, Debug, Default)]
/// Primary and secondary metric text with an optional badge string.
pub struct DashboardMetricItemVM {
    /// Primary metric text.
    pub primary: String,
    /// Supporting metric text.
    pub secondary: String,
    /// Badge text accompanying the metric.
    pub badge: String,
}
#[derive(Clone, Debug, Default)]
/// Metric collection with an empty-state label and pagination.
pub struct DashboardMetricSectionVM {
    /// Heading displayed for this dashboard content.
    pub title: String,
    /// Shared presented items when a collection is supplied.
    pub items: Option<SharedList<DashboardMetricItemVM>>,
    /// Message displayed when no metric items are available.
    pub empty_text: String,
    /// Page navigation state for this collection.
    pub pagination: DashboardPaginationVM,
}
#[derive(Clone, Debug, Default)]
/// Titled collection of dashboard tool actions.
pub struct DashboardToolSectionVM {
    /// Heading displayed for this dashboard content.
    pub title: String,
    /// Shared actions offered for this dashboard content.
    pub actions: Option<SharedList<ActionVM>>,
}
#[derive(Clone, Debug, Default)]
/// Filter destination with selected state and formatted count.
pub struct DashboardFilterChipVM {
    /// Display text presented to the reader.
    pub label: String,
    /// Destination URL for this navigation control.
    pub href: String,
    /// Whether this filter represents the selected state.
    pub active: bool,
    /// Already formatted count associated with the filter.
    pub count: String,
}
#[derive(Clone, Debug, Default)]
/// Presented badge label paired with its styling selector.
pub struct DashboardRowBadgeVM {
    /// Display text presented to the reader.
    pub label: String,
    /// Styling selector interpreted by badge rendering.
    pub variant: DashboardRowBadgeVariant,
}
#[derive(Clone, Debug, Default)]
/// Row-level action with destination and optional confirmation text.
pub struct DashboardRowActionVM {
    /// Resource or action classification carried through to rendering.
    pub kind: ResourceItemActionKind,
    /// Display text presented to the reader.
    pub label: String,
    /// Destination URL for this navigation control.
    pub href: String,
    /// Confirmation prompt associated with the action.
    pub confirm_message: String,
}
#[derive(Clone, Debug, Default)]
/// Dashboard row combining linked content, preview, metadata, badges, and actions.
pub struct DashboardRowVM {
    /// Heading displayed for this dashboard content.
    pub title: String,
    /// Navigation destination attached to the row title.
    pub title_href: String,
    /// Supporting text below the row title.
    pub secondary_text: String,
    /// Additional row metadata text.
    pub meta_text: String,
    /// Text presented at the trailing edge of the row.
    pub trailing_text: String,
    /// URL used to load the row preview.
    pub preview_url: String,
    /// Alternative text for the preview image.
    pub preview_alt: String,
    /// Preview classification interpreted by media presenters.
    pub preview_kind: String,
    /// Shared badge collection attached to this row.
    pub badges: Option<SharedList<DashboardRowBadgeVM>>,
    /// Shared actions offered for this dashboard content.
    pub actions: Option<SharedList<DashboardRowActionVM>>,
}
#[derive(Clone, Debug, Default)]
/// Page metadata and action collections shared by content dashboard shells.
pub struct ContentDashboardShellVM {
    /// Management title and breadcrumb metadata for the page shell.
    pub page_meta: ManagementPageMeta,
    /// Actions presented in the dashboard header.
    pub header_actions: Option<SharedList<ActionVM>>,
    /// Actions presented in the dashboard tools area.
    pub tool_actions: Option<SharedList<ActionVM>>,
}
#[derive(Clone, Debug, Default)]
/// Complete content dashboard projection consumed by layout rendering.
pub struct ContentDashboardPageVM {
    /// Layout selector for the complete content dashboard.
    pub layout: DashboardLayout,
    /// Management title and breadcrumb metadata for the page shell.
    pub page_meta: ManagementPageMeta,
    /// Actions presented in the dashboard header.
    pub header_actions: Option<SharedList<ActionVM>>,
    /// Search form and query state projected for this dashboard.
    pub search: DashboardSearchVM,
    /// Shared filter-chip collection.
    pub filters: Option<SharedList<DashboardFilterChipVM>>,
    /// CSS grid classes selected for the statistics area.
    pub stats_grid_class: String,
    /// Shared collection of formatted statistics.
    pub stats: Option<SharedList<DashboardStatVM>>,
    /// Main row collection and its empty/pagination state.
    pub primary_section: DashboardListSectionVM,
    /// Optional secondary metric collection.
    pub metric_section: Option<DashboardMetricSectionVM>,
    /// Summary label/value collection.
    pub summary_section: DashboardSummarySectionVM,
    /// Tool action collection.
    pub tool_section: DashboardToolSectionVM,
}
#[derive(Clone, Debug, Default)]
/// Resource navigation card for a dashboard landing page.
pub struct DashboardCardVM {
    /// Resource or action classification carried through to rendering.
    pub kind: ResourceKind,
    /// Heading displayed for this dashboard content.
    pub title: String,
    /// Supporting description presented with the heading or value.
    pub description: String,
    /// Destination URL for this navigation control.
    pub href: String,
}
#[derive(Clone, Debug, Default)]
/// Definition-backed metric with a stable key and descriptive display text.
pub struct ResourceDashboardMetricVM {
    /// Stable identifier used to correlate this projected value with its definition.
    pub key: String,
    /// Display text presented to the reader.
    pub label: String,
    /// Already formatted value for display.
    pub value: String,
    /// Supporting description presented with the heading or value.
    pub description: String,
}
#[derive(Clone, Debug, Default)]
/// Resource section containing metrics, paginated items, and navigation actions.
pub struct ResourceDashboardSectionVM {
    /// Stable identifier used to correlate this projected value with its definition.
    pub key: ResourceSectionKey,
    /// Heading displayed for this dashboard content.
    pub title: String,
    /// Supporting description presented with the heading or value.
    pub description: String,
    /// Shared definition-backed metric projections.
    pub metrics: Option<SharedList<ResourceDashboardMetricVM>>,
    /// Page navigation state for this collection.
    pub pagination: ListPaginationVM,
    /// Shared presented items when a collection is supplied.
    pub items: Option<SharedList<ResourceListItemVM>>,
    /// Shared actions offered for this dashboard content.
    pub actions: Option<SharedList<ActionVM>>,
}
#[derive(Clone, Debug, Default)]
/// Definition-backed dashboard page with routes, search state, and sections.
pub struct ResourceDashboardPageVM {
    /// Resource or action classification carried through to rendering.
    pub kind: ResourceKind,
    /// Resource view mode used to assemble this dashboard.
    pub mode: ResourceViewMode,
    /// Heading displayed for this dashboard content.
    pub title: String,
    /// Supporting text beneath the page title.
    pub subtitle: String,
    /// Management breadcrumb trail for this page.
    pub breadcrumb: ManagementBreadcrumbVM,
    /// Resolved resource destinations available to the page.
    pub routes: ResourceRouteSet,
    /// Shared actions offered for this dashboard content.
    pub actions: Option<SharedList<ActionVM>>,
    /// Search form and query state projected for this dashboard.
    pub search: DashboardSearchVM,
    /// Shared dashboard sections in presentation order.
    pub sections: Option<SharedList<ResourceDashboardSectionVM>>,
}

/// Dashboard-facing alias for the management breadcrumb projection.
pub type BreadcrumbVM = ManagementBreadcrumbVM;
