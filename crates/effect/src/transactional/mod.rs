//! Atomic transactions and committed observations.
//!
//! [`Transaction`] describes reads and writes against one optimistic journal.
//! `atomically` validates its read set, commits all writes together, and
//! publishes changes only after commit. Expected failure abandons the journal;
//! conflict retry follows the caller's policy. A transactional `retry` waits
//! for an observed cell to change. This is process-local synchronization, not
//! a persistent database or a substitute for a workflow engine.

/// Private transactional commit mechanics.
mod internal;
/// Bounded FIFO snapshots in the existing optimistic journal.
mod prepared_queue;
/// Typed regional payloads in the ordinary transaction domain and commit protocol.
mod prepared_ref;
/// Typed transactional composition, retry, and commit.
mod transaction;
/// Transactional ordered chunks.
mod tx_chunk;
/// Transactional one-shot completion and waiting.
mod tx_deferred;
/// Transactional keyed values.
mod tx_hash_map;
/// Transactional set membership.
mod tx_hash_set;
/// Transactional priority ordering and dequeue.
mod tx_priority_queue;
/// Publish-subscribe delivery after transaction commit.
mod tx_pub_sub;
/// Transactional FIFO enqueue and dequeue.
mod tx_queue;
/// Scoped reentrant transaction ownership.
mod tx_reentrant_lock;
/// Versioned transactional references.
mod tx_ref;
/// Transactional permit accounting.
mod tx_semaphore;
/// Committed snapshots and subscriptions.
mod tx_subscription_ref;
/// Value ownership requirements for transactional cells.
mod tx_value;

pub use prepared_queue::{PreparedTxQueue, PreparedTxQueueCapacity, PreparedTxQueueStorage};
pub use prepared_ref::{PreparedTxRef, PreparedTxValue, PreparedTxValuePool};
pub(crate) use transaction::TxStep;
pub use transaction::{Transaction, TransactionError, TransactionPolicy};
pub use tx_chunk::TxChunk;
pub use tx_deferred::TxDeferred;
pub use tx_hash_map::TxHashMap;
pub use tx_hash_set::TxHashSet;
pub use tx_priority_queue::TxPriorityQueue;
pub use tx_pub_sub::{
    TxPubSub, TxPubSubError, TxPubSubOverflow, TxPubSubSubscription, TxPublishReceipt,
};
pub use tx_queue::TxQueue;
pub use tx_reentrant_lock::{TxExecutionId, TxLockError, TxReentrantLock};
pub use tx_ref::{
    HasTransactionDomain, PreparedTransactionCapacity, TransactionDomain, TransactionDomainError,
    TxRef,
};
pub use tx_semaphore::{TxSemaphore, TxSemaphoreError};
pub use tx_subscription_ref::{TxSubscription, TxSubscriptionError, TxSubscriptionRef};
pub use tx_value::TxValue;

#[doc(hidden)]
pub use transaction::{TransactionContext, TransactionFailure};
