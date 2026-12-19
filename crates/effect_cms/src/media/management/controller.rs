//! Protected media management endpoints and mutation recovery.
use effect::{Defect, Effect, effect, effect_die, effect_map_error, effect_sync};
use effect_server::{Reply, Request};
use effect_html::SharedHtml;
use std::sync::Arc;

/// Resolve an optionally configured service when a request flow needs it.
pub(super) type MediaServiceResolver<T> = Arc<dyn Fn() -> Option<T> + Send + Sync>;
/// Build request-specific flow dependencies from retained shared configuration.
type MediaFlowBuilder<T> = Arc<dyn Fn(&Request) -> T + Send + Sync>;

/// Build inline creation dependencies with typed request-retention failure.
type MediaInlineCreateFlowBuilder<I, E, R> =
    MediaFlowBuilder<Result<MediaInlineCreateFlowOptions<I, E, R>, effect::memory::MemoryError>>;

use crate::commands::InputBytes;
use crate::definitions::{
    RESOURCE_ACTION_CREATE, RESOURCE_ACTION_DELETE, RESOURCE_ACTION_UPDATE, ResourceAction,
};
use crate::media::{
    flows::{
        MediaAttachmentMutationFlowOptions, MediaFlowIO, MediaInlineCreateFlowOptions,
        MediaInlinePreviewFlowOptions, MediaPickerAttachFlowOptions, MediaPickerSearchFlowOptions,
        MediaShortcodeModalFlowOptions, handle_media_attachment_mutation,
        handle_media_inline_create, handle_media_inline_preview, handle_media_picker_attach,
        handle_media_picker_search, handle_media_shortcode_modal, render_media_flow_error,
        resolve_media_flow_surface, valid_media_inline_create_flow,
    },
    runtime::MediaRequestURLResolver,
};
use crate::validation::{ValidationResult, success_validation_result};

/// Authorize a media request, returning an early reply when access is denied.
pub type MediaAccessGuard<E, R> =
    Arc<dyn Fn(&Request, bool) -> Effect<Option<Reply<E, R>>, E, R> + Send + Sync>;
/// Publish an optional rendered media page as a native reply.
pub type MediaHTMLWriter<E, R> =
    Arc<dyn Fn(&Request, Option<SharedHtml>) -> Effect<Reply<E, R>, E, R> + Send + Sync>;
/// Check whether an asset identity exists through a consumer effect.
pub type MediaItemExists<E, R> = Arc<dyn Fn(InputBytes) -> Effect<bool, E, R> + Send + Sync>;

