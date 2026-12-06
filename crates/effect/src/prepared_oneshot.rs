//! One startup-provisioned, single-use channel with physical listener backing.

use crate::internal::destruction::MetadataLock;
use crate::memory::{
    Bytes, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotPool, prepared_notification,
};
use std::future::Future;
use std::pin::Pin;
use std::task::{Context, Poll};

/// Channel payload and endpoint liveness serialized under the metadata gate.
struct Value<T> {
    /// Delivered value available for one receiver transfer.
    payload: Option<T>,
    /// Whether the unique sending authority still exists.
    sender_alive: bool,
    /// Whether the unique receiving authority still exists.
    receiver_alive: bool,
}
/// Shared physical channel state and its single prepared receiver notification.
struct State<T> {
    /// Serializes payload transfer and endpoint shutdown.
    value: MetadataLock<Value<T>>,
    /// Wakes the receiver after delivery or sender retirement.
    changed: prepared_notification::Event,
}
/// Unique sending authority for one prepared channel.
pub struct PreparedSender<T: Send + 'static> {
    /// Shared physical channel state retained by the sending endpoint.
    state: SharedSlot<'static, State<T>>,
}
/// Unique receiver and its pre-admitted physical listener.
pub struct PreparedReceiver<T: Send + 'static> {
    /// Receiver notification cell admitted together with the channel.
    listener: prepared_notification::Registration,
    /// Shared channel state retained until the receiving endpoint retires.
    state: SharedSlot<'static, State<T>>,
}
// The receiver owns handles to stable storage and never structurally pins T.
impl<T: Send + 'static> Unpin for PreparedReceiver<T> {}
/// The channel's sender was dropped before delivering a value.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct PreparedOneshotClosed;
/// Startup-owned finite pool of single-use channels.
pub struct PreparedOneshotPool<T: Send + 'static> {
    /// Fixed channel controls reused after both endpoint owners retire.
    states: SlotPool<'static, State<T>>,
}
impl<T: Send + 'static> PreparedOneshotPool<T> {
    /// Layout bytes for all channel and listener pools; allocator headers and
    /// padding are separately charged by the selected memory region.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the channel and listener pool
    /// sizes cannot be represented.
    pub fn storage_bytes(capacity: usize) -> Result<Bytes, MemoryError> {
        SlotPool::<State<T>>::storage_bytes(capacity)?
            .checked_add(prepared_notification::Event::storage_bytes(1)?.checked_mul(capacity)?)
    }
    /// Prepare every channel control and its listener pool before execution.
    ///
    /// # Errors
    /// Returns a layout, regional allocation, or notification preparation error
    /// if the selected channel and listener capacity cannot be prepared.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: usize,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes(capacity)?;
        let states = memory.slots(region, capacity, |_| {
            Ok(State {
                value: MetadataLock::new(Value {
                    payload: None,
                    sender_alive: false,
                    receiver_alive: false,
                }),
                changed: prepared_notification::Event::prepare(memory, region, 1)?,
            })
        })?;
        Ok(Self { states })
    }
    /// Retain the prepared pool without allocating a control block.
    ///
    /// # Errors
    /// Returns the owner-retention error if the channel pool cannot be shared.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            states: self.states.try_clone()?,
        })
    }
    /// Admit one channel. The physical slot returns only after both endpoints retire.
    ///
    /// # Errors
    /// Returns a slot-checkout, listener-reservation, or owner-retention error
    /// if both endpoints cannot be admitted.
    pub fn try_channel(&self) -> Result<(PreparedSender<T>, PreparedReceiver<T>), MemoryError> {
        let lease = self.states.checkout()?;
        let listener = lease.changed.listen()?;
        let previous = {
            let mut state = lease.value.lock();
            state.payload.take()
        };
        drop(previous);
        {
            let mut state = lease.value.lock();
            state.sender_alive = true;
            state.receiver_alive = true;
        }
        let state = lease.share();
        let receiver = match state.try_clone() {
            Ok(receiver) => receiver,
            Err(error) => {
                let mut failures = crate::defect::CleanupUnwinds::new();
                failures.capture(|| drop(listener));
                failures.capture(|| drop(state));
                failures.finish();
                return Err(error);
            }
        };
        Ok((
            PreparedSender { state },
            PreparedReceiver {
                listener,
                state: receiver,
            },
        ))
    }
}
/// Pool layout bytes for one channel, excluding partition allocator headers and padding.
///
/// # Errors
/// Returns a layout or arithmetic error if one channel and its listener
/// storage cannot be represented.
pub fn prepared_oneshot_storage_bytes<T: Send + 'static>() -> Result<Bytes, MemoryError> {
    PreparedOneshotPool::<T>::storage_bytes(1)
}
/// Prepare one single-use channel and its receiver's actual listener at startup.
///
/// # Errors
/// Returns a preparation, slot-checkout, listener-reservation, or
/// owner-retention error if the channel endpoints cannot be admitted.
pub fn prepared_oneshot<T: Send + 'static>(
    memory: &PreparedMemory<'static>,
    region: RegionId,
) -> Result<(PreparedSender<T>, PreparedReceiver<T>), MemoryError> {
    PreparedOneshotPool::<T>::prepare(memory, region, 1)?.try_channel()
}
impl<T: Send + 'static> PreparedSender<T> {
    /// Deliver the value once, or return it if the receiver has retired.
    ///
    /// # Errors
    /// Returns the original value if the receiver has retired or the channel
    /// already contains a value.
    pub fn send(self, value: T) -> Result<(), T> {
        self.send_if(value, |_| true)
    }

    /// Test eligibility at the channel's publication gate. If the receiver
    /// has retired or `eligible` rejects the value, return it to the sender.
    /// The predicate must not enter or retire this channel.
    ///
    /// # Errors
    /// Returns the original value if the receiver has retired, the channel
    /// already contains a value, or the eligibility predicate rejects it.
    pub fn send_if(self, value: T, eligible: impl FnOnce(&T) -> bool) -> Result<(), T> {
        let mut state = self.state.value.lock();
        let receiver_alive = state.receiver_alive;
        let result = if receiver_alive && state.payload.is_none() && eligible(&value) {
            state.payload = Some(value);
            Ok(())
        } else {
            Err(value)
        };
        state.sender_alive = false;
        drop(state);
        if receiver_alive {
            self.state.changed.notify_all();
        }
        result
    }
}
impl<T: Send + 'static> Drop for PreparedSender<T> {
    fn drop(&mut self) {
        let mut state = self.state.value.lock();
        let changed = state.sender_alive;
        state.sender_alive = false;
        drop(state);
        if changed {
            self.state.changed.notify_all();
        }
    }
}
impl<T: Send + 'static> Future for PreparedReceiver<T> {
    type Output = Result<T, PreparedOneshotClosed>;
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let this = self.as_ref().get_ref();
        let _notification = this.listener.poll(cx);
        let mut state = this.state.value.lock();
        state.payload.take().map_or_else(
            || {
                if state.sender_alive {
                    Poll::Pending
                } else {
                    Poll::Ready(Err(PreparedOneshotClosed))
                }
            },
            |value| Poll::Ready(Ok(value)),
        )
    }
}
impl<T: Send + 'static> Drop for PreparedReceiver<T> {
    fn drop(&mut self) {
        let value = self.close();
        let mut failures = crate::defect::CleanupUnwinds::new();
        failures.capture(|| drop(value));
        failures.finish();
    }
}

