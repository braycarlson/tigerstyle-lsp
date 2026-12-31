const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const effects = @import("effects.zig");
const rust_chains = @import("rust_chains.zig");
const rust_places = @import("rust_places.zig");
const rust_types = @import("../rust_types.zig");
const rust_value_calls = @import("rust_value_calls.zig");
const scan = scylla.scan;
const support = @import("../support.zig");
const writes = @import("writes.zig");
const Arguments = @import("rust_arguments.zig");
const Body = effects.Body;
const Called = rust_chains.Called;
const Context = @import("../context.zig");
const Effect = @import("../function_effects.zig").Effect;
const Function = scylla.Calls.Function;
const RustView = scylla.rust.View;
const TokenRange = Context.TokenRange;
const Use = rust_chains.Use;
const View = scylla.View;

const Writer = struct {
    body: Body,
    effect: Effect,

    fn record_assignment(writer: *Writer, target: RustView) void {
        assert(target.node < writer.body.context.front.node_count());
        assert(target.token_start() < target.token_end());

        switch (target.kind()) {
            .expr_array, .expr_tuple => {
                var children = target.children();

                for (0..children.remaining) |_| {
                    writer.record_place(children.next() orelse break);
                }
            },
            else => writer.record_place(target),
        }
    }

    fn record_call(writer: *Writer, called: *const Called) void {
        const context = writer.body.context;

        assert(called.name < called.open);
        assert(called.open < context.tokens.len);

        const before = context.significant_before(called.name) orelse return;

        if (rust_chains.is_dot(context, before)) {
            const last = context.significant_before(before) orelse return;

            writer.record_method_call(called, last);
        } else {
            writer.record_path_call(called);
        }
    }

    fn record_macro(writer: *Writer, macro: RustView) void {
        const context = writer.body.context;
        const tokens = context.tokens;

        assert(macro.kind() == .macro);
        assert(macro.token_end() <= tokens.len);

        const open = for (macro.token_start()..macro.token_end()) |position| {
            if (tokens[position].opens_a_group_or_block()) break position;
        } else return;

        for (tokens[macro.token_start()..open]) |token| {
            if (scan.word_in(&quoting_macros, context.text(token))) return;
        }

        const arguments: TokenRange = .{ .end = macro.token_end(), .start = macro.token_start() };

        for (open..arguments.end) |position| {
            const index: u32 = @intCast(position);

            switch (tokens[index].kind) {
                .identifier => {
                    if (index + 1 == arguments.end) continue;
                    if (!tokens[index + 1].is_punctuation(.paren_open)) continue;

                    writer.record_call(&.{ .name = index, .open = index + 1 });
                },
                .punctuation => writer.record_macro_assignment(arguments, index),
                else => {},
            }
        }
    }

    fn record_macro_assignment(writer: *Writer, arguments: TokenRange, operator: u32) void {
        const context = writer.body.context;

        assert(arguments.start <= operator);
        assert(operator < arguments.end);

        const span = writes.span_at(context, .{
            .arguments = arguments,
            .index = operator,
        }) orelse return;

        const first = context.lexer_index_from(span.offset);
        const last = context.significant_before(operator) orelse return;

        if (first == last) {
            writer.record_name(last);
        } else {
            writer.effect.add(rust_places.origin_of(&writer.body, &.{
                .last = last,
                .use = .assigned,
            }));
        }
    }

    fn record_method_call(writer: *Writer, called: *const Called, last: u32) void {
        assert(last < called.name);
        assert(called.name < called.open);

        const use = use_of(writer.body.context, called) orelse return;
        const origin = rust_places.origin_of(&writer.body, &.{ .last = last, .use = use });

        if (use == .advanced) {
            switch (origin) {
                .parameter => |ordinal| if (!writer.effect.borrows(ordinal)) return,
                .captured, .outside, .own, .unknown => {},
            }
        }

        writer.effect.add(origin);
    }

    fn record_name(writer: *Writer, name: u32) void {
        const context = writer.body.context;

        assert(context.front.language == .rust);
        assert(name < context.tokens.len);

        const bindings = context.front.bindings();
        const found = rust_types.binding_named(context, context.tokens[name].span()) orelse {
            writer.effect.outside = true;

            return;
        };

        switch (bindings.at(found).class) {
            .local, .parameter => {},
            else => writer.effect.outside = true,
        }
    }

    fn record_node(writer: *Writer, node: RustView) void {
        const context = writer.body.context;

        assert(context.front.language == .rust);
        assert(node.node < context.front.node_count());

        switch (node.kind()) {
            .expr_assign => writer.record_assignment(node.child_first() orelse return),
            .expr_binary => {
                const right = node.child_at(1) orelse return;
                const operator = context.significant_before(right.token_start()) orelse return;
                if (!writes.assigns(context, operator)) return;

                writer.record_assignment(node.child_first() orelse return);
            },
            .expr_call, .expr_method_call => {
                const called = called_by(context, node) orelse return;
                if (writer.body.resolved.holds(node.span())) return;

                writer.record_call(&called);
            },
            .macro => writer.record_macro(node),
            else => {},
        }
    }

    fn record_path_call(writer: *Writer, called: *const Called) void {
        const context = writer.body.context;
        const name = context.text(context.tokens[called.name]);
        const owner = rust_places.owner_of(context, called.name) orelse "";

        assert(name.len > 0);
        assert(called.name < called.open);

        if (changes_the_system(context, called.name, owner)) {
            writer.effect.outside = true;

            return;
        }

        const use = use_of(context, called) orelse return;

        if (scan.word_in(&reading_functions, name)) {
            if (std.mem.eql(u8, owner, file_module)) return;
            if (std.mem.eql(u8, owner, pointer_module)) return;
        }

        const arguments = Arguments.at(context, called.open) orelse return;
        var rest = arguments;
        var borrowed = false;

        for (0..argument_count_max) |_| {
            const argument = rest.next() orelse break;
            if (!Arguments.borrows_exclusively(context, argument)) continue;

            const place = rust_places.place_in(context, argument, .lent);

            writer.effect.add(rust_places.origin_of(&writer.body, &place));
            borrowed = true;
        }

        if (borrowed) return;

        const first = arguments.nth(0) orelse {
            writer.effect.outside = true;

            return;
        };

        const place = rust_places.place_in(context, first, use);

        writer.effect.add(rust_places.origin_of(&writer.body, &place));
    }

    fn record_place(writer: *Writer, place: RustView) void {
        const context = writer.body.context;

        assert(place.node < context.front.node_count());
        assert(place.token_start() < place.token_end());

        const last = place.token_end() - 1;

        switch (place.kind()) {
            .expr_infer => {},
            .expr_path => if (place.token_start() == last) {
                writer.record_name(last);
            } else {
                writer.effect.outside = true;
            },
            else => writer.effect.add(rust_places.origin_of(&writer.body, &.{
                .last = last,
                .use = .assigned,
            })),
        }
    }
};

