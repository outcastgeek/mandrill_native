//! Offline `SQLx` metadata preparation with isolated staging and exact-content verification.
//!
//! The CLI forces macro recompilation, directs metadata into a sibling staging
//! directory, and replaces the destination only after Cargo succeeds.

use std::{
    borrow::Cow,
    collections::HashSet,
    env, fmt, fs,
    io::{self, Read, Write},
    path::{Path, PathBuf},
    process::{Command, ExitCode, ExitStatus},
};

use clap::{Args, CommandFactory, Parser, Subcommand};
use effect::memory::{Bytes, ProgramAllocator, StaticBootstrap};
use serde::Deserialize;

/// Static allocator capacity used before the process memory root is active.
const BOOTSTRAP_BYTES: usize = 256 * 1024;
/// Explicit process memory budget retained for the full CLI invocation.
const PROGRAM_MEMORY_BYTES: Bytes = Bytes::new(64 * 1024 * 1024);
/// Bootstrap backing available before command parsing and process-root activation.
static BOOTSTRAP: StaticBootstrap<BOOTSTRAP_BYTES> = StaticBootstrap::new();

#[global_allocator]
/// Allocator routing CLI allocations through bootstrap and then the active process root.
static GLOBAL: ProgramAllocator = ProgramAllocator::with_bootstrap(&BOOTSTRAP);

/// Activate process memory before parsing and map help, parse errors, and execution to exit codes.
fn main() -> ExitCode {
    let _memory = match GLOBAL.activate_process_root(PROGRAM_MEMORY_BYTES) {
        Ok(memory) => memory,
        Err(error) => {
            let _ = writeln!(
                io::stderr(),
                "error: failed to prepare program memory: {error}"
            );
            return ExitCode::FAILURE;
        }
    };
    match CommandLine::try_parse() {
        Ok(command) => match run(&command) {
            Ok(()) => ExitCode::SUCCESS,
            Err(error) => {
                let _ = writeln!(io::stderr(), "error: {error}");
                ExitCode::FAILURE
            }
        },
        Err(error) => {
            let exit_code = if error.use_stderr() {
                ExitCode::FAILURE
            } else {
                ExitCode::SUCCESS
            };

            let _ = error.print();
            exit_code
        }
    }
}

