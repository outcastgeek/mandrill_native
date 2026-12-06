//! The Gemini authoring translator.
//!
//! This is the reference provider call expressed through the workspace HTTP
//! capability: a `POST` to `v1beta/models/{model}:generateContent` with the concrete
//! Gemini request body (`contents` with one user text part and the
//! `generationConfig` temperature/response media type), the `x-goog-api-key`
//! credential header, and the context-derived `x-server-timeout` header when a
//! deadline is supplied. The response body is read as strict UTF-8, non-2xx
//! statuses are reported as the provider's error message, and the first
//! candidate's text parts are concatenated before the source field parser applies
//! its fence trimming and invalid-escape repair.
//!
//! Credentials, the provider connection and the HTTP runtime are consumer supplies:
//! the source read `GEMINI_API_KEY` and constructed the vendor client in its
//! constructor; the native contract takes the credential as a constructor value and
//! requires `R: HasHttpTransport` for the actual call. Construction performs no
//! I/O. No retry policy, model, prompt or response-repair rule is added.
//!
//! Provider failures keep the transport/status cause in their own variants; the
//! expected error type is never required to be `Clone` or `Sync`.

use crate::commands::InputBytes;
use std::sync::Arc;
use std::time::Duration;

use crate::byte_text::BufferWriter;
use effect::http::{FetchFailure, HttpMethod, HttpRequest, RequestOptions};
use effect::memory::{
    Buffer, Bytes, FixedVector, MemoryError, PreparedMemory, RegionId, SlotLease, SlotPool,
};
use effect::{
    Effect, Exit, HasHttpTransport, effect_die, effect_fail, effect_future, effect_map, effect_sync,
};
use effect_server::Request;
use std::num::NonZeroUsize;

/// Decode provider response envelopes and classify provider errors.
///
mod provider_decode;
#[cfg(test)]
/// Exercise the transport request and prepared provider response contracts.
mod request_tests;
/// Decode translation fields and repair supported provider response text.
///
mod response_decode;

use super::contracts::{
    AuthoringTranslationField, AuthoringTranslationInput, AuthoringTranslationResult,
    AuthoringTranslator,
};
use super::translation::{
    PreparedFieldParseError, parse_authoring_translation_fields_prepared, write_normalized_fields,
};

/// The source's default Gemini authoring translation model.
pub const DEFAULT_GEMINI_AUTHORING_TRANSLATION_MODEL: &str = "gemini-3.1-flash-lite";

/// The Gemini Developer API base URL used by the reference client.
pub const GEMINI_API_BASE_URL: &str = "https://generativelanguage.googleapis.com/";

/// The Gemini authoring translator, retaining its caller-selected bounded workspace.
#[derive(Clone)]
pub struct GeminiTranslator {
    /// Secret credential sent in the Gemini API key header.
    api_key: Arc<str>,
    /// Provider model used in the generation endpoint URL.
    model: Arc<str>,
    /// Shared caller-prepared workspace for concurrent translation requests.
    workspace: Arc<PreparedGeminiWorkspace>,
}

/// Owned admission resources retained by the installed authoring callback.
pub struct GeminiAuthoringResources<R> {
    /// Storage for constructing translation effects.
    pub storage: effect::EffectConstruction<R, GeminiTranslatorError>,
    /// Cleanup storage for translation failures.
    pub cleanup: effect::PreparedCleanupConfig<GeminiTranslatorError>,
    /// Cleanup storage for HTTP response failures.
    pub response_failures: effect::PreparedCleanupConfig<std::convert::Infallible>,
    /// Response body memory.
    pub response_memory: effect::HttpResponseMemory,
    /// Request header memory.
    pub header_memory: effect::HttpHeadersMemory,
    /// Request URL and body memory.
    pub request_memory: effect::HttpRequestMemory,
    /// Scoped execution resources.
    pub execution: effect::PreparedScopedExecution<GeminiTranslatorError>,
}

/// The caller-selected admission policies shared by the translation phases.
pub struct GeminiAdmission<'a, R> {
    /// Storage for constructing translation effects.
    pub storage: &'a effect::EffectConstruction<R, GeminiTranslatorError>,
    /// Cleanup storage for translation failures.
    pub cleanup: &'a effect::PreparedCleanupConfig<GeminiTranslatorError>,
    /// Cleanup storage for HTTP response failures.
    pub response_failures: &'a effect::PreparedCleanupConfig<std::convert::Infallible>,
    /// Response body memory.
    pub response_memory: &'a effect::HttpResponseMemory,
    /// Request header memory.
    pub header_memory: &'a effect::HttpHeadersMemory,
    /// Request URL and body memory.
    pub request_memory: &'a effect::HttpRequestMemory,
    /// Scoped execution resources.
    pub execution: &'a effect::PreparedScopedExecution<GeminiTranslatorError>,
}

