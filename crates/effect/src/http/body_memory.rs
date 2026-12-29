//! Affine full-body read buffers and retained immutable byte/text results.
use crate::Defect;
use crate::memory::{
    Buffer, Bytes, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotId, SlotLease, SlotPool,
    Text,
};

#[derive(Clone, Copy, Debug)]
/// Bounds for simultaneously retained full-body results and each result's bytes.
pub struct HttpBodyMemoryCapacity {
    /// Number of full-body buffers available for reads and retained results.
    pub retained_bodies: usize,
    /// Maximum bytes stored by each full-body buffer.
    pub body_bytes: usize,
}
/// Mutable bytes or validated UTF-8 stored in a retained body cell.
enum Data {
    /// Body buffer available for reading or validated as raw bytes.
    Bytes(Buffer<'static>),
    /// Body buffer validated as UTF-8 without copying its backing.
    Text(Text<'static>),
}
/// Reusable body cell whose backing changes representation in place.
struct Cell {
    /// Backing storage, temporarily absent during representation conversion.
    data: Option<Data>,
}
impl Cell {
    /// Restore empty mutable byte storage before returning the cell to reuse.
    fn clear(&mut self) -> Result<(), MemoryError> {
        let data = self
            .data
            .take()
            .ok_or(MemoryError::UnsupportedRunContract)?;
        let mut bytes = match data {
            Data::Bytes(bytes) => bytes,
            Data::Text(text) => text.into_buffer(),
        };
        bytes.clear();
        self.data = Some(Data::Bytes(bytes));
        Ok(())
    }
    /// Borrow bytes from either the raw or validated text representation.
    fn bytes(&self) -> Result<&[u8], MemoryError> {
        match self.data.as_ref() {
            Some(Data::Bytes(bytes)) => Ok(bytes.as_slice()),
            Some(Data::Text(text)) => Ok(text.as_str().as_bytes()),
            None => Err(MemoryError::UnsupportedRunContract),
        }
    }
}
/// Prepared pool supplying full-body read quotas and retained result owners.
pub struct HttpBodyMemory {
    /// Pool retaining each body cell and its fixed byte backing.
    cells: SlotPool<'static, Cell>,
}
impl HttpBodyMemory {
    /// All actual byte-cell controls and backing,
    /// before region allocator headers and alignment padding.
    /// # Errors
    /// Returns layout or arithmetic overflow errors when the requested capacities cannot be represented.
    pub fn storage_bytes(capacity: HttpBodyMemoryCapacity) -> Result<Bytes, MemoryError> {
        let bytes = std::alloc::Layout::array::<u8>(capacity.body_bytes)
            .map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<Cell>::storage_bytes(capacity.retained_bodies)?
            .checked_add(Bytes::new(bytes.size()).checked_mul(capacity.retained_bodies)?)
    }
    /// # Errors
    /// Returns invalid demand, regional allocation, or pool preparation errors before returning the memory descriptor.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: HttpBodyMemoryCapacity,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes(capacity)?;
        Ok(Self {
            cells: memory.slots(region, capacity.retained_bodies, |_| {
                Ok(Cell {
                    data: Some(Data::Bytes(
                        memory.buffer(region, Bytes::new(capacity.body_bytes))?,
                    )),
                })
            })?,
        })
    }
    /// # Errors
    /// Returns an ownership admission error if the regional pool or retained body cannot retain another owner.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            cells: self.cells.try_clone()?,
        })
    }
    /// Admit a cleared body token and authority identifying the exact selected cell.
    pub(crate) fn reserve_read(&self) -> Result<(HttpBodyStorage, ReadAuthority), MemoryError> {
        let pool = self.cells.try_clone()?;
        let mut cell = self.cells.checkout()?;
        cell.clear()?;
        let id = cell.id();
        Ok((
            HttpBodyStorage { cell: Some(cell) },
            ReadAuthority { pool, id },
        ))
    }
}
/// A physical full-body byte quota admitted before calling `HttpBody::read`. The
/// provider fills and returns this exact token; it cannot grow its backing.
pub struct HttpBodyStorage {
    /// Exclusive body cell transferred to a provider and consumed on completion.
    cell: Option<SlotLease<'static, Cell>>,
}
impl HttpBodyStorage {
    /// Borrow mutable byte backing only while the token owns an unconverted cell.
    fn buffer_mut(&mut self) -> Result<&mut Buffer<'static>, MemoryError> {
        match self.cell.as_mut().and_then(|cell| cell.data.as_mut()) {
            Some(Data::Bytes(bytes)) => Ok(bytes),
            _ => Err(MemoryError::UnsupportedRunContract),
        }
    }
    /// # Errors
    /// Returns buffer capacity or length errors, or `UnsupportedRunContract` if this token has no mutable byte buffer.
    pub fn append(&mut self, bytes: &[u8]) -> Result<(), MemoryError> {
        self.buffer_mut()?.extend_from_slice(bytes)
    }
    /// # Errors
    /// Returns `UnsupportedRunContract` if the token or retained cell has no readable byte storage.
    pub fn as_slice(&self) -> Result<&[u8], MemoryError> {
        self.cell
            .as_ref()
            .ok_or(MemoryError::UnsupportedRunContract)?
            .bytes()
    }
    /// # Errors
    /// Returns `UnsupportedRunContract` if this token has no mutable byte buffer.
    pub fn capacity(&self) -> Result<Bytes, MemoryError> {
        match self.cell.as_ref().and_then(|cell| cell.data.as_ref()) {
            Some(Data::Bytes(bytes)) => Ok(bytes.capacity()),
            _ => Err(MemoryError::UnsupportedRunContract),
        }
    }
    #[cfg(test)]
    /// Convert the read token into a retained immutable byte result for tests.
    pub(crate) fn finish_bytes(mut self) -> Result<HttpBodyBytes, MemoryError> {
        let cell = self
            .cell
            .take()
            .ok_or(MemoryError::UnsupportedRunContract)?;
        Ok(HttpBodyBytes(Owner(Some(cell.share()))))
    }
    /// Validate UTF-8 in place, preserving the byte token if validation fails.
    pub(crate) fn finish_text(mut self) -> Result<HttpBodyText, TextFailure> {
        let cell = self
            .cell
            .as_mut()
            .ok_or(TextFailure::Memory(MemoryError::UnsupportedRunContract))?;
        let data = cell
            .data
            .take()
            .ok_or(TextFailure::Memory(MemoryError::UnsupportedRunContract))?;
        let bytes = match data {
            Data::Bytes(bytes) => bytes,
            Data::Text(text) => {
                cell.data = Some(Data::Text(text));
                return Err(TextFailure::Memory(MemoryError::UnsupportedRunContract));
            }
        };
        match Text::try_from_buffer(bytes) {
            Ok(text) => {
                cell.data = Some(Data::Text(text));
                let cell = self
                    .cell
                    .take()
                    .ok_or(TextFailure::Memory(MemoryError::UnsupportedRunContract))?;
                Ok(HttpBodyText(Owner(Some(cell.share()))))
            }
            Err((error, bytes)) => {
                cell.data = Some(Data::Bytes(bytes));
                Err(TextFailure::Utf8 { error, body: self })
            }
        }
    }
}
impl Drop for HttpBodyStorage {
    fn drop(&mut self) {
        if let Some(cell) = self.cell.as_mut() {
            let _ = cell.clear();
        }
    }
}
/// Identity witness used to reject a provider returning a different body token.
pub struct ReadAuthority {
    /// Pool that admitted the expected body cell.
    pool: SlotPool<'static, Cell>,
    /// Generation-aware identity of the exact body cell admitted for this read.
    id: SlotId,
}
impl ReadAuthority {
    /// Check that a returned token belongs to this read's pool and slot generation.
    pub(crate) fn accepts(&self, body: &HttpBodyStorage) -> bool {
        body.cell
            .as_ref()
            .is_some_and(|cell| cell.belongs_to(&self.pool) && cell.id() == self.id)
    }
}
/// Text conversion failure retaining invalid UTF-8 bytes for inspection.
pub enum TextFailure {
    /// Physical admission or invalid ownership state prevented the operation.
    Memory(MemoryError),
    /// UTF-8 validation failed while the original body token remains available.
    Utf8 {
        /// Validation error identifying the invalid UTF-8 sequence.
        error: std::str::Utf8Error,
        /// Original body token retaining the bytes that failed validation.
        body: HttpBodyStorage,
    },
}
/// Native provider errors retain memory admission separately from defects.
#[derive(Debug)]
pub enum HttpBodyReadError {
    /// Physical admission or invalid ownership state prevented the operation.
    Memory(MemoryError),
    /// Provider failure represented as a runtime defect.
    Defect(Defect),
}
impl From<MemoryError> for HttpBodyReadError {
    fn from(error: MemoryError) -> Self {
        Self::Memory(error)
    }
}
impl From<Defect> for HttpBodyReadError {
    fn from(defect: Defect) -> Self {
        Self::Defect(defect)
    }
}
/// Shared retained body cell, released when its final byte or text alias retires.
struct Owner(Option<SharedSlot<'static, Cell>>);
impl Owner {
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self(
            self.0.as_ref().map(SharedSlot::try_clone).transpose()?,
        ))
    }
    fn cell(&self) -> Result<&Cell, MemoryError> {
        self.0.as_deref().ok_or(MemoryError::UnsupportedRunContract)
    }
}
impl Drop for Owner {
    fn drop(&mut self) {
        if let Some(cell) = self.0.take()
            && let Some(mut cell) = cell.into_last()
        {
            let _ = cell.clear();
        }
    }
}
/// Retains the actual physical body cell after response retirement.
pub struct HttpBodyBytes(Owner);
impl HttpBodyBytes {
    /// # Errors
    /// Returns an ownership admission error if the regional pool or retained body cannot retain another owner.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self(self.0.try_clone()?))
    }
    /// # Errors
    /// Returns `UnsupportedRunContract` if the token or retained cell has no readable byte storage.
    pub fn as_slice(&self) -> Result<&[u8], MemoryError> {
        self.0.cell()?.bytes()
    }
}
/// Validated UTF-8 over the same full-body allocation, with no String copy.
pub struct HttpBodyText(Owner);
impl HttpBodyText {
    /// # Errors
    /// Returns an ownership admission error if the regional pool or retained body cannot retain another owner.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self(self.0.try_clone()?))
    }
    /// # Errors
    /// Returns `UnsupportedRunContract` if the retained cell does not contain validated text.
    pub fn as_str(&self) -> Result<&str, MemoryError> {
        match self.0.cell()?.data.as_ref() {
            Some(Data::Text(text)) => Ok(text.as_str()),
            _ => Err(MemoryError::UnsupportedRunContract),
        }
    }
    /// # Errors
    /// Returns an ownership admission error if the body cell cannot retain another owner.
    pub fn try_bytes(&self) -> Result<HttpBodyBytes, MemoryError> {
        Ok(HttpBodyBytes(self.0.try_clone()?))
    }
}

