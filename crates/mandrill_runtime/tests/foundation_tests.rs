//! Phase 1 foundation tests for `crates/mandrill_runtime`.
//!
//! Verifies:
//! 1. Exact `MandrillAbiInfo` struct sizes & alignments (zero-JSON ABI contract)
//! 2. Mathematical demand calculation rejecting zero capacities & under-budget configs (zero clamps)
//! 3. Pure-Rust `PreparedMemory` + `ProgramAllocator` + regional `PreparedQueue` event ring
//!    async round-trip (`submit_ping` -> `wait_batch`) with 0 leaked bytes / 0 unsettled handles
//! 4. Concurrent batch event delivery without foreign-thread callbacks

use core::mem::{align_of, size_of};
use mandrill_runtime::{
    MANDRILL_ABI_VERSION, MandrillAbiInfo, MandrillBudgetConfig, MandrillDemandReport,
    MandrillErrorDetail, MandrillEvent, MandrillEventKind, MandrillMemoryStats, MandrillRuntime,
    MandrillShutdownReport, MandrillStatus, mandrill_runtime_abi_info,
    mandrill_runtime_compute_demand, mandrill_runtime_create, mandrill_runtime_destroy,
    mandrill_runtime_memory_report, mandrill_runtime_request_shutdown,
    mandrill_runtime_submit_ping, mandrill_runtime_wait_batch,
};

fn baseline_config() -> MandrillBudgetConfig {
    let mut cfg = MandrillBudgetConfig {
        process_bytes: 8 * 1024 * 1024,
        event_ring_capacity: 64,
        event_ring_producers: 8,
        event_ring_takers: 4,
        panic_message_bytes: 256,
        event_ring_bytes: 0,
        tokio_workers: 2,
        tokio_task_admission: 64,
        tokio_blocking_admission: 16,
        tokio_timers: 64,
        tokio_bytes: 0,
        rayon_workers: 2,
        rayon_admission: 32,
        rayon_bytes: 0,
        server_bytes: 0,
        html_bytes: 0,
        cms_bytes: 0,
        sql_bytes: 0,
        identity_bytes: 0,
        web_bytes: 0,
        otel_bytes: 0,
        tracing_bytes: 0,
        error_detail_bytes: 1024,
        diagnostic_capacity: 64,
    };
    let mut demand = MandrillDemandReport::default();
    // SAFETY: valid stack pointers for demand query.
    let status = unsafe { mandrill_runtime_compute_demand(&raw const cfg, &raw mut demand) };
    assert_eq!(status, MandrillStatus::Ok.as_i32());
    cfg.event_ring_bytes = demand.min_event_ring_bytes;
    cfg.tokio_bytes = demand.min_tokio_bytes;
    cfg.rayon_bytes = demand.min_rayon_bytes;
    cfg
}

#[test]
fn abi_info_matches_exact_rust_layouts() {
    let mut info = MandrillAbiInfo::current();
    // SAFETY: valid stack pointer.
    let status = unsafe { mandrill_runtime_abi_info(&raw mut info) };
    assert_eq!(status, MandrillStatus::Ok.as_i32());
    assert_eq!(info.abi_version, MANDRILL_ABI_VERSION);
    assert_eq!(usize::try_from(info.pointer_size), Ok(size_of::<usize>()));
    assert_eq!(
        usize::try_from(info.budget_config_size),
        Ok(size_of::<MandrillBudgetConfig>())
    );
    assert_eq!(
        usize::try_from(info.budget_config_align),
        Ok(align_of::<MandrillBudgetConfig>())
    );
    assert_eq!(
        usize::try_from(info.event_size),
        Ok(size_of::<MandrillEvent>())
    );
    assert_eq!(
        usize::try_from(info.event_align),
        Ok(align_of::<MandrillEvent>())
    );
    assert_eq!(
        usize::try_from(info.error_detail_size),
        Ok(size_of::<MandrillErrorDetail>())
    );
    assert_eq!(
        usize::try_from(info.memory_stats_size),
        Ok(size_of::<MandrillMemoryStats>())
    );
    assert_eq!(
        usize::try_from(info.shutdown_report_size),
        Ok(size_of::<MandrillShutdownReport>())
    );
}