#[derive(Debug)]
/// CLI failures that borrow caller paths where possible and retain underlying IO/metadata causes.
enum CliError<'a> {
    Text(&'static str),
    Io(&'static str, io::Error),
    IoPath(&'static str, Cow<'a, Path>, io::Error),
    NotDirectory(&'a Path),
    OutOfDate(&'a Path),
    ReplaceMetadata(&'a Path, io::Error),
    CompareMetadata(&'a Path, CompareError),
    ChildStatus(&'static str, ExitStatus),
    MetadataUtf8(std::str::Utf8Error),
    MetadataJson(serde_json::Error),
}

impl fmt::Display for CliError<'_> {
    /// Format the failing operation, relevant path, and available causal diagnostic.
    fn fmt(&self, output: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Text(text) => output.write_str(text),
            Self::Io(action, error) => write!(output, "{action}: {error}"),
            Self::IoPath(action, path, error) => {
                write!(output, "{action} {}: {error}", path.display())
            }
            Self::NotDirectory(path) => write!(output, "{} is not a directory", path.display()),
            Self::OutOfDate(path) => write!(
                output,
                "prepared metadata in {} is out of date; run prepare without --check",
                path.display(),
            ),
            Self::ReplaceMetadata(path, error) => write!(
                output,
                "failed to replace {} with prepared metadata: {error}",
                path.display(),
            ),
            Self::CompareMetadata(path, error) => write!(
                output,
                "failed to compare prepared metadata in {}: {error}",
                path.display(),
            ),
            Self::ChildStatus(command, status) => write!(output, "{command} exited with {status}"),
            Self::MetadataUtf8(error) => {
                write!(output, "cargo metadata returned invalid UTF-8: {error}")
            }
            Self::MetadataJson(error) => write!(output, "failed to parse cargo metadata: {error}"),
        }
    }
}

/// Dispatch the selected command or print help when no subcommand was supplied.
fn run(command: &CommandLine) -> Result<(), CliError<'_>> {
    match &command.command {
        Some(CommandLineCommand::Prepare(prepare)) => prepare.run(),
        None => {
            let mut command = CommandLine::command();
            command
                .print_help()
                .map_err(|error| CliError::Io("failed to print help", error))?;
            io::stdout()
                .write_all(b"\n")
                .map_err(|error| CliError::Io("failed to print trailing newline", error))?;
            Ok(())
        }
    }
}

#[derive(Debug, Eq, Parser, PartialEq)]
#[command(version, about)]
/// Parsed top-level invocation retaining the optional preparation subcommand.
struct CommandLine {
    #[command(subcommand)]
    /// Selected subcommand, or absence when the invocation only prints help.
    command: Option<CommandLineCommand>,
}

#[derive(Debug, Eq, PartialEq, Subcommand)]
/// Supported CLI operation parsed by Clap.
enum CommandLineCommand {
    Prepare(Prepare),
}

#[derive(Args, Debug, Eq, PartialEq)]
/// Preparation options controlling database discovery, offline destination, and Cargo arguments.
struct Prepare {
    #[arg(short = 'D', long)]
    /// Optional database URL passed to checked-query compilation through the child environment.
    database_url: Option<String>,

    #[arg(long, default_value = ".sqlx")]
    /// Final offline metadata directory compared or replaced after successful compilation.
    offline_dir: PathBuf,

    #[arg(long)]
    /// Compare regenerated metadata without replacing the destination.
    check: bool,

    #[arg(last = true, value_name = "CARGO CHECK ARGS")]
    /// Arguments forwarded after the Cargo check subcommand.
    cargo_args: Vec<String>,
}

impl Prepare {
    /// Select Cargo from the environment and execute the preparation workflow.
    fn run(&self) -> Result<(), CliError<'_>> {
        let cargo = env::var("CARGO").map_or(Cow::Borrowed("cargo"), Cow::Owned);
        self.run_with_program(&cargo)
    }

    /// Compile into isolated metadata staging, then compare or commit after a successful child process.
    fn run_with_program(&self, cargo: &str) -> Result<(), CliError<'_>> {
        let workspace = PrepareWorkspace::create(&self.offline_dir)?;
        self.force_macro_recompile(cargo)?;
        let mut command = self.check_command(cargo, workspace.staging_dir());

        let status = command
            .status()
            .map_err(|error| CliError::Io("failed to run cargo check", error))?;

        if !status.success() {
            workspace.cleanup();
            return Err(CliError::ChildStatus("cargo check", status));
        }

        if self.check {
            let matches = workspace
                .matches_existing()
                .map_err(|error| CliError::CompareMetadata(&self.offline_dir, error))?;
            workspace.cleanup();

            if matches {
                Ok(())
            } else {
                Err(CliError::OutOfDate(&self.offline_dir))
            }
        } else {
            workspace
                .commit()
                .map_err(|error| CliError::ReplaceMetadata(&self.offline_dir, error))
        }
    }

    /// Build Cargo check with online macro metadata output directed to the supplied staging directory.
    fn check_command(&self, cargo: &str, offline_dir: &Path) -> Command {
        let mut command = Command::new(cargo);
        command.arg("check");
        if self.cargo_args.is_empty() {
            command.arg("--all-targets");
        } else {
            command.args(&self.cargo_args);
        }
        command
            .env("SQLX_OFFLINE_DIR", offline_dir)
            .env("SQLX_OFFLINE", "false");
        if let Some(database_url) = &self.database_url {
            command.env("DATABASE_URL", database_url);
        }
        command
    }

    /// Clean selected packages, or workspace members, so checked-query macros regenerate metadata.
    fn force_macro_recompile(&self, cargo: &str) -> Result<(), CliError<'static>> {
        let mut packages = packages_to_clean(&self.cargo_args).peekable();
        let mut command = Command::new(cargo);
        command.arg("clean");
        if packages.peek().is_none() {
            append_workspace_packages(cargo, &mut command)?;
        }
        for package in packages {
            command.args(["-p", package]);
        }

        let status = command
            .status()
            .map_err(|error| CliError::Io("failed to prepare macro recompilation", error))?;
        if status.success() {
            Ok(())
        } else {
            Err(CliError::ChildStatus("cargo clean", status))
        }
    }
}