impl std::fmt::Debug for HttpBodyBytes {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_tuple("HttpBodyBytes")
            .field(&self.as_slice())
            .finish()
    }
}
impl std::fmt::Debug for HttpBodyText {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_tuple("HttpBodyText").field(&self.as_str()).finish()
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use crate::memory::{MemoryPlan, Partition};
    use crate::telemetry::counted_test_allocations;
    #[test]
    fn body_quota_and_validated_text_share_one_retained_allocation()
    -> Result<(), Box<dyn std::error::Error>> {
        let (bodies, diagnostics, memory) = prepare_body_fixtures()?;
        let _sealed = memory.seal();
        let (_, positive) = counted_test_allocations(|| std::hint::black_box(Box::new(1usize)));
        assert!(positive > 0);
        let old_authority = exercise_valid_body_text(&bodies, &diagnostics)?;
        exercise_invalid_body_utf8(&bodies, &diagnostics, &old_authority)?;
        let (empty, _) = bodies.reserve_read()?;
        assert_eq!(empty.as_slice()?, &[] as &[u8]);
        drop(empty);
        Ok(())
    }

    fn prepare_body_fixtures()
    -> Result<(HttpBodyMemory, crate::PreparedUtf8DiagnosticPool, crate::memory::PreparedMemory<'static>), Box<dyn std::error::Error>> {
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
        let (bodies, allocations) = counted_test_allocations(|| {
            HttpBodyMemory::prepare(
                &memory,
                region,
                HttpBodyMemoryCapacity {
                    retained_bodies: 1,
                    body_bytes: 8,
                },
            )
        });
        let bodies = bodies?;
        assert_eq!(allocations, 0);
        let diagnostics = crate::PreparedUtf8DiagnosticPool::prepare(&memory, region, 1)?;
        Ok((bodies, diagnostics, memory))
    }

