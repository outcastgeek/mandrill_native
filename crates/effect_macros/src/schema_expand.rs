//! Expansion of typed record schema declarations.

use proc_macro2::{Ident, TokenStream};
use quote::{format_ident, quote, quote_spanned};
use std::collections::BTreeSet;
use syn::parse::{Parse, ParseStream};
use syn::punctuated::Punctuated;
use syn::spanned::Spanned;
use syn::{Attribute, Expr, Path, Token, braced, parenthesized};

/// Parsed field codec plus mutually exclusive absence/default forms; native expansion consumes values and preserves independent default witnesses.
struct SchemaField {
    /// Rust field identifier retained for construction and projection.
    name: Ident,
    /// Explicit codec expression selected for this field.
    codec: Expr,
    /// Whether the field uses the optional-value schema convention.
    optional: Option<(Expr, Expr, Option<Expr>)>,
    /// Retained syntax identifying an explicitly optional field.
    optional_attribute: bool,
    /// Optional callback supplying a missing field's default value.
    default_with: Option<Expr>,
}

impl Parse for SchemaField {
    /// Parse the selected schema grammar and reject conflicting field modifiers.
    ///
    /// # Parameters
    /// - `input` (`ParseStream<'_>`): Owned input decoded or consumed by this operation.
    ///
    /// # Returns
    /// Type: `syn::Result<Self>`.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let attributes = input.call(Attribute::parse_outer)?;
        let mut optional_attribute = false;
        let mut default_with = None;
        for attribute in attributes {
            if !attribute.path().is_ident("schema") {
                return Err(syn::Error::new(
                    attribute.span(),
                    "expected schema field attribute",
                ));
            }
            attribute.parse_nested_meta(|meta| {
                if meta.path.is_ident("optional") {
                    if optional_attribute {
                        return Err(meta.error("duplicate optional attribute"));
                    }
                    optional_attribute = true;
                    Ok(())
                } else if meta.path.is_ident("default_with") {
                    if default_with.is_some() {
                        return Err(meta.error("duplicate default_with attribute"));
                    }
                    default_with = Some(meta.value()?.parse()?);
                    Ok(())
                } else {
                    Err(meta.error("expected optional or default_with"))
                }
            })?;
        }
        if optional_attribute && default_with.is_some() {
            return Err(input.error("optional and default_with are mutually exclusive"));
        }
        let name = input.parse()?;
        input.parse::<Token![:]>()?;
        let codec = input.parse()?;
        let optional = if input.peek(Token![=>]) {
            input.parse::<Token![=>]>()?;
            let content;
            parenthesized!(content in input);
            let missing = content.parse()?;
            content.parse::<Token![,]>()?;
            let omit = content.parse()?;
            let default = if content.peek(Token![,]) {
                content.parse::<Token![,]>()?;
                if content.is_empty() {
                    None
                } else {
                    Some(content.parse()?)
                }
            } else {
                None
            };
            if !content.is_empty() {
                return Err(
                    content.error("expected `(missing, omit)` or `(missing, omit, pure_default)`")
                );
            }
            Some((missing, omit, default))
        } else {
            None
        };
        Ok(Self {
            name,
            codec,
            optional,
            optional_attribute,
            default_with,
        })
    }
}

/// A record declaration with mandatory parse policy; native form requires representation and unknown-field policy together.
pub struct RecordSchemaInput {
    /// Rust record type constructed by the generated schema.
    record: Path,
    /// Ordered schema-field declarations with their selected codecs.
    fields: Vec<SchemaField>,
    /// Runtime parse policy selected by the schema declaration.
    policy: Expr,
    /// Selected record representation for the generated codec.
    representation: Option<Expr>,
    /// Explicit policy for fields absent from the record declaration.
    unknown_fields: Option<Expr>,
    /// Optional prepared memory and operation selections.
    prepared_options: Option<Vec<(Ident, Expr)>>,
}

/// A record schema with separate environment-aware decode and encode selections.
pub struct EffectRecordInput {
    /// Rust record type constructed by the generated schema.
    record: Path,
    /// Ordered schema-field declarations with their selected codecs.
    fields: Vec<SchemaField>,
    /// Explicit configuration expression for the environment-aware record codec.
    options: Vec<(Ident, Expr)>,
    /// Environment selection used by record decoding callbacks.
    decode_env: Option<syn::Type>,
    /// Environment selection used by record encoding callbacks.
    encode_env: Option<syn::Type>,
}

