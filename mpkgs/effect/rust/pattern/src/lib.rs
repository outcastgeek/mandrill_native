//! Narrow ABI for the reference regex engine. Effect policy and admission live in Mojo.
//!
//! Handles are private to the Mojo adapter. Its owners retain the program until
//! all of its caches retire and exclusively lease each mutable cache. Engine
//! wrappers occupy caller-provided R storage. Engine-internal allocations retain
//! regex-automata's native allocator boundary; this adapter
//! does not claim that a Mojo region pays for its Vec or NFA allocations.

use regex_automata::nfa::thompson::{self, pikevm::{Cache, PikeVM}, State};
use std::panic::{catch_unwind, AssertUnwindSafe};

const INVALID: i32 = 1;
const UNSUPPORTED: i32 = 2;
const OVERFLOW: i32 = 3;
const NATIVE_FAILURE: i32 = 4;

struct Program(PikeVM);
struct Warmup { vm: PikeVM, program: usize }
struct MatcherCache { cache: Cache, program: usize }

macro_rules! layout_query {
    ($size:ident, $align:ident, $ty:ty) => {
        #[no_mangle]
        pub extern "C" fn $size() -> usize { std::mem::size_of::<$ty>() }
        #[no_mangle]
        pub extern "C" fn $align() -> usize { std::mem::align_of::<$ty>() }
    };
}
layout_query!(effect_pattern_program_size, effect_pattern_program_align, Program);
layout_query!(effect_pattern_warmup_size, effect_pattern_warmup_align, Warmup);
layout_query!(effect_pattern_cache_size, effect_pattern_cache_align, MatcherCache);

fn valid_storage<T>(address: usize) -> bool {
    address != 0 && address % std::mem::align_of::<T>() == 0
}

fn boundary(f: impl FnOnce() -> Result<(), i32>) -> i32 {
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(Ok(())) => 0,
        Ok(Err(code)) => code,
        Err(_) => NATIVE_FAILURE,
    }
}

/// Compile one pattern under the exact reference compiler limits.
///
/// # Safety
/// Nonempty source addresses `len` readable bytes. `storage` addresses an
/// exclusive uninitialized region with the queried Program layout. On success
/// drop it exactly once before returning its storage to R.
#[no_mangle]
pub unsafe extern "C" fn effect_pattern_compile(
    source: *const u8, len: usize, compiled_bytes: usize, depth: u32,
    storage: usize,
) -> i32 {
    boundary(|| {
        if !valid_storage::<Program>(storage) || compiled_bytes == 0 || depth == 0 || len > isize::MAX as usize {
            return Err(INVALID);
        }
        let bytes = if len == 0 { &[] } else {
            if source.is_null() { return Err(INVALID); }
            std::slice::from_raw_parts(source, len)
        };
        let source = std::str::from_utf8(bytes).map_err(|_| INVALID)?;
        let vm = PikeVM::builder()
            .syntax(regex_automata::util::syntax::Config::new().nest_limit(depth))
            .thompson(thompson::Config::new().nfa_size_limit(Some(compiled_bytes)))
            .build(source).map_err(|_| INVALID)?;
        (storage as *mut Program).write(Program(vm));
        Ok(())
    })
}

/// # Safety
/// `handle` is a live program with no remaining cache users; it is consumed.
#[no_mangle]
pub unsafe extern "C" fn effect_pattern_drop(handle: usize) {
    if handle != 0 { std::ptr::drop_in_place(handle as *mut Program); }
}

/// # Safety
/// `handle` is a live program retained throughout this call.
#[no_mangle]
pub unsafe extern "C" fn effect_pattern_state_count(handle: usize) -> usize {
    if handle == 0 { return 0; }
    (*(handle as *const Program)).0.get_nfa().states().len()
}

fn demand(vm: &PikeVM) -> Result<[usize; 6], i32> {
    let nfa = vm.get_nfa();
    if nfa.pattern_len() != 1 { return Err(UNSUPPORTED); }
    let mut stack = 1usize;
    for state in nfa.states() {
        let additional = match state {
            State::Union { alternates } => alternates.len().saturating_sub(1),
            State::BinaryUnion { .. } | State::Capture { .. } => 1,
            State::Fail | State::Match { .. } | State::ByteRange { .. }
            | State::Sparse(_) | State::Dense(_) | State::Look { .. } => 0,
        };
        stack = stack.checked_add(additional).ok_or(OVERFLOW)?;
    }
    let states = nfa.states().len();
    let active = states.checked_mul(4).ok_or(OVERFLOW)?;
    let slots = nfa.group_info().slot_len();
    let capture = states.checked_mul(slots)
        .and_then(|n| n.checked_add(slots.max(2)))
        .and_then(|n| n.checked_mul(2)).ok_or(OVERFLOW)?;
    let fanout = stack.checked_add(1).ok_or(OVERFLOW)?.max(2);
    let warmup = fanout.checked_add(1).ok_or(OVERFLOW)?;
    Ok([stack, active, capture, fanout, warmup, 7])
}

