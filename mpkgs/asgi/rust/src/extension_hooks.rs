//! Extension seams for sibling derived Mojo Effect packages (`mpkgs/effect_server_web`,
//! `mpkgs/effect_server_identity`, `mpkgs/effect_otel`, `mpkgs/effect_sql`) without bloating
//! `mpkgs/asgi` or mutating `crates/*`.

use crate::abi::{AsgiExtensionEntry, AsgiSlice};
use bytes::Bytes;
use effect::memory::PreparedMemory;
use effect_server::{EffectEnvironment, Request, Server, ServerError};
use effect_tokio::{RuntimeOwner, TokioProviders};
use std::ffi::c_void;
use std::sync::Arc;

/// Unified Rust-side bridge error mapped through `ServerPolicy::native_error`.
#[derive(Debug)]
pub enum AsgiBridgeError {
    Server(ServerError),
    Configuration(&'static str),
    Bridge(&'static str),
}

impl core::fmt::Display for AsgiBridgeError {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        match self {
            Self::Server(err) => write!(f, "{err}"),
            Self::Configuration(msg) => write!(f, "asgi configuration error: {msg}"),
            Self::Bridge(msg) => write!(f, "asgi bridge error: {msg}"),
        }
    }
}

impl std::error::Error for AsgiBridgeError {}

impl From<ServerError> for AsgiBridgeError {
    fn from(value: ServerError) -> Self {
        Self::Server(value)
    }
}

/// Rust-side Effect environment composed from the consumer's `AsgiRustRuntime`.
#[derive(EffectEnvironment)]
#[effect_environment(
    request = request,
    tokio = self.runtime.handle(),
    server_error(error = AsgiBridgeError, map = AsgiBridgeError::Server),
    cancellation = self.request.cancellation(),
    clock(provider = effect_tokio::TokioClock, get = &self.providers.clock),
    task_spawner(provider = effect_tokio::TokioTasks, get = &self.providers.tasks),
    blocking_executor(provider = effect_tokio::TokioBlocking, get = &self.providers.blocking),
)]
pub struct AsgiBridgeEnv {
    pub runtime: Arc<RuntimeOwner>,
    pub providers: Arc<TokioProviders>,
    pub request: Request,
    pub memory: Arc<PreparedMemory<'static>>,
}

impl AsgiBridgeEnv {
    /// Derive a per-request environment referencing the exact incoming `Request` with zero
    /// `PreparedMemory` mutex/slot clones on the hot path.
    #[must_use]
    pub fn for_request(&self, request: Request) -> Arc<Self> {
        Arc::new(Self {
            runtime: Arc::clone(&self.runtime),
            providers: Arc::clone(&self.providers),
            request,
            memory: Arc::clone(&self.memory),
        })
    }
}

/// Stable owned extension record projected into Mojo's `AsgiScope.extensions`.
#[derive(Clone, Debug)]
pub struct OwnedExtensionEntry {
    pub extension_id: u64,
    pub data: Bytes,
    pub opaque_handle: *mut c_void,
}

// SAFETY: Extension hooks only attach read-only/synchronized opaque handles scoped to the request.
unsafe impl Send for OwnedExtensionEntry {}
unsafe impl Sync for OwnedExtensionEntry {}

impl OwnedExtensionEntry {
    #[must_use]
    pub fn as_abi(&self) -> AsgiExtensionEntry {
        AsgiExtensionEntry {
            extension_id: self.extension_id,
            data: AsgiSlice::from_bytes(&self.data),
            opaque_handle: self.opaque_handle,
        }
    }
}

/// Request extension bag populated by installed `AsgiExtensionHook`s.
#[derive(Clone, Default)]
pub struct AsgiScopeExtensions {
    pub entries: Vec<OwnedExtensionEntry>,
}

/// Extension seam allowing separate derived crates (CORS/CSRF/identity/OTel/SQL) to wrap
/// the underlying `effect_server::Server` and project typed data into Mojo `AsgiScope`.
pub trait AsgiExtensionHook: Send + Sync + 'static {
    /// Decorate the `effect_server::Server` before serving (`before_routing`, `after_response`,
    /// `before_environment`, `around_selection`, `around_request`, `configure_app`).
    ///
    /// # Errors
    /// Returns `AsgiBridgeError` if the extension rejects the server configuration.
    fn apply_to_server(
        &self,
        server: Server<AsgiBridgeError, AsgiBridgeEnv>,
    ) -> Result<Server<AsgiBridgeError, AsgiBridgeEnv>, AsgiBridgeError>;

    /// Project extension metadata for the incoming request into Mojo `AsgiScope` (capped by `max_scope_extensions`).
    fn project_scope_extensions(&self, request: &Request, out: &mut Vec<OwnedExtensionEntry>);
}

