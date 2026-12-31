const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const rust_semantic = scylla.rust.semantic;
const scan = scylla.scan;
const Context = @import("context.zig");
const Bindings = scylla.Front.Bindings;
const RustView = scylla.rust.View;
const Token = scylla.Token;

context: *const Context,
glob_count: u32 = 0,
globs: [globs_max]Glob = undefined,
has_globs: bool = false,
is_ready: bool = false,
macro_item_count: u32 = 0,
macro_items: [macro_items_max]u32 = undefined,

const RustResolver = @This();

pub const Item = struct {
    kind: Kind,
    node: ?u32,
    range: Range,

    pub const Kind = enum { alias, record };
};

pub const Items = struct {
    count: u32,
    held: [items_max]Item,

    const empty: Items = .{ .count = 0, .held = undefined };

    fn append(items: *Items, item: *const Item) void {
        assert(item.range.first <= item.range.end);
        assert(items.count <= items_max);

        if (items.count == items_max) return;

        items.held[items.count] = item.*;
        items.count += 1;
    }

    pub fn slice(items: *const Items) []const Item {
        assert(items.count <= items_max);

        return items.held[0..items.count];
    }
};

pub const Member = struct { binding: u32, name: []const u8 };
pub const Name = struct { space: Space, text: []const u8 };

pub const Path = struct {
    count: u32,
    lead: Lead,
    names: [names_max][]const u8,
    space: Space,
    start: u32,

    fn at(start: u32, lead: Lead) Path {
        assert(start < std.math.maxInt(u32));

        return .{
            .count = 0,
            .lead = lead,
            .names = undefined,
            .space = .type,
            .start = start,
        };
    }

    pub fn equals(path: *const Path, other: *const Path) bool {
        assert(path.count > 0);
        assert(other.count > 0);

        if (path.count != other.count) return false;

        for (path.slice(), other.slice()) |name, wanted| {
            if (!std.mem.eql(u8, name, wanted)) return false;
        }

        return true;
    }

    fn append(path: *Path, name: []const u8) bool {
        assert(name.len > 0);
        assert(path.count <= names_max);

        if (path.count == names_max) return false;

        path.names[path.count] = name;
        path.count += 1;

        return true;
    }

    pub fn first(path: *const Path) []const u8 {
        assert(path.count > 0);
        assert(path.count <= names_max);

        return path.names[0];
    }

    pub fn last(path: *const Path) []const u8 {
        assert(path.count > 0);
        assert(path.count <= names_max);

        return path.names[path.count - 1];
    }

    pub fn qualifier(path: *const Path) ?[]const u8 {
        assert(path.count > 0);
        assert(path.count <= names_max);

        if (path.count == 1) return null;
        return path.names[path.count - 2];
    }

    fn slice(path: *const Path) []const []const u8 {
        assert(path.count <= names_max);

        return path.names[0..path.count];
    }
};

pub const Paths = struct {
    context: *const Context,
    cursor: u32,
    end: u32,

    pub fn next(paths: *Paths) ?Path {
        assert(paths.end <= paths.context.tokens.len);

        for (0..paths.end) |_| {
            if (paths.cursor >= paths.end) break;

            const index = paths.cursor;

            if (attribute_end(paths.context, index)) |after| {
                paths.cursor = after;

                continue;
            }

            paths.cursor += 1;

            if (!is_name(paths.context, index)) continue;

            const path = paths.read(index) orelse continue;

            assert(path.count > 0);
            assert(path.start == index);

            return path;
        }

        return null;
    }

    fn read(paths: *Paths, start: u32) ?Path {
        assert(start < paths.end);
        assert(is_name(paths.context, start));

        var path: Path = .at(start, lead_of(paths.context, start));
        var index = start;

        for (0..names_max) |_| {
            if (!path.append(paths.context.text(paths.context.tokens[index]))) break;

            paths.cursor = index + 1;
            index = paths.name_after(index) orelse break;
        }

        if (path.lead == .tail) return null;
        if (paths.labels(paths.cursor - 1)) return null;
        return path;
    }

    fn labels(paths: *const Paths, index: u32) bool {
        assert(index < paths.end);

        const after = paths.context.significant_after(index) orelse return false;
        if (after >= paths.end) return false;

        const token = paths.context.tokens[after];
        if (token.is_punctuation(.assign)) return true;
        if (paths.context.is_path_separator(token)) return false;
        return token.is_punctuation(.colon);
    }

    fn name_after(paths: *const Paths, index: u32) ?u32 {
        assert(index < paths.end);

        const separator = paths.context.significant_after(index) orelse return null;
        if (separator >= paths.end) return null;
        if (!paths.context.is_path_separator(paths.context.tokens[separator])) return null;

        const name = paths.context.significant_after(separator) orelse return null;
        if (name >= paths.end) return null;
        if (!is_name(paths.context, name)) return null;

        assert(name > index);

        return name;
    }
};

