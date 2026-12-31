const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const effects = @import("effects.zig");
const rust_chains = @import("rust_chains.zig");
const rust_paths = @import("../rust_paths.zig");
const rust_types = @import("../rust_types.zig");
const scan = scylla.scan;
const writes = @import("writes.zig");
const Arguments = @import("rust_arguments.zig");
const Binding = scylla.Front.Bindings.Binding;
const Body = effects.Body;
const Called = rust_chains.Called;
const Context = @import("../context.zig");
const Effect = FunctionEffects.Effect;
const Function = scylla.Calls.Function;
const FunctionEffects = @import("../function_effects.zig");
const Origin = FunctionEffects.Origin;
const Place = rust_chains.Place;
const RustResolver = @import("../rust_resolver.zig");
const RustView = scylla.rust.View;
const Site = writes.Site;
const Span = scylla.Span;
const TokenRange = Context.TokenRange;
const Use = rust_chains.Use;
const View = scylla.View;

pub const Passing = enum {
    borrowed,
    exclusive,
    held,
    owned,
};

pub const Step = union(enum) {
    origin: Origin,
    place: Place,
    unknown,
};

const Holder = struct {
    direct: bool,
    mutable: bool,
    view: RustView,
};

const Written = struct {
    declared: u32,
    until: u32,
};

const alias_count_max: u32 = 8;
const constructor_prefixes = [_][]const u8{ "from_", "new_", "with_" };
const constructors = [_][]const u8{ "builder", "default", "from", "new", "open" };
const function_count_max: u32 = 64;
const lifetime_elided = "_";
const lifetime_mark = "'";
const outside: Step = .{ .origin = .outside };
const own: Step = .{ .origin = .own };
const path_token_count_max: u32 = 32;
const pattern_depth_max: u32 = 16;
const receiver_word = "self";
const returned_token_count_max: u32 = 32;
const self_word = "Self";
const sharing_name = "clone";
const sharing_types = [_][]const u8{ "Arc", "Rc" };

pub fn function_called_at(context: *const Context, name: u32) ?*const Function {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(name < tokens.len);

    const spelled = context.text(tokens[name]);

    if (context.significant_before(name)) |before| {
        if (rust_chains.is_dot(context, before)) return null;

        if (context.is_path_separator(tokens[before])) {
            const held = type_before(context, before) orelse return null;
            const method = context.tables.method_of(&.{ .held = held, .name = spelled });

            return method orelse function_at_a_path(context, name);
        }
    }

    const found = rust_types.binding_named(context, tokens[name].span()) orelse {
        return function_alone(context, spelled);
    };

    const binding = context.front.bindings().at(found);

    return switch (binding.class) {
        .function => rust_types.function_bound(context, &binding),
        .import => function_at_a_path(context, name),
        else => null,
    };
}

pub fn hands_on(context: *const Context, function: View.Function, ordinal: u32) bool {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(function.view.index() < context.front.node_count());
    assert(ordinal < Effect.parameter_count_max);

    const returned = function.returns() orelse return false;
    const parameter = parameter_at(function, ordinal) orelse return false;
    const lifetime = lifetime_of(context, &parameter);
    const is_elided = ordinal == 0 or function.receiver() == null;
    const first = returned.token_start();
    const until = @min(returned.token_end(), first + returned_token_count_max);

    for (first..until) |position| {
        if (is_elided) {
            if (hides_a_lifetime(context, @intCast(position))) return true;
        }

        const is_reference = tokens[position].is_punctuation(.ampersand);
        const is_lifetime = std.mem.eql(u8, context.text(tokens[position]), lifetime_mark);
        const is_marked = is_reference or is_lifetime;
        if (!is_marked) continue;

        const last = position + @intFromBool(is_lifetime);
        if (last + 1 >= tokens.len) return false;

        const name = if (is_lifetime) context.text(tokens[last]) else lifetime_elided;

        const is_borrowed = if (std.mem.eql(u8, name, lifetime_elided))
            is_elided
        else if (lifetime) |named|
            std.mem.eql(u8, name, named)
        else
            false;

        if (!is_borrowed) continue;
        if (tokens[last + 1].is_keyword(.mutable)) return true;
        if (is_reference) continue;
        if (!tokens[position - 1].is_punctuation(.ampersand)) return true;
    }

    return false;
}

