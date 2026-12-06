use effect::{Effect, Release, ResourceBinding, effect};
use effect::memory::RunFrames;
use std::sync::Arc;

struct Native(String);

fn owned_resource_run(storage: &effect::EffectConstruction<(), String>, frames: RunFrames) {
    let selected = storage.try_clone().expect("resource construction authority");
    let program: Effect<String, String> = effect! {
        let storage = selected.try_clone().expect("per-run resource construction authority");
        let handle = ResourceBinding::new(
            Effect::sync(|| Native(String::from("resource"))),
            |native, _reason| Release::try_future(move |_token| async move {
                drop(native);
                Ok(())
            }),
        )?;
        let contents = handle.access(&storage, |native| native.0.clone())?;
        contents
    };
    let (_driver, _observer) = program.try_owned_run_with_frames(
        Arc::new(()), frames, |error| error.to_string(),
    ).expect("owned-run handles");
}

fn main() {}
