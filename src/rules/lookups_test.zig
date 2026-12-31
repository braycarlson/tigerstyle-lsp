const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_return_value = @import("assertion.zig").assert_return_value;
const assert_return_value_languages = @import("assertion.zig").assert_return_value_languages;
const naming = @import("naming.zig");
const no_dynamic_alloc_languages = @import("memory.zig").no_dynamic_alloc_languages;
const support = @import("support.zig");
const testing = @import("testing.zig");
const CallbackNames = @import("callback_names.zig");
const Context = @import("context.zig");
const DivisionNames = @import("control.zig").DivisionNames;
const Extent = @import("name_uses.zig").Extent;
const FieldTypes = @import("memory.zig").FieldTypes;
const Fixture = testing.Fixture;
const ImportWords = @import("python_import_words.zig");
const ImportedNames = @import("imported_names.zig");
const Language = scylla.Language;
const NamedTokens = @import("named_tokens.zig");
const ParsedEnums = @import("parsed_enums.zig");
const Positions = @import("../linter.zig").NamePostings.Positions;
const PythonTargets = @import("python_targets.zig");
const Range = @import("../linter.zig").NamePostings.Range;
const RelatedManagers = @import("memory.zig").RelatedManagers;
const Semantic = scylla.python.Semantic;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;

const Sample = struct {
    language: Language,
    source: []const u8,
};

const Probe = struct {
    name: []const u8,
    span: Span,
};

const Probes = struct {
    context: *const Context,
    node: u32,
    token: u32,

    fn next(probes: *Probes) ?Probe {
        const context = probes.context;
        const node_count = context.front.node_count();

        for (0..context.tokens.len * node_count + 1) |_| {
            if (probes.token == context.tokens.len) return null;

            if (probes.node == node_count) {
                probes.node = 0;
                probes.token += 1;

                continue;
            }

            const view = context.view(probes.node);

            if (!opens_a_name(context, probes.token)) {
                probes.node = node_count;

                continue;
            }

            probes.node += 1;

            switch (view.category()) {
                .block, .branch, .file, .function, .loop => {},
                else => continue,
            }

            return .{
                .name = context.text(context.tokens[probes.token]),
                .span = view.span(),
            };
        }

        unreachable;
    }

    fn of(context: *const Context) Probes {
        assert(context.tokens.len > 0);
        assert(context.front.node_count() > 0);

        return .{ .context = context, .node = 0, .token = 0 };
    }
};

const python: Sample = .{
    .language = .python,
    .source =
    \\import os
    \\import os.path as paths, sys as system
    \\from typing import Callable, Optional as Maybe
    \\from typing import (Optional as Maybe, Sequence)
    \\from shapes import *
    \\from .inner import Held as Kept
    \\try:
    \\    from other import Maybe
    \\except ImportError as error:
    \\    Maybe = None
    \\Handler = Callable[[int], None]
    \\limit: int = 3
    \\class Held(Kept):
    \\    size = 1
    \\    def read(self, index, held):
    \\        held[index] = self.size
    \\        held[index + 1][self.size] = index
    \\        assert index > 0, f"{index} of {limit:>3} and {{index}} {index}"
    \\        for _ in held:
    \\            index += 1
    \\        if index > limit and held:
    \\            raise ValueError("%s" % held)
    \\        total = index if held else None
    \\        del held
    \\        return total
    \\def outer(run: Handler, items, *, limit=limit):
    \\    total = count = 0
    \\    (total, count), *rest = items
    \\    for index, item in enumerate(items):
    \\        total += item.size
    \\        with open(item.name) as held, item as other:
    \\            held.size = total
    \\        if (found := item.first) is not None:
    \\            run(found)
    \\    items.sort()
    \\    def inner(index):
    \\        nonlocal total
    \\        total = items[index]
    \\        _ = total
    \\        def deeper(): return [_ for _ in rest] + [lambda: _]
    \\        return _, total
    \\    try:
    \\        inner(total)
    \\    except (ValueError, TypeError) as error:
    \\        raise error
    \\    while count:
    \\        count -= 1
    \\        if count == limit:
    \\            break
    \\        continue
    \\    return [inner, total], count
    \\_ = limit
    \\values = [lambda index: _ + values[index] for _ in range(limit)]
    \\
    ,
};

const rust: Sample = .{
    .language = .rust,
    .source =
    \\use std::collections::HashMap as Map;
    \\type Handler = fn(u32) -> u32;
    \\struct Held { size: u32, items: Vec<u32> }
    \\trait Shape { fn read(&self, index: usize) -> u32; }
    \\impl Shape for Held {
    \\    fn read(&self, index: usize) -> u32 {
    \\        assert!(index < self.items.len(), "{index} of {size:>1$} {0:index$}", self.size);
    \\        let mut total = self.items[index];
    \\        for item in &self.items { total += item; }
    \\        while total > 9 { total -= 1; }
    \\        total = total.max(1);
    \\        if total == 0 { panic!("{total} of {index}"); }
    \\        println!("{total:?} {{index}}", total = total);
    \\        return total;
    \\    }
    \\}
    \\fn outer(run: Handler, items: &[u32], held: &'static Held) -> u32 {
    \\    fn inner(index: u32) -> u32 { index + 1 }
    \\    let (first, second) = (items[0], items[held.size as usize]);
    \\    let total = run(first) + inner(second);
    \\    let closure = |index: u32| { return index + total; };
    \\    debug_assert!(total > 0);
    \\    if first > second { unreachable!(); }
    \\    return closure(total);
    \\}
    \\
    ,
};

const typescript: Sample = .{
    .language = .typescript,
    .source =
    \\type Handler = (size: number) => void;
    \\type Maybe<T> = T | null;
    \\type Handler2 = Handler;
    \\interface Shape { size: number; run(handler: Handler): void; "run"(): void }
    \\interface Caller { (size: number): void }
    \\export function outer(run: Handler, items: number[], ...rest: Shape[]): unknown {
    \\  const held = items[rest.length - 1];
    \\  let total = 0, count = held;
    \\  for (let index = 0; index < items.length; index += 1) {
    \\    total += items[index];
    \\    console.assert(index >= 0, "index");
    \\    assert(index >= 0);
    \\    if (index > held && total) { return total; }
    \\  }
    \\  function inner(index: number): number { total = items[index + count]; return total; }
    \\  const { size, run: other } = rest[0];
    \\  run(size);
    \\  other(run);
    \\  if (!count) throw new Error("empty");
    \\  count++;
    \\  --count;
    \\  return (size, [inner, (total)]);
    \\}
    \\class Held implements Shape {
    \\  size = 1;
    \\  run(handler: Handler): void { handler(this.size); this.size++; }
    \\}
    \\const values = [1, 2].map((index) => { return index; });
    \\
    ,
};