pub fn origin_of(body: *const Body, place: *const Place) Origin {
    const context = body.context;

    assert(context.front.language == .rust);
    assert(place.last < context.tokens.len);

    var aliased = false;
    var current = place.*;

    for (0..alias_count_max) |_| {
        const step = switch (rust_chains.root_of(context, &current)) {
            .called => |called| step_from_a_call(context, &called, current.use),
            .fresh => return .own,
            .named => |name| step_from_a_name(body, name, current.use),
        };

        switch (step) {
            .origin => |origin| return origin,
            .place => |next| {
                aliased = true;
                current = next;
            },
            .unknown => {
                if (aliased) return .own;

                return switch (current.use) {
                    .advanced, .lent => .own,
                    .assigned, .interior, .listed => .outside,
                };
            },
        }
    }

    return .own;
}

pub fn owner_of(context: *const Context, name: u32) ?[]const u8 {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(name < tokens.len);

    const before = context.significant_before(name) orelse return null;
    if (!context.is_path_separator(tokens[before])) return null;

    const owner = path_owner(context, before) orelse return null;

    return context.text(tokens[owner]);
}

pub fn parameter_at(function: View.Function, ordinal: u32) ?View.Parameter {
    assert(function.view == .rust);

    var parameters = function.parameters();

    for (0..parameters.remaining) |position| {
        const parameter = parameters.next() orelse return null;

        assert(position <= ordinal);

        if (position == ordinal) return parameter;
    }

    return null;
}

pub fn passing_of(context: *const Context, parameter: *const View.Parameter) Passing {
    assert(context.front.language == .rust);
    assert(parameter.span.end() <= context.source.len);

    const receives = is_a_receiver(context, parameter);
    const span = if (receives) parameter.span else parameter.type_span orelse return .owned;
    if (borrows_mutably(context, span)) return .exclusive;

    const tokens = context.tokens_in(span);
    if (tokens.len == 0) return .owned;

    if (receives) {
        if (tokens[0].is_keyword(.mutable)) return .owned;

        for (tokens) |token| {
            if (token.is_punctuation(.ampersand)) return .borrowed;
        }

        return .held;
    }

    if (tokens[0].is_punctuation(.ampersand)) return .borrowed;
    if (tokens[0].is_punctuation(.ampersand_double)) return .borrowed;
    if (tokens[0].is_punctuation(.star)) return .borrowed;
    return .owned;
}

pub fn place_in(context: *const Context, argument: TokenRange, use: Use) Place {
    assert(argument.start < argument.end);
    assert(argument.end <= context.tokens.len);

    const last = context.significant_before(argument.end) orelse argument.start;

    return .{ .last = @max(last, argument.start), .use = use };
}

pub fn step_from_a_call(context: *const Context, called: *const Called, use: Use) Step {
    const tokens = context.tokens;

    assert(called.name < called.open);
    assert(tokens[called.open].is_punctuation(.paren_open));

    const arguments = Arguments.at(context, called.open) orelse return .unknown;

    if (arguments.borrowed()) |argument| {
        return .{ .place = place_in(context, argument, use) };
    }

    if (function_called_at(context, called.name)) |function| {
        const view = context.view(function.node).as_function() orelse return .unknown;
        if (!rust_chains.lends(context, view)) return own;

        const lender = arguments.nth(0) orelse return outside;

        return .{ .place = place_in(context, lender, use) };
    }

    if (shares_its_argument(context, called.name)) {
        const shared = arguments.nth(0) orelse return .unknown;

        return .{ .place = place_in(context, shared, use) };
    }

    if (builds_a_value(context.text(tokens[called.name]))) return own;
    return .unknown;
}

pub fn step_from_the_assertion(context: *const Context, site: Site, name: u32) Step {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(name < tokens.len);
    assert(site.index < tokens.len);

    if (tokens[name].kind != .identifier) return outside;
    if (step_from_a_path(context, name)) |step| return step;

    if (name > site.arguments.start) {
        const held: Site = .{ .arguments = site.arguments, .index = name };

        if (writes.declared_before(context, held)) |declared| {
            return step_from_a_declaration(context, &.{ .declared = declared, .until = name });
        }
    }

    const found = rust_types.binding_named(context, tokens[name].span()) orelse return outside;
    const binding = context.front.bindings().at(found);

    return switch (binding.class) {
        .constant => if (is_static(context, &binding)) outside else own,
        .field, .function, .method, .type, .variant => own,
        .import, .local, .other, .parameter => outside,
    };
}

pub fn type_before(context: *const Context, separator: u32) ?[]const u8 {
    assert(separator < context.tokens.len);
    assert(context.is_path_separator(context.tokens[separator]));

    const owner = path_owner(context, separator) orelse return null;
    const text = context.text(context.tokens[owner]);
    if (!std.mem.eql(u8, text, self_word)) return text;

    return switch (rust_types.implementer_at(context, context.tokens[separator].offset)) {
        .foreign, .unknown => null,
        .named => |held| held,
    };
}

