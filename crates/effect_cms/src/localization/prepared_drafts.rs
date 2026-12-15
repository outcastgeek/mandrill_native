//! Region-backed localized authoring drafts.

use std::alloc::Layout;
use std::num::NonZeroUsize;
use std::ops::Range;

use effect::memory::{
    Buffer, Bytes, FixedVector, MemoryError, PreparedMemory, RegionId, SlotLease, SlotPool,
};

use crate::forms::PreparedMergedForm;
use crate::validation::trim_unicode_whitespace;

use super::{
    FormatNormalizerRef, LOCALIZED_CONTENT_FIELD_KEY, LOCALIZED_CONTENT_FORMAT_FIELD_KEY,
    LOCALIZED_DESCRIPTION_FIELD_KEY, NormalizerRef,
};

/// Concurrent snapshots and per-snapshot limits for localized draft output.
#[derive(Clone, Copy)]
pub struct LocalizedDraftCapacity {
    /// Maximum concurrently retained localized draft snapshots.
    pub snapshots: NonZeroUsize,
    /// Maximum language drafts retained in one snapshot.
    pub drafts: NonZeroUsize,
    /// Combined language and authoring field byte capacity per snapshot.
    pub bytes: Bytes,
}

/// Select content fields or one text field for each configured language.
#[derive(Clone, Copy)]
pub enum LocalizedDraftFields<'a> {
    /// Collect description, content, and format fields for every requested language.
    Content {
        /// Optional content-format normalizer invoked after locating the raw format field.
        format: Option<FormatNormalizerRef<'a>>,
    },
    /// Collect one description field per language using the configured prefix.
    Text {
        /// Field prefix joined to a normalized language suffix with an underscore.
        prefix: &'a str,
    },
}

/// Startup workspace for localized drafts retaining their exact input bytes.
pub struct PreparedLocalizedDrafts {
    /// Prepared draft tables and bytes leased together for each snapshot.
    slots: SlotPool<'static, DraftStorage>,
    /// Maximum requested languages admitted by one collection.
    maximum_drafts: NonZeroUsize,
}

/// One prepared draft descriptor table and its shared byte backing.
struct DraftStorage {
    /// Fixed-capacity draft records in caller language order.
    records: FixedVector<'static, DraftRecord>,
    /// Retained exact input bytes and requested language spellings.
    bytes: Buffer<'static>,
}

/// Language and field ranges indexing one prepared localized draft.
struct DraftRecord {
    /// Range containing the original requested language spelling.
    language: Range<usize>,
    /// Description, content, and format ranges for this draft.
    fields: DraftFieldRanges,
}

/// Byte offsets of a localized draft's three authoring fields.
struct DraftFieldRanges {
    /// Range containing the selected trimmed description bytes.
    description: Range<usize>,
    /// Range containing the selected trimmed content bytes.
    content: Range<usize>,
    /// Range containing the selected or normalized format bytes.
    content_format: Range<usize>,
}

/// A localized draft collection that keeps its region backing checked out.
pub struct LocalizedDraftSnapshot {
    /// Lease retaining this snapshot's records and bytes.
    storage: SlotLease<'static, DraftStorage>,
}

/// Borrowed values of the corresponding localized authoring draft.
pub struct LocalizedDraftView<'a> {
    /// Original requested language spelling borrowed from snapshot storage.
    pub lang: &'a str,
    /// Selected trimmed description bytes, including malformed UTF-8 when supplied.
    pub description: &'a [u8],
    /// Selected trimmed content bytes; empty for text-only collection.
    pub content: &'a [u8],
    /// Selected content format, optionally passed through the supplied normalizer.
    pub content_format: &'a [u8],
    /// Whether the draft is required; collected snapshot views always set this true.
    pub required: bool,
}

impl PreparedLocalizedDrafts {
    /// Compute exact fresh-partition byte budget, alignment, and allocation count
    /// (including `RegionAllocator` headers and rounding).
    ///
    /// # Errors
    /// Returns a memory error if draft-record layout or combined partition demand overflows.
    pub fn partition_demand(
        capacity: LocalizedDraftCapacity,
    ) -> Result<effect_server::PartitionDemand, MemoryError> {
        let pool = crate::memory::slot_pool_demand::<DraftStorage>(capacity.snapshots.get())?;
        let per_snapshot =
            crate::memory::fixed_vector_demand::<DraftRecord>(capacity.drafts.get())?
                .checked_add(crate::memory::buffer_demand(capacity.bytes)?)?;
        pool.checked_add(per_snapshot.checked_mul(capacity.snapshots.get())?)
    }

    /// Calculate record, byte and slot payload demand.
    ///
    /// # Errors
    /// Returns a memory error if draft-record layout or combined snapshot storage demand overflows.
    pub fn storage_bytes(capacity: LocalizedDraftCapacity) -> Result<Bytes, MemoryError> {
        let records = Layout::array::<DraftRecord>(capacity.drafts.get())
            .map_err(|_| MemoryError::InvalidLayout)?;
        let bytes = Bytes::new(records.size()).checked_add(capacity.bytes)?;
        SlotPool::<DraftStorage>::storage_bytes(capacity.snapshots.get())?
            .checked_add(bytes.checked_mul(capacity.snapshots.get())?)
    }

