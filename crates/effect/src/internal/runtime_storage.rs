//! System-or-reserved owners at the existing trampoline's storage boundary.
//! Prepared constructors consume checked physical reservations; none maps a
//! capacity error into Die or falls back to system storage.
use super::destruction::FlatDrop;
use super::runtime::Step;
use crate::memory::{FrameReservation, MemoryError, RuntimeFrame};
use std::alloc::{Allocator, Global, Layout};
use std::future::Future;
use std::pin::Pin;
use std::task::{Context, Poll};

/// Stored contextual transitions and restoration controls.
///
mod native_context;
/// Typed future reservations used by the prepared evaluator.
///
mod prepared_future;
pub use native_context::PreparedContextualDemand;
pub use native_context::{InlineRestore, InstrumentationReservation, TaggedStep};
pub use prepared_future::{FutureReservation, prepare_composed_future, prepare_future};

/// Typed one-shot handoff contract pairing owned callback state with its input and output.
pub trait Consume<A, B> {
    /// Consume the owned callback state with its input and produce the next result.
    fn consume(self, input: A) -> B;
}

/// Typed one-shot handoff that also receives its own emptied physical frame for O(1) reuse.
pub trait ConsumeWithFrame<A, B>: Sized + Send + 'static {
    /// Consume the owned callback state together with its emptied frame reservation.
    fn consume_with_frame(self, frame: FrameReservation<'static, Self>, input: A) -> B;
}

/// Reserved-only one-shot handoff used by generated native adapters. Its
/// storage and typed callback are paired at construction; there is no System
/// or heap fallback.
#[doc(hidden)]
pub struct ReservedOnce<A: 'static, B: 'static> {
    /// Physical backing retained for this operation.
    frame: RuntimeFrame,
    /// Typed callback paired with its retained payload.
    call: unsafe fn(RuntimeFrame, A) -> B,
}
/// Concrete callback payload paired with its typed invocation shim.
struct ReservedHandoff<T, A, B> {
    /// Owned value or retained view used by this state.
    value: T,
    /// Typed callback paired with its retained payload.
    call: fn(T, A) -> B,
}
impl<T, A, B> Consume<A, B> for ReservedHandoff<T, A, B> {
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, input: A) -> B {
        (self.call)(self.value, input)
    }
}
/// Uninitialized concrete backing for one reserved-only handoff.
#[doc(hidden)]
pub struct ReservedOnceReservation<T: Send + 'static, A: 'static, B: 'static> {
    /// Physical backing retained for this operation.
    frame: FrameReservation<'static, ReservedHandoff<T, A, B>>,
}
impl<T: Send + 'static, A: 'static, B: 'static> ReservedOnceReservation<T, A, B> {
    /// Initialize the reserved callback frame with its value and matching typed call function.
    pub fn initialize(self, value: T, call: fn(T, A) -> B) -> ReservedOnce<A, B> {
        ReservedOnce::from_prepared(self.frame, ReservedHandoff { value, call })
    }
}
impl<A: 'static, B: 'static> ReservedOnce<A, B> {
    /// Return the exact layout of the typed callback and owned handoff payload.
    #[must_use]
    pub const fn layout<T: Send + 'static>() -> std::alloc::Layout {
        std::alloc::Layout::new::<ReservedHandoff<T, A, B>>()
    }
    ///
    /// # Errors
    /// Returns a memory error if the selected frame pool cannot admit the concrete one-shot callback storage.
    pub fn reserve<T: Send + 'static>(
        frames: &crate::memory::FramePool<'static>,
    ) -> Result<ReservedOnceReservation<T, A, B>, crate::memory::MemoryError> {
        Ok(ReservedOnceReservation {
            frame: frames.reserve()?,
        })
    }
    /// Pair the concrete callback with its checked, never-pinned frame.
    fn from_prepared<T: Consume<A, B> + Send + 'static>(
        reservation: FrameReservation<'static, T>,
        value: T,
    ) -> Self {
        /// Invoke the concrete callback with the owned state paired with its frame.
        ///
        /// # Safety
        /// The frame must contain the exact initialized payload paired with this shim.
        unsafe fn invoke<A, B, T: Consume<A, B>>(mut frame: RuntimeFrame, input: A) -> B {
            // SAFETY: the constructor pairs this exact never-pinned T with the frame.
            let value = unsafe { frame.take::<T>() };
            let output = value.consume(input);
            drop(frame);
            output
        }
        Self {
            frame: reservation.erase(value),
            call: invoke::<A, B, T>,
        }
    }
    /// Consume the frame and invoke its paired one-shot callback.
    pub fn call(self, input: A) -> B {
        // SAFETY: the constructor pairs the callback with its exact frame.
        unsafe { (self.call)(self.frame, input) }
    }
}
impl<A, B, F: FnOnce(A) -> B> Consume<A, B> for F {
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, input: A) -> B {
        self(input)
    }
}