const zig: Sample = .{
    .language = .zig,
    .source =
    \\const std = @import("std");
    \\const assert = std.debug.assert;
    \\const Handler = *const fn (u32) void;
    \\const Held = struct {
    \\    items: []const u32,
    \\    size: u32,
    \\    const Handler = *const fn (*Store) void;
    \\    const Store = @This();
    \\    fn read(held: *Store, index: u32, run: Store.Handler) u32 {
    \\        assert(index < held.items.len);
    \\        var total = held.items[index];
    \\        for (held.items[0..index]) |item| total += item;
    \\        while (total > 9) total -= 1;
    \\        if (total == 0) unreachable;
    \\        held.size = total;
    \\        run(held);
    \\        return total;
    \\    }
    \\};
    \\fn outer(run: Handler, items: []const u32) u32 {
    \\    const inner = struct { fn of(index: u32) u32 { return index + 1; } }.of;
    \\    const first, var second = .{ items[0], items[items[1]] };
    \\    second += first;
    \\    assert(second > first);
    \\    if (first > second) @panic("first");
    \\    run(second);
    \\    second, _ = .{ inner(second), first };
    \\    return inner(second);
    \\}
    \\
    ,
};

const samples = [_]Sample{ python, rust, typescript, zig };

fn opens_a_name(context: *const Context, position: u32) bool {
    assert(position < context.tokens.len);

    const token = context.tokens[position];
    if (token.kind != .identifier) return false;

    for (context.tokens[0..position]) |held| {
        if (std.mem.eql(u8, context.text(held), context.text(token))) return false;
    }

    return true;
}

fn next_other(tokens: *NamedTokens.Tokens, previous: ?u32) ?u32 {
    assert(tokens.name.len > 0);

    for (0..tokens.rows.len + 1) |_| {
        const position = tokens.next() orelse return null;
        if (position != previous) return position;
    }

    return null;
}

fn expect_tokens(context: *const Context, probe: *const Probe) !void {
    var fields = context.interpolations(probe.name, probe.span);
    var names = context.identifiers(probe.name, probe.span);
    var previous: ?u32 = null;

    assert(probe.span.end() <= context.source.len);

    for (context.tokens, 0..) |token, index| {
        if (!probe.span.contains(token.offset)) continue;

        const position: u32 = @intCast(index);
        const text = context.text(token);
        const names_a_value = token.kind == .identifier or token.is_keyword(.assert);

        if (names_a_value) {
            if (!std.mem.eql(u8, text, probe.name)) continue;

            const found = names.next();

            try std.testing.expectEqual(position, found);
        } else {
            if (token.kind != .string) continue;
            if (!NamedTokens.strings_interpolate(context.front.language)) continue;
            if (!support.interpolates(&.{ .name = probe.name, .text = text })) continue;

            previous = next_other(&fields, previous);

            try std.testing.expectEqual(position, previous);
        }
    }

    const field_after = next_other(&fields, previous);
    const name_after = names.next();

    try std.testing.expectEqual(null, field_after);
    try std.testing.expectEqual(null, name_after);
}

test "the tokens of a name are the ones that a scan of the span finds" {
    for (&samples) |*sample| {
        var fixture: Fixture = undefined;
        try fixture.init(sample.language, sample.source);
        defer fixture.deinit();

        const context = &fixture.context;
        var probes: Probes = .of(context);

        for (0..context.tokens.len * context.front.node_count()) |_| {
            const probe = probes.next() orelse break;

            try expect_tokens(context, &probe);
        }
    }
}

test "the fields of a string are found once the memory for words is full" {
    for ([_]*const Sample{ &python, &rust }) |sample| {
        var fixture: Fixture = undefined;
        try fixture.init(sample.language, sample.source);
        defer fixture.deinit();

        const context = &fixture.context;
        const gpa = std.testing.allocator;
        const whole = context.view(0).span();
        const count: u32 = @intCast(context.tokens.len);
        var named: NamedTokens = try .init(gpa, count);
        defer named.deinit(gpa);

        named.ensure(context);
        named.overflowed = true;

        for (context.tokens) |token| {
            if (token.kind != .identifier) continue;

            const name = context.text(token);

            var fields = named.interpolations(context, .{
                .name = name,
                .range = .{ .end = count, .start = 0 },
            });

            var listed = context.interpolations(name, whole);
            var previous: ?u32 = null;

            for (0..count) |_| {
                previous = next_other(&listed, previous) orelse break;

                const found = fields.next();

                try std.testing.expectEqual(previous, found);
            }

            const after = fields.next();

            try std.testing.expectEqual(null, after);
        }
    }
}

test "the scopes of a node are the ones that a scan of all scopes finds" {
    for (&samples) |*sample| {
        var fixture: Fixture = undefined;
        try fixture.init(sample.language, sample.source);
        defer fixture.deinit();

        const context = &fixture.context;
        const bindings = context.front.bindings();

        try std.testing.expect(bindings.scope_count() > 3);

        for (0..context.front.node_count()) |position| {
            const node: u32 = @intCast(position);
            var scopes = context.scopes().opened_by(node);
            var first: ?u32 = null;

            for (0..bindings.scope_count()) |index| {
                const scope: u32 = @intCast(index);
                if (bindings.scope_at(scope).node != node) continue;

                const found = scopes.next();

                try std.testing.expectEqual(scope, found);

                first = first orelse scope;
            }

            const after = scopes.next();

            try std.testing.expectEqual(null, after);
            try std.testing.expectEqual(first, context.scopes().first(node));
        }
    }
}

test "the facts of a binding are the ones that a scan of all facts finds" {
    for (&samples) |*sample| {
        var fixture: Fixture = undefined;
        try fixture.init(sample.language, sample.source);
        defer fixture.deinit();

        const context = &fixture.context;
        const facts = context.front.facts();
        var found_count: u32 = 0;

        for (0..context.front.bindings().count()) |position| {
            const binding: u32 = @intCast(position);
            var held = context.facts_of(binding);

            for (facts) |*fact| {
                if (fact.binding.unwrap() != binding) continue;

                const found = held.next();

                try std.testing.expectEqual(fact, found);

                found_count += 1;
            }

            const after = held.next();

            try std.testing.expectEqual(null, after);
        }

        for (facts) |*fact| {
            if (fact.binding.unwrap() == null) found_count += 1;
        }

        try std.testing.expectEqual(facts.len, found_count);
    }
}

fn fact_name(context: *const Context, fact: *const scylla.Front.Fact) []const u8 {
    assert(fact.local.end() <= context.source.len);
    assert(fact.specifier.end() <= context.source.len);

    return context.span_text(if (fact.local.length > 0) fact.local else fact.specifier);
}

