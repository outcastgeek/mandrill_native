//! Build script generating consumer-configured `BOOTSTRAP_BYTES` for `ProgramAllocator`.

use std::env;
use std::fs;
use std::path::PathBuf;

/// Minimal startup bootstrap capacity when `EFFECT_PROGRAM_ALLOCATOR_BOOTSTRAP_BYTES` is unset:
/// 4 × 16 KiB macOS ARM64 OS pages (1 page worst-case borrowed-slice alignment + 1 page
/// `MemoryPlan` control header + 2 pages usable pre-activation bootstrap storage).
const DEFAULT_BOOTSTRAP_BYTES: usize = 4 * 16_384;

#[allow(clippy::print_stdout)]
fn main() -> Result<(), Box<dyn std::error::Error>> {
    // Cargo build scripts communicate rerun directives over stdout.
    println!("cargo::rerun-if-env-changed=EFFECT_PROGRAM_ALLOCATOR_BOOTSTRAP_BYTES");
    let bootstrap_bytes = match env::var("EFFECT_PROGRAM_ALLOCATOR_BOOTSTRAP_BYTES") {
        Ok(raw) => raw.trim().parse::<usize>().map_err(|err| {
            format!("invalid EFFECT_PROGRAM_ALLOCATOR_BOOTSTRAP_BYTES={raw:?}: {err}")
        })?,
        Err(env::VarError::NotPresent) => DEFAULT_BOOTSTRAP_BYTES,
        Err(err @ env::VarError::NotUnicode(_)) => {
            return Err(
                format!("failed to read EFFECT_PROGRAM_ALLOCATOR_BOOTSTRAP_BYTES: {err}").into(),
            );
        }
    };
    if bootstrap_bytes == 0 {
        return Err("EFFECT_PROGRAM_ALLOCATOR_BOOTSTRAP_BYTES must be positive".into());
    }
    let out_dir = PathBuf::from(env::var_os("OUT_DIR").ok_or("missing OUT_DIR")?);
    let out_file = out_dir.join("bootstrap_config.rs");
    let contents = format!(
        "/// Consumer-selected static bootstrap capacity (`EFFECT_PROGRAM_ALLOCATOR_BOOTSTRAP_BYTES`).\n\
         pub const BOOTSTRAP_BYTES: usize = {bootstrap_bytes};\n"
    );
    fs::write(out_file, contents)?;
    Ok(())
}
