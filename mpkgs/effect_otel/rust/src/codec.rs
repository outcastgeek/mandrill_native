//! Binary wire codecs for single-call Mojo <-> Rust `OTel` attributes, links, annotations,
//! baggage, metric labels, and zero-copy borrowed W3C propagation carriers.

use crate::abi::{
    OTEL_ATTR_BOOL, OTEL_ATTR_F64, OTEL_ATTR_I64, OTEL_ATTR_STRING, OTEL_ERR_BUFFER_TOO_SMALL,
    OTEL_SPAN_ID_BYTES, OTEL_TRACE_ID_BYTES,
};
use core::mem::size_of;
use effect::{Annotations, MetricLabels};
use effect_otel::{KeyValue, Link, SpanContext, Value};
use mojo_effect_bridge::abi::BridgeStatus;
use opentelemetry::baggage::{BaggageMetadata, KeyValueMetadata};
use opentelemetry::propagation::{Extractor, Injector};
use opentelemetry::trace::{SpanId, TraceFlags, TraceId, TraceState};
use std::collections::BTreeMap;
use std::sync::Arc;

const WORD: usize = size_of::<usize>();
/// Stack-backed `KeyValue` slice capacity avoiding heap `Vec` + `BTreeMap` in native metric paths.
const STACK_NATIVE_LABEL_KVS: usize = 16;

fn take_bytes<const N: usize>(cursor: &mut &[u8]) -> Option<[u8; N]> {
    let (head, tail) = cursor.split_first_chunk::<N>()?;
    *cursor = tail;
    Some(*head)
}

fn take_usize(cursor: &mut &[u8]) -> Option<usize> {
    take_bytes::<WORD>(cursor).map(usize::from_ne_bytes)
}

fn take_str<'a>(cursor: &mut &'a [u8]) -> Option<&'a str> {
    let len = take_usize(cursor)?;
    let (head, tail) = cursor.split_at_checked(len)?;
    *cursor = tail;
    core::str::from_utf8(head).ok()
}

/// Decode repeated `[key_len: usize][key][val_len: usize][val]` into `effect::Annotations`.
///
/// # Errors
/// Returns `BridgeStatus::Invalid` on truncated framing or invalid UTF-8.
pub fn decode_annotations(bytes: &[u8]) -> Result<Annotations, BridgeStatus> {
    let mut out = Annotations::default();
    let mut cursor = bytes;
    while !cursor.is_empty() {
        let key = take_str(&mut cursor).ok_or(BridgeStatus::Invalid)?;
        let val = take_str(&mut cursor).ok_or(BridgeStatus::Invalid)?;
        let _ = out.insert(Arc::from(key), Arc::from(val));
    }
    Ok(out)
}

/// Decode repeated `[key_len: usize][key][val_len: usize][val]` into `effect::MetricLabels`.
///
/// # Errors
/// Returns `BridgeStatus::Invalid` on malformed framing, invalid UTF-8, or blank label key.
pub fn decode_metric_labels(bytes: &[u8]) -> Result<MetricLabels, BridgeStatus> {
    let mut map: BTreeMap<Arc<str>, Arc<str>> = BTreeMap::new();
    let mut cursor = bytes;
    while !cursor.is_empty() {
        let key = take_str(&mut cursor).ok_or(BridgeStatus::Invalid)?;
        let val = take_str(&mut cursor).ok_or(BridgeStatus::Invalid)?;
        map.insert(Arc::from(key), Arc::from(val));
    }
    MetricLabels::new(map).map_err(|_| BridgeStatus::Invalid)
}

