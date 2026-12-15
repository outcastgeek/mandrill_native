//! Exact checked minimum byte floor calculator for `Region[WebSegment]`.
//!
//! Delegates directly to Stage 1A–4C exact demand APIs in untouched `crates/effect_server_web`,
//! `crates/effect_server`, `crates/effect`, `asgi_server`, and `mojo_effect_bridge::allocator`:
//! - `MethodOverride::prepared_form_storage_bytes()`
//! - `PreparedMetricsOutput::partition_demand()` / `storage_bytes()` (`#[cfg(feature = "prometheus")]`)
//! - `prometheus_host_execution_demand()` (`#[cfg(feature = "prometheus")]`) /
//!   `PreparedServer::host_execution_demand()` (`#[cfg(not(feature = "prometheus"))]`)
//! - `Web::prepared_hook_demand()` (unconditionally exported across all feature sets)
//! - `PreparedProviderAdmission::storage_bytes()` & `PreparedSemaphore::storage_bytes()`
//! - `SlotPool<Buffer>` exact `PreparedEndpointBytePools` response-header sizing for `Csp::prepared_header_bytes`
//! - `RunFrames::cancellation_partition_bytes()` & `RunFrames::child_cancellation_groups_partition_bytes()`
//! - `PartitionDemand` exact fresh-partition accounting
//! - `asgi_server::extension_hooks::fallback_otel_storage_bytes()` (`#[cfg(feature = "otel")]`)
//!
//! Zero magic numbers, zero private struct mirrors, zero silent clamps, and zero arbitrary byte cushions.

use crate::WebRuntimeHandle;
use crate::abi::{WebCapacities, WebDemand, WebSegmentBudget};
use crate::diagnostics::diag_partition_demand;
use crate::memory::{REGION_WEB_HOST_EXT, REGION_WEB_PROMETHEUS_OUT};
use asgi_server::extension_hooks::{AsgiBridgeEnv, AsgiBridgeError};
use effect::memory::{
    Buffer, Bytes, FramePool, MemoryError, MemoryPolicy, MetadataLock, Partition, RunFrames,
    SharedFrameValue, SlotPool,
};
use effect::{
    Effect, EffectConstruction, Exit, PanicMessageOverflow, PreparedAdmissionError,
    PreparedCleanupPool, PreparedOneshotPool, PreparedPanicConfig, PreparedPanicPool,
    PreparedProviderAdmission, PreparedSemaphore,
};
use effect_server::native::http;
use effect_server::{
    BodyLimit, FieldBounds, FormPolicy, PreparedHostCapacity, PreparedHostExecutionDemand,
    PreparedRequestControlCapacity, Request, TextUnit,
};
use effect_server_web::PartitionDemand;
use effect_server_web::application::{Web, WebHookFrameDemand};
use effect_server_web::security::{MethodOverride, SecurityGuard};
use mojo_effect_bridge::allocator::{
    align_up, plan_control_layout_in_mojo, plan_layout_in_mojo, regional_node_layout,
    word_allocation_overhead,
};
use std::alloc::Layout;
use std::num::NonZeroUsize;
use std::sync::Arc;

#[cfg(feature = "prometheus")]
use crate::abi::{WebPrometheusConfig, WebStatus};
#[cfg(feature = "prometheus")]
use crate::prometheus_host::{PromHostError, prom_host_ext_partition_demand};
#[cfg(feature = "prometheus")]
use effect_server_web::management::PreparedMetricsOutput;
#[cfg(feature = "prometheus")]
use std::time::Duration;

#[cfg(not(feature = "prometheus"))]
use crate::abi::WebStatus;
#[cfg(not(feature = "prometheus"))]
use effect::memory::{RegionAllocator, RegionalOwner};
#[cfg(not(feature = "prometheus"))]
use effect_server::{EffectEnvironment, PreparedServer};
#[cfg(not(feature = "prometheus"))]
use effect_tokio::{RuntimeOwner, TokioProviders};

/// Maximum independent security guard slots (`authentication`, `authorization`, `antiforgery`)
/// that may each hold 1 persistent `on_capacity` capture frame in `admitted_stage`.
const MAX_SECURITY_GUARD_SLOTS: usize = 3;
/// Exact simultaneous transient recipe frames per concurrent admitted security-stage invocation:
/// `1` outer `authorization` `bind` (still held while `next()` enters `antiforgery`) +
/// `1` active guard `bind` + `1` leaf (`sync`/`from_exit_once`) + `1` `admitted_stage` callbacks
/// capture + `1` `admitted_stage` `effect_future!` + `1` `retained_in` error-path frame.
const ADMITTED_STAGE_FRAMES_PER_CALL: usize = 6;
/// Exact extra recipe frame per concurrent call when `auth_queue_limit > 0` wraps `admitted_stage`
/// in a bounded `PreparedSemaphore` `effect_future!`.
const BOUNDED_QUEUE_FRAME_PER_CALL: usize = 1;

