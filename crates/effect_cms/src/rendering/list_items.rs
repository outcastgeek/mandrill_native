//! List item/section state and the source item and section builders.
//!
//! The builders preserve the source's trimming, blank-key admission rule, index
//! pairing of declared metadata with supplied state, recursive child construction,
//! featured/results layout selection, caller-supplied section overrides and the
//! detached copies used when a section receives its items. Translation is the
//! caller's port; an absent port keeps the trimmed key.

use std::collections::BTreeMap;
use std::num::NonZeroUsize;

use effect_html::SharedHtml;
use effect_server::Request;

use crate::definitions::{
    RESOURCE_LIST_LAYOUT_FEATURED, RESOURCE_SECTION_KEY_FEATURED, RESOURCE_SECTION_KEY_GRID,
    RESOURCE_SECTION_KEY_RESULTS, RESOURCE_SECTION_KEY_SECONDARY, Registry, ResourceListDefinition,
    ResourceListItemDefinition, ResourceListSectionDefinition, ResourceSectionKey, SharedList,
};
use crate::localization::TranslateKeyFunc;

use super::list_vms::{
    ResourceItemActionVM, ResourceListItemVM, ResourceListSectionVM, ResourceMetaVM,
};

/// One supplied item metadata value.
#[derive(Clone, Debug, Default)]
pub struct ResourceListItemMetaState {
    /// A prepared metadata component.
    pub component: Option<SharedHtml>,
    /// Meta value.
    pub value: String,
    /// Meta target.
    pub href: String,
}

/// One supplied list item.
#[derive(Clone, Debug, Default)]
pub struct ResourceListItemState {
    /// Stable item key.
    pub key: String,
    /// Item title.
    pub title: crate::commands::InputBytes,
    /// Item summary.
    pub summary: crate::commands::InputBytes,
    /// Detail target.
    pub detail_href: String,
    /// External target.
    pub external_href: String,
    /// Status value.
    pub status: String,
    /// Image target.
    pub image_url: crate::commands::InputBytes,
    /// Primary action label.
    pub action_label: String,
    /// Primary action target.
    pub action_href: String,
    /// Metadata values.
    pub meta: Vec<ResourceListItemMetaState>,
    /// Actions.
    pub actions: Vec<ResourceItemActionVM>,
    /// Nested child items.
    pub children: Vec<Self>,
}

/// One supplied section override.
#[derive(Clone, Debug, Default)]
pub struct ResourceListSectionState {
    /// Section title override.
    pub title: String,
    /// Section description override.
    pub description: String,
    /// Section items override.
    pub items: Vec<ResourceListItemVM>,
}

/// Explicit consumer split counts for featured, secondary, and remaining grid sections.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct FeaturedSectionSplit {
    /// Number of leading items placed in the featured section.
    pub featured_count: NonZeroUsize,
    /// Number of subsequent items placed in the secondary section before remaining items enter the grid.
    pub secondary_count: usize,
}

/// The supplied list state.
#[derive(Clone, Debug, Default)]
pub struct ResourceListState {
    /// Items to build.
    pub items: Vec<ResourceListItemVM>,
    /// Explicit featured/secondary section split; `None` places all items in the grid section.
    pub featured_split: Option<FeaturedSectionSplit>,
    /// Section overrides keyed by section.
    pub sections: BTreeMap<ResourceSectionKey, ResourceListSectionState>,
}

/// Construct an unlinked metadata value.
#[must_use]
pub fn resource_meta_state_value(value: &str) -> ResourceListItemMetaState {
    ResourceListItemMetaState {
        value: value.to_owned(),
        ..ResourceListItemMetaState::default()
    }
}

/// Construct a linked metadata value.
#[must_use]
pub fn resource_meta_state_link(value: &str, href: &str) -> ResourceListItemMetaState {
    ResourceListItemMetaState {
        value: value.to_owned(),
        href: href.to_owned(),
        ..ResourceListItemMetaState::default()
    }
}

/// Copy supplied metadata values in order.
#[must_use]
pub const fn resource_list_meta_states(
    values: Vec<ResourceListItemMetaState>,
) -> Vec<ResourceListItemMetaState> {
    values
}

/// Build list items from one declared item definition.
#[must_use]
pub fn build_resource_list_items(
    definition: &ResourceListItemDefinition,
    states: &[ResourceListItemState],
    request: &Request,
    translate_key: Option<&TranslateKeyFunc<Request>>,
) -> Vec<ResourceListItemVM> {
    let mut meta_labels = None;
    build_resource_list_items_inner(definition, states, request, translate_key, &mut meta_labels)
}