/// Ordered collection of installed `AsgiExtensionHook`s passed across the C-ABI or Rust API.
#[derive(Clone, Default)]
pub struct AsgiExtensionList {
    hooks: Vec<Arc<dyn AsgiExtensionHook>>,
}

impl AsgiExtensionList {
    #[must_use]
    pub const fn new() -> Self {
        Self { hooks: Vec::new() }
    }

    pub fn push(&mut self, hook: Arc<dyn AsgiExtensionHook>) {
        self.hooks.push(hook);
    }

    #[must_use]
    pub fn hooks(&self) -> &[Arc<dyn AsgiExtensionHook>] {
        &self.hooks
    }

    #[must_use]
    pub const fn is_empty(&self) -> bool {
        self.hooks.is_empty()
    }

    /// Apply every hook in registration order to the `effect_server::Server`.
    ///
    /// # Errors
    /// Returns the first hook configuration error.
    pub fn apply_all(
        &self,
        mut server: Server<AsgiBridgeError, AsgiBridgeEnv>,
    ) -> Result<Server<AsgiBridgeError, AsgiBridgeEnv>, AsgiBridgeError> {
        for hook in &self.hooks {
            server = hook.apply_to_server(server)?;
        }
        Ok(server)
    }

    /// Collect projected scope extensions capped at `max_entries`.
    #[must_use]
    pub fn collect_scope_extensions(
        &self,
        request: &Request,
        max_entries: usize,
    ) -> Vec<OwnedExtensionEntry> {
        if max_entries == 0 || self.hooks.is_empty() {
            return Vec::new();
        }
        let mut out = Vec::with_capacity(self.hooks.len().min(max_entries));
        for hook in &self.hooks {
            if out.len() >= max_entries {
                break;
            }
            hook.project_scope_extensions(request, &mut out);
        }
        out.truncate(max_entries);
        out
    }
}

/// Built-in lightweight header/scope-tag extension hook used for validating the extension seam
/// across the C-ABI (`asgi_extensions_add_demo_tag`).
pub struct DemoHeaderTagHook {
    extension_id: u64,
    header_name: http::HeaderName,
    header_value: Option<http::HeaderValue>,
    static_tag: Bytes,
}

impl DemoHeaderTagHook {
    /// Create a header/tag hook; returns `None` if `header_name` is invalid.
    #[must_use]
    pub fn new(extension_id: u64, header_name: &[u8], static_tag: &[u8]) -> Option<Self> {
        let name = http::HeaderName::from_bytes(header_name).ok()?;
        let header_value = http::HeaderValue::from_bytes(static_tag).ok();
        Some(Self {
            extension_id,
            header_name: name,
            header_value,
            static_tag: Bytes::copy_from_slice(static_tag),
        })
    }
}

impl AsgiExtensionHook for DemoHeaderTagHook {
    fn apply_to_server(
        &self,
        server: Server<AsgiBridgeError, AsgiBridgeEnv>,
    ) -> Result<Server<AsgiBridgeError, AsgiBridgeEnv>, AsgiBridgeError> {
        let name = self.header_name.clone();
        let header_value = self.header_value.clone();
        Ok(effect_server::server! {
            source: server,
            after_response: move |_req, mut resp| {
                if let Some(val) = header_value.clone() {
                    resp.headers_mut().insert(name.clone(), val);
                }
                effect::effect_from_result! { once; result: Ok(resp), }
            },
        })
    }

    fn project_scope_extensions(&self, request: &Request, out: &mut Vec<OwnedExtensionEntry>) {
        let payload = request.headers().get(&self.header_name).map_or_else(
            || self.static_tag.clone(),
            |incoming| Bytes::copy_from_slice(incoming.as_bytes()),
        );
        out.push(OwnedExtensionEntry {
            extension_id: self.extension_id,
            data: payload,
            opaque_handle: core::ptr::null_mut(),
        });
    }
}
