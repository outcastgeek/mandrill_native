//! Prepared publication of `effect_html` resource pages directly into regional output buffers.

use std::num::NonZeroUsize;
use std::sync::Arc;

use effect::memory::{Buffer, BufferLease, BufferView, MemoryError};
use effect::{Effect, effect_drop_guard, effect_map_error};
use effect_html::sink::HtmlSink;
use effect_html::{HtmlError, HtmlNode};
use effect_server::{HasRequest, Reply, Request, ServerError, server};

use crate::definitions::ResourceKind;
use crate::definitions::SharedList;
use crate::rendering::{RenderingError, ResourceListItemVM};
use crate::{DefinitionServiceSet, PreparedDefinitionServices};

use super::{
    ResourceDashboardPageVM, ResourceDetailPageVM, ResourceFieldVM, ResourceFormPageVM,
    ResourceListPageVM, ResourcePageRenderer, ResourceRenderError,
};

/// A caller-owned resource-page value borrowed by the renderer on each invocation.
#[derive(Clone)]
pub enum ResourcePageModel {
    /// Shared caller-owned form page model.
    Form(
        /// Caller-owned form page model retained for rendering.
        Arc<ResourceFormPageVM>,
    ),
    /// Shared caller-owned list page model.
    List(
        /// Caller-owned list page model retained for rendering.
        Arc<ResourceListPageVM>,
    ),
    /// Shared caller-owned detail page model.
    Detail(
        /// Caller-owned detail page model retained for rendering.
        Arc<ResourceDetailPageVM>,
    ),
    /// Shared caller-owned dashboard page model.
    Dashboard(
        /// Caller-owned dashboard page model retained for rendering.
        Arc<ResourceDashboardPageVM>,
    ),
}

impl ResourcePageModel {
    /// Borrow the retained typed page without cloning its content.
    fn view(&self) -> ResourcePageRef<'_> {
        match self {
            Self::Form(page) => ResourcePageRef::Form(page),
            Self::List(page) => ResourcePageRef::List(page),
            Self::Detail(page) => ResourcePageRef::Detail(page),
            Self::Dashboard(page) => ResourcePageRef::Dashboard(page),
        }
    }
}