impl std::fmt::Debug for GeminiTranslator {
    /// Display the model while redacting the API key.
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("GeminiTranslator")
            .field("model", &self.model)
            .field("api_key", &"<redacted>")
            .finish_non_exhaustive()
    }
}

/// A Gemini translator construction or call failure.
#[derive(Debug)]
pub enum GeminiTranslatorError {
    /// The consumer-supplied credential was blank.
    MissingApiKey,
    /// The source and target languages are required.
    SourceAndTargetRequired,
    /// The normalized fields could not be encoded as JSON.
    FieldsEncode(
        /// JSON encoder diagnostic for the normalized fields.
        String,
    ),
    /// The generation request body could not be encoded.
    RequestEncode(
        /// JSON encoder diagnostic for the generation request.
        String,
    ),
    /// The HTTP request or its response body failed.
    Fetch(
        /// HTTP transport or body-reading failure.
        FetchFailure,
    ),
    /// The provider returned a non-success status.
    Provider(
        /// Provider status and diagnostic details.
        GeminiProviderError,
    ),
    /// The provider response was not the expected JSON shape.
    ResponseDecode(
        /// Diagnostic for a response with the wrong JSON shape.
        String,
    ),
    /// The provider response carried no candidate content.
    NoContent,
    /// The provider's field JSON could not be parsed.
    ParseResponse(
        /// Diagnostic from parsing the translated field content.
        String,
    ),
    /// Prepared working-set admission or native response envelope was exceeded.
    Memory(
        /// Memory refusal from preparation or response handling.
        MemoryError,
    ),
}

impl std::fmt::Display for GeminiTranslatorError {
    /// Format the translation failure and any available provider or transport details.
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::MissingApiKey => {
                formatter.write_str("GEMINI_API_KEY environment variable not set")
            }
            Self::SourceAndTargetRequired => {
                formatter.write_str("source and target languages are required")
            }
            Self::FieldsEncode(error) => {
                write!(formatter, "failed to marshal translation fields: {error}")
            }
            Self::RequestEncode(error) => {
                write!(formatter, "failed to encode generation request: {error}")
            }
            Self::Fetch(failure) => {
                formatter.write_str("failed to translate fields: ")?;
                write_fetch_failure(failure, formatter)
            }
            Self::Provider(error) => write!(formatter, "failed to translate fields: {error}"),
            Self::ResponseDecode(error) => write!(
                formatter,
                "failed to translate fields: deserializeUnaryResponse: error unmarshalling response: {error}"
            ),
            Self::NoContent => formatter.write_str("no translation content generated"),
            Self::ParseResponse(error) => {
                write!(formatter, "failed to parse translation response: {error}")
            }
            Self::Memory(error) => error.fmt(formatter),
        }
    }
}

impl std::error::Error for GeminiTranslatorError {}

/// The selected authoring input, request construction and decode envelope.
#[derive(Clone, Copy)]
#[must_use]
pub struct GeminiWorkingLimits {
    /// Maximum supplied field entries before normalization.
    pub fields: NonZeroUsize,
    /// Aggregate scope, language and field bytes before copies or normalization.
    pub input_bytes: NonZeroUsize,
    /// Maximum encoded JSON for the normalized field list.
    pub field_json_bytes: NonZeroUsize,
    /// Maximum UTF-8 bytes in the provider prompt.
    pub prompt_bytes: NonZeroUsize,
    /// Maximum encoded provider request body bytes.
    pub request_bytes: NonZeroUsize,
    /// Maximum provider-owned response bytes accepted for Effectful decode.
    pub response_bytes: NonZeroUsize,
}

/// Region-backed request construction and concurrent provider call slots.
pub struct PreparedGeminiWorkspace {
    /// Pool of buffers used to serialize normalized fields as JSON.
    field_json: SlotPool<'static, Buffer<'static>>,
    /// Pool of buffers used to assemble translation prompts.
    prompts: SlotPool<'static, Buffer<'static>>,
    /// Pool of buffers holding encoded provider request bodies.
    requests: SlotPool<'static, Buffer<'static>>,
    /// Pool of buffers for decoded provider candidate text.
    response_text: SlotPool<'static, Buffer<'static>>,
    /// Pool of buffers for repaired candidate JSON.
    response_repair: SlotPool<'static, Buffer<'static>>,
    /// Pool of bounded vectors retaining the normalized requested fields.
    fields: SlotPool<'static, FixedVector<'static, AuthoringTranslationField>>,
    /// Admission limits for input, request, and response working data.
    limits: GeminiWorkingLimits,
}

