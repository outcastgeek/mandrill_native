//! Connection targets, provider configuration, and redacted option diagnostics.
//!
//! Shared in-memory options retain lazy native database state; local file and
//! remote sync settings are validated before reaching their respective builders.

use std::{
    borrow::Cow,
    path::{Path, PathBuf},
    str::FromStr,
    sync::{
        Arc, LazyLock,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};

use percent_encoding::percent_decode_str;
use sqlx_core::{
    connection::{ConnectOptions, LogSettings},
    error::Error,
};
use url::Url;

use crate::{connection::TursoConnection, driver::TursoDriver};

/// Upstream `sqlx-sqlite` (`sqlx_core::connection::ConnectOptions` / `Default`) statement-cache default.
const DEFAULT_STATEMENT_CACHE_CAPACITY: usize = 100;
/// Upstream `sqlx-sqlite` (`sqlx_core::connection::ConnectOptions` / `Default`) busy-timeout default.
const DEFAULT_BUSY_TIMEOUT: Duration = Duration::from_secs(5);

/// Process-local sequence distinguishing independently created logical memory targets.
static IN_MEMORY_DB_SEQ: AtomicU64 = AtomicU64::new(0);

/// Typed logical identity for an in-memory Turso database target without synthetic string allocation.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
pub enum TursoMemoryId {
    /// Process-local sequence assigned to an independently created in-memory option set.
    Sequence(u64),
    /// Adopted native connection or transaction handle without a managed file path.
    NativeHandle,
}

/// Target database location for Turso connections
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum TursoDatabaseTarget {
    /// Logical in-memory target; shared options retain its lazy native database state.
    Memory {
        /// Typed logical identity shared by cloned options for this in-memory target.
        id: TursoMemoryId,
    },
    /// Local file target whose creation behavior is controlled by connection options.
    File(
        /// Local path passed to the native database builder.
        PathBuf,
    ),
}

/// Local database encryption settings
#[derive(Clone, Eq, PartialEq)]
pub struct TursoEncryptionOptions {
    /// Local encryption cipher name passed to native initialization.
    cipher: String,
    /// Secret local encryption key omitted from formatted option diagnostics.
    hexkey: String,
}

/// Remote sync connection settings
#[derive(Clone)]
pub struct TursoSyncOptions {
    /// Remote sync endpoint, redacted in diagnostic formatting.
    remote_url: String,
    /// Optional static remote authentication token omitted from diagnostics.
    auth_token: Option<String>,
    #[cfg(feature = "sync")]
    /// Retained native token-refresh callback for remote authentication.
    auth_token_fn: Option<turso::sync::AuthTokenFn>,
    /// Optional remote sync client identity.
    client_name: Option<String>,
    /// Optional timeout for native sync long polling.
    long_poll_timeout: Option<Duration>,
    /// Whether an empty local replica should bootstrap from the remote.
    bootstrap_if_empty: bool,
    #[cfg(feature = "sync")]
    /// Optional native partial-sync selection and experimental settings.
    partial_sync_options: Option<turso::sync::PartialSyncOpts>,
    #[cfg(feature = "sync")]
    /// Secret remote encryption configuration excluded from diagnostic formatting.
    remote_encryption: Option<TursoRemoteEncryption>,
    /// Explicit logical MVCC pull override, or the native default when absent.
    logical_mvcc_pull: Option<bool>,
}

#[cfg(feature = "sync")]
#[derive(Clone)]
/// Remote encryption credentials passed to the native sync builder.
/// Secret strings are excluded from the containing sync options' Debug output.
pub enum TursoRemoteEncryption {
    /// Remote key paired with an explicitly selected native encryption cipher.
    KeyAndCipher {
        /// Secret encryption key passed only to native configuration and redaction.
        key: String,
        /// Explicit remote encryption cipher selected for the key.
        cipher: turso::sync::RemoteEncryptionCipher,
    },
    /// Remote key using the native builder's cipher selection.
    Key(
        /// Secret key supplied to the remote builder.
        String,
    ),
}

impl std::fmt::Debug for TursoEncryptionOptions {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("TursoEncryptionOptions")
            .field("cipher", &self.cipher)
            .field("hexkey", &"<redacted>")
            .finish()
    }
}

impl std::fmt::Debug for TursoSyncOptions {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let mut debug = formatter.debug_struct("TursoSyncOptions");
        debug
            .field("remote_url", &redacted_remote_url(&self.remote_url))
            .field(
                "auth_token",
                &self.auth_token.as_ref().map(|_| "<redacted>"),
            )
            .field("client_name", &self.client_name)
            .field("long_poll_timeout", &self.long_poll_timeout)
            .field("bootstrap_if_empty", &self.bootstrap_if_empty)
            .field("logical_mvcc_pull", &self.logical_mvcc_pull);
        #[cfg(feature = "sync")]
        debug
            .field(
                "auth_token_fn",
                &self.auth_token_fn.as_ref().map(|_| "<callback>"),
            )
            .field("partial_sync_options", &self.partial_sync_options)
            .field(
                "remote_encryption",
                &self.remote_encryption.as_ref().map(|_| "<redacted>"),
            );
        debug.finish()
    }
}

#[cfg(feature = "sync")]
impl TursoRemoteEncryption {
    /// Borrow the encryption key for secret redaction regardless of cipher selection.
    pub(crate) fn key(&self) -> &str {
        match self {
            Self::KeyAndCipher { key, .. } | Self::Key(key) => key,
        }
    }
}

/// Remove userinfo and query contents from URL diagnostics; malformed URLs are fully redacted.
fn redacted_remote_url(value: &str) -> String {
    let Ok(mut url) = Url::parse(value) else {
        return "<redacted-url>".to_owned();
    };

    if !url.username().is_empty() {
        let _ = url.set_username("<redacted>");
    }
    if url.password().is_some() {
        let _ = url.set_password(Some("<redacted>"));
    }
    if url.query().is_some() {
        url.set_query(Some("<redacted>"));
    }
    url.to_string()
}

/// Detect URL userinfo or query data that cannot safely be displayed as a plain endpoint.
fn remote_url_has_credentials(value: &str) -> bool {
    Url::parse(value).is_ok_and(|url| {
        !url.username().is_empty() || url.password().is_some() || url.query().is_some()
    })
}

/// Custom Turso IO backend
#[derive(Clone)]
pub struct TursoIo(
    /// The custom native I/O backend retained across option clones.
    Arc<dyn turso::core::IO>,
);

#[derive(Clone)]
/// Retained preconfigured native local database used instead of constructing a new one.
pub struct TursoNativeDatabase(
    /// The supplied native database reused for new connections.
    turso::Database,
);

impl std::fmt::Debug for TursoNativeDatabase {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("<native Turso database>")
    }
}

#[cfg(feature = "sync")]
#[derive(Clone)]
/// Retained preconfigured sync database supplying both native connections and sync ownership.
pub struct TursoNativeSyncDatabase(
    /// The supplied native sync database shared by connections and sync operations.
    turso::sync::Database,
);

#[cfg(feature = "sync")]
impl std::fmt::Debug for TursoNativeSyncDatabase {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("<native synced Turso database>")
    }
}

impl TursoIo {
    /// Creates a custom IO backend wrapper
    pub fn new(io: Arc<dyn turso::core::IO>) -> Self {
        Self(io)
    }

    /// Returns a clone of the wrapped Turso IO backend
    #[must_use]
    pub fn to_turso(&self) -> Arc<dyn turso::core::IO> {
        self.0.clone()
    }
}

impl std::fmt::Debug for TursoIo {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_tuple("TursoIo").field(&"<custom>").finish()
    }
}

/// Experimental Turso builder features
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum TursoExperimentalFeature {
    /// Enable native ATTACH support on the database builder.
    Attach,
    /// Enable native custom type and domain support.
    CustomTypes,
    /// Enable native generated column support.
    GeneratedColumns,
    /// Enable experimental native index methods.
    IndexMethod,
    /// Enable native materialized view support.
    MaterializedViews,
    /// Enable native multiprocess WAL support.
    MultiprocessWal,
    /// Enable the local builder's experimental MVCC passive checkpoint mode.
    MvccPassiveCheckpoint,
    /// Enable experimental native VACUUM support.
    Vacuum,
    /// Enable native WITHOUT ROWID table support.
    WithoutRowid,
}

