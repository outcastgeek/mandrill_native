//! `SQLx` encode/decode implementations for native and prepared Turso values.
//!
//! Prepared text and blob cells retain immutable regional bytes; conversion back
//! to the native binding API creates native-owned payloads when required.

use sqlx_core::impl_encode_for_option;
use std::{borrow::Cow, sync::Arc};
#[cfg(feature = "time")]
use time::macros::format_description;

use sqlx_core::{
    decode::Decode,
    encode::{Encode, IsNull},
    error::BoxDynError,
    type_info::TypeInfo,
    types::Type,
    value::Value,
    value::ValueRef,
};

use crate::{
    Turso, TursoAdapterError, TursoTypeInfo,
    prepared_rows::{RowBytes, metadata::Owner},
};
use std::{
    fmt,
    ops::{Deref, Range},
    ptr::NonNull,
};

/// A checked immutable projection retaining the exact frozen byte allocation.
/// The containing module is private, and only checked text/blob constructors
/// create spans; neither the projection nor its owner exposes mutable access.
pub struct PreparedSpan<T: ?Sized> {
    /// Counted frozen byte allocation retaining the complete projected span.
    owner: Owner<RowBytes>,
    /// Validated immutable text/blob projection into the retained owner.
    projection: NonNull<T>,
}
impl<T: ?Sized> Clone for PreparedSpan<T> {
    /// Share the backing owner while retaining the same validated projection.
    fn clone(&self) -> Self {
        Self {
            owner: self.owner.clone(),
            projection: self.projection,
        }
    }
}
// SAFETY: checked constructors project immutable bytes retained by owner. Sharing
// prevents Owner::get_mut from clearing/reallocating those bytes; the stored owner
// is private and never mutated even if it becomes unique. T is read only, and
// the owner retains its own transfer/shared-access requirements.
unsafe impl<T: ?Sized + Sync> Send for PreparedSpan<T> where Owner<RowBytes>: Send + Sync {}
// SAFETY: immutable projected access borrows for &self; the same retained owner
// keeps its fixed allocation live through all shared accesses and last drop.
unsafe impl<T: ?Sized + Sync> Sync for PreparedSpan<T> where Owner<RowBytes>: Send + Sync {}
impl<T: ?Sized> Deref for PreparedSpan<T> {
    /// Value projected from the retained row backing.
    type Target = T;
    /// Borrow the validated projection while this handle owns the backing.
    fn deref(&self) -> &T {
        // SAFETY: constructors validate the complete projection in this owner's
        // frozen byte allocation. No mutable owner escapes; clones retain before
        // copying the projection, keeping it live for this borrow.
        unsafe { self.projection.as_ref() }
    }
}

#[derive(Clone)]
/// Owned text that either uses a native `String` or retains an immutable prepared byte span.
pub enum TextValue {
    /// Ordinary native-owned UTF-8 payload.
    Native(
        /// Owned UTF-8 bytes from the native row.
        String,
    ),
    /// Validated UTF-8 projection retaining its prepared allocation.
    Prepared(
        /// Retained span of validated UTF-8 row bytes.
        PreparedSpan<str>,
    ),
}
impl TextValue {
    /// Validate a span against frozen row bytes and retain their owner; invalid bounds are rejected.
    pub(crate) fn prepared(owner: Owner<RowBytes>, range: Range<usize>) -> Option<Self> {
        let text = std::str::from_utf8(owner.0.get(range)?).ok()?;
        let projection = NonNull::from(text);
        Some(Self::Prepared(PreparedSpan { owner, projection }))
    }
}
impl Deref for TextValue {
    /// String slice of the owned or prepared UTF-8 payload.
    type Target = str;
    /// Borrow text from either native or prepared storage.
    fn deref(&self) -> &str {
        match self {
            Self::Native(s) => s,
            Self::Prepared(span) => span,
        }
    }
}
impl fmt::Debug for TextValue {
    /// Format the borrowed text without copying prepared backing.
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Debug::fmt(&**self, f)
    }
}
#[derive(Clone)]
/// Owned blob that either uses a native vector or retains an immutable prepared byte span.
pub enum BlobValue {
    /// Ordinary native-owned binary payload.
    Native(
        /// Owned native binary bytes.
        Vec<u8>,
    ),
    /// Binary projection retaining its prepared allocation.
    Prepared(
        /// Retained span of prepared binary row bytes.
        PreparedSpan<[u8]>,
    ),
}
impl BlobValue {
    /// Validate a span against frozen row bytes and retain their owner; invalid bounds are rejected.
    pub(crate) fn prepared(owner: Owner<RowBytes>, range: Range<usize>) -> Option<Self> {
        let projection = NonNull::from(owner.0.get(range)?);
        Some(Self::Prepared(PreparedSpan { owner, projection }))
    }
}
impl Deref for BlobValue {
    /// Byte slice of the owned or prepared binary payload.
    type Target = [u8];
    /// Borrow bytes from either native or prepared storage.
    fn deref(&self) -> &[u8] {
        match self {
            Self::Native(s) => s,
            Self::Prepared(span) => span,
        }
    }
}
impl fmt::Debug for BlobValue {
    /// Format the borrowed bytes without copying prepared backing.
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Debug::fmt(&**self, f)
    }
}

/// Owned Turso value
#[derive(Clone, Debug, Default)]
pub struct TursoValue {
    /// Declared or inferred type metadata used by `SQLx` compatibility checks.
    type_info: TursoTypeInfo,
    /// Storage-class payload independent of declared type metadata.
    kind: TursoValueKind,
}

#[derive(Clone, Debug, Default)]
/// `SQLite` storage-class payload independent of the column's declared type metadata.
pub enum TursoValueKind {
    #[default]
    /// SQL `NULL`, carrying no scalar payload.
    Null,
    /// Signed 64-bit `INTEGER` storage.
    Integer(
        /// Signed SQL integer.
        i64,
    ),
    /// Double-precision `REAL` storage.
    Real(
        /// Double-precision SQL scalar.
        f64,
    ),
    /// UTF-8 `TEXT` with owned or retained prepared backing.
    Text(
        /// Text and the backing that retains its bytes.
        TextValue,
    ),
    /// Opaque `BLOB` with owned or retained prepared backing.
    Blob(
        /// Binary bytes and their retained backing.
        BlobValue,
    ),
}

impl TursoValue {
    /// Creates a `NULL` value
    #[must_use]
    pub const fn null() -> Self {
        Self {
            type_info: TursoTypeInfo::NULL,
            kind: TursoValueKind::Null,
        }
    }

