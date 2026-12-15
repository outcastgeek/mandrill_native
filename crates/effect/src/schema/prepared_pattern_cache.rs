//! Startup-owned `PikeVM` caches for one compiled checked pattern.
use crate::memory::{Bytes, MemoryError, PreparedMemory, RegionId, SlotPool};
use regex_automata::nfa::thompson::{
    self, State,
    pikevm::{Cache, PikeVM},
};

/// Structural constants of `regex-automata =0.4.19` (`nfa::thompson::pikevm::{Cache, ActiveStates, SlotTable}`):
/// Number of `ActiveStates` tables (`curr` and `next`) held in one `PikeVM::Cache`.
const PIKEVM_ACTIVE_STATE_SETS: usize = 2;
/// Number of `StateID` backing vectors (`dense` and `sparse`) inside one `SparseSet`.
const PIKEVM_SPARSE_SET_ARRAYS: usize = 2;
/// Total `StateID` arrays per `PikeVM::Cache` (`curr.{dense, sparse}` + `next.{dense, sparse}`).
const PIKEVM_ACTIVE_STATE_ID_ARRAYS_PER_CACHE: usize =
    PIKEVM_ACTIVE_STATE_SETS * PIKEVM_SPARSE_SET_ARRAYS;
/// Capture slots required for a single pattern's overall match span (start and end offsets,
/// matching `nfa.pattern_len() * 2` in `SlotTable::reset` for single-pattern NFAs).
const PIKEVM_SINGLE_PATTERN_MATCH_SLOTS: usize = 2;
/// Minimum alternatives needed for a Thompson NFA `Union`/`BinaryUnion` root during cache warmup.
const PIKEVM_WARMUP_MINIMUM_ALTERNATIVES: usize = 2;
/// Single root union state added to the fail alternatives in the temporary warmup NFA.
const PIKEVM_WARMUP_ROOT_STATES: usize = 1;
/// Native `Vec` buffers owned by one `PikeVM::Cache`:
/// 1 `stack: Vec<FollowEpsilon>` + 2 `ActiveStates` × (2 `SparseSet` vecs + 1 `SlotTable::table`).
const PIKEVM_NATIVE_VEC_BUFFERS_PER_CACHE: usize =
    1 + PIKEVM_ACTIVE_STATE_SETS * (PIKEVM_SPARSE_SET_ARRAYS + 1);
/// Separately allocated startup `Arc` control wrapping `PreparedPatternCaches` in `json_constraints`.
const PATTERN_CACHE_STARTUP_ARC_CONTROLS: usize = 1;

/// Region record bytes and checked logical native cache entry counts.
///
/// Native cache arrays, temporary NFA storage, Arc headers and allocator
/// rounding are separate and their exact bytes are not established here.
#[derive(Clone, Copy, Debug)]
pub struct PreparedPatternCacheDemand {
    /// Region slot pool bookkeeping and inline Cache records.
    pub region_bytes: Bytes,
    /// Number of simultaneous cache records.
    pub caches: usize,
    /// Conservative epsilon-stack entries required by one `is_match` search.
    pub stack_entries_per_cache: usize,
    /// Initialized state-ID entries after reset, not retained Vec capacity.
    pub active_state_ids_per_cache: usize,
    /// Initialized capture-table entries after reset, not retained Vec capacity.
    pub capture_slots_per_cache: usize,
    /// Logical alternatives in the temporary startup NFA's root fanout.
    pub warmup_fanout: usize,
    /// Logical states in the temporary startup NFA.
    pub warmup_states: usize,
    /// Cache-owned native Vec buffers per cache (some may have zero capacity).
    pub native_vec_buffers_per_cache: usize,
    /// Separately allocated startup Arc control for the cache service.
    pub startup_arc_controls: usize,
}
/// Caller-provisioned pattern execution caches shared by prepared constraint descriptions.
pub(super) struct PreparedPatternCaches {
    /// Prepared slots retaining reusable compiled pattern cache state.
    pub pool: SlotPool<'static, Cache>,
}

/// Computes the selected logical resource demand or concrete prepared scratch requirement before additional work.
pub(super) fn demand(
    vm: &PikeVM,
    caches: usize,
) -> Result<PreparedPatternCacheDemand, MemoryError> {
    let nfa = vm.get_nfa();
    if nfa.pattern_len() != 1 {
        return Err(MemoryError::UnsupportedRunContract);
    }
    let mut stack = 1usize;
    for state in nfa.states() {
        let additional = match state {
            State::Union { alternates } => alternates.len().saturating_sub(1),
            State::BinaryUnion { .. } | State::Capture { .. } => 1,
            State::Fail
            | State::Match { .. }
            | State::ByteRange { .. }
            | State::Sparse(_)
            | State::Dense(_)
            | State::Look { .. } => 0,
        };
        stack = stack
            .checked_add(additional)
            .ok_or(MemoryError::ArithmeticOverflow)?;
    }
    let states = nfa.states().len();
    let active = states
        .checked_mul(PIKEVM_ACTIVE_STATE_ID_ARRAYS_PER_CACHE)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let slots = nfa.group_info().slot_len();
    let slots_for_captures = slots.max(PIKEVM_SINGLE_PATTERN_MATCH_SLOTS);
    let capture = states
        .checked_mul(slots)
        .and_then(|n| n.checked_add(slots_for_captures))
        .and_then(|n| n.checked_mul(PIKEVM_ACTIVE_STATE_SETS))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let fanout = stack
        .checked_add(1)
        .ok_or(MemoryError::ArithmeticOverflow)?
        .max(PIKEVM_WARMUP_MINIMUM_ALTERNATIVES);
    let warmup_states = fanout
        .checked_add(PIKEVM_WARMUP_ROOT_STATES)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    Ok(PreparedPatternCacheDemand {
        region_bytes: SlotPool::<Cache>::storage_bytes(caches)?,
        caches,
        stack_entries_per_cache: stack,
        active_state_ids_per_cache: active,
        capture_slots_per_cache: capture,
        warmup_fanout: fanout,
        warmup_states,
        native_vec_buffers_per_cache: PIKEVM_NATIVE_VEC_BUFFERS_PER_CACHE,
        startup_arc_controls: PATTERN_CACHE_STARTUP_ARC_CONTROLS,
    })
}