impl<T: Send + 'static> PreparedReceiver<T> {
    /// Retire reception and take anything published before retirement. A
    /// concurrent sender either delivered this value or gets it back.
    #[must_use]
    pub fn retire(self) -> Option<T> {
        self.close()
    }

    fn close(&self) -> Option<T> {
        let mut state = self.state.value.lock();
        state.receiver_alive = false;
        state.payload.take()
    }
}

#[cfg(test)]
mod receiver_retirement_tests {
    use super::*;
    use crate::memory::{MemoryPlan, Partition};
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    #[test]
    fn prepared_receiver_payload_drop_preserves_existing_unwind() -> Result<(), MemoryError> {
        struct Payload {
            armed: Arc<AtomicBool>,
            drops: Arc<AtomicUsize>,
        }
        impl Drop for Payload {
            fn drop(&mut self) {
                self.drops.fetch_add(1, Ordering::Relaxed);
                if self.armed.load(Ordering::Relaxed) {
                    std::panic::resume_unwind(Box::new("payload"));
                }
            }
        }
        let region = RegionId(0);
        let bytes = Bytes::new(64 * 1024);
        let partitions = [Partition {
            id: region,
            capacity: bytes,
        }];
        let memory = MemoryPlan::new(bytes, &partitions)?
            .metadata(region)?
            .prepare()?;
        let pool = PreparedOneshotPool::prepare(&memory, region, 1)?;
        let (sender, receiver) = pool.try_channel()?;
        let armed = Arc::new(AtomicBool::new(false));
        let drops = Arc::new(AtomicUsize::new(0));
        // Arm only after successful delivery, so a setup refusal cannot drop
        // an armed panic payload before the regression's outer catch exists.
        assert!(
            sender
                .send(Payload {
                    armed: Arc::clone(&armed),
                    drops: Arc::clone(&drops),
                })
                .is_ok()
        );
        armed.store(true, Ordering::Relaxed);
        let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(move || {
            let _receiver = receiver;
            std::panic::resume_unwind(Box::new("primary"));
        }));
        assert_eq!(
            outcome
                .err()
                .and_then(|payload| payload.downcast::<&str>().ok())
                .as_deref(),
            Some(&"primary")
        );
        assert_eq!(drops.load(Ordering::Relaxed), 1);
        drop(pool.try_channel()?);
        Ok(())
    }
}
