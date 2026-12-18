//! Top-down progressive HTML streaming SSR backed by `effect_server::stream! { body |writer| { ... } }`
//! and startup-prepared [`crate::runtime::HtmlRuntime`] in `R`.
//!
//! Consumers write ONE compact `html! { ... @flush ... @await ... @for_stream ... }` tree and hand
//! it to [`stream`] (or [`stream_with_error`]):
//! - Segment 0 (`prefix`) is validated and rendered into a regional chunk buffer **BEFORE HTTP 200**.
//! - Outer bottom tags (`</ul>`, `<footer>`, `</body>`, `</html>`) stay OPEN on the wire while
//!   `@await` effects and `@for_stream` streams flush chunks top-down immediately, and close
//!   automatically in strict LIFO order from the single balanced AST — zero hardcoded `"</body></html>"`.

use crate::compose::{HtmlWriter, block};
use crate::effect_render::render_into_buffer_capped;
use crate::elements::HtmlNode;
use crate::error::HtmlError;
use crate::runtime::HasHtmlRuntime;
use crate::server::html_content_type;
use effect::memory::{BufferView, Bytes};
use effect::{
    Effect, Exit, Stream, effect, effect_from_result, effect_future, effect_map,
    effect_stream_for_each, effect_try_future,
};
use effect_server::{BodyWriter, Reply, reply, stream as server_stream};
use http::HeaderValue;
use std::sync::Arc;

/// Type-erased error mapper carried across progressive streaming steps.
type HtmlErrMapper<E> = Arc<dyn Fn(HtmlError) -> E + Send + Sync>;

/// Type-erased step runner operating on `BodyWriter` inside `effect_server`'s live streaming scope.
type StepRunner<E, R> =
    Arc<dyn Fn(BodyWriter<E, R>, HtmlErrMapper<E>) -> Effect<(), E, R> + Send + Sync>;

/// One streaming step inside a compile-time-split [`ProgressivePage`].
pub struct ProgressiveStep<E: Send + 'static, R: Send + Sync + 'static> {
    run: StepRunner<E, R>,
}

impl<E: Send + 'static, R: Send + Sync + 'static> Clone for ProgressiveStep<E, R> {
    fn clone(&self) -> Self {
        Self {
            run: self.run.clone(),
        }
    }
}

/// Render a synchronous `HtmlWriter` block into `R::html_runtime().chunk_pool()` capped by `cap`
/// and stream it zero-copy via `effect_server::stream! { write_lease; ... }`.
fn render_and_write_with_cap<E, R>(
    writer: &BodyWriter<E, R>,
    render: Arc<dyn Fn(&mut HtmlWriter<'_, '_>) + Send + Sync>,
    select_cap: fn(&crate::runtime::HtmlRuntimeConfig) -> Bytes,
    on_error: HtmlErrMapper<E>,
) -> Effect<(), E, R>
where
    E: Send + 'static,
    R: HasHtmlRuntime<E> + Send + Sync + 'static,
{
    let writer = writer.clone();
    effect_future! {
        exit_with_context;
        body: move |env: Arc<R>, context| {
            let writer = writer.clone();
            let render = render.clone();
            let on_error = on_error.clone();
            async move {
                let rt = env.html_runtime();
                let cap = select_cap(rt.config());
                let view = match rt
                    .chunk_pool()
                    .try_checkout()
                    .map_err(HtmlError::Memory)
                    .and_then(|mut lease| {
                        let node = block(|w| render(w));
                        render_into_buffer_capped(&node, &mut lease, cap)?;
                        Ok(BufferView::new(lease.share()))
                    }) {
                    Ok(view) => view,
                    Err(err) => return Exit::Fail(on_error(err)),
                };
                effect! {
                    run_in_context;
                    context: context,
                    program: server_stream! { write_lease; writer: &writer, view: view, },
                    environment: env,
                }
                .await
            }
        },
    }
}

impl<E: Send + 'static, R: HasHtmlRuntime<E> + Send + Sync + 'static> ProgressiveStep<E, R> {
    /// Emit an intermediate balanced HTML chunk capped by `HtmlRuntimeConfig.max_chunk_bytes`.
    #[must_use]
    pub fn chunk(render: impl Fn(&mut HtmlWriter<'_, '_>) + Send + Sync + 'static) -> Self {
        let render: Arc<dyn Fn(&mut HtmlWriter<'_, '_>) + Send + Sync> = Arc::new(render);
        Self {
            run: Arc::new(move |writer, on_error| {
                render_and_write_with_cap(
                    &writer,
                    render.clone(),
                    |cfg| Bytes::new(cfg.max_chunk_bytes.get()),
                    on_error,
                )
            }),
        }
    }

