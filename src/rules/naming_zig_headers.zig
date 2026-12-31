const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const naming = @import("naming.zig");
const scan = scylla.scan;
const Context = @import("context.zig");
const Declaration = @import("declarations.zig").Declaration;
const Span = scylla.Span;
const View = scylla.View;
const ZigView = scylla.zig.View;
const c_import_builtin = "@" ++ "cImport";
const extern_builtin = "@extern";
const header_constants_min: u32 = 16;
const header_declarations_min: u32 = 2;

const c_calling_conventions = [_][]const u8{
    "C",
    "aapcs",
    "c",
    "cdecl",
    "stdcall",
    "sysv",
    "winapi",
};

const c_integer_types = [_][]const u8{
    "c_char",
    "c_int",
    "c_long",
    "c_longlong",
    "c_short",
    "c_uint",
    "c_ulong",
    "c_ulonglong",
    "c_ushort",
};

pub fn header_exempt(
    context: *const Context,
    declaration: *const Declaration,
    name: []const u8,
    header_mirror: *?bool,
) bool {
    assert(declaration.token < context.tokens.len);
    assert(name.len > 0);

    if (context.front.language != .zig) return false;
    if (declaration.parameter) return false;
    if (declaration.kind == .function) return false;
    if (declaration.field) return zig_header_field(context, declaration, header_mirror);
    if (declaration.node.zig.kind() != .var_decl) return false;
    return zig_header_constant(context, declaration, name, header_mirror);
}

fn zig_mirrors_header(context: *const Context, header_mirror: *?bool) bool {
    assert(context.front.language == .zig);
    assert(context.source.len <= std.math.maxInt(u32));

    if (header_mirror.*) |cached| return cached;

    const mirrors = zig_file_mirrors_header(context);

    header_mirror.* = mirrors;

    return mirrors;
}

fn zig_file_mirrors_header(context: *const Context) bool {
    assert(context.front.language == .zig);
    assert(context.tokens.len <= std.math.maxInt(u32));

    var restated: u32 = zig_extern_variables(context) + zig_extern_builtins(context);
    var written: u32 = 0;
    var prototypes = context.views(.parameters);

    for (0..prototypes.positions.len) |_| {
        const prototype = prototypes.next() orelse break;
        if (zig_prototype_inside_body(prototype)) continue;

        if (prototype.zig.parent()) |parent| {
            if (parent.kind() == .fn_decl) {
                written += 1;

                continue;
            }
        }

        const foreign = prototype.zig.holds(.extern_keyword) or
            zig_prototype_has_c_callconv(context, prototype.zig);

        if (foreign) restated += 1;
    }

    if (restated == 0) return false;

    if (restated >= header_declarations_min) {
        if (restated > written) return true;
    }

    const constants = zig_header_constants(context);
    if (constants < header_constants_min) return false;
    return constants > written;
}

fn zig_header_constants(context: *const Context) u32 {
    assert(context.front.language == .zig);
    assert(context.tokens.len <= std.math.maxInt(u32));

    var declarations = context.views(.declaration);
    var count: u32 = 0;

    for (0..declarations.positions.len) |_| {
        const node = declarations.next() orelse break;
        if (!zig_holds_an_integer(context, node.zig)) continue;
        if (node.ancestor_of(.function) != null) continue;
        count += 1;
    }

    assert(count <= declarations.positions.len);

    return count;
}

fn zig_holds_an_integer(context: *const Context, node: ZigView) bool {
    assert(node.token_start() < node.token_end());
    assert(node.token_end() <= context.front.tokens().len);

    const field = node.as_field();
    const found = if (field) |held| held.name_token() else node.token_first(.identifier);
    const named = found orelse return false;
    if (!naming.is_screaming(context.front_text(named))) return false;

    const equal = node.token_first(.equal) orelse return false;
    var value = equal + 1;

    if (value >= node.token_end()) return false;
    if (node.token_kind(value) == .minus) value += 1;
    if (value >= node.token_end()) return false;
    return node.token_kind(value) == .number;
}

fn zig_extern_variables(context: *const Context) u32 {
    assert(context.front.language == .zig);
    assert(context.tokens.len <= std.math.maxInt(u32));

    var declarations = context.views(.declaration);
    var count: u32 = 0;

    for (0..declarations.positions.len) |_| {
        const node = declarations.next() orelse break;
        if (node.zig.kind() != .var_decl) continue;
        if (node.ancestor_of(.function) != null) continue;
        if (node.zig.holds(.extern_keyword)) count += 1;
    }

    assert(count <= declarations.positions.len);

    return count;
}

fn zig_extern_builtins(context: *const Context) u32 {
    assert(context.front.language == .zig);
    assert(context.tokens.len <= std.math.maxInt(u32));

    var calls = context.views(.call);
    var count: u32 = 0;

    for (0..calls.positions.len) |_| {
        const call = calls.next() orelse break;
        if (call.zig.kind() != .builtin_call) continue;
        if (call.ancestor_of(.function) != null) continue;

        const builtin = call.zig.token_first(.builtin) orelse continue;
        const text = context.front_text(builtin);
        const foreign = std.mem.eql(u8, text, extern_builtin) or
            std.mem.eql(u8, text, c_import_builtin);

        if (foreign) count += 1;
    }

    assert(count <= calls.positions.len);

    return count;
}

