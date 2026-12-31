const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const javascript_asserts = @import("javascript_asserts.zig");
const support = @import("support.zig");
const Bindings = scylla.Front.Bindings;
const GoKind = scylla.go.Kind;
const JavascriptKind = scylla.javascript.Kind;
const Language = scylla.Language;
const OdinKind = scylla.odin.Kind;
const PythonKind = scylla.python.Kind;
const Token = scylla.Token;
const scan = scylla.scan;

const GoBinding = struct {
    kind: GoBindingKind,
    name: []const u8,
    scope_depth: u32,
};

const GoBindingKind = enum(u8) {
    assertions,
    other,
    suite_receiver,
};

const GoEmbedder = struct {
    owner: []const u8,
    source: []const u8,
};

const GoPackage = struct {
    kind: GoPackageKind,
    name: []const u8,
};

const GoPackageKind = enum(u8) {
    assert_package,
    other,
    require_package,
    suite_package,
};

const GoPendingParam = struct {
    kind: GoBindingKind,
    name: []const u8,
};

const GoStructScan = struct {
    cursor: u32,
    depth: u32,
    field_start: bool,
};

const GoSuiteEdge = struct {
    base: []const u8,
    child: []const u8,
};

const GoTestifyTable = struct {
    binding_count: u32 = 0,
    bindings: [go_bindings_max]GoBinding = undefined,
    brace_depth: u32 = 0,
    bracket_depth: u32 = 0,
    in_variable_group: bool = false,
    package_count: u32 = 0,
    packages: [go_packages_max]GoPackage = undefined,
    paren_depth: u32 = 0,
    pending_function: bool = false,
    pending_parameter_count: u32 = 0,
    pending_parameters: [go_pending_parameters_max]GoPendingParam = undefined,
    statement_start: bool = true,
    suite_edge_count: u32 = 0,
    suite_edges: [go_suite_edges_max]GoSuiteEdge = undefined,
    suite_type_count: u32 = 0,
    suite_types: [go_suite_types_max][]const u8 = undefined,

    fn collect_declarations(
        table: *GoTestifyTable,
        source: []const u8,
        tokens: []const Token,
    ) void {
        assert(source.len <= std.math.maxInt(u32));
        assert(tokens.len <= std.math.maxInt(u32));

        var depth: u32 = 0;

        for (0..tokens.len) |position| {
            const index: u32 = @intCast(position);
            const kind = tokens[index].exact_kind(GoKind) orelse continue;

            if (kind == .brace_open) {
                depth += 1;

                continue;
            }

            if (kind == .brace_close) {
                depth -|= 1;

                continue;
            }

            if (depth != 0) continue;

            if (kind == .import_keyword) table.collect_import(source, tokens, index);
            if (kind == .type_keyword) table.collect_type(source, tokens, index);
        }

        table.resolve_suite_edges();
    }

    fn collect_import(
        table: *GoTestifyTable,
        source: []const u8,
        tokens: []const Token,
        start: u32,
    ) void {
        assert(start < tokens.len);
        assert(tokens[start].exact_kind(GoKind) == .import_keyword);
        assert(tokens[start].end() <= source.len);

        const next = go_next_significant(tokens, start + 1, false);
        if (next >= tokens.len) return;

        if (tokens[next].exact_kind(GoKind) != .paren_open) {
            _ = table.collect_import_specification(source, tokens, next);

            return;
        }

        var cursor = next + 1;

        for (0..tokens.len - next) |_| {
            cursor = go_next_significant(tokens, cursor, true);
            if (cursor >= tokens.len) break;

            const kind = tokens[cursor].exact_kind(GoKind) orelse break;
            if (kind == .paren_close) break;

            if (kind == .semicolon) {
                cursor += 1;

                continue;
            }

            const after = table.collect_import_specification(source, tokens, cursor);
            if (after <= cursor) {
                cursor += 1;
            } else {
                cursor = after;
            }
        }
    }

    fn collect_import_specification(
        table: *GoTestifyTable,
        source: []const u8,
        tokens: []const Token,
        start: u32,
    ) u32 {
        assert(start < tokens.len);
        assert(table.package_count <= go_packages_max);
        assert(tokens[start].end() <= source.len);

        var alias: ?[]const u8 = null;
        var cursor = start;
        const kind_first = tokens[cursor].exact_kind(GoKind) orelse return start + 1;
        const renames = kind_first == .identifier or kind_first == .dot;

        if (renames) {
            alias = token_text(source, tokens[cursor]);
            cursor = go_next_significant(tokens, cursor + 1, false);
        }

        if (cursor >= tokens.len) return cursor;
        if (tokens[cursor].exact_kind(GoKind) != .string_literal) return cursor;

        const path = go_unquote(token_text(source, tokens[cursor]));
        const default_name = go_import_default_name(path);
        const name = alias orelse default_name;

        if (name.len > 0) {
            const binds = !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "_");

            if (binds) {
                const kind = go_import_package_kind(path);
                const renamed_away = alias != null and !std.mem.eql(u8, name, default_name);
                const recorded = kind != .other or (renamed_away and go_is_default_package(name));

                if (recorded) {
                    table.record_package(name, kind);
                }
            }
        }

        assert(cursor >= start);

        return cursor + 1;
    }

    fn collect_type(
        table: *GoTestifyTable,
        source: []const u8,
        tokens: []const Token,
        start: u32,
    ) void {
        assert(start < tokens.len);
        assert(tokens[start].exact_kind(GoKind) == .type_keyword);
        assert(tokens[start].end() <= source.len);

        const next = go_next_significant(tokens, start + 1, false);
        if (next >= tokens.len) return;

        if (tokens[next].exact_kind(GoKind) != .paren_open) {
            _ = table.collect_type_specification(source, tokens, next);

            return;
        }

        var cursor = next + 1;

        for (0..tokens.len - next) |_| {
            cursor = go_next_significant(tokens, cursor, true);
            if (cursor >= tokens.len) break;

            const kind = tokens[cursor].exact_kind(GoKind) orelse break;
            if (kind == .paren_close) break;

            if (kind == .semicolon) {
                cursor += 1;

                continue;
            }

            const after = table.collect_type_specification(source, tokens, cursor);
            if (after <= cursor) {
                cursor += 1;
            } else {
                cursor = after;
            }
        }
    }

    fn collect_type_specification(
        table: *GoTestifyTable,
        source: []const u8,
        tokens: []const Token,
        start: u32,
    ) u32 {
        assert(start < tokens.len);
        assert(table.suite_type_count <= go_suite_types_max);
        assert(tokens[start].end() <= source.len);

        if (tokens[start].exact_kind(GoKind) != .identifier) return start + 1;

        const name = token_text(source, tokens[start]);
        var cursor = go_next_significant(tokens, start + 1, false);

        const has_type_parameters = cursor < tokens.len and
            tokens[cursor].exact_kind(GoKind) == .bracket_open;

        if (has_type_parameters) {
            cursor = go_skip_group(tokens, cursor, &.{
                .close = .bracket_close,
                .open = .bracket_open,
            });

            cursor = go_next_significant(tokens, cursor, false);
        }

        if (cursor < tokens.len) {
            if (tokens[cursor].exact_kind(GoKind) == .equal) {
                cursor = go_next_significant(tokens, cursor + 1, false);
            }
        }

        if (cursor >= tokens.len) return cursor;

        assert(cursor > start);

        const kind = tokens[cursor].exact_kind(GoKind) orelse return cursor + 1;

        if (kind == .struct_keyword) {
            return table.collect_struct_embeds(
                tokens,
                &.{ .owner = name, .source = source },
                cursor + 1,
            );
        }

        if (kind == .star) return table.collect_embedded_type(
            tokens,
            &.{ .owner = name, .source = source },
            cursor,
        );

        if (kind == .identifier) return table.collect_embedded_type(
            tokens,
            &.{ .owner = name, .source = source },
            cursor,
        );

        return go_skip_to_specification_end(tokens, cursor);
    }

    fn collect_struct_embeds(
        table: *GoTestifyTable,
        tokens: []const Token,
        options: *const GoEmbedder,
        start: u32,
    ) u32 {
        assert(options.owner.len > 0);
        assert(start <= tokens.len);
        if (start < tokens.len) assert(tokens[start].end() <= options.source.len);

        const open = go_next_significant(tokens, start, false);
        if (open >= tokens.len) return open;
        if (tokens[open].exact_kind(GoKind) != .brace_open) return open;

        var state: GoStructScan = .{ .cursor = open + 1, .depth = 1, .field_start = true };

        for (0..tokens.len - open) |_| {
            if (state.cursor >= tokens.len) break;

            if (!table.step_struct_embed(tokens, options, &state)) break;
        }

        return state.cursor;
    }

    fn step_struct_embed(
        table: *GoTestifyTable,
        tokens: []const Token,
        options: *const GoEmbedder,
        state: *GoStructScan,
    ) bool {
        assert(state.cursor < tokens.len);
        assert(state.depth > 0);
        assert(options.owner.len > 0);
        assert(tokens[state.cursor].end() <= options.source.len);

        const kind = tokens[state.cursor].exact_kind(GoKind) orelse return false;

        switch (kind) {
            .comment => {
                state.cursor += 1;

                return true;
            },
            .brace_open => {
                state.depth += 1;
                state.field_start = false;
                state.cursor += 1;

                return true;
            },
            .brace_close => {
                state.depth -= 1;
                state.field_start = false;
                state.cursor += 1;

                return state.depth > 0;
            },
            else => {},
        }

        if (state.depth != 1) {
            state.cursor += 1;

            return true;
        }

        const ends_statement = kind == .newline or kind == .semicolon;

        if (ends_statement) {
            state.field_start = true;
            state.cursor += 1;

            return true;
        }

        if (state.field_start) {
            state.field_start = false;

            const names_a_type = kind == .star or kind == .identifier;

            if (names_a_type) {
                const after = table.collect_embedded_type(tokens, options, state.cursor);

                state.cursor = @max(after, state.cursor + 1);

                return true;
            }
        }

        state.cursor += 1;

        return true;
    }

    fn collect_embedded_type(
        table: *GoTestifyTable,
        tokens: []const Token,
        options: *const GoEmbedder,
        start: u32,
    ) u32 {
        assert(options.owner.len > 0);
        assert(start < tokens.len);
        assert(tokens[start].end() <= options.source.len);

        var cursor = start;

        if (tokens[cursor].exact_kind(GoKind) == .star) {
            cursor = go_next_significant(tokens, cursor + 1, false);
            if (cursor >= tokens.len) return start;
        }

        if (tokens[cursor].exact_kind(GoKind) != .identifier) return start;

        const first = token_text(options.source, tokens[cursor]);
        var after = go_next_significant(tokens, cursor + 1, false);
        var qualifier: ?[]const u8 = null;
        var target = first;

        if (after < tokens.len) {
            if (tokens[after].exact_kind(GoKind) == .dot) {
                const member = go_next_significant(tokens, after + 1, false);
                if (member >= tokens.len) return start;
                if (tokens[member].exact_kind(GoKind) != .identifier) return start;

                qualifier = first;
                target = token_text(options.source, tokens[member]);
                after = go_next_significant(tokens, member + 1, false);
            }
        }

        if (after < tokens.len) {
            if (tokens[after].exact_kind(GoKind) == .bracket_open) {
                after = go_skip_group(tokens, after, &.{
                    .close = .bracket_close,
                    .open = .bracket_open,
                });

                after = go_next_significant(tokens, after, false);
            }
        }

        if (!go_ends_embedded_field(tokens, after)) return start;

        if (qualifier) |package| {
            if (std.mem.eql(u8, target, "Suite")) {
                if (table.package_kind(package) == .suite_package) {
                    table.add_suite_type(options.owner);
                }
            }
        } else {
            table.add_suite_edge(&.{ .base = target, .child = options.owner });
        }

        return after;
    }

    fn resolve_suite_edges(table: *GoTestifyTable) void {
        assert(table.suite_edge_count <= go_suite_edges_max);
        assert(table.suite_type_count <= go_suite_types_max);

        for (0..go_suite_passes_max) |_| {
            const before = table.suite_type_count;

            for (table.suite_edges[0..table.suite_edge_count]) |edge| {
                if (table.is_suite_type(edge.base)) table.add_suite_type(edge.child);
            }

            if (table.suite_type_count == before) break;
        }
    }

    fn record_package(table: *GoTestifyTable, name: []const u8, kind: GoPackageKind) void {
        assert(name.len > 0);
        assert(table.package_count <= go_packages_max);

        for (table.packages[0..table.package_count]) |*entry| {
            if (!std.mem.eql(u8, entry.name, name)) continue;

            entry.kind = kind;

            return;
        }

        if (table.package_count == go_packages_max) return;

        table.packages[table.package_count] = .{ .kind = kind, .name = name };
        table.package_count += 1;
    }

    fn package_kind(table: *const GoTestifyTable, name: []const u8) GoPackageKind {
        assert(name.len > 0);
        assert(table.package_count <= go_packages_max);

        for (table.packages[0..table.package_count]) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.kind;
        }

        if (std.mem.eql(u8, name, "assert")) return .assert_package;
        if (std.mem.eql(u8, name, "require")) return .require_package;
        if (std.mem.eql(u8, name, "suite")) return .suite_package;
        return .other;
    }

    fn add_suite_type(table: *GoTestifyTable, name: []const u8) void {
        assert(name.len > 0);
        assert(table.suite_type_count <= go_suite_types_max);

        if (table.is_suite_type(name)) return;
        if (table.suite_type_count == go_suite_types_max) return;

        table.suite_types[table.suite_type_count] = name;
        table.suite_type_count += 1;
    }

    fn add_suite_edge(
        table: *GoTestifyTable,
        options: *const struct { base: []const u8, child: []const u8 },
    ) void {
        assert(options.child.len > 0);
        assert(options.base.len > 0);
        assert(table.suite_edge_count <= go_suite_edges_max);

        if (std.mem.eql(u8, options.child, options.base)) return;
        if (table.suite_edge_count == go_suite_edges_max) return;

        table.suite_edges[table.suite_edge_count] = .{
            .base = options.base,
            .child = options.child,
        };

        table.suite_edge_count += 1;
    }

    fn is_suite_type(table: *const GoTestifyTable, name: []const u8) bool {
        assert(name.len > 0);
        assert(table.suite_type_count <= go_suite_types_max);

        for (table.suite_types[0..table.suite_type_count]) |held| {
            if (std.mem.eql(u8, held, name)) return true;
        }

        return false;
    }

    fn is_tracked(table: *const GoTestifyTable, name: []const u8) bool {
        assert(name.len > 0);
        assert(table.binding_count <= go_bindings_max);

        if (table.lookup(name) != null) return true;
        return table.package_kind(name) != .other;
    }

    fn lookup(table: *const GoTestifyTable, name: []const u8) ?GoBindingKind {
        assert(name.len > 0);
        assert(table.binding_count <= go_bindings_max);

        var cursor = table.binding_count;

        for (0..table.binding_count) |_| {
            cursor -= 1;

            if (std.mem.eql(u8, table.bindings[cursor].name, name)) {
                return table.bindings[cursor].kind;
            }
        }

        return null;
    }

    fn record_binding(table: *GoTestifyTable, name: []const u8, kind: GoBindingKind) void {
        assert(name.len > 0);
        assert(table.binding_count <= go_bindings_max);

        var cursor = table.binding_count;

        for (0..table.binding_count) |_| {
            cursor -= 1;

            const entry = &table.bindings[cursor];
            if (entry.scope_depth < table.brace_depth) break;
            if (!std.mem.eql(u8, entry.name, name)) continue;

            entry.kind = kind;

            return;
        }

        if (table.binding_count == go_bindings_max) return;

        table.bindings[table.binding_count] = .{
            .kind = kind,
            .name = name,
            .scope_depth = table.brace_depth,
        };

        table.binding_count += 1;
    }

    fn push_pending_parameter(table: *GoTestifyTable, name: []const u8, kind: GoBindingKind) void {
        assert(name.len > 0);
        assert(table.pending_parameter_count <= go_pending_parameters_max);

        if (kind == .other) {
            if (!table.is_tracked(name)) return;
        }

        if (table.pending_parameter_count == go_pending_parameters_max) return;

        table.pending_parameters[table.pending_parameter_count] = .{ .kind = kind, .name = name };
        table.pending_parameter_count += 1;
    }

    fn pop_bindings(table: *GoTestifyTable) void {
        assert(table.binding_count <= go_bindings_max);

        for (0..go_bindings_max) |_| {
            if (table.binding_count == 0) break;
            if (table.bindings[table.binding_count - 1].scope_depth < table.brace_depth) break;

            table.binding_count -= 1;
        }
    }

    fn advance(table: *GoTestifyTable, source: []const u8, tokens: []Token, index: u32) void {
        assert(index < tokens.len);
        assert(table.binding_count <= go_bindings_max);
        assert(tokens[index].end() <= source.len);

        const kind = tokens[index].exact_kind(GoKind) orelse return;

        if (table.advance_structure(kind)) return;

        if (kind == .func_keyword) {
            table.handle_function(source, tokens, index);
            table.statement_start = false;

            return;
        }

        const starts = table.statement_start;

        table.statement_start = switch (kind) {
            .case_keyword, .for_keyword, .if_keyword, .switch_keyword => true,
            else => false,
        };

        if (starts) {
            if (kind == .var_keyword) {
                table.handle_variable(source, tokens, index);

                return;
            }

            if (kind == .identifier) {
                const grouped_variable = table.in_variable_group and table.paren_depth == 1;

                if (grouped_variable) {
                    table.handle_variable_specification(source, tokens, index);
                } else {
                    table.handle_assignment(source, tokens, index);
                }
            }
        }

        if (kind == .identifier) table.classify_call(source, tokens, index);
    }

    fn advance_structure(table: *GoTestifyTable, kind: GoKind) bool {
        assert(table.binding_count <= go_bindings_max);
        assert(table.pending_parameter_count <= go_pending_parameters_max);

        switch (kind) {
            .comment => return true,
            .brace_open => {
                table.brace_depth += 1;
                table.statement_start = true;

                const opens_function = table.pending_function and
                    table.paren_depth == 0 and
                    table.bracket_depth == 0;

                if (opens_function) {
                    for (table.pending_parameters[0..table.pending_parameter_count]) |parameter| {
                        table.record_binding(parameter.name, parameter.kind);
                    }

                    table.pending_parameter_count = 0;
                    table.pending_function = false;
                }

                return true;
            },
            .brace_close => {
                table.pop_bindings();
                table.brace_depth -|= 1;
                table.statement_start = false;

                return true;
            },
            .paren_open => {
                table.paren_depth += 1;
                table.statement_start = table.in_variable_group and table.paren_depth == 1;

                return true;
            },
            .paren_close => {
                table.paren_depth -|= 1;
                table.statement_start = false;

                if (table.paren_depth == 0) table.in_variable_group = false;

                return true;
            },
            .bracket_open => {
                table.bracket_depth += 1;
                table.statement_start = false;

                return true;
            },
            .bracket_close => {
                table.bracket_depth -|= 1;
                table.statement_start = false;

                return true;
            },
            .colon, .newline, .semicolon => {
                const grouped_variable = table.in_variable_group and table.paren_depth == 1;
                const at_top = table.paren_depth == 0 and table.bracket_depth == 0;

                if (at_top) table.statement_start = true;
                if (grouped_variable) table.statement_start = true;

                return true;
            },
            else => return false,
        }
    }

    fn handle_function(
        table: *GoTestifyTable,
        source: []const u8,
        tokens: []const Token,
        start: u32,
    ) void {
        assert(start < tokens.len);
        assert(tokens[start].exact_kind(GoKind) == .func_keyword);
        assert(tokens[start].end() <= source.len);

        table.pending_parameter_count = 0;
        table.pending_function = true;

        var cursor = go_next_significant(tokens, start + 1, false);
        if (cursor >= tokens.len) return;

        if (tokens[cursor].exact_kind(GoKind) == .paren_open) {
            const close = go_skip_group(tokens, cursor, &.{
                .close = .paren_close,
                .open = .paren_open,
            });

            const after = go_next_significant(tokens, close, false);

            const names_a_method = after < tokens.len and
                tokens[after].exact_kind(GoKind) == .identifier;

            table.collect_parameter_list(source, tokens, .{
                .end = close -| 1,
                .start = cursor + 1,
            });

            if (!names_a_method) return;

            cursor = after;
        }

        if (tokens[cursor].exact_kind(GoKind) == .identifier) {
            cursor = go_next_significant(tokens, cursor + 1, false);
        }

        const has_type_parameters = cursor < tokens.len and
            tokens[cursor].exact_kind(GoKind) == .bracket_open;

        if (has_type_parameters) {
            cursor = go_skip_group(tokens, cursor, &.{
                .close = .bracket_close,
                .open = .bracket_open,
            });

            cursor = go_next_significant(tokens, cursor, false);
        }

        const has_parameters = cursor < tokens.len and
            tokens[cursor].exact_kind(GoKind) == .paren_open;

        if (has_parameters) {
            const close = go_skip_group(tokens, cursor, &.{
                .close = .paren_close,
                .open = .paren_open,
            });

            table.collect_parameter_list(source, tokens, .{
                .end = close -| 1,
                .start = cursor + 1,
            });
        }
    }

    fn collect_parameter_list(
        table: *GoTestifyTable,
        source: []const u8,
        tokens: []const Token,
        bounds: struct { end: u32, start: u32 },
    ) void {
        assert(bounds.start <= tokens.len);
        assert(bounds.end <= tokens.len);
        if (bounds.start < tokens.len) assert(tokens[bounds.start].end() <= source.len);

        if (bounds.start >= bounds.end) return;

        var names: [go_pending_parameters_max][]const u8 = undefined;
        var name_count: u32 = 0;
        var cursor = bounds.start;

        for (0..bounds.end - bounds.start + 1) |_| {
            cursor = go_next_significant(tokens, cursor, true);
            if (cursor >= bounds.end) break;

            const part_end = go_parameter_part_end(tokens, .{ .end = bounds.end, .start = cursor });
            const comma_part = part_end < bounds.end and
                tokens[part_end].exact_kind(GoKind) == .comma;

            if (tokens[cursor].exact_kind(GoKind) == .identifier) {
                const after_name = go_next_significant(tokens, cursor + 1, false);

                if (after_name >= part_end) {
                    if (name_count < go_pending_parameters_max) {
                        names[name_count] = token_text(source, tokens[cursor]);
                        name_count += 1;
                    }

                    cursor = if (comma_part) part_end + 1 else part_end;

                    continue;
                }

                const kind = table.type_binding_kind(source, tokens, .{
                    .end = part_end,
                    .start = after_name,
                });

                for (names[0..name_count]) |held| table.push_pending_parameter(held, kind);

                table.push_pending_parameter(token_text(source, tokens[cursor]), kind);
                name_count = 0;
            } else {
                name_count = 0;
            }

            cursor = if (comma_part) part_end + 1 else part_end;
        }
    }

    fn type_binding_kind(
        table: *const GoTestifyTable,
        source: []const u8,
        tokens: []const Token,
        bounds: struct { end: u32, start: u32 },
    ) GoBindingKind {
        assert(bounds.start <= bounds.end);
        assert(bounds.end <= tokens.len);
        if (bounds.start < tokens.len) assert(tokens[bounds.start].end() <= source.len);

        var cursor = go_next_significant(tokens, bounds.start, false);
        if (cursor >= bounds.end) return .other;

        if (tokens[cursor].exact_kind(GoKind) == .star) {
            cursor = go_next_significant(tokens, cursor + 1, false);
            if (cursor >= bounds.end) return .other;
        }

        if (tokens[cursor].exact_kind(GoKind) != .identifier) return .other;

        const first = token_text(source, tokens[cursor]);
        const after = go_next_significant(tokens, cursor + 1, false);

        if (after < bounds.end) {
            if (tokens[after].exact_kind(GoKind) == .dot) {
                const member = go_next_significant(tokens, after + 1, false);
                if (member >= bounds.end) return .other;
                if (tokens[member].exact_kind(GoKind) != .identifier) return .other;

                const member_text = token_text(source, tokens[member]);

                if (std.mem.eql(u8, member_text, "Assertions")) {
                    const package = table.package_kind(first);
                    if (package == .assert_package) return .assertions;
                    if (package == .require_package) return .assertions;
                }

                if (std.mem.eql(u8, member_text, "Suite")) {
                    if (table.package_kind(first) == .suite_package) return .suite_receiver;
                }

                return .other;
            }
        }

        if (table.is_suite_type(first)) return .suite_receiver;
        return .other;
    }

    fn handle_variable(
        table: *GoTestifyTable,
        source: []const u8,
        tokens: []const Token,
        start: u32,
    ) void {
        assert(start < tokens.len);
        assert(tokens[start].exact_kind(GoKind) == .var_keyword);
        assert(tokens[start].end() <= source.len);

        const next = go_next_significant(tokens, start + 1, false);
        if (next >= tokens.len) return;

        if (tokens[next].exact_kind(GoKind) == .paren_open) {
            table.in_variable_group = true;

            return;
        }

        if (tokens[next].exact_kind(GoKind) == .identifier) {
            table.handle_variable_specification(source, tokens, next);
        }
    }

    fn handle_variable_specification(
        table: *GoTestifyTable,
        source: []const u8,
        tokens: []const Token,
        start: u32,
    ) void {
        assert(start < tokens.len);
        assert(tokens[start].exact_kind(GoKind) == .identifier);
        assert(tokens[start].end() <= source.len);

        const name = token_text(source, tokens[start]);
        const next = go_next_significant(tokens, start + 1, false);
        if (next >= tokens.len) return;

        const kind = tokens[next].exact_kind(GoKind) orelse return;

        if (kind == .equal) {
            const rhs = go_next_significant(tokens, next + 1, false);
            const bound = table.rhs_binding_kind(source, tokens, rhs);
            const recorded = bound != .other or table.is_tracked(name);
            if (recorded) table.record_binding(name, bound);

            return;
        }

        if (kind == .comma) return;

        const end = go_specification_type_end(tokens, next);
        const type_kind = table.type_binding_kind(source, tokens, .{ .end = end, .start = next });

        if (type_kind != .other) {
            table.record_binding(name, type_kind);

            return;
        }

        if (end < tokens.len) {
            if (tokens[end].exact_kind(GoKind) == .equal) {
                const rhs = go_next_significant(tokens, end + 1, false);
                const bound = table.rhs_binding_kind(source, tokens, rhs);
                const recorded = bound != .other or table.is_tracked(name);
                if (recorded) table.record_binding(name, bound);

                return;
            }
        }

        if (table.is_tracked(name)) table.record_binding(name, .other);
    }

    fn handle_assignment(
        table: *GoTestifyTable,
        source: []const u8,
        tokens: []const Token,
        start: u32,
    ) void {
        assert(start < tokens.len);
        assert(tokens[start].exact_kind(GoKind) == .identifier);
        assert(tokens[start].end() <= source.len);

        const name = token_text(source, tokens[start]);
        const next = go_next_significant(tokens, start + 1, false);
        if (next >= tokens.len) return;

        const kind = tokens[next].exact_kind(GoKind) orelse return;

        if (kind != .colon_equal) {
            if (kind != .equal) return;
        }

        const rhs = go_next_significant(tokens, next + 1, false);
        const bound = table.rhs_binding_kind(source, tokens, rhs);
        const recorded = bound != .other or table.is_tracked(name);
        if (recorded) table.record_binding(name, bound);
    }

    fn rhs_binding_kind(
        table: *const GoTestifyTable,
        source: []const u8,
        tokens: []const Token,
        start: u32,
    ) GoBindingKind {
        assert(start <= tokens.len);
        assert(table.binding_count <= go_bindings_max);
        if (start < tokens.len) assert(tokens[start].end() <= source.len);

        if (start >= tokens.len) return .other;
        if (tokens[start].exact_kind(GoKind) != .identifier) return .other;

        const first = token_text(source, tokens[start]);
        const after = go_next_significant(tokens, start + 1, false);

        if (go_ends_expression(tokens, after)) {
            return table.lookup(first) orelse .other;
        }

        if (after >= tokens.len) return .other;
        if (tokens[after].exact_kind(GoKind) != .dot) return .other;

        const member = go_next_significant(tokens, after + 1, false);
        if (member >= tokens.len) return .other;
        if (tokens[member].exact_kind(GoKind) != .identifier) return .other;

        const open = go_next_significant(tokens, member + 1, false);
        if (open >= tokens.len) return .other;
        if (tokens[open].exact_kind(GoKind) != .paren_open) return .other;

        const close = go_skip_group(tokens, open, &.{ .close = .paren_close, .open = .paren_open });
        const tail = go_next_significant(tokens, close, false);
        if (!go_ends_expression(tokens, tail)) return .other;

        const method = token_text(source, tokens[member]);

        if (std.mem.eql(u8, method, "New")) {
            const package = table.package_kind(first);
            if (package == .assert_package) return .assertions;
            if (package == .require_package) return .assertions;
        }

        const builds_a_checker = std.mem.eql(u8, method, "Assert") or
            std.mem.eql(u8, method, "Require");

        if (builds_a_checker) {
            if (table.lookup(first) == .suite_receiver) return .assertions;
        }

        return .other;
    }

    fn classify_call(
        table: *const GoTestifyTable,
        source: []const u8,
        tokens: []Token,
        index: u32,
    ) void {
        assert(index < tokens.len);
        assert(tokens[index].exact_kind(GoKind) == .identifier);
        assert(tokens[index].end() <= source.len);

        const text = token_text(source, tokens[index]);
        if (text.len == 0) return;
        if (!std.ascii.isUpper(text[0])) return;

        const next = go_next_significant(tokens, index + 1, false);
        if (next >= tokens.len) return;
        if (tokens[next].exact_kind(GoKind) != .paren_open) return;

        const dot = go_previous_significant(tokens, index) orelse return;
        if (tokens[dot].exact_kind(GoKind) != .dot) return;

        const owner = go_previous_significant(tokens, dot) orelse return;
        const owner_kind = tokens[owner].exact_kind(GoKind) orelse return;

        if (owner_kind == .identifier) {
            table.classify_direct_call(source, tokens, &.{
                .index = index,
                .owner = owner,
                .text = text,
            });

            return;
        }

        if (owner_kind == .paren_close) {
            if (table.chained_is_assertions(source, tokens, owner)) {
                if (!scan.word_in(&go_non_assert_methods, text)) {
                    tokens[index].kind = .{ .keyword = .assert };
                }
            }
        }
    }

    fn classify_direct_call(
        table: *const GoTestifyTable,
        source: []const u8,
        tokens: []Token,
        call: *const struct { index: u32, owner: u32, text: []const u8 },
    ) void {
        assert(call.owner < call.index);
        assert(call.index < tokens.len);
        assert(tokens[call.index].end() <= source.len);

        if (go_previous_significant(tokens, call.owner)) |before| {
            if (tokens[before].exact_kind(GoKind) == .dot) return;
        }

        const owner_name = token_text(source, tokens[call.owner]);

        if (table.lookup(owner_name)) |bound| {
            if (tokens[call.owner].kind.eql(.{ .keyword = .assert })) {
                tokens[call.owner].kind = .identifier;
            }

            switch (bound) {
                .assertions => if (!scan.word_in(&go_non_assert_methods, call.text)) {
                    tokens[call.index].kind = .{ .keyword = .assert };
                },
                .suite_receiver => if (go_is_testify_method(call.text)) {
                    tokens[call.index].kind = .{ .keyword = .assert };
                },
                .other => {},
            }

            return;
        }

        const package = table.package_kind(owner_name);
        const testifies = package == .assert_package or package == .require_package;

        if (testifies) {
            if (!scan.word_in(&go_non_assert_methods, call.text)) {
                tokens[call.owner].kind = .{ .keyword = .assert };
            }
        } else if (go_is_default_package(owner_name)) {
            if (tokens[call.owner].kind.eql(.{ .keyword = .assert })) {
                tokens[call.owner].kind = .identifier;
            }
        } else {}
    }

    fn chained_is_assertions(
        table: *const GoTestifyTable,
        source: []const u8,
        tokens: []const Token,
        close: u32,
    ) bool {
        assert(close < tokens.len);
        assert(tokens[close].exact_kind(GoKind) == .paren_close);
        assert(tokens[close].end() <= source.len);

        const open = go_matching_paren_open(tokens, close) orelse return false;
        const method_index = go_previous_significant(tokens, open) orelse return false;
        if (tokens[method_index].exact_kind(GoKind) != .identifier) return false;

        const dot = go_previous_significant(tokens, method_index) orelse return false;
        if (tokens[dot].exact_kind(GoKind) != .dot) return false;

        const receive_index = go_previous_significant(tokens, dot) orelse return false;
        if (tokens[receive_index].exact_kind(GoKind) != .identifier) return false;

        if (go_previous_significant(tokens, receive_index)) |before| {
            if (tokens[before].exact_kind(GoKind) == .dot) return false;
        }

        const method = token_text(source, tokens[method_index]);
        const receive = token_text(source, tokens[receive_index]);

        if (std.mem.eql(u8, method, "New")) {
            const package = table.package_kind(receive);
            return package == .assert_package or package == .require_package;
        }

        if (std.mem.eql(u8, method, "Assert")) return table.lookup(receive) == .suite_receiver;
        if (std.mem.eql(u8, method, "Require")) return table.lookup(receive) == .suite_receiver;

        return false;
    }
};

