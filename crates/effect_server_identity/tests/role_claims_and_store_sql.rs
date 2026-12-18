//! Integration tests for `BackendRoleClaimsSource`, `NativePrincipalPolicy::create_with_roles`,
//! live DB-backed `evaluate_actor_decision` + TOCTOU SHA-256 `revision` invalidation, and
//! Turso `Executor::describe` verification of `crates/effect_server_identity/src/store/` SQL.
#![cfg(feature = "sqlx-turso")]

use effect_server_identity::{
    BackendRoleClaimsSource, IdentityStoragePolicy, SqlxIdentityStore,
    authority::{PermissionOperation, PermissionTarget},
    build_principal_with_role_claims_and_revision,
    capabilities::NativeBackend,
    evaluate_actor_decision, evaluate_actor_policy, identity_store,
};
use identity_rs::identity::{
    axum::{DEFAULT_PERMISSION_CLAIM_TYPE, RoleClaimAuthorizationPolicy},
    models::{
        ClaimType, ClaimValue, IdentityClaim, IdentityRole, IdentityUser, NewRole, NewUser,
        NormalizedUserName, UserName,
    },
    principal::{ClaimsIdentityOptions, RoleClaimsPrincipalSource},
    store::{RoleClaimStore, RoleStore, UserClaimStore, UserRoleStore, UserStore},
};
use sqlx::{AssertSqlSafe, Executor, SqlSafeStr};
use std::num::NonZeroUsize;
use time::{Duration, OffsetDateTime};

/// Initialize an isolated `:memory:` Turso pool with the authoritative identity migration applied.
async fn memory_backend() -> Result<(sqlx::TursoPool, SqlxIdentityStore), Box<dyn std::error::Error>>
{
    let options = sqlx::TursoConnectOptions::new().pragma("foreign_keys", Some("ON".into()));
    let pool = sqlx::TursoPoolOptions::new()
        .max_connections(4)
        .connect_with(options)
        .await?;
    let store = identity_store! {
        sqlx;
        pool: pool.clone(),
        policy: IdentityStoragePolicy {
            challenge_capacity: NonZeroUsize::MIN,
            utc_now: OffsetDateTime::now_utc,
        },
    }?;
    identity_store! { initialize; backend: store, }.await?;
    Ok((pool, store))
}

/// Create a persisted user account in `store`.
async fn create_user(
    store: &SqlxIdentityStore,
    name: &str,
) -> Result<IdentityUser, Box<dyn std::error::Error>> {
    let user = IdentityUser::with_user_name(UserName::parse(name)?)
        .with_normalized_user_name(Some(NormalizedUserName::parse(name.to_ascii_uppercase())?))?;
    Ok(store
        .create_user(NewUser::from_aggregate(user, false)?)
        .await?)
}

/// Create a persisted role in `store`.
async fn create_role(
    store: &SqlxIdentityStore,
    name: &str,
) -> Result<IdentityRole, Box<dyn std::error::Error>> {
    Ok(store.create_role(NewRole::new(UserName::parse(name)?)?).await?)
}

#[tokio::test]
async fn role_claims_load_into_principal_and_satisfy_live_policy()
-> Result<(), Box<dyn std::error::Error>> {
    let (_pool, store) = memory_backend().await?;
    let user = create_user(&store, "operator_alice").await?;
    let role = create_role(&store, "operator").await?;
    let perm_claim = IdentityClaim::new(
        ClaimType::parse(DEFAULT_PERMISSION_CLAIM_TYPE)?,
        ClaimValue::parse("identity.roles.manage")?,
    );
    store.add_role_claim(&role.id(), perm_claim).await?;
    store
        .add_user_to_role(&user.id(), NormalizedUserName::parse("OPERATOR")?)
        .await?;

    // 1. BackendRoleClaimsSource & NativeBackend::role_claims_for_name both load role claims.
    let direct_claims = BackendRoleClaimsSource::new(&store)
        .get_claims_for_role_name("operator")
        .await
        .map_err(|_| "role claim lookup failed")?;
    assert_eq!(direct_claims.len(), 1);
    let backend_claims = store
        .role_claims_for_name("OPERATOR")
        .await
        .map_err(|_| "native backend role claim lookup failed")?;
    assert_eq!(backend_claims.len(), 1);

    // 2. Principal + SHA-256 revision include role claims and satisfy RoleClaimAuthorizationPolicy.
    let opts = ClaimsIdentityOptions::default();
    let (principal, rev1) =
        build_principal_with_role_claims_and_revision(&store, &user, &opts).await?;
    assert!(!rev1.is_nil());
    assert!(principal.has_claim(DEFAULT_PERMISSION_CLAIM_TYPE, "identity.roles.manage"));
    assert!(principal.is_in_role("OPERATOR", &opts.role_claim_type));

    let policy = RoleClaimAuthorizationPolicy::require_permission("identity.roles.manage");
    assert!(evaluate_actor_policy(&store, user.id(), &policy, &opts).await?);

    let decision = evaluate_actor_decision(
        &store,
        user.id(),
        &policy,
        &opts,
        PermissionTarget::Roles,
        PermissionOperation::RoleCreate,
        OffsetDateTime::now_utc() + Duration::minutes(5),
    )
    .await?;
    assert!(decision.allowed);
    assert_eq!(decision.revision, rev1);

    // Unprivileged user without the role/permission is denied (fail-closed).
    let customer = create_user(&store, "customer_bob").await?;
    assert!(!evaluate_actor_policy(&store, customer.id(), &policy, &opts).await?);
    let denied = evaluate_actor_decision(
        &store,
        customer.id(),
        &policy,
        &opts,
        PermissionTarget::Roles,
        PermissionOperation::RoleCreate,
        OffsetDateTime::now_utc() + Duration::minutes(5),
    )
    .await?;
    assert!(!denied.allowed);
    Ok(())
}

