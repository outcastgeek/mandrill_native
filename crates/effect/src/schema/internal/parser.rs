//! Bounded exact JSON parsing and structural checks.
use super::super::{
    DuplicateFields, JsonValue, ParseLimits, ParsePolicy, SchemaErrorMode, SchemaIssue,
    SchemaIssueKind, SchemaResource, UnknownFields,
};
use serde::Serialize;
use std::io::{self, Write};
use std::sync::Arc;

/// Stable text fragment used to format byte-positioned JSON syntax diagnostics.
const JSON_SYNTAX_AT_BYTE: &str = "invalid JSON at byte ";

/// Parser container frame retaining accumulated values and the next permitted grammar transition.
enum Container<A, O, K> {
    /// Ordered array container whose children retain their original positional meaning.
    Array {
        /// Ordered child values or immutable path segments retained by this owner.
        values: A,
        /// Whether the array grammar requires a value before it may close.
        need_value: bool,
        /// Whether the current container grammar permits its closing delimiter.
        may_end: bool,
    },
    /// Named-member object retaining the selected duplicate and member-order policy.
    Object {
        /// Retained object fields or typed field definitions in the selected representation order.
        fields: O,
        /// Pending decoded object key retained until its value is committed.
        key: Option<K>,
        /// Whether the object grammar expects a property name before its next value.
        need_key: bool,
        /// Whether the current container grammar permits its closing delimiter.
        may_end: bool,
        /// Number of children or bytes already charged to this container operation.
        count: usize,
    },
}
/// Borrowed JSON text cursor carrying byte position and selected syntax-diagnostic backing.
struct Tokens<'a, 'b> {
    /// Input text or decoded text backing borrowed or retained by this parser operation.
    text: &'a str,
    /// Current byte offset into the borrowed input or emitted comparison target.
    offset: usize,
    /// Selected ordinary or prepared diagnostic/path storage policy.
    mode: PathMode<'b>,
}
impl<'a> Tokens<'a, '_> {
    /// Advances past JSON whitespace without consuming the next significant token.
    fn whitespace(&mut self) {
        while self
            .text
            .as_bytes()
            .get(self.offset)
            .is_some_and(|byte| matches!(byte, b' ' | b'\n' | b'\r' | b'\t'))
        {
            self.offset += 1;
        }
    }
    /// Skips JSON whitespace and borrows the next significant input byte without consuming it.
    fn byte(&mut self) -> Option<u8> {
        self.whitespace();
        self.text.as_bytes().get(self.offset).copied()
    }
    /// Constructs a syntax issue at the current byte offset using the selected native or prepared text backing.
    fn syntax(&self) -> SchemaIssue {
        match self.mode {
            PathMode::Ordinary => SchemaIssue::new(SchemaIssueKind::JsonSyntax {
                detail: Arc::from(format!("{JSON_SYNTAX_AT_BYTE}{}", self.offset)),
            }),
            PathMode::Prepared(memory) => match super::super::schema_issue::format_diagnostic_text(
                memory,
                format_args!("{JSON_SYNTAX_AT_BYTE}{}", self.offset),
            ) {
                Ok(detail) => SchemaIssue::new(SchemaIssueKind::PreparedJsonSyntax { detail }),
                Err(issue) => issue,
            },
        }
    }
    /// Scans one complete quoted token and returns its original input slice before decoded-text construction.
    fn string_token(&mut self) -> Result<&'a str, SchemaIssue> {
        let start = self.offset;
        self.offset += 1;
        let mut escaped = false;
        while let Some(byte) = self.text.as_bytes().get(self.offset).copied() {
            self.offset += 1;
            if !escaped && byte == b'"' {
                return self
                    .text
                    .get(start..self.offset)
                    .ok_or_else(|| self.syntax());
            }
            if escaped {
                escaped = false;
            } else if byte == b'\\' {
                escaped = true;
            }
        }
        Err(self.syntax())
    }
    /// Decodes quoted text into the selected backend's owned key/text representation.
    fn string<B: Backend>(&mut self, backend: &mut B) -> Result<B::Key, SchemaIssue> {
        let token = self.string_token()?;
        backend.string(token).map_err(|error| match error {
            StringDecodeError::Syntax => self.syntax(),
            StringDecodeError::Sink(issue) => issue,
        })
    }
    /// Parses a non-container token into the selected backend while preserving explicit storage failure versus syntax failure.
    fn scalar<B: Backend>(&mut self, backend: &mut B) -> Result<B::Value, SchemaIssue> {
        if self.byte() == Some(b'"') {
            let value = self.string(backend)?;
            return backend.string_value(value);
        }
        let start = self.offset;
        while self
            .text
            .as_bytes()
            .get(self.offset)
            .is_some_and(|byte| !matches!(byte, b' ' | b'\n' | b'\r' | b'\t' | b',' | b']' | b'}'))
        {
            self.offset += 1;
        }
        let token = self
            .text
            .get(start..self.offset)
            .ok_or_else(|| self.syntax())?;
        backend
            .scalar(token)
            .map_err(|error| error.unwrap_or_else(|| self.syntax()))
    }
}

