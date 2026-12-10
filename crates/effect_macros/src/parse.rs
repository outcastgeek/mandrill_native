//! Parsing of Effect macro control flow.

use syn::parse::{Parse, ParseStream};
use syn::spanned::Spanned;
use syn::visit::Visit;
use syn::{Expr, Ident, Stmt, Token};

/// Ordinary computation statements or an explicitly selected continuation factory.
pub enum EffectInput {
    /// Existing Effect statements and macro-local binding syntax.
    Statements(#[doc = "Statements using macro-local Effect binding syntax."] Vec<Stmt>),
    /// Ordinary statements paired with explicitly selected construction storage.
    StoredStatements(
        #[doc = "Explicit construction storage expression."] Box<Expr>,
        #[doc = "Statements constructed using the selected storage."] Vec<Stmt>,
    ),
    /// Statements paired with construction storage and prepared scope authority.
    StoredScopedStatements(
        #[doc = "Explicit construction storage expression."] Box<Expr>,
        #[doc = "Explicit prepared scope authority expression."] Box<Expr>,
        #[doc = "Statements constructed with both selected authorities."] Vec<Stmt>,
    ),
    /// `bind;` selects a native reusable Effect-returning continuation.
    Continuation(
        #[doc = "Ordered source and continuation callback fields."] crate::domain_expand::Fields,
    ),
    /// Native guard/body factories retain their lazy loop boundary.
    WhileLoop(
        #[doc = "Ordered guard, body and capacity callback fields."] crate::domain_expand::Fields,
    ),
    /// A reusable factory constructs one typed computation on every run.
    Defer(#[doc = "Ordered deferred factory fields."] crate::domain_expand::Fields),
    /// Wait using the environment's monotonic clock capability.
    Sleep(#[doc = "Ordered clock and duration selection fields."] crate::domain_expand::Fields),
    /// Observe only the typed expected error of an existing computation.
    Either(
        #[doc = "Ordered program and expected-error observation fields."]
        crate::domain_expand::Fields,
    ),
    /// Emit through the environment's logger capability.
    Log(#[doc = "Ordered logging event and capability fields."] crate::domain_expand::Fields),
    /// Write through the selected console capability.
    ConsoleWrite(#[doc = "Ordered console stream and output fields."] crate::domain_expand::Fields),
    /// Select an existing named ordinary interpreter primitive.
    NativePrimitive(
        #[doc = "Name selecting the supported interpreter primitive."] Ident,
        #[doc = "Ordered primitive constructor fields."] crate::domain_expand::Fields,
    ),
    /// Execute at the explicitly selected interpreter boundary.
    Interpret(
        #[doc = "Name selecting the interpreter execution mode."] Ident,
        #[doc = "Ordered execution boundary fields."] crate::domain_expand::Fields,
    ),
}

impl Parse for EffectInput {
    /// Require named fields after the mode, preserving ordinary `bind;` statements.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let storage = input.fork();
        if storage.parse::<Ident>().is_ok_and(|name| name == "storage")
            && storage.peek(Token![:])
            && !storage.peek(Token![::])
        {
            return parse_stored_statements(input);
        }
        let mode = input.fork();
        if mode.parse::<Ident>().is_ok_and(|name| name == "while_loop")
            && mode.parse::<Token![;]>().is_ok()
            && mode
                .parse::<Ident>()
                .is_ok_and(|name| name == "guard" || name == "body" || name == "on_capacity")
            && mode.peek(Token![:])
        {
            input.parse::<Ident>()?;
            input.parse::<Token![;]>()?;
            return Ok(Self::WhileLoop(input.parse()?));
        }
        if let Some(interpreter) = parse_interpreter(input)? {
            return Ok(interpreter);
        }
        let sleep = input.fork();
        if sleep.parse::<Ident>().is_ok_and(|name| name == "sleep")
            && sleep.parse::<Token![;]>().is_ok()
            && sleep
                .parse::<Ident>()
                .is_ok_and(|name| name == "duration" || name == "storage")
            && sleep.peek(Token![:])
        {
            input.parse::<Ident>()?;
            input.parse::<Token![;]>()?;
            return Ok(Self::Sleep(input.parse()?));
        }
        let leaf = input.fork();
        if let Ok(mode) = leaf.parse::<Ident>()
            && matches!(
                mode.to_string().as_str(),
                "either" | "log" | "console_write"
            )
            && leaf.parse::<Token![;]>().is_ok()
            && leaf.parse::<Ident>().is_ok_and(|field| {
                (mode == "either" && (field == "program" || field == "storage"))
                    || (mode == "log" && (field == "level" || field == "message"))
                    || (mode == "console_write" && (field == "channel" || field == "message"))
            })
            && leaf.peek(Token![:])
        {
            input.parse::<Ident>()?;
            input.parse::<Token![;]>()?;
            let fields = input.parse()?;
            return Ok(match mode.to_string().as_str() {
                "either" => Self::Either(fields),
                "log" => Self::Log(fields),
                _ => Self::ConsoleWrite(fields),
            });
        }
        let deferred = input.fork();
        if deferred.parse::<Ident>().is_ok_and(|name| name == "defer")
            && deferred.parse::<Token![;]>().is_ok()
            && deferred.parse::<Ident>().is_ok_and(|name| name == "body")
            && (deferred.peek(Token![:]) || deferred.peek(syn::token::Brace))
        {
            input.parse::<Ident>()?;
            input.parse::<Token![;]>()?;
            return Ok(Self::Defer(input.parse()?));
        }
        if let Some(primitive) = parse_native_primitive(input)? {
            return Ok(primitive);
        }
        let fork = input.fork();
        let continuation = if fork.parse::<Ident>().is_ok_and(|name| name == "bind")
            && fork.parse::<Token![;]>().is_ok()
        {
            fork.parse::<Ident>().is_ok_and(|name| {
                ((name == "program" || name == "storage") && fork.peek(Token![:]))
                    || (name == "body" && (fork.peek(Token![:]) || fork.peek(Token![|])))
            })
        } else {
            false
        };
        if continuation {
            input.parse::<Ident>()?;
            input.parse::<Token![;]>()?;
            Ok(Self::Continuation(input.parse()?))
        } else {
            Ok(Self::Statements(syn::Block::parse_within(input)?))
        }
    }
}

/// Recognize explicit interpreter fields before the remaining computation modes.
fn parse_interpreter(input: ParseStream<'_>) -> syn::Result<Option<EffectInput>> {
    let interpreter = input.fork();
    if let Ok(mode) = interpreter.parse::<Ident>()
        && matches!(
            mode.to_string().as_str(),
            "run"
                | "run_cancellable"
                | "run_with_frames"
                | "run_cancellable_with_frames"
                | "run_in_context"
                | "run_cancellable_in_context"
        )
        && interpreter.parse::<Token![;]>().is_ok()
        && interpreter.parse::<Ident>().is_ok_and(|name| {
            matches!(
                name.to_string().as_str(),
                "program" | "environment" | "frames" | "context"
            )
        })
        && interpreter.peek(Token![:])
    {
        let mode = input.parse()?;
        input.parse::<Token![;]>()?;
        return Ok(Some(EffectInput::Interpret(mode, input.parse()?)));
    }
    Ok(None)
}

/// Parse explicit storage and optional scope selections before a statement block.
fn parse_stored_statements(input: ParseStream<'_>) -> syn::Result<EffectInput> {
    input.parse::<Ident>()?;
    input.parse::<Token![:]>()?;
    let storage = input.parse::<Expr>()?;
    input.parse::<Token![;]>()?;
    let scopes = input.fork();
    if scopes.parse::<Ident>().is_ok_and(|name| name == "scopes")
        && scopes.peek(Token![:])
        && !scopes.peek(Token![::])
    {
        input.parse::<Ident>()?;
        input.parse::<Token![:]>()?;
        let scopes = input.parse::<Expr>()?;
        input.parse::<Token![;]>()?;
        return Ok(EffectInput::StoredScopedStatements(
            Box::new(storage),
            Box::new(scopes),
            syn::Block::parse_within(input)?,
        ));
    }
    Ok(EffectInput::StoredStatements(
        Box::new(storage),
        syn::Block::parse_within(input)?,
    ))
}

/// Recognize supported named interpreter primitives without consuming unrelated syntax.
fn parse_native_primitive(input: ParseStream<'_>) -> syn::Result<Option<EffectInput>> {
    let trace = input.fork();
    if let Ok(mode) = trace.parse::<Ident>()
        && matches!(
            mode.to_string().as_str(),
            "clock_now"
                | "trace_context"
                | "with_trace_context"
                | "poll_instrumentation"
                | "deferred_complete"
                | "deferred_await_shared"
                | "wall_now"
                | "bind_in_context"
                | "queue_take"
                | "queue_offer"
                | "queue_offer_with"
                | "queue_shutdown"
                | "watch_read"
                | "watch_set"
                | "watch_subscribe"
                | "watch_shutdown"
                | "subscription_pull_chunk"
                | "subscription_unsubscribe"
                | "from_exit_once"
                | "retain_construction"
                | "construction"
        )
        && trace.parse::<Token![;]>().is_ok()
        && (trace.is_empty() || trace.parse::<Ident>().is_ok_and(|_| trace.peek(Token![:])))
    {
        let mode = input.parse()?;
        input.parse::<Token![;]>()?;
        return Ok(Some(EffectInput::NativePrimitive(mode, input.parse()?)));
    }
    Ok(None)
}

/// Variants of unsupported syntax used by parse.
enum UnsupportedSyntax {
    /// A branch assignment unsupported by the typed binding grammar.
    BranchAssignment,
    /// An Effect bind inside an expression that must remain native Rust.
    NestedTry,
    /// A return crossing a boundary that cannot be lowered as a typed branch.
    NestedReturn,
    /// A native await used where the block expects Effect binding syntax.
    NativeAwait,
    /// A let-else statement unsupported by this lowering path.
    LetElse,
}

impl UnsupportedSyntax {
    // AST conditions select these diagnostics; diagnostic text is presentation.
    /// Attach the selected unsupported-syntax diagnostic to its original source span.
    ///
    /// # Parameters
    /// - `span` (`proc_macro2::Span`): The span supplied to this operation.
    ///
    /// # Returns
    /// Type: `syn::Error`.
    /// Returns `syn::Error`.
    fn at(self, span: proc_macro2::Span) -> syn::Error {
        let message = match self {
            Self::BranchAssignment => {
                "Assignments inside effectful branches are not supported yet; return updated values from the branch or use an explicit shared state service"
            }
            Self::NestedTry => {
                "Effect ? must be the entire initializer, expression statement, or tail expression; bind the intermediate value first"
            }
            Self::NestedReturn => {
                "Effect return must be a top-level workflow statement; use a branch tail value inside effectful control flow"
            }
            Self::NativeAwait => "Native await requires the async body lowering",
            Self::LetElse => "let-else workflow bindings are not supported yet",
        };
        syn::Error::new(span, message)
    }
}

/// Visitor retaining the first unsupported native-expression syntax error.
struct Validate {
    /// First validation failure retained while traversing the syntax tree.
    error: Option<syn::Error>,
}

#[derive(Default)]
/// Visitor detecting Effect binds within the current lexical owner.
struct EffectSteps {
    /// Whether the visitor has encountered the syntax it is searching for.
    found: bool,
}

impl<'ast> Visit<'ast> for EffectSteps {
    /// Record a macro-local try expression at the current lexical boundary.
    ///
    /// # Returns
    /// Type: `()`.
    fn visit_expr_try(&mut self, _: &'ast syn::ExprTry) {
        self.found = true;
    }
    /// Keep nested closure bodies outside the current validation boundary.
    ///
    /// # Returns
    /// Type: `()`.
    fn visit_expr_closure(&mut self, _: &'ast syn::ExprClosure) {}
    /// Keep nested async bodies outside the current validation boundary.
    ///
    /// # Returns
    /// Type: `()`.
    fn visit_expr_async(&mut self, _: &'ast syn::ExprAsync) {}
    /// Keep nested item declarations outside the current validation boundary.
    ///
    /// # Returns
    /// Type: `()`.
    fn visit_item(&mut self, _: &'ast syn::Item) {}
}

/// Detect macro-local `?` steps without entering nested functions or closures.
/// # Parameters
/// - `expr` (`&Expr`): Rust syntax expression parsed or expanded by this macro.
///
/// # Returns
/// Type: `bool`.
/// Returns whether the requested condition holds.
pub fn has_effect_steps(expr: &Expr) -> bool {
    let mut visitor = EffectSteps::default();
    visitor.visit_expr(expr);
    visitor.found
}

/// Visitor rejecting assignments that cannot cross typed branch boundaries.
struct BranchAssignments {
    /// First validation failure retained while traversing the syntax tree.
    error: Option<syn::Error>,
}

impl BranchAssignments {
    /// Retain the first branch-assignment error at its source span.
    ///
    /// # Parameters
    /// - `span` (`proc_macro2::Span`): The span supplied to this operation.
    ///
    /// # Returns
    /// Type: `()`.
    fn reject(&mut self, span: proc_macro2::Span) {
        self.error = Some(UnsupportedSyntax::BranchAssignment.at(span));
    }
}

impl<'ast> Visit<'ast> for BranchAssignments {
    /// Reject assignment expressions crossing typed branch lowering boundaries.
    ///
    /// # Parameters
    /// - `expr` (`&'ast syn::ExprAssign`): Rust syntax expression parsed or expanded by this macro.
    ///
    /// # Returns
    /// Type: `()`.
    fn visit_expr_assign(&mut self, expr: &'ast syn::ExprAssign) {
        self.reject(expr.span());
    }
    /// Check compound assignments alongside other branch expressions.
    ///
    /// # Parameters
    /// - `expr` (`&'ast syn::ExprBinary`): Rust syntax expression parsed or expanded by this macro.
    ///
    /// # Returns
    /// Type: `()`.
    fn visit_expr_binary(&mut self, expr: &'ast syn::ExprBinary) {
        if matches!(
            expr.op,
            syn::BinOp::AddAssign(_)
                | syn::BinOp::SubAssign(_)
                | syn::BinOp::MulAssign(_)
                | syn::BinOp::DivAssign(_)
                | syn::BinOp::RemAssign(_)
                | syn::BinOp::BitXorAssign(_)
                | syn::BinOp::BitAndAssign(_)
                | syn::BinOp::BitOrAssign(_)
                | syn::BinOp::ShlAssign(_)
                | syn::BinOp::ShrAssign(_)
        ) {
            self.reject(expr.span());
        } else {
            syn::visit::visit_expr_binary(self, expr);
        }
    }
    /// Keep nested closure bodies outside the current validation boundary.
    ///
    /// # Returns
    /// Type: `()`.
    fn visit_expr_closure(&mut self, _: &'ast syn::ExprClosure) {}
    /// Keep nested async bodies outside the current validation boundary.
    ///
    /// # Returns
    /// Type: `()`.
    fn visit_expr_async(&mut self, _: &'ast syn::ExprAsync) {}
    /// Keep nested item declarations outside the current validation boundary.
    ///
    /// # Returns
    /// Type: `()`.
    fn visit_item(&mut self, _: &'ast syn::Item) {}
}

impl<'ast> Visit<'ast> for Validate {
    /// Record a macro-local try expression at the current lexical boundary.
    ///
    /// # Parameters
    /// - `expr` (`&'ast syn::ExprTry`): Rust syntax expression parsed or expanded by this macro.
    ///
    /// # Returns
    /// Type: `()`.
    fn visit_expr_try(&mut self, expr: &'ast syn::ExprTry) {
        self.error = Some(UnsupportedSyntax::NestedTry.at(expr.question_token.span));
    }
    /// Reject returns where the current native-expression boundary forbids them.
    ///
    /// # Parameters
    /// - `expr` (`&'ast syn::ExprReturn`): Rust syntax expression parsed or expanded by this macro.
    ///
    /// # Returns
    /// Type: `()`.
    fn visit_expr_return(&mut self, expr: &'ast syn::ExprReturn) {
        self.error = Some(UnsupportedSyntax::NestedReturn.at(expr.return_token.span));
    }

    /// A native suspension cannot leave the async body as a synchronous prefix.
    fn visit_expr_await(&mut self, expr: &'ast syn::ExprAwait) {
        self.error = Some(UnsupportedSyntax::NativeAwait.at(expr.await_token.span));
    }
    /// Keep nested closure bodies outside the current validation boundary.
    ///
    /// # Returns
    /// Type: `()`.
    fn visit_expr_closure(&mut self, _: &'ast syn::ExprClosure) {}
    /// Keep nested async bodies outside the current validation boundary.
    ///
    /// # Returns
    /// Type: `()`.
    fn visit_expr_async(&mut self, _: &'ast syn::ExprAsync) {}
    /// Keep nested item declarations outside the current validation boundary.
    ///
    /// # Returns
    /// Type: `()`.
    fn visit_item(&mut self, _: &'ast syn::Item) {}
}

/// Require an expression to contain no macro-local Effect binds or forbidden control flow.
/// # Parameters
/// - `expr` (`&Expr`): Rust syntax expression parsed or expanded by this macro.
///
/// # Returns
/// Type: `syn::Result<()>`.
pub fn pure(expr: &Expr) -> syn::Result<()> {
    let mut visitor = Validate { error: None };
    visitor.visit_expr(expr);
    visitor.error.map_or(Ok(()), Err)
}

/// Validate ordinary Effect statements before generating the composed program.
/// # Parameters
/// - `statements` (`&[Stmt]`): Rust statements parsed and lowered by the procedural macro.
///
/// # Returns
/// Type: `syn::Result<()>`.
pub fn validate(statements: &[Stmt]) -> syn::Result<()> {
    validate_statements(statements, true)
}

/// Validate branch and loop expressions that participate in workflow lowering.
///
/// # Parameters
/// - `expr` (`&Expr`): Rust syntax expression parsed or expanded by this macro.
///
/// # Returns
/// Type: `syn::Result<()>`.
fn workflow_expression(expr: &Expr) -> syn::Result<()> {
    if has_effect_steps(expr)
        && (matches!(expr, Expr::If(_) | Expr::Match(_))
            || matches!(expr, Expr::Block(block) if block.label.is_none()))
    {
        let mut visitor = BranchAssignments { error: None };
        visitor.visit_expr(expr);
        if let Some(error) = visitor.error {
            return Err(error);
        }
    }
    if let Expr::Try(expr) = expr {
        return program_expression(&expr.expr);
    }
    if let Expr::If(expr) = expr {
        branch_input(&expr.cond)?;
        validate_statements(&expr.then_branch.stmts, false)?;
        if let Some((_, other)) = &expr.else_branch {
            workflow_expression(other)?;
        }
        return Ok(());
    }
    if let Expr::Match(expr) = expr {
        branch_input(&expr.expr)?;
        for arm in &expr.arms {
            let mut visitor = Validate { error: None };
            visitor.visit_pat(&arm.pat);
            visitor.error.map_or(Ok(()), Err)?;
            workflow_expression(&arm.body)?;
        }
        return Ok(());
    }
    if let Expr::Block(expr) = expr
        && expr.label.is_none()
    {
        return validate_statements(&expr.block.stmts, false);
    }
    pure(expr)
}

/// A directly bound condition or scrutinee is evaluated before selecting a branch.
fn branch_input(expr: &Expr) -> syn::Result<()> {
    if let Expr::Try(step) = expr {
        program_expression(&step.expr)
    } else {
        pure(expr)
    }
}

/// A grouped program may itself bind Effects before producing the program
/// selected by its outer question mark. Its native branches remain lazy.
fn program_expression(expr: &Expr) -> syn::Result<()> {
    if has_effect_steps(expr)
        && (matches!(expr, Expr::If(_) | Expr::Match(_))
            || matches!(expr, Expr::Block(block) if block.label.is_none()))
    {
        workflow_expression(expr)
    } else {
        pure(expr)
    }
}

/// Validate each statement with the selected allowance for a final return.
///
/// # Parameters
/// - `statements` (`&[Stmt]`): Rust statements parsed and lowered by the procedural macro.
/// - `allow_return` (`bool`): The allow return supplied to this operation.
///
/// # Returns
/// Type: `syn::Result<()>`.
fn validate_statements(statements: &[Stmt], allow_return: bool) -> syn::Result<()> {
    for statement in statements {
        match statement {
            Stmt::Local(local) => {
                if let Some(init) = &local.init {
                    if init.diverge.is_some() {
                        return Err(UnsupportedSyntax::LetElse.at(local.span()));
                    }
                    workflow_expression(&init.expr)?;
                }
            }
            Stmt::Expr(Expr::Try(expr), _) => program_expression(&expr.expr)?,
            Stmt::Expr(Expr::Return(expr), _) if allow_return => {
                if let Some(value) = &expr.expr {
                    pure(value)?;
                }
            }
            Stmt::Expr(expr, _) => workflow_expression(expr)?,
            Stmt::Item(_) | Stmt::Macro(_) => {}
        }
    }
    Ok(())
}

#[derive(Default)]
/// Visitor detecting loops within the current lexical owner.
struct Loops {
    /// Whether the visitor has encountered the syntax it is searching for.
    found: bool,
}
impl<'ast> Visit<'ast> for Loops {
    /// Record an unconditional loop at the current lexical boundary.
    ///
    /// # Returns
    /// Type: `()`.
    fn visit_expr_loop(&mut self, _: &'ast syn::ExprLoop) {
        self.found = true;
    }
    /// Record a while loop at the current lexical boundary.
    ///
    /// # Returns
    /// Type: `()`.
    fn visit_expr_while(&mut self, _: &'ast syn::ExprWhile) {
        self.found = true;
    }
    /// Record a for loop at the current lexical boundary.
    ///
    /// # Returns
    /// Type: `()`.
    fn visit_expr_for_loop(&mut self, _: &'ast syn::ExprForLoop) {
        self.found = true;
    }
    /// Keep nested closure bodies outside the current validation boundary.
    ///
    /// # Returns
    /// Type: `()`.
    fn visit_expr_closure(&mut self, _: &'ast syn::ExprClosure) {}
    /// Keep nested async bodies outside the current validation boundary.
    ///
    /// # Returns
    /// Type: `()`.
    fn visit_expr_async(&mut self, _: &'ast syn::ExprAsync) {}
    /// Keep nested item declarations outside the current validation boundary.
    ///
    /// # Returns
    /// Type: `()`.
    fn visit_item(&mut self, _: &'ast syn::Item) {}
}
/// Detect loops in a statement block while excluding nested lexical owners.
/// # Parameters
/// - `statements` (`&[Stmt]`): Rust statements parsed and lowered by the procedural macro.
///
/// # Returns
/// Type: `bool`.
/// Returns whether the requested condition holds.
pub fn has_loops(statements: &[Stmt]) -> bool {
    let mut loops = Loops::default();
    for statement in statements {
        loops.visit_stmt(statement);
    }
    loops.found
}
