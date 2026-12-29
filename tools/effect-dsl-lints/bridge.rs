//! Compiler-enforced `Level::Forbid` boundary lints for FFI bridge and runtime crates
//! (`mandrill_runtime`, `mandrill_comptime_v1`, and `mpkgs/*/rust`).
//!
//! Runs inside `effect-dsl-lint` before `rustc` / `clippy-driver` on every workspace build.
//! Because every lint here is `Level::Forbid`, no `#[allow(...)]` or `--cap-lints` flag can weaken it.

use rustc_hir::def::{DefKind, Res};
use rustc_hir::def_id::{DefId, LOCAL_CRATE, LocalDefId};
use rustc_hir::{
    AssocItemConstraintKind, Expr, ExprKind, FnRetTy, GenericArg, GenericArgsParentheses,
    ImplItem, ImplItemKind, Item, ItemKind, Pat, PatKind, PrimTy, QPath, Stmt, StmtKind, Term,
    TraitItem, Ty, TyKind,
};
use rustc_lint::{LateContext, LateLintPass, LintContext};
use rustc_lint_defs::{declare_lint, declare_lint_pass};
use rustc_middle::ty::print::{with_no_trimmed_paths, with_no_visible_paths};
use rustc_middle::ty::{self, TyCtxt};
use rustc_span::Span;

declare_lint! {
    pub BRIDGE_BYPASS_CRATE,
    Forbid,
    "FFI bridge/runtime crates must not link direct upstream crates already owned by crates/effect*"
}

declare_lint! {
    pub BRIDGE_REINVENTION_IMPL,
    Forbid,
    "FFI bridge/runtime crates must not implement upstream runtime/telemetry/drop traits directly"
}

declare_lint! {
    pub BRIDGE_BYPASS_API,
    Forbid,
    "FFI bridge/runtime crates must use crates/effect* primitives instead of non-Effect concurrency, raw sockets, raw tracing/OTel, silent clamps, or unaudited block_on"
}

declare_lint! {
    pub BRIDGE_UNFRAMED_EFFECT_RUN,
    Forbid,
    "FFI bridge/runtime crates must execute Effect programs with framed regional runners (run_with_frames / run_cancellable_with_frames), never unframed run / run_cancellable",
    report_in_external_macro
}

declare_lint! {
    pub BRIDGE_SIDECAR_OBSERVABILITY_HOOK,
    Forbid,
    "FFI bridge/runtime crates must not define or call sidecar observability hooks, direct imperative emitters, raw FFI tracing/log/span calls, direct StandardConsole::write outside c_api_memory, or empty no-op ProviderDiagnosticSinkLease::deliver impls",
    report_in_external_macro
}

declare_lint_pass!(BridgeBoundary => [
    BRIDGE_BYPASS_CRATE,
    BRIDGE_REINVENTION_IMPL,
    BRIDGE_BYPASS_API,
    BRIDGE_UNFRAMED_EFFECT_RUN,
    BRIDGE_SIDECAR_OBSERVABILITY_HOOK,
]);

/// Exact guidance emitted by `BRIDGE_SIDECAR_OBSERVABILITY_HOOK`.
const SIDECAR_OBSERVABILITY_HELP: &str = "use Effect-native observability through `R` (`Otel::span_in`, `Otel::child_span_in`, `Otel::event_in`, `Otel::log_with_in`, `Otel::record_metric_in`, `Effect::annotate`, and `Effect::log`) instead of sidecar hooks, direct imperative emitters, raw FFI tracing, direct `StandardConsole::write`, or empty no-op diagnostic sink leases";

/// Exact banned sidecar observability identifier names across bridge crates.
const BANNED_SIDECAR_OBSERVABILITY_NAMES: &[&str] = &[
    "SubsystemLogEmitter",
    "subsystem_log",
    "emit_subsystem_log",
    "RingTraceEmitter",
    "trace_emitter",
    "TargetLogHook",
    "LogHook",
    "build_subsystem_log_emitter",
    "active_trace",
    "current_trace_ids",
    "set_active_trace_ids",
    "refresh_active_trace_ids",
    "emit_auth_failure",
    "emit_internal_debug_with_trace",
    "emit_ring_trace_str",
    "emit_ring_debug",
];

fn is_banned_sidecar_observability_name(name: &str) -> bool {
    BANNED_SIDECAR_OBSERVABILITY_NAMES.contains(&name) || name.starts_with("emit_target_")
}

fn emit_sidecar_observability_lint(cx: &LateContext<'_>, span: Span, message: String) {
    cx.emit_span_lint(
        BRIDGE_SIDECAR_OBSERVABILITY_HOOK,
        span,
        rustc_errors::DiagDecorator(|diag| {
            diag.primary_message(message);
            diag.help(SIDECAR_OBSERVABILITY_HELP);
        }),
    );
}

fn in_local_module(tcx: TyCtxt<'_>, local_owner: LocalDefId, module: &str) -> bool {
    let mod_id = tcx.parent_module_from_def_id(local_owner).to_def_id();
    let mod_path = def_path(tcx, mod_id);
    mod_path == module || mod_path.starts_with(&format!("{module}::"))
}

fn callee_owner_adt(tcx: TyCtxt<'_>, callee_id: DefId) -> Option<DefId> {
    let parent = tcx.opt_parent(callee_id)?;
    if matches!(tcx.def_kind(parent), DefKind::Impl { .. })
        && let ty::Adt(adt, _) = tcx
            .type_of(parent)
            .instantiate_identity()
            .skip_norm_wip()
            .kind()
    {
        return Some(adt.did());
    }
    None
}

fn is_raw_tracing_span_or_event_path(full: &str) -> bool {
    matches!(
        full,
        "tracing::span::Span::new"
            | "tracing::span::Span::new_root"
            | "tracing::span::Span::child_of"
            | "tracing::span::Span::new_disabled"
            | "tracing::event::Event::dispatch"
            | "tracing::event::Event::child_of"
            | "tracing_core::event::Event::dispatch"
            | "tracing_core::event::Event::child_of"
    )
}

fn is_forbidden_log_level_path(full: &str) -> bool {
    full == "effect::telemetry::LogLevel"
        || full == "LogLevel"
        || full.ends_with("::LogLevel")
        || full == "tracing_core::metadata::Level"
        || full.ends_with("::tracing_core::metadata::Level")
        || full == "tracing::Level"
        || full.ends_with("::tracing::Level")
        || full == "tracing::metadata::Level"
        || full.ends_with("::tracing::metadata::Level")
}

fn ty_mentions_forbidden_log_level<'tcx>(tcx: TyCtxt<'tcx>, ty: ty::Ty<'tcx>) -> bool {
    for arg in ty.walk() {
        if let ty::GenericArgKind::Type(inner) = arg.kind()
            && let ty::Adt(adt, _) = inner.kind()
            && is_forbidden_log_level_path(&full_def_path(tcx, adt.did()))
        {
            return true;
        }
    }
    false
}

fn hir_ty_is_str_ref(ty: &Ty<'_>) -> bool {
    if let TyKind::Ref(_, mut_ty) = ty.kind
        && let TyKind::Path(QPath::Resolved(_, path)) = mut_ty.ty.kind
    {
        return matches!(path.res, Res::PrimTy(PrimTy::Str));
    }
    false
}

fn hir_ty_is_u64(ty: &Ty<'_>) -> bool {
    if let TyKind::Path(QPath::Resolved(_, path)) = ty.kind {
        return matches!(path.res, Res::PrimTy(PrimTy::Uint(ty::UintTy::U64)));
    }
    false
}