/// Six native logical counts; bytes for the actual Mojo records are computed in Mojo.
///
/// # Safety
/// `handle` is live and `out` addresses six writable usize values.
#[no_mangle]
pub unsafe extern "C" fn effect_pattern_cache_demand(handle: usize, out: *mut usize) -> i32 {
    boundary(|| {
        if handle == 0 || out.is_null() { return Err(INVALID); }
        let result = demand(&(*(handle as *const Program)).0)?;
        std::ptr::copy_nonoverlapping(result.as_ptr(), out, result.len());
        Ok(())
    })
}

fn warmup(program: usize, vm: &PikeVM) -> Result<Warmup, i32> {
    let count = demand(vm)?[3];
    let mut builder = thompson::Builder::new();
    builder.start_pattern().map_err(|_| INVALID)?;
    let mut alternatives = Vec::new();
    alternatives.try_reserve_exact(count).map_err(|_| NATIVE_FAILURE)?;
    for _ in 0..count {
        alternatives.push(builder.add_fail().map_err(|_| INVALID)?);
    }
    let start = builder.add_union(alternatives).map_err(|_| INVALID)?;
    builder.finish_pattern(start).map_err(|_| INVALID)?;
    let nfa = builder.build(start, start).map_err(|_| INVALID)?;
    if nfa.pattern_len() != 1 || nfa.has_empty() { return Err(UNSUPPORTED); }
    let valid = match nfa.state(nfa.start_anchored()) {
        State::Union { alternates } => alternates.len() == count
            && alternates.iter().all(|&id| matches!(nfa.state(id), State::Fail)),
        State::BinaryUnion { alt1, alt2 } => count == 2 && alt1 != alt2
            && matches!(nfa.state(*alt1), State::Fail)
            && matches!(nfa.state(*alt2), State::Fail),
        State::Fail | State::Match { .. } | State::ByteRange { .. }
        | State::Sparse(_) | State::Dense(_) | State::Look { .. } | State::Capture { .. } => false,
    };
    if !valid { return Err(UNSUPPORTED); }
    Ok(Warmup { vm: PikeVM::new_from_nfa(nfa).map_err(|_| INVALID)?, program })
}

/// # Safety
/// `program` is live. `storage` is exclusive uninitialized R storage with the
/// queried Warmup layout. Successful initialization must be dropped once.
#[no_mangle]
pub unsafe extern "C" fn effect_pattern_warmup_new(program: usize, storage: usize) -> i32 {
    boundary(|| {
        if program == 0 || !valid_storage::<Warmup>(storage) { return Err(INVALID); }
        let value = warmup(program, &(*(program as *const Program)).0)?;
        (storage as *mut Warmup).write(value);
        Ok(())
    })
}

/// # Safety
/// Consume the live warmup handle exactly once.
#[no_mangle]
pub unsafe extern "C" fn effect_pattern_warmup_drop(handle: usize) {
    if handle != 0 { std::ptr::drop_in_place(handle as *mut Warmup); }
}

/// # Safety
/// `program` is live. Nonzero `warm` is a live warmup for that program.
/// `storage` is exclusive uninitialized R storage with the queried cache
/// layout. Successful cache must remain exclusive and retire before program.
#[no_mangle]
pub unsafe extern "C" fn effect_pattern_cache_new(program: usize, warm: usize, storage: usize) -> i32 {
    boundary(|| {
        if program == 0 || !valid_storage::<MatcherCache>(storage) { return Err(INVALID); }
        let vm = &(*(program as *const Program)).0;
        let cache = if warm == 0 { vm.create_cache() } else {
            let warmup = &*(warm as *const Warmup);
            if warmup.program != program { return Err(UNSUPPORTED); }
            let mut cache = warmup.vm.create_cache();
            let _ = warmup.vm.is_match(&mut cache, "");
            cache.reset(vm);
            cache
        };
        (storage as *mut MatcherCache).write(MatcherCache { cache, program });
        Ok(())
    })
}

/// # Safety
/// Consume the live cache handle exactly once, with no outstanding searches.
#[no_mangle]
pub unsafe extern "C" fn effect_pattern_cache_drop(handle: usize) {
    if handle != 0 { std::ptr::drop_in_place(handle as *mut MatcherCache); }
}

/// Return 0 for no match, 1 for match, -1 for an ABI/native error.
///
/// # Safety
/// Program is live; cache is live, exclusive, and belongs to this program.
/// Nonempty text addresses `len` readable bytes for this call only.
#[no_mangle]
pub unsafe extern "C" fn effect_pattern_search(
    program: usize, cache: usize, text: *const u8, len: usize,
) -> i32 {
    match catch_unwind(AssertUnwindSafe(|| {
        if program == 0 || cache == 0 || len > isize::MAX as usize { return Err(INVALID); }
        let cache = &mut *(cache as *mut MatcherCache);
        if cache.program != program { return Err(UNSUPPORTED); }
        let bytes = if len == 0 { &[] } else {
            if text.is_null() { return Err(INVALID); }
            std::slice::from_raw_parts(text, len)
        };
        let vm = &(*(program as *const Program)).0;
        Ok(i32::from(vm.is_match(&mut cache.cache, bytes)))
    })) {
        Ok(Ok(value)) => value,
        Ok(Err(_)) | Err(_) => -1,
    }
}
