//! One-shot C completion with an explicit foreign ownership/threading contract.
use std::ffi::c_void;

/// Opaque callback context whose constructor establishes cross-thread validity.
struct TransferredContext(*mut c_void);

// SAFETY: only ForeignCompletion::new can construct this private value. Its
// caller guarantees that the context is valid on the completion thread until
// callback return. No Rust access to its pointee is exposed. This does not make
// arbitrary pointers Send, nor does it make the foreign context Sync or owned.
unsafe impl Send for TransferredContext {}

/// Nonzero C status codes used when completion carries no payload.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum ForeignFailure {
    /// Work failed without producing a success value.
    Failed = 3,
    /// Cancellation won the consumer's completion arbitration.
    Cancelled = 4,
    /// The consumer could not admit work within its configured capacity.
    Saturated = 5,
}

/// One completion authority.
///
/// A successful outcome always has a borrowed payload;
/// a failed outcome never carries a payload. Fields are private and completing
/// consumes the value. Rejected admission drops it without invoking the callback.
///
/// ```compile_fail
/// use native_async_runtime::foreign::ForeignCompletion;
/// fn wrong(completion: ForeignCompletion<u64>) {
///     completion.complete(Ok(1));
///     completion.complete(Ok(2)); // authority was consumed
/// }
/// ```
/// ```compile_fail
/// use native_async_runtime::foreign::ForeignCompletion;
/// fn wrong(completion: ForeignCompletion<u64>) {
///     completion.complete(Err(0)); // success cannot be an error status
/// }
/// ```
#[must_use = "complete accepted work; discard only on rejected admission"]
pub struct ForeignCompletion<T> {
    /// Native receiver invoked once with either a borrowed success value or null failure payload.
    callback: unsafe extern "C" fn(*mut c_void, u32, *const T),
    /// Opaque receiver context whose lifetime and completion-thread validity were established at construction.
    context: TransferredContext,
}

impl<T> ForeignCompletion<T> {
    /// Transfer callback authority at the audited FFI boundary.
    ///
    /// # Safety
    /// `context` must remain valid until callback return (or rejected admission),
    /// including when callback execution precedes submission return. It must be
    /// usable on the receiving native thread. `callback` must accept status 0
    /// with a valid borrowed T, or `ForeignFailure` with a null payload, and must
    /// neither retain that payload nor unwind. T's layout must match the foreign
    /// declaration. The callback must return promptly without waiting for another
    /// workflow. No thread-affine JavaScript values may be accessed here.
    ///
    /// # Parameters
    /// - `callback`: Native receiver invoked once with either a borrowed success value or null failure payload.
    pub unsafe fn new(
        context: *mut c_void,
        callback: unsafe extern "C" fn(*mut c_void, u32, *const T),
    ) -> Self {
        Self {
            callback,
            context: TransferredContext(context),
        }
    }

    /// Consume callback authority and synchronously report one terminal outcome.
    ///
    /// A success value lives only through callback return and is dropped here;
    /// the foreign receiver must copy anything it needs to retain.
    pub fn complete(self, outcome: Result<T, ForeignFailure>) {
        // SAFETY: constructor established the foreign callback contract. A local
        // success payload is alive through callback return; failures carry null.
        match outcome {
            Ok(value) => unsafe { (self.callback)(self.context.0, 0, &raw const value) },
            Err(error) => unsafe {
                (self.callback)(self.context.0, error as u32, std::ptr::null());
            },
        }
    }
}

#[cfg(test)]
/// One-shot completion status/payload and rejected-admission callback contracts.
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU32, Ordering};

    /// Verify the status/payload pairing and count callback delivery in caller storage.
    unsafe extern "C" fn receive(context: *mut c_void, status: u32, value: *const u64) {
        let calls = unsafe { &*context.cast::<AtomicU32>() };
        if status == 0 {
            assert_eq!(unsafe { *value }, 42);
        } else {
            assert_eq!(status, ForeignFailure::Cancelled as u32);
            assert!(value.is_null());
        }
        calls.fetch_add(1, Ordering::Release);
    }

    #[test]
    /// Check success, failure, and rejection use the one-shot callback contract.
    fn typed_outcomes_cross_the_callback_boundary_once() {
        let mut calls = AtomicU32::new(0);
        let pointer = (&raw mut calls).cast();
        // Context stays alive, is thread-safe, and the callback consumes its data.
        unsafe { ForeignCompletion::new(pointer, receive) }.complete(Ok(42));
        unsafe { ForeignCompletion::new(pointer, receive) }
            .complete(Err(ForeignFailure::Cancelled));
        assert_eq!(calls.load(Ordering::Acquire), 2);
        {
            let _rejected = unsafe { ForeignCompletion::new(pointer, receive) };
        }
        assert_eq!(calls.load(Ordering::Acquire), 2); // rejection invokes nothing
    }
}