    /// Emit the trailing balanced closing HTML segment capped by `HtmlRuntimeConfig.max_suffix_bytes`.
    #[must_use]
    pub fn tail(render: impl Fn(&mut HtmlWriter<'_, '_>) + Send + Sync + 'static) -> Self {
        let render: Arc<dyn Fn(&mut HtmlWriter<'_, '_>) + Send + Sync> = Arc::new(render);
        Self {
            run: Arc::new(move |writer, on_error| {
                render_and_write_with_cap(
                    &writer,
                    render.clone(),
                    |cfg| Bytes::new(cfg.max_suffix_bytes.get()),
                    on_error,
                )
            }),
        }
    }

    /// Await an async `Effect<Val, E, R>`, render `render(val, writer)` into a regional chunk, and stream zero-copy.
    #[must_use]
    pub fn await_step<Val>(
        load: Effect<Val, E, R>,
        render: impl Fn(Val, &mut HtmlWriter<'_, '_>) + Send + Sync + 'static,
    ) -> Self
    where
        Val: Send + Sync + 'static,
    {
        let render = Arc::new(render);
        Self {
            run: Arc::new(move |writer, on_error| {
                let load = load.clone();
                let render = render.clone();
                effect_future! {
                    exit_with_context;
                    body: move |env: Arc<R>, context| {
                        let load = load.clone();
                        let render = render.clone();
                        let writer = writer.clone();
                        let on_error = on_error.clone();
                        async move {
                            let val = match effect! {
                                run_in_context;
                                context: context,
                                program: load,
                                environment: env.clone(),
                            }
                            .await
                            {
                                Exit::Success(val) => val,
                                Exit::Fail(err) => return Exit::Fail(err),
                                Exit::Die(d) => return Exit::Die(d),
                                Exit::Interrupted => return Exit::Interrupted,
                                Exit::FinalizationFailed(f) => return Exit::FinalizationFailed(f),
                            };
                            let rt = env.html_runtime();
                            let cap = Bytes::new(rt.config().max_chunk_bytes.get());
                            let view = match rt
                                .chunk_pool()
                                .try_checkout()
                                .map_err(HtmlError::Memory)
                                .and_then(|mut lease| {
                                    lease.clear();
                                    let mut sink =
                                        crate::sink::HtmlSink::writing_capped(&mut lease, cap);
                                    {
                                        let mut html_w = HtmlWriter::new(&mut sink);
                                        render(val, &mut html_w);
                                    }
                                    sink.finish()?;
                                    Ok(BufferView::new(lease.share()))
                                }) {
                                Ok(view) => view,
                                Err(err) => return Exit::Fail(on_error(err)),
                            };
                            effect! {
                                run_in_context;
                                context: context,
                                program: server_stream! { write_lease; writer: &writer, view: view, },
                                environment: env,
                            }
                            .await
                        }
                    },
                }
            }),
        }
    }

    /// Stream every item of `source: effect::Stream<Item, E, R>` top-down using `HtmlRuntime`'s
    /// startup-prepared scope execution, flushing each rendered item immediately while outer tags stay open.
    #[must_use]
    pub fn for_stream_step<Item>(
        source: Stream<Item, E, R>,
        render: impl Fn(Item, &mut HtmlWriter<'_, '_>) + Send + Sync + 'static,
    ) -> Self
    where
        Item: Send + 'static,
    {
        let render = Arc::new(render);
        Self {
            run: Arc::new(move |writer, on_error| {
                let source = source.clone();
                let render = render.clone();
                effect_future! {
                    exit_with_context;
                    body: move |env: Arc<R>, context| {
                        let source = source.clone();
                        let render = render.clone();
                        let writer = writer.clone();
                        let on_error = on_error.clone();
                        async move {
                            let rt = env.html_runtime();
                            let env_for_items = env.clone();
                            let stream_effect = effect_stream_for_each! {
                                stream: source,
                                storage: rt.construction(),
                                execution: rt.execution(),
                                body: move |item: Item| {
                                    let rt_item = env_for_items.html_runtime();
                                    let cap = Bytes::new(rt_item.config().max_chunk_bytes.get());
                                    match rt_item
                                        .chunk_pool()
                                        .try_checkout()
                                        .map_err(HtmlError::Memory)
                                        .and_then(|mut lease| {
                                            lease.clear();
                                            let mut sink =
                                                crate::sink::HtmlSink::writing_capped(&mut lease, cap);
                                            {
                                                let mut html_w = HtmlWriter::new(&mut sink);
                                                render(item, &mut html_w);
                                            }
                                            sink.finish()?;
                                            Ok(BufferView::new(lease.share()))
                                        }) {
                                        Ok(view) => {
                                            server_stream! { write_lease; writer: &writer, view: view, }
                                        }
                                        Err(err) => {
                                            let mapped = on_error(err);
                                            effect::effect_from_result! { once; result: Err(mapped), }
                                        }
                                    }
                                },
                            };
                            effect! {
                                run_in_context;
                                context: context,
                                program: stream_effect,
                                environment: env,
                            }
                            .await
                        }
                    },
                }
            }),
        }
    }