fn matches_ring_trace_tuple(tys: &[Ty<'_>]) -> bool {
    tys.windows(4).any(|w| {
        hir_ty_is_str_ref(&w[0])
            && hir_ty_is_u64(&w[1])
            && hir_ty_is_u64(&w[2])
            && hir_ty_is_u64(&w[3])
    })
}

fn hir_ty_mentions_forbidden_observability_arg(
    tcx: TyCtxt<'_>,
    ty: &Ty<'_>,
) -> Option<&'static str> {
    match ty.kind {
        TyKind::Path(QPath::Resolved(qself, path)) => {
            if let Some(qself_ty) = qself
                && let Some(reason) = hir_ty_mentions_forbidden_observability_arg(tcx, qself_ty)
            {
                return Some(reason);
            }
            match path.res {
                Res::Def(DefKind::Struct | DefKind::Enum | DefKind::Union, def_id) => {
                    if is_forbidden_log_level_path(&full_def_path(tcx, def_id)) {
                        return Some("LogLevel / tracing::Level");
                    }
                }
                Res::Def(DefKind::TyAlias, def_id) => {
                    if is_forbidden_log_level_path(&full_def_path(tcx, def_id)) {
                        return Some("LogLevel / tracing::Level");
                    }
                    let resolved = tcx.type_of(def_id).instantiate_identity().skip_norm_wip();
                    if ty_mentions_forbidden_log_level(tcx, resolved) {
                        return Some("LogLevel / tracing::Level");
                    }
                }
                _ => {}
            }
            for seg in path.segments {
                if let Some(args) = seg.args {
                    for arg in args.args {
                        if let GenericArg::Type(arg_ty) = arg
                            && let Some(reason) = hir_ty_mentions_forbidden_observability_arg(
                                tcx,
                                arg_ty.as_unambig_ty(),
                            )
                        {
                            return Some(reason);
                        }
                    }
                }
            }
            None
        }
        TyKind::Path(QPath::TypeRelative(qself, seg)) => {
            if let Some(reason) = hir_ty_mentions_forbidden_observability_arg(tcx, qself) {
                return Some(reason);
            }
            if let Some(args) = seg.args {
                for arg in args.args {
                    if let GenericArg::Type(arg_ty) = arg
                        && let Some(reason) = hir_ty_mentions_forbidden_observability_arg(
                            tcx,
                            arg_ty.as_unambig_ty(),
                        )
                    {
                        return Some(reason);
                    }
                }
            }
            None
        }
        TyKind::Ref(_, mut_ty) | TyKind::Ptr(mut_ty) => {
            hir_ty_mentions_forbidden_observability_arg(tcx, mut_ty.ty)
        }
        TyKind::Slice(inner) | TyKind::Array(inner, _) => {
            hir_ty_mentions_forbidden_observability_arg(tcx, inner)
        }
        TyKind::Tup(elems) => {
            if matches_ring_trace_tuple(elems) {
                return Some("(&str, u64, u64, u64)");
            }
            for elem in elems {
                if let Some(reason) = hir_ty_mentions_forbidden_observability_arg(tcx, elem) {
                    return Some(reason);
                }
            }
            None
        }
        _ => None,
    }
}

fn check_fn_sig_for_sidecar_observability(
    tcx: TyCtxt<'_>,
    inputs: &[Ty<'_>],
    output: Option<&Ty<'_>>,
) -> Option<&'static str> {
    if matches_ring_trace_tuple(inputs) {
        return Some("(&str, u64, u64, u64)");
    }
    for input in inputs {
        if let Some(reason) = hir_ty_mentions_forbidden_observability_arg(tcx, input) {
            return Some(reason);
        }
    }
    if let Some(out_ty) = output
        && let Some(reason) = hir_ty_mentions_forbidden_observability_arg(tcx, out_ty)
    {
        return Some(reason);
    }
    None
}

fn is_fn_trait(tcx: TyCtxt<'_>, trait_def_id: DefId) -> bool {
    let full = full_def_path(tcx, trait_def_id);
    matches!(
        full.as_str(),
        "core::ops::function::Fn" | "core::ops::function::FnMut" | "core::ops::function::FnOnce"
    )
}

fn classify_forbidden_observability_fn_ty(
    tcx: TyCtxt<'_>,
    hir_ty: &Ty<'_, rustc_hir::AmbigArg>,
) -> Option<&'static str> {
    match hir_ty.kind {
        TyKind::TraitObject(bounds, ..) => {
            for bound in bounds {
                let Some(trait_def_id) = bound.trait_ref.trait_def_id() else {
                    continue;
                };
                if !is_fn_trait(tcx, trait_def_id) {
                    continue;
                }
                let Some(seg) = bound.trait_ref.path.segments.last() else {
                    continue;
                };
                let Some(args) = seg.args else {
                    continue;
                };
                if args.parenthesized == GenericArgsParentheses::ParenSugar {
                    let inputs = args
                        .args
                        .first()
                        .and_then(|arg| match arg {
                            GenericArg::Type(arg_ty) => {
                                let inner = arg_ty.as_unambig_ty();
                                match inner.kind {
                                    TyKind::Tup(elems) => Some(elems),
                                    _ => Some(core::slice::from_ref(inner)),
                                }
                            }
                            _ => None,
                        })
                        .unwrap_or(&[]);
                    let output = args.constraints.iter().find_map(|c| {
                        if let AssocItemConstraintKind::Equality {
                            term: Term::Ty(out_ty),
                        } = c.kind
                        {
                            Some(out_ty)
                        } else {
                            None
                        }
                    });
                    if let Some(reason) =
                        check_fn_sig_for_sidecar_observability(tcx, inputs, output)
                    {
                        return Some(reason);
                    }
                } else {
                    for arg in args.args {
                        if let GenericArg::Type(arg_ty) = arg
                            && let Some(reason) = hir_ty_mentions_forbidden_observability_arg(
                                tcx,
                                arg_ty.as_unambig_ty(),
                            )
                        {
                            return Some(reason);
                        }
                    }
                }
            }
            None
        }
        TyKind::FnPtr(fn_ptr) => {
            let output = match fn_ptr.decl.output {
                FnRetTy::Return(out_ty) => Some(out_ty),
                FnRetTy::DefaultReturn(_) => None,
            };
            check_fn_sig_for_sidecar_observability(tcx, fn_ptr.decl.inputs, output)
        }
        _ => None,
    }
}

/// Exact banned manual spin-poll waker type names inside `mandrill_runtime`.
const BANNED_MANDRILL_RUNTIME_WAKER_NAMES: &[&str] = &["SyncWake", "TelemetrySyncWake"];

/// Returns `true` when `expr` resolves to `<Waker as From<_>>::from` (including `Waker::from`).
fn is_waker_from_call<'tcx>(
    cx: &LateContext<'tcx>,
    expr: &'tcx Expr<'tcx>,
    callee_id: DefId,
) -> bool {
    if cx.tcx.item_name(callee_id).as_str() != "from" {
        return false;
    }
    let Some(parent) = cx.tcx.opt_parent(callee_id) else {
        return false;
    };
    let is_from_trait = matches!(cx.tcx.def_kind(parent), DefKind::Trait)
        && matches!(
            full_def_path(cx.tcx, parent).as_str(),
            "core::convert::From" | "std::convert::From"
        );
    if !is_from_trait {
        return false;
    }
    match cx.typeck_results().expr_ty(expr).kind() {
        ty::FnDef(_, args) => args.skip_binder().types().next().is_some_and(|ty| {
            if let ty::Adt(adt, _) = ty.kind() {
                let p = full_def_path(cx.tcx, adt.did());
                p == "core::task::wake::Waker"
                    || p == "std::task::Waker"
                    || p.ends_with("::task::wake::Waker")
                    || p.ends_with("::task::Waker")
            } else {
                false
            }
        }),
        _ => false,
    }
}