fn alias_of(context: *const Context, value: RustView, use: Use) Step {
    assert(context.front.language == .rust);
    assert(value.node < context.front.node_count());

    var current = value;

    for (0..pattern_depth_max) |_| {
        switch (current.kind()) {
            .block => current = current.children().last() orelse return own,
            .expr_block,
            .expr_group,
            .expr_paren,
            .expr_unsafe,
            => current = current.child_first() orelse return own,
            .expr_path, .expr_raw_addr, .expr_reference => {
                return .{ .place = .{ .last = current.token_end() - 1, .use = use } };
            },
            else => return own,
        }
    }

    return own;
}

fn borrows_mutably(context: *const Context, span: Span) bool {
    assert(context.front.language == .rust);
    assert(span.end() <= context.source.len);

    const first = context.lexer_index_from(span.offset);
    var cursor = first;

    for (0..context.tokens.len) |_| {
        if (cursor >= context.tokens.len) return false;

        const token = context.tokens[cursor];
        if (token.offset >= span.end()) return false;

        if (cursor > first) {
            const before = context.tokens[cursor - 1];

            if (token.is_keyword(.mutable)) {
                if (before.is_punctuation(.ampersand)) return true;
                if (before.is_punctuation(.ampersand_double)) return true;
                if (before.is_punctuation(.star)) return true;
                if (before.kind == .identifier) return true;
                if (std.mem.startsWith(u8, context.text(before), "'")) return true;
            }

            if (token.is_punctuation(.paren_open)) {
                const calls = before.kind == .identifier or before.is_keyword(.function);
                if (calls) cursor = context.pairs.partner_of(cursor) orelse return false;
            }
        }

        cursor += 1;
    }

    return false;
}

fn builds_a_value(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    if (std.ascii.isUpper(name[0])) return true;
    if (scan.word_in(&constructors, name)) return true;

    for (constructor_prefixes) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return true;
    }

    return false;
}

fn function_alone(context: *const Context, name: []const u8) ?*const Function {
    assert(context.front.language == .rust);
    assert(name.len > 0);

    const bindings = context.front.bindings();
    var candidates = context.names().bindings_named(name);
    var found: ?*const Function = null;

    for (0..function_count_max) |_| {
        const index = candidates.next() orelse return found;
        const binding = bindings.at(index);
        if (binding.class != .function) continue;
        if (!std.mem.eql(u8, context.span_text(binding.name), name)) continue;
        if (found != null) return null;

        found = rust_types.function_bound(context, &binding) orelse return null;
    }

    return null;
}

fn function_at_a_path(context: *const Context, name: u32) ?*const Function {
    assert(context.front.language == .rust);
    assert(name < context.tokens.len);

    const end = name + 1;
    const start = rust_paths.path_start(context, .{ .first = 0, .open = end }) orelse return null;
    const resolver: RustResolver = .{ .context = context };
    var paths = resolver.paths_in(&.{ .end = end, .first = start });
    var path = paths.next() orelse return null;
    if (paths.cursor != end) return null;

    path.space = .value;

    return switch (resolver.resolve(&path)) {
        .declared, .foreign, .items, .module => null,
        .member => |member| context.tables.method_of(&.{
            .held = resolver.name_of(member.binding),
            .name = member.name,
        }),
        .value => |found| found: {
            const binding = context.front.bindings().at(found);

            break :found rust_types.function_bound(context, &binding);
        },
    };
}

fn hides_a_lifetime(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(index < tokens.len);

    if (tokens[index].kind != .identifier) return false;
    if (takes_a_lifetime(context, index)) return false;

    const found = rust_types.binding_named(context, tokens[index].span()) orelse return false;
    const binding = context.front.bindings().at(found);
    if (binding.class != .type) return false;
    return takes_a_lifetime(context, context.lexer_index_from(binding.name.offset));
}

fn holder_of(context: *const Context, binding: *const Binding) ?Holder {
    assert(context.front.language == .rust);
    assert(binding.name.end() <= context.source.len);

    if (binding.node >= context.front.node_count()) return null;

    var current = context.view(binding.node).rust;
    var direct = true;
    var mutable = false;

    for (0..pattern_depth_max) |_| {
        const inner = current;

        current = inner.parent() orelse return null;

        assert(current.node < inner.node);

        const source = switch (current.kind()) {
            .arm => matched: {
                direct = false;

                const above = current.parent() orelse return null;

                break :matched above.child_first() orelse return null;
            },
            .expr_closure => current,
            .expr_for_loop, .expr_let, .local => sibling_after(inner) orelse return null,
            .pat_ident => {
                if (!current.holds(.ref_keyword)) mutable = current.holds(.mut_keyword);

                continue;
            },
            .pat_paren, .pat_type => continue,
            else => {
                direct = false;

                continue;
            },
        };

        return .{
            .direct = direct and current.kind() == .local,
            .mutable = mutable,
            .view = source,
        };
    }

    return null;
}

