//! Ordered `SQLx` bindings and conversion into native Turso value ownership.

use std::fmt::{self, Write};

use sqlx_core::{
    arguments::Arguments,
    encode::{Encode, IsNull},
    error::BoxDynError,
    impl_into_arguments_for_arguments,
    types::Type,
};

use crate::{Turso, TursoValue};

/// `SQLx` argument buffer for Turso queries
#[derive(Debug, Default)]
pub struct TursoArguments {
    /// Ordered owned bindings; each position corresponds to a native parameter slot.
    values: Vec<TursoValue>,
}

impl TursoArguments {
    /// Fallibly reserve space for additional argument values.
    ///
    /// # Errors
    /// Returns a reservation error if capacity arithmetic overflows or the argument vector allocation fails.
    pub fn try_reserve_exact(
        &mut self,
        additional: usize,
    ) -> Result<(), std::collections::TryReserveError> {
        self.values.try_reserve_exact(additional)
    }

    /// Move another ordered binding buffer into this one without copying payloads.
    /// Anonymous placeholders must be used when composing independently built fragments.
    pub fn append(&mut self, mut other: Self) {
        if self.values.capacity() == 0 && !other.values.is_empty() {
            self.values = other.values;
        } else {
            self.values.append(&mut other.values);
        }
    }

    /// Returns the buffered argument values
    #[must_use]
    pub fn values(&self) -> &[TursoValue] {
        &self.values
    }

    /// Consume the binding buffer into native values, copying prepared spans into native-owned payloads.
    pub(crate) fn into_turso_values(self) -> Vec<turso::Value> {
        self.values
            .into_iter()
            .map(TursoValue::into_turso)
            .collect()
    }

    /// Convert bindings to native ownership with fallible reservation for the vector and payload copies.
    pub(crate) fn try_into_turso_values(
        self,
    ) -> Result<Vec<turso::Value>, std::collections::TryReserveError> {
        let mut values = Vec::new();
        values.try_reserve_exact(self.values.len())?;
        for value in self.values {
            values.push(value.try_into_turso()?);
        }
        Ok(values)
    }
}

impl Arguments for TursoArguments {
    type Database = Turso;

    fn reserve(&mut self, additional: usize, _size: usize) {
        self.values.reserve(additional);
    }

    fn add<'t, T>(&mut self, value: T) -> Result<(), BoxDynError>
    where
        T: Encode<'t, Self::Database> + Type<Self::Database>,
    {
        let len = self.values.len();

        match value.encode(&mut self.values) {
            Ok(IsNull::Yes) => self.values.push(TursoValue::null()),
            Ok(IsNull::No) => {}
            Err(error) => {
                self.values.truncate(len);
                return Err(error);
            }
        }

        Ok(())
    }

    fn len(&self) -> usize {
        self.values.len()
    }

    fn format_placeholder<W: Write>(&self, writer: &mut W) -> fmt::Result {
        write!(writer, "?{}", self.values.len())
    }
}

impl_into_arguments_for_arguments!(TursoArguments);

#[cfg(test)]
/// Binding ordering, `NULL` handling, encoder rollback, and buffer ownership contracts.
mod tests {
    use sqlx_core::{
        arguments::Arguments,
        encode::{Encode, IsNull},
        error::BoxDynError,
        types::Type,
        value::Value,
    };

    use crate::{Turso, TursoArguments, TursoTypeInfo, TursoValue};

    /// Encoder fixture that reports SQL `NULL` without appending a payload itself.
    struct ExplicitNull;

    impl Type<Turso> for ExplicitNull {
        fn type_info() -> TursoTypeInfo {
            TursoTypeInfo::new("INTEGER")
        }
    }

