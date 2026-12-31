const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const checks = @import("assert_side_effects_checks.zig");
const effects = @import("effects.zig");
const go_writers = @import("go_writers.zig");
const source_calls = @import("source_calls.zig");
const source_declarations = @import("source_declarations.zig");
const source_origins = @import("source_origins.zig");
const source_values = @import("source_values.zig");
const support = @import("../support.zig");
const Body = effects.Body;
const Context = @import("../context.zig");
const Effect = @import("../function_effects.zig").Effect;
const Function = scylla.Calls.Function;
const Mode = source_origins.Mode;
const scan = scylla.scan;
const View = scylla.View;

const Writer = struct {
    body: *const Body,
    effect: Effect,

    fn record(writer: *Writer, view: View) void {
        const context = writer.body.context;

        assert(view.index() < context.front.node_count());
        assert(view.span().end() <= context.source.len);

        if (view.as_call()) |call| {
            writer.record_call(&call);

            return;
        }

        switch (view) {
            .go => |held| switch (held.kind()) {
                .assign_stmt => writer.record_targets(view),
                .inc_dec_stmt => writer.record_first(view),
                else => {},
            },
            .javascript => |held| switch (held.kind()) {
                .assignment_expression,
                .augmented_assignment_expression,
                .for_in_statement,
                .update_expression,
                => writer.record_first(view),
                .unary_expression => {
                    const operator = context.text(context.tokens[view.token_start()]);

                    if (std.mem.eql(u8, operator, delete_word)) writer.record_first(view);
                },
                else => {},
            },
            .odin => |held| switch (held.kind()) {
                .assignment_statement => writer.record_targets(view),
                .update_statement => writer.record_first(view),
                else => {},
            },
            .python => |held| switch (held.kind()) {
                .assign => writer.record_targets(view),
                .ann_assign => {
                    const is_bare = source_values.child_at(view, 2) == null;

                    if (!is_bare) writer.record_first(view);
                },
                .async_for, .@"for", .named_expr => writer.record_first(view),
                .aug_assign => writer.record_augmented(view),
                .delete => writer.record_every(view),
                .with_item => {
                    if (source_values.child_at(view, 1)) |name| writer.record_target(name);
                },
                else => {},
            },
            .rust, .zig => {},
        }
    }

    fn record_augmented(writer: *Writer, view: View) void {
        const context = writer.body.context;

        assert(view.python.kind() == .aug_assign);
        assert(view.index() < context.front.node_count());

        const target = view.child_first() orelse return;
        const value = view.children().last() orelse return;

        if (source_values.value_of(context, target) != .name) {
            writer.trace(target, .replaced);

            return;
        }

        switch (growth_by(value)) {
            .absent => writer.trace(target, .replaced),
            .present => writer.trace(target, .through),
            .unknown => {
                var effect: Effect = .none;

                source_origins.trace(
                    writer.body,
                    .{ .mode = .through, .subject = .{ .view = target } },
                    &effect,
                );

                if (!effect.is_none()) writer.effect.add(.unknown);

                writer.trace(target, .replaced);
            },
        }
    }

    fn record_bare_call(writer: *Writer, call: *const View.Call, name: []const u8) void {
        const context = writer.body.context;

        assert(name.len > 0);
        assert(call.view.index() < context.front.node_count());

        switch (context.front.language) {
            .go => if (scan.word_in(&go_value_functions, name)) return,
            .javascript, .typescript => {
                writer.effect.add(.outside);

                return;
            },
            else => {},
        }

        writer.record_first_argument(call, mode_written(context, &.{ .name = name, .owner = "" }));
    }

    fn record_call(writer: *Writer, call: *const View.Call) void {
        const context = writer.body.context;

        assert(call.view.index() < context.front.node_count());

        const name = source_calls.name_in(context, call) orelse return;
        if (!writes_by_name(context, call, name)) return;
        if (writer.body.resolved.holds(call.view.span())) return;

        const receiver = source_calls.receiver_in(call) orelse {
            writer.record_bare_call(call, name);

            return;
        };

        if (names_a_module(context, receiver)) {
            writer.record_module_call(call, receiver, name);
        } else if (names_a_python_builtin(context, receiver)) {
            writer.record_first_argument(call, .through);
        } else {
            const is_go = context.front.language == .go;

            writer.trace(receiver, if (is_go) source_origins.reached_by(.method) else .through);
        }
    }

    fn record_every(writer: *Writer, view: View) void {
        assert(view.index() < writer.body.context.front.node_count());

        var children = view.children();

        for (0..target_count_max) |_| writer.record_target(children.next() orelse return);

        writer.effect.add(.unknown);
    }

    fn record_first(writer: *Writer, view: View) void {
        assert(view.index() < writer.body.context.front.node_count());

        writer.record_target(view.child_first() orelse return);
    }

    fn record_first_argument(writer: *Writer, call: *const View.Call, mode: Mode) void {
        const context = writer.body.context;

        assert(call.view.index() < context.front.node_count());

        var arguments = call.arguments();

        const first = arguments.next() orelse {
            writer.effect.add(.outside);

            return;
        };

        const is_an_address = source_values.value_of(context, first) == .address;
        const is_the_pointee = is_an_address and mode == .reached;

        writer.trace(first, if (is_the_pointee) .through else mode);
    }

    fn record_module_call(
        writer: *Writer,
        call: *const View.Call,
        module: View,
        name: []const u8,
    ) void {
        const context = writer.body.context;

        assert(name.len > 0);
        assert(module.index() < context.front.node_count());

        const owner = module.text(context.source);

        const writes_an_argument = switch (context.front.language) {
            .go => scan.word_in(&go_argument_modules, owner) or
                passes_an_address(context, call),
            .javascript, .typescript => scan.word_in(&script_argument_modules, owner),
            .odin => !scan.word_in(&odin_global_modules, owner) and
                !starts_with_any(&odin_printing_prefixes, name),
            else => true,
        };

        if (writes_an_argument) {
            const called: QualifiedName = .{ .name = name, .owner = owner };

            writer.record_first_argument(call, mode_written(context, &called));
        } else {
            writer.effect.add(.outside);
        }
    }

    fn record_target(writer: *Writer, target: View) void {
        assert(target.index() < writer.body.context.front.node_count());

        var count: u32 = 1;
        var pending: [target_count_max]View = @splat(target);

        for (0..target_count_max) |position| {
            if (position == count) return;

            const held = pending[position];

            if (!source_declarations.is_a_pattern(held)) {
                writer.trace(held, .replaced);

                continue;
            }

            var children = targets_in(held);

            for (0..target_count_max) |_| {
                const child = children.next() orelse break;

                if (count == target_count_max) {
                    writer.effect.add(.unknown);

                    return;
                }

                pending[count] = child;
                count += 1;
            }
        }
    }

    fn record_targets(writer: *Writer, view: View) void {
        const context = writer.body.context;

        assert(view.index() < context.front.node_count());

        const is_python = context.front.language == .python;
        const last = view.children().last() orelse return;
        var children = view.children();

        for (0..target_count_max) |_| {
            const child = children.next() orelse return;
            if (child.index() == last.index()) return;

            writer.record_target(child);

            if (is_python) continue;

            const after = context.significant_after(child.token_end() - 1) orelse return;
            if (!context.tokens[after].is_punctuation(.comma)) return;
        }

        writer.effect.add(.unknown);
    }

    fn trace(writer: *Writer, view: View, mode: Mode) void {
        assert(view.index() < writer.body.context.front.node_count());

        source_origins.trace(
            writer.body,
            .{ .mode = mode, .subject = .{ .view = view } },
            &writer.effect,
        );
    }
};

