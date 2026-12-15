use super::run_ok;
use effect::effect_sync;
use effect_cms::{definitions::*, mutations as m, queries as q, validation as v};
use std::{
    collections::BTreeMap,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};
type Error = std::fmt::Error;
fn request() -> Result<effect_server::Request, String> {
    let native = http::Request::builder()
        .method("POST")
        .uri("/source")
        .body(effect_server::native::axum::body::Body::empty())
        .map_err(|error| error.to_string())?;
    let cancel = effect::Cancellation::try_new().map_err(|error| error.to_string())?;
    effect_server::Request::from_native(native, cancel).map_err(|error| error.to_string())
}
fn relation() -> ResourceRelationDefinition {
    ResourceRelationDefinition {
        name: "target".into(),
        target: ResourceKind::new("target"),
        cardinality: "many_to_one".into(),
        keys: vec![ResourceRelationKeyDefinition {
            source: ResourceFieldKey::new("target_id"),
            target: ResourceFieldKey::new("id"),
            r#type: "string".into(),
        }],
        operations: vec!["select".into()],
        ..Default::default()
    }
}
fn registry() -> Arc<dyn Registry + Send + Sync> {
    Arc::new(new_definition_registry([ResourceDefinition {
        kind: ResourceKind::new("source"),
        relations: vec![relation()],
        ..Default::default()
    }]))
}
fn selection() -> Result<q::RelationSelection, String> {
    let descriptor = new_resource_relation_descriptor(ResourceKind::new("source"), relation())
        .map_err(|error| error.to_string())?;
    let key = q::new_relation_string_key(ResourceFieldKey::new("id"), "selected")
        .map_err(|error| error.to_string())?;
    q::new_relation_selection(&descriptor, "", vec![key]).map_err(|error| error.to_string())
}

#[test]
fn relation_zero_services_publish_nothing_and_factories_refuse_unbound_capabilities()
-> Result<(), String> {
    assert!(
        run_ok(
            q::RelationLookupService::<Error, ()>::default()
                .lookup(q::RelationLookupInput::default())
        )?
        .is_none()
    );
    assert!(
        run_ok(
            v::RelationValidationService::<Error, ()>::default()
                .validate(v::RelationValidationInput::default())
        )?
        .is_none()
    );
    assert!(
        run_ok(
            m::RelationMutationService::<Error, ()>::default()
                .execute(m::RelationMutationInput::default())
        )?
        .is_none()
    );
    assert!(
        q::new_relation_lookup_service::<Error, ()>(
            registry(),
            q::RelationLookupBinding::default(),
            q::RelationLookupOptions::default()
        )
        .is_err()
    );
    assert!(
        v::new_relation_validation_service::<Error, ()>(
            registry(),
            v::RelationValidationBinding::default()
        )
        .is_err()
    );
    assert!(
        m::new_relation_mutation_service::<Error, ()>(m::RelationMutationBinding::default())
            .is_err()
    );
    Ok(())
}

#[test]
fn relation_descriptor_and_selection_reject_wrong_identity_key_shape_and_operations()
-> Result<(), String> {
    let descriptor = new_resource_relation_descriptor(ResourceKind::new("source"), relation())
        .map_err(|error| error.to_string())?;
    assert!(descriptor.is_valid() && descriptor.allows("select"));
    assert!(!descriptor.allows("delete"));
    let int_key = q::new_relation_int_key(ResourceFieldKey::new("id"), 1)
        .map_err(|error| error.to_string())?;
    assert!(q::new_relation_selection(&descriptor, "", vec![int_key]).is_err());
    assert!(q::new_relation_selection(&descriptor, "", vec![]).is_err());
    let selected = selection()?;
    assert!(selected.belongs_to(&descriptor));
    assert_eq!(
        selected
            .keys()
            .first()
            .ok_or("missing selected key")?
            .string_value(),
        Some(b"selected".as_slice())
    );
    assert!(
        new_resource_relation_descriptor(
            ResourceKind::new("source"),
            ResourceRelationDefinition {
                cardinality: "unknown".into(),
                ..relation()
            }
        )
        .is_err()
    );
    assert!(!ResourceRelationDescriptor::default().is_valid());
    assert!(!q::RelationSelection::default().is_valid());
    Ok(())
}