fn is_standard_console_write<'tcx>(
    cx: &LateContext<'tcx>,
    expr: &'tcx Expr<'tcx>,
    callee_id: DefId,
) -> bool {
    let item_name = cx.tcx.item_name(callee_id);
    let item_str = item_name.as_str();
    if item_str == "write_fmt" {
        return callee_owner_adt(cx.tcx, callee_id).is_some_and(|adt_id| {
            let p = full_def_path(cx.tcx, adt_id);
            p == "effect::console::StandardConsole" || p.ends_with("::StandardConsole")
        });
    }
    if item_str != "write" {
        return false;
    }
    let Some(parent) = cx.tcx.opt_parent(callee_id) else {
        return false;
    };
    let is_console_trait = matches!(cx.tcx.def_kind(parent), DefKind::Trait) && {
        let trait_path = full_def_path(cx.tcx, parent);
        trait_path == "effect::console::Console" || trait_path.ends_with("::Console")
    };
    if !is_console_trait {
        return false;
    }
    let self_ty = match expr.kind {
        ExprKind::MethodCall(_, receiver, _, _) => {
            Some(cx.typeck_results().expr_ty_adjusted(receiver).peel_refs())
        }
        ExprKind::Path(_) => match cx.typeck_results().expr_ty(expr).kind() {
            ty::FnDef(_, args) => args.skip_binder().types().next(),
            _ => None,
        },
        _ => None,
    };
    self_ty.is_some_and(|ty| {
        if let ty::Adt(adt, _) = ty.kind() {
            let p = full_def_path(cx.tcx, adt.did());
            p == "effect::console::StandardConsole" || p.ends_with("::StandardConsole")
        } else {
            false
        }
    })
}

fn is_noop_expr(tcx: TyCtxt<'_>, expr: &Expr<'_>) -> bool {
    match expr.kind {
        ExprKind::Tup(&[]) | ExprKind::Lit(_) | ExprKind::Path(_) => true,
        ExprKind::DropTemps(inner) => is_noop_expr(tcx, inner),
        ExprKind::Ret(opt_inner) => opt_inner.is_none_or(|inner| is_noop_expr(tcx, inner)),
        ExprKind::Block(block, _) => {
            block.stmts.iter().all(|stmt| is_noop_stmt(tcx, stmt))
                && block.expr.is_none_or(|tail| is_noop_expr(tcx, tail))
        }
        ExprKind::Call(callee, args) => {
            if let ExprKind::Path(QPath::Resolved(None, path)) = callee.kind
                && let Res::Def(_, def_id) = path.res
                && matches!(
                    full_def_path(tcx, def_id).as_str(),
                    "core::mem::drop" | "std::mem::drop"
                )
            {
                return args.iter().all(|arg| is_noop_expr(tcx, arg));
            }
            false
        }
        _ => false,
    }
}

fn is_noop_stmt(tcx: TyCtxt<'_>, stmt: &Stmt<'_>) -> bool {
    match stmt.kind {
        StmtKind::Item(_) => true,
        StmtKind::Expr(expr) | StmtKind::Semi(expr) => is_noop_expr(tcx, expr),
        StmtKind::Let(local) => {
            matches!(local.pat.kind, PatKind::Wild)
                && local.els.is_none()
                && local.init.is_none_or(|init| is_noop_expr(tcx, init))
        }
    }
}

/// All bridge and runtime crates governed by `BridgeBoundary`.
pub fn is_bridge_crate(crate_name: &str) -> bool {
    matches!(
        crate_name,
        "mandrill_runtime"
            | "mandrill_comptime_v1"
            | "asgi_server"
            | "effect_tracing_bridge"
            | "effect_otel_bridge"
            | "effect_sql_bridge"
            | "effect_server_identity_bridge"
            | "effect_server_web_bridge"
    )
}

/// Strict compiler-enforced direct-dependency allowlist for `mandrill_runtime`.
/// ZERO upstream crates (`tokio`, `rayon`, `tracing`, `zstd`, `time`, `hyper`, `axum`, etc.)
/// and ZERO `native_build/*` crates (`native_async_runtime`, `effect_native_runtime`) are permitted.
const MANDRILL_RUNTIME_ALLOWED_DIRECT_DEPS: &[&str] = &[
    "std",
    "core",
    "alloc",
    "proc_macro",
    "effect",
    "effect_cms",
    "effect_html",
    "effect_otel",
    "effect_rayon",
    "effect_server",
    "effect_server_identity",
    "effect_server_web",
    "effect_sql",
    "effect_tokio",
    "effect_tracing",
    "native_interop",
];

/// Upstream crates owned by `crates/effect*` that other bridge crates must not bypass directly.
const FORBIDDEN_UPSTREAM_CRATES: &[&str] = &[
    "hyper",
    "hyper_util",
    "http_body_util",
    "axum",
    "tower",
    "tower_http",
    "prometheus",
    "opentelemetry",
    "opentelemetry_sdk",
    "tracing_opentelemetry",
    "opentelemetry_appender_tracing",
    "tracing_subscriber",
    "cookie",
    "percent_encoding",
    "serde_json",
    "sqlx",
    "sqlx_turso_sqlx",
    "identity_rs",
    "turso",
    "maud",
    "native_async_runtime",
    "effect_native_runtime",
];

/// Exact pre-audited direct dependency exceptions for existing `mandrill_comptime_v1` and `mpkgs/*/rust` crates.
/// `mandrill_runtime`, `effect_sql_bridge`, and `effect_tracing_bridge` have ZERO exceptions.
fn allowed_direct_bypass_crate(local_crate: &str, dep_crate: &str) -> bool {
    matches!(
        (local_crate, dep_crate),
        ("mandrill_comptime_v1", "sqlx_turso_sqlx" | "serde_json")
            | (
                "asgi_server",
                "cookie" | "percent_encoding" | "opentelemetry" | "opentelemetry_sdk"
            )
            | ("effect_otel_bridge", "opentelemetry" | "opentelemetry_sdk")
            | (
                "effect_server_identity_bridge",
                "identity_rs" | "cookie" | "http_body_util" | "serde_json"
            )
            | ("effect_server_web_bridge", "tower_http" | "prometheus")
    )
}

/// Exact pre-audited trait-impl exceptions in existing `mpkgs/*/rust` crates.
/// `mandrill_runtime` and `mandrill_comptime_v1` have ZERO exceptions.
fn allowed_reinvention_impl(local_crate: &str, trait_kind: &str, self_type_path: &str) -> bool {
    matches!(
        (local_crate, trait_kind, self_type_path),
        (
            "effect_tracing_bridge",
            "Subscriber",
            "recording::RecordingSubscriber" | "DisabledSubscriber"
        ) | (
            "effect_otel_bridge",
            "Extractor",
            "codec::BorrowedHeaderExtractor"
        ) | (
            "effect_otel_bridge",
            "Injector",
            "codec::PackedHeaderInjector"
        ) | (
            "effect_otel_bridge",
            "Drop",
            "spans::OtelSpanTable" | "OtelBridgeState"
        ) | (
            "asgi_server",
            "Drop",
            "http_bridge::AsgiResponseBody"
                | "host_runner::AsgiRustHost"
                | "host_runner::OuterMojoEffectFuture"
                | "input_bridge::MultipartStreamHandle"
                | "driver_future::MojoEffectFuture"
                | "tokio_runtime::AsgiRustRuntime"
                | "tokio_runtime::AsgiRustTimer"
                | "tokio_runtime::AsgiRustBlocking"
        ) | (
            "effect_server_identity_bridge",
            "Drop",
            "grants::ScopeGrantDropGuard" | "ops::IdentityResultBuf"
        ) | (
            "effect_sql_bridge",
            "Drop",
            "ops::SqlAsyncOp"
                | "client::CallbackSqlObserver"
                | "client::RegionalBatchVec"
                | "client::SqlBridgeInner"
        )
    )
}

