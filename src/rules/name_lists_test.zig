const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const naming = @import("naming.zig");
const scan = scylla.scan;
const support = @import("support.zig");
const testing = @import("testing.zig");
const Context = @import("context.zig");
const Fixture = testing.Fixture;
const Language = scylla.Language;
const NameLists = @import("name_lists.zig");
const Role = NameLists.Role;
const Span = scylla.Span;
const View = scylla.View;

const Sample = struct {
    language: Language,
    roles: []const Role,
    source: []const u8,
};

const Probe = struct {
    name: []const u8,
    role: Role,
    within: Span,
};

const python: Sample = .{
    .language = .python,
    .roles = &.{
        .admin_action,
        .annotation_word,
        .bare_call,
        .bare_function,
        .call_edge,
        .closure,
        .derived_class,
        .import_word,
        .member_call,
        .member_spelling,
        .outer_scope_name,
        .receiver,
        .related_line,
        .related_name,
    },
    .source =
    \\from django.contrib import admin
    \\from django.db import models as held, models
    \\import size.held, first as last
    \\
    \\total = 0
    \\
    \\
    \\class Held(models.Model):
    \\    size: int = 0
    \\    first = models.ForeignKey("Kept", related_name="size_set")
    \\    kept = models.ManyToManyField(Kept, related_name = 'first')
    \\    held= models.ManyToManyField(Kept)
    \\
    \\
    \\class Kept(Held, admin.ModelAdmin):
    \\    actions = ["size", first, admin.last, (held)]
    \\
    \\    def size(self, held: "Held | None", last: list[Held]) -> Held:
    \\        global total, first
    \\        total = held.size.last(self.size)
    \\        return (held).first
    \\
    \\    class Deeper(Held):
    \\        actions = (size,)
    \\
    \\
    \\def first(modeladmin, request, queryset):
    \\    last = 0
    \\
    \\    def size():
    \\        nonlocal last; last = first(size(), "last", 'first')
    \\        return size.held
    \\
    \\    return size() + Held().size(first, last) + queryset.first()
    \\
    ,
};

const rust: Sample = .{
    .language = .rust,
    .roles = &.{
        .bare_call,
        .bare_function,
        .call_edge,
        .closure,
        .import_word,
        .macro_token,
        .member_spelling,
        .receiver,
    },
    .source =
    \\use held::{size, last::first};
    \\struct Held { size: u32 }
    \\impl Held {
    \\    fn size(&self) -> u32 { self.size + size(self.size) }
    \\    fn last() -> Self { Self { size: 0 } }
    \\}
    \\fn size(first: u32) -> u32 { first }
    \\fn first(held: &Held, last: u32) -> u32 {
    \\    println!("{} {}", held.size(), vec![last, size(last)].len());
    \\    assert_eq!(size(last), Held::last().size, "last");
    \\    held!(size => last, first(held, (held).size));
    \\    let kept = |last: u32| size(last);
    \\    kept(last) + Held::last().size()
    \\}
    \\
    ,
};

const typescript: Sample = .{
    .language = .typescript,
    .roles = &.{
        .assigned_binding,
        .assigned_member,
        .bare_call,
        .bare_function,
        .call_edge,
        .closure,
        .derived_class,
        .import_word,
        .member_access,
        .member_call,
        .member_spelling,
        .object_member,
        .receiver,
        .self_word,
    },
    .source =
    \\import { size as first, last } from "held";
    \\let held = { size: 1, last() { return this.size; }, "kept": last, ...first };
    \\class Held { size = 0; last(): number { return this.size + size(this.size); } }
    \\class Kept extends Held { first(held: Held): number { return held.last() + super.last(); } }
    \\function size(first: number): number { return first; }
    \\held.size = 2;
    \\(held as any).size = size(held.size);
    \\held = { size: 3, last: () => size(3) };
    \\held.last = function last() { held = null; return held?.size; };
    \\held["size"] = held.size += 1;
    \\const kept = (last: Held) => last.size;
    \\kept(new Held()); (kept)(held); held.last(kept).first;
    \\
    ,
};

