//! The authoring managed route.
//!
//! The source registered one `POST` authoring route with its name, path,
//! permissions and the `authoring` category through the shared routing owner. An
//! absent authoring service, name or path performs no registration.
//!
//! The Rust contract delegates to the routing owner's typed registration: the
//! consumer supplies the router, the mounter and the access control records, and
//! this owner supplies only the managed-route description and handler.

use std::sync::Arc;

use effect_server::Router;

use super::contracts::AuthoringHandlerError;
use super::runtime::AuthoringService;
use crate::routing::{
    AccessControl, ManagedRoute, ManagedRouteError, ManagedRouteMounter, ManagedRouteRegistration,
    register,
};

/// Route registration and its optional synchronization fiber under the same effect.
type AuthoringRouteStart<A, T, X, R> = effect::Effect<
    (
        crate::routing::RegisteredRoutes<AuthoringHandlerError<A, T>, R>,
        Option<effect::Fiber<(), X>>,
    ),
    X,
    R,
>;
/// Optional authoring router and registration, or the managed registration error.
type AuthoringRouteRegistration<A, T, R> = Result<
    (
        Option<Router<AuthoringHandlerError<A, T>, R>>,
        Option<ManagedRouteRegistration<AuthoringHandlerError<A, T>, R>>,
    ),
    ManagedRouteError,
>;

/// The managed-route category used by the source authoring route.
pub const AUTHORING_ROUTE_CATEGORY: &str = "authoring";

/// Configures the authoring route service.
pub struct AuthoringRouteServiceOptions<A, T, R>
where
    A: Send + 'static,
    T: Send + 'static,
    R: Send + Sync + 'static,
{
    /// The route name.
    pub route_name: String,
    /// The route path.
    pub path: String,
    /// The authoring service, or absent for a declaration without a handler.
    pub authoring: Option<Arc<dyn AuthoringService<A, T, R>>>,
    /// The managed access control.
    pub access: AccessControl<AuthoringHandlerError<A, T>, R>,
    /// The declared permissions.
    pub permissions: Vec<String>,
}

impl<A, T, R> Clone for AuthoringRouteServiceOptions<A, T, R>
where
    A: Send + 'static,
    T: Send + 'static,
    R: Send + Sync + 'static,
{
    fn clone(&self) -> Self {
        Self {
            route_name: self.route_name.clone(),
            path: self.path.clone(),
            authoring: self.authoring.clone(),
            access: self.access.clone(),
            permissions: self.permissions.clone(),
        }
    }
}

/// The authoring route service.
pub struct AuthoringRouteService<A, T, R>
where
    A: Send + 'static,
    T: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Consumer route service options.
    options: AuthoringRouteServiceOptions<A, T, R>,
    /// Underlying managed route service configured with `options.access`.
    routes: crate::routing::Service<AuthoringHandlerError<A, T>, R>,
}

impl<A, T, R> Clone for AuthoringRouteService<A, T, R>
where
    A: Send + 'static,
    T: Send + 'static,
    R: Send + Sync + 'static,
{
    fn clone(&self) -> Self {
        Self {
            options: self.options.clone(),
            routes: self.routes.clone(),
        }
    }
}

impl<A, T, R> AuthoringRouteService<A, T, R>
where
    A: Send + 'static,
    T: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Construct the route service from its complete configuration.
    #[must_use]
    pub fn new(options: AuthoringRouteServiceOptions<A, T, R>) -> Self {
        let routes = crate::routing::Service::new(crate::routing::Options {
            access: options.access.clone(),
            routes: Vec::new(),
        });
        Self { options, routes }
    }

    /// Register and start metadata synchronization under the application's existing scope.
    pub fn register_and_start_routes<X>(
        &self,
        execution: &crate::routing::RouteExecution<R, X>,
        owner: &effect::Scope<X>,
        router: Option<Router<AuthoringHandlerError<A, T>, R>>,
        mounter: Option<&ManagedRouteMounter<AuthoringHandlerError<A, T>, R>>,
    ) -> AuthoringRouteStart<A, T, X, R>
    where
        A: std::fmt::Display,
        T: std::fmt::Display,
        X: From<crate::routing::ManagedStartError<AuthoringHandlerError<A, T>>>
            + Send
            + Sync
            + 'static,
        R: effect::HasClock + effect::HasConsole + effect::HasTaskSpawner,
    {
        let authority = match (|| execution.storage.capture(execution.try_clone()?))() {
            Ok(authority) => authority,
            Err(error) => {
                return effect::effect_from_result! { once; storage: &execution.storage, result: Err(execution.storage.capacity_error(error)), };
            }
        };
        let service = self.clone();
        let owner = match owner.try_clone() {
            Ok(owner) => owner,
            Err(error) => {
                return effect::effect_from_result! { once; storage: &execution.storage, result: Err(execution.storage.capacity_error(error)), };
            }
        };
        let mounter = mounter.cloned();
        let has_router = router.is_some();
        effect::effect! {
            bind;
            storage: &execution.storage,
            program: effect::effect_try_sync! {
                once;
                storage: &execution.storage,
                body: move || {
                    let registrations = has_router
                        .then(|| service.translation_route())
                        .flatten()
                        .into_iter()
                        .collect();
                    service.routes.with_routes(registrations)
                },
                on_error: |error| X::from(crate::routing::ManagedStartError::Registration(error)),
            },
            body: move |routes| crate::cms! {
                register_routes; service: routes, execution: authority.value(), scope: &owner,
                router: router.clone(), mounter: mounter.as_ref(),
            },
        }
    }

    /// Admit, protect and mount the authoring route.
    ///
    /// # Errors
    ///
    /// Returns [`ManagedRouteError`] when the route cannot be protected or mounted.
    pub fn register_routes(
        &self,
        router: Option<Router<AuthoringHandlerError<A, T>, R>>,
        mounter: Option<&ManagedRouteMounter<AuthoringHandlerError<A, T>, R>>,
    ) -> AuthoringRouteRegistration<A, T, R> {
        if router.is_none() {
            return Ok((router, None));
        }
        let Some(route) = self.translation_route() else {
            return Ok((router, None));
        };
        register(router, &self.options.access, mounter, &route)
    }

    /// Build the managed authoring translation route when name, path, and authoring service are present.
    fn translation_route(&self) -> Option<ManagedRoute<AuthoringHandlerError<A, T>, R>> {
        if self.options.route_name.is_empty() || self.options.path.is_empty() {
            return None;
        }
        let handler = self
            .options
            .authoring
            .as_ref()?
            .translate_localized_content();
        let mut route = ManagedRoute::new(
            self.options.route_name.as_str(),
            "POST",
            self.options.path.as_str(),
            handler,
        );
        route.permissions.clone_from(&self.options.permissions);
        AUTHORING_ROUTE_CATEGORY.clone_into(&mut route.category);
        Some(route)
    }
}