pub const Range = struct {
    end: u32,
    first: u32,

    fn holds(range: *const Range, index: u32) bool {
        assert(range.first <= range.end);

        if (index < range.first) return false;
        return index < range.end;
    }
};

pub const Resolution = union(enum) {
    declared: u32,
    foreign: Path,
    items: Items,
    member: Member,
    module: u32,
    value: u32,
};

pub const Space = enum { item, type, value };
const Class = enum { import, module, type, value };
const Glob = struct { is_public: bool, module: u32, scope: u32 };
const Import = struct { binding: u32, consumed: u32 };
const Lead = enum { absolute, exported, relative, tail };

const Modules = struct {
    count: u32 = 0,
    held: [globs_max]u32 = undefined,

    fn append(modules: *Modules, module: u32) void {
        assert(module < std.math.maxInt(u32));
        assert(modules.count <= globs_max);

        if (modules.count == globs_max) return;
        if (std.mem.findScalar(u32, modules.held[0..modules.count], module) != null) return;

        modules.held[modules.count] = module;
        modules.count += 1;
    }
};

const Reach = struct { module: u32, start: u32 };
const Root = enum { crate, self, super };

const Step = union(enum) {
    declared: u32,
    foreign,
    import: Import,
    member: Member,
    module: u32,
    value: u32,
};

const Stop = enum { assign, fields, semicolon };
const crate_word = "crate";
const duplicates_max: u32 = 64;
const globs_max: u32 = 64;
const imports_followed_max: u32 = 8;
const items_max: u32 = 8;
const library_names = [_][]const u8{ "alloc", "core", "std" };
const macro_items_max: u32 = 64;
const names_max: u32 = 16;
const prelude_names = [_][]const u8{ "Box", "Option", "Result", "String", "Vec" };
const public_word = "pub";
const root_module: u32 = 0;
const self_name = "self";
const self_type_name = "Self";
const struct_word = "struct";
const type_word = "type";
const use_levels_max: u32 = 64;

pub fn annotation_of(resolver: *const RustResolver, start: u32) ?Range {
    const context = resolver.context;

    assert(start <= context.tokens.len);

    const colon: u32 = for (context.tokens[start..], start..) |token, position| {
        if (token.is_punctuation(.colon)) break @intCast(position);

        const precedes = switch (token.kind) {
            .comment, .identifier, .keyword => true,
            else => std.mem.eql(u8, context.text(token), "$"),
        };

        if (!precedes) return null;
    } else return null;

    if (context.is_path_separator(context.tokens[colon])) return null;

    const end = resolver.type_end(colon + 1, .assign) orelse return null;

    assert(end > colon);

    return .{ .end = end, .first = colon + 1 };
}

pub fn holder_of(resolver: *const RustResolver, binding: u32) ?RustView {
    assert(binding < resolver.bindings().count());

    return resolver.context.view(resolver.bindings().at(binding).node).rust.parent();
}

pub fn holder_of_self_at(resolver: *const RustResolver, offset: u32) ?RustView {
    assert(offset <= resolver.context.source.len);

    const scope = resolver.scope_of_self_at(offset) orelse return null;
    const holder = resolver.context.view(resolver.bindings().scope_at(scope).node).rust;

    assert(holder.kind() == .item_impl or holder.kind() == .item_trait);

    return holder;
}

pub fn implementor_at(resolver: *const RustResolver, offset: u32) ?RustView {
    assert(offset <= resolver.context.source.len);

    const holder = resolver.holder_of_self_at(offset) orelse return null;
    if (holder.kind() != .item_impl) return null;
    return child_typed(holder);
}

pub fn imports_all_of(resolver: *const RustResolver, module: []const u8) bool {
    assert(module.len > 0);

    var imports = resolver.context.views(.import);

    for (0..imports.remaining) |_| {
        const view = (imports.next() orelse break).rust;
        if (view.kind() != .use_glob) continue;

        const path = resolver.use_path_of(view) orelse continue;
        if (std.mem.eql(u8, path.last(), module)) return true;
    }

    return false;
}

pub fn is_library_name(resolver: *const RustResolver, foreign: *const Path) bool {
    assert(foreign.count > 0);
    assert(foreign.count <= names_max);

    if (foreign.count > 1) return scan.word_in(&library_names, foreign.first());
    if (scan.word_in(&prelude_names, foreign.last())) return true;
    return scan.word_listed(resolver.context.grammar.primitive_types, foreign.last());
}

