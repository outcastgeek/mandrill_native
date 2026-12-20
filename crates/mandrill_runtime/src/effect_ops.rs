//! `crates/effect` core operations for `libmandrill_runtime`.
//!
//! Provides pure-Rust, regional-memory-backed core utilities exposed to SBCL/Coalton
//! through thin `extern "C"` wrappers in `lib.rs`:
//! - Regional JSON/wire buffer builder (`Buffer<'static>` in `REGION_EVENT_RING` + `serde_json`)
//! - Calendar `Cron` evaluator wrapping `effect::Cron`
//! - Bounded regional TTL cache backed strictly by caller entry/byte limits and `REGION_EVENT_RING`
//! - Environment config lookup, CSPRNG random bytes (`uuid::Uuid::new_v4` + `sha2::Sha256`),
//!   and `effect::MemoryMetricRecorder` counters/gauges/histograms
//! - Async outbound HTTP/1.1 client executed as a cancellable `Effect` task completing on `EventRing`

use crate::abi::{
    MandrillEvent, MandrillEventKind, MandrillHeaderPair, MandrillHttpClientRequest, MandrillStatus,
};
use crate::event_ring::EventRing;
use crate::memory::{REGION_EVENT_RING, REGION_SERVER, allocate_process_buffer};
use crate::runtime::MandrillRuntimeEnv;
use core::num::NonZeroUsize;
use core::time::Duration;
use effect::memory::{Buffer, Bytes, Memory, MemoryError};
use effect::{
    CalendarTransitionPolicy, Cancellation, Cron, CronEvalError, CronSearchBudget, DayMatch,
    Effect, Exit, FixedOffsetZone, GapPolicy, GaugeValue, MemoryMetricRecorder, MetricCapacity,
    MetricDescriptor, MetricDomain, MetricError, MetricKind, MetricLabels, MetricName,
    MetricRecorder, MetricSample, MetricValue, OverlapPolicy, UtcMillis, effect, effect_try_future,
};
use effect_tokio::RuntimeOwner;
use futures_util::future::{Either, select};
use http::header::{CONNECTION, CONTENT_LENGTH, HOST, HeaderName, HeaderValue, TRANSFER_ENCODING};
use http::uri::PathAndQuery;
use http::{Method, StatusCode, Uri};
use native_interop::BorrowedSlice;
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::io::Write as _;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Instant;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::TcpStream;
use uuid::Uuid;

/// Exact SI milliseconds per second.
const MILLIS_PER_SECOND: i64 = 1_000;
/// Exact SI seconds per minute.
const SECONDS_PER_MINUTE: i64 = 60;
/// Exact SI seconds per hour.
const SECONDS_PER_HOUR: i64 = 60 * 60;
/// Exact SI seconds per UTC civil day.
const SECONDS_PER_DAY: i64 = 24 * 60 * 60;
/// Exact SI milliseconds per minute.
const MILLIS_PER_MINUTE: i64 = SECONDS_PER_MINUTE * MILLIS_PER_SECOND;
/// Exact SI milliseconds per hour.
const MILLIS_PER_HOUR: i64 = SECONDS_PER_HOUR * MILLIS_PER_SECOND;
/// Exact SI milliseconds per UTC civil day.
const MILLIS_PER_DAY: i64 = SECONDS_PER_DAY * MILLIS_PER_SECOND;
/// Maximum Gregorian calendar gap in days between valid Feb 29 occurrences across a non-leap century
/// year (for example 2096-02-29 to 2104-02-29 spans 8 calendar years).
const MAX_GREGORIAN_LEAP_GAP_DAYS: usize = 8 * 366;
/// Maximum UTC calendar dates touched by a single-day search window plus `effect::Cron`'s
/// exact `+/- SECONDS_PER_DAY` scan padding (3 full 24h spans can touch at most 4 UTC dates).
const CRON_WINDOW_MAX_DATES: NonZeroUsize = NonZeroUsize::MIN.saturating_add(3);
/// Exact SI seconds per UTC civil day as `usize` for compile-time candidate bounds.
const SECONDS_PER_DAY_USIZE: usize = 24 * 60 * 60;
/// Maximum 1-second candidates inside `[after - 1d, through + 1d]` when `through - after <= 1d`.
const CRON_WINDOW_MAX_CANDIDATES: NonZeroUsize =
    NonZeroUsize::MIN.saturating_add(3 * SECONDS_PER_DAY_USIZE);
/// RFC 9110 section 4.2.3 authoritative default TCP port for the `http` URI scheme.
const HTTP_DEFAULT_PORT: u16 = 80;
/// SHA-256 digest length in bytes (FIPS 180-4).
const SHA256_DIGEST_BYTES: usize = 32;
/// Standard POSIX 4 KiB OS page / `PIPE_BUF` I/O read buffer chunk size.
const HTTP_IO_CHUNK_BYTES: usize = 4_096;

/// Process-wide monotonic domain-separation counter mixed into `random_bytes`.
static CSPRNG_COUNTER: AtomicU64 = AtomicU64::new(1);

/// Owned outbound HTTP/1.1 response retained in `EffectOpsState` until taken or released.
pub struct HttpClientResponse {
    /// HTTP status code (for example `200`, `404`).
    pub(crate) status_code: u16,
    /// Validated response headers in wire order.
    pub(crate) headers: Vec<(String, Vec<u8>)>,
    /// Decoded response body bytes (chunked transfer-coding decoded if present).
    pub(crate) body: Vec<u8>,
}

/// Active container nesting state inside a regional JSON builder.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum JsonContainer {
    /// Inside a JSON array `[...]`.
    Array {
        /// Number of elements emitted so far in this array.
        count: usize,
    },
    /// Inside a JSON object `{...}`.
    Object {
        /// Number of keys emitted so far in this object.
        count: usize,
        /// `true` after emitting `"key":`, awaiting the corresponding value.
        expect_value: bool,
    },
}

/// Incremental RFC 8259 JSON builder backed by a fixed regional `Buffer<'static>`.
struct RegionalJsonBuilder {
    /// Fixed regional byte buffer in `REGION_EVENT_RING`.
    buffer: Buffer<'static>,
    /// Open container stack (mathematically bounded by `buffer.capacity() / 2`).
    containers: Vec<JsonContainer>,
    /// Whether the single root JSON value has been started/written.
    root_written: bool,
    /// Poison flag set on structural or capacity refusal so partial JSON cannot finish.
    poisoned: bool,
}

/// `std::io::Write` adapter forwarding `serde_json` bytes directly into a regional `Buffer<'static>`.
struct BufferIoWriter<'a> {
    /// Destination regional buffer.
    buffer: &'a mut Buffer<'static>,
    /// Set if any write exceeded the fixed regional buffer capacity.
    overflowed: bool,
}

