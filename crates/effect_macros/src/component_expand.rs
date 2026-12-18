//! Zero-heap, typestate-checked `#[html_component]` proc-macro attribute expansion.
//!
//! Transforms a plain Rust component function accepting props, optional `#[attrs] attrs: HtmlAttrs<'a>`,
//! and optional `children: HtmlRef<'a>` into a zero-heap stack-allocated typestate builder whose
//! inner render function compiles **once** (non-generic over child and attribute types).

use proc_macro2::{Ident, Span, TokenStream};
use quote::{format_ident, quote};
use syn::parse::{Parse, ParseStream};
use syn::{
    Attribute, Expr, FnArg, GenericArgument, GenericParam, ItemFn, Lifetime, Pat, PathArguments,
    Token, Type,
};

/// Parsed `#[prop(...)]` argument specification.
enum PropAttrSpec {
    Optional,
    Default(Option<Box<Expr>>),
}

impl Parse for PropAttrSpec {
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let key: Ident = input.parse()?;
        match key.to_string().as_str() {
            "optional" => {
                if !input.is_empty() {
                    return Err(input.error("unexpected tokens after `optional` in #[prop(...)]"));
                }
                Ok(Self::Optional)
            }
            "default" => {
                if input.peek(Token![=]) {
                    input.parse::<Token![=]>()?;
                    let expr: Expr = input.parse()?;
                    Ok(Self::Default(Some(Box::new(expr))))
                } else if input.is_empty() {
                    Ok(Self::Default(None))
                } else {
                    Err(input.error("expected `= expr` or end of #[prop(default)]"))
                }
            }
            other => Err(syn::Error::new(
                key.span(),
                format!("unknown #[prop(...)] option '{other}'; expected `optional` or `default`"),
            )),
        }
    }
}

/// Classification of one parameter in an `#[html_component]` function.
enum ParamKind {
    Required,
    Optional { opt_str_lifetime: Option<Lifetime> },
    Default(Option<Box<Expr>>),
    Attrs { lifetime: Lifetime },
    Children,
}

/// Parsed component parameter.
struct ComponentParam {
    ident: Ident,
    ty: Type,
    kind: ParamKind,
    remaining_attrs: Vec<Attribute>,
}

/// Extract the first explicit lifetime argument from a wrapper type like `HtmlAttrs<'a>`.
fn extract_type_lifetime(ty: &Type, span: Span, role: &str) -> syn::Result<Lifetime> {
    if let Type::Path(tp) = ty
        && let Some(seg) = tp.path.segments.last()
        && let PathArguments::AngleBracketed(ab) = &seg.arguments
    {
        for arg in &ab.args {
            if let GenericArgument::Lifetime(lt) = arg
                && lt.ident != "_"
            {
                return Ok(lt.clone());
            }
        }
    }
    Err(syn::Error::new(
        span,
        format!("{role} parameter must name an explicit lifetime (e.g. `HtmlAttrs<'a>`)"),
    ))
}

/// If `ty` is `Option<&'lt str>`, return `Some('lt)`; otherwise `None`.
fn extract_option_str_lifetime(ty: &Type) -> Option<Lifetime> {
    let Type::Path(tp) = ty else {
        return None;
    };
    let seg = tp.path.segments.last()?;
    if seg.ident != "Option" {
        return None;
    }
    let PathArguments::AngleBracketed(ab) = &seg.arguments else {
        return None;
    };
    let GenericArgument::Type(Type::Reference(ref_ty)) = ab.args.first()? else {
        return None;
    };
    if ref_ty.mutability.is_some() {
        return None;
    }
    let Type::Path(elem_path) = ref_ty.elem.as_ref() else {
        return None;
    };
    if !elem_path.path.is_ident("str") {
        return None;
    }
    ref_ty.lifetime.clone()
}

