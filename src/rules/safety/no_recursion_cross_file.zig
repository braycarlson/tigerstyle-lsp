const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const no_recursion = @import("no_recursion.zig");
const no_recursion_python = @import("no_recursion_python.zig");
const python_modules = @import("../python_modules.zig");
const scan = scylla.scan;
const testing = @import("../testing.zig");
const Analysis = @import("../analysis.zig");
const Context = @import("../context.zig");
const Document = @import("../../linter.zig").Document;
const ExtraGraph = no_recursion.ExtraGraph;
const Front = scylla.Front;
const GoView = scylla.go.View;
const Imports = @import("../../linter.zig").Imports;
const Language = scylla.Language;
const PythonImport = scylla.python.Import;
const PythonView = scylla.python.View;
const Rules = @import("../../rules.zig");
const Settings = @import("../../linter.zig").Settings;
const Span = scylla.Span;
const ZigView = scylla.zig.View;
const frame_depth_max = scylla.limits.parse_depth_max;

const CrossEdge = struct {
    source: u16,
    target: u16,
};

const CrossNode = struct {
    container_hash: u32,
    file_id: u16,
    local_row: u16,
    name_hash: u32,
};

const FileSlot = struct {
    depth: u8 = 0,
    path: [cross_path_bytes_max]u8 = undefined,
    path_length: u16 = 0,
    scanned: bool = false,

    fn slice(slot: *const FileSlot) []const u8 {
        assert(slot.path_length <= cross_path_bytes_max);

        return slot.path[0..slot.path_length];
    }
};

const CrossGraph = struct {
    edge_count: u32 = 0,
    edges: [cross_edge_max]CrossEdge = undefined,
    file_count: u32 = 0,
    files: [cross_file_max]FileSlot = undefined,
    local_to_node: [local_fn_max]u16 = @splat(cross_node_none),
    node_count: u32 = 0,
    nodes: [cross_node_max]CrossNode = undefined,
    reached: [cross_node_max]bool = @splat(false),
    slots: [cross_node_slot_count]u16 = @splat(cross_node_none),

    fn init_root(graph: *CrossGraph, root_path: []const u8) void {
        assert(root_path.len > 0);
        assert(root_path.len <= cross_path_bytes_max);

        graph.file_count = 1;
        graph.files[0] = .{ .depth = 0, .path_length = @intCast(root_path.len), .scanned = true };
        @memcpy(graph.files[0].path[0..root_path.len], root_path);
    }

    fn intern_file(graph: *CrossGraph, path: []const u8, depth: u8) ?u16 {
        assert(path.len > 0);
        assert(graph.file_count <= cross_file_max);

        if (path.len > cross_path_bytes_max) return null;

        for (graph.files[0..graph.file_count], 0..) |*existing, index| {
            if (std.mem.eql(u8, existing.slice(), path)) {
                if (depth < existing.depth) existing.depth = depth;
                return @intCast(index);
            }
        }

        if (graph.file_count >= cross_file_max) return null;

        const id: u16 = @intCast(graph.file_count);

        graph.files[id] = .{ .depth = depth, .path_length = @intCast(path.len), .scanned = false };
        @memcpy(graph.files[id].path[0..path.len], path);
        graph.file_count += 1;

        assert(graph.file_count == id + 1);

        return id;
    }

    fn node_slot_hash(file_id: u16, options: struct { container_hash: u32, name_hash: u32 }) u32 {
        assert(options.name_hash != 0);
        assert(cross_node_slot_count == 4_096);

        var mixed: u32 = @as(u32, file_id) *% 0x9e3779b1;

        mixed ^= options.container_hash *% 0x85ebca6b;
        mixed ^= options.name_hash *% 0xc2b2ae35;
        mixed ^= mixed >> 16;

        const slot = mixed & (cross_node_slot_count - 1);

        assert(slot < cross_node_slot_count);

        return slot;
    }

    fn find_node(
        graph: *const CrossGraph,
        file_id: u16,
        options: struct { container_hash: u32, name_hash: u32 },
    ) ?u16 {
        assert(graph.node_count <= cross_node_max);
        assert(options.name_hash != 0);

        const base = node_slot_hash(file_id, .{
            .container_hash = options.container_hash,
            .name_hash = options.name_hash,
        });

        for (0..cross_probe_max) |step| {
            const index = (base + @as(u32, @intCast(step))) & (cross_node_slot_count - 1);
            const entry = graph.slots[index];
            if (entry == cross_node_none) return null;

            const held = graph.nodes[entry];
            if (held.file_id != file_id) continue;
            if (held.container_hash != options.container_hash) continue;
            if (held.name_hash != options.name_hash) continue;
            return entry;
        }

        return null;
    }

    fn intern_node(
        graph: *CrossGraph,
        options: struct { container_hash: u32, file_id: u16, local_row: u16, name_hash: u32 },
    ) ?u16 {
        assert(graph.node_count <= cross_node_max);
        assert(options.name_hash != 0);

        const base = node_slot_hash(options.file_id, .{
            .container_hash = options.container_hash,
            .name_hash = options.name_hash,
        });

        for (0..cross_probe_max) |step| {
            const index = (base + @as(u32, @intCast(step))) & (cross_node_slot_count - 1);
            const entry = graph.slots[index];

            if (entry == cross_node_none) {
                if (graph.node_count >= cross_node_max) return null;

                const created: u16 = @intCast(graph.node_count);

                graph.nodes[created] = .{
                    .container_hash = options.container_hash,
                    .file_id = options.file_id,
                    .local_row = options.local_row,
                    .name_hash = options.name_hash,
                };
                graph.slots[index] = created;
                graph.node_count += 1;

                assert(graph.node_count == created + 1);

                return created;
            }

            const held = &graph.nodes[entry];
            if (held.file_id != options.file_id) continue;
            if (held.container_hash != options.container_hash) continue;
            if (held.name_hash != options.name_hash) continue;

            if (held.local_row == cross_node_none) {
                if (options.local_row != cross_node_none) held.local_row = options.local_row;
            }

            return entry;
        }

        return null;
    }

    fn add_private_node(graph: *CrossGraph, options: struct { file_id: u16, local_row: u16 }) ?u16 {
        assert(graph.node_count <= cross_node_max);
        assert(options.file_id < cross_file_max);

        if (graph.node_count >= cross_node_max) return null;

        const created: u16 = @intCast(graph.node_count);

        graph.nodes[created] = .{
            .container_hash = 0,
            .file_id = options.file_id,
            .local_row = options.local_row,
            .name_hash = 0,
        };
        graph.node_count += 1;

        assert(graph.node_count == created + 1);

        return created;
    }

    fn add_edge(graph: *CrossGraph, options: struct { source: u16, target: u16 }) void {
        assert(options.source < graph.node_count);
        assert(options.target < graph.node_count);

        if (graph.edge_count >= cross_edge_max) return;

        graph.edges[graph.edge_count] = .{ .source = options.source, .target = options.target };
        graph.edge_count += 1;
    }

    fn has_external_edge(graph: *const CrossGraph) bool {
        assert(graph.edge_count <= cross_edge_max);
        assert(graph.node_count <= cross_node_max);

        for (graph.edges[0..graph.edge_count]) |edge| {
            if (graph.nodes[edge.target].file_id != 0) return true;
        }

        return false;
    }

    fn seed_local_edges(
        graph: *CrossGraph,
        context: *const Context,
        extra: *const ExtraGraph,
    ) void {
        const functions = context.tables.functions();
        const limit = @min(functions.len, local_fn_max);

        assert(graph.node_count <= cross_node_max);
        assert(limit <= local_fn_max);

        for (0..limit) |position| {
            const source = graph.local_to_node[position];
            if (source == cross_node_none) continue;

            for (context.tables.edges_of(&functions[position])) |edge| {
                if (edge.target >= limit) continue;

                const destination = graph.local_to_node[edge.target];
                if (destination == cross_node_none) continue;

                graph.add_edge(.{ .source = source, .target = destination });
            }
        }

        for (extra.edges[0..extra.edge_count]) |edge| {
            if (edge.source >= limit) continue;
            if (edge.target >= limit) continue;

            const source = graph.local_to_node[edge.source];
            const destination = graph.local_to_node[edge.target];
            if (source == cross_node_none) continue;
            if (destination == cross_node_none) continue;

            graph.add_edge(.{ .source = source, .target = destination });
        }
    }

    fn propagate_reached(graph: *CrossGraph) void {
        assert(graph.node_count <= cross_node_max);
        assert(graph.edge_count <= cross_edge_max);

        for (graph.edges[0..graph.edge_count]) |edge| {
            if (graph.nodes[edge.source].file_id == 0) {
                if (graph.nodes[edge.target].file_id != 0) {
                    graph.reached[edge.target] = true;
                }
            }
        }

        for (0..cross_node_max) |_| {
            var changed = false;

            for (graph.edges[0..graph.edge_count]) |edge| {
                if (!graph.reached[edge.source]) continue;
                if (graph.reached[edge.target]) continue;

                graph.reached[edge.target] = true;
                changed = true;
            }

            if (!changed) break;
        }
    }

    fn next_unscanned_reached_file(graph: *const CrossGraph) ?u16 {
        assert(graph.file_count <= cross_file_max);
        assert(graph.node_count <= cross_node_max);

        for (0..graph.node_count) |index| {
            if (!graph.reached[index]) continue;

            const fid = graph.nodes[index].file_id;
            if (fid == 0) continue;
            if (fid >= graph.file_count) continue;
            if (graph.files[fid].scanned) continue;
            if (graph.files[fid].depth >= cross_depth_max) continue;
            return fid;
        }

        return null;
    }
};

const TarjanState = struct {
    adj_head: [cross_node_max + 1]u16 = @splat(0),
    adj_targets: [cross_edge_max]u16 = undefined,
    dfs_edge: [cross_node_max]u16 = undefined,
    dfs_node: [cross_node_max]u16 = undefined,
    disc: [cross_node_max]u16 = @splat(0),
    low: [cross_node_max]u16 = @splat(0),
    on_stack: [cross_node_max]bool = @splat(false),
    tarjan_stack: [cross_node_max]u16 = undefined,
    tarjan_top: u32 = 0,
    time: u16 = 0,
};

const ZigImportKind = enum(u8) {
    member,
    module,
};

const ZigImportEntry = struct {
    kind: ZigImportKind,
    member_hash: u32,
    name_hash: u32,
    specifier: Span,
    target_file_id: u16 = cross_file_none,
};

const ZigImportTable = struct {
    count: u32 = 0,
    entries: [zig_import_max]ZigImportEntry = undefined,
    self_type_hash: u32 = 0,

    fn find(table: *const ZigImportTable, name_hash: u32) ?ZigImportEntry {
        assert(table.count <= zig_import_max);
        assert(name_hash != 0);

        for (table.entries[0..table.count]) |entry| {
            if (entry.name_hash == name_hash) return entry;
        }

        return null;
    }

    fn find_mut(table: *ZigImportTable, name_hash: u32) ?*ZigImportEntry {
        assert(table.count <= zig_import_max);
        assert(name_hash != 0);

        for (table.entries[0..table.count]) |*entry| {
            if (entry.name_hash == name_hash) return entry;
        }

        return null;
    }

    fn push(table: *ZigImportTable, entry: ZigImportEntry) void {
        assert(table.count <= zig_import_max);
        assert(entry.name_hash != 0);

        if (table.count >= zig_import_max) return;

        for (table.entries[0..table.count]) |existing| {
            if (existing.name_hash == entry.name_hash) return;
        }

        table.entries[table.count] = entry;
        table.count += 1;
    }
};

const ZigCall = struct {
    callee: ZigView,
    caller_container: u32,
    locals: *const LocalTypes,
    source: u16,
    table: *ZigImportTable,
};

const ZigFieldEntry = struct {
    container_hash: u32,
    field_hash: u32,
    module_hash: u32,
    type_hash: u32,
};

const ZigFieldTable = struct {
    count: u32 = 0,
    entries: [zig_field_max]ZigFieldEntry = undefined,

    fn find(
        table: *const ZigFieldTable,
        options: struct { container_hash: u32, field_hash: u32 },
    ) ?ZigFieldEntry {
        assert(table.count <= zig_field_max);
        assert(options.field_hash != 0);

        for (table.entries[0..table.count]) |entry| {
            if (entry.container_hash != options.container_hash) continue;
            if (entry.field_hash == options.field_hash) return entry;
        }

        return null;
    }

    fn push(table: *ZigFieldTable, entry: ZigFieldEntry) void {
        assert(table.count <= zig_field_max);
        assert(entry.field_hash != 0);

        if (table.count >= zig_field_max) return;

        for (table.entries[0..table.count]) |existing| {
            if (existing.container_hash == entry.container_hash) {
                if (existing.field_hash == entry.field_hash) return;
            }
        }

        table.entries[table.count] = entry;
        table.count += 1;
    }
};

const LocalTypeEntry = struct {
    module_hash: u32,
    name_hash: u32,
    type_hash: u32,
};

const LocalTypes = struct {
    count: u32 = 0,
    entries: [local_type_max]LocalTypeEntry = undefined,
    owner_node: u32 = std.math.maxInt(u32),

    fn find(table: *const LocalTypes, name_hash: u32) ?LocalTypeEntry {
        assert(table.count <= local_type_max);
        assert(name_hash != 0);

        for (table.entries[0..table.count]) |entry| {
            if (entry.name_hash == name_hash) return entry;
        }

        return null;
    }

    fn push(table: *LocalTypes, entry: LocalTypeEntry) void {
        assert(table.count <= local_type_max);
        assert(entry.name_hash != 0);

        if (table.count >= local_type_max) return;

        table.entries[table.count] = entry;
        table.count += 1;
    }
};

const GoFieldEntry = struct {
    field_hash: u32,
    struct_hash: u32,
    type_hash: u32,
};

const GoFieldTable = struct {
    count: u32 = 0,
    entries: [go_field_max]GoFieldEntry = undefined,

    fn find(
        table: *const GoFieldTable,
        options: struct { field_hash: u32, struct_hash: u32 },
    ) ?u32 {
        assert(table.count <= go_field_max);
        assert(options.field_hash != 0);

        for (table.entries[0..table.count]) |entry| {
            if (entry.struct_hash != options.struct_hash) continue;
            if (entry.field_hash == options.field_hash) return entry.type_hash;
        }

        return null;
    }

    fn push(table: *GoFieldTable, entry: GoFieldEntry) void {
        assert(table.count <= go_field_max);
        assert(entry.field_hash != 0);

        if (table.count >= go_field_max) return;

        for (table.entries[0..table.count]) |existing| {
            if (existing.struct_hash == entry.struct_hash) {
                if (existing.field_hash == entry.field_hash) return;
            }
        }

        table.entries[table.count] = entry;
        table.count += 1;
    }
};

const GoPendingSelector = struct {
    field_count: u8,
    fields: [go_selector_chain_max]u32,
    method_hash: u32,
    root_type_hash: u32,
    source: u16,
};

const GoPendingSelectors = struct {
    count: u32 = 0,
    entries: [go_pending_selector_max]GoPendingSelector = undefined,

    fn push(table: *GoPendingSelectors, entry: *const GoPendingSelector) void {
        assert(table.count <= go_pending_selector_max);
        assert(entry.field_count <= go_selector_chain_max);

        if (table.count >= go_pending_selector_max) return;

        table.entries[table.count] = entry.*;
        table.count += 1;
    }
};

const GoShadowEntry = struct {
    depth: u32,
    name_hash: u32,
};

const GoShadowTable = struct {
    count: u32 = 0,
    entries: [go_shadow_max]GoShadowEntry = undefined,

    fn contains(table: *const GoShadowTable, name_hash: u32) bool {
        assert(table.count <= go_shadow_max);
        assert(name_hash != 0);

        for (table.entries[0..table.count]) |entry| {
            if (entry.name_hash == name_hash) return true;
        }

        return false;
    }

    fn pop_above(table: *GoShadowTable, depth_max: u32) void {
        assert(table.count <= go_shadow_max);

        for (0..go_shadow_max) |_| {
            if (table.count == 0) return;
            if (table.entries[table.count - 1].depth <= depth_max) return;

            table.count -= 1;
        }
    }

    fn push(table: *GoShadowTable, options: struct { depth: u32, name_hash: u32 }) void {
        assert(table.count <= go_shadow_max);
        assert(options.name_hash != 0);

        if (table.count >= go_shadow_max) return;

        table.entries[table.count] = .{ .depth = options.depth, .name_hash = options.name_hash };
        table.count += 1;
    }
};

const GoTokKind = enum(u8) {
    colon_equal,
    comma,
    dot,
    eof,
    ident,
    lbrace,
    lparen,
    other,
    rbrace,
    rparen,
    star,
};

const GoTok = struct {
    kind: GoTokKind,
    text: []const u8,
};

const GoLexer = struct {
    position: usize = 0,
    source: []const u8,

    fn next(lexer: *GoLexer) GoTok {
        assert(lexer.position <= lexer.source.len);
        assert(lexer.source.len <= std.math.maxInt(u32));

        lexer.skip_ignored();
        if (lexer.position >= lexer.source.len) return .{ .kind = .eof, .text = "" };

        const start = lexer.position;
        const character = lexer.source[start];

        if (is_ident_start(character)) {
            lexer.position += 1;

            for (0..lexer.source.len - start) |_| {
                if (lexer.position >= lexer.source.len) break;
                if (!is_ident_continue(lexer.source[lexer.position])) break;

                lexer.position += 1;
            }

            return .{ .kind = .ident, .text = lexer.source[start..lexer.position] };
        }

        const is_quote = character == '"' or character == '\'' or character == '`';

        if (is_quote) {
            lexer.skip_literal(character);
            return .{ .kind = .other, .text = "" };
        }

        const declares = character == ':' and
            start + 1 < lexer.source.len and
            lexer.source[start + 1] == '=';

        if (declares) {
            lexer.position += 2;
            return .{ .kind = .colon_equal, .text = lexer.source[start..lexer.position] };
        }

        lexer.position += 1;

        const kind: GoTokKind = switch (character) {
            '(' => .lparen,
            ')' => .rparen,
            '{' => .lbrace,
            '}' => .rbrace,
            '.' => .dot,
            '*' => .star,
            ',' => .comma,
            else => .other,
        };

        return .{ .kind = kind, .text = lexer.source[start..lexer.position] };
    }

    fn skip_ignored(lexer: *GoLexer) void {
        assert(lexer.position <= lexer.source.len);
        assert(lexer.source.len <= std.math.maxInt(u32));

        const limit = lexer.source.len - lexer.position + 1;

        for (0..limit) |_| {
            if (lexer.position >= lexer.source.len) return;

            const character = lexer.source[lexer.position];

            const is_space = character == ' ' or character == '\t' or character == '\r' or
                character == '\n';

            if (is_space) {
                lexer.position += 1;
                continue;
            }

            if (character == '/') {
                if (lexer.position + 1 < lexer.source.len) {
                    const after = lexer.source[lexer.position + 1];

                    if (after == '/') {
                        lexer.skip_line_comment();
                        continue;
                    }

                    if (after == '*') {
                        lexer.skip_block_comment();
                        continue;
                    }
                }
            }

            return;
        }
    }

    fn skip_line_comment(lexer: *GoLexer) void {
        assert(lexer.position + 1 < lexer.source.len);
        assert(lexer.source[lexer.position] == '/');

        lexer.position += 2;

        for (0..lexer.source.len - lexer.position + 1) |_| {
            if (lexer.position >= lexer.source.len) return;

            const character = lexer.source[lexer.position];

            lexer.position += 1;

            if (character == '\n') return;
        }
    }

    fn skip_block_comment(lexer: *GoLexer) void {
        assert(lexer.position + 1 < lexer.source.len);
        assert(lexer.source[lexer.position] == '/');

        lexer.position += 2;

        for (0..lexer.source.len - lexer.position + 1) |_| {
            if (lexer.position + 1 >= lexer.source.len) {
                lexer.position = lexer.source.len;
                return;
            }

            if (lexer.source[lexer.position] == '*') {
                if (lexer.source[lexer.position + 1] == '/') {
                    lexer.position += 2;
                    return;
                }
            }

            lexer.position += 1;
        }
    }

    fn skip_literal(lexer: *GoLexer, quote: u8) void {
        assert(lexer.position < lexer.source.len);
        assert(lexer.source[lexer.position] == quote);

        lexer.position += 1;

        for (0..lexer.source.len - lexer.position + 1) |_| {
            if (lexer.position >= lexer.source.len) return;

            const character = lexer.source[lexer.position];

            lexer.position += 1;

            if (character == quote) return;

            const escapes = quote != '`' and character == '\\' and
                lexer.position < lexer.source.len;

            if (escapes) {
                lexer.position += 1;
            }
        }
    }
};

const PyImportKind = enum(u8) {
    from_empty,
    module,
    symbol,
};

const PyImportEntry = struct {
    kind: PyImportKind,
    level: u8,
    local_hash: u32,
    module_buffer: [py_name_bytes_max]u8 = undefined,
    module_length: u8 = 0,
    is_rebound: bool = false,
    owner_node: u16 = cross_node_none,
    remote_buffer: [py_name_bytes_max]u8 = undefined,
    remote_hash: u32 = 0,
    remote_length: u8 = 0,

    fn module_slice(entry: *const PyImportEntry) []const u8 {
        assert(entry.module_length <= py_name_bytes_max);

        return entry.module_buffer[0..entry.module_length];
    }

    fn remote_slice(entry: *const PyImportEntry) []const u8 {
        assert(entry.remote_length <= py_name_bytes_max);

        return entry.remote_buffer[0..entry.remote_length];
    }
};

const PyImportTable = struct {
    count: u32 = 0,
    entries: [py_import_max]PyImportEntry = undefined,

    fn find_exact(
        table: *const PyImportTable,
        owner_node: u16,
        local_hash: u32,
    ) ?*const PyImportEntry {
        assert(table.count <= py_import_max);
        assert(local_hash != 0);

        for (table.entries[0..table.count]) |*entry| {
            if (entry.is_rebound) continue;
            if (entry.owner_node != owner_node) continue;
            if (entry.local_hash == local_hash) return entry;
        }

        return null;
    }

    fn rebind(table: *PyImportTable, local_hash: u32) void {
        assert(table.count <= py_import_max);
        assert(local_hash != 0);

        for (table.entries[0..table.count]) |*entry| {
            if (entry.owner_node != cross_node_none) continue;
            if (entry.local_hash == local_hash) entry.is_rebound = true;
        }
    }

    fn push(
        table: *PyImportTable,
        options: *const struct {
            kind: PyImportKind,
            level: u32,
            local_name: []const u8,
            module_name: []const u8,
            owner_node: u16 = cross_node_none,
            remote_name: []const u8,
        },
    ) void {
        assert(table.count <= py_import_max);
        assert(options.local_name.len > 0);

        if (table.count >= py_import_max) return;
        if (options.level > std.math.maxInt(u8)) return;
        if (options.module_name.len > py_name_bytes_max) return;
        if (options.remote_name.len > py_name_bytes_max) return;

        const local_hash = hash_name(options.local_name);
        if (table.find_exact(options.owner_node, local_hash) != null) return;

        var entry: PyImportEntry = .{
            .kind = options.kind,
            .level = @intCast(options.level),
            .local_hash = local_hash,
            .module_length = @intCast(options.module_name.len),
            .owner_node = options.owner_node,
            .remote_hash = if (options.remote_name.len > 0) hash_name(options.remote_name) else 0,
            .remote_length = @intCast(options.remote_name.len),
        };

        if (options.module_name.len > 0) {
            @memcpy(entry.module_buffer[0..options.module_name.len], options.module_name);
        }

        if (options.remote_name.len > 0) {
            @memcpy(entry.remote_buffer[0..options.remote_name.len], options.remote_name);
        }

        table.entries[table.count] = entry;
        table.count += 1;
    }
};

