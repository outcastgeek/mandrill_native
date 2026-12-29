//! Real `effect_server_web::localization` bridge backed by `REGION_WEB`:
//! - `CatalogLimits`, `MissingMessage::{Fail, Key}`, `CultureId`, `CultureSet`
//! - `CatalogDefinition`, `CatalogResource`, `Contract`, `CatalogRuntime`,
//!   `PreparedCatalogGenerations`, `LocalizationRuntimeMemory`, `PinnedCatalog`, `Localization`
//! - `localization!` and `message_arguments!` macros
//! - Zero-heap `effect::PreparedJsonReaderPool` JSON catalog flattening enforcing `CatalogLimits`.

use crate::abi::{MandrillI18nLimitsConfig, MandrillMissingMessagePolicy, MandrillStatus};
use crate::event_ring::StackFmt;
use crate::ffi::{BridgeResult, RegionalMap, RegionalVec, map_memory_status};
use crate::http_helpers::OtelTelemetryFrames;
use crate::memory::REGION_WEB;
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner, TrackedTask};
use crate::tokio_ops::{await_with_prepared_timeout, map_clock_err};
use effect::memory::{Bytes, MemoryError, MetadataLock, PreparedMemory, RegionAllocator, RunFrames};
use effect::{
    Cancellation, Deferred, Effect, EffectConstruction, Exit, LogLevel, PanicMessageOverflow,
    ParseLimits, PreparedCleanupConfig, PreparedCleanupPool, PreparedIssueMemory,
    PreparedIssueMemoryCapacity, PreparedJsonArrayCapacity, PreparedJsonKind,
    PreparedJsonParserCapacity, PreparedJsonParserPool, PreparedJsonReaderPool, PreparedJsonValue,
    PreparedPanicConfig, PreparedPanicPool, PreparedScopeLimits, PreparedScopedExecution,
    QueueError, SchemaIssue, SchemaIssueKind, SemaphoreMemory, effect, effect_from_result,
    effect_future, effect_scope, effect_sync, effect_try_future, effect_try_sync, memory_write,
};
use effect_tracing::SinkFieldValue;
use effect_server::Request;
use effect_server::native::axum::body::Body;
use effect_server::native::bytes::Bytes as HttpBytes;
use effect_server::native::http;
use effect_server::partition_demand::layout_envelope;
use effect_server_web::localization::{
    ArgumentList, CatalogDefinition, CatalogLimits, CatalogResource, CatalogRuntime,
    CatalogSelection, Contract, CultureId, CultureSet, LocalePreferences, LocalizationError,
    LocalizationRuntimeMemory, Message, MessageContract, MissingMessage, NamedArgument,
    PinnedCatalog, PreferenceError, PreferencePolicy, PreferenceShutdown, PreferenceSubmission,
    PreparedCatalogGenerations, PreparedLocalePreferences, Template, negotiate_accept_language,
};
use effect_server_web::{localization, message_arguments};
use effect_tokio::TokioClock;
use std::alloc::Layout;
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::num::NonZeroUsize;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

const I18N_SCOPE_LIMITS: PreparedScopeLimits = PreparedScopeLimits {
    finalizers: 4,
    segments: 0,
};

const I18N_PANIC_CFG: PreparedPanicConfig = PreparedPanicConfig {
    slots: 16,
    bytes_per_message: Bytes::new(128),
    overflow: PanicMessageOverflow::Utf8Prefix,
};

struct MandrillCatalogFamily;

struct GenerationMetaContract;

impl MessageContract for GenerationMetaContract {
    type Catalogue = MandrillCatalogFamily;
    type Arguments = NamedArgument<u64, ()>;
    const CATALOGUE: &'static str = "mandrill";
    const KEY: &'static str = "_meta.generation";
    const FIELDS: &'static [&'static str] = &["gen"];
}

#[derive(Clone)]
struct OwnedArgs(Vec<(String, String)>);

impl ArgumentList for OwnedArgs {
    fn names(&self) -> Vec<&str> {
        self.0.iter().map(|(k, _)| k.as_str()).collect()
    }

    fn value(&self, field: &str, _culture: &CultureId) -> Result<String, LocalizationError> {
        self.0
            .iter()
            .find(|(k, _)| k == field)
            .map(|(_, v)| v.clone())
            .ok_or_else(|| LocalizationError::Template(field.into()))
    }

    fn write_value(
        &self,
        field: &str,
        _culture: &CultureId,
        append: &mut dyn FnMut(&str) -> Result<(), LocalizationError>,
    ) -> Result<(), LocalizationError> {
        let val = self
            .0
            .iter()
            .find(|(k, _)| k == field)
            .map(|(_, v)| v.as_str())
            .ok_or_else(|| LocalizationError::Template(field.into()))?;
        append(val)
    }
}

#[derive(Clone, Copy)]
pub struct ValidatedI18nConfig {
    pub limits: CatalogLimits,
    pub missing: MissingMessage,
    pub max_generations: NonZeroUsize,
    pub max_resources: NonZeroUsize,
}

impl ValidatedI18nConfig {
    pub fn defaults() -> Self {
        let d = MandrillI18nLimitsConfig::defaults();
        Self {
            limits: CatalogLimits {
                bytes: NonZeroUsize::new(usize::try_from(d.max_resource_bytes).unwrap_or(65_536))
                    .unwrap_or(NonZeroUsize::MIN),
                depth: NonZeroUsize::new(usize::try_from(d.max_depth).unwrap_or(16))
                    .unwrap_or(NonZeroUsize::MIN),
                keys: NonZeroUsize::new(usize::try_from(d.max_keys).unwrap_or(2048))
                    .unwrap_or(NonZeroUsize::MIN),
                key_bytes: NonZeroUsize::new(usize::try_from(d.max_key_bytes).unwrap_or(256))
                    .unwrap_or(NonZeroUsize::MIN),
                value_bytes: NonZeroUsize::new(usize::try_from(d.max_value_bytes).unwrap_or(4096))
                    .unwrap_or(NonZeroUsize::MIN),
                message_bytes: NonZeroUsize::new(
                    usize::try_from(d.max_message_bytes).unwrap_or(65_536),
                )
                .unwrap_or(NonZeroUsize::MIN),
            },
            missing: MissingMessage::Fail,
            max_generations: NonZeroUsize::new(usize::try_from(d.max_generations).unwrap_or(4))
                .unwrap_or(NonZeroUsize::MIN),
            max_resources: NonZeroUsize::new(usize::try_from(d.max_resources).unwrap_or(16))
                .unwrap_or(NonZeroUsize::MIN),
        }
    }

    pub fn from_abi(raw: &MandrillI18nLimitsConfig) -> BridgeResult<Self> {
        let missing = match raw.missing_policy {
            v if v == MandrillMissingMessagePolicy::Fail as u32 => MissingMessage::Fail,
            v if v == MandrillMissingMessagePolicy::Key as u32 => MissingMessage::Key,
            _ => {
                return Err((
                    MandrillStatus::InvalidConfig,
                    "invalid i18n missing_policy discriminant",
                ));
            }
        };
        let to_nz_u64 = |v: u64, msg: &'static str| {
            usize::try_from(v)
                .ok()
                .and_then(NonZeroUsize::new)
                .ok_or((MandrillStatus::InvalidConfig, msg))
        };
        let to_nz_u32 = |v: u32, msg: &'static str| {
            usize::try_from(v)
                .ok()
                .and_then(NonZeroUsize::new)
                .ok_or((MandrillStatus::InvalidConfig, msg))
        };
        Ok(Self {
            limits: CatalogLimits {
                bytes: to_nz_u64(raw.max_resource_bytes, "max_resource_bytes must be > 0")?,
                depth: to_nz_u32(raw.max_depth, "max_depth must be > 0")?,
                keys: to_nz_u32(raw.max_keys, "max_keys must be > 0")?,
                key_bytes: to_nz_u32(raw.max_key_bytes, "max_key_bytes must be > 0")?,
                value_bytes: to_nz_u32(raw.max_value_bytes, "max_value_bytes must be > 0")?,
                message_bytes: to_nz_u32(raw.max_message_bytes, "max_message_bytes must be > 0")?,
            },
            missing,
            max_generations: to_nz_u32(raw.max_generations, "max_generations must be > 0")?,
            max_resources: to_nz_u32(raw.max_resources, "max_resources must be > 0")?,
        })
    }
}

/// Parameters for resolving effective UI and formatting cultures with preference precedence.
pub struct CultureResolveRequest<'a> {
    pub user: &'a str,
    pub accept_language: &'a str,
    pub explicit_ui: &'a str,
    pub explicit_fmt: &'a str,
    pub default_locale: &'a str,
}

/// Snapshot of `LocalePreferences::status()` returned across C-ABI.
pub struct LocalePreferenceStatus {
    pub has_persisted: bool,
    pub has_failure: bool,
    pub user: String,
    pub locale: String,
}

struct LivePreferencesActor {
    prefs: LocalePreferences<String, MandrillStatus>,
    submit_storage: EffectConstruction<MandrillRuntimeEnv, PreferenceError<MandrillStatus>>,
    submit_execution: PreparedScopedExecution<PreferenceError<MandrillStatus>>,
    run_frames: RunFrames,
    close_signal: Cancellation,
    join_handle: Option<TrackedTask>,
}

struct LiveCatalogActor {
    runtime: CatalogRuntime<MandrillCatalogFamily, MandrillRuntimeEnv>,
    version: Arc<AtomicU64>,
    close_signal: Cancellation,
    join_handle: Option<TrackedTask>,
    run_frames: RunFrames,
    startup: EffectConstruction<MandrillRuntimeEnv, LocalizationError>,
}