pub fn is_same_name(
    resolver: *const RustResolver,
    pair: struct { left: *const Path, right: *const Path },
) bool {
    assert(pair.left.count > 0);
    assert(pair.right.count > 0);

    if (std.mem.eql(u8, pair.left.first(), self_type_name)) {
        if (!pair.left.equals(pair.right)) return false;
        return resolver.is_same_implementor(.{ .left = pair.left, .right = pair.right });
    }

    const held = resolver.resolve(pair.left);
    const other = resolver.resolve(pair.right);
    if (std.meta.activeTag(held) != std.meta.activeTag(other)) return false;

    switch (held) {
        .declared => |binding| return binding == other.declared,
        .foreign => |*path| {
            if (!path.equals(&other.foreign)) return false;
            if (resolver.is_library_name(path)) return true;
            if (std.mem.eql(u8, path.first(), crate_word)) return true;
            return resolver.module_at(pair.left.start) == resolver.module_at(pair.right.start);
        },
        .items => |*items| {
            if (items.count != 1) return false;
            if (other.items.count != 1) return false;
            return items.held[0].range.first == other.items.held[0].range.first;
        },
        .member => |member| {
            if (member.binding != other.member.binding) return false;
            return std.mem.eql(u8, member.name, other.member.name);
        },
        .module, .value => return false,
    }
}

pub fn item_named_at(resolver: *const RustResolver, start: u32, text: []const u8) Resolution {
    assert(resolver.has_globs);
    assert(start < resolver.context.tokens.len);
    assert(text.len > 0);

    var path: Path = .at(start, .relative);

    path.space = .item;

    const is_held = path.append(text);

    assert(is_held);

    return resolver.resolve(&path);
}

pub fn member_of_self_at(
    resolver: *const RustResolver,
    offset: u32,
    name: *const Name,
) ?u32 {
    assert(offset <= resolver.context.source.len);
    assert(name.text.len > 0);

    const scope = resolver.scope_of_self_at(offset) orelse return null;
    return resolver.entry_in(scope, name);
}

pub fn name_of(resolver: *const RustResolver, binding: u32) []const u8 {
    assert(binding < resolver.bindings().count());

    const name = resolver.context.span_text(resolver.bindings().at(binding).name);

    assert(name.len > 0);

    return name;
}

pub fn node_of(resolver: *const RustResolver, binding: u32) u32 {
    assert(binding < resolver.bindings().count());

    const node = resolver.bindings().at(binding).node;

    assert(node > 0);

    return node;
}

pub fn path_named(resolver: *const RustResolver, node: RustView) ?Path {
    assert(node.token_start() < node.token_end());

    const named = node.child_first() orelse return null;
    if (named.kind() != .path) return null;
    return resolver.path_spelled(named);
}

pub fn path_spelled(resolver: *const RustResolver, named: RustView) ?Path {
    const context = resolver.context;

    assert(named.kind() == .path);

    var segments = named.children_of(.path_segment);
    const first = named.child_first_of(.path_segment) orelse return null;
    const start = first.token_start();
    var path: Path = .at(start, if (start == named.token_start()) .relative else .absolute);

    for (0..segments.remaining) |_| {
        const segment = segments.next() orelse break;
        const name = segment.child_first_of(.ident) orelse return null;
        if (!path.append(name.text(context.source))) return null;
    }

    if (path.count == 0) return null;
    return path;
}

pub fn paths_in(resolver: *const RustResolver, range: *const Range) Paths {
    assert(range.first <= range.end);
    assert(range.end <= resolver.context.tokens.len);

    return .{ .context = resolver.context, .cursor = range.first, .end = range.end };
}

pub fn prepare(resolver: *RustResolver) void {
    assert(resolver.context.front.language == .rust);

    if (resolver.is_ready) return;

    assert(resolver.macro_item_count == 0);

    resolver.prepare_globs();
    resolver.collect_macro_items();
    resolver.is_ready = true;
}

pub fn prepare_globs(resolver: *RustResolver) void {
    assert(resolver.context.front.language == .rust);

    if (resolver.has_globs) return;

    assert(resolver.glob_count == 0);

    resolver.collect_globs();
    resolver.has_globs = true;
}

pub fn resolve(resolver: *const RustResolver, written: *const Path) Resolution {
    assert(written.count > 0);
    assert(written.start < resolver.context.tokens.len);

    var path = written.*;

    for (0..imports_followed_max) |_| {
        switch (resolver.step_along(&path)) {
            .declared => |binding| {
                const items = resolver.items_bound(binding);
                return if (items.count > 0) .{ .items = items } else .{ .declared = binding };
            },
            .foreign => break,
            .import => |import| path = resolver.path_through(&path, &import) orelse break,
            .member => |member| return .{ .member = member },
            .module => |module| return .{ .module = module },
            .value => |binding| return .{ .value = binding },
        }
    }

    assert(path.count > 0);

    const items = resolver.items_named(&path);
    if (items.count > 0) return .{ .items = items };
    return .{ .foreign = path };
}

