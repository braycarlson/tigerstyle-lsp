const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_side_effects = @import("assert_side_effects.zig");
const scan = scylla.scan;
const stream = scylla.stream;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Binding = scylla.Front.Bindings.Binding;
const Context = @import("../context.zig");
const Declaration = View.Declaration;
const Function = scylla.Calls.Function;
const Language = scylla.Language;
const Span = scylla.Span;
const Token = scylla.Token;
const TokenRange = Context.TokenRange;
const View = scylla.View;

pub const Site = struct {
    arguments: TokenRange,
    index: u32,
};

const TypeWalk = struct {
    context: *const Context,
    end: u32,
    position: u32,

    fn init(context: *const Context, spelled: View) TypeWalk {
        assert(spelled == .zig);
        assert(spelled.span().end() <= context.source.len);

        return .{
            .context = context,
            .end = spelled.span().end(),
            .position = spelled.index(),
        };
    }

    fn next(walk: *TypeWalk) ?View {
        const count = walk.context.front.node_count();

        assert(walk.position <= count);

        if (walk.position == count) return null;

        const held = walk.context.view(walk.position);
        if (held.span().offset >= walk.end) return null;

        walk.position = if (pointed_at_by(held)) |target| target.index() else walk.position + 1;

        assert(walk.position > held.index());

        return held;
    }
};

const address_operator = "&";
const allocating_functions = [_][]const u8{ "make", "new" };
const arrow = "=>";
const assigning_operators = [_][]const u8{ "&&=", "&^=", ">>>=", "||=" };
const attribute_marker = "#";
const bar = "|";
const comparison_operators = [_][]const u8{ "!=", "!==", "<=", "==", "===", "=>", ">=" };
const comparison_prefixes = [_][]const u8{ "!", "!=", "<", "=", "==", ">" };
const lookback_token_count_max: u32 = 4_096;
const membership_word = "in";
const mutable_borrow_suffix = "_mut";
const propagation_operator = "?";
const reference_prefixes = [_][]const u8{ "*", "[]", "[^]", "[dynamic]", "^", "map[" };
const return_arrow = "->";
const two_value_markers = [_][]const u8{ "_eq", "_matches", "_ne" };
const type_count_max: u32 = 16;
const type_ends = [_][]const u8{ ",", ";", "|", "||" };
const type_token_count_max: u32 = 64;
const type_word = "type";
const walrus = ":=";

pub fn span_at(context: *const Context, site: Site) ?Span {
    assert(site.arguments.start <= site.index);
    assert(site.index < site.arguments.end);

    if (!assigns(context, site.index)) return null;

    return switch (context.front.language) {
        .python => python_span(context, site),
        .rust => rust_span(context, site),
        else => tree_span(context, site),
    };
}

pub fn changes_a_local(context: *const Context, site: Site) bool {
    assert(site.arguments.start <= site.index);
    assert(site.index < site.arguments.end);

    if (context.front.language == .python) return false;

    const destination = destination_of(context, site.index) orelse return false;
    const held: Site = .{ .arguments = site.arguments, .index = destination };
    if (points_inside(context, held)) return true;

    if (passes_a_pointer(context, .{
        .destination = destination,
        .index = site.index,
    })) {
        return false;
    }

    return owns_its_value(context, held);
}

pub fn function_called(context: *const Context, call: View.Call) ?*const Function {
    assert(call.view.category() == .call);

    const named = call.name_token() orelse return null;
    const name = context.tokens[named];

    if (call.receiver()) |receiver| {
        const held = context.tables.receiver_type_of(&.{
            .node = call.view,
            .receiver = receiver,
        }) orelse return null;

        return context.tables.method_of(&.{ .held = held, .name = context.text(name) });
    }

    const binding = binding_named(context, name.span()) orelse return null;
    if (binding.node >= context.front.node_count()) return null;
    return context.tables.function_at(context.view(binding.node).declaring_of().index());
}

pub fn owner_at(context: *const Context, offset: u32) ?View {
    assert(offset <= context.source.len);

    const position = node_starting_by(context, offset) orelse return null;
    const innermost = context.view(position);
    if (offset < innermost.span().end()) return innermost;

    var ancestors = innermost.ancestors();

    for (0..position) |_| {
        const ancestor = ancestors.next() orelse return null;
        if (offset < ancestor.span().end()) return ancestor;
    }

    return null;
}

pub fn points_at_a_variable(context: *const Context, spelled: View) bool {
    var types: [type_count_max]View = undefined;
    var count: u32 = 1;

    types[0] = spelled;

    for (0..type_count_max) |position| {
        if (position == count) return false;

        var walk: TypeWalk = .init(context, types[position]);

        for (0..context.front.node_count()) |_| {
            const held = walk.next() orelse break;

            if (pointed_at_by(held)) |target| {
                if (!is_constant_before(context, &.{ .pointer = held, .target = target })) {
                    return true;
                }
            }

            const value = aliased_by(context, held) orelse continue;
            if (count == type_count_max) return true;

            types[count] = value;
            count += 1;
        }
    }

    return true;
}

pub fn node_span(context: *const Context, site: Site) Span {
    const tokens = context.tokens;

    assert(site.arguments.start <= site.index);
    assert(site.index < site.arguments.end);

    const offset = tokens[site.index].offset;
    const owner = owner_at(context, offset) orelse return argument_span(context, site);
    const span = owner.span();
    if (span.offset < tokens[site.arguments.start].offset) return argument_span(context, site);
    if (span.end() > tokens[site.arguments.end - 1].end()) return argument_span(context, site);
    return span;
}

pub fn value_of(context: *const Context, name: Span) ?View {
    assert(name.end() <= context.source.len);

    const binding = binding_named(context, name) orelse return null;
    const declaration = declaration_of(context, &binding) orelse return null;

    return declaration.value();
}

fn argument_span(context: *const Context, site: Site) Span {
    const tokens = context.tokens;

    assert(site.arguments.start <= site.index);
    assert(site.index < site.arguments.end);

    const whole = context.pairs.argument_around(
        .{ .first = site.arguments.start, .last = site.arguments.end },
        site.index,
    );

    assert(whole.first <= site.index);
    assert(site.index < whole.last);

    const last = whole.last - 1;
    const closes = last > site.index and context.pairs.open_of(last) == site.arguments.start;
    const until = if (closes) last else whole.last;

    return stream.span_of_range(tokens, .{ .start = whole.first, .until = until });
}

fn node_starting_by(context: *const Context, offset: u32) ?u32 {
    const count = context.front.node_count();
    var first: u32 = 0;
    var last = count;

    assert(offset <= context.source.len);

    while (first < last) {
        const middle = first + @divFloor(last - first, 2);

        if (context.view(middle).span().offset <= offset) {
            first = middle + 1;
        } else {
            last = middle;
        }
    }

    if (first == 0) return null;

    const position = first - 1;

    assert(position < count);

    return position;
}

pub fn assigns(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    if (token.is_punctuation(.assign)) return !compares(context, index);

    const text = context.text(token);

    assert(text.len == token.length);

    if (token.is_punctuation(.colon)) return std.mem.eql(u8, text, walrus);

    if (token.kind == .punctuation) {
        if (scan.word_in(&assigning_operators, text)) return true;
    }

    if (!token.is_punctuation(.other)) return false;
    if (std.mem.eql(u8, text, "++")) return !context.conventions.plus_plus_concatenates;
    if (std.mem.eql(u8, text, "--")) return true;
    if (text.len < 2) return false;
    if (text[text.len - 1] != '=') return false;
    return !scan.word_in(&comparison_operators, text);
}