test "the facts of a name are the ones that a scan of all facts finds" {
    for (&samples) |*sample| {
        var fixture: Fixture = undefined;
        try fixture.init(sample.language, sample.source);
        defer fixture.deinit();

        const context = &fixture.context;
        const facts = context.front.facts();

        for (facts) |*wanted| {
            const name = fact_name(context, wanted);
            var held = context.facts_named(name);

            for (facts) |*fact| {
                if (!std.mem.eql(u8, fact_name(context, fact), name)) continue;

                const found = held.next();

                try std.testing.expectEqual(fact, found);
            }

            const after = held.next();

            try std.testing.expectEqual(null, after);
        }
    }
}

fn expect_bindings(context: *const Context, probe: *const Probe) !u32 {
    const bindings = context.front.bindings();
    var expected: u32 = 0;
    var found: u32 = 0;
    var previous: Span = .empty;
    var within = context.bindings_within(probe.name, probe.span);

    assert(probe.name.len > 0);
    assert(probe.span.end() <= context.source.len);

    for (0..bindings.count()) |position| {
        const name = bindings.at(@intCast(position)).name;
        if (name.offset < probe.span.offset) continue;
        if (name.end() > probe.span.end()) continue;
        if (std.mem.eql(u8, context.span_text(name), probe.name)) expected += 1;
    }

    for (0..bindings.count()) |_| {
        const name = bindings.at(within.next() orelse break).name;

        try std.testing.expectEqualStrings(probe.name, context.span_text(name));
        try std.testing.expect(name.offset >= @max(previous.offset, probe.span.offset));
        try std.testing.expect(name.end() <= probe.span.end());

        found += 1;
        previous = name;
    }

    const after = within.next();

    try std.testing.expectEqual(null, after);
    try std.testing.expectEqual(expected, found);

    return found;
}

test "the bindings of a name are the ones that a scan of the span finds" {
    for (&samples) |*sample| {
        var fixture: Fixture = undefined;
        try fixture.init(sample.language, sample.source);
        defer fixture.deinit();

        const context = &fixture.context;
        var count: u32 = 0;
        var probes: Probes = .of(context);

        for (0..context.tokens.len * context.front.node_count()) |_| {
            const probe = probes.next() orelse break;

            count += try expect_bindings(context, &probe);
        }

        try std.testing.expect(count > 20);
    }
}

fn expect_callback(context: *const Context, key: *const CallbackNames.Key) !u32 {
    assert(key.name.len > 0);

    const callbacks = context.callbacks();
    const is_a_member = context.front.language == .zig and key.owner != CallbackNames.owner_file;
    var expected: ?u32 = null;
    var listed: u32 = 0;
    var aliases = support.alias_candidates(context);

    for (0..context.front.node_count()) |_| {
        const held = aliases.next() orelse break;
        const name = support.callback_alias_name(context, held) orelse continue;
        const matches = key.owner == CallbackNames.owner_file and std.mem.eql(u8, name, key.name);
        if (matches) expected = expected orelse held.index();
    }

    if (is_a_member) {
        for (context.front.nodes_of(.declaration)) |position| {
            const held = context.view(position);
            if (held.parent().?.index() != key.owner) continue;
            if (held.parent().?.category() != .@"struct") continue;

            const name = support.callback_alias_name(context, held) orelse continue;
            if (std.mem.eql(u8, name, key.name)) expected = expected orelse position;
        }
    }

    const found = callbacks.first(key);

    if (expected) |node| {
        try std.testing.expectEqual(node, callbacks.entry_at(found.?).node);

        return 1;
    }

    if (found) |index| {
        try std.testing.expectEqual(null, callbacks.entry_at(index).node);

        var called = support.called_types(context);

        for (0..context.front.node_count()) |_| {
            const name = called.next() orelse break;
            if (std.mem.eql(u8, name, key.name)) listed += 1;
        }

        try std.testing.expect(listed > 0);
    }

    return listed;
}

test "a callback name is the first one that a scan of the file finds" {
    for (&samples, [_]u32{ 1, 1, 1, 2 }) |*sample, expected| {
        var fixture: Fixture = undefined;
        try fixture.init(sample.language, sample.source);
        defer fixture.deinit();

        const context = &fixture.context;
        var found: u32 = 0;

        for (context.tokens, 0..) |token, position| {
            if (!opens_a_name(context, @intCast(position))) continue;

            const name = context.text(token);

            found += try expect_callback(context, &.{ .name = name });

            for (context.front.nodes_of(.@"struct")) |owner| {
                found += try expect_callback(context, &.{ .name = name, .owner = owner });
            }
        }

        try std.testing.expectEqual(expected, found);
    }
}

const mentioned =
    \\from __future__ import annotations
    \\from typing import TypeVar, cast
    \\import size
    \\size = TypeVar("size")
    \\ﬁrst: "size" = cast("list[size]", None)
    \\def size(first: "size", second: "dict[first, ﬁrst]" = first) -> "size[first]":
    \\    global wide, first
    \\    first = wide = second
    \\    del first
    \\    size = cast("li" "st[size]", cast("\x73ize", first))
    \\    held: "list[(found := size)]" = [size for size in size if size]
    \\    def inner(size, __hidden=size):
    \\        nonlocal held
    \\        held = size = __hidden = "size {size} {held}"
    \\        size += lambda held=held: (held, size, wide)
    \\        return cast("held[size, wide, __hidden]", size)
    \\    class Held(size):
    \\        size = wide = __hidden = size
    \\        def read(self, wide: "size | wide") -> "Held | __hidden":
    \\            return self.size, size, wide, self.__hidden, __hidden
    \\    return found, held
    \\size = wide = ｗide = first
    \\
;

const Named = struct {
    first: ?Span = null,
    is_named: bool = false,
    last: ?Span = null,

    fn cover(named: *Named, options: struct { name: Span, range: Span }, counts: bool) void {
        assert(options.range.offset <= options.range.end());
        assert(options.name.length > 0);

        if (options.name.offset < options.range.offset) return;
        if (options.name.end() > options.range.end()) return;

        named.is_named = true;

        if (!counts) return;

        const first = named.first orelse options.name;
        const last = named.last orelse options.name;

        named.first = if (options.name.offset < first.offset) options.name else first;
        named.last = if (options.name.end() > last.end()) options.name else last;
    }
};

