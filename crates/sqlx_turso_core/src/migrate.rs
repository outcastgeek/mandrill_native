//! `SQLx` migration storage, file lifecycle, locking, and transactional application for Turso.

use std::{
    borrow::Cow,
    fmt,
    path::Path,
    str::FromStr,
    time::{Duration, Instant},
};

use futures_core::future::BoxFuture;
use sqlx_core::{
    connection::{ConnectOptions, Connection},
    error::Error,
    executor::Executor,
    migrate::{AppliedMigration, Migrate, MigrateDatabase, MigrateError, Migration},
    query::query,
    query_as::query_as,
    query_scalar::query_scalar,
    sql_str::AssertSqlSafe,
};

use crate::{
    Turso, TursoConnectOptions, TursoConnection, TursoDatabaseTarget,
    lifecycle::known_database_files,
};

impl MigrateDatabase for Turso {
    async fn create_database(url: &str) -> Result<(), Error> {
        let options = TursoConnectOptions::from_str(url)?.create_if_missing(true);

        if options.is_in_memory() {
            return Ok(());
        }

        let result = options.connect().await?.close().await;
        drop(options);
        result
    }

    fn database_exists(
        url: &str,
    ) -> impl std::future::Future<Output = Result<bool, Error>> + Send + '_ {
        futures_util::FutureExt::map(std::future::ready(url), |url| {
            let options = TursoConnectOptions::from_str(url)?;
            match options.target() {
                TursoDatabaseTarget::Memory { .. } => Ok(true),
                TursoDatabaseTarget::File(path) => Ok(path.exists()),
            }
        })
    }

    async fn drop_database(url: &str) -> Result<(), Error> {
        let options = TursoConnectOptions::from_str(url)?;

        match options.target() {
            TursoDatabaseTarget::Memory { .. } => Ok(()),
            TursoDatabaseTarget::File(path) => remove_known_database_files(path).await,
        }
    }

    async fn force_drop_database(url: &str) -> Result<(), Error> {
        Self::drop_database(url).await
    }
}

