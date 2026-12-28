//! Regional `effect::reactivity` engine (`PreparedInvalidationRegistry`,
//! `PreparedAtomRegistry`, and `PreparedHydrationSchema` / `PreparedSchemaMemory`).

use crate::abi::MandrillStatus;
use crate::engines_b::{decode_hex, encode_hex, exact_region_demand, prepare_engine_region};
use crate::engines_b_abi::MandrillHydrationPolicy;
use crate::ffi::{BridgeResult, map_memory_status};
use crate::memory::BASE_ALIGNMENT;
use effect::memory::{Bytes, FixedIndex, Memory, RegionId};
use effect::persistence::RecordVersion;
use effect::reactivity::{
    AtomId, AtomKind, AtomRegistryError, HydrationError, InvalidationKey, PreparedAtomOwner,
    PreparedAtomRegistry, PreparedAtomRegistryCapacity, PreparedAtomRegistryError,
    PreparedHydrationCodec, PreparedHydrationError, PreparedHydrationSchema,
    PreparedInvalidationCapacity, PreparedInvalidationError, PreparedInvalidationRegistry,
};
use effect::{
    CallbackOverflow, JsonWriter, KeyDomain, KeyNamespace, KeySegment, PanicMessageOverflow,
    ParseLimits, PreparedJsonParserCapacity, PreparedJsonValidationCapacity, PreparedJsonValue,
    PreparedJsonWriterCapacity, PreparedPanicConfig, PreparedPanicPool,
    PreparedParseContextCapacity, PreparedPubSubCapacity, PreparedSchemaMemory,
    PreparedSchemaMemoryCapacity, PubSubShutdown, ReplayPolicy, SchemaIssue, SchemaIssueKind,
    StableKey,
};
use effect_server::partition_demand::{
    fixed_index_demand, frame_pool_demand, prepared_panic_pool_demand,
};
use std::alloc::Layout;
use std::num::{NonZeroU64, NonZeroUsize};
use std::sync::Arc;

const REACT_REGION: RegionId = RegionId::named("mandrill.engines_b.reactivity");
const MAX_KEYS_CAP: usize = 4_096;
const MAX_DEPTH_CAP: usize = 64;
const MAX_KEY_BYTES: usize = 128;
const MAX_VAL_BYTES: usize = 4_096;
const HYDRATION_JSON_BYTES: usize = 8_192;
const HYDRATION_NODES: usize = 512;
const SCHEMA_FRAME_COUNT: usize = 4;
const SCHEMA_FRAME_BYTES: usize = 4_096;

struct MandrillReactDomain;

impl KeyDomain for MandrillReactDomain {
    const TAG: &'static str = "mandrill.react";
}

struct StringHydrationCodec;

impl PreparedHydrationCodec<String> for StringHydrationCodec {
    fn write(&self, value: &String, writer: &mut JsonWriter) -> Result<(), SchemaIssue> {
        writer.string(value)
    }

    fn read(&self, value: PreparedJsonValue<'_>) -> Result<String, SchemaIssue> {
        value
            .as_str()
            .map(str::to_owned)
            .ok_or_else(|| SchemaIssue::new(SchemaIssueKind::LiteralMismatch))
    }
}

const fn map_invalidation_error(err: &PreparedInvalidationError) -> (MandrillStatus, &'static str) {
    match err {
        PreparedInvalidationError::Memory(m) => {
            (map_memory_status(*m), "invalidation registry memory refusal")
        }
        PreparedInvalidationError::Delivery(_) => {
            (MandrillStatus::Closed, "invalidation delivery hub closed")
        }
        PreparedInvalidationError::RevisionExhausted => {
            (MandrillStatus::Conflict, "invalidation revision space exhausted")
        }
    }
}

