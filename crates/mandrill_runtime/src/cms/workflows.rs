//! Bridges for `effect_cms::validation`, `effect_cms::mutations`, `effect_cms::commands`,
//! and `effect_cms::forms`:
//! - `cms_validate_action_multi`: W6 `ActionValidationService::validate_action_input_prepared`
//!   backed by `PreparedCmsMemory::validation_results()` in `REGION_CMS`, preserving ALL issues.
//! - `cms_execute_command_checked`: W7 `execute_resource_mutation` enforcing validation-before-mutation
//!   and pre-cancellation (0 command executor invocations on validation failure or cancellation).
//! - `cms_validate_relations_v2`: W20 `RelationValidationService`.
//! - `cms_mutate_relations`: W20 -> W21 `RelationValidationService` -> `RelationMutationService`.
//! - `cms_form_evaluate`: W5 `forms::Service::rehydrate` + multi-issue validation + CSRF + optional HTML.

use super::platform::{CmsBridgeError, build_definition_services};
use super::{
    JSON_DEPTH, RegisteredResource, build_json_string, j_as_arr, j_as_obj, j_bool,
    j_for_each_entry, j_i64, j_str, j_str_or, j_str_or_ref, json_bool_field, json_i64_field,
    json_str_field, json_usize_field, render,
};
use crate::abi::MandrillStatus;
use crate::effect_ops::parse_json_value;
use crate::event_ring::StackFmt;
use crate::ffi::{BridgeResult, map_memory_status};
use crate::http_helpers::OtelTelemetryFrames;
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner};
use effect::{
    AtomicRef, Exit, JsonValue, JsonWriter, LogLevel, SchemaIssue, effect, effect_fail,
    effect_from_result, effect_sync, memory_write,
};
use effect_tracing::SinkFieldValue;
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
use std::collections::BTreeMap;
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
        let entry = match v {
            JsonValue::String(s) => InputBytes::from(s.as_str()),
            JsonValue::Bool(b) => InputBytes::from(if *b { "true" } else { "false" }),
            JsonValue::Number(n) => {
                let mut nbuf = StackFmt::<48>::new();
                let _ = memory_write! { into: nbuf, format: format_args!("{n}"), };
                InputBytes::from(nbuf.as_str())
            }
            JsonValue::Null | JsonValue::Array(_) | JsonValue::Object(_) => InputBytes::from(""),
        };
        qv.entry(InputBytes::from(k)).or_default().push(entry);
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
    let mut uri = String::with_capacity(11 + kind.len());
    let _ = memory_write! { into: uri, format: format_args!("/admin/cms/{kind}"), };
    if !record_id.trim().is_empty() {
        let mut qv: QueryValues = BTreeMap::new();
        let _ = qv.insert(
            InputBytes::from("id"),
            vec![InputBytes::from(record_id.trim())],
        );
        uri = append_encoded_query(&uri, &qv);
    }
    let body = encode_form_pairs(values_obj);
    let native = effect_server::native::http::Request::builder()
        .method(effect_server::native::http::Method::POST)
        .uri(&uri)
        .header("content-type", "application/x-www-form-urlencoded")
        .body(effect_server::native::axum::body::Body::from(body))
        .map_err(|_| {
            (
                MandrillStatus::InvalidArg,
                "invalid synthetic CMS form request",
            )
        })?;
    let cancel = effect::Cancellation::try_new().map_err(|_| {
        (
            MandrillStatus::InternalDefect,
            "cancellation allocation failed",
        )
    })?;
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
    suffix: &str,
) -> ValidationIssue {
    let mut msg_key = StackFmt::<96>::new();
    let _ = memory_write! { into: msg_key, format: format_args!("validation.{code}"), };
    let mut msg = StackFmt::<160>::new();
    let _ = memory_write! { into: msg, format: format_args!("{} {suffix}", fd.name), };
    ValidationIssue {
        code: ValidationIssueCode::new(code),
        source: ValidationIssueSource::new(VALIDATION_ISSUE_SOURCE_MANUAL),
        scope: ValidationIssueScope::new(VALIDATION_ISSUE_SCOPE_FIELD),
        path: fd.name.clone(),
        field: fd.name.clone(),
        field_id: fd.input_id.clone(),
        field_key: fd.key.as_str().to_owned(),
        section_key: section_key.to_owned(),
        message_key: msg_key.as_str().to_owned(),
        args: BTreeMap::new(),
        message: msg.as_str().to_owned(),
    }
}

