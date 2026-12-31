const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const rust_origins = @import("rust_origins.zig");
const Context = @import("context.zig");
const RustResolver = @import("rust_resolver.zig");
const RustView = scylla.rust.View;
const scan = scylla.scan;

pub const Output = union(enum) {
    never,
    nothing,
    type: RustView,
    unknown,
};

pub const Returned = struct {
    future: Future,
    output: Output,

    pub const Future = enum { conditional, none, sure };
};

const Method = struct { held: []const u8, name: []const u8 };

const Named = union(enum) {
    function: RustView,
    unknown,
    value: RustView,
};

const boxed_future_names = [_][]const u8{ "BoxFuture", "LocalBoxFuture" };
const conditional_word = "cfg_attr";
const entry_word = "main";
const entry_words = [_][]const u8{ entry_word, test_word };
const future_name = "Future";
const hops_max: u32 = 8;
const output_name = "Output";
const parens_max: u32 = 16;
const poll_name = "poll";
const self_type_name = "Self";
const test_word = "test";
const types_followed_max: u32 = 8;
const wrapper_names = [_][]const u8{ "Box", "Pin" };

pub fn called_by(resolver: *const RustResolver, call: RustView) ?RustView {
    assert(resolver.is_ready);
    assert(call.kind().category() == .call);

    if (call.kind() != .expr_call) return null;

    var current = unparenthesized(call.child_first() orelse return null);

    for (0..hops_max) |_| {
        switch (current.kind()) {
            .expr_closure => return current,
            .expr_path => {},
            else => return null,
        }

        switch (named_by(resolver, current)) {
            .function => |function| return function,
            .unknown => return null,
            .value => |value| current = unparenthesized(value),
        }
    }

    return null;
}

pub fn returned_by(resolver: *const RustResolver, function: RustView) Returned {
    assert(resolver.is_ready);
    assert(function.as_function() != null);

    const held = function.as_function().?;
    const is_closure = function.kind() == .expr_closure;
    const declared = RustResolver.child_typed(if (is_closure) function else held.signature().?);
    const omitted: Output = if (is_closure) .unknown else .nothing;
    const output = if (declared) |annotation| output_declared(resolver, annotation) else omitted;

    if (held.is_async()) {
        const is_run = runs_to_the_end(resolver.context, function);

        return .{ .future = if (is_run) .none else .sure, .output = output };
    }

    const annotation = declared orelse {
        const is_future = is_closure and body_is_async(function);

        return .{ .future = if (is_future) .sure else .none, .output = output };
    };

    return output_awaited(resolver, annotation) orelse .{ .future = .none, .output = output };
}

pub fn unparenthesized(root: RustView) RustView {
    assert(root.kind().is_node());

    var current = root;

    for (0..parens_max) |_| {
        switch (current.kind()) {
            .expr_group, .expr_paren => current = current.child_first() orelse break,
            else => break,
        }
    }

    assert(current.index() >= root.index());

    return current;
}

fn associated_with(resolver: *const RustResolver, owner: RustView, name: []const u8) ?RustView {
    assert(owner.kind().category() == .type);
    assert(name.len > 0);

    const typed = rust_origins.typed_by(resolver, owner);
    const held = rust_origins.name_of_type(resolver, &typed) orelse return null;
    return method_held(resolver, &.{ .held = held, .name = name });
}

fn associated_with_self(resolver: *const RustResolver, path: *const RustResolver.Path) ?RustView {
    assert(path.count == 2);
    assert(path.start < resolver.context.tokens.len);

    const offset = resolver.context.tokens[path.start].offset;

    if (resolver.member_of_self_at(offset, &.{ .space = .value, .text = path.last() })) |binding| {
        return function_bound(resolver, binding);
    }

    const holder = resolver.holder_of_self_at(offset) orelse return null;
    if (holder.kind() != .item_impl) return null;

    if (RustResolver.child_typed(holder)) |owner| {
        if (associated_with(resolver, owner, path.last())) |function| return function;
    }

    const implemented = holder.child_first_of(.path) orelse return null;
    const spelled = resolver.path_spelled(implemented) orelse return null;
    return method_held(resolver, &.{ .held = spelled.last(), .name = path.last() });
}

fn attribute_names_an_entry(context: *const Context, attribute: RustView) bool {
    assert(attribute.kind() == .attribute);

    const tokens = context.tokens_in(attribute.span());
    var follows_a_separator = false;

    for (tokens) |token| {
        if (follows_a_separator) {
            const text = context.text(token);
            if (scan.word_in(&entry_words, text)) return true;
        }

        follows_a_separator = context.is_path_separator(token);
    }

    return false;
}

fn body_is_async(closure: RustView) bool {
    assert(closure.kind() == .expr_closure);

    const held = closure.as_function() orelse return false;
    const body = unparenthesized(held.body() orelse return false);
    if (body.kind() == .expr_async) return true;

    const block = switch (body.kind()) {
        .block => body,
        .expr_block => body.child_first_of(.block) orelse return false,
        else => return false,
    };

    const tail = block.children().last() orelse return false;
    return unparenthesized(tail).kind() == .expr_async;
}

