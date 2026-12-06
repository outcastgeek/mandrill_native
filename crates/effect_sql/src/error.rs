//! Typed SQL failures keep provider diagnostics separate from safe display text.

use std::fmt;

/// A native cell failure with the original column identity and schema issue.
#[derive(Debug, effect::EffectErrorLabel)]
pub enum RowError {
    /// A decoder/choice description is empty or structurally invalid.
    #[effect_error_label("invalid SQL row decoder")]
    InvalidDecoder,
    /// The decoder has no independent synchronous borrowed projection.
    #[effect_error_label("SQL row decoder has no borrowed projection")]
    MissingBorrowedDecoder,
    /// A selected row projection could not acquire its prepared storage.
    #[effect_error_label("SQL row projection memory admission failed")]
    Memory(
        /// Reason the row projection could not acquire storage.
        effect::memory::MemoryError,
    ),
    /// A requested name or ordinal is absent.
    #[effect_error_label("SQL column is absent")]
    MissingColumn(
        /// Requested column name or ordinal.
        crate::ColumnKey,
    ),
    /// A required cell is SQL `NULL`; this is distinct from no row.
    #[effect_error_label("required SQL cell is NULL")]
    NullColumn(
        /// Requested column containing SQL `NULL`.
        crate::ColumnKey,
    ),
    /// `SQLx` rejected the native representation for the requested Rust type.
    #[effect_error_label("SQL cell representation is invalid")]
    Native {
        /// Requested column identity.
        column: crate::ColumnKey,
        /// Original `SQLx` diagnostic; do not expose to HTTP clients.
        source: sqlx::Error,
    },
    /// A native-cell codec or refinement rejected the value.
    #[effect_error_label("SQL cell validation failed")]
    Schema {
        /// Requested column identity.
        column: crate::ColumnKey,
        /// Structured validation issue including its path.
        issue: effect::SchemaIssue,
    },
    /// A caller's projection failed with an explicitly mapped reason.
    #[effect_error_label("SQL row projection failed")]
    Validation(
        /// Caller-supplied diagnostic for the failed projection.
        String,
    ),
}

impl std::error::Error for RowError {
    /// Preserve the native representation error for trusted diagnostic consumers.
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Native { source, .. } => Some(source),
            Self::Memory(source) => Some(source),
            Self::InvalidDecoder
            | Self::MissingBorrowedDecoder
            | Self::MissingColumn(_)
            | Self::NullColumn(_)
            | Self::Schema { .. }
            | Self::Validation(_) => None,
        }
    }
}

/// Which acknowledgment boundary failed during migration execution.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MigrationPhase {
    /// Catalog or history did not satisfy its immutable contract.
    Validate,
    /// Database write authority could not be acquired.
    Lock,
    /// History differs from the catalog or a captured down-plan.
    History,
    /// An unresolved dirty step needs an explicit schema assessment.
    Recovery,
    /// Provider execution of the schema step failed.
    Apply,
    /// Journal publication failed.
    Journal,
    /// Commit acknowledgment was lost.
    Commit,
    /// Rollback or resource cleanup failed.
    Cleanup,
}

