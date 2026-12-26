//! Translate adapter options into local or synchronized native database handles.

use std::{io, path::Path};

use sqlx_core::error::Error;

#[cfg(feature = "sync")]
use crate::options::TursoRemoteEncryption;
use crate::{
    TursoDatabaseTarget, TursoExperimentalFeature, TursoSyncOptions, error::unsupported_sqlx,
    executor::map_turso_error_with_options, options::TursoConnectOptions,
};

/// Internal boundary that translates validated adapter options into native Turso databases.
pub struct TursoDriver;

/// Native connection and optional sync database ownership returned by driver initialization.
pub struct TursoDriverConnection {
    /// Initialized native connection returned with connection options already applied.
    pub(crate) raw: turso::Connection,
    #[cfg(feature = "sync")]
    /// Sync database owner retained alongside connections created from it.
    pub(crate) sync: Option<turso::sync::Database>,
}

impl TursoDriver {
    /// Open or reuse the selected database and apply connection PRAGMAs before publication.
    pub(crate) async fn connect(
        options: &TursoConnectOptions,
    ) -> Result<TursoDriverConnection, Error> {
        if let Some(database) = options.native_database() {
            let connection = database
                .connect()
                .map_err(|error| map_turso_error_with_options(error, options))?;
            Self::apply_connection_options(options, &connection, false).await?;
            return Ok(TursoDriverConnection {
                raw: connection,
                #[cfg(feature = "sync")]
                sync: None,
            });
        }

        #[cfg(feature = "sync")]
        if let Some(database) = options.native_sync_database() {
            let connection = database
                .connect()
                .await
                .map_err(|error| map_turso_error_with_options(error, options))?;
            Self::apply_connection_options(options, &connection, false).await?;
            return Ok(TursoDriverConnection {
                raw: connection,
                sync: Some(database),
            });
        }

        if let Some(sync) = options.sync_options() {
            return Self::connect_sync(options, sync).await;
        }

        let (database, mvcc_initialized) = Self::database(options).await?;
        let connection = database
            .connect()
            .map_err(|error| map_turso_error_with_options(error, options))?;
        Self::apply_connection_options(options, &connection, mvcc_initialized).await?;
        drop(database);

        Ok(TursoDriverConnection {
            raw: connection,
            #[cfg(feature = "sync")]
            sync: None,
        })
    }