fn is_a_capitalized_name(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    if (!std.ascii.isUpper(name[0])) return false;

    for (name[1..]) |character| {
        if (std.ascii.isLower(character)) return true;
    }

    return false;
}

fn is_a_receiver(context: *const Context, parameter: *const View.Parameter) bool {
    assert(context.front.language == .rust);
    assert(parameter.span.end() <= context.source.len);

    const name = parameter.name orelse return false;

    return std.mem.eql(u8, context.front_text(name), receiver_word);
}

fn is_declared_in_a_macro(context: *const Context, index: u32) bool {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(index < tokens.len);

    if (tokens[index].kind != .identifier) return false;

    const macro = rust_types.macro_around(context, index) orelse return false;
    const close = context.pairs.partner_of(macro + 2) orelse return false;
    const range: TokenRange = .{ .end = close + 1, .start = macro };

    assert(index < range.end);

    return writes.is_local(context, .{ .arguments = range, .index = index });
}

fn is_static(context: *const Context, binding: *const Binding) bool {
    assert(context.front.language == .rust);
    assert(binding.class == .constant);

    if (binding.node >= context.front.node_count()) return true;

    const declared = context.view(binding.node).rust.parent() orelse return true;

    return switch (declared.kind()) {
        .foreign_item_static, .item_static => true,
        else => false,
    };
}

fn lifetime_of(context: *const Context, parameter: *const View.Parameter) ?[]const u8 {
    const tokens = context.tokens_in(parameter.span);

    assert(context.front.language == .rust);
    assert(parameter.span.end() <= context.source.len);

    const reference = for (tokens, 0..) |token, position| {
        if (token.is_punctuation(.ampersand)) break position;
    } else return null;

    if (reference + 2 >= tokens.len) return null;
    if (!std.mem.eql(u8, context.text(tokens[reference + 1]), lifetime_mark)) return null;
    return context.text(tokens[reference + 2]);
}

fn origin_of_a_parameter(body: *const Body, offset: u32) ?Origin {
    const context = body.context;

    assert(context.front.language == .rust);
    assert(offset < context.source.len);

    var parameters = body.function.parameters();

    for (0..parameters.remaining) |ordinal| {
        const parameter = parameters.next() orelse return null;
        if (!parameter.span.contains(offset)) continue;

        return switch (passing_of(context, &parameter)) {
            .borrowed, .exclusive, .held => .from_parameter(@intCast(ordinal)),
            .owned => .own,
        };
    }

    return null;
}

fn origin_of_the_receiver(body: *const Body) Origin {
    const context = body.context;

    assert(context.front.language == .rust);

    const parameter = parameter_at(body.function, 0) orelse return .outside;
    if (!is_a_receiver(context, &parameter)) return .outside;

    assert(parameter.span.end() <= context.source.len);

    return switch (passing_of(context, &parameter)) {
        .borrowed, .exclusive, .held => .{ .parameter = 0 },
        .owned => .own,
    };
}

fn path_owner(context: *const Context, separator: u32) ?u32 {
    assert(separator < context.tokens.len);
    assert(context.is_path_separator(context.tokens[separator]));

    const tokens = context.tokens;
    const last = context.significant_before(separator) orelse return null;
    const open = rust_paths.angle_open(context, last) orelse return last;
    const before = context.significant_before(open) orelse return null;
    if (tokens[before].kind == .identifier) return before;
    if (!context.is_path_separator(tokens[before])) return qualified_owner(context, open);
    return context.significant_before(before);
}

fn qualified_owner(context: *const Context, open: u32) ?u32 {
    assert(context.front.language == .rust);
    assert(open < context.tokens.len);

    var cursor = open;
    var owner: ?u32 = null;

    for (0..path_token_count_max) |_| {
        cursor = context.significant_after(cursor) orelse return owner;

        const token = context.tokens[cursor];

        if (token.kind == .identifier) {
            owner = cursor;
        } else if (context.is_path_separator(token)) {
            assert(cursor > open);
        } else {
            return owner;
        }
    }

    return null;
}

