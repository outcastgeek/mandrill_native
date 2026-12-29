//! Append two customer receipts through one reusable, scope-owned receipt-book file.
//!
//! Run: `cargo +1.100.0 run -p effect --example write_receipt_book -- OUTPUT.csv`.
//! Input: Maya's 950-cent receipt and Lee's 325-cent receipt. Output is those two
//! CSV rows. One pooled file stays open between appends; one permit per outlet
//! prevents overlapping writes, and scope close flushes and closes the file.
pub mod cafe_support;
#[path = "support/program_memory.rs"]
mod program_memory;

use cafe_support::Cafe;
use effect::memory::{Bytes, MemoryError, PreparedMemory, RegionId};
use effect::{
    Effect, Exit, Pool, PreparedPoolSnapshots, PreparedPoolStorage, PreparedSemaphoreError, Scope,
    effect, effect_die, effect_permit, effect_scope, effect_try_blocking, memory, pool,
};
use std::num::NonZeroUsize;
use std::{fs::File, io::Write, path::PathBuf, sync::Arc};

const FILES: NonZeroUsize = NonZeroUsize::MIN;
const WAITERS: usize = 1;
const POPULATION_CALLS: NonZeroUsize = NonZeroUsize::MIN;
// The scope retains one finalizer for each receipt's lease until close.
const LEASE_CONTROLS: NonZeroUsize = NonZeroUsize::MIN.saturating_add(1);
const CLEANUP_OUTCOMES: NonZeroUsize = NonZeroUsize::MIN.saturating_add(2);
const CLEANUP_ENTRIES: usize = 4;
const BOOK_REGION: RegionId = RegionId::named("book");

fn append_receipts(
    files: Pool<File, BookError>,
    shared_scope: Arc<Scope<BookError>>,
    control: &Arc<program_memory::ScopedExecution<Cafe, BookError>>,
) -> Effect<(), BookError, Cafe> {
    effect! {
        storage: &control.storage;
        scopes: &control.scopes;
        let files = files.clone();
        let shared_scope = Arc::clone(&shared_scope);
        for receipt in ["104,Maya,950", "105,Lee,325"] {
            let lease_scope = match shared_scope.try_clone() {
                Ok(scope) => scope,
                Err(error) => {
                    effect_die! {
                        defect: effect::Defect::new(format!("clone receipt-book lease scope: {error:?}")),
                    }?
                }
            };
            let file = pool! { acquire; pool: files, scope: lease_scope, }?;
            let writing = match file.try_clone() {
                Ok(lease) => lease,
                Err(error) => {
                    effect_die! {
                        defect: effect::Defect::new(format!("clone receipt-book file lease: {error:?}")),
                    }?
                }
            };
            effect_try_blocking! {
                once; body: move |_| {
                    writing.with(|mut file| writeln!(file, "{receipt}"))
                        .map_err(BookError::Owner)?.map_err(BookError::Io)
                },
            }?;
            pool! { release; lease: file, }?;
        }
    }
}

