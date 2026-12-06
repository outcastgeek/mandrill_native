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
    fn root() -> Memory<'static> {
        MemoryPlan::new(
            Bytes::new(64 * 1024),
            &[Partition {
                id: REGION,
                capacity: Bytes::new(64 * 1024),
            }],
        )
        .unwrap()
        .policy(MemoryPolicy::BoundedAllocation)
        .alignment(4096)
        .unwrap()
        .metadata(REGION)
        .unwrap()
        .prepare_in(std::alloc::System)
        .unwrap()
        .seal()
    }
    struct Tracked(Arc<AtomicUsize>);
    impl Drop for Tracked {
        fn drop(&mut self) {
            self.0.fetch_add(1, Ordering::Relaxed);
        }
    }

    #[test]
    fn regional_owner_origin_thread_clones_and_final_retirement() {
        static ALLOCATOR: ProgramAllocator = ProgramAllocator::new();
        let memory = root();
        ALLOCATOR.activate(&memory, REGION).unwrap();
        let allocator = ALLOCATOR.active_region_allocator().unwrap();
        let drops = Arc::new(AtomicUsize::new(0));
        let (owner, calls) = crate::telemetry::counted_test_allocations(|| {
            SharedOwner::try_new_in(Tracked(Arc::clone(&drops)), allocator).unwrap()
        });
        assert_eq!(calls, 0);
        assert_eq!(memory.usage(REGION).unwrap().active_allocations, 1);
        assert_eq!(
            memory.usage(REGION).unwrap().active_payload,
            Regional::<Tracked>::storage_bytes()
        );
        let alias = owner.try_clone().unwrap();
        let child = std::thread::spawn(move || {
            let ((), calls) = crate::telemetry::counted_test_allocations(|| {
                for _ in 0..100 {
                    drop(alias.try_clone().unwrap());
                }
                drop(alias);
            });
            assert_eq!(calls, 0);
        });
        child.join().unwrap();
        assert_eq!(drops.load(Ordering::Relaxed), 0);
        let ((), calls) = crate::telemetry::counted_test_allocations(|| drop(owner));
        assert_eq!(calls, 0);
        assert_eq!(drops.load(Ordering::Relaxed), 1);
        assert_eq!(memory.usage(REGION).unwrap().active_allocations, 0);
    }

    #[test]
    fn regional_owner_frees_header_when_value_destructor_panics() {
        static ALLOCATOR: ProgramAllocator = ProgramAllocator::new();
        struct Panics(Arc<AtomicUsize>);
        impl Drop for Panics {
            fn drop(&mut self) {
                self.0.fetch_add(1, Ordering::Relaxed);
                panic!("intentional regional value destructor panic");
            }
        }
        let memory = root();
        ALLOCATOR.activate(&memory, REGION).unwrap();
        let allocator = ALLOCATOR.active_region_allocator().unwrap();
        let drops = Arc::new(AtomicUsize::new(0));
        let owner = SharedOwner::try_new_in(Panics(Arc::clone(&drops)), allocator).unwrap();
        let alias = owner.try_clone().unwrap();
        drop(owner);
        assert_eq!(drops.load(Ordering::Relaxed), 0);
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(alias)));
        assert!(result.is_err());
        assert_eq!(drops.load(Ordering::Relaxed), 1);
        assert_eq!(memory.usage(REGION).unwrap().active_allocations, 0);
        assert_eq!(memory.usage(REGION).unwrap().active_payload, Bytes::new(0));
    }
}
