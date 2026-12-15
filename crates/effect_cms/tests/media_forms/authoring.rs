use super::*;
use effect::{effect_future, effect_sync};
use effect_cms::{authoring::*, commands::InputBytes};
use std::{
    collections::BTreeMap,
    sync::{
        PoisonError,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
    time::Duration,
};
#[test]
fn provider_json_shape_fences_escape_repair_and_custom_fallback_signals() -> Result<(), String> {
    let field = AuthoringTranslationField {
        name: "content".into(),
        value: "Hello".into(),
        format: "markdown".into(),
    };
    assert_eq!(
        serde_json::to_string(&vec![field]).map_err(|error| error.to_string())?,
        r#"[{"name":"content","value":"Hello","format":"markdown"}]"#
    );
    let parsed = parse_authoring_translation_fields_json(
        "```json\n{\"fields\":{\"body\":\"Use \\#tag\"}}\n```",
    )
    .map_err(|error| error.to_string())?;
    assert_eq!(
        parsed
            .get(&InputBytes::from("body"))
            .map(InputBytes::as_bytes),
        Some(br"Use \#tag".as_slice())
    );
    assert!(parse_authoring_translation_fields_json("{broken").is_err());
    let signals = AuthoringTranslationSignals {
        translating: "customTranslating".into(),
        status_text: "customStatus".into(),
        ..Default::default()
    };
    let fallback_json = authoring_translation_fallback_signals_json(&signals, "failed")
        .map_err(|error| error.to_string())?;
    let value: serde_json::Value =
        serde_json::from_str(&fallback_json).map_err(|error| error.to_string())?;
    assert_eq!(
        value.get("customTranslating"),
        Some(&serde_json::json!(false))
    );
    assert_eq!(
        value.get("customStatus"),
        Some(&serde_json::json!("failed"))
    );
    assert!(value.get("locTranslating").is_none());
    let mut zero_timeout = options(None, &["fr"])?;
    zero_timeout.timeout = Duration::ZERO;
    assert!(matches!(
        new_localized_authoring_translation_handler(zero_timeout),
        Err(AuthoringConfigError::InvalidTimeout)
    ));
    Ok(())
}
#[test]
fn normalization_dedupes_targets_and_keeps_exact_nonblank_field_values() -> Result<(), String> {
    let normalizer = |s: &InputBytes| {
        InputBytes::from(String::from_utf8_lossy(&s.as_bytes().to_ascii_lowercase()).into_owned())
    };
    let targets = normalize_target_languages(
        &" EN ".into(),
        &[
            " fr ".into(),
            "FR".into(),
            "en".into(),
            "".into(),
            "pt".into(),
        ],
        Some(&normalizer),
    );
    assert_eq!(
        targets,
        vec![InputBytes::from("fr"), InputBytes::from("pt")]
    );
    let fields = normalize_authoring_fields(&[
        AuthoringTranslationField {
            name: " body ".into(),
            value: "\n line one\nline two \n".into(),
            format: " markdown ".into(),
        },
        AuthoringTranslationField {
            name: "blank".into(),
            value: " \n ".into(),
            ..Default::default()
        },
    ]);
    assert_eq!(fields.len(), 1);
    let first = fields.first().ok_or("missing normalized field")?;
    assert_eq!(first.name.as_bytes(), b"body");
    assert_eq!(first.value.as_bytes(), b"\n line one\nline two \n");
    assert_eq!(
        authoring_field_format_map(&fields)
            .get(&InputBytes::from("body"))
            .map(InputBytes::as_bytes),
        Some(b"markdown".as_slice())
    );
    Ok(())
}
fn initialized_form(targets: &[&str]) -> Arc<effect_server::ByteFormData> {
    Arc::new(effect_server::ByteFormData {
        values: [
            (b"scope".to_vec(), vec![b"primary".to_vec()]),
            (b"widget_key".to_vec(), vec![b"primary_body".to_vec()]),
            (b"source_language".to_vec(), vec![b"en".to_vec()]),
            (
                b"target_language".to_vec(),
                targets.iter().map(|v| v.as_bytes().to_vec()).collect(),
            ),
            (b"field_name".to_vec(), vec![b" content ".to_vec()]),
            (b"field_value".to_vec(), vec![b"hello\nworld".to_vec()]),
            (b"field_format".to_vec(), vec![b"markdown".to_vec()]),
        ]
        .into(),
    })
}
type Env = super::native_http::Env;
fn translation_scopes<R: Send + Sync + 'static>(
    storage: &super::native_http::TransportStorage<R, AuthoringTranslationError<String>>,
) -> Result<AuthoringTranslationScopes<String, R>, String> {
    let execution = storage.execution().map_err(|error| error.to_string())?;
    AuthoringTranslationScopes::new(&storage.construction, &execution)
        .map_err(|error| error.to_string())
}
fn options_with_storage(
    translator: Option<AuthoringTranslator<String, Env>>,
    targets: &[&str],
    storage: &super::native_http::TransportStorage<Env, AuthoringTranslationError<String>>,
) -> Result<LocalizedAuthoringTranslationHandlerOptions<String, String, Env>, String> {
    let internal_error_status =
        effect_server::BodyStatus::new(http::StatusCode::INTERNAL_SERVER_ERROR)
            .map_err(|error| error.to_string())?;
    Ok(LocalizedAuthoringTranslationHandlerOptions {
        translator,
        translation_scopes: translation_scopes(storage)?,
        timeout: Duration::from_secs(1),
        require_access: None,
        translate_key: None,
        normalize_language: None,
        internal_error_status,
        deliver_patch: None,
        form_policy: form_policy(),
        form: Some(initialized_form(targets)),
    })
}
fn options(
    translator: Option<AuthoringTranslator<String, Env>>,
    targets: &[&str],
) -> Result<LocalizedAuthoringTranslationHandlerOptions<String, String, Env>, String> {
    let storage = super::native_http::TransportStorage::prepare(AuthoringTranslationError::Memory)
        .map_err(|error| error.to_string())?;
    options_with_storage(translator, targets, &storage)
}