fn compares(context: *const Context, index: u32) bool {
    if (index == 0) return false;

    const previous = context.tokens[index - 1];
    const token = context.tokens[index];

    assert(token.is_punctuation(.assign));
    assert(previous.offset <= token.offset);

    if (previous.end() != token.offset) return false;
    return scan.word_in(&comparison_prefixes, context.text(previous));
}

fn python_span(context: *const Context, site: Site) ?Span {
    assert(context.front.language == .python);
    assert(site.index < site.arguments.end);

    const operator = context.tokens[site.index];

    assert(operator.kind == .punctuation);

    if (!operator.is_punctuation(.colon)) {
        if (names_an_argument(context, site.index)) return null;
        return argument_span(context, site);
    }

    const owner = owner_at(context, operator.offset) orelse return argument_span(context, site);

    const binds = switch (owner) {
        .python => |held| held.kind() == .named_expr,
        .go, .javascript, .odin, .rust, .zig => false,
    };

    if (!binds) return argument_span(context, site);
    if (binds_a_lambda_local(context, site, owner)) return null;
    return owner.span();
}

fn names_an_argument(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(context.conventions.arguments_are_named);

    if (index < 2) return false;
    if (tokens[index - 1].kind != .identifier) return false;
    if (tokens[index - 2].is_punctuation(.paren_open)) return true;
    return tokens[index - 2].is_punctuation(.comma);
}

fn binds_a_lambda_local(context: *const Context, site: Site, owner: View) bool {
    assert(site.arguments.start <= site.index);
    assert(owner.span().contains(context.tokens[site.index].offset));

    const opened = context.tokens[site.arguments.start].offset;
    const offset = owner.span().offset;
    var ancestors = owner.ancestors();

    assert(opened <= offset);

    for (0..owner.index()) |_| {
        const ancestor = ancestors.next() orelse return false;
        if (ancestor.span().offset < opened) return false;
        if (ancestor.category() != .lambda) continue;

        const function = ancestor.as_function() orelse return false;
        const body = function.body() orelse continue;

        assert(body.index() > ancestor.index());

        if (body.span().contains(offset)) return true;
    }

    return false;
}

fn tree_span(context: *const Context, site: Site) ?Span {
    assert(site.arguments.start <= site.index);
    assert(site.index < site.arguments.end);

    const operator = context.tokens[site.index];
    const owner = owner_at(context, operator.offset) orelse return null;
    if (!stores(owner)) return null;

    var children = owner.children();
    const first = children.next() orelse return owner.span();
    var last = first;
    var leaves = leaves_the_assertion(context, site, first);

    assert(first.index() > owner.index());

    for (0..owner.node_count()) |_| {
        const child = children.next() orelse break;
        if (child.span().offset > operator.offset) break;

        if (leaves_the_assertion(context, site, child)) leaves = true;

        last = child;
    }

    assert(first.span().offset <= last.span().offset);

    if (!leaves) return null;
    if (owner.category() != .loop) return owner.span();
    return Span.between(.{ .start = first.span().offset, .stop = last.span().end() });
}

fn stores(owner: View) bool {
    assert(owner.index() < owner.node_count());

    if (owner.category() == .assignment) return true;

    return switch (owner) {
        .go => |held| held.kind() == .range_stmt,
        .javascript => |held| held.kind() == .update_expression,
        .odin, .python, .rust, .zig => false,
    };
}

fn leaves_the_assertion(context: *const Context, site: Site, target: View) bool {
    assert(site.index < site.arguments.end);
    assert(target.span().end() <= context.source.len);

    if (target.category() == .declaration) return false;

    const range: TokenRange = .{ .end = target.token_end(), .start = target.token_start() };

    assert(range.end <= context.tokens.len);

    if (range.start >= range.end) return true;
    return !stays_inside(context, .{ .arguments = site.arguments, .target = range });
}

fn stays_inside(
    context: *const Context,
    options: struct {
        arguments: TokenRange,
        target: TokenRange,
    },
) bool {
    assert(options.arguments.start < options.arguments.end);
    assert(options.target.start < options.target.end);

    const first = context.tokens[options.target.start];
    const site: Site = .{ .arguments = options.arguments, .index = options.target.start };

    if (first.opens_a_group_or_block()) {
        return unpacks_inside(context, .{
            .arguments = options.arguments,
            .target = options.target,
        });
    }

    if (first.kind != .identifier) return false;

    if (options.target.end - options.target.start > 1) {
        if (is_a_dereference(context, options.target)) return points_inside(context, site);
        if (!reaches_one_level(context, options.target)) return false;
        if (owns_its_value(context, site)) return true;
        return points_inside(context, site);
    }

    if (support.names_the_discard(context, context.text(first))) return true;
    return is_local(context, site);
}

fn is_a_dereference(context: *const Context, target: TokenRange) bool {
    assert(target.start + 1 < target.end);
    assert(target.end <= context.tokens.len);

    const second = context.tokens[target.start + 1];
    if (!second.is_punctuation(.dot)) return false;
    if (second.length == 1) return false;
    return target.end - target.start == 2;
}

fn points_inside(context: *const Context, site: Site) bool {
    assert(site.index < context.tokens.len);
    assert(context.tokens[site.index].kind == .identifier);

    const variable = variable_behind(context, site) orelse return false;

    return owns_its_value(context, .{ .arguments = site.arguments, .index = variable });
}

fn variable_behind(context: *const Context, site: Site) ?u32 {
    assert(site.arguments.start < site.arguments.end);
    assert(site.index < context.tokens.len);

    if (context.front.language != .zig) return null;

    const binding = binding_inside(context, site) orelse return null;
    if (captures_a_pointer(context, &binding)) return place_captured(context, &binding);

    const declaration = declaration_of(context, &binding) orelse return null;
    const value = declaration.value() orelse return null;
    if (!takes_an_address(context, value)) return null;
    return place_of(context, value);
}

fn captures_a_pointer(context: *const Context, binding: *const Binding) bool {
    assert(binding.name.end() <= context.source.len);

    const name = context.lexer_index_from(binding.name.offset);

    assert(name < context.tokens.len);

    if (name < 2) return false;
    if (binding.node >= context.front.node_count()) return false;
    return context.tokens[name - 1].is_punctuation(.star);
}

fn place_captured(context: *const Context, binding: *const Binding) ?u32 {
    assert(binding.node < context.front.node_count());
    assert(captures_a_pointer(context, binding));

    const held = context.view(binding.node);

    const kind = switch (held) {
        .zig => |zig| zig.kind(),
        .go, .javascript, .odin, .python, .rust => return null,
    };

    const holder = switch (kind) {
        .@"for", .@"if", .@"while" => held,
        .switch_case => held.parent() orelse return null,
        else => return null,
    };

    var operands = holder.children();
    const name = context.lexer_index_from(binding.name.offset);

    for (0..captures_before(context, name) orelse return null) |_| {
        _ = operands.next() orelse return null;
    }

    const operand = operands.next() orelse return null;
    if (kind != .@"for") return place_of(context, operand);
    if (!takes_an_address(context, operand)) return null;
    return place_of(context, operand);
}