fn zig_prototype_inside_body(prototype: View) bool {
    assert(prototype == .zig);
    assert(prototype.zig.kind() == .fn_proto);

    const parent = prototype.parent() orelse return false;
    if (parent.zig.kind() == .fn_decl) return parent.ancestor_of(.function) != null;
    return prototype.ancestor_of(.function) != null;
}

fn zig_prototype_has_c_callconv(context: *const Context, prototype: ZigView) bool {
    assert(prototype.kind() == .fn_proto);
    assert(prototype.span().end() <= context.source.len);

    const keyword = prototype.token_first(.callconv_keyword) orelse return false;
    const index = context.lexer_index_at(context.front_token(keyword).offset) orelse return false;
    const open = context.significant_after(index) orelse return false;
    if (!context.tokens[open].is_punctuation(.paren_open)) return false;

    const close = context.pairs.partner_of(open) orelse return false;
    const last = context.significant_before(close) orelse return false;
    if (last <= open) return false;
    if (context.tokens[last].kind != .identifier) return false;

    const dot = context.significant_before(last) orelse return false;
    if (!context.tokens[dot].is_punctuation(.dot)) return false;
    return scan.word_in(&c_calling_conventions, context.text(context.tokens[last]));
}

fn zig_header_field(
    context: *const Context,
    declaration: *const Declaration,
    header_mirror: *?bool,
) bool {
    assert(declaration.field);
    assert(declaration.node.index() < context.front.node_count());

    if (declaration.node.zig.kind() != .container_field) return false;

    const container = declaration.node.ancestor_of(.@"struct") orelse return false;
    if (container.zig.kind() != .container_decl) return false;

    if (container.zig.holds(.extern_keyword)) {
        if (container.zig.holds(.struct_keyword)) return true;
        if (container.zig.holds(.union_keyword)) return true;
        if (container.zig.holds(.enum_keyword)) return true;
    }

    if (container.zig.holds(.enum_keyword)) {
        if (!container.zig.holds(.paren_open)) return false;
        if (zig_enum_has_c_backing_type(context, container.zig)) return true;
        return zig_mirrors_header(context, header_mirror);
    }

    if (!container.zig.holds(.packed_keyword)) return false;
    if (!container.zig.holds(.struct_keyword)) return false;
    if (!container.zig.holds(.paren_open)) return false;
    return zig_mirrors_header(context, header_mirror);
}

fn zig_enum_has_c_backing_type(context: *const Context, container: ZigView) bool {
    assert(container.kind() == .container_decl);
    assert(container.holds(.enum_keyword));

    const open = container.token_first(.paren_open) orelse return false;
    const close = container.token_first(.paren_close) orelse return false;
    const backing = container.child_first() orelse return false;
    if (backing.token_start() <= open) return false;
    if (backing.token_end() > close) return false;

    const text = scan.trim_ascii(backing.text(context.source));

    return scan.word_in(&c_integer_types, text);
}

fn zig_header_constant(
    context: *const Context,
    declaration: *const Declaration,
    name: []const u8,
    header_mirror: *?bool,
) bool {
    assert(declaration.node.zig.kind() == .var_decl);
    assert(name.len > 0);

    const held = declaration.node.zig.as_declaration() orelse return false;

    if (held.value()) |value| {
        const unwrapped = naming.zig_unwrap_expression(value);

        if (unwrapped.kind() == .builtin_call) {
            if (unwrapped.token_first(.builtin)) |builtin| {
                if (std.mem.eql(u8, context.front_text(builtin), extern_builtin)) {
                    return zig_extern_names(context, value.span(), name);
                }
            }
        }

        if (!held.is_mutable()) {
            if (zig_span_quotes_name(context, value.span(), name)) return true;
        }
    }

    if (held.is_mutable()) return false;
    if (!zig_mirrors_header(context, header_mirror)) return false;

    const parent = declaration.node.zig.parent() orelse return false;

    return switch (parent.kind()) {
        .container_decl, .root, .tagged_union => true,
        else => false,
    };
}

fn zig_extern_names(context: *const Context, span: Span, name: []const u8) bool {
    assert(span.end() <= context.source.len);
    assert(name.len > 0);

    const tokens = context.tokens_in(span);
    if (tokens.len < 4) return true;

    for (0..tokens.len - 3) |index| {
        if (!tokens[index].is_punctuation(.dot)) continue;
        if (!std.mem.eql(u8, context.text(tokens[index + 1]), "name")) continue;
        if (tokens[index + 3].kind != .string) return true;

        if (index + 4 < tokens.len) {
            const after = context.text(tokens[index + 4]);
            if (std.mem.eql(u8, after, "++")) return true;
        }

        const text = context.text(tokens[index + 3]);

        return naming.spells_in_quotes(&.{ .name = name, .text = text });
    }

    return true;
}

fn zig_span_quotes_name(context: *const Context, span: Span, name: []const u8) bool {
    assert(span.end() <= context.source.len);
    assert(name.len > 0);

    for (context.tokens_in(span)) |token| {
        if (token.kind != .string) continue;
        if (naming.spells_in_quotes(&.{ .name = name, .text = context.text(token) })) return true;
    }

    return false;
}
