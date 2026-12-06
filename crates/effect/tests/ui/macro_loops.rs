use effect::{Effect,effect};
struct Owned(String);
fn check(storage: &effect::EffectConstruction<(), ()>, scopes: &effect::PreparedScopePool<()>) {
 let _:Effect<String,(),()>=effect! {
        storage: storage; scopes: scopes;
  let mut value=Owned(String::new());
  'outer: for index in 0..3 {
   let next=Effect::sync(move||Some(index))?;
   let Some(index)=next else { return value.0; };
   if index==0 { continue; }
   loop { value.0.push('a'); break 'outer; }
  }
  value.0
 };
}

fn main() {
    let _: fn(&effect::EffectConstruction<(), ()>, &effect::PreparedScopePool<()>) = check;
}