/// Validated consumer-supplied positive parameters for the isolated loopback Prometheus host.
#[derive(Clone, Copy, Debug)]
pub struct PromHostParams {
    /// Maximum concurrent scrapes (`>= 1`).
    pub max_scrapes: NonZeroUsize,
    /// Maximum encoded exposition bytes per scrape (`>= 1`).
    pub max_output_bytes: NonZeroUsize,
    /// Bounded collector capacity per metric family (counters, gauges, histograms; `>= 1`).
    #[cfg(feature = "prometheus")]
    pub collector_capacity: NonZeroUsize,
    /// Maximum UTF-8 byte length per registered metric name (`>= 1`).
    #[cfg(feature = "prometheus")]
    pub max_metric_name_bytes: NonZeroUsize,
    /// Prepared body frame slots per management scrape request (`BodyPolicy.frames`; `>= 1`).
    #[cfg(feature = "prometheus")]
    pub body_frames: NonZeroUsize,
    /// Maximum HTTP body chunk bytes (`BodyPolicy.chunk_bytes`; `>= 1`).
    #[cfg(feature = "prometheus")]
    pub body_chunk_bytes: NonZeroUsize,
    /// Graceful drain deadline (`HostPolicy.drain`; non-zero).
    #[cfg(feature = "prometheus")]
    pub host_drain_timeout: Duration,
    /// UTF-8 byte cap per panic diagnostic message (`>= 1`).
    pub panic_message_bytes: NonZeroUsize,
}

impl PromHostParams {
    /// Validate and extract explicit Prometheus parameters from `WebCapacities`.
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if any enabled Prometheus bound is zero or overflows.
    pub fn from_capacities(cap: &WebCapacities) -> Result<Option<Self>, MemoryError> {
        if cap.prometheus_enabled == 0 {
            return Ok(None);
        }
        if cap.prometheus_host_drain_timeout_ms == 0 {
            return Err(MemoryError::InvalidLayout);
        }
        let max_scrapes = require_nonzero_u32(cap.prometheus_max_scrapes)?;
        let max_output_bytes = require_nonzero_u32(cap.prometheus_output_bytes)?;
        let collector_capacity = require_nonzero_u32(cap.prometheus_collector_capacity)?;
        let max_metric_name_bytes = require_nonzero_u32(cap.prometheus_metric_name_bytes)?;
        let body_frames = require_nonzero_u32(cap.prometheus_body_frames)?;
        let body_chunk_bytes = require_nonzero_u32(cap.prometheus_body_chunk_bytes)?;
        let panic_message_bytes = require_nonzero_u32(cap.prometheus_panic_message_bytes)?;
        #[cfg(not(feature = "prometheus"))]
        let _ = (
            collector_capacity,
            max_metric_name_bytes,
            body_frames,
            body_chunk_bytes,
        );
        Ok(Some(Self {
            max_scrapes,
            max_output_bytes,
            #[cfg(feature = "prometheus")]
            collector_capacity,
            #[cfg(feature = "prometheus")]
            max_metric_name_bytes,
            #[cfg(feature = "prometheus")]
            body_frames,
            #[cfg(feature = "prometheus")]
            body_chunk_bytes,
            #[cfg(feature = "prometheus")]
            host_drain_timeout: Duration::from_millis(u64::from(
                cap.prometheus_host_drain_timeout_ms,
            )),
            panic_message_bytes,
        }))
    }

    /// Validate and extract explicit Prometheus parameters from C-ABI `WebPrometheusConfig`.
    ///
    /// # Errors
    /// Returns `WebStatus::Configuration` if any numeric bound or drain deadline is zero.
    #[cfg(feature = "prometheus")]
    pub fn from_prometheus_config(raw: &WebPrometheusConfig) -> Result<Self, WebStatus> {
        if raw.host_drain_timeout_ms == 0 {
            return Err(WebStatus::Configuration);
        }
        Ok(Self {
            max_scrapes: NonZeroUsize::new(raw.max_scrapes).ok_or(WebStatus::Configuration)?,
            max_output_bytes: NonZeroUsize::new(raw.max_output_bytes)
                .ok_or(WebStatus::Configuration)?,
            collector_capacity: NonZeroUsize::new(raw.collector_capacity)
                .ok_or(WebStatus::Configuration)?,
            max_metric_name_bytes: NonZeroUsize::new(raw.max_metric_name_bytes)
                .ok_or(WebStatus::Configuration)?,
            body_frames: NonZeroUsize::new(raw.body_frames).ok_or(WebStatus::Configuration)?,
            body_chunk_bytes: NonZeroUsize::new(raw.body_chunk_bytes)
                .ok_or(WebStatus::Configuration)?,
            host_drain_timeout: Duration::from_millis(raw.host_drain_timeout_ms),
            panic_message_bytes: NonZeroUsize::new(raw.panic_message_bytes)
                .ok_or(WebStatus::Configuration)?,
        })
    }
}

/// Smallest padded `Layout` accommodating every layout in `layouts`.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` if any combined size/alignment cannot be represented.
pub(crate) fn layout_envelope(layouts: &[Layout]) -> Result<Layout, MemoryError> {
    let mut size = 0usize;
    let mut align = 1usize;
    for layout in layouts {
        if layout.size() > size {
            size = layout.size();
        }
        if layout.align() > align {
            align = layout.align();
        }
    }
    Layout::from_size_align(size, align)
        .map(|layout| layout.pad_to_align())
        .map_err(|_| MemoryError::InvalidLayout)
}

/// Build exact Stage 3A `PreparedHostCapacity` and `PreparedRequestControlCapacity` for `scrapes`
/// concurrent loopback HTTP/1.1 Prometheus scrapes.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` if `scrapes == 0` or `MemoryError::ArithmeticOverflow`.
pub(crate) fn prom_host_capacity(
    scrapes: usize,
) -> Result<(PreparedHostCapacity, PreparedRequestControlCapacity), MemoryError> {
    if scrapes == 0 {
        return Err(MemoryError::InvalidLayout);
    }
    let body_records = scrapes
        .checked_mul(PreparedHostExecutionDemand::BODY_RECORDS_PER_REQUEST)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let capacity = PreparedHostCapacity {
        connections: scrapes,
        requests_per_connection: 1,
        children_per_connection: 1,
        terminal_origins: scrapes,
    };
    let controls = PreparedRequestControlCapacity {
        inner_responses: 1,
        classification_receivers: 3,
        classification_versions: 3,
        selection_receivers: 2,
        selection_versions: 2,
        body_records,
        body_listeners: 2,
    };
    Ok((capacity, controls))
}

