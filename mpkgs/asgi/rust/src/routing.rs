//! Typed reversible HTTP routing over untouched `effect_server::Route` and `effect_server::Router`.
//!
//! Builds real `effect_server::Route` registrations from C-ABI descriptors (`CAsgiRouteSpec` /
//! `CAsgiRouteSegment`), mounts them onto `effect_server::Router` for authoritative Axum
//! matching (`404`, `405` + `Allow`, `HEAD`-to-`GET`, `NativeCaptures`), promotes
//! `MatchedRouteId` onto `Request` extensions before sibling hooks run, projects
//! `EXT_ASGI_ROUTE_MATCH` binary payloads into `AsgiScope`, and delegates reverse URL generation
//! directly to `effect_server::Route::path` (RFC 3986 percent-encoding).

use crate::abi::{
    ASGI_METHOD_ALL_STANDARD_MASK, ASGI_METHOD_CONNECT, ASGI_METHOD_DELETE, ASGI_METHOD_GET,
    ASGI_METHOD_HEAD, ASGI_METHOD_OPTIONS, ASGI_METHOD_PATCH, ASGI_METHOD_POST, ASGI_METHOD_PUT,
    ASGI_METHOD_TRACE, ASGI_ROUTE_SCALAR_ASCII_ALNUM, ASGI_ROUTE_SCALAR_I64,
    ASGI_ROUTE_SCALAR_NON_EMPTY, ASGI_ROUTE_SCALAR_STRING, ASGI_ROUTE_SCALAR_U64,
    ASGI_ROUTE_SCALAR_UUID, ASGI_ROUTE_SEG_CAPTURE, ASGI_ROUTE_SEG_CATCH_ALL,
    ASGI_ROUTE_SEG_DEFAULT_CAPTURE, ASGI_ROUTE_SEG_LITERAL, ASGI_ROUTE_SEG_OPTIONAL_CAPTURE,
    ASGI_ROUTE_SEG_SEGMENT, AsgiSlice, AsgiStatus, CAsgiParamPair, CAsgiRouteSegment,
    CAsgiRouteSpec,
};
use crate::extension_hooks::{
    AsgiBridgeEnv, AsgiBridgeError, EXT_ASGI_ROUTE_MATCH, MatchedRouteId, OwnedExtensionEntry,
};
use effect::effect_sync;
use effect_server::native::bytes::Bytes;
use effect_server::native::http::Method;
use effect_server::{
    Endpoint, HttpMethodSet, Registration, Request, Route, Router, Scalar, Server, ServerError,
    path_capture, route, router, server,
};
use regex_automata::meta::Regex;
use std::collections::BTreeMap;
use std::sync::Arc;

/// Ordered `(capture_name, decoded_value)` pairs produced by `effect_server::Route` decoding.
pub type RouteCaptureValues = Vec<(String, String)>;

/// Request extension holding decoded capture pairs in route declaration order.
#[derive(Clone, Debug, Default)]
pub struct MatchedRouteCaptures(pub RouteCaptureValues);

/// One compiled typed reversible route entry inside [`AsgiRouteTable`].
#[derive(Clone)]
struct CompiledRouteEntry {
    /// Consumer-assigned route identifier surfaced via `MatchedRouteId` and `EXT_ASGI_ROUTE_MATCH`.
    route_id: u32,
    /// Non-empty unique HTTP method set passed to `Router::methods`.
    methods: HttpMethodSet,
    /// Real reversible `effect_server::Route` carrying codecs, constraints, and `Registration`.
    route: Route<RouteCaptureValues>,
}

/// Mutable builder / immutable runtime table of typed reversible `effect_server::Route`s.
#[derive(Clone, Default)]
pub struct AsgiRouteTable {
    /// Registered routes in declaration order.
    entries: Vec<CompiledRouteEntry>,
    /// Lookup index from `route_id` to `entries` slot.
    by_id: BTreeMap<u32, usize>,
    /// When `true`, unmatched paths route to the ASGI fallback while keeping native `405` + `Allow`.
    /// When `false`, unmatched paths return authoritative native Axum `404 Not Found`.
    enable_asgi_fallback: bool,
}