impl PreparedGeminiWorkspace {
    /// Size request and response scratch for each admitted call. Escape repair
    /// adds at most one byte per input byte, so its bound is twice `response_bytes`.
    ///
    /// The native HTTP boundary owns its single bounded request copy and its response
    /// allocation. The existing transport API returns that response as a complete body.
    ///
    /// # Errors
    /// Returns a memory error if a workspace layout or combined request/response storage demand overflows.
    pub fn storage_bytes(
        calls: NonZeroUsize,
        limits: GeminiWorkingLimits,
    ) -> Result<Bytes, MemoryError> {
        let fields = std::alloc::Layout::array::<AuthoringTranslationField>(limits.fields.get())
            .map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<Buffer<'static>>::storage_bytes(calls.get())?
            .checked_mul(5)?
            .checked_add(
                SlotPool::<FixedVector<'static, AuthoringTranslationField>>::storage_bytes(
                    calls.get(),
                )?,
            )?
            .checked_add(
                Bytes::new(limits.field_json_bytes.get())
                    .checked_add(Bytes::new(limits.prompt_bytes.get()))?
                    .checked_add(Bytes::new(limits.request_bytes.get()))?
                    .checked_add(Bytes::new(limits.response_bytes.get()).checked_mul(3)?)?
                    .checked_add(Bytes::new(fields.size()))?
                    .checked_mul(calls.get())?,
            )
    }

    /// Prepare the input and request workspaces in the selected region.
    ///
    /// # Errors
    /// Returns a memory error if the selected region cannot prepare all request, response, repair and field storage.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        calls: NonZeroUsize,
        limits: GeminiWorkingLimits,
    ) -> Result<Self, MemoryError> {
        Self::storage_bytes(calls, limits)?;
        Ok(Self {
            field_json: memory.buffers(
                region,
                calls.get(),
                Bytes::new(limits.field_json_bytes.get()),
            )?,
            prompts: memory.buffers(region, calls.get(), Bytes::new(limits.prompt_bytes.get()))?,
            requests: memory.buffers(
                region,
                calls.get(),
                Bytes::new(limits.request_bytes.get()),
            )?,
            response_text: memory.buffers(
                region,
                calls.get(),
                Bytes::new(limits.response_bytes.get()),
            )?,
            response_repair: memory.buffers(
                region,
                calls.get(),
                Bytes::new(limits.response_bytes.get()).checked_mul(2)?,
            )?,
            fields: memory.slots(region, calls.get(), |_| {
                FixedVector::prepare(memory.allocator(region)?, limits.fields.get())
            })?,
            limits,
        })
    }
}

/// The provider's structured non-success response.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct GeminiProviderError {
    /// The provider status code.
    pub code: u16,
    /// The provider status text.
    pub status: String,
    /// The provider message.
    pub message: String,
}

impl std::fmt::Display for GeminiProviderError {
    /// Display the provider code, message, and status.
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            formatter,
            "Error {}, Message: {}, Status: {}",
            self.code, self.message, self.status
        )
    }
}

impl std::error::Error for GeminiProviderError {}

/// Construct the translator with the source's default model and a caller-prepared workspace.
///
/// # Errors
///
/// Returns [`GeminiTranslatorError::MissingApiKey`] when the supplied credential is
/// blank.
pub fn new_gemini_translator(
    api_key: impl Into<String>,
    workspace: Arc<PreparedGeminiWorkspace>,
) -> Result<GeminiTranslator, GeminiTranslatorError> {
    new_gemini_translator_with_model(api_key, "", workspace)
}

/// Construct the translator with an explicit model and caller-prepared workspace.
///
/// A blank model selects [`DEFAULT_GEMINI_AUTHORING_TRANSLATION_MODEL`].
///
/// # Errors
///
/// Returns [`GeminiTranslatorError::MissingApiKey`] when the supplied credential is
/// blank.
pub fn new_gemini_translator_with_model(
    api_key: impl Into<String>,
    model: impl Into<String>,
    workspace: Arc<PreparedGeminiWorkspace>,
) -> Result<GeminiTranslator, GeminiTranslatorError> {
    let api_key = api_key.into();
    let api_key = api_key.trim();
    if api_key.is_empty() {
        return Err(GeminiTranslatorError::MissingApiKey);
    }
    let model = model.into();
    let model = model.trim();
    let model = if model.is_empty() {
        DEFAULT_GEMINI_AUTHORING_TRANSLATION_MODEL.to_owned()
    } else {
        model.to_owned()
    };
    Ok(GeminiTranslator {
        api_key: Arc::from(api_key),
        model: Arc::from(model),
        workspace,
    })
}

