//! Internal typed reader for wire records that ignore unknown members.
use super::{
    Arena, Backend, ManagedContainer, ManagedKind, ParseLimits, ParseStack, PreparedJsonDocument,
    PreparedJsonReaderPool, SchemaIssue, SchemaIssueKind, SchemaResource, StringDecodeError,
    TextSpan, decode_quoted, exceeded, reserve_document_slot, skipped::WireTokens,
};

/// Typed wire-field descriptor with missing and duplicate error policies.
pub struct PreparedJsonField<E: 'static> {
    /// Exact wire member name matched while reading the record.
    pub name: &'static str,
    /// Expected JSON shape of the selected member value.
    pub shape: PreparedJsonShape<E>,
    /// Optional error reported when this member is absent.
    pub missing: Option<E>,
    /// Error reported when the selected member appears more than once.
    pub duplicate: E,
}

/// Internal cross-crate descriptor. The document codec supplies a finite,
/// acyclic shape; only ignored input can have data-dependent nesting.
pub enum PreparedJsonShape<E: 'static> {
    /// Object shape selecting known fields while ignoring unknown members.
    Record {
        /// Known field descriptors checked while projecting this object.
        fields: &'static [PreparedJsonField<E>],
        /// Error returned when the input has a different JSON value kind.
        expected: E,
        /// Error returned for excess positional members in an array-form record.
        extra: E,
    },
    /// Array shape applying one item descriptor to each indexed child.
    Array {
        /// Shape applied recursively to every retained array item.
        item: &'static Self,
        /// Error returned when the input has a different JSON value kind.
        expected: E,
        /// Attach the array position to a child shape error.
        indexed: fn(E, usize) -> E,
    },
    /// String shape with the selected mismatch error.
    String(/** Borrowed decoded string text, or the selected string-shape mismatch error. */ E),
    /// Unsigned-number shape with an explicit token acceptance predicate.
    Unsigned {
        /// Error returned when the input has a different JSON value kind.
        expected: E,
        /// Validate the unsigned numeric token without rounding its spelling.
        accepts: fn(&str) -> bool,
    },
    /// String-tag shape selecting one supported unit variant.
    Unit {
        /// Exact string tags accepted for this unit-valued shape.
        tags: &'static [&'static str],
        /// Error returned when the input has a different JSON value kind.
        expected: E,
        /// Error returned for a string tag outside the accepted set.
        unknown: E,
    },
}

/// JSON syntax or selected typed wire-shape validation failure.
pub enum PreparedJsonProjectionError<E> {
    /// Parsing or prepared representation storage failed.
    Json(/** Structured JSON syntax or physical prepared-storage issue. */ SchemaIssue),
    /// The JSON value violated the selected typed wire descriptor.
    Shape(
        /** Caller-selected typed wire-descriptor error, distinct from JSON syntax and storage failures. */
         E,
    ),
}

impl<E> From<SchemaIssue> for PreparedJsonProjectionError<E> {
    /// Preserves the supplied structured issue in this adapter's corresponding error branch.
    fn from(issue: SchemaIssue) -> Self {
        Self::Json(issue)
    }
}

/// Projection result separating JSON syntax/storage issues from typed wire-shape errors.
type ReadResult<T, E> = Result<T, PreparedJsonProjectionError<E>>;

/// Typed wire-shape reader retaining only selected nodes while sharing bounded scratch with skipped input.
struct Projection<'input, 'store, 'issues> {
    /// Borrowed token cursor or physical writer identity tokens used by this operation.
    tokens: WireTokens<'input, 'issues>,
    /// Borrowed destination node/text backing populated only by retained projected values.
    arena: Arena<'store>,
    /// Bounded container scratch reused by retained parsing and ignored-value scanning.
    stack: &'store mut crate::memory::FixedVector<'static, ManagedContainer>,
    /// Logical byte, node, depth, collection, and issue bounds checked independently of physical backing.
    limits: ParseLimits,
}

