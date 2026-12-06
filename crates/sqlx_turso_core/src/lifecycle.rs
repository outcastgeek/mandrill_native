//! Known file and sidecar names shared by migration and test database cleanup.

use std::path::{Path, PathBuf};

/// Enumerate the database and known WAL, sync, and migration-lock sidecar paths.
/// The iterator describes candidates; callers decide which existing files to remove.
pub fn known_database_files(path: &Path) -> impl Iterator<Item = PathBuf> + '_ {
    let base = path.as_os_str().to_string_lossy();

    [
        "",
        "-wal",
        "-shm",
        "-wal-tshm",
        "-wal-revert",
        "-info",
        "-changes",
        ".sqlx-migrate.lock",
    ]
    .into_iter()
    .map(move |suffix| PathBuf::from(format!("{base}{suffix}")))
}