    fn exercise_valid_body_text(
        bodies: &HttpBodyMemory,
        diagnostics: &crate::PreparedUtf8DiagnosticPool,
    ) -> Result<ReadAuthority, Box<dyn std::error::Error>> {
        let (result, allocations) = counted_test_allocations(|| {
            let diagnostic = diagnostics.try_reserve()?;
            let (mut body, authority) = bodies.reserve_read()?;
            assert!(authority.accepts(&body));
            body.append("é body".as_bytes())?;
            let address = body.as_slice()?.as_ptr();
            assert!(matches!(
                body.append(b"too large"),
                Err(MemoryError::ValueTooLarge { .. })
            ));
            assert_eq!(body.as_slice()?, "é body".as_bytes());
            let text = match body.finish_text() {
                Ok(text) => text,
                Err(TextFailure::Memory(error)) => return Err(error),
                Err(TextFailure::Utf8 { error, body }) => {
                    let _ = diagnostic.capture(error)?;
                    drop(body);
                    return Err(MemoryError::UnsupportedRunContract);
                }
            };
            drop(diagnostic);
            assert_eq!(text.as_str()?, "é body");
            assert_eq!(text.as_str()?.as_ptr(), address);
            let bytes = text.try_bytes()?;
            assert_eq!(bytes.as_slice()?.as_ptr(), address);
            let alias = text.try_clone()?;
            drop(text);
            drop(bytes);
            assert!(matches!(bodies.reserve_read(), Err(MemoryError::NoSlot)));
            Ok::<_, MemoryError>((alias, authority))
        });
        let (alias, old_authority) = result?;
        assert_eq!(allocations, 0);
        let allocations = std::thread::spawn(move || counted_test_allocations(|| drop(alias)).1)
            .join()
            .map_err(|_| "body retirement panicked")?;
        assert_eq!(allocations, 0);
        Ok(old_authority)
    }