const PyScopedName = struct {
    name_hash: u32,
    owner_node: u16,
};

const PyShadowTable = struct {
    global_count: u32 = 0,
    globals: [py_global_max]PyScopedName = undefined,
    shadow_count: u32 = 0,
    shadows: [py_shadow_max]PyScopedName = undefined,

    fn is_shadowed(table: *const PyShadowTable, owner_node: u16, name_hash: u32) bool {
        assert(table.shadow_count <= py_shadow_max);
        assert(name_hash != 0);

        for (table.globals[0..table.global_count]) |item| {
            if (item.owner_node == owner_node) {
                if (item.name_hash == name_hash) return false;
            }
        }

        for (table.shadows[0..table.shadow_count]) |item| {
            if (item.owner_node == owner_node) {
                if (item.name_hash == name_hash) return true;
            }
        }

        return false;
    }

    fn push_global(table: *PyShadowTable, owner_node: u16, name_hash: u32) void {
        assert(table.global_count <= py_global_max);
        assert(name_hash != 0);

        if (table.global_count >= py_global_max) return;

        for (table.globals[0..table.global_count]) |item| {
            if (item.owner_node == owner_node) {
                if (item.name_hash == name_hash) return;
            }
        }

        table.globals[table.global_count] = .{ .name_hash = name_hash, .owner_node = owner_node };
        table.global_count += 1;
    }

    fn push_shadow(table: *PyShadowTable, owner_node: u16, name_hash: u32) void {
        assert(table.shadow_count <= py_shadow_max);
        assert(name_hash != 0);

        if (table.shadow_count >= py_shadow_max) return;

        for (table.shadows[0..table.shadow_count]) |item| {
            if (item.owner_node == owner_node) {
                if (item.name_hash == name_hash) return;
            }
        }

        table.shadows[table.shadow_count] = .{ .name_hash = name_hash, .owner_node = owner_node };
        table.shadow_count += 1;
    }
};

const PyPendingImport = struct {
    active: bool = false,
    backslash: bool = false,
    level: u32 = 0,
    module_buffer: [py_name_bytes_max]u8 = undefined,
    module_length: u8 = 0,
    owner_node: u16 = cross_node_none,
    plain: bool = false,

    fn module_slice(pending: *const PyPendingImport) []const u8 {
        assert(pending.module_length <= py_name_bytes_max);

        return pending.module_buffer[0..pending.module_length];
    }
};

const PyScopeKind = enum(u8) {
    class_scope,
    def_scope,
};

const PyScope = struct {
    class_hash: u32,
    indent: u16,
    kind: PyScopeKind,
    node: u16,
};

const PyExpressionKind = enum { comprehension, lambda, lambda_parameters };

const PyExpressionScope = struct {
    count: u32 = 0,
    depth: u32,
    expects_name: bool = true,
    kind: PyExpressionKind,
    name_hashes: [py_expression_name_max]u32 = undefined,

    fn holds(scope: *const PyExpressionScope, name_hash: u32) bool {
        assert(scope.count <= py_expression_name_max);
        assert(name_hash != 0);

        if (scope.kind == .lambda_parameters) return false;
        return std.mem.findScalar(u32, scope.name_hashes[0..scope.count], name_hash) != null;
    }

    fn push(scope: *PyExpressionScope, name: []const u8) void {
        assert(scope.count <= py_expression_name_max);
        assert(name.len > 0);

        if (scope.count == py_expression_name_max) return;

        scope.name_hashes[scope.count] = hash_name(name);
        scope.count += 1;
    }

    fn step_parameter(scope: *PyExpressionScope, name: []const u8) void {
        assert(scope.kind == .lambda_parameters);
        assert(name.len > 0);

        if (!scope.expects_name) return;

        scope.push(name);
        scope.expects_name = false;
    }
};

const PyScanState = struct {
    bracket_depth: u32 = 0,
    expression_count: u32 = 0,
    expressions: [py_expression_scope_max]PyExpressionScope = undefined,
    pending_def_node: u16 = cross_node_none,
    pending_import: PyPendingImport = .{},
    scope_count: u32 = 0,
    scopes: [py_scope_max]PyScope = undefined,
    triple_quote: u8 = 0,

    fn pop_to_indent(state: *PyScanState, indent: u16) void {
        assert(state.scope_count <= py_scope_max);

        for (0..py_scope_max) |_| {
            if (state.scope_count == 0) return;
            if (state.scopes[state.scope_count - 1].indent < indent) return;

            state.scope_count -= 1;
        }
    }

    fn def_current(state: *const PyScanState) ?u16 {
        assert(state.scope_count <= py_scope_max);

        for (0..state.scope_count) |step| {
            const item = state.scopes[state.scope_count - 1 - step];
            if (item.kind == .def_scope) return item.node;
        }

        return null;
    }

    fn class_hash_current(state: *const PyScanState) u32 {
        assert(state.scope_count <= py_scope_max);

        for (0..state.scope_count) |step| {
            const item = state.scopes[state.scope_count - 1 - step];
            if (item.kind == .class_scope) return item.class_hash;
        }

        return 0;
    }

    fn expression_holds(state: *const PyScanState, name_hash: u32) bool {
        assert(state.expression_count <= py_expression_scope_max);
        assert(name_hash != 0);

        for (state.expressions[0..state.expression_count]) |*scope| {
            if (scope.holds(name_hash)) return true;
        }

        return false;
    }

    fn expression_last(state: *PyScanState) ?*PyExpressionScope {
        assert(state.expression_count <= py_expression_scope_max);

        if (state.expression_count == 0) return null;
        return &state.expressions[state.expression_count - 1];
    }

    fn expression_push(state: *PyScanState, scope: *const PyExpressionScope) void {
        assert(state.expression_count <= py_expression_scope_max);
        assert(scope.count <= py_expression_name_max);

        if (state.expression_count == py_expression_scope_max) return;

        state.expressions[state.expression_count] = scope.*;
        state.expression_count += 1;
    }

    fn expressions_close(state: *PyScanState) void {
        assert(state.expression_count <= py_expression_scope_max);

        for (0..py_expression_scope_max) |_| {
            const scope = state.expression_last() orelse return;
            if (scope.depth <= state.bracket_depth) return;

            state.expression_count -= 1;
        }
    }

    fn lambda_end(state: *PyScanState) void {
        assert(state.expression_count <= py_expression_scope_max);

        for (0..py_expression_scope_max) |_| {
            const scope = state.expression_last() orelse return;
            if (scope.kind != .lambda) return;
            if (scope.depth != state.bracket_depth) return;

            state.expression_count -= 1;
        }
    }

    fn lambda_step(state: *PyScanState, byte: u8) void {
        assert(state.expression_count <= py_expression_scope_max);

        if (byte == ',') state.lambda_end();

        const scope = state.expression_last() orelse return;
        if (scope.kind != .lambda_parameters) return;
        if (scope.depth != state.bracket_depth) return;

        switch (byte) {
            ',' => scope.expects_name = true,
            ':' => scope.kind = .lambda,
            else => {},
        }
    }

    fn push_scope(state: *PyScanState, scope: PyScope) void {
        assert(state.scope_count <= py_scope_max);

        if (state.scope_count >= py_scope_max) return;

        state.scopes[state.scope_count] = scope;
        state.scope_count += 1;
    }
};

const ZigFileContext = struct {
    fields_table: ?*const ZigFieldTable = null,
    file_id: u16,
    file_path: []const u8,
    front: *const Front,
    imports_table: ?*ZigImportTable = null,
    depth_next: u8,
    root_context: ?*const Context = null,
    source: []const u8,
};

const GoChain = struct {
    broken: bool = false,
    hashes: [go_selector_chain_max + 2]u32 = undefined,
    length: u8 = 0,

    fn reset(chain: *GoChain) void {
        assert(chain.length <= go_selector_chain_max + 2);

        chain.broken = false;
        chain.length = 0;
    }

    fn step_ident(chain: *GoChain, dot_previous: bool, hash: u32) void {
        assert(hash != 0);
        assert(chain.length <= go_selector_chain_max + 2);

        if (dot_previous) {
            const unfit = chain.broken or chain.length == 0 or
                chain.length >= go_selector_chain_max + 2;

            if (unfit) {
                chain.broken = true;
                chain.length = 0;
                return;
            }

            chain.hashes[chain.length] = hash;
            chain.length += 1;

            return;
        }

        chain.broken = false;
        chain.hashes[0] = hash;
        chain.length = 1;
    }
};

const GoBodyState = struct {
    after_variable: bool = false,
    chain: GoChain = .{},
    depth: u32 = 1,
    lhs: [8]u32 = undefined,
    lhs_count: u32 = 0,
    prev1: GoTok = .{ .kind = .other, .text = "" },
    prev2: GoTok = .{ .kind = .other, .text = "" },
    shadowed: GoShadowTable = .{},

    fn reset_statement(state: *GoBodyState) void {
        assert(state.depth > 0);
        assert(state.lhs_count <= 8);

        state.after_variable = false;
        state.lhs_count = 0;
        state.chain.reset();
    }
};

const PyExternalFile = struct {
    body: []const u8,
    file_id: u16,
    file_path: []const u8,
    depth_next: u8,
};

const PyExternalTables = struct {
    def_count: u32 = 0,
    def_names: [py_def_max]PyScopedName = undefined,
    def_nodes: [py_def_max]u16 = undefined,
    imports: PyImportTable = .{},
    shadows: PyShadowTable = .{},

    fn def_push(tables: *PyExternalTables, name: PyScopedName, node: u16) void {
        assert(tables.def_count <= py_def_max);
        assert(node != cross_node_none);

        if (tables.def_count == py_def_max) return;

        tables.def_names[tables.def_count] = name;
        tables.def_nodes[tables.def_count] = node;
        tables.def_count += 1;
    }
};

const PyScopedLookup = union(enum) {
    imported: *const PyImportEntry,
    module_local,
    shadowed: u16,
};

const PyTokWindow = struct {
    prev1: GoTok = .{ .kind = .other, .text = "" },
    prev2: GoTok = .{ .kind = .other, .text = "" },
    prev3: GoTok = .{ .kind = .other, .text = "" },

    fn push(window: *PyTokWindow, token: *const GoTok) void {
        assert(token.text.len <= std.math.maxInt(u32));

        window.prev3 = window.prev2;
        window.prev2 = window.prev1;
        window.prev1 = token.*;
    }
};

const cross_depth_max: u32 = 6;
const cross_edge_max: u32 = 4_096;
const cross_file_max: u32 = 64;
const cross_file_none: u16 = std.math.maxInt(u16);
const cross_node_max: u32 = 2_048;
const cross_node_none: u16 = std.math.maxInt(u16);
const cross_node_slot_count: u32 = 4_096;
const cross_path_bytes_max: u32 = 512;
const cross_probe_max: u32 = 64;
const go_directory_entry_max: u32 = 1_024;
const go_field_max: u32 = 512;
const go_file_scan_max: u32 = 512;
const go_pending_selector_max: u32 = 128;
const go_scan_token_max: u32 = 65_536;
const go_selector_chain_max: u32 = 4;
const go_shadow_max: u32 = 64;
const import_segment_max: u32 = 16;
const local_fn_max: u32 = 2_048;
const local_type_max: u32 = 32;
const peel_depth_max: u32 = 8;
const py_def_max: u32 = 512;
const py_expression_name_max: u32 = 8;
const py_expression_scope_max: u32 = 8;
const py_global_max: u32 = 128;
const py_import_max: u32 = 128;
const py_name_bytes_max: u32 = 128;
const py_scan_step_max: u32 = 65_536;
const py_scope_max: u32 = 16;
const py_shadow_max: u32 = 512;
const zig_field_max: u32 = 512;
const zig_import_max: u32 = 256;

const go_builtins = [_][]const u8{
    "any",
    "append",
    "bool",
    "byte",
    "cap",
    "clear",
    "close",
    "comparable",
    "complex",
    "complex128",
    "complex64",
    "copy",
    "delete",
    "error",
    "float32",
    "float64",
    "imag",
    "int",
    "int16",
    "int32",
    "int64",
    "int8",
    "len",
    "make",
    "max",
    "min",
    "new",
    "panic",
    "print",
    "println",
    "real",
    "recover",
    "rune",
    "string",
    "uint",
    "uint16",
    "uint32",
    "uint64",
    "uint8",
    "uintptr",
};

const go_keywords = [_][]const u8{
    "break",
    "case",
    "chan",
    "const",
    "continue",
    "default",
    "defer",
    "else",
    "fallthrough",
    "for",
    "func",
    "go",
    "goto",
    "if",
    "import",
    "interface",
    "map",
    "package",
    "range",
    "return",
    "select",
    "struct",
    "switch",
    "type",
    "var",
};

const py_keywords = [_][]const u8{
    "and",
    "as",
    "assert",
    "async",
    "await",
    "break",
    "class",
    "continue",
    "def",
    "del",
    "elif",
    "else",
    "except",
    "finally",
    "for",
    "from",
    "global",
    "if",
    "import",
    "in",
    "is",
    "lambda",
    "nonlocal",
    "not",
    "or",
    "pass",
    "raise",
    "return",
    "try",
    "while",
    "with",
    "yield",
};

pub fn mark_cycles(context: *const Context, extra: *ExtraGraph) void {
    assert(context.tables.functions().len <= std.math.maxInt(u32));
    assert(extra.edge_count <= std.math.maxInt(u32));

    const imports = context.imports orelse return;
    if (context.path.len == 0) return;
    if (context.tables.functions().len == 0) return;

    var root_buffer: [cross_path_bytes_max]u8 = undefined;
    const root_path = decode_and_canonicalize(imports, context.path, &root_buffer) orelse return;

    switch (context.front.language) {
        .go => go_mark_cycles(context, extra, imports, root_path),
        .python => {
            var absolute_buffer: [cross_path_bytes_max]u8 = undefined;

            const absolute_path = python_modules.path_absolute(
                imports.io,
                root_path,
                &absolute_buffer,
            ) orelse return;

            python_mark_cycles(context, extra, imports, absolute_path);
        },
        .zig => zig_mark_cycles(context, extra, imports, root_path),
        else => {},
    }
}

fn hash_name(text: []const u8) u32 {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    const digest = std.hash.Fnv1a_32.hash(text);

    return if (digest == 0) 1 else digest;
}

fn is_ident_start(character: u8) bool {
    return (character >= 'a' and character <= 'z') or (character >= 'A' and character <= 'Z') or
        character == '_';
}

fn is_ident_continue(character: u8) bool {
    return is_ident_start(character) or (character >= '0' and character <= '9');
}

fn decode_and_canonicalize(
    imports: *Imports,
    raw_path: []const u8,
    out: *[cross_path_bytes_max]u8,
) ?[]const u8 {
    assert(raw_path.len > 0);
    assert(out.len == cross_path_bytes_max);

    const decoded: []const u8 = blk: {
        scylla.uri.decode(&imports.located, raw_path) catch |err| switch (err) {
            error.Overflow => return null,
            error.SchemeNotFile => break :blk raw_path,
        };

        break :blk imports.located.const_slice();
    };

    if (decoded.len == 0) return null;

    return canonicalize_path(decoded, out);
}

fn canonicalize_path(raw: []const u8, out: *[cross_path_bytes_max]u8) ?[]const u8 {
    assert(raw.len > 0);
    assert(out.len == cross_path_bytes_max);

    const parts: scylla.path.Join = if (scylla.path.is_absolute(raw)) .{
        .base = "/",
        .relative = if (raw[0] == '/') raw[1..] else raw,
    } else .{
        .base = ".",
        .relative = raw,
    };

    const joined_length = scylla.path.join(out, &parts) catch |err| switch (err) {
        error.Overflow => return null,
    };

    if (joined_length == 0) return null;

    return out[0..joined_length];
}

fn mark_cross_sccs(graph: *const CrossGraph, extra: *ExtraGraph) void {
    const count = graph.node_count;

    assert(count <= cross_node_max);
    assert(graph.edge_count <= cross_edge_max);

    if (count == 0) return;
    if (graph.edge_count == 0) return;

    var state: TarjanState = .{};

    build_csr(graph, &state);

    for (0..count) |root_index| {
        const root: u16 = @intCast(root_index);
        if (state.disc[root] != 0) continue;

        tarjan_from_root(graph, &state, extra, root);
    }
}

fn build_csr(graph: *const CrossGraph, state: *TarjanState) void {
    const count = graph.node_count;

    assert(count <= cross_node_max);
    assert(graph.edge_count <= cross_edge_max);

    for (graph.edges[0..graph.edge_count]) |edge| {
        state.adj_head[edge.source + 1] += 1;
    }

    for (1..count + 1) |index| {
        state.adj_head[index] += state.adj_head[index - 1];
    }

    var write_cursor: [cross_node_max]u16 = undefined;

    for (0..count) |index| {
        write_cursor[index] = state.adj_head[index];
    }

    for (graph.edges[0..graph.edge_count]) |edge| {
        const slot = write_cursor[edge.source];

        state.adj_targets[slot] = edge.target;
        write_cursor[edge.source] = slot + 1;
    }
}

fn tarjan_from_root(
    graph: *const CrossGraph,
    state: *TarjanState,
    extra: *ExtraGraph,
    root: u16,
) void {
    assert(root < graph.node_count);
    assert(state.disc[root] == 0);

    state.time += 1;
    state.disc[root] = state.time;
    state.low[root] = state.time;
    state.tarjan_stack[state.tarjan_top] = root;
    state.tarjan_top += 1;
    state.on_stack[root] = true;
    state.dfs_node[0] = root;
    state.dfs_edge[0] = state.adj_head[root];

    var dfs_top: u32 = 1;
    const step_limit = cross_node_max * 2 + cross_edge_max * 2;

    for (0..step_limit) |_| {
        if (dfs_top == 0) return;

        const u = state.dfs_node[dfs_top - 1];
        const ei = state.dfs_edge[dfs_top - 1];

        if (ei < state.adj_head[u + 1]) {
            state.dfs_edge[dfs_top - 1] = ei + 1;

            const v = state.adj_targets[ei];

            if (state.disc[v] == 0) {
                state.time += 1;
                state.disc[v] = state.time;
                state.low[v] = state.time;
                state.tarjan_stack[state.tarjan_top] = v;
                state.tarjan_top += 1;
                state.on_stack[v] = true;
                state.dfs_node[dfs_top] = v;
                state.dfs_edge[dfs_top] = state.adj_head[v];
                dfs_top += 1;
            } else if (state.on_stack[v]) {
                if (state.disc[v] < state.low[u]) state.low[u] = state.disc[v];
            } else {}

            continue;
        }

        dfs_top -= 1;

        if (dfs_top > 0) {
            const parent = state.dfs_node[dfs_top - 1];
            if (state.low[u] < state.low[parent]) state.low[parent] = state.low[u];
        }

        if (state.low[u] == state.disc[u]) {
            tarjan_emit_scc(graph, state, extra, u);
        }
    }
}

fn tarjan_emit_scc(
    graph: *const CrossGraph,
    state: *TarjanState,
    extra: *ExtraGraph,
    root: u16,
) void {
    assert(state.tarjan_top > 0);
    assert(state.tarjan_top <= cross_node_max);

    const top_old = state.tarjan_top;
    var has_external = false;
    var has_local = false;

    for (0..cross_node_max) |_| {
        if (state.tarjan_top == 0) break;

        state.tarjan_top -= 1;

        const member = state.tarjan_stack[state.tarjan_top];

        state.on_stack[member] = false;

        if (graph.nodes[member].file_id == 0) {
            has_local = true;
        } else {
            has_external = true;
        }

        if (member == root) break;
    }

    if (!has_external) return;
    if (!has_local) return;

    for (state.tarjan_stack[state.tarjan_top..top_old]) |member| {
        const node = graph.nodes[member];
        if (node.file_id != 0) continue;
        if (node.local_row == cross_node_none) continue;

        extra.mark_cross_file(node.local_row);
    }
}

fn zig_mark_cycles(
    context: *const Context,
    extra: *ExtraGraph,
    imports: *Imports,
    root_path: []const u8,
) void {
    assert(context.front.language == .zig);
    assert(root_path.len > 0);

    var graph: CrossGraph = .{};

    graph.init_root(root_path);

    var root_imports: ZigImportTable = .{};

    zig_collect_imports(
        &graph,
        imports,
        &.{
            .file_id = 0,
            .file_path = root_path,
            .front = context.front,
            .depth_next = 1,
            .source = context.source,
        },
        &root_imports,
    );

    if (root_imports.count == 0) {
        if (!zig_has_inline_import_call(context.front, context.source)) return;
    }

    var root_fields: ZigFieldTable = .{};

    zig_collect_fields(context.front, context.source, &root_fields);
    zig_register_root_functions(&graph, context);
    zig_scan_file_calls(&graph, imports, &.{
        .fields_table = &root_fields,
        .file_id = 0,
        .file_path = root_path,
        .front = context.front,
        .imports_table = &root_imports,
        .depth_next = 1,
        .root_context = context,
        .source = context.source,
    });

    if (!graph.has_external_edge()) return;

    graph.seed_local_edges(context, extra);

    for (0..cross_file_max) |_| {
        graph.propagate_reached();

        const fid = graph.next_unscanned_reached_file() orelse break;

        zig_scan_external_file(&graph, imports, fid);
    }

    mark_cross_sccs(&graph, extra);
}

fn zig_scan_external_file(graph: *CrossGraph, imports: *Imports, fid: u16) void {
    assert(fid > 0);
    assert(fid < graph.file_count);
    assert(!graph.files[fid].scanned);

    graph.files[fid].scanned = true;

    var path_buffer: [cross_path_bytes_max]u8 = undefined;
    const path_slice = graph.files[fid].slice();

    @memcpy(path_buffer[0..path_slice.len], path_slice);

    const target_path = path_buffer[0..path_slice.len];
    const opened = imports.open(&.{
        .from = target_path,
        .specifier = std.Io.Dir.path.basename(target_path),
    }) orelse return;

    const depth_next = graph.files[fid].depth +| 1;
    var extension_imports: ZigImportTable = .{};
    var extension_fields: ZigFieldTable = .{};

    zig_collect_imports(
        graph,
        imports,
        &.{
            .file_id = fid,
            .file_path = target_path,
            .front = opened.front,
            .depth_next = depth_next,
            .source = opened.source,
        },
        &extension_imports,
    );

    zig_collect_fields(opened.front, opened.source, &extension_fields);
    zig_register_external_functions(graph, fid, opened.front, opened.source);
    zig_scan_file_calls(graph, imports, &.{
        .fields_table = &extension_fields,
        .file_id = fid,
        .file_path = target_path,
        .front = opened.front,
        .imports_table = &extension_imports,
        .depth_next = depth_next,
        .source = opened.source,
    });
}