/// Separates invalid quoted-string syntax from failure of the selected decoded-text sink.
enum StringDecodeError {
    /// Quoted token or wire input violates the required JSON grammar.
    Syntax,
    /// Decoded text could not be accepted by the selected storage sink.
    Sink(
        /** Original structured issue including its selected path and child ownership. */
        SchemaIssue,
    ),
}
// Both ordinary and prepared backends use this decoder after the same complete
// token scan, so syntax errors keep the scanner's end-of-token offset.
/// Decodes JSON escapes and surrogate pairs into the selected fragment sink; syntax and sink failures remain distinct.
fn decode_quoted(
    token: &str,
    mut emit: impl FnMut(&str) -> Result<(), SchemaIssue>,
) -> Result<(), StringDecodeError> {
    /// Reads exactly four hexadecimal digits for a JSON Unicode escape, refusing incomplete or invalid escapes.
    fn hex(chars: &mut std::str::Chars<'_>) -> Result<u16, StringDecodeError> {
        let mut value = 0u16;
        for _ in 0..4 {
            let digit = match chars.next() {
                Some(c @ '0'..='9') => u32::from(c) - u32::from('0'),
                Some(c @ 'a'..='f') => u32::from(c) - u32::from('a') + 10,
                Some(c @ 'A'..='F') => u32::from(c) - u32::from('A') + 10,
                _ => return Err(StringDecodeError::Syntax),
            };
            let digit = u16::try_from(digit).map_err(|_| StringDecodeError::Syntax)?;
            value = (value << 4) | digit;
        }
        Ok(value)
    }
    let inner = token
        .get(1..token.len().saturating_sub(1))
        .ok_or(StringDecodeError::Syntax)?;
    let mut chars = inner.chars();
    while let Some(character) = chars.next() {
        let decoded = match character {
            '\\' => match chars.next() {
                Some('"') => '"',
                Some('\\') => '\\',
                Some('/') => '/',
                Some('b') => '\u{0008}',
                Some('f') => '\u{000c}',
                Some('n') => '\n',
                Some('r') => '\r',
                Some('t') => '\t',
                Some('u') => {
                    let first = hex(&mut chars)?;
                    let code = if (0xd800..=0xdbff).contains(&first) {
                        if chars.next() != Some('\\') || chars.next() != Some('u') {
                            return Err(StringDecodeError::Syntax);
                        }
                        let second = hex(&mut chars)?;
                        if !(0xdc00..=0xdfff).contains(&second) {
                            return Err(StringDecodeError::Syntax);
                        }
                        0x10000 + ((u32::from(first) - 0xd800) << 10) + (u32::from(second) - 0xdc00)
                    } else {
                        u32::from(first)
                    };
                    char::from_u32(code).ok_or(StringDecodeError::Syntax)?
                }
                _ => return Err(StringDecodeError::Syntax),
            },
            value if value <= '\u{001f}' => return Err(StringDecodeError::Syntax),
            value => value,
        };
        let mut bytes = [0u8; 4];
        emit(decoded.encode_utf8(&mut bytes)).map_err(StringDecodeError::Sink)?;
    }
    Ok(())
}
/// Common iterative-parser stack contract over ordinary or fixed prepared backing.
trait ParseStack<T> {
    /// Appends one admitted value/frame to its selected backing; bounded refusal remains a structured memory issue.
    fn push(&mut self, value: T) -> Result<(), SchemaIssue>;
    /// Takes the newest parser/traversal frame, leaving earlier container state intact.
    fn pop(&mut self) -> Option<T>;
    /// Borrows the active top parser frame to advance its grammar state in place.
    fn last_mut(&mut self) -> Option<&mut T>;
    /// Returns the number of retained frames or entries without changing their ownership.
    fn len(&self) -> usize;
    /// Borrows retained values in their existing order for the lifetime of this owner.
    fn as_slice(&self) -> &[T];
}
impl<T> ParseStack<T> for Vec<T> {
    /// Appends one admitted value/frame to its selected backing; bounded refusal remains a structured memory issue.
    fn push(&mut self, value: T) -> Result<(), SchemaIssue> {
        Self::push(self, value);
        Ok(())
    }
    /// Takes the newest parser/traversal frame, leaving earlier container state intact.
    fn pop(&mut self) -> Option<T> {
        Self::pop(self)
    }
    /// Borrows the active top parser frame to advance its grammar state in place.
    fn last_mut(&mut self) -> Option<&mut T> {
        self.as_mut_slice().last_mut()
    }
    /// Returns the number of retained frames or entries without changing their ownership.
    fn len(&self) -> usize {
        Self::len(self)
    }
    /// Borrows retained values in their existing order for the lifetime of this owner.
    fn as_slice(&self) -> &[T] {
        Self::as_slice(self)
    }
}
impl<T> ParseStack<T> for &mut crate::memory::FixedVector<'static, T> {
    /// Appends one admitted value/frame to its selected backing; bounded refusal remains a structured memory issue.
    fn push(&mut self, value: T) -> Result<(), SchemaIssue> {
        crate::memory::FixedVector::push(self, value).map_err(|_| {
            SchemaIssue::new(SchemaIssueKind::Memory(crate::memory::MemoryError::NoSlot))
        })
    }
    /// Takes the newest parser/traversal frame, leaving earlier container state intact.
    fn pop(&mut self) -> Option<T> {
        crate::memory::FixedVector::pop(self)
    }
    /// Borrows the active top parser frame to advance its grammar state in place.
    fn last_mut(&mut self) -> Option<&mut T> {
        self.as_mut_slice().last_mut()
    }
    /// Returns the number of retained frames or entries without changing their ownership.
    fn len(&self) -> usize {
        crate::memory::FixedVector::len(self)
    }
    /// Borrows retained values in their existing order for the lifetime of this owner.
    fn as_slice(&self) -> &[T] {
        crate::memory::FixedVector::as_slice(self)
    }
}
/// Representation operations used by the same bounded JSON grammar for native and managed storage.
trait Backend {
    /// Backend-owned encoded value representation.
    type Value;
    /// Backend-owned decoded object key or string text.
    type Key;
    /// Backend array accumulator holding parsed children.
    type Array;
    /// Backend object accumulator holding named children.
    type Object;
    /// Decodes quoted text into the selected backend's owned key/text representation.
    fn string(&mut self, token: &str) -> Result<Self::Key, StringDecodeError>;
    /// Turns an owned decoded key/text representation into a JSON string node without rescanning its token.
    fn string_value(&mut self, value: Self::Key) -> Result<Self::Value, SchemaIssue>;
    /// Parses a non-container token into the selected backend while preserving explicit storage failure versus syntax failure.
    fn scalar(&mut self, token: &str) -> Result<Self::Value, Option<SchemaIssue>>;
    /// Starts an empty array accumulator in the selected backend.
    fn array(&mut self) -> Result<Self::Array, SchemaIssue>;
    /// Starts an empty object accumulator in the selected backend.
    fn object(&mut self) -> Result<Self::Object, SchemaIssue>;
    /// Returns the retained child count used for logical collection-width admission.
    fn array_len(&self, array: &Self::Array) -> Result<usize, SchemaIssue>;
    /// Adds one parsed child after width admission, transferring its ownership into the parent array.
    fn array_push(
        &mut self,
        array: &mut Self::Array,
        value: Self::Value,
    ) -> Result<(), SchemaIssue>;
    /// Applies duplicate-member policy and transfers a parsed named child into the retained object.
    fn object_insert(
        &mut self,
        object: &mut Self::Object,
        key: Self::Key,
        value: Self::Value,
        policy: DuplicateFields,
        mode: PathMode<'_>,
    ) -> Result<(), SchemaIssue>;
    /// Completes the backend array accumulator as one owned encoded value.
    fn array_value(&mut self, array: Self::Array) -> Result<Self::Value, SchemaIssue>;
    /// Completes the backend object accumulator as one owned encoded value.
    fn object_value(&mut self, object: Self::Object) -> Result<Self::Value, SchemaIssue>;
    /// Borrows a decoded object key so equality/path checks do not require another string owner.
    fn key_text<'a>(&'a self, key: &'a Self::Key) -> Result<&'a str, SchemaIssue>;
}
/// Ordinary JSON backend enforcing collection width through the shared parser state machine.
struct Ordinary;
impl Backend for Ordinary {
    /// Backend-owned encoded value representation.
    type Value = JsonValue;
    /// Backend-owned decoded object key or string text.
    type Key = String;
    /// Backend array accumulator holding parsed children.
    type Array = Vec<JsonValue>;
    /// Backend object accumulator holding named children.
    type Object = serde_json::Map<String, JsonValue>;
    /// Decodes quoted text into the selected backend's owned key/text representation.
    fn string(&mut self, token: &str) -> Result<String, StringDecodeError> {
        let mut output = String::new();
        decode_quoted(token, |text| {
            output.push_str(text);
            Ok(())
        })?;
        Ok(output)
    }
    /// Turns an owned decoded key/text representation into a JSON string node without rescanning its token.
    fn string_value(&mut self, value: String) -> Result<JsonValue, SchemaIssue> {
        Ok(JsonValue::String(value))
    }
    /// Parses a non-container token into the selected backend while preserving explicit storage failure versus syntax failure.
    fn scalar(&mut self, token: &str) -> Result<JsonValue, Option<SchemaIssue>> {
        match token {
            "null" => Ok(JsonValue::Null),
            "true" => Ok(JsonValue::Bool(true)),
            "false" => Ok(JsonValue::Bool(false)),
            _ => token
                .parse::<serde_json::Number>()
                .map(JsonValue::Number)
                .map_err(|_| None),
        }
    }
    /// Starts an empty array accumulator in the selected backend.
    fn array(&mut self) -> Result<Self::Array, SchemaIssue> {
        Ok(Vec::new())
    }
    /// Starts an empty object accumulator in the selected backend.
    fn object(&mut self) -> Result<Self::Object, SchemaIssue> {
        Ok(serde_json::Map::new())
    }
    /// Returns the retained child count used for logical collection-width admission.
    fn array_len(&self, array: &Self::Array) -> Result<usize, SchemaIssue> {
        Ok(array.len())
    }
    /// Adds one parsed child after width admission, transferring its ownership into the parent array.
    fn array_push(&mut self, array: &mut Self::Array, value: JsonValue) -> Result<(), SchemaIssue> {
        array.push(value);
        Ok(())
    }
    /// Applies duplicate-member policy and transfers a parsed named child into the retained object.
    fn object_insert(
        &mut self,
        object: &mut Self::Object,
        key: String,
        value: JsonValue,
        policy: DuplicateFields,
        _mode: PathMode<'_>,
    ) -> Result<(), SchemaIssue> {
        let duplicate = object.contains_key(&key);
        if duplicate && policy == DuplicateFields::Reject {
            return Err(SchemaIssue::new(SchemaIssueKind::DuplicateField(
                key.into(),
            )));
        }
        if !duplicate || policy == DuplicateFields::KeepLast {
            object.insert(key, value);
        }
        Ok(())
    }
    /// Completes the backend array accumulator as one owned encoded value.
    fn array_value(&mut self, array: Self::Array) -> Result<JsonValue, SchemaIssue> {
        Ok(JsonValue::Array(array))
    }
    /// Completes the backend object accumulator as one owned encoded value.
    fn object_value(&mut self, object: Self::Object) -> Result<JsonValue, SchemaIssue> {
        Ok(JsonValue::Object(object))
    }
    /// Borrows a decoded object key so equality/path checks do not require another string owner.
    fn key_text<'a>(&'a self, key: &'a String) -> Result<&'a str, SchemaIssue> {
        Ok(key)
    }
}
/// Parse a complete JSON input under the selected parsing policy.
pub fn parse_json(text: &str, policy: ParsePolicy) -> Result<JsonValue, SchemaIssue> {
    let value = parse_machine(text, policy, &mut Ordinary, Vec::new(), PathMode::Ordinary)?;
    check_limits(&value, &policy.limits)?;
    Ok(value)
}
#[derive(Clone, Copy)]
/// Selects native or prepared field-name ownership when decorating parser issues.
enum PathMode<'a> {
    /// Native ownership or allocation backend preserving ordinary behavior.
    Ordinary,
    /// Caller-provisioned counted backing whose capacity and lifetime remain explicit.
    Prepared(
        /** Caller-provisioned counted backing whose capacity and lifetime remain explicit. */
        Option<&'a super::super::PreparedIssueMemory>,
    ),
}
impl PathMode<'_> {
    /// Constructs a field path segment using the selected native or prepared text ownership.
    fn field(self, name: &str) -> Result<super::super::IssueSegment, SchemaIssue> {
        match self {
            Self::Ordinary => Ok(super::super::IssueSegment::Field(name.into())),
            Self::Prepared(memory) => {
                super::super::schema_issue::format_diagnostic_text(memory, format_args!("{name}"))
                    .map(super::super::IssueSegment::PreparedField)
            }
        }
    }
}
/// Decorates the issue with the current traversal path while preserving the selected issue-storage refusal.
fn locate<B: Backend>(
    mut issue: SchemaIssue,
    stack: &[Container<B::Array, B::Object, B::Key>],
    backend: &B,
    mode: PathMode<'_>,
) -> SchemaIssue {
    for container in stack.iter().rev() {
        let segment = match container {
            Container::Array { values, .. } => match backend.array_len(values) {
                Ok(len) => Some(super::super::IssueSegment::Index(len)),
                Err(error) => {
                    issue = error;
                    continue;
                }
            },
            Container::Object {
                key: Some(name), ..
            } => match backend.key_text(name) {
                Ok(name) => match mode.field(name) {
                    Ok(segment) => Some(segment),
                    Err(error) => {
                        return if super::super::prepared_json_validation::physical_cause(&issue)
                            .is_some()
                        {
                            issue
                        } else {
                            error
                        };
                    }
                },
                Err(error) => {
                    issue = error;
                    continue;
                }
            },
            Container::Object { key: None, .. } => None,
        };
        if let Some(segment) = segment {
            match mode {
                PathMode::Ordinary => issue = issue.at(segment),
                PathMode::Prepared(memory) => {
                    let (next, refused) = super::super::parse_context::selected_issue_at_control(
                        memory, issue, segment,
                    );
                    issue = next;
                    if refused {
                        break;
                    }
                }
            }
        }
    }
    issue
}
/// Advances the array grammar through a value, comma, or closing bracket using the shared backend.
fn consume_array_token<B: Backend, S: ParseStack<Container<B::Array, B::Object, B::Key>>>(
    byte: u8,
    tokens: &mut Tokens<'_, '_>,
    backend: &mut B,
    stack: &mut S,
    completed: &mut Option<B::Value>,
) -> Result<bool, SchemaIssue> {
    match stack.last_mut() {
        Some(Container::Array {
            need_value: false, ..
        }) => {
            if byte == b']' {
                tokens.offset += 1;
                if let Some(Container::Array { values, .. }) = stack.pop() {
                    *completed = Some(backend.array_value(values)?);
                }
                return Ok(true);
            }
            if byte != b',' {
                return Err(tokens.syntax());
            }
            tokens.offset += 1;
            if let Some(Container::Array {
                need_value,
                may_end,
                ..
            }) = stack.last_mut()
            {
                *need_value = true;
                *may_end = false;
            }
            return Ok(true);
        }
        Some(Container::Array {
            need_value: true,
            may_end: true,
            ..
        }) if byte == b']' => {
            tokens.offset += 1;
            if let Some(Container::Array { values, .. }) = stack.pop() {
                *completed = Some(backend.array_value(values)?);
            }
            return Ok(true);
        }
        Some(Container::Array { .. } | Container::Object { .. }) | None => {}
    }
    Ok(false)
}
/// Advances object-name/value grammar and duplicate policy through the shared backend.
fn consume_object_token<B: Backend, S: ParseStack<Container<B::Array, B::Object, B::Key>>>(
    byte: u8,
    tokens: &mut Tokens<'_, '_>,
    backend: &mut B,
    stack: &mut S,
    completed: &mut Option<B::Value>,
) -> Result<bool, SchemaIssue> {
    match stack.last_mut() {
        Some(Container::Object {
            key: None,
            need_key: false,
            ..
        }) => {
            if byte == b'}' {
                tokens.offset += 1;
                if let Some(Container::Object { fields, .. }) = stack.pop() {
                    *completed = Some(backend.object_value(fields)?);
                }
                return Ok(true);
            }
            if byte != b',' {
                return Err(tokens.syntax());
            }
            tokens.offset += 1;
            if let Some(Container::Object {
                need_key, may_end, ..
            }) = stack.last_mut()
            {
                *need_key = true;
                *may_end = false;
            }
            return Ok(true);
        }
        Some(Container::Object {
            key: None,
            need_key: true,
            may_end: true,
            ..
        }) if byte == b'}' => {
            tokens.offset += 1;
            if let Some(Container::Object { fields, .. }) = stack.pop() {
                *completed = Some(backend.object_value(fields)?);
            }
            return Ok(true);
        }
        Some(Container::Object {
            key: None,
            need_key: true,
            ..
        }) => {
            if byte != b'"' {
                return Err(tokens.syntax());
            }
            let name = tokens.string(backend)?;
            if tokens.byte() != Some(b':') {
                return Err(tokens.syntax());
            }
            tokens.offset += 1;
            if let Some(Container::Object { key, .. }) = stack.last_mut() {
                *key = Some(name);
            }
            return Ok(true);
        }
        Some(Container::Array { .. } | Container::Object { .. }) | None => {}
    }
    Ok(false)
}
/// Rejects the next node when the invocation's logical node limit is exhausted.
fn check_node_budget<B: Backend, S: ParseStack<Container<B::Array, B::Object, B::Key>>>(
    nodes: usize,
    stack: &S,
    backend: &B,
    policy: ParsePolicy,
    mode: PathMode<'_>,
) -> Result<usize, SchemaIssue> {
    let depth = stack
        .len()
        .checked_add(1)
        .ok_or_else(|| exceeded(SchemaResource::Depth))?;
    if depth > policy.limits.depth.get() {
        return Err(locate(
            exceeded(SchemaResource::Depth),
            stack.as_slice(),
            backend,
            mode,
        ));
    }
    let nodes = nodes
        .checked_add(1)
        .ok_or_else(|| exceeded(SchemaResource::Steps))?;
    if nodes > policy.limits.nodes.get() {
        return Err(locate(
            exceeded(SchemaResource::Steps),
            stack.as_slice(),
            backend,
            mode,
        ));
    }
    Ok(nodes)
}
/// Runs the shared iterative JSON grammar with explicit byte/depth/node/width limits and the selected storage backend.
fn parse_machine<B: Backend, S: ParseStack<Container<B::Array, B::Object, B::Key>>>(
    text: &str,
    policy: ParsePolicy,
    backend: &mut B,
    mut stack: S,
    mode: PathMode<'_>,
) -> Result<B::Value, SchemaIssue> {
    if text.len() > policy.limits.bytes.get() {
        return Err(exceeded(SchemaResource::Bytes));
    }
    let mut tokens = Tokens {
        text,
        offset: 0,
        mode,
    };
    let mut nodes = 0usize;
    let mut completed = None;
    loop {
        if let Some(value) = completed.take() {
            match stack.last_mut() {
                Some(Container::Array {
                    values,
                    need_value,
                    may_end,
                }) => {
                    if !*need_value {
                        return Err(tokens.syntax());
                    }
                    if backend.array_len(values)? == policy.limits.collection.get() {
                        return Err(exceeded(SchemaResource::Width));
                    }
                    backend.array_push(values, value)?;
                    *need_value = false;
                    *may_end = true;
                }
                Some(Container::Object {
                    fields,
                    key,
                    need_key,
                    may_end,
                    count,
                }) => {
                    let name = key.take().ok_or_else(|| tokens.syntax())?;
                    *count = count
                        .checked_add(1)
                        .ok_or_else(|| exceeded(SchemaResource::Width))?;
                    if *count > policy.limits.collection.get() {
                        return Err(exceeded(SchemaResource::Width));
                    }
                    backend.object_insert(fields, name, value, policy.duplicate_fields, mode)?;
                    *need_key = false;
                    *may_end = true;
                }
                None => {
                    if tokens.byte().is_some() {
                        return Err(tokens.syntax());
                    }
                    return Ok(value);
                }
            }
        }
        let byte = tokens.byte().ok_or_else(|| tokens.syntax())?;
        if consume_array_token(byte, &mut tokens, backend, &mut stack, &mut completed)?
            || consume_object_token(byte, &mut tokens, backend, &mut stack, &mut completed)?
        {
            continue;
        }
        nodes = check_node_budget(nodes, &stack, backend, policy, mode)?;
        match byte {
            b'[' => {
                tokens.offset += 1;
                let values = backend.array()?;
                stack.push(Container::Array {
                    values,
                    need_value: true,
                    may_end: true,
                })?;
            }
            b'{' => {
                tokens.offset += 1;
                let fields = backend.object()?;
                stack.push(Container::Object {
                    fields,
                    key: None,
                    need_key: true,
                    may_end: true,
                    count: 0,
                })?;
            }
            _ => completed = Some(tokens.scalar(backend)?),
        }
    }
}

