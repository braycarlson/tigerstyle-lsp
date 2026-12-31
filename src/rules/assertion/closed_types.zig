const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const testing = @import("../testing.zig");
const assert_parameters = @import("assert_parameters.zig");
const remote_domains = @import("remote_domains.zig");
const Context = @import("../context.zig");
const Imports = @import("../../linter.zig").Imports;
const NamedNodes = @import("../../linter.zig").NamedNodes;
const Front = scylla.Front;
const Function = scylla.View.Function;
const Parameter = scylla.View.Parameter;
const Span = scylla.Span;
const View = scylla.View;

const Origin = enum {
    local,
    remote,
};

const Item = struct {
    optional: bool,
    origin: Origin,
    scope: u32,
    text: []const u8,
};

const Cursor = struct {
    calling: bool,
    declaration: u32,
    origin: Origin,
    pending: Path,
};

const Step = union(enum) {
    advance,
    closed,
    deferred,
    expand: u32,
    open,
};

const Deferred = struct {
    from: [deferred_bytes_max]u8,
    from_length: u32,
    optional: bool,
    path: Path,
    specifier: [deferred_bytes_max]u8,
    specifier_length: u32,
};

const Fielded = enum {
    members,
    payloads,
};

const Held = struct {
    front: *const Front,
    nodes: *const NamedNodes,
    path: []const u8,
    source: []const u8,

    fn local_of(context: *const Context) Held {
        assert(context.front.node_count() > 0);
        assert(context.source.len <= std.math.maxInt(u32));

        return .{
            .front = context.front,
            .nodes = context.nodes(),
            .path = context.path,
            .source = context.source,
        };
    }

    fn remote_of(opened: *const Imports.File) Held {
        assert(opened.front.node_count() > 0);
        assert(opened.path.len > 0);

        return .{
            .front = opened.front,
            .nodes = opened.nodes(),
            .path = opened.path,
            .source = opened.source,
        };
    }
};

const Import = struct {
    specifier: []const u8,
    spelled: []const u8,
};

const Path = struct {
    bytes: [path_bytes_max]u8,
    length: u32,

    fn joined(path: *Path, options: *const struct { head: []const u8, tail: []const u8 }) bool {
        assert(is_name_path(options.head));
        if (options.tail.len > 0) assert(is_name_path(options.tail));

        const separator_length: usize = if (options.tail.len > 0) 1 else 0;
        const total = options.head.len + separator_length + options.tail.len;
        if (total > path_bytes_max) return false;

        @memcpy(path.bytes[0..options.head.len], options.head);

        if (separator_length > 0) path.bytes[options.head.len] = '.';

        @memcpy(
            path.bytes[options.head.len + separator_length ..][0..options.tail.len],
            options.tail,
        );

        path.length = @intCast(total);

        assert(path.length == total);
        assert(is_name_path(path.bytes[0..path.length]));

        return true;
    }

    fn spliced(path: *Path, options: *const struct { head: []const u8, tail: []const u8 }) bool {
        if (options.head.len > 0) assert(is_name_path(options.head));
        if (options.tail.len > 0) assert(is_name_path(options.tail));

        if (options.head.len > 0) {
            return path.joined(&.{ .head = options.head, .tail = options.tail });
        }

        if (options.tail.len == 0) return false;
        return path.joined(&.{ .head = options.tail, .tail = "" });
    }

    fn first(path: *const Path) []const u8 {
        assert(path.length > 0);
        assert(path.length <= path_bytes_max);

        const text = path.bytes[0..path.length];
        const dot = std.mem.findScalar(u8, text, '.') orelse return text;

        assert(dot > 0);

        return text[0..dot];
    }

    fn rest(path: *const Path) []const u8 {
        assert(path.length > 0);
        assert(path.length <= path_bytes_max);

        const text = path.bytes[0..path.length];
        const dot = std.mem.findScalar(u8, text, '.') orelse return "";

        assert(dot + 1 < text.len);

        return text[dot + 1 ..];
    }
};

const Source = struct {
    data: []const u8,
    name: []const u8,
};