impl GeminiTranslator {
    /// Install this translator as the existing CMS authoring provider callback.
    #[must_use]
    pub fn authoring_port<R: HasHttpTransport + Send + Sync + 'static>(
        self,
        resources: GeminiAuthoringResources<R>,
    ) -> AuthoringTranslator<GeminiTranslatorError, R> {
        let GeminiAuthoringResources {
            storage,
            cleanup,
            response_failures,
            response_memory,
            header_memory,
            request_memory,
            execution,
        } = resources;
        Arc::new(move |request, timeout, input| {
            self.translate_fields(
                &GeminiAdmission {
                    storage: &storage,
                    cleanup: &cleanup,
                    response_failures: &response_failures,
                    response_memory: &response_memory,
                    header_memory: &header_memory,
                    request_memory: &request_memory,
                    execution: &execution,
                },
                request,
                timeout,
                input,
            )
        })
    }

    /// Replace the explicitly selected prepared request workspace.
    #[must_use]
    pub fn with_prepared_workspace(mut self, workspace: Arc<PreparedGeminiWorkspace>) -> Self {
        self.workspace = workspace;
        self
    }

    /// Translate one field set.
    ///
    /// `timeout` is the per-call deadline the workflow applied; a zero duration
    /// performs the provider call without the deadline header. The request is the
    /// caller's request-scoped context and is not read by this provider.
    pub fn translate_fields<R>(
        &self,
        admission: &GeminiAdmission<'_, R>,
        _request: &Request,
        timeout: Duration,
        input: AuthoringTranslationInput,
    ) -> Effect<AuthoringTranslationResult, GeminiTranslatorError, R>
    where
        R: HasHttpTransport + Send + Sync + 'static,
    {
        self.translate_prepared(admission, timeout, input, self.workspace.clone())
    }

    /// Build a POST to the selected model with prepared URL, body, and headers.
    fn http_request(
        &self,
        memory: &effect::HttpHeadersMemory,
        requests: &effect::HttpRequestMemory,
        timeout: Duration,
        body: &[u8],
    ) -> Result<HttpRequest, MemoryError> {
        let mut headers = memory.builder()?;
        headers.insert("content-type", "application/json")?;
        headers.insert("x-goog-api-key", &self.api_key)?;
        if !timeout.is_zero() {
            let seconds = timeout.as_secs_f64().ceil();
            if seconds.is_finite() && seconds >= 0.0 {
                use std::io::Write;
                // Duration holds u64 seconds plus fractional nanoseconds. Its
                // rounded f64 ceiling stays below 10^20, hence at most 20 digits.
                let mut bytes = [0u8; 20];
                let length = {
                    let mut cursor = std::io::Cursor::new(bytes.as_mut_slice());
                    write!(&mut cursor, "{seconds:.0}")
                        .map_err(|_| MemoryError::UnsupportedRunContract)?;
                    usize::try_from(cursor.position())
                        .map_err(|_| MemoryError::ArithmeticOverflow)?
                };
                let seconds = std::str::from_utf8(
                    bytes
                        .get(..length)
                        .ok_or(MemoryError::UnsupportedRunContract)?,
                )
                .map_err(|_| MemoryError::UnsupportedRunContract)?;
                headers.insert("x-server-timeout", seconds)?;
            }
        }
        let url = requests.url_parts(&[
            GEMINI_API_BASE_URL,
            "v1beta/models/",
            &self.model,
            ":generateContent",
        ])?;
        Ok(HttpRequest {
            url,
            options: RequestOptions {
                method: HttpMethod::Post,
                headers: headers.finish()?,
                body: Some(requests.body(body)?),
            },
        })
    }

    /// Admit the caller's resources before creating the in-context translation effect.
    fn translate_prepared<R: HasHttpTransport + Send + Sync + 'static>(
        &self,
        admission: &GeminiAdmission<'_, R>,
        timeout: Duration,
        input: AuthoringTranslationInput,
        workspace: Arc<PreparedGeminiWorkspace>,
    ) -> Effect<AuthoringTranslationResult, GeminiTranslatorError, R> {
        let GeminiAdmission {
            storage,
            cleanup,
            response_failures,
            response_memory,
            header_memory,
            request_memory,
            execution,
        } = *admission;
        let selected = match storage.try_clone() {
            Ok(selected) => selected,
            Err(error) => {
                return effect_fail! { storage: storage, error: GeminiTranslatorError::Memory(error), };
            }
        };
        let cleanup = match cleanup.try_clone() {
            Ok(cleanup) => cleanup,
            Err(error) => {
                return effect_fail! { storage: storage, error: GeminiTranslatorError::Memory(error), };
            }
        };
        let response_failures = match response_failures.try_clone() {
            Ok(failures) => failures,
            Err(error) => {
                return effect_fail! { storage: storage, error: GeminiTranslatorError::Memory(error), };
            }
        };
        let response_memory = match response_memory.try_clone() {
            Ok(memory) => memory,
            Err(error) => {
                return effect_fail! { storage: storage, error: GeminiTranslatorError::Memory(error), };
            }
        };
        let header_memory = match header_memory.try_clone() {
            Ok(memory) => memory,
            Err(error) => {
                return effect_fail! {storage:storage,error:GeminiTranslatorError::Memory(error),};
            }
        };
        let request_memory = match request_memory.try_clone() {
            Ok(memory) => memory,
            Err(error) => {
                return effect_fail! {storage:storage,error:GeminiTranslatorError::Memory(error),};
            }
        };
        let execution = match execution.try_clone() {
            Ok(execution) => execution,
            Err(error) => {
                return effect_fail! { storage: storage, error: GeminiTranslatorError::Memory(error), };
            }
        };
        let translator = self.clone();
        let input = effect_sync! { once; storage: storage, body: move || input, };
        effect_future! {
            exit_with_context; storage: storage,
            body: move |env: Arc<R>, context| {
                let selected = selected.try_clone();
                let cleanup = cleanup.try_clone();
                let response_failures = response_failures.try_clone();
                let response_memory = response_memory.try_clone();
                let header_memory = header_memory.try_clone();
                let request_memory = request_memory.try_clone();
                let execution = execution.try_clone();
                let input = input.clone();
                let workspace = workspace.clone();
                let translator = translator.clone();
                        async move {
                            let selected = match selected { Ok(selected) => selected, Err(error) => return Exit::Fail(GeminiTranslatorError::Memory(error)), };
                            let cleanup = match cleanup { Ok(cleanup) => cleanup, Err(error) => return Exit::Fail(GeminiTranslatorError::Memory(error)), };
                            let response_failures = match response_failures { Ok(failures) => failures, Err(error) => return Exit::Fail(GeminiTranslatorError::Memory(error)), };
                            let response_memory = match response_memory { Ok(memory) => memory, Err(error) => return Exit::Fail(GeminiTranslatorError::Memory(error)), };
                            let header_memory = match header_memory {Ok(memory)=>memory,Err(error)=>return Exit::Fail(GeminiTranslatorError::Memory(error)),};
                            let request_memory = match request_memory {Ok(memory)=>memory,Err(error)=>return Exit::Fail(GeminiTranslatorError::Memory(error)),};
                            let execution = match execution { Ok(execution) => execution, Err(error) => return Exit::Fail(GeminiTranslatorError::Memory(error)), };
                            translate_generation(
                                &translator,
                                &GeminiAdmission {
                                    storage: &selected,
                                    cleanup: &cleanup,
                                    response_failures: &response_failures,
                                    response_memory: &response_memory,
                                    header_memory: &header_memory,
                                    request_memory: &request_memory,
                                    execution: &execution,
                                },
                                timeout,
                                input,
                                &workspace,
                                env,
                                &context,
                            ).await
                        }
            },
        }
    }
}

