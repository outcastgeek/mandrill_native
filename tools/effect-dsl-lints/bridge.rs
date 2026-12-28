//! Compiler-enforced `Level::Forbid` boundary lints for FFI bridge and runtime crates
//! (`mandrill_runtime`, `mandrill_comptime_v1`, and `mpkgs/*/rust`).
//!
//! Runs inside `effect-dsl-lint` before `rustc` / `clippy-driver` on every workspace build.
//! Because every lint here is `Level::Forbid`, no `#[allow(...)]` or `--cap-lints` flag can weaken it.

use rustc_hir::def::{DefKind, Res};
use rustc_hir::def_id::{DefId, LOCAL_CRATE};
use rustc_hir::{Expr, ExprKind, Item, ItemKind, Ty, TyKind};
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

declare_lint_pass!(BridgeBoundary => [
    BRIDGE_BYPASS_CRATE,
    BRIDGE_REINVENTION_IMPL,
    BRIDGE_BYPASS_API,
    BRIDGE_UNFRAMED_EFFECT_RUN,
]);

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
        let ItemKind::Impl(impl_block) = &item.kind else {
            return;
        };
        if impl_block.of_trait.is_none() {
            return;
        }
        let trait_def_id = cx
            .tcx
            .impl_trait_ref(owner)
            .instantiate_identity()
            .skip_norm_wip()
            .def_id;
        let trait_full = full_def_path(cx.tcx, trait_def_id);
        let Some(trait_kind) = classify_forbidden_trait(&trait_full) else {
            return;
        };
        let self_ty = cx
            .tcx
            .type_of(owner)
            .instantiate_identity()
            .skip_norm_wip();
        let self_path = match self_ty.kind() {
            ty::Adt(adt, _) => def_path(cx.tcx, adt.did()),
            _ => String::new(),
        };
        if allowed_reinvention_impl(local_name, trait_kind, &self_path) {
            return;
        }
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
    }

    fn check_expr(&mut self, cx: &LateContext<'tcx>, expr: &'tcx Expr<'tcx>) {
        let local_crate = cx.tcx.crate_name(LOCAL_CRATE);
        let local_name = local_crate.as_str();
        if !is_bridge_crate(local_name) {
            return;
        }
        let owner = expr.hir_id.owner.def_id.to_def_id();
        if owner_is_test(cx.tcx, owner) {
            return;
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
        let is_raw_tracing_span_or_event = matches!(
            full.as_str(),
            "tracing::span::Span::new"
                | "tracing::span::Span::new_root"
                | "tracing::span::Span::child_of"
                | "tracing::event::Event::dispatch"
                | "tracing::event::Event::child_of"
                | "tracing_core::event::Event::dispatch"
        );
        if is_raw_tracing_span_or_event && !allowed_raw_tracing_site(local_name, &caller_path) {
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