/// Exact pre-audited `Mutex` / `RwLock` / `VecDeque` usage in existing `mpkgs/*/rust` crates.
/// `mandrill_runtime` and `mandrill_comptime_v1` have ZERO exceptions.
fn allowed_banned_type_site(local_crate: &str, type_kind: &str, caller_path: &str) -> bool {
    match (local_crate, type_kind) {
        ("asgi_server", "VecDeque") => caller_path.starts_with("http_bridge::"),
        ("asgi_server", "tokio::sync::Mutex") => caller_path.starts_with("input_bridge::"),
        ("effect_sql_bridge", "tokio::sync::Mutex") => {
            caller_path.starts_with("ops::")
                || caller_path.starts_with("migrator::")
                || caller_path.contains("migrator::LocalExclusiveMaintenanceProvider")
        }
        ("effect_otel_bridge", "std::sync::Mutex") => {
            caller_path.starts_with("spans::")
                || caller_path.starts_with("exporters::")
                || caller_path.starts_with("asgi::")
                || caller_path.starts_with("lock_mutex")
                || !caller_path.contains("::")
        }
        ("effect_server_web_bridge", "std::sync::Mutex") => {
            caller_path.starts_with("prometheus_host::")
        }
        _ => false,
    }
}

/// Exact audited `block_on` boundaries for synchronous C-ABI entrypoints and teardown.
fn allowed_block_on_site(local_crate: &str, caller_path: &str) -> bool {
    match local_crate {
        "mandrill_runtime" => matches!(
            caller_path,
            "runtime::MandrillRuntimeEnv::block_on_framed"
                | "runtime::MandrillRuntimeEnv::block_on_with_frames"
                | "runtime::MandrillRuntimeEnv::block_on_timeout"
                | "runtime::MandrillRuntimeInner::wait_batch"
                | "runtime::MandrillRuntimeInner::request_shutdown"
                | "runtime::MandrillRuntimeInner::drain_tasks_and_providers"
                | "runtime::MandrillRuntimeInner::destroy"
                | "sql::SqlState::shutdown"
                | "http::ServerState::start_listener"
                | "http::ServerState::read_synthetic_response"
                | "http::ServerState::shutdown"
                | "effect_ops::LiveCache::open"
                | "effect_ops::LiveCache::close"
        ),
        "mandrill_comptime_v1" => caller_path.starts_with("turso_verify::"),
        "asgi_server" => {
            caller_path.starts_with("host_runner::") || caller_path.starts_with("tokio_runtime::")
        }
        "effect_server_web_bridge" => caller_path.starts_with("prometheus_host::"),
        "effect_server_identity_bridge" => {
            caller_path.starts_with("asgi_hook::") || caller_path.starts_with("service::")
        }
        "effect_sql_bridge" => {
            caller_path.starts_with("client::")
                || caller_path.starts_with("migrator::")
                || caller_path.starts_with("ops::")
        }
        _ => false,
    }
}

/// Exact audited `std::alloc::System` sites in `mandrill_runtime`.
/// ZERO sidecar OS allocations are permitted outside the single root composition root in `memory.rs`.
fn allowed_system_allocator_site(local_crate: &str, caller_path: &str) -> bool {
    local_crate == "mandrill_runtime"
        && matches!(
            caller_path,
            "memory::prepare_runtime_memory_with_policy"
                | "memory::root_control_bytes"
                | "memory::compute_foundation_demand_with_policy"
        )
}

/// Exact audited `MemoryPlan::{new, prepare_in}` and `RegionAllocator::fresh_partition_capacity`
/// single-source sites in `mandrill_runtime` (strictly inside `memory.rs`).
fn allowed_memory_plan_site(local_crate: &str, item_name: &str, caller_path: &str) -> bool {
    if local_crate != "mandrill_runtime" {
        return true;
    }
    match item_name {
        "prepare" => false, // UNCONDITIONALLY FORBIDDEN (allocates unbudgeted sidecar from GLOBAL)
        "prepare_in" => matches!(
            caller_path,
            "memory::prepare_runtime_memory_with_policy"
                | "memory::prepare_subregion_with_alloc"
                | "memory::prepare_subregion_exact_bytes_with_alloc"
        ),
        "new" | "fresh_partition_capacity" => caller_path.starts_with("memory::"),
        _ => true,
    }
}

/// Exact audited raw `tracing::event!` diagnostic sites (ZERO in `mandrill_runtime`).
fn allowed_raw_tracing_site(local_crate: &str, _caller_path: &str) -> bool {
    matches!(local_crate, "effect_tracing_bridge")
}

fn def_path(tcx: TyCtxt<'_>, id: DefId) -> String {
    with_no_trimmed_paths!(with_no_visible_paths!(tcx.def_path_str(id)))
}

fn full_def_path(tcx: TyCtxt<'_>, id: DefId) -> String {
    if id.is_local() {
        format!("{}::{}", tcx.crate_name(id.krate), def_path(tcx, id))
    } else {
        def_path(tcx, id)
    }
}

fn is_test_path(path: &str) -> bool {
    path.split("::")
        .any(|seg| matches!(seg, "tests" | "test" | "test_support"))
}

fn owner_is_test(tcx: TyCtxt<'_>, owner: DefId) -> bool {
    tcx.sess.opts.test || is_test_path(&def_path(tcx, owner))
}

fn classify_forbidden_trait(full_path: &str) -> Option<&'static str> {
    if full_path.ends_with("::subscriber::Subscriber")
        && (full_path.starts_with("tracing_core::") || full_path.starts_with("tracing::"))
    {
        Some("Subscriber")
    } else if full_path.starts_with("tracing_subscriber::") && full_path.ends_with("::Layer") {
        Some("tracing_subscriber::Layer")
    } else if full_path.starts_with("tracing_core::field::Visit")
        || full_path.starts_with("tracing::field::Visit")
    {
        Some("tracing::field::Visit")
    } else if full_path.starts_with("opentelemetry::propagation::")
        && full_path.ends_with("::Extractor")
    {
        Some("Extractor")
    } else if full_path.starts_with("opentelemetry::propagation::")
        && full_path.ends_with("::Injector")
    {
        Some("Injector")
    } else if full_path.starts_with("opentelemetry::propagation::")
        && full_path.ends_with("::TextMapPropagator")
    {
        Some("TextMapPropagator")
    } else if full_path == "core::ops::drop::Drop" {
        Some("Drop")
    } else {
        None
    }
}