    /// Move a native cell into adapter ownership and infer its storage-class type name.
    pub(crate) fn from_turso(value: turso::Value) -> Self {
        match value {
            turso::Value::Null => Self::null(),
            turso::Value::Integer(value) => Self {
                type_info: TursoTypeInfo::new("INTEGER"),
                kind: TursoValueKind::Integer(value),
            },
            turso::Value::Real(value) => Self {
                type_info: TursoTypeInfo::new("REAL"),
                kind: TursoValueKind::Real(value),
            },
            turso::Value::Text(value) => Self {
                type_info: TursoTypeInfo::new("TEXT"),
                kind: TursoValueKind::Text(TextValue::Native(value)),
            },
            turso::Value::Blob(value) => Self {
                type_info: TursoTypeInfo::new("BLOB"),
                kind: TursoValueKind::Blob(BlobValue::Native(value)),
            },
        }
    }

    /// Combine retained prepared payload backing with already captured declared type metadata.
    pub(crate) const fn prepared(kind: TursoValueKind, type_info: TursoTypeInfo) -> Self {
        Self { type_info, kind }
    }

    /// Override storage-class metadata with the result column's declared type.
    pub(crate) fn with_type_info(mut self, type_info: TursoTypeInfo) -> Self {
        if !type_info.is_null() {
            self.type_info = type_info;
        }

        self
    }

    /// Construct an `INTEGER` binding without narrowing the signed 64-bit payload.
    pub(crate) const fn integer(value: i64) -> Self {
        Self {
            type_info: TursoTypeInfo::new("INTEGER"),
            kind: TursoValueKind::Integer(value),
        }
    }

    /// Construct a `REAL` binding with native floating-point storage.
    pub(crate) const fn real(value: f64) -> Self {
        Self {
            type_info: TursoTypeInfo::new("REAL"),
            kind: TursoValueKind::Real(value),
        }
    }

    /// Construct a `TEXT` binding by taking ownership of its UTF-8 string.
    pub(crate) fn text(value: impl Into<String>) -> Self {
        Self {
            type_info: TursoTypeInfo::new("TEXT"),
            kind: TursoValueKind::Text(TextValue::Native(value.into())),
        }
    }

    /// Construct a `BLOB` binding by taking ownership of its byte vector.
    pub(crate) fn blob(value: impl Into<Vec<u8>>) -> Self {
        Self {
            type_info: TursoTypeInfo::new("BLOB"),
            kind: TursoValueKind::Blob(BlobValue::Native(value.into())),
        }
    }

    /// Consume a cell into native ownership, copying spans when the payload uses prepared backing.
    pub(crate) fn into_turso(self) -> turso::Value {
        match self.kind {
            TursoValueKind::Null => turso::Value::Null,
            TursoValueKind::Integer(value) => turso::Value::Integer(value),
            TursoValueKind::Real(value) => turso::Value::Real(value),
            TursoValueKind::Text(TextValue::Native(value)) => turso::Value::Text(value),
            TursoValueKind::Text(value) => turso::Value::Text(value.to_string()),
            TursoValueKind::Blob(BlobValue::Native(value)) => turso::Value::Blob(value),
            TursoValueKind::Blob(value) => turso::Value::Blob(value.to_vec()),
        }
    }

    /// Retain native buffers by move; reserve only copies of prepared spans.
    pub(crate) fn try_into_turso(self) -> Result<turso::Value, std::collections::TryReserveError> {
        Ok(match self.kind {
            TursoValueKind::Null => turso::Value::Null,
            TursoValueKind::Integer(value) => turso::Value::Integer(value),
            TursoValueKind::Real(value) => turso::Value::Real(value),
            TursoValueKind::Text(TextValue::Native(value)) => turso::Value::Text(value),
            TursoValueKind::Text(value) => {
                let mut copy = String::new();
                copy.try_reserve_exact(value.len())?;
                copy.push_str(&value);
                turso::Value::Text(copy)
            }
            TursoValueKind::Blob(BlobValue::Native(value)) => turso::Value::Blob(value),
            TursoValueKind::Blob(value) => {
                let mut copy = Vec::new();
                copy.try_reserve_exact(value.len())?;
                copy.extend_from_slice(&value);
                turso::Value::Blob(copy)
            }
        })
    }
}

impl Value for TursoValue {
    /// Driver database whose storage and type metadata this value represents.
    type Database = Turso;

    /// Borrow this cell without retaining another owner.
    fn as_ref(&self) -> TursoValueRef<'_> {
        TursoValueRef::new(self)
    }

    /// Borrow declared type metadata from the owned cell.
    fn type_info(&self) -> Cow<'_, TursoTypeInfo> {
        Cow::Borrowed(&self.type_info)
    }

    /// Check for native SQL `NULL` independently of declared affinity.
    fn is_null(&self) -> bool {
        matches!(self.kind, TursoValueKind::Null)
    }
}

/// Borrowed Turso value
#[derive(Clone, Copy, Debug)]
pub struct TursoValueRef<'r> {
    /// Borrowed owned cell whose lifetime bounds every decoded reference.
    value: &'r TursoValue,
}

impl<'r> TursoValueRef<'r> {
    /// Borrow a cell without extending the lifetime of its payload or prepared backing.
    pub(crate) const fn new(value: &'r TursoValue) -> Self {
        Self { value }
    }

    /// Read `INTEGER` storage or return a typed incompatibility error without coercing another storage class.
    fn integer(self) -> Result<i64, BoxDynError> {
        match &self.value.kind {
            TursoValueKind::Integer(value) => Ok(*value),
            TursoValueKind::Null
            | TursoValueKind::Real(_)
            | TursoValueKind::Text(_)
            | TursoValueKind::Blob(_) => Err(Box::new(TursoAdapterError::unsupported(
                "decoding non-integer Turso value as integer",
            ))),
        }
    }

    /// Read numeric storage for floating-point decoding, accepting `INTEGER` or `REAL` cells.
    fn real(self) -> Result<f64, BoxDynError> {
        match &self.value.kind {
            TursoValueKind::Real(value) => Ok(*value),
            TursoValueKind::Integer(value) => {
                let [high0, high1, high2, high3, low0, low1, low2, low3] = value.to_be_bytes();
                let high = i32::from_be_bytes([high0, high1, high2, high3]);
                let low = u32::from_be_bytes([low0, low1, low2, low3]);
                // Each term is exact; only the final sum rounds to binary64.
                Ok(f64::mul_add(
                    f64::from(high),
                    4_294_967_296.0,
                    f64::from(low),
                ))
            }
            TursoValueKind::Null | TursoValueKind::Text(_) | TursoValueKind::Blob(_) => {
                Err(Box::new(TursoAdapterError::unsupported(
                    "decoding non-real Turso value as float",
                )))
            }
        }
    }