fn zig_has_inline_import_call(front: *const Front, source: []const u8) bool {
    assert(front.language == .zig);
    assert(source.len <= std.math.maxInt(u32));

    for (front.nodes_of(.call)) |node| {
        const view = (front.view(node) orelse continue).zig;
        if (view.kind() != .builtin_call) continue;

        const position = view.token_first(.builtin) orelse continue;
        if (std.mem.eql(u8, view.token_at(position).text(source), "@import")) return true;
    }

    return false;
}

fn zig_collect_fields(front: *const Front, source: []const u8, table: *ZigFieldTable) void {
    assert(front.language == .zig);
    assert(table.count == 0);
    assert(source.len == front.source.len);

    if (front.view(0)) |root_view| {
        zig_collect_container_fields(root_view.zig, source, 0, table);
    }

    for (front.nodes_of(.@"struct")) |node| {
        const view = (front.view(node) orelse continue).zig;
        if (view.kind() != .container_decl) continue;

        const owner = view.parent() orelse continue;
        if (owner.kind() != .var_decl) continue;

        const declaration = owner.as_declaration() orelse continue;
        const position = declaration.name_token() orelse continue;
        const name = owner.token_at(position).text(source);
        if (name.len == 0) continue;

        zig_collect_container_fields(view, source, hash_name(name), table);
    }
}

fn zig_collect_container_fields(
    container: ZigView,
    source: []const u8,
    container_hash: u32,
    table: *ZigFieldTable,
) void {
    assert(container.index() < container.tree.count());
    assert(table.count <= zig_field_max);
    assert(container.span().end() <= source.len);
    assert((container_hash == 0) == (container.index() == 0));

    var fields = container.children_of(.container_field);

    for (0..fields.remaining) |_| {
        const field_view = fields.next() orelse break;
        const field = field_view.as_field() orelse continue;
        const position = field.name_token() orelse continue;
        const name = field_view.token_at(position).text(source);
        if (name.len == 0) continue;

        const colon = field_view.token_first(.colon) orelse continue;
        const stop = field_view.token_first(.equal) orelse field_view.token_end();

        const type_node = zig_field_type_between(field_view, .{
            .colon = colon,
            .stop = stop,
        }) orelse continue;

        const parsed = zig_extract_type_reference(source, type_node) orelse continue;

        table.push(.{
            .container_hash = container_hash,
            .field_hash = hash_name(name),
            .module_hash = parsed.module_hash,
            .type_hash = parsed.type_hash,
        });
    }
}

fn zig_field_type_between(field_view: ZigView, bounds: struct { colon: u32, stop: u32 }) ?ZigView {
    assert(field_view.kind() == .container_field);
    assert(bounds.colon <= bounds.stop);

    var children = field_view.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.token_start() <= bounds.colon) continue;
        if (child.token_end() > bounds.stop) continue;
        return child;
    }

    return null;
}

fn zig_extract_type_reference(
    source: []const u8,
    type_node: ZigView,
) ?struct { module_hash: u32, type_hash: u32 } {
    assert(type_node.index() < type_node.tree.count());
    assert(source.len <= std.math.maxInt(u32));

    var current = type_node;

    for (0..peel_depth_max) |_| {
        switch (current.kind()) {
            .array_type, .grouped_expression, .optional_type, .ptr_type => {
                current = current.children().last() orelse return null;
            },
            else => break,
        }
    }

    if (current.kind() == .identifier_node) {
        const text = current.text(source);
        if (text.len == 0) return null;

        return .{ .module_hash = 0, .type_hash = hash_name(text) };
    }

    if (current.kind() != .field_access) return null;

    const lhs = zig_unwrap_parens(current.child_first() orelse return null);
    if (lhs.kind() != .identifier_node) return null;

    const member_span = zig_field_access_member(current) orelse return null;
    const module_text = lhs.text(source);
    const type_text = member_span.text(source);
    if (module_text.len == 0) return null;
    if (type_text.len == 0) return null;

    return .{ .module_hash = hash_name(module_text), .type_hash = hash_name(type_text) };
}

fn zig_collect_imports(
    graph: *CrossGraph,
    imports: *Imports,
    file: *const ZigFileContext,
    table: *ZigImportTable,
) void {
    assert(file.front.language == .zig);
    assert(file.file_path.len > 0);

    for (file.front.nodes_of(.declaration)) |node| {
        const view = (file.front.view(node) orelse continue).zig;
        if (view.kind() != .var_decl) continue;
        if (!zig_is_top_or_container_declaration(view)) continue;

        const declaration = view.as_declaration() orelse continue;
        const name_position = declaration.name_token() orelse continue;
        const local_name = view.token_at(name_position).text(file.source);
        if (local_name.len == 0) continue;

        const value = zig_unwrap_parens(declaration.value() orelse continue);

        zig_record_direct_import(graph, imports, file, table, .{
            .local_name = local_name,
            .value = value,
        });
    }

    for (file.front.nodes_of(.declaration)) |node| {
        const view = (file.front.view(node) orelse continue).zig;
        if (view.kind() != .var_decl) continue;
        if (!zig_is_top_or_container_declaration(view)) continue;

        const declaration = view.as_declaration() orelse continue;
        const name_position = declaration.name_token() orelse continue;
        const local_name = view.token_at(name_position).text(file.source);
        if (local_name.len == 0) continue;

        const value = zig_unwrap_parens(declaration.value() orelse continue);
        if (value.kind() != .field_access) continue;

        zig_record_chained_import(graph, imports, file, table, .{
            .local_name = local_name,
            .value = value,
        });
    }
}

fn zig_record_direct_import(
    graph: *CrossGraph,
    imports: *Imports,
    file: *const ZigFileContext,
    table: *ZigImportTable,
    options: struct { local_name: []const u8, value: ZigView },
) void {
    assert(options.local_name.len > 0);
    assert(file.file_path.len > 0);

    const local_hash = hash_name(options.local_name);

    if (options.value.kind() == .builtin_call) {
        const builtin_position = options.value.token_first(.builtin) orelse return;
        const builtin_name = options.value.token_at(builtin_position).text(file.source);

        if (std.mem.eql(u8, builtin_name, "@This")) {
            if (table.self_type_hash == 0) table.self_type_hash = local_hash;
            return;
        }

        if (!std.mem.eql(u8, builtin_name, "@import")) return;

        const specifier = zig_import_specifier_span(file.source, options.value) orelse return;

        table.push(.{
            .kind = .module,
            .member_hash = 0,
            .name_hash = local_hash,
            .specifier = specifier,
        });

        return;
    }

    if (options.value.kind() != .field_access) return;

    const lhs = zig_unwrap_parens(options.value.child_first() orelse return);
    if (lhs.kind() != .builtin_call) return;

    const builtin_position = lhs.token_first(.builtin) orelse return;
    if (!std.mem.eql(u8, lhs.token_at(builtin_position).text(file.source), "@import")) return;

    const member_span = zig_field_access_member(options.value) orelse return;
    const member_text = member_span.text(file.source);
    if (member_text.len == 0) return;

    const specifier = zig_import_specifier_span(file.source, lhs) orelse return;
    const member_hash = hash_name(member_text);

    table.push(.{
        .kind = .member,
        .member_hash = member_hash,
        .name_hash = local_hash,
        .specifier = specifier,
    });

    if (file.file_id != 0) {
        zig_maybe_add_reexport_edge(graph, imports, file, .{
            .local_hash = local_hash,
            .member_hash = member_hash,
            .specifier = specifier,
        });
    }
}

fn zig_record_chained_import(
    graph: *CrossGraph,
    imports: *Imports,
    file: *const ZigFileContext,
    table: *ZigImportTable,
    options: struct { local_name: []const u8, value: ZigView },
) void {
    assert(options.value.kind() == .field_access);
    assert(options.local_name.len > 0);
    assert(file.front.language == .zig);

    const lhs = zig_unwrap_parens(options.value.child_first() orelse return);
    if (lhs.kind() != .identifier_node) return;

    const lhs_text = lhs.text(file.source);
    if (lhs_text.len == 0) return;

    const base = table.find(hash_name(lhs_text)) orelse return;
    if (base.kind != .module) return;

    const member_span = zig_field_access_member(options.value) orelse return;
    const member_text = member_span.text(file.source);
    if (member_text.len == 0) return;

    const local_hash = hash_name(options.local_name);
    const member_hash = hash_name(member_text);

    table.push(.{
        .kind = .member,
        .member_hash = member_hash,
        .name_hash = local_hash,
        .specifier = base.specifier,
        .target_file_id = base.target_file_id,
    });

    if (file.file_id != 0) {
        zig_maybe_add_reexport_edge(graph, imports, file, .{
            .local_hash = local_hash,
            .member_hash = member_hash,
            .specifier = base.specifier,
        });
    }
}

fn zig_maybe_add_reexport_edge(
    graph: *CrossGraph,
    imports: *Imports,
    file: *const ZigFileContext,
    options: struct { local_hash: u32, member_hash: u32, specifier: Span },
) void {
    assert(file.file_id != 0);
    assert(options.local_hash != 0);

    var target_fid: u16 = cross_file_none;

    if (graph.find_node(file.file_id, .{
        .container_hash = 0,
        .name_hash = options.local_hash,
    })) |source| {
        target_fid = zig_resolve_specifier(graph, imports, file, options.specifier) orelse return;

        const destination = graph.intern_node(.{
            .container_hash = 0,
            .file_id = target_fid,
            .local_row = cross_node_none,
            .name_hash = options.member_hash,
        }) orelse return;

        graph.add_edge(.{ .source = source, .target = destination });
    }

    const existing_nodes = graph.node_count;

    for (0..existing_nodes) |index| {
        const held = graph.nodes[index];
        if (held.file_id != file.file_id) continue;
        if (held.container_hash != options.local_hash) continue;
        if (held.name_hash == 0) continue;

        if (target_fid == cross_file_none) {
            target_fid = zig_resolve_specifier(
                graph,
                imports,
                file,
                options.specifier,
            ) orelse return;
        }

        const destination = graph.intern_node(.{
            .container_hash = options.member_hash,
            .file_id = target_fid,
            .local_row = cross_node_none,
            .name_hash = held.name_hash,
        }) orelse continue;

        graph.add_edge(.{ .source = @intCast(index), .target = destination });
    }
}

fn zig_import_specifier_span(source: []const u8, call_view: ZigView) ?Span {
    assert(call_view.kind() == .builtin_call);
    assert(source.len <= std.math.maxInt(u32));

    const call = call_view.as_call() orelse return null;
    var arguments = call.arguments();
    const first = zig_unwrap_parens(arguments.next() orelse return null);
    const raw = first.text(source);
    if (raw.len < 6) return null;
    if (raw[0] != '"') return null;
    if (raw[raw.len - 1] != '"') return null;

    const specifier = raw[1 .. raw.len - 1];
    if (!std.mem.endsWith(u8, specifier, ".zig")) return null;

    return .{ .length = @intCast(specifier.len), .offset = first.span().offset + 1 };
}

fn zig_resolve_specifier(
    graph: *CrossGraph,
    imports: *Imports,
    file: *const ZigFileContext,
    specifier_span: Span,
) ?u16 {
    assert(specifier_span.end() <= file.source.len);
    assert(file.file_path.len > 0);

    const specifier = specifier_span.text(file.source);
    const resolved = imports.path_resolve(&.{
        .from = file.file_path,
        .specifier = specifier,
    }) orelse return null;

    var canon_buffer: [cross_path_bytes_max]u8 = undefined;
    const canonical = canonicalize_path(resolved, &canon_buffer) orelse return null;

    return graph.intern_file(canonical, file.depth_next);
}

fn zig_resolve_entry_file(
    graph: *CrossGraph,
    imports: *Imports,
    file: *const ZigFileContext,
    entry: *ZigImportEntry,
) ?u16 {
    assert(entry.name_hash != 0);
    assert(file.file_path.len > 0);

    if (entry.target_file_id != cross_file_none) return entry.target_file_id;

    const fid = zig_resolve_specifier(graph, imports, file, entry.specifier) orelse return null;

    entry.target_file_id = fid;

    return fid;
}

fn zig_resolve_import_call(
    graph: *CrossGraph,
    imports: *Imports,
    file: *const ZigFileContext,
    call_view: ZigView,
) ?u16 {
    assert(call_view.kind() == .builtin_call);
    assert(file.file_path.len > 0);

    const specifier_span = zig_import_specifier_span(file.source, call_view) orelse return null;

    return zig_resolve_specifier(graph, imports, file, specifier_span);
}

fn zig_is_top_or_container_declaration(view: ZigView) bool {
    assert(view.kind() == .var_decl);
    assert(view.index() < view.tree.count());

    const parent = view.parent() orelse return true;

    return switch (parent.kind()) {
        .container_decl, .root => true,
        else => false,
    };
}

fn zig_register_root_functions(graph: *CrossGraph, context: *const Context) void {
    const functions = context.tables.functions();
    const limit = @min(functions.len, local_fn_max);

    assert(context.front.language == .zig);
    assert(limit <= local_fn_max);

    for (0..limit) |position| {
        const function = &functions[position];
        if (function.@"comptime") continue;

        const fn_view = context.view(function.node).zig;
        if (fn_view.kind() != .fn_decl) continue;

        const name = function.name.text(context.source);
        if (name.len == 0) continue;

        const row: u16 = @intCast(position);

        const node_id = if (zig_function_cross_scope(fn_view, context.source)) |container_hash|
            graph.intern_node(.{
                .container_hash = container_hash,
                .file_id = 0,
                .local_row = row,
                .name_hash = hash_name(name),
            }) orelse continue
        else
            graph.add_private_node(.{ .file_id = 0, .local_row = row }) orelse continue;

        graph.local_to_node[position] = node_id;
    }
}

fn zig_register_external_functions(
    graph: *CrossGraph,
    file_id: u16,
    front: *const Front,
    source: []const u8,
) void {
    assert(file_id != 0);
    assert(front.language == .zig);
    assert(source.len == front.source.len);

    for (front.nodes_of(.function)) |node| {
        const fn_view = (front.view(node) orelse continue).zig;
        if (fn_view.kind() != .fn_decl) continue;
        if (zig_function_returns_type(fn_view, source)) continue;

        const function = fn_view.as_function() orelse continue;
        const name_position = function.name_token() orelse continue;
        const name = fn_view.token_at(name_position).text(source);
        if (name.len == 0) continue;

        const container_hash = zig_function_cross_scope(fn_view, source) orelse continue;

        _ = graph.intern_node(.{
            .container_hash = container_hash,
            .file_id = file_id,
            .local_row = cross_node_none,
            .name_hash = hash_name(name),
        });
    }
}

fn zig_function_returns_type(fn_view: ZigView, source: []const u8) bool {
    assert(fn_view.kind() == .fn_decl);
    assert(source.len <= std.math.maxInt(u32));

    const function = fn_view.as_function() orelse return false;
    const returns = function.returns() orelse return false;

    return std.mem.eql(u8, scan.trim_ascii(returns.text(source)), "type");
}

fn zig_function_cross_scope(fn_view: ZigView, source: []const u8) ?u32 {
    assert(fn_view.kind() == .fn_decl);
    assert(source.len <= std.math.maxInt(u32));

    var container_hash: u32 = 0;
    var saw_container = false;
    var current = fn_view.parent();

    for (0..frame_depth_max) |_| {
        const held = current orelse return container_hash;

        switch (held.kind()) {
            .root => return container_hash,
            .block, .fn_decl, .test_decl => return null,
            .container_decl => {
                if (!saw_container) {
                    const owner = held.parent() orelse return null;
                    if (owner.kind() != .var_decl) return null;

                    const declaration = owner.as_declaration() orelse return null;
                    const position = declaration.name_token() orelse return null;
                    const name = owner.token_at(position).text(source);
                    if (name.len == 0) return null;

                    container_hash = hash_name(name);
                    saw_container = true;
                    current = owner.parent();

                    continue;
                }

                current = held.parent();
            },
            else => current = held.parent(),
        }
    }

    return null;
}

fn zig_scan_file_calls(graph: *CrossGraph, imports: *Imports, file: *const ZigFileContext) void {
    assert(file.front.language == .zig);
    assert(file.imports_table != null);

    const table = file.imports_table.?;
    var locals: LocalTypes = .{};

    for (file.front.nodes_of(.call)) |node| {
        const call_view = (file.front.view(node) orelse continue).zig;
        if (call_view.kind() != .call) continue;

        const fn_view = zig_enclosing_function(call_view) orelse continue;
        if (zig_function_returns_type(fn_view, file.source)) continue;

        const caller = zig_caller_node(graph, file, fn_view) orelse continue;

        if (locals.owner_node != fn_view.index()) {
            zig_collect_function_types(file.front, fn_view, file.source, &locals);
        }

        const call = call_view.as_call() orelse continue;
        const callee = zig_unwrap_parens(call.callee() orelse continue);

        zig_resolve_call_target(graph, imports, file, &.{
            .callee = callee,
            .caller_container = caller.container,
            .locals = &locals,
            .source = caller.node,
            .table = table,
        });
    }
}

fn zig_caller_node(
    graph: *const CrossGraph,
    file: *const ZigFileContext,
    fn_view: ZigView,
) ?struct { container: u32, node: u16 } {
    assert(fn_view.kind() == .fn_decl);
    assert(file.front.language == .zig);

    if (zig_function_cross_scope(fn_view, file.source)) |container| {
        const function = fn_view.as_function() orelse return null;
        const name_position = function.name_token() orelse return null;
        const fn_name = fn_view.token_at(name_position).text(file.source);
        if (fn_name.len == 0) return null;

        const found = graph.find_node(file.file_id, .{
            .container_hash = container,
            .name_hash = hash_name(fn_name),
        }) orelse
            return null;

        return .{ .container = container, .node = found };
    }

    const root_context = file.root_context orelse return null;
    if (file.file_id != 0) return null;

    const row = no_recursion.function_row_of_node(root_context, fn_view.index()) orelse return null;
    if (row >= local_fn_max) return null;

    const source = graph.local_to_node[row];
    if (source == cross_node_none) return null;

    return .{ .container = 0, .node = source };
}

fn zig_enclosing_function(view: ZigView) ?ZigView {
    assert(view.index() < view.tree.count());

    const origin = view.span().offset;
    var current = view.parent();

    for (0..frame_depth_max) |_| {
        const held = current orelse return null;

        if (held.kind() == .fn_decl) {
            const block = held.child_first_of(.block) orelse return null;
            return if (block.span().contains(origin)) held else null;
        }

        current = held.parent();
    }

    return null;
}

fn zig_collect_function_types(
    front: *const Front,
    fn_view: ZigView,
    source: []const u8,
    locals: *LocalTypes,
) void {
    assert(fn_view.kind() == .fn_decl);
    assert(source.len <= std.math.maxInt(u32));

    locals.count = 0;
    locals.owner_node = fn_view.index();

    const generic = front.view(fn_view.index()) orelse return;
    const function = generic.as_function() orelse return;
    var parameters = function.parameters();

    for (0..scylla.limits.parameter_count_max) |_| {
        const parameter = parameters.next() orelse break;
        const name_position = parameter.name orelse continue;
        const name = fn_view.token_at(name_position).text(source);
        if (name.len == 0) continue;

        const type_view = parameter.type_of orelse continue;

        zig_record_typed_name(locals, &.{ .name = name, .source = source }, type_view.zig);
    }

    const block = fn_view.child_first_of(.block) orelse return;
    var children = block.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.kind() != .var_decl) continue;

        const declaration = child.as_declaration() orelse continue;
        const name_position = declaration.name_token() orelse continue;
        const name = child.token_at(name_position).text(source);
        if (name.len == 0) continue;

        const type_node = declaration.type_of() orelse continue;

        zig_record_typed_name(locals, &.{ .name = name, .source = source }, type_node);
    }
}

fn zig_record_typed_name(
    locals: *LocalTypes,
    options: *const struct { name: []const u8, source: []const u8 },
    type_node: ZigView,
) void {
    assert(options.name.len > 0);
    assert(type_node.index() < type_node.tree.count());
    assert(type_node.span().end() <= options.source.len);

    var current = type_node;

    for (0..peel_depth_max) |_| {
        switch (current.kind()) {
            .array_type, .grouped_expression, .optional_type, .ptr_type => {
                current = current.children().last() orelse return;
            },
            else => break,
        }
    }

    if (current.kind() == .identifier_node) {
        const text = current.text(options.source);
        if (text.len == 0) return;

        locals.push(.{
            .module_hash = 0,
            .name_hash = hash_name(options.name),
            .type_hash = hash_name(text),
        });

        return;
    }

    if (current.kind() != .field_access) return;

    const lhs = zig_unwrap_parens(current.child_first() orelse return);
    if (lhs.kind() != .identifier_node) return;

    const member_span = zig_field_access_member(current) orelse return;
    const module_text = lhs.text(options.source);
    const type_text = member_span.text(options.source);
    if (module_text.len == 0) return;
    if (type_text.len == 0) return;

    locals.push(.{
        .module_hash = hash_name(module_text),
        .name_hash = hash_name(options.name),
        .type_hash = hash_name(type_text),
    });
}

fn zig_resolve_call_target(
    graph: *CrossGraph,
    imports: *Imports,
    file: *const ZigFileContext,
    call: *const ZigCall,
) void {
    assert(call.source < graph.node_count);
    assert(file.front.language == .zig);

    if (call.callee.kind() == .identifier_node) {
        return zig_resolve_named_call(graph, imports, file, call);
    }

    if (call.callee.kind() != .field_access) return;

    const member_span = zig_field_access_member(call.callee) orelse return;
    const member_text = member_span.text(file.source);
    if (member_text.len == 0) return;

    const member_hash = hash_name(member_text);
    const lhs = zig_unwrap_parens(call.callee.child_first() orelse return);

    zig_resolve_field_call(graph, imports, file, &.{
        .lhs = lhs,
        .locals = call.locals,
        .member_hash = member_hash,
        .source = call.source,
        .table = call.table,
    });
}

fn zig_resolve_named_call(
    graph: *CrossGraph,
    imports: *Imports,
    file: *const ZigFileContext,
    call: *const ZigCall,
) void {
    assert(call.source < graph.node_count);
    assert(call.callee.kind() == .identifier_node);

    const text = call.callee.text(file.source);
    if (text.len == 0) return;

    const name_hash = hash_name(text);

    if (call.table.find_mut(name_hash)) |imp| {
        if (imp.kind == .member) {
            const fid = zig_resolve_entry_file(graph, imports, file, imp) orelse return;

            const destination = graph.intern_node(.{
                .container_hash = 0,
                .file_id = fid,
                .local_row = cross_node_none,
                .name_hash = imp.member_hash,
            }) orelse return;

            graph.add_edge(.{ .source = call.source, .target = destination });
        }

        return;
    }

    if (file.file_id == 0) return;

    if (call.caller_container != 0) {
        if (graph.find_node(file.file_id, .{
            .container_hash = call.caller_container,
            .name_hash = name_hash,
        })) |destination| {
            graph.add_edge(.{ .source = call.source, .target = destination });
            return;
        }
    }

    if (graph.find_node(file.file_id, .{
        .container_hash = 0,
        .name_hash = name_hash,
    })) |destination| {
        graph.add_edge(.{ .source = call.source, .target = destination });
    }
}