/// Validate canonical 36-byte RFC 4122 UUID text (`8-4-4-4-12` ASCII hex digits).
#[must_use]
fn is_valid_uuid(text: &str) -> bool {
    let bytes = text.as_bytes();
    if bytes.len() != 36 {
        return false;
    }
    for (idx, &b) in bytes.iter().enumerate() {
        if matches!(idx, 8 | 13 | 18 | 23) {
            if b != b'-' {
                return false;
            }
        } else if !b.is_ascii_hexdigit() {
            return false;
        }
    }
    true
}

/// Build a reversible `Scalar<String>` validated by a symmetric predicate.
fn validated_string_scalar(err_name: &Arc<str>, pred: fn(&str) -> bool) -> Scalar<String> {
    let dec_err = Arc::clone(err_name);
    let enc_err = Arc::clone(err_name);
    Scalar::new(
        move |raw| {
            if pred(raw) {
                Ok(raw.to_owned())
            } else {
                Err(ServerError::Invalid(dec_err.to_string()))
            }
        },
        move |val: &String| {
            if pred(val) {
                Ok(val.clone())
            } else {
                Err(ServerError::Invalid(enc_err.to_string()))
            }
        },
    )
}

/// Build a reversible `Scalar<String>` validated by parsing as `T` and canonicalizing via `ToString`.
fn parsed_string_scalar<T: core::str::FromStr + ToString>(err_name: &Arc<str>) -> Scalar<String> {
    let dec_err = Arc::clone(err_name);
    let enc_err = Arc::clone(err_name);
    Scalar::new(
        move |raw| {
            let parsed = raw
                .parse::<T>()
                .map_err(|_| ServerError::Invalid(dec_err.to_string()))?;
            Ok(parsed.to_string())
        },
        move |val: &String| {
            let parsed = val
                .parse::<T>()
                .map_err(|_| ServerError::Invalid(enc_err.to_string()))?;
            Ok(parsed.to_string())
        },
    )
}

const fn is_non_empty(s: &str) -> bool {
    !s.is_empty()
}

fn is_ascii_alnum_slug(s: &str) -> bool {
    !s.is_empty()
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

/// Build a reversible `effect_server::Scalar<String>` for a C-ABI scalar kind and optional regex.
fn build_capture_scalar(
    name: &str,
    scalar_kind: u8,
    compiled_regex: Option<Arc<Regex>>,
) -> Result<Scalar<String>, AsgiStatus> {
    let err_name: Arc<str> = Arc::from(name);
    let base: Scalar<String> = match scalar_kind {
        ASGI_ROUTE_SCALAR_STRING => {
            Scalar::new(|raw| Ok(raw.to_owned()), |val: &String| Ok(val.clone()))
        }
        ASGI_ROUTE_SCALAR_U64 => parsed_string_scalar::<u64>(&err_name),
        ASGI_ROUTE_SCALAR_I64 => parsed_string_scalar::<i64>(&err_name),
        ASGI_ROUTE_SCALAR_UUID => validated_string_scalar(&err_name, is_valid_uuid),
        ASGI_ROUTE_SCALAR_NON_EMPTY => validated_string_scalar(&err_name, is_non_empty),
        ASGI_ROUTE_SCALAR_ASCII_ALNUM => validated_string_scalar(&err_name, is_ascii_alnum_slug),
        _ => return Err(AsgiStatus::Config),
    };

    if let Some(regex) = compiled_regex {
        Ok(base.refine(err_name, move |val| regex.is_match(val)))
    } else {
        Ok(base)
    }
}

/// Compile an optional anchored full-segment regex constraint from UTF-8 bytes.
fn compile_optional_regex(slice: AsgiSlice) -> Result<Option<Arc<Regex>>, AsgiStatus> {
    // SAFETY: caller validated C-ABI slice pointer for this synchronous call.
    let bytes = unsafe { slice.as_bytes() }.ok_or(AsgiStatus::Invalid)?;
    if bytes.is_empty() {
        return Ok(None);
    }
    let pattern = core::str::from_utf8(bytes).map_err(|_| AsgiStatus::Config)?;
    let anchored = format!("\\A(?:{pattern})\\z");
    let compiled = Regex::new(&anchored).map_err(|_| AsgiStatus::Config)?;
    Ok(Some(Arc::new(compiled)))
}

/// Find a parameter value by capture name in reverse-URL parameter pairs.
fn find_param<'a>(params: &'a [(String, String)], name: &str) -> Option<&'a str> {
    params
        .iter()
        .find(|(k, _)| k == name)
        .map(|(_, v)| v.as_str())
}