const Walk = struct {
    context: *const Context,
    count: u32,
    deferred_count: u32,
    deferreds: [deferred_count_max]Deferred,
    items: [item_count_max]Item,
    packages: *remote_domains.Packages,

    fn push(walk: *Walk, item: *const Item) bool {
        assert(walk.count <= item_count_max);
        assert(item.text.len <= walk.source_of(item.origin).len);

        if (walk.count == item_count_max) return false;

        walk.items[walk.count] = item.*;
        walk.count += 1;

        return true;
    }

    fn pop(walk: *Walk) ?Item {
        assert(walk.count <= item_count_max);

        if (walk.count == 0) return null;

        walk.count -= 1;

        return walk.items[walk.count];
    }

    fn source_of(walk: *const Walk, origin: Origin) []const u8 {
        const held = walk.file(origin) orelse return "";

        return held.source;
    }

    fn file(walk: *const Walk, origin: Origin) ?Held {
        const context = walk.context;

        switch (origin) {
            .local => return .local_of(context),
            .remote => {
                const imports = context.imports orelse return null;
                const opened = imports.current() orelse return null;

                return .remote_of(&opened);
            },
        }
    }

    fn deferred_push(
        walk: *Walk,
        item: *const Item,
        cursor: *const Cursor,
        path: *const Path,
        import: *const Import,
    ) Step {
        assert(item.origin == .remote);
        assert(cursor.origin == .remote);
        assert(walk.deferred_count <= deferred_count_max);

        if (cursor.calling) return .open;
        if (walk.deferred_count == deferred_count_max) return .open;

        const from = walk.file(cursor.origin) orelse return .open;
        const suffix = import_suffix(import.spelled) orelse return .open;
        if (from.path.len > deferred_bytes_max) return .open;
        if (import.specifier.len > deferred_bytes_max) return .open;

        if (suffix.len > 0) {
            if (!is_name_path(suffix)) return .open;
        }

        const request = &walk.deferreds[walk.deferred_count];

        request.path.length = 0;

        if (suffix.len + path.rest().len > 0) {
            if (!request.path.spliced(&.{ .head = suffix, .tail = path.rest() })) return .open;
        }

        @memcpy(request.from[0..from.path.len], from.path);
        @memcpy(request.specifier[0..import.specifier.len], import.specifier);
        request.from_length = @intCast(from.path.len);
        request.optional = item.optional;
        request.specifier_length = @intCast(import.specifier.len);
        walk.deferred_count += 1;

        return .deferred;
    }

    fn deferred_settled(walk: *Walk) ?bool {
        assert(walk.count == 0);
        assert(walk.deferred_count <= deferred_count_max);

        if (walk.deferred_count == 0) return null;

        walk.deferred_count -= 1;

        const request = &walk.deferreds[walk.deferred_count];
        const imports = walk.context.imports orelse return false;
        var from_bytes: [deferred_bytes_max]u8 = undefined;
        var from_length: u32 = request.from_length;
        var specifier_bytes: [deferred_bytes_max]u8 = undefined;
        var specifier_length: u32 = request.specifier_length;
        var path = request.path;

        @memcpy(from_bytes[0..from_length], request.from[0..from_length]);
        @memcpy(specifier_bytes[0..specifier_length], request.specifier[0..specifier_length]);

        hops_follow(
            imports,
            &.{
                .from_bytes = &from_bytes,
                .from_length = &from_length,
                .specifier_bytes = &specifier_bytes,
                .specifier_length = &specifier_length,
            },
            &path,
        );

        const opening: Imports.Opening = .{
            .from = from_bytes[0..from_length],
            .specifier = specifier_bytes[0..specifier_length],
        };

        const opened = open_translated(imports, walk.packages, &opening) orelse return false;
        if (path.length == 0) return walk.expanded(.remote, root_node);

        const item: Item = .{
            .optional = request.optional,
            .origin = .remote,
            .scope = root_node,
            .text = "",
        };

        var cursor: Cursor = .{
            .calling = false,
            .declaration = member_lookup(&opened, root_node, path.first()) orelse return false,
            .origin = .remote,
            .pending = undefined,
        };

        return walk.cursor_resolved(&item, &cursor, &path);
    }

    fn settled(walk: *Walk, item: *const Item) bool {
        const text = unparenthesised(scan.trim_ascii(item.text));

        assert(text.len <= item.text.len);

        if (text.len == 0) return false;
        if (scan.word_in(&closed_words, text)) return true;
        if (text[0] == pointer_marker) return true;
        if (is_error_set_literal(text)) return true;
        if (merges_error_sets(text)) return true;

        if (error_union_bang(text)) |bang| {
            var payload = item.*;

            payload.text = text[bang + 1 ..];

            return walk.push(&payload);
        }

        if (std.mem.eql(u8, text, this_call)) return walk.this_expanded(item);
        if (declares_a_container(text)) return walk.inline_expanded(item, text);

        if (import_specifier(text)) |specifier| {
            return walk.direct_import_resolved(item, &.{ .specifier = specifier, .spelled = text });
        }

        if (!is_name_path(text)) return false;

        return walk.resolved(item, text);
    }

    fn direct_import_resolved(walk: *Walk, item: *const Item, import: *const Import) bool {
        assert(import.specifier.len > 0);
        assert(import.spelled.len > import.specifier.len);

        const suffix = import_suffix(import.spelled) orelse return false;

        if (suffix.len > 0) {
            if (!is_name_path(suffix)) return false;
        }

        var path: Path = undefined;
        if (!path.joined(&.{ .head = "_", .tail = "" })) return false;

        var cursor: Cursor = .{
            .calling = false,
            .declaration = item.scope,
            .origin = item.origin,
            .pending = undefined,
        };

        return switch (walk.imported(item, &cursor, &path, import)) {
            .advance => walk.cursor_resolved(item, &cursor, &path),
            .closed => true,
            .deferred => true,
            .expand => |container| walk.expanded(cursor.origin, container),
            .open => false,
        };
    }

    fn inline_expanded(walk: *Walk, item: *const Item, text: []const u8) bool {
        assert(text.len > 0);

        const held = walk.file(item.origin) orelse return false;
        const offset = offset_in(&.{ .source = held.source, .text = text }) orelse return false;
        const extent: Span = .{ .length = @intCast(text.len), .offset = offset };

        for (held.front.nodes_in(.@"struct", extent)) |position| {
            const node = held.front.view(position) orelse continue;
            if (node.span().end() == extent.end()) return walk.expanded(item.origin, position);
        }

        return false;
    }

    fn this_expanded(walk: *Walk, item: *const Item) bool {
        assert(item.text.len > 0);

        const held = walk.file(item.origin) orelse return false;
        const node = held.front.view(item.scope) orelse return false;
        const container = this_container(node) orelse return false;

        return walk.expanded(item.origin, container.index());
    }

    fn resolved(walk: *Walk, item: *const Item, text: []const u8) bool {
        assert(text.len > 0);
        assert(is_name_path(text));

        var path: Path = undefined;
        if (!path.joined(&.{ .head = text, .tail = "" })) return false;

        const start = walk.file(item.origin) orelse return false;

        const declaration = scoped_lookup(&start, item.scope, path.first()) orelse {
            return walk.constrained_enum(item, text);
        };

        var cursor: Cursor = .{
            .calling = false,
            .declaration = declaration,
            .origin = item.origin,
            .pending = undefined,
        };

        return walk.cursor_resolved(item, &cursor, &path);
    }

    fn cursor_resolved(walk: *Walk, item: *const Item, cursor: *Cursor, path: *Path) bool {
        assert(path.length > 0);
        if (item.origin == .remote) assert(cursor.origin == .remote);

        for (0..resolution_step_max) |_| {
            switch (walk.step(item, cursor, path)) {
                .advance => continue,
                .closed => return !cursor.calling,
                .deferred => return true,
                .expand => |container| {
                    if (cursor.calling) return false;
                    return walk.expanded(cursor.origin, container);
                },
                .open => return false,
            }
        }

        return false;
    }

    fn constrained_enum(walk: *const Walk, item: *const Item, text: []const u8) bool {
        assert(is_name_path(text));

        if (item.origin != .local) return false;

        const context = walk.context;
        const dot = std.mem.findScalar(u8, text, '.') orelse text.len;
        const head = text[0..dot];
        const generic = type_parameter_owner(context, item.scope, head) orelse return false;
        const body = generic.body() orelse return false;

        if (constrains_an_enum(&.{ .body = body.text(context.source), .path = text })) return true;
        return constrained_by_a_call(context, body, text);
    }

    fn payload_pushed(walk: *Walk, cursor: *const Cursor, text: []const u8) Step {
        assert(walk.count <= item_count_max);
        assert(text.len <= walk.source_of(cursor.origin).len);

        const payload: Item = .{
            .optional = false,
            .origin = cursor.origin,
            .scope = cursor.declaration,
            .text = text,
        };

        return if (walk.push(&payload)) .closed else .open;
    }

    fn step(walk: *Walk, item: *const Item, cursor: *Cursor, path: *Path) Step {
        assert(path.length > 0);
        if (item.origin == .remote) assert(cursor.origin == .remote);

        const held = walk.file(cursor.origin) orelse return .open;
        const node = held.front.view(cursor.declaration) orelse return .open;
        if (node.as_function() != null) return returned(&held, cursor, path, node);

        const declaration = node.as_declaration() orelse return .open;
        const value = declaration.value() orelse return .open;
        const spelled = scan.trim_ascii(value.text(held.source));
        const rest = path.rest();

        if (import_specifier(spelled)) |specifier| {
            const import: Import = .{ .specifier = specifier, .spelled = spelled };

            walk.hop_record(&held, node, cursor, path, &import);

            return walk.imported(item, cursor, path, &import);
        }

        if (is_name_path(spelled)) {
            if (rest.len == 0) {
                if (walk.names_a_valueless_type(spelled)) return .closed;
            }

            return aliased(&held, cursor, path, spelled);
        }

        if (is_error_set_literal(spelled)) return if (rest.len == 0) .closed else .open;
        if (builds_a_closed_enum(spelled)) return if (rest.len == 0) .closed else .open;

        if (walk.names_a_pointer_or_function(spelled)) {
            if (item.optional) {
                if (!walk.names_a_function(spelled)) return .open;
            }

            return if (rest.len == 0) .closed else .open;
        }

        if (std.mem.eql(u8, spelled, this_call)) return this_resolved(&held, cursor, path, node);
        if (value.as_call() != null) return called(&held, cursor, path, spelled);

        if (value.as_container() == null) {
            if (rest.len == 0) {
                if (error_union_bang(spelled)) |bang| {
                    return walk.payload_pushed(cursor, spelled[bang + 1 ..]);
                }
            }

            if (!merges_error_sets(spelled)) return .open;
            return if (rest.len == 0) .closed else .open;
        }

        if (rest.len == 0) return .{ .expand = value.index() };

        var next: Path = undefined;
        if (!next.joined(&.{ .head = rest, .tail = "" })) return .open;

        path.* = next;
        cursor.declaration = member_lookup(&held, value.index(), path.first()) orelse return .open;

        return .advance;
    }

    fn names_a_valueless_type(walk: *const Walk, spelled: []const u8) bool {
        assert(spelled.len > 0);
        assert(walk.context.front.language == .zig);

        if (scan.word_in(&closed_words, spelled)) return true;
        if (!std.mem.startsWith(u8, spelled, "std.")) return false;
        return scan.word_listed(walk.context.conventions.parameter_valueless_types, spelled);
    }

    fn names_a_pointer_or_function(walk: *const Walk, spelled: []const u8) bool {
        assert(spelled.len > 0);

        if (spelled[0] == pointer_marker) return true;
        return walk.names_a_function(spelled);
    }

    fn names_a_function(walk: *const Walk, spelled: []const u8) bool {
        assert(spelled.len > 0);

        const markers = walk.context.conventions.callback_markers;
        const pointee = if (spelled[0] == pointer_marker) spelled[1..] else spelled;
        const target = std.mem.cutPrefix(u8, pointee, const_qualifier) orelse pointee;

        assert(markers.len > 0);
        assert(target.len <= spelled.len);

        for (markers) |marker| {
            assert(marker.len > 0);

            if (std.mem.startsWith(u8, target, marker)) return true;
        }

        return false;
    }

    fn hop_record(
        walk: *Walk,
        held: *const Held,
        node: View,
        cursor: *const Cursor,
        path: *const Path,
        import: *const Import,
    ) void {
        assert(node.span().end() <= held.source.len);
        assert(path.length > 0);
        assert(import.specifier.len > 0);

        if (cursor.origin != .remote) return;
        if (cursor.calling) return;
        if (!std.mem.endsWith(u8, import.specifier, zig_extension)) return;

        const parent = node.parent() orelse return;
        if (parent.parent() != null) return;

        const suffix = import_suffix(import.spelled) orelse return;

        if (suffix.len > 0) {
            if (!is_name_path(suffix)) return;
        }

        const imports = walk.context.imports orelse return;

        imports.hop_put(
            &.{ .member = path.first(), .path = held.path },
            &.{ .specifier = import.specifier, .suffix = suffix },
        );
    }

    fn imported(
        walk: *Walk,
        item: *const Item,
        cursor: *Cursor,
        path: *Path,
        import: *const Import,
    ) Step {
        assert(import.specifier.len > 0);
        assert(import.spelled.len > import.specifier.len);
        assert(path.length > 0);

        if (!std.mem.endsWith(u8, import.specifier, zig_extension)) {
            const source = walk.source_of(item.origin);
            const spelled = unparenthesised(scan.trim_ascii(item.text));

            if (spelled_as_error_set(&.{ .source = source, .text = spelled })) return .closed;
            if (!walk.package_found(cursor, import.specifier)) return .open;
        }

        if (item.origin == .remote) return walk.deferred_push(item, cursor, path, import);

        const imports = walk.context.imports orelse return .open;
        const from = walk.file(cursor.origin) orelse return .open;
        const suffix = import_suffix(import.spelled) orelse return .open;

        if (suffix.len > 0) {
            if (!is_name_path(suffix)) return .open;
        }

        var next: Path = .{ .bytes = undefined, .length = 0 };

        if (suffix.len + path.rest().len > 0) {
            if (!next.spliced(&.{ .head = suffix, .tail = path.rest() })) return .open;
        }

        const opened = open_imported(
            imports,
            &.{
                .calling = cursor.calling,
                .from = from.path,
                .packages = walk.packages,
                .specifier = import.specifier,
            },
            &next,
        ) orelse return .open;

        if (next.length == 0) {
            cursor.origin = .remote;

            return .{ .expand = root_node };
        }

        path.* = next;
        cursor.origin = .remote;
        cursor.declaration = member_lookup(&opened, root_node, path.first()) orelse return .open;

        return .advance;
    }

    fn package_found(walk: *Walk, cursor: *const Cursor, specifier: []const u8) bool {
        assert(specifier.len > 0);

        const imports = walk.context.imports orelse return false;
        const from = walk.file(cursor.origin) orelse return false;
        var translated: [remote_domains.specifier_bytes_max]u8 = undefined;
        const opening: Imports.Opening = .{ .from = from.path, .specifier = specifier };
        const packages = walk.packages;

        return remote_domains.package_specifier(imports, packages, &opening, &translated) != null;
    }

    fn expanded(walk: *Walk, origin: Origin, container: u32) bool {
        const held = walk.file(origin) orelse return false;

        assert(container < held.front.node_count());

        const node = held.front.view(container) orelse return false;
        if (node.parent() == null) return walk.root_fields_pushed(origin, node);

        const text = node.text(held.source);
        const brace = std.mem.findScalar(u8, text, '{') orelse return false;
        const header = text[0..brace];

        assert(brace < text.len);

        if (scan.find_word(&.{ .haystack = header, .name = union_word })) {
            if (std.mem.findScalar(u8, header, '(') == null) return false;
            return walk.fields_pushed(origin, node, .payloads);
        }

        if (scan.find_word(&.{ .haystack = header, .name = enum_word })) {
            return closed_enum(&held, node);
        }

        if (scan.find_word(&.{ .haystack = header, .name = struct_word })) {
            return walk.fields_pushed(origin, node, .members);
        }

        return false;
    }

    fn root_fields_pushed(walk: *Walk, origin: Origin, root: View) bool {
        const held = walk.file(origin) orelse return false;

        assert(root.parent() == null);
        assert(root.span().end() <= held.source.len);

        var declarations = root.children_of(.declaration);

        for (0..declarations.remaining) |_| {
            const declaration = declarations.next() orelse break;
            const member = declaration.as_field() orelse continue;
            const typed = member.type_of() orelse return false;

            const pushed: Item = .{
                .optional = false,
                .origin = origin,
                .scope = root.index(),
                .text = typed.text(held.source),
            };

            if (!walk.push(&pushed)) return false;
        }

        return true;
    }

    fn fields_pushed(walk: *Walk, origin: Origin, node: View, fielded: Fielded) bool {
        const held = walk.file(origin) orelse return false;

        assert(node.span().end() <= held.source.len);

        const container = node.as_container() orelse return false;
        var fields = container.fields();

        for (0..fields.remaining) |_| {
            const field = fields.next() orelse break;
            const declared = if (field.as_field()) |member| member.type_of() else null;

            if (fielded == .payloads) {
                if (std.mem.findScalar(u8, field.text(held.source), ':') == null) continue;
            }

            const typed = if (declared) |held_type|
                held_type.text(held.source)
            else
                tuple_field_type(field.text(held.source)) orelse return false;

            const pushed: Item = .{
                .optional = false,
                .origin = origin,
                .scope = node.index(),
                .text = typed,
            };

            if (!walk.push(&pushed)) return false;
        }

        return true;
    }
};