/// Generate an environment-aware record codec from the selected field codecs.
fn expand_effect_record(input: EffectRecordInput) -> syn::Result<TokenStream> {
    let effect = crate::expand::effect_crate_path()?;
    let record = &input.record;
    let decode = input.decode_env.map_or_else(|| quote!(_), |ty| quote!(#ty));
    let encode = input.encode_env.map_or_else(|| quote!(_), |ty| quote!(#ty));
    let mut seen = BTreeSet::new();
    let mut declarations = Vec::new();
    let mut fields = Vec::new();
    for (index, field) in input.fields.iter().enumerate() {
        if !seen.insert(field.name.to_string()) {
            return Err(syn::Error::new(field.name.span(), "duplicate schema field"));
        }
        if field.optional.is_some() && (field.optional_attribute || field.default_with.is_some()) {
            return Err(syn::Error::new(
                field.name.span(),
                "conflicting field absence policies",
            ));
        }
        let name = &field.name;
        let codec = format_ident!(
            "__effect_schema_codec_{index}",
            span = proc_macro2::Span::mixed_site()
        );
        let default_factory = if let Some(factory) = &field.default_with {
            let factory = crate::prepared_program_expand::loop_factory(factory.clone(), &effect)?;
            let local = format_ident!(
                "__effect_schema_factory_{index}",
                span = proc_macro2::Span::mixed_site()
            );
            declarations.push(quote!(let #local = #factory;));
            Some(local)
        } else {
            None
        };
        let expression = &field.codec;
        declarations.push(quote!(let #codec = #expression;));
        let policy = if field.optional_attribute {
            let factory = quote!(|| #effect::effect_prepare! { description; program: effect_sync! { once; body: || None, }, });
            Some((false, factory, quote!(|value| value.is_none())))
        } else if let Some(local) = default_factory {
            Some((true, quote!(#local), quote!(())))
        } else if let Some((factory, omit, annotation)) = &field.optional {
            if annotation.is_some() {
                return Err(syn::Error::new(
                    name.span(),
                    "prepared effect records use default_with for defaults; a pure-default tuple is not supported",
                ));
            }
            let factory = crate::prepared_program_expand::loop_factory(factory.clone(), &effect)?;
            let factory_local = format_ident!(
                "__effect_schema_factory_{index}",
                span = proc_macro2::Span::mixed_site()
            );
            let omit_local = format_ident!(
                "__effect_schema_omit_{index}",
                span = proc_macro2::Span::mixed_site()
            );
            declarations.push(quote!(let #factory_local = #factory; let #omit_local = #omit;));
            Some((false, quote!(#factory_local), quote!(#omit_local)))
        } else {
            None
        };
        fields.push((name, codec, policy));
    }
    Ok(finish_effect_record(
        &effect,
        record,
        &decode,
        &encode,
        &declarations,
        &fields,
        &input.options,
    ))
}

/// Borrowed field identity, generated codec local and optional/default callback metadata.
type EffectRecordField<'a> = (&'a Ident, Ident, Option<(bool, TokenStream, TokenStream)>);

/// Emit record construction and field projection with inferred codec callback bounds.
fn finish_effect_record(
    effect: &TokenStream,
    record: &Path,
    decode: &TokenStream,
    encode: &TokenStream,
    declarations: &[TokenStream],
    fields: &[EffectRecordField<'_>],
    options: &[(Ident, Expr)],
) -> TokenStream {
    let option_declarations = options.iter().map(|(name, expression)| {
        let var = format_ident!(
            "__effect_schema_{name}",
            span = proc_macro2::Span::mixed_site()
        );
        quote!(let #var = #expression;)
    });
    let mut builder =
        quote!(#effect::PreparedEffectRecordBuilder::<#record, #decode, #encode, _>::new());
    for (name, codec, policy) in fields.iter().rev() {
        builder = match policy {
            None => {
                quote!(#builder.field(stringify!(#name), |value: &#record| &value.#name, #codec))
            }
            Some((true, factory, _)) => {
                quote!(#builder.default_with(stringify!(#name), |value: &#record| &value.#name, #codec, #factory, None))
            }
            Some((false, factory, omit)) => {
                quote!(#builder.optional(stringify!(#name), |value: &#record| &value.#name, #codec, #factory, #omit, None))
            }
        };
    }
    let names: Vec<_> = fields.iter().map(|(name, _, _)| *name).collect();
    let mut tuple = quote!(());
    for name in names.iter().rev() {
        tuple = quote!((#name, #tuple));
    }
    let ident = |name: &str| {
        format_ident!(
            "__effect_schema_{name}",
            span = proc_macro2::Span::mixed_site()
        )
    };
    let policy = ident("policy");
    let operations = ident("operations");
    let output = ident("output");
    let issues = ident("issues");
    let validation = ident("validation");
    let (map, classify) = if options.iter().any(|(name, _)| name == "on_error") {
        let on_error = ident("on_error");
        let into_schema = ident("into_schema_error");
        (quote!(#on_error), quote!(#into_schema))
    } else {
        (
            quote!(::core::convert::identity),
            quote!(::core::result::Result::Ok),
        )
    };
    let finish = if options.iter().any(|(name, _)| name == "representation") {
        let representation = ident("representation");
        let fields = ident("fields");
        quote!(#builder.finish_in(#policy, #effect::PreparedGenericRecordResources {
            operations: #operations,
            backing: ::std::sync::Arc::new(#effect::PreparedGenericRecordBacking::new(#representation, #fields)),
            issues: #issues, validation: #validation },
            |#tuple| #record { #(#names),* }, |value: #record| { let #record { #(#names),* } = value; #tuple }, #map, #classify))
    } else {
        quote!(#builder.finish(#policy, #effect::PreparedEffectRecordResources { operations: #operations, output: #output, issues: #issues, validation: #validation },
            |#tuple| #record { #(#names),* }, |value: #record| { let #record { #(#names),* } = value; #tuple }, #map, #classify))
    };
    quote!({ #(#declarations)* #(#option_declarations)* #finish })
}

/// Variants of schema input used by schema expand.
pub enum SchemaInput {
    /// Environment-aware array schema fields.
    EffectArray(
        #[doc = "Ordered environment-aware array schema fields."] crate::domain_expand::Fields,
    ),
    /// Environment-aware map schema fields.
    EffectMap(#[doc = "Ordered environment-aware map schema fields."] crate::domain_expand::Fields),
    /// Prepared sequence schema fields and operations.
    PreparedSequence(
        #[doc = "Ordered prepared sequence options and operation fields."]
        crate::domain_expand::Fields,
    ),
    /// Prepared object schema fields and operations.
    PreparedObject(
        #[doc = "Ordered prepared object options and operation fields."]
        crate::domain_expand::Fields,
    ),
    /// Prepared binary schema fields and operations.
    PreparedBinary(
        #[doc = "Ordered prepared binary options and operation fields."]
        crate::domain_expand::Fields,
    ),
    /// Environment-aware record schema declaration.
    EffectRecord(
        #[doc = "Parsed environment-aware record schema declaration."] Box<EffectRecordInput>,
    ),
    /// Ordinary or prepared record schema declaration.
    Record(
        #[doc = "Parsed ordinary or prepared record schema declaration."] Box<RecordSchemaInput>,
    ),
    /// Tagged enum schema declaration.
    Enum(
        #[doc = "Parsed tagged enum schema declaration."]
        Box<crate::schema_enum_expand::SchemaEnumInput>,
    ),
}

impl Parse for SchemaInput {
    /// Parse the selected schema grammar and reject conflicting field modifiers.
    ///
    /// # Parameters
    /// - `input` (`ParseStream<'_>`): Owned input decoded or consumed by this operation.
    ///
    /// # Returns
    /// Type: `syn::Result<Self>`.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let lookahead = input.fork();
        if let Ok(mode) = lookahead.parse::<Ident>()
            && mode == "prepared_effect"
            && lookahead.peek(Token![;])
        {
            input.parse::<Ident>()?;
            input.parse::<Token![;]>()?;
            return EffectRecordInput::parse(input)
                .map(|record| Self::EffectRecord(Box::new(record)));
        }
        let lookahead = input.fork();
        if let Ok(mode) = lookahead.parse::<Ident>()
            && mode == "prepared_binary"
            && lookahead.peek(Token![;])
        {
            input.parse::<Ident>()?;
            input.parse::<Token![;]>()?;
            return input.parse().map(Self::PreparedBinary);
        }
        let lookahead = input.fork();
        if let Ok(mode) = lookahead.parse::<Ident>()
            && mode == "prepared_object"
            && lookahead.peek(Token![;])
        {
            input.parse::<Ident>()?;
            input.parse::<Token![;]>()?;
            return input.parse().map(Self::PreparedObject);
        }
        let lookahead = input.fork();
        if let Ok(mode) = lookahead.parse::<Ident>()
            && mode == "prepared_sequence"
            && lookahead.peek(Token![;])
        {
            input.parse::<Ident>()?;
            input.parse::<Token![;]>()?;
            return input.parse().map(Self::PreparedSequence);
        }
        let lookahead = input.fork();
        if let Ok(mode) = lookahead.parse::<Ident>()
            && mode == "prepared_effect_map"
            && lookahead.peek(Token![;])
        {
            input.parse::<Ident>()?;
            input.parse::<Token![;]>()?;
            return input.parse().map(Self::EffectMap);
        }
        let lookahead = input.fork();
        if let Ok(mode) = lookahead.parse::<Ident>()
            && mode == "prepared_effect_array"
            && lookahead.peek(Token![;])
        {
            input.parse::<Ident>()?;
            input.parse::<Token![;]>()?;
            return input.parse().map(Self::EffectArray);
        }
        let lookahead = input.fork();
        if let Ok(mode) = lookahead.parse::<Ident>()
            && mode == "prepared"
            && lookahead.peek(Token![;])
        {
            input.parse::<Ident>()?;
            input.parse::<Token![;]>()?;
            if input.peek(Token![enum]) {
                return crate::schema_enum_expand::SchemaEnumInput::parse_prepared(input)
                    .map(|value| Self::Enum(Box::new(value)));
            }
            return RecordSchemaInput::parse_mode(input, true)
                .map(|parsed| Self::Record(Box::new(parsed)));
        }
        if input.peek(Token![enum]) {
            return input.parse().map(|parsed| Self::Enum(Box::new(parsed)));
        }
        input
            .parse::<RecordSchemaInput>()
            .map(|parsed| Self::Record(Box::new(parsed)))
    }
}

impl Parse for EffectRecordInput {
    /// Parse the selected schema grammar and reject conflicting field modifiers.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        input.parse::<Token![struct]>()?;
        let record = input.parse()?;
        let content;
        braced!(content in input);
        let fields = Punctuated::<SchemaField, Token![,]>::parse_terminated(&content)?;
        let mut options: Vec<(Ident, Expr)> = Vec::new();
        let mut decode_env = None;
        let mut encode_env = None;
        while !input.is_empty() {
            let name: Ident = input.parse()?;
            input.parse::<Token![:]>()?;
            match name.to_string().as_str() {
                "decode_env" if decode_env.is_none() => decode_env = Some(input.parse()?),
                "encode_env" if encode_env.is_none() => encode_env = Some(input.parse()?),
                "policy" | "operations" | "output" | "issues" | "validation" | "on_error"
                | "into_schema_error" | "representation" | "fields"
                    if !options.iter().any(|(key, _)| key == &name) =>
                {
                    options.push((name, input.parse()?));
                }
                _ => {
                    return Err(syn::Error::new(
                        name.span(),
                        "unknown or duplicate prepared effect record option",
                    ));
                }
            }
            if !input.is_empty() {
                input.parse::<Token![,]>()?;
            }
        }
        for name in ["policy", "operations", "issues", "validation"] {
            if !options.iter().any(|(key, _)| key == name) {
                return Err(input.error(format!("prepared effect record requires {name}")));
            }
        }
        let has_representation = options.iter().any(|(key, _)| key == "representation");
        let has_fields = options.iter().any(|(key, _)| key == "fields");
        let has_output = options.iter().any(|(key, _)| key == "output");
        if has_representation != has_fields || has_output == has_representation {
            return Err(input.error(
                "supply output for JSON or representation and fields together for generic records",
            ));
        }
        if decode_env.is_some() != encode_env.is_some() {
            return Err(input.error("decode_env and encode_env must be supplied together"));
        }
        if options.iter().any(|(key, _)| key == "on_error")
            != options.iter().any(|(key, _)| key == "into_schema_error")
        {
            return Err(input.error("on_error and into_schema_error must be supplied together"));
        }
        Ok(Self {
            record,
            fields: fields.into_iter().collect(),
            options,
            decode_env,
            encode_env,
        })
    }
}

impl Parse for RecordSchemaInput {
    /// Parse the selected schema grammar and reject conflicting field modifiers.
    ///
    /// # Parameters
    /// - `input` (`ParseStream<'_>`): Owned input decoded or consumed by this operation.
    ///
    /// # Returns
    /// Type: `syn::Result<Self>`.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        Self::parse_mode(input, false)
    }
}
impl RecordSchemaInput {
    /// Parse a record schema with ordinary or prepared options as explicitly selected.
    fn parse_mode(input: ParseStream<'_>, prepared: bool) -> syn::Result<Self> {
        input.parse::<Token![struct]>()?;
        let record = input.parse()?;
        let content;
        braced!(content in input);
        let fields = Punctuated::<SchemaField, Token![,]>::parse_terminated(&content)?;
        let mut policy = None;
        let mut representation = None;
        let mut unknown_fields = None;
        let mut prepared_options = Vec::new();
        while !input.is_empty() {
            let name: Ident = input.parse()?;
            input.parse::<Token![:]>()?;
            let value: Expr = input.parse()?;
            if prepared {
                if !matches!(
                    name.to_string().as_str(),
                    "policy" | "output" | "issues" | "validation"
                ) || prepared_options
                    .iter()
                    .any(|(key, _): &(Ident, Expr)| key == &name)
                {
                    return Err(syn::Error::new(
                        name.span(),
                        "unknown or duplicate prepared schema option",
                    ));
                }
                prepared_options.push((name, value));
                if input.peek(Token![,]) {
                    input.parse::<Token![,]>()?;
                } else if !input.is_empty() {
                    return Err(input.error("expected comma between schema options"));
                }
                continue;
            }
            match name.to_string().as_str() {
                "policy" if policy.is_none() => policy = Some(value),
                "representation" if representation.is_none() => representation = Some(value),
                "unknown_fields" if unknown_fields.is_none() => unknown_fields = Some(value),
                _ => {
                    return Err(syn::Error::new(
                        name.span(),
                        "unknown or duplicate schema option",
                    ));
                }
            }
            if input.peek(Token![,]) {
                input.parse::<Token![,]>()?;
            } else if !input.is_empty() {
                return Err(input.error("expected comma between schema options"));
            }
        }
        if prepared {
            for required in ["policy", "output", "issues", "validation"] {
                if !prepared_options.iter().any(|(key, _)| key == required) {
                    return Err(input.error(format!("prepared schema requires {required}")));
                }
            }
            let policy = prepared_options
                .iter()
                .find(|(key, _)| key == "policy")
                .map(|(_, value)| value.clone())
                .ok_or_else(|| input.error("schema requires an explicit policy"))?;
            return Ok(Self {
                record,
                fields: fields.into_iter().collect(),
                policy,
                representation: None,
                unknown_fields: None,
                prepared_options: Some(prepared_options),
            });
        }
        let policy = policy.ok_or_else(|| input.error("schema requires an explicit policy"))?;
        if representation.is_some() != unknown_fields.is_some() {
            return Err(input.error("native schemas require representation and unknown_fields"));
        }
        Ok(Self {
            record,
            fields: fields.into_iter().collect(),
            policy,
            representation,
            unknown_fields,
            prepared_options: None,
        })
    }
}

/// Dispatch schema syntax to its ordinary, effectful or prepared codec lowering.
/// # Parameters
/// - `input` (`SchemaInput`): The input value or factory consumed by this operation.
///
/// # Returns
/// Type: `syn::Result<TokenStream>`.
pub fn expand(input: SchemaInput) -> syn::Result<TokenStream> {
    match input {
        SchemaInput::EffectRecord(record) => expand_effect_record(*record),
        SchemaInput::PreparedBinary(fields) => expand_prepared_binary(fields),
        SchemaInput::PreparedObject(fields) => expand_prepared_object(fields),
        SchemaInput::PreparedSequence(fields) => expand_prepared_sequence(fields),
        SchemaInput::EffectMap(fields) => expand_effect_map(fields),
        SchemaInput::EffectArray(fields) => expand_effect_array(fields),
        SchemaInput::Record(record) => expand_record(&record),
        SchemaInput::Enum(variants) => crate::schema_enum_expand::expand(&variants),
    }
}

/// Construct a prepared binary schema using explicitly selected byte operations.
fn expand_prepared_binary(mut fields: crate::domain_expand::Fields) -> syn::Result<TokenStream> {
    let path = crate::expand::effect_crate_path()?;
    let binary = fields.take("binary")?;
    let codec = fields.take("codec")?;
    let bytes = fields.take("bytes")?;
    let errors = fields.take("errors")?;
    let banks = fields.take("banks")?;
    let output = fields.take("output")?;
    let policy = fields.take("policy")?;
    let result = if fields.contains("on_error") {
        let on_error = fields.role("on_error", 1, crate::domain_expand::BodyCategory::Native)?;
        quote!(#path::encoding::PreparedBinaryCodec::new_mapped(
            #binary, #codec, #path::encoding::PreparedBinaryCodecResources {
                bytes: #bytes, errors: #errors, banks: #banks, output: #output, policy: #policy
            }, #on_error))
    } else {
        quote!(#path::encoding::PreparedBinaryCodec::new(
            #binary, #codec, #bytes, #errors, #banks, #output, #policy))
    };
    fields.finish(result)
}

/// Construct a prepared object schema using explicit operations and capacities.
fn expand_prepared_object(mut fields: crate::domain_expand::Fields) -> syn::Result<TokenStream> {
    let path = crate::expand::effect_crate_path()?;
    let codec = fields.take("codec")?;
    let representation = fields.take("representation")?;
    let policy = fields.take("policy")?;
    let entries = fields.take("entries")?;
    let input_fields = fields.take("fields")?;
    let operations = fields.take("operations")?;
    let issues = fields.take("issues")?;
    let validation = fields.take("validation")?;
    let resources = quote!(#path::PreparedObjectCodecResources { entries: #entries, fields: #input_fields, operations: #operations, issues: #issues, validation: #validation });
    let result = match (
        fields.contains("on_error"),
        fields.contains("into_schema_error"),
    ) {
        (false, false) => {
            quote!(#path::PreparedObjectCodec::new(#codec, #representation, #policy, #resources))
        }
        (true, true) => {
            let on_error =
                fields.role("on_error", 1, crate::domain_expand::BodyCategory::Native)?;
            let into_schema = fields.role(
                "into_schema_error",
                1,
                crate::domain_expand::BodyCategory::Native,
            )?;
            quote!(#path::PreparedObjectCodec::new_mapped(#codec, #representation, #policy, #resources, #on_error, #into_schema))
        }
        _ => {
            return Err(syn::Error::new(
                proc_macro2::Span::call_site(),
                "on_error and into_schema_error must be supplied together",
            ));
        }
    };
    fields.finish(result)
}

/// Construct a prepared sequence schema using its selected element operations.
fn expand_prepared_sequence(mut fields: crate::domain_expand::Fields) -> syn::Result<TokenStream> {
    let path = crate::expand::effect_crate_path()?;
    let codec = fields.take("codec")?;
    let representation = fields.take("representation")?;
    let policy = fields.take("policy")?;
    let arrays = fields.take("arrays")?;
    let operations = fields.take("operations")?;
    let issues = fields.take("issues")?;
    let validation = fields.take("validation")?;
    let resources = quote!(#path::PreparedSequenceCodecResources { arrays: #arrays, operations: #operations, issues: #issues, validation: #validation });
    let result = match (
        fields.contains("on_error"),
        fields.contains("into_schema_error"),
    ) {
        (false, false) => {
            quote!(#path::PreparedSequenceCodec::new(#codec, #representation, #policy, #resources))
        }
        (true, true) => {
            let on_error =
                fields.role("on_error", 1, crate::domain_expand::BodyCategory::Native)?;
            let into_schema = fields.role(
                "into_schema_error",
                1,
                crate::domain_expand::BodyCategory::Native,
            )?;
            quote!(#path::PreparedSequenceCodec::new_mapped(#codec, #representation, #policy, #resources, #on_error, #into_schema))
        }
        _ => {
            return Err(syn::Error::new(
                proc_macro2::Span::call_site(),
                "on_error and into_schema_error must be supplied together",
            ));
        }
    };
    fields.finish(result)
}

/// Construct environment-aware map decoding and encoding from selected callbacks.
fn expand_effect_map(mut fields: crate::domain_expand::Fields) -> syn::Result<TokenStream> {
    let path = crate::expand::effect_crate_path()?;
    let codec = fields.take("codec")?;
    let policy = fields.take("policy")?;
    let entries = fields.take("entries")?;
    let input_fields = fields.take("fields")?;
    let names = fields.take("names")?;
    let output = fields.take("output")?;
    let operations = fields.take("operations")?;
    let issues = fields.take("issues")?;
    let validation = fields.take("validation")?;
    let resources = quote!(#path::PreparedJsonMapCodecResources { entries: #entries, fields: #input_fields, names: #names, output: #output, operations: #operations, issues: #issues, validation: #validation });
    let result = match (
        fields.contains("on_error"),
        fields.contains("into_schema_error"),
    ) {
        (false, false) => {
            quote!(#path::PreparedJsonMapCodec::new(#codec, #policy, #resources))
        }
        (true, true) => {
            let on_error =
                fields.role("on_error", 1, crate::domain_expand::BodyCategory::Native)?;
            let into_schema = fields.role(
                "into_schema_error",
                1,
                crate::domain_expand::BodyCategory::Native,
            )?;
            quote!(#path::PreparedJsonMapCodec::new_mapped(#codec, #policy, #resources, #on_error, #into_schema))
        }
        _ => {
            return Err(syn::Error::new(
                proc_macro2::Span::call_site(),
                "on_error and into_schema_error must be supplied together",
            ));
        }
    };
    fields.finish(result)
}

/// Construct environment-aware array decoding and encoding from selected callbacks.
fn expand_effect_array(mut fields: crate::domain_expand::Fields) -> syn::Result<TokenStream> {
    let path = crate::expand::effect_crate_path()?;
    let codec = fields.take("codec")?;
    let policy = fields.take("policy")?;
    let maximum = fields.take("maximum")?;
    let arrays = fields.take("arrays")?;
    let output = fields.take("output")?;
    let operations = fields.take("operations")?;
    let issues = fields.take("issues")?;
    let validation = fields.take("validation")?;
    let resources = quote!(#path::PreparedJsonArrayCodecResources { arrays: #arrays, output: #output,
        operations: #operations, issues: #issues, validation: #validation });
    let result = match (
        fields.contains("on_error"),
        fields.contains("into_schema_error"),
    ) {
        (false, false) => {
            quote!(#path::PreparedJsonArrayCodec::new(#codec, #policy, #maximum, #resources))
        }
        (true, true) => {
            let on_error =
                fields.role("on_error", 1, crate::domain_expand::BodyCategory::Native)?;
            let into_schema = fields.role(
                "into_schema_error",
                1,
                crate::domain_expand::BodyCategory::Native,
            )?;
            quote!(#path::PreparedJsonArrayCodec::new_mapped(#codec, #policy, #maximum, #resources, #on_error, #into_schema))
        }
        _ => {
            return Err(syn::Error::new(
                proc_macro2::Span::call_site(),
                "on_error and into_schema_error must be supplied together",
            ));
        }
    };
    fields.finish(result)
}

/// Select ordinary or prepared record lowering from the parsed record options.
///
/// # Parameters
/// - `input` (`RecordSchemaInput`): Owned input decoded or consumed by this operation.
///
/// # Returns
/// Type: `syn::Result<TokenStream>`.
fn expand_record(input: &RecordSchemaInput) -> syn::Result<TokenStream> {
    let effect = crate::expand::effect_crate_path()?;
    let mut names = BTreeSet::new();
    for field in &input.fields {
        if !names.insert(field.name.to_string()) {
            return Err(syn::Error::new(field.name.span(), "duplicate schema field"));
        }
    }
    input.prepared_options.as_deref().map_or_else(
        || expand_ordinary_record(input, &effect),
        |options| expand_prepared_record(input, options, &effect),
    )
}

/// Generate prepared record decoding and encoding with explicit memory options.
fn expand_prepared_record(
    input: &RecordSchemaInput,
    options: &[(Ident, Expr)],
    effect: &TokenStream,
) -> syn::Result<TokenStream> {
    let record = &input.record;
    if let Some(field) = input
        .fields
        .iter()
        .find(|field| field.optional_attribute || field.default_with.is_some())
    {
        return Err(syn::Error::new(
            field.name.span(),
            "prepared pure schemas use optional tuple forms",
        ));
    }
    let mut declarations = Vec::new();
    let mut fields = Vec::new();
    for (index, field) in input.fields.iter().enumerate() {
        let codec = format_ident!(
            "__effect_schema_codec_{index}",
            span = proc_macro2::Span::mixed_site()
        );
        let expression = &field.codec;
        declarations.push(quote!(let #codec = #expression;));
        let name = &field.name;
        let optional = if let Some((missing, omit, default)) = &field.optional {
            let missing_var = format_ident!(
                "__effect_schema_missing_{index}",
                span = proc_macro2::Span::mixed_site()
            );
            let omit_var = format_ident!(
                "__effect_schema_omit_{index}",
                span = proc_macro2::Span::mixed_site()
            );
            declarations.push(quote!(let #missing_var = #missing; let #omit_var = #omit;));
            let default_var = default.as_ref().map(|expression| {
                let var = format_ident!(
                    "__effect_schema_default_{index}",
                    span = proc_macro2::Span::mixed_site()
                );
                declarations.push(quote!(let #var = #expression;));
                var
            });
            Some((missing_var, omit_var, default_var))
        } else {
            None
        };
        fields.push((name, codec, optional));
    }
    let option_declarations = options.iter().map(|(name, expression)| {
        let var = format_ident!(
            "__effect_schema_{}",
            name,
            span = proc_macro2::Span::mixed_site()
        );
        quote!(let #var = #expression;)
    });
    let mut builder = quote!(#effect::PreparedRecordBuilder::<#record>::new());
    for (name, codec, optional) in fields.iter().rev() {
        builder = match optional {
            Some((missing, omit, Some(default))) => {
                quote!(#builder.optional_with_default(stringify!(#name), |value: &#record| &value.#name, #codec, #missing, #omit, #default))
            }
            Some((missing, omit, None)) => {
                quote!(#builder.optional(stringify!(#name), |value: &#record| &value.#name, #codec, #missing, #omit))
            }
            None => {
                quote!(#builder.field(stringify!(#name), |value: &#record| &value.#name, #codec))
            }
        };
    }
    let names: Vec<_> = input.fields.iter().map(|field| &field.name).collect();
    let mut pattern = quote!(());
    for name in names.iter().rev() {
        pattern = quote!((#name, #pattern));
    }
    let policy_var = format_ident!(
        "__effect_schema_policy",
        span = proc_macro2::Span::mixed_site()
    );
    let output_var = format_ident!(
        "__effect_schema_output",
        span = proc_macro2::Span::mixed_site()
    );
    let issues_var = format_ident!(
        "__effect_schema_issues",
        span = proc_macro2::Span::mixed_site()
    );
    let validation_var = format_ident!(
        "__effect_schema_validation",
        span = proc_macro2::Span::mixed_site()
    );
    Ok(
        quote!({ #(#declarations)* #(#option_declarations)* #builder.finish(#policy_var, #output_var, #issues_var, #validation_var, |#pattern| #record { #(#names),* }) }),
    )
}

/// Emit the native record builder with its selected field operations.
fn native_record_builder(
    input: &RecordSchemaInput,
    effect: &TokenStream,
    codec_vars: &[Ident],
) -> syn::Result<TokenStream> {
    let mut builder = quote!(#effect::NativeRecordBuilder::new());
    for (field, var) in input.fields.iter().zip(codec_vars).rev() {
        let name = &field.name;
        builder = if let Some(default) = &field.default_with {
            quote_spanned!(name.span().resolved_at(proc_macro2::Span::mixed_site())=> #builder.default_with_context(stringify!(#name), #var.clone(), #default, { let codec = #var; move |value, context| codec.validate_default_in_ref(value, context) }))
        } else if field.optional_attribute {
            quote_spanned!(name.span().resolved_at(proc_macro2::Span::mixed_site())=> #builder.optional(stringify!(#name), #var, || None, |value| value.is_none()))
        } else if let Some((missing, omit, None)) = &field.optional {
            quote_spanned!(name.span().resolved_at(proc_macro2::Span::mixed_site())=> #builder.optional(stringify!(#name), #var, #missing, #omit))
        } else if field.optional.is_some() {
            return Err(syn::Error::new(
                name.span(),
                "native defaults use #[schema(default_with = factory)]",
            ));
        } else {
            quote_spanned!(name.span().resolved_at(proc_macro2::Span::mixed_site())=> #builder.field(stringify!(#name), #var))
        };
    }
    Ok(builder)
}

/// Generate ordinary record schema fields, construction and projection callbacks.
fn expand_ordinary_record(
    input: &RecordSchemaInput,
    effect: &TokenStream,
) -> syn::Result<TokenStream> {
    let record = &input.record;
    let policy = &input.policy;
    let codec_vars: Vec<_> = input
        .fields
        .iter()
        .enumerate()
        .map(|(index, _)| format_ident!("__effect_schema_codec_{index}"))
        .collect();
    let definitions = input.fields.iter().zip(&codec_vars).map(|(field, var)| {
        let codec = &field.codec;
        quote_spanned!(codec.span().resolved_at(proc_macro2::Span::mixed_site())=> let #var = #codec;)
    });
    if let Some(representation) = &input.representation {
        let unknown = input
            .unknown_fields
            .as_ref()
            .ok_or_else(|| syn::Error::new(record.span(), "missing unknown_fields"))?;
        let builder = native_record_builder(input, effect, &codec_vars)?;
        let names: Vec<_> = input.fields.iter().map(|field| &field.name).collect();
        let mut tuple = quote!(());
        for name in names.iter().rev() {
            tuple = quote!((#name,#tuple));
        }
        return Ok(quote!({
            let __effect_schema_policy = #policy;
            #(#definitions)*
            #builder.finish(#representation,__effect_schema_policy,#unknown, |#tuple| #record { #(#names),* }, |value: #record| { let #record { #(#names),* } = value; #tuple })
        }));
    }
    if let Some(field) = input
        .fields
        .iter()
        .find(|field| field.optional_attribute || field.default_with.is_some())
    {
        return Err(syn::Error::new(
            field.name.span(),
            "schema field attributes require an explicit representation",
        ));
    }
    let mut builder = quote!(#effect::RecordBuilder::<#record>::new());
    for (field, var) in input.fields.iter().zip(&codec_vars).rev() {
        let name = &field.name;
        builder = match &field.optional {
            Some((missing, omit, Some(default))) => {
                quote_spanned!(name.span().resolved_at(proc_macro2::Span::mixed_site())=>
                    #builder.optional_with_default(
                        stringify!(#name), |value: &#record| &value.#name,
                        #var, #missing, #omit, #default,
                    )
                )
            }
            Some((missing, omit, None)) => {
                quote_spanned!(name.span().resolved_at(proc_macro2::Span::mixed_site())=>
                    #builder.optional(
                        stringify!(#name), |value: &#record| &value.#name,
                        #var, #missing, #omit,
                    )
                )
            }
            None => quote_spanned!(name.span().resolved_at(proc_macro2::Span::mixed_site())=>
                #builder.field(stringify!(#name), |value: &#record| &value.#name, #var)
            ),
        };
    }
    let field_names: Vec<_> = input.fields.iter().map(|field| &field.name).collect();
    let mut pattern = quote!(());
    for name in field_names.iter().rev() {
        pattern = quote!((#name, #pattern));
    }
    Ok(quote!({
        let __effect_schema_policy = #policy;
        #(#definitions)*
        #builder.finish(__effect_schema_policy, |#pattern| #record { #(#field_names),* })
    }))
}
