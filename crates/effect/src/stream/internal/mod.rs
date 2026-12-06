//! Private stream buffering mechanics.

/// Buffered stream readers and their producer wake protocol.
mod buffer;

pub use buffer::StreamBufferOptions;
pub use buffer::{buffered, merged};
