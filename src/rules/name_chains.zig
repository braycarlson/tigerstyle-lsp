const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const naming = @import("naming.zig");
const naming_rust = @import("naming_rust.zig");
const scan = scylla.scan;
const Capacity = scylla.Front.Capacity.Semantic;
const Chains = @import("../linter.zig").Chains;
const Context = @import("context.zig");
const PythonSemantic = scylla.python.Semantic;
const PythonView = scylla.python.View;
const Span = scylla.Span;
const StaticAllocator = scylla.StaticAllocator;
const View = scylla.View;

annotated: Words,
bindings: Chains,
comprehension_variables: Chains,
declarations: Chains,
matchable: Words,
outer_scope: Words,
readers: Readers,
references: Chains,
shadowed: Words,
state: State,
streams: []Streams,

const NameChains = @This();
pub const Candidates = Chains.Candidates;

pub const ComprehensionVariables = struct {
    candidates: Candidates,

    pub fn count_max(variables: *const ComprehensionVariables) u32 {
        assert(variables.candidates.remaining < absent);

        return variables.candidates.remaining + 1;
    }

    pub fn next(variables: *ComprehensionVariables) ?u32 {
        const link = variables.candidates.next() orelse return null;

        assert(link < absent);

        return @divFloor(link, comprehension_link_count);
    }
};

pub const Streams = struct {
    first: u32,
    last: u32,

    const none: Streams = .{ .first = absent, .last = 0 };

    fn cover(streams: *Streams, node: u32) void {
        assert(node < absent);

        streams.first = @min(streams.first, node);
        streams.last = @max(streams.last, node);

        assert(streams.first <= streams.last);
    }
};

const Readers = struct {
    count: u32,
    offsets: [reader_count_max]u32,
    overflowed: bool,

    const empty: Readers = .{ .count = 0, .offsets = @splat(0), .overflowed = false };

    fn push(readers: *Readers, offset: u32) void {
        assert(readers.count <= reader_count_max);

        if (readers.count == reader_count_max) {
            readers.overflowed = true;

            return;
        }

        if (readers.count > 0) assert(readers.offsets[readers.count - 1] < offset);

        readers.offsets[readers.count] = offset;
        readers.count += 1;
    }
};

pub const ScopedName = struct { name: []const u8, scope: u32 };

const State = enum {
    built,
    unbuilt,
};

pub const WordsIn = struct {
    position: u32 = 0,
    text: []const u8,

    pub fn next(words: *WordsIn) ?[]const u8 {
        assert(words.position <= words.text.len);

        const rest = words.text[words.position..];

        const start = for (rest, 0..) |byte, index| {
            if (std.ascii.isDigit(byte)) continue;
            if (scan.is_identifier_part(byte)) break index;
        } else return null;

        const end = for (rest[start..], start..) |byte, index| {
            if (!scan.is_identifier_part(byte)) break index;
        } else rest.len;

        assert(start < end);

        words.position += @intCast(end);

        return rest[start..end];
    }
};

const Words = std.bit_set.Array(usize, head_count);
const absent = Chains.absent;
const comprehension_link_count: u32 = 2;
const head_count = Chains.head_count;
const reader_count_max: u32 = 64;

pub fn init(gpa: std.mem.Allocator, capacity: *const Capacity) std.mem.Allocator.Error!NameChains {
    assert(capacity.binding_count_max > 0);
    assert(capacity.reference_count_max > 0);

    var bindings: Chains = try .init(gpa, capacity.binding_count_max);
    errdefer bindings.deinit(gpa);

    var comprehension_variables: Chains = try .init(
        gpa,
        capacity.binding_count_max * comprehension_link_count,
    );

    errdefer comprehension_variables.deinit(gpa);

    var declarations: Chains = try .init(gpa, capacity.binding_count_max);
    errdefer declarations.deinit(gpa);

    var references: Chains = try .init(gpa, capacity.reference_count_max);
    errdefer references.deinit(gpa);

    return .{
        .annotated = .empty,
        .bindings = bindings,
        .comprehension_variables = comprehension_variables,
        .declarations = declarations,
        .matchable = .empty,
        .outer_scope = .empty,
        .readers = .empty,
        .references = references,
        .shadowed = .empty,
        .state = .unbuilt,
        .streams = try StaticAllocator.reserve(Streams, gpa, head_count),
    };
}

pub fn deinit(chains: *NameChains, gpa: std.mem.Allocator) void {
    assert(chains.bindings.links.len == chains.declarations.links.len);
    assert(chains.streams.len == head_count);

    StaticAllocator.release(Streams, gpa, chains.streams);
    chains.references.deinit(gpa);
    chains.declarations.deinit(gpa);
    chains.comprehension_variables.deinit(gpa);
    chains.bindings.deinit(gpa);
    chains.* = undefined;
}