const zig: Sample = .{
    .language = .zig,
    .roles = &.{
        .bare_call,
        .bare_function,
        .call_edge,
        .closure,
        .member_spelling,
        .receiver,
        .tuple_call,
    },
    .source =
    \\const held = @import("held.zig");
    \\const Held = struct {
    \\    size: u32,
    \\    fn first(kept: *const Held, last: anytype) u32 { return kept.size + size(last); }
    \\    fn size(last: anytype) u32 { return last.len; }
    \\};
    \\fn size(first: anytype) u32 { return first[0]; }
    \\fn last(kept: *const Held) u32 {
    \\    _ = size(.{1}) + size(.{ 1, 2 }) + kept.first(.{}) + kept.first(.{ .size = 1 });
    \\    _ = held.first.last(.{kept}, size) + size(kept.size) + (kept).size;
    \\    return Held.size(.{ 1, .{} }) + Held.first(kept, "size");
    \\}
    \\
    ,
};

const samples = [_]Sample{ python, rust, typescript, zig };
const name_count_max: u32 = 256;

fn limit_of(context: *const Context, role: Role) u32 {
    const limit: u32 = switch (role) {
        .admin_action,
        .annotation_word,
        .assigned_binding,
        .assigned_member,
        .bare_call,
        .bare_function,
        .derived_class,
        .member_access,
        .object_member,
        .tuple_call,
        => context.front.node_count(),
        .call_edge => context.tables.edges.count(),
        .closure => NameLists.closure_count(context),
        .import_word, .related_line, .related_name => @intCast(context.source.len),
        .macro_token,
        .member_call,
        .member_spelling,
        .outer_scope_name,
        .receiver,
        .self_word,
        => @intCast(context.tokens.len),
    };

    assert(limit > 0);

    return limit;
}

fn is_placed(context: *const Context, probe: *const Probe, position: u32) bool {
    assert(position < limit_of(context, probe.role));
    assert(probe.within.end() <= context.source.len);

    const offset = switch (probe.role) {
        .admin_action,
        .annotation_word,
        .assigned_binding,
        .assigned_member,
        .bare_call,
        .bare_function,
        .derived_class,
        .member_access,
        .object_member,
        .tuple_call,
        => context.view(position).span().offset,
        .call_edge, .closure => return true,
        .import_word, .related_line, .related_name => position,
        .macro_token,
        .member_call,
        .member_spelling,
        .outer_scope_name,
        .receiver,
        .self_word,
        => context.tokens[position].offset,
    };

    return probe.within.contains(offset);
}

fn is_wanted(context: *const Context, probe: *const Probe, position: u32) bool {
    assert(probe.name.len > 0);
    assert(position < limit_of(context, probe.role));

    const name = probe.name;

    return switch (probe.role) {
        .admin_action => is_an_action(context, context.view(position), name),
        .annotation_word => is_annotated(context, context.view(position), name),
        .assigned_binding, .assigned_member => is_assigned(context, probe, position),
        .bare_call => is_called(context, context.view(position), name),
        .bare_function => is_declared(context, context.view(position), name),
        .call_edge => {
            const edge = context.tables.edges.const_slice()[position];
            const target = context.tables.functions()[edge.target];

            return std.mem.eql(u8, context.span_text(target.name), name);
        },
        .closure => {
            const closure = NameLists.closure_at(context, position);
            const named = support.bound_name_of(context, closure) orelse return false;

            return std.mem.eql(u8, context.front_text(named), name);
        },
        .derived_class => is_derived(context, context.view(position), name),
        .import_word => is_imported(context, position, name),
        .macro_token => is_in_a_macro(context, position, name),
        .member_access => is_accessed(context, context.view(position), name),
        .member_call => is_called_as_a_member(context, position, name),
        .member_spelling => is_a_member(context, position, name),
        .object_member => is_an_object_member(context, context.view(position), name),
        .outer_scope_name => is_from_outside(context, position, name),
        .receiver => is_a_receiver(context, position, name),
        .related_line, .related_name => is_related(context, probe, position),
        .self_word => {
            const token = context.tokens[position];
            if (token.kind != .keyword) return false;
            if (!scan.word_listed(context.conventions.container_self_names, name)) return false;

            return std.mem.eql(u8, context.text(token), name);
        },
        .tuple_call => is_called_with_a_tuple(context, context.view(position), name),
    };
}

fn is_a_word(name: []const u8) bool {
    assert(name.len > 0);

    if (std.ascii.isDigit(name[0])) return false;

    for (name) |byte| {
        if (!scan.is_identifier_part(byte)) return false;
    }

    return true;
}