#[derive(Clone, Copy)]
/// Borrowed typed page selection used for bounded inspection and rendering.
enum ResourcePageRef<'a> {
    /// Borrowed form page for cardinality checks and rendering.
    Form(&'a ResourceFormPageVM),
    /// Borrowed list page for cardinality checks and rendering.
    List(&'a ResourceListPageVM),
    /// Borrowed detail page for cardinality/depth checks and rendering.
    Detail(&'a ResourceDetailPageVM),
    /// Borrowed dashboard page for cardinality checks and rendering.
    Dashboard(&'a ResourceDashboardPageVM),
}

impl ResourcePageRef<'_> {
    /// Count the selected page's traversed records and enforce nested detail depth before invoking renderers.
    fn check_model(&self, limits: ResourcePageRenderLimits) -> Result<(), MemoryError> {
        let mut budget = ModelBudget {
            records: limits.model_records.get(),
        };
        match self {
            Self::Form(page) => {
                budget.count(page.actions.len())?;
                budget.count(page.widgets.len())?;
                budget.count(page.status.issues.len())?;
                budget.count(page.sections.len())?;
                for section in &page.sections {
                    budget.fields(&section.fields)?;
                }
            }
            Self::List(page) => {
                budget.count(page.filters.len())?;
                budget.count(page.active_filter_chips.len())?;
                budget.count(page.filter_state.options.len())?;
                budget.shared(page.pagination.links.as_ref())?;
                budget.count(page.sections.len())?;
                for section in &page.sections {
                    budget.items(&section.items, None)?;
                }
            }
            Self::Detail(page) => {
                budget.count(page.sections.len())?;
                for section in &page.sections {
                    budget.fields(&section.fields)?;
                    budget.items(&section.items, Some(limits.detail_depth))?;
                }
            }
            Self::Dashboard(page) => {
                budget.shared(page.actions.as_ref())?;
                if let Some(sections) = &page.sections {
                    sections.try_with(|sections| {
                        budget.count(sections.len())?;
                        for section in sections {
                            budget.shared(section.metrics.as_ref())?;
                            budget.shared(section.actions.as_ref())?;
                            budget.shared(section.pagination.links.as_ref())?;
                            if let Some(items) = &section.items {
                                items.try_with(|items| budget.items(items, None))??;
                            }
                        }
                        Ok(())
                    })??;
                }
            }
        }
        Ok(())
    }
}

/// Query and page producer used by a prepared definition reply.
#[derive(Clone, Copy)]
pub enum ResourcePageSurface {
    /// Use list query admission and list page production.
    List,
    /// Use detail query admission and detail page production.
    Detail,
    /// Use list query admission and dashboard page production.
    Dashboard,
}

/// Reply from a definition page, carrying its query/render service failures.
pub type DefinitionPageReply<E, R> = Effect<Reply<RenderingError<E>, R>, RenderingError<E>, R>;

/// Remaining record budget consumed while inspecting the selected page model.
struct ModelBudget {
    /// Number of additional traversed records that may be admitted.
    records: usize,
}

impl ModelBudget {
    /// Subtract a record count, returning slot refusal when the budget is exhausted.
    fn count(&mut self, count: usize) -> Result<(), MemoryError> {
        self.records = self.records.checked_sub(count).ok_or(MemoryError::NoSlot)?;
        Ok(())
    }

    /// Charge a supplied shared list's length, with absence contributing no records.
    fn shared<T>(&mut self, source: Option<&SharedList<T>>) -> Result<(), MemoryError> {
        self.count(source.map_or(0, SharedList::len))
    }

    /// Charge fields and their attributes, options, errors, localized tabs, and relation editor records.
    fn fields(&mut self, fields: &[ResourceFieldVM]) -> Result<(), MemoryError> {
        self.count(fields.len())?;
        for field in fields {
            self.count(field.attrs.len())?;
            self.count(field.errors.len())?;
            self.count(field.options.len())?;
            if let Some(tabs) = &field.localized_tabs {
                self.count(tabs.tabs.len())?;
                for tab in &tabs.tabs {
                    self.count(tab.errors.len())?;
                }
            }
            if let Some(relation) = &field.relation.value {
                self.count(relation.options.len())?;
                self.count(relation.actions.len())?;
                self.count(relation.issues.len())?;
                self.count(relation.rejected_selections.len())?;
                self.count(relation.rows.len())?;
                for row in &relation.rows {
                    if let Some(row) = &row.value {
                        self.count(row.values.len())?;
                        self.count(row.actions.len())?;
                        self.count(row.issues.len())?;
                        self.count(row.rejected_selections.len())?;
                    }
                }
            }
        }
        Ok(())
    }

    /// Charge list items and metadata/actions, traversing children only when a detail depth is supplied.
    fn items(
        &mut self,
        items: &[ResourceListItemVM],
        detail_depth: Option<u8>,
    ) -> Result<(), MemoryError> {
        self.count(items.len())?;
        for item in items {
            self.shared(item.meta.as_ref())?;
            self.shared(item.actions.as_ref())?;
            if let Some(depth) = detail_depth
                && let Some(children) = item.children.as_ref().filter(|list| !list.is_empty())
            {
                let remaining = depth.checked_sub(1).ok_or(MemoryError::NoSlot)?;
                children.try_with(|items| self.items(items, Some(remaining)))??;
            }
        }
        Ok(())
    }
}

/// Failure to admit, render or publish a resource page.
#[derive(Debug)]
pub enum PreparedResourceReplyError {
    /// The native request could not supply the prepared output capability.
    Request(
        /// Native error acquiring prepared output for the request.
        ServerError,
    ),
    /// Canonical resource rendering could not supply a required editor.
    Render(
        /// Cause of the missing or invalid resource editor.
        ResourceRenderError,
    ),
    /// Rendered markup exceeded prepared output capacity.
    Output(
        /// Memory error from publishing the prepared response.
        MemoryError,
    ),
    /// HTML validation, escaping, or security invariants rejected the rendered tree.
    Html(
        /// Underlying `effect_html` failure.
        HtmlError,
    ),
    /// The current resource page cannot be inspected within its admitted limits.
    Model(
        /// Memory error raised while inspecting the page model.
        MemoryError,
    ),
}

/// Resource page cardinality and nested detail depth bounds.
///
/// Output bytes are bounded directly by the request's prepared regional `BufferLease`
/// (zero intermediate `String` overlap).
#[derive(Clone, Copy)]
pub struct ResourcePageRenderLimits {
    /// Combined section, row, action, field, option and widget records.
    pub model_records: NonZeroUsize,
    /// Maximum nested detail-item depth, with zero allowing only top-level items.
    pub detail_depth: u8,
}

impl std::fmt::Display for PreparedResourceReplyError {
    /// Display the underlying request, render, output, HTML, or model-admission failure.
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Request(error) => write!(formatter, "{error}"),
            Self::Render(error) => write!(formatter, "{error}"),
            Self::Html(error) => write!(formatter, "{error}"),
            Self::Output(error) | Self::Model(error) => write!(formatter, "{error}"),
        }
    }
}

