//! Named tagged unions with compile-time checked Zig constructors and tags.
const std = @import("std");
const outcomes = @import("../core/outcome.zig");
const effects = @import("../core/effect.zig");
const Issue = @import("schema_issue.zig").Issue;
const legacy = @import("../schema.zig");
const structural = @import("internal/structural.zig");
const ast = @import("schema_ast.zig");
const representation = @import("internal/representation.zig");
const record_value = @import("record_value.zig");

/// The wire tag is explicit metadata; renaming a Zig field cannot silently
/// change data already stored or exchanged with another process.
///
/// Parameters:
/// - `field_name: comptime []const u8`: Compile-time field name used as the stable schema key.
/// - `wire_tag: comptime []const u8`: Stable encoded discriminator for this case.
/// - `codec: comptime anytype`: Compile-time typed codec/schema fixing the corresponding decoded and encoded value
///   types.
/// Returns (`@TypeOf(.{ .field_name = field_name, .wire_tag = wire_tag, .codec = codec, .nested = false, })`): A compile-time descriptor containing the declared field or case metadata.
pub fn taggedCase(comptime field_name: []const u8, comptime wire_tag: []const u8, comptime codec: anytype) @TypeOf(.{
    .field_name = field_name,
    .wire_tag = wire_tag,
    .codec = codec,
    .nested = false,
}) {
    return .{ .field_name = field_name, .wire_tag = wire_tag, .codec = codec, .nested = false };
}

/// Define a nested tagged-union case.
/// Parameters:
/// - `field_name: comptime []const u8`: Compile-time field name used as the stable schema key.
/// - `wire_tag: comptime []const u8`: Stable encoded discriminator for this case.
/// - `Child: comptime type`: Compile-time child schema or value type.
/// Returns (`@TypeOf(.{ .field_name = field_name, .wire_tag = wire_tag, .codec = Child, .nested = true, })`): A compile-time descriptor containing the declared field or case metadata.
pub fn nestedCase(comptime field_name: []const u8, comptime wire_tag: []const u8, comptime Child: type) @TypeOf(.{
    .field_name = field_name,
    .wire_tag = wire_tag,
    .codec = Child,
    .nested = true,
}) {
    return .{ .field_name = field_name, .wire_tag = wire_tag, .codec = Child, .nested = true };
}

fn caseCodecType(comptime item: anytype) type {
    return if (item.nested) item.codec else @TypeOf(item.codec);
}