/// Validate packed `[key_len: usize][key][val_len: usize][val]` metric labels and pass a
/// contiguous `&[KeyValue]` slice directly to `action` without building an intermediate `BTreeMap`.
///
/// Uses a stack-backed array for up to 16 labels (zero `BTreeMap` and zero `Vec` allocation),
/// falling back to a single `Vec<KeyValue>` only when a call supplies more than 16 labels.
///
/// # Errors
/// Returns `BridgeStatus::Invalid` on truncated framing, invalid UTF-8, or blank label key.
pub fn with_native_metric_label_kvs<R>(
    bytes: &[u8],
    action: impl FnOnce(&[KeyValue]) -> R,
) -> Result<R, BridgeStatus> {
    if bytes.is_empty() {
        return Ok(action(&[]));
    }

    // Pass 1: validate framing, UTF-8, and non-blank keys (`MetricLabels::new` contract) with zero allocs.
    let mut cursor = bytes;
    let mut pair_count = 0usize;
    while !cursor.is_empty() {
        let key = take_str(&mut cursor).ok_or(BridgeStatus::Invalid)?;
        let _val = take_str(&mut cursor).ok_or(BridgeStatus::Invalid)?;
        if key.trim().is_empty() {
            return Err(BridgeStatus::Invalid);
        }
        pair_count += 1;
    }

    if pair_count <= STACK_NATIVE_LABEL_KVS {
        let mut stack =
            core::array::from_fn::<KeyValue, STACK_NATIVE_LABEL_KVS, _>(|_| KeyValue::new("", ""));
        let mut written = 0usize;
        let mut cursor = bytes;
        while !cursor.is_empty() {
            let key = take_str(&mut cursor).ok_or(BridgeStatus::Invalid)?;
            let val = take_str(&mut cursor).ok_or(BridgeStatus::Invalid)?;
            let kv = KeyValue::new(key.to_owned(), val.to_owned());
            if let Some(existing) = stack
                .get_mut(..written)
                .and_then(|slice| slice.iter_mut().find(|item| item.key.as_str() == key))
            {
                *existing = kv;
            } else if let Some(slot) = stack.get_mut(written) {
                *slot = kv;
                written += 1;
            }
        }
        let slice = stack.get(..written).ok_or(BridgeStatus::Invalid)?;
        return Ok(action(slice));
    }

    let mut kvs = Vec::with_capacity(pair_count);
    let mut cursor = bytes;
    while !cursor.is_empty() {
        let key = take_str(&mut cursor).ok_or(BridgeStatus::Invalid)?;
        let val = take_str(&mut cursor).ok_or(BridgeStatus::Invalid)?;
        let kv = KeyValue::new(key.to_owned(), val.to_owned());
        if let Some(existing) = kvs
            .iter_mut()
            .find(|item: &&mut KeyValue| item.key.as_str() == key)
        {
            *existing = kv;
        } else {
            kvs.push(kv);
        }
    }
    Ok(action(&kvs))
}

/// Decode repeated `[key_len][key][tag: u8][value]` into `Vec<KeyValue>`.
///
/// # Errors
/// Returns `BridgeStatus::Invalid` on truncated framing, unknown tag, or invalid UTF-8.
pub fn decode_typed_attributes(bytes: &[u8]) -> Result<Vec<KeyValue>, BridgeStatus> {
    let mut out = Vec::new();
    let mut cursor = bytes;
    while !cursor.is_empty() {
        let key = take_str(&mut cursor).ok_or(BridgeStatus::Invalid)?;
        let [tag] = take_bytes::<1>(&mut cursor).ok_or(BridgeStatus::Invalid)?;
        let value = match tag {
            OTEL_ATTR_BOOL => {
                let [flag] = take_bytes::<1>(&mut cursor).ok_or(BridgeStatus::Invalid)?;
                Value::Bool(flag != 0)
            }
            OTEL_ATTR_I64 => {
                let raw =
                    take_bytes::<{ size_of::<i64>() }>(&mut cursor).ok_or(BridgeStatus::Invalid)?;
                Value::I64(i64::from_ne_bytes(raw))
            }
            OTEL_ATTR_F64 => {
                let raw =
                    take_bytes::<{ size_of::<f64>() }>(&mut cursor).ok_or(BridgeStatus::Invalid)?;
                Value::F64(f64::from_ne_bytes(raw))
            }
            OTEL_ATTR_STRING => {
                let text = take_str(&mut cursor).ok_or(BridgeStatus::Invalid)?;
                Value::String(text.to_owned().into())
            }
            _ => return Err(BridgeStatus::Invalid),
        };
        out.push(KeyValue::new(key.to_owned(), value));
    }
    Ok(out)
}

/// Decode repeated `[trace_id: 16][span_id: 8][flags: u8][is_remote: u8][attrs_len: usize][attrs]` into `Vec<Link>`.
///
/// # Errors
/// Returns `BridgeStatus::Invalid` on truncated framing or malformed attributes.
pub fn decode_links(bytes: &[u8]) -> Result<Vec<Link>, BridgeStatus> {
    let mut out = Vec::new();
    let mut cursor = bytes;
    while !cursor.is_empty() {
        let trace_bytes =
            take_bytes::<OTEL_TRACE_ID_BYTES>(&mut cursor).ok_or(BridgeStatus::Invalid)?;
        let span_bytes =
            take_bytes::<OTEL_SPAN_ID_BYTES>(&mut cursor).ok_or(BridgeStatus::Invalid)?;
        let [flags] = take_bytes::<1>(&mut cursor).ok_or(BridgeStatus::Invalid)?;
        let [remote] = take_bytes::<1>(&mut cursor).ok_or(BridgeStatus::Invalid)?;
        let attrs_len = take_usize(&mut cursor).ok_or(BridgeStatus::Invalid)?;
        let (attrs_slice, rest) = cursor
            .split_at_checked(attrs_len)
            .ok_or(BridgeStatus::Invalid)?;
        cursor = rest;
        let attrs = decode_typed_attributes(attrs_slice)?;
        let sc = SpanContext::new(
            TraceId::from_bytes(trace_bytes),
            SpanId::from_bytes(span_bytes),
            TraceFlags::new(flags),
            remote != 0,
            TraceState::default(),
        );
        out.push(Link::new(sc, attrs, 0));
    }
    Ok(out)
}