/// SQL expected errors; defects and interruption remain Effect exit channels.
#[derive(Debug, effect::EffectErrorLabel)]
pub enum SqlError {
    /// An inert description or selected provider configuration is invalid.
    #[effect_error_label("invalid SQL configuration")]
    Configuration(
        /// Diagnostic for the invalid configuration.
        String,
    ),
    /// Identifier syntax cannot represent a native identifier.
    #[effect_error_label("invalid SQL identifier")]
    Identifier(
        /// Diagnostic for the rejected identifier.
        String,
    ),
    /// `SQLx` could not encode a bound native value.
    #[effect_error_label("SQL binding failed")]
    Binding(
        /// Source error from native value encoding.
        Box<dyn std::error::Error + Send + Sync>,
    ),
    /// Native provider failure before a durable acknowledgment boundary.
    #[effect_error_label("SQL provider failed")]
    Provider(
        /// Original provider failure.
        sqlx::Error,
    ),
    /// No row exists for an operation requiring one.
    #[effect_error_label("required SQL row is absent")]
    RowAbsent,
    /// A present native row failed typed decoding.
    #[effect_error_label("SQL row decoding failed")]
    Decode(
        /// Structured row decoding failure.
        RowError,
    ),
    /// An actual prepared SQL resource could not be acquired.
    #[effect_error_label("SQL memory admission failed")]
    Memory(
        /// Reason the SQL operation could not acquire storage.
        effect::memory::MemoryError,
    ),
    /// Prepared native row backing refused an actual request.
    #[effect_error_label("SQL prepared row backing failed")]
    PreparedRow(
        /// Reason native row backing was refused.
        sqlx::PreparedTursoRowMemoryError,
    ),
    /// The selected output's physical row or batch-item limit was exceeded.
    #[effect_error_label("SQL row limit exceeded")]
    RowLimit {
        /// Maximum number of rows or batch items admitted by the selected output.
        limit: usize,
    },
    /// Prepared SQL description validation failed without dynamic diagnostics.
    #[effect_error_label("invalid prepared SQL statement")]
    PreparedStatement(
        /// Failure from preparing the statement description.
        crate::PreparedSqlStatementError,
    ),
    /// A scoped handle was released, outside its frame, or reentered while its cursor owns native access.
    #[effect_error_label("SQL session is inactive")]
    InactiveSession,
    /// Native commit was attempted but its durable result is unknown. Never retry blindly.
    #[effect_error_label("SQL commit outcome is unknown")]
    CommitOutcomeUnknown(
        /// Native commit failure that leaves durability uncertain.
        sqlx::Error,
    ),
    /// Cleanup failed separately from the primary native operation.
    #[effect_error_label("SQL cleanup failed")]
    Cleanup {
        /// Original failure, if the body failed before cleanup.
        primary: Option<Box<Self>>,
        /// Failure observed while resolving the connection.
        cleanup: Box<Self>,
    },
    /// Migration failure retains phase, identity and uncertainty.
    #[effect_error_label("SQL migration failed")]
    Migration {
        /// Failed acknowledgment boundary.
        phase: MigrationPhase,
        /// Stable `SQLx` version when one step is implicated.
        version: Option<i64>,
        /// Whether the schema/history may already have committed.
        uncertain: bool,
        /// Underlying diagnostic without public payload serialization.
        source: Box<Self>,
    },
    /// A nontransactional schema step requires explicit exclusive maintenance.
    #[effect_error_label("exclusive maintenance authority is required")]
    MaintenanceRequired,
    /// Synchronized replicas cannot claim authoritative schema/security writes.
    #[effect_error_label("replica lacks write authority")]
    ReplicaNotAuthoritative,
    /// Invocation-local complete failure retained when a native trait narrows its error type.
    /// Outer Effect adapters restore these channels; no process-global side channel is used.
    #[effect_error_label("native SQL invocation failed")]
    NativeInvocation(
        /// Complete outcome retained for the outer Effect boundary.
        Box<effect::Exit<(), Self>>,
    ),
    /// An owned one-shot payload has already been consumed.
    #[effect_error_label("SQL payload already consumed")]
    Consumed,
}

/// Failure to validate or acquire the selected SQL provider at startup.
#[derive(Debug)]
pub enum SqlStartupError {
    /// The `SQLx`/Turso backend has no verified native memory envelope for this policy.
    MissingNativeMemoryEnvelope(
        /// Selected policy requiring a verified native memory envelope.
        effect::memory::MemoryPolicy,
    ),
    /// Original SQL failure from provider or startup work.
    Sql(
        /// Original provider or startup SQL failure.
        SqlError,
    ),
}

impl From<SqlError> for SqlStartupError {
    fn from(error: SqlError) -> Self {
        Self::Sql(error)
    }
}

impl fmt::Display for SqlStartupError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::MissingNativeMemoryEnvelope(policy) => write!(
                f,
                "effect-sql/SQLx/Turso needs a native VM byte envelope for {policy:?}"
            ),
            Self::Sql(error) => error.fmt(f),
        }
    }
}

impl std::error::Error for SqlStartupError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::MissingNativeMemoryEnvelope(_) => None,
            Self::Sql(error) => Some(error),
        }
    }
}

impl std::error::Error for SqlError {
    /// Retain native diagnostics for trusted callers while safe `Display` stays redacted.
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Binding(source) => Some(source.as_ref()),
            Self::Provider(source) | Self::CommitOutcomeUnknown(source) => Some(source),
            Self::Migration { source, .. } => Some(source.as_ref()),
            Self::Cleanup { cleanup, .. } => Some(cleanup.as_ref()),
            Self::Decode(source) => Some(source),
            Self::Memory(source) => Some(source),
            Self::PreparedRow(source) => Some(source),
            Self::PreparedStatement(source) => Some(source),
            Self::Configuration(_)
            | Self::Identifier(_)
            | Self::RowAbsent
            | Self::RowLimit { .. }
            | Self::InactiveSession
            | Self::MaintenanceRequired
            | Self::ReplicaNotAuthoritative
            | Self::NativeInvocation(_)
            | Self::Consumed => None,
        }
    }
}
impl From<sqlx::Error> for SqlError {
    /// Lift an ordinary provider failure without claiming a commit outcome.
    fn from(error: sqlx::Error) -> Self {
        Self::Provider(error)
    }
}
impl From<RowError> for SqlError {
    /// Preserve the structured row error rather than returning absence.
    fn from(error: RowError) -> Self {
        Self::Decode(error)
    }
}

