const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const naming = @import("naming.zig");
const scan = scylla.scan;
const stream = scylla.stream;
const support = @import("support.zig");
const Context = @import("context.zig");
const Declaration = @import("declarations.zig").Declaration;
const Frame = @import("frame.zig");
const Function = scylla.View.Function;
const Overrides = @import("overrides.zig");
const Parameter = scylla.View.Parameter;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;
pub const DistanceIndex = @import("shape/declaration_distance_index.zig");
pub const ReturnedNames = @import("shape/returned_names.zig");
pub const assert_density = @import("shape/assert_density.zig");
pub const callback_last = @import("shape/callback_last.zig");
pub const declaration_distance = @import("shape/declaration_distance.zig");
pub const explicit_options = @import("shape/explicit_options.zig");
pub const function_too_long = @import("shape/function_too_long.zig");
pub const main_first = @import("shape/main_first.zig");
pub const member_order = @import("shape/member_order.zig");
pub const nesting_depth = @import("shape/nesting_depth.zig");
pub const no_nested_functions = @import("shape/no_nested_functions.zig");
pub const options_struct = @import("shape/options_struct.zig");
pub const positional_null_argument = @import("shape/positional_null_argument.zig");
pub const too_many_parameters = @import("shape/too_many_parameters.zig");

pub const OverloadGroup = struct {
    implementation: ?View,
    node_last: u32,
};

const Spelling = struct {
    context: *const Context,
    index: u32,
    offset: u32,
    tokens: []const Token,
    word_before: bool,

    fn of(context: *const Context, span: Span) Spelling {
        assert(span.end() <= context.source.len);

        const tokens = context.tokens_in(span);

        assert(tokens.len <= context.tokens.len);

        return .{
            .context = context,
            .index = 0,
            .offset = 0,
            .tokens = tokens,
            .word_before = false,
        };
    }

    fn next(spelling: *Spelling) ?u8 {
        assert(spelling.index <= spelling.tokens.len);

        for (0..spelling.tokens.len + 1) |_| {
            if (spelling.index == spelling.tokens.len) return null;

            const token = spelling.tokens[spelling.index];
            const text = spelling.context.text(token);

            if (!Token.is_significant(token.kind)) {
                spelling.index += 1;

                continue;
            }

            if (spelling.offset == text.len) {
                spelling.index += 1;
                spelling.offset = 0;

                continue;
            }

            if (spelling.offset == 0) {
                if (spelling.parts_a_word(text[0])) {
                    spelling.word_before = false;

                    return ' ';
                }
            }

            const byte = text[spelling.offset];

            spelling.offset += 1;
            spelling.word_before = joins_a_word(byte);

            assert(spelling.offset <= text.len);

            return byte;
        }

        unreachable;
    }

    fn parts_a_word(spelling: *const Spelling, byte: u8) bool {
        assert(spelling.offset == 0);

        if (!spelling.word_before) return false;
        return joins_a_word(byte);
    }

    fn yield_max(spelling: *const Spelling) u32 {
        if (spelling.tokens.len == 0) return 0;

        const first = spelling.tokens[0];
        const last = spelling.tokens[spelling.tokens.len - 1];

        assert(last.end() >= first.offset);

        return 2 * (last.end() - first.offset);
    }
};

pub const member_modifier_max: u32 = 4;
pub const type_word = "type";
const attribute_macro_marker = "#[proc_macro_attribute]";
const attribute_opening = "#[";
const author_signed_methods = [_][]const u8{ "__call__", "__init__", "__new__" };
const default_export_name = "default";
const js_scope_depth_max: u32 = 32;
const quote_characters = "\"'";

pub fn header_of(context: *const Context, view: View) ?u32 {
    assert(view.span().end() <= context.source.len);

    const header = Frame.header_of(context, view);
    if (header >= context.tokens.len) return null;

    assert(header >= context.lexer_index_from_hint(.{
        .hint = view.token_start(),
        .offset = view.span().offset,
    }));

    assert(context.tokens[header].offset >= view.span().offset);

    return header;
}

pub fn binding_of(context: *const Context, name: Span) ?u32 {
    assert(name.end() <= context.source.len);

    const bindings = context.front.bindings();
    const index = bindings.reference_bound_named(name) orelse return null;

    const bound = switch (bindings.reference_at(index).resolution) {
        .bound => |bound| bound,
        .builtin, .external, .maybe, .unresolved => return null,
    };

    assert(bound < bindings.count());

    return bound;
}

