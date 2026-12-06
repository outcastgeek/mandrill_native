//! Dispatch retains the transport's exact ordinary or regional body owner.
use super::{Cancellation, Defect, HttpBody, HttpBodyReadError, HttpBodyStorage, TransportFuture};
use crate::memory::{ErasedSharedFrame, FramePool, MemoryError, SharedFrameValue};
use std::sync::Arc;

pub(super) enum HttpBodyOwner {
    Native(Arc<dyn HttpBody>),
    Regional {
        owner: ErasedSharedFrame,
        view: fn(&ErasedSharedFrame) -> Option<&dyn HttpBody>,
    },
}
impl HttpBodyOwner {
    pub(super) fn regional<B: HttpBody>(body: SharedFrameValue<B>) -> Self {
        fn view<B: HttpBody>(owner: &ErasedSharedFrame) -> Option<&dyn HttpBody> {
            owner.downcast_ref::<B>().map(|body| body as &dyn HttpBody)
        }
        Self::Regional {
            owner: body.into_erased(),
            view: view::<B>,
        }
    }
    pub(super) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(match self {
            Self::Native(body) => Self::Native(body.clone()),
            Self::Regional { owner, view } => Self::Regional {
                owner: owner.try_clone()?,
                view: *view,
            },
        })
    }
    fn get(&self) -> Result<&dyn HttpBody, MemoryError> {
        match self {
            Self::Native(body) => Ok(body.as_ref()),
            Self::Regional { owner, view } => {
                view(owner).ok_or(MemoryError::UnsupportedRunContract)
            }
        }
    }
    pub(super) fn read(
        &self,
        cancellation: Cancellation,
        frames: &FramePool<'static>,
        destination: HttpBodyStorage,
    ) -> Result<TransportFuture<HttpBodyStorage, HttpBodyReadError>, MemoryError> {
        self.get()?.read(cancellation, frames, destination)
    }
    pub(super) fn abort(&self) -> Result<(), Defect> {
        self.get()
            .map_err(|_| Defect::library(crate::LibraryDefect::PreparedConstructionUnbound))?
            .abort()
    }
}
