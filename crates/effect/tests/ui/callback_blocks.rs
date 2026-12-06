use effect::{
    codec, effect, effect_all, effect_map, effect_sync, effect_try_sync, service, stream, workflow,
};
fn check(
    storage: &effect::EffectConstruction<(), &'static str>,
    scopes: &effect::PreparedScopePool<&'static str>,
    memory: &effect::StreamBodyMemory<usize, &'static str>,
) {
    struct Owned(String);
    let owned = Owned(String::from("Maya"));
    let ingress: effect::Effect<String, &'static str> = effect_try_sync! {
        once; body { Ok(owned.0) },
    };
    let mapped = effect_map! { program: ingress, map |name: String| { name.len() } };
    let _: effect::Effect<Vec<usize>, &'static str> = effect_all! {
        items { item!(mapped); for count in [2usize, 3] { item!(effect_sync! { body { count } }); } },
    };
    let _: effect::Stream<usize, &'static str, ()> = stream! {
        body; storage: storage, memory: memory, body: {
        let menu: effect::Stream<usize, &'static str, ()> = stream! { iterable { [1usize].into_iter() }, };
        yield_from!(menu);
        yield 2usize;
        },
    };
    let _: effect::PureCodec<usize, usize> = codec! {
        pure; decode |n: &usize| { Ok(*n) }, encode |n: &usize| { Ok(*n) },
    };
    let _: effect::Effect<usize, &'static str> = service! {
        storage: storage, scopes: scopes,
        handle: String::from("Maya"), on_error |error: &'static str| { error },
        run |_name: &String| {
            service! {
                future |name: &String| { let length = name.len(); async move { Ok::<_, &'static str>(length) } },
            }?
        },
    };
    let owned = std::sync::Mutex::new(Some(Owned(String::from("Maya"))));
    let _: effect::Effect<String, &'static str> = effect! {
        bind;
        program: effect_sync! { body { () }, },
        body: move |_| {
            let value = owned.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take();
            effect_try_sync! {
                once;
                body: move || value.map(|value| value.0).ok_or("consumed"),
            }
        },
    };
    let source: effect::Effect<String, &'static str> = effect_sync! { body { String::from("Maya") }, };
    let _: effect::Effect<usize, &'static str> = effect! {
        bind;
        body |name| { effect_sync! { once; body: move || name.len(), } },
        program: source,
    };
    let _: effect::workflow::Durable<String, &'static str, ()> = workflow! {
        result; value: Ok(String::from("owned workflow value")),
    };
}

fn main() {
    let _: fn(
        &effect::EffectConstruction<(), &'static str>,
        &effect::PreparedScopePool<&'static str>,
        &effect::StreamBodyMemory<usize, &'static str>,
    ) = check;
}
