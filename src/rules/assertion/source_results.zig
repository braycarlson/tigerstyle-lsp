const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const checks = @import("assert_side_effects_checks.zig");
const effects = @import("effects.zig");
const source_calls = @import("source_calls.zig");
const source_values = @import("source_values.zig");
const Body = effects.Body;
const Context = @import("../context.zig");
const scan = scylla.scan;
const View = scylla.View;

pub const Result = union(enum) {
    attributes: View,
    class: View,
    copied: View,
    detached,
    filled: View,
    fresh,
    iterated: View,
    lent: View,
    receiver,
    returned: u32,
    same: View,
    unknown,
};

const go_allocating_functions = [_][]const u8{ "make", "new" };
const go_append = "append";
const go_maps_allocators = [_][]const u8{ "Clone", "Collect" };
const go_slice_mark = "[]";
const odin_allocating_functions = [_][]const u8{ "make", "new", "new_clone" };
const odin_allocating_modules = [_][]const u8{ "slice", "strings" };
const odin_clone = "clone";
const python_class_word = "cls";
const python_copy = "copy";
const python_copying_methods = [_][]const u8{ "items", "values" };

const python_copying_functions = [_][]const u8{
    "dict",
    "frozenset",
    "list",
    "reversed",
    "set",
    "sorted",
    "tuple",
};

const python_deep_copy = "deepcopy";

const python_fresh_functions = [_][]const u8{
    "Counter",
    "OrderedDict",
    "bytearray",
    "defaultdict",
    "deque",
};

const python_fresh_methods = [_][]const u8{
    "__class__",
    "difference",
    "fromkeys",
    "intersection",
    "keys",
    "rsplit",
    "split",
    "splitlines",
    "symmetric_difference",
    "union",
};

const python_iterating_functions = [_][]const u8{ "enumerate", "iter" };
const python_lending_methods = [_][]const u8{ "get", "setdefault" };
const python_super_function = "super";
const python_type_function = "type";
const python_namespace_function = "vars";
const script_copying_factories = [_][]const u8{ "entries", "from", "values" };

const script_copying_methods = [_][]const u8{
    "entries",
    "filter",
    "flat",
    "slice",
    "toReversed",
    "toSorted",
    "values",
};

const script_deep_copy = "structuredClone";
const script_filling_factory = "assign";

const script_fresh_factories = [_][]const u8{
    "create",
    "fromEntries",
    "getOwnPropertyNames",
    "getOwnPropertySymbols",
    "keys",
    "of",
    "ownKeys",
};

const script_fresh_methods = [_][]const u8{
    "concat",
    "flatMap",
    "keys",
    "map",
    "match",
    "matchAll",
    "split",
    "toSpliced",
    "with",
};

const script_in_place_methods = [_][]const u8{ "copyWithin", "fill", "reverse", "sort" };
const script_lending_methods = [_][]const u8{ "at", "find", "findLast", "get" };
const script_owners = [_][]const u8{ "Array", "Object", "Reflect" };
const script_parser = "JSON";

const script_passing_factories = [_][]const u8{
    "defineProperties",
    "defineProperty",
    "freeze",
    "preventExtensions",
    "seal",
    "setPrototypeOf",
};

pub fn allocates(context: *const Context, call: *const View.Call) bool {
    assert(call.view.index() < context.front.node_count());

    const name = source_calls.name_in(context, call) orelse return false;
    const owner = if (call.receiver()) |receiver| receiver.text(context.source) else "";

    return switch (context.front.language) {
        .go => go_allocates(context, call, name),
        .odin => if (owner.len == 0)
            scan.word_in(&odin_allocating_functions, name)
        else
            scan.word_in(&odin_allocating_modules, owner) and std.mem.eql(u8, name, odin_clone),
        else => false,
    };
}

pub fn result_of(body: *const Body, call: *const View.Call) Result {
    const context = body.context;

    assert(context.front.language != .rust);
    assert(call.view.index() < context.front.node_count());

    return switch (context.front.language) {
        .go => go_result(context, call),
        .javascript, .python, .typescript => {
            if (body.resolved.target_only(call.view.span())) |row| return .{ .returned = row };
            return if (call.view == .python)
                python_result(context, call)
            else
                script_result(context, call);
        },
        else => if (allocates(context, call)) .fresh else .unknown,
    };
}

fn argument_first(call: *const View.Call) ?View {
    assert(call.view.index() < call.view.node_count());

    var arguments = call.arguments();

    return arguments.next();
}

fn argument_only(call: *const View.Call) ?View {
    assert(call.view.index() < call.view.node_count());

    var arguments = call.arguments();
    const first = arguments.next() orelse return null;

    return if (arguments.next() == null) first else null;
}

fn go_allocates(context: *const Context, call: *const View.Call, name: []const u8) bool {
    assert(name.len > 0);
    assert(context.front.language == .go);

    const receiver = call.receiver() orelse {
        if (scan.word_in(&go_allocating_functions, name)) return true;
        return std.mem.eql(u8, name, go_append);
    };

    const is_maps = std.mem.eql(u8, receiver.text(context.source), "maps");
    if (is_maps) return scan.word_in(&go_maps_allocators, name);
    return checks.go_call_allocates(context, call.*, name);
}