/// Exact fresh-partition demand for `SlotPool<'static, T>` of `count` slots.
///
/// # Errors
/// Returns `MemoryError` on invalid layout or arithmetic overflow.
pub(crate) fn slot_pool_partition_demand<T>(count: usize) -> Result<PartitionDemand, MemoryError> {
    let size = SlotPool::<T>::storage_bytes(count)?.get();
    let block_align = core::mem::align_of::<usize>();
    let align = if core::mem::align_of::<T>() > block_align {
        core::mem::align_of::<T>()
    } else {
        block_align
    };
    let layout = Layout::from_size_align(size, align).map_err(|_| MemoryError::InvalidLayout)?;
    PartitionDemand::for_layout(layout)
}

/// Exact fresh-partition demand for `PreparedMemory::frames` / `frames_with_return_listeners`.
///
/// # Errors
/// Returns `MemoryError` on invalid layout or arithmetic overflow.
pub(crate) fn frame_pool_partition_demand(
    count: usize,
    layout: Layout,
    return_listeners: usize,
) -> Result<PartitionDemand, MemoryError> {
    let total_payload = if return_listeners == 0 {
        FramePool::storage_bytes(count, layout)?.get()
    } else {
        FramePool::storage_bytes_with_return_listeners(count, layout, return_listeners)?.get()
    };
    let frames_payload = layout
        .size()
        .checked_mul(count)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let meta_size = total_payload
        .checked_sub(frames_payload)
        .ok_or(MemoryError::InvalidLayout)?;
    let word = word_allocation_overhead()?;
    let meta_allocs = 1usize
        .checked_add(usize::from(return_listeners > 0))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let meta_bytes = Bytes::new(meta_size).checked_add(word.checked_mul(meta_allocs)?)?;
    let meta_demand = PartitionDemand {
        bytes: meta_bytes,
        alignment: core::mem::align_of::<usize>(),
        allocations: meta_allocs,
    };
    meta_demand.checked_add(PartitionDemand::for_repeated_layout(layout, count)?)
}

/// Exact fresh-partition demand for detached cancellation states via Stage 1A
/// `RunFrames::cancellation_partition_bytes`.
///
/// # Errors
/// Returns `MemoryError` on invalid layout or arithmetic overflow.
pub(crate) fn cancellation_pool_partition_demand(
    states: usize,
    listeners: usize,
) -> Result<PartitionDemand, MemoryError> {
    let bytes = RunFrames::cancellation_partition_bytes(states, listeners)?;
    let allocations = states
        .checked_mul(2)
        .and_then(|v| v.checked_add(1))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    Ok(PartitionDemand {
        bytes,
        alignment: core::mem::align_of::<usize>(),
        allocations,
    })
}

/// Exact fresh-partition demand for linked child cancellation groups via Stage 1A
/// `RunFrames::child_cancellation_groups_partition_bytes`.
///
/// # Errors
/// Returns `MemoryError` on invalid layout or arithmetic overflow.
pub(crate) fn child_cancellation_groups_partition_demand(
    nodes: usize,
    listeners_per_node: usize,
    parent_groups: NonZeroUsize,
    links_per_parent: NonZeroUsize,
) -> Result<PartitionDemand, MemoryError> {
    let bytes = RunFrames::child_cancellation_groups_partition_bytes(
        nodes,
        listeners_per_node,
        parent_groups,
        links_per_parent,
    )?;
    let allocations = nodes
        .checked_mul(2)
        .and_then(|v| v.checked_add(parent_groups.get()))
        .and_then(|v| v.checked_add(2))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    Ok(PartitionDemand {
        bytes,
        alignment: core::mem::align_of::<usize>(),
        allocations,
    })
}

/// Exact fresh-partition demand for `PreparedOneshotPool<T>`.
///
/// # Errors
/// Returns `MemoryError` on invalid layout or arithmetic overflow.
pub(crate) fn oneshot_pool_partition_demand<T: Send + 'static>(
    capacity: usize,
) -> Result<PartitionDemand, MemoryError> {
    let word = word_allocation_overhead()?;
    let block_align = core::mem::align_of::<usize>();
    let align = if core::mem::align_of::<T>() > block_align {
        core::mem::align_of::<T>()
    } else {
        block_align
    };
    let allocs = capacity
        .checked_mul(2)
        .and_then(|v| v.checked_add(1))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let payload = PreparedOneshotPool::<T>::storage_bytes(capacity)?;
    let rounded = align_up(payload.get(), block_align).ok_or(MemoryError::ArithmeticOverflow)?;
    let extra_align = align.saturating_sub(block_align);
    let bytes = Bytes::new(rounded)
        .checked_add(word.checked_mul(allocs)?)?
        .checked_add(Bytes::new(extra_align))?;
    Ok(PartitionDemand {
        bytes,
        alignment: align,
        allocations: allocs,
    })
}

fn panic_pool_partition_demand(
    slots: usize,
    bytes_per_message: Bytes,
) -> Result<PartitionDemand, MemoryError> {
    if bytes_per_message.get() == 0 {
        return Err(MemoryError::InvalidLayout);
    }
    let word = word_allocation_overhead()?;
    let allocs = slots
        .checked_mul(2)
        .and_then(|v| v.checked_add(2))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let payload = PreparedPanicPool::demand(PreparedPanicConfig {
        slots,
        bytes_per_message,
        overflow: PanicMessageOverflow::Utf8Prefix,
    })?
    .region_payload;
    Ok(PartitionDemand {
        bytes: payload.checked_add(word.checked_mul(allocs)?)?,
        alignment: core::mem::align_of::<usize>(),
        allocations: allocs,
    })
}

