//! Effectful content-management library.
//!
//! The composition root exposes the eleven canonical service capabilities and
//! constructs the definition-service dependency graph. [`definitions`] owns the
//! resource-definition vocabulary, model, builders, registry and relation
//! declarations, [`localization`] owns language normalization, localized
//! drafts and the translation port, [`attachments`] owns the media
//! attachment records and the pure attachment input algebra, [`temporal`] owns
//! date-time and duration values, [`content`] owns content formats, contract
//! payloads, text/asset helpers, sanitization and shortcodes, [`queries`] owns
//! list/detail admission, filter/search values and the scoped relation lookup,
//! [`access`] owns principal/role rules, the management access policy and the
//! guard outcomes, [`validation`] owns the validation issue/path/result contracts,
//! issue localization and the supplied validation binder/validator algebra,
//! [`commands`] owns action availability/support and the consumer-bound command
//! executor map, [`mutations`] owns the W7 mutation progression over those supplied
//! validation and command capabilities together with its mutation-result redirect,
//! [`routing`] owns route sets, route targets, managed route registration/protection,
//! permission metadata synchronization and redirects, [`media`] owns media asset
//! records, consumer asset/attachment store contracts, stored content-media values and the
//! media surface query/state values, [`forms`] owns the form-surface workflow: modes and
//! action filtering, the form page service and frame, section/field state projection,
//! localized tabs and their authoring signals, the localized form controls and the
//! relation editor, [`seo`] owns page metadata, structured data, sitemap documents
//! and the document head, [`rendering`] owns the list/detail page value models,
//! item/section builders, page assembly and rendering services, and [`authoring`]
//! owns localized form translation, the translator/provider contract and the
//! authoring translation route.
//!
//! Boundaries that already govern the port:
//!
//! - Consumers implement every database read and write. The CMS invokes
//!   supplied capabilities and owns no database backend, SQL adapter, schema,
//!   migration, pool or connection.
//! - Effectful behavior uses the workspace `Effect<A, E, R>` model and the
//!   required effectful macros.
//! - Every HTML-producing path uses `effect_html` (`html!` and unstyled `@ui-sdk/web`
//!   components); manual HTML construction is not permitted once rendering owners exist.
//!
//! Prepared applications reserve their CMS workspaces at startup with
//! [`PreparedCmsMemory`] and project the capability through [`HasCmsMemory`].
//! The Server endpoint owns prepared request and reply buffers.
//!
//! To serve a definition-backed catalogue, add resource definitions to
//! [`DefinitionServiceSetOptions`] and use `cms!` to build the service set and
//! select the reply operation. The Web application supplies request and runtime
//! capabilities through `EffectEnvironment`. Run
//! `cargo run -p effect_cms --example cms_application` to see the HTTP response
//! from the example's `GET /articles` request.
//!
//! [`add`] is the pre-existing crate scaffold preserved verbatim. It is
//! recorded as preserved inventory, not as a CMS contract.

/// Byte text primitives and explicit serialization conversion.
mod byte_text;
/// Public native composition of the source's eleven service owners.
mod composition;
/// Shared media-type recognition and native merged-form initialization.
mod form_media;
/// Exact-sized regional HTML and Datastar rendering helpers.
mod html_render;
/// Shared JSON string-token compatibility at decoding boundaries.
mod json_text;
/// Startup backing carried by the caller's CMS effect environment.
pub mod memory;
/// Shared URL character predicates; parsing and response policy stay with callers.
mod url_text;

extern crate self as effect_cms;
pub use effect::__private::cms;

pub use composition::*;
pub use content::{PreparedCmsContent, PreparedCmsContentCapacity};
pub use html_render::render_html_to_string;
pub use memory::{
    CmsEventFrames, CmsMemoryCapacity, HasCmsMemory, PreparedCmsMemory, read_prepared_cms_form,
};

/// Access: principal/role rules, management policy and guard outcomes.
pub mod access;
/// Attachments: the media attachment item, surface and manager contracts and the
/// pure attachment input algebra.
///
pub mod attachments;
/// Authoring: localized form translation, the translator/provider contract and the
/// authoring translation route (workflow W13).
///
pub mod authoring;
/// Commands: action availability/support and consumer-bound command execution.
pub mod commands;
/// Content: formats, contract payloads, text helpers, assets and shortcodes.
pub mod content;
/// Resource definitions: the vocabulary, model, builders, registry and relation
/// declarations that every other CMS owner consumes.
///
pub mod definitions;
/// Forms: the W5 form-surface workflow and its localized authoring surfaces.
pub mod forms;
/// Localization: language normalization, localized drafts and the translation port.
pub mod localization;
/// Media: shared asset records, consumer store contracts, stored content-media
/// values and surface query/state data.
///
pub mod media;
/// Mutations: the W7 resource mutation progression and its classified outcomes.
pub mod mutations;
/// Queries: list/detail admission, filter/search values and relation lookup.
pub mod queries;
/// Rendering: W3 list page and W4 detail page production.
pub mod rendering;
/// Resource pages: canonical values, `effect_html` composition, publication and SSE.
pub mod resourcepages;
/// Routing: route sets, route paths, managed registration/protection, permission
/// metadata synchronization and redirects (workflow W14).
///
pub mod routing;
/// SEO: page metadata, structured data, sitemap documents and the document head.
pub mod seo;
/// Temporal: date-time validation/normalization and duration values.
pub mod temporal;
/// Validation: issue contracts, path bindings, results, issue localization and the
/// W6 action-validation workflow.
///
pub mod validation;

#[must_use]
/// Add two unsigned integers using ordinary Rust addition and its overflow behavior.
pub const fn add(left: u64, right: u64) -> u64 {
    left + right
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    /// Check that the preserved arithmetic scaffold adds two small integers.
    fn it_works() {
        let result = add(2, 2);
        assert_eq!(result, 4);
    }
}

/// Dashboard data and search presentation helpers.
pub mod dashboards;

/// Percent-style formatting for explicitly supplied string operands.
mod text_format;
pub use text_format::TextFormatError;

#[cfg(doctest)]
#[path = "../tests/core_contracts/type_contracts.rs"]
mod core_type_contracts;
