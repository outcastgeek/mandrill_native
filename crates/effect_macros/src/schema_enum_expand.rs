//! Expansion of tagged-enum schema declarations.

use proc_macro2::{Ident, Span, TokenStream};
use quote::{format_ident, quote, quote_spanned};
use syn::parse::{Parse, ParseStream};
use syn::punctuated::Punctuated;
use syn::spanned::Spanned;
use syn::{Expr, Path, Token, braced, parenthesized};

/// Named variant-payload field paired with its explicitly selected codec.
struct NamedField {
    /// Rust identifier for the field or enum variant.
    name: Ident,
    /// Explicit codec expression selected for the named payload field.
    codec: Expr,
}

impl Parse for NamedField {
    /// Parse enum schema fields or variants with explicit tags and payload codecs.
    ///
    /// # Parameters
    /// - `input` (`ParseStream<'_>`): Owned input decoded or consumed by this operation.
    ///
    /// # Returns
    /// Type: `syn::Result<Self>`.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let name = input.parse()?;
        input.parse::<Token![:]>()?;
        Ok(Self {
            name,
            codec: input.parse()?,
        })
    }
}

/// Variants of payload used by schema enum expand.
enum Payload {
    /// A payload-free enum variant.
    Unit,
    /// A tuple payload using its explicitly selected codec.
    Tuple(#[doc = "Explicit codec expression for the tuple payload."] Box<Expr>),
    /// A record payload with ordered named field codecs.
    Named(#[doc = "Named payload fields and their codecs in source order."] Vec<NamedField>),
}

/// Enum variant identity, payload shape and explicit wire tag.
struct Variant {
    /// Rust identifier for the field or enum variant.
    name: Ident,
    /// Payload shape and selected codecs for this variant.
    payload: Payload,
    /// Wire tag explicitly assigned to this enum variant.
    tag: Expr,
}

impl Parse for Variant {
    /// Parse enum schema fields or variants with explicit tags and payload codecs.
    ///
    /// # Parameters
    /// - `input` (`ParseStream<'_>`): Owned input decoded or consumed by this operation.
    ///
    /// # Returns
    /// Type: `syn::Result<Self>`.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let name = input.parse()?;
        let payload = if input.peek(syn::token::Paren) {
            let content;
            parenthesized!(content in input);
            let codec = content.parse()?;
            if !content.is_empty() {
                return Err(content.error("one payload codec is required"));
            }
            Payload::Tuple(Box::new(codec))
        } else if input.peek(syn::token::Brace) {
            let content;
            braced!(content in input);
            let fields = Punctuated::<NamedField, Token![,]>::parse_terminated(&content)?;
            Payload::Named(fields.into_iter().collect())
        } else {
            Payload::Unit
        };
        input.parse::<Token![=>]>()?;
        Ok(Self {
            name,
            payload,
            tag: input.parse()?,
        })
    }
}

/// Tagged enum schema declaration with explicit codecs, parse policy and prepared options.
pub struct SchemaEnumInput {
    /// Rust enum path constructed by the generated codec.
    enum_path: Path,
    /// Enum variant declarations in source order.
    variants: Vec<Variant>,
    /// Wire-object property containing the selected variant tag.
    tag_field: Expr,
    /// Wire-object property containing the variant payload.
    content_field: Expr,
    /// Runtime parse-policy expression selected for the enum schema.
    policy: Expr,
    /// Optional explicit memory options selecting prepared enum lowering.
    prepared_options: Option<Vec<(Ident, Expr)>>,
}

impl Parse for SchemaEnumInput {
    /// Parse enum schema fields or variants with explicit tags and payload codecs.
    ///
    /// # Parameters
    /// - `input` (`ParseStream<'_>`): Owned input decoded or consumed by this operation.
    ///
    /// # Returns
    /// Type: `syn::Result<Self>`.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        input.parse::<Token![enum]>()?;
        let enum_path = input.parse()?;
        let content;
        braced!(content in input);
        let variants = Punctuated::<Variant, Token![,]>::parse_terminated(&content)?;
        let tag_field = named_expr(input, "tag_field")?;
        let content_field = named_expr(input, "content_field")?;
        let policy = named_expr(input, "policy")?;
        if !input.is_empty() {
            return Err(input.error("unexpected tokens after enum schema policy"));
        }
        Ok(Self {
            enum_path,
            variants: variants.into_iter().collect(),
            tag_field,
            content_field,
            policy,
            prepared_options: None,
        })
    }
}
impl SchemaEnumInput {
    /// Parse an enum schema with explicitly selected prepared memory options.
    pub(crate) fn parse_prepared(input: ParseStream<'_>) -> syn::Result<Self> {
        input.parse::<Token![enum]>()?;
        let enum_path = input.parse()?;
        let content;
        braced!(content in input);
        let variants = Punctuated::<Variant, Token![,]>::parse_terminated(&content)?
            .into_iter()
            .collect();
        let mut options = Vec::<(Ident, Expr)>::new();
        while !input.is_empty() {
            let name: Ident = input.parse()?;
            if !matches!(
                name.to_string().as_str(),
                "tag_field" | "content_field" | "policy" | "output" | "validation"
            ) || options.iter().any(|(key, _)| key == &name)
            {
                return Err(syn::Error::new(
                    name.span(),
                    "unknown or duplicate prepared enum option",
                ));
            }
            input.parse::<Token![:]>()?;
            options.push((name, input.parse()?));
            if input.peek(Token![,]) {
                input.parse::<Token![,]>()?;
            } else if !input.is_empty() {
                return Err(input.error("expected comma between enum options"));
            }
        }
        for name in [
            "tag_field",
            "content_field",
            "policy",
            "output",
            "validation",
        ] {
            if !options.iter().any(|(key, _)| key == name) {
                return Err(input.error(format!("prepared enum requires {name}")));
            }
        }
        let get = |name: &str| {
            options
                .iter()
                .find(|(key, _)| key == name)
                .map(|(_, value)| value.clone())
                .ok_or_else(|| input.error("missing prepared enum option"))
        };
        Ok(Self {
            enum_path,
            variants,
            tag_field: get("tag_field")?,
            content_field: get("content_field")?,
            policy: get("policy")?,
            prepared_options: Some(options),
        })
    }
}

