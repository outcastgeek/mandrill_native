//! Bridges for `effect_cms::validation`, `effect_cms::mutations`, `effect_cms::commands`,
//! and `effect_cms::forms`:
//! - `cms_validate_action_multi`: W6 `ActionValidationService::validate_action_input_prepared`
//!   backed by `PreparedCmsMemory::validation_results()` in `REGION_CMS`, preserving ALL issues.
//! - `cms_execute_command_checked`: W7 `execute_resource_mutation` enforcing validation-before-mutation
//!   and pre-cancellation (0 command executor invocations on validation failure or cancellation).
//! - `cms_validate_relations_v2` & `cms_validate_relation_rows_via_service`: W20 `RelationValidationService`.
//! - `cms_mutate_relations`: W20 -> W21 `RelationValidationService` -> `RelationMutationService`.
//! - `cms_form_evaluate`: W5 `forms::Service::rehydrate` + multi-issue validation + CSRF + optional HTML.

use super::platform::{CmsBridgeError, build_definition_services};
use super::{
    JSON_DEPTH, RegisteredResource, j_as_arr, j_as_obj, j_bool, j_for_each_entry, j_i64, j_str_or,
    json_obj, render, write_json_value_to_string,
};
use crate::abi::MandrillStatus;
use crate::effect_ops::parse_json_value;
use crate::ffi::{BridgeResult, map_memory_status};
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner};
use effect::{AtomicRef, Exit, JsonValue, effect, effect_fail, effect_from_result, effect_sync};
use effect_cms::CMSRequestContext;
use effect_cms::commands::{
    CommandInput, InputBytes, MutationResult, ResourceCommandBindings, ResourceCommandExecutor,
};
use effect_cms::definitions::{
    DefinitionRegistry, RESOURCE_VIEW_MODE_EDIT, RESOURCE_VIEW_MODE_NEW, ResourceAction,
    ResourceFieldKey, ResourceKind, ResourceRelationDefinition, ResourceRelationKeyDefinition,
    ResourceViewMode, new_resource_relation_descriptor,
};
use effect_cms::forms::decide_mode;
use effect_cms::mutations::{
    MutationFailure, RelationMutationInput, RelationMutationOutcome, RelationMutationService,
    execute_resource_mutation, new_relation_mutation_binding, new_relation_mutation_service,
    observe_relation_before_accepted, observe_relation_mutation_applied,
};
use effect_cms::queries::{
    QueryValues, RelationSelection, append_encoded_query, parse_relation_selection,
};
use effect_cms::temporal::{
    DATE_TIME_VALIDATION_VALID, TemporalZone, normalize_date_time_form_values,
    parse_duration_minutes,
};
use effect_cms::validation::{
    ActionValidator, Bindings, CODE_INVALID_REQUEST, CODE_VALID, PreparedActionValidationError,
    PreparedActionValidationOutcome, PreparedValidationResult, RelationRowInput, RelationRowIssue,
    RelationRowsApplicationResult, RelationRowsDraft, RelationValidationCause,
    RelationValidationInput, RelationValidationOutcome, RelationValidationService,
    VALIDATION_ISSUE_INVALID_DATETIME, VALIDATION_ISSUE_INVALID_DURATION,
    VALIDATION_ISSUE_INVALID_OPTION, VALIDATION_ISSUE_INVALID_TIMEZONE,
    VALIDATION_ISSUE_INVALID_URL, VALIDATION_ISSUE_REQUIRED, VALIDATION_ISSUE_SCOPE_FIELD,
    VALIDATION_ISSUE_SCOPE_FORM, VALIDATION_ISSUE_SOURCE_MANUAL, ValidationCode, ValidationError,
    ValidationIssue, ValidationIssueCode, ValidationIssueScope, ValidationIssueSource,
    ValidationResult, invalid_validation_result_with_issues, new_relation_validation_binding,
    new_relation_validation_service, observe_relation_rows_rejected,
    observe_relation_rows_validated, success_validation_result,
};
use effect_html::security::is_safe_url;
use effect_server::Request;
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

// ---------------------------------------------------------------------------
// Synthetic Form Request & Multi-Issue Field Validator
// ---------------------------------------------------------------------------

fn encode_form_pairs(values_obj: Option<&JsonValue>) -> String {
    let Some(map) = values_obj else {
        return String::new();
    };
    let mut qv: QueryValues = BTreeMap::new();
    j_for_each_entry(map, |k, v| {
        let text = match v {
            JsonValue::String(s) => s.clone(),
            JsonValue::Bool(b) => b.to_string(),
            JsonValue::Number(n) => n.to_string(),
            JsonValue::Null | JsonValue::Array(_) | JsonValue::Object(_) => String::new(),
        };
        qv.entry(InputBytes::from(k))
            .or_default()
            .push(InputBytes::from(text));
    });
    let encoded = append_encoded_query("", &qv);
    encoded.strip_prefix('?').unwrap_or(&encoded).to_owned()
}

fn build_form_post_request(
    kind: &str,
    record_id: &str,
    values_obj: Option<&JsonValue>,
    cancelled: bool,
) -> BridgeResult<Request> {
    let mut uri = format!("/admin/cms/{kind}");
    if !record_id.trim().is_empty() {
        let mut qv: QueryValues = BTreeMap::new();
        let _ = qv.insert(InputBytes::from("id"), vec![InputBytes::from(record_id.trim())]);
        uri = append_encoded_query(&uri, &qv);
    }
    let body = encode_form_pairs(values_obj);
    let native = effect_server::native::http::Request::builder()
        .method(effect_server::native::http::Method::POST)
        .uri(&uri)
        .header("content-type", "application/x-www-form-urlencoded")
        .body(effect_server::native::axum::body::Body::from(body))
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid synthetic CMS form request"))?;
    let cancel = effect::Cancellation::try_new()
        .map_err(|_| (MandrillStatus::InternalDefect, "cancellation allocation failed"))?;
    if cancelled {
        let _ = cancel.request();
    }
    Request::from_native(native, cancel)
        .map_err(|_| (MandrillStatus::InternalDefect, "synthetic form Request failed"))
}