    /// Borrow UTF-8 `TEXT` storage while retaining the originating row borrow.
    fn text(self) -> Result<&'r str, BoxDynError> {
        match &self.value.kind {
            TursoValueKind::Text(value) => Ok(value),
            TursoValueKind::Null
            | TursoValueKind::Integer(_)
            | TursoValueKind::Real(_)
            | TursoValueKind::Blob(_) => Err(Box::new(TursoAdapterError::unsupported(
                "decoding non-text Turso value as text",
            ))),
        }
    }

    /// Borrow `BLOB` storage while retaining the originating row borrow.
    fn blob(self) -> Result<&'r [u8], BoxDynError> {
        match &self.value.kind {
            TursoValueKind::Blob(value) => Ok(value),
            TursoValueKind::Null
            | TursoValueKind::Integer(_)
            | TursoValueKind::Real(_)
            | TursoValueKind::Text(_) => Err(Box::new(TursoAdapterError::unsupported(
                "decoding non-blob Turso value as bytes",
            ))),
        }
    }

    #[cfg(any(feature = "chrono", feature = "time"))]
    /// Preserve temporal storage classes; only chrono consumes a `REAL`'s Julian-day value.
    fn text_or_integer_or_real(self) -> Result<TursoTemporalValue<'r>, BoxDynError> {
        match &self.value.kind {
            TursoValueKind::Text(value) => Ok(TursoTemporalValue::Text(value)),
            TursoValueKind::Integer(value) => Ok(TursoTemporalValue::Integer(*value)),
            TursoValueKind::Real(value) => {
                let _ = value;
                Ok(TursoTemporalValue::Real {
                    #[cfg(feature = "chrono")]
                    value: *value,
                })
            }
            TursoValueKind::Null | TursoValueKind::Blob(_) => Err(Box::new(
                TursoAdapterError::unsupported("decoding non-temporal Turso value as temporal"),
            )),
        }
    }
}

#[cfg(any(feature = "chrono", feature = "time"))]
/// Native temporal storage classes without carrying unsupported conversion payloads.
enum TursoTemporalValue<'r> {
    /// Borrowed temporal text.
    Text(/** Native text borrowed for the row lifetime. */ &'r str),
    /// Integer Unix timestamp.
    /// Signed 64-bit `INTEGER` storage.
    Integer(/** Unix timestamp in seconds. */ i64),
    /// `REAL` remains distinct from integer even when the selected decoder rejects it.
    Real {
        /// Julian-day value consumed by chrono's existing conversion.
        #[cfg(feature = "chrono")]
        value: f64,
    },
}

impl<'r> ValueRef<'r> for TursoValueRef<'r> {
    /// Driver database whose storage and type metadata this value represents.
    type Database = Turso;

    /// Clone the cell, retaining prepared backing when the payload is shared.
    fn to_owned(&self) -> TursoValue {
        self.value.clone()
    }

    /// Borrow declared type metadata from the referenced cell.
    fn type_info(&self) -> Cow<'_, TursoTypeInfo> {
        self.value.type_info()
    }

    /// Check for native SQL `NULL` independently of declared affinity.
    fn is_null(&self) -> bool {
        self.value.is_null()
    }
}

/// Implement `INTEGER` bindings and checked signed decoders for the selected Rust integer types.
macro_rules! impl_integer_type {
    ($($ty:ty),+ $(,)?) => {
        $(
            impl Type<Turso> for $ty {
                fn type_info() -> TursoTypeInfo {
                    TursoTypeInfo::new("INTEGER")
                }

                fn compatible(ty: &TursoTypeInfo) -> bool {
                    ty.has_integer_affinity()
                }
            }

            impl Encode<'_, Turso> for $ty {
                fn encode_by_ref(
                    &self,
                    buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
                ) -> Result<IsNull, BoxDynError> {
                    buf.push(TursoValue::integer((*self).into()));
                    Ok(IsNull::No)
                }
            }

            impl<'r> Decode<'r, Turso> for $ty {
                fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
                    Ok(value.integer()?.try_into()?)
                }
            }
        )+
    };
}

impl_integer_type!(i8, i16, i32, i64);

/// Implement unsigned `INTEGER` compatibility with checked conversion at the signed native boundary.
macro_rules! impl_unsigned_type {
    ($($ty:ty),+ $(,)?) => {
        $(
            impl Type<Turso> for $ty {
                fn type_info() -> TursoTypeInfo {
                    TursoTypeInfo::new("INTEGER")
                }

                fn compatible(ty: &TursoTypeInfo) -> bool {
                    ty.has_integer_affinity()
                }
            }

            impl Encode<'_, Turso> for $ty {
                fn encode_by_ref(
                    &self,
                    buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
                ) -> Result<IsNull, BoxDynError> {
                    buf.push(TursoValue::integer(i64::from(*self)));
                    Ok(IsNull::No)
                }
            }

            impl<'r> Decode<'r, Turso> for $ty {
                fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
                    Ok(value.integer()?.try_into()?)
                }
            }
        )+
    };
}

impl_unsigned_type!(u8, u16, u32);

impl Type<Turso> for u64 {
    /// Advertise `INTEGER` as the canonical parameter type.
    fn type_info() -> TursoTypeInfo {
        TursoTypeInfo::new("INTEGER")
    }

    /// Accept declared integer affinity for this Rust type.
    fn compatible(ty: &TursoTypeInfo) -> bool {
        ty.has_integer_affinity()
    }
}

impl Encode<'_, Turso> for u64 {
    /// Append a signed native integer if this unsigned value fits.
    fn encode_by_ref(
        &self,
        buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        buf.push(TursoValue::integer(i64::try_from(*self)?));
        Ok(IsNull::No)
    }
}

impl<'r> Decode<'r, Turso> for u64 {
    /// Read an integer and reject negative values.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        Ok(value.integer()?.try_into()?)
    }
}

impl Type<Turso> for bool {
    /// Advertise `BOOLEAN` as the canonical parameter type.
    fn type_info() -> TursoTypeInfo {
        TursoTypeInfo::new("BOOLEAN")
    }

    /// Accept declared boolean or integer affinity for this Rust type.
    fn compatible(ty: &TursoTypeInfo) -> bool {
        ty.has_bool_affinity() || ty.has_integer_affinity()
    }
}

impl Encode<'_, Turso> for bool {
    /// Encode false as zero and true as one in native integer storage.
    fn encode_by_ref(
        &self,
        buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        buf.push(TursoValue::integer(i64::from(*self)));
        Ok(IsNull::No)
    }
}

impl<'r> Decode<'r, Turso> for bool {
    /// Interpret any nonzero native integer as true.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        Ok(value.integer()? != 0)
    }
}

