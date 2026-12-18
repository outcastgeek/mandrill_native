//! Typed inert SQL descriptions and row/SQL Effect projection over shared lowering.

use proc_macro2::{Span, TokenStream};
use quote::quote;
use syn::fold::Fold;
use syn::{
    Expr, Ident, Stmt, Token,
    ext::IdentExt,
    parse::{Parse, ParseStream, Parser},
    punctuated::Punctuated,
};
use syn::{parenthesized, parse_quote};

/// Ordered fields for a prepared SQL row operation.
struct PreparedRowsInput {
    /// Parsed ordered inputs consumed by the corresponding SQL constructor.
    fields: crate::domain_expand::Fields,
}
impl Parse for PreparedRowsInput {
    /// Parse the required SQL mode prefix and its ordered constructor fields.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let mode: Ident = input.parse()?;
        if mode != "prepared_rows" {
            return Err(syn::Error::new(mode.span(), "expected prepared_rows"));
        }
        input.parse::<Token![;]>()?;
        Ok(Self {
            fields: input.parse()?,
        })
    }
}
/// Construct the selected prepared row operation from ordered DSL fields.
fn prepared_rows(input: TokenStream, path: &TokenStream) -> syn::Result<TokenStream> {
    let PreparedRowsInput { mut fields } = syn::parse2(input)?;
    let memory = fields.transform("memory", |value, _| Ok(quote!(&(#value))))?;
    let region = fields.take("region")?;
    let capacity = fields.take("capacity")?;
    fields.finish(quote!(#path::PreparedSqlRowsPool::prepare(#memory, #region, #capacity)))
}

/// Ordered fields for an atomic SQL query operation.
struct AtomicQueryInput {
    /// Parsed ordered inputs consumed by the corresponding SQL constructor.
    fields: crate::domain_expand::Fields,
}
impl Parse for AtomicQueryInput {
    /// Parse the required SQL mode prefix and its ordered constructor fields.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let mode: Ident = input.parse()?;
        if mode != "atomic_query" {
            return Err(syn::Error::new(mode.span(), "expected atomic_query"));
        }
        input.parse::<Token![;]>()?;
        Ok(Self {
            fields: input.parse()?,
        })
    }
}
/// Lower an atomic query using the selected query fields and callbacks.
fn atomic_query(input: TokenStream) -> syn::Result<TokenStream> {
    let AtomicQueryInput { fields } = syn::parse2(input)?;
    atomic_rows(
        fields,
        "statement",
        &quote!(query_into_rows_atomic),
        &quote!(query_bytes_into_rows_atomic),
    )
}

/// Lower atomic row operations using the selected fields and facade path.
fn atomic_rows(
    mut fields: crate::domain_expand::Fields,
    source_field: &str,
    typed_method: &TokenStream,
    bytes_method: &TokenStream,
) -> syn::Result<TokenStream> {
    let client = fields.transform("client", |value, _| Ok(quote!(&(#value))))?;
    let storage = if fields.contains("storage") {
        Some(fields.take("storage")?)
    } else {
        None
    };
    let source = fields.take(source_field)?;
    let output = if !fields.contains("decoder")
        && ["column", "kind", "buffers"]
            .iter()
            .any(|name| fields.contains(name))
    {
        let column = fields.take("column")?;
        let kind = fields.take("kind")?;
        let rows = fields.take("rows")?;
        let buffers = fields.take("buffers")?;
        storage.map_or_else(
            || quote!(#client.#bytes_method(#source, #column, #kind, #rows, #buffers)),
            |storage| quote!(#client.#bytes_method(#storage, #source, #column, #kind, #rows, #buffers)),
        )
    } else {
        let decoder = fields.take("decoder")?;
        let rows = fields.take("rows")?;
        storage.map_or_else(
            || quote!(#client.#typed_method(#source, #decoder, #rows)),
            |storage| quote!(#client.#typed_method(#storage, #source, #decoder, #rows)),
        )
    };
    fields.finish(output)
}

/// Parsed statement description whose computation is lowered as a prepared program.
struct PreparedStatementInput {
    /// Parsed callback description retained for prepared-program lowering.
    description: Description,
}
impl Parse for PreparedStatementInput {
    /// Parse the required SQL mode prefix and its ordered constructor fields.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let mode: Ident = input.parse()?;
        if mode != "prepared_statement" {
            return Err(syn::Error::new(mode.span(), "expected prepared_statement"));
        }
        input.parse::<Token![;]>()?;
        Ok(Self {
            description: input.parse()?,
        })
    }
}
/// Lower the statement's typed description into a prepared SQL statement.
fn prepared_statement(input: TokenStream, path: &TokenStream) -> syn::Result<TokenStream> {
    let PreparedStatementInput {
        description: Description(entries),
    } = syn::parse2(input)?;
    let builder = Ident::new("__prepared_sql_builder", Span::mixed_site());
    let mut body = Vec::new();
    let mut pool = false;
    for entry in entries {
        match entry {
            Entry::Local(local) => body.push(quote!(#local)),
            Entry::Field(name, value) if name == "pool" && !pool => {
                pool = true;
                body.push(quote!(let #builder = (#value).reserve().map_err(#path::PreparedSqlStatementError::Memory)?;));
            }
            Entry::Field(name, _) => {
                return Err(syn::Error::new(
                    name.span(),
                    "expected one pool before SQL operations",
                ));
            }
            Entry::Call(name, values) => {
                if !pool {
                    return Err(syn::Error::new(
                        name.span(),
                        "pool must precede SQL operations",
                    ));
                }
                let method = name.to_string();
                if method == "null" {
                    arity(&name, &values, 0)?;
                    body.push(quote!(let #builder = #builder.null();));
                    continue;
                }
                arity(&name, &values, 1)?;
                let [value] = values.as_slice() else {
                    return Err(syn::Error::new(name.span(), "expected one argument"));
                };
                let operation = match method.as_str() {
                    "text" => quote!(text(&(#value))),
                    "identifier" => quote!(identifier(&(#value))),
                    "text_param" => quote!(text_param(&(#value))),
                    "blob" => quote!(blob(&(#value))),
                    "integer" => quote!(integer(#value)),
                    "real" => quote!(real(#value)),
                    "bindings" => quote!(bindings(#value)),
                    _ => {
                        return Err(syn::Error::new(
                            name.span(),
                            "expected text, identifier, null, integer, real, text_param, blob or bindings",
                        ));
                    }
                };
                body.push(quote!(let #builder = #builder.#operation;));
            }
        }
    }
    if !pool {
        return Err(syn::Error::new(Span::call_site(), "missing pool"));
    }
    Ok(
        quote!((|| -> ::core::result::Result<_, #path::PreparedSqlStatementError> { #(#body)* #builder.finish() })()),
    )
}
/// Ordered inputs selecting a prepared statement pool.
struct PreparedStatementPoolInput {
    /// Parsed ordered inputs consumed by the corresponding SQL constructor.
    fields: crate::domain_expand::Fields,
}
impl Parse for PreparedStatementPoolInput {
    /// Parse the required SQL mode prefix and its ordered constructor fields.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let mode: Ident = input.parse()?;
        if mode != "prepared_statement_pool" {
            return Err(syn::Error::new(
                mode.span(),
                "expected prepared_statement_pool",
            ));
        }
        input.parse::<Token![;]>()?;
        Ok(Self {
            fields: input.parse()?,
        })
    }
}
/// Construct a prepared statement pool from explicitly selected capacity fields.
fn prepared_statement_pool(input: TokenStream, path: &TokenStream) -> syn::Result<TokenStream> {
    let PreparedStatementPoolInput { mut fields } = syn::parse2(input)?;
    let memory = fields.transform("memory", |value, _| Ok(quote!(&(#value))))?;
    let region = fields.take("region")?;
    let capacity = fields.take("capacity")?;
    let pool = quote!(#path::PreparedSqlStatementPool::prepare(#memory, #region, #capacity));
    let output = if fields.contains("materialization_admission") {
        let admission = fields.take("materialization_admission")?;
        quote!(#pool.and_then(|pool| pool.with_materialization_admission(#admission)))
    } else {
        pool
    };
    fields.finish(output)
}

/// Ordered fields configuring an explicitly selected SQL client.
struct ClientInput {
    /// Parsed ordered inputs consumed by the corresponding SQL constructor.
    fields: crate::domain_expand::Fields,
}
impl Parse for ClientInput {
    /// Parse the required SQL mode prefix and its ordered constructor fields.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let mode: Ident = input.parse()?;
        if mode != "client" {
            return Err(syn::Error::new(mode.span(), "expected client"));
        }
        input.parse::<Token![;]>()?;
        Ok(Self {
            fields: input.parse()?,
        })
    }
}
/// Construct a SQL client with its explicitly selected provider and configuration.
fn client(input: TokenStream, path: &TokenStream) -> syn::Result<TokenStream> {
    let ClientInput { mut fields } = syn::parse2(input)?;
    let pool = fields.take("pool")?;
    let recipes = fields.take("recipes")?;
    let mut client = quote!(#path::SqlClient::new(#pool,#recipes));
    if fields.contains("row_lanes") {
        let lanes = fields.take("row_lanes")?;
        client = quote!(#client.with_row_lanes(#lanes));
    }
    let mut output = if fields.contains("pending_checkout_admission") {
        let admission = fields.take("pending_checkout_admission")?;
        quote!(#client.with_pending_checkout_admission(#admission))
    } else {
        quote!(::core::result::Result::<_, #path::__private::effect::memory::MemoryError>::Ok(#client))
    };
    if fields.contains("session_pool") {
        let sessions = fields.take("session_pool")?;
        output = quote!((#output).map(|client| client.with_session_pool(#sessions)));
    }
    fields.finish(output)
}

/// Ordered inputs selecting native prepared-row operations.
struct PreparedNativeRowsInput {
    /// Parsed ordered inputs consumed by the corresponding SQL constructor.
    fields: crate::domain_expand::Fields,
}
impl Parse for PreparedNativeRowsInput {
    /// Parse the required SQL mode prefix and its ordered constructor fields.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let mode: Ident = input.parse()?;
        if mode != "prepared_native_rows" {
            return Err(syn::Error::new(
                mode.span(),
                "expected prepared_native_rows",
            ));
        }
        input.parse::<Token![;]>()?;
        Ok(Self {
            fields: input.parse()?,
        })
    }
}
/// Construct native prepared-row operations with their selected row owner.
fn prepared_native_rows(input: TokenStream, path: &TokenStream) -> syn::Result<TokenStream> {
    let PreparedNativeRowsInput { mut fields } = syn::parse2(input)?;
    let memory = fields.transform("memory", |value, _| Ok(quote!(&(#value))))?;
    let region = fields.take("region")?;
    let capacity = fields.take("capacity")?;
    let output = if fields.contains("lanes") {
        let lanes = fields.take("lanes")?;
        quote!(#path::PreparedSqlRowLanes::prepare(#memory, #region, #lanes, #capacity))
    } else {
        quote!(#path::prepare_native_rows(#memory, #region, #capacity))
    };
    fields.finish(output)
}

/// Ordered inputs selecting a prepared SQL session pool.
struct PreparedSessionPoolInput {
    /// Parsed ordered inputs consumed by the corresponding SQL constructor.
    fields: crate::domain_expand::Fields,
}
impl Parse for PreparedSessionPoolInput {
    /// Parse the required SQL mode prefix and its ordered constructor fields.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let mode: Ident = input.parse()?;
        if mode != "prepared_session_pool" {
            return Err(syn::Error::new(
                mode.span(),
                "expected prepared_session_pool",
            ));
        }
        input.parse::<Token![;]>()?;
        Ok(Self {
            fields: input.parse()?,
        })
    }
}
/// Construct a prepared SQL session pool with explicit memory selections.
fn prepared_session_pool(input: TokenStream, path: &TokenStream) -> syn::Result<TokenStream> {
    let PreparedSessionPoolInput { mut fields } = syn::parse2(input)?;
    let memory = fields.transform("memory", |value, _| Ok(quote!(&(#value))))?;
    let region = fields.take("region")?;
    let capacity = fields.take("capacity")?;
    fields.finish(quote!(#path::PreparedSqlSessionPool::prepare(#memory, #region, #capacity)))
}

/// Ordered inputs selecting a prepared SQL batch pool.
struct BatchPoolInput {
    /// Parsed ordered inputs consumed by the corresponding SQL constructor.
    fields: crate::domain_expand::Fields,
}
impl Parse for BatchPoolInput {
    /// Parse the required SQL mode prefix and its ordered constructor fields.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let mode: Ident = input.parse()?;
        if mode != "prepared_batch_pool" {
            return Err(syn::Error::new(mode.span(), "expected prepared_batch_pool"));
        }
        input.parse::<Token![;]>()?;
        Ok(Self {
            fields: input.parse()?,
        })
    }
}
/// Construct a prepared SQL batch pool from explicit capacity selections.
fn prepared_batch_pool(input: TokenStream, path: &TokenStream) -> syn::Result<TokenStream> {
    let BatchPoolInput { mut fields } = syn::parse2(input)?;
    let memory = fields.transform("memory", |value, _| Ok(quote!(&(#value))))?;
    let region = fields.take("region")?;
    let capacity = fields.take("capacity")?;
    fields.finish(quote!(#path::PreparedSqlBatchPool::prepare(#memory, #region, #capacity)))
}
/// Parsed batch description lowered as a prepared program.
struct PreparedBatchInput {
    /// Parsed callback description retained for prepared-program lowering.
    description: Description,
}
impl Parse for PreparedBatchInput {
    /// Parse the required SQL mode prefix and its ordered constructor fields.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let mode: Ident = input.parse()?;
        if mode != "prepared_batch" {
            return Err(syn::Error::new(mode.span(), "expected prepared_batch"));
        }
        input.parse::<Token![;]>()?;
        Ok(Self {
            description: input.parse()?,
        })
    }
}
/// Lower a typed batch description into a prepared SQL batch.
fn prepared_batch(input: TokenStream, path: &TokenStream) -> syn::Result<TokenStream> {
    let PreparedBatchInput {
        description: Description(entries),
    } = syn::parse2(input)?;
    let builder = Ident::new("__prepared_batch_builder", Span::mixed_site());
    let mut body = Vec::new();
    let mut pool = false;
    for entry in entries {
        match entry {
            Entry::Local(local) => body.push(quote!(#local)),
            Entry::Field(name, value) if name == "pool" && !pool => {
                pool = true;
                body.push(quote!(let mut #builder = (#value).reserve().map_err(#path::PreparedSqlStatementError::Memory)?;));
            }
            Entry::Field(name, _) => {
                return Err(syn::Error::new(
                    name.span(),
                    "expected one pool before batch statements",
                ));
            }
            Entry::Call(name, values) => {
                if !pool {
                    return Err(syn::Error::new(
                        name.span(),
                        "pool must precede batch statements",
                    ));
                }
                if name == "statement" {
                    arity(&name, &values, 1)?;
                    let [value] = values.as_slice() else {
                        return Err(syn::Error::new(name.span(), "expected one statement"));
                    };
                    body.push(quote!(
                        if #builder.len() == #builder.capacity() {
                            return Err(#path::PreparedSqlStatementError::Memory(#path::__private::effect::memory::MemoryError::NoSlot));
                        }
                        #builder.try_push(#value).map_err(|_| #path::PreparedSqlStatementError::Memory(#path::__private::effect::memory::MemoryError::NoSlot))?;
                    ));
                } else if name == "statements" {
                    arity(&name, &values, 1)?;
                    let [value] = values.as_slice() else {
                        return Err(syn::Error::new(name.span(), "expected one statement iterator"));
                    };
                    body.push(quote!(
                        for __prepared_batch_stmt in #value {
                            if #builder.len() == #builder.capacity() {
                                return Err(#path::PreparedSqlStatementError::Memory(#path::__private::effect::memory::MemoryError::NoSlot));
                            }
                            #builder.try_push(__prepared_batch_stmt).map_err(|_| #path::PreparedSqlStatementError::Memory(#path::__private::effect::memory::MemoryError::NoSlot))?;
                        }
                    ));
                } else {
                    return Err(syn::Error::new(
                        name.span(),
                        "expected statement(...) or statements(...)",
                    ));
                }
            }
        }
    }
    if !pool {
        return Err(syn::Error::new(Span::call_site(), "missing pool"));
    }
    Ok(
        quote!((|| -> ::core::result::Result<_, #path::PreparedSqlStatementError> { #(#body)* Ok(#builder.finish()) })()),
    )
}
/// Ordered fields for atomic batch execution.
struct AtomicBatchInput {
    /// Parsed ordered inputs consumed by the corresponding SQL constructor.
    fields: crate::domain_expand::Fields,
}
impl Parse for AtomicBatchInput {
    /// Parse the required SQL mode prefix and its ordered constructor fields.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let mode: Ident = input.parse()?;
        if mode != "atomic_batch" {
            return Err(syn::Error::new(mode.span(), "expected atomic_batch"));
        }
        input.parse::<Token![;]>()?;
        Ok(Self {
            fields: input.parse()?,
        })
    }
}
/// Lower atomic batch execution using its explicitly selected fields.
fn atomic_batch(input: TokenStream) -> syn::Result<TokenStream> {
    let AtomicBatchInput { fields } = syn::parse2(input)?;
    atomic_rows(
        fields,
        "batch",
        &quote!(batch_into_rows_atomic),
        &quote!(batch_bytes_into_rows_atomic),
    )
}

/// Ordered fields reserving SQL session capacity.
struct ReserveSessionInput {
    /// Parsed ordered inputs consumed by the corresponding SQL constructor.
    fields: crate::domain_expand::Fields,
}
impl Parse for ReserveSessionInput {
    /// Parse the required SQL mode prefix and its ordered constructor fields.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let mode: Ident = input.parse()?;
        if mode != "reserve_session" {
            return Err(syn::Error::new(mode.span(), "expected reserve_session"));
        }
        input.parse::<Token![;]>()?;
        Ok(Self {
            fields: input.parse()?,
        })
    }
}
/// Emit SQL session reservation from the selected capacity and owner fields.
fn reserve_session(input: TokenStream) -> syn::Result<TokenStream> {
    let ReserveSessionInput { mut fields } = syn::parse2(input)?;
    let client = fields.transform("client", |value, _| Ok(quote!(&(#value))))?;
    fields.finish(quote!(#client.kernel().reserve_prepared_session()))
}

/// Ordered fields reserving SQL row capacity.
struct ReserveRowsInput {
    /// Parsed ordered inputs consumed by the corresponding SQL constructor.
    fields: crate::domain_expand::Fields,
}
impl Parse for ReserveRowsInput {
    /// Parse the required SQL mode prefix and its ordered constructor fields.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let mode: Ident = input.parse()?;
        if mode != "reserve_rows" {
            return Err(syn::Error::new(mode.span(), "expected reserve_rows"));
        }
        input.parse::<Token![;]>()?;
        Ok(Self {
            fields: input.parse()?,
        })
    }
}
/// Emit SQL row reservation from the selected capacity and owner fields.
fn reserve_rows(input: TokenStream) -> syn::Result<TokenStream> {
    let ReserveRowsInput { mut fields } = syn::parse2(input)?;
    let client = fields.transform("client", |value, _| Ok(quote!(&(#value))))?;
    fields.finish(quote!(#client.kernel().reserve_prepared_rows()))
}

/// One ordered descriptor operation, retaining caller spans and evaluation order.
enum Entry {
    /// Pure local bindings stay in the inert description's ordinary Rust block.
    Local(#[doc = "Native local declaration retained in the description block."] Box<Stmt>),
    /// Named configuration is evaluated once at its declared position.
    Field(
        #[doc = "Configuration field name with its original diagnostic span."] Ident,
        #[doc = "Selected field expression evaluated at this position."] Box<Expr>,
    ),
    /// Ordered call-shaped operation with native typed expressions.
    Call(
        #[doc = "Operation name with its original diagnostic span."] Ident,
        #[doc = "Ordered native arguments supplied to the operation."] Vec<Expr>,
    ),
}
/// Parsed statement/mutation configuration; effectful construction is never inferred.
struct Description(
    #[doc = "Configuration and operation entries in source evaluation order."] Vec<Entry>,
);
impl Parse for Description {
    /// Parse only known descriptor shapes; semantic diagnostics retain original field spans.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let mut entries = Vec::new();
        while !input.is_empty() {
            if input.peek(Token![let]) {
                entries.push(Entry::Local(Box::new(input.parse()?)));
                continue;
            }
            let name = Ident::parse_any(input)?;
            if input.peek(Token![:]) {
                input.parse::<Token![:]>()?;
                let value = input.parse()?;
                entries.push(Entry::Field(name, Box::new(value)));
                if !input.is_empty() {
                    input.parse::<Token![,]>()?;
                }
            } else {
                let content;
                parenthesized!(content in input);
                let values = Punctuated::<Expr, Token![,]>::parse_terminated(&content)?
                    .into_iter()
                    .collect();
                entries.push(Entry::Call(name, values));
                input.parse::<Token![;]>()?;
            }
        }
        Ok(Self(entries))
    }
}
/// Enforce a fixed native operation arity at the call's source span.
fn arity(name: &Ident, values: &[Expr], expected: usize) -> syn::Result<()> {
    if values.len() != expected {
        return Err(syn::Error::new(
            name.span(),
            format!("`{name}` requires {expected} argument(s)"),
        ));
    }
    Ok(())
}
/// Validate static identifier structure where known, leaving dynamic identifiers to typed runtime checks.
fn literal_identifier(value: &Expr) -> syn::Result<()> {
    if let Expr::Lit(literal) = value
        && let syn::Lit::Str(value) = &literal.lit
    {
        let text = value.value();
        if text.contains('\0') || text.split('.').any(|part| part.trim().is_empty()) {
            return Err(syn::Error::new(
                value.span(),
                "identifier parts must be nonempty and contain no NUL",
            ));
        }
    }
    Ok(())
}
/// Extract a string literal's text when an expression is a direct string literal.
fn literal_str(value: &Expr) -> Option<String> {
    if let Expr::Lit(literal) = value
        && let syn::Lit::Str(text) = &literal.lit
    {
        Some(text.value())
    } else {
        None
    }
}
/// Compute the exact UTF-8 byte length of a statically known double-quoted identifier.
fn quoted_identifier_bytes(text: &str) -> usize {
    text.split('.').fold(text.len(), |total, part| {
        total
            .saturating_add(part.matches('"').count())
            .saturating_add(2)
    })
}
/// Lower D02 with a first-error builder, moving native bindings without cloning application payloads.
fn statement(input: TokenStream, path: &TokenStream) -> syn::Result<TokenStream> {
    let Description(entries) = syn::parse2(input)?;
    let mut body = Vec::new();
    let mut predicate = false;
    let mut sql_bytes: usize = 0;
    let mut params: usize = 0;
    let builder = Ident::new("__sql_builder", Span::mixed_site());
    for entry in entries {
        match entry {
            Entry::Local(local) => body.push(quote!(#local)),
            Entry::Field(name, value) => {
                if name != "text" {
                    return Err(syn::Error::new(
                        name.span(),
                        "SQL named configuration supports `text:`; use ordered calls for identifier/fragment/where/param",
                    ));
                }
                match literal_str(&value) {
                    Some(text) => {
                        sql_bytes = sql_bytes.saturating_add(text.len());
                        let operation =
                            Ident::new("text_str", name.span().resolved_at(Span::mixed_site()));
                        body.push(quote!(let #builder = #builder.#operation(#value);));
                    }
                    None => body.push(quote!(let #builder = #builder.text(#value);)),
                }
            }
            Entry::Call(name, values) => {
                arity(&name, &values, 1)?;
                let [value] = values.as_slice() else {
                    return Err(syn::Error::new(name.span(), "expected one argument"));
                };
                let operation = match name.to_string().as_str() {
                    "text" => literal_str(value).map_or_else(
                        || Ident::new("text", name.span().resolved_at(Span::mixed_site())),
                        |text| {
                            sql_bytes = sql_bytes.saturating_add(text.len());
                            Ident::new("text_str", name.span().resolved_at(Span::mixed_site()))
                        },
                    ),
                    "identifier" => {
                        literal_identifier(value)?;
                        if let Some(text) = literal_str(value) {
                            sql_bytes = sql_bytes.saturating_add(quoted_identifier_bytes(&text));
                        }
                        Ident::new("identifier", name.span().resolved_at(Span::mixed_site()))
                    }
                    "fragment" => {
                        Ident::new("fragment", name.span().resolved_at(Span::mixed_site()))
                    }
                    "param" => {
                        sql_bytes = sql_bytes.saturating_add(1);
                        params = params.saturating_add(1);
                        Ident::new("param", name.span().resolved_at(Span::mixed_site()))
                    }
                    "where" => {
                        if predicate {
                            return Err(syn::Error::new(
                                name.span(),
                                "SQL statement has more than one WHERE predicate",
                            ));
                        }
                        predicate = true;
                        sql_bytes = sql_bytes.saturating_add(" WHERE ".len());
                        Ident::new("predicate", name.span().resolved_at(Span::mixed_site()))
                    }
                    _ => {
                        return Err(syn::Error::new(
                            name.span(),
                            "unknown SQL operation; expected text/identifier/fragment/where/param",
                        ));
                    }
                };
                body.push(quote!(let #builder = #builder.#operation(#value);));
            }
        }
    }
    Ok(
        quote!({ let #builder = #path::StatementBuilder::with_capacity(#sql_bytes, #params); #(#body)* #builder.finish() }),
    )
}
/// Lower D03/D04 with nonempty assignments, literal duplicate diagnostics and exactly one guard.
fn mutation(input: TokenStream, path: &TokenStream, update: bool) -> syn::Result<TokenStream> {
    let Description(entries) = syn::parse2(input)?;
    let mut table = false;
    let mut count = 0;
    let mut predicate = None;
    let mut body = Vec::new();
    let mut columns = std::collections::HashSet::new();
    let builder = Ident::new("__sql_mutation", Span::mixed_site());
    let guard = Ident::new("__sql_predicate", Span::mixed_site());
    for entry in entries {
        match entry {
            Entry::Local(local) => body.push(quote!(#local)),
            Entry::Field(name, value) if name == "table" => {
                if table {
                    return Err(syn::Error::new(name.span(), "duplicate table field"));
                }
                if count > 0 {
                    return Err(syn::Error::new(
                        name.span(),
                        "table must precede assignments",
                    ));
                }
                literal_identifier(&value)?;
                table = true;
                body.push(quote!(let #builder = #path::MutationBuilder::new(#value);));
            }
            Entry::Call(name, values) if name == "value" && !update || name == "set" && update => {
                if !table {
                    return Err(syn::Error::new(
                        name.span(),
                        "table is required before assignments",
                    ));
                }
                if predicate.is_some() {
                    return Err(syn::Error::new(
                        name.span(),
                        "WHERE must follow all assignments",
                    ));
                }
                body.push(mutation_assignment(&name, &values, &mut columns, &builder)?);
                count += 1;
            }
            Entry::Call(name, values) if name == "where" && update => {
                arity(&name, &values, 1)?;
                if predicate.is_some() {
                    return Err(syn::Error::new(
                        name.span(),
                        "guarded update requires exactly one WHERE predicate",
                    ));
                }
                if count == 0 {
                    return Err(syn::Error::new(
                        name.span(),
                        "UPDATE assignments must precede WHERE",
                    ));
                }
                let [value] = values.as_slice() else {
                    return Err(syn::Error::new(name.span(), "expected one argument"));
                };
                body.push(quote!(let #guard = #value;));
                predicate = Some(name.span());
            }
            Entry::Field(name, _) | Entry::Call(name, _) => {
                return Err(syn::Error::new(
                    name.span(),
                    if update {
                        "expected table:, set(column,value); or where(typed_predicate);"
                    } else {
                        "expected table: or value(column,value);"
                    },
                ));
            }
        }
    }
    if !table {
        return Err(syn::Error::new(Span::call_site(), "missing table field"));
    }
    if count == 0 {
        return Err(syn::Error::new(
            Span::call_site(),
            "mutation requires at least one assignment",
        ));
    }
    let finish = if update {
        if predicate.is_none() {
            return Err(syn::Error::new(
                Span::call_site(),
                "guarded update requires exactly one WHERE predicate",
            ));
        }
        quote!(#builder.update(#guard))
    } else {
        quote!(#builder.insert())
    };
    Ok(quote!({#(#body)* #finish}))
}

/// Validate and lower a mutation assignment using the selected row binding.
fn mutation_assignment(
    name: &Ident,
    values: &[Expr],
    columns: &mut std::collections::HashSet<String>,
    builder: &Ident,
) -> syn::Result<TokenStream> {
    arity(name, values, 2)?;
    let [column, value] = values else {
        return Err(syn::Error::new(name.span(), "expected column and value"));
    };
    literal_identifier(column)?;
    if let Expr::Lit(literal) = column
        && let syn::Lit::Str(column) = &literal.lit
        && !columns.insert(column.value())
    {
        return Err(syn::Error::new(column.span(), "duplicate mutation column"));
    }
    Ok(quote!(let #builder = #builder.value(#column, #value);))
}

/// Unqualified native row helper identities eligible for row-step lowering.
const ROW_HELPERS: &[&str] = &[
    "column",
    "optional_column",
    "native_column",
    "refine",
    "validate",
    "choice_text",
];

/// Rewrites only D05-local operations while preserving ordinary nested callbacks/items/macros.
struct RowLocals {
    /// Hygienic renamed extension path.
    path: TokenStream,
}
impl Fold for RowLocals {
    /// Give native reads/refinements a typed row binding; arbitrary Results remain ordinary Rust.
    fn fold_expr(&mut self, expr: Expr) -> Expr {
        if matches!(&expr, Expr::Closure(_) | Expr::Async(_)) {
            expr
        } else if let Expr::Call(mut call) = expr {
            call.args = call
                .args
                .into_iter()
                .map(|expr| self.fold_expr(expr))
                .collect();
            if let Expr::Path(function) = call.func.as_ref()
                && function.path.segments.len() == 1
            {
                let Some(segment) = function.path.segments.first() else {
                    return Expr::Call(call);
                };
                let name = segment.ident.to_string();
                if ROW_HELPERS.contains(&name.as_str()) {
                    let path = &self.path;
                    let Some(segment) = function.path.segments.first() else {
                        return Expr::Call(call);
                    };
                    let name = &segment.ident;
                    let arguments = &segment.arguments;
                    call.func = Box::new(parse_quote!(#path::__private::#name #arguments));
                }
            }
            Expr::Call(call)
        } else {
            syn::fold::fold_expr(self, expr)
        }
    }
    /// Nested items retain their own reader/error/lifetime language boundary.
    fn fold_item(&mut self, item: syn::Item) -> syn::Item {
        item
    }
}
/// Lower D05 row bodies through the shared context callback and owned row-program carrier.
fn row_program(input: TokenStream, path: &TokenStream) -> syn::Result<TokenStream> {
    let mut step_tokens = input.clone().into_iter();
    if matches!((step_tokens.next(), step_tokens.next()),
        (Some(proc_macro2::TokenTree::Ident(mode)), Some(proc_macro2::TokenTree::Punct(separator)))
        if mode == "step" && separator.as_char() == ';')
    {
        let call = syn::parse2::<syn::ExprCall>(step_tokens.collect())?;
        return row_step(call, path);
    }
    let mut prefix = input.clone().into_iter();
    let mut storage = None;
    let input = match (prefix.next(), prefix.next()) {
        (Some(proc_macro2::TokenTree::Ident(mode)), Some(proc_macro2::TokenTree::Group(args)))
            if mode == "capacity" && args.delimiter() == proc_macro2::Delimiter::Parenthesis =>
        {
            if !matches!(prefix.next(), Some(proc_macro2::TokenTree::Punct(end)) if end.as_char() == ';')
            {
                return Err(syn::Error::new(
                    mode.span(),
                    "row capacity requires a trailing semicolon",
                ));
            }
            let args = Punctuated::<Expr, Token![,]>::parse_terminated.parse2(args.stream())?;
            if args.len() != 4 {
                return Err(syn::Error::new(
                    mode.span(),
                    "row capacity expects memory, region, runs and scoped execution",
                ));
            }
            let mut args = args.into_iter();
            let memory = args
                .next()
                .ok_or_else(|| syn::Error::new(mode.span(), "missing row memory"))?;
            let region = args
                .next()
                .ok_or_else(|| syn::Error::new(mode.span(), "missing row region"))?;
            let runs = args
                .next()
                .ok_or_else(|| syn::Error::new(mode.span(), "missing row run capacity"))?;
            let execution = args.next().ok_or_else(|| {
                syn::Error::new(mode.span(), "missing row scoped execution capability")
            })?;
            storage = Some((memory, region, runs, execution));
            prefix.collect()
        }
        _ => input,
    };
    let mut tokens = input.clone().into_iter();
    if matches!((tokens.next(), tokens.next()),
        (Some(proc_macro2::TokenTree::Ident(name)), Some(proc_macro2::TokenTree::Punct(colon)))
        if name == "project_with_env" && colon.as_char() == ':')
    {
        return row_project_with_env(input, storage.is_some(), path);
    }
    let mut tokens = input.clone().into_iter();
    if matches!((tokens.next(), tokens.next()),
        (Some(proc_macro2::TokenTree::Ident(name)), Some(proc_macro2::TokenTree::Punct(colon)))
        if name == "project" && colon.as_char() == ':')
    {
        return row_project(input, storage.is_some(), path);
    }
    let mut factory_tokens = input.clone().into_iter();
    if matches!((factory_tokens.next(), factory_tokens.next()),
        (Some(proc_macro2::TokenTree::Ident(name)), Some(proc_macro2::TokenTree::Punct(colon)))
        if name == "factory" && colon.as_char() == ':')
    {
        let (memory, region, runs, execution) = storage.ok_or_else(|| {
            syn::Error::new(
                Span::call_site(),
                "row factory requires capacity(memory, region, runs, execution);",
            )
        })?;
        let input = syn::parse2::<crate::callback_expand::Input>(input)?;
        input.mode(&[], "default")?;
        let mut fields = input.fields;
        let factory = fields.role("factory", 1, crate::domain_expand::BodyCategory::Native)?;
        return fields
            .finish(quote!(#path::RowDecoder::from_program(&(#memory), #region, #runs, &(#execution), #factory)));
    }
    let statements = syn::parse::Parser::parse2(syn::Block::parse_within, input)?;
    let mut locals = RowLocals { path: path.clone() };
    let statements = statements
        .into_iter()
        .map(|statement| locals.fold_stmt(statement))
        .collect();
    let (memory, region, runs, execution) = storage.ok_or_else(|| {
        syn::Error::new(
            Span::call_site(),
            "row programs require capacity(memory, region, runs, execution); before their body",
        )
    })?;
    let callback = crate::context_expand::reusable_row_callback(statements);
    Ok(
        quote!(#path::RowDecoder::from_program(&(#memory), #region, #runs, &(#execution), #callback)),
    )
}

/// Lower only recognized native row-helper calls, retaining their generic arguments.
fn row_step(call: syn::ExprCall, path: &TokenStream) -> syn::Result<TokenStream> {
    let valid =
        if let Expr::Path(function) = call.func.as_ref() {
            function.qself.is_none()
                && function.path.leading_colon.is_none()
                && function.path.segments.len() == 1
                && function.path.segments.first().is_some_and(|segment| {
                    ROW_HELPERS.contains(&segment.ident.to_string().as_str())
                })
        } else {
            false
        };
    if !valid {
        return Err(syn::Error::new_spanned(
            &call.func,
            "row step requires one unqualified native row helper",
        ));
    }
    let output = RowLocals { path: path.clone() }.fold_expr(Expr::Call(call));
    Ok(quote!(#output))
}

/// Lower row projection with an explicitly selected environment-aware callback.
fn row_project_with_env(
    input: TokenStream,
    has_storage: bool,
    path: &TokenStream,
) -> syn::Result<TokenStream> {
    let input = syn::parse2::<crate::callback_expand::Input>(input)?;
    input.mode(&[], "default")?;
    let mut fields = input.fields;
    let project = fields.role(
        "project_with_env",
        2,
        crate::domain_expand::BodyCategory::Native,
    )?;
    if has_storage {
        return Err(syn::Error::new(
            Span::call_site(),
            "projection storage uses memory and region fields",
        ));
    }
    if fields.contains("memory") {
        let memory = fields.transform("memory", |value, _| Ok(quote!(&(#value))))?;
        let region = fields.transform("region", |value, _| Ok(quote!(#value)))?;
        return fields.finish_inferred(quote!(A, R, F), &[("project_with_env", quote!(F)), ("memory", quote!(&#path::__private::effect::memory::PreparedMemory<'static>)), ("region", quote!(#path::__private::effect::memory::RegionId))],
            quote!(::core::result::Result<#path::RowDecoder<A, R>, #path::__private::effect::memory::MemoryError>),
            quote!(A: Send + 'static, R: Send + Sync + 'static, F: Fn(&#path::sqlx::TursoRow, &R) -> ::core::result::Result<A, #path::RowError> + Send + Sync + 'static),
            quote!(#path::RowDecoder::pure_with_env_in(#memory, #region, #project)));
    }
    fields.finish_inferred(
        quote!(A, R),
        &[(
            "project_with_env",
            quote!(fn(&#path::sqlx::TursoRow, &R) -> ::core::result::Result<A, #path::RowError>),
        )],
        quote!(#path::RowDecoder<A, R>),
        quote!(A: Send + 'static, R: Send + Sync + 'static),
        quote!(#path::RowDecoder::pure_with_env(#project)),
    )
}

/// Lower row projection using the selected row and projection callback.
fn row_project(
    input: TokenStream,
    has_storage: bool,
    path: &TokenStream,
) -> syn::Result<TokenStream> {
    let input = syn::parse2::<crate::callback_expand::Input>(input)?;
    input.mode(&[], "default")?;
    let mut fields = input.fields;
    let project = fields.role("project", 1, crate::domain_expand::BodyCategory::Native)?;
    if has_storage {
        return Err(syn::Error::new(
            Span::call_site(),
            "projection storage uses memory and region fields",
        ));
    }
    if fields.contains("memory") {
        let memory = fields.transform("memory", |value, _| Ok(quote!(&(#value))))?;
        let region = fields.transform("region", |value, _| Ok(quote!(#value)))?;
        return fields.finish_inferred(quote!(A, R, F), &[("project", quote!(F)), ("memory", quote!(&#path::__private::effect::memory::PreparedMemory<'static>)), ("region", quote!(#path::__private::effect::memory::RegionId))],
            quote!(::core::result::Result<#path::RowDecoder<A, R>, #path::__private::effect::memory::MemoryError>),
            quote!(A: Send + 'static, R: Send + Sync + 'static, F: Fn(&#path::sqlx::TursoRow) -> ::core::result::Result<A, #path::RowError> + Send + Sync + 'static),
            quote!(#path::RowDecoder::pure_in(#memory, #region, #project)));
    }
    fields.finish_inferred(
        quote!(A, R),
        &[(
            "project",
            quote!(fn(&#path::sqlx::TursoRow) -> ::core::result::Result<A, #path::RowError>),
        )],
        quote!(#path::RowDecoder<A, R>),
        quote!(A: Send + 'static, R: Send + Sync + 'static),
        quote!(#path::RowDecoder::pure(#project)),
    )
}

/// Projection grammar keeps selection, handle and body evaluation distinct and inert.
struct WithInput {
    /// Ordered fields retain configuration evaluation order.
    fields: Vec<(Ident, Expr)>,
    /// Optional inline run argument and body.
    inline: Option<(syn::Pat, Vec<Stmt>)>,
}
impl Parse for WithInput {
    /// Parse named `select/handle/project/on_error/errors/effect/run` and inline run |client| { body }.
    fn parse(input: ParseStream<'_>) -> syn::Result<Self> {
        let mut fields = Vec::new();
        let mut inline = None;
        while !input.is_empty() {
            let name: Ident = input.parse()?;
            if name == "run" && input.peek(Token![|]) {
                if inline.is_some() {
                    return Err(syn::Error::new(name.span(), "duplicate inline run body"));
                }
                input.parse::<Token![|]>()?;
                let arg = syn::Pat::parse_single(input)?;
                input.parse::<Token![|]>()?;
                let block: syn::Block = input.parse()?;
                inline = Some((arg, block.stmts));
                if input.peek(Token![,]) {
                    input.parse::<Token![,]>()?;
                }
            } else {
                input.parse::<Token![:]>()?;
                fields.push((name, input.parse()?));
                if !input.is_empty() {
                    input.parse::<Token![,]>()?;
                }
            }
        }
        Ok(Self { fields, inline })
    }
}
/// Lower D06 explicit selection/projection with mutually exclusive inline/extracted bodies.
fn with_sql(input: TokenStream, path: &TokenStream) -> syn::Result<TokenStream> {
    let WithInput { fields, inline } = syn::parse2(input)?;
    let mut selected = None;
    let mut effect = None;
    let mut helper = None;
    let mut errors = None;
    let mut body = Vec::new();
    let mut seen = std::collections::HashSet::new();
    for (index, (name, value)) in fields.into_iter().enumerate() {
        if !seen.insert(name.to_string()) {
            return Err(syn::Error::new(name.span(), "duplicate sql_with field"));
        }
        let variable = Ident::new(&format!("__sql_field_{index}"), Span::mixed_site());
        body.push(quote!(let #variable = #value;));
        match name.to_string().as_str() {
            "select" | "project" => {
                if selected.is_some() {
                    return Err(syn::Error::new(
                        name.span(),
                        "select/project/handle forms are mutually exclusive",
                    ));
                }
                selected = Some(quote!(#variable));
            }
            "handle" => {
                if selected.is_some() {
                    return Err(syn::Error::new(
                        name.span(),
                        "select/project/handle forms are mutually exclusive",
                    ));
                }
                selected = Some(quote!(move |_| #variable.clone()));
            }
            "effect" => effect = Some(quote!(#variable)),
            "run" => helper = Some(quote!(#variable)),
            "errors" | "on_error" => {
                if errors.is_some() {
                    return Err(syn::Error::new(
                        name.span(),
                        "provide only one errors/on_error mapper",
                    ));
                }
                errors = Some(quote!(#variable));
            }
            _ => {
                return Err(syn::Error::new(
                    name.span(),
                    "unknown sql_with field; expected select/handle/project/on_error/errors/effect/run",
                ));
            }
        }
    }
    if usize::from(effect.is_some()) + usize::from(helper.is_some()) + usize::from(inline.is_some())
        != 1
    {
        return Err(syn::Error::new(
            Span::call_site(),
            "sql_with requires exactly one inline run, run: helper or effect: program",
        ));
    }
    let select = selected.ok_or_else(|| {
        syn::Error::new(
            Span::call_site(),
            "sql_with requires select:, project: or handle:",
        )
    })?;
    let result = if let Some(program) = effect {
        quote!(#path::sql_with(#select, #program))
    } else if let Some(helper) = helper {
        quote!(#path::sql_with(#select, #path::__private::effect::Effect::service(|client: &#path::SqlClient| client.clone()).flat_map(#helper)))
    } else {
        let Some((arg, statements)) = inline else {
            return Err(syn::Error::new(
                Span::call_site(),
                "missing inline SQL body",
            ));
        };
        // The body has the reference's explicit SqlClient environment, while
        // provide_some retains the caller's outer R and execution context.
        // Its captures move once through the existing core callback lowering.
        let selection: Stmt = parse_quote!(let #arg = #path::__private::effect::Effect::service(|client: &#path::SqlClient| client.clone())?;);
        let statements = std::iter::once(selection)
            .chain(statements)
            .collect::<Vec<_>>();
        let program = crate::extension_support::effect_body_once(&statements, path);
        quote!(#path::sql_with(#select, #program))
    };
    let result = match errors {
        Some(errors) => quote!((#result).map_error(#errors)),
        None => result,
    };
    Ok(quote!({ #(#body)* #result }))
}

/// Native SQL operation names accepted by the operation dispatcher.
const NATIVE_OPERATIONS: &[&str] = &[
    "connection_operation",
    "transaction_operation",
    "reserve_transaction_operation",
    "run_transaction_operation",
    "kernel_connection",
    "kernel_transaction",
    "session_native",
    "open",
    "migrator",
    "migrate_initialize",
    "migrate_up",
];

/// Read a native role in receiver/argument order. Its expression stays within
/// the caller's Rust temporary scope because the returned future borrows it.
fn native_field(input: ParseStream<'_>, name: &str) -> syn::Result<Expr> {
    let field: Ident = input.parse()?;
    if field != name {
        return Err(syn::Error::new(field.span(), format!("expected {name}:")));
    }
    input.parse::<Token![:]>()?;
    let expression = input.parse()?;
    if !input.is_empty() {
        input.parse::<Token![,]>()?;
    }
    Ok(expression)
}

/// Select native SQL ownership without lifting the returned Result future.
fn native_operation(input: ParseStream<'_>, path: &TokenStream) -> syn::Result<TokenStream> {
    let mode: Ident = input.parse()?;
    input.parse::<Token![;]>()?;
    let (owner, method, argument) = match mode.to_string().as_str() {
        "open" => {
            let memory = native_field(input, "memory")?;
            let recipes = native_field(input, "recipes")?;
            let pool = native_field(input, "pool")?;
            return Ok(quote!(#path::SqlClient::open(#memory,#recipes, #pool)));
        }
        "migrator" => {
            let kernel = native_field(input, "kernel")?;
            let catalog = native_field(input, "catalog")?;
            return Ok(quote!(#path::SqlMigrator::new(#kernel, #catalog)));
        }
        "migrate_initialize" => ("migrator", "initialize", None),
        "migrate_up" => ("migrator", "up", None),
        "connection_operation" => ("kernel", "connection_operation", Some("operation")),
        "transaction_operation" => ("kernel", "transaction_operation", Some("operation")),
        "reserve_transaction_operation" => ("kernel", "reserve_transaction_operation", None),
        "run_transaction_operation" => ("reservation", "run", Some("operation")),
        "kernel_connection" => ("kernel", "with_connection", Some("body")),
        "kernel_transaction" => ("kernel", "transaction", Some("body")),
        "session_native" => ("session", "with_native", Some("body")),
        _ => {
            return Err(syn::Error::new(
                mode.span(),
                "unsupported native SQL operation",
            ));
        }
    };
    let receiver = native_field(input, owner)?;
    let argument = argument.map(|name| native_field(input, name)).transpose()?;
    let method = Ident::new(method, Span::mixed_site());
    Ok(quote!((#receiver).#method(#argument)))
}

/// Select an existing typed SQL operation while retaining its receiver, ownership and effect context.
fn operation(input: TokenStream, path: &TokenStream) -> syn::Result<TokenStream> {
    let input: crate::callback_expand::Input = syn::parse2(input)?;
    let mode = input.mode(
        &[
            "execute",
            "query",
            "first",
            "first_prepared",
            "scalar",
            "session",
            "native",
            "transaction",
            "transaction_once",
            "savepoint",
            "savepoint_once",
            "fold",
            "fold_effect",
            "batch",
        ],
        "",
    )?;
    let mut fields = input.fields;
    let receiver = if matches!(mode.as_str(), "execute" | "query" | "first" | "scalar")
        && !fields.contains("client")
    {
        quote!(#path::Sql::)
    } else {
        let client = fields.transform("client", |expr, _| Ok(quote!(&(#expr))))?;
        quote!(#client.)
    };
    let method = match mode.as_str() {
        "first_prepared" => quote!(first_prepared_read),
        "session" => quote!(with_session),
        "fold" => quote!(fold_rows),
        "fold_effect" => quote!(fold_rows_effect),
        _ => {
            let method = Ident::new(&mode, Span::mixed_site());
            quote!(#method)
        }
    };
    let output = operation_output(&mode, &mut fields, &receiver, &method, path)?;
    fields.finish(output)
}

/// Emit a SQL operation call, prepending an optional `storage` argument when supplied.
fn call_with_optional_storage(
    fields: &mut crate::domain_expand::Fields,
    receiver: &TokenStream,
    method: &TokenStream,
    args: &TokenStream,
) -> syn::Result<TokenStream> {
    if fields.contains("storage") {
        let storage = fields.take("storage")?;
        Ok(quote!(#receiver #method(#storage, #args)))
    } else {
        Ok(quote!(#receiver #method(#args)))
    }
}

/// Emit the selected SQL operation with its typed callback and scope boundaries.
fn operation_output(
    mode: &str,
    fields: &mut crate::domain_expand::Fields,
    receiver: &TokenStream,
    method: &TokenStream,
    path: &TokenStream,
) -> syn::Result<TokenStream> {
    use crate::domain_expand::BodyCategory;
    match mode {
        "execute" | "scalar" => {
            let statement = fields.take("statement")?;
            call_with_optional_storage(fields, receiver, method, &quote!(#statement))
        }
        "batch" => {
            let statements = fields.take("statements")?;
            call_with_optional_storage(fields, receiver, method, &quote!(#statements))
        }
        "query" | "first" | "first_prepared" => {
            let statement = fields.take("statement")?;
            let decoder = fields.take("decoder")?;
            if mode == "query" && fields.contains("memory") {
                let memory = fields.take("memory")?;
                if fields.contains("storage") {
                    let storage = fields.take("storage")?;
                    Ok(quote!(#receiver #method(#statement, #decoder, #memory, #storage)))
                } else {
                    Ok(quote!(#receiver #method(#statement, #decoder, #memory)))
                }
            } else {
                call_with_optional_storage(fields, receiver, method, &quote!(#statement, #decoder))
            }
        }
        "fold" | "fold_effect" => {
            let statement = fields.take("statement")?;
            let decoder = fields.take("decoder")?;
            let initial = fields.role("initial", 0, BodyCategory::Native)?;
            let step = fields.role(
                "step",
                2,
                if mode == "fold_effect" {
                    BodyCategory::Effect
                } else {
                    BodyCategory::Native
                },
            )?;
            let storage = fields.take("storage")?;
            let execution = fields.take("execution")?;
            Ok(
                quote!(#receiver #method(#storage, #execution, #statement, #decoder, #initial, #step)),
            )
        }
        "native" => {
            let body = fields.transform("body", |expr, inline| {
                let callback = if inline {
                    crate::domain_expand::role(expr, 1, BodyCategory::Native)?
                } else {
                    quote!(#expr)
                };
                Ok(quote!({
                    fn __sql_native_callback<A, F>(callback: F) -> F
                    where
                        F: for<'a> Fn(&'a mut #path::__private::TursoConnection) -> #path::NativeFuture<'a, A>,
                    {
                        callback
                    }
                    __sql_native_callback(#callback)
                }))
            })?;
            call_with_optional_storage(fields, receiver, &quote!(native), &body)
        }
        _ => {
            let owner = if mode == "session" {
                quote!(#path::SqlSession)
            } else {
                quote!(#path::SqlTransaction)
            };
            let factory = if mode.ends_with("_once") {
                quote!(FnOnce)
            } else {
                quote!(Fn)
            };
            let body = fields.transform("body", |expr, inline| {
                let callback = if inline {
                    sql_scope_body(expr, path)?
                } else {
                    quote!(#expr)
                };
                Ok(quote!({
                    fn __sql_scope_callback<A, R, F>(callback: F) -> F
                    where
                        A: ::core::marker::Send + 'static,
                        R: ::core::marker::Send + ::core::marker::Sync + 'static,
                        F: #factory(#owner) -> #path::__private::effect::Effect<A, #path::SqlError, R>,
                    {
                        callback
                    }
                    __sql_scope_callback(#callback)
                }))
            })?;
            call_with_optional_storage(fields, receiver, method, &body)
        }
    }
}

/// Keep owned input and captures in each invocation's typed Effect body.
fn sql_scope_body(expr: Expr, path: &TokenStream) -> syn::Result<TokenStream> {
    let Expr::Closure(closure) = expr else {
        return Err(syn::Error::new_spanned(
            expr,
            "SQL body requires one closure parameter",
        ));
    };
    if closure.inputs.len() != 1
        || closure.asyncness.is_some()
        || !matches!(closure.output, syn::ReturnType::Default)
    {
        return Err(syn::Error::new_spanned(
            closure,
            "SQL body requires one parameter and a braced Effect body",
        ));
    }
    let Expr::Block(block) = *closure.body else {
        return Err(syn::Error::new_spanned(
            closure.body,
            "SQL Effect body must be braced",
        ));
    };
    let inputs = closure.inputs;
    let body = crate::extension_support::effect_body_once(&block.block.stmts, path);
    Ok(quote!(move |#inputs| #body))
}

/// Dispatch only the five approved SQL entry points through the existing shared proc-macro registry.
pub fn expand(name: &str, input: TokenStream) -> syn::Result<TokenStream> {
    let path = crate::extension_support::crate_path("effect-sql")?;
    match name {
        "sql" if matches!(input.clone().into_iter().next(), Some(proc_macro2::TokenTree::Ident(mode)) if mode == "prepared_rows") => {
            prepared_rows(input, &path)
        }
        "sql" if matches!(input.clone().into_iter().next(), Some(proc_macro2::TokenTree::Ident(mode)) if mode == "atomic_query") => {
            atomic_query(input)
        }
        "sql" if matches!(input.clone().into_iter().next(), Some(proc_macro2::TokenTree::Ident(mode)) if mode == "prepared_statement_pool") => {
            prepared_statement_pool(input, &path)
        }
        "sql" if matches!(input.clone().into_iter().next(), Some(proc_macro2::TokenTree::Ident(mode)) if mode == "client") => {
            client(input, &path)
        }
        "sql" if matches!(input.clone().into_iter().next(), Some(proc_macro2::TokenTree::Ident(mode)) if mode == "prepared_session_pool") => {
            prepared_session_pool(input, &path)
        }
        "sql" if matches!(input.clone().into_iter().next(), Some(proc_macro2::TokenTree::Ident(mode)) if mode == "prepared_native_rows") => {
            prepared_native_rows(input, &path)
        }
        "sql" if matches!(input.clone().into_iter().next(), Some(proc_macro2::TokenTree::Ident(mode)) if mode == "prepared_batch_pool") => {
            prepared_batch_pool(input, &path)
        }
        "sql" if matches!(input.clone().into_iter().next(), Some(proc_macro2::TokenTree::Ident(mode)) if mode == "prepared_batch") => {
            prepared_batch(input, &path)
        }
        "sql" if matches!(input.clone().into_iter().next(), Some(proc_macro2::TokenTree::Ident(mode)) if mode == "atomic_batch") => {
            atomic_batch(input)
        }
        "sql" if matches!(input.clone().into_iter().next(), Some(proc_macro2::TokenTree::Ident(mode)) if mode == "reserve_rows") => {
            reserve_rows(input)
        }
        "sql" if matches!(input.clone().into_iter().next(), Some(proc_macro2::TokenTree::Ident(mode)) if mode == "reserve_session") => {
            reserve_session(input)
        }
        "sql" if matches!(input.clone().into_iter().next(), Some(proc_macro2::TokenTree::Ident(mode)) if mode == "prepared_statement") => {
            prepared_statement(input, &path)
        }
        "sql"
            if matches!(input.clone().into_iter().next(), Some(proc_macro2::TokenTree::Ident(mode))
            if NATIVE_OPERATIONS.contains(&mode.to_string().as_str())) =>
        {
            (|stream: ParseStream<'_>| native_operation(stream, &path)).parse2(input)
        }
        "sql"
            if matches!(input.clone().into_iter().next(), Some(proc_macro2::TokenTree::Ident(mode))
            if matches!(mode.to_string().as_str(), "execute" | "query" | "first" | "first_prepared"
                | "scalar" | "session" | "native" | "transaction" | "transaction_once"
                | "savepoint" | "savepoint_once" | "fold" | "fold_effect" | "batch")) =>
        {
            operation(input, &path)
        }
        "sql" => statement(input, &path),
        "sql_insert" => mutation(input, &path, false),
        "sql_update" => mutation(input, &path, true),
        "row" => row_program(input, &path),
        "sql_with" => with_sql(input, &path),
        _ => Err(syn::Error::new(Span::call_site(), "unknown SQL macro")),
    }
}

/// Regression checks for row-helper identity, generic arguments and callback preservation.
#[cfg(test)]
mod row_step_tests {
    use super::*;
    /// Verify program construction requires capacity and retains the native factory callback.
    #[test]
    fn program_requires_explicit_capacity_and_preserves_factory_callback() -> syn::Result<()> {
        assert!(row_program(quote!(native_column::<i64, ()>(0)?), &quote!(sql_api)).is_err());
        assert!(row_program(quote!(capacity(memory, region); 7), &quote!(sql_api)).is_err());
        assert!(row_program(quote!(capacity(memory, region, 1) 7), &quote!(sql_api)).is_err());
        let output = row_program(
            quote!(capacity(memory, region, 1, execution); factory: move |context| unrelated::factory(context),),
            &quote!(sql_api),
        )?;
        assert!(output.to_string().contains("RowDecoder :: from_program"));
        assert!(
            output
                .to_string()
                .contains("unrelated :: factory (context)")
        );
        Ok(())
    }
    /// Verify row-step lowering preserves explicit generic arguments on native helpers.
    #[test]
    fn step_preserves_native_helper_type_arguments() -> syn::Result<()> {
        let output = row_program(quote!(step; native_column::<i64, ()>(0)), &quote!(sql_api))?;
        assert!(
            output
                .to_string()
                .contains("sql_api :: __private :: native_column :: < i64 , () >")
        );
        Ok(())
    }
    /// Verify qualified and unrelated constructors cannot enter native row-helper lowering.
    #[test]
    fn step_rejects_qualified_and_unrelated_constructors() {
        assert!(
            row_program(
                quote!(step; unrelated::validate(1, check)),
                &quote!(sql_api)
            )
            .is_err()
        );
        assert!(row_program(quote!(step; ::native_column(0)), &quote!(sql_api)).is_err());
        assert!(row_program(quote!(step; other(0)), &quote!(sql_api)).is_err());
    }
    /// Verify user callbacks retain their own operations through row-step lowering.
    #[test]
    fn step_does_not_relabel_user_callback_operations() -> syn::Result<()> {
        let output = row_program(
            quote!(step; validate(7, move |value| unrelated::validate(value))),
            &quote!(sql_api),
        )?;
        assert!(
            output
                .to_string()
                .contains("move | value | unrelated :: validate (value)")
        );
        assert!(!output.to_string().contains("__private :: unrelated"));
        Ok(())
    }
    /// Verify `sql!` pre-sizes capacity and uses `text_str` for literals while preserving `text` for dynamic expressions.
    #[test]
    fn statement_pre_sizes_capacity_and_uses_text_str_for_literals() -> syn::Result<()> {
        let output = statement(
            quote!(
                text("SELECT drink FROM ");
                identifier("orders");
                text(" WHERE id=");
                param(1_i64);
            ),
            &quote!(sql_api),
        )?
        .to_string();
        assert!(output.contains("sql_api :: StatementBuilder :: with_capacity (37usize , 1usize)"));
        assert!(output.contains("text_str (\"SELECT drink FROM \")"));
        assert!(output.contains("text_str (\" WHERE id=\")"));
        assert!(!output.contains("text (\""));

        let field_literal = statement(quote!(text: "SELECT 1",), &quote!(sql_api))?.to_string();
        assert!(
            field_literal
                .contains("sql_api :: StatementBuilder :: with_capacity (8usize , 0usize)")
        );
        assert!(field_literal.contains("text_str (\"SELECT 1\")"));

        let dynamic = statement(quote!(text: dynamic_sql,), &quote!(sql_api))?.to_string();
        assert!(dynamic.contains("sql_api :: StatementBuilder :: with_capacity (0usize , 0usize)"));
        assert!(dynamic.contains("text (dynamic_sql)"));
        assert!(!dynamic.contains("text_str"));
        Ok(())
    }
}