/// Typed enclosing payload proves its guard fits the same callback allocation.
/// Initially both fields are owned here; `call_with` leaves guard initialized in
/// that physical frame until the terminal owner completes or is abandoned.
pub struct Settlement<T, G> {
    /// Concrete operation to execute or retain through settlement.
    pub(crate) operation: T,
    /// Owner that keeps the protected state valid until this phase ends.
    pub(crate) guard: G,
}

/// Erased input builder that may receive a retained runtime frame.
type InputBuilder<'a, A> = &'a mut dyn FnMut(Option<RuntimeFrame>) -> Option<A>;
/// Erased invocation shim that can transfer its frame to the input builder.
type RetainedCall<A, B> = for<'a> unsafe fn(RuntimeFrame, InputBuilder<'a, A>) -> Option<B>;

/// Callback and its frame owner kept together until invocation.
struct Retained<F> {
    /// Callback retained until the enclosing operation invokes it.
    callback: F,
    /// Physical backing retained for this operation.
    frame: Option<RuntimeFrame>,
}
impl<F> Retained<F> {
    /// Invoke the selected callback with its retained state.
    fn invoke<A, B>(self, input: A) -> B
    where
        F: FnOnce(A) -> B,
    {
        let output = (self.callback)(input);
        drop(self.frame);
        output
    }
}

