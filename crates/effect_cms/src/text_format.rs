//! Percent-style formatting for explicitly supplied string operands.

use std::fmt;

/// Report whether a Unicode scalar is printable under the quote formatter's class.
fn is_quote_printable(character: char, ascii: bool) -> Result<bool, fmt::Error> {
    static PRINTABLE: std::sync::LazyLock<Result<regex::Regex, regex::Error>> =
        std::sync::LazyLock::new(|| regex::Regex::new(r"^[\p{L}\p{M}\p{N}\p{P}\p{S} ]$"));
    if character.is_ascii() {
        return Ok(character.is_ascii_graphic() || character == ' ');
    }
    if ascii {
        return Ok(false);
    }
    let mut encoded = [0; 4];
    Ok(PRINTABLE
        .as_ref()
        .map_err(|_| fmt::Error)?
        .is_match(character.encode_utf8(&mut encoded)))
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
                if is_quote_printable(c, ascii)? {
                    output.write_char(c)?;
                } else if (c as u32) < 0x20 || c == '\u{7f}' {
                    write!(output, "\\x{:02x}", c as u32)?;
                } else if (c as u32) <= 0xffff {
                    write!(output, "\\u{:04x}", c as u32)?;
                } else {
                    write!(output, "\\U{:08x}", c as u32)?;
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

/// Write the requested number of ASCII spaces or zeroes in bounded chunks.
fn padding(output: &mut dyn fmt::Write, mut count: usize, zero: bool) -> fmt::Result {
    let block = if zero {
        "00000000000000000000000000000000"
    } else {
        "                                "
    };
    while count >= block.len() {
        output.write_str(block)?;
        count -= block.len();
    }
    output.write_str(block.get(..count).ok_or(fmt::Error)?)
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

/// Consume decimal width or index digits, abandoning the remaining cursor for excessive values.
fn number(input: &mut &str) -> Option<usize> {
    let initial = *input;
    let mut value = 0usize;
    while let Some(digit) = input.as_bytes().first().copied().filter(u8::is_ascii_digit) {
        if value > 1_000_000 {
            *input = "";
            return None;
        }
        value = value
            .saturating_mul(10)
            .saturating_add(usize::from(digit - b'0'));
        let _ = next(input);
    }
    (initial.len() != input.len()).then_some(value)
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
    let value = number(&mut digits);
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
    value.get(..end).unwrap_or(value)
}

#[derive(Clone, Copy)]
/// Bit assignments for the supported percent-format modifiers.
enum FormatFlag {
    /// Pad on the right when a width is supplied.
    Left = 1,
    /// Use zeroes for leading width padding.
    Zero = 2,
    /// Request alternate quoting or hexadecimal prefixes.
    Sharp = 4,
    /// Restrict quoted output to ASCII escapes.
    Plus = 8,
    /// Separate hexadecimal bytes with spaces.
    Space = 16,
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
        self.bits & flag as u8 != 0
    }

    /// Add a modifier while preserving previously parsed modifiers.
    const fn insert(&mut self, flag: FormatFlag) {
        self.bits |= flag as u8;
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
pub fn format_one_string(label: &str, language: &str) -> String {
    format_strings(label, &[language])
}

/// Format string operands into an owned string, including diagnostics for malformed directives.
pub fn format_strings(label: &str, arguments: &[&str]) -> String {
    let mut output = String::with_capacity(label.len());
    let _ = write_format_strings(label, arguments, &mut output);
    output
}

/// Format directly into the selected destination, without a temporary quoted,
/// padded, or hexadecimal operand. A finite writer can reject any expansion.
pub fn write_format_strings(
    mut input: &str,
    arguments: &[&str],
    output: &mut dyn fmt::Write,
) -> fmt::Result {
    let mut operand = Operand {
        next: 0,
        reordered: false,
    };
    while !input.is_empty() {
        let Some(percent) = input.find('%') else {
            output.write_str(input)?;
            break;
        };
        if let Some(literal) = input.get(..percent)
            && !literal.is_empty()
        {
            output.write_str(literal)?;
        }
        input = input.get(percent + 1..).unwrap_or_default();
        let flags = Flags::read(&mut input);
        let mut valid = true;
        let mut after_index = index(&mut input, &mut operand, &mut valid, arguments.len());
        let width = if strip(&mut input, '*') {
            operand.next = operand.next.saturating_add(1);
            after_index = false;
            output.write_str("%!(BADWIDTH)")?;
            None
        } else {
            let width = number(&mut input);
            if after_index && width.is_some() {
                valid = false;
            }
            width
        };
        let precision =
            if input.get(1..).is_some_and(|tail| !tail.is_empty()) && strip(&mut input, '.') {
                if after_index {
                    valid = false;
                }
                after_index = index(&mut input, &mut operand, &mut valid, arguments.len());
                if strip(&mut input, '*') {
                    operand.next = operand.next.saturating_add(1);
                    after_index = false;
                    output.write_str("%!(BADPREC)")?;
                    None
                } else {
                    Some(number(&mut input).unwrap_or_default())
                }
            } else {
                None
            };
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
    write_extra_arguments(output, arguments, &operand)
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
    for (index, byte) in argument
        .bytes()
        .take(limit.unwrap_or(usize::MAX))
        .enumerate()
    {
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
