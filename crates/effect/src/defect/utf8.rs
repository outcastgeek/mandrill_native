//! Full UTF-8 diagnostics in explicitly counted regional cells.
use super::{Defect, DiagnosticCell};
use crate::internal::destruction::MetadataLock;
use crate::memory::{
    Bytes, FixedVector, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotLease, SlotPool,
    Text,
};
use std::alloc::Layout;
use std::str::Utf8Error;
/// Count decimal digits in an unsigned offset to bound standard UTF-8 diagnostics.
const fn decimal_width(mut value: usize) -> usize {
    let mut width = 1;
    while value >= 10 {
        value /= 10;
        width += 1;
    }
    width
}
// Pinned Rust 1.100 core/src/str/error.rs112-121: these two fixed
// forms print at most two usize-width decimal numbers, with no width flags.
/// Largest formatted invalid-sequence message under the pinned standard formatter.
const INVALID: usize = "invalid utf-8 sequence of ".len()
    + decimal_width(usize::MAX)
    + " bytes from index ".len()
    + decimal_width(usize::MAX);
/// Largest formatted incomplete-sequence message under the pinned standard formatter.
const INCOMPLETE: usize =
    "incomplete utf-8 byte sequence from index ".len() + decimal_width(usize::MAX);
/// Byte capacity sufficient for either standard UTF-8 error form.
const MESSAGE_BYTES: usize = if INVALID > INCOMPLETE {
    INVALID
} else {
    INCOMPLETE
};
/// Reusable diagnostic cell storing the complete message and exact typed error.
pub(super) struct Utf8DiagnosticData {
    /// Bounded text backing containing the standard diagnostic.
    message: Text<'static>,
    /// Original error offsets retained after capture.
    error: Option<Utf8Error>,
}
// The new diagnostic uses exactly the existing generic checked owner shape;
// actual Defect/frame layouts are verified by their demand/layout checkpoints.
/// Assert that an admitted UTF-8 diagnostic remains within the terminal failure representation.
const _: () = assert!(
    std::mem::size_of::<DiagnosticCell<Utf8DiagnosticData>>()
        == std::mem::size_of::<DiagnosticCell<super::DiagnosticData>>()
);
/// Assert that its alignment can be satisfied by the prepared terminal representation.
const _: () = assert!(
    std::mem::align_of::<DiagnosticCell<Utf8DiagnosticData>>()
        == std::mem::align_of::<DiagnosticCell<super::DiagnosticData>>()
);
/// Fixed inventory of independently retained diagnostic cell pools.
struct Registry {
    /// One-cell pools allowing each diagnostic owner to outlive the registry.
    cells: FixedVector<'static, SlotPool<'static, Utf8DiagnosticData>>,
}
/// Counted independently of body buffers and panic diagnostics. Message capacity
/// is the checked formatter's mathematical bound, not a guessed caller limit.
pub struct PreparedUtf8DiagnosticPool {
    /// Shared physical inventory protected during diagnostic checkout.
    registry: SharedSlot<'static, MetadataLock<Registry>>,
}
/// Exclusive diagnostic cell admitted before UTF-8 decoding or input I/O.
pub struct PreparedUtf8DiagnosticReservation {
    /// Writable cell transferred into immutable defect ownership after capture.
    cell: SlotLease<'static, Utf8DiagnosticData>,
}
impl PreparedUtf8DiagnosticPool {
    #[must_use]
    /// Return the checked bound for the complete standard UTF-8 diagnostic text.
    pub const fn message_capacity() -> Bytes {
        Bytes::new(MESSAGE_BYTES)
    }
    /// Actual registry, cell controls, handles, and resident text layouts,
    /// before region allocator headers and alignment padding.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the registry, diagnostic cells,
    /// and their bounded UTF-8 text storage cannot be represented.
    pub fn storage_bytes(count: usize) -> Result<Bytes, MemoryError> {
        let handles = Layout::array::<SlotPool<'static, Utf8DiagnosticData>>(count)
            .map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<MetadataLock<Registry>>::storage_bytes(1)?
            .checked_add(Bytes::new(handles.size()))?
            .checked_add(SlotPool::<Utf8DiagnosticData>::storage_bytes(1)?.checked_mul(count)?)?
            .checked_add(Self::message_capacity().checked_mul(count)?)
    }
    ///
    /// # Errors
    /// Returns a layout, regional allocation, or slot-checkout error if the
    /// registry and all selected diagnostic cells cannot be prepared.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        count: usize,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes(count)?;
        let mut cells = FixedVector::prepare(memory.allocator(region)?, count)?;
        for _ in 0..count {
            cells.push_reserved(memory.slots(region, 1, |_| {
                Ok(Utf8DiagnosticData {
                    message: memory.text(region, Self::message_capacity())?,
                    error: None,
                })
            })?);
        }
        let mut registry = Some(Registry { cells });
        let registry = memory.slots(region, 1, |_| {
            Ok(MetadataLock::new(
                registry.take().ok_or(MemoryError::UnsupportedRunContract)?,
            ))
        })?;
        Ok(Self {
            registry: registry.checkout()?.share(),
        })
    }
    ///
    /// # Errors
    /// Returns the owner-retention error if the diagnostic registry cannot be shared.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            registry: self.registry.try_clone()?,
        })
    }
    #[must_use]
    /// Return the number of independently retained diagnostic cells.
    pub fn capacity(&self) -> usize {
        self.registry.lock().cells.len()
    }
    ///
    /// # Errors
    /// Returns `NoSlot` when all diagnostic cells are retained, or propagates
    /// another error encountered while checking out a diagnostic cell.
    pub fn try_reserve(&self) -> Result<PreparedUtf8DiagnosticReservation, MemoryError> {
        let registry = self.registry.lock();
        let mut cell = super::checkout_diagnostic(
            &mut registry.cells.as_slice().iter(),
            SlotPool::<Utf8DiagnosticData>::checkout,
        )?;
        cell.message.clear();
        cell.error = None;
        Ok(PreparedUtf8DiagnosticReservation { cell })
    }
}
impl PreparedUtf8DiagnosticReservation {
    /// Format the exact standard diagnostic into the already-admitted bound.
    /// `UnsupportedRunContract` denotes a broken pinned-formatter invariant, not
    /// ordinary capacity exhaustion; the full bound is physical before read I/O.
    ///
    /// # Errors
    /// Returns `UnsupportedRunContract` if formatting the standard UTF-8 error
    /// exceeds the preadmitted bound or otherwise fails.
    pub fn capture(mut self, error: Utf8Error) -> Result<Defect, MemoryError> {
        self.cell.error = Some(error);
        self.cell
            .message
            .try_write_fmt(format_args!("{error}"))
            .map_err(|_| MemoryError::UnsupportedRunContract)?;
        Ok(Defect {
            cause: super::Cause::PreparedUtf8(DiagnosticCell(self.cell.share())),
        })
    }
}
impl DiagnosticCell<Utf8DiagnosticData> {
    /// Borrow the complete captured standard diagnostic.
    pub(super) fn utf8_message(&self) -> &str {
        self.0.message.as_str()
    }
    /// Return the original typed UTF-8 error without reconstructing it from text.
    pub(super) fn utf8_error(&self) -> Option<Utf8Error> {
        self.0.error
    }
}
#[cfg(test)]
/// Checks for physical UTF-8 diagnostic admission and reuse.
mod tests {
    use super::*;
    use crate::memory::{MemoryPlan, Partition};
    use crate::telemetry::counted_test_allocations;
    #[test]
    /// Verify that a retained diagnostic prevents reuse until the final owner releases its slot.
    fn full_utf8_diagnostics_are_preadmitted_retained_and_reusable()
    -> Result<(), Box<dyn std::error::Error>> {
        let invalid = [0xf0u8, 0x90, 0x80, b'x'];
        let incomplete = [b'a', 0xf0, 0x90];
        let invalid = std::str::from_utf8(std::hint::black_box(&invalid))
            .err()
            .ok_or("invalid UTF8 fixture accepted")?;
        let incomplete = std::str::from_utf8(std::hint::black_box(&incomplete))
            .err()
            .ok_or("incomplete UTF8 fixture accepted")?;
        let expected_invalid = invalid.to_string();
        let expected_incomplete = incomplete.to_string();
        assert!(expected_invalid.len() <= MESSAGE_BYTES);
        assert!(expected_incomplete.len() <= MESSAGE_BYTES);
        assert_eq!(decimal_width(usize::MAX), usize::MAX.to_string().len());
        let region = RegionId(0);
        let bytes = Bytes::new(1024 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .alignment(64)?
        .prepare()?;
        let (pool, allocations) =
            counted_test_allocations(|| PreparedUtf8DiagnosticPool::prepare(&memory, region, 1));
        let pool = pool?;
        assert_eq!(allocations, 0);
        let _sealed = memory.seal();
        let (_, positive) = counted_test_allocations(|| std::hint::black_box(Box::new(1usize)));
        assert!(positive > 0);
        let (result, allocations) = counted_test_allocations(|| {
            let defect = pool.try_reserve()?.capture(invalid)?;
            assert_eq!(
                defect.kind(),
                crate::DefectKind::Library(crate::LibraryDefect::InvalidUtf8)
            );
            assert_eq!(defect.message(), expected_invalid);
            assert_eq!(defect.utf8_error(), Some(invalid));
            let alias = defect.clone();
            drop(defect);
            assert!(matches!(pool.try_reserve(), Err(MemoryError::NoSlot)));
            drop(alias);
            let defect = pool.try_reserve()?.capture(incomplete)?;
            assert_eq!(defect.message(), expected_incomplete);
            assert_eq!(defect.utf8_error(), Some(incomplete));
            Ok::<_, MemoryError>(defect)
        });
        let defect = result?;
        assert_eq!(allocations, 0);
        drop(pool);
        assert_eq!(defect.message(), expected_incomplete);
        assert_eq!(defect.utf8_error(), Some(incomplete));
        let allocations = std::thread::spawn(move || counted_test_allocations(|| drop(defect)).1)
            .join()
            .map_err(|_| "UTF8 diagnostic retirement panicked")?;
        assert_eq!(allocations, 0);
        Ok(())
    }
}
