//! Prepared output selection refuses before user codecs and preserves owned DATA.
use super::*;
use crate::body::{BodySignal, BodyWriter};
use crate::prepared_streaming_channel::BodyChannelPool;
use effect::memory::{Bytes as MemoryBytes, MemoryError, MemoryPlan, Partition, RegionId};
use effect::{PreparedCleanupConfig, PreparedCleanupPool};
use http_body_util::BodyExt;
use std::sync::atomic::{AtomicUsize, Ordering};

#[test]
fn cookie_serialization_preserves_validation_and_native_removal() -> Result<(), ServerError> {
    let live = ReplyCookie::new(cookie::Cookie::new("session", "value"))?;
    assert_eq!(live.0, "session=value");
    let removed = ReplyCookie::deletion(cookie::Cookie::new("session", "value"))?;
    let removed = removed
        .0
        .to_str()
        .map_err(|_| ServerError::Invalid("Set-Cookie".into()))?;
    assert!(removed.starts_with("session=;"));
    assert!(removed.contains("Max-Age=0"));
    assert!(ReplyCookie::new(cookie::Cookie::new("session", "line\nbreak")).is_err());
    Ok(())
}

#[test]
fn negotiation_quality_and_parameters_keep_protocol_validation() -> Result<(), ServerError> {
    for (text, expected) in [
        ("0", 0),
        ("0.", 0),
        ("0.1", 100),
        ("0.01", 10),
        ("0.001", 1),
        ("1", 1000),
        ("1.000", 1000),
    ] {
        assert_eq!(parse_quality(text)?, expected);
    }
    for text in ["", ".1", "0.0000", "1.001", "2", "0.a"] {
        assert!(parse_quality(text).is_err());
    }
    for text in [
        "text/plain;q=",
        "text/plain;q=0.1;q=0.2",
        "text/plain;profile=a;PROFILE=b",
    ] {
        let mut headers = HeaderMap::new();
        headers.insert(http::header::ACCEPT, HeaderValue::from_static(text));
        assert!(preferences(&headers, http::header::ACCEPT).is_err());
    }
    assert!(media_parts("text/plain;profile=a;PROFILE=b").is_err());
    let parameters = media_parts("text/plain;profile=\"a;b\";charset=UTF-8")?;
    let mut headers = HeaderMap::new();
    headers.insert(
        http::header::ACCEPT,
        HeaderValue::from_static(r#"TEXT/PLAIN;PrOfIlE="a;b";ChArSeT="utf-8""#),
    );
    let accepted = preferences(&headers, http::header::ACCEPT)?;
    let first = accepted
        .first()
        .ok_or_else(|| ServerError::Invalid("missing accepted preference".into()))?;
    assert_eq!(first.parameters.len(), 2);
    assert!(
        first
            .parameters
            .iter()
            .all(|parameter| parameters.matches_parameter(parameter))
    );
    Ok(())
}

#[test]
fn quality_parsing_uses_no_global_allocation() -> Result<(), ServerError> {
    let (parsed, allocations) =
        crate::prepared_native_bytes::tests::counted(|| parse_quality("0.123"));
    assert_eq!(parsed?, 123);
    assert_eq!(allocations, 0);
    Ok(())
}

// Preserve the previous concrete-media normalization as a differential oracle.
fn previous_media_parts(
    text: &str,
) -> Result<(String, std::collections::BTreeMap<String, String>), ServerError> {
    let checked = text
        .parse::<headers::ContentType>()
        .map_err(|_| ServerError::Invalid("media type".into()))?
        .to_string();
    let mut parts = split_quoted(&checked, ';')?.into_iter();
    let base = parts.next().unwrap_or("").trim().to_ascii_lowercase();
    let mut parameters = std::collections::BTreeMap::new();
    for parameter in parts {
        let (name, value) = parameter
            .trim()
            .split_once('=')
            .ok_or_else(|| ServerError::Invalid("media parameter".into()))?;
        let (name, value) = previous_media_parameter(name, value)?;
        if parameters.insert(name, value).is_some() {
            return Err(ServerError::Duplicate("media parameter".into()));
        }
    }
    Ok((base, parameters))
}

fn previous_media_parameter(name: &str, value: &str) -> Result<(String, String), ServerError> {
    let name = name.trim().to_ascii_lowercase();
    let value = value.trim();
    if name.is_empty() || value.is_empty() {
        return Err(ServerError::Invalid("media parameter".into()));
    }
    let value = if let Some(quoted) = value
        .strip_prefix('"')
        .and_then(|text| text.strip_suffix('"'))
    {
        let mut decoded = String::new();
        let mut escaped = false;
        for character in quoted.chars() {
            if escaped {
                decoded.push(character);
                escaped = false;
            } else if character == '\\' {
                escaped = true;
            } else {
                decoded.push(character);
            }
        }
        if escaped {
            return Err(ServerError::Invalid("media parameter".into()));
        }
        decoded
    } else {
        value.to_owned()
    };
    let value = if name == "charset" {
        value.to_ascii_lowercase()
    } else {
        value
    };
    Ok((name, value))
}

#[test]
fn borrowed_media_parameters_match_previous_quoted_and_duplicate_semantics() {
    for text in [
        "text/plain",
        "TEXT/PLAIN; CHARSET=\"UTF-8\"; profile=\"A;b\"",
        "application/example+json; profile=\"a\\b\"",
        "text/plain;profile=\"\"",
        "text/plain;profile=a;PROFILE=b",
        "text/plain;profile=\"unterminated",
        "text/plain;",
        "text/plain; ",
        "text/plain;   ",
        "text/plain;;",
        "text/plain; ;",
        "text/plain;profile=a;",
        "text/plain;profile=a; ",
        "text/plain;profile=\"a\";",
        "text/plain;profile=\"a\"; ;",
        "text/plain;profile=a;;",
        "text/plain; charset=utf-8;",
        "text/plain;profile=a;PROFILE=b;",
        "not a media type",
    ] {
        match (previous_media_parts(text), media_parts(text)) {
            (Ok((base, parameters)), Ok(actual)) => {
                assert!(base.eq_ignore_ascii_case(actual.base), "{text}");
                assert_eq!(actual.parameters().count(), parameters.len(), "{text}");
                assert!(
                    parameters
                        .iter()
                        .all(|(name, value)| actual.matches_parameter(&MediaParameter {
                            name,
                            value,
                            quoted: false
                        })),
                    "{text}"
                );
            }
            (Err(expected), Err(actual)) => assert_eq!(
                std::mem::discriminant(&expected),
                std::mem::discriminant(&actual),
                "{text}"
            ),
            (expected, actual) => assert_eq!(expected.is_ok(), actual.is_ok(), "{text}"),
        }
    }
    let first = media_parts("text/plain;profile=\"A;b\";charset=UTF-8");
    let reordered = media_parts("TEXT/PLAIN;CHARSET=utf-8;PROFILE=\"A;b\"");
    assert!(first.is_ok_and(|first| reordered.is_ok_and(|second| first.equivalent(&second))));
    let expected = media_parts("application/json");
    let suffixed = media_parts("application/example+json");
    assert!(expected.is_ok_and(|expected| suffixed.is_ok_and(|actual| !expected.accepts(&actual))));
}

#[test]
fn borrowed_media_metadata_allocates_only_the_native_parser_representation()
-> Result<(), ServerError> {
    let text = "text/plain;profile=\"A;b\";charset=UTF-8";
    let (native, native_allocations) =
        crate::prepared_native_bytes::tests::counted(|| text.parse::<headers::ContentType>());
    assert!(native.is_ok());
    let (previous, previous_allocations) =
        crate::prepared_native_bytes::tests::counted(|| previous_media_parts(text));
    previous?;
    let (parsed, allocations) = crate::prepared_native_bytes::tests::counted(|| media_parts(text));
    assert!(parsed?.matches_parameter(&MediaParameter {
        name: "profile",
        value: "A;b",
        quoted: false
    }));
    assert_eq!(allocations, native_allocations);
    assert!(previous_allocations > allocations);
    for text in ["text/plain;", "text/plain;   "] {
        let (native, native_allocations) =
            crate::prepared_native_bytes::tests::counted(|| text.parse::<headers::ContentType>());
        assert!(native.is_ok());
        let (parsed, allocations) =
            crate::prepared_native_bytes::tests::counted(|| media_parts(text));
        assert_eq!(parsed?.parameters().count(), 0);
        assert_eq!(allocations, native_allocations);
    }
    Ok(())
}

fn writer<R: Send + Sync + 'static>() -> Result<
    (
        Body,
        BodyWriter<ServerError, R>,
        effect::memory::PreparedMemory<'static>,
    ),
    MemoryError,
> {
    let region = RegionId(0);
    let capacity = MemoryBytes::new(2 * 1024 * 1024);
    let memory = MemoryPlan::new(
        capacity,
        &[Partition {
            id: region,
            capacity,
        }],
    )?
    .metadata(region)?
    .alignment(64)?
    .prepare()?;
    let queue_cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<effect::QueueError>::prepare(&memory, region, 64, 4)?,
        memory.frames(
            region,
            64,
            PreparedCleanupPool::<effect::QueueError>::frame_layout(),
        )?,
    );
    let panics = effect::PreparedPanicPool::prepare(
        &memory,
        region,
        effect::PreparedPanicConfig {
            slots: 64,
            bytes_per_message: MemoryBytes::new(32),
            overflow: effect::PanicMessageOverflow::Summary,
        },
    )?;
    let policy = BodyPolicy {
        frames: NonZeroUsize::MIN,
        chunk_bytes: NonZeroUsize::MIN.saturating_add(63),
    };
    let channels = BodyChannelPool::prepare(
        &memory,
        region,
        policy,
        crate::PreparedBodyChannelCapacity {
            channels: 1,
            payloads_per_channel: 2,
            writers_per_channel: 2,
            blocking_sinks_per_channel: 1,
        },
        &queue_cleanup,
        &panics,
    )?;
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<ServerError>::prepare(&memory, region, 16, 4)?,
        memory.frames(
            region,
            16,
            PreparedCleanupPool::<ServerError>::frame_layout(),
        )?,
    );
    let completion = crate::BodyCompletion::new(effect::Cancellation::try_new()?);
    let (body, writer, _, _) = crate::body::prepared_channel(
        policy,
        Arc::new(core::convert::identity),
        BodySignal::Ordinary(completion),
        channels.reserve()?,
        cleanup,
        None,
    )?;
    Ok((body, writer, memory))
}