fn make_field_issue(
    section_key: &str,
    fd: &effect_cms::definitions::ResourceFormFieldDefinition,
    code: &str,
    message: String,
) -> ValidationIssue {
    ValidationIssue {
        code: ValidationIssueCode::new(code),
        source: ValidationIssueSource::new(VALIDATION_ISSUE_SOURCE_MANUAL),
        scope: ValidationIssueScope::new(VALIDATION_ISSUE_SCOPE_FIELD),
        path: fd.name.clone(),
        field: fd.name.clone(),
        field_id: fd.input_id.clone(),
        field_key: fd.key.as_str().to_owned(),
        section_key: section_key.to_owned(),
        message_key: format!("validation.{code}"),
        args: BTreeMap::new(),
        message,
    }
}

fn collect_resource_field_issues(
    rec: &RegisteredResource,
    values: &BTreeMap<InputBytes, InputBytes>,
) -> Vec<ValidationIssue> {
    let mut issues = Vec::new();
    for sec in rec.definition.form.sections.to_vec() {
        let sk = sec.key.as_str();
        for fd in sec.fields.to_vec() {
            let raw = values
                .get(fd.name.as_bytes())
                .or_else(|| values.get(fd.key.as_str().as_bytes()))
                .and_then(|v| v.to_str().ok())
                .unwrap_or("")
                .trim();
            if fd.required && raw.is_empty() {
                issues.push(make_field_issue(
                    sk,
                    &fd,
                    VALIDATION_ISSUE_REQUIRED,
                    format!("{} is required", fd.name),
                ));
                continue;
            }
            if raw.is_empty() {
                continue;
            }
            validate_non_empty_field_value(rec, sk, &fd, raw, &mut issues);
        }
    }
    issues
}

fn validate_non_empty_field_value(
    rec: &RegisteredResource,
    sk: &str,
    fd: &effect_cms::definitions::ResourceFormFieldDefinition,
    raw: &str,
    issues: &mut Vec<ValidationIssue>,
) {
    if let Some(extras) = rec.form_defaults.get(&fd.name)
        && !extras.options.is_empty()
        && !extras.options.iter().any(|(ov, _)| ov == raw)
    {
        issues.push(make_field_issue(
            sk,
            fd,
            VALIDATION_ISSUE_INVALID_OPTION,
            format!("{} has an invalid option", fd.name),
        ));
    }
    match fd.kind.as_str() {
        "url" if !is_safe_url(raw) => issues.push(make_field_issue(
            sk,
            fd,
            VALIDATION_ISSUE_INVALID_URL,
            format!("{} must be a safe URL", fd.name),
        )),
        "duration" if parse_duration_minutes(raw).is_none() => issues.push(make_field_issue(
            sk,
            fd,
            VALIDATION_ISSUE_INVALID_DURATION,
            format!("{} must be a valid duration", fd.name),
        )),
        "timezone" if TemporalZone::iana(raw).is_none() => issues.push(make_field_issue(
            sk,
            fd,
            VALIDATION_ISSUE_INVALID_TIMEZONE,
            format!("{} must be a valid IANA timezone", fd.name),
        )),
        "datetime" => {
            let (_, _, code) = normalize_date_time_form_values(raw, "UTC");
            if code != DATE_TIME_VALIDATION_VALID {
                issues.push(make_field_issue(
                    sk,
                    fd,
                    VALIDATION_ISSUE_INVALID_DATETIME,
                    format!("{} must be a valid date-time", fd.name),
                ));
            }
        }
        _ => {}
    }
}

fn build_multi_issue_validator(
    rec: RegisteredResource,
) -> ActionValidator<CommandInput, CmsBridgeError, MandrillRuntimeEnv> {
    Arc::new(move |req: &Request, input: AtomicRef<CommandInput>| {
        if req.cancellation().is_requested() {
            return effect_fail! {
                error: CmsBridgeError::Status {
                    status: MandrillStatus::Cancelled,
                    message: "action validation cancelled".to_owned(),
                },
            };
        }
        let rec_ref = rec.clone();
        effect! {
            let rec_inner = rec_ref.clone();
            let values = input.with(|ci| ci.form_values.clone())?;
            let issues = collect_resource_field_issues(&rec_inner, &values);
            let checked = ValidationError::new(issues)
                .map_or(Ok(()), |err| Err(CmsBridgeError::Validation(err)));
            effect_from_result! { once; result: checked, }?;
            ()
        }
    })
}

fn validation_issue_to_json(issue: &ValidationIssue) -> JsonValue {
    let mut o = BTreeMap::new();
    let _ = o.insert("code".to_owned(), JsonValue::String(issue.code.as_str().to_owned()));
    let _ = o.insert("source".to_owned(), JsonValue::String(issue.source.as_str().to_owned()));
    let _ = o.insert("scope".to_owned(), JsonValue::String(issue.scope.as_str().to_owned()));
    let _ = o.insert("path".to_owned(), JsonValue::String(issue.path.clone()));
    let _ = o.insert("field".to_owned(), JsonValue::String(issue.field.clone()));
    let _ = o.insert("field_id".to_owned(), JsonValue::String(issue.field_id.clone()));
    let _ = o.insert("field_key".to_owned(), JsonValue::String(issue.field_key.clone()));
    let _ = o.insert("section_key".to_owned(), JsonValue::String(issue.section_key.clone()));
    let _ = o.insert("message_key".to_owned(), JsonValue::String(issue.message_key.clone()));
    let _ = o.insert("message".to_owned(), JsonValue::String(issue.message.clone()));
    json_obj(o)
}

fn prepared_validation_result_to_json(res: &PreparedValidationResult, valid: bool) -> JsonValue {
    let issues: Vec<JsonValue> = res
        .issues()
        .map(|iss| {
            let mut o = BTreeMap::new();
            let _ = o.insert("code".to_owned(), JsonValue::String(iss.code.to_owned()));
            let _ = o.insert("source".to_owned(), JsonValue::String(iss.source.to_owned()));
            let _ = o.insert("scope".to_owned(), JsonValue::String(iss.scope.to_owned()));
            let _ = o.insert("path".to_owned(), JsonValue::String(iss.path.to_owned()));
            let _ = o.insert("field".to_owned(), JsonValue::String(iss.field.to_owned()));
            let _ = o.insert("field_id".to_owned(), JsonValue::String(iss.field_id.to_owned()));
            let _ = o.insert("field_key".to_owned(), JsonValue::String(iss.field_key.to_owned()));
            let _ = o.insert("section_key".to_owned(), JsonValue::String(iss.section_key.to_owned()));
            let _ = o.insert("message_key".to_owned(), JsonValue::String(iss.message_key.to_owned()));
            let _ = o.insert("message".to_owned(), JsonValue::String(iss.message.to_owned()));
            json_obj(o)
        })
        .collect();
    let mut root = BTreeMap::new();
    let _ = root.insert("valid".to_owned(), JsonValue::Bool(valid));
    let _ = root.insert("action".to_owned(), JsonValue::String(res.action().to_owned()));
    let _ = root.insert("code".to_owned(), JsonValue::String(res.code().to_owned()));
    let _ = root.insert("message".to_owned(), JsonValue::String(res.message().to_owned()));
    let _ = root.insert("http_status".to_owned(), JsonValue::from(if valid { 200 } else { 422 }));
    let _ = root.insert("submit_disabled".to_owned(), JsonValue::Bool(res.submit_disabled));
    let _ = root.insert(
        "requires_rehydrate".to_owned(),
        JsonValue::Bool(res.requires_rehydrate),
    );
    let _ = root.insert(
        "issue_count".to_owned(),
        JsonValue::from(i64::try_from(issues.len()).unwrap_or(i64::MAX)),
    );
    let _ = root.insert("issues".to_owned(), JsonValue::Array(issues));
    json_obj(root)
}