/// Build an [`HttpMethodSet`] from the C-ABI standard method bitmask and optional custom methods.
///
/// # Safety
/// `custom_methods` must point to `custom_method_count` valid `AsgiSlice` entries when > 0.
unsafe fn build_method_set(
    method_mask: u32,
    custom_methods: *const AsgiSlice,
    custom_method_count: usize,
) -> Result<HttpMethodSet, AsgiStatus> {
    if (method_mask & !ASGI_METHOD_ALL_STANDARD_MASK) != 0 {
        return Err(AsgiStatus::Config);
    }
    if custom_method_count > 0 && custom_methods.is_null() {
        return Err(AsgiStatus::Invalid);
    }
    let mut methods = Vec::new();
    let standard: [(u32, Method); 9] = [
        (ASGI_METHOD_GET, Method::GET),
        (ASGI_METHOD_HEAD, Method::HEAD),
        (ASGI_METHOD_POST, Method::POST),
        (ASGI_METHOD_PUT, Method::PUT),
        (ASGI_METHOD_DELETE, Method::DELETE),
        (ASGI_METHOD_PATCH, Method::PATCH),
        (ASGI_METHOD_OPTIONS, Method::OPTIONS),
        (ASGI_METHOD_TRACE, Method::TRACE),
        (ASGI_METHOD_CONNECT, Method::CONNECT),
    ];
    for (bit, method) in standard {
        if (method_mask & bit) != 0 {
            methods.push(method);
        }
    }
    if custom_method_count > 0 {
        // SAFETY: validated non-null for `custom_method_count > 0`.
        let custom_slices =
            unsafe { core::slice::from_raw_parts(custom_methods, custom_method_count) };
        for slice in custom_slices {
            // SAFETY: C-ABI slice valid for synchronous call duration.
            let bytes = unsafe { slice.as_bytes() }.ok_or(AsgiStatus::Invalid)?;
            if bytes.is_empty() {
                return Err(AsgiStatus::Config);
            }
            let method = Method::from_bytes(bytes).map_err(|_| AsgiStatus::Config)?;
            methods.push(method);
        }
    }
    HttpMethodSet::new(methods).map_err(|_| AsgiStatus::Config)
}

/// Map `effect_server::ServerError` from route construction or reverse encoding into `AsgiStatus`.
const fn map_route_server_error(err: &ServerError) -> AsgiStatus {
    match err {
        ServerError::Configuration(_) | ServerError::StaticConfiguration(_) => AsgiStatus::Config,
        ServerError::Missing(_)
        | ServerError::Duplicate(_)
        | ServerError::Invalid(_)
        | ServerError::Schema(_) => AsgiStatus::Invalid,
        ServerError::Limit(_) | ServerError::OutputLimit(_) => AsgiStatus::OutputLimit,
        ServerError::Memory(mem) => AsgiStatus::from_memory(*mem),
        ServerError::Disconnected => AsgiStatus::Disconnected,
        ServerError::BodyClaimed | ServerError::FormPolicyConflict => AsgiStatus::Protocol,
        ServerError::Provider(_)
        | ServerError::Transport(_)
        | ServerError::Io(_)
        | ServerError::WebSocketUpgrade(_)
        | ServerError::Multipart(_)
        | ServerError::MultipartRejection(_)
        | ServerError::SharedInput(_) => AsgiStatus::Defect,
    }
}

