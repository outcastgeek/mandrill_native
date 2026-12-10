//! Selected staging and terminal text backed by the application's region.

use crate::{AppMemoryLimits, Report};
use effect::memory::{
    Bytes, Memory, MemoryError, MemoryPolicy, PreparedMemory, RegionAllocator, RegionId, SlotPool,
    Text, TextFormatError, TextLease,
};
use effect::{CleanupFailure, Exit, Finalization, PrimaryOutcome, SharedValue};
use std::alloc::Layout;
use std::fmt;

// One staged report, one terminal report and one scratch string per active run.
/// Number of independently retained terminal-text buffers reserved per application run.
const TEXTS_PER_RUN: usize = 3;

/// The selected output backing or its formatter refused the complete message.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum OutputMemoryError {
    /// Actual byte storage or its lease could not be admitted.
    Memory(#[doc = "Original typed cause retained for this failure."] MemoryError),
    /// A supplied Debug or Display implementation failed.
    Formatter(#[doc = "Original typed cause retained for this failure."] fmt::Error),
}

impl From<MemoryError> for OutputMemoryError {
    /// Preserve the source error in the corresponding typed adapter failure.
    fn from(error: MemoryError) -> Self {
        Self::Memory(error)
    }
}

impl From<TextFormatError> for OutputMemoryError {
    /// Preserve the source error in the corresponding typed adapter failure.
    fn from(error: TextFormatError) -> Self {
        match error {
            TextFormatError::Memory(error) => Self::Memory(error),
            TextFormatError::Formatter(error) => Self::Formatter(error),
        }
    }
}

impl fmt::Display for OutputMemoryError {
    /// Format this adapter value while preserving its retained diagnostic and ownership state.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Memory(error) => error.fmt(formatter),
            Self::Formatter(error) => error.fmt(formatter),
        }
    }
}

impl std::error::Error for OutputMemoryError {}

/// Selected ownership of the bounded terminal-output text payload.
enum Backing {
    /// Retain a reusable backing lease until its current operation finishes.
    Reused(
        #[doc = "Reusable text lease returned to its pool after the final output owner retires."]
        TextLease<'static>,
    ),
    /// Own a bounded allocation created under the selected memory authority.
    Allocated(
        #[doc = "Bounded text allocation retained until the output is consumed."] Text<'static>,
    ),
}

/// Complete staged or terminal text retaining its actual region backing.
pub struct OutputBytes(
    #[doc = "Selected reusable or bounded-allocation ownership of the output text."] Backing,
);

impl OutputBytes {
    /// Borrow the exact bytes to write to the selected sink.
    #[must_use]
    pub fn as_bytes(&self) -> &[u8] {
        self.as_str().as_bytes()
    }

    /// Borrow the complete validated text.
    #[must_use]
    pub fn as_str(&self) -> &str {
        match &self.0 {
            Backing::Reused(text) => text.as_str(),
            Backing::Allocated(text) => text.as_str(),
        }
    }

    /// Borrow the active bounded text builder from its selected ownership backing.
    fn text(&mut self) -> &mut Text<'static> {
        match &mut self.0 {
            Backing::Reused(text) => text,
            Backing::Allocated(text) => text,
        }
    }
}

/// Prepared reusable or bounded-allocation strategy for output buffers.
enum Storage {
    /// Check out output backing from the prepared reusable text pool.
    Reuse(
        #[doc = "Reusable output-text pool provisioned before application execution."]
        SlotPool<'static, Text<'static>>,
    ),
    /// Allocate output backing under an explicit region and capacity authority.
    Bounded {
        /// Selected region identifier funding this adapter’s physical backing.
        region: RegionId,
        /// Memory authority retained while bounded output allocation is permitted.
        authority: RegionAllocator<'static>,
        /// Explicit capacity envelope controlling this record’s storage admission.
        capacity: Bytes,
    },
}

/// Independent selected ownership for the application's complete output.
pub struct OutputMemory(
    #[doc = "Selected output admission policy and its retained memory authority."] Storage,
);

impl OutputMemory {
    /// Derive output-frame size and alignment from the configured per-run terminal text limit.
    fn layout(limits: AppMemoryLimits) -> Result<(usize, Layout), MemoryError> {
        let count = limits
            .runs
            .get()
            .checked_mul(TEXTS_PER_RUN)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let text = Layout::array::<u8>(limits.output_bytes.get())
            .map_err(|_| MemoryError::InvalidLayout)?;
        Ok((count, text))
    }

    /// Physical output demand before allocator headers and alignment padding.
    pub fn storage_bytes(
        policy: MemoryPolicy,
        limits: AppMemoryLimits,
    ) -> Result<Bytes, MemoryError> {
        let (count, text) = Self::layout(limits)?;
        let total = Bytes::new(text.size()).checked_mul(count)?;
        match policy {
            MemoryPolicy::PreparedReuse => {
                total.checked_add(SlotPool::<Text<'static>>::storage_bytes(count)?)
            }
            MemoryPolicy::BoundedAllocation => Ok(total),
        }
    }

    /// Prepare reusable text or bind the same region for bounded allocation.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        limits: AppMemoryLimits,
    ) -> Result<Self, MemoryError> {
        Self::storage_bytes(memory.policy(), limits)?;
        let (count, text) = Self::layout(limits)?;
        let capacity = Bytes::new(text.size());
        let storage = match memory.policy() {
            MemoryPolicy::PreparedReuse => Storage::Reuse(memory.texts(region, count, capacity)?),
            MemoryPolicy::BoundedAllocation => Storage::Bounded {
                region,
                authority: memory.allocator(region)?,
                capacity,
            },
        };
        Ok(Self(storage))
    }