// ---------------------------------------------------------------------------
// 1. W6 Multi-Issue Action Validation (`ActionValidationService` in `REGION_CMS`)
// ---------------------------------------------------------------------------

/// Validate a resource action through `effect_cms::validation::ActionValidationService`
/// backed by `PreparedCmsMemory::validation_results()` in `REGION_CMS`, preserving ALL issues.
pub fn cms_validate_action_multi(
    rt: &MandrillRuntimeInner,
    kind: &str,
    action: &str,
    payload_json: &str,
) -> BridgeResult<String> {
    let rec = rt.cms.lookup_resource(kind)?;
    let parsed = parse_json_value(payload_json, JSON_DEPTH)
        .map_err(|st| (st, "invalid action validation payload JSON"))?;
    let obj = j_as_obj(&parsed).ok_or((MandrillStatus::InvalidArg, "payload must be JSON object"))?;
    let record_id = j_str_or(obj, "record_id", &j_str_or(obj, "id", ""));
    let values_obj = obj.get("values").and_then(j_as_obj).or(Some(obj));
    let cancelled = j_bool(obj, "cancelled").unwrap_or(false);
    let req = build_form_post_request(kind, &record_id, values_obj, cancelled)?;

    let rk = ResourceKind::new(kind);
    let ra = ResourceAction::new(action);
    let bindings = Bindings::default();
    bindings.set(rk.clone(), ra.clone(), Some(build_multi_issue_validator(rec)));
    let cfg = rt.cms.platform_config();
    let services = build_definition_services(
        rt.cms.all_definitions(),
        &cfg,
        bindings,
        ResourceCommandBindings::default(),
    );
    let results_pool = rt
        .cms
        .with_prepared_bundle(&rt.memory, |b| Ok(Arc::clone(b.memory.validation_results())))?;
    let eff = services
        .validation
        .validate_action_input_prepared(Some(&req), &rk, &ra, results_pool);
    let exit = rt
        .env
        .block_on_framed(&eff)
        .map_err(|e| (map_memory_status(e), "ActionValidationService execution refused"))?;
    match exit {
        Exit::Success(PreparedActionValidationOutcome::Accepted { result, .. }) => {
            write_json_value_to_string(&prepared_validation_result_to_json(&result, true))
        }
        Exit::Success(
            PreparedActionValidationOutcome::Rejected { result, .. }
            | PreparedActionValidationOutcome::Stopped { result, .. },
        ) => write_json_value_to_string(&prepared_validation_result_to_json(&result, false)),
        Exit::Fail(PreparedActionValidationError::Memory(mem)) => {
            Err((map_memory_status(mem), "REGION_CMS validation results pool refused"))
        }
        Exit::Fail(PreparedActionValidationError::Validation(_)) => {
            Err((MandrillStatus::InvalidArg, "action validation failed"))
        }
        Exit::Interrupted => Err((MandrillStatus::Cancelled, "action validation cancelled")),
        Exit::Die(_) | Exit::FinalizationFailed(_) => {
            Err((MandrillStatus::InternalDefect, "action validation defect"))
        }
    }
}

// ---------------------------------------------------------------------------
// 2. W7 Checked Command Execution (`execute_resource_mutation`)
// ---------------------------------------------------------------------------

fn validation_result_summary_json(vr: &ValidationResult) -> JsonValue {
    let issues: Vec<JsonValue> = vr.issues.iter().map(validation_issue_to_json).collect();
    let mut o = BTreeMap::new();
    let _ = o.insert("code".to_owned(), JsonValue::String(vr.code.as_str().to_owned()));
    let _ = o.insert("message".to_owned(), JsonValue::String(vr.message.clone()));
    let _ = o.insert("submit_disabled".to_owned(), JsonValue::Bool(vr.submit_disabled));
    let _ = o.insert(
        "requires_rehydrate".to_owned(),
        JsonValue::Bool(vr.requires_rehydrate),
    );
    let _ = o.insert(
        "issue_count".to_owned(),
        JsonValue::from(i64::try_from(issues.len()).unwrap_or(i64::MAX)),
    );
    let _ = o.insert("issues".to_owned(), JsonValue::Array(issues));
    json_obj(o)
}

fn serialize_command_outcome(
    outcome: &str,
    http_status: i64,
    exec_calls: usize,
    kind: &str,
    action: &str,
    redirect_route: &str,
    validation: &ValidationResult,
) -> BridgeResult<String> {
    let mut root = BTreeMap::new();
    let _ = root.insert("outcome".to_owned(), JsonValue::String(outcome.to_owned()));
    let _ = root.insert("http_status".to_owned(), JsonValue::from(http_status));
    let _ = root.insert(
        "command_calls".to_owned(),
        JsonValue::from(i64::try_from(exec_calls).unwrap_or(i64::MAX)),
    );
    let _ = root.insert(
        "executor_calls".to_owned(),
        JsonValue::from(i64::try_from(exec_calls).unwrap_or(i64::MAX)),
    );
    let _ = root.insert("kind".to_owned(), JsonValue::String(kind.to_owned()));
    let _ = root.insert("action".to_owned(), JsonValue::String(action.to_owned()));
    let _ = root.insert(
        "redirect_route".to_owned(),
        JsonValue::String(redirect_route.to_owned()),
    );
    let _ = root.insert("validation".to_owned(), validation_result_summary_json(validation));
    write_json_value_to_string(&json_obj(root))
}