const PythonScopeFrame = struct {
    indent_depth: u32,
    one_line: bool,
};

const PythonTypingBinding = struct {
    kind: PythonTypingKind,
    name: []const u8,
    scope_depth: u32,
};

const PythonTypingKind = enum(u8) {
    other,
    typing_assert_type,
    typing_module,
};

const PythonTypingTable = struct {
    bindings: [python_typing_bindings_max]PythonTypingBinding = undefined,
    count: u32 = 0,
    frame_count: u32 = 0,
    frames: [python_scope_depth_max]PythonScopeFrame = undefined,
    group_depth: u32 = 0,
    indent_depth: u32 = 0,
    pending_parameter_count: u32 = 0,
    pending_parameters: [python_pending_parameters_max][]const u8 = undefined,
    pending_scope: bool = false,
    statement_start: bool = true,

    fn collect_module(table: *PythonTypingTable, source: []const u8, tokens: []const Token) void {
        assert(source.len <= std.math.maxInt(u32));
        assert(tokens.len <= std.math.maxInt(u32));

        for (0..tokens.len) |position| {
            table.advance(source, tokens, @intCast(position), true);
        }

        table.frame_count = 0;
        table.group_depth = 0;
        table.indent_depth = 0;
        table.pending_parameter_count = 0;
        table.pending_scope = false;
        table.statement_start = true;
        table.pop_bindings();
    }

    fn advance(
        table: *PythonTypingTable,
        source: []const u8,
        tokens: []const Token,
        index: u32,
        module_only: bool,
    ) void {
        assert(source.len <= std.math.maxInt(u32));
        assert(index < tokens.len);
        assert(table.count <= python_typing_bindings_max);

        const kind = tokens[index].exact_kind(PythonKind) orelse return;
        const should_record = if (module_only) table.frame_count == 0 else table.frame_count > 0;

        if (table.advance_structure(tokens, index, kind)) return;

        switch (kind) {
            .def_keyword, .class_keyword => {
                table.handle_def_or_class(&.{
                    .is_def = kind == .def_keyword,
                    .should_record = should_record,
                    .source = source,
                    .start = index,
                    .tokens = tokens,
                });

                table.statement_start = false;

                return;
            },
            else => {},
        }

        const starts = table.statement_start;

        table.statement_start = false;

        if (!starts) return;
        if (!should_record) return;

        switch (kind) {
            .from_keyword => table.handle_from_import(source, tokens, index),
            .import_keyword => table.handle_import(source, tokens, index),
            .identifier => table.handle_assignment(source, tokens, index),
            else => {},
        }
    }

    fn advance_structure(
        table: *PythonTypingTable,
        tokens: []const Token,
        index: u32,
        kind: PythonKind,
    ) bool {
        assert(index < tokens.len);
        assert(table.frame_count <= python_scope_depth_max);

        switch (kind) {
            .async_keyword, .comment => return true,
            .indent => {
                table.indent_depth += 1;

                if (table.pending_scope) table.push_scope(false);

                table.statement_start = true;

                return true;
            },
            .dedent => {
                table.indent_depth -|= 1;
                table.pop_dedented();
                table.statement_start = true;

                return true;
            },
            .paren_open, .bracket_open, .brace_open => {
                table.group_depth += 1;
                table.statement_start = false;

                return true;
            },
            .paren_close, .bracket_close, .brace_close => {
                table.group_depth -|= 1;
                table.statement_start = false;

                return true;
            },
            .newline => {
                if (table.group_depth == 0) {
                    table.pop_one_line();
                    table.statement_start = true;
                }

                return true;
            },
            .semicolon => {
                if (table.group_depth == 0) table.statement_start = true;

                return true;
            },
            .colon => {
                if (table.group_depth == 0) {
                    if (table.pending_scope) {
                        if (!next_is_newline(tokens, index + 1)) table.push_scope(true);
                    }

                    table.statement_start = true;
                }

                return true;
            },
            else => return false,
        }
    }

    fn push_scope(table: *PythonTypingTable, one_line: bool) void {
        assert(table.frame_count <= python_scope_depth_max);
        assert(table.pending_parameter_count <= python_pending_parameters_max);

        table.pending_scope = false;

        if (table.frame_count < python_scope_depth_max) {
            table.frames[table.frame_count] = .{
                .indent_depth = table.indent_depth,
                .one_line = one_line,
            };

            table.frame_count += 1;
        }

        for (table.pending_parameters[0..table.pending_parameter_count]) |parameter| {
            table.record(parameter, .other);
        }

        table.pending_parameter_count = 0;
    }

    fn pop_dedented(table: *PythonTypingTable) void {
        assert(table.frame_count <= python_scope_depth_max);
        assert(table.count <= python_typing_bindings_max);

        for (0..python_scope_depth_max) |_| {
            if (table.frame_count == 0) break;
            if (table.frames[table.frame_count - 1].indent_depth <= table.indent_depth) break;

            table.frame_count -= 1;
        }

        table.pop_bindings();
    }

    fn pop_one_line(table: *PythonTypingTable) void {
        assert(table.frame_count <= python_scope_depth_max);
        assert(table.count <= python_typing_bindings_max);

        for (0..python_scope_depth_max) |_| {
            if (table.frame_count == 0) break;
            if (!table.frames[table.frame_count - 1].one_line) break;

            table.frame_count -= 1;
        }

        table.pop_bindings();
    }

    fn pop_bindings(table: *PythonTypingTable) void {
        assert(table.count <= python_typing_bindings_max);
        assert(table.frame_count <= python_scope_depth_max);

        for (0..python_typing_bindings_max) |_| {
            if (table.count == 0) break;
            if (table.bindings[table.count - 1].scope_depth <= table.frame_count) break;

            table.count -= 1;
        }
    }

    fn is_tracked(table: *const PythonTypingTable, name: []const u8) bool {
        assert(name.len > 0);
        assert(table.count <= python_typing_bindings_max);

        if (std.mem.startsWith(u8, name, "assert_")) return true;
        if (scan.word_in(&python_typing_modules, name)) return true;
        return table.lookup(name) != null;
    }

    fn lookup(table: *const PythonTypingTable, name: []const u8) ?PythonTypingKind {
        assert(name.len > 0);
        assert(table.count <= python_typing_bindings_max);

        var cursor = table.count;

        for (0..table.count) |_| {
            cursor -= 1;

            if (std.mem.eql(u8, table.bindings[cursor].name, name)) {
                return table.bindings[cursor].kind;
            }
        }

        return null;
    }

    fn record(table: *PythonTypingTable, name: []const u8, kind: PythonTypingKind) void {
        assert(name.len > 0);
        assert(table.count <= python_typing_bindings_max);

        var cursor = table.count;

        for (0..table.count) |_| {
            cursor -= 1;

            const entry = &table.bindings[cursor];
            if (entry.scope_depth < table.frame_count) break;
            if (!std.mem.eql(u8, entry.name, name)) continue;

            entry.kind = kind;

            return;
        }

        if (table.count == python_typing_bindings_max) return;

        table.bindings[table.count] = .{
            .kind = kind,
            .name = name,
            .scope_depth = table.frame_count,
        };

        table.count += 1;
    }

    fn handle_import(
        table: *PythonTypingTable,
        source: []const u8,
        tokens: []const Token,
        start: u32,
    ) void {
        assert(source.len <= std.math.maxInt(u32));
        assert(start < tokens.len);
        assert(tokens[start].exact_kind(PythonKind) == .import_keyword);

        var cursor = start + 1;

        for (0..tokens.len - start) |_| {
            if (cursor >= tokens.len) break;

            const kind = tokens[cursor].exact_kind(PythonKind) orelse break;

            switch (kind) {
                .comment, .comma => cursor += 1,
                .newline, .semicolon => break,
                .identifier => cursor = table.record_import_entry(source, tokens, cursor),
                else => cursor += 1,
            }
        }
    }

    fn record_import_entry(
        table: *PythonTypingTable,
        source: []const u8,
        tokens: []const Token,
        start: u32,
    ) u32 {
        assert(source.len <= std.math.maxInt(u32));
        assert(start < tokens.len);
        assert(tokens[start].exact_kind(PythonKind) == .identifier);

        const segment_first = token_text(source, tokens[start]);
        var cursor = start + 1;
        var has_dot = false;

        for (0..tokens.len - cursor) |_| {
            if (cursor + 1 >= tokens.len) break;
            if (tokens[cursor].exact_kind(PythonKind) != .dot) break;
            if (tokens[cursor + 1].exact_kind(PythonKind) != .identifier) break;

            has_dot = true;
            cursor += 2;
        }

        const alias = python_alias_after(source, tokens, cursor, false);
        const bound = alias.name orelse segment_first;
        const typing_module = scan.word_in(&python_typing_modules, segment_first);
        const binds_typing = typing_module and (!has_dot or alias.name == null);

        if (binds_typing) {
            table.record(bound, .typing_module);
        } else {
            if (table.is_tracked(bound)) table.record(bound, .other);
        }

        return alias.next;
    }

    fn handle_from_import(
        table: *PythonTypingTable,
        source: []const u8,
        tokens: []const Token,
        start: u32,
    ) void {
        assert(source.len <= std.math.maxInt(u32));
        assert(start < tokens.len);
        assert(tokens[start].exact_kind(PythonKind) == .from_keyword);

        var cursor = start + 1;
        var module_tokens: u32 = 0;
        var module_first: u32 = start;
        var found_import = false;

        for (0..tokens.len - start) |_| {
            if (cursor >= tokens.len) break;

            const kind = tokens[cursor].exact_kind(PythonKind) orelse break;

            switch (kind) {
                .comment => {
                    cursor += 1;

                    continue;
                },
                .newline, .semicolon => break,
                .import_keyword => {
                    found_import = true;
                    cursor += 1;

                    break;
                },
                else => {},
            }

            if (module_tokens == 0) module_first = cursor;

            module_tokens += 1;
            cursor += 1;
        }

        if (!found_import) return;

        const from_typing = module_tokens == 1 and
            tokens[module_first].exact_kind(PythonKind) == .identifier and
            scan.word_in(&python_typing_modules, token_text(source, tokens[module_first]));

        table.record_from_items(source, tokens, cursor, from_typing);
    }

    fn record_from_items(
        table: *PythonTypingTable,
        source: []const u8,
        tokens: []const Token,
        start: u32,
        from_typing: bool,
    ) void {
        assert(source.len <= std.math.maxInt(u32));
        assert(start <= tokens.len);
        assert(table.count <= python_typing_bindings_max);

        var cursor = start;
        var in_parens = false;

        for (0..tokens.len - start + 1) |_| {
            if (cursor >= tokens.len) break;

            const kind = tokens[cursor].exact_kind(PythonKind) orelse break;

            switch (kind) {
                .comment, .comma => cursor += 1,
                .paren_open => {
                    in_parens = true;
                    cursor += 1;
                },
                .paren_close => break,
                .newline, .semicolon => {
                    if (!in_parens) break;

                    cursor += 1;
                },
                .star => {
                    if (from_typing) table.record(python_assert_type_name, .typing_assert_type);

                    cursor += 1;
                },
                .identifier => {
                    const remote = token_text(source, tokens[cursor]);
                    const alias = python_alias_after(source, tokens, cursor + 1, in_parens);
                    const bound = alias.name orelse remote;
                    const is_assert_type = from_typing and
                        std.mem.eql(u8, remote, python_assert_type_name);

                    if (is_assert_type) {
                        table.record(bound, .typing_assert_type);
                    } else {
                        if (table.is_tracked(bound)) table.record(bound, .other);
                    }

                    cursor = alias.next;
                },
                else => cursor += 1,
            }
        }
    }

    fn handle_def_or_class(
        table: *PythonTypingTable,
        options: *const struct {
            is_def: bool,
            should_record: bool,
            source: []const u8,
            start: u32,
            tokens: []const Token,
        },
    ) void {
        assert(options.start < options.tokens.len);
        assert(table.count <= python_typing_bindings_max);

        table.pending_scope = true;
        table.pending_parameter_count = 0;

        const name_index = python_next_significant(options.tokens, options.start + 1, false);
        if (name_index >= options.tokens.len) return;
        if (options.tokens[name_index].exact_kind(PythonKind) != .identifier) return;

        if (options.should_record) {
            const name = token_text(options.source, options.tokens[name_index]);

            if (table.is_tracked(name)) table.record(name, .other);
        }

        if (!options.is_def) return;

        const open = python_next_significant(options.tokens, name_index + 1, false);
        if (open >= options.tokens.len) return;
        if (options.tokens[open].exact_kind(PythonKind) != .paren_open) return;

        table.collect_def_parameters(options.source, options.tokens, open + 1);
    }

    fn collect_def_parameters(
        table: *PythonTypingTable,
        source: []const u8,
        tokens: []const Token,
        start: u32,
    ) void {
        assert(source.len <= std.math.maxInt(u32));
        assert(start <= tokens.len);
        assert(table.pending_parameter_count == 0);

        var depth: u32 = 0;
        var expect_parameter = true;

        for (tokens[start..]) |token| {
            const kind = token.exact_kind(PythonKind) orelse continue;

            switch (kind) {
                .paren_open, .bracket_open, .brace_open => depth += 1,
                .paren_close => {
                    if (depth == 0) break;

                    depth -= 1;
                },
                .bracket_close, .brace_close => depth -|= 1,
                .comma => if (depth == 0) {
                    expect_parameter = true;
                },
                .colon, .equal => if (depth == 0) {
                    expect_parameter = false;
                },
                .identifier => {
                    if (depth != 0) continue;
                    if (!expect_parameter) continue;

                    expect_parameter = false;

                    const parameter = token_text(source, token);
                    if (!table.is_tracked(parameter)) continue;
                    if (table.pending_parameter_count == python_pending_parameters_max) continue;

                    table.pending_parameters[table.pending_parameter_count] = parameter;
                    table.pending_parameter_count += 1;
                },
                else => {},
            }
        }
    }

    fn handle_assignment(
        table: *PythonTypingTable,
        source: []const u8,
        tokens: []const Token,
        start: u32,
    ) void {
        assert(source.len <= std.math.maxInt(u32));
        assert(start < tokens.len);
        assert(tokens[start].exact_kind(PythonKind) == .identifier);

        const equal = python_next_significant(tokens, start + 1, false);
        if (equal >= tokens.len) return;
        if (tokens[equal].exact_kind(PythonKind) != .equal) return;

        const name = token_text(source, tokens[start]);
        const rhs = python_next_significant(tokens, equal + 1, false);

        if (rhs >= tokens.len) {
            if (table.is_tracked(name)) table.record(name, .other);

            return;
        }

        if (tokens[rhs].exact_kind(PythonKind) == .identifier) {
            if (table.assigned_typing_kind(source, tokens, rhs)) |kind| {
                table.record(name, kind);

                return;
            }
        }

        if (table.is_tracked(name)) table.record(name, .other);
    }

    fn assigned_typing_kind(
        table: *const PythonTypingTable,
        source: []const u8,
        tokens: []const Token,
        rhs: u32,
    ) ?PythonTypingKind {
        assert(source.len <= std.math.maxInt(u32));
        assert(rhs < tokens.len);
        assert(tokens[rhs].exact_kind(PythonKind) == .identifier);

        const rhs_name = token_text(source, tokens[rhs]);
        const after = python_next_significant(tokens, rhs + 1, false);

        if (python_ends_statement(tokens, after)) {
            const kind = table.lookup(rhs_name) orelse return null;

            return switch (kind) {
                .typing_assert_type, .typing_module => kind,
                .other => null,
            };
        }

        if (after >= tokens.len) return null;
        if (tokens[after].exact_kind(PythonKind) != .dot) return null;

        const attribute = python_next_significant(tokens, after + 1, false);
        if (attribute >= tokens.len) return null;
        if (tokens[attribute].exact_kind(PythonKind) != .identifier) return null;

        const tail = python_next_significant(tokens, attribute + 1, false);
        if (!python_ends_statement(tokens, tail)) return null;
        if (!std.mem.eql(u8, token_text(source, tokens[attribute]), python_assert_type_name)) {
            return null;
        }

        if (table.is_typing_module_reference(rhs_name)) return .typing_assert_type;
        return null;
    }

    fn is_typing_module_reference(table: *const PythonTypingTable, name: []const u8) bool {
        assert(name.len > 0);
        assert(table.count <= python_typing_bindings_max);

        if (table.lookup(name)) |kind| return kind == .typing_module;
        return scan.word_in(&python_typing_modules, name);
    }
};

