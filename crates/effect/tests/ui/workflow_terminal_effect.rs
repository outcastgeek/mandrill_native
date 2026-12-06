//! Terminal durable branches reject unrecorded external Effects.
use effect::workflow::{HasWorkflowEngine, TypedWorkflowDefinition, WorkflowDefinitionId, WorkflowVersion};
use effect::{Effect, EffectConstruction, ParseLimits, PreparedScopePool, json_i64, workflow};
use std::sync::Arc;

fn negative<R: HasWorkflowEngine + Send + Sync + 'static>(
    id: WorkflowDefinitionId,
    version: WorkflowVersion,
    limits: ParseLimits,
    storage: Arc<EffectConstruction<R, ()>>,
    scopes: Arc<PreparedScopePool<()>>,
) {
    let _: TypedWorkflowDefinition<bool, i64, i64, (), R> = workflow! {
        id: id, version: version, input: effect::json_bool(),
        success: json_i64(), error: json_i64(), compatibility: Arc::from(&b"v1"[..]),
        limits: limits, storage: storage, scopes: scopes,
        run: |enabled| {
            Ok(match enabled {
                true => Effect::<i64, (), R>::sync(|| 1)?,
                false => 0,
            })
        },
    };
}

fn main() {}