fn cleanup_pool_partition_demand<E: Send + 'static>(
    buffers: usize,
    retained_entries: usize,
    return_listeners: usize,
) -> Result<PartitionDemand, MemoryError> {
    let word = word_allocation_overhead()?;
    let block_align = core::mem::align_of::<usize>();
    let align = if core::mem::align_of::<E>() > block_align {
        core::mem::align_of::<E>()
    } else {
        block_align
    };
    let meta_allocs = 1usize
        .checked_add(usize::from(return_listeners > 0))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let allocs = buffers
        .checked_add(meta_allocs)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let payload = PreparedCleanupPool::<E>::storage_bytes_with_return_listeners(
        buffers,
        retained_entries,
        return_listeners,
    )?;
    let extra_align = align
        .saturating_sub(block_align)
        .checked_mul(buffers)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    Ok(PartitionDemand {
        bytes: payload
            .checked_add(word.checked_mul(allocs)?)?
            .checked_add(Bytes::new(extra_align))?,
        alignment: align,
        allocations: allocs,
    })
}

/// Exact fresh-partition demand for one complete `PreparedHostExecutionDemand` set
/// (`recipes`, `callbacks`, `work`, `cleanup_run`, cancellations, `panics`, `cleanup`, `scopes`).
///
/// # Errors
/// Returns `MemoryError` on invalid layout or arithmetic overflow.
pub(crate) fn prom_execution_partition_demand<E: Send + 'static>(
    exec: &PreparedHostExecutionDemand,
    panic_message_bytes: Bytes,
) -> Result<PartitionDemand, MemoryError> {
    let parent_groups =
        NonZeroUsize::new(exec.child_cancellation_groups).ok_or(MemoryError::InvalidLayout)?;
    let links_per_parent = NonZeroUsize::new(exec.child_cancellation_links_per_group)
        .ok_or(MemoryError::InvalidLayout)?;
    let word = word_allocation_overhead()?;
    let scope_demand = exec.scope_limits.pool_demand::<E>(exec.scopes)?;
    let scopes = PartitionDemand {
        bytes: scope_demand
            .storage_payload
            .checked_add(word.checked_mul(scope_demand.allocation_requests)?)?,
        alignment: core::mem::align_of::<usize>(),
        allocations: scope_demand.allocation_requests,
    };

    frame_pool_partition_demand(exec.recipe_frames, exec.recipe_frame_layout, 0)?
        .checked_add(frame_pool_partition_demand(
            exec.scope_callback_frames,
            exec.scope_callback_frame_layout,
            0,
        )?)?
        .checked_add(frame_pool_partition_demand(
            exec.work_frames,
            exec.work_frame_layout,
            0,
        )?)?
        .checked_add(frame_pool_partition_demand(
            exec.cleanup_run_frames,
            exec.cleanup_run_frame_layout,
            0,
        )?)?
        .checked_add(cancellation_pool_partition_demand(
            exec.detached_cancellation_slots,
            exec.cancellation_listeners_per_slot,
        )?)?
        .checked_add(child_cancellation_groups_partition_demand(
            exec.child_cancellation_nodes,
            exec.cancellation_listeners_per_slot,
            parent_groups,
            links_per_parent,
        )?)?
        .checked_add(panic_pool_partition_demand(
            exec.panic_slots,
            panic_message_bytes,
        )?)?
        .checked_add(cleanup_pool_partition_demand::<E>(
            exec.cleanup_buffers,
            exec.cleanup_entries_per_buffer,
            exec.cleanup_return_listeners,
        )?)?
        .checked_add(frame_pool_partition_demand(
            exec.cleanup_buffers,
            exec.cleanup_frame_layout,
            exec.cleanup_return_listeners,
        )?)?
        .checked_add(scopes)
}

#[cfg(not(feature = "prometheus"))]
#[derive(EffectEnvironment)]
#[effect_environment(
    tokio = self.runtime.handle(),
    cancellation = cancellation,
    task_spawner(provider = effect_tokio::TokioTasks, get = &self.providers.tasks),
)]
struct FallbackPromEnv {
    runtime: RuntimeOwner,
    providers: RegionalOwner<TokioProviders, RegionAllocator<'static>>,
    cancellation: effect::Cancellation,
}

#[cfg(not(feature = "prometheus"))]
fn prom_host_ext_partition_demand_fallback(
    params: PromHostParams,
) -> Result<PartitionDemand, MemoryError> {
    let (capacity, controls) = prom_host_capacity(params.max_scrapes.get())?;
    let mut exec = PreparedServer::<MemoryError, FallbackPromEnv>::host_execution_demand::<()>(
        capacity, controls, 0,
    )?;
    let web_hooks = Web::<(), MemoryError, FallbackPromEnv>::prepared_hook_demand()?;
    exec.recipe_frame_layout =
        layout_envelope(&[exec.recipe_frame_layout, web_hooks.recipe_frame_layout])?;
    exec.work_frame_layout =
        layout_envelope(&[exec.work_frame_layout, web_hooks.work_frame_layout])?;
    let host_cancel_listeners = exec
        .cancellation_listeners_per_slot
        .checked_add(1)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    prom_execution_partition_demand::<MemoryError>(
        &exec,
        Bytes::new(params.panic_message_bytes.get()),
    )?
    .checked_add(cancellation_pool_partition_demand(
        1,
        host_cancel_listeners,
    )?)?
    .checked_add(oneshot_pool_partition_demand::<
        Result<std::net::SocketAddr, WebStatus>,
    >(1)?)
}