/// Enabled experimental Turso builder features
#[derive(Clone, Copy, Default, Eq, PartialEq)]
pub struct TursoExperimentalFeatures {
    /// Bit set of explicitly enabled experimental native features.
    mask: u16,
}

impl std::fmt::Debug for TursoExperimentalFeatures {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("TursoExperimentalFeatures")
            .field("attach", &self.is_enabled(TursoExperimentalFeature::Attach))
            .field(
                "custom_types",
                &self.is_enabled(TursoExperimentalFeature::CustomTypes),
            )
            .field(
                "generated_columns",
                &self.is_enabled(TursoExperimentalFeature::GeneratedColumns),
            )
            .field(
                "index_method",
                &self.is_enabled(TursoExperimentalFeature::IndexMethod),
            )
            .field(
                "materialized_views",
                &self.is_enabled(TursoExperimentalFeature::MaterializedViews),
            )
            .field(
                "multiprocess_wal",
                &self.is_enabled(TursoExperimentalFeature::MultiprocessWal),
            )
            .field(
                "mvcc_passive_checkpoint",
                &self.is_enabled(TursoExperimentalFeature::MvccPassiveCheckpoint),
            )
            .field("vacuum", &self.is_enabled(TursoExperimentalFeature::Vacuum))
            .field(
                "without_rowid",
                &self.is_enabled(TursoExperimentalFeature::WithoutRowid),
            )
            .finish()
    }
}

/// Typed connection options for Turso databases
#[derive(Clone, Debug)]
pub struct TursoConnectOptions(
    /// The copy-on-write shared configuration for future connections.
    Arc<TursoConnectOptionsInner>,
);

/// Ordered PRAGMA name and optional value pair supporting zero-heap static defaults.
type PragmaEntry = (Cow<'static, str>, Option<Cow<'static, str>>);

#[derive(Clone, Debug)]
/// Copy-on-write connection configuration, including retained native and shared-memory database owners.
struct TursoConnectOptionsInner {
    /// Local file or logical in-memory database selected by these options.
    target: TursoDatabaseTarget,
    /// Exclusive read-only, existing read/write, or create-if-missing policy.
    open_mode: TursoOpenMode,
    /// Shared/private cache policy controlling memory database reuse.
    cache_mode: TursoCacheMode,
    /// Requested immutable mode validated against native builder support.
    immutable: bool,
    /// Native lock contention timeout applied before configured PRAGMAs.
    busy_timeout: Duration,
    /// Maximum prepared statements retained by each adapter connection.
    statement_cache_capacity: usize,
    /// Optional named native IO implementation.
    vfs: Option<String>,
    /// Retained caller-supplied native IO implementation.
    custom_io: Option<TursoIo>,
    /// Local cipher/key configuration passed to the native database builder.
    encryption: Option<TursoEncryptionOptions>,
    /// Optional remote sync configuration selecting the synchronized builder.
    sync: Option<TursoSyncOptions>,
    /// Explicit native builder feature flags.
    experimental_features: TursoExperimentalFeatures,
    /// Ordered connection-local PRAGMA overrides, with absent values skipped.
    pragmas: Cow<'static, [PragmaEntry]>,
    /// `SQLx` query logging and slow-statement thresholds.
    log_settings: LogSettings,
    /// Shared lazy native database state for this logical in-memory target.
    memory_state: Option<Arc<TursoMemoryState>>,
    /// Shared lazy native database state for a local file target so every pooled connection
    /// shares one in-process Turso MVCC store instead of opening conflicting file handles.
    file_state: Option<Arc<TursoMemoryState>>,
    /// Optional preconfigured local native database retained instead of rebuilt.
    native_database: Option<TursoNativeDatabase>,
    #[cfg(feature = "sync")]
    /// Optional preconfigured synchronized native database retained instead of rebuilt.
    native_sync_database: Option<TursoNativeSyncDatabase>,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
/// Mutually exclusive read-only, existing read/write, and create-if-missing open policies.
enum TursoOpenMode {
    /// Open an existing writable database.
    ReadWrite,
    /// Open a writable database and create it if absent.
    CreateIfMissing,
    /// Open an existing database without write access.
    ReadOnly,
}

impl TursoOpenMode {
    /// Toggle read-only mode while preserving an existing creation policy when read-only is disabled.
    fn from_read_only(read_only: bool, current: Self) -> Self {
        if read_only {
            return Self::ReadOnly;
        }

        if current == Self::ReadOnly {
            return Self::ReadWrite;
        }

        current
    }

    /// Toggle file creation while preserving another active open policy when creation is disabled.
    fn from_create_if_missing(create_if_missing: bool, current: Self) -> Self {
        if create_if_missing {
            return Self::CreateIfMissing;
        }

        if current == Self::CreateIfMissing {
            return Self::ReadWrite;
        }

        current
    }

    /// Observe whether the selected open mode permits reads only.
    fn is_read_only(self) -> bool {
        self == Self::ReadOnly
    }

    /// Observe whether the selected open mode creates missing database files.
    fn create_if_missing(self) -> bool {
        self == Self::CreateIfMissing
    }

    /// Render the selected open mode as its `SQLite`-compatible URL query value.
    const fn url_mode(self, target: &TursoDatabaseTarget) -> &'static str {
        if matches!(target, TursoDatabaseTarget::Memory { .. }) {
            return "memory";
        }

        match self {
            Self::ReadWrite => "rw",
            Self::CreateIfMissing => "rwc",
            Self::ReadOnly => "ro",
        }
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
/// Shared versus private cache selection retained in typed connection options.
enum TursoCacheMode {
    /// Use a private cache for the connection options.
    Private,
    /// Share cache state where the native database mode supports it.
    Shared,
}

impl TursoCacheMode {
    /// Convert the public shared-cache flag into the internal mutually exclusive cache policy.
    const fn from_shared(shared_cache: bool) -> Self {
        if shared_cache {
            Self::Shared
        } else {
            Self::Private
        }
    }

    /// Observe whether cloned memory options reuse the same native database state.
    fn is_shared(self) -> bool {
        self == Self::Shared
    }

    /// Render the cache policy as its URL query value.
    const fn url_value(self) -> &'static str {
        match self {
            Self::Private => "private",
            Self::Shared => "shared",
        }
    }
}

#[derive(Debug)]
/// Shared lazy database initialization state for options that select shared in-memory storage.
pub struct TursoMemoryState {
    /// Once-initialized native database retained by shared memory options.
    pub(crate) database: tokio::sync::OnceCell<turso::Database>,
}

impl TursoMemoryState {
    /// Create the shared in-memory state before any native database has been opened.
    const fn new() -> Self {
        Self {
            database: tokio::sync::OnceCell::const_new(),
        }
    }
}

impl TursoConnectOptionsInner {
    /// Construct default option state for a target and cache policy using shared default PRAGMAs.
    fn new(
        target: TursoDatabaseTarget,
        cache_mode: TursoCacheMode,
        memory_state: Option<Arc<TursoMemoryState>>,
    ) -> Self {
        let file_state = matches!(&target, TursoDatabaseTarget::File(_))
            .then(|| Arc::new(TursoMemoryState::new()));
        Self {
            target,
            open_mode: TursoOpenMode::ReadWrite,
            cache_mode,
            immutable: false,
            busy_timeout: DEFAULT_BUSY_TIMEOUT,
            statement_cache_capacity: DEFAULT_STATEMENT_CACHE_CAPACITY,
            vfs: None,
            custom_io: None,
            encryption: None,
            sync: None,
            experimental_features: TursoExperimentalFeatures::default(),
            pragmas: Cow::Borrowed(DEFAULT_PRAGMAS),
            log_settings: LogSettings::default(),
            memory_state,
            file_state,
            native_database: None,
            #[cfg(feature = "sync")]
            native_sync_database: None,
        }
    }
}

/// Zero-heap static `SQLite`-compatible default connection PRAGMAs matching upstream `sqlx-sqlite`
/// (`ConnectOptions` / `Default` contract).
const DEFAULT_PRAGMAS: &[PragmaEntry] = &[
    (Cow::Borrowed("key"), None),
    (Cow::Borrowed("cipher_plaintext_header_size"), None),
    (Cow::Borrowed("cipher_salt"), None),
    (Cow::Borrowed("kdf_iter"), None),
    (Cow::Borrowed("cipher_kdf_algorithm"), None),
    (Cow::Borrowed("cipher_use_hmac"), None),
    (Cow::Borrowed("cipher_compatibility"), None),
    (Cow::Borrowed("cipher_page_size"), None),
    (Cow::Borrowed("cipher_hmac_algorithm"), None),
    (Cow::Borrowed("page_size"), None),
    (Cow::Borrowed("locking_mode"), None),
    (Cow::Borrowed("auto_vacuum"), None),
    (Cow::Borrowed("journal_mode"), None),
    (Cow::Borrowed("foreign_keys"), Some(Cow::Borrowed("ON"))),
    (Cow::Borrowed("synchronous"), None),
    (Cow::Borrowed("analysis_limit"), None),
];

/// Shared lightweight options reused by adopted native handles without per-wrapper allocations.
static NATIVE_HANDLE_OPTIONS: LazyLock<TursoConnectOptions> = LazyLock::new(|| {
    TursoConnectOptions(Arc::new(TursoConnectOptionsInner::new(
        TursoDatabaseTarget::Memory {
            id: TursoMemoryId::NativeHandle,
        },
        TursoCacheMode::Private,
        None,
    )))
});

impl TursoConnectOptions {
    /// Creates options with `SQLx` `SQLite`-compatible defaults
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    /// Return shared lightweight options for already-open native connections and transactions.
    pub(crate) fn for_native_handle() -> Self {
        NATIVE_HANDLE_OPTIONS.clone()
    }