const FormatFields = struct {
    count: u32,
    levels: [format_level_count_max]Level,

    const Level = struct {
        depth: u32,
        mode: Mode,
    };

    const Mode = enum {
        body,
        expression,
        tail,
    };

    fn push(fields: *FormatFields, mode: Mode) void {
        assert(fields.count <= format_level_count_max);

        if (fields.count == format_level_count_max) return;

        fields.levels[fields.count] = .{ .depth = 0, .mode = mode };
        fields.count += 1;
    }

    fn pop(fields: *FormatFields) void {
        assert(fields.count > 0);
        assert(fields.count <= format_level_count_max);

        fields.count -= 1;
    }

    fn unwind(fields: *FormatFields) void {
        assert(fields.count > 0);

        for (0..format_level_count_max) |_| {
            if (fields.count == 0) return;

            fields.count -= 1;

            if (fields.levels[fields.count].mode == .body) return;
        }
    }

    fn step(fields: *FormatFields, token: *Token) void {
        assert(fields.count <= format_level_count_max);

        const kind = token.exact_kind(PythonKind) orelse return;

        if (fields.count == 0) {
            if (kind != .f_string_start) return;

            token.kind = .string;
            fields.push(.body);

            return;
        }

        switch (fields.levels[fields.count - 1].mode) {
            .body, .tail => fields.step_text(token, kind),
            .expression => fields.step_expression(token, kind),
        }
    }

    fn step_text(fields: *FormatFields, token: *Token, kind: PythonKind) void {
        assert(fields.count > 0);

        const mode = fields.levels[fields.count - 1].mode;

        assert(mode != .expression);

        token.kind = .string;

        switch (kind) {
            .brace_open => fields.push(.expression),
            .brace_close => if (mode == .tail) fields.pop(),
            .f_string_end => fields.unwind(),
            else => {},
        }
    }

    fn step_expression(fields: *FormatFields, token: *Token, kind: PythonKind) void {
        assert(fields.count > 0);

        const level = &fields.levels[fields.count - 1];

        assert(level.mode == .expression);

        switch (kind) {
            .f_string_start => {
                token.kind = .string;
                fields.push(.body);
            },
            .f_string_end => {
                token.kind = .string;
                fields.unwind();
            },
            .brace_open, .bracket_open, .paren_open => level.depth += 1,
            .bracket_close, .paren_close => level.depth -|= 1,
            .bang, .colon, .equal => {
                if (level.depth > 0) return;

                token.kind = .string;
                level.mode = .tail;
            },
            .brace_close => {
                if (level.depth > 0) {
                    level.depth -= 1;

                    return;
                }

                token.kind = .string;
                fields.pop();
            },
            else => {},
        }
    }
};