/// Implement `REAL` bindings and decoders with the selected floating-point narrowing check.
macro_rules! impl_float_type {
    ($($ty:ty),+ $(,)?) => {
        $(
            impl Type<Turso> for $ty {
                fn type_info() -> TursoTypeInfo {
                    TursoTypeInfo::new("REAL")
                }

                fn compatible(ty: &TursoTypeInfo) -> bool {
                    ty.has_real_affinity() || ty.has_integer_affinity()
                }
            }

            impl Encode<'_, Turso> for $ty {
                fn encode_by_ref(
                    &self,
                    buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
                ) -> Result<IsNull, BoxDynError> {
                    buf.push(TursoValue::real((*self).into()));
                    Ok(IsNull::No)
                }
            }

        )+
    };
}

impl_float_type!(f32, f64);

// IEEE round-to-nearest, ties-to-even, without an intermediate floating cast.
/// Reject a finite f64 value that would overflow the narrower floating-point representation.
fn narrow_real(value: f64) -> f32 {
    let [head, second, third, fourth, fifth, ..] = value.to_be_bytes();
    let sign = u32::from(head & 0x80) << 24;
    let exponent = (u16::from(head & 0x7f) << 4) | u16::from(second >> 4);
    let fraction = value.to_bits() & 0x000f_ffff_ffff_ffff;
    if exponent == 0x7ff {
        let payload = if fraction == 0 {
            0
        } else {
            let high = u32::from_be_bytes([head, second, third, fourth]);
            ((high & 0x000f_ffff) << 3) | u32::from(fifth >> 5) | 0x0040_0000
        };
        return f32::from_bits(sign | 0x7f80_0000 | payload);
    }
    if exponent < 873 {
        return f32::from_bits(sign);
    }
    if exponent > 1150 {
        return f32::from_bits(sign | 0x7f80_0000);
    }
    let normal = exponent >= 897;
    // The surviving finite range gives shifts 29 or 30..=53, so every
    // shift and mask below is representable and includes a rounding bit.
    let shift = if normal {
        29
    } else {
        u32::from(926 - exponent)
    };
    let significand = (1_u64 << 52) | fraction;
    let retained = significand >> shift;
    let discarded = significand & ((1_u64 << shift) - 1);
    let halfway = 1_u64 << (shift - 1);
    let rounded =
        retained + u64::from(discarded > halfway || (discarded == halfway && retained & 1 != 0));
    // At most 24 retained bits plus a carry remain after the right shift.
    let [_, _, _, _, lower0, lower1, lower2, lower3] = rounded.to_be_bytes();
    let rounded = u32::from_be_bytes([lower0, lower1, lower2, lower3]);
    let base = if normal {
        u32::from(exponent - 897) << 23
    } else {
        0
    };
    // Carry naturally produces the smallest normal or infinity at the edges.
    f32::from_bits(sign | (base + rounded))
}

impl<'r> Decode<'r, Turso> for f32 {
    /// Round a native real or integer cell to binary32.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        Ok(narrow_real(value.real()?))
    }
}

impl<'r> Decode<'r, Turso> for f64 {
    /// Read real storage or convert an integer cell to binary64.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        value.real()
    }
}

impl Type<Turso> for str {
    /// Advertise `TEXT` as the canonical parameter type.
    fn type_info() -> TursoTypeInfo {
        TursoTypeInfo::new("TEXT")
    }

    /// Accept declared text affinity for this Rust type.
    fn compatible(ty: &TursoTypeInfo) -> bool {
        ty.has_text_affinity()
    }
}

impl Encode<'_, Turso> for &'_ str {
    /// Copy the borrowed string into a native text binding.
    fn encode_by_ref(
        &self,
        buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        buf.push(TursoValue::text(*self));
        Ok(IsNull::No)
    }
}

impl<'r> Decode<'r, Turso> for &'r str {
    /// Borrow text from the row without copying.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        value.text()
    }
}

impl Type<Turso> for String {
    /// Advertise `TEXT` as the canonical parameter type.
    fn type_info() -> TursoTypeInfo {
        <str as Type<Turso>>::type_info()
    }

    /// Accept declared text affinity for this Rust type.
    fn compatible(ty: &TursoTypeInfo) -> bool {
        <str as Type<Turso>>::compatible(ty)
    }
}

impl Encode<'_, Turso> for String {
    /// Move the owned UTF-8 text into the argument buffer.
    fn encode(
        self,
        buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        buf.push(TursoValue::text(self));
        Ok(IsNull::No)
    }

    /// Clone the UTF-8 text into the argument buffer.
    fn encode_by_ref(
        &self,
        buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        buf.push(TursoValue::text(self.clone()));
        Ok(IsNull::No)
    }
}

impl<'r> Decode<'r, Turso> for String {
    /// Copy the row text into a new owned string.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        Ok(value.text()?.to_owned())
    }
}

impl Encode<'_, Turso> for Arc<str> {
    /// Copy the shared string into a native text binding.
    fn encode_by_ref(
        &self,
        buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        buf.push(TursoValue::text(self.to_string()));
        Ok(IsNull::No)
    }
}

impl Type<Turso> for [u8] {
    /// Advertise `BLOB` as the canonical parameter type.
    fn type_info() -> TursoTypeInfo {
        TursoTypeInfo::new("BLOB")
    }

    /// Accept declared blob affinity for this Rust type.
    fn compatible(ty: &TursoTypeInfo) -> bool {
        ty.has_blob_affinity() || ty.has_text_affinity()
    }
}

impl Encode<'_, Turso> for &'_ [u8] {
    /// Copy the borrowed bytes into a native binary binding.
    fn encode_by_ref(
        &self,
        buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        buf.push(TursoValue::blob(*self));
        Ok(IsNull::No)
    }
}

impl<'r> Decode<'r, Turso> for &'r [u8] {
    /// Borrow binary storage from the row without copying.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        value.blob()
    }
}

impl Type<Turso> for Vec<u8> {
    /// Advertise `BLOB` as the canonical parameter type.
    fn type_info() -> TursoTypeInfo {
        <[u8] as Type<Turso>>::type_info()
    }

    /// Accept declared blob affinity for this Rust type.
    fn compatible(ty: &TursoTypeInfo) -> bool {
        <[u8] as Type<Turso>>::compatible(ty)
    }
}

impl Encode<'_, Turso> for Vec<u8> {
    /// Move the owned byte vector into the argument buffer.
    fn encode(
        self,
        buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        buf.push(TursoValue::blob(self));
        Ok(IsNull::No)
    }

    /// Clone the byte vector into the argument buffer.
    fn encode_by_ref(
        &self,
        buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        buf.push(TursoValue::blob(self.clone()));
        Ok(IsNull::No)
    }
}

impl<'r> Decode<'r, Turso> for Vec<u8> {
    /// Copy the row bytes into a new owned vector.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        Ok(value.blob()?.to_vec())
    }
}