    /// Uses an already configured native Turso database as the source for all
    /// connections created from these options, including `SQLx` pool connections.
    #[must_use]
    pub fn from_native_database(database: turso::Database) -> Self {
        let mut inner =
            TursoConnectOptionsInner::new(new_memory_target(), TursoCacheMode::Shared, None);
        inner.native_database = Some(TursoNativeDatabase(database));
        Self(Arc::new(inner))
    }

    /// Uses an already configured native synced Turso database as the source
    /// for all connections created from these options.
    #[cfg(feature = "sync")]
    #[must_use]
    pub fn from_native_sync_database(database: turso::sync::Database) -> Self {
        let mut inner =
            TursoConnectOptionsInner::new(new_memory_target(), TursoCacheMode::Shared, None);
        inner.native_sync_database = Some(TursoNativeSyncDatabase(database));
        Self(Arc::new(inner))
    }

    /// Returns the target database location
    #[must_use]
    pub fn target(&self) -> &TursoDatabaseTarget {
        &self.0.target
    }

    /// Returns the file path for file-backed databases
    #[must_use]
    pub fn get_filename(&self) -> Option<&Path> {
        match &self.0.target {
            TursoDatabaseTarget::Memory { .. } => None,
            TursoDatabaseTarget::File(path) => Some(path),
        }
    }

    /// Returns whether the target is an in-memory database
    #[must_use]
    pub fn is_in_memory(&self) -> bool {
        matches!(self.0.target, TursoDatabaseTarget::Memory { .. })
    }

    /// Returns whether the database should be opened read-only
    #[must_use]
    pub fn is_read_only(&self) -> bool {
        self.0.open_mode.is_read_only()
    }

    /// Returns whether a missing file-backed database should be created
    #[must_use]
    pub fn get_create_if_missing(&self) -> bool {
        self.0.open_mode.create_if_missing()
    }

    /// Returns whether Turso should use a shared cache for this database
    #[must_use]
    pub fn get_shared_cache(&self) -> bool {
        self.0.cache_mode.is_shared()
    }

    /// Returns whether the database should be opened as immutable
    #[must_use]
    pub fn get_immutable(&self) -> bool {
        self.0.immutable
    }

    /// Returns the configured busy timeout
    #[must_use]
    pub fn get_busy_timeout(&self) -> Duration {
        self.0.busy_timeout
    }

    /// Returns the `SQLx`-facing statement cache capacity
    #[must_use]
    pub fn get_statement_cache_capacity(&self) -> usize {
        self.0.statement_cache_capacity
    }

    /// Returns the configured VFS name
    #[must_use]
    pub fn get_vfs(&self) -> Option<&str> {
        self.0.vfs.as_deref()
    }

    /// Returns the configured custom IO backend
    #[must_use]
    pub fn get_custom_io(&self) -> Option<&TursoIo> {
        self.0.custom_io.as_ref()
    }

    /// Returns local encryption settings
    #[must_use]
    pub fn encryption(&self) -> Option<&TursoEncryptionOptions> {
        self.0.encryption.as_ref()
    }

    /// Returns remote sync settings
    #[must_use]
    pub fn sync_options(&self) -> Option<&TursoSyncOptions> {
        self.0.sync.as_ref()
    }

    /// Returns enabled Turso experimental features
    #[must_use]
    pub fn experimental_features(&self) -> TursoExperimentalFeatures {
        self.0.experimental_features
    }

    /// Returns whether MVCC journal mode is requested
    pub fn get_mvcc(&self) -> bool {
        self.0
            .pragmas
            .iter()
            .find(|(name, _)| name == "journal_mode")
            .and_then(|(_, value)| value.as_deref())
            .map(normalized_pragma_value)
            .is_some_and(|value| value.eq_ignore_ascii_case("mvcc"))
    }

    /// Returns configured PRAGMAs in execution order
    #[must_use]
    pub fn pragmas(&self) -> &[(Cow<'static, str>, Option<Cow<'static, str>>)] {
        &self.0.pragmas
    }

    /// Returns `SQLx` statement logging settings
    #[must_use]
    pub fn log_settings(&self) -> &LogSettings {
        &self.0.log_settings
    }

    /// Enumerate configured secret strings that must be removed from native error messages.
    pub(crate) fn secret_values(&self) -> impl Iterator<Item = &str> {
        let sync = self.0.sync.as_ref();
        [
            self.0
                .encryption
                .as_ref()
                .map(TursoEncryptionOptions::hexkey),
            sync.and_then(TursoSyncOptions::auth_token),
            sync.map(TursoSyncOptions::remote_url)
                .filter(|url| remote_url_has_credentials(url)),
            #[cfg(feature = "sync")]
            sync.and_then(TursoSyncOptions::remote_encryption)
                .map(TursoRemoteEncryption::key),
        ]
        .into_iter()
        .flatten()
    }

    /// Borrow the shared initialization state when these options select memory storage.
    pub(crate) fn memory_state(&self) -> Option<&TursoMemoryState> {
        self.0.memory_state.as_deref()
    }

    /// Borrow the shared initialization state when these options select a local file target.
    pub(crate) fn file_state(&self) -> Option<&TursoMemoryState> {
        self.0.file_state.as_deref()
    }

    /// Retain the preconfigured local database, if one was supplied.
    pub(crate) fn native_database(&self) -> Option<turso::Database> {
        self.0
            .native_database
            .as_ref()
            .map(|database| database.0.clone())
    }

    #[cfg(feature = "sync")]
    /// Retain the preconfigured sync database, if one was supplied.
    pub(crate) fn native_sync_database(&self) -> Option<turso::sync::Database> {
        self.0
            .native_sync_database
            .as_ref()
            .map(|database| database.0.clone())
    }

    /// Sets the target database file
    #[must_use]
    pub fn filename(mut self, filename: impl AsRef<Path>) -> Self {
        let inner = Arc::make_mut(&mut self.0);
        inner.target = TursoDatabaseTarget::File(filename.as_ref().to_path_buf());
        inner.cache_mode = TursoCacheMode::Private;
        inner.memory_state = None;
        inner.file_state = Some(Arc::new(TursoMemoryState::new()));
        self
    }

    /// Sets whether the target is an in-memory database
    #[must_use]
    pub fn in_memory(mut self, in_memory: bool) -> Self {
        let inner = Arc::make_mut(&mut self.0);

        if in_memory {
            inner.target = new_memory_target();
            inner.cache_mode = TursoCacheMode::Shared;
            inner.memory_state = Some(Arc::new(TursoMemoryState::new()));
            inner.file_state = None;
            return self;
        }

        if matches!(inner.target, TursoDatabaseTarget::Memory { .. }) {
            inner.target = TursoDatabaseTarget::File(PathBuf::from(":memory:"));
            inner.cache_mode = TursoCacheMode::Private;
            inner.memory_state = None;
            inner.file_state = Some(Arc::new(TursoMemoryState::new()));
        }

        self
    }

    /// Sets whether the database should be opened read-only
    #[must_use]
    pub fn read_only(mut self, read_only: bool) -> Self {
        let inner = Arc::make_mut(&mut self.0);
        inner.open_mode = TursoOpenMode::from_read_only(read_only, inner.open_mode);
        self
    }