#[test]
fn relation_lookup_is_lazy_reusable_and_publishes_hydrated_selection() -> Result<(), String> {
    let admitted = Arc::new(AtomicUsize::new(0));
    let looked = Arc::new(AtomicUsize::new(0));
    let count = admitted.clone();
    let observe = looked.clone();
    let record = q::new_relation_lookup_record(selection()?, "Selected".into(), "/selected".into())
        .map_err(|error| error.to_string())?;
    let binding = q::new_relation_lookup_binding::<Error, ()>(
        ResourceKind::new("source"),
        "target",
        Arc::new(move |_| {
            let count = count.clone();
            effect_sync! {body: move || { count.fetch_add(1, Ordering::SeqCst); },}
        }),
        Arc::new(move |query| {
            let query = query.clone();
            let record = record.clone();
            let observe = observe.clone();
            effect::effect_try_sync! {
                body: move || {
                    observe.fetch_add(1, Ordering::SeqCst);
                    q::observe_relation_lookup(
                        &query,
                        vec![record.clone()],
                        vec![record.clone()],
                        vec![],
                        1,
                        query.revision(),
                    )
                    .map_err(|_| std::fmt::Error)
                },
            }
        }),
    )
    .map_err(|error| error.to_string())?;
    let service = q::new_relation_lookup_service(
        registry(),
        binding,
        q::RelationLookupOptions {
            default_page_size: 10,
            ..Default::default()
        },
    )
    .map_err(|error| error.to_string())?;
    assert!(matches!(
        run_ok(service.lookup(q::RelationLookupInput::default()))?,
        Some(q::RelationLookupOutcome::Rejected(_))
    ));
    assert_eq!(admitted.load(Ordering::SeqCst), 0);
    let program = service.lookup(q::RelationLookupInput {
        request: Some(request()?),
        source: ResourceKind::new("source"),
        relation: "target".into(),
        mode: q::RelationLookupMode::new(q::RELATION_LOOKUP_CHOICES),
        selected: vec![selection()?],
        ..Default::default()
    });
    assert_eq!(looked.load(Ordering::SeqCst), 0);
    for _ in 0..2 {
        let outcome = run_ok(program.clone())?.ok_or("missing lookup outcome")?;
        assert!(matches!(outcome, q::RelationLookupOutcome::Found(_)));
        let result = outcome.result().ok_or("missing lookup result")?;
        assert!(result.is_valid());
        assert_eq!(result.selected().len(), 1);
    }
    assert_eq!(admitted.load(Ordering::SeqCst), 2);
    assert_eq!(looked.load(Ordering::SeqCst), 2);
    Ok(())
}

fn mutation_service(
    before: &Arc<AtomicUsize>,
    written: &Arc<AtomicUsize>,
) -> Result<m::RelationMutationService<Error, ()>, String> {
    let b = before.clone();
    let w = written.clone();
    let binding = m::new_relation_mutation_binding::<Error, ()>(
        ResourceKind::new("source"),
        "target",
        Arc::new(move |draft: v::RelationRowsDraft| {
            let b = b.clone();
            effect_sync! {body: move || {
                b.fetch_add(1, Ordering::SeqCst);
                m::observe_relation_before_accepted(draft.clone())
            },}
        }),
        Arc::new(move |request: m::RelationMutationRequest| {
            let w = w.clone();
            effect_sync! {body: move || {
                w.fetch_add(1, Ordering::SeqCst);
                m::observe_relation_mutation_applied(&request, "revision")
            },}
        }),
    )
    .map_err(|error| error.to_string())?;
    m::new_relation_mutation_service(binding).map_err(|error| error.to_string())
}