fn deliver(
    options: LocalizedAuthoringTranslationHandlerOptions<String, String, Env>,
) -> Result<super::native_http::Response, String> {
    let route =
        new_localized_authoring_translation_handler(options).map_err(|error| error.to_string())?;
    super::native_http::deliver(route, Arc::new(AuthoringHandlerError::Delivery), |error| {
        AuthoringHandlerError::Delivery(effect_server::ServerError::Memory(error))
    })
}
#[test]
fn localized_translation_delivers_native_multiline_signal_patch_and_unavailable_branch()
-> Result<(), String> {
    let translator: AuthoringTranslator<String, Env> = Arc::new(|_, timeout, input| {
        assert_eq!(timeout, Duration::from_secs(1));
        assert_eq!(
            input
                .fields
                .with(|fields| fields.first().map_or_default(|f| f.value.clone()))
                .as_bytes(),
            b"hello\nworld"
        );
        effect_sync! {once;body:move ||AuthoringTranslationResult{target_language:input.target_language,fields:effect_cms::definitions::SharedMap::new([("content".into(),"bonjour\nmonde".into())].into())}}
    });
    let response = deliver(options(Some(translator), &["fr"])?)?;
    assert_eq!(response.status, http::StatusCode::OK);
    assert!(
        response
            .headers
            .get(http::header::CONTENT_TYPE)
            .and_then(|value| value.to_str().ok())
            .is_some_and(|value| value.contains("text/event-stream"))
    );
    assert!(response.body.contains("datastar-patch-signals"));
    assert!(response.body.contains("bonjour\\nmonde"));
    assert!(response.body.contains("markdown"));
    let unavailable = deliver(options(None, &["fr"])?)?;
    assert_eq!(unavailable.status, http::StatusCode::OK);
    assert!(
        unavailable
            .headers
            .get(http::header::CONTENT_TYPE)
            .and_then(|value| value.to_str().ok())
            .is_some_and(|value| value.contains("text/event-stream"))
    );
    assert!(
        unavailable
            .body
            .contains("localized_tabs.auto_translate_unavailable")
    );
    assert!(!unavailable.body.contains("bonjour"));
    Ok(())
}
#[test]
fn translation_normalizes_targets_and_runs_distinct_targets_concurrently() -> Result<(), String> {
    let barrier = Arc::new(tokio::sync::Barrier::new(2));
    let calls = Arc::new(AtomicUsize::new(0));
    let count = calls.clone();
    let translator: AuthoringTranslator<String, Env> = Arc::new(move |_, _, input| {
        let barrier = barrier.clone();
        let count = count.clone();
        effect_future! {once;body:move |_|async move{count.fetch_add(1,Ordering::SeqCst);barrier.wait().await;AuthoringTranslationResult{target_language:input.target_language.clone(),fields:effect_cms::definitions::SharedMap::new([("content".into(),input.target_language)].into())}}}
    });
    let storage = super::native_http::TransportStorage::prepare(AuthoringTranslationError::Memory)
        .map_err(|error| error.to_string())?;
    let mut config = options_with_storage(Some(translator), &[" fr ", "FR", "en", "pt"], &storage)?;
    config.normalize_language = Some(Arc::new(|s| {
        String::from_utf8_lossy(&s.as_bytes().to_ascii_lowercase())
            .into_owned()
            .into()
    }));
    let response = deliver(config)?;
    assert_eq!(response.status, http::StatusCode::OK);
    assert!(response.headers.contains_key(http::header::CONTENT_TYPE));
    assert_eq!(
        calls.load(Ordering::SeqCst),
        2,
        "response {}; translation frames: {:?}",
        response.body,
        storage.frames.usage()
    );
    assert!(response.body.contains("fr"));
    assert!(response.body.contains("pt"));
    Ok(())
}
struct OnDrop(Arc<AtomicBool>);
impl Drop for OnDrop {
    fn drop(&mut self) {
        self.0.store(true, Ordering::SeqCst);
    }
}
#[test]
fn translator_deadline_cancels_hung_future_and_renders_failure_patch() -> Result<(), String> {
    let dropped = Arc::new(AtomicBool::new(false));
    let guard = dropped.clone();
    let observed = Arc::new(std::sync::Mutex::new(None));
    let deadline = observed.clone();
    let translator: AuthoringTranslator<String, Env> = Arc::new(move |_, timeout, _| {
        *deadline.lock().unwrap_or_else(PoisonError::into_inner) = Some(timeout);
        let guard = guard.clone();
        effect_future! {once;body:move |cancel|async move{let _guard=OnDrop(guard);let _ = cancel.cancelled().await;AuthoringTranslationResult::default()}}
    });
    let mut config = options(Some(translator), &["fr"])?;
    config.timeout = Duration::from_millis(20);
    let response = deliver(config)?;
    assert_eq!(response.status, http::StatusCode::OK);
    assert!(
        response
            .headers
            .get(http::header::CONTENT_TYPE)
            .and_then(|value| value.to_str().ok())
            .is_some_and(|value| value.contains("text/event-stream"))
    );
    assert!(
        response
            .body
            .contains("localized_tabs.auto_translate_failed")
    );
    assert_eq!(
        *observed.lock().unwrap_or_else(PoisonError::into_inner),
        Some(Duration::from_millis(20))
    );
    assert!(dropped.load(Ordering::SeqCst));
    Ok(())
}
#[test]
fn access_reply_precedes_translator_and_form_parsing() -> Result<(), String> {
    let calls = Arc::new(AtomicUsize::new(0));
    let counter = calls.clone();
    let translator: AuthoringTranslator<String, Env> = Arc::new(move |_, _, _| {
        counter.fetch_add(1, Ordering::SeqCst);
        effect_sync! {body:AuthoringTranslationResult::default}
    });
    let forbidden = effect_server::BodyStatus::new(http::StatusCode::FORBIDDEN)
        .map_err(|error| error.to_string())?;
    let mut config = options(Some(translator), &["fr"])?;
    config.require_access = Some(Arc::new(move |_| {
        effect_sync! {body:move ||Some(effect_server::reply!{status(forbidden);text("denied".to_owned())})}
    }));
    let response = deliver(config)?;
    assert_eq!(response.status, http::StatusCode::FORBIDDEN);
    assert!(response.headers.contains_key(http::header::CONTENT_TYPE));
    assert_eq!(response.body, "denied");
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    Ok(())
}
#[test]
fn concurrent_translation_callbacks_share_the_normalized_field_backing_store() -> Result<(), String>
{
    let changed = Arc::new(tokio::sync::Notify::new());
    let observed = Arc::new(AtomicBool::new(false));
    let seen = observed.clone();
    let translator: AuthoringTranslator<String, Env> = Arc::new(move |_, _, input| {
        let changed = changed.clone();
        let seen = seen.clone();
        effect_future! {once;body:move |_|async move{
          if input.target_language == "fr" {
              assert!(input.fields.with_element_mut(0, |field| field.value = "updated".into()));
              changed.notify_one();
          } else {
              changed.notified().await;
              seen.store(
                  input.fields.with(|fields| {
                      fields
                          .first()
                          .is_some_and(|field| field.value == "updated")
                  }),
                  Ordering::SeqCst,
              );
          }
          let value = input
              .fields
              .with(|fields| fields.first().map_or_default(|field| field.value.clone()));
          AuthoringTranslationResult {
              target_language: input.target_language,
              fields: effect_cms::definitions::SharedMap::new(BTreeMap::from([(
                  "content".into(),
                  value,
              )])),
          }
        }}
    });
    let response = deliver(options(Some(translator), &["fr", "pt"])?)?;
    assert_eq!(response.status, http::StatusCode::OK);
    assert!(response.headers.contains_key(http::header::CONTENT_TYPE));
    assert!(observed.load(Ordering::SeqCst));
    assert!(response.body.contains("updated"));
    assert!(!response.body.contains("hello\\nworld"));
    Ok(())
}
#[test]
fn ready_patch_reads_returned_shared_result_after_language_normalizer_mutation()
-> Result<(), String> {
    let returned: Arc<
        std::sync::Mutex<Option<effect_cms::definitions::SharedMap<InputBytes, InputBytes>>>,
    > = Arc::new(std::sync::Mutex::new(None));
    let stored = returned.clone();
    let translator: AuthoringTranslator<String, Env> = Arc::new(move |_, _, input| {
        let fields = effect_cms::definitions::SharedMap::new(BTreeMap::from([(
            "content".into(),
            "original".into(),
        )]));
        *stored.lock().unwrap_or_else(PoisonError::into_inner) = Some(fields.clone());
        effect_sync! {once;body:move||AuthoringTranslationResult{target_language:input.target_language,fields}}
    });
    let mut config = options(Some(translator), &["fr"])?;
    config.normalize_language = Some(Arc::new(move |lang| {
        if let Some(fields) = returned
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .as_ref()
        {
            fields.insert("content".into(), "updated after return".into());
        }
        lang.clone()
    }));
    let response = deliver(config)?;
    assert_eq!(response.status, http::StatusCode::OK);
    assert!(response.headers.contains_key(http::header::CONTENT_TYPE));
    assert!(response.body.contains("updated after return"));
    assert!(!response.body.contains("original"));
    Ok(())
}
#[derive(Default)]
struct TestTasks(std::sync::Mutex<Vec<std::thread::JoinHandle<()>>>);
impl effect::TaskSpawner for TestTasks {
    fn spawn(&self, task: effect::ScheduledTask) -> Result<(), effect::Defect> {
        let worker = std::thread::spawn(move || block_on(task));
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(worker);
        Ok(())
    }
}
struct CancelEnv {
    tasks: TestTasks,
    clock: effect::TestClock,
    cancel: effect::Cancellation,
}
impl effect::HasTaskSpawner for CancelEnv {
    type Tasks = TestTasks;
    fn task_spawner(&self) -> &TestTasks {
        &self.tasks
    }
}
impl effect::HasClock for CancelEnv {
    type Clock = effect::TestClock;
    fn clock(&self) -> &effect::TestClock {
        &self.clock
    }
}
impl effect::HasCancellation for CancelEnv {
    fn cancellation(&self) -> &effect::Cancellation {
        &self.cancel
    }
}
#[test]
fn cancellation_interrupts_active_translation_and_releases_its_future() -> Result<(), String> {
    let (started, receive) = std::sync::mpsc::channel();
    let started = Arc::new(std::sync::Mutex::new(started));
    let dropped = Arc::new(AtomicBool::new(false));
    let guard = dropped.clone();
    let translator: AuthoringTranslator<String, CancelEnv> = Arc::new(move |_, _, _| {
        let started = started.clone();
        let guard = guard.clone();
        effect_future! {once;body:move |cancel|async move{let _guard=OnDrop(guard);let _ = started.lock().unwrap_or_else(PoisonError::into_inner).send(());let _ = cancel.cancelled().await;AuthoringTranslationResult::default()}}
    });
    let storage = super::native_http::TransportStorage::prepare(AuthoringTranslationError::Memory)
        .map_err(|error| error.to_string())?;
    let scopes = translation_scopes(&storage)?;
    let env = Arc::new(CancelEnv {
        tasks: TestTasks::default(),
        clock: effect::TestClock::default(),
        cancel: storage
            .frames
            .reserve_cancellation()
            .map_err(|error| error.to_string())?,
    });
    let translation_request = AuthoringTranslationRequest {
        source_language: "en".into(),
        target_languages: vec!["fr".into()],
        fields: vec![AuthoringTranslationField {
            name: "body".into(),
            value: "source".into(),
            ..Default::default()
        }],
        ..Default::default()
    };
    let rejected = block_on(
        build_authoring_translation_patch(
            &scopes,
            &request("/")?,
            Some(translator.clone()),
            Duration::ZERO,
            translation_request.clone(),
            AuthoringTranslationPatchOptions::default(),
        )
        .run_cancellable_with_frames(
            env.clone(),
            storage
                .frames
                .try_clone()
                .map_err(|error| error.to_string())?,
        ),
    );
    assert!(matches!(
        rejected,
        Exit::Fail(AuthoringTranslationError::InvalidTimeout)
    ));
    let run_env = env.clone();
    let program = build_authoring_translation_patch(
        &scopes,
        &request("/")?,
        Some(translator),
        Duration::from_secs(60),
        translation_request,
        AuthoringTranslationPatchOptions::default(),
    );
    let worker = std::thread::spawn(move || {
        block_on(program.run_cancellable_with_frames(run_env, storage.frames))
    });
    receive
        .recv_timeout(Duration::from_secs(3))
        .map_err(|error| format!("translator must start before cancellation: {error}"))?;
    assert!(env.cancel.request());
    let exit = worker
        .join()
        .map_err(|_| "translation worker thread panicked".to_owned())?;
    assert!(matches!(exit, Exit::Interrupted));
    let tasks = std::mem::take(&mut *env.tasks.0.lock().unwrap_or_else(PoisonError::into_inner));
    for task in tasks {
        task.join()
            .map_err(|_| "spawned translation task panicked".to_owned())?;
    }
    assert!(dropped.load(Ordering::SeqCst));
    Ok(())
}
