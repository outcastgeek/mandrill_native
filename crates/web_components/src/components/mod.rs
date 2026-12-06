//! Component families and metadata used to enumerate renderers and bundled sources.

/// Renderers that apply neomorphic surface styling to the base components.
pub mod neomorphism;
/// Design tokens, class selection, translated strings, and source discovery.
pub mod shared;
/// Base component markup and property builders using shared utility classes.
pub mod unstyled;

/// Identifies one named renderer within a component family and source module.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ComponentInfo {
    /// Component family key, such as `unstyled` or `neomorphism`.
    pub family: &'static str,
    /// Rust module key within the component family.
    pub module: &'static str,
    /// Name used to identify this value in forms or component state.
    pub name: &'static str,
}

/// Bundled Rust source for a component module, suitable for source viewers.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct FileSource {
    /// Component family key, such as `unstyled` or `neomorphism`.
    pub family: &'static str,
    /// Rust module key within the component family.
    pub module: &'static str,
    /// Repository-relative path identifying the bundled source file.
    pub path: &'static str,
    /// Complete Rust source embedded in the binary at compile time.
    pub source: &'static str,
}

/// Lists base renderers followed by neomorphic renderers, preserving each registry's order.
#[must_use]
pub fn all_components() -> Vec<ComponentInfo> {
    let mut components = unstyled::all_components();
    components.extend(neomorphism::all_components());
    components
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies all components combines unstyled and neomorphism registries.
    fn all_components_combines_unstyled_and_neomorphism_registries() {
        let unstyled_components = unstyled::all_components();
        let neomorphism_components = neomorphism::all_components();
        let all = all_components();

        assert_eq!(
            all.len(),
            unstyled_components.len() + neomorphism_components.len()
        );
        assert!(all.iter().any(|component| component.family == "unstyled"));
        assert!(
            all.iter()
                .any(|component| component.family == "neomorphism")
        );
        assert!(all.iter().any(|component| component.name == "Button"));
        assert!(all.iter().any(|component| component.name == "ChevronLeft"));
    }
}
