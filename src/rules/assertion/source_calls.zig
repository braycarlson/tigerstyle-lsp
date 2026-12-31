const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_side_effects = @import("assert_side_effects.zig");
const effects = @import("effects.zig");
const source_declarations = @import("source_declarations.zig");
const source_origins = @import("source_origins.zig");
const source_values = @import("source_values.zig");
const writes = @import("writes.zig");
const Body = effects.Body;
const Captured = FunctionEffects.Captured;
const Context = @import("../context.zig");
const Effect = FunctionEffects.Effect;
const Function = scylla.Calls.Function;
const FunctionEffects = @import("../function_effects.zig");
const Mode = source_origins.Mode;
const Named = source_declarations.Named;
const Namesakes = effects.Namesakes;
const Origin = FunctionEffects.Origin;
const Resolved = effects.Resolved;
const Spreading = effects.Spreading;
const TokenRange = Context.TokenRange;
const View = scylla.View;

pub const Asserted = struct {
    arguments: TokenRange,
    call: View.Call,
};

pub const Argument = union(enum) {
    absent,
    defaulted,
    unknown,
    view: View,
};

pub const Carried = union(enum) {
    named: Named,
    origin: Origin,
};

pub const Judgement = enum { changes, keeps, unknown };

const Keyword = struct {
    name: []const u8,
    value: ?View,
};

const Wanted = struct {
    default: ?View,
    is_rest: bool,
    name: []const u8,
};

const argument_count_max: u32 = 64;
const decorator_count_max: u32 = 4;
const getter_word = "get";
const namesake_count_max: u32 = 64;
const nest_count_max: u32 = 8;
const peel_count_max: u32 = 32;
const property_decorator = "property";
const static_decorator = "staticmethod";

pub fn argument_at(
    context: *const Context,
    call: *const View.Call,
    called: *const Function,
    ordinal: u32,
) Argument {
    assert(ordinal < Effect.parameter_count_max);
    assert(called.node < context.front.node_count());

    if (ordinal == 0) return receiver_passed(context, call);

    const function = context.view(called.node).as_function() orelse return .unknown;
    const position = if (binds_a_receiver(context, called)) ordinal else ordinal - 1;
    const wanted = parameter_wanted(context, function, position) orelse return .unknown;
    var arguments = call.arguments();
    var seen: u32 = 0;

    for (0..argument_count_max) |_| {
        const argument = arguments.next() orelse {
            const default = wanted.default orelse return .absent;

            return if (outlives_the_call(context, default)) .defaulted else .absent;
        };

        if (spreads(argument)) return .unknown;

        if (keyword_at(context, argument, &arguments)) |keyword| {
            if (wanted.is_rest) {
                if (!names_a_parameter(context, function, keyword.name)) return .unknown;
            }

            if (!std.mem.eql(u8, keyword.name, wanted.name)) continue;
            return .{ .view = keyword.value orelse return .unknown };
        }

        if (seen == ordinal - 1) {
            return if (wanted.is_rest) .unknown else .{ .view = argument };
        }

        seen += 1;
    }

    return .unknown;
}

pub fn binds_a_receiver(context: *const Context, function: *const Function) bool {
    assert(function.node < context.front.node_count());

    if (context.front.language != .python) return false;
    if (function.container == null) return false;
    return !is_decorated(context, function.node, static_decorator);
}

pub fn carried_into(body: *const Body, held: Captured, offset: u32) Carried {
    const context = body.context;
    const bindings = context.front.bindings();

    assert(held.binding == effects.binding_receiver or held.binding < bindings.count());
    assert(offset <= context.source.len);

    if (held.binding == effects.binding_receiver) {
        const captures = source_declarations.captures_the_receiver(body.function.view);

        return .{ .origin = if (captures) .{ .captured = held } else .{ .parameter = 0 } };
    }

    const binding = bindings.at(held.binding);

    return switch (source_declarations.place_of(body, &binding)) {
        .inside => if (held.level == .variable)
            .{ .origin = .own }
        else
            .{ .named = source_declarations.named_before(context, &.{
                .binding = held.binding,
                .offset = offset,
            }) },
        .module => .{ .origin = .outside },
        .outer => .{ .origin = .{ .captured = held } },
    };
}