const advancing_methods = [_][]const u8{ "extend", "next", "next_back" };
const argument_count_max: u32 = 64;
const file_functions = [_][]const u8{ "copy", "rename", "write" };
const file_module = "fs";

const interior_writers = [_][]const u8{
    "borrow_mut",
    "call_once",
    "call_once_force",
    "clear_poison",
    "compare_and_swap",
    "compare_exchange",
    "compare_exchange_weak",
    "fetch_add",
    "fetch_and",
    "fetch_byte_add",
    "fetch_byte_sub",
    "fetch_max",
    "fetch_min",
    "fetch_nand",
    "fetch_not",
    "fetch_or",
    "fetch_ptr_add",
    "fetch_ptr_sub",
    "fetch_sub",
    "fetch_update",
    "fetch_xor",
    "get_or_init",
    "get_or_try_init",
    "lock",
    "notify_all",
    "notify_one",
    "recv",
    "recv_deadline",
    "recv_timeout",
    "replace_with",
    "send",
    "send_deadline",
    "send_timeout",
    "set",
    "store",
    "try_borrow_mut",
    "try_insert",
    "try_lock",
    "try_recv",
    "try_send",
    "try_update",
    "try_write",
    "unlock",
    "update",
    "with_borrow_mut",
    "with_mut",
    "write",
};

