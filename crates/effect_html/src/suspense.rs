//! Concurrent out-of-order HTML5 Declarative Shadow DOM Suspense streaming.
//!
//! Backed by `effect_scope!`, `effect_timeout!`, reusable `SlotPool<'static, SuspenseLane<E>>`
//! (`PreparedQueue::rearm_quiescent`), and `effect_server::stream!`.
//!
//! Consumers write ONE compact `html! { ... @shadow(open) { ... } @boundary ... }` tree and pass
//! it to [`suspense`] (or [`suspense_with_error`]):
//! 1. Pre-commit validates `N <= max_boundaries_per_suspense` and splits `(prefix, suffix)` BEFORE HTTP 200.
//! 2. Flushes `prefix` (`<template shadowrootmode="open">` + fallback `<slot>`s) immediately while
//!    outer bottom tags remain open.
//! 3. Checks out ONE reusable `SuspenseLane` from `R::html_runtime()`, forks all `N` boundaries
//!    concurrently inside `effect_scope!`, and streams settled chunks onto the wire in **exact
//!    completion order** (fastest arrives first!).
//! 4. Expected slot errors and `HasClock` deadlines are fault-isolated into each boundary's `err` /
//!    `timeout` fallback arm; defects, regional `MemoryError` refusals, and client-disconnect
//!    interruptions propagate honestly.
//! 5. Flushes balanced closing `suffix` ONLY after all `N` boundaries settle, and rearms the
//!    reusable lane via `PreparedQueue::rearm_quiescent()` (even on early disconnect — 0 leaks!).

use crate::compose::HtmlWriter;
use crate::effect_render::render_split_into_pooled_leases;
use crate::elements::HtmlNode;
use crate::error::HtmlError;
use crate::runtime::{BoundaryTimedOut, HasHtmlRuntime, SuspenseLaneLease};
use crate::server::html_content_type;
use crate::sink::HtmlSink;
use effect::memory::{BufferView, Bytes, MemoryError};
use effect::{
    Effect, Exit, HasCancellation, HasClock, HasTaskSpawner, PreparedQueue, QueueError,
    QueueShutdown, effect, effect_drop_guard, effect_from_result, effect_future, effect_map,
    effect_map_error, effect_scope, effect_sync, effect_timeout, effect_try_future,
};
use effect_server::{BodyWriter, Reply, reply, stream as server_stream};
use futures_util::future::{Either, select};
use http::HeaderValue;
use std::pin::pin;
use std::sync::Arc;
use std::time::Duration;

/// Type-erased error mapper carried across concurrent Suspense boundaries.
type HtmlErrMapper<E> = Arc<dyn Fn(HtmlError) -> E + Send + Sync>;

/// Regional chunk queue carried by one reusable Suspense lane.
type SuspenseQueue<E> = PreparedQueue<Result<BufferView<'static>, E>>;

/// Fallibly cloned handle to a Suspense completion queue stored inside a drop guard.
type ClonedQueue<E> = Result<SuspenseQueue<E>, MemoryError>;

/// Type-erased boundary runner that executes one boundary and offers its rendered regional chunk
/// directly into the Suspense lane's `PreparedQueue` in a single flat `effect_future!` frame.
type BoundaryRunner<E, R> =
    Arc<dyn Fn(&SuspenseQueue<E>, HtmlErrMapper<E>) -> Effect<(), E, R> + Send + Sync>;

/// One concurrent DSD Suspense boundary produced by `@boundary` inside `html!`.
pub struct SuspenseBoundarySpec<E: Send + 'static, R: Send + Sync + 'static> {
    run: BoundaryRunner<E, R>,
}

impl<E: Send + 'static, R: Send + Sync + 'static> Clone for SuspenseBoundarySpec<E, R> {
    fn clone(&self) -> Self {
        Self {
            run: self.run.clone(),
        }
    }
}

/// Render a one-shot boundary closure directly into a pooled chunk buffer from `R::html_runtime()`.
fn render_boundary_chunk<E: Send + 'static, R: HasHtmlRuntime<E>>(
    env: &R,
    render: impl FnOnce(&mut HtmlWriter<'_, '_>),
) -> Result<BufferView<'static>, HtmlError> {
    let rt = env.html_runtime();
    let cap = Bytes::new(rt.config().max_chunk_bytes.get());
    let mut lease = rt.chunk_pool().try_checkout().map_err(HtmlError::Memory)?;
    lease.clear();
    let mut sink = HtmlSink::writing_capped(&mut lease, cap);
    {
        let mut html_w = HtmlWriter::new(&mut sink);
        render(&mut html_w);
    }
    sink.finish()?;
    Ok(BufferView::new(lease.share()))
}