fn captures_before(context: *const Context, name: u32) ?u32 {
    assert(name < context.tokens.len);
    assert(context.tokens[name].kind == .identifier);

    var count: u32 = 0;

    for (1..name + 1) |distance| {
        const token = context.tokens[name - distance];
        if (std.mem.eql(u8, context.text(token), bar)) return count;

        if (token.is_punctuation(.comma)) {
            count += 1;

            continue;
        }

        if (token.kind == .identifier) continue;
        if (!token.is_punctuation(.star)) return null;
    }

    return null;
}

fn takes_an_address(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);

    return std.mem.startsWith(u8, view.text(context.source), address_operator);
}

fn place_of(context: *const Context, view: View) ?u32 {
    assert(view.token_end() <= context.tokens.len);

    const tokens = context.tokens;

    const place: TokenRange = .{
        .end = view.token_end(),
        .start = view.token_start() + @intFromBool(takes_an_address(context, view)),
    };

    if (place.start >= place.end) return null;
    if (tokens[place.start].kind != .identifier) return null;
    if (place.end - place.start == 1) return place.start;
    if (!reaches_one_level(context, place)) return null;
    return place.start;
}

fn passes_a_pointer(
    context: *const Context,
    options: struct {
        destination: u32,
        index: u32,
    },
) bool {
    const tokens = context.tokens;

    assert(options.index < tokens.len);
    assert(options.destination + 1 < tokens.len);

    if (context.front.language != .zig) return false;
    if (options.destination < options.index) return false;
    if (tokens[options.destination + 1].is_punctuation(.bracket_open)) return false;
    return !std.mem.eql(u8, context.text(tokens[options.destination - 1]), address_operator);
}

fn unpacks_inside(
    context: *const Context,
    options: struct {
        arguments: TokenRange,
        target: TokenRange,
    },
) bool {
    const tokens = context.tokens;

    assert(options.target.start < options.target.end);
    assert(tokens[options.target.start].opens_a_group_or_block());

    for (options.target.start + 1..options.target.end) |position| {
        const index: u32 = @intCast(position);
        const token = tokens[index];

        if (token.is_punctuation(.star)) return false;

        if (token.is_punctuation(.dot)) {
            if (token.length == 1) return false;
        }

        if (token.kind != .identifier) continue;
        if (support.names_the_discard(context, context.text(token))) continue;

        if (index + 1 < options.target.end) {
            if (tokens[index + 1].is_punctuation(.colon)) continue;
        }

        if (!is_local(context, .{ .arguments = options.arguments, .index = index })) return false;
    }

    return true;
}

fn reaches_one_level(context: *const Context, target: TokenRange) bool {
    assert(target.start + 1 < target.end);
    assert(target.end <= context.tokens.len);

    const tokens = context.tokens;
    const second = target.start + 1;

    assert(tokens[target.start].kind == .identifier);

    if (tokens[second].is_punctuation(.dot)) {
        if (tokens[second].length != 1) return false;
        return target.end - target.start == 3;
    }

    if (!tokens[second].is_punctuation(.bracket_open)) return false;

    const close = context.pairs.partner_of(second) orelse return false;

    return close + 1 == target.end;
}

pub fn is_local(context: *const Context, site: Site) bool {
    assert(site.index < context.tokens.len);
    assert(context.tokens[site.index].kind == .identifier);

    if (context.front.language == .rust) return declared_before(context, site) != null;
    return binding_inside(context, site) != null;
}

fn owns_its_value(context: *const Context, site: Site) bool {
    assert(site.index < context.tokens.len);
    assert(context.tokens[site.index].kind == .identifier);

    if (context.front.language == .rust) {
        const declared = declared_before(context, site) orelse return false;

        return builds_a_rust_value(context, .{ .declared = declared, .limit = site.index });
    }

    const binding = binding_inside(context, site) orelse return false;
    const declaration = declaration_of(context, &binding) orelse return false;

    if (declaration.view == .zig) {
        if (!declaration.is_mutable()) return false;
    }

    if (declaration.view != .javascript) {
        if (declaration.type_of()) |spelled| return !is_a_reference(context, spelled);
    }

    const value = declaration.value() orelse return false;
    if (value == .zig) return holds_a_value(context, value, site.index);
    return builds_a_value(context, value);
}

fn holds_a_value(context: *const Context, value: View, name: u32) bool {
    assert(name + 1 < context.tokens.len);
    assert(value.span().end() <= context.source.len);

    const indexed = context.tokens[name + 1].is_punctuation(.bracket_open);

    const kind = switch (value) {
        .zig => |held| held.kind(),
        .go, .javascript, .odin, .python, .rust => return false,
    };

    return switch (kind) {
        .array_init, .array_init_dot, .deref, .struct_init, .struct_init_dot => true,
        .call => returns_a_value(context, value, indexed),
        .identifier_node => copies_a_parameter(context, value),
        .@"try" => if (value.child_first()) |tried|
            returns_a_value(context, tried, indexed)
        else
            false,
        else => false,
    };
}

fn returns_a_value(context: *const Context, value: View, indexed: bool) bool {
    assert(value == .zig);

    const call = value.as_call() orelse return false;
    const called = function_called(context, call) orelse return !indexed;
    const function = context.view(called.node).as_function() orelse return !indexed;
    const returned = function.returns() orelse return !indexed;

    assert(returned == .zig);

    return !points_at_a_variable(context, returned);
}

fn copies_a_parameter(context: *const Context, value: View) bool {
    assert(value == .zig);

    const binding = binding_named(context, value.span()) orelse return false;
    if (binding.class != .parameter) return false;
    if (binding.node >= context.front.node_count()) return false;

    const signature = context.view(binding.node);
    const above = signature.parent() orelse return false;
    const function = above.as_function() orelse return false;
    var parameters = function.parameters();

    for (0..parameters.remaining) |_| {
        const parameter = parameters.next() orelse return false;
        const name = parameter.name orelse continue;
        if (context.front_token(name).offset != binding.name.offset) continue;

        const spelled = parameter.type_of orelse return false;

        return !points_at_a_variable(context, spelled);
    }

    return false;
}

fn aliased_by(context: *const Context, view: View) ?View {
    assert(view.span().end() <= context.source.len);

    if (view.category() != .name) return null;

    const value = value_of(context, view.span()) orelse return null;

    return switch (value.category()) {
        .name, .type => value,
        else => null,
    };
}

fn pointed_at_by(view: View) ?View {
    assert(view.index() < view.node_count());

    const kind = switch (view) {
        .go, .javascript, .odin, .python, .rust => return null,
        .zig => |held| held.kind(),
    };

    if (kind != .ptr_type) return null;

    const children = view.children();
    return children.last();
}

fn is_constant_before(
    context: *const Context,
    options: *const struct {
        pointer: View,
        target: View,
    },
) bool {
    assert(options.pointer.index() < options.target.index());
    assert(options.pointer.token_start() < options.target.token_start());

    const depth = context.pairs.depth_of(options.target.token_start());

    for (options.pointer.token_start()..options.target.token_start()) |position| {
        if (!context.tokens[position].is_keyword(.constant)) continue;
        if (context.pairs.depth_of(@intCast(position)) == depth) return true;
    }

    return false;
}

fn binding_named(context: *const Context, name: Span) ?Binding {
    const bindings = context.front.bindings();

    assert(name.end() <= context.source.len);

    const reference = bindings.reference_bound_named(name) orelse return null;

    return switch (bindings.reference_at(reference).resolution) {
        .bound => |index| bindings.at(index),
        else => null,
    };
}