/// Select strict wire parsing behavior with the supplied representation limits.
pub const fn strict_wire_policy(limits: ParseLimits) -> ParsePolicy {
    ParsePolicy {
        limits,
        errors: SchemaErrorMode::First,
        unknown_fields: UnknownFields::Reject,
        duplicate_fields: DuplicateFields::Reject,
    }
}

/// # Parameters
/// - `input` (`&[u8]`): The input value or factory consumed by this operation.
/// - `policy` (`ParsePolicy`): The caller-supplied behavior policy.
///
/// # Returns
/// Type: `Result<JsonValue, SchemaIssue>`.
pub fn parse_json_bytes(input: &[u8], policy: ParsePolicy) -> Result<JsonValue, SchemaIssue> {
    if input.len() > policy.limits.bytes.get() {
        return Err(exceeded(SchemaResource::Bytes));
    }
    let text = std::str::from_utf8(input).map_err(|error| {
        SchemaIssue::new(SchemaIssueKind::JsonSyntax {
            detail: Arc::from(error.to_string()),
        })
    })?;
    parse_json(text, policy)
}

/// Typed bounded writer used by schema internal parser.
struct BoundedWriter {
    /// Number of children or bytes already charged to this container operation.
    count: usize,
    /// Caller-selected logical resource bound checked before additional work.
    limit: usize,
    /// Whether the bounded operation has observed a logical resource overflow.
    exceeded: bool,
}

