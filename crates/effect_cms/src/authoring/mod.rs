//! Authoring: localized form translation, the translator/provider contract and the
//! authoring translation route (workflow W13).
//!
//! The owner provides:
//!
//! - the authoring translation records: the provider-shaped field, the single-target
//!   input, the result, the decoded form request and the authoring signal names;
//! - request/target/field normalization, including source-language exclusion,
//!   first-occurrence target de-duplication, blank-field removal and the exact
//!   first-value form precedence;
//! - the provider field JSON parser with Markdown-fence trimming and invalid-escape
//!   repair;
//! - the per-target concurrent translation workflow, its per-target deadline,
//!   first-failure cancellation and the ready/no-op/failure signal patches;
//! - the consumer translator and access ports and the Gemini provider adapter;
//! - the authoring translation HTTP handler, the localized handler/service and the
//!   managed authoring route registration;
//! - the localized media-tools promotion: the canonical forms records and builders
//!   are re-exported, never copied.
//!
//! # Consumer supplies
//!
//! The translator callback, the access decision, the translation-key port, the
//! language normalizer and the Gemini credential are consumer supplies. The HTTP
//! transport (for Gemini), the clock, the task spawner and the logger (for the
//! source failure diagnostic) are required members of the effect environment; the
//! owner constructs no client, runtime, host, global service or backend. The CMS owns
//! no database, SQL, schema, migration or pool.
//!
//! # Effects
//!
//! Request reading, translation, deadlines, concurrent target traversal and the
//! handler are lazy [`effect::Effect`] values built with the workspace macros. A
//! consumer callback or provider call runs only when the description runs. Expected
//! translator failures are captured into the failed signal patch; the handler's
//! error channel keeps the access failure, and defect, interruption and
//! finalization-failure channels are restored unchanged rather than flattened.
//!
//! # Data and cancellation
//!
//! Request cancellation interrupts the whole program, a per-target deadline cancels
//! and joins only that target, and the first expected target failure cancels the
//! remaining target children. The normalized input and its execution owner are
//! private and consumed once, so the source's runtime anti-forgery checks become
//! Rust ownership instead of a public one-shot restriction.
//!
//! # Private implementation
//!
//! `contracts`, `request`, `translation`, `patch`, `runtime`, `route` and `gemini`
//! are private implementation modules of this owner; this module is the owner's
//! deliberate public surface.

use std::time::Duration;

use effect::Effect;
use effect_server::Request;

/// The authoring owner's translation contracts.
mod contracts;
/// The Gemini authoring translator.
mod gemini;
/// Authoring signal patches and their Datastar SSE framing.
mod patch;
/// Byte-preserving authoring form admission using the canonical cached input owner.
mod request;
/// The authoring managed route.
mod route;
/// The authoring translation handler and the localized authoring service.
mod runtime;
/// The authoring translation workflow.
mod translation;

pub use self::contracts::{
    AuthoringAccessCheck, AuthoringConfigError, AuthoringHandlerError, AuthoringLanguageNormalizer,
    AuthoringLanguageNormalizerRef, AuthoringStatusTextFunc, AuthoringTranslationError,
    AuthoringTranslationField, AuthoringTranslationInput, AuthoringTranslationPatchOptions,
    AuthoringTranslationRequest, AuthoringTranslationResult, AuthoringTranslationSignals,
    AuthoringTranslator, FieldFormatSignalNameFunc, FieldSignalNameFunc, HasContentSignalNameFunc,
    LocalizedAuthoringTranslationPatchDefaults, ManagementAccessControl, PatchOptionsFunc,
    SignalsForWidgetFunc,
};
pub use self::gemini::{
    GeminiAdmission, GeminiAuthoringResources, GeminiProviderError, GeminiTranslator,
    GeminiTranslatorConfig, GeminiTranslatorError, GeminiWorkingLimits, PreparedGeminiWorkspace,
    new_gemini_translator,
};
pub use self::patch::{
    AuthoringTranslationPatch, TranslationSignalValue, authoring_translation_failure_patch,
    authoring_translation_fallback_signals_json, authoring_translation_signals_from_localized,
    authoring_translation_status_patch, authoring_translation_unavailable_patch,
    write_authoring_translation_signal_patch, write_signal_patch,
};
pub use self::request::{
    AuthoringTranslationRequestError, parse_authoring_translation_request_from_form,
    parse_authoring_translation_request_prepared, parse_authoring_translation_request_with_form,
    project_prepared_authoring_request,
};
pub use self::route::{
    AUTHORING_ROUTE_CATEGORY, AuthoringRouteService, AuthoringRouteServiceOptions,
};
pub use self::runtime::{
    AUTHORING_TRANSLATION_DONE_LABEL_KEY, AUTHORING_TRANSLATION_FAILED_LABEL_KEY,
    AUTHORING_TRANSLATION_READY_LABEL_KEY, AUTHORING_TRANSLATION_UNAVAILABLE_LABEL_KEY,
    AuthoringPatchDelivery, AuthoringService, AuthoringTranslationHandlerOptions,
    LocalizedAuthoringService, LocalizedAuthoringTranslationHandlerOptions,
    authoring_write_failure_reply, localized_authoring_translation_patch_options,
    new_authoring_translation_handler, new_localized_authoring_translation_handler,
    new_prepared_authoring_translation_handler,
};
pub use self::translation::{
    AuthoringTranslationScopes, authoring_field_format_map, build_authoring_translation_patch,
    normalize_authoring_fields, normalize_authoring_language, normalize_target_languages,
    parse_authoring_translation_fields_json, translate_authoring_fields_with_timeout,
};

