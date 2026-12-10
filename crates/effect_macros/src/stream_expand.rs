//! Stable Rust lowering of pull-driven yield bodies; no coroutine feature or producer task.

use proc_macro2::{Ident, Span, TokenStream};
use quote::quote;
use syn::fold::Fold;
use syn::visit::Visit;
use syn::{Expr, Stmt};
use syn::{parse_quote, parse_quote_spanned};

/// Visitor detecting stream operations that may acquire resources in the current lexical scope.
#[derive(Default)]
struct StreamScopeSteps {
    /// Whether a macro-local `?` bind or `yield_from!` appears in this lexical scope.
    found: bool,
}
impl<'ast> Visit<'ast> for StreamScopeSteps {
    /// Record a macro-local `?` bind in the current stream lexical scope.
    fn visit_expr_try(&mut self, _: &'ast syn::ExprTry) {
        self.found = true;
    }
    /// Record an expression-position `yield_from!` in the current stream lexical scope.
    fn visit_expr(&mut self, expr: &'ast Expr) {
        if self.found {
            return;
        }
        if let Expr::Macro(invocation) = expr
            && invocation.mac.path.is_ident("yield_from")
        {
            self.found = true;
            return;
        }
        syn::visit::visit_expr(self, expr);
    }
    /// Record a statement-position `yield_from!` in the current stream lexical scope.
    fn visit_stmt(&mut self, stmt: &'ast Stmt) {
        if self.found {
            return;
        }
        if let Stmt::Macro(marker) = stmt
            && marker.mac.path.is_ident("yield_from")
        {
            self.found = true;
            return;
        }
        syn::visit::visit_stmt(self, stmt);
    }
    /// Keep nested closure bodies outside the current stream lexical scope.
    fn visit_expr_closure(&mut self, _: &'ast syn::ExprClosure) {}
    /// Keep nested async bodies outside the current stream lexical scope.
    fn visit_expr_async(&mut self, _: &'ast syn::ExprAsync) {}
    /// Keep nested item declarations outside the current stream lexical scope.
    fn visit_item(&mut self, _: &'ast syn::Item) {}
}
/// Check whether a stream block contains any `?` bind or `yield_from!` requiring a scope checkpoint.
fn block_needs_scope(block: &syn::Block) -> bool {
    let mut visitor = StreamScopeSteps::default();
    visitor.visit_block(block);
    visitor.found
}

/// Rewrites only the stream body, preserving native control flow and nested callback boundaries.
struct Lower {
    /// Typed context for Effect/resource binds and one-value suspension.
    context: Ident,
    /// Diagnostic for an unsupported completion/yield form.
    error: Option<syn::Error>,
    /// Loop/label targets carry the optional resource checkpoint used by break and continue.
    targets: Vec<(Option<syn::Lifetime>, Option<Ident>, bool)>,
    /// Hygienic checkpoint ordinal has no durable or protocol identity meaning.
    checkpoints: usize,
}
impl Lower {
    /// Allocate a hygienic scope checkpoint name, never an application identity.
    fn checkpoint(&mut self) -> Ident {
        let index = self.checkpoints;
        self.checkpoints += 1;
        Ident::new(&format!("__stream_checkpoint_{index}"), Span::mixed_site())
    }
    /// Find the targeted loop/label without interpreting unrelated nested callbacks.
    fn target(&self, label: Option<&syn::Lifetime>, continuing: bool) -> Option<&Ident> {
        self.targets
            .iter()
            .rev()
            .find(|(candidate, _, is_loop)| {
                (!continuing || *is_loop)
                    && label.map_or(*is_loop, |label| candidate.as_ref() == Some(label))
            })
            .and_then(|(_, checkpoint, _)| checkpoint.as_ref())
    }
    /// Lower a lexical fragment, gating checkpoint/release on whether it may bind resources.
    fn scoped_block(&mut self, block: syn::Block, checkpoint: Option<&Ident>) -> syn::Block {
        let statements = block
            .stmts
            .into_iter()
            .map(|stmt| self.fold_stmt(stmt))
            .collect::<Vec<_>>();
        let context = &self.context;
        checkpoint.map_or_else(
            || parse_quote!({#(#statements)*}),
            |checkpoint| {
                parse_quote!({let #checkpoint=#context.checkpoint()?;let __stream_fragment={#(#statements)*};#context.release(#checkpoint).await?;__stream_fragment})
            },
        )
    }
    /// Lower a loop iteration under its optional checkpoint before cooperative execution.
    fn loop_body(&mut self, body: syn::Block, label: Option<&syn::Label>) -> syn::Block {
        let checkpoint = block_needs_scope(&body).then(|| self.checkpoint());
        self.targets.push((
            label.map(|label| label.name.clone()),
            checkpoint.clone(),
            true,
        ));
        let mut body = self.scoped_block(body, checkpoint.as_ref());
        self.targets.pop();
        let context = &self.context;
        body.stmts
            .insert(0, parse_quote!(#context.cooperate().await?;));
        body
    }
}
impl Fold for Lower {
    /// Replace yields with suspension and Effects with lazy runtime binds.
    fn fold_expr(&mut self, expr: Expr) -> Expr {
        if matches!(&expr, Expr::Closure(_) | Expr::Async(_)) {
            expr
        } else if let Expr::Try(step) = expr {
            let program = self.fold_expr(*step.expr);
            let context = &self.context;
            parse_quote_spanned!(step.question_token.span.resolved_at(proc_macro2::Span::mixed_site())=> #context.bind(#program).await?)
        } else if let Expr::Yield(step) = expr {
            let value = step
                .expr
                .map_or_else(|| parse_quote!(()), |value| self.fold_expr(*value));
            let context = &self.context;
            parse_quote_spanned!(step.yield_token.span.resolved_at(proc_macro2::Span::mixed_site())=> #context.emit(#value).await?)
        } else if let Expr::Macro(invocation) = expr {
            if invocation.mac.path.is_ident("yield_from") {
                match syn::parse2::<Expr>(invocation.mac.tokens.clone()) {
                    Ok(source) => {
                        let context = &self.context;
                        parse_quote!(#context.append(#source).await?)
                    }
                    Err(error) => {
                        self.error = Some(error);
                        Expr::Macro(invocation)
                    }
                }
            } else {
                syn::fold::fold_expr(self, Expr::Macro(invocation))
            }
        } else if let Expr::Return(step) = expr {
            if step.expr.is_some() {
                self.error = Some(syn::Error::new_spanned(
                    &step,
                    "stream completion uses return; or unit completion",
                ));
            }
            parse_quote!(return Ok(()))
        } else if let Expr::Break(mut step) = expr {
            step.expr = step
                .expr
                .map(|value| Box::map(value, |value| self.fold_expr(value)));
            if let Some(checkpoint) = self.target(step.label.as_ref(), false) {
                let context = &self.context;
                let label = &step.label;
                step.expr.map_or_else(
                    || parse_quote!({#context.release(#checkpoint).await?;break #label}),
                    |value| parse_quote!({let __stream_break=#value;#context.release(#checkpoint).await?;break #label __stream_break}),
                )
            } else {
                Expr::Break(step)
            }
        } else if let Expr::Continue(step) = expr {
            if let Some(checkpoint) = self.target(step.label.as_ref(), true) {
                let context = &self.context;
                parse_quote!({#context.release(#checkpoint).await?;#step})
            } else {
                Expr::Continue(step)
            }
        } else if let Expr::While(mut step) = expr {
            step.cond = Box::map(step.cond, |condition| self.fold_expr(condition));
            step.body = self.loop_body(step.body, step.label.as_ref());
            Expr::While(step)
        } else if let Expr::ForLoop(mut step) = expr {
            step.expr = Box::map(step.expr, |iterable| self.fold_expr(iterable));
            step.body = self.loop_body(step.body, step.label.as_ref());
            Expr::ForLoop(step)
        } else if let Expr::Loop(mut step) = expr {
            step.body = self.loop_body(step.body, step.label.as_ref());
            Expr::Loop(step)
        } else if let Expr::Block(mut step) = expr {
            let checkpoint = block_needs_scope(&step.block).then(|| self.checkpoint());
            if let Some(label) = &step.label {
                self.targets
                    .push((Some(label.name.clone()), checkpoint.clone(), false));
            }
            step.block = self.scoped_block(step.block, checkpoint.as_ref());
            if step.label.is_some() {
                self.targets.pop();
            }
            Expr::Block(step)
        } else {
            syn::fold::fold_expr(self, expr)
        }
    }
    /// Handle the statement form of the local marker before it can become an exported macro call.
    fn fold_stmt(&mut self, stmt: Stmt) -> Stmt {
        if let Stmt::Macro(marker) = &stmt
            && marker.mac.path.is_ident("yield_from")
        {
            let source = match syn::parse2::<Expr>(marker.mac.tokens.clone()) {
                Ok(source) => source,
                Err(error) => {
                    self.error = Some(error);
                    return stmt;
                }
            };
            let context = &self.context;
            return parse_quote!(#context.append(#source).await?;);
        }
        syn::fold::fold_stmt(self, stmt)
    }
    /// Nested items retain their own yield/Result semantics.
    fn fold_item(&mut self, item: syn::Item) -> syn::Item {
        item
    }
}
/// Construct a reusable stream factory; all body evaluation is deferred until pulling.
pub fn expand(
    storage: &TokenStream,
    memory: &TokenStream,
    statements: Vec<Stmt>,
) -> syn::Result<TokenStream> {
    let path = crate::expand::effect_crate_path()?;
    let context = Ident::new("__stream_context", Span::mixed_site());
    let mut lower = Lower {
        context: context.clone(),
        error: None,
        targets: Vec::new(),
        checkpoints: 0,
    };
    let (prefix, statements) = crate::context_expand::split_prefix(statements);
    let statements = statements
        .into_iter()
        .map(|stmt| lower.fold_stmt(stmt))
        .collect::<Vec<_>>();
    if let Some(error) = lower.error {
        return Err(error);
    }
    Ok(
        quote!(#path::Stream::from_body(#storage, #memory, move |#context| {#(#prefix)* async move { #[allow(unreachable_code)] { let _: ()={#(#statements)*}; Ok(()) } } })),
    )
}

/// Focused native lowering checks for domain control flow and lexical boundaries.
#[cfg(test)]
mod tests {
    use super::*;
    /// Generated binds retain guards and native callback boundaries while enforcing the domain bridge.
    #[test]
    fn native_lowering_contract() -> syn::Result<()> {
        let statements = syn::parse::Parser::parse_str(
            syn::Block::parse_within,
            "yield_from!(helper()); for value in values {yield step(value)?;continue;}",
        )?;
        let mut lower = Lower {
            context: Ident::new("stream_context", Span::mixed_site()),
            error: None,
            targets: Vec::new(),
            checkpoints: 0,
        };
        let statements = statements
            .into_iter()
            .map(|stmt| lower.fold_stmt(stmt))
            .collect::<Vec<_>>();
        let output = quote!(#(#statements)*).to_string();
        assert!(output.contains("append"));
        assert!(output.contains("emit"));
        assert!(output.contains("release"));
        assert!(!output.contains("yield_from"));
        assert!(lower.error.is_none());
        Ok(())
    }
}
