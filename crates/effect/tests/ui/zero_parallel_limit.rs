use effect::{Defect, Effect, HasTaskSpawner, ScheduledTask, TaskSpawner};
struct Environment;
impl HasTaskSpawner for Environment {
    type Tasks = Self;
    fn task_spawner(&self) -> &Self { self }
}
impl TaskSpawner for Environment {
    fn spawn(&self, _: ScheduledTask) -> Result<(), Defect> { Ok(()) }
}
fn check(storage: &effect::EffectConstruction<Environment, ()>, execution: &effect::PreparedScopedExecution<()>) {
    let _ = Effect::<usize, (), Environment>::all_concurrent(storage, execution, 0, Vec::new());
}

fn main() {
    let _: fn(&effect::EffectConstruction<Environment, ()>, &effect::PreparedScopedExecution<()>) = check;
}
