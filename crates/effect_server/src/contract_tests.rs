//! Finite V05 native service fixtures for checked inputs, HTTP policy and owned body settlement.

use crate::*;
use axum::body::Body;
use effect::{Cancellation, Exit};
use effect::{
    effect, effect_finalizer, effect_resource, effect_scope, effect_sync, effect_try_sync,
};
use http_body_util::BodyExt;
use std::{
    num::NonZeroUsize,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
use tokio::pin;

/// Explicit fixture bounds; byte/count limits are not hidden production defaults.
fn bounds() -> FieldBounds {
    FieldBounds {
        count: NonZeroUsize::MIN.saturating_add(1),
        length: NonZeroUsize::MIN.saturating_add(15),
        unit: TextUnit::Bytes,
    }
}
/// Construct a real native request with its own cancellation/body owner.
fn request(
    method: http::Method,
    uri: &str,
    headers: &[(&str, &str)],
    body: Body,
) -> Result<Request, Box<dyn std::error::Error>> {
    let mut native = http::Request::builder().method(method).uri(uri);
    for (name, value) in headers {
        native = native.header(*name, *value);
    }
    Ok(Request::from_native(
        native.body(body)?,
        Cancellation::try_new()?,
    )?)
}

#[test]
fn validated_content_type_retains_wire_values_and_singleton_validation()
-> Result<(), Box<dyn std::error::Error>> {
    let header = "Application/JSON; profile=\"a;b\"; charset=utf-8";
    let valid = request(
        http::Method::POST,
        "/",
        &[("content-type", header)],
        Body::empty(),
    )?;
    assert_eq!(
        valid
            .validated_content_type()
            .ok()
            .flatten()
            .and_then(|value| value.to_str().ok()),
        Some(header)
    );
    let missing = request(http::Method::POST, "/", &[], Body::empty())?;
    assert!(missing.validated_content_type()?.is_none());
    let malformed = request(
        http::Method::POST,
        "/",
        &[("content-type", "application")],
        Body::empty(),
    )?;
    assert!(matches!(
        malformed.validated_content_type(),
        Err(ServerError::Invalid(_))
    ));
    let duplicate = request(
        http::Method::POST,
        "/",
        &[
            ("content-type", "application/json"),
            ("content-type", "text/plain"),
        ],
        Body::empty(),
    )?;
    assert!(matches!(
        duplicate.validated_content_type(),
        Err(ServerError::Duplicate(_))
    ));
    Ok(())
}
/// Drive an asynchronous contract test on an explicit current-thread Tokio reactor.
fn run_async<T>(
    future: impl std::future::Future<Output = Result<T, Box<dyn std::error::Error>>>,
) -> Result<T, Box<dyn std::error::Error>> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    runtime.block_on(future)
}