fn go_result(context: *const Context, call: *const View.Call) Result {
    assert(context.front.language == .go);
    assert(call.view.index() < context.front.node_count());

    const text = call.view.text(context.source);

    if (std.mem.startsWith(u8, text, go_slice_mark)) {
        const converted = argument_first(call) orelse return .unknown;
        const is_nil = std.mem.eql(u8, converted.text(context.source), "nil");

        return if (is_nil) .fresh else .unknown;
    }

    const name = source_calls.name_in(context, call) orelse return .unknown;
    if (!go_allocates(context, call, name)) return .unknown;
    if (call.receiver() != null) return .fresh;
    if (!std.mem.eql(u8, name, go_append)) return .fresh;
    if (checks.go_mutates_a_fresh_value(context, call.*, name)) return .fresh;
    return .{ .filled = argument_first(call) orelse return .unknown };
}

fn python_bare_result(context: *const Context, call: *const View.Call, name: []const u8) Result {
    const bindings = context.front.bindings();

    assert(name.len > 0);
    assert(call.receiver() == null);

    if (std.mem.eql(u8, name, python_class_word)) return .fresh;

    const callee = call.callee() orelse return .unknown;
    const found = context.reference_at(callee.span().offset) orelse return .unknown;
    const first = argument_first(call);

    switch (bindings.reference_at(found).resolution) {
        .bound => |index| switch (bindings.at(index).class) {
            .import => {
                if (std.mem.eql(u8, name, python_deep_copy)) return .detached;
                if (scan.word_in(&python_fresh_functions, name)) return .fresh;
                if (!std.mem.eql(u8, name, python_copy)) return .unknown;
                return .{ .copied = first orelse return .unknown };
            },
            .type => return .fresh,
            else => return .unknown,
        },
        .builtin => {
            if (scan.word_in(&python_fresh_functions, name)) return .fresh;

            if (scan.word_in(&python_copying_functions, name)) {
                return .{ .copied = first orelse return .fresh };
            }

            if (scan.word_in(&python_iterating_functions, name)) {
                return .{ .iterated = first orelse return .unknown };
            }

            if (std.mem.eql(u8, name, python_super_function)) return python_super_result(call);

            const only = argument_only(call) orelse return .unknown;

            if (std.mem.eql(u8, name, python_type_function)) return .{ .class = only };
            if (std.mem.eql(u8, name, python_namespace_function)) return .{ .attributes = only };
            return .unknown;
        },
        else => return .unknown,
    }
}

fn python_result(context: *const Context, call: *const View.Call) Result {
    assert(context.front.language == .python);
    assert(call.view.index() < context.front.node_count());

    const name = source_calls.name_in(context, call) orelse {
        const callee = call.callee() orelse return .unknown;
        const inner = callee.as_call() orelse return .unknown;
        const named = source_calls.name_in(context, &inner) orelse return .unknown;

        return if (std.mem.eql(u8, named, python_type_function)) .fresh else .unknown;
    };

    const receiver = call.receiver() orelse return python_bare_result(context, call, name);
    if (std.mem.eql(u8, name, python_deep_copy)) return .detached;
    if (scan.word_in(&python_copying_methods, name)) return .{ .copied = receiver };
    if (scan.word_in(&python_fresh_methods, name)) return .fresh;
    if (scan.word_in(&python_lending_methods, name)) return .{ .lent = receiver };

    if (std.mem.eql(u8, name, python_copy)) {
        return .{ .copied = argument_first(call) orelse receiver };
    }

    const names_a_module = source_values.names_an_import(context, receiver);
    if (!names_a_module) return .unknown;
    return if (scan.word_in(&python_fresh_functions, name)) .fresh else .unknown;
}

fn python_super_result(call: *const View.Call) Result {
    assert(call.view == .python);
    assert(call.receiver() == null);

    var arguments = call.arguments();

    if (arguments.next() == null) return .receiver;
    return .{ .same = arguments.next() orelse return .unknown };
}

fn script_factory_result(call: *const View.Call, name: []const u8) Result {
    assert(name.len > 0);
    assert(call.view == .javascript);

    if (scan.word_in(&script_fresh_factories, name)) return .fresh;

    const first = argument_first(call) orelse return .unknown;

    if (std.mem.eql(u8, name, script_filling_factory)) return .{ .filled = first };
    if (scan.word_in(&script_copying_factories, name)) return .{ .copied = first };
    return if (scan.word_in(&script_passing_factories, name)) .{ .same = first } else .unknown;
}

fn script_result(context: *const Context, call: *const View.Call) Result {
    assert(call.view == .javascript);
    assert(call.view.index() < context.front.node_count());

    const name = source_calls.name_in(context, call) orelse return .unknown;

    const receiver = source_calls.receiver_in(call) orelse {
        return if (std.mem.eql(u8, name, script_deep_copy)) .detached else .unknown;
    };

    const owner = receiver.text(context.source);
    if (std.mem.eql(u8, owner, script_parser)) return .detached;
    if (scan.word_in(&script_owners, owner)) return script_factory_result(call, name);
    if (scan.word_in(&script_copying_methods, name)) return .{ .copied = receiver };
    if (scan.word_in(&script_fresh_methods, name)) return .fresh;
    if (scan.word_in(&script_in_place_methods, name)) return .{ .same = receiver };
    return if (scan.word_in(&script_lending_methods, name)) .{ .lent = receiver } else .unknown;
}
