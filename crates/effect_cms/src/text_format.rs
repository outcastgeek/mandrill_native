//! Percent-style formatting for explicitly supplied string operands.

use std::fmt;

/// Typed failure returned when percent-style formatting exceeds a caller-configured bound or cannot write output.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TextFormatError {
    /// A parsed width or precision overflowed `usize` or exceeded the caller-supplied maximum width.
    WidthLimitExceeded {
        /// Maximum width admitted by the caller.
        limit: usize,
    },
    /// The destination writer refused formatted bytes.
    Write(
        /// Underlying formatting error from the destination writer.
        fmt::Error,
    ),
}

impl fmt::Display for TextFormatError {
    /// Render a concise diagnostic describing the formatting refusal.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::WidthLimitExceeded { limit } => {
                write!(formatter, "format width exceeds limit {limit}")
            }
            Self::Write(error) => fmt::Display::fmt(error, formatter),
        }
    }
}

impl std::error::Error for TextFormatError {
    /// Expose the underlying formatting error when writing failed.
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::WidthLimitExceeded { .. } => None,
            Self::Write(error) => Some(error),
        }
    }
}

impl From<fmt::Error> for TextFormatError {
    /// Wrap a destination writer error as a formatting failure.
    fn from(error: fmt::Error) -> Self {
        Self::Write(error)
    }
}

/// Report whether a Unicode scalar is printable under the quote formatter's class.
fn is_quote_printable(character: char, ascii: bool) -> bool {
    if character.is_ascii() {
        return character.is_ascii_graphic() || character == ' ';
    }
    if ascii {
        return false;
    }
    let mut buffer = [b'a'; 5];
    let Some(tail) = buffer.get_mut(1..) else {
        return false;
    };
    let encoded_len = character.encode_utf8(tail).len();
    let Some(slice) = buffer.get(..1 + encoded_len) else {
        return false;
    };
    let Ok(pair) = std::str::from_utf8(slice) else {
        return false;
    };
    let mut escaped = pair.escape_debug();
    let _ = escaped.next();
    escaped.next() == Some(character) && escaped.next().is_none()
}

/// Write a quoted string with escapes, using raw backticks when requested and permitted by its characters.
fn quote(output: &mut dyn fmt::Write, value: &str, ascii: bool, raw: bool) -> fmt::Result {
    if raw
        && value
            .chars()
            .all(|c| c != '`' && c != '\u{feff}' && (c == '\t' || (c >= ' ' && c != '\u{7f}')))
    {
        return write!(output, "`{value}`");
    }
    output.write_char('"')?;
    for c in value.chars() {
        match c {
            '"' => output.write_str("\\\"")?,
            '\\' => output.write_str("\\\\")?,
            '\u{7}' => output.write_str("\\a")?,
            '\u{8}' => output.write_str("\\b")?,
            '\u{c}' => output.write_str("\\f")?,
            '\n' => output.write_str("\\n")?,
            '\r' => output.write_str("\\r")?,
            '\t' => output.write_str("\\t")?,
            '\u{b}' => output.write_str("\\v")?,
            _ => {
                let code = u32::from(c);
                if is_quote_printable(c, ascii) {
                    output.write_char(c)?;
                } else if code < 0x20 || c == '\u{7f}' {
                    write!(output, "\\x{code:02x}")?;
                } else if code <= 0xffff {
                    write!(output, "\\u{code:04x}")?;
                } else {
                    write!(output, "\\U{code:08x}")?;
                }
            }
        }
    }
    output.write_char('"')
}

#[derive(Default)]
/// Formatting sink counting Unicode scalar values with checked arithmetic.
struct CharCount(usize);
impl fmt::Write for CharCount {
    /// Count the supplied Unicode scalars and reject counter overflow.
    fn write_str(&mut self, text: &str) -> fmt::Result {
        self.0 = self.0.checked_add(text.chars().count()).ok_or(fmt::Error)?;
        Ok(())
    }
}

/// Write the requested number of ASCII spaces or zeroes.
fn padding(output: &mut dyn fmt::Write, count: usize, zero: bool) -> fmt::Result {
    let fill = if zero { '0' } else { ' ' };
    for _ in 0..count {
        output.write_char(fill)?;
    }
    Ok(())
}