impl Migrate for TursoConnection {
    fn create_schema_if_not_exists<'e>(
        &'e mut self,
        schema_name: &'e str,
    ) -> BoxFuture<'e, Result<(), MigrateError>> {
        Box::pin(async move {
            self.begin_migration_operation();
            let result = async {
                let schema_name = SqliteIdentifier::parse(schema_name)?;
                let schema_version: Option<i64> = query_scalar(AssertSqlSafe(format!(
                    "PRAGMA {schema_name}.schema_version"
                )))
                .fetch_optional(&mut *self)
                .await?;

                if schema_version.is_some() {
                    return Ok(());
                }

                Err(MigrateError::CreateSchemasNotSupported(format!(
                    "cannot create new schema {schema_name}; creation of additional schemas in Turso requires attaching extra database files"
                )))
            }
            .await;
            finish_migration_operation(self, result).await
        })
    }

    fn ensure_migrations_table<'e>(
        &'e mut self,
        table_name: &'e str,
    ) -> BoxFuture<'e, Result<(), MigrateError>> {
        Box::pin(async move {
            self.begin_migration_operation();
            let result = async {
                let table_name = SqliteIdentifierPath::parse(table_name)?;
                self.execute(AssertSqlSafe(format!(
                    r"
CREATE TABLE IF NOT EXISTS {table_name} (
    version BIGINT PRIMARY KEY,
    description TEXT NOT NULL,
    installed_on TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    success BOOLEAN NOT NULL,
    checksum BLOB NOT NULL,
    execution_time BIGINT NOT NULL
);
                    "
                )))
                .await?;

                Ok(())
            }
            .await;
            finish_migration_operation(self, result).await
        })
    }

    fn dirty_version<'e>(
        &'e mut self,
        table_name: &'e str,
    ) -> BoxFuture<'e, Result<Option<i64>, MigrateError>> {
        Box::pin(async move {
            self.begin_migration_operation();
            let result = async {
                let table_name = SqliteIdentifierPath::parse(table_name)?;
                let row: Option<(i64,)> = query_as(AssertSqlSafe(format!(
                    "SELECT version FROM {table_name} WHERE success = false ORDER BY version LIMIT 1"
                )))
                .fetch_optional(&mut *self)
                .await?;

                Ok(row.map(|row| row.0))
            }
            .await;
            let dirty = finish_migration_operation(self, result).await?;
            if dirty.is_some() {
                self.release_migration_lock()?;
            }
            Ok(dirty)
        })
    }

    fn list_applied_migrations<'e>(
        &'e mut self,
        table_name: &'e str,
    ) -> BoxFuture<'e, Result<Vec<AppliedMigration>, MigrateError>> {
        Box::pin(async move {
            self.begin_migration_operation();
            let result = async {
                let table_name = SqliteIdentifierPath::parse(table_name)?;
                let rows: Vec<(i64, Vec<u8>)> = query_as(AssertSqlSafe(format!(
                    "SELECT version, checksum FROM {table_name} ORDER BY version"
                )))
                .fetch_all(&mut *self)
                .await?;

                Ok(rows
                    .into_iter()
                    .map(|(version, checksum)| AppliedMigration {
                        version,
                        checksum: checksum.into(),
                    })
                    .collect())
            }
            .await;
            finish_migration_operation(self, result).await
        })
    }

    fn lock(&mut self) -> BoxFuture<'_, Result<(), MigrateError>> {
        Box::pin(async move {
            self.acquire_migration_lock().await?;
            Ok(())
        })
    }

    fn unlock(&mut self) -> BoxFuture<'_, Result<(), MigrateError>> {
        Box::pin(async move {
            self.release_migration_lock()?;
            Ok(())
        })
    }

    fn apply<'e>(
        &'e mut self,
        table_name: &'e str,
        migration: &'e Migration,
    ) -> BoxFuture<'e, Result<Duration, MigrateError>> {
        Box::pin(async move {
            self.begin_migration_operation();
            let result = async {
                let table_name = SqliteIdentifierPath::parse(table_name)?;
                let start = Instant::now();

                let result = if migration.no_tx {
                    execute_migration(self, &table_name, migration).await
                } else {
                    let mut transaction = self.begin().await?;
                    match execute_migration(&mut transaction, &table_name, migration).await {
                        Ok(elapsed) => {
                            transaction.commit().await?;
                            Ok(elapsed)
                        }
                        Err(error) => {
                            drop(transaction);
                            Err(error)
                        }
                    }
                };

                if let Err(error) = result {
                    insert_migration_row(self, &table_name, migration, false).await?;
                    return Err(error);
                }

                let elapsed = start.elapsed();

                let _ = query(AssertSqlSafe(format!(
                    r"
UPDATE {table_name}
SET execution_time = ?1
WHERE version = ?2
                    "
                )))
                .bind(i64::try_from(elapsed.as_nanos()).unwrap_or(i64::MAX))
                .bind(migration.version)
                .execute(&mut *self)
                .await?;

                Ok(elapsed)
            }
            .await;
            finish_migration_operation(self, result).await
        })
    }

    fn revert<'e>(
        &'e mut self,
        table_name: &'e str,
        migration: &'e Migration,
    ) -> BoxFuture<'e, Result<Duration, MigrateError>> {
        Box::pin(async move {
            self.begin_migration_operation();
            let result = async {
                let table_name = SqliteIdentifierPath::parse(table_name)?;
                let start = Instant::now();

                if migration.no_tx {
                    revert_migration(self, &table_name, migration).await?;
                } else {
                    revert_transaction(self.begin().await?, &table_name, migration).await?;
                }

                Ok(start.elapsed())
            }
            .await;
            finish_migration_operation(self, result).await
        })
    }

    fn skip<'e>(
        &'e mut self,
        table_name: &'e str,
        migration: &'e Migration,
    ) -> BoxFuture<'e, Result<(), MigrateError>> {
        Box::pin(async move {
            self.begin_migration_operation();
            let result = async {
                let table_name = SqliteIdentifierPath::parse(table_name)?;
                let _ = query(AssertSqlSafe(format!(
                    r"
INSERT INTO {table_name} ( version, description, success, checksum, execution_time )
VALUES ( ?1, ?2, TRUE, ?3, -1 )
                    "
                )))
                .bind(migration.version)
                .bind(&*migration.description)
                .bind(&*migration.checksum)
                .execute(&mut *self)
                .await?;

                Ok(())
            }
            .await;
            finish_migration_operation(self, result).await
        })
    }
}