pub fn judgement_of(context: *const Context, asserted: *const Asserted) Judgement {
    assert(context.front.language != .rust);
    assert(asserted.arguments.start < asserted.arguments.end);

    const called = function_called(context, &asserted.call) orelse return .unknown;
    const effect = effects.effect_of(context, called);
    if (effect.outside) return .changes;

    var is_told = !effect.partial;

    for (effect.captures()) |held| {
        if (!is_declared_inside(context, asserted.arguments, held.binding)) return .changes;
    }

    for (0..Effect.parameter_count_max) |position| {
        const ordinal: u32 = @intCast(position);
        if (!effect.marks(ordinal)) continue;

        switch (argument_at(context, &asserted.call, called, ordinal)) {
            .absent => {},
            .defaulted => is_told = false,
            .unknown => return .changes,
            .view => |view| {
                if (!names_an_inner_value(context, asserted.arguments, view)) return .changes;
            },
        }
    }

    return if (is_told) .keeps else .unknown;
}

pub fn name_in(context: *const Context, call: *const View.Call) ?[]const u8 {
    assert(call.view.index() < context.front.node_count());

    const name = if (call.view == .javascript)
        assert_side_effects.js_call_name_text(context, call.*)
    else
        call.name_text(context.source);

    const held = name orelse return null;

    return if (held.len == 0) null else held;
}

pub fn reads_a_property(body: *const Body, view: View) bool {
    const context = body.context;

    assert(view.index() < context.front.node_count());
    assert(view.token_start() < view.token_end());

    const names_a_member = switch (view) {
        .javascript => |held| held.kind() == .member_expression,
        .python => |held| held.kind() == .attribute,
        .go, .odin, .rust, .zig => false,
    };

    if (!names_a_member) return false;

    const base = view.child_first() orelse return false;
    const name = context.text(context.tokens[view.token_end() - 1]);
    var namesakes: Namesakes = .of(context, name);

    for (0..namesake_count_max) |_| {
        const function = namesakes.next() orelse return false;
        if (function.container == null) continue;
        if (!is_a_getter(context, function)) continue;
        if (is_a_property_of(body, base, function)) return true;
    }

    return true;
}

pub fn receiver_in(call: *const View.Call) ?View {
    assert(call.view.index() < call.view.node_count());

    if (call.view == .javascript) return assert_side_effects.js_call_receiver(call.*);
    return call.receiver();
}

pub fn spread_an_edge(body: *const Body, spreading: *const Spreading, effect: *Effect) void {
    const called = spreading.called;
    const context = body.context;
    const span = spreading.edge.call;

    assert(span.end() <= context.source.len);
    assert(spreading.edge.target < context.tables.functions().len);

    if (!runs_within(body, span.offset)) return;
    if (called.outside) effect.outside = true;
    if (called.partial) effect.partial = true;

    for (called.captures()) |held| spread_a_capture(body, held, span.offset, effect);

    if (!called.marks_a_parameter()) return;

    const target = &context.tables.functions()[spreading.edge.target];

    const view = effects.call_at(context, span) orelse {
        effect.partial = true;

        return;
    };

    const call = view.as_call() orelse return;

    for (0..Effect.parameter_count_max) |position| {
        const ordinal: u32 = @intCast(position);
        if (!called.marks(ordinal)) continue;

        switch (argument_at(context, &call, target, ordinal)) {
            .absent => {},
            .defaulted, .unknown => effect.partial = true,
            .view => |argument| source_origins.trace(
                body,
                .{
                    .mode = if (called.reaches_inside(ordinal))
                        .element
                    else
                        mode_of(context, target, ordinal),
                    .subject = .{ .view = argument },
                },
                effect,
            ),
        }
    }
}

fn function_called(context: *const Context, call: *const View.Call) ?*const Function {
    assert(call.view.index() < context.front.node_count());

    if (call.receiver() != null) return method_called(context, call);
    if (writes.function_called(context, call.*)) |called| return called;
    if (receiver_in(call) != null) return null;

    const named = call.name_token() orelse return null;
    const token = context.front_token(named);
    const bindings = context.front.bindings();
    const found = bindings.reference_bound_named(token.span()) orelse return null;

    const bound = switch (bindings.reference_at(found).resolution) {
        .bound => |index| index,
        else => return null,
    };

    var namesakes: Namesakes = .of(context, context.front_text(named));

    for (0..namesake_count_max) |_| {
        const function = namesakes.next() orelse return null;
        if (function.binding == bound) return function;
    }

    return null;
}

fn holder_of(context: *const Context, call: View) ?*const Function {
    assert(call.category() == .call);
    assert(call.index() < context.front.node_count());

    var current = context.function_at(call.span().offset) orelse return null;

    for (0..nest_count_max) |_| {
        const declared = if (current == .odin) current.parent() orelse current else current;
        if (context.tables.function_at(declared.index())) |function| return function;

        current = current.enclosing_function() orelse return null;
    }

    return null;
}

