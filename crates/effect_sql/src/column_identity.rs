//! Allocation-free static/ordinal SQL identities and explicitly prepared names.
use effect::memory::{
    Bytes, Memory, MemoryError, PreparedMemory, RegionAllocator, RegionId, RegionalOwner, Text,
};
use sqlx::{Row, TursoRow};
use std::fmt;

/// Stable requested identity retained by row descriptors and complete errors.
///
/// Dynamic names require explicit regional preparation; cloning retains the
/// same immutable owner and never copies its bytes or allocates another header.
pub enum ColumnKey {
    /// Caller-owned static SQL column name.
    Name(
        /// Static column name passed to the row lookup.
        &'static str,
    ),
    /// Caller-prepared immutable UTF-8 column name.
    RegionalName(
        /// Counted owner retaining the name and its region.
        RegionalOwner<Text<'static>, RegionAllocator<'static>>,
    ),
    /// Zero-based `SQLx` ordinal, formatted directly without a temporary `String`.
    Ordinal(
        /// Zero-based column offset.
        usize,
    ),
}
impl ColumnKey {
    /// Retain an immutable regional name before publishing another descriptor.
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the regional name cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Name(name) => Ok(Self::Name(name)),
            Self::RegionalName(name) => name.try_clone().map(Self::RegionalName),
            Self::Ordinal(index) => Ok(Self::Ordinal(*index)),
        }
    }
    /// Copy a dynamic name into selected bytes and an owning regional header
    /// before decode. Both allocations are charged to this exact region.
    ///
    /// # Errors
    /// Returns a memory error if the selected region cannot allocate the name bytes or owner header.
    pub fn name_in(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        name: &str,
    ) -> Result<Self, MemoryError> {
        let mut text = memory.text(region, Bytes::new(name.len()))?;
        text.try_push_str(name)?;
        Ok(Self::RegionalName(RegionalOwner::try_new_in(
            text,
            memory.allocator(region)?,
        )?))
    }
    /// Copy a dynamic execution-time name from the selected R memory policy.
    /// `BoundedAllocation` permits allocation after sealing; `PreparedReuse` returns
    /// its existing typed refusal rather than selecting another allocator.
    ///
    /// # Errors
    /// Returns the selected memory policy or allocation error if name bytes or their owner cannot be allocated.
    pub fn name_in_memory(
        memory: &Memory<'static>,
        region: RegionId,
        name: &str,
    ) -> Result<Self, MemoryError> {
        let mut text = memory.text(region, Bytes::new(name.len()))?;
        text.try_push_str(name)?;
        Ok(Self::RegionalName(RegionalOwner::try_new_in(
            text,
            memory.allocator(region)?,
        )?))
    }
    /// Named identities borrow their exact text; ordinals remain distinct keys.
    #[must_use]
    pub fn name(&self) -> Option<&str> {
        match self {
            Self::Name(name) => Some(name),
            Self::RegionalName(name) => Some(name.as_str()),
            Self::Ordinal(_) => None,
        }
    }
    /// Resolve a borrowed name or a bounds-checked ordinal against the current row.
    pub(crate) fn position(&self, row: &TursoRow) -> Option<usize> {
        match self {
            Self::Name(name) => row.column_index(name),
            Self::RegionalName(name) => row.column_index(name.as_str()),
            Self::Ordinal(index) => (*index < row.len()).then_some(*index),
        }
    }
    /// Return the resolved index and retain the original key for decoding diagnostics.
    pub(crate) fn index(self, row: &TursoRow) -> Result<(usize, Self), Self> {
        match self.position(row) {
            Some(index) => Ok((index, self)),
            None => Err(self),
        }
    }
}
impl From<&'static str> for ColumnKey {
    fn from(name: &'static str) -> Self {
        Self::Name(name)
    }
}
impl TryFrom<&Self> for ColumnKey {
    type Error = MemoryError;
    fn try_from(key: &Self) -> Result<Self, Self::Error> {
        key.try_clone()
    }
}

impl From<usize> for ColumnKey {
    fn from(index: usize) -> Self {
        Self::Ordinal(index)
    }
}
impl fmt::Display for ColumnKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Name(name) => f.write_str(name),
            Self::RegionalName(name) => f.write_str(name.as_str()),
            Self::Ordinal(index) => write!(f, "[{index}]"),
        }
    }
}
impl fmt::Debug for ColumnKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        // RowError previously debugged a String. Preserve its quoted label and
        // string escaping without constructing a formatted owner.
        match self {
            Self::Name(name) => fmt::Debug::fmt(name, f),
            Self::RegionalName(name) => fmt::Debug::fmt(name.as_str(), f),
            Self::Ordinal(index) => write!(f, "\"[{index}]\""),
        }
    }
}