struct PublishedCatalog {
    cultures: CultureSet,
    supported_pairs: Vec<(String, String)>,
    templates: BTreeMap<CultureId, BTreeMap<String, Template>>,
    limits: CatalogLimits,
    missing: MissingMessage,
    pinned: Option<PinnedCatalog<MandrillCatalogFamily>>,
}

struct I18nInner {
    config: ValidatedI18nConfig,
    actor: Option<LiveCatalogActor>,
    active_gen: u64,
    last_dir: Option<PathBuf>,
}

/// Real `effect_server_web::localization` state owned by `WebState`.
pub struct I18nSubsystem {
    env: Arc<MandrillRuntimeEnv>,
    alloc: Option<RegionAllocator<'static>>,
    state: MetadataLock<I18nInner>,
    generations: RegionalMap<u64, Arc<PublishedCatalog>>,
    staged: RegionalVec<(CultureId, String, Template)>,
    prefs_actor: MetadataLock<Option<LivePreferencesActor>>,
    persisted_prefs: Arc<RegionalMap<String, CultureId>>,
}

impl I18nSubsystem {
    #[must_use]
    pub fn new(
        env: Arc<MandrillRuntimeEnv>,
        alloc: Option<RegionAllocator<'static>>,
    ) -> Self {
        Self {
            env,
            alloc,
            state: MetadataLock::new(I18nInner {
                config: ValidatedI18nConfig::defaults(),
                actor: None,
                active_gen: 0,
                last_dir: None,
            }),
            generations: RegionalMap::new(),
            staged: RegionalVec::new(),
            prefs_actor: MetadataLock::new(None),
            persisted_prefs: Arc::new(RegionalMap::new()),
        }
    }