pub fn declaration_binding_of(context: *const Context, name: Span) ?u32 {
    assert(name.end() <= context.source.len);

    const bindings = context.front.bindings();
    if (bindings == .empty) return null;

    var candidates = context.names().bindings_at(name.offset);

    for (0..bindings.count()) |_| {
        const index = candidates.next() orelse return null;
        const binding = bindings.at(index);
        if (binding.name.offset != name.offset) continue;
        if (binding.name.length == name.length) return index;
    }

    return null;
}

pub fn is_a_prototype(view: View) bool {
    assert(view.index() < view.node_count());

    const held = switch (view) {
        .zig => |held| held,
        .go, .javascript, .odin, .python, .rust => return false,
    };

    if (held.kind() != .fn_proto) return false;

    const parent = view.parent() orelse return false;

    assert(parent.index() < view.index());

    return switch (parent.category()) {
        .file, .@"struct" => true,
        else => false,
    };
}

pub fn names_a_type(context: *const Context, name: []const u8) bool {
    assert(name.len <= context.source.len);

    if (!context.conventions.title_case_names_types) return false;
    if (name.len == 0) return false;

    const upper = std.ascii.isUpper(name[0]);

    if (upper) assert(!std.ascii.isLower(name[0]));

    return upper;
}

pub fn preceded_by(context: *const Context, parameter: Parameter, word: []const u8) bool {
    assert(parameter.span.end() <= context.source.len);
    assert(word.len > 0);

    const index = context.lexer_index_from(parameter.span.offset);
    const before = @min(index, @as(u32, @intCast(context.tokens.len)));
    const previous = stream.significant_previous(context.tokens, before) orelse return false;

    assert(previous < before);

    return std.mem.startsWith(u8, context.text(context.tokens[previous]), word);
}

pub fn starred(context: *const Context, parameter: Parameter) bool {
    assert(parameter.span.end() <= context.source.len);

    const text = context.span_text(parameter.span);

    assert(text.len == parameter.span.length);

    if (std.mem.startsWith(u8, text, "*")) return true;
    return preceded_by(context, parameter, "*");
}

pub fn signature_dictated(context: *const Context, function: Function) bool {
    assert(function.view.span().end() <= context.source.len);

    if (Overrides.is_override(context, function.view)) return true;

    const named = function.name_token() orelse return false;
    const name = context.front_text(named);

    assert(name.len > 0);

    if (support.names_the_data_model(context, name)) {
        return !scan.word_in(&author_signed_methods, name);
    }

    if (expands_an_attribute(context, function)) return true;

    const token = context.lexer_index_at(context.front_token(named).offset) orelse return false;

    const declaration: Declaration = .{
        .field = false,
        .kind = .function,
        .node = function.view,
        .parameter = false,
        .token = token,
    };

    assert(declaration.token < context.tokens.len);

    return naming.framework_dictates(context, &declaration);
}

fn expands_an_attribute(context: *const Context, function: Function) bool {
    assert(function.view.span().end() <= context.source.len);

    if (context.front.language != .rust) return false;

    const header = header_of(context, function.view) orelse return false;
    var line = context.line_of(context.tokens[header].offset);

    for (0..Frame.attribute_count_max) |_| {
        if (line == 0) return false;

        line -= 1;

        assert(line < context.line_count());

        const text = scan.trim_ascii(context.line_text(line));
        if (std.mem.eql(u8, text, attribute_macro_marker)) return true;
        if (!std.mem.startsWith(u8, text, attribute_opening)) return false;
    }

    return false;
}

pub fn spelled_alike(context: *const Context, options: struct { left: Span, right: Span }) bool {
    assert(options.left.end() <= context.source.len);
    assert(options.right.end() <= context.source.len);

    var first: Spelling = .of(context, options.left);
    var second: Spelling = .of(context, options.right);
    const yields = @max(first.yield_max(), second.yield_max());

    for (0..yields + 1) |_| {
        const byte = first.next();
        const other = second.next();

        if (byte == null) return other == null;
        if (other == null) return false;
        if (byte.? != other.?) return false;
    }

    unreachable;
}

pub fn spelled_as(context: *const Context, span: Span, word: []const u8) bool {
    assert(span.end() <= context.source.len);
    assert(word.len > 0);

    var spelling: Spelling = .of(context, span);

    for (word) |byte| {
        const held = spelling.next() orelse return false;
        if (held != byte) return false;
    }

    return spelling.next() == null;
}

fn joins_a_word(byte: u8) bool {
    if (byte >= 0x80) return true;
    return scan.is_javascript_identifier_part(byte);
}