#[derive(Deserialize)]
/// Borrowed subset of Cargo metadata needed to identify workspace package names.
struct CargoMetadata<'a> {
    #[serde(borrow)]
    /// Package records borrowed from the Cargo metadata response.
    packages: Vec<CargoPackage<'a>>,
    #[serde(borrow)]
    /// Workspace member IDs used to exclude dependency packages.
    workspace_members: Vec<CargoMember<'a>>,
}

#[derive(Deserialize)]
/// Package identity and name used to exclude dependency packages from macro recompilation.
struct CargoPackage<'a> {
    #[serde(borrow)]
    /// Cargo package identity used for workspace membership matching.
    id: Cow<'a, str>,
    #[serde(borrow)]
    /// Cargo package name selected for recompilation.
    name: Cow<'a, str>,
}

#[derive(Deserialize)]
#[serde(transparent)]
/// Transparent workspace-member package identifier borrowed from the metadata response.
struct CargoMember<'a>(
    /// The borrowed or owned identifier of a workspace member package.
    #[serde(borrow)]
    Cow<'a, str>,
);

/// Read Cargo workspace metadata and append member package selections to the clean command.
fn append_workspace_packages(cargo: &str, command: &mut Command) -> Result<(), CliError<'static>> {
    let output = Command::new(cargo)
        .args(["metadata", "--format-version=1", "--no-deps"])
        .output()
        .map_err(|error| CliError::Io("failed to inspect Cargo workspace packages", error))?;
    if !output.status.success() {
        return Err(CliError::ChildStatus("cargo metadata", output.status));
    }

    let metadata = std::str::from_utf8(&output.stdout).map_err(CliError::MetadataUtf8)?;
    for package in workspace_packages_from_metadata(metadata)? {
        command.args(["-p", package.as_ref()]);
    }
    Ok(())
}

/// Filter packages to workspace members and yield unique sorted names while borrowing JSON strings.
fn workspace_packages_from_metadata(
    metadata: &str,
) -> Result<impl Iterator<Item = Cow<'_, str>>, CliError<'static>> {
    let CargoMetadata {
        mut packages,
        workspace_members,
    } = serde_json::from_str(metadata).map_err(CliError::MetadataJson)?;
    let member_ids: HashSet<&str> = workspace_members
        .iter()
        .map(|member| member.0.as_ref())
        .collect();
    packages.retain(|package| member_ids.contains(package.id.as_ref()));
    packages.sort_unstable_by(|left, right| left.name.cmp(&right.name));
    packages.dedup_by(|left, right| left.name == right.name);
    if packages.is_empty() {
        return Err(CliError::Text(
            "cargo metadata returned no workspace packages",
        ));
    }
    Ok(packages.into_iter().map(|package| package.name))
}

/// Extract supported package-selection arguments from the forwarded Cargo check arguments.
fn packages_to_clean(cargo_args: &[String]) -> impl Iterator<Item = &str> {
    let mut arguments = cargo_args.iter();
    std::iter::from_fn(move || {
        while let Some(argument) = arguments.next() {
            if argument == "-p" || argument == "--package" {
                return arguments.next().map(String::as_str);
            }
            if let Some(package) = argument.strip_prefix("--package=") {
                return Some(package);
            }
        }
        None
    })
}

#[derive(Debug)]
/// Own temporary metadata staging while borrowing the requested final destination.
struct PrepareWorkspace<'path> {
    /// Borrowed final destination retained through comparison or commit.
    final_dir: &'path Path,
    /// Owned sibling directory containing regenerated metadata until commit or cleanup.
    staging_dir: PathBuf,
}