/// Require a named field followed by its schema expression.
///
/// # Parameters
/// - `input` (`ParseStream<'_>`): Owned input decoded or consumed by this operation.
/// - `expected` (`&str`): Value or revision required for the proposed state transition.
///
/// # Returns
/// Type: `syn::Result<Expr>`.
fn named_expr(input: ParseStream<'_>, expected: &str) -> syn::Result<Expr> {
    let name: Ident = input.parse()?;
    if name != expected {
        return Err(syn::Error::new(
            name.span(),
            format!("expected `{expected}`"),
        ));
    }
    input.parse::<Token![:]>()?;
    let value = input.parse()?;
    if input.peek(Token![,]) {
        input.parse::<Token![,]>()?;
    }
    Ok(value)
}

/// Expand tagged variants, anchoring named encoders in `JsonValue::Object` before
/// property insertion so consumers need no map type annotation or `serde_json` import.
/// Mixed-site encoder locals remain distinct from every user payload field.
///
/// # Parameters
/// - `input` (`SchemaEnumInput`): The input value or factory consumed by this operation.
///
/// # Returns
/// Type: `syn::Result<TokenStream>`.
pub fn expand(input: &SchemaEnumInput) -> syn::Result<TokenStream> {
    if input.prepared_options.is_some() {
        return expand_prepared(input);
    }
    let effect = crate::expand::effect_crate_path()?;
    let enum_path = &input.enum_path;
    let tag_field = &input.tag_field;
    let content_field = &input.content_field;
    let policy = &input.policy;
    let builder = Ident::new("__effect_builder", Span::mixed_site());
    if input.variants.is_empty() {
        return Err(syn::Error::new(enum_path.span(), "enum needs variants"));
    }
    let mut names = std::collections::BTreeSet::new();
    let mut registrations = Vec::new();
    for variant in &input.variants {
        let name = &variant.name;
        if !names.insert(name.to_string()) {
            return Err(syn::Error::new(name.span(), "duplicate enum variant"));
        }
        let tag = &variant.tag;
        let (preparation, codec, project, construct) = match &variant.payload {
            Payload::Unit => (
                quote!(),
                quote!(#effect::json_null()),
                quote!(|value: &#enum_path| {
                    if matches!(value, #enum_path::#name) { Some(&()) } else { None }
                }),
                quote!(|_| #enum_path::#name),
            ),
            Payload::Tuple(codec) => (
                quote!(),
                quote!(#codec),
                quote!(|value: &#enum_path| {
                    if let #enum_path::#name(inner) = value {
                        Some(inner)
                    } else { None }
                }),
                quote!(|inner| #enum_path::#name(inner)),
            ),
            Payload::Named(fields) => ordinary_named_payload(fields, &effect, enum_path, name)?,
        };
        registrations.push(
            quote_spanned!(name.span().resolved_at(proc_macro2::Span::mixed_site())=> {
                #preparation
                #builder = #builder.variant(
                    #tag, #codec, #project, #construct,
                )?;
            }),
        );
    }
    Ok(
        quote!((|| -> ::core::result::Result<_, #effect::SchemaIssue> {
        let __effect_schema_policy = #policy;
        let mut #builder = #effect::TaggedEnumBuilder::<#enum_path>::new(
            #tag_field, #content_field,
        );
        #(#registrations)*
        #builder.finish(__effect_schema_policy)
    })()),
    )
}