/// Drive an asynchronous prepared-output test on an explicit current-thread Tokio reactor.
fn run_async<T>(
    future: impl std::future::Future<Output = Result<T, Box<dyn std::error::Error>>>,
) -> Result<T, Box<dyn std::error::Error>> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    runtime.block_on(future)
}

#[test]
fn prepared_sse_without_native_pool_returns_typed_missing_storage()
-> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
        let (_body, writer, _memory) = writer::<()>()?;
        let record = crate::SseRecord {
            event: None,
            id: None,
            retry: None,
            data: "message".into(),
        };
        let result = writer
            .sse(
                record,
                crate::SsePolicy {
                    frame_bytes: NonZeroUsize::MIN.saturating_add(63),
                    cursor_bytes: NonZeroUsize::MIN,
                },
            )
            .run(Arc::new(()))
            .await;
        assert!(matches!(
            result,
            Exit::Fail(ServerError::Memory(MemoryError::MissingRuntimeStorage))
        ));
        Ok(())
    })
}

struct NoBlocking;
impl effect::HasBlockingExecutor for NoBlocking {
    type Executor = effect_tokio::TokioBlocking;
    fn blocking_executor(&self) -> &Self::Executor {
        std::panic::resume_unwind(Box::new("missing storage reached the blocking provider"))
    }
}
impl HasServerError for NoBlocking {
    type Error = ServerError;
    fn server_error(&self, error: ServerError) -> ServerError {
        error
    }
}