impl<'path> PrepareWorkspace<'path> {
    /// Validate the destination and create a fresh sibling staging directory without replacing existing metadata.
    fn create(final_dir: &'path Path) -> Result<Self, CliError<'path>> {
        validate_offline_dir(final_dir)?;

        if final_dir.exists() && !final_dir.is_dir() {
            return Err(CliError::NotDirectory(final_dir));
        }

        let parent = final_dir.parent().unwrap_or_else(|| Path::new("."));
        fs::create_dir_all(parent).map_err(|error| {
            CliError::IoPath(
                "failed to create parent directory",
                Cow::Borrowed(parent),
                error,
            )
        })?;

        let staging_dir = unique_sibling(final_dir, "tmp")
            .map_err(|error| CliError::Io("failed to select staging directory", error))?;
        if let Err(error) = fs::create_dir(&staging_dir) {
            return Err(CliError::IoPath(
                "failed to create staging directory",
                Cow::Owned(staging_dir),
                error,
            ));
        }

        Ok(Self {
            final_dir,
            staging_dir,
        })
    }

    /// Borrow the temporary destination passed to `SQLx` macro expansion.
    fn staging_dir(&self) -> &Path {
        &self.staging_dir
    }

    /// Compare file names and complete contents, draining every file so IO failures remain visible.
    fn matches_existing(&self) -> Result<bool, CompareError> {
        if !self.final_dir.is_dir() {
            return Ok(false);
        }

        let mut existing_names = Vec::new();
        for entry in fs::read_dir(self.final_dir)? {
            let entry = entry?;
            validate_file_entry(&entry)?;
            existing_names.push((entry.file_name(), false));
        }
        existing_names.sort_unstable_by(|left, right| left.0.cmp(&right.0));
        existing_names.dedup_by(|left, right| left.0 == right.0);

        let mut matches = true;
        let mut existing_path = self.final_dir.to_path_buf();
        let mut staged_path = self.staging_dir.clone();
        for entry in fs::read_dir(&self.staging_dir)? {
            let entry = entry?;
            validate_file_entry(&entry)?;
            let name = entry.file_name();
            staged_path.push(&name);
            let mut staged = fs::File::open(&staged_path)?;
            staged_path.pop();
            let unchecked = existing_names
                .binary_search_by(|(existing, _)| existing.cmp(&name))
                .ok()
                .and_then(|index| existing_names.get_mut(index))
                .filter(|(_, compared)| !*compared);
            if let Some((_, compared)) = unchecked {
                *compared = true;
                existing_path.push(name);
                let existing = fs::File::open(&existing_path)?;
                matches &= compare_files(existing, staged)?;
                existing_path.pop();
            } else {
                io::copy(&mut staged, &mut io::sink())?;
                matches = false;
            }
        }

        for (name, compared) in existing_names {
            if compared {
                continue;
            }
            matches = false;
            existing_path.push(name);
            io::copy(&mut fs::File::open(&existing_path)?, &mut io::sink())?;
            existing_path.pop();
        }
        Ok(matches)
    }

    /// Replace the destination by rename, restoring its backup if staging cannot be promoted.
    fn commit(self) -> io::Result<()> {
        let backup_dir = if self.final_dir.exists() {
            let path = unique_sibling(self.final_dir, "old")?;
            fs::rename(self.final_dir, &path)?;
            Some(path)
        } else {
            None
        };

        match fs::rename(&self.staging_dir, self.final_dir) {
            Ok(()) => {
                if let Some(backup_dir) = backup_dir {
                    fs::remove_dir_all(backup_dir)?;
                }
                Ok(())
            }
            Err(error) => {
                if let Some(backup_dir) = backup_dir {
                    let _ = fs::rename(backup_dir, self.final_dir);
                }

                Err(error)
            }
        }
    }

    /// Best-effort removal of temporary staging without touching existing offline metadata.
    fn cleanup(&self) {
        let _ = fs::remove_dir_all(&self.staging_dir);
    }
}

#[derive(Debug)]
/// Failure to read comparable metadata or discovery of an unsupported non-file entry.
enum CompareError {
    Io(io::Error),
    NonFile(PathBuf),
}

impl From<io::Error> for CompareError {
    /// Preserve a comparison's underlying I/O error.
    fn from(error: io::Error) -> Self {
        Self::Io(error)
    }
}

impl fmt::Display for CompareError {
    /// Show the lower-level I/O diagnostic or identify the unsupported entry by path.
    fn fmt(&self, output: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(error) => error.fmt(output),
            Self::NonFile(path) => write!(output, "{} contains a non-file entry", path.display()),
        }
    }
}