    /// Sets whether a missing file-backed database should be created
    #[must_use]
    pub fn create_if_missing(mut self, create_if_missing: bool) -> Self {
        let inner = Arc::make_mut(&mut self.0);
        inner.open_mode = TursoOpenMode::from_create_if_missing(create_if_missing, inner.open_mode);
        self
    }

    /// Sets whether Turso should use a shared cache for this database
    #[must_use]
    pub fn shared_cache(mut self, shared_cache: bool) -> Self {
        Arc::make_mut(&mut self.0).cache_mode = TursoCacheMode::from_shared(shared_cache);
        self
    }

    /// Sets whether the database should be opened as immutable
    #[must_use]
    pub fn immutable(mut self, immutable: bool) -> Self {
        Arc::make_mut(&mut self.0).immutable = immutable;
        self
    }

    /// Sets the busy timeout
    #[must_use]
    pub fn busy_timeout(mut self, busy_timeout: Duration) -> Self {
        Arc::make_mut(&mut self.0).busy_timeout = busy_timeout;
        self
    }

    /// Sets the `SQLx`-facing statement cache capacity
    #[must_use]
    pub fn statement_cache_capacity(mut self, statement_cache_capacity: usize) -> Self {
        Arc::make_mut(&mut self.0).statement_cache_capacity = statement_cache_capacity;
        self
    }

    /// Sets the VFS name
    #[must_use]
    pub fn vfs(mut self, vfs: impl Into<String>) -> Self {
        let inner = Arc::make_mut(&mut self.0);
        inner.vfs = Some(vfs.into());
        inner.custom_io = None;
        self
    }

    /// Sets a custom IO backend
    #[must_use]
    pub fn custom_io(mut self, io: Arc<dyn turso::core::IO>) -> Self {
        let inner = Arc::make_mut(&mut self.0);
        inner.custom_io = Some(TursoIo::new(io));
        inner.vfs = None;
        self
    }

    /// Clears the custom IO backend
    #[must_use]
    pub fn clear_custom_io(mut self) -> Self {
        Arc::make_mut(&mut self.0).custom_io = None;
        self
    }

    /// Sets local database encryption settings
    #[must_use]
    pub fn encryption_options(mut self, encryption: TursoEncryptionOptions) -> Self {
        Arc::make_mut(&mut self.0).encryption = Some(encryption);
        self
    }

    /// Clears local database encryption settings
    #[must_use]
    pub fn clear_encryption(mut self) -> Self {
        Arc::make_mut(&mut self.0).encryption = None;
        self
    }

    /// Sets remote sync settings
    #[must_use]
    pub fn with_sync_options(mut self, sync: TursoSyncOptions) -> Self {
        Arc::make_mut(&mut self.0).sync = Some(sync);
        self
    }

    /// Clears remote sync settings
    #[must_use]
    pub fn clear_sync_options(mut self) -> Self {
        Arc::make_mut(&mut self.0).sync = None;
        self
    }

    /// Enables or disables an experimental Turso builder feature
    #[must_use]
    pub fn experimental_feature(
        mut self,
        feature: TursoExperimentalFeature,
        enabled: bool,
    ) -> Self {
        Arc::make_mut(&mut self.0)
            .experimental_features
            .set(feature, enabled);
        self
    }

    /// Sets whether Turso should use MVCC journal mode
    #[must_use]
    pub fn mvcc(self, enabled: bool) -> Self {
        if enabled {
            return self.pragma("journal_mode", Some("'mvcc'".to_owned()));
        }

        self.pragma("journal_mode", None)
    }

    /// Adds or replaces a PRAGMA value while preserving default ordering
    #[must_use]
    pub fn pragma(mut self, key: impl Into<String>, value: impl Into<Option<String>>) -> Self {
        let key: Cow<'static, str> = Cow::Owned(key.into());
        let value: Option<Cow<'static, str>> = value.into().map(Cow::Owned);
        let inner = Arc::make_mut(&mut self.0);
        let pragmas = inner.pragmas.to_mut();

        if let Some((_, existing)) = pragmas.iter_mut().find(|(name, _)| name == &key) {
            *existing = value;
            return self;
        }

        pragmas.push((key, value));
        self
    }

    /// Sets regular statement logging level
    #[must_use]
    pub fn log_statements(mut self, level: log::LevelFilter) -> Self {
        Arc::make_mut(&mut self.0)
            .log_settings
            .log_statements(level);
        self
    }

    /// Sets slow statement logging level and threshold
    #[must_use]
    pub fn log_slow_statements(mut self, level: log::LevelFilter, duration: Duration) -> Self {
        Arc::make_mut(&mut self.0)
            .log_settings
            .log_slow_statements(level, duration);
        self
    }
}

impl Default for TursoConnectOptions {
    fn default() -> Self {
        Self::for_target(new_memory_target(), TursoCacheMode::Shared)
    }
}

impl TursoConnectOptions {
    /// Initialize options for a target and couple memory targets to their lazy shared database state.
    fn for_target(target: TursoDatabaseTarget, cache_mode: TursoCacheMode) -> Self {
        let memory_state = matches!(&target, TursoDatabaseTarget::Memory { .. })
            .then(|| Arc::new(TursoMemoryState::new()));
        Self(Arc::new(TursoConnectOptionsInner::new(
            target,
            cache_mode,
            memory_state,
        )))
    }
}

impl FromStr for TursoConnectOptions {
    type Err = Error;

    fn from_str(url: &str) -> Result<Self, Self::Err> {
        let url = url
            .strip_prefix("turso://")
            .or_else(|| url.strip_prefix("turso:"))
            .ok_or_else(|| config_error("Turso URLs must use the `turso:` scheme"))?;

        let mut database_and_params = url.splitn(2, '?');
        let database = database_and_params.next().unwrap_or_default();
        let params = database_and_params.next();

        Self::from_db_and_params(database, params)
    }
}

impl ConnectOptions for TursoConnectOptions {
    type Connection = TursoConnection;

    fn from_url(url: &Url) -> Result<Self, Error> {
        Self::from_str(url.as_str())
    }

    fn to_url_lossy(&self) -> Url {
        self.build_url()
    }

    async fn connect(&self) -> Result<Self::Connection, Error>
    where
        Self::Connection: Sized,
    {
        let connection = TursoDriver::connect(self).await?;
        Ok(TursoConnection::new(self.clone(), connection))
    }

    fn log_statements(mut self, level: log::LevelFilter) -> Self {
        Arc::make_mut(&mut self.0)
            .log_settings
            .log_statements(level);
        self
    }

    fn log_slow_statements(mut self, level: log::LevelFilter, duration: Duration) -> Self {
        Arc::make_mut(&mut self.0)
            .log_settings
            .log_slow_statements(level, duration);
        self
    }
}

impl TursoConnectOptions {
    /// Parse a database location and apply supported URL parameters before final validation.
    fn from_db_and_params(database: &str, params: Option<&str>) -> Result<Self, Error> {
        let mut options = if database == ":memory:" {
            Self::default()
        } else {
            let decoded = percent_decode_str(database)
                .decode_utf8()
                .map_err(Error::config)?;
            Self::for_target(
                TursoDatabaseTarget::File(PathBuf::from(decoded.as_ref())),
                TursoCacheMode::Private,
            )
        };

        if let Some(params) = params {
            options = options.apply_query_params(params)?;
        }

        Ok(options)
    }