fn is_a_getter(context: *const Context, function: *const Function) bool {
    assert(function.node < context.front.node_count());
    assert(function.name.end() <= context.source.len);

    if (context.front.language == .python) {
        return is_decorated(context, function.node, property_decorator);
    }

    const name = context.lexer_index_at(function.name.offset) orelse return false;
    const before = context.significant_before(name) orelse return false;

    return std.mem.eql(u8, context.text(context.tokens[before]), getter_word);
}

fn is_a_property_of(body: *const Body, base: View, property: *const Function) bool {
    const context = body.context;

    assert(property.container != null);
    assert(base.index() < context.front.node_count());

    const container = body.row.container orelse return true;
    const container_node = body.row.container_node orelse return true;
    if (property.container_node == container_node) return true;

    if (!is_the_receiver(body, base)) return true;

    const after = context.lexer_index_from(container.end());
    if (after == context.tokens.len) return true;

    const text = context.text(context.tokens[after]);
    const opener = if (body.function.view == .python) ":" else "{";

    return !std.mem.eql(u8, text, opener);
}

fn is_declared_inside(context: *const Context, arguments: TokenRange, binding: u32) bool {
    assert(arguments.start < arguments.end);
    assert(arguments.end <= context.tokens.len);

    if (binding == effects.binding_receiver) return false;

    const bindings = context.front.bindings();
    const offset = bindings.at(binding).name.offset;
    if (offset < context.tokens[arguments.start].offset) return false;
    return offset < context.tokens[arguments.end - 1].end();
}

fn is_decorated(context: *const Context, node: u32, decorator: []const u8) bool {
    assert(node < context.front.node_count());
    assert(decorator.len > 0);

    var current = node;

    for (0..decorator_count_max) |_| {
        if (current == 0) return false;

        var held = context.view(current - 1);

        for (0..peel_count_max) |_| {
            if (held != .python) return false;
            if (held.python.kind() == .decorator) break;

            held = held.parent() orelse return false;

            if (held.index() == 0) return false;
        } else return false;

        const text = scylla.scan.trim_ascii(held.text(context.source));
        if (std.mem.endsWith(u8, text, decorator)) return true;

        current = held.index();
    }

    return false;
}

fn is_the_receiver(body: *const Body, base: View) bool {
    const context = body.context;

    assert(base.index() < context.front.node_count());
    assert(body.function.view.index() < context.front.node_count());

    switch (source_values.value_of(context, base)) {
        .name => {},
        .receiver => return true,
        else => return false,
    }

    if (!body.is_a_method) return false;

    var parameters = body.function.parameters();
    const receiver = parameters.next() orelse return false;
    const name = receiver.name orelse return false;

    return std.mem.eql(u8, base.text(context.source), context.front_text(name));
}

fn keyword_at(context: *const Context, argument: View, rest: *View.Children) ?Keyword {
    assert(argument.index() < context.front.node_count());

    const first = argument.token_start();
    const name = context.text(context.tokens[first]);

    switch (argument) {
        .odin => |held| {
            if (held.kind() != .identifier_node) return null;

            const after = context.significant_after(first) orelse return null;
            if (!std.mem.eql(u8, context.text(context.tokens[after]), "=")) return null;
            return .{ .name = name, .value = rest.next() };
        },
        .python => |held| {
            if (held.kind() != .keyword) return null;
            return .{ .name = name, .value = argument.child_first() };
        },
        .go, .javascript, .rust, .zig => return null,
    }
}

fn method_called(context: *const Context, call: *const View.Call) ?*const Function {
    const tables = context.tables;

    assert(call.receiver() != null);
    assert(call.view.index() < context.front.node_count());

    const named = call.name_token() orelse return null;
    var namesakes: Namesakes = .of(context, context.front_text(named));
    if (namesakes.next() == null) return null;

    const holder = holder_of(context, call.view) orelse {
        return writes.function_called(context, call.*);
    };

    if (tables.is_truncated()) return writes.function_called(context, call.*);

    const edges: Resolved = .of(context, holder);
    const target = edges.target_only(call.view.span()) orelse return null;

    return &tables.functions()[target];
}