pub const Cache = struct {
    entries: [cache_slot_count]Entry,
    packages: remote_domains.Packages,

    const Entry = struct {
        occupied: bool,
        optional: bool,
        result: bool,
        scope: u32,
        text: []const u8,
    };

    const Key = struct {
        optional: bool,
        scope: u32,
        text: []const u8,
    };

    pub fn init(cache: *Cache) void {
        for (&cache.entries) |*entry| entry.occupied = false;

        cache.packages.init();

        assert(!cache.entries[0].occupied);
        assert(!cache.entries[cache_slot_count - 1].occupied);
    }

    fn hash_of(key: *const Key) u64 {
        assert(key.text.len > 0);

        var hasher = std.hash.Fnv1a_64.init();
        const optional_byte: u8 = @intFromBool(key.optional);

        hasher.update(std.mem.asBytes(&key.scope));
        hasher.update(&.{optional_byte});
        hasher.update(key.text);

        return hasher.final();
    }

    fn matches(entry: *const Entry, key: *const Key) bool {
        assert(entry.occupied);
        assert(key.text.len > 0);

        if (entry.scope != key.scope) return false;
        if (entry.optional != key.optional) return false;
        return std.mem.eql(u8, entry.text, key.text);
    }

    fn get(cache: *const Cache, key: *const Key) ?bool {
        assert(key.text.len > 0);

        const base: u32 = @intCast(hash_of(key) % cache_slot_count);

        for (0..cache_probe_max) |step| {
            const slot: u32 = (base + @as(u32, @intCast(step))) % cache_slot_count;
            const entry = &cache.entries[slot];
            if (!entry.occupied) return null;
            if (matches(entry, key)) return entry.result;
        }

        return null;
    }

    fn put(cache: *Cache, key: *const Key, result: bool) void {
        assert(key.text.len > 0);

        const base: u32 = @intCast(hash_of(key) % cache_slot_count);

        for (0..cache_probe_max) |step| {
            const slot: u32 = (base + @as(u32, @intCast(step))) % cache_slot_count;
            const entry = &cache.entries[slot];

            if (entry.occupied) {
                if (matches(entry, key)) {
                    entry.result = result;

                    return;
                }

                continue;
            }

            entry.* = .{
                .occupied = true,
                .optional = key.optional,
                .result = result,
                .scope = key.scope,
                .text = key.text,
            };

            return;
        }
    }
};

const CheckedEntry = struct {
    optional: bool,
    text: []const u8,
};

const cache_probe_max: u32 = 8;
const cache_slot_count: u32 = 512;
const closed_enum_builders = [_][]const u8{ "std.meta.DeclEnum(", "std.meta.FieldEnum(" };
const closed_words = [_][]const u8{ "anyerror", "bool", "noreturn", "void" };
const compile_error_call = "@compileError(";
const comptime_word = "comptime";
const const_qualifier = "const ";

const container_words = [_][]const u8{
    "enum",
    "extern struct",
    "extern union",
    "packed struct",
    "packed union",
    "struct",
    "union",
};

const deferred_bytes_max: u32 = 512;
const deferred_count_max: u32 = 4;
const enum_assertion_close = ") == .@\"enum\")";
const enum_assertion_open = "assert(@typeInfo(";
const enum_guard_close = ") != .@\"enum\")";
const enum_guard_open = "if (@typeInfo(";
const enum_word = "enum";
const error_merge = "||";
const error_word = "error";
const import_call = "@import(";
const item_count_max: u32 = 64;
const non_exhaustive_name = "_";
const optional_marker = '?';
const parameter_count_max = scylla.limits.parameter_count_max;
const parenthesis_depth_max: u32 = 4;
const path_bytes_max: u32 = 256;
const pointer_marker = '*';
const resolution_step_max: u32 = 32;
const root_node: u32 = 0;
const scope_depth_max = scylla.limits.parse_depth_max;
const step_count_max: u32 = 256;
const struct_word = "struct";
const this_call = "@This()";
const type_word = "type";
const union_word = "union";
const zig_extension = ".zig";
const imported_deep = "pub const Deep = enum { first, second };\n";

const imported_kinds = "pub const Mode = enum { off, on };\n" ++
    "pub const Open = enum(u8) { off, _ };\n" ++
    "pub const Failure = error{Truncated};\n" ++
    "pub const Kind = union(enum) {\n    word,\n    mode: Mode,\n};\n" ++
    "pub const Sized = union(enum) {\n    count: u32,\n};\n" ++
    "pub const Index = struct {\n    pub const Encoding = enum { utf8, utf16 };\n};\n" ++
    "pub const Deep = @import(\"deep.zig\").Deep;\n" ++
    "pub const Standard = @import(\"std\").lang.Optimize;\n";

const imported_main = "const kinds = @import(\"kinds.zig\");\n" ++
    "const Mode = kinds.Mode;\n" ++
    "const Encoding = @import(\"kinds.zig\").Index.Encoding;\n\n" ++
    "fn moded(mode: Mode) void {\n    work(mode);\n}\n\n" ++
    "fn kinded(kind: kinds.Kind) void {\n    work(kind);\n}\n\n" ++
    "fn failed(err: kinds.Failure) void {\n    work(err);\n}\n\n" ++
    "fn encoded(encoding: Encoding) void {\n    work(encoding);\n}\n\n" ++
    "fn opened(value: kinds.Open) void {\n    work(value);\n}\n\n" ++
    "fn sized(held: kinds.Sized) void {\n    work(held);\n}\n\n" ++
    "fn concluded(outcome: kinds.Failure!void) void {\n    work(outcome);\n}\n\n" ++
    "fn deepened(deep: kinds.Deep) void {\n    work(deep);\n}\n\n" ++
    "fn standard(mode: kinds.Standard) void {\n    work(mode);\n}\n";

const imported_interface = "pub const Listener = *const fn (*anyopaque) void;\n" ++
    "pub const Handle = *opaque {};\n" ++
    "pub const Bytes = []const u8;\n";

const imported_listening = "const interface = @import(\"interface.zig\");\n" ++
    "const Listener = interface.Listener;\n\n" ++
    "fn watch(listener: Listener) void {\n    work(listener);\n}\n\n" ++
    "fn show(handle: interface.Handle) void {\n    work(handle);\n}\n\n" ++
    "fn maybe(listener: ?Listener) void {\n    work(listener);\n}\n";

const imported_reading = "const interface = @import(\"interface.zig\");\n\n" ++
    "fn maybe(handle: ?interface.Handle) void {\n    work(handle);\n}\n\n" ++
    "fn read(bytes: interface.Bytes) void {\n    work(bytes);\n}\n";

const imported_ui = "pub const menu = @import(\"menu.zig\");\n";