const Growth = enum { absent, present, unknown };

const QualifiedName = struct {
    name: []const u8,
    owner: []const u8,
};

const delete_word = "delete";
const go_argument_modules = [_][]const u8{ "atomic", "slices", "sort" };
const go_clearing_function = "clear";
const go_element_writers = [_][]const u8{ "clear", "close", "copy", "delete" };
const go_interface_writers = [_][]const u8{ "Sort", "Stable" };
const go_slices_module = "slices";
const go_slices_writers = [_][]const u8{ "Reverse", "Sort", "SortFunc", "SortStableFunc" };
const go_sort_module = "sort";

const go_sort_writers = [_][]const u8{
    "Float64s",
    "Ints",
    "Slice",
    "SliceStable",
    "Sort",
    "Stable",
    "Strings",
};

const go_value_functions = [_][]const u8{"append"};
const odin_copying_function = "copy";
const odin_global_modules = [_][]const u8{"rand"};
const odin_printing_prefixes = [_][]const u8{ "eprint", "fprint", "print" };
const odin_slice_module = "slice";

const odin_slice_writers = [_][]const u8{
    "fill",
    "reverse",
    "rotate_left",
    "rotate_right",
    "sort",
    "sort_by",
    "sort_by_cmp",
    "sort_by_key",
    "stable_sort",
    "stable_sort_by",
    "stable_sort_by_cmp",
    "swap",
    "swap_with_slice",
    "zero",
};

