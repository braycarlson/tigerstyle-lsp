const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const testing = @import("testing.zig");
const Front = scylla.Front;
const JsView = scylla.javascript.View;
const Language = scylla.Language;
const Span = scylla.Span;
const Token = scylla.Token;
const scan = scylla.scan;

const Held = struct {
    kind: enum { callable, member, namespace },
    target: []const u8,

    const callable: Held = .{ .kind = .callable, .target = assert_name };
    const namespace: Held = .{ .kind = .namespace, .target = assert_name };

    fn member(held: *const Held, name: []const u8) ?Held {
        assert(held.target.len > 0);
        assert(name.len > 0);

        if (held.kind == .member) return null;
        if (std.mem.eql(u8, name, strict_name)) return callable;
        if (std.mem.eql(u8, name, default_name)) return callable;
        if (!scan.word_in(&methods, name)) return null;
        return .{ .kind = .member, .target = name };
    }
};

const Path = struct {
    count: u32 = 0,
    names: [member_depth_max][]const u8 = undefined,

    fn applied(path: *const Path, base: *const Held) ?Held {
        assert(path.count <= member_depth_max);
        assert(base.target.len > 0);

        var held = base.*;
        var remaining = path.count;

        for (0..path.count) |_| {
            remaining -= 1;
            held = held.member(path.names[remaining]) orelse return null;
        }

        assert(remaining == 0);

        return held;
    }

    fn push(path: *Path, name: []const u8) bool {
        assert(path.count <= member_depth_max);

        if (name.len == 0) return false;
        if (path.count == member_depth_max) return false;

        path.names[path.count] = name;
        path.count += 1;

        assert(path.count > 0);

        return true;
    }
};

const Source = struct {
    front: *const Front,
    text: []const u8,
};

const alias_depth_max: u32 = 8;
const assert_name = "assert";
const default_name = "default";
const member_depth_max: u32 = 8;
const require_name = "require";
const strict_name = "strict";
const unwrap_depth_max: u32 = 8;

const methods = [_][]const u8{
    "deepEqual",
    "deepStrictEqual",
    "doesNotMatch",
    "doesNotReject",
    "doesNotThrow",
    "equal",
    "fail",
    "ifError",
    "match",
    "notDeepEqual",
    "notDeepStrictEqual",
    "notEqual",
    "notStrictEqual",
    "ok",
    "partialDeepStrictEqual",
    "rejects",
    "strict",
    "strictEqual",
    "throws",
};

const modules = [_][]const u8{
    "assert",
    "assert/strict",
    "node:assert",
    "node:assert/strict",
};

comptime {
    for (methods[1..], 0..) |name, index| {
        assert(std.mem.lessThan(u8, methods[index], name));
    }

    for (modules[1..], 0..) |name, index| {
        assert(std.mem.lessThan(u8, modules[index], name));
    }
}

pub fn mark(front: *const Front, text: []const u8, tokens: []Token) void {
    assert(text.len <= std.math.maxInt(u32));
    assert(tokens.len <= std.math.maxInt(u32));

    if (std.mem.find(u8, text, assert_name) == null) return;

    const source: Source = .{ .front = front, .text = text };

    for (front.nodes_of(.call)) |position| {
        const node = front.view(position) orelse continue;
        const call = node.javascript;
        if (call.kind() != .call_expression) continue;
        if (call.child_first_of(.optional_chain) != null) continue;

        const callee = call.child_first() orelse continue;

        const name = switch (callee.kind()) {
            .identifier_node => callee.span(),
            .member_expression => member_name(callee) orelse continue,
            else => continue,
        };

        const index = token_index(tokens, name.offset) orelse continue;
        if (tokens[index].kind != .identifier) continue;
        if (roots_in_a_keyword(callee, tokens)) continue;

        const held = held_of(&source, callee) orelse continue;
        if (held.kind == .namespace) continue;

        tokens[index].kind = .{ .keyword = .assert };
    }
}

pub fn target_of(front: *const Front, text: []const u8, name: Span) ?[]const u8 {
    assert(text.len <= std.math.maxInt(u32));
    assert(name.end() <= text.len);

    const source: Source = .{ .front = front, .text = text };
    const node = front.view_at(.call, name.offset) orelse return null;
    if (node.javascript.kind() != .call_expression) return null;

    const callee = node.javascript.child_first() orelse return null;
    const held = held_of(&source, callee) orelse return null;
    if (held.kind == .namespace) return null;
    return held.target;
}