impl std::error::Error for PreparedResourceReplyError {
    /// Expose the typed underlying failure for error-chain inspection.
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Request(error) => Some(error),
            Self::Render(error) => Some(error),
            Self::Html(error) => Some(error),
            Self::Output(error) | Self::Model(error) => Some(error),
        }
    }
}

/// Append an [`HtmlNode`] directly into a fixed regional [`Buffer`] with atomic rollback on error.
///
/// Zero intermediate `String` allocation occurs; a refusal restores the buffer to its prior length.
///
/// # Errors
/// Returns [`HtmlError`] if HTML validation, URL sanitization, or destination capacity fails.
pub fn write_html_node<N: HtmlNode>(
    output: &mut Buffer<'static>,
    node: &N,
) -> Result<(), HtmlError> {
    let start = output.len();
    let mut rollback = effect_drop_guard! {
        value: output,
        cleanup: |buf: &mut Buffer<'static>| buf.truncate(start),
    };
    let mut sink = HtmlSink::writing(&mut rollback);
    node.render_into(&mut sink);
    sink.finish()?;
    let _ = std::mem::DropGuard::dismiss(rollback);
    Ok(())
}

/// Invoke a consumer's `effect_html` renderer only after claiming the request's regional HTTP reply slot.
///
/// Renders directly into the prepared output buffer with zero intermediate `String` allocation.
pub fn render_prepared_html_reply<N, E, R>(
    render: impl Fn(&Request) -> Result<N, E> + Send + Sync + 'static,
    on_html: impl Fn(HtmlError) -> E + Send + Sync + 'static,
    on_server: impl Fn(ServerError) -> E + Send + Sync + 'static,
) -> Effect<Reply<E, R>, E, R>
where
    N: HtmlNode,
    E: Send + 'static,
    R: HasRequest + Send + Sync + 'static,
{
    let render = Arc::new(render);
    let on_html = Arc::new(on_html);
    let on_server = Arc::new(on_server);
    effect::effect! {
        let render = render.clone();
        let on_html = on_html.clone();
        let on_server = on_server.clone();
        let request = server! { request; }?;
        effect::effect_try_sync! {
            once;
            body: move || {
                let mut output = request
                    .take_prepared_output_buffer()
                    .map_err(|error| on_server(error))?;
                output.clear();
                let node = render(&request)?;
                write_html_node(&mut output, &node).map_err(|error| on_html(error))?;
                Ok(prepared_html_reply(BufferView::new(output.share())))
            },
        }?
    }
}

/// Publish a retained prepared byte view as UTF-8 HTML.
fn prepared_html_reply<E: Send + 'static, R: Send + Sync + 'static>(
    body: BufferView<'static>,
) -> Reply<E, R> {
    let media = http::HeaderValue::from_static("text/html; charset=utf-8");
    effect_server::reply! { lease(body, media); }
}