/// Require ordinary files so metadata comparison never traverses nested directories or symlinks.
fn validate_file_entry(entry: &fs::DirEntry) -> Result<(), CompareError> {
    if !entry.file_type()?.is_file() {
        return Err(CompareError::NonFile(entry.path()));
    }
    Ok(())
}

/// Compare complete file contents in fixed chunks, continuing reads after a mismatch to surface IO errors.
fn compare_files(mut existing: fs::File, mut staged: fs::File) -> io::Result<bool> {
    let mut left = [0; 8192];
    let mut right = [0; 8192];
    let mut matches = true;
    loop {
        let left_read = read_chunk(&mut existing, &mut left)?;
        let right_read = read_chunk(&mut staged, &mut right)?;
        if left_read == 0 && right_read == 0 {
            return Ok(matches);
        }
        let left = left.get(..left_read).ok_or_else(|| {
            io::Error::new(io::ErrorKind::InvalidData, "left read exceeded buffer")
        })?;
        let right = right.get(..right_read).ok_or_else(|| {
            io::Error::new(io::ErrorKind::InvalidData, "right read exceeded buffer")
        })?;
        matches &= left == right;
    }
}

/// Fill a comparison buffer up to EOF, retrying interrupted reads and reporting other failures.
fn read_chunk(file: &mut fs::File, mut space: &mut [u8]) -> io::Result<usize> {
    let capacity = space.len();
    while !space.is_empty() {
        match file.read(space) {
            Ok(0) => break,
            Ok(size) => {
                space = space.get_mut(size..).ok_or_else(|| {
                    io::Error::new(io::ErrorKind::InvalidData, "read exceeded buffer")
                })?;
            }
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
    Ok(capacity - space.len())
}

/// Reject empty, current-directory, and filesystem-root destinations before staging can replace anything.
fn validate_offline_dir(path: &Path) -> Result<(), CliError<'static>> {
    if path.as_os_str().is_empty() {
        return Err(CliError::Text("offline directory cannot be empty"));
    }

    if path == Path::new(".") {
        return Err(CliError::Text(
            "offline directory cannot be the current directory",
        ));
    }

    if path.parent().is_none() && path.has_root() {
        return Err(CliError::Text(
            "offline directory cannot be the filesystem root",
        ));
    }

    Ok(())
}

/// Select an unused sibling name with a process ID and checked attempt counter; does not create it.
fn unique_sibling(path: &Path, suffix: &str) -> io::Result<PathBuf> {
    let parent = path.parent().unwrap_or_else(|| Path::new("."));
    let name = path
        .file_name()
        .unwrap_or_else(|| std::ffi::OsStr::new("sqlx"))
        .to_string_lossy();

    let pid = std::process::id();

    let mut candidate = PathBuf::new();
    let mut attempt = 0_u64;
    loop {
        // A u32 PID and u64 attempt need at most 10 and 20 digits, respectively.
        let mut digits = [0; 1 + 10 + 1 + 20];
        let capacity = digits.len();
        let mut remaining = digits.as_mut_slice();
        write!(&mut remaining, "-{pid}-{attempt}")?;
        let used = capacity - remaining.len();
        let digits = digits.get(..used).ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::InvalidData,
                "formatted suffix exceeded buffer",
            )
        })?;
        let digits = std::str::from_utf8(digits)
            .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))?;

        candidate.push(parent);
        candidate.push(".");
        let filename = candidate.as_mut_os_string();
        filename.push(name.as_ref());
        filename.push(".");
        filename.push(suffix);
        filename.push(digits);
        if !candidate.exists() {
            return Ok(candidate);
        }
        candidate.as_mut_os_string().clear();
        attempt = attempt
            .checked_add(1)
            .ok_or_else(|| io::Error::other("temporary directory name space exhausted"))?;
    }
}

