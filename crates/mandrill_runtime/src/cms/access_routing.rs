//! Bridges for `effect_cms::access`, `effect_cms::dashboards`, and `effect_cms::routing`:
//! - `cms_access_check_resource` (auth + per-resource `<prefix>:{view,create,edit,delete}` +
//!   TOCTOU revision + constant-time CSRF on mutating actions)
//! - `cms_dashboard_filter_resources` & `cms_dashboard_summary` (per-resource RBAC filtered
//!   via `ManagementAccessPolicy` + `DashboardService::cards`)
//! - `cms_route_set_resolve` (unified vs split `ResourceRouteSet` + strict RFC 3986 `{id}` encoding).

use super::domain::synthetic_request;
use super::platform::{
    build_definition_services, classify_freshness, parse_route_mode, route_mode_to_cms,
};
use super::{CmsState, RegisteredResource, json_obj, write_json_value_to_string};
use crate::abi::MandrillStatus;
use crate::cms_abi::{
    MANDRILL_CMS_ROUTE_MODE_DEFAULT, MandrillCmsAccessAction, MandrillCmsAccessCheckRequest,
    MandrillCmsAccessDecision, MandrillCmsAccessDecisionKind, MandrillCmsDashboardFilterRequest,
    MandrillCmsRouteMode, MandrillCmsRouteResolveRequest,
};
use crate::ffi::{BridgeResult, map_memory_status, read_slice_utf8};
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner};
use effect::{Exit, JsonValue, effect_sync};
use effect_cms::access::{
    AccessPrincipal, ManagementAccessPolicyOptions, ManagementAccessRoles, PrincipalAccessOptions,
    PrincipalResolver, new_management_access_policy, principal_has_any_role,
    require_managed_principal_access,
};
use effect_cms::commands::ResourceCommandBindings;
use effect_cms::definitions::{
    RESOURCE_MANAGEMENT_ROUTE_MODE_UNIFIED, ResourceDefinition, ResourceKind, ResourceRouteSet,
    ResourceViewMode,
};
use effect_cms::routing::{resource_mode_title, route_set_for_mode};
use effect_cms::validation::Bindings;
use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::sync::Arc;

const fn parse_access_action(raw: u32) -> BridgeResult<(MandrillCmsAccessAction, &'static str, bool)> {
    match raw {
        0 => Ok((MandrillCmsAccessAction::View, "view", false)),
        1 => Ok((MandrillCmsAccessAction::Create, "create", true)),
        2 => Ok((MandrillCmsAccessAction::Edit, "edit", true)),
        3 => Ok((MandrillCmsAccessAction::Delete, "delete", true)),
        _ => Err((MandrillStatus::InvalidArg, "invalid CMS access action discriminant")),
    }
}

