use crate::memory::{FramePool, FrameReservation, MemoryError, SharedRuntimeFrame};
use crate::{Defect, PollScope, PreparedTraceContext};
use std::alloc::Layout;

/// Enter a prepared run's native polling context with a concrete stack guard.
///
/// Hook captures and any native allocations made by the implementation remain
/// part of the caller's working-set contract. Entry failure returns a defect
/// before the runtime invokes the instrumented transition.
pub trait PreparedPollHook: Send + Sync + 'static {
    /// Owned instrumentation guard held across the protected poll transition.
    type Guard<'a>: PollScope + 'a
    where
        Self: 'a;

    /// Enter for this transition, borrowing the operation's selected trace.
    /// A refused entry leaves the caller's ambient context restored.
    ///
    /// # Errors
    ///
    /// Returns the hook's defect if entering the selected trace scope fails.
    /// The runtime does not invoke the transition after failed entry.
    fn enter<'a>(
        &'a self,
        trace: Option<&'a PreparedTraceContext>,
    ) -> Result<Self::Guard<'a>, Defect>;
    /// Ordinary execution supplies its existing trace without constructing a snapshot.
    ///
    /// # Errors
    ///
    /// Returns an entry defect from the hook. The default implementation delegates
    /// to [`Self::enter`] without a prepared trace.
    fn enter_ordinary<'a>(
        &'a self,
        _trace: &'a crate::TraceContext,
    ) -> Result<Self::Guard<'a>, Defect> {
        self.enter(None)
    }
}

/// Typed function that enters the selected operation using retained backing.
type Enter =
    fn(&SharedRuntimeFrame, Option<&PreparedTraceContext>, &mut dyn FnMut()) -> Result<(), Defect>;

/// Typed function that enters ordinary execution.
type EnterOrdinary =
    fn(&SharedRuntimeFrame, &crate::TraceContext, &mut dyn FnMut()) -> Result<(), Defect>;

/// Immutable shared hook in a caller-prepared typed frame.
pub struct PreparedPollInstrumentation {
    /// Admission result for the hook and its paired invocation functions.
    state: HookState,
}
/// Instrumentation availability for a retained execution context.
enum HookState {
    /// Instrumentation retained in checked prepared backing.
    Admitted {
        /// Instrumentation hook selected for evaluation.
        hook: SharedRuntimeFrame,
        /// Dispatch function for entering the hook with a prepared trace.
        enter: Enter,
        /// Dispatch function for entering the hook with an ordinary trace.
        ordinary: EnterOrdinary,
    },
    /// An earlier admission failed and left no hook to invoke.
    Refused(#[doc = "Capacity refusal returned when the hook is needed."] MemoryError),
}

// Stack output for the private, exactly-once dispatch thunks. Retain normal
// destruction if entering/leaving a native scope unwinds after producing T.
/// Retains the scoped outcome until cleanup and transfer complete.
struct ScopedOutput<T> {
    /// Owned value or retained view used by this state.
    value: std::mem::MaybeUninit<T>,
    /// Whether the payload has been initialized.
    initialized: bool,
}
impl<T> ScopedOutput<T> {
    /// Initialize an empty instance of the corresponding control state.
    const fn new() -> Self {
        Self {
            value: std::mem::MaybeUninit::uninit(),
            initialized: false,
        }
    }
    /// Initialize the stack output and mark it ready for extraction or drop.
    const fn write(&mut self, value: T) {
        self.value.write(value);
        self.initialized = true;
    }
    /// Transfer the stored value out of its owner.
    unsafe fn take(mut self) -> T {
        self.initialized = false;
        // SAFETY: the caller proves the private thunk completed its one write.
        unsafe { self.value.assume_init_read() }
    }
}
impl<T> Drop for ScopedOutput<T> {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        if self.initialized {
            // SAFETY: write initialized T; successful take disables this path.
            unsafe { self.value.assume_init_drop() };
        }
    }
}

impl PreparedPollInstrumentation {
    /// Exact inline hook storage for one startup frame. Captured pointees
    /// and the polling thread's stack guard have independent ownership.
    #[must_use]
    pub const fn layout<H: PreparedPollHook>() -> Layout {
        Layout::new::<H>()
    }

    /// Install a concrete hook once. Refusal returns the original hook.
    ///
    /// # Errors
    ///
    /// Returns the reservation refusal together with the original hook when
    /// the selected frame cannot admit its concrete layout.
    pub fn prepare<H: PreparedPollHook>(
        frames: &FramePool<'static>,
        hook: H,
    ) -> Result<Self, (MemoryError, H)> {
        let frame = match frames.reserve::<H>() {
            Ok(frame) => frame,
            Err(error) => return Err((error, hook)),
        };
        Ok(Self::install(frame, hook))
    }