/// Encode optional value families as `TEXT` and decode through their `Display`/`FromStr` conventions.
macro_rules! impl_text_display_parse_type {
    ($feature:literal, $ty:path, $prefix:literal) => {
        #[cfg(feature = $feature)]
        impl Type<Turso> for $ty {
            fn type_info() -> TursoTypeInfo {
                TursoTypeInfo::new("TEXT")
            }

            fn compatible(ty: &TursoTypeInfo) -> bool {
                ty.has_text_affinity()
            }
        }

        #[cfg(feature = $feature)]
        impl Encode<'_, Turso> for $ty {
            fn encode_by_ref(
                &self,
                buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
            ) -> Result<IsNull, BoxDynError> {
                buf.push(TursoValue::text(format!("{}{}", $prefix, self)));
                Ok(IsNull::No)
            }
        }

        #[cfg(feature = $feature)]
        impl<'r> Decode<'r, Turso> for $ty {
            fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
                let text = value.text()?;
                let encoded = text.strip_prefix($prefix).unwrap_or(text);
                Ok(encoded.parse()?)
            }
        }
    };
}

/// Implement decimal `TEXT` tagging and compatible native text/integer decoding.
macro_rules! impl_decimal_type {
    ($feature:literal, $ty:path) => {
        #[cfg(feature = $feature)]
        impl Type<Turso> for $ty {
            fn type_info() -> TursoTypeInfo {
                TursoTypeInfo::new("NUMERIC")
            }

            fn compatible(ty: &TursoTypeInfo) -> bool {
                ty.has_numeric_affinity()
                    || ty.has_text_affinity()
                    || ty.has_integer_affinity()
                    || ty.has_real_affinity()
            }
        }

        #[cfg(feature = $feature)]
        impl Encode<'_, Turso> for $ty {
            fn encode_by_ref(
                &self,
                buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
            ) -> Result<IsNull, BoxDynError> {
                buf.push(TursoValue::text(format!("decimal:{self}")));
                Ok(IsNull::No)
            }
        }

        #[cfg(feature = $feature)]
        impl<'r> Decode<'r, Turso> for $ty {
            fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
                let encoded = match &value.value.kind {
                    TursoValueKind::Text(text) => {
                        Cow::Borrowed(text.strip_prefix("decimal:").unwrap_or(text))
                    }
                    TursoValueKind::Integer(integer) => Cow::Owned(integer.to_string()),
                    TursoValueKind::Real(real) => Cow::Owned(real.to_string()),
                    TursoValueKind::Null | TursoValueKind::Blob(_) => {
                        return Err(Box::new(TursoAdapterError::unsupported(
                            "decoding non-numeric Turso value as decimal",
                        )));
                    }
                };
                Ok(encoded.parse()?)
            }
        }
    };
}

impl_decimal_type!("bigdecimal", sqlx_core::types::BigDecimal);
impl_decimal_type!("rust_decimal", sqlx_core::types::Decimal);
impl_text_display_parse_type!("ipnet", sqlx_core::types::ipnet::IpNet, "");
impl_text_display_parse_type!("ipnetwork", sqlx_core::types::ipnetwork::IpNetwork, "");
impl_text_display_parse_type!("mac_address", sqlx_core::types::mac_address::MacAddress, "");

#[cfg(feature = "bit-vec")]
impl Type<Turso> for sqlx_core::types::BitVec {
    /// Advertise `TEXT` as the canonical parameter type.
    fn type_info() -> TursoTypeInfo {
        TursoTypeInfo::new("TEXT")
    }

    /// Accept declared text affinity for this Rust type.
    fn compatible(ty: &TursoTypeInfo) -> bool {
        ty.has_text_affinity()
    }
}

#[cfg(feature = "bit-vec")]
impl Encode<'_, Turso> for sqlx_core::types::BitVec {
    /// Encode the bits as a sequence of ASCII zeroes and ones.
    fn encode_by_ref(
        &self,
        buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        let encoded = self
            .iter()
            .map(|bit| if bit { '1' } else { '0' })
            .collect::<String>();
        buf.push(TursoValue::text(encoded));
        Ok(IsNull::No)
    }
}

#[cfg(feature = "bit-vec")]
impl<'r> Decode<'r, Turso> for sqlx_core::types::BitVec {
    /// Parse ASCII zeroes and ones, rejecting any other byte.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        value
            .text()?
            .bytes()
            .map(|byte| match byte {
                b'0' => Ok(false),
                b'1' => Ok(true),
                _ => Err(Box::new(TursoAdapterError::unsupported(
                    "decoding malformed Turso bit vector",
                )) as BoxDynError),
            })
            .collect()
    }
}

#[cfg(feature = "uuid")]
impl Type<Turso> for uuid::Uuid {
    /// Advertise `BLOB` as the canonical parameter type.
    fn type_info() -> TursoTypeInfo {
        TursoTypeInfo::new("BLOB")
    }

    /// Accept declared blob affinity for this Rust type.
    fn compatible(ty: &TursoTypeInfo) -> bool {
        <[u8] as Type<Turso>>::compatible(ty)
    }
}

#[cfg(feature = "uuid")]
impl Encode<'_, Turso> for uuid::Uuid {
    /// Copy the sixteen identifier bytes into a native binary binding.
    fn encode_by_ref(
        &self,
        buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        buf.push(TursoValue::blob(self.as_bytes().to_vec()));
        Ok(IsNull::No)
    }
}

#[cfg(feature = "uuid")]
impl<'r> Decode<'r, Turso> for uuid::Uuid {
    /// Parse a sixteen-byte blob or textual UUID.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        match &value.value.kind {
            TursoValueKind::Blob(_) => Ok(Self::from_slice(value.blob()?)?),
            TursoValueKind::Text(_) => Ok(Self::parse_str(value.text()?)?),
            TursoValueKind::Null | TursoValueKind::Integer(_) | TursoValueKind::Real(_) => {
                Err(Box::new(TursoAdapterError::unsupported(
                    "decoding non-blob/text Turso value as uuid",
                )))
            }
        }
    }
}

#[cfg(feature = "uuid")]
impl Type<Turso> for uuid::fmt::Hyphenated {
    /// Advertise `TEXT` as the canonical parameter type.
    fn type_info() -> TursoTypeInfo {
        TursoTypeInfo::new("TEXT")
    }

    /// Accept declared text affinity for this Rust type.
    fn compatible(ty: &TursoTypeInfo) -> bool {
        <str as Type<Turso>>::compatible(ty)
    }
}

