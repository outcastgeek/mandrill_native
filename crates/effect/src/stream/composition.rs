//! Normal native body suspension and ordered stream composition.
use super::{Chunk, Stream, StreamBodyMemory, StreamContext};
use crate::{EffectConstruction, Exit};
use std::future::Future;

impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Stream<A, E, R> {
    /// Construct a lazy body with caller-prepared pinned-body/emission storage,
    /// diagnostics and independent append child scopes. Opening reserves physical
    /// ownership; the factory runs only on the first pull and retains locals
    /// across subsequent pulls. Items require neither Clone nor Sync.
    #[doc(hidden)]
    pub fn from_body<F>(
        storage: &EffectConstruction<R, E>,
        memory: &StreamBodyMemory<A, E>,
        factory: impl Fn(StreamContext<A, E, R>) -> F + Send + Sync + 'static,
    ) -> Self
    where
        F: Future<Output = Result<(), Exit<(), E>>> + Send + 'static,
    {
        super::body::from_body(storage, memory, factory)
    }

    /// Pull mapped child streams in order. Each append has an independent
    /// caller-funded scope, and retirement permits reuse after actual close.
    pub fn flat_map<B: Send + 'static, M>(
        self,
        storage: &EffectConstruction<R, E>,
        memory: &StreamBodyMemory<B, E>,
        map: M,
    ) -> Stream<B, E, R>
    where
        M: Fn(A) -> Stream<B, E, R> + Send + Sync + 'static,
    {
        let mapping = match storage.capture(map) {
            Ok(mapping) => mapping,
            Err(error) => return Stream::capacity_refused(error, storage.on_capacity),
        };
        let on_capacity = storage.on_capacity;
        super::body::from_body(storage, memory, move |context| {
            let admitted = (|| {
                Ok::<_, crate::memory::MemoryError>((self.try_clone()?, mapping.try_clone()?))
            })();
            async move {
                let (source, mapping) = admitted.map_err(|error| {
                    crate::internal::runtime::capacity_failure(on_capacity, error)
                })?;
                let scope = context.scope()?;
                let opened = crate::stream! {open_in;stream:source,scope:scope,};
                let reader = context.bind(opened).await?;
                loop {
                    let next = crate::stream! {pull;reader:&reader,};
                    match context.bind(next).await? {
                        Chunk::End => return Ok(()),
                        chunk @ (Chunk::One(_) | Chunk::Values(_)) => {
                            for value in chunk {
                                context.append((mapping.value())(value)).await?;
                            }
                        }
                    }
                }
            }
        })
    }
}
