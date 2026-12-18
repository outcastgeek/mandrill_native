//! Regional memory accounting, exact `demand()` boundary tests (exact succeeds, minus 1 fails),
//! `MemoryPolicy::PreparedReuse` zero-post-seal-allocation proofs, `HtmlRuntimeDemand`, and
//! `active == 0` leak-freedom checks.

use effect::memory::{
    Buffer, Bytes, HasMemoryPool, Memory, MemoryError, MemoryPlan, MemoryPolicy, Partition,
    RegionId, SlotPool,
};
use effect::{
    AdmissionCapacity, DiagnosticCapacity, DiagnosticOverflow, Diagnostics, Exit, effect,
};
use effect_html::demand::{
    DatastarSseDemand, HtmlBufferPoolDemand, HtmlRenderDemand, HtmlSplitDemand, SuspenseCapacity,
    SuspenseStreamDemand,
};
use effect_html::effect_render::{
    HtmlBufferPoolTag, render_into_pooled_lease, render_memory_pool_lease_effect,
    render_split_into_pooled_leases,
};
use effect_html::error::HtmlError;
use effect_html::{html, measure, render_into, render_to_buffer};
use std::error::Error;
use std::num::NonZeroUsize;
use std::sync::Arc;

#[derive(Debug, PartialEq, Eq)]
enum TestErr {
    Html(HtmlError),
}

struct PooledEnv {
    pool: SlotPool<'static, Buffer<'static>>,
}

impl HasMemoryPool<HtmlBufferPoolTag> for PooledEnv {
    type Value = Buffer<'static>;

    fn memory_pool(&self, _selector: &HtmlBufferPoolTag) -> &SlotPool<'static, Buffer<'static>> {
        &self.pool
    }
}

#[tokio::test]
async fn exact_render_demand_succeeds_at_exact_bytes_and_refuses_minus_one_byte()
-> Result<(), Box<dyn Error>> {
    let node = html! {
        div.exact { "Hello Exact Regional Fit!" }
    };
    let measured = measure(node, Bytes::new(512))?;
    let demand = HtmlRenderDemand::exact_fit(measured.bytes)?;

    let region = RegionId(1);
    let exact_partitions = [Partition {
        id: region,
        capacity: demand.partition_bytes,
    }];
    let total = Bytes::new(demand.partition_bytes.get() + 64 * 1024);
    let exact_plan =
        MemoryPlan::new(total, &exact_partitions)?.policy(MemoryPolicy::BoundedAllocation);
    let exact_mem = exact_plan.prepare()?.seal();
    {
        let buf = render_to_buffer(&exact_mem, region, node, measured.bytes)?;
        assert_eq!(buf.len(), measured.bytes.get());
        assert_eq!(
            std::str::from_utf8(buf.as_slice())?,
            "<div class=\"exact\">Hello Exact Regional Fit!</div>"
        );
    }
    assert_eq!(exact_mem.usage(region)?.active_backing, Bytes::new(0));

    // Minus 1 byte from exact fresh partition capacity MUST fail cleanly with MemoryError!
    let short_bytes = Bytes::new(demand.partition_bytes.get() - 1);
    let short_partitions = [Partition {
        id: region,
        capacity: short_bytes,
    }];
    let short_plan =
        MemoryPlan::new(total, &short_partitions)?.policy(MemoryPolicy::BoundedAllocation);
    let short_mem = short_plan.prepare()?.seal();
    let refused = render_to_buffer(&short_mem, region, node, measured.bytes);
    assert!(matches!(
        refused,
        Err(HtmlError::Memory(MemoryError::Exhausted { .. }))
    ));
    assert_eq!(short_mem.usage(region)?.active_backing, Bytes::new(0));
    Ok(())
}

