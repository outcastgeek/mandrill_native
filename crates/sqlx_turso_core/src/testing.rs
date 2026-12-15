//! Process-scoped database creation and cleanup for the `SQLx` test attribute.

use std::path::PathBuf;

use sqlx_core::{
    error::Error,
    pool::PoolOptions,
    testing::{FixtureSnapshot, TestArgs, TestContext, TestSupport},
};

use crate::{Turso, TursoConnectOptions, TursoConnection, lifecycle::known_database_files};

/// Subdirectory beneath `std::env::temp_dir()` isolating `#[sqlx::test]` databases by process.
const TEST_DATABASE_SUBDIR: &str = "sqlx-turso-test-dbs";
/// Optional environment variable overriding the base directory for `#[sqlx::test]` databases.
const TEST_DATABASE_ROOT_ENV: &str = "SQLX_TURSO_TEST_DB_ROOT";

impl TestSupport for Turso {
    async fn test_context(args: &TestArgs) -> Result<TestContext<Self>, Error> {
        let path = test_database_path(args.test_path);
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        remove_database_files(&path).await?;

        Ok(TestContext {
            connect_opts: TursoConnectOptions::new()
                .filename(&path)
                .create_if_missing(true),
            pool_opts: PoolOptions::new(),
            db_name: path.to_string_lossy().into_owned(),
        })
    }

    async fn cleanup_test(db_name: &str) -> Result<(), Error> {
        remove_database_files(&PathBuf::from(db_name)).await
    }

    fn cleanup_test_dbs() -> impl std::future::Future<Output = Result<Option<usize>, Error>> + Send
    {
        futures_util::FutureExt::map(std::future::ready(()), |()| {
            match std::fs::remove_dir_all(test_database_root()) {
                Ok(()) => Ok(None),
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
                Err(error) => Err(Error::Io(error)),
            }
        })
    }

    fn snapshot(
        conn: &mut TursoConnection,
    ) -> impl std::future::Future<Output = Result<FixtureSnapshot<Self>, Error>> + Send + '_ {
        futures_util::FutureExt::map(std::future::ready(conn), |_| {
            Err(Error::Protocol(
                "SQLx fixture snapshot construction is not exposed by sqlx-core 0.9.0".to_owned(),
            ))
        })
    }

    fn db_name(args: &TestArgs) -> String {
        test_database_path(args.test_path)
            .to_string_lossy()
            .into_owned()
    }
}

/// Derive a process-scoped database filename from the `SQLx` test path.
fn test_database_path(test_path: &str) -> PathBuf {
    let mut path = test_database_root();
    for segment in test_path.split("::") {
        path.push(segment);
    }
    path.set_extension("db");
    path
}

/// Resolve the shared base directory for test databases from `SQLX_TURSO_TEST_DB_ROOT` or `std::env::temp_dir()`.
fn test_database_base_root() -> PathBuf {
    std::env::var_os(TEST_DATABASE_ROOT_ENV)
        .filter(|value| !value.is_empty())
        .map_or_else(
            || std::env::temp_dir().join(TEST_DATABASE_SUBDIR),
            PathBuf::from,
        )
}

/// Select the current process's isolated directory beneath the shared test root.
fn test_database_root() -> PathBuf {
    test_database_base_root().join(std::process::id().to_string())
}

/// Remove known database sidecars while preserving unrelated files and directories.
fn remove_database_files(
    path: &std::path::Path,
) -> impl std::future::Future<Output = Result<(), Error>> + Send + '_ {
    futures_util::FutureExt::map(std::future::ready(path), |path| {
        for file in known_database_files(path) {
            match std::fs::remove_file(file) {
                Ok(()) => {}
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                Err(error) => return Err(Error::Io(error)),
            }
        }
        Ok(())
    })
}

#[cfg(test)]
/// Process-isolated test database naming and cleanup contracts.
mod tests {
    use sqlx_core::testing::TestSupport;

    use super::{Turso, test_database_base_root, test_database_path, test_database_root};

    #[test]
    /// Derive a process-scoped database filename from the `SQLx` test path.
    fn test_database_paths_are_scoped_to_the_current_process() {
        let root = test_database_root();
        assert_eq!(
            root,
            test_database_base_root().join(std::process::id().to_string())
        );
        assert!(test_database_path("module::test").starts_with(root));
    }

    #[tokio::test]
    /// Verify that bulk cleanup leaves directories belonging to other processes untouched.
    async fn bulk_cleanup_preserves_other_process_directories() -> sqlx_core::Result<()> {
        let current_root = test_database_root();
        let sibling_root =
            test_database_base_root().join(format!("other-process-{}", std::process::id()));
        tokio::fs::create_dir_all(&current_root).await?;
        tokio::fs::create_dir_all(&sibling_root).await?;
        tokio::fs::write(current_root.join("owned.db"), b"owned").await?;
        tokio::fs::write(sibling_root.join("unrelated.db"), b"unrelated").await?;

        <Turso as TestSupport>::cleanup_test_dbs().await?;

        assert!(!current_root.exists());
        assert!(sibling_root.join("unrelated.db").exists());
        tokio::fs::remove_dir_all(sibling_root).await?;
        Ok(())
    }
}