fn make_counting_command_executor(
    exec_count: &Arc<AtomicUsize>,
    redirect: &str,
) -> ResourceCommandExecutor<CmsBridgeError, MandrillRuntimeEnv> {
    let counter = Arc::clone(exec_count);
    let rr = redirect.to_owned();
    Arc::new(move |_req: &Request, input: AtomicRef<CommandInput>| {
        let c = Arc::clone(&counter);
        let redir = rr.clone();
        effect! {
            let c = Arc::clone(&c);
            let redir = redir.clone();
            let (k, a) = input.with(|ci| (ci.kind.clone(), ci.action.clone()))?;
            let _ = c.fetch_add(1, Ordering::SeqCst);
            MutationResult {
                kind: k,
                action: a,
                redirect_route: redir,
                redirect_language: String::new(),
                redirect_params: effect_cms::definitions::SharedMap::default(),
            }
        }
    })
}

/// Execute a CMS command strictly via W7 `effect_cms::mutations::execute_resource_mutation`,
/// enforcing validation-before-mutation and pre-cancellation (0 command runs on error/cancel).
pub fn cms_execute_command_checked(
    rt: &MandrillRuntimeInner,
    kind: &str,
    action: &str,
    payload_json: &str,
) -> BridgeResult<String> {
    let rec = rt.cms.lookup_resource(kind)?;
    let parsed = parse_json_value(payload_json, JSON_DEPTH)
        .map_err(|st| (st, "invalid command payload JSON"))?;
    let obj = j_as_obj(&parsed).ok_or((MandrillStatus::InvalidArg, "payload must be JSON object"))?;
    let record_id = j_str_or(obj, "record_id", &j_str_or(obj, "id", ""));
    let redirect = j_str_or(obj, "redirect_route", &format!("/admin/cms/{kind}"));
    let values_obj = obj.get("values").and_then(j_as_obj).or(Some(obj));
    let cancelled = j_bool(obj, "cancelled").unwrap_or(false);
    let req = build_form_post_request(kind, &record_id, values_obj, cancelled)?;

    let rk = ResourceKind::new(kind);
    let ra = ResourceAction::new(action);
    let val_bindings = Bindings::default();
    val_bindings.set(rk.clone(), ra.clone(), Some(build_multi_issue_validator(rec)));
    let exec_count = Arc::new(AtomicUsize::new(0));
    let cmd_bindings = ResourceCommandBindings::default();
    cmd_bindings.set(
        rk.clone(),
        ra.clone(),
        Some(make_counting_command_executor(&exec_count, &redirect)),
    );

    let cfg = rt.cms.platform_config();
    let services = build_definition_services(
        rt.cms.all_definitions(),
        &cfg,
        val_bindings,
        cmd_bindings,
    );
    let eff = execute_resource_mutation(&req, &rk, &ra, &services.validation, &services.commands);
    let exit = rt
        .env
        .block_on_framed(&eff)
        .map_err(|e| (map_memory_status(e), "execute_resource_mutation refused"))?;
    let calls = exec_count.load(Ordering::SeqCst);
    match exit {
        Exit::Success(applied) => {
            let route = applied
                .result()
                .map_or(redirect.as_str(), |r| r.redirect_route.as_str());
            serialize_command_outcome("applied", 200, calls, kind, action, route, applied.validation())
        }
        Exit::Fail(MutationFailure::Rejected(rej)) => {
            let (label, code) = if req.cancellation().is_requested() {
                ("cancelled", 499)
            } else {
                ("rejected", 422)
            };
            serialize_command_outcome(label, code, calls, kind, action, "", rej.validation())
        }
        Exit::Fail(MutationFailure::Failed(failed)) => {
            serialize_command_outcome("failed", 500, calls, kind, action, "", failed.validation())
        }
        Exit::Interrupted => {
            let vr = invalid_validation_result_with_issues(
                ra,
                ValidationCode::new(CODE_INVALID_REQUEST),
                "command cancelled",
                &[],
            );
            serialize_command_outcome("cancelled", 499, calls, kind, action, "", &vr)
        }
        Exit::Die(_) | Exit::FinalizationFailed(_) => {
            Err((MandrillStatus::InternalDefect, "execute_resource_mutation defect"))
        }
    }
}

// ---------------------------------------------------------------------------
// 3. W20 `RelationValidationService` & W21 `RelationMutationService`
// ---------------------------------------------------------------------------

struct BuiltRelationInput {
    input: RelationValidationInput,
    parse_issues: Vec<RelationRowIssue>,
    row_count: usize,
}

fn parse_one_relation_row(
    idx: usize,
    item: &JsonValue,
    desc: &effect_cms::definitions::ResourceRelationDescriptor,
    parse_issues: &mut Vec<RelationRowIssue>,
) -> Option<RelationRowInput> {
    let Some(rm) = j_as_obj(item) else {
        parse_issues.push(RelationRowIssue {
            row: format!("row-{idx}"),
            field: ResourceFieldKey::default(),
            code: "invalid_row".to_owned(),
            message: format!("row {idx}: must be object"),
        });
        return None;
    };
    let key = j_str_or(rm, "key", &format!("row-{idx}"));
    let row_op = j_str_or(rm, "operation", "");
    let tok = j_str_or(rm, "selection", "");
    let selection = if tok.trim().is_empty() {
        RelationSelection::default()
    } else {
        match parse_relation_selection(desc, &tok) {
            Ok(sel) => sel,
            Err(e) => {
                parse_issues.push(RelationRowIssue {
                    row: key.clone(),
                    field: ResourceFieldKey::new("selection"),
                    code: "invalid_target".to_owned(),
                    message: format!("row {idx}: {e}"),
                });
                RelationSelection::default()
            }
        }
    };
    let mut values = BTreeMap::new();
    if let Some(vm) = rm.get("values").and_then(j_as_obj) {
        j_for_each_entry(vm, |k, v| {
            if let Some(s) = v.as_str() {
                let _ = values.insert(ResourceFieldKey::new(k), s.to_owned());
            }
        });
    }
    let pos = j_i64(rm, "position");
    Some(RelationRowInput {
        key,
        revision: j_str_or(rm, "revision", ""),
        operation: row_op,
        selection,
        values,
        position: pos.unwrap_or(0),
        has_position: pos.is_some(),
    })
}