/// Specialize a tagged-union schema from its declared cases and wire discriminator.
/// Parameters:
/// - `T: comptime type`: Value type stored or transported by the returned component.
/// - `R: comptime type`: Caller-defined environment type that supplies dependencies and runtime capabilities when work executes.
/// - `discriminator: comptime []const u8`: Compile-time field used to identify a variant.
/// - `payload_name: comptime []const u8`: Compile-time field carrying the variant payload.
/// - `cases: comptime anytype`: Compile-time statically inferred input checked when this operation is instantiated.
/// Returns (`type`): tagged-union schema with checked cases and a stable wire discriminator.
pub fn Variant(
    comptime T: type,
    comptime R: type,
    comptime discriminator: []const u8,
    comptime payload_name: []const u8,
    comptime cases: anytype,
) type {
    const Fields = record_value.Fields(T);
    comptime {
        const info = @typeInfo(Fields);
        if (info != .@"union" or info.@"union".tag_type == null)
            @compileError("Variant requires a tagged Zig union");
        if (@typeInfo(@TypeOf(cases)) != .@"struct" or !@typeInfo(@TypeOf(cases)).@"struct".is_tuple)
            @compileError("Variant cases must be a tuple");
        if (cases.len == 0 or cases.len != info.@"union".field_names.len)
            @compileError("Variant requires exactly one case for each Zig union field");
        if (discriminator.len == 0 or payload_name.len == 0 or
            !std.unicode.utf8ValidateSlice(discriminator) or !std.unicode.utf8ValidateSlice(payload_name) or
            std.mem.eql(u8, discriminator, payload_name))
            @compileError("Variant discriminator and payload keys must be distinct nonempty UTF-8");
        structural.requireMemoryEnvironment(R, "Variant");
        for (cases, 0..) |item, index| {
            if (!@hasField(Fields, item.field_name)) @compileError("Variant case is not a Zig union field");
            if (item.wire_tag.len == 0 or !std.unicode.utf8ValidateSlice(item.wire_tag))
                @compileError("Variant wire tags must be nonempty UTF-8");
            for (cases, 0..) |earlier, earlier_index| {
                if (earlier_index < index) {
                    if (std.mem.eql(u8, earlier.field_name, item.field_name)) @compileError("duplicate Variant Zig case");
                    if (std.mem.eql(u8, earlier.wire_tag, item.wire_tag)) @compileError("duplicate Variant wire tag");
                }
            }
            const C = caseCodecType(item);
            if (item.nested) {
                if (!@hasDecl(C, "Decoded") or !@hasDecl(C, "Environment") or C.Environment != R or
                    !@hasDecl(C, "decodeWithin") or !@hasDecl(C, "encodeWithin"))
                    @compileError("nested Variant cases require a structural codec in the same environment");
            } else {
                if (C.Representation != std.json.Value or C.DecodingEnvironment != void or C.EncodingEnvironment != void)
                    @compileError("Variant cases require pure JSON codecs");
            }
            if (C.Decoded != @FieldType(Fields, item.field_name))
                @compileError("Variant case codec does not match its Zig payload");
            if (outcomes.ownsPayload(C.Decoded) and !outcomes.ownsPayload(T))
                @compileError("a variant with an owned case must declare its own deinit/clone ownership contract");
        }
    }
    return struct {
        /// Application value type produced by this codec.
        pub const Decoded = T;
        /// Exact caller environment type required when the description runs.
        pub const Environment = R;

        pub const supports_direct_writer = blk: {
            for (cases) |item| if (!@import("json_writer.zig").capable(item.codec)) break :blk false;
            break :blk true;
        };
        /// Writes the discriminator and selected payload once under caller bounds.
        pub fn writeJson(env: *const R, value: *const T, writer: *@import("json_writer.zig").Writer) outcomes.Exit(void, Issue) {
            if (!supports_direct_writer) @compileError("variant child has no direct JSON writer evidence");
            const W = @import("json_writer.zig");
            writer.enter() catch |problem| return outcomes.castFailure(void, W.failureWith(env, .encode, problem, writer));
            defer writer.leave();
            const active = @tagName(std.meta.activeTag(record_value.get(value).*));
            inline for (cases) |item| if (std.mem.eql(u8, active, item.field_name)) {
                writer.write("{") catch |problem| return outcomes.castFailure(void, W.failureWith(env, .encode, problem, writer));
                writer.quoted(discriminator) catch |problem| return outcomes.castFailure(void, W.failureWith(env, .encode, problem, writer));
                writer.write(":") catch |problem| return outcomes.castFailure(void, W.failureWith(env, .encode, problem, writer));
                writer.string(item.wire_tag) catch |problem| return outcomes.castFailure(void, W.failureWith(env, .encode, problem, writer));
                writer.write(",") catch |problem| return outcomes.castFailure(void, W.failureWith(env, .encode, problem, writer));
                writer.quoted(payload_name) catch |problem| return outcomes.castFailure(void, W.failureWith(env, .encode, problem, writer));
                writer.write(":") catch |problem| return outcomes.castFailure(void, W.failureWith(env, .encode, problem, writer));
                const input = &@field(record_value.get(value).*, item.field_name);
                const checked = if (comptime item.nested) item.codec.writeJson(env, input, writer) else item.codec.writeJson(input, writer);
                if (checked == .fail) {
                    var issue = checked.fail;
                    issue.bindAllocator(env);
                    issue.prependField(payload_name) catch {
                        issue.deinit();
                        return .{ .die = outcomes.Defect.out_of_memory("variant writeJson issue path allocation failed") };
                    };
                    return .{ .fail = issue };
                }
                if (checked != .success) return checked;
                writer.write("}") catch |problem| return outcomes.castFailure(void, W.failureWith(env, .encode, problem, writer));
                return .{ .success = {} };
            };
            return .{ .fail = Issue.init(env, .encode, .invalid_value) };
        }
        pub fn encodeBytesWith(env: *const R, value: *const T, limits: @import("json_writer.zig").Limits) outcomes.Exit(outcomes.OwnedSlice(u8), Issue) {
            const W = @import("json_writer.zig");
            if (!limits.valid()) return .{ .fail = Issue.init(env, .encode, .invalid_value) };
            var writer = W.Writer.init(env, limits) catch return .{ .die = outcomes.Defect.out_of_memory("variant encodeBytesWith requires R.memory and work_region") };
            defer writer.deinit();
            if (comptime supports_direct_writer) {
                const checked = writeJson(env, value, &writer);
                if (checked != .success) return outcomes.castFailure(outcomes.OwnedSlice(u8), checked);
            } else {
                const scratch = structural.scratchAllocator(env) orelse return .{ .die = outcomes.Defect.out_of_memory("variant encodeBytesWith requires R.memory/work_region or R.scratch") };
                var tracked = structural.TrackedScratch.init(scratch);
                defer tracked.deinit();
                var state: structural.EncodeState = .{ .scratch = tracked.allocator() };
                const encoded = encodeWithin(env, value, &state);
                if (encoded != .success) return outcomes.castFailure(outcomes.OwnedSlice(u8), encoded);
                writer.json(&encoded.success) catch |problem| return W.failureWith(env, .encode, problem, &writer);
            }
            return .{ .success = writer.finish() catch return .{ .die = outcomes.Defect.out_of_memory("variant encodeBytesWith finish allocation failed") } };
        }

        fn encodedCases() [cases.len]ast.Case {
            var result: [cases.len]ast.Case = undefined;
            for (cases, 0..) |item, index| {
                result[index] = .{ .tag = item.wire_tag, .payload = representation.nodePointer(item.codec) };
            }
            return result;
        }

        /// Return the structural representation node for this schema.
        /// Returns (`*const ast.Node`): A borrowed read-only pointer; keep its owner alive while using it.
        pub fn encodedNode() *const ast.Node {
            const Metadata = struct {
                const case_nodes = encodedCases();
                const node: ast.Node = .{ .tagged_union = .{
                    .discriminator = discriminator,
                    .payload_name = payload_name,
                    .cases = &case_nodes,
                } };
            };
            return &Metadata.node;
        }

        /// Construct a typed value from the supplied parts.
        /// Parameters:
        /// - `name: comptime []const u8`: Compile-time stable, nonempty identity component validated at definition
        ///   time.
        /// - `payload: @FieldType(Fields, name)`: payload for the selected Zig union case.
        /// Returns (`T`): The typed stored or computed value; ownership follows the enclosing type contract.
        pub fn make(comptime name: []const u8, payload: @FieldType(Fields, name)) T {
            inline for (cases) |item| {
                if (comptime std.mem.eql(u8, item.field_name, name)) return record_value.init(T, @unionInit(Fields, name, payload));
            }
            @compileError("Zig case is not part of this variant schema");
        }

        /// Project the selected variant payload.
        /// Parameters:
        /// - `name: comptime []const u8`: Compile-time stable, nonempty identity component validated at definition
        ///   time.
        /// - `value: *const T`: Borrowed input; keep its owner alive until the operation has copied or
        ///   joined it.
        /// Returns (`?*const @FieldType(Fields, name)`): selected variant payload, or `null` when the tag does not match.
        pub fn project(comptime name: []const u8, value: *const T) ?*const @FieldType(Fields, name) {
            inline for (cases) |item| {
                if (comptime std.mem.eql(u8, item.field_name, name)) {
                    if (!std.mem.eql(u8, @tagName(std.meta.activeTag(record_value.get(value).*)), name)) return null;
                    return &@field(record_value.get(value).*, name);
                }
            }
            @compileError("Zig case is not part of this variant schema");
        }

        fn at(env: *const R, name: []const u8, kind: @import("schema_issue.zig").Kind) outcomes.Exit(T, Issue) {
            var problem = Issue.init(env, .decode, kind);
            problem.prependField(name) catch {
                problem.deinit();
                return .{ .die = outcomes.Defect.out_of_memory("variant issue path allocation failed") };
            };
            return .{ .fail = problem };
        }

        fn decodeCase(comptime item: anytype, env: *const R, payload: *const std.json.Value, state: *structural.DecodeState) outcomes.Exit(caseCodecType(item).Decoded, Issue) {
            if (comptime item.nested) return item.codec.decodeWithin(env, payload, state);
            return switch (item.codec.decodeDirect(payload)) {
                .ok => |value| .{ .success = value },
                .err => |problem| .{ .fail = problem },
            };
        }

        fn encodeCase(comptime item: anytype, env: *const R, value: *const caseCodecType(item).Decoded, state: *structural.EncodeState) outcomes.Exit(std.json.Value, Issue) {
            if (comptime item.nested) return item.codec.encodeWithin(env, value, state);
            return switch (item.codec.encodeDirect(value)) {
                .ok => |encoded| .{ .success = encoded },
                .err => |problem| .{ .fail = problem },
            };
        }

        /// Decode immediately and return the typed validation outcome.
        /// Parameters:
        /// - `env: *const R`: Borrowed caller environment supplying allocator, I/O, and selected
        ///   capabilities.
        /// - `json: *const std.json.Value`: JSON value or document to decode, encode, or validate.
        /// Returns (`outcomes.Exit(T, Issue)`): Carries `T` on `.success` or `Issue` on `.fail`; `.die`, `.interrupted`, and `.finalization_failed` preserve other terminal causes.
        pub fn decodeDirect(env: *const R, json: *const std.json.Value) outcomes.Exit(T, Issue) {
            var state: structural.DecodeState = .{};
            return decodeWithin(env, json, &state);
        }

        /// Decode within the caller-supplied depth or size limits.
        /// Parameters:
        /// - `env: *const R`: Borrowed caller environment supplying allocator, I/O, and selected
        ///   capabilities.
        /// - `json: *const std.json.Value`: JSON value or document to decode, encode, or validate.
        /// - `state: *structural.DecodeState`: Mutable operation state, retained for the duration of this call.
        /// Returns (`outcomes.Exit(T, Issue)`): Carries `T` on `.success` or `Issue` on `.fail`; `.die`, `.interrupted`, and `.finalization_failed` preserve other terminal causes.
        pub fn decodeWithin(env: *const R, json: *const std.json.Value, state: *structural.DecodeState) outcomes.Exit(T, Issue) {
            if (json.* != .object) return .{ .fail = Issue.init(env, .decode, .{ .expected = .object }) };
            for (json.object.keys()) |key| {
                if (!std.mem.eql(u8, key, discriminator) and !std.mem.eql(u8, key, payload_name))
                    return at(env, key, .unknown_field);
            }
            const tag_json = json.object.get(discriminator) orelse return at(env, discriminator, .missing_field);
            if (tag_json != .string) return at(env, discriminator, .{ .expected = .string });
            if (!std.unicode.utf8ValidateSlice(tag_json.string)) return at(env, discriminator, .invalid_utf8);
            inline for (cases) |item| {
                if (std.mem.eql(u8, tag_json.string, item.wire_tag)) {
                    const payload = json.object.get(payload_name) orelse return at(env, payload_name, .missing_field);
                    const decoded = decodeCase(item, env, &payload, state);
                    return switch (decoded) {
                        .success => |value| .{ .success = record_value.init(T, @unionInit(Fields, item.field_name, value)) },
                        .fail => |original| blk: {
                            var issue = original;
                            issue.bindAllocator(env);
                            issue.prependField(payload_name) catch {
                                issue.deinit();
                                break :blk .{ .die = outcomes.Defect.out_of_memory("variant decode issue path allocation failed") };
                            };
                            break :blk .{ .fail = issue };
                        },
                        else => outcomes.castFailure(T, decoded),
                    };
                }
            }
            return at(env, discriminator, .{ .expected = .tagged_case });
        }

        /// Decode a value from its wire representation.
        /// Parameters:
        /// - `json: *const std.json.Value`: JSON value or document to decode, encode, or validate.
        /// Returns (`effects.Effect(T, Issue, R)`): typed tagged-union value selected by its encoded discriminator.
        pub fn decode(json: *const std.json.Value) effects.Effect(T, Issue, R) {
            return effects.Effect(T, Issue, R).fromBorrowed(std.json.Value, json, struct {
                fn run(input: *const std.json.Value, env: *const R) outcomes.Exit(T, Issue) {
                    return decodeDirect(env, input);
                }
            }.run);
        }

        /// Structural parents pass a scratch allocator derived from R. The
        /// resulting JSON value borrows that scratch storage until stringify.
        ///
        /// Parameters:
        /// - `env: *const R`: Borrowed caller environment supplying allocator, I/O, and selected
        ///   capabilities.
        /// - `value: *const T`: Borrowed input; keep its owner alive until the operation has copied or
        ///   joined it.
        /// - `temporary: std.mem.Allocator`: Temporary state retained only for the duration of this operation.
        /// Returns (`outcomes.Exit(std.json.Value, Issue)`): Carries `std.json.Value` on `.success` or `Issue` on `.fail`; `.die`, `.interrupted`, and `.finalization_failed` preserve other terminal causes.
        pub fn encodeValueDirect(env: *const R, value: *const T, temporary: std.mem.Allocator) outcomes.Exit(std.json.Value, Issue) {
            var state: structural.EncodeState = .{ .scratch = temporary };
            return encodeWithin(env, value, &state);
        }

        /// Encode within the caller-supplied depth or size limits.
        /// Parameters:
        /// - `env: *const R`: Borrowed caller environment supplying allocator, I/O, and selected
        ///   capabilities.
        /// - `value: *const T`: Borrowed input; keep its owner alive until the operation has copied or
        ///   joined it.
        /// - `state: *structural.EncodeState`: Mutable operation state, retained for the duration of this call.
        /// Returns (`outcomes.Exit(std.json.Value, Issue)`): Carries `std.json.Value` on `.success` or `Issue` on `.fail`; `.die`, `.interrupted`, and `.finalization_failed` preserve other terminal causes.
        pub fn encodeWithin(env: *const R, value: *const T, state: *structural.EncodeState) outcomes.Exit(std.json.Value, Issue) {
            var object: std.json.ObjectMap = .{};
            const active = @tagName(std.meta.activeTag(record_value.get(value).*));
            inline for (cases) |item| {
                if (std.mem.eql(u8, active, item.field_name)) {
                    object.put(state.scratch, discriminator, .{ .string = item.wire_tag }) catch
                        return .{ .die = outcomes.Defect.out_of_memory("variant encode discriminator allocation failed") };
                    const payload = @field(record_value.get(value).*, item.field_name);
                    const encoded = encodeCase(item, env, &payload, state);
                    switch (encoded) {
                        .success => |json_payload| object.put(state.scratch, payload_name, json_payload) catch
                            return .{ .die = outcomes.Defect.out_of_memory("variant encode payload allocation failed") },
                        .fail => |original| {
                            var issue = original;
                            issue.bindAllocator(env);
                            issue.prependField(payload_name) catch {
                                issue.deinit();
                                return .{ .die = outcomes.Defect.out_of_memory("variant encode issue path allocation failed") };
                            };
                            return .{ .fail = issue };
                        },
                        else => return outcomes.castFailure(std.json.Value, encoded),
                    }
                    return .{ .success = .{ .object = object } };
                }
            }
            unreachable; // Exhaustive comptime case validation above.
        }

        /// Encode directly into owned bytes.
        /// Parameters:
        /// - `env: *const R`: Borrowed caller environment supplying sealed `memory`, `work_region`, and optional `scratch`.
        /// - `value: *const T`: Borrowed input; keep its owner alive until the operation has copied or
        ///   joined it.
        /// Returns (`outcomes.Exit(outcomes.OwnedSlice(u8), Issue)`): Carries `outcomes.OwnedSlice(u8)` on `.success` or `Issue` on `.fail`; `.die`, `.interrupted`, and `.finalization_failed` preserve other terminal causes.
        pub fn encodeBytesDirect(env: *const R, value: *const T) outcomes.Exit(outcomes.OwnedSlice(u8), Issue) {
            const alloc = structural.workAllocator(env) orelse return .{ .die = outcomes.Defect.out_of_memory("variant encodeBytesDirect requires R.memory and work_region") };
            const scratch = structural.scratchAllocator(env) orelse return .{ .die = outcomes.Defect.out_of_memory("variant encodeBytesDirect requires R.memory/work_region or R.scratch") };
            var tracked = structural.TrackedScratch.init(scratch);
            defer tracked.deinit();
            var state: structural.EncodeState = .{ .scratch = tracked.allocator() };
            const encoded = encodeWithin(env, value, &state);
            const json = switch (encoded) {
                .success => |item| item,
                else => return outcomes.castFailure(outcomes.OwnedSlice(u8), encoded),
            };
            const bytes = std.json.Stringify.valueAlloc(alloc, json, .{}) catch
                return .{ .die = outcomes.Defect.out_of_memory("variant encodeBytesDirect stringify allocation failed") };
            return .{ .success = .{ .items = bytes, .allocator = alloc } };
        }

        /// Validate input immediately against this schema.
        /// Parameters:
        /// - `env: *const R`: Borrowed caller environment supplying sealed `memory`, `work_region`, and optional `scratch`.
        /// - `value: *const T`: Borrowed input; keep its owner alive until the operation has copied or
        ///   joined it.
        /// Returns (`outcomes.Exit(void, Issue)`): Carries no value on `.success` or `Issue` on `.fail`; `.die`, `.interrupted`, and `.finalization_failed` preserve other terminal causes.
        pub fn validateDirect(env: *const R, value: *const T) outcomes.Exit(void, Issue) {
            const scratch = structural.scratchAllocator(env) orelse return .{ .die = outcomes.Defect.out_of_memory("variant validateDirect requires R.memory/work_region or R.scratch") };
            var tracked = structural.TrackedScratch.init(scratch);
            defer tracked.deinit();
            var state: structural.EncodeState = .{ .scratch = tracked.allocator() };
            const checked = encodeWithin(env, value, &state);
            return switch (checked) {
                .success => .{ .success = {} },
                else => outcomes.castFailure(void, checked),
            };
        }

        /// Validate the value against its declared contract.
        /// Parameters:
        /// - `value: *const T`: Borrowed input; keep its owner alive until the operation has copied or
        ///   joined it.
        /// Returns (`effects.Effect(void, Issue, R)`): unit success when the discriminator and selected case satisfy the declared schema.
        pub fn validate(value: *const T) effects.Effect(void, Issue, R) {
            return effects.Effect(void, Issue, R).fromBorrowed(T, value, struct {
                fn run(input: *const T, env: *const R) outcomes.Exit(void, Issue) {
                    return validateDirect(env, input);
                }
            }.run);
        }

        /// Describe encoding to owned bytes as a lazy Effect.
        /// Parameters:
        /// - `value: *const T`: Borrowed input; keep its owner alive until the operation has copied or
        ///   joined it.
        /// Returns (`effects.Effect(outcomes.OwnedSlice(u8), Issue, R)`): owned JSON bytes for the selected tagged-union case.
        pub fn encodeBytes(value: *const T) effects.Effect(outcomes.OwnedSlice(u8), Issue, R) {
            return effects.Effect(outcomes.OwnedSlice(u8), Issue, R).fromBorrowed(T, value, struct {
                fn run(input: *const T, env: *const R) outcomes.Exit(outcomes.OwnedSlice(u8), Issue) {
                    return encodeBytesDirect(env, input);
                }
            }.run);
        }

        /// Parse encoded bytes immediately under declared limits.
        /// Parameters:
        /// - `env: *const R`: Borrowed caller environment supplying allocator, I/O, and selected
        ///   capabilities.
        /// - `bytes: []const u8`: Borrowed input; keep its owner alive until the operation has copied or
        ///   joined it.
        /// - `limits: @import("schema_builder.zig").ParseLimits`: Caller-selected, validated behavior or resource bounds; no hidden default
        ///   is installed.
        /// Returns (`outcomes.Exit(legacy.Parsed(T), Issue)`): Carries `legacy.Parsed(T)` on `.success` or `Issue` on `.fail`; `.die`, `.interrupted`, and `.finalization_failed` preserve other terminal causes.
        pub fn parseBytesDirect(
            env: *const R,
            bytes: []const u8,
            limits: @import("schema_builder.zig").ParseLimits,
        ) outcomes.Exit(legacy.Parsed(T), Issue) {
            return @import("schema_builder.zig").parseWith(T, env, bytes, .reject, limits, decodeDirect);
        }
    };
}