const TemplateFields = struct {
    count: u32,
    levels: [format_level_count_max]Level,

    const Level = struct {
        depth: u32,
        mode: Mode,
    };

    const Mode = enum {
        expression,
        text,
    };

    fn push(fields: *TemplateFields, mode: Mode) void {
        assert(fields.count <= format_level_count_max);

        if (fields.count == format_level_count_max) return;

        fields.levels[fields.count] = .{ .depth = 0, .mode = mode };
        fields.count += 1;
    }

    fn pop(fields: *TemplateFields) void {
        assert(fields.count > 0);
        assert(fields.count <= format_level_count_max);

        fields.count -= 1;
    }

    fn step(fields: *TemplateFields, token: *Token) void {
        assert(fields.count <= format_level_count_max);

        const kind = token.exact_kind(JavascriptKind) orelse return;

        if (fields.count == 0) {
            if (kind != .template_start) return;

            token.kind = .string;
            fields.push(.text);

            return;
        }

        switch (fields.levels[fields.count - 1].mode) {
            .expression => fields.step_expression(token, kind),
            .text => fields.step_text(token, kind),
        }
    }

    fn step_expression(fields: *TemplateFields, token: *Token, kind: JavascriptKind) void {
        assert(fields.count > 0);

        const level = &fields.levels[fields.count - 1];

        assert(level.mode == .expression);

        switch (kind) {
            .template_start => {
                token.kind = .string;
                fields.push(.text);
            },
            .brace_open => level.depth += 1,
            .brace_close => {
                if (level.depth > 0) {
                    level.depth -= 1;

                    return;
                }

                token.kind = .string;
                fields.pop();
            },
            else => {},
        }
    }

    fn step_text(fields: *TemplateFields, token: *Token, kind: JavascriptKind) void {
        assert(fields.count > 0);
        assert(fields.levels[fields.count - 1].mode == .text);

        token.kind = .string;

        switch (kind) {
            .substitution_start => fields.push(.expression),
            .template_end => fields.pop(),
            else => {},
        }
    }
};

const OdinPackageKind = enum(u8) {
    format,
    log,
    other,
    runtime,
    testing,
};

const OdinPackage = struct {
    kind: OdinPackageKind,
    name: []const u8,
};

const OdinImports = struct {
    count: u32 = 0,
    packages: [odin_packages_max]OdinPackage = undefined,

    fn collect(imports: *OdinImports, source: []const u8, tokens: []const Token) void {
        assert(source.len <= std.math.maxInt(u32));
        assert(tokens.len <= std.math.maxInt(u32));

        var depth: u32 = 0;

        for (0..tokens.len) |position| {
            const index: u32 = @intCast(position);
            const kind = tokens[index].exact_kind(OdinKind) orelse continue;

            if (kind == .brace_open) {
                depth += 1;

                continue;
            }

            if (kind == .brace_close) {
                depth -|= 1;

                continue;
            }

            if (depth != 0) continue;
            if (kind == .import_keyword) imports.collect_import(source, tokens, index);
        }
    }

    fn collect_import(
        imports: *OdinImports,
        source: []const u8,
        tokens: []const Token,
        start: u32,
    ) void {
        assert(start < tokens.len);
        assert(tokens[start].exact_kind(OdinKind) == .import_keyword);
        assert(tokens[start].end() <= source.len);

        const next = odin_next_significant(tokens, start + 1);
        if (next >= tokens.len) return;

        var alias: ?[]const u8 = null;
        var path_index = next;

        if (tokens[next].kind == .identifier) {
            alias = token_text(source, tokens[next]);
            path_index = odin_next_significant(tokens, next + 1);
        }

        if (path_index >= tokens.len) return;
        if (tokens[path_index].kind != .string) return;

        const path = go_unquote(token_text(source, tokens[path_index]));
        const kind = odin_import_package_kind(path);
        const default_name = odin_import_default_name(path);
        const name = alias orelse default_name;
        if (name.len == 0) return;

        const recorded = kind != .other or odin_is_default_package(name);
        if (recorded) imports.record(name, kind);
    }

    fn record(imports: *OdinImports, name: []const u8, kind: OdinPackageKind) void {
        assert(name.len > 0);
        assert(imports.count <= odin_packages_max);

        for (imports.packages[0..imports.count]) |*entry| {
            if (!std.mem.eql(u8, entry.name, name)) continue;

            entry.kind = kind;

            return;
        }

        if (imports.count == odin_packages_max) return;

        imports.packages[imports.count] = .{ .kind = kind, .name = name };
        imports.count += 1;
    }

    fn package_kind(imports: *const OdinImports, name: []const u8) OdinPackageKind {
        assert(name.len > 0);
        assert(imports.count <= odin_packages_max);

        for (imports.packages[0..imports.count]) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.kind;
        }

        if (std.mem.eql(u8, name, "testing")) return .testing;
        if (std.mem.eql(u8, name, "fmt")) return .format;
        if (std.mem.eql(u8, name, "log")) return .log;
        if (std.mem.eql(u8, name, "runtime")) return .runtime;
        return .other;
    }
};

const RenamedAlias = struct {
    name: []const u8,
    target: []const u8,
};