const imported_menu = "pub fn MenuType(comptime Platform: type) type {\n    return struct {\n" ++
    "        platform: *Platform,\n\n        pub const Item = struct {\n" ++
    "            pub const Owned = struct {\n                value: Platform.Value,\n" ++
    "            };\n\n            pub const Sized = struct {\n                count: u32,\n" ++
    "            };\n\n            pub const Toggle = struct {\n" ++
    "                checked: bool = false,\n            };\n        };\n\n" ++
    "        pub fn count(menu: *const @This()) u32 {\n" ++
    "            return menu.platform.count();\n        }\n    };\n}\n\n" ++
    "pub fn SplitType(comptime wide: bool) type {\n" ++
    "    if (wide) return struct { flag: bool };\n\n    return struct { flag: bool };\n}\n";

const imported_toggling = "const menu_module = @import(\"ui.zig\").menu;\n\n" ++
    "const Local = LocalType(u8);\n\n" ++
    "fn LocalType(comptime T: type) type {\n    return struct {\n        value: T,\n\n" ++
    "        pub const Mode = enum { off, on };\n    };\n}\n\n" ++
    "fn moded(mode: Local.Mode) void {\n    work(mode);\n}\n\n" ++
    "pub fn BuilderType(comptime Platform: type) type {\n    return struct {\n" ++
    "        const Menu = menu_module.MenuType(Platform);\n\n" ++
    "        pub fn toggle(options: Menu.Item.Toggle) void {\n" ++
    "            work(options);\n        }\n    };\n}\n";

const imported_sizing = "const menu_module = @import(\"ui.zig\").menu;\n\n" ++
    "const Split = menu_module.SplitType(true);\n\n" ++
    "fn split(options: Split) void {\n    work(options);\n}\n\n" ++
    "pub fn BuilderType(comptime Platform: type) type {\n    return struct {\n" ++
    "        const Menu = menu_module.MenuType(Platform);\n\n" ++
    "        pub fn sized(options: Menu.Item.Sized) void {\n" ++
    "            work(options);\n        }\n\n" ++
    "        pub fn owned(options: Menu.Item.Owned) void {\n" ++
    "            work(options);\n        }\n    };\n}\n";

const imported_flags = "flag: bool,\nmode: Mode,\n\npub const Mode = enum { off, on };\n";
const imported_counter = "count: u32,\n";
const imported_lexing = "pub const Punctuation = enum(u8) { comma, dot };\n" ++
    "pub const Open = enum(u8) { comma, _ };\n";

const imported_token = "const lexing = @import(\"lexing.zig\");\n\n" ++
    "pub const Punctuation = lexing.Punctuation;\n" ++
    "pub const Keyword = enum(u8) { const_word, fn_word };\n\n" ++
    "pub const Kind = union(enum) {\n    identifier,\n    keyword: Keyword,\n" ++
    "    punctuation: Punctuation,\n};\n\n" ++
    "pub const Wide = union(enum) {\n    open: lexing.Open,\n};\n";

const imported_lexer = "const Token = @import(\"token.zig\");\n\n" ++
    "fn counted(kind: Token.Kind) void {\n    work(kind);\n}\n\n" ++
    "fn widened(wide: Token.Wide) void {\n    work(wide);\n}\n";

const imported_holding = "const Counter = @import(\"counter.zig\");\n" ++
    "const Flags = @import(\"flags.zig\");\n\n" ++
    "fn flagged(flags: Flags) void {\n    work(flags);\n}\n\n" ++
    "fn counted(counter: Counter) void {\n    work(counter);\n}\n";

pub fn names_a_closed_type(
    context: *const Context,
    function: Function,
    parameter: Parameter,
    text: []const u8,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(parameter.span.end() <= context.source.len);
    assert(text.len <= context.source.len);

    const checked = checked_entry(context, function, parameter, text) orelse return false;
    const index = function.view.index();
    var spare: remote_domains.Packages = undefined;

    spare.init();

    return walk_closed_type(context, &spare, index, checked.text, checked.optional);
}

pub fn names_a_closed_type_cached(
    context: *const Context,
    cache: *Cache,
    function: Function,
    parameter: Parameter,
    text: []const u8,
) bool {
    assert(function.view.span().end() <= context.source.len);
    assert(parameter.span.end() <= context.source.len);
    assert(text.len <= context.source.len);

    const checked = checked_entry(context, function, parameter, text) orelse return false;
    const index = function.view.index();

    const key = cache_key_of(context, function.view, checked.text, checked.optional) orelse {
        return walk_closed_type(context, &cache.packages, index, checked.text, checked.optional);
    };

    if (cache.get(&key)) |result| return result;

    const result = walk_closed_type(
        context,
        &cache.packages,
        index,
        checked.text,
        checked.optional,
    );

    cache.put(&key, result);

    return result;
}

fn checked_entry(
    context: *const Context,
    function: Function,
    parameter: Parameter,
    text: []const u8,
) ?CheckedEntry {
    assert(function.view.span().end() <= context.source.len);
    assert(parameter.span.end() <= context.source.len);
    assert(text.len <= context.source.len);

    if (context.front.language != .zig) return null;
    if (text.len == 0) return null;

    const entry = optional_child(text) orelse text;
    const optional = entry.len < text.len;

    if (optional) {
        if (remote_domains.forces_an_optional(context, function, parameter)) return null;
    }

    return .{
        .optional = optional,
        .text = entry,
    };
}

fn cache_key_of(
    context: *const Context,
    view: View,
    entry: []const u8,
    optional: bool,
) ?Cache.Key {
    assert(entry.len > 0);
    assert(view.span().end() <= context.source.len);

    if (std.mem.findScalar(u8, entry, '{') != null) return null;
    if (enclosing_has_type_parameter(context, view)) return null;

    return .{
        .optional = optional,
        .scope = enclosing_scope(view),
        .text = entry,
    };
}

fn walk_closed_type(
    context: *const Context,
    packages: *remote_domains.Packages,
    scope: u32,
    entry: []const u8,
    optional: bool,
) bool {
    assert(scope < context.front.node_count());
    assert(entry.len > 0);
    assert(packages.count <= packages.slots.len);

    var walk: Walk = .{
        .context = context,
        .count = 0,
        .deferred_count = 0,
        .deferreds = undefined,
        .items = undefined,
        .packages = packages,
    };

    const first: Item = .{
        .optional = optional,
        .origin = .local,
        .scope = scope,
        .text = entry,
    };

    if (!walk.push(&first)) return false;

    for (0..step_count_max) |_| {
        if (walk.pop()) |item| {
            if (!walk.settled(&item)) return false;

            continue;
        }

        const settled = walk.deferred_settled() orelse return true;
        if (!settled) return false;
    }

    return false;
}

fn enclosing_scope(view: View) u32 {
    assert(view.index() < view.node_count());

    var current: ?View = view;

    for (0..scope_depth_max) |_| {
        const node = current orelse return root_node;
        const above = node.parent();

        if (opens_a_scope(node, above)) return node.index();

        current = above;
    }

    return root_node;
}

fn enclosing_has_type_parameter(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);

    var current: ?View = view;

    for (0..scope_depth_max) |_| {
        const node = current orelse return false;

        if (node.as_function()) |function| {
            if (declares_any_type_parameter(context, function)) return true;
        }

        current = node.parent();
    }

    return false;
}

fn declares_any_type_parameter(context: *const Context, function: Function) bool {
    assert(function.view.span().end() <= context.source.len);

    var parameters = function.parameters();

    for (0..parameter_count_max + 1) |_| {
        const parameter = parameters.next() orelse return false;
        const position = parameter.name orelse continue;
        const span = parameter.type_span orelse continue;
        if (!std.mem.eql(u8, scan.trim_ascii(context.span_text(span)), type_word)) continue;

        const first = context.lexer_index_from(context.front_token(position).offset);
        if (first == 0) continue;
        if (std.mem.eql(u8, context.text(context.tokens[first - 1]), comptime_word)) return true;
    }

    return false;
}

fn open_imported(
    imports: *Imports,
    options: *const struct {
        calling: bool,
        from: []const u8,
        packages: *remote_domains.Packages,
        specifier: []const u8,
    },
    path: *Path,
) ?Held {
    assert(options.specifier.len > 0);
    assert(path.length <= path_bytes_max);
    assert(options.packages.count <= options.packages.slots.len);

    var from_bytes: [deferred_bytes_max]u8 = undefined;
    var from_length: u32 = 0;
    var specifier_bytes: [deferred_bytes_max]u8 = undefined;
    var specifier_length: u32 = 0;
    const copied_from = copy_bytes(&from_bytes, &from_length, options.from);
    const copied_specifier = copy_bytes(&specifier_bytes, &specifier_length, options.specifier);

    if (!options.calling) {
        if (copied_from) {
            if (copied_specifier) {
                hops_follow(
                    imports,
                    &.{
                        .from_bytes = &from_bytes,
                        .from_length = &from_length,
                        .specifier_bytes = &specifier_bytes,
                        .specifier_length = &specifier_length,
                    },
                    path,
                );
            }
        }
    }

    const opening: Imports.Opening = .{
        .from = if (copied_from) from_bytes[0..from_length] else options.from,
        .specifier = if (copied_specifier)
            specifier_bytes[0..specifier_length]
        else
            options.specifier,
    };

    return open_translated(imports, options.packages, &opening);
}

