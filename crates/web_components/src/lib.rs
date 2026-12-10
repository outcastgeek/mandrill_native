//! Server-rendered Maud components with shared utility classes and optional neomorphic styling.
//!
//! Renderers return HTML markup; interactive components emit browser attributes and
//! signal expressions consumed by the application's client runtime.

/// Component renderers, property builders, and source registries.
pub mod components;
/// Maud-compatible HTML macro with iterable attribute spreading.
pub use web_components_macros::html;

extern crate self as web_components;

#[doc(hidden)]
/// Expansion support referenced by the HTML macro; not an application API.
pub mod __private {
    pub use crate::html_spread::{
        AttributeSlots, NonEmptyRenderedSpread, NonEmptySpread, spread_opt, spread_rendered_opt,
    };
    pub use maud::html as maud_html;
}

/// Attribute writers used by generated Maud spread expressions.
mod html_spread;