/// Generate an ordinary codec for a named enum-variant payload.
fn ordinary_named_payload(
    fields: &[NamedField],
    effect: &TokenStream,
    enum_path: &Path,
    name: &Ident,
) -> syn::Result<(TokenStream, TokenStream, TokenStream, TokenStream)> {
    let encoded_value = Ident::new("__effect_variant_encoded", Span::mixed_site());
    let object_map = Ident::new("__effect_variant_object", Span::mixed_site());
    let mut seen = std::collections::BTreeSet::new();
    for field in fields {
        if !seen.insert(field.name.to_string()) {
            return Err(syn::Error::new(field.name.span(), "duplicate enum field"));
        }
    }
    let field_names: Vec<_> = fields.iter().map(|field| &field.name).collect();
    let codecs: Vec<_> = fields
        .iter()
        .enumerate()
        .map(|(index, _)| format_ident!("__effect_variant_codec_{index}"))
        .collect();
    let decoders: Vec<_> = fields
        .iter()
        .enumerate()
        .map(|(index, _)| format_ident!("__effect_variant_decoder_{index}"))
        .collect();
    let definitions = fields.iter().zip(&codecs).map(|(field, codec)| {
        let value = &field.codec;
        quote_spanned!(value.span().resolved_at(proc_macro2::Span::mixed_site())=> let #codec = #value;)
    });
    let decoder_definitions = codecs
        .iter()
        .zip(&decoders)
        .map(|(codec, decoder)| quote!(let #decoder = #codec.clone();));
    let properties = field_names.iter().zip(&codecs).map(|(field, codec)| {
        quote!(#effect::SchemaProperty::new(
            stringify!(#field), #codec.ast().clone(), true, None,
        )?)
    });
    let decoded = field_names.iter().zip(&decoders).map(|(field, codec)| {
        quote!(let #field = #codec.decode_ref(
            object.get(stringify!(#field)).ok_or_else(||
                #effect::SchemaIssue::new(
                    #effect::SchemaIssueKind::StaticMissingField(
                        stringify!(#field),
                    )
                )
            )?
        ).map_err(|issue| issue.at(#effect::IssueSegment::StaticField(
            stringify!(#field),
        )))?;)
    });
    let encoded = field_names.iter().zip(&codecs).map(|(field, codec)| {
        quote!(#object_map.insert(
            stringify!(#field).into(),
            #codec.encode_ref(#field).map_err(|issue|
                issue.at(#effect::IssueSegment::StaticField(
                    stringify!(#field),
                ))
            )?,
        );)
    });
    let decode = ordinary_named_decoder(effect, enum_path, name, &field_names, decoded);
    let preparation = quote! {
        #(#definitions)*
        let __effect_variant_ast = #effect::SchemaAst::object(
            vec![#(#properties),*], __effect_schema_policy.unknown_fields,
        )?;
        #(#decoder_definitions)*
        let __effect_variant_payload = #effect::PureCodec::with_ast(
            __effect_variant_ast,
            #decode,
            move |value: &#enum_path| {
                let #enum_path::#name { #(#field_names),* } = value else {
                    return Err(#effect::SchemaIssue::new(
                        #effect::SchemaIssueKind::InvalidTag
                    ));
                };
                let mut #encoded_value = #effect::JsonValue::Object(
                    ::core::default::Default::default(),
                );
                if let #effect::JsonValue::Object(#object_map) = &mut #encoded_value {
                    #(#encoded)*
                }
                Ok(#encoded_value)
            },
        );
    };
    Ok((
        preparation,
        quote!(__effect_variant_payload),
        quote!(|value: &#enum_path| {
            if matches!(value, #enum_path::#name { .. }) {
                Some(value)
            } else { None }
        }),
        quote!(|value| value),
    ))
}