pub const ExpectationAliases = struct {
    bindings: Bindings,
    declared: Declared,
    found: Found,
    language: Language,
    renamed: [renamed_aliases_max]RenamedAlias,
    renamed_count: u32,
    source: []const u8,
    state: State,

    const Declared = enum {
        absent,
        present,
        unknown,
    };

    const Found = std.bit_set.Integer(zig_expectations.len);

    const State = enum {
        collected,
        uncollected,
    };

    pub fn of(language: Language, source: []const u8, bindings: Bindings) ExpectationAliases {
        assert(source.len <= std.math.maxInt(u32));
        if (bindings != .empty) assert((language == .zig) == (bindings == .zig));

        return .{
            .bindings = bindings,
            .declared = .unknown,
            .found = .empty,
            .language = language,
            .renamed = undefined,
            .renamed_count = 0,
            .source = source,
            .state = .uncollected,
        };
    }

    pub fn declares_a_name(held: *ExpectationAliases) bool {
        assert(held.source.len <= std.math.maxInt(u32));

        if (held.declares_a_listed_name()) return true;
        return held.renames_any();
    }

    pub fn calls(held: *ExpectationAliases, token: Token) bool {
        assert(token.end() <= held.source.len);

        const source = held.source;
        const end = token.offset + token.length;

        assert(end <= source.len);
        assert(source.len <= std.math.maxInt(u32));

        if (token.kind != .identifier) return false;
        if (token.offset == 0) return false;
        if (source[token.offset - 1] == '.') return false;
        if (!calls_after_spaces(source, end)) return false;

        const text = source[token.offset..end];

        if (expectation_position(text)) |position| {
            if (!held.declares_a_listed_name()) return false;
            return held.aliases(position);
        }

        return held.target_of(text) != null;
    }

    pub fn target_of(held: *ExpectationAliases, text: []const u8) ?[]const u8 {
        assert(text.len > 0);

        if (!held.renames_any()) return null;

        assert(held.renamed_count <= renamed_aliases_max);

        for (held.renamed[0..held.renamed_count]) |alias| {
            if (std.mem.eql(u8, alias.name, text)) return alias.target;
        }

        return null;
    }

    fn declares_a_listed_name(held: *ExpectationAliases) bool {
        assert(held.source.len <= std.math.maxInt(u32));

        if (held.declared == .unknown) {
            held.declared = if (names_declared(held.bindings)) .present else .absent;
        }

        assert(held.declared != .unknown);

        return held.declared == .present;
    }

    fn renames_any(held: *ExpectationAliases) bool {
        if (held.state == .uncollected) held.collect();

        assert(held.state == .collected);
        assert(held.renamed_count <= renamed_aliases_max);

        return held.renamed_count > 0;
    }

    fn aliases(held: *ExpectationAliases, position: usize) bool {
        assert(position < zig_expectations.len);

        if (held.state == .uncollected) held.collect();

        assert(held.state == .collected);

        return held.found.isSet(position);
    }

    fn collect(held: *ExpectationAliases) void {
        var lines = std.mem.splitScalar(u8, held.source, '\n');

        assert(held.state == .uncollected);

        held.state = .collected;

        if (held.language != .zig) return;

        for (0..held.source.len + 1) |_| {
            const line = lines.next() orelse break;
            const trimmed = scan.trim_ascii(line);

            if (renamed_alias_of(trimmed)) |alias| {
                if (held.renamed_count < renamed_aliases_max) {
                    held.renamed[held.renamed_count] = alias;
                    held.renamed_count += 1;
                }
            }

            if (!std.mem.startsWith(u8, trimmed, alias_stem)) continue;

            inline for (zig_expectations, 0..) |name, position| {
                if (declares_the_alias(&.{ .line = trimmed, .name = name })) {
                    if (std.mem.find(u8, line, testing_prefix ++ name ++ ";") != null) {
                        held.found.set(position);
                    }
                }
            }
        }

        assert(held.found.count() <= zig_expectations.len);
    }
};

const alias_binder = " = ";
const alias_opener = "const ";
const alias_public = "pub ";
const alias_stem = alias_opener ++ expectation_stem;
const assert_name = "assert";
const assert_path = "debug." ++ assert_name;
const comment_bytes_max: u32 = 4_096;
const expectation_stem = "expect";
const format_level_count_max: u32 = 32;
const go_bindings_max: u32 = 64;
const go_packages_max: u32 = 32;
const go_pending_parameters_max: u32 = 16;
const go_suite_edges_max: u32 = 64;
const go_suite_passes_max: u32 = 8;
const go_suite_types_max: u32 = 64;
const odin_packages_max: u32 = 32;

const odin_assert_names = [_][]const u8{
    "#assert",
    "assert",
    "assert_contextless",
    "assertf",
    "ensure",
    "ensure_contextless",
    "ensuref",
    "unreachable",
};

const odin_format_methods = [_][]const u8{ "assertf", "ensuref" };
const odin_log_methods = [_][]const u8{ "assert", "assertf", "ensure", "ensuref" };

const odin_runtime_methods = [_][]const u8{
    "assert",
    "assert_contextless",
    "ensure",
    "ensure_contextless",
    "unreachable",
};

const odin_testing_methods = [_][]const u8{ "expect", "expect_value", "expectf" };
const python_assert_type_name = "assert_type";
const python_declarers = [_][]const u8{ "class", "def" };
const python_fail_declaration = "def fail(";
const python_fail_word = "fail";
const python_pending_parameters_max: u32 = 8;
const python_receiver = "self.";
const python_scope_depth_max: u32 = 32;
const python_soft_word = "match";
const python_test_case_stems = [_][]const u8{ "assert", "fail" };
const python_typing_bindings_max: u32 = 64;
const python_typing_modules = [_][]const u8{ "typing", "typing_extensions" };
const renamed_aliases_max: u32 = 16;
const testing_prefix = "testing.";
const trivia_count_max: u32 = 8;

const expectation_hashes: [zig_expectations.len]u32 = hashes: {
    var held: [zig_expectations.len]u32 = undefined;

    for (zig_expectations, &held) |name, *hash| hash.* = std.hash.Fnv1a_32.hash(name);

    break :hashes held;
};

const expectation_hash_bits: u64 = bits: {
    var mask: u64 = 0;

    for (expectation_hashes) |hash| mask |= @as(u64, 1) << (hash >> 26);

    break :bits mask;
};

const zig_expectations = [_][]const u8{
    "expect",
    "expectApproxEqAbs",
    "expectApproxEqRel",
    "expectEqual",
    "expectEqualDeep",
    "expectEqualSentinel",
    "expectEqualSlices",
    "expectEqualStrings",
    "expectError",
    "expectFmt",
    "expectStringEndsWith",
    "expectStringStartsWith",
};

const go_non_assert_methods = [_][]const u8{
    "CallerInfo",
    "HTTPBody",
    "HTTPBodyAddForm",
    "New",
    "ObjectsAreEqual",
    "ObjectsAreEqualValues",
};

const go_testify_methods = [_][]const u8{
    "Condition",
    "Contains",
    "DirExists",
    "ElementsMatch",
    "Empty",
    "Equal",
    "EqualError",
    "EqualExportedValues",
    "EqualValues",
    "Error",
    "ErrorAs",
    "ErrorContains",
    "ErrorIs",
    "Eventually",
    "EventuallyWithT",
    "Exactly",
    "Fail",
    "FailNow",
    "False",
    "FileExists",
    "Greater",
    "GreaterOrEqual",
    "HTTPBodyContains",
    "HTTPBodyNotContains",
    "HTTPError",
    "HTTPRedirect",
    "HTTPStatusCode",
    "HTTPSuccess",
    "Implements",
    "InDelta",
    "InDeltaMapValues",
    "InDeltaSlice",
    "InEpsilon",
    "InEpsilonSlice",
    "IsDecreasing",
    "IsIncreasing",
    "IsNonDecreasing",
    "IsNonIncreasing",
    "IsNotType",
    "IsType",
    "JSONEq",
    "Len",
    "Less",
    "LessOrEqual",
    "Negative",
    "Never",
    "Nil",
    "NoDirExists",
    "NoError",
    "NoFileExists",
    "NotContains",
    "NotElementsMatch",
    "NotEmpty",
    "NotEqual",
    "NotEqualValues",
    "NotErrorAs",
    "NotErrorIs",
    "NotImplements",
    "NotNil",
    "NotPanics",
    "NotRegexp",
    "NotSame",
    "NotSubset",
    "NotZero",
    "Panics",
    "PanicsWithError",
    "PanicsWithValue",
    "Positive",
    "Regexp",
    "Same",
    "Subset",
    "True",
    "WithinDuration",
    "WithinRange",
    "YAMLEq",
    "Zero",
};

comptime {
    @setEvalBranchQuota(10_000);

    for (go_non_assert_methods[1..], 0..) |name, index| {
        assert(std.mem.lessThan(u8, go_non_assert_methods[index], name));
    }

    for (go_testify_methods[1..], 0..) |name, index| {
        assert(std.mem.lessThan(u8, go_testify_methods[index], name));
    }

    for (odin_assert_names[1..], 0..) |name, index| {
        assert(std.mem.lessThan(u8, odin_assert_names[index], name));
    }

    for (odin_format_methods[1..], 0..) |name, index| {
        assert(std.mem.lessThan(u8, odin_format_methods[index], name));
    }

    for (odin_log_methods[1..], 0..) |name, index| {
        assert(std.mem.lessThan(u8, odin_log_methods[index], name));
    }

    for (odin_runtime_methods[1..], 0..) |name, index| {
        assert(std.mem.lessThan(u8, odin_runtime_methods[index], name));
    }

    for (odin_testing_methods[1..], 0..) |name, index| {
        assert(std.mem.lessThan(u8, odin_testing_methods[index], name));
    }
}

fn go_vocabulary(source: []const u8, tokens: []Token) void {
    assert(source.len <= std.math.maxInt(u32));
    assert(tokens.len <= std.math.maxInt(u32));

    const may_use_testify = std.mem.find(u8, source, "assert") != null or
        std.mem.find(u8, source, "require") != null or
        std.mem.find(u8, source, "Suite") != null;

    if (!may_use_testify) return;

    var table: GoTestifyTable = .{};

    table.collect_declarations(source, tokens);

    for (0..tokens.len) |position| {
        table.advance(source, tokens, @intCast(position));
    }
}

fn go_is_testify_method(text: []const u8) bool {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (scan.word_in(&go_testify_methods, text)) return true;
    if (text.len < 2) return false;
    if (text[text.len - 1] != 'f') return false;
    return scan.word_in(&go_testify_methods, text[0 .. text.len - 1]);
}

fn go_is_default_package(name: []const u8) bool {
    assert(name.len > 0);

    if (std.mem.eql(u8, name, "assert")) return true;
    if (std.mem.eql(u8, name, "require")) return true;
    return std.mem.eql(u8, name, "suite");
}

fn go_unquote(literal: []const u8) []const u8 {
    assert(literal.len <= std.math.maxInt(u32));

    if (literal.len < 2) return "";

    const quote = literal[0];

    if (quote != '"') {
        if (quote != '`') return "";
    }

    if (literal[literal.len - 1] != quote) return "";
    return literal[1 .. literal.len - 1];
}

fn go_import_package_kind(path: []const u8) GoPackageKind {
    assert(path.len <= std.math.maxInt(u32));

    if (std.mem.endsWith(u8, path, "/testify/assert")) return .assert_package;
    if (std.mem.endsWith(u8, path, "/testify/require")) return .require_package;
    if (std.mem.endsWith(u8, path, "/testify/suite")) return .suite_package;
    return .other;
}

fn go_import_default_name(path: []const u8) []const u8 {
    assert(path.len <= std.math.maxInt(u32));

    if (std.mem.findScalarLast(u8, path, '/')) |slash| {
        assert(slash < path.len);

        return path[slash + 1 ..];
    }

    return path;
}