fn split_permissions(raw: &str) -> Vec<String> {
    raw.split([',', '\n', ';'])
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
        .collect()
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.is_empty() || a.len() != b.len() {
        return false;
    }
    let mut diff: u8 = 0;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn make_principal_resolver(
    is_authenticated: bool,
    user_id: &str,
    perms_raw: &str,
) -> PrincipalResolver<MandrillStatus, MandrillRuntimeEnv> {
    let principal = if is_authenticated && !user_id.trim().is_empty() {
        Some(AccessPrincipal::new(
            user_id.trim(),
            "",
            "",
            split_permissions(perms_raw),
            "",
            "session",
        ))
    } else {
        None
    };
    Arc::new(move |_req| {
        let p = principal.clone();
        effect_sync! { body: move || p.clone(), }
    })
}

const fn make_decision(
    kind: MandrillCmsAccessDecisionKind,
    http_status: u32,
    allowed: bool,
    requires_csrf: bool,
) -> MandrillCmsAccessDecision {
    MandrillCmsAccessDecision {
        decision: kind as u32,
        http_status,
        allowed: if allowed { 1 } else { 0 },
        requires_csrf: if requires_csrf { 1 } else { 0 },
    }
}

fn finalize_allowed_decision(
    raw: &MandrillCmsAccessCheckRequest,
    sub_csrf: &str,
    exp_csrf: &str,
    needs_csrf: bool,
) -> MandrillCmsAccessDecision {
    if raw.expected_revision != 0 && raw.observed_revision != raw.expected_revision {
        return make_decision(
            MandrillCmsAccessDecisionKind::StaleRevision,
            409,
            false,
            needs_csrf,
        );
    }
    if needs_csrf && !constant_time_eq(sub_csrf.as_bytes(), exp_csrf.as_bytes()) {
        return make_decision(
            MandrillCmsAccessDecisionKind::ForbiddenCsrf,
            403,
            false,
            true,
        );
    }
    make_decision(
        MandrillCmsAccessDecisionKind::Allowed,
        200,
        true,
        needs_csrf,
    )
}

/// Evaluate CMS resource access strictly via `effect_cms::access::require_managed_principal_access`
/// plus TOCTOU revision check and constant-time CSRF verification on mutating actions.
///
/// # Safety
/// Every `BorrowedSlice` in `raw` must be valid for reads.
pub unsafe fn cms_access_check_resource(
    rt: &MandrillRuntimeInner,
    raw: &MandrillCmsAccessCheckRequest,
) -> BridgeResult<MandrillCmsAccessDecision> {
    rt.cms.require_enabled()?;
    // SAFETY: caller guarantees valid slices in `raw`.
    let kind = unsafe { read_slice_utf8(raw.kind) }.map_err(|st| (st, "invalid kind"))?;
    // SAFETY: valid slice.
    let user_id = unsafe { read_slice_utf8(raw.user_id) }.map_err(|st| (st, "invalid user_id"))?;
    // SAFETY: valid slice.
    let perms = unsafe { read_slice_utf8(raw.granted_permissions) }
        .map_err(|st| (st, "invalid granted_permissions"))?;
    // SAFETY: valid slice.
    let sub_csrf = unsafe { read_slice_utf8(raw.submitted_csrf) }
        .map_err(|st| (st, "invalid submitted_csrf"))?;
    // SAFETY: valid slice.
    let exp_csrf = unsafe { read_slice_utf8(raw.expected_csrf) }
        .map_err(|st| (st, "invalid expected_csrf"))?;

    let (_, action_suffix, is_mutating) = parse_access_action(raw.action)?;
    let rec = rt.cms.lookup_resource(kind)?;
    let is_managed = raw.is_managed != 0;
    let is_auth = raw.is_authenticated != 0;
    let needs_csrf = is_managed && (is_mutating || raw.require_csrf != 0);

    let rule = if rec.permission_prefix.is_empty() {
        principal_has_any_role(&[])
    } else {
        principal_has_any_role(&[format!("{}:{action_suffix}", rec.permission_prefix)])
    };
    let resolver = make_principal_resolver(is_auth, user_id, perms);
    let syn_req = synthetic_request("/")?;
    let opts = PrincipalAccessOptions {
        principal: None,
        can_access: Some(rule),
        redirect_unauthenticated: None,
        render_unauthorized: None,
        render_forbidden: None,
    };
    let eff = require_managed_principal_access(&syn_req, is_managed, opts, &resolver)
        .map_err(|_| (MandrillStatus::InternalDefect, "access guard build failed"))?;
    let exit = rt
        .env
        .block_on_framed(&eff)
        .map_err(|e| (map_memory_status(e), "access guard execution refused"))?;
    let outcome = match exit {
        Exit::Success(o) => o,
        Exit::Fail(st) => return Err((st, "access principal resolution failed")),
        Exit::Interrupted => return Err((MandrillStatus::Cancelled, "access check cancelled")),
        Exit::Die(_) | Exit::FinalizationFailed(_) => {
            return Err((MandrillStatus::InternalDefect, "access check defect"));
        }
    };
    if outcome.is_bypassed() {
        return Ok(make_decision(
            MandrillCmsAccessDecisionKind::Bypassed,
            200,
            true,
            false,
        ));
    }
    if !outcome.proceeds() {
        let kind_dec = if !is_auth || user_id.trim().is_empty() {
            (MandrillCmsAccessDecisionKind::Unauthorized, 401)
        } else {
            (MandrillCmsAccessDecisionKind::ForbiddenRbac, 403)
        };
        return Ok(make_decision(kind_dec.0, kind_dec.1, false, needs_csrf));
    }
    Ok(finalize_allowed_decision(raw, sub_csrf, exp_csrf, needs_csrf))
}

fn filter_viewable_resources(
    rt: &MandrillRuntimeInner,
    is_auth: bool,
    user_id: &str,
    perms_raw: &str,
) -> BridgeResult<Vec<RegisteredResource>> {
    let all = rt.cms.all_registered_resources();
    let cfg = rt.cms.platform_config();
    let mut role_map: BTreeMap<ResourceKind, Vec<String>> = BTreeMap::new();
    for rec in &all {
        if !rec.permission_prefix.is_empty() {
            let _ = role_map.insert(
                rec.definition.kind.clone(),
                vec![format!("{}:view", rec.permission_prefix)],
            );
        }
    }
    let resolver = make_principal_resolver(is_auth, user_id, perms_raw);
    let policy = new_management_access_policy(
        ManagementAccessPolicyOptions {
            roles: ManagementAccessRoles {
                resources: role_map,
                media: Vec::new(),
                authoring: Vec::new(),
            },
            unauthorized_key: cfg.unauthorized_message_key,
            forbidden_key: cfg.forbidden_message_key,
            ..Default::default()
        },
        resolver,
    )
    .map_err(|_| (MandrillStatus::InternalDefect, "ManagementAccessPolicy build failed"))?;

    let syn_req = synthetic_request("/")?;
    let mut visible = Vec::new();
    for rec in all {
        let rule = policy.can_manage_resource(&rec.definition.kind);
        let eff = policy
            .require_managed_surface_access()
            .require(&syn_req, true, Some(&rule), false);
        let exit = rt
            .env
            .block_on_framed(&eff)
            .map_err(|e| (map_memory_status(e), "dashboard RBAC check refused"))?;
        if let Exit::Success(outcome) = exit
            && outcome.proceeds()
        {
            visible.push(rec);
        }
    }
    Ok(visible)
}

/// Filter registered CMS resources by per-resource `<permission_prefix>:view` via `ManagementAccessPolicy`.
///
/// # Safety
/// Every `BorrowedSlice` in `raw` must be valid for reads.
pub unsafe fn cms_dashboard_filter_resources(
    rt: &MandrillRuntimeInner,
    raw: &MandrillCmsDashboardFilterRequest,
) -> BridgeResult<String> {
    rt.cms.require_enabled()?;
    // SAFETY: caller guarantees valid slices in `raw`.
    let user_id = unsafe { read_slice_utf8(raw.user_id) }.map_err(|st| (st, "invalid user_id"))?;
    // SAFETY: valid slice.
    let perms = unsafe { read_slice_utf8(raw.granted_permissions) }
        .map_err(|st| (st, "invalid granted_permissions"))?;
    let visible = filter_viewable_resources(rt, raw.is_authenticated != 0, user_id, perms)?;
    let arr: Vec<JsonValue> = visible
        .into_iter()
        .map(|rec| {
            let mut o = BTreeMap::new();
            let _ = o.insert(
                "kind".to_owned(),
                JsonValue::String(rec.definition.kind.as_str().to_owned()),
            );
            let _ = o.insert(
                "singular_label".to_owned(),
                JsonValue::String(rec.singular_label),
            );
            let _ = o.insert(
                "plural_label".to_owned(),
                JsonValue::String(rec.plural_label),
            );
            let _ = o.insert(
                "permission_prefix".to_owned(),
                JsonValue::String(rec.permission_prefix.clone()),
            );
            let _ = o.insert(
                "required_permission".to_owned(),
                JsonValue::String(format!("{}:view", rec.permission_prefix)),
            );
            json_obj(o)
        })
        .collect();
    write_json_value_to_string(&JsonValue::Array(arr))
}

fn ensure_dashboard_routes(def: &mut ResourceDefinition, base: &str) {
    let kind = def.kind.as_str();
    let res_base = format!("{base}/{kind}");
    if def.management_routes.dashboard.trim().is_empty() {
        def.management_routes.dashboard.clone_from(&res_base);
    }
    if def.management_routes.list.trim().is_empty() {
        def.management_routes.list = res_base;
    }
}

fn serialize_dashboard_summary(
    cms: &CmsState,
    cards: Vec<effect_cms::dashboards::DashboardCardVM>,
    perm_map: &BTreeMap<String, String>,
    locale: &str,
    is_auth: bool,
    total_registered: usize,
    freshness_check: Option<String>,
) -> BridgeResult<String> {
    let cards_json: Vec<JsonValue> = cards
        .into_iter()
        .map(|card| {
            let kind_str = card.kind.as_str().to_owned();
            let prefix = perm_map.get(&kind_str).cloned().unwrap_or_default();
            let mut o = BTreeMap::new();
            let _ = o.insert("kind".to_owned(), JsonValue::String(kind_str));
            let _ = o.insert(
                "title".to_owned(),
                JsonValue::String(cms.translate(locale, &card.title)),
            );
            let _ = o.insert(
                "description".to_owned(),
                JsonValue::String(cms.translate(locale, &card.description)),
            );
            let _ = o.insert("href".to_owned(), JsonValue::String(card.href));
            let _ = o.insert("permission_prefix".to_owned(), JsonValue::String(prefix.clone()));
            let _ = o.insert(
                "required_permission".to_owned(),
                JsonValue::String(format!("{prefix}:view")),
            );
            json_obj(o)
        })
        .collect();
    let mut root = BTreeMap::new();
    let _ = root.insert("authenticated".to_owned(), JsonValue::Bool(is_auth));
    let _ = root.insert(
        "total_registered".to_owned(),
        JsonValue::from(i64::try_from(total_registered).unwrap_or(i64::MAX)),
    );
    let _ = root.insert(
        "visible_count".to_owned(),
        JsonValue::from(i64::try_from(cards_json.len()).unwrap_or(i64::MAX)),
    );
    if let Some(freshness) = freshness_check {
        let _ = root.insert("freshness_check".to_owned(), JsonValue::String(freshness));
    }
    let _ = root.insert("cards".to_owned(), JsonValue::Array(cards_json));
    write_json_value_to_string(&json_obj(root))
}

/// Build an RBAC-filtered dashboard summary via `effect_cms::dashboards::DashboardService::cards`
/// (`cms! { definition_services; ... }`) + `ManagementAccessPolicy` + `FreshnessPolicy`.
///
/// # Safety
/// Every `BorrowedSlice` in `raw` must be valid for reads.
pub unsafe fn cms_dashboard_summary(
    rt: &MandrillRuntimeInner,
    raw: &MandrillCmsDashboardFilterRequest,
) -> BridgeResult<String> {
    rt.cms.require_enabled()?;
    // SAFETY: caller guarantees valid slices in `raw`.
    let user_id = unsafe { read_slice_utf8(raw.user_id) }.map_err(|st| (st, "invalid user_id"))?;
    // SAFETY: valid slice.
    let perms = unsafe { read_slice_utf8(raw.granted_permissions) }
        .map_err(|st| (st, "invalid granted_permissions"))?;
    // SAFETY: valid slice.
    let locale = unsafe { read_slice_utf8(raw.locale) }.map_err(|st| (st, "invalid locale"))?;
    // SAFETY: valid slice.
    let base_raw =
        unsafe { read_slice_utf8(raw.base_path) }.map_err(|st| (st, "invalid base_path"))?;

    let is_auth = raw.is_authenticated != 0 && !user_id.trim().is_empty();
    let total_registered = rt.cms.resource_count();
    let visible = filter_viewable_resources(rt, is_auth, user_id, perms)?;
    let cfg = rt.cms.platform_config();
    let base = rt.cms.effective_base_path(Some(base_raw));
    let base_trimmed = base.trim_end_matches('/');

    let mut defs_for_service: Vec<ResourceDefinition> = Vec::with_capacity(visible.len());
    let mut perm_map: BTreeMap<String, String> = BTreeMap::new();
    for rec in &visible {
        let mut d = rec.definition.clone();
        ensure_dashboard_routes(&mut d, base_trimmed);
        let _ = perm_map.insert(d.kind.as_str().to_owned(), rec.permission_prefix.clone());
        defs_for_service.push(d);
    }
    let services = build_definition_services(
        defs_for_service,
        &cfg,
        Bindings::default(),
        ResourceCommandBindings::default(),
    );
    let syn_req = synthetic_request(base_trimmed)?;
    let cards_eff = services.dashboards.cards::<MandrillRuntimeEnv>(&syn_req);
    let exit = rt
        .env
        .block_on_framed(&cards_eff)
        .map_err(|e| (map_memory_status(e), "DashboardService::cards refused"))?;
    let cards = match exit {
        Exit::Success(c) => c,
        Exit::Fail(_) => return Err((MandrillStatus::InternalDefect, "dashboard cards failed")),
        Exit::Interrupted => return Err((MandrillStatus::Cancelled, "dashboard cards cancelled")),
        Exit::Die(_) | Exit::FinalizationFailed(_) => {
            return Err((MandrillStatus::InternalDefect, "dashboard cards defect"));
        }
    };
    let freshness_check = if raw.now_unix_secs > 0 {
        let policy = cfg.freshness_policy()?;
        Some(classify_freshness(raw.now_unix_secs, raw.now_unix_secs, policy)?)
    } else {
        None
    };
    serialize_dashboard_summary(
        &rt.cms,
        cards,
        &perm_map,
        locale,
        is_auth,
        total_registered,
        freshness_check,
    )
}

/// Strictly validate and RFC 3986 percent-encode a single `{id}` path segment.
/// Rejects `/`, `\`, `\0`, `.`, `..`, and encoded slash/backslash/NUL traversal attempts.
pub fn encode_rfc3986_id_segment(raw: &str) -> BridgeResult<String> {
    if raw.is_empty() {
        return Ok(String::new());
    }
    if raw == "." || raw == ".." {
        return Err((
            MandrillStatus::InvalidArg,
            "record_id must not be a dot path-traversal segment",
        ));
    }
    for &b in raw.as_bytes() {
        if b == 0 || b == b'/' || b == b'\\' {
            return Err((
                MandrillStatus::InvalidArg,
                "record_id must not contain '/', '\\', or NUL bytes",
            ));
        }
    }
    let lower = raw.to_ascii_lowercase();
    if lower.contains("%2f") || lower.contains("%5c") || lower.contains("%00") {
        return Err((
            MandrillStatus::InvalidArg,
            "record_id must not contain percent-encoded slash, backslash, or NUL",
        ));
    }
    let mut out = String::with_capacity(raw.len());
    for &b in raw.as_bytes() {
        let is_unreserved = b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b'~');
        if is_unreserved {
            out.push(char::from(b));
        } else {
            let _ = write!(out, "%{b:02X}");
        }
    }
    Ok(out)
}

