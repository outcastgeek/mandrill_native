use effect::{Effect, effect};
struct Message(String);
fn check(storage: &effect::EffectConstruction<(), String>, scopes: &effect::PreparedScopePool<String>) {
    let _program: Effect<Message, String> = effect! {
        storage: storage; scopes: scopes;
        let value = Effect::sync(|| String::from("owned"))?;
        let size = match value { text if text.len() > 2 => Effect::succeed(text.len())?, text => text.len() };
        if size > 0 { let name = Effect::sync(|| String::from("yes"))?; Message(name) }
        else { Message(String::from("no")) }
    };
}

fn main() {
    let _: fn(&effect::EffectConstruction<(), String>, &effect::PreparedScopePool<String>) = check;
}
