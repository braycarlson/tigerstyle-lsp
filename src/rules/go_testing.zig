const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const go_types = @import("go_types.zig");
const go_values = @import("go_values.zig");
const Context = @import("context.zig");
const GoView = scylla.go.View;
const View = scylla.View;

pub const Kind = enum {
    benchmark,
    fuzz,
    main,
    shared,
    unit,

    fn of(imported: *const go_types.Imported) ?Kind {
        assert(imported.name.len > 0);
        assert(std.mem.eql(u8, imported.path, import_path));

        for (&kind_names) |*named| {
            if (std.mem.eql(u8, named.name, imported.name)) return named.kind;
        }

        return null;
    }
};

const KindName = struct { kind: Kind, name: []const u8 };

const fail_methods = [_][]const u8{
    "Error",
    "Errorf",
    "Fail",
    "FailNow",
    "Fatal",
    "Fatalf",
};

const import_path = "testing";

const kind_names = [_]KindName{
    .{ .kind = .benchmark, .name = "B" },
    .{ .kind = .fuzz, .name = "F" },
    .{ .kind = .main, .name = "M" },
    .{ .kind = .shared, .name = "TB" },
    .{ .kind = .unit, .name = "T" },
};

comptime {
    for (fail_methods[1..], 0..) |name, index| {
        assert(std.mem.lessThan(u8, fail_methods[index], name));
    }
}

pub fn fails(context: *const Context, call: View) bool {
    assert(call.category() == .call);
    assert(call.span().end() <= context.source.len);

    if (context.front.language != .go) return false;

    const callee = call.go.child_first() orelse return false;
    if (callee.kind() != .selector_expr) return false;

    const method = (callee.children().last() orelse return false).text(context.source);
    if (!scylla.scan.word_in(&fail_methods, method)) return false;

    const receiver = callee.child_first() orelse return false;
    const held = go_values.type_of(context, receiver) orelse return false;

    const provider = go_types.provider_of(context, &held, &.{
        .name = method,
        .path = import_path,
    }) orelse return false;

    const kind = Kind.of(&provider) orelse return false;

    return kind != .main;
}

pub fn pointed_kind_of(context: *const Context, typed: GoView) ?Kind {
    assert(context.front.language == .go);
    assert(typed.index() < context.front.node_count());

    const held = go_types.spelled(context, typed) orelse return null;
    if (held.pointer_count != 1) return null;

    const imported = go_types.imported_from(context, &held, import_path) orelse return null;

    return .of(&imported);
}
