//! Shared `hyper` HTTP/1.1 test client supporting full response reads, custom request headers,
//! incremental HTTP frame capture, and mid-flight client disconnect testing.

#![allow(dead_code)]

use bytes::Bytes;
use http::{HeaderMap, HeaderName, HeaderValue, StatusCode};
use http_body_util::{BodyExt, Empty};
use hyper::body::Incoming;
use std::error::Error;
use std::net::SocketAddr;
use std::time::Duration;
use tokio::net::TcpStream;
use tokio::task::JoinHandle;

/// Complete HTTP response collected through `hyper`.
pub struct HttpResponse {
    pub status: StatusCode,
    pub headers: HeaderMap,
    pub body: String,
}

/// Open HTTP/1.1 streaming response handle allowing frame-by-frame inspection or mid-flight abort.
pub struct StreamingResponse {
    pub status: StatusCode,
    pub headers: HeaderMap,
    body: Incoming,
    driver: JoinHandle<()>,
}

impl StreamingResponse {
    /// Await the next non-empty DATA frame from the live HTTP stream (or `Ok(None)` on clean EOF).
    pub async fn next_data_frame(
        &mut self,
        timeout: Duration,
    ) -> Result<Option<String>, Box<dyn Error + Send + Sync>> {
        loop {
            let next = tokio::time::timeout(timeout, self.body.frame())
                .await
                .map_err(|_| "timed out waiting for HTTP DATA frame")?;
            match next {
                None => return Ok(None),
                Some(Err(err)) => return Err(Box::new(err)),
                Some(Ok(frame)) => {
                    if let Ok(data) = frame.into_data()
                        && !data.is_empty()
                    {
                        return Ok(Some(String::from_utf8(data.to_vec())?));
                    }
                }
            }
        }
    }

    /// Collect all remaining frames into a list of individual DATA frame strings.
    pub async fn collect_frames(
        mut self,
        per_frame_timeout: Duration,
    ) -> Result<Vec<String>, Box<dyn Error + Send + Sync>> {
        let mut frames = Vec::new();
        while let Some(chunk) = self.next_data_frame(per_frame_timeout).await? {
            frames.push(chunk);
        }
        Ok(frames)
    }

    /// Abort the underlying TCP/HTTP connection immediately to simulate mid-flight client disconnect.
    pub fn disconnect(self) {
        drop(self);
    }
}

impl Drop for StreamingResponse {
    fn drop(&mut self) {
        self.driver.abort();
    }
}

/// Open a live `hyper` HTTP/1.1 GET request with optional custom headers, returning as soon as
/// response headers commit (before reading body frames).
pub async fn open_get(
    addr: SocketAddr,
    path: &str,
    extra_headers: &[(&str, &str)],
) -> Result<StreamingResponse, Box<dyn Error + Send + Sync>> {
    let stream = TcpStream::connect(addr).await?;
    let io = hyper_util::rt::TokioIo::new(stream);
    let (mut sender, conn) = hyper::client::conn::http1::handshake(io).await?;
    let driver = tokio::spawn(async move {
        let _ = conn.await;
    });

    let mut req = http::Request::builder()
        .method(http::Method::GET)
        .uri(path)
        .header(http::header::HOST, "localhost");
    for &(name, value) in extra_headers {
        req = req.header(
            HeaderName::from_bytes(name.as_bytes())?,
            HeaderValue::from_str(value)?,
        );
    }
    let request = req.body(Empty::<Bytes>::new())?;
    let response = tokio::time::timeout(Duration::from_secs(5), sender.send_request(request))
        .await
        .map_err(|_| format!("timed out waiting for headers on {path}"))??;
    let status = response.status();
    let headers = response.headers().clone();
    let body = response.into_body();
    Ok(StreamingResponse {
        status,
        headers,
        body,
        driver,
    })
}

/// Perform a full HTTP/1.1 GET request via `hyper` and collect the complete body.
pub async fn get_full(
    addr: SocketAddr,
    path: &str,
) -> Result<HttpResponse, Box<dyn Error + Send + Sync>> {
    get_full_with_headers(addr, path, &[]).await
}

/// Perform a full HTTP/1.1 GET request with custom headers via `hyper`.
pub async fn get_full_with_headers(
    addr: SocketAddr,
    path: &str,
    extra_headers: &[(&str, &str)],
) -> Result<HttpResponse, Box<dyn Error + Send + Sync>> {
    let stream = open_get(addr, path, extra_headers).await?;
    let status = stream.status;
    let headers = stream.headers.clone();
    let frames = stream.collect_frames(Duration::from_secs(5)).await?;
    Ok(HttpResponse {
        status,
        headers,
        body: frames.concat(),
    })
}

/// Perform a streaming HTTP/1.1 GET request via `hyper` and capture every individual DATA frame.
pub async fn get_frames(
    addr: SocketAddr,
    path: &str,
) -> Result<(StatusCode, HeaderMap, Vec<String>), Box<dyn Error + Send + Sync>> {
    let stream = open_get(addr, path, &[]).await?;
    let status = stream.status;
    let headers = stream.headers.clone();
    let frames = stream.collect_frames(Duration::from_secs(5)).await?;
    Ok((status, headers, frames))
}