/// Project a `(RouteCaptureValues, String)` segment route onto `RouteCaptureValues`.
fn project_required_capture(
    captured: Route<(RouteCaptureValues, String)>,
    name: &str,
) -> Route<RouteCaptureValues> {
    let cap_name_dec = name.to_owned();
    let cap_name_enc = name.to_owned();
    let captured_for_enc = captured.clone();
    captured.project(
        move |(mut prev, val)| {
            prev.push((cap_name_dec.clone(), val));
            Ok(prev)
        },
        move |params: &RouteCaptureValues| {
            let val = find_param(params, &cap_name_enc)
                .ok_or_else(|| ServerError::Missing(cap_name_enc.clone()))?;
            captured_for_enc.path(&(params.clone(), val.to_owned()))
        },
    )
}

/// Append one C-ABI segment onto an accumulated reversible `Route<RouteCaptureValues>`.
unsafe fn append_route_segment(
    route: Route<RouteCaptureValues>,
    seg: &CAsgiRouteSegment,
) -> Result<Route<RouteCaptureValues>, AsgiStatus> {
    // SAFETY: C-ABI slice valid for synchronous call duration.
    let text_bytes = unsafe { seg.text.as_bytes() }.ok_or(AsgiStatus::Invalid)?;
    let text = core::str::from_utf8(text_bytes).map_err(|_| AsgiStatus::Config)?;

    match seg.kind {
        ASGI_ROUTE_SEG_SEGMENT => {
            if text.is_empty() {
                return Err(AsgiStatus::Config);
            }
            let seg_path = if text.starts_with('/') {
                text.to_owned()
            } else {
                format!("/{text}")
            };
            route! {
                prefix(route),
                literal(seg_path.as_str()),
            }
            .map_err(|err| map_route_server_error(&err))
        }
        ASGI_ROUTE_SEG_CAPTURE => {
            let regex = compile_optional_regex(seg.pattern)?;
            let scalar = build_capture_scalar(text, seg.scalar_kind, None)?;
            let captured = if let Some(re) = regex {
                route! {
                    prefix(route),
                    capture_constrained(text, scalar, move |raw| re.is_match(raw)),
                }
            } else {
                route! {
                    prefix(route),
                    capture(text, scalar),
                }
            }
            .map_err(|err| map_route_server_error(&err))?;
            Ok(project_required_capture(captured, text))
        }
        ASGI_ROUTE_SEG_OPTIONAL_CAPTURE => {
            let regex = compile_optional_regex(seg.pattern)?;
            let scalar = build_capture_scalar(text, seg.scalar_kind, regex)?;
            let opt_route = route! {
                prefix(route),
                optional_capture(text, scalar),
            }
            .map_err(|err| map_route_server_error(&err))?;
            let cap_name_dec = text.to_owned();
            let cap_name_enc = text.to_owned();
            let opt_for_enc = opt_route.clone();
            Ok(opt_route.project(
                move |(mut prev, maybe_val)| {
                    if let Some(val) = maybe_val {
                        prev.push((cap_name_dec.clone(), val));
                    }
                    Ok(prev)
                },
                move |params: &RouteCaptureValues| {
                    let opt_val = find_param(params, &cap_name_enc).map(str::to_owned);
                    opt_for_enc.path(&(params.clone(), opt_val))
                },
            ))
        }
        ASGI_ROUTE_SEG_DEFAULT_CAPTURE => {
            // SAFETY: C-ABI slice valid for synchronous call duration.
            let def_bytes = unsafe { seg.default_val.as_bytes() }.ok_or(AsgiStatus::Invalid)?;
            let def_str = core::str::from_utf8(def_bytes)
                .map_err(|_| AsgiStatus::Config)?
                .to_owned();
            let regex = compile_optional_regex(seg.pattern)?;
            let scalar = build_capture_scalar(text, seg.scalar_kind, regex)?;
            // Validate the configured default eagerly so malformed defaults fail at registration.
            scalar.encode(&def_str).map_err(|_| AsgiStatus::Config)?;
            let default_for_dec = def_str.clone();
            let default_for_enc = def_str;
            let def_route = route! {
                prefix(route),
                default_capture(text, scalar, move || default_for_dec.clone()),
            }
            .map_err(|err| map_route_server_error(&err))?;
            let cap_name_dec = text.to_owned();
            let cap_name_enc = text.to_owned();
            let def_for_enc = def_route.clone();
            Ok(def_route.project(
                move |(mut prev, val)| {
                    prev.push((cap_name_dec.clone(), val));
                    Ok(prev)
                },
                move |params: &RouteCaptureValues| {
                    let val = find_param(params, &cap_name_enc)
                        .map_or_else(|| default_for_enc.clone(), str::to_owned);
                    def_for_enc.path(&(params.clone(), val))
                },
            ))
        }
        ASGI_ROUTE_SEG_CATCH_ALL => {
            let catch_route = route! {
                prefix(route),
                catch_all(text),
            }
            .map_err(|err| map_route_server_error(&err))?;
            Ok(project_required_capture(catch_route, text))
        }
        _ => Err(AsgiStatus::Config),
    }
}