fn require_nonzero_u32(value: u32) -> Result<NonZeroUsize, MemoryError> {
    let as_usize = usize::try_from(value).map_err(|_| MemoryError::ArithmeticOverflow)?;
    NonZeroUsize::new(as_usize).ok_or(MemoryError::InvalidLayout)
}

fn validate_method_override_form_bytes(cap: &WebCapacities) -> Result<usize, MemoryError> {
    if cap.method_override_form_bytes == 0 {
        return Ok(0);
    }
    let body_nz = require_nonzero_u32(cap.method_override_form_bytes)?;
    let fields_nz = require_nonzero_u32(cap.method_override_form_fields)?;
    let policy = FormPolicy {
        body: BodyLimit::new(body_nz),
        fields: fields_nz,
        values: FieldBounds {
            count: fields_nz,
            length: body_nz,
            unit: TextUnit::Bytes,
        },
    };
    let method_override = MethodOverride::new(
        vec![http::Method::PATCH],
        http::HeaderName::from_static("x-http-method-override"),
        Some(policy),
        "_method",
    )
    .map_err(|_| MemoryError::InvalidLayout)?;
    Ok(method_override
        .prepared_form_storage_bytes()?
        .map_or(0, Bytes::get))
}

fn compute_prom_out_demand(
    params: Option<PromHostParams>,
) -> Result<(usize, PartitionDemand), MemoryError> {
    let Some(p) = params else {
        return Ok((0, PartitionDemand::ZERO));
    };
    let scrapes = p.max_scrapes.get();
    let out_bytes = p.max_output_bytes.get();
    #[cfg(feature = "prometheus")]
    {
        let mapper: fn(MemoryError) -> PromHostError = PromHostError::Memory;
        let payload = PreparedMetricsOutput::<PromHostError>::storage_bytes(
            scrapes,
            Bytes::new(out_bytes),
            &mapper,
        )?
        .get();
        let demand = PreparedMetricsOutput::<PromHostError>::partition_demand(
            scrapes,
            Bytes::new(out_bytes),
            &mapper,
        )?;
        Ok((payload, demand))
    }
    #[cfg(not(feature = "prometheus"))]
    {
        let mapper_layout = Layout::new::<fn(MemoryError) -> MemoryError>();
        let payload = SlotPool::<Buffer<'static>>::storage_bytes(scrapes)?
            .checked_add(Bytes::new(out_bytes).checked_mul(scrapes)?)?
            .checked_add(FramePool::storage_bytes(1, mapper_layout)?)?
            .get();
        let buf_layout = Layout::array::<u8>(out_bytes).map_err(|_| MemoryError::InvalidLayout)?;
        let demand = slot_pool_partition_demand::<Buffer<'static>>(scrapes)?
            .checked_add(PartitionDemand::for_repeated_layout(buf_layout, scrapes)?)?
            .checked_add(frame_pool_partition_demand(1, mapper_layout, 0)?)?;
        Ok((payload, demand))
    }
}

fn compute_prom_host_demand(
    params: Option<PromHostParams>,
) -> Result<PartitionDemand, MemoryError> {
    let Some(params) = params else {
        return Ok(PartitionDemand::ZERO);
    };
    #[cfg(feature = "prometheus")]
    {
        prom_host_ext_partition_demand(params)
    }
    #[cfg(not(feature = "prometheus"))]
    {
        prom_host_ext_partition_demand_fallback(params)
    }
}

/// Exact compiler-derived recipe-frame `Layout` for regional `EffectConstruction`.
///
/// Covers `effect_server_web::identity::admitted_stage`, optional `PreparedSemaphore` bounded
/// queueing, and `Security::{authentication, authorization, antiforgery}` guard composition.
///
/// # Errors
/// Returns `MemoryError` if any layout envelope cannot be represented.
pub fn auth_admission_recipe_layout() -> Result<Layout, MemoryError> {
    type NextContinuation =
        Arc<dyn Fn() -> Effect<(), AsgiBridgeError, AsgiBridgeEnv> + Send + Sync>;

    let web_hooks = Web::<(), AsgiBridgeError, AsgiBridgeEnv>::prepared_hook_demand()?;
    layout_envelope(&[
        web_hooks.recipe_frame_layout,
        // `admitted_stage` persistent `on_capacity` capture frame.
        Layout::new::<fn(PreparedAdmissionError) -> AsgiBridgeError>(),
        // `admitted_stage` -> `prepared_independent` `storage.capture((work, capacity))` frame.
        Layout::new::<(
            (
                Request,
                SecurityGuard<AsgiBridgeError, AsgiBridgeEnv>,
                EffectConstruction<AsgiBridgeEnv, AsgiBridgeError>,
            ),
            SharedFrameValue<fn(PreparedAdmissionError) -> AsgiBridgeError>,
        )>(),
        // `admitted_stage` -> `prepared_independent` `effect_future!` recipe frame.
        Layout::new::<(
            (
                PreparedProviderAdmission,
                SharedFrameValue<()>,
                EffectConstruction<AsgiBridgeEnv, AsgiBridgeError>,
            ),
            fn(MemoryError) -> AsgiBridgeError,
        )>(),
        // Fallback `#[cfg(not(feature = "identity"))]` admitted-stage `effect_future!` recipe frame.
        Layout::new::<(
            (
                PreparedProviderAdmission,
                SecurityGuard<AsgiBridgeError, AsgiBridgeEnv>,
                MetadataLock<Option<Request>>,
            ),
            fn(MemoryError) -> AsgiBridgeError,
        )>(),
        // Optional `PreparedSemaphore` bounded queue `effect_future!` recipe frame.
        Layout::new::<(
            (
                PreparedSemaphore,
                MetadataLock<Option<Request>>,
                SecurityGuard<AsgiBridgeError, AsgiBridgeEnv>,
            ),
            fn(MemoryError) -> AsgiBridgeError,
        )>(),
        // Middleware admission-gate `effect_future!` recipe frame (when no explicit Rust guards set).
        Layout::new::<(
            (
                PreparedProviderAdmission,
                Option<PreparedSemaphore>,
                NextContinuation,
            ),
            fn(MemoryError) -> AsgiBridgeError,
        )>(),
        // `install_security_guards` `effect! { bind; ... }` composition recipe frame.
        Layout::new::<(
            Effect<bool, AsgiBridgeError, AsgiBridgeEnv>,
            (
                EffectConstruction<AsgiBridgeEnv, AsgiBridgeError>,
                NextContinuation,
                &'static [u8],
            ),
            fn(MemoryError) -> AsgiBridgeError,
        )>(),
        // `effect_from_result!` / `from_exit_once` leaf frames (`()` and `bool`).
        Layout::new::<(
            (core::sync::atomic::AtomicBool, Exit<(), AsgiBridgeError>),
            fn(MemoryError) -> AsgiBridgeError,
        )>(),
        Layout::new::<(
            (core::sync::atomic::AtomicBool, Exit<bool, AsgiBridgeError>),
            fn(MemoryError) -> AsgiBridgeError,
        )>(),
    ])
}

