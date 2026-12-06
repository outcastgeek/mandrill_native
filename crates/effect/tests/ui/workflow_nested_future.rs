//! Nested native futures require a recorded activity boundary.
use effect::workflow::{HasWorkflowEngine, TypedWorkflowDefinition, WorkflowDefinitionId, WorkflowVersion};
use effect::{EffectConstruction, ParseLimits, PreparedScopePool, json_i64, workflow};
use std::sync::Arc;

fn negative<R: HasWorkflowEngine + Send + Sync + 'static>(
    id: WorkflowDefinitionId,
    version: WorkflowVersion,
    limits: ParseLimits,
    storage: Arc<EffectConstruction<R, ()>>,
    scopes: Arc<PreparedScopePool<()>>,
) {
    let _: TypedWorkflowDefinition<i64, i64, i64, (), R> = workflow! {
        id: id, version: version, input: json_i64(),
        success: json_i64(), error: json_i64(), compatibility: Arc::from(&b"v1"[..]),
        limits: limits, storage: storage, scopes: scopes,
        run: |input| {
            let value = { async move { input }? };
            Ok(value)
        },
    };
}

fn main() {}
