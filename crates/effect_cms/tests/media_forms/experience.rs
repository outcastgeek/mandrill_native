//! Source `media_asset_experience_test.go` generic mutation pipeline through real services.
use super::native_http::{self, Env, Handler};
use super::*;
use effect::{
    AtomicRef, effect, effect_from_result, effect_map, effect_map_error, effect_sync,
    effect_try_sync,
};
use effect_cms::{
    commands,
    definitions::*,
    forms,
    media::{assets::*, flows::*, management::*, runtime::*, surface::MediaQuery},
    validation, *,
};
use effect_server::{Request, Route, Scalar, ServerError};
use std::{
    collections::BTreeMap,
    sync::{
        Mutex, PoisonError,
        atomic::{AtomicBool, AtomicI64, Ordering},
    },
};

#[derive(Debug)]
enum Error {
    Validation(validation::ValidationError),
    Pagination(rendering::PaginationError),
    Query(queries::QueryError),
    Other(String),
}
impl Error {
    fn other(message: impl std::fmt::Display) -> Self {
        Self::Other(message.to_string())
    }
}
impl From<rendering::PaginationError> for Error {
    fn from(error: rendering::PaginationError) -> Self {
        Self::Pagination(error)
    }
}
impl From<queries::QueryError> for Error {
    fn from(error: queries::QueryError) -> Self {
        Self::Query(error)
    }
}
impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Validation(error) => write!(f, "{error}"),
            Self::Pagination(error) => write!(f, "{error}"),
            Self::Query(error) => write!(f, "{error}"),
            Self::Other(message) => f.write_str(message),
        }
    }
}
impl std::error::Error for Error {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Validation(error) => Some(error),
            Self::Pagination(error) => Some(error),
            Self::Query(error) => Some(error),
            Self::Other(_) => None,
        }
    }
}

#[derive(Clone, Default)]
struct Store {
    records: Arc<Mutex<BTreeMap<String, MediaAssetRecord>>>,
    trace: Arc<Mutex<Vec<String>>>,
    fail_create: Arc<AtomicBool>,
}
impl MediaAssetStore<Error, Env> for Store {
    fn get_by_id(&self, id: commands::InputBytes) -> Effect<Option<MediaAssetRecord>, Error, Env> {
        let store = self.clone();
        effect_sync! {body: move || {
            store
                .trace
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .push(format!("read:{id:?}"));
            store
                .records
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .get(&String::from_utf8_lossy(id.as_bytes()).into_owned())
                .cloned()
        }}
    }
    fn get_by_ids(
        &self,
        ids: Vec<commands::InputBytes>,
    ) -> Effect<BTreeMap<commands::InputBytes, MediaAssetRecord>, Error, Env> {
        let store = self.clone();
        effect_sync! {body: move || {
            let records = store.records.lock().unwrap_or_else(PoisonError::into_inner);
            ids.iter()
                .filter_map(|id| {
                    records
                        .get(&String::from_utf8_lossy(id.as_bytes()).into_owned())
                        .map(|record| (id.clone(), record.clone()))
                })
                .collect()
        }}
    }
    fn list(&self, query: MediaQuery) -> Effect<Option<MediaAssetListResult>, Error, Env> {
        let store = self.clone();
        effect_try_sync! {body: move || {
            let items: Vec<_> = store
                .records
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .values()
                .filter(|record| {
                    query.search.is_empty()
                        || record
                            .title
                            .as_bytes()
                            .windows(query.search.as_bytes().len())
                            .any(|value| value == query.search.as_bytes())
                })
                .cloned()
                .collect();
            let total = i64::try_from(items.len()).map_err(|_| Error::other("item count overflow"))?;
            Ok(Some(MediaAssetListResult { total, items }))
        }}
    }
    fn create(&self, record: AtomicRef<MediaAssetRecord>) -> Effect<(), Error, Env> {
        let store = self.clone();
        effect! {
            let store = store.clone();
            let record = record.clone();
            let value = record.with(Clone::clone)?;
            effect_try_sync! {body: move || {
                store
                    .trace
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .push("store:create".into());
                if store.fail_create.load(Ordering::SeqCst) {
                    return Err(Error::other("consumer-create-failed"));
                }
                store
                    .records
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .insert(value.id.clone(), value.clone());
                Ok(())
            }}?;
        }
    }
    fn update(&self, record: AtomicRef<MediaAssetRecord>) -> Effect<(), Error, Env> {
        let store = self.clone();
        effect! {
            let store = store.clone();
            let record = record.clone();
            let value = record.with(Clone::clone)?;
            effect_sync! {body: move || {
                store
                    .trace
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .push("store:update".into());
                store
                    .records
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .insert(value.id.clone(), value.clone());
            }}?;
        }
    }
    fn delete(&self, id: commands::InputBytes) -> Effect<(), Error, Env> {
        let store = self.clone();
        effect_sync! {body: move || {
            store
                .trace
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .push("store:delete".into());
            store
                .records
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .remove(&String::from_utf8_lossy(id.as_bytes()).into_owned());
        }}
    }
}

