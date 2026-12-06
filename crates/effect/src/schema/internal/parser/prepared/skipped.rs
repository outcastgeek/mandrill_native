//! Byte-only wire scanning; ignored values use the existing prepared stack.
use super::{
    Container, JSON_SYNTAX_AT_BYTE, ManagedContainer, ParseStack, SchemaIssue, SchemaIssueKind,
    SchemaResource, exceeded,
};
use crate::memory::FixedVector;
use crate::schema::{PreparedIssueMemory, schema_issue};

/// Borrowed byte-only JSON scanner whose ignored values retain no nodes, names, or payload bytes.
pub(super) struct WireTokens<'a, 'b> {
    /// Borrowed wire bytes or retained diagnostic text backing for this operation.
    bytes: &'a [u8],
    /// Current byte offset into the borrowed input or emitted comparison target.
    pub(super) offset: usize,
    /// Selected diagnostic backing or pre-admitted issue collection retained for this invocation.
    issues: &'b PreparedIssueMemory,
}

impl<'a, 'b> WireTokens<'a, 'b> {
    /// Creates the typed descriptor or cursor from its supplied owners without invoking deferred child codec callbacks.
    pub(super) const fn new(bytes: &'a [u8], issues: &'b PreparedIssueMemory) -> Self {
        Self {
            bytes,
            offset: 0,
            issues,
        }
    }

    /// Skips JSON whitespace and borrows the next significant input byte without consuming it.
    pub(super) fn byte(&mut self) -> Option<u8> {
        while matches!(self.peek(), Some(b' ' | b'\n' | b'\r' | b'\t')) {
            self.offset += 1;
        }
        self.peek()
    }

