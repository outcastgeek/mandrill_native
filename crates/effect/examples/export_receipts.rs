//! Export per-customer receipt totals from a caller-supplied receipt CSV.
//!
//! Run: `cargo +1.100.0 run -p effect --example export_receipts -- COUNTER.csv MOBILE.csv OUTPUT.csv`.
//! Each input file contains rows of `ticket,customer,cups,unit_cents`, with no header or quoted commas.
//! For `104,Maya,2,475` and `105,Lee,1,325`, output is `Lee,325` then `Maya,950`.
//! Two bounded workers read independent counter/mobile files and validate their rows.
//! CPU workers aggregate customer
//! totals; owned batches move between steps. The output must not already exist.

#[path = "support/program_memory.rs"]
mod program_memory;

pub mod cafe_support;
use cafe_support::Cafe;
use effect::{
    Effect, Exit, effect, effect_cpu, effect_for_each_concurrent, effect_try_blocking,
    effect_try_cpu,
};
use std::num::NonZeroUsize;
use std::{collections::BTreeMap, io::Write, path::PathBuf, sync::Arc};

/// Read a real batch, validate its records, calculate customer totals and write the export.
fn export(
    inputs: Arc<[Arc<PathBuf>]>,
    output: PathBuf,
    control: Arc<program_memory::ScopedExecution<Cafe, ExportError>>,
) -> Effect<usize, ExportError, Cafe> {
    let run_control = Arc::clone(&control);
    effect! {
        storage: &control.storage;
        let control = Arc::clone(&run_control);
        let inputs = inputs.clone();
        let output = output.clone();
        let read = |input: &Arc<PathBuf>| -> Effect<Arc<String>, ExportError, Cafe> {
            let input = Arc::clone(input);
            effect_try_blocking! {
                once; body: move |_| std::fs::read_to_string(input.as_ref()).map(Arc::new),
                on_error: ExportError::Io,
            }
        };
        let snapshots = effect_for_each_concurrent! {
            storage: &control.storage, execution: &control.execution,
            concurrency: NonZeroUsize::MIN.saturating_add(1), values: inputs.to_vec(), body: read,
        }?;
        let snapshots: Arc<[Arc<String>]> = snapshots.into();
        let parse = |csv: &Arc<String>| -> Effect<Vec<Receipt>, ExportError, Cafe> {
            let csv = Arc::clone(csv);
            effect_try_cpu! { once; body: move |_| read_receipts(&csv), }
        };
        let batches = effect_for_each_concurrent! {
            shared; storage: &control.storage, execution: &control.execution,
            concurrency: NonZeroUsize::MIN.saturating_add(1), values: snapshots, body: parse,
        }?;
        let totals = effect_cpu! {
            once;
            body |_cancel| {
                let mut totals = BTreeMap::<String, u128>::new();
                for receipt in batches.into_iter().flatten() {
                    *totals.entry(receipt.customer).or_default() +=
                        u128::from(receipt.cups) * u128::from(receipt.unit_cents);
                }
                totals
            },
        }?;
        effect_try_blocking! {
            once;
            body |_cancel| {
                let mut file = std::fs::File::options().write(true).create_new(true)
                    .open(output).map_err(ExportError::Io)?;
                for (customer, cents) in &totals {
                    writeln!(file, "{customer},{cents}").map_err(ExportError::Io)?;
                }
                file.sync_all().map_err(ExportError::Io)?;
                Ok(totals.len())
            },
        }?
    }
}
/// Validated business row; no Clone is needed to transfer a batch to its next worker.
struct Receipt {
    /// Customer receiving the invoice total.
    customer: String,
    /// Strict positive cup count; this width also bounds total arithmetic.
    cups: u16,
    /// Nonnegative unit price in integer cents.
    unit_cents: u32,
}
/// File failures remain distinct from malformed receipt rows.
#[derive(Debug)]
pub enum ExportError {
    /// Caller-funded execution refused before admitting the next operation.
    Memory(effect::memory::MemoryError),
    /// Original input/output file error.
    Io(std::io::Error),
    /// One-based line that does not match the declared receipt format.
    Row(#[doc = "Malformed receipt line."] usize),
}
/// Validate complete rows before any output file is created.
/// u16 cups and u32 cents summed over an addressable Vec fit u128 on this target.
fn read_receipts(csv: &str) -> Result<Vec<Receipt>, ExportError> {
    csv.lines()
        .enumerate()
        .map(|(index, line)| {
            let fields = line.split(',').collect::<Vec<_>>();
            let [number, customer, cups, unit_cents] = fields.as_slice() else {
                return Err(ExportError::Row(index + 1));
            };
            if number.is_empty() || customer.trim().is_empty() {
                return Err(ExportError::Row(index + 1));
            }
            let cups = cups
                .parse::<u16>()
                .ok()
                .filter(|cups| *cups > 0)
                .ok_or(ExportError::Row(index + 1))?;
            let unit_cents = unit_cents
                .parse::<u32>()
                .map_err(|_| ExportError::Row(index + 1))?;
            Ok(Receipt {
                customer: customer.trim().to_owned(),
                cups,
                unit_cents,
            })
        })
        .collect()
}
/// The caller selects the files; one R provides independent CPU and blocking execution.
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let backing = program_memory::initialize(64 * 1024 * 1024)?;
    let mut paths = std::env::args_os().skip(1).map(PathBuf::from);
    let counter = paths.next().ok_or("provide counter receipt CSV")?;
    let mobile = paths.next().ok_or("provide mobile receipt CSV")?;
    let output = paths.next().ok_or("provide new output CSV")?;
    assert!(
        paths.next().is_none(),
        "only COUNTER.csv MOBILE.csv OUTPUT.csv are accepted"
    );
    let inputs: Arc<[Arc<PathBuf>]> = [Arc::new(counter), Arc::new(mobile)].into();
    let activation_region = effect::memory::RegionId::named("cafe-activation");
    let activation_bytes = cafe_support::activation_capacity()
        .storage_bytes()?
        .checked_add(effect::memory::Bytes::new(32 * 1024))?;
    let activation_memory = effect::memory::MemoryPlan::new(
        activation_bytes,
        &[effect::memory::Partition {
            id: activation_region,
            capacity: activation_bytes,
        }],
    )?
    .metadata(activation_region)?
    .alignment(64)?
    .prepare_in(backing)?;
    let activation = std::sync::Arc::new(effect::cluster! {
        memory: &activation_memory,
        region: activation_region,
        store_capacity: cafe_support::activation_capacity(),
    }?);
    let _activation_memory = activation_memory.seal();
    let env: Arc<Cafe> = Cafe::open(
        (),
        NonZeroUsize::MIN.saturating_add(15),
        NonZeroUsize::MIN.saturating_add(3),
        activation,
    )?;
    let control = Arc::new(program_memory::scoped(
        backing,
        "receipt-export",
        ExportError::Memory,
    )?);
    let program = export(inputs, output.clone(), Arc::clone(&control));
    let result = futures_executor::block_on(
        program.run_with_frames(env.clone(), control.frames.try_clone()?),
    );
    env.base
        .finish()
        .map_err(|error| error.message().to_owned())?;
    match result {
        Exit::Success(customers) => {
            use std::io::Write;
            writeln!(
                std::io::stdout().lock(),
                "Exported {customers} customer totals to {}.",
                output.display()
            )?;
        }
        other
        @ (Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_)) => {
            return Err(format!("receipt export failed: {other:?}").into());
        }
    }
    Ok(())
}
