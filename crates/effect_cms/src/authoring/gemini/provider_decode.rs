//! Provider errors retain only their required owned fields, never a JSON DOM.
use super::{GeminiProviderError, response_decode::Validate};
use effect::memory::Buffer;
use serde::de::{DeserializeSeed, MapAccess, SeqAccess, Visitor};
use serde::{Deserialize, Deserializer};
use std::fmt;

#[derive(Clone, Copy)]
/// Selects which provider error envelope value a visitor may retain.
enum Layer {
    /// Top-level object where the error member is recognized.
    Root,
    /// Nested object that supplies provider error details.
    Error,
    /// Error code scalar parsed as a non-negative integer.
    Code,
    /// Status or message value parsed as text.
    Text,
}
/// Retained value produced while walking the error envelope.
enum Field {
    /// Complete provider error decoded from the nested error object.
    Error(
        /// Provider diagnostic extracted from the envelope.
        GeminiProviderError,
    ),
    /// Non-negative numeric code before range checking.
    Number(
        /// Raw unsigned code prior to conversion to a status-sized value.
        u64,
    ),
    /// Owned status or message text.
    Text(
        /// Text copied from the provider response.
        String,
    ),
    /// Ignored value or value with an unsuitable shape.
    Other,
}
/// Recognized member names in the provider error envelope.
enum Key {
    /// Nested provider error member.
    Error,
    /// Numeric error code member.
    Code,
    /// Provider status text member.
    Status,
    /// Provider message text member.
    Message,
    /// Unrecognized member left to the validating skip path.
    Other,
}
impl<'de> Deserialize<'de> for Key {
    /// Classifies one JSON object identifier.
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        /// Visitor that classifies borrowed object keys.
        struct Keys;
        impl Visitor<'_> for Keys {
            /// Recognized key token used by the map visitor.
            type Value = Key;
            /// Explains the expected input when an object key is invalid.
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("an object key")
            }
            /// Maps exact provider field names to key tokens.
            fn visit_str<E: serde::de::Error>(self, key: &str) -> Result<Key, E> {
                Ok(match key {
                    "error" => Key::Error,
                    "code" => Key::Code,
                    "status" => Key::Status,
                    "message" => Key::Message,
                    _ => Key::Other,
                })
            }
        }
        deserializer.deserialize_identifier(Keys)
    }
}
/// Decodes one value using the current layer and borrowed scratch storage.
struct Seed<'a> {
    /// Position of the current value within the error envelope.
    layer: Layer,
    /// Prepared scratch used to validate discarded subtrees.
    scratch: &'a mut Buffer<'static>,
}
impl<'de> DeserializeSeed<'de> for Seed<'_> {
    /// One field extracted from the current value.
    type Value = Field;
    /// Dispatches the value according to its JSON shape.
    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Field, D::Error> {
        deserializer.deserialize_any(self)
    }
}
impl<'de> Visitor<'de> for Seed<'_> {
    /// Result retained from visiting one provider field.
    type Value = Field;
    /// Describes the generic JSON value accepted by the visitor.
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a JSON value")
    }
    /// Discards null values.
    fn visit_unit<E: serde::de::Error>(self) -> Result<Field, E> {
        Ok(Field::Other)
    }
    /// Discards booleans, including booleans in the code field.
    fn visit_bool<E: serde::de::Error>(self, _: bool) -> Result<Field, E> {
        Ok(Field::Other)
    }
    /// Discards floating-point values rather than coercing them to codes.
    fn visit_f64<E: serde::de::Error>(self, _: f64) -> Result<Field, E> {
        Ok(Field::Other)
    }
    /// Retains non-negative signed integers only for the error code.
    fn visit_i64<E: serde::de::Error>(self, value: i64) -> Result<Field, E> {
        Ok(match (self.layer, u64::try_from(value)) {
            (Layer::Code, Ok(value)) => Field::Number(value),
            _ => Field::Other,
        })
    }
    /// Retains an unsigned integer only for the error code.
    fn visit_u64<E: serde::de::Error>(self, value: u64) -> Result<Field, E> {
        Ok(if matches!(self.layer, Layer::Code) {
            Field::Number(value)
        } else {
            Field::Other
        })
    }
    /// Copies text only when reading a status or message field.
    fn visit_str<E: serde::de::Error>(self, value: &str) -> Result<Field, E> {
        Ok(if matches!(self.layer, Layer::Text) {
            Field::Text(value.to_owned())
        } else {
            Field::Other
        })
    }
    /// Validates every element in an unsupported array without retaining results.
    fn visit_seq<S: SeqAccess<'de>>(self, mut sequence: S) -> Result<Field, S::Error> {
        while sequence
            .next_element_seed(Validate(&mut *self.scratch))?
            .is_some()
        {}
        Ok(Field::Other)
    }
    /// Extracts the nested error or its recognized fields and validates ignored entries.
    fn visit_map<M: MapAccess<'de>>(self, mut map: M) -> Result<Field, M::Error> {
        if !matches!(self.layer, Layer::Root | Layer::Error) {
            while map.next_key::<Key>()?.is_some() {
                map.next_value_seed(Validate(&mut *self.scratch))?;
            }
            return Ok(Field::Other);
        }
        let mut root = Field::Other;
        let mut error = GeminiProviderError {
            code: 0,
            status: String::new(),
            message: String::new(),
        };
        while let Some(key) = map.next_key::<Key>()? {
            match (self.layer, key) {
                (Layer::Root, Key::Error) => {
                    root = map.next_value_seed(Seed {
                        layer: Layer::Error,
                        scratch: &mut *self.scratch,
                    })?;
                }
                (Layer::Error, Key::Code) => {
                    error.code = match map.next_value_seed(Seed {
                        layer: Layer::Code,
                        scratch: &mut *self.scratch,
                    })? {
                        Field::Number(value) => u16::try_from(value).unwrap_or_default(),
                        Field::Error(_) | Field::Text(_) | Field::Other => 0,
                    };
                }
                (Layer::Error, Key::Status) => {
                    error.status = match map.next_value_seed(Seed {
                        layer: Layer::Text,
                        scratch: &mut *self.scratch,
                    })? {
                        Field::Text(value) => value,
                        Field::Error(_) | Field::Number(_) | Field::Other => String::new(),
                    };
                }
                (Layer::Error, Key::Message) => {
                    error.message = match map.next_value_seed(Seed {
                        layer: Layer::Text,
                        scratch: &mut *self.scratch,
                    })? {
                        Field::Text(value) => value,
                        Field::Error(_) | Field::Number(_) | Field::Other => String::new(),
                    };
                }
                _ => {
                    map.next_value_seed(Validate(&mut *self.scratch))?;
                }
            }
        }
        Ok(if matches!(self.layer, Layer::Root) {
            root
        } else {
            Field::Error(error)
        })
    }
}
/// Decodes an optional provider error and rejects trailing JSON input.
pub(super) fn decode(
    input: &str,
    scratch: &mut Buffer<'static>,
) -> Result<Option<GeminiProviderError>, serde_json::Error> {
    let mut deserializer = serde_json::Deserializer::from_str(input);
    let value = Seed {
        layer: Layer::Root,
        scratch,
    }
    .deserialize(&mut deserializer)?;
    deserializer.end()?;
    Ok(match value {
        Field::Error(error) => Some(error),
        Field::Number(_) | Field::Text(_) | Field::Other => None,
    })
}