    /// Returns the byte at the current cursor position without skipping whitespace or advancing.
    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.offset).copied()
    }

    /// Constructs a syntax issue at the current byte offset using the selected native or prepared text backing.
    pub(super) fn syntax(&self) -> SchemaIssue {
        match schema_issue::format_diagnostic_text(
            Some(self.issues),
            format_args!("{JSON_SYNTAX_AT_BYTE}{}", self.offset),
        ) {
            Ok(detail) => SchemaIssue::new(SchemaIssueKind::PreparedJsonSyntax { detail }),
            Err(issue) => issue,
        }
    }

    /// Scans one complete quoted token and returns its original input slice before decoded-text construction.
    pub(super) fn string_token(&mut self) -> Result<&'a str, SchemaIssue> {
        let start = self.offset;
        self.skip_string()?;
        self.text(start)
    }

    /// Borrows a checked UTF-8 span from the retained input or document text backing.
    fn text(&self, start: usize) -> Result<&'a str, SchemaIssue> {
        let bytes = self
            .bytes
            .get(start..self.offset)
            .ok_or_else(|| self.syntax())?;
        std::str::from_utf8(bytes).map_err(|_| self.syntax())
    }

    /// Validates and borrows one scalar token prefix while advancing the wire cursor.
    pub(super) fn scalar_prefix(&mut self, head: u8) -> Result<&'a str, SchemaIssue> {
        let start = self.offset;
        self.skip_scalar(head)?;
        self.text(start)
    }

    /// Consumes a JSON keyword or complete numeric token without retaining a representation node.
    fn skip_scalar(&mut self, head: u8) -> Result<(), SchemaIssue> {
        let ident: &[u8] = match head {
            b'n' => b"null",
            b't' => b"true",
            b'f' => b"false",
            b'-' | b'0'..=b'9' => return self.number(),
            _ => return Err(self.syntax()),
        };
        if !self
            .bytes
            .get(self.offset..)
            .is_some_and(|rest| rest.starts_with(ident))
        {
            return Err(self.syntax());
        }
        self.offset += ident.len();
        Ok(())
    }

    // One NUMBER scanner serves retained prefixes and ignored values.
    /// Checks JSON number grammar in borrowed bytes without rounding or allocating a numeric value.
    fn number(&mut self) -> Result<(), SchemaIssue> {
        if self.peek() == Some(b'-') {
            self.offset += 1;
        }
        match self.peek() {
            Some(b'0') => {
                self.offset += 1;
                if self.peek().is_some_and(|b| b.is_ascii_digit()) {
                    return Err(self.syntax());
                }
            }
            Some(b'1'..=b'9') => self.digits()?,
            _ => return Err(self.syntax()),
        }
        if self.peek() == Some(b'.') {
            self.offset += 1;
            self.digits()?;
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            self.offset += 1;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.offset += 1;
            }
            self.digits()?;
        }
        Ok(())
    }

    /// Consumes one or more ASCII digits, refusing an empty required digit sequence.
    fn digits(&mut self) -> Result<(), SchemaIssue> {
        let start = self.offset;
        while self.peek().is_some_and(|b| b.is_ascii_digit()) {
            self.offset += 1;
        }
        if start == self.offset {
            Err(self.syntax())
        } else {
            Ok(())
        }
    }

    // Validate JSON controls/escapes/hex, not raw UTF-8 or surrogate pairing.
    /// Checks quoted-string controls, escapes, and hex digits without retaining text; full UTF-8/surrogate decoding belongs to retained strings.
    fn skip_string(&mut self) -> Result<(), SchemaIssue> {
        if self.peek() != Some(b'"') {
            return Err(self.syntax());
        }
        self.offset += 1;
        loop {
            let byte = self.peek().ok_or_else(|| self.syntax())?;
            self.offset += 1;
            match byte {
                b'"' => return Ok(()),
                b'\\' => {
                    let escape = self.peek().ok_or_else(|| self.syntax())?;
                    self.offset += 1;
                    match escape {
                        b'"' | b'\\' | b'/' | b'b' | b'f' | b'n' | b'r' | b't' => {}
                        b'u' => {
                            for _ in 0..4 {
                                if !self.peek().is_some_and(|b| b.is_ascii_hexdigit()) {
                                    return Err(self.syntax());
                                }
                                self.offset += 1;
                            }
                        }
                        _ => return Err(self.syntax()),
                    }
                }
                0..=0x1f => return Err(self.syntax()),
                _ => {}
            }
        }
    }

    /// No values, keys, or additional backing are retained. Scratch is cleared
    /// on every exit; physical stack refusal is Memory, logical nesting is Depth.
    pub(super) fn skip_value(
        &mut self,
        stack: &mut FixedVector<'static, ManagedContainer>,
        absolute_depth: usize,
        max_depth: usize,
    ) -> Result<(), SchemaIssue> {
        stack.clear();
        let result = self.skip_inner(stack, absolute_depth, max_depth);
        stack.clear();
        result
    }

    /// Iteratively validates an ignored value using the existing prepared container stack and logical absolute-depth bound.
    fn skip_inner(
        &mut self,
        stack: &mut FixedVector<'static, ManagedContainer>,
        absolute_depth: usize,
        max_depth: usize,
    ) -> Result<(), SchemaIssue> {
        // Scratch-only fields encode grammar: 0 initial, 1 after comma,
        // 2 after value. Parent state is advanced before entering a child.
        loop {
            let mut head = self.byte().ok_or_else(|| self.syntax())?;
            if let Some(frame) = stack.as_mut_slice().last_mut() {
                let (object, state) = match frame {
                    Container::Array { values, .. } => (false, values),
                    Container::Object { fields, .. } => (true, fields),
                };
                let close = if object { b'}' } else { b']' };
                if head == close && *state != 1 {
                    self.offset += 1;
                    stack.pop();
                    if stack.is_empty() {
                        return Ok(());
                    }
                    continue;
                }
                if *state == 2 {
                    if head != b',' {
                        return Err(self.syntax());
                    }
                    self.offset += 1;
                    *state = 1;
                    continue;
                }
                if object {
                    self.skip_string()?;
                    if self.byte() != Some(b':') {
                        return Err(self.syntax());
                    }
                    self.offset += 1;
                    head = self.byte().ok_or_else(|| self.syntax())?;
                }
                *state = 2;
            }
            if absolute_depth
                .checked_add(stack.len())
                .is_none_or(|d| d > max_depth)
            {
                return Err(exceeded(SchemaResource::Depth));
            }
            let frame = match head {
                b'[' => Some(Container::Array {
                    values: 0,
                    need_value: true,
                    may_end: true,
                }),
                b'{' => Some(Container::Object {
                    fields: 0,
                    key: None,
                    need_key: true,
                    may_end: true,
                    count: 0,
                }),
                b'"' => {
                    self.skip_string()?;
                    None
                }
                _ => {
                    self.skip_scalar(head)?;
                    None
                }
            };
            if let Some(frame) = frame {
                self.offset += 1;
                stack.push(frame).map_err(|_| {
                    SchemaIssue::new(SchemaIssueKind::Memory(crate::memory::MemoryError::NoSlot))
                })?;
            } else if stack.is_empty() {
                return Ok(());
            }
        }
    }
}