impl std::io::Write for BufferIoWriter<'_> {
    fn write(&mut self, data: &[u8]) -> std::io::Result<usize> {
        if self.buffer.extend_from_slice(data).is_ok() {
            Ok(data.len())
        } else {
            self.overflowed = true;
            Err(std::io::Error::new(
                std::io::ErrorKind::WriteZero,
                "regional json buffer capacity exceeded",
            ))
        }
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

impl RegionalJsonBuilder {
    /// Create a fresh builder over an allocated regional `Buffer<'static>`.
    const fn new(buffer: Buffer<'static>) -> Self {
        Self {
            buffer,
            containers: Vec::new(),
            root_written: false,
            poisoned: false,
        }
    }

    /// Validate that a JSON value may be emitted at the current grammar position.
    fn prepare_value_slot(&self) -> Result<bool, MandrillStatus> {
        if self.poisoned {
            return Err(MandrillStatus::ProtocolError);
        }
        match self.containers.last() {
            None => {
                if self.root_written {
                    Err(MandrillStatus::ProtocolError)
                } else {
                    Ok(false)
                }
            }
            Some(JsonContainer::Array { count }) => Ok(*count > 0),
            Some(JsonContainer::Object {
                expect_value: true, ..
            }) => Ok(false),
            Some(JsonContainer::Object {
                expect_value: false,
                ..
            }) => Err(MandrillStatus::ProtocolError),
        }
    }

    /// Advance container/root grammar state after emitting a value or opening a container.
    fn commit_value_slot(&mut self) {
        match self.containers.last_mut() {
            None => {
                self.root_written = true;
            }
            Some(JsonContainer::Array { count }) => {
                *count = count.saturating_add(1);
            }
            Some(JsonContainer::Object { expect_value, .. }) => {
                *expect_value = false;
            }
        }
    }

    /// Open an object (`{`) or array (`[`) container transactionally.
    fn begin_container(&mut self, open_byte: &[u8], container: JsonContainer) -> MandrillStatus {
        let needs_comma = match self.prepare_value_slot() {
            Ok(comma) => comma,
            Err(status) => {
                self.poisoned = true;
                return status;
            }
        };
        if self.containers.try_reserve(1).is_err() {
            self.poisoned = true;
            return MandrillStatus::MemoryUnderbudget;
        }
        let saved_len = self.buffer.len();
        if needs_comma && self.buffer.extend_from_slice(b",").is_err() {
            self.buffer.truncate(saved_len);
            self.poisoned = true;
            return MandrillStatus::MemoryUnderbudget;
        }
        if self.buffer.extend_from_slice(open_byte).is_err() {
            self.buffer.truncate(saved_len);
            self.poisoned = true;
            return MandrillStatus::MemoryUnderbudget;
        }
        self.commit_value_slot();
        self.containers.push(container);
        MandrillStatus::Ok
    }

    /// Close an object (`}`).
    fn end_object(&mut self) -> MandrillStatus {
        if self.poisoned {
            return MandrillStatus::ProtocolError;
        }
        if !matches!(
            self.containers.last(),
            Some(JsonContainer::Object {
                expect_value: false,
                ..
            })
        ) {
            self.poisoned = true;
            return MandrillStatus::ProtocolError;
        }
        if self.buffer.extend_from_slice(b"}").is_err() {
            self.poisoned = true;
            return MandrillStatus::MemoryUnderbudget;
        }
        let _ = self.containers.pop();
        MandrillStatus::Ok
    }

    /// Close an array (`]`).
    fn end_array(&mut self) -> MandrillStatus {
        if self.poisoned {
            return MandrillStatus::ProtocolError;
        }
        if !matches!(self.containers.last(), Some(JsonContainer::Array { .. })) {
            self.poisoned = true;
            return MandrillStatus::ProtocolError;
        }
        if self.buffer.extend_from_slice(b"]").is_err() {
            self.poisoned = true;
            return MandrillStatus::MemoryUnderbudget;
        }
        let _ = self.containers.pop();
        MandrillStatus::Ok
    }

    /// Write an escaped object member key followed by `:` inside an open object.
    fn write_key(&mut self, key: &str) -> MandrillStatus {
        if self.poisoned {
            return MandrillStatus::ProtocolError;
        }
        let Some(JsonContainer::Object {
            count,
            expect_value: false,
        }) = self.containers.last().copied()
        else {
            self.poisoned = true;
            return MandrillStatus::ProtocolError;
        };
        let saved_len = self.buffer.len();
        if count > 0 && self.buffer.extend_from_slice(b",").is_err() {
            self.buffer.truncate(saved_len);
            self.poisoned = true;
            return MandrillStatus::MemoryUnderbudget;
        }
        let mut sink = BufferIoWriter {
            buffer: &mut self.buffer,
            overflowed: false,
        };
        if serde_json::to_writer(&mut sink, key).is_err() {
            let overflowed = sink.overflowed;
            self.buffer.truncate(saved_len);
            self.poisoned = true;
            return if overflowed {
                MandrillStatus::MemoryUnderbudget
            } else {
                MandrillStatus::ProtocolError
            };
        }
        if self.buffer.extend_from_slice(b":").is_err() {
            self.buffer.truncate(saved_len);
            self.poisoned = true;
            return MandrillStatus::MemoryUnderbudget;
        }
        if let Some(JsonContainer::Object {
            count: obj_count,
            expect_value,
        }) = self.containers.last_mut()
        {
            *obj_count = obj_count.saturating_add(1);
            *expect_value = true;
        }
        MandrillStatus::Ok
    }

    /// Write one serialized JSON primitive via `serde_json::to_writer` into the regional buffer.
    fn write_value(
        &mut self,
        write_fn: impl FnOnce(&mut BufferIoWriter<'_>) -> serde_json::Result<()>,
    ) -> MandrillStatus {
        let needs_comma = match self.prepare_value_slot() {
            Ok(comma) => comma,
            Err(status) => {
                self.poisoned = true;
                return status;
            }
        };
        let saved_len = self.buffer.len();
        if needs_comma && self.buffer.extend_from_slice(b",").is_err() {
            self.buffer.truncate(saved_len);
            self.poisoned = true;
            return MandrillStatus::MemoryUnderbudget;
        }
        let mut sink = BufferIoWriter {
            buffer: &mut self.buffer,
            overflowed: false,
        };
        if write_fn(&mut sink).is_err() {
            let overflowed = sink.overflowed;
            self.buffer.truncate(saved_len);
            self.poisoned = true;
            return if overflowed {
                MandrillStatus::MemoryUnderbudget
            } else {
                MandrillStatus::ProtocolError
            };
        }
        self.commit_value_slot();
        MandrillStatus::Ok
    }

    /// Check whether this builder holds one complete, unpoisoned JSON document.
    const fn is_complete(&self) -> bool {
        !self.poisoned && self.root_written && self.containers.is_empty()
    }
}

/// Caller-supplied explicit bounds for the regional TTL cache.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct CacheLimits {
    /// Maximum simultaneous live cache entries.
    max_entries: usize,
    /// Maximum cumulative `key.len() + value.len()` bytes across live entries.
    max_total_bytes: usize,
}

/// Single entry inside the bounded regional TTL cache.
struct CacheEntry {
    /// Cached payload bytes stored in `REGION_EVENT_RING`.
    value: Buffer<'static>,
    /// Monotonic expiration instant.
    expires_at: Instant,
    /// Exact accounted bytes (`key.len() + value.len()`).
    accounted_bytes: usize,
}

/// Synchronized state for the bounded regional TTL cache.
struct RegionalTtlCache {
    /// Caller-supplied limits (`None` until explicitly configured via `cache_configure`).
    limits: Option<CacheLimits>,
    /// Live entries keyed by exact byte key.
    entries: BTreeMap<Vec<u8>, CacheEntry>,
    /// Current sum of `accounted_bytes` across `entries`.
    used_bytes: usize,
}

impl RegionalTtlCache {
    /// Construct an empty, unconfigured regional TTL cache (zero magic defaults).
    const fn new() -> Self {
        Self {
            limits: None,
            entries: BTreeMap::new(),
            used_bytes: 0,
        }
    }

    /// Evict all entries whose TTL has elapsed at `now`, returning their regional buffers immediately.
    fn evict_expired(&mut self, now: Instant) {
        let mut reclaimed: usize = 0;
        self.entries.retain(|_, entry| {
            if now >= entry.expires_at {
                reclaimed = reclaimed.saturating_add(entry.accounted_bytes);
                false
            } else {
                true
            }
        });
        self.used_bytes = self.used_bytes.saturating_sub(reclaimed);
    }

    /// Drop every cached entry and return 100% of regional buffers.
    fn clear(&mut self) {
        self.entries.clear();
        self.used_bytes = 0;
    }
}

/// Running histogram summary for finite `f64` observations.
#[derive(Clone, Copy, Debug)]
struct HistogramAggregate {
    /// Total observed sample count.
    count: u64,
    /// Sum of observed finite samples.
    sum: f64,
    /// Minimum observed finite sample.
    min: f64,
    /// Maximum observed finite sample.
    max: f64,
}

/// Bounded map of histogram aggregates synchronized across C-ABI threads.
struct HistogramStore {
    /// Explicit capacity bound shared with the metrics subsystem.
    capacity: MetricCapacity,
    /// Recorded histogram series keyed by metric name.
    series: BTreeMap<String, HistogramAggregate>,
}

impl HistogramStore {
    /// Construct an empty bounded histogram store.
    const fn new(capacity: MetricCapacity) -> Self {
        Self {
            capacity,
            series: BTreeMap::new(),
        }
    }

    /// Observe one finite `f64` value for `name`.
    fn observe(&mut self, name: &str, value: f64) -> MandrillStatus {
        if name.trim().is_empty() || !value.is_finite() {
            return MandrillStatus::InvalidArg;
        }
        if let Some(existing) = self.series.get_mut(name) {
            let Some(next_count) = existing.count.checked_add(1) else {
                return MandrillStatus::ProtocolError;
            };
            let next_sum = existing.sum + value;
            if !next_sum.is_finite() {
                return MandrillStatus::ProtocolError;
            }
            existing.count = next_count;
            existing.sum = next_sum;
            existing.min = existing.min.min(value);
            existing.max = existing.max.max(value);
            return MandrillStatus::Ok;
        }
        let permitted = match self.capacity {
            MetricCapacity::Unbounded => true,
            MetricCapacity::Bounded(limit) => self.series.len() < limit.get(),
        };
        if !permitted {
            return MandrillStatus::NoSlot;
        }
        let mut owned_name = String::new();
        if owned_name.try_reserve_exact(name.len()).is_err() {
            return MandrillStatus::MemoryUnderbudget;
        }
        owned_name.push_str(name);
        self.series.insert(
            owned_name,
            HistogramAggregate {
                count: 1,
                sum: value,
                min: value,
                max: value,
            },
        );
        MandrillStatus::Ok
    }

    /// Clear all recorded histogram series.
    fn clear(&mut self) {
        self.series.clear();
    }
}

/// Owned, pre-validated outbound HTTP/1.1 request passed safely to a Tokio `Effect` task.
struct ValidatedHttpClientRequest {
    /// Validated HTTP method token.
    method: Method,
    /// Authority host as written in the URI (retains `[...]` for IPv6 literals).
    host_header: String,
    /// Connect host passed to `TcpStream::connect` (strips `[...]` for IPv6 literals).
    connect_host: String,
    /// Target TCP port.
    port: u16,
    /// Validated origin-form request target (`path` + optional `?query`).
    path_and_query: String,
    /// Validated caller headers (`name`, `value`).
    headers: Vec<(HeaderName, HeaderValue)>,
    /// Owned request body bytes.
    body: Vec<u8>,
    /// Caller-supplied request timeout in milliseconds (guaranteed `>= 1`).
    timeout_ms: u32,
    /// Caller-supplied maximum raw response bytes (guaranteed `>= 1`).
    max_response_bytes: usize,
}

/// Shared outbound HTTP client response store synchronized across C-ABI and Tokio worker threads.
struct HttpResultStore {
    /// Monotonic handle allocator (`>= 1`).
    next_id: AtomicU64,
    /// Stored completed responses keyed by `handle_id`.
    responses: Mutex<BTreeMap<u64, HttpClientResponse>>,
}

impl HttpResultStore {
    /// Create an empty outbound HTTP response store.
    const fn new() -> Self {
        Self {
            next_id: AtomicU64::new(1),
            responses: Mutex::new(BTreeMap::new()),
        }
    }

    /// Store `response` and return its unique non-zero handle ID.
    fn insert(&self, response: HttpClientResponse) -> u64 {
        let mut id = self.next_id.fetch_add(1, Ordering::Relaxed);
        if id == 0 {
            id = self.next_id.fetch_add(1, Ordering::Relaxed);
        }
        let mut guard = self
            .responses
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        guard.insert(id, response);
        drop(guard);
        id
    }

    /// Peek the stored response for `handle_id`, run `f`, and remove it ONLY if `f` returns `Ok`.
    fn with_entry_and_remove_if_ok(
        &self,
        handle_id: u64,
        f: impl FnOnce(&HttpClientResponse) -> MandrillStatus,
    ) -> MandrillStatus {
        let mut guard = self
            .responses
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let status = guard.get(&handle_id).map_or(MandrillStatus::NotFound, f);
        if status == MandrillStatus::Ok {
            let _ = guard.remove(&handle_id);
        }
        drop(guard);
        status
    }

    /// Remove and return the stored response for `handle_id`.
    fn take(&self, handle_id: u64) -> Option<HttpClientResponse> {
        let mut guard = self
            .responses
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let entry = guard.remove(&handle_id);
        drop(guard);
        entry
    }

    /// Remove and drop all stored responses (called on deterministic shutdown).
    fn clear(&self) {
        let mut guard = self
            .responses
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        guard.clear();
        drop(guard);
    }
}

/// Core `crates/effect` operational state owned inside `MandrillRuntimeInner`.
///
/// Every regional `Buffer<'static>` held inside `json_builders` and `cache` is allocated
/// from `REGION_EVENT_RING` and deterministically released on `clear_all()` / drop so
/// `MandrillRuntimeInner::destroy` audits 0 leaked bytes and 0 unsettled handles.
pub struct EffectOpsState {
    /// Sealed root memory handle used to allocate regional `Buffer<'static>`s in `REGION_EVENT_RING`.
    memory: Memory<'static>,
    /// Monotonic handle ID generator for live regional JSON builders.
    next_json_id: AtomicU64,
    /// Live regional JSON builders synchronized across host C-ABI worker threads.
    json_builders: Mutex<BTreeMap<u64, RegionalJsonBuilder>>,
    /// Bounded regional TTL cache synchronized across host C-ABI worker threads.
    cache: Mutex<RegionalTtlCache>,
    /// `effect::MemoryMetricRecorder` backing counters, gauges, and latency observations.
    metrics: MemoryMetricRecorder,
    /// Bounded finite-`f64` histogram summaries.
    histograms: Mutex<HistogramStore>,
    /// Outbound HTTP/1.1 client response store shared with async Tokio `Effect` tasks.
    http_results: Arc<HttpResultStore>,
}

impl EffectOpsState {
    /// Construct a fresh `EffectOpsState` backed by the sealed root `Memory<'static>` and
    /// caller-selected `MetricCapacity`.
    #[must_use]
    pub(crate) fn new(memory: Memory<'static>, metric_capacity: MetricCapacity) -> Self {
        Self {
            memory,
            next_json_id: AtomicU64::new(1),
            json_builders: Mutex::new(BTreeMap::new()),
            cache: Mutex::new(RegionalTtlCache::new()),
            metrics: MemoryMetricRecorder::new(metric_capacity),
            histograms: Mutex::new(HistogramStore::new(metric_capacity)),
            http_results: Arc::new(HttpResultStore::new()),
        }
    }

    /// Deterministically release all regional JSON buffers, cached regional buffers,
    /// histogram entries, and stored HTTP responses prior to shutdown leak auditing.
    pub(crate) fn clear_all(&self) {
        {
            let mut builders = self
                .json_builders
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            builders.clear();
            drop(builders);
        }
        {
            let mut cache = self
                .cache
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            cache.clear();
            drop(cache);
        }
        {
            let mut histograms = self
                .histograms
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            histograms.clear();
            drop(histograms);
        }
        self.http_results.clear();
    }

    // -------------------------------------------------------------------------
    // (a) Regional JSON/Wire Buffer Builder
    // -------------------------------------------------------------------------

    /// Allocate a new fixed-capacity regional JSON builder inside `REGION_SERVER` (or the
    /// activated `process_bytes` region when `REGION_SERVER` is disabled).
    ///
    /// Rejects `capacity_bytes == 0` with `MandrillStatus::InvalidArg`.
    pub(crate) fn json_begin(&self, capacity_bytes: usize) -> Result<u64, MandrillStatus> {
        if capacity_bytes == 0 {
            return Err(MandrillStatus::InvalidArg);
        }
        let buffer = if self.memory.usage(REGION_SERVER).is_ok() {
            self.memory
                .buffer(REGION_SERVER, Bytes::new(capacity_bytes))
                .map_err(map_memory_error)?
        } else {
            allocate_process_buffer(capacity_bytes).map_err(map_memory_error)?
        };
        let mut handle_id = self.next_json_id.fetch_add(1, Ordering::Relaxed);
        if handle_id == 0 {
            handle_id = self.next_json_id.fetch_add(1, Ordering::Relaxed);
        }
        let mut builders = self
            .json_builders
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        builders.insert(handle_id, RegionalJsonBuilder::new(buffer));
        drop(builders);
        Ok(handle_id)
    }

    /// Begin a JSON object (`{`) inside builder `handle_id`.
    pub(crate) fn json_begin_object(&self, handle_id: u64) -> MandrillStatus {
        self.with_json_builder(handle_id, |builder| {
            builder.begin_container(
                b"{",
                JsonContainer::Object {
                    count: 0,
                    expect_value: false,
                },
            )
        })
    }

    /// Close the current JSON object (`}`) inside builder `handle_id`.
    pub(crate) fn json_end_object(&self, handle_id: u64) -> MandrillStatus {
        self.with_json_builder(handle_id, RegionalJsonBuilder::end_object)
    }

    /// Begin a JSON array (`[`) inside builder `handle_id`.
    pub(crate) fn json_begin_array(&self, handle_id: u64) -> MandrillStatus {
        self.with_json_builder(handle_id, |builder| {
            builder.begin_container(b"[", JsonContainer::Array { count: 0 })
        })
    }

    /// Close the current JSON array (`]`) inside builder `handle_id`.
    pub(crate) fn json_end_array(&self, handle_id: u64) -> MandrillStatus {
        self.with_json_builder(handle_id, RegionalJsonBuilder::end_array)
    }

    /// Write an escaped JSON object member key (`"key":`) inside builder `handle_id`.
    pub(crate) fn json_write_key(&self, handle_id: u64, key: &str) -> MandrillStatus {
        self.with_json_builder(handle_id, |builder| builder.write_key(key))
    }

    /// Write a `serde_json`-escaped UTF-8 JSON string value into builder `handle_id`.
    pub(crate) fn json_write_str(&self, handle_id: u64, value: &str) -> MandrillStatus {
        self.with_json_builder(handle_id, |builder| {
            builder.write_value(|sink| serde_json::to_writer(sink, value))
        })
    }

    /// Write a signed 64-bit integer JSON value into builder `handle_id`.
    pub(crate) fn json_write_i64(&self, handle_id: u64, value: i64) -> MandrillStatus {
        self.with_json_builder(handle_id, |builder| {
            builder.write_value(|sink| serde_json::to_writer(sink, &value))
        })
    }

    /// Write a finite IEEE-754 64-bit float JSON value into builder `handle_id`.
    ///
    /// Rejects non-finite values (`NaN`, `+/-inf`) with `MandrillStatus::InvalidArg`.
    pub(crate) fn json_write_f64(&self, handle_id: u64, value: f64) -> MandrillStatus {
        if !value.is_finite() {
            let _ = self.with_json_builder(handle_id, |builder| {
                builder.poisoned = true;
                MandrillStatus::InvalidArg
            });
            return MandrillStatus::InvalidArg;
        }
        self.with_json_builder(handle_id, |builder| {
            builder.write_value(|sink| serde_json::to_writer(sink, &value))
        })
    }

    /// Write a JSON boolean value (`true` / `false`) into builder `handle_id`.
    pub(crate) fn json_write_bool(&self, handle_id: u64, value: bool) -> MandrillStatus {
        self.with_json_builder(handle_id, |builder| {
            builder.write_value(|sink| serde_json::to_writer(sink, &value))
        })
    }

    /// Write a JSON `null` value into builder `handle_id`.
    pub(crate) fn json_write_null(&self, handle_id: u64) -> MandrillStatus {
        self.with_json_builder(handle_id, |builder| {
            builder.write_value(|sink| serde_json::to_writer(sink, &()))
        })
    }

    /// Validate that builder `handle_id` holds a complete JSON document, invoke `copy` with its
    /// exact UTF-8 slice, and release the regional `Buffer<'static>` ONLY if `copy` returns `Ok`.
    ///
    /// Supports non-destructive two-phase sizing via `write_out_bytes`.
    pub(crate) fn json_finish_with(
        &self,
        handle_id: u64,
        copy: impl FnOnce(&[u8]) -> MandrillStatus,
    ) -> MandrillStatus {
        let mut builders = self
            .json_builders
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let status = match builders.get(&handle_id) {
            None => MandrillStatus::NotFound,
            Some(builder) if !builder.is_complete() => MandrillStatus::ProtocolError,
            Some(builder) => copy(builder.buffer.as_slice()),
        };
        if status == MandrillStatus::Ok {
            let _ = builders.remove(&handle_id);
        }
        drop(builders);
        status
    }

    /// Release an open or abandoned regional JSON builder, returning its `Buffer<'static>` to
    /// `REGION_EVENT_RING`.
    pub(crate) fn json_release(&self, handle_id: u64) -> MandrillStatus {
        let mut builders = self
            .json_builders
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let removed = builders.remove(&handle_id).is_some();
        drop(builders);
        if removed {
            MandrillStatus::Ok
        } else {
            MandrillStatus::NotFound
        }
    }

    /// Borrow builder `handle_id` under lock and apply `op`.
    fn with_json_builder(
        &self,
        handle_id: u64,
        op: impl FnOnce(&mut RegionalJsonBuilder) -> MandrillStatus,
    ) -> MandrillStatus {
        let mut builders = self
            .json_builders
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let status = builders
            .get_mut(&handle_id)
            .map_or(MandrillStatus::NotFound, op);
        drop(builders);
        status
    }

    // -------------------------------------------------------------------------
    // (b) Calendar Cron Evaluator (`crates/effect/src/cron.rs`)
    // -------------------------------------------------------------------------

    /// Parse a 5-field or 6-field cron expression using `effect::Cron` and compute the next
    /// strictly-later UTC occurrence in Unix epoch milliseconds (`> from_utc_ms`).
    pub(crate) fn cron_parse_and_next_utc_ms(
        expr: &str,
        from_utc_ms: i64,
    ) -> Result<i64, MandrillStatus> {
        let cron = Cron::parse(expr, DayMatch::Either).map_err(|_| MandrillStatus::InvalidArg)?;
        let utc_zone =
            FixedOffsetZone::east_seconds(0).map_err(|_| MandrillStatus::InternalDefect)?;
        let transitions = CalendarTransitionPolicy {
            gap: GapPolicy::Skip,
            overlap: OverlapPolicy::Earlier,
        };
        let budget = CronSearchBudget {
            days: CRON_WINDOW_MAX_DATES,
            candidates: CRON_WINDOW_MAX_CANDIDATES,
        };

        // Progressive calendar-unit windows catch frequent schedules (per-second / per-minute /
        // hourly / daily) in 1-3 tiny scans while keeping sparse schedules (e.g. Feb 29 across a
        // non-leap century year) bounded to <= 1 day of candidates per step.
        let mut cursor = from_utc_ms;
        for span_ms in [MILLIS_PER_MINUTE, MILLIS_PER_HOUR, MILLIS_PER_DAY] {
            let through = cursor
                .checked_add(span_ms)
                .ok_or(MandrillStatus::InvalidArg)?;
            let occurrences = cron
                .occurrences_between(
                    UtcMillis::new(cursor),
                    UtcMillis::new(through),
                    &utc_zone,
                    transitions,
                    budget,
                )
                .map_err(|err| map_cron_eval_error(&err))?;
            if let Some(first) = occurrences.first() {
                return Ok(first.instant.value());
            }
            cursor = through;
        }

        for _ in 0..MAX_GREGORIAN_LEAP_GAP_DAYS {
            let through = cursor
                .checked_add(MILLIS_PER_DAY)
                .ok_or(MandrillStatus::InvalidArg)?;
            let occurrences = cron
                .occurrences_between(
                    UtcMillis::new(cursor),
                    UtcMillis::new(through),
                    &utc_zone,
                    transitions,
                    budget,
                )
                .map_err(|err| map_cron_eval_error(&err))?;
            if let Some(first) = occurrences.first() {
                return Ok(first.instant.value());
            }
            cursor = through;
        }

        Err(MandrillStatus::NotFound)
    }

    // -------------------------------------------------------------------------
    // (c) Bounded Regional TTL Cache
    // -------------------------------------------------------------------------

    /// Configure explicit entry-count and total-byte bounds for the regional TTL cache.
    ///
    /// Rejects zero bounds with `MandrillStatus::InvalidConfig`, and rejects shrinking below
    /// currently live usage with `MandrillStatus::Conflict`.
    pub(crate) fn cache_configure(
        &self,
        max_entries: usize,
        max_total_bytes: usize,
    ) -> MandrillStatus {
        if max_entries == 0 || max_total_bytes == 0 {
            return MandrillStatus::InvalidConfig;
        }
        let now = Instant::now();
        let mut cache = self
            .cache
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        cache.evict_expired(now);
        if cache.entries.len() > max_entries || cache.used_bytes > max_total_bytes {
            drop(cache);
            return MandrillStatus::Conflict;
        }
        cache.limits = Some(CacheLimits {
            max_entries,
            max_total_bytes,
        });
        drop(cache);
        MandrillStatus::Ok
    }

    /// Insert or replace `key -> value` in the bounded regional TTL cache for `ttl_ms` ms.
    ///
    /// Enforces explicit caller bounds without growing: returns `MandrillStatus::NoSlot` if
    /// `max_entries` would be exceeded, `MandrillStatus::MemoryUnderbudget` if `max_total_bytes`
    /// or `REGION_EVENT_RING` capacity would be exceeded, and `MandrillStatus::SubsystemDisabled`
    /// if `cache_configure` has not been called.
    pub(crate) fn cache_put(&self, key: &[u8], value: &[u8], ttl_ms: u64) -> MandrillStatus {
        if key.is_empty() || ttl_ms == 0 {
            return MandrillStatus::InvalidArg;
        }
        let Some(entry_bytes) = key.len().checked_add(value.len()) else {
            return MandrillStatus::InvalidArg;
        };
        let now = Instant::now();
        let Some(expires_at) = now.checked_add(Duration::from_millis(ttl_ms)) else {
            return MandrillStatus::InvalidArg;
        };

        let mut cache = self
            .cache
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(limits) = cache.limits else {
            drop(cache);
            return MandrillStatus::SubsystemDisabled;
        };
        cache.evict_expired(now);

        let existing_bytes = cache.entries.get(key).map(|e| e.accounted_bytes);
        if existing_bytes.is_none() && cache.entries.len() >= limits.max_entries {
            drop(cache);
            return MandrillStatus::NoSlot;
        }
        let base_bytes = cache
            .used_bytes
            .saturating_sub(existing_bytes.unwrap_or(0));
        let Some(next_total_bytes) = base_bytes.checked_add(entry_bytes) else {
            drop(cache);
            return MandrillStatus::MemoryUnderbudget;
        };
        if next_total_bytes > limits.max_total_bytes {
            drop(cache);
            return MandrillStatus::MemoryUnderbudget;
        }

        let mut buf = match self
            .memory
            .buffer(REGION_EVENT_RING, Bytes::new(value.len()))
        {
            Ok(b) => b,
            Err(err) => {
                drop(cache);
                return map_memory_error(err);
            }
        };
        if let Err(err) = buf.extend_from_slice(value) {
            drop(buf);
            drop(cache);
            return map_memory_error(err);
        }

        let mut owned_key = Vec::new();
        if owned_key.try_reserve_exact(key.len()).is_err() {
            drop(buf);
            drop(cache);
            return MandrillStatus::MemoryUnderbudget;
        }
        owned_key.extend_from_slice(key);

        let _ = cache.entries.insert(
            owned_key,
            CacheEntry {
                value: buf,
                expires_at,
                accounted_bytes: entry_bytes,
            },
        );
        cache.used_bytes = next_total_bytes;
        drop(cache);
        MandrillStatus::Ok
    }

    /// Borrow the live cached payload slice for `key` directly from its regional `Buffer<'static>`.
    ///
    /// Evicts and returns `Err(MandrillStatus::NotFound)` if absent or expired. The returned
    /// `BorrowedSlice<u8>` points into pinned regional storage and remains valid until the entry
    /// is overwritten, invalidated, expired-and-evicted, or cleared.
    pub(crate) fn cache_get(&self, key: &[u8]) -> Result<BorrowedSlice<u8>, MandrillStatus> {
        if key.is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        let now = Instant::now();
        let mut cache = self
            .cache
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if cache.limits.is_none() {
            drop(cache);
            return Err(MandrillStatus::SubsystemDisabled);
        }
        let expired = match cache.entries.get(key) {
            Some(entry) if now < entry.expires_at => {
                let slice = BorrowedSlice::from_slice(entry.value.as_slice());
                drop(cache);
                return Ok(slice);
            }
            Some(_) => true,
            None => false,
        };
        if expired && let Some(removed) = cache.entries.remove(key) {
            cache.used_bytes = cache.used_bytes.saturating_sub(removed.accounted_bytes);
        }
        drop(cache);
        Err(MandrillStatus::NotFound)
    }

    /// Remove `key` from the regional TTL cache, returning its `Buffer<'static>` immediately.
    pub(crate) fn cache_invalidate(&self, key: &[u8]) -> MandrillStatus {
        if key.is_empty() {
            return MandrillStatus::InvalidArg;
        }
        let mut cache = self
            .cache
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if cache.limits.is_none() {
            drop(cache);
            return MandrillStatus::SubsystemDisabled;
        }
        let removed = cache.entries.remove(key);
        if let Some(ref entry) = removed {
            cache.used_bytes = cache.used_bytes.saturating_sub(entry.accounted_bytes);
        }
        drop(cache);
        if removed.is_some() {
            MandrillStatus::Ok
        } else {
            MandrillStatus::NotFound
        }
    }

    /// Evict every entry from the regional TTL cache and return 100% of regional buffers.
    pub(crate) fn cache_clear(&self) -> MandrillStatus {
        let mut cache = self
            .cache
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        cache.clear();
        drop(cache);
        MandrillStatus::Ok
    }

    // -------------------------------------------------------------------------
    // (d) Config, CSPRNG Random & Metrics
    // -------------------------------------------------------------------------

    /// Read process environment variable `key` without silent truncation.
    ///
    /// Returns `Ok(value)`, `Err(MandrillStatus::InvalidArg)` for malformed keys,
    /// `Err(MandrillStatus::NotFound)` if unset, or `Err(MandrillStatus::ProtocolError)` if non-UTF-8.
    pub(crate) fn config_env_get(key: &str) -> Result<String, MandrillStatus> {
        if key.is_empty() || key.contains('=') || key.contains('\0') {
            return Err(MandrillStatus::InvalidArg);
        }
        match std::env::var(key) {
            Ok(v) => Ok(v),
            Err(std::env::VarError::NotPresent) => Err(MandrillStatus::NotFound),
            Err(std::env::VarError::NotUnicode(_)) => Err(MandrillStatus::ProtocolError),
        }
    }

    /// Fill `out_buf` with uniform CSPRNG bytes derived from OS entropy (`uuid::Uuid::new_v4`)
    /// mixed through `sha2::Sha256` (366 bits of fresh OS entropy per 256-bit output block,
    /// eliminating all fixed `UUIDv4` version/variant bits; zero `ironclad`).
    pub(crate) fn random_bytes(out_buf: &mut [u8]) -> MandrillStatus {
        if out_buf.is_empty() {
            return MandrillStatus::InvalidArg;
        }
        let seq = CSPRNG_COUNTER.fetch_add(1, Ordering::Relaxed);
        for (chunk_idx, chunk) in out_buf.chunks_mut(SHA256_DIGEST_BYTES).enumerate() {
            let mut hasher = Sha256::new();
            hasher.update(b"mandrill.csprng.v1");
            hasher.update(seq.to_le_bytes());
            hasher.update(u64::try_from(chunk_idx).unwrap_or(u64::MAX).to_le_bytes());
            // 3 independent UUIDv4 calls contribute 3 * 122 = 366 bits of OS CSPRNG entropy.
            hasher.update(Uuid::new_v4().as_bytes());
            hasher.update(Uuid::new_v4().as_bytes());
            hasher.update(Uuid::new_v4().as_bytes());
            let digest = hasher.finalize();
            let Some(src) = digest.as_slice().get(..chunk.len()) else {
                return MandrillStatus::InternalDefect;
            };
            chunk.copy_from_slice(src);
        }
        MandrillStatus::Ok
    }

    /// Generate a cryptographically uniform `u64` from OS CSPRNG entropy.
    pub(crate) fn random_u64() -> Result<u64, MandrillStatus> {
        let mut bytes = [0_u8; core::mem::size_of::<u64>()];
        let status = Self::random_bytes(&mut bytes);
        if status != MandrillStatus::Ok {
            return Err(status);
        }
        Ok(u64::from_le_bytes(bytes))
    }

    /// Generate a cryptographically uniform `u64` in `[lo, hi)` using unbiased rejection sampling.
    ///
    /// Rejects `lo >= hi` with `MandrillStatus::InvalidArg`.
    pub(crate) fn random_range(lo: u64, hi: u64) -> Result<u64, MandrillStatus> {
        if lo >= hi {
            return Err(MandrillStatus::InvalidArg);
        }
        let span = hi - lo;
        if span == 1 {
            return Ok(lo);
        }
        let reject_below = span.wrapping_neg() % span;
        loop {
            let sample = Self::random_u64()?;
            if sample >= reject_below {
                return Ok(lo + (sample % span));
            }
        }
    }

    /// Increment a counter metric by `delta` via `effect::MemoryMetricRecorder`.
    pub(crate) fn metric_counter_inc(&self, name: &str, delta: u64) -> MandrillStatus {
        let metric_name = match MetricName::new(name) {
            Ok(n) => n,
            Err(err) => return map_metric_error(err),
        };
        let descriptor = MetricDescriptor::new(metric_name, MetricKind::Counter, MetricDomain::General);
        let sample = match MetricSample::new(
            descriptor,
            MetricLabels::default(),
            MetricValue::Counter(delta),
        ) {
            Ok(s) => s,
            Err(err) => return map_metric_error(err),
        };
        match self.metrics.record(&sample) {
            Ok(()) => MandrillStatus::Ok,
            Err(err) => map_metric_error(err),
        }
    }

    /// Set a finite floating-point gauge metric via `effect::MemoryMetricRecorder`.
    pub(crate) fn metric_gauge_set(&self, name: &str, value: f64) -> MandrillStatus {
        let metric_name = match MetricName::new(name) {
            Ok(n) => n,
            Err(err) => return map_metric_error(err),
        };
        let descriptor = MetricDescriptor::new(metric_name, MetricKind::Gauge, MetricDomain::General);
        let sample = match MetricSample::new(
            descriptor,
            MetricLabels::default(),
            MetricValue::Gauge(GaugeValue::Float(value)),
        ) {
            Ok(s) => s,
            Err(err) => return map_metric_error(err),
        };
        match self.metrics.record(&sample) {
            Ok(()) => MandrillStatus::Ok,
            Err(err) => map_metric_error(err),
        }
    }

    /// Observe one finite floating-point sample in histogram `name` (and mirror non-negative
    /// duration-representable samples into `effect::MemoryMetricRecorder`).
    pub(crate) fn metric_histogram_observe(&self, name: &str, value: f64) -> MandrillStatus {
        if name.trim().is_empty() || !value.is_finite() {
            return MandrillStatus::InvalidArg;
        }
        let status = {
            let mut histograms = self
                .histograms
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let res = histograms.observe(name, value);
            drop(histograms);
            res
        };
        if status != MandrillStatus::Ok {
            return status;
        }
        if value >= 0.0
            && let Ok(dur) = Duration::try_from_secs_f64(value)
            && let Ok(metric_name) = MetricName::new(name)
        {
            let descriptor =
                MetricDescriptor::new(metric_name, MetricKind::Latency, MetricDomain::General);
            if let Ok(sample) = MetricSample::new(
                descriptor,
                MetricLabels::default(),
                MetricValue::Latency(dur),
            ) {
                let _ = self.metrics.record(&sample);
            }
        }
        MandrillStatus::Ok
    }

    // -------------------------------------------------------------------------
    // (e) Outbound HTTP/1.1 Client (`Effect` task -> `EventRing`, 0 SBCL callbacks)
    // -------------------------------------------------------------------------

    /// Validate `req`, copy its borrowed C-ABI slices synchronously, and spawn a cancellable
    /// async HTTP/1.1 `Effect` task on `rt_owner`.
    ///
    /// Rejects `req.timeout_ms == 0` or `max_response_bytes == 0` with `MandrillStatus::InvalidArg`.
    /// Completion is delivered exclusively as `MandrillEventKind::HttpClientComplete(op_id, resource_id)`
    /// onto `EventRing` (zero Tokio -> SBCL callbacks).
    ///
    /// # Safety
    /// All non-empty `BorrowedSlice` pointers and `headers_ptr` (for `header_count` entries) inside
    /// `req` must be valid for read for the duration of this synchronous call.
    pub(crate) unsafe fn http_client_submit(
        &self,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        op_id: u64,
        req: &MandrillHttpClientRequest,
        max_response_bytes: usize,
    ) -> MandrillStatus {
        if env.cancellation.is_requested() {
            return MandrillStatus::Cancelled;
        }
        // SAFETY: caller upholds the pointer validity contract for `req` during this call.
        let validated = match unsafe { validate_http_client_request(req, max_response_bytes) } {
            Ok(v) => v,
            Err(status) => return status,
        };
        let queue = match env.event_ring.try_clone_queue() {
            Ok(q) => q,
            Err(err) => return map_memory_error(err),
        };
        let store = Arc::clone(&self.http_results);
        let env_clone = Arc::clone(env);

        let http_effect: Effect<HttpClientResponse, MandrillStatus, MandrillRuntimeEnv> =
            effect_try_future! {
                once;
                body: move |cancel| async move {
                    execute_http_client_request(validated, cancel).await
                },
            };

        env.spawn_tracked(rt_owner, async move {
            let outcome = effect! {
                run_cancellable;
                program: http_effect,
                environment: env_clone,
            }
            .await;

            let (event, stored_handle) = match outcome {
                Exit::Success(response) => {
                    let status_code = response.status_code;
                    let body_len = u32::try_from(response.body.len()).unwrap_or(u32::MAX);
                    let handle_id = store.insert(response);
                    (
                        MandrillEvent {
                            kind: MandrillEventKind::HttpClientComplete as u32,
                            status: MandrillStatus::Ok.as_i32(),
                            op_id,
                            resource_id: handle_id,
                            aux_id: u64::from(status_code),
                            flags: 0,
                            payload_len: body_len,
                            payload_ptr: core::ptr::null(),
                            trace_id_hi: 0,
                            trace_id_lo: 0,
                        },
                        Some(handle_id),
                    )
                }
                Exit::Fail(status) => (http_error_event(op_id, status), None),
                Exit::Interrupted => (http_error_event(op_id, MandrillStatus::Cancelled), None),
                Exit::Die(_) | Exit::FinalizationFailed(_) => {
                    (http_error_event(op_id, MandrillStatus::InternalDefect), None)
                }
            };

            let pushed = EventRing::push_async(queue, event).await;
            if pushed != MandrillStatus::Ok
                && let Some(handle_id) = stored_handle
            {
                let _ = store.take(handle_id);
            }
        })
    }

    /// Peek a completed outbound HTTP response by `handle_id`, invoke `f`, and remove it ONLY
    /// when `f` returns `MandrillStatus::Ok` (supporting non-destructive two-phase sizing).
    pub(crate) fn with_http_client_response(
        &self,
        handle_id: u64,
        f: impl FnOnce(&HttpClientResponse) -> MandrillStatus,
    ) -> MandrillStatus {
        self.http_results.with_entry_and_remove_if_ok(handle_id, f)
    }

    /// Release an outbound HTTP response handle without consuming it, freeing all its buffers.
    pub(crate) fn http_client_release(&self, handle_id: u64) -> MandrillStatus {
        if self.http_results.take(handle_id).is_some() {
            MandrillStatus::Ok
        } else {
            MandrillStatus::NotFound
        }
    }
}

/// Construct an error `HttpClientComplete` event with zero resource handle.
const fn http_error_event(op_id: u64, status: MandrillStatus) -> MandrillEvent {
    MandrillEvent {
        kind: MandrillEventKind::HttpClientComplete as u32,
        status: status.as_i32(),
        op_id,
        resource_id: 0,
        aux_id: 0,
        flags: 0,
        payload_len: 0,
        payload_ptr: core::ptr::null(),
        trace_id_hi: 0,
        trace_id_lo: 0,
    }
}

/// Parsed authority and request-target fields extracted from an outbound `http://` URI.
struct ValidatedUriParts {
    /// Authority host as written in the URI (retains `[...]` for IPv6 literals).
    host_header: String,
    /// Connect host passed to `TcpStream::connect` (strips `[...]` for IPv6 literals).
    connect_host: String,
    /// Target TCP port.
    port: u16,
    /// Validated origin-form request target (`path` + optional `?query`).
    path_and_query: String,
}

/// Fallibly copy a borrowed byte slice into a newly reserved `Vec<u8>`.
fn copy_bytes_fallible(src: &[u8]) -> Result<Vec<u8>, MandrillStatus> {
    let mut out = Vec::new();
    if !src.is_empty() {
        out.try_reserve_exact(src.len())
            .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
        out.extend_from_slice(src);
    }
    Ok(out)
}

/// Fallibly copy a borrowed `&str` into a newly reserved `String`.
fn copy_str_fallible(src: &str) -> Result<String, MandrillStatus> {
    let mut out = String::new();
    if !src.is_empty() {
        out.try_reserve_exact(src.len())
            .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
        out.push_str(src);
    }
    Ok(out)
}

/// Parse and validate an `http://` URI into owned host/port/target components.
fn validate_http_uri(url_bytes: &[u8]) -> Result<ValidatedUriParts, MandrillStatus> {
    let url_str = core::str::from_utf8(url_bytes).map_err(|_| MandrillStatus::InvalidArg)?;
    if url_str.is_empty() {
        return Err(MandrillStatus::InvalidArg);
    }
    let uri = url_str
        .parse::<Uri>()
        .map_err(|_| MandrillStatus::InvalidArg)?;
    let Some(scheme) = uri.scheme_str() else {
        return Err(MandrillStatus::InvalidArg);
    };
    if !scheme.eq_ignore_ascii_case("http") {
        return Err(MandrillStatus::ProtocolError);
    }
    let Some(raw_host) = uri.host() else {
        return Err(MandrillStatus::InvalidArg);
    };
    if raw_host.is_empty() {
        return Err(MandrillStatus::InvalidArg);
    }
    let port = uri.port_u16().unwrap_or(HTTP_DEFAULT_PORT);
    let path_and_query_str = uri.path_and_query().map_or("/", PathAndQuery::as_str);
    if path_and_query_str
        .bytes()
        .any(|b| b == b'\r' || b == b'\n' || b == b' ')
    {
        return Err(MandrillStatus::InvalidArg);
    }
    let connect_host_str = raw_host
        .strip_prefix('[')
        .and_then(|inner| inner.strip_suffix(']'))
        .unwrap_or(raw_host);

    Ok(ValidatedUriParts {
        host_header: copy_str_fallible(raw_host)?,
        connect_host: copy_str_fallible(connect_host_str)?,
        port,
        path_and_query: copy_str_fallible(path_and_query_str)?,
    })
}

/// Validate and copy a C-ABI array of `MandrillHeaderPair` into owned `http` header pairs.
///
/// # Safety
/// If `header_count > 0`, `headers_ptr` must be non-null and valid for read of `header_count`
/// entries, and every non-empty `BorrowedSlice` within them must be valid for read.
unsafe fn validate_http_headers(
    headers_ptr: *const MandrillHeaderPair,
    header_count: u32,
) -> Result<Vec<(HeaderName, HeaderValue)>, MandrillStatus> {
    let count = usize::try_from(header_count).map_err(|_| MandrillStatus::InvalidArg)?;
    if count == 0 {
        return Ok(Vec::new());
    }
    if headers_ptr.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    let mut headers = Vec::new();
    headers
        .try_reserve_exact(count)
        .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
    // SAFETY: `headers_ptr` verified non-null above and caller guarantees `count` readable entries.
    let raw_headers: &[MandrillHeaderPair] = unsafe { core::slice::from_raw_parts(headers_ptr, count) };
    for pair in raw_headers {
        // SAFETY: caller guarantees each header name slice is valid for read.
        let name_bytes =
            unsafe { pair.name.as_slice() }.map_err(|_| MandrillStatus::InvalidArg)?;
        // SAFETY: caller guarantees each header value slice is valid for read.
        let val_bytes =
            unsafe { pair.value.as_slice() }.map_err(|_| MandrillStatus::InvalidArg)?;
        let name = HeaderName::from_bytes(name_bytes).map_err(|_| MandrillStatus::InvalidArg)?;
        let val = HeaderValue::from_bytes(val_bytes).map_err(|_| MandrillStatus::InvalidArg)?;
        headers.push((name, val));
    }
    Ok(headers)
}

/// Synchronously validate and copy a C-ABI `MandrillHttpClientRequest` into an owned request.
///
/// # Safety
/// Every non-empty `BorrowedSlice` and `headers_ptr` (for `header_count` items) must be valid
/// for read during this call.
unsafe fn validate_http_client_request(
    req: &MandrillHttpClientRequest,
    max_response_bytes: usize,
) -> Result<ValidatedHttpClientRequest, MandrillStatus> {
    if req.timeout_ms == 0 || max_response_bytes == 0 {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: caller guarantees `req.method` pointer/length validity.
    let method_bytes = unsafe { req.method.as_slice() }.map_err(|_| MandrillStatus::InvalidArg)?;
    if method_bytes.is_empty() {
        return Err(MandrillStatus::InvalidArg);
    }
    let method = Method::from_bytes(method_bytes).map_err(|_| MandrillStatus::InvalidArg)?;

    // SAFETY: caller guarantees `req.url` pointer/length validity.
    let url_bytes = unsafe { req.url.as_slice() }.map_err(|_| MandrillStatus::InvalidArg)?;
    let uri = validate_http_uri(url_bytes)?;

    // SAFETY: caller guarantees `req.headers_ptr` and header slices are valid for read.
    let headers = unsafe { validate_http_headers(req.headers_ptr, req.header_count) }?;

    // SAFETY: caller guarantees `req.body` pointer/length validity.
    let body_slice = unsafe { req.body.as_slice() }.map_err(|_| MandrillStatus::InvalidArg)?;
    let body = copy_bytes_fallible(body_slice)?;

    Ok(ValidatedHttpClientRequest {
        method,
        host_header: uri.host_header,
        connect_host: uri.connect_host,
        port: uri.port,
        path_and_query: uri.path_and_query,
        headers,
        body,
        timeout_ms: req.timeout_ms,
        max_response_bytes,
    })
}

/// Drive one outbound HTTP/1.1 request under cooperative cancellation and explicit timeout.
async fn execute_http_client_request(
    request: ValidatedHttpClientRequest,
    cancel: Cancellation,
) -> Result<HttpClientResponse, MandrillStatus> {
    if cancel.is_requested() {
        return Err(MandrillStatus::Cancelled);
    }
    let timeout = Duration::from_millis(u64::from(request.timeout_ms));
    let outcome = {
        let cancel_fut = core::pin::pin!(cancel.cancelled());
        let io_fut = core::pin::pin!(tokio::time::timeout(timeout, run_http1_exchange(&request)));
        match select(cancel_fut, io_fut).await {
            Either::Left((_cancelled, _io)) => Err(MandrillStatus::Cancelled),
            Either::Right((Err(_elapsed), _cancel_wait)) => Err(MandrillStatus::Timeout),
            Either::Right((Ok(result), _cancel_wait)) => result,
        }
    };
    if outcome.is_ok() && cancel.is_requested() {
        return Err(MandrillStatus::Cancelled);
    }
    outcome
}

/// Serialize an HTTP/1.1 request wire frame, exchange it over TCP, and parse the bounded response.
async fn run_http1_exchange(
    request: &ValidatedHttpClientRequest,
) -> Result<HttpClientResponse, MandrillStatus> {
    let wire_req = encode_http1_request(request)?;
    let mut stream = TcpStream::connect((request.connect_host.as_str(), request.port))
        .await
        .map_err(|_| MandrillStatus::IoError)?;
    stream
        .write_all(&wire_req)
        .await
        .map_err(|_| MandrillStatus::IoError)?;
    stream.flush().await.map_err(|_| MandrillStatus::IoError)?;

    let mut raw = Vec::new();
    let mut chunk = [0_u8; HTTP_IO_CHUNK_BYTES];
    loop {
        let remaining = request
            .max_response_bytes
            .checked_sub(raw.len())
            .ok_or(MandrillStatus::MemoryUnderbudget)?;
        let want = if remaining == 0 {
            1
        } else if remaining < chunk.len() {
            remaining
        } else {
            chunk.len()
        };
        let Some(dest) = chunk.get_mut(..want) else {
            return Err(MandrillStatus::InternalDefect);
        };
        let n = stream
            .read(dest)
            .await
            .map_err(|_| MandrillStatus::IoError)?;
        if n == 0 {
            break;
        }
        if remaining == 0 {
            return Err(MandrillStatus::MemoryUnderbudget);
        }
        let Some(read_bytes) = chunk.get(..n) else {
            return Err(MandrillStatus::InternalDefect);
        };
        raw.try_reserve(n)
            .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
        raw.extend_from_slice(read_bytes);
    }

    parse_http1_response(&raw, request.max_response_bytes)
}

/// Encode a validated outbound request into an HTTP/1.1 wire payload.
fn encode_http1_request(request: &ValidatedHttpClientRequest) -> Result<Vec<u8>, MandrillStatus> {
    let has_host = request.headers.iter().any(|(name, _)| *name == HOST);
    let has_connection = request.headers.iter().any(|(name, _)| *name == CONNECTION);
    let has_content_length = request
        .headers
        .iter()
        .any(|(name, _)| *name == CONTENT_LENGTH);

    let mut out = Vec::new();
    write!(
        out,
        "{} {} HTTP/1.1\r\n",
        request.method.as_str(),
        request.path_and_query
    )
    .map_err(|_| MandrillStatus::InternalDefect)?;

    if !has_host {
        if request.port == HTTP_DEFAULT_PORT {
            write!(out, "Host: {}\r\n", request.host_header)
                .map_err(|_| MandrillStatus::InternalDefect)?;
        } else {
            write!(out, "Host: {}:{}\r\n", request.host_header, request.port)
                .map_err(|_| MandrillStatus::InternalDefect)?;
        }
    }
    if !has_connection {
        out.try_reserve(b"Connection: close\r\n".len())
            .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
        out.extend_from_slice(b"Connection: close\r\n");
    }
    if !has_content_length && !request.body.is_empty() {
        write!(out, "Content-Length: {}\r\n", request.body.len())
            .map_err(|_| MandrillStatus::InternalDefect)?;
    }

    for (name, value) in &request.headers {
        let name_bytes = name.as_str().as_bytes();
        let val_bytes = value.as_bytes();
        let line_len = name_bytes
            .len()
            .checked_add(val_bytes.len())
            .and_then(|n| n.checked_add(4))
            .ok_or(MandrillStatus::MemoryUnderbudget)?;
        out.try_reserve(line_len)
            .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
        out.extend_from_slice(name_bytes);
        out.extend_from_slice(b": ");
        out.extend_from_slice(val_bytes);
        out.extend_from_slice(b"\r\n");
    }

    let tail_len = request
        .body
        .len()
        .checked_add(2)
        .ok_or(MandrillStatus::MemoryUnderbudget)?;
    out.try_reserve(tail_len)
        .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
    out.extend_from_slice(b"\r\n");
    out.extend_from_slice(&request.body);
    Ok(out)
}

/// Split the first CRLF-terminated line from `bytes`, returning `(line, remaining)`.
fn split_crlf_line(bytes: &[u8]) -> (&[u8], &[u8]) {
    bytes
        .windows(2)
        .position(|w| w == b"\r\n")
        .map_or((bytes, &[][..]), |pos| {
            let line = bytes.get(..pos).unwrap_or(bytes);
            let rest = pos
                .checked_add(2)
                .and_then(|i| bytes.get(i..))
                .unwrap_or(&[][..]);
            (line, rest)
        })
}

/// Parse an HTTP/1.x status line, headers, and body (supporting `Transfer-Encoding: chunked`
/// and `Content-Length`).
fn parse_http1_response(
    raw: &[u8],
    max_response_bytes: usize,
) -> Result<HttpClientResponse, MandrillStatus> {
    let Some(header_end) = raw.windows(4).position(|w| w == b"\r\n\r\n") else {
        return Err(MandrillStatus::ProtocolError);
    };
    let Some(head_bytes) = raw.get(..header_end) else {
        return Err(MandrillStatus::ProtocolError);
    };
    let Some(body_start) = header_end.checked_add(4) else {
        return Err(MandrillStatus::ProtocolError);
    };
    let Some(raw_body) = raw.get(body_start..) else {
        return Err(MandrillStatus::ProtocolError);
    };

    let (status_line, rest_headers) = split_crlf_line(head_bytes);
    let status_code = parse_http1_status_line(status_line)?;
    let (headers, is_chunked, content_length) = parse_http1_headers(rest_headers)?;

    let body = if is_chunked {
        decode_chunked_body(raw_body, max_response_bytes)?
    } else if let Some(expected_len) = content_length {
        let exact = raw_body
            .get(..expected_len)
            .ok_or(MandrillStatus::ProtocolError)?;
        copy_bytes_fallible(exact)?
    } else {
        copy_bytes_fallible(raw_body)?
    };

    Ok(HttpClientResponse {
        status_code,
        headers,
        body,
    })
}

/// Validate an HTTP/1.0 or HTTP/1.1 status line and return its numeric status code.
fn parse_http1_status_line(line: &[u8]) -> Result<u16, MandrillStatus> {
    let rest = line
        .strip_prefix(b"HTTP/1.1 ")
        .or_else(|| line.strip_prefix(b"HTTP/1.0 "))
        .ok_or(MandrillStatus::ProtocolError)?;
    let Some(code_bytes) = rest.get(..3) else {
        return Err(MandrillStatus::ProtocolError);
    };
    if let Some(&after) = rest.get(3)
        && after != b' '
    {
        return Err(MandrillStatus::ProtocolError);
    }
    let code = StatusCode::from_bytes(code_bytes).map_err(|_| MandrillStatus::ProtocolError)?;
    Ok(code.as_u16())
}

/// Parsed HTTP/1.x header set plus framing metadata.
type ParsedHeaders = (Vec<(String, Vec<u8>)>, bool, Option<usize>);

/// Parse CRLF-delimited HTTP/1.x response headers.
fn parse_http1_headers(raw_headers: &[u8]) -> Result<ParsedHeaders, MandrillStatus> {
    let mut headers = Vec::new();
    let mut is_chunked = false;
    let mut content_length: Option<usize> = None;

    let mut cursor = raw_headers;
    while !cursor.is_empty() {
        let (line, next) = split_crlf_line(cursor);
        cursor = next;
        if line.is_empty() {
            continue;
        }
        let Some(colon) = line.iter().position(|&b| b == b':') else {
            return Err(MandrillStatus::ProtocolError);
        };
        let Some(name_slice) = line.get(..colon) else {
            return Err(MandrillStatus::ProtocolError);
        };
        let Some(val_slice) = colon.checked_add(1).and_then(|i| line.get(i..)) else {
            return Err(MandrillStatus::ProtocolError);
        };
        let trimmed_val = trim_http_ows(val_slice);
        let name =
            HeaderName::from_bytes(name_slice).map_err(|_| MandrillStatus::ProtocolError)?;
        let val =
            HeaderValue::from_bytes(trimmed_val).map_err(|_| MandrillStatus::ProtocolError)?;

        if name == TRANSFER_ENCODING
            && let Ok(text) = val.to_str()
            && text
                .split(',')
                .any(|tok| tok.trim().eq_ignore_ascii_case("chunked"))
        {
            is_chunked = true;
        }
        if name == CONTENT_LENGTH {
            let text = val.to_str().map_err(|_| MandrillStatus::ProtocolError)?;
            let parsed = text
                .trim()
                .parse::<usize>()
                .map_err(|_| MandrillStatus::ProtocolError)?;
            if let Some(prev) = content_length
                && prev != parsed
            {
                return Err(MandrillStatus::ProtocolError);
            }
            content_length = Some(parsed);
        }

        let owned_name = copy_str_fallible(name.as_str())?;
        let owned_val = copy_bytes_fallible(val.as_bytes())?;
        headers
            .try_reserve(1)
            .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
        headers.push((owned_name, owned_val));
    }

    Ok((headers, is_chunked, content_length))
}

/// Trim leading and trailing HTTP optional whitespace (`SP` / `HTAB`, RFC 9110 section 5.6.3).
const fn trim_http_ows(mut bytes: &[u8]) -> &[u8] {
    while let Some((&first, rest)) = bytes.split_first() {
        if first == b' ' || first == b'\t' {
            bytes = rest;
        } else {
            break;
        }
    }
    while let Some((&last, rest)) = bytes.split_last() {
        if last == b' ' || last == b'\t' {
            bytes = rest;
        } else {
            break;
        }
    }
    bytes
}

/// Decode an RFC 9112 section 7.1 `Transfer-Encoding: chunked` body strictly within `max_bytes`.
fn decode_chunked_body(raw: &[u8], max_bytes: usize) -> Result<Vec<u8>, MandrillStatus> {
    let mut out = Vec::new();
    let mut cursor = raw;
    loop {
        let Some(crlf_pos) = cursor.windows(2).position(|w| w == b"\r\n") else {
            return Err(MandrillStatus::ProtocolError);
        };
        let Some(size_line) = cursor.get(..crlf_pos) else {
            return Err(MandrillStatus::ProtocolError);
        };
        let size_hex_bytes = size_line
            .iter()
            .position(|&b| b == b';')
            .and_then(|semi| size_line.get(..semi))
            .unwrap_or(size_line);
        let size_str = core::str::from_utf8(size_hex_bytes)
            .map_err(|_| MandrillStatus::ProtocolError)?
            .trim();
        if size_str.is_empty() {
            return Err(MandrillStatus::ProtocolError);
        }
        let chunk_len =
            usize::from_str_radix(size_str, 16).map_err(|_| MandrillStatus::ProtocolError)?;
        let Some(after_size_crlf) = crlf_pos.checked_add(2).and_then(|i| cursor.get(i..)) else {
            return Err(MandrillStatus::ProtocolError);
        };
        if chunk_len == 0 {
            if after_size_crlf.starts_with(b"\r\n")
                || after_size_crlf.windows(4).any(|w| w == b"\r\n\r\n")
            {
                return Ok(out);
            }
            return Err(MandrillStatus::ProtocolError);
        }
        let next_total = out
            .len()
            .checked_add(chunk_len)
            .ok_or(MandrillStatus::MemoryUnderbudget)?;
        if next_total > max_bytes {
            return Err(MandrillStatus::MemoryUnderbudget);
        }
        let Some((chunk_data, rest)) = after_size_crlf.split_at_checked(chunk_len) else {
            return Err(MandrillStatus::ProtocolError);
        };
        let Some(after_chunk_crlf) = rest.strip_prefix(b"\r\n") else {
            return Err(MandrillStatus::ProtocolError);
        };
        out.try_reserve(chunk_len)
            .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
        out.extend_from_slice(chunk_data);
        cursor = after_chunk_crlf;
    }
}

/// Exhaustively map `effect::CronEvalError` into a stable `MandrillStatus`.
const fn map_cron_eval_error<Z>(err: &CronEvalError<Z>) -> MandrillStatus {
    match err {
        CronEvalError::ReversedWindow | CronEvalError::TimeOutOfRange => MandrillStatus::InvalidArg,
        CronEvalError::BudgetExceeded(_) => MandrillStatus::Timeout,
        CronEvalError::Gap(_)
        | CronEvalError::Overlap(_)
        | CronEvalError::InvalidZoneResolution
        | CronEvalError::Zone(_) => MandrillStatus::InternalDefect,
    }
}

/// Exhaustively map `effect::MetricError` into a stable `MandrillStatus`.
const fn map_metric_error(err: MetricError) -> MandrillStatus {
    match err {
        MetricError::EmptyName | MetricError::EmptyLabel | MetricError::NonFiniteGauge => {
            MandrillStatus::InvalidArg
        }
        MetricError::WrongKind => MandrillStatus::Conflict,
        MetricError::CapacityReached => MandrillStatus::NoSlot,
        MetricError::Overflow => MandrillStatus::ProtocolError,
    }
}

/// Compact binary TLV wire tags for [`parse_json_to_tlv`].
const JSON_TLV_NULL: u8 = 0;
const JSON_TLV_BOOL: u8 = 1;
const JSON_TLV_INT: u8 = 2;
const JSON_TLV_FLOAT: u8 = 3;
const JSON_TLV_STRING: u8 = 4;
const JSON_TLV_ARRAY: u8 = 5;
const JSON_TLV_OBJECT: u8 = 6;

/// Recursively encode a parsed `serde_json::Value` into the compact little-endian TLV wire format,
/// enforcing `depth <= max_depth`.
fn encode_json_value_tlv(
    val: &serde_json::Value,
    depth: u32,
    max_depth: u32,
    out: &mut Vec<u8>,
) -> Result<(), MandrillStatus> {
    match val {
        serde_json::Value::Null => {
            out.push(JSON_TLV_NULL);
            Ok(())
        }
        serde_json::Value::Bool(flag) => {
            out.push(JSON_TLV_BOOL);
            out.push(u8::from(*flag));
            Ok(())
        }
        serde_json::Value::Number(num) => {
            if let Some(i) = num.as_i64() {
                out.push(JSON_TLV_INT);
                out.extend_from_slice(&i.to_le_bytes());
                Ok(())
            } else if let Some(f) = num.as_f64()
                && f.is_finite()
            {
                out.push(JSON_TLV_FLOAT);
                out.extend_from_slice(&f.to_le_bytes());
                Ok(())
            } else {
                Err(MandrillStatus::InvalidArg)
            }
        }
        serde_json::Value::String(s) => {
            let len = u32::try_from(s.len()).map_err(|_| MandrillStatus::InvalidArg)?;
            out.push(JSON_TLV_STRING);
            out.extend_from_slice(&len.to_le_bytes());
            out.extend_from_slice(s.as_bytes());
            Ok(())
        }
        serde_json::Value::Array(items) => {
            let next_depth = depth.checked_add(1).ok_or(MandrillStatus::InvalidArg)?;
            if next_depth > max_depth {
                return Err(MandrillStatus::InvalidArg);
            }
            let count = u32::try_from(items.len()).map_err(|_| MandrillStatus::InvalidArg)?;
            out.push(JSON_TLV_ARRAY);
            out.extend_from_slice(&count.to_le_bytes());
            for item in items {
                encode_json_value_tlv(item, next_depth, max_depth, out)?;
            }
            Ok(())
        }
        serde_json::Value::Object(map) => {
            let next_depth = depth.checked_add(1).ok_or(MandrillStatus::InvalidArg)?;
            if next_depth > max_depth {
                return Err(MandrillStatus::InvalidArg);
            }
            let count = u32::try_from(map.len()).map_err(|_| MandrillStatus::InvalidArg)?;
            out.push(JSON_TLV_OBJECT);
            out.extend_from_slice(&count.to_le_bytes());
            for (key, field_val) in map {
                let klen = u32::try_from(key.len()).map_err(|_| MandrillStatus::InvalidArg)?;
                out.extend_from_slice(&klen.to_le_bytes());
                out.extend_from_slice(key.as_bytes());
                encode_json_value_tlv(field_val, next_depth, max_depth, out)?;
            }
            Ok(())
        }
    }
}

/// Strictly parse RFC 8259 UTF-8 JSON bytes via `serde_json` (enforcing `max_depth >= 1`)
/// and serialize the AST into a compact little-endian binary TLV buffer.
pub fn parse_json_to_tlv(input: &[u8], max_depth: u32) -> Result<Vec<u8>, MandrillStatus> {
    if max_depth == 0 {
        return Err(MandrillStatus::InvalidArg);
    }
    let parsed: serde_json::Value =
        serde_json::from_slice(input).map_err(|_| MandrillStatus::InvalidArg)?;
    let mut out = Vec::new();
    encode_json_value_tlv(&parsed, 0, max_depth, &mut out)?;
    Ok(out)
}

/// Exhaustively map `effect::memory::MemoryError` into a stable `MandrillStatus`.
const fn map_memory_error(err: MemoryError) -> MandrillStatus {
    match err {
        MemoryError::BudgetExceeded { .. }
        | MemoryError::Exhausted { .. }
        | MemoryError::ValueTooLarge { .. }
        | MemoryError::BackingAllocationFailed
        | MemoryError::BackingExceedsBudget { .. }
        | MemoryError::CollectionReservationFailed => MandrillStatus::MemoryUnderbudget,
        MemoryError::NoSlot | MemoryError::OwnerLimit | MemoryError::CapacityExceeded { .. } => {
            MandrillStatus::NoSlot
        }
        MemoryError::Closed => MandrillStatus::Closed,
        MemoryError::InvalidLayout
        | MemoryError::InvalidRange
        | MemoryError::InvalidUtf8Boundary
        | MemoryError::ArithmeticOverflow => MandrillStatus::InvalidArg,
        MemoryError::Busy => MandrillStatus::Conflict,
        MemoryError::MissingRuntimeStorage
        | MemoryError::UnsupportedRunContract
        | MemoryError::ConstructionAlreadyBound
        | MemoryError::ConstructionUnbound
        | MemoryError::ConstructionDuplicateKey(_)
        | MemoryError::ConstructionMissingKey(_)
        | MemoryError::ConstructionTypeMismatch(_)
        | MemoryError::ConstructionAlreadyClaimed(_)
        | MemoryError::ControlPoolAlias
        | MemoryError::DuplicateRegion(_)
        | MemoryError::UnknownRegion(_)
        | MemoryError::UnsupportedAlignment { .. }
        | MemoryError::Sealed
        | MemoryError::NotSealed
        | MemoryError::PreparedOnly => MandrillStatus::InternalDefect,
    }
}