/// Parse one function argument into a [`ComponentParam`].
fn parse_param(arg: &FnArg) -> syn::Result<ComponentParam> {
    let FnArg::Typed(pat_type) = arg else {
        return Err(syn::Error::new_spanned(
            arg,
            "#[html_component] functions cannot take `self`",
        ));
    };
    let Pat::Ident(pat_ident) = pat_type.pat.as_ref() else {
        return Err(syn::Error::new_spanned(
            &pat_type.pat,
            "#[html_component] parameters must be simple identifiers",
        ));
    };
    let ident = pat_ident.ident.clone();
    let ty = (*pat_type.ty).clone();
    let mut is_attrs = false;
    let mut is_children_attr = false;
    let mut prop_spec: Option<PropAttrSpec> = None;
    let mut remaining_attrs = Vec::new();

    for attr in &pat_type.attrs {
        if attr.path().is_ident("attrs") {
            is_attrs = true;
        } else if attr.path().is_ident("children") {
            is_children_attr = true;
        } else if attr.path().is_ident("prop") {
            if prop_spec.is_some() {
                return Err(syn::Error::new_spanned(
                    attr,
                    "duplicate #[prop(...)] attribute on parameter",
                ));
            }
            prop_spec = Some(attr.parse_args::<PropAttrSpec>()?);
        } else {
            remaining_attrs.push(attr.clone());
        }
    }

    if usize::from(is_attrs) + usize::from(is_children_attr) + usize::from(prop_spec.is_some()) > 1
    {
        return Err(syn::Error::new_spanned(
            pat_type,
            "#[attrs], #[children], and #[prop(...)] are mutually exclusive",
        ));
    }

    let kind = if is_attrs {
        let lifetime = extract_type_lifetime(&ty, ident.span(), "#[attrs]")?;
        ParamKind::Attrs { lifetime }
    } else if is_children_attr || (ident == "children" && prop_spec.is_none()) {
        ParamKind::Children
    } else {
        match prop_spec {
            None => ParamKind::Required,
            Some(PropAttrSpec::Optional) => ParamKind::Optional {
                opt_str_lifetime: extract_option_str_lifetime(&ty),
            },
            Some(PropAttrSpec::Default(expr)) => ParamKind::Default(expr),
        }
    };

    Ok(ComponentParam {
        ident,
        ty,
        kind,
        remaining_attrs,
    })
}