fn zig_resolve_field_call(
    graph: *CrossGraph,
    imports: *Imports,
    file: *const ZigFileContext,
    options: *const struct {
        lhs: ZigView,
        locals: *const LocalTypes,
        member_hash: u32,
        source: u16,
        table: *ZigImportTable,
    },
) void {
    assert(options.source < graph.node_count);
    assert(options.member_hash != 0);
    assert(file.front.language == .zig);

    switch (options.lhs.kind()) {
        .builtin_call => zig_resolve_inline_import_field_call(graph, imports, file, .{
            .lhs = options.lhs,
            .member_hash = options.member_hash,
            .source = options.source,
        }),
        .field_access => zig_resolve_nested_field_call(graph, imports, file, &.{
            .lhs = options.lhs,
            .locals = options.locals,
            .member_hash = options.member_hash,
            .source = options.source,
            .table = options.table,
        }),
        .identifier_node => zig_resolve_ident_field_call(graph, imports, file, &.{
            .lhs = options.lhs,
            .locals = options.locals,
            .member_hash = options.member_hash,
            .source = options.source,
            .table = options.table,
        }),
        else => {},
    }
}

fn zig_resolve_ident_field_call(
    graph: *CrossGraph,
    imports: *Imports,
    file: *const ZigFileContext,
    options: *const struct {
        lhs: ZigView,
        locals: *const LocalTypes,
        member_hash: u32,
        source: u16,
        table: *ZigImportTable,
    },
) void {
    assert(options.lhs.kind() == .identifier_node);
    assert(options.member_hash != 0);
    assert(file.front.language == .zig);

    const lhs_text = options.lhs.text(file.source);
    if (lhs_text.len == 0) return;

    const lhs_hash = hash_name(lhs_text);

    if (options.table.find_mut(lhs_hash)) |imp| {
        const fid = zig_resolve_entry_file(graph, imports, file, imp) orelse return;
        const container = if (imp.kind == .member) imp.member_hash else 0;

        const destination = graph.intern_node(.{
            .container_hash = container,
            .file_id = fid,
            .local_row = cross_node_none,
            .name_hash = options.member_hash,
        }) orelse return;

        graph.add_edge(.{ .source = options.source, .target = destination });

        return;
    }

    if (options.locals.find(lhs_hash)) |typed| {
        zig_resolve_typed_method(graph, imports, file, &.{
            .member_hash = options.member_hash,
            .source = options.source,
            .table = options.table,
            .typed = typed,
        });

        return;
    }

    if (file.file_id == 0) return;

    const container = if (lhs_hash == options.table.self_type_hash) 0 else lhs_hash;

    if (graph.find_node(file.file_id, .{
        .container_hash = container,
        .name_hash = options.member_hash,
    })) |destination| {
        graph.add_edge(.{ .source = options.source, .target = destination });
    }
}

fn zig_resolve_inline_import_field_call(
    graph: *CrossGraph,
    imports: *Imports,
    file: *const ZigFileContext,
    options: struct { lhs: ZigView, member_hash: u32, source: u16 },
) void {
    assert(options.lhs.kind() == .builtin_call);
    assert(options.member_hash != 0);
    assert(file.front.language == .zig);

    const position = options.lhs.token_first(.builtin) orelse return;
    if (!std.mem.eql(u8, options.lhs.token_at(position).text(file.source), "@import")) return;

    const fid = zig_resolve_import_call(graph, imports, file, options.lhs) orelse return;

    const destination = graph.intern_node(.{
        .container_hash = 0,
        .file_id = fid,
        .local_row = cross_node_none,
        .name_hash = options.member_hash,
    }) orelse return;

    graph.add_edge(.{ .source = options.source, .target = destination });
}

fn zig_resolve_nested_field_call(
    graph: *CrossGraph,
    imports: *Imports,
    file: *const ZigFileContext,
    options: *const struct {
        lhs: ZigView,
        locals: *const LocalTypes,
        member_hash: u32,
        source: u16,
        table: *ZigImportTable,
    },
) void {
    assert(options.lhs.kind() == .field_access);
    assert(options.member_hash != 0);
    assert(file.front.language == .zig);

    var chain: [peel_depth_max]u32 = undefined;
    const collected = zig_collect_field_chain(file.source, options.lhs, &chain) orelse return;
    const root_hash = collected.root_hash;
    const chain_length = collected.length;

    if (chain_length == 1) {
        if (options.table.find_mut(root_hash)) |imp| {
            if (imp.kind != .module) return;

            const fid = zig_resolve_entry_file(graph, imports, file, imp) orelse return;

            const destination = graph.intern_node(.{
                .container_hash = chain[0],
                .file_id = fid,
                .local_row = cross_node_none,
                .name_hash = options.member_hash,
            }) orelse return;

            graph.add_edge(.{ .source = options.source, .target = destination });

            return;
        }
    }

    const fields = file.fields_table orelse return;

    const typed = zig_resolve_field_chain(
        fields,
        options.locals,
        .{ .root_hash = root_hash, .self_type_hash = options.table.self_type_hash },
        chain[0..chain_length],
    ) orelse return;

    zig_resolve_typed_method(graph, imports, file, &.{
        .member_hash = options.member_hash,
        .source = options.source,
        .table = options.table,
        .typed = typed,
    });
}

fn zig_collect_field_chain(
    source: []const u8,
    lhs: ZigView,
    chain: *[peel_depth_max]u32,
) ?struct { length: u32, root_hash: u32 } {
    assert(lhs.kind() == .field_access);
    assert(source.len <= std.math.maxInt(u32));

    var length: u32 = 0;
    var current = lhs;

    for (0..peel_depth_max) |_| {
        if (current.kind() != .field_access) break;

        const field_span = zig_field_access_member(current) orelse return null;
        const field_text = field_span.text(source);
        if (field_text.len == 0) return null;

        chain[length] = hash_name(field_text);
        length += 1;
        current = zig_unwrap_parens(current.child_first() orelse return null);
    }

    if (length == 0) return null;
    if (current.kind() != .identifier_node) return null;

    const root_text = current.text(source);
    if (root_text.len == 0) return null;

    return .{ .length = length, .root_hash = hash_name(root_text) };
}

fn zig_resolve_field_chain(
    fields: *const ZigFieldTable,
    locals: *const LocalTypes,
    options: struct { root_hash: u32, self_type_hash: u32 },
    chain: []const u32,
) ?LocalTypeEntry {
    assert(options.root_hash != 0);
    assert(chain.len > 0);
    assert(chain.len <= peel_depth_max);

    var typed = locals.find(options.root_hash) orelse return null;

    for (0..chain.len) |step| {
        if (typed.module_hash != 0) return null;

        const container = if (typed.type_hash == options.self_type_hash) 0 else typed.type_hash;
        const field_hash = chain[chain.len - 1 - step];

        const found = fields.find(.{
            .container_hash = container,
            .field_hash = field_hash,
        }) orelse return null;

        typed = .{
            .module_hash = found.module_hash,
            .name_hash = options.root_hash,
            .type_hash = found.type_hash,
        };
    }

    return typed;
}

fn zig_resolve_typed_method(
    graph: *CrossGraph,
    imports: *Imports,
    file: *const ZigFileContext,
    options: *const struct {
        member_hash: u32,
        source: u16,
        table: *ZigImportTable,
        typed: LocalTypeEntry,
    },
) void {
    assert(options.source < graph.node_count);
    assert(options.member_hash != 0);
    assert(file.front.language == .zig);

    if (options.typed.module_hash != 0) {
        const module_imp = options.table.find_mut(options.typed.module_hash) orelse return;
        if (module_imp.kind != .module) return;

        const fid = zig_resolve_entry_file(graph, imports, file, module_imp) orelse return;

        const destination = graph.intern_node(.{
            .container_hash = options.typed.type_hash,
            .file_id = fid,
            .local_row = cross_node_none,
            .name_hash = options.member_hash,
        }) orelse return;

        graph.add_edge(.{ .source = options.source, .target = destination });

        return;
    }

    if (options.table.find_mut(options.typed.type_hash)) |imp| {
        const fid = zig_resolve_entry_file(graph, imports, file, imp) orelse return;
        const container = if (imp.kind == .member) imp.member_hash else 0;

        const destination = graph.intern_node(.{
            .container_hash = container,
            .file_id = fid,
            .local_row = cross_node_none,
            .name_hash = options.member_hash,
        }) orelse return;

        graph.add_edge(.{ .source = options.source, .target = destination });

        return;
    }

    if (file.file_id == 0) return;

    const container = if (options.typed.type_hash == options.table.self_type_hash)
        0
    else
        options.typed.type_hash;

    if (graph.find_node(file.file_id, .{
        .container_hash = container,
        .name_hash = options.member_hash,
    })) |destination| {
        graph.add_edge(.{ .source = options.source, .target = destination });
    }
}

fn zig_unwrap_parens(root: ZigView) ZigView {
    assert(root.index() < root.tree.count());

    var current = root;

    for (0..peel_depth_max) |_| {
        if (current.kind() != .grouped_expression) break;

        current = current.child_first() orelse break;
    }

    return current;
}

fn zig_field_access_member(field_access: ZigView) ?Span {
    assert(field_access.kind() == .field_access);
    assert(field_access.token_start() <= field_access.token_end());

    const position = field_access.positions_of(.identifier).last() orelse return null;

    return field_access.token_at(position).span();
}

fn go_mark_cycles(
    context: *const Context,
    extra: *ExtraGraph,
    imports: *Imports,
    root_path: []const u8,
) void {
    assert(context.front.language == .go);
    assert(root_path.len > 0);

    if (go_root_package_name(context.source) == null) return;

    var graph: CrossGraph = .{};
    var fields: GoFieldTable = .{};
    var pending: GoPendingSelectors = .{};

    graph.init_root(root_path);
    go_collect_struct_fields(&fields, context.source);
    go_register_root_functions(&graph, context);
    go_scan_root_calls(&graph, context, &fields, &pending);

    if (!graph.has_external_edge()) {
        if (pending.count == 0) return;
    }

    graph.seed_local_edges(context, extra);

    const directory_path = scylla.path.directory_of(root_path);
    const root_base = std.Io.Dir.path.basename(root_path);
    const root_is_test = std.mem.endsWith(u8, root_base, "_test.go");
    const package_name = go_root_package_name(context.source).?;
    var handle = imports.directory_open(directory_path) orelse return;
    defer handle.close(imports.io);

    var iterator = handle.iterate();
    var scanned_files: u32 = 0;

    for (0..go_directory_entry_max) |_| {
        if (scanned_files >= go_file_scan_max) break;

        const entry = imports.entry_next(&iterator) orelse break;
        if (!std.mem.endsWith(u8, entry.name, ".go")) continue;
        if (std.mem.eql(u8, entry.name, root_base)) continue;

        if (!root_is_test) {
            if (std.mem.endsWith(u8, entry.name, "_test.go")) continue;
        }

        var path_buffer: [cross_path_bytes_max]u8 = undefined;

        const joined_length = scylla.path.join(&path_buffer, &.{
            .base = directory_path,
            .relative = entry.name,
        }) catch |err| switch (err) {
            error.Overflow => continue,
        };

        const body = read_external_file(imports, path_buffer[0..joined_length]) orelse continue;

        go_scan_external_source(&graph, &fields, &pending, &.{
            .body = body,
            .package_name = package_name,
        });

        scanned_files += 1;
    }

    go_resolve_pending_selectors(&graph, &fields, &pending);
    mark_cross_sccs(&graph, extra);
}

fn go_resolve_pending_selectors(
    graph: *CrossGraph,
    fields: *const GoFieldTable,
    pending: *const GoPendingSelectors,
) void {
    assert(pending.count <= go_pending_selector_max);
    assert(fields.count <= go_field_max);

    for (pending.entries[0..pending.count]) |item| {
        var current = item.root_type_hash;
        var resolved = true;

        for (item.fields[0..item.field_count]) |field_hash| {
            current = fields.find(.{ .field_hash = field_hash, .struct_hash = current }) orelse {
                resolved = false;
                break;
            };
        }

        if (!resolved) continue;

        const destination = go_resolve_package_node(graph, .{
            .container_hash = current,
            .name_hash = item.method_hash,
        }) orelse continue;

        graph.add_edge(.{ .source = item.source, .target = destination });
    }
}

fn go_collect_struct_fields(fields: *GoFieldTable, source: []const u8) void {
    assert(fields.count <= go_field_max);
    assert(source.len <= std.math.maxInt(u32));

    var lexer: GoLexer = .{ .source = source };
    var brace_depth: u32 = 0;

    for (0..go_scan_token_max) |_| {
        const token = lexer.next();
        if (token.kind == .eof) return;

        if (token.kind == .lbrace) {
            brace_depth += 1;
            continue;
        }

        if (token.kind == .rbrace) {
            brace_depth -|= 1;
            continue;
        }

        if (brace_depth != 0) continue;
        if (token.kind != .ident) continue;
        if (!std.mem.eql(u8, token.text, "type")) continue;

        const next = lexer.next();
        const named_next = next.kind == .ident and next.text.len > 0;

        if (next.kind == .lparen) {
            go_scan_type_group(fields, &lexer);
        } else if (named_next) {
            go_maybe_scan_struct_after_name(fields, &lexer, hash_name(next.text));
        } else {}
    }
}

fn go_scan_type_group(fields: *GoFieldTable, lexer: *GoLexer) void {
    assert(fields.count <= go_field_max);
    assert(lexer.position <= lexer.source.len);

    for (0..256) |_| {
        const token = lexer.next();
        if (token.kind == .eof) return;
        if (token.kind == .rparen) return;
        if (token.kind != .ident) continue;
        if (token.text.len == 0) continue;

        go_maybe_scan_struct_after_name(fields, lexer, hash_name(token.text));
    }
}

fn go_maybe_scan_struct_after_name(
    fields: *GoFieldTable,
    lexer: *GoLexer,
    struct_hash: u32,
) void {
    assert(struct_hash != 0);
    assert(lexer.position <= lexer.source.len);

    const kw = lexer.next();
    if (kw.kind != .ident) return;
    if (!std.mem.eql(u8, kw.text, "struct")) return;

    const open = lexer.next();
    if (open.kind != .lbrace) return;

    const body_start = lexer.position;
    var depth: u32 = 1;

    for (0..go_scan_token_max) |_| {
        const token = lexer.next();
        if (token.kind == .eof) return;

        if (token.kind == .lbrace) {
            depth += 1;
        } else if (token.kind == .rbrace) {
            depth -= 1;

            if (depth == 0) {
                const body_end = lexer.position - 1;
                if (body_end > body_start) {
                    go_parse_struct_body(fields, struct_hash, lexer.source[body_start..body_end]);
                }

                return;
            }
        } else {}
    }
}

fn go_parse_struct_body(fields: *GoFieldTable, struct_hash: u32, body: []const u8) void {
    assert(struct_hash != 0);
    assert(body.len <= std.math.maxInt(u32));

    var field_end: usize = 0;
    var field_start: usize = 0;
    var lexer: GoLexer = .{ .source = body };
    var nested: u32 = 0;
    var spans_block = false;

    for (0..go_scan_token_max) |_| {
        const token = lexer.next();
        const start = lexer.position - token.text.len;
        const breaks = std.mem.findScalar(u8, body[field_end..start], '\n') != null;
        const ends = token.kind == .eof or breaks or std.mem.eql(u8, token.text, ";");

        if (ends) {
            if (nested == 0) {
                const field = body[field_start..field_end];
                if (!spans_block) go_parse_struct_field_line(fields, struct_hash, field);

                field_start = start;
                spans_block = false;
            }
        }

        if (token.kind == .eof) return;

        if (token.kind == .lbrace) {
            nested += 1;
            spans_block = true;
        } else if (token.kind == .rbrace) {
            nested -|= 1;
        } else {}

        field_end = lexer.position;

        if (nested == 0) {
            if (std.mem.eql(u8, token.text, ";")) field_start = lexer.position;
        }
    }
}

fn go_parse_struct_field_line(fields: *GoFieldTable, struct_hash: u32, line: []const u8) void {
    assert(struct_hash != 0);
    assert(line.len <= std.math.maxInt(u32));

    var lexer: GoLexer = .{ .source = line };
    var names: [8]u32 = undefined;
    var name_count: u32 = 0;
    var saw_type = false;
    var type_hash: u32 = 0;

    for (0..32) |_| {
        const token = lexer.next();
        if (token.kind == .eof) break;

        const embeds = !saw_type and type_hash != 0 and name_count < 8;

        if (token.kind == .comma) {
            if (embeds) {
                names[name_count] = type_hash;
                name_count += 1;
                type_hash = 0;
            }

            continue;
        }

        const qualifies = token.kind == .star or token.kind == .dot;

        if (qualifies) {
            if (embeds) {
                names[name_count] = type_hash;
                name_count += 1;
            }

            type_hash = 0;
            saw_type = true;
            continue;
        }

        const unnamed = token.kind != .ident or token.text.len == 0;

        if (unnamed) {
            if (saw_type) break;
            if (name_count > 0) break;
            return;
        }

        const hash = hash_name(token.text);

        if (saw_type) {
            type_hash = hash;
            continue;
        }

        if (embeds) {
            names[name_count] = type_hash;
            name_count += 1;
        }

        type_hash = hash;
    }

    if (type_hash == 0) return;

    go_push_struct_fields(fields, names[0..name_count], .{
        .struct_hash = struct_hash,
        .type_hash = type_hash,
    });
}

fn go_push_struct_fields(
    fields: *GoFieldTable,
    names: []const u32,
    options: struct { struct_hash: u32, type_hash: u32 },
) void {
    assert(options.struct_hash != 0);
    assert(options.type_hash != 0);
    assert(names.len <= 8);

    if (names.len == 0) {
        fields.push(.{
            .field_hash = options.type_hash,
            .struct_hash = options.struct_hash,
            .type_hash = options.type_hash,
        });

        return;
    }

    for (names) |field_hash| {
        fields.push(.{
            .field_hash = field_hash,
            .struct_hash = options.struct_hash,
            .type_hash = options.type_hash,
        });
    }
}

fn go_root_package_name(source: []const u8) ?[]const u8 {
    assert(source.len <= std.math.maxInt(u32));

    var lexer: GoLexer = .{ .source = source };
    const first = lexer.next();
    if (first.kind != .ident) return null;
    if (!std.mem.eql(u8, first.text, "package")) return null;

    const second = lexer.next();
    if (second.kind != .ident) return null;
    if (second.text.len == 0) return null;
    return second.text;
}

fn go_register_root_functions(graph: *CrossGraph, context: *const Context) void {
    const functions = context.tables.functions();
    const limit = @min(functions.len, local_fn_max);

    assert(context.front.language == .go);
    assert(limit <= local_fn_max);

    for (0..limit) |position| {
        const function = &functions[position];
        const name = function.name.text(context.source);
        if (name.len == 0) continue;

        const fn_view = context.view(function.node).go;
        const row: u16 = @intCast(position);

        const node_id = if (fn_view.kind() == .func_decl) blk: {
            const container_hash = go_function_container_hash(context, fn_view);

            break :blk graph.intern_node(.{
                .container_hash = container_hash,
                .file_id = 0,
                .local_row = row,
                .name_hash = hash_name(name),
            }) orelse continue;
        } else graph.add_private_node(.{ .file_id = 0, .local_row = row }) orelse continue;

        graph.local_to_node[position] = node_id;
    }
}

fn go_function_container_hash(context: *const Context, fn_view: GoView) u32 {
    assert(context.front.language == .go);
    assert(fn_view.index() < fn_view.tree.count());

    const function = fn_view.as_function() orelse return 0;
    const receiver = function.receiver() orelse return 0;
    const field = receiver.child_first_of(.field) orelse return 0;
    const receive_type = go_field_type_name(context, field) orelse return 0;
    if (receive_type.len == 0) return 0;

    return hash_name(receive_type);
}

fn go_field_type_name(context: *const Context, field: GoView) ?[]const u8 {
    assert(field.kind() == .field);
    assert(context.front.language == .go);

    var last: ?GoView = null;
    var children = field.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.kind() == .basic_lit) continue;

        last = child;
    }

    var current = last orelse return null;

    for (0..peel_depth_max) |_| {
        switch (current.kind()) {
            .paren_expr, .star_expr => current = current.child_first() orelse return null,
            .ident => return current.text(context.source),
            else => return null,
        }
    }

    return null;
}

fn go_scan_root_calls(
    graph: *CrossGraph,
    context: *const Context,
    fields: *const GoFieldTable,
    pending: *GoPendingSelectors,
) void {
    assert(context.front.language == .go);
    assert(graph.node_count <= cross_node_max);

    const bindings = context.front.bindings();

    for (context.front.nodes_of(.call)) |node| {
        const call_view = context.view(node).go;
        if (call_view.kind() != .call_expr) continue;

        const caller = no_recursion.owner_function_row(
            context,
            context.view(call_view.index()),
        ) orelse continue;

        if (caller >= local_fn_max) continue;

        const source = graph.local_to_node[caller];
        if (source == cross_node_none) continue;

        const call = call_view.as_call() orelse continue;
        const callee = go_unwrap_parens(call.callee() orelse continue);

        if (callee.kind() == .ident) {
            const name = callee.text(context.source);
            if (name.len == 0) continue;
            if (scan.word_in(&go_builtins, name)) continue;
            if (bindings.reference_bound_named(callee.span()) != null) continue;

            const destination = graph.intern_node(.{
                .container_hash = 0,
                .file_id = 1,
                .local_row = cross_node_none,
                .name_hash = hash_name(name),
            }) orelse continue;

            graph.add_edge(.{ .source = source, .target = destination });

            continue;
        }

        if (callee.kind() != .selector_expr) continue;

        go_scan_root_selector_call(graph, context, &.{
            .fields = fields,
            .pending = pending,
            .selector = callee,
            .source = source,
        });
    }
}

fn go_scan_root_selector_call(
    graph: *CrossGraph,
    context: *const Context,
    options: *const struct {
        fields: *const GoFieldTable,
        pending: *GoPendingSelectors,
        selector: GoView,
        source: u16,
    },
) void {
    assert(options.selector.kind() == .selector_expr);
    assert(options.source < graph.node_count);

    var selector_children = options.selector.children();
    const raw_receiver = selector_children.next() orelse return;
    const member = selector_children.next() orelse return;
    if (member.kind() != .ident) return;

    const method_name = member.text(context.source);
    if (method_name.len == 0) return;

    var chain: [go_selector_chain_max]u32 = undefined;
    var chain_length: u8 = 0;
    var current = go_unwrap_parens(raw_receiver);

    for (0..go_selector_chain_max) |_| {
        if (current.kind() != .selector_expr) break;

        var parts = current.children();
        const inner = parts.next() orelse return;
        const field = parts.next() orelse return;
        if (field.kind() != .ident) return;

        const field_text = field.text(context.source);
        if (field_text.len == 0) return;

        chain[chain_length] = hash_name(field_text);
        chain_length += 1;
        current = go_unwrap_parens(inner);
    }

    const receive_type = go_root_ident_type(context, current) orelse return;

    go_emit_root_selector_chain(graph, options.fields, options.pending, &.{
        .chain = chain[0..chain_length],
        .method_hash = hash_name(method_name),
        .root_type_hash = hash_name(receive_type),
        .source = options.source,
    });
}