fn normalize_relation_op(op: &str) -> Option<&'static str> {
    match op.trim() {
        "attach" | "link" => Some("link"),
        "detach" | "unlink" => Some("unlink"),
        "select" => Some("select"),
        "replace" => Some("replace"),
        "create_related" => Some("create_related"),
        "edit_related" => Some("edit_related"),
        "delete_related" => Some("delete_related"),
        "reorder" => Some("reorder"),
        _ => None,
    }
}

fn normalize_save_mode(raw: &str) -> String {
    match raw.trim() {
        "replace" | "replacement" => "replacement".to_owned(),
        "patch" => "patch".to_owned(),
        "" => String::new(),
        other => other.to_owned(),
    }
}

fn normalize_relation_def(def: &ResourceRelationDefinition) -> ResourceRelationDefinition {
    let mut out = def.clone();
    if out.target.as_str().is_empty() && out.targets.is_empty() && !out.name.trim().is_empty() {
        out.target = ResourceKind::new(out.name.trim());
    }
    if out.keys.is_empty()
        && out.through.is_empty()
        && out.inverse_of.is_empty()
        && out.targets.is_empty()
    {
        out.keys.push(ResourceRelationKeyDefinition {
            source: ResourceFieldKey::new("id"),
            target: ResourceFieldKey::new("id"),
            r#type: "string".to_owned(),
        });
    }
    let mut seen: BTreeSet<String> = BTreeSet::new();
    let mut ops = Vec::new();
    for raw in &out.operations {
        if let Some(norm) = normalize_relation_op(raw)
            && seen.insert(norm.to_owned())
        {
            ops.push(norm.to_owned());
        }
    }
    if ops.is_empty() {
        ops = vec![
            "select".to_owned(),
            "link".to_owned(),
            "replace".to_owned(),
            "unlink".to_owned(),
            "reorder".to_owned(),
            "create_related".to_owned(),
        ];
    }
    out.operations = ops;
    out.editor.save_mode = normalize_save_mode(&out.editor.save_mode);
    if !out.editor.removal_operation.is_empty()
        && let Some(norm) = normalize_relation_op(&out.editor.removal_operation)
    {
        norm.clone_into(&mut out.editor.removal_operation);
    }
    out
}

fn normalize_definitions_for_relations(
    mut defs: Vec<effect_cms::definitions::ResourceDefinition>,
) -> Vec<effect_cms::definitions::ResourceDefinition> {
    for def in &mut defs {
        def.relations = def.relations.iter().map(normalize_relation_def).collect();
    }
    defs
}

fn parse_relation_payload(
    rec: &RegisteredResource,
    relation_name: &str,
    payload_json: &str,
) -> BridgeResult<BuiltRelationInput> {
    let rel_raw = rec
        .definition
        .relations
        .iter()
        .find(|r| r.name.trim() == relation_name.trim())
        .ok_or((MandrillStatus::NotFound, "unknown CMS relation name"))?;
    let rel_def = normalize_relation_def(rel_raw);
    let desc = new_resource_relation_descriptor(rec.definition.kind.clone(), rel_def.clone())
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid relation descriptor"))?;
    let parsed = parse_json_value(payload_json, JSON_DEPTH)
        .map_err(|st| (st, "invalid relation payload JSON"))?;
    let obj = j_as_obj(&parsed).ok_or((MandrillStatus::InvalidArg, "payload must be JSON object"))?;
    let rows_arr = obj
        .get("rows")
        .and_then(j_as_arr)
        .ok_or((MandrillStatus::InvalidArg, "missing rows array"))?;

    let default_op = rel_def.operations.first().map_or("replace", String::as_str);
    let raw_op = j_str_or(obj, "operation", default_op);
    let operation = normalize_relation_op(&raw_op).map_or_else(|| raw_op.clone(), str::to_owned);
    let save_mode = normalize_save_mode(&j_str_or(obj, "save_mode", &rel_def.editor.save_mode));
    let source_id = j_str_or(obj, "source_id", "src-1");
    let revision = j_str_or(obj, "revision", "rev-1");
    let cancelled = j_bool(obj, "cancelled").unwrap_or(false);

    let mut parse_issues = Vec::new();
    let mut row_inputs = Vec::with_capacity(rows_arr.len());
    for (idx, item) in rows_arr.iter().enumerate() {
        if let Some(row) = parse_one_relation_row(idx, item, &desc, &mut parse_issues) {
            row_inputs.push(row);
        }
    }
    let req = build_form_post_request(rec.definition.kind.as_str(), &source_id, None, cancelled)?;
    Ok(BuiltRelationInput {
        input: RelationValidationInput {
            request: Some(req),
            source: rec.definition.kind.clone(),
            relation: relation_name.trim().to_owned(),
            source_id,
            revision,
            operation,
            save_mode,
            rows: row_inputs,
        },
        parse_issues,
        row_count: rows_arr.len(),
    })
}

fn build_relation_validation_service(
    definitions: Vec<effect_cms::definitions::ResourceDefinition>,
    source: ResourceKind,
    relation_name: &str,
) -> BridgeResult<RelationValidationService<CmsBridgeError, MandrillRuntimeEnv>> {
    let check = Arc::new(|draft: RelationRowsDraft| {
        effect_sync! {
            body: move || {
                let mut issues = Vec::new();
                let mut seen: BTreeSet<String> = BTreeSet::new();
                let rows = draft.rows();
                for row in &rows {
                    if row.selection.is_valid() && !seen.insert(row.selection.identity()) {
                        issues.push(RelationRowIssue {
                            row: row.key.clone(),
                            field: ResourceFieldKey::new("selection"),
                            code: "duplicate".to_owned(),
                            message: format!("row {}: duplicate relation selection", row.key),
                        });
                    }
                }
                if let Some(def) = draft.descriptor().definition() {
                    let count = i64::try_from(rows.len()).unwrap_or(i64::MAX);
                    if let Some(min) = def.editor.minimum && count < min {
                        issues.push(RelationRowIssue {
                            row: String::new(),
                            field: ResourceFieldKey::default(),
                            code: "min_rows".to_owned(),
                            message: format!("minimum {min} rows required"),
                        });
                    }
                    if let Some(max) = def.editor.maximum && count > max {
                        issues.push(RelationRowIssue {
                            row: String::new(),
                            field: ResourceFieldKey::default(),
                            code: "max_rows".to_owned(),
                            message: format!("maximum {max} rows allowed"),
                        });
                    }
                }
                if issues.is_empty() {
                    observe_relation_rows_validated(draft.clone()).unwrap_or_default()
                } else {
                    observe_relation_rows_rejected(draft.clone(), issues, None)
                }
            },
        }
    });
    let app_validator = Arc::new(|_draft: RelationRowsDraft| {
        effect_sync! { body: RelationRowsApplicationResult::default, }
    });
    let binding = new_relation_validation_binding(source, relation_name, check, app_validator)
        .map_err(|_| (MandrillStatus::InvalidConfig, "relation validation binding failed"))?;
    let registry = Arc::new(DefinitionRegistry::new(normalize_definitions_for_relations(
        definitions,
    )));
    new_relation_validation_service(registry, binding)
        .map_err(|_| (MandrillStatus::InvalidConfig, "RelationValidationService build failed"))
}