fn shares_its_argument(context: *const Context, name: u32) bool {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(name < tokens.len);

    if (!std.mem.eql(u8, context.text(tokens[name]), sharing_name)) return false;

    const before = context.significant_before(name) orelse return false;
    if (!context.is_path_separator(tokens[before])) return false;

    const owner = path_owner(context, before) orelse return false;

    return scan.word_in(&sharing_types, context.text(tokens[owner]));
}

fn sibling_after(child: RustView) ?RustView {
    const holder = child.parent() orelse return null;

    assert(holder.node < child.node);

    var children = holder.children();
    var found = false;

    for (0..children.remaining) |_| {
        const held = children.next() orelse return null;
        if (found) return held;

        found = held.node == child.node;
    }

    return null;
}

fn step_from_a_closure(closure: RustView) Step {
    assert(closure.kind() == .expr_closure);

    const call = closure.parent() orelse return own;
    if (call.kind() != .expr_method_call) return own;

    const receiver = call.child_first() orelse return own;

    assert(receiver.node > call.node);

    if (receiver.node == closure.node) return own;
    return .{ .place = .{ .last = receiver.token_end() - 1, .use = .interior } };
}

fn step_from_a_declaration(context: *const Context, written: *const Written) Step {
    const tokens = context.tokens;

    assert(written.declared > 0);
    assert(written.declared < written.until);

    const before = tokens[written.declared - 1];
    const mutable = before.is_keyword(.mutable);
    const keyword = if (mutable) tokens[written.declared -| 2] else before;
    if (!keyword.is_keyword(.declare)) return outside;

    var cursor = written.declared + 1;
    var first: ?u32 = null;

    for (written.declared..written.until) |_| {
        if (cursor >= written.until) return outside;

        const token = tokens[cursor];
        if (token.is_punctuation(.semicolon)) break;

        if (first == null) {
            if (token.is_punctuation(.assign)) first = context.significant_after(cursor);
        }

        if (token.opens_a_group_or_block()) {
            cursor = context.pairs.partner_of(cursor) orelse return outside;
        }

        cursor += 1;
    } else return outside;

    const value = first orelse return own;
    if (tokens[value].is_punctuation(.star)) return own;

    const last = context.significant_before(cursor) orelse return outside;
    if (last < value) return own;
    return .{ .place = .{ .last = last, .use = .lent } };
}

fn step_from_a_local(context: *const Context, binding: *const Binding, use: Use) Step {
    assert(context.front.language == .rust);
    assert(binding.class == .local or binding.class == .parameter);

    const holder = holder_of(context, binding) orelse return own;

    if (use == .interior) {
        if (holder.mutable) return own;
        if (holder.view.kind() == .expr_closure) return step_from_a_closure(holder.view);
        return .{ .place = .{ .last = holder.view.token_end() - 1, .use = .interior } };
    }

    if (!holder.direct) return own;
    return alias_of(context, holder.view, use);
}

fn step_from_a_name(body: *const Body, index: u32, use: Use) Step {
    const context = body.context;
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(index < tokens.len);

    if (std.mem.eql(u8, context.text(tokens[index]), receiver_word)) {
        return .{ .origin = origin_of_the_receiver(body) };
    }

    if (step_from_a_path(context, index)) |step| return step;
    if (is_a_capitalized_name(context.text(tokens[index]))) return own;
    if (is_declared_in_a_macro(context, index)) return own;

    const found = rust_types.binding_named(context, tokens[index].span()) orelse return outside;
    const binding = context.front.bindings().at(found);

    return switch (binding.class) {
        .constant => if (is_static(context, &binding)) outside else own,
        .field, .function, .method, .type, .variant => own,
        .import, .other => outside,
        .local => step_from_a_local(context, &binding, use),
        .parameter => if (origin_of_a_parameter(body, binding.name.offset)) |origin|
            .{ .origin = origin }
        else
            step_from_a_local(context, &binding, use),
    };
}

fn step_from_a_path(context: *const Context, name: u32) ?Step {
    assert(context.front.language == .rust);
    assert(name < context.tokens.len);

    const before = context.significant_before(name) orelse return null;
    if (!context.is_path_separator(context.tokens[before])) return null;

    const owner = path_owner(context, before) orelse return outside;
    const typed = std.ascii.isUpper(context.text(context.tokens[owner])[0]);

    return if (typed) own else outside;
}

fn takes_a_lifetime(context: *const Context, name: u32) bool {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(name < tokens.len);

    if (name + 2 >= tokens.len) return false;
    if (!tokens[name + 1].is_punctuation(.less)) return false;
    return std.mem.eql(u8, context.text(tokens[name + 2]), lifetime_mark);
}