    #[cfg(feature = "sync")]
    /// Build and retain a sync database, rejecting options unsupported by the sync builder.
    async fn connect_sync(
        options: &TursoConnectOptions,
        sync: &TursoSyncOptions,
    ) -> Result<TursoDriverConnection, Error> {
        if options.is_read_only() {
            return Err(unsupported_sqlx("read-only Turso sync connections"));
        }

        if options.get_immutable() {
            return Err(unsupported_sqlx("immutable Turso sync connections"));
        }

        let path = match options.target() {
            TursoDatabaseTarget::Memory { .. } => std::borrow::Cow::Borrowed(":memory:"),
            TursoDatabaseTarget::File(path) => {
                Self::validate_file_target(options, path)?;
                path.to_string_lossy()
            }
        };

        let mut builder =
            turso::sync::Builder::new_remote(&path).with_remote_url(sync.remote_url());

        if options.get_custom_io().is_some() {
            return Err(unsupported_sqlx("custom IO Turso sync connections"));
        }

        if let Some(auth_token_fn) = sync.auth_token_fn() {
            builder = builder.with_auth_token_fn(move || auth_token_fn());
        } else if let Some(auth_token) = sync.auth_token() {
            builder = builder.with_auth_token(auth_token);
        }

        if let Some(client_name) = sync.client_name() {
            builder = builder.with_client_name(client_name);
        }

        if let Some(timeout) = sync.long_poll_timeout() {
            builder = builder.with_long_poll_timeout(timeout);
        }

        if let Some(partial) = sync.partial_sync_options() {
            builder = builder.with_partial_sync_opts_experimental(partial);
        }

        if let Some(encryption) = sync.remote_encryption() {
            builder = match encryption {
                TursoRemoteEncryption::KeyAndCipher { key, cipher } => {
                    builder.with_remote_encryption(key, *cipher)
                }
                TursoRemoteEncryption::Key(key) => builder.with_remote_encryption_key(key),
            };
        }

        if let Some(enabled) = sync.logical_mvcc_pull() {
            builder = builder.with_logical_mvcc_pull(enabled);
        }

        builder = builder
            .bootstrap_if_empty(sync.bootstrap_if_empty())
            .experimental_attach(
                options
                    .experimental_features()
                    .is_enabled(TursoExperimentalFeature::Attach),
            )
            .experimental_custom_types(
                options
                    .experimental_features()
                    .is_enabled(TursoExperimentalFeature::CustomTypes),
            )
            .experimental_generated_columns(
                options
                    .experimental_features()
                    .is_enabled(TursoExperimentalFeature::GeneratedColumns),
            )
            .experimental_index_method(
                options
                    .experimental_features()
                    .is_enabled(TursoExperimentalFeature::IndexMethod),
            )
            .experimental_materialized_views(
                options
                    .experimental_features()
                    .is_enabled(TursoExperimentalFeature::MaterializedViews),
            )
            .experimental_multiprocess_wal(
                options
                    .experimental_features()
                    .is_enabled(TursoExperimentalFeature::MultiprocessWal),
            )
            .experimental_vacuum(
                options
                    .experimental_features()
                    .is_enabled(TursoExperimentalFeature::Vacuum),
            )
            .experimental_without_rowid(
                options
                    .experimental_features()
                    .is_enabled(TursoExperimentalFeature::WithoutRowid),
            );

        let database = builder
            .build()
            .await
            .map_err(|error| map_turso_error_with_options(error, options))?;
        let connection = database
            .connect()
            .await
            .map_err(|error| map_turso_error_with_options(error, options))?;
        Self::apply_connection_options(options, &connection, false).await?;
        Ok(TursoDriverConnection {
            raw: connection,
            sync: Some(database),
        })
    }