fn held_of(source: *const Source, start: JsView) ?Held {
    assert(start.index() < start.node_count());
    assert(source.text.len <= std.math.maxInt(u32));

    var current = start;
    var path: Path = .{};

    for (0..alias_depth_max + member_depth_max) |_| {
        current = unwrapped(current);

        switch (current.kind()) {
            .call_expression => {
                if (!requires_assert(source, current)) return null;
                return path.applied(&.callable);
            },
            .identifier_node => {
                const name = current.text(source.text);

                current = declared_value(source, current.span(), &path) orelse {
                    if (imported(source, current.span())) |base| return path.applied(&base);
                    if (std.mem.eql(u8, name, assert_name)) return path.applied(&.callable);
                    return null;
                };
            },
            .member_expression => {
                const name = member_name(current) orelse return null;
                if (!path.push(text_at(source, name))) return null;

                current = current.child_first() orelse return null;
            },
            else => return null,
        }
    }

    return null;
}

fn declared_value(source: *const Source, name: Span, path: *Path) ?JsView {
    assert(name.end() <= source.text.len);
    assert(path.count <= member_depth_max);

    const bound = binding_of(source, name) orelse return null;
    const binding = source.front.bindings().at(bound);
    const node = source.front.view(binding.node) orelse return null;
    var walked = path.*;
    var current = node.javascript;

    for (0..member_depth_max * 2) |_| {
        switch (current.kind()) {
            .identifier_node, .object_assignment_pattern, .object_pattern => {},
            .assignment_pattern => {
                const target = current.child_first() orelse return null;
                if (target.span().end() < binding.name.end()) return null;
            },
            .pair_pattern => {
                const key = current.child_first() orelse return null;
                if (!walked.push(key.text(source.text))) return null;
            },
            .shorthand_property_identifier_pattern => {
                if (!walked.push(current.text(source.text))) return null;
            },
            .variable_declarator => {
                const declarator = current.as_declarator() orelse return null;
                const value = declarator.value() orelse return null;

                path.* = walked;

                return value;
            },
            else => return null,
        }

        current = current.parent() orelse return null;
    }

    return null;
}

fn imported(source: *const Source, name: Span) ?Held {
    assert(name.end() <= source.text.len);
    assert(name.length > 0);

    const bound = binding_of(source, name) orelse return null;

    for (source.front.facts()) |fact| {
        const index = fact.binding.unwrap() orelse continue;
        if (index != bound) continue;
        if (fact.type_only) return null;

        const specifier = fact.specifier_span() orelse return null;
        if (!scan.word_in(&modules, text_at(source, specifier))) return null;

        switch (fact.kind) {
            .import_default => return .callable,
            .import_named => {
                const remote = fact.remote_span() orelse return null;

                return Held.namespace.member(text_at(source, remote));
            },
            .import_namespace => {
                const binding = source.front.bindings().at(bound);
                const node = source.front.view(binding.node) orelse return null;
                if (equals_import(node.javascript)) return .callable;
                return .namespace;
            },
            else => return null,
        }
    }

    return null;
}

fn equals_import(start: JsView) bool {
    assert(start.index() < start.node_count());

    if (start.kind() == .import_require_clause) return true;
    if (start.child_first_of(.import_require_clause) != null) return true;

    const parent = start.parent() orelse return false;

    assert(parent.index() < start.index());

    return parent.kind() == .import_require_clause;
}

fn binding_of(source: *const Source, name: Span) ?u32 {
    assert(name.end() <= source.text.len);

    const bindings = source.front.bindings();
    const index = bindings.reference_bound_named(name) orelse return null;

    return switch (bindings.reference_at(index).resolution) {
        .bound => |bound| if (bound < bindings.count()) bound else null,
        .builtin, .external, .maybe, .unresolved => null,
    };
}

