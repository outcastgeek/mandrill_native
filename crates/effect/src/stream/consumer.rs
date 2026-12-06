//! Normal Stream consumption with explicit recipe, scope and output authority.
use super::{Chunk, PreparedChunkPool, PreparedChunkValues, Stream, StreamReader};
use crate::internal::macro_future::MacroContext;
use crate::internal::runtime;
use crate::memory::MemoryError;
use crate::{
    Effect, EffectConstruction, Exit, LibraryDefect, NativeContext, PreparedScopedExecution,
};

/// Reserves an output slot before opening the source in its own scope and collects within the supplied limits.
pub(super) fn collect<A, E, R>(
    source: &Stream<A, E, R>,
    storage: &EffectConstruction<R, E>,
    execution: &PreparedScopedExecution<E>,
    output: &PreparedChunkPool<A>,
    limit: Option<usize>,
) -> Effect<PreparedChunkValues<A>, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let prepare = (|| {
        Ok::<_, MemoryError>((
            source.try_clone()?,
            storage.try_clone()?,
            execution.try_clone()?,
            output.try_clone()?,
        ))
    })();
    let (source, selected, execution, output) = match prepare {
        Ok(prepared) => prepared,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let on_capacity = storage.on_capacity;
    crate::effect_future! { exit_with_context; storage: storage, body: move |environment, native: NativeContext| {
        // A physical destination and every per-run alias precede scope admission
        // and opening. A refused destination never invokes the source factory.
        let admitted = (|| Ok::<_, MemoryError>((source.try_clone()?, selected.try_clone()?, execution.try_clone()?, output.try_checkout()?)))();
        async move {
            let (source, selected, execution, values) = match admitted {
                Ok(admitted) => admitted,
                Err(error) => return runtime::capacity_failure(on_capacity, error),
            };
            native.run_scoped(&execution, on_capacity, move |prepared, native| async move {
                let scope = match crate::effect_scope! { from_prepared; scope: prepared, storage: &selected, } {
                    Ok(scope) => scope,
                    Err(error) => return runtime::capacity_failure(on_capacity, error),
                };
                let admitted = match native.into_admitted() {
                    Ok(context) => context,
                    Err(error) => return runtime::capacity_failure(on_capacity, error),
                };
                let context = MacroContext::with_scope(environment, admitted, scope);
                let scope = match context.scope() {
                    Ok(scope) => scope,
                    Err(error) => return runtime::capacity_failure(on_capacity, error),
                };
                let opened = crate::stream! { open_in; stream: &source, scope: scope, };
                let reader = match context.bind::<_, PreparedChunkValues<A>>(opened).await {
                    Ok(reader) => reader,
                    Err(failure) => return failure,
                };
                collect_reader(reader, context, values, limit, on_capacity).await
            }).await
        }
    }, }
}

/// Accepts whole chunks while both limits permit them and returns the reserved collection at end of stream.
async fn collect_reader<A, E, R>(
    reader: StreamReader<A, E, R>,
    context: MacroContext<E, R>,
    mut values: PreparedChunkValues<A>,
    limit: Option<usize>,
    on_capacity: fn(MemoryError) -> E,
) -> Exit<PreparedChunkValues<A>, E>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    loop {
        let pull = crate::stream! { pull; reader: &reader, };
        let chunk = match context.bind::<_, PreparedChunkValues<A>>(pull).await {
            Ok(chunk) => chunk,
            Err(failure) => return failure,
        };
        let count = match &chunk {
            Chunk::End => return Exit::Success(values),
            Chunk::One(_) => 1,
            Chunk::Values(chunk) => chunk.len(),
        };
        // Preserve the existing logical-limit precedence and whole-chunk
        // refusal. Physical capacity remains independent when limit is None.
        if limit.is_some_and(|limit| count > limit.saturating_sub(values.len())) {
            return Exit::Die(LibraryDefect::StreamCollectionLimitExceeded.into());
        }
        if count > values.capacity() - values.len() {
            return runtime::capacity_failure(on_capacity, MemoryError::NoSlot);
        }
        for value in chunk {
            values.push_reserved(value);
        }
        if let Err(failure) = context.cooperate().await {
            return failure;
        }
    }
}

/// Opens the source within prepared scope storage and runs one effect per item until completion or failure.
pub(super) fn for_each<A, E, R, F>(
    source: &Stream<A, E, R>,
    storage: &EffectConstruction<R, E>,
    execution: &PreparedScopedExecution<E>,
    consume: F,
) -> Effect<(), E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(A) -> Effect<(), E, R> + Send + Sync + 'static,
{
    let prepare = (|| {
        let callback = storage.recipes.reserve::<F>()?.initialize_shared(consume);
        Ok::<_, MemoryError>((
            source.try_clone()?,
            storage.try_clone()?,
            execution.try_clone()?,
            callback,
        ))
    })();
    let (source, selected, execution, callback) = match prepare {
        Ok(prepared) => prepared,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let on_capacity = storage.on_capacity;
    crate::effect_future! { exit_with_context; storage: storage, body: move |environment, native: NativeContext| {
        let admitted = (|| Ok::<_, MemoryError>((source.try_clone()?, selected.try_clone()?, execution.try_clone()?, callback.try_clone()?)))();
        async move {
            let (source, selected, execution, callback) = match admitted {
                Ok(admitted) => admitted,
                Err(error) => return runtime::capacity_failure(on_capacity, error),
            };
            native.run_scoped(&execution, on_capacity, move |prepared, native| async move {
                let scope = match crate::effect_scope! { from_prepared; scope: prepared, storage: &selected, } {
                    Ok(scope) => scope,
                    Err(error) => return runtime::capacity_failure(on_capacity, error),
                };
                let admitted = match native.into_admitted() {
                    Ok(context) => context,
                    Err(error) => return runtime::capacity_failure(on_capacity, error),
                };
                let context = MacroContext::with_scope(environment, admitted, scope);
                let scope = match context.scope() {
                    Ok(scope) => scope,
                    Err(error) => return runtime::capacity_failure(on_capacity, error),
                };
                let opened = crate::stream! { open_in; stream: &source, scope: scope, };
                let reader = match context.bind::<_, ()>(opened).await {
                    Ok(reader) => reader,
                    Err(failure) => return failure,
                };
                loop {
                    let pull = crate::stream! { pull; reader: &reader, };
                    let chunk = match context.bind::<_, ()>(pull).await {
                        Ok(Chunk::End) => return Exit::Success(()),
                        Ok(chunk) => chunk,
                        Err(failure) => return failure,
                    };
                    for value in chunk {
                        // Callback invocation runs outside all scope/value gates.
                        if let Err(failure) = context.bind::<_, ()>((callback.value())(value)).await {
                            return failure;
                        }
                    }
                    if let Err(failure) = context.cooperate().await {
                        return failure;
                    }
                }
            }).await
        }
    }, }
}

#[cfg(test)]
/// Exercises regional stream collection and per-item consumption.
mod tests;
