//! Native media, attachments, form state and authoring behavior regressions.
use effect::{Effect, Exit};
use std::{
    future::Future,
    pin::pin,
    sync::Arc,
    task::{Context, Poll, Wake, Waker},
};
struct ThreadWake(std::thread::Thread);
impl Wake for ThreadWake {
    fn wake(self: Arc<Self>) {
        self.0.unpark();
    }
    fn wake_by_ref(self: &Arc<Self>) {
        self.0.unpark();
    }
}
fn block_on<F: Future>(future: F) -> F::Output {
    let waker = Waker::from(Arc::new(ThreadWake(std::thread::current())));
    let mut cx = Context::from_waker(&waker);
    let mut future = pin!(future);
    loop {
        match future.as_mut().poll(&mut cx) {
            Poll::Ready(v) => return v,
            Poll::Pending => std::thread::park(),
        }
    }
}
#[allow(clippy::needless_pass_by_value)]
fn success<A: Send + 'static, E: std::fmt::Debug + Send + 'static, R: Send + Sync + 'static>(
    effect: Effect<A, E, R>,
    env: Arc<R>,
) -> Result<A, String> {
    match block_on(effect.run(env)) {
        Exit::Success(value) => Ok(value),
        Exit::Fail(error) => Err(format!("expected success; failure: {error:?}")),
        Exit::Die(defect) => Err(format!("expected success; defect: {defect:?}")),
        Exit::Interrupted => Err("expected success; interrupted".into()),
        Exit::FinalizationFailed(failure) => Err(format!(
            "expected success; finalization failed: {failure:?}"
        )),
    }
}
const fn nz(value: usize) -> std::num::NonZeroUsize {
    std::num::NonZeroUsize::MIN.saturating_add(value.saturating_sub(1))
}
#[path = "media_forms/assets.rs"]
mod assets;
#[path = "media_forms/authoring.rs"]
mod authoring;
#[path = "media_forms/experience.rs"]
mod experience;
#[path = "media_forms/flows.rs"]
mod flows;
#[path = "media_forms/forms.rs"]
mod forms;
#[path = "media_forms/render.rs"]
mod render;
fn request(uri: &str) -> Result<effect_server::Request, String> {
    let native = http::Request::builder()
        .uri(uri)
        .body(effect_server::native::axum::body::Body::empty())
        .map_err(|error| error.to_string())?;
    let cancel = effect::Cancellation::try_new().map_err(|error| error.to_string())?;
    effect_server::Request::from_native(native, cancel).map_err(|error| error.to_string())
}
const fn form_policy() -> effect_cms::attachments::MediaFormPolicy {
    use effect_server::{BodyLimit, ByteFieldBounds, ByteFormPolicy, MultipartPolicy};
    let bound = nz(4096);
    let values = ByteFieldBounds {
        count: nz(32),
        bytes: bound,
    };
    effect_cms::attachments::MediaFormPolicy {
        urlencoded: ByteFormPolicy {
            body: BodyLimit::new(bound),
            fields: nz(64),
            values,
        },
        multipart: MultipartPolicy {
            body: BodyLimit::new(bound),
            part_bytes: bound,
            header_bytes: bound,
            max_headers: nz(64),
            parts: nz(64),
            field_bytes: bound,
            memory_bytes: bound,
        },
        multipart_fields: nz(64),
        multipart_values: values,
        file_memory: 4096,
        query_segments: nz(64),
        body_segments: nz(64),
    }
}
#[path = "support/native_http.rs"]
mod native_http;