pub fn reset(chains: *NameChains) void {
    chains.state = .unbuilt;

    assert(chains.state == .unbuilt);
}

pub fn ensure(chains: *NameChains, context: *const Context) void {
    assert(context.source.len <= std.math.maxInt(u32));

    if (chains.state == .built) return;

    const bindings = context.front.bindings();

    chains.bindings.clear(bindings.count());
    chains.declarations.clear(bindings.count());
    chains.references.clear(bindings.reference_count());

    for (0..bindings.count()) |position| {
        const index: u32 = @intCast(bindings.count() - position - 1);
        const name = bindings.at(index).name;

        chains.bindings.link(.{ .index = index, .slot = slot_of(context.span_text(name)) });
        chains.declarations.link(.{ .index = index, .slot = name.offset % head_count });
    }

    for (0..bindings.reference_count()) |position| {
        const index: u32 = @intCast(bindings.reference_count() - position - 1);
        const name = bindings.reference_at(index).name;

        chains.references.link(.{ .index = index, .slot = slot_of(context.span_text(name)) });
    }

    chains.scope_words_collect(context);
    chains.annotations_collect(context);
    chains.comprehension_variables_collect(context);
    chains.shadowed_collect(context);
    chains.matchable_collect(context);
    chains.streams_collect(context);
    chains.state = .built;

    assert(chains.bindings.count == bindings.count());
    assert(chains.references.count == bindings.reference_count());
}

fn scope_words_collect(chains: *NameChains, context: *const Context) void {
    assert(chains.state == .unbuilt);
    assert(context.tokens.len <= std.math.maxInt(u32));

    const conventions = context.conventions;
    var listed = false;

    chains.outer_scope = .empty;
    chains.readers = .empty;

    for (context.tokens, 0..) |token, position| {
        const word = context.text(token);

        switch (token.kind) {
            .keyword => listed = scan.word_listed(conventions.outer_scope_words, word),
            .newline => listed = false,
            else => if (listed) chains.outer_scope.set(slot_of(word)),
        }

        if (token.kind == .identifier) {
            const reads = naming.reads_the_scope(context, @intCast(position));

            if (reads) chains.readers.push(token.offset);
        }
    }
}

fn annotations_collect(chains: *NameChains, context: *const Context) void {
    assert(chains.state == .unbuilt);

    const front = context.front;

    chains.annotated = .empty;

    if (front.language != .python) return;

    for (front.nodes_of(.declaration)) |position| {
        const node = context.view(position).python;

        if (node.kind() == .ann_assign) chains.annotation_mark(context, node.child_at(1));
    }

    for (front.nodes_of(.parameter)) |position| {
        const node = context.view(position).python;

        if (node.kind() == .arg) chains.annotation_mark(context, node.child_first());
    }

    for (front.nodes_of(.function)) |position| {
        const function = context.view(position).python.as_function() orelse continue;

        chains.annotation_mark(context, function.returns_annotation());
    }

    assert(chains.annotated.count() <= head_count);
}

fn annotation_mark(chains: *NameChains, context: *const Context, held: ?PythonView) void {
    const annotation = held orelse return;

    assert(annotation.span().end() <= context.source.len);
    assert(chains.state == .unbuilt);

    for (context.tokens_in(annotation.span())) |token| {
        switch (token.kind) {
            .identifier, .string => {},
            else => continue,
        }

        var words: WordsIn = .{ .text = context.text(token) };

        for (0..token.length) |_| {
            const word = words.next() orelse break;

            chains.annotated.set(slot_of(word));
        }
    }
}

fn comprehension_variables_collect(chains: *NameChains, context: *const Context) void {
    assert(chains.state == .unbuilt);

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        .empty, .go, .javascript, .odin, .rust, .zig => return,
    };

    chains.comprehension_variables.clear(semantic.count() * comprehension_link_count);

    for (0..semantic.count()) |position| {
        const index: u32 = @intCast(semantic.count() - position - 1);
        const binding = semantic.at(index);
        const host = semantic.scope_at(binding.scope).extension.inlined_host;
        if (host == absent) continue;

        const name = context.mangled_text(binding.name);
        const outermost = comprehension_outermost(semantic, binding.scope);
        const link_first = index * comprehension_link_count;

        chains.comprehension_variables.link(.{
            .index = link_first + 1,
            .slot = slot_in(&.{ .name = name, .scope = outermost }),
        });

        chains.comprehension_variables.link(.{
            .index = link_first,
            .slot = slot_in(&.{ .name = name, .scope = host }),
        });
    }
}