/// Endpoint construction, access, mutation, and fragment-flow dependencies for media management.
pub struct MediaManagementControllerOptions<I, E: Send + 'static, R: Send + Sync + 'static> {
    /// Resource classification used by validation and command execution.
    pub resource_kind: crate::definitions::ResourceKind,
    /// Surface selector identifying inline media requests.
    pub inline_surface: String,
    /// Default item count for the library list query.
    pub list_page_size: i64,
    /// Shared form-reading and fragment reply dependencies.
    pub io: MediaFlowIO<E, R>,
    /// Optional access guard invoked before protected endpoint work.
    pub require_access: Option<MediaAccessGuard<E, R>>,
    /// Optional request resolver for library navigation.
    pub library_path: Option<MediaRequestURLResolver>,
    /// Optional request resolver for mutation redirect language.
    pub request_language: Option<MediaRequestURLResolver>,
    /// Optional mutation-result destination builder.
    pub mutation_route_path: Option<crate::routing::MutationResultRoutePathBuilder>,
    /// Optional request resolver for invalid-request feedback.
    pub bad_request_message: Option<MediaRequestURLResolver>,
    /// Optional request resolver for internal-error feedback.
    pub internal_error_message: Option<MediaRequestURLResolver>,
    /// Optional request resolver for missing-asset feedback.
    pub not_found_message: Option<MediaRequestURLResolver>,
    /// Optional publisher for a built full-page component.
    pub render_html: Option<MediaHTMLWriter<E, R>>,
    /// Optional effectful library page builder.
    pub list_page: Option<super::MediaAssetListPageBuilder<E, R>>,
    /// Optional effectful asset form builder with validation feedback.
    pub form_page: Option<super::MediaFormPageBuilder<E, R>>,
    /// Optional consumer existence check for captured asset IDs.
    pub item_exists: Option<MediaItemExists<E, R>>,
    /// Optional late resolver for the action-validation service.
    pub validation: Option<MediaServiceResolver<crate::validation::ActionValidationService<E, R>>>,
    /// Optional late resolver for the resource command service.
    pub commands: Option<MediaServiceResolver<crate::commands::CommandService<E, R>>>,
    /// Convert classified mutation failures into the consumer error family.
    pub on_mutation_error: Arc<dyn Fn(crate::mutations::MutationFailure<E>) -> E + Send + Sync>,
    /// Optional request-bound picker search flow builder.
    pub picker_search: Option<MediaFlowBuilder<MediaPickerSearchFlowOptions<E, R>>>,
    /// Optional request-bound attachment selection flow builder.
    pub picker_attach: Option<
        MediaFlowBuilder<Result<MediaPickerAttachFlowOptions<E, R>, effect::memory::MemoryError>>,
    >,
    /// Optional request-bound attachment mutation flow builder.
    pub attachment_mutation: Option<
        MediaFlowBuilder<
            Result<MediaAttachmentMutationFlowOptions<E, R>, effect::memory::MemoryError>,
        >,
    >,
    /// Optional request-bound shortcode modal flow builder.
    pub shortcode_modal: Option<
        MediaFlowBuilder<Result<MediaShortcodeModalFlowOptions<E, R>, effect::memory::MemoryError>>,
    >,
    /// Optional request-bound inline asset creation flow builder.
    pub inline_create: Option<MediaInlineCreateFlowBuilder<I, E, R>>,
    /// Optional request-bound inline asset preview flow builder.
    pub inline_preview: Option<MediaFlowBuilder<MediaInlinePreviewFlowOptions<I, E, R>>>,
}
/// Shared controller applying access checks before media page and mutation workflows.
pub struct MediaManagementController<I, E: Send + 'static, R: Send + Sync + 'static> {
    /// Shared endpoint configuration retained across request handlers.
    options: Arc<MediaManagementControllerOptions<I, E, R>>,
}
impl<I, E: Send + 'static, R: Send + Sync + 'static> Clone for MediaManagementController<I, E, R> {
    /// Share the controller's retained option owner.
    fn clone(&self) -> Self {
        Self {
            options: self.options.clone(),
        }
    }
}
/// Retain the supplied media endpoint dependencies in a shared controller.
///
/// # Errors
/// Returns [`crate::media::MediaError::InvalidPageSize`] when `options.list_page_size <= 0`.
pub fn new_media_management_controller<I, E: Send + 'static, R: Send + Sync + 'static>(
    options: MediaManagementControllerOptions<I, E, R>,
) -> Result<MediaManagementController<I, E, R>, crate::media::MediaError> {
    if options.list_page_size <= 0 {
        return Err(crate::media::MediaError::InvalidPageSize(
            options.list_page_size,
        ));
    }
    Ok(MediaManagementController {
        options: Arc::new(options),
    })
}
/// Resolve and trim a request-specific message, returning empty text when absent.
fn media_management_message(
    request: &Request,
    resolve: Option<&MediaRequestURLResolver>,
) -> String {
    resolve.map_or_default(|resolve| resolve(request).trim().to_owned())
}

impl<
    I: Default + Clone + Send + 'static,
    E: std::error::Error + Send + 'static,
    R: Send + Sync + 'static,