fn classify_forbidden_type(full_path: &str) -> Option<&'static str> {
    if (full_path.starts_with("std::sync::poison::mutex::Mutex")
        || full_path.starts_with("std::sync::mutex::Mutex"))
        && !full_path.contains("Guard")
    {
        Some("std::sync::Mutex")
    } else if (full_path.starts_with("std::sync::poison::rwlock::RwLock")
        || full_path.starts_with("std::sync::rwlock::RwLock"))
        && !full_path.contains("Guard")
    {
        Some("std::sync::RwLock")
    } else if full_path == "tokio::sync::mutex::Mutex" {
        Some("tokio::sync::Mutex")
    } else if full_path == "tokio::sync::rwlock::RwLock" {
        Some("tokio::sync::RwLock")
    } else if full_path == "alloc::collections::vec_deque::VecDeque" {
        Some("VecDeque")
    } else if full_path == "tokio::net::tcp::listener::TcpListener"
        || full_path == "std::net::tcp::TcpListener"
    {
        Some("TcpListener")
    } else if full_path == "tokio::net::tcp::stream::TcpStream"
        || full_path == "std::net::tcp::TcpStream"
    {
        Some("TcpStream")
    } else {
        None
    }
}

fn check_adt_type(cx: &LateContext<'_>, local_crate: &str, caller: DefId, span: Span, adt_id: DefId) {
    let full = full_def_path(cx.tcx, adt_id);
    if local_crate == "mandrill_runtime"
        && (full == "std::alloc::System" || full.ends_with("::alloc::System"))
    {
        let caller_path = def_path(cx.tcx, caller);
        if !allowed_system_allocator_site(local_crate, &caller_path) {
            cx.emit_span_lint(
                BRIDGE_BYPASS_API,
                span,
                rustc_errors::DiagDecorator(|diag| {
                    diag.primary_message(format!(
                        "`mandrill_runtime` must not reference `std::alloc::System` outside root composition (`{caller_path}`)"
                    ));
                    diag.help("carve sub-regions strictly inside the runtime's budgeted root `PreparedMemory` via `crate::memory::prepare_subregion_*` and `RegionAllocator<'static>`");
                }),
            );
        }
        return;
    }
    let Some(kind) = classify_forbidden_type(&full) else {
        return;
    };
    let caller_path = def_path(cx.tcx, caller);
    if allowed_banned_type_site(local_crate, kind, &caller_path) {
        return;
    }
    cx.emit_span_lint(
        BRIDGE_BYPASS_API,
        span,
        rustc_errors::DiagDecorator(|diag| {
            diag.primary_message(format!(
                "bridge crate `{local_crate}` must not use `{full}` (in `{caller_path}`)"
            ));
            diag.help("use crates/effect* regional primitives (`MetadataLock`, `FixedIndex`, `SlotPool`, `PreparedQueue`, `effect_server`) instead");
        }),
    );
}

impl<'tcx> LateLintPass<'tcx> for BridgeBoundary {
    fn check_crate(&mut self, cx: &LateContext<'tcx>) {
        let local_crate = cx.tcx.crate_name(LOCAL_CRATE);
        let local_name = local_crate.as_str();
        if !is_bridge_crate(local_name) || cx.tcx.sess.opts.test {
            return;
        }
        for &cnum in cx.tcx.crates(()) {
            let Some(ext) = cx.tcx.extern_crate(cnum) else {
                continue;
            };
            if !ext.is_direct() {
                continue;
            }
            let dep = cx.tcx.crate_name(cnum);
            let dep_name = dep.as_str();
            if local_name == "mandrill_runtime" {
                if !MANDRILL_RUNTIME_ALLOWED_DIRECT_DEPS.contains(&dep_name) {
                    cx.emit_span_lint(
                        BRIDGE_BYPASS_CRATE,
                        ext.span,
                        rustc_errors::DiagDecorator(|diag| {
                            diag.primary_message(format!(
                                "`mandrill_runtime` directly links disallowed crate `{dep_name}` (strict crates/effect* + native_interop allowlist)"
                            ));
                            diag.help("`mandrill_runtime` may depend ONLY on `crates/effect*` and `native_interop` — expose missing capabilities from the owning `crates/effect*` crate");
                        }),
                    );
                }
                continue;
            }
            if FORBIDDEN_UPSTREAM_CRATES.contains(&dep_name)
                && !allowed_direct_bypass_crate(local_name, dep_name)
            {
                cx.emit_span_lint(
                    BRIDGE_BYPASS_CRATE,
                    ext.span,
                    rustc_errors::DiagDecorator(|diag| {
                        diag.primary_message(format!(
                            "bridge crate `{local_name}` directly links forbidden upstream bypass crate `{dep_name}`"
                        ));
                        diag.help("route this capability through the owning `crates/effect*` library instead of importing the upstream crate directly");
                    }),
                );
            }
        }
    }

    fn check_item(&mut self, cx: &LateContext<'tcx>, item: &'tcx Item<'tcx>) {
        let local_crate = cx.tcx.crate_name(LOCAL_CRATE);
        let local_name = local_crate.as_str();
        if !is_bridge_crate(local_name) {
            return;
        }
        let owner = item.owner_id.def_id.to_def_id();
        if owner_is_test(cx.tcx, owner) {
            return;
        }
        if let Some(ident) = item.kind.ident()
            && is_banned_sidecar_observability_name(ident.as_str())
        {
            emit_sidecar_observability_lint(
                cx,
                ident.span,
                format!(
                    "bridge crate `{local_name}` must not define sidecar observability item `{ident}`"
                ),
            );
        }
        if local_name == "mandrill_runtime"
            && let Some(ident) = item.kind.ident()
            && BANNED_MANDRILL_RUNTIME_WAKER_NAMES.contains(&ident.as_str())
        {
            cx.emit_span_lint(
                BRIDGE_BYPASS_API,
                ident.span,
                rustc_errors::DiagDecorator(|diag| {
                    diag.primary_message(format!(
                        "`mandrill_runtime` must not define manual spin-poll waker `{ident}`"
                    ));
                    diag.help("drive async Effects through the runtime scheduler / framed runners instead of manual `Waker::from` or `std::task::Wake`");
                }),
            );
        }
        match &item.kind {
            ItemKind::Struct(_, _, vdata) | ItemKind::Union(_, _, vdata) => {
                for field in vdata.fields() {
                    if is_banned_sidecar_observability_name(field.ident.as_str()) {
                        emit_sidecar_observability_lint(
                            cx,
                            field.ident.span,
                            format!(
                                "bridge crate `{local_name}` must not define sidecar observability field `{}`",
                                field.ident
                            ),
                        );
                    }
                }
            }
            ItemKind::Enum(_, _, edef) => {
                for variant in edef.variants {
                    if is_banned_sidecar_observability_name(variant.ident.as_str()) {
                        emit_sidecar_observability_lint(
                            cx,
                            variant.ident.span,
                            format!(
                                "bridge crate `{local_name}` must not define sidecar observability variant `{}`",
                                variant.ident
                            ),
                        );
                    }
                    for field in variant.data.fields() {
                        if is_banned_sidecar_observability_name(field.ident.as_str()) {
                            emit_sidecar_observability_lint(
                                cx,
                                field.ident.span,
                                format!(
                                    "bridge crate `{local_name}` must not define sidecar observability field `{}`",
                                    field.ident
                                ),
                            );
                        }
                    }
                }
            }
            ItemKind::Impl(impl_block) if impl_block.of_trait.is_some() => {
                let trait_def_id = cx
                    .tcx
                    .impl_trait_ref(owner)
                    .instantiate_identity()
                    .skip_norm_wip()
                    .def_id;
                let trait_full = full_def_path(cx.tcx, trait_def_id);
                if local_name == "mandrill_runtime"
                    && (trait_full == "alloc::task::Wake"
                        || trait_full == "std::task::Wake"
                        || trait_full.ends_with("::task::Wake"))
                {
                    cx.emit_span_lint(
                        BRIDGE_BYPASS_API,
                        item.span,
                        rustc_errors::DiagDecorator(|diag| {
                            diag.primary_message(format!(
                                "`mandrill_runtime` must not implement `{trait_full}` for manual spin-poll side-runners"
                            ));
                            diag.help("drive async Effects through the runtime scheduler / framed runners instead of manual `Waker::from` or `std::task::Wake`");
                        }),
                    );
                }
                if local_name == "mandrill_runtime"
                    && (trait_full
                        == "effect::prepared_provider::diagnostic::ProviderDiagnosticSinkLease"
                        || trait_full.ends_with("::ProviderDiagnosticSinkLease"))
                {
                    for &impl_item_id in impl_block.items {
                        let impl_item = cx.tcx.hir_impl_item(impl_item_id);
                        if impl_item.ident.as_str() == "deliver"
                            && let ImplItemKind::Fn(_, body_id) = impl_item.kind
                        {
                            let body = cx.tcx.hir_body(body_id);
                            if is_noop_expr(cx.tcx, body.value) {
                                emit_sidecar_observability_lint(
                                    cx,
                                    impl_item.span,
                                    "`mandrill_runtime` must not implement `ProviderDiagnosticSinkLease::deliver` as an empty no-op"
                                        .to_owned(),
                                );
                            }
                        }
                    }
                }
                if let Some(trait_kind) = classify_forbidden_trait(&trait_full) {
                    let self_ty = cx
                        .tcx
                        .type_of(owner)
                        .instantiate_identity()
                        .skip_norm_wip();
                    let self_path = match self_ty.kind() {
                        ty::Adt(adt, _) => def_path(cx.tcx, adt.did()),
                        _ => String::new(),
                    };
                    if !allowed_reinvention_impl(local_name, trait_kind, &self_path) {
                        cx.emit_span_lint(
                            BRIDGE_REINVENTION_IMPL,
                            item.span,
                            rustc_errors::DiagDecorator(|diag| {
                                diag.primary_message(format!(
                                    "bridge crate `{local_name}` must not implement `{trait_full}` for `{self_path}`"
                                ));
                                let advice = if trait_kind == "Drop" {
                                    "use `effect::effect_drop_guard!` instead of manual `impl Drop`"
                                } else {
                                    "move reusable subscriber/layer/visitor/propagator implementations into `crates/effect_tracing` or `crates/effect_otel`"
                                };
                                diag.help(advice);
                            }),
                        );
                    }
                }
            }
            _ => {}
        }
    }