const python_argument_writers = [_][]const u8{
    "delattr",
    "heapify",
    "heappop",
    "heappush",
    "heappushpop",
    "heapreplace",
    "insort",
    "insort_left",
    "insort_right",
    "next",
    "setattr",
    "shuffle",
};

const python_returning_writers = [_][]const u8{ "pop", "popitem", "popleft", "setdefault" };

const python_silent_writers = [_][]const u8{
    "add",
    "append",
    "appendleft",
    "clear",
    "discard",
    "extend",
    "extendleft",
    "insert",
    "remove",
    "reverse",
    "sort",
    "update",
};

const python_special_writers = [_][]const u8{
    "__delattr__",
    "__delitem__",
    "__setattr__",
    "__setitem__",
};

const script_argument_modules = [_][]const u8{ "Atomics", "Object", "Reflect", "crypto" };
const target_count_max: u32 = 64;

pub fn effect_in(context: *const Context, function: *const Function) Effect {
    assert(context.front.language != .rust);
    assert(function.node < context.front.node_count());

    const body = Body.of(context, function) orelse return .unknown;
    const block = body.function.body() orelse return .none;
    const end = block.span().end();
    var writer: Writer = .{ .body = &body, .effect = .none };
    var skipped: u32 = 0;

    for (block.index()..context.front.node_count()) |position| {
        const view = context.view(@intCast(position));
        const offset = view.span().offset;
        if (offset >= end) break;
        if (offset < skipped) continue;

        if (view.as_function() == null) {
            writer.record(view);

            continue;
        }

        if (source_declarations.running(context, view) == null) skipped = view.span().end();
    }

    return writer.effect;
}

fn growth_by(value: View) Growth {
    assert(value == .python);
    assert(value.index() < value.node_count());

    return switch (value.python.kind()) {
        .compare, .constant, .joined_str, .unary_op => .absent,
        .dict, .dict_comp, .generator_exp, .list, .list_comp, .set, .set_comp => .present,
        else => .unknown,
    };
}

fn mode_written(context: *const Context, called: *const QualifiedName) Mode {
    assert(called.name.len > 0);
    assert(context.front.language != .rust);

    const elements = source_origins.reached_by(.index);
    const is_bare = called.owner.len == 0;
    const name = called.name;
    const owner = called.owner;

    switch (context.front.language) {
        .go => {
            if (is_bare) return if (scan.word_in(&go_element_writers, name)) elements else .through;
            if (std.mem.eql(u8, owner, go_slices_module)) return elements;
            if (!std.mem.eql(u8, owner, go_sort_module)) return .through;
            return if (scan.word_in(&go_interface_writers, name)) .element else elements;
        },
        .odin => {
            const writes_a_copy = is_bare and std.mem.eql(u8, name, odin_copying_function);
            const is_direct = writes_a_copy or std.mem.eql(u8, owner, odin_slice_module);

            return if (is_direct) elements else .through;
        },
        else => return .through,
    }
}