pub use crate::forms::{
    LOCALIZED_TRANSLATION_WIDGET_KEY_FIELD_NAME, LocalizedAuthoringSignals,
    LocalizedMediaToolsOptions, LocalizedMediaToolsProps, LocalizedTab, LocalizedTabsProps,
    localized_editor_text_area_class, localized_media_open_url, localized_tabs_has_media_tools,
    new_localized_media_tools_props,
};

/// The witness clock/spawner environment; it exists only for the compile-time
/// signature proof and performs no execution.
#[derive(effect::EffectEnvironment)]
#[effect_environment(
    clock(provider = effect::TestClock, get = clock),
    task_spawner(provider = WitnessSpawner, get = tasks),
    logger = logger,
)]
struct WitnessRuntime {
    /// Test clock provided to the witness environment.
    clock: effect::TestClock,
    /// Witness task spawner refusing all task submissions.
    tasks: WitnessSpawner,
    /// Logger provided to the witness environment.
    logger: effect::Logger,
}

/// A spawner that refuses work; the witness never runs a program.
struct WitnessSpawner;

impl effect::TaskSpawner for WitnessSpawner {
    fn spawn(&self, _task: effect::ScheduledTask) -> Result<(), effect::Defect> {
        Err(effect::Defect::new("authoring witness spawner"))
    }
}

/// Signature of the field-translation compile-time witness.
type AuthoringFieldsTranslationSignature<T, R> =
    fn(
        &AuthoringTranslationScopes<T, R>,
        Request,
        Option<AuthoringTranslator<T, R>>,
        Duration,
        AuthoringTranslationInput,
    ) -> Effect<Option<AuthoringTranslationResult>, AuthoringTranslationError<T>, R>;

/// Signature of the translation-patch compile-time witness.
type AuthoringPatchBuilderSignature<T, R> =
    fn(
        &AuthoringTranslationScopes<T, R>,
        Request,
        Option<AuthoringTranslator<T, R>>,
        Duration,
        AuthoringTranslationRequest,
        AuthoringTranslationPatchOptions,
    ) -> Effect<AuthoringTranslationPatch, AuthoringTranslationError<T>, R>;

/// Signature of the authoring-handler factory compile-time witness.
type AuthoringHandlerFactorySignature<A, T, R> = fn(
    AuthoringTranslationHandlerOptions<A, T, R>,
) -> Result<
    crate::routing::RouteHandler<AuthoringHandlerError<A, T>, R>,
    AuthoringConfigError,
>;

/// Compile-time witness that the owner's public contracts keep their declared
/// effect, error and environment shapes.
const _: fn() = || {
    fn witness<A, T, R>()
    where
        A: Send + 'static,
        T: std::fmt::Display + Send + 'static,
        R: effect::HasClock + effect::HasLogger + effect::HasTaskSpawner + Send + Sync + 'static,
    {
        let _: AuthoringFieldsTranslationSignature<T, R> =
            |scopes, request, translator, timeout, input| {
                translate_authoring_fields_with_timeout(
                    scopes, &request, translator, timeout, input,
                )
            };
        let _: AuthoringPatchBuilderSignature<T, R> =
            |scopes, request, translator, timeout, translation_request, options| {
                build_authoring_translation_patch(
                    scopes,
                    &request,
                    translator,
                    timeout,
                    translation_request,
                    options,
                )
            };
        let _: AuthoringHandlerFactorySignature<A, T, R> =
            new_authoring_translation_handler::<A, T, R>;
    }
    witness::<std::fmt::Error, std::fmt::Error, WitnessRuntime>();
};