/// Build list items while reusing resolved metadata labels across sibling and nested items.
fn build_resource_list_items_inner(
    definition: &ResourceListItemDefinition,
    states: &[ResourceListItemState],
    request: &Request,
    translate_key: Option<&TranslateKeyFunc<Request>>,
    meta_labels: &mut Option<Vec<String>>,
) -> Vec<ResourceListItemVM> {
    let mut items = Vec::with_capacity(states.len());
    for state in states {
        let key = state.key.trim();
        if key.is_empty() {
            continue;
        }
        let labels = meta_labels
            .get_or_insert_with(|| resolve_meta_labels(definition, request, translate_key));
        let meta = detached_nonempty(build_resource_list_item_meta(labels, &state.meta));
        let children = Some(SharedList::new(build_resource_list_items_inner(
            definition,
            &state.children,
            request,
            translate_key,
            meta_labels,
        )));
        items.push(ResourceListItemVM {
            key: key.to_owned(),
            title: state.title.trim(),
            summary: state.summary.trim(),
            detail_href: state.detail_href.trim().to_owned(),
            external_href: state.external_href.trim().to_owned(),
            status: state.status.trim().to_owned(),
            image_url: state.image_url.trim(),
            action_label: state.action_label.trim().to_owned(),
            action_href: state.action_href.trim().to_owned(),
            actions: detached_nonempty(state.actions.clone()),
            children,
            meta,
        });
    }
    items
}

/// Build list items through a registered definition.
#[must_use]
pub fn build_resource_list_items_for_kind<R: Registry + ?Sized>(
    resources: &R,
    kind: &crate::definitions::ResourceKind,
    states: &[ResourceListItemState],
    request: &Request,
    translate_key: Option<&TranslateKeyFunc<Request>>,
) -> Vec<ResourceListItemVM> {
    let mut items = Vec::new();
    let _ = resources.visit_definition(kind, &mut |definition| {
        items = build_resource_list_items(&definition.list.item, states, request, translate_key);
    });
    items
}

/// Resolve declared item metadata labels once for a list tree.
fn resolve_meta_labels(
    definition: &ResourceListItemDefinition,
    request: &Request,
    translate_key: Option<&TranslateKeyFunc<Request>>,
) -> Vec<String> {
    definition.meta.with(|declared| {
        declared
            .iter()
            .map(|meta| resolve_list_text(&meta.label, request, translate_key, &meta.label_key))
            .collect()
    })
}

/// Build the declared metadata projection for one item.
fn build_resource_list_item_meta(
    labels: &[String],
    state: &[ResourceListItemMetaState],
) -> Vec<ResourceMetaVM> {
    if labels.is_empty() {
        return Vec::new();
    }
    let mut items = Vec::with_capacity(labels.len());
    for (index, label) in labels.iter().enumerate() {
        let supplied = state.get(index).cloned().unwrap_or_default();
        items.push(ResourceMetaVM {
            component: supplied.component,
            label: label.clone(),
            value: supplied.value,
            href: supplied.href,
        });
    }
    items
}

/// Build the declared list sections.
#[must_use]
pub fn build_resource_list_sections(
    definition: &ResourceListDefinition,
    state: &ResourceListState,
    request: &Request,
    translate_key: Option<&TranslateKeyFunc<Request>>,
) -> Vec<ResourceListSectionVM> {
    if definition.layout.as_str() == RESOURCE_LIST_LAYOUT_FEATURED {
        return build_featured_resource_list_sections(definition, state, request, translate_key);
    }
    if state.items.is_empty() {
        return Vec::new();
    }
    let default_section = ResourceListSectionDefinition {
        key: ResourceSectionKey::new(RESOURCE_SECTION_KEY_RESULTS),
        ..ResourceListSectionDefinition::default()
    };
    let empty_state = ResourceListSectionState::default();
    definition.sections.with(|declared| {
        let section = declared.first().unwrap_or(&default_section);
        let override_state = state.sections.get(&section.key).unwrap_or(&empty_state);
        vec![build_resource_list_section(
            &section.key,
            section,
            override_state,
            &state.items,
            request,
            translate_key,
        )]
    })
}

/// Build the declared list sections through a registered definition.
#[must_use]
pub fn build_resource_list_sections_for_kind<R: Registry + ?Sized>(
    resources: &R,
    kind: &crate::definitions::ResourceKind,
    state: &ResourceListState,
    request: &Request,
    translate_key: Option<&TranslateKeyFunc<Request>>,
) -> Vec<ResourceListSectionVM> {
    let mut sections = Vec::new();
    let _ = resources.visit_definition(kind, &mut |definition| {
        sections = build_resource_list_sections(&definition.list, state, request, translate_key);
    });
    sections
}

/// Build one section, preferring the supplied override value.
fn build_resource_list_section(
    key: &ResourceSectionKey,
    definition: &ResourceListSectionDefinition,
    state: &ResourceListSectionState,
    items: &[ResourceListItemVM],
    request: &Request,
    translate_key: Option<&TranslateKeyFunc<Request>>,
) -> ResourceListSectionVM {
    let items = if state.items.is_empty() {
        items
    } else {
        state.items.as_slice()
    };
    ResourceListSectionVM {
        key: key.clone(),
        title: resolve_list_text(&state.title, request, translate_key, &definition.title_key),
        description: resolve_list_text(
            &state.description,
            request,
            translate_key,
            &definition.description_key,
        ),
        items: clone_list_items(items),
    }
}