    fn check_impl_item(&mut self, cx: &LateContext<'tcx>, impl_item: &'tcx ImplItem<'tcx>) {
        let local_crate = cx.tcx.crate_name(LOCAL_CRATE);
        let local_name = local_crate.as_str();
        if !is_bridge_crate(local_name) {
            return;
        }
        let owner = impl_item.owner_id.def_id.to_def_id();
        if owner_is_test(cx.tcx, owner) {
            return;
        }
        if is_banned_sidecar_observability_name(impl_item.ident.as_str()) {
            emit_sidecar_observability_lint(
                cx,
                impl_item.ident.span,
                format!(
                    "bridge crate `{local_name}` must not define sidecar observability impl item `{}`",
                    impl_item.ident
                ),
            );
        }
    }

    fn check_trait_item(&mut self, cx: &LateContext<'tcx>, trait_item: &'tcx TraitItem<'tcx>) {
        let local_crate = cx.tcx.crate_name(LOCAL_CRATE);
        let local_name = local_crate.as_str();
        if !is_bridge_crate(local_name) {
            return;
        }
        let owner = trait_item.owner_id.def_id.to_def_id();
        if owner_is_test(cx.tcx, owner) {
            return;
        }
        if is_banned_sidecar_observability_name(trait_item.ident.as_str()) {
            emit_sidecar_observability_lint(
                cx,
                trait_item.ident.span,
                format!(
                    "bridge crate `{local_name}` must not define sidecar observability trait item `{}`",
                    trait_item.ident
                ),
            );
        }
    }

    fn check_pat(&mut self, cx: &LateContext<'tcx>, pat: &'tcx Pat<'tcx>) {
        let local_crate = cx.tcx.crate_name(LOCAL_CRATE);
        let local_name = local_crate.as_str();
        if !is_bridge_crate(local_name) {
            return;
        }
        let owner = pat.hir_id.owner.def_id.to_def_id();
        if owner_is_test(cx.tcx, owner) {
            return;
        }
        if let PatKind::Binding(_, _, ident, _) = pat.kind
            && is_banned_sidecar_observability_name(ident.as_str())
        {
            emit_sidecar_observability_lint(
                cx,
                ident.span,
                format!(
                    "bridge crate `{local_name}` must not bind sidecar observability identifier `{ident}`"
                ),
            );
        }
    }

    fn check_ty(&mut self, cx: &LateContext<'tcx>, hir_ty: &'tcx Ty<'tcx, rustc_hir::AmbigArg>) {
        let local_crate = cx.tcx.crate_name(LOCAL_CRATE);
        let local_name = local_crate.as_str();
        if !is_bridge_crate(local_name) {
            return;
        }
        let owner = hir_ty.hir_id.owner.def_id.to_def_id();
        if owner_is_test(cx.tcx, owner) {
            return;
        }
        if let TyKind::Path(ref qpath) = hir_ty.kind
            && let Res::Def(DefKind::Struct | DefKind::Enum, def_id) =
                cx.qpath_res(qpath, hir_ty.hir_id)
        {
            check_adt_type(cx, local_name, owner, hir_ty.span, def_id);
        }
        if local_name == "mandrill_runtime"
            && let Some(reason) = classify_forbidden_observability_fn_ty(cx.tcx, hir_ty)
        {
            let caller_path = def_path(cx.tcx, owner);
            emit_sidecar_observability_lint(
                cx,
                hir_ty.span,
                format!(
                    "`mandrill_runtime` must not store sidecar observability callback type ({reason}) in `{caller_path}`"
                ),
            );
        }
    }

    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let local_crate = cx.tcx.crate_name(LOCAL_CRATE);
        let local_name = local_crate.as_str();
        if !is_bridge_crate(local_name) {
            return;
        }
        let local_owner = expr.hir_id.owner.def_id;
        let owner = local_owner.to_def_id();
        if owner_is_test(cx.tcx, owner) {
            return;
        }

        // 0. Sidecar observability name ban across all bridge crates (field accesses, method calls,
        // struct expressions, and path references).
        match expr.kind {
            ExprKind::Field(_, ident) if is_banned_sidecar_observability_name(ident.as_str()) => {
                emit_sidecar_observability_lint(
                    cx,
                    ident.span,
                    format!(
                        "bridge crate `{local_name}` referenced banned sidecar observability field `{ident}`"
                    ),
                );
                return;
            }
            ExprKind::MethodCall(segment, _, _, _)
                if is_banned_sidecar_observability_name(segment.ident.as_str()) =>
            {
                emit_sidecar_observability_lint(
                    cx,
                    segment.ident.span,
                    format!(
                        "bridge crate `{local_name}` called banned sidecar observability method `{}`",
                        segment.ident
                    ),
                );
                return;
            }
            ExprKind::Struct(ref qpath, fields, _) => {
                for field in fields {
                    if is_banned_sidecar_observability_name(field.ident.as_str()) {
                        emit_sidecar_observability_lint(
                            cx,
                            field.ident.span,
                            format!(
                                "bridge crate `{local_name}` initialized banned sidecar observability field `{}`",
                                field.ident
                            ),
                        );
                    }
                }
                if let QPath::Resolved(_, path) = qpath
                    && let Some(seg) = path.segments.last()
                    && is_banned_sidecar_observability_name(seg.ident.as_str())
                {
                    emit_sidecar_observability_lint(
                        cx,
                        seg.ident.span,
                        format!(
                            "bridge crate `{local_name}` constructed banned sidecar observability type `{}`",
                            seg.ident
                        ),
                    );
                    return;
                }
            }
            ExprKind::Path(ref qpath) => {
                if let QPath::Resolved(_, path) = qpath
                    && let Some(seg) = path.segments.last()
                    && is_banned_sidecar_observability_name(seg.ident.as_str())
                {
                    emit_sidecar_observability_lint(
                        cx,
                        seg.ident.span,
                        format!(
                            "bridge crate `{local_name}` referenced banned sidecar observability symbol `{}`",
                            seg.ident
                        ),
                    );
                    return;
                }
            }
            _ => {}
        }