/// Measure rendered Unicode scalars, then apply left or right padding to the requested width.
fn write_padded(
    output: &mut dyn fmt::Write,
    width: Option<usize>,
    left: bool,
    zero: bool,
    render: impl Fn(&mut dyn fmt::Write) -> fmt::Result,
) -> fmt::Result {
    let Some(width) = width else {
        return render(output);
    };
    let mut size = CharCount::default();
    render(&mut size)?;
    let count = width.saturating_sub(size.0);
    if left {
        render(output)?;
        padding(output, count, false)
    } else {
        padding(output, count, zero)?;
        render(output)
    }
}

/// Consume the next Unicode scalar from a borrowed input cursor.
fn next(input: &mut &str) -> Option<char> {
    let character = input.chars().next()?;
    *input = input.get(character.len_utf8()..)?;
    Some(character)
}

/// Consume the prefix scalar when present and report whether it matched.
fn strip(input: &mut &str, prefix: char) -> bool {
    input.strip_prefix(prefix).is_some_and(|rest| {
        *input = rest;
        true
    })
}

/// Consume decimal digits for an argument index using checked arithmetic.
fn parse_index_number(input: &mut &str) -> Option<usize> {
    let initial = *input;
    let mut value = 0usize;
    while let Some(digit) = input.as_bytes().first().copied().filter(u8::is_ascii_digit) {
        value = value
            .checked_mul(10)?
            .checked_add(usize::from(digit - b'0'))?;
        let _ = next(input);
    }
    (initial.len() != input.len()).then_some(value)
}

/// Consume zero or more decimal digits up to `max_value`, reporting whether any digit was read.
fn parse_bounded_digits(
    input: &mut &str,
    max_value: usize,
) -> Result<(usize, bool), TextFormatError> {
    let initial = *input;
    let mut value = 0usize;
    while let Some(digit) = input.as_bytes().first().copied().filter(u8::is_ascii_digit) {
        value = value
            .checked_mul(10)
            .and_then(|scaled| scaled.checked_add(usize::from(digit - b'0')))
            .ok_or(TextFormatError::WidthLimitExceeded { limit: max_value })?;
        if value > max_value {
            return Err(TextFormatError::WidthLimitExceeded { limit: max_value });
        }
        let _ = next(input);
    }
    Ok((value, initial.len() != input.len()))
}

/// Consume decimal width or precision digits and reject overflow or values exceeding `max_value`.
fn parse_bounded_number(
    input: &mut &str,
    max_value: usize,
) -> Result<Option<usize>, TextFormatError> {
    let (value, read_digits) = parse_bounded_digits(input, max_value)?;
    Ok(read_digits.then_some(value))
}

/// Track the next string argument and whether explicit argument indexing has occurred.
struct Operand {
    /// Zero-based index of the next argument consumed by a format verb.
    next: usize,
    /// Whether explicit indexing suppresses the trailing unused-argument diagnostic.
    reordered: bool,
}

/// Consume an optional one-based argument index, updating the operand cursor and index validity.
fn index(input: &mut &str, operand: &mut Operand, valid: &mut bool, count: usize) -> bool {
    if !strip(input, '[') {
        return false;
    }
    operand.reordered = true;
    if input.chars().take(2).count() < 2 {
        *valid = false;
        return false;
    }
    let Some((mut digits, tail)) = input.split_once(']') else {
        *valid = false;
        return false;
    };
    let value = parse_index_number(&mut digits);
    let parsed = value.is_some() && digits.is_empty();
    if let Some(value) = value.filter(|value| parsed && *value > 0 && *value <= count) {
        operand.next = value - 1;
    } else {
        *valid = false;
    }
    *input = tail;
    parsed
}

/// Take at most the requested number of Unicode scalars without splitting UTF-8.
fn precision_prefix(value: &str, precision: Option<usize>) -> &str {
    let Some(limit) = precision else { return value };
    let end = value
        .char_indices()
        .nth(limit)
        .map_or(value.len(), |(start, _)| start);
    value
        .split_at_checked(end)
        .map_or(value, |(prefix, _)| prefix)
}

#[derive(Clone, Copy)]
/// Bit assignments for the supported percent-format modifiers.
enum FormatFlag {
    /// Pad on the right when a width is supplied.
    Left,
    /// Use zeroes for leading width padding.
    Zero,
    /// Request alternate quoting or hexadecimal prefixes.
    Sharp,
    /// Restrict quoted output to ASCII escapes.
    Plus,
    /// Separate hexadecimal bytes with spaces.
    Space,
}

