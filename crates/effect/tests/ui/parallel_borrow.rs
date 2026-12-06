use effect::{Defect, Effect, HasTaskSpawner, ScheduledTask, TaskSpawner};
use std::num::NonZeroUsize;
struct Environment;
impl HasTaskSpawner for Environment {
    type Tasks = Self;
    fn task_spawner(&self) -> &Self { self }
}
impl TaskSpawner for Environment {
    fn spawn(&self, _: ScheduledTask) -> Result<(), Defect> { Ok(()) }
}
fn check(storage: &effect::EffectConstruction<Environment, ()>, execution: &effect::PreparedScopedExecution<()>) {
    let _ = Effect::<&String, (), Environment>::for_each_concurrent(storage, execution, NonZeroUsize::MIN, vec![String::new()], |input| {
        Effect::sync(move || input)
    });
}

fn main() {
    let _: fn(&effect::EffectConstruction<Environment, ()>, &effect::PreparedScopedExecution<()>) = check;
}