impl SqlError {
    /// Restore a narrowed native invocation's defect/interruption/ordered cleanup at its outer Effect boundary.
    /// Ordinary SQL and durable uncertainty remain in the declared expected-error channel.
    #[must_use = "restoring a native failure produces the complete outcome for its outer Effect boundary"]
    pub fn into_exit<A>(self) -> effect::Exit<A, Self> {
        match self {
            Self::NativeInvocation(outcome) => match *outcome {
                effect::Exit::Success(()) => effect::Exit::Fail(Self::Configuration(
                    "native failure carrier contains success".into(),
                )),
                effect::Exit::Fail(error) => error.into_exit(),
                effect::Exit::Die(defect) => effect::Exit::Die(defect),
                effect::Exit::Interrupted => effect::Exit::Interrupted,
                effect::Exit::FinalizationFailed(details) => {
                    effect::Exit::FinalizationFailed(details)
                }
            },
            Self::Migration {
                phase,
                version,
                uncertain,
                source,
            } => source.into_exit().map_error(move |source| Self::Migration {
                phase,
                version,
                uncertain,
                source: Box::new(source),
            }),
            Self::Cleanup { primary, cleanup } => {
                let outcome = primary
                    .map_or_else(|| effect::Exit::Success(()), |primary| primary.into_exit());
                match crate::client::append_cleanup(outcome, Err(*cleanup)) {
                    effect::Exit::FinalizationFailed(details) => {
                        effect::Exit::FinalizationFailed(details)
                    }
                    effect::Exit::Fail(error) => effect::Exit::Fail(error),
                    effect::Exit::Die(defect) => effect::Exit::Die(defect),
                    effect::Exit::Interrupted => effect::Exit::Interrupted,
                    effect::Exit::Success(()) => effect::Exit::Fail(Self::Configuration(
                        "cleanup failure carrier contains success".into(),
                    )),
                }
            }
            error @ (Self::Configuration(_)
            | Self::Identifier(_)
            | Self::Binding(_)
            | Self::Provider(_)
            | Self::RowAbsent
            | Self::Decode(_)
            | Self::Memory(_)
            | Self::PreparedRow(_)
            | Self::RowLimit { .. }
            | Self::PreparedStatement(_)
            | Self::InactiveSession
            | Self::CommitOutcomeUnknown(_)
            | Self::MaintenanceRequired
            | Self::ReplicaNotAuthoritative
            | Self::Consumed) => effect::Exit::Fail(error),
        }
    }
    /// Whether any retained primary/cleanup diagnostic includes unknown commit acknowledgment.
    /// A rollback attempt following such a failure cannot erase this durable uncertainty.
    #[must_use]
    pub fn outcome_uncertain(&self) -> bool {
        match self {
            Self::CommitOutcomeUnknown(_) => true,
            Self::Migration { uncertain, source, .. } => *uncertain || source.outcome_uncertain(),
            Self::Cleanup { primary, cleanup } => primary.as_ref().is_some_and(|primary| primary.outcome_uncertain()) || cleanup.outcome_uncertain(),
            Self::NativeInvocation(outcome) => match outcome.as_ref() { effect::Exit::Fail(error) => error.outcome_uncertain(), effect::Exit::FinalizationFailed(details) => matches!(&details.primary, effect::PrimaryOutcome::Failed(error) if error.outcome_uncertain()) || std::iter::once(&details.first).chain(details.rest.iter()).any(|failure| matches!(failure, effect::CleanupFailure::ReleaseFailure(error) if error.outcome_uncertain())), effect::Exit::Success(()) | effect::Exit::Die(_) | effect::Exit::Interrupted => false },
            Self::Configuration(_) | Self::Identifier(_) | Self::Binding(_) | Self::Provider(_) | Self::RowAbsent | Self::Decode(_) | Self::Memory(_) | Self::PreparedRow(_) | Self::RowLimit { .. } | Self::PreparedStatement(_) | Self::InactiveSession | Self::MaintenanceRequired | Self::ReplicaNotAuthoritative | Self::Consumed => false,
        }
    }
}