fn binding_inside(context: *const Context, site: Site) ?Binding {
    const tokens = context.tokens;

    assert(site.arguments.start < site.arguments.end);
    assert(site.index < tokens.len);

    const binding = binding_named(context, tokens[site.index].span()) orelse return null;
    if (binding.name.offset < tokens[site.arguments.start].offset) return null;
    if (binding.name.offset >= tokens[site.arguments.end - 1].end()) return null;
    return binding;
}

fn declaration_of(context: *const Context, binding: *const Binding) ?Declaration {
    assert(binding.name.end() <= context.source.len);

    if (binding.node >= context.front.node_count()) return null;

    const node = context.view(binding.node);

    const declaration = node.as_declaration() orelse declaration: {
        const above = node.parent() orelse return null;

        break :declaration above.as_declaration() orelse return null;
    };

    const name = declaration.name_token() orelse return null;

    assert(name < context.front.tokens().len);

    if (context.front_token(name).offset != binding.name.offset) return null;
    return declaration;
}

fn is_a_reference(context: *const Context, spelled: View) bool {
    assert(spelled.span().end() <= context.source.len);

    if (spelled == .zig) return points_at_a_variable(context, spelled);

    const text = spelled.text(context.source);

    for (reference_prefixes) |prefix| {
        if (std.mem.startsWith(u8, text, prefix)) return true;
    }

    return false;
}

fn builds_a_value(context: *const Context, value: View) bool {
    assert(value.span().end() <= context.source.len);

    return switch (value) {
        .go => |held| switch (held.kind()) {
            .call_expr => allocates(context, value),
            .composite_lit, .star_expr => true,
            .unary_expr => builds_under_an_address(context, value),
            else => false,
        },
        .javascript => |held| switch (held.kind()) {
            .array, .new_expression, .object => true,
            else => false,
        },
        .odin => |held| switch (held.kind()) {
            .address, .@"struct" => true,
            .call_expression => allocates(context, value),
            .unary_expression => builds_under_an_address(context, value),
            else => false,
        },
        .python, .rust, .zig => false,
    };
}

fn allocates(context: *const Context, value: View) bool {
    assert(value.span().end() <= context.source.len);

    const call = value.as_call() orelse return false;
    const name = call.name_token() orelse return false;

    assert(name < context.front.tokens().len);

    return scan.word_in(&allocating_functions, context.front_text(name));
}

fn builds_under_an_address(context: *const Context, value: View) bool {
    assert(value.span().end() <= context.source.len);

    if (!takes_an_address(context, value)) return false;

    const inner = value.child_first() orelse return false;

    assert(inner.index() > value.index());

    return switch (inner) {
        .go => |held| held.kind() == .composite_lit,
        .odin => |held| held.kind() == .@"struct",
        .javascript, .python, .rust, .zig => false,
    };
}

fn destination_of(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    const open = index + 1;
    const tokens = context.tokens;

    if (index >= 2) {
        if (tokens[index - 1].is_punctuation(.dot)) return receiver_of(context, index);
        if (context.is_path_separator(tokens[index - 1])) return null;
    }

    if (open >= tokens.len) return null;
    if (!tokens[open].is_punctuation(.paren_open)) return null;
    return argument_first_of(context, open);
}

fn receiver_of(context: *const Context, index: u32) ?u32 {
    assert(index >= 2);
    assert(index < context.tokens.len);

    const receiver = index - 2;

    assert(context.tokens[receiver + 1].is_punctuation(.dot));

    if (context.tokens[receiver].kind != .identifier) return null;
    if (context.pairs.receiver_start(index) != receiver) return null;
    return receiver;
}

fn argument_first_of(context: *const Context, open: u32) ?u32 {
    assert(open < context.tokens.len);
    assert(context.tokens[open].is_punctuation(.paren_open));

    const tokens = context.tokens;
    const close = context.pairs.partner_of(open) orelse return null;
    const addressed = std.mem.eql(u8, context.text(tokens[open + 1]), address_operator);
    const name = if (addressed) open + 2 else open + 1;

    assert(open < close);

    if (name >= close) return null;
    if (tokens[name].kind != .identifier) return null;

    const indexed = tokens[name + 1].is_punctuation(.bracket_open);
    const last = if (indexed) context.pairs.partner_of(name + 1) orelse return null else name;

    assert(name <= last);
    assert(last < close);

    if (last + 1 == close) return name;
    if (tokens[last + 1].is_punctuation(.comma)) return name;
    return null;
}

fn rust_span(context: *const Context, site: Site) ?Span {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(tokens[site.index].kind == .punctuation);

    if (tokens[site.index].is_punctuation(.assign)) {
        if (names_an_associated_type(context, site)) return null;
        if (names_a_macro_argument(context, site)) return null;
        if (types_a_macro_argument(context, site)) return null;
        if (initializes_a_declaration(context, site)) return null;
        if (configures_an_attribute(context, site)) return null;
    }

    const start = target_start(context, site);
    if (start == site.index) return argument_span(context, site);

    const target: TokenRange = .{ .end = site.index, .start = start };
    if (stays_inside(context, .{ .arguments = site.arguments, .target = target })) return null;

    const until = statement_end(context, site, start);

    return stream.span_of_range(tokens, .{ .start = start, .until = until });
}

fn names_an_associated_type(context: *const Context, site: Site) bool {
    const tokens = context.tokens;

    assert(site.index < tokens.len);
    assert(site.arguments.start <= site.index);

    if (site.index < site.arguments.start + 3) return false;
    if (tokens[site.index - 1].kind != .identifier) return false;

    var cursor = site.index - 2;
    var depth: u32 = 0;

    if (tokens[cursor].is_punctuation(.less)) return true;
    if (!tokens[cursor].is_punctuation(.comma)) return false;

    while (cursor > site.arguments.start + 1) {
        cursor -= 1;

        const token = tokens[cursor];
        if (token.opens_a_group_or_block()) return false;
        if (token.is_punctuation(.semicolon)) return false;

        if (token.closes_a_group_or_block()) {
            cursor = context.pairs.open_of(cursor) orelse return false;

            continue;
        }

        if (token.is_punctuation(.greater)) depth += 1;

        if (token.is_punctuation(.less)) {
            if (depth == 0) return true;

            depth -= 1;
        }
    }

    return false;
}

fn names_a_macro_argument(context: *const Context, site: Site) bool {
    const tokens = context.tokens;

    assert(site.index < tokens.len);
    assert(context.conventions.macros_invoke_with_bang);

    if (site.index < 2) return false;
    if (tokens[site.index - 1].kind != .identifier) return false;

    const enclosing = context.pairs.enclosing_at(tokens[site.index].offset) orelse return false;
    const opener = enclosing.open;

    assert(opener < site.index);

    if (opener <= site.arguments.start) return names_an_assertion_option(context, .{
        .index = site.index,
        .opener = opener,
    });

    if (opener < 2) return false;
    if (!tokens[opener - 1].is_punctuation(.bang)) return false;
    if (tokens[opener - 2].kind != .identifier) return false;
    if (opener == site.index - 2) return true;

    const before = tokens[site.index - 2];

    return switch (before.kind) {
        .identifier, .number, .string => true,
        .punctuation => before.is_punctuation(.comma) or before.closes_a_group(),
        else => false,
    };
}