pub fn sibling_after(resolver: *const RustResolver, node: RustView) ?RustView {
    assert(node.kind().is_node());

    const next = node.tree.sibling_next_of(node.index()) orelse return null;

    assert(next > node.index());

    return resolver.context.view(next).rust;
}

pub fn variant_named(resolver: *const RustResolver, member: *const Member) ?u32 {
    assert(member.name.len > 0);

    const scope = resolver.variants_of(member.binding) orelse return null;
    const binding = resolver.entry_in(scope, &.{ .space = .item, .text = member.name }) orelse
        return null;

    return if (resolver.bindings().at(binding).class == .variant) binding else null;
}

fn aliased_type(holder: RustView) ?RustView {
    assert(holder.kind() == .item_type);

    var children = holder.children();
    var aliased: ?RustView = null;

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.kind() == .where_clause) continue;
        if (child.kind().category() == .type) aliased = child;
    }

    return aliased;
}

fn attribute_end(context: *const Context, index: u32) ?u32 {
    assert(index < context.tokens.len);

    if (!std.mem.eql(u8, context.text(context.tokens[index]), "#")) return null;

    const open = context.significant_after(index) orelse return null;
    if (!context.tokens[open].is_punctuation(.bracket_open)) return null;

    const close = context.pairs.partner_of(open) orelse return null;

    assert(close > open);

    return close + 1;
}

fn fields_of(holder: RustView) ?RustView {
    assert(holder.kind() == .item_struct);

    return holder.child_first_of(.fields_named) orelse holder.child_first_of(.fields_unnamed);
}

fn is_name(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);

    const token = context.tokens[index];
    const text = context.text(token);
    if (std.mem.startsWith(u8, text, "'")) return false;
    if (token.kind == .identifier) return true;
    if (token.kind != .keyword) return false;
    return std.meta.stringToEnum(Root, text) != null;
}

fn item_holding(start: RustView) RustView {
    assert(start.kind().is_node());

    var current = start;

    for (0..use_levels_max) |_| {
        switch (current.kind()) {
            .use_glob, .use_group, .use_name, .use_path, .use_rename => {},
            else => break,
        }

        current = current.parent() orelse break;
    }

    assert(current.index() <= start.index());

    return current;
}

fn lead_of(context: *const Context, start: u32) Lead {
    assert(start < context.tokens.len);
    assert(is_name(context, start));

    const before = context.significant_before(start) orelse return .relative;
    const token = context.tokens[before];

    if (std.mem.eql(u8, context.text(token), "$")) {
        const exports = std.mem.eql(u8, context.text(context.tokens[start]), crate_word);
        return if (exports) .exported else .tail;
    }

    if (!context.is_path_separator(token)) return .relative;

    const outer = context.significant_before(before) orelse return .absolute;
    if (is_name(context, outer)) return .tail;
    if (std.mem.startsWith(u8, context.text(context.tokens[outer]), ">")) return .tail;
    return .absolute;
}

fn leading_count(text: []const u8, byte: u8) u32 {
    assert(text.len <= std.math.maxInt(u32));
    assert(std.ascii.isPrint(byte));

    for (text, 0..) |held, position| {
        if (held != byte) return @intCast(position);
    }

    return @intCast(text.len);
}

fn stops_at(token: Token, text: []const u8, stop: Stop) bool {
    assert(text.len == token.length);

    return switch (stop) {
        .assign => stops: {
            if (token.is_punctuation(.assign)) break :stops true;
            if (!std.mem.startsWith(u8, text, ">")) break :stops false;

            break :stops std.mem.endsWith(u8, text, "=");
        },
        .fields => token.opens_a_group_or_block(),
        .semicolon => token.is_punctuation(.semicolon),
    };
}

fn bindings(resolver: *const RustResolver) Bindings {
    const held = resolver.context.front.bindings();

    assert(held != .empty);

    return held;
}

fn class_of(resolver: *const RustResolver, binding: u32) Class {
    assert(binding < resolver.bindings().count());

    const holder = resolver.holder_of(binding) orelse return .value;

    return switch (holder.kind()) {
        .foreign_item_type,
        .impl_item_type,
        .item_enum,
        .item_struct,
        .item_trait,
        .item_trait_alias,
        .item_type,
        .item_union,
        .trait_item_type,
        .type_param,
        => .type,
        .item_extern_crate, .use_name, .use_path, .use_rename => .import,
        .item_mod => .module,
        else => .value,
    };
}