impl<E: Send + 'static, R: HasHtmlRuntime<E> + HasCancellation + Send + Sync + 'static>
    SuspenseBoundarySpec<E, R>
{
    /// Construct a fault-isolated Suspense boundary without a deadline.
    ///
    /// Expected `SlotErr` renders `render_err`; defects, HTML/memory refusals, and interruptions propagate.
    #[must_use]
    pub fn new<Val, SlotErr>(
        load: Effect<Val, SlotErr, R>,
        render_ok: impl Fn(Val, &mut HtmlWriter<'_, '_>) + Send + Sync + 'static,
        render_err: impl Fn(SlotErr, &mut HtmlWriter<'_, '_>) + Send + Sync + 'static,
    ) -> Self
    where
        Val: Send + Sync + 'static,
        SlotErr: Send + Sync + 'static,
    {
        let render_ok = Arc::new(render_ok);
        let render_err = Arc::new(render_err);
        Self {
            run: Arc::new(move |queue, on_error| {
                let load = load.clone();
                let render_ok = render_ok.clone();
                let render_err = render_err.clone();
                let queue_res = queue.try_clone();
                effect_future! {
                    exit_with_context;
                    body: move |env: Arc<R>, context| {
                        let load = load.clone();
                        let render_ok = render_ok.clone();
                        let render_err = render_err.clone();
                        let queue_res = queue_res
                            .as_ref()
                            .map_err(|e| *e)
                            .and_then(PreparedQueue::try_clone);
                        let on_error = on_error.clone();
                        async move {
                            let queue = match queue_res {
                                Ok(q) => q,
                                Err(mem) => return Exit::Fail(on_error(HtmlError::Memory(mem))),
                            };
                            let shutdown_guard = make_queue_shutdown_guard(&queue);
                            let rendered = match effect! {
                                run_in_context;
                                context: context,
                                program: load,
                                environment: env.clone(),
                            }
                            .await
                            {
                                Exit::Success(val) => {
                                    render_boundary_chunk(env.as_ref(), |w| render_ok(val, w))
                                }
                                Exit::Fail(slot_err) => {
                                    render_boundary_chunk(env.as_ref(), |w| render_err(slot_err, w))
                                }
                                Exit::Die(d) => return Exit::Die(d),
                                Exit::Interrupted => return Exit::Interrupted,
                                Exit::FinalizationFailed(f) => {
                                    return Exit::<(), SlotErr>::FinalizationFailed(f)
                                        .map_error(|_| {
                                            on_error(HtmlError::BoundaryFinalizationFailed)
                                        });
                                }
                            };
                            offer_rendered_chunk(
                                rendered.map_err(|err| on_error(err)),
                                &env,
                                &context,
                                &queue,
                                shutdown_guard,
                                &on_error,
                            )
                            .await
                        }
                    },
                }
            }),
        }
    }

    /// Construct a fault-isolated Suspense boundary guarded by an explicit `HasClock` deadline
    /// using `HtmlRuntime`'s single non-generic `PreparedScopedExecution<BoundaryTimedOut>`.
    #[must_use]
    pub fn with_timeout<Val, SlotErr>(
        load: Effect<Val, SlotErr, R>,
        timeout: Duration,
        render_ok: impl Fn(Val, &mut HtmlWriter<'_, '_>) + Send + Sync + 'static,
        render_timeout: impl Fn(&mut HtmlWriter<'_, '_>) + Send + Sync + 'static,
        render_err: impl Fn(SlotErr, &mut HtmlWriter<'_, '_>) + Send + Sync + 'static,
    ) -> Self
    where
        Val: Send + Sync + 'static,
        SlotErr: Send + Sync + 'static,
        R: HasClock + HasTaskSpawner,
    {
        let render_ok = Arc::new(render_ok);
        let render_timeout = Arc::new(render_timeout);
        let render_err = Arc::new(render_err);
        let lifted: Effect<Result<Val, SlotErr>, BoundaryTimedOut, R> = effect_map_error! {
            program: effect! { either; program: load, },
            map: |_: SlotErr| BoundaryTimedOut,
        };
        Self {
            run: Arc::new(move |queue, on_error| {
                let lifted = lifted.clone();
                let render_ok = render_ok.clone();
                let render_timeout = render_timeout.clone();
                let render_err = render_err.clone();
                let queue_res = queue.try_clone();
                effect_future! {
                    exit_with_context;
                    body: move |env: Arc<R>, context| {
                        let lifted = lifted.clone();
                        let render_ok = render_ok.clone();
                        let render_timeout = render_timeout.clone();
                        let render_err = render_err.clone();
                        let queue_res = queue_res
                            .as_ref()
                            .map_err(|e| *e)
                            .and_then(PreparedQueue::try_clone);
                        let on_error = on_error.clone();
                        async move {
                            let queue = match queue_res {
                                Ok(q) => q,
                                Err(mem) => return Exit::Fail(on_error(HtmlError::Memory(mem))),
                            };
                            let shutdown_guard = make_queue_shutdown_guard(&queue);
                            let rt = env.html_runtime();
                            let timed = effect_timeout! {
                                storage: rt.timeout_construction(),
                                execution: rt.timeout_execution(),
                                program: lifted,
                                duration: timeout,
                                on_timeout: || BoundaryTimedOut,
                            };
                            let rendered = match effect! {
                                run_in_context;
                                context: context,
                                program: timed,
                                environment: env.clone(),
                            }
                            .await
                            {
                                Exit::Success(Ok(val)) => {
                                    render_boundary_chunk(env.as_ref(), |w| render_ok(val, w))
                                }
                                Exit::Success(Err(slot_err)) => {
                                    render_boundary_chunk(env.as_ref(), |w| render_err(slot_err, w))
                                }
                                Exit::Fail(BoundaryTimedOut) => {
                                    render_boundary_chunk(env.as_ref(), |w| render_timeout(w))
                                }
                                Exit::Die(d) => return Exit::Die(d),
                                Exit::Interrupted => return Exit::Interrupted,
                                Exit::FinalizationFailed(f) => {
                                    return Exit::<(), BoundaryTimedOut>::FinalizationFailed(f)
                                        .map_error(|_| {
                                            on_error(HtmlError::BoundaryFinalizationFailed)
                                        });
                                }
                            };
                            offer_rendered_chunk(
                                rendered.map_err(|err| on_error(err)),
                                &env,
                                &context,
                                &queue,
                                shutdown_guard,
                                &on_error,
                            )
                            .await
                        }
                    },
                }
            }),
        }
    }

    fn run_and_offer(
        &self,
        queue: &PreparedQueue<Result<BufferView<'static>, E>>,
        on_error: HtmlErrMapper<E>,
    ) -> Effect<(), E, R> {
        (self.run)(queue, on_error)
    }
}

