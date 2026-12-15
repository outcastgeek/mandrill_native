//! Dashboard route, action, and search projection helpers.

use std::collections::BTreeMap;
use std::sync::Arc;

use effect::{Effect, effect_sync};
use effect_server::Request;

use super::{ActionVM, DashboardSearchOptions, DashboardSearchVM, new_dashboard_search_vm};
use crate::definitions::{
    self, ResourceDashboardActionDefinition, ResourceDefinition, ResourceRouteSlot,
};
use crate::localization::TranslateKeyFunc;
use crate::queries::{self, ResourceListQuery};

/// Builds a dashboard route for an optional request.
pub type DashboardRoutePath =
    Arc<dyn Fn(Option<&Request>, &str, &[(String, String)]) -> String + Send + Sync + 'static>;

/// Return the first non-blank trimmed slice, or an empty string.
fn first_non_blank_str(values: &[&str]) -> String {
    values
        .iter()
        .map(|value| value.trim())
        .find(|value| !value.is_empty())
        .map_or_else(String::new, str::to_owned)
}

/// Select a route name for an action slot.
#[must_use]
pub fn dashboard_action_route_name(
    definition: &ResourceDefinition,
    slot: &ResourceRouteSlot,
) -> String {
    let m = &definition.management_routes;
    let p = &definition.public_routes;
    match slot.as_str() {
        definitions::RESOURCE_ROUTE_SLOT_DASHBOARD => first_non_blank_str(&[
            m.dashboard.as_str(),
            p.dashboard.as_str(),
            m.list.as_str(),
            p.list.as_str(),
        ]),
        definitions::RESOURCE_ROUTE_SLOT_LIST => {
            first_non_blank_str(&[m.list.as_str(), p.list.as_str()])
        }
        definitions::RESOURCE_ROUTE_SLOT_DETAIL => {
            first_non_blank_str(&[m.detail.as_str(), p.detail.as_str()])
        }
        definitions::RESOURCE_ROUTE_SLOT_NEW => {
            first_non_blank_str(&[m.new.as_str(), p.new.as_str()])
        }
        definitions::RESOURCE_ROUTE_SLOT_NEW_POST => {
            first_non_blank_str(&[m.new_post.as_str(), p.new_post.as_str()])
        }
        definitions::RESOURCE_ROUTE_SLOT_EDIT => {
            first_non_blank_str(&[m.edit.as_str(), p.edit.as_str()])
        }
        definitions::RESOURCE_ROUTE_SLOT_EDIT_POST => {
            first_non_blank_str(&[m.edit_post.as_str(), p.edit_post.as_str()])
        }
        definitions::RESOURCE_ROUTE_SLOT_DELETE => {
            first_non_blank_str(&[m.delete.as_str(), p.delete.as_str()])
        }
        _ => String::new(),
    }
}

/// Resolve the target URL for one declared dashboard action.
fn action_href(
    request: Option<&Request>,
    definition: &ResourceDefinition,
    action: &ResourceDashboardActionDefinition,
    route_path: Option<&DashboardRoutePath>,
) -> String {
    let mut route = action.route_name.trim().to_owned();
    if route.is_empty() {
        route = dashboard_action_route_name(definition, &action.route_slot);
    }
    if route.is_empty() {
        return String::new();
    }
    if definitions::resource_uses_unified_management_routes(definition)
        && action.route_slot.as_str() == definitions::RESOURCE_ROUTE_SLOT_LIST
        && action.route_name.is_empty()
        && action.filters.is_empty()
        && route
            == dashboard_action_route_name(
                definition,
                &ResourceRouteSlot::new(definitions::RESOURCE_ROUTE_SLOT_DASHBOARD),
            )
    {
        return String::new();
    }
    let base = route_path.map_or_else(|| route.clone(), |path| path(request, &route, &[]));
    if action.filters.is_empty() {
        return base;
    }
    let mut query: crate::queries::QueryValues = BTreeMap::new();
    definition.filters.with(|declared_filters| {
        action.filters.with(|action_filters| {
            for filter in action_filters {
                if let Some(declared) = declared_filters
                    .iter()
                    .rev()
                    .find(|candidate| candidate.key == filter.key)
                {
                    let param = queries::filter_query_param(declared);
                    let value = filter.value.as_str().trim();
                    if value.is_empty() {
                        query.remove(param.as_bytes());
                    } else {
                        query.insert(param.into(), vec![value.into()]);
                    }
                }
            }
        });
    });
    queries::append_encoded_query(&base, &query)
}

/// Resolve an action target lazily.
pub fn dashboard_action_href<E: Send + 'static, R: Send + Sync + 'static>(
    request: Option<Request>,
    definition: ResourceDefinition,
    action: ResourceDashboardActionDefinition,
    route_path: Option<DashboardRoutePath>,
) -> Effect<String, E, R> {
    effect_sync! { body: move || action_href(request.as_ref(), &definition, &action, route_path.as_ref()) }
}

