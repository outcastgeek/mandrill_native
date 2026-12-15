use effect_server_web::csp::{CspDirective, CspSources, ResponseNonce};
use effect_server_web::security::{
    CorsOrigin, CorsOrigins, CorsPolicy, ForwardedHeader, HstsPolicy, TrustedForwarding,
};
use effect_server_web::{WebError, csp};
use std::net::{Ipv4Addr, SocketAddr};
use std::num::{NonZeroU64, NonZeroUsize};

#[test]
fn hsts_header_preserves_the_largest_duration_and_both_directives() -> Result<(), WebError> {
    let policy = HstsPolicy::new(NonZeroU64::MAX, true, true)?;
    assert_eq!(
        policy.header()?,
        "max-age=18446744073709551615; includeSubDomains; preload"
    );
    let policy = HstsPolicy::new(NonZeroU64::MIN, false, false)?;
    assert_eq!(policy.header()?, "max-age=1");
    Ok(())
}

#[test]
fn csp_header_retains_its_directives_and_nonce() -> Result<(), Box<dyn std::error::Error>> {
    let nonce = ResponseNonce::new("Y2FmZS1yZXNwb25zZQ==")?;
    let policy = csp! {
        directive(CspDirective::ScriptSrc, CspSources::nonce());
        directive(CspDirective::ObjectSrc, CspSources::none());
    }?;
    let value = policy.header(Some(&nonce))?;
    let value = value.to_str()?;
    assert!(value.contains("script-src 'nonce-Y2FmZS1yZXNwb25zZQ=='"));
    assert!(value.contains("object-src 'none'"));
    assert_eq!(
        policy.prepared_header_bytes(nonce.as_str().len())?,
        effect::memory::Bytes::new(value.len())
    );
    assert!(policy.header(None).is_err());
    assert!(policy.prepared_header_bytes(0).is_err());
    Ok(())
}

#[test]
fn forwarded_scheme_is_selected_as_a_native_http_scheme() -> Result<(), WebError> {
    let trusted = SocketAddr::from((Ipv4Addr::LOCALHOST, 1234));
    let policy = TrustedForwarding::new(
        vec![trusted.ip()],
        NonZeroUsize::MIN,
        ForwardedHeader::Standard,
    )?;
    let mut headers = http::HeaderMap::new();
    headers.insert(
        "forwarded",
        http::HeaderValue::from_static("for=192.0.2.9;proto=https"),
    );
    assert_eq!(
        policy.resolve(trusted, &headers)?.scheme,
        Some(http::uri::Scheme::HTTPS)
    );
    headers.insert(
        "forwarded",
        http::HeaderValue::from_static("for=192.0.2.9;proto=http"),
    );
    assert_eq!(
        policy.resolve(trusted, &headers)?.scheme,
        Some(http::uri::Scheme::HTTP)
    );

    headers.insert(
        "forwarded",
        http::HeaderValue::from_static("for=192.0.2.9;proto=ftp"),
    );
    assert!(matches!(
        policy.resolve(trusted, &headers),
        Err(WebError::Metadata(_))
    ));
    let untrusted = SocketAddr::from(([192, 0, 2, 10], 1234));
    assert!(policy.resolve(untrusted, &headers)?.scheme.is_none());
    Ok(())
}

#[tokio::test]
async fn cors_rejects_duplicate_normalized_origins_and_preserves_preflight()
-> Result<(), Box<dyn std::error::Error>> {
    use http::header;
    use tower::{Layer, ServiceExt};

    let first = CorsOrigin::new("https://one.example/")?;
    let second = CorsOrigin::new("https://two.example")?;
    let same = CorsOrigin::new("https://one.example")?;
    let policy = |origins| {
        CorsPolicy::new(
            CorsOrigins::Explicit(origins),
            vec![http::Method::GET],
            vec![header::CONTENT_TYPE],
            Vec::new(),
            true,
            None,
        )
    };
    assert_eq!(first, same);
    let layer = policy(vec![second.clone(), first.clone()])?.native();
    assert!(matches!(
        policy(vec![first, second, same]),
        Err(WebError::Configuration(_))
    ));

    let service = layer.layer(tower::service_fn(|_| async {
        Ok::<_, std::convert::Infallible>(http::Response::new(()))
    }));
    let request = http::Request::builder()
        .method(http::Method::OPTIONS)
        .header(header::ORIGIN, "https://one.example")
        .header(header::ACCESS_CONTROL_REQUEST_METHOD, "GET")
        .header(header::ACCESS_CONTROL_REQUEST_HEADERS, "content-type")
        .body(())?;
    let response = service.oneshot(request).await?;
    assert_eq!(
        response
            .headers()
            .get(header::ACCESS_CONTROL_ALLOW_ORIGIN)
            .and_then(|value| value.to_str().ok()),
        Some("https://one.example")
    );
    assert_eq!(
        response
            .headers()
            .get(header::ACCESS_CONTROL_ALLOW_METHODS)
            .and_then(|value| value.to_str().ok()),
        Some("GET")
    );
    assert_eq!(
        response
            .headers()
            .get(header::ACCESS_CONTROL_ALLOW_HEADERS)
            .and_then(|value| value.to_str().ok()),
        Some("content-type")
    );
    Ok(())
}

#[test]
fn runtime_refusal_credentialed_cors_wildcards() -> Result<(), Box<dyn std::error::Error>> {
    let origin = CorsOrigin::new("https://one.example")?;
    let wildcard_method = http::Method::from_bytes(b"*")?;
    let wildcard_header = http::HeaderName::from_bytes(b"*")?;
    for (methods, headers, expose) in [
        (vec![wildcard_method], Vec::new(), Vec::new()),
        (
            vec![http::Method::GET],
            vec![wildcard_header.clone()],
            Vec::new(),
        ),
        (vec![http::Method::GET], Vec::new(), vec![wildcard_header]),
    ] {
        assert!(matches!(
            CorsPolicy::new(
                CorsOrigins::Explicit(vec![origin.clone()]),
                methods.clone(),
                headers.clone(),
                expose.clone(),
                true,
                None,
            ),
            Err(WebError::Configuration(_))
        ));
        assert!(
            CorsPolicy::new(
                CorsOrigins::Explicit(vec![origin.clone()]),
                methods,
                headers,
                expose,
                false,
                None,
            )
            .is_ok()
        );
    }
    Ok(())
}