#[test]
fn prepared_json_without_native_pool_never_invokes_the_codec()
-> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
        let (_body, writer, memory) = writer::<NoBlocking>()?;
        let calls = Arc::new(AtomicUsize::new(0));
        let observed = calls.clone();
        let codec = effect::codec! { pure; ast: effect::SchemaAst::opaque(), decode: |_: &effect::JsonValue| Ok(()), encode: |(): &()| Ok(effect::JsonValue::Null), }
            .with_writer(move |(), output| { observed.fetch_add(1, Ordering::Relaxed); output.null() });
        let codec = JsonWriterCodec::require(codec)?;
        let reply: Reply<ServerError, NoBlocking> = crate::reply! { json_codec(codec, (), effect::JsonWriterPolicy { bytes: NonZeroUsize::MIN.saturating_add(63), depth: NonZeroUsize::MIN }) };
        let ReplyBody::Program(program) = reply.body else {
            return Err("expected JSON producer".into());
        };
        let region = RegionId(0);
        let scope_memory = crate::scope_test_memory::ScopeMemory::prepare_in(&memory, region)?;
        let _sealed = memory.seal();
        let entered = Arc::new(AtomicUsize::new(0));
        let entered_witness = Arc::clone(&entered);
        let operation = effect::effect_scope! {
            storage: &scope_memory.storage, execution: &scope_memory.execution,
            body: move |scope| {
                entered_witness.fetch_add(1, Ordering::Relaxed);
                program.execute(writer.clone(), scope)
            },
        };
        // Scope execution is supplied; the selected native blocking pool remains
        // absent, so the original provider/codec refusal boundary is still tested.
        let result = operation
            .run_with_frames(Arc::new(NoBlocking), scope_memory.frames)
            .await;
        assert_eq!(
            entered.load(Ordering::Relaxed),
            1,
            "scope refused before provider preflight"
        );
        assert!(matches!(
            result,
            Exit::Fail(ServerError::Memory(MemoryError::MissingRuntimeStorage))
        ));
        assert_eq!(calls.load(Ordering::Relaxed), 0);
        Ok(())
    })
}

#[test]
fn owned_bytes_pass_through_prepared_channel_without_native_pool()
-> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
        let (mut body, writer, _memory) = writer::<()>()?;
        let bytes = Bytes::from(vec![1, 2, 3, 4]);
        let pointer = bytes.as_ptr();
        let write = writer.write(bytes);
        let (result, frame) = tokio::join!(write.run(Arc::new(())), body.frame());
        assert!(matches!(result, Exit::Success(())));
        let frame = frame.ok_or("missing DATA frame")??;
        let data = frame.into_data().map_err(|_| "expected DATA")?;
        assert_eq!(data.as_ptr(), pointer);
        assert_eq!(&data[..], &[1, 2, 3, 4]);
        Ok(())
    })
}