    /// Admit one operation’s backing before constructing or publishing its payload.
    fn reserve(&self, memory: &Memory<'static>) -> Result<OutputBytes, MemoryError> {
        let backing = match &self.0 {
            Storage::Reuse(texts) => {
                let mut text = texts.checkout()?;
                text.clear();
                Backing::Reused(text)
            }
            Storage::Bounded {
                region,
                authority,
                capacity,
            } => {
                if !authority.same_owner(&memory.allocator(*region)?) {
                    return Err(MemoryError::UnsupportedRunContract);
                }
                Backing::Allocated(memory.text(*region, *capacity)?)
            }
        };
        Ok(OutputBytes(backing))
    }

    /// Format the exact staging-file record before opening the file.
    pub fn format_sum(
        &self,
        memory: &Memory<'static>,
        sum: i128,
    ) -> Result<OutputBytes, OutputMemoryError> {
        self.format_message(memory, format_args!("{sum}\n"))
    }

    /// Format a complete diagnostic or report before publishing to its sink.
    pub fn format_message(
        &self,
        memory: &Memory<'static>,
        message: fmt::Arguments<'_>,
    ) -> Result<OutputBytes, OutputMemoryError> {
        let mut output = self.reserve(memory)?;
        output.text().try_write_fmt(message)?;
        Ok(output)
    }

    /// Render the existing terminal representation into actual bounded bytes.
    pub fn format_outcome<E: fmt::Debug + Send + 'static>(
        &self,
        memory: &Memory<'static>,
        outcome: &Exit<Report, SharedValue<E>>,
    ) -> Result<OutputBytes, OutputMemoryError> {
        let mut output = self.reserve(memory)?;
        let text = output.text();
        match outcome {
            Exit::Success(report) => text.try_write_fmt(format_args!(
                "sum={} input_bytes={}",
                report.sum, report.input_bytes
            ))?,
            Exit::Fail(error) => append_error(text, error)?,
            Exit::Die(defect) => text.try_write_fmt(format_args!("{defect:?}"))?,
            Exit::Interrupted => text.try_push_str(stringify!(Interrupted))?,
            Exit::FinalizationFailed(details) => {
                let mut scratch = self.reserve(memory)?;
                append_finalization(text, scratch.text(), details)?;
            }
        }
        Ok(output)
    }
}

/// Render an application failure into the selected terminal-output backing.
fn append_error<E: fmt::Debug + Send + 'static>(
    text: &mut Text<'static>,
    error: &SharedValue<E>,
) -> Result<(), OutputMemoryError> {
    match error.with(|error| text.try_write_fmt(format_args!("{error:?}"))) {
        Ok(outcome) => outcome?,
        Err(defect) => text.try_write_fmt(format_args!("{defect:?}"))?,
    }
    Ok(())
}

/// Render the original terminal outcome followed by every recorded finalizer failure.
fn append_finalization<E: fmt::Debug + Send + 'static>(
    text: &mut Text<'static>,
    scratch: &mut Text<'static>,
    details: &Finalization<SharedValue<E>>,
) -> Result<(), OutputMemoryError> {
    text.try_push_str("cleanup failed after ")?;
    match &details.primary {
        PrimaryOutcome::Succeeded => text.try_push_str(stringify!(Succeeded))?,
        PrimaryOutcome::Failed(error) => append_error(text, error)?,
        PrimaryOutcome::Defected(defect) => text.try_write_fmt(format_args!("{defect:?}"))?,
        PrimaryOutcome::WasInterrupted => text.try_push_str(stringify!(Interrupted))?,
    }
    text.try_push_str(": [")?;
    append_quoted_failure(text, scratch, &details.first)?;
    for failure in &details.rest {
        text.try_push_str(", ")?;
        append_quoted_failure(text, scratch, failure)?;
    }
    text.try_push_str("]")?;
    Ok(())
}

/// Append a quoted cleanup failure while preserving the selected formatting and storage errors.
fn append_quoted_failure<E: fmt::Debug + Send + 'static>(
    text: &mut Text<'static>,
    scratch: &mut Text<'static>,
    failure: &CleanupFailure<SharedValue<E>>,
) -> Result<(), OutputMemoryError> {
    scratch.clear();
    match failure {
        CleanupFailure::ReleaseFailure(error) => append_error(scratch, error)?,
        CleanupFailure::ReleaseDefect(defect) => {
            scratch.try_write_fmt(format_args!("{defect:?}"))?;
        }
        CleanupFailure::ReleaseInterrupted => scratch.try_push_str(stringify!(Interrupted))?,
    }
    // The existing terminal renderer prints a debug list of strings. The
    // same str formatter supplies exactly the quoting and escaping here.
    text.try_write_fmt(format_args!("{:?}", scratch.as_str()))?;
    Ok(())
}
