//! Ordered registrar composition using the application's existing native scope.
use crate::routing::{ManagedRouteMounter, ManagedStartError, RegisteredRoutes, RouteExecution};
use effect::{Effect, Fiber, HasClock, HasConsole, HasTaskSpawner, Scope, effect, effect_map};
use effect_server::Router;
use std::{fmt, sync::Arc};
/// Registered router/routes together with startup synchronization fibers owned by the caller scope.
pub struct RouteRegistrationBatch<E: Send + 'static, X: Send + 'static, R: Send + Sync + 'static> {
    /// Router and route metadata produced by this registration batch.
    pub registered: RegisteredRoutes<E, R>,
    /// Startup synchronization fibers retained by the caller's scope.
    pub synchronizations: Vec<Fiber<(), X>>,
}
/// Register a service's routes using the supplied execution, owner scope, router, and optional mounter.
pub type RouteRegistrar<E, X, R> = Arc<
    dyn Fn(
            &RouteExecution<R, X>,
            &Scope<X>,
            Option<Router<E, R>>,
            Option<&ManagedRouteMounter<E, R>>,
        ) -> Effect<RouteRegistrationBatch<E, X, R>, X, R>
        + Send
        + Sync
        + 'static,
>;
/// Ordered optional registrars composed into one route-registration capability.
pub struct RouteService<E: Send + 'static, X: Send + 'static, R: Send + Sync + 'static> {
    /// Shared registration sequence; absent entries are skipped.
    registrars: Arc<Vec<Option<RouteRegistrar<E, X, R>>>>,
}
impl<E: Send + 'static, X: Send + 'static, R: Send + Sync + 'static> Clone
    for RouteService<E, X, R>
{
    /// Share the ordered registrar collection.
    fn clone(&self) -> Self {
        Self {
            registrars: self.registrars.clone(),
        }
    }
}
#[must_use]
/// Retain registrars in their supplied execution order.
pub fn new_route_service<E: Send + 'static, X: Send + 'static, R: Send + Sync + 'static>(
    registrars: Vec<Option<RouteRegistrar<E, X, R>>>,
) -> RouteService<E, X, R> {
    RouteService {
        registrars: Arc::new(registrars),
    }
}
impl<E: Send + 'static, X: Send + 'static, R: Send + Sync + 'static> RouteService<E, X, R> {
    /// Run present registrars in order when a router exists, accumulating routes and synchronization fibers.
    pub fn register_routes(
        &self,
        execution: &RouteExecution<R, X>,
        owner: &Scope<X>,
        router: Option<Router<E, R>>,
        mounter: Option<&ManagedRouteMounter<E, R>>,
    ) -> Effect<RouteRegistrationBatch<E, X, R>, X, R> {
        let authority = match execution.try_clone() {
            Ok(authority) => authority,
            Err(error) => {
                return effect::effect_from_result! { once; storage: &execution.storage, result: Err(execution.storage.capacity_error(error)), };
            }
        };
        let owner = match owner.try_clone() {
            Ok(owner) => owner,
            Err(error) => {
                return effect::effect_from_result! {once;storage:&execution.storage,result:Err(execution.storage.capacity_error(error)),};
            }
        };
        let registrars = self.registrars.clone();
        let mounter = mounter.cloned();
        effect! {
            storage: &execution.storage; scopes: &execution.scopes;
            let admitted = effect::effect_from_result! {
                once;
                storage: &authority.storage,
                result: authority.try_clone().map_err(|error| authority.storage.capacity_error(error)),
            };
            let owner=owner.try_clone();let registrars=registrars.clone();let mounter=mounter.clone();let mut current=router.clone();let mut registrations=Vec::new();let mut synchronizations=Vec::new();
            let authority = admitted?;
            let owner = effect::effect_from_result! { once; storage: &authority.storage, result: owner.map_err(|error| authority.storage.capacity_error(error)), }?;
            if current.is_some(){for registrar in registrars.iter().flatten(){let batch=registrar(&authority,&owner,current.take(),mounter.as_ref())?;current=batch.registered.router;registrations.extend(batch.registered.routes);synchronizations.extend(batch.synchronizations);}}
            RouteRegistrationBatch{registered:RegisteredRoutes{router:current,routes:registrations},synchronizations}
        }
    }
}
/// Adapt the canonical managed route service without deferring or dropping startup work.
#[must_use]
pub fn managed_route_registrar<E, X, R>(
    service: crate::routing::Service<E, R>,
) -> RouteRegistrar<E, X, R>
where
    E: fmt::Display + Send + 'static,
    X: From<ManagedStartError<E>> + Send + Sync + 'static,
    R: HasClock + HasConsole + HasTaskSpawner + Send + Sync + 'static,
{
    Arc::new(move |execution, owner, router, mounter| {
        effect_map! {
            storage: &execution.storage,
            program: crate::cms! {
                register_routes;
                service: service,
                execution: execution,
                scope: owner,
                router: router,
                mounter: mounter,
            },
            map: |(registered, sync)| RouteRegistrationBatch {
                registered,
                synchronizations: sync.into_iter().collect(),
            },
        }
    })
}
