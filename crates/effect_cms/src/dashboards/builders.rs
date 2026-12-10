//! Projection of declared dashboard sections together with consumer-supplied state.

use std::sync::Arc;

use super::{ActionVM, ResourceDashboardMetricVM, ResourceDashboardSectionVM};
use crate::definitions::{
    Registry, ResourceDashboardDefinition, ResourceKind, ResourceSectionKey, SharedList, SharedMap,
};
use crate::localization::TranslateKeyFunc;
use crate::rendering::{ListPaginationVM, ResourceListItemVM};
use effect::{Effect, effect_sync};

#[derive(Clone, Debug, Default)]
/// Consumer-supplied section content and optional heading overrides joined to dashboard declarations.
pub struct ResourceDashboardSectionState {
    /// Optional section title override preferred over the translated declaration key.
    pub title: String,
    /// Optional description override preferred over the translated declaration key.
    pub description: String,
    /// Optional shared metric projections for this section.
    pub metrics: Option<SharedList<ResourceDashboardMetricVM>>,
    /// Pagination state associated with section items.
    pub pagination: ListPaginationVM,
    /// Optional shared resource items for this section.
    pub items: Option<SharedList<ResourceListItemVM>>,
    /// Optional shared section navigation actions.
    pub actions: Option<SharedList<ActionVM>>,
}

/// Optional shared section-state map indexed by declared section keys.
pub type ResourceDashboardState =
    Option<SharedMap<ResourceSectionKey, ResourceDashboardSectionState>>;

/// Project declared sections in order, preferring supplied headings and retaining sections with state or content.
fn sections<C>(
    context: &C,
    definition: &ResourceDashboardDefinition,
    state: &ResourceDashboardState,
    translate: Option<&TranslateKeyFunc<C>>,
) -> Option<SharedList<ResourceDashboardSectionVM>> {
    definition.sections.with(|declared| {
        if declared.is_empty() {
            return None;
        }
        let text = |preferred: &str, key: &str| {
            let trimmed = preferred.trim();
            if !trimmed.is_empty() {
                return trimmed.to_owned();
            }
            translate
                .map_or_else(
                    || key.trim().to_owned(),
                    |translate| translate(context, key),
                )
                .trim()
                .to_owned()
        };
        let mut built = Vec::with_capacity(declared.len());
        for def in declared {
            let value = state.as_ref().and_then(|state| state.get(&def.key));
            let exists = value.is_some();
            let value = value.unwrap_or_default();
            let title = text(&value.title, &def.title_key);
            let description = text(&value.description, &def.description_key);
            let section = ResourceDashboardSectionVM {
                key: def.key.clone(),
                title,
                description,
                metrics: value.metrics,
                pagination: value.pagination,
                items: value.items,
                actions: value.actions,
            };
            if exists
                || section.metrics.as_ref().is_some_and(|v| !v.is_empty())
                || section.items.as_ref().is_some_and(|v| !v.is_empty())
                || section.actions.as_ref().is_some_and(|v| !v.is_empty())
            {
                built.push(section);
            }
        }
        Some(SharedList::new(built))
    })
}

/// Build sections from a declaration and supplied state.
pub fn build_resource_dashboard_sections<
    C: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
>(
    context: Arc<C>,
    definition: ResourceDashboardDefinition,
    state: ResourceDashboardState,
    translate: Option<TranslateKeyFunc<C>>,
) -> Effect<Option<SharedList<ResourceDashboardSectionVM>>, E, R> {
    effect_sync! { body: move || sections(context.as_ref(), &definition, &state, translate.as_ref()) }
}

/// Build sections from a registered declaration.
pub fn build_resource_dashboard_sections_for_kind<
    C: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
>(
    context: Arc<C>,
    resources: Arc<dyn Registry + Send + Sync>,
    kind: ResourceKind,
    state: ResourceDashboardState,
    translate: Option<TranslateKeyFunc<C>>,
) -> Effect<Option<SharedList<ResourceDashboardSectionVM>>, E, R> {
    effect_sync! {
        body: move || {
            let mut built = None;
            let _ = resources.visit_definition(&kind, &mut |definition| {
                built = sections(context.as_ref(), &definition.dashboard, &state, translate.as_ref());
            });
            built
        }
    }
}