/// Extract generic arguments matching `generics.params` (lifetimes, type idents, const idents).
fn collect_orig_generic_parts(
    generics: &syn::Generics,
) -> (Vec<TokenStream>, Vec<TokenStream>, Vec<Lifetime>, Vec<Ident>) {
    let mut decls = Vec::new();
    let mut args = Vec::new();
    let mut lifetimes = Vec::new();
    let mut type_idents = Vec::new();

    for param in &generics.params {
        match param {
            GenericParam::Lifetime(lt) => {
                decls.push(quote!(#lt));
                let l = &lt.lifetime;
                args.push(quote!(#l));
                lifetimes.push(l.clone());
            }
            GenericParam::Type(tp) => {
                let mut clean = tp.clone();
                clean.default = None;
                decls.push(quote!(#clean));
                let id = &tp.ident;
                args.push(quote!(#id));
                type_idents.push(id.clone());
            }
            GenericParam::Const(cp) => {
                let mut clean = cp.clone();
                clean.default = None;
                decls.push(quote!(#clean));
                let id = &cp.ident;
                args.push(quote!(#id));
            }
        }
    }
    (decls, args, lifetimes, type_idents)
}

/// Builder fields, initializers, and move expressions derived from component parameters.
struct BuilderFields {
    decls: Vec<TokenStream>,
    inits: Vec<TokenStream>,
    moves: Vec<TokenStream>,
}

fn collect_builder_fields(
    params: &[ComponentParam],
    has_id_prop: bool,
    html: &TokenStream,
) -> BuilderFields {
    let mut struct_fields = Vec::new();
    let mut init_fields = Vec::new();
    let mut move_fields = Vec::new();

    for p in params {
        let id = &p.ident;
        let ty = &p.ty;
        match &p.kind {
            ParamKind::Required => {
                struct_fields.push(quote!(#id: ::core::option::Option<#ty>));
                init_fields.push(quote!(#id: ::core::option::Option::None));
                move_fields.push(quote!(#id: self.#id));
            }
            ParamKind::Optional { .. } => {
                struct_fields.push(quote!(#id: #ty));
                init_fields.push(quote!(#id: ::core::option::Option::None));
                move_fields.push(quote!(#id: self.#id));
            }
            ParamKind::Default(default_expr) => {
                struct_fields.push(quote!(#id: #ty));
                let init_val = default_expr.as_ref().map_or_else(
                    || quote!(::core::default::Default::default()),
                    |expr| quote!(#expr),
                );
                init_fields.push(quote!(#id: #init_val));
                move_fields.push(quote!(#id: self.#id));
            }
            ParamKind::Attrs { lifetime } => {
                struct_fields.push(quote!(__attrs: #html::attrs::HtmlAttrs<#lifetime>));
                init_fields.push(quote!(__attrs: #html::attrs::HtmlAttrs::empty()));
                move_fields.push(quote!(__attrs: self.__attrs));
                if !has_id_prop {
                    struct_fields.push(quote!(__extra_id: ::core::option::Option<&#lifetime str>));
                    init_fields.push(quote!(__extra_id: ::core::option::Option::None));
                    move_fields.push(quote!(__extra_id: self.__extra_id));
                }
            }
            ParamKind::Children => {}
        }
    }

    BuilderFields {
        decls: struct_fields,
        inits: init_fields,
        moves: move_fields,
    }
}

struct SetterContext<'a> {
    vis: &'a syn::Visibility,
    builder_name: &'a Ident,
    where_clause: &'a Option<syn::WhereClause>,
    orig_decls: &'a [TokenStream],
    orig_args: &'a [TokenStream],
    state_idents: &'a [Ident],
    missing_ty: &'a TokenStream,
    set_ty: &'a TokenStream,
    move_fields: &'a [TokenStream],
}

fn generate_required_setters(
    params: &[ComponentParam],
    req_indices: &[usize],
    ctx: &SetterContext<'_>,
) -> Vec<TokenStream> {
    let mut impls = Vec::new();
    let vis = ctx.vis;
    let builder_name = ctx.builder_name;
    let where_clause = ctx.where_clause;
    let move_fields = ctx.move_fields;

    for (req_pos, &param_idx) in req_indices.iter().enumerate() {
        let Some(p) = params.get(param_idx) else {
            continue;
        };
        let field_id = &p.ident;
        let field_ty = &p.ty;
        let impl_generics: Vec<TokenStream> = ctx
            .orig_decls
            .iter()
            .cloned()
            .chain(
                ctx.state_idents
                    .iter()
                    .enumerate()
                    .filter(|&(j, _)| j != req_pos)
                    .map(|(_, id)| quote!(#id)),
            )
            .collect();
        let src_args: Vec<TokenStream> = ctx
            .orig_args
            .iter()
            .cloned()
            .chain(ctx.state_idents.iter().enumerate().map(|(j, id)| {
                if j == req_pos {
                    ctx.missing_ty.clone()
                } else {
                    quote!(#id)
                }
            }))
            .collect();
        let dst_args: Vec<TokenStream> = ctx
            .orig_args
            .iter()
            .cloned()
            .chain(ctx.state_idents.iter().enumerate().map(|(j, id)| {
                if j == req_pos {
                    ctx.set_ty.clone()
                } else {
                    quote!(#id)
                }
            }))
            .collect();
        impls.push(quote! {
            #[allow(clippy::type_complexity, clippy::missing_const_for_fn)]
            impl<#(#impl_generics),*> #builder_name<#(#src_args),*> #where_clause {
                #[must_use]
                #[inline]
                #vis fn #field_id(mut self, value: #field_ty) -> #builder_name<#(#dst_args),*> {
                    self.#field_id = ::core::option::Option::Some(value);
                    #builder_name {
                        #(#move_fields,)*
                        __state: ::core::marker::PhantomData,
                    }
                }
            }
        });
    }
    impls
}

fn generate_any_state_methods(
    params: &[ComponentParam],
    has_id_prop: bool,
    vis: &syn::Visibility,
    html: &TokenStream,
) -> Vec<TokenStream> {
    let mut methods = Vec::new();
    for p in params {
        let field_id = &p.ident;
        let field_ty = &p.ty;
        match &p.kind {
            ParamKind::Optional {
                opt_str_lifetime: Some(lt),
            } => {
                methods.push(quote! {
                    #[must_use]
                    #[inline]
                    #vis fn #field_id<__OptStr: #html::compose::IntoOptStr<#lt>>(
                        mut self,
                        value: __OptStr,
                    ) -> Self {
                        self.#field_id = value.into_opt_str();
                        self
                    }
                });
            }
            ParamKind::Optional {
                opt_str_lifetime: None,
            } => {
                methods.push(quote! {
                    #[must_use]
                    #[inline]
                    #vis fn #field_id<__OptVal: ::core::convert::Into<#field_ty>>(
                        mut self,
                        value: __OptVal,
                    ) -> Self {
                        self.#field_id = value.into();
                        self
                    }
                });
            }
            ParamKind::Default(_) => {
                methods.push(quote! {
                    #[must_use]
                    #[inline]
                    #vis fn #field_id(mut self, value: #field_ty) -> Self {
                        self.#field_id = value;
                        self
                    }
                });
            }
            ParamKind::Attrs { lifetime } => {
                methods.push(quote! {
                    #[must_use]
                    #[inline]
                    #vis fn attrs(mut self, value: #html::attrs::HtmlAttrs<#lifetime>) -> Self {
                        self.__attrs = value;
                        self
                    }
                });
                if !has_id_prop {
                    methods.push(quote! {
                        #[must_use]
                        #[inline]
                        #vis fn id(mut self, value: &#lifetime str) -> Self {
                            self.__extra_id = ::core::option::Option::Some(value);
                            self
                        }
                    });
                }
            }
            ParamKind::Required | ParamKind::Children => {}
        }
    }
    methods
}

fn generate_render_methods(
    params: &[ComponentParam],
    children_param_idx: Option<usize>,
    has_id_prop: bool,
    vis: &syn::Visibility,
    comp_name: &Ident,
    html: &TokenStream,
) -> TokenStream {
    let mut unpack_stmts = Vec::new();
    let mut call_args = Vec::new();
    for p in params {
        let id = &p.ident;
        match &p.kind {
            ParamKind::Required => {
                unpack_stmts.push(quote! {
                    let ::core::option::Option::Some(#id) = self.#id else {
                        return;
                    };
                });
                call_args.push(quote!(#id));
            }
            ParamKind::Optional { .. } | ParamKind::Default(_) => {
                call_args.push(quote!(self.#id));
            }
            ParamKind::Attrs { .. } => {
                if has_id_prop {
                    call_args.push(quote!(self.__attrs));
                } else {
                    unpack_stmts.push(quote! {
                        let __merged_attrs = #html::attrs::AttrPair(
                            self.__attrs,
                            #html::attrs::opt_attr("id", self.__extra_id),
                        );
                        let #id = #html::attrs::HtmlAttrs::from_attr(&__merged_attrs);
                    });
                    call_args.push(quote!(#id));
                }
            }
            ParamKind::Children => {
                call_args.push(quote!(__children));
            }
        }
    }

    if let Some(c_idx) = children_param_idx
        && let Some(c_param) = params.get(c_idx)
    {
        let c_ty = &c_param.ty;
        quote! {
            /// Render this component with inline `children` directly into `sink` (zero heap allocation).
            #[inline]
            #vis fn render_children(self, __children: #c_ty, __sink: &mut #html::sink::HtmlSink<'_>) {
                #(#unpack_stmts)*
                let __node = #comp_name::__render_impl(#(#call_args),*);
                #html::elements::HtmlNode::render_into(&__node, __sink);
            }

            /// Render this component with empty children directly into `sink`.
            #[inline]
            #vis fn render(self, __sink: &mut #html::sink::HtmlSink<'_>) {
                self.render_children(#html::compose::HtmlRef::empty(), __sink);
            }
        }
    } else {
        quote! {
            /// Render this component directly into `sink` (zero heap allocation).
            #[inline]
            #vis fn render(self, __sink: &mut #html::sink::HtmlSink<'_>) {
                #(#unpack_stmts)*
                let __node = #comp_name::__render_impl(#(#call_args),*);
                #html::elements::HtmlNode::render_into(&__node, __sink);
            }
        }
    }
}

fn angle_bracketed(items: &[TokenStream]) -> TokenStream {
    if items.is_empty() {
        quote!()
    } else {
        quote!(<#(#items),*>)
    }
}

fn classify_params(params: &[ComponentParam]) -> syn::Result<(Option<usize>, bool, Vec<usize>)> {
    let mut attrs_param_idx: Option<usize> = None;
    let mut children_param_idx: Option<usize> = None;
    let mut has_id_prop = false;
    let mut req_indices = Vec::new();

    for (idx, p) in params.iter().enumerate() {
        match &p.kind {
            ParamKind::Attrs { .. } => {
                if attrs_param_idx.is_some() {
                    return Err(syn::Error::new(
                        p.ident.span(),
                        "#[html_component] supports at most one #[attrs] parameter",
                    ));
                }
                attrs_param_idx = Some(idx);
            }
            ParamKind::Children => {
                if children_param_idx.is_some() {
                    return Err(syn::Error::new(
                        p.ident.span(),
                        "#[html_component] supports at most one children parameter",
                    ));
                }
                children_param_idx = Some(idx);
            }
            ParamKind::Required => {
                if p.ident == "id" {
                    has_id_prop = true;
                }
                req_indices.push(idx);
            }
            ParamKind::Optional { .. } | ParamKind::Default(_) => {
                if p.ident == "id" {
                    has_id_prop = true;
                }
            }
        }
    }

    Ok((children_param_idx, has_id_prop, req_indices))
}

struct GenericLists {
    orig_decls: Vec<TokenStream>,
    orig_args: Vec<TokenStream>,
    state_idents: Vec<Ident>,
    missing_ty: TokenStream,
    set_ty: TokenStream,
    builder_struct_generics: TokenStream,
    builder_missing_args: TokenStream,
    builder_set_args: TokenStream,
    any_state_impl_generics: TokenStream,
    any_state_impl_args: TokenStream,
    orig_generics_decl: TokenStream,
    phantom_ty: TokenStream,
}

fn build_generic_lists(
    generics: &syn::Generics,
    req_count: usize,
    html: &TokenStream,
) -> GenericLists {
    let (orig_decls, orig_args, orig_lifetimes, orig_type_idents) =
        collect_orig_generic_parts(generics);
    let state_idents: Vec<Ident> = (0..req_count)
        .map(|i| format_ident!("__PropState{i}", span = Span::mixed_site()))
        .collect();
    let missing_ty = quote!(#html::compose::PropMissing);
    let set_ty = quote!(#html::compose::PropSet);

    let all_struct_decls: Vec<TokenStream> = orig_decls
        .iter()
        .cloned()
        .chain(state_idents.iter().map(|id| quote!(#id = #missing_ty)))
        .collect();
    let all_impl_decls: Vec<TokenStream> = orig_decls
        .iter()
        .cloned()
        .chain(state_idents.iter().map(|id| quote!(#id)))
        .collect();
    let all_impl_args: Vec<TokenStream> = orig_args
        .iter()
        .cloned()
        .chain(state_idents.iter().map(|id| quote!(#id)))
        .collect();
    let all_missing_args: Vec<TokenStream> = orig_args
        .iter()
        .cloned()
        .chain((0..req_count).map(|_| missing_ty.clone()))
        .collect();
    let all_set_args: Vec<TokenStream> = orig_args
        .iter()
        .cloned()
        .chain((0..req_count).map(|_| set_ty.clone()))
        .collect();
    let phantom_type_args: Vec<TokenStream> = orig_type_idents
        .iter()
        .map(|id| quote!(#id))
        .chain(state_idents.iter().map(|id| quote!(#id)))
        .collect();
    let phantom_ty = quote!(
        ::core::marker::PhantomData<(#(&#orig_lifetimes (),)* fn() -> (#(#phantom_type_args,)*))>
    );

    GenericLists {
        orig_generics_decl: angle_bracketed(&orig_decls),
        builder_struct_generics: angle_bracketed(&all_struct_decls),
        builder_missing_args: angle_bracketed(&all_missing_args),
        builder_set_args: angle_bracketed(&all_set_args),
        any_state_impl_generics: angle_bracketed(&all_impl_decls),
        any_state_impl_args: angle_bracketed(&all_impl_args),
        orig_decls,
        orig_args,
        state_idents,
        missing_ty,
        set_ty,
        phantom_ty,
    }
}

/// Generate typestate builder struct, required/optional/attrs setters, and render entrypoints.
pub fn expand_html_component(input: &ItemFn) -> syn::Result<TokenStream> {
    let html = crate::extension_support::crate_path("effect-html")?;
    if input.sig.asyncness.is_some() {
        return Err(syn::Error::new_spanned(
            input.sig.asyncness,
            "#[html_component] functions must be synchronous (use @await / @boundary in html! for async data)",
        ));
    }

    let vis = &input.vis;
    let comp_name = &input.sig.ident;
    let builder_name = format_ident!("{comp_name}Builder", span = comp_name.span());
    let ret_ty = &input.sig.output;
    let body = &input.block;
    let where_clause = &input.sig.generics.where_clause;
    let doc_attrs: Vec<&Attribute> = input
        .attrs
        .iter()
        .filter(|a| a.path().is_ident("doc") || a.path().is_ident("allow"))
        .collect();

    let params: Vec<ComponentParam> = input
        .sig
        .inputs
        .iter()
        .map(parse_param)
        .collect::<syn::Result<_>>()?;
    let (children_param_idx, has_id_prop, req_indices) = classify_params(&params)?;
    let gl = build_generic_lists(&input.sig.generics, req_indices.len(), &html);
    let inner_fn_params: Vec<TokenStream> = params
        .iter()
        .map(|p| {
            let (extra, id, ty) = (&p.remaining_attrs, &p.ident, &p.ty);
            quote!(#(#extra)* #id: #ty)
        })
        .collect();
    let fields = collect_builder_fields(&params, has_id_prop, &html);
    let setter_ctx = SetterContext {
        vis,
        builder_name: &builder_name,
        where_clause,
        orig_decls: &gl.orig_decls,
        orig_args: &gl.orig_args,
        state_idents: &gl.state_idents,
        missing_ty: &gl.missing_ty,
        set_ty: &gl.set_ty,
        move_fields: &fields.moves,
    };
    let req_setter_impls = generate_required_setters(&params, &req_indices, &setter_ctx);
    let any_state_methods = generate_any_state_methods(&params, has_id_prop, vis, &html);
    let render_methods =
        generate_render_methods(&params, children_param_idx, has_id_prop, vis, comp_name, &html);
    let any_state_impl = if any_state_methods.is_empty() {
        quote!()
    } else {
        let (ig, ia) = (&gl.any_state_impl_generics, &gl.any_state_impl_args);
        quote! {
            #[allow(clippy::type_complexity, clippy::missing_const_for_fn)]
            impl #ig #builder_name #ia #where_clause {
                #(#any_state_methods)*
            }
        }
    };
    let (struct_fields, init_fields) = (&fields.decls, &fields.inits);
    let (og, bsg, bma, bsa, phantom_ty) = (
        &gl.orig_generics_decl,
        &gl.builder_struct_generics,
        &gl.builder_missing_args,
        &gl.builder_set_args,
        &gl.phantom_ty,
    );

    Ok(quote! {
        #(#doc_attrs)*
        #[allow(non_camel_case_types)]
        #vis struct #comp_name;

        #[allow(
            non_camel_case_types,
            clippy::too_many_arguments,
            clippy::fn_params_excessive_bools,
            clippy::type_complexity,
            clippy::missing_const_for_fn
        )]
        impl #comp_name {
            /// Start constructing this component's zero-heap, typestate-checked stack builder.
            #[must_use]
            #[inline]
            #vis fn builder #og () -> #builder_name #bma #where_clause {
                #builder_name { #(#init_fields,)* __state: ::core::marker::PhantomData }
            }

            fn __render_impl #og (#(#inner_fn_params),*) #ret_ty #where_clause #body
        }

        /// Zero-heap typestate stack builder generated by `#[html_component]`.
        #[allow(non_camel_case_types, clippy::type_complexity)]
        #vis struct #builder_name #bsg #where_clause {
            #(#struct_fields,)*
            __state: #phantom_ty,
        }

        #(#req_setter_impls)*
        #any_state_impl

        #[allow(clippy::type_complexity, clippy::missing_const_for_fn)]
        impl #og #builder_name #bsa #where_clause {
            #render_methods
        }
    })
}