/// End the operation and release its migration lock when execution failed.
fn finish_migration_operation<'a, T: 'a>(
    connection: &'a mut TursoConnection,
    result: Result<T, MigrateError>,
) -> impl std::future::Future<Output = Result<T, MigrateError>> + 'a {
    futures_util::FutureExt::map(
        std::future::ready((connection, result)),
        |(connection, result)| {
            connection.end_migration_operation();
            if result.is_err() {
                connection.release_migration_lock()?;
            }
            result
        },
    )
}

/// Remove the database and its known sidecars, tolerating files already absent.
async fn remove_known_database_files(path: &Path) -> Result<(), Error> {
    for file in known_database_files(path) {
        match tokio::fs::remove_file(file).await {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(Error::Io(error)),
        }
    }

    Ok(())
}

/// Execute the migration SQL and mark its version as applied after successful execution.
async fn execute_migration(
    conn: &mut TursoConnection,
    table_name: &SqliteIdentifierPath<'_>,
    migration: &Migration,
) -> Result<(), MigrateError> {
    let _ = conn
        .execute(migration.sql.clone())
        .await
        .map_err(|error| MigrateError::ExecuteMigration(error, migration.version))?;

    insert_migration_row(conn, table_name, migration, true).await?;

    Ok(())
}

/// Write the version, checksum, and success flag to the validated migration table.
async fn insert_migration_row(
    conn: &mut TursoConnection,
    table_name: &SqliteIdentifierPath<'_>,
    migration: &Migration,
    success: bool,
) -> Result<(), MigrateError> {
    let _ = query(AssertSqlSafe(format!(
        r"
INSERT OR REPLACE INTO {table_name} ( version, description, success, checksum, execution_time )
VALUES ( ?1, ?2, ?3, ?4, -1 )
        "
    )))
    .bind(migration.version)
    .bind(&*migration.description)
    .bind(success)
    .bind(&*migration.checksum)
    .execute(conn)
    .await?;

    Ok(())
}

/// Revert the migration within the supplied transaction and commit on success.
async fn revert_transaction(
    mut transaction: sqlx_core::transaction::Transaction<'_, Turso>,
    table_name: &SqliteIdentifierPath<'_>,
    migration: &Migration,
) -> Result<(), MigrateError> {
    revert_migration(&mut transaction, table_name, migration).await?;
    transaction.commit().await?;
    Ok(())
}

/// Execute the revert SQL and remove the version from the migration table.
async fn revert_migration(
    conn: &mut TursoConnection,
    table_name: &SqliteIdentifierPath<'_>,
    migration: &Migration,
) -> Result<(), MigrateError> {
    let _ = conn
        .execute(migration.sql.clone())
        .await
        .map_err(|error| MigrateError::ExecuteMigration(error, migration.version))?;

    let _ = query(AssertSqlSafe(format!(
        r"
DELETE FROM {table_name}
WHERE version = ?1
        "
    )))
    .bind(migration.version)
    .execute(conn)
    .await?;

    Ok(())
}

#[derive(Debug, Eq, PartialEq)]
/// Validated identifier component formatted with `SQLite` double-quote escaping.
struct SqliteIdentifier<'a>(
    /// Validated component text borrowed when unescaped or owned when unescaping doubled quotes.
    Cow<'a, str>,
);

impl<'a> SqliteIdentifier<'a> {
    /// Parse exactly one complete identifier component.
    fn parse(value: &'a str) -> Result<Self, MigrateError> {
        let (identifier, rest) = Self::parse_prefix(value, value)?;
        if !rest.is_empty() {
            return Err(invalid_identifier(value));
        }

        Ok(identifier)
    }

    /// Read an identifier component and return the unconsumed suffix.
    fn parse_prefix(value: &'a str, original: &str) -> Result<(Self, &'a str), MigrateError> {
        if let Some(quoted) = value.strip_prefix('"') {
            return Self::parse_quoted_prefix(quoted, original);
        }

        Self::parse_bare_prefix(value, original)
    }