fn comprehension_outermost(semantic: *const PythonSemantic, scope: u32) u32 {
    assert(scope < semantic.scope_count());

    const host = semantic.scope_at(scope).extension.inlined_host;

    assert(host < scope);

    var current = scope;

    for (0..semantic.scope_count()) |_| {
        const parent = semantic.scope_at(current).parent;
        if (parent == host) return current;

        current = parent;
    }

    unreachable;
}

fn shadowed_collect(chains: *NameChains, context: *const Context) void {
    assert(chains.state == .unbuilt);

    chains.shadowed = .empty;

    const bindings = context.front.bindings();

    const semantic = switch (bindings) {
        .python => |held| held,
        .empty, .go, .javascript, .odin, .rust, .zig => return,
    };

    for (semantic.reference_slice()) |*reference| {
        const target = switch (reference.resolution) {
            .bound => |binding| semantic.at(binding).scope,
            .builtin, .external, .maybe, .unresolved => continue,
        };

        if (semantic.scope_at(target).extension.inlined_host == absent) continue;

        const is_visible = naming.scope_is_ancestor(bindings, .{
            .ancestor = target,
            .descendant = reference.scope,
        });

        if (is_visible) continue;

        chains.shadowed_mark(bindings, &.{
            .name = context.mangled_text(reference.name),
            .scope = target,
        });
    }
}

fn shadowed_mark(
    chains: *NameChains,
    bindings: scylla.Front.Bindings,
    innermost: *const ScopedName,
) void {
    assert(chains.state == .unbuilt);
    assert(innermost.scope < bindings.scope_count());

    var scopes = bindings.scopes_from(innermost.scope);

    for (0..bindings.scope_count()) |_| {
        const scope = scopes.next() orelse return;
        if (scope == 0) return;

        chains.shadowed.set(slot_in(&.{ .name = innermost.name, .scope = scope }));
    }
}

fn matchable_collect(chains: *NameChains, context: *const Context) void {
    assert(chains.state == .unbuilt);

    chains.matchable = .empty;

    if (context.front.language != .rust) return;

    const bindings = context.front.bindings();

    for (0..bindings.count()) |position| {
        const binding = bindings.at(@intCast(position));
        if (!naming_rust.is_an_item(binding.class)) continue;

        const name = context.span_text(binding.name);

        assert(name.len > 0);

        if (std.ascii.isUpper(name[0])) continue;

        chains.matchable.set(slot_of(name));
    }
}

fn streams_collect(chains: *NameChains, context: *const Context) void {
    assert(chains.state == .unbuilt);
    assert(chains.streams.len == head_count);

    if (context.front.language != .rust) return;

    @memset(chains.streams, .none);

    for ([_]View.Category{ .attribute, .call }) |category| {
        for (context.front.nodes_of(category)) |position| {
            const node = context.view(position).rust;

            const is_a_stream = switch (node.kind()) {
                .attribute, .macro => true,
                else => false,
            };

            if (is_a_stream) chains.stream_mark(context, position);
        }
    }
}

fn stream_mark(chains: *NameChains, context: *const Context, stream: u32) void {
    assert(chains.state == .unbuilt);
    assert(stream < context.front.node_count());

    for (context.tokens_in(context.view(stream).span())) |token| {
        const text = context.text(token);

        switch (token.kind) {
            .identifier => chains.streams[slot_of(text)].cover(stream),
            .string => {
                if (std.mem.findAny(u8, text, "{$") == null) continue;

                var words: WordsIn = .{ .text = text };

                for (0..text.len) |_| {
                    const word = words.next() orelse break;

                    chains.streams[slot_of(word)].cover(stream);
                }
            },
            else => {},
        }
    }
}

pub fn may_read_scope(chains: *const NameChains, extent: Span) bool {
    assert(chains.state == .built);
    assert(extent.offset <= extent.end());
    assert(chains.readers.count <= reader_count_max);

    if (chains.readers.overflowed) return true;

    for (chains.readers.offsets[0..chains.readers.count]) |offset| {
        if (extent.contains(offset)) return true;
    }

    return false;
}

pub fn may_annotate(chains: *const NameChains, name: []const u8) bool {
    assert(chains.state == .built);
    assert(name.len > 0);

    for (name) |byte| {
        if (!scan.is_identifier_part(byte)) return true;
    }

    return chains.annotated.isSet(slot_of(name));
}

pub fn may_be_shadowed(chains: *const NameChains, scoped: *const ScopedName) bool {
    assert(chains.state == .built);
    assert(scoped.name.len > 0);

    return chains.shadowed.isSet(slot_in(scoped));
}

pub fn may_match_an_item(chains: *const NameChains, name: []const u8) bool {
    assert(chains.state == .built);
    assert(name.len > 0);

    return chains.matchable.isSet(slot_of(name));
}

pub fn may_name_outer_scope(chains: *const NameChains, name: []const u8) bool {
    assert(chains.state == .built);
    assert(name.len > 0);

    return chains.outer_scope.isSet(slot_of(name));
}