fn open_translated(
    imports: *Imports,
    packages: *remote_domains.Packages,
    original: *const Imports.Opening,
) ?Held {
    assert(original.specifier.len > 0);
    assert(packages.count <= packages.slots.len);

    var translated: [remote_domains.specifier_bytes_max]u8 = undefined;
    const specifier = remote_domains.package_specifier(imports, packages, original, &translated);

    const opening: Imports.Opening = .{
        .from = original.from,
        .specifier = specifier orelse original.specifier,
    };

    const opened = imports.open(&opening) orelse return null;

    return .remote_of(&opened);
}

fn copy_bytes(target: *[deferred_bytes_max]u8, length: *u32, source: []const u8) bool {
    assert(source.len <= std.math.maxInt(u32));

    if (source.len > deferred_bytes_max) return false;

    @memcpy(target[0..source.len], source);
    length.* = @intCast(source.len);

    assert(length.* == source.len);

    return true;
}

fn hops_follow(
    imports: *Imports,
    options: *const struct {
        from_bytes: *[deferred_bytes_max]u8,
        from_length: *u32,
        specifier_bytes: *[deferred_bytes_max]u8,
        specifier_length: *u32,
    },
    path: *Path,
) void {
    assert(options.from_length.* <= deferred_bytes_max);
    assert(options.specifier_length.* <= deferred_bytes_max);

    for (0..resolution_step_max) |_| {
        if (path.length == 0) break;

        const opening: Imports.Opening = .{
            .from = options.from_bytes[0..options.from_length.*],
            .specifier = options.specifier_bytes[0..options.specifier_length.*],
        };

        const resolved = imports.path_resolve(&opening) orelse break;
        const hop = imports.hop_get(&.{ .member = path.first(), .path = resolved }) orelse break;
        if (resolved.len > deferred_bytes_max) break;
        if (hop.specifier.len > deferred_bytes_max) break;

        var next: Path = .{ .bytes = undefined, .length = 0 };

        if (hop.suffix.len + path.rest().len > 0) {
            if (!next.spliced(&.{ .head = hop.suffix, .tail = path.rest() })) break;
        }

        var from_length_next: u32 = 0;
        var specifier_length_next: u32 = 0;

        if (!copy_bytes(options.from_bytes, &from_length_next, resolved)) break;
        if (!copy_bytes(options.specifier_bytes, &specifier_length_next, hop.specifier)) break;

        options.from_length.* = from_length_next;
        options.specifier_length.* = specifier_length_next;
        path.* = next;
    }
}

fn spelled_as_error_set(
    options: *const struct {
        source: []const u8,
        text: []const u8,
    },
) bool {
    const source = options.source;
    const text = options.text;

    assert(source.len <= std.math.maxInt(u32));
    assert(text.len <= source.len);

    if (text.len == 0) return false;

    var offset: usize = 0;

    for (0..source.len + 1) |_| {
        const at = offset + (std.mem.find(u8, source[offset..], text) orelse return false);
        const end = at + text.len;
        const before: u8 = if (at == 0) ' ' else source[at - 1];

        offset = at + 1;

        if (before == '.') continue;
        if (scan.is_identifier_part(before)) continue;
        if (end + 1 >= source.len) continue;
        if (source[end] != '!') continue;
        if (source[end + 1] == '=') continue;
        return true;
    }

    return false;
}

fn unparenthesised(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    var inner = text;

    for (0..parenthesis_depth_max) |_| {
        if (inner.len < 2) break;
        if (inner[0] != '(') break;
        if (closing_parenthesis(inner) != inner.len - 1) break;

        inner = scan.trim_ascii(inner[1 .. inner.len - 1]);
    }

    assert(inner.len <= text.len);

    return inner;
}

fn closing_parenthesis(text: []const u8) ?usize {
    assert(text.len > 0);
    assert(text[0] == '(');

    var depth: u32 = 0;

    for (text, 0..) |byte, index| {
        switch (byte) {
            '(' => depth += 1,
            ')' => {
                depth -= 1;

                if (depth == 0) return index;
            },
            else => {},
        }
    }

    return null;
}

fn declares_a_container(text: []const u8) bool {
    assert(text.len > 0);

    if (text[text.len - 1] != '}') return false;

    for (container_words) |word| {
        const rest = std.mem.cutPrefix(u8, text, word) orelse continue;
        const opening = scan.trim_ascii(rest);
        if (opening.len == 0) continue;
        if (std.mem.findScalar(u8, "{(", opening[0]) != null) return true;
    }

    return false;
}

fn offset_in(
    options: *const struct {
        source: []const u8,
        text: []const u8,
    },
) ?u32 {
    const source = options.source;
    const text = options.text;

    assert(source.len <= std.math.maxInt(u32));
    assert(text.len <= std.math.maxInt(u32));

    const start = @intFromPtr(source.ptr);
    const at = @intFromPtr(text.ptr);
    if (at < start) return null;

    const offset = at - start;
    if (offset + text.len > source.len) return null;

    assert(offset <= source.len);

    return @intCast(offset);
}

fn tuple_field_type(text: []const u8) ?[]const u8 {
    assert(text.len <= std.math.maxInt(u32));

    const field = scan.trim_ascii(text);
    if (field.len == 0) return null;
    if (std.mem.findScalar(u8, field, ':') != null) return null;

    const end = std.mem.findScalar(u8, field, '=') orelse field.len;
    const typed = scan.trim_ascii(field[0..end]);

    if (typed.len == 0) return null;
    return typed;
}

fn type_parameter_owner(context: *const Context, scope: u32, head: []const u8) ?Function {
    assert(scope < context.front.node_count());
    assert(head.len > 0);

    var current: ?View = context.view(scope);

    for (0..scope_depth_max) |_| {
        const node = current orelse return null;

        if (node.as_function()) |function| {
            if (declares_a_type_parameter(context, function, head)) return function;
        }

        current = node.parent();
    }

    return null;
}

fn declares_a_type_parameter(context: *const Context, function: Function, head: []const u8) bool {
    assert(head.len > 0);
    assert(function.view.span().end() <= context.source.len);

    return type_parameter_position(context, function, head) != null;
}

fn type_parameter_position(context: *const Context, function: Function, head: []const u8) ?u32 {
    assert(head.len > 0);
    assert(function.view.span().end() <= context.source.len);

    var parameters = function.parameters();

    for (0..parameter_count_max + 1) |index| {
        const parameter = parameters.next() orelse return null;
        const position = parameter.name orelse continue;
        if (!std.mem.eql(u8, context.front_text(position), head)) continue;

        const span = parameter.type_span orelse return null;
        if (!std.mem.eql(u8, scan.trim_ascii(context.span_text(span)), type_word)) return null;

        const first = context.lexer_index_from(context.front_token(position).offset);
        if (first == 0) return null;
        if (!std.mem.eql(u8, context.text(context.tokens[first - 1]), comptime_word)) return null;

        assert(index < parameter_count_max);

        return @intCast(index);
    }

    return null;
}

fn constrains_an_enum(
    options: *const struct {
        body: []const u8,
        path: []const u8,
    },
) bool {
    const body = options.body;
    const path = options.path;

    assert(path.len > 0);

    var buffer: [path_bytes_max + 32]u8 = undefined;

    const asserted = std.mem.print(
        &buffer,
        "{s}{s}{s}",
        .{ enum_assertion_open, path, enum_assertion_close },
    ) catch |err| switch (err) {
        error.NoSpaceLeft => return false,
    };

    if (std.mem.find(u8, body, asserted) != null) return true;

    const guarded = std.mem.print(
        &buffer,
        "{s}{s}{s}",
        .{ enum_guard_open, path, enum_guard_close },
    ) catch |err| switch (err) {
        error.NoSpaceLeft => return false,
    };

    const at = std.mem.find(u8, body, guarded) orelse return false;
    const after = std.mem.trimStart(u8, body[at + guarded.len ..], scan.ascii_whitespace);
    const branch = std.mem.cutPrefix(u8, after, "{") orelse after;

    return std.mem.startsWith(u8, scan.trim_ascii(branch), compile_error_call);
}

fn constrained_by_a_call(context: *const Context, body: View, path: []const u8) bool {
    assert(body.span().end() <= context.source.len);
    assert(path.len > 0);

    const dot = std.mem.findScalar(u8, path, '.') orelse path.len;
    const head = path[0..dot];
    const rest = path[dot..];

    for (context.front.nodes_in(.call, body.span())) |position| {
        const node = context.view(position);
        const call = node.as_call() orelse continue;
        const callee = call.callee() orelse continue;
        const record = context.tables.function_of(callee.text(context.source)) orelse continue;
        const function = context.view(record.node).as_function() orelse continue;
        const index = argument_index(context, call, head) orelse continue;
        const renamed = type_parameter_name(context, function, index) orelse continue;
        const checked = function.body() orelse continue;
        var buffer: [path_bytes_max]u8 = undefined;

        const translated = std.mem.print(&buffer, "{s}{s}", .{ renamed, rest }) catch |err|
            switch (err) {
                error.NoSpaceLeft => continue,
            };

        if (constrains_an_enum(&.{
            .body = checked.text(context.source),
            .path = translated,
        })) {
            return true;
        }
    }

    return false;
}

fn argument_index(context: *const Context, call: View.Call, head: []const u8) ?u32 {
    assert(head.len > 0);
    assert(call.view.span().end() <= context.source.len);

    var arguments = call.arguments();

    for (0..arguments.remaining) |index| {
        const argument = arguments.next() orelse return null;
        const text = scan.trim_ascii(argument.text(context.source));
        if (!std.mem.eql(u8, text, head)) continue;

        assert(index <= std.math.maxInt(u32));

        return @intCast(index);
    }

    return null;
}