    const fn require_alloc(&self) -> BridgeResult<&RegionAllocator<'static>> {
        match self.alloc.as_ref() {
            Some(a) => Ok(a),
            None => Err((MandrillStatus::SubsystemDisabled, "web partition disabled")),
        }
    }

    pub fn configure_limits(
        &self,
        rt: &MandrillRuntimeInner,
        cfg: &MandrillI18nLimitsConfig,
        default_locale: &str,
    ) -> BridgeResult<()> {
        let validated = ValidatedI18nConfig::from_abi(cfg)?;
        self.generations.clear_and_release();
        let old_actor = self.state.with(|st| {
            st.active_gen = 0;
            st.config = validated;
            st.actor.take()
        });
        if let Some(actor) = old_actor {
            stop_catalog_actor(&self.env, actor);
        }
        let actor = open_catalog_actor(rt, validated.max_generations, validated.missing, default_locale)?;
        self.state.with(|st| {
            st.actor = Some(actor);
        });
        Ok(())
    }

    pub fn register(
        &self,
        rt: &MandrillRuntimeInner,
        locale: &str,
        key: &str,
        message: &str,
        default_locale: &str,
    ) -> BridgeResult<()> {
        let limits = self.state.with(|st| st.config.limits);
        let (culture, tmpl) = validate_entry(locale, key, message, limits)?;
        self.ensure_actor_if_region_available(rt, default_locale)?;
        let _ = self.publish_delta(vec![(culture, key.to_owned(), tmpl)], default_locale, false)?;
        Ok(())
    }

    pub fn stage(&self, locale: &str, key: &str, message: &str) -> BridgeResult<()> {
        let alloc = self.require_alloc()?;
        let limits = self.state.with(|st| st.config.limits);
        let (culture, tmpl) = validate_entry(locale, key, message, limits)?;
        self.staged.push_in(
            alloc,
            self.env.handle_capacity(),
            (culture, key.to_owned(), tmpl),
            "i18n staged entries regional capacity refused",
        )
    }

    pub fn publish(
        &self,
        rt: &MandrillRuntimeInner,
        default_locale: &str,
    ) -> BridgeResult<u64> {
        self.ensure_actor_if_region_available(rt, default_locale)?;
        let mut drained = Vec::new();
        self.staged.drain_each(|entry| drained.push(entry));
        drained.reverse();
        self.publish_delta(drained, default_locale, false)
    }

    pub fn load_dir(
        &self,
        rt: &MandrillRuntimeInner,
        dir_path: &str,
        default_locale: &str,
    ) -> BridgeResult<(u64, usize)> {
        let (limits, max_res) = self
            .state
            .with(|st| (st.config.limits, st.config.max_resources));
        let entries = load_dir_entries(rt, dir_path, limits, max_res)?;
        let count = entries.len();
        self.ensure_actor_if_region_available(rt, default_locale)?;
        let gen_id = self.publish_delta(entries, default_locale, false)?;
        self.state.with(|st| {
            st.last_dir = Some(PathBuf::from(dir_path));
        });
        Ok((gen_id, count))
    }

    pub fn reload(
        &self,
        rt: &MandrillRuntimeInner,
        default_locale: &str,
    ) -> BridgeResult<(u64, usize)> {
        let started = Instant::now();
        let (dir_opt, limits, max_res) = self.state.with(|st| {
            (
                st.last_dir.clone(),
                st.config.limits,
                st.config.max_resources,
            )
        });
        let Some(dir) = dir_opt else {
            return Err((MandrillStatus::NotFound, "no i18n directory loaded for reload"));
        };
        let dir_str = dir
            .to_str()
            .ok_or((MandrillStatus::InvalidArg, "non-UTF-8 stored i18n directory"))?;
        let entries = load_dir_entries(rt, dir_str, limits, max_res)?;
        let count = entries.len();
        self.ensure_actor_if_region_available(rt, default_locale)?;
        let gen_id = self.publish_delta(entries, default_locale, true)?;
        let dur_ms = started.elapsed().as_secs_f64() * 1000.0;
        let gen_i64 = i64::try_from(gen_id).unwrap_or(i64::MAX);
        let entries_i64 = i64::try_from(count).unwrap_or(i64::MAX);
        self.env.otel_emit_borrowed(
            LogLevel::Info,
            "effect_server_web::i18n",
            "web.i18n.catalog_reloaded",
            &[
                ("gen", SinkFieldValue::I64(gen_i64)),
                ("entries", SinkFieldValue::I64(entries_i64)),
                ("dur_ms", SinkFieldValue::F64(dur_ms)),
            ],
        );
        Ok((gen_id, count))
    }

    pub fn pin_request(
        &self,
        accept_language: &str,
        explicit_locale: &str,
        default_locale: &str,
    ) -> BridgeResult<(u64, String)> {
        let gen_id = self.state.with(|st| st.active_gen);
        let catalog = self.generations.get_with(&gen_id, Arc::clone);
        if let Some(cat) = &catalog
            && let Some(pinned) = &cat.pinned
        {
            let verified = pinned
                .try_clone()
                .map_err(|e| (map_memory_status(e), "pinned i18n generation unavailable"))?;
            if verified.generation == 0 && gen_id > 0 {
                return Err((
                    MandrillStatus::InternalDefect,
                    "pinned i18n generation mismatch",
                ));
            }
        }
        let resolved = if explicit_locale.trim().is_empty() {
            catalog.map_or_else(
                || default_locale.to_owned(),
                |cat| negotiate_from_pairs(accept_language, &cat.supported_pairs, default_locale),
            )
        } else {
            CultureId::parse_flexible(explicit_locale)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid explicit locale"))?
                .canonical_bcp47()
        };
        Ok((gen_id, resolved))
    }

    pub fn translate_args(
        &self,
        gen_id: u64,
        locale_or_accept: &str,
        key: &str,
        args: &[(&str, &str)],
        default_locale: &str,
    ) -> BridgeResult<(String, String)> {
        let target = if gen_id == 0 {
            self.state.with(|st| st.active_gen)
        } else {
            gen_id
        };
        let catalog = self.generations.get_with(&target, Arc::clone);
        let Some(cat) = catalog else {
            return Err((MandrillStatus::NotFound, "i18n catalog generation not found"));
        };
        let negotiated = negotiate_from_pairs(locale_or_accept, &cat.supported_pairs, default_locale);
        let requested_culture = CultureId::parse_flexible(&negotiated)
            .map_err(|_| (MandrillStatus::InternalDefect, "invalid negotiated culture"))?;
        let chain = if cat.cultures.contains(&requested_culture) {
            cat.cultures
                .precedence(&requested_culture)
                .map_err(|e| map_i18n_err(&e))?
        } else {
            cat.cultures
                .precedence(cat.cultures.fallback())
                .map_err(|e| map_i18n_err(&e))?
        };
        for candidate in &chain {
            if let Some(tmpl) = cat.templates.get(candidate).and_then(|m| m.get(key)) {
                let owned = OwnedArgs(
                    args.iter()
                        .map(|&(k, v)| (k.to_owned(), v.to_owned()))
                        .collect(),
                );
                let rendered = tmpl
                    .render(&owned, candidate, cat.limits.message_bytes.get())
                    .map_err(|e| map_i18n_err(&e))?;
                return Ok((candidate.canonical_bcp47(), rendered));
            }
        }
        let culture_str = requested_culture.canonical_bcp47();
        let fallback_str = cat.cultures.fallback().canonical_bcp47();
        self.env.otel_emit_borrowed(
            LogLevel::Warn,
            "effect_server_web::i18n",
            "web.i18n.missing_key",
            &[
                ("culture", SinkFieldValue::Str(culture_str.as_str())),
                ("key", SinkFieldValue::Str(key)),
                ("fallback", SinkFieldValue::Str(fallback_str.as_str())),
            ],
        );
        OtelTelemetryFrames::record_counter(
            &self.env,
            "web_i18n_missing_keys_total",
            1,
            &[("culture", &culture_str)],
        );
        match cat.missing {
            MissingMessage::Fail => Err((MandrillStatus::NotFound, "i18n key not found")),
            MissingMessage::Key => {
                if key.len() > cat.limits.message_bytes.get() {
                    return Err((
                        MandrillStatus::InvalidArg,
                        "missing i18n key exceeds message_bytes",
                    ));
                }
                Ok((culture_str, key.to_owned()))
            }
        }
    }

    pub fn negotiate_for_headers(
        &self,
        accept_language: &str,
        default_locale: &str,
    ) -> String {
        let active = self.state.with(|st| st.active_gen);
        self.generations.get_with(&active, |cat| {
            negotiate_from_pairs(accept_language, &cat.supported_pairs, default_locale)
        })
        .unwrap_or_else(|| default_locale.to_owned())
    }

    /// Initialize a scoped `LocalePreferences` worker backed strictly by `REGION_WEB`.
    pub fn init_preferences(
        &self,
        rt: &MandrillRuntimeInner,
        buffered: u32,
        maximum_offers: u32,
        offer_deadline_ms: u64,
    ) -> BridgeResult<()> {
        let alloc = self.require_alloc()?;
        if rt.memory.allocator(REGION_WEB).is_err() {
            return Err((MandrillStatus::SubsystemDisabled, "REGION_WEB is disabled"));
        }
        let buffered_nz = usize::try_from(buffered)
            .ok()
            .and_then(NonZeroUsize::new)
            .ok_or((MandrillStatus::InvalidConfig, "preferences buffered must be > 0"))?;
        let offers_nz = usize::try_from(maximum_offers)
            .ok()
            .and_then(NonZeroUsize::new)
            .ok_or((MandrillStatus::InvalidConfig, "preferences maximum_offers must be > 0"))?;
        let policy = PreferencePolicy {
            buffered: buffered_nz,
            maximum_offers: offers_nz,
            offer_deadline: Duration::from_millis(offer_deadline_ms),
            shutdown: PreferenceShutdown::DiscardPending,
        }
        .validate()
        .map_err(|e| map_i18n_err(&e))?;
        let old = self.prefs_actor.with(Option::take);
        if let Some(prev) = old {
            stop_preferences_actor(&self.env, prev);
        }
        self.persisted_prefs.clear_and_release();
        let writer_alloc = alloc
            .try_clone()
            .map_err(|e| (map_memory_status(e), "preferences allocator clone refused"))?;
        let actor = open_preferences_actor(
            rt,
            policy,
            Arc::clone(&self.persisted_prefs),
            writer_alloc,
            self.env.handle_capacity(),
        )?;
        self.prefs_actor.with(|slot| {
            *slot = Some(actor);
        });
        Ok(())
    }

    /// Submit one immutable locale preference job through `LocalePreferences::submit`.
    pub fn submit_preference(&self, user: &str, locale: &str) -> BridgeResult<bool> {
        if user.trim().is_empty() {
            return Err((MandrillStatus::InvalidArg, "preference user must not be empty"));
        }
        let culture = CultureId::parse_flexible(locale)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid preference locale"))?;
        let handle = self.prefs_actor.with(|slot| {
            slot.as_ref().map(|a| {
                (
                    a.prefs.try_clone(),
                    a.submit_storage.try_clone(),
                    a.submit_execution.try_clone(),
                    a.run_frames.try_clone(),
                )
            })
        });
        let Some((prefs_res, storage_res, exec_res, frames_res)) = handle else {
            return Err((MandrillStatus::NotFound, "locale preferences not initialized"));
        };
        let prefs = prefs_res.map_err(|e| (map_memory_status(e), "preferences clone refused"))?;
        let storage =
            storage_res.map_err(|e| (map_memory_status(e), "preferences storage refused"))?;
        let exec = exec_res.map_err(|e| (map_memory_status(e), "preferences execution refused"))?;
        let frames = frames_res.map_err(|e| (map_memory_status(e), "preferences frames refused"))?;
        let eff = prefs.submit(&storage, &exec, Arc::new(user.to_owned()), culture);
        match self.env.block_on_with_frames(&eff, frames) {
            Exit::Success(PreferenceSubmission::Accepted) => Ok(true),
            Exit::Success(PreferenceSubmission::Busy) => Ok(false),
            Exit::Fail(err) => Err(map_preference_err(&err)),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, "locale preference submit cancelled")),
            Exit::Die(_) | Exit::FinalizationFailed(_) => {
                Err((MandrillStatus::InternalDefect, "locale preference submit defect"))
            }
        }
    }

    /// Read protected last persisted job and retained writer failure via `LocalePreferences::status`.
    pub fn preference_status(&self) -> BridgeResult<LocalePreferenceStatus> {
        let prefs_opt = self
            .prefs_actor
            .with(|slot| slot.as_ref().map(|a| a.prefs.try_clone()));
        let Some(prefs_res) = prefs_opt else {
            return Err((MandrillStatus::NotFound, "locale preferences not initialized"));
        };
        let prefs = prefs_res.map_err(|e| (map_memory_status(e), "preferences clone refused"))?;
        let status = prefs
            .status()
            .map_err(|e| (map_memory_status(e), "preferences status read refused"))?;
        let (has_persisted, user, locale) = status.persisted.map_or_else(
            || (false, String::new(), String::new()),
            |job| (true, (*job.user).clone(), job.culture.canonical_bcp47()),
        );
        Ok(LocalePreferenceStatus {
            has_persisted,
            has_failure: status.failure.is_some(),
            user,
            locale,
        })
    }

    /// Resolve effective UI and formatting cultures with explicit precedence:
    /// explicit override > persisted user `LocalePreferences` > negotiated `Accept-Language` > default.
    pub fn resolve_cultures(&self, req: &CultureResolveRequest<'_>) -> BridgeResult<(String, String)> {
        let user_pref = self.lookup_user_preference(req.user);
        let ui = if !req.explicit_ui.trim().is_empty() {
            CultureId::parse_flexible(req.explicit_ui)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid explicit UI locale"))?
                .canonical_bcp47()
        } else if let Some(pref) = &user_pref {
            pref.canonical_bcp47()
        } else {
            let negotiated = self.negotiate_for_headers(req.accept_language, req.default_locale);
            CultureId::parse_flexible(&negotiated)
                .map_err(|_| (MandrillStatus::InvalidConfig, "invalid negotiated UI locale"))?
                .canonical_bcp47()
        };
        let formatting = if !req.explicit_fmt.trim().is_empty() {
            CultureId::parse_flexible(req.explicit_fmt)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid explicit formatting locale"))?
                .canonical_bcp47()
        } else if let Some(pref) = &user_pref {
            pref.canonical_bcp47()
        } else {
            ui.clone()
        };
        Ok((ui, formatting))
    }

    fn lookup_user_preference(&self, user: &str) -> Option<CultureId> {
        let trimmed = user.trim();
        if trimmed.is_empty() {
            return None;
        }
        if let Some(found) = self
            .persisted_prefs
            .get_with(&trimmed.to_owned(), Clone::clone)
        {
            return Some(found);
        }
        let prefs = self
            .prefs_actor
            .with(|slot| slot.as_ref().and_then(|a| a.prefs.try_clone().ok()))?;
        let status = prefs.status().ok()?;
        status
            .persisted
            .filter(|job| job.user.as_str() == trimmed)
            .map(|job| job.culture)
    }

    pub fn shutdown(&self) {
        let prefs = self.prefs_actor.with(Option::take);
        if let Some(actor) = prefs {
            stop_preferences_actor(&self.env, actor);
        }
        self.persisted_prefs.clear_and_release();
        self.generations.clear_and_release();
        self.staged.clear_and_release();
        let actor = self.state.with(|st| {
            st.active_gen = 0;
            st.actor.take()
        });
        if let Some(actor) = actor {
            stop_catalog_actor(&self.env, actor);
        }
    }

    fn ensure_actor_if_region_available(
        &self,
        rt: &MandrillRuntimeInner,
        default_locale: &str,
    ) -> BridgeResult<()> {
        let (has_actor, max_gen, missing) = self
            .state
            .with(|st| (st.actor.is_some(), st.config.max_generations, st.config.missing));
        if has_actor || rt.memory.allocator(REGION_WEB).is_err() {
            return Ok(());
        }
        let actor = open_catalog_actor(rt, max_gen, missing, default_locale)?;
        self.state.with(|st| {
            if st.actor.is_none() {
                st.actor = Some(actor);
            }
        });
        Ok(())
    }

    fn publish_delta(
        &self,
        entries: Vec<(CultureId, String, Template)>,
        default_locale: &str,
        replace_all: bool,
    ) -> BridgeResult<u64> {
        let alloc = self.require_alloc()?;
        let (limits, missing, max_keep, prev_gen) = self.state.with(|st| {
            (
                st.config.limits,
                st.config.missing,
                st.config.max_generations.get(),
                st.active_gen,
            )
        });
        let mut templates = if replace_all {
            BTreeMap::new()
        } else {
            self.generations
                .get_with(&prev_gen, |g| g.templates.clone())
                .unwrap_or_default()
        };
        for (culture, key, tmpl) in entries {
            let _ = templates.entry(culture).or_default().insert(key, tmpl);
        }
        let (cultures, supported_pairs) = build_culture_set(&templates, default_locale)?;
        let next_gen = prev_gen.saturating_add(1);
        let pinned = self.advance_and_pin_actor(next_gen)?;
        let published = Arc::new(PublishedCatalog {
            cultures,
            supported_pairs,
            templates,
            limits,
            missing,
            pinned,
        });
        let cap = self.env.handle_capacity();
        if self.generations.len() >= cap {
            let oldest = self.generations.with_entries(|es| {
                es.iter()
                    .filter(|(id, _)| *id != prev_gen)
                    .map(|(id, _)| *id)
                    .min()
            });
            if let Some(id) = oldest {
                let _ = self.generations.remove(&id);
            }
        }
        let _ = self.generations.insert_in(
            alloc,
            cap,
            next_gen,
            published,
            "i18n generations regional map refused",
        )?;
        self.state.with(|st| {
            st.active_gen = next_gen;
        });
        while self.generations.len() > max_keep {
            let oldest = self.generations.with_entries(|es| {
                es.iter()
                    .filter(|(id, _)| *id != next_gen)
                    .map(|(id, _)| *id)
                    .min()
            });
            if let Some(id) = oldest {
                let _ = self.generations.remove(&id);
            } else {
                break;
            }
        }
        Ok(next_gen)
    }

    fn advance_and_pin_actor(
        &self,
        next_gen: u64,
    ) -> BridgeResult<Option<PinnedCatalog<MandrillCatalogFamily>>> {
        let handle = self.state.with(|st| {
            st.actor.as_ref().map(|a| {
                (
                    a.runtime.try_clone(),
                    Arc::clone(&a.version),
                    a.run_frames.try_clone(),
                    a.startup.try_clone(),
                )
            })
        });
        let Some((rt_res, ver, frames_res, startup_res)) = handle else {
            return Ok(None);
        };
        let catalog = rt_res.map_err(|e| (map_memory_status(e), "i18n catalog clone refused"))?;
        let catalog_pin = catalog
            .try_clone()
            .map_err(|e| (map_memory_status(e), "i18n catalog pin clone refused"))?;
        let frames = frames_res.map_err(|e| (map_memory_status(e), "i18n frames clone refused"))?;
        let startup =
            startup_res.map_err(|e| (map_memory_status(e), "i18n startup clone refused"))?;
        let fail_storage = startup
            .try_clone()
            .map_err(|e| (map_memory_status(e), "i18n fail storage clone refused"))?;
        ver.store(next_gen, Ordering::Release);
        let req_cancel = Cancellation::try_new()
            .map_err(|e| (map_memory_status(e), "i18n request cancel failed"))?;
        let req = Request::from_native(http::Request::new(Body::empty()), req_cancel)
            .map_err(|_| (MandrillStatus::InternalDefect, "i18n pin request failed"))?;
        let req_slot = MetadataLock::new(Some(req));
        let reload_and_pin = effect! {
            bind;
            storage: &startup,
            program: localization! { reload; catalog: catalog, },
            body: move |()| {
                let Some(req) = req_slot.with(Option::take) else {
                    return effect_from_result! {
                        once;
                        storage: &fail_storage,
                        result: Err(LocalizationError::Admission),
                    };
                };
                catalog_pin.for_request(req)
            },
        };
        let pinned = match self.env.block_on_with_frames(&reload_and_pin, frames) {
            Exit::Success(p) => p,
            Exit::Fail(e) => return Err(map_i18n_err(&e)),
            Exit::Interrupted => return Err((MandrillStatus::Cancelled, "i18n reload/pin cancelled")),
            Exit::Die(_) | Exit::FinalizationFailed(_) => {
                return Err((MandrillStatus::InternalDefect, "i18n reload/pin defect"));
            }
        };
        let bound = message_arguments! {
            message: Message::<GenerationMetaContract>::new(),
            field("gen", next_gen);
        }
        .map_err(|e| map_i18n_err(&e))?;
        let _ = pinned.text(&bound).map_err(|e| map_i18n_err(&e))?;
        Ok(Some(pinned))
    }
}