/// Build a typed reversible `effect_server::Route<RouteCaptureValues>` from C-ABI segments.
///
/// # Safety
/// `segments` must point to `segment_count` valid [`CAsgiRouteSegment`] entries (`segment_count >= 1`).
unsafe fn compile_route_segments(
    segments: &[CAsgiRouteSegment],
) -> Result<Route<RouteCaptureValues>, AsgiStatus> {
    let first = segments.first().ok_or(AsgiStatus::Config)?;
    if first.kind != ASGI_ROUTE_SEG_LITERAL {
        return Err(AsgiStatus::Config);
    }
    // SAFETY: C-ABI slice valid for synchronous call duration.
    let first_bytes = unsafe { first.text.as_bytes() }.ok_or(AsgiStatus::Invalid)?;
    let first_lit = core::str::from_utf8(first_bytes).map_err(|_| AsgiStatus::Config)?;
    let base = route! { literal(first_lit) }.map_err(|err| map_route_server_error(&err))?;
    let base_for_enc = base.clone();
    let mut route: Route<RouteCaptureValues> =
        base.project(|()| Ok(Vec::new()), move |_params| base_for_enc.path(&()));

    for seg in segments.iter().skip(1) {
        route = unsafe { append_route_segment(route, seg) }?;
    }

    Ok(route)
}

impl AsgiRouteTable {
    /// Create a new empty typed route table.
    #[must_use]
    pub const fn new(enable_asgi_fallback: bool) -> Self {
        Self {
            entries: Vec::new(),
            by_id: BTreeMap::new(),
            enable_asgi_fallback,
        }
    }

    /// Return the number of registered routes.
    #[must_use]
    pub const fn len(&self) -> usize {
        self.entries.len()
    }

    /// Return whether no routes have been registered.
    #[must_use]
    pub const fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// Report whether unmatched paths fall back to the ASGI endpoint instead of native `404`.
    #[must_use]
    pub const fn enable_asgi_fallback(&self) -> bool {
        self.enable_asgi_fallback
    }