/// Balanced DSD Suspense page produced by `html! { ... @shadow(open) { ... } @boundary ... }`.
pub struct SuspensePage<Page, E: Send + 'static, R: Send + Sync + 'static, const N: usize> {
    page: Page,
    boundaries: [SuspenseBoundarySpec<E, R>; N],
}

impl<Page, E, R, const N: usize> SuspensePage<Page, E, R, N>
where
    Page: HtmlNode + Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Construct a Suspense page from a balanced single-outlet `page` and fixed array of `N` boundaries.
    #[must_use]
    pub const fn new(page: Page, boundaries: [SuspenseBoundarySpec<E, R>; N]) -> Self {
        Self { page, boundaries }
    }
}

/// Cooperatively race a `PreparedQueue` operation against both execution-context and request
/// `Cancellation` tokens using `futures_util::future::select` (zero manual `poll_fn`, executor-independent).
async fn race_with_cancellation<Fut, Out>(
    ctx_cancel: &effect::Cancellation,
    req_cancel: &effect::Cancellation,
    fut: Fut,
) -> Result<Option<Out>, MemoryError>
where
    Fut: std::future::Future<Output = Out>,
{
    if ctx_cancel.is_requested() || req_cancel.is_requested() {
        return Ok(None);
    }
    let ctx_wait = pin!(ctx_cancel.try_cancelled()?);
    let req_wait = pin!(req_cancel.try_cancelled()?);
    let cancelled = pin!(select(ctx_wait, req_wait));
    let pending = pin!(fut);
    match select(cancelled, pending).await {
        Either::Left((_, _)) => Ok(None),
        Either::Right((val, _)) => Ok(Some(val)),
    }
}

