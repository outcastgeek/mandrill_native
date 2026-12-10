//! Text form snapshot with sorted offset records and decoded UTF-8 in one admitted slot.
use super::{FormPolicy, ServerError, TextUnit, visit_url_encoded_component_pairs};
use effect::memory::{BufferLease, BufferView, Bytes, MemoryError};

const WORD: usize = std::mem::size_of::<usize>();
const RECORD: usize = WORD * 4;

pub(super) struct PreparedForm {
    bytes: BufferView<'static>,
    records: usize,
}

pub(super) fn storage_bytes(policy: FormPolicy) -> Result<Bytes, MemoryError> {
    let body = policy.body.bytes();
    // Non-empty segments need at least one encoded byte each and a
    // separating ampersand. Decoding never expands the encoded bytes.
    Bytes::new(body.div_ceil(2))
        .checked_mul(RECORD)?
        .checked_add(Bytes::new(body))
}

impl PreparedForm {
    pub(super) fn parse(
        encoded: &[u8],
        mut output: BufferLease<'static>,
        policy: FormPolicy,
        reject_raw_semicolons: bool,
    ) -> Result<Self, ServerError> {
        std::str::from_utf8(encoded).map_err(|_| invalid_utf8())?;
        output.clear();
        let pairs = encoded
            .split(|byte| *byte == b'&')
            .filter(|part| !part.is_empty())
            .count();
        let records = pairs
            .checked_mul(RECORD)
            .ok_or(ServerError::Memory(MemoryError::ArithmeticOverflow))?;
        for _ in 0..pairs {
            output
                .extend_from_slice(&[0; RECORD])
                .map_err(ServerError::Memory)?;
        }
        let mut offset = 0;
        visit_url_encoded_component_pairs(encoded, reject_raw_semicolons, |key, value| {
            let start = output.len() - records;
            append_component(&mut output, key)?;
            let middle = output.len() - records;
            append_component(&mut output, value)?;
            let end = output.len() - records;
            let index = offset / RECORD;
            let destination = output
                .as_mut_slice()
                .get_mut(offset..offset + RECORD)
                .ok_or(ServerError::Memory(MemoryError::InvalidRange))?;
            let (words, _) = destination.as_chunks_mut::<WORD>();
            for (word, number) in words.iter_mut().zip([start, middle, end, index]) {
                word.copy_from_slice(&number.to_ne_bytes());
            }
            offset += RECORD;
            Ok(())
        })?;

        let (table, values) = output.as_mut_slice().split_at_mut(records);
        let (table, _) = table.as_chunks_mut::<RECORD>();
        table.sort_unstable_by(|left, right| {
            field_bytes(left, values, false)
                .cmp(&field_bytes(right, values, false))
                .then_with(|| word(left, 3).cmp(&word(right, 3)))
        });
        let form = Self {
            bytes: BufferView::new(output.share()),
            records,
        };
        form.check(policy)?;
        Ok(form)
    }

    pub(super) fn try_clone(&self) -> Result<Self, ServerError> {
        Ok(Self {
            bytes: self.bytes.try_clone().map_err(ServerError::Memory)?,
            records: self.records,
        })
    }

    pub(super) fn pairs(&self) -> impl Iterator<Item = (&str, &str)> {
        let (table, values) = self.bytes.as_ref().split_at(self.records);
        let (table, _) = table.as_chunks::<RECORD>();
        // Parsing validates and initializes every range before freezing this view.
        table.iter().filter_map(move |record| {
            Some((field(record, values, false)?, field(record, values, true)?))
        })
    }

