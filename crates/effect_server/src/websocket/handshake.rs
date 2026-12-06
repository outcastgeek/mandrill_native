//! Protocol selection reuses axum's parsed request values and output API.
use crate::ServerError;
use axum::extract::ws::WebSocketUpgrade;
use effect::{WebSocketProtocol, WebSocketProtocols};
use http::HeaderValue;

/// Build the pinned native handshake head without starting Hyper's upgrade.
/// Axum has already validated the request; retain its exact key bytes and
/// selected protocol while existing response hooks and limits inspect the head.
pub(super) fn response_head(
    request: &crate::Request,
    upgrade: &WebSocketUpgrade,
) -> Result<http::Response<axum::body::Body>, ServerError> {
    use headers::HeaderMapExt;
    let mut response = http::Response::new(axum::body::Body::empty());
    if request.version() <= http::Version::HTTP_11 {
        let key = request
            .headers()
            .typed_get::<headers::SecWebsocketKey>()
            .ok_or(ServerError::StaticConfiguration(
                "native WebSocket key unavailable",
            ))?;
        *response.status_mut() = http::StatusCode::SWITCHING_PROTOCOLS;
        response.headers_mut().insert(
            http::header::CONNECTION,
            HeaderValue::from_static("upgrade"),
        );
        response
            .headers_mut()
            .insert(http::header::UPGRADE, HeaderValue::from_static("websocket"));
        response
            .headers_mut()
            .typed_insert(headers::SecWebsocketAccept::from(key));
    }
    if let Some(protocol) = upgrade.selected_protocol() {
        response
            .headers_mut()
            .insert(http::header::SEC_WEBSOCKET_PROTOCOL, protocol.clone());
    }
    Ok(response)
}
struct NativeProtocol(WebSocketProtocol);
impl AsRef<[u8]> for NativeProtocol {
    fn as_ref(&self) -> &[u8] {
        self.0.as_bytes()
    }
}
pub(super) fn select(
    upgrade: WebSocketUpgrade,
    offered: WebSocketProtocols,
) -> Result<WebSocketUpgrade, ServerError> {
    // Native protocols() resets a previous choice even when nothing matches.
    // Its empty input performs that reset without allocating protocol strings.
    let mut upgrade = upgrade.protocols(std::iter::empty::<&'static str>());
    let index = offered.iter().position(|protocol| {
        upgrade
            .requested_protocols()
            .any(|requested| requested.as_bytes() == protocol.as_bytes())
    });
    if let Some(index) = index {
        let selected = offered.select_index(index).map_err(|_| {
            ServerError::Memory(effect::memory::MemoryError::UnsupportedRunContract)
        })?;
        // The matched native request value has already passed HeaderValue's
        // validation. Keep native validation here rather than inventing a parser.
        // Pinned Bytes::from_owner adds one external control, retaining the
        // existing R payload through escaped response/native header owners.
        let value =
            HeaderValue::from_maybe_shared(bytes::Bytes::from_owner(NativeProtocol(selected)))
                .map_err(|_| ServerError::StaticConfiguration("WebSocket subprotocol UTF-8"))?;
        upgrade.set_selected_protocol(value);
    }
    Ok(upgrade)
}
#[cfg(test)]
mod tests {
    use super::*;
    use axum::extract::FromRequestParts;
    use effect::memory::{Bytes, MemoryPlan, Partition, RegionId};
    use std::future::Future;
    use std::pin::pin;
    use std::task::{Context, Poll, Waker};
    fn upgrade(headers: &[&str]) -> Result<WebSocketUpgrade, Box<dyn std::error::Error>> {
        let mut request = http::Request::builder()
            .method(http::Method::GET)
            .header("connection", "upgrade")
            .header("upgrade", "websocket")
            .header("sec-websocket-version", "13")
            .header("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ==")
            .body(())?;
        for value in headers {
            request
                .headers_mut()
                .append("sec-websocket-protocol", HeaderValue::from_str(value)?);
        }
        let native = hyper::upgrade::on(&mut request);
        request.extensions_mut().insert(native);
        let (mut parts, ()) = request.into_parts();
        let future =
            <WebSocketUpgrade as FromRequestParts<()>>::from_request_parts(&mut parts, &());
        let mut future = pin!(future);
        match future
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop()))
        {
            Poll::Ready(Ok(upgrade)) => Ok(upgrade),
            Poll::Ready(Err(error)) => Err(error.into()),
            Poll::Pending => Err("native upgrade extraction unexpectedly pending".into()),
        }
    }
    #[test]
    fn regional_selection_matches_pinned_native_order_case_and_header_parsing()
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
        let metadata = effect::WebSocketMetadataMemory::prepare(
            &memory,
            region,
            effect::WebSocketMetadataCapacity {
                uris: 0,
                uri_bytes: 0,
                protocol_sets: 1,
                protocols_per_set: 8,
                protocol_bytes: 32,
                close_descriptions: 0,
                close_description_bytes: 0,
            },
        )?;
        let _sealed = memory.seal();
        let cases: &[(&[&str], &[&str])] = &[
            (&[], &[]),
            (&["a"], &[]),
            (&[], &["a"]),
            (&["a"], &["a"]),
            (&["second", "first"], &["first", " second,first"]),
            (&["a", "a"], &["a,a"]),
            (&["A"], &["a"]),
            (&["a"], &["\ta \t"]),
            (&[" a ", "a"], &[" a "]),
            (&["bad\n", "a"], &["a"]),
            (&["é"], &["é"]),
            (&[""], &[""]),
            (&["a"], &[", , a,,"]),
        ];
        for &(offered, headers) in cases {
            let mut native = upgrade(headers)?;
            native.set_selected_protocol(HeaderValue::from_static("prior"));
            let native = native.protocols(offered.iter().copied().map(str::to_owned));
            let mut actual = upgrade(headers)?;
            actual.set_selected_protocol(HeaderValue::from_static("prior"));
            let actual = select(actual, metadata.protocols(offered.iter().copied())?)
                .map_err(|_| "regional protocol selection failed")?;
            assert_eq!(
                actual.selected_protocol().map(HeaderValue::as_bytes),
                native.selected_protocol().map(HeaderValue::as_bytes)
            );
        }
        // A selected response header can outlive the upgrade and original
        // offered owner; its native control must retain the regional list.
        let native = upgrade(&["p"])?;
        let offered = metadata.protocols(["p"])?;
        let (actual, allocations) =
            crate::prepared_native_bytes::tests::counted(|| select(native, offered));
        assert_eq!(
            allocations, 1,
            "pinned from_owner contributes one native control, no String payload copy"
        );
        let actual = actual.map_err(|_| "selected protocol failed")?;
        let header = actual
            .selected_protocol()
            .cloned()
            .ok_or("selected header missing")?;
        drop(actual);
        assert!(metadata.protocols(["new"]).is_err());
        assert_eq!(header.as_bytes(), b"p");
        drop(header);
        assert!(metadata.protocols(["new"]).is_ok());
        let native = upgrade(&["other"])?;
        let offered = metadata.protocols(["p"])?;
        let (actual, allocations) =
            crate::prepared_native_bytes::tests::counted(|| select(native, offered));
        assert_eq!(allocations, 0);
        assert!(
            actual
                .map_err(|_| "empty selection failed")?
                .selected_protocol()
                .is_none()
        );
        Ok(())
    }
}