impl PreparedJsonReaderPool {
    #[doc(hidden)]
    /// Read a finite typed wire shape into prepared storage while skipping unknown members.
    pub fn read_projected<E: Copy + 'static>(
        &self,
        input: &[u8],
        limits: ParseLimits,
        issues: &crate::schema::PreparedIssueMemory,
        shape: &PreparedJsonShape<E>,
    ) -> ReadResult<PreparedJsonDocument, E> {
        let mut document = reserve_document_slot(&self.documents)
            .map_err(|error| SchemaIssue::new(SchemaIssueKind::Memory(error)))?;
        if input.len() > limits.bytes.get() {
            return Err(exceeded(SchemaResource::Bytes).into());
        }
        let storage = &mut **document.storage;
        let mut projection = Projection {
            tokens: WireTokens::new(input, issues),
            arena: Arena {
                nodes: &mut storage.nodes,
                text: &mut storage.text,
                retain_members: true,
            },
            stack: &mut storage.stack,
            limits,
        };
        let root = projection.value(shape, 1)?;
        if projection.tokens.byte().is_some() {
            return Err(projection.tokens.syntax().into());
        }
        document.root = root;
        Ok(document)
    }
}

impl<'input> Projection<'input, '_, '_> {
    /// Consumes the required significant byte or returns a syntax issue at the current cursor position.
    fn expect(&mut self, byte: u8) -> Result<(), SchemaIssue> {
        if !self.eat(byte) {
            return Err(self.tokens.syntax());
        }
        Ok(())
    }

    /// Consumes the next significant byte only when it matches the requested token.
    fn eat(&mut self, byte: u8) -> bool {
        if self.tokens.byte() != Some(byte) {
            return false;
        }
        self.tokens.offset += 1;
        true
    }

    /// Maps quoted-text syntax failure to the current cursor issue while preserving an explicit sink issue.
    fn string_error(&self, error: StringDecodeError) -> SchemaIssue {
        match error {
            StringDecodeError::Syntax => self.tokens.syntax(),
            StringDecodeError::Sink(issue) => issue,
        }
    }