fn type_parameter_name(context: *const Context, function: Function, index: u32) ?[]const u8 {
    assert(index < parameter_count_max);
    assert(function.view.span().end() <= context.source.len);

    var parameters = function.parameters();

    for (0..index) |_| _ = parameters.next() orelse return null;

    const parameter = parameters.next() orelse return null;
    const position = parameter.name orelse return null;
    const name = context.front_text(position);

    if (type_parameter_position(context, function, name) != index) return null;
    return name;
}

fn optional_child(text: []const u8) ?[]const u8 {
    if (text.len < 2) return null;
    if (text[0] != optional_marker) return null;

    const child = scan.trim_ascii(text[1..]);

    assert(child.len < text.len);

    if (child.len == 0) return null;
    if (child[0] == optional_marker) return null;
    if (child[0] == pointer_marker) return null;
    return child;
}

fn aliased(held: *const Held, cursor: *Cursor, path: *Path, spelled: []const u8) Step {
    assert(is_name_path(spelled));
    assert(path.length > 0);

    var next: Path = undefined;
    if (!next.joined(&.{ .head = spelled, .tail = path.rest() })) return .open;

    path.* = next;
    cursor.declaration = scoped_lookup(held, cursor.declaration, path.first()) orelse return .open;

    return .advance;
}

fn called(held: *const Held, cursor: *Cursor, path: *Path, spelled: []const u8) Step {
    assert(spelled.len > 0);
    assert(path.length > 0);

    if (cursor.calling) return .open;

    const open = std.mem.findScalar(u8, spelled, '(') orelse return .open;
    const callee = scan.trim_ascii(spelled[0..open]);
    const rest = path.rest();
    if (!is_name_path(callee)) return .open;

    cursor.pending.length = 0;

    if (rest.len > 0) {
        if (!cursor.pending.joined(&.{ .head = rest, .tail = "" })) return .open;
    }

    var next: Path = undefined;
    if (!next.joined(&.{ .head = callee, .tail = "" })) return .open;

    path.* = next;
    cursor.calling = true;
    cursor.declaration = scoped_lookup(held, cursor.declaration, path.first()) orelse return .open;

    return .advance;
}

fn returned(held: *const Held, cursor: *Cursor, path: *Path, node: View) Step {
    assert(path.length > 0);
    assert(node.span().end() <= held.source.len);

    if (!cursor.calling) return .open;
    if (path.rest().len > 0) return .open;

    const container = returned_container(held, node) orelse return .open;

    cursor.calling = false;

    if (cursor.pending.length == 0) return .{ .expand = container.index() };

    path.* = cursor.pending;
    cursor.declaration = member_lookup(held, container.index(), path.first()) orelse return .open;

    return .advance;
}

fn this_resolved(held: *const Held, cursor: *Cursor, path: *Path, node: View) Step {
    assert(path.length > 0);
    assert(node.span().end() <= held.source.len);

    const container = this_container(node) orelse return .open;
    const rest = path.rest();

    if (rest.len == 0) return .{ .expand = container.index() };

    var next: Path = undefined;
    if (!next.joined(&.{ .head = rest, .tail = "" })) return .open;

    path.* = next;
    cursor.declaration = member_lookup(held, container.index(), path.first()) orelse return .open;

    return .advance;
}

fn this_container(view: View) ?View {
    assert(view.index() < view.node_count());

    var current = view.parent();

    for (0..scope_depth_max) |_| {
        const above = current orelse return null;
        if (above.as_container() != null) return above;
        if (above.parent() == null) return above;

        current = above.parent();
    }

    return null;
}

fn returned_container(held: *const Held, node: View) ?View {
    assert(node.span().end() <= held.source.len);

    const function = node.as_function() orelse return null;
    const body = function.body() orelse return null;
    var found: ?View = null;

    for (held.front.nodes_in(.@"return", body.span())) |position| {
        const statement = held.front.view(position) orelse continue;

        if (found) |container| {
            if (container.span().contains(statement.span().offset)) continue;
            return null;
        }

        const value = statement.child_first() orelse return null;
        if (value.as_container() == null) return null;

        found = value;
    }

    return found;
}

fn scoped_lookup(held: *const Held, scope: u32, name: []const u8) ?u32 {
    assert(name.len > 0);
    assert(scope < held.front.node_count());

    var current: ?View = held.front.view(scope);

    for (0..scope_depth_max) |_| {
        const node = current orelse return null;
        const above = node.parent();

        if (opens_a_scope(node, above)) {
            if (member_lookup(held, node.index(), name)) |found| return found;
        }

        current = above;
    }

    return null;
}

fn opens_a_scope(view: View, above: ?View) bool {
    assert(view.index() < view.node_count());
    if (above) |parent| assert(parent.index() < view.index());

    if (above == null) return true;
    return view.as_container() != null;
}

fn member_lookup(held: *const Held, container: u32, name: []const u8) ?u32 {
    assert(name.len > 0);
    assert(container < held.front.node_count());

    const node = held.front.view(container) orelse return null;
    const place: NamedNodes.Place = .{ .parent = node.index() };

    var members = held.nodes.nodes_of(&.{
        .category = .declaration,
        .name = name,
        .place = place,
    });

    for (0..held.front.node_count()) |_| {
        const member = members.next() orelse break;
        if (member.as_declaration() != null) return member.index();
    }

    const function = held.nodes.first(&.{
        .category = .function,
        .name = name,
        .place = place,
    }) orelse return null;

    return function.index();
}

fn closed_enum(held: *const Held, node: View) bool {
    assert(node.span().end() <= held.source.len);

    const container = node.as_container() orelse return false;
    var fields = container.fields();

    for (0..fields.remaining) |_| {
        const field = fields.next() orelse break;
        const text = scan.trim_ascii(field.text(held.source));
        if (std.mem.eql(u8, text, non_exhaustive_name)) return false;
    }

    return true;
}

fn is_name_path(text: []const u8) bool {
    if (text.len == 0) return false;
    if (text[0] == '.') return false;
    if (text[text.len - 1] == '.') return false;
    if (std.mem.find(u8, text, "..") != null) return false;

    for (text) |byte| {
        if (byte == '.') continue;
        if (!scan.is_identifier_part(byte)) return false;
    }

    return !std.ascii.isDigit(text[0]);
}

fn builds_a_closed_enum(spelled: []const u8) bool {
    assert(spelled.len > 0);
    assert(closed_enum_builders.len > 0);

    for (closed_enum_builders) |builder| {
        if (std.mem.startsWith(u8, spelled, builder)) return true;
    }

    return false;
}

fn is_error_set_literal(text: []const u8) bool {
    if (!std.mem.startsWith(u8, text, error_word)) return false;

    const rest = scan.trim_ascii(text[error_word.len..]);

    return std.mem.startsWith(u8, rest, "{");
}

fn merges_error_sets(spelled: []const u8) bool {
    assert(spelled.len > 0);

    var depth: u32 = 0;

    for (spelled, 0..) |byte, index| {
        switch (byte) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            '|' => if (depth == 0) {
                if (std.mem.startsWith(u8, spelled[index..], error_merge)) return true;
            },
            else => {},
        }
    }

    return false;
}

fn error_union_bang(text: []const u8) ?usize {
    assert(text.len > 0);

    var depth: u32 = 0;

    for (text, 0..) |byte, index| {
        switch (byte) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            '!' => if (depth == 0) return bang_split(text, index),
            else => {},
        }
    }

    return null;
}

fn bang_split(text: []const u8, index: usize) ?usize {
    assert(index < text.len);
    assert(text[index] == '!');

    if (index == 0) return null;
    if (index + 1 == text.len) return null;
    if (text[index + 1] == '=') return null;
    return index;
}

fn import_specifier(spelled: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, spelled, import_call)) return null;

    const inner = scan.trim_ascii(spelled[import_call.len..]);
    if (inner.len < 2) return null;
    if (inner[0] != '"') return null;

    const closing = std.mem.findScalarPos(u8, inner, 1, '"') orelse return null;
    if (closing == 1) return null;

    assert(closing < inner.len);

    return inner[1..closing];
}

fn import_suffix(spelled: []const u8) ?[]const u8 {
    assert(std.mem.startsWith(u8, spelled, import_call));

    const close = std.mem.findScalar(u8, spelled, ')') orelse return null;
    const after = scan.trim_ascii(spelled[close + 1 ..]);
    if (after.len == 0) return "";
    if (std.mem.startsWith(u8, after, ".")) return scan.trim_ascii(after[1..]);
    return null;
}

fn expect_mentions(source: []const u8, parts: []const []const u8) !void {
    assert(source.len > 0);
    assert(parts.len > 0);

    var findings = try testing.analyze(assert_parameters, .zig, source);
    defer findings.deinit();

    if (findings.count() != parts.len) findings.print();

    try std.testing.expectEqual(parts.len, findings.count());

    for (parts, 0..) |part, index| {
        const message = findings.message(@intCast(index));

        try std.testing.expect(std.mem.find(u8, message, part) != null);
    }
}

fn imported_findings(files: []const Source, main: []const u8) !testing.Findings {
    assert(files.len > 0);
    assert(main.len > 0);

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    for (files) |file| {
        try temporary.dir.writeFile(io, .{ .sub_path = file.name, .data = file.data });
    }

    try temporary.dir.writeFile(io, .{ .sub_path = "main.zig", .data = main });

    const path = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        "main.zig",
    });

    defer gpa.free(path);

    var imports: Imports = undefined;

    try imports.init(gpa, io, &Imports.test_capacity);
    defer imports.deinit(gpa);

    const imported: testing.Imported = .{ .imports = &imports, .path = path };

    return testing.analyze_imported(assert_parameters, main, &imported);
}