/// Typed fields reject duplicates, malformed percent escapes and incompatible body owners.
#[test]
fn typed_input_and_native_escape_ownership() -> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
        let scalar = Scalar::new(
            |raw| {
                raw.parse::<u64>()
                    .map_err(|_| ServerError::Invalid("number".into()))
            },
            |value: &u64| Ok(value.to_string()),
        );
        let field = Field::new(FieldSource::Query, "id", bounds(), scalar);
        let repeated = request(http::Method::GET, "/?id=7&id=8", &[], Body::empty())?;
        assert!(matches!(
            field.required(&repeated, None),
            Err(ServerError::Duplicate(_))
        ));
        let malformed = request(http::Method::GET, "/?id=%GG", &[], Body::empty())?;
        assert!(field.required(&malformed, None).is_err());
        let native = request(http::Method::POST, "/", &[], Body::from("coffee"))?;
        let moved = native
            .with_native_body(|body| async move {
                body.collect()
                    .await
                    .map(http_body_util::Collected::to_bytes)
                    .map_err(|error| ServerError::Transport(effect::Defect::new(error.to_string())))
            })
            .await?;
        assert_eq!(moved, bytes::Bytes::from_static(b"coffee"));
        assert!(matches!(
            native
                .read_bytes(BodyLimit::new(NonZeroUsize::MIN.saturating_add(15)))
                .await,
            Err(ServerError::BodyClaimed)
        ));
        let limited = request(http::Method::POST, "/", &[], Body::from("coffee"))?;
        assert!(matches!(
            limited
                .read_bytes(BodyLimit::new(NonZeroUsize::MIN.saturating_add(1)))
                .await,
            Err(ServerError::Limit(_))
        ));
        Ok(())
    })
}
/// Negotiation exclusions and conditional HEAD avoid invoking lazy renderers.
#[test]
#[allow(clippy::too_many_lines)]
fn negotiation_and_preconditions_before_rendering() -> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
    let calls = Arc::new(AtomicUsize::new(0));
    let rendered = calls.clone();
    let head = request(
        http::Method::HEAD,
        "/",
        &[("accept", "TEXT/PLAIN;CHARSET=\"UTF-8\"")],
        Body::empty(),
    )?;
    let env = Arc::new(RequestEnv {
        services: Arc::new(()),
        request: head.try_clone()?,
    });
    let scope_memory = crate::scope_test_memory::ScopeMemory::prepare()?;
    let prepare_storage = scope_memory.storage.try_clone()?;
    let preparing = effect_scope! {
    storage: &scope_memory.storage, execution: &scope_memory.execution,
    body: move |scope| {
            let rendered = rendered.clone();
            let choices: Representations<String, ServerError, RequestEnv<()>> = match representations! {text(move |value:String| {let rendered=rendered.clone();effect_sync! { once; body: move || {rendered.fetch_add(1,Ordering::SeqCst);value}, }});}
            {
                Ok(choices) => choices,
                Err(error) => return effect_try_sync! { once; body: { let __dsl_result = Err(error); move || __dsl_result }, on_error: ::core::convert::identity, },
            };
            let head = match head.try_clone() {
                Ok(request) => request,
                Err(error) => return effect::effect_from_result! { once; result: Err(ServerError::Memory(error)), },
            };
            reply! { negotiate(choices, String::from("latte")); }.prepare(
                head,
                scope,
                BodyPolicy {
                    frames: NonZeroUsize::MIN,
                    chunk_bytes: NonZeroUsize::MIN.saturating_add(63),
                },
                Arc::new(|error| error),
                None,
                Some(&prepare_storage),
            )
        },
    };
    let prepared = preparing
        .run_with_frames(env, scope_memory.frames.try_clone()?)
        .await;
    let Exit::Success(prepared) = prepared else {
        return Err(format!(
            "HEAD preparation must succeed: {:?}; frames: {:?}",
            prepared.into_failure::<()>().map(drop),
            scope_memory.frames.usage()
        )
        .into());
    };
    assert_eq!(prepared.response.status(), http::StatusCode::OK);
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    let validators = ResourceValidators {
        exists: true,
        etag: Some("\"coffee\"".parse()?),
        last_modified: None,
    };
    let not_modified = request(
        http::Method::GET,
        "/",
        &[("if-none-match", "W/\"coffee\"")],
        Body::empty(),
    )?;
    assert_eq!(
        validators.evaluate(&not_modified)?,
        ConditionalOutcome::NotModified
    );
    let rejected = request(
        http::Method::PUT,
        "/",
        &[("if-match", "\"old\"")],
        Body::empty(),
    )?;
    assert_eq!(
        validators.evaluate(&rejected)?,
        ConditionalOutcome::PreconditionFailed
    );
    let quoted = ResourceValidators {
        etag: Some(r#""coffee,latte""#.parse()?),
        ..validators.clone()
    };
    let repeated = request(
        http::Method::GET,
        "/",
        &[
            ("if-none-match", r#""old""#),
            ("if-none-match", r#"W/"coffee,latte", "tea""#),
        ],
        Body::empty(),
    )?;
    assert_eq!(quoted.evaluate(&repeated)?, ConditionalOutcome::NotModified);
    for headers in [
        [("if-none-match", "*"), ("if-none-match", r#""coffee""#)],
        [("if-none-match", r#""coffee""#), ("if-none-match", "*")],
        [("if-none-match", "*"), ("if-none-match", "*")],
        [
            ("if-none-match", r#""coffee""#),
            ("if-none-match", r#""open"#),
        ],
        [
            ("if-none-match", r#""coffee""#),
            ("if-none-match", r#""tea","#),
        ],
    ] {
        let malformed = request(http::Method::GET, "/", &headers, Body::empty())?;
        assert!(
            matches!(validators.evaluate(&malformed), Err(ServerError::Invalid(name)) if name == "if-none-match")
        );
    }
    let get = request(
        http::Method::GET,
        "/",
        &[("accept", "text/plain;q=0, */*;q=1")],
        Body::empty(),
    )?;
    let env = Arc::new(RequestEnv {
        services: Arc::new(()),
        request: get.try_clone()?,
    });
    let scope_memory = crate::scope_test_memory::ScopeMemory::prepare()?;
    let prepare_storage = scope_memory.storage.try_clone()?;
    let preparing = effect_scope! {
    storage: &scope_memory.storage, execution: &scope_memory.execution,
    body: move |scope| {
            let excluded: Representations<String, ServerError, RequestEnv<()>> = match representations! {text(|value:String|effect_try_sync! { once; body: { let __dsl_result = Ok(value); move || __dsl_result }, on_error: ::core::convert::identity, });}
            {
                Ok(excluded) => excluded,
                Err(error) => return effect_try_sync! { once; body: { let __dsl_result = Err(error); move || __dsl_result }, on_error: ::core::convert::identity, },
            };
            let get = match get.try_clone() {
                Ok(request) => request,
                Err(error) => return effect::effect_from_result! { once; result: Err(ServerError::Memory(error)), },
            };
            reply! { negotiate(excluded, String::from("latte")); }.prepare(
                get,
                scope,
                BodyPolicy {
                    frames: NonZeroUsize::MIN,
                    chunk_bytes: NonZeroUsize::MIN.saturating_add(63),
                },
                Arc::new(|error| error),
                None,
                Some(&prepare_storage),
            )
        },
    };
    let prepared = preparing
        .run_with_frames(env, scope_memory.frames.try_clone()?)
        .await;
    assert!(
        matches!(prepared,Exit::Success(ref prepared) if prepared.response.status()==http::StatusCode::NOT_ACCEPTABLE)
    );
    Ok(())
    })
}
/// A writer cannot advance before pull; dropping its committed native body signals disconnect.
#[test]
fn first_byte_backpressure_and_disconnect() -> Result<(), Box<dyn std::error::Error>> {
    run_async(async {
    let request = request(http::Method::GET, "/", &[], Body::empty())?;
    let completion = crate::BodyCompletion::new(request.cancellation().try_clone()?);
    let (mut body, writer, _) = crate::body::channel::<ServerError, ()>(
        BodyPolicy {
            frames: NonZeroUsize::MIN,
            chunk_bytes: NonZeroUsize::MIN.saturating_add(15),
        },
        Arc::new(|error| error),
        crate::body::BodySignal::Ordinary(completion.clone()),
    )?;
    completion.arm();
    let cleaned = Arc::new(AtomicUsize::new(0));
    let release = cleaned.clone();
    let settled = completion.clone();
    let scope_memory = crate::scope_test_memory::ScopeMemory::prepare()?;
    let owned = effect_scope! {
    storage: &scope_memory.storage, execution: &scope_memory.execution,
    body: move |scope| {
            let release = release.clone();
            let writer = writer.clone();
            let settled = settled.clone();
            effect! {
     bind;
     program: effect_finalizer! { release; scope: scope, release: move || {
                    let release = release.clone();
                    effect_resource! { release_sync; body: move || {
                        release.fetch_add(1, Ordering::SeqCst);
                    }, }
                }, },
     body: move |()| {
                    let settled = settled.clone();
                    effect! {
     bind;
     program: writer
                        .write(bytes::Bytes::from_static(b"ready")),
     body: move |()| {
                            let settled = settled.clone();
                            crate::endpoint::native_once(move |_, _| async move {
                                match settled.wait().await {
                                    BodyOutcome::Completed => Exit::Success(()),
                                    BodyOutcome::Open
                                    | BodyOutcome::Disconnected
                                    | BodyOutcome::Failed => Exit::Fail(ServerError::Disconnected),
                                }
                            })
                        },
     }
                },
     }
        },
    };
    let writing = owned.run_with_frames(Arc::new(()), scope_memory.frames);
    pin!(writing);
    assert!(
        tokio::time::timeout(Duration::from_millis(10), &mut writing)
            .await
            .is_err()
    );
    let frame = body.frame().await.ok_or("missing first frame")??;
    assert_eq!(
        frame.into_data().map_err(|_| "expected a data frame")?,
        bytes::Bytes::from_static(b"ready")
    );
    assert!(
        tokio::time::timeout(Duration::from_millis(10), &mut writing)
            .await
            .is_err()
    );
    assert_eq!(cleaned.load(Ordering::SeqCst), 0);
    assert_eq!(completion.outcome(), BodyOutcome::Open);
    drop(body);
    assert!(matches!(
        writing.await,
        Exit::Fail(ServerError::Disconnected)
    ));
    assert_eq!(completion.wait().await, BodyOutcome::Disconnected);
    assert!(request.cancellation().is_requested());
    assert_eq!(cleaned.load(Ordering::SeqCst), 1);
    Ok(())
    })
}
/// SSE framing and resume cursor limits use the same explicit native field policy.
#[test]
fn sse_bounds_and_cursor() -> Result<(), Box<dyn std::error::Error>> {
    let policy = SsePolicy {
        frame_bytes: NonZeroUsize::MIN.saturating_add(127),
        cursor_bytes: NonZeroUsize::MIN.saturating_add(7),
    };
    let frame = SseRecord {
        event: Some("ready".into()),
        id: Some("42".into()),
        retry: None,
        data: "latte\nready".into(),
    }
    .frame(policy)?;
    assert_eq!(
        &frame[..],
        b"event: ready\nid: 42\ndata: latte\ndata: ready\n\n"
    );
    let resume = request(
        http::Method::GET,
        "/",
        &[("last-event-id", "42")],
        Body::empty(),
    )?;
    assert_eq!(sse_cursor(&resume, policy)?, Some("42".into()));
    assert!(
        SseRecord {
            event: None,
            id: Some("bad\ncursor".into()),
            retry: None,
            data: String::new()
        }
        .frame(policy)
        .is_err()
    );
    Ok(())
}
/// Language-neutral media offers remain acceptable against real browser `Accept-Language`
/// headers without `*`, while explicit language-tagged offers still outrank them.
#[test]
fn language_neutral_offers_accept_browser_accept_language() -> Result<(), Box<dyn std::error::Error>>
{
    let mut browser_headers = http::HeaderMap::new();
    browser_headers.insert(
        http::header::ACCEPT,
        http::HeaderValue::from_static(
            "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
        ),
    );
    browser_headers.insert(
        http::header::ACCEPT_LANGUAGE,
        http::HeaderValue::from_static("en-US,en;q=0.9"),
    );

    let neutral_offers = vec![
        (http::HeaderValue::from_static("text/html"), None),
        (http::HeaderValue::from_static("text/markdown"), None),
        (http::HeaderValue::from_static("application/json"), None),
    ];
    assert_eq!(
        crate::select_representation_from_headers(&neutral_offers, &browser_headers)?,
        Some(0)
    );

    // Explicit language match still outranks a language-neutral fallback offer.
    let mixed_offers = vec![
        (http::HeaderValue::from_static("text/html"), None),
        (
            http::HeaderValue::from_static("text/html"),
            Some(http::HeaderValue::from_static("en")),
        ),
    ];
    assert_eq!(
        crate::select_representation_from_headers(&mixed_offers, &browser_headers)?,
        Some(1)
    );

    // Explicit `*;q=0` still excludes language-neutral offers.
    let mut reject_wildcard = http::HeaderMap::new();
    reject_wildcard.insert(
        http::header::ACCEPT,
        http::HeaderValue::from_static("text/html"),
    );
    reject_wildcard.insert(
        http::header::ACCEPT_LANGUAGE,
        http::HeaderValue::from_static("fr, *;q=0"),
    );
    assert_eq!(
        crate::select_representation_from_headers(&neutral_offers, &reject_wildcard)?,
        None
    );

    // Explicit language-tagged mismatch still returns None (406).
    let fr_only = vec![(
        http::HeaderValue::from_static("text/html"),
        Some(http::HeaderValue::from_static("fr")),
    )];
    assert_eq!(
        crate::select_representation_from_headers(&fr_only, &browser_headers)?,
        None
    );
    Ok(())
}
