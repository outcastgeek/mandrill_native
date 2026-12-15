//! Ordered picker, attachment, inline-creation and shortcode request flows.
use super::{
    Arc, ByteFormData, Effect, InputBytes, MediaAttachmentMutationFlowOptions,
    MediaAttachmentRoleOptions, MediaDefaultRoleResolver, MediaFlowErrorRenderer, MediaFlowIO,
    MediaInlineCreateFlowOptions, MediaInlineCreateRender, MediaInlinePreviewFlowOptions,
    MediaPickerAttachFlowOptions, MediaPickerSearchFlowOptions, MediaShortcodeModalFlowOptions,
    MediaSurfaceRequest, MediaSurfaceResolver, Reply, Request, RoleNormalizer, ShortcodeToolsProps,
    effect, effect_sync,
};
use crate::attachments::{
    InitializeForm, attach_asset_ids_to_attachment_inputs, initialize_media_form,
    media_selected_asset_ids, promote_attachment_input, remove_attachment_input,
};
use crate::media::MediaError;
use crate::media::surface::{MediaPatch, media_datastar_request, media_query_from_request};
use effect_server::{BodyStatus, reply};
use http::{HeaderName, HeaderValue, StatusCode};

/// Continuation called with the current request and its validated form values.
pub type FormFlow<E, R> =
    Arc<dyn Fn(&Request, Arc<ByteFormData>) -> Effect<Reply<E, R>, E, R> + Send + Sync>;

#[must_use]
/// Resolves a request and its form to a media surface, using the default surface when no resolver is supplied.
pub fn resolve_media_flow_surface(
    request: &Request,
    form: &ByteFormData,
    resolve: Option<&MediaSurfaceResolver>,
) -> MediaSurfaceRequest {
    resolve.map_or_default(|resolve| resolve(request, form))
}
/// Invokes the configured error renderer or sends plain text containing the status reason.
///
/// # Errors
/// Returns [`MediaError::InvalidStatus`] if `status` is not a valid body-bearing HTTP status code.
pub fn render_media_flow_error<E: Send + 'static, R: Send + Sync + 'static>(
    request: &Request,
    status: u16,
    message: &str,
    render: Option<&MediaFlowErrorRenderer<E, R>>,
) -> Result<Effect<Reply<E, R>, E, R>, MediaError> {
    let code = StatusCode::from_u16(status).map_err(|_| MediaError::InvalidStatus(status))?;
    let body_status = BodyStatus::new(code).map_err(|_| MediaError::InvalidStatus(status))?;
    if let Some(render) = render {
        return Ok(render(request, status, message.trim()));
    }
    Ok(effect_sync! { body: move || {
        reply! { status(body_status);
            header(HeaderName::from_static("x-content-type-options"),HeaderValue::from_static("nosniff"));
            text(format!("{}\n",code.canonical_reason().map_or("", |reason| reason))); }
    }})
}

/// Builds a redirect to the trimmed path through the request's access policy.
///
/// # Errors
/// Returns [`MediaError::InvalidStatus`] if `303 See Other` is rejected as a body-bearing HTTP status.
pub fn redirect<E: Send + 'static, R: Send + Sync + 'static>(
    request: &Request,
    path: &str,
) -> Result<Effect<Reply<E, R>, E, R>, MediaError> {
    let status = BodyStatus::new(StatusCode::SEE_OTHER)
        .map_err(|_| MediaError::InvalidStatus(StatusCode::SEE_OTHER.as_u16()))?;
    let path = path.trim().to_owned();
    let resolve =
        Arc::new(move |request: &Request| crate::access::resolved_redirect_target(request, &path))
            as crate::access::AccessPathBuilder;
    Ok(crate::access::new_redirect_access_response(
        Some(resolve),
        status,
    )(request))
}

/// Fail a media flow effect by converting a [`MediaError`] through `io.on_form_error`.
fn fail_media_error<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    io: &MediaFlowIO<E, R>,
    error: &MediaError,
) -> Effect<A, E, R> {
    let error = error.clone();
    let on_error = io.on_form_error.clone();
    effect::effect_fail! {
        error: on_error(error.to_server_error()),
    }
}

