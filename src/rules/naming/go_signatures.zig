const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const go_interfaces = @import("go_interfaces.zig");
const go_types = @import("../go_types.zig");
const Context = @import("../context.zig");
const GoView = scylla.go.View;

const Matcher = struct {
    context: *const Context,
    expected: []const u8,
    offset: u32,
    pending: [piece_count_max]Piece,
    pending_count: u32,

    fn matches(matcher: *Matcher, signature: GoView) bool {
        assert(matcher.expected.len > 0);
        assert(signature.kind() == .func_type);

        if (!matcher.push_signature(signature)) return false;

        for (0..step_count_max) |_| {
            if (matcher.pending_count == 0) return matcher.offset == matcher.expected.len;

            matcher.pending_count -= 1;

            const is_expected = switch (matcher.pending[matcher.pending_count]) {
                .node => |node| matcher.take_type(node),
                .text => |text| matcher.take(text),
            };

            if (!is_expected) return false;
        }

        return false;
    }

    fn push(matcher: *Matcher, pieces: []const Piece) bool {
        assert(pieces.len > 0);
        assert(matcher.pending_count <= piece_count_max);

        if (piece_count_max - matcher.pending_count < pieces.len) return false;

        for (0..pieces.len) |index| {
            matcher.pending[matcher.pending_count] = pieces[pieces.len - 1 - index];
            matcher.pending_count += 1;
        }

        return true;
    }

    fn push_list(matcher: *Matcher, list: ?GoView) bool {
        var pieces: [piece_count_max]Piece = undefined;
        var count: u32 = 0;

        assert(matcher.pending_count <= piece_count_max);
        if (list) |held| assert(held.kind() == .field_list);

        var fields = if (list) |held| held.children() else return matcher.push(&.{
            .{ .text = "()" },
        });

        for (0..fields.remaining) |_| {
            const field = fields.next() orelse break;
            const held = field.as_field() orelse return false;
            const spelled = held.type_of() orelse return false;
            const name_count = held.names().remaining;

            for (0..@max(name_count, 1)) |_| {
                if (count + 2 >= piece_count_max) return false;

                pieces[count] = .{ .text = if (count == 0) "(" else "," };
                pieces[count + 1] = .{ .node = spelled };
                count += 2;
            }
        }

        if (count == 0) return matcher.push(&.{.{ .text = "()" }});

        pieces[count] = .{ .text = ")" };

        return matcher.push(pieces[0 .. count + 1]);
    }

    fn push_signature(matcher: *Matcher, signature: GoView) bool {
        assert(signature.kind() == .func_type);
        assert(matcher.pending_count <= piece_count_max);

        const lists = go_types.lists_of(signature);

        if (!matcher.push_list(lists.results)) return false;
        return matcher.push_list(lists.parameters);
    }

    fn take(matcher: *Matcher, text: []const u8) bool {
        assert(text.len > 0);
        assert(matcher.offset <= matcher.expected.len);

        if (!std.mem.startsWith(u8, matcher.expected[matcher.offset..], text)) return false;

        matcher.offset += @intCast(text.len);

        return true;
    }

    fn take_channel(matcher: *Matcher, node: GoView) bool {
        assert(node.kind() == .chan_type);
        assert(matcher.offset <= matcher.expected.len);

        const element = node.child_first() orelse return false;
        const word = node.token_first(.chan_keyword) orelse return false;
        const arrow = node.token_first(.arrow);

        const direction: []const u8 = if (arrow) |position|
            if (position < word) "<-chan " else "chan<- "
        else
            "chan ";

        return matcher.push(&.{ .{ .text = direction }, .{ .node = element } });
    }

    fn take_imported(matcher: *Matcher, imported: *const go_types.Imported) bool {
        assert(imported.name.len > 0);
        assert(matcher.offset <= matcher.expected.len);

        if (alias_target(imported)) |target| return matcher.take(target);
        if (imported.path.len == 0) return false;
        if (!matcher.take(imported.path)) return false;
        if (!matcher.take(".")) return false;
        return matcher.take(imported.name);
    }

    fn take_instance(matcher: *Matcher, node: GoView) bool {
        assert(node.kind() == .index_expr or node.kind() == .index_list_expr);
        assert(matcher.pending_count <= piece_count_max);

        var pieces: [piece_count_max]Piece = undefined;
        var children = node.children();
        var count: u32 = 0;

        for (0..children.remaining) |index| {
            const child = children.next() orelse break;
            if (count + 2 >= piece_count_max) return false;

            if (index > 0) {
                pieces[count] = .{ .text = if (index == 1) "[" else "," };
                count += 1;
            }

            pieces[count] = .{ .node = child };
            count += 1;
        }

        pieces[count] = .{ .text = "]" };

        return matcher.push(pieces[0 .. count + 1]);
    }

    fn take_local(matcher: *Matcher, name: []const u8, origin: Origin) bool {
        assert(name.len > 0);
        assert(matcher.offset <= matcher.expected.len);

        const rest = matcher.expected[matcher.offset..];
        const end = std.mem.findAny(u8, rest, name_ends) orelse rest.len;
        const wanted = rest[0..end];
        const dot = std.mem.findScalarLast(u8, wanted, '.') orelse return false;
        const is_same_name = std.mem.eql(u8, wanted[dot + 1 ..], name);

        if (is_same_name) {
            if (holds_package(matcher.context, wanted[0..dot], origin)) return matcher.take(wanted);
        }

        for (&go_interfaces.type_aliases) |*alias| {
            const separator = std.mem.findScalarLast(u8, alias.name, '.').?;

            if (!std.mem.eql(u8, alias.target, wanted)) continue;
            if (!std.mem.eql(u8, alias.name[separator + 1 ..], name)) continue;
            if (holds_package(matcher.context, alias.name[0..separator], origin)) {
                return matcher.take(wanted);
            }
        }

        return false;
    }

    fn take_name(matcher: *Matcher, node: GoView) bool {
        assert(node.index() > 0);
        assert(matcher.offset <= matcher.expected.len);

        const held = go_types.spelled(matcher.context, node) orelse return false;

        for (0..held.pointer_count) |_| {
            if (!matcher.take("*")) return false;
        }

        switch (held.head) {
            .declared => |specification| {
                const name = specification.child_first() orelse return false;
                if (!go_types.is_package_level(specification)) return false;
                return matcher.take_local(name.text(matcher.context.source), .declared);
            },
            .elements, .parameter, .standard => return false,
            .imported => |imported| return matcher.take_imported(&imported),
            .predeclared => |name| return matcher.take(canonical_name(name)),
            .shape => |shape| return matcher.push(&.{.{ .node = shape }}),
            .unresolved => |name| return matcher.take_local(name, .unresolved),
        }
    }

    fn take_type(matcher: *Matcher, node: GoView) bool {
        assert(node.index() > 0);
        assert(matcher.offset <= matcher.expected.len);

        switch (node.kind()) {
            .array_type => {
                const element = node.children().last() orelse return false;

                const length = go_types.array_length(node) orelse {
                    return matcher.push(&.{ .{ .text = "[]" }, .{ .node = element } });
                };

                return matcher.push(&.{
                    .{ .text = "[" },
                    .{ .text = length.text(matcher.context.source) },
                    .{ .text = "]" },
                    .{ .node = element },
                });
            },
            .chan_type => return matcher.take_channel(node),
            .ellipsis => {
                const element = node.child_first() orelse return false;

                return matcher.push(&.{ .{ .text = "..." }, .{ .node = element } });
            },
            .func_type => return matcher.take("func") and matcher.push_signature(node),
            .ident, .paren_expr, .selector_expr, .star_expr => return matcher.take_name(node),
            .index_expr, .index_list_expr => return matcher.take_instance(node),
            .interface_type => return is_empty(node) and matcher.take("any"),
            .map_type => {
                const key = node.child_first() orelse return false;
                const value = node.children().last() orelse return false;

                return matcher.push(&.{
                    .{ .text = "map[" },
                    .{ .node = key },
                    .{ .text = "]" },
                    .{ .node = value },
                });
            },
            .struct_type => return is_empty(node) and matcher.take("struct{}"),
            else => return false,
        }
    }
};

