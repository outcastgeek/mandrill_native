//! Native adapters retain the existing payload owner instead of copying bytes.
//! Pinned `bytes::Bytes::from_owner` allocates its own native control; this module
//! removes first-party payload copies and does not claim that control is R-backed.
use axum::extract::ws::{Message, Utf8Bytes};
use effect::{Defect, LibraryDefect, WebSocketMessage, WebSocketText};
struct NativeText(WebSocketText);
impl AsRef<[u8]> for NativeText {
    fn as_ref(&self) -> &[u8] {
        self.0.as_bytes()
    }
}
pub(super) fn message(message: WebSocketMessage) -> Result<Message, Defect> {
    match message {
        WebSocketMessage::Binary(bytes) => {
            Ok(Message::Binary(match bytes.try_into_native_bytes() {
                Ok(bytes) => bytes,
                Err(owner) => bytes::Bytes::from_owner(owner),
            }))
        }
        WebSocketMessage::Text(text) => {
            let bytes = match text.try_into_native_bytes() {
                Ok(bytes) => bytes,
                Err(owner) => bytes::Bytes::from_owner(NativeText(owner)),
            };
            Utf8Bytes::try_from(bytes)
                .map(Message::Text)
                .map_err(|_| LibraryDefect::InvalidUtf8.into())
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use effect::memory::{
        Bytes, FixedVector, MemoryError, MemoryPlan, Partition, RegionId, SharedSlot,
    };
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };
    struct RegionalInput {
        bytes: SharedSlot<'static, FixedVector<'static, u8>>,
        retired: Arc<AtomicUsize>,
    }
    impl AsRef<[u8]> for RegionalInput {
        fn as_ref(&self) -> &[u8] {
            self.bytes.as_slice()
        }
    }
    impl Drop for RegionalInput {
        fn drop(&mut self) {
            self.retired.fetch_add(1, Ordering::SeqCst);
        }
    }
    #[test]
    #[allow(clippy::too_many_lines)]
    fn native_payload_moves_preserve_pointer_and_retire_existing_region_owner()
    -> Result<(), Box<dyn std::error::Error>> {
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
        let pool = memory.slots(region, 1, |_| {
            FixedVector::prepare(memory.allocator(region)?, 8)
        })?;
        let mut slot = pool.try_checkout()?;
        for byte in b"payload" {
            slot.push(*byte)
                .map_err(|_| "native payload fixture capacity insufficient")?;
        }
        let retired = Arc::new(AtomicUsize::new(0));
        // This pre-existing native owner is input to the adapter. Its backing
        // is regional; the pinned Bytes API has its own external control.
        let native = bytes::Bytes::from_owner(RegionalInput {
            bytes: slot.share(),
            retired: retired.clone(),
        });
        let address = native.as_ptr();
        let text = String::from_utf8(
            "é payload"
                .as_bytes()
                .to_vec()
                .into_boxed_slice()
                .into_vec(),
        )?;
        let text_address = text.as_ptr();
        let _sealed = memory.seal();
        let (_, positive) =
            crate::prepared_native_bytes::tests::counted(|| std::hint::black_box(Box::new(1usize)));
        assert!(positive > 0);
        let (converted, allocations) = crate::prepared_native_bytes::tests::counted(|| {
            message(WebSocketMessage::Binary(native.into()))
        });
        assert_eq!(
            allocations, 0,
            "raw native Bytes must move without another control"
        );
        let native = converted
            .map_err(|defect| format!("native payload conversion failed: {defect:?}"))?
            .into_data();
        assert_eq!(native.as_ptr(), address);
        assert_eq!(&native[..], b"payload");
        let (alias, allocations) = crate::prepared_native_bytes::tests::counted(|| native.clone());
        assert_eq!(allocations, 0);
        drop(native);
        assert!(matches!(pool.try_checkout(), Err(MemoryError::NoSlot)));
        assert_eq!(retired.load(Ordering::SeqCst), 0);
        let ((), allocations) = crate::prepared_native_bytes::tests::counted(|| drop(alias));
        assert_eq!(allocations, 0);
        assert_eq!(retired.load(Ordering::SeqCst), 1);
        assert!(pool.try_checkout().is_ok());
        let mut slot = pool.try_checkout()?;
        slot.clear();
        for byte in b"region" {
            slot.push(*byte)
                .map_err(|_| "native payload fixture capacity insufficient")?;
        }
        let address = slot.as_slice().as_ptr();
        let regional = effect::WebSocketBytes::from_regional(slot);
        let (converted, allocations) = crate::prepared_native_bytes::tests::counted(|| {
            message(WebSocketMessage::Binary(regional))
        });
        assert_eq!(
            allocations, 1,
            "regional shared payload needs only the pinned native owner control"
        );
        let native = converted
            .map_err(|defect| format!("native payload conversion failed: {defect:?}"))?
            .into_data();
        assert_eq!(native.as_ptr(), address);
        let alias = native.clone();
        drop(native);
        assert!(matches!(pool.try_checkout(), Err(MemoryError::NoSlot)));
        let ((), allocations) = crate::prepared_native_bytes::tests::counted(|| drop(alias));
        assert_eq!(allocations, 0);
        let slot = pool.try_checkout()?;
        assert!(slot.is_empty());
        drop(slot);
        for spare in [false, true] {
            let mut payload = Vec::with_capacity(if spare { 16 } else { 5 });
            payload.extend_from_slice(b"owned");
            let address = payload.as_ptr();
            let (converted, allocations) = crate::prepared_native_bytes::tests::counted(|| {
                message(WebSocketMessage::Binary(payload.into()))
            });
            assert_eq!(allocations, usize::from(spare));
            let native = converted
                .map_err(|defect| format!("native payload conversion failed: {defect:?}"))?
                .into_data();
            assert_eq!(native.as_ptr(), address);
            assert_eq!(&native[..], b"owned");
            drop(native);
        }
        let (converted, allocations) = crate::prepared_native_bytes::tests::counted(|| {
            message(WebSocketMessage::Text(text.into()))
        });
        assert_eq!(
            allocations, 0,
            "exact-capacity owned text must move without another control"
        );
        match converted.map_err(|defect| format!("native payload conversion failed: {defect:?}"))? {
            Message::Text(text) => {
                assert_eq!(text.as_ptr(), text_address);
                assert_eq!(text.as_str(), "é payload");
            }
            Message::Binary(_) | Message::Ping(_) | Message::Pong(_) | Message::Close(_) => {
                return Err("text adapter changed message kind".into());
            }
        }
        let mut text = String::with_capacity(32);
        text.push_str("spare é");
        let address = text.as_ptr();
        let (converted, allocations) = crate::prepared_native_bytes::tests::counted(|| {
            message(WebSocketMessage::Text(text.into()))
        });
        assert_eq!(allocations, 1);
        match converted.map_err(|defect| format!("native payload conversion failed: {defect:?}"))? {
            Message::Text(text) => {
                assert_eq!(text.as_ptr(), address);
                assert_eq!(text.as_str(), "spare é");
            }
            Message::Binary(_) | Message::Ping(_) | Message::Pong(_) | Message::Close(_) => {
                return Err("spare text changed message kind".into());
            }
        }
        Ok(())
    }
}