    /// Apply parsed URL settings to typed options, rejecting unknown or unsupported parameters.
    fn apply_query_params(mut self, params: &str) -> Result<Self, Error> {
        let mut encryption_cipher = self
            .0
            .encryption
            .as_ref()
            .map(|encryption| encryption.cipher().to_owned());
        let mut encryption_hexkey = self
            .0
            .encryption
            .as_ref()
            .map(|encryption| encryption.hexkey().to_owned());
        let mut sync = self.0.sync.clone();

        for (key, value) in url::form_urlencoded::parse(params.as_bytes()) {
            match &*key {
                "mode" => match &*value {
                    "ro" => {
                        self = self.read_only(true);
                    }
                    "rw" => {}
                    "rwc" => {
                        self = self.create_if_missing(true);
                    }
                    "memory" => {
                        self = self.in_memory(true);
                    }
                    _ => return Err(config_error(format!("unknown value {value:?} for `mode`"))),
                },
                "cache" => {
                    let shared = parse_shared_cache(&value)?;
                    self = self.shared_cache(shared);
                }
                "immutable" => match &*value {
                    "true" | "1" => {
                        self = self.immutable(true);
                    }
                    "false" | "0" => {
                        self = self.immutable(false);
                    }
                    _ => {
                        return Err(config_error(format!(
                            "unknown value {value:?} for `immutable`"
                        )));
                    }
                },
                "vfs" => {
                    self = self.vfs(value.into_owned());
                }
                "encryption_cipher" => {
                    encryption_cipher = Some(value.into_owned());
                }
                "encryption_hexkey" => {
                    encryption_hexkey = Some(value.into_owned());
                }
                "journal_mode" => {
                    if normalized_pragma_value(&value).eq_ignore_ascii_case("mvcc") {
                        self = self.mvcc(true);
                    } else {
                        self = self.pragma("journal_mode", Some(value.into_owned()));
                    }
                }
                "experimental" => {
                    for feature in value.split(',').filter(|feature| !feature.is_empty()) {
                        self =
                            self.experimental_feature(parse_experimental_feature(feature)?, true);
                    }
                }
                "sync_remote_url" => {
                    sync = Some(TursoSyncOptions::new(value.into_owned()));
                }
                "sync_auth_token" => {
                    sync = Some(sync.unwrap_or_default().with_auth_token(value.into_owned()));
                }
                "sync_client_name" => {
                    sync = Some(
                        sync.unwrap_or_default()
                            .with_client_name(value.into_owned()),
                    );
                }
                "sync_long_poll_timeout_ms" => {
                    let millis = value.parse::<u64>().map_err(Error::config)?;
                    sync = Some(
                        sync.unwrap_or_default()
                            .with_long_poll_timeout(Duration::from_millis(millis)),
                    );
                }
                "sync_bootstrap_if_empty" => {
                    sync =
                        Some(sync.unwrap_or_default().with_bootstrap_if_empty(parse_bool(
                            "sync_bootstrap_if_empty",
                            &value,
                        )?));
                }
                _ => {
                    return Err(config_error(format!(
                        "unknown query parameter `{key}` while parsing Turso connection URL"
                    )));
                }
            }
        }

        self.finish_query_params(encryption_cipher, encryption_hexkey, sync)
    }

    /// Validate option combinations after every URL parameter has been applied.
    fn finish_query_params(
        mut self,
        encryption_cipher: Option<String>,
        encryption_hexkey: Option<String>,
        sync: Option<TursoSyncOptions>,
    ) -> Result<Self, Error> {
        match (encryption_cipher, encryption_hexkey) {
            (Some(cipher), Some(hexkey)) => {
                self = self.encryption_options(TursoEncryptionOptions::new(cipher, hexkey)?);
            }
            (Some(_), None) | (None, Some(_)) => {
                return Err(config_error(
                    "`encryption_cipher` and `encryption_hexkey` must be provided together",
                ));
            }
            (None, None) => {}
        }

        if let Some(sync) = sync {
            if sync.remote_url().is_empty() {
                return Err(config_error(
                    "`sync_remote_url` must be provided when sync options are used",
                ));
            }

            self = self.with_sync_options(sync);
        }

        Ok(self)
    }

    /// Render typed connection settings into a URL, preserving configuration for `SQLx` URL hooks.
    fn build_url(&self) -> Url {
        let path = match &self.0.target {
            TursoDatabaseTarget::Memory { .. } => ":memory:".to_owned(),
            TursoDatabaseTarget::File(path) => path.to_string_lossy().into_owned(),
        };

        // ConnectOptions::to_url_lossy must return Url, while Url construction
        // is fallible. Keep valid serialization unchanged and retain the existing
        // unwind on parse failure; resume_unwind skips the panic hook.
        let mut url = match Url::parse(&format!("turso://{}", path.trim_start_matches('/'))) {
            Ok(url) => url,
            Err(error) => std::panic::resume_unwind(Box::new(format!(
                "fixed Turso scheme must produce a URL: {error:?}"
            ))),
        };

        if matches!(&self.0.target, TursoDatabaseTarget::File(path) if path.is_absolute()) {
            url.set_path(&path);
        }

        url.query_pairs_mut()
            .append_pair("mode", self.0.open_mode.url_mode(&self.0.target));
        url.query_pairs_mut()
            .append_pair("cache", self.0.cache_mode.url_value());

        if self.0.immutable {
            url.query_pairs_mut().append_pair("immutable", "true");
        }

        if let Some(vfs) = &self.0.vfs {
            url.query_pairs_mut().append_pair("vfs", vfs);
        }

        if let Some(encryption) = &self.0.encryption {
            url.query_pairs_mut()
                .append_pair("encryption_cipher", encryption.cipher());
            url.query_pairs_mut()
                .append_pair("encryption_hexkey", encryption.hexkey());
        }

        if let Some(sync) = &self.0.sync {
            url.query_pairs_mut()
                .append_pair("sync_remote_url", sync.remote_url());

            if let Some(auth_token) = sync.auth_token() {
                url.query_pairs_mut()
                    .append_pair("sync_auth_token", auth_token);
            }

            if let Some(client_name) = sync.client_name() {
                url.query_pairs_mut()
                    .append_pair("sync_client_name", client_name);
            }

            if let Some(timeout) = sync.long_poll_timeout() {
                url.query_pairs_mut().append_pair(
                    "sync_long_poll_timeout_ms",
                    &timeout.as_millis().to_string(),
                );
            }

            if !sync.bootstrap_if_empty() {
                url.query_pairs_mut()
                    .append_pair("sync_bootstrap_if_empty", "false");
            }
        }

        let experimental = self.0.experimental_features.to_query_value();
        if !experimental.is_empty() {
            url.query_pairs_mut()
                .append_pair("experimental", &experimental);
        }

        url
    }
}

impl Default for TursoSyncOptions {
    fn default() -> Self {
        Self {
            remote_url: String::new(),
            auth_token: None,
            #[cfg(feature = "sync")]
            auth_token_fn: None,
            client_name: None,
            long_poll_timeout: None,
            bootstrap_if_empty: true,
            #[cfg(feature = "sync")]
            partial_sync_options: None,
            #[cfg(feature = "sync")]
            remote_encryption: None,
            logical_mvcc_pull: None,
        }
    }
}

impl TursoSyncOptions {
    /// Creates remote sync settings
    pub fn new(remote_url: impl Into<String>) -> Self {
        Self {
            remote_url: remote_url.into(),
            ..Self::default()
        }
    }

    /// Returns the remote sync URL
    #[must_use]
    pub fn remote_url(&self) -> &str {
        &self.remote_url
    }

    /// Returns the static sync auth token
    #[must_use]
    pub fn auth_token(&self) -> Option<&str> {
        self.auth_token.as_deref()
    }

    /// Returns the sync client name
    #[must_use]
    pub fn client_name(&self) -> Option<&str> {
        self.client_name.as_deref()
    }

    /// Returns the sync long-poll timeout
    #[must_use]
    pub const fn long_poll_timeout(&self) -> Option<Duration> {
        self.long_poll_timeout
    }

    /// Returns whether empty local databases should be bootstrapped
    #[must_use]
    pub const fn bootstrap_if_empty(&self) -> bool {
        self.bootstrap_if_empty
    }

    /// Sets the static sync auth token
    #[must_use]
    pub fn with_auth_token(mut self, auth_token: impl Into<String>) -> Self {
        self.auth_token = Some(auth_token.into());
        #[cfg(feature = "sync")]
        {
            self.auth_token_fn = None;
        }
        self
    }

    /// Sets the native async token callback used before every sync request.
    #[cfg(feature = "sync")]
    #[must_use]
    pub fn with_auth_token_fn(mut self, auth_token_fn: turso::sync::AuthTokenFn) -> Self {
        self.auth_token = None;
        self.auth_token_fn = Some(auth_token_fn);
        self
    }

    #[cfg(feature = "sync")]
    /// Retain the native token refresh callback for sync builder initialization.
    pub(crate) fn auth_token_fn(&self) -> Option<turso::sync::AuthTokenFn> {
        self.auth_token_fn.clone()
    }

    /// Sets the sync client name
    #[must_use]
    pub fn with_client_name(mut self, client_name: impl Into<String>) -> Self {
        self.client_name = Some(client_name.into());
        self
    }