    /// Validate and append one C-ABI route specification backed by a real `effect_server::Route`.
    ///
    /// # Errors
    /// Returns `AsgiStatus::Config` for duplicate `route_id`, invalid segments, invalid method set,
    /// conflicting authorization metadata, or malformed regex constraints.
    ///
    /// # Safety
    /// All slice and array pointers inside `spec` must be valid for the duration of this call.
    pub unsafe fn add_spec(&mut self, spec: &CAsgiRouteSpec) -> Result<(), AsgiStatus> {
        if self.by_id.contains_key(&spec.route_id) {
            return Err(AsgiStatus::Config);
        }
        if spec.segment_count == 0 || spec.segments.is_null() {
            return Err(AsgiStatus::Config);
        }
        // SAFETY: validated non-null and `segment_count > 0`.
        let segments = unsafe { core::slice::from_raw_parts(spec.segments, spec.segment_count) };
        let methods = unsafe {
            build_method_set(
                spec.method_mask,
                spec.custom_methods,
                spec.custom_method_count,
            )?
        };
        let mut route = unsafe { compile_route_segments(segments)? };

        // SAFETY: C-ABI slices valid for synchronous call duration.
        let name_bytes = unsafe { spec.name.as_bytes() }.ok_or(AsgiStatus::Invalid)?;
        let auth_bytes = unsafe { spec.authorization.as_bytes() }.ok_or(AsgiStatus::Invalid)?;
        let name_str = if name_bytes.is_empty() {
            None
        } else {
            Some(
                core::str::from_utf8(name_bytes)
                    .map_err(|_| AsgiStatus::Config)?
                    .to_owned(),
            )
        };
        let auth_str = if auth_bytes.is_empty() {
            None
        } else {
            Some(
                core::str::from_utf8(auth_bytes)
                    .map_err(|_| AsgiStatus::Config)?
                    .to_owned(),
            )
        };
        let allow_anonymous = spec.allow_anonymous != 0;
        if allow_anonymous && auth_str.is_some() {
            return Err(AsgiStatus::Config);
        }

        let route_id = spec.route_id;
        if let Some(name) = name_str {
            route = route! {
                prefix(route),
                name(name),
            }
            .map_err(|err| map_route_server_error(&err))?;
        }
        route = route! {
            prefix(route),
            configure(move |meta: &mut Registration| {
                meta.allow_anonymous = allow_anonymous;
                if let Some(auth) = auth_str {
                    meta.authorization = Some(Arc::from(auth));
                }
                meta.extensions.insert(MatchedRouteId(route_id));
            }),
        }
        .map_err(|err| map_route_server_error(&err))?;

        let idx = self.entries.len();
        self.entries.push(CompiledRouteEntry {
            route_id,
            methods,
            route,
        });
        self.by_id.insert(route_id, idx);
        Ok(())
    }

    /// Generate a reverse URL path for `route_id` delegating directly to `effect_server::Route::path`.
    ///
    /// # Errors
    /// Returns `AsgiStatus::Invalid` for unknown `route_id`, missing required parameters, or values
    /// failing scalar/regex validation.
    pub fn build_path(
        &self,
        route_id: u32,
        params: &[(String, String)],
    ) -> Result<String, AsgiStatus> {
        let &idx = self.by_id.get(&route_id).ok_or(AsgiStatus::Invalid)?;
        let entry = self.entries.get(idx).ok_or(AsgiStatus::Defect)?;
        let owned: RouteCaptureValues = params.to_vec();
        entry
            .route
            .path(&owned)
            .map_err(|err| map_route_server_error(&err))
    }

    /// Mount all compiled routes onto a real `effect_server::Router` using the `router!` DSL,
    /// preserving authoritative Axum `404`, `405` + `Allow`, `HEAD`-to-`GET`, and `NativeCaptures`.
    ///
    /// # Errors
    /// Returns `AsgiStatus::Config` if `router!` rejects a route registration.
    pub fn build_router<F>(
        &self,
        make_endpoint: F,
        fallback: Option<Endpoint<AsgiBridgeError, AsgiBridgeEnv>>,
    ) -> Result<Router<AsgiBridgeError, AsgiBridgeEnv>, AsgiStatus>
    where
        F: Fn(u32, RouteCaptureValues) -> Endpoint<AsgiBridgeError, AsgiBridgeEnv>
            + Send
            + Sync
            + 'static,
    {
        let make_endpoint = Arc::new(make_endpoint);
        let entries = self.entries.clone();
        let r = router! {
            each(entries, move |entry: CompiledRouteEntry| {
                let route_id = entry.route_id;
                let factory = Arc::clone(&make_endpoint);
                router! {
                    methods(entry.methods, entry.route, move |captures| {
                        factory(route_id, captures)
                    }),
                }
            }),
        }
        .map_err(|err| map_route_server_error(&err))?;
        if self.enable_asgi_fallback
            && let Some(fb) = fallback
        {
            return router! {
                source(r),
                fallback(fb),
            }
            .map_err(|err| map_route_server_error(&err));
        }
        Ok(r)
    }
}