fn prepare_reuse_pool(
    slots: usize,
    each: usize,
) -> Result<(Memory<'static>, RegionId, Arc<PooledEnv>), Box<dyn Error>> {
    let slots_nz = NonZeroUsize::new(slots).ok_or("nonzero slots")?;
    let each_nz = NonZeroUsize::new(each).ok_or("nonzero each")?;
    let pool_demand = HtmlBufferPoolDemand::demand(slots_nz, each_nz)?;
    let region = RegionId(7);
    let partitions = [Partition {
        id: region,
        capacity: pool_demand.total_partition_bytes,
    }];
    let total = Bytes::new(pool_demand.total_partition_bytes.get() + 64 * 1024);
    let plan = MemoryPlan::new(total, &partitions)?.policy(MemoryPolicy::PreparedReuse);
    let prepared = plan.prepare()?;
    let pool = prepared.buffers(region, slots, Bytes::new(each))?;
    Ok((prepared.seal(), region, Arc::new(PooledEnv { pool })))
}

#[tokio::test]
async fn prepared_reuse_pool_renders_and_splits_with_zero_leaks() -> Result<(), Box<dyn Error>> {
    let (memory, region, env) = prepare_reuse_pool(4, 512)?;

    // 1. Direct `render_into` into a checked-out regional BufferLease
    {
        let mut lease = env.pool.try_checkout()?;
        render_into(html! { section { h1 { "Pooled" } } }, &mut lease)?;
        assert_eq!(lease.as_slice(), b"<section><h1>Pooled</h1></section>");
    }
    assert_eq!(env.pool.usage().active, 0);

    // 2. Pooled BufferView helper
    {
        let view = render_into_pooled_lease(&env.pool, &html! { p { "Zero Copy" } })?;
        assert_eq!(view.as_ref(), b"<p>Zero Copy</p>");
    }
    assert_eq!(env.pool.usage().active, 0);

    // 3. `HasMemoryPool` + `effect::memory_lease!` effect
    let mp_eff = render_memory_pool_lease_effect(
        HtmlBufferPoolTag,
        html! { p { "Via memory_lease!" } },
        TestErr::Html,
    );
    let exit = effect! { run; program: &mp_eff, environment: env.clone(), }.await;
    match exit {
        Exit::Success(view) => {
            assert_eq!(view.as_ref(), b"<p>Via memory_lease!</p>");
            drop(view);
        }
        Exit::Fail(err) => return Err(format!("expected lease success, failed: {err:?}").into()),
        Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => {
            return Err("unexpected non-success exit".into());
        }
    }
    assert_eq!(env.pool.usage().active, 0);

    // 4. Balanced single-tree split around `@outlet` + invalid outlet count refusal with 0 leaks
    {
        let split = render_split_into_pooled_leases(
            &env.pool,
            &html! { @doctype html { body { main { @outlet } } } },
            Bytes::new(256),
            Bytes::new(256),
        )?;
        assert_eq!(split.prefix.as_ref(), b"<!DOCTYPE html><html><body><main>");
        assert_eq!(split.suffix.as_ref(), b"</main></body></html>");
    }
    assert_eq!(env.pool.usage().active, 0);

    assert!(matches!(
        render_split_into_pooled_leases(
            &env.pool,
            &html! { div { "no outlet" } },
            Bytes::new(256),
            Bytes::new(256),
        ),
        Err(HtmlError::StreamOutletCount { found: 0 })
    ));
    assert_eq!(env.pool.usage().active, 0);

    assert!(matches!(
        render_split_into_pooled_leases(
            &env.pool,
            &html! { div { @outlet @outlet } },
            Bytes::new(256),
            Bytes::new(256),
        ),
        Err(HtmlError::StreamOutletCount { found: 2 })
    ));
    assert_eq!(env.pool.usage().active, 0);

    // 5. Post-seal direct allocation is strictly refused under PreparedReuse!
    assert!(matches!(
        memory.buffer(region, Bytes::new(16)),
        Err(MemoryError::PreparedOnly)
    ));
    assert_eq!(env.pool.usage().active, 0);
    Ok(())
}