#[cfg(feature = "uuid")]
impl Encode<'_, Turso> for uuid::fmt::Hyphenated {
    /// Bind the hyphenated UUID representation as native text.
    fn encode_by_ref(
        &self,
        buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        buf.push(TursoValue::text(self.to_string()));
        Ok(IsNull::No)
    }
}

#[cfg(feature = "uuid")]
impl<'r> Decode<'r, Turso> for uuid::fmt::Hyphenated {
    /// Parse the text UUID and retain its hyphenated formatting view.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        Ok(uuid::Uuid::parse_str(value.text()?)?.hyphenated())
    }
}

#[cfg(feature = "uuid")]
impl Type<Turso> for uuid::fmt::Simple {
    /// Advertise `TEXT` as the canonical parameter type.
    fn type_info() -> TursoTypeInfo {
        TursoTypeInfo::new("TEXT")
    }

    /// Accept declared text affinity for this Rust type.
    fn compatible(ty: &TursoTypeInfo) -> bool {
        <str as Type<Turso>>::compatible(ty)
    }
}

#[cfg(feature = "uuid")]
impl Encode<'_, Turso> for uuid::fmt::Simple {
    /// Bind the unhyphenated UUID representation as native text.
    fn encode_by_ref(
        &self,
        buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        buf.push(TursoValue::text(self.to_string()));
        Ok(IsNull::No)
    }
}

#[cfg(feature = "uuid")]
impl<'r> Decode<'r, Turso> for uuid::fmt::Simple {
    /// Parse the text UUID and retain its unhyphenated formatting view.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        Ok(uuid::Uuid::parse_str(value.text()?)?.simple())
    }
}

#[cfg(feature = "json")]
impl<T> Type<Turso> for sqlx_core::types::Json<T> {
    /// Advertise `TEXT` as the canonical parameter type.
    fn type_info() -> TursoTypeInfo {
        TursoTypeInfo::new("TEXT")
    }

    /// Accept declared text affinity for this Rust type.
    fn compatible(ty: &TursoTypeInfo) -> bool {
        <str as Type<Turso>>::compatible(ty)
    }
}

#[cfg(feature = "json")]
impl<T> Encode<'_, Turso> for sqlx_core::types::Json<T>
where
    T: serde::Serialize,
{
    /// Serialize the JSON payload into a native text binding.
    fn encode_by_ref(
        &self,
        buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        buf.push(TursoValue::text(self.encode_to_string()?));
        Ok(IsNull::No)
    }
}

#[cfg(feature = "json")]
impl<'r, T> Decode<'r, Turso> for sqlx_core::types::Json<T>
where
    T: 'r + serde::Deserialize<'r>,
{
    /// Deserialize JSON from native text or binary storage.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        match &value.value.kind {
            TursoValueKind::Text(_) => Self::decode_from_string(value.text()?),
            TursoValueKind::Blob(_) => Self::decode_from_bytes(value.blob()?),
            TursoValueKind::Null | TursoValueKind::Integer(_) | TursoValueKind::Real(_) => {
                Err(Box::new(TursoAdapterError::unsupported(
                    "decoding non-text/blob Turso value as json",
                )))
            }
        }
    }
}

#[cfg(feature = "chrono")]
impl<Tz> Type<Turso> for chrono::DateTime<Tz>
where
    Tz: chrono::TimeZone,
{
    /// Advertise `DATETIME` as the canonical parameter type.
    fn type_info() -> TursoTypeInfo {
        TursoTypeInfo::new("DATETIME")
    }

    /// Accept declared datetime, text, integer or real affinity for this Rust type.
    fn compatible(ty: &TursoTypeInfo) -> bool {
        <chrono::NaiveDateTime as Type<Turso>>::compatible(ty)
    }
}

#[cfg(feature = "chrono")]
impl<Tz> Encode<'_, Turso> for chrono::DateTime<Tz>
where
    Tz: chrono::TimeZone,
    Tz::Offset: std::fmt::Display,
{
    /// Bind the timestamp as RFC 3339 text with its explicit offset.
    fn encode_by_ref(
        &self,
        buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        use chrono::SecondsFormat;

        buf.push(TursoValue::text(
            self.to_rfc3339_opts(SecondsFormat::AutoSi, false),
        ));
        Ok(IsNull::No)
    }
}

#[cfg(feature = "chrono")]
impl<'r> Decode<'r, Turso> for chrono::DateTime<chrono::FixedOffset> {
    /// Decode supported native temporal storage and retain the represented offset.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        decode_chrono_datetime(value)
    }
}

#[cfg(feature = "chrono")]
impl<'r> Decode<'r, Turso> for chrono::DateTime<chrono::Utc> {
    /// Decode supported native temporal storage and convert the instant to UTC.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        use chrono::TimeZone;

        Ok(chrono::Utc.from_utc_datetime(&decode_chrono_datetime(value)?.naive_utc()))
    }
}

#[cfg(feature = "chrono")]
impl<'r> Decode<'r, Turso> for chrono::DateTime<chrono::Local> {
    /// Decode supported native temporal storage and convert the instant to local time.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        use chrono::TimeZone;

        Ok(chrono::Local.from_utc_datetime(&decode_chrono_datetime(value)?.naive_utc()))
    }
}

#[cfg(feature = "chrono")]
impl Type<Turso> for chrono::NaiveDateTime {
    /// Advertise `DATETIME` as the canonical parameter type.
    fn type_info() -> TursoTypeInfo {
        TursoTypeInfo::new("DATETIME")
    }

    /// Accept declared datetime, text, integer or real affinity for this Rust type.
    fn compatible(ty: &TursoTypeInfo) -> bool {
        ty.has_datetime_affinity()
            || ty.has_text_affinity()
            || ty.has_integer_affinity()
            || ty.has_real_affinity()
    }
}

#[cfg(feature = "chrono")]
impl Encode<'_, Turso> for chrono::NaiveDateTime {
    /// Bind the wall-clock datetime as text with fractional seconds when present.
    fn encode_by_ref(
        &self,
        buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        buf.push(TursoValue::text(self.format("%F %T%.f").to_string()));
        Ok(IsNull::No)
    }
}

#[cfg(feature = "chrono")]
impl<'r> Decode<'r, Turso> for chrono::NaiveDateTime {
    /// Decode the wall-clock datetime without retaining the decoded offset.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        Ok(decode_chrono_datetime(value)?.naive_local())
    }
}

#[cfg(feature = "chrono")]
impl Type<Turso> for chrono::NaiveDate {
    /// Advertise `DATE` as the canonical parameter type.
    fn type_info() -> TursoTypeInfo {
        TursoTypeInfo::new("DATE")
    }

    /// Accept declared date or text affinity for this Rust type.
    fn compatible(ty: &TursoTypeInfo) -> bool {
        ty.has_date_affinity() || ty.has_text_affinity()
    }
}