impl Write for BoundedWriter {
    ///
    /// # Parameters
    /// - `bytes` (`&[u8]`): Encoded bytes to validate, decode, write, or transfer.
    ///
    /// # Returns
    /// Type: `io::Result<usize>`.
    /// Returns `io::Result<usize>`.
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        match self.count.checked_add(bytes.len()) {
            Some(count) if count <= self.limit => {
                self.count = count;
                Ok(bytes.len())
            }
            _ => {
                self.exceeded = true;
                Err(io::ErrorKind::Other.into())
            }
        }
    }

    ///
    /// # Returns
    /// Type: `io::Result<()>`.
    /// Returns `io::Result<()>`.
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

///
/// # Parameters
/// - `resource` (`SchemaResource`): The resource supplied to this operation.
///
/// # Returns
/// Type: `SchemaIssue`.
/// Returns `SchemaIssue`.
const fn exceeded(resource: SchemaResource) -> SchemaIssue {
    SchemaIssue::new(SchemaIssueKind::LimitExceeded { resource })
}

/// Bounded, iterative traversal. Shared schema nodes do not discount repeated
/// value occurrences from depth/node/width limits.
///
/// # Parameters
/// - `value` (`&JsonValue`): Value read, transformed, encoded, or stored by this operation.
/// - `limits` (`&ParseLimits`): Explicit resource bounds enforced while processing this input.
///
/// # Returns
/// Type: `Result<(), SchemaIssue>`.
pub fn check_limits(value: &JsonValue, limits: &ParseLimits) -> Result<(), SchemaIssue> {
    let mut nodes = 0usize;
    let mut pending = vec![(value, 1usize)];
    while let Some((current, depth)) = pending.pop() {
        if depth > limits.depth.get() {
            return Err(exceeded(SchemaResource::Depth));
        }
        nodes = nodes
            .checked_add(1)
            .ok_or_else(|| exceeded(SchemaResource::Steps))?;
        if nodes > limits.nodes.get() {
            return Err(exceeded(SchemaResource::Steps));
        }
        match current {
            JsonValue::Array(values) => {
                if values.len() > limits.collection.get() {
                    return Err(exceeded(SchemaResource::Width));
                }
                let next = depth
                    .checked_add(1)
                    .ok_or_else(|| exceeded(SchemaResource::Depth))?;
                for item in values {
                    pending.push((item, next));
                }
            }
            JsonValue::Object(fields) => {
                if fields.len() > limits.collection.get() {
                    return Err(exceeded(SchemaResource::Width));
                }
                let next = depth
                    .checked_add(1)
                    .ok_or_else(|| exceeded(SchemaResource::Depth))?;
                for item in fields.values() {
                    pending.push((item, next));
                }
            }
            JsonValue::Null | JsonValue::Bool(_) | JsonValue::Number(_) | JsonValue::String(_) => {}
        }
    }
    let mut writer = BoundedWriter {
        count: 0,
        limit: limits.bytes.get(),
        exceeded: false,
    };
    let result = {
        let mut serializer = serde_json::Serializer::new(&mut writer);
        value.serialize(serde_stacker::Serializer::new(&mut serializer))
    };
    match result {
        Ok(()) => Ok(()),
        Err(_) if writer.exceeded => Err(exceeded(SchemaResource::Bytes)),
        Err(error) => Err(SchemaIssue::new(SchemaIssueKind::JsonSyntax {
            detail: error.to_string().into(),
        })),
    }
}