> MediaManagementController<I, E, R>
{
    /// Fail with a typed media error mapped through the controller's configured form-error mapper.
    fn fail_media(&self, error: &crate::media::MediaError) -> Effect<Reply<E, R>, E, R> {
        let error = error.clone();
        let on_error = self.options.io.on_form_error.clone();
        effect::effect_fail! {
            error: on_error(error.to_server_error()),
        }
    }
    /// Publish the supplied status and message through the configured flow error renderer.
    fn error(&self, request: &Request, status: u16, message: &str) -> Effect<Reply<E, R>, E, R> {
        match render_media_flow_error(
            request,
            status,
            message,
            self.options.io.write_error.as_ref(),
        ) {
            Ok(program) => program,
            Err(error) => self.fail_media(&error),
        }
    }
    /// Publish the configured internal-error message with HTTP status 500.
    fn internal(&self, request: &Request) -> Effect<Reply<E, R>, E, R> {
        self.error(
            request,
            500,
            &media_management_message(request, self.options.internal_error_message.as_ref()),
        )
    }
    /// Run the configured access guard and short-circuit with its denial reply before the endpoint.
    fn with_access(
        &self,
        request: &Request,
        allow: bool,
        run: crate::routing::RouteHandler<E, R>,
    ) -> Effect<Reply<E, R>, E, R> {
        let controller = self.clone();
        let request = match request.try_clone() {
            Ok(request) => request,
            Err(error) => return effect::effect_die! {defect:effect::Defect::from(error),},
        };
        effect! {let controller=controller.clone();let request_capture = request.try_clone();let run=run.clone();let request = crate::media::assets::checked_media_capture(request_capture)?;
            let denial=match controller.options.require_access.as_ref(){Some(guard)=>guard(&request,allow)?,None=>None};
            match denial{Some(reply)=>reply,None=>run(&request)?}
        }
    }
    /// Build and publish a form with validation feedback, returning internal-error output when unavailable.
    fn form_page(&self, request: &Request, result: ValidationResult) -> Effect<Reply<E, R>, E, R> {
        let controller = self.clone();
        let request = match request.try_clone() {
            Ok(request) => request,
            Err(error) => return effect::effect_die! {defect:effect::Defect::from(error),},
        };
        effect! {let controller=controller.clone();let request_capture = request.try_clone();let result=result.clone();let request = crate::media::assets::checked_media_capture(request_capture)?;
            match (controller.options.form_page.clone(),controller.options.render_html.clone()){
                (Some(build),Some(render))=>match effect! { either; program: build(&request,result), }?{
                    Ok(Some(page))=>render(&request,Some(page))?,_=>controller.internal(&request)?,
                },_=>controller.internal(&request)?,
            }
        }
    }
    /// Authorize the request and publish the configured library page using its admitted media query.
    pub fn list(&self, request: &Request) -> Effect<Reply<E, R>, E, R> {
        let controller = self.clone();
        self.with_access(request,true,Arc::new(move|request|{
            let controller=controller.clone();let request = match request.try_clone() { Ok(request) => request, Err(error) => return effect::effect_die! {defect:effect::Defect::from(error),} };
            effect!{let controller=controller.clone();let request_capture = request.try_clone();let request = crate::media::assets::checked_media_capture(request_capture)?;
                match (controller.options.list_page.clone(),controller.options.render_html.clone()){
                    (Some(build),Some(render))=>match crate::media::surface::media_query_from_request(&request,None,controller.options.list_page_size){
                        Err(crate::media::MediaError::InvalidPage(_) | crate::media::MediaError::Overflow(_))=>controller.error(&request,400,&media_management_message(&request,controller.options.bad_request_message.as_ref()))?,
                        Err(error)=>controller.fail_media(&error)?,
                        Ok(query)=>match effect! { either; program: build(&request,query), }?{
                            Ok(page)=>render(&request,page)?,Err(_)=>controller.internal(&request)?,
                        },
                    },_=>controller.internal(&request)?,
                }
            }
        }))
    }
    /// Authorize creation and choose a full form or inline drawer according to surface and Datastar state.
    pub fn new_form(&self, request: &Request) -> Effect<Reply<E, R>, E, R> {
        let controller = self.clone();
        let datastar = crate::media::surface::media_datastar_request(request);
        self.with_access(request,!datastar,Arc::new(move|request|{
            if !crate::media::surface::media_surface_is_inline(request,&controller.options.inline_surface)||!datastar{
                return controller.form_page(request,success_validation_result(ResourceAction::new(RESOURCE_ACTION_CREATE)));
            }
            let controller=controller.clone();let bad=media_management_message(request,controller.options.bad_request_message.as_ref());
            crate::media::flows::form_flow(request,controller.options.io.clone(),bad,Arc::new(move|request,form|{
                let controller=controller.clone();let request = match request.try_clone() { Ok(request) => request, Err(error) => return effect::effect_die! {defect:effect::Defect::from(error),} };
                effect!{let controller=controller.clone();let request_capture = request.try_clone();let form=form.clone();let request = crate::media::assets::checked_media_capture(request_capture)?;
                    match controller.options.inline_create.clone(){
                        None=>controller.internal(&request)?,
                        Some(build)=>{
                            let flow=crate::media::assets::checked_media_capture(build(&request))?;
                            if !valid_media_inline_create_flow(&flow){controller.internal(&request)?}
                            else if let (Some(current_inputs),Some(preview_items),Some(render_create),Some(write_patch)) =
                                (flow.current_inputs.clone(),flow.preview_items.clone(),flow.render_create.clone(),flow.io.write_patch.clone()) {
                                let surface=resolve_media_flow_surface(&request,&form,flow.surface.as_ref());
                                let current=effect! { either; program: current_inputs(&request,surface,form.clone()), }?;
                                match current{
                                    Err(_)=>controller.internal(&request)?,
                                    Ok(inputs)=>match effect! { either; program: preview_items(&request,inputs), }?{
                                        Err(_)=>controller.internal(&request)?,
                                        Ok(items)=>{
                                            let rendered=render_create(&request,&form,I::default(),String::new(),items);
                                            write_patch(&request,rendered.root_id,"inner".into(),rendered.component)?
                                        }
                                    }
                                }
                            } else { controller.internal(&request)? }
                        }
                    }
                }
            }))
        }))
    }
    /// Check the captured asset ID when a consumer existence callback exists; otherwise assume it exists.
    fn exists(&self, request: &Request) -> Effect<bool, E, R> {
        self.options.item_exists.as_ref().map_or_else(
            || effect_sync! {body:||true},
            |exists| exists(crate::queries::path_value(request, "id").into()),
        )
    }
    /// Authorize editing, reject a missing asset with 404, and build its update form.
    pub fn edit(&self, request: &Request) -> Effect<Reply<E, R>, E, R> {
        let controller = self.clone();
        self.with_access(request,true,Arc::new(move|request|{
            let controller=controller.clone();let request = match request.try_clone() { Ok(request) => request, Err(error) => return effect::effect_die! {defect:effect::Defect::from(error),} };
            effect!{let controller=controller.clone();let request_capture = request.try_clone();let request = crate::media::assets::checked_media_capture(request_capture)?;
                match effect! { either; program: controller.exists(&request), }?{
                    Err(_)=>controller.internal(&request)?,
                    Ok(false)=>controller.error(&request,404,&media_management_message(&request,controller.options.not_found_message.as_ref()))?,
                    Ok(true)=>controller.form_page(&request,success_validation_result(ResourceAction::new(RESOURCE_ACTION_UPDATE)))?,
                }
            }
        }))
    }
    /// Authorize asset creation and reject the inline surface on the full-page creation endpoint.
    pub fn create(&self, request: &Request) -> Effect<Reply<E, R>, E, R> {
        let controller = self.clone();
        self.with_access(
            request,
            true,
            Arc::new(move |request| {
                if crate::media::surface::media_surface_is_inline(
                    request,
                    &controller.options.inline_surface,
                ) {
                    controller.error(
                        request,
                        405,
                        &media_management_message(
                            request,
                            controller.options.not_found_message.as_ref(),
                        ),
                    )
                } else {
                    controller
                        .execute_mutation(request, ResourceAction::new(RESOURCE_ACTION_CREATE))
                }
            }),
        )
    }
    /// Authorize the request, verify the asset exists, and execute the update mutation.
    pub fn update(&self, request: &Request) -> Effect<Reply<E, R>, E, R> {
        let controller = self.clone();
        self.with_access(request,true,Arc::new(move|request|{
            let controller=controller.clone();let request = match request.try_clone() { Ok(request) => request, Err(error) => return effect::effect_die! {defect:effect::Defect::from(error),} };
            effect!{let controller=controller.clone();let request_capture = request.try_clone();let request = crate::media::assets::checked_media_capture(request_capture)?;
                match effect! { either; program: controller.exists(&request), }?{
                    Err(_)=>controller.internal(&request)?,Ok(false)=>controller.error(&request,404,&media_management_message(&request,controller.options.not_found_message.as_ref()))?,
                    Ok(true)=>controller.execute_mutation(&request,ResourceAction::new(RESOURCE_ACTION_UPDATE))?,
                }
            }
        }))
    }
    /// Authorize the request and execute the delete mutation.
    pub fn delete(&self, request: &Request) -> Effect<Reply<E, R>, E, R> {
        let controller = self.clone();
        self.with_access(
            request,
            true,
            Arc::new(move |request| {
                controller.execute_mutation(request, ResourceAction::new(RESOURCE_ACTION_DELETE))
            }),
        )
    }
    /// Resolve validation and command services, execute the action, and redirect success or render rejection feedback.
    fn execute_mutation(
        &self,
        request: &Request,
        action: ResourceAction,
    ) -> Effect<Reply<E, R>, E, R> {
        let controller = self.clone();
        let request = match request.try_clone() {
            Ok(request) => request,
            Err(error) => return effect::effect_die! {defect:effect::Defect::from(error),},
        };
        effect! {let controller=controller.clone();let request_capture = request.try_clone();let action=action.clone();let request = crate::media::assets::checked_media_capture(request_capture)?;
            let validation=controller.options.validation.as_ref().and_then(|resolve|resolve());
            let commands=controller.options.commands.as_ref().and_then(|resolve|resolve());
            let fallback=media_management_message(&request,controller.options.bad_request_message.as_ref());
            let language=media_management_message(&request,controller.options.request_language.as_ref());
            let validation=match validation{Some(validation)=>validation,None=>effect_die!{defect:Defect::new("media mutation requires validation service")}?};
            let adapter=controller.options.on_mutation_error.clone();
            let attempt=effect_map_error!{
                program:effect! { either; program: crate::mutations::execute_with_optional_commands(&request,&controller.options.resource_kind,&action,&validation,commands.as_ref(),None), },
                map move |failure|{adapter(failure)},
            }?;
            match attempt{
                Ok(applied)=>{
                    let (result,_)=applied.project();
                    crate::routing::redirect_mutation_result(result.as_ref(),&language,controller.options.mutation_route_path.clone())(&request)?
                }
                Err(failure)=>{
                    if failure.is_rejected(){
                        let result = validation_with_fallback(failure.validation(), fallback);
                        if action.as_str()==RESOURCE_ACTION_CREATE||action.as_str()==RESOURCE_ACTION_UPDATE{controller.form_page(&request,result)?}
                        else{controller.error(&request,400,&result.message)?}
                    }else{controller.internal(&request)?}
                }
            }
        }
    }
    /// Authorize picker search and run its configured search flow.
    pub fn search_picker(&self, request: &Request) -> Effect<Reply<E, R>, E, R> {
        let controller = self.clone();
        self.with_access(
            request,
            !crate::media::surface::media_datastar_request(request),
            Arc::new(move |request| {
                controller.options.picker_search.as_ref().map_or_else(
                    || controller.internal(request),
                    |build| handle_media_picker_search(request, build(request)),
                )
            }),
        )
    }
    /// Authorize fragment attachment and run the configured selection flow.
    pub fn attach_picker_selection(&self, request: &Request) -> Effect<Reply<E, R>, E, R> {
        let controller = self.clone();
        self.with_access(
            request,
            false,
            Arc::new(move |request| {
                controller.options.picker_attach.as_ref().map_or_else(
                    || controller.internal(request),
                    |build| match build(request) {
                        Ok(options) => handle_media_picker_attach(request, options),
                        Err(error) => effect::effect_die! {defect:effect::Defect::from(error),},
                    },
                )
            }),
        )
    }
    /// Authorize shortcode tooling and run its configured modal flow.
    pub fn shortcode_modal(&self, request: &Request) -> Effect<Reply<E, R>, E, R> {
        let controller = self.clone();
        self.with_access(
            request,
            !crate::media::surface::media_datastar_request(request),
            Arc::new(move |request| {
                controller.options.shortcode_modal.as_ref().map_or_else(
                    || controller.internal(request),
                    |build| match build(request) {
                        Ok(options) => handle_media_shortcode_modal(request, options),
                        Err(error) => effect::effect_die! {defect:effect::Defect::from(error),},
                    },
                )
            }),
        )
    }
    /// Authorize fragment mutation and run its configured attachment transformation flow.
    pub fn mutate_attachments(&self, request: &Request) -> Effect<Reply<E, R>, E, R> {
        let controller = self.clone();
        self.with_access(
            request,
            false,
            Arc::new(move |request| {
                controller.options.attachment_mutation.as_ref().map_or_else(
                    || controller.internal(request),
                    |build| match build(request) {
                        Ok(options) => handle_media_attachment_mutation(request, options),
                        Err(error) => effect::effect_die! {defect:effect::Defect::from(error),},
                    },
                )
            }),
        )
    }
    /// Authorize and execute the configured inline creation fragment workflow.
    pub fn inline_create_fragment(&self, request: &Request) -> Effect<Reply<E, R>, E, R> {
        let controller = self.clone();
        self.with_access(
            request,
            false,
            Arc::new(move |request| {
                controller.options.inline_create.as_ref().map_or_else(
                    || {
                        let current = controller.clone();
                        let bad = media_management_message(
                            request,
                            current.options.bad_request_message.as_ref(),
                        );
                        crate::media::flows::form_flow(
                            request,
                            current.options.io.clone(),
                            bad,
                            Arc::new(move |request, _form| current.internal(request)),
                        )
                    },
                    |build| match build(request) {
                        Ok(options) => handle_media_inline_create(request, options),
                        Err(error) => effect::effect_die! {defect:effect::Defect::from(error),},
                    },
                )
            }),
        )
    }
    /// Runs inline media preview through the controller's access gate and configured preview flow.
    pub fn preview_inline_create(&self, request: &Request) -> Effect<Reply<E, R>, E, R> {
        let controller = self.clone();
        self.with_access(
            request,
            !crate::media::surface::media_datastar_request(request),
            Arc::new(move |request| {
                controller.options.inline_preview.as_ref().map_or_else(
                    || controller.internal(request),
                    |build| handle_media_inline_preview(request, build(request)),
                )
            }),
        )
    }
    #[must_use]
    /// Builds route handlers that retain this controller's access and media flow configuration.
    pub fn handlers(&self) -> super::MediaManagementHandlers<E, R> {
        super::MediaManagementHandlers {
            list: Some({
                let controller = self.clone();
                Arc::new(move |request| controller.list(request))
            }),
            new: Some({
                let controller = self.clone();
                Arc::new(move |request| controller.new_form(request))
            }),
            new_post: Some({
                let controller = self.clone();
                Arc::new(move |request| controller.create(request))
            }),
            edit: Some({
                let controller = self.clone();
                Arc::new(move |request| controller.edit(request))
            }),
            edit_post: Some({
                let controller = self.clone();
                Arc::new(move |request| controller.update(request))
            }),
            delete: Some({
                let controller = self.clone();
                Arc::new(move |request| controller.delete(request))
            }),
            picker: Some({
                let controller = self.clone();
                Arc::new(move |request| controller.search_picker(request))
            }),
            picker_attach: Some({
                let controller = self.clone();
                Arc::new(move |request| controller.attach_picker_selection(request))
            }),
            inline_preview: Some({
                let controller = self.clone();
                Arc::new(move |request| controller.preview_inline_create(request))
            }),
            inline_create: Some({
                let controller = self.clone();
                Arc::new(move |request| controller.inline_create_fragment(request))
            }),
            shortcode: Some({
                let controller = self.clone();
                Arc::new(move |request| controller.shortcode_modal(request))
            }),
            attachment_mutate: Some({
                let controller = self.clone();
                Arc::new(move |request| controller.mutate_attachments(request))
            }),
        }
    }
}

fn validation_with_fallback(validation: &ValidationResult, fallback: String) -> ValidationResult {
    let mut result = validation.clone();
    if result.message.trim().is_empty() {
        result.message = fallback;
    }
    result
}