        let candidate = match expr.kind {
            ExprKind::Path(ref qpath) => match cx.qpath_res(qpath, expr.hir_id) {
                Res::Def(_, id) => Some((id, expr.span)),
                _ => None,
            },
            ExprKind::MethodCall(segment, _, _, _) => cx
                .typeck_results()
                .type_dependent_def_id(expr.hir_id)
                .map(|id| (id, segment.ident.span)),
            ExprKind::Struct(ref qpath, _, _) => match cx.qpath_res(qpath, expr.hir_id) {
                Res::Def(_, id) => Some((id, expr.span)),
                _ => None,
            },
            _ => None,
        };
        let Some((callee_id, span)) = candidate else {
            return;
        };

        let callee_name = cx.tcx.item_name(callee_id);
        let callee_name_str = callee_name.as_str();
        if is_banned_sidecar_observability_name(callee_name_str) {
            emit_sidecar_observability_lint(
                cx,
                span,
                format!(
                    "bridge crate `{local_name}` referenced banned sidecar observability item `{callee_name_str}`"
                ),
            );
            return;
        }

        // 1. Check banned types constructed via associated functions (e.g. `Mutex::new`, `VecDeque::new`).
        if let Some(parent) = cx.tcx.opt_parent(callee_id)
            && matches!(cx.tcx.def_kind(parent), DefKind::Impl { .. })
            && let ty::Adt(adt, _) = cx
                .tcx
                .type_of(parent)
                .instantiate_identity()
                .skip_norm_wip()
                .kind()
        {
            check_adt_type(cx, local_name, owner, span, adt.did());
        }

        let full = full_def_path(cx.tcx, callee_id);
        let caller_path = def_path(cx.tcx, owner);

        // 1a. `mandrill_runtime` sidecar observability rules:
        // - direct imperative `OtelBackend` / `FilterLogSink` emitters outside `c_api_otel` / `otel`
        // - raw tracing/log/span emission inside `ffi`
        // - direct `Console::write` on `StandardConsole` outside `c_api_memory`
        if local_name == "mandrill_runtime" {
            let owner_adt_name =
                callee_owner_adt(cx.tcx, callee_id).map(|id| cx.tcx.item_name(id));
            let owner_adt_str = owner_adt_name.as_ref().map(|sym| sym.as_str());

            let is_imperative_emitter_call = (owner_adt_str == Some("OtelBackend")
                && matches!(
                    callee_name_str,
                    "emit_correlated_log" | "emit_structured_log_prepared"
                ))
                || (owner_adt_str == Some("FilterLogSink")
                    && matches!(
                        callee_name_str,
                        "record_event"
                            | "record_span_open"
                            | "record_span_record"
                            | "record_span_event"
                            | "record_span_close"
                    ));
            if is_imperative_emitter_call
                && !(in_local_module(cx.tcx, local_owner, "c_api_otel")
                    || in_local_module(cx.tcx, local_owner, "otel"))
            {
                emit_sidecar_observability_lint(
                    cx,
                    span,
                    format!(
                        "`mandrill_runtime` called direct imperative observability emitter `{full}` outside `c_api_otel` / `otel` (in `{caller_path}`)"
                    ),
                );
                return;
            }

            if in_local_module(cx.tcx, local_owner, "ffi") {
                let is_ffi_banned_emission = is_raw_tracing_span_or_event_path(&full)
                    || (owner_adt_str == Some("Otel")
                        && matches!(
                            callee_name_str,
                            "log"
                                | "log_in"
                                | "log_with"
                                | "log_with_in"
                                | "span"
                                | "span_in"
                                | "child_span"
                                | "child_span_in"
                        ))
                    || (owner_adt_str == Some("Effect")
                        && matches!(callee_name_str, "log" | "log_in"));
                if is_ffi_banned_emission {
                    emit_sidecar_observability_lint(
                        cx,
                        span,
                        format!(
                            "`mandrill_runtime` emitted tracing/log/span `{full}` inside `ffi` (in `{caller_path}`)"
                        ),
                    );
                    return;
                }
            }

            if is_standard_console_write(cx, expr, callee_id)
                && !in_local_module(cx.tcx, local_owner, "c_api_memory")
            {
                emit_sidecar_observability_lint(
                    cx,
                    span,
                    format!(
                        "`mandrill_runtime` called `StandardConsole` write `{full}` outside `c_api_memory` (in `{caller_path}`)"
                    ),
                );
                return;
            }

            if is_waker_from_call(cx, expr, callee_id) {
                cx.emit_span_lint(
                    BRIDGE_BYPASS_API,
                    span,
                    rustc_errors::DiagDecorator(|diag| {
                        diag.primary_message(format!(
                            "`mandrill_runtime` must not construct manual wakers via `Waker::from` (in `{caller_path}`)"
                        ));
                        diag.help("drive async Effects through the runtime scheduler / framed runners instead of manual `Waker::from` or `std::task::Wake`");
                    }),
                );
                return;
            }

            if owner_adt_str == Some("Otel")
                && callee_name_str == "event_with_in"
                && !crate::generated(cx.tcx, span)
            {
                cx.emit_span_lint(
                    BRIDGE_BYPASS_API,
                    span,
                    rustc_errors::DiagDecorator(|diag| {
                        diag.primary_message(format!(
                            "`mandrill_runtime` called `Otel::event_with_in` directly (in `{caller_path}`)"
                        ));
                        diag.help("use `otel! { event; ... }` instead of calling `Otel::event_with_in` directly");
                    }),
                );
                return;
            }

            if owner_adt_str == Some("OtelMetricRecorder") && callee_name_str == "new" {
                cx.emit_span_lint(
                    BRIDGE_BYPASS_API,
                    span,
                    rustc_errors::DiagDecorator(|diag| {
                        diag.primary_message(format!(
                            "`mandrill_runtime` called ordinary `OtelMetricRecorder::new` (in `{caller_path}`)"
                        ));
                        diag.help("use `OtelMetricRecorder::new_prepared` with a budgeted `PreparedMemory` region instead of ordinary `OtelMetricRecorder::new`");
                    }),
                );
                return;
            }

            if owner_adt_str == Some("FilterLogSink") && callee_name_str == "new" {
                cx.emit_span_lint(
                    BRIDGE_BYPASS_API,
                    span,
                    rustc_errors::DiagDecorator(|diag| {
                        diag.primary_message(format!(
                            "`mandrill_runtime` called ordinary `FilterLogSink::new` (in `{caller_path}`)"
                        ));
                        diag.help("use `FilterLogSink::prepare_in` with a budgeted `PreparedMemory` region instead of ordinary `FilterLogSink::new`");
                    }),
                );
                return;
            }

            if owner_adt_str == Some("OtelBackend") && callee_name_str == "new" {
                cx.emit_span_lint(
                    BRIDGE_BYPASS_API,
                    span,
                    rustc_errors::DiagDecorator(|diag| {
                        diag.primary_message(format!(
                            "`mandrill_runtime` called ordinary `OtelBackend::new` (in `{caller_path}`)"
                        ));
                        diag.help("use `OtelBackend::new_prepared` with a budgeted `PreparedMemory` region instead of ordinary `OtelBackend::new`");
                    }),
                );
                return;
            }

            if owner_adt_str == Some("FilterLogSink")
                && matches!(
                    callee_name_str,
                    "record_structured_event" | "record_event_with_context"
                )
            {
                cx.emit_span_lint(
                    BRIDGE_BYPASS_API,
                    span,
                    rustc_errors::DiagDecorator(|diag| {
                        diag.primary_message(format!(
                            "`mandrill_runtime` called direct `FilterLogSink::{callee_name_str}` (in `{caller_path}`)"
                        ));
                        diag.help("route structured logs through `OtelBackend` (`emit_structured_log_borrowed` / `emit_correlated_log_with_fields`) or Effect-native `Otel::log_with_in` / `Effect::log` instead of writing directly to `FilterLogSink`");
                    }),
                );
                return;
            }
        }