fn is_accessed(context: *const Context, view: View, name: []const u8) bool {
    assert(name.len > 0);
    assert(view.index() < context.front.node_count());

    const text = view.text(context.source);

    switch (view.javascript.kind()) {
        .member_expression => {
            const before = std.mem.cutSuffix(u8, text, name) orelse return false;
            const object = std.mem.cutSuffix(u8, before, ".") orelse return false;

            return !is_a_word(object);
        },
        .subscript_expression => {
            const before = std.mem.cutSuffix(u8, text, "\"]") orelse return false;
            const object = std.mem.cutSuffix(u8, before, name) orelse return false;

            return std.mem.endsWith(u8, object, "[\"");
        },
        else => return false,
    }
}

fn is_an_action(context: *const Context, view: View, name: []const u8) bool {
    assert(name.len > 0);
    assert(view.index() < context.front.node_count());

    const list = view.parent() orelse return false;
    const assign = list.parent() orelse return false;
    if (assign.category() != .declaration) return false;
    if (!std.mem.startsWith(u8, assign.text(context.source), "actions = ")) return false;
    if (list.index() == assign.child_first().?.index()) return false;

    const text = std.mem.trim(u8, view.text(context.source), "\"()");

    if (std.mem.eql(u8, text, name)) return true;
    if (!std.mem.endsWith(u8, text, name)) return false;
    return text[text.len - name.len - 1] == '.';
}

fn is_annotated(context: *const Context, view: View, name: []const u8) bool {
    assert(name.len > 0);
    assert(view.index() < context.front.node_count());

    const annotation = naming.python_annotation_of(view.python) orelse return false;
    if (!is_a_word(name)) return false;
    if (std.mem.eql(u8, name, "None")) return false;
    return scan.find_word(&.{ .haystack = annotation.text(context.source), .name = name });
}

fn is_assigned(context: *const Context, probe: *const Probe, position: u32) bool {
    assert(position < context.front.node_count());
    assert(probe.name.len > 0);

    const view = context.view(position);
    if (view.category() != .assignment) return false;

    const target = view.child_first().?;
    const text = target.text(context.source);
    const held = if (std.mem.eql(u8, text, "(held as any).size")) "held.size" else text;
    if (!std.mem.eql(u8, held, probe.name)) return false;
    if (probe.role == .assigned_binding) return is_a_word(held);
    return std.mem.findScalar(u8, held, '.') != null;
}

fn is_called(context: *const Context, view: View, name: []const u8) bool {
    assert(name.len > 0);

    if (view.category() != .call) return false;
    if (!is_a_word(name)) return false;

    const text = view.text(context.source);
    const opened = own_group_start(text) orelse return false;
    const spelled = std.mem.trimEnd(u8, text[0..opened], "!");
    if (!std.mem.endsWith(u8, spelled, name)) return false;
    if (spelled.len == name.len) return true;
    return !scan.is_identifier_part(spelled[spelled.len - name.len - 1]);
}

fn is_called_as_a_member(context: *const Context, position: u32, name: []const u8) bool {
    const tokens = context.tokens;

    assert(name.len > 0);

    if (position == 0) return false;
    if (position + 1 >= tokens.len) return false;
    if (tokens[position].kind != .identifier) return false;
    if (!std.mem.eql(u8, context.text(tokens[position]), name)) return false;
    if (!std.mem.eql(u8, context.text(tokens[position - 1]), ".")) return false;
    return std.mem.eql(u8, context.text(tokens[position + 1]), "(");
}

fn is_called_with_a_tuple(context: *const Context, view: View, name: []const u8) bool {
    assert(name.len > 0);

    if (!is_called(context, view, name)) return false;

    const text = view.text(context.source);
    const argument = text[own_group_start(text).? + 1 ..];
    if (!std.mem.startsWith(u8, argument, ".{")) return false;
    if (std.mem.startsWith(u8, argument, ".{}")) return false;
    return !std.mem.startsWith(u8, argument, ".{ .");
}

fn is_declared(context: *const Context, view: View, name: []const u8) bool {
    assert(name.len > 0);

    if (view.category() != .function) return false;

    const function = view.as_function() orelse return false;
    const named = function.name_token() orelse return false;

    return std.mem.eql(u8, context.front_text(named), name);
}

fn is_derived(context: *const Context, view: View, name: []const u8) bool {
    assert(name.len > 0);

    if (view.category() != .@"struct") return false;
    if (!std.mem.eql(u8, name, "Held")) return false;

    const text = view.text(context.source);

    if (std.mem.startsWith(u8, text, "class Kept(Held")) return true;
    if (std.mem.startsWith(u8, text, "class Kept extends Held")) return true;
    return std.mem.startsWith(u8, text, "class Deeper(Held)");
}