/// Guard that shuts down the Suspense completion queue on early exit, defect, or interruption
/// so neither sibling boundary fibers nor the drainer can ever block waiting on a failed lane.
fn make_queue_shutdown_guard<E: Send + 'static>(
    queue: &SuspenseQueue<E>,
) -> core::mem::DropGuard<ClonedQueue<E>, impl FnOnce(ClonedQueue<E>)> {
    effect_drop_guard! {
        value: queue.try_clone(),
        cleanup: |q: ClonedQueue<E>| {
            if let Ok(q) = q {
                let _ = q.shutdown_now(QueueShutdown::Discard);
            }
        },
    }
}

/// Offer a boundary's rendered regional chunk (or mapped HTML/memory error) into `queue`,
/// racing against both execution-context and request `Cancellation` tokens.
async fn offer_rendered_chunk<E, R, F>(
    item: Result<BufferView<'static>, E>,
    env: &Arc<R>,
    context: &effect::NativeContext,
    queue: &SuspenseQueue<E>,
    shutdown_guard: core::mem::DropGuard<ClonedQueue<E>, F>,
    on_error: &HtmlErrMapper<E>,
) -> Exit<(), E>
where
    E: Send + 'static,
    R: HasCancellation + Send + Sync + 'static,
    F: FnOnce(ClonedQueue<E>),
{
    let ctx_cancel = match context.cancellation() {
        Ok(c) => c,
        Err(mem) => return Exit::Fail(on_error(HtmlError::Memory(mem))),
    };
    let req_cancel = env.cancellation();
    let pending = match queue.offer_native(move || item) {
        Ok(p) => p,
        Err((mem, _)) => return Exit::Fail(on_error(HtmlError::Memory(mem))),
    };
    match race_with_cancellation(ctx_cancel, req_cancel, pending).await {
        Ok(Some(Exit::Success(()))) => {
            let _ = core::mem::DropGuard::dismiss(shutdown_guard);
            Exit::Success(())
        }
        Ok(None | Some(Exit::Interrupted)) => Exit::Interrupted,
        Ok(Some(Exit::Fail(QueueError::Shutdown) | Exit::FinalizationFailed(_))) => {
            Exit::Fail(on_error(HtmlError::Memory(MemoryError::Closed)))
        }
        Ok(Some(Exit::Die(d))) => Exit::Die(d),
        Err(mem) => Exit::Fail(on_error(HtmlError::Memory(mem))),
    }
}