impl FormatFlag {
    /// Return the bit mask representing this modifier.
    const fn bit(self) -> u8 {
        match self {
            Self::Left => 1,
            Self::Zero => 2,
            Self::Sharp => 4,
            Self::Plus => 8,
            Self::Space => 16,
        }
    }
}

#[derive(Default)]
/// Compact set of parsed percent-format modifiers.
struct Flags {
    /// Bitwise union of the selected modifier discriminants.
    bits: u8,
}
impl Flags {
    /// Report whether a modifier is present in the set.
    const fn contains(&self, flag: FormatFlag) -> bool {
        self.bits & flag.bit() != 0
    }

    /// Add a modifier while preserving previously parsed modifiers.
    const fn insert(&mut self, flag: FormatFlag) {
        self.bits |= flag.bit();
    }

    /// Consume supported leading modifier characters, stopping at the first other character.
    fn read(input: &mut &str) -> Self {
        let mut flags = Self::default();
        while let Some(character) = input.chars().next() {
            match character {
                '-' => flags.insert(FormatFlag::Left),
                '0' => flags.insert(FormatFlag::Zero),
                '#' => flags.insert(FormatFlag::Sharp),
                '+' => flags.insert(FormatFlag::Plus),
                ' ' => flags.insert(FormatFlag::Space),
                _ => break,
            }
            let _ = next(input);
        }
        flags
    }
}

/// Format a label with one string operand using the percent-style formatter.
///
/// # Errors
/// Returns [`TextFormatError::WidthLimitExceeded`] when a directive width exceeds `max_width`
/// or overflows `usize`, or [`TextFormatError::Write`] if output formatting fails.
pub fn format_one_string(
    label: &str,
    language: &str,
    max_width: usize,
) -> Result<String, TextFormatError> {
    format_strings(label, &[language], max_width)
}

/// Format string operands into an owned string, including diagnostics for malformed directives.
///
/// # Errors
/// Returns [`TextFormatError::WidthLimitExceeded`] when a directive width exceeds `max_width`
/// or overflows `usize`, or [`TextFormatError::Write`] if output formatting fails.
pub fn format_strings(
    label: &str,
    arguments: &[&str],
    max_width: usize,
) -> Result<String, TextFormatError> {
    let mut output = String::with_capacity(label.len());
    write_format_strings(label, arguments, max_width, &mut output)?;
    Ok(output)
}

/// Format directly into the selected destination, without a temporary quoted,
/// padded, or hexadecimal operand. A finite writer or `max_width` bound rejects oversized expansion.
///
/// # Errors
/// Returns [`TextFormatError::WidthLimitExceeded`] when a parsed width exceeds `max_width`
/// or a width/precision overflows `usize`, or [`TextFormatError::Write`] if `output` rejects a write.
pub fn write_format_strings(
    mut input: &str,
    arguments: &[&str],
    max_width: usize,
    output: &mut dyn fmt::Write,
) -> Result<(), TextFormatError> {
    let mut operand = Operand {
        next: 0,
        reordered: false,
    };
    while !input.is_empty() {
        let Some((literal, rest)) = input.split_once('%') else {
            output.write_str(input)?;
            break;
        };
        if !literal.is_empty() {
            output.write_str(literal)?;
        }
        input = rest;
        let flags = Flags::read(&mut input);
        let mut valid = true;
        let mut after_index = index(&mut input, &mut operand, &mut valid, arguments.len());
        let width = parse_width(
            &mut input,
            &mut operand,
            &mut valid,
            &mut after_index,
            max_width,
            output,
        )?;
        let precision = parse_precision(
            &mut input,
            &mut operand,
            &mut valid,
            &mut after_index,
            arguments.len(),
            output,
        )?;
        if !after_index {
            index(&mut input, &mut operand, &mut valid, arguments.len());
        }
        let Some(verb) = next(&mut input) else {
            output.write_str("%!(NOVERB)")?;
            break;
        };
        if verb == '%' {
            output.write_char('%')?;
            continue;
        }
        if !valid {
            write!(output, "%!{verb}(BADINDEX)")?;
            continue;
        }
        let Some(&argument) = arguments.get(operand.next) else {
            write!(output, "%!{verb}(MISSING)")?;
            continue;
        };
        operand.next += 1;
        write_verb(output, verb, argument, width, precision, &flags)?;
    }
    write_extra_arguments(output, arguments, &operand)?;
    Ok(())
}