#[cfg(feature = "chrono")]
impl Encode<'_, Turso> for chrono::NaiveDate {
    /// Bind the calendar date as year-month-day text.
    fn encode_by_ref(
        &self,
        buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        buf.push(TursoValue::text(self.format("%F").to_string()));
        Ok(IsNull::No)
    }
}

#[cfg(feature = "chrono")]
impl<'r> Decode<'r, Turso> for chrono::NaiveDate {
    /// Parse a calendar date from year-month-day text.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        Ok(Self::parse_from_str(value.text()?, "%F")?)
    }
}

#[cfg(feature = "chrono")]
impl Type<Turso> for chrono::NaiveTime {
    /// Advertise `TIME` as the canonical parameter type.
    fn type_info() -> TursoTypeInfo {
        TursoTypeInfo::new("TIME")
    }

    /// Accept declared time or text affinity for this Rust type.
    fn compatible(ty: &TursoTypeInfo) -> bool {
        ty.has_time_affinity() || ty.has_text_affinity()
    }
}

#[cfg(feature = "chrono")]
impl Encode<'_, Turso> for chrono::NaiveTime {
    /// Bind the time of day as text with fractional seconds when present.
    fn encode_by_ref(
        &self,
        buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        buf.push(TursoValue::text(self.format("%T%.f").to_string()));
        Ok(IsNull::No)
    }
}

#[cfg(feature = "chrono")]
impl<'r> Decode<'r, Turso> for chrono::NaiveTime {
    /// Parse the time of day using the supported native time formats.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        let sqlite_time_formats = ["%T.f", "%T%.f", "%R", "%RZ", "%T%.fZ", "%R%:z", "%T%.f%:z"];

        for format in sqlite_time_formats {
            if let Ok(time) = Self::parse_from_str(value.text()?, format) {
                return Ok(time);
            }
        }

        Err(format!("invalid time: {}", value.text()?).into())
    }
}

#[cfg(feature = "chrono")]
/// Decode native temporal storage using chrono's existing text, Unix and Julian-day paths.
fn decode_chrono_datetime(
    value: TursoValueRef<'_>,
) -> Result<chrono::DateTime<chrono::FixedOffset>, BoxDynError> {
    let datetime = match value.text_or_integer_or_real()? {
        TursoTemporalValue::Text(value) => decode_chrono_datetime_from_text(value),
        TursoTemporalValue::Integer(value) => decode_chrono_datetime_from_int(value),
        TursoTemporalValue::Real { value } => decode_chrono_datetime_from_real(value),
    };

    datetime.ok_or_else(|| "invalid datetime".into())
}

#[cfg(feature = "chrono")]
/// Parse supported native textual timestamp layouts into a chrono date/time value.
fn decode_chrono_datetime_from_text(value: &str) -> Option<chrono::DateTime<chrono::FixedOffset>> {
    use chrono::{Offset, TimeZone};

    if let Ok(datetime) = chrono::DateTime::parse_from_rfc3339(value) {
        return Some(datetime);
    }

    let sqlite_datetime_formats = [
        "%F %T%.f",
        "%F %R",
        "%F %RZ",
        "%F %R%:z",
        "%F %T%.fZ",
        "%F %T%.f%:z",
        "%FT%R",
        "%FT%RZ",
        "%FT%R%:z",
        "%FT%T%.f",
        "%FT%T%.fZ",
        "%FT%T%.f%:z",
    ];

    for format in sqlite_datetime_formats {
        if let Ok(datetime) = chrono::DateTime::parse_from_str(value, format) {
            return Some(datetime);
        }

        if let Ok(datetime) = chrono::NaiveDateTime::parse_from_str(value, format) {
            return Some(chrono::Utc.fix().from_utc_datetime(&datetime));
        }
    }

    None
}

#[cfg(feature = "chrono")]
/// Interpret a native `INTEGER` timestamp through chrono with checked range conversion.
fn decode_chrono_datetime_from_int(value: i64) -> Option<chrono::DateTime<chrono::FixedOffset>> {
    use chrono::{Offset, TimeZone};

    chrono::Utc.fix().timestamp_opt(value, 0).single()
}

#[cfg(feature = "chrono")]
/// Convert native Julian-day `REAL` storage into a chrono timestamp, preserving fractional days.
fn decode_chrono_datetime_from_real(value: f64) -> Option<chrono::DateTime<chrono::FixedOffset>> {
    use chrono::{Offset, TimeZone};

    let timestamp = (value - 2_440_587.5) * 86_400.0;
    if !timestamp.is_finite() {
        return None;
    }

    let whole = timestamp.floor();
    let magnitude = std::time::Duration::try_from_secs_f64(whole.abs())
        .ok()?
        .as_secs();
    let magnitude = i128::from(magnitude);
    let seconds = i64::try_from(if whole.is_sign_negative() {
        -magnitude
    } else {
        magnitude
    })
    .ok()?;
    let rounded_nanos = ((timestamp - whole) * 1E9).round();
    let fractional = std::time::Duration::try_from_secs_f64(rounded_nanos / 1E9).ok()?;
    let seconds = seconds.checked_add(i64::try_from(fractional.as_secs()).ok()?)?;

    chrono::Utc
        .fix()
        .timestamp_opt(seconds, fractional.subsec_nanos())
        .single()
}

#[cfg(feature = "time")]
impl Type<Turso> for time::OffsetDateTime {
    /// Advertise `DATETIME` as the canonical parameter type.
    fn type_info() -> TursoTypeInfo {
        TursoTypeInfo::new("DATETIME")
    }

    /// Accept declared datetime, text or integer affinity for this Rust type.
    fn compatible(ty: &TursoTypeInfo) -> bool {
        <time::PrimitiveDateTime as Type<Turso>>::compatible(ty)
    }
}

#[cfg(feature = "time")]
impl Encode<'_, Turso> for time::OffsetDateTime {
    /// Bind the timestamp as RFC 3339 text with its explicit offset.
    fn encode_by_ref(
        &self,
        buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        use time::format_description::well_known::Rfc3339;

        buf.push(TursoValue::text(self.format(&Rfc3339)?));
        Ok(IsNull::No)
    }
}

#[cfg(feature = "time")]
impl<'r> Decode<'r, Turso> for time::OffsetDateTime {
    /// Decode native temporal text or an integer timestamp into an offset datetime.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        decode_time_offset_datetime(value)
    }
}

#[cfg(feature = "time")]
impl Type<Turso> for time::PrimitiveDateTime {
    /// Advertise `DATETIME` as the canonical parameter type.
    fn type_info() -> TursoTypeInfo {
        TursoTypeInfo::new("DATETIME")
    }