    /// Sets the sync long-poll timeout
    #[must_use]
    pub const fn with_long_poll_timeout(mut self, timeout: Duration) -> Self {
        self.long_poll_timeout = Some(timeout);
        self
    }

    /// Sets whether empty local databases should be bootstrapped
    #[must_use]
    pub const fn with_bootstrap_if_empty(mut self, bootstrap_if_empty: bool) -> Self {
        self.bootstrap_if_empty = bootstrap_if_empty;
        self
    }

    /// Sets Turso's native partial-replica bootstrap and paging options.
    #[cfg(feature = "sync")]
    #[must_use]
    pub fn with_partial_sync_options(mut self, options: turso::sync::PartialSyncOpts) -> Self {
        self.partial_sync_options = Some(options);
        self
    }

    #[cfg(feature = "sync")]
    /// Clone native partial-sync settings for the sync builder.
    pub(crate) fn partial_sync_options(&self) -> Option<turso::sync::PartialSyncOpts> {
        self.partial_sync_options.clone()
    }

    /// Sets the remote encryption key and cipher used by Turso Sync.
    #[cfg(feature = "sync")]
    #[must_use]
    pub fn with_remote_encryption(
        mut self,
        key: impl Into<String>,
        cipher: turso::sync::RemoteEncryptionCipher,
    ) -> Self {
        self.remote_encryption = Some(TursoRemoteEncryption::KeyAndCipher {
            key: key.into(),
            cipher,
        });
        self
    }

    /// Sets only the remote encryption key for an already bootstrapped replica.
    #[cfg(feature = "sync")]
    #[must_use]
    pub fn with_remote_encryption_key(mut self, key: impl Into<String>) -> Self {
        self.remote_encryption = Some(TursoRemoteEncryption::Key(key.into()));
        self
    }

    #[cfg(feature = "sync")]
    /// Borrow the remote encryption configuration without exposing it in diagnostics.
    pub(crate) const fn remote_encryption(&self) -> Option<&TursoRemoteEncryption> {
        self.remote_encryption.as_ref()
    }

    /// Selects logical-MVCC (`true`) or page-stream (`false`) pull protocol.
    #[must_use]
    pub const fn with_logical_mvcc_pull(mut self, enabled: bool) -> Self {
        self.logical_mvcc_pull = Some(enabled);
        self
    }

    #[cfg(feature = "sync")]
    /// Return the explicit logical MVCC pull override, preserving the native default when absent.
    pub(crate) const fn logical_mvcc_pull(&self) -> Option<bool> {
        self.logical_mvcc_pull
    }
}

impl TursoEncryptionOptions {
    /// Creates local encryption settings
    ///
    /// # Errors
    /// Returns a configuration error if the cipher or key is empty, or the key is not even-length hexadecimal.
    pub fn new(cipher: impl Into<String>, hexkey: impl Into<String>) -> Result<Self, Error> {
        let cipher = cipher.into();
        let hexkey = hexkey.into();

        if cipher.is_empty() {
            return Err(config_error("Turso encryption cipher cannot be empty"));
        }

        if hexkey.is_empty() {
            return Err(config_error("Turso encryption hex key cannot be empty"));
        }

        if hexkey.len() % 2 != 0 || !hexkey.chars().all(|ch| ch.is_ascii_hexdigit()) {
            return Err(config_error(
                "Turso encryption hex key must contain even-length hexadecimal",
            ));
        }

        Ok(Self { cipher, hexkey })
    }

    /// Returns the Turso encryption cipher name
    #[must_use]
    pub fn cipher(&self) -> &str {
        &self.cipher
    }

    /// Returns the Turso encryption key as hexadecimal
    #[must_use]
    pub fn hexkey(&self) -> &str {
        &self.hexkey
    }

    /// Copy the local cipher and key into the native encryption builder representation.
    pub(crate) fn to_turso(&self) -> turso::EncryptionOpts {
        turso::EncryptionOpts {
            cipher: self.cipher.clone(),
            hexkey: self.hexkey.clone(),
        }
    }
}

impl TursoExperimentalFeatures {
    /// Returns whether an experimental feature is enabled
    #[must_use]
    pub const fn is_enabled(self, feature: TursoExperimentalFeature) -> bool {
        self.mask & Self::bit(feature) != 0
    }

    /// Return this experimental feature's bit position in the option set.
    const fn bit(feature: TursoExperimentalFeature) -> u16 {
        match feature {
            TursoExperimentalFeature::Attach => 1 << 0,
            TursoExperimentalFeature::CustomTypes => 1 << 1,
            TursoExperimentalFeature::GeneratedColumns => 1 << 2,
            TursoExperimentalFeature::IndexMethod => 1 << 3,
            TursoExperimentalFeature::MaterializedViews => 1 << 4,
            TursoExperimentalFeature::MultiprocessWal => 1 << 5,
            TursoExperimentalFeature::MvccPassiveCheckpoint => 1 << 6,
            TursoExperimentalFeature::Vacuum => 1 << 7,
            TursoExperimentalFeature::WithoutRowid => 1 << 8,
        }
    }

    /// Update one experimental feature bit without changing unrelated feature settings.
    const fn set(&mut self, feature: TursoExperimentalFeature, enabled: bool) {
        let bit = Self::bit(feature);
        if enabled {
            self.mask |= bit;
        } else {
            self.mask &= !bit;
        }
    }

    /// Serialize enabled experimental feature names for connection URL round trips.
    fn to_query_value(self) -> String {
        let flags = [
            (TursoExperimentalFeature::Attach, "attach"),
            (TursoExperimentalFeature::CustomTypes, "custom_types"),
            (
                TursoExperimentalFeature::GeneratedColumns,
                "generated_columns",
            ),
            (TursoExperimentalFeature::IndexMethod, "index_method"),
            (TursoExperimentalFeature::MaterializedViews, "views"),
            (
                TursoExperimentalFeature::MultiprocessWal,
                "multiprocess_wal",
            ),
            (
                TursoExperimentalFeature::MvccPassiveCheckpoint,
                "mvcc_passive_checkpoint",
            ),
            (TursoExperimentalFeature::Vacuum, "vacuum"),
            (TursoExperimentalFeature::WithoutRowid, "without_rowid"),
        ]
        .into_iter()
        .filter_map(|(feature, value)| self.is_enabled(feature).then_some(value));
        let capacity: usize = flags.clone().map(|flag| flag.len() + 1).sum();
        let mut text = String::with_capacity(capacity.saturating_sub(1));
        for flag in flags {
            if !text.is_empty() {
                text.push(',');
            }
            text.push_str(flag);
        }
        text
    }
}

/// Create a distinct process-local memory target identity for independent option construction.
fn new_memory_target() -> TursoDatabaseTarget {
    let seqno = IN_MEMORY_DB_SEQ.fetch_add(1, Ordering::Relaxed);
    TursoDatabaseTarget::Memory {
        id: TursoMemoryId::Sequence(seqno),
    }
}

/// Wrap option validation text in the `SQLx` configuration error boundary.
fn config_error(message: impl Into<String>) -> Error {
    Error::Configuration(message.into().into())
}

/// Normalize configured PRAGMA values for consistent option comparison and URL rendering.
fn normalized_pragma_value(value: &str) -> &str {
    value.trim_matches(|ch| matches!(ch, '\'' | '"'))
}

/// Parse the `SQLite`-compatible shared/private cache URL policy.
fn parse_shared_cache(value: &str) -> Result<bool, Error> {
    match value {
        "private" => Ok(false),
        "shared" => Ok(true),
        _ => Err(config_error(format!("unknown value {value:?} for `cache`"))),
    }
}

/// Parse a supported boolean URL value or return a configuration error.
fn parse_bool(name: &str, value: &str) -> Result<bool, Error> {
    match value {
        "true" | "1" => Ok(true),
        "false" | "0" => Ok(false),
        _ => Err(config_error(format!(
            "unknown value {value:?} for `{name}`"
        ))),
    }
}

/// Resolve a supported experimental feature URL name into its typed flag.
fn parse_experimental_feature(feature: &str) -> Result<TursoExperimentalFeature, Error> {
    match feature {
        "attach" => Ok(TursoExperimentalFeature::Attach),
        "custom_types" => Ok(TursoExperimentalFeature::CustomTypes),
        "generated_columns" => Ok(TursoExperimentalFeature::GeneratedColumns),
        "index_method" => Ok(TursoExperimentalFeature::IndexMethod),
        "views" | "materialized_views" => Ok(TursoExperimentalFeature::MaterializedViews),
        "multiprocess_wal" => Ok(TursoExperimentalFeature::MultiprocessWal),
        "vacuum" => Ok(TursoExperimentalFeature::Vacuum),
        "without_rowid" => Ok(TursoExperimentalFeature::WithoutRowid),
        _ => Err(config_error(format!(
            "unknown Turso experimental feature `{feature}`"
        ))),
    }
}

#[cfg(test)]
#[expect(
    clippy::significant_drop_tightening,
    reason = "test fixtures retain connect options and handles until assertions finish"
)]
/// URL parsing, builder option validation, shared targets, and secret-redacted diagnostics.
mod tests {
    use super::{
        TursoConnectOptions, TursoDatabaseTarget, TursoEncryptionOptions, TursoExperimentalFeature,
    };
    use sqlx_core::{
        connection::{ConnectOptions, Connection},
        error::Error,
        executor::Executor,
    };
    use std::{path::Path, str::FromStr, time::Duration};
    use url::Url;

