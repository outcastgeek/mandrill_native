//! Byte-preserving authoring form admission using the canonical cached input owner.
use super::contracts::{AuthoringTranslationField, AuthoringTranslationRequest};
use crate::commands::InputBytes;
use crate::form_media::{InitializeForm, MergedFormPolicy, initialize_merged_form_inner};
use crate::forms::{PreparedMergedForm, PreparedMergedForms};
use effect::{Effect, effect, effect_future, effect_sync, effect_try_sync};
use effect_server::{ByteFormData, Request, ServerError};
use std::sync::Arc;

/// Decoded authoring input held in an ordinary owned form or a prepared regional snapshot.
pub enum AuthoringForm {
    /// Owned decoded values with an optional retained native parsing diagnostic.
    Ordinary {
        /// Merged decoded fields retaining repeated value order and exact input bytes.
        values: ByteFormData,
        /// Recoverable or terminal native form diagnostic recorded while obtaining this snapshot.
        error: Option<ServerError>,
    },
    /// Region-backed form snapshot retaining its workspace lease.
    Prepared(
        /// Admitted decoded form and its optional parsing diagnostic.
        PreparedMergedForm,
    ),
}
impl AuthoringForm {
    /// Copy the first matching field value without trimming, returning empty bytes when absent.
    pub(crate) fn first(&self, key: &str) -> InputBytes {
        self.values(key.as_bytes())
            .next()
            .map_or_default(InputBytes::from)
    }
    /// Borrow the retained native form diagnostic from either storage representation.
    pub(crate) const fn error(&self) -> Option<&ServerError> {
        match self {
            Self::Ordinary { error, .. } => error.as_ref(),
            Self::Prepared(form) => form.diagnostic(),
        }
    }

    /// Remove the retained native form diagnostic from either storage representation.
    const fn take_diagnostic(&mut self) -> Option<ServerError> {
        match self {
            Self::Ordinary { error, .. } => error.take(),
            Self::Prepared(form) => form.take_diagnostic(),
        }
    }
}

/// Byte-valued repeated-field access shared by ordinary and prepared authoring input.
trait AuthoringValues {
    /// Borrow matching repeated field values in the snapshot's established order.
    fn values<'a>(&'a self, key: &'a [u8]) -> impl Iterator<Item = &'a [u8]> + 'a;
}
impl AuthoringValues for AuthoringForm {
    /// Borrow matching repeated field values in the snapshot's established order.
    fn values<'a>(&'a self, key: &'a [u8]) -> impl Iterator<Item = &'a [u8]> + 'a {
        let ordinary = match self {
            Self::Ordinary { values, .. } => values.values.get(key),
            Self::Prepared(_) => None,
        };
        let prepared = match self {
            Self::Ordinary { .. } => None,
            Self::Prepared(form) => Some(form.values(key)),
        };
        ordinary
            .into_iter()
            .flatten()
            .map(Vec::as_slice)
            .chain(prepared.into_iter().flatten())
    }
}
impl AuthoringValues for ByteFormData {
    /// Borrow matching repeated field values in the snapshot's established order.
    fn values<'a>(&'a self, key: &'a [u8]) -> impl Iterator<Item = &'a [u8]> + 'a {
        self.values
            .get(key)
            .into_iter()
            .flatten()
            .map(Vec::as_slice)
    }
}
impl AuthoringValues for PreparedMergedForm {
    /// Borrow matching repeated field values in the snapshot's established order.
    fn values<'a>(&'a self, key: &'a [u8]) -> impl Iterator<Item = &'a [u8]> + 'a {
        self.values(key)
    }
}

/// The original native form diagnostic.
#[derive(Debug)]
pub enum AuthoringTranslationRequestError {
    /// Native authoring form admission or parsing failure.
    Form(
        /// Original server form failure preserved without conversion to text.
        ServerError,
    ),
}
impl std::fmt::Display for AuthoringTranslationRequestError {
    /// Display the original native form diagnostic.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Form(error) => std::fmt::Display::fmt(error, f),
        }
    }
}
impl std::error::Error for AuthoringTranslationRequestError {
    /// Expose the original native form diagnostic as the error source.
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Form(error) => Some(error),
        }
    }
}

/// Reuse supplied decoded values or read the merged form, retaining parsing failures alongside available fields.
pub fn read_authoring_form<E, R>(
    request: Request,
    policy: MergedFormPolicy,
    form: Option<Arc<ByteFormData>>,
    mode: InitializeForm,
) -> Effect<AuthoringForm, E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    if let Some(form) = form {
        return effect_sync! {
            body: move || AuthoringForm::Ordinary {
                values: ByteFormData {
                    values: form.values.clone(),
                },
                error: None,
            }
        };
    }
    effect_future! {
        exit_with_context; body: move |_, _| {
            let request = request.try_clone();
            async move {
                let request = match request { Ok(request) => request, Err(error) => return effect::Exit::Die(effect::Defect::from(error)) };
                let form = match initialize_merged_form_inner(&request, policy, mode).await {
                    Ok((values, error)) => AuthoringForm::Ordinary { values, error },
                    Err(error) => AuthoringForm::Ordinary { values: ByteFormData { values: std::collections::BTreeMap::default() }, error: Some(error) },
                };
                effect::Exit::Success(form)
            }
        },
    }
}