    fn execute(&self, writer: BodyWriter<E, R>, on_error: HtmlErrMapper<E>) -> Effect<(), E, R> {
        (self.run)(writer, on_error)
    }
}

/// Compile-time-balanced progressive HTML document produced by `html! { ... @flush/@await/@for_stream ... }`.
pub struct ProgressivePage<Prefix, E: Send + 'static, R: Send + Sync + 'static, const N: usize> {
    prefix: Prefix,
    steps: [ProgressiveStep<E, R>; N],
}

impl<Prefix, E, R, const N: usize> ProgressivePage<Prefix, E, R, N>
where
    Prefix: HtmlNode + Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Construct a balanced progressive page from its pre-commit `prefix` and ordered streaming `steps`.
    #[must_use]
    pub const fn new(prefix: Prefix, steps: [ProgressiveStep<E, R>; N]) -> Self {
        Self { prefix, steps }
    }
}

/// Stream a compile-time-balanced [`ProgressivePage`] top-down as an `effect_server::Reply<E, R>`.
///
/// Validates and renders Segment 0 (`prefix`) BEFORE HTTP 200, then flushes subsequent segments,
/// `@await` results, and `@for_stream` rows zero-copy from `R::html_runtime()` while keeping
/// bottom closing tags open until 100% of inner work completes.
#[must_use]
pub fn stream<Prefix, E, R, const N: usize>(
    page: ProgressivePage<Prefix, E, R, N>,
) -> Reply<E, R>
where
    Prefix: HtmlNode + Send + Sync + 'static,
    E: From<HtmlError> + Send + 'static,
    R: HasHtmlRuntime<E> + Send + Sync + 'static,
{
    stream_with_error(page, E::from)
}

fn write_cloned_view<E, R>(
    view: &BufferView<'static>,
    writer: &BodyWriter<E, R>,
    on_error: &HtmlErrMapper<E>,
) -> Effect<(), E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    match view.try_clone() {
        Ok(cloned) => server_stream! { write_lease; writer: writer, view: cloned, },
        Err(mem) => effect_from_result! { once; result: Err(on_error(HtmlError::Memory(mem))), },
    }
}

/// Stream a compile-time-balanced [`ProgressivePage`] top-down with an explicit `HtmlError -> E` mapper.
#[must_use]
pub fn stream_with_error<Prefix, E, R, F, const N: usize>(
    page: ProgressivePage<Prefix, E, R, N>,
    on_error: F,
) -> Reply<E, R>
where
    Prefix: HtmlNode + Send + Sync + 'static,
    E: Send + 'static,
    R: HasHtmlRuntime<E> + Send + Sync + 'static,
    F: Fn(HtmlError) -> E + Send + Sync + 'static,
{
    let on_error: HtmlErrMapper<E> = Arc::new(on_error);
    let on_prefix_err = on_error.clone();
    let ProgressivePage { prefix, steps } = page;
    let steps = Arc::new(steps);

    let precommit = effect_try_future! {
        with_env;
        body: move |env: Arc<R>, _cancel| {
            let rt = env.html_runtime();
            let cap = Bytes::new(rt.config().max_prefix_bytes.get());
            let res = rt
                .chunk_pool()
                .try_checkout()
                .map_err(HtmlError::Memory)
                .and_then(|mut lease| {
                    render_into_buffer_capped(&prefix, &mut lease, cap)?;
                    Ok(BufferView::new(lease.share()))
                });
            async move { res }
        },
        on_error: move |err| on_prefix_err(err),
    };

    reply! {
        render(effect_map! {
            program: precommit,
            map: move |prefix_view: BufferView<'static>| {
                let prefix_view = Arc::new(prefix_view);
                let steps = steps.clone();
                let on_error = on_error.clone();
                let program = server_stream! {
                    body |writer| {
                        let write_prefix = write_cloned_view(&prefix_view, &writer, &on_error);
                        let steps = steps.clone();
                        let on_error = on_error.clone();
                        write_prefix?;
                        for idx in 0..steps.len() {
                            let step_eff = steps
                                .get(idx)
                                .map(|step| step.execute(writer.clone(), on_error.clone()));
                            if let Some(eff) = step_eff {
                                eff?;
                            }
                        }
                    }
                };
                reply! {
                    header(http::header::CACHE_CONTROL, HeaderValue::from_static("no-cache")),
                    stream(program, html_content_type()),
                }
            },
        }),
    }
}