fn collect_globs(resolver: *RustResolver) void {
    assert(resolver.glob_count == 0);

    var imports = resolver.context.views(.import);

    for (0..imports.remaining) |_| {
        const view = (imports.next() orelse break).rust;
        if (view.kind() != .use_glob) continue;
        if (resolver.glob_count == globs_max) break;

        const path = resolver.use_path_of(view) orelse continue;

        const module = switch (resolver.resolve(&path)) {
            .declared => |held| resolver.variants_of(held) orelse continue,
            .foreign, .items, .member, .value => continue,
            .module => |held| held,
        };

        resolver.globs[resolver.glob_count] = .{
            .is_public = resolver.is_public(view),
            .module = module,
            .scope = resolver.scope_at(view.span().offset),
        };
        resolver.glob_count += 1;
    }

    assert(resolver.glob_count <= globs_max);
}

fn collect_macro_items(resolver: *RustResolver) void {
    const context = resolver.context;

    assert(resolver.macro_item_count == 0);

    for (context.tokens, 0..) |token, position| {
        if (token.kind != .keyword) continue;

        const text = context.text(token);
        const declares = std.mem.eql(u8, text, struct_word) or std.mem.eql(u8, text, type_word);
        if (!declares) continue;

        const name = context.significant_after(@intCast(position)) orelse break;
        if (context.tokens[name].kind != .identifier) continue;
        if (context.view_at(.name, context.tokens[name].offset) != null) continue;
        if (resolver.macro_item_count == macro_items_max) break;

        resolver.macro_items[resolver.macro_item_count] = name;
        resolver.macro_item_count += 1;
    }

    assert(resolver.macro_item_count <= macro_items_max);
}

fn constructs(resolver: *const RustResolver, binding: u32) bool {
    assert(resolver.class_of(binding) == .type);

    const holder = resolver.holder_of(binding) orelse return false;
    if (holder.kind() != .item_struct) return false;
    return holder.child_first_of(.fields_named) == null;
}

fn crate_root(resolver: *const RustResolver, path: *const Path, consumed: u32) ?u32 {
    assert(consumed > 0);
    assert(consumed <= path.count);

    if (consumed == path.count) return root_module;

    const name = path.names[consumed];

    const is_held = switch (resolver.bindings()) {
        .empty, .go, .javascript, .odin, .python, .zig => unreachable,
        .rust => |semantic| rust_semantic.crate_holds(semantic, &.{
            .name = name,
            .source = resolver.context.source,
        }),
    };

    return if (is_held) root_module else null;
}

fn encloses(resolver: *const RustResolver, reach: Reach) bool {
    const held = resolver.bindings();

    assert(reach.module < held.scope_count());
    assert(reach.start < held.scope_count());

    var scope = reach.start;

    for (0..held.scope_count()) |_| {
        if (scope == reach.module) return true;

        scope = held.scope_at(scope).parent orelse return false;
    }

    return false;
}

fn entry_in(resolver: *const RustResolver, scope: u32, name: *const Name) ?u32 {
    assert(name.text.len > 0);
    assert(scope < resolver.bindings().scope_count());

    const held = resolver.bindings();
    const source = resolver.context.source;
    var found = held.binding_newest(scope, &.{ .name = name.text, .source = source });
    var imported: ?u32 = null;

    for (0..duplicates_max) |_| {
        const binding = found orelse break;

        const declares = switch (resolver.class_of(binding)) {
            .import => false,
            .module => name.space == .type,
            .type => name.space == .type or resolver.constructs(binding),
            .value => switch (name.space) {
                .item => !resolver.is_local(binding),
                .type => false,
                .value => true,
            },
        };

        if (declares) return binding;

        if (imported == null) {
            if (resolver.class_of(binding) == .import) imported = binding;
        }

        found = held.binding_older(binding, &.{ .name = name.text, .source = source });
    }

    return imported;
}

fn entry_through_globs(resolver: *const RustResolver, start: u32, name: *const Name) ?u32 {
    assert(name.text.len > 0);
    assert(start < resolver.bindings().scope_count());

    if (resolver.glob_count == 0) return null;

    var modules: Modules = .{};

    resolver.glob_targets(&modules, .{ .module = start, .start = start });

    for (0..globs_max) |position| {
        if (position >= modules.count) return null;

        const reach: Reach = .{ .module = modules.held[position], .start = start };

        if (resolver.entry_in(reach.module, name)) |binding| {
            if (resolver.is_visible(binding, reach)) return binding;
        }

        resolver.glob_targets(&modules, reach);
    }

    return null;
}

fn glob_targets(resolver: *const RustResolver, modules: *Modules, reach: Reach) void {
    assert(modules.count <= globs_max);
    assert(reach.module < resolver.bindings().scope_count());

    const inside = resolver.encloses(reach);

    for (resolver.globs[0..resolver.glob_count]) |glob| {
        if (glob.scope != reach.module) continue;

        const visible = inside or glob.is_public;
        if (visible) modules.append(glob.module);
    }
}