        // 1b. Forbid unbudgeted `std::alloc::System`, `MemoryPlan::prepare` (GLOBAL sidecar),
        // sidecar `MemoryPlan::prepare_in` / `MemoryPlan::new`, and duplicate
        // `RegionAllocator::fresh_partition_capacity` math outside `memory.rs` in `mandrill_runtime`.
        if local_name == "mandrill_runtime" {
            if (full == "std::alloc::System" || full.ends_with("::alloc::System"))
                && !allowed_system_allocator_site(local_name, &caller_path)
            {
                cx.emit_span_lint(
                    BRIDGE_BYPASS_API,
                    span,
                    rustc_errors::DiagDecorator(|diag| {
                        diag.primary_message(format!(
                            "`mandrill_runtime` must not use `std::alloc::System` outside root composition (in `{caller_path}`)"
                        ));
                        diag.help("carve sub-regions strictly inside the runtime's budgeted root `PreparedMemory` via `crate::memory::prepare_subregion_*` and `RegionAllocator<'static>`");
                    }),
                );
                return;
            }
            if cx.tcx.crate_name(callee_id.krate).as_str() == "effect" {
                let item = cx.tcx.item_name(callee_id);
                let item_name = item.as_str();
                let is_plan_op = matches!(item_name, "prepare" | "prepare_in" | "new")
                    && full.contains("MemoryPlan");
                let is_fresh_cap = item_name == "fresh_partition_capacity"
                    && full.contains("RegionAllocator");
                if (is_plan_op || is_fresh_cap)
                    && !allowed_memory_plan_site(local_name, item_name, &caller_path)
                {
                    cx.emit_span_lint(
                        BRIDGE_BYPASS_API,
                        span,
                        rustc_errors::DiagDecorator(|diag| {
                            diag.primary_message(format!(
                                "`mandrill_runtime` bypassed single-source regional budgeting via `{full}` (in `{caller_path}`)"
                            ));
                            diag.help("use `crate::memory::{exact_payload_demand, prepare_subregion_with_alloc, prepare_subregion_exact_bytes_with_alloc, prepare_subregion_in, prepare_subregion_exact_bytes}` with `RegionAllocator<'static>` (ZERO `MemoryPlan::prepare` / `System` sidecars or duplicate demand math)");
                        }),
                    );
                    return;
                }
            }
        }

        // 2. Forbid unframed `Effect::run` / `Effect::run_cancellable` (even inside `effect! { run; ... }`).
        if full == "effect::program::<impl effect::program::Effect<A, E, R>>::run"
            || full == "effect::program::<impl effect::program::Effect<A, E, R>>::run_cancellable"
            || (cx.tcx.crate_name(callee_id.krate).as_str() == "effect"
                && matches!(
                    cx.tcx.item_name(callee_id).as_str(),
                    "run" | "run_cancellable"
                )
                && full.contains("Effect"))
        {
            cx.emit_span_lint(
                BRIDGE_UNFRAMED_EFFECT_RUN,
                span,
                rustc_errors::DiagDecorator(|diag| {
                    diag.primary_message(format!(
                        "bridge crate `{local_name}` called unframed `{full}` (in `{caller_path}`)"
                    ));
                    diag.help("use framed regional execution (`effect! { run_with_frames; ... }` or `effect! { run_cancellable_with_frames; ... }`)");
                }),
            );
            return;
        }

        // 3. Forbid `tracing_opentelemetry::OpenTelemetrySpanExt` direct mutation in bridge crates.
        if cx.tcx.crate_name(callee_id.krate).as_str() == "tracing_opentelemetry"
            && full.contains("OpenTelemetrySpanExt")
        {
            cx.emit_span_lint(
                BRIDGE_BYPASS_API,
                span,
                rustc_errors::DiagDecorator(|diag| {
                    diag.primary_message(format!(
                        "bridge crate `{local_name}` bypassed `effect_otel::OtelBackend` via `{full}`"
                    ));
                    diag.help("route span parenting, attributes, events, status, and links through `effect_otel::OtelBackend` / `otel!`");
                }),
            );
            return;
        }

        // 4. Forbid raw `tracing::*_span!` / `tracing::event!` bypassing `effect_otel::OtelBackend`.
        if is_raw_tracing_span_or_event_path(&full) && !allowed_raw_tracing_site(local_name, &caller_path) {
            cx.emit_span_lint(
                BRIDGE_BYPASS_API,
                span,
                rustc_errors::DiagDecorator(|diag| {
                    diag.primary_message(format!(
                        "bridge crate `{local_name}` emitted raw tracing span/event via `{full}` (in `{caller_path}`)"
                    ));
                    diag.help("use `effect_otel::OtelBackend` or `effect_tracing::TracingBackend` instead of raw `tracing::*_span!` / `tracing::event!`");
                }),
            );
            return;
        }

        // 5. Forbid unaudited `tokio::runtime::{Runtime, Handle}::block_on` and `effect_tokio::RuntimeOwner::block_on`.
        if matches!(
            cx.tcx.crate_name(callee_id.krate).as_str(),
            "tokio" | "effect_tokio"
        ) && cx.tcx.item_name(callee_id).as_str() == "block_on"
            && !allowed_block_on_site(local_name, &caller_path)
        {
            cx.emit_span_lint(
                BRIDGE_BYPASS_API,
                span,
                rustc_errors::DiagDecorator(|diag| {
                    diag.primary_message(format!(
                        "bridge crate `{local_name}` called unaudited `tokio::*::block_on` in `{caller_path}`"
                    ));
                    diag.help("route synchronous framed Effects through `MandrillRuntimeEnv::block_on_framed` / `block_on_with_frames`");
                }),
            );
            return;
        }

        // 6. Forbid silent numeric clamps (`Ord::clamp`, `f32::clamp`, `f64::clamp`).
        if cx.tcx.item_name(callee_id).as_str() == "clamp"
            && matches!(cx.tcx.crate_name(callee_id.krate).as_str(), "core" | "std")
        {
            cx.emit_span_lint(
                BRIDGE_BYPASS_API,
                span,
                rustc_errors::DiagDecorator(|diag| {
                    diag.primary_message(format!(
                        "bridge crate `{local_name}` used silent clamp `{full}` in `{caller_path}`"
                    ));
                    diag.help("validate bounds explicitly and fail closed instead of silently clamping");
                }),
            );
        }
    }
}
