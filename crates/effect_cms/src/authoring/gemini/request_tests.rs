#![cfg(test)]

use super::*;
use effect::memory::{MemoryPlan, Partition};
use serde_json::Value;

/// Prepare one sealed regional text buffer for Gemini decode tests.
fn prepare_decode_buffer(
    name: &'static str,
    capacity_bytes: usize,
) -> Result<
    (
        effect::memory::Buffer<'static>,
        effect::memory::Memory<'static>,
    ),
    MemoryError,
> {
    let region = RegionId::named(name);
    let bytes = Bytes::new(64 * 1024);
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
    let buffer = memory.buffer(region, Bytes::new(capacity_bytes))?;
    Ok((buffer, memory.seal()))
}

#[test]
fn streamed_envelope_keeps_duplicate_keys_shapes_and_whole_document_validation()
-> Result<(), Box<dyn std::error::Error>> {
    let (mut text, _sealed) = prepare_decode_buffer("gemini-envelope-test", 256)?;
    for (input, expected) in [
        (
            r#"{"candidates":[{"content":{"parts":[{"text":"left"},{"text":"right"}]}}]}"#,
            "leftright",
        ),
        (
            r#"{"candidates":false,"candidates":[{"content":{"parts":[{"text":"old","text":"new"}]}}]}"#,
            "new",
        ),
        (
            r#"{"candidates":[{"content":{"parts":[{"text":"old"}]},"content":{"parts":[{"text":"new"}]}}]}"#,
            "new",
        ),
        (
            r#"{"candidates":[{"content":{"parts":false,"parts":[{"text":"new"}]}}]}"#,
            "new",
        ),
    ] {
        assert!(matches!(
            response_decode::decode(input, &mut text)?,
            response_decode::Shape::Ready
        ));
        assert_eq!(text.as_slice(), expected.as_bytes());
    }
    for (input, expected) in [
        (r#"{"candidates":0}"#, "candidates is not an array"),
        (r#"{"candidates":[null,{}]}"#, "candidate is not an object"),
        (
            r#"{"candidates":[{"content":0}]}"#,
            "candidate content is not an object",
        ),
        (
            r#"{"candidates":[{"content":{"parts":0}}]}"#,
            "content parts is not an array",
        ),
        (
            r#"{"candidates":[{"content":{"parts":[null]}}]}"#,
            "part is not an object",
        ),
        (
            r#"{"candidates":[{"content":{"parts":[{"text":0}]}}]}"#,
            "part text is not a string",
        ),
    ] {
        assert!(
            matches!(response_decode::decode(input, &mut text)?, response_decode::Shape::Invalid(message) if message == expected)
        );
    }
    for input in [
        "null",
        "[]",
        "{}",
        r#"{"candidates":null}"#,
        r#"{"candidates":[]}"#,
        r#"{"candidates":[{"content":null}]}"#,
    ] {
        assert!(matches!(
            response_decode::decode(input, &mut text)?,
            response_decode::Shape::NoContent
        ));
    }
    for input in [
        r#"{"candidates":false,"ignored":[1e400x]}"#,
        r#"{"candidates":[],"ignored":"\uD800"}"#,
        r#"{"candidates":[{},]}"#,
        r#"{"candidates":[]} trailing"#,
    ] {
        let expected = serde_json::from_str::<Value>(input)
            .err()
            .ok_or("reference accepted invalid envelope")?;
        let actual = response_decode::decode(input, &mut text)
            .err()
            .ok_or("visitor accepted invalid envelope")?;
        assert_eq!(actual.to_string(), expected.to_string());
    }
    // arbitrary_precision accepts this JSON number even though it cannot fit
    // f64. Match the active full-document parser rather than treating an ignored
    // numeric range as syntax failure under every feature configuration.
    let large_number = r#"{"candidates":false,"ignored":[1e400]}"#;
    match serde_json::from_str::<Value>(large_number) {
        Ok(_) => assert!(matches!(
            response_decode::decode(large_number, &mut text)?,
            response_decode::Shape::Invalid("candidates is not an array")
        )),
        Err(expected) => {
            let actual = response_decode::decode(large_number, &mut text)
                .err()
                .ok_or("visitor accepted a reference-rejected number")?;
            assert_eq!(actual.to_string(), expected.to_string());
        }
    }
    Ok(())
}

#[test]
fn response_projection_keeps_last_duplicate_and_missing_field_fallback()
-> Result<(), Box<dyn std::error::Error>> {
    let region = RegionId::named("gemini-response-projection");
    let bytes = Bytes::new(128 * 1024);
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
    let normalized = memory.slots(region, 1, |_| {
        FixedVector::prepare(memory.allocator(region)?, 3)
    })?;
    let text = memory.buffers(region, 1, Bytes::new(256))?;
    let repair = memory.buffers(region, 1, Bytes::new(512))?;
    let mut scratch = ResponseScratch {
        text: text.checkout()?,
        repair: repair.checkout()?,
    };
    let _sealed = memory.seal();
    for (body, expected) in [
        (
            r#"{"candidates":[{"content":{"parts":[{"text":"{\"fields\":{\"a\":\"translated\",\"extra\":\"ignored\"}}"}]}}]}"#,
            "translated",
        ),
        (
            r#"{"candidates":[{"content":{"parts":[{"text":"{\"fields\":{}}"}]}}]}"#,
            "last",
        ),
        (
            r#"{"candidates":[{"content":{"parts":[{"text":""},{"text":"{\"fields\":"},{"text":"{\"a\":\"multipart\"}}"}]}}]}"#,
            "multipart",
        ),
        (
            r#"{"candidates":[{"content":{"parts":[{"text":"{\"fields\":{\"a\":\"bad\\q\"}}"}]}}]}"#,
            "bad\\q",
        ),
    ] {
        let mut fields = NormalizedFields(normalized.checkout()?);
        for (name, value) in [("a", "first"), ("a", "last"), ("missing", "fallback")] {
            fields
                .0
                .push(AuthoringTranslationField {
                    name: name.into(),
                    value: value.into(),
                    format: "text".into(),
                })
                .map_err(|_| "translation fixture exceeds field capacity")?;
        }
        let result = response_result(200, body, fields, "fr".into(), &mut scratch)?;
        assert_eq!(result.target_language, "fr");
        result.fields.with(|fields| {
            assert_eq!(fields.len(), 2);
            assert_eq!(
                fields.get(&InputBytes::from("a")).map(InputBytes::as_bytes),
                Some(expected.as_bytes())
            );
            assert_eq!(
                fields
                    .get(&InputBytes::from("missing"))
                    .map(InputBytes::as_bytes),
                Some(b"fallback".as_slice())
            );
        });
    }
    Ok(())
}

#[test]
fn provider_errors_keep_structured_fields_and_original_fallback_body()
-> Result<(), Box<dyn std::error::Error>> {
    let region = RegionId::named("gemini-provider-error-test");
    let bytes = Bytes::new(64 * 1024);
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
    let mut scratch = memory.buffer(region, Bytes::new(256))?;
    let _sealed = memory.seal();
    let structured = provider_error(
        500,
        r#"{"error":{"code":429,"status":"RESOURCE_EXHAUSTED","message":"quota"}}"#,
        &mut scratch,
    );
    assert_eq!(structured.code, 429);
    assert_eq!(structured.status, "RESOURCE_EXHAUSTED");
    assert_eq!(structured.message, "quota");
    for body in [
        "plain failure",
        r#"{"error":null}"#,
        r#"{"error":{"code":429},"ignored":[1e400x]}"#,
        r#"{"error":{"code":429},"ignored":"\uD800"}"#,
    ] {
        let fallback = provider_error(500, body, &mut scratch);
        assert_eq!(fallback.code, 500);
        assert_eq!(fallback.status, "500 Internal Server Error");
        assert_eq!(fallback.message, body);
    }
    let large_number = r#"{"error":{"code":429},"ignored":[1e400]}"#;
    let projected = provider_error(500, large_number, &mut scratch);
    if serde_json::from_str::<Value>(large_number).is_ok() {
        assert_eq!(projected.code, 429);
        assert_eq!(projected.status, "");
        assert_eq!(projected.message, "");
    } else {
        assert_eq!(projected.code, 500);
        assert_eq!(projected.status, "500 Internal Server Error");
        assert_eq!(projected.message, large_number);
    }
    let wrong_types = provider_error(
        500,
        r#"{"error":{"code":-1,"status":0,"message":null}}"#,
        &mut scratch,
    );
    assert_eq!(wrong_types.code, 0);
    assert_eq!(wrong_types.status, "");
    assert_eq!(wrong_types.message, "");
    let duplicate = provider_error(
        500,
        r#"{"error":{"code":1,"code":2,"status":"old","status":true,"message":"first","message":"last"}}"#,
        &mut scratch,
    );
    assert_eq!(duplicate.code, 2);
    assert_eq!(duplicate.status, "");
    assert_eq!(duplicate.message, "last");
    let floating_code = provider_error(500, r#"{"error":{"code":1.0}}"#, &mut scratch);
    assert_eq!(floating_code.code, 0);
    Ok(())
}

#[test]
fn gemini_translator_rejects_missing_or_invalid_config() -> Result<(), Box<dyn std::error::Error>> {
    let region = RegionId::named("gemini-config-test");
    let bytes = Bytes::new(256 * 1024);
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
    let limit = NonZeroUsize::new(1024).ok_or("invalid fixture limit")?;
    let workspace = Arc::new(PreparedGeminiWorkspace::prepare(
        &memory,
        region,
        NonZeroUsize::MIN,
        GeminiWorkingLimits {
            fields: NonZeroUsize::MIN,
            input_bytes: limit,
            field_json_bytes: limit,
            prompt_bytes: limit,
            request_bytes: limit,
            response_bytes: limit,
        },
    )?);
    let _sealed = memory.seal();
    let base_url = "https://generativelanguage.googleapis.com/";
    let model = "gemini-3.1-flash-lite";
    assert!(matches!(
        new_gemini_translator(
            GeminiTranslatorConfig {
                api_key: String::new(),
                model: model.to_owned(),
                endpoint_base_url: base_url.to_owned(),
                temperature: 0.2,
            },
            workspace.clone(),
        ),
        Err(GeminiTranslatorError::MissingApiKey)
    ));
    assert!(matches!(
        new_gemini_translator(
            GeminiTranslatorConfig {
                api_key: "secret".to_owned(),
                model: String::new(),
                endpoint_base_url: base_url.to_owned(),
                temperature: 0.2,
            },
            workspace.clone(),
        ),
        Err(GeminiTranslatorError::MissingModel)
    ));
    assert!(matches!(
        new_gemini_translator(
            GeminiTranslatorConfig {
                api_key: "secret".to_owned(),
                model: model.to_owned(),
                endpoint_base_url: " / ".to_owned(),
                temperature: 0.2,
            },
            workspace.clone(),
        ),
        Err(GeminiTranslatorError::MissingEndpointUrl)
    ));
    assert!(matches!(
        new_gemini_translator(
            GeminiTranslatorConfig {
                api_key: "secret".to_owned(),
                model: model.to_owned(),
                endpoint_base_url: base_url.to_owned(),
                temperature: -0.1,
            },
            workspace,
        ),
        Err(GeminiTranslatorError::InvalidTemperature)
    ));
    Ok(())
}

#[test]
fn staged_request_preserves_timeout_rounding_and_model_url()
-> Result<(), Box<dyn std::error::Error>> {
    let region = RegionId::named("gemini-request-test");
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
    let limit = NonZeroUsize::new(16 * 1024).ok_or("invalid fixture limit")?;
    let workspace = Arc::new(PreparedGeminiWorkspace::prepare(
        &memory,
        region,
        NonZeroUsize::MIN,
        GeminiWorkingLimits {
            fields: NonZeroUsize::MIN,
            input_bytes: limit,
            field_json_bytes: limit,
            prompt_bytes: limit,
            request_bytes: limit,
            response_bytes: limit,
        },
    )?);
    let base_url = "https://generativelanguage.googleapis.com/";
    let model = "gemini-3.1-flash-lite";
    let translator = new_gemini_translator(
        GeminiTranslatorConfig {
            api_key: "secret".to_owned(),
            model: model.to_owned(),
            endpoint_base_url: base_url.to_owned(),
            temperature: 0.2,
        },
        workspace,
    )?;
    let headers = effect::HttpHeadersMemory::prepare(
        &memory,
        region,
        effect::HttpHeadersCapacity {
            tables: 1,
            headers: 3,
            key_bytes: 32,
            value_bytes: 32,
        },
    )?;
    let requests = effect::HttpRequestMemory::prepare(
        &memory,
        region,
        effect::HttpRequestMemoryCapacity {
            urls: 1,
            url_bytes: 256,
            extension_methods: 0,
            extension_method_bytes: 0,
            bodies: 1,
            body_bytes: 2,
        },
    )?;
    let expected_url = format!("{base_url}v1beta/models/{model}:generateContent");
    let maximum = format!("{:.0}", Duration::MAX.as_secs_f64().ceil());
    let _sealed = memory.seal();
    let occupied = ResponseScratch::reserve(&translator.workspace)?;
    assert!(matches!(
        ResponseScratch::reserve(&translator.workspace),
        Err(MemoryError::NoSlot)
    ));
    drop(occupied);
    for (timeout, expected) in [
        (Duration::ZERO, None),
        (Duration::from_nanos(1), Some("1")),
        (Duration::from_secs(1), Some("1")),
        (Duration::from_millis(1001), Some("2")),
        (Duration::MAX, Some(maximum.as_str())),
    ] {
        let request = translator.http_request(&headers, &requests, timeout, b"{}")?;
        assert_eq!(&*request.url, expected_url);
        assert_eq!(request.options.headers.get("x-server-timeout"), expected);
        assert_eq!(
            request.options.headers.get("x-goog-api-key"),
            Some("secret")
        );
        assert_eq!(
            request.options.headers.get("content-type"),
            Some("application/json")
        );
        assert_eq!(request.options.body.as_deref(), Some(b"{}".as_slice()));
        assert!(matches!(request.options.method, HttpMethod::Post));
    }
    Ok(())
}
