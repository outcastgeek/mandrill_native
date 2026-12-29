//! Stable shared controls with explicit, fallible regional allocation.
use crate::memory::{MemoryError, RegionAllocator, RegionalOwner};
use std::ops::Deref;
use std::sync::Arc;
pub(super) type StaticAllocator = &'static RegionAllocator<'static>;
type Regional<T> = RegionalOwner<T, StaticAllocator>;

pub(super) enum SharedOwner<T> {
    Ordinary(Arc<T>),
    Regional(Regional<T>),
}
impl<T> SharedOwner<T> {
    pub(super) fn try_new_in(value: T, allocator: StaticAllocator) -> Result<Self, MemoryError> {
        Regional::try_new_in(value, allocator).map(Self::Regional)
    }
}
impl<T> SharedOwner<T> {
    pub(super) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(match self {
            Self::Ordinary(owner) => Self::Ordinary(Arc::clone(owner)),
            Self::Regional(owner) => Self::Regional(owner.try_clone()?),
        })
    }
}

impl<T> Deref for SharedOwner<T> {
    type Target = T;
    fn deref(&self) -> &T {
        match self {
            Self::Ordinary(owner) => owner,
            Self::Regional(owner) => owner,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::memory::{
        Bytes, Memory, MemoryPlan, MemoryPolicy, Partition, ProgramAllocator, RegionId,
    };
    use std::sync::atomic::{AtomicUsize, Ordering};

    const REGION: RegionId = RegionId(198);
    fn root() -> Result<Memory<'static>, Box<dyn std::error::Error>> {
        Ok(MemoryPlan::new(
            Bytes::new(64 * 1024),
            &[Partition {
                id: REGION,
                capacity: Bytes::new(64 * 1024),
            }],
        )?
        .policy(MemoryPolicy::BoundedAllocation)
        .alignment(4096)?
        .metadata(REGION)?
        .prepare_in(std::alloc::System)?
        .seal())
    }
    struct Tracked(Arc<AtomicUsize>);
    impl Drop for Tracked {
        fn drop(&mut self) {
            self.0.fetch_add(1, Ordering::Relaxed);
        }
    }

    #[test]
    fn regional_owner_origin_thread_clones_and_final_retirement()
    -> Result<(), Box<dyn std::error::Error>> {
        static ALLOCATOR: ProgramAllocator = ProgramAllocator::new();
        let memory = root()?;
        ALLOCATOR.activate(&memory, REGION)?;
        let allocator = ALLOCATOR
            .active_region_allocator()
            .ok_or("missing active region allocator")?;
        let drops = Arc::new(AtomicUsize::new(0));
        let (owner, calls) = crate::telemetry::counted_test_allocations(|| {
            SharedOwner::try_new_in(Tracked(Arc::clone(&drops)), allocator)
        });
        let owner = owner?;
        assert_eq!(calls, 0);
        assert_eq!(memory.usage(REGION)?.active_allocations, 1);
        assert_eq!(
            memory.usage(REGION)?.active_payload,
            Regional::<Tracked>::storage_bytes()
        );
        let alias = owner.try_clone()?;
        let child = std::thread::spawn(move || -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
            let (cloned, calls) = crate::telemetry::counted_test_allocations(|| {
                let mut cloned = Ok(());
                for _ in 0..100 {
                    if let Err(error) = alias.try_clone() {
                        cloned = Err(error);
                        break;
                    }
                }
                drop(alias);
                cloned
            });
            assert_eq!(calls, 0);
            cloned?;
            Ok(())
        });
        child
            .join()
            .map_err(|_| "regional owner clone thread panicked")?
            .map_err(|error| format!("regional owner clone failed: {error}"))?;
        assert_eq!(drops.load(Ordering::Relaxed), 0);
        let ((), calls) = crate::telemetry::counted_test_allocations(|| drop(owner));
        assert_eq!(calls, 0);
        assert_eq!(drops.load(Ordering::Relaxed), 1);
        assert_eq!(memory.usage(REGION)?.active_allocations, 0);
        Ok(())
    }

    #[test]
    fn regional_owner_frees_header_when_value_destructor_panics()
    -> Result<(), Box<dyn std::error::Error>> {
        static ALLOCATOR: ProgramAllocator = ProgramAllocator::new();
        struct Panics(Arc<AtomicUsize>);
        impl Drop for Panics {
            fn drop(&mut self) {
                self.0.fetch_add(1, Ordering::Relaxed);
                std::panic::resume_unwind(Box::new("intentional regional value destructor panic"));
            }
        }
        let memory = root()?;
        ALLOCATOR.activate(&memory, REGION)?;
        let allocator = ALLOCATOR
            .active_region_allocator()
            .ok_or("missing active region allocator")?;
        let drops = Arc::new(AtomicUsize::new(0));
        let owner = SharedOwner::try_new_in(Panics(Arc::clone(&drops)), allocator)?;
        let alias = owner.try_clone()?;
        drop(owner);
        assert_eq!(drops.load(Ordering::Relaxed), 0);
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(alias)));
        assert!(result.is_err());
        assert_eq!(drops.load(Ordering::Relaxed), 1);
        assert_eq!(memory.usage(REGION)?.active_allocations, 0);
        assert_eq!(memory.usage(REGION)?.active_payload, Bytes::new(0));
        Ok(())
    }
}