    /// Validates one borrowed quoted token, including escape decoding, without retaining decoded text.
    fn quoted(&mut self) -> Result<&'input str, SchemaIssue> {
        if self.tokens.byte() != Some(b'"') {
            return Err(self.tokens.syntax());
        }
        let token = self.tokens.string_token()?;
        decode_quoted(token, |_| Ok(())).map_err(|error| self.string_error(error))?;
        Ok(token)
    }

    /// Validates enough of the mismatched token to preserve syntax errors before returning the typed shape error.
    fn mismatch<E>(&mut self, head: u8, error: E) -> ReadResult<usize, E> {
        match head {
            b'{' | b'[' => {}
            b'"' => {
                self.quoted()?;
            }
            _ => {
                self.tokens.scalar_prefix(head)?;
            }
        }
        Err(PreparedJsonProjectionError::Shape(error))
    }

    /// Applies the selected logical constraints using already-selected backing and returns the structured failure unchanged.
    fn check(&self, depth: usize) -> Result<(), SchemaIssue> {
        if depth > self.limits.depth.get() {
            return Err(exceeded(SchemaResource::Depth));
        }
        if self.arena.nodes.len() >= self.limits.nodes.get() {
            return Err(exceeded(SchemaResource::Steps));
        }
        Ok(())
    }

    /// Borrows a checked UTF-8 span from the retained input or document text backing.
    fn text(&mut self, value: &str) -> Result<TextSpan, SchemaIssue> {
        let start = self.arena.text.len();
        self.arena
            .text
            .extend_from_slice(value.as_bytes())
            .map_err(|error| SchemaIssue::new(SchemaIssueKind::Memory(error)))?;
        Ok(TextSpan {
            start,
            end: self.arena.text.len(),
        })
    }

    /// Refuses a new retained child when its parent reaches the caller's logical collection bound.
    fn width(&self, parent: usize) -> Result<(), SchemaIssue> {
        if self.arena.node(parent)?.len >= self.limits.collection.get() {
            return Err(exceeded(SchemaResource::Width));
        }
        Ok(())
    }

    /// Checks retained sibling names to detect a duplicate selected wire field.
    fn property_seen(&self, parent: usize, name: &str) -> Result<bool, SchemaIssue> {
        let mut child = self.arena.node(parent)?.first;
        while let Some(index) = child {
            let node = self.arena.node(index)?;
            if node.name.map(|span| self.arena.text(span)).transpose()? == Some(name) {
                return Ok(true);
            }
            child = node.next;
        }
        Ok(false)
    }

    /// Parses one selected typed shape into managed backing while enforcing node/depth limits before retention.
    fn value<E: Copy + 'static>(
        &mut self,
        shape: &PreparedJsonShape<E>,
        depth: usize,
    ) -> ReadResult<usize, E> {
        use PreparedJsonShape::{Array, Record, String, Unit, Unsigned};
        let head = self.tokens.byte().ok_or_else(|| self.tokens.syntax())?;
        let kind = match *shape {
            Record {
                fields,
                expected,
                extra,
            } => {
                return match head {
                    b'{' | b'[' => self.record(fields, extra, depth, head == b'{'),
                    _ => self.mismatch(head, expected),
                };
            }
            Array {
                item,
                expected,
                indexed,
            } => {
                if head != b'[' {
                    return self.mismatch(head, expected);
                }
                self.check(depth)?;
                self.tokens.offset += 1;
                let parent = self.arena.add(ManagedKind::Array)?;
                if !self.eat(b']') {
                    loop {
                        let index = self.arena.node(parent)?.len;
                        self.width(parent)?;
                        let child =
                            self.value(item, next_depth(depth)?)
                                .map_err(|error| match error {
                                    PreparedJsonProjectionError::Json(issue) => {
                                        PreparedJsonProjectionError::Json(issue)
                                    }
                                    PreparedJsonProjectionError::Shape(error) => {
                                        PreparedJsonProjectionError::Shape(indexed(error, index))
                                    }
                                })?;
                        self.arena.append(parent, child, None)?;
                        if self.eat(b']') {
                            break;
                        }
                        self.expect(b',')?;
                    }
                }
                return Ok(parent);
            }
            Unit {
                tags,
                expected,
                unknown,
            } => return self.unit(tags, expected, unknown, depth, head),
            String(expected) => {
                if head != b'"' {
                    return self.mismatch(head, expected);
                }
                self.check(depth)?;
                let token = self.tokens.string_token()?;
                let span = self
                    .arena
                    .string(token)
                    .map_err(|error| self.string_error(error))?;
                ManagedKind::String(span)
            }
            Unsigned { expected, accepts } => {
                if !matches!(head, b'-' | b'0'..=b'9') {
                    return self.mismatch(head, expected);
                }
                let token = self.tokens.scalar_prefix(head)?;
                if !accepts(token) {
                    return Err(PreparedJsonProjectionError::Shape(expected));
                }
                self.check(depth)?;
                ManagedKind::Number(self.text(token)?)
            }
        };
        Ok(self.arena.add(kind)?)
    }

    /// Projects known object or positional-record fields, rejecting selected duplicates/missing fields while skipping unknown values.
    fn record<E: Copy + 'static>(
        &mut self,
        fields: &[PreparedJsonField<E>],
        extra: E,
        depth: usize,
        object: bool,
    ) -> ReadResult<usize, E> {
        self.check(depth)?;
        let (kind, end) = if object {
            (ManagedKind::Object, b'}')
        } else {
            (ManagedKind::Array, b']')
        };
        self.tokens.offset += 1;
        let parent = self.arena.add(kind)?;
        if !self.eat(end) {
            let child_depth = next_depth(depth)?;
            loop {
                if object {
                    let token = self.quoted()?;
                    if let Some(field) = fields.iter().find(|field| matches_name(token, field.name))
                    {
                        if self.property_seen(parent, field.name)? {
                            return Err(PreparedJsonProjectionError::Shape(field.duplicate));
                        }
                        self.expect(b':')?;
                        self.width(parent)?;
                        let child = self.value(&field.shape, child_depth)?;
                        let name = self.text(field.name)?;
                        self.arena.append(parent, child, Some(name))?;
                    } else {
                        self.expect(b':')?;
                        self.tokens
                            .skip_value(self.stack, child_depth, self.limits.depth.get())?;
                    }
                } else if let Some(field) = fields.get(self.arena.node(parent)?.len) {
                    self.width(parent)?;
                    let child = self.value(&field.shape, child_depth)?;
                    self.arena.append(parent, child, None)?;
                } else {
                    self.tokens
                        .skip_value(self.stack, child_depth, self.limits.depth.get())?;
                    return Err(PreparedJsonProjectionError::Shape(extra));
                }
                if self.eat(end) {
                    break;
                }
                self.expect(b',')?;
            }
        }
        for (index, field) in fields.iter().enumerate() {
            let present = if object {
                self.property_seen(parent, field.name)?
            } else {
                index < self.arena.node(parent)?.len
            };
            if !present && let Some(error) = field.missing {
                return Err(PreparedJsonProjectionError::Shape(error));
            }
        }
        Ok(parent)
    }

    /// Accepts a known unit-variant string tag and returns the selected typed mismatch/unknown-tag error otherwise.
    fn unit<E: Copy>(
        &mut self,
        tags: &[&'static str],
        expected: E,
        unknown: E,
        depth: usize,
        head: u8,
    ) -> ReadResult<usize, E> {
        let object = head == b'{';
        if object {
            self.tokens.offset += 1;
            if self.tokens.byte() == Some(b'}') {
                return Err(PreparedJsonProjectionError::Shape(expected));
            }
        } else if head != b'"' {
            return self.mismatch(head, expected);
        }
        let token = self.quoted()?;
        let tag = tags
            .iter()
            .copied()
            .find(|tag| matches_name(token, tag))
            .ok_or(PreparedJsonProjectionError::Shape(unknown))?;
        self.check(depth)?;
        if !object {
            let span = self.text(tag)?;
            return Ok(self.arena.add(ManagedKind::String(span))?);
        }
        let parent = self.arena.add(ManagedKind::Object)?;
        self.expect(b':')?;
        let next = self.tokens.byte().ok_or_else(|| self.tokens.syntax())?;
        if next != b'n' {
            return self.mismatch(next, expected);
        }
        self.tokens.scalar_prefix(next)?;
        self.check(next_depth(depth)?)?;
        self.width(parent)?;
        let child = self.arena.add(ManagedKind::Null)?;
        let name = self.text(tag)?;
        self.arena.append(parent, child, Some(name))?;
        if self.eat(b',') {
            return Err(PreparedJsonProjectionError::Shape(expected));
        }
        self.expect(b'}')?;
        Ok(parent)
    }
}

/// Increments nesting depth with checked arithmetic, returning the logical depth-limit issue on overflow.
fn next_depth(depth: usize) -> Result<usize, SchemaIssue> {
    depth
        .checked_add(1)
        .ok_or_else(|| exceeded(SchemaResource::Depth))
}

/// Decodes the borrowed quoted name and compares it to the expected field spelling without retaining another string.
fn matches_name(token: &str, name: &str) -> bool {
    let mut rest = name;
    let mut matches = true;
    let valid = decode_quoted(token, |fragment| {
        if let Some(suffix) = rest.strip_prefix(fragment) {
            rest = suffix;
        } else {
            matches = false;
        }
        Ok(())
    });
    valid.is_ok() && matches && rest.is_empty()
}