#[tokio::test]
async fn toctou_revocation_of_role_claim_or_membership_changes_revision()
-> Result<(), Box<dyn std::error::Error>> {
    let (_pool, store) = memory_backend().await?;
    let user = create_user(&store, "admin_carol").await?;
    let role = create_role(&store, "operator").await?;
    let perm_claim = IdentityClaim::new(
        ClaimType::parse(DEFAULT_PERMISSION_CLAIM_TYPE)?,
        ClaimValue::parse("identity.roles.manage")?,
    );
    store.add_role_claim(&role.id(), perm_claim.clone()).await?;
    store
        .add_user_to_role(&user.id(), NormalizedUserName::parse("OPERATOR")?)
        .await?;

    let opts = ClaimsIdentityOptions::default();
    let policy = RoleClaimAuthorizationPolicy::require_permission("identity.roles.manage");
    let expires_at = OffsetDateTime::now_utc() + Duration::minutes(5);

    let before = evaluate_actor_decision(
        &store,
        user.id(),
        &policy,
        &opts,
        PermissionTarget::Roles,
        PermissionOperation::RoleCreate,
        expires_at,
    )
    .await?;
    assert!(before.allowed);
    assert!(!before.revision.is_nil());

    // Revoke role claim concurrently -> revision MUST change AND decision MUST deny!
    store.remove_role_claim(&role.id(), &perm_claim).await?;
    let after_claim_revoke = evaluate_actor_decision(
        &store,
        user.id(),
        &policy,
        &opts,
        PermissionTarget::Roles,
        PermissionOperation::RoleCreate,
        expires_at,
    )
    .await?;
    assert!(!after_claim_revoke.allowed);
    assert_ne!(after_claim_revoke.revision, before.revision);

    // Re-add role claim -> revision is deterministic for the exact same state.
    store.add_role_claim(&role.id(), perm_claim).await?;
    let restored = evaluate_actor_decision(
        &store,
        user.id(),
        &policy,
        &opts,
        PermissionTarget::Roles,
        PermissionOperation::RoleCreate,
        expires_at,
    )
    .await?;
    assert!(restored.allowed);
    assert_eq!(restored.revision, before.revision);

    // Direct user claim mutation also changes revision deterministically.
    let direct = IdentityClaim::new(ClaimType::parse("tier")?, ClaimValue::parse("gold")?);
    store.add_user_claims(&user.id(), vec![direct]).await?;
    let after_user_claim = evaluate_actor_decision(
        &store,
        user.id(),
        &policy,
        &opts,
        PermissionTarget::Roles,
        PermissionOperation::RoleCreate,
        expires_at,
    )
    .await?;
    assert!(after_user_claim.allowed);
    assert_ne!(after_user_claim.revision, before.revision);

    // Removing role membership changes revision and denies permission immediately.
    store
        .remove_user_from_role(&user.id(), &NormalizedUserName::parse("OPERATOR")?)
        .await?;
    let after_role_revoke = evaluate_actor_decision(
        &store,
        user.id(),
        &policy,
        &opts,
        PermissionTarget::Roles,
        PermissionOperation::RoleCreate,
        expires_at,
    )
    .await?;
    assert!(!after_role_revoke.allowed);
    assert_ne!(after_role_revoke.revision, after_user_claim.revision);
    Ok(())
}