fn relation_issue_to_json(iss: &RelationRowIssue) -> JsonValue {
    let mut o = BTreeMap::new();
    let _ = o.insert("row".to_owned(), JsonValue::String(iss.row.clone()));
    let _ = o.insert("field".to_owned(), JsonValue::String(iss.field.as_str().to_owned()));
    let _ = o.insert("code".to_owned(), JsonValue::String(iss.code.clone()));
    let _ = o.insert("message".to_owned(), JsonValue::String(iss.message.clone()));
    json_obj(o)
}

fn run_relation_validation(
    rt: &MandrillRuntimeInner,
    kind: &str,
    relation_name: &str,
    payload_json: &str,
) -> BridgeResult<(Option<RelationValidationOutcome<CmsBridgeError>>, Vec<RelationRowIssue>, usize)> {
    let rec = rt.cms.lookup_resource(kind)?;
    let built = parse_relation_payload(&rec, relation_name, payload_json)?;
    if !built.parse_issues.is_empty() {
        return Ok((None, built.parse_issues, built.row_count));
    }
    let service = build_relation_validation_service(
        rt.cms.all_definitions(),
        rec.definition.kind,
        relation_name.trim(),
    )?;
    let eff = service.validate(built.input);
    let exit = rt
        .env
        .block_on_framed(&eff)
        .map_err(|e| (map_memory_status(e), "RelationValidationService execution refused"))?;
    match exit {
        Exit::Success(outcome) => Ok((outcome, Vec::new(), built.row_count)),
        Exit::Fail(_) => Err((MandrillStatus::InvalidArg, "relation validation failed")),
        Exit::Interrupted => Err((MandrillStatus::Cancelled, "relation validation cancelled")),
        Exit::Die(_) | Exit::FinalizationFailed(_) => {
            Err((MandrillStatus::InternalDefect, "relation validation defect"))
        }
    }
}

/// Validate relation rows strictly via `effect_cms::validation::RelationValidationService`.
pub fn cms_validate_relations_v2(
    rt: &MandrillRuntimeInner,
    kind: &str,
    relation_name: &str,
    payload_json: &str,
) -> BridgeResult<String> {
    let (outcome, parse_issues, count) =
        run_relation_validation(rt, kind, relation_name, payload_json)?;
    let mut out = BTreeMap::new();
    let _ = out.insert(
        "count".to_owned(),
        JsonValue::from(i64::try_from(count).unwrap_or(i64::MAX)),
    );
    if !parse_issues.is_empty() {
        let _ = out.insert("valid".to_owned(), JsonValue::Bool(false));
        let _ = out.insert("status".to_owned(), JsonValue::String("rejected".to_owned()));
        let _ = out.insert(
            "issues".to_owned(),
            JsonValue::Array(parse_issues.iter().map(relation_issue_to_json).collect()),
        );
        return write_json_value_to_string(&json_obj(out));
    }
    match outcome {
        Some(RelationValidationOutcome::Accepted(_)) => {
            let _ = out.insert("valid".to_owned(), JsonValue::Bool(true));
            let _ = out.insert("status".to_owned(), JsonValue::String("accepted".to_owned()));
            let _ = out.insert("issues".to_owned(), JsonValue::Array(Vec::new()));
        }
        Some(RelationValidationOutcome::Rejected(rej)) => {
            let is_cancel = matches!(rej.cause(), Some(RelationValidationCause::Cancelled));
            let _ = out.insert("valid".to_owned(), JsonValue::Bool(false));
            let _ = out.insert(
                "status".to_owned(),
                JsonValue::String(if is_cancel { "cancelled" } else { "rejected" }.to_owned()),
            );
            let _ = out.insert(
                "issues".to_owned(),
                JsonValue::Array(rej.issues().iter().map(relation_issue_to_json).collect()),
            );
            if let Some(c) = rej.cause() {
                let _ = out.insert("cause".to_owned(), JsonValue::String(c.to_string()));
            }
        }
        None => {
            let _ = out.insert("valid".to_owned(), JsonValue::Bool(false));
            let _ = out.insert("status".to_owned(), JsonValue::String("rejected".to_owned()));
            let _ = out.insert("issues".to_owned(), JsonValue::Array(Vec::new()));
        }
    }
    write_json_value_to_string(&json_obj(out))
}

fn serialize_relation_mutation_outcome(
    outcome: &str,
    before_calls: usize,
    executor_calls: usize,
    revision: &str,
    row_count: usize,
    issues: &[RelationRowIssue],
    cause: Option<String>,
) -> BridgeResult<String> {
    let mut out = BTreeMap::new();
    let _ = out.insert("outcome".to_owned(), JsonValue::String(outcome.to_owned()));
    let _ = out.insert(
        "before_calls".to_owned(),
        JsonValue::from(i64::try_from(before_calls).unwrap_or(i64::MAX)),
    );
    let _ = out.insert(
        "executor_calls".to_owned(),
        JsonValue::from(i64::try_from(executor_calls).unwrap_or(i64::MAX)),
    );
    let _ = out.insert("revision".to_owned(), JsonValue::String(revision.to_owned()));
    let _ = out.insert(
        "row_count".to_owned(),
        JsonValue::from(i64::try_from(row_count).unwrap_or(i64::MAX)),
    );
    let _ = out.insert(
        "issues".to_owned(),
        JsonValue::Array(issues.iter().map(relation_issue_to_json).collect()),
    );
    if let Some(c) = cause {
        let _ = out.insert("cause".to_owned(), JsonValue::String(c));
    }
    write_json_value_to_string(&json_obj(out))
}