fn covers_every_argument(context: *const Context, implementation: RustView) bool {
    assert(implementation.kind() == .item_impl);
    assert(implementation.span().end() <= context.source.len);

    const generics = implementation.child_first_of(.generics);
    const clause = implementation.child_first_of(.where_clause);

    for ([_]?RustView{ clause, generics }) |held| {
        const holder = held orelse continue;
        if (states_a_bound(holder)) return false;
    }

    const typed = RustResolver.child_typed(implementation) orelse return false;
    const path = typed.child_first_of(.path) orelse return false;
    const segment = path.children_of(.path_segment).last() orelse return false;
    var arguments = segment.children();

    for (0..arguments.remaining) |_| {
        const argument = arguments.next() orelse return true;

        switch (argument.kind()) {
            .ident, .lifetime => {},
            else => {
                const declared = generics orelse return false;

                if (!declares_a_parameter(context, &.{
                    .argument = argument,
                    .generics = declared,
                })) return false;
            },
        }
    }

    return true;
}

fn declares_a_parameter(
    context: *const Context,
    options: *const struct { argument: RustView, generics: RustView },
) bool {
    assert(options.generics.kind() == .generics);
    assert(options.argument.span().end() <= context.source.len);

    const text = options.argument.text(context.source);
    var parameters = options.generics.children();

    for (0..parameters.remaining) |_| {
        const parameter = parameters.next() orelse return false;
        const name = parameter.child_first_of(.ident) orelse continue;
        if (std.mem.eql(u8, name.text(context.source), text)) return true;
    }

    return false;
}

fn function_bound(resolver: *const RustResolver, binding: u32) ?RustView {
    assert(binding < resolver.context.front.bindings().count());

    const signature = resolver.holder_of(binding) orelse return null;
    if (signature.kind() != .signature) return null;

    const function = signature.parent() orelse return null;

    assert(function.index() < signature.index());

    return if (function.as_function() == null) null else function;
}

fn function_or_unknown(function: ?RustView) Named {
    const held = function orelse return .unknown;

    assert(held.kind().is_node());

    return .{ .function = held };
}

fn method_held(resolver: *const RustResolver, method: *const Method) ?RustView {
    assert(method.held.len > 0);
    assert(method.name.len > 0);

    const context = resolver.context;
    const query: scylla.Calls.MethodQuery = .{ .held = method.held, .name = method.name };
    const found = context.tables.method_of(&query) orelse return null;

    return context.view(found.node).rust;
}

fn method_implemented(
    resolver: *const RustResolver,
    callee: RustView,
    path: *const RustResolver.Path,
) ?RustView {
    assert(callee.kind() == .expr_path);
    assert(path.count > 0);

    const owner = path.qualifier() orelse return null;
    const method = method_held(resolver, &.{ .held = owner, .name = path.last() }) orelse {
        return null;
    };

    const span = method.span();
    const offset = callee.span().offset;
    const calls_itself = offset >= span.offset and offset < span.end();

    return if (calls_itself) null else method;
}

fn named_by(resolver: *const RustResolver, callee: RustView) Named {
    assert(callee.kind() == .expr_path);

    const spelled = callee.child_first_of(.path) orelse return .unknown;
    var path = resolver.path_spelled(spelled) orelse return .unknown;

    path.space = .value;

    if (path.count == 1) {
        if (RustResolver.child_typed(callee)) |owner| {
            return function_or_unknown(associated_with(resolver, owner, path.last()));
        }

        if (reference_bound(resolver, path.start)) |binding| {
            if (function_bound(resolver, binding)) |function| return .{ .function = function };
            if (value_bound(resolver, binding)) |value| return .{ .value = value };
        }
    }

    if (std.mem.eql(u8, path.first(), self_type_name)) {
        if (path.count != 2) return .unknown;
        return function_or_unknown(associated_with_self(resolver, &path));
    }

    return switch (resolver.resolve(&path)) {
        .declared, .items, .module => .unknown,
        .foreign => |foreign| function_or_unknown(method_implemented(resolver, callee, &foreign)),
        .member => |member| function_or_unknown(method_held(resolver, &.{
            .held = resolver.name_of(member.binding),
            .name = member.name,
        })),
        .value => |binding| function_or_unknown(function_bound(resolver, binding)),
    };
}

fn output_awaited(resolver: *const RustResolver, annotation: RustView) ?Returned {
    assert(resolver.is_ready);
    assert(annotation.kind().category() == .type);

    var node = annotation;

    for (0..types_followed_max) |_| {
        const typed = rust_origins.typed_by(resolver, node);

        switch (typed) {
            .foreign => |foreign| {
                const argument = rust_origins.argument_at(foreign.node, 0);
                const name = foreign.path.last();

                if (scan.word_in(&boxed_future_names, name)) {
                    return .{ .future = .sure, .output = output_named(resolver, argument) };
                }

                if (!scan.word_in(&wrapper_names, name)) return null;

                node = argument orelse return null;
            },
            .other => |other| return switch (other.kind()) {
                .type_impl_trait, .type_trait_object => output_bound(resolver, other),
                else => output_implemented(resolver, &typed),
            },
            .parameter => return null,
            .record => return output_implemented(resolver, &typed),
        }
    }

    return null;
}

