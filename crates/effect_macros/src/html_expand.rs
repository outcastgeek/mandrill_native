//! Compact Maud-style `Tag/Component + Attrs + Children` macro expansion (`html!`, `html_attrs!`).
//!
//! Compiles one concise grammar cleanly into:
//! 1. Synchronous zero-allocation [`effect_html::compose::BlockNode`] (`impl HtmlNode`),
//! 2. Top-down balanced [`effect_html::stream::ProgressivePage`] when `@flush` / `@await` / `@for_stream`
//!    appear (closing bottom tags automatically in strict LIFO order — zero hardcoded `"</body></html>"`),
//! 3. Concurrent out-of-order HTML5 DSD [`effect_html::suspense::SuspensePage`] when `@boundary`
//!    appears (splitting one balanced tree at the boundary site BEFORE HTTP 200).

use proc_macro2::{Ident, Span, TokenStream};
use quote::quote;
use syn::ext::IdentExt;
use syn::parse::ParseStream;
use syn::{Expr, LitStr, Pat, Path, Token, Type, braced, bracketed, parenthesized};

/// HTML5 void tags that cannot accept child nodes (enforced at macro expansion time).
const VOID_TAGS: &[&str] = &[
    "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track",
    "wbr",
];

/// Validate static HTML tag name syntax at compile time (ASCII letter start, alnum/hyphen).
fn is_valid_static_tag(name: &str) -> bool {
    let bytes = name.as_bytes();
    let Some((&first, rest)) = bytes.split_first() else {
        return false;
    };
    first.is_ascii_alphabetic()
        && rest
            .iter()
            .all(|&b| b.is_ascii_alphanumeric() || b == b'-')
}

/// Validate static HTML attribute name syntax at compile time.
fn is_valid_static_attr(name: &str) -> bool {
    !name.is_empty()
        && name.bytes().all(|b| {
            b > 0x20 && b < 0x7F && !matches!(b, b'"' | b'\'' | b'>' | b'/' | b'=' | b'<')
        })
}

/// Returns `true` if `tag` is an HTML5 void tag (case-insensitive).
fn is_void_tag_name(tag: &str) -> bool {
    VOID_TAGS.iter().any(|&v| v.eq_ignore_ascii_case(tag))
}

/// Convert a kebab-case component prop name into a valid Rust method ident (`close-label` -> `close_label`, `type` -> `r#type`).
fn prop_method_ident(name: &str, span: Span) -> syn::Result<Ident> {
    let snake = name.replace('-', "_");
    if snake.is_empty()
        || !snake
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_')
    {
        return Err(syn::Error::new(
            span,
            format!("invalid component prop name '{name}'"),
        ));
    }
    let is_kw = matches!(
        snake.as_str(),
        "as" | "async"
            | "await"
            | "break"
            | "const"
            | "continue"
            | "crate"
            | "dyn"
            | "else"
            | "enum"
            | "extern"
            | "false"
            | "fn"
            | "for"
            | "gen"
            | "if"
            | "impl"
            | "in"
            | "let"
            | "loop"
            | "match"
            | "mod"
            | "move"
            | "mut"
            | "pub"
            | "ref"
            | "return"
            | "self"
            | "Self"
            | "static"
            | "struct"
            | "super"
            | "trait"
            | "true"
            | "type"
            | "unsafe"
            | "use"
            | "where"
            | "while"
            | "abstract"
            | "become"
            | "box"
            | "do"
            | "final"
            | "macro"
            | "override"
            | "priv"
            | "try"
            | "typeof"
            | "unsized"
            | "virtual"
            | "yield"
    );
    if is_kw {
        Ok(Ident::new_raw(&snake, span))
    } else {
        Ok(Ident::new(&snake, span))
    }
}

/// Parse a CSS class or `#id` token after `.` or `#` (handles BEM `card--featured`, `order-42`, etc.).
fn parse_css_ident(input: ParseStream<'_>) -> syn::Result<(String, Span)> {
    let mut name = String::new();
    let span = if input.peek(Token![-]) {
        let dash: Token![-] = input.parse()?;
        name.push('-');
        dash.span
    } else if input.peek(syn::LitInt) {
        let lit: syn::LitInt = input.parse()?;
        name.push_str(&lit.to_string());
        lit.span()
    } else {
        let first = Ident::parse_any(input)?;
        let s = first.to_string();
        name.push_str(s.strip_prefix("r#").unwrap_or(&s));
        first.span()
    };
    while input.peek(Token![-]) {
        while input.peek(Token![-]) {
            let _ = input.parse::<Token![-]>()?;
            name.push('-');
        }
        if input.peek(syn::LitInt) {
            let lit: syn::LitInt = input.parse()?;
            name.push_str(&lit.to_string());
        } else if input.peek(Ident::peek_any) {
            let seg = Ident::parse_any(input)?;
            let s = seg.to_string();
            name.push_str(s.strip_prefix("r#").unwrap_or(&s));
        } else {
            break;
        }
    }
    if name.is_empty() {
        return Err(syn::Error::new(span, "expected identifier after `.` or `#`"));
    }
    Ok((name, span))
}

/// Parse a lowercase HTML/SVG/custom element tag name (`div`, `h2`, `my-card`).
fn parse_tag_name(input: ParseStream<'_>) -> syn::Result<(String, Span)> {
    let first = Ident::parse_any(input)?;
    let span = first.span();
    let s = first.to_string();
    let mut name = s.strip_prefix("r#").unwrap_or(&s).to_owned();
    while input.peek(Token![-]) {
        let _ = input.parse::<Token![-]>()?;
        name.push('-');
        if input.peek(syn::LitInt) {
            let lit: syn::LitInt = input.parse()?;
            name.push_str(&lit.to_string());
        } else {
            let seg = Ident::parse_any(input)?;
            let seg_s = seg.to_string();
            name.push_str(seg_s.strip_prefix("r#").unwrap_or(&seg_s));
        }
    }
    Ok((name, span))
}

/// Parse a Maud-style HTML attribute name (`style`, `type`, `for`, `aria-label`, `data-on:click`,
/// `data-on:input__debounce.300ms`, `xlink:href`).
fn parse_maud_attr_name(input: ParseStream<'_>) -> syn::Result<(String, Span)> {
    let first = Ident::parse_any(input)?;
    let span = first.span();
    let raw = first.to_string();
    let mut name = raw.strip_prefix("r#").unwrap_or(&raw).to_owned();
    let mut saw_colon = false;

    loop {
        if input.peek(Token![-]) {
            let _ = input.parse::<Token![-]>()?;
            name.push('-');
            if input.peek(syn::LitInt) {
                let lit: syn::LitInt = input.parse()?;
                name.push_str(&lit.to_string());
            } else {
                let seg = Ident::parse_any(input)?;
                let seg_s = seg.to_string();
                name.push_str(seg_s.strip_prefix("r#").unwrap_or(&seg_s));
            }
        } else if input.peek(Token![:]) && !input.peek(Token![::]) {
            let _ = input.parse::<Token![:]>()?;
            saw_colon = true;
            name.push(':');
            let seg = Ident::parse_any(input)?;
            let seg_s = seg.to_string();
            name.push_str(seg_s.strip_prefix("r#").unwrap_or(&seg_s));
        } else if saw_colon && input.peek(Token![.]) && !input.peek(Token![..]) {
            // Datastar modifier suffix such as `data-on:input__debounce.300ms="..."`.
            let fork = input.fork();
            let _ = fork.parse::<Token![.]>();
            let has_seg = fork.parse::<syn::LitInt>().is_ok() || fork.call(Ident::parse_any).is_ok();
            let has_dot_mod = fork.peek(Token![.]) && !fork.peek(Token![..]);
            let continues_attr = has_seg
                && (fork.peek(Token![=])
                    || fork.peek(syn::token::Bracket)
                    || has_dot_mod
                    || fork.peek(Token![-]));
            if !continues_attr {
                break;
            }
            let _ = input.parse::<Token![.]>()?;
            name.push('.');
            if input.peek(syn::LitInt) {
                let lit: syn::LitInt = input.parse()?;
                name.push_str(&lit.to_string());
            } else {
                let seg = Ident::parse_any(input)?;
                let seg_s = seg.to_string();
                name.push_str(seg_s.strip_prefix("r#").unwrap_or(&seg_s));
            }
        } else {
            break;
        }
    }

    let normalized = match name.as_str() {
        "type_" => "type".to_owned(),
        "for_" => "for".to_owned(),
        "async_" => "async".to_owned(),
        "as_" => "as".to_owned(),
        "loop_" => "loop".to_owned(),
        _ => name,
    };
    Ok((normalized, span))
}

/// One Maud-style attribute parsed on an element, component, or inside `html_attrs!`.
enum MaudAttr {
    /// `.class-name` or `.class-name[cond]`
    ClassLit {
        name: String,
        cond: Option<Box<Expr>>,
    },
    /// `.(expr)` or `.(expr)[cond]`
    ClassExpr {
        expr: Box<Expr>,
        cond: Option<Box<Expr>>,
    },
    /// `#id-name`
    IdLit { name: String },
    /// `#(expr)`
    IdExpr { expr: Box<Expr> },
    /// `..spread_expr`
    Spread(Box<Expr>),
    /// `name="literal"`
    Lit {
        name: String,
        value: LitStr,
        span: Span,
    },
    /// `name=(expr)`
    Expr {
        name: String,
        value: Box<Expr>,
        span: Span,
    },
    /// `name=[opt_expr]`
    Opt {
        name: String,
        value: Box<Expr>,
        span: Span,
    },
    /// `flag` or `flag[cond]`
    Bool {
        name: String,
        enabled: Box<Expr>,
        span: Span,
    },
}

fn parse_maud_class_attr(input: ParseStream<'_>) -> syn::Result<MaudAttr> {
    input.parse::<Token![.]>()?;
    if input.peek(syn::token::Paren) {
        let inner;
        parenthesized!(inner in input);
        let expr: Expr = inner.parse()?;
        let cond = if input.peek(syn::token::Bracket) {
            let c;
            bracketed!(c in input);
            Some(Box::new(c.parse::<Expr>()?))
        } else {
            None
        };
        Ok(MaudAttr::ClassExpr {
            expr: Box::new(expr),
            cond,
        })
    } else {
        let (name, _) = parse_css_ident(input)?;
        let cond = if input.peek(syn::token::Bracket) {
            let c;
            bracketed!(c in input);
            Some(Box::new(c.parse::<Expr>()?))
        } else {
            None
        };
        Ok(MaudAttr::ClassLit { name, cond })
    }
}

