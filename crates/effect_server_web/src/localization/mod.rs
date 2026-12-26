//! Bounded typed catalogues, request-pinned generations and scoped reload/preferences.
//!
//! Named templates are validated against message contracts before publication.
//! Requests retain one immutable generation, and failed refreshes preserve the
//! last good one. UI language and formatting culture are explicitly separate.

mod catalog;
mod message;
mod preferences;
mod reload;

pub use catalog::{
    Catalog, CatalogDefinition, CatalogLimits, CatalogResource, Contract, CultureId, CultureSet,
    MissingMessage, flatten_json_catalog, negotiate_accept_language,
};
pub use message::{
    ArgumentList, ArgumentValue, BoundMessage, Message, MessageContract, NamedArgument, Template,
};
pub use preferences::{
    LocalePreferences, PreferenceError, PreferenceJob, PreferencePolicy, PreferenceShutdown,
    PreferenceStatus, PreferenceSubmission, PreparedLocalePreferences,
};
pub use reload::{
    CatalogRuntime, CatalogSelection, CatalogStatus, IntoLocalization, Localization,
    LocalizationRuntimeMemory, PinnedCatalog, PreparedCatalogGenerations,
};

/// Protected localization error categories, excluding resource contents and user values.
#[derive(Clone, Debug, PartialEq, Eq)]
#[must_use]
pub enum LocalizationError {
    /// Malformed culture/catalogue/message/selection configuration.
    Definition(
        /// Diagnostic describing the invalid localization definition.
        String,
    ),
    /// Caller-selected encoded byte/depth/key/value limit exceeded.
    Limit(
        /// Diagnostic identifying the exceeded localization limit.
        String,
    ),
    /// Duplicate or ambiguous flattened resource key.
    Key(
        /// Invalid catalog key or its diagnostic.
        String,
    ),
    /// Resource syntax rejected; text/source details stay application-owned.
    Resource(
        /// Diagnostic describing the invalid translation resource.
        String,
    ),
    /// Malformed template or contract mismatch for a named key.
    Template(
        /// Diagnostic describing the invalid message template.
        String,
    ),
    /// Selected missing-message policy rejects this absent key.
    Missing(
        /// Identity of the missing translation entry.
        String,
    ),
    /// Owned reload/preference worker could not obtain its core resource.
    Admission,
    /// The selected catalogue, resource or message workspace refused admission or output.
    Memory(
        /// Prepared memory or ownership refusal.
        effect::memory::MemoryError,
    ),
    /// A resource loader failed; identity is safe but provider details are not public.
    Load(
        /// Diagnostic from loading the translation resource.
        String,
    ),
    /// Catalogue generation counter exhausted; old generation remains retained.
    GenerationOverflow,
}
impl std::fmt::Display for LocalizationError {
    /// Render only the selected safe error category and resource/key identity.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Definition(name) => write!(f, "invalid localization definition: {name}"),
            Self::Limit(name) => write!(f, "catalogue limit: {name}"),
            Self::Key(name) => write!(f, "invalid catalogue key: {name}"),
            Self::Resource(name) => write!(f, "invalid catalogue resource: {name}"),
            Self::Template(name) => write!(f, "invalid message template: {name}"),
            Self::Missing(name) => write!(f, "missing message: {name}"),
            Self::Admission => f.write_str("localization admission failed"),
            Self::Memory(error) => error.fmt(f),
            Self::Load(name) => write!(f, "catalogue load failed: {name}"),
            Self::GenerationOverflow => f.write_str("catalogue generation exhausted"),
        }
    }
}
impl std::error::Error for LocalizationError {}