/// Fork all `N` boundaries concurrently inside `scope` and drain their resolved chunks in exact
/// completion order onto `writer` in flat O(1) frame overhead.
fn fork_and_drain_boundaries<E, R, const N: usize>(
    scope: &effect::Scope<E>,
    boundaries: Arc<[SuspenseBoundarySpec<E, R>; N]>,
    queue: &PreparedQueue<Result<BufferView<'static>, E>>,
    writer: BodyWriter<E, R>,
    on_error: HtmlErrMapper<E>,
) -> Effect<(), E, R>
where
    E: Send + 'static,
    R: HasHtmlRuntime<E> + HasTaskSpawner + HasCancellation + Send + Sync + 'static,
{
    let scope_res = scope.try_clone();
    let queue_res = queue.try_clone();
    effect_future! {
        exit_with_context;
        body: move |env: Arc<R>, context| {
            let scope_res = scope_res.as_ref().map_err(|e| *e).and_then(effect::Scope::try_clone);
            let queue_res = queue_res.as_ref().map_err(|e| *e).and_then(PreparedQueue::try_clone);
            let boundaries = boundaries.clone();
            let writer = writer.clone();
            let on_error = on_error.clone();
            async move {
                let scope = match scope_res {
                    Ok(s) => s,
                    Err(mem) => return Exit::Fail(on_error(HtmlError::Memory(mem))),
                };
                let queue = match queue_res {
                    Ok(q) => q,
                    Err(mem) => return Exit::Fail(on_error(HtmlError::Memory(mem))),
                };
                // On any early exit or interruption, shut down the queue so no sibling fiber blocks.
                let shutdown_guard = make_queue_shutdown_guard(&queue);

                for boundary in boundaries.iter() {
                    let q_child = match queue.try_clone() {
                        Ok(q) => q,
                        Err(mem) => return Exit::Fail(on_error(HtmlError::Memory(mem))),
                    };
                    let fork_effect = effect_scope! {
                        fork;
                        scope: scope,
                        program: boundary.run_and_offer(&q_child, on_error.clone()),
                    };
                    match effect! {
                        run_in_context;
                        context: context,
                        program: fork_effect,
                        environment: env.clone(),
                    }
                    .await
                    {
                        Exit::Success(_fiber) => {}
                        Exit::Fail(err) => return Exit::Fail(err),
                        Exit::Die(d) => return Exit::Die(d),
                        Exit::Interrupted => return Exit::Interrupted,
                        Exit::FinalizationFailed(f) => return Exit::FinalizationFailed(f),
                    }
                }

                let ctx_cancel = match context.cancellation() {
                    Ok(c) => c,
                    Err(mem) => return Exit::Fail(on_error(HtmlError::Memory(mem))),
                };
                let req_cancel = env.cancellation();

                for _ in 0..N {
                    let pending = match queue.take_native() {
                        Ok(p) => p,
                        Err(mem) => return Exit::Fail(on_error(HtmlError::Memory(mem))),
                    };
                    let taken = match race_with_cancellation(ctx_cancel, req_cancel, pending).await {
                        Ok(Some(Exit::Success(item))) => item.into_inner(),
                        Ok(None | Some(Exit::Interrupted)) => return Exit::Interrupted,
                        Ok(Some(
                            Exit::Fail(QueueError::Shutdown) | Exit::FinalizationFailed(_),
                        )) => {
                            return Exit::Fail(on_error(HtmlError::Memory(MemoryError::Closed)));
                        }
                        Ok(Some(Exit::Die(d))) => return Exit::Die(d),
                        Err(mem) => return Exit::Fail(on_error(HtmlError::Memory(mem))),
                    };
                    let view = match taken {
                        Ok(v) => v,
                        Err(err) => return Exit::Fail(err),
                    };
                    let write_exit = effect! {
                        run_in_context;
                        context: context,
                        program: server_stream! { write_lease; writer: &writer, view: view, },
                        environment: env.clone(),
                    }
                    .await;
                    if !matches!(write_exit, Exit::Success(())) {
                        return write_exit;
                    }
                }

                let _ = core::mem::DropGuard::dismiss(shutdown_guard);
                Exit::Success(())
            }
        },
    }
}