    #[cfg(not(feature = "sync"))]
    /// Return the feature-gated sync refusal without constructing native resources.
    fn connect_sync<'a>(
        options: &'a TursoConnectOptions,
        sync: &'a TursoSyncOptions,
    ) -> impl std::future::Future<Output = Result<TursoDriverConnection, Error>> + Send + 'a {
        futures_util::FutureExt::map(std::future::ready((options, sync)), |_| {
            Err(unsupported_sqlx(
                "Turso sync connections require the `sync` feature",
            ))
        })
    }

    /// Validate local open support and select file-backed or shared-memory initialization.
    ///
    /// Returns `(database, mvcc_initialized)` where `mvcc_initialized` is `true` when
    /// `PRAGMA journal_mode = 'mvcc'` was applied once during shared database creation.
    async fn database(options: &TursoConnectOptions) -> Result<(turso::Database, bool), Error> {
        Self::validate_open_support(options)?;

        match options.target() {
            TursoDatabaseTarget::Memory { .. } => Self::memory_database(options).await,
            TursoDatabaseTarget::File(path) => {
                Self::validate_file_target(options, path)?;
                if let Some(file_state) = options.file_state() {
                    let path_str = path.to_string_lossy();
                    let db = file_state
                        .database
                        .get_or_try_init(|| Self::build_database_with_mvcc(options, &path_str))
                        .await?
                        .clone();
                    Ok((db, options.get_mvcc()))
                } else {
                    let path_str = path.to_string_lossy();
                    let db = Self::build_database_with_mvcc(options, &path_str).await?;
                    Ok((db, options.get_mvcc()))
                }
            }
        }
    }

    /// Enforce create-if-missing before asking the native builder to open a file.
    fn validate_file_target(options: &TursoConnectOptions, path: &Path) -> Result<(), Error> {
        if options.get_create_if_missing() || path.exists() {
            return Ok(());
        }

        Err(Error::Io(io::Error::new(
            io::ErrorKind::NotFound,
            format!("database file {} does not exist", path.display()),
        )))
    }

    /// Reject local builder modes the adapter cannot faithfully implement.
    fn validate_open_support(options: &TursoConnectOptions) -> Result<(), Error> {
        if options.get_immutable() {
            return Err(unsupported_sqlx("immutable Turso connections"));
        }

        Ok(())
    }

    /// Reuse shared in-memory state via lock-free once-initialization or create an isolated database.
    async fn memory_database(
        options: &TursoConnectOptions,
    ) -> Result<(turso::Database, bool), Error> {
        if !options.get_shared_cache() {
            let db = Self::build_database_with_mvcc(options, ":memory:").await?;
            return Ok((db, options.get_mvcc()));
        }

        let memory = options
            .memory_state()
            .ok_or_else(|| Error::Protocol("missing in-memory database state".into()))?;
        let db = memory
            .database
            .get_or_try_init(|| Self::build_database_with_mvcc(options, ":memory:"))
            .await?
            .clone();
        Ok((db, options.get_mvcc()))
    }

    /// Build a native Turso database and enable MVCC journal mode once on initial open so
    /// concurrent pooled connections never race `PRAGMA journal_mode = 'mvcc'` against open transactions.
    async fn build_database_with_mvcc(
        options: &TursoConnectOptions,
        path: &str,
    ) -> Result<turso::Database, Error> {
        let db = Self::build_database(options, path).await?;
        if options.get_mvcc() {
            let setup = db
                .connect()
                .map_err(|error| map_turso_error_with_options(error, options))?;
            setup
                .pragma_update("journal_mode", "'mvcc'")
                .await
                .map_err(|error| map_turso_error_with_options(error, options))?;
            drop(setup);
        }
        Ok(db)
    }

    /// Apply local IO, encryption, and experimental builder settings before native database creation.
    async fn build_database(
        options: &TursoConnectOptions,
        path: &str,
    ) -> Result<turso::Database, Error> {
        let mut builder = turso::Builder::new_local(path);

        builder = builder.read_only(options.is_read_only());

        if let Some(io) = options.get_custom_io() {
            builder = builder.with_io_impl(io.to_turso());
        } else if let Some(vfs) = options.get_vfs() {
            builder = builder.with_io(vfs.to_owned());
        }

        if let Some(encryption) = options.encryption() {
            builder = builder
                .experimental_encryption(true)
                .with_encryption(encryption.to_turso());
        }

        let experimental = options.experimental_features();
        builder = builder
            .experimental_attach(experimental.is_enabled(TursoExperimentalFeature::Attach))
            .experimental_custom_types(
                experimental.is_enabled(TursoExperimentalFeature::CustomTypes),
            )
            .experimental_generated_columns(
                experimental.is_enabled(TursoExperimentalFeature::GeneratedColumns),
            )
            .experimental_index_method(
                experimental.is_enabled(TursoExperimentalFeature::IndexMethod),
            )
            .experimental_materialized_views(
                experimental.is_enabled(TursoExperimentalFeature::MaterializedViews),
            )
            .experimental_multiprocess_wal(
                experimental.is_enabled(TursoExperimentalFeature::MultiprocessWal),
            )
            .experimental_vacuum(experimental.is_enabled(TursoExperimentalFeature::Vacuum))
            .experimental_without_rowid(
                experimental.is_enabled(TursoExperimentalFeature::WithoutRowid),
            )
            .experimental_mvcc_passive_checkpoint(
                experimental.is_enabled(TursoExperimentalFeature::MvccPassiveCheckpoint),
            );

        builder
            .build()
            .await
            .map_err(|error| map_turso_error_with_options(error, options))
    }

    /// Apply busy timeout and every configured connection-local PRAGMA before use.
    async fn apply_connection_options(
        options: &TursoConnectOptions,
        connection: &turso::Connection,
        mvcc_initialized: bool,
    ) -> Result<(), Error> {
        let busy_timeout = options.get_busy_timeout().as_millis();
        connection
            .pragma_update("busy_timeout", busy_timeout)
            .await
            .map_err(|error| map_turso_error_with_options(error, options))?;

        for (key, value) in options.pragmas() {
            let Some(value) = value.as_deref() else {
                continue;
            };
            if mvcc_initialized && key.eq_ignore_ascii_case("journal_mode") {
                continue;
            }

            connection
                .pragma_update(key.as_ref(), value)
                .await
                .map_err(|error| map_turso_error_with_options(error, options))?;
        }

        Ok(())
    }
}