#[test]
fn exact_split_suspense_and_datastar_demand_calculators_compute_strict_bounds()
-> Result<(), Box<dyn Error>> {
    let split = HtmlSplitDemand::demand(Bytes::new(4096), Bytes::new(1024))?;
    assert!(split.total_partition_bytes.get() >= 5120);

    let suspense = SuspenseStreamDemand::demand::<TestErr>(SuspenseCapacity {
        boundary_count: NonZeroUsize::new(3).ok_or("nz")?,
        max_prefix_bytes: NonZeroUsize::new(2048).ok_or("nz")?,
        max_suffix_bytes: NonZeroUsize::new(512).ok_or("nz")?,
        max_boundary_chunk_bytes: NonZeroUsize::new(1024).ok_or("nz")?,
    })?;
    assert!(suspense.total_partition_bytes.get() > suspense.completion_queue_bytes.get());

    let sse = DatastarSseDemand::demand(
        NonZeroUsize::new(1024).ok_or("nz")?,
        NonZeroUsize::new(2).ok_or("nz")?,
    )?;
    assert!(sse.buffer_pool.total_partition_bytes.get() >= 2048);

    // Ensure effect_tokio runtime linkage works cleanly in core builds too.
    let rt = Arc::new(
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()?,
    );
    let providers = effect_tokio::TokioProviders::new(
        rt,
        AdmissionCapacity::Bounded(NonZeroUsize::new(4).ok_or("nz")?),
        AdmissionCapacity::Bounded(NonZeroUsize::new(2).ok_or("nz")?),
        Diagnostics::new(
            DiagnosticCapacity::Bounded(NonZeroUsize::new(8).ok_or("nz")?),
            DiagnosticOverflow::DiscardOldest,
        ),
    )
    .map_err(|d| d.message().to_owned())?;
    let _ = &providers.clock;
    Ok(())
}

#[cfg(feature = "server")]
#[test]
fn html_runtime_demand_prepares_reusable_runtime_with_zero_active_leases()
-> Result<(), Box<dyn Error>> {
    use effect::memory::RunFrames;
    use effect_html::{HtmlRuntime, HtmlRuntimeConfig, HtmlRuntimeDemand};
    use std::alloc::Layout;

    let cfg = HtmlRuntimeConfig {
        max_concurrent_streams: NonZeroUsize::new(2).ok_or("nz")?,
        max_concurrent_suspense: NonZeroUsize::new(2).ok_or("nz")?,
        max_boundaries_per_suspense: NonZeroUsize::new(3).ok_or("nz")?,
        max_prefix_bytes: NonZeroUsize::new(2048).ok_or("nz")?,
        max_suffix_bytes: NonZeroUsize::new(512).ok_or("nz")?,
        max_chunk_bytes: NonZeroUsize::new(1024).ok_or("nz")?,
        max_sse_frame_bytes: NonZeroUsize::new(1024).ok_or("nz")?,
        panic_message_bytes: Bytes::new(256),
    };
    let recipe_layout = Layout::from_size_align(256, 16)?;
    let html_demand = HtmlRuntimeDemand::demand::<TestErr>(&cfg, recipe_layout)?;

    let html_region = RegionId(1);
    let recipe_region = RegionId(2);
    let run_region = RegionId(3);
    let recipe_bytes = Bytes::new(64 * 1024);
    let run_bytes = Bytes::new(256 * 1024);
    let partitions = [
        Partition {
            id: html_region,
            capacity: html_demand.total_partition_bytes,
        },
        Partition {
            id: recipe_region,
            capacity: recipe_bytes,
        },
        Partition {
            id: run_region,
            capacity: run_bytes,
        },
    ];
    let total = Bytes::new(
        html_demand.total_partition_bytes.get()
            + recipe_bytes.get()
            + run_bytes.get()
            + 64 * 1024,
    );
    let prepared = MemoryPlan::new(total, &partitions)?
        .metadata(run_region)?
        .alignment(64)?
        .policy(MemoryPolicy::PreparedReuse)
        .prepare()?;
    let recipes = prepared.frames(recipe_region, 64, recipe_layout)?;
    let frame_layout = Layout::from_size_align(512, 16)?;
    let run_frames = RunFrames::new(
        prepared.frames(run_region, 64, frame_layout)?,
        prepared.frames(run_region, 64, frame_layout)?,
    )?;

    let runtime = HtmlRuntime::<TestErr, ()>::prepare(
        &prepared,
        html_region,
        &cfg,
        &recipes,
        &run_frames,
        |mem| TestErr::Html(HtmlError::Memory(mem)),
    )?;
    assert_eq!(runtime.chunk_pool_usage().active, 0);
    assert_eq!(runtime.suspense_lane_usage().active, 0);
    let _sealed = prepared.seal();
    Ok(())
}