const Origin = enum {
    declared,
    unresolved,
};

const Piece = union(enum) {
    node: GoView,
    text: []const u8,
};

const name_ends = "()[],";
const piece_count_max: u32 = 64;
const step_count_max: u32 = 512;

pub fn is_fixed(context: *const Context, name: []const u8, signature: GoView) bool {
    assert(name.len > 0);
    assert(signature.kind() == .func_type);

    const methods = &go_interfaces.methods;
    const first = std.sort.partitionPoint([]const u8, methods, name, precedes);

    for (methods[first..]) |method| {
        const open = std.mem.findScalar(u8, method, '(').?;
        if (!std.mem.eql(u8, method[0..open], name)) return false;

        var matcher: Matcher = .{
            .context = context,
            .expected = method[open..],
            .offset = 0,
            .pending = undefined,
            .pending_count = 0,
        };

        if (matcher.matches(signature)) return true;
    }

    return false;
}

fn alias_target(imported: *const go_types.Imported) ?[]const u8 {
    assert(imported.name.len > 0);
    assert(go_interfaces.type_aliases.len > 0);

    for (&go_interfaces.type_aliases) |*alias| {
        const dot = std.mem.findScalarLast(u8, alias.name, '.').?;

        if (!std.mem.eql(u8, alias.name[0..dot], imported.path)) continue;
        if (std.mem.eql(u8, alias.name[dot + 1 ..], imported.name)) return alias.target;
    }

    return null;
}