const fn map_atom_error(err: &PreparedAtomRegistryError) -> (MandrillStatus, &'static str) {
    match err {
        PreparedAtomRegistryError::Memory(m) => {
            (map_memory_status(*m), "atom registry memory refusal")
        }
        PreparedAtomRegistryError::Invalidation(inv) => map_invalidation_error(inv),
        PreparedAtomRegistryError::Registry(reg) => match reg {
            AtomRegistryError::Memory(m) => (map_memory_status(*m), "atom graph memory refusal"),
            AtomRegistryError::Invalidation(_)
            | AtomRegistryError::RemovalCommittedWithoutInvalidation(_) => {
                (MandrillStatus::Conflict, "atom invalidation delivery failed")
            }
            AtomRegistryError::Duplicate(_) => (MandrillStatus::Conflict, "duplicate atom id"),
            AtomRegistryError::Missing(_) => (MandrillStatus::NotFound, "atom id missing"),
            AtomRegistryError::NotDerived(_) => {
                (MandrillStatus::InvalidArg, "atom is not derived")
            }
            AtomRegistryError::StaleOwner(_) => (MandrillStatus::Conflict, "stale atom owner"),
            AtomRegistryError::GenerationExhausted(_) => {
                (MandrillStatus::Conflict, "atom generation exhausted")
            }
            AtomRegistryError::DependencyCycle { .. } => {
                (MandrillStatus::Conflict, "atom dependency cycle detected")
            }
            AtomRegistryError::Disposed => (MandrillStatus::Closed, "atom registry disposed"),
        },
    }
}

const fn map_hydration_error(err: &PreparedHydrationError) -> (MandrillStatus, &'static str) {
    match err {
        PreparedHydrationError::Memory(m) => (map_memory_status(*m), "hydration memory refusal"),
        PreparedHydrationError::Hydration(h) => match h {
            HydrationError::Source(_)
            | HydrationError::Schema(_)
            | HydrationError::InvalidRecord
            | HydrationError::WrongAtom
            | HydrationError::VersionMismatch => {
                (MandrillStatus::InvalidArg, "invalid hydration payload or schema")
            }
            HydrationError::Stale { .. }
            | HydrationError::RevisionExhausted
            | HydrationError::DuplicateAtom
            | HydrationError::DuplicateRecord => {
                (MandrillStatus::Conflict, "hydration revision or atom conflict")
            }
            HydrationError::UnknownAtom => (MandrillStatus::NotFound, "unknown hydration atom"),
            HydrationError::InputConsumed | HydrationError::ForeignRegistry => {
                (MandrillStatus::InternalDefect, "hydration registry contract error")
            }
        },
    }
}

struct ReactCapacities {
    panic_cfg: PreparedPanicConfig,
    inv_cap: PreparedInvalidationCapacity,
    atom_cap: PreparedAtomRegistryCapacity,
    schema_cap: PreparedSchemaMemoryCapacity,
    frame_layout: Layout,
}