test "a tagged union whose payloads are all closed has no invalid value" {
    const source = "const Keyword = enum { fn_, var_ };\n\n" ++
        "const Kind = union(enum) {\n    identifier,\n    keyword: Keyword,\n" ++
        "    held: *const u32,\n\n    pub fn name(kind: Kind) u32 {\n" ++
        "        return switch (kind) {\n            .identifier => 0,\n" ++
        "            .keyword, .held => 1,\n        };\n    }\n};\n\n" ++
        "const Count = union(enum) {\n    count: u32,\n    none,\n};\n\n" ++
        "const Raw = union {\n    flag: bool,\n    other: bool,\n};\n\n" ++
        "fn mark(kind: Kind) void {\n    work(kind);\n}\n\n" ++
        "fn count(held: Count) void {\n    work(held);\n}\n\n" ++
        "fn raw(value: Raw) void {\n    work(value);\n}\n";

    try expect_mentions(source, &.{ "assert held at", "assert value at" });
}

test "a struct whose fields are all closed has no invalid value" {
    const source = "const Mode = enum { off, on };\n\n" ++
        "const Heads = struct {\n    bodied: bool,\n    mode: Mode = .off,\n};\n\n" ++
        "const Sized = struct {\n    bodied: bool,\n    count: u32,\n};\n\n" ++
        "fn drop(heads: Heads) void {\n    work(heads);\n}\n\n" ++
        "fn size(sized: Sized) void {\n    work(sized);\n}\n";

    try expect_mentions(source, &.{"assert sized at"});
}

test "an error set and an error union without a payload have no invalid value" {
    const source = "const Failure = error{ Truncated, Malformed };\n" ++
        "const Merged = Failure || error{Rejected};\n" ++
        "const Holder = struct {\n    count: u32,\n\n" ++
        "    pub const Error = Failure || error{Full};\n};\n" ++
        "const Bodied = struct {\n    pub const Error = Failure || error{Full};\n};\n\n" ++
        "fn nested(err: Holder.Error) void {\n    work(err);\n}\n\n" ++
        "fn bodied(held: Bodied) void {\n    work(held);\n}\n\n" ++
        "fn named(err: Failure) u32 {\n    return switch (err) {\n" ++
        "        error.Truncated => 0,\n        error.Malformed => 1,\n    };\n}\n\n" ++
        "fn merged(err: Merged) void {\n    work(err);\n}\n\n" ++
        "fn any(err: anyerror) void {\n    work(err);\n}\n\n" ++
        "fn outcome(result: Failure!void) void {\n    work(result);\n}\n\n" ++
        "fn counted(result: Failure!u32) void {\n    work(result);\n}\n";

    try expect_mentions(source, &.{"assert result at"});
}

test "an error merge counts only outside brackets" {
    try std.testing.expect(merges_error_sets("Failure || error{Full}"));
    try std.testing.expect(!merges_error_sets("struct {\n    pub const Error = A || B;\n}"));
    try std.testing.expect(!merges_error_sets("Failure | Other"));
    try std.testing.expect(!merges_error_sets("(A || B)"));
}

test "a nested enum reached through an alias resolves in its own scope" {
    const source = "const Index = struct {\n    pub const Encoding = enum { utf8, utf16 };\n" ++
        "    pub const Open = enum(u8) { utf8, _ };\n};\n\n" ++
        "const Encoding = Index.Encoding;\n\n" ++
        "fn measure(encoding: Encoding) void {\n    work(encoding);\n}\n\n" ++
        "fn qualified(encoding: Index.Encoding) void {\n    work(encoding);\n}\n\n" ++
        "fn widened(open: Index.Open) void {\n    work(open);\n}\n\n" ++
        "fn optional(encoding: ?Encoding) void {\n    work(encoding);\n}\n\n" ++
        "fn forced(encoding: ?Encoding) void {\n    work(encoding.?);\n}\n\n" ++
        "fn reached(encoding: ?Encoding) void {\n" ++
        "    const held = encoding orelse unreachable;\n\n    work(held);\n}\n\n" ++
        "fn widened_optional(open: ?Index.Open) void {\n    work(open);\n}\n\n" ++
        "fn pointed(held: ?*Encoding) void {\n    work(held);\n}\n";

    try expect_mentions(source, &.{
        "assert open at",
        "assert encoding at",
        "assert encoding at",
        "assert open at",
        "assert held at",
    });
}

test "a force unwrap forces the value however it is spaced" {
    const source = "const Encoding = enum { utf8, utf16 };\n\n" ++
        "fn optional(kept: ?Encoding) void {\n    work(kept);\n}\n\n" ++
        "fn unwrapped(encoding: ?Encoding) void {\n    work(encoding.?);\n}\n\n" ++
        "fn spaced(spacing: ?Encoding) void {\n    work(spacing. ?);\n}\n";

    try expect_mentions(source, &.{ "assert encoding at", "assert spacing at" });
}

test "an enum std.meta builds from fields or declarations has no invalid value" {
    const source = "const Fields = std.meta.FieldEnum(struct { a: u8, b: u8 });\n" ++
        "const Decls = std.meta.DeclEnum(struct {\n    pub const a = 1;\n});\n" ++
        "const Tagged = std.meta.Tag(union(enum) { a: u8 });\n" ++
        "const Backing = std.meta.Tag(enum(u8) { a, b });\n\n" ++
        "fn fielded(field: Fields) void {\n    work(field);\n}\n\n" ++
        "fn declared(declaration: Decls) void {\n    work(declaration);\n}\n\n" ++
        "fn tagged(tag: Tagged) void {\n    work(tag);\n}\n\n" ++
        "fn backed(backing: Backing) void {\n    work(backing);\n}\n";

    try expect_mentions(source, &.{"assert backing at"});
}

test "a type named through @This() closes as the container that declares it" {
    const source = "const Kind = enum {\n    a,\n    b,\n\n    const This = @This();\n\n" ++
        "    fn named(kind: This) void {\n        work(kind);\n    }\n\n" ++
        "    fn direct(kind: @This()) void {\n        work(kind);\n    }\n};\n\n" ++
        "const Pair = struct {\n    left: bool,\n    kind: Kind,\n\n" ++
        "    const This = @This();\n\n" ++
        "    fn paired(pair: This) void {\n        work(pair);\n    }\n};\n\n" ++
        "const Counted = struct {\n    count: u32,\n\n    const This = @This();\n\n" ++
        "    fn counted(held: This) void {\n        work(held);\n    }\n};\n\n" ++
        "fn Generic(comptime T: type) type {\n    return struct {\n        value: T,\n\n" ++
        "        const This = @This();\n\n" ++
        "        fn generic(held: This) void {\n            work(held);\n        }\n    };\n}\n";

    try expect_mentions(source, &.{ "assert held at", "assert held at" });
}

test "a file is the struct of its fields under its @This() name" {
    const closed = "flag: bool,\nmode: Mode,\n\nconst Flags = @This();\n" ++
        "const Mode = enum { off, on };\n\n" ++
        "fn flagged(flags: Flags) void {\n    work(flags);\n}\n";
    const open = "count: u32,\n\nconst Counter = @This();\n\n" ++
        "fn counted(counter: Counter) void {\n    work(counter);\n}\n";

    try testing.expect_quiet(assert_parameters, .zig, closed);
    try expect_mentions(open, &.{"assert counter at"});
}

test "a type no declaration closes is reported" {
    const source = "const Unknown = Elsewhere.Kind;\n\n" ++
        "fn named(kind: Unknown) void {\n    work(kind);\n}\n\n" ++
        "fn standard(mode: std.lang.Optimize) void {\n    work(mode);\n}\n\n" ++
        "fn looped(kind: Looped) void {\n    work(kind);\n}\n\n" ++
        "const Looped = Looped;\n";

    try expect_mentions(source, &.{ "assert kind at", "assert mode at", "assert kind at" });
}

test "the path splits into a first segment and the rest" {
    var path: Path = undefined;
    const joined_nested = path.joined(&.{ .head = "Index", .tail = "Encoding.Wide" });

    try std.testing.expect(joined_nested);
    try std.testing.expectEqualStrings("Index", path.first());
    try std.testing.expectEqualStrings("Encoding.Wide", path.rest());

    var headless: Path = undefined;
    const spliced_mode = headless.spliced(&.{ .head = "", .tail = "Mode" });

    try std.testing.expect(spliced_mode);
    try std.testing.expectEqualStrings("Mode", headless.first());

    const spliced_empty = headless.spliced(&.{ .head = "", .tail = "" });

    try std.testing.expect(!spliced_empty);

    var single: Path = undefined;
    const joined_single = single.joined(&.{ .head = "Kind", .tail = "" });

    try std.testing.expect(joined_single);
    try std.testing.expectEqualStrings("Kind", single.first());
    try std.testing.expectEqualStrings("", single.rest());

    const long: [path_bytes_max]u8 = @splat('a');
    const joined_long = single.joined(&.{ .head = &long, .tail = "b" });

    try std.testing.expect(!joined_long);
    try std.testing.expectEqualStrings("Kind", single.first());
}