/// Representative authoritative SQL statements covering ALL 16 tables in
/// `crates/effect_server_identity/migrations/202610090001_identity.sql`.
const IDENTITY_STORE_STATEMENTS: &[(&str, &str)] = &[
        (
            "browser_contexts_insert",
            "INSERT INTO effect_identity_browser_contexts (id, expires_at, payload) VALUES (?1, ?2, ?3)",
        ),
        (
            "browser_contexts_select",
            "SELECT payload, expires_at FROM effect_identity_browser_contexts WHERE id = ?1",
        ),
        (
            "users_insert",
            "INSERT INTO effect_identity_users (id, normalized_user_name, normalized_email, concurrency_stamp, payload) VALUES (?1, ?2, ?3, ?4, ?5)",
        ),
        (
            "users_select_by_name",
            "SELECT payload FROM effect_identity_users WHERE normalized_user_name = ?1",
        ),
        (
            "users_select_by_email",
            "SELECT payload FROM effect_identity_users WHERE normalized_email = ?1 LIMIT 2",
        ),
        (
            "users_update_cas",
            "UPDATE effect_identity_users SET normalized_user_name = ?1, normalized_email = ?2, concurrency_stamp = ?3, payload = ?4 WHERE id = ?5 AND concurrency_stamp = ?6",
        ),
        (
            "users_delete_rev",
            "DELETE FROM effect_identity_users WHERE id = ?1 AND aggregate_revision = ?2",
        ),
        (
            "protected_users_select",
            "SELECT require_unique, payload FROM effect_identity_protected_users WHERE user_id = ?1",
        ),
        (
            "protected_indexes_lookup",
            "SELECT user_id FROM effect_identity_protected_indexes WHERE field = ?1 AND key_id = ?2 AND digest = ?3 LIMIT 2",
        ),
        (
            "user_email_policy_insert",
            "INSERT INTO effect_identity_user_email_policy (user_id, require_unique) VALUES (?1, ?2)",
        ),
        (
            "roles_insert",
            "INSERT INTO effect_identity_roles (id, normalized_name, concurrency_stamp, payload) VALUES (?1, ?2, ?3, ?4)",
        ),
        (
            "roles_select_by_name",
            "SELECT payload FROM effect_identity_roles WHERE normalized_name = ?1",
        ),
        (
            "user_roles_join",
            "SELECT r.normalized_name FROM effect_identity_user_roles ur JOIN effect_identity_roles r ON r.id = ur.role_id WHERE ur.user_id = ?1 ORDER BY r.normalized_name LIMIT 101",
        ),
        (
            "user_claims_select",
            "SELECT claim_type, claim_value FROM effect_identity_user_claims WHERE user_id = ?1 ORDER BY id LIMIT 101",
        ),
        (
            "role_claims_select",
            "SELECT claim_type, claim_value FROM effect_identity_role_claims WHERE role_id = ?1 ORDER BY id LIMIT 101",
        ),
        (
            "role_claims_insert",
            "INSERT INTO effect_identity_role_claims (role_id, claim_type, claim_value) VALUES (?1, ?2, ?3)",
        ),
        (
            "role_claims_delete",
            "DELETE FROM effect_identity_role_claims WHERE role_id = ?1 AND claim_type = ?2 AND claim_value = ?3",
        ),
        (
            "user_logins_select",
            "SELECT login_provider, provider_key, provider_display_name FROM effect_identity_user_logins WHERE user_id = ?1 ORDER BY login_provider, provider_key LIMIT 101",
        ),
        (
            "user_tokens_select",
            "SELECT login_provider, name, value FROM effect_identity_user_tokens WHERE user_id = ?1 AND value IS NOT NULL ORDER BY login_provider, name LIMIT 101",
        ),
        (
            "recovery_hashes_select",
            "SELECT code_hash FROM effect_identity_user_recovery_code_hashes WHERE user_id = ?1 ORDER BY id LIMIT 101",
        ),
        (
            "user_passkeys_select",
            "SELECT payload FROM effect_identity_user_passkeys WHERE user_id = ?1 ORDER BY credential_id LIMIT 101",
        ),
        (
            "passkey_challenges_select",
            "SELECT purpose, expires_at, payload FROM effect_identity_passkey_challenges WHERE challenge = ?1",
        ),
        (
            "records_select",
            "SELECT revision, codec_version, expires_at, payload FROM effect_identity_records WHERE category = ?1 AND owner = ?2 AND record_id = ?3",
        ),
        (
            "audit_insert",
            "INSERT INTO effect_identity_audit (owner, event_id, codec_version, payload) VALUES (?1, ?2, ?3, ?4)",
        ),
];

#[tokio::test]
async fn identity_store_sql_statements_describe_against_schema_migration()
-> Result<(), Box<dyn std::error::Error>> {
    let (pool, _store) = memory_backend().await?;
    let mut conn = pool.acquire().await?;

    for (name, sql) in IDENTITY_STORE_STATEMENTS {
        let described = (&mut *conn)
            .describe(AssertSqlSafe(*sql).into_sql_str())
            .await;
        assert!(
            described.is_ok(),
            "identity store SQL `{name}` failed Turso describe(): {:?}",
            described.err()
        );
    }
    Ok(())
}