fn types_a_macro_argument(context: *const Context, site: Site) bool {
    const tokens = context.tokens;

    assert(site.index < tokens.len);
    assert(tokens[site.index].is_punctuation(.assign));

    const enclosing = context.pairs.enclosing_at(tokens[site.index].offset) orelse return false;
    if (!tokens[enclosing.open].is_punctuation(.paren_open)) return false;

    var cursor = site.index;

    for (0..type_token_count_max) |_| {
        cursor -= 1;

        if (cursor == enclosing.open) return false;

        const token = tokens[cursor];
        const text = context.text(token);

        if (token.closes_a_group_or_block()) {
            cursor = context.pairs.open_of(cursor) orelse return false;

            continue;
        }

        if (scan.word_in(&type_ends, text)) return false;
        const is_a_colon = token.is_punctuation(.colon) and token.length == 1;
        if (is_a_colon) return true;
    }

    return false;
}

fn names_an_assertion_option(
    context: *const Context,
    options: struct { index: u32, opener: u32 },
) bool {
    const tokens = context.tokens;

    assert(options.opener < options.index);
    assert(options.index < tokens.len);

    if (options.opener < 2) return false;
    if (options.index < options.opener + 3) return false;
    if (!tokens[options.opener - 1].is_punctuation(.bang)) return false;
    if (!tokens[options.index - 2].is_punctuation(.comma)) return false;

    const named = tokens[options.opener - 2];

    if (named.kind != .identifier) {
        if (!named.is_keyword(.assert)) return false;
    }

    const macro = context.text(named);
    const compared: u32 = if (compares_two_values(macro)) 2 else 1;
    var commas: u32 = 0;
    var depth: u32 = 0;

    for (tokens[options.opener + 1 .. options.index - 1]) |token| {
        if (token.opens_a_group_or_block()) depth += 1;
        if (token.closes_a_group_or_block()) depth -|= 1;
        if (depth > 0) continue;

        if (token.is_punctuation(.comma)) commas += 1;
    }

    assert(commas > 0);

    return commas >= compared;
}

fn compares_two_values(macro: []const u8) bool {
    assert(macro.len > 0);

    for (two_value_markers) |marker| {
        if (std.mem.endsWith(u8, macro, marker)) return true;
    }

    return false;
}

fn initializes_a_declaration(context: *const Context, site: Site) bool {
    assert(site.arguments.start <= site.index);
    assert(context.tokens[site.index].is_punctuation(.assign));

    const tokens = context.tokens;
    var cursor = site.index;

    while (cursor > site.arguments.start + 1) {
        cursor -= 1;

        const token = tokens[cursor];
        if (declares(context, cursor)) return true;
        if (token.opens_a_group_or_block()) return false;
        if (token.is_punctuation(.semicolon)) return false;

        if (token.is_punctuation(.assign)) {
            const earlier: Site = .{ .arguments = site.arguments, .index = cursor };
            if (!names_an_associated_type(context, earlier)) return false;
        }

        if (!token.closes_a_group_or_block()) continue;

        cursor = context.pairs.open_of(cursor) orelse return false;
    }

    return false;
}

fn declares(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index > 0);
    assert(index < tokens.len);

    const keyword = switch (tokens[index].kind) {
        .keyword => |held| held,
        else => return false,
    };

    return switch (keyword) {
        .constant => !tokens[index - 1].is_punctuation(.star),
        .declare => true,
        .other => std.mem.eql(u8, context.text(tokens[index]), type_word),
        else => false,
    };
}

fn configures_an_attribute(context: *const Context, site: Site) bool {
    assert(site.arguments.start <= site.index);

    const tokens = context.tokens;
    var offset = tokens[site.index].offset;

    for (site.arguments.start..site.index) |_| {
        const enclosing = context.pairs.enclosing_at(offset) orelse return false;
        if (enclosing.open <= site.arguments.start) return false;

        assert(tokens[enclosing.open].offset < offset);

        if (tokens[enclosing.open].is_punctuation(.bracket_open)) {
            return std.mem.eql(u8, context.text(tokens[enclosing.open - 1]), attribute_marker);
        }

        if (!tokens[enclosing.open].is_punctuation(.paren_open)) return false;

        offset = tokens[enclosing.open].offset;
    }

    return false;
}

fn target_start(context: *const Context, site: Site) u32 {
    assert(site.arguments.start <= site.index);
    assert(site.index < site.arguments.end);

    const tokens = context.tokens;
    var first = site.index;
    var joined = true;

    while (first > site.arguments.start + 1) {
        const token = tokens[first - 1];

        if (token.is_punctuation(.star)) {
            if (first == site.index) break;

            first -= 1;
            joined = false;

            continue;
        }

        if (joins_a_path(context, token)) {
            first -= 1;
            joined = true;

            continue;
        }

        if (!joined) break;

        if (token.closes_a_group_or_block()) {
            first = context.pairs.open_of(first - 1) orelse break;

            continue;
        }

        if (!token.ends_a_value()) break;

        first -= 1;
        joined = false;
    }

    assert(first <= site.index);

    return first;
}

fn joins_a_path(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (token.is_punctuation(.dot)) return token.length == 1;
    if (context.is_path_separator(token)) return true;
    return std.mem.eql(u8, context.text(token), propagation_operator);
}

fn statement_end(context: *const Context, site: Site, start: u32) u32 {
    assert(start < site.index);
    assert(site.index < site.arguments.end);

    const tokens = context.tokens;
    const opens = stream.opens_a_statement(tokens, start);
    var cursor = site.index + 1;

    while (cursor < site.arguments.end) {
        const token = tokens[cursor];
        if (token.is_punctuation(.semicolon)) break;
        if (token.closes_a_group_or_block()) break;

        if (token.is_punctuation(.comma)) {
            if (!opens) break;
        }

        if (token.opens_a_group_or_block()) {
            cursor = context.pairs.partner_of(cursor) orelse break;
        }

        cursor += 1;
    }

    assert(cursor > site.index);

    return @min(cursor, site.arguments.end);
}

pub fn declared_before(context: *const Context, site: Site) ?u32 {
    assert(context.front.language == .rust);
    assert(site.arguments.start <= site.index);

    const tokens = context.tokens;
    const name = context.text(tokens[site.index]);
    const floor = @max(site.arguments.start, site.index -| lookback_token_count_max);
    var cursor = site.index;
    var pattern: u32 = std.math.maxInt(u32);

    while (cursor > floor) {
        cursor -= 1;

        const token = tokens[cursor];

        if (token.closes_a_group_or_block()) {
            if (cursor > pattern) continue;

            const open = context.pairs.open_of(cursor) orelse return null;

            if (closes_a_pattern(context, cursor)) {
                pattern = open;
            } else {
                cursor = open;
            }

            continue;
        }

        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;
        if (binds_a_variable(context, cursor)) return cursor;
    }

    return null;
}

fn closes_a_pattern(context: *const Context, close: u32) bool {
    const tokens = context.tokens;

    assert(close < tokens.len);
    assert(tokens[close].closes_a_group_or_block());

    if (close + 1 >= tokens.len) return false;

    const next = tokens[close + 1];
    const text = context.text(next);
    if (next.kind == .block_start) return true;
    if (next.is_punctuation(.assign)) return true;
    if (next.is_punctuation(.colon)) return next.length == 1;
    if (next.is_keyword(.branch)) return true;
    if (std.mem.eql(u8, text, arrow)) return true;
    if (std.mem.eql(u8, text, bar)) return true;
    if (std.mem.eql(u8, text, return_arrow)) return true;
    return std.mem.eql(u8, text, membership_word);
}