fn mode_of(context: *const Context, called: *const Function, ordinal: u32) Mode {
    assert(called.node < context.front.node_count());
    assert(ordinal < Effect.parameter_count_max);

    if (context.front.language != .go) return .through;
    if (ordinal != 0) return .through;

    const function = context.view(called.node).as_function() orelse return .through;
    const receiver = function.receiver() orelse return .through;

    for (receiver.token_start()..receiver.token_end()) |position| {
        const index: u32 = @intCast(position);
        if (std.mem.eql(u8, context.text(context.tokens[index]), "*")) {
            return source_origins.reached_by(.field);
        }
    }

    return .through;
}

fn names_a_parameter(context: *const Context, function: View.Function, name: []const u8) bool {
    assert(name.len > 0);
    assert(function.view.index() < context.front.node_count());

    var parameters = function.parameters();

    for (0..Effect.parameter_count_max) |_| {
        const parameter = parameters.next() orelse return false;
        const named = parameter.name orelse continue;
        if (std.mem.eql(u8, context.front_text(named), name)) return true;
    }

    return false;
}

fn names_an_inner_value(context: *const Context, arguments: TokenRange, view: View) bool {
    assert(view.index() < context.front.node_count());
    assert(arguments.start < arguments.end);

    var current = view;

    for (0..peel_count_max) |_| {
        current = switch (source_values.value_of(context, current)) {
            .address, .part, .pointee, .same => |inner| inner,
            .member => |member| member.base,
            .name => break,
            .call, .choice, .copied, .fresh, .listed, .receiver, .unknown => return false,
        };
    } else return false;

    const bindings = context.front.bindings();
    const found = context.reference_at(current.span().offset) orelse return false;

    return switch (bindings.reference_at(found).resolution) {
        .bound => |binding| is_declared_inside(context, arguments, binding),
        else => false,
    };
}

fn outlives_the_call(context: *const Context, default: View) bool {
    assert(default.index() < context.front.node_count());

    return switch (source_values.value_of(context, default)) {
        .fresh => default == .python and default.python.kind() == .dict,
        .listed => default == .python,
        else => true,
    };
}

fn parameter_wanted(context: *const Context, function: View.Function, position: u32) ?Wanted {
    assert(function.view.index() < context.front.node_count());

    var parameters = function.parameters();

    for (0..Effect.parameter_count_max) |ordinal| {
        const parameter = parameters.next() orelse return null;
        if (ordinal != position) continue;

        const name = if (parameter.name) |named| context.front_text(named) else "";

        return .{
            .default = parameter.default,
            .is_rest = parameter.variadic,
            .name = name,
        };
    }

    return null;
}

fn receiver_passed(context: *const Context, call: *const View.Call) Argument {
    assert(call.view.index() < context.front.node_count());

    if (call.view == .javascript) {
        if (call.view.javascript.kind() == .new_expression) return .absent;
    }

    const receiver = receiver_in(call) orelse {
        return if (context.front.language == .python) .unknown else .absent;
    };

    if (source_values.value_of(context, receiver) != .name) return .{ .view = receiver };

    const bindings = context.front.bindings();
    const found = context.reference_at(receiver.span().offset) orelse return .{ .view = receiver };

    return switch (bindings.reference_at(found).resolution) {
        .bound => |index| if (bindings.at(index).class == .type)
            .unknown
        else
            .{ .view = receiver },
        else => .{ .view = receiver },
    };
}

fn runs_within(body: *const Body, offset: u32) bool {
    const context = body.context;

    assert(offset <= context.source.len);

    var current = context.function_at(offset) orelse return false;

    for (0..nest_count_max) |_| {
        if (current.index() == body.function.view.index()) return true;
        if (source_declarations.running(context, current) == null) return false;

        current = current.enclosing_function() orelse return false;
    }

    return false;
}

fn spread_a_capture(body: *const Body, held: Captured, offset: u32, effect: *Effect) void {
    assert(offset <= body.context.source.len);
    if (held.binding == effects.binding_receiver) assert(held.level != .variable);

    switch (carried_into(body, held, offset)) {
        .named => |named| source_origins.trace(
            body,
            .{
                .mode = if (held.level == .inside) .element else .through,
                .subject = .{ .named = named },
            },
            effect,
        ),
        .origin => |origin| effect.add_at(origin, held.level),
    }
}

fn spreads(argument: View) bool {
    assert(argument.index() < argument.node_count());

    return switch (argument) {
        .go => false,
        .javascript => |held| held.kind() == .spread_element,
        .odin => |held| held.kind() == .variadic_expression,
        .python => |held| switch (held.kind()) {
            .keyword => held.tokens[held.token_start()].is_punctuation(.other),
            .starred => true,
            else => false,
        },
        .rust, .zig => false,
    };
}