fn encode_relation_mutation_exit(
    exit: Exit<Option<RelationMutationOutcome<CmsBridgeError>>, CmsBridgeError>,
    bc_val: usize,
    ec_val: usize,
    row_count: usize,
) -> BridgeResult<String> {
    match exit {
        Exit::Success(Some(RelationMutationOutcome::Applied(app))) => {
            serialize_relation_mutation_outcome("applied", bc_val, ec_val, &app.revision(), row_count, &[], None)
        }
        Exit::Success(Some(RelationMutationOutcome::Rejected(rej))) => {
            serialize_relation_mutation_outcome(
                "rejected",
                bc_val,
                ec_val,
                "",
                row_count,
                &rej.issues(),
                rej.cause().map(ToString::to_string),
            )
        }
        Exit::Success(Some(RelationMutationOutcome::Failed(f))) => {
            serialize_relation_mutation_outcome(
                "failed",
                bc_val,
                ec_val,
                "",
                row_count,
                &[],
                Some(f.cause().to_string()),
            )
        }
        Exit::Success(Some(RelationMutationOutcome::Unresolved(u))) => {
            serialize_relation_mutation_outcome(
                "unresolved",
                bc_val,
                ec_val,
                "",
                row_count,
                &[],
                Some(u.cause().to_string()),
            )
        }
        Exit::Success(None) => serialize_relation_mutation_outcome(
            "rejected",
            bc_val,
            ec_val,
            "",
            row_count,
            &[],
            Some("zero mutation outcome".to_owned()),
        ),
        Exit::Fail(_) => Err((MandrillStatus::InvalidArg, "relation mutation failed")),
        Exit::Interrupted => Err((MandrillStatus::Cancelled, "relation mutation cancelled")),
        Exit::Die(_) | Exit::FinalizationFailed(_) => {
            Err((MandrillStatus::InternalDefect, "relation mutation defect"))
        }
    }
}

fn run_relation_mutation_service(
    rt: &MandrillRuntimeInner,
    kind: &str,
    relation_name: &str,
    validated: effect_cms::validation::ValidatedRelationRows,
    next_rev: String,
    row_count: usize,
) -> BridgeResult<String> {
    let before_calls = Arc::new(AtomicUsize::new(0));
    let exec_calls = Arc::new(AtomicUsize::new(0));
    let bc = Arc::clone(&before_calls);
    let ec = Arc::clone(&exec_calls);
    let before = Arc::new(move |draft: RelationRowsDraft| {
        let c = Arc::clone(&bc);
        effect_sync! {
            body: move || {
                let _ = c.fetch_add(1, Ordering::SeqCst);
                observe_relation_before_accepted(draft.clone())
            },
        }
    });
    let execute = Arc::new(move |req: effect_cms::mutations::RelationMutationRequest| {
        let c = Arc::clone(&ec);
        let r = next_rev.clone();
        effect_sync! {
            body: move || {
                let _ = c.fetch_add(1, Ordering::SeqCst);
                observe_relation_mutation_applied(&req, r.clone())
            },
        }
    });
    let binding = new_relation_mutation_binding(
        ResourceKind::new(kind),
        relation_name.trim(),
        before,
        execute,
    )
    .map_err(|_| (MandrillStatus::InvalidConfig, "RelationMutationBinding failed"))?;
    let service: RelationMutationService<CmsBridgeError, MandrillRuntimeEnv> =
        new_relation_mutation_service(binding)
            .map_err(|_| (MandrillStatus::InvalidConfig, "RelationMutationService failed"))?;
    let draft = validated.draft();
    let eff = service.execute(RelationMutationInput {
        source: ResourceKind::new(kind),
        relation: relation_name.trim().to_owned(),
        source_id: draft.source_id(),
        revision: draft.revision(),
        rows: validated,
    });
    let exit = rt
        .env
        .block_on_framed(&eff)
        .map_err(|e| (map_memory_status(e), "RelationMutationService execution refused"))?;
    encode_relation_mutation_exit(
        exit,
        before_calls.load(Ordering::SeqCst),
        exec_calls.load(Ordering::SeqCst),
        row_count,
    )
}

/// Run the full W20 -> W21 `RelationValidationService` -> `RelationMutationService` pipeline.
pub fn cms_mutate_relations(
    rt: &MandrillRuntimeInner,
    kind: &str,
    relation_name: &str,
    payload_json: &str,
) -> BridgeResult<String> {
    let (val_outcome, parse_issues, row_count) =
        run_relation_validation(rt, kind, relation_name, payload_json)?;
    if !parse_issues.is_empty() {
        return serialize_relation_mutation_outcome(
            "rejected",
            0,
            0,
            "",
            row_count,
            &parse_issues,
            Some("relation selection parse failed".to_owned()),
        );
    }
    let validated = match val_outcome {
        Some(RelationValidationOutcome::Accepted(v)) => v,
        Some(RelationValidationOutcome::Rejected(rej)) => {
            let label = if matches!(rej.cause(), Some(RelationValidationCause::Cancelled)) {
                "cancelled"
            } else {
                "rejected"
            };
            return serialize_relation_mutation_outcome(
                label,
                0,
                0,
                "",
                row_count,
                &rej.issues(),
                rej.cause().map(ToString::to_string),
            );
        }
        None => {
            return serialize_relation_mutation_outcome(
                "rejected",
                0,
                0,
                "",
                row_count,
                &[],
                Some("relation validation produced zero outcome".to_owned()),
            );
        }
    };
    let parsed = parse_json_value(payload_json, JSON_DEPTH)
        .map_err(|st| (st, "invalid relation mutation payload"))?;
    let obj = j_as_obj(&parsed).ok_or((MandrillStatus::InvalidArg, "payload must be object"))?;
    let next_rev = j_str_or(obj, "next_revision", "rev-2");
    run_relation_mutation_service(rt, kind, relation_name, validated, next_rev, row_count)
}

// ---------------------------------------------------------------------------
// 4. W5 `forms::Service` Evaluation, Multi-Issue + CSRF + Rehydration
// ---------------------------------------------------------------------------

