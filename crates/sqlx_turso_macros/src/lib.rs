//! Checked query macros for sqlx-turso

use std::{
    collections::HashMap,
    sync::{Mutex, OnceLock},
};

use proc_macro::TokenStream;
use proc_macro_crate::{FoundCrate, crate_name};
use proc_macro2::{Group, Span, TokenStream as TokenStream2, TokenTree};
use quote::{format_ident, quote};
use sqlx_macros_core::query::{QueryDriver, QueryMacroInput, expand_input};
use syn::{
    Expr, LitStr, Token, Type,
    parse::{Parse, ParseStream},
    parse_macro_input,
    punctuated::Punctuated,
};

/// Parsed literal SQL fragments and ordered runtime binding expressions.
struct QueryInput {
    /// Literal fragments joined by `SQLx` macro expansion, rather than runtime string construction.
    source: Punctuated<LitStr, Token![+]>,
    /// Binding expressions retained in source order for checked query generation.
    args: Punctuated<Expr, Token![,]>,
}

/// Record type followed by the same literal-query and binding grammar as an anonymous query.
struct QueryAsInput {
    /// Caller-selected output type passed to `SQLx` query expansion.
    record: Type,
    /// Parsed SQL and bindings associated with that output type.
    query: QueryInput,
}

impl Parse for QueryInput {
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let source = Punctuated::<LitStr, Token![+]>::parse_separated_nonempty(input)?;
        let args = parse_args(input)?;

        Ok(Self { source, args })
    }
}

impl Parse for QueryAsInput {
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let record = input.parse()?;
        input.parse::<Token![,]>()?;
        let query = input.parse()?;

        Ok(Self { record, query })
    }
}

/// Parse optional comma-prefixed binding expressions after the SQL literal fragments.
fn parse_args(input: ParseStream<'_>) -> syn::Result<Punctuated<Expr, Token![,]>> {
    if input.is_empty() {
        return Ok(Punctuated::new());
    }

    input.parse::<Token![,]>()?;
    Punctuated::parse_terminated(input)
}