test "an import names its file and the path after it" {
    const spelled = "@import(\"x.zig\").Kind.Wide";

    try std.testing.expectEqualStrings("x.zig", import_specifier(spelled).?);
    try std.testing.expectEqualStrings("Kind.Wide", import_suffix(spelled).?);
    try std.testing.expectEqualStrings("", import_suffix("@import(\"x.zig\")").?);
    try std.testing.expect(import_specifier("@import(\"\")") == null);
    try std.testing.expect(import_specifier("Kind") == null);
    try std.testing.expectEqual(@as(?usize, 7), error_union_bang("Failure!void"));
    try std.testing.expect(error_union_bang("!void") == null);
}

test "a type declared in an imported file closes through the import" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = false });
    defer temporary.cleanup();

    try temporary.dir.writeFile(io, .{ .sub_path = "deep.zig", .data = imported_deep });
    try temporary.dir.writeFile(io, .{ .sub_path = "kinds.zig", .data = imported_kinds });
    try temporary.dir.writeFile(io, .{ .sub_path = "main.zig", .data = imported_main });

    const path = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        "main.zig",
    });

    defer gpa.free(path);

    var imports: Imports = undefined;

    try imports.init(gpa, io, &Imports.test_capacity);
    defer imports.deinit(gpa);

    const imported: testing.Imported = .{ .imports = &imports, .path = path };
    var findings = try testing.analyze_imported(assert_parameters, imported_main, &imported);
    defer findings.deinit();

    if (findings.count() != 3) findings.print();

    try std.testing.expectEqual(@as(u32, 3), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert value at") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(1), "assert held at") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(2), "assert mode at") != null);
    try std.testing.expect(imports.consulted);
}

test "a type an import would close is reported without an import reader" {
    try expect_mentions(imported_main, &.{
        "assert mode at",
        "assert kind at",
        "assert err at",
        "assert encoding at",
        "assert value at",
        "assert held at",
        "assert deep at",
        "assert mode at",
    });
}

test "an alias across an import to a function or opaque pointer type is exempt" {
    const files = [_]Source{.{ .data = imported_interface, .name = "interface.zig" }};
    var findings = try imported_findings(&files, imported_listening);
    defer findings.deinit();

    if (findings.count() != 0) findings.print();

    try std.testing.expectEqual(@as(u32, 0), findings.count());
    try expect_mentions(imported_listening, &.{
        "assert listener at",
        "assert handle at",
        "assert listener at",
    });
}

test "an optional data pointer or slice alias across an import is reported" {
    const files = [_]Source{.{ .data = imported_interface, .name = "interface.zig" }};
    var findings = try imported_findings(&files, imported_reading);
    defer findings.deinit();

    if (findings.count() != 2) findings.print();

    try std.testing.expectEqual(@as(u32, 2), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert handle at") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(1), "assert bytes at") != null);
}

test "a type nested in the struct a type function returns closes through the call" {
    const files = [_]Source{
        .{ .data = imported_menu, .name = "menu.zig" },
        .{ .data = imported_ui, .name = "ui.zig" },
    };

    var findings = try imported_findings(&files, imported_toggling);
    defer findings.deinit();

    if (findings.count() != 0) findings.print();

    try std.testing.expectEqual(@as(u32, 0), findings.count());
    try expect_mentions(imported_toggling, &.{"assert options at"});
}

test "a type function result with an open field or more than one return is reported" {
    const files = [_]Source{
        .{ .data = imported_menu, .name = "menu.zig" },
        .{ .data = imported_ui, .name = "ui.zig" },
    };

    var findings = try imported_findings(&files, imported_sizing);
    defer findings.deinit();

    if (findings.count() != 3) findings.print();

    try std.testing.expectEqual(@as(u32, 3), findings.count());

    for (0..findings.count()) |index| {
        const message = findings.message(@intCast(index));

        try std.testing.expect(std.mem.find(u8, message, "assert options at") != null);
    }
}

test "a file imported whole closes when its fields do" {
    const files = [_]Source{
        .{ .data = imported_counter, .name = "counter.zig" },
        .{ .data = imported_flags, .name = "flags.zig" },
    };

    var findings = try imported_findings(&files, imported_holding);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert counter at") != null);
    try expect_mentions(imported_holding, &.{ "assert flags at", "assert counter at" });
}

test "a payload re-exported from a third file closes through it" {
    const files = [_]Source{
        .{ .data = imported_lexing, .name = "lexing.zig" },
        .{ .data = imported_token, .name = "token.zig" },
    };

    var findings = try imported_findings(&files, imported_lexer);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert wide at") != null);
}

test "a package type the file writes as an error set is closed" {
    const source = "const std = @import(\"std\");\nconst json = @import(\"json\");\n" ++
        "const xev = @import(\"xev\");\n\n" ++
        "fn failed(err: json.Writer.Error) void {\n    work(err);\n}\n\n" ++
        "fn sorted(body: []const u8) json.Writer.Error!void {\n    assert(body.len > 0);\n}\n\n" ++
        "fn waited(result: xev.Async.WaitError!void) void {\n    work(result);\n}\n\n" ++
        "fn literal(failure: std.zig.string_literal.Error) void {\n    work(failure);\n}\n\n" ++
        "fn written(writer: json.Writer) void {\n    work(writer);\n}\n";

    try expect_mentions(source, &.{ "assert failure at", "assert writer at" });
}

test "a comptime type the generic constrains to an enum is closed" {
    const source = "fn rules_check(comptime Rules: type) void {\n    comptime {\n" ++
        "        assert(@typeInfo(Rules.Kind) == .@\"enum\");\n    }\n}\n\n" ++
        "pub fn TableType(comptime Rules: type) type {\n    comptime rules_check(Rules);\n\n" ++
        "    return struct {\n        pub fn landing(kind: Rules.Kind) u32 {\n" ++
        "            return work(kind);\n        }\n\n" ++
        "        pub fn named(namespace: ?Rules.Kind) u32 {\n" ++
        "            return work(namespace);\n        }\n\n" ++
        "        pub fn extended(ext: Rules.Extension) u32 {\n" ++
        "            return work(ext);\n        }\n    };\n}\n\n" ++
        "pub fn StagesType(comptime Stage: type) type {\n" ++
        "    if (@typeInfo(Stage) != .@\"enum\") {\n" ++
        "        @compileError(\"stages\");\n    }\n\n" ++
        "    return struct {\n        pub fn at(stage: Stage) u32 {\n" ++
        "            return work(stage);\n        }\n    };\n}\n\n" ++
        "pub fn OpenType(comptime Stage: type) type {\n    return struct {\n" ++
        "        pub fn at(stage: Stage) u32 {\n            return work(stage);\n" ++
        "        }\n    };\n}\n";

    try expect_mentions(source, &.{ "assert ext at", "assert stage at" });
}

test "an inline container or a parenthesised merge closes like a declared one" {
    const source = "const Kind = enum { a, b };\n\n" ++
        "pub fn field(t: struct { k: Kind, b: bool }) u32 {\n" ++
        "    const x = @" ++ "intFromEnum(t.k) * 2;\n\n    return x;\n}\n\n" ++
        "pub fn tuple(t: struct { Kind, bool }) u32 {\n    return work(t);\n}\n\n" ++
        "pub fn inline_enum(e: enum { a, b }) u32 {\n    return work(e);\n}\n\n" ++
        "pub fn merged(err: (error{A} || error{B})) u32 {\n    return work(err);\n}\n\n" ++
        "pub fn open(t: struct { k: Kind, count: u32 }) u32 {\n    return work(t);\n}\n";

    try expect_mentions(source, &.{"assert t at"});
}

test "an error union with a closed payload closes even when its set comes through a switch" {
    const source = "const builtin = @import(\"builtin\");\n" ++
        "pub const IO = switch (builtin.target.os.tag) {\n" ++
        "    .linux => @import(\"linux.zig\").IO,\n" ++
        "    else => @import(\"darwin.zig\").IO,\n};\n" ++
        "const Missing = @import(\"missing.zig\").IO;\n" ++
        "const Outcome = IO.TimeoutError!void;\n\n" ++
        "pub fn callback(result: IO.TimeoutError!void) void {\n" ++
        "    result catch @panic(\"timeout\");\n}\n\n" ++
        "pub fn missing_cb(result: Missing.TimeoutError!void) void {\n" ++
        "    result catch @panic(\"timeout\");\n}\n\n" ++
        "pub fn aliased(result: Outcome) void {\n" ++
        "    result catch @panic(\"timeout\");\n}\n\n" ++
        "pub fn open_payload(result: IO.TimeoutError!u32) void {\n" ++
        "    work(result);\n}\n";

    try expect_mentions(source, &.{"assert result at"});
}

test "a parameter typed directly with @import resolves through the imported file" {
    const files = [_]Source{
        .{
            .data = "pub const Encoding = enum { utf8, utf16 };\n" ++
                "pub const Open = enum(u8) { utf8, _ };\n",
            .name = "line_index.zig",
        },
        .{ .data = imported_flags, .name = "flags.zig" },
    };

    const main = "pub fn closed(value: @import(\"line_index.zig\").Encoding) void {\n" ++
        "    outside.take(value);\n}\n\n" ++
        "pub fn optional(value: ?@import(\"line_index.zig\").Encoding) void {\n" ++
        "    outside.take(value);\n}\n\n" ++
        "pub fn whole(flags: @import(\"flags.zig\")) void {\n" ++
        "    outside.take(flags);\n}\n\n" ++
        "pub fn open(value: @import(\"line_index.zig\").Open) void {\n" ++
        "    outside.take(value);\n}\n";

    var findings = try imported_findings(&files, main);
    defer findings.deinit();

    if (findings.count() != 1) findings.print();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert value at") != null);
}