pub fn implements_overloads(context: *const Context, function: Function) bool {
    assert(function.view.span().end() <= context.source.len);

    if (function.view != .javascript) return false;
    if (function.body() == null) return false;

    const named = overload_name_of(context, function) orelse return false;
    const member = scope_member_before(context, function.view) orelse return false;
    const signature = declared_function(member) orelse return false;
    if (signature.body() != null) return false;

    const name = overload_name_of(context, signature) orelse return false;

    return std.mem.eql(u8, name, named);
}

fn declared_function(member: View) ?Function {
    assert(member == .javascript);
    assert(member.index() < member.node_count());

    var current = member;

    for (0..js_scope_depth_max) |_| {
        switch (current.javascript.kind()) {
            .ambient_declaration, .export_statement => {
                current = current.children().last() orelse return null;
            },
            else => return current.as_function(),
        }
    }

    return null;
}

pub fn scope_member_before(context: *const Context, view: View) ?View {
    assert(view == .javascript);
    assert(view.index() < context.front.node_count());

    const member = overload_member_of(view) orelse return null;
    const scope = member.parent().?;
    var before = context.view(member.index() - 1);

    for (0..scylla.limits.parse_depth_max) |_| {
        if (before.index() == scope.index()) return null;

        const parent = before.parent() orelse return null;

        if (parent.index() != scope.index()) {
            before = parent;

            continue;
        }

        if (before.javascript.kind() != .decorator) return before;

        before = context.view(before.index() - 1);
    }

    return null;
}

pub fn overload_group_of(context: *const Context, signature: View) ?OverloadGroup {
    assert(signature == .javascript);
    assert(signature.index() < context.front.node_count());

    const held = signature.as_function() orelse return null;
    if (held.body() != null) return null;

    const name = overload_name_of(context, held) orelse return null;
    const first = overload_member_of(signature) orelse return null;
    const scope = first.parent().?;
    var member = first;

    for (0..context.front.node_count()) |_| {
        member = member.sibling_next() orelse return .{
            .implementation = null,
            .node_last = scope.javascript.tree.descendant_last_of(scope.index()),
        };

        if (member.javascript.kind() == .decorator) continue;

        const declared = if (member.javascript.kind() == .export_statement)
            member.children().last() orelse continue
        else
            member;

        const node_last = member.index() - 1;

        const function = function_named(context, declared, name) orelse {
            return .{ .implementation = null, .node_last = node_last };
        };

        if (function.body() != null) {
            return .{ .implementation = function.view, .node_last = node_last };
        }
    }

    unreachable;
}

pub fn function_named(context: *const Context, declared: View, name: []const u8) ?Function {
    assert(declared.index() < context.front.node_count());
    assert(name.len > 0);

    const function = declared.as_function() orelse return null;
    const named = overload_name_of(context, function) orelse return null;

    return if (std.mem.eql(u8, named, name)) function else null;
}

pub fn overload_name_of(context: *const Context, function: Function) ?[]const u8 {
    assert(function.view.span().end() <= context.source.len);
    assert(function.view.index() < context.front.node_count());

    if (function.name_token()) |position| return unquoted(context.front_text(position));
    if (function.view != .javascript) return null;

    var children = function.view.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        switch (child.javascript.kind()) {
            .computed_property_name => return computed_name_of(context, child),
            .formal_parameters => break,
            .number_node => return context.span_text(child.span()),
            .string_node => return unquoted(context.span_text(child.span())),
            else => {},
        }
    }

    const parent = function.view.parent() orelse return null;
    if (parent.javascript.kind() != .export_statement) return null;
    return default_export_name;
}

fn computed_name_of(context: *const Context, computed: View) ?[]const u8 {
    assert(computed.javascript.kind() == .computed_property_name);
    assert(computed.span().end() <= context.source.len);

    var current = computed;

    for (0..js_scope_depth_max) |_| {
        current = current.child_first() orelse break;

        switch (current.javascript.kind()) {
            .number_node => return context.span_text(current.span()),
            .parenthesized_expression => {},
            .string_node => return unquoted(context.span_text(current.span())),
            else => break,
        }
    }

    return context.span_text(computed.span());
}

fn unquoted(text: []const u8) ?[]const u8 {
    assert(text.len > 0);

    const name = std.mem.trim(u8, text, quote_characters);

    assert(name.len <= text.len);

    return if (name.len > 0) name else null;
}

pub fn overload_member_of(view: View) ?View {
    assert(view == .javascript);
    assert(view.index() < view.node_count());

    var member = view;

    for (0..js_scope_depth_max) |_| {
        const parent = member.parent() orelse return null;

        assert(parent.index() < member.index());

        switch (parent.javascript.kind()) {
            .ambient_declaration, .export_statement => member = parent,
            else => return member,
        }
    }

    return null;
}