/// One-shot callback stored either on the ordinary heap or in an explicitly reserved runtime frame.
pub enum Once<A: 'static, B: 'static> {
    /// Ordinary system-allocated storage for this operation.
    System(
        #[doc = "Boxed callback whose drop is managed by the system drain."]
        FlatDrop<Box<dyn FnOnce(A) -> B + Send>>,
    ),
    /// Concrete runtime-frame storage paired with its matching typed invocation functions.
    Reserved {
        /// Exclusive frame initialized with the concrete callback payload.
        frame: RuntimeFrame,
        /// Typed shim for invocation with an already constructed input.
        call: unsafe fn(RuntimeFrame, A) -> B,
        /// Typed shim for building an input with ownership of the retained frame.
        retained_call: RetainedCall<A, B>,
        /// Whether invocation gives the backing frame to the input builder.
        yields: bool,
    },
}
impl<A: 'static, B: 'static> Once<A, B> {
    /// Store a callback in the ordinary one-shot representation.
    pub(crate) fn system(callback: impl FnOnce(A) -> B + Send + 'static) -> Self {
        Self::System(FlatDrop::new(Box::new(callback)))
    }
    /// Allocate and initialize an ordinary callback fallibly.
    pub(crate) fn try_system<F>(callback: F) -> Result<Self, MemoryError>
    where
        F: FnOnce(A) -> B + Send + 'static,
    {
        let allocation = Global
            .allocate(Layout::new::<F>())
            .map_err(|_| MemoryError::BackingAllocationFailed)?
            .cast::<F>();
        // SAFETY: Global supplied a unique allocation with F's layout (or the
        // aligned zero-sized pointer). After initialization Box owns it and
        // will use the same global allocator to release it.
        let callback = unsafe {
            allocation.as_ptr().write(callback);
            Box::from_raw(allocation.as_ptr())
        };
        Ok(Self::System(FlatDrop::new(callback)))
    }
    /// Construct the owner using explicitly admitted backing.
    pub(crate) fn prepared<T: Consume<A, B> + Send + 'static>(
        reservation: FrameReservation<'static, T>,
        value: T,
    ) -> Self {
        Self::prepare(reservation, value, false)
    }

    /// Construct a prepared callback that recycles its own emptied physical frame on invocation.
    pub(crate) fn prepared_recycling<T: ConsumeWithFrame<A, B>>(
        reservation: FrameReservation<'static, T>,
        value: T,
    ) -> Self {
        /// Extract `T`, reclaim its emptied frame without touching the pool, and invoke `consume_with_frame`.
        ///
        /// # Safety
        /// The frame must contain the exact initialized, never-pinned payload `T`.
        unsafe fn invoke<A, B, T: ConsumeWithFrame<A, B>>(mut frame: RuntimeFrame, input: A) -> B {
            // SAFETY: constructor paired this exact never-pinned T with the frame.
            let value = unsafe { frame.take::<T>() };
            // SAFETY: frame was just emptied via take::<T>(), never pinned, and validated for T.
            let recycled = unsafe { frame.into_empty_reservation::<T>() };
            value.consume_with_frame(recycled, input)
        }
        /// Build the input and invoke `consume_with_frame` while keeping the recycled frame.
        ///
        /// # Safety
        /// The frame must contain the exact initialized, never-pinned payload `T`.
        unsafe fn invoke_retained<A, B, T: ConsumeWithFrame<A, B>>(
            mut frame: RuntimeFrame,
            build: InputBuilder<'_, A>,
        ) -> Option<B> {
            // SAFETY: constructor paired this exact never-pinned T with the frame.
            let value = unsafe { frame.take::<T>() };
            // SAFETY: frame was just emptied via take::<T>(), never pinned, and validated for T.
            let recycled = unsafe { frame.into_empty_reservation::<T>() };
            let input = build(None)?;
            Some(value.consume_with_frame(recycled, input))
        }
        Self::Reserved {
            frame: reservation.erase(value),
            call: invoke::<A, B, T>,
            retained_call: invoke_retained::<A, B, T>,
            yields: false,
        }
    }

    /// Prepare a continuation that transfers its frame to the input builder.
    pub(crate) fn prepared_yielding<T: Consume<A, B> + Send + 'static>(
        reservation: FrameReservation<'static, T>,
        value: T,
    ) -> Self {
        Self::prepare(reservation, value, true)
    }

    /// Check whether the prepared callback transfers its frame to the input builder.
    pub(crate) const fn yields(&self) -> bool {
        matches!(self, Self::Reserved { yields: true, .. })
    }

    /// Prepare the backing needed by this operation before it starts.
    fn prepare<T: Consume<A, B> + Send + 'static>(
        reservation: FrameReservation<'static, T>,
        value: T,
        yields: bool,
    ) -> Self {
        /// Invoke the concrete callback after transferring the frame through the input builder.
        ///
        /// # Safety
        /// The frame must contain the exact initialized payload paired with this shim.
        unsafe fn invoke_retained<A, B, T: Consume<A, B>>(
            mut frame: RuntimeFrame,
            build: InputBuilder<'_, A>,
        ) -> Option<B> {
            // SAFETY: same paired, never-pinned callback T. The builder is called
            // synchronously once through a borrowed trait object (no heap box).
            // It transfers this empty physical frame into the terminal owner.
            let value = unsafe { frame.take::<T>() };
            let input = build(Some(frame))?;
            Some(value.consume(input))
        }
        let ReservedOnce { frame, call } = ReservedOnce::from_prepared(reservation, value);
        Self::Reserved {
            frame,
            call,
            retained_call: invoke_retained::<A, B, T>,
            yields,
        }
    }
    /// Pair the operation and settlement guard in one reserved frame.
    pub(crate) fn prepared_settlement<T: Consume<A, B> + Send + 'static, G: Send + 'static>(
        reservation: FrameReservation<'static, Settlement<T, G>>,
        value: Settlement<T, G>,
    ) -> Self {
        /// Invoke the concrete callback with the owned state paired with its frame.
        ///
        /// # Safety
        /// The frame must contain the exact initialized payload paired with this shim.
        unsafe fn invoke<A, B, T: Consume<A, B>, G>(mut frame: RuntimeFrame, input: A) -> B {
            // SAFETY: paired constructor's exact, never-pinned enclosing type.
            let Settlement { operation, guard } = unsafe { frame.take::<Settlement<T, G>>() };
            let output = operation.consume(input);
            drop(guard);
            drop(frame);
            output
        }
        /// Transfer the frame containing the settlement guard before invoking the callback.
        ///
        /// # Safety
        /// The frame must contain the exact initialized payload paired with this shim.
        unsafe fn retained<A, B, T: Consume<A, B>, G: Send + 'static>(
            mut frame: RuntimeFrame,
            build: InputBuilder<'_, A>,
        ) -> Option<B> {
            // SAFETY: exact enclosing type, moved once before any pin exists.
            let Settlement { operation, guard } = unsafe { frame.take::<Settlement<T, G>>() };
            // SAFETY: G is a field of the reserved, unpacked Settlement<T,G>:
            // its size/alignment fit that original reservation. The old payload
            // is now on the stack and marked absent. G is installed before the
            // builder receives ownership; no borrow crosses frame movement.
            unsafe { frame.replace_unpinned(guard) };
            let input = build(Some(frame))?;
            Some(operation.consume(input))
        }
        Self::Reserved {
            frame: reservation.erase(value),
            call: invoke::<A, B, T, G>,
            retained_call: retained::<A, B, T, G>,
            yields: false,
        }
    }
    /// Keep a frame alive with an ordinary callback until invocation or abandonment.
    pub(crate) fn retained_system(
        callback: impl FnOnce(A) -> B + Send + 'static,
        frame: Option<RuntimeFrame>,
    ) -> Self {
        // One existing continuation owner, not a second allocation. Struct field
        // order drops callback captures before its physical reservation on abandon.
        let retained = Retained { callback, frame };
        Self::system(move |input| retained.invoke(input))
    }
    /// Build the input during handoff, transferring the retained frame where supported.
    pub(crate) fn call_with(self, build: impl FnOnce(Option<RuntimeFrame>) -> A) -> Option<B> {
        let mut build = Some(build);
        let mut adapter = |frame| build.take().map(|build| build(frame));
        match self {
            Self::System(callback) => {
                let input = adapter(None)?;
                callback.take().map(|callback| callback(input))
            }
            Self::Reserved {
                frame,
                retained_call,
                ..
            } => {
                // SAFETY: constructor paired frame T and the retained call shim.
                unsafe { retained_call(frame, &mut adapter) }
            }
        }
    }
    /// Invoke the stored one-shot callback once with an already constructed input.
    pub(crate) fn call(self, input: A) -> Option<B> {
        match self {
            Self::System(callback) => callback.take().map(|callback| callback(input)),
            Self::Reserved { frame, call, .. } => {
                // SAFETY: call function and frame type are paired by prepared.
                Some(unsafe { call(frame, input) })
            }
        }
    }
}

