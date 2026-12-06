#![deny(semicolon_in_expressions_from_macros)]
use fx::*;
use std::{num::NonZeroUsize, sync::Arc};
#[path = "../../support/scope_memory.rs"]
#[allow(dead_code, reason = "this scenario only prepares and executes its scope")]
/// Sets up regional scoped execution for dependency-cache operations.
mod scope_memory;
/// Builds a nonzero limit from a positive fixture constant.
fn nz(n: usize) -> NonZeroUsize {
    assert!(n > 0, "positive fixture budget");
    NonZeroUsize::MIN.saturating_add(n - 1)
}
/// Selects bounded parsing that rejects unknown and duplicate fields.
fn policy() -> ParsePolicy {
    ParsePolicy {
        limits: ParseLimits {
            bytes: nz(4096),
            depth: nz(16),
            nodes: nz(128),
            collection: nz(16),
            issues: nz(8),
        },
        errors: SchemaErrorMode::First,
        unknown_fields: UnknownFields::Reject,
        duplicate_fields: DuplicateFields::Reject,
    }
}
/// Extracts the successful payload or renders the fixture's terminal category.
fn success<A, E>(exit: Exit<A, E>) -> Result<A, String> {
    match exit {
        Exit::Success(value) => Ok(value),
        Exit::Fail(_) => Err("reference consumer failed".into()),
        Exit::Die(error) => Err(format!("reference consumer defect: {error:?}")),
        Exit::Interrupted => Err("reference consumer interrupted".into()),
        Exit::FinalizationFailed(_) => Err("reference consumer cleanup failed".into()),
    }
}
/// Decode environment supplying an effectful field default.
struct Decode {
    /// Default integer inserted when the input omits its field.
    value: i64,
}
/// Encode environment for a schema with no encode-time capabilities.
struct Encode;
/// Schema value used to check field defaulting and owned text round-trip.
struct Record {
    /// Integer supplied by the decode environment when absent from the request.
    value: i64,
    /// Owned name taken from the request.
    name: String,
}
/// Exercise the shared reference-update scenario against the supplied host capabilities.
pub async fn exercise<R: HasClock + HasTaskSpawner + Send + Sync + 'static>(
    environment: Arc<R>,
    backing: &'static fx::memory::RegionAllocator<'static>,
) -> Result<(), String> {
    let field = json_i64().into_effect::<Decode, Encode>();
    let codec=schema!{struct Record{#[schema(default_with = ||service! { env: |env:&Decode|env.value, })]value:field,name:json_string().into_effect::<Decode,Encode>()}policy:policy(),representation:JsonRepresentation,unknown_fields:UnknownFields::Reject}.map_err(|error|format!("native definition: {error:?}"))?;
    let record = success(
        codec
            .decode_once(JsonValue::Object(
                [("name".to_owned(), JsonValue::String("owned".to_owned()))]
                    .into_iter()
                    .collect(),
            ))
            .run(Arc::new(Decode { value: 42 }))
            .await,
    )?;
    assert_eq!(record.value, 42);
    assert_eq!(record.name, "owned");
    let bytes = success(
        codec
            .write_once(
                record,
                JsonWriterPolicy {
                    bytes: nz(4096),
                    depth: nz(16),
                },
            )
            .run(Arc::new(Encode))
            .await,
    )?;
    assert!(
        std::str::from_utf8(&bytes)
            .map_err(|error| format!("UTF8: {error}"))?
            .contains("42")
    );
    /// Move-only string used to verify consuming iteration of a boxed array.
    struct Owned(/** Payload moved out of its wrapper into the collected result. */ String);
    let items: Box<[Owned; 2]> = Box::new([Owned("first".to_owned()), Owned("second".to_owned())]);
    let moved: Vec<_> = items.into_iter().map(|value| value.0).collect();
    assert_eq!(moved.len(), 2);
    let memory = scope_memory::ScopeMemory::prepare_in(8, 4, true, backing)
        .map_err(|error| format!("reference consumer memory: {error:?}"))?;
    let storage = memory.construction(|error| panic!("reference scope storage refused: {error:?}"))
        .map_err(|error| format!("reference consumer construction: {error:?}"))?;
    let program: Effect<(), SharedValue<DependencyCacheError<()>>, R> = effect_scope! {
    storage: &storage, execution: &memory.execution,
    body: move |scope| {
                effect! {
                    let cache=dependency_cache! { scope: scope.clone(), policy: DependencyCachePolicy{retention:nz(2),maximum_active:nz(2),maximum_dependencies:nz(2),key_equal:Arc::new(|left:&usize,right|left==right),dependency_equal:Arc::new(|left:&String,right|left==right),cache_failure:Arc::new(|_:&()|false),ttl:CacheTtl::Fixed(None)}, load: |key|{let key=*key;effect_sync! { body: move ||(key,vec!["schema".to_owned()]), }}, }?;
                    let first=cache.get_observed(1)?;assert_eq!(first.observation,CacheObservation::Loaded);
                    let retained=cache.get_observed(1)?;assert_eq!(retained.observation,CacheObservation::Retained);
                    cache.set(1,7,vec!["schema".to_owned()])?;
                    let set=cache.try_get(1)?;let set=match set{Some(value)=>value,None=>effect_die! { defect: Defect::new("set retained"), }?};assert_eq!(set.with(|value|*value),Ok(7));
                    cache.invalidate_dependency("schema".to_owned())?;let missing=cache.try_get(1)?;assert!(missing.is_none());
                }
            },
    };
    success(program.run_with_frames(environment, memory.frames.try_clone()
        .map_err(|error| format!("reference consumer frames: {error:?}"))?).await)?;
    Ok(())
}
