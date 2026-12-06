//! Lowering of asynchronous Effect control flow.

use proc_macro2::{Ident, Span, TokenStream};
use quote::quote;
use syn::fold::Fold;
use syn::spanned::Spanned;
use syn::{Expr, Stmt};
use syn::{parse_quote, parse_quote_spanned};

/// Cleanup target associating a Rust loop label with a scope checkpoint.
struct Target {
    /// Optional Rust loop label associated with this cleanup target.
    label: Option<syn::Lifetime>,
    /// Generated checkpoint identifying the resources owned by this cleanup target.
    checkpoint: Ident,
    /// Whether this target may be selected by a `continue` expression.
    continuing: bool,
}
/// Async syntax rewriter tracking execution context and nested cleanup targets.
struct Lower {
    /// Resolved Effect facade path used by generated cleanup calls.
    path: TokenStream,
    /// Generated identifier for the async execution context.
    context: Ident,
    /// Active labeled and unlabeled cleanup targets, ordered by nesting.
    targets: Vec<Target>,
    /// Counter used to generate distinct checkpoint identifiers.
    checkpoints: usize,
}
impl Lower {
    /// Create a fresh hygienic checkpoint identifier for a nested scope.
    ///
    /// # Returns
    /// Type: `Ident`.
    /// Returns `Ident`.
    fn checkpoint(&mut self) -> Ident {
        let ordinal = self.checkpoints;
        self.checkpoints += std::num::NonZeroUsize::MIN.get();
        Ident::new(
            &format!("__effect_checkpoint_{ordinal}"),
            Span::mixed_site(),
        )
    }
    /// Emit awaited cleanup back to the selected checkpoint.
    ///
    /// # Parameters
    /// - `checkpoint` (`&Ident`): The checkpoint supplied to this operation.
    ///
    /// # Returns
    /// Type: `TokenStream`.
    /// Returns the expanded Rust tokens.
    fn close(&self, checkpoint: &Ident) -> TokenStream {
        let context = &self.context;
        quote!(if let Err(__effect_failure) = #context.release(#checkpoint).await { return __effect_failure; })
    }
    /// Lower a block with checkpoint cleanup at its normal and early exits.
    ///
    /// # Parameters
    /// - `block` (`syn::Block`): The block supplied to this operation.
    /// - `checkpoint` (`Option<Ident>`): The checkpoint supplied to this operation.
    /// - `cooperate` (`bool`): The cooperate supplied to this operation.
    ///
    /// # Returns
    /// Type: `syn::Block`.
    /// Returns `syn::Block`.
    fn block(
        &mut self,
        block: syn::Block,
        checkpoint: Option<Ident>,
        cooperate: bool,
    ) -> syn::Block {
        let needs_scope = block.stmts.iter().any(|statement| match statement {
            Stmt::Local(local) => local
                .init
                .as_ref()
                .is_some_and(|init| crate::parse::has_effect_steps(&init.expr)),
            Stmt::Expr(expr, _) => crate::parse::has_effect_steps(expr),
            Stmt::Item(_) | Stmt::Macro(_) => false,
        });
        let checkpoint = checkpoint.or_else(|| needs_scope.then(|| self.checkpoint()));
        let statements = block
            .stmts
            .into_iter()
            .map(|statement| self.fold_stmt(statement))
            .collect::<Vec<_>>();
        let context = &self.context;
        let yielding = cooperate.then(|| quote!(if let Err(__effect_failure) = #context.cooperate().await { return __effect_failure; }));
        checkpoint.map_or_else(
            || parse_quote!({ #yielding #(#statements)* }),
            |checkpoint| {
                let close = self.close(&checkpoint);
                let acquire = quote!(match #context.checkpoint() { Ok(checkpoint) => checkpoint, Err(failure) => return failure });
                parse_quote!({ let #checkpoint = #acquire; #yielding let __effect_value = { #(#statements)* }; #close __effect_value })
            },
        )
    }
    /// Resolve the nearest compatible cleanup target for a break or continue label.
    ///
    /// # Parameters
    /// - `label` (`Option<&syn::Lifetime>`): The label supplied to this operation.
    /// - `continuing` (`bool`): The continuing supplied to this operation.
    ///
    /// # Returns
    /// Type: `Option<&Ident>`.
    /// Returns the value when present, or `None`.
    fn target(&self, label: Option<&syn::Lifetime>, continuing: bool) -> Option<&Ident> {
        self.targets
            .iter()
            .rev()
            .find(|target| {
                (!continuing || target.continuing)
                    && label.map_or(target.continuing, |label| {
                        target.label.as_ref() == Some(label)
                    })
            })
            .map(|target| &target.checkpoint)
    }
}
impl Fold for Lower {
    /// Keep nested item declarations outside the enclosing async lowering boundary.
    ///
    /// # Parameters
    /// - `item` (`syn::Item`): The item supplied to this operation.
    ///
    /// # Returns
    /// Type: `syn::Item`.
    /// Returns `syn::Item`.
    fn fold_item(&mut self, item: syn::Item) -> syn::Item {
        item
    }
    /// Rewrite effect steps and control-flow exits while preserving their cleanup boundaries.
    ///
    /// # Parameters
    /// - `expr` (`Expr`): Rust syntax expression parsed or expanded by this macro.
    ///
    /// # Returns
    /// Type: `Expr`.
    /// Returns `Expr`.
    fn fold_expr(&mut self, expr: Expr) -> Expr {
        if matches!(&expr, Expr::Closure(_) | Expr::Async(_)) {
            expr
        } else if let Expr::Try(expr) = expr {
            let program = self.fold_expr(*expr.expr);
            let context = &self.context;
            parse_quote_spanned!(expr.question_token.span.resolved_at(proc_macro2::Span::mixed_site())=> match #context.bind(#program).await { Ok(__effect_value) => __effect_value, Err(__effect_failure) => return __effect_failure })
        } else if let Expr::Return(expr) = expr {
            let value = expr
                .expr
                .map_or_else(|| parse_quote!(()), |expr| self.fold_expr(*expr));
            let path = &self.path;
            parse_quote_spanned!(expr.return_token.span.resolved_at(proc_macro2::Span::mixed_site())=> return #path::Exit::Success(#value))
        } else if let Expr::Break(mut expr) = expr {
            expr.expr = expr
                .expr
                .map(|value| Box::map(value, |value| self.fold_expr(value)));
            match self.target(expr.label.as_ref(), false) {
                Some(checkpoint) => {
                    let close = self.close(checkpoint);
                    let label = &expr.label;
                    expr.expr.map_or_else(
                        || parse_quote!({ #close break #label }),
                        |value| parse_quote!({ let __effect_break_value = #value; #close break #label __effect_break_value }),
                    )
                }
                None => Expr::Break(expr),
            }
        } else if let Expr::Continue(expr) = expr {
            match self.target(expr.label.as_ref(), true) {
                Some(checkpoint) => {
                    let close = self.close(checkpoint);
                    parse_quote_spanned!(expr.span().resolved_at(proc_macro2::Span::mixed_site())=> { #close #expr })
                }
                None => Expr::Continue(expr),
            }
        } else if let Expr::Loop(mut expr) = expr {
            let checkpoint = self.checkpoint();
            self.targets.push(Target {
                label: expr.label.as_ref().map(|label| label.name.clone()),
                checkpoint: checkpoint.clone(),
                continuing: true,
            });
            expr.body = self.block(expr.body, Some(checkpoint), true);
            let _ = self.targets.pop();
            Expr::Loop(expr)
        } else if let Expr::While(mut expr) = expr {
            expr.cond = Box::map(expr.cond, |condition| self.fold_expr(condition));
            let checkpoint = self.checkpoint();
            self.targets.push(Target {
                label: expr.label.as_ref().map(|label| label.name.clone()),
                checkpoint: checkpoint.clone(),
                continuing: true,
            });
            expr.body = self.block(expr.body, Some(checkpoint), true);
            let _ = self.targets.pop();
            Expr::While(expr)
        } else if let Expr::ForLoop(mut expr) = expr {
            expr.expr = Box::map(expr.expr, |iterable| self.fold_expr(iterable));
            let checkpoint = self.checkpoint();
            self.targets.push(Target {
                label: expr.label.as_ref().map(|label| label.name.clone()),
                checkpoint: checkpoint.clone(),
                continuing: true,
            });
            expr.body = self.block(expr.body, Some(checkpoint), true);
            let _ = self.targets.pop();
            Expr::ForLoop(expr)
        } else if let Expr::Block(mut expr) = expr {
            if let Some(label) = &expr.label {
                let checkpoint = self.checkpoint();
                self.targets.push(Target {
                    label: Some(label.name.clone()),
                    checkpoint: checkpoint.clone(),
                    continuing: false,
                });
                expr.block = self.block(expr.block, Some(checkpoint), false);
                let _ = self.targets.pop();
            } else {
                expr.block = self.fold_block(expr.block);
            }
            Expr::Block(expr)
        } else {
            syn::fold::fold_expr(self, expr)
        }
    }
    /// Lower nested blocks through the async checkpoint machinery.
    ///
    /// # Parameters
    /// - `block` (`syn::Block`): The block supplied to this operation.
    ///
    /// # Returns
    /// Type: `syn::Block`.
    /// Returns `syn::Block`.
    fn fold_block(&mut self, block: syn::Block) -> syn::Block {
        self.block(block, None, false)
    }
}
/// Use the same break/continue/return and checkpoint lowering with admitted scope storage.
pub fn expand_stored(
    statements: Vec<Stmt>,
    path: &TokenStream,
    storage: &Expr,
    scopes: &Expr,
) -> TokenStream {
    let context = Ident::new("__effect_context", Span::mixed_site());
    let selected = Ident::new("__effect_scoped_storage", Span::mixed_site());
    let owners = Ident::new("__effect_scoped_pool", Span::mixed_site());
    let mut lower = Lower {
        path: path.clone(),
        context: context.clone(),
        targets: Vec::new(),
        checkpoints: 0,
    };
    let prefix_length = statements
        .iter()
        .take_while(|statement| {
            if crate::parse::has_loops(std::slice::from_ref(statement)) {
                return false;
            }
            match statement {
                Stmt::Local(local) => local.init.as_ref().is_none_or(|init| {
                    init.diverge.is_none() && crate::parse::pure(&init.expr).is_ok()
                }),
                Stmt::Expr(expr, Some(_)) => crate::parse::pure(expr).is_ok(),
                Stmt::Item(_) => true,
                Stmt::Expr(_, None) | Stmt::Macro(_) => false,
            }
        })
        .count();
    let mut prefix = statements;
    let statements = prefix.split_off(prefix_length);
    let statements = statements
        .into_iter()
        .map(|statement| lower.fold_stmt(statement))
        .collect::<Vec<_>>();
    quote!({
        let #selected = #storage;
        let #owners = #scopes;
        #path::reusable_scoped_in(#selected, #owners, move |#context| {
            #(#prefix)*
            async move { #[allow(unreachable_code)] { #path::Exit::Success({ #(#statements)* }) } }
        })
    })
}