    fn exercise_invalid_body_utf8(
        bodies: &HttpBodyMemory,
        diagnostics: &crate::PreparedUtf8DiagnosticPool,
        old_authority: &ReadAuthority,
    ) -> Result<(), Box<dyn std::error::Error>> {
        let invalid = [0xf0u8, 0x90];
        let expected = std::str::from_utf8(std::hint::black_box(&invalid))
            .err()
            .ok_or("UTF8 fixture accepted")?
            .to_string();
        let (result, allocations) = counted_test_allocations(|| {
            let diagnostic = diagnostics.try_reserve()?;
            let (mut body, authority) = bodies.reserve_read()?;
            assert!(!old_authority.accepts(&body));
            assert!(authority.accepts(&body));
            assert_eq!(body.as_slice()?, &[] as &[u8]);
            body.append(&invalid)?;
            let (error, body) = match body.finish_text() {
                Err(TextFailure::Utf8 { error, body }) => (error, body),
                Err(TextFailure::Memory(error)) => return Err(error),
                Ok(_) => return Err(MemoryError::UnsupportedRunContract),
            };
            assert_eq!(body.as_slice()?, invalid);
            assert!(
                matches!(bodies.reserve_read(), Err(MemoryError::NoSlot)),
                "original bytes retired before diagnostic capture"
            );
            let defect = diagnostic.capture(error)?;
            drop(body);
            assert_eq!(defect.message(), expected);
            assert_eq!(defect.utf8_error(), Some(error));
            assert!(matches!(
                diagnostics.try_reserve(),
                Err(MemoryError::NoSlot)
            ));
            let (mut raw, _) = bodies.reserve_read()?;
            raw.append(&invalid)?;
            let raw = raw.finish_bytes()?;
            assert_eq!(raw.as_slice()?, invalid);
            drop(raw);
            Ok::<_, MemoryError>(defect)
        });
        let defect = result?;
        assert_eq!(allocations, 0);
        drop(defect);
        Ok(())
    }
}