fn requires_assert(source: *const Source, call: JsView) bool {
    assert(call.kind() == .call_expression);
    assert(call.span().end() <= source.text.len);

    const callee = call.child_first() orelse return false;
    if (callee.kind() != .identifier_node) return false;
    if (!std.mem.eql(u8, callee.text(source.text), require_name)) return false;
    if (binding_of(source, callee.span()) != null) return false;

    const arguments = call.child_first_of(.arguments) orelse return false;
    const first = arguments.child_first() orelse return false;
    if (first.kind() != .string_node) return false;

    const spelled = first.text(source.text);
    if (spelled.len < 2) return false;
    return scan.word_in(&modules, spelled[1 .. spelled.len - 1]);
}

fn roots_in_a_keyword(callee: JsView, tokens: []const Token) bool {
    assert(callee.index() < callee.node_count());
    assert(tokens.len <= std.math.maxInt(u32));

    if (callee.kind() != .member_expression) return false;

    var current = callee;

    for (0..member_depth_max) |_| {
        if (current.kind() != .member_expression) break;

        current = unwrapped(current.child_first() orelse return false);
    }

    const index = token_index(tokens, current.span().offset) orelse return false;

    return tokens[index].is_keyword(.assert);
}

fn member_name(member: JsView) ?Span {
    assert(member.kind() == .member_expression);

    const held = member.as_member() orelse return null;
    const property = held.property() orelse return null;

    assert(property.index() > member.index());

    return property.span();
}

fn text_at(source: *const Source, span: Span) []const u8 {
    assert(span.end() <= source.text.len);
    assert(source.text.len <= std.math.maxInt(u32));

    return source.text[span.offset..][0..span.length];
}

fn token_index(tokens: []const Token, offset: u32) ?u32 {
    assert(tokens.len <= std.math.maxInt(u32));

    const Order = struct {
        fn of(wanted: u32, token: Token) std.math.Order {
            return std.math.order(wanted, token.offset);
        }
    };

    const found = std.sort.binarySearch(Token, tokens, offset, Order.of) orelse return null;

    assert(tokens[found].offset == offset);

    return @intCast(found);
}

fn unwrapped(start: JsView) JsView {
    assert(start.index() < start.node_count());

    var current = start;

    for (0..unwrap_depth_max) |_| {
        switch (current.kind()) {
            .as_expression,
            .non_null_expression,
            .parenthesized_expression,
            .satisfies_expression,
            => current = current.child_first() orelse return current,
            else => return current,
        }
    }

    return current;
}

fn expect_marked(language: Language, text: []const u8, expected: []const []const u8) !void {
    assert(text.len > 0);
    assert(language == .javascript or language == .typescript);
    assert(expected.len <= text.len);

    var fixture: testing.Fixture = undefined;

    try fixture.init(language, text);
    defer fixture.deinit();

    var count: u32 = 0;

    for (fixture.context.tokens) |token| {
        if (!token.is_keyword(.assert)) continue;

        try std.testing.expect(count < expected.len);
        try std.testing.expectEqualStrings(expected[count], fixture.context.text(token));

        count += 1;
    }

    try std.testing.expectEqual(expected.len, count);
}

test "node assert imports under other names are assertions" {
    const esm =
        \\import { ok, strictEqual } from 'node:assert';
        \\import check from 'node:assert/strict';
        \\import * as asserts from 'node:assert';
        \\
        \\function run(a, b, list) {
        \\    ok(list.pop());
        \\    strictEqual(a && b, true);
        \\    check(a && b);
        \\    asserts.ok(list.pop());
        \\    asserts.strict(a && b);
        \\    asserts.strict.ok(a);
        \\    asserts(a);
        \\    asserts.missing(a);
        \\}
        \\
        \\function shadowed(ok) {
        \\    ok(1);
        \\}
        \\
    ;

    const cjs =
        \\const { ok, strict: held, equal: same } = require('assert');
        \\const check = require('node:assert/strict');
        \\const { strict: { deepEqual } } = require('assert');
        \\const direct = require('assert').strict.notEqual;
        \\const again = check;
        \\const { match } = again;
        \\
        \\function run(a) {
        \\    ok(a);
        \\    check(a);
        \\    held(a);
        \\    same(a, 1);
        \\    deepEqual(a, 1);
        \\    direct(a, 1);
        \\    again(a);
        \\    match(a, b);
        \\}
        \\
    ;

    const equals =
        \\import check = require("assert");
        \\import nodeAssert = require("node:assert");
        \\export function f(a: boolean, b: boolean, list: number[]): void {
        \\    check(a && b);
        \\    check<boolean>(a && b);
        \\    nodeAssert.ok(list.pop());
        \\    nodeAssert(a && b);
        \\}
        \\
    ;

    try expect_marked(.javascript, esm, &.{
        "ok",
        "strictEqual",
        "check",
        "ok",
        "strict",
        "ok",
    });

    try expect_marked(.javascript, cjs, &.{
        "ok",
        "check",
        "held",
        "same",
        "deepEqual",
        "direct",
        "again",
        "match",
    });

    try expect_marked(.typescript, equals, &.{ "check", "check", "ok", "nodeAssert" });
}

