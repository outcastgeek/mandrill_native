//! Response field limits refuse through the consuming public reply API.
use bytes::Bytes;
use effect_server::{FiniteReply, OutputLimit, ServerError, reply};
use http::{HeaderMap, HeaderName, HeaderValue, StatusCode};
use std::num::NonZeroUsize;

fn full_native_header_map() -> Result<(HeaderMap, HeaderName), ServerError> {
    let mut headers = HeaderMap::new();
    let mut refused = None;
    for index in 0..=u16::MAX {
        let name = HeaderName::from_bytes(format!("x-response-field-{index}").as_bytes())
            .map_err(|_| ServerError::Invalid("test response header".into()))?;
        if headers
            .try_insert(name.clone(), HeaderValue::from_static("value"))
            .is_err()
        {
            refused = Some(name);
            break;
        }
    }
    let Some(name) = refused else {
        return Err(ServerError::Invalid(
            "native header limit was not reached".into(),
        ));
    };
    Ok((headers, name))
}

#[test]
fn finite_reply_refuses_staged_header_when_native_fields_are_full() -> Result<(), ServerError> {
    let (headers, name) = full_native_header_map()?;
    let reply: effect_server::Reply<(), ()> = reply! {
        header(name, HeaderValue::from_static("extra")),
        finite(FiniteReply { status: StatusCode::OK, headers, bytes: Bytes::new() }),
    };
    let result = reply.into_finite(NonZeroUsize::MIN);
    assert!(matches!(
        result,
        Err(ServerError::OutputLimit(OutputLimit::HeadFields))
    ));
    Ok(())
}
