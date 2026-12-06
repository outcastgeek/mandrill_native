#[cfg(test)]
#[path = "../../../support/portable_cases.rs"]
/// Portable workflows reused by the Tokio host fixture.
mod portable;

#[cfg(test)]
#[path = "../../../support/task_cases.rs"]
/// Task cases supplied with an independent provider and driven by Tokio.
mod tasks;

#[cfg(test)]
#[path = "../../../support/parallel_cases.rs"]
/// Parallel effect operations exercised through the Tokio host.
mod parallel;

#[cfg(test)]
#[path = "../../../support/synchronization_cases.rs"]
/// Shared synchronization contracts exercised on Tokio.
mod synchronization;

#[cfg(test)]
#[path = "../../../support/queue_cases.rs"]
/// Scoped queue cases used to validate Tokio host composition.
mod queue;

#[cfg(test)]
#[path = "../../../support/job_cases.rs"]
/// Shared CPU, blocking, and async job cases.
mod jobs;

#[test]
/// Drives independent task-provider cases from the Tokio host.
fn independent_task_provider_composes_with_tokio_host() -> Result<(), std::io::Error> {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(TEST_HOST_WORKERS)
        .build()?;
    runtime.block_on(tasks::task_cases_in(process_backing())).map_err(std::io::Error::other)?;
    Ok(())
}

// The smallest worker count that exercises a multi-worker host. This is an
// explicit fixture configuration, with no core or application default implied.
#[cfg(test)]
/// Worker count used to configure the test host.
const TEST_HOST_WORKERS: usize = 2;

#[test]
/// Runs the portable workflows on the Tokio host with the same expected results.
fn same_workflows_on_tokio() -> Result<(), std::io::Error> {
    portable::assert_send_future(portable::workflow().run(std::sync::Arc::new(
        portable::Environment {
            offset: 1,
            ..portable::Environment::try_default().map_err(std::io::Error::other)?
        },
    )));
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(TEST_HOST_WORKERS)
        .enable_all()
        .build()?;
    runtime.block_on(portable::portable_cases(process_backing())).map_err(std::io::Error::other)?;
    Ok(())
}

#[test]
/// Drives parallel effect cases through Tokio's host executor.
fn parallel_operations_compose_with_tokio_host() -> Result<(), std::io::Error> {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(TEST_HOST_WORKERS)
        .build()?;
    runtime.block_on(parallel::parallel_cases_in(process_backing())).map_err(std::io::Error::other)?;
    Ok(())
}

#[test]
/// Drives shared synchronization cases through the Tokio host.
fn synchronization_composes_with_tokio_host() -> Result<(), std::io::Error> {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(TEST_HOST_WORKERS)
        .build()?;
    runtime.block_on(synchronization::synchronization_cases_in(process_backing())).map_err(std::io::Error::other)?;
    Ok(())
}

#[test]
/// Drives scoped queue cases through Tokio while retaining the external task provider.
fn queues_compose_with_tokio_host_and_external_task_provider() -> Result<(), std::io::Error> {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(TEST_HOST_WORKERS)
        .build()?;
    runtime.block_on(queue::queue_cases_in(process_backing())).map_err(std::io::Error::other)?;
    Ok(())
}

#[test]
/// Runs the shared mixed-job scenario through Tokio.
fn cpu_blocking_and_async_operations_compose_on_tokio_host() -> Result<(), std::io::Error> {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(TEST_HOST_WORKERS).build()?;
    runtime.block_on(jobs::job_cases_in(process_backing())).map_err(std::io::Error::other)?;
    Ok(())
}

#[cfg(test)]
#[global_allocator]
/// Provides process memory for the Tokio fixture's scoped execution regions.
static PROCESS_ALLOCATOR: fx::memory::ProgramAllocator =
    // Libtest can run six 32 MiB scope plans concurrently.
    fx::memory::ProgramAllocator::with_process_root(fx::memory::Bytes::new(256 * 1024 * 1024));

#[cfg(test)]
/// Gets the process region used to prepare the Tokio scenarios.
fn process_backing() -> &'static fx::memory::RegionAllocator<'static> {
    PROCESS_ALLOCATOR.active_region_allocator().expect("libtest process memory")
}