fn check_form_csrf_issue(obj: &JsonValue, issues: &mut Vec<ValidationIssue>) -> bool {
    if !j_bool(obj, "require_csrf").unwrap_or(false) {
        return false;
    }
    let sub = j_str_or(obj, "submitted_csrf", &j_str_or(obj, "csrf_token", ""));
    let exp = j_str_or(obj, "expected_csrf", "");
    let mut diff = u8::from(sub.is_empty() || sub.len() != exp.len());
    for (&a, &b) in sub.as_bytes().iter().zip(exp.as_bytes().iter()) {
        diff |= a ^ b;
    }
    if diff != 0 {
        issues.push(ValidationIssue {
            code: ValidationIssueCode::new("invalid_csrf"),
            source: ValidationIssueSource::new(VALIDATION_ISSUE_SOURCE_MANUAL),
            scope: ValidationIssueScope::new(VALIDATION_ISSUE_SCOPE_FORM),
            path: String::new(),
            field: String::new(),
            field_id: String::new(),
            field_key: String::new(),
            section_key: String::new(),
            message_key: "validation.invalid_csrf".to_owned(),
            args: BTreeMap::new(),
            message: "CSRF token missing or invalid".to_owned(),
        });
        return true;
    }
    false
}

fn serialize_form_evaluation(
    page_vm: effect_cms::forms::ResourceFormPageVM,
    action: &ResourceAction,
    issues: &[ValidationIssue],
    csrf_failed: bool,
    html_opt: Option<String>,
) -> BridgeResult<String> {
    let valid = page_vm.status.code.as_str() == CODE_VALID && issues.is_empty();
    let http_status = if valid {
        200
    } else if csrf_failed {
        403
    } else {
        422
    };
    let issues_json: Vec<JsonValue> = issues.iter().map(validation_issue_to_json).collect();
    let mut out = BTreeMap::new();
    let _ = out.insert("valid".to_owned(), JsonValue::Bool(valid));
    let _ = out.insert("http_status".to_owned(), JsonValue::from(http_status));
    let _ = out.insert(
        "mode".to_owned(),
        JsonValue::String(page_vm.mode.as_str().to_owned()),
    );
    let _ = out.insert("action".to_owned(), JsonValue::String(action.as_str().to_owned()));
    let _ = out.insert("title".to_owned(), JsonValue::String(page_vm.title));
    let _ = out.insert(
        "code".to_owned(),
        JsonValue::String(page_vm.status.code.as_str().to_owned()),
    );
    let _ = out.insert(
        "submit_disabled".to_owned(),
        JsonValue::Bool(page_vm.status.submit_disabled),
    );
    let _ = out.insert(
        "requires_rehydrate".to_owned(),
        JsonValue::Bool(page_vm.status.requires_rehydrate),
    );
    let _ = out.insert(
        "issue_count".to_owned(),
        JsonValue::from(i64::try_from(issues_json.len()).unwrap_or(i64::MAX)),
    );
    let _ = out.insert("issues".to_owned(), JsonValue::Array(issues_json));
    if let Some(html_str) = html_opt {
        let _ = out.insert("html".to_owned(), JsonValue::String(html_str));
    }
    write_json_value_to_string(&json_obj(out))
}

/// Evaluate a CMS form submission through `effect_cms::forms::Service::rehydrate`
/// (with multi-issue field validation, optional CSRF verification, and optional HTML render).
pub fn cms_form_evaluate(
    rt: &MandrillRuntimeInner,
    kind: &str,
    payload_json: &str,
) -> BridgeResult<String> {
    let rec = rt.cms.lookup_resource(kind)?;
    let parsed = parse_json_value(payload_json, JSON_DEPTH)
        .map_err(|st| (st, "invalid form evaluation payload JSON"))?;
    let obj = j_as_obj(&parsed).ok_or((MandrillStatus::InvalidArg, "payload must be JSON object"))?;
    let mode_str = j_str_or(obj, "mode", RESOURCE_VIEW_MODE_NEW);
    let record_id = j_str_or(obj, "record_id", &j_str_or(obj, "id", ""));
    let values_obj = obj.get("values").and_then(j_as_obj);

    let mut raw_values: BTreeMap<InputBytes, InputBytes> = BTreeMap::new();
    if let Some(vm) = values_obj {
        j_for_each_entry(vm, |k, v| {
            if let Some(s) = v.as_str() {
                let _ = raw_values.insert(InputBytes::from(k), InputBytes::from(s));
            }
        });
    }
    let mut issues = Vec::new();
    let csrf_failed = check_form_csrf_issue(obj, &mut issues);
    issues.extend(collect_resource_field_issues(&rec, &raw_values));

    let decision = decide_mode(&ResourceViewMode::new(&mode_str));
    let val_result = if issues.is_empty() {
        success_validation_result(decision.action.clone())
    } else {
        invalid_validation_result_with_issues(
            decision.action.clone(),
            ValidationCode::new(if csrf_failed { "invalid_csrf" } else { "invalid" }),
            if csrf_failed {
                "CSRF validation failed"
            } else {
                "Form validation failed"
            },
            &issues,
        )
    };

    let cfg = rt.cms.platform_config();
    let services = build_definition_services(
        rt.cms.all_definitions(),
        &cfg,
        Bindings::default(),
        ResourceCommandBindings::default(),
    );
    let req = build_form_post_request(kind, &record_id, values_obj, false)?;
    let ctx_req = req
        .try_clone()
        .map_err(|e| (map_memory_status(e), "form Request clone refused"))?;
    let ctx = Arc::new(CMSRequestContext::new(ctx_req, None));
    let view_mode = if mode_str == RESOURCE_VIEW_MODE_EDIT {
        ResourceViewMode::new(RESOURCE_VIEW_MODE_EDIT)
    } else {
        ResourceViewMode::new(RESOURCE_VIEW_MODE_NEW)
    };
    let eff = services
        .forms
        .rehydrate(ctx, &req, &ResourceKind::new(kind), &view_mode, val_result);
    let exit = rt
        .env
        .block_on_framed(&eff)
        .map_err(|e| (map_memory_status(e), "forms::Service::rehydrate refused"))?;
    let page_vm = match exit {
        Exit::Success(vm) => vm,
        Exit::Fail(_) => return Err((MandrillStatus::InvalidConfig, "forms::Service failed")),
        Exit::Interrupted => return Err((MandrillStatus::Cancelled, "form evaluation cancelled")),
        Exit::Die(_) | Exit::FinalizationFailed(_) => {
            return Err((MandrillStatus::InternalDefect, "form evaluation defect"));
        }
    };
    let html_opt = if j_bool(obj, "render_html").unwrap_or(false) {
        Some(render::render_form_page_with_state(&rt.cms, kind, payload_json)?)
    } else {
        None
    };
    serialize_form_evaluation(page_vm, &decision.action, &issues, csrf_failed, html_opt)
}
