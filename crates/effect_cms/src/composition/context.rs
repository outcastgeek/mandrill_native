//! Native request context used by the canonical form service.
use crate::validation::{ValidationArgument, ValidationTranslation};
use effect_server::Request;
use std::sync::Arc;
/// Translate validation keys and typed arguments with the native request context.
pub type ValidationMessageTranslator =
    Arc<dyn Fn(&Request, &str, &[&ValidationArgument]) -> String + Send + Sync + 'static>;
/// Native request and optional validation translator supplied to form workflows.
pub struct CMSRequestContext {
    /// Native request retained for form and validation translation context.
    pub request: Request,
    /// Optional request-aware translator for typed validation arguments.
    pub validation_translate: Option<ValidationMessageTranslator>,
}
impl CMSRequestContext {
    #[must_use]
    /// Retain the native request and selected validation translation callback.
    pub fn new(
        request: Request,
        validation_translate: Option<ValidationMessageTranslator>,
    ) -> Self {
        Self {
            request,
            validation_translate,
        }
    }
}
impl ValidationTranslation for CMSRequestContext {
    /// Translate through the configured request callback, otherwise retain the validation key.
    fn translate(&self, key: &str, args: &[&ValidationArgument]) -> String {
        self.validation_translate.as_ref().map_or_else(
            || key.to_owned(),
            |translate| translate(&self.request, key, args),
        )
    }
}