type Experience = MediaAssetServiceBindings<Error, Env>;
struct Fixture {
    experience: Experience,
    store: Arc<Store>,
    clock: Arc<AtomicI64>,
}
#[derive(Clone, Copy)]
enum Action {
    New,
    Edit,
    Delete,
}
impl Action {
    const fn segment(self) -> &'static str {
        match self {
            Self::New => "new",
            Self::Edit => "edit",
            Self::Delete => "delete",
        }
    }
}
#[allow(clippy::needless_pass_by_value)]
fn native_error(error: ServerError) -> Error {
    Error::other(error.to_string())
}
fn route_path(_request: &Request, route: &str, params: &[(String, String)]) -> String {
    match route {
        "library" => "/en/content/media/library".into(),
        "new" | "new_post" => "/en/content/media/new".into(),
        "edit" | "edit_post" => format!(
            "/en/content/media/{}/edit",
            params
                .iter()
                .find(|(name, _)| name == "id")
                .map_or("", |(_, id)| id.as_str())
        ),
        "delete" => format!(
            "/en/content/media/{}/delete",
            params
                .iter()
                .find(|(name, _)| name == "id")
                .map_or("", |(_, id)| id.as_str())
        ),
        _ => format!("/{route}"),
    }
}
fn request_context(request: &Request) -> Result<Arc<CMSRequestContext>, Error> {
    request
        .try_clone()
        .map(|owned| Arc::new(CMSRequestContext::new(owned, None)))
        .map_err(Error::other)
}
fn source_forms(service: FormService<Error, Env>) -> forms::FormPageSource<(), Error, Env> {
    let new = service.clone();
    let edit = service.clone();
    let rehydrate = service.clone();
    forms::bind_form_page_source(
        Some(Arc::new(move |_, request, kind| {
            match request_context(request) {
                Ok(context) => effect_map! {
                    program: effect_map_error! {
                        program: new.new_page(context, request, kind),
                        map: |error| Error::other(error.to_string()),
                    },
                    map: Some,
                },
                Err(error) => effect_from_result! { once; result: Err(error), },
            }
        })),
        Some(Arc::new(move |_, request, kind| {
            match request_context(request) {
                Ok(context) => effect_map! {
                    program: effect_map_error! {
                        program: edit.edit_page(context, request, kind),
                        map: |error| Error::other(error.to_string()),
                    },
                    map: Some,
                },
                Err(error) => effect_from_result! { once; result: Err(error), },
            }
        })),
        Some(Arc::new(
            move |_, request, kind, mode, result| match request_context(request) {
                Ok(context) => effect_map! {
                    program: effect_map_error! {
                        program: rehydrate.rehydrate(context, request, kind, mode, result.clone()),
                        map: |error| Error::other(error.to_string()),
                    },
                    map: Some,
                },
                Err(error) => effect_from_result! { once; result: Err(error), },
            },
        )),
        Some(Arc::new(
            move |_, request, kind, mode| match request_context(request) {
                Ok(context) => effect_map! {
                    program: effect_map_error! {
                        program: service.page(context, request, kind, mode),
                        map: |error| Error::other(error.to_string()),
                    },
                    map: Some,
                },
                Err(error) => effect_from_result! { once; result: Err(error), },
            },
        )),
    )
}
#[allow(clippy::type_complexity)]
fn build_services(
    store: &Arc<Store>,
) -> (
    ResourceRegistry,
    DefinitionServiceSet<Error, Env>,
    validation::Bindings<commands::CommandInput, Error, Env>,
    commands::ResourceCommandBindings<Error, Env>,
) {
    let routes = ResourceRouteSet {
        list: "library".into(),
        new: "new".into(),
        new_post: "new_post".into(),
        edit: "edit".into(),
        edit_post: "edit_post".into(),
        delete: "delete".into(),
        ..Default::default()
    };
    let resources: ResourceRegistry =
        Arc::new(new_definition_registry([new_media_resource_definition(
            MediaResourceDefinitionOptions {
                kind: ResourceKind::new("media"),
                management_routes: routes,
                ..Default::default()
            },
        )]));
    let policy = form_policy();
    let mut set_options = DefinitionServiceSetOptions::<Error, Env>::new(
        validation::ActionFormPolicy {
            urlencoded: policy.urlencoded,
            query_segments: policy.query_segments,
            body_segments: policy.body_segments,
        },
        nz(24),
    );
    set_options.resources = Some(resources.clone());
    let trace = store.trace.clone();
    set_options.validators.command_input = Some(Arc::new(move |input| {
        trace
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(format!("input:{}", input.action.as_str()));
        Ok(())
    }));
    let trace = store.trace.clone();
    set_options.validators.validation = Some(Arc::new(move |result| {
        trace
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(format!("validation:{}", result.code.as_str()));
        Ok(())
    }));
    let trace = store.trace.clone();
    set_options.validators.mutation = Some(Arc::new(move |result| {
        trace
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(format!("result:{}", result.action.as_str()));
        Ok(())
    }));
    let validation_bindings = set_options.validation_bindings.clone();
    let command_bindings = set_options.command_bindings.clone();
    let services = new_definition_service_set(set_options);
    (resources, services, validation_bindings, command_bindings)
}
fn build_management_options(
    runtime: MediaAssetStoreRuntime<Error, Env>,
    services: &DefinitionServiceSet<Error, Env>,
) -> MediaAssetManagementOptions<Error, Env> {
    let validation = services.validation.clone();
    let commands = services.commands.clone();
    MediaAssetManagementOptions {
        runtime,
        resource_kind: ResourceKind::new("media"),
        library_page_size: 24,
        picker_page_size: 8,
        shortcode_page_size: 4,
        io: MediaFlowIO {
            form: None,
            form_policy: form_policy(),
            on_form_error: Arc::new(native_error),
            write_error: None,
            write_patch: None,
            write_patches: None,
            write_html_status: None,
            write_html: None,
        },
        require_access: None,
        request_language: Some(Arc::new(|_| "en".into())),
        mutation_route_path: Some(Arc::new(|language, route, _| {
            format!("/{language}/content/media/{route}")
        })),
        csrf_token: None,
        csrf_field_name: None,
        render_html: Some(Arc::new(|_, markup| {
            let rendered = markup.as_ref().map_or_else(
                || Ok(String::new()),
                effect_cms::render_html_to_string,
            );
            effect_sync! {
                once;
                body: move || match rendered {
                    Ok(html) => effect_server::reply! { html(effect_server::HtmlContent::trusted(html)) },
                    Err(error) => effect_server::reply! { text(format!("render error: {error}")) },
                }
            }
        })),
        render_picker: None,
        list_page: None,
        form_page: None,
        validation: Some(Arc::new(move || Some(validation.clone()))),
        commands: Some(Arc::new(move || Some(commands.clone()))),
        on_mutation_error: Arc::new(|failure| Error::other(failure.to_string())),
        validate_input: None,
        translate_key: None,
        translate_args: None,
        url_required_key: "URL required".into(),
        bad_request_key: "Bad request".into(),
        internal_error_key: "Internal error".into(),
        not_found_key: "Not found".into(),
    }
}
fn fixture() -> Result<Fixture, String> {
    let store = Arc::new(Store::default());
    let clock = Arc::new(AtomicI64::new(100));
    let (resources, services, validation_bindings, command_bindings) = build_services(&store);
    let now = clock.clone();
    let runtime = new_media_asset_store_runtime(MediaAssetStoreRuntimeOptions {
        assets: Some(store.clone()),
        default_page_size: 24,
        current_user_id: Some(Arc::new(|_| "editor-1".into())),
        new_id: Some(Arc::new(|| "asset-created".into())),
        now_unix: Some(Arc::new(move || now.load(Ordering::SeqCst))),
        route_path: Some(Arc::new(route_path)),
        routes: MediaAssetStoreRuntimeRoutes {
            library: "library".into(),
            new: "new".into(),
            edit: "edit".into(),
            ..Default::default()
        },
        ..Default::default()
    })
    .map_err(|error| error.to_string())?;
    let management = build_management_options(runtime.clone(), &services);
    let policy = form_policy();
    let experience = new_media_asset_service(MediaAssetServiceOptions {
        bindings: MediaAssetManagementControllerBindingOptions {
            management,
            resources,
            route_path: Some(Arc::new(route_path)),
            forms: source_forms(services.forms),
            context: Arc::new(()),
            render_page: None,
            render_form_page: Some(Arc::new(|request, page| {
                effect_cms::resourcepages::new_resource_page_renderer(
                    effect_cms::resourcepages::ResourcePageRendererOptions::default(),
                )
                .form_page(request, page)
                .unwrap_or_else(|error| {
                    let message = error.to_string();
                    effect_html::SharedHtml::from_node(effect_html::html! { (message) })
                })
            })),
            resolve_url: None,
            state: None,
            page_options: effect_cms::rendering::DefinitionResourcePageBuilderOptions::default(),
            invalid_request_error: Arc::new(|message| Error::other(message.to_owned())),
        },
        runtime_bindings: MediaAssetStoreRuntimeBindingOptions::default(),
        route_names: MediaManagementRouteNames::default(),
        route_permissions: MediaManagementRoutePermissions::default(),
        access: effect_cms::routing::AccessControl::default(),
        commands: MediaAssetCommandBindingOptions {
            runtime,
            kind: ResourceKind::new("media"),
            redirect_route: "library".into(),
            invalid_request_error: Arc::new(|message| Error::other(message.to_owned())),
            form: None,
            form_policy: policy,
        },
        validation: MediaAssetValidationBindingOptions {
            kind: ResourceKind::new("media"),
            url_required_message: Some(Arc::new(|_| "media URL is required".into())),
            invalid_request_error: Arc::new(|| Error::other("invalid media identity")),
            form: None,
            validation_error: Arc::new(Error::Validation),
            on_form_error: Arc::new(native_error),
            form_policy: policy.urlencoded,
            multipart_policy: policy.multipart,
            multipart_fields: policy.multipart_fields,
            multipart_values: policy.multipart_values,
            file_memory: policy.file_memory,
            query_segments: policy.query_segments,
            body_segments: policy.body_segments,
        },
    })
    .map_err(|error| error.to_string())?;
    experience.bind_resource_validation(&validation_bindings);
    experience.bind_resource_commands(&command_bindings);
    Ok(Fixture {
        experience,
        store,
        clock,
    })
}
fn capture_route(action: Action) -> Result<Route<String>, String> {
    let scalar = Scalar::new(
        |raw| Ok::<String, ServerError>(raw.to_owned()),
        |value: &String| Ok(value.clone()),
    );
    let suffix = format!("/{}", action.segment());
    effect_server::route! {literal("/en/content/media");capture("id",scalar);literal(suffix.as_str());}
        .map_err(|error| error.to_string())
}
fn send(
    fixture: &Fixture,
    action: Action,
    id: Option<&str>,
    body: &str,
) -> Result<native_http::Response, String> {
    let controller = fixture.experience.controller();
    let handler: Handler<Error> = Arc::new(move |request| match action {
        Action::New => controller.create(request),
        Action::Edit => controller.update(request),
        Action::Delete => controller.delete(request),
    });
    let segment = action.segment();
    let uri = id.map_or_else(
        || "/en/content/media/new".into(),
        |id| format!("/en/content/media/{id}/{segment}"),
    );
    let route = id.map(|_| capture_route(action)).transpose()?;
    native_http::deliver_at(
        handler,
        Arc::new(native_error),
        |error| native_error(ServerError::Memory(error)),
        http::Method::POST,
        uri,
        body.to_owned(),
        route,
    )
}
fn form(url: &str, title: &str, kind: &str, status: &str) -> String {
    format!("kind={kind}&source_kind=remote&url={url}&status={status}&title={title}")
}
fn assert_redirect(response: &native_http::Response) {
    assert_eq!(response.status, http::StatusCode::SEE_OTHER);
    assert_eq!(
        response
            .headers
            .get(http::header::LOCATION)
            .and_then(|value| value.to_str().ok()),
        Some("/en/content/media/library")
    );
}