fn names_a_module(context: *const Context, receiver: View) bool {
    assert(receiver.index() < context.front.node_count());

    if (receiver == .javascript) {
        const name = receiver.text(context.source);
        if (scan.word_in(&script_argument_modules, name)) return true;
    }

    return source_values.names_an_import(context, receiver);
}

fn names_a_python_builtin(context: *const Context, receiver: View) bool {
    assert(receiver.index() < context.front.node_count());

    if (receiver != .python) return false;
    if (source_values.value_of(context, receiver) != .name) return false;

    const found = context.reference_at(receiver.span().offset) orelse return false;

    return context.front.bindings().reference_at(found).resolution == .builtin;
}

fn passes_an_address(context: *const Context, call: *const View.Call) bool {
    assert(context.front.language == .go);
    assert(call.view.index() < context.front.node_count());

    var arguments = call.arguments();
    const first = arguments.next() orelse return false;

    return source_values.value_of(context, first) == .address;
}

fn stands_alone(view: View) bool {
    assert(view == .python);
    assert(view.index() < view.node_count());

    const holder = view.parent() orelse return false;

    switch (holder.python.kind()) {
        .expr => return true,
        .list_comp, .set_comp => {},
        else => return false,
    }

    const element = holder.child_first() orelse return false;
    if (element.index() != view.index()) return false;

    const statement = holder.parent() orelse return false;

    return statement.python.kind() == .expr;
}

fn starts_with_any(comptime prefixes: []const []const u8, name: []const u8) bool {
    comptime assert(prefixes.len > 0);
    assert(name.len > 0);

    return for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) break true;
    } else false;
}

fn targets_in(pattern: View) View.Children {
    assert(source_declarations.is_a_pattern(pattern));

    var children = pattern.children();

    if (pattern != .javascript) return children;

    switch (pattern.javascript.kind()) {
        .pair, .pair_pattern => _ = children.next(),
        else => {},
    }

    return children;
}

fn writes_a_slice(context: *const Context, call: *const View.Call, name: []const u8) bool {
    assert(name.len > 0);
    assert(call.view.index() < context.front.node_count());

    const is_go = context.front.language == .go;

    const receiver = source_calls.receiver_in(call) orelse {
        return is_go and std.mem.eql(u8, name, go_clearing_function);
    };

    const owner = receiver.text(context.source);
    const is_a_slice = std.mem.eql(u8, owner, odin_slice_module);

    if (!is_go) return is_a_slice and scan.word_in(&odin_slice_writers, name);
    if (std.mem.eql(u8, owner, go_sort_module)) return scan.word_in(&go_sort_writers, name);
    if (std.mem.eql(u8, owner, go_slices_module)) return scan.word_in(&go_slices_writers, name);
    return false;
}

fn writes_by_name(context: *const Context, call: *const View.Call, name: []const u8) bool {
    assert(name.len > 0);
    assert(call.view.index() < context.front.node_count());

    switch (context.front.language) {
        .go => {
            if (support.is_mutating_name(context, name)) {
                return go_writers.may_write(context, call.view.go, name);
            }

            return writes_a_slice(context, call, name);
        },
        .odin => {
            if (support.is_mutating_name(context, name)) return true;
            return writes_a_slice(context, call, name);
        },
        .javascript, .typescript => {
            if (call.view.javascript.kind() != .call_expression) return false;
            if (support.is_mutating_name(context, name)) return true;
            return checks.js_contextual_mutation(context, call.*, name);
        },
        .python => {
            if (source_calls.receiver_in(call) == null) {
                return scan.word_in(&python_argument_writers, name);
            }

            if (scan.word_in(&python_returning_writers, name)) return true;
            if (scan.word_in(&python_argument_writers, name)) return true;
            if (scan.word_in(&python_special_writers, name)) return true;
            if (!scan.word_in(&python_silent_writers, name)) return false;
            return stands_alone(call.view);
        },
        else => return false,
    }
}
