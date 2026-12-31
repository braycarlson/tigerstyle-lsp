const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const go_standard = @import("../go_standard.zig");
const go_types = @import("../go_types.zig");
const go_values = @import("../go_values.zig");
const Call = go_standard.Call;
const Context = @import("../context.zig");
const GoView = scylla.go.View;
const nest_depth_max: u32 = 64;

pub fn may_write(context: *const Context, call: GoView, name: []const u8) bool {
    assert(call.kind() == .call_expr);
    assert(name.len > 0);

    if (!is_shared(name)) return true;

    const callee = callee_of(call) orelse return true;

    switch (callee.kind()) {
        .ident => return function_may_write(&.{ .name = name, .path = "" }),
        .selector_expr => {},
        else => return true,
    }

    if (go_types.imported_by(context, callee)) |imported| {
        return function_may_write(&imported);
    }

    return method_may_write(context, call, name);
}

fn callee_of(call: GoView) ?GoView {
    assert(call.kind() == .call_expr);

    var current = call.child_first() orelse return null;

    for (0..nest_depth_max) |_| {
        switch (current.kind()) {
            .index_expr, .index_list_expr, .paren_expr => {
                current = current.child_first() orelse return null;
            },
            else => return current,
        }
    }

    return null;
}

fn exact_row(held: *const go_types.Type, name: []const u8) ?*const Call {
    assert(name.len > 0);

    const holder = switch (held.head) {
        .imported => |imported| imported,
        else => return null,
    };

    for (&go_standard.calls) |*row| {
        if (!std.mem.eql(u8, row.name, name)) continue;
        if (!std.mem.eql(u8, row.holder, holder.name)) continue;
        if (std.mem.eql(u8, row.path, holder.path)) return row;
    }

    return null;
}

fn fits(context: *const Context, call: GoView, row: *const Call) bool {
    assert(call.kind() == .call_expr);
    assert(row.holder.len > 0);

    if (row.result_count == 0) {
        if (is_used(call)) return false;
    }

    var arguments = call.as_call().?.arguments();

    if (!row.is_variadic) {
        if (arguments.count() != row.parameters.len) return false;
    }

    for (row.parameters) |parameter| {
        const argument = arguments.next() orelse return true;
        if (!takes(context, parameter, argument)) return false;
    }

    return true;
}

fn function_may_write(function: *const go_types.Imported) bool {
    assert(function.name.len > 0);

    var is_kept = false;
    var is_written = false;

    for (&go_standard.calls) |*row| {
        if (row.holder.len > 0) continue;
        if (!std.mem.eql(u8, row.name, function.name)) continue;
        if (std.mem.eql(u8, row.path, function.path)) return row.writes;

        if (row.writes) {
            is_written = true;
        } else {
            is_kept = true;
        }
    }

    return is_written or !is_kept;
}

fn is_shared(name: []const u8) bool {
    assert(name.len > 0);

    for (&go_standard.calls) |*row| {
        if (std.mem.eql(u8, row.name, name)) return true;
    }

    return false;
}

fn is_used(call: GoView) bool {
    assert(call.kind() == .call_expr);

    var current = call;

    for (0..nest_depth_max) |_| {
        const parent = current.parent() orelse return false;

        switch (parent.kind()) {
            .defer_stmt, .expr_stmt, .go_stmt => return false,
            .paren_expr => current = parent,
            else => return true,
        }
    }

    return true;
}

fn method_may_write(context: *const Context, call: GoView, name: []const u8) bool {
    assert(call.kind() == .call_expr);
    assert(name.len > 0);

    const operand = callee_of(call).?.child_first() orelse return true;

    if (go_types.spelled(context, operand)) |held| {
        if (exact_row(&held, name)) |row| return row.writes;
    }

    if (go_values.type_of(context, operand)) |held| {
        if (exact_row(&held, name)) |row| return row.writes;
    }

    var is_kept = false;

    for (&go_standard.calls) |*row| {
        if (row.holder.len == 0) continue;
        if (!std.mem.eql(u8, row.name, name)) continue;
        if (!fits(context, call, row)) continue;
        if (row.writes) return true;

        is_kept = true;
    }

    return !is_kept;
}

fn takes(context: *const Context, parameter: []const u8, argument: GoView) bool {
    assert(parameter.len > 0);
    assert(argument.index() < context.front.node_count());

    if (std.mem.eql(u8, parameter, "any")) return true;

    const held = go_values.type_of(context, argument) orelse return true;

    const imported = switch (held.head) {
        .declared => return false,
        .imported => |imported| imported,
        .elements, .parameter, .predeclared, .shape, .standard, .unresolved => return true,
    };

    const named = std.mem.trimStart(u8, parameter, "*");
    if (parameter.len - named.len != held.pointer_count) return false;

    const package = std.mem.cutSuffix(u8, named, imported.name) orelse return false;
    const path = std.mem.cutSuffix(u8, package, ".") orelse return false;

    return std.mem.eql(u8, path, imported.path);
}

test {
    _ = @import("go_writers_test.zig");
}
