//! Private execution and synchronization mechanics.

/// Ordered payload retirement and backing-storage release.
pub mod destruction;
/// Prepared notification registration and wake ownership.
pub mod notification;
/// Ordered cleanup outcome retention.
pub mod outcome;
/// Common trampoline execution and prepared root companions.
pub mod runtime;
/// Ordinary and reserved ownership at the runtime callback boundary.
pub mod runtime_storage;
/// Indexed waiter storage and cancellation-safe queue links.
pub mod waiting;
/// Ordinary and prepared bounded work queues.
pub mod work_list;
/// Typed workflow execution and explicit storage binding.
pub mod workflow;

/// Admission gating and closure notification.
pub mod gate;

/// Macro-body execution with explicit construction and scope ownership.
pub mod macro_future;

/// Native body adapter retaining an externally owned resource scope.
pub mod scoped_body;
