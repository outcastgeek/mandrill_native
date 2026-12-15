//! Byte text primitives and explicit serialization conversion.

use effect::memory::{Buffer, MemoryError};
use std::io;

/// Adapt a prepared buffer to native serializers while retaining typed refusal.
pub struct BufferWriter<'buffer, 'memory> {
    /// Prepared destination whose capacity failures must survive serializer adaptation.
    buffer: &'buffer mut Buffer<'memory>,
    /// First destination refusal, retained when serializers expose only a generic write error.
    error: Option<MemoryError>,
}

impl<'buffer, 'memory> BufferWriter<'buffer, 'memory> {
    /// Borrow a prepared destination with no recorded write failure.
    pub(crate) const fn new(buffer: &'buffer mut Buffer<'memory>) -> Self {
        Self {
            buffer,
            error: None,
        }
    }

    /// Retrieve the typed capacity refusal recorded by a failed write.
    pub(crate) const fn memory_error(&self) -> Option<MemoryError> {
        self.error
    }
}

impl io::Write for BufferWriter<'_, '_> {
    /// Append the complete byte slice, recording a typed refusal and rejecting later writes on failure.
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        if self.error.is_some() {
            return Err(io::ErrorKind::WriteZero.into());
        }
        self.buffer.extend_from_slice(bytes).map_err(|error| {
            self.error = Some(error);
            io::Error::from(io::ErrorKind::WriteZero)
        })?;
        Ok(bytes.len())
    }

    /// Succeed immediately because the prepared destination has no deferred output.
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

impl std::fmt::Write for BufferWriter<'_, '_> {
    /// Forward UTF-8 bytes through the same capacity-checked write adapter.
    fn write_str(&mut self, text: &str) -> std::fmt::Result {
        io::Write::write_all(self, text.as_bytes()).map_err(|_| std::fmt::Error)
    }
}

/// Replace each malformed byte independently while retaining valid text.
pub fn visit_encoding<E>(
    mut bytes: &[u8],
    mut write: impl FnMut(&str) -> Result<(), E>,
) -> Result<(), E> {
    loop {
        match std::str::from_utf8(bytes) {
            Ok(text) => return write(text),
            Err(error) => {
                let (prefix, malformed) = bytes.split_at(error.valid_up_to());
                if let Ok(prefix) = std::str::from_utf8(prefix) {
                    write(prefix)?;
                }
                write("\u{fffd}")?;
                let Some((_, remaining)) = malformed.split_first() else {
                    return Ok(());
                };
                bytes = remaining;
            }
        }
    }
}

/// Replace each malformed byte independently while retaining valid text.
pub fn encoding_text(bytes: &[u8]) -> String {
    if let Ok(text) = std::str::from_utf8(bytes) {
        return text.to_owned();
    }
    let mut output = String::with_capacity(bytes.len());
    let Ok(()) = visit_encoding(bytes, |text| {
        output.push_str(text);
        Ok::<_, std::convert::Infallible>(())
    });
    output
}

/// Lowercase one Unicode scalar at a time, matching the source string operation.
/// Invalid input bytes become replacement scalars at this explicit text operation.
pub fn lowercase(bytes: &[u8]) -> String {
    let mut output = String::with_capacity(bytes.len());
    let Ok(()) = visit_encoding(bytes, |text| {
        if text.is_ascii() {
            for byte in text.bytes() {
                output.push(char::from(byte.to_ascii_lowercase()));
            }
        } else {
            for character in text.chars() {
                if character.is_ascii() {
                    output.push(character.to_ascii_lowercase());
                } else {
                    for lower in character.to_lowercase().take(1) {
                        output.push(lower);
                    }
                }
            }
        }
        Ok::<_, std::convert::Infallible>(())
    });
    output
}