/// Render a media flow error reply, failing via `io.on_form_error` if `status` is invalid.
fn flow_error<E: Send + 'static, R: Send + Sync + 'static>(
    request: &Request,
    status: u16,
    message: &str,
    io: &MediaFlowIO<E, R>,
) -> Effect<Reply<E, R>, E, R> {
    match render_media_flow_error(request, status, message, io.write_error.as_ref()) {
        Ok(program) => program,
        Err(error) => fail_media_error(io, &error),
    }
}

/// Render a media flow redirect reply, failing via `io.on_form_error` if status validation fails.
fn flow_redirect<E: Send + 'static, R: Send + Sync + 'static>(
    request: &Request,
    path: &str,
    io: &MediaFlowIO<E, R>,
) -> Effect<Reply<E, R>, E, R> {
    match redirect(request, path) {
        Ok(program) => program,
        Err(error) => fail_media_error(io, &error),
    }
}

/// Runs a continuation with supplied or parsed form values, or renders a bad-request reply for a parse diagnostic.
pub fn form_flow<E: Send + 'static, R: Send + Sync + 'static>(
    request: &Request,
    io: MediaFlowIO<E, R>,
    bad: String,
    run: FormFlow<E, R>,
) -> Effect<Reply<E, R>, E, R> {
    let request = match request.try_clone() {
        Ok(request) => request,
        Err(error) => return effect::effect_die! {defect:effect::Defect::from(error),},
    };
    effect! {
        let request_capture = request.try_clone(); let io=io.clone(); let bad=bad.clone(); let run=run.clone();
        let request = crate::media::assets::checked_media_capture(request_capture)?;
        match io.form.clone() {
            Some(form) => run(&request, form)?,
            None => {
                let on_error = io.on_form_error.clone();
                let initialized = initialize_media_form(&request, io.form_policy, InitializeForm::ParseForm, move |error| on_error(error))?;
                if initialized.1.is_some() {
                    flow_error(&request, 400, &bad, &io)?
                } else {
                    run(&request, Arc::new(initialized.0))?
                }
            }
        }
    }
}
fn role(raw: &InputBytes, normalize: Option<&RoleNormalizer>) -> InputBytes {
    normalize.map_or_else(|| raw.trim(), |normalize| normalize(raw.as_bytes()).trim())
}
fn default_role(
    request: &Request,
    surface: &MediaSurfaceRequest,
    resolve: Option<&MediaDefaultRoleResolver>,
) -> InputBytes {
    resolve.map_or_default(|resolve| resolve(request, surface).trim())
}
fn with_default_role(
    request: &Request,
    mut surface: MediaSurfaceRequest,
    resolve: Option<&MediaDefaultRoleResolver>,
) -> MediaSurfaceRequest {
    let fallback = default_role(request, &surface, resolve);
    surface.role = [surface.role, fallback]
        .into_iter()
        .map(|role| role.trim())
        .find(|role| !role.is_empty())
        .unwrap_or_else(InputBytes::default);
    surface
}
fn value(request: &Request, form: &ByteFormData, key: &str) -> InputBytes {
    form.values
        .get(key.as_bytes())
        .and_then(|values| values.first())
        .map(|value| InputBytes::from(value.as_slice()).trim())
        .filter(|value| !value.is_empty())
        .unwrap_or_else(|| crate::queries::request_query_value(request, key))
}