fn go_root_ident_type(context: *const Context, ident: GoView) ?[]const u8 {
    assert(context.front.language == .go);
    assert(ident.index() < ident.tree.count());

    if (ident.kind() != .ident) return null;

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(ident.span()) orelse return null;
    const binding = bindings.at(bindings.reference_at(reference).resolution.bound);
    if (binding.class == .import) return null;
    if (binding.node >= context.front.node_count()) return null;

    const declaration = context.view(binding.node).declaring_of().go;

    const receive_type: []const u8 = switch (declaration.kind()) {
        .field => go_field_type_name(context, declaration) orelse return null,
        .value_spec => go_value_specification_type(context, declaration) orelse return null,
        else => return null,
    };

    return if (receive_type.len == 0) null else receive_type;
}

fn go_emit_root_selector_chain(
    graph: *CrossGraph,
    fields: *const GoFieldTable,
    pending: *GoPendingSelectors,
    options: *const struct {
        chain: []const u32,
        method_hash: u32,
        root_type_hash: u32,
        source: u16,
    },
) void {
    assert(options.source < graph.node_count);
    assert(options.chain.len <= go_selector_chain_max);

    var type_hash = options.root_type_hash;
    var ordered: [go_selector_chain_max]u32 = undefined;
    var resolved = true;

    for (0..options.chain.len) |step| {
        const field_hash = options.chain[options.chain.len - 1 - step];

        ordered[step] = field_hash;

        type_hash = fields.find(.{
            .field_hash = field_hash,
            .struct_hash = type_hash,
        }) orelse blk: {
            resolved = false;
            break :blk 0;
        };
    }

    if (resolved) {
        if (graph.find_node(0, .{
            .container_hash = type_hash,
            .name_hash = options.method_hash,
        }) != null) return;

        const destination = graph.intern_node(.{
            .container_hash = type_hash,
            .file_id = 1,
            .local_row = cross_node_none,
            .name_hash = options.method_hash,
        }) orelse return;

        graph.add_edge(.{ .source = options.source, .target = destination });

        return;
    }

    pending.push(&.{
        .field_count = @intCast(options.chain.len),
        .fields = ordered,
        .method_hash = options.method_hash,
        .root_type_hash = options.root_type_hash,
        .source = options.source,
    });
}

fn go_value_specification_type(context: *const Context, specification: GoView) ?[]const u8 {
    assert(specification.kind() == .value_spec);
    assert(context.front.language == .go);

    var children = specification.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.kind() == .ident) continue;

        var current = child;

        for (0..peel_depth_max) |_| {
            switch (current.kind()) {
                .paren_expr, .star_expr => current = current.child_first() orelse return null,
                .ident => return current.text(context.source),
                else => return null,
            }
        }

        return null;
    }

    return null;
}

fn go_unwrap_parens(root: GoView) GoView {
    assert(root.index() < root.tree.count());

    var current = root;

    for (0..peel_depth_max) |_| {
        if (current.kind() != .paren_expr) break;

        current = current.child_first() orelse break;
    }

    return current;
}

fn go_scan_external_source(
    graph: *CrossGraph,
    fields: *GoFieldTable,
    pending: *GoPendingSelectors,
    options: *const struct { body: []const u8, package_name: []const u8 },
) void {
    assert(options.package_name.len > 0);
    assert(options.body.len <= std.math.maxInt(u32));

    var lexer: GoLexer = .{ .source = options.body };
    const kw = lexer.next();
    if (kw.kind != .ident) return;
    if (!std.mem.eql(u8, kw.text, "package")) return;

    const package = lexer.next();
    if (package.kind != .ident) return;
    if (!std.mem.eql(u8, package.text, options.package_name)) return;

    go_collect_struct_fields(fields, options.body);

    var brace_depth: u32 = 0;

    for (0..go_scan_token_max) |_| {
        const token = lexer.next();
        if (token.kind == .eof) return;

        if (token.kind == .lbrace) {
            brace_depth += 1;
            continue;
        }

        if (token.kind == .rbrace) {
            brace_depth -|= 1;
            continue;
        }

        if (brace_depth != 0) continue;
        if (token.kind != .ident) continue;
        if (!std.mem.eql(u8, token.text, "func")) continue;

        go_scan_external_function(graph, fields, pending, &lexer);
    }
}

fn go_scan_external_function(
    graph: *CrossGraph,
    fields: *const GoFieldTable,
    pending: *GoPendingSelectors,
    lexer: *GoLexer,
) void {
    assert(lexer.position <= lexer.source.len);
    assert(graph.node_count <= cross_node_max);

    var locals: LocalTypes = .{};
    var container_hash: u32 = 0;
    var token = lexer.next();

    if (token.kind == .lparen) {
        container_hash = go_parse_parameter_group(lexer, &locals, true);
        token = lexer.next();
    }

    if (token.kind != .ident) return;
    if (token.text.len == 0) return;

    const fn_hash = hash_name(token.text);
    const open_parameters = lexer.next();
    if (open_parameters.kind != .lparen) return;

    _ = go_parse_parameter_group(lexer, &locals, false);

    if (!go_advance_to_body_open(lexer)) return;

    const source = graph.intern_node(.{
        .container_hash = container_hash,
        .file_id = 1,
        .local_row = cross_node_none,
        .name_hash = fn_hash,
    }) orelse return;

    go_scan_external_body(graph, fields, pending, lexer, .{ .locals = &locals, .source = source });
}

fn go_parse_parameter_group(lexer: *GoLexer, locals: *LocalTypes, is_receiver: bool) u32 {
    assert(lexer.position <= lexer.source.len);
    assert(locals.count <= local_type_max);

    var depth: u32 = 1;
    var names: [8]u32 = undefined;
    var name_count: u32 = 0;
    var type_last: u32 = 0;
    var saw_star = false;

    for (0..256) |_| {
        const token = lexer.next();
        if (token.kind == .eof) break;

        if (token.kind == .lparen) {
            depth += 1;
            continue;
        }

        if (token.kind == .rparen) {
            depth -= 1;

            if (depth == 0) {
                if (type_last != 0) {
                    go_flush_parameter_names(locals, names[0..name_count], type_last);
                }

                break;
            }

            continue;
        }

        if (depth != 1) continue;

        go_step_parameter_token(&token, locals, &.{
            .type_last = &type_last,
            .name_count = &name_count,
            .names = &names,
            .saw_star = &saw_star,
        });
    }

    return if (is_receiver) type_last else 0;
}

fn go_step_parameter_token(
    token: *const GoTok,
    locals: *LocalTypes,
    state: *const struct {
        type_last: *u32,
        name_count: *u32,
        names: *[8]u32,
        saw_star: *bool,
    },
) void {
    assert(locals.count <= local_type_max);
    assert(state.name_count.* <= 8);
    assert(token.kind != .eof);
    assert(token.kind != .rparen);

    if (token.kind == .comma) {
        const starts_name = state.type_last.* != 0 and state.name_count.* < 8;
        const has_names = state.saw_star.* or state.name_count.* > 0;

        if (has_names) {
            if (state.type_last.* != 0) {
                go_flush_parameter_names(
                    locals,
                    state.names[0..state.name_count.*],
                    state.type_last.*,
                );
            }

            state.name_count.* = 0;
            state.type_last.* = 0;
            state.saw_star.* = false;
        } else if (starts_name) {
            state.names[state.name_count.*] = state.type_last.*;
            state.name_count.* += 1;
            state.type_last.* = 0;
        } else {}

        return;
    }

    if (token.kind == .star) {
        const embeds = !state.saw_star.* and state.type_last.* != 0 and state.name_count.* < 8;

        if (embeds) {
            state.names[state.name_count.*] = state.type_last.*;
            state.name_count.* += 1;
            state.type_last.* = 0;
        }

        state.saw_star.* = true;

        return;
    }

    if (token.kind != .ident) return;
    if (token.text.len == 0) return;

    const hash = hash_name(token.text);
    const embeds = !state.saw_star.* and state.name_count.* < 8 and state.type_last.* != 0;

    if (embeds) {
        state.names[state.name_count.*] = state.type_last.*;
        state.name_count.* += 1;
    }

    state.type_last.* = hash;
}

fn go_flush_parameter_names(locals: *LocalTypes, names: []const u32, type_hash: u32) void {
    assert(locals.count <= local_type_max);
    assert(names.len <= 8);
    assert(type_hash != 0);

    for (names) |name_hash| {
        if (name_hash == 0) continue;

        locals.push(.{ .module_hash = 0, .name_hash = name_hash, .type_hash = type_hash });
    }
}

fn go_advance_to_body_open(lexer: *GoLexer) bool {
    assert(lexer.position <= lexer.source.len);

    var paren_depth: u32 = 0;
    var follows_type_keyword = false;

    for (0..256) |_| {
        const token = lexer.next();
        if (token.kind == .eof) return false;

        if (token.kind == .lparen) {
            paren_depth += 1;
            follows_type_keyword = false;
            continue;
        }

        if (token.kind == .rparen) {
            paren_depth -|= 1;
            follows_type_keyword = false;
            continue;
        }

        const opens_body = token.kind == .lbrace and paren_depth == 0 and !follows_type_keyword;
        if (opens_body) return true;

        follows_type_keyword = token.kind == .ident and
            (std.mem.eql(u8, token.text, "struct") or std.mem.eql(u8, token.text, "interface"));
    }

    return false;
}

fn go_scan_external_body(
    graph: *CrossGraph,
    fields: *const GoFieldTable,
    pending: *GoPendingSelectors,
    lexer: *GoLexer,
    options: struct { locals: *const LocalTypes, source: u16 },
) void {
    assert(options.source < graph.node_count);
    assert(lexer.position <= lexer.source.len);

    var state: GoBodyState = .{};

    for (0..go_scan_token_max) |_| {
        const token = lexer.next();
        if (token.kind == .eof) return;

        switch (token.kind) {
            .lbrace => {
                state.depth += 1;
                state.reset_statement();
            },
            .rbrace => {
                state.depth -= 1;
                if (state.depth == 0) return;

                state.shadowed.pop_above(state.depth);
                state.reset_statement();
            },
            .colon_equal => {
                for (state.lhs[0..state.lhs_count]) |h| {
                    state.shadowed.push(.{ .depth = state.depth, .name_hash = h });
                }

                state.reset_statement();
            },
            .lparen => {
                go_emit_external_call(graph, fields, pending, &.{
                    .chain = &state.chain,
                    .locals = options.locals,
                    .prev1 = state.prev1,
                    .prev2 = state.prev2,
                    .shadowed = &state.shadowed,
                    .source = options.source,
                });
                state.reset_statement();
            },
            .ident => if (token.text.len > 0) go_step_body_ident(&state, token.text),
            .dot => {
                const breaks_chain = state.prev1.kind != .ident or state.chain.length == 0;
                if (breaks_chain) state.chain.broken = true;
                state.lhs_count = 0;
                state.after_variable = false;
            },
            .comma => state.chain.reset(),
            else => state.reset_statement(),
        }

        state.prev2 = state.prev1;
        state.prev1 = token;
    }
}

fn go_step_body_ident(state: *GoBodyState, text: []const u8) void {
    assert(text.len > 0);
    assert(state.lhs_count <= 8);

    if (state.after_variable) {
        state.shadowed.push(.{ .depth = state.depth, .name_hash = hash_name(text) });
        state.reset_statement();
    } else if (std.mem.eql(u8, text, "var")) {
        state.reset_statement();
        state.after_variable = true;
    } else if (scan.word_in(&go_keywords, text)) {
        state.lhs_count = 0;
        state.chain.reset();
    } else {
        const hash = hash_name(text);

        state.chain.step_ident(state.prev1.kind == .dot, hash);

        if (state.prev1.kind != .comma) state.lhs_count = 0;

        if (state.prev1.kind != .dot) {
            if (state.lhs_count < 8) {
                state.lhs[state.lhs_count] = hash;
                state.lhs_count += 1;
            }
        }
    }
}

fn go_emit_external_call(
    graph: *CrossGraph,
    fields: *const GoFieldTable,
    pending: *GoPendingSelectors,
    options: *const struct {
        chain: *const GoChain,
        locals: *const LocalTypes,
        prev1: GoTok,
        prev2: GoTok,
        shadowed: *const GoShadowTable,
        source: u16,
    },
) void {
    assert(options.source < graph.node_count);
    assert(options.locals.count <= local_type_max);

    if (options.prev1.kind != .ident) return;
    if (options.prev1.text.len == 0) return;

    if (options.prev2.kind == .dot) {
        go_emit_external_selector_call(graph, fields, pending, &.{
            .chain = options.chain,
            .locals = options.locals,
            .shadowed = options.shadowed,
            .source = options.source,
        });

        return;
    }

    if (scan.word_in(&go_keywords, options.prev1.text)) return;
    if (scan.word_in(&go_builtins, options.prev1.text)) return;

    const name_hash = hash_name(options.prev1.text);
    if (options.locals.find(name_hash) != null) return;
    if (options.shadowed.contains(name_hash)) return;

    const destination = go_resolve_package_node(graph, .{
        .container_hash = 0,
        .name_hash = name_hash,
    }) orelse return;

    graph.add_edge(.{ .source = options.source, .target = destination });
}

fn go_emit_external_selector_call(
    graph: *CrossGraph,
    fields: *const GoFieldTable,
    pending: *GoPendingSelectors,
    options: *const struct {
        chain: *const GoChain,
        locals: *const LocalTypes,
        shadowed: *const GoShadowTable,
        source: u16,
    },
) void {
    assert(options.source < graph.node_count);
    assert(options.locals.count <= local_type_max);

    if (options.chain.broken) return;
    if (options.chain.length < 2) return;

    const root_hash = options.chain.hashes[0];
    if (options.shadowed.contains(root_hash)) return;

    const typed = options.locals.find(root_hash) orelse return;
    const method_hash = options.chain.hashes[options.chain.length - 1];

    if (options.chain.length == 2) {
        const destination = go_resolve_package_node(graph, .{
            .container_hash = typed.type_hash,
            .name_hash = method_hash,
        }) orelse return;

        graph.add_edge(.{ .source = options.source, .target = destination });

        return;
    }

    const hop_count = options.chain.length - 2;
    var current = typed.type_hash;
    var resolved = true;
    var hops: [go_selector_chain_max]u32 = undefined;

    for (0..hop_count) |index| {
        const field_hash = options.chain.hashes[1 + index];

        hops[index] = field_hash;
        current = fields.find(.{ .field_hash = field_hash, .struct_hash = current }) orelse blk: {
            resolved = false;
            break :blk 0;
        };
    }

    if (resolved) {
        const destination = go_resolve_package_node(graph, .{
            .container_hash = current,
            .name_hash = method_hash,
        }) orelse return;

        graph.add_edge(.{ .source = options.source, .target = destination });

        return;
    }

    pending.push(&.{
        .field_count = hop_count,
        .fields = hops,
        .method_hash = method_hash,
        .root_type_hash = typed.type_hash,
        .source = options.source,
    });
}

fn go_resolve_package_node(
    graph: *CrossGraph,
    options: struct { container_hash: u32, name_hash: u32 },
) ?u16 {
    assert(graph.node_count <= cross_node_max);
    assert(options.name_hash != 0);

    if (graph.find_node(0, .{
        .container_hash = options.container_hash,
        .name_hash = options.name_hash,
    })) |local| return local;

    return graph.intern_node(.{
        .container_hash = options.container_hash,
        .file_id = 1,
        .local_row = cross_node_none,
        .name_hash = options.name_hash,
    });
}

fn python_mark_cycles(
    context: *const Context,
    extra: *ExtraGraph,
    imports: *Imports,
    root_path: []const u8,
) void {
    assert(context.front.language == .python);
    assert(root_path.len > 0);

    const root_imports = context.views(.import);
    if (root_imports.remaining == 0) return;

    var graph: CrossGraph = .{};

    graph.init_root(root_path);
    py_register_root_functions(&graph, context);
    py_scan_root_calls(&graph, context, imports, root_path);

    if (!graph.has_external_edge()) return;

    graph.seed_local_edges(context, extra);

    for (0..cross_file_max) |_| {
        graph.propagate_reached();

        const fid = graph.next_unscanned_reached_file() orelse break;

        graph.files[fid].scanned = true;

        var path_buffer: [cross_path_bytes_max]u8 = undefined;
        const path_slice = graph.files[fid].slice();

        @memcpy(path_buffer[0..path_slice.len], path_slice);

        const target_path = path_buffer[0..path_slice.len];
        const body = read_external_file(imports, target_path) orelse continue;
        const depth_next = graph.files[fid].depth +| 1;

        py_scan_external_source(&graph, imports, &.{
            .body = body,
            .file_id = fid,
            .file_path = target_path,
            .depth_next = depth_next,
        });
    }

    mark_cross_sccs(&graph, extra);
}

fn py_import_entry_from_binding(context: *const Context, binding_node: u32) ?PyImportEntry {
    assert(context.front.language == .python);
    assert(binding_node <= context.front.node_count());

    if (binding_node >= context.front.node_count()) return null;

    const alias_view = context.view(binding_node).python;
    const alias = alias_view.as_alias() orelse return null;
    if (alias.is_wildcard()) return null;

    const parent = alias_view.parent() orelse return null;
    const import_node = parent.as_import() orelse return null;

    return switch (parent.kind()) {
        .import => py_entry_from_plain_import(context, alias),
        .import_from => py_entry_from_import_from(context, import_node, alias),
        else => null,
    };
}

fn py_entry_from_import_from(
    context: *const Context,
    import_node: PythonImport,
    alias: scylla.python.Alias,
) ?PyImportEntry {
    assert(import_node.view.kind() == .import_from);
    assert(alias.view.kind() == .alias);

    var module_storage: [import_segment_max]Span = undefined;
    var module_spans: scylla.ArrayType(Span) = .init_storage(&module_storage);

    import_node.module_segments(&module_spans) catch |err| switch (err) {
        error.Truncated => return null,
    };

    var module_buffer: [py_name_bytes_max]u8 = undefined;

    const module_name = join_dotted_spans(
        context.source,
        module_spans.const_slice(),
        &module_buffer,
    ) orelse
        return null;

    const original_position = alias.view.token_first(.identifier) orelse return null;
    const original = context.front_text(original_position);
    if (original.len == 0) return null;
    if (original.len > py_name_bytes_max) return null;

    const local = if (py_alias_asname(alias)) |token| context.front_text(token) else original;
    if (local.len == 0) return null;

    const level = import_node.level();
    if (level > std.math.maxInt(u8)) return null;

    var entry: PyImportEntry = .{
        .kind = if (module_name.len == 0) .from_empty else .symbol,
        .level = @intCast(level),
        .local_hash = hash_name(local),
        .module_length = @intCast(module_name.len),
        .remote_hash = hash_name(original),
        .remote_length = @intCast(original.len),
    };

    if (module_name.len > 0) @memcpy(entry.module_buffer[0..module_name.len], module_name);
    @memcpy(entry.remote_buffer[0..original.len], original);

    return entry;
}

fn py_entry_from_plain_import(
    context: *const Context,
    alias: scylla.python.Alias,
) ?PyImportEntry {
    assert(alias.view.kind() == .alias);
    assert(context.front.language == .python);

    var storage: [import_segment_max]Span = undefined;
    var spans: scylla.ArrayType(Span) = .init_storage(&storage);

    alias.name_segments(&spans) catch |err| switch (err) {
        error.Truncated => return null,
    };

    const slice = spans.const_slice();
    if (slice.len == 0) return null;

    var module_buffer: [py_name_bytes_max]u8 = undefined;
    const full_module = join_dotted_spans(context.source, slice, &module_buffer) orelse return null;
    const asname = py_alias_asname(alias);
    const local = if (asname) |token| context.front_text(token) else context.span_text(slice[0]);
    if (local.len == 0) return null;

    const module_name = if (asname == null) local else full_module;
    if (module_name.len > py_name_bytes_max) return null;

    var entry: PyImportEntry = .{
        .kind = .module,
        .level = 0,
        .local_hash = hash_name(local),
        .module_length = @intCast(module_name.len),
    };

    if (module_name.len > 0) @memcpy(entry.module_buffer[0..module_name.len], module_name);

    return entry;
}

fn py_alias_asname(alias: scylla.python.Alias) ?u32 {
    assert(alias.view.kind() == .alias);
    assert(alias.view.index() < alias.view.tree.count());

    const as_token = alias.view.token_first(.as_keyword) orelse return null;
    var positions = alias.view.positions_of(.identifier);

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;
        if (position > as_token) return position;
    }

    return null;
}

fn join_dotted_spans(
    source: []const u8,
    spans: []const Span,
    out: *[py_name_bytes_max]u8,
) ?[]const u8 {
    assert(source.len <= std.math.maxInt(u32));
    assert(out.len == py_name_bytes_max);
    assert(spans.len <= import_segment_max);

    var length: usize = 0;

    for (spans) |span| {
        const piece = span.text(source);

        if (length > 0) {
            if (length + 1 > out.len) return null;

            out[length] = '.';
            length += 1;
        }

        if (length + piece.len > out.len) return null;

        @memcpy(out[length .. length + piece.len], piece);
        length += piece.len;
    }

    return out[0..length];
}

fn py_register_root_functions(graph: *CrossGraph, context: *const Context) void {
    const functions = context.tables.functions();
    const limit = @min(functions.len, local_fn_max);

    assert(context.front.language == .python);
    assert(limit <= local_fn_max);

    for (0..limit) |position| {
        const function = &functions[position];
        const name = function.name.text(context.source);
        if (name.len == 0) continue;

        const fn_view = context.view(function.node).python;
        const row: u16 = @intCast(position);

        const node_id = if (py_function_cross_scope(fn_view, context.source)) |container_hash|
            graph.intern_node(.{
                .container_hash = container_hash,
                .file_id = 0,
                .local_row = row,
                .name_hash = hash_name(name),
            }) orelse continue
        else
            graph.add_private_node(.{ .file_id = 0, .local_row = row }) orelse continue;

        graph.local_to_node[position] = node_id;
    }
}

fn py_function_cross_scope(fn_view: PythonView, source: []const u8) ?u32 {
    assert(fn_view.index() < fn_view.tree.count());
    assert(source.len <= std.math.maxInt(u32));

    if (fn_view.kind() != .function_def) return null;

    var class_hash: u32 = 0;
    var current = fn_view.parent();

    for (0..frame_depth_max) |_| {
        const held = current orelse return class_hash;

        switch (held.kind()) {
            .module => return class_hash,
            .function_def, .lambda => return null,
            .class_def => {
                if (class_hash == 0) {
                    const class_def = held.as_class() orelse return null;
                    const position = class_def.name_token() orelse return null;
                    const name = held.token_at(position).text(source);
                    if (name.len == 0) return null;

                    class_hash = hash_name(name);
                }

                current = held.parent();
            },
            else => current = held.parent(),
        }
    }

    return null;
}