/// Emit named-payload decoding and reconstruction of the selected enum variant.
fn ordinary_named_decoder(
    effect: &TokenStream,
    enum_path: &Path,
    name: &Ident,
    field_names: &[&Ident],
    decoded: impl Iterator<Item = TokenStream>,
) -> TokenStream {
    let field_literals: Vec<String> = field_names.iter().map(ToString::to_string).collect();
    let unknown_check = match field_literals.as_slice() {
        [] => quote! {
            if let Some(key) = object.keys().next() {
                return Err(#effect::SchemaIssue::new(
                    #effect::SchemaIssueKind::UnknownField(
                        ::std::sync::Arc::from(key.as_str()),
                    )
                ));
            }
        },
        [single] => quote! {
            for key in object.keys() {
                if key.as_str() != #single {
                    return Err(#effect::SchemaIssue::new(
                        #effect::SchemaIssueKind::UnknownField(
                            ::std::sync::Arc::from(key.as_str()),
                        )
                    ));
                }
            }
        },
        fields => quote! {
            for key in object.keys() {
                if !matches!(key.as_str(), #(#fields)|*) {
                    return Err(#effect::SchemaIssue::new(
                        #effect::SchemaIssueKind::UnknownField(
                            ::std::sync::Arc::from(key.as_str()),
                        )
                    ));
                }
            }
        },
    };
    quote! {
        move |encoded| {
            let #effect::JsonValue::Object(object) = encoded else {
                return Err(#effect::SchemaIssue::new(
                    #effect::SchemaIssueKind::TypeMismatch {
                        expected: #effect::ValueKind::Record,
                        actual: #effect::value_kind(encoded),
                    }
                ));
            };
            if __effect_schema_policy.unknown_fields == #effect::UnknownFields::Reject {
                #unknown_check
            }
            #(#decoded)*
            Ok(#enum_path::#name { #(#field_names),* })
        }
    }
}

/// Emit linear-time unknown-field rejection for a prepared named-variant payload before field decoding.
fn prepared_unknown_check(names: &[&Ident], effect: &TokenStream) -> TokenStream {
    let name_literals: Vec<String> = names.iter().map(ToString::to_string).collect();
    match name_literals.as_slice() {
        [] => quote_spanned! {Span::mixed_site()=>
            if let Some(__item) = __view.first_child() {
                let __key = __item
                    .property_name()
                    .ok_or_else(|| #effect::SchemaIssue::new(#effect::SchemaIssueKind::InvalidDefinition))?;
                return Err(#effect::prepared_unknown_field(
                    __context,
                    __decode_output.issue_memory(),
                    __key,
                ));
            }
        },
        [single] => quote_spanned! {Span::mixed_site()=>
            let mut __child = __view.first_child();
            while let Some(__item) = __child {
                let __key = __item
                    .property_name()
                    .ok_or_else(|| #effect::SchemaIssue::new(#effect::SchemaIssueKind::InvalidDefinition))?;
                if __key != #single {
                    return Err(#effect::prepared_unknown_field(
                        __context,
                        __decode_output.issue_memory(),
                        __key,
                    ));
                }
                __child = __item.next_sibling();
            }
        },
        fields => quote_spanned! {Span::mixed_site()=>
            let mut __child = __view.first_child();
            while let Some(__item) = __child {
                let __key = __item
                    .property_name()
                    .ok_or_else(|| #effect::SchemaIssue::new(#effect::SchemaIssueKind::InvalidDefinition))?;
                if !matches!(__key, #(#fields)|*) {
                    return Err(#effect::prepared_unknown_field(
                        __context,
                        __decode_output.issue_memory(),
                        __key,
                    ));
                }
                __child = __item.next_sibling();
            }
        },
    }
}

/// Generated local identifiers and clone bindings for a prepared named-variant payload.
struct PreparedNamedIdents {
    /// Cloned decoder local identifiers (`__effect_enum_dec_0`, ...).
    decoders: Vec<Ident>,
    /// Cloned validator local identifiers (`__effect_enum_val_0`, ...).
    validators: Vec<Ident>,
    /// Cloned writer local identifiers (`__effect_enum_wr_0`, ...).
    writers: Vec<Ident>,
    /// `let` bindings cloning each field codec into its three closure-captured locals.
    clone_bindings: TokenStream,
}