fn named_by_scan(semantic: *const Semantic, wanted: u32, range: Span) Named {
    assert(wanted < semantic.count());
    assert(range.offset <= range.end());

    const binding = semantic.at(wanted);
    var named: Named = .{};

    for (0..semantic.count()) |position| {
        const held = semantic.at(@intCast(position));
        if (held.scope != binding.scope) continue;
        if (held.name_hash != binding.name_hash) continue;

        const class = scylla.python.semantic.Rules.class_of(held.kind);

        named.cover(.{ .name = held.name, .range = range }, class == .local);

        for (semantic.reference_slice()) |*reference| {
            const bound = switch (reference.resolution) {
                .bound => |bound| bound,
                .builtin, .external, .maybe, .unresolved => continue,
            };

            if (bound == position) named.cover(.{ .name = reference.name, .range = range }, true);
        }
    }

    return named;
}

test "TIGER-1869 the mentions of a python name are the ones that a scan of the names finds" {
    for ([_][]const u8{ mentioned, python.source }) |source| {
        var fixture: Fixture = undefined;
        try fixture.init(.python, source);
        defer fixture.deinit();

        const context = &fixture.context;
        const semantic = context.front.bindings().python;
        const mentions = context.mentions();
        var absent: u32 = 0;
        var found: u32 = 0;

        for (0..context.front.node_count()) |position| {
            const range = context.view(@intCast(position)).span();

            for (0..semantic.count()) |index| {
                const binding: u32 = @intCast(index);
                const expected = named_by_scan(semantic, binding, range);

                try std.testing.expectEqual(expected.first, mentions.use_first(binding, range));
                try std.testing.expectEqual(expected.last, mentions.use_last(binding, range));

                const is_named = mentions.is_named_in(binding, range);

                try std.testing.expectEqual(expected.is_named, is_named);

                if (expected.first == null) absent += 1 else found += 1;
            }
        }

        try std.testing.expect(absent > 100);
        try std.testing.expect(found > 100);
    }
}

fn is_within(semantic: *const Semantic, options: struct { ancestor: u32, scope: u32 }) bool {
    assert(options.ancestor < semantic.scope_count());
    assert(options.scope < semantic.scope_count());

    var current = options.scope;

    for (0..semantic.scope_count()) |_| {
        if (current == options.ancestor) return true;

        const parent = semantic.scope_at(current).parent;
        if (parent >= semantic.scope_count()) return false;

        current = parent;
    }

    return false;
}

fn reads_an_outer_discard(context: *const Context, scope: u32) bool {
    const semantic = context.front.bindings().python;

    assert(scope < semantic.scope_count());

    for (semantic.reference_slice()) |*reference| {
        if (reference.context != .load) continue;
        if (!std.mem.eql(u8, reference.name.text(context.source), "_")) continue;
        if (!is_within(semantic, .{ .ancestor = scope, .scope = reference.scope })) continue;

        const binding_scope = switch (reference.resolution) {
            .bound => |bound| semantic.at(bound).scope,
            .builtin, .external, .maybe, .unresolved => return true,
        };

        if (binding_scope == scope) return true;
        if (!is_within(semantic, .{ .ancestor = scope, .scope = binding_scope })) return true;
    }

    return false;
}

test "a scope reads a discard from outside when a scan of all references says so" {
    var fixture: Fixture = undefined;
    try fixture.init(python.language, python.source);
    defer fixture.deinit();

    const context = &fixture.context;
    const count = context.front.bindings().scope_count();
    var found: u32 = 0;

    for (0..count) |position| {
        const scope: u32 = @intCast(position);
        const reads = context.discard_reads_of().from_outside(scope);

        try std.testing.expectEqual(reads_an_outer_discard(context, scope), reads);

        if (reads) found += 1;
    }

    try std.testing.expect(found > 2);
    try std.testing.expect(found < count);
}

const Use = enum { asserted, guarded, stepped, written };

fn uses_the_name(context: *const Context, use: Use, position: u32, name: []const u8) bool {
    assert(name.len > 0);
    assert(position < @max(context.front.node_count(), context.tokens.len));

    switch (use) {
        .asserted => {
            if (!assert_return_value.asserts(context, position)) return false;

            const range = assert_return_value.assertion_range(context, position) orelse
                return false;

            return holds_name(context, context.tokens[range.start..range.end], name);
        },
        .guarded => {
            const view = context.view(position);
            if (view.category() != .branch) return false;

            const span = assert_return_value_languages.guard_condition_span(context, view) orelse
                return false;

            return holds_name(context, context.tokens_in(span), name);
        },
        .stepped => {
            if (!holds_name(context, context.tokens[position .. position + 1], name)) return false;

            const follows = position > 0 and steps(context, position - 1, false);
            if (follows) return true;
            return position + 1 < context.tokens.len and steps(context, position + 1, true);
        },
        .written => {
            const target = written_by(context, context.view(position)) orelse return false;

            return holds_name(context, context.tokens_in(target.span()), name);
        },
    }
}

fn steps(context: *const Context, position: u32, assigns: bool) bool {
    assert(position < context.tokens.len);

    const token = context.tokens[position];
    if (assert_return_value.increments(context, token)) return true;
    return assigns and assert_return_value.assigns_by_operator(context, token);
}

fn written_by(context: *const Context, view: View) ?View {
    assert(view.index() < context.front.node_count());

    const writes = switch (view) {
        .javascript => |held| switch (held.kind()) {
            .assignment_expression,
            .augmented_assignment_expression,
            .update_expression,
            .variable_declarator,
            => true,
            else => false,
        },
        .python => |held| switch (held.kind()) {
            .ann_assign, .assign, .aug_assign, .named_expr => true,
            else => false,
        },
        .go, .odin, .rust, .zig => view.category() == .assignment,
    };

    return if (writes) view.child_first() else null;
}

fn holds_name(context: *const Context, tokens: []const Token, name: []const u8) bool {
    assert(name.len > 0);
    assert(tokens.len <= context.tokens.len);

    for (tokens) |token| {
        if (token.kind != .identifier) continue;
        if (std.mem.eql(u8, context.text(token), name)) return true;
    }

    return false;
}

fn positions_of(context: *const Context, use: Use, probe: *const Probe) Positions {
    assert(probe.name.len > 0);

    const extent: Extent = .of(probe.span);

    assert(extent.until <= context.source.len);

    return switch (use) {
        .asserted => context.uses().assertions(context, probe.name, extent),
        .guarded => context.uses().guards(context, probe.name, extent),
        .stepped => context.uses().steps(context, probe.name, extent),
        .written => context.uses().writes(context, probe.name, extent),
    };
}

