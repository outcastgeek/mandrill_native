#![cfg(test)]

use super::*;

#[test]
/// Check that a static custom diagnostic preserves identity and equality without allocating.
fn static_custom_diagnostics_preserve_identity_equality_and_allocate_nothing() {
    let ordinary = Defect::new("WebSocket aborted");
    let (defect, allocations) = crate::telemetry::counted_test_allocations(|| {
        let defect = Defect::static_message("WebSocket aborted");
        let retained = defect.clone();
        assert_eq!(defect, retained);
        drop(defect);
        retained
    });
    assert_eq!(allocations, 0);
    assert_eq!(defect.kind(), DefectKind::Custom);
    assert_eq!(defect.message(), "WebSocket aborted");
    assert_eq!(defect, ordinary);
    assert_eq!(ordinary, defect);
    assert_ne!(defect, Defect::static_message("WebSocket send cancelled"));
    assert_ne!(defect, Defect::new("WebSocket receive cancelled"));
    let library = Defect::library(LibraryDefect::ProviderClosed);
    assert_ne!(
        Defect::static_message(LibraryDefect::ProviderClosed.message()),
        library
    );
    assert!(!defect.panic_message_truncated());
    assert_eq!(defect.panic_original_length(), None);
}
