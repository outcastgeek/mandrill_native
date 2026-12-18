//! Unified deduplicated Rust `staticlib` (`libmojo_effect_bundle.a`) for Mojo Effect consumers.
//!
//! Consumers select the exact additive feature set they need (`asgi`, `tracing`, `otel`,
//! `otel-server`, `sql`, `sql-sync`, `sql-fts`, `identity`, `web`, `web-identity`, `web-otel`,
//! `web-sql`, `prometheus`, `program-allocator`, `aws-lc-allocator`, `full`,
//! `full-with-allocator`) so every Mojo executable links ONE deduplicated Rust archive with
//! shared `TypeId`s, zero duplicate `std` symbols, and zero unused subsystem bloat.

pub use mojo_effect_bridge;

#[cfg(feature = "asgi")]
pub use asgi_server;
#[cfg(feature = "otel")]
pub use effect_otel_bridge;
#[cfg(feature = "identity")]
pub use effect_server_identity_bridge;
#[cfg(feature = "web")]
pub use effect_server_web_bridge;
#[cfg(feature = "sql")]
pub use effect_sql_bridge;
#[cfg(feature = "tracing")]
pub use effect_tracing_bridge;
#[cfg(feature = "program-allocator")]
pub use mojo_program_allocator;

/// Opaque wrapper retaining exported C-ABI function pointers across LTO and archive linking.
#[repr(transparent)]
struct ExportedSymbol(#[allow(dead_code)] *const ());

// SAFETY: Function pointers are immutable process-lifetime code addresses.
unsafe impl Sync for ExportedSymbol {}

/// Retain `mojo_effect_bridge` C-ABI runtime entrypoints unconditionally in every bundle.
#[used]
static KEEP_SHARED_BRIDGE_SYMBOLS: [ExportedSymbol; 4] = [
    ExportedSymbol(mojo_effect_bridge::mojo_bridge_tokio_create as *const ()),
    ExportedSymbol(mojo_effect_bridge::mojo_bridge_tokio_shared_handle as *const ()),
    ExportedSymbol(mojo_effect_bridge::mojo_bridge_shared_tokio_destroy as *const ()),
    ExportedSymbol(mojo_effect_bridge::mojo_bridge_tokio_destroy as *const ()),
];

/// Retain `asgi_server` root C-ABI codegen unit when `asgi` is enabled.
#[cfg(feature = "asgi")]
#[used]
static KEEP_ASGI_SYMBOLS: [ExportedSymbol; 1] =
    [ExportedSymbol(asgi_server::asgi_rust_demand as *const ())];

/// Retain `effect_tracing_bridge` root C-ABI codegen unit when `tracing` is enabled.
#[cfg(feature = "tracing")]
#[used]
static KEEP_TRACING_SYMBOLS: [ExportedSymbol; 1] = [ExportedSymbol(
    effect_tracing_bridge::effect_tracing_query_demand as *const (),
)];

/// Retain `effect_otel_bridge` root C-ABI codegen unit when `otel` is enabled.
#[cfg(feature = "otel")]
#[used]
static KEEP_OTEL_SYMBOLS: [ExportedSymbol; 1] = [ExportedSymbol(
    effect_otel_bridge::effect_otel_query_demand as *const (),
)];

/// Retain `effect_otel_bridge::asgi` C-ABI codegen unit when `otel-server` is enabled.
#[cfg(feature = "otel-server")]
#[used]
static KEEP_OTEL_SERVER_SYMBOLS: [ExportedSymbol; 3] = [
    ExportedSymbol(effect_otel_bridge::asgi::effect_otel_install_asgi_hook as *const ()),
    ExportedSymbol(effect_otel_bridge::asgi::effect_otel_asgi_stats as *const ()),
    ExportedSymbol(effect_otel_bridge::asgi::effect_otel_asgi_stats_destroy as *const ()),
];

/// Retain `effect_sql_bridge` root C-ABI codegen unit when `sql` is enabled.
#[cfg(feature = "sql")]
#[used]
static KEEP_SQL_SYMBOLS: [ExportedSymbol; 1] = [ExportedSymbol(
    effect_sql_bridge::effect_sql_query_demand as *const (),
)];

/// Retain `effect_server_identity_bridge` root C-ABI codegen unit when `identity` is enabled.
#[cfg(feature = "identity")]
#[used]
static KEEP_IDENTITY_SYMBOLS: [ExportedSymbol; 1] = [ExportedSymbol(
    effect_server_identity_bridge::effect_identity_query_demand as *const (),
)];

/// Retain `effect_server_web_bridge` root C-ABI codegen unit when `web` is enabled.
#[cfg(feature = "web")]
#[used]
static KEEP_WEB_SYMBOLS: [ExportedSymbol; 1] = [ExportedSymbol(
    effect_server_web_bridge::effect_web_query_demand as *const (),
)];

/// Retain `mojo_program_allocator` C-ABI entrypoints when `program-allocator` is enabled.
#[cfg(feature = "program-allocator")]
#[used]
static KEEP_PROGRAM_ALLOCATOR_SYMBOLS: [ExportedSymbol; 2] = [
    ExportedSymbol(mojo_program_allocator::asgi_activate_rust_global_allocator as *const ()),
    ExportedSymbol(mojo_program_allocator::asgi_rust_global_allocator_usage as *const ()),
];

/// Retain AWS-LC native allocator C-ABI entrypoints when `aws-lc-allocator` is enabled.
#[cfg(feature = "aws-lc-allocator")]
#[used]
static KEEP_AWS_LC_ALLOCATOR_SYMBOLS: [ExportedSymbol; 3] = [
    ExportedSymbol(mojo_program_allocator::asgi_install_aws_lc_on_active_allocator as *const ()),
    ExportedSymbol(mojo_program_allocator::effect_sql_install_aws_lc_allocator as *const ()),
    ExportedSymbol(mojo_program_allocator::effect_sql_aws_lc_allocator_usage as *const ()),
];

/// Stable C-ABI version marker exported by `libmojo_effect_bundle.a`.
#[unsafe(no_mangle)]
#[must_use]
pub const extern "C" fn mojo_effect_bundle_abi_version() -> u32 {
    1
}