/// Replaces picker results for a Datastar search; redirects ordinary requests to the configured page.
pub fn handle_media_picker_search<E: Send + 'static, R: Send + Sync + 'static>(
    request: &Request,
    options: MediaPickerSearchFlowOptions<E, R>,
) -> Effect<Reply<E, R>, E, R> {
    if !media_datastar_request(request) {
        return flow_redirect(request, &options.redirect_path, &options.io);
    }
    let io = options.io.clone();
    let bad = options.bad_request_message.clone();
    form_flow(
        request,
        io,
        bad,
        Arc::new(move |request, form| {
            let request = match request.try_clone() {
                Ok(request) => request,
                Err(error) => return effect::effect_die! {defect:effect::Defect::from(error),},
            };
            let options = options.clone();
            effect! {
                let request_capture = request.try_clone();let form=form.clone();let options=options.clone();
                let request = crate::media::assets::checked_media_capture(request_capture)?;
                match (options.build_page.clone(),options.render_picker.clone(),options.io.write_patch.clone()) {
                    (Some(build),Some(render),Some(write))=>{
                        match media_query_from_request(&request,Some(&form),options.page_size) {
                            Err(MediaError::InvalidPage(_) | MediaError::Overflow(_)) => flow_error(&request,400,&options.bad_request_message,&options.io)?,
                            Err(error) => fail_media_error(&options.io,&error)?,
                            Ok(query) => {
                                let page=effect! { either; program: build(&request,query,String::new(),form), }?;
                                match page {
                                    Ok(page)=>{
                                        let root_id: InputBytes = page.root_id.clone().into();
                                        match render(page) {
                                            Ok(markup)=>write(&request,root_id,"inner".into(),markup)?,
                                            Err(error)=>fail_media_error(&options.io,&error)?,
                                        }
                                    }
                                    Err(_)=>flow_error(&request,500,&options.internal_error_message,&options.io)?,
                                }
                            }
                        }
                    }
                    _=>flow_error(&request,500,&options.internal_error_message,&options.io)?,
                }
            }
        }),
    )
}