    #[test]
    /// Verify shared-cache semantics selected by memory URLs.
    fn parses_memory_urls_with_shared_cache() -> sqlx_core::Result<()> {
        let options = TursoConnectOptions::from_str("turso::memory:")?;
        assert!(options.is_in_memory());
        assert!(options.get_shared_cache());

        let options = TursoConnectOptions::from_str("turso://?mode=memory")?;
        assert!(options.is_in_memory());
        assert!(options.get_shared_cache());

        let options = TursoConnectOptions::from_str("turso://:memory:?cache=private")?;
        assert!(options.is_in_memory());
        assert!(!options.get_shared_cache());

        Ok(())
    }

    #[test]
    /// Verify file paths and connection modes selected by URL options.
    fn parses_file_urls_and_modes() -> sqlx_core::Result<()> {
        let options = TursoConnectOptions::from_str("turso:data.db?mode=ro")?;
        assert_eq!(options.get_filename(), Some(Path::new("data.db")));
        assert!(options.is_read_only());
        assert!(!options.get_create_if_missing());

        let options = TursoConnectOptions::from_str("turso://data.db?mode=rwc")?;
        assert_eq!(options.get_filename(), Some(Path::new("data.db")));
        assert!(options.get_create_if_missing());
        assert!(options.memory_state().is_none());

        let options = TursoConnectOptions::from_str("turso:///tmp/data.db")?;
        assert_eq!(options.get_filename(), Some(Path::new("/tmp/data.db")));
        assert!(options.memory_state().is_none());
        assert!(options.in_memory(true).memory_state().is_some());

        Ok(())
    }

    #[test]
    /// Verify that cloned and adjusted configuration retains its memory database identity.
    fn preserves_memory_identity_across_clones_and_builders() -> sqlx_core::Result<()> {
        let options = TursoConnectOptions::new().in_memory(true);
        let clone = options.clone().statement_cache_capacity(4);

        match (options.target(), clone.target()) {
            (TursoDatabaseTarget::Memory { id }, TursoDatabaseTarget::Memory { id: clone_id }) => {
                assert_eq!(id, clone_id);
            }
            _ => return Err(Error::Protocol("expected in-memory targets".to_owned())),
        }
        Ok(())
    }

    #[test]
    /// Verify that selecting a new in-memory database resets the shared identity.
    fn in_memory_resets_memory_identity() -> sqlx_core::Result<()> {
        let options = TursoConnectOptions::new();
        let reset = options.clone().in_memory(true);

        match (options.target(), reset.target()) {
            (TursoDatabaseTarget::Memory { id }, TursoDatabaseTarget::Memory { id: reset_id }) => {
                assert_ne!(id, reset_id);
            }
            _ => return Err(Error::Protocol("expected in-memory targets".to_owned())),
        }
        Ok(())
    }

    #[test]
    /// Verify SQLite-compatible configuration defaults and pragma application.
    fn applies_sqlite_compatible_defaults_and_pragmas() {
        let options = TursoConnectOptions::new();
        assert_eq!(options.get_statement_cache_capacity(), 100);
        assert_eq!(options.get_busy_timeout(), Duration::from_secs(5));
        assert_eq!(
            options
                .pragmas()
                .iter()
                .find(|(name, _)| name == "foreign_keys")
                .and_then(|(_, value)| value.as_deref()),
            Some("ON")
        );

        let options = options.pragma("foreign_keys", Some("OFF".to_owned()));
        assert_eq!(
            options
                .pragmas()
                .iter()
                .find(|(name, _)| name == "foreign_keys")
                .and_then(|(_, value)| value.as_deref()),
            Some("OFF")
        );
    }

    #[test]
    /// Verify rejection of unsupported connection URL schemes and options.
    fn rejects_unsupported_schemes_and_options() {
        assert!(TursoConnectOptions::from_str("sqlite://data.db").is_err());
        assert!(TursoConnectOptions::from_str("turso://data.db?mode=bad").is_err());
        assert!(TursoConnectOptions::from_str("turso://data.db?unknown=true").is_err());
        assert!(TursoConnectOptions::from_str("turso://data.db?experimental=bad").is_err());
        assert!(
            TursoConnectOptions::from_str("turso://data.db?encryption_hexkey=not-hex").is_err()
        );
    }

    #[test]
    /// Verify round-trip handling through the standard `SQLx` URL hooks.
    fn implements_sqlx_connect_options_url_hooks() -> sqlx_core::Result<()> {
        let url = Url::parse("turso://data.db?mode=ro&cache=shared").map_err(Error::config)?;
        let options = <TursoConnectOptions as ConnectOptions>::from_url(&url)?;

        assert_eq!(options.get_filename(), Some(Path::new("data.db")));
        assert!(options.is_read_only());
        assert!(options.get_shared_cache());
        assert_eq!(
            options.to_url_lossy().as_str(),
            "turso://data.db?mode=ro&cache=shared"
        );

        Ok(())
    }

    #[test]
    /// Verify parsing of encryption, MVCC and experimental options.
    fn parses_encryption_mvcc_and_experimental_options() -> sqlx_core::Result<()> {
        let options = TursoConnectOptions::from_str(
            "turso://data.db?encryption_cipher=aegis256&encryption_hexkey=b1bb&journal_mode=mvcc&experimental=attach,index_method,views",
        )?;

        let encryption = options
            .encryption()
            .ok_or_else(|| Error::Protocol("expected encryption options".to_owned()))?;
        assert_eq!(encryption.cipher(), "aegis256");
        assert_eq!(encryption.hexkey(), "b1bb");
        assert!(options.get_mvcc());
        assert!(
            options
                .experimental_features()
                .is_enabled(TursoExperimentalFeature::Attach)
        );
        assert!(
            options
                .experimental_features()
                .is_enabled(TursoExperimentalFeature::IndexMethod)
        );
        assert!(
            options
                .experimental_features()
                .is_enabled(TursoExperimentalFeature::MaterializedViews)
        );

        Ok(())
    }

    #[test]
    /// Verify that sync configuration parsing needs no native connection.
    fn parses_sync_options_without_connecting() -> sqlx_core::Result<()> {
        let options = TursoConnectOptions::from_str(
            "turso://local.db?sync_remote_url=https%3A%2F%2Fexample.turso.io&sync_auth_token=secret&sync_client_name=sqlx-turso&sync_long_poll_timeout_ms=250&sync_bootstrap_if_empty=false",
        )?;

        let sync = options
            .sync_options()
            .ok_or_else(|| Error::Protocol("expected sync options".to_owned()))?;
        assert_eq!(sync.remote_url(), "https://example.turso.io");
        assert_eq!(sync.auth_token(), Some("secret"));
        assert_eq!(sync.client_name(), Some("sqlx-turso"));
        assert_eq!(sync.long_poll_timeout(), Some(Duration::from_millis(250)));
        assert!(!sync.bootstrap_if_empty());

        Ok(())
    }

    #[tokio::test]
    /// Verify runtime connection to an in-memory database.
    async fn connect_opens_memory_database() -> sqlx_core::Result<()> {
        let options = TursoConnectOptions::from_str("turso::memory:")?;
        let mut connection = options.connect().await?;

        connection.ping().await?;
        assert!(connection.options().is_in_memory());

        Ok(())
    }

