//! Writes iterable HTML attributes into Maud-generated slots without leaving sentinel markup.

use std::cell::{Cell, RefCell};

use maud::{Markup, PreEscaped, Render};

/// Tracks the one pending closing quote written by Maud for a generated slot.
#[derive(Default)]
pub struct AttributeSlots {
    /// Output offset of the closing slot quote to remove before the next write.
    pending_quote: Cell<Option<usize>>,
}

impl AttributeSlots {
    #[must_use]
    /// Consumes the iterable once when rendered, escaping each string value as HTML.
    pub const fn spread<I>(&self, attributes: I) -> Spread<'_, I> {
        Spread {
            slots: self,
            attributes: RefCell::new(Some(attributes)),
        }
    }

    #[must_use]
    /// Consumes the iterable once using each value's own Maud rendering implementation.
    pub const fn spread_rendered<I>(&self, attributes: I) -> RenderedSpread<'_, I> {
        RenderedSpread {
            slots: self,
            attributes: RefCell::new(Some(attributes)),
        }
    }

    /// Removes the final synthetic slot quote and returns the completed markup.
    pub fn finish(self, markup: Markup) -> Markup {
        let mut output = markup.into_string();
        self.remove_pending_quote(&mut output);
        PreEscaped(output)
    }

    /// Retires a recorded quote before subsequent output changes its offset.
    fn remove_pending_quote(&self, output: &mut String) {
        if let Some(offset) = self.pending_quote.take() {
            debug_assert_eq!(output.as_bytes().get(offset), Some(&b'"'));
            output.remove(offset);
        }
    }
}

/// Maud renders this in place, between the surrounding named attributes.
pub struct Spread<'a, I> {
    /// Shared quote bookkeeping for all spreads in this template expansion.
    slots: &'a AttributeSlots,
    /// Iterable retained until the first render; subsequent renders emit nothing.
    attributes: RefCell<Option<I>>,
}

impl<I, N, V> Render for Spread<'_, I>
where
    I: IntoIterator<Item = (N, V)>,
    N: AsRef<str>,
    V: AsRef<str>,
{
    /// Appends this borrowed value or spread to Maud's output buffer.
    fn render_to(&self, output: &mut String) {
        render_attributes(
            self.slots,
            self.attributes.borrow_mut().take(),
            output,
            |value: V, output| value.as_ref().render_to(output),
        );
    }
}

/// The same attribute writer with values that render borrowed/formatted fragments.
pub struct RenderedSpread<'a, I> {
    /// Shared quote bookkeeping for all spreads in this template expansion.
    slots: &'a AttributeSlots,
    /// Iterable retained until the first render; subsequent renders emit nothing.
    attributes: RefCell<Option<I>>,
}
impl<I, N, V> Render for RenderedSpread<'_, I>
where
    I: IntoIterator<Item = (N, V)>,
    N: AsRef<str>,
    V: Render,
{
    /// Appends this borrowed value or spread to Maud's output buffer.
    fn render_to(&self, output: &mut String) {
        render_attributes(
            self.slots,
            self.attributes.borrow_mut().take(),
            output,
            |value: V, output| value.render_to(output),
        );
    }
}
/// Writes a non-empty attribute iterable into Maud's optional `s=[...]` slot without `String::remove`.
pub struct NonEmptySpread<I: IntoIterator> {
    /// First peeked item and remaining iterator; consumed once on render.
    state: Cell<Option<(I::Item, I::IntoIter)>>,
}

#[must_use]
/// Peeks the first attribute from an iterable; returns `None` when empty so Maud emits nothing.
pub fn spread_opt<I, N, V>(attributes: I) -> Option<NonEmptySpread<I>>
where
    I: IntoIterator<Item = (N, V)>,
    N: AsRef<str>,
    V: AsRef<str>,
{
    let mut iter = attributes.into_iter();
    let first = iter.next()?;
    Some(NonEmptySpread {
        state: Cell::new(Some((first, iter))),
    })
}