fn py_scan_root_calls(
    graph: *CrossGraph,
    context: *const Context,
    imports: *Imports,
    root_path: []const u8,
) void {
    assert(context.front.language == .python);
    assert(root_path.len > 0);

    for (context.front.nodes_of(.call)) |node| {
        const call_view = context.view(node).python;
        const caller = no_recursion.owner_function_row(
            context,
            context.view(call_view.index()),
        ) orelse continue;

        if (caller >= local_fn_max) continue;

        const source = graph.local_to_node[caller];
        if (source == cross_node_none) continue;

        const call = call_view.as_call() orelse continue;
        const callee = py_unwrap_parens(call.callee() orelse continue);

        if (callee.kind() == .name_node) {
            const entry = py_bound_import_entry(context, callee) orelse continue;

            py_emit_bare_import_edge(graph, imports, &.{
                .entry = &entry,
                .from_path = root_path,
                .depth_next = 1,
                .source = source,
            });

            continue;
        }

        if (callee.kind() != .attribute) continue;

        const receiver = py_unwrap_parens(callee.child_first() orelse continue);
        if (receiver.kind() != .name_node) continue;

        const entry = py_bound_import_entry(context, receiver) orelse continue;
        const attribute_position = py_attribute_name(callee) orelse continue;
        const attribute_text = callee.token_at(attribute_position).text(context.source);
        if (attribute_text.len == 0) continue;

        py_emit_attribute_import_edge(graph, imports, &.{
            .attribute_name = attribute_text,
            .entry = &entry,
            .from_path = root_path,
            .depth_next = 1,
            .source = source,
        });
    }
}

fn py_bound_import_entry(context: *const Context, name_node: PythonView) ?PyImportEntry {
    assert(name_node.kind() == .name_node);
    assert(context.front.language == .python);

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return null,
    };

    var current = name_node;

    for (0..peel_depth_max) |_| {
        const candidates = no_recursion_python.declaration_candidates(context, semantic, current);
        var wrapped: ?PythonView = null;

        for (candidates.slice()) |node| {
            const declaration = context.view(node).python;
            if (declaration.kind() == .alias) return py_import_entry_from_binding(context, node);
            if (declaration.kind() != .name_node) continue;
            if (wrapped == null) wrapped = py_wrapped_name(context, declaration);
        }

        current = wrapped orelse return null;
    }

    return null;
}

fn py_wrapped_name(context: *const Context, declaration: PythonView) ?PythonView {
    assert(declaration.kind() == .name_node);
    assert(context.front.language == .python);

    const value = no_recursion_python.binding_assigned_value(declaration) orelse return null;
    const call = value.as_call() orelse return null;
    const name = declaration.text(context.source);
    var arguments = call.arguments();

    for (0..peel_depth_max) |_| {
        const argument = arguments.next() orelse return null;
        if (argument.kind() != .name_node) continue;
        if (std.mem.eql(u8, argument.text(context.source), name)) return argument;
    }

    return null;
}

fn py_unwrap_parens(root: PythonView) PythonView {
    assert(root.index() < root.tree.count());

    var current = root;

    for (0..peel_depth_max) |_| {
        if (current.kind() != .parenthesized) break;

        current = current.child_first() orelse break;
    }

    return current;
}

fn py_attribute_name(attribute: PythonView) ?u32 {
    assert(attribute.kind() == .attribute);
    assert(attribute.index() < attribute.tree.count());

    var positions = attribute.positions_of(.identifier);
    var last: ?u32 = null;

    for (0..positions.remaining) |_| {
        last = positions.next() orelse break;
    }

    return last;
}

fn py_emit_bare_import_edge(
    graph: *CrossGraph,
    imports: *Imports,
    options: *const struct {
        entry: *const PyImportEntry,
        from_path: []const u8,
        depth_next: u8,
        source: u16,
    },
) void {
    assert(options.source < graph.node_count);
    assert(options.from_path.len > 0);

    if (options.entry.kind != .symbol) return;
    if (options.entry.remote_hash == 0) return;

    var file_buffer: [cross_path_bytes_max]u8 = undefined;

    const target_path = python_modules.file_consulted(
        imports,
        &.{
            .from_file = options.from_path,
            .level = options.entry.level,
            .module = options.entry.module_slice(),
        },
        &file_buffer,
    ) orelse return;

    const fid = graph.intern_file(target_path, options.depth_next) orelse return;

    const destination = graph.intern_node(.{
        .container_hash = 0,
        .file_id = fid,
        .local_row = cross_node_none,
        .name_hash = options.entry.remote_hash,
    }) orelse return;

    graph.add_edge(.{ .source = options.source, .target = destination });
}

fn py_emit_attribute_import_edge(
    graph: *CrossGraph,
    imports: *Imports,
    options: *const struct {
        attribute_name: []const u8,
        entry: *const PyImportEntry,
        from_path: []const u8,
        depth_next: u8,
        source: u16,
    },
) void {
    assert(options.source < graph.node_count);
    assert(options.attribute_name.len > 0);

    const attribute_hash = hash_name(options.attribute_name);

    switch (options.entry.kind) {
        .module => py_emit_module_target_edge(graph, imports, &.{
            .attribute_hash = attribute_hash,
            .container_hash = 0,
            .from_path = options.from_path,
            .level = 0,
            .module_name = options.entry.module_slice(),
            .depth_next = options.depth_next,
            .source = options.source,
        }),
        .from_empty => py_emit_module_target_edge(graph, imports, &.{
            .attribute_hash = attribute_hash,
            .container_hash = 0,
            .from_path = options.from_path,
            .level = options.entry.level,
            .module_name = options.entry.remote_slice(),
            .depth_next = options.depth_next,
            .source = options.source,
        }),
        .symbol => {
            var combined: [py_name_bytes_max]u8 = undefined;

            if (combine_module_name(
                &.{ .base = options.entry.module_slice(), .tail = options.entry.remote_slice() },
                &combined,
            )) |sub| {
                if (py_emit_module_target_edge_checked(graph, imports, &.{
                    .attribute_hash = attribute_hash,
                    .container_hash = 0,
                    .from_path = options.from_path,
                    .level = options.entry.level,
                    .module_name = sub,
                    .depth_next = options.depth_next,
                    .source = options.source,
                })) return;
            }

            py_emit_module_target_edge(graph, imports, &.{
                .attribute_hash = attribute_hash,
                .container_hash = options.entry.remote_hash,
                .from_path = options.from_path,
                .level = options.entry.level,
                .module_name = options.entry.module_slice(),
                .depth_next = options.depth_next,
                .source = options.source,
            });
        },
    }
}

fn py_emit_module_target_edge(
    graph: *CrossGraph,
    imports: *Imports,
    options: *const struct {
        attribute_hash: u32,
        container_hash: u32,
        from_path: []const u8,
        level: u32,
        module_name: []const u8,
        depth_next: u8,
        source: u16,
    },
) void {
    assert(options.source < graph.node_count);
    assert(options.attribute_hash != 0);

    _ = py_emit_module_target_edge_checked(graph, imports, &.{
        .attribute_hash = options.attribute_hash,
        .container_hash = options.container_hash,
        .from_path = options.from_path,
        .level = options.level,
        .module_name = options.module_name,
        .depth_next = options.depth_next,
        .source = options.source,
    });
}

fn py_emit_module_target_edge_checked(
    graph: *CrossGraph,
    imports: *Imports,
    options: *const struct {
        attribute_hash: u32,
        container_hash: u32,
        from_path: []const u8,
        level: u32,
        module_name: []const u8,
        depth_next: u8,
        source: u16,
    },
) bool {
    assert(options.source < graph.node_count);
    assert(options.attribute_hash != 0);

    var file_buffer: [cross_path_bytes_max]u8 = undefined;

    const path = python_modules.file_consulted(
        imports,
        &.{
            .from_file = options.from_path,
            .level = options.level,
            .module = options.module_name,
        },
        &file_buffer,
    ) orelse return false;

    const fid = graph.intern_file(path, options.depth_next) orelse return false;

    const destination = graph.intern_node(.{
        .container_hash = options.container_hash,
        .file_id = fid,
        .local_row = cross_node_none,
        .name_hash = options.attribute_hash,
    }) orelse return false;

    graph.add_edge(.{ .source = options.source, .target = destination });

    return true;
}

fn combine_module_name(
    options: *const struct { base: []const u8, tail: []const u8 },
    out: *[py_name_bytes_max]u8,
) ?[]const u8 {
    assert(out.len == py_name_bytes_max);
    assert(options.base.len <= py_name_bytes_max);

    if (options.base.len == 0) return null;
    if (options.tail.len == 0) return null;
    if (options.base.len + 1 + options.tail.len > out.len) return null;

    @memcpy(out[0..options.base.len], options.base);
    out[options.base.len] = '.';
    @memcpy(out[options.base.len + 1 .. options.base.len + 1 + options.tail.len], options.tail);

    return out[0 .. options.base.len + 1 + options.tail.len];
}

fn py_scan_external_source(
    graph: *CrossGraph,
    imports: *Imports,
    file: *const PyExternalFile,
) void {
    assert(file.file_id != 0);
    assert(file.file_path.len > 0);

    var tables: PyExternalTables = .{};

    py_external_pass(graph, imports, file, &tables, false);
    py_external_pass(graph, imports, file, &tables, true);
}

fn py_external_pass(
    graph: *CrossGraph,
    imports: *Imports,
    file: *const PyExternalFile,
    tables: *PyExternalTables,
    emit_calls: bool,
) void {
    assert(file.file_id != 0);
    assert(file.body.len <= std.math.maxInt(u32));

    var state: PyScanState = .{};
    var def_cursor: u32 = 0;
    var offset: usize = 0;

    for (0..py_scan_step_max) |_| {
        if (offset >= file.body.len) return;

        const line_end = std.mem.findScalarPos(u8, file.body, offset, '\n') orelse file.body.len;
        const line = file.body[offset..line_end];

        offset = if (line_end < file.body.len) line_end + 1 else file.body.len;

        const start_triple = state.triple_quote;

        if (start_triple == 0) {
            const pending_definition = !emit_calls and state.pending_def_node != cross_node_none;
            const pending_import = !emit_calls and state.pending_import.active;
            const start_bracket = state.bracket_depth;

            if (pending_import) {
                py_continue_pending_import(line, &state, &tables.imports);
            } else if (pending_definition) {
                py_collect_parameter_chunk(line, state.pending_def_node, &tables.shadows);
            } else if (start_bracket == 0) {
                py_process_line_head(graph, file, tables, &.{
                    .def_cursor = &def_cursor,
                    .emit_calls = emit_calls,
                    .line = line,
                    .state = &state,
                });
            } else {}
        }

        if (emit_calls) {
            if (state.def_current()) |caller| {
                py_scan_line_calls(graph, imports, file, &.{
                    .caller = caller,
                    .class_hash = state.class_hash_current(),
                    .line = line,
                    .state = &state,
                    .tables = tables,
                });
                py_update_pending_after_line(&state, line);

                continue;
            }
        }

        py_advance_line_state(&state, line);
        py_update_pending_after_line(&state, line);
    }
}

fn py_update_pending_after_line(state: *PyScanState, line: []const u8) void {
    assert(state.scope_count <= py_scope_max);
    assert(line.len <= std.math.maxInt(u32));

    if (state.pending_def_node != cross_node_none) {
        if (state.bracket_depth == 0) {
            state.pending_def_node = cross_node_none;
        }
    }

    if (!state.pending_import.active) return;

    if (state.pending_import.backslash) {
        const code = scan.trim_ascii(py_strip_line_comment(line));
        const ends_import = code.len == 0 or code[code.len - 1] != '\\';
        if (ends_import) state.pending_import.active = false;
    } else if (state.bracket_depth == 0) {
        state.pending_import.active = false;
    } else {}
}

fn py_line_indent(line: []const u8) struct { indent: u16, offset: u32 } {
    assert(line.len <= std.math.maxInt(u32));

    var indent: u16 = 0;
    var index: u32 = 0;

    for (line) |ch| {
        if (ch == ' ') {
            indent +|= 1;
            index += 1;
        } else if (ch == '\t') {
            indent +|= 4;
            index += 1;
        } else {
            break;
        }
    }

    return .{ .indent = indent, .offset = index };
}

fn py_process_line_head(
    graph: *CrossGraph,
    file: *const PyExternalFile,
    tables: *PyExternalTables,
    options: *const struct {
        def_cursor: *u32,
        emit_calls: bool,
        line: []const u8,
        state: *PyScanState,
    },
) void {
    assert(file.file_id != 0);
    assert(options.state.scope_count <= py_scope_max);

    const lead = py_line_indent(options.line);
    if (lead.offset >= options.line.len) return;

    const rest = options.line[lead.offset..];
    if (rest[0] == '#') return;
    if (rest[0] == '\r') return;

    options.state.pop_to_indent(lead.indent);

    if (py_starts_keyword(&.{ .keyword = "import", .text = rest })) {
        if (!options.emit_calls) {
            py_parse_plain_import_line(rest["import".len..], options.state, &tables.imports);
        }

        return;
    }

    if (py_starts_keyword(&.{ .keyword = "from", .text = rest })) {
        if (!options.emit_calls) {
            py_parse_from_import_line(rest["from".len..], options.state, &tables.imports);
        }

        return;
    }

    if (py_starts_keyword(&.{ .keyword = "class", .text = rest })) {
        py_process_class_head(tables, &.{
            .emit_calls = options.emit_calls,
            .indent = lead.indent,
            .state = options.state,
            .tail = rest["class".len..],
        });

        return;
    }

    if (py_def_tail(rest)) |tail| {
        py_process_def_head(graph, file, tables, &.{
            .def_cursor = options.def_cursor,
            .emit_calls = options.emit_calls,
            .indent = lead.indent,
            .state = options.state,
            .tail = tail,
        });

        return;
    }

    if (options.emit_calls) return;

    if (options.state.def_current()) |owner| {
        py_collect_statement_shadows(rest, owner, &tables.shadows);
    } else if (lead.indent == 0) {
        py_module_rebinds(rest, &tables.imports);
    } else {}
}

fn py_module_rebinds(rest: []const u8, table: *PyImportTable) void {
    assert(rest.len > 0);
    assert(table.count <= py_import_max);

    var code = scan.trim_ascii(py_strip_line_comment(rest));
    const first = py_first_ident(code) orelse return;
    if (scan.word_in(&py_keywords, first)) return;

    for (0..py_expression_name_max) |_| {
        const equal = py_find_top_level_assign(code) orelse return;
        const value = code[@min(equal + 1, code.len)..];
        var targets = std.mem.tokenizeAny(u8, code[0..equal], "()[], \t*");

        for (0..py_import_max) |_| {
            const target = targets.next() orelse break;
            const name = target[0 .. std.mem.findScalar(u8, target, ':') orelse target.len];
            if (!py_is_plain_ident(name)) break;

            if (py_find_keyword(&.{ .keyword = name, .text = value }) == null) {
                table.rebind(hash_name(name));
            }

            if (name.len < target.len) break;
        }

        code = value;
    }
}

fn py_process_class_head(
    tables: *PyExternalTables,
    options: *const struct {
        emit_calls: bool,
        indent: u16,
        state: *PyScanState,
        tail: []const u8,
    },
) void {
    assert(options.state.scope_count <= py_scope_max);
    assert(options.tail.len <= std.math.maxInt(u32));

    const name = py_first_ident(options.tail) orelse return;
    const name_hash = hash_name(name);

    if (!options.emit_calls) {
        if (options.state.def_current()) |owner| {
            tables.shadows.push_shadow(owner, name_hash);
        } else if (options.indent == 0) {
            tables.imports.rebind(name_hash);
        } else {}
    }

    options.state.push_scope(.{
        .class_hash = name_hash,
        .indent = options.indent,
        .kind = .class_scope,
        .node = cross_node_none,
    });
}

fn py_process_def_head(
    graph: *CrossGraph,
    file: *const PyExternalFile,
    tables: *PyExternalTables,
    options: *const struct {
        def_cursor: *u32,
        emit_calls: bool,
        indent: u16,
        state: *PyScanState,
        tail: []const u8,
    },
) void {
    assert(file.file_id != 0);
    assert(options.state.scope_count <= py_scope_max);

    const name = py_first_ident(options.tail) orelse return;
    const name_hash = hash_name(name);
    const container = options.state.class_hash_current();
    const outer_def = options.state.def_current();

    const node_id: u16 = if (options.emit_calls) blk: {
        if (options.def_cursor.* >= tables.def_count) return;

        const held = tables.def_nodes[options.def_cursor.*];
        options.def_cursor.* += 1;
        break :blk held;
    } else blk: {
        if (outer_def) |owner| {
            tables.shadows.push_shadow(owner, name_hash);
        } else if (options.indent == 0) {
            tables.imports.rebind(name_hash);
        } else {}

        const created = if (outer_def == null)
            graph.intern_node(.{
                .container_hash = container,
                .file_id = file.file_id,
                .local_row = cross_node_none,
                .name_hash = name_hash,
            }) orelse return
        else
            graph.add_private_node(.{
                .file_id = file.file_id,
                .local_row = cross_node_none,
            }) orelse return;

        const is_nested = outer_def != null and container == 0;

        tables.def_push(
            .{
                .name_hash = name_hash,
                .owner_node = if (is_nested) outer_def.? else cross_node_none,
            },
            created,
        );

        break :blk created;
    };

    options.state.push_scope(.{
        .class_hash = container,
        .indent = options.indent,
        .kind = .def_scope,
        .node = node_id,
    });

    if (!options.emit_calls) {
        py_collect_def_parameters_head(options.tail, node_id, options.state, &tables.shadows);
    }
}

fn py_collect_def_parameters_head(
    tail: []const u8,
    def_node: u16,
    state: *PyScanState,
    shadows: *PyShadowTable,
) void {
    assert(def_node < cross_node_max);
    assert(tail.len <= std.math.maxInt(u32));

    const open = std.mem.findScalar(u8, tail, '(') orelse return;
    const after = tail[open + 1 ..];

    py_collect_parameter_chunk(after, def_node, shadows);

    if (std.mem.findScalar(u8, after, ')') == null) {
        state.pending_def_node = def_node;
    }
}

fn py_collect_parameter_chunk(chunk: []const u8, def_node: u16, shadows: *PyShadowTable) void {
    assert(def_node < cross_node_max);
    assert(chunk.len <= std.math.maxInt(u32));

    const code = py_strip_line_comment(chunk);
    var depth: u32 = 0;
    var expect_name = true;
    var position: usize = 0;

    for (0..code.len + 1) |_| {
        if (position >= code.len) return;

        const character = code[position];
        const closes = character == ')' or character == ']' or character == '}';
        const is_quote = character == '"' or character == '\'';
        const opens = character == '(' or character == '[' or character == '{';

        if (is_quote) {
            position = py_skip_inline_quote(code, position, character);
            continue;
        }

        if (opens) {
            depth += 1;
            expect_name = false;
            position += 1;
            continue;
        }

        if (closes) {
            if (depth == 0) return;

            depth -= 1;
            position += 1;
            continue;
        }

        if (depth == 0) {
            const separates = character == ',' or character == ':' or character == '=';

            if (separates) {
                expect_name = character == ',';
                position += 1;
                continue;
            }

            const names_parameter = expect_name and is_ident_start(character);

            if (names_parameter) {
                const end = py_scan_ident_end(code, position);
                const parameter = code[position..end];

                if (!scan.word_in(&py_keywords, parameter)) {
                    shadows.push_shadow(def_node, hash_name(parameter));
                }

                expect_name = false;
                position = end;
                continue;
            }
        }

        position += 1;
    }
}

fn py_skip_inline_quote(code: []const u8, start: usize, quote: u8) usize {
    assert(start < code.len);
    assert(code[start] == quote);

    var position = start + 1;

    for (0..code.len - start) |_| {
        if (position >= code.len) break;

        if (code[position] == '\\') {
            if (position + 1 < code.len) {
                position += 2;
                continue;
            }
        }

        if (code[position] == quote) {
            assert(position > start);

            return position + 1;
        }

        position += 1;
    }

    assert(position > start);

    return position;
}

fn py_collect_statement_shadows(rest: []const u8, owner: u16, shadows: *PyShadowTable) void {
    assert(owner < cross_node_max);
    assert(rest.len > 0);

    const code = scan.trim_ascii(py_strip_line_comment(rest));
    if (code.len == 0) return;

    if (py_starts_keyword(&.{ .keyword = "global", .text = code })) {
        py_push_target_idents(code["global".len..], owner, shadows, true);
        return;
    }

    const for_tail: ?[]const u8 = if (py_starts_keyword(&.{ .keyword = "for", .text = code }))
        code["for".len..]
    else if (py_starts_keyword(&.{ .keyword = "async", .text = code })) blk: {
        const after = scan.trim_ascii(code["async".len..]);

        break :blk if (py_starts_keyword(&.{
            .keyword = "for",
            .text = after,
        })) after["for".len..] else null;
    } else null;

    if (for_tail) |tail| {
        if (py_find_keyword(&.{ .keyword = "in", .text = tail })) |in_position| {
            py_push_target_idents(tail[0..in_position], owner, shadows, false);
        }

        return;
    }

    const has_as_clause = py_starts_keyword(&.{ .keyword = "with", .text = code }) or
        py_starts_keyword(&.{ .keyword = "except", .text = code }) or
        py_starts_keyword(&.{ .keyword = "async", .text = code });

    if (has_as_clause) {
        py_collect_as_targets(code, owner, shadows);
        return;
    }

    const first = py_first_ident(code) orelse return;
    if (scan.word_in(&py_keywords, first)) return;

    if (py_find_top_level_assign(code)) |eq_position| {
        py_push_target_idents(code[0..eq_position], owner, shadows, false);
        return;
    }

    const after_first = scan.trim_ascii(code[first.len..]);

    if (after_first.len > 0) {
        if (after_first[0] == ':') {
            shadows.push_shadow(owner, hash_name(first));
        }
    }
}

fn py_collect_as_targets(code: []const u8, owner: u16, shadows: *PyShadowTable) void {
    assert(owner < cross_node_max);
    assert(code.len > 0);

    var cursor: usize = 0;

    for (0..8) |_| {
        if (cursor >= code.len) return;

        const relative = py_find_keyword(&.{
            .keyword = "as",
            .text = code[cursor..],
        }) orelse return;

        const after = code[cursor + relative + 2 ..];
        const stop = std.mem.findAny(u8, after, ":,") orelse after.len;

        py_push_target_idents(after[0..stop], owner, shadows, false);
        cursor += relative + 2 + stop;
    }
}

fn py_find_top_level_assign(code: []const u8) ?usize {
    assert(code.len <= std.math.maxInt(u32));

    var depth: u32 = 0;
    var position: usize = 0;

    for (0..code.len + 1) |_| {
        if (position >= code.len) return null;

        const character = code[position];
        const is_quote = character == '"' or character == '\'';

        if (is_quote) {
            position = py_skip_inline_quote(code, position, character);
            continue;
        }

        const opens = character == '(' or character == '[' or character == '{';

        if (opens) {
            depth += 1;
            position += 1;
            continue;
        }

        const closes = character == ')' or character == ']' or character == '}';

        if (closes) {
            depth -|= 1;
            position += 1;
            continue;
        }

        if (depth == 0) {
            if (character == '=') {
                const equal_follows = position + 1 < code.len and code[position + 1] == '=';
                const comparison_precedes = position > 0 and (code[position - 1] == '=' or
                    code[position - 1] == '!' or
                    code[position - 1] == '<' or
                    code[position - 1] == '>');

                const assigns = !equal_follows and !comparison_precedes;

                if (assigns) {
                    const follows_an_operator = position > 0 and (code[position - 1] == '+' or
                        code[position - 1] == '-' or
                        code[position - 1] == '*' or
                        code[position - 1] == '/' or
                        code[position - 1] == '%' or
                        code[position - 1] == '|' or
                        code[position - 1] == '&' or
                        code[position - 1] == '^');

                    assert(code[position] == '=');

                    return if (follows_an_operator) position - 1 else position;
                }
            }
        }

        position += 1;
    }

    return null;
}

