//! Named callback blocks over existing Effect constructors and typed operators.
//! Fields are evaluated once in source order. Bodies retain their owning language,
//! reusable/once captures and error channels; no runtime or provider is selected here.

use crate::domain_expand::{BodyCategory, Fields};
use proc_macro2::{Ident, Span, TokenStream};
use quote::quote;
use syn::ext::IdentExt;
use syn::parse::{Parse, ParseStream};
use syn::parse_quote;
use syn::{Expr, Token};

/// Optional leading mode followed by ordered fields; a mode requires its semicolon.
/// This leaves ordinary Rust identifiers unambiguous in existing body macros.
pub struct Input {
    /// Explicit mode, such as once, contextual, pure, modify or merge.
    pub(crate) mode: Option<Ident>,
    /// Source-ordered role expressions and metadata.
    pub(crate) fields: Fields,
}
impl Parse for Input {
    /// Recognize only an identifier followed immediately by a semicolon as a mode.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let fork = input.fork();
        let mode = if fork.call(Ident::parse_any).is_ok() && fork.peek(Token![;]) {
            let mode = input.call(Ident::parse_any)?;
            input.parse::<Token![;]>()?;
            Some(mode)
        } else {
            None
        };
        Ok(Self {
            mode,
            fields: input.parse()?,
        })
    }
}
impl Input {
    /// Validate an owner's finite modes at the original keyword span.
    pub(crate) fn mode(&self, allowed: &[&str], default: &str) -> syn::Result<String> {
        let Some(mode) = &self.mode else {
            return Ok(default.into());
        };
        let name = mode.to_string();
        if allowed.contains(&name.as_str()) {
            Ok(name)
        } else {
            Err(syn::Error::new(
                mode.span(),
                format!("unsupported mode: {name}"),
            ))
        }
    }
}
/// A continuation factory returns an existing Effect description. Its ordinary
/// Rust body runs after the source succeeds, with the native reusable Fn contract.
/// Passing the factory directly preserves owned captures and adds no execution scope.
pub fn continuation(mut fields: Fields) -> syn::Result<TokenStream> {
    let path = crate::expand::effect_crate_path()?;
    let program = fields.take("program")?;
    let body = fields.role("body", 1, BodyCategory::Native)?;
    if fields.contains("storage") {
        let storage = fields.take("storage")?;
        return fields.finish_inferred(
            quote!(A, B, E, R, F),
            &[("storage", quote!(&#path::EffectConstruction<R,E>)), ("program", quote!(#path::Effect<A,E,R>)), ("body", quote!(F))],
            quote!(#path::Effect<B,E,R>),
            quote!(A:Send+'static,B:Send+'static,E:Send+'static,R:Send+Sync+'static,F:Fn(A)->#path::Effect<B,E,R>+Send+Sync+'static),
            quote!((#program).flat_map_with_storage(#storage,#body)),
        );
    }
    fields.finish_inferred(
        quote!(A, B, E, R, F),
        &[
            ("program", quote!(#path::Effect<A, E, R>)),
            ("body", quote!(F)),
        ],
        quote!(#path::Effect<B, E, R>),
        quote!(A: Send + 'static, B: Send + 'static, E: Send + 'static,
            R: Send + Sync + 'static, F: Fn(A) -> #path::Effect<B, E, R> + Send + Sync + 'static),
        quote!((#program).flat_map(#body)),
    )
}

/// Select the existing native interpreter entry without changing its terminal type.
pub fn interpret(mode: &Ident, mut fields: Fields) -> syn::Result<TokenStream> {
    let environment = fields.take("environment")?;
    if *mode == "run_in_context" || *mode == "run_cancellable_in_context" {
        let context = fields.transform("context", |expr, _| Ok(quote!(&(#expr))))?;
        let program = fields.take("program")?;
        let method = if *mode == "run_in_context" {
            quote!(run)
        } else {
            quote!(run_cancellable)
        };
        return fields.finish(quote!(#context.#method(#program, #environment)));
    }
    let program = fields.transform("program", |expr, _| Ok(quote!(&(#expr))))?;
    let method = Ident::new(&mode.to_string(), Span::mixed_site());
    let output = if matches!(
        mode.to_string().as_str(),
        "run_with_frames" | "run_cancellable_with_frames"
    ) {
        let frames = fields.take("frames")?;
        quote!(#program.#method(#environment, #frames))
    } else {
        quote!(#program.#method(#environment))
    };
    fields.finish(output)
}

/// Describe a wait on the clock selected by the existing Effect environment.
pub fn sleep(mut fields: Fields) -> syn::Result<TokenStream> {
    let path = crate::expand::effect_crate_path()?;
    let duration = fields.take("duration")?;
    let storage = fields.take("storage")?;
    fields.finish_inferred(
        quote!(E, R),
        &[
            ("storage", quote!(&#path::EffectConstruction<R,E>)),
            ("duration", quote!(::std::time::Duration)),
        ],
        quote!(#path::Effect<(),E,R>),
        quote!(E:Send+'static,R:#path::HasClock+Send+Sync+'static),
        quote!(#path::Effect::sleep_with_storage(#storage,#duration)),
    )
}

/// Lower typed expected-error observation using the selected program fields.
pub fn either(mut fields: Fields) -> syn::Result<TokenStream> {
    let program = fields.take("program")?;
    if fields.contains("storage") {
        let storage = fields.take("storage")?;
        return fields.finish(quote!((#program).either_with_storage(#storage)));
    }
    fields.finish(quote!((#program).either()))
}

/// Construct a lazy log operation with explicit event and environment selections.
pub fn log(mut fields: Fields) -> syn::Result<TokenStream> {
    let path = crate::expand::effect_crate_path()?;
    let level = fields.take("level")?;
    let message = fields.take("message")?;
    fields.finish(quote!(#path::Effect::log(#level, #message)))
}

/// Construct a console write using the selected stream and value fields.
pub fn console_write(mut fields: Fields) -> syn::Result<TokenStream> {
    let path = crate::expand::effect_crate_path()?;
    let channel = fields.take("channel")?;
    let message = fields.take("message")?;
    fields.finish(quote!(#path::Effect::console_write(#channel, #message)))
}

/// Dispatch named ordinary interpreter primitives using validated ordered fields.
pub fn named_primitive(mode: &Ident, mut fields: Fields) -> syn::Result<TokenStream> {
    let path = crate::expand::effect_crate_path()?;
    if *mode == "clock_now" {
        let storage = fields.take("storage")?;
        return fields.finish(quote!(#path::Effect::clock_now(#storage)));
    }
    if *mode == "construction" && fields.contains("pool") {
        let pool = fields.take("pool")?;
        let capacity = fields.role("on_capacity", 1, BodyCategory::Native)?;
        return fields.finish_inferred(
            quote!(R,E),
            &[("pool",quote!(&#path::memory::FramePool<'static>)),("on_capacity",quote!(fn(#path::memory::MemoryError)->E))],
            quote!(::core::result::Result<#path::EffectConstruction<R,E>,#path::memory::MemoryError>),
            quote!(),
            quote!(#path::EffectConstruction::from_pool(#pool,#capacity)),
        );
    }
    if *mode == "construction" {
        let environment = fields.take("environment")?;
        let select = fields.role("select", 1, BodyCategory::Native)?;
        let capacity = fields.role("on_capacity", 1, BodyCategory::Native)?;
        return fields.finish_inferred(
            quote!(R,E,F),
            &[("environment",quote!(&R)),("select",quote!(F)),("on_capacity",quote!(fn(#path::memory::MemoryError)->E))],
            quote!(::core::result::Result<#path::EffectConstruction<R,E>,#path::memory::MemoryError>),
            quote!(F:for<'a>FnOnce(&'a R)->&'a #path::memory::FramePool<'static>),
            quote!(#path::EffectConstruction::from_environment(#environment,#select,#capacity)),
        );
    }
    if *mode == "retain_construction" {
        let storage = fields.take("storage")?;
        return fields.finish(quote!((#storage).retain_effect()));
    }
    if *mode == "from_exit_once" {
        let exit = fields.take("exit")?;
        if fields.contains("storage") {
            let storage = fields.take("storage")?;
            return fields
                .finish(quote!(#path::Effect::from_exit_once_with_storage(#storage,#exit)));
        }
        return fields.finish(quote!(#path::Effect::from_exit_once(#exit)));
    }
    let method = match mode.to_string().as_str() {
        "bind_in_context" => Some(("context", "bind", Some("program"))),
        "queue_take" => Some(("queue", "take", None)),
        "queue_offer" => Some(("queue", "offer", Some("value"))),
        "queue_offer_with" => Some(("queue", "offer_with", Some("factory"))),
        "queue_shutdown" => Some(("queue", "shutdown", Some("mode"))),
        "watch_read" => Some(("source", "read", None)),
        "watch_set" => Some(("source", "set", Some("value"))),
        "watch_subscribe" => Some(("source", "subscribe", None)),
        "watch_shutdown" => Some(("source", "shutdown", Some("mode"))),
        "subscription_pull_chunk" => Some(("source", "pull_chunk", None)),
        "subscription_unsubscribe" => Some(("source", "unsubscribe", None)),
        _ => None,
    };
    if let Some((source, method, argument)) = method {
        let source = fields.transform(source, |value, _| Ok(quote!(&(#value))))?;
        let argument = argument.map(|name| fields.take(name)).transpose()?;
        let method = Ident::new(method, Span::mixed_site());
        return fields.finish(quote!((#source).#method(#argument)));
    }
    if *mode == "wall_now" {
        return fields.finish(quote!(#path::Effect::wall_now()));
    }
    if *mode == "deferred_complete" || *mode == "deferred_await_shared" {
        let source = fields.transform("source", |value, _| Ok(quote!(&(#value))))?;
        if *mode == "deferred_complete" {
            let outcome = fields.take("outcome")?;
            return fields.finish(quote!((#source).complete(#outcome)));
        }
        return fields.finish(quote!((#source).await_shared()));
    }
    if *mode == "trace_context" {
        return fields.finish(quote!(#path::Effect::trace_context()));
    }
    let program = fields.take("program")?;
    if *mode == "with_trace_context" {
        let context = fields.take("context")?;
        return fields.finish(quote!((#program).with_trace_context(#context)));
    }
    let select = fields.role("select", 1, BodyCategory::Native)?;
    fields.finish_inferred(
        quote!(A, E, R, F),
        &[
            ("program", quote!(#path::Effect<A, E, R>)),
            ("select", quote!(F)),
        ],
        quote!(#path::Effect<A, E, R>),
        quote!(A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static,
            F: Fn(&R) -> ::std::sync::Arc<dyn #path::PollInstrumentation> + Send + Sync + 'static),
        quote!((#program).with_poll_instrumentation(#select)),
    )
}

/// Construct an existing typed Effect lazily for every execution.
pub fn defer(mut fields: Fields) -> syn::Result<TokenStream> {
    let path = crate::expand::effect_crate_path()?;
    let body = fields.role("body", 0, BodyCategory::Native)?;
    fields.finish_inferred(
        quote!(A, E, R, F),
        &[("body", quote!(F))],
        quote!(#path::Effect<A, E, R>),
        quote!(A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static,
            F: Fn() -> #path::Effect<A, E, R> + Send + Sync + 'static),
        quote!(#path::Effect::defer(#body)),
    )
}

/// Retain native lazy guard and body factories without inserting another loop owner.
pub fn while_loop(mut fields: Fields) -> syn::Result<TokenStream> {
    let path = crate::expand::effect_crate_path()?;
    let guard = fields.role("guard", 0, BodyCategory::Native)?;
    let body = fields.role("body", 0, BodyCategory::Native)?;
    fields.finish_inferred(
        quote!(E, R, F, G),
        &[("guard", quote!(F)), ("body", quote!(G))],
        quote!(#path::Effect<(), E, R>),
        quote!(E: Send + 'static, R: Send + Sync + 'static,
            F: Fn() -> bool + Send + Sync + 'static,
            G: Fn() -> #path::Effect<(), E, R> + Send + Sync + 'static),
        quote!(#path::Effect::while_loop(#guard, #body)),
    )
}

/// Lower a deferred reusable body description or reuse an explicitly typed program.
pub fn program(fields: &mut Fields, name: &str) -> syn::Result<TokenStream> {
    fields.transform(name, |expr, inline| {
        if !inline {
            return Ok(quote!(#expr));
        }
        let Expr::Block(block) = expr else {
            return Err(syn::Error::new_spanned(expr, "Effect body must be braced"));
        };
        crate::expand::expand(&block.block.stmts)
    })
}
/// Select exactly one program expression or zero-input Effect body.
pub fn body(fields: &mut Fields) -> syn::Result<TokenStream> {
    match (fields.contains("program"), fields.contains("body")) {
        (true, false) => fields.take("program"),
        (false, true) => program(fields, "body"),
        _ => Err(syn::Error::new(
            Span::call_site(),
            "specify exactly one of program or body",
        )),
    }
}
/// Evaluate a fresh expected error when the leaf is executed.
pub fn fail(mut fields: Fields) -> syn::Result<TokenStream> {
    let path = crate::expand::effect_crate_path()?;
    if fields.contains("pool") {
        let pool = fields.take("pool")?;
        let error = fields.take("error")?;
        let mapper = fields.role("on_capacity", 1, BodyCategory::Native)?;
        return fields.finish_inferred(
            quote!(A, E, R),
            &[
                ("pool", quote!(&#path::memory::FramePool<'static>)),
                ("error", quote!(#path::memory::MemoryError)),
                ("on_capacity", quote!(fn(#path::memory::MemoryError)->E)),
            ],
            quote!(#path::Effect<A,E,R>),
            quote!(A:Send+'static,E:Send+'static,R:Send+Sync+'static),
            quote!(#path::Effect::construction_refused_from_pool(#pool,#error,#mapper)),
        );
    }
    let error = fields.transform("error", |expr, _| Ok(quote!(move || #expr)))?;
    if fields.contains("storage") {
        let storage = fields.take("storage")?;
        return fields.finish_inferred(
            quote!(A, E, R, F),
            &[
                ("storage", quote!(&#path::EffectConstruction<R,E>)),
                ("error", quote!(F)),
            ],
            quote!(#path::Effect<A,E,R>),
            quote!(A:Send+'static,E:Send+'static,R:Send+Sync+'static,F:Fn()->E+Send+Sync+'static),
            quote!(#path::Effect::fail_with_storage(#storage,#error)),
        );
    }
    fields.finish(quote!(#path::Effect::fail_with(#error)))
}

/// Lift an already evaluated native Result with the selected ownership contract.
pub fn from_result(input: Input) -> syn::Result<TokenStream> {
    let once = input.mode(&["once"], "reusable")? == "once";
    let mut fields = input.fields;
    let path = crate::expand::effect_crate_path()?;
    let result = fields.take("result")?;
    if fields.contains("storage") {
        let storage = fields.take("storage")?;
        if !fields.contains("on_error") {
            let lift = if once {
                quote!(from_result_once_with_storage)
            } else {
                quote!(from_result_with_storage)
            };
            return fields.finish(quote!(#path::Effect::#lift(#storage,#result)));
        }
        let map = fields.role("on_error", 1, BodyCategory::Native)?;
        let (bounds, call) = if once {
            (
                quote!(A:Send+'static,X:Send+'static,F:FnOnce(X)->E+Send+'static),
                quote!(#path::Effect::try_sync_once_with_storage(#storage,move||#result,#map)),
            )
        } else {
            (
                quote!(A:Clone+Send+Sync+'static,X:Clone+Send+Sync+'static,F:Fn(X)->E+Send+Sync+'static),
                quote!(#path::Effect::try_sync_with_storage(#storage,move||(#result).clone(),#map)),
            )
        };
        return fields.finish_inferred(
            quote!(A, E, R, X, F),
            &[
                ("storage", quote!(&#path::EffectConstruction<R,E>)),
                ("result", quote!(::core::result::Result<A,X>)),
                ("on_error", quote!(F)),
            ],
            quote!(#path::Effect<A,E,R>),
            quote!(E:Send+'static,R:Send+Sync+'static,#bounds),
            call,
        );
    }
    if !fields.contains("on_error") {
        let lift = if once {
            quote!(from_result_once)
        } else {
            quote!(from_result)
        };
        return fields.finish(quote!(#path::Effect::#lift(#result)));
    }
    let map = fields.role("on_error", 1, BodyCategory::Native)?;
    let (source_bound, map_bound, output) = if once {
        (
            quote!(A: Send + 'static, X: Send + 'static),
            quote!(F: FnOnce(X) -> E + Send + 'static),
            quote!(#path::Effect::try_sync_once(move || #result, #map)),
        )
    } else {
        (
            quote!(A: Clone + Send + Sync + 'static, X: Clone + Send + Sync + 'static),
            quote!(F: Fn(X) -> E + Send + Sync + 'static),
            quote!(#path::Effect::from_result(#result).map_error(#map)),
        )
    };
    fields.finish_inferred(
        quote!(A, E, R, X, F),
        &[
            ("result", quote!(::core::result::Result<A, X>)),
            ("on_error", quote!(F)),
        ],
        quote!(#path::Effect<A, E, R>),
        quote!(#source_bound, #map_bound, E: Send + 'static, R: Send + Sync + 'static),
        output,
    )
}

/// Native leaf lowering: `body` returns a value, Result, or one native Future.
/// Reusable factories are the default; once forms move owned captures without cloning.
pub fn leaf(name: &str, input: Input) -> syn::Result<TokenStream> {
    if crate::prepared_future_expand::is_prepared_operation(&input) {
        return crate::prepared_future_expand::operation(
            name,
            input,
            &crate::expand::effect_crate_path()?,
        );
    }
    let mode = input.mode(
        &[
            "once",
            "exit_once",
            "with_env",
            "with_context",
            "once_with_context",
            "exit_with_context",
            "prepared",
            "exit_mapper_admit",
            "exit_mapper_map",
        ],
        "reusable",
    )?;
    let fields = input.fields;
    let path = crate::expand::effect_crate_path()?;
    // Raw affine controls compose native adapters without introducing another
    // interpreter operation or changing the already-admitted cleanup owner.
    if mode == "exit_mapper_admit" || mode == "exit_mapper_map" {
        return exit_mapper_leaf(name, &mode, fields, &path);
    }
    let fallible = name.starts_with("effect_try_");
    let kind = name
        .trim_start_matches("effect_")
        .trim_start_matches("try_");
    if kind == "sync" && matches!(mode.as_str(), "reusable" | "once") && fields.contains("storage")
    {
        return stored_sync_leaf(&mode, fallible, fields, &path);
    }
    if kind == "future" && mode == "with_env" && fields.contains("storage") {
        return stored_environment_future_leaf(fallible, fields, &path);
    }
    if kind == "future"
        && matches!(mode.as_str(), "reusable" | "once")
        && fields.contains("storage")
    {
        return stored_future_leaf(&mode, fallible, fields, &path);
    }
    let stored_job = match (kind, mode.as_str()) {
        ("blocking", "reusable") => Some((
            quote!(try_blocking_with_storage),
            quote!(HasBlockingExecutor),
        )),
        ("blocking", "once") => Some((
            quote!(try_blocking_once_with_storage),
            quote!(HasBlockingExecutor),
        )),
        ("cpu", "once") => Some((quote!(try_cpu_once_with_storage), quote!(HasCpuExecutor))),
        _ => None,
    };
    if let Some((method, capability)) =
        stored_job.filter(|_| fallible && fields.contains("storage"))
    {
        return stored_job_leaf(&mode, fields, &path, &method, &capability);
    }
    if kind == "future" && !fallible && mode == "exit_with_context" && fields.contains("storage") {
        return stored_exit_future_leaf(fields, &path);
    }
    if mode == "prepared" {
        return prepared_future_leaf(kind, fallible, fields, &path);
    }
    if mode == "exit_with_context"
        && kind == "future"
        && !fallible
        && fields.contains("on_capacity")
    {
        return prepared_exit_future_leaf(fields, &path);
    }
    ordinary_leaf(kind, &mode, fallible, fields, &path)
}
/// Construct the existing defect channel from one owned, once-evaluated expression.
pub fn defect(input: Input) -> syn::Result<TokenStream> {
    input.mode(&[], "default")?;
    let mut fields = input.fields;
    let value = fields.take("defect")?;
    let path = crate::expand::effect_crate_path()?;
    if fields.contains("storage") {
        let storage = fields.take("storage")?;
        return fields.finish(quote!(#path::Effect::die_with_storage(#storage,#value)));
    }
    fields.finish(quote!(#path::Effect::die(#value)))
}
/// Assemble inert collection descriptions with local `item/items_from` markers.
/// Ordinary control flow is retained; `?` belongs to Rust construction, never Effect execution.
fn collection(fields: &mut Fields) -> syn::Result<TokenStream> {
    fields.transform("items", |expr, inline| {
        use syn::fold::Fold;
        /// Replace only owner-local collection markers, preserving nested Rust closures/items.
        struct Assemble {
            /// Hygienic local receiving descriptions in the written collection order.
            values: Ident,
            /// First malformed owner-local marker, returned after folding the block.
            error: Option<syn::Error>,
        }
        impl Fold for Assemble {
            /// Local markers push/extend descriptions in written order.
            fn fold_stmt(&mut self, stmt: syn::Stmt) -> syn::Stmt {
                if let syn::Stmt::Macro(marker) = &stmt {
                    let method = if marker.mac.path.is_ident("item") {
                        Some(quote!(push))
                    } else if marker.mac.path.is_ident("items_from") {
                        Some(quote!(extend))
                    } else {
                        None
                    };
                    if let Some(method) = method {
                        match syn::parse2::<Expr>(marker.mac.tokens.clone()) {
                            Ok(value) => {
                                let values = &self.values;
                                return parse_quote!(#values.#method(#value););
                            }
                            Err(error) => self.error = Some(error),
                        }
                    } else {
                        self.error =
                            Some(syn::Error::new_spanned(marker, "unknown collection marker"));
                    }
                }
                syn::fold::fold_stmt(self, stmt)
            }
            /// Closures keep their independent Rust grammar and markers.
            fn fold_expr_closure(&mut self, expr: syn::ExprClosure) -> syn::ExprClosure {
                expr
            }
            /// Native async blocks retain their Result/Future boundary.
            fn fold_expr_async(&mut self, expr: syn::ExprAsync) -> syn::ExprAsync {
                expr
            }
            /// Nested items are ordinary Rust.
            fn fold_item(&mut self, item: syn::Item) -> syn::Item {
                item
            }
        }
        if !inline {
            return Ok(quote!(#expr));
        }
        let Expr::Block(block) = expr else {
            return Err(syn::Error::new_spanned(
                expr,
                "items assembly must be braced",
            ));
        };
        let static_items = block
            .block
            .stmts
            .iter()
            .filter(
                |stmt| matches!(stmt, syn::Stmt::Macro(marker) if marker.mac.path.is_ident("item")),
            )
            .count();
        let values = Ident::new("__effect_items", Span::mixed_site());
        let mut lower = Assemble {
            values: values.clone(),
            error: None,
        };
        let block = lower.fold_block(block.block);
        if let Some(error) = lower.error {
            return Err(error);
        }
        let init = if static_items > 0 {
            quote!(::std::vec::Vec::with_capacity(#static_items))
        } else {
            quote!(::std::vec::Vec::new())
        };
        Ok(quote!({let mut #values = #init; #block #values}))
    })
}
/// Lower transforms and policies through existing typed operators, retaining cleanup and cancellation.
pub fn operator(name: &str, input: Input) -> syn::Result<TokenStream> {
    let mode = input.mode(&["once", "shared"], "default")?;
    let mut fields = input.fields;
    let path = crate::expand::effect_crate_path()?;
    let produces = fields.contains("produce");
    let output = match name {
        "effect_map"
        | "effect_map_error"
        | "effect_provide_some"
        | "effect_sandbox"
        | "effect_recover" => {
            return transform_operator(name, &mode, fields, &path);
        }
        "effect_from_option" => {
            return option_operator(&mode, fields, &path);
        }
        "effect_all" | "effect_all_concurrent" => {
            let items = collection(&mut fields)?;
            if name == "effect_all" {
                quote!(#path::Effect::all(#items))
            } else {
                let concurrency = fields.take("concurrency")?;
                {
                    let storage = fields.take("storage")?;
                    let execution = fields.take("execution")?;
                    quote!(#path::Effect::all_concurrent(#storage, #execution, #concurrency, #items))
                }
            }
        }
        "effect_for_each" | "effect_for_each_concurrent" => {
            return iteration_operator(name, &mode, produces, fields, &path);
        }
        _ => {
            let source = body(&mut fields)?;
            match name {
                "effect_timeout" => {
                    let duration = fields.take("duration")?;
                    let timeout = fields.role("on_timeout", 0, BodyCategory::Native)?;
                    {
                        let storage = fields.take("storage")?;
                        let execution = fields.take("execution")?;
                        quote!((#source).timeout(#storage,#execution,#duration, #timeout))
                    }
                }
                "effect_provided" => {
                    let env = fields.take("environment")?;
                    quote!((#source).provide(#env))
                }
                "effect_race" => {
                    let right = fields.take("right")?;
                    {
                        let storage = fields.take("storage")?;
                        let execution = fields.take("execution")?;
                        quote!((#source).race(#storage, #execution, #right))
                    }
                }
                "effect_uninterruptible" => {
                    if fields.contains("storage") {
                        let storage = fields.take("storage")?;
                        quote!((#source).uninterruptible_with_storage(#storage))
                    } else {
                        quote!((#source).uninterruptible())
                    }
                }
                "effect_on_interrupt" => {
                    let finalizer = program(&mut fields, "finalizer")?;
                    quote!((#source).on_interrupt(#finalizer))
                }
                "effect_retry" | "effect_repeat" => {
                    let schedule = fields.take("schedule")?;
                    let method = name.trim_start_matches("effect_");
                    if fields.contains("storage") {
                        let storage = fields.take("storage")?;
                        let method =
                            Ident::new(&format!("{method}_with_storage"), Span::mixed_site());
                        quote!((#source).#method(#storage, #schedule))
                    } else {
                        let method = Ident::new(method, Span::mixed_site());
                        quote!((#source).#method(#schedule))
                    }
                }
                _ => {
                    return Err(syn::Error::new(
                        Span::call_site(),
                        "unknown Effect operator",
                    ));
                }
            }
        }
    };
    validate_operator_mode(name, &mode)?;
    fields.finish(output)
}

/// Emit recovery with explicit construction storage and inferred callback bounds.
fn stored_recovery_operator(
    name: &str,
    mut fields: Fields,
    path: &TokenStream,
    source: &TokenStream,
    callback: &TokenStream,
    role: &str,
) -> syn::Result<TokenStream> {
    let storage = fields.take("storage")?;
    let (bound, call) = if name == "effect_recover" {
        (
            quote!(F:Fn(E)->#path::Effect<A,E,R>+Send+Sync+'static),
            quote!((#source).catch_all_with_storage(#storage,#callback)),
        )
    } else {
        (
            quote!(F:Fn(#path::Defect)->E+Send+Sync+'static),
            quote!((#source).sandbox_with_storage(#storage,#callback)),
        )
    };
    fields.finish_inferred(
        quote!(A, E, R, F),
        &[
            ("storage", quote!(&#path::EffectConstruction<R,E>)),
            ("program", quote!(#path::Effect<A,E,R>)),
            (role, quote!(F)),
        ],
        quote!(#path::Effect<A,E,R>),
        quote!(A:Send+'static,E:Send+'static,R:Send+Sync+'static,#bound),
        call,
    )
}

/// Emit value mapping with explicit storage and inferred input/output types.
fn stored_map_operator(
    name: &str,
    mut fields: Fields,
    path: &TokenStream,
    source: &TokenStream,
    callback: &TokenStream,
    role: &str,
) -> syn::Result<TokenStream> {
    let storage = fields.take("storage")?;
    let mut roles = vec![
        ("storage", quote!(&#path::EffectConstruction<R,E>)),
        ("program", quote!(#path::Effect<A,E,R>)),
        (role, quote!(F)),
    ];
    let (storage_error, returns, bound, call) = if name == "effect_map" {
        (
            quote!(E),
            quote!(#path::Effect<B,E,R>),
            quote!(F:Fn(A)->B+Send+Sync+'static),
            quote!((#source).map_with_storage(#storage,#callback)),
        )
    } else {
        let cleanup = fields.take("cleanup")?;
        roles.push(("cleanup", quote!(&#path::PreparedCleanupConfig<B>)));
        (
            quote!(B),
            quote!(#path::Effect<A,B,R>),
            quote!(F:Fn(E)->B+Send+Sync+'static),
            quote!((#source).map_error_with_storage(#storage,#cleanup,#callback)),
        )
    };
    if let Some(storage_role) = roles.first_mut() {
        storage_role.1 = quote!(&#path::EffectConstruction<R,#storage_error>);
    }
    fields.finish_inferred(
        quote!(A, B, E, R, F),
        &roles,
        returns,
        quote!(A:Send+'static,B:Send+'static,E:Send+'static,R:Send+Sync+'static,#bound),
        call,
    )
}

/// Lower transformation modes using the selected native or Effect callback category.
fn transform_operator(
    name: &str,
    mode: &str,
    mut fields: Fields,
    path: &TokenStream,
) -> syn::Result<TokenStream> {
    let shared_projection = name == "effect_provide_some" && mode == "shared";
    if mode != "default" && !shared_projection {
        return Err(syn::Error::new(
            Span::call_site(),
            "mode does not apply to this operator",
        ));
    }
    let source = fields.take("program")?;
    let (role, method, category) = match name {
        "effect_map" => ("map", quote!(map), BodyCategory::Native),
        "effect_map_error" => ("map", quote!(map_error), BodyCategory::Native),
        "effect_provide_some" if shared_projection => {
            ("project", quote!(provide_some_arc), BodyCategory::Native)
        }
        "effect_provide_some" => ("project", quote!(provide_some), BodyCategory::Native),
        "effect_sandbox" => ("defect", quote!(sandbox), BodyCategory::Native),
        _ => ("recover", quote!(catch_all), BodyCategory::Effect),
    };
    let callback = fields.role(role, 1, category)?;
    if matches!(name, "effect_recover" | "effect_sandbox") && fields.contains("storage") {
        return stored_recovery_operator(name, fields, path, &source, &callback, role);
    }
    if matches!(name, "effect_map" | "effect_map_error") && fields.contains("storage") {
        return stored_map_operator(name, fields, path, &source, &callback, role);
    }
    let (returns, callback_bound, extra_bounds) = match name {
        "effect_map" => (
            quote!(#path::Effect<B, E, R>),
            quote!(F: Fn(A) -> B),
            quote!(B: Send + 'static),
        ),
        "effect_map_error" => (
            quote!(#path::Effect<A, B, R>),
            quote!(F: Fn(E) -> B),
            quote!(B: Send + 'static),
        ),
        "effect_provide_some" => (
            quote!(#path::Effect<A, E, B>),
            if shared_projection {
                quote!(F: Fn(&B) -> ::std::sync::Arc<R>)
            } else {
                quote!(F: Fn(&B) -> R)
            },
            quote!(B: Send + Sync + 'static),
        ),
        "effect_sandbox" => (
            quote!(#path::Effect<A, E, R>),
            quote!(F: Fn(#path::Defect) -> E),
            quote!(),
        ),
        _ => (
            quote!(#path::Effect<A, E, R>),
            quote!(F: Fn(E) -> #path::Effect<A, E, R>),
            quote!(),
        ),
    };
    let generics = if matches!(name, "effect_sandbox" | "effect_recover") {
        quote!(A, E, R, F)
    } else {
        quote!(A, E, R, B, F)
    };
    fields.finish_inferred(
        generics,
        &[
            ("program", quote!(#path::Effect<A, E, R>)),
            (role, quote!(F)),
        ],
        returns,
        quote!(A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static,
            #callback_bound + Send + Sync + 'static, #extra_bounds),
        quote!((#source).#method(#callback)),
    )
}

/// Lower optional-value operations and their selected missing-value behavior.
fn option_operator(mode: &str, mut fields: Fields, path: &TokenStream) -> syn::Result<TokenStream> {
    let missing = fields.role("missing", 0, BodyCategory::Native)?;
    if fields.contains("storage") && !fields.inline("value") {
        let storage = fields.take("storage")?;
        let value = fields.take("value")?;
        let method = if mode == "once" {
            quote!(from_option_once_with_storage)
        } else {
            quote!(from_option_with_storage)
        };
        return fields.finish(quote!(#path::Effect::#method(#storage,#value,#missing)));
    }
    let output = if fields.inline("value") {
        if mode == "once" {
            return Err(syn::Error::new(
                Span::call_site(),
                "once option requires value",
            ));
        }
        let value = fields.role("value", 0, BodyCategory::Native)?;
        quote!(#path::Effect::try_sync(move || (#value)().ok_or_else(&#missing), ::core::convert::identity))
    } else {
        let value = fields.take("value")?;
        let method = if mode == "once" {
            quote!(from_option_once)
        } else {
            quote!(from_option)
        };
        quote!(#path::Effect::#method(#value, #missing))
    };
    validate_operator_mode("effect_from_option", mode)?;
    fields.finish(output)
}

/// Reject operator modes unsupported by the selected macro.
fn validate_operator_mode(name: &str, mode: &str) -> syn::Result<()> {
    let allowed = match name {
        "effect_from_option" => mode == "default" || mode == "once",
        "effect_for_each_concurrent" => mode == "default" || mode == "shared",
        _ => mode == "default",
    };
    if !allowed {
        return Err(syn::Error::new(
            Span::call_site(),
            "mode does not apply to this operator",
        ));
    }
    Ok(())
}

/// Lower collection iteration with explicit callback and execution selections.
fn iteration_operator(
    name: &str,
    mode: &str,
    produces: bool,
    mut fields: Fields,
    path: &TokenStream,
) -> syn::Result<TokenStream> {
    let callback = fields.role(
        "body",
        1,
        if name == "effect_for_each_concurrent" {
            BodyCategory::EffectFactory
        } else {
            BodyCategory::Effect
        },
    )?;
    let output = if name == "effect_for_each" {
        if fields.contains("produce") {
            let values = fields.role("produce", 0, BodyCategory::Native)?;
            quote!(#path::Effect::for_each_sequential(#values, #callback))
        } else {
            let values = fields.take("values")?;
            quote!(#path::Effect::for_each(#values, #callback))
        }
    } else {
        let values = fields.take("values")?;
        let concurrency = fields.take("concurrency")?;
        let method = if mode == "shared" {
            quote!(for_each_concurrent_shared)
        } else {
            quote!(for_each_concurrent)
        };
        {
            let storage = fields.take("storage")?;
            let execution = fields.take("execution")?;
            quote!(#path::Effect::#method(#storage, #execution, #concurrency, #values, #callback))
        }
    };
    validate_operator_mode(name, mode)?;
    finish_iteration_operator(name, mode, produces, fields, path, output)
}

/// Attach inferred collection and callback bounds to the generated iteration operation.
fn finish_iteration_operator(
    name: &str,
    mode: &str,
    produces: bool,
    fields: Fields,
    path: &TokenStream,
    output: TokenStream,
) -> syn::Result<TokenStream> {
    if name == "effect_for_each_concurrent" {
        let values = if mode == "shared" {
            quote!(::std::sync::Arc<[T]>)
        } else {
            quote!(V)
        };
        let (generics, owner_bound) = if mode == "shared" {
            (quote!(A, E, R, T, F), quote!())
        } else {
            (
                quote!(A, E, R, T, F, V),
                quote!(V: AsRef<[T]> + Send + Sync + 'static,),
            )
        };
        return fields.finish_inferred(
            generics,
            &[("concurrency", quote!(::core::num::NonZeroUsize)), ("values", values), ("body", quote!(F)), ("storage",quote!(&#path::EffectConstruction<R,E>)), ("execution",quote!(&#path::PreparedScopedExecution<E>))],
            quote!(#path::Effect<::std::vec::Vec<A>, E, R>),
            quote!(A: Send + 'static, E: Send + 'static, R: #path::HasTaskSpawner + Send + Sync + 'static,
                T: Send + Sync + 'static, #owner_bound
                F: Fn(&T) -> #path::Effect<A, E, R> + Send + Sync + 'static), output,
        );
    }
    if name == "effect_for_each" {
        if produces {
            return fields.finish_inferred(
                quote!(E, R, Items, F, G),
                &[("produce", quote!(F)), ("body", quote!(G))],
                quote!(#path::Effect<(), E, R>),
                quote!(E: Send + 'static, R: Send + Sync + 'static,
                    Items: IntoIterator + 'static, Items::Item: Send + 'static,
                    Items::IntoIter: Send + 'static, F: Fn() -> Items + Send + Sync + 'static,
                    G: Fn(Items::Item) -> #path::Effect<(), E, R> + Send + Sync + 'static),
                output,
            );
        }
        return fields.finish_inferred(
            quote!(A, E, R, T, F),
            &[("values", quote!(::std::vec::Vec<T>)), ("body", quote!(F))],
            quote!(#path::Effect<::std::vec::Vec<A>, E, R>),
            quote!(A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static,
                T: Clone + Send + Sync + 'static,
                F: Fn(T) -> #path::Effect<A, E, R> + Send + Sync + 'static),
            output,
        );
    }
    fields.finish(output)
}

/// Lower a leaf callback that maps directly to an Exit outcome.
fn exit_mapper_leaf(
    name: &str,
    mode: &str,
    mut fields: Fields,
    path: &TokenStream,
) -> syn::Result<TokenStream> {
    if name != "effect_future" {
        return Err(syn::Error::new(
            Span::call_site(),
            "exit mapper controls require effect_future",
        ));
    }
    if mode == "exit_mapper_admit" {
        let cleanup = fields.take("cleanup")?;
        return fields.finish_inferred(
            quote!(E),
            &[("cleanup", quote!(&#path::PreparedCleanupConfig<E>))],
            quote!(::core::result::Result<#path::PreparedExitMapper<E>,#path::memory::MemoryError>),
            quote!(E:Send+'static),
            quote!(#path::PreparedExitMapper::admit(#cleanup)),
        );
    }
    let mapper = fields.take("mapper")?;
    let outcome = fields.take("outcome")?;
    let transform = fields.role("on_error", 1, BodyCategory::Native)?;
    fields.finish_inferred(
        quote!(A, E1, E2, F),
        &[
            ("mapper", quote!(#path::PreparedExitMapper<E2>)),
            ("outcome", quote!(#path::Exit<A,E1>)),
            ("on_error", quote!(F)),
        ],
        quote!(#path::Exit<A,E2>),
        quote!(E2:Send+'static,F:FnMut(E1)->E2),
        quote!((#mapper).map(#outcome,#transform)),
    )
}

/// Emit synchronous leaf construction using explicit Effect storage.
fn stored_sync_leaf(
    mode: &str,
    fallible: bool,
    mut fields: Fields,
    path: &TokenStream,
) -> syn::Result<TokenStream> {
    let storage = fields.take("storage")?;
    let callback = fields.role("body", 0, BodyCategory::Native)?;
    let once = mode == "once";
    let callable = if once { quote!(FnOnce) } else { quote!(Fn) };
    let shared = if once { quote!() } else { quote!(+Sync) };
    let mut generics = vec![quote!(A), quote!(E), quote!(R), quote!(F)];
    let mut types = vec![
        ("storage", quote!(&#path::EffectConstruction<R,E>)),
        ("body", quote!(F)),
    ];
    let mut bounds = vec![quote!(A:Send+'static,E:Send+'static,R:Send+Sync+'static)];
    let output = if fallible {
        let explicit = fields.contains("on_error");
        let raw = if explicit { quote!(X) } else { quote!(E) };
        let mapper = if explicit {
            generics.extend([quote!(X), quote!(M)]);
            types.push(("on_error", quote!(M)));
            bounds.push(quote!(M:#callable(X)->E+Send #shared+'static));
            fields.role("on_error", 1, BodyCategory::Native)?
        } else {
            quote!(::core::convert::identity)
        };
        bounds.push(quote!(F:#callable()->::core::result::Result<A,#raw>+Send #shared+'static));
        if once {
            quote!(#path::Effect::try_sync_once_with_storage(#storage,#callback,#mapper))
        } else {
            quote!(#path::Effect::try_sync_with_storage(#storage,#callback,#mapper))
        }
    } else {
        bounds.push(quote!(F:#callable()->A+Send #shared+'static));
        if once {
            quote!(#path::Effect::sync_once_with_storage(#storage,#callback))
        } else {
            quote!(#path::Effect::sync_with_storage(#storage,#callback))
        }
    };
    fields.finish_inferred(
        quote!(#(#generics),*),
        &types,
        quote!(#path::Effect<A,E,R>),
        quote!(#(#bounds),*),
        output,
    )
}

/// Emit an environment-aware future leaf using explicit storage.
fn stored_environment_future_leaf(
    fallible: bool,
    mut fields: Fields,
    path: &TokenStream,
) -> syn::Result<TokenStream> {
    let storage = fields.take("storage")?;
    let callback = fields.role("body", 2, BodyCategory::Native)?;
    let mut generics = vec![quote!(A), quote!(E), quote!(R), quote!(F), quote!(P)];
    let mut types = vec![
        ("storage", quote!(&#path::EffectConstruction<R,E>)),
        ("body", quote!(F)),
    ];
    let mut bounds = vec![
        quote!(A:Send+'static,E:Send+'static,R:Send+Sync+'static,F:Fn(::std::sync::Arc<R>,#path::Cancellation)->P+Send+Sync+'static),
    ];
    let output = if fallible {
        let explicit = fields.contains("on_error");
        let raw = if explicit { quote!(X) } else { quote!(E) };
        let mapper = if explicit {
            generics.extend([quote!(X), quote!(M)]);
            types.push(("on_error", quote!(M)));
            bounds.push(quote!(X:Send+'static,M:Fn(X)->E+Send+Sync+'static));
            fields.role("on_error", 1, BodyCategory::Native)?
        } else {
            quote!(::core::convert::identity)
        };
        bounds.push(
            quote!(P: ::core::future::Future<Output=::core::result::Result<A,#raw>>+Send+'static),
        );
        quote!(#path::Effect::try_future_with_env_with_storage(#storage,#callback,#mapper))
    } else {
        bounds.push(quote!(P: ::core::future::Future<Output=A>+Send+'static));
        quote!(#path::Effect::from_future_with_env_with_storage(#storage,#callback))
    };
    fields.finish_inferred(
        quote!(#(#generics),*),
        &types,
        quote!(#path::Effect<A,E,R>),
        quote!(#(#bounds),*),
        output,
    )
}

/// Emit a future leaf using explicit storage and selected failure mapping.
fn stored_future_leaf(
    mode: &str,
    fallible: bool,
    mut fields: Fields,
    path: &TokenStream,
) -> syn::Result<TokenStream> {
    let once = mode == "once";
    let callable = if once { quote!(FnOnce) } else { quote!(Fn) };
    let shared = if once { quote!() } else { quote!(+Sync) };
    let storage = fields.take("storage")?;
    let callback = fields.role("body", 1, BodyCategory::Native)?;
    let mut generics = vec![quote!(A), quote!(E), quote!(R), quote!(F), quote!(P)];
    let mut types = vec![
        ("storage", quote!(&#path::EffectConstruction<R,E>)),
        ("body", quote!(F)),
    ];
    let mut bounds = vec![
        quote!(A:Send+'static,E:Send+'static,R:Send+Sync+'static,F:#callable(#path::Cancellation)->P+Send #shared+'static),
    ];
    let output = if fallible {
        let explicit = fields.contains("on_error");
        let raw = if explicit { quote!(X) } else { quote!(E) };
        let mapper = if explicit {
            generics.extend([quote!(X), quote!(M)]);
            types.push(("on_error", quote!(M)));
            bounds.push(quote!(X:Send+'static,M:#callable(X)->E+Send #shared+'static));
            fields.role("on_error", 1, BodyCategory::Native)?
        } else {
            quote!(::core::convert::identity)
        };
        bounds.push(
            quote!(P: ::core::future::Future<Output=::core::result::Result<A,#raw>>+Send+'static),
        );
        if once {
            quote!(#path::Effect::try_future_once_with_storage(#storage,#callback,#mapper))
        } else {
            quote!(#path::Effect::try_future_with_storage(#storage,#callback,#mapper))
        }
    } else {
        bounds.push(quote!(P: ::core::future::Future<Output=A>+Send+'static));
        if once {
            quote!(#path::Effect::from_future_once_with_storage(#storage,#callback))
        } else {
            quote!(#path::Effect::from_future_with_storage(#storage,#callback))
        }
    };
    fields.finish_inferred(
        quote!(#(#generics),*),
        &types,
        quote!(#path::Effect<A,E,R>),
        quote!(#(#bounds),*),
        output,
    )
}

/// Emit CPU or blocking work using explicit storage and provider selections.
fn stored_job_leaf(
    mode: &str,
    mut fields: Fields,
    path: &TokenStream,
    method: &TokenStream,
    capability: &TokenStream,
) -> syn::Result<TokenStream> {
    let once = mode == "once";
    let callable = if once { quote!(FnOnce) } else { quote!(Fn) };
    let shared = if once { quote!() } else { quote!(+ Sync) };
    let storage = fields.take("storage")?;
    let callback = fields.role("body", 1, BodyCategory::Native)?;
    let mut generics = vec![quote!(A), quote!(E), quote!(R), quote!(F)];
    let mut types = vec![
        ("storage", quote!(&#path::EffectConstruction<R, E>)),
        ("body", quote!(F)),
    ];
    let explicit = fields.contains("on_error");
    let error = if explicit { quote!(X) } else { quote!(E) };
    let mut bounds = vec![
        quote!(A: Send + 'static, E: Send + 'static, R: #path::#capability + Send + Sync + 'static),
        quote!(F: #callable(#path::Cancellation) -> ::core::result::Result<A, #error> + Send #shared + 'static),
    ];
    let mapper = if explicit {
        generics.extend([quote!(X), quote!(M)]);
        types.push(("on_error", quote!(M)));
        bounds.push(quote!(M: #callable(X) -> E + Send #shared + 'static));
        fields.role("on_error", 1, BodyCategory::Native)?
    } else {
        quote!(::core::convert::identity)
    };
    let output = quote!(#path::Effect::#method(#storage, #callback, #mapper));
    fields.finish_inferred(
        quote!(#(#generics),*),
        &types,
        quote!(#path::Effect<A, E, R>),
        quote!(#(#bounds),*),
        output,
    )
}

/// Emit a stored future whose callback supplies its Exit directly.
fn stored_exit_future_leaf(mut fields: Fields, path: &TokenStream) -> syn::Result<TokenStream> {
    let storage = fields.take("storage")?;
    let callback = fields.role("body", 2, BodyCategory::Native)?;
    fields.finish_inferred(quote!(A,E,R,F,P),
        &[("storage",quote!(&#path::EffectConstruction<R,E>)),("body",quote!(F))],
        quote!(#path::Effect<A,E,R>),
        quote!(A:Send+'static,E:Send+'static,R:Send+Sync+'static,F:Fn(::std::sync::Arc<R>,#path::NativeContext)->P+Send+Sync+'static,P: ::core::future::Future<Output=#path::Exit<A,E>>+Send+'static),
        quote!(#path::Effect::from_exit_future_with_context_with_storage(#storage,#callback)))
}

/// Delegate native future callbacks to concrete prepared graph lowering.
fn prepared_future_leaf(
    kind: &str,
    fallible: bool,
    mut fields: Fields,
    path: &TokenStream,
) -> syn::Result<TokenStream> {
    if kind != "future" || fallible {
        return Err(syn::Error::new(
            Span::call_site(),
            "prepared mode currently selects effect_future; use explicit capacity mapping",
        ));
    }
    let callback = fields.role("body", 1, BodyCategory::Native)?;
    let mapper = fields.role("on_capacity", 1, BodyCategory::Native)?;
    fields.finish_inferred(
        quote!(A, E, R, F, Pending, M),
        &[("body", quote!(F)), ("on_capacity", quote!(M))],
        quote!(#path::Effect<A, E, R>),
        quote!(A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static,
            Pending: ::core::future::Future<Output = A> + Send + 'static,
            F: Fn(#path::Cancellation) -> Pending + Send + Sync + 'static,
            M: Fn(#path::memory::MemoryError) -> E + Send + Sync + 'static),
        quote!(#path::Effect::from_prepared_future(#callback, #mapper)),
    )
}

/// Lower a prepared future callback that supplies its Exit directly.
fn prepared_exit_future_leaf(mut fields: Fields, path: &TokenStream) -> syn::Result<TokenStream> {
    let callback = fields.role("body", 2, BodyCategory::Native)?;
    let capacity = fields.role("on_capacity", 1, BodyCategory::Native)?;
    fields.finish_inferred(
        quote!(A, E, R, F, Pending, M),
        &[("body", quote!(F)), ("on_capacity", quote!(M))],
        quote!(#path::Effect<A, E, R>),
        quote!(A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static,
            Pending: ::core::future::Future<Output = #path::Exit<A, E>> + Send + 'static,
            F: Fn(::std::sync::Arc<R>, #path::NativeContext) -> Pending + Send + Sync + 'static,
            M: Fn(#path::memory::MemoryError) -> E + Send + Sync + 'static),
        quote!(#path::Effect::from_prepared_exit_future_with_context(#callback, #capacity)),
    )
}

/// Select the runtime constructor corresponding to a leaf macro and mode.
fn leaf_method(kind: &str, mode: &str, fallible: bool) -> syn::Result<String> {
    let base = if kind == "future" {
        "from_future"
    } else {
        kind
    };
    let base = if fallible {
        format!("try_{kind}")
    } else {
        base.into()
    };
    Ok(match mode {
        "reusable" => base,
        "once" => format!("{base}_once"),
        "exit_once" if kind == "sync" && !fallible => "sync_exit_once".into(),
        "exit_with_context" if kind == "future" && !fallible => {
            "from_exit_future_with_context".into()
        }
        "with_env" if kind == "future" => format!("{base}_with_env"),
        "with_context" if kind == "cpu" || kind == "blocking" => format!("{base}_with_context"),
        "once_with_context" if !fallible && (kind == "cpu" || kind == "blocking") => {
            format!("{base}_once_with_context")
        }
        _ => {
            return Err(syn::Error::new(
                Span::call_site(),
                "mode is not supported by this native constructor",
            ));
        }
    })
}

/// Emit an ordinary Effect leaf with the selected callback, mode and constructor.
fn ordinary_leaf(
    kind: &str,
    mode: &str,
    fallible: bool,
    mut fields: Fields,
    path: &TokenStream,
) -> syn::Result<TokenStream> {
    let method = leaf_method(kind, mode, fallible)?;
    let arity = if kind == "sync" {
        0
    } else if mode == "with_env" || mode.ends_with("with_context") {
        2
    } else {
        1
    };
    let callback = fields.role("body", arity, BodyCategory::Native)?;
    let method = Ident::new(&method, Span::mixed_site());
    let explicit_mapper = fields.contains("on_error");
    let output = if fallible {
        let mapper = if fields.contains("on_error") {
            fields.role("on_error", 1, BodyCategory::Native)?
        } else {
            quote!(::core::convert::identity)
        };
        quote!(#path::Effect::#method(#callback, #mapper))
    } else {
        quote!(#path::Effect::#method(#callback))
    };
    let once = mode.starts_with("once") || mode == "exit_once";
    let callable = if once { quote!(FnOnce) } else { quote!(Fn) };
    let shared = if once { quote!() } else { quote!(+ Sync) };
    let arguments = if kind == "sync" {
        quote!()
    } else if mode == "exit_with_context" {
        quote!(::std::sync::Arc<R>, #path::NativeContext)
    } else if mode == "with_env" {
        quote!(::std::sync::Arc<R>, #path::Cancellation)
    } else if mode.ends_with("with_context") {
        quote!(#path::Cancellation, #path::TraceContext)
    } else {
        quote!(#path::Cancellation)
    };
    let raw_error = if explicit_mapper {
        quote!(X)
    } else {
        quote!(E)
    };
    let value = if mode == "exit_with_context" || mode == "exit_once" {
        quote!(#path::Exit<A, E>)
    } else if fallible {
        quote!(::core::result::Result<A, #raw_error>)
    } else {
        quote!(A)
    };
    let mut generics = vec![quote!(A), quote!(E), quote!(R), quote!(F)];
    let mut bounds = vec![
        quote!(A: Send + 'static),
        quote!(E: Send + 'static),
        quote!(R: Send + Sync + 'static),
    ];
    let mut types = vec![("body", quote!(F))];
    let result = if kind == "future" {
        generics.push(quote!(Pending));
        bounds.push(quote!(Pending: ::core::future::Future<Output = #value> + Send + 'static));
        if fallible {
            bounds.push(quote!(#raw_error: Send + 'static));
        }
        quote!(Pending)
    } else {
        value
    };
    bounds.push(quote!(F: #callable(#arguments) -> #result + Send #shared + 'static));
    if fallible && explicit_mapper {
        generics.extend([quote!(X), quote!(M)]);
        types.push(("on_error", quote!(M)));
        bounds.push(quote!(M: #callable(X) -> E + Send #shared + 'static));
    }
    match kind {
        "cpu" => bounds.push(quote!(R: #path::HasCpuExecutor)),
        "blocking" => bounds.push(quote!(R: #path::HasBlockingExecutor)),
        _ => {}
    }
    fields.finish_inferred(
        quote!(#(#generics),*),
        &types,
        quote!(#path::Effect<A, E, R>),
        quote!(#(#bounds),*),
        output,
    )
}