/// Generated per-field token fragments for a prepared named-variant payload.
struct PreparedNamedFragments {
    /// `SchemaProperty::new(...)` expressions for the variant object AST.
    properties: Vec<TokenStream>,
    /// Per-field decode bindings reading from `__encoded`.
    decode: Vec<TokenStream>,
    /// Per-field encode insertions into `__object`.
    encode: Vec<TokenStream>,
    /// Per-field validation statements on destructured fields.
    validate: Vec<TokenStream>,
    /// Per-field streaming JSON writer statements into `__writer`.
    write_fields: Vec<TokenStream>,
}

/// Construct closure-specific codec clone identifiers and their `let` bindings.
fn prepared_named_ident_sets(codecs: &[Ident]) -> PreparedNamedIdents {
    let decoders: Vec<_> = codecs
        .iter()
        .enumerate()
        .map(|(index, _)| format_ident!("__effect_enum_dec_{index}", span = Span::mixed_site()))
        .collect();
    let validators: Vec<_> = codecs
        .iter()
        .enumerate()
        .map(|(index, _)| format_ident!("__effect_enum_val_{index}", span = Span::mixed_site()))
        .collect();
    let writers: Vec<_> = codecs
        .iter()
        .enumerate()
        .map(|(index, _)| format_ident!("__effect_enum_wr_{index}", span = Span::mixed_site()))
        .collect();
    let dec_clones = decoders
        .iter()
        .zip(codecs)
        .map(|(target, source)| quote!(let #target=#source.clone();));
    let val_clones = validators
        .iter()
        .zip(codecs)
        .map(|(target, source)| quote!(let #target=#source.clone();));
    let wr_clones = writers
        .iter()
        .zip(codecs)
        .map(|(target, source)| quote!(let #target=#source.clone();));
    let clone_bindings =
        quote_spanned!(Span::mixed_site()=> #(#dec_clones)* #(#val_clones)* #(#wr_clones)*);
    PreparedNamedIdents {
        decoders,
        validators,
        writers,
        clone_bindings,
    }
}

/// Build per-field AST, decode, encode, validation, and writer fragments for a prepared named variant.
fn prepared_named_field_fragments(
    names: &[&Ident],
    codecs: &[Ident],
    idents: &PreparedNamedIdents,
    effect: &TokenStream,
) -> PreparedNamedFragments {
    let properties = names
        .iter()
        .zip(codecs)
        .map(|(field, codec)| {
            quote_spanned!(Span::mixed_site()=>
                #effect::SchemaProperty::new(stringify!(#field), #codec.ast().clone(), true, None)?
            )
        })
        .collect();
    let decode = names
        .iter()
        .zip(&idents.decoders)
        .map(|(field, codec)| {
            quote_spanned!(Span::mixed_site()=>
                let #field = {
                    let __child = __encoded
                        .try_get(stringify!(#field))
                        .map_err(|e| #effect::SchemaIssue::new(#effect::SchemaIssueKind::Memory(e)))?
                        .ok_or_else(|| #effect::SchemaIssue::new(#effect::SchemaIssueKind::StaticMissingField(stringify!(#field))))?;
                    let __context = __context
                        .map(|c| c.child(#effect::IssueSegment::StaticField(stringify!(#field))))
                        .transpose()?;
                    #codec
                        .decode_in_ref(&__child, __context.as_ref())
                        .map_err(|e| #effect::prepared_issue_at(__context.as_ref(), e, #effect::IssueSegment::StaticField(stringify!(#field))))?
                };
            )
        })
        .collect();
    let encode = names
        .iter()
        .zip(codecs)
        .map(|(field, codec)| {
            quote_spanned!(Span::mixed_site()=>
                __object.insert(stringify!(#field), || {
                    let __context = __context
                        .map(|c| c.child(#effect::IssueSegment::StaticField(stringify!(#field))))
                        .transpose()?;
                    #codec
                        .encode_in_ref(#field, __context.as_ref())
                        .map_err(|e| #effect::prepared_issue_at(__context.as_ref(), e, #effect::IssueSegment::StaticField(stringify!(#field))))
                })?;
            )
        })
        .collect();
    let validate = names
        .iter()
        .zip(&idents.validators)
        .map(|(field, codec)| {
            quote_spanned!(Span::mixed_site()=> {
                let __context = __context
                    .map(|c| c.child(#effect::IssueSegment::StaticField(stringify!(#field))))
                    .transpose()?;
                #codec
                    .validate_in_ref(#field, __context.as_ref())
                    .map_err(|e| #effect::prepared_issue_at(__context.as_ref(), e, #effect::IssueSegment::StaticField(stringify!(#field))))?;
            })
        })
        .collect();
    let write_fields = names
        .iter()
        .zip(&idents.writers)
        .map(|(field, codec)| {
            quote_spanned!(Span::mixed_site()=>
                __writer.property(stringify!(#field))?;
                #codec
                    .write_into(#field, __writer)
                    .map_err(|e| __writer.issue_at(e, #effect::IssueSegment::StaticField(stringify!(#field))))?;
            )
        })
        .collect();
    PreparedNamedFragments {
        properties,
        decode,
        encode,
        validate,
        write_fields,
    }
}

/// Emit conditional type-validator and streaming-writer attachments for a prepared named variant codec.
fn prepared_named_codec_extensions(
    enum_path: &Path,
    name: &Ident,
    names: &[&Ident],
    validate: &[TokenStream],
    write_fields: &[TokenStream],
    effect: &TokenStream,
) -> TokenStream {
    quote_spanned! {Span::mixed_site()=>
        let __codec=if __has_validator{__codec.with_context_type_validator(move|__value,__context|{let #enum_path::#name{#(#names),*}=__value else{return Err(#effect::SchemaIssue::new(#effect::SchemaIssueKind::InvalidTag));};#(#validate)* Ok(())})}else{__codec};
        let __codec=if __has_writer{__codec.with_writer(move|__value,__writer|{let #enum_path::#name{#(#names),*}=__value else{return Err(#effect::SchemaIssue::new(#effect::SchemaIssueKind::InvalidTag));};__writer.begin_object()?;#(#write_fields)* __writer.end_object()})}else{__codec};
    }
}

/// Emit the prepared named-variant payload codec at its original registration phase.
fn prepared_named_payload(
    fields: &[NamedField],
    codecs: &[Ident],
    effect: &TokenStream,
    enum_path: &Path,
    name: &Ident,
    policy: &Ident,
    output: &Ident,
) -> (TokenStream, TokenStream, TokenStream, TokenStream) {
    let names: Vec<_> = fields.iter().map(|field| &field.name).collect();
    let idents = prepared_named_ident_sets(codecs);
    let PreparedNamedFragments {
        properties,
        decode,
        encode,
        validate,
        write_fields,
    } = prepared_named_field_fragments(&names, codecs, &idents, effect);
    let clone_bindings = &idents.clone_bindings;
    let unknown_check = prepared_unknown_check(&names, effect);
    let extensions =
        prepared_named_codec_extensions(enum_path, name, &names, &validate, &write_fields, effect);
    let prep = quote_spanned! {Span::mixed_site()=>
        let __ast=#effect::SchemaAst::object(vec![#(#properties),*],#policy.unknown_fields)?;
        let __has_validator=true #(&& #codecs.has_type_validator())*;
        let __has_writer=true #(&& #codecs.has_writer())*;
        #clone_bindings
        let __output=#output.clone();
        let __decode_output=#output.clone();
        let __codec=#effect::PureCodec::with_context_ast(__ast,move|__encoded: &#effect::SharedPreparedJsonValue,__context|{
            let __view=__encoded.view(); if !matches!(__view.kind(),Some(#effect::PreparedJsonKind::Object)){return Err(#effect::SchemaIssue::new(#effect::SchemaIssueKind::TypeMismatch{expected:#effect::ValueKind::Record,actual:#effect::prepared_view_kind(__view)?}));}
            if #policy.unknown_fields==#effect::UnknownFields::Reject { #unknown_check }
            #(#decode)* Ok(#enum_path::#name{#(#names),*})
        },move|__value: &#enum_path,__context|{let #enum_path::#name{#(#names),*}=__value else{return Err(#effect::SchemaIssue::new(#effect::SchemaIssueKind::InvalidTag));};let __active=__context.map_or(#policy,|c|c.policy().parse);let mut __object=__output.admit_object(__active)?;#(#encode)* __object.finish()});
        #extensions
    };
    (
        prep,
        quote_spanned!(Span::mixed_site()=>__codec),
        quote!(|value: &#enum_path|if matches!(value,#enum_path::#name{..}){Some(value)}else{None}),
        quote!(|value| value),
    )
}

/// Generate a tagged enum codec with its explicitly selected prepared options.
fn expand_prepared(input: &SchemaEnumInput) -> syn::Result<TokenStream> {
    let effect = crate::expand::effect_crate_path()?;
    let enum_path = &input.enum_path;
    if input.variants.is_empty() {
        return Err(syn::Error::new(enum_path.span(), "enum needs variants"));
    }
    let mut seen = std::collections::BTreeSet::new();
    let mut declarations = Vec::new();
    let mut variants = Vec::new();
    for (index, variant) in input.variants.iter().enumerate() {
        let name = &variant.name;
        if !seen.insert(name.to_string()) {
            return Err(syn::Error::new(name.span(), "duplicate enum variant"));
        }
        let tag_var = format_ident!("__effect_enum_tag_{index}", span = Span::mixed_site());
        let mut codecs = Vec::new();
        match &variant.payload {
            Payload::Unit => {}
            Payload::Tuple(expression) => {
                let id = format_ident!("__effect_enum_codec_{index}_0", span = Span::mixed_site());
                declarations.push(quote!(let #id = #expression;));
                codecs.push(id);
            }
            Payload::Named(fields) => {
                let mut names = std::collections::BTreeSet::new();
                for (field_index, field) in fields.iter().enumerate() {
                    if !names.insert(field.name.to_string()) {
                        return Err(syn::Error::new(field.name.span(), "duplicate enum field"));
                    }
                    let id = format_ident!(
                        "__effect_enum_codec_{index}_{field_index}",
                        span = Span::mixed_site()
                    );
                    let expr = &field.codec;
                    declarations.push(quote!(let #id = #expr;));
                    codecs.push(id);
                }
            }
        }
        let tag = &variant.tag;
        declarations.push(quote!(let #tag_var = #tag;));
        variants.push((name, &variant.payload, tag_var, codecs));
    }
    let options = input
        .prepared_options
        .as_ref()
        .ok_or_else(|| syn::Error::new(enum_path.span(), "missing prepared options"))?;
    let option_bindings = options.iter().map(|(name, expr)| {
        let id = format_ident!("__effect_enum_{name}", span = Span::mixed_site());
        quote!(let #id = #expr;)
    });
    let tag_field = format_ident!("__effect_enum_tag_field", span = Span::mixed_site());
    let content = format_ident!("__effect_enum_content_field", span = Span::mixed_site());
    let policy = format_ident!("__effect_enum_policy", span = Span::mixed_site());
    let output = format_ident!("__effect_enum_output", span = Span::mixed_site());
    let validation = format_ident!("__effect_enum_validation", span = Span::mixed_site());
    let builder = format_ident!("__effect_enum_builder", span = Span::mixed_site());
    let mut registrations = Vec::new();
    for (name, payload, tag, codecs) in variants {
        let (preparation, codec, project, construct) = match payload {
            Payload::Unit => (
                quote!(),
                quote!(#effect::json_prepared_null(#output.clone(),#policy)),
                quote!(|value: &#enum_path| if matches!(value,#enum_path::#name){Some(&())}else{None}),
                quote!(|_| #enum_path::#name),
            ),
            Payload::Tuple(_) => {
                let codec = codecs
                    .first()
                    .ok_or_else(|| syn::Error::new(name.span(), "missing tuple codec"))?;
                (
                    quote!(),
                    quote!(#codec),
                    quote!(|value: &#enum_path| if let #enum_path::#name(inner)=value{Some(inner)}else{None}),
                    quote!(|inner|#enum_path::#name(inner)),
                )
            }
            Payload::Named(fields) => {
                prepared_named_payload(fields, &codecs, &effect, enum_path, name, &policy, &output)
            }
        };
        registrations.push(
            quote!({#preparation #builder=#builder.variant(#tag,#codec,#project,#construct)?;}),
        );
    }
    Ok(
        quote!((||->::core::result::Result<_,#effect::SchemaIssue>{#(#declarations)* #(#option_bindings)* let mut #builder=#effect::PreparedTaggedEnumBuilder::<#enum_path>::new(#tag_field,#content);#(#registrations)* #builder.finish(#policy,#output,#validation)})()),
    )
}