fn binds_a_variable(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(index < tokens.len);
    assert(tokens[index].kind == .identifier);

    if (index < 2) return false;
    if (tokens[index - 1].is_keyword(.declare)) return true;
    if (tokens[index - 1].is_keyword(.lambda)) return true;
    if (!tokens[index - 1].is_keyword(.mutable)) return false;

    const before = tokens[index - 2];
    if (before.opens_a_group_or_block()) return true;

    return switch (before.kind) {
        .keyword => |keyword| switch (keyword) {
            .declare, .lambda, .loop => true,
            else => false,
        },
        .punctuation => |punctuation| switch (punctuation) {
            .colon => before.length == 1,
            .comma => true,
            else => false,
        },
        else => false,
    };
}

fn builds_a_rust_value(
    context: *const Context,
    options: struct { declared: u32, limit: u32 },
) bool {
    const tokens = context.tokens;

    assert(options.declared < options.limit);
    assert(options.limit <= tokens.len);

    if (options.declared < 2) return false;
    if (!tokens[options.declared - 1].is_keyword(.mutable)) return false;
    if (!tokens[options.declared - 2].is_keyword(.declare)) return false;

    var builds = false;

    for (options.declared + 1..options.limit) |index| {
        const token = tokens[index];
        const before = tokens[index - 1];
        const leads = before.is_punctuation(.assign) or before.is_punctuation(.colon);
        if (token.is_punctuation(.semicolon)) return builds;
        if (token.opens_a_group_or_block()) builds = true;

        if (token.kind == .identifier) {
            if (std.mem.endsWith(u8, context.text(token), mutable_borrow_suffix)) return false;
        }

        if (!leads) continue;
        if (token.is_punctuation(.ampersand)) return false;
        if (token.is_punctuation(.ampersand_double)) return false;

        if (token.is_punctuation(.star)) {
            if (before.is_punctuation(.colon)) return false;

            builds = true;
        }
    }

    return builds;
}

fn expect_statements(
    language: Language,
    source: []const u8,
    expected: []const []const u8,
) !void {
    assert(language.lexes());
    assert(source.len > 0);
    assert(expected.len > 0);

    var findings = try testing.analyze(assert_side_effects, language, source);
    defer findings.deinit();

    if (findings.count() != expected.len) findings.print();

    try std.testing.expectEqual(expected.len, findings.count());

    for (expected, 0..) |text, index| {
        const span = findings.span(@intCast(index));

        try std.testing.expectEqualStrings(text, source[span.offset..span.end()]);
    }
}

test "a zig write to a variable the assertion's block declares stays inside" {
    const source = "fn f(items: []const u32, pair: [2]u32) void {\n" ++
        "    assert(blk: { var sum: u32 = 0; for (items) |x| sum += x; " ++
        "break :blk sum < 100; });\n" ++
        "    assert(blk: { var i: usize = 0; while (i < items.len) : (i += 1) { " ++
        "if (items[i] == 0) break :blk false; } break :blk true; });\n" ++
        "    assert(blk: { var low, var high = pair; " ++
        "if (low > high) low, high = .{ high, low }; break :blk low <= high; });\n}\n";

    try testing.expect_quiet(assert_side_effects, .zig, source);
}

test "a zig write into a value the assertion's block owns stays inside" {
    const source = "fn f(items: []const u8, node: *const Node) void {\n" ++
        "    assert(blk: { var seen: [256]bool = undefined; @memset(&seen, false); " ++
        "for (items) |item| seen[item] = true; break :blk seen[0]; });\n" ++
        "    assert(blk: { var words = std.mem.tokenizeScalar(u8, items, ' '); " ++
        "var count: u32 = 0; while (words.next()) |_| count += 1; break :blk count == 2; });\n" ++
        "    assert(blk: { var copy = node.*; copy.count = 7; break :blk copy.count == 7; });\n" ++
        "    assert(blk: { var pair = [_]u8{ 1, 2 }; pair[0] = 3; @memset(pair[1..], 0); " ++
        "break :blk pair[0] == 3; });\n" ++
        "    assert(blk: { var held: ?u8 = 1; held.? = 2; break :blk held.? == 2; });\n}\n";

    try testing.expect_quiet(assert_side_effects, .zig, source);
}

test "a zig write that leaves the assertion is anchored on its statement" {
    const source = "var g: u32 = 0;\n\n" ++
        "fn f(items: []u32, node: *Node, pair: [2]u32) void {\n" ++
        "    assert(blk: {\n        g += 1;\n        break :blk true;\n    });\n" ++
        "    assert(blk: { const q = &g; q.* = 4; break :blk true; });\n" ++
        "    assert(blk: { var rest = items[1..]; rest[0] = 9; rest = rest[1..]; " ++
        "break :blk true; });\n" ++
        "    assert(blk: { const held = node; held.count = 5; break :blk true; });\n" ++
        "    assert(blk: { var copy = node.*; copy.link.?.count = 6; copy.count = 1; " ++
        "break :blk true; });\n" ++
        "    assert(blk: { var low: u32 = 0; low, g = pair; break :blk low < 100; });\n" ++
        "    assert(blk: { var rest: []u32 = items; @memset(rest, 0); rest = rest[1..]; " ++
        "break :blk true; });\n}\n";

    try expect_statements(.zig, source, &.{
        "g += 1",
        "q.* = 4",
        "rest[0] = 9",
        "held.count = 5",
        "copy.link.?.count = 6",
        "low, g = pair",
        "@memset(rest, 0)",
    });
}

test "a zig write through a local whose type names a pointer leaves the assertion" {
    const source = "const Handle = ?*Node;\n\nfn f(node: *Node) void {\n" ++
        "    assert(blk: { var held: Handle = node; held.?.count = 7; held = null; " ++
        "break :blk true; });\n" ++
        "    assert(blk: { var held: Handle = node; @memset(held, 7); break :blk true; });\n" ++
        "    assert(blk: { var held: Node = node.*; held.count = 7; break :blk true; });\n}\n";

    try expect_statements(.zig, source, &.{ "held.?.count = 7", "@memset(held, 7)" });
}

const zig_opening_test = "const std = @import(\"std\");\nconst assert = std.debug.assert;\n\n" ++
    "const Node = struct { count: u32 = 0, link: ?*Node = null };\n" ++
    "const State = union(enum) { a: u32, b };\n\n" ++
    "fn rest_of(items: []u32) []u32 {\n    return items[1..];\n}\n\n" ++
    "fn pair_of(count: u32) [2]u32 {\n    return .{ count, count };\n}\n\n" ++
    "fn node_at(node: *Node) *Node {\n    return node;\n}\n\n" ++
    "fn check(items: []u32, copied: Node, node: *Node) void {\n    assert(blk: {\n        ";

const zig_closing_test = "\n\n        break :blk items.len > copied.count + node.count;\n" ++
    "    });\n}\n";

const zig_inside_test = [_][]const u8{
    "var words: [4]u32 = undefined; for (&words, 0..) |*word, at| word.* = @intCast(at);",
    "var words = [_]u32{ 1, 2 }; const last = &words[1]; last.* += 1;",
    "var held: ?Node = copied; if (held) |*inner| inner.count = 7;",
    "var held: ?Node = copied; while (held) |*inner| : (held = null) inner.count = 7;",
    "var state: State = .{ .a = 1 }; switch (state) { .a => |*at| at.* = 2, .b => {} }",
    "var copy = copied; copy.count = 7;",
    "var words: [2]u32 = undefined; const held = &words; @memset(held, 7);",
    "var pair = pair_of(1); pair[0] = 2;",
};