/// Provisions the selected actual pattern, prefix-diagnostic, or other typed backing before input callbacks run.
pub(super) fn prepare(
    memory: &PreparedMemory<'static>,
    region: RegionId,
    vm: &PikeVM,
    caches: usize,
) -> Result<PreparedPatternCaches, MemoryError> {
    let count = demand(vm, caches)?.warmup_fanout;
    // The builder and its temporary NFA use native startup backing. Its root is
    // checked below before any cache relies on the warm-up fanout.
    let mut builder = thompson::Builder::new();
    builder
        .start_pattern()
        .map_err(|_| MemoryError::InvalidLayout)?;
    let mut alternatives = Vec::new();
    alternatives
        .try_reserve_exact(count)
        .map_err(|_| MemoryError::BackingAllocationFailed)?;
    for _ in 0..count {
        alternatives.push(builder.add_fail().map_err(|_| MemoryError::InvalidLayout)?);
    }
    let start = builder
        .add_union(alternatives)
        .map_err(|_| MemoryError::InvalidLayout)?;
    builder
        .finish_pattern(start)
        .map_err(|_| MemoryError::InvalidLayout)?;
    let nfa = builder
        .build(start, start)
        .map_err(|_| MemoryError::InvalidLayout)?;
    if nfa.pattern_len() != 1 || nfa.has_empty() {
        return Err(MemoryError::UnsupportedRunContract);
    }
    let root = nfa.state(nfa.start_anchored());
    let valid = match root {
        State::Union { alternates } => {
            alternates.len() == count
                && alternates
                    .iter()
                    .all(|&id| matches!(nfa.state(id), State::Fail))
        }
        State::BinaryUnion { alt1, alt2 } => {
            count == 2
                && alt1 != alt2
                && matches!(nfa.state(*alt1), State::Fail)
                && matches!(nfa.state(*alt2), State::Fail)
        }
        State::Fail
        | State::Match { .. }
        | State::ByteRange { .. }
        | State::Sparse(_)
        | State::Dense(_)
        | State::Look { .. }
        | State::Capture { .. } => false,
    };
    if !valid {
        return Err(MemoryError::UnsupportedRunContract);
    }
    let warm = PikeVM::new_from_nfa(nfa).map_err(|_| MemoryError::InvalidLayout)?;
    let pool = memory.slots(region, caches, |_| {
        let mut cache = warm.create_cache();
        // This executes only during caller-requested startup preparation. The
        // verified all-Fail root pushes `needed` Explore frames at once.
        let _ = warm.is_match(&mut cache, "");
        cache.reset(vm);
        Ok(cache)
    })?;
    Ok(PreparedPatternCaches { pool })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::memory::{MemoryPlan, Partition};

    #[test]
    /// Verify `demand` structural counts match `regex-automata =0.4.19` `Cache::memory_usage()` exactly.
    fn demand_matches_pikevm_cache_memory_usage() -> Result<(), MemoryError> {
        let region = RegionId::named("pattern-cache-parity");
        let bytes = Bytes::new(64 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .prepare()?;
        for pattern in [
            "^abc$",
            "^(foo|bar|baz)+$",
            "^([a-z]{2,4})-([0-9]+)(?:-([A-Z]+))?$",
            "^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\\.[a-zA-Z]{2,}$",
        ] {
            let vm = PikeVM::new(pattern).map_err(|_| MemoryError::InvalidLayout)?;
            let expected = demand(&vm, 1)?;
            let prepared = prepare(&memory, region, &vm, 1)?;
            let cache = prepared.pool.checkout()?;
            let expected_bytes = expected
                .active_state_ids_per_cache
                .checked_mul(std::mem::size_of::<regex_automata::util::primitives::StateID>())
                .and_then(|active_bytes| {
                    expected
                        .capture_slots_per_cache
                        .checked_mul(std::mem::size_of::<usize>())
                        .and_then(|capture_bytes| active_bytes.checked_add(capture_bytes))
                })
                .ok_or(MemoryError::ArithmeticOverflow)?;
            assert_eq!(
                cache.memory_usage(),
                expected_bytes,
                "PikeVM Cache::memory_usage mismatch for pattern {pattern}"
            );
        }
        Ok(())
    }
}