fn validation_service(
    checked: &Arc<AtomicUsize>,
    application: &Arc<AtomicUsize>,
) -> Result<v::RelationValidationService<Error, ()>, String> {
    let count = checked.clone();
    let applied = application.clone();
    let binding = v::new_relation_validation_binding::<Error, ()>(
        ResourceKind::new("source"),
        "target",
        Arc::new(move |draft| {
            let count = count.clone();
            effect::effect_try_sync! {
                body: move || {
                    count.fetch_add(1, Ordering::SeqCst);
                    v::observe_relation_rows_validated(draft.clone())
                        .map_err(|_| std::fmt::Error)
                },
            }
        }),
        Arc::new(move |_| {
            let applied = applied.clone();
            effect_sync! {body: move || {
                applied.fetch_add(1, Ordering::SeqCst);
                v::RelationRowsApplicationResult::default()
            },}
        }),
    )
    .map_err(|error| error.to_string())?;
    v::new_relation_validation_service(registry(), binding).map_err(|error| error.to_string())
}

#[test]
fn relation_validation_detaches_rows_and_mutation_consumes_claim_once() -> Result<(), String> {
    let checked = Arc::new(AtomicUsize::new(0));
    let application = Arc::new(AtomicUsize::new(0));
    let service = validation_service(&checked, &application)?;
    assert!(matches!(
        run_ok(service.validate(v::RelationValidationInput::default()))?,
        Some(v::RelationValidationOutcome::Rejected(_))
    ));
    assert_eq!(checked.load(Ordering::SeqCst), 0);
    let input = v::RelationValidationInput {
        request: Some(request()?),
        source: ResourceKind::new("source"),
        relation: "target".into(),
        source_id: "parent".into(),
        operation: "select".into(),
        rows: vec![v::RelationRowInput {
            key: "row".into(),
            selection: selection()?,
            operation: "select".into(),
            values: BTreeMap::from([(ResourceFieldKey::new("caption"), "original".into())]),
            ..Default::default()
        }],
        ..Default::default()
    };
    let outcome = run_ok(service.validate(input))?.ok_or("missing validation outcome")?;
    let v::RelationValidationOutcome::Accepted(rows) = outcome else {
        return Err("expected admitted rows".into());
    };
    assert!(rows.is_valid());
    assert_eq!(checked.load(Ordering::SeqCst), 1);
    assert_eq!(application.load(Ordering::SeqCst), 1);
    let mut projection = rows.rows();
    projection
        .first_mut()
        .ok_or("missing projected row")?
        .values
        .insert(ResourceFieldKey::new("caption"), "changed".into());
    assert_eq!(
        rows.rows()
            .first()
            .ok_or("missing stored row")?
            .values
            .get(&ResourceFieldKey::new("caption"))
            .map(String::as_str),
        Some("original")
    );
    let before = Arc::new(AtomicUsize::new(0));
    let written = Arc::new(AtomicUsize::new(0));
    let mutation = mutation_service(&before, &written)?;
    assert!(matches!(
        run_ok(mutation.execute(m::RelationMutationInput::default()))?,
        Some(m::RelationMutationOutcome::Rejected(_))
    ));
    let input = m::RelationMutationInput {
        source: ResourceKind::new("source"),
        relation: "target".into(),
        source_id: "parent".into(),
        rows,
        ..Default::default()
    };
    let outcome = run_ok(mutation.execute(input.clone()))?.ok_or("missing mutation outcome")?;
    let m::RelationMutationOutcome::Applied(applied) = outcome else {
        return Err("expected applied mutation".into());
    };
    assert_eq!(applied.revision(), "revision");
    assert!(matches!(
        run_ok(mutation.execute(input))?,
        Some(m::RelationMutationOutcome::Rejected(_))
    ));
    assert_eq!(before.load(Ordering::SeqCst), 1);
    assert_eq!(written.load(Ordering::SeqCst), 1);
    Ok(())
}