fn build_react_capacities(max_keys: usize, max_depth: usize) -> BridgeResult<ReactCapacities> {
    let Some(keys_nz) = NonZeroUsize::new(max_keys) else {
        return Err((MandrillStatus::InvalidArg, "max_keys must be >= 1"));
    };
    let Some(depth_nz) = NonZeroUsize::new(max_depth) else {
        return Err((MandrillStatus::InvalidArg, "max_depth must be >= 1"));
    };
    if max_keys > MAX_KEYS_CAP || max_depth > MAX_DEPTH_CAP {
        return Err((
            MandrillStatus::InvalidConfig,
            "max_keys must be <= 4096 and max_depth <= 64",
        ));
    }
    let two = NonZeroUsize::MIN.saturating_add(1);
    let four = NonZeroUsize::MIN.saturating_add(3);
    let frame_layout = Layout::from_size_align(SCHEMA_FRAME_BYTES, BASE_ALIGNMENT)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid reactivity frame layout"))?;
    Ok(ReactCapacities {
        panic_cfg: PreparedPanicConfig {
            slots: 2,
            bytes_per_message: Bytes::new(64),
            overflow: PanicMessageOverflow::Utf8Prefix,
        },
        inv_cap: PreparedInvalidationCapacity {
            keys: keys_nz,
            keys_per_batch: keys_nz,
            bytes_per_key: Bytes::new(256),
            delivery: PreparedPubSubCapacity {
                payloads: 4,
                publishers: 2,
                subscribers: 1,
                takers_per_subscriber: 1,
            },
            buffer: four,
            overflow: CallbackOverflow::DropOldest,
            replay: ReplayPolicy::None,
        },
        atom_cap: PreparedAtomRegistryCapacity {
            atoms: keys_nz,
            edges: keys_nz,
            dependencies: depth_nz,
            operations: two,
            evaluations: two,
            snapshots: two,
            bytes_per_identity: Bytes::new(256),
        },
        schema_cap: PreparedSchemaMemoryCapacity {
            writers: PreparedJsonWriterCapacity {
                writers: 4,
                output_bytes: HYDRATION_JSON_BYTES,
                name_bytes: 512,
                names: 16,
                depth: 16,
                tree_frames: 16,
                boundaries: 4,
            },
            validation: PreparedJsonValidationCapacity {
                checks: 2,
                depth: 16,
            },
            parser: PreparedJsonParserCapacity {
                documents: 4,
                nodes_per_document: HYDRATION_NODES,
                text_bytes_per_document: HYDRATION_JSON_BYTES,
                depth_per_document: 16,
            },
            contexts: PreparedParseContextCapacity {
                roots: 2,
                paths: 2,
                segments_per_path: 8,
            },
        },
        frame_layout,
    })
}

struct AtomEntry {
    owner: PreparedAtomOwner,
    value: Vec<u8>,
}

/// Live per-handle Reactivity engine backed by a sealed regional `Memory<'static>`.
pub struct LiveReactivity {
    entries: FixedIndex<'static, AtomId, AtomEntry>,
    atoms: PreparedAtomRegistry,
    invalidations: Arc<PreparedInvalidationRegistry>,
    schema_memory: PreparedSchemaMemory,
    hydration_version: RecordVersion,
    hydration_limits: ParseLimits,
    namespace: KeyNamespace<MandrillReactDomain>,
    reserved_bytes: u64,
    memory: Memory<'static>,
}