/// Build the featured/secondary/grid sections.
fn build_featured_resource_list_sections(
    definition: &ResourceListDefinition,
    state: &ResourceListState,
    request: &Request,
    translate_key: Option<&TranslateKeyFunc<Request>>,
) -> Vec<ResourceListSectionVM> {
    let base_sections = resource_split_list_sections(&state.items, state.featured_split);
    if base_sections.is_empty() {
        return Vec::new();
    }
    let default_section = ResourceListSectionDefinition::default();
    let empty_state = ResourceListSectionState::default();
    definition.sections.with(|declared| {
        let mut sections = Vec::with_capacity(base_sections.len());
        for base in &base_sections {
            let section = declared
                .iter()
                .rev()
                .find(|candidate| candidate.key == base.key)
                .unwrap_or(&default_section);
            let override_state = state.sections.get(&base.key).unwrap_or(&empty_state);
            sections.push(build_resource_list_section(
                &base.key,
                section,
                override_state,
                &base.items,
                request,
                translate_key,
            ));
        }
        sections
    })
}

/// Split list items into featured, secondary, and remaining grid sections using explicit consumer counts.
#[must_use]
pub fn resource_split_list_sections(
    items: &[ResourceListItemVM],
    featured_split: Option<FeaturedSectionSplit>,
) -> Vec<ResourceListSectionVM> {
    if items.is_empty() {
        return Vec::new();
    }
    let Some(split) = featured_split else {
        return vec![ResourceListSectionVM {
            key: ResourceSectionKey::new(RESOURCE_SECTION_KEY_GRID),
            items: items.to_vec(),
            ..ResourceListSectionVM::default()
        }];
    };
    let mut sections = Vec::new();
    let (featured, after_featured) = items
        .split_at_checked(split.featured_count.get())
        .unwrap_or((items, &[]));
    if !featured.is_empty() {
        sections.push(ResourceListSectionVM {
            key: ResourceSectionKey::new(RESOURCE_SECTION_KEY_FEATURED),
            items: featured.to_vec(),
            ..ResourceListSectionVM::default()
        });
    }
    if !after_featured.is_empty() {
        let (secondary, grid) = after_featured
            .split_at_checked(split.secondary_count)
            .unwrap_or((after_featured, &[]));
        if !secondary.is_empty() {
            sections.push(ResourceListSectionVM {
                key: ResourceSectionKey::new(RESOURCE_SECTION_KEY_SECONDARY),
                items: secondary.to_vec(),
                ..ResourceListSectionVM::default()
            });
        }
        if !grid.is_empty() {
            sections.push(ResourceListSectionVM {
                key: ResourceSectionKey::new(RESOURCE_SECTION_KEY_GRID),
                items: grid.to_vec(),
                ..ResourceListSectionVM::default()
            });
        }
    }
    sections
}

/// Copy list items with their metadata, actions and children detached.
fn clone_list_items(items: &[ResourceListItemVM]) -> Vec<ResourceListItemVM> {
    items
        .iter()
        .map(|item| ResourceListItemVM {
            key: item.key.clone(),
            title: item.title.clone(),
            summary: item.summary.clone(),
            detail_href: item.detail_href.clone(),
            external_href: item.external_href.clone(),
            status: item.status.clone(),
            image_url: item.image_url.clone(),
            meta: item
                .meta
                .as_ref()
                .and_then(|values| values.with(|slice| detached_nonempty(slice.to_vec()))),
            actions: item
                .actions
                .as_ref()
                .and_then(|values| values.with(|slice| detached_nonempty(slice.to_vec()))),
            action_label: item.action_label.clone(),
            action_href: item.action_href.clone(),
            children: item
                .children
                .as_ref()
                .and_then(|values| values.with(|slice| detached_nonempty(clone_list_items(slice)))),
        })
        .collect()
}

/// Wrap a non-empty vector in a detached shared list, returning `None` when empty.
fn detached_nonempty<T>(values: Vec<T>) -> Option<SharedList<T>> {
    if values.is_empty() {
        None
    } else {
        Some(SharedList::new(values))
    }
}

/// Prefer a trimmed non-blank override, otherwise translate and trim the fallback key.
fn resolve_list_text(
    preferred: &str,
    request: &Request,
    translate_key: Option<&TranslateKeyFunc<Request>>,
    key: &str,
) -> String {
    let trimmed = preferred.trim();
    if !trimmed.is_empty() {
        return trimmed.to_owned();
    }
    list_builder_text(request, translate_key, key)
        .trim()
        .to_owned()
}

/// Resolve one builder text key.
fn list_builder_text(
    request: &Request,
    translate_key: Option<&TranslateKeyFunc<Request>>,
    key: &str,
) -> String {
    translate_key.map_or_else(
        || key.trim().to_owned(),
        |translate| translate(request, key),
    )
}