fn expect_uses(context: *const Context, use: Use, probe: *const Probe) !u32 {
    assert(probe.span.end() <= context.source.len);

    var found = positions_of(context, use, probe);
    var next = found.next();
    var count: u32 = 0;

    const limit = switch (use) {
        .asserted, .stepped => context.tokens.len,
        .guarded, .written => context.front.node_count(),
    };

    for (0..limit) |index| {
        const position: u32 = @intCast(index);

        const offset = switch (use) {
            .asserted, .stepped => context.tokens[position].offset,
            .guarded, .written => context.view(position).span().offset,
        };

        const listed = next == position;

        for (0..limit) |_| {
            if (next != position) break;

            next = found.next();
        }

        if (listed) try std.testing.expect(probe.span.contains(offset));
        if (!probe.span.contains(offset)) continue;
        if (!uses_the_name(context, use, position, probe.name)) continue;

        try std.testing.expect(listed);

        count += 1;
    }

    try std.testing.expectEqual(null, next);

    assert(count <= limit);

    return count;
}

test "the uses of a name hold every one that a scan of the span finds" {
    for (&samples) |*sample| {
        var fixture: Fixture = undefined;
        try fixture.init(sample.language, sample.source);
        defer fixture.deinit();

        const context = &fixture.context;

        for ([_]Use{ .asserted, .guarded, .stepped, .written }) |use| {
            const unused = sample.language == .typescript and use == .guarded;
            var count: u32 = 0;
            var probes: Probes = .of(context);

            for (0..context.tokens.len * context.front.node_count()) |_| {
                const probe = probes.next() orelse break;

                count += try expect_uses(context, use, &probe);
            }

            try std.testing.expectEqual(!unused, count > 0);
        }
    }
}

fn declares(view: View) bool {
    assert(view.index() < view.node_count());

    if (view == .javascript) return view.javascript.kind() == .variable_declarator;
    return view.as_declaration() != null;
}

test "TIGER-1896 the declarations of a name are the writes of it that declare" {
    for (&samples) |*sample| {
        if (sample.language == .python) continue;

        var fixture: Fixture = undefined;
        try fixture.init(sample.language, sample.source);
        defer fixture.deinit();

        const context = &fixture.context;
        var probes: Probes = .of(context);

        for (0..context.tokens.len * context.front.node_count()) |_| {
            const probe = probes.next() orelse break;
            const extent: Extent = .of(probe.span);
            var found = context.uses().declarations(context, probe.name, extent);
            var next = found.next();
            var writes = context.uses().writes(context, probe.name, extent);

            for (0..writes.remaining()) |_| {
                const written = writes.next() orelse break;

                if (next == written) {
                    next = found.next();
                } else {
                    try std.testing.expect(!declares(context.view(written)));
                }
            }

            try std.testing.expectEqual(null, next);
        }
    }
}

const imported =
    \\import held, held as kept, size.held as held
    \\from first import held, last as held, held
    \\from first import held
    \\from second import held as last, last
    \\from first import (held, last)
    \\import held
    \\def run():
    \\    from third import held
    \\    from third import held as last, held
    \\    from fourth import *
    \\    import first.held, second as held
    \\    return held, last, kept, second, first, size
    \\
;

test "the origins of an imported name are the ones that a scan of the imports finds" {
    try expect_origins(python.source, &.{ .count = 2, .name = "Maybe" });
    try expect_origins(imported, &.{ .count = 4, .name = "held" });
    try expect_origins(imported, &.{ .count = 3, .name = "last" });
}

const Wanted = struct {
    count: u32,
    name: []const u8,
};

fn expect_origins(source: []const u8, wanted: *const Wanted) !void {
    assert(source.len > 0);
    assert(wanted.count > 0);
    assert(wanted.name.len > 0);

    var fixture: Fixture = undefined;
    try fixture.init(.python, source);
    defer fixture.deinit();

    const context = &fixture.context;
    const gpa = std.testing.allocator;
    var full: ImportedNames = try .init(gpa, 1);
    defer full.deinit(gpa);

    full.ensure(context.front);

    try std.testing.expect(full.overflowed);

    for (context.tokens, 0..) |token, position| {
        if (!opens_a_name(context, @intCast(position))) continue;

        const name = context.text(token);
        var origins = context.origins_of(name);
        var scanned = full.origins_of(name);
        var expected: [8]ImportedNames.Origin = undefined;
        var count: u32 = 0;

        for (0..context.front.nodes_of(.import).len) |_| {
            const origin = scanned.next() orelse break;
            if (holds_origin(expected[0..count], &origin)) continue;

            expected[count] = origin;
            count += 1;
        }

        for (expected[0..count]) |*origin| {
            const found = origins.next().?;

            try std.testing.expectEqualStrings(origin.module, found.module);
            try std.testing.expectEqualStrings(origin.name, found.name);
        }

        const after = origins.next();

        try std.testing.expectEqual(null, after);

        if (std.mem.eql(u8, name, wanted.name)) try std.testing.expectEqual(wanted.count, count);
    }
}

fn holds_origin(origins: []const ImportedNames.Origin, wanted: *const ImportedNames.Origin) bool {
    assert(wanted.module.len > 0);

    for (origins) |*origin| {
        if (!std.mem.eql(u8, origin.module, wanted.module)) continue;
        if (std.mem.eql(u8, origin.name, wanted.name)) return true;
    }

    return false;
}

const Returned = struct {
    function: []const u8,
    name: []const u8,
};

fn function_name(context: *const Context, node: u32) []const u8 {
    assert(node < context.front.node_count());

    const function = context.view(node).as_function() orelse return "";
    const token = function.name_token() orelse return "";

    return context.front_text(token);
}

fn expect_returned(sample: *const Sample, expected: []const Returned) !void {
    assert(expected.len > 0);

    var fixture: Fixture = undefined;
    try fixture.init(sample.language, sample.source);
    defer fixture.deinit();

    const context = &fixture.context;
    const held = &context.indexes.?.returned_names;

    held.ensure(context);

    try std.testing.expectEqual(expected.len, held.entries.count());

    for (expected, 0..) |row, position| {
        const entry = held.entries.get(@intCast(position));
        const name = context.span_text(entry.name);

        try std.testing.expectEqualStrings(row.name, name);
        try std.testing.expectEqualStrings(row.function, function_name(context, entry.function));

        var returns = context.returns_naming(context.view(entry.function), name);

        for (0..expected.len) |index| {
            const other = held.entries.get(@intCast(index));
            if (other.function != entry.function) continue;
            if (!std.mem.eql(u8, context.span_text(other.name), name)) continue;

            const found = returns.next();

            try std.testing.expectEqual(other.position, found);
        }

        const after = returns.next();

        try std.testing.expectEqual(null, after);
    }

    var returns = context.returns_naming(context.view(0), expected[0].name);
    const absent = returns.next();

    try std.testing.expectEqual(null, absent);
}