const zig_outside_test = [_]struct { body: []const u8, statement: []const u8 }{
    .{ .body = "for (items) |*item| item.* = 9;", .statement = "item.* = 9" },
    .{ .body = "const slot = &node.count; slot.* = 1;", .statement = "slot.* = 1" },
    .{
        .body = "var copy = node.*; const link = &copy.link.?.count; link.* = 9;",
        .statement = "link.* = 9",
    },
    .{
        .body = "var copy = node; copy.count = 1; copy = copy.link.?;",
        .statement = "copy.count = 1",
    },
    .{
        .body = "var rest = rest_of(items); rest[0] = 9; rest = rest[1..];",
        .statement = "rest[0] = 9",
    },
    .{
        .body = "var rest = std.mem.absorbSentinel(items); rest[0] = 9; rest = rest[1..];",
        .statement = "rest[0] = 9",
    },
    .{
        .body = "var rest = rest_of(items); @memset(rest, 9); rest = rest[1..];",
        .statement = "@memset(rest, 9)",
    },
    .{
        .body = "var held = node_at(node); held.count = 1; held = held.link.?;",
        .statement = "held.count = 1",
    },
};

test "a zig write is followed through a pointer, a copy and a returned value" {
    inline for (zig_inside_test) |body| {
        const source = zig_opening_test ++ body ++ zig_closing_test;

        testing.expect_quiet(assert_side_effects, .zig, source) catch |err| {
            std.debug.print("{s}\n", .{body});

            return err;
        };
    }

    inline for (zig_outside_test) |sample| {
        const source = zig_opening_test ++ sample.body ++ zig_closing_test;

        expect_statements(.zig, source, &.{sample.statement}) catch |err| {
            std.debug.print("{s}\n", .{sample.body});

            return err;
        };
    }
}

test "a zig discard, field default or double negation writes nothing" {
    const source = "fn f(x: i32) !void {\n" ++
        "    assert(blk: { _ = x; break :blk true; });\n" ++
        "    assert(@sizeOf(struct { a: u32 = 1, b: u32 = 2 }) == 8);\n" ++
        "    assert(@backingInt(enum(u8) { a = 1 }.a) == 1);\n" ++
        "    assert((struct { a: u32 }{ .a = 1 }).a == 1);\n" ++
        "    assert(--x == x);\n" ++
        "    try std.testing.expect(std.sort.isSorted(u8, items, {}, (struct {\n" ++
        "        fn less(context: void, a: u8, b: u8) bool {\n            _ = context;\n" ++
        "            return a < b;\n        }\n    }).less));\n}\n";

    try testing.expect_quiet(assert_side_effects, .zig, source);
}

test "a rust write to a variable the assertion's block declares stays inside" {
    const source = "fn f(items: &[u32], pair: (u32, u32), ready: bool) {\n" ++
        "    assert!({ let mut sum = 0; for x in items { sum += x; } sum < 100 });\n" ++
        "    assert!(items.iter().fold(0, |mut sum, x| { sum += x; sum }) < 100);\n" ++
        "    assert!({ let held; if ready { held = 1; } else { held = 2; } held < 3 });\n" ++
        "    assert!({ let (mut low, high) = pair; low += 1; low <= high });\n" ++
        "    assert!({ let (mut a, mut b) = pair; (a, b) = (b, a); a < b });\n" ++
        "    assert!(match pair.0.checked_add(1) { Some(mut held) if held > 1 => { held -= 1; " ++
        "held > 0 } _ => true });\n" ++
        "    debug_assert!({ let mut next = head; let mut contains = false; " ++
        "while let Some(idx) = next { if idx == 1 { contains = true; } " ++
        "next = store[idx].next; } contains });\n}\n";

    try testing.expect_quiet(assert_side_effects, .rust, source);
}

test "a rust write into a value the assertion's block owns stays inside" {
    const source = "fn f(items: &[u8], line: &str, node: &Node) {\n" ++
        "    assert!({ let mut seen = [false; 256]; items.iter().all(|&item| { " ++
        "let fresh = !seen[item as usize]; seen[item as usize] = true; fresh }) });\n" ++
        "    assert!({ let mut words = line.split(' '); let mut count = 0; " ++
        "while let Some(_) = words.next() { count += 1; } count == 2 });\n" ++
        "    assert!({ let mut copy = *node; copy.count = 7; copy.count == 7 });\n" ++
        "    assert!({ let mut held = Vec::new(); held.push(1); held.len() == 1 });\n}\n";

    try testing.expect_quiet(assert_side_effects, .rust, source);
}

test "a rust write that leaves the assertion is anchored on its statement" {
    const source = "fn f(total: &mut u32, node: &mut Node, cell: &RefCell<Node>) {\n" ++
        "    assert!({\n        *total += 1;\n        true\n    });\n" ++
        "    assert!({ node.count = 4; true });\n" ++
        "    assert!({ let held = &mut *node; held.count = 5; true });\n" ++
        "    assert!({ let mut held = cell.borrow_mut(); held.count = 6; true });\n" ++
        "    assert!({ let mut held = cell.borrow_mut(); held.push(1); true });\n" ++
        "    assert!({ { let mut total = 1; total += 1; total == 2 }; *total = 9; true });\n" ++
        "    assert!({ { let mut sum = 1; sum += 1; }; sum = f(&[1, 2]); true });\n" ++
        "    assert!(match held { Some(_) => count = 1, None => {} } == ());\n" ++
        "    assert!({ let a = b = 2; true });\n" ++
        "    assert!({ static mut TOTAL: u32 = 0; TOTAL += 1; TOTAL == 1 });\n" ++
        "    assert!({ self.items[0].count = if held { 1 } else { 2 }; true });\n}\n";

    try expect_statements(.rust, source, &.{
        "*total += 1",
        "node.count = 4",
        "held.count = 5",
        "held.count = 6",
        "held.push(1)",
        "*total = 9",
        "sum = f(&[1, 2])",
        "count = 1",
        "b = 2",
        "TOTAL += 1",
        "self.items[0].count = if held { 1 } else { 2 }",
    });
}

test "a rust discard, attribute, associated type or double negation writes nothing" {
    const source = "fn f(x: i32, y: i32, node: &Node) {\n" ++
        "    assert!({ _ = y; true });\n" ++
        "    assert!({ let _ = y; true });\n" ++
        "    assert!(matches!(node, Node { #[cfg(all(unix, not(feature = \"wide\")))] count: 2, " ++
        ".. }));\n" ++
        "    assert!({ let held: Box<dyn Iterator<Item = u32>> = Box::new(items()); " ++
        "held.count() == 2 });\n" ++
        "    assert!(held::<dyn Walk<u32, Item = u32>>());\n" ++
        "    assert!({ type Held = u32; const COUNT: Held = 2; COUNT == 2 });\n" ++
        "    assert!(- -x == 1);\n    assert!(x --y > 0);\n}\n";

    try testing.expect_quiet(assert_side_effects, .rust, source);
}