/// Exact regional recipe-frame count for `WebAuthAdmissionStorage` inside `REGION_WEB_HOST_EXT`.
///
/// Rejects `auth_max_in_flight == 0 && auth_queue_limit > 0` with `MemoryError::InvalidLayout`
/// (zero silent clamps).
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` for invalid zero/non-zero combinations or
/// `MemoryError::ArithmeticOverflow`.
pub fn auth_admission_recipe_frame_count(
    auth_max_in_flight: u32,
    auth_queue_limit: u32,
    max_concurrent_requests: u32,
) -> Result<usize, MemoryError> {
    let max_in_flight =
        usize::try_from(auth_max_in_flight).map_err(|_| MemoryError::ArithmeticOverflow)?;
    let queue_limit =
        usize::try_from(auth_queue_limit).map_err(|_| MemoryError::ArithmeticOverflow)?;
    if max_in_flight == 0 {
        if queue_limit > 0 {
            return Err(MemoryError::InvalidLayout);
        }
        return Ok(0);
    }
    let max_reqs =
        usize::try_from(max_concurrent_requests).map_err(|_| MemoryError::ArithmeticOverflow)?;
    let admitted_capacity = max_in_flight
        .checked_add(queue_limit)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let concurrency = if max_reqs > admitted_capacity {
        max_reqs
    } else {
        admitted_capacity
    };
    let per_call = ADMITTED_STAGE_FRAMES_PER_CALL
        .checked_add(if queue_limit > 0 {
            BOUNDED_QUEUE_FRAME_PER_CALL
        } else {
            0
        })
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let transient = concurrency
        .checked_mul(per_call)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    MAX_SECURITY_GUARD_SLOTS
        .checked_add(transient)
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Exact fresh-partition demand in `REGION_WEB_HOST_EXT` for `WebAuthAdmissionStorage`:
/// - `PreparedProviderAdmission::prepare(..., auth_max_in_flight, 0)` (3 word-aligned allocations)
/// - Optional `PreparedSemaphore::prepare(..., auth_max_in_flight, auth_max_in_flight, auth_queue_limit)`
///   when `auth_queue_limit > 0` (4 word-aligned allocations)
/// - Regional `FramePool` for `EffectConstruction<AsgiBridgeEnv, AsgiBridgeError>` backing
///   `effect_server_web::identity::admitted_stage` and security guard composition.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` if `auth_max_in_flight == 0 && auth_queue_limit > 0`,
/// or on layout / arithmetic overflow.
pub fn auth_admission_partition_demand(
    auth_max_in_flight: u32,
    auth_queue_limit: u32,
    max_concurrent_requests: u32,
) -> Result<PartitionDemand, MemoryError> {
    let recipe_frames = auth_admission_recipe_frame_count(
        auth_max_in_flight,
        auth_queue_limit,
        max_concurrent_requests,
    )?;
    if recipe_frames == 0 {
        return Ok(PartitionDemand::ZERO);
    }
    let queue_limit =
        usize::try_from(auth_queue_limit).map_err(|_| MemoryError::ArithmeticOverflow)?;
    let word = word_allocation_overhead()?;
    // `PreparedProviderAdmission::prepare(..., listeners = 0)` performs 3 word-aligned allocations:
    // `Event::listeners`, `Event::State`, and `Admission::State`.
    let adm_bytes =
        PreparedProviderAdmission::storage_bytes(0)?.checked_add(word.checked_mul(3)?)?;
    let adm_demand = PartitionDemand {
        bytes: adm_bytes,
        alignment: core::mem::align_of::<usize>(),
        allocations: 3,
    };
    // Optional bounded waiter queue (`PreparedSemaphore::prepare` with `waiters > 0`) performs
    // 4 word-aligned allocations: `PreparedWaiting`, `Event::listeners`, `Event::State`, `State`.
    let sem_demand = if queue_limit > 0 {
        let sem_bytes =
            PreparedSemaphore::storage_bytes(queue_limit)?.checked_add(word.checked_mul(4)?)?;
        PartitionDemand {
            bytes: sem_bytes,
            alignment: core::mem::align_of::<usize>(),
            allocations: 4,
        }
    } else {
        PartitionDemand::ZERO
    };
    let recipe_demand =
        frame_pool_partition_demand(recipe_frames, auth_admission_recipe_layout()?, 0)?;
    adm_demand
        .checked_add(sem_demand)?
        .checked_add(recipe_demand)
}