const pointer_module = "ptr";
const quoting_macros = [_][]const u8{ "parse_quote", "quote", "quote_spanned", "stringify" };
const read_name = "read";
const reading_functions = [_][]const u8{
    "read",
    "read_to_string",
    "read_unaligned",
    "read_volatile",
};

const system_functions = [_][]const u8{
    "create_dir",
    "create_dir_all",
    "hard_link",
    "remove_dir",
    "remove_dir_all",
    "remove_file",
    "remove_var",
    "set_current_dir",
    "set_permissions",
    "set_var",
};

pub fn borrowed_by(context: *const Context, function: View.Function) Effect {
    assert(context.front.language == .rust);
    assert(function.view.index() < context.front.node_count());

    var effect: Effect = .none;
    var parameters = function.parameters();

    for (0..parameters.remaining) |ordinal| {
        const parameter = parameters.next() orelse break;
        if (rust_places.passing_of(context, &parameter) != .exclusive) continue;

        if (ordinal < Effect.parameter_count_max) {
            effect.lend(@intCast(ordinal));
        } else {
            effect.add(.unknown);
        }
    }

    return effect;
}

pub fn called_by(context: *const Context, node: RustView) ?Called {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(node.node < context.front.node_count());

    const call = (View{ .rust = node }).as_call() orelse return null;
    const name = call.name_token() orelse return null;
    const close = node.token_end() - 1;
    if (!tokens[close].is_punctuation(.paren_close)) return null;

    const open = context.pairs.open_of(close) orelse return null;
    if (open <= name) return null;
    if (tokens[name].kind != .identifier) return null;
    return .{ .name = name, .open = open };
}

pub fn effect_in(context: *const Context, held: *const Function) Effect {
    assert(context.front.language == .rust);
    assert(held.node < context.front.node_count());

    const body = Body.of(context, held) orelse return .unknown;

    var writer: Writer = .{
        .body = body,
        .effect = borrowed_by(context, body.function),
    };

    const block = body.function.body() orelse return writer.effect;
    const end = block.token_end();
    var skipped: u32 = 0;

    for (block.index()..context.front.node_count()) |position| {
        const node = context.view(@intCast(position)).rust;
        const first = node.token_start();
        if (first >= end) break;
        if (first < skipped) continue;

        if (is_an_item(node)) {
            skipped = node.token_end();
        } else {
            writer.record_node(node);
        }
    }

    return writer.effect;
}

fn changes_the_system(context: *const Context, name: u32, owner: []const u8) bool {
    assert(context.front.language == .rust);
    assert(name < context.tokens.len);

    const spelled = context.text(context.tokens[name]);

    if (std.mem.eql(u8, owner, file_module)) {
        if (scan.word_in(&file_functions, spelled)) return true;
    }

    if (!scan.word_in(&system_functions, spelled)) return false;
    return rust_places.function_called_at(context, name) == null;
}

fn is_an_item(node: RustView) bool {
    assert(node.node < node.tree.count());

    return switch (node.kind()) {
        .item_const,
        .item_enum,
        .item_extern_crate,
        .item_fn,
        .item_foreign_mod,
        .item_impl,
        .item_macro,
        .item_mod,
        .item_static,
        .item_struct,
        .item_trait,
        .item_trait_alias,
        .item_type,
        .item_union,
        .item_use,
        => true,
        else => false,
    };
}

fn use_of(context: *const Context, called: *const Called) ?Use {
    const tokens = context.tokens;

    assert(called.name < called.open);
    assert(tokens[called.open].is_punctuation(.paren_open));

    const name = context.text(tokens[called.name]);
    const interior = scan.word_in(&interior_writers, name);

    if (!interior) {
        if (!support.is_mutating_name(context, name)) return null;
    }

    if (called.name + 1 == called.open) {
        if (rust_value_calls.returns_a_new_value(context, called.name)) return null;
    }

    if (interior) return .interior;
    if (scan.word_in(&advancing_methods, name)) return .advanced;

    if (std.mem.eql(u8, name, read_name)) {
        if (context.significant_after(called.open)) |after| {
            if (tokens[after].is_punctuation(.paren_close)) return null;
        }
    }

    return .listed;
}