test "a rust key of a nested macro's own syntax is no write" {
    const keys = "fn f() {\n    assert_eq!(render(toml::toml! {\n        [gcloud]\n" ++
        "        format = \"$active\"\n        style = \"bold\"\n        count = 2\n" ++
        "        ready = true\n    }), None);\n}\n";

    const statements = "fn f(mut count: u32) {\n" ++
        "    assert!(block! { let held = 1; count = held; true });\n" ++
        "    assert!(block! { if count == 1 { } count = 5; true });\n}\n";

    try testing.expect_quiet(assert_side_effects, .rust, keys);
    try expect_statements(.rust, statements, &.{ "count = held", "count = 5" });
}

test "a javascript write to a value the assertion's function makes stays inside" {
    const source = "function f(items) {\n" ++
        "    assert((() => { let sum = 0; for (const x of items) sum += x; " ++
        "for (let i = 0; i < 2; i++) sum -= i; return sum < 100; })());\n" ++
        "    assert((() => { const seen = {}; const order = []; for (const item of items) { " ++
        "if (seen[item]) return false; seen[item] = true; order.push(item); } " ++
        "return true; })());\n" ++
        "    assert((() => { const seen = new Set(); seen.add(1); return seen.size; })());\n" ++
        "    assert((() => { let a = 1, b = 2, rest; [a, b] = [b, a]; [a, ...rest] = items; " ++
        "({ a, c: b } = items); ++a; return a; })());\n" ++
        "    assert(items.reduce((sum, x) => { sum += x; return sum; }, 0) > 0);\n}\n";

    try testing.expect_quiet(assert_side_effects, .javascript, source);
    try testing.expect_quiet(assert_side_effects, .typescript, source);
}

test "a javascript default writes nothing" {
    const source = "function f(items) {\n    assert(items.every((a, b = 2) => a < b));\n" ++
        "    assert((() => { const { a = 1 } = items; return a; })());\n" ++
        "    assert((() => { const [a = 1] = items; return a; })());\n" ++
        "    assert(new (class { count = 1; })().count);\n}\n";

    try testing.expect_quiet(assert_side_effects, .javascript, source);
}

test "a javascript write that leaves the assertion is anchored on its expression" {
    const source = "let total = 0;\n\nfunction f(item, items) {\n" ++
        "    assert((() => {\n        total += 1;\n        return true;\n    })());\n" ++
        "    assert(++item.hit > 0);\n" ++
        "    assert((() => { const held = item; held.hit = 5; return true; })());\n" ++
        "    assert(items.every((held) => { held.hit = 7; return true; }));\n" ++
        "    assert((() => { let a; [a, total] = items; return a; })());\n" ++
        "    assert((() => { let a; [a, item.hit] = items; return a; })());\n" ++
        "    assert.equal(total = 3, 3);\n}\n";

    try expect_statements(.javascript, source, &.{
        "total += 1",
        "++item.hit",
        "held.hit = 5",
        "held.hit = 7",
        "[a, total] = items",
        "[a, item.hit] = items",
        "total = 3",
    });
}

test "a go write to a value the assertion's function makes stays inside" {
    const source = "package p\n\nfunc f(items []int, held *node) {\n" ++
        "\tassert(func() bool { sum := 0; for _, x := range items { sum += x }; sum++; " ++
        "return sum < 100 }())\n" ++
        "\tassert(func() bool { seen := map[int]bool{}; order := make([]int, 4); " ++
        "for i, item := range items { seen[item] = true; order[i] = item }; return true }())\n" ++
        "\tassert(func() bool { var seen [4]bool; seen[1] = true; return seen[1] }())\n" ++
        "\tassert(func() bool { var a, b int = 1, 2; a, b = b, a; _ = b; return a == 2 }())\n" ++
        "\tassert(func() bool { copied := *held; copied.count = 1; fresh := &node{}; " ++
        "fresh.count = 2; return copied.count < fresh.count }())\n" ++
        "\tassert(func(in <-chan int, out chan<- int) bool { return in != nil }(nil, nil))\n}\n";

    try testing.expect_quiet(assert_side_effects, .go, source);
}

test "a go write that leaves the assertion is anchored on its statement" {
    const source = "package p\n\nvar total int\n\n" ++
        "func f(items []int, held *node, done chan int) {\n" ++
        "\tassert(func() bool {\n\t\ttotal++\n\t\treturn true\n\t}())\n" ++
        "\tassert(func() bool { same := held; same.count = 5; return true }())\n" ++
        "\tassert(func() bool { a := 1; a, total = 2, 8; return a == 2 }())\n" ++
        "\tassert(func() bool { for total = range items { }; return true }())\n" ++
        "\tassert(func() bool { rest := items[1:]; rest[0] = 9; return true }())\n" ++
        "\tassert(1 < <-done)\n" ++
        "\tassert(func() bool { done <- 1; return true }())\n}\n";

    try expect_statements(.go, source, &.{
        "total++",
        "same.count = 5",
        "a, total = 2, 8",
        "total",
        "rest[0] = 9",
        "<-done",
        "done <- 1",
    });
}

test "an odin write is judged by the variable it reaches" {
    const inside = "package p\n\nf :: proc(items: []int) {\n" ++
        "\tassert(proc(items: []int) -> bool {\n\t\tsum := 0\n\t\tstep: int = 1\n" ++
        "\t\tfor x in items { sum += x }\n\t\tsum += step\n\t\treturn sum < 100\n\t}(items))\n" ++
        "\tassert(proc() -> bool {\n\t\tseen := [4]bool{}\n\t\tseen[1] = true\n" ++
        "\t\theld := Node{count = 1}\n\t\theld.count = 2\n\t\t_ = held\n" ++
        "\t\treturn seen[1]\n\t}())\n}\n";

    const outside = "package p\n\ntotal: int\n\nf :: proc(held: ^Node) {\n" ++
        "\tassert(proc() -> bool {\n\t\ttotal += 1\n\t\treturn true\n\t}())\n" ++
        "\tassert(proc(held: ^Node) -> bool {\n\t\theld^.count = 5\n" ++
        "\t\treturn true\n\t}(held))\n}\n";

    try testing.expect_quiet(assert_side_effects, .odin, inside);
    try expect_statements(.odin, outside, &.{ "total += 1", "held^.count = 5" });
}

test "a python walrus is anchored on its binding unless a lambda holds it" {
    const inside = "def f(items, x):\n    assert (lambda: (count := len(items)))() > 0\n" ++
        "    assert (lambda: [last := item for item in items])()\n" ++
        "    assert --x == x\n    assert x --1 > 0\n    assert ++x\n";

    const outside = "def f(items):\n    assert (\n        (count := len(items)) > 0\n    )\n" ++
        "    assert [last := item for item in items]\n" ++
        "    assert f\"{(count := len(items))}\"\n";

    try testing.expect_quiet(assert_side_effects, .python, inside);
    try expect_statements(.python, outside, &.{
        "count := len(items)",
        "last := item",
        "count := len(items)",
    });
}

test "an await inside an assertion is anchored on the awaited expression" {
    const javascript = "async function f(task, g) {\n    assert(\n" ++
        "        (await task(1)) === 2,\n        \"two\",\n    );\n}\n";

    const python = "async def f(self, task):\n    self.assertEqual(1, (await task(1)) + 2)\n";

    const rust = "async fn f(rx: Receiver) {\n    assert_eq!(\n        1,\n" ++
        "        rx.recv(2).await.unwrap()\n    );\n}\n";

    try expect_statements(.javascript, javascript, &.{"await task(1)"});
    try expect_statements(.python, python, &.{"await task(1)"});
    try expect_statements(.rust, rust, &.{"rx.recv(2).await"});
}