    /// Parse an unquoted identifier using the restricted ASCII name grammar.
    fn parse_bare_prefix(value: &'a str, original: &str) -> Result<(Self, &'a str), MigrateError> {
        let bytes = value.as_bytes();
        let Some(&first) = bytes.first() else {
            return Err(invalid_identifier(original));
        };

        if !is_identifier_start(first) {
            return Err(invalid_identifier(original));
        }

        let end = bytes
            .iter()
            .skip(1)
            .position(|&byte| !is_identifier_continue(byte))
            .map_or(bytes.len(), |offset| offset + 1);
        let (head, rest) = value.split_at(end);
        Ok((Self(Cow::Borrowed(head)), rest))
    }

    /// Parse a double-quoted identifier and interpret doubled quotes as a literal quote.
    fn parse_quoted_prefix(
        value: &'a str,
        original: &str,
    ) -> Result<(Self, &'a str), MigrateError> {
        let mut owned: Option<String> = None;
        let mut chunk_start = 0;
        let mut bytes = value.as_bytes().iter().copied().enumerate();

        while let Some((index, byte)) = bytes.next() {
            if byte != b'"' {
                continue;
            }

            let after_quote = index + 1;
            if value.as_bytes().get(after_quote) == Some(&b'"') {
                let buffer = owned.get_or_insert_with(|| String::with_capacity(value.len()));
                let (before, _) = value.split_at(index);
                let (_, segment) = before.split_at(chunk_start);
                buffer.push_str(segment);
                buffer.push('"');
                let _ = bytes.next();
                chunk_start = after_quote + 1;
                continue;
            }

            let (_, rest) = value.split_at(after_quote);
            if let Some(mut buffer) = owned {
                let (before, _) = value.split_at(index);
                let (_, segment) = before.split_at(chunk_start);
                buffer.push_str(segment);
                if buffer.is_empty() {
                    return Err(invalid_identifier(original));
                }
                return Ok((Self(Cow::Owned(buffer)), rest));
            }

            if index == 0 {
                return Err(invalid_identifier(original));
            }
            let (identifier, _) = value.split_at(index);
            return Ok((Self(Cow::Borrowed(identifier)), rest));
        }

        Err(invalid_identifier(original))
    }
}

impl fmt::Display for SqliteIdentifier<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("\"")?;
        let mut rest = self.0.as_ref();
        while let Some(quote) = rest.find('"') {
            let (before, after) = rest.split_at(quote);
            f.write_str(before)?;
            f.write_str("\"\"")?;
            rest = after.strip_prefix('"').unwrap_or_default();
        }
        f.write_str(rest)?;
        f.write_str("\"")
    }
}

#[derive(Debug, Eq, PartialEq)]
/// Validated possibly schema-qualified identifier path for migration table SQL.
struct SqliteIdentifierPath<'a> {
    /// Optional leading schema qualifier.
    schema: Option<SqliteIdentifier<'a>>,
    /// Target migration table identifier.
    table: SqliteIdentifier<'a>,
}

impl<'a> SqliteIdentifierPath<'a> {
    /// Read a table identifier with at most one schema qualifier and reject trailing content.
    fn parse(value: &'a str) -> Result<Self, MigrateError> {
        let (first, rest) = SqliteIdentifier::parse_prefix(value, value)?;
        if let Some(next) = rest.strip_prefix('.') {
            let (second, remaining) = SqliteIdentifier::parse_prefix(next, value)?;
            if !remaining.is_empty() {
                return Err(invalid_identifier(value));
            }
            return Ok(Self {
                schema: Some(first),
                table: second,
            });
        }

        if !rest.is_empty() {
            return Err(invalid_identifier(value));
        }

        Ok(Self {
            schema: None,
            table: first,
        })
    }
}

impl fmt::Display for SqliteIdentifierPath<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if let Some(schema) = &self.schema {
            write!(f, "{schema}.")?;
        }
        write!(f, "{}", self.table)
    }
}

/// Recognize the ASCII alphabetic bytes and underscore accepted at the start of a bare name.
const fn is_identifier_start(byte: u8) -> bool {
    byte == b'_' || byte.is_ascii_alphabetic()
}