/// Parse an optional directive width under the caller's `max_width` limit.
fn parse_width(
    input: &mut &str,
    operand: &mut Operand,
    valid: &mut bool,
    after_index: &mut bool,
    max_width: usize,
    output: &mut dyn fmt::Write,
) -> Result<Option<usize>, TextFormatError> {
    if strip(input, '*') {
        operand.next = operand.next.saturating_add(1);
        *after_index = false;
        output.write_str("%!(BADWIDTH)")?;
        return Ok(None);
    }
    let width = parse_bounded_number(input, max_width)?;
    if *after_index && width.is_some() {
        *valid = false;
    }
    Ok(width)
}

/// Parse an optional directive precision without arbitrary numeric caps.
fn parse_precision(
    input: &mut &str,
    operand: &mut Operand,
    valid: &mut bool,
    after_index: &mut bool,
    argument_count: usize,
    output: &mut dyn fmt::Write,
) -> Result<Option<usize>, TextFormatError> {
    if !(input.get(1..).is_some_and(|tail| !tail.is_empty()) && strip(input, '.')) {
        return Ok(None);
    }
    if *after_index {
        *valid = false;
    }
    *after_index = index(input, operand, valid, argument_count);
    if strip(input, '*') {
        operand.next = operand.next.saturating_add(1);
        *after_index = false;
        output.write_str("%!(BADPREC)")?;
        return Ok(None);
    }
    let (precision, _) = parse_bounded_digits(input, usize::MAX)?;
    Ok(Some(precision))
}

/// Format a single resolved verb operand with width, precision, flags, and unknown-verb wrapping.
fn write_verb(
    output: &mut dyn fmt::Write,
    verb: char,
    argument: &str,
    width: Option<usize>,
    precision: Option<usize>,
    flags: &Flags,
) -> fmt::Result {
    let render = |output: &mut dyn fmt::Write| {
        let text = precision_prefix(argument, precision);
        match verb {
            'v' if !flags.contains(FormatFlag::Sharp) => output.write_str(text),
            'v' => quote(output, text, false, false),
            'q' => quote(
                output,
                text,
                flags.contains(FormatFlag::Plus),
                flags.contains(FormatFlag::Sharp),
            ),
            'T' => output.write_str(precision_prefix("string", precision)),
            'x' | 'X' => write_hex(output, argument, precision, flags, verb == 'x'),
            'w' if flags.contains(FormatFlag::Sharp) => quote(output, text, false, false),
            _ => output.write_str(text),
        }
    };
    let unknown = !matches!(verb, 's' | 'v' | 'q' | 'T' | 'x' | 'X');
    if unknown {
        write!(output, "%!{verb}(string=")?;
    }
    write_padded(
        output,
        width,
        flags.contains(FormatFlag::Left),
        flags.contains(FormatFlag::Zero),
        render,
    )?;
    if unknown {
        output.write_char(')')?;
    }
    Ok(())
}

/// Append unused-argument diagnostics unless explicit argument indexing was used.
fn write_extra_arguments(
    output: &mut dyn fmt::Write,
    arguments: &[&str],
    operand: &Operand,
) -> fmt::Result {
    if let Some(extra) = arguments.get(operand.next..)
        && !operand.reordered
        && !extra.is_empty()
    {
        output.write_str("%!(EXTRA ")?;
        for (index, value) in extra.iter().enumerate() {
            if index > 0 {
                output.write_str(", ")?;
            }
            write!(output, "string={value}")?;
        }
        output.write_char(')')?;
    }
    Ok(())
}

/// Render operand bytes as hexadecimal, applying byte precision, spacing, prefixes, and case.
fn write_hex(
    output: &mut dyn fmt::Write,
    argument: &str,
    limit: Option<usize>,
    flags: &Flags,
    lowercase: bool,
) -> fmt::Result {
    let prefix = if lowercase { "0x" } else { "0X" };
    for (index, byte) in argument.bytes().enumerate() {
        if limit.is_some_and(|maximum| index >= maximum) {
            break;
        }
        if flags.contains(FormatFlag::Space) && index > 0 {
            output.write_char(' ')?;
        }
        if flags.contains(FormatFlag::Sharp) && (flags.contains(FormatFlag::Space) || index == 0) {
            output.write_str(prefix)?;
        }
        if lowercase {
            write!(output, "{byte:02x}")?;
        } else {
            write!(output, "{byte:02X}")?;
        }
    }
    Ok(())
}