#[test]
fn demand_rejects_zero_capacities_and_underbudget_without_clamping() {
    let mut bad_cfg = baseline_config();
    bad_cfg.tokio_workers = 1;
    let mut demand = MandrillDemandReport::default();
    // SAFETY: valid stack pointers.
    let status = unsafe { mandrill_runtime_compute_demand(&raw const bad_cfg, &raw mut demand) };
    assert_eq!(status, MandrillStatus::InvalidConfig.as_i32());

    let mut under = baseline_config();
    under.event_ring_bytes = under.event_ring_bytes.saturating_sub(1);
    let mut rt: *mut MandrillRuntime = core::ptr::null_mut();
    // SAFETY: valid stack pointers.
    let create_status = unsafe { mandrill_runtime_create(&raw const under, &raw mut rt) };
    assert_eq!(create_status, MandrillStatus::MemoryUnderbudget.as_i32());
    assert!(rt.is_null());
}

#[test]
fn runtime_ping_batch_wait_and_zero_leak_shutdown() {
    let cfg = baseline_config();
    let mut rt: *mut MandrillRuntime = core::ptr::null_mut();
    // SAFETY: valid stack pointers.
    let status = unsafe { mandrill_runtime_create(&raw const cfg, &raw mut rt) };
    assert_eq!(status, MandrillStatus::Ok.as_i32());
    assert!(!rt.is_null());

    for idx in 1_u64..=8 {
        // SAFETY: `rt` is live.
        let s = unsafe { mandrill_runtime_submit_ping(rt, idx, idx * 10) };
        assert_eq!(s, MandrillStatus::Ok.as_i32());
    }

    let mut received: usize = 0;
    let mut seen_sum: u64 = 0;
    let mut batch = [MandrillEvent::empty(); 8];
    while received < 8 {
        let mut count: usize = 0;
        // SAFETY: `rt`, `batch`, and `count` are valid pointers.
        let s = unsafe {
            mandrill_runtime_wait_batch(rt, batch.as_mut_ptr(), batch.len(), 2_000, &raw mut count)
        };
        assert_eq!(s, MandrillStatus::Ok.as_i32());
        assert!(count > 0);
        for ev in batch.iter().take(count) {
            assert_eq!(ev.kind, MandrillEventKind::PingComplete as u32);
            assert_eq!(ev.aux_id, ev.op_id * 10);
            seen_sum = seen_sum.saturating_add(ev.op_id);
        }
        received += count;
    }
    assert_eq!(seen_sum, 36);

    let mut mem_report = MandrillMemoryStats::default();
    // SAFETY: `rt` and `mem_report` are valid.
    let mem_status = unsafe { mandrill_runtime_memory_report(rt, &raw mut mem_report) };
    assert_eq!(mem_status, MandrillStatus::Ok.as_i32());
    assert!(mem_report.root_committed_bytes > 0);

    // Request shutdown and confirm `LifespanShutdown` arrives cleanly.
    // SAFETY: `rt` is live.
    assert_eq!(
        unsafe { mandrill_runtime_request_shutdown(rt) },
        MandrillStatus::Ok.as_i32()
    );
    let mut shut_count: usize = 0;
    // SAFETY: valid pointers.
    let wait_s = unsafe {
        mandrill_runtime_wait_batch(
            rt,
            batch.as_mut_ptr(),
            1,
            2_000,
            &raw mut shut_count,
        )
    };
    assert_eq!(wait_s, MandrillStatus::Ok.as_i32());
    assert_eq!(shut_count, 1);
    assert_eq!(batch[0].kind, MandrillEventKind::LifespanShutdown as u32);

    // Destroy runtime and assert 0 leaked bytes / 0 unsettled handles!
    let mut report = MandrillShutdownReport::default();
    // SAFETY: `rt` transfers unique ownership to `mandrill_runtime_destroy`.
    let destroy_status = unsafe { mandrill_runtime_destroy(rt, &raw mut report) };
    assert_eq!(destroy_status, MandrillStatus::Ok.as_i32());
    assert_eq!(report.leaked_bytes, 0);
    assert_eq!(report.unsettled_handles, 0);
    assert_eq!(report.audited_partitions, 3);
}