fn output_bound(resolver: *const RustResolver, bounded: RustView) ?Returned {
    const source = resolver.context.source;

    assert(bounded.kind().category() == .type);

    var bounds = bounded.children_of(.trait_bound);

    for (0..bounds.remaining) |_| {
        const bound = bounds.next() orelse break;
        const path = bound.child_first_of(.path) orelse continue;
        const segment = path.children_of(.path_segment).last() orelse continue;
        const name = segment.child_first_of(.ident) orelse continue;
        if (!std.mem.eql(u8, name.text(source), future_name)) continue;

        const output = output_named(resolver, output_in(resolver, segment, .assoc_type));

        return .{ .future = .sure, .output = output };
    }

    return null;
}

fn output_declared(resolver: *const RustResolver, annotation: RustView) Output {
    assert(resolver.is_ready);
    assert(annotation.kind().category() == .type);

    const settled = switch (annotation.kind()) {
        .type_group, .type_paren, .type_path => switch (rust_origins.typed_by(
            resolver,
            annotation,
        )) {
            .foreign, .parameter, .record => annotation,
            .other => |other| other,
        },
        else => annotation,
    };

    return switch (settled.kind()) {
        .type_never => .never,
        .type_tuple => if (settled.child_first() == null) .nothing else .{ .type = annotation },
        else => .{ .type = annotation },
    };
}

fn output_implemented(
    resolver: *const RustResolver,
    typed: *const rust_origins.Typed,
) ?Returned {
    assert(resolver.is_ready);

    const held = rust_origins.name_of_type(resolver, typed) orelse return null;
    const poll = method_held(resolver, &.{ .held = held, .name = poll_name }) orelse return null;
    const implementation = poll.parent() orelse return null;
    if (implementation.kind() != .item_impl) return null;

    const implemented = implementation.child_first_of(.path) orelse return null;
    const path = resolver.path_spelled(implemented) orelse return null;
    if (!std.mem.eql(u8, path.last(), future_name)) return null;

    const covers_the_type = covers_every_argument(resolver.context, implementation);

    return .{
        .future = if (covers_the_type) .sure else .conditional,
        .output = output_named(resolver, output_in(resolver, implementation, .impl_item_type)),
    };
}

fn output_in(
    resolver: *const RustResolver,
    holder: RustView,
    comptime wanted: scylla.rust.Kind,
) ?RustView {
    assert(holder.kind().is_node());

    var associated = holder.children_of(wanted);

    for (0..associated.remaining) |_| {
        const held = associated.next() orelse return null;
        const name = held.child_first_of(.ident) orelse continue;
        if (!std.mem.eql(u8, name.text(resolver.context.source), output_name)) continue;
        return RustResolver.child_typed(held);
    }

    return null;
}

fn output_named(resolver: *const RustResolver, named: ?RustView) Output {
    const annotation = named orelse return .unknown;

    assert(annotation.kind().is_node());

    return output_declared(resolver, annotation);
}

fn reference_bound(resolver: *const RustResolver, start: u32) ?u32 {
    const context = resolver.context;

    assert(start < context.tokens.len);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(context.tokens[start].span()) orelse {
        return null;
    };

    return switch (bindings.reference_at(reference).resolution) {
        .bound => |binding| binding,
        else => null,
    };
}

fn runs_to_the_end(context: *const Context, function: RustView) bool {
    assert(function.kind().is_node());

    var attributes = function.children_of(.attribute);

    for (0..attributes.remaining) |_| {
        const attribute = attributes.next() orelse return false;
        const spelled = attribute.child_first() orelse continue;

        const path = if (spelled.kind() == .path)
            spelled
        else
            spelled.child_first_of(.path) orelse continue;

        const name = path.children_of(.path_segment).last() orelse continue;
        const text = name.text(context.source);
        if (std.mem.eql(u8, text, entry_word)) return true;

        const is_qualified_test = name.token_start() > path.token_start() and
            std.mem.eql(u8, text, test_word);

        if (is_qualified_test) return true;
        if (!std.mem.eql(u8, text, conditional_word)) continue;
        if (attribute_names_an_entry(context, attribute)) return true;
    }

    return false;
}

fn states_a_bound(holder: RustView) bool {
    assert(holder.kind() == .generics or holder.kind() == .where_clause);

    var children = holder.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse return false;
        var bounds = child.children_of(.trait_bound);

        for (0..bounds.remaining) |_| {
            const bound = bounds.next() orelse break;
            if (!bound.holds(.question)) return true;
        }
    }

    return false;
}

fn value_bound(resolver: *const RustResolver, binding: u32) ?RustView {
    assert(binding < resolver.context.front.bindings().count());

    var current = resolver.context.view(resolver.node_of(binding)).rust;

    for (0..hops_max) |_| {
        const parent = current.parent() orelse return null;

        switch (parent.kind()) {
            .item_const, .item_static => return parent.children().last(),
            .local => return resolver.sibling_after(current),
            .pat_ident, .pat_paren, .pat_type => current = parent,
            else => return null,
        }
    }

    return null;
}