#[test]
fn media_experience_create_update_delete_use_generic_command_pipeline() -> Result<(), String> {
    let fixture = fixture()?;
    let created = send(
        &fixture,
        Action::New,
        None,
        &form(
            "https%3A%2F%2Fexample.test%2Fnew.jpg",
            "New+Media+Asset",
            "image",
            "ready",
        ),
    )?;
    assert_redirect(&created);
    let initial = fixture
        .store
        .records
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .get("asset-created")
        .cloned()
        .ok_or("consumer create persisted record")?;
    assert_eq!(initial.title, "New Media Asset");
    assert_eq!(initial.url, "https://example.test/new.jpg");
    assert_eq!(initial.created_by, "editor-1");
    assert_eq!((initial.created_at, initial.updated_at), (100, 100));
    fixture.clock.store(200, Ordering::SeqCst);
    let updated = send(
        &fixture,
        Action::Edit,
        Some("asset-created"),
        &form(
            "https%3A%2F%2Fexample.test%2Fupdated.mp4",
            "Updated+Media+Asset",
            "video",
            "archived",
        ),
    )?;
    assert_redirect(&updated);
    let record = fixture
        .store
        .records
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .get("asset-created")
        .cloned()
        .ok_or("consumer update retained record")?;
    assert_eq!(record.kind, "video");
    assert_eq!(record.status, "archived");
    assert_eq!(record.title, "Updated Media Asset");
    assert_eq!(record.url, "https://example.test/updated.mp4");
    assert_eq!((record.created_at, record.updated_at), (100, 200));
    let deleted = send(&fixture, Action::Delete, Some("asset-created"), "")?;
    assert_redirect(&deleted);
    assert!(
        fixture
            .store
            .records
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .is_empty()
    );
    let trace = fixture
        .store
        .trace
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    let writes: Vec<_> = trace
        .iter()
        .filter(|entry| entry.starts_with("store:"))
        .cloned()
        .collect();
    assert_eq!(writes, vec!["store:create", "store:update", "store:delete"]);
    for action in ["create", "update", "delete"] {
        let input = format!("input:{action}");
        assert_eq!(
            trace.iter().filter(|entry| **entry == input).count(),
            2,
            "validation and command owners both validated {action}"
        );
        let write = format!("store:{action}");
        let result = format!("result:{action}");
        assert!(
            trace.iter().position(|entry| entry == &write)
                < trace.iter().position(|entry| entry == &result)
        );
    }
    drop(trace);
    Ok(())
}