test "the returns of a name are the ones that name it in the same function" {
    try expect_returned(&python, &.{
        .{ .function = "read", .name = "total" },
        .{ .function = "inner", .name = "_" },
        .{ .function = "inner", .name = "total" },
        .{ .function = "outer", .name = "count" },
    });

    try expect_returned(&typescript, &.{
        .{ .function = "outer", .name = "total" },
        .{ .function = "inner", .name = "total" },
        .{ .function = "outer", .name = "inner" },
        .{ .function = "outer", .name = "total" },
        .{ .function = "", .name = "index" },
    });

    try expect_returned(&rust, &.{
        .{ .function = "read", .name = "total" },
        .{ .function = "outer", .name = "total" },
    });

    try expect_returned(&zig, &.{
        .{ .function = "read", .name = "total" },
        .{ .function = "outer", .name = "second" },
    });
}

fn expect_lines(
    context: *const Context,
    held: Positions,
    name: []const u8,
    lines: []const u32,
) !void {
    assert(name.len > 0);
    assert(lines.len <= context.lines.count());

    var positions = held;
    var found: [16]u32 = undefined;
    var count: u32 = 0;

    for (0..positions.remaining()) |_| {
        const view = context.view(positions.next() orelse break);
        if (std.ascii.findIgnoreCase(view.text(context.source), name) == null) continue;

        const line = context.line_of(view.span().offset) + 1;

        if (count > 0) {
            if (found[count - 1] == line) continue;
        }

        found[count] = line;
        count += 1;
    }

    try std.testing.expectEqualSlices(u32, lines, found[0..count]);
}

test "the statements that write, bind, import, or alter a python name are listed" {
    var fixture: Fixture = undefined;
    try fixture.init(python.language, python.source);
    defer fixture.deinit();

    const context = &fixture.context;
    const targets = context.targets();
    const whole: Range = .{ .first = 0, .limit = context.front.node_count() };

    try expect_lines(context, targets.writes("total", whole), "total", &.{ 23, 27, 30, 38 });
    try expect_lines(context, targets.writes("held", whole), "held", &.{ 16, 17 });
    try expect_lines(context, targets.writes("size", whole), "size", &.{ 14, 32 });
    try expect_lines(context, targets.writes("limit", whole), "limit", &.{12});
    try expect_lines(context, targets.bindings("total", whole), "total", &.{ 23, 27, 28, 30, 38 });
    try expect_lines(context, targets.bindings("held", whole), "held", &.{31});
    try expect_lines(context, targets.bindings("other", whole), "other", &.{31});
    try expect_lines(context, targets.bindings("rest", whole), "rest", &.{28});
    try expect_lines(context, targets.bindings("index", whole), "index", &.{ 20, 29 });
    try expect_lines(context, targets.bindings("_", whole), "_ ", &.{ 19, 39, 52 });
    try expect_lines(context, targets.bindings("found", whole), "found", &.{33});
    try expect_lines(context, targets.reads("first", whole), "first", &.{33});
    try expect_lines(context, targets.reads("size", whole), "size", &.{});
    try expect_lines(context, targets.alterations("held", whole), "held", &.{24});
    try expect_lines(context, targets.alterations("error", whole), "error", &.{ 9, 44 });
    try expect_lines(context, targets.alterations("items", whole), "items", &.{35});
    try expect_lines(context, targets.imports("Maybe", whole), "Maybe", &.{ 3, 4, 8 });
    try expect_lines(context, targets.imports("os", whole), "os", &.{1});
    try expect_lines(context, targets.imports("system", whole), "system", &.{2});
    try expect_lines(context, targets.imports(PythonTargets.wildcard, whole), "*", &.{5});
    try expect_lines(context, targets.folds("HELD", whole), "class held", &.{13});
    try expect_lines(context, targets.folds("maybe", whole), "maybe", &.{ 3, 4, 8 });

    for ([_][]const u8{ "os", "shapes", "typing" }) |module| {
        try std.testing.expect(targets.imports_module(context, module));
    }

    for ([_][]const u8{ "inner", "other", "paths", "sys" }) |module| {
        try std.testing.expect(!targets.imports_module(context, module));
    }
}

test "the statements that leave a python block are listed" {
    var fixture: Fixture = undefined;
    try fixture.init(python.language, python.source);
    defer fixture.deinit();

    const context = &fixture.context;
    const count = context.front.node_count();
    var exits = context.targets().exits(.{ .first = 0, .limit = count });
    var found: u32 = 0;

    for (0..exits.remaining()) |_| {
        const position = exits.next() orelse break;

        switch (context.view(position).python.kind()) {
            .@"break", .@"continue", .raise, .@"return" => found += 1,
            else => {},
        }
    }

    try std.testing.expectEqual(8, found);
}

test "the assignments of a zig name are listed" {
    var fixture: Fixture = undefined;
    try fixture.init(zig.language, zig.source);
    defer fixture.deinit();

    const context = &fixture.context;
    const nodes = context.nodes();
    const whole: Range = .{ .first = 0, .limit = context.front.node_count() };

    try expect_lines(context, nodes.assignments_of("total", whole), "total", &.{ 12, 13 });
    try expect_lines(context, nodes.assignments_of("held", whole), "held", &.{15});
    try expect_lines(context, nodes.assignments_of("second", whole), "second", &.{ 23, 27 });
    try expect_lines(context, nodes.assignments_of("first", whole), "= first", &.{});
}

const parsed_enums =
    \\const std = @import("std");
    \\const kinds = @import("kinds.zig");
    \\const stringToEnum = std.meta.stringToEnum;
    \\// std.meta.stringToEnum(Kind, text)
    \\const Alias = input.Mode;
    \\const Deep = Alias;
    \\const First = enum { ctx, plain };
    \\const Second = enum(u8) { ctx, plain };
    \\const Third = enum { ctx, plain };
    \\const Fourth = enum { ctx, plain };
    \\const Kind = enum { ctx, plain };
    \\const Held = struct { size: u32, tag: enum { ctx, plain } };
    \\const Tagged = union(enum) { ctx: u32, plain };
    \\const input = struct {
    \\    pub const Mode = enum { ctx, plain };
    \\    pub const Other = enum {
    \\        ctx,
    \\        const Whole = @This();
    \\        fn parse(text: []const u8) ?Whole { return std.meta.stringToEnum(Whole, text); }
    \\    };
    \\};
    \\const output = struct {
    \\    pub const Mode = enum { ctx, plain };
    \\    pub const Other = enum { ctx, plain };
    \\};
    \\const Inner = enum {
    \\    ctx,
    \\    fn parse(text: []const u8) ?@This() { return stringToEnum((@This()), text); }
    \\};
    \\/// Reads std.meta.stringToEnum(Kind, text).
    \\fn run(text: []const u8) void {
    \\    const held = // stringToEnum
    \\        \\\\stringToEnum(Kind, text)
    \\    ;
    \\    _ = std.meta.stringToEnum(First, text);
    \\    _ = run(std.meta.stringToEnum(Second, run(text)));
    \\    _ = std.meta.stringToEnum(Deep, text) orelse std.meta.stringToEnum(Deep, text);
    \\    _ = std.meta.stringToEnum(kinds.Kind, text);
    \\    _ = std.meta.stringToEnum(module.Fourth, text);
    \\    _ = std.meta.stringToEnum(enum { ctx, plain }, text);
    \\    _ = std.meta.stringToEnum(Tagged, text);
    \\    _ = std.meta.stringToEnum(Missing, text);
    \\    _ = std.meta.stringToEnum(module.Tagged, text);
    \\    _ = std.meta.stringToEnum();
    \\    _ = parse(stringToEnum, Third);
    \\    _ = make(text).stringToEnum(output.Other, text);
    \\}
    \\