fn is_imported(context: *const Context, offset: u32, name: []const u8) bool {
    assert(offset < context.source.len);
    assert(name.len > 0);

    const text = context.source[offset..];
    if (!is_a_word(name)) return false;
    if (!std.mem.startsWith(u8, text, name)) return false;

    const is_longer = text.len > name.len and scan.is_identifier_part(text[name.len]);
    const is_inside = offset > 0 and scan.is_identifier_part(context.source[offset - 1]);
    if (is_longer) return false;
    if (is_inside) return false;

    for (context.front.nodes_of(.import)) |position| {
        if (context.view(position).span().contains(offset)) return true;
    }

    return false;
}

fn is_in_a_macro(context: *const Context, position: u32, name: []const u8) bool {
    assert(name.len > 0);
    assert(position < context.tokens.len);

    const token = context.tokens[position];
    if (token.kind != .identifier) return false;
    if (!std.mem.eql(u8, context.text(token), name)) return false;

    for (context.front.nodes_of(.call)) |node| {
        const span = context.view(node).span();
        const bang = std.mem.findScalar(u8, context.span_text(span), '!') orelse continue;
        const opened = span.offset + @as(u32, @intCast(bang));
        if (std.mem.startsWith(u8, context.span_text(span), "assert")) continue;
        if (token.offset <= opened) continue;
        if (span.contains(token.offset)) return true;
    }

    return false;
}

fn is_a_member(context: *const Context, position: u32, name: []const u8) bool {
    assert(name.len > 0);
    assert(position < context.tokens.len);

    const text = context.text(context.tokens[position]);

    if (position == 0) return false;

    switch (context.tokens[position].kind) {
        .identifier => {
            if (!std.mem.eql(u8, text, name)) return false;

            const before = context.text(context.tokens[position - 1]);

            for ([_][]const u8{ ".", "?.", "::" }) |separator| {
                if (std.mem.eql(u8, before, separator)) return true;
            }

            return false;
        },
        .string => {
            const quoted = std.mem.cutPrefix(u8, text, "\"") orelse return false;
            const content = std.mem.cutSuffix(u8, quoted, "\"") orelse return false;

            return std.mem.eql(u8, content, name);
        },
        else => return false,
    }
}

fn is_an_object_member(context: *const Context, view: View, name: []const u8) bool {
    assert(name.len > 0);
    assert(view.index() < context.front.node_count());

    const text = view.text(context.source);

    return switch (view.javascript.kind()) {
        .method_definition, .pair => {
            if (!std.mem.startsWith(u8, text, name)) return false;
            return !scan.is_identifier_part(text[name.len]);
        },
        else => false,
    };
}

fn is_from_outside(context: *const Context, position: u32, name: []const u8) bool {
    assert(name.len > 0);
    assert(position < context.tokens.len);

    if (!is_a_word(name)) return false;
    if (!std.mem.eql(u8, context.text(context.tokens[position]), name)) return false;

    for (0..position) |behind| {
        const before = context.tokens[position - 1 - behind];

        switch (before.kind) {
            .keyword => {
                const text = context.text(before);

                return std.mem.eql(u8, text, "global") or std.mem.eql(u8, text, "nonlocal");
            },
            .newline => return false,
            else => {},
        }
    }

    return false;
}

fn is_a_receiver(context: *const Context, position: u32, name: []const u8) bool {
    const tokens = context.tokens;

    assert(name.len > 0);

    if (tokens[position].kind != .identifier) return false;
    if (!std.mem.eql(u8, context.text(tokens[position]), name)) return false;

    if (position > 0) {
        if (std.mem.eql(u8, context.text(tokens[position - 1]), ".")) return false;
    }

    for (tokens[position + 1 ..]) |token| {
        const text = context.text(token);

        if (std.mem.eql(u8, text, ".")) return true;
        if (!std.mem.eql(u8, text, ")")) return false;
    }

    return false;
}