/// Prepare the generation, send it through the caller's transport, and decode the bounded response.
async fn translate_generation<R: HasHttpTransport + Send + Sync + 'static>(
    translator: &GeminiTranslator,
    admission: &GeminiAdmission<'_, R>,
    timeout: Duration,
    input: Effect<AuthoringTranslationInput, GeminiTranslatorError, R>,
    workspace: &PreparedGeminiWorkspace,
    env: Arc<R>,
    context: &effect::NativeContext,
) -> Exit<AuthoringTranslationResult, GeminiTranslatorError> {
    let input = match effect::effect! {
        run_in_context;
        context: context,
        program: input,
        environment: env.clone(),
    }
    .await
    {
        Exit::Success(input) => input,
        Exit::Fail(error) => return Exit::Fail(error),
        Exit::Die(defect) => return Exit::Die(defect),
        Exit::Interrupted => return Exit::Interrupted,
        Exit::FinalizationFailed(failure) => return Exit::FinalizationFailed(failure),
    };
    if match context.cancellation() {
        Ok(cancellation) => cancellation.is_requested(),
        Err(error) => return Exit::Die(effect::Defect::from(error)),
    } {
        return Exit::Interrupted;
    }
    let result = prepare_generation(workspace, &input);
    drop(input);
    let (body, fields, target) = match result {
        Ok(PreparedGeneration::Empty(target_language)) => {
            return Exit::Success(AuthoringTranslationResult {
                target_language,
                fields: crate::definitions::SharedMap::default(),
            });
        }
        Ok(PreparedGeneration::Ready {
            body,
            fields,
            target,
        }) => (body, fields, target),
        Err(error) => return Exit::Fail(error),
    };
    let mut scratch = match ResponseScratch::reserve(workspace) {
        Ok(scratch) => scratch,
        Err(error) => return Exit::Fail(GeminiTranslatorError::Memory(error)),
    };
    let request = match translator.http_request(
        admission.header_memory,
        admission.request_memory,
        timeout,
        body.as_slice(),
    ) {
        Ok(request) => request,
        Err(error) => return Exit::Fail(GeminiTranslatorError::Memory(error)),
    };
    let response = effect::effect! {
        run_in_context;
        context: context,
        program: fetch_generation(admission.storage, admission.cleanup, admission.response_failures, admission.response_memory, admission.execution, request),
        environment: env,
    }.await;
    let outcome = match response {
        Exit::Success((status, text)) => {
            let text = match text.as_str() {
                Ok(text) => text,
                Err(error) => return Exit::Fail(GeminiTranslatorError::Memory(error)),
            };
            if let Err(error) = check_bytes(text.len(), workspace.limits.response_bytes) {
                return Exit::Fail(error);
            }
            match response_result(status, text, fields, target, &mut scratch) {
                Ok(result) => Exit::Success(result),
                Err(error) => Exit::Fail(error),
            }
        }
        Exit::Fail(error) => Exit::Fail(error),
        Exit::Die(defect) => Exit::Die(defect),
        Exit::Interrupted => Exit::Interrupted,
        Exit::FinalizationFailed(failure) => Exit::FinalizationFailed(failure),
    };
    // Retain admission through native cleanup and the bounded decoder.
    drop(body);
    outcome
}