fn canonical_name(name: []const u8) []const u8 {
    assert(name.len > 0);

    const canonical = if (std.mem.eql(u8, name, "byte"))
        "uint8"
    else if (std.mem.eql(u8, name, "rune"))
        "int32"
    else
        name;

    assert(canonical.len > 0);

    return canonical;
}

fn holds_package(context: *const Context, path: []const u8, origin: Origin) bool {
    assert(path.len > 0);
    assert(context.front.language == .go);

    const file = (context.front.root() orelse return false).go;
    const clause = file.child_first() orelse return false;
    const is_same_name = std.mem.eql(u8, clause.text(context.source), package_name(path));

    if (is_same_name) {
        if (stands_in(context, path)) return true;
    }

    if (origin == .declared) return false;
    return go_types.imports_by_dot(context, path);
}

fn is_empty(node: GoView) bool {
    assert(node.kind() == .interface_type or node.kind() == .struct_type);

    const list = node.child_first() orelse return true;

    assert(list.index() > node.index());

    return list.child_first() == null;
}

fn package_name(path: []const u8) []const u8 {
    assert(path.len > 0);

    var held = path;

    if (std.mem.findScalarLast(u8, held, '/')) |slash| {
        const last = held[slash + 1 ..];
        const is_version = last.len > 1 and last[0] == 'v' and std.ascii.isDigit(last[1]);

        if (!is_version) return last;

        held = held[0..slash];
    }

    const start = if (std.mem.findScalarLast(u8, held, '/')) |slash| slash + 1 else 0;

    return held[start..];
}

fn precedes(name: []const u8, method: []const u8) bool {
    assert(name.len > 0);
    assert(method.len > 0);

    const open = std.mem.findScalar(u8, method, '(').?;

    return std.mem.order(u8, method[0..open], name) == .lt;
}

fn stands_in(context: *const Context, path: []const u8) bool {
    assert(path.len > 0);
    assert(context.path.len <= std.math.maxInt(u32));

    var directories = std.mem.splitBackwardsAny(u8, context.path, "/\\");
    var segments = std.mem.splitBackwardsScalar(u8, path, '/');

    _ = directories.next();

    for (0..path.len + 1) |_| {
        const segment = segments.next() orelse return true;
        const directory = directories.next() orelse return true;
        if (std.mem.startsWith(u8, directory, ".")) return true;
        if (!std.mem.eql(u8, directory, segment)) return false;
    }

    return true;
}

test {
    _ = @import("go_signatures_test.zig");
}