/// Project scope, widget, languages, and paired field-name/value columns without performing request I/O.
pub fn parse_authoring_translation_request(
    form: &AuthoringForm,
    widget_key_field_name: &str,
) -> AuthoringTranslationRequest {
    project(form, widget_key_field_name)
}

/// Trim request identity/format fields while preserving target language entries and field values exactly.
fn project(form: &impl AuthoringValues, widget_key: &str) -> AuthoringTranslationRequest {
    let first_trimmed = |key: &[u8]| {
        form.values(key)
            .next()
            .map(crate::validation::trim_unicode_whitespace)
            .map_or_default(InputBytes::from)
    };
    let mut formats = form.values(b"field_format");
    AuthoringTranslationRequest {
        scope: first_trimmed(b"scope"),
        widget_key: first_trimmed(widget_key.as_bytes()),
        source_language: first_trimmed(b"source_language"),
        target_languages: form
            .values(b"target_language")
            .map(InputBytes::from)
            .collect(),
        fields: form
            .values(b"field_name")
            .zip(form.values(b"field_value"))
            .map(|(name, value)| AuthoringTranslationField {
                name: InputBytes::from(crate::validation::trim_unicode_whitespace(name)),
                value: InputBytes::from(value),
                format: formats
                    .next()
                    .map(crate::validation::trim_unicode_whitespace)
                    .map_or_default(InputBytes::from),
            })
            .collect(),
    }
}

/// Admit and parse the authoring form through the selected merged form storage.
/// Projection copies only the bounded fields forming the existing caller-owned DTO.
pub fn parse_authoring_translation_request_prepared<R: Send + Sync + 'static>(
    request: &Request,
    widget_key_field_name: Arc<str>,
    policy: MergedFormPolicy,
    storage: &Arc<PreparedMergedForms>,
) -> Effect<AuthoringTranslationRequest, AuthoringTranslationRequestError, R> {
    let form = storage.read(
        request,
        policy,
        InitializeForm::ParseForm,
        AuthoringTranslationRequestError::Form,
    );
    effect! {
        bind;
        program: form,
        body: move |form: PreparedMergedForm| {
            let name = widget_key_field_name.clone();
            effect_try_sync! {
                once;
                body: move || project_prepared_authoring_request(form, &name),
            }
        },
    }
}

/// Project an already admitted form into the existing consumer request.
///
/// # Errors
/// Returns the already-recorded form diagnostic, if present, before projecting request fields.
pub fn project_prepared_authoring_request(
    mut form: PreparedMergedForm,
    widget_key_field_name: &str,
) -> Result<AuthoringTranslationRequest, AuthoringTranslationRequestError> {
    form.take_diagnostic().map_or_else(
        || Ok(project(&form, widget_key_field_name)),
        |error| Err(AuthoringTranslationRequestError::Form(error)),
    )
}

/// Parse a request with explicit URL-encoded and multipart limits.
pub fn parse_authoring_translation_request_from_form<R>(
    request: &Request,
    widget_key_field_name: &str,
    policy: MergedFormPolicy,
) -> Effect<AuthoringTranslationRequest, AuthoringTranslationRequestError, R>
where
    R: Send + Sync + 'static,
{
    parse_authoring_translation_request_with_form(request, widget_key_field_name, policy, None)
}
/// An initialized form bypasses body parsing and retains the caller's exact values.
pub fn parse_authoring_translation_request_with_form<R>(
    request: &Request,
    widget_key_field_name: &str,
    policy: MergedFormPolicy,
    form: Option<Arc<ByteFormData>>,
) -> Effect<AuthoringTranslationRequest, AuthoringTranslationRequestError, R>
where
    R: Send + Sync + 'static,
{
    let name = widget_key_field_name.to_owned();
    if let Some(form) = form {
        return effect_sync! {
            body: move || project(form.as_ref(), &name)
        };
    }
    effect! {
        bind;
        program:read_authoring_form(match request.try_clone() { Ok(request) => request, Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), } },policy,None,InitializeForm::ParseForm),
        body:move |mut form: AuthoringForm| form.take_diagnostic().map_or_else(
            || { let parsed=parse_authoring_translation_request(&form,&name);effect_sync! {once;body:move || parsed} },
            |error| effect_try_sync! { once; body: move || Err::<AuthoringTranslationRequest,_>(AuthoringTranslationRequestError::Form(error)), },
        ),
    }
}