fn fill_default_route_set(
    set: &ResourceRouteSet,
    base: &str,
    kind: &str,
    unified: bool,
    encoded_id: &str,
) -> ResourceRouteSet {
    let prefix = format!("{base}/{kind}");
    let id_seg = if encoded_id.is_empty() {
        "{id}"
    } else {
        encoded_id
    };
    let pick = |slot: &str, fallback: String| -> String {
        if slot.trim().is_empty() {
            fallback
        } else {
            slot.replace("{id}", id_seg)
        }
    };
    let dashboard = pick(&set.dashboard, prefix.clone());
    let list = if unified {
        dashboard.clone()
    } else {
        pick(&set.list, format!("{prefix}/list"))
    };
    ResourceRouteSet {
        dashboard,
        list,
        detail: pick(&set.detail, format!("{prefix}/{id_seg}")),
        new: pick(&set.new, format!("{prefix}/new")),
        new_post: pick(&set.new_post, prefix.clone()),
        edit: pick(&set.edit, format!("{prefix}/{id_seg}/edit")),
        edit_post: pick(&set.edit_post, format!("{prefix}/{id_seg}")),
        delete: pick(&set.delete, format!("{prefix}/{id_seg}/delete")),
        aux: set.aux.clone(),
    }
}

fn pick_surface_path(routes: &ResourceRouteSet, surface: &str) -> String {
    match surface {
        "dashboard" => routes.dashboard.clone(),
        "detail" => routes.detail.clone(),
        "new" => routes.new.clone(),
        "new-post" | "new_post" => routes.new_post.clone(),
        "edit" => routes.edit.clone(),
        "edit-post" | "edit_post" => routes.edit_post.clone(),
        "delete" => routes.delete.clone(),
        _ => routes.list.clone(),
    }
}