#[cfg(test)]
/// Cargo command construction and isolated offline metadata staging/commit contracts.
mod tests {
    use std::{borrow::Cow, ffi::OsStr, fs, process};

    use super::{
        CompareError, Prepare, PrepareWorkspace, packages_to_clean,
        workspace_packages_from_metadata,
    };

    #[test]
    /// Build Cargo check with online macro metadata output directed to the supplied staging directory.
    /// Check generated Cargo arguments and environment direct macro output to staging.
    fn check_command_uses_default_args_and_staging_dir() {
        let prepare = Prepare {
            database_url: Some("turso::memory:".to_owned()),
            offline_dir: ".sqlx".into(),
            check: false,
            cargo_args: Vec::new(),
        };

        let command = prepare.check_command("cargo-test", "target/offline-staging".as_ref());

        assert_eq!(command.get_program(), "cargo-test");
        assert!(command.get_args().eq(["check", "--all-targets"]));
        let envs = command
            .get_envs()
            .collect::<std::collections::BTreeMap<_, _>>();
        assert_eq!(envs.len(), 3);
        assert_eq!(
            envs[OsStr::new("SQLX_OFFLINE_DIR")],
            Some(OsStr::new("target/offline-staging"))
        );
        assert_eq!(envs[OsStr::new("SQLX_OFFLINE")], Some(OsStr::new("false")));
        assert_eq!(
            envs[OsStr::new("DATABASE_URL")],
            Some(OsStr::new("turso::memory:"))
        );
    }

    #[test]
    /// Check forwarded package selection determines which packages are cleaned.
    fn package_selection_matches_cargo_package_arguments() {
        let arguments = [
            "-p".to_owned(),
            "first".to_owned(),
            "--package=second".to_owned(),
            "--package".to_owned(),
            "third".to_owned(),
            "--all-targets".to_owned(),
        ];

        assert!(packages_to_clean(&arguments).eq(["first", "second", "third"]));
    }

    #[test]
    /// Check metadata filtering excludes dependencies and deduplicates workspace names.
    fn workspace_package_selection_uses_only_workspace_members() -> Result<(), String> {
        let metadata = r#"{
            "packages": [
                {"id": "path+file:///workspace#consumer@0.1.0", "name": "consumer"},
                {"id": "registry+https://example.invalid#index@1.0.0", "name": "dependency"},
                {"id": "path+file:///workspace/alpha#0.1.0", "name": "alpha"},
                {"id": "path+file:///workspace/nested#consumer@0.2.0", "name": "consumer"}
            ],
            "workspace_members": [
                "path+file:///workspace#consumer@0.1.0",
                "path+file:///workspace/\u0061lpha#0.1.0",
                "path+file:///workspace/nested#consumer@0.2.0"
            ]
        }"#;