    /// Install the initialized value for subsequent access.
    pub(crate) fn install<H: PreparedPollHook>(
        frame: FrameReservation<'static, H>,
        hook: H,
    ) -> Self {
        Self {
            state: HookState::Admitted {
                hook: frame.share(hook),
                enter: enter::<H>,
                ordinary: enter_ordinary::<H>,
            },
        }
    }
    /// Retain another owner, returning an error if ownership cannot be acquired.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        match &self.state {
            HookState::Admitted {
                hook,
                enter,
                ordinary,
            } => Ok(Self {
                state: HookState::Admitted {
                    hook: hook.try_clone()?,
                    enter: *enter,
                    ordinary: *ordinary,
                },
            }),
            HookState::Refused(error) => Err(*error),
        }
    }

    /// Invoke the retained prepared hook using an ordinary trace snapshot.
    pub(crate) fn with_ordinary_scope<T>(
        &self,
        trace: &crate::TraceContext,
        run: impl FnOnce() -> T,
    ) -> Result<T, Defect> {
        let (hook, ordinary) = match &self.state {
            HookState::Admitted { hook, ordinary, .. } => (hook, ordinary),
            HookState::Refused(error) => return Err((*error).into()),
        };
        let mut run = Some(run);
        let mut result = ScopedOutput::new();
        ordinary(hook, trace, &mut || {
            if let Some(run) = run.take() {
                result.write(run());
            }
        })?;
        // SAFETY: install is the sole constructor of the private ordinary thunk,
        // enter_ordinary::<H>. When that thunk returns, it has invoked this
        // callback exactly once. Any hook/callback/guard unwind skips this take
        // and drops either the pending closure or the initialized stack output.
        Ok(unsafe { result.take() })
    }
    /// Run the callback under the selected scope or instrumentation.
    pub(crate) fn with_scope<T>(
        &self,
        trace: Option<&PreparedTraceContext>,
        run: impl FnOnce() -> T,
    ) -> Result<T, Defect> {
        let (hook, enter) = match &self.state {
            HookState::Admitted { hook, enter, .. } => (hook, enter),
            HookState::Refused(error) => return Err((*error).into()),
        };
        let mut run = Some(run);
        let mut result = ScopedOutput::new();
        enter(hook, trace, &mut || {
            if let Some(run) = run.take() {
                result.write(run());
            }
        })?;
        // SAFETY: the private enter thunk calls run exactly once after checked
        // guard entry. Refusal/unwind returns before this initialized read.
        Ok(unsafe { result.take() })
    }
}

/// Invoke the typed prepared poll hook retained in the shared frame.
fn enter<H: PreparedPollHook>(
    frame: &SharedRuntimeFrame,
    trace: Option<&PreparedTraceContext>,
    run: &mut dyn FnMut(),
) -> Result<(), Defect> {
    // SAFETY: prepare pairs this thunk with a live immutable H in that frame.
    let hook = unsafe { frame.pointer().cast::<H>().as_ref() };
    let _guard = hook.enter(trace)?;
    run();
    Ok(())
}

impl Clone for PreparedPollInstrumentation {
    /// Duplicate the retained handle.
    fn clone(&self) -> Self {
        match self.try_clone() {
            Ok(retained) => retained,
            Err(error) => Self {
                state: HookState::Refused(error),
            },
        }
    }
}
/// Invoke the typed prepared hook with an ordinary trace context.
fn enter_ordinary<H: PreparedPollHook>(
    frame: &SharedRuntimeFrame,
    trace: &crate::TraceContext,
    run: &mut dyn FnMut(),
) -> Result<(), Defect> {
    // SAFETY: the private thunk is installed with exactly this initialized H.
    let hook = unsafe { frame.pointer().cast::<H>().as_ref() };
    let _guard = hook.enter_ordinary(trace)?;
    run();
    Ok(())
}

/// Instrumentation checks for retained admission refusal.
#[cfg(test)]
mod refusal_tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    /// Verify that retaining a refused hook preserves the error and never invokes its transition.
    #[test]
    fn refused_hook_clone_preserves_error_and_never_invokes_transition() {
        let hook = PreparedPollInstrumentation {
            state: HookState::Refused(MemoryError::OwnerLimit),
        };
        let cloned = hook.clone();
        assert!(matches!(hook.try_clone(), Err(MemoryError::OwnerLimit)));
        assert!(matches!(cloned.try_clone(), Err(MemoryError::OwnerLimit)));
        let calls = AtomicUsize::new(0);
        let ordinary = cloned.with_ordinary_scope(&crate::TraceContext::default(), || {
            calls.fetch_add(1, Ordering::Relaxed)
        });
        assert!(
            matches!(ordinary, Err(defect) if defect.memory_error() == Some(MemoryError::OwnerLimit))
        );
        let prepared = cloned.with_scope(None, || calls.fetch_add(1, Ordering::Relaxed));
        assert!(
            matches!(prepared, Err(defect) if defect.memory_error() == Some(MemoryError::OwnerLimit))
        );
        assert_eq!(calls.load(Ordering::Relaxed), 0);
    }
}
