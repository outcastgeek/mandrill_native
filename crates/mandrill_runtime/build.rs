//! Build script generating consumer-configured `BOOTSTRAP_BYTES` for `ProgramAllocator`.

use std::env;
use std::fs;
use std::io::{self, Write as _};
use std::path::PathBuf;

/// Minimal startup bootstrap capacity when `EFFECT_PROGRAM_ALLOCATOR_BOOTSTRAP_BYTES` is unset:
/// 16 x 16 KiB Apple Silicon OS pages (256 KiB, comfortably covering alignment, `MemoryPlan`
/// control header, and `libtest` harness descriptors for 60+ integration tests prior to
/// `ProgramAllocator` activation).
const DEFAULT_BOOTSTRAP_BYTES: usize = 16 * 16_384;

fn main() -> Result<(), Box<dyn std::error::Error>> {
    writeln!(
        io::stdout(),
        "cargo::rerun-if-env-changed=EFFECT_PROGRAM_ALLOCATOR_BOOTSTRAP_BYTES"
    )?;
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
    let formatted = format_usize_with_underscores(bootstrap_bytes);
    let contents = format!(
        "/// Consumer-selected static bootstrap capacity (`EFFECT_PROGRAM_ALLOCATOR_BOOTSTRAP_BYTES`).\n\
         pub const BOOTSTRAP_BYTES: usize = {formatted};\n"
    );
    fs::write(out_file, contents)?;
    Ok(())
}

fn format_usize_with_underscores(value: usize) -> String {
    let digits = value.to_string();
    let len = digits.len();
    let mut out = String::with_capacity(len + len / 3);
    for (idx, ch) in digits.chars().enumerate() {
        if idx > 0 && (len - idx).is_multiple_of(3) {
            out.push('_');
        }
        out.push(ch);
    }
    out
}