impl<I, N, V> Render for NonEmptySpread<I>
where
    I: IntoIterator<Item = (N, V)>,
    N: AsRef<str>,
    V: AsRef<str>,
{
    /// Appends this non-empty attribute spread directly to Maud's output buffer.
    fn render_to(&self, output: &mut String) {
        render_non_empty_attributes(self.state.take(), output, |value: V, buf| {
            value.as_ref().render_to(buf);
        });
    }
}

/// Writes a non-empty attribute iterable whose values implement `maud::Render` into `s=[...]`.
pub struct NonEmptyRenderedSpread<I: IntoIterator> {
    /// First peeked item and remaining iterator; consumed once on render.
    state: Cell<Option<(I::Item, I::IntoIter)>>,
}

#[must_use]
/// Peeks the first attribute from an iterable using each value's `maud::Render` implementation.
pub fn spread_rendered_opt<I, N, V>(attributes: I) -> Option<NonEmptyRenderedSpread<I>>
where
    I: IntoIterator<Item = (N, V)>,
    N: AsRef<str>,
    V: Render,
{
    let mut iter = attributes.into_iter();
    let first = iter.next()?;
    Some(NonEmptyRenderedSpread {
        state: Cell::new(Some((first, iter))),
    })
}

impl<I, N, V> Render for NonEmptyRenderedSpread<I>
where
    I: IntoIterator<Item = (N, V)>,
    N: AsRef<str>,
    V: Render,
{
    /// Appends this non-empty rendered attribute spread directly to Maud's output buffer.
    fn render_to(&self, output: &mut String) {
        render_non_empty_attributes(self.state.take(), output, |value: V, buf| {
            value.render_to(buf);
        });
    }
}

/// Validates an HTML attribute name and writes ` name="` into `output` in one fused pass.
///
/// Panics when `name` is empty or contains HTML delimiters, whitespace, or control characters.
fn write_attribute_open(name: &str, output: &mut String) {
    let mut has_amp = false;
    let mut has_non_ascii = false;
    let mut valid = !name.is_empty();
    if valid {
        for &byte in name.as_bytes() {
            if byte <= 0x20
                || byte == 0x7F
                || matches!(byte, b'\'' | b'"' | b'<' | b'>' | b'/' | b'=')
            {
                valid = false;
                break;
            }
            if byte == b'&' {
                has_amp = true;
            } else if byte >= 0x80 {
                has_non_ascii = true;
            }
        }
        if valid && has_non_ascii {
            valid = !name
                .chars()
                .any(|character| character.is_whitespace() || character.is_control());
        }
    }
    assert!(
        valid,
        "invalid HTML attribute name in Maud attribute spread"
    );
    output.push(' ');
    if has_amp {
        let mut rest = name;
        while let Some((before, after)) = rest.split_once('&') {
            output.push_str(before);
            output.push_str("&amp;");
            rest = after;
        }
        output.push_str(rest);
    } else {
        output.push_str(name);
    }
    output.push_str("=\"");
}

/// Replaces Maud's optional ` s="` prefix with validated attributes, letting Maud close the final quote.
fn render_non_empty_attributes<It, N, V>(
    state: Option<((N, V), It)>,
    output: &mut String,
    render: impl Fn(V, &mut String),
) where
    It: Iterator<Item = (N, V)>,
    N: AsRef<str>,
{
    let Some(((first_name, first_value), rest)) = state else {
        return;
    };
    let prefix = " s=\"";
    assert!(output.ends_with(prefix), "unexpected Maud attribute slot");
    output.truncate(output.len() - prefix.len());
    write_attribute_open(first_name.as_ref(), output);
    render(first_value, output);
    for (name, value) in rest {
        output.push('"');
        write_attribute_open(name.as_ref(), output);
        render(value, output);
    }
}