fn validate_entry(
    locale: &str,
    key: &str,
    message: &str,
    limits: CatalogLimits,
) -> BridgeResult<(CultureId, Template)> {
    if key.trim().is_empty() {
        return Err((MandrillStatus::InvalidArg, "empty i18n key"));
    }
    if key.len() > limits.key_bytes.get() {
        return Err((MandrillStatus::InvalidArg, "i18n key exceeds key_bytes limit"));
    }
    if message.len() > limits.value_bytes.get() {
        return Err((
            MandrillStatus::InvalidArg,
            "i18n message exceeds value_bytes limit",
        ));
    }
    let culture = CultureId::parse_flexible(locale)
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid i18n locale"))?;
    let tmpl = Template::parse_dynamic(message)
        .map_err(|_| (MandrillStatus::InvalidArg, "invalid i18n template"))?;
    Ok((culture, tmpl))
}

fn build_culture_set(
    templates: &BTreeMap<CultureId, BTreeMap<String, Template>>,
    default_locale: &str,
) -> BridgeResult<(CultureSet, Vec<(String, String)>)> {
    let fallback = CultureId::parse_flexible(default_locale)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid default_locale"))?;
    let mut supported_set: BTreeSet<CultureId> = templates.keys().cloned().collect();
    let _ = supported_set.insert(fallback.clone());
    let supported: Vec<CultureId> = supported_set.iter().cloned().collect();
    let mut parents = Vec::new();
    for culture in &supported {
        let mut prefix = culture.as_str();
        while let Some((head, _)) = prefix.rsplit_once('-') {
            if let Ok(parent) = CultureId::new(head)
                && supported_set.contains(&parent)
            {
                parents.push((culture.clone(), parent));
                break;
            }
            prefix = head;
        }
    }
    let set = CultureSet::new(supported, parents, fallback.clone()).map_err(|e| map_i18n_err(&e))?;
    let mut pairs: Vec<(String, String)> = supported_set
        .iter()
        .map(|c| (c.as_str().to_owned(), c.canonical_bcp47()))
        .collect();
    let def_lower = fallback.as_str();
    pairs.sort_by(|(la, _), (lb, _)| {
        let a_is_def = la == def_lower;
        let b_is_def = lb == def_lower;
        b_is_def.cmp(&a_is_def).then_with(|| la.cmp(lb))
    });
    Ok((set, pairs))
}

fn negotiate_from_pairs(accept: &str, pairs: &[(String, String)], default_locale: &str) -> String {
    let borrowed: Vec<(&str, &str)> = pairs
        .iter()
        .map(|(l, c)| (l.as_str(), c.as_str()))
        .collect();
    negotiate_accept_language(accept, &borrowed, default_locale)
}

fn load_dir_entries(
    rt: &MandrillRuntimeInner,
    dir_path: &str,
    limits: CatalogLimits,
    max_resources: NonZeroUsize,
) -> BridgeResult<Vec<(CultureId, String, Template)>> {
    let entries = fs::read_dir(dir_path)
        .map_err(|_| (MandrillStatus::NotFound, "i18n directory not readable"))?;
    let mut files: Vec<(CultureId, PathBuf)> = Vec::new();
    for item in entries {
        let entry = item.map_err(|_| (MandrillStatus::IoError, "i18n dir entry error"))?;
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) != Some("json") {
            continue;
        }
        let stem = path
            .file_stem()
            .and_then(|s| s.to_str())
            .ok_or((MandrillStatus::InvalidArg, "non-UTF-8 locale filename"))?;
        let culture = CultureId::parse_flexible(stem)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid locale filename"))?;
        files.push((culture, path));
    }
    if files.len() > max_resources.get() {
        return Err((
            MandrillStatus::InvalidConfig,
            "i18n resource file count exceeds max_resources",
        ));
    }
    let mut parsed = Vec::new();
    for (culture, path) in files {
        let raw = fs::read(&path)
            .map_err(|_| (MandrillStatus::IoError, "failed reading locale JSON"))?;
        if raw.len() > limits.bytes.get() {
            return Err((
                MandrillStatus::InvalidArg,
                "locale JSON exceeds max_resource_bytes",
            ));
        }
        let flat = parse_and_flatten_regional(&rt.memory, &raw, limits)?;
        for (k, msg) in flat {
            let tmpl = Template::parse_dynamic(&msg)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid i18n template"))?;
            parsed.push((culture.clone(), k, tmpl));
        }
    }
    Ok(parsed)
}

fn prepare_i18n_issues(
    memory: &PreparedMemory<'static>,
    parser_depth: usize,
    diag_bytes: usize,
) -> BridgeResult<PreparedIssueMemory> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "i18n JSON issue memory refused");
    let issues_cap = PreparedIssueMemoryCapacity {
        paths: PreparedJsonArrayCapacity {
            arrays: 1,
            elements: parser_depth,
        },
        children: PreparedJsonArrayCapacity {
            arrays: 0,
            elements: 0,
        },
        text: PreparedJsonArrayCapacity {
            arrays: parser_depth.saturating_add(1),
            elements: diag_bytes,
        },
        match_lists: 0,
        matches_per_list: 0,
        records: 1,
    };
    let demand = issues_cap.demand().map_err(map_mem)?;
    let path_frames = memory
        .frames(REGION_WEB, demand.paths.frames, demand.paths.frame_layout)
        .map_err(map_mem)?;
    let child_frames = memory
        .frames(REGION_WEB, demand.children.frames, demand.children.frame_layout)
        .map_err(map_mem)?;
    let text_frames = memory
        .frames(REGION_WEB, demand.text.frames, demand.text.frame_layout)
        .map_err(map_mem)?;
    effect::memory! {
        issues;
        memory: memory,
        region: REGION_WEB,
        capacity: issues_cap,
        path_frames: path_frames,
        child_frames: child_frames,
        text_frames: text_frames,
    }
    .map_err(map_mem)
}

