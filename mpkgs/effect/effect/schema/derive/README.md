# Checked declaration factories

`RecordSchemaBuilder[T]` reads the real Mojo declaration's field names and types. Select one codec per field, in declaration order. The builder generates the borrowed getters and checks each codec's decoded type against its field. `finish` rejects incomplete selections at compile time and delegates decoding, encoding, validation and writing to `RecordBuilder`.

A declaration opts in with `EffectJsonSchema`. Its named factory supplies the runtime parse policy, a literal error context, allocation authority and explicit codecs. Evaluate the selected codec expressions once before starting the builder, then transfer each owned descriptor into its field selection. No field codec, tag, absence policy or default is inferred. Construction errors become `Defect` values containing the supplied context; later value errors retain their existing `SchemaIssue` paths.

The record factory accepts a typed constructor that consumes the flat tuple of decoded fields. This bridge is necessary with the current Mojo compiler: this generic reflected factory cannot forward an owned heterogeneous argument pack into a fixed-arity initializer under the selected compiler. The constructor supplies no getters or projections. Its tuple must contain exactly the declared field types in declaration order, including move-only types. The library flattens its existing record engine's nested owned values through stock tuple operations.

`EnumSchemaBuilder` uses explicit tag and content property names and exact variant tags. Its generated projections borrow the actual owned standard `Variant` field. `unit[tag, Case]()` derives a null payload for a distinct zero-field case. `tuple_variant[tag, Case](codec)` borrows and constructs a real single-field nominal case while preserving the child codec's wire format; distinct cases can therefore share the same payload type. Named payloads use a derived record factory selected with `variant[tag](codec)`. The enum implementation reuses the tagged codec engine.

See `examples/schema_derive_workflow.mojo` and the compile-only consumer in `tests/schema/derive.mojo`.