    /// Prepare all record and byte slots from the caller's selected region.
    ///
    /// # Errors
    /// Returns a memory error if the selected region cannot prepare every draft record and byte buffer.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: LocalizedDraftCapacity,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes(capacity)?;
        let slots = memory.slots(region, capacity.snapshots.get(), |_| {
            Ok(DraftStorage {
                records: FixedVector::prepare(memory.allocator(region)?, capacity.drafts.get())?,
                bytes: memory.buffer(region, capacity.bytes)?,
            })
        })?;
        Ok(Self {
            slots,
            maximum_drafts: capacity.drafts,
        })
    }

    /// Collect ordered draft rows using the prepared merged form's precedence.
    /// Storage is reserved before invoking either native normalization callback.
    ///
    /// # Errors
    /// Returns a memory error if the language count exceeds capacity, no snapshot is available, or retained draft bytes/records do not fit.
    pub fn collect(
        &self,
        form: Option<&PreparedMergedForm>,
        languages: &[String],
        fields: LocalizedDraftFields<'_>,
        normalize: Option<NormalizerRef<'_>>,
    ) -> Result<LocalizedDraftSnapshot, MemoryError> {
        if languages.len() > self.maximum_drafts.get() {
            return Err(MemoryError::NoSlot);
        }
        let mut storage = self.slots.checkout()?;
        storage.records.clear();
        storage.bytes.clear();
        for language in languages {
            let fields = match fields {
                LocalizedDraftFields::Content { format } => {
                    let description =
                        lookup(form, LOCALIZED_DESCRIPTION_FIELD_KEY, language, normalize);
                    let content = lookup(form, LOCALIZED_CONTENT_FIELD_KEY, language, normalize);
                    let raw_format = lookup(
                        form,
                        LOCALIZED_CONTENT_FORMAT_FIELD_KEY,
                        language,
                        normalize,
                    );
                    let normalized = format.map(|f| f(raw_format));
                    let format = normalized
                        .as_ref()
                        .map_or(raw_format, |value| value.as_bytes());
                    store_fields(&mut storage.bytes, description, content, format)?
                }
                LocalizedDraftFields::Text { prefix } => {
                    let description = lookup(form, prefix, language, normalize);
                    store_fields(&mut storage.bytes, description, &[], &[])?
                }
            };
            let language = append(&mut storage.bytes, language.as_bytes())?;
            storage
                .records
                .push(DraftRecord { language, fields })
                .map_err(|_| MemoryError::NoSlot)?;
        }
        Ok(LocalizedDraftSnapshot { storage })
    }
}

/// Find the first form pair matching a trimmed prefix and normalized underscore-separated language suffix.
fn lookup<'a>(
    form: Option<&'a PreparedMergedForm>,
    prefix: &str,
    language: &str,
    normalize: Option<NormalizerRef<'_>>,
) -> &'a [u8] {
    let Some(form) = form else { return &[] };
    let normalized = normalize.map(|normalize| normalize(language));
    let base = normalized.as_deref().unwrap_or(language);
    let suffix = base
        .trim()
        .bytes()
        .map(|byte| if byte == b'-' { b'_' } else { byte });
    let prefix = prefix.trim().as_bytes().iter().copied().chain(*b"_");
    let key = prefix.chain(suffix);
    form.pairs()
        .find(|(name, _)| name.iter().copied().eq(key.clone()))
        .map_or(&[][..], |(_, value)| trim_unicode_whitespace(value))
}

/// Append bytes to prepared draft storage and return their checked retained range.
fn append(output: &mut Buffer<'_>, bytes: &[u8]) -> Result<Range<usize>, MemoryError> {
    let start = output.len();
    output.extend_from_slice(bytes)?;
    Ok(start..output.len())
}

/// Append description, content, and format bytes and record their ranges in order.
fn store_fields(
    output: &mut Buffer<'_>,
    description: &[u8],
    content: &[u8],
    format: &[u8],
) -> Result<DraftFieldRanges, MemoryError> {
    Ok(DraftFieldRanges {
        description: append(output, description)?,
        content: append(output, content)?,
        content_format: append(output, format)?,
    })
}

impl LocalizedDraftSnapshot {
    /// Borrow draft records in caller language order.
    pub fn drafts(&self) -> impl Iterator<Item = LocalizedDraftView<'_>> {
        let bytes = self.storage.bytes.as_slice();
        self.storage
            .records
            .as_slice()
            .iter()
            .filter_map(move |record| {
                let lang = std::str::from_utf8(bytes.get(record.language.clone())?).ok()?;
                Some(LocalizedDraftView {
                    lang,
                    description: bytes.get(record.fields.description.clone())?,
                    content: bytes.get(record.fields.content.clone())?,
                    content_format: bytes.get(record.fields.content_format.clone())?,
                    required: true,
                })
            })
    }
}