/// Outcome of input admission and provider request preparation.
enum PreparedGeneration {
    /// The normalized field set was empty and needs no provider request.
    Empty(
        /// Trimmed target language returned with the empty translation.
        InputBytes
    ),
    /// The normalized fields and request body are ready for the transport.
    Ready {
        /// Lease holding the JSON request body through native cleanup and decoding.
        body: effect::memory::BufferLease<'static>,
        /// Normalized fields used to match the provider's returned keys.
        fields: NormalizedFields,
        /// Trimmed target language to report with the translation.
        target: InputBytes,
    },
}

/// Owns checked-out storage for normalized authoring fields.
struct NormalizedFields(
    /// Lease of the bounded vector retaining normalized fields for response matching.
    SlotLease<'static, FixedVector<'static, AuthoringTranslationField>>
);
/// Owns the pair of response decode and repair buffers checked out for a single call.
struct ResponseScratch {
    /// Candidate text extracted from the provider envelope.
    text: SlotLease<'static, Buffer<'static>>,
    /// Scratch buffer for supported repairs to candidate JSON.
    repair: SlotLease<'static, Buffer<'static>>,
}
impl ResponseScratch {
    /// Check out and clear both working buffers before starting the request.
    fn reserve(workspace: &PreparedGeminiWorkspace) -> Result<Self, MemoryError> {
        let mut text = workspace.response_text.try_checkout()?;
        let mut repair = workspace.response_repair.try_checkout()?;
        text.clear();
        repair.clear();
        Ok(Self { text, repair })
    }
}
impl Drop for ResponseScratch {
    /// Clear candidate and repaired text before returning both buffer leases.
    fn drop(&mut self) {
        self.text.clear();
        self.repair.clear();
    }
}
impl Drop for NormalizedFields {
    /// Clear normalized field entries before the vector lease returns to its pool.
    fn drop(&mut self) {
        self.0.clear();
    }
}

/// Reject a value larger than its configured byte limit as a memory error.
const fn check_bytes(length: usize, limit: NonZeroUsize) -> Result<(), GeminiTranslatorError> {
    if length <= limit.get() {
        Ok(())
    } else {
        Err(GeminiTranslatorError::Memory(MemoryError::ValueTooLarge {
            requested: Bytes::new(length),
            capacity: Bytes::new(limit.get()),
        }))
    }
}

/// Normalize and bound inputs, then encode a request only when fields need translation.
fn prepare_generation(
    workspace: &PreparedGeminiWorkspace,
    input: &AuthoringTranslationInput,
) -> Result<PreparedGeneration, GeminiTranslatorError> {
    let mut body = workspace
        .requests
        .try_checkout()
        .map_err(GeminiTranslatorError::Memory)?;
    let mut field_json = workspace
        .field_json
        .try_checkout()
        .map_err(GeminiTranslatorError::Memory)?;
    let mut prompt = workspace
        .prompts
        .try_checkout()
        .map_err(GeminiTranslatorError::Memory)?;
    let mut fields = NormalizedFields(
        workspace
            .fields
            .try_checkout()
            .map_err(GeminiTranslatorError::Memory)?,
    );

    let base_bytes = input
        .scope
        .len()
        .checked_add(input.source_language.len())
        .and_then(|total| total.checked_add(input.target_language.len()))
        .ok_or(GeminiTranslatorError::Memory(
            MemoryError::ArithmeticOverflow,
        ))?;
    input.fields.with(|input_fields| {
        if input_fields.len() > workspace.limits.fields.get() {
            return Err(GeminiTranslatorError::Memory(MemoryError::NoSlot));
        }
        let total = input_fields
            .iter()
            .try_fold(base_bytes, |total, field| {
                total
                    .checked_add(field.name.len())?
                    .checked_add(field.value.len())?
                    .checked_add(field.format.len())
            })
            .ok_or(GeminiTranslatorError::Memory(
                MemoryError::ArithmeticOverflow,
            ))?;
        check_bytes(total, workspace.limits.input_bytes)?;
        write_normalized_fields(input_fields, |field| {
            fields
                .0
                .push(field)
                .map_err(|_| GeminiTranslatorError::Memory(MemoryError::NoSlot))
        })
    })?;
    let target = input.target_language.trim();
    if fields.0.is_empty() {
        return Ok(PreparedGeneration::Empty(target));
    }
    let source = input.source_language.trim();
    if source.is_empty() || target.is_empty() {
        return Err(GeminiTranslatorError::SourceAndTargetRequired);
    }

    field_json.clear();
    let mut field_writer = BufferWriter::new(&mut field_json);
    if let Err(error) = serde_json::to_writer(&mut field_writer, fields.0.as_slice()) {
        return Err(field_writer.memory_error().map_or_else(
            || GeminiTranslatorError::FieldsEncode(error.to_string()),
            GeminiTranslatorError::Memory,
        ));
    }
    let field_text = std::str::from_utf8(field_json.as_slice())
        .map_err(|error| GeminiTranslatorError::FieldsEncode(error.to_string()))?;
    let scope = input.scope.trim();
    let scope = if scope.is_empty() {
        b"content"
    } else {
        scope.as_bytes()
    };
    prompt.clear();
    let mut prompt_writer = BufferWriter::new(&mut prompt);
    if write_translation_prompt(
        &crate::byte_text::encoding_text(source.as_bytes()),
        &crate::byte_text::encoding_text(target.as_bytes()),
        &crate::byte_text::encoding_text(scope),
        field_text,
        &mut prompt_writer,
    )
    .is_err()
    {
        return Err(prompt_writer.memory_error().map_or_else(
            || GeminiTranslatorError::RequestEncode("translation prompt formatting".into()),
            GeminiTranslatorError::Memory,
        ));
    }

    let prompt = std::str::from_utf8(prompt.as_slice())
        .map_err(|error| GeminiTranslatorError::RequestEncode(error.to_string()))?;
    body.clear();
    encode_generation_body(prompt, &mut body)?;
    Ok(PreparedGeneration::Ready {
        body,
        fields,
        target,
    })
}