#[test]
fn media_experience_rejects_missing_url_before_generic_executor_or_store_write()
-> Result<(), String> {
    let fixture = fixture()?;
    let response = send(
        &fixture,
        Action::New,
        None,
        &form("", "Rejected+Asset", "image", "ready"),
    )?;
    assert_eq!(response.status, http::StatusCode::OK);
    assert!(
        response.body.contains("media URL is required"),
        "rejected body: {}",
        response.body
    );
    assert!(response.headers.get(http::header::LOCATION).is_none());
    assert!(
        fixture
            .store
            .records
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .is_empty()
    );
    let trace = fixture
        .store
        .trace
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    assert_eq!(
        trace
            .iter()
            .filter(|entry| entry.as_str() == "input:create")
            .count(),
        1
    );
    assert!(
        !trace
            .iter()
            .any(|entry| entry.starts_with("store:") || entry.starts_with("result:"))
    );
    drop(trace);
    Ok(())
}

#[test]
fn media_experience_consumer_create_failure_never_publishes_success_or_mutation_result()
-> Result<(), String> {
    let fixture = fixture()?;
    fixture.store.fail_create.store(true, Ordering::SeqCst);
    let response = send(
        &fixture,
        Action::New,
        None,
        &form(
            "https%3A%2F%2Fexample.test%2Fnew.jpg",
            "Failed+Asset",
            "image",
            "ready",
        ),
    )?;
    assert_eq!(response.status, http::StatusCode::INTERNAL_SERVER_ERROR);
    assert!(response.headers.get(http::header::LOCATION).is_none());
    assert!(
        fixture
            .store
            .records
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .is_empty()
    );
    let trace = fixture
        .store
        .trace
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    assert_eq!(
        trace
            .iter()
            .filter(|entry| entry.as_str() == "store:create")
            .count(),
        1
    );
    assert!(!trace.iter().any(|entry| entry.starts_with("result:")
        || entry == "store:update"
        || entry == "store:delete"));
    drop(trace);
    Ok(())
}