/// Synchronously project declared dashboard actions with resolved targets and labels.
pub(super) fn build_dashboard_actions_sync<C>(
    context: &C,
    request: Option<&Request>,
    definition: &ResourceDefinition,
    route_path: Option<&DashboardRoutePath>,
    translate: Option<&TranslateKeyFunc<C>>,
) -> Vec<ActionVM> {
    definition.dashboard_actions.with(|declared| {
        let mut actions = Vec::with_capacity(declared.len());
        for action in declared {
            let href = action_href(request, definition, action, route_path);
            if href.is_empty() {
                continue;
            }
            let label = translate.map_or_else(
                || action.label_key.trim().to_owned(),
                |f| f(context, &action.label_key),
            );
            actions.push(ActionVM {
                label,
                href,
                icon: action.icon.trim().to_owned(),
                location: action.location.clone(),
            });
        }
        actions
    })
}

/// Build the declared dashboard actions lazily.
pub fn build_dashboard_actions<
    C: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
>(
    context: Arc<C>,
    request: Option<Request>,
    definition: ResourceDefinition,
    route_path: Option<DashboardRoutePath>,
    translate: Option<TranslateKeyFunc<C>>,
) -> Effect<Vec<ActionVM>, E, R> {
    effect_sync! {
        body: move || build_dashboard_actions_sync(
            context.as_ref(),
            request.as_ref(),
            &definition,
            route_path.as_ref(),
            translate.as_ref(),
        )
    }
}

/// Read the dashboard search query.
#[must_use]
pub fn dashboard_search_query_value(request: Option<&Request>) -> crate::commands::InputBytes {
    request.map_or_else(crate::commands::InputBytes::default, |request| {
        queries::request_query_value(request, queries::SEARCH_QUERY_PARAM)
    })
}

/// Resolve the dashboard search form action target from a route name or request path.
fn search_action(
    request: Option<&Request>,
    route: &str,
    route_path: Option<&DashboardRoutePath>,
) -> String {
    if !route.trim().is_empty()
        && let Some(path) = route_path
    {
        let href = path(request, route, &[]);
        if !href.trim().is_empty() {
            return href.trim().to_owned();
        }
    }
    request.map_or_else(String::new, |r| r.uri().path().trim().to_owned())
}

/// Resolve the dashboard search target lazily.
pub fn dashboard_search_action<E: Send + 'static, R: Send + Sync + 'static>(
    request: Option<Request>,
    route: String,
    route_path: Option<DashboardRoutePath>,
) -> Effect<String, E, R> {
    effect_sync! { body: move || search_action(request.as_ref(), &route, route_path.as_ref()) }
}

/// Synchronously build resource-specific dashboard search state from definition and query inputs.
pub(super) fn resource_dashboard_search_vm_sync<C>(
    context: &C,
    request: Option<&Request>,
    definition: &ResourceDefinition,
    query: &ResourceListQuery,
    route_path: Option<&DashboardRoutePath>,
    translate: Option<&TranslateKeyFunc<C>>,
) -> DashboardSearchVM {
    let route = first_non_blank_str(&[
        definition.management_routes.dashboard.as_str(),
        definition.management_routes.list.as_str(),
    ]);
    let action = search_action(request, &route, route_path);
    let trimmed_search = query.search.trim();
    let value = if trimmed_search.is_empty() {
        dashboard_search_query_value(request)
    } else {
        trimmed_search
    };
    let label = |key: &str| {
        let translated = translate.map_or_else(|| key.to_owned(), |f| f(context, key));
        let trimmed = translated.trim();
        if trimmed.is_empty() {
            key.to_owned()
        } else {
            trimmed.to_owned()
        }
    };
    let search_label = label("common.search");
    new_dashboard_search_vm(DashboardSearchOptions {
        enabled: !action.is_empty(),
        id: format!("{}-dashboard-search", definition.kind.as_str()),
        form_id: format!("{}-dashboard-search-form", definition.kind.as_str()),
        name: queries::SEARCH_QUERY_PARAM.to_owned(),
        value,
        placeholder: search_label.clone(),
        aria_label: search_label,
        action,
        shortcut_label: label("common.search_shortcut"),
    })
}

/// Construct resource-specific search state lazily.
pub fn resource_dashboard_search_vm<
    C: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
>(
    context: Arc<C>,
    request: Option<Request>,
    definition: ResourceDefinition,
    query: ResourceListQuery,
    route_path: Option<DashboardRoutePath>,
    translate: Option<TranslateKeyFunc<C>>,
) -> Effect<DashboardSearchVM, E, R> {
    effect_sync! {
        body: move || resource_dashboard_search_vm_sync(
            context.as_ref(),
            request.as_ref(),
            &definition,
            &query,
            route_path.as_ref(),
            translate.as_ref(),
        )
    }
}

/// Resolve the dashboard search destination using the supplied route capability.
#[must_use]
pub fn dashboard_search_action_value(
    request: Option<&Request>,
    route: &str,
    route_path: Option<&DashboardRoutePath>,
) -> String {
    search_action(request, route, route_path)
}
