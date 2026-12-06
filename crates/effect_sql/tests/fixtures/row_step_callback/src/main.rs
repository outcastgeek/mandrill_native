//! Must be rejected by the normal DSL lint: callback tokens remain handwritten.
mod unrelated {
    pub use effect_sql::validate;
}
fn main() {
    let _step = effect_sql::row! {
        step;
        validate::<u8, u8, ()>(7, |value| {
            let _handwritten = unrelated::validate::<u8, u8, ()>(value, Ok);
            Ok(value)
        })
    };
}

fn program(memory: &effect_sql::__private::effect::memory::PreparedMemory<'static>, execution: &effect_sql::__private::effect::PreparedScopedExecution<effect_sql::RowError>) {
    let _decoder: Result<effect_sql::RowDecoder<u8, ()>, _> = effect_sql::row! {
        capacity(memory, effect_sql::__private::effect::memory::RegionId(0), 1, execution);
        factory: |_context| {
            let _handwritten = unrelated::validate::<u8, u8, ()>(7, Ok);
            async { Ok(7) }
        },
    };
}

#[global_allocator]
static PROCESS_ALLOCATOR: effect_sql::__private::effect::memory::ProgramAllocator =
    effect_sql::__private::effect::memory::ProgramAllocator::with_process_root(effect_sql::__private::effect::memory::Bytes::new(64 * 1024 * 1024));