;

fn parses_by_scan(context: *const Context, container: View) bool {
    assert(container.category() == .@"struct");
    assert(container.index() < context.front.node_count());

    const name = naming.container_name_of(context, container);

    for (context.front.nodes_of(.call)) |position| {
        const call = context.view(position).zig.as_call() orelse continue;
        const named = call.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(named), ParsedEnums.parser_name)) continue;

        var arguments = call.arguments();
        const first = arguments.next() orelse continue;

        switch (naming.zig_container_named(context, first)) {
            .container => |found| if (found.index() == container.index()) return true,
            .foreign => {},
            .unknown => {
                if (first.kind() != .field_access) continue;

                const held = name orelse continue;
                const last = first.positions_of(.identifier).last() orelse continue;
                if (std.mem.eql(u8, context.front_text(last), held)) return true;
            },
        }
    }

    return false;
}

test "the containers that are parsed by name are the ones that a scan of the calls finds" {
    var fixture: Fixture = undefined;
    try fixture.init(.zig, parsed_enums);
    defer fixture.deinit();

    const context = &fixture.context;
    var found_count: u32 = 0;

    for (context.front.nodes_of(.@"struct")) |position| {
        const container = context.view(position);
        const expected = parses_by_scan(context, container);

        if (expected) found_count += 1;

        try std.testing.expectEqual(expected, context.parsed_enums().holds(context, container));
    }

    try std.testing.expectEqual(9, found_count);
}

test "the import statements that hold a word are the ones that a scan of them finds" {
    var fixture: Fixture = undefined;
    try fixture.init(python.language, python.source);
    defer fixture.deinit();

    const context = &fixture.context;
    var count: u32 = 0;

    for (context.tokens, 0..) |token, position| {
        if (!opens_a_name(context, @intCast(position))) continue;

        const name = context.text(token);
        var previous: ?u32 = null;
        var words: ImportWords = .of(context, name);

        for (context.front.nodes_of(.import)) |node| {
            const statement = context.view(node).python.as_import() orelse continue;
            const text = statement.view.text(context.source);
            if (!scylla.scan.find_word(&.{ .haystack = text, .name = name })) continue;

            for (0..text.len) |_| {
                const is_reached = previous != null and previous.? >= node;

                if (is_reached) break;

                const found = words.next_statement().?;

                previous = found.view.index();
            }

            try std.testing.expectEqual(node, previous);

            count += 1;
        }

        for (0..context.tokens.len) |_| {
            const beyond = words.next_statement() orelse break;

            try std.testing.expectEqual(previous, beyond.view.index());
        }
    }

    try std.testing.expect(count > 12);
}

const divided = [_]Sample{
    .{
        .language = .rust,
        .source =
        \\const RATE: f32 = 2.5;
        \\struct Held { size: f32, kept: u32 }
        \\fn run(first: f32, last: u32) -> f32 {
        \\    let held = first * 2.5;
        \\    let mut kept: f32 = 1.5 / held;
        \\    kept = 3.5 - held * 0.5;
        \\    if kept > 1.5 { return held / last; }
        \\    first + RATE
        \\}
        \\
        ,
    },
    .{
        .language = .zig,
        .source =
        \\const rate: f32 = 2.5;
        \\const Held = struct { size: f32, const Kept = @This(); };
        \\fn run(first: f32, last: u32) f32 {
        \\    const held = first * 2.5;
        \\    var kept: f32 = 1.5 / held;
        \\    kept = 3.5 - held * 0.5;
        \\    if (kept > 1.5) return held / last;
        \\    return first + rate;
        \\}
        \\
        ,
    },
};

fn is_beside_a_division(context: *const Context, role: DivisionNames.Role, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);

    if (role == .met) {
        for ([_]u32{ index -| 2, index + 2 }) |other| {
            if (other == index) continue;
            if (other >= tokens.len) continue;

            const text = context.text(tokens[other]);
            const is_float = std.ascii.isDigit(text[0]) and
                std.mem.findScalar(u8, text, '.') != null;

            if (is_float) return true;
        }

        return false;
    }

    if (role == .declared_in_file) {
        if (context.pairs.depth_of(index) > 0) return false;
    }

    if (index > 0) {
        const before = context.text(tokens[index - 1]);

        for ([_][]const u8{ "const", "let", "mut", "var" }) |word| {
            if (std.mem.eql(u8, before, word)) return true;
        }
    }

    return index + 1 < tokens.len and std.mem.eql(u8, context.text(tokens[index + 1]), ":");
}

test "the declarations and the neighbours of a float are the ones that a scan finds" {
    for (&divided) |*sample| {
        var fixture: Fixture = undefined;
        try fixture.init(sample.language, sample.source);
        defer fixture.deinit();

        const context = &fixture.context;
        const names = context.division_names();

        for (std.enums.values(DivisionNames.Role)) |role| {
            var count: u32 = 0;

            for (context.tokens, 0..) |token, position| {
                if (!opens_a_name(context, @intCast(position))) continue;

                for (context.front.nodes_of(.function)) |node| {
                    const name = context.text(token);

                    count += try expect_divided(context, names, .{
                        .name = name,
                        .range = context.range_of(context.view(node).span()),
                        .role = role,
                    });

                    count += try expect_divided(context, names, .{
                        .name = name,
                        .range = .{ .end = @intCast(context.tokens.len), .start = 0 },
                        .role = role,
                    });
                }
            }

            try std.testing.expect(count > 0);
        }
    }
}

const Divided = struct {
    name: []const u8,
    range: Context.TokenRange,
    role: DivisionNames.Role,
};