fn group_shared(resolver: *const RustResolver, options: struct { item: u32, start: u32 }) u32 {
    const context = resolver.context;

    assert(options.item < context.tokens.len);
    assert(options.start < context.tokens.len);

    const enclosing = context.pairs.enclosing_at(context.tokens[options.item].offset) orelse
        return 0;

    const close = context.pairs.partner_of(enclosing.open) orelse return 0;
    if (options.start < enclosing.open) return 0;
    if (options.start > close) return 0;

    const shared = enclosing.open + 1;

    assert(shared <= options.item);

    return shared;
}

fn is_associated(resolver: *const RustResolver, binding: u32) bool {
    assert(binding < resolver.bindings().count());

    const holder = resolver.holder_of(binding) orelse return false;
    const item = if (holder.kind() == .signature) holder.parent() orelse return false else holder;

    return switch (item.kind()) {
        .impl_item_const,
        .impl_item_fn,
        .impl_item_type,
        .trait_item_const,
        .trait_item_fn,
        .trait_item_type,
        => true,
        else => false,
    };
}

fn is_local(resolver: *const RustResolver, binding: u32) bool {
    assert(binding < resolver.bindings().count());

    return switch (resolver.bindings().at(binding).class) {
        .local, .parameter => true,
        .constant, .field, .function, .import, .method, .other, .type, .variant => false,
    };
}

fn is_public(resolver: *const RustResolver, declared: RustView) bool {
    assert(declared.kind().is_node());

    const context = resolver.context;
    const item = item_holding(declared);
    var cursor = item.token_start();

    assert(cursor < item.token_end());

    for (item.token_start()..item.token_end()) |_| {
        if (cursor >= item.token_end()) return false;

        if (context.tokens[cursor].kind == .comment) {
            cursor += 1;

            continue;
        }

        cursor = attribute_end(context, cursor) orelse break;
    }

    if (cursor >= item.token_end()) return false;
    return std.mem.eql(u8, context.text(context.tokens[cursor]), public_word);
}

fn is_same_implementor(
    resolver: *const RustResolver,
    pair: struct { left: *const Path, right: *const Path },
) bool {
    const tokens = resolver.context.tokens;

    assert(pair.left.start < tokens.len);
    assert(pair.right.start < tokens.len);

    const held = resolver.implementor_at(tokens[pair.left.start].offset) orelse return false;
    const other = resolver.implementor_at(tokens[pair.right.start].offset) orelse return false;
    return held.index() == other.index();
}

fn is_visible(resolver: *const RustResolver, binding: u32, reach: Reach) bool {
    assert(binding < resolver.bindings().count());
    assert(reach.module < resolver.bindings().scope_count());

    if (resolver.encloses(reach)) return true;

    const holder = resolver.holder_of(binding) orelse return false;
    if (holder.kind() == .variant) return true;
    return resolver.is_public(holder);
}

fn item_at(resolver: *const RustResolver, binding: u32) ?Item {
    assert(binding < resolver.bindings().count());

    const holder = resolver.holder_of(binding) orelse return null;

    const read: struct { kind: Item.Kind, view: RustView } = switch (holder.kind()) {
        .item_struct => .{ .kind = .record, .view = fields_of(holder) orelse return null },
        .item_type => .{ .kind = .alias, .view = aliased_type(holder) orelse return null },
        else => return null,
    };

    assert(read.view.index() > holder.index());

    return .{
        .kind = read.kind,
        .node = read.view.index(),
        .range = .{ .end = read.view.token_end(), .first = read.view.token_start() },
    };
}

fn item_in_macro(resolver: *const RustResolver, name: u32) ?Item {
    const context = resolver.context;

    assert(name < context.tokens.len);
    assert(context.tokens[name].kind == .identifier);

    const word = context.significant_before(name) orelse return null;

    if (std.mem.eql(u8, context.text(context.tokens[word]), type_word)) {
        const assign = resolver.type_end(name + 1, .assign) orelse return null;
        const end = resolver.type_end(assign + 1, .semicolon) orelse return null;
        return .{
            .kind = .alias,
            .node = null,
            .range = .{ .end = end, .first = assign + 1 },
        };
    }

    const open = resolver.type_end(name + 1, .fields) orelse return null;
    const close = context.pairs.partner_of(open) orelse return null;

    assert(close > open);

    return .{ .kind = .record, .node = null, .range = .{ .end = close, .first = open + 1 } };
}