fn parse_and_flatten_regional(
    memory: &PreparedMemory<'static>,
    raw: &[u8],
    limits: CatalogLimits,
) -> BridgeResult<Vec<(String, String)>> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "i18n JSON reader memory refused");
    if memory.allocator(REGION_WEB).is_err() {
        return Err((MandrillStatus::SubsystemDisabled, "REGION_WEB is disabled"));
    }
    let parser_depth = limits.depth.get().saturating_add(1);
    let nodes_bound = limits.keys.get().saturating_add(1).min(raw.len().saturating_add(2));
    let text_bytes = raw.len().max(64);
    let parser_cap = PreparedJsonParserCapacity {
        documents: 1,
        nodes_per_document: nodes_bound,
        text_bytes_per_document: text_bytes,
        depth_per_document: parser_depth,
    };
    let diag_bytes = PreparedJsonParserPool::diagnostic_text_bytes(
        NonZeroUsize::new(text_bytes).unwrap_or(NonZeroUsize::MIN),
    )
    .max(limits.key_bytes.get());
    let reader = PreparedJsonReaderPool::prepare(memory, REGION_WEB, parser_cap).map_err(map_mem)?;
    let issues = prepare_i18n_issues(memory, parser_depth, diag_bytes)?;
    let parse_limits = ParseLimits {
        bytes: limits.bytes,
        depth: NonZeroUsize::new(parser_depth).unwrap_or(NonZeroUsize::MIN),
        nodes: NonZeroUsize::new(nodes_bound).unwrap_or(NonZeroUsize::MIN),
        collection: limits.keys,
        issues: NonZeroUsize::MIN,
    };
    let doc = reader
        .read_bytes(raw, parse_limits, &issues)
        .map_err(|issue| map_schema_issue(&issue))?;
    let mut keys_used = 0_usize;
    let mut out = Vec::new();
    let root = doc.root();
    if root.kind() != Some(PreparedJsonKind::Object) {
        return Err((MandrillStatus::InvalidArg, "locale JSON root must be object"));
    }
    walk_regional_json(root, "", 0, &mut keys_used, limits, &mut out)?;
    Ok(out)
}

fn walk_regional_json(
    node: PreparedJsonValue<'_>,
    prefix: &str,
    depth: usize,
    keys_used: &mut usize,
    limits: CatalogLimits,
    out: &mut Vec<(String, String)>,
) -> BridgeResult<()> {
    if depth > limits.depth.get() {
        return Err((MandrillStatus::InvalidArg, "i18n JSON exceeds max_depth"));
    }
    match node.kind() {
        Some(PreparedJsonKind::String) => {
            let text = node
                .as_str()
                .ok_or((MandrillStatus::InvalidArg, "invalid i18n string leaf"))?;
            if prefix.trim().is_empty() {
                return Err((MandrillStatus::InvalidArg, "empty i18n key"));
            }
            if prefix.len() > limits.key_bytes.get() || text.len() > limits.value_bytes.get() {
                return Err((
                    MandrillStatus::InvalidArg,
                    "i18n entry exceeds key_bytes or value_bytes limit",
                ));
            }
            out.push((prefix.to_owned(), text.to_owned()));
            Ok(())
        }
        Some(PreparedJsonKind::Object) => {
            let mut seen = BTreeSet::new();
            let mut child = node.first_child();
            while let Some(member) = child {
                let name = member
                    .property_name()
                    .ok_or((MandrillStatus::InvalidArg, "missing i18n object key"))?;
                if name.is_empty()
                    || name.contains(['.', '[', ']', '\\'])
                    || !seen.insert(name)
                {
                    return Err((
                        MandrillStatus::InvalidArg,
                        "duplicate or ambiguous i18n JSON key",
                    ));
                }
                *keys_used = keys_used.saturating_add(1);
                if *keys_used > limits.keys.get() {
                    return Err((MandrillStatus::InvalidArg, "i18n JSON exceeds max_keys"));
                }
                let next_prefix = if prefix.is_empty() {
                    name.to_owned()
                } else {
                    let cap = prefix.len().saturating_add(name.len()).saturating_add(1);
                    let mut buf = String::with_capacity(cap);
                    let _ = memory_write! {
                        into: buf,
                        format: format_args!("{prefix}.{name}"),
                    };
                    buf
                };
                if next_prefix.len() > limits.key_bytes.get() {
                    return Err((MandrillStatus::InvalidArg, "i18n key exceeds key_bytes"));
                }
                walk_regional_json(
                    member,
                    &next_prefix,
                    depth.saturating_add(1),
                    keys_used,
                    limits,
                    out,
                )?;
                child = member.next_sibling();
            }
            Ok(())
        }
        Some(
            PreparedJsonKind::Array
            | PreparedJsonKind::Null
            | PreparedJsonKind::Bool(_)
            | PreparedJsonKind::Number,
        )
        | None => Err((MandrillStatus::InvalidArg, "i18n JSON leaf must be string")),
    }
}

struct I18nScopeStorage {
    loc_mem: LocalizationRuntimeMemory<MandrillCatalogFamily>,
    startup: EffectConstruction<MandrillRuntimeEnv, LocalizationError>,
    execution: PreparedScopedExecution<LocalizationError>,
    run_frames: RunFrames,
}

fn prepare_i18n_scope(
    memory: &PreparedMemory<'static>,
    gen_slots: usize,
) -> BridgeResult<I18nScopeStorage> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "i18n REGION_WEB preparation refused");
    let base_layout = Layout::from_size_align(8192, 64)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid i18n frame layout"))?;
    let layout = layout_envelope(&[base_layout]).map_err(map_mem)?;
    let recipes = memory.frames(REGION_WEB, 64, layout).map_err(map_mem)?;
    let run_frames = RunFrames::new(
        memory.frames(REGION_WEB, 96, layout).map_err(map_mem)?,
        memory.frames(REGION_WEB, 64, layout).map_err(map_mem)?,
    )
    .and_then(|rf| rf.with_cancellation(memory, REGION_WEB, 24, 8))
    .map_err(map_mem)?;
    let cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<LocalizationError>::prepare(memory, REGION_WEB, 16, 8)
            .map_err(map_mem)?,
        memory
            .frames(
                REGION_WEB,
                16,
                PreparedCleanupPool::<LocalizationError>::frame_layout(),
            )
            .map_err(map_mem)?,
    );
    let panics = PreparedPanicPool::prepare(memory, REGION_WEB, I18N_PANIC_CFG).map_err(map_mem)?;
    let pool = effect_scope! {
        prepare_pool;
        memory: memory,
        metadata: REGION_WEB,
        scopes: 4,
        limits: I18N_SCOPE_LIMITS,
        callbacks: memory.frames(REGION_WEB, 16, layout).map_err(map_mem)?,
        cleanup: cleanup,
        panic_diagnostics: panics,
    }
    .map_err(map_mem)?;
    let execution = effect_scope! {
        prepare_execution;
        scopes: &pool,
        frames: &run_frames,
    }
    .map_err(map_mem)?;
    let gates = SemaphoreMemory::prepare(memory, REGION_WEB, NonZeroUsize::MIN, 4, 2, &recipes)
        .map_err(|err| match err {
            effect::SemaphoreError::Memory(m) => map_mem(m),
            effect::SemaphoreError::InvalidInitialPermits
            | effect::SemaphoreError::RequestExceedsCapacity => {
                (MandrillStatus::InvalidConfig, "invalid i18n semaphore config")
            }
            effect::SemaphoreError::CapacityExceeded
            | effect::SemaphoreError::WaiterIdExhausted => {
                (MandrillStatus::NoSlot, "i18n semaphore capacity exhausted")
            }
            effect::SemaphoreError::Closed => (MandrillStatus::Closed, "i18n semaphore closed"),
            effect::SemaphoreError::PermitAccountingViolation
            | effect::SemaphoreError::PartitionKeyConsumed => {
                (MandrillStatus::InternalDefect, "i18n semaphore defect")
            }
        })?;
    let loc_mem = LocalizationRuntimeMemory::<MandrillCatalogFamily>::prepare(
        memory,
        REGION_WEB,
        1,
        gen_slots,
        &gates,
        &recipes,
        &execution,
    )
    .map_err(map_mem)?;
    let startup = effect! {
        construction;
        pool: &recipes,
        on_capacity: LocalizationError::Memory,
    }
    .map_err(map_mem)?;
    Ok(I18nScopeStorage {
        loc_mem,
        startup,
        execution,
        run_frames,
    })
}