fn expect_divided(context: *const Context, names: *DivisionNames, divided_name: Divided) !u32 {
    assert(divided_name.name.len > 0);
    assert(divided_name.range.start <= divided_name.range.end);

    const name = divided_name.name;
    const range = divided_name.range;
    var count: u32 = 0;
    var found = names.of(context, &.{ .name = name, .range = range, .role = divided_name.role });

    for (range.start..range.end) |position| {
        const index: u32 = @intCast(position);
        if (context.tokens[index].kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(context.tokens[index]), name)) continue;
        if (!is_beside_a_division(context, divided_name.role, index)) continue;

        const next = found.next();

        try std.testing.expectEqual(index, next);

        count += 1;
    }

    const after = found.next();

    try std.testing.expectEqual(null, after);

    assert(count <= range.end - range.start);

    return count;
}

const related =
    \\from django.contrib.contenttypes.fields import GenericRelation
    \\from django.db import models
    \\
    \\
    \\class Held(models.Model):
    \\    first = models.ForeignKey(Kept, related_name="firsts", on_delete=models.CASCADE)
    \\    last = models.ForeignKey(Kept, related_name = 'lasts', null=True)
    \\    size = models.IntegerField(verbose_name="related_name")
    \\    others=models.ManyToManyField("Kept", related_name="held")
    \\    marks  =  GenericRelation(Mark)
    \\    marks_of = first
    \\
    \\
    \\class KeptÉ(models.Model): pass
    \\class Kept(Held): unrelated_name="wrong"; related_name=other; related_name="open
    \\  class Inner:
    \\    pass
    \\class_set = ManyToManyField
    \\others_of: int = ManyToManyField(Kept)
    \\
;

test "the related managers of a file are the ones that a scan of its text finds" {
    const names = [_][]const u8{
        "Held_set", "class_set", "first",    "first_set", "firsts",  "held",
        "held_set", "inner_set", "kept",     "kept_set",  "lasts",   "marks",
        "marks_of", "open",      "others",   "others_of", "related", "related_name",
        "set",      "size",      "size_set", "wrong",     "_set",
        "keptÉ_set",
    };

    var fixture: Fixture = undefined;
    try fixture.init(.python, related);
    defer fixture.deinit();

    const context = &fixture.context;
    var count: u32 = 0;

    for (names) |name| {
        const expected = RelatedManagers.source_declares(&.{ .name = name, .source = related });

        try std.testing.expectEqual(expected, RelatedManagers.file_declares(context, name));

        if (expected) count += 1;
    }

    try std.testing.expectEqual(10, count);
}

const failing =
    \\def run(first: int) -> None:
    \\    held = [first]
    \\    if first > 1:
    \\        raise ValueError(f"first {first}")
    \\
    \\    message = f"held {first}"
    \\    raise ValueError(message)
    \\
    \\
    \\def keep(first: int) -> None:
    \\    assert first > 1, f"kept {first}"
    \\    assert held(first)
    \\    message = f"read {first}"
    \\    print(message)
    \\    raise ValueError(message) from held(first)
    \\
    \\
    \\def last(first: int) -> None:
    \\    try:
    \\        held(first)
    \\    except ValueError:
    \\        raise
    \\
;

test "the failures of a python file are its raises and the messages of its assertions" {
    const spelled = [_][]const u8{
        "f\"held {first}\"",
        "f\"kept {first}\"",
        "raise",
        "raise ValueError(f\"first {first}\")",
        "raise ValueError(message)",
        "raise ValueError(message) from held(first)",
    };

    var fixture: Fixture = undefined;
    try fixture.init(.python, failing);
    defer fixture.deinit();

    const context = &fixture.context;
    const failures = context.failure_spans();

    no_dynamic_alloc_languages.failure_spans_build(context, failures);

    var wanted: [failing.len]bool = @splat(false);

    for (spelled) |text| {
        for (0..failing.len) |start| {
            if (!std.mem.startsWith(u8, failing[start..], text)) continue;

            @memset(wanted[start..][0..text.len], true);
        }
    }

    for (wanted, 0..) |is_wanted, offset| {
        try std.testing.expectEqual(is_wanted, failures.contains(@intCast(offset)));
    }

    try std.testing.expectEqual(6, failures.count);
}

const typed_fields =
    \\const First = struct {
    \\    fixed: std.heap.FixedBufferAllocator,
    \\    gpa: std.mem.Allocator,
    \\    kept: u32,
    \\};
    \\const Second = struct {
    \\    fixed: *FixedBufferAllocator,
    \\    gpa: Allocator,
    \\    kept: std.mem.Allocator,
    \\    other: held(FixedBufferAllocator),
    \\    size: ?std.mem.Allocator,
    \\};
    \\const Third = enum { first, last = 1 };
    \\const gpa = std.heap.page_allocator;
    \\fn run(held: u32) u32 {
    \\    const kept = held;
    \\    return kept;
    \\}
    \\
;

test "the types of the fields of a name are the ones that a scan of all fields finds" {
    var fixture: Fixture = undefined;
    try fixture.init(.zig, typed_fields);
    defer fixture.deinit();

    const context = &fixture.context;
    var counts = [_]u32{ 0, 0, 0 };

    for (context.tokens) |token| {
        if (token.kind != .identifier) continue;

        const name = context.text(token);
        const types = context.field_types(name);
        const wanted = types_by_scan(context, name);

        try std.testing.expectEqual(wanted.has_a_field, types.has_a_field);

        if (!wanted.has_a_field) continue;

        try std.testing.expectEqual(wanted.all_allocators, types.all_allocators);
        try std.testing.expectEqual(wanted.all_fixed_buffers, types.all_fixed_buffers);

        counts[0] += 1;
        counts[1] += @intFromBool(wanted.all_allocators);
        counts[2] += @intFromBool(wanted.all_fixed_buffers);
    }

    try std.testing.expectEqual([_]u32{ 13, 3, 2 }, counts);
}

fn types_by_scan(context: *const Context, name: []const u8) FieldTypes.Row {
    assert(name.len > 0);

    const allocators = [_][]const u8{ "Allocator", "std.mem.Allocator" };
    const fixed_buffers = [_][]const u8{ "*FixedBufferAllocator", "std.heap.FixedBufferAllocator" };
    var row: FieldTypes.Row = .{ .is_read = true };

    for (0..context.front.node_count()) |node| {
        const field = context.view(@intCast(node)).as_field() orelse continue;
        const named = field.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(named), name)) continue;

        const text = if (field.type_of()) |typed| typed.text(context.source) else "";

        row.has_a_field = true;
        row.all_allocators = row.all_allocators and scylla.scan.word_in(&allocators, text);
        row.all_fixed_buffers = row.all_fixed_buffers and scylla.scan.word_in(&fixed_buffers, text);
    }

    return row;
}