/// Promote `MatchedRouteId` from matched `Registration` extensions onto `Request` extensions.
///
/// Runs as a `before_environment` hook so sibling hooks (`IdentityAsgiHook`, `WebAsgiHook`) observe
/// `MatchedRouteId` before endpoint execution.
#[must_use]
pub fn attach_matched_route_id_promoter(
    srv: Server<AsgiBridgeError, AsgiBridgeEnv>,
) -> Server<AsgiBridgeError, AsgiBridgeEnv> {
    server! {
        source: srv,
        before_environment: move |req: Request| {
            effect_sync! {
                once;
                body: move || {
                    let matched = req.with_extensions(|ext| {
                        ext.get::<Registration>()
                            .and_then(|reg| reg.extensions.get::<MatchedRouteId>().copied())
                    });
                    if let Some(id) = matched {
                        req.insert_extension(id);
                    }
                },
            }
        },
    }
}

/// Encode `EXT_ASGI_ROUTE_MATCH` binary payload:
/// `[u32_le route_id][u32_le capture_count]([u32_le name_len][name][u32_le val_len][val])*`.
///
/// # Errors
/// Returns `AsgiStatus::OutputLimit` if counts or byte lengths exceed `u32::MAX`.
pub fn encode_route_match_payload(
    route_id: u32,
    captures: &[(String, String)],
) -> Result<Bytes, AsgiStatus> {
    let cap_count = u32::try_from(captures.len()).map_err(|_| AsgiStatus::OutputLimit)?;
    let mut total = 8usize;
    for (name, val) in captures {
        let _ = u32::try_from(name.len()).map_err(|_| AsgiStatus::OutputLimit)?;
        let _ = u32::try_from(val.len()).map_err(|_| AsgiStatus::OutputLimit)?;
        total = total
            .checked_add(8)
            .and_then(|v| v.checked_add(name.len()))
            .and_then(|v| v.checked_add(val.len()))
            .ok_or(AsgiStatus::OutputLimit)?;
    }
    let mut buf = Vec::with_capacity(total);
    buf.extend_from_slice(&route_id.to_le_bytes());
    buf.extend_from_slice(&cap_count.to_le_bytes());
    for (name, val) in captures {
        let nlen = u32::try_from(name.len()).map_err(|_| AsgiStatus::OutputLimit)?;
        let vlen = u32::try_from(val.len()).map_err(|_| AsgiStatus::OutputLimit)?;
        buf.extend_from_slice(&nlen.to_le_bytes());
        buf.extend_from_slice(name.as_bytes());
        buf.extend_from_slice(&vlen.to_le_bytes());
        buf.extend_from_slice(val.as_bytes());
    }
    Ok(Bytes::from(buf))
}

/// Project `EXT_ASGI_ROUTE_MATCH` onto `out` when `request` carries a matched route ID.
pub fn project_route_match_extension(request: &Request, out: &mut Vec<OwnedExtensionEntry>) {
    let route_id = request.with_extensions(|ext| {
        ext.get::<MatchedRouteId>().copied().or_else(|| {
            ext.get::<Registration>()
                .and_then(|reg| reg.extensions.get::<MatchedRouteId>().copied())
        })
    });
    let Some(MatchedRouteId(route_id)) = route_id else {
        return;
    };
    let captures = request
        .with_extensions(|ext| ext.get::<MatchedRouteCaptures>().map(|c| c.0.clone()))
        .unwrap_or_default();
    if let Ok(data) = encode_route_match_payload(route_id, &captures) {
        out.push(OwnedExtensionEntry {
            extension_id: EXT_ASGI_ROUTE_MATCH,
            data,
            opaque_handle: core::ptr::null_mut(),
        });
    }
}