fn py_push_target_idents(
    raw: []const u8,
    owner: u16,
    shadows: *PyShadowTable,
    is_global: bool,
) void {
    assert(owner < cross_node_max);
    assert(raw.len <= std.math.maxInt(u32));

    var parts = std.mem.splitScalar(u8, raw, ',');

    for (0..16) |_| {
        var piece = scan.trim_ascii(parts.next() orelse break);

        for (0..4) |_| {
            const starts_grouped = piece.len > 0 and
                (piece[0] == '(' or piece[0] == '[' or piece[0] == '*');

            if (starts_grouped) {
                piece = scan.trim_ascii(piece[1..]);
            } else {
                break;
            }
        }

        for (0..4) |_| {
            const ends_grouped = piece.len > 0 and
                (piece[piece.len - 1] == ')' or piece[piece.len - 1] == ']');

            if (ends_grouped) {
                piece = scan.trim_ascii(piece[0 .. piece.len - 1]);
            } else {
                break;
            }
        }

        if (std.mem.findScalar(u8, piece, ':')) |colon| {
            piece = scan.trim_ascii(piece[0..colon]);
        }

        if (!py_is_plain_ident(piece)) continue;
        if (scan.word_in(&py_keywords, piece)) continue;

        if (is_global) {
            shadows.push_global(owner, hash_name(piece));
        } else {
            shadows.push_shadow(owner, hash_name(piece));
        }
    }
}

fn py_is_plain_ident(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len == 0) return false;
    if (!is_ident_start(text[0])) return false;

    for (text[1..]) |ch| {
        if (!is_ident_continue(ch)) return false;
    }

    return true;
}

fn py_def_tail(rest: []const u8) ?[]const u8 {
    assert(rest.len > 0);

    if (py_starts_keyword(&.{ .keyword = "def", .text = rest })) return rest["def".len..];

    if (py_starts_keyword(&.{ .keyword = "async", .text = rest })) {
        const after = scan.trim_ascii(rest["async".len..]);
        if (py_starts_keyword(&.{ .keyword = "def", .text = after })) return after["def".len..];
    }

    return null;
}

fn py_starts_keyword(options: *const struct { keyword: []const u8, text: []const u8 }) bool {
    assert(options.keyword.len > 0);

    if (!std.mem.startsWith(u8, options.text, options.keyword)) return false;
    if (options.text.len == options.keyword.len) return true;

    return !is_ident_continue(options.text[options.keyword.len]);
}

fn py_first_ident(text: []const u8) ?[]const u8 {
    assert(text.len <= std.math.maxInt(u32));

    const trimmed = scan.trim_ascii(text);
    if (trimmed.len == 0) return null;
    if (!is_ident_start(trimmed[0])) return null;

    var end: usize = 1;

    for (trimmed[1..]) |ch| {
        if (!is_ident_continue(ch)) break;

        end += 1;
    }

    return trimmed[0..end];
}

fn py_parse_plain_import_line(
    tail: []const u8,
    state: *PyScanState,
    table: *PyImportTable,
) void {
    assert(table.count <= py_import_max);
    assert(tail.len <= std.math.maxInt(u32));

    const owner_node = state.def_current() orelse cross_node_none;
    var code = scan.trim_ascii(py_strip_line_comment(tail));
    const continues = code.len > 0 and code[code.len - 1] == '\\';

    if (continues) code = scan.trim_ascii(code[0 .. code.len - 1]);

    py_parse_plain_import_items(code, owner_node, table);

    if (continues) {
        state.pending_import = .{
            .active = true,
            .backslash = true,
            .owner_node = owner_node,
            .plain = true,
        };
    }
}

fn py_parse_plain_import_items(code: []const u8, owner_node: u16, table: *PyImportTable) void {
    assert(table.count <= py_import_max);
    assert(code.len <= std.math.maxInt(u32));
    assert(owner_node == cross_node_none or owner_node < cross_node_max);

    var parts = std.mem.splitScalar(u8, code, ',');

    for (0..16) |_| {
        const raw = scan.trim_ascii(parts.next() orelse break);
        if (raw.len == 0) continue;

        const parsed = py_split_as(raw);
        if (parsed.target.len == 0) continue;

        const local = if (parsed.alias.len > 0)
            parsed.alias
        else if (std.mem.findScalar(u8, parsed.target, '.')) |dot|
            parsed.target[0..dot]
        else
            parsed.target;

        if (local.len == 0) continue;

        table.push(&.{
            .kind = .module,
            .level = 0,
            .local_name = local,
            .module_name = if (parsed.alias.len > 0) parsed.target else local,
            .owner_node = owner_node,
            .remote_name = "",
        });
    }
}

fn py_parse_from_import_line(
    tail: []const u8,
    state: *PyScanState,
    table: *PyImportTable,
) void {
    assert(table.count <= py_import_max);
    assert(tail.len <= std.math.maxInt(u32));

    const owner_node = state.def_current() orelse cross_node_none;
    var code = scan.trim_ascii(py_strip_line_comment(tail));
    const continues_bs = code.len > 0 and code[code.len - 1] == '\\';

    if (continues_bs) code = scan.trim_ascii(code[0 .. code.len - 1]);

    const import_position = py_find_keyword(&.{ .keyword = "import", .text = code }) orelse return;
    const module_raw = scan.trim_ascii(code[0..import_position]);
    const names_raw = scan.trim_ascii(code[import_position + "import".len ..]);
    var level: u32 = 0;

    for (module_raw) |ch| {
        if (ch != '.') break;

        level += 1;
    }

    const module_name = scan.trim_ascii(module_raw[level..]);
    if (module_name.len > py_name_bytes_max) return;

    const opened_paren = names_raw.len > 0 and names_raw[0] == '(';
    const closed_paren = std.mem.findScalar(u8, names_raw, ')') != null;

    py_parse_from_import_items(
        names_raw,
        &.{ .level = level, .module_name = module_name, .owner_node = owner_node },
        table,
    );

    const continues = (opened_paren and !closed_paren) or continues_bs;

    if (continues) {
        var pending: PyPendingImport = .{
            .active = true,
            .backslash = !opened_paren and continues_bs,
            .level = level,
            .module_length = @intCast(module_name.len),
            .owner_node = owner_node,
            .plain = false,
        };

        if (module_name.len > 0) @memcpy(pending.module_buffer[0..module_name.len], module_name);
        state.pending_import = pending;
    }
}

fn py_continue_pending_import(line: []const u8, state: *PyScanState, table: *PyImportTable) void {
    assert(state.pending_import.active);
    assert(table.count <= py_import_max);
    if (line.len > 0) assert(line[line.len - 1] != '\n');

    var code = scan.trim_ascii(py_strip_line_comment(line));

    const continued = state.pending_import.backslash and
        code.len > 0 and
        code[code.len - 1] == '\\';

    if (continued) {
        code = scan.trim_ascii(code[0 .. code.len - 1]);
    }

    if (state.pending_import.plain) {
        py_parse_plain_import_items(code, state.pending_import.owner_node, table);
        return;
    }

    py_parse_from_import_items(
        code,
        &.{
            .level = state.pending_import.level,
            .module_name = state.pending_import.module_slice(),
            .owner_node = state.pending_import.owner_node,
        },
        table,
    );
}

fn py_parse_from_import_items(
    names_raw: []const u8,
    meta: *const struct { level: u32, module_name: []const u8, owner_node: u16 },
    table: *PyImportTable,
) void {
    assert(table.count <= py_import_max);
    assert(names_raw.len <= std.math.maxInt(u32));

    var trimmed = scan.trim_ascii(names_raw);

    if (trimmed.len > 0) {
        if (trimmed[0] == '(') trimmed = trimmed[1..];
    }

    if (std.mem.findScalar(u8, trimmed, ')')) |close| {
        trimmed = trimmed[0..close];
    }

    var parts = std.mem.splitScalar(u8, trimmed, ',');

    for (0..32) |_| {
        const raw = scan.trim_ascii(parts.next() orelse break);
        if (raw.len == 0) continue;
        if (std.mem.eql(u8, raw, "*")) continue;

        const parsed = py_split_as(raw);
        if (parsed.target.len == 0) continue;

        const local = if (parsed.alias.len > 0) parsed.alias else parsed.target;

        table.push(&.{
            .kind = if (meta.module_name.len == 0) .from_empty else .symbol,
            .level = meta.level,
            .local_name = local,
            .module_name = meta.module_name,
            .owner_node = meta.owner_node,
            .remote_name = parsed.target,
        });
    }
}

fn py_strip_line_comment(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    const hash = std.mem.findScalar(u8, text, '#') orelse return text;

    return text[0..hash];
}

fn py_find_keyword(options: *const struct { keyword: []const u8, text: []const u8 }) ?usize {
    assert(options.keyword.len > 0);

    if (options.text.len < options.keyword.len) return null;

    var index: usize = 0;

    for (0..options.text.len) |_| {
        if (index + options.keyword.len > options.text.len) return null;

        const before_ok = index == 0 or !is_ident_continue(options.text[index - 1]);

        if (before_ok) {
            const after_ok = index + options.keyword.len == options.text.len or
                !is_ident_continue(options.text[index + options.keyword.len]);

            if (after_ok) {
                if (std.mem.eql(
                    u8,
                    options.text[index .. index + options.keyword.len],
                    options.keyword,
                )) return index;
            }
        }

        index += 1;
    }

    return null;
}

fn py_split_as(raw: []const u8) struct { alias: []const u8, target: []const u8 } {
    assert(raw.len <= std.math.maxInt(u32));

    const position = py_find_keyword(&.{
        .keyword = "as",
        .text = raw,
    }) orelse return .{ .alias = "", .target = raw };

    return .{
        .alias = scan.trim_ascii(raw[position + 2 ..]),
        .target = scan.trim_ascii(raw[0..position]),
    };
}

fn py_advance_line_state(state: *PyScanState, line: []const u8) void {
    assert(line.len <= std.math.maxInt(u32));
    assert(state.scope_count <= py_scope_max);

    var position: usize = 0;

    for (0..line.len + 1) |_| {
        if (position >= line.len) return;

        if (state.triple_quote != 0) {
            position = py_step_triple(state, line, position);
            continue;
        }

        const character = line[position];
        if (character == '#') return;

        const is_quote = character == '"' or character == '\'';

        if (is_quote) {
            position = py_step_quote(state, line, position, character);
            continue;
        }

        switch (character) {
            '(', '[', '{' => state.bracket_depth += 1,
            ')', ']', '}' => state.bracket_depth -|= 1,
            else => {},
        }

        position += 1;
    }
}

fn py_scan_ident_end(line: []const u8, start: usize) usize {
    assert(start < line.len);
    assert(is_ident_start(line[start]));

    var position = start + 1;

    for (0..line.len - start) |_| {
        if (position >= line.len) break;
        if (!is_ident_continue(line[position])) break;

        position += 1;
    }

    assert(position > start);
    assert(position <= line.len);

    return position;
}

fn py_scan_line_calls(
    graph: *CrossGraph,
    imports: *Imports,
    file: *const PyExternalFile,
    options: *const struct {
        caller: u16,
        class_hash: u32,
        line: []const u8,
        state: *PyScanState,
        tables: *const PyExternalTables,
    },
) void {
    assert(options.caller < graph.node_count);
    assert(file.file_id != 0);

    var position: usize = 0;
    var win: PyTokWindow = .{};

    if (options.state.bracket_depth == 0) options.state.expression_count = 0;

    for (0..options.line.len + 1) |_| {
        if (position >= options.line.len) return;

        if (options.state.triple_quote != 0) {
            position = py_step_triple(options.state, options.line, position);
            win.prev1 = .{ .kind = .other, .text = "" };
            continue;
        }

        const character = options.line[position];
        const is_quote = character == '"' or character == '\'';
        const is_space = character == ' ' or character == '\t' or character == '\r';
        if (character == '#') return;

        if (is_space) {
            position += 1;
            continue;
        }

        if (is_quote) {
            position = py_step_quote(options.state, options.line, position, character);
            win.push(&.{ .kind = .other, .text = "" });
            continue;
        }

        if (is_ident_start(character)) {
            const end = py_scan_ident_end(options.line, position);
            const word = options.line[position..end];

            py_step_expression_word(options.state, word);
            win.push(&.{ .kind = .ident, .text = word });
            position = end;
            continue;
        }

        if (character == '(') {
            py_emit_external_call(graph, imports, file, &.{
                .caller = options.caller,
                .class_hash = options.class_hash,
                .state = options.state,
                .tables = options.tables,
                .win = win,
            });
        }

        py_step_expression_byte(options.state, options.line, position);
        win.push(&.{ .kind = if (character == '.') .dot else .other, .text = "" });
        position += 1;
    }
}

fn py_step_expression_word(state: *PyScanState, word: []const u8) void {
    assert(word.len > 0);
    assert(state.expression_count <= py_expression_scope_max);

    if (std.mem.eql(u8, word, "for")) return state.lambda_end();

    if (std.mem.eql(u8, word, "lambda")) {
        return state.expression_push(&.{
            .depth = state.bracket_depth,
            .kind = .lambda_parameters,
        });
    }

    const scope = state.expression_last() orelse return;
    if (scope.kind != .lambda_parameters) return;
    if (scope.depth == state.bracket_depth) scope.step_parameter(word);
}

fn py_step_expression_byte(state: *PyScanState, line: []const u8, position: usize) void {
    assert(position < line.len);
    assert(state.expression_count <= py_expression_scope_max);

    switch (line[position]) {
        '(', '[', '{' => {
            state.bracket_depth += 1;

            var scope: PyExpressionScope = .{
                .depth = state.bracket_depth,
                .kind = .comprehension,
            };

            py_comprehension_names(line[position + 1 ..], &scope);

            if (scope.count > 0) state.expression_push(&scope);
        },
        ')', ']', '}' => {
            state.bracket_depth -|= 1;
            state.expressions_close();
        },
        ',', ':' => |byte| state.lambda_step(byte),
        else => {},
    }
}

fn py_comprehension_names(code: []const u8, scope: *PyExpressionScope) void {
    assert(scope.kind == .comprehension);
    assert(code.len <= std.math.maxInt(u32));

    var depth: u32 = 0;
    var is_target = false;
    var position: usize = 0;

    for (0..code.len + 1) |_| {
        if (position >= code.len) return;

        const character = code[position];

        if (character == '#') return;

        const is_quote = character == '"' or character == '\'';

        if (is_quote) {
            position = py_skip_inline_quote(code, position, character);

            continue;
        }

        if (is_ident_start(character)) {
            const end = py_scan_ident_end(code, position);
            const word = code[position..end];

            if (std.mem.eql(u8, word, "for")) {
                is_target = depth == 0;
            } else if (std.mem.eql(u8, word, "in")) {
                is_target = false;
            } else if (is_target) {
                scope.push(word);
            } else {}

            position = end;

            continue;
        }

        switch (character) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => {
                if (depth == 0) return;

                depth -= 1;
            },
            else => {},
        }

        position += 1;
    }
}

fn py_resolve_scoped_name(
    state: *const PyScanState,
    tables: *const PyExternalTables,
    name_hash: u32,
) PyScopedLookup {
    assert(state.scope_count <= py_scope_max);
    assert(name_hash != 0);

    if (state.expression_holds(name_hash)) return .{ .shadowed = cross_node_none };

    for (0..state.scope_count) |step| {
        const scope = state.scopes[state.scope_count - 1 - step];
        if (scope.kind != .def_scope) continue;

        if (tables.shadows.is_shadowed(scope.node, name_hash)) return .{ .shadowed = scope.node };

        if (tables.imports.find_exact(scope.node, name_hash)) |entry| {
            return .{ .imported = entry };
        }
    }

    if (tables.imports.find_exact(cross_node_none, name_hash)) |entry| {
        return .{ .imported = entry };
    }

    return .module_local;
}

fn py_emit_external_call(
    graph: *CrossGraph,
    imports: *Imports,
    file: *const PyExternalFile,
    options: *const struct {
        caller: u16,
        class_hash: u32,
        state: *const PyScanState,
        tables: *const PyExternalTables,
        win: PyTokWindow,
    },
) void {
    assert(options.caller < graph.node_count);
    assert(file.file_id != 0);

    const prev1 = options.win.prev1;
    const prev2 = options.win.prev2;
    if (prev1.kind != .ident) return;
    if (prev1.text.len == 0) return;

    if (prev2.kind == .dot) {
        py_emit_external_attribute_call(graph, imports, file, &.{
            .attribute_text = prev1.text,
            .caller = options.caller,
            .class_hash = options.class_hash,
            .owner = options.win.prev3,
            .state = options.state,
            .tables = options.tables,
        });

        return;
    }

    if (scan.word_in(&py_keywords, prev1.text)) return;

    if (prev2.kind == .ident) {
        if (std.mem.eql(u8, prev2.text, "def")) return;
        if (std.mem.eql(u8, prev2.text, "class")) return;
    }

    const name_hash = hash_name(prev1.text);

    switch (py_resolve_scoped_name(options.state, options.tables, name_hash)) {
        .shadowed => |owner| py_emit_nested_edges(graph, options.tables, .{
            .caller = options.caller,
            .name = .{ .name_hash = name_hash, .owner_node = owner },
        }),
        .imported => |entry| {
            py_emit_bare_import_edge(graph, imports, &.{
                .entry = entry,
                .from_path = file.file_path,
                .depth_next = file.depth_next,
                .source = options.caller,
            });
        },
        .module_local => {
            if (graph.find_node(file.file_id, .{
                .container_hash = 0,
                .name_hash = name_hash,
            })) |destination| {
                graph.add_edge(.{ .source = options.caller, .target = destination });
            }
        },
    }
}

fn py_emit_nested_edges(
    graph: *CrossGraph,
    tables: *const PyExternalTables,
    options: struct { caller: u16, name: PyScopedName },
) void {
    assert(options.caller < graph.node_count);
    assert(options.name.name_hash != 0);

    if (options.name.owner_node == cross_node_none) return;

    for (tables.def_names[0..tables.def_count], 0..) |held, index| {
        if (held.owner_node != options.name.owner_node) continue;
        if (held.name_hash != options.name.name_hash) continue;

        graph.add_edge(.{ .source = options.caller, .target = tables.def_nodes[index] });
    }
}

fn py_emit_external_attribute_call(
    graph: *CrossGraph,
    imports: *Imports,
    file: *const PyExternalFile,
    options: *const struct {
        attribute_text: []const u8,
        caller: u16,
        class_hash: u32,
        owner: GoTok,
        state: *const PyScanState,
        tables: *const PyExternalTables,
    },
) void {
    assert(options.caller < graph.node_count);
    assert(options.attribute_text.len > 0);

    if (options.owner.kind != .ident) return;
    if (options.owner.text.len == 0) return;

    const is_self = std.mem.eql(u8, options.owner.text, "self") or
        std.mem.eql(u8, options.owner.text, "cls");

    if (is_self) {
        if (options.class_hash != 0) {
            const destination = graph.find_node(file.file_id, .{
                .container_hash = options.class_hash,
                .name_hash = hash_name(options.attribute_text),
            }) orelse return;

            graph.add_edge(.{ .source = options.caller, .target = destination });

            return;
        }
    }

    const owner_hash = hash_name(options.owner.text);

    const entry = switch (py_resolve_scoped_name(options.state, options.tables, owner_hash)) {
        .imported => |found| found,
        .module_local, .shadowed => return,
    };

    py_emit_attribute_import_edge(graph, imports, &.{
        .attribute_name = options.attribute_text,
        .entry = entry,
        .from_path = file.file_path,
        .depth_next = file.depth_next,
        .source = options.caller,
    });
}

fn py_step_triple(state: *PyScanState, line: []const u8, start: usize) usize {
    assert(state.triple_quote == '"' or state.triple_quote == '\'');
    assert(start < line.len);

    const quote = state.triple_quote;
    var position = start;

    for (0..line.len - start) |_| {
        if (position >= line.len) break;

        if (line[position] == '\\') {
            if (position + 1 < line.len) {
                position += 2;
                continue;
            }
        }

        const triple = position + 2 < line.len and
            line[position] == quote and
            line[position + 1] == quote and
            line[position + 2] == quote;

        if (triple) {
            state.triple_quote = 0;
            assert(position + 2 < line.len);

            return position + 3;
        }

        position += 1;
    }

    assert(position > start);

    return position;
}

fn py_step_quote(state: *PyScanState, line: []const u8, start: usize, quote: u8) usize {
    assert(start < line.len);
    assert(line[start] == quote);

    const triple = start + 2 < line.len and line[start + 1] == quote and line[start + 2] == quote;

    if (triple) {
        state.triple_quote = quote;
        return start + 3;
    }

    var position = start + 1;

    for (0..line.len - start) |_| {
        if (position >= line.len) break;

        if (line[position] == '\\') {
            if (position + 1 < line.len) {
                position += 2;
                continue;
            }
        }

        if (line[position] == quote) {
            assert(position > start);

            return position + 1;
        }

        position += 1;
    }

    assert(position > start);

    return position;
}

fn read_external_file(imports: *Imports, path: []const u8) ?[]const u8 {
    assert(path.len > 0);
    assert(imports.source.len > 0);

    imports.parsed.clear();
    imports.source_length = 0;
    imports.consulted = true;

    const body = std.Io.Dir.cwd().readFile(
        imports.io,
        path,
        imports.source,
    ) catch |err| switch (scylla.path.system_error_of(err)) {
        error.AccessDenied,
        error.FileNotFound,
        error.IsDirectory,
        error.NameTooLong,
        error.NotDirectory,
        error.PathNotFound,
        error.PermissionDenied,
        error.SymlinkLoop,
        error.Unexpected,
        => return null,
    };

    if (body.len == imports.source.len) return null;

    return body;
}

fn test_analysis_init(gpa: std.mem.Allocator, io: std.Io, analysis: *Analysis) !void {
    assert(testing.limits.diagnostic_count_max > 0);
    assert(testing.limits.uri_bytes_max > 0);

    try analysis.init(gpa, io, &.{
        .calls = .{
            .edge_count_max = testing.limits.call_edge_count_max,
            .function_count_max = testing.limits.function_count_max,
            .node_count_max = testing.limits.front.node_count_max,
        },
        .fixes = .{
            .edit_count_max = testing.limits.fix_edit_count_max,
            .fix_count_max = testing.limits.diagnostic_count_max,
            .text_bytes_max = testing.limits.diagnostic_bytes_max,
        },
        .front = testing.limits.front,
        .import_bytes_max = 1 << 14,
        .suppression_count_max = testing.limits.suppression_count_max,
        .uri_bytes_max = testing.limits.uri_bytes_max,
    });
}