impl LiveReactivity {
    /// Allocate and seal a dedicated regional `PreparedMemory` for Reactivity + Hydration.
    pub fn create(
        alloc: effect::memory::RegionAllocator<'static>,
        max_keys: usize,
        max_depth: usize,
    ) -> BridgeResult<Self> {
        let caps = build_react_capacities(max_keys, max_depth)?;
        let map_mem = |e| (map_memory_status(e), "reactivity regional demand failed");
        let inv_bytes = caps
            .inv_cap
            .storage_bytes()
            .map_err(|e| map_invalidation_error(&e))?;
        let atom_bytes = caps.atom_cap.storage_bytes().map_err(map_mem)?;
        let schema_bytes = caps.schema_cap.demand().map_err(map_mem)?.region_bytes;
        let combined = inv_bytes
            .checked_add(atom_bytes)
            .and_then(|b| b.checked_add(schema_bytes))
            .map_err(map_mem)?;
        let total_demand = exact_region_demand(combined, 128, BASE_ALIGNMENT)
            .and_then(|d| d.checked_add(prepared_panic_pool_demand(caps.panic_cfg)?))
            .and_then(|d| d.checked_add(frame_pool_demand(SCHEMA_FRAME_COUNT, caps.frame_layout)?))
            .and_then(|d| d.checked_add(fixed_index_demand::<AtomId, AtomEntry>(max_keys)?))
            .map_err(map_mem)?;
        let prepared = prepare_engine_region(alloc, REACT_REGION, total_demand)?;
        let entries = FixedIndex::prepare(
            prepared.allocator(REACT_REGION).map_err(map_mem)?,
            max_keys,
        )
        .map_err(map_mem)?;
        let panics =
            PreparedPanicPool::prepare(&prepared, REACT_REGION, caps.panic_cfg).map_err(map_mem)?;
        let invalidations = Arc::new(
            PreparedInvalidationRegistry::prepare(&prepared, REACT_REGION, caps.inv_cap, &panics)
                .map_err(|e| map_invalidation_error(&e))?,
        );
        let atoms = PreparedAtomRegistry::prepare(
            &prepared,
            REACT_REGION,
            caps.atom_cap,
            Arc::clone(&invalidations),
        )
        .map_err(map_mem)?;
        let schema_frames = prepared
            .frames(REACT_REGION, SCHEMA_FRAME_COUNT, caps.frame_layout)
            .map_err(map_mem)?;
        let schema_memory =
            PreparedSchemaMemory::prepare(&prepared, REACT_REGION, caps.schema_cap, schema_frames)
                .map_err(map_mem)?;
        let memory = prepared.seal();
        let reserved_bytes = u64::try_from(memory.report().committed.get()).unwrap_or(u64::MAX);
        let namespace = KeyNamespace::<MandrillReactDomain>::new("a")
            .map_err(|_| (MandrillStatus::InternalDefect, "reactivity namespace init failed"))?;
        let hydration_version = RecordVersion::new("1")
            .map_err(|_| (MandrillStatus::InternalDefect, "hydration version init failed"))?;
        let hydration_limits = ParseLimits {
            bytes: NonZeroUsize::MIN.saturating_add(HYDRATION_JSON_BYTES - 1),
            depth: NonZeroUsize::MIN.saturating_add(15),
            nodes: NonZeroUsize::MIN.saturating_add(HYDRATION_NODES - 1),
            collection: NonZeroUsize::MIN.saturating_add(HYDRATION_NODES - 1),
            issues: NonZeroUsize::MIN.saturating_add(3),
        };
        Ok(Self {
            entries,
            atoms,
            invalidations,
            schema_memory,
            hydration_version,
            hydration_limits,
            namespace,
            reserved_bytes,
            memory,
        })
    }

    #[must_use]
    pub const fn reserved_bytes(&self) -> u64 {
        self.reserved_bytes
    }

    /// Dispose the atom graph and drop all prepared storage before closing regional memory.
    pub fn close(self) {
        let Self {
            entries,
            atoms,
            invalidations,
            schema_memory,
            memory,
            ..
        } = self;
        let _ = atoms.dispose(PubSubShutdown::Discard);
        drop(entries);
        drop(atoms);
        drop(invalidations);
        drop(schema_memory);
        memory.close();
    }

    fn stable_atom_id(&self, key: &str) -> BridgeResult<AtomId> {
        if key.is_empty() || key.len() > MAX_KEY_BYTES {
            return Err((MandrillStatus::InvalidArg, "reactivity key length must be in 1..=128"));
        }
        let stable = StableKey::new(&self.namespace, [KeySegment::Text(key.into())])
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid reactivity key"))?;
        Ok(AtomId::from_stable(stable))
    }

    /// Set or update an atom value and commit a monotonic invalidation revision via `PreparedAtomRegistry`.
    pub fn atom_set(&mut self, key: &str, val: &[u8]) -> BridgeResult<u64> {
        if val.len() > MAX_VAL_BYTES {
            return Err((MandrillStatus::InvalidArg, "atom value exceeds 4096 bytes"));
        }
        let atom_id = self.stable_atom_id(key)?;
        if let Some(entry) = self.entries.get_mut(&atom_id) {
            self.atoms
                .changed(&entry.owner)
                .map_err(|e| map_atom_error(&e))?;
            entry.value.clear();
            entry.value.extend_from_slice(val);
        } else {
            let owner = self
                .atoms
                .register(atom_id.clone(), AtomKind::Source)
                .map_err(|e| map_atom_error(&e))?;
            if let Err(err) = self.atoms.changed(&owner) {
                let _ = self.atoms.remove(&owner);
                return Err(map_atom_error(&err));
            }
            if let Err((_, rejected)) = self.entries.insert(
                atom_id.clone(),
                AtomEntry {
                    owner,
                    value: val.to_vec(),
                },
            ) {
                let _ = self.atoms.remove(&rejected.owner);
                return Err((MandrillStatus::NoSlot, "reactivity atom index capacity reached"));
            }
        }
        let rev = self
            .invalidations
            .revision_of(&[atom_id.invalidation_key()])
            .map_or(0, NonZeroU64::get);
        Ok(rev)
    }