        let mut packages =
            workspace_packages_from_metadata(metadata).map_err(|error| error.to_string())?;
        assert!(matches!(packages.next(), Some(Cow::Borrowed("alpha"))));
        assert!(matches!(packages.next(), Some(Cow::Borrowed("consumer"))));
        assert!(packages.next().is_none());
        Ok(())
    }

    #[test]
    /// Check destination metadata survives preparation until staging is explicitly committed.
    fn workspace_keeps_existing_dir_until_commit() -> Result<(), String> {
        let root = std::env::temp_dir().join(format!(
            "sqlx-turso-cli-{}-{}",
            process::id(),
            "workspace-keeps-existing"
        ));
        let final_dir = root.join(".sqlx");
        let old_file = final_dir.join("old.json");
        let new_file = "new.json";

        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&final_dir).map_err(|error| error.to_string())?;
        fs::write(&old_file, b"old").map_err(|error| error.to_string())?;

        let collision = root.join(format!("..sqlx.tmp-{}-0", process::id()));
        fs::create_dir(&collision).map_err(|error| error.to_string())?;
        let workspace = PrepareWorkspace::create(&final_dir).map_err(|error| error.to_string())?;
        assert_eq!(
            workspace.staging_dir(),
            root.join(format!("..sqlx.tmp-{}-1", process::id())),
        );
        fs::write(workspace.staging_dir().join(new_file), b"new")
            .map_err(|error| error.to_string())?;

        assert!(old_file.exists());
        workspace.commit().map_err(|error| error.to_string())?;

        assert!(!old_file.exists());
        assert!(final_dir.join(new_file).exists());

        let workspace = PrepareWorkspace::create(&final_dir).map_err(|error| error.to_string())?;
        fs::remove_dir(workspace.staging_dir()).map_err(|error| error.to_string())?;
        assert!(workspace.commit().is_err());
        assert_eq!(
            fs::read(final_dir.join(new_file)).map_err(|error| error.to_string())?,
            b"new"
        );

        let _ = fs::remove_dir_all(&root);
        Ok(())
    }

    #[test]
    /// Check abandoning staging leaves the original offline metadata intact.
    fn workspace_cleanup_preserves_existing_dir() -> Result<(), String> {
        let root = std::env::temp_dir().join(format!(
            "sqlx-turso-cli-{}-{}",
            process::id(),
            "workspace-cleanup"
        ));
        let final_dir = root.join(".sqlx");
        let old_file = final_dir.join("old.json");

        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&final_dir).map_err(|error| error.to_string())?;
        fs::write(&old_file, b"old").map_err(|error| error.to_string())?;

        let workspace = PrepareWorkspace::create(&final_dir).map_err(|error| error.to_string())?;
        let staging_dir = workspace.staging_dir().to_path_buf();
        workspace.cleanup();

        assert!(old_file.exists());
        assert!(!staging_dir.exists());

        let _ = fs::remove_dir_all(&root);
        Ok(())
    }

    #[test]
    /// Check metadata comparison catches filename, content, and entry-kind differences.
    fn workspace_check_compares_exact_metadata_contents() -> Result<(), String> {
        let root = std::env::temp_dir().join(format!(
            "sqlx-turso-cli-{}-{}",
            process::id(),
            "workspace-check"
        ));
        let final_dir = root.join(".sqlx");

        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&final_dir).map_err(|error| error.to_string())?;
        let mut metadata = [b'x'; 16_385];
        fs::write(final_dir.join("query.json"), metadata).map_err(|error| error.to_string())?;
        fs::write(final_dir.join("z.json"), b"last").map_err(|error| error.to_string())?;
        fs::write(final_dir.join("a.json"), b"first").map_err(|error| error.to_string())?;

        let workspace = PrepareWorkspace::create(&final_dir).map_err(|error| error.to_string())?;
        fs::write(workspace.staging_dir().join("a.json"), b"first")
            .map_err(|error| error.to_string())?;
        fs::write(workspace.staging_dir().join("query.json"), metadata)
            .map_err(|error| error.to_string())?;
        fs::write(workspace.staging_dir().join("z.json"), b"last")
            .map_err(|error| error.to_string())?;
        assert!(
            workspace
                .matches_existing()
                .map_err(|error| error.to_string())?
        );

        metadata[16_384] = b'y';
        fs::write(workspace.staging_dir().join("query.json"), metadata)
            .map_err(|error| error.to_string())?;
        assert!(
            !workspace
                .matches_existing()
                .map_err(|error| error.to_string())?
        );

        fs::remove_file(workspace.staging_dir().join("query.json"))
            .map_err(|error| error.to_string())?;
        fs::write(workspace.staging_dir().join("QUERY.json"), [b'x'; 16_385])
            .map_err(|error| error.to_string())?;
        assert!(
            !workspace
                .matches_existing()
                .map_err(|error| error.to_string())?
        );

        fs::create_dir(workspace.staging_dir().join("invalid"))
            .map_err(|error| error.to_string())?;
        assert!(
            matches!(workspace.matches_existing(), Err(CompareError::NonFile(path))
                if path == workspace.staging_dir().join("invalid"))
        );
        workspace.cleanup();

        let _ = fs::remove_dir_all(&root);
        Ok(())
    }
}