/// Exact `REGION_BODIES` backing demand for `PreparedEndpointBytePools` response-header buffers
/// sizing `max_concurrent_requests` buffers of `max_csp_header_bytes` bytes each (`Csp::header_prepared`).
///
/// Rejects `max_csp_header_bytes > 0 && max_concurrent_requests == 0` with `MemoryError::InvalidLayout`
/// (zero silent clamps).
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` or `MemoryError::ArithmeticOverflow`.
pub fn csp_response_header_pool_demand(
    max_csp_header_bytes: u32,
    max_concurrent_requests: u32,
) -> Result<(usize, usize), MemoryError> {
    let csp_bytes =
        usize::try_from(max_csp_header_bytes).map_err(|_| MemoryError::ArithmeticOverflow)?;
    if csp_bytes == 0 {
        return Ok((0, 0));
    }
    let reqs = require_nonzero_u32(max_concurrent_requests)?;
    let buf_layout = Layout::array::<u8>(csp_bytes).map_err(|_| MemoryError::InvalidLayout)?;
    let pool_demand = slot_pool_partition_demand::<Buffer<'static>>(reqs.get())?.checked_add(
        PartitionDemand::for_repeated_layout(buf_layout, reqs.get())?,
    )?;
    Ok((csp_bytes, pool_demand.bytes.get()))
}

struct WebDemandExtras {
    method_override_form_bytes: usize,
    prometheus_metrics_bytes: usize,
    hook_demand: WebHookFrameDemand,
    csp_response_header_bytes: usize,
    csp_response_header_pool_bytes: usize,
    auth_admission_bytes: usize,
}

fn finalize_web_demand(
    payload_host_ext: PartitionDemand,
    prom_out_demand: PartitionDemand,
    extras: &WebDemandExtras,
) -> Result<WebDemand, MemoryError> {
    let probe_partitions = [
        Partition {
            id: REGION_WEB_HOST_EXT,
            capacity: Bytes::new(0),
        },
        Partition {
            id: REGION_WEB_PROMETHEUS_OUT,
            capacity: Bytes::new(0),
        },
    ];
    let probe_control = plan_control_layout_in_mojo(
        core::mem::align_of::<usize>(),
        &probe_partitions,
        REGION_WEB_HOST_EXT,
        MemoryPolicy::BoundedAllocation,
    )?;

    let mut plan_align = probe_control.align();
    if payload_host_ext.alignment > plan_align {
        plan_align = payload_host_ext.alignment;
    }
    if prom_out_demand.alignment > plan_align {
        plan_align = prom_out_demand.alignment;
    }

    let root_control_layout = plan_control_layout_in_mojo(
        plan_align,
        &probe_partitions,
        REGION_WEB_HOST_EXT,
        MemoryPolicy::BoundedAllocation,
    )?;
    if root_control_layout.align() > plan_align {
        plan_align = root_control_layout.align();
    }
    let root_control_bytes =
        align_up(root_control_layout.size(), plan_align).ok_or(MemoryError::ArithmeticOverflow)?;
    let min_host_ext_bytes = align_up(
        root_control_bytes
            .checked_add(payload_host_ext.bytes.get())
            .ok_or(MemoryError::ArithmeticOverflow)?,
        plan_align,
    )
    .ok_or(MemoryError::ArithmeticOverflow)?;
    let min_prometheus_out_bytes = if prom_out_demand.bytes.get() > 0 {
        align_up(prom_out_demand.bytes.get(), plan_align).ok_or(MemoryError::ArithmeticOverflow)?
    } else {
        0
    };

    let sub_sum = min_host_ext_bytes
        .checked_add(min_prometheus_out_bytes)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let partitions = [
        Partition {
            id: REGION_WEB_HOST_EXT,
            capacity: Bytes::new(min_host_ext_bytes),
        },
        Partition {
            id: REGION_WEB_PROMETHEUS_OUT,
            capacity: Bytes::new(min_prometheus_out_bytes),
        },
    ];
    let layout = plan_layout_in_mojo(
        sub_sum,
        plan_align,
        &partitions,
        REGION_WEB_HOST_EXT,
        MemoryPolicy::BoundedAllocation,
    )?;
    let required_alignment = if layout.align() > plan_align {
        layout.align()
    } else {
        plan_align
    };
    let min_total_segment_bytes =
        align_up(layout.size(), required_alignment).ok_or(MemoryError::ArithmeticOverflow)?;

    Ok(WebDemand {
        min_total_segment_bytes,
        required_alignment,
        min_host_ext_bytes,
        min_prometheus_out_bytes,
        method_override_form_bytes: extras.method_override_form_bytes,
        prometheus_metrics_bytes: extras.prometheus_metrics_bytes,
        hook_startup_recipe_frames: extras.hook_demand.startup_recipe_frames,
        hook_per_request_recipe_frames: extras.hook_demand.per_request_recipe_frames,
        hook_recipe_frame_bytes: extras.hook_demand.recipe_frame_layout.size(),
        hook_recipe_frame_align: extras.hook_demand.recipe_frame_layout.align(),
        hook_work_frame_bytes: extras.hook_demand.work_frame_layout.size(),
        hook_work_frame_align: extras.hook_demand.work_frame_layout.align(),
        csp_response_header_bytes: extras.csp_response_header_bytes,
        csp_response_header_pool_bytes: extras.csp_response_header_pool_bytes,
        auth_admission_bytes: extras.auth_admission_bytes,
    })
}

/// Compute exact checked minimum physical byte floors for consumer's `Region[WebSegment]`.
///
/// Always exports exact `Web::prepared_hook_demand()`, `MethodOverride::prepared_form_storage_bytes()`,
/// `Csp::prepared_header_bytes` / `PreparedEndpointBytePools` response-header pool demand, and
/// `PreparedProviderAdmission` demand across ALL Cargo feature combinations.
///
/// # Errors
/// Propagates `MemoryError` on invalid capacities (including zero fields/scrapes/output/collector/
/// body/drain/panic bounds when enabled, zero `max_concurrent_requests` with non-zero
/// `max_csp_header_bytes`, zero `auth_max_in_flight` with non-zero `auth_queue_limit`, or non-zero
/// `reserved_flags`) or arithmetic overflow.
pub fn compute_web_demand(cap: &WebCapacities) -> Result<WebDemand, MemoryError> {
    if cap.reserved_flags != 0 {
        return Err(MemoryError::InvalidLayout);
    }
    let hook_demand = Web::<(), AsgiBridgeError, AsgiBridgeEnv>::prepared_hook_demand()?;
    let method_override_form_bytes = validate_method_override_form_bytes(cap)?;
    let (csp_response_header_bytes, csp_response_header_pool_bytes) =
        csp_response_header_pool_demand(cap.max_csp_header_bytes, cap.max_concurrent_requests)?;
    let auth_admission_demand = auth_admission_partition_demand(
        cap.auth_max_in_flight,
        cap.auth_queue_limit,
        cap.max_concurrent_requests,
    )?;
    let prom_params = PromHostParams::from_capacities(cap)?;
    let (prometheus_metrics_bytes, prom_out_demand) = compute_prom_out_demand(prom_params)?;

    let diag_conc = usize::try_from(cap.diagnostics_concurrency)
        .map_err(|_| MemoryError::ArithmeticOverflow)?;
    let diag_demand = diag_partition_demand(diag_conc)?;

    #[cfg(feature = "sqlx-turso")]
    let sql_demand = {
        let sql_conc = usize::try_from(cap.sql_probe_concurrency)
            .map_err(|_| MemoryError::ArithmeticOverflow)?;
        crate::database::sql_probe_partition_demand(sql_conc)?
    };
    #[cfg(not(feature = "sqlx-turso"))]
    let sql_demand = PartitionDemand::ZERO;

    let prom_host_demand = compute_prom_host_demand(prom_params)?;
    let runtime_node = PartitionDemand::for_layout(regional_node_layout::<WebRuntimeHandle>())?;

    #[cfg(feature = "otel")]
    let otel_fallback = PartitionDemand {
        bytes: asgi_server::extension_hooks::fallback_otel_storage_bytes()?,
        alignment: core::mem::align_of::<usize>(),
        allocations: 0,
    };
    #[cfg(not(feature = "otel"))]
    let otel_fallback = PartitionDemand::ZERO;

    let payload_host_ext = runtime_node
        .checked_add(otel_fallback)?
        .checked_add(diag_demand)?
        .checked_add(sql_demand)?
        .checked_add(auth_admission_demand)?
        .checked_add(prom_host_demand)?;

    finalize_web_demand(
        payload_host_ext,
        prom_out_demand,
        &WebDemandExtras {
            method_override_form_bytes,
            prometheus_metrics_bytes,
            hook_demand,
            csp_response_header_bytes,
            csp_response_header_pool_bytes,
            auth_admission_bytes: auth_admission_demand.bytes.get(),
        },
    )
}

/// Validate that a consumer-supplied `WebSegmentBudget` satisfies `demand`.
///
/// # Errors
/// Returns `MemoryError::UnsupportedAlignment` or `MemoryError::BudgetExceeded` on insufficiency.
pub fn validate_web_budget(
    budget: &WebSegmentBudget,
    demand: &WebDemand,
) -> Result<(), MemoryError> {
    if budget.alignment < demand.required_alignment || !budget.alignment.is_power_of_two() {
        return Err(MemoryError::UnsupportedAlignment {
            requested: budget.alignment,
            supported: demand.required_alignment,
        });
    }
    if budget.host_ext_bytes < demand.min_host_ext_bytes {
        return Err(MemoryError::BudgetExceeded {
            required: Bytes::new(demand.min_host_ext_bytes),
            available: Bytes::new(budget.host_ext_bytes),
        });
    }
    if budget.prometheus_out_bytes < demand.min_prometheus_out_bytes {
        return Err(MemoryError::BudgetExceeded {
            required: Bytes::new(demand.min_prometheus_out_bytes),
            available: Bytes::new(budget.prometheus_out_bytes),
        });
    }
    let sub_sum = budget
        .sub_partition_sum()
        .ok_or(MemoryError::ArithmeticOverflow)?;
    if budget.total_segment_bytes < demand.min_total_segment_bytes
        || sub_sum > budget.total_segment_bytes
    {
        let required_total = if sub_sum > demand.min_total_segment_bytes {
            sub_sum
        } else {
            demand.min_total_segment_bytes
        };
        return Err(MemoryError::BudgetExceeded {
            required: Bytes::new(required_total),
            available: Bytes::new(budget.total_segment_bytes),
        });
    }
    Ok(())
}