/// Recognize the ASCII alphanumeric bytes and underscore accepted after the first name byte.
const fn is_identifier_continue(byte: u8) -> bool {
    byte == b'_' || byte.is_ascii_alphanumeric()
}

/// Report a rejected migration table identifier through the configuration error channel.
fn invalid_identifier(value: &str) -> MigrateError {
    MigrateError::Execute(Error::Configuration(
        format!("invalid SQLite identifier `{value}`").into(),
    ))
}

#[cfg(test)]
/// Migration file lifecycle, lock isolation, journal quoting, and rollback contracts.
mod tests {
    use tokio::join;

    use std::{borrow::Cow, process};

    use sqlx_core::{
        connection::ConnectOptions,
        error::Error,
        migrate::{Migrate, MigrateDatabase, Migration, MigrationType, Migrator},
        query_scalar::query_scalar,
        sql_str::{AssertSqlSafe, SqlSafeStr},
    };

    use crate::{
        Turso, TursoConnectOptions, TursoPoolOptions, lifecycle::known_database_files,
        migrate::remove_known_database_files,
    };

    /// Schema-qualified journal name used by migration isolation and quoting contracts.
    const MIGRATIONS_TABLE: &str = "_sqlx_migrations";

    #[tokio::test]
    /// Verify detection and disposal of a file database and its recognized sidecars.
    async fn creates_checks_and_drops_file_database_with_known_sidecars() -> sqlx_core::Result<()> {
        let path = temp_database_path("lifecycle");
        remove_known_database_files(&path).await?;

        let url = database_url(&path);
        assert!(!Turso::database_exists(&url).await?);

        Turso::create_database(&url).await?;
        assert!(Turso::database_exists(&url).await?);

        for file in known_database_files(&path) {
            tokio::fs::write(file, b"sidecar").await?;
        }

        let file_name = path
            .file_name()
            .ok_or_else(|| Error::Protocol("test database path has no file name".to_owned()))?;
        let unrelated = path.with_file_name(format!("{}-not-known", file_name.to_string_lossy()));
        tokio::fs::write(&unrelated, b"keep").await?;

        Turso::force_drop_database(&url).await?;

        for file in known_database_files(&path) {
            assert!(!file.exists());
        }
        assert!(unrelated.exists());

        tokio::fs::remove_file(unrelated).await?;
        Ok(())
    }

    #[tokio::test]
    /// Verify journal publication and removal as migration steps apply and revert.
    async fn applies_lists_and_reverts_migrations() -> sqlx_core::Result<()> {
        let mut conn = TursoConnectOptions::new().connect().await?;
        conn.ensure_migrations_table(MIGRATIONS_TABLE).await?;

        let up = migration(
            1,
            "create widgets",
            MigrationType::ReversibleUp,
            "CREATE TABLE widgets(id INTEGER PRIMARY KEY, name TEXT NOT NULL); INSERT INTO widgets(name) VALUES ('one')",
        );
        let down = migration(
            1,
            "create widgets",
            MigrationType::ReversibleDown,
            "DROP TABLE widgets",
        );

        conn.apply(MIGRATIONS_TABLE, &up).await?;

        let applied = conn.list_applied_migrations(MIGRATIONS_TABLE).await?;
        assert_eq!(applied.len(), 1);
        assert_eq!(
            applied
                .first()
                .ok_or_else(|| Error::Protocol("migration was not recorded".to_owned()))?
                .version,
            1
        );

        let count: i64 = query_scalar("SELECT COUNT(*) FROM widgets")
            .fetch_one(&mut conn)
            .await?;
        assert_eq!(count, 1);

        conn.revert(MIGRATIONS_TABLE, &down).await?;
        assert!(
            conn.list_applied_migrations(MIGRATIONS_TABLE)
                .await?
                .is_empty()
        );

        Ok(())
    }