fn open_catalog_actor(
    rt: &MandrillRuntimeInner,
    max_generations: NonZeroUsize,
    missing: MissingMessage,
    default_locale: &str,
) -> BridgeResult<LiveCatalogActor> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "i18n REGION_WEB preparation refused");
    if rt.memory.allocator(REGION_WEB).is_err() {
        return Err((MandrillStatus::SubsystemDisabled, "REGION_WEB is disabled"));
    }
    let sentinel_limits = CatalogLimits {
        bytes: NonZeroUsize::MIN.saturating_add(255),
        depth: NonZeroUsize::MIN.saturating_add(3),
        keys: NonZeroUsize::MIN.saturating_add(3),
        key_bytes: NonZeroUsize::MIN.saturating_add(63),
        value_bytes: NonZeroUsize::MIN.saturating_add(127),
        message_bytes: NonZeroUsize::MIN.saturating_add(127),
    };
    let gen_slots = max_generations.saturating_add(2);
    let generations = PreparedCatalogGenerations::<MandrillCatalogFamily>::prepare(
        &rt.memory,
        REGION_WEB,
        gen_slots,
        sentinel_limits,
        NonZeroUsize::MIN,
    )
    .map_err(map_mem)?;
    let scope_storage = prepare_i18n_scope(&rt.memory, gen_slots.get())?;
    spawn_catalog_actor(
        &rt.env,
        CatalogActorBuildArgs {
            sentinel_limits,
            generations,
            loc_mem: scope_storage.loc_mem,
            startup: scope_storage.startup,
            execution: scope_storage.execution,
            run_frames: scope_storage.run_frames,
            missing,
            default_locale: default_locale.to_owned(),
        },
    )
}

fn build_sentinel_localization(
    sentinel_limits: CatalogLimits,
    generations: PreparedCatalogGenerations<MandrillCatalogFamily>,
    missing: MissingMessage,
    default_locale: &str,
    version: &Arc<AtomicU64>,
) -> BridgeResult<
    effect_server_web::localization::Localization<MandrillCatalogFamily, MandrillRuntimeEnv>,
> {
    let fallback = CultureId::parse_flexible(default_locale)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid default_locale"))?;
    let ver_load = Arc::clone(version);
    let resource = CatalogResource {
        identity: Arc::from("mandrill-meta"),
        culture: fallback.clone(),
        load: Arc::new(move || {
            let v = ver_load.load(Ordering::Acquire);
            effect_sync! {
                once;
                body: move || {
                    let mut buf = StackFmt::<96>::new();
                    let _ = memory_write! {
                        into: buf,
                        format: format_args!("{{\"_meta\":{{\"generation\":\"v{v}:{{gen}}\"}}}}"),
                    };
                    HttpBytes::copy_from_slice(buf.as_str().as_bytes())
                },
            }
        }),
    };
    let definition = CatalogDefinition::<MandrillCatalogFamily, MandrillRuntimeEnv>::new(
        "mandrill",
        sentinel_limits,
        vec![resource],
        vec![Contract::of::<GenerationMetaContract>()],
    )
    .map_err(|e| map_i18n_err(&e))?;
    let cultures = CultureSet::new(vec![fallback.clone()], Vec::new(), fallback.clone())
        .map_err(|e| map_i18n_err(&e))?;
    let selection = Arc::new(CatalogSelection {
        ui: fallback.clone(),
        formatting: fallback,
        vary: Arc::from([]),
    });
    localization! {
        catalogue: definition,
        cultures: cultures,
        select_by: move |_req: Request| {
            let selection = Arc::clone(&selection);
            effect_sync! { once; body: move || selection, }
        },
        missing: missing,
        generations: generations,
    }
    .map_err(|e| map_i18n_err(&e))
}

fn await_actor_ready<H: Send + 'static>(
    env: &Arc<MandrillRuntimeEnv>,
    ready: &Deferred<H, (MandrillStatus, &'static str)>,
) -> BridgeResult<H> {
    let sleep = env
        .prepared_clock
        .reserve_sleep(Duration::from_secs(3))
        .map_err(|err| (map_clock_err(&err), "i18n startup timeout sleep refused"))?;
    let ready_wait = ready.clone();
    let env_wait = Arc::clone(env);
    let eff: Effect<H, (MandrillStatus, &'static str), MandrillRuntimeEnv> = effect_try_future! {
        once;
        body: move |cancel| async move {
            let wait_cancel = cancel
                .try_clone()
                .map_err(|e| (map_memory_status(e), "i18n wait cancel clone failed"))?;
            let open_exit = await_with_prepared_timeout(
                env_wait.await_deferred(&ready_wait, wait_cancel),
                sleep,
                cancel,
            )
            .await
            .map_err(|st| {
                if st == MandrillStatus::Cancelled {
                    (MandrillStatus::Cancelled, "i18n actor interrupted")
                } else {
                    (MandrillStatus::Timeout, "timed out opening i18n catalog scope")
                }
            })?;
            match open_exit {
                Exit::Success(rt_handle) => Ok(rt_handle),
                Exit::Fail(err) => Err(err),
                Exit::Interrupted => Err((MandrillStatus::Cancelled, "i18n actor interrupted")),
                Exit::Die(_) | Exit::FinalizationFailed(_) => {
                    Err((MandrillStatus::InternalDefect, "i18n actor startup defect"))
                }
            }
        },
        on_error: core::convert::identity,
    };
    let exit = env
        .block_on_framed(&eff)
        .map_err(|e| (map_memory_status(e), "i18n startup frame reservation refused"))?;
    match exit {
        Exit::Success(rt_handle) => Ok(rt_handle),
        Exit::Fail(err) => Err(err),
        Exit::Interrupted => Err((MandrillStatus::Cancelled, "i18n actor interrupted")),
        Exit::Die(_) | Exit::FinalizationFailed(_) => {
            Err((MandrillStatus::InternalDefect, "i18n actor startup defect"))
        }
    }
}