test "a local binding of the name hides the import in its scope" {
    const bodies = [_][]const u8{
        "export const f = (ok, l) => ok(l.pop());",
        "export const f = ok => ok(1);",
        "export const f = (ok, x, y) => { return ok(x && y); };",
        "export const f = (ok, c, l) => c ? ok(l) : ok(l.pop());",
        "export const f = (ok, l, g = (x) => x) => ok(l.pop());",
        "export const f = function ({ ok }, l) { ok(l.pop()); };",
        "export class A { m(ok, l) { return ok(l.pop()); } }",
        "export class A { m(ok, o = {}, l) { ok(l.pop()); } }",
        "export function f(ok, l, g = (x) => x) { ok(l.pop()); }",
        "export function f(l) { try { l.x(); } catch (ok) { ok(l.pop()); } }",
        "export function f(l) { try { l.x(); } catch ({ ok }) { ok(l.pop()); } }",
        "export function f(l) { for (const ok of l) { ok(l.pop()); } }",
        "export function f(l) { const [ok] = l; ok(l.pop()); }",
        "export function f(l) { const x = 1, ok = l.f; ok(l.pop()); }",
        "export function f(l) { class ok {} ok(l.pop()); }",
        "export function f(l) { ok(l.pop()); function ok() {} }",
        "export function f(l) { if (l) { var ok = l.f; } ok(l.pop()); }",
        "export const f = { ok(l) { return l; } };",
    };

    const typed = [_][]const u8{
        "export const f = (ok: (v: unknown) => void, l: number[]): void => ok(l.pop());",
        "export function f(ok: (v: unknown) => void, l: number[]): void { ok(l.pop()); }",
        "export class A { m(ok: (v: unknown) => void, l: number[]): void { ok(l.pop()); } }",
        "export class A { constructor(private ok: Check, l: number[]) { ok(l.pop()); } }",
    };

    const outside = [_][]const u8{
        "export class A { m(ok, l) { ok(1); } n(l) { chk.ok(l.pop()); } }",
        "export function f(l) { if (l) { const ok = l.f; ok(1); } chk.ok(l.pop()); }",
        "export function f(l) { while (l) { chk.ok(l.pop()); } function g(ok) { ok(1); } }",
    };

    const header = "import { ok } from \"node:assert\";\nimport * as chk from \"node:assert\";\n";

    inline for (bodies) |body| try expect_marked(.javascript, header ++ body ++ "\n", &.{});
    inline for (typed) |body| try expect_marked(.typescript, header ++ body ++ "\n", &.{});
    inline for (outside) |body| try expect_marked(.javascript, header ++ body ++ "\n", &.{"ok"});
}

test "a name that is not a node assert function stays a call" {
    const sources = [_][]const u8{
        "import type { ok } from \"node:assert\";\nok(1);\n",
        "import { type ok } from \"node:assert\";\nok(1);\n",
        "import { ok } from \"./assert\";\nok(1);\n",
        "import { AssertionError } from \"node:assert\";\nAssertionError(1);\n",
        "const { ok } = build(\"assert\");\nok(1);\n",
        "const [ok] = require(\"assert\");\nok(1);\n",
        "function f(require) { const ok = require(\"assert\"); ok(1); }\n",
        "const a = b;\nconst b = a;\na(1, \"assert\");\n",
    };

    for (sources) |text| try expect_marked(.typescript, text, &.{});
}
