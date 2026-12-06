//! Private transactional commit mechanics.

/// Optimistic read and write journals and domain commit state.
pub mod journal;
mod records;
/// Ordinary and prepared erased transactional value ownership.
pub mod value;