/// Serialize the single-message provider request directly into the prepared buffer.
fn encode_generation_body(
    prompt: &str,
    buffer: &mut Buffer<'_>,
) -> Result<(), GeminiTranslatorError> {
    #[derive(serde::Serialize)]
    /// One text part in a Gemini message.
    struct Part<'a> {
        /// Borrowed translation instructions and field data.
        text: &'a str,
    }
    #[derive(serde::Serialize)]
    /// One Gemini message with its author role.
    struct Content<'a> {
        /// Single-element array containing the full translation prompt.
        parts: [Part<'a>; 1],
        /// Role written as `user` for translation.
        role: &'static str,
    }
    #[derive(serde::Serialize)]
    #[serde(rename_all = "camelCase")]
    /// Provider options for JSON response generation.
    struct Configuration {
        /// MIME type requested for the provider's response.
        response_mime_type: &'static str,
        /// Sampling temperature sent with the generation request.
        temperature: f32,
    }
    #[derive(serde::Serialize)]
    #[serde(rename_all = "camelCase")]
    /// Top-level model generation request envelope.
    struct Generation<'a> {
        /// Single user message containing the translation prompt.
        contents: [Content<'a>; 1],
        /// Response MIME and sampling options for this request.
        generation_config: Configuration,
    }

    let request = Generation {
        contents: [Content {
            parts: [Part { text: prompt }],
            role: "user",
        }],
        generation_config: Configuration {
            response_mime_type: "application/json",
            temperature: 0.2,
        },
    };
    let mut writer = BufferWriter::new(buffer);
    serde_json::to_writer(&mut writer, &request).map_err(|error| {
        writer.memory_error().map_or_else(
            || GeminiTranslatorError::RequestEncode(error.to_string()),
            GeminiTranslatorError::Memory,
        )
    })
}

/// Write translation instructions and serialized field data into the caller's formatter.
fn write_translation_prompt(
    source_language: &str,
    target_language: &str,
    scope: &str,
    fields_json: &str,
    output: &mut impl std::fmt::Write,
) -> std::fmt::Result {
    write!(
        output,
        "Translate the provided authoring fields from {source_language} to {target_language}.

Scope: {scope}

Return JSON with this exact shape:
{{
  \"fields\": {{
    \"field_name\": \"translated value\"
  }}
}}

Rules:
1. Preserve the field keys exactly as provided.
2. Preserve Markdown, Org markup, headings, bullet lists, tables, links, image URLs, code fences, inline code, and YAML/front matter structure.
3. Preserve shortcode tokens exactly, including anything inside square brackets such as [content-link slug=\"...\"].
4. Do not translate URLs, slugs, role names, identifiers, email addresses, or code.
5. If a field is effectively plain text, translate naturally for the target locale.
6. If a field contains formatted content, translate only the human-readable prose while keeping the syntax intact.
7. Do not add commentary, explanations, or extra fields.
8. Keep whitespace reasonable and preserve paragraph boundaries.

Fields JSON:
{fields_json}"
    )
}

