//! Media: shared asset records, consumer store contracts, stored content-media
//! values and surface query/state data.
//!
//! The media children are semantic owners:
//!
//! - [`assets`] owns media asset records and form input, list results, asset and
//!   attachment store contracts, attachment preparation options, normalization and
//!   the default media resource definition;
//! - [`contentmedia`] owns the stored content-media item/video values and their
//!   JSON and attachment-derived transformations;
//! - [`surface`] owns the media query and surface request/state values;
//! - [`attachmentflow`] owns the store-backed attachment preview, listing,
//!   current-input selection, ordered owner replacement and derived mutation media
//!   state over supplied asset and attachment capabilities.
//!
//! # Consumer-owned persistence
//!
//! Every asset and attachment store is a consumer-supplied capability. The CMS
//! declares the typed contracts and invokes them through lazy effects; it owns no
//! media table, SQL statement, schema, migration, pool, connection, backend or
//! storage lifecycle. Consumer stores perform all reads and writes.
//!
//! # Scope
//!
//! The children implement the media foundation, management and fragment workflows,
//! source presentation and consumer-backed demo seeding. Presentation owns `effect_html`
//! + `@ui-sdk/web` markup; the composition module itself produces no HTML and opens no store.

/// Media assets: asset/form/list values, consumer store contracts, preparation
/// options, normalization and the default media resource declaration.
///
pub mod assets;
/// Attachment replacement: store-backed preview, listing, current-input selection,
/// ordered owner replacement and derived mutation media state.
///
pub mod attachmentflow;
/// Stored content-media values and pure transformations.
pub mod contentmedia;
/// Media management: route names, list/form pages, command bindings and delete.
pub mod management;
/// Media runtime: the store-backed runtime, request/query resolvers and picker.
pub mod runtime;
/// Media surface query and state values shared by media workflows.
pub mod surface;

/// Deterministic media plans seeded through consumer-owned stores.
pub mod demo;
/// Media presentation: picker/dashboard/component contracts, labels and view props.
pub mod presentation;

/// Media fragment flows over supplied consumer capabilities and native replies.
pub mod flows;

/// Typed configuration, pagination, identity, clock, status, and overflow errors for media workflows.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum MediaError {
    /// A configured or requested page size or limit was not strictly positive (`<= 0`).
    InvalidPageSize(
        /// The rejected non-positive page size value.
        i64,
    ),
    /// A requested page number was unparseable or not strictly positive (`<= 0`).
    InvalidPage(
        /// The rejected raw page parameter text.
        String,
    ),
    /// A query offset was negative (`< 0`).
    NegativeOffset(
        /// The rejected negative offset value.
        i64,
    ),
    /// Pagination state was inconsistent or violated a positivity/non-negativity invariant.
    InvalidPagination(
        /// Static description of the violated pagination invariant.
        &'static str,
    ),
    /// A required identity generator was absent or produced a blank identity.
    MissingIdGenerator,
    /// A required Unix timestamp source was absent or produced a non-positive timestamp.
    MissingClock,
    /// An integer conversion or arithmetic operation overflowed its target range.
    Overflow(
        /// Static label identifying the overflowing value.
        &'static str,
    ),
    /// An HTTP status code was invalid or forbidden for a body-bearing reply.
    InvalidStatus(
        /// The rejected HTTP status code.
        u16,
    ),
    /// A request or media capture failed to reserve or retain prepared memory.
    Memory(
        /// The underlying memory admission failure.
        effect::memory::MemoryError,
    ),
}

impl std::fmt::Display for MediaError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::InvalidPageSize(value) => {
                write!(formatter, "media page size must be positive, got {value}")
            }
            Self::InvalidPage(value) => {
                write!(
                    formatter,
                    "media page must be a positive integer, got {value:?}"
                )
            }
            Self::NegativeOffset(value) => {
                write!(
                    formatter,
                    "media query offset must be non-negative, got {value}"
                )
            }
            Self::InvalidPagination(reason) => {
                write!(formatter, "invalid media pagination: {reason}")
            }
            Self::MissingIdGenerator => {
                formatter.write_str("media identity generator is missing or returned a blank id")
            }
            Self::MissingClock => formatter
                .write_str("media clock source is missing or returned a non-positive timestamp"),
            Self::Overflow(field) => write!(formatter, "integer overflow computing {field}"),
            Self::InvalidStatus(status) => {
                write!(formatter, "invalid body-bearing HTTP status code {status}")
            }
            Self::Memory(error) => write!(formatter, "media memory admission failed: {error}"),
        }
    }
}

impl std::error::Error for MediaError {}

impl From<effect::memory::MemoryError> for MediaError {
    fn from(error: effect::memory::MemoryError) -> Self {
        Self::Memory(error)
    }
}

impl From<crate::rendering::PaginationError> for MediaError {
    fn from(error: crate::rendering::PaginationError) -> Self {
        match error {
            crate::rendering::PaginationError::NonPositivePageSize { page_size } => {
                Self::InvalidPageSize(page_size)
            }
            crate::rendering::PaginationError::NegativeTotal { .. } => {
                Self::InvalidPagination("total count cannot be negative")
            }
            crate::rendering::PaginationError::NegativeOffset { offset } => {
                Self::NegativeOffset(offset)
            }
            crate::rendering::PaginationError::PageOutOfRange { page, .. } => {
                Self::InvalidPage(page.to_string())
            }
            crate::rendering::PaginationError::Overflow => Self::Overflow("pagination"),
        }
    }
}

impl MediaError {
    /// Convert a media failure into an `effect_server::ServerError` for flow/controller error mappers.
    pub(crate) fn to_server_error(&self) -> effect_server::ServerError {
        match self {
            Self::Memory(memory) => effect_server::ServerError::Memory(*memory),
            Self::InvalidPageSize(_)
            | Self::InvalidPage(_)
            | Self::NegativeOffset(_)
            | Self::InvalidPagination(_)
            | Self::MissingIdGenerator
            | Self::MissingClock
            | Self::Overflow(_)
            | Self::InvalidStatus(_) => effect_server::ServerError::Invalid(self.to_string()),
        }
    }
}