/// Replaces the sentinel slot with validated names and rendered, quoted values.
///
/// Panics when the slot prefix is absent or a name contains HTML delimiters,
/// whitespace, or control characters. Duplicate names retain iterator order.
fn render_attributes<I, N, V>(
    slots: &AttributeSlots,
    attributes: Option<I>,
    output: &mut String,
    render: impl Fn(V, &mut String),
) where
    I: IntoIterator<Item = (N, V)>,
    N: AsRef<str>,
{
    let Some(attributes) = attributes else {
        return;
    };
    // Maud appends the previous slot's closing quote before calling the next
    // render. Retire it before recording a new offset into the same String.
    slots.remove_pending_quote(output);
    let prefix = " data-web-components-spread=\"";
    assert!(output.ends_with(prefix), "unexpected Maud attribute slot");
    output.truncate(output.len() - prefix.len());
    for (name, value) in attributes {
        write_attribute_open(name.as_ref(), output);
        render(value, output);
        output.push('"');
    }
    slots.pending_quote.set(Some(output.len()));
}

/// Borrows either an existing string attribute or one typed replacement value.
pub enum AttributeValue<'a, V> {
    /// Original string value from the caller's attribute map.
    Existing(/** Borrowed attribute value delegated to its rendering implementation. */ &'a str),
    /// Replacement value rendered without converting it to an owned string.
    Borrowed(/** Borrowed attribute value delegated to its rendering implementation. */ &'a V),
}
impl<V: Render> Render for AttributeValue<'_, V> {
    /// Appends this borrowed value or spread to Maud's output buffer.
    fn render_to(&self, output: &mut String) {
        match self {
            Self::Existing(value) => value.render_to(output),
            Self::Borrowed(value) => value.render_to(output),
        }
    }
}
/// Iterates the original map with a matching key removed, then appends the optional replacement.
/// The input map is borrowed and remains unchanged.
pub fn override_attribute<'a, V: Render>(
    attributes: &'a std::collections::BTreeMap<String, String>,
    extra: Option<(&'a str, &'a V)>,
) -> impl Iterator<Item = (&'a str, AttributeValue<'a, V>)> {
    attributes
        .iter()
        .filter(move |(name, _)| extra.is_none_or(|(key, _)| key != name.as_str()))
        .map(|(key, value)| (key.as_str(), AttributeValue::Existing(value.as_str())))
        .chain(
            extra
                .into_iter()
                .map(|(key, value)| (key, AttributeValue::Borrowed(value))),
        )
}

/// Borrows an existing string attribute or a replacement with dynamic rendering.
pub enum BorrowedAttributeValue<'a> {
    /// Original string value from the caller's attribute map.
    Existing(/** Borrowed attribute value delegated to its rendering implementation. */ &'a str),
    /// Replacement value rendered without converting it to an owned string.
    Borrowed(
        /** Borrowed attribute value delegated to its rendering implementation. */ &'a dyn Render,
    ),
}
impl Render for BorrowedAttributeValue<'_> {
    /// Appends this borrowed value or spread to Maud's output buffer.
    fn render_to(&self, output: &mut String) {
        match self {
            Self::Existing(value) => value.render_to(output),
            Self::Borrowed(value) => value.render_to(output),
        }
    }
}
/// Iterates unmatched map entries followed by every replacement in slice order.
/// Existing matching keys are suppressed; duplicate replacement keys are preserved.
pub fn override_attributes<'a>(
    attributes: &'a std::collections::BTreeMap<String, String>,
    extra: &'a [(&'a str, &'a dyn Render)],
) -> impl Iterator<Item = (&'a str, BorrowedAttributeValue<'a>)> {
    attributes
        .iter()
        .filter(move |(key, _)| !extra.iter().any(|(name, _)| key.as_str() == *name))
        .map(|(key, value)| {
            (
                key.as_str(),
                BorrowedAttributeValue::Existing(value.as_str()),
            )
        })
        .chain(
            extra
                .iter()
                .map(|(name, value)| (*name, BorrowedAttributeValue::Borrowed(*value))),
        )
}
