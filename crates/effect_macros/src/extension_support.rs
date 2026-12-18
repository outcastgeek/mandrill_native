//! Hygienic crate resolution shared by the five optional extension DSLs.

use proc_macro_crate::{FoundCrate, crate_name};
use proc_macro2::{Ident, Span, TokenStream};
use quote::quote;

/// Package names eligible for resolving the Effect facade through extension crates.
pub const EFFECT_FACADE_PACKAGES: [&str; 6] = [
    "effect-sql",
    "effect-server",
    "effect-server-identity",
    "effect-server-web",
    "effect-otel",
    "effect-html",
];

/// Resolve an extension's Cargo package through the consumer's dependency alias.
/// Each extension declares `extern crate self as its_underscore_name`, allowing
/// the same expansion in its own documentation and in renamed downstream crates.
pub fn crate_path(package: &str) -> syn::Result<TokenStream> {
    let name =
        match crate_name(package).map_err(|error| syn::Error::new(Span::call_site(), error))? {
            FoundCrate::Itself => package.replace('-', "_"),
            FoundCrate::Name(name) => name,
        };
    let ident = Ident::new(&name, Span::call_site());
    Ok(quote!(::#ident))
}

/// Lower an ordinary Effect body through the extension's hidden Effect re-export.
/// The consumer need not declare an additional direct Effect dependency. Domain
/// binders instead use `context_expand` where their own scoped context is needed.
pub fn effect_body(statements: &[syn::Stmt], extension: &TokenStream) -> syn::Result<TokenStream> {
    crate::expand::expand_with_path(statements, &quote!(#extension::__private::effect))
}

/// Lower one callback invocation's owned inputs through the existing one-shot binder.
/// The enclosing callback remains reusable and creates fresh invocation inputs;
/// the returned Effect consumes those inputs once without adding Clone bounds.
/// Use this for owned error/loader/request callback parameters, while ordinary
/// reusable `body` descriptions keep `effect_body` and its existing semantics.
pub fn effect_body_once(statements: &[syn::Stmt], extension: &TokenStream) -> TokenStream {
    // Ordinary callbacks use the existing typed binder. Native async control
    // must be supplied by an explicit caller-funded Effect description.
    crate::expand::expand_once_with_path(statements, &quote!(#extension::__private::effect))
}