    /// Read an atom's current committed revision and value bytes.
    pub fn atom_get(&self, key: &str) -> BridgeResult<(u64, Vec<u8>)> {
        let atom_id = self.stable_atom_id(key)?;
        let entry = self
            .entries
            .get(&atom_id)
            .ok_or((MandrillStatus::NotFound, "reactivity atom not found"))?;
        let rev = self
            .invalidations
            .revision_of(&[atom_id.invalidation_key()])
            .map_or(0, NonZeroU64::get);
        Ok((rev, entry.value.clone()))
    }

    /// Publish a key invalidation through `PreparedInvalidationRegistry` and return its new monotonic revision.
    pub fn invalidate(&self, key: &str) -> BridgeResult<u64> {
        let inv_key: InvalidationKey = self.stable_atom_id(key)?.invalidation_key();
        let _ = self
            .invalidations
            .invalidate(core::slice::from_ref(&inv_key))
            .map_err(|e| map_invalidation_error(&e))?;
        let rev = self
            .invalidations
            .revision_of(core::slice::from_ref(&inv_key))
            .map_or(0, NonZeroU64::get);
        Ok(rev)
    }

    /// Round-trip validate `hydrated_val` through `PreparedHydrationSchema` and apply `policy`.
    pub fn hydrate(
        &mut self,
        key: &str,
        hydrated_val: &[u8],
        policy: MandrillHydrationPolicy,
    ) -> BridgeResult<Vec<u8>> {
        if hydrated_val.len() > MAX_VAL_BYTES {
            return Err((MandrillStatus::InvalidArg, "hydrated value exceeds 4096 bytes"));
        }
        let atom_id = self.stable_atom_id(key)?;
        let validated = self.roundtrip_hydration_value(atom_id.clone(), hydrated_val)?;
        let existing = self.entries.get(&atom_id).map(|e| e.value.clone());
        match (existing, policy) {
            (
                None,
                MandrillHydrationPolicy::KeepLocal
                | MandrillHydrationPolicy::PreferHydrated
                | MandrillHydrationPolicy::FailOnConflict,
            )
            | (Some(_), MandrillHydrationPolicy::PreferHydrated) => {
                let _ = self.atom_set(key, &validated)?;
                Ok(validated)
            }
            (Some(local), MandrillHydrationPolicy::KeepLocal) => Ok(local),
            (Some(local), MandrillHydrationPolicy::FailOnConflict) => {
                if local == validated {
                    Ok(local)
                } else {
                    Err((
                        MandrillStatus::Conflict,
                        "hydration conflict with existing local atom value",
                    ))
                }
            }
        }
    }

    fn roundtrip_hydration_value(
        &self,
        atom_id: AtomId,
        raw: &[u8],
    ) -> BridgeResult<Vec<u8>> {
        let (encoded_str, is_hex) = core::str::from_utf8(raw)
            .map_or_else(|_| (encode_hex(raw), true), |s| (s.to_owned(), false));
        let schema = PreparedHydrationSchema::new(
            atom_id,
            self.hydration_version.clone(),
            self.hydration_limits,
            StringHydrationCodec,
        );
        let wire = schema
            .encode(&self.schema_memory, &encoded_str, NonZeroU64::MIN)
            .map_err(|e| map_hydration_error(&e))?;
        let (decoded, _rev) = schema
            .decode(&self.schema_memory, wire.as_bytes())
            .map_err(|e| map_hydration_error(&e))?;
        if is_hex {
            decode_hex(&decoded).map_err(|st| (st, "hydrated hex decode failed"))
        } else {
            Ok(decoded.into_bytes())
        }
    }
}