/// Stream a concurrent out-of-order HTML5 DSD [`SuspensePage`] as an `effect_server::Reply<E, R>`.
///
/// Uses `E: From<HtmlError>` and `R: HasHtmlRuntime<E> + HasTaskSpawner + HasCancellation` so
/// routes contain ZERO queue, scope, or memory plumbing.
#[must_use]
pub fn suspense<Page, E, R, const N: usize>(page: SuspensePage<Page, E, R, N>) -> Reply<E, R>
where
    Page: HtmlNode + Send + Sync + 'static,
    E: From<HtmlError> + Send + 'static,
    R: HasHtmlRuntime<E> + HasTaskSpawner + HasCancellation + Send + Sync + 'static,
{
    suspense_with_error(page, E::from)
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

fn run_suspense_body<E, R, const N: usize>(
    split: &crate::effect_render::SplitHtml,
    boundaries: &Arc<[SuspenseBoundarySpec<E, R>; N]>,
    writer: &BodyWriter<E, R>,
    on_error: &HtmlErrMapper<E>,
) -> Effect<(), E, R>
where
    E: Send + 'static,
    R: HasHtmlRuntime<E> + HasTaskSpawner + HasCancellation + Send + Sync + 'static,
{
    let write_prefix = write_cloned_view(&split.prefix, writer, on_error);
    let write_suffix = write_cloned_view(&split.suffix, writer, on_error);
    if N == 0 {
        return effect! {
            bind;
            program: write_prefix,
            body: move |()| write_suffix.clone(),
        };
    }

    let on_lane_err = on_error.clone();
    let checkout_lane = effect_try_future! {
        with_env;
        body: move |env: Arc<R>, _cancel| {
            let rt = env.html_runtime();
            let res = (|| {
                let lane = rt.checkout_suspense_lane()?;
                let construction = rt.construction().try_clone()?;
                let execution = rt.execution().try_clone()?;
                Ok((lane, construction, execution))
            })()
            .map_err(HtmlError::Memory);
            async move { res }
        },
        on_error: move |err| on_lane_err(err),
    };
    let boundaries = boundaries.clone();
    let writer = writer.clone();
    let on_error = on_error.clone();
    effect! {
        bind;
        program: checkout_lane,
        body: move |(mut lane, construction, execution): (
            SuspenseLaneLease<E>,
            effect::EffectConstruction<R, E>,
            effect::PreparedScopedExecution<E>,
        )| {
            let q_for_scope = match lane.queue().try_clone() {
                Ok(q) => q,
                Err(mem) => {
                    return effect_from_result! {
                        once;
                        result: Err(on_error(HtmlError::Memory(mem))),
                    };
                }
            };
            let boundaries = boundaries.clone();
            let writer = writer.clone();
            let on_scope_err = on_error.clone();
            let scope_eff = effect_scope! {
                storage: &construction,
                execution: &execution,
                body: move |scope: effect::Scope<E>| {
                    let q = match q_for_scope.try_clone() {
                        Ok(q) => q,
                        Err(mem) => {
                            let err = on_scope_err(HtmlError::Memory(mem));
                            return effect_from_result! { once; result: Err(err), };
                        }
                    };
                    fork_and_drain_boundaries(
                        &scope,
                        boundaries.clone(),
                        &q,
                        writer.clone(),
                        on_scope_err.clone(),
                    )
                },
            };
            let write_suffix = write_suffix.clone();
            let after_prefix = effect! {
                bind;
                program: write_prefix.clone(),
                body: move |()| scope_eff.clone(),
            };
            let release_lane = effect_sync! {
                once;
                body: move || {
                    lane.reset_after_scope();
                    drop(lane);
                },
            };
            let after_scope = effect! {
                bind;
                program: after_prefix,
                body: move |()| release_lane.clone(),
            };
            effect! {
                bind;
                program: after_scope,
                body: move |()| write_suffix.clone(),
            }
        },
    }
}

/// Stream a concurrent out-of-order HTML5 DSD [`SuspensePage`] with an explicit `HtmlError -> E` mapper.
#[must_use]
pub fn suspense_with_error<Page, E, R, F, const N: usize>(
    page: SuspensePage<Page, E, R, N>,
    on_error: F,
) -> Reply<E, R>
where
    Page: HtmlNode + Send + Sync + 'static,
    E: Send + 'static,
    R: HasHtmlRuntime<E> + HasTaskSpawner + HasCancellation + Send + Sync + 'static,
    F: Fn(HtmlError) -> E + Send + Sync + 'static,
{
    let on_error: HtmlErrMapper<E> = Arc::new(on_error);
    let on_split_err = on_error.clone();
    let SuspensePage { page, boundaries } = page;
    let boundaries = Arc::new(boundaries);

    let precommit = effect_try_future! {
        with_env;
        body: move |env: Arc<R>, _cancel| {
            let rt = env.html_runtime();
            let cfg = rt.config();
            let res = if N > cfg.max_boundaries_per_suspense.get() {
                Err(HtmlError::budget_exceeded(N, cfg.max_boundaries_per_suspense.get()))
            } else {
                render_split_into_pooled_leases(
                    rt.chunk_pool(),
                    &page,
                    Bytes::new(cfg.max_prefix_bytes.get()),
                    Bytes::new(cfg.max_suffix_bytes.get()),
                )
            };
            async move { res }
        },
        on_error: move |err| on_split_err(err),
    };

    reply! {
        render(effect_map! {
            program: precommit,
            map: move |split| {
                let split = Arc::new(split);
                let boundaries = boundaries.clone();
                let on_error = on_error.clone();
                let program = server_stream! {
                    body: move |writer| {
                        run_suspense_body(&split, &boundaries, &writer, &on_error)
                    },
                };
                reply! {
                    header(http::header::CACHE_CONTROL, HeaderValue::from_static("no-cache")),
                    stream(program, html_content_type()),
                }
            },
        }),
    }
}