/// Applies a picker selection and renders the destination attachment manager.
pub fn handle_media_picker_attach<E: Send + 'static, R: Send + Sync + 'static>(
    request: &Request,
    options: MediaPickerAttachFlowOptions<E, R>,
) -> Effect<Reply<E, R>, E, R> {
    let io = options.io.clone();
    let bad = options.bad_request_message.clone();
    form_flow(
        request,
        io,
        bad,
        Arc::new(move |request, form| {
            let request = match request.try_clone() {
                Ok(request) => request,
                Err(error) => return effect::effect_die! {defect:effect::Defect::from(error),},
            };
            let options = options.clone();
            effect! {
                let request_capture = request.try_clone();let form=form.clone();let options=options.clone();
                let request = crate::media::assets::checked_media_capture(request_capture)?;
                match (options.build_page.clone(),options.render_picker.clone(),options.current_inputs.clone(),options.preview_items.clone(),
                    options.build_manager.clone(),options.render_manager.clone(),options.io.write_patch.clone(),options.io.write_patches.clone()) {
                    (Some(build),Some(render_picker),Some(current),Some(preview),Some(manager),Some(render),Some(write),Some(writes))=>{
                        let surface=with_default_role(&request,resolve_media_flow_surface(&request,&form,options.surface.as_ref()),options.default_role.as_ref());
                        let requested=effect! { either; program: current(&request,surface.clone(),form.clone()), }?;
                        match requested {
                            Err(_)=>flow_error(&request,500,&options.internal_error_message,&options.io)?,
                            Ok(inputs)=>{
                                let selected=media_selected_asset_ids(Some(&form));
                                if selected.is_empty() {
                                    match media_query_from_request(&request,Some(&form),options.page_size) {
                                        Err(MediaError::InvalidPage(_) | MediaError::Overflow(_)) => flow_error(&request,400,&options.bad_request_message,&options.io)?,
                                        Err(error) => fail_media_error(&options.io,&error)?,
                                        Ok(query) => {
                                            let page=effect! { either; program: build(&request,query,options.no_selection_message,form), }?;
                                            match page {
                                                Ok(page)=>{
                                                    let root_id: InputBytes = page.root_id.clone().into();
                                                    match render_picker(page) {
                                                        Ok(markup)=>write(&request,root_id,"inner".into(),markup)?,
                                                        Err(error)=>fail_media_error(&options.io,&error)?,
                                                    }
                                                }
                                                Err(_)=>flow_error(&request,500,&options.internal_error_message,&options.io)?,
                                            }
                                        }
                                    }
                                } else {
                                    let roles = roles_with_normalizer(options.role_options, options.normalize_role.as_ref());
                                    let next=attach_asset_ids_to_attachment_inputs(&inputs,&selected,role(&surface.role,options.normalize_role.as_ref()),&roles);
                                    let items=effect! { either; program: preview(&request,next), }?;
                                    match items {
                                        Err(_)=>flow_error(&request,500,&options.internal_error_message,&options.io)?,
                                        Ok(items)=>match manager(&request,&form,surface.clone(),items) {
                                            None=>flow_error(&request,500,&options.internal_error_message,&options.io)?,
                                            Some(manager)=>{
                                                let section=manager.mounts.section_id.clone();let root=manager.mounts.picker_root_id.clone();
                                                let component=render(manager);
                                                let focus=crate::media::presentation::media_picker_return_focus(&crate::byte_text::encoding_text(section.as_bytes()),&crate::byte_text::encoding_text(surface.role.as_bytes()));
                                                writes(&request,vec![MediaPatch{root_id:section,mode:String::new(),component},MediaPatch{root_id:root,mode:"inner".into(),component:focus}])?
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    _=>flow_error(&request,500,&options.internal_error_message,&options.io)?,
                }
            }
        }),
    )
}

/// Promotes or removes an attachment in the preview and patches the manager section.
pub fn handle_media_attachment_mutation<E: Send + 'static, R: Send + Sync + 'static>(
    request: &Request,
    options: MediaAttachmentMutationFlowOptions<E, R>,
) -> Effect<Reply<E, R>, E, R> {
    let io = options.io.clone();
    let bad = options.bad_request_message.clone();
    form_flow(
        request,
        io,
        bad,
        Arc::new(move |request, form| {
            let request = match request.try_clone() {
                Ok(request) => request,
                Err(error) => return effect::effect_die! {defect:effect::Defect::from(error),},
            };
            let options = options.clone();
            effect! {
                let request_capture = request.try_clone();let form=form.clone();let options=options.clone();
                let request = crate::media::assets::checked_media_capture(request_capture)?;
                match (options.current_inputs.clone(),options.preview_items.clone(),options.build_manager.clone(),options.render_manager.clone(),options.io.write_patch.clone()) {
                    (Some(current),Some(preview),Some(manager),Some(render),Some(write))=>{
                        let surface=resolve_media_flow_surface(&request,&form,options.surface.as_ref());
                        let requested=effect! { either; program: current(&request,surface.clone(),form.clone()), }?;
                        match requested {
                            Err(_)=>flow_error(&request,500,&options.internal_error_message,&options.io)?,
                            Ok(inputs)=>{
                                let roles = roles_with_normalizer(options.role_options, options.normalize_role.as_ref());
                                let id=value(&request,&form,"asset_id");
                                let next=match value(&request,&form,"mutation").as_bytes() {
                                    b"promote"=>promote_attachment_input(&inputs,&id,&roles),
                                    b"remove"=>remove_attachment_input(&inputs,&id,options.normalize_role.as_deref()),
                                    _=>inputs,
                                };
                                let items=effect! { either; program: preview(&request,next), }?;
                                match items {
                                    Err(_)=>flow_error(&request,500,&options.internal_error_message,&options.io)?,
                                    Ok(items)=>match manager(&request,&form,surface,items) {
                                        Some(manager)=>write(&request,manager.mounts.section_id.clone(),"outer".into(),render(manager))?,
                                        None=>flow_error(&request,500,&options.internal_error_message,&options.io)?,
                                    }
                                }
                            }
                        }
                    }
                    _=>flow_error(&request,500,&options.internal_error_message,&options.io)?,
                }
            }
        }),
    )
}

#[must_use]
/// Checks that all callbacks and reply writers required for inline creation are configured.
pub fn valid_media_inline_create_flow<I, E: Send + 'static, R: Send + Sync + 'static>(
    options: &MediaInlineCreateFlowOptions<I, E, R>,
) -> bool {
    options.parse_input.is_some()
        && options.validate_input.is_some()
        && options.create_asset.is_some()
        && options.render_create.is_some()
        && options.current_inputs.is_some()
        && options.preview_items.is_some()
        && options.build_manager.is_some()
        && options.render_manager.is_some()
        && options.io.write_patch.is_some()
        && options.io.write_patches.is_some()
        && options.io.write_html_status.is_some()
}

/// Validates a submitted form, creates its asset and renders the resulting picker or manager updates.
pub fn handle_media_inline_create<
    I: Clone + Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
>(
    request: &Request,
    options: MediaInlineCreateFlowOptions<I, E, R>,
) -> Effect<Reply<E, R>, E, R> {
    let io = options.io.clone();
    let bad = options.bad_request_message.clone();
    form_flow(
        request,
        io,
        bad,
        Arc::new(move |request, form| {
            let request = match request.try_clone() {
                Ok(request) => request,
                Err(error) => return effect::effect_die! {defect:effect::Defect::from(error),},
            };
            let options = options.clone();
            effect! {
                let request_capture = request.try_clone();let form=form.clone();let options=options.clone();
                let request = crate::media::assets::checked_media_capture(request_capture)?;
                if !valid_media_inline_create_flow(&options) { flow_error(&request,500,&options.internal_error_message,&options.io)? }
                else { run_inline_create(&request,form,options)? }
            }
        }),
    )
}
fn run_inline_create<I: Clone + Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    request: &Request,
    form: Arc<ByteFormData>,
    options: MediaInlineCreateFlowOptions<I, E, R>,
) -> Effect<Reply<E, R>, E, R> {
    let request = match request.try_clone() {
        Ok(request) => request,
        Err(error) => return effect::effect_die! {defect:effect::Defect::from(error),},
    };
    effect! {
        let request_capture = request.try_clone();let form=form.clone();let options=options.clone();
        let request = crate::media::assets::checked_media_capture(request_capture)?;
        match (options.current_inputs.clone(),options.preview_items.clone(),options.parse_input.clone(),
            options.validate_input.clone(),options.render_create.clone(),options.create_asset.clone(),
            options.build_manager.clone(),options.render_manager.clone(),options.io.write_patches.clone(),
            options.io.write_html_status.clone(),options.io.write_patch.clone()) {
            (Some(current_inputs),Some(preview_items),Some(parse_input),Some(validate_input),Some(render_create),
                Some(create_asset),Some(build_manager),Some(render_manager),Some(write_patches),Some(write_html_status),Some(_)) => {
                let surface=resolve_media_flow_surface(&request,&form,options.surface.as_ref());
                let current=effect! { either; program: current_inputs(&request,surface.clone(),form.clone()), }?;
                match current {
                    Err(_)=>flow_error(&request,500,&options.internal_error_message,&options.io)?,
                    Ok(inputs)=>{
                        let preview=effect! { either; program: preview_items(&request,inputs.clone()), }?;
                        match preview {
                            Err(_)=>flow_error(&request,500,&options.internal_error_message,&options.io)?,
                            Ok(current_items)=>{
                                let input=parse_input(&request,&form);
                                let message=validate_input(&request,&input).trim().to_owned();
                                if !message.is_empty() {
                                    let rendered=render_create(&request,&form,input,message,current_items);
                                    write_inline_render(&request,422,rendered,&options.io,&options.internal_error_message)?
                                } else {
                                    let created=effect! { either; program: create_asset(&request,input.clone()), }?;
                                    match created {
                                        Err(_)=>{
                                            let rendered=render_create(&request,&form,input,options.internal_error_message.clone(),current_items);
                                            write_inline_render(&request,500,rendered,&options.io,&options.internal_error_message)?
                                        }
                                        Ok(id)=>{
                                            let surface=with_default_role(&request,surface,options.default_role.as_ref());
                                            let roles = roles_with_normalizer(options.role_options.clone(), options.normalize_role.as_ref());
                                            let next=attach_asset_ids_to_attachment_inputs(&inputs,&[id.trim()],role(&surface.role,options.normalize_role.as_ref()),&roles);
                                            let preview=effect! { either; program: preview_items(&request,next), }?;
                                            match preview {
                                                Err(_)=>flow_error(&request,500,&options.internal_error_message,&options.io)?,
                                                Ok(items)=>match build_manager(&request,&form,surface.clone(),items) {
                                                    None=>flow_error(&request,500,&options.internal_error_message,&options.io)?,
                                                    Some(manager)=>{
                                                        let section=manager.mounts.section_id.clone();
                                                        let component=render_manager(manager);
                                                        if media_datastar_request(&request) {
                                                            let focus=crate::media::presentation::media_picker_return_focus(&crate::byte_text::encoding_text(section.as_bytes()),&crate::byte_text::encoding_text(surface.role.as_bytes()));
                                                            write_patches(&request,vec![MediaPatch{root_id:section,mode:String::new(),component},MediaPatch{root_id:surface.root_id,mode:"inner".into(),component:focus}])?
                                                        } else { write_html_status(&request,201,component)? }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            _ => flow_error(&request,500,&options.internal_error_message,&options.io)?,
        }
    }
}
fn write_inline_render<E: Send + 'static, R: Send + Sync + 'static>(
    request: &Request,
    status: u16,
    rendered: MediaInlineCreateRender,
    io: &MediaFlowIO<E, R>,
    message: &str,
) -> Effect<Reply<E, R>, E, R> {
    if media_datastar_request(request) {
        match io.write_patch.as_ref() {
            Some(write) => write(
                request,
                rendered.root_id,
                "inner".into(),
                rendered.component,
            ),
            None => flow_error(request, 500, message, io),
        }
    } else {
        match io.write_html_status.as_ref() {
            Some(write) => write(request, status, rendered.component),
            None => flow_error(request, 500, message, io),
        }
    }
}

/// Renders form input as a Datastar patch or ordinary HTML preview without creating an asset.
pub fn handle_media_inline_preview<
    I: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
>(
    request: &Request,
    options: MediaInlinePreviewFlowOptions<I, E, R>,
) -> Effect<Reply<E, R>, E, R> {
    let io = options.io.clone();
    let bad = options.bad_request_message.clone();
    form_flow(
        request,
        io,
        bad,
        Arc::new(move |request, form| {
            let request = match request.try_clone() {
                Ok(request) => request,
                Err(error) => return effect::effect_die! {defect:effect::Defect::from(error),},
            };
            let options = options.clone();
            effect! {
                let request_capture = request.try_clone();let form=form.clone();let options=options.clone();
                let request = crate::media::assets::checked_media_capture(request_capture)?;
                match (options.parse_input.clone(),options.render_preview.clone()) {
                    (Some(parse),Some(render))=>{
                        let rendered=render(&request,&form,parse(&request,&form));
                        if media_datastar_request(&request) {
                            match options.io.write_patch.clone() {Some(write)=>write(&request,rendered.root_id,"outer".into(),rendered.component)?,None=>flow_error(&request,500,"",&options.io)?}
                        } else {
                            match options.io.write_html.clone() {Some(write)=>write(&request,rendered.component)?,None=>flow_error(&request,500,"",&options.io)?}
                        }
                    }
                    _=>flow_error(&request,500,"",&options.io)?,
                }
            }
        }),
    )
}

/// Loads filtered media items for the shortcode dialog and patches its mount on Datastar requests.
pub fn handle_media_shortcode_modal<E: Send + 'static, R: Send + Sync + 'static>(
    request: &Request,
    options: MediaShortcodeModalFlowOptions<E, R>,
) -> Effect<Reply<E, R>, E, R> {
    if !media_datastar_request(request) {
        return flow_redirect(request, &options.redirect_path, &options.io);
    }
    let io = options.io.clone();
    let bad = options.bad_request_message.clone();
    form_flow(
        request,
        io,
        bad,
        Arc::new(move |request, form| {
            let request = match request.try_clone() {
                Ok(request) => request,
                Err(error) => return effect::effect_die! {defect:effect::Defect::from(error),},
            };
            let options = options.clone();
            effect! {
                let request_capture = request.try_clone();let form=form.clone();let options=options.clone();
                let request = crate::media::assets::checked_media_capture(request_capture)?;
                match (options.load_items.clone(),options.render_modal.clone(),options.io.write_patch.clone()) {
                    (Some(load),Some(render),Some(write))=>{
                        if options.default_page_size <= 0 {
                            fail_media_error(&options.io, &MediaError::InvalidPageSize(options.default_page_size))?
                        } else {
                            let surface=resolve_media_flow_surface(&request,&form,options.surface.as_ref());
                            match media_query_from_request(&request,Some(&form),options.page_size) {
                                Err(MediaError::InvalidPage(_) | MediaError::Overflow(_)) => flow_error(&request,400,&options.bad_request_message,&options.io)?,
                                Err(error) => fail_media_error(&options.io,&error)?,
                                Ok(query) => {
                                    let result=effect! { either; program: load(&request,query.clone()), }?;
                                    match result {
                                        Err(_)=>flow_error(&request,500,&options.internal_error_message,&options.io)?,
                                        Ok((items,total))=>{
                                            let root=crate::queries::first_non_blank(&[crate::byte_text::encoding_text(surface.root_id.as_bytes()),options.default_root_id]);
                                            let dialog=crate::queries::first_non_blank(&[crate::byte_text::encoding_text(value(&request,&form,"dialog_id").as_bytes()),format!("{root}-dialog")]);
                                            let field=crate::byte_text::encoding_text(value(&request,&form,"field_id").as_bytes());
                                            let label=crate::queries::first_non_blank(&[crate::byte_text::encoding_text(value(&request,&form,"field_label").as_bytes()),field.clone()]);
                                            let mounts=options.mounts_for_scope.map_or_default(|resolve|resolve(surface.scope.as_bytes()));
                                            let owner=crate::queries::first_non_blank(&[crate::byte_text::encoding_text(surface.owner_form_id.as_bytes()),crate::byte_text::encoding_text(mounts.owner_form_id.as_bytes())]);
                                            let limit=query.limit;
                                            let pages=options.total_pages.map_or(0, |resolve|resolve(total,limit));
                                            let page = match crate::rendering::resource_list_current_page(query.offset, limit) {
                                                Ok(page) => page,
                                                Err(error) => fail_media_error(&options.io, &MediaError::from(error))?,
                                            };
                                            let vm=ShortcodeToolsProps{root_id:root.clone(),dialog_id:dialog,scope:crate::byte_text::encoding_text(surface.scope.as_bytes()),owner_form_id:owner,
                                                library_url:options.library_url.trim().into(),target_field_id:field,target_label:label,items,
                                                search:crate::byte_text::encoding_text(query.search.as_bytes()),kind:crate::byte_text::encoding_text(query.kind.as_bytes()),sort:crate::byte_text::encoding_text(query.sort.as_bytes()),
                                                page,page_size:query.limit,total,pages,..ShortcodeToolsProps::default()};
                                            match render(vm) {
                                                Ok(markup)=>write(&request,root.into(),"inner".into(),markup)?,
                                                Err(error)=>fail_media_error(&options.io,&error)?,
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    _=>flow_error(&request,500,&options.internal_error_message,&options.io)?,
                }
            }
        }),
    )
}

fn roles_with_normalizer(
    mut roles: MediaAttachmentRoleOptions,
    normalize_role: Option<&RoleNormalizer>,
) -> MediaAttachmentRoleOptions {
    if roles.normalize_role.is_none() {
        roles.normalize_role = normalize_role.cloned();
    }
    roles
}