    fn check(&self, policy: FormPolicy) -> Result<(), ServerError> {
        enum Violation<'a> {
            Count(&'a [u8]),
            Length(&'a [u8]),
        }
        let (table, values) = self.bytes.as_ref().split_at(self.records);
        let (table, _) = table.as_chunks::<RECORD>();
        let mut records = table
            .iter()
            .filter_map(|record| {
                Some((
                    field_bytes(record, values, false)?,
                    field_bytes(record, values, true)?,
                ))
            })
            .peekable();
        let mut distinct = 0_usize;
        let mut first_violation: Option<Violation<'_>> = None;
        let overlong = |value: &[u8]| {
            let length = match policy.values.unit {
                TextUnit::Bytes => value.len(),
                TextUnit::Scalars => value
                    .iter()
                    .filter(|byte| (**byte & 0b1100_0000) != 0b1000_0000)
                    .count(),
            };
            length > policy.values.length.get()
        };
        while let Some((name, value)) = records.next() {
            distinct += 1;
            if distinct > policy.fields.get() {
                return Err(ServerError::Limit("form fields".into()));
            }
            if first_violation.is_some() {
                while records.next_if(|(next, _)| *next == name).is_some() {}
                continue;
            }
            let mut count = 1_usize;
            let mut invalid_length = overlong(value);
            while let Some((_, value)) = records.next_if(|(next, _)| *next == name) {
                count += 1;
                if !invalid_length && overlong(value) {
                    invalid_length = true;
                }
            }
            if count > policy.values.count.get() {
                first_violation = Some(Violation::Count(name));
            } else if invalid_length {
                first_violation = Some(Violation::Length(name));
            }
        }
        match first_violation {
            None => Ok(()),
            Some(Violation::Count(name)) => {
                let name = std::str::from_utf8(name).map_err(|_| invalid_utf8())?;
                Err(ServerError::Limit(format!("{name} count")))
            }
            Some(Violation::Length(name)) => {
                let name = std::str::from_utf8(name).map_err(|_| invalid_utf8())?;
                Err(ServerError::Limit(format!("{name} length")))
            }
        }
    }
}

fn invalid_utf8() -> ServerError {
    ServerError::Invalid("form UTF-8".into())
}

const fn hex_digit(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

fn append_component(output: &mut BufferLease<'static>, raw: &[u8]) -> Result<(), ServerError> {
    let start = output.len();
    let mut rest = raw;
    let mut had_percent = false;
    while !rest.is_empty() {
        let Some(offset) = rest.iter().position(|byte| matches!(byte, b'+' | b'%')) else {
            output
                .extend_from_slice(rest)
                .map_err(ServerError::Memory)?;
            break;
        };
        let (literal, tail) = rest.split_at(offset);
        if !literal.is_empty() {
            output
                .extend_from_slice(literal)
                .map_err(ServerError::Memory)?;
        }
        match tail {
            [b'+', after @ ..] => {
                output
                    .extend_from_slice(b" ")
                    .map_err(ServerError::Memory)?;
                rest = after;
            }
            [b'%', high, low, after @ ..] => {
                let high = hex_digit(*high)
                    .ok_or_else(|| ServerError::Invalid("percent encoding".into()))?;
                let low = hex_digit(*low)
                    .ok_or_else(|| ServerError::Invalid("percent encoding".into()))?;
                output
                    .extend_from_slice(&[high * 16 + low])
                    .map_err(ServerError::Memory)?;
                had_percent = true;
                rest = after;
            }
            [b'%', ..] => {
                return Err(ServerError::Invalid("percent encoding".into()));
            }
            _ => break,
        }
    }
    if had_percent {
        let (_, decoded) = output.as_slice().split_at(start);
        std::str::from_utf8(decoded).map_err(|_| invalid_utf8())?;
    }
    Ok(())
}

fn word(record: &[u8; RECORD], index: usize) -> Option<usize> {
    let (words, _) = record.as_chunks::<WORD>();
    words.get(index).copied().map(usize::from_ne_bytes)
}

fn field_bytes<'a>(record: &[u8; RECORD], values: &'a [u8], value: bool) -> Option<&'a [u8]> {
    let start = usize::from(value);
    values.get(word(record, start)?..word(record, start + 1)?)
}

fn field<'a>(record: &[u8; RECORD], values: &'a [u8], value: bool) -> Option<&'a str> {
    std::str::from_utf8(field_bytes(record, values, value)?).ok()
}