    #[tokio::test]
    /// Verify that migration steps can target a quoted, schema-qualified history table.
    async fn supports_quoted_schema_qualified_migration_table_name() -> sqlx_core::Result<()> {
        let mut conn = TursoConnectOptions::new().connect().await?;
        let migrations_table = r#""main"."sqlx migrations""#;
        conn.ensure_migrations_table(migrations_table).await?;

        let up = migration(
            10,
            "create quoted widgets",
            MigrationType::ReversibleUp,
            "CREATE TABLE quoted_widgets(id INTEGER PRIMARY KEY, name TEXT NOT NULL); INSERT INTO quoted_widgets(name) VALUES ('one')",
        );
        let down = migration(
            10,
            "create quoted widgets",
            MigrationType::ReversibleDown,
            "DROP TABLE quoted_widgets",
        );

        conn.apply(migrations_table, &up).await?;

        let applied = conn.list_applied_migrations(migrations_table).await?;
        assert_eq!(applied.len(), 1);
        assert_eq!(
            applied
                .first()
                .ok_or_else(|| Error::Protocol("migration was not recorded".to_owned()))?
                .version,
            10
        );

        let count: i64 = query_scalar("SELECT COUNT(*) FROM quoted_widgets")
            .fetch_one(&mut conn)
            .await?;
        assert_eq!(count, 1);

        conn.revert(migrations_table, &down).await?;
        assert!(
            conn.list_applied_migrations(migrations_table)
                .await?
                .is_empty()
        );

        Ok(())
    }

    #[tokio::test]
    /// Verify that a failed migration is recorded as dirty.
    async fn records_dirty_migration_on_failure() -> sqlx_core::Result<()> {
        let mut conn = TursoConnectOptions::new().connect().await?;
        conn.ensure_migrations_table(MIGRATIONS_TABLE).await?;

        let bad = migration(
            2,
            "bad migration",
            MigrationType::Simple,
            "CREATE TABLE broken(id INTEGER PRIMARY KEY); SELECT missing FROM broken",
        );

        let error = match conn.apply(MIGRATIONS_TABLE, &bad).await {
            Err(error) => error,
            Ok(_) => return Err(Error::Protocol("invalid migration succeeded".to_owned())),
        };
        assert!(matches!(
            error,
            sqlx_core::migrate::MigrateError::ExecuteMigration(_, 2)
        ));
        assert_eq!(conn.dirty_version(MIGRATIONS_TABLE).await?, Some(2));

        Ok(())
    }

    #[tokio::test]
    /// Verify stable migration ordering, idempotent reruns and history validation.
    async fn migrator_orders_is_idempotent_and_validates_history() -> sqlx_core::Result<()> {
        let pool = TursoPoolOptions::new()
            .max_connections(1)
            .connect_with(TursoConnectOptions::new())
            .await?;
        let migrator = Migrator::with_migrations(vec![
            migration(
                2,
                "seed widgets",
                MigrationType::Simple,
                "INSERT INTO widgets (id, name) VALUES (1, 'one')",
            ),
            migration(
                1,
                "create widgets",
                MigrationType::Simple,
                "CREATE TABLE widgets (id INTEGER PRIMARY KEY, name TEXT NOT NULL)",
            ),
        ]);

        migrator.run(&pool).await?;
        migrator.run(&pool).await?;
        let count: i64 = query_scalar("SELECT COUNT(*) FROM widgets")
            .fetch_one(&pool)
            .await?;
        assert_eq!(count, 1);

        let changed = Migrator::with_migrations(vec![
            migration(
                1,
                "create widgets",
                MigrationType::Simple,
                "CREATE TABLE widgets (id INTEGER PRIMARY KEY, name TEXT)",
            ),
            migration(
                2,
                "seed widgets",
                MigrationType::Simple,
                "INSERT INTO widgets (id, name) VALUES (1, 'one')",
            ),
        ]);
        assert!(matches!(
            changed.run(&pool).await,
            Err(sqlx_core::migrate::MigrateError::VersionMismatch(1))
        ));

        let mut missing = Migrator::with_migrations(vec![migration(
            2,
            "seed widgets",
            MigrationType::Simple,
            "INSERT INTO widgets (id, name) VALUES (1, 'one')",
        )]);
        assert!(matches!(
            missing.run(&pool).await,
            Err(sqlx_core::migrate::MigrateError::VersionMissing(1))
        ));
        missing.set_ignore_missing(true);
        missing.run(&pool).await?;

        pool.close().await;
        Ok(())
    }