struct ActorGuardSpec<E> {
    label: &'static str,
    early_msg: &'static str,
    cancel_msg: &'static str,
    defect_msg: &'static str,
    map_err: fn(&E) -> (MandrillStatus, &'static str),
}

fn spawn_i18n_actor_task<E, H>(
    env: &Arc<MandrillRuntimeEnv>,
    lifecycle: Effect<(), E, MandrillRuntimeEnv>,
    actor_frames: RunFrames,
    ready: &Deferred<H, (MandrillStatus, &'static str)>,
    spec: &ActorGuardSpec<E>,
) -> TrackedTask
where
    E: Send + 'static,
    H: Send + 'static,
{
    let ActorGuardSpec {
        label,
        early_msg,
        cancel_msg,
        defect_msg,
        map_err,
    } = *spec;
    let ready_err = ready.clone();
    let (trace_hi, trace_lo, span_id) = crate::otel::call_trace_triplet();
    let inflight = crate::event_ring::InFlightGuard::begin_actor(
        Arc::clone(env),
        crate::event_ring::InFlightMeta {
            op_id: env.next_actor_op_id(),
            subsystem: "web",
            label,
            resource_id: 0,
            trace_id_hi: trace_hi,
            trace_id_lo: trace_lo,
            span_id,
        },
    );
    let env_task = Arc::clone(env);
    env.spawn_tracked_handle(async move {
        let _inflight = inflight;
        let exit = effect! {
            run_with_frames;
            program: lifecycle,
            environment: Arc::clone(&env_task),
            frames: actor_frames,
        }
        .await;
        let err = match exit {
            Exit::Success(()) => (MandrillStatus::Closed, early_msg),
            Exit::Fail(e) => map_err(&e),
            Exit::Interrupted => (MandrillStatus::Cancelled, cancel_msg),
            Exit::Die(d) => d
                .memory_error()
                .map_or((MandrillStatus::InternalDefect, defect_msg), |me| {
                    (map_memory_status(me), defect_msg)
                }),
            Exit::FinalizationFailed(_) => (MandrillStatus::InternalDefect, defect_msg),
        };
        let _ = env_task.complete_deferred_now(&ready_err, Exit::Fail(err));
    })
}

fn spawn_catalog_actor(
    env: &Arc<MandrillRuntimeEnv>,
    args: CatalogActorBuildArgs,
) -> BridgeResult<LiveCatalogActor> {
    let version = Arc::new(AtomicU64::new(0));
    let loc = build_sentinel_localization(
        args.sentinel_limits,
        args.generations,
        args.missing,
        &args.default_locale,
        &version,
    )?;
    let ready = Deferred::<
        CatalogRuntime<MandrillCatalogFamily, MandrillRuntimeEnv>,
        (MandrillStatus, &'static str),
    >::new();
    let close_signal = Cancellation::try_new()
        .map_err(|e| (map_memory_status(e), "i18n close cancellation failed"))?;
    let outer_storage = args
        .startup
        .try_clone()
        .map_err(|e| (map_memory_status(e), "i18n startup clone failed"))?;
    let actor_startup = args
        .startup
        .try_clone()
        .map_err(|e| (map_memory_status(e), "i18n actor startup clone failed"))?;
    let actor_frames = args
        .run_frames
        .try_clone()
        .map_err(|e| (map_memory_status(e), "i18n run_frames clone failed"))?;
    let lifecycle = build_catalog_lifecycle(
        loc,
        args.loc_mem,
        args.startup,
        &outer_storage,
        &args.execution,
        ready.clone(),
        close_signal
            .try_clone()
            .map_err(|e| (map_memory_status(e), "i18n close signal clone failed"))?,
    );
    let join_handle = spawn_i18n_actor_task(
        env,
        lifecycle,
        actor_frames,
        &ready,
        &ActorGuardSpec {
            label: "i18n_catalog_actor",
            early_msg: "i18n catalog actor closed early",
            cancel_msg: "i18n catalog actor interrupted",
            defect_msg: "i18n catalog actor defect",
            map_err: map_i18n_err,
        },
    );
    let runtime = match await_actor_ready(env, &ready) {
        Ok(rt_handle) => rt_handle,
        Err(err) => {
            let _ = close_signal.request();
            let timeout = Duration::from_millis(u64::from(env.policy.teardown_drain_timeout_ms));
            env.join_task_sync(&join_handle, timeout);
            return Err(err);
        }
    };
    Ok(LiveCatalogActor {
        runtime,
        version,
        close_signal,
        join_handle: Some(join_handle),
        run_frames: args.run_frames,
        startup: actor_startup,
    })
}

struct CatalogActorBuildArgs {
    sentinel_limits: CatalogLimits,
    generations: PreparedCatalogGenerations<MandrillCatalogFamily>,
    loc_mem: LocalizationRuntimeMemory<MandrillCatalogFamily>,
    startup: EffectConstruction<MandrillRuntimeEnv, LocalizationError>,
    execution: PreparedScopedExecution<LocalizationError>,
    run_frames: RunFrames,
    missing: MissingMessage,
    default_locale: String,
}

fn build_catalog_lifecycle(
    loc: effect_server_web::localization::Localization<MandrillCatalogFamily, MandrillRuntimeEnv>,
    loc_mem: LocalizationRuntimeMemory<MandrillCatalogFamily>,
    startup: EffectConstruction<MandrillRuntimeEnv, LocalizationError>,
    outer_storage: &EffectConstruction<MandrillRuntimeEnv, LocalizationError>,
    execution: &PreparedScopedExecution<LocalizationError>,
    ready: Deferred<
        CatalogRuntime<MandrillCatalogFamily, MandrillRuntimeEnv>,
        (MandrillStatus, &'static str),
    >,
    close_signal: Cancellation,
) -> Effect<(), LocalizationError, MandrillRuntimeEnv> {
    let slot = MetadataLock::new(Some((loc, loc_mem, startup)));
    let body_storage = outer_storage.try_clone().ok();
    effect_scope! {
        storage: outer_storage,
        execution: execution,
        body: move |scope| {
            let ready = ready.clone();
            let close_signal = close_signal.try_clone().ok();
            let Some((loc, loc_mem, startup)) = slot.with(Option::take) else {
                return body_storage.as_ref().map_or_else(
                    || effect_from_result! { once; result: Err(LocalizationError::Admission), },
                    |st| effect_from_result! {
                        once;
                        storage: st,
                        result: Err(LocalizationError::Admission),
                    },
                );
            };
            let bind_storage = match startup.try_clone() {
                Ok(st) => st,
                Err(e) => {
                    return effect_from_result! {
                        once;
                        storage: &startup,
                        result: Err(LocalizationError::Memory(e)),
                    };
                }
            };
            effect! {
                bind;
                storage: &bind_storage,
                program: loc.scoped(scope, core::convert::identity, &loc_mem, &startup),
                body: move |runtime| {
                    let ready = ready.clone();
                    let close_signal = close_signal.as_ref().and_then(|c| c.try_clone().ok());
                    let cloned = runtime.try_clone();
                    effect_future! {
                        exit_with_context;
                        body: move |env: Arc<MandrillRuntimeEnv>, _ctx| {
                            let ready = ready.clone();
                            let close_signal = close_signal.as_ref().and_then(|c| c.try_clone().ok());
                            let cloned = cloned.as_ref().map_err(|e| *e).and_then(CatalogRuntime::try_clone);
                            async move {
                                match cloned {
                                    Ok(h) => {
                                        let _ = env.complete_deferred_now(&ready, Exit::Success(h));
                                        if let Some(cancel) = close_signal {
                                            let _ = cancel.cancelled().await;
                                        }
                                        Exit::Success(())
                                    }
                                    Err(e) => {
                                        let _ = env.complete_deferred_now(
                                            &ready,
                                            Exit::Fail((map_memory_status(e), "i18n runtime clone failed")),
                                        );
                                        Exit::Fail(LocalizationError::Memory(e))
                                    }
                                }
                            }
                        },
                    }
                },
            }
        },
    }
}

fn stop_catalog_actor(env: &Arc<MandrillRuntimeEnv>, mut actor: LiveCatalogActor) {
    let _ = actor.close_signal.request();
    if let Some(join) = actor.join_handle.take() {
        let timeout = Duration::from_millis(u64::from(env.policy.teardown_drain_timeout_ms));
        env.join_task_sync(&join, timeout);
    }
    drop(actor);
}

const fn map_preference_err(err: &PreferenceError<MandrillStatus>) -> (MandrillStatus, &'static str) {
    match err {
        PreferenceError::Writer(_) => (MandrillStatus::IoError, "locale preference writer failed"),
        PreferenceError::Queue(QueueError::Shutdown) => {
            (MandrillStatus::Closed, "locale preference queue shut down")
        }
        PreferenceError::TimedOut => (MandrillStatus::Timeout, "locale preference offer timed out"),
        PreferenceError::Admission(effect::AdmissionError::Full) => {
            (MandrillStatus::NoSlot, "locale preference admission full")
        }
        PreferenceError::Admission(effect::AdmissionError::Closed) => {
            (MandrillStatus::Closed, "locale preference admission closed")
        }
        PreferenceError::Admission(effect::AdmissionError::Overflow) => {
            (MandrillStatus::InternalDefect, "locale preference admission overflow")
        }
        PreferenceError::Definition(e) => map_i18n_err(e),
        PreferenceError::Memory(m) => (map_memory_status(*m), "locale preference memory refused"),
    }
}

struct PrefScopeStorage {
    prepared: PreparedLocalePreferences<String, MandrillStatus>,
    storage: EffectConstruction<MandrillRuntimeEnv, PreferenceError<MandrillStatus>>,
    execution: PreparedScopedExecution<PreferenceError<MandrillStatus>>,
    run_frames: RunFrames,
}

fn prepare_preferences_scope(
    memory: &PreparedMemory<'static>,
    policy: PreferencePolicy,
) -> BridgeResult<PrefScopeStorage> {
    type PrefErr = PreferenceError<MandrillStatus>;
    let map_mem = |e: MemoryError| (map_memory_status(e), "locale preferences REGION_WEB refused");
    let base_layout = Layout::from_size_align(6144, 64)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid preferences frame layout"))?;
    let layout = layout_envelope(&[base_layout, TokioClock::sleep_frame_layout()]).map_err(map_mem)?;
    let recipes = memory.frames(REGION_WEB, 48, layout).map_err(map_mem)?;
    let run_frames = RunFrames::new(
        memory.frames(REGION_WEB, 96, layout).map_err(map_mem)?,
        memory.frames(REGION_WEB, 32, layout).map_err(map_mem)?,
    )
    .and_then(|rf| rf.with_cancellation(memory, REGION_WEB, 24, 8))
    .and_then(|rf| {
        rf.with_child_cancellation_groups(
            memory,
            REGION_WEB,
            24,
            8,
            NonZeroUsize::MIN.saturating_add(7),
            NonZeroUsize::MIN.saturating_add(7),
        )
    })
    .map_err(map_mem)?;
    let queue_cleanup_slots = policy.maximum_offers.get().saturating_mul(2).saturating_add(16);
    let queue_cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<QueueError>::prepare(memory, REGION_WEB, queue_cleanup_slots, 8)
            .map_err(map_mem)?,
        memory
            .frames(
                REGION_WEB,
                queue_cleanup_slots,
                PreparedCleanupPool::<QueueError>::frame_layout(),
            )
            .map_err(map_mem)?,
    );
    let pref_cleanup = PreparedCleanupConfig::new(
        PreparedCleanupPool::<PrefErr>::prepare(memory, REGION_WEB, 16, 8).map_err(map_mem)?,
        memory
            .frames(REGION_WEB, 16, PreparedCleanupPool::<PrefErr>::frame_layout())
            .map_err(map_mem)?,
    );
    let pref_panic_cfg = PreparedPanicConfig {
        slots: policy
            .maximum_offers
            .get()
            .saturating_mul(6)
            .saturating_add(policy.buffered.get())
            .saturating_add(16),
        bytes_per_message: Bytes::new(128),
        overflow: PanicMessageOverflow::Utf8Prefix,
    };
    let panics = PreparedPanicPool::prepare(memory, REGION_WEB, pref_panic_cfg).map_err(map_mem)?;
    let prepared = PreparedLocalePreferences::<String, MandrillStatus>::prepare(
        memory,
        REGION_WEB,
        policy,
        NonZeroUsize::MIN,
        &queue_cleanup,
        &panics,
    )
    .map_err(map_mem)?;
    let pool = effect_scope! {
        prepare_pool;
        memory: memory,
        metadata: REGION_WEB,
        scopes: 8,
        limits: I18N_SCOPE_LIMITS,
        callbacks: memory.frames(REGION_WEB, 16, layout).map_err(map_mem)?,
        cleanup: pref_cleanup,
        panic_diagnostics: panics,
    }
    .map_err(map_mem)?;
    let execution = effect_scope! {
        prepare_execution;
        scopes: &pool,
        frames: &run_frames,
    }
    .map_err(map_mem)?;
    let storage = effect! {
        construction;
        pool: &recipes,
        on_capacity: PreferenceError::Memory,
    }
    .map_err(map_mem)?;
    Ok(PrefScopeStorage {
        prepared,
        storage,
        execution,
        run_frames,
    })
}

fn open_preferences_actor(
    rt: &MandrillRuntimeInner,
    policy: PreferencePolicy,
    persisted_prefs: Arc<RegionalMap<String, CultureId>>,
    writer_alloc: RegionAllocator<'static>,
    handle_cap: usize,
) -> BridgeResult<LivePreferencesActor> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "locale preferences clone refused");
    let bundle = prepare_preferences_scope(&rt.memory, policy)?;
    let submit_storage = bundle.storage.try_clone().map_err(map_mem)?;
    let submit_execution = bundle.execution.try_clone().map_err(map_mem)?;
    let actor_frames = bundle.run_frames.try_clone().map_err(map_mem)?;
    let ready = Deferred::<
        LocalePreferences<String, MandrillStatus>,
        (MandrillStatus, &'static str),
    >::new();
    let close_signal = Cancellation::try_new().map_err(map_mem)?;
    let lifecycle = build_preferences_lifecycle(
        PrefLifecycleInputs {
            prepared: bundle.prepared,
            storage: bundle.storage,
            persisted_prefs,
            writer_alloc,
            handle_cap,
        },
        &bundle.execution,
        ready.clone(),
        close_signal.try_clone().map_err(map_mem)?,
    );
    let join_handle = spawn_i18n_actor_task(
        &rt.env,
        lifecycle,
        actor_frames,
        &ready,
        &ActorGuardSpec {
            label: "i18n_preferences_actor",
            early_msg: "locale preferences actor exited early",
            cancel_msg: "locale preferences actor interrupted",
            defect_msg: "locale preferences actor defect",
            map_err: map_preference_err,
        },
    );
    let prefs = match await_actor_ready(&rt.env, &ready) {
        Ok(p) => p,
        Err(err) => {
            let _ = close_signal.request();
            let timeout = Duration::from_millis(u64::from(rt.env.policy.teardown_drain_timeout_ms));
            rt.env.join_task_sync(&join_handle, timeout);
            return Err(err);
        }
    };
    Ok(LivePreferencesActor {
        prefs,
        submit_storage,
        submit_execution,
        run_frames: bundle.run_frames,
        close_signal,
        join_handle: Some(join_handle),
    })
}

struct PrefLifecycleInputs {
    prepared: PreparedLocalePreferences<String, MandrillStatus>,
    storage: EffectConstruction<MandrillRuntimeEnv, PreferenceError<MandrillStatus>>,
    persisted_prefs: Arc<RegionalMap<String, CultureId>>,
    writer_alloc: RegionAllocator<'static>,
    handle_cap: usize,
}

fn hold_preferences_handle(
    prefs: &LocalePreferences<String, MandrillStatus>,
    ready: Deferred<LocalePreferences<String, MandrillStatus>, (MandrillStatus, &'static str)>,
    close_signal: Option<Cancellation>,
) -> Effect<(), PreferenceError<MandrillStatus>, MandrillRuntimeEnv> {
    let cloned = prefs.try_clone();
    effect_future! {
        exit_with_context;
        body: move |env: Arc<MandrillRuntimeEnv>, _ctx| {
            let ready = ready.clone();
            let close_signal = close_signal.as_ref().and_then(|c| c.try_clone().ok());
            let cloned = cloned
                .as_ref()
                .map_err(|e| *e)
                .and_then(LocalePreferences::try_clone);
            async move {
                match cloned {
                    Ok(h) => {
                        let _ = env.complete_deferred_now(&ready, Exit::Success(h));
                        if let Some(cancel) = close_signal {
                            let _ = cancel.cancelled().await;
                        }
                        Exit::Success(())
                    }
                    Err(e) => {
                        let _ = env.complete_deferred_now(
                            &ready,
                            Exit::Fail((
                                map_memory_status(e),
                                "locale preferences clone failed",
                            )),
                        );
                        Exit::Fail(PreferenceError::Memory(e))
                    }
                }
            }
        },
    }
}

fn build_preferences_lifecycle(
    args: PrefLifecycleInputs,
    execution: &PreparedScopedExecution<PreferenceError<MandrillStatus>>,
    ready: Deferred<LocalePreferences<String, MandrillStatus>, (MandrillStatus, &'static str)>,
    close_signal: Cancellation,
) -> Effect<(), PreferenceError<MandrillStatus>, MandrillRuntimeEnv> {
    let outer_storage = args.storage.try_clone();
    let inputs = MetadataLock::new(Some(args));
    let Ok(outer_storage) = outer_storage else {
        return effect_from_result! {
            once;
            result: Err(PreferenceError::Memory(MemoryError::NoSlot)),
        };
    };
    effect_scope! {
        storage: &outer_storage,
        execution: execution,
        body: move |scope| {
            let ready = ready.clone();
            let close_signal = close_signal.try_clone().ok();
            let Some(inp) = inputs.with(Option::take) else {
                return effect_from_result! {
                    once;
                    result: Err(PreferenceError::Memory(MemoryError::Busy)),
                };
            };
            let bind_storage = match inp.storage.try_clone() {
                Ok(s) => s,
                Err(e) => {
                    return effect_from_result! {
                        once;
                        storage: &inp.storage,
                        result: Err(PreferenceError::Memory(e)),
                    };
                }
            };
            let persisted = inp.persisted_prefs;
            let writer_alloc = inp.writer_alloc;
            let cap = inp.handle_cap;
            let writer = move |user: Arc<String>, culture: CultureId| {
                let persisted = Arc::clone(&persisted);
                let alloc_res = writer_alloc.try_clone();
                effect_try_sync! {
                    once;
                    body: move || {
                        let alloc = alloc_res.map_err(map_memory_status)?;
                        let _ = persisted
                            .insert_in(
                                &alloc,
                                cap,
                                (*user).clone(),
                                culture,
                                "locale preferences regional map full",
                            )
                            .map_err(|(st, _)| st)?;
                        Ok(())
                    },
                    on_error: core::convert::identity,
                }
            };
            let acquired = LocalePreferences::scoped_prepared(
                &inp.storage,
                scope,
                inp.prepared,
                |a: &String, b: &String| a == b,
                writer,
                core::convert::identity,
            );
            effect! {
                bind;
                storage: &bind_storage,
                program: acquired,
                body: move |prefs| {
                    hold_preferences_handle(
                        &prefs,
                        ready.clone(),
                        close_signal.as_ref().and_then(|c| c.try_clone().ok()),
                    )
                },
            }
        },
    }
}

fn stop_preferences_actor(env: &Arc<MandrillRuntimeEnv>, mut actor: LivePreferencesActor) {
    let _ = actor.close_signal.request();
    if let Some(join) = actor.join_handle.take() {
        let timeout = Duration::from_millis(u64::from(env.policy.teardown_drain_timeout_ms));
        env.join_task_sync(&join, timeout);
    }
    drop(actor);
}

const fn map_i18n_err(err: &LocalizationError) -> (MandrillStatus, &'static str) {
    match err {
        LocalizationError::Definition(_) => (MandrillStatus::InvalidConfig, "invalid i18n definition"),
        LocalizationError::Limit(_) => (MandrillStatus::InvalidArg, "i18n catalog limit exceeded"),
        LocalizationError::Key(_) => (MandrillStatus::InvalidArg, "invalid or duplicate i18n key"),
        LocalizationError::Resource(_) => (MandrillStatus::InvalidArg, "invalid i18n resource JSON"),
        LocalizationError::Template(_) => (MandrillStatus::InvalidArg, "invalid i18n template"),
        LocalizationError::Missing(_) => (MandrillStatus::NotFound, "i18n message not found"),
        LocalizationError::Admission => (MandrillStatus::NoSlot, "i18n admission refused"),
        LocalizationError::Memory(m) => (map_memory_status(*m), "i18n regional memory refused"),
        LocalizationError::Load(_) => (MandrillStatus::IoError, "i18n resource load failed"),
        LocalizationError::GenerationOverflow => {
            (MandrillStatus::InternalDefect, "i18n generation counter overflow")
        }
    }
}

const fn map_schema_issue(issue: &SchemaIssue) -> (MandrillStatus, &'static str) {
    match issue.kind() {
        SchemaIssueKind::Memory(e) => (map_memory_status(*e), "i18n JSON regional memory refused"),
        SchemaIssueKind::LimitExceeded { .. } | SchemaIssueKind::ResourceDemand { .. } => {
            (MandrillStatus::InvalidArg, "i18n JSON exceeds CatalogLimits")
        }
        SchemaIssueKind::TypeMismatch { .. }
        | SchemaIssueKind::MissingField(_)
        | SchemaIssueKind::StaticMissingField(_)
        | SchemaIssueKind::UnknownField(_)
        | SchemaIssueKind::PreparedUnknownField(_)
        | SchemaIssueKind::DuplicateField(_)
        | SchemaIssueKind::PreparedDuplicateField(_)
        | SchemaIssueKind::LiteralMismatch
        | SchemaIssueKind::PatternMismatch
        | SchemaIssueKind::InvalidTag
        | SchemaIssueKind::VersionMismatch { .. }
        | SchemaIssueKind::LengthMismatch { .. }
        | SchemaIssueKind::OutOfRange
        | SchemaIssueKind::NonFinite
        | SchemaIssueKind::InvalidValue { .. }
        | SchemaIssueKind::JsonSyntax { .. }
        | SchemaIssueKind::PreparedJsonSyntax { .. }
        | SchemaIssueKind::JsonEncoding { .. }
        | SchemaIssueKind::PreparedJsonEncoding { .. }
        | SchemaIssueKind::UnsupportedRepresentation { .. }
        | SchemaIssueKind::InvalidDefinition
        | SchemaIssueKind::Multiple
        | SchemaIssueKind::InputConsumed
        | SchemaIssueKind::MissingValidator
        | SchemaIssueKind::MissingWriter
        | SchemaIssueKind::NoAlternative
        | SchemaIssueKind::AmbiguousAlternatives { .. }
        | SchemaIssueKind::Constraint { .. }
        | SchemaIssueKind::PatternBudget
        | SchemaIssueKind::MergeConflict => {
            (MandrillStatus::InvalidArg, "malformed i18n JSON document")
        }
    }
}
