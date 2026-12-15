use effect::{Cancellation, Effect, Exit};
use effect_server::{
    BodyLimit, ByteFieldBounds, ByteFormPolicy, Request, native::axum::body::Body,
};
use std::{fmt::Debug, num::NonZeroUsize, sync::Arc};
/// Runs a fixture effect with the unit environment and extracts its successful value.
///
/// # Errors
/// Describes any non-successful exit.
#[allow(clippy::needless_pass_by_value)]
pub fn run<A: Send + 'static, E: Debug + Send + 'static>(
    program: Effect<A, E>,
) -> Result<A, String> {
    match futures_executor::block_on(program.run(Arc::new(()))) {
        Exit::Success(value) => Ok(value),
        other
        @ (Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_)) => {
            Err(format!("unexpected exit: {}", exit_name(other)))
        }
    }
}
fn exit_name<A, E: Debug>(exit: Exit<A, E>) -> String {
    match exit {
        Exit::Success(_) => "success".into(),
        Exit::Fail(e) => format!("failure: {e:?}"),
        Exit::Die(d) => format!("defect: {d:?}"),
        Exit::Interrupted => "interrupted".into(),
        Exit::FinalizationFailed(f) => format!("finalization: {f:?}"),
    }
}
/// Constructs an empty-body request with an independent cancellation token.
///
/// # Errors
/// Returns request construction or cancellation admission failures.
pub fn request(uri: &str) -> Result<Request, String> {
    Request::from_native(
        http::Request::builder()
            .uri(uri)
            .body(Body::empty())
            .map_err(|e| e.to_string())?,
        Cancellation::try_new().map_err(|error| error.to_string())?,
    )
    .map_err(|error| error.to_string())
}
/// Constructs a positive `NonZeroUsize` from a compile-time positive constant.
#[must_use]
pub const fn nz(value: usize) -> NonZeroUsize {
    NonZeroUsize::MIN.saturating_add(value.saturating_sub(1))
}
/// Defines the request and field limits used by composition fixtures.
#[must_use]
pub const fn policy() -> ByteFormPolicy {
    ByteFormPolicy {
        body: BodyLimit::new(NonZeroUsize::MIN.saturating_add(4095)),
        fields: NonZeroUsize::MIN.saturating_add(31),
        values: ByteFieldBounds {
            count: NonZeroUsize::MIN.saturating_add(15),
            bytes: NonZeroUsize::MIN.saturating_add(1023),
        },
    }
}
/// Defines the action form policy used by composition fixtures.
#[must_use]
pub const fn action_policy() -> effect_cms::validation::ActionFormPolicy {
    effect_cms::validation::ActionFormPolicy {
        urlencoded: policy(),
        query_segments: nz(16),
        body_segments: nz(32),
    }
}
/// Constructs the article resource and its routes for composition tests.
#[must_use]
pub fn definition() -> effect_cms::definitions::ResourceDefinition {
    use effect_cms::definitions::*;
    ResourceDefinition {
        kind: ResourceKind::new("article"),
        public_routes: ResourceRouteSet {
            list: "articles".into(),
            detail: "article".into(),
            ..Default::default()
        },
        management_routes: ResourceRouteSet {
            list: "manage-articles".into(),
            dashboard: "manage-dashboard".into(),
            new: "article-new".into(),
            ..Default::default()
        },
        display: ResourceDisplayDefinition {
            list_title_key: "articles.title".into(),
            dashboard_title_key: "articles.dashboard".into(),
            ..Default::default()
        },
        seo: ResourceSEODefinition {
            list_title_key: "articles.title".into(),
            list_description_key: "articles.description".into(),
            indexable_list: true,
            indexable_detail: true,
            ..Default::default()
        },
        sitemap: ResourceSitemapDefinition {
            enabled: true,
            route_name: "sitemap-articles".into(),
            priority: 0.7,
            ..Default::default()
        },
        ..Default::default()
    }
}