    /// Accept declared datetime, text or integer affinity for this Rust type.
    fn compatible(ty: &TursoTypeInfo) -> bool {
        ty.has_datetime_affinity() || ty.has_text_affinity() || ty.has_integer_affinity()
    }
}

#[cfg(feature = "time")]
impl Encode<'_, Turso> for time::PrimitiveDateTime {
    /// Bind the wall-clock datetime as text with a fractional second.
    fn encode_by_ref(
        &self,
        buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        let format =
            format_description!("[year]-[month]-[day] [hour]:[minute]:[second].[subsecond]");
        buf.push(TursoValue::text(self.format(&format)?));
        Ok(IsNull::No)
    }
}

#[cfg(feature = "time")]
impl<'r> Decode<'r, Turso> for time::PrimitiveDateTime {
    /// Decode native temporal text or an integer timestamp into a wall-clock datetime.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        decode_time_primitive_datetime(value)
    }
}

#[cfg(feature = "time")]
impl Type<Turso> for time::Date {
    /// Advertise `DATE` as the canonical parameter type.
    fn type_info() -> TursoTypeInfo {
        TursoTypeInfo::new("DATE")
    }

    /// Accept declared date or text affinity for this Rust type.
    fn compatible(ty: &TursoTypeInfo) -> bool {
        ty.has_date_affinity() || ty.has_text_affinity()
    }
}

#[cfg(feature = "time")]
impl Encode<'_, Turso> for time::Date {
    /// Bind a calendar date as year-month-day text.
    fn encode_by_ref(
        &self,
        buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        let format = format_description!("[year]-[month]-[day]");
        buf.push(TursoValue::text(self.format(&format)?));
        Ok(IsNull::No)
    }
}

#[cfg(feature = "time")]
impl<'r> Decode<'r, Turso> for time::Date {
    /// Parse a calendar date from year-month-day text.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        let format = format_description!("[year]-[month]-[day]");
        Ok(Self::parse(value.text()?, &format)?)
    }
}

#[cfg(feature = "time")]
impl Type<Turso> for time::Time {
    /// Advertise `TIME` as the canonical parameter type.
    fn type_info() -> TursoTypeInfo {
        TursoTypeInfo::new("TIME")
    }

    /// Accept declared time or text affinity for this Rust type.
    fn compatible(ty: &TursoTypeInfo) -> bool {
        ty.has_time_affinity() || ty.has_text_affinity()
    }
}

#[cfg(feature = "time")]
impl Encode<'_, Turso> for time::Time {
    /// Bind a time of day with hours, minutes, seconds and a fractional second.
    fn encode_by_ref(
        &self,
        buf: &mut <Turso as sqlx_core::database::Database>::ArgumentBuffer,
    ) -> Result<IsNull, BoxDynError> {
        let format = format_description!("[hour]:[minute]:[second].[subsecond]");
        buf.push(TursoValue::text(self.format(&format)?));
        Ok(IsNull::No)
    }
}

#[cfg(feature = "time")]
impl<'r> Decode<'r, Turso> for time::Time {
    /// Parse the allowed times of day, including values without seconds.
    fn decode(value: TursoValueRef<'r>) -> Result<Self, BoxDynError> {
        let sqlite_time_formats = [
            format_description!("[hour]:[minute]:[second].[subsecond]"),
            format_description!("[hour]:[minute]:[second]"),
            format_description!("[hour]:[minute]"),
        ];

        for format in sqlite_time_formats {
            if let Ok(time) = Self::parse(value.text()?, &format) {
                return Ok(time);
            }
        }

        Err(format!("invalid time: {}", value.text()?).into())
    }
}

#[cfg(feature = "time")]
/// Decode text or integer instants while preserving sqlx time's rejection of `REAL` values.
fn decode_time_offset_datetime(
    value: TursoValueRef<'_>,
) -> Result<time::OffsetDateTime, BoxDynError> {
    use time::format_description::well_known::Rfc3339;

    let datetime = match value.text_or_integer_or_real()? {
        TursoTemporalValue::Text(value) => {
            time::OffsetDateTime::parse(value, &Rfc3339).or_else(|_| {
                decode_time_primitive_datetime_from_text(value).map(time::PlainDateTime::assume_utc)
            })
        }
        TursoTemporalValue::Integer(value) => Ok(time::OffsetDateTime::from_unix_timestamp(value)?),
        TursoTemporalValue::Real { .. } => {
            Err("REAL datetimes are not supported by sqlx time".into())
        }
    }?;

    Ok(datetime)
}

#[cfg(feature = "time")]
/// Decode text or integer timestamps while preserving sqlx time's rejection of `REAL` values.
fn decode_time_primitive_datetime(
    value: TursoValueRef<'_>,
) -> Result<time::PrimitiveDateTime, BoxDynError> {
    let datetime = match value.text_or_integer_or_real()? {
        TursoTemporalValue::Text(value) => decode_time_primitive_datetime_from_text(value),
        TursoTemporalValue::Integer(value) => {
            let parsed = time::OffsetDateTime::from_unix_timestamp(value)?;
            Ok(time::PrimitiveDateTime::new(parsed.date(), parsed.time()))
        }
        TursoTemporalValue::Real { .. } => {
            Err("REAL datetimes are not supported by sqlx time".into())
        }
    }?;

    Ok(datetime)
}

#[cfg(feature = "time")]
/// Parse supported native timestamp text into the optional time crate representation.
fn decode_time_primitive_datetime_from_text(
    value: &str,
) -> Result<time::PrimitiveDateTime, BoxDynError> {
    let default_format =
        format_description!("[year]-[month]-[day] [hour]:[minute]:[second].[subsecond]");
    if let Ok(datetime) = time::PrimitiveDateTime::parse(value, &default_format) {
        return Ok(datetime);
    }

    let t_format = format_description!("[year]-[month]-[day]T[hour]:[minute]:[second].[subsecond]");
    Ok(time::PrimitiveDateTime::parse(value, &t_format)?)
}

impl_encode_for_option!(Turso);

#[cfg(all(test, feature = "chrono"))]
/// Temporal decoding edge cases at the native numeric storage boundary.
mod tests {
    use super::decode_chrono_datetime_from_real;

    #[test]
    /// Verify a negative fractional Julian-day value retains the correct date and time rather than truncating toward zero.
    fn decodes_negative_fractional_julian_day_timestamp() -> Result<(), &'static str> {
        let julian_day = 2_440_587.5 - (0.5 / 86_400.0);
        let datetime = decode_chrono_datetime_from_real(julian_day)
            .ok_or("negative fractional Julian day did not decode")?;

        assert_eq!(datetime.timestamp(), -1);
        assert!((499_900_000..=500_100_000).contains(&datetime.timestamp_subsec_nanos()));
        Ok(())
    }
}