pub fn bindings_after(chains: *const NameChains, binding: u32) Candidates {
    assert(chains.state == .built);
    assert(binding < chains.bindings.count);

    return chains.bindings.candidates_after(binding);
}

pub fn bindings_at(chains: *const NameChains, offset: u32) Candidates {
    assert(chains.state == .built);
    assert(offset < absent);

    return chains.declarations.candidates(offset % head_count);
}

pub fn bindings_none(chains: *const NameChains) Candidates {
    assert(chains.state == .built);
    assert(chains.declarations.heads.len > 0);

    return .{ .chains = &chains.declarations, .pending = absent, .remaining = 0, .slot = 0 };
}

pub fn bindings_named(chains: *const NameChains, name: []const u8) Candidates {
    assert(chains.state == .built);
    assert(name.len > 0);

    return chains.bindings.candidates(slot_of(name));
}

pub fn comprehension_variables_in(
    chains: *const NameChains,
    scoped: *const ScopedName,
) ComprehensionVariables {
    assert(chains.state == .built);
    assert(scoped.name.len > 0);

    return .{ .candidates = chains.comprehension_variables.candidates(slot_in(scoped)) };
}

pub fn references_named(chains: *const NameChains, name: []const u8) Candidates {
    assert(chains.state == .built);
    assert(name.len > 0);

    return chains.references.candidates(slot_of(name));
}

pub fn streams_of(chains: *const NameChains, name: []const u8) ?Streams {
    assert(chains.state == .built);
    assert(name.len > 0);

    const streams = chains.streams[slot_of(name)];
    if (streams.first == absent) return null;

    assert(streams.first <= streams.last);

    return streams;
}

fn slot_in(scoped: *const ScopedName) u32 {
    assert(scoped.name.len > 0);
    assert(scoped.scope < absent);

    const parts = [_]u32{ scylla.python.identifier.hash(scoped.name), scoped.scope };
    const slot = std.hash.Fnv1a_32.hash(std.mem.asBytes(&parts)) % head_count;

    assert(slot < head_count);

    return slot;
}

fn slot_of(name: []const u8) u32 {
    assert(name.len <= std.math.maxInt(u32));

    const slot = scylla.python.identifier.hash(name) % head_count;

    assert(slot < head_count);

    return slot;
}

test "a chain yields each index of one slot in ascending order" {
    const gpa = std.testing.allocator;
    var chains: Chains = try .init(gpa, 6);
    defer chains.deinit(gpa);

    chains.clear(6);

    const slots = [_]u32{ 7, 9, 7, 7, 9, 7 };

    for (0..slots.len) |position| {
        const index: u32 = @intCast(slots.len - position - 1);

        chains.link(.{ .index = index, .slot = slots[index] });
    }

    const Case = struct { expected: []const u32, slot: u32 };

    const cases = [_]Case{
        .{ .expected = &.{ 0, 2, 3, 5 }, .slot = 7 },
        .{ .expected = &.{ 1, 4 }, .slot = 9 },
        .{ .expected = &.{}, .slot = 8 },
    };

    for (cases) |case| {
        var candidates = chains.candidates(case.slot);

        for (case.expected) |expected| {
            const found = candidates.next();

            try std.testing.expectEqual(expected, found);
        }

        const after = candidates.next();

        try std.testing.expectEqual(null, after);
    }

    chains.clear(6);

    var cleared = chains.candidates(7);
    const found = cleared.next();

    try std.testing.expectEqual(null, found);
}

test "the bindings after one continue its chain" {
    const gpa = std.testing.allocator;
    var chains: NameChains = try .init(gpa, &.{
        .binding_count_max = 5,
        .fact_count_max = 1,
        .reference_count_max = 1,
        .scope_count_max = 1,
    });

    defer chains.deinit(gpa);

    chains.bindings.clear(5);

    const slots = [_]u32{ 7, 9, 7, 7, 9 };

    for (0..slots.len) |position| {
        const index: u32 = @intCast(slots.len - position - 1);

        chains.bindings.link(.{ .index = index, .slot = slots[index] });
    }

    chains.state = .built;

    const Case = struct { binding: u32, expected: []const u32 };

    const cases = [_]Case{
        .{ .binding = 0, .expected = &.{ 2, 3 } },
        .{ .binding = 1, .expected = &.{4} },
        .{ .binding = 2, .expected = &.{3} },
        .{ .binding = 3, .expected = &.{} },
        .{ .binding = 4, .expected = &.{} },
    };

    for (cases) |case| {
        var following = chains.bindings_after(case.binding);

        for (case.expected) |expected| {
            const found = following.next();

            try std.testing.expectEqual(expected, found);
        }

        const after = following.next();

        try std.testing.expectEqual(null, after);
    }
}