/// Copy a path capture value from `request` via `effect_server::path_capture` into caller buffer.
///
/// # Safety
/// `out_ptr` (when `out_cap > 0`) and `out_len` must be valid writable pointers.
pub unsafe fn copy_path_capture_to_buffer(
    request: &Request,
    name: &str,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> AsgiStatus {
    match path_capture(request, name) {
        Ok(value) => unsafe { write_bytes_to_out_buf(value.as_bytes(), out_ptr, out_cap, out_len) },
        Err(ServerError::Missing(_)) => {
            if !out_len.is_null() {
                // SAFETY: caller supplied writable `out_len`.
                unsafe { out_len.write(0) };
            }
            AsgiStatus::Invalid
        }
        Err(err) => map_route_server_error(&err),
    }
}

/// Decode C-ABI `CAsgiParamPair` slice into owned `(String, String)` pairs.
///
/// # Errors
/// Returns `AsgiStatus::Invalid` if `params_ptr` is null with non-zero length or contains non-UTF-8 slices.
///
/// # Safety
/// `params_ptr` must be valid for `params_len` readable entries when `params_len > 0`.
pub unsafe fn decode_param_pairs(
    params_ptr: *const CAsgiParamPair,
    params_len: usize,
) -> Result<Vec<(String, String)>, AsgiStatus> {
    if params_len == 0 {
        return Ok(Vec::new());
    }
    if params_ptr.is_null() {
        return Err(AsgiStatus::Invalid);
    }
    // SAFETY: validated non-null for `params_len > 0`.
    let raw = unsafe { core::slice::from_raw_parts(params_ptr, params_len) };
    let mut pairs = Vec::with_capacity(params_len);
    for pair in raw {
        // SAFETY: C-ABI slices valid for synchronous call duration.
        let name_b = unsafe { pair.name.as_bytes() }.ok_or(AsgiStatus::Invalid)?;
        let val_b = unsafe { pair.value.as_bytes() }.ok_or(AsgiStatus::Invalid)?;
        let name = core::str::from_utf8(name_b)
            .map_err(|_| AsgiStatus::Invalid)?
            .to_owned();
        let val = core::str::from_utf8(val_b)
            .map_err(|_| AsgiStatus::Invalid)?
            .to_owned();
        pairs.push((name, val));
    }
    Ok(pairs)
}

/// Shared exact 2-phase output-buffer writer used across Phase 0A C-ABI endpoints.
///
/// Always writes exact required byte length to `*out_len`; returns `MemoryTooLarge` without
/// silent truncation if `out_cap < bytes.len()` (or `out_ptr.is_null() && !bytes.is_empty()`).
///
/// # Safety
/// `out_ptr` must be writable for `out_cap` bytes when `out_cap > 0`; `out_len` must be valid
/// when non-null.
pub const unsafe fn write_bytes_to_out_buf(
    bytes: &[u8],
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> AsgiStatus {
    if !out_len.is_null() {
        // SAFETY: caller supplied writable `out_len`.
        unsafe { out_len.write(bytes.len()) };
    }
    if bytes.is_empty() {
        return AsgiStatus::Ok;
    }
    if out_ptr.is_null() || out_cap < bytes.len() {
        return AsgiStatus::MemoryTooLarge;
    }
    // SAFETY: validated non-null and `out_cap >= bytes.len()`.
    unsafe { core::ptr::copy_nonoverlapping(bytes.as_ptr(), out_ptr, bytes.len()) };
    AsgiStatus::Ok
}