fn items_bound(resolver: *const RustResolver, newest: u32) Items {
    assert(newest < resolver.bindings().count());

    const held = resolver.bindings();
    const source = resolver.context.source;
    const name = held.at(newest).name.text(source);
    var found: ?u32 = newest;
    var items: Items = .empty;

    for (0..duplicates_max) |_| {
        const binding = found orelse break;

        if (resolver.item_at(binding)) |item| items.append(&item);

        found = held.binding_older(binding, &.{ .name = name, .source = source });
    }

    return items;
}

fn items_in_macros(resolver: *const RustResolver, path: *const Path) Items {
    assert(path.count == 1);
    assert(path.start < resolver.context.tokens.len);

    const context = resolver.context;
    var items: Items = .empty;
    var nearest: u32 = 0;

    for (resolver.macro_items[0..resolver.macro_item_count]) |name| {
        if (!std.mem.eql(u8, context.text(context.tokens[name]), path.last())) continue;

        const item = resolver.item_in_macro(name) orelse continue;
        const shared = resolver.group_shared(.{ .item = name, .start = path.start });
        if (shared < nearest) continue;
        if (shared > nearest) items = .empty;

        nearest = shared;
        items.append(&item);
    }

    return items;
}

fn items_named(resolver: *const RustResolver, path: *const Path) Items {
    assert(path.count > 0);
    assert(path.start < resolver.context.tokens.len);

    if (path.count == 1) return resolver.items_in_macros(path);
    if (path.lead != .exported) return .empty;

    const name: Name = .{ .space = .type, .text = path.last() };
    const binding = resolver.entry_in(0, &name) orelse return .empty;
    if (resolver.class_of(binding) != .type) return .empty;
    return resolver.items_bound(binding);
}

fn member_of(resolver: *const RustResolver, scope: u32, name: *const Name) ?u32 {
    assert(name.text.len > 0);
    assert(scope < resolver.bindings().scope_count());

    return resolver.entry_in(scope, name) orelse resolver.entry_through_globs(scope, name);
}

fn module_above(resolver: *const RustResolver, module: u32) ?u32 {
    const held = resolver.bindings();

    assert(module < held.scope_count());

    const parent = held.scope_at(module).parent orelse return null;

    assert(parent < module);

    return resolver.module_of(parent);
}

fn module_at(resolver: *const RustResolver, start: u32) u32 {
    assert(start < resolver.context.tokens.len);
    assert(resolver.bindings().scope_count() > 0);

    return resolver.module_of(resolver.scope_at(resolver.context.tokens[start].offset));
}

fn module_of(resolver: *const RustResolver, start: u32) u32 {
    const held = resolver.bindings();

    assert(start < held.scope_count());

    var scope = start;

    for (0..held.scope_count()) |_| {
        const row = held.scope_at(scope);
        if (row.class == .module) break;

        scope = row.parent orelse break;
    }

    assert(scope <= start);

    return scope;
}

fn module_opened_by(resolver: *const RustResolver, binding: u32) ?u32 {
    assert(binding < resolver.bindings().count());

    const held = resolver.bindings();
    const holder = resolver.holder_of(binding) orelse return null;
    const scope = resolver.scope_at(held.at(binding).name.offset);
    if (held.scope_at(scope).node != holder.index()) return null;
    return scope;
}

fn path_through(resolver: *const RustResolver, path: *const Path, import: *const Import) ?Path {
    assert(import.consumed > 0);
    assert(import.consumed <= path.count);

    const holder = resolver.holder_of(import.binding) orelse return null;
    var through = resolver.use_path_of(holder) orelse return null;

    through.space = path.space;

    for (path.slice()[import.consumed..]) |name| {
        if (!through.append(name)) return null;
    }

    assert(through.count > 0);

    return through;
}

fn scope_at(resolver: *const RustResolver, offset: u32) u32 {
    assert(offset <= resolver.context.source.len);

    const held = resolver.bindings();
    var after = held.scope_count();
    var first: u32 = 0;

    for (0..@bitSizeOf(u32) + 1) |_| {
        if (first == after) break;

        const middle = first + @divTrunc(after - first, 2);
        const start = resolver.context.view(held.scope_at(middle).node).span().offset;

        if (start <= offset) {
            first = middle + 1;
        } else {
            after = middle;
        }
    }

    var scope = first -| 1;

    for (0..held.scope_count()) |_| {
        const row = held.scope_at(scope);
        const parent = row.parent orelse break;
        if (resolver.context.view(row.node).span().end() > offset) break;

        assert(parent < scope);

        scope = parent;
    }

    return scope;
}

