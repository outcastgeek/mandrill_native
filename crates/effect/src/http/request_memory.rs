//! Caller-provisioned immutable request payloads; no native owner fallback.
use super::{HttpHeaders, HttpMethod, HttpRequest, RequestOptions};
use crate::memory::{
    Bytes, MemoryError, PreparedMemory, RegionAllocator, RegionId, SharedSlot, SlotPool,
};

/// Each payload quota is selected independently by the composition root.
#[derive(Clone, Copy, Debug)]
pub struct HttpRequestMemoryCapacity {
    /// Number of independently retained URL buffers.
    pub urls: usize,
    /// Maximum UTF-8 bytes in one URL buffer.
    pub url_bytes: usize,
    /// Number of independently retained extension-method buffers.
    pub extension_methods: usize,
    /// Maximum bytes in one extension method token.
    pub extension_method_bytes: usize,
    /// Number of independently retained request body buffers.
    pub bodies: usize,
    /// Maximum bytes in one request body.
    pub body_bytes: usize,
}
/// Fixed byte backing shared by the prepared request payload pools.
struct Cell {
    values: Vec<u8, RegionAllocator<'static>>,
    limit: usize,
}
impl Cell {
    fn prepare(allocator: RegionAllocator<'static>, limit: usize) -> Result<Self, MemoryError> {
        Ok(Self {
            values: allocator.vector(limit)?,
            limit,
        })
    }
    const fn capacity(&self) -> usize {
        self.limit
    }
    fn as_slice(&self) -> &[u8] {
        &self.values
    }
    fn clear(&mut self) {
        self.values.clear();
    }
    fn extend_from_slice_reserved(&mut self, bytes: &[u8]) {
        self.values.extend_from_slice(bytes);
    }
}
/// Prepared pools for immutable request URLs, extension methods, and body payloads.
pub struct HttpRequestMemory {
    /// Prepared storage for retained URL text.
    urls: SlotPool<'static, Cell>,
    /// Prepared storage for extension method tokens.
    methods: SlotPool<'static, Cell>,
    /// Prepared storage for retained request body bytes.
    bodies: SlotPool<'static, Cell>,
}
impl HttpRequestMemory {
    /// Exact region payload layouts for three slot controls/cells and their
    /// resident byte vectors, before allocator headers and alignment padding.
    /// # Errors
    /// Returns layout or arithmetic overflow errors when the requested capacities cannot be represented.
    pub fn storage_bytes(capacity: HttpRequestMemoryCapacity) -> Result<Bytes, MemoryError> {
        let mut total = Bytes::new(0);
        for (slots, bytes) in [
            (capacity.urls, capacity.url_bytes),
            (capacity.extension_methods, capacity.extension_method_bytes),
            (capacity.bodies, capacity.body_bytes),
        ] {
            let layout =
                std::alloc::Layout::array::<u8>(bytes).map_err(|_| MemoryError::InvalidLayout)?;
            total = total
                .checked_add(SlotPool::<Cell>::storage_bytes(slots)?)?
                .checked_add(Bytes::new(layout.size()).checked_mul(slots)?)?;
        }
        Ok(total)
    }
    /// # Errors
    /// Returns invalid demand, regional allocation, or pool preparation errors before returning the memory descriptor.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: HttpRequestMemoryCapacity,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes(capacity)?;
        Ok(Self {
            urls: memory.slots(region, capacity.urls, |_| {
                Cell::prepare(memory.allocator(region)?, capacity.url_bytes)
            })?,
            methods: memory.slots(region, capacity.extension_methods, |_| {
                Cell::prepare(memory.allocator(region)?, capacity.extension_method_bytes)
            })?,
            bodies: memory.slots(region, capacity.bodies, |_| {
                Cell::prepare(memory.allocator(region)?, capacity.body_bytes)
            })?,
        })
    }
    /// # Errors
    /// Returns an ownership admission error if a regional pool or payload cannot retain another owner.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            urls: self.urls.try_clone()?,
            methods: self.methods.try_clone()?,
            bodies: self.bodies.try_clone()?,
        })
    }
    /// # Errors
    /// Returns slot admission refusal or `ValueTooLarge` if the URL exceeds its selected byte capacity.
    pub fn url(&self, value: &str) -> Result<HttpRequestText, MemoryError> {
        Ok(HttpRequestText(Payload::copy(
            &self.urls,
            value.as_bytes(),
        )?))
    }
    /// Assemble a complete URL directly in its selected immutable cell.
    /// All byte counts are admitted before copying any part.
    /// # Errors
    /// Returns length overflow, slot admission refusal, or `ValueTooLarge` before copying any URL parts.
    pub fn url_parts(&self, parts: &[&str]) -> Result<HttpRequestText, MemoryError> {
        let length = parts.iter().try_fold(0usize, |length, part| {
            length
                .checked_add(part.len())
                .ok_or(MemoryError::ArithmeticOverflow)
        })?;
        let mut cell = self.urls.checkout()?;
        if length > cell.capacity() {
            return Err(MemoryError::ValueTooLarge {
                requested: Bytes::new(length),
                capacity: Bytes::new(cell.capacity()),
            });
        }
        cell.clear();
        for part in parts {
            cell.extend_from_slice_reserved(part.as_bytes());
        }
        Ok(HttpRequestText(Payload(Some(cell.share()))))
    }
    /// # Errors
    /// Returns slot admission refusal or `ValueTooLarge` if the method exceeds its selected byte capacity.
    pub fn extension_method(&self, value: &str) -> Result<HttpMethod, MemoryError> {
        Ok(HttpMethod::Extension(HttpRequestText(Payload::copy(
            &self.methods,
            value.as_bytes(),
        )?)))
    }
    /// # Errors
    /// Returns slot admission refusal or `ValueTooLarge` if the body exceeds its selected byte capacity.
    pub fn body(&self, value: &[u8]) -> Result<HttpRequestBytes, MemoryError> {
        Ok(HttpRequestBytes(Payload::copy(&self.bodies, value)?))
    }
    /// Fully stage all payloads before returning a request to its transport.
    /// # Errors
    /// Returns URL or body admission errors; any partially staged payloads are retired on refusal.
    pub fn request(
        &self,
        url: &str,
        method: HttpMethod,
        headers: HttpHeaders,
        body: Option<&[u8]>,
    ) -> Result<HttpRequest, MemoryError> {
        let url = self.url(url)?;
        let body = body.map(|bytes| self.body(bytes)).transpose()?;
        Ok(HttpRequest {
            url,
            options: RequestOptions {
                method,
                headers,
                body,
            },
        })
    }
}
struct Payload(Option<SharedSlot<'static, Cell>>);
impl Payload {
    fn copy(pool: &SlotPool<'static, Cell>, value: &[u8]) -> Result<Self, MemoryError> {
        let mut cell = pool.checkout()?;
        if value.len() > cell.capacity() {
            return Err(MemoryError::ValueTooLarge {
                requested: Bytes::new(value.len()),
                capacity: Bytes::new(cell.capacity()),
            });
        }
        // Final-owner retirement clears every prior value; no aliases exist
        // while this unique lease copies the complete input.
        cell.clear();
        cell.extend_from_slice_reserved(value);
        Ok(Self(Some(cell.share())))
    }
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self(
            self.0.as_ref().map(SharedSlot::try_clone).transpose()?,
        ))
    }
    fn bytes(&self) -> &[u8] {
        self.0.as_ref().map_or(&[], |cell| cell.as_slice())
    }
}
impl Drop for Payload {
    fn drop(&mut self) {
        if let Some(cell) = self.0.take()
            && let Some(mut cell) = cell.into_last()
        {
            cell.clear();
        }
    }
}
/// A complete UTF-8 request field retaining its exact regional cell.
pub struct HttpRequestText(Payload);
impl HttpRequestText {
    /// # Errors
    /// Returns an ownership admission error if a regional pool or payload cannot retain another owner.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self(self.0.try_clone()?))
    }
}
impl std::ops::Deref for HttpRequestText {
    type Target = str;
    fn deref(&self) -> &str {
        // SAFETY: only url/extension_method construct this type, copying complete
        // str inputs before immutable sharing; no mutable views are exposed.
        unsafe { std::str::from_utf8_unchecked(self.0.bytes()) }
    }
}
impl AsRef<str> for HttpRequestText {
    fn as_ref(&self) -> &str {
        self
    }
}
impl std::fmt::Display for HttpRequestText {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        std::fmt::Display::fmt(&**self, f)
    }
}
impl std::fmt::Debug for HttpRequestText {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        std::fmt::Debug::fmt(&**self, f)
    }
}
impl PartialEq for HttpRequestText {
    fn eq(&self, other: &Self) -> bool {
        **self == **other
    }
}
impl Eq for HttpRequestText {}
/// Immutable request bytes retain capacity until their final checked alias.
pub struct HttpRequestBytes(Payload);
impl HttpRequestBytes {
    /// # Errors
    /// Returns an ownership admission error if a regional pool or payload cannot retain another owner.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self(self.0.try_clone()?))
    }
}
impl std::ops::Deref for HttpRequestBytes {
    type Target = [u8];
    fn deref(&self) -> &[u8] {
        self.0.bytes()
    }
}
impl AsRef<[u8]> for HttpRequestBytes {
    fn as_ref(&self) -> &[u8] {
        self
    }
}
impl std::fmt::Debug for HttpRequestBytes {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        std::fmt::Debug::fmt(&**self, f)
    }
}
impl PartialEq for HttpRequestBytes {
    fn eq(&self, other: &Self) -> bool {
        **self == **other
    }
}
impl Eq for HttpRequestBytes {}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::memory::{MemoryPlan, Partition};
    use crate::telemetry::counted_test_allocations;
    #[test]
    fn request_payload_quotas_stage_atomically_and_follow_last_owner()
    -> Result<(), Box<dyn std::error::Error>> {
        let (requests, headers, memory) = prepare_request_fixtures()?;
        let _sealed = memory.seal();
        let (_, positive) = counted_test_allocations(|| std::hint::black_box(Box::new(7usize)));
        assert!(positive > 0, "allocation counter positive control");
        let (result, allocations) =
            counted_test_allocations(|| exercise_request_quotas(&requests, &headers));
        let alias = result?;
        assert_eq!(
            allocations, 0,
            "cold request copy/clone/partial refusal allocated globally"
        );
        // A real cross-thread final drop returns the same three regional slots.
        let retirement_allocations =
            std::thread::spawn(move || counted_test_allocations(|| drop(alias)).1)
                .join()
                .map_err(|_| "cross-thread request drop panicked")?;
        assert_eq!(
            retirement_allocations, 0,
            "cross-thread final retirement allocated globally"
        );
        let (result, allocations) = counted_test_allocations(|| {
            let request = requests.request(
                "",
                requests.extension_method("")?,
                headers.try_clone()?,
                Some(&[]),
            )?;
            assert!(request.url.is_empty());
            assert!(
                request
                    .options
                    .body
                    .as_ref()
                    .is_some_and(|body| body.is_empty())
            );
            drop(request);
            Ok::<_, MemoryError>(())
        });
        result?;
        assert_eq!(allocations, 0);
        assert_eq!(headers.get("key"), Some("old"));
        Ok(())
    }

    fn prepare_request_fixtures() -> Result<
        (
            HttpRequestMemory,
            super::super::HttpHeaders,
            crate::memory::PreparedMemory<'static>,
        ),
        Box<dyn std::error::Error>,
    > {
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
        let capacity = HttpRequestMemoryCapacity {
            urls: 1,
            url_bytes: 8,
            extension_methods: 1,
            extension_method_bytes: 4,
            bodies: 1,
            body_bytes: 3,
        };
        assert!(HttpRequestMemory::storage_bytes(capacity)?.get() > 15);
        let (requests, allocations) =
            counted_test_allocations(|| HttpRequestMemory::prepare(&memory, region, capacity));
        let requests = requests?;
        assert_eq!(allocations, 0);
        let headers = super::super::HttpHeadersMemory::prepare(
            &memory,
            region,
            super::super::HttpHeadersCapacity {
                tables: 1,
                headers: 1,
                key_bytes: 4,
                value_bytes: 4,
            },
        )?;
        let mut fields = headers.builder()?;
        fields.insert("key", "old")?;
        let headers = fields.finish()?;
        Ok((requests, headers, memory))
    }

    fn assert_quota_refusals(
        requests: &HttpRequestMemory,
        headers: &super::super::HttpHeaders,
    ) -> Result<(), MemoryError> {
        let method = requests.extension_method("é")?;
        let body = requests.body(&[0, 255, 1])?;
        // Independent method/body owners do not occupy URL capacity.
        let url = requests.url("é/route")?;
        assert_eq!(&*url, "é/route");
        assert!(matches!(
            requests.extension_method(""),
            Err(MemoryError::NoSlot)
        ));
        assert!(matches!(requests.body(&[]), Err(MemoryError::NoSlot)));
        drop(url);
        let assembled = requests.url_parts(&["é", "/route"])?;
        assert_eq!(&*assembled, "é/route");
        drop(assembled);
        assert!(matches!(requests.url_parts(&["12345", "6789"]),
            Err(MemoryError::ValueTooLarge { requested, capacity })
                if requested == Bytes::new(9) && capacity == Bytes::new(8)));
        let empty = requests.url_parts(&[])?;
        assert!(empty.is_empty());
        drop(empty);
        // Body refusal retires the staged URL and the cloned header view.
        assert!(matches!(
            requests.request("staged", HttpMethod::Get, headers.try_clone()?, Some(&[])),
            Err(MemoryError::NoSlot)
        ));
        assert_eq!(headers.get("key"), Some("old"));
        let url = requests.url("")?;
        assert!(url.is_empty());
        drop(url);
        drop(method);
        drop(body);
        Ok(())
    }

    fn exercise_request_quotas(
        requests: &HttpRequestMemory,
        headers: &super::super::HttpHeaders,
    ) -> Result<HttpRequest, MemoryError> {
        assert_quota_refusals(requests, headers)?;
        assert!(matches!(
            requests.url("123456789"),
            Err(MemoryError::ValueTooLarge { .. })
        ));
        assert!(matches!(
            requests.extension_method("12345"),
            Err(MemoryError::ValueTooLarge { .. })
        ));
        assert!(matches!(
            requests.body(&[1, 2, 3, 4]),
            Err(MemoryError::ValueTooLarge { .. })
        ));
        let request = requests.request(
            "url",
            requests.extension_method("X")?,
            headers.try_clone()?,
            Some(&[]),
        )?;
        let alias = request.try_clone()?;
        drop(request);
        assert!(matches!(requests.url("url"), Err(MemoryError::NoSlot)));
        assert!(matches!(
            requests.extension_method("X"),
            Err(MemoryError::NoSlot)
        ));
        assert!(matches!(requests.body(&[]), Err(MemoryError::NoSlot)));
        Ok(alias)
    }
}
