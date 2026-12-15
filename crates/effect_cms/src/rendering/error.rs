//! The rendering owner's typed failure set.
//!
//! The registry's lookup failure, the SEO owner's failure and the consumer's page
//! validator failure keep distinct identities; none is flattened into a message.

use std::error::Error;
use std::fmt;

use crate::definitions::UnknownResourceKind;
use crate::queries::QueryError;
use crate::seo::SEOError;

/// Typed pagination parameter validation errors.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum PaginationError {
    /// Requested page size was zero or negative.
    NonPositivePageSize {
        /// Supplied page size.
        page_size: i64,
    },
    /// Supplied total item count was negative.
    NegativeTotal {
        /// Supplied total item count.
        total: i64,
    },
    /// Supplied item offset was negative.
    NegativeOffset {
        /// Supplied offset.
        offset: i64,
    },
    /// Requested 1-based page number was outside `1..=total_pages`.
    PageOutOfRange {
        /// Requested page number.
        page: i64,
        /// Valid total page count.
        total_pages: i64,
    },
    /// Pagination arithmetic overflowed representable signed integer bounds.
    Overflow,
}

impl fmt::Display for PaginationError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NonPositivePageSize { page_size } => {
                write!(formatter, "page_size must be positive, got {page_size}")
            }
            Self::NegativeTotal { total } => {
                write!(formatter, "total must be non-negative, got {total}")
            }
            Self::NegativeOffset { offset } => {
                write!(formatter, "offset must be non-negative, got {offset}")
            }
            Self::PageOutOfRange { page, total_pages } => {
                write!(
                    formatter,
                    "page {page} is outside valid range 1..={total_pages}"
                )
            }
            Self::Overflow => formatter.write_str("pagination arithmetic overflow"),
        }
    }
}

impl Error for PaginationError {}

/// A list or detail page production failure.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum RenderingError<E> {
    /// The requested kind is not registered for rendering.
    Definition(
        /// Unknown resource kind returned during rendering.
        UnknownResourceKind,
    ),
    /// The SEO owner refused or could not produce the page value.
    Seo(
        /// Error from the SEO owner.
        SEOError<E>,
    ),
    /// Pagination parameters were invalid or out of range.
    Pagination(
        /// Pagination validation failure.
        PaginationError,
    ),
    /// List or detail query admission or filter normalization violated a configured limit.
    Query(
        /// Query admission or filter limit failure.
        QueryError,
    ),
    /// The consumer's page validator refused the page.
    Consumer(
        /// Original failure from the page validator.
        E,
    ),
}

impl<E> From<PaginationError> for RenderingError<E> {
    fn from(error: PaginationError) -> Self {
        Self::Pagination(error)
    }
}

impl<E> From<QueryError> for RenderingError<E> {
    fn from(error: QueryError) -> Self {
        Self::Query(error)
    }
}

impl<E: fmt::Display> fmt::Display for RenderingError<E> {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Definition(error) => fmt::Display::fmt(error, formatter),
            Self::Seo(error) => fmt::Display::fmt(error, formatter),
            Self::Pagination(error) => fmt::Display::fmt(error, formatter),
            Self::Query(error) => fmt::Display::fmt(error, formatter),
            Self::Consumer(error) => fmt::Display::fmt(error, formatter),
        }
    }
}

impl<E: Error + 'static> Error for RenderingError<E> {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::Definition(error) => Some(error),
            Self::Seo(error) => Some(error),
            Self::Pagination(error) => Some(error),
            Self::Query(error) => Some(error),
            Self::Consumer(error) => Some(error),
        }
    }
}