impl ResourcePageRenderer {
    /// Resolve the current request's list query, build its page, and publish the HTML reply.
    pub fn definition_list_reply<E, R>(
        &self,
        services: &DefinitionServiceSet<E, R>,
        kind: &ResourceKind,
    ) -> DefinitionPageReply<E, R>
    where
        E: Send + 'static,
        R: HasRequest + Send + Sync + 'static,
    {
        let renderer = self.clone();
        let queries = services.queries.clone();
        let rendering = services.rendering.clone();
        let kind = kind.clone();
        effect::effect! {
            let renderer = renderer.clone();
            let queries = queries.clone();
            let rendering = rendering.clone();
            let kind = kind.clone();
            let request = server! { request; }?;
            let query = effect_map_error! {
                program: queries.list_query(&request, &kind),
                map: RenderingError::Query,
            }?;
            let page = rendering.list_page(&request, &kind, query)?;
            renderer.list_reply(&request, page)?
        }
    }

    /// Take the request's prepared output before invoking shell or component callbacks.
    ///
    /// The reply retains this regional output buffer through transport and streams
    /// `effect_html` nodes straight into it with zero intermediate `String` allocation.
    pub fn reply_prepared<E: Send + 'static, R: Send + Sync + 'static>(
        &self,
        request: &Request,
        page: ResourcePageModel,
        limits: ResourcePageRenderLimits,
        on_error: impl Fn(PreparedResourceReplyError) -> E + Send + Sync + 'static,
    ) -> Effect<Reply<E, R>, E, R> {
        let renderer = self.clone();
        let request = match request.try_clone() {
            Ok(request) => request,
            Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
        };
        effect::effect_try_sync! {
            body: move || {
                let output = take_page_output(&request)?;
                renderer.render_in_output(&request, page.view(), limits, output)
            },
            on_error: on_error
        }
    }

    /// Admit the current request's HTML output before an effectful page-model source.
    /// The output stays reserved during the source and `effect_html` rendering and moves into
    /// the published reply. All expected exits from the source keep their error family.
    pub fn reply_prepared_with<E, R>(
        &self,
        model: Effect<ResourcePageModel, E, R>,
        limits: ResourcePageRenderLimits,
        on_error: impl Fn(PreparedResourceReplyError) -> E + Send + Sync + 'static,
    ) -> Effect<Reply<E, R>, E, R>
    where
        E: Send + 'static,
        R: HasRequest + Send + Sync + 'static,
    {
        self.reply_from_model(model, limits, ResourcePageModel::view, on_error)
    }

    /// Compose the selected definition query with its existing page producer and `effect_html` shell.
    /// Server output is reserved before admission and page production.
    pub fn definition_reply_prepared<E, R>(
        &self,
        services: &DefinitionServiceSet<E, R>,
        prepared: Arc<PreparedDefinitionServices<E>>,
        kind: &ResourceKind,
        surface: ResourcePageSurface,
        limits: ResourcePageRenderLimits,
        on_error: impl Fn(PreparedResourceReplyError) -> RenderingError<E> + Send + Sync + 'static,
    ) -> DefinitionPageReply<E, R>
    where
        E: Send + 'static,
        R: HasRequest + Send + Sync + 'static,
    {
        let queries = services.queries.clone();
        let rendering = services.rendering.clone();
        let kind = kind.clone();
        match surface {
            ResourcePageSurface::List => {
                let model = effect::effect! {
                    let queries = queries.clone();
                    let rendering = rendering.clone();
                    let prepared = prepared.clone();
                    let kind = kind.clone();
                    let request = server! { request; }?;
                    let query = effect_map_error! {
                        program: prepared.list_query(&queries, &request, &kind),
                        map: RenderingError::Consumer,
                    }?;
                    rendering.list_page(&request, &kind, query)?
                };
                self.reply_from_model(model, limits, |page| ResourcePageRef::List(page), on_error)
            }
            ResourcePageSurface::Detail => {
                let model = effect::effect! {
                    let queries = queries.clone();
                    let rendering = rendering.clone();
                    let prepared = prepared.clone();
                    let kind = kind.clone();
                    let request = server! { request; }?;
                    let query = effect_map_error! {
                        program: prepared.detail_query(&queries, &request),
                        map: RenderingError::Consumer,
                    }?;
                    rendering.detail_page(&request, &kind, query)?
                };
                self.reply_from_model(
                    model,
                    limits,
                    |page| ResourcePageRef::Detail(page),
                    on_error,
                )
            }
            ResourcePageSurface::Dashboard => {
                let model = effect::effect! {
                    let queries = queries.clone();
                    let rendering = rendering.clone();
                    let prepared = prepared.clone();
                    let kind = kind.clone();
                    let request = server! { request; }?;
                    let query = effect_map_error! {
                        program: prepared.list_query(&queries, &request, &kind),
                        map: RenderingError::Consumer,
                    }?;
                    rendering.dashboard_page(&request, &kind, query)?
                };
                self.reply_from_model(
                    model,
                    limits,
                    |page| ResourcePageRef::Dashboard(page),
                    on_error,
                )
            }
        }
    }