/// The selected blocking provider acquires, writes and flushes the file.
fn write_book(
    path: Arc<PathBuf>,
    memory: Arc<PreparedMemory<'static>>,
    snapshots: Arc<PreparedPoolSnapshots<File, BookError>>,
    control: &Arc<program_memory::ScopedExecution<Cafe, BookError>>,
) -> Effect<(), BookError, Cafe> {
    let body_control = Arc::clone(control);
    effect_scope! {
        storage: &control.storage, execution: &control.execution,
        body: move |scope: Scope<BookError>| {
            let path = Arc::clone(&path);
            let memory = Arc::clone(&memory);
            let snapshots = Arc::clone(&snapshots);
            let body_control = Arc::clone(&body_control);
            let append_control = Arc::clone(&body_control);
            let shared_scope = Arc::new(scope);
            effect! {
                storage: &body_control.storage;
                scopes: &body_control.scopes;
                let shared_scope = Arc::clone(&shared_scope);
                let path = Arc::clone(&path);
                let memory = Arc::clone(&memory);
                let snapshots = Arc::clone(&snapshots);
                let append_control = Arc::clone(&append_control);
                let pool_scope = match shared_scope.try_clone() {
                    Ok(scope) => scope,
                    Err(error) => {
                        effect_die! {
                            defect: effect::Defect::new(format!("clone receipt-book pool scope: {error:?}")),
                        }?
                    }
                };
                let open = effect_try_blocking! {
                    body: move |_| File::options().write(true).create_new(true).open(path.as_ref()),
                    on_error: BookError::Io,
                };
                let files = pool! {
                    scope: pool_scope,
                    memory: PreparedPoolStorage {
                        memory: memory.clone(), region: BOOK_REGION, capacity: FILES,
                        waiters: WAITERS, population_calls: POPULATION_CALLS,
                        lease_controls: LEASE_CONTROLS, cleanup_outcomes: CLEANUP_OUTCOMES,
                        cleanup_entries: CLEANUP_ENTRIES, on_error: Arc::new(BookError::PoolAdmission),
                    },
                    idle_ttl: None,
                    create: open,
                    validate: |file: &File| {
                        let writable = file.metadata().is_ok();
                        effect::effect_sync! { body: move || writable, }
                    },
                    dispose: |file: File| effect_try_blocking! {
                        once; body: move |_| file.sync_all(), on_error: BookError::Io,
                    },
                }?;
                pool! { ensure_size; pool: files, target: FILES.get(), }?;
                let outlet = effect_permit! { partitioned_make; capacity: NonZeroUsize::MIN, };
                let append = append_receipts(files.clone(), shared_scope, &append_control);
                effect_permit! {
                    partitioned; semaphore: outlet, key: String::from("front-counter"), permits: NonZeroUsize::MIN,
                    on_error: BookError::Admission, body: append,
                }?;
                let reusable = pool! {
                    exists_idle; pool: files, memory: snapshots.clone(),
                    on_capacity |error| { BookError::Inspection(error) },
                    predicate |file: &File| { file.metadata().is_ok() },
                }?;
                assert!(reusable, "the pooled file must return after its append lease");
            }
        },
    }
}
/// Book I/O, checked ownership and outlet admission retain their original causes.
#[derive(Debug)]
pub enum BookError {
    /// Native file acquisition, write or flush failed.
    Io(std::io::Error),
    /// A checked file owner was unavailable.
    Owner(effect::Defect),
    /// Per-outlet admission failed.
    Admission(effect::SemaphoreError),
    /// Pool control, resource or observer admission failed.
    PoolAdmission(PreparedSemaphoreError),
    /// The idle inspection could not reserve its snapshot.
    Inspection(MemoryError),
}
/// The caller names a fresh book; the run returns only after its pooled file is closed.
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let backing = program_memory::initialize(64 * 1024 * 1024)?;
    let path = Arc::new(PathBuf::from(
        std::env::args_os()
            .nth(1)
            .ok_or("provide a new receipt book")?,
    ));
    let book_bytes = Pool::<File, BookError>::prepared_storage_bytes(
        FILES,
        WAITERS,
        POPULATION_CALLS,
        LEASE_CONTROLS,
        CLEANUP_OUTCOMES,
        CLEANUP_ENTRIES,
    )?
    .checked_add(PreparedPoolSnapshots::<File, BookError>::storage_bytes(
        NonZeroUsize::MIN,
        FILES,
    )?)?
    .checked_add(Bytes::new(32 * 1024))?; // Region allocator headers and alignment.
    let book_bytes = book_bytes
        .checked_add(cafe_support::activation_capacity().storage_bytes()?)?
        .checked_add(Bytes::new(16 * 1024))?;
    let metadata_bytes = Bytes::new(32 * 1024);
    let total = book_bytes
        .checked_add(metadata_bytes)?
        .checked_add(Bytes::new(4096))?;
    let memory = Arc::new(
        memory! {
            total: total, mode: prepared, metadata: metadata,
            partition metadata: metadata_bytes, partition book: book_bytes,
        }?
        .prepare_in(backing)?,
    );
    let snapshots = Arc::new(PreparedPoolSnapshots::prepare(
        &memory,
        BOOK_REGION,
        NonZeroUsize::MIN,
        FILES,
    )?);
    let activation = std::sync::Arc::new(effect::cluster! {
        memory: &memory,
        region: BOOK_REGION,
        store_capacity: cafe_support::activation_capacity(),
    }?);
    let env: Arc<Cafe> = Cafe::open(
        (),
        NonZeroUsize::MIN.saturating_add(15),
        NonZeroUsize::MIN.saturating_add(3),
        activation,
    )?;
    let control = Arc::new(program_memory::scoped(
        backing,
        "receipt-book",
        BookError::Inspection,
    )?);
    let program = write_book(Arc::clone(&path), memory, snapshots, &control);
    let result = futures_executor::block_on(
        program.run_with_frames(env.clone(), control.frames.try_clone()?),
    );
    env.base
        .finish()
        .map_err(|error| error.message().to_owned())?;
    match result {
        Exit::Success(()) => {
            writeln!(
                std::io::stdout().lock(),
                "Receipt book flushed and closed: {}.",
                path.display()
            )?;
        }
        other
        @ (Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_)) => {
            return Err(format!("receipt book failed: {other:?}").into());
        }
    }
    Ok(())
}
