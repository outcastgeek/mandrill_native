//! Effectful, zero-allocation, compile-time-safe HTML5/SVG/DSD rendering and streaming SSR.
//!
//! Strictly built for Rust `Effect<A, E, R>` applications:
//! - Compact Maud-style `Tag/Component + Attrs + Children` macro (`html!`), zero-heap once-compiled
//!   components (`#[html_component]`), and standalone attribute bundles (`html_attrs!`).
//! - Unstyled `@ui-sdk/web` custom-element component primitives ([`ui_sdk`]) so consuming apps style
//!   independently via `@ui-sdk/core/web.css`, `--ui-*` tokens, plain CSS, or Tailwind CSS.
//! - Finite HTTP HTML replies (`effect_html::reply`) piggybacking directly on
//!   `effect_server::Request::take_prepared_output_buffer()` & `PreparedEndpointBytePools`.
//! - Top-down progressive streaming (`effect_html::stream`) and concurrent out-of-order HTML5 DSD
//!   Suspense (`effect_html::suspense`) backed by ONE startup-prepared [`runtime::HtmlRuntime`] in `R`.
//! - Datastar v1 SSE ([`DatastarSse`]) running directly inside `effect_server`'s `reply! { sse(stream! { ... }) }`.

extern crate self as effect_html;

/// Core `effect` ergonomic macro facade re-exported alongside `effect_html` types.
pub use effect::{
    EffectEnvironment, EffectErrorLabel, codec, effect, effect_all, effect_all_concurrent,
    effect_blocking, effect_cpu, effect_die, effect_drop_guard, effect_fail, effect_finalizer,
    effect_for_each, effect_for_each_concurrent, effect_from_option, effect_from_result,
    effect_future, effect_map, effect_map_error, effect_on_interrupt, effect_permit,
    effect_provide_some, effect_provided, effect_race, effect_recover, effect_ref, effect_repeat,
    effect_resource, effect_retry, effect_sandbox, effect_schema_parse, effect_scope,
    effect_scope_acquire, effect_socket, effect_stream_for_each, effect_sync, effect_timeout,
    effect_try_blocking, effect_try_cpu, effect_try_future, effect_try_sync,
    effect_uninterruptible, effect_using, effect_with_layer, layer, memory, memory_lease,
    memory_vec, memory_write, pool, request_resolver, schedule, sink as effect_sink, weak_cache,
};

pub mod attrs;
pub mod builder;
pub mod compose;
pub mod demand;
pub mod effect_render;
pub mod elements;
pub mod error;
pub mod localize;
pub mod security;
pub mod shared;
pub mod sink;
pub mod tags;
pub mod ui_sdk;

#[cfg(feature = "server")]
pub mod datastar;
#[cfg(feature = "server")]
pub mod runtime;
#[cfg(feature = "server")]
pub mod server;
#[cfg(feature = "server")]
pub mod stream;
#[cfg(feature = "server")]
pub mod suspense;

/// Minimal consumer ergonomic macro suite (`html!`, `#[html_component]`, `html_attrs!`).
pub use effect_macros::{html, html_attrs, html_component};

// Crisp top-level re-exports for everyday consumer code.
pub use attrs::HtmlAttrs;
pub use compose::HtmlRef;
pub use effect_render::{measure, render_into, render_to_buffer};
pub use elements::HtmlNode;
pub use error::HtmlError;
pub use localize::{LocalizedCatalog, LocalizedText, localized_text};
pub use shared::SharedHtml;

#[cfg(feature = "server")]
pub use datastar::{DatastarPatchMode, DatastarSse};
#[cfg(feature = "server")]
pub use runtime::{HasHtmlRuntime, HtmlRuntime, HtmlRuntimeConfig, HtmlRuntimeDemand};
#[cfg(feature = "server")]
pub use server::{reply, reply_with_error};
#[cfg(feature = "server")]
pub use stream::{stream, stream_with_error};
#[cfg(feature = "server")]
pub use suspense::{suspense, suspense_with_error};

/// Hygienic expansion support for `html!` and `#[html_component]`.
#[doc(hidden)]
pub mod __private {
    pub use effect;
    #[cfg(feature = "server")]
    pub use effect_server;
    #[cfg(feature = "server")]
    pub use http;
}