fn is_related(context: *const Context, probe: *const Probe, offset: u32) bool {
    assert(offset <= context.source.len);
    assert(probe.name.len > 0);

    const source = context.source;
    const text = source[offset..];

    if (probe.role == .related_name) {
        const after = std.mem.cutPrefix(u8, text, "related_name") orelse return false;
        const quoted = std.mem.trimStart(u8, after, " =");
        const end = std.mem.findAnyPos(u8, quoted, 1, "\"'") orelse return false;

        return std.mem.eql(u8, quoted[1..end], probe.name);
    }

    if (offset > 0) {
        if (source[offset - 1] != '\n') return false;
    }

    const line = std.mem.trim(u8, std.mem.sliceTo(text, '\n'), " ");

    if (std.mem.cutPrefix(u8, line, "class ")) |class| {
        const end = std.mem.findAny(u8, class, ":(").?;
        var buffer: [16]u8 = undefined;

        return std.mem.eql(u8, std.ascii.lowerString(&buffer, class[0..end]), probe.name);
    }

    const after = std.mem.cutPrefix(u8, line, probe.name) orelse return false;

    return std.mem.startsWith(u8, std.mem.trimStart(u8, after, " "), "=");
}

fn own_group_start(text: []const u8) ?u32 {
    assert(text.len <= std.math.maxInt(u32));

    var depth: u32 = 0;

    for (0..text.len) |behind| {
        const position = text.len - 1 - behind;

        switch (text[position]) {
            ')', ']' => depth += 1,
            '(', '[' => {
                if (depth == 0) return null;

                depth -= 1;

                if (depth > 0) continue;

                const start: u32 = @intCast(position);

                assert(start < text.len);

                return start;
            },
            else => if (depth == 0) return null,
        }
    }

    return null;
}

fn expect_listed(context: *const Context, probe: *const Probe) !u32 {
    assert(probe.name.len > 0);
    assert(probe.within.end() <= context.source.len);

    var positions = context.listed(&.{
        .name = probe.name,
        .role = probe.role,
        .within = probe.within,
    });

    const limit = limit_of(context, probe.role);
    var next = positions.next();
    var count: u32 = 0;

    for (0..limit) |index| {
        const position: u32 = @intCast(index);
        const is_listed = next == position;

        for (0..limit) |_| {
            if (next != position) break;

            next = positions.next();
        }

        if (is_placed(context, probe, position)) {
            if (!is_wanted(context, probe, position)) continue;

            if (!is_listed) std.debug.print("{t} {s} {d}\n", .{ probe.role, probe.name, position });

            try std.testing.expect(is_listed);

            count += 1;
        } else {
            try std.testing.expect(!is_listed);
        }
    }

    try std.testing.expectEqual(null, next);

    assert(count <= limit);

    return count;
}

fn expect_role(context: *const Context, name: []const u8, role: Role) !u32 {
    assert(context.front.node_count() > 0);
    assert(name.len > 0);

    const has_parts = role == .call_edge or role == .closure;
    const node_count = if (has_parts) 1 else context.front.node_count();
    var count: u32 = 0;

    for (0..node_count) |position| {
        count += try expect_listed(context, &.{
            .name = name,
            .role = role,
            .within = context.view(@intCast(position)).span(),
        });
    }

    assert(count <= node_count * limit_of(context, role));

    return count;
}

const Names = struct {
    count: u32 = 0,
    items: [name_count_max][]const u8 = undefined,

    fn add(names: *Names, name: []const u8) void {
        assert(names.count < name_count_max);

        if (name.len == 0) return;

        for (names.slice()) |held| {
            if (std.mem.eql(u8, held, name)) return;
        }

        names.items[names.count] = name;
        names.count += 1;
    }

    fn of(context: *const Context) Names {
        assert(context.tokens.len > 0);

        var names: Names = .{};

        for (context.tokens) |token| {
            const text = context.text(token);
            const is_quoted = token.kind == .string and text.len > 2;

            names.add(if (is_quoted) text[1 .. text.len - 1] else text);
        }

        for (context.front.nodes_of(.assignment)) |position| {
            names.add(context.view(position).child_first().?.text(context.source));
        }

        return names;
    }

    fn slice(names: *const Names) []const []const u8 {
        assert(names.count <= name_count_max);

        return names.items[0..names.count];
    }
};

test "the shared name lists hold every place that a scan of the file finds" {
    for (&samples) |*sample| {
        var fixture: Fixture = undefined;
        try fixture.init(sample.language, sample.source);
        defer fixture.deinit();

        const context = &fixture.context;
        const names: Names = .of(context);

        for (sample.roles) |role| {
            var count: u32 = 0;

            for (names.slice()) |name| count += try expect_role(context, name, role);

            if (count == 0) std.debug.print("{t} {t}\n", .{ sample.language, role });

            try std.testing.expect(count > 0);
        }
    }
}