    /// Reserve output before evaluating an effectful model and keep it retained through bounded rendering.
    fn reply_from_model<A, E, R>(
        &self,
        model: Effect<A, E, R>,
        limits: ResourcePageRenderLimits,
        view: impl for<'a> Fn(&'a A) -> ResourcePageRef<'a> + Copy + Send + Sync + 'static,
        on_error: impl Fn(PreparedResourceReplyError) -> E + Send + Sync + 'static,
    ) -> Effect<Reply<E, R>, E, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: HasRequest + Send + Sync + 'static,
    {
        let renderer = self.clone();
        let on_error = Arc::new(on_error);
        effect::effect! {
            let renderer = renderer.clone();
            let model = model.clone();
            let on_error = on_error.clone();
            let request = server! { request; }?;
            let request_for_output = match request.try_clone() { Ok(request) => request, Err(error) => effect::effect_die! { defect: effect::Defect::from(error), }? };
            let on_reserve_error = on_error.clone();
            let output = effect::effect_try_sync! {
                once;
                body: move || take_page_output(&request_for_output),
                on_error: move |error| on_reserve_error(error),
            }?;
            let page = model?;
            effect::effect_try_sync! {
                once;
                body: move || renderer.render_in_output(&request, view(&page), limits, output),
                on_error: move |error| on_error(error),
            }?
        }
    }

    /// Inspect model limits, render the typed page, and stream HTML directly into the reserved reply buffer.
    fn render_in_output<E: Send + 'static, R: Send + Sync + 'static>(
        &self,
        request: &Request,
        page: ResourcePageRef<'_>,
        limits: ResourcePageRenderLimits,
        mut output: BufferLease<'static>,
    ) -> Result<Reply<E, R>, PreparedResourceReplyError> {
        page.check_model(limits)
            .map_err(PreparedResourceReplyError::Model)?;
        let markup = match page {
            ResourcePageRef::Form(page) => self
                .form_page(request, page)
                .map_err(PreparedResourceReplyError::Render)?,
            ResourcePageRef::List(page) => self.list_page(request, page),
            ResourcePageRef::Detail(page) => self.detail_page(request, page),
            ResourcePageRef::Dashboard(page) => self.dashboard_page(request, page),
        };
        output.clear();
        if let Err(error) = write_html_node(&mut output, &markup) {
            return Err(match error {
                HtmlError::Memory(memory) => PreparedResourceReplyError::Output(memory),
                HtmlError::BudgetExceeded { requested, limit } => {
                    PreparedResourceReplyError::Output(MemoryError::ValueTooLarge {
                        requested,
                        capacity: limit,
                    })
                }
                other @ (HtmlError::InvalidTagName
                | HtmlError::InvalidAttributeName
                | HtmlError::UnsafeUrl
                | HtmlError::RawTextBreakout
                | HtmlError::ScriptJson { .. }
                | HtmlError::CommentBreakout
                | HtmlError::NullByte
                | HtmlError::StreamOutletCount { .. }
                | HtmlError::InvalidSseField
                | HtmlError::Format
                | HtmlError::Localization
                | HtmlError::BoundaryFinalizationFailed) => {
                    PreparedResourceReplyError::Html(other)
                }
            });
        }
        Ok(prepared_html_reply(BufferView::new(output.share())))
    }
}

/// Claim the native request output slot.
fn take_page_output(request: &Request) -> Result<BufferLease<'static>, PreparedResourceReplyError> {
    request
        .take_prepared_output_buffer()
        .map_err(PreparedResourceReplyError::Request)
}
