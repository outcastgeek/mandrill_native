//! Private persistence storage and delivery machinery.

/// Per-key cache coordination and shared fetch ownership.
pub mod cache_gate;
/// In-process key-value record storage and revision tracking.
pub mod memory_store;
/// Queue delivery ownership and acknowledgement transitions.
pub mod queue_delivery;
/// Rate-limit state and token-window accounting.
pub mod rate_limit;
