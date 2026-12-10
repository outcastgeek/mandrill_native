//! Stream the envelope into preadmitted text storage without building a JSON DOM.
use effect::memory::{Buffer, MemoryError};
use serde::de::{DeserializeSeed, MapAccess, SeqAccess, Visitor};
use serde::{Deserialize, Deserializer};
use std::fmt;

#[derive(Clone, Copy)]
/// Shape outcome from decoding one response subtree.
pub(super) enum Shape {
    /// Accepted shape whose text, if any, is already in the destination.
    Ready,
    /// Response that does not contain usable candidate content.
    NoContent,
    /// Recognized envelope member has the wrong shape.
    Invalid(
        /// Explanation identifying the malformed member.
        &'static str,
    ),
    /// Prepared text buffer refused a decoded string.
    Memory(
        /// Original error reported by the prepared buffer.
        MemoryError,
    ),
}
#[derive(Clone, Copy)]
/// Path position used to interpret each incoming JSON value.
enum Layer {
    /// Top-level response map that owns the candidate list.
    Root,
    /// Candidate sequence whose first item supplies the content.
    Candidates,
    /// First generation candidate object.
    Candidate,
    /// Content object that owns the part sequence.
    Content,
    /// Sequence of content parts encountered in order.
    Parts,
    /// Individual part object containing optional text.
    Part,
    /// Expected string whose decoded bytes are appended to the destination.
    Text,
    /// Subtree validated for JSON syntax without collecting text.
    Ignore,
}
impl Layer {
    /// Classifies a scalar against the shape expected at this decoding position.
    const fn scalar(self, null: bool) -> Shape {
        match self {
            Self::Ignore => Shape::Ready,
            Self::Root => Shape::NoContent,
            Self::Candidates | Self::Content if null => Shape::NoContent,
            Self::Candidates => Shape::Invalid("candidates is not an array"),
            Self::Candidate => Shape::Invalid("candidate is not an object"),
            Self::Content => Shape::Invalid("candidate content is not an object"),
            Self::Parts | Self::Text if null => Shape::Ready,
            Self::Parts => Shape::Invalid("content parts is not an array"),
            Self::Part => Shape::Invalid("part is not an object"),
            Self::Text => Shape::Invalid("part text is not a string"),
        }
    }
}
/// Recognized member names in the response envelope.
enum Key {
    /// Response member containing the candidate sequence.
    Candidates,
    /// Candidate member holding the generated content.
    Content,
    /// Content member containing the part sequence.
    Parts,
    /// Part member that supplies generated text.
    Text,
    /// Unrecognized member whose subtree is consumed without output.
    Other,
}
impl<'de> Deserialize<'de> for Key {
    /// Classifies a JSON object identifier for envelope traversal.
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        /// Visitor that recognizes the fixed response field names.
        struct Keys;
        impl Visitor<'_> for Keys {
            /// Key token selected from the borrowed identifier.
            type Value = Key;
            /// Explains the expected shape when a map key cannot be decoded.
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("an object key")
            }
            /// Matches exact envelope field names and groups all other names together.
            fn visit_str<E: serde::de::Error>(self, key: &str) -> Result<Key, E> {
                Ok(match key {
                    "candidates" => Key::Candidates,
                    "content" => Key::Content,
                    "parts" => Key::Parts,
                    "text" => Key::Text,
                    _ => Key::Other,
                })
            }
        }
        deserializer.deserialize_identifier(Keys)
    }
}
/// Decodes one value while sharing the prepared text accumulator.
struct Seed<'a> {
    /// Position that determines accepted shape and retained output.
    layer: Layer,
    /// Destination for decoded candidate text.
    text: &'a mut Buffer<'static>,
}
/// Validates a discarded subtree using the shared decoder without producing text.
pub(super) struct Validate<'a>(
    /// Mutable prepared buffer that receives validated bytes.
    pub &'a mut Buffer<'static>,
);
impl<'de> DeserializeSeed<'de> for Validate<'_> {
    /// Validation yields no retained value.
    type Value = ();
    /// Consumes a complete subtree in the ignore layer and drops its shape result.
    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<(), D::Error> {
        Seed {
            layer: Layer::Ignore,
            text: self.0,
        }
        .deserialize(deserializer)
        .map(|_| ())
    }
}
impl<'de> DeserializeSeed<'de> for Seed<'_> {
    /// Shape result for the selected value.
    type Value = Shape;
    /// Dispatches to the visitor for the actual JSON shape.
    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Shape, D::Error> {
        deserializer.deserialize_any(self)
    }
}
impl<'de> Visitor<'de> for Seed<'_> {
    /// Shape result returned after consuming one complete value.
    type Value = Shape;
    /// Reports that the parser expects a JSON value.
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a JSON value")
    }
    /// Checks whether null is permitted at the current envelope position.
    fn visit_unit<E: serde::de::Error>(self) -> Result<Shape, E> {
        Ok(self.layer.scalar(true))
    }
    /// Checks a boolean against the expected envelope shape.
    fn visit_bool<E: serde::de::Error>(self, _: bool) -> Result<Shape, E> {
        Ok(self.layer.scalar(false))
    }
    /// Checks a signed integer against the expected envelope shape.
    fn visit_i64<E: serde::de::Error>(self, _: i64) -> Result<Shape, E> {
        Ok(self.layer.scalar(false))
    }
    /// Checks an unsigned integer against the expected envelope shape.
    fn visit_u64<E: serde::de::Error>(self, _: u64) -> Result<Shape, E> {
        Ok(self.layer.scalar(false))
    }
    /// Checks a floating-point value against the expected envelope shape.
    fn visit_f64<E: serde::de::Error>(self, _: f64) -> Result<Shape, E> {
        Ok(self.layer.scalar(false))
    }
    /// Appends bytes for a text member and otherwise classifies the scalar.
    fn visit_str<E: serde::de::Error>(self, value: &str) -> Result<Shape, E> {
        Ok(if matches!(self.layer, Layer::Text) {
            match self.text.extend_from_slice(value.as_bytes()) {
                Ok(()) => Shape::Ready,
                Err(error) => Shape::Memory(error),
            }
        } else {
            self.layer.scalar(false)
        })
    }
    /// Walks recognized object members and replaces prior text for duplicate fields.
    fn visit_map<M: MapAccess<'de>>(self, mut map: M) -> Result<Shape, M::Error> {
        if !matches!(
            self.layer,
            Layer::Root | Layer::Candidate | Layer::Content | Layer::Part
        ) {
            while map.next_key::<Key>()?.is_some() {
                map.next_value_seed(Seed {
                    layer: Layer::Ignore,
                    text: &mut *self.text,
                })?;
            }
            return Ok(self.layer.scalar(false));
        }
        let start = self.text.len();
        let mut shape = match self.layer {
            Layer::Content | Layer::Part => Shape::Ready,
            Layer::Root
            | Layer::Candidates
            | Layer::Candidate
            | Layer::Parts
            | Layer::Text
            | Layer::Ignore => Shape::NoContent,
        };
        while let Some(key) = map.next_key::<Key>()? {
            let next = match (self.layer, key) {
                (Layer::Root, Key::Candidates) => Some(Layer::Candidates),
                (Layer::Candidate, Key::Content) => Some(Layer::Content),
                (Layer::Content, Key::Parts) => Some(Layer::Parts),
                (Layer::Part, Key::Text) => Some(Layer::Text),
                _ => None,
            };
            if let Some(layer) = next {
                // serde_json::Value previously retained the last duplicate key.
                // Reset only this field's text before replacing its shape.
                if matches!(self.layer, Layer::Part) {
                    self.text.truncate(start);
                } else {
                    self.text.clear();
                }
                shape = map.next_value_seed(Seed {
                    layer,
                    text: &mut *self.text,
                })?;
            } else {
                map.next_value_seed(Seed {
                    layer: Layer::Ignore,
                    text: &mut *self.text,
                })?;
            }
        }
        Ok(shape)
    }
    /// Reads the first candidate or concatenates part text while validating discarded elements.
    fn visit_seq<S: SeqAccess<'de>>(self, mut sequence: S) -> Result<Shape, S::Error> {
        match self.layer {
            Layer::Candidates => {
                let first = sequence
                    .next_element_seed(Seed {
                        layer: Layer::Candidate,
                        text: &mut *self.text,
                    })?
                    .unwrap_or(Shape::NoContent);
                while sequence
                    .next_element_seed(Seed {
                        layer: Layer::Ignore,
                        text: &mut *self.text,
                    })?
                    .is_some()
                {}
                Ok(first)
            }
            Layer::Parts => {
                let mut first = Shape::Ready;
                while let Some(part) = sequence.next_element_seed(Seed {
                    layer: Layer::Part,
                    text: &mut *self.text,
                })? {
                    if matches!(first, Shape::Ready) {
                        first = part;
                    }
                }
                Ok(first)
            }
            Layer::Root
            | Layer::Candidate
            | Layer::Content
            | Layer::Part
            | Layer::Text
            | Layer::Ignore => {
                while sequence
                    .next_element_seed(Seed {
                        layer: Layer::Ignore,
                        text: &mut *self.text,
                    })?
                    .is_some()
                {}
                Ok(self.layer.scalar(false))
            }
        }
    }
}
/// Resets the prepared buffer, extracts candidate text and rejects trailing JSON.
pub(super) fn decode(input: &str, text: &mut Buffer<'static>) -> Result<Shape, serde_json::Error> {
    text.clear();
    let mut deserializer = serde_json::Deserializer::from_str(input);
    let shape = Seed {
        layer: Layer::Root,
        text,
    }
    .deserialize(&mut deserializer)?;
    // Syntax anywhere in the envelope (including ignored candidates/fields)
    // takes precedence over shape inspection, matching from_str::<Value>.
    deserializer.end()?;
    Ok(shape)
}