    impl Encode<'_, Turso> for ExplicitNull {
        fn encode_by_ref(&self, _values: &mut Vec<TursoValue>) -> Result<IsNull, BoxDynError> {
            Ok(IsNull::Yes)
        }
    }

    /// Encoder fixture that mutates the buffer before failing, exercising rollback.
    struct PartialFailure;

    impl Type<Turso> for PartialFailure {
        fn type_info() -> TursoTypeInfo {
            TursoTypeInfo::new("INTEGER")
        }
    }

    impl Encode<'_, Turso> for PartialFailure {
        fn encode_by_ref(&self, values: &mut Vec<TursoValue>) -> Result<IsNull, BoxDynError> {
            values.push(TursoValue::integer(999));
            Err(std::io::Error::other("intentional encoder failure").into())
        }
    }

    #[test]
    /// Verify append transfers an existing allocation only when the destination has no reserved storage.
    fn append_reuses_the_supplied_buffer_without_replacing_reserved_storage()
    -> Result<(), BoxDynError> {
        let mut source = TursoArguments::default();
        source.add(7_i64)?;
        let source_address = source.values().as_ptr();
        let mut destination = TursoArguments::default();
        destination.append(source);
        assert_eq!(destination.values().as_ptr(), source_address);

        let mut reserved = TursoArguments::default();
        reserved.try_reserve_exact(2)?;
        let reserved_address = reserved.values().as_ptr();
        reserved.append(destination);
        reserved.add(9_i64)?;
        assert_eq!(reserved.values().as_ptr(), reserved_address);
        assert_eq!(
            reserved.into_turso_values(),
            [turso::Value::Integer(7), turso::Value::Integer(9)]
        );
        Ok(())
    }

    #[test]
    #[cfg(any(feature = "rust_decimal", feature = "bigdecimal"))]
    /// Verify decimal decoders accept the adapter tag and untagged native text/integer representations.
    fn decimal_decode_accepts_tagged_and_native_text() -> Result<(), BoxDynError> {
        use sqlx_core::decode::Decode;

        /// Compare tagged decimal decoding with the equivalent native storage representation.
        fn check<T>() -> Result<(), BoxDynError>
        where
            for<'row> T: Decode<'row, Turso> + std::fmt::Debug + PartialEq,
        {
            let tagged = TursoValue::text("decimal:123.0045");
            let native = TursoValue::text("123.0045");
            let integer = TursoValue::integer(123);
            let decimal_integer = TursoValue::text("decimal:123");
            assert_eq!(T::decode(tagged.as_ref())?, T::decode(native.as_ref())?);
            assert_eq!(
                T::decode(integer.as_ref())?,
                T::decode(decimal_integer.as_ref())?
            );
            Ok(())
        }
        #[cfg(feature = "rust_decimal")]
        check::<sqlx_core::types::Decimal>()?;
        #[cfg(feature = "bigdecimal")]
        check::<sqlx_core::types::BigDecimal>()?;
        Ok(())
    }

    #[test]
    /// Verify explicit and optional NULL encoders each preserve exactly one ordered parameter slot.
    fn null_values_keep_every_argument_slot_in_order() -> Result<(), BoxDynError> {
        let mut arguments = TursoArguments::default();
        arguments.add(Option::<i64>::None)?;
        arguments.add(7_i64)?;
        arguments.add(ExplicitNull)?;
        arguments.add(Option::<String>::None)?;

        assert_eq!(arguments.len(), 4);
        assert!(arguments.values().first().is_some_and(Value::is_null));
        assert!(arguments.values().get(2).is_some_and(Value::is_null));
        assert!(arguments.values().get(3).is_some_and(Value::is_null));
        Ok(())
    }

    #[test]
    /// Verify partial encoder output is truncated on failure before later arguments are added.
    fn encoder_error_restores_the_argument_buffer() -> Result<(), BoxDynError> {
        let mut arguments = TursoArguments::default();
        arguments.add(7_i64)?;

        let error = match arguments.add(PartialFailure) {
            Err(error) => error,
            Ok(()) => {
                return Err(std::io::Error::other("test encoder unexpectedly succeeded").into());
            }
        };
        assert_eq!(error.to_string(), "intentional encoder failure");
        assert_eq!(arguments.len(), 1);

        arguments.add(9_i64)?;
        assert_eq!(
            arguments.into_turso_values(),
            [turso::Value::Integer(7), turso::Value::Integer(9)]
        );
        Ok(())
    }

    #[test]
    /// Compile-check optional bindings across all enabled primitive and feature-gated value families.
    fn option_is_encodable_for_every_supported_value_family() {
        /// Require a type and its optional representation to satisfy Turso type/encoding bounds.
        fn assert_supported<T>()
        where
            T: Type<Turso>,
            for<'query> Option<T>: Encode<'query, Turso> + Type<Turso>,
        {
        }

        assert_supported::<bool>();
        assert_supported::<i8>();
        assert_supported::<i16>();
        assert_supported::<i32>();
        assert_supported::<i64>();
        assert_supported::<u8>();
        assert_supported::<u16>();
        assert_supported::<u32>();
        assert_supported::<u64>();
        assert_supported::<f32>();
        assert_supported::<f64>();
        assert_supported::<String>();
        assert_supported::<Vec<u8>>();

        #[cfg(feature = "bigdecimal")]
        assert_supported::<sqlx_core::types::BigDecimal>();
        #[cfg(feature = "bit-vec")]
        assert_supported::<sqlx_core::types::BitVec>();
        #[cfg(feature = "bstr")]
        assert_supported::<sqlx_core::types::BString>();
        #[cfg(feature = "chrono")]
        assert_supported::<sqlx_core::types::chrono::NaiveDateTime>();
        #[cfg(feature = "ipnet")]
        assert_supported::<sqlx_core::types::ipnet::IpNet>();
        #[cfg(feature = "ipnetwork")]
        assert_supported::<sqlx_core::types::ipnetwork::IpNetwork>();
        #[cfg(feature = "json")]
        assert_supported::<sqlx_core::types::JsonValue>();
        #[cfg(feature = "mac_address")]
        assert_supported::<sqlx_core::types::mac_address::MacAddress>();
        #[cfg(feature = "rust_decimal")]
        assert_supported::<sqlx_core::types::Decimal>();
        #[cfg(feature = "time")]
        assert_supported::<sqlx_core::types::time::OffsetDateTime>();
        #[cfg(feature = "uuid")]
        assert_supported::<sqlx_core::types::Uuid>();
    }
}
