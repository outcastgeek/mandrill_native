//! Affine body-exit borrowing for lexical resource finalizers.
use crate::internal::destruction::MetadataLock;
use crate::memory::{ErasedSharedFrame, SharedFrameValue};
use crate::{Defect, Exit, LibraryDefect, PrimaryOutcomeRef};

/// Type-erased visitor preserving the lifetime of a borrowed primary outcome.
type BorrowPrimary<E> =
    fn(&ErasedSharedFrame, &mut dyn for<'a> FnMut(PrimaryOutcomeRef<'a, E>)) -> Result<(), Defect>;

/// Retained primary exit allowing lexical finalizers to inspect its typed borrowed outcome.
pub struct PrimaryCarrier<E: Send + 'static> {
    /// Actual frame owning the primary exit and its metadata lock.
    owner: ErasedSharedFrame,
    /// Dispatcher paired with the exact primary success type at construction.
    borrow: BorrowPrimary<E>,
}
impl<E: Send + 'static> PrimaryCarrier<E> {
    /// Erase the success type while retaining a dispatcher for this exact exit cell.
    pub(crate) fn new<A: Send + 'static>(
        owner: SharedFrameValue<MetadataLock<Option<Exit<A, E>>>>,
    ) -> Self {
        /// Temporarily remove the primary exit so the visitor runs outside its metadata lock.
        fn borrow<A: Send + 'static, E: Send + 'static>(
            owner: &ErasedSharedFrame,
            visitor: &mut dyn for<'a> FnMut(PrimaryOutcomeRef<'a, E>),
        ) -> Result<(), Defect> {
            // SAFETY: new::<A> installs this exact payload/dispatcher pair.
            let cell = unsafe { owner.typed_ref_unchecked::<MetadataLock<Option<Exit<A, E>>>>() };
            let primary = cell.lock().take();
            primary.map_or_else(
                || Err(Defect::from(LibraryDefect::MissingInterpreterOutcome)),
                |primary| {
                    // Release factories run outside the metadata gate. Restore
                    // the owned exit on normal return and during unwinding.
                    let primary = std::mem::DropGuard::new(primary, |primary| {
                        let displaced = cell.lock().replace(primary);
                        drop(displaced);
                    });
                    visitor(primary.primary());
                    Ok(())
                },
            )
        }
        Self {
            owner: owner.into_erased(),
            borrow: borrow::<A, E>,
        }
    }
    /// Invoke one lexical visitor and restore the primary exit even if it unwinds.
    pub(crate) fn inspect<P>(
        &self,
        call: impl for<'a> FnOnce(PrimaryOutcomeRef<'a, E>) -> P,
    ) -> Result<P, Defect> {
        let mut call = Some(call);
        let mut produced = None;
        (self.borrow)(&self.owner, &mut |primary| {
            if let Some(call) = call.take() {
                produced = Some(call(primary));
            }
        })?;
        produced.ok_or_else(|| Defect::from(LibraryDefect::MissingInterpreterOutcome))
    }
}
