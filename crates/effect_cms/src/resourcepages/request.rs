//! Form-value helpers over the canonical initialized form snapshot.
use super::{
    FORM_SUBMIT_ACTION_FIELD_NAME, FORM_SUBMIT_ACTION_VALUE_DRAFT, FORM_SUBMIT_ACTION_VALUE_PUBLISH,
};
use crate::{
    commands::InputBytes,
    form_media::{InitializeForm, MergedFormPolicy, initialize_merged_form_inner},
};
use effect::{Effect, effect_future, effect_sync};
use effect_server::{ByteFormData, Request};
use std::{collections::BTreeMap, sync::Arc};
/// Project from a supplied decoded snapshot synchronously or initialize one asynchronously,
/// using empty fields when request/form initialization is unavailable.
fn with_form_values<A, E, R, F>(
    request: Option<&Request>,
    form: Option<Arc<ByteFormData>>,
    policy: MergedFormPolicy,
    project: F,
) -> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(&ByteFormData) -> A + Send + Sync + 'static,
{
    if let Some(form) = form {
        return effect_sync! { body: move || project(&form) };
    }
    let Some(request) = request else {
        return effect_sync! { body: move || project(&ByteFormData { values: BTreeMap::new() }) };
    };
    let request = match request.try_clone() {
        Ok(request) => request,
        Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
    };
    let project = Arc::new(project);
    effect_future! { exit_with_context; body: move |_, _| {
        let request = request.try_clone();
        let project = Arc::clone(&project);
        async move {
            let request = match request {
                Ok(request) => request,
                Err(error) => return effect::Exit::Die(effect::Defect::from(error)),
            };
            if let Ok((form, _)) =
                initialize_merged_form_inner(&request, policy, InitializeForm::FormValue).await
            {
                return effect::Exit::Success(project(&form));
            }
            effect::Exit::Success(project(&ByteFormData { values: BTreeMap::new() }))
        }
    } }
}
/// Read the first field value as Unicode-trimmed bytes, using empty bytes when absent.
fn first(form: &ByteFormData, key: &[u8]) -> InputBytes {
    form.values
        .get(key)
        .and_then(|values| values.first())
        .map_or_default(|value| InputBytes::from(crate::validation::trim_unicode_whitespace(value)))
}
/// Read a trimmed field, falling back to the trimmed supplied value when the field is empty.
pub fn requested_form_value<E: Send + 'static, R: Send + Sync + 'static>(
    request: Option<&Request>,
    name: impl Into<InputBytes>,
    fallback: impl Into<InputBytes>,
    form: Option<Arc<ByteFormData>>,
    policy: MergedFormPolicy,
) -> Effect<InputBytes, E, R> {
    let name = name.into();
    let fallback = fallback.into();
    with_form_values(request, form, policy, move |form| {
        let value = first(form, name.as_bytes());
        if value.is_empty() {
            fallback.trim()
        } else {
            value
        }
    })
}
/// Select draft/published from submit action, then recognized status, then the normalized fallback.
pub fn requested_content_status<E: Send + 'static, R: Send + Sync + 'static>(
    request: Option<&Request>,
    fallback: &str,
    form: Option<Arc<ByteFormData>>,
    policy: MergedFormPolicy,
) -> Effect<String, E, R> {
    let fallback = fallback.to_owned();
    with_form_values(request, form, policy, move |form| {
        let action = first(form, FORM_SUBMIT_ACTION_FIELD_NAME.as_bytes());
        if action == FORM_SUBMIT_ACTION_VALUE_DRAFT {
            return "draft".to_owned();
        }
        if action == FORM_SUBMIT_ACTION_VALUE_PUBLISH {
            return "published".to_owned();
        }
        let status = first(form, b"status");
        if status == "published" {
            return "published".to_owned();
        }
        if status == "draft" {
            return "draft".to_owned();
        }
        if fallback.trim() == "published" {
            "published".to_owned()
        } else {
            "draft".to_owned()
        }
    })
}
/// Consumer transformation of byte-preserving proposed slug input.
pub type ResourceSlugifier = Arc<dyn Fn(&InputBytes) -> InputBytes + Send + Sync>;
/// Select the requested slug or fallback, use title if still blank, then apply the optional slugifier.
pub fn requested_slug<E: Send + 'static, R: Send + Sync + 'static>(
    request: Option<&Request>,
    title: InputBytes,
    fallback: InputBytes,
    slugify: Option<ResourceSlugifier>,
    form: Option<Arc<ByteFormData>>,
    policy: MergedFormPolicy,
) -> Effect<InputBytes, E, R> {
    with_form_values(request, form, policy, move |form| {
        let value = first(form, b"slug");
        let selected = if value.is_empty() {
            fallback.trim()
        } else {
            value
        };
        let raw = if selected.is_empty() {
            title.trim()
        } else {
            selected
        };
        match slugify.as_ref() {
            Some(slugify) => slugify(&raw),
            None => raw,
        }
    })
}
/// Update supplied initialized views; an absent merged view makes this a no-op.
pub fn set_request_form_value(
    form: Option<&mut ByteFormData>,
    post_form: Option<&mut ByteFormData>,
    key: impl AsRef<[u8]>,
    value: impl AsRef<[u8]>,
) {
    let Some(form) = form else { return };
    let key = crate::validation::trim_unicode_whitespace(key.as_ref());
    if key.is_empty() {
        return;
    }
    let value = crate::validation::trim_unicode_whitespace(value.as_ref()).to_vec();
    form.values.insert(key.to_vec(), vec![value.clone()]);
    if let Some(post) = post_form {
        post.values.insert(key.to_vec(), vec![value]);
    }
}
/// Apply each ordered map entry to the supplied initialized merged and post-form views.
pub fn set_request_form_values(
    mut form: Option<&mut ByteFormData>,
    mut post_form: Option<&mut ByteFormData>,
    values: &BTreeMap<InputBytes, InputBytes>,
) {
    for (key, value) in values {
        set_request_form_value(form.as_deref_mut(), post_form.as_deref_mut(), key, value);
    }
}