#[cfg(test)]
/// Column key allocation and row name/ordinal lookup contracts.
mod tests {
    use super::*;
    use crate::RowError;
    use effect::memory::{MemoryPlan, Partition};
    #[test]
    /// Verify that reporting an ordinal decode error retains the native source without allocating a label.
    fn ordinal_native_error_retains_original_source_without_label_allocation() {
        let (error, allocations) = crate::row::carrier_tests::counted(|| RowError::Native {
            column: ColumnKey::Ordinal(0),
            source: sqlx::Error::RowNotFound,
        });
        assert_eq!(allocations, 0);
        assert!(matches!(
            std::error::Error::source(&error)
                .and_then(|source| source.downcast_ref::<sqlx::Error>()),
            Some(sqlx::Error::RowNotFound)
        ));
        assert!(format!("{error:?}").contains("column: \"[0]\""));
    }
    #[test]
    /// Verify that runtime column names use the configured environment policy and missing static or ordinal labels need no copy.
    fn runtime_names_use_r_policy_and_missing_static_or_ordinal_labels_do_not_copy()
    -> Result<(), MemoryError> {
        use effect::memory::MemoryPolicy;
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
        .policy(MemoryPolicy::BoundedAllocation)
        .prepare()?
        .seal();
        let (name, allocations) = crate::row::carrier_tests::counted(|| {
            ColumnKey::name_in_memory(&memory, region, "Δrink")
        });
        let name = name?;
        assert_eq!(allocations, 0);
        assert_eq!(name.name(), Some("Δrink"));
        drop(name);
        assert_eq!(memory.usage(region)?.active_allocations, 0);
        let prepared = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .prepare()?
        .seal();
        let (refused, allocations) = crate::row::carrier_tests::counted(|| {
            ColumnKey::name_in_memory(&prepared, region, "dynamic")
        });
        assert_eq!(allocations, 0);
        assert!(matches!(refused, Err(MemoryError::PreparedOnly)));
        let row = sqlx::TursoRow::default();
        let (errors, allocations) = crate::row::carrier_tests::counted(|| {
            (
                crate::native_column_ref::<i64>(&row, "missing"),
                crate::native_column_ref::<i64>(&row, 0_usize),
            )
        });
        assert_eq!(allocations, 0);
        assert!(matches!(
            errors.0,
            Err(RowError::MissingColumn(ColumnKey::Name("missing")))
        ));
        assert!(matches!(
            errors.1,
            Err(RowError::MissingColumn(ColumnKey::Ordinal(0)))
        ));
        Ok(())
    }
    #[test]
    /// Verify that all three column identity forms retain diagnostic text without global copies.
    fn static_ordinal_and_regional_error_labels_preserve_text_without_global_copies()
    -> Result<(), MemoryError> {
        let region = RegionId(0);
        let total = Bytes::new(1024 * 1024);
        let memory = MemoryPlan::new(
            total,
            &[Partition {
                id: region,
                capacity: total,
            }],
        )?
        .metadata(region)?
        .prepare()?;
        let source = String::from("driñk\"\\");
        let (name, allocations) =
            crate::row::carrier_tests::counted(|| ColumnKey::name_in(&memory, region, &source));
        let name = name?;
        assert_eq!(allocations, 0);
        let original = memory.usage(region)?.active_allocations;
        assert_eq!(
            original, 2,
            "text bytes and the exact regional owner header"
        );
        let (aliases, allocations) = crate::row::carrier_tests::counted(|| {
            Ok::<_, MemoryError>((
                name.try_clone()?,
                name.try_clone()?,
                ColumnKey::Ordinal(usize::MAX),
                ColumnKey::from("drink"),
            ))
        });
        let aliases = aliases?;
        assert_eq!(allocations, 0);
        assert_eq!(aliases.0.name(), Some(source.as_str()));
        assert_eq!(format!("{:?}", aliases.1), format!("{source:?}"));
        assert_eq!(format!("{:?}", aliases.2), format!("\"[{}]\"", usize::MAX));
        let root = memory.seal();
        drop(source);
        drop(name);
        let (first, last, ordinal, static_name) = aliases;
        drop(first);
        drop(ordinal);
        drop(static_name);
        assert_eq!(root.usage(region)?.active_allocations, original);
        let allocations = std::thread::spawn(move || {
            assert_eq!(last.name(), Some("driñk\"\\"));
            crate::row::carrier_tests::counted(|| drop(last)).1
        })
        .join()
        .map_err(|_| MemoryError::UnsupportedRunContract)?;
        assert_eq!(allocations, 0);
        assert_eq!(root.usage(region)?.active_allocations, 0);
        Ok(())
    }
}