    #[tokio::test]
    /// Verify serialization of competing migrators and lock release after refusal.
    async fn concurrent_migrators_serialize_and_error_releases_lock() -> sqlx_core::Result<()> {
        let path = temp_database_path("concurrent-lock");
        remove_known_database_files(&path).await?;
        let options = TursoConnectOptions::new()
            .filename(&path)
            .create_if_missing(true);
        let pool = TursoPoolOptions::new()
            .max_connections(2)
            .connect_with(options)
            .await?;

        let first = Migrator::with_migrations(vec![migration(
            1,
            "create locked widgets",
            MigrationType::Simple,
            "CREATE TABLE locked_widgets (id INTEGER PRIMARY KEY)",
        )]);
        let second = Migrator::with_migrations(vec![migration(
            1,
            "create locked widgets",
            MigrationType::Simple,
            "CREATE TABLE locked_widgets (id INTEGER PRIMARY KEY)",
        )]);
        let (first_result, second_result) = join!(first.run(&pool), second.run(&pool));
        first_result?;
        second_result?;

        let table_count: i64 = query_scalar(
            "SELECT COUNT(*) FROM sqlite_schema WHERE type = 'table' AND name = 'locked_widgets'",
        )
        .fetch_one(&pool)
        .await?;
        assert_eq!(table_count, 1);

        let changed = Migrator::with_migrations(vec![migration(
            1,
            "create locked widgets",
            MigrationType::Simple,
            "CREATE TABLE locked_widgets (id INTEGER PRIMARY KEY, value TEXT)",
        )]);
        assert!(matches!(
            changed.run(&pool).await,
            Err(sqlx_core::migrate::MigrateError::VersionMismatch(1))
        ));

        let unchanged = Migrator::with_migrations(vec![migration(
            1,
            "create locked widgets",
            MigrationType::Simple,
            "CREATE TABLE locked_widgets (id INTEGER PRIMARY KEY)",
        )]);
        tokio::time::timeout(std::time::Duration::from_secs(2), unchanged.run(&pool))
            .await
            .map_err(|_| Error::Protocol("migration lock was retained after error".to_owned()))??;

        pool.close().await;
        remove_known_database_files(&path).await?;
        Ok(())
    }

    #[tokio::test]
    /// Verify that malformed history table identifiers are rejected.
    async fn rejects_invalid_migration_table_identifier() -> sqlx_core::Result<()> {
        let mut conn = TursoConnectOptions::new().connect().await?;

        let error = match conn
            .ensure_migrations_table("_sqlx_migrations; DROP TABLE users")
            .await
        {
            Err(error) => error,
            Ok(()) => {
                return Err(Error::Protocol(
                    "invalid migration table identifier succeeded".to_owned(),
                ));
            }
        };

        assert!(error.to_string().contains("invalid SQLite identifier"));

        Ok(())
    }

    #[test]
    /// Verify component parsing and canonical escaping of quoted identifier paths.
    fn parses_and_escapes_quoted_identifier_paths() -> sqlx_core::Result<()> {
        let path = super::SqliteIdentifierPath::parse(r#""main"."migration ""audit""""#)
            .map_err(Error::config)?;

        assert_eq!(path.to_string(), r#""main"."migration ""audit""""#);
        Ok(())
    }

    /// Construct a fixture migration with borrowed SQL and known transaction behavior.
    fn migration(
        version: i64,
        description: &'static str,
        migration_type: MigrationType,
        sql: &'static str,
    ) -> Migration {
        Migration::new(
            version,
            Cow::Borrowed(description),
            migration_type,
            AssertSqlSafe(sql).into_sql_str(),
            false,
        )
    }

    /// Generate the fixture database path from the test name and process identifier.
    fn temp_database_path(name: &str) -> std::path::PathBuf {
        std::env::temp_dir().join(format!("sqlx-turso-migrate-{name}-{}.db", process::id()))
    }

    /// Create the connection URL that opens or creates the fixture database.
    fn database_url(path: &std::path::Path) -> String {
        format!("turso://{}?mode=rwc", path.display())
    }
}
