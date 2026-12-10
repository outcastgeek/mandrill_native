//! Expansion of the Effect computation macro.

use proc_macro_crate::{FoundCrate, crate_name};
use proc_macro2::{Ident, Span, TokenStream};
use quote::{quote, quote_spanned};
use syn::spanned::Spanned;
use syn::{Expr, Stmt};

// The package identity from crates/effect/Cargo.toml, required by
// proc_macro_crate to resolve consumer dependency aliases. The effect crate
// also declares `extern crate self as effect` for its own expansions.
/// Cargo package identity used to resolve renamed consumer dependencies.
const EFFECT_PACKAGE_NAME: &str = "effect";

/// Validate and lower an ordinary statement block using the resolved Effect facade.
/// # Parameters
/// - `statements` (`&[Stmt]`): Rust statements parsed and lowered by the procedural macro.
///
/// # Returns
/// Type: `syn::Result<TokenStream>`.
pub fn expand(statements: &[Stmt]) -> syn::Result<TokenStream> {
    expand_with_path(statements, &effect_crate_path()?)
}

/// Lower a block using the explicitly supplied construction storage for its steps.
pub fn expand_stored(storage: &Expr, statements: &[Stmt]) -> syn::Result<TokenStream> {
    crate::parse::validate(statements)?;
    if crate::parse::has_loops(statements) {
        return Err(syn::Error::new_spanned(
            storage,
            "storage-prefixed loops require an explicit region-backed loop description",
        ));
    }
    let path = effect_crate_path()?;
    let private = quote!(#path::__private);
    let selected = Ident::new("__effect_construction", Span::mixed_site());
    let input = Ident::new("__effect_selected_construction", Span::mixed_site());
    let body = lower(statements, &private, Some(&selected));
    Ok(quote!({
        let #input = #storage;
        #private::reusable_in(#input, move |#selected| { #body })
    }))
}

/// Lower a block with explicit construction storage and prepared scope authority.
pub fn expand_stored_scoped(
    storage: &Expr,
    scopes: &Expr,
    statements: Vec<Stmt>,
) -> syn::Result<TokenStream> {
    let path = effect_crate_path()?;
    Ok(crate::async_expand::expand_stored(
        statements,
        &quote!(#path::__private),
        storage,
        scopes,
    ))
}

/// Lower the existing Effect grammar using an already hygienically resolved path.
/// Optional extensions may supply their sealed Effect re-export without changing
/// core grammar, resource binding, control flow or owned payload behavior.
pub fn expand_with_path(statements: &[Stmt], path: &TokenStream) -> syn::Result<TokenStream> {
    validate_typed_workflow(statements)?;
    let path = quote!(#path::__private);
    let body = lower(statements, &path, None);
    Ok(quote!(#path::reusable(move || { #body })))
}

/// Reject loop-bearing ordinary blocks that require an explicitly scoped interpreter.
fn validate_typed_workflow(statements: &[Stmt]) -> syn::Result<()> {
    /// Diagnostic explaining why loop-bearing blocks require explicit prepared scope authority.
    const NEEDS_SCOPE: &str =
        "native Effect control requires caller storage: &construction; scopes: &scope_pool;";
    if let Err(error) = crate::parse::validate(statements) {
        return Err(syn::Error::new(
            error.span(),
            format!("{error}. {NEEDS_SCOPE}"),
        ));
    }
    if crate::parse::has_loops(statements) {
        return Err(syn::Error::new(Span::call_site(), NEEDS_SCOPE));
    }
    Ok(())
}

/// Resolve the owning Cargo package, retaining a consumer dependency alias and self-use.
pub fn effect_crate_path() -> syn::Result<TokenStream> {
    let resolved = crate_name(EFFECT_PACKAGE_NAME);
    if resolved.is_err() {
        for package in crate::extension_support::EFFECT_FACADE_PACKAGES {
            if crate_name(package).is_ok() {
                let extension = crate::extension_support::crate_path(package)?;
                return Ok(quote!(#extension::__private::effect));
            }
        }
    }
    let name = match resolved.map_err(|error| syn::Error::new(Span::call_site(), error))? {
        FoundCrate::Itself => String::from(EFFECT_PACKAGE_NAME),
        FoundCrate::Name(name) => name,
    };
    let ident = Ident::new(&name, Span::call_site());
    Ok(quote!(::#ident))
}

/// Emit a successful Effect using either selected storage or the ordinary constructor.
///
/// # Parameters
/// - `statements` (`&[Stmt]`): Rust statements parsed and lowered by the procedural macro.
/// - `path` (`&TokenStream`): Location of the field, file, or configuration value being processed.
///
/// # Returns
/// Type: `TokenStream`.
/// Returns the expanded Rust tokens.
fn success_tokens(value: &TokenStream, path: &TokenStream, storage: Option<&Ident>) -> TokenStream {
    storage.map_or_else(
        || quote!(#path::success(#value)),
        |storage| quote!(#path::success_in(#storage, #value)),
    )
}
/// Emit a continuation bind with the selected construction-storage policy.
fn bind_tokens(
    program: &TokenStream,
    pattern: &TokenStream,
    body: &TokenStream,
    path: &TokenStream,
    storage: Option<&Ident>,
    span: Span,
) -> TokenStream {
    let Some(storage) = storage else {
        return quote_spanned!(span=> #path::bind(#program, move |#pattern| { #body }));
    };
    let source = Ident::new("__effect_stored_source", Span::mixed_site());
    let retained = Ident::new("__effect_retained_construction", Span::mixed_site());
    let error = Ident::new("__effect_storage_error", Span::mixed_site());
    quote_spanned!(span=> {
        let #source = #program;
        match #storage.try_clone() {
            Ok(#retained) => #path::bind_in(#storage, #source, move |#pattern| {
                let #storage = &#retained;
                #body
            }),
            Err(#error) => #path::Workflow::refused_in(#storage, #error),
        }
    })
}
/// Wrap generated work in a deferred Effect with the selected storage policy.
fn defer_tokens(body: &TokenStream, path: &TokenStream, storage: Option<&Ident>) -> TokenStream {
    let Some(storage) = storage else {
        return quote!(#path::defer(move || { #body }));
    };
    let retained = Ident::new("__effect_retained_construction", Span::mixed_site());
    let error = Ident::new("__effect_storage_error", Span::mixed_site());
    quote!({ match #storage.try_clone() {
        Ok(#retained) => #path::defer_in(#storage, move || { let #storage = &#retained; #body }),
        Err(#error) => #path::Workflow::refused_in(#storage, #error),
    } })
}
/// Bind the description produced by an effectful group through the existing
/// typed Workflow engine, then execute that description at the outer bind.
fn bind_expression(
    program: &Expr,
    pattern: &TokenStream,
    body: &TokenStream,
    path: &TokenStream,
    storage: Option<&Ident>,
    span: Span,
) -> TokenStream {
    if is_control_flow(program) {
        let selected = Ident::new("__effect_grouped_program", Span::mixed_site());
        let execute = bind_tokens(&quote!(#selected), pattern, body, path, storage, span);
        bind_tokens(
            &expression(program, path, storage),
            &quote!(#selected),
            &execute,
            path,
            storage,
            span,
        )
    } else {
        bind_tokens(&quote!(#program), pattern, body, path, storage, span)
    }
}
/// Recursively compose ordered statements around macro-local `?` binding points.
fn lower(statements: &[Stmt], path: &TokenStream, storage: Option<&Ident>) -> TokenStream {
    let Some((statement, remaining)) = statements.split_first() else {
        return success_tokens(&quote!(()), path, storage);
    };
    let rest = lower(remaining, path, storage);
    let span = statement.span().resolved_at(Span::mixed_site());
    match statement {
        Stmt::Local(local) => {
            if let Some(init) = &local.init
                && let Expr::Try(expr) = init.expr.as_ref()
            {
                let pattern = &local.pat;
                let attrs = &local.attrs;
                let program = &expr.expr;
                return bind_expression(
                    program,
                    &quote!(#(#attrs)* #pattern),
                    &rest,
                    path,
                    storage,
                    span,
                );
            }
            if let Some(init) = &local.init
                && is_control_flow(&init.expr)
            {
                let pattern = &local.pat;
                let attrs = &local.attrs;
                return bind_tokens(
                    &expression(&init.expr, path, storage),
                    &quote!(#(#attrs)* #pattern),
                    &rest,
                    path,
                    storage,
                    span,
                );
            }
            quote!(#local #rest)
        }
        Stmt::Expr(Expr::Try(expr), semi) => {
            if semi.is_none() && remaining.is_empty() {
                binding_result(expr, path, storage)
            } else {
                bind_expression(&expr.expr, &quote!(_), &rest, path, storage, span)
            }
        }
        Stmt::Expr(Expr::Return(expr), _) => expr.expr.as_ref().map_or_else(
            || success_tokens(&quote!(()), path, storage),
            |value| success_tokens(&quote!(#value), path, storage),
        ),
        Stmt::Expr(expr, semi) if is_control_flow(expr) => {
            let program = expression(expr, path, storage);
            if semi.is_none() && remaining.is_empty() {
                program
            } else {
                bind_tokens(&program, &quote!(_), &rest, path, storage, span)
            }
        }
        Stmt::Expr(expr, None) if remaining.is_empty() => {
            success_tokens(&quote!(#expr), path, storage)
        }
        Stmt::Macro(invocation) if invocation.semi_token.is_none() && remaining.is_empty() => {
            success_tokens(&quote!({ #invocation }), path, storage)
        }
        other @ (Stmt::Item(_) | Stmt::Expr(..) | Stmt::Macro(_)) => quote!(#other #rest),
    }
}

/// Recognize branches and loops that need expression-aware lowering.
///
/// # Parameters
/// - `expr` (`&Expr`): Rust syntax expression parsed or expanded by this macro.
///
/// # Returns
/// Type: `bool`.
/// Returns whether the requested condition holds.
fn is_control_flow(expr: &Expr) -> bool {
    crate::parse::has_effect_steps(expr)
        && (matches!(expr, Expr::If(_) | Expr::Match(_))
            || matches!(expr, Expr::Block(block) if block.label.is_none()))
}

/// Lower an effectful native branch into typed continuations. Patterns retain syn's
/// complete guard syntax and spans; branch factories remain deferred until selected.
fn expression(expr: &Expr, path: &TokenStream, storage: Option<&Ident>) -> TokenStream {
    if let Expr::If(expr) = expr {
        let attrs = &expr.attrs;
        let condition = &expr.cond;
        let then_branch = lower(&expr.then_branch.stmts, path, storage);
        let else_branch = expr.else_branch.as_ref().map_or_else(
            || success_tokens(&quote!(()), path, storage),
            |(_, other)| expression(other, path, storage),
        );
        let span = expr.span().resolved_at(Span::mixed_site());
        if let Expr::Try(step) = condition.as_ref() {
            let selected = Ident::new("__effect_branch_input", Span::mixed_site());
            let branch = quote_spanned!(span=> #(#attrs)* if #selected { #then_branch } else { #else_branch });
            return bind_expression(&step.expr, &quote!(#selected), &branch, path, storage, span);
        }
        return quote_spanned!(span=> #(#attrs)* if #condition { #then_branch } else { #else_branch });
    }
    if let Expr::Match(expr) = expr {
        let attrs = &expr.attrs;
        let value = &expr.expr;
        let arms = expr.arms.iter().map(|arm| {
            let attrs = &arm.attrs;
            let pattern = &arm.pat;
            // syn 3 retains match guards inside Pat::Guard; emit the complete pattern.
            let body = expression(&arm.body, path, storage);
            quote_spanned!(arm.span().resolved_at(proc_macro2::Span::mixed_site())=> #(#attrs)* #pattern => { #body },)
        });
        let span = expr.span().resolved_at(Span::mixed_site());
        if let Expr::Try(step) = value.as_ref() {
            let selected = Ident::new("__effect_branch_input", Span::mixed_site());
            let branch = quote_spanned!(span=> #(#attrs)* match #selected { #(#arms)* });
            return bind_expression(&step.expr, &quote!(#selected), &branch, path, storage, span);
        }
        return quote_spanned!(span=> #(#attrs)* match #value { #(#arms)* });
    }
    if let Expr::Block(expr) = expr
        && expr.label.is_none()
    {
        let attrs = &expr.attrs;
        let body = lower(&expr.block.stmts, path, storage);
        let deferred = defer_tokens(&body, path, storage);
        return quote_spanned!(expr.span().resolved_at(Span::mixed_site())=> #(#attrs)* #deferred);
    }
    if let Expr::Try(expr) = expr {
        return binding_result(expr, path, storage);
    }
    success_tokens(&quote!(#expr), path, storage)
}

/// Emit a tail workflow conversion with the selected construction-storage policy.
fn tail_tokens(
    program: &TokenStream,
    path: &TokenStream,
    storage: Option<&Ident>,
    span: Span,
) -> TokenStream {
    storage.map_or_else(
        || quote_spanned!(span=> #path::Bindable::into_workflow(#program)),
        |storage| {
            quote_spanned!(span=> #path::StoredBindable::into_stored_workflow(#program, #storage))
        },
    )
}

/// A tail bind uses the same typed kernel in branches and at the top level.
fn binding_result(step: &syn::ExprTry, path: &TokenStream, storage: Option<&Ident>) -> TokenStream {
    let program = &step.expr;
    let span = step.question_token.span.resolved_at(Span::mixed_site());
    if is_control_flow(program) {
        let selected = Ident::new("__effect_grouped_program", Span::mixed_site());
        let execute = tail_tokens(&quote!(#selected), path, storage, span);
        bind_tokens(
            &expression(program, path, storage),
            &quote!(#selected),
            &execute,
            path,
            storage,
            span,
        )
    } else {
        tail_tokens(&quote!(#program), path, storage, span)
    }
}

/// Lower a callback's owned inputs through a one-shot body rather than cloning captures.
/// The callback itself remains reusable; each invocation returns a fresh execution description.
pub fn expand_once(statements: &[Stmt]) -> syn::Result<TokenStream> {
    Ok(expand_once_with_path(statements, &effect_crate_path()?))
}

/// Lower an owned callback through the supplied hygienic Effect path.
pub fn expand_once_with_path(statements: &[Stmt], path: &TokenStream) -> TokenStream {
    if let Err(error) = validate_typed_workflow(statements) {
        return error.into_compile_error();
    }
    let private = quote!(#path::__private);
    let body = lower(statements, &private, None);
    quote!(#private::once(move || { #body }))
}