/// Decode repeated `[key_len][key][val_len][val][meta_len][meta]` into W3C baggage entries.
///
/// # Errors
/// Returns `BridgeStatus::Invalid` on malformed framing or invalid UTF-8.
pub fn decode_baggage_entries(bytes: &[u8]) -> Result<Vec<KeyValueMetadata>, BridgeStatus> {
    let mut out = Vec::new();
    let mut cursor = bytes;
    while !cursor.is_empty() {
        let key = take_str(&mut cursor).ok_or(BridgeStatus::Invalid)?;
        let val = take_str(&mut cursor).ok_or(BridgeStatus::Invalid)?;
        let meta = take_str(&mut cursor).ok_or(BridgeStatus::Invalid)?;
        let entry = if meta.is_empty() {
            KeyValueMetadata::new(key.to_owned(), val.to_owned(), BaggageMetadata::default())
        } else {
            KeyValueMetadata::new(
                key.to_owned(),
                val.to_owned(),
                BaggageMetadata::from(meta.to_owned()),
            )
        };
        out.push(entry);
    }
    Ok(out)
}

/// Zero-copy borrowed W3C header extractor over validated `[key_len][key][val_len][val]` bytes.
///
/// Borrows `&'a str` slices directly from the caller's packed carrier buffer for the synchronous
/// duration of `Propagation::extract`, avoiding any heap copy of sensitive header bytes or
/// manual `unsafe write_volatile` scrubbing.
pub struct BorrowedHeaderExtractor<'a> {
    bytes: &'a [u8],
}

impl<'a> BorrowedHeaderExtractor<'a> {
    /// Validate packed header framing and UTF-8 without copying or allocating.
    ///
    /// # Errors
    /// Returns `BridgeStatus::Invalid` on truncated framing or invalid UTF-8.
    pub fn decode(bytes: &'a [u8]) -> Result<Self, BridgeStatus> {
        let mut cursor = bytes;
        while !cursor.is_empty() {
            let _key = take_str(&mut cursor).ok_or(BridgeStatus::Invalid)?;
            let _val = take_str(&mut cursor).ok_or(BridgeStatus::Invalid)?;
        }
        Ok(Self { bytes })
    }

    fn iter(&self) -> impl Iterator<Item = (&'a str, &'a str)> {
        let mut cursor = self.bytes;
        core::iter::from_fn(move || {
            let key = take_str(&mut cursor)?;
            let val = take_str(&mut cursor)?;
            Some((key, val))
        })
    }
}

impl Extractor for BorrowedHeaderExtractor<'_> {
    fn get(&self, key: &str) -> Option<&str> {
        self.iter()
            .find_map(|(k, v)| k.eq_ignore_ascii_case(key).then_some(v))
    }

    fn keys(&self) -> Vec<&str> {
        self.iter().map(|(k, _)| k).collect()
    }

    fn get_all(&self, key: &str) -> Option<Vec<&str>> {
        let matched: Vec<&str> = self
            .iter()
            .filter_map(|(k, v)| k.eq_ignore_ascii_case(key).then_some(v))
            .collect();
        if matched.is_empty() {
            None
        } else {
            Some(matched)
        }
    }
}

/// Packed-header injector writing `[key_len: usize][key][val_len: usize][val]` into caller's slice.
pub struct PackedHeaderInjector<'a> {
    out: &'a mut [u8],
    offset: usize,
    overflowed: bool,
}

impl<'a> PackedHeaderInjector<'a> {
    #[must_use]
    pub const fn new(out: &'a mut [u8]) -> Self {
        Self {
            out,
            offset: 0,
            overflowed: false,
        }
    }

    /// Return written byte count or `OTEL_ERR_BUFFER_TOO_SMALL`.
    ///
    /// # Errors
    /// Returns `OTEL_ERR_BUFFER_TOO_SMALL` if any injected header did not fit in `out`.
    pub const fn finish(self) -> Result<usize, i32> {
        if self.overflowed {
            Err(OTEL_ERR_BUFFER_TOO_SMALL)
        } else {
            Ok(self.offset)
        }
    }

    fn write_bytes(&mut self, bytes: &[u8]) {
        if self.overflowed {
            return;
        }
        let Some(end) = self.offset.checked_add(bytes.len()) else {
            self.overflowed = true;
            return;
        };
        let Some(dst) = self.out.get_mut(self.offset..end) else {
            self.overflowed = true;
            return;
        };
        dst.copy_from_slice(bytes);
        self.offset = end;
    }
}

impl Injector for PackedHeaderInjector<'_> {
    fn set(&mut self, key: &str, value: String) {
        self.write_bytes(&key.len().to_ne_bytes());
        self.write_bytes(key.as_bytes());
        self.write_bytes(&value.len().to_ne_bytes());
        self.write_bytes(value.as_bytes());
    }
}