fn expect_cross_file_count(
    language: Language,
    files: []const TestFile,
    entry_index: usize,
    expected: u32,
) !void {
    assert(files.len > 0);
    assert(entry_index < files.len);

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{ .iterate = true });
    defer temporary.cleanup();

    for (files) |file| {
        if (std.Io.Dir.path.dirname(file.name)) |directory| {
            try temporary.dir.createDirPath(io, directory);
        }

        try temporary.dir.writeFile(io, .{ .sub_path = file.name, .data = file.contents });
    }

    const entry_path = try std.Io.Dir.path.join(gpa, &.{
        std.testing.TmpDir.parent_dir_path,
        &temporary.sub_path,
        files[entry_index].name,
    });

    defer gpa.free(entry_path);

    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var settings = Settings.default;

    settings.rules = .empty;
    settings.rules.insert(rules.registry.index_of("TS001").?);

    var analysis: Analysis = undefined;

    try test_analysis_init(gpa, io, &analysis);
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &.{
        .diagnostic_bytes_max = testing.limits.diagnostic_bytes_max,
        .diagnostic_count_max = testing.limits.diagnostic_count_max,
        .directive_count_max = testing.limits.suppression_count_max,
        .line_count_max = 1 << 10,
        .text_bytes_max = 1 << 14,
        .uri_bytes_max = testing.limits.uri_bytes_max,
    });

    defer document.deinit(gpa);

    try document.file.uri_set(entry_path);
    document.state.language = language;

    var reader: std.Io.Reader = .fixed(files[entry_index].contents);

    try document.file.text_read(&reader, null);
    analysis.run(document.entry(), &rules, &settings);

    const got = document.state.diagnostics.count();

    try std.testing.expectEqual(expected, got);
}

test "zig two-file call cycle reports in both files" {
    const files = [_]TestFile{
        .{
            .name = "a.zig",
            .contents = "const b = @import(\"b.zig\");\n\npub fn ping(n: u32) u32 {\n" ++
                "    if (n == 0) return 0;\n\n    return b.pong(n - 1);\n}\n",
        },
        .{
            .name = "b.zig",
            .contents = "const a = @import(\"a.zig\");\n\npub fn pong(n: u32) u32 {\n" ++
                "    if (n == 0) return 0;\n\n    return a.ping(n - 1);\n}\n",
        },
    };

    try expect_cross_file_count(.zig, &files, 0, 1);
    try expect_cross_file_count(.zig, &files, 1, 1);
}

const TestFile = struct {
    contents: []const u8,
    name: []const u8,
};

test "zig three-file cycle and imported struct method cycle report" {
    const chain = [_]TestFile{
        .{
            .name = "a.zig",
            .contents = "const b = @import(\"b.zig\");\n\npub fn first(n: u32) u32 {\n" ++
                "    if (n == 0) return 0;\n\n    return b.second(n - 1);\n}\n",
        },
        .{
            .name = "b.zig",
            .contents = "const c = @import(\"c.zig\");\n\npub fn second(n: u32) u32 {\n" ++
                "    if (n == 0) return 0;\n\n    return c.third(n - 1);\n}\n",
        },
        .{
            .name = "c.zig",
            .contents = "const a = @import(\"a.zig\");\n\npub fn third(n: u32) u32 {\n" ++
                "    if (n == 0) return 0;\n\n    return a.first(n - 1);\n}\n",
        },
    };

    const struct_cycle = [_]TestFile{
        .{
            .name = "python.zig",
            .contents = "const onset = @import(\"python/onset.zig\");\n\n" ++
                "pub const Emitter = struct {\n" ++
                "    depth: u32,\n\n" ++
                "    pub fn wrapping(emitter: *Emitter, n: u32) u32 {\n" ++
                "        if (n == 0) return emitter.depth;\n\n" ++
                "        return onset.wrap_arithmetic(emitter, n - 1);\n" ++
                "    }\n" ++
                "};\n",
        },
        .{
            .name = "python/onset.zig",
            .contents = "const Emitter = @import(\"../python.zig\").Emitter;\n\n" ++
                "pub fn wrap_arithmetic(emitter: *Emitter, n: u32) u32 {\n" ++
                "    if (n == 0) return 0;\n\n" ++
                "    return emitter.wrapping(n - 1);\n" ++
                "}\n",
        },
    };

    try expect_cross_file_count(.zig, &chain, 0, 1);
    try expect_cross_file_count(.zig, &struct_cycle, 0, 1);
    try expect_cross_file_count(.zig, &struct_cycle, 1, 1);
}

test "zig mutual imports without a function cycle stay quiet" {
    const files = [_]TestFile{
        .{
            .name = "a.zig",
            .contents = "const b = @import(\"b.zig\");\n\npub fn entry(n: u32) u32 {\n" ++
                "    return b.step(n);\n}\n\npub fn leaf(n: u32) u32 {\n" ++
                "    return n + 1;\n}\n",
        },
        .{
            .name = "b.zig",
            .contents = "const a = @import(\"a.zig\");\n\npub fn step(n: u32) u32 {\n" ++
                "    return a.leaf(n);\n}\n",
        },
    };

    try expect_cross_file_count(.zig, &files, 0, 0);
    try expect_cross_file_count(.zig, &files, 1, 0);
}

test "go same-package two-file, three-file, and method cycles report" {
    const pair = [_]TestFile{
        .{
            .name = "a.go",
            .contents = "package main\n\nfunc ping(n int) int {\n" ++
                "    if n == 0 {\n        return 0\n    }\n\n    return pong(n - 1)\n}\n",
        },
        .{
            .name = "b.go",
            .contents = "package main\n\nfunc pong(n int) int {\n" ++
                "    if n == 0 {\n        return 0\n    }\n\n    return ping(n - 1)\n}\n",
        },
    };

    const methods = [_]TestFile{
        .{
            .name = "a.go",
            .contents = "package main\n\ntype Node struct{}\n\n" ++
                "func (n *Node) Ping(k int) int {\n" ++
                "    if k == 0 {\n        return 0\n    }\n\n    return n.Pong(k - 1)\n}\n",
        },
        .{
            .name = "b.go",
            .contents = "package main\n\nfunc (n *Node) Pong(k int) int {\n" ++
                "    if k == 0 {\n        return 0\n    }\n\n    return n.Ping(k - 1)\n}\n",
        },
    };

    const quiet = [_]TestFile{
        .{
            .name = "a.go",
            .contents = "package main\n\nfunc entry(n int) int {\n    return helper(n)\n}\n\n" ++
                "func leaf(n int) int {\n    return n\n}\n",
        },
        .{
            .name = "b.go",
            .contents = "package main\n\nfunc helper(n int) int {\n    return leaf(n)\n}\n",
        },
    };

    const other_package = [_]TestFile{
        .{
            .name = "a.go",
            .contents = "package main\n\nfunc ping(n int) int {\n    return pong(n - 1)\n}\n",
        },
        .{
            .name = "b.go",
            .contents = "package other\n\nfunc pong(n int) int {\n    return ping(n - 1)\n}\n",
        },
    };

    const chain = [_]TestFile{
        .{
            .name = "a.go",
            .contents = "package main\n\nfunc first(n int) int {\n    if n == 0 {\n" ++
                "        return 0\n    }\n\n    return second(n - 1)\n}\n",
        },
        .{
            .name = "b.go",
            .contents = "package main\n\nfunc second(n int) int {\n    if n == 0 {\n" ++
                "        return 0\n    }\n\n    return third(n - 1)\n}\n",
        },
        .{
            .name = "c.go",
            .contents = "package main\n\nfunc third(n int) int {\n    if n == 0 {\n" ++
                "        return 0\n    }\n\n    return first(n - 1)\n}\n",
        },
    };

    try expect_cross_file_count(.go, &pair, 0, 1);
    try expect_cross_file_count(.go, &pair, 1, 1);
    try expect_cross_file_count(.go, &chain, 0, 1);
    try expect_cross_file_count(.go, &methods, 0, 1);
    try expect_cross_file_count(.go, &methods, 1, 1);
    try expect_cross_file_count(.go, &quiet, 0, 0);
    try expect_cross_file_count(.go, &other_package, 0, 0);
}

test "python cross-file import and from-import cycles report" {
    const module_cycle = [_]TestFile{
        .{
            .name = "pa.py",
            .contents = "import pb\n\n\ndef ping(n):\n    if n == 0:\n        return 0\n\n" ++
                "    return pb.pong(n - 1)\n",
        },
        .{
            .name = "pb.py",
            .contents = "import pa\n\n\ndef pong(n):\n    if n == 0:\n        return 0\n\n" ++
                "    return pa.ping(n - 1)\n",
        },
    };

    const chain_cycle = [_]TestFile{
        .{
            .name = "pa.py",
            .contents = "import pb\n\n\ndef first(n):\n    if n == 0:\n        return 0\n\n" ++
                "    return pb.second(n - 1)\n",
        },
        .{
            .name = "pb.py",
            .contents = "import pc\n\n\ndef second(n):\n    if n == 0:\n        return 0\n\n" ++
                "    return pc.third(n - 1)\n",
        },
        .{
            .name = "pc.py",
            .contents = "import pa\n\n\ndef third(n):\n    if n == 0:\n        return 0\n\n" ++
                "    return pa.first(n - 1)\n",
        },
    };

    const from_cycle = [_]TestFile{
        .{
            .name = "pa.py",
            .contents = "def ping(n):\n    from pb import pong\n\n    if n == 0:\n" ++
                "        return 0\n\n    return pong(n - 1)\n",
        },
        .{
            .name = "pb.py",
            .contents = "def pong(n):\n    from pa import ping as call_ping\n\n" ++
                "    if n == 0:\n        return 0\n\n    return call_ping(n - 1)\n",
        },
    };

    const quiet = [_]TestFile{
        .{
            .name = "pa.py",
            .contents = "import pb\n\n\ndef entry(n):\n    return pb.helper(n)\n\n\n" ++
                "def leaf(n):\n    return n\n",
        },
        .{
            .name = "pb.py",
            .contents = "import pa\n\n\ndef helper(n):\n    return pa.leaf(n)\n",
        },
    };

    try expect_cross_file_count(.python, &module_cycle, 0, 1);
    try expect_cross_file_count(.python, &module_cycle, 1, 1);
    try expect_cross_file_count(.python, &chain_cycle, 0, 1);
    try expect_cross_file_count(.python, &from_cycle, 0, 1);
    try expect_cross_file_count(.python, &from_cycle, 1, 1);
    try expect_cross_file_count(.python, &quiet, 0, 0);
}

test "function-local closures and nested defs never resolve across files" {
    const go_closures = [_]TestFile{
        .{
            .name = "parse.go",
            .contents = "package fzf\n\nimport \"errors\"\n\n" ++
                "func parseTiebreak(str string) error {\n    seen := false\n" ++
                "    check := func(flag *bool, name string) error {\n" ++
                "        if *flag {\n            return errors.New(name)\n        }\n" ++
                "        *flag = true\n        return nil\n    }\n" ++
                "    return check(&seen, str)\n}\n\n" ++
                "func parseOptions(words []string) error {\n    for _, word := range words {\n" ++
                "        if err := parseTiebreak(word); err != nil {\n" ++
                "            return err\n        }\n    }\n    return nil\n}\n",
        },
        .{
            .name = "parse_test.go",
            .contents = "package fzf\n\nimport \"testing\"\n\n" ++
                "func TestDefault(t *testing.T) {\n    check := func(words []string) {\n" ++
                "        if parseOptions(words) != nil {\n            t.Error()\n        }\n" ++
                "    }\n    check([]string{\"index\"})\n}\n",
        },
    };

    const go_shadowed = [_]TestFile{
        .{
            .name = "a.go",
            .contents = "package p\n\nfunc check() {\n    helper()\n}\n",
        },
        .{
            .name = "b.go",
            .contents = "package p\n\nfunc helper() {\n    check := func() {}\n    check()\n}\n",
        },
    };

    const zig_local = [_]TestFile{
        .{
            .name = "a.zig",
            .contents = "const b = @import(\"b.zig\");\n\npub fn outer() void {\n" ++
                "    const Local = struct {\n        fn step() void {\n" ++
                "            b.run();\n        }\n    };\n    Local.step();\n}\n",
        },
        .{
            .name = "b.zig",
            .contents = "const a = @import(\"a.zig\");\n\npub fn run() void {\n" ++
                "    const Local = struct {\n        fn step() void {}\n    };\n" ++
                "    Local.step();\n    _ = a;\n}\n",
        },
    };

    const py_nested = [_]TestFile{
        .{
            .name = "pa.py",
            .contents = "import pb\n\n\ndef outer():\n    def helper():\n" ++
                "        return pb.run()\n\n    return helper()\n",
        },
        .{
            .name = "pb.py",
            .contents = "import pa\n\n\ndef run():\n    def helper():\n        return 1\n\n" ++
                "    return helper()\n",
        },
    };

    try expect_cross_file_count(.go, &go_closures, 0, 0);
    try expect_cross_file_count(.go, &go_closures, 1, 0);
    try expect_cross_file_count(.go, &go_shadowed, 0, 0);
    try expect_cross_file_count(.zig, &zig_local, 0, 0);
    try expect_cross_file_count(.python, &py_nested, 0, 0);
}

test "TIGER-1636 cross-file methods and multiline python imports report" {
    const go_field_methods = [_]TestFile{
        .{
            .name = "node.go",
            .contents = "package main\n\ntype Node struct {\n    kid *Node\n}\n\n" ++
                "func (n *Node) Walk(depth int) int {\n    if n.kid == nil {\n" ++
                "        return depth\n    }\n    return n.kid.Step(depth + 1)\n}\n",
        },
        .{
            .name = "step.go",
            .contents = "package main\n\nfunc (n *Node) Step(depth int) int {\n" ++
                "    return n.Walk(depth)\n}\n",
        },
    };

    const zig_field_methods = [_]TestFile{
        .{
            .name = "a.zig",
            .contents = "const B = @import(\"b.zig\").B;\n\npub const A = struct {\n" ++
                "    b: *B,\n\n    pub fn ping(self: *A, n: u32) u32 {\n" ++
                "        if (n == 0) return 0;\n        return self.b.pong(n - 1);\n    }\n};\n",
        },
        .{
            .name = "b.zig",
            .contents = "const A = @import(\"a.zig\").A;\n\npub const B = struct {\n" ++
                "    a: *A,\n\n    pub fn pong(self: *B, n: u32) u32 {\n" ++
                "        if (n == 0) return 0;\n        return self.a.ping(n - 1);\n    }\n};\n",
        },
    };

    const py_multiline = [_]TestFile{
        .{
            .name = "pkg/__init__.py",
            .contents = "",
        },
        .{
            .name = "pkg/algorithms.py",
            .contents = "def safe_sort(values):\n    return sort_tuples(values)\n\n\n" ++
                "def sort_tuples(values):\n    from pkg.construction import to_arrays\n\n" ++
                "    return to_arrays(values)\n",
        },
        .{
            .name = "pkg/api.py",
            .contents = "from pkg.algorithms import safe_sort\n\n\ndef combined(objs):\n" ++
                "    return sort_index(objs)\n\n\ndef sort_index(index):\n" ++
                "    return safe_sort(index)\n",
        },
        .{
            .name = "pkg/construction.py",
            .contents = "from pkg.api import (\n    combined,\n)\n\n\n" ++
                "def to_arrays(data):\n    return series_to_arrays(data)\n\n\n" ++
                "def series_to_arrays(data):\n    return combined(data)\n",
        },
    };

    try expect_cross_file_count(.go, &go_field_methods, 0, 1);
    try expect_cross_file_count(.go, &go_field_methods, 1, 1);
    try expect_cross_file_count(.zig, &zig_field_methods, 0, 1);
    try expect_cross_file_count(.zig, &zig_field_methods, 1, 1);
    try expect_cross_file_count(.python, &py_multiline, 1, 2);
    try expect_cross_file_count(.python, &py_multiline, 2, 2);
    try expect_cross_file_count(.python, &py_multiline, 3, 2);
}

test "TIGER-1709 python cross-file pass respects local shadowing and scoped imports" {
    const local_def = [_]TestFile{
        .{
            .name = "pa.py",
            .contents = "import pb\n\n\ndef check(n):\n    return pb.helper(n)\n",
        },
        .{
            .name = "pb.py",
            .contents = "from pa import check\n\n\ndef helper(n):\n    def check(m):\n" ++
                "        return m\n\n    return check(n)\n",
        },
    };

    const sibling_local_import = [_]TestFile{
        .{
            .name = "pa.py",
            .contents = "import pb\n\n\ndef check(n):\n    return pb.helper(n)\n",
        },
        .{
            .name = "pb.py",
            .contents = "def other():\n    from pa import check\n\n    return check\n\n\n" ++
                "def helper(n):\n    return n if n else other()\n",
        },
    };

    const local_assign = [_]TestFile{
        .{
            .name = "pc.py",
            .contents = "import pd\n\n\ndef check(n):\n    return pd.helper(n)\n",
        },
        .{
            .name = "pd.py",
            .contents = "import pc\n\n\ndef helper(n):\n    pc = None\n" ++
                "    return pc.check(n) if pc else n\n",
        },
    };

    const parameter_shadow = [_]TestFile{
        .{
            .name = "pc.py",
            .contents = "import pd\n\n\ndef check(n):\n    return pd.helper(None, n)\n",
        },
        .{
            .name = "pd.py",
            .contents = "import pc\n\n\ndef helper(pc, n):\n" ++
                "    return pc.check(n) if pc else n\n",
        },
    };

    try expect_cross_file_count(.python, &local_def, 0, 0);
    try expect_cross_file_count(.python, &local_def, 1, 0);
    try expect_cross_file_count(.python, &sibling_local_import, 0, 0);
    try expect_cross_file_count(.python, &sibling_local_import, 1, 0);
    try expect_cross_file_count(.python, &local_assign, 0, 0);
    try expect_cross_file_count(.python, &local_assign, 1, 0);
    try expect_cross_file_count(.python, &parameter_shadow, 0, 0);
    try expect_cross_file_count(.python, &parameter_shadow, 1, 0);
}

test "TIGER-1709 a name an expression or the module rebinds is not the import" {
    const Case = struct { count: u32, pb: []const u8 };

    inline for ([_]Case{
        .{ .count = 0, .pb = "def helper(n):\n    return (lambda check: check(n))(abs)\n" },
        .{
            .count = 0,
            .pb = "def helper(n):\n    run = lambda check: check(n)\n    return run(abs)\n",
        },
        .{ .count = 0, .pb = "def helper(n):\n    return [check(n) for check in (abs, int)][0]\n" },
        .{ .count = 0, .pb = "check = abs\n\n\ndef helper(n):\n    return check(n)\n" },
        .{ .count = 0, .pb = "run = check = abs\n\n\ndef helper(n):\n    return check(n)\n" },
        .{
            .count = 0,
            .pb = "def helper(n):\n    return check(n)\n\n\ndef check(n):\n    return n\n",
        },
        .{ .count = 1, .pb = "def helper(n):\n    return (lambda: check(n))()\n" },
        .{
            .count = 1,
            .pb = "def helper(n):\n    return max([n], key=lambda check: check), check(n)\n",
        },
        .{ .count = 1, .pb = "def helper(n):\n    return [check(n) for _ in range(1)][0]\n" },
        .{
            .count = 1,
            .pb = "check = wraps(check)\n\n\ndef helper(n):\n    return check(n)\n",
        },
        .{
            .count = 1,
            .pb = "if DEBUG:\n    check = abs\n\n\ndef helper(n):\n    return check(n)\n",
        },
    }) |case| {
        const files = [_]TestFile{
            .{
                .contents = "from pb import helper\n\n\ndef check(n):\n    return helper(n)\n",
                .name = "pa.py",
            },
            .{ .contents = "from pa import check\n\n" ++ case.pb, .name = "pb.py" },
        };

        errdefer std.debug.print("{s}\n", .{case.pb});

        try expect_cross_file_count(.python, &files, 0, case.count);
        try expect_cross_file_count(.python, &files, 1, case.count);
    }
}

test "a go struct on one line or with tags and nested types hands over its field types" {
    const one_line = [_]TestFile{
        .{
            .name = "a.go",
            .contents =
            \\package a
            \\
            \\type Node struct{ kid *Node "a;b"; other Step }
            \\
            \\func (n *Node) Walk() int { return n.other.Run(n) }
            ,
        },
        .{
            .name = "b.go",
            .contents =
            \\package a
            \\
            \\type Step struct{}
            \\
            \\func (s Step) Run(n *Node) int { return n.Walk() }
            ,
        },
    };

    const tagged = [_]TestFile{
        .{
            .name = "a.go",
            .contents =
            \\package a
            \\
            \\type Node struct {
            \\    name string // it's a comment with one quote "
            \\    other Step `json:"x;y"`
            \\    fn func() struct{ a int }
            \\    third, fourth Step
            \\}
            \\
            \\func (n *Node) Walk() int { return n.third.Run(n) }
            ,
        },
        .{
            .name = "b.go",
            .contents =
            \\package a
            \\
            \\type Step struct{}
            \\
            \\func (s Step) Run(n *Node) int { return n.Walk() }
            ,
        },
    };

    const nested_field = [_]TestFile{
        .{
            .name = "a.go",
            .contents =
            \\package a
            \\
            \\type Other struct{}
            \\
            \\func (o Other) Run(n *Node) int { return 1 }
            \\
            \\type Node struct {
            \\    inner struct { other Step }
            \\    other Other
            \\}
            \\
            \\func (n *Node) Walk() int { return n.other.Run(n) }
            ,
        },
        .{
            .name = "b.go",
            .contents =
            \\package a
            \\
            \\type Step struct{}
            \\
            \\func (s Step) Run(n *Node) int { return n.Walk() }
            ,
        },
    };

    try expect_cross_file_count(.go, &one_line, 0, 1);
    try expect_cross_file_count(.go, &one_line, 1, 1);
    try expect_cross_file_count(.go, &tagged, 0, 1);
    try expect_cross_file_count(.go, &tagged, 1, 1);
    try expect_cross_file_count(.go, &nested_field, 0, 0);
    try expect_cross_file_count(.go, &nested_field, 1, 0);
}

test "a python call of a nested def carries the calls that def makes" {
    const called = [_]TestFile{
        .{
            .name = "pa.py",
            .contents =
            \\def check(n):
            \\    return helper(n - 1) if n else 0
            \\
            \\
            \\from pb import helper
            ,
        },
        .{
            .name = "pb.py",
            .contents =
            \\from pa import check
            \\
            \\def helper(n):
            \\    def inner():
            \\        return check(n)
            \\
            \\    return inner()
            ,
        },
    };

    const uncalled = [_]TestFile{
        .{
            .name = "pa.py",
            .contents =
            \\def check(n):
            \\    return helper(n - 1) if n else 0
            \\
            \\
            \\from pb import helper
            ,
        },
        .{
            .name = "pb.py",
            .contents =
            \\from pa import check
            \\
            \\def helper(n):
            \\    def inner():
            \\        return check(n)
            \\
            \\    return n
            \\
            \\
            \\def other(n):
            \\    def inner():
            \\        return n
            \\
            \\    return inner()
            ,
        },
    };

    const rebound = [_]TestFile{
        .{
            .name = "pa.py",
            .contents =
            \\def check(n):
            \\    return helper(n - 1) if n else 0
            \\
            \\
            \\from pb import helper
            ,
        },
        .{
            .name = "pb.py",
            .contents =
            \\from pa import check
            \\
            \\
            \\def helper(n):
            \\    class Inner:
            \\        def inner(self):
            \\            return check(n)
            \\
            \\    inner = len
            \\    return inner("a")
            ,
        },
    };

    try expect_cross_file_count(.python, &called, 0, 1);
    try expect_cross_file_count(.python, &called, 1, 2);
    try expect_cross_file_count(.python, &uncalled, 0, 0);
    try expect_cross_file_count(.python, &uncalled, 1, 0);
    try expect_cross_file_count(.python, &rebound, 0, 0);
    try expect_cross_file_count(.python, &rebound, 1, 0);
}