fn parse_maud_named_attr(input: ParseStream<'_>) -> syn::Result<MaudAttr> {
    let (name, span) = parse_maud_attr_name(input)?;
    if !is_valid_static_attr(&name) {
        return Err(syn::Error::new(
            span,
            format!("invalid HTML attribute name '{name}'"),
        ));
    }
    if input.peek(Token![=]) {
        input.parse::<Token![=]>()?;
        if input.peek(LitStr) {
            let value: LitStr = input.parse()?;
            Ok(MaudAttr::Lit { name, value, span })
        } else if input.peek(syn::token::Paren) {
            let inner;
            parenthesized!(inner in input);
            let value: Expr = inner.parse()?;
            Ok(MaudAttr::Expr {
                name,
                value: Box::new(value),
                span,
            })
        } else if input.peek(syn::token::Bracket) {
            let inner;
            bracketed!(inner in input);
            let value: Expr = inner.parse()?;
            Ok(MaudAttr::Opt {
                name,
                value: Box::new(value),
                span,
            })
        } else {
            Err(input.error(
                "expected string literal, `(expr)`, or `[opt_expr]` after `=` in html! attribute",
            ))
        }
    } else if input.peek(syn::token::Bracket) {
        let inner;
        bracketed!(inner in input);
        let enabled: Expr = inner.parse()?;
        Ok(MaudAttr::Bool {
            name,
            enabled: Box::new(enabled),
            span,
        })
    } else {
        Ok(MaudAttr::Bool {
            name,
            enabled: Box::new(syn::parse_quote!(true)),
            span,
        })
    }
}

/// Parse the target of a `..spread` attribute without letting `syn::Expr` greedily merge a
/// subsequent `..next_spread` into a Rust range expression (`a..b`).
fn parse_spread_expr(input: ParseStream<'_>) -> syn::Result<Expr> {
    if input.peek(Token![&]) {
        let and_token: Token![&] = input.parse()?;
        let mutability: Option<Token![mut]> = input.parse()?;
        let inner = parse_spread_expr(input)?;
        return Ok(Expr::Reference(syn::ExprReference {
            attrs: Vec::new(),
            and_token,
            mutability,
            expr: Box::new(inner),
        }));
    }

    let mut expr = if input.peek(syn::token::Paren) {
        let inner;
        parenthesized!(inner in input);
        inner.parse::<Expr>()?
    } else {
        Expr::Path(input.parse::<syn::ExprPath>()?)
    };

    loop {
        if input.peek(Token![.]) && !input.peek(Token![..]) {
            let dot_token: Token![.] = input.parse()?;
            if input.peek(syn::LitInt) {
                let idx: syn::Index = input.parse()?;
                expr = Expr::Field(syn::ExprField {
                    attrs: Vec::new(),
                    base: Box::new(expr),
                    dot_token,
                    member: syn::Member::Unnamed(idx),
                });
            } else {
                let method: Ident = Ident::parse_any(input)?;
                let turbofish = if input.peek(Token![::]) {
                    Some(input.parse::<syn::AngleBracketedGenericArguments>()?)
                } else {
                    None
                };
                if input.peek(syn::token::Paren) {
                    let args_inner;
                    let paren_token = parenthesized!(args_inner in input);
                    let args = args_inner.parse_terminated(syn::parse::Parse::parse, Token![,])?;
                    expr = Expr::MethodCall(syn::ExprMethodCall {
                        attrs: Vec::new(),
                        receiver: Box::new(expr),
                        dot_token,
                        method,
                        turbofish,
                        paren_token,
                        args,
                    });
                } else if turbofish.is_some() {
                    return Err(input.error("expected `(...)` after turbofish in `..spread`"));
                } else {
                    expr = Expr::Field(syn::ExprField {
                        attrs: Vec::new(),
                        base: Box::new(expr),
                        dot_token,
                        member: syn::Member::Named(method),
                    });
                }
            }
        } else if input.peek(syn::token::Paren) {
            let args_inner;
            let paren_token = parenthesized!(args_inner in input);
            let args = args_inner.parse_terminated(syn::parse::Parse::parse, Token![,])?;
            expr = Expr::Call(syn::ExprCall {
                attrs: Vec::new(),
                func: Box::new(expr),
                paren_token,
                args,
            });
        } else {
            break;
        }
    }

    Ok(expr)
}

