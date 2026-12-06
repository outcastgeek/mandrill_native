//! Verify default Any-driver installation respects an existing custom registry.

#![cfg(feature = "any")]

/// This target has its own process-global registry, independent of dispatch tests.
#[test]
fn custom_registry_conflict_returns_a_stable_typed_error()
-> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    sqlx::any::install_drivers(&[])?;

    assert_eq!(
        sqlx::any::install_default_drivers(),
        Err(sqlx::any::DriversAlreadyInstalled)
    );
    assert_eq!(
        sqlx::any::install_default_drivers(),
        Err(sqlx::any::DriversAlreadyInstalled)
    );
    Ok(())
}