fn collect_resource_field_issues(
    rec: &RegisteredResource,
    values: &BTreeMap<InputBytes, InputBytes>,
) -> Vec<ValidationIssue> {
    let mut issues = Vec::new();
    rec.definition.form.sections.with(|secs| {
        for sec in secs {
            let sk = sec.key.as_str();
            sec.fields.with(|flds| {
                for fd in flds {
                    let raw = values
                        .get(fd.name.as_bytes())
                        .or_else(|| values.get(fd.key.as_str().as_bytes()))
                        .and_then(|v| v.to_str().ok())
                        .unwrap_or("")
                        .trim();
                    if fd.required && raw.is_empty() {
                        issues.push(make_field_issue(
                            sk,
                            fd,
                            VALIDATION_ISSUE_REQUIRED,
                            "is required",
                        ));
                        continue;
                    }
                    if raw.is_empty() {
                        continue;
                    }
                    validate_non_empty_field_value(rec, sk, fd, raw, &mut issues);
                }
            });
        }
    });
    issues
}

fn validate_non_empty_field_value(
    rec: &RegisteredResource,
    sk: &str,
    fd: &effect_cms::definitions::ResourceFormFieldDefinition,
    raw: &str,
    issues: &mut Vec<ValidationIssue>,
) {
    if let Some(extras) = rec.form_default(&fd.name)
        && !extras.options.is_empty()
        && !extras.options.iter().any(|(ov, _)| ov == raw)
    {
        issues.push(make_field_issue(
            sk,
            fd,
            VALIDATION_ISSUE_INVALID_OPTION,
            "has an invalid option",
        ));
    }
    match fd.kind.as_str() {
        "url" if !is_safe_url(raw) => issues.push(make_field_issue(
            sk,
            fd,
            VALIDATION_ISSUE_INVALID_URL,
            "must be a safe URL",
        )),
        "duration" if parse_duration_minutes(raw).is_none() => issues.push(make_field_issue(
            sk,
            fd,
            VALIDATION_ISSUE_INVALID_DURATION,
            "must be a valid duration",
        )),
        "timezone" if TemporalZone::iana(raw).is_none() => issues.push(make_field_issue(
            sk,
            fd,
            VALIDATION_ISSUE_INVALID_TIMEZONE,
            "must be a valid IANA timezone",
        )),
        "datetime" => {
            let (_, _, code) = normalize_date_time_form_values(raw, "UTC");
            if code != DATE_TIME_VALIDATION_VALID {
                issues.push(make_field_issue(
                    sk,
                    fd,
                    VALIDATION_ISSUE_INVALID_DATETIME,
                    "must be a valid date-time",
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

fn write_validation_issue_json(
    w: &mut JsonWriter,
    issue: &ValidationIssue,
) -> Result<(), SchemaIssue> {
    w.begin_object()?;
    json_str_field(w, "code", issue.code.as_str())?;
    json_str_field(w, "source", issue.source.as_str())?;
    json_str_field(w, "scope", issue.scope.as_str())?;
    json_str_field(w, "path", &issue.path)?;
    json_str_field(w, "field", &issue.field)?;
    json_str_field(w, "field_id", &issue.field_id)?;
    json_str_field(w, "field_key", &issue.field_key)?;
    json_str_field(w, "section_key", &issue.section_key)?;
    json_str_field(w, "message_key", &issue.message_key)?;
    json_str_field(w, "message", &issue.message)?;
    w.end_object()
}

fn serialize_prepared_validation_result(
    res: &PreparedValidationResult,
    valid: bool,
) -> BridgeResult<String> {
    let issue_count = res.issues().count();
    build_json_string(|w| {
        w.begin_object()?;
        json_bool_field(w, "valid", valid)?;
        json_str_field(w, "action", res.action())?;
        json_str_field(w, "code", res.code())?;
        json_str_field(w, "message", res.message())?;
        json_i64_field(w, "http_status", if valid { 200 } else { 422 })?;
        json_bool_field(w, "submit_disabled", res.submit_disabled)?;
        json_bool_field(w, "requires_rehydrate", res.requires_rehydrate)?;
        json_usize_field(w, "issue_count", issue_count)?;
        w.property("issues")?;
        w.begin_array()?;
        for iss in res.issues() {
            w.begin_object()?;
            json_str_field(w, "code", iss.code)?;
            json_str_field(w, "source", iss.source)?;
            json_str_field(w, "scope", iss.scope)?;
            json_str_field(w, "path", iss.path)?;
            json_str_field(w, "field", iss.field)?;
            json_str_field(w, "field_id", iss.field_id)?;
            json_str_field(w, "field_key", iss.field_key)?;
            json_str_field(w, "section_key", iss.section_key)?;
            json_str_field(w, "message_key", iss.message_key)?;
            json_str_field(w, "message", iss.message)?;
            w.end_object()?;
        }
        w.end_array()?;
        w.end_object()
    })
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
    let obj =
        j_as_obj(&parsed).ok_or((MandrillStatus::InvalidArg, "payload must be JSON object"))?;
    let record_id = j_str_or_ref(obj, "record_id", j_str_or_ref(obj, "id", ""));
    let values_obj = obj.get("values").and_then(j_as_obj).or(Some(obj));
    let cancelled = j_bool(obj, "cancelled").unwrap_or(false);
    let req = build_form_post_request(kind, record_id, values_obj, cancelled)?;

    let rk = ResourceKind::new(kind);
    let ra = ResourceAction::new(action);
    let bindings = Bindings::default();
    bindings.set(
        rk.clone(),
        ra.clone(),
        Some(build_multi_issue_validator(rec)),
    );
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
    let exit = rt.env.block_on_framed(&eff).map_err(|e| {
        (
            map_memory_status(e),
            "ActionValidationService execution refused",
        )
    })?;
    match exit {
        Exit::Success(PreparedActionValidationOutcome::Accepted { result, .. }) => {
            serialize_prepared_validation_result(&result, true)
        }
        Exit::Success(
            PreparedActionValidationOutcome::Rejected { result, .. }
            | PreparedActionValidationOutcome::Stopped { result, .. },
        ) => {
            let issue_count = i64::try_from(result.issues().count()).unwrap_or(i64::MAX);
            let mut fields_buf = StackFmt::<256>::new();
            for (idx, field) in result
                .issues()
                .map(|i| if i.field.is_empty() { i.path } else { i.field })
                .filter(|f| !f.is_empty())
                .take(8)
                .enumerate()
            {
                if idx > 0 {
                    let _ = memory_write! { into: fields_buf, format: format_args!(","), };
                }
                let _ = memory_write! { into: fields_buf, format: format_args!("{field}"), };
            }
            rt.env.otel_emit_borrowed(
                LogLevel::Info,
                "effect_cms::validation",
                "cms.validation.failed",
                &[
                    ("resource", SinkFieldValue::Str(kind)),
                    ("action", SinkFieldValue::Str(action)),
                    ("issues", SinkFieldValue::I64(issue_count)),
                    ("fields", SinkFieldValue::Str(fields_buf.as_str())),
                    ("status", SinkFieldValue::I64(422_i64)),
                ],
            );
            OtelTelemetryFrames::record_counter(
                &rt.env,
                "cms_validation_failures_total",
                1,
                &[("resource", kind), ("action", action)],
            );
            serialize_prepared_validation_result(&result, false)
        }
        Exit::Fail(PreparedActionValidationError::Memory(mem)) => Err((
            map_memory_status(mem),
            "REGION_CMS validation results pool refused",
        )),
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

fn write_validation_result_summary_json(
    w: &mut JsonWriter,
    vr: &ValidationResult,
) -> Result<(), SchemaIssue> {
    w.begin_object()?;
    json_str_field(w, "code", vr.code.as_str())?;
    json_str_field(w, "message", &vr.message)?;
    json_bool_field(w, "submit_disabled", vr.submit_disabled)?;
    json_bool_field(w, "requires_rehydrate", vr.requires_rehydrate)?;
    json_usize_field(w, "issue_count", vr.issues.len())?;
    w.property("issues")?;
    w.begin_array()?;
    for iss in &vr.issues {
        write_validation_issue_json(w, iss)?;
    }
    w.end_array()?;
    w.end_object()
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
    build_json_string(|w| {
        w.begin_object()?;
        json_str_field(w, "outcome", outcome)?;
        json_i64_field(w, "http_status", http_status)?;
        json_usize_field(w, "command_calls", exec_calls)?;
        json_usize_field(w, "executor_calls", exec_calls)?;
        json_str_field(w, "kind", kind)?;
        json_str_field(w, "action", action)?;
        json_str_field(w, "redirect_route", redirect_route)?;
        w.property("validation")?;
        write_validation_result_summary_json(w, validation)?;
        w.end_object()
    })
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

fn emit_mutation_rejected_telemetry(
    env: &Arc<MandrillRuntimeEnv>,
    kind: &str,
    action: &str,
    issues: usize,
    code: i64,
) {
    let issue_count = i64::try_from(issues).unwrap_or(i64::MAX);
    env.otel_emit_borrowed(
        LogLevel::Warn,
        "effect_cms::mutations",
        "cms.mutation.rejected",
        &[
            ("resource", SinkFieldValue::Str(kind)),
            ("action", SinkFieldValue::Str(action)),
            ("issues", SinkFieldValue::I64(issue_count)),
            ("status", SinkFieldValue::I64(code)),
        ],
    );
}

fn emit_mutation_failed_telemetry(env: &Arc<MandrillRuntimeEnv>, kind: &str, action: &str) {
    env.otel_emit_borrowed(
        LogLevel::Error,
        "effect_cms::mutations",
        "cms.mutation.failed",
        &[
            ("resource", SinkFieldValue::Str(kind)),
            ("action", SinkFieldValue::Str(action)),
            ("status", SinkFieldValue::I64(500_i64)),
        ],
    );
}

fn build_command_default_redirect(kind: &str, obj: &JsonValue) -> String {
    j_str(obj, "redirect_route").map_or_else(
        || {
            let mut s = String::with_capacity(11 + kind.len());
            let _ = memory_write! { into: s, format: format_args!("/admin/cms/{kind}"), };
            s
        },
        ToOwned::to_owned,
    )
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
    let obj =
        j_as_obj(&parsed).ok_or((MandrillStatus::InvalidArg, "payload must be JSON object"))?;
    let record_id = j_str_or_ref(obj, "record_id", j_str_or_ref(obj, "id", ""));
    let redirect = build_command_default_redirect(kind, obj);
    let values_obj = obj.get("values").and_then(j_as_obj).or(Some(obj));
    let cancelled = j_bool(obj, "cancelled").unwrap_or(false);
    let req = build_form_post_request(kind, record_id, values_obj, cancelled)?;

    let rk = ResourceKind::new(kind);
    let ra = ResourceAction::new(action);
    let val_bindings = Bindings::default();
    val_bindings.set(
        rk.clone(),
        ra.clone(),
        Some(build_multi_issue_validator(rec)),
    );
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
            serialize_command_outcome(
                "applied",
                200,
                calls,
                kind,
                action,
                route,
                applied.validation(),
            )
        }
        Exit::Fail(MutationFailure::Rejected(rej)) => {
            let (label, code) = if req.cancellation().is_requested() {
                ("cancelled", 499)
            } else {
                ("rejected", 422)
            };
            emit_mutation_rejected_telemetry(
                &rt.env,
                kind,
                action,
                rej.validation().issues.len(),
                code,
            );
            serialize_command_outcome(label, code, calls, kind, action, "", rej.validation())
        }
        Exit::Fail(MutationFailure::Failed(failed)) => {
            emit_mutation_failed_telemetry(&rt.env, kind, action);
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
        Exit::Die(_) | Exit::FinalizationFailed(_) => Err((
            MandrillStatus::InternalDefect,
            "execute_resource_mutation defect",
        )),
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
    let mut default_row = StackFmt::<32>::new();
    let _ = memory_write! { into: default_row, format: format_args!("row-{idx}"), };
    let Some(rm) = j_as_obj(item) else {
        let mut msg = StackFmt::<48>::new();
        let _ = memory_write! { into: msg, format: format_args!("row {idx}: must be object"), };
        parse_issues.push(RelationRowIssue {
            row: default_row.as_str().to_owned(),
            field: ResourceFieldKey::default(),
            code: "invalid_row".to_owned(),
            message: msg.as_str().to_owned(),
        });
        return None;
    };
    let key = j_str_or(rm, "key", default_row.as_str());
    let row_op = j_str_or(rm, "operation", "");
    let tok = j_str_or_ref(rm, "selection", "");
    let selection = if tok.trim().is_empty() {
        RelationSelection::default()
    } else {
        match parse_relation_selection(desc, tok) {
            Ok(sel) => sel,
            Err(e) => {
                let mut msg = StackFmt::<160>::new();
                let _ = memory_write! { into: msg, format: format_args!("row {idx}: {e}"), };
                parse_issues.push(RelationRowIssue {
                    row: key.clone(),
                    field: ResourceFieldKey::new("selection"),
                    code: "invalid_target".to_owned(),
                    message: msg.as_str().to_owned(),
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
    let mut seen: [&'static str; 8] = [""; 8];
    let mut seen_len = 0usize;
    let mut ops = Vec::with_capacity(8);
    for raw in &out.operations {
        if let Some(norm) = normalize_relation_op(raw) {
            let prefix = seen.get(..seen_len).unwrap_or(&[]);
            if !prefix.contains(&norm) {
                if let Some(slot) = seen.get_mut(seen_len) {
                    *slot = norm;
                    seen_len += 1;
                }
                ops.push(norm.to_owned());
            }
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
    let obj =
        j_as_obj(&parsed).ok_or((MandrillStatus::InvalidArg, "payload must be JSON object"))?;
    let rows_arr = obj
        .get("rows")
        .and_then(j_as_arr)
        .ok_or((MandrillStatus::InvalidArg, "missing rows array"))?;

    let default_op = rel_def.operations.first().map_or("replace", String::as_str);
    let raw_op = j_str_or_ref(obj, "operation", default_op);
    let operation = normalize_relation_op(raw_op).map_or_else(|| raw_op.to_owned(), str::to_owned);
    let save_mode = normalize_save_mode(j_str_or_ref(obj, "save_mode", &rel_def.editor.save_mode));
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

fn check_relation_rows_draft(
    draft: &RelationRowsDraft,
) -> effect_cms::validation::RelationRowsObservation<CmsBridgeError> {
    let mut issues = Vec::new();
    let rows = draft.rows();
    for (idx, row) in rows.iter().enumerate() {
        if row.selection.is_valid() {
            let ident = row.selection.identity();
            let is_dup = rows.get(..idx).is_some_and(|prev| {
                prev.iter()
                    .any(|p| p.selection.is_valid() && p.selection.identity() == ident)
            });
            if is_dup {
                let mut msg = StackFmt::<128>::new();
                let _ = memory_write! {
                    into: msg,
                    format: format_args!("row {}: duplicate relation selection", row.key),
                };
                issues.push(RelationRowIssue {
                    row: row.key.clone(),
                    field: ResourceFieldKey::new("selection"),
                    code: "duplicate".to_owned(),
                    message: msg.as_str().to_owned(),
                });
            }
        }
    }
    if let Some(def) = draft.descriptor().definition() {
        let count = i64::try_from(rows.len()).unwrap_or(i64::MAX);
        if let Some(min) = def.editor.minimum
            && count < min
        {
            let mut msg = StackFmt::<64>::new();
            let _ = memory_write! {
                into: msg,
                format: format_args!("minimum {min} rows required"),
            };
            issues.push(RelationRowIssue {
                row: String::new(),
                field: ResourceFieldKey::default(),
                code: "min_rows".to_owned(),
                message: msg.as_str().to_owned(),
            });
        }
        if let Some(max) = def.editor.maximum
            && count > max
        {
            let mut msg = StackFmt::<64>::new();
            let _ = memory_write! {
                into: msg,
                format: format_args!("maximum {max} rows allowed"),
            };
            issues.push(RelationRowIssue {
                row: String::new(),
                field: ResourceFieldKey::default(),
                code: "max_rows".to_owned(),
                message: msg.as_str().to_owned(),
            });
        }
    }
    if issues.is_empty() {
        observe_relation_rows_validated(draft.clone()).unwrap_or_default()
    } else {
        observe_relation_rows_rejected(draft.clone(), issues, None)
    }
}

fn build_relation_validation_service(
    definitions: Vec<effect_cms::definitions::ResourceDefinition>,
    source: ResourceKind,
    relation_name: &str,
) -> BridgeResult<RelationValidationService<CmsBridgeError, MandrillRuntimeEnv>> {
    let check = Arc::new(|draft: RelationRowsDraft| {
        effect_sync! {
            body: move || check_relation_rows_draft(&draft),
        }
    });
    let app_validator = Arc::new(|_draft: RelationRowsDraft| {
        effect_sync! { body: RelationRowsApplicationResult::default, }
    });
    let binding = new_relation_validation_binding(source, relation_name, check, app_validator)
        .map_err(|_| {
            (
                MandrillStatus::InvalidConfig,
                "relation validation binding failed",
            )
        })?;
    let registry = Arc::new(DefinitionRegistry::new(normalize_definitions_for_relations(
        definitions,
    )));
    new_relation_validation_service(registry, binding).map_err(|_| {
        (
            MandrillStatus::InvalidConfig,
            "RelationValidationService build failed",
        )
    })
}

fn write_relation_issue_json(
    w: &mut JsonWriter,
    iss: &RelationRowIssue,
) -> Result<(), SchemaIssue> {
    w.begin_object()?;
    json_str_field(w, "row", &iss.row)?;
    json_str_field(w, "field", iss.field.as_str())?;
    json_str_field(w, "code", &iss.code)?;
    json_str_field(w, "message", &iss.message)?;
    w.end_object()
}

fn run_relation_validation(
    rt: &MandrillRuntimeInner,
    kind: &str,
    relation_name: &str,
    payload_json: &str,
) -> BridgeResult<(
    Option<RelationValidationOutcome<CmsBridgeError>>,
    Vec<RelationRowIssue>,
    usize,
)> {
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
    let exit = rt.env.block_on_framed(&eff).map_err(|e| {
        (
            map_memory_status(e),
            "RelationValidationService execution refused",
        )
    })?;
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
    if !parse_issues.is_empty() {
        return build_json_string(|w| {
            w.begin_object()?;
            json_usize_field(w, "count", count)?;
            json_bool_field(w, "valid", false)?;
            json_str_field(w, "status", "rejected")?;
            w.property("issues")?;
            w.begin_array()?;
            for iss in &parse_issues {
                write_relation_issue_json(w, iss)?;
            }
            w.end_array()?;
            w.end_object()
        });
    }
    build_json_string(|w| {
        w.begin_object()?;
        json_usize_field(w, "count", count)?;
        match outcome.as_ref() {
            Some(RelationValidationOutcome::Accepted(_)) => {
                json_bool_field(w, "valid", true)?;
                json_str_field(w, "status", "accepted")?;
                w.property("issues")?;
                w.begin_array()?;
                w.end_array()?;
            }
            Some(RelationValidationOutcome::Rejected(rej)) => {
                let is_cancel = matches!(rej.cause(), Some(RelationValidationCause::Cancelled));
                json_bool_field(w, "valid", false)?;
                json_str_field(w, "status", if is_cancel { "cancelled" } else { "rejected" })?;
                w.property("issues")?;
                w.begin_array()?;
                for iss in &rej.issues() {
                    write_relation_issue_json(w, iss)?;
                }
                w.end_array()?;
                if let Some(c) = rej.cause() {
                    let mut cbuf = StackFmt::<160>::new();
                    let _ = memory_write! { into: cbuf, format: format_args!("{c}"), };
                    json_str_field(w, "cause", cbuf.as_str())?;
                }
            }
            None => {
                json_bool_field(w, "valid", false)?;
                json_str_field(w, "status", "rejected")?;
                w.property("issues")?;
                w.begin_array()?;
                w.end_array()?;
            }
        }
        w.end_object()
    })
}

fn serialize_relation_mutation_outcome(
    outcome: &str,
    before_calls: usize,
    executor_calls: usize,
    revision: &str,
    row_count: usize,
    issues: &[RelationRowIssue],
    cause: Option<&str>,
) -> BridgeResult<String> {
    build_json_string(|w| {
        w.begin_object()?;
        json_str_field(w, "outcome", outcome)?;
        json_usize_field(w, "before_calls", before_calls)?;
        json_usize_field(w, "executor_calls", executor_calls)?;
        json_str_field(w, "revision", revision)?;
        json_usize_field(w, "row_count", row_count)?;
        w.property("issues")?;
        w.begin_array()?;
        for iss in issues {
            write_relation_issue_json(w, iss)?;
        }
        w.end_array()?;
        if let Some(c) = cause {
            json_str_field(w, "cause", c)?;
        }
        w.end_object()
    })
}

fn encode_relation_mutation_exit(
    exit: Exit<Option<RelationMutationOutcome<CmsBridgeError>>, CmsBridgeError>,
    bc_val: usize,
    ec_val: usize,
    row_count: usize,
) -> BridgeResult<String> {
    match exit {
        Exit::Success(Some(RelationMutationOutcome::Applied(app))) => {
            serialize_relation_mutation_outcome(
                "applied",
                bc_val,
                ec_val,
                &app.revision(),
                row_count,
                &[],
                None,
            )
        }
        Exit::Success(Some(RelationMutationOutcome::Rejected(rej))) => {
            let cause = rej.cause().map(ToString::to_string);
            serialize_relation_mutation_outcome(
                "rejected",
                bc_val,
                ec_val,
                "",
                row_count,
                &rej.issues(),
                cause.as_deref(),
            )
        }
        Exit::Success(Some(RelationMutationOutcome::Failed(f))) => {
            let cause = f.cause().to_string();
            serialize_relation_mutation_outcome(
                "failed",
                bc_val,
                ec_val,
                "",
                row_count,
                &[],
                Some(&cause),
            )
        }
        Exit::Success(Some(RelationMutationOutcome::Unresolved(u))) => {
            let cause = u.cause().to_string();
            serialize_relation_mutation_outcome(
                "unresolved",
                bc_val,
                ec_val,
                "",
                row_count,
                &[],
                Some(&cause),
            )
        }
        Exit::Success(None) => serialize_relation_mutation_outcome(
            "rejected",
            bc_val,
            ec_val,
            "",
            row_count,
            &[],
            Some("zero mutation outcome"),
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
    .map_err(|_| {
        (
            MandrillStatus::InvalidConfig,
            "RelationMutationBinding failed",
        )
    })?;
    let service: RelationMutationService<CmsBridgeError, MandrillRuntimeEnv> =
        new_relation_mutation_service(binding).map_err(|_| {
            (
                MandrillStatus::InvalidConfig,
                "RelationMutationService failed",
            )
        })?;
    let draft = validated.draft();
    let eff = service.execute(RelationMutationInput {
        source: ResourceKind::new(kind),
        relation: relation_name.trim().to_owned(),
        source_id: draft.source_id(),
        revision: draft.revision(),
        rows: validated,
    });
    let exit = rt.env.block_on_framed(&eff).map_err(|e| {
        (
            map_memory_status(e),
            "RelationMutationService execution refused",
        )
    })?;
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
            Some("relation selection parse failed"),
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
            let cause = rej.cause().map(ToString::to_string);
            return serialize_relation_mutation_outcome(
                label,
                0,
                0,
                "",
                row_count,
                &rej.issues(),
                cause.as_deref(),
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
                Some("relation validation produced zero outcome"),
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
    let sub = j_str_or_ref(obj, "submitted_csrf", j_str_or_ref(obj, "csrf_token", ""));
    let exp = j_str_or_ref(obj, "expected_csrf", "");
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
    page_vm: &effect_cms::forms::ResourceFormPageVM,
    action: &ResourceAction,
    issues: &[ValidationIssue],
    csrf_failed: bool,
    html_opt: Option<&str>,
) -> BridgeResult<String> {
    let valid = page_vm.status.code.as_str() == CODE_VALID && issues.is_empty();
    let http_status = if valid {
        200
    } else if csrf_failed {
        403
    } else {
        422
    };
    build_json_string(|w| {
        w.begin_object()?;
        json_bool_field(w, "valid", valid)?;
        json_i64_field(w, "http_status", http_status)?;
        json_str_field(w, "mode", page_vm.mode.as_str())?;
        json_str_field(w, "action", action.as_str())?;
        json_str_field(w, "title", &page_vm.title)?;
        json_str_field(w, "code", page_vm.status.code.as_str())?;
        json_bool_field(w, "submit_disabled", page_vm.status.submit_disabled)?;
        json_bool_field(w, "requires_rehydrate", page_vm.status.requires_rehydrate)?;
        json_usize_field(w, "issue_count", issues.len())?;
        w.property("issues")?;
        w.begin_array()?;
        for iss in issues {
            write_validation_issue_json(w, iss)?;
        }
        w.end_array()?;
        if let Some(html_str) = html_opt {
            json_str_field(w, "html", html_str)?;
        }
        w.end_object()
    })
}

fn build_form_validation_result(
    rec: &RegisteredResource,
    obj: &JsonValue,
    values_obj: Option<&JsonValue>,
    action: &ResourceAction,
) -> (Vec<ValidationIssue>, bool, ValidationResult) {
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
    issues.extend(collect_resource_field_issues(rec, &raw_values));
    let val_result = if issues.is_empty() {
        success_validation_result(action.clone())
    } else {
        invalid_validation_result_with_issues(
            action.clone(),
            ValidationCode::new(if csrf_failed {
                "invalid_csrf"
            } else {
                "invalid"
            }),
            if csrf_failed {
                "CSRF validation failed"
            } else {
                "Form validation failed"
            },
            &issues,
        )
    };
    (issues, csrf_failed, val_result)
}

fn emit_form_validation_telemetry(
    env: &Arc<MandrillRuntimeEnv>,
    kind: &str,
    action: &str,
    issues: &[ValidationIssue],
    csrf_failed: bool,
) {
    if csrf_failed {
        env.otel_emit_borrowed(
            LogLevel::Warn,
            "effect_cms::forms",
            "cms.form.csrf_rejected",
            &[
                ("resource", SinkFieldValue::Str(kind)),
                ("action", SinkFieldValue::Str(action)),
            ],
        );
    } else if !issues.is_empty() {
        let issue_count = i64::try_from(issues.len()).unwrap_or(i64::MAX);
        let mut fields_buf = StackFmt::<256>::new();
        for (idx, field) in issues
            .iter()
            .map(|i| i.path.as_str())
            .filter(|f| !f.is_empty())
            .take(8)
            .enumerate()
        {
            if idx > 0 {
                let _ = memory_write! { into: fields_buf, format: format_args!(","), };
            }
            let _ = memory_write! { into: fields_buf, format: format_args!("{field}"), };
        }
        env.otel_emit_borrowed(
            LogLevel::Info,
            "effect_cms::validation",
            "cms.validation.failed",
            &[
                ("resource", SinkFieldValue::Str(kind)),
                ("action", SinkFieldValue::Str(action)),
                ("issues", SinkFieldValue::I64(issue_count)),
                ("fields", SinkFieldValue::Str(fields_buf.as_str())),
                ("status", SinkFieldValue::I64(422_i64)),
            ],
        );
        OtelTelemetryFrames::record_counter(
            env,
            "cms_validation_failures_total",
            1,
            &[("resource", kind), ("action", action)],
        );
    }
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
    let obj =
        j_as_obj(&parsed).ok_or((MandrillStatus::InvalidArg, "payload must be JSON object"))?;
    let mode_str = j_str_or_ref(obj, "mode", RESOURCE_VIEW_MODE_NEW);
    let record_id = j_str_or_ref(obj, "record_id", j_str_or_ref(obj, "id", ""));
    let values_obj = obj.get("values").and_then(j_as_obj);

    let decision = decide_mode(&ResourceViewMode::new(mode_str));
    let (issues, csrf_failed, val_result) =
        build_form_validation_result(&rec, obj, values_obj, &decision.action);
    emit_form_validation_telemetry(&rt.env, kind, decision.action.as_str(), &issues, csrf_failed);

    let cfg = rt.cms.platform_config();
    let services = build_definition_services(
        rt.cms.all_definitions(),
        &cfg,
        Bindings::default(),
        ResourceCommandBindings::default(),
    );
    let req = build_form_post_request(kind, record_id, values_obj, false)?;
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
        Some(render::render_form_page_with_state(
            &rt.cms,
            kind,
            payload_json,
        )?)
    } else {
        None
    };
    serialize_form_evaluation(
        &page_vm,
        &decision.action,
        &issues,
        csrf_failed,
        html_opt.as_deref(),
    )
}
