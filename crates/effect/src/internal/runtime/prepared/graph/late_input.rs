//! A physically reserved, one-shot route input shared by publisher and factory.
use super::{
    Defect, Demand, Description, FramePool, MemoryError, Mutex, PhantomData, PreparedRunContext,
};
use crate::memory::{RetainedFrameValue, SharedRuntimeFrame};

/// Sealing traits for the concrete descriptions accepted by this module.
mod sealed {
    use super::InputRecipe;
    /// Private implementation boundary preventing external implementations of this contract.
    pub trait Sealed<D> {}
    impl<F, D> Sealed<D> for F where F: Fn() -> D {}
    impl<F, I, D> Sealed<D> for InputRecipe<F, I> where F: Fn(I) -> D {}
}
/// Internal recipe strategy shared by the ordinary and late-input root factory.
#[doc(hidden)]
pub trait RootRecipe<D: Description>: sealed::Sealed<D> + Send + Sync + 'static {
    /// Per-invocation input ownership retained until the root factory is invoked.
    type Held: Send + 'static;
    /// Authority used to publish the input before the admitted factory runs.
    type Publisher;
    /// Return the additional concrete frame demand needed to hold one late-published input.
    fn input_demand() -> Option<Demand>;
    /// Reserve the paired input publication authority and factory-side input handle.
    fn reserve_input(
        frames: &FramePool<'static>,
        context: &PreparedRunContext<D::Value, D::Error>,
    ) -> Result<(Self::Publisher, Self::Held), MemoryError>;
    /// Consume the retained input and invoke the root recipe, reporting missing publication as a defect.
    fn invoke(&self, input: Self::Held) -> Result<D, Defect>;
}
impl<F, D> RootRecipe<D> for F
where
    D: Description,
    F: Fn() -> D + Send + Sync + 'static,
{
    /// Backing ownership held across the operation.
    type Held = ();
    /// Authority used to publish the newly prepared value.
    type Publisher = ();
    /// Compute the backing needed for the concrete input.
    fn input_demand() -> Option<Demand> {
        None
    }
    /// Admit backing before receiving the concrete input.
    fn reserve_input(
        _: &FramePool<'static>,
        _: &PreparedRunContext<D::Value, D::Error>,
    ) -> Result<((), ()), MemoryError> {
        Ok(((), ()))
    }
    /// Invoke the selected callback with its retained state.
    fn invoke(&self, (): ()) -> Result<D, Defect> {
        Ok(self())
    }
}
/// Shared prepared recipe which consumes one published input per run.
pub struct InputRecipe<F, I> {
    /// Callback that constructs the next concrete operation.
    pub(super) factory: F,
    /// Tracks type relationships without storing an additional value.
    pub(super) marker: PhantomData<fn(I)>,
}
impl<F, I, D> RootRecipe<D> for InputRecipe<F, I>
where
    D: Description,
    I: Send + 'static,
    F: Fn(I) -> D + Send + Sync + 'static,
{
    /// Backing ownership held across the operation.
    type Held = Input<I, D::Value, D::Error>;
    /// Authority used to publish the newly prepared value.
    type Publisher = InputPublisher<I, D::Value, D::Error>;
    /// Compute the backing needed for the concrete input.
    fn input_demand() -> Option<Demand> {
        Some(Input::<I, D::Value, D::Error>::demand())
    }
    /// Admit backing before receiving the concrete input.
    fn reserve_input(
        frames: &FramePool<'static>,
        context: &PreparedRunContext<D::Value, D::Error>,
    ) -> Result<(Self::Publisher, Self::Held), MemoryError> {
        Input::reserve(frames, context)
    }
    /// Invoke the selected callback with its retained state.
    fn invoke(&self, input: Self::Held) -> Result<D, Defect> {
        input
            .take()
            .map(&self.factory)
            .ok_or_else(|| Defect::from(crate::LibraryDefect::MissingInterpreterOutcome))
    }
}

/// Owned backing retained for this execution step.
type Record<I, A, E> = RetainedFrameValue<Mutex<Option<I>>, PreparedRunContext<A, E>>;

/// Factory-side ownership of one physically reserved late-published input.
pub struct Input<I: Send + 'static, A: Send + 'static, E: Send + 'static> {
    /// Physical backing retained for this operation.
    frame: SharedRuntimeFrame,
    /// Tracks type relationships without storing an additional value.
    #[allow(clippy::type_complexity)]
    marker: PhantomData<fn() -> (I, A, E)>,
}
/// Single-use publication authority for an admitted root's late owned input.
pub struct InputPublisher<I: Send + 'static, A: Send + 'static, E: Send + 'static> {
    /// Input retained until the operation can consume it.
    input: Input<I, A, E>,
}
impl<I: Send + 'static, A: Send + 'static, E: Send + 'static> Input<I, A, E> {
    /// Compute the prepared backing demand for the selected operation.
    pub(super) fn demand() -> Demand {
        Demand::cell::<Record<I, A, E>>(false)
    }
    /// Admit the concrete backing required by this operation.
    pub(super) fn reserve(
        frames: &FramePool<'static>,
        context: &PreparedRunContext<A, E>,
    ) -> Result<(InputPublisher<I, A, E>, Self), MemoryError> {
        let frame = frames
            .reserve::<Record<I, A, E>>()?
            .share_parts(Mutex::new(None), context.try_clone()?);
        let input = Self {
            frame: frame.try_clone()?,
            marker: PhantomData,
        };
        Ok((
            InputPublisher {
                input: Self {
                    frame,
                    marker: PhantomData,
                },
            },
            input,
        ))
    }
    /// Access the backing cell selected by the retained handle.
    fn cell(&self) -> &Mutex<Option<I>> {
        // SAFETY: the private constructor pairs this exact record type and frame.
        unsafe { Record::<I, A, E>::value_pointer(self.frame.pointer().cast()).as_ref() }
    }
    /// Transfer the stored value out of its owner.
    pub(super) fn take(&self) -> Option<I> {
        self.cell()
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
    }
}
impl<I: Send + 'static, A: Send + 'static, E: Send + 'static> InputPublisher<I, A, E> {
    /// Publish the uniquely owned decoded input once, before the driver is polled.
    pub fn publish(self, value: I) {
        let previous = self
            .input
            .cell()
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .replace(value);
        drop(previous);
    }
}