/// Parse zero or more Maud-style attributes until `{`, `;`, or end-of-stream.
fn parse_maud_attrs(input: ParseStream<'_>, allow_commas: bool) -> syn::Result<Vec<MaudAttr>> {
    let mut attrs = Vec::new();
    while !input.is_empty() && !input.peek(syn::token::Brace) && !input.peek(Token![;]) {
        if allow_commas && input.peek(Token![,]) {
            let _ = input.parse::<Token![,]>()?;
            continue;
        }
        if input.peek(Token![..]) {
            input.parse::<Token![..]>()?;
            let expr = parse_spread_expr(input)?;
            attrs.push(MaudAttr::Spread(Box::new(expr)));
            continue;
        }
        if input.peek(Token![.]) {
            attrs.push(parse_maud_class_attr(input)?);
            continue;
        }
        if input.peek(Token![#]) {
            let _: Token![#] = input.parse()?;
            if input.peek(syn::token::Paren) {
                let inner;
                parenthesized!(inner in input);
                let expr: Expr = inner.parse()?;
                attrs.push(MaudAttr::IdExpr {
                    expr: Box::new(expr),
                });
            } else {
                let (name, _) = parse_css_ident(input)?;
                attrs.push(MaudAttr::IdLit { name });
            }
            continue;
        }
        attrs.push(parse_maud_named_attr(input)?);
    }
    Ok(attrs)
}

/// Lower one [`MaudAttr`] into an `HtmlAttr` expression.
///
/// When `borrow_exprs` is `true` (inside `html!` closures), dynamic `(expr)` and `[opt]` borrow
/// `&(#expr)` so captured `String` / `Option<String>` values are never moved out of `Fn` closures.
fn lower_maud_attr(attr: &MaudAttr, html: &TokenStream, borrow_exprs: bool) -> TokenStream {
    match attr {
        MaudAttr::ClassLit { name, cond } => {
            let base = quote!(#html::attrs::cls(#name));
            cond.as_ref().map_or(base, |c| {
                quote!(#html::attrs::when_attr(#c, #html::attrs::cls(#name)))
            })
        }
        MaudAttr::ClassExpr { expr, cond } => {
            let val = if borrow_exprs {
                quote!(&(#expr))
            } else {
                quote!(#expr)
            };
            let base = quote!(#html::attrs::attr_value("class", #val));
            cond.as_ref().map_or(base, |c| {
                quote!(#html::attrs::when_attr(#c, #html::attrs::attr_value("class", #val)))
            })
        }
        MaudAttr::IdLit { name } => quote!(#html::attrs::id_attr(#name)),
        MaudAttr::IdExpr { expr } => {
            let val = if borrow_exprs {
                quote!(&(#expr))
            } else {
                quote!(#expr)
            };
            quote!(#html::attrs::attr_value("id", #val))
        }
        MaudAttr::Spread(expr) => {
            if borrow_exprs {
                quote!(&(#expr))
            } else {
                quote!(#expr)
            }
        }
        MaudAttr::Lit { name, value, .. } => {
            if name.eq_ignore_ascii_case("class") {
                quote!(#html::attrs::cls(#value))
            } else if name.eq_ignore_ascii_case("style") {
                quote!(#html::attrs::style(#value))
            } else if let Some(ev) = name
                .strip_prefix("data-on:")
                .or_else(|| name.strip_prefix("DATA-ON:"))
            {
                quote!(#html::attrs::datastar_event(#ev, #value))
            } else if matches!(
                name.to_ascii_lowercase().as_str(),
                "href" | "src" | "action" | "formaction" | "poster" | "cite"
            ) {
                quote!(#html::attrs::url_attr(#name, #value))
            } else {
                quote!(#html::attrs::attr(#name, #value))
            }
        }
        MaudAttr::Expr { name, value, .. } => {
            let val = if borrow_exprs {
                quote!(&(#value))
            } else {
                quote!(#value)
            };
            quote!(#html::attrs::attr_value(#name, #val))
        }
        MaudAttr::Opt { name, value, .. } => {
            let val = if borrow_exprs {
                quote!(&(#value))
            } else {
                quote!(#value)
            };
            quote!(#html::attrs::opt_attr_value(#name, #val))
        }
        MaudAttr::Bool { name, enabled, .. } => {
            quote!(#html::attrs::bool_attr(#name, #enabled))
        }
    }
}

/// Fold a slice of [`MaudAttr`] into nested `AttrPair`s (zero tuple arity limit, zero heap).
fn lower_maud_attr_list(
    attrs: &[MaudAttr],
    html: &TokenStream,
    borrow_exprs: bool,
) -> TokenStream {
    let mut acc = quote!(#html::attrs::NoAttrs);
    for attr in attrs {
        let next = lower_maud_attr(attr, html, borrow_exprs);
        acc = quote!(#html::attrs::AttrPair(#acc, #next));
    }
    acc
}

/// Returns `true` when `attr` on a component invocation is an HTML pass-through attribute
/// belonging to `#[attrs] attrs: HtmlAttrs<'a>` rather than a named component prop.
fn is_component_pass_through_attr(attr: &MaudAttr) -> bool {
    match attr {
        MaudAttr::ClassLit { .. } | MaudAttr::ClassExpr { .. } | MaudAttr::Spread(_) => true,
        MaudAttr::IdLit { .. } | MaudAttr::IdExpr { .. } => false,
        MaudAttr::Lit { name, .. }
        | MaudAttr::Expr { name, .. }
        | MaudAttr::Opt { name, .. }
        | MaudAttr::Bool { name, .. } => {
            let lower = name.to_ascii_lowercase();
            lower == "class"
                || lower == "style"
                || lower == "role"
                || lower == "tabindex"
                || lower.starts_with("data-")
                || lower.starts_with("aria-")
        }
    }
}

/// Returns `true` if `attrs` includes an attribute named `src`.
fn has_src_attr(attrs: &[MaudAttr]) -> bool {
    attrs.iter().any(|attr| match attr {
        MaudAttr::Lit { name, .. }
        | MaudAttr::Expr { name, .. }
        | MaudAttr::Opt { name, .. } => name.eq_ignore_ascii_case("src"),
        MaudAttr::ClassLit { .. }
        | MaudAttr::ClassExpr { .. }
        | MaudAttr::IdLit { .. }
        | MaudAttr::IdExpr { .. }
        | MaudAttr::Spread(_)
        | MaudAttr::Bool { .. } => false,
    })
}

/// One node parsed inside `html! { ... }`.
enum HtmlAst {
    TextLit(LitStr),
    Splice(Box<Expr>),
    Doctype,
    Outlet,
    Flush(Span),
    Await(Box<AwaitAst>),
    ForStream(Box<ForStreamAst>),
    Boundary(Box<BoundaryAst>),
    LetStmt {
        pat: Box<Pat>,
        ty: Option<Box<Type>>,
        init: Box<Expr>,
    },
    Trusted(Box<Expr>),
    Comment(Box<Expr>),
    Display(Box<Expr>),
    Json {
        id: Option<Box<Expr>>,
        value: Box<Expr>,
    },
    LdJson(Box<Expr>),
    NonceMeta(Box<Expr>),
    ScriptSrc(Box<ScriptSrcAst>),
    InlineScript {
        builder: Box<Expr>,
        code: Box<Expr>,
    },
    InlineStyle {
        builder: Box<Expr>,
        css: Box<Expr>,
    },
    Csrf(Box<Expr>),
    Localized {
        catalog: Box<Expr>,
        message: Box<Expr>,
    },
    Shadow {
        mode: Ident,
        delegates_focus: bool,
        clonable: bool,
        serializable: bool,
        children: Vec<Self>,
    },
    If {
        cond: Box<Expr>,
        then_body: Vec<Self>,
        else_body: Option<Vec<Self>>,
    },
    IfLet {
        pat: Box<Pat>,
        expr: Box<Expr>,
        then_body: Vec<Self>,
        else_body: Option<Vec<Self>>,
    },
    For {
        pat: Box<Pat>,
        iter: Box<Expr>,
        body: Vec<Self>,
    },
    Match {
        expr: Box<Expr>,
        arms: Vec<HtmlMatchArm>,
    },
    Element {
        tag: String,
        span: Span,
        attrs: Vec<MaudAttr>,
        children: Option<Vec<Self>>,
    },
    Component {
        path: Path,
        attrs: Vec<MaudAttr>,
        children: Option<Vec<Self>>,
    },
}

/// Parsed `@await pat = effect_expr { body... }`.
struct AwaitAst {
    span: Span,
    pat: Pat,
    effect: Expr,
    body: Vec<HtmlAst>,
}

/// Parsed `@for_stream pat in stream_expr { body... }`.
struct ForStreamAst {
    span: Span,
    pat: Pat,
    stream: Expr,
    body: Vec<HtmlAst>,
}

/// Parsed `@boundary slot="..." load=(...) [timeout=(...)] [tag="..."] { ok(...) => ... [timeout => ...] err(...) => ... }`.
struct BoundaryAst {
    span: Span,
    slot: BoundarySlot,
    load: Expr,
    timeout: Option<Expr>,
    wrapper_tag: Option<String>,
    ok_pat: Pat,
    ok_body: Vec<HtmlAst>,
    timeout_body: Option<Vec<HtmlAst>>,
    err_pat: Pat,
    err_body: Vec<HtmlAst>,
}

/// Static or dynamic `slot` name on a `@boundary` directive.
enum BoundarySlot {
    Lit(LitStr),
    Expr(Box<Expr>),
}

/// Boxed payload for `@script_src(...)` directive.
struct ScriptSrcAst {
    builder: Expr,
    src: Expr,
    is_module: Expr,
    defer: Expr,
}

/// One arm of `@match`.
struct HtmlMatchArm {
    pat: Pat,
    guard: Option<Expr>,
    body: Vec<HtmlAst>,
}

/// Check if the upcoming token stream starts a `PascalCase` component path (`Card`, `ui::Card`).
fn is_component_start(input: ParseStream<'_>) -> bool {
    let fork = input.fork();
    let Ok(first) = Ident::parse_any(&fork) else {
        return false;
    };
    let mut last = first;
    while fork.peek(Token![::]) {
        if fork.parse::<Token![::]>().is_err() {
            return false;
        }
        match Ident::parse_any(&fork) {
            Ok(seg) => last = seg,
            Err(_) => return false,
        }
    }
    let name = last.to_string();
    name.chars().next().is_some_and(|c| c.is_ascii_uppercase())
}

/// Parse sibling nodes until end of the current brace group / token stream.
fn parse_html_nodes(input: ParseStream<'_>) -> syn::Result<Vec<HtmlAst>> {
    let mut nodes = Vec::new();
    while !input.is_empty() {
        nodes.push(parse_html_node(input)?);
    }
    Ok(nodes)
}

/// Parse one [`HtmlAst`] node.
fn parse_html_node(input: ParseStream<'_>) -> syn::Result<HtmlAst> {
    if input.peek(LitStr) {
        return Ok(HtmlAst::TextLit(input.parse()?));
    }
    if input.peek(syn::token::Paren) {
        let content;
        parenthesized!(content in input);
        let expr: Expr = content.parse()?;
        return Ok(HtmlAst::Splice(Box::new(expr)));
    }
    if input.peek(Token![@]) {
        return parse_directive(input);
    }
    if input.peek(Token![.]) || input.peek(Token![#]) {
        let span = input.span();
        return parse_element_tail("div".to_owned(), span, input);
    }
    if is_component_start(input) {
        return parse_component(input);
    }
    let (tag, span) = parse_tag_name(input)?;
    if !is_valid_static_tag(&tag) {
        return Err(syn::Error::new(
            span,
            format!("invalid HTML tag name '{tag}'"),
        ));
    }
    parse_element_tail(tag, span, input)
}

/// Parse attributes and `{ children }` or `;` for an HTML element whose tag name is already parsed.
fn parse_element_tail(tag: String, span: Span, input: ParseStream<'_>) -> syn::Result<HtmlAst> {
    let attrs = parse_maud_attrs(input, false)?;
    let children = if input.peek(syn::token::Brace) {
        if is_void_tag_name(&tag) {
            return Err(syn::Error::new(
                span,
                format!("void HTML element '<{tag}>' cannot have children (terminate with `;`)"),
            ));
        }
        let content;
        braced!(content in input);
        Some(parse_html_nodes(&content)?)
    } else if input.peek(Token![;]) {
        let _ = input.parse::<Token![;]>()?;
        None
    } else {
        return Err(input.error(format!(
            "expected `{{ ... }}` or `;` after `<{tag}>` attributes"
        )));
    };

    if tag.eq_ignore_ascii_case("textarea")
        && let Some(ref child_nodes) = children
    {
        if child_nodes.len() > 1 {
            return Err(syn::Error::new(
                span,
                "<textarea> accepts at most one escaped text value",
            ));
        }
        for child in child_nodes {
            if !matches!(
                child,
                HtmlAst::TextLit(_) | HtmlAst::Splice(_) | HtmlAst::Display(_)
            ) {
                return Err(syn::Error::new(
                    span,
                    "<textarea> cannot contain child elements or trusted HTML; provide escaped text only",
                ));
            }
        }
    }

    if tag.eq_ignore_ascii_case("style") {
        return Err(syn::Error::new(
            span,
            "use `@inline_style(builder, css)` for safe CSP-enforced `<style>`",
        ));
    }
    if tag.eq_ignore_ascii_case("script") && (children.is_some() || !has_src_attr(&attrs)) {
        return Err(syn::Error::new(
            span,
            "inline `<script>` must use `@json(...)`, `@inline_script(builder, code)`, or `@script_src(builder, src, ...)`; direct `script` requires a `src` attribute and `;`",
        ));
    }

    Ok(HtmlAst::Element {
        tag,
        span,
        attrs,
        children,
    })
}

/// Parse an inline `PascalCase` component invocation (`Card.featured #id heading="Hi" { ... }` or `Badge text="ok";`).
fn parse_component(input: ParseStream<'_>) -> syn::Result<HtmlAst> {
    let path: Path = input.parse()?;
    let attrs = parse_maud_attrs(input, false)?;
    let children = if input.peek(syn::token::Brace) {
        let content;
        braced!(content in input);
        Some(parse_html_nodes(&content)?)
    } else if input.peek(Token![;]) {
        let _ = input.parse::<Token![;]>()?;
        None
    } else {
        return Err(input.error("expected `{ ... }` or `;` after component attributes"));
    };
    Ok(HtmlAst::Component {
        path,
        attrs,
        children,
    })
}

/// Parse `@json(...)` directive arguments.
fn parse_json_directive(input: ParseStream<'_>) -> syn::Result<HtmlAst> {
    let content;
    parenthesized!(content in input);
    let fork = content.fork();
    if fork.call(Ident::parse_any).is_ok_and(|id| id == "id") && fork.peek(Token![:]) {
        let _ = Ident::parse_any(&content)?;
        content.parse::<Token![:]>()?;
        let id_expr: Expr = content.parse()?;
        content.parse::<Token![,]>()?;
        let val_label = Ident::parse_any(&content)?;
        if val_label != "value" {
            return Err(syn::Error::new(
                val_label.span(),
                "expected `value:` after `id:` in `@json`",
            ));
        }
        content.parse::<Token![:]>()?;
        let value: Expr = content.parse()?;
        if content.peek(Token![,]) {
            let _ = content.parse::<Token![,]>()?;
        }
        Ok(HtmlAst::Json {
            id: Some(Box::new(id_expr)),
            value: Box::new(value),
        })
    } else {
        let value: Expr = content.parse()?;
        Ok(HtmlAst::Json {
            id: None,
            value: Box::new(value),
        })
    }
}

/// Parse `@script_src(...)` directive arguments.
fn parse_script_src_directive(input: ParseStream<'_>) -> syn::Result<HtmlAst> {
    let content;
    parenthesized!(content in input);
    let builder: Expr = content.parse()?;
    content.parse::<Token![,]>()?;
    let src: Expr = content.parse()?;
    let (is_module, defer) = if content.peek(Token![,]) {
        content.parse::<Token![,]>()?;
        let m: Expr = content.parse()?;
        let d: Expr = if content.peek(Token![,]) {
            content.parse::<Token![,]>()?;
            content.parse()?
        } else {
            syn::parse_quote!(false)
        };
        (m, d)
    } else {
        (syn::parse_quote!(false), syn::parse_quote!(false))
    };
    Ok(HtmlAst::ScriptSrc(Box::new(ScriptSrcAst {
        builder,
        src,
        is_module,
        defer,
    })))
}

/// Parse `@shadow(open|closed [, flags...]) { ... }`.
fn parse_shadow_directive(input: ParseStream<'_>) -> syn::Result<HtmlAst> {
    let opts;
    parenthesized!(opts in input);
    let mode: Ident = opts.parse()?;
    if mode != "open" && mode != "closed" {
        return Err(syn::Error::new(
            mode.span(),
            "@shadow mode must be `open` or `closed`",
        ));
    }
    let mut delegates_focus = false;
    let mut clonable = false;
    let mut serializable = false;
    while opts.peek(Token![,]) {
        opts.parse::<Token![,]>()?;
        if opts.is_empty() {
            break;
        }
        let flag: Ident = opts.parse()?;
        match flag.to_string().as_str() {
            "delegates_focus" => delegates_focus = true,
            "clonable" => clonable = true,
            "serializable" => serializable = true,
            other => {
                return Err(syn::Error::new(
                    flag.span(),
                    format!("unknown @shadow option '{other}'"),
                ));
            }
        }
    }
    let body;
    braced!(body in input);
    let children = parse_html_nodes(&body)?;
    Ok(HtmlAst::Shadow {
        mode,
        delegates_focus,
        clonable,
        serializable,
        children,
    })
}

struct BoundaryArms {
    ok_pat: Pat,
    ok_body: Vec<HtmlAst>,
    timeout_body: Option<Vec<HtmlAst>>,
    err_pat: Pat,
    err_body: Vec<HtmlAst>,
}

fn parse_boundary_arms(span: Span, body_content: ParseStream<'_>) -> syn::Result<BoundaryArms> {
    let mut ok_arm: Option<(Pat, Vec<HtmlAst>)> = None;
    let mut timeout_arm: Option<Vec<HtmlAst>> = None;
    let mut err_arm: Option<(Pat, Vec<HtmlAst>)> = None;

    while !body_content.is_empty() {
        let arm_key: Ident = Ident::parse_any(body_content)?;
        match arm_key.to_string().as_str() {
            "ok" => {
                let pat_inner;
                parenthesized!(pat_inner in body_content);
                let pat = Pat::parse_multi_with_leading_vert(&pat_inner)?;
                body_content.parse::<Token![=>]>()?;
                let nodes = parse_arm_body(body_content)?;
                ok_arm = Some((pat, nodes));
            }
            "timeout" => {
                body_content.parse::<Token![=>]>()?;
                let nodes = parse_arm_body(body_content)?;
                timeout_arm = Some(nodes);
            }
            "err" => {
                let pat_inner;
                parenthesized!(pat_inner in body_content);
                let pat = Pat::parse_multi_with_leading_vert(&pat_inner)?;
                body_content.parse::<Token![=>]>()?;
                let nodes = parse_arm_body(body_content)?;
                err_arm = Some((pat, nodes));
            }
            other => {
                return Err(syn::Error::new(
                    arm_key.span(),
                    format!("unknown @boundary arm '{other}'; expected `ok(...)`, `timeout`, or `err(...)`"),
                ));
            }
        }
        if body_content.peek(Token![,]) {
            let _ = body_content.parse::<Token![,]>()?;
        }
    }

    let (ok_pat, ok_body) =
        ok_arm.ok_or_else(|| syn::Error::new(span, "@boundary requires an `ok(pat) => ...` arm"))?;
    let (err_pat, err_body) = err_arm
        .ok_or_else(|| syn::Error::new(span, "@boundary requires an `err(pat) => ...` arm"))?;
    Ok(BoundaryArms {
        ok_pat,
        ok_body,
        timeout_body: timeout_arm,
        err_pat,
        err_body,
    })
}

/// Parse `@boundary slot="..." load=(...) [timeout=(...)] [tag="div"] { ok(...) => ... [timeout => ...] err(...) => ... }`.
fn parse_boundary_directive(span: Span, input: ParseStream<'_>) -> syn::Result<HtmlAst> {
    let mut slot: Option<BoundarySlot> = None;
    let mut load: Option<Expr> = None;
    let mut timeout: Option<Expr> = None;
    let mut wrapper_tag: Option<String> = None;

    while !input.peek(syn::token::Brace) {
        let key: Ident = Ident::parse_any(input)?;
        input.parse::<Token![=]>()?;
        match key.to_string().as_str() {
            "slot" => {
                if input.peek(LitStr) {
                    slot = Some(BoundarySlot::Lit(input.parse()?));
                } else if input.peek(syn::token::Paren) {
                    let inner;
                    parenthesized!(inner in input);
                    slot = Some(BoundarySlot::Expr(Box::new(inner.parse()?)));
                } else {
                    return Err(input.error("expected string literal or `(expr)` after `slot=`"));
                }
            }
            "load" => {
                let inner;
                parenthesized!(inner in input);
                load = Some(inner.parse()?);
            }
            "timeout" => {
                let inner;
                parenthesized!(inner in input);
                timeout = Some(inner.parse()?);
            }
            "tag" => {
                let lit: LitStr = input.parse()?;
                let tag_name = lit.value();
                if !is_valid_static_tag(&tag_name) || is_void_tag_name(&tag_name) {
                    return Err(syn::Error::new(
                        lit.span(),
                        format!("invalid container tag '{tag_name}' for @boundary"),
                    ));
                }
                wrapper_tag = Some(tag_name);
            }
            other => {
                return Err(syn::Error::new(
                    key.span(),
                    format!("unknown @boundary option '{other}'; expected `slot`, `load`, `timeout`, or `tag`"),
                ));
            }
        }
    }

    let slot = slot.ok_or_else(|| syn::Error::new(span, "@boundary requires `slot=\"...\"`"))?;
    let load = load.ok_or_else(|| syn::Error::new(span, "@boundary requires `load=(effect)`"))?;

    let body_content;
    braced!(body_content in input);
    let arms = parse_boundary_arms(span, &body_content)?;
    if timeout.is_some() && arms.timeout_body.is_none() {
        return Err(syn::Error::new(
            span,
            "@boundary with `timeout=(duration)` requires a `timeout => ...` fallback arm",
        ));
    }
    if timeout.is_none() && arms.timeout_body.is_some() {
        return Err(syn::Error::new(
            span,
            "@boundary with `timeout => ...` arm requires `timeout=(duration)`",
        ));
    }

    Ok(HtmlAst::Boundary(Box::new(BoundaryAst {
        span,
        slot,
        load,
        timeout,
        wrapper_tag,
        ok_pat: arms.ok_pat,
        ok_body: arms.ok_body,
        timeout_body: arms.timeout_body,
        err_pat: arms.err_pat,
        err_body: arms.err_body,
    })))
}

/// Parse the right-hand side of a `@match` or `@boundary` arm (`{ nodes... }` or single node).
fn parse_arm_body(input: ParseStream<'_>) -> syn::Result<Vec<HtmlAst>> {
    if input.peek(syn::token::Brace) {
        let block;
        braced!(block in input);
        parse_html_nodes(&block)
    } else {
        Ok(vec![parse_html_node(input)?])
    }
}

/// Parse two parenthesized expressions `(first, second)`.
fn parse_two_paren_exprs(input: ParseStream<'_>) -> syn::Result<(Box<Expr>, Box<Expr>)> {
    let content;
    parenthesized!(content in input);
    let first: Expr = content.parse()?;
    content.parse::<Token![,]>()?;
    let second: Expr = content.parse()?;
    if content.peek(Token![,]) {
        let _ = content.parse::<Token![,]>()?;
    }
    Ok((Box::new(first), Box::new(second)))
}

/// Parse `@if` / `@if let` inside `html!`.
fn parse_at_if(input: ParseStream<'_>) -> syn::Result<HtmlAst> {
    if input.peek(Token![let]) {
        input.parse::<Token![let]>()?;
        let pat = Pat::parse_multi_with_leading_vert(input)?;
        input.parse::<Token![=]>()?;
        let expr = Expr::parse_without_eager_brace(input)?;
        let then_content;
        braced!(then_content in input);
        let then_body = parse_html_nodes(&then_content)?;
        let else_body = parse_optional_else(input)?;
        Ok(HtmlAst::IfLet {
            pat: Box::new(pat),
            expr: Box::new(expr),
            then_body,
            else_body,
        })
    } else {
        let cond = Expr::parse_without_eager_brace(input)?;
        let then_content;
        braced!(then_content in input);
        let then_body = parse_html_nodes(&then_content)?;
        let else_body = parse_optional_else(input)?;
        Ok(HtmlAst::If {
            cond: Box::new(cond),
            then_body,
            else_body,
        })
    }
}

/// Parse optional `@else { ... }`, `else { ... }`, `@else if ...`, or `else if ...`.
fn parse_optional_else(input: ParseStream<'_>) -> syn::Result<Option<Vec<HtmlAst>>> {
    let is_at_else = input.peek(Token![@]) && input.peek2(Token![else]);
    let is_bare_else = input.peek(Token![else]);
    if !is_at_else && !is_bare_else {
        return Ok(None);
    }
    if is_at_else {
        input.parse::<Token![@]>()?;
    }
    input.parse::<Token![else]>()?;
    if input.peek(Token![if]) {
        input.parse::<Token![if]>()?;
        Ok(Some(vec![parse_at_if(input)?]))
    } else {
        let else_content;
        braced!(else_content in input);
        Ok(Some(parse_html_nodes(&else_content)?))
    }
}

/// Parse `@for pat in iter { ... }`.
fn parse_at_for(input: ParseStream<'_>) -> syn::Result<HtmlAst> {
    let pat = Pat::parse_multi_with_leading_vert(input)?;
    input.parse::<Token![in]>()?;
    let iter = Expr::parse_without_eager_brace(input)?;
    let body_content;
    braced!(body_content in input);
    let body = parse_html_nodes(&body_content)?;
    Ok(HtmlAst::For {
        pat: Box::new(pat),
        iter: Box::new(iter),
        body,
    })
}

/// Parse `@match expr { pat [if guard] => body, ... }`.
fn parse_at_match(input: ParseStream<'_>) -> syn::Result<HtmlAst> {
    let expr = Expr::parse_without_eager_brace(input)?;
    let arms_content;
    braced!(arms_content in input);
    let mut arms = Vec::new();
    while !arms_content.is_empty() {
        let pat = Pat::parse_multi_with_leading_vert(&arms_content)?;
        let guard = if arms_content.peek(Token![if]) {
            arms_content.parse::<Token![if]>()?;
            Some(arms_content.parse::<Expr>()?)
        } else {
            None
        };
        arms_content.parse::<Token![=>]>()?;
        let body = parse_arm_body(&arms_content)?;
        if arms_content.peek(Token![,]) {
            arms_content.parse::<Token![,]>()?;
        }
        arms.push(HtmlMatchArm { pat, guard, body });
    }
    Ok(HtmlAst::Match {
        expr: Box::new(expr),
        arms,
    })
}

fn parse_at_let(input: ParseStream<'_>) -> syn::Result<HtmlAst> {
    let pat = Pat::parse_single(input)?;
    let ty = if input.peek(Token![:]) {
        input.parse::<Token![:]>()?;
        Some(Box::new(input.parse::<Type>()?))
    } else {
        None
    };
    input.parse::<Token![=]>()?;
    let init: Expr = input.parse()?;
    input.parse::<Token![;]>()?;
    Ok(HtmlAst::LetStmt {
        pat: Box::new(pat),
        ty,
        init: Box::new(init),
    })
}

fn parse_at_await(span: Span, input: ParseStream<'_>) -> syn::Result<HtmlAst> {
    let pat = Pat::parse_multi_with_leading_vert(input)?;
    input.parse::<Token![=]>()?;
    let effect = Expr::parse_without_eager_brace(input)?;
    let body_content;
    braced!(body_content in input);
    let body = parse_html_nodes(&body_content)?;
    Ok(HtmlAst::Await(Box::new(AwaitAst {
        span,
        pat,
        effect,
        body,
    })))
}

fn parse_at_for_stream(span: Span, input: ParseStream<'_>) -> syn::Result<HtmlAst> {
    let pat = Pat::parse_multi_with_leading_vert(input)?;
    input.parse::<Token![in]>()?;
    let stream = Expr::parse_without_eager_brace(input)?;
    let body_content;
    braced!(body_content in input);
    let body = parse_html_nodes(&body_content)?;
    Ok(HtmlAst::ForStream(Box::new(ForStreamAst {
        span,
        pat,
        stream,
        body,
    })))
}

/// Parse `@directive` constructs inside `html! { ... }`.
fn parse_directive(input: ParseStream<'_>) -> syn::Result<HtmlAst> {
    input.parse::<Token![@]>()?;
    let name: Ident = Ident::parse_any(input)?;
    let span = name.span();
    match name.to_string().as_str() {
        "doctype" => Ok(HtmlAst::Doctype),
        "outlet" => Ok(HtmlAst::Outlet),
        "flush" => Ok(HtmlAst::Flush(span)),
        "if" => parse_at_if(input),
        "for" => parse_at_for(input),
        "match" => parse_at_match(input),
        "let" => parse_at_let(input),
        "await" => parse_at_await(span, input),
        "for_stream" => parse_at_for_stream(span, input),
        "boundary" => parse_boundary_directive(span, input),
        "trusted" => {
            let content;
            parenthesized!(content in input);
            Ok(HtmlAst::Trusted(Box::new(content.parse()?)))
        }
        "comment" => {
            let content;
            parenthesized!(content in input);
            Ok(HtmlAst::Comment(Box::new(content.parse()?)))
        }
        "display" => {
            let content;
            parenthesized!(content in input);
            Ok(HtmlAst::Display(Box::new(content.parse()?)))
        }
        "json" => parse_json_directive(input),
        "ld_json" => {
            let content;
            parenthesized!(content in input);
            Ok(HtmlAst::LdJson(Box::new(content.parse()?)))
        }
        "nonce_meta" => {
            let content;
            parenthesized!(content in input);
            Ok(HtmlAst::NonceMeta(Box::new(content.parse()?)))
        }
        "script_src" => parse_script_src_directive(input),
        "inline_script" => {
            let (builder, code) = parse_two_paren_exprs(input)?;
            Ok(HtmlAst::InlineScript { builder, code })
        }
        "inline_style" => {
            let (builder, css) = parse_two_paren_exprs(input)?;
            Ok(HtmlAst::InlineStyle { builder, css })
        }
        "csrf" => {
            let content;
            parenthesized!(content in input);
            Ok(HtmlAst::Csrf(Box::new(content.parse()?)))
        }
        "localized" => {
            let (catalog, message) = parse_two_paren_exprs(input)?;
            Ok(HtmlAst::Localized { catalog, message })
        }
        "shadow" => parse_shadow_directive(input),
        other => Err(syn::Error::new(
            span,
            format!("unknown html! directive '@{other}'"),
        )),
    }
}

// ---------------------------------------------------------------------------
// AST inspection (synchronous vs progressive streaming vs DSD Suspense)
// ---------------------------------------------------------------------------

/// Scan `nodes` for the presence of progressive streaming (`@flush`/`@await`/`@for_stream`)
/// or Suspense (`@boundary`) directives.
fn scan_modes(nodes: &[HtmlAst]) -> (Option<Span>, Option<Span>) {
    let mut prog: Option<Span> = None;
    let mut bound: Option<Span> = None;
    for node in nodes {
        let (p, b) = scan_node_mode(node);
        if prog.is_none() {
            prog = p;
        }
        if bound.is_none() {
            bound = b;
        }
    }
    (prog, bound)
}

fn scan_node_mode(node: &HtmlAst) -> (Option<Span>, Option<Span>) {
    match node {
        HtmlAst::Flush(sp) => (Some(*sp), None),
        HtmlAst::Await(a) => (Some(a.span), None),
        HtmlAst::ForStream(f) => (Some(f.span), None),
        HtmlAst::Boundary(b) => (None, Some(b.span)),
        HtmlAst::Shadow { children, .. } => scan_modes(children),
        HtmlAst::If {
            then_body,
            else_body,
            ..
        }
        | HtmlAst::IfLet {
            then_body,
            else_body,
            ..
        } => {
            let (p1, b1) = scan_modes(then_body);
            let (p2, b2) = else_body.as_deref().map_or((None, None), scan_modes);
            (p1.or(p2), b1.or(b2))
        }
        HtmlAst::For { body, .. } => scan_modes(body),
        HtmlAst::Match { arms, .. } => {
            let mut p = None;
            let mut b = None;
            for arm in arms {
                let (ap, ab) = scan_modes(&arm.body);
                if p.is_none() {
                    p = ap;
                }
                if b.is_none() {
                    b = ab;
                }
            }
            (p, b)
        }
        HtmlAst::Element { children, .. } | HtmlAst::Component { children, .. } => {
            children.as_deref().map_or((None, None), scan_modes)
        }
        HtmlAst::TextLit(_)
        | HtmlAst::Splice(_)
        | HtmlAst::Doctype
        | HtmlAst::Outlet
        | HtmlAst::LetStmt { .. }
        | HtmlAst::Trusted(_)
        | HtmlAst::Comment(_)
        | HtmlAst::Display(_)
        | HtmlAst::Json { .. }
        | HtmlAst::LdJson(_)
        | HtmlAst::NonceMeta(_)
        | HtmlAst::ScriptSrc(_)
        | HtmlAst::InlineScript { .. }
        | HtmlAst::InlineStyle { .. }
        | HtmlAst::Csrf(_)
        | HtmlAst::Localized { .. } => (None, None),
    }
}

// ---------------------------------------------------------------------------
// Synchronous HtmlWriter lowering
// ---------------------------------------------------------------------------

/// Lower a list of synchronous [`HtmlAst`] sibling nodes into statements on `writer`.
fn lower_nodes(nodes: &[HtmlAst], writer: &Ident, html: &TokenStream) -> syn::Result<TokenStream> {
    let mut stmts = Vec::with_capacity(nodes.len());
    for node in nodes {
        stmts.push(lower_node(node, writer, html)?);
    }
    Ok(quote!(#(#stmts)*))
}

/// Hoist borrowed attribute expressions into block-scoped `let` bindings so Rust extends
/// temporary lifetimes (e.g. `target=[cond.then_some("_blank")]`, `aria-label=(format!(...))`)
/// across the entire component render block without moving non-`Copy` captures out of `Fn`.
fn lower_component_pass_attr(
    attr: &MaudAttr,
    html: &TokenStream,
    temp_bindings: &mut Vec<TokenStream>,
) -> TokenStream {
    let mut hoist = |expr: &Expr| -> Ident {
        let ident = quote::format_ident!(
            "__html_comp_tmp_{}",
            temp_bindings.len(),
            span = Span::mixed_site()
        );
        temp_bindings.push(quote!(let #ident = &(#expr);));
        ident
    };
    match attr {
        MaudAttr::ClassExpr { expr, cond } => {
            let tmp = hoist(expr);
            let base = quote!(#html::attrs::attr_value("class", #tmp));
            cond.as_ref().map_or(base, |c| {
                quote!(#html::attrs::when_attr(#c, #html::attrs::attr_value("class", #tmp)))
            })
        }
        MaudAttr::IdExpr { expr } => {
            let tmp = hoist(expr);
            quote!(#html::attrs::attr_value("id", #tmp))
        }
        MaudAttr::Spread(expr) => {
            let tmp = hoist(expr);
            quote!(#tmp)
        }
        MaudAttr::Expr { name, value, .. } => {
            let tmp = hoist(value);
            quote!(#html::attrs::attr_value(#name, #tmp))
        }
        MaudAttr::Opt { name, value, .. } => {
            let tmp = hoist(value);
            quote!(#html::attrs::opt_attr_value(#name, #tmp))
        }
        MaudAttr::ClassLit { .. }
        | MaudAttr::IdLit { .. }
        | MaudAttr::Lit { .. }
        | MaudAttr::Bool { .. } => lower_maud_attr(attr, html, true),
    }
}

/// Lower one inline component invocation (`AppShell.dark title="Orders" { ... }`).
fn lower_component(
    path: &Path,
    attrs: &[MaudAttr],
    children: Option<&[HtmlAst]>,
    writer: &Ident,
    html: &TokenStream,
) -> syn::Result<TokenStream> {
    let mut pass_attrs = Vec::new();
    let mut temp_bindings = Vec::new();
    let mut prop_calls = Vec::new();

    for attr in attrs {
        if is_component_pass_through_attr(attr) {
            pass_attrs.push(attr);
            continue;
        }
        match attr {
            MaudAttr::IdLit { name } => {
                prop_calls.push(quote!(.id(#name)));
            }
            MaudAttr::IdExpr { expr } => {
                prop_calls.push(quote!(.id(#expr)));
            }
            MaudAttr::Lit { name, value, span } => {
                let method = prop_method_ident(name, *span)?;
                prop_calls.push(quote!(.#method(#value)));
            }
            MaudAttr::Expr { name, value, span } => {
                let method = prop_method_ident(name, *span)?;
                prop_calls.push(quote!(.#method(#value)));
            }
            MaudAttr::Opt { name, value, span } => {
                let method = prop_method_ident(name, *span)?;
                let tmp = quote::format_ident!(
                    "__html_comp_tmp_{}",
                    temp_bindings.len(),
                    span = Span::mixed_site()
                );
                temp_bindings.push(quote!(let #tmp = &(#value);));
                prop_calls.push(quote!(.#method(#tmp)));
            }
            MaudAttr::Bool {
                name,
                enabled,
                span,
            } => {
                let method = prop_method_ident(name, *span)?;
                prop_calls.push(quote!(.#method(#enabled)));
            }
            MaudAttr::ClassLit { .. } | MaudAttr::ClassExpr { .. } | MaudAttr::Spread(_) => {}
        }
    }

    let (attrs_binding, attrs_call) = if pass_attrs.is_empty() {
        (quote!(), quote!())
    } else {
        let mut acc = quote!(#html::attrs::NoAttrs);
        for a in pass_attrs {
            let next = lower_component_pass_attr(a, html, &mut temp_bindings);
            acc = quote!(#html::attrs::AttrPair(#acc, #next));
        }
        let attrs_ident = Ident::new("__html_comp_attrs", Span::mixed_site());
        (
            quote!(let #attrs_ident = #acc;),
            quote!(.attrs(#html::attrs::HtmlAttrs::from_attr(&#attrs_ident))),
        )
    };

    if let Some(child_nodes) = children {
        let child_w = Ident::new("__html_comp_w", Span::mixed_site());
        let children_ts = lower_nodes(child_nodes, &child_w, html)?;
        let child_ident = Ident::new("__html_comp_children", Span::mixed_site());
        Ok(quote! {
            {
                #(#temp_bindings)*
                #attrs_binding
                let #child_ident = #html::compose::block(
                    |#child_w: &mut #html::compose::HtmlWriter<'_, '_>| {
                        #children_ts
                    },
                );
                #path::builder()
                    #attrs_call
                    #(#prop_calls)*
                    .render_children(
                        #html::compose::HtmlRef::from_node(&#child_ident),
                        #writer.sink_mut(),
                    );
            }
        })
    } else {
        Ok(quote! {
            {
                #(#temp_bindings)*
                #attrs_binding
                #path::builder()
                    #attrs_call
                    #(#prop_calls)*
                    .render(#writer.sink_mut());
            }
        })
    }
}

/// Lower an [`HtmlAst::Element`] into typed void, external `<script>`, `<textarea>`, container, or custom element calls.
fn lower_element(
    tag: &str,
    attrs: &[MaudAttr],
    children: Option<&[HtmlAst]>,
    writer: &Ident,
    html: &TokenStream,
) -> syn::Result<TokenStream> {
    let attrs_ts = lower_maud_attr_list(attrs, html, true);
    if is_void_tag_name(tag) {
        let tag_fn = void_tag_constructor(tag, html);
        return Ok(quote!(#writer.emit(&(#tag_fn).attrs(#attrs_ts));));
    }
    if tag.eq_ignore_ascii_case("script") {
        return Ok(quote!(#writer.emit(&#html::tags::external_script().attrs(#attrs_ts));));
    }
    if tag.eq_ignore_ascii_case("textarea") {
        let first_child = children.and_then(<[HtmlAst]>::first);
        return Ok(first_child.map_or_else(
            || quote!(#writer.emit(&#html::tags::textarea().attrs(#attrs_ts));),
            |first| match first {
                HtmlAst::TextLit(lit) => {
                    quote!(#writer.emit(&#html::tags::textarea().attrs(#attrs_ts).value(#lit));)
                }
                HtmlAst::Splice(expr) => {
                    quote!(#writer.emit(&#html::tags::textarea().attrs(#attrs_ts).value(#expr));)
                }
                HtmlAst::Display(expr) => {
                    quote!(#writer.emit(&#html::tags::textarea().attrs(#attrs_ts).value_display(#expr));)
                }
                HtmlAst::Doctype
                | HtmlAst::Outlet
                | HtmlAst::Flush(_)
                | HtmlAst::Await(_)
                | HtmlAst::ForStream(_)
                | HtmlAst::Boundary(_)
                | HtmlAst::LetStmt { .. }
                | HtmlAst::Trusted(_)
                | HtmlAst::Comment(_)
                | HtmlAst::Json { .. }
        | HtmlAst::LdJson(_)
                | HtmlAst::NonceMeta(_)
                | HtmlAst::ScriptSrc(_)
                | HtmlAst::InlineScript { .. }
                | HtmlAst::InlineStyle { .. }
                | HtmlAst::Csrf(_)
                | HtmlAst::Localized { .. }
                | HtmlAst::Shadow { .. }
                | HtmlAst::If { .. }
                | HtmlAst::IfLet { .. }
                | HtmlAst::For { .. }
                | HtmlAst::Match { .. }
                | HtmlAst::Element { .. }
                | HtmlAst::Component { .. } => quote!(),
            },
        ));
    }
    if let Some(tag_fn) = container_tag_constructor(tag, html) {
        let body_w = Ident::new("__html_el_w", Span::mixed_site());
        let inner_ts = match children {
            Some(nodes) => lower_nodes(nodes, &body_w, html)?,
            None => quote!(),
        };
        return Ok(quote! {
            #writer.open((#tag_fn).attrs(#attrs_ts), |#body_w| {
                #inner_ts
            });
        });
    }
    let body_w = Ident::new("__html_custom_w", Span::mixed_site());
    let inner_ts = match children {
        Some(nodes) => lower_nodes(nodes, &body_w, html)?,
        None => quote!(),
    };
    Ok(quote! {
        #writer.emit(
            &#html::tags::custom_element(#tag)
                .attrs(#attrs_ts)
                .children(#html::compose::block(
                    |#body_w: &mut #html::compose::HtmlWriter<'_, '_>| {
                        #inner_ts
                    },
                )),
        );
    })
}

fn lower_shadow_node(
    mode: &Ident,
    flags: (bool, bool, bool),
    children: &[HtmlAst],
    writer: &Ident,
    html: &TokenStream,
) -> syn::Result<TokenStream> {
    let (delegates_focus, clonable, serializable) = flags;
    let mode_ts = if mode == "open" {
        quote!(#html::elements::ShadowRootMode::Open)
    } else {
        quote!(#html::elements::ShadowRootMode::Closed)
    };
    let body_w = Ident::new("__html_shadow_w", Span::mixed_site());
    let inner = lower_nodes(children, &body_w, html)?;
    Ok(quote! {
        #writer.emit(
            &#html::tags::shadow_root(
                #mode_ts,
                #html::compose::block(
                    |#body_w: &mut #html::compose::HtmlWriter<'_, '_>| {
                        #inner
                    },
                ),
            )
            .delegates_focus(#delegates_focus)
            .clonable(#clonable)
            .serializable(#serializable),
        );
    })
}

fn lower_match_node(
    expr: &Expr,
    arms: &[HtmlMatchArm],
    writer: &Ident,
    html: &TokenStream,
) -> syn::Result<TokenStream> {
    let mut arm_ts = Vec::with_capacity(arms.len());
    for arm in arms {
        let pat = &arm.pat;
        let guard = arm.guard.as_ref().map(|g| quote!(if #g));
        let body_ts = lower_nodes(&arm.body, writer, html)?;
        arm_ts.push(quote!(#pat #guard => { #body_ts }));
    }
    Ok(quote!(match #expr { #(#arm_ts)* }))
}

fn lower_branch(
    header: &TokenStream,
    then_body: &[HtmlAst],
    else_body: Option<&[HtmlAst]>,
    writer: &Ident,
    html: &TokenStream,
) -> syn::Result<TokenStream> {
    let then_ts = lower_nodes(then_body, writer, html)?;
    match else_body {
        Some(else_nodes) => {
            let else_ts = lower_nodes(else_nodes, writer, html)?;
            Ok(quote!(#header { #then_ts } else { #else_ts }))
        }
        None => Ok(quote!(#header { #then_ts })),
    }
}

/// Lower one synchronous [`HtmlAst`] node into [`effect_html::compose::HtmlWriter`] statements.
fn lower_node(node: &HtmlAst, writer: &Ident, html: &TokenStream) -> syn::Result<TokenStream> {
    match node {
        HtmlAst::TextLit(lit) => Ok(quote!(#writer.text(#lit);)),
        HtmlAst::Splice(expr) => Ok(quote!(#writer.emit(&(#expr));)),
        HtmlAst::Doctype => {
            Ok(quote!(#writer.emit(&#html::elements::doctype(#html::elements::empty()));))
        }
        HtmlAst::Outlet => Ok(quote!(#writer.stream_outlet();)),
        HtmlAst::Flush(sp) => Err(syn::Error::new(*sp, "@flush cannot appear in a synchronous block")),
        HtmlAst::Await(a) => Err(syn::Error::new(a.span, "@await cannot appear in a synchronous block")),
        HtmlAst::ForStream(f) => Err(syn::Error::new(f.span, "@for_stream cannot appear in a synchronous block")),
        HtmlAst::Boundary(b) => Err(syn::Error::new(b.span, "@boundary cannot appear inside a control-flow, component, or @shadow block")),
        HtmlAst::LetStmt { pat, ty, init } => {
            let ty_ts = ty.as_ref().map(|t| quote!(: #t));
            Ok(quote!(let #pat #ty_ts = #init;))
        }
        HtmlAst::Trusted(expr) => Ok(quote!(#writer.trusted(#expr);)),
        HtmlAst::Comment(expr) => Ok(quote!(#writer.comment(#expr);)),
        HtmlAst::Display(expr) => Ok(quote!(#writer.display(&(#expr));)),
        HtmlAst::Json { id, value } => {
            let id_ts = id.as_ref().map_or_else(
                || quote!(::core::option::Option::None),
                |expr| quote!(::core::option::Option::Some(#expr)),
            );
            Ok(quote!(#writer.emit(&#html::tags::script_json(#id_ts, ::core::option::Option::None, #value));))
        }
        HtmlAst::LdJson(value) => {
            Ok(quote!(#writer.emit(&#html::tags::script_ld_json(#value));))
        }
        HtmlAst::NonceMeta(builder) => Ok(quote!(#writer.emit(&(#builder).csp_nonce_meta());)),
        HtmlAst::ScriptSrc(s) => {
            let ScriptSrcAst { builder, src, is_module, defer } = s.as_ref();
            Ok(quote!(#writer.emit(&(#builder).script_src(#src, #is_module, #defer));))
        }
        HtmlAst::InlineScript { builder, code } => Ok(quote!(#writer.emit(&(#builder).inline_script(#code));)),
        HtmlAst::InlineStyle { builder, css } => Ok(quote!(#writer.emit(&(#builder).inline_style(#css));)),
        HtmlAst::Csrf(builder) => Ok(quote!(#writer.emit(&(#builder).csrf_hidden_input());)),
        HtmlAst::Localized { catalog, message } => Ok(quote!(#writer.emit(&#html::localize::localized_text(#catalog, #message));)),
        HtmlAst::Shadow { mode, delegates_focus, clonable, serializable, children } => {
            lower_shadow_node(mode, (*delegates_focus, *clonable, *serializable), children, writer, html)
        }
        HtmlAst::If { cond, then_body, else_body } => {
            lower_branch(&quote!(if #cond), then_body, else_body.as_deref(), writer, html)
        }
        HtmlAst::IfLet { pat, expr, then_body, else_body } => {
            lower_branch(&quote!(if let #pat = #expr), then_body, else_body.as_deref(), writer, html)
        }
        HtmlAst::For { pat, iter, body } => {
            let body_ts = lower_nodes(body, writer, html)?;
            Ok(quote!(for #pat in #iter { if #writer.has_error() { break; } #body_ts }))
        }
        HtmlAst::Match { expr, arms } => lower_match_node(expr, arms, writer, html),
        HtmlAst::Element { tag, attrs, children, .. } => {
            lower_element(tag, attrs, children.as_deref(), writer, html)
        }
        HtmlAst::Component { path, attrs, children } => {
            lower_component(path, attrs, children.as_deref(), writer, html)
        }
    }
}

// ---------------------------------------------------------------------------
// Progressive top-down streaming lowering (`@flush`, `@await`, `@for_stream`)
// ---------------------------------------------------------------------------

enum ProgPiece {
    Sync(Vec<TokenStream>),
    Await {
        pat: Pat,
        effect: Expr,
        body_stmts: TokenStream,
        writer: Ident,
    },
    ForStream {
        pat: Pat,
        stream: Expr,
        body_stmts: TokenStream,
        writer: Ident,
    },
}

struct ProgBuilder {
    writer: Ident,
    current: Vec<TokenStream>,
    pieces: Vec<ProgPiece>,
}

impl ProgBuilder {
    fn flush_current(&mut self) {
        if !self.current.is_empty() {
            let stmts = std::mem::take(&mut self.current);
            self.pieces.push(ProgPiece::Sync(stmts));
        }
    }

    fn walk(&mut self, nodes: &[HtmlAst], html: &TokenStream) -> syn::Result<()> {
        for node in nodes {
            let (has_prog, _) = scan_node_mode(node);
            if has_prog.is_none() {
                self.current.push(lower_node(node, &self.writer, html)?);
                continue;
            }
            match node {
                HtmlAst::Flush(_) => {
                    self.flush_current();
                }
                HtmlAst::Await(a) => {
                    self.flush_current();
                    let w = Ident::new("__html_await_w", Span::mixed_site());
                    let body_stmts = lower_nodes(&a.body, &w, html)?;
                    self.pieces.push(ProgPiece::Await {
                        pat: a.pat.clone(),
                        effect: a.effect.clone(),
                        body_stmts,
                        writer: w,
                    });
                }
                HtmlAst::ForStream(f) => {
                    self.flush_current();
                    let w = Ident::new("__html_stream_w", Span::mixed_site());
                    let body_stmts = lower_nodes(&f.body, &w, html)?;
                    self.pieces.push(ProgPiece::ForStream {
                        pat: f.pat.clone(),
                        stream: f.stream.clone(),
                        body_stmts,
                        writer: w,
                    });
                }
                HtmlAst::Element {
                    tag,
                    span,
                    attrs,
                    children: Some(child_nodes),
                } => {
                    let attrs_ts = lower_maud_attr_list(attrs, html, true);
                    let w = self.writer.clone();
                    if let Some(tag_fn) = container_tag_constructor(tag, html) {
                        self.current
                            .push(quote!(#w.write_open_tag_only(&(#tag_fn).attrs(#attrs_ts));));
                        self.walk(child_nodes, html)?;
                        self.current.push(quote!(#w.write_close_tag_only(#tag);));
                    } else if !is_void_tag_name(tag) && !tag.eq_ignore_ascii_case("textarea") {
                        self.current
                            .push(quote!(#w.write_custom_open_tag_only(#tag, &(#attrs_ts));));
                        self.walk(child_nodes, html)?;
                        self.current
                            .push(quote!(#w.write_custom_close_tag_only(#tag);));
                    } else {
                        return Err(syn::Error::new(
                            *span,
                            format!("streaming directive cannot appear inside <{tag}>"),
                        ));
                    }
                }
                HtmlAst::Element {
                    children: None, ..
                }
                | HtmlAst::Component { .. }
                | HtmlAst::TextLit(_)
                | HtmlAst::Splice(_)
                | HtmlAst::Doctype
                | HtmlAst::Outlet
                | HtmlAst::Boundary(_)
                | HtmlAst::LetStmt { .. }
                | HtmlAst::Trusted(_)
                | HtmlAst::Comment(_)
                | HtmlAst::Display(_)
                | HtmlAst::Json { .. }
        | HtmlAst::LdJson(_)
                | HtmlAst::NonceMeta(_)
                | HtmlAst::ScriptSrc(_)
                | HtmlAst::InlineScript { .. }
                | HtmlAst::InlineStyle { .. }
                | HtmlAst::Csrf(_)
                | HtmlAst::Localized { .. }
                | HtmlAst::Shadow { .. }
                | HtmlAst::If { .. }
                | HtmlAst::IfLet { .. }
                | HtmlAst::For { .. }
                | HtmlAst::Match { .. } => {
                    return Err(syn::Error::new(
                        has_prog.unwrap_or_else(Span::call_site),
                        "progressive directives (@flush, @await, @for_stream) must appear directly inside HTML container elements",
                    ));
                }
            }
        }
        Ok(())
    }
}

fn expand_progressive(nodes: &[HtmlAst], html: &TokenStream) -> syn::Result<TokenStream> {
    let w = Ident::new("__html_prog_w", Span::mixed_site());
    let mut builder = ProgBuilder {
        writer: w.clone(),
        current: Vec::new(),
        pieces: Vec::new(),
    };
    builder.walk(nodes, html)?;
    builder.flush_current();

    let mut iter = builder.pieces.into_iter();
    let (prefix_ts, remaining): (TokenStream, Vec<ProgPiece>) = match iter.next() {
        Some(ProgPiece::Sync(stmts)) => (
            quote! {
                #html::compose::block(move |#w: &mut #html::compose::HtmlWriter<'_, '_>| {
                    #(#stmts)*
                })
            },
            iter.collect(),
        ),
        Some(other) => {
            let mut rest = vec![other];
            rest.extend(iter);
            (quote!(#html::elements::empty()), rest)
        }
        None => (quote!(#html::elements::empty()), Vec::new()),
    };

    let last_idx = remaining.len().saturating_sub(1);
    let step_exprs: Vec<TokenStream> = remaining
        .into_iter()
        .enumerate()
        .map(|(idx, piece)| match piece {
            ProgPiece::Sync(stmts) => {
                if idx == last_idx {
                    quote! {
                        #html::stream::ProgressiveStep::tail(
                            move |#w: &mut #html::compose::HtmlWriter<'_, '_>| {
                                #(#stmts)*
                            },
                        )
                    }
                } else {
                    quote! {
                        #html::stream::ProgressiveStep::chunk(
                            move |#w: &mut #html::compose::HtmlWriter<'_, '_>| {
                                #(#stmts)*
                            },
                        )
                    }
                }
            }
            ProgPiece::Await {
                pat,
                effect,
                body_stmts,
                writer,
            } => quote! {
                #html::stream::ProgressiveStep::await_step(
                    #effect,
                    move |#pat, #writer: &mut #html::compose::HtmlWriter<'_, '_>| {
                        #body_stmts
                    },
                )
            },
            ProgPiece::ForStream {
                pat,
                stream,
                body_stmts,
                writer,
            } => quote! {
                #html::stream::ProgressiveStep::for_stream_step(
                    #stream,
                    move |#pat, #writer: &mut #html::compose::HtmlWriter<'_, '_>| {
                        #body_stmts
                    },
                )
            },
        })
        .collect();

    Ok(quote! {
        #html::stream::ProgressivePage::new(#prefix_ts, [#(#step_exprs),*])
    })
}

// ---------------------------------------------------------------------------
// Concurrent DSD Suspense lowering (`@boundary`)
// ---------------------------------------------------------------------------

/// Lower one arm of a `@boundary` ensuring its emitted root element carries `slot="<slot>"`.
fn lower_boundary_arm(
    slot: &BoundarySlot,
    wrapper_tag: Option<&str>,
    arm_nodes: &[HtmlAst],
    writer: &Ident,
    html: &TokenStream,
) -> syn::Result<TokenStream> {
    let slot_attr_ts = match slot {
        BoundarySlot::Lit(lit) => quote!(#html::attrs::slot_attr(#lit)),
        BoundarySlot::Expr(expr) => quote!(#html::attrs::attr_value("slot", &(#expr))),
    };

    if wrapper_tag.is_none()
        && let [
            HtmlAst::Element {
                tag,
                attrs,
                children,
                ..
            },
        ] = arm_nodes
        && !is_void_tag_name(tag)
        && !tag.eq_ignore_ascii_case("script")
        && !tag.eq_ignore_ascii_case("textarea")
    {
        let existing_attrs = lower_maud_attr_list(attrs, html, true);
        let merged = quote!(#html::attrs::AttrPair(#slot_attr_ts, #existing_attrs));
        let body_w = Ident::new("__html_bnd_el_w", Span::mixed_site());
        let inner_ts = match children.as_deref() {
            Some(c) => lower_nodes(c, &body_w, html)?,
            None => quote!(),
        };
        if let Some(tag_fn) = container_tag_constructor(tag, html) {
            return Ok(quote! {
                #writer.open((#tag_fn).attrs(#merged), |#body_w| {
                    #inner_ts
                });
            });
        }
        return Ok(quote! {
            #writer.emit(
                &#html::tags::custom_element(#tag)
                    .attrs(#merged)
                    .children(#html::compose::block(
                        |#body_w: &mut #html::compose::HtmlWriter<'_, '_>| {
                            #inner_ts
                        },
                    )),
            );
        });
    }

    let wrap_tag = wrapper_tag.unwrap_or("div");
    let body_w = Ident::new("__html_bnd_wrap_w", Span::mixed_site());
    let inner_ts = lower_nodes(arm_nodes, &body_w, html)?;
    Ok(container_tag_constructor(wrap_tag, html).map_or_else(
        || {
            quote! {
                #writer.emit(
                    &#html::tags::custom_element(#wrap_tag)
                        .attrs(#slot_attr_ts)
                        .children(#html::compose::block(
                            |#body_w: &mut #html::compose::HtmlWriter<'_, '_>| {
                                #inner_ts
                            },
                        )),
                );
            }
        },
        |tag_fn| {
            quote! {
                #writer.open((#tag_fn).attrs(#slot_attr_ts), |#body_w| {
                    #inner_ts
                });
            }
        },
    ))
}

/// Lower one [`BoundaryAst`] into a `SuspenseBoundarySpec`.
fn lower_boundary_spec(b: &BoundaryAst, html: &TokenStream) -> syn::Result<TokenStream> {
    let ok_w = Ident::new("__html_bnd_ok_w", Span::mixed_site());
    let err_w = Ident::new("__html_bnd_err_w", Span::mixed_site());
    let ok_pat = &b.ok_pat;
    let err_pat = &b.err_pat;
    let load = &b.load;
    let ok_ts = lower_boundary_arm(&b.slot, b.wrapper_tag.as_deref(), &b.ok_body, &ok_w, html)?;
    let err_ts = lower_boundary_arm(
        &b.slot,
        b.wrapper_tag.as_deref(),
        &b.err_body,
        &err_w,
        html,
    )?;

    if let (Some(dur), Some(timeout_nodes)) = (&b.timeout, &b.timeout_body) {
        let to_w = Ident::new("__html_bnd_to_w", Span::mixed_site());
        let to_ts = lower_boundary_arm(
            &b.slot,
            b.wrapper_tag.as_deref(),
            timeout_nodes,
            &to_w,
            html,
        )?;
        Ok(quote! {
            #html::suspense::SuspenseBoundarySpec::with_timeout(
                #load,
                #dur,
                move |#ok_pat, #ok_w: &mut #html::compose::HtmlWriter<'_, '_>| {
                    #ok_ts
                },
                move |#to_w: &mut #html::compose::HtmlWriter<'_, '_>| {
                    #to_ts
                },
                move |#err_pat, #err_w: &mut #html::compose::HtmlWriter<'_, '_>| {
                    #err_ts
                },
            )
        })
    } else {
        Ok(quote! {
            #html::suspense::SuspenseBoundarySpec::new(
                #load,
                move |#ok_pat, #ok_w: &mut #html::compose::HtmlWriter<'_, '_>| {
                    #ok_ts
                },
                move |#err_pat, #err_w: &mut #html::compose::HtmlWriter<'_, '_>| {
                    #err_ts
                },
            )
        })
    }
}

struct SuspenseCollector {
    emitted_outlet: bool,
    specs: Vec<TokenStream>,
}

impl SuspenseCollector {
    fn lower_nodes(
        &mut self,
        nodes: &[HtmlAst],
        writer: &Ident,
        html: &TokenStream,
    ) -> syn::Result<TokenStream> {
        let mut stmts = Vec::with_capacity(nodes.len());
        let mut in_group = false;
        let mut closed_group = false;

        for node in nodes {
            if let HtmlAst::Boundary(b) = node {
                if closed_group || (!in_group && self.emitted_outlet) {
                    return Err(syn::Error::new(
                        b.span,
                        "all @boundary directives in one html! tree must be contiguous siblings inside the same host element",
                    ));
                }
                if !in_group {
                    in_group = true;
                    self.emitted_outlet = true;
                    stmts.push(quote!(#writer.stream_outlet();));
                }
                self.specs.push(lower_boundary_spec(b, html)?);
                continue;
            }
            if in_group {
                in_group = false;
                closed_group = true;
            }
            let (_, has_bound) = scan_node_mode(node);
            if has_bound.is_none() {
                stmts.push(lower_node(node, writer, html)?);
                continue;
            }
            match node {
                HtmlAst::Element {
                    tag,
                    attrs,
                    children: Some(child_nodes),
                    ..
                } => {
                    let attrs_ts = lower_maud_attr_list(attrs, html, true);
                    if let Some(tag_fn) = container_tag_constructor(tag, html) {
                        let body_w = Ident::new("__html_el_w", Span::mixed_site());
                        let inner_ts = self.lower_nodes(child_nodes, &body_w, html)?;
                        stmts.push(quote! {
                            #writer.open((#tag_fn).attrs(#attrs_ts), |#body_w| {
                                #inner_ts
                            });
                        });
                    } else {
                        let body_w = Ident::new("__html_custom_w", Span::mixed_site());
                        let inner_ts = self.lower_nodes(child_nodes, &body_w, html)?;
                        stmts.push(quote! {
                            #writer.emit(
                                &#html::tags::custom_element(#tag)
                                    .attrs(#attrs_ts)
                                    .children(#html::compose::block(
                                        |#body_w: &mut #html::compose::HtmlWriter<'_, '_>| {
                                            #inner_ts
                                        },
                                    )),
                            );
                        });
                    }
                }
                HtmlAst::Element {
                    children: None, ..
                }
                | HtmlAst::Component { .. }
                | HtmlAst::TextLit(_)
                | HtmlAst::Splice(_)
                | HtmlAst::Doctype
                | HtmlAst::Outlet
                | HtmlAst::Flush(_)
                | HtmlAst::Await(_)
                | HtmlAst::ForStream(_)
                | HtmlAst::Boundary(_)
                | HtmlAst::LetStmt { .. }
                | HtmlAst::Trusted(_)
                | HtmlAst::Comment(_)
                | HtmlAst::Display(_)
                | HtmlAst::Json { .. }
        | HtmlAst::LdJson(_)
                | HtmlAst::NonceMeta(_)
                | HtmlAst::ScriptSrc(_)
                | HtmlAst::InlineScript { .. }
                | HtmlAst::InlineStyle { .. }
                | HtmlAst::Csrf(_)
                | HtmlAst::Localized { .. }
                | HtmlAst::Shadow { .. }
                | HtmlAst::If { .. }
                | HtmlAst::IfLet { .. }
                | HtmlAst::For { .. }
                | HtmlAst::Match { .. } => {
                    return Err(syn::Error::new(
                        has_bound.unwrap_or_else(Span::call_site),
                        "@boundary must sit directly inside HTML container elements (not inside control flow or components)",
                    ));
                }
            }
        }
        Ok(quote!(#(#stmts)*))
    }
}

fn expand_suspense(nodes: &[HtmlAst], html: &TokenStream) -> syn::Result<TokenStream> {
    let writer = Ident::new("__html_susp_w", Span::mixed_site());
    let mut collector = SuspenseCollector {
        emitted_outlet: false,
        specs: Vec::new(),
    };
    let page_body = collector.lower_nodes(nodes, &writer, html)?;
    let specs = collector.specs;
    Ok(quote! {
        #html::suspense::SuspensePage::new(
            #html::compose::block(move |#writer: &mut #html::compose::HtmlWriter<'_, '_>| {
                #page_body
            }),
            [#(#specs),*],
        )
    })
}

// ---------------------------------------------------------------------------
// Tag tables
// ---------------------------------------------------------------------------

/// Map a static void tag name to its typed `effect_html::tags::*` constructor.
fn void_tag_constructor(tag: &str, html: &TokenStream) -> TokenStream {
    let fn_name = match tag.to_ascii_lowercase().as_str() {
        "area" => "area",
        "base" => "base",
        "br" => "br",
        "col" => "col",
        "embed" => "embed",
        "hr" => "hr",
        "img" => "img",
        "input" => "input",
        "link" => "link",
        "meta" => "meta",
        "source" => "source",
        "track" => "track",
        _ => "wbr",
    };
    let ident = Ident::new(fn_name, Span::mixed_site());
    quote!(#html::tags::#ident())
}

/// Static HTML5/SVG container tag name to `effect_html::tags::*` function mapping.
const CONTAINER_TAGS: &[(&str, &str)] = &[
    ("html", "html_el"), ("head", "head"), ("body", "body"), ("title", "title"),
    ("header", "header"), ("footer", "footer"), ("main", "main_el"), ("nav", "nav"),
    ("section", "section"), ("article", "article"), ("aside", "aside"), ("hgroup", "hgroup"),
    ("h1", "h1"), ("h2", "h2"), ("h3", "h3"), ("h4", "h4"), ("h5", "h5"), ("h6", "h6"),
    ("address", "address"), ("div", "div"), ("span", "span"), ("p", "p"), ("a", "a"),
    ("ul", "ul"), ("ol", "ol"), ("li", "li"), ("dl", "dl"), ("dt", "dt"), ("dd", "dd"),
    ("figure", "figure"), ("figcaption", "figcaption"), ("blockquote", "blockquote"),
    ("pre", "pre"), ("code", "code"), ("kbd", "kbd"), ("samp", "samp"), ("var", "var"),
    ("strong", "strong"), ("em", "em"), ("small", "small"), ("mark", "mark"), ("del", "del"),
    ("ins", "ins"), ("sub", "sub"), ("sup", "sup"), ("abbr", "abbr"), ("time", "time_el"),
    ("q", "q"), ("cite", "cite_el"), ("dfn", "dfn"), ("b", "b"), ("i", "i"), ("u", "u"),
    ("s", "s"), ("bdi", "bdi"), ("bdo", "bdo"), ("form", "form"), ("label", "label"),
    ("button", "button"), ("select", "select"), ("optgroup", "optgroup"), ("option", "option"),
    ("datalist", "datalist"), ("fieldset", "fieldset"), ("legend", "legend"),
    ("output", "output"), ("progress", "progress"), ("meter", "meter"), ("table", "table"),
    ("caption", "caption"), ("colgroup", "colgroup"), ("thead", "thead"), ("tbody", "tbody"),
    ("tfoot", "tfoot"), ("tr", "tr"), ("th", "th"), ("td", "td"), ("details", "details"),
    ("summary", "summary"), ("dialog", "dialog"), ("menu", "menu"), ("template", "template"),
    ("slot", "slot"), ("picture", "picture"), ("video", "video"), ("audio", "audio"),
    ("canvas", "canvas"), ("iframe", "iframe"), ("noscript", "noscript"), ("search", "search"),
    ("svg", "svg"), ("g", "svg_g"), ("defs", "svg_defs"), ("symbol", "svg_symbol"),
    ("use", "svg_use"), ("path", "svg_path"), ("circle", "svg_circle"),
    ("ellipse", "svg_ellipse"), ("rect", "svg_rect"), ("line", "svg_line"),
    ("polyline", "svg_polyline"), ("polygon", "svg_polygon"), ("text", "svg_text"),
];

/// Map a standard HTML5/SVG container tag name to its typed `effect_html::tags::*` constructor.
fn container_tag_constructor(tag: &str, html: &TokenStream) -> Option<TokenStream> {
    let (_, fn_name) = CONTAINER_TAGS
        .iter()
        .find(|&&(wire, _)| wire.eq_ignore_ascii_case(tag))?;
    let ident = Ident::new(fn_name, Span::mixed_site());
    Some(quote!(#html::tags::#ident()))
}

// ---------------------------------------------------------------------------
// Entrypoints
// ---------------------------------------------------------------------------

/// Expand `html! { ... }` into a synchronous `BlockNode`, a top-down `ProgressivePage`,
/// or a concurrent DSD `SuspensePage`.
pub fn expand_html(input: TokenStream) -> syn::Result<TokenStream> {
    let html = crate::extension_support::crate_path("effect-html")?;
    let nodes = syn::parse::Parser::parse2(parse_html_nodes, input)?;
    let (prog, bound) = scan_modes(&nodes);
    if let (Some(p), Some(_)) = (prog, bound) {
        return Err(syn::Error::new(
            p,
            "cannot mix progressive streaming directives (@flush/@await/@for_stream) with @boundary Suspense directives in the same html! tree",
        ));
    }
    if prog.is_some() {
        return expand_progressive(&nodes, &html);
    }
    if bound.is_some() {
        return expand_suspense(&nodes, &html);
    }
    let writer = Ident::new("__html_root_w", Span::mixed_site());
    let body = lower_nodes(&nodes, &writer, &html)?;
    Ok(quote! {
        #html::compose::block(move |#writer: &mut #html::compose::HtmlWriter<'_, '_>| {
            #body
        })
    })
}

/// Expand `html_attrs! { ... }` into a zero-allocation `HtmlAttr` chain using compact Maud-style syntax.
pub fn expand_html_attrs(input: TokenStream) -> syn::Result<TokenStream> {
    let html = crate::extension_support::crate_path("effect-html")?;
    let attrs = syn::parse::Parser::parse2(|s: ParseStream<'_>| parse_maud_attrs(s, true), input)?;
    Ok(lower_maud_attr_list(&attrs, &html, false))
}