/// Fetch the provider response under the caller's HTTP capability.
fn fetch_generation<R>(
    storage: &effect::EffectConstruction<R, GeminiTranslatorError>,
    cleanup: &effect::PreparedCleanupConfig<GeminiTranslatorError>,
    response_failures: &effect::PreparedCleanupConfig<std::convert::Infallible>,
    response_memory: &effect::HttpResponseMemory,
    execution: &effect::PreparedScopedExecution<GeminiTranslatorError>,
    http_request: HttpRequest,
) -> Effect<(u16, effect::HttpBodyText), GeminiTranslatorError, R>
where
    R: HasHttpTransport + Send + Sync + 'static,
{
    let body_storage = match storage.try_clone() {
        Ok(selected) => selected,
        Err(error) => {
            return effect_fail! { storage: storage, error: GeminiTranslatorError::Memory(error), };
        }
    };
    effect::http::with_response(
        storage,
        &effect::http::HttpResponseContext {
            cleanup,
            response_failures,
            response_memory,
        },
        execution,
        http_request,
        |_| true,
        GeminiTranslatorError::Fetch,
        move |response| {
            let status = match response.with(|response| response.status().0) {
                Ok(status) => status,
                Err(defect) => return effect_die! { storage: &body_storage, defect: defect },
            };
            effect_map! {
                storage: &body_storage,
                program: effect::http::text(&body_storage, response, GeminiTranslatorError::Fetch),
                map: move |text| (status, text),
            }
        },
    )
}

/// Project one fetched response into the translated fields.
fn response_result(
    status: u16,
    text: &str,
    fields: NormalizedFields,
    target_language: InputBytes,
    scratch: &mut ResponseScratch,
) -> Result<AuthoringTranslationResult, GeminiTranslatorError> {
    if !(200..300).contains(&status) {
        return Err(GeminiTranslatorError::Provider(provider_error(
            status,
            text,
            &mut scratch.text,
        )));
    }
    decode_response(text, fields, target_language, scratch)
}

/// Decode the provider response and apply the source's field parser.
fn decode_response(
    text: &str,
    mut fields: NormalizedFields,
    target_language: InputBytes,
    scratch: &mut ResponseScratch,
) -> Result<AuthoringTranslationResult, GeminiTranslatorError> {
    if text.is_empty() {
        return Err(GeminiTranslatorError::NoContent);
    }
    match response_decode::decode(text, &mut scratch.text)
        .map_err(|error| GeminiTranslatorError::ResponseDecode(format!("{error}\n{text}")))?
    {
        response_decode::Shape::Ready => {}
        response_decode::Shape::NoContent => return Err(GeminiTranslatorError::NoContent),
        response_decode::Shape::Invalid(message) => {
            return Err(GeminiTranslatorError::ResponseDecode(message.to_owned()));
        }
        response_decode::Shape::Memory(error) => return Err(GeminiTranslatorError::Memory(error)),
    }
    let response_text = std::str::from_utf8(scratch.text.as_slice())
        .map_err(|_| GeminiTranslatorError::Memory(MemoryError::UnsupportedRunContract))?;
    let mut parsed =
        parse_authoring_translation_fields_prepared(response_text, &mut scratch.repair).map_err(
            |error| match error {
                PreparedFieldParseError::Memory(error) => GeminiTranslatorError::Memory(error),
                PreparedFieldParseError::Json(error) => {
                    GeminiTranslatorError::ParseResponse(error.to_string())
                }
            },
        )?;
    parsed.retain(|name, _| fields.0.as_slice().iter().any(|field| &field.name == name));
    while let Some(field) = fields.0.pop() {
        // Popping visits later input fields first. Keep that entry so duplicate
        // names retain the previous forward traversal's last-input-wins rule.
        if let std::collections::btree_map::Entry::Vacant(e) = parsed.entry(field.name) {
            e.insert(field.value);
        }
    }
    Ok(AuthoringTranslationResult {
        target_language,
        fields: crate::definitions::SharedMap::new(parsed),
    })
}

/// Build the provider error from a non-success response.
fn provider_error(status: u16, body: &str, scratch: &mut Buffer<'static>) -> GeminiProviderError {
    let fallback = || GeminiProviderError {
        code: status,
        status: http::StatusCode::from_u16(status)
            .ok()
            .and_then(|status| status.canonical_reason())
            .map_or_else(|| status.to_string(), |reason| format!("{status} {reason}")),
        message: body.to_owned(),
    };
    match provider_decode::decode(body, scratch) {
        Ok(Some(error)) => error,
        Ok(None) | Err(_) => fallback(),
    }
}

/// Render one fetch failure without requiring a display implementation from it.
fn write_fetch_failure(
    failure: &FetchFailure,
    output: &mut std::fmt::Formatter<'_>,
) -> std::fmt::Result {
    match failure {
        FetchFailure::Memory(error) => write!(output, "HTTP storage: {error}"),
        FetchFailure::Transport(defect) => write!(output, "native transport: {}", defect.message()),
        FetchFailure::Http(status) => write!(output, "HTTP status {}", status.0),
        FetchFailure::Decode(defect) => write!(output, "response decode: {}", defect.message()),
    }
}