fn serialize_resolved_route_set(
    kind: &str,
    unified: bool,
    surface: &str,
    selected: ResourceRouteSet,
    resolved_path: String,
    encoded_id: String,
    title: String,
) -> BridgeResult<String> {
    let mut out = BTreeMap::new();
    let _ = out.insert("kind".to_owned(), JsonValue::String(kind.to_owned()));
    let _ = out.insert(
        "route_mode".to_owned(),
        JsonValue::String(if unified { "unified" } else { "split" }.to_owned()),
    );
    let _ = out.insert("surface".to_owned(), JsonValue::String(surface.to_owned()));
    let _ = out.insert("dashboard".to_owned(), JsonValue::String(selected.dashboard));
    let _ = out.insert("list".to_owned(), JsonValue::String(selected.list));
    let _ = out.insert("detail".to_owned(), JsonValue::String(selected.detail));
    let _ = out.insert("new".to_owned(), JsonValue::String(selected.new));
    let _ = out.insert("new_post".to_owned(), JsonValue::String(selected.new_post));
    let _ = out.insert("edit".to_owned(), JsonValue::String(selected.edit));
    let _ = out.insert("edit_post".to_owned(), JsonValue::String(selected.edit_post));
    let _ = out.insert("delete".to_owned(), JsonValue::String(selected.delete));
    let _ = out.insert("resolved_path".to_owned(), JsonValue::String(resolved_path));
    let _ = out.insert("encoded_id".to_owned(), JsonValue::String(encoded_id));
    let _ = out.insert("title".to_owned(), JsonValue::String(title));
    write_json_value_to_string(&json_obj(out))
}