    #[tokio::test]
    /// Verify file creation when explicitly enabled by configuration.
    async fn connect_opens_file_database_with_create_if_missing() -> sqlx_core::Result<()> {
        let path =
            std::env::temp_dir().join(format!("sqlx-turso-connect-{}.db", std::process::id()));
        let _ = std::fs::remove_file(&path);
        let url = format!("turso://{}?mode=rwc", path.display());
        let options = TursoConnectOptions::from_str(&url)?;
        let mut connection = options.connect().await?;

        connection.ping().await?;
        assert_eq!(connection.options().get_filename(), Some(path.as_path()));
        assert!(path.exists());

        drop(connection);
        let _ = std::fs::remove_file(&path);

        Ok(())
    }

    #[tokio::test]
    /// Verify a missing database is refused in local read-write mode.
    async fn read_write_file_mode_rejects_missing_database() -> sqlx_core::Result<()> {
        let path =
            std::env::temp_dir().join(format!("sqlx-turso-missing-{}.db", std::process::id()));
        let _ = std::fs::remove_file(&path);

        let options = TursoConnectOptions::new().filename(&path);
        let Err(error) = options.connect().await else {
            return Err(Error::Protocol("missing database was opened".to_owned()));
        };

        assert!(matches!(
            error,
            Error::Io(ref io_error) if io_error.kind() == std::io::ErrorKind::NotFound
        ));

        Ok(())
    }

    #[cfg(feature = "sync")]
    #[tokio::test]
    /// Verify a missing replica file is refused in sync read-write mode.
    async fn sync_read_write_file_mode_rejects_missing_database() -> sqlx_core::Result<()> {
        let path =
            std::env::temp_dir().join(format!("sqlx-turso-sync-missing-{}.db", std::process::id()));
        let _ = std::fs::remove_file(&path);

        let options = TursoConnectOptions::new()
            .filename(&path)
            .with_sync_options(
                super::TursoSyncOptions::new("http://127.0.0.1:9").with_bootstrap_if_empty(false),
            );
        let Err(error) = options.connect().await else {
            return Err(Error::Protocol(
                "missing sync database was opened".to_owned(),
            ));
        };

        assert!(matches!(
            error,
            Error::Io(ref io_error) if io_error.kind() == std::io::ErrorKind::NotFound
        ));

        Ok(())
    }

    #[tokio::test]
    /// Verify that private memory caches do not expose each other's rows.
    async fn private_memory_cache_uses_distinct_databases() -> sqlx_core::Result<()> {
        let options = TursoConnectOptions::new()
            .in_memory(true)
            .shared_cache(false);
        let mut first = options.connect().await?;
        let mut second = options.connect().await?;

        first
            .execute("CREATE TABLE private_cache_test (id INTEGER PRIMARY KEY)")
            .await?;

        let Err(error) = second
            .execute("INSERT INTO private_cache_test (id) VALUES (1)")
            .await
        else {
            return Err(Error::Protocol(
                "private in-memory databases shared state".to_owned(),
            ));
        };
        assert!(error.to_string().contains("private_cache_test"));

        Ok(())
    }

    #[tokio::test]
    /// Verify that a read-only connection can fetch rows and refuses writes.
    async fn read_only_connection_reads_and_rejects_writes() -> sqlx_core::Result<()> {
        let path =
            std::env::temp_dir().join(format!("sqlx-turso-read-only-{}.db", std::process::id()));
        let _ = std::fs::remove_file(&path);

        let mut writable = TursoConnectOptions::new()
            .filename(&path)
            .create_if_missing(true)
            .connect()
            .await?;
        writable
            .execute("CREATE TABLE test (value TEXT); INSERT INTO test VALUES ('visible')")
            .await?;
        drop(writable);

        let mut read_only = TursoConnectOptions::new()
            .filename(&path)
            .read_only(true)
            .connect()
            .await?;
        let value: (String,) = sqlx_core::query_as::query_as("SELECT value FROM test")
            .fetch_one(&mut read_only)
            .await?;
        assert_eq!(value.0, "visible");
        let Err(write_error) = read_only
            .execute("INSERT INTO test VALUES ('forbidden')")
            .await
        else {
            return Err(Error::Protocol("read-only write succeeded".to_owned()));
        };
        assert!(write_error.as_database_error().is_some());

        drop(read_only);
        let _ = std::fs::remove_file(&path);

        Ok(())
    }

    #[test]
    /// Verify redaction of credentials and encryption keys in diagnostics.
    fn debug_output_redacts_credentials_and_encryption_keys() -> sqlx_core::Result<()> {
        let token = "test-auth-token-that-must-not-leak";
        let url_user = "embedded-user-that-must-not-leak";
        let url_password = "embedded-password-that-must-not-leak";
        let url_query = "embedded-query-token-that-must-not-leak";
        let key = "b1bbfda4f589dc9daaf004fe21111e00dc00c98237102f5c7002a5669fc76327";
        let options = TursoConnectOptions::new()
            .with_sync_options(
                super::TursoSyncOptions::new(format!(
                    "https://{url_user}:{url_password}@example.turso.io?authToken={url_query}"
                ))
                .with_auth_token(token),
            )
            .encryption_options(TursoEncryptionOptions::new("aegis256", key)?);

        let debug = format!("{options:?}");
        assert!(!debug.contains(token));
        assert!(!debug.contains(url_user));
        assert!(!debug.contains(url_password));
        assert!(!debug.contains(url_query));
        assert!(!debug.contains(key));
        assert!(debug.contains("<redacted>"));

        Ok(())
    }

    #[cfg(not(feature = "sync"))]
    #[tokio::test]
    /// Verify that sync configuration cannot silently connect when the feature is absent.
    async fn connect_rejects_sync_without_feature() -> sqlx_core::Result<()> {
        let options = TursoConnectOptions::new()
            .with_sync_options(super::TursoSyncOptions::new("https://example.turso.io"));
        let error = match options.connect().await {
            Err(error) => error,
            Ok(_) => {
                return Err(Error::Protocol(
                    "sync connection succeeded without the sync feature".to_owned(),
                ));
            }
        };

        assert!(
            error
                .to_string()
                .contains("Turso sync connections require the `sync` feature")
        );

        Ok(())
    }

    #[tokio::test]
    /// Verify encryption settings reach the native connection configuration.
    async fn connect_maps_encryption_options() -> sqlx_core::Result<()> {
        let path =
            std::env::temp_dir().join(format!("sqlx-turso-encrypted-{}.db", std::process::id()));
        let _ = std::fs::remove_file(&path);

        let options = TursoConnectOptions::new()
            .filename(&path)
            .create_if_missing(true)
            .encryption_options(TursoEncryptionOptions::new(
                "aegis256",
                "b1bbfda4f589dc9daaf004fe21111e00dc00c98237102f5c7002a5669fc76327",
            )?);
        let connection = options.connect().await?;

        connection
            .raw()
            .execute("CREATE TABLE test (value TEXT)", ())
            .await
            .map_err(Error::config)?;
        connection
            .raw()
            .execute("INSERT INTO test (value) VALUES ('secret_data')", ())
            .await
            .map_err(Error::config)?;
        let mut rows = connection
            .raw()
            .query("PRAGMA wal_checkpoint(TRUNCATE)", ())
            .await
            .map_err(Error::config)?;
        while rows.next().await.map_err(Error::config)?.is_some() {}

        drop(connection);

        let content = std::fs::read(&path).map_err(Error::config)?;
        assert!(!content.windows(11).any(|window| window == b"secret_data"));

        let _ = std::fs::remove_file(&path);

        Ok(())
    }

    #[tokio::test]
    /// Verify that native initialization honors MVCC and experimental settings.
    async fn connect_applies_mvcc_and_experimental_options() -> sqlx_core::Result<()> {
        let path = std::env::temp_dir().join(format!("sqlx-turso-mvcc-{}.db", std::process::id()));
        let _ = std::fs::remove_file(&path);

        let options = TursoConnectOptions::new()
            .filename(&path)
            .create_if_missing(true)
            .mvcc(true)
            .experimental_feature(TursoExperimentalFeature::Attach, true)
            .experimental_feature(TursoExperimentalFeature::IndexMethod, true);
        let connection = options.connect().await?;

        connection
            .raw()
            .execute("CREATE TABLE test (id INTEGER PRIMARY KEY)", ())
            .await
            .map_err(Error::config)?;

        drop(connection);
        let _ = std::fs::remove_file(&path);

        Ok(())
    }
}