fn scope_of_self_at(resolver: *const RustResolver, offset: u32) ?u32 {
    const held = resolver.bindings();

    assert(offset <= resolver.context.source.len);

    var scope = resolver.scope_at(offset);

    for (0..held.scope_count()) |_| {
        const row = held.scope_at(scope);

        switch (resolver.context.view(row.node).rust.kind()) {
            .item_impl, .item_trait => return scope,
            else => {},
        }

        scope = row.parent orelse return null;
    }

    return null;
}

fn step_along(resolver: *const RustResolver, path: *const Path) Step {
    assert(path.count > 0);
    assert(path.start < resolver.context.tokens.len);

    if (path.lead == .absolute) return .foreign;

    const scope = resolver.scope_at(resolver.context.tokens[path.start].offset);
    var module: ?u32 = null;

    for (path.slice(), 1..) |text, consumed| {
        if (std.meta.stringToEnum(Root, text)) |root| {
            const held = module orelse resolver.module_of(scope);

            module = switch (root) {
                .crate => resolver.crate_root(path, @intCast(consumed)) orelse return .foreign,
                .self => held,
                .super => resolver.module_above(held) orelse return .foreign,
            };

            continue;
        }

        const name: Name = .{
            .space = if (consumed == path.count) path.space else .type,
            .text = text,
        };

        const found = if (module) |held|
            resolver.member_of(held, &name)
        else
            resolver.visible_from(scope, &name);

        const binding = found orelse return .foreign;

        switch (resolver.class_of(binding)) {
            .import => return .{
                .import = .{ .binding = binding, .consumed = @intCast(consumed) },
            },
            .module => module = resolver.module_opened_by(binding) orelse return .foreign,
            .type => {
                if (consumed == path.count) return .{ .declared = binding };
                return .{ .member = .{ .binding = binding, .name = path.names[consumed] } };
            },
            .value => return .{ .value = binding },
        }
    }

    return .{ .module = module.? };
}

fn type_end(resolver: *const RustResolver, start: u32, stop: Stop) ?u32 {
    const context = resolver.context;

    assert(start <= context.tokens.len);

    var angles: u32 = 0;
    var cursor = start;

    for (context.tokens[start..]) |_| {
        if (cursor >= context.tokens.len) return null;

        const token = context.tokens[cursor];
        const text = context.text(token);

        if (token.kind == .punctuation) angles -|= leading_count(text, '>');

        const stops = angles == 0 and stops_at(token, text, stop);
        if (stops) return cursor;
        if (token.is_punctuation(.semicolon)) return null;
        if (token.closes_a_group_or_block()) return null;

        if (token.kind == .punctuation) angles += leading_count(text, '<');

        if (token.opens_a_group_or_block()) {
            cursor = context.pairs.partner_of(cursor) orelse return null;
        }

        cursor += 1;
    }

    return null;
}

pub fn child_typed(parent: RustView) ?RustView {
    assert(parent.kind().is_node());

    var children = parent.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse return null;
        if (child.kind() == .where_clause) continue;
        if (child.kind().category() == .type) return child;
    }

    return null;
}

fn use_path_of(resolver: *const RustResolver, leaf: RustView) ?Path {
    const context = resolver.context;

    assert(leaf.token_start() < context.tokens.len);

    var path: Path = .at(leaf.token_start(), .relative);
    var current = leaf;
    var outermost = leaf.token_start();

    for (0..use_levels_max) |_| {
        const segment = switch (current.kind()) {
            .item_extern_crate, .use_name, .use_path, .use_rename => current.child_first_of(.ident),
            .use_glob, .use_group => null,
            else => break,
        };

        if (segment) |held| {
            const name = held.text(context.source);
            const repeats = path.count == 0 and std.mem.eql(u8, name, self_name) and
                current.kind() != .use_path;

            if (!repeats) {
                if (!path.append(name)) return null;

                outermost = held.token_start();
            }
        }

        current = current.parent() orelse break;
    } else return null;

    if (path.count == 0) return null;

    std.mem.reverse([]const u8, path.names[0..path.count]);
    path.lead = lead_of(context, outermost);

    return path;
}

fn variants_of(resolver: *const RustResolver, binding: u32) ?u32 {
    assert(binding < resolver.bindings().count());

    const holder = resolver.holder_of(binding) orelse return null;
    if (holder.kind() != .item_enum) return null;
    return resolver.module_opened_by(binding);
}

fn visible_from(resolver: *const RustResolver, start: u32, name: *const Name) ?u32 {
    const held = resolver.bindings();

    assert(name.text.len > 0);
    assert(start < held.scope_count());

    var scope = start;

    for (0..held.scope_count()) |_| {
        if (resolver.member_of(scope, name)) |binding| {
            if (!resolver.is_associated(binding)) return binding;
        }

        const row = held.scope_at(scope);
        if (row.class == .module) return null;

        scope = row.parent orelse return null;
    }

    return null;
}
