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
use super::{
    CmsState, RegisteredResource, build_json_string, json_bool_field, json_str_field,
    json_usize_field,
};
use crate::abi::MandrillStatus;
use crate::cms_abi::{
    MANDRILL_CMS_ROUTE_MODE_DEFAULT, MandrillCmsAccessAction, MandrillCmsAccessCheckRequest,
    MandrillCmsAccessDecision, MandrillCmsAccessDecisionKind, MandrillCmsDashboardFilterRequest,
    MandrillCmsRouteMode, MandrillCmsRouteResolveRequest,
};
use crate::event_ring::StackFmt;
use crate::ffi::{BridgeResult, map_memory_status, read_slice_utf8};
use crate::http_helpers::OtelTelemetryFrames;
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner};
use effect::{Exit, LogLevel, effect_sync, memory_write};
use effect_tracing::SinkFieldValue;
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
use std::sync::Arc;

const fn parse_access_action(
    raw: u32,
) -> BridgeResult<(MandrillCmsAccessAction, &'static str, bool)> {
    match raw {
        0 => Ok((MandrillCmsAccessAction::View, "view", false)),
        1 => Ok((MandrillCmsAccessAction::Create, "create", true)),
        2 => Ok((MandrillCmsAccessAction::Edit, "edit", true)),
        3 => Ok((MandrillCmsAccessAction::Delete, "delete", true)),
        _ => Err((
            MandrillStatus::InvalidArg,
            "invalid CMS access action discriminant",
        )),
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

fn format_permission_role(prefix: &str, suffix: &str) -> String {
    let mut out = String::with_capacity(prefix.len() + 1 + suffix.len());
    let _ = memory_write! { into: out, format: format_args!("{prefix}:{suffix}"), };
    out
}

fn emit_admin_denied_telemetry(
    env: &Arc<MandrillRuntimeEnv>,
    kind: &str,
    required_perm: &str,
    status: i64,
) {
    env.otel_emit_borrowed(
        LogLevel::Warn,
        "effect_cms::access",
        "cms.admin.denied",
        &[
            ("resource", SinkFieldValue::Str(kind)),
            ("perm", SinkFieldValue::Str(required_perm)),
            ("status", SinkFieldValue::I64(status)),
        ],
    );
    OtelTelemetryFrames::record_counter(
        env,
        "cms_admin_denials_total",
        1,
        &[("resource", kind), ("perm", required_perm)],
    );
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

    let required_perm = if rec.permission_prefix.is_empty() {
        String::new()
    } else {
        format_permission_role(&rec.permission_prefix, action_suffix)
    };
    let rule = if required_perm.is_empty() {
        principal_has_any_role(&[])
    } else {
        principal_has_any_role(std::slice::from_ref(&required_perm))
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
        let (kind_dec, status) = if !is_auth || user_id.trim().is_empty() {
            (MandrillCmsAccessDecisionKind::Unauthorized, 401)
        } else {
            (MandrillCmsAccessDecisionKind::ForbiddenRbac, 403)
        };
        emit_admin_denied_telemetry(&rt.env, kind, &required_perm, i64::from(status));
        return Ok(make_decision(kind_dec, status, false, needs_csrf));
    }
    let decision = finalize_allowed_decision(raw, sub_csrf, exp_csrf, needs_csrf);
    if decision.allowed == 0 {
        emit_admin_denied_telemetry(&rt.env, kind, &required_perm, i64::from(decision.http_status));
    }
    Ok(decision)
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
                vec![format_permission_role(&rec.permission_prefix, "view")],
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
    .map_err(|_| {
        (
            MandrillStatus::InternalDefect,
            "ManagementAccessPolicy build failed",
        )
    })?;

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
    build_json_string(|w| {
        w.begin_array()?;
        for rec in &visible {
            let mut req_perm = StackFmt::<128>::new();
            let _ = memory_write! {
                into: req_perm,
                format: format_args!("{}:view", rec.permission_prefix),
            };
            w.begin_object()?;
            json_str_field(w, "kind", rec.definition.kind.as_str())?;
            json_str_field(w, "singular_label", &rec.singular_label)?;
            json_str_field(w, "plural_label", &rec.plural_label)?;
            json_str_field(w, "permission_prefix", &rec.permission_prefix)?;
            json_str_field(w, "required_permission", req_perm.as_str())?;
            w.end_object()?;
        }
        w.end_array()
    })
}

fn join_path_segment(prefix: &str, tail: &str) -> String {
    let mut out = String::with_capacity(prefix.len() + 1 + tail.len());
    let _ = memory_write! { into: out, format: format_args!("{prefix}/{tail}"), };
    out
}

fn ensure_dashboard_routes(def: &mut ResourceDefinition, base: &str) {
    let res_base = join_path_segment(base, def.kind.as_str());
    if def.management_routes.dashboard.trim().is_empty() {
        def.management_routes.dashboard.clone_from(&res_base);
    }
    if def.management_routes.list.trim().is_empty() {
        def.management_routes.list = res_base;
    }
}

fn serialize_dashboard_summary(
    cms: &CmsState,
    cards: &[effect_cms::dashboards::DashboardCardVM],
    visible: &[RegisteredResource],
    locale: &str,
    is_auth: bool,
    total_registered: usize,
    freshness_check: Option<&str>,
) -> BridgeResult<String> {
    build_json_string(|w| {
        w.begin_object()?;
        json_bool_field(w, "authenticated", is_auth)?;
        json_usize_field(w, "total_registered", total_registered)?;
        json_usize_field(w, "visible_count", cards.len())?;
        if let Some(freshness) = freshness_check {
            json_str_field(w, "freshness_check", freshness)?;
        }
        w.property("cards")?;
        w.begin_array()?;
        for card in cards {
            let kind_str = card.kind.as_str();
            let prefix = visible
                .iter()
                .find(|r| r.definition.kind.as_str() == kind_str)
                .map_or("", |r| r.permission_prefix.as_str());
            let mut req_perm = StackFmt::<128>::new();
            let _ = memory_write! {
                into: req_perm,
                format: format_args!("{prefix}:view"),
            };
            let title = cms.translate(locale, &card.title);
            let desc = cms.translate(locale, &card.description);
            w.begin_object()?;
            json_str_field(w, "kind", kind_str)?;
            json_str_field(w, "title", &title)?;
            json_str_field(w, "description", &desc)?;
            json_str_field(w, "href", &card.href)?;
            json_str_field(w, "permission_prefix", prefix)?;
            json_str_field(w, "required_permission", req_perm.as_str())?;
            w.end_object()?;
        }
        w.end_array()?;
        w.end_object()
    })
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
    for rec in &visible {
        let mut d = rec.definition.clone();
        ensure_dashboard_routes(&mut d, base_trimmed);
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
        Some(classify_freshness(
            raw.now_unix_secs,
            raw.now_unix_secs,
            policy,
        )?)
    } else {
        None
    };
    let visible_count = i64::try_from(visible.len()).unwrap_or(i64::MAX);
    let total_i64 = i64::try_from(total_registered).unwrap_or(i64::MAX);
    rt.env.otel_emit_borrowed(
        LogLevel::Debug,
        "effect_cms::dashboards",
        "cms.dashboard.summarized",
        &[
            ("resources", SinkFieldValue::I64(total_i64)),
            ("visible", SinkFieldValue::I64(visible_count)),
        ],
    );
    serialize_dashboard_summary(
        &rt.cms,
        &cards,
        &visible,
        locale,
        is_auth,
        total_registered,
        freshness_check.as_deref(),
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
    let bytes = raw.as_bytes();
    for &b in bytes {
        if b == 0 || b == b'/' || b == b'\\' {
            return Err((
                MandrillStatus::InvalidArg,
                "record_id must not contain '/', '\\', or NUL bytes",
            ));
        }
    }
    for win in bytes.windows(3) {
        if matches!(
            win,
            [b'%', b'2', b'f' | b'F'] | [b'%', b'5', b'c' | b'C'] | [b'%', b'0', b'0']
        ) {
            return Err((
                MandrillStatus::InvalidArg,
                "record_id must not contain percent-encoded slash, backslash, or NUL",
            ));
        }
    }
    let mut out = String::with_capacity(bytes.len());
    for &b in bytes {
        let is_unreserved = b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b'~');
        if is_unreserved {
            out.push(char::from(b));
        } else {
            let _ = memory_write! { into: out, format: format_args!("%{b:02X}"), };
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
    let prefix = join_path_segment(base, kind);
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
        pick(&set.list, join_path_segment(&prefix, "list"))
    };
    let detail_fallback = join_path_segment(&prefix, id_seg);
    let edit_fallback = join_path_segment(&detail_fallback, "edit");
    let delete_fallback = join_path_segment(&detail_fallback, "delete");
    ResourceRouteSet {
        dashboard,
        list,
        detail: pick(&set.detail, detail_fallback.clone()),
        new: pick(&set.new, join_path_segment(&prefix, "new")),
        new_post: pick(&set.new_post, prefix),
        edit: pick(&set.edit, edit_fallback),
        edit_post: pick(&set.edit_post, detail_fallback),
        delete: pick(&set.delete, delete_fallback),
        aux: set.aux.clone(),
    }
}

fn pick_surface_path<'a>(routes: &'a ResourceRouteSet, surface: &str) -> &'a str {
    match surface {
        "dashboard" => &routes.dashboard,
        "detail" => &routes.detail,
        "new" => &routes.new,
        "new-post" | "new_post" => &routes.new_post,
        "edit" => &routes.edit,
        "edit-post" | "edit_post" => &routes.edit_post,
        "delete" => &routes.delete,
        _ => &routes.list,
    }
}

fn serialize_resolved_route_set(
    kind: &str,
    unified: bool,
    surface: &str,
    selected: &ResourceRouteSet,
    resolved_path: &str,
    encoded_id: &str,
    title: &str,
) -> BridgeResult<String> {
    build_json_string(|w| {
        w.begin_object()?;
        json_str_field(w, "kind", kind)?;
        json_str_field(w, "route_mode", if unified { "unified" } else { "split" })?;
        json_str_field(w, "surface", surface)?;
        json_str_field(w, "dashboard", &selected.dashboard)?;
        json_str_field(w, "list", &selected.list)?;
        json_str_field(w, "detail", &selected.detail)?;
        json_str_field(w, "new", &selected.new)?;
        json_str_field(w, "new_post", &selected.new_post)?;
        json_str_field(w, "edit", &selected.edit)?;
        json_str_field(w, "edit_post", &selected.edit_post)?;
        json_str_field(w, "delete", &selected.delete)?;
        json_str_field(w, "resolved_path", resolved_path)?;
        json_str_field(w, "encoded_id", encoded_id)?;
        json_str_field(w, "title", title)?;
        w.end_object()
    })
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
        if raw.manage_view != 0 {
            "manage"
        } else {
            "list"
        }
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
        resolved_path
    })?;
    let title = cms.translate(locale, &resource_mode_title(&syn_req, &def, &view_mode, None));
    cms.env.otel_emit_borrowed(
        LogLevel::Debug,
        "effect_cms::routing",
        "cms.route.resolved",
        &[
            ("resource", SinkFieldValue::Str(kind)),
            ("surface", SinkFieldValue::Str(surface)),
            ("unified", SinkFieldValue::Bool(unified)),
        ],
    );
    serialize_resolved_route_set(
        kind,
        unified,
        surface,
        &selected,
        resolved_path,
        &encoded_id,
        &title,
    )
}