/// Resolve `ResourceRouteSet` for a registered resource honoring unified vs split route mode
/// and strict RFC 3986 `{id}` encoding via `effect_cms::routing`.
///
/// # Safety
/// Every `BorrowedSlice` in `raw` must be valid for reads.
pub unsafe fn cms_route_set_resolve(
    cms: &CmsState,
    raw: &MandrillCmsRouteResolveRequest,
) -> BridgeResult<String> {
    cms.require_enabled()?;
    // SAFETY: caller guarantees valid slices in `raw`.
    let kind = unsafe { read_slice_utf8(raw.kind) }.map_err(|st| (st, "invalid kind"))?;
    // SAFETY: valid slice.
    let surface_raw =
        unsafe { read_slice_utf8(raw.surface) }.map_err(|st| (st, "invalid surface"))?;
    // SAFETY: valid slice.
    let record_id =
        unsafe { read_slice_utf8(raw.record_id) }.map_err(|st| (st, "invalid record_id"))?;
    // SAFETY: valid slice.
    let base_raw =
        unsafe { read_slice_utf8(raw.base_path) }.map_err(|st| (st, "invalid base_path"))?;
    // SAFETY: valid slice.
    let locale = unsafe { read_slice_utf8(raw.locale) }.map_err(|st| (st, "invalid locale"))?;

    let rec = cms.lookup_resource(kind)?;
    let encoded_id = encode_rfc3986_id_segment(record_id)?;
    let cfg = cms.platform_config();
    let mode = if raw.route_mode == MANDRILL_CMS_ROUTE_MODE_DEFAULT {
        if rec.definition.management_route_mode.as_str() == RESOURCE_MANAGEMENT_ROUTE_MODE_UNIFIED {
            MandrillCmsRouteMode::Unified
        } else {
            cfg.route_mode
        }
    } else {
        parse_route_mode(raw.route_mode)?
    };
    let unified = mode == MandrillCmsRouteMode::Unified;
    let base = cms.effective_base_path(Some(base_raw));
    let base_trimmed = base.trim_end_matches('/');

    let mut def = rec.definition;
    def.management_route_mode = route_mode_to_cms(mode);
    def.management_routes = fill_default_route_set(
        &def.management_routes,
        base_trimmed,
        kind,
        unified,
        &encoded_id,
    );
    def.public_routes = fill_default_route_set(&def.public_routes, "", kind, false, &encoded_id);

    let surface = if surface_raw.trim().is_empty() {
        if raw.manage_view != 0 { "manage" } else { "list" }
    } else {
        surface_raw.trim()
    };
    let view_mode = ResourceViewMode::new(surface);
    let selected = if raw.manage_view != 0 {
        route_set_for_mode(&def, &ResourceViewMode::new("manage"))
    } else {
        route_set_for_mode(&def, &view_mode)
    };
    let resolved_path = pick_surface_path(&selected, surface);
    let syn_req = synthetic_request(if resolved_path.is_empty() {
        "/"
    } else {
        &resolved_path
    })?;
    let title = cms.translate(locale, &resource_mode_title(&syn_req, &def, &view_mode, None));
    serialize_resolved_route_set(kind, unified, surface, selected, resolved_path, encoded_id, title)
}