/// Pending asynchronous work backed by an ordinary boxed future or an explicitly reserved frame.
pub enum Pending {
    /// Ordinary system-allocated storage for this operation.
    System(
        #[doc = "Pinned future in ordinary owned storage."]
        Pin<Box<dyn Future<Output = Step> + Send>>,
    ),
    /// Concrete runtime-frame storage paired with its matching typed invocation functions.
    Reserved {
        /// Frame retaining the future at its pinned address.
        frame: RuntimeFrame,
        /// Typed shim that polls the future without moving it.
        poll: unsafe fn(&mut RuntimeFrame, &mut Context<'_>) -> Poll<Step>,
    },
}
impl Pending {
    /// Construct the owner using explicitly admitted backing.
    pub(crate) fn prepared<F: Future<Output = Step> + Send + 'static>(
        reservation: FrameReservation<'static, F>,
        future: F,
    ) -> Self {
        /// Project the exact initialized future and poll it in place.
        ///
        /// # Safety
        /// The frame must retain the exact initialized future type at its pinned address.
        unsafe fn poll<F: Future<Output = Step>>(
            frame: &mut RuntimeFrame,
            context: &mut Context<'_>,
        ) -> Poll<Step> {
            // SAFETY: paired concrete F was initialized at its final stable
            // address. Only poll gets mutable pinned access; Drop is in place.
            unsafe { Pin::new_unchecked(frame.pointer().cast::<F>().as_mut()).poll(context) }
        }
        Self::Reserved {
            frame: reservation.erase(future),
            poll: poll::<F>,
        }
    }
    /// Poll the active state, retaining unfinished work for the next wake.
    pub(crate) fn poll(&mut self, context: &mut Context<'_>) -> Poll<Step> {
        match self {
            Self::System(future) => future.as_mut().poll(context),
            Self::Reserved { frame, poll } => {
                // SAFETY: initialized frame and poll function were paired above.
                unsafe { poll(frame, context) }
            }
        }
    }
}