/// Translate inline anonymous-query syntax into `SQLx` macro-core key/value input.
fn query_tokens(input: QueryInput) -> TokenStream2 {
    let QueryInput { source, args } = input;
    let args = args.iter();

    quote! {
        source = #source,
        args = [#(#args),*]
    }
}

/// Translate typed inline-query syntax while preserving the caller's record type.
fn query_as_tokens(input: QueryAsInput) -> TokenStream2 {
    let QueryAsInput { record, query } = input;
    let QueryInput { source, args } = query;
    let args = args.iter();

    quote! {
        source = #source,
        args = [#(#args),*],
        record = #record
    }
}

/// Translate file-query syntax using macro-core's source-file key.
fn query_file_tokens(input: QueryInput) -> TokenStream2 {
    let QueryInput { source, args } = input;
    let args = args.iter();

    quote! {
        source_file = #source,
        args = [#(#args),*]
    }
}

/// Translate typed file-query syntax with both source-file and output record keys.
fn query_file_as_tokens(input: QueryAsInput) -> TokenStream2 {
    let QueryAsInput { record, query } = input;
    let QueryInput { source, args } = query;
    let args = args.iter();

    quote! {
        source_file = #source,
        args = [#(#args),*],
        record = #record
    }
}

/// Describe with the Turso and enabled stock drivers, then rewrite generated paths through the facade.
fn expand_query(input: TokenStream2) -> TokenStream {
    let facade_paths = match facade_crate_paths() {
        Ok(paths) => paths,
        Err(error) => return error.to_compile_error().into(),
    };

    let input: QueryMacroInput = match syn_sqlx::parse2(input) {
        Ok(input) => input,
        Err(error) => return error.to_compile_error().into(),
    };

    let turso = QueryDriver::new::<sqlx_turso_core::Turso>();
    let drivers = std::iter::once(&turso).chain(sqlx_macros_core::FOSS_DRIVERS);

    match expand_input(input, drivers) {
        Ok(tokens) => rewrite_sqlx_paths(tokens, &facade_paths).into(),
        Err(error) => {
            let message = error.to_string();
            quote!(compile_error!(#message)).into()
        }
    }
}

/// Resolved crate paths used to keep generated code valid when facade dependencies are renamed.
struct FacadePaths {
    /// Path exposing the upstream `SQLx` types and macro support helpers.
    sqlx: TokenStream2,
    /// Path exposing the Turso adapter types referenced by query metadata.
    turso: TokenStream2,
}

/// Process-local cached crate root name, independent of non-`Send` token streams.
#[derive(Clone)]
enum ResolvedFacade {
    /// Resolved directly through `sqlx-turso-sqlx` so both roots share one crate identifier.
    Sqlx(
        /// Resolved Rust crate identifier for `sqlx-turso-sqlx`.
        String,
    ),
    /// Resolved through the `sqlx-turso` facade where `sqlx` is re-exported beneath it.
    Turso(
        /// Resolved Rust crate identifier for `sqlx-turso`.
        String,
    ),
}

/// Process-local cache of resolved facade crate roots keyed by `(CARGO_MANIFEST_DIR, CARGO_PKG_NAME)`.
static FACADE_CACHE: OnceLock<Mutex<HashMap<(String, String), ResolvedFacade>>> = OnceLock::new();

/// Resolve facade package names from Cargo dependencies, caching lookups per manifest and package.
fn facade_crate_paths() -> syn::Result<FacadePaths> {
    match resolve_facade()? {
        ResolvedFacade::Sqlx(name) => {
            let ident = format_ident!("{name}");
            let path = quote!(::#ident);
            Ok(FacadePaths {
                sqlx: path.clone(),
                turso: path,
            })
        }
        ResolvedFacade::Turso(name) => {
            let ident = format_ident!("{name}");
            let turso = quote!(::#ident);
            Ok(FacadePaths {
                sqlx: quote!(#turso::sqlx),
                turso,
            })
        }
    }
}

/// Lookup or populate the cached facade resolution for the current compilation unit.
fn resolve_facade() -> syn::Result<ResolvedFacade> {
    let manifest_dir = std::env::var("CARGO_MANIFEST_DIR").unwrap_or_default();
    let pkg_name = std::env::var("CARGO_PKG_NAME").unwrap_or_default();
    let key = (manifest_dir, pkg_name);

    let cache = FACADE_CACHE.get_or_init(Mutex::default);
    let cached = cache
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .get(&key)
        .cloned();
    if let Some(cached) = cached {
        return Ok(cached);
    }

    let resolved = resolve_facade_uncached(&key.1)?;
    cache
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .insert(key, resolved.clone());
    Ok(resolved)
}

/// Inspect Cargo dependencies via `proc-macro-crate` without consulting the process cache.
fn resolve_facade_uncached(pkg_name: &str) -> syn::Result<ResolvedFacade> {
    if let Ok(found) = crate_name("sqlx-turso-sqlx") {
        return Ok(ResolvedFacade::Sqlx(found_crate_ident_name(found, "sqlx")));
    }

    match crate_name("sqlx-turso") {
        Ok(found) => Ok(ResolvedFacade::Turso(found_crate_ident_name(
            found,
            "sqlx_turso",
        ))),
        Err(_) if pkg_name == "sqlx_turso" => Ok(ResolvedFacade::Turso("sqlx_turso".to_owned())),
        Err(error) => Err(syn::Error::new(
            Span::call_site(),
            format!(
                "sqlx-turso macros must be used through the `sqlx-turso` facade crate: {error}"
            ),
        )),
    }
}

/// Extract the Rust identifier string for the dependency name returned by `proc-macro-crate`.
fn found_crate_ident_name(found: FoundCrate, itself: &str) -> String {
    match found {
        FoundCrate::Itself => itself.to_owned(),
        FoundCrate::Name(name) => name,
    }
}

/// Recursively rewrite generated absolute facade paths while preserving group delimiters and spans.
fn rewrite_sqlx_paths(tokens: TokenStream2, facade_paths: &FacadePaths) -> TokenStream2 {
    let mut output = TokenStream2::new();
    let mut iter = tokens.into_iter().peekable();

    while let Some(token) = iter.next() {
        match token {
            TokenTree::Punct(first)
                if first.as_char() == ':' && iter.peek().is_some_and(is_colon_punct) =>
            {
                let Some(second) = iter.next() else {
                    output.extend([TokenTree::Punct(first)]);
                    continue;
                };
                if let Some(replacement) = absolute_path_replacement(iter.peek(), facade_paths) {
                    let _ = iter.next();
                    output.extend(replacement);
                } else {
                    output.extend([TokenTree::Punct(first), second]);
                }
            }
            TokenTree::Group(group) => {
                let mut rewritten = Group::new(
                    group.delimiter(),
                    rewrite_sqlx_paths(group.stream(), facade_paths),
                );
                rewritten.set_span(group.span());
                output.extend([TokenTree::Group(rewritten)]);
            }
            token @ (TokenTree::Ident(_) | TokenTree::Punct(_) | TokenTree::Literal(_)) => {
                output.extend([token]);
            }
        }
    }

    output
}

/// Match only generated `sqlx` or `sqlx_turso` roots for facade path substitution.
fn absolute_path_replacement(
    token: Option<&TokenTree>,
    facade_paths: &FacadePaths,
) -> Option<TokenStream2> {
    let TokenTree::Ident(ident) = token? else {
        return None;
    };

    if ident == "sqlx" {
        return Some(facade_paths.sqlx.clone());
    }

    if ident == "sqlx_turso" {
        return Some(facade_paths.turso.clone());
    }

    None
}

/// Recognize the second colon of an absolute path prefix during token traversal.
fn is_colon_punct(token: &TokenTree) -> bool {
    matches!(token, TokenTree::Punct(punct) if punct.as_char() == ':')
}

/// Expands to a checked Turso query
#[proc_macro]
pub fn query(input: TokenStream) -> TokenStream {
    let input = parse_macro_input!(input as QueryInput);
    expand_query(query_tokens(input))
}

/// Expands to a checked Turso query mapped to a type
#[proc_macro]
pub fn query_as(input: TokenStream) -> TokenStream {
    let input = parse_macro_input!(input as QueryAsInput);
    expand_query(query_as_tokens(input))
}

/// Expands to a checked Turso scalar query
#[proc_macro]
pub fn query_scalar(input: TokenStream) -> TokenStream {
    let input = parse_macro_input!(input as QueryInput);
    let mut tokens = query_tokens(input);
    tokens.extend(quote!(, scalar = _));
    expand_query(tokens)
}

/// Expands to a checked Turso query loaded from a file
#[proc_macro]
pub fn query_file(input: TokenStream) -> TokenStream {
    let input = parse_macro_input!(input as QueryInput);
    expand_query(query_file_tokens(input))
}

/// Expands to a checked Turso file query mapped to a type
#[proc_macro]
pub fn query_file_as(input: TokenStream) -> TokenStream {
    let input = parse_macro_input!(input as QueryAsInput);
    expand_query(query_file_as_tokens(input))
}

/// Expands to a checked Turso scalar query loaded from a file
#[proc_macro]
pub fn query_file_scalar(input: TokenStream) -> TokenStream {
    let input = parse_macro_input!(input as QueryInput);
    let mut tokens = query_file_tokens(input);
    tokens.extend(quote!(, scalar = _));
    expand_query(tokens)
}

/// Expands to an unchecked Turso query
#[proc_macro]
pub fn query_unchecked(input: TokenStream) -> TokenStream {
    let input = parse_macro_input!(input as QueryInput);
    let mut tokens = query_tokens(input);
    tokens.extend(quote!(, checked = false));
    expand_query(tokens)
}

/// Expands to an unchecked Turso query mapped to a type
#[proc_macro]
pub fn query_as_unchecked(input: TokenStream) -> TokenStream {
    let input = parse_macro_input!(input as QueryAsInput);
    let mut tokens = query_as_tokens(input);
    tokens.extend(quote!(, checked = false));
    expand_query(tokens)
}

/// Expands to an unchecked Turso scalar query
#[proc_macro]
pub fn query_scalar_unchecked(input: TokenStream) -> TokenStream {
    let input = parse_macro_input!(input as QueryInput);
    let mut tokens = query_tokens(input);
    tokens.extend(quote!(, scalar = _, checked = false));
    expand_query(tokens)
}

/// Expands to an unchecked Turso query loaded from a file
#[proc_macro]
pub fn query_file_unchecked(input: TokenStream) -> TokenStream {
    let input = parse_macro_input!(input as QueryInput);
    let mut tokens = query_file_tokens(input);
    tokens.extend(quote!(, checked = false));
    expand_query(tokens)
}

/// Expands to an unchecked Turso file query mapped to a type
#[proc_macro]
pub fn query_file_as_unchecked(input: TokenStream) -> TokenStream {
    let input = parse_macro_input!(input as QueryAsInput);
    let mut tokens = query_file_as_tokens(input);
    tokens.extend(quote!(, checked = false));
    expand_query(tokens)
}

/// Expands to an unchecked Turso scalar query loaded from a file
#[proc_macro]
pub fn query_file_scalar_unchecked(input: TokenStream) -> TokenStream {
    let input = parse_macro_input!(input as QueryInput);
    let mut tokens = query_file_tokens(input);
    tokens.extend(quote!(, scalar = _, checked = false));
    expand_query(tokens)
}
