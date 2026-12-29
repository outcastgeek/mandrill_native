//! OpenTelemetry convenience lowering onto the existing typed Effect span path.

use proc_macro2::{Span, TokenStream};
use quote::quote;

/// Take an optional `storage` field when supplied by the caller.
fn take_storage(fields: &mut crate::domain_expand::Fields) -> syn::Result<Option<TokenStream>> {
    if fields.contains("storage") {
        Ok(Some(fields.take("storage")?))
    } else {
        Ok(None)
    }
}

/// Expand lifecycle and server-hook modes of `otel!`.
fn expand_lifecycle(
    mode: &str,
    mut fields: crate::domain_expand::Fields,
    path: &TokenStream,
) -> syn::Result<TokenStream> {
    if mode == "close" {
        let storage = take_storage(&mut fields)?;
        let source = fields.transform("source", |value, _| Ok(quote!(&(#value))))?;
        let output = storage.map_or_else(
            || quote!((#source).close()),
            |storage| quote!((#source).close(#storage)),
        );
        return fields.finish(output);
    }
    if mode == "install_request_hooks" {
        let hooks = fields.transform("hooks", |value, _| Ok(quote!(&(#value))))?;
        let server = fields.take("server")?;
        let propagation = fields.take("propagation")?;
        return fields.finish(quote!((#hooks).install(#server, #propagation)));
    }
    if mode == "start" {
        let factories = fields.take("factories")?;
        let shutdown = fields.take("shutdown")?;
        return fields.finish(quote!(#path::OwnedProviders::start(#factories, #shutdown)));
    }
    if mode == "start_prepared" {
        let storage = fields.take("storage")?;
        let prepared = fields.take("prepared")?;
        let shutdown = fields.take("shutdown")?;
        return fields
            .finish(quote!(#path::PreparedOwnedProviders::start(#storage, #prepared, #shutdown)));
    }
    let scope = fields.take("scope")?;
    let factories = fields.take("factories")?;
    let shutdown = fields.take("shutdown")?;
    let on_error = fields.role("on_error", 1, crate::domain_expand::BodyCategory::Native)?;
    fields.finish(
        quote!(#path::OwnedProviders::acquire_with_error(#scope, #factories, #shutdown, #on_error)),
    )
}

/// Expand context, attribute, tag, log, and event signal modes of `otel!`.
fn expand_signal(
    mode: &str,
    mut fields: crate::domain_expand::Fields,
    path: &TokenStream,
) -> syn::Result<TokenStream> {
    if mode == "current_context" {
        let output = take_storage(&mut fields)?.map_or_else(
            || quote!(#path::Otel::current_context()),
            |storage| quote!(#path::Otel::current_context_in(#storage)),
        );
        return fields.finish(output);
    }
    if mode == "envelope" {
        let storage = take_storage(&mut fields)?;
        let context = fields.take("context")?;
        let program = fields.take("program")?;
        let output = storage.map_or_else(
            || quote!(#path::Otel::envelope(#context, #program)),
            |storage| quote!(#path::Otel::envelope_in(#storage, #context, #program)),
        );
        return fields.finish(output);
    }
    if mode == "tag" || mode == "attribute" {
        let storage = take_storage(&mut fields)?;
        let key = fields.take("key")?;
        let value = fields.take("value")?;
        let output = storage.map_or_else(
            || {
                let method = proc_macro2::Ident::new(mode, Span::mixed_site());
                quote!(#path::Otel::#method(#key, #value))
            },
            |storage| {
                let method = proc_macro2::Ident::new(&format!("{mode}_in"), Span::mixed_site());
                quote!(#path::Otel::#method(#storage, #key, #value))
            },
        );
        return fields.finish(output);
    }
    if mode == "log" {
        let storage = take_storage(&mut fields)?;
        let level = fields.take("level")?;
        let message = fields.take("message")?;
        let output = storage.map_or_else(
            || quote!(#path::Otel::log(#level, #message)),
            |storage| quote!(#path::Otel::log_in(#storage, #level, #message)),
        );
        return fields.finish(output);
    }
    if mode == "log_with" {
        let storage = fields.take("storage")?;
        let level = fields.take("level")?;
        let target = fields.take("target")?;
        let event_name = fields.take("event_name")?;
        let attributes = if fields.contains("attributes") {
            fields.take("attributes")?
        } else {
            quote!([] as [#path::KeyValue; 0])
        };
        return fields.finish(
            quote!(#path::Otel::log_with_in(#storage, #level, #target, #event_name, #attributes)),
        );
    }
    if mode == "record_metric" {
        let storage = take_storage(&mut fields)?;
        let sample = fields.take("sample")?;
        let output = storage.map_or_else(
            || quote!(#path::Otel::record_metric(#sample)),
            |storage| quote!(#path::Otel::record_metric_in(#storage, #sample)),
        );
        return fields.finish(output);
    }
    let storage = take_storage(&mut fields)?;
    let name = fields.take("name")?;
    let output = match (storage, fields.contains("attributes")) {
        (Some(storage), true) => {
            let attributes = fields.take("attributes")?;
            quote!(#path::Otel::event_with_in(#storage, #name, #attributes))
        }
        (Some(storage), false) => quote!(#path::Otel::event_in(#storage, #name)),
        (None, true) => {
            let attributes = fields.take("attributes")?;
            quote!(#path::Otel::event_with(#name, #attributes))
        }
        (None, false) => quote!(#path::Otel::event(#name)),
    };
    fields.finish(output)
}

/// Validate D01 fields and lower inline binds using the extension's Effect export.
///
/// Configuration expressions evaluate once in written order. `body { ... }`
/// and `effect: helper()` are mutually exclusive; attributes/links remain typed
/// native vectors and are emitted only when the lazy span executes.
pub fn expand(name: &str, input: TokenStream) -> syn::Result<TokenStream> {
    if name != "otel" {
        return Err(syn::Error::new(
            Span::call_site(),
            "unknown OpenTelemetry macro",
        ));
    }
    let path = crate::extension_support::crate_path("effect-otel")?;
    let input: crate::callback_expand::Input = syn::parse2(input)?;
    let mode = input.mode(
        &[
            "acquire",
            "tag",
            "attribute",
            "event",
            "log",
            "log_with",
            "record_metric",
            "child_span",
            "current_context",
            "envelope",
            "close",
            "install_request_hooks",
            "start",
            "start_prepared",
            "instrumented_span",
        ],
        "span",
    )?;
    let mut fields = input.fields;
    if matches!(
        mode.as_str(),
        "close" | "install_request_hooks" | "start" | "start_prepared" | "acquire"
    ) {
        return expand_lifecycle(&mode, fields, &path);
    }
    if matches!(
        mode.as_str(),
        "current_context" | "envelope" | "tag" | "attribute" | "log" | "log_with" | "record_metric" | "event"
    ) {
        return expand_signal(&mode, fields, &path);
    }
    if mode == "child_span" {
        return child_span(fields, &path);
    }
    let storage = if mode == "instrumented_span" {
        None
    } else {
        take_storage(&mut fields)?
    };
    let name = fields.take("name")?;
    if mode == "instrumented_span" {
        let core = quote!(#path::__private::effect);
        let program = fields.take("program")?;
        let select = fields.role("select", 1, crate::domain_expand::BodyCategory::Native)?;
        return fields.finish_inferred(
            quote!(A, E, R, N, F),
            &[("name", quote!(N)), ("program", quote!(#core::Effect<A, E, R>)), ("select", quote!(F))],
            quote!(#core::Effect<A, E, R>),
            quote!(A: Send + 'static, E: Send + 'static, R: #core::HasTracer + #core::HasClock + Send + Sync + 'static,
                N: Into<::std::sync::Arc<str>>, F: Fn(&R) -> ::std::sync::Arc<dyn #core::PollInstrumentation> + Send + Sync + 'static),
            quote!(#path::__private::tracing_span(#name, #program, #select)),
        );
    }
    span(fields, storage.as_ref(), &name, &path)
}

/// Construct a child sub-span with explicit target, kind, attributes, and body/effect.
fn child_span(
    mut fields: crate::domain_expand::Fields,
    path: &TokenStream,
) -> syn::Result<TokenStream> {
    let storage = fields.take("storage")?;
    let name = fields.take("name")?;
    let target = fields.take("target")?;
    let body = match (fields.contains("body"), fields.contains("effect")) {
        (true, false) => fields.transform("body", |expr, _| {
            let syn::Expr::Block(block) = expr else {
                return Err(syn::Error::new_spanned(expr, "otel child_span body must be braced"));
            };
            crate::extension_support::effect_body(&block.block.stmts, path)
        })?,
        (false, true) => fields.take("effect")?,
        _ => {
            return Err(syn::Error::new(
                Span::call_site(),
                "otel child_span requires exactly one of body or effect",
            ));
        }
    };
    let kind = if fields.contains("kind") {
        fields.take("kind")?
    } else {
        quote!(#path::SpanKind::Internal)
    };
    let attributes = if fields.contains("attributes") {
        fields.take("attributes")?
    } else {
        quote!([] as [#path::KeyValue; 0])
    };
    fields.finish(
        quote!(#path::Otel::child_span_in(#storage, #name, #target, #kind, #attributes, #body)),
    )
}

/// Construct an instrumented span from the selected name, options and body callback.
fn span(
    mut fields: crate::domain_expand::Fields,
    storage: Option<&TokenStream>,
    name: &TokenStream,
    path: &TokenStream,
) -> syn::Result<TokenStream> {
    let body = match (fields.contains("body"), fields.contains("effect")) {
        (true, false) => fields.transform("body", |expr, _| {
            let syn::Expr::Block(block) = expr else {
                return Err(syn::Error::new_spanned(expr, "otel body must be braced"));
            };
            crate::extension_support::effect_body(&block.block.stmts, path)
        })?,
        (false, true) => fields.take("effect")?,
        _ => {
            return Err(syn::Error::new(
                Span::call_site(),
                "otel requires exactly one of body or effect",
            ));
        }
    };
    let kind = if fields.contains("kind") {
        fields.take("kind")?
    } else {
        quote!(#path::SpanKind::Internal)
    };
    if fields.contains("parent") && fields.contains("parent_option") {
        return Err(syn::Error::new(
            Span::call_site(),
            "parent conflicts with parent_option",
        ));
    }
    let parent = if fields.contains("parent_option") {
        fields.take("parent_option")?
    } else if fields.contains("parent") {
        let parent = fields.take("parent")?;
        quote!(::core::option::Option::Some(#parent))
    } else {
        quote!(::core::option::Option::None)
    };
    let attributes = if fields.contains("attributes") {
        fields.take("attributes")?
    } else {
        quote!(::std::vec::Vec::new())
    };
    let links = if fields.contains("links") {
        fields.take("links")?
    } else {
        quote!(::std::vec::Vec::new())
    };
    let output = storage.map_or_else(
        || {
            quote!(#path::Otel::span(#name, #path::SpanOptions { kind: #kind, parent: #parent, attributes: #attributes, links: #links }, #body))
        },
        |storage| {
            quote!(#path::Otel::span_in(#storage, #name, #path::SpanOptions { kind: #kind, parent: #parent, attributes: #attributes, links: #links }, #body))
        },
    );
    fields.finish(output)
}