/// # Parameters
/// - `value` (`&JsonValue`): Value read, transformed, encoded, or stored by this operation.
/// - `limits` (`&ParseLimits`): Explicit resource bounds enforced while processing this input.
///
/// # Returns
/// Type: `Result<Vec<u8>, SchemaIssue>`.
pub fn encode_json_bytes(value: &JsonValue, limits: &ParseLimits) -> Result<Vec<u8>, SchemaIssue> {
    check_limits(value, limits)?;
    let mut bytes = Vec::new();
    let mut serializer = serde_json::Serializer::new(&mut bytes);
    value
        .serialize(serde_stacker::Serializer::new(&mut serializer))
        .map_err(|error| {
            SchemaIssue::new(SchemaIssueKind::JsonEncoding {
                detail: Arc::from(error.to_string()),
            })
        })?;
    Ok(bytes)
}

/// Managed document backing for the shared JSON parser state machine.
mod prepared;
pub use prepared::PreparedObjectAssembly;
pub use prepared::{
    AssemblyKind, PreparedArrayAssembly, PreparedDocumentAssembly, PreparedJsonParseReservation,
    PreparedWriteStageError,
};
pub use prepared::{
    PreparedJsonDocument, PreparedJsonKind, PreparedJsonParserCapacity, PreparedJsonParserDemand,
    PreparedJsonParserPool, PreparedJsonReaderPool, PreparedJsonValue, SharedPreparedJsonValue,
};
pub use prepared::{PreparedJsonField, PreparedJsonProjectionError, PreparedJsonShape};