fn go_next_significant(tokens: []const Token, start: u32, skip_newlines: bool) u32 {
    assert(start <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    var cursor = start;

    for (tokens[start..]) |token| {
        const kind = token.exact_kind(GoKind) orelse break;

        if (kind == .comment) {
            cursor += 1;

            continue;
        }

        if (skip_newlines) {
            if (kind == .newline) {
                cursor += 1;

                continue;
            }
        }

        break;
    }

    assert(cursor >= start);
    assert(cursor <= tokens.len);

    return cursor;
}

fn go_previous_significant(tokens: []const Token, index: u32) ?u32 {
    assert(index <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    var cursor = index;

    for (0..index) |_| {
        cursor -= 1;

        assert(cursor < index);

        const kind = tokens[cursor].exact_kind(GoKind) orelse return cursor;
        if (kind == .comment) continue;
        if (kind == .newline) continue;

        return cursor;
    }

    return null;
}

fn go_skip_group(
    tokens: []const Token,
    start: u32,
    options: *const struct { close: GoKind, open: GoKind },
) u32 {
    assert(start < tokens.len);
    assert(tokens[start].exact_kind(GoKind) == options.open);

    var depth: u32 = 0;

    for (tokens[start..], start..) |token, position| {
        const kind = token.exact_kind(GoKind) orelse continue;

        if (kind == options.open) {
            depth += 1;
        } else if (kind == options.close) {
            depth -= 1;

            if (depth == 0) {
                assert(position > start);

                return @intCast(position + 1);
            }
        } else {}
    }

    return @intCast(tokens.len);
}

fn go_matching_paren_open(tokens: []const Token, close: u32) ?u32 {
    assert(close < tokens.len);
    assert(tokens[close].exact_kind(GoKind) == .paren_close);

    var depth: u32 = 0;
    var cursor = close + 1;

    for (0..close + 1) |_| {
        cursor -= 1;

        const kind = tokens[cursor].exact_kind(GoKind) orelse continue;

        if (kind == .paren_close) {
            depth += 1;
        } else if (kind == .paren_open) {
            depth -= 1;

            if (depth == 0) {
                assert(cursor < close);

                return cursor;
            }
        } else {}
    }

    return null;
}

fn go_skip_to_specification_end(tokens: []const Token, start: u32) u32 {
    assert(start <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    var depth: u32 = 0;

    for (tokens[start..], start..) |token, position| {
        const kind = token.exact_kind(GoKind) orelse continue;

        switch (kind) {
            .brace_open, .bracket_open, .paren_open => depth += 1,
            .brace_close, .bracket_close => depth -|= 1,
            .paren_close => {
                if (depth == 0) return @intCast(position);

                depth -= 1;
            },
            .newline, .semicolon => if (depth == 0) {
                const after: u32 = @intCast(position + 1);

                assert(after <= tokens.len);

                return after;
            },
            else => {},
        }
    }

    return @intCast(tokens.len);
}

fn go_ends_embedded_field(tokens: []const Token, index: u32) bool {
    assert(index <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    if (index >= tokens.len) return true;

    const kind = tokens[index].exact_kind(GoKind) orelse return false;

    return switch (kind) {
        .brace_close, .newline, .paren_close, .semicolon, .string_literal => true,
        else => false,
    };
}

fn go_ends_expression(tokens: []const Token, index: u32) bool {
    assert(index <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    if (index >= tokens.len) return true;

    const kind = tokens[index].exact_kind(GoKind) orelse return false;

    return switch (kind) {
        .brace_close, .comma, .newline, .paren_close, .semicolon => true,
        else => false,
    };
}

fn go_parameter_part_end(tokens: []const Token, bounds: struct { end: u32, start: u32 }) u32 {
    assert(bounds.start <= bounds.end);
    assert(bounds.end <= tokens.len);

    var depth: u32 = 0;

    for (tokens[bounds.start..bounds.end], bounds.start..) |token, position| {
        const kind = token.exact_kind(GoKind) orelse continue;

        switch (kind) {
            .brace_open, .bracket_open, .paren_open => depth += 1,
            .brace_close, .bracket_close, .paren_close => depth -|= 1,
            .comma => if (depth == 0) return @intCast(position),
            else => {},
        }
    }

    return bounds.end;
}

fn go_specification_type_end(tokens: []const Token, start: u32) u32 {
    assert(start <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    var depth: u32 = 0;

    for (tokens[start..], start..) |token, position| {
        const kind = token.exact_kind(GoKind) orelse continue;

        switch (kind) {
            .brace_open, .bracket_open, .paren_open => depth += 1,
            .brace_close, .bracket_close => depth -|= 1,
            .paren_close => {
                if (depth == 0) return @intCast(position);

                depth -= 1;
            },
            .equal, .newline, .semicolon => if (depth == 0) return @intCast(position),
            else => {},
        }
    }

    return @intCast(tokens.len);
}

fn token_text(source: []const u8, token: Token) []const u8 {
    assert(token.end() <= source.len);
    assert(source.len <= std.math.maxInt(u32));

    return source[token.offset..][0..token.length];
}

fn python_alias_after(
    source: []const u8,
    tokens: []const Token,
    start: u32,
    skip_newlines: bool,
) struct { name: ?[]const u8, next: u32 } {
    assert(source.len <= std.math.maxInt(u32));
    assert(start <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    const next = python_next_significant(tokens, start, skip_newlines);
    if (next >= tokens.len) return .{ .name = null, .next = start };
    if (tokens[next].exact_kind(PythonKind) != .as_keyword) return .{ .name = null, .next = start };

    const alias = python_next_significant(tokens, next + 1, skip_newlines);
    if (alias >= tokens.len) return .{ .name = null, .next = next + 1 };
    if (tokens[alias].exact_kind(PythonKind) != .identifier) {
        return .{ .name = null, .next = next + 1 };
    }

    return .{ .name = token_text(source, tokens[alias]), .next = alias + 1 };
}

fn next_is_newline(tokens: []const Token, start: u32) bool {
    assert(start <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    for (tokens[start..]) |token| {
        const kind = token.exact_kind(PythonKind) orelse return false;
        if (kind == .comment) continue;
        return kind == .newline;
    }

    return false;
}

fn python_next_significant(tokens: []const Token, start: u32, skip_newlines: bool) u32 {
    assert(start <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    var found: u32 = @intCast(tokens.len);

    for (tokens[start..], start..) |token, position| {
        const kind = token.exact_kind(PythonKind) orelse {
            found = @intCast(position);

            break;
        };

        if (kind == .comment) continue;

        if (skip_newlines) {
            if (kind == .newline) continue;
        }

        found = @intCast(position);

        break;
    }

    assert(found >= start);
    assert(found <= tokens.len);

    return found;
}

fn python_previous_significant(tokens: []const Token, index: u32) ?u32 {
    assert(index <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    var cursor = index;

    for (0..index) |_| {
        cursor -= 1;

        const kind = tokens[cursor].exact_kind(PythonKind) orelse {
            assert(cursor < index);

            return cursor;
        };

        if (kind == .comment) continue;
        if (kind == .newline) continue;

        assert(cursor < index);

        return cursor;
    }

    return null;
}

fn python_ends_statement(tokens: []const Token, index: u32) bool {
    assert(index <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    if (index >= tokens.len) return true;

    const kind = tokens[index].exact_kind(PythonKind) orelse return false;

    return kind == .newline or kind == .semicolon;
}

fn python_is_typing_assert_type(
    table: *const PythonTypingTable,
    source: []const u8,
    tokens: []const Token,
    index: u32,
) bool {
    assert(index < tokens.len);
    assert(source.len <= std.math.maxInt(u32));

    const text = token_text(source, tokens[index]);
    const previous = python_previous_significant(tokens, index);

    if (previous) |dot| {
        if (tokens[dot].exact_kind(PythonKind) == .dot) {
            if (!std.mem.eql(u8, text, python_assert_type_name)) return false;

            const owner = python_previous_significant(tokens, dot) orelse return false;
            if (tokens[owner].exact_kind(PythonKind) != .identifier) return false;

            if (python_previous_significant(tokens, owner)) |before| {
                if (tokens[before].exact_kind(PythonKind) == .dot) return false;
            }

            return table.is_typing_module_reference(token_text(source, tokens[owner]));
        }
    }

    const kind = table.lookup(text) orelse return false;

    return kind == .typing_assert_type;
}

fn python_vocabulary(source: []const u8, tokens: []Token) void {
    assert(source.len <= std.math.maxInt(u32));
    assert(tokens.len <= std.math.maxInt(u32));

    const fail_declared = std.mem.find(u8, source, python_fail_declaration) != null;
    const has_typing = std.mem.find(u8, source, "typing") != null;
    var table: PythonTypingTable = .{};

    if (has_typing) table.collect_module(source, tokens);

    for (tokens, 0..) |*token, position| {
        const index: u32 = @intCast(position);

        assert(token.offset + token.length <= source.len);

        if (has_typing) table.advance(source, tokens, index, false);

        const text = source[token.offset..][0..token.length];

        const typing_assert = has_typing and
            token.kind == .identifier and
            std.mem.startsWith(u8, text, "assert_") and
            python_is_typing_assert_type(&table, source, tokens, index);

        token.kind = python_kind(
            &.{
                .fail_declared = fail_declared,
                .source = source,
                .text = text,
                .typing_assert = typing_assert,
            },
            token.*,
        );
    }

    format_strings_opaque(tokens);
}

fn calls_after_spaces(source: []const u8, end: u32) bool {
    assert(end <= source.len);

    const call = run_scan(source, end, is_space);

    assert(call >= end);

    return scan.byte_at(source, call) == '(';
}

fn comment_open_before(source: []const u8, end: u32) ?u32 {
    assert(end >= 2);
    assert(end <= source.len);

    const floor = end -| comment_bytes_max;
    const found = std.mem.findLast(u8, source[floor .. end - 1], "/*") orelse return null;
    const opened: u32 = floor + @as(u32, @intCast(found));

    assert(opened >= floor);
    assert(opened + 2 < end);

    return opened;
}

fn is_space(byte: u8) bool {
    return byte == ' ';
}

fn javascript_vocabulary(source: []const u8, tokens: []Token) void {
    assert(source.len <= std.math.maxInt(u32));
    assert(tokens.len <= std.math.maxInt(u32));

    var chained = false;

    for (tokens) |*token| {
        if (token.exact_kind(JavascriptKind) == .question_dot) {
            token.kind = .{ .punctuation = .dot };
            chained = true;

            continue;
        }

        if (!chained) continue;

        chained = false;

        if (std.meta.activeTag(token.kind) != .keyword) continue;
        if (token.kind.eql(.{ .keyword = .assert })) continue;

        token.kind = .identifier;
    }

    template_strings_opaque(tokens);
}

fn odin_vocabulary(source: []const u8, tokens: []Token) void {
    assert(source.len <= std.math.maxInt(u32));
    assert(tokens.len <= std.math.maxInt(u32));

    var imports: OdinImports = .{};

    if (std.mem.find(u8, source, "import") != null) imports.collect(source, tokens);

    for (0..tokens.len) |position| {
        const index: u32 = @intCast(position);
        const token = tokens[index];

        assert(token.offset + token.length <= source.len);

        const text = source[token.offset..][0..token.length];

        tokens[index].kind = odin_kind(&imports, tokens, index, &.{
            .source = source,
            .text = text,
        });
    }
}

fn odin_import_package_kind(path: []const u8) OdinPackageKind {
    assert(path.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, path, "core:testing")) return .testing;
    if (std.mem.eql(u8, path, "core:fmt")) return .format;
    if (std.mem.eql(u8, path, "core:log")) return .log;
    if (std.mem.eql(u8, path, "base:runtime")) return .runtime;
    return .other;
}

fn odin_import_default_name(path: []const u8) []const u8 {
    assert(path.len <= std.math.maxInt(u32));

    var start: usize = 0;

    if (std.mem.findScalarLast(u8, path, ':')) |colon| start = @max(start, colon + 1);
    if (std.mem.findScalarLast(u8, path, '/')) |slash| start = @max(start, slash + 1);

    return path[start..];
}

fn odin_is_default_package(name: []const u8) bool {
    assert(name.len > 0);

    if (std.mem.eql(u8, name, "testing")) return true;
    if (std.mem.eql(u8, name, "fmt")) return true;
    if (std.mem.eql(u8, name, "log")) return true;
    return std.mem.eql(u8, name, "runtime");
}

fn odin_next_significant(tokens: []const Token, start: u32) u32 {
    assert(start <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    var cursor = start;

    for (tokens[start..]) |token| {
        const kind = token.exact_kind(OdinKind) orelse break;
        const is_comment = kind == .comment or kind == .comment_block or kind == .comment_tag;

        if (is_comment) {
            cursor += 1;

            continue;
        }

        break;
    }

    assert(cursor <= tokens.len);

    return cursor;
}

fn odin_previous_significant(tokens: []const Token, index: u32) ?u32 {
    assert(index <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    var cursor = index;

    for (0..index) |_| {
        cursor -= 1;

        assert(cursor < index);

        const kind = tokens[cursor].exact_kind(OdinKind) orelse return cursor;

        const skipped = kind == .comment or kind == .comment_block or
            kind == .comment_tag or kind == .newline;

        if (skipped) {
            continue;
        }

        return cursor;
    }

    return null;
}

fn line_comment_before(source: []const u8, end: u32) ?u32 {
    assert(end <= source.len);

    const floor = end -| comment_bytes_max;

    const line = if (std.mem.findScalarLast(u8, source[floor..end], '\n')) |newline|
        floor + newline + 1
    else
        floor;

    const marked = std.mem.findPos(u8, source[0..end], line, "//") orelse return null;

    assert(marked >= line);
    assert(marked + 2 <= end);

    return @intCast(marked);
}

fn odin_kind(
    imports: *const OdinImports,
    tokens: []const Token,
    index: u32,
    options: *const struct { source: []const u8, text: []const u8 },
) Token.Kind {
    assert(index < tokens.len);

    const token = tokens[index];

    assert(token.end() <= options.source.len);

    const end = token.offset + token.length;

    assert(end <= options.source.len);
    assert(options.text.len == token.length);

    if (std.mem.eql(u8, options.text, "for")) return .{
        .keyword = odin_loop_keyword(tokens, index),
    };

    if (std.mem.eql(u8, options.text, "proc")) {
        return .{ .keyword = odin_procedure_keyword(options.source, token.offset) };
    }

    if (token.kind != .identifier) return token.kind;
    if (!calls_after_spaces(options.source, end)) return token.kind;

    if (odin_previous_significant(tokens, index)) |previous| {
        if (tokens[previous].exact_kind(OdinKind) == .dot) {
            const owner = odin_previous_significant(tokens, previous) orelse return token.kind;
            if (tokens[owner].kind != .identifier) return token.kind;

            if (odin_previous_significant(tokens, owner)) |before| {
                if (tokens[before].exact_kind(OdinKind) == .dot) return token.kind;
            }

            const package = imports.package_kind(token_text(options.source, tokens[owner]));

            const matched = switch (package) {
                .testing => scan.word_in(&odin_testing_methods, options.text),
                .format => scan.word_in(&odin_format_methods, options.text),
                .log => scan.word_in(&odin_log_methods, options.text),
                .runtime => scan.word_in(&odin_runtime_methods, options.text),
                .other => false,
            };

            return if (matched) .{ .keyword = .assert } else token.kind;
        }
    }

    if (!scan.word_in(&odin_assert_names, options.text)) return token.kind;
    return .{ .keyword = .assert };
}

fn odin_loop_keyword(tokens: []const Token, index: u32) Token.Keyword {
    assert(index < tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    for (tokens[index + 1 ..]) |token| {
        const kind = token.exact_kind(OdinKind) orelse return .loop;

        switch (kind) {
            .comment, .comment_block, .comment_tag, .newline => continue,
            .brace_open, .do_keyword => return .loop_unbounded,
            else => return .loop,
        }
    }

    return .loop;
}

fn odin_procedure_keyword(source: []const u8, start: u32) Token.Keyword {
    assert(start < source.len);
    assert(std.mem.startsWith(u8, source[start..], "proc"));

    var offset = start;
    var modifiers: u32 = 0;

    while (modifiers < support.modifier_count_max) : (modifiers += 1) {
        offset = trivia_skip_back(source, offset);

        const word = run_scan_back(source, .{ .end = offset, .floor = 0 }, scan.is_identifier_part);
        if (word == offset) break;
        if (word == 0) break;
        if (source[word - 1] != '#') break;

        offset = word - 1;
    }

    assert(offset <= start);

    if (offset < 2) return .lambda;
    if (source[offset - 2] != ':') return .lambda;

    return switch (source[offset - 1]) {
        ':', '=' => .function,
        else => .lambda,
    };
}

fn opens_a_line(source: []const u8, offset: u32) bool {
    assert(offset <= source.len);

    var cursor = offset;

    while (cursor > 0) : (cursor -= 1) {
        const byte = source[cursor - 1];
        if (byte == '\n') return true;
        if (byte == '\r') return true;
        if (!scan.is_ascii_whitespace(byte)) return false;
    }

    assert(cursor == 0);

    return true;
}

fn opens_a_prong(source: []const u8, end: u32) bool {
    assert(end <= source.len);

    const arrow = run_scan(source, end, scan.is_ascii_whitespace);

    assert(arrow >= end);

    if (scan.byte_at(source, arrow) != '=') return false;
    return scan.byte_at(source, arrow + 1) == '>';
}

fn python_declares(source: []const u8, offset: u32) bool {
    assert(offset <= source.len);

    const keyword_end = run_scan_back(source, .{ .end = offset, .floor = 0 }, is_space);

    const keyword = run_scan_back(
        source,
        .{ .end = keyword_end, .floor = 0 },
        scan.is_identifier_part,
    );

    assert(keyword <= keyword_end);
    assert(keyword_end <= offset);

    return scan.word_in(&python_declarers, source[keyword..keyword_end]);
}

fn python_is_assertion(
    source: []const u8,
    options: struct { end: u32, fail_declared: bool, offset: u32, typing_assert: bool },
) bool {
    assert(options.offset < options.end);
    assert(options.end <= source.len);

    const text = source[options.offset..options.end];

    if (!calls_after_spaces(source, options.end)) return false;
    if (python_declares(source, options.offset)) return false;
    if (options.typing_assert) return false;
    if (std.mem.startsWith(u8, text, "assert_")) return true;
    if (!std.mem.endsWith(u8, source[0..options.offset], python_receiver)) return false;
    if (std.mem.eql(u8, text, python_fail_word)) return !options.fail_declared;
    return python_names_a_test_case_assertion(text);
}

fn opens_a_python_match(source: []const u8, options: struct { end: u32, offset: u32 }) bool {
    assert(options.offset < options.end);
    assert(options.end <= source.len);

    if (!opens_a_line(source, options.offset)) return false;

    const line_end = std.mem.findScalarPos(u8, source, options.end, '\n') orelse source.len;
    const rest = source[options.end..line_end];
    const code = if (std.mem.findScalar(u8, rest, '#')) |hash| rest[0..hash] else rest;
    const trimmed = std.mem.trimEnd(u8, code, " \t\r");

    assert(trimmed.len <= rest.len);

    return std.mem.endsWith(u8, trimmed, ":");
}

fn python_names_a_test_case_assertion(text: []const u8) bool {
    assert(text.len > 0);

    for (python_test_case_stems) |stem| {
        if (!std.mem.startsWith(u8, text, stem)) continue;
        if (text.len == stem.len) return false;
        return std.ascii.isUpper(text[stem.len]);
    }

    return false;
}

fn python_kind(
    options: *const struct {
        fail_declared: bool,
        source: []const u8,
        text: []const u8,
        typing_assert: bool,
    },
    token: Token,
) Token.Kind {
    assert(token.end() <= options.source.len);

    const end = token.offset + token.length;

    assert(end <= options.source.len);
    assert(options.text.len == token.length);

    if (std.mem.eql(u8, options.text, python_soft_word)) {
        if (opens_a_python_match(options.source, .{
            .end = end,
            .offset = token.offset,
        })) return .{ .keyword = .match };

        return .identifier;
    }

    if (token.kind != .identifier) return token.kind;

    if (!python_is_assertion(options.source, .{
        .end = end,
        .fail_declared = options.fail_declared,
        .offset = token.offset,
        .typing_assert = options.typing_assert,
    })) return token.kind;

    return .{ .keyword = .assert };
}

fn run_scan(source: []const u8, start: u32, comptime holds: fn (u8) bool) u32 {
    assert(start <= source.len);

    var offset = start;

    while (offset < source.len) : (offset += 1) {
        if (!holds(source[offset])) break;
    }

    assert(offset >= start);
    assert(offset <= source.len);

    return offset;
}

fn run_scan_back(
    source: []const u8,
    options: struct { end: u32, floor: u32 },
    comptime holds: fn (u8) bool,
) u32 {
    assert(options.floor <= options.end);
    assert(options.end <= source.len);

    var offset = options.end;

    while (offset > options.floor) : (offset -= 1) {
        if (!holds(source[offset - 1])) break;
    }

    assert(offset >= options.floor);
    assert(offset <= options.end);

    return offset;
}

fn format_strings_opaque(tokens: []Token) void {
    assert(tokens.len <= std.math.maxInt(u32));

    var fields: FormatFields = .{ .count = 0, .levels = undefined };

    for (tokens) |*token| fields.step(token);

    assert(fields.count <= format_level_count_max);
}

fn template_strings_opaque(tokens: []Token) void {
    assert(tokens.len <= std.math.maxInt(u32));

    var fields: TemplateFields = .{ .count = 0, .levels = undefined };

    for (tokens) |*token| fields.step(token);

    assert(fields.count <= format_level_count_max);
}

fn trivia_skip_back(source: []const u8, start: u32) u32 {
    assert(start <= source.len);

    var offset = start;
    var trivia: u32 = 0;

    while (trivia < trivia_count_max) : (trivia += 1) {
        offset = run_scan_back(source, .{ .end = offset, .floor = 0 }, scan.is_ascii_whitespace);

        const opened = if (std.mem.endsWith(u8, source[0..offset], "*/"))
            comment_open_before(source, offset)
        else
            line_comment_before(source, offset);

        offset = opened orelse return offset;
    }

    assert(offset <= start);

    return offset;
}

fn zig_kind(
    options: *const struct { source: []const u8, text: []const u8 },
    token: Token,
) Token.Kind {
    assert(token.end() <= options.source.len);

    const end = token.offset + token.length;

    assert(end <= options.source.len);
    assert(options.text.len == token.length);

    if (std.mem.eql(u8, options.text, "@import")) return .{ .keyword = .import };

    if (std.mem.eql(u8, options.text, "else")) {
        if (opens_a_prong(options.source, end)) return .{ .keyword = .other };
        return .{ .keyword = .branch_else };
    }

    if (token.kind != .identifier) return token.kind;
    if (!calls_after_spaces(options.source, end)) return token.kind;
    if (std.mem.eql(u8, options.text, "assert")) return .{ .keyword = .assert };
    if (token.offset == 0) return token.kind;
    if (options.source[token.offset - 1] != '.') return token.kind;
    if (!scan.word_in(&zig_expectations, options.text)) return token.kind;
    return .{ .keyword = .assert };
}

fn names_declared(bindings: Bindings) bool {
    const semantic = switch (bindings) {
        .empty => return true,
        .zig => |held| held,
        .go, .javascript, .odin, .python, .rust => return false,
    };

    assert(semantic.binding_slice().len == semantic.count());

    for (semantic.binding_slice()) |binding| {
        const bit = @as(u64, 1) << @intCast(binding.name_hash >> 26);

        assert(binding.scope < semantic.scope_count());

        if (expectation_hash_bits & bit == 0) continue;

        for (expectation_hashes) |hash| {
            if (binding.name_hash == hash) return true;
        }
    }

    return false;
}

fn expectation_position(text: []const u8) ?usize {
    if (!std.mem.startsWith(u8, text, expectation_stem)) return null;

    assert(text.len >= expectation_stem.len);

    for (zig_expectations, 0..) |name, position| {
        if (std.mem.eql(u8, name, text)) return position;
    }

    return null;
}

fn renamed_alias_of(line: []const u8) ?RenamedAlias {
    assert(std.mem.findScalar(u8, line, '\n') == null);

    const public = std.mem.startsWith(u8, line, alias_public);
    const declared = if (public) line[alias_public.len..] else line;
    if (!std.mem.startsWith(u8, declared, alias_opener)) return null;

    const rest = declared[alias_opener.len..];
    const length = run_scan(rest, 0, scan.is_identifier_part);
    if (length == 0) return null;
    if (!std.mem.startsWith(u8, rest[length..], alias_binder)) return null;
    if (!std.mem.endsWith(u8, rest, ";")) return null;

    const name = rest[0..length];
    const value = scan.trim_ascii(rest[length + alias_binder.len .. rest.len - 1]);

    assert(name.len > 0);
    assert(value.len < rest.len);

    if (std.mem.eql(u8, name, assert_name)) return null;
    if (expectation_position(name) != null) return null;
    if (names_a_path(&.{ .path = assert_path, .value = value })) {
        return .{ .name = name, .target = assert_name };
    }

    for (zig_expectations) |expectation| {
        if (!std.mem.endsWith(u8, value, expectation)) continue;

        const path = value[0 .. value.len - expectation.len];

        if (names_a_path(&.{ .path = testing_prefix, .value = path })) {
            return .{ .name = name, .target = expectation };
        }
    }

    return null;
}

fn names_a_path(options: *const struct { path: []const u8, value: []const u8 }) bool {
    assert(options.path.len > 0);
    assert(options.value.len <= std.math.maxInt(u32));

    if (!std.mem.endsWith(u8, options.value, options.path)) return false;
    if (options.value.len == options.path.len) return true;
    return options.value[options.value.len - options.path.len - 1] == '.';
}

fn declares_the_alias(options: *const struct { line: []const u8, name: []const u8 }) bool {
    assert(options.name.len > 0);
    assert(std.mem.findScalar(u8, options.line, '\n') == null);

    if (!std.mem.startsWith(u8, options.line, alias_opener)) return false;

    const rest = options.line[alias_opener.len..];
    if (!std.mem.startsWith(u8, rest, options.name)) return false;
    return std.mem.startsWith(u8, rest[options.name.len..], alias_binder);
}

pub fn vocabulary_bound(front: *const scylla.Front, source: []const u8, tokens: []Token) void {
    assert(source.len <= std.math.maxInt(u32));
    assert(tokens.len <= std.math.maxInt(u32));

    vocabulary(front.language, source, tokens);

    switch (front.language) {
        .javascript, .typescript => javascript_asserts.mark(front, source, tokens),
        else => {},
    }
}

pub fn vocabulary(language: Language, source: []const u8, tokens: []Token) void {
    assert(source.len <= std.math.maxInt(u32));
    assert(tokens.len <= std.math.maxInt(u32));

    switch (language) {
        .go => return go_vocabulary(source, tokens),
        .javascript, .typescript => return javascript_vocabulary(source, tokens),
        .odin => return odin_vocabulary(source, tokens),
        .python => return python_vocabulary(source, tokens),
        .zig => {},
        else => return,
    }

    for (tokens) |*token| {
        assert(token.offset + token.length <= source.len);

        const text = source[token.offset..][0..token.length];

        token.kind = zig_kind(&.{ .source = source, .text = text }, token.*);
    }
}

fn kind_at(classified: *const Classified, offset: u32) ?Token.Kind {
    assert(classified.count <= token_count_test);

    for (classified.slice()) |token| {
        if (token.offset == offset) return token.kind;
    }

    return null;
}

fn kinds_of(language: Language, source: []const u8, words: []const []const u8) ![8]Token.Kind {
    assert(language == .odin or language == .python or language == .zig);
    assert(source.len > 0);
    assert(words.len > 0);
    assert(words.len <= 8);

    const classified = try Classified.of(language, source);
    var kinds: [8]Token.Kind = @splat(.newline);

    for (words, 0..) |word, index| {
        for (classified.slice()) |token| {
            if (!std.mem.eql(u8, source[token.offset..][0..token.length], word)) continue;

            kinds[index] = token.kind;

            break;
        }
    }

    return kinds;
}

test "a python assertion is named by its word or by its receiver" {
    const source = "assert_equal(a)\nself.assertTrue(b)\nself.failUnless(c)\nassertFalse(d)\n" ++
        "that.assertIn(e)\nmatch value:\n    case 1:\n        pass\nre.match(f)\n";

    const kinds = try kinds_of(.python, source, &.{
        "assert_equal",
        "assertTrue",
        "failUnless",
        "assertFalse",
        "assertIn",
        "match",
    });

    try std.testing.expect(kinds[0].eql(.{ .keyword = .assert }));
    try std.testing.expect(kinds[1].eql(.{ .keyword = .assert }));
    try std.testing.expect(kinds[2].eql(.{ .keyword = .assert }));
    try std.testing.expect(kinds[3].eql(.identifier));
    try std.testing.expect(kinds[4].eql(.identifier));
    try std.testing.expect(kinds[5].eql(.{ .keyword = .match }));
}

const Classified = struct {
    count: u32,
    held: [token_count_test]Token,

    fn of(language: Language, source: []const u8) !Classified {
        const classified_languages = [_]Language{
            .go,
            .javascript,
            .odin,
            .python,
            .typescript,
            .zig,
        };

        assert(std.mem.findScalar(Language, &classified_languages, language) != null);
        assert(source.len > 0);
        assert(source.len <= std.math.maxInt(u32));

        var tokens: scylla.Tokens = try .init(std.testing.allocator, token_count_test);
        defer tokens.deinit(std.testing.allocator);

        try tokens.lex(.of(language), source);

        var classified: Classified = .{ .count = tokens.count(), .held = undefined };

        @memcpy(classified.held[0..classified.count], tokens.slice());
        vocabulary(language, source, classified.held[0..classified.count]);

        return classified;
    }

    fn slice(classified: *const Classified) []const Token {
        return classified.held[0..classified.count];
    }
};

const token_count_test: u32 = 512;

test "a python function or class declared with an assertion's name is no assertion" {
    const source = "def assert_equal(a, b):\n    pass\n\n\nclass assert_type(object):\n" ++
        "    pass\n\n\nassert_same(a)\n";

    const kinds = try kinds_of(.python, source, &.{ "assert_equal", "assert_type", "assert_same" });

    try std.testing.expect(kinds[0].eql(.identifier));
    try std.testing.expect(kinds[1].eql(.identifier));
    try std.testing.expect(kinds[2].eql(.{ .keyword = .assert }));
}

test "a python receiver call is an assertion only in unittest's spelling" {
    const source = "self.assertEqual(a)\nself.failUnless(b)\nself.fail(c)\n" ++
        "self.fail_login(d)\nself.failureException(e)\nself.asserted(f)\n";

    const kinds = try kinds_of(.python, source, &.{
        "assertEqual",
        "failUnless",
        "fail",
        "fail_login",
        "failureException",
        "asserted",
    });

    try std.testing.expect(kinds[0].eql(.{ .keyword = .assert }));
    try std.testing.expect(kinds[1].eql(.{ .keyword = .assert }));
    try std.testing.expect(kinds[2].eql(.{ .keyword = .assert }));
    try std.testing.expect(kinds[3].eql(.identifier));
    try std.testing.expect(kinds[4].eql(.identifier));
    try std.testing.expect(kinds[5].eql(.identifier));
}

test "a python match that opens a continuation line is a name" {
    const source = "check(\n    match=pattern,\n)\nmatch value:  # dispatch\n    case 1:\n" ++
        "        pass\n";

    const kinds = try kinds_of(.python, source, &.{"match"});
    const classified = try Classified.of(.python, source);
    var keywords: u32 = 0;

    for (classified.slice()) |token| {
        if (token.kind.eql(.{ .keyword = .match })) keywords += 1;
    }

    try std.testing.expect(kinds[0].eql(.identifier));
    try std.testing.expectEqual(@as(u32, 1), keywords);
}

test "a python fail the file declares is its own method rather than unittest's" {
    const source = "class Checker:\n    def fail(self, message, context):\n" ++
        "        self.errors.append(message)\n\n    def check(self, node):\n" ++
        "        self.fail(\"bad\", node)\n        self.assertValid(node)\n";

    const kinds = try kinds_of(.python, source, &.{"assertValid"});
    const classified = try Classified.of(.python, source);
    var asserted: u32 = 0;

    for (classified.slice()) |token| {
        if (token.kind.eql(.{ .keyword = .assert })) asserted += 1;
    }

    try std.testing.expect(kinds[0].eql(.{ .keyword = .assert }));
    try std.testing.expectEqual(@as(u32, 1), asserted);
}

test "a zig assertion, expectation, import and prong else keep their lint kinds" {
    const source = "const std = @import(\"std\");\nfn f(x: u8) void {\n    assert(x > 0);\n" ++
        "    try std.testing.expectEqual(1, x);\n    switch (x) {\n        else => {},\n    }\n}\n";

    const kinds = try kinds_of(.zig, source, &.{ "@import", "assert", "expectEqual", "else" });

    try std.testing.expect(kinds[0].eql(.{ .keyword = .import }));
    try std.testing.expect(kinds[1].eql(.{ .keyword = .assert }));
    try std.testing.expect(kinds[2].eql(.{ .keyword = .assert }));
    try std.testing.expect(kinds[3].eql(.{ .keyword = .other }));
}

test "a zig assertion named without a call is no assertion" {
    const source = "fn f(x: u8) !void {\n    const assert = std.debug.assert;\n" ++
        "    const expect = std.testing.expect;\n    assert(x > 0);\n    try expect(x < 9);\n" ++
        "    try std.testing.expectEqual(1, x);\n}\n";

    const classified = try Classified.of(.zig, source);
    var asserted: u32 = 0;

    for (classified.slice()) |token| {
        if (token.kind.eql(.{ .keyword = .assert })) asserted += 1;
    }

    try std.testing.expectEqual(@as(u32, 2), asserted);
}

test "a zig expectation called through a file alias is found by its call" {
    const source = "const expect = std.testing.expect;\nfn f(x: u8) !void {\n" ++
        "    try expect(x > 0);\n}\n";

    const classified = try Classified.of(.zig, source);
    var aliases: ExpectationAliases = .of(.zig, source, .empty);
    var aliased: u32 = 0;

    for (classified.slice()) |token| {
        if (aliases.calls(token)) aliased += 1;
    }

    try std.testing.expectEqual(@as(u32, 1), aliased);
}

test "a zig assertion called through a renamed alias is found by its call" {
    const source = "const std = @import(\"std\");\nconst debug = std.debug;\n" ++
        "const check = std.debug.assert;\nconst verify = debug.assert;\n" ++
        "pub const same = std.testing.expectEqual;\nconst plain = validate;\n\n" ++
        "fn validate(condition: bool) void {\n    _ = condition;\n}\n\nfn f(x: u8) !void {\n" ++
        "    check(x > 0);\n    verify(x > 0);\n    try same(1, x);\n    plain(x > 0);\n}\n";

    const unaliased = "const plain = validate;\n\nfn validate(condition: bool) void {\n" ++
        "    _ = condition;\n}\n\nfn f(x: u8) void {\n    plain(x > 0);\n}\n";

    const classified = try Classified.of(.zig, source);
    const plain = try Classified.of(.zig, unaliased);
    var aliases: ExpectationAliases = .of(.zig, source, .empty);
    var unrelated: ExpectationAliases = .of(.zig, unaliased, .empty);
    var aliased: u32 = 0;
    var called: u32 = 0;

    for (classified.slice()) |token| {
        if (aliases.calls(token)) aliased += 1;
    }

    for (plain.slice()) |token| {
        if (unrelated.calls(token)) called += 1;
    }

    try std.testing.expectEqual(@as(u32, 3), aliased);
    try std.testing.expectEqual(@as(u32, 0), called);

    const target_check = aliases.target_of("check");
    const target_verify = aliases.target_of("verify");
    const target_same = aliases.target_of("same");
    const target_plain = aliases.target_of("plain");

    try std.testing.expectEqualStrings("assert", target_check.?);
    try std.testing.expectEqualStrings("assert", target_verify.?);
    try std.testing.expectEqualStrings("expectEqual", target_same.?);
    try std.testing.expect(target_plain == null);
}

test "an odin loop, procedure and assertion keep their lint kinds" {
    const source = "run :: proc(v: bool) {\n\tensure(v)\n\tfor {\n\t}\n" ++
        "\tcallback := call(proc() {})\n}\n";

    const kinds = try kinds_of(.odin, source, &.{ "proc", "ensure", "for" });

    try std.testing.expect(kinds[0].eql(.{ .keyword = .function }));
    try std.testing.expect(kinds[1].eql(.{ .keyword = .assert }));
    try std.testing.expect(kinds[2].eql(.{ .keyword = .loop_unbounded }));
}

test "a python format string field keeps the kinds of its expression" {
    const source = "value = f\"a{eval(s)!r:>{width}}b{d['k']=}\" + t\"{(lambda: 1)}\"\n";
    const classified = try Classified.of(.python, source);
    const expressions = [_]u32{ 12, 16, 17, 18, 24, 33, 34, 38, 48, 49, 55, 57, 58 };

    const literals = [_]u32{
        8,
        10,
        11,
        19,
        20,
        21,
        22,
        23,
        29,
        30,
        31,
        32,
        35,
        39,
        40,
        41,
        45,
        47,
        59,
        60,
    };

    for (expressions) |offset| {
        const kind = kind_at(&classified, offset) orelse return error.TestUnexpectedResult;

        try std.testing.expect(!kind.eql(.string));
    }

    for (literals) |offset| {
        const kind = kind_at(&classified, offset) orelse return error.TestUnexpectedResult;

        try std.testing.expect(kind.eql(.string));
    }
}

test "a javascript template substitution keeps the kinds of its expression" {
    const source = "const t = `a${eval(s) + `b${{ k: 1 }.k}`}c${(x) => x}`;\n";
    const classified = try Classified.of(.javascript, source);
    const literals = [_]u32{ 10, 11, 12, 24, 25, 26, 38, 39, 40, 41, 42, 52, 53 };

    const expressions = [_]u32{
        14,
        18,
        19,
        20,
        22,
        28,
        30,
        31,
        33,
        35,
        36,
        37,
        44,
        45,
        46,
        48,
        51,
    };

    for (expressions) |offset| {
        const kind = kind_at(&classified, offset) orelse return error.TestUnexpectedResult;

        try std.testing.expect(!kind.eql(.string));
    }

    for (literals) |offset| {
        const kind = kind_at(&classified, offset) orelse return error.TestUnexpectedResult;

        try std.testing.expect(kind.eql(.string));
    }
}

test "typing assert_type calls are not python assertions while custom helpers still are" {
    const ignored = [_][]const u8{
        "import typing\n\ndef f(x):\n    typing.assert_type(x, int)\n",
        "import typing_extensions\n\ndef f(x):\n    typing_extensions.assert_type(x, int)\n",
        "import typing as t\n\ndef f(x):\n    t.assert_type(x, int)\n",
        "import typing_extensions as te\n\ndef f(x):\n    te.assert_type(x, int)\n",
        "from typing import assert_type\n\ndef f(x):\n    assert_type(x, int)\n",
        "from typing_extensions import assert_type\n\ndef f(x):\n    assert_type(x, int)\n",
        "from typing import assert_type as at\n\ndef f(x):\n    at(x, int)\n",
        "from typing import assert_type as assert_checked\n\ndef f(x):\n" ++
            "    assert_checked(x, int)\n",
        "from typing import *\n\ndef f(x):\n    assert_type(x, int)\n",
    };

    const asserted = [_][]const u8{
        "def assert_type(value, kind):\n    if not isinstance(value, kind):\n        raise\n\n" ++
            "def f(x):\n    assert_type(x, int)\n",
        "from mymod import assert_type\n\ndef f(x):\n    assert_type(x, int)\n",
        "from .typing import assert_type\n\ndef f(x):\n    assert_type(x, int)\n",
        "import mymod as typing\n\ndef f(x):\n    typing.assert_type(x, int)\n",
        "from typing import assert_type\n\ndef f(assert_type, x):\n    assert_type(x, int)\n",
        "from typing import assert_type\n\ndef f(x):\n    def assert_type(v, t):\n" ++
            "        raise ValueError(v, t)\n    assert_type(x, int)\n",
    };

    for (ignored) |source| {
        const classified = try Classified.of(.python, source);

        for (classified.slice()) |token| {
            try std.testing.expect(!token.kind.eql(.{ .keyword = .assert }));
        }
    }

    for (asserted) |source| {
        const classified = try Classified.of(.python, source);
        var count: u32 = 0;

        for (classified.slice()) |token| {
            if (token.kind.eql(.{ .keyword = .assert })) count += 1;
        }

        try std.testing.expectEqual(@as(u32, 1), count);
    }
}

test "go testify instances and suite receivers classify assertion methods without counting New" {
    const source =
        \\package demo
        \\
        \\import (
        \\    "testing"
        \\    "github.com/stretchr/testify/assert"
        \\    "github.com/stretchr/testify/require"
        \\    "github.com/stretchr/testify/suite"
        \\)
        \\
        \\type BaseSuite struct {
        \\    suite.Suite
        \\}
        \\
        \\type ChildSuite struct {
        \\    *BaseSuite
        \\}
        \\
        \\type Plain struct{}
        \\
        \\func TestInstances(t *testing.T, f *File) {
        \\    a := assert.New(t)
        \\    r := require.New(t)
        \\    a.NoError(f.Close())
        \\    r.Equal(1, 2)
        \\    assert.New(t).True(true)
        \\    if true {
        \\        a := Plain{}
        \\        a.NoError(f.Close())
        \\    }
        \\    a.NoErrorf(f.Close(), "err")
        \\}
        \\
        \\func TestShadowed(t *testing.T, f *File) {
        \\    assert := assert.New(t)
        \\    assert.NoError(f.Close())
        \\}
        \\
        \\func (s *ChildSuite) TestSuite(f *File) {
        \\    s.NoError(f.Close())
        \\    s.Require().NoError(f.Close())
        \\    s.Assert().True(true)
        \\    s.Run("sub", func() {})
        \\    _ = s.T()
        \\}
        \\
        \\func (p *Plain) TestPlain(f *File) {
        \\    p.NoError(f.Close())
        \\}
        \\
    ;

    const classified = try Classified.of(.go, source);
    var names: [16][]const u8 = undefined;
    var count: u32 = 0;

    for (classified.slice()) |token| {
        if (!token.kind.eql(.{ .keyword = .assert })) continue;

        names[count] = source[token.offset..][0..token.length];
        count += 1;
    }

    try std.testing.expectEqual(@as(u32, 8), count);
    try std.testing.expectEqualStrings("NoError", names[0]);
    try std.testing.expectEqualStrings("Equal", names[1]);
    try std.testing.expectEqualStrings("True", names[2]);
    try std.testing.expectEqualStrings("NoErrorf", names[3]);
    try std.testing.expectEqualStrings("NoError", names[4]);
    try std.testing.expectEqualStrings("NoError", names[5]);
    try std.testing.expectEqualStrings("NoError", names[6]);
    try std.testing.expectEqualStrings("True", names[7]);
}

test "go custom assert packages keep assertion tokens while renamed non-assert imports do not" {
    const custom =
        \\package demo
        \\
        \\import (
        \\    "testing"
        \\    "github.com/tigerbeetle/tigerbeetle-go/assert"
        \\)
        \\
        \\func TestCustom(t *testing.T) {
        \\    assert.Equal(t, 1, 1)
        \\    assert.True(t, true)
        \\}
        \\
    ;

    const renamed =
        \\package demo
        \\
        \\import assert "net/http"
        \\
        \\func Fetch() {
        \\    _, _ = assert.Get("https://example.com")
        \\}
        \\
    ;

    const custom_classified = try Classified.of(.go, custom);
    var custom_count: u32 = 0;

    for (custom_classified.slice()) |token| {
        if (token.kind.eql(.{ .keyword = .assert })) custom_count += 1;
    }

    const renamed_classified = try Classified.of(.go, renamed);
    var renamed_count: u32 = 0;

    for (renamed_classified.slice()) |token| {
        if (token.kind.eql(.{ .keyword = .assert })) renamed_count += 1;
    }

    try std.testing.expectEqual(@as(u32, 2), custom_count);
    try std.testing.expectEqual(@as(u32, 0), renamed_count);
}

test "odin assertion directives, builtins, and testing helpers classify as assertions" {
    const source =
        \\package demo
        \\
        \\import t "core:testing"
        \\import f "core:fmt"
        \\import "core:log"
        \\
        \\#assert(size_of(u64) == 8)
        \\
        \\check :: proc(ctx: ^t.T, ok: bool, a: int, b: int) {
        \\    assertf(ok, "bad")
        \\    ensuref(ok, "bad")
        \\    assert_contextless(ok)
        \\    ensure_contextless(ok)
        \\    t.expect(ctx, ok)
        \\    t.expectf(ctx, ok, "bad")
        \\    t.expect_value(ctx, a, b)
        \\    f.assertf(ok, "bad")
        \\    log.ensuref(ok, "bad")
        \\    other.expect(ctx, ok)
        \\    unreachable()
        \\}
        \\
    ;

    const classified = try Classified.of(.odin, source);
    var count: u32 = 0;

    for (classified.slice()) |token| {
        if (token.kind.eql(.{ .keyword = .assert })) count += 1;
    }

    try std.testing.expectEqual(@as(u32, 11), count);
}

test "odin log assertions classify as assertions and fmt spells only its formatted forms" {
    const source =
        \\package demo
        \\
        \\import "core:fmt"
        \\import "core:log"
        \\import journal "core:log"
        \\
        \\check :: proc(ok: bool) {
        \\    log.assert(ok)
        \\    log.assertf(ok, "bad")
        \\    log.ensure(ok)
        \\    log.ensuref(ok, "bad")
        \\    journal.assert(ok, "bad")
        \\    journal.ensure(ok, "bad")
        \\    fmt.assertf(ok, "bad")
        \\    fmt.ensuref(ok, "bad")
        \\    log.info(ok)
        \\    fmt.println(ok)
        \\}
        \\
    ;

    const classified = try Classified.of(.odin, source);
    var count: u32 = 0;

    for (classified.slice()) |token| {
        if (token.kind.eql(.{ .keyword = .assert })) count += 1;
    }

    try std.testing.expectEqual(@as(u32, 8), count);
}

test "odin bare for before a do body classifies as loop_unbounded" {
    const source = "package p\n\nwork :: proc() {}\n\nmain :: proc() {\n    for do work()\n" ++
        "    for /* c */ do work()\n    for i in 0..<3 do work()\n    for false do work()\n}\n";

    const classified = try Classified.of(.odin, source);
    var unbounded: u32 = 0;
    var bounded: u32 = 0;

    for (classified.slice()) |token| {
        if (token.kind.eql(.{ .keyword = .loop_unbounded })) unbounded += 1;
        if (token.kind.eql(.{ .keyword = .loop })) bounded += 1;
    }

    try std.testing.expectEqual(@as(u32, 2), unbounded);
    try std.testing.expectEqual(@as(u32, 2), bounded);
}

test "odin bare for separated by comments classifies as loop_unbounded" {
    const source = "package p\n\nf :: proc() {\n    for /* c */ {\n    }\n" ++
        "    for // c\n    {\n    }\n    for x {\n    }\n}\n";

    const classified = try Classified.of(.odin, source);
    var unbounded: u32 = 0;
    var bounded: u32 = 0;

    for (classified.slice()) |token| {
        if (token.kind.eql(.{ .keyword = .loop_unbounded })) unbounded += 1;
        if (token.kind.eql(.{ .keyword = .loop })) bounded += 1;
    }

    try std.testing.expectEqual(@as(u32, 2), unbounded);
    try std.testing.expectEqual(@as(u32, 1), bounded);
}
