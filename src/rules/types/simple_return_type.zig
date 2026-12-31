const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const naming = @import("../naming.zig");
const safety = @import("../safety.zig");
const scan = scylla.scan;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const types = @import("../types.zig");
const Context = @import("../context.zig");
const Frame = @import("../frame.zig");
const JavascriptView = scylla.javascript.View;
const Language = scylla.Language;
const PythonImport = scylla.python.Import;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;
const ZigKind = scylla.zig.Kind;
const is_identifier_part = scan.is_identifier_part;

const Bracket = enum {
    annotated,
    coroutine,
    fallible,
    grouping,
    literal,
    separate,
    transparent,
    tuple,
};

const PythonAlias = struct {
    kind: PythonAliasKind,
    name: []const u8,
};

const PythonAliasKind = enum {
    annotated,
    coroutine,
    literal,
    optional,
    transparent,
    tuple,
};

const PythonAliases = struct {
    count: u32,
    entries: [python_alias_count_max]PythonAlias,

    const empty: PythonAliases = .{
        .count = 0,
        .entries = undefined,
    };

    fn add(aliases: *PythonAliases, name: []const u8, kind: PythonAliasKind) void {
        assert(name.len > 0);
        assert(aliases.count <= python_alias_count_max);

        if (python_typing_target_kind(name) != null) return;
        if (aliases.find(name) != null) return;
        if (aliases.count == python_alias_count_max) return;

        aliases.entries[aliases.count] = .{ .kind = kind, .name = name };
        aliases.count += 1;
    }

    fn collect(context: *const Context) PythonAliases {
        assert(context.source.len <= std.math.maxInt(u32));

        var aliases: PythonAliases = .empty;
        if (context.front.language != .python) return aliases;

        aliases.collect_imports(context);
        aliases.collect_assignments(context);

        assert(aliases.count <= python_alias_count_max);

        return aliases;
    }

    fn collect_assignments(aliases: *PythonAliases, context: *const Context) void {
        assert(context.front.language == .python);
        assert(aliases.count <= python_alias_count_max);

        var declarations = context.views(.declaration);

        for (0..declarations.remaining) |_| {
            const view = declarations.next() orelse break;
            if (context.function_at(view.span().offset) != null) continue;

            const declaration = view.as_declaration() orelse continue;
            const named = declaration.name_token() orelse continue;
            const value = declaration.value() orelse continue;
            const target = python_resolved_typing_target(context, value.span()) orelse continue;
            const kind = python_typing_target_kind(target) orelse continue;

            aliases.add(context.front_text(named), kind);
        }
    }

    fn collect_imports(aliases: *PythonAliases, context: *const Context) void {
        assert(context.front.language == .python);
        assert(aliases.count <= python_alias_count_max);

        var imports = context.views(.import);

        for (0..imports.remaining) |_| {
            const view = imports.next() orelse break;
            if (view != .python) continue;

            const held = view.python.as_import() orelse continue;
            if (held.view.kind() != .import_from) continue;
            if (held.level() != 0) continue;

            const abc_only = python_import_from_module_kind(context, held) orelse continue;

            aliases.collect_import_aliases(context, held, abc_only);
        }
    }

    fn collect_import_aliases(
        aliases: *PythonAliases,
        context: *const Context,
        held: PythonImport,
        abc_only: bool,
    ) void {
        assert(held.view.kind() == .import_from);
        assert(aliases.count <= python_alias_count_max);

        var list = held.aliases();

        for (0..list.remaining) |_| {
            const alias = list.next() orelse break;
            const bound = alias.asname_token() orelse continue;
            var identifiers = alias.view.positions_of(.identifier);
            const first = identifiers.next() orelse continue;
            const original = context.front_text(first);

            if (abc_only) {
                if (!scan.word_in(&python_abc_targets, original)) continue;
            }

            const kind = python_typing_target_kind(original) orelse continue;

            aliases.add(context.front_text(bound), kind);
        }
    }

    fn find(aliases: *const PythonAliases, name: []const u8) ?PythonAliasKind {
        assert(name.len > 0);
        assert(aliases.count <= python_alias_count_max);

        for (aliases.entries[0..aliases.count]) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.kind;
        }

        return null;
    }

    fn match_at(aliases: *const PythonAliases, text: []const u8, offset: u32) ?PythonAlias {
        assert(offset < text.len);
        assert(aliases.count <= python_alias_count_max);

        if (aliases.count == 0) return null;
        if (offset > 0) {
            if (is_identifier_part(text[offset - 1])) return null;
            if (preceded_by_dot_text(text, offset)) return null;
        }

        const rest = text[offset..];

        for (aliases.entries[0..aliases.count]) |entry| {
            if (rest.len <= entry.name.len) continue;
            if (!std.mem.startsWith(u8, rest, entry.name)) continue;
            if (rest[entry.name.len] != '[') continue;
            return entry;
        }

        return null;
    }
};

const ScanFrame = struct {
    alias_index: ?u32,
    is_outer: bool,
    offset: u32,
    scratch_mark: u32,
    text: []const u8,
};

const TypeAlias = struct {
    body: []const u8,
    name: []const u8,
    parameter_count: u8,
    parameter_default_nodes: [alias_parameter_count_max]u32,
    parameter_defaults: [alias_parameter_count_max][]const u8,
    parameter_names: [alias_parameter_count_max][]const u8,
    scope: Span,
    ts_node: u32,
};

const TypeAliases = struct {
    count: u32,
    entries: [type_alias_count_max]TypeAlias,

    fn init_empty(aliases: *TypeAliases) void {
        aliases.count = 0;

        assert(aliases.count == 0);
    }

    fn add(aliases: *TypeAliases, entry: *const TypeAlias) void {
        assert(entry.name.len > 0);
        assert(aliases.count <= type_alias_count_max);

        if (aliases.count >= type_alias_count_max) return;

        aliases.entries[aliases.count] = entry.*;
        aliases.count += 1;
    }

    fn collect(
        aliases: *TypeAliases,
        context: *const Context,
        python_aliases: *const PythonAliases,
    ) void {
        assert(context.source.len <= std.math.maxInt(u32));
        assert(python_aliases.count <= python_alias_count_max);

        aliases.init_empty();

        switch (context.front.language) {
            .go => aliases.collect_go(context),
            .odin => aliases.collect_odin(context),
            .python => aliases.collect_python(context, python_aliases),
            .rust => aliases.collect_rust(context),
            .typescript => aliases.collect_typescript(context),
            .zig => aliases.collect_zig(context),
            .css, .javascript, .markup => {},
        }

        assert(aliases.count <= type_alias_count_max);
    }

    fn find_index(aliases: *const TypeAliases, name: []const u8, offset: u32) ?u32 {
        assert(name.len > 0);
        assert(aliases.count <= type_alias_count_max);

        var best: ?u32 = null;
        var best_length: u32 = std.math.maxInt(u32);

        for (aliases.entries[0..aliases.count], 0..) |*entry, position| {
            if (!std.mem.eql(u8, entry.name, name)) continue;

            const scope: Span = entry.scope;
            if (!scope.contains(offset)) continue;
            if (scope.length > best_length) continue;

            best = @intCast(position);
            best_length = scope.length;
        }

        if (best) |position| assert(position < aliases.count);

        return best;
    }

    fn collect_go(aliases: *TypeAliases, context: *const Context) void {
        assert(context.front.language == .go);
        assert(aliases.count == 0);

        var structs = context.views(.@"struct");

        for (0..structs.remaining) |_| {
            const view = structs.next() orelse break;
            if (view.go.kind() != .type_spec) continue;

            const specification = view.go.as_specification() orelse continue;
            const name_view = view.go.child_first() orelse continue;
            if (name_view.kind() != .ident) continue;

            const rhs = specification.type_spelled() orelse continue;
            const body = scan.trim_ascii(rhs.text(context.source));
            if (body.len == 0) continue;
            if (body.len > alias_body_bytes_max) continue;

            var entry = empty_type_alias(
                &.{ .body = body, .name = name_view.text(context.source) },
                go_alias_scope(context, view),
            );

            aliases.add(&entry);
        }
    }

    fn collect_odin(aliases: *TypeAliases, context: *const Context) void {
        assert(context.front.language == .odin);
        assert(aliases.count == 0);

        var declarations = context.views(.declaration);

        for (0..declarations.remaining) |_| {
            const view = declarations.next() orelse break;
            if (view.odin.kind() != .const_declaration) continue;

            const declaration = view.odin.as_declaration() orelse continue;
            var names = declaration.names();
            const first = names.next() orelse continue;
            if (names.next() != null) continue;

            const value = declaration.value() orelse continue;
            const body = scan.trim_ascii(value.text(context.source));
            if (!alias_body_is_type(body)) continue;

            const scope = enclosing_scope_span(context, view);

            var entry = empty_type_alias(
                &.{ .body = body, .name = first.text(context.source) },
                scope,
            );

            aliases.add(&entry);
        }
    }

    fn collect_python(
        aliases: *TypeAliases,
        context: *const Context,
        python_aliases: *const PythonAliases,
    ) void {
        assert(context.front.language == .python);
        assert(aliases.count == 0);

        var declarations = context.views(.declaration);

        for (0..declarations.remaining) |_| {
            const view = declarations.next() orelse break;
            if (context.function_at(view.span().offset) != null) continue;

            if (view.python.kind() == .type_alias) {
                aliases.collect_python_type_alias(context, view);

                continue;
            }

            if (view.python.kind() != .assign) {
                if (view.python.kind() != .ann_assign) continue;
            }

            const declaration = view.as_declaration() orelse continue;
            const named = declaration.name_token() orelse continue;
            const name = context.front_text(named);
            if (python_typing_target_kind(name) != null) continue;
            if (python_aliases.find(name) != null) continue;

            const value = declaration.value() orelse continue;
            const body = scan.trim_ascii(value.text(context.source));
            if (body.len == 0) continue;
            if (body.len > alias_body_bytes_max) continue;

            var entry = empty_type_alias(
                &.{ .body = body, .name = name },
                python_scope_span(context, view),
            );

            aliases.add(&entry);
        }
    }

    fn collect_python_type_alias(
        aliases: *TypeAliases,
        context: *const Context,
        view: View,
    ) void {
        assert(view.python.kind() == .type_alias);
        assert(aliases.count <= type_alias_count_max);

        const name_view = view.python.child_first_of(.name_node) orelse return;
        const equal = view.python.token_first(.equal) orelse return;
        const rhs = child_after_python_token(view.python, equal) orelse return;
        const body = scan.trim_ascii(rhs.text(context.source));
        if (body.len == 0) return;
        if (body.len > alias_body_bytes_max) return;

        var entry = empty_type_alias(
            &.{ .body = body, .name = name_view.text(context.source) },
            python_scope_span(context, view),
        );

        if (view.python.child_first_of(.type_params)) |parameters_view| {
            var parameters = parameters_view.children_of(.type_var);

            for (0..parameters.remaining) |_| {
                const parameter = parameters.next() orelse break;
                if (entry.parameter_count >= alias_parameter_count_max) break;

                const ident = parameter.token_first(.identifier) orelse continue;
                const slot = entry.parameter_count;

                entry.parameter_names[slot] = parameter.token_at(ident).text(context.source);

                if (parameter.token_first(.equal)) |parameter_eq| {
                    if (child_after_python_token(parameter, parameter_eq)) |default_view| {
                        entry.parameter_defaults[slot] = scan.trim_ascii(
                            default_view.text(context.source),
                        );
                    }
                }

                entry.parameter_count += 1;
            }
        }

        aliases.add(&entry);
    }

    fn collect_rust(aliases: *TypeAliases, context: *const Context) void {
        assert(context.front.language == .rust);
        assert(aliases.count == 0);

        var declarations = context.views(.declaration);

        for (0..declarations.remaining) |_| {
            const view = declarations.next() orelse break;

            switch (view.rust.kind()) {
                .impl_item_type, .item_type => {},
                else => continue,
            }

            const name_view = view.rust.child_first_of(.ident) orelse continue;
            const equal = view.rust.token_first(.equal) orelse continue;
            const rhs = child_after_rust_token(view.rust, equal) orelse continue;
            const body = scan.trim_ascii(rhs.text(context.source));
            if (body.len == 0) continue;
            if (body.len > alias_body_bytes_max) continue;

            var entry = empty_type_alias(
                &.{ .body = body, .name = scan.trim_ascii(name_view.text(context.source)) },
                enclosing_scope_span(context, view),
            );

            collect_rust_alias_parameters(context, view.rust, &entry);
            aliases.add(&entry);
        }
    }

    fn collect_typescript(aliases: *TypeAliases, context: *const Context) void {
        assert(context.front.language == .typescript);
        assert(aliases.count == 0);

        var declarations = context.views(.declaration);

        for (0..declarations.remaining) |_| {
            const view = declarations.next() orelse break;
            if (view.javascript.kind() != .type_alias_declaration) continue;

            const name_view = view.javascript.child_first_of(.type_identifier) orelse continue;
            const equal = view.javascript.token_first(.equal) orelse continue;
            const rhs = child_after_javascript_token(view.javascript, equal) orelse continue;

            var entry = empty_type_alias(
                &.{ .body = "", .name = name_view.text(context.source) },
                enclosing_scope_span(context, view),
            );

            entry.ts_node = rhs.index();
            collect_typescript_alias_parameters(context, view.javascript, &entry);
            aliases.add(&entry);
        }
    }

    fn collect_zig(aliases: *TypeAliases, context: *const Context) void {
        assert(context.front.language == .zig);
        assert(aliases.count == 0);

        var declarations = context.views(.declaration);

        for (0..declarations.remaining) |_| {
            const view = declarations.next() orelse break;
            if (view.zig.kind() != .var_decl) continue;

            const declaration = view.zig.as_declaration() orelse continue;
            if (declaration.is_mutable()) continue;

            const name_token = declaration.name_token() orelse continue;
            const value = declaration.value() orelse continue;
            if (value.kind() == .builtin_call) continue;

            const body = scan.trim_ascii(value.text(context.source));
            if (!alias_body_is_type(body)) continue;

            var entry = empty_type_alias(
                &.{ .body = body, .name = context.front_text(name_token) },
                enclosing_scope_span(context, view),
            );

            aliases.add(&entry);
        }
    }
};

const TsBinding = struct {
    active_mask: u64,
    environment: u16,
    name: []const u8,
    node: u32,
};

const TsEnvFrame = struct {
    binding_count: u8,
    bindings: [alias_parameter_count_max]TsBinding,
};

const TsEnvPool = struct {
    count: u16,
    frames: [ts_environment_frame_max]TsEnvFrame,

    fn lookup(pool: *const TsEnvPool, environment: u16, name: []const u8) ?TsBinding {
        assert(pool.count <= ts_environment_frame_max);
        assert(environment <= pool.count);
        assert(name.len > 0);

        if (environment == 0) return null;

        const frame = &pool.frames[environment - 1];

        for (frame.bindings[0..frame.binding_count]) |binding| {
            if (std.mem.eql(u8, binding.name, name)) return binding;
        }

        return null;
    }

    fn push_alias(
        pool: *TsEnvPool,
        alias: *const TypeAlias,
        arguments: JavascriptView,
        caller: struct { active_mask: u64, environment: u16 },
    ) ?u16 {
        assert(pool.count <= ts_environment_frame_max);
        assert(caller.environment <= pool.count);
        assert(alias.parameter_count <= alias_parameter_count_max);

        if (pool.count >= ts_environment_frame_max) return null;

        var frame: TsEnvFrame = .{ .binding_count = 0, .bindings = undefined };
        var argument_views = arguments.children();

        for (0..alias.parameter_count) |slot| {
            const argument_node = if (argument_views.next()) |held|
                held.index()
            else
                alias.parameter_default_nodes[slot];

            if (argument_node == node_none) continue;

            frame.bindings[frame.binding_count] = .{
                .active_mask = caller.active_mask,
                .environment = caller.environment,
                .name = alias.parameter_names[slot],
                .node = argument_node,
            };

            frame.binding_count += 1;
        }

        pool.frames[pool.count] = frame;
        pool.count += 1;

        return pool.count;
    }
};

const Stack = struct {
    along: [return_type_depth_max]u32,
    argument_index: [return_type_depth_max]u32,
    base: [return_type_depth_max]u32,
    brackets: [return_type_depth_max]Bracket,
    branch_bases: [return_type_depth_max]u32,
    branch_carried: [return_type_depth_max]u32,
    branch_depth: u32,
    carried: [return_type_depth_max]u32,
    deepest: u32,
    depth: u32,
    peak: [return_type_depth_max]u32,

    const empty: Stack = .{
        .along = @splat(0),
        .argument_index = @splat(0),
        .base = @splat(0),
        .brackets = @splat(.separate),
        .branch_bases = @splat(0),
        .branch_carried = @splat(0),
        .branch_depth = 0,
        .carried = @splat(0),
        .deepest = 0,
        .depth = 0,
        .peak = @splat(0),
    };

    fn ascend(stack: *Stack) Bracket {
        assert(stack.depth < return_type_depth_max);

        if (stack.depth == 0) return .separate;

        const closing = stack.brackets[stack.depth];
        const child_along = stack.along[stack.depth];
        const child_base = stack.base[stack.depth];
        const child_carried = stack.carried[stack.depth];
        const child_peak = stack.peak[stack.depth];
        const closed_argument = stack.argument_index[stack.depth];

        stack.depth -= 1;

        assert(stack.depth < return_type_depth_max - 1);

        const closes_a_type = closing == .tuple or (closing == .grouping and closed_argument > 0);

        if (closes_a_type) {
            const inner = @max(child_along + child_carried, child_peak);
            const extra = inner -| child_base;

            stack.carried[stack.depth] = @max(stack.carried[stack.depth], extra);
            stack.record_live();

            return closing;
        }

        const propagates = switch (closing) {
            .annotated, .grouping, .transparent => true,
            .coroutine => closed_argument >= 2,
            .fallible, .literal, .separate => false,
            .tuple => unreachable,
        };

        if (propagates) {
            stack.along[stack.depth] = @max(stack.along[stack.depth], child_along);
            stack.carried[stack.depth] = @max(stack.carried[stack.depth], child_carried);
            stack.record_live();
        }

        return closing;
    }

    fn descend(stack: *Stack, base_along: u32, bracket: Bracket) void {
        assert(stack.depth < return_type_depth_max);
        assert(base_along <= stack.deepest);

        if (stack.depth + 1 >= return_type_depth_max) return;

        stack.depth += 1;
        stack.argument_index[stack.depth] = 0;
        stack.base[stack.depth] = base_along;
        stack.along[stack.depth] = if (bracket == .coroutine) 0 else base_along;
        stack.carried[stack.depth] = 0;
        stack.peak[stack.depth] = stack.along[stack.depth];
        stack.brackets[stack.depth] = bracket;
    }

    fn in_annotated_metadata(stack: *const Stack) bool {
        assert(stack.depth < return_type_depth_max);
        assert(stack.branch_depth <= return_type_depth_max);

        for (1..stack.depth + 1) |level| {
            if (stack.brackets[level] != .annotated) continue;
            if (stack.argument_index[level] >= 1) return true;
        }

        return false;
    }

    fn in_value_position(stack: *const Stack) bool {
        assert(stack.depth < return_type_depth_max);
        assert(stack.branch_depth <= return_type_depth_max);

        for (1..stack.depth + 1) |level| {
            if (stack.brackets[level] == .literal) return true;

            if (stack.brackets[level] == .annotated) {
                if (stack.argument_index[level] >= 1) return true;
            }
        }

        return false;
    }

    fn mark(stack: *Stack) void {
        assert(stack.depth < return_type_depth_max);

        stack.along[stack.depth] += 1;
        stack.record_live();

        assert(stack.deepest >= stack.along[stack.depth]);
    }

    fn pop_branch(stack: *Stack) void {
        assert(stack.depth < return_type_depth_max);
        assert(stack.branch_depth <= return_type_depth_max);

        if (stack.branch_depth == 0) return;

        stack.branch_depth -= 1;
        stack.along[stack.depth] = stack.branch_bases[stack.branch_depth];
        stack.carried[stack.depth] = stack.branch_carried[stack.branch_depth];
    }

    fn push_branch(stack: *Stack) void {
        assert(stack.depth < return_type_depth_max);
        assert(stack.branch_depth <= return_type_depth_max);

        if (stack.branch_depth >= return_type_depth_max) return;

        stack.branch_bases[stack.branch_depth] = stack.along[stack.depth];
        stack.branch_carried[stack.branch_depth] = stack.carried[stack.depth];
        stack.branch_depth += 1;
    }

    fn record_live(stack: *Stack) void {
        assert(stack.depth < return_type_depth_max);

        const live = stack.along[stack.depth] + stack.carried[stack.depth];

        stack.peak[stack.depth] = @max(stack.peak[stack.depth], live);
        stack.deepest = @max(stack.deepest, live);

        assert(stack.deepest >= live);
    }

    fn restart(stack: *Stack) void {
        assert(stack.depth < return_type_depth_max);
        assert(stack.along[stack.depth] <= stack.deepest);

        stack.along[stack.depth] = 0;
        stack.carried[stack.depth] = 0;

        if (stack.depth > 0) stack.brackets[stack.depth] = .separate;
    }

    fn step(stack: *Stack, text: []const u8, offset: u32) void {
        assert(offset < text.len);
        assert(stack.depth < return_type_depth_max);

        const along = stack.along[stack.depth];

        switch (text[offset]) {
            '(' => {
                const call = calls_a_function(text, offset);

                stack.descend(if (call) 0 else along, if (call) .separate else .grouping);
            },
            '{' => stack.descend(if (opens_a_tuple(text, offset)) along else 0, .separate),
            '<', '[' => stack.descend(0, .separate),
            ')', '}' => _ = stack.ascend(),
            '>' => if (!closes_an_arrow(text, offset)) {
                _ = stack.ascend();
            },
            ']' => {
                const closed = stack.ascend();

                if (closed == .separate) {
                    if (continues_a_type(text, offset + 1)) {
                        stack.along[stack.depth] = 0;
                        stack.carried[stack.depth] = 0;
                    }
                }
            },
            ',' => stack.separate(text, offset),
            else => {},
        }
    }

    fn step_metadata(stack: *Stack, byte: u8) void {
        assert(stack.depth < return_type_depth_max);
        assert(stack.in_annotated_metadata());

        switch (byte) {
            '(', '[', '{' => stack.descend(0, .separate),
            ')', ']', '}' => _ = stack.ascend(),
            ',' => stack.argument_index[stack.depth] +|= 1,
            else => {},
        }
    }

    fn separate(stack: *Stack, text: []const u8, offset: u32) void {
        assert(offset < text.len);
        assert(text[offset] == ',');

        const base = stack.base[stack.depth];
        const bracket = stack.brackets[stack.depth];
        const live = stack.along[stack.depth] + stack.carried[stack.depth];

        if (bracket == .fallible) assert(base > 0);

        stack.peak[stack.depth] = @max(stack.peak[stack.depth], live);
        stack.argument_index[stack.depth] +|= 1;

        switch (bracket) {
            .annotated, .transparent => return,
            .coroutine => {
                if (stack.argument_index[stack.depth] > 2) return;

                stack.along[stack.depth] = if (stack.argument_index[stack.depth] == 2)
                    base
                else
                    0;
                stack.carried[stack.depth] = 0;
            },
            .fallible => {
                stack.along[stack.depth] = if (follows_a_lifetime(text, offset))
                    base
                else
                    base - 1;
                stack.carried[stack.depth] = 0;
            },
            .grouping, .literal, .separate, .tuple => {
                stack.along[stack.depth] = base;
                stack.carried[stack.depth] = 0;
            },
        }
    }
};

const Scanner = struct {
    frame_depth: u32,
    frames: [quote_depth_max]ScanFrame,
    scratch: [quote_buffer_max]u8,
    scratch_length: u32,
    stack: Stack,
    token_cursor: u32,

    fn init_in_place(scanner: *Scanner, text: []const u8) void {
        assert(text.len <= std.math.maxInt(u32));

        scanner.frame_depth = 0;
        scanner.frames[0] = .{
            .alias_index = null,
            .is_outer = true,
            .offset = 0,
            .scratch_mark = 0,
            .text = text,
        };
        scanner.scratch_length = 0;
        scanner.stack = .empty;
        scanner.token_cursor = 0;

        assert(scanner.frames[0].offset == 0);
    }

    fn push_frame(scanner: *Scanner, scratch_start: u32) void {
        assert(scanner.frame_depth < quote_depth_max);
        assert(scratch_start <= scanner.scratch_length);
        assert(scanner.scratch_length <= quote_buffer_max);

        if (scanner.scratch_length == scratch_start) return;
        if (scanner.frame_depth + 1 >= quote_depth_max) {
            scanner.scratch_length = scratch_start;

            return;
        }

        scanner.frame_depth += 1;
        scanner.frames[scanner.frame_depth] = .{
            .alias_index = null,
            .is_outer = false,
            .offset = 0,
            .scratch_mark = scratch_start,
            .text = scanner.scratch[scratch_start..scanner.scratch_length],
        };
    }

    fn push_alias_frame(
        scanner: *Scanner,
        text: []const u8,
        options: struct { alias_index: u32, scratch_mark: u32 },
    ) bool {
        assert(scanner.frame_depth < quote_depth_max);
        assert(options.scratch_mark <= scanner.scratch_length);

        if (text.len == 0) return false;
        if (scanner.frame_depth + 1 >= quote_depth_max) {
            scanner.scratch_length = options.scratch_mark;

            return false;
        }

        scanner.frame_depth += 1;
        scanner.frames[scanner.frame_depth] = .{
            .alias_index = options.alias_index,
            .is_outer = false,
            .offset = 0,
            .scratch_mark = options.scratch_mark,
            .text = text,
        };

        return true;
    }

    fn alias_is_active(scanner: *const Scanner, alias_index: u32) bool {
        assert(scanner.frame_depth < quote_depth_max);
        assert(alias_index < type_alias_count_max);

        for (scanner.frames[0 .. scanner.frame_depth + 1]) |frame| {
            if (frame.alias_index == alias_index) return true;
        }

        return false;
    }

    fn alias_text_is_active(scanner: *const Scanner, alias_index: u32, text: []const u8) bool {
        assert(scanner.frame_depth < quote_depth_max);
        assert(alias_index < type_alias_count_max);

        for (scanner.frames[0 .. scanner.frame_depth + 1]) |frame| {
            if (frame.alias_index != alias_index) continue;
            if (std.mem.eql(u8, frame.text, text)) return true;
        }

        return false;
    }

    fn handle_outer_token(
        scanner: *Scanner,
        context: *const Context,
        returns: Span,
        tokens: []const Token,
    ) bool {
        assert(scanner.frame_depth == 0);
        assert(scanner.frames[0].offset < returns.length);
        assert(tokens.len <= std.math.maxInt(u32));

        const offset = scanner.frames[0].offset;
        const absolute = returns.offset + offset;

        for (0..tokens.len - scanner.token_cursor) |_| {
            if (tokens[scanner.token_cursor].end() > absolute) break;

            scanner.token_cursor += 1;
        }

        if (scanner.token_cursor >= tokens.len) return false;

        const token = tokens[scanner.token_cursor];
        if (token.offset > absolute) return false;

        const end = @min(returns.length, token.end() - returns.offset);

        assert(end > offset);
        assert(end <= returns.length);

        if (token.kind == .comment) {
            scanner.frames[0].offset = end;

            return true;
        }

        if (token.kind == .string) {
            if (!context.conventions.forward_references_are_strings) {
                scanner.frames[0].offset = end;

                return true;
            }

            if (scanner.stack.in_value_position()) {
                scanner.frames[0].offset = end;

                return true;
            }

            scanner.enter_outer_string(context, returns, tokens);

            return true;
        }

        if (context.front.language != .zig) return false;

        const offset_next = zig_skipped_token_end(
            context,
            returns,
            tokens,
            .{ .end = end, .index = scanner.token_cursor },
            &scanner.stack,
        ) orelse return false;

        assert(offset_next > offset);

        scanner.frames[0].offset = offset_next;

        return true;
    }

    fn enter_outer_string(
        scanner: *Scanner,
        context: *const Context,
        returns: Span,
        tokens: []const Token,
    ) void {
        assert(scanner.frame_depth == 0);
        assert(scanner.token_cursor < tokens.len);
        assert(tokens[scanner.token_cursor].kind == .string);
        assert(returns.end() <= context.source.len);

        const scratch_start = scanner.scratch_length;
        var cursor = scanner.token_cursor;
        var string_last = cursor;
        var ok = true;

        for (0..tokens.len - cursor) |_| {
            if (ok) {
                const literal = context.text(tokens[cursor]);

                ok = append_unquoted_python_string(
                    literal,
                    &scanner.scratch,
                    &scanner.scratch_length,
                );
            }

            string_last = cursor;

            const string_next = next_adjacent_string_token(tokens, cursor + 1) orelse break;

            cursor = string_next;
        }

        scanner.frames[0].offset = @min(returns.length, tokens[string_last].end() - returns.offset);
        scanner.token_cursor = string_last + 1;

        if (!ok) {
            scanner.scratch_length = scratch_start;

            return;
        }

        scanner.push_frame(scratch_start);
    }

    fn handle_inner_trivia_or_string(scanner: *Scanner) bool {
        assert(scanner.frame_depth > 0);
        assert(scanner.frame_depth < quote_depth_max);

        const frame = &scanner.frames[scanner.frame_depth];

        assert(frame.offset < frame.text.len);

        if (frame.text[frame.offset] == '#') {
            const newline = std.mem.findScalarPos(u8, frame.text, frame.offset, '\n');

            frame.offset = if (newline) |at| @intCast(at + 1) else @intCast(frame.text.len);

            return true;
        }

        const end_first = python_string_span_at(frame.text, frame.offset) orelse return false;
        const scratch_start = scanner.scratch_length;
        const enter = !scanner.stack.in_value_position();
        var cursor = frame.offset;
        var end = end_first;
        var ok = enter;

        for (0..frame.text.len - frame.offset + 1) |_| {
            if (ok) {
                ok = append_unquoted_python_string(
                    frame.text[cursor..end],
                    &scanner.scratch,
                    &scanner.scratch_length,
                );
            }

            const start_next = skip_inner_whitespace_and_comments(frame.text, end);
            if (start_next >= frame.text.len) break;

            const end_next = python_string_span_at(frame.text, start_next) orelse break;

            cursor = start_next;
            end = end_next;
        }

        frame.offset = end;

        if (!ok) {
            scanner.scratch_length = scratch_start;

            return true;
        }

        scanner.push_frame(scratch_start);

        return true;
    }

    fn step_active_frame(
        scanner: *Scanner,
        context: *const Context,
        aliases: *const PythonAliases,
        type_aliases: *const TypeAliases,
        returns: Span,
        tokens: []const Token,
    ) bool {
        assert(scanner.frame_depth < quote_depth_max);
        assert(returns.end() <= context.source.len);
        assert(tokens.len <= std.math.maxInt(u32));

        const frame = &scanner.frames[scanner.frame_depth];

        if (frame.offset >= frame.text.len) {
            if (scanner.frame_depth == 0) return false;

            scanner.scratch_length = frame.scratch_mark;
            scanner.frame_depth -= 1;

            return true;
        }

        if (frame.is_outer) {
            if (scanner.handle_outer_token(context, returns, tokens)) return true;
        } else {
            if (context.conventions.forward_references_are_strings) {
                if (scanner.handle_inner_trivia_or_string()) return true;
            }
        }

        if (scanner.stack.in_annotated_metadata()) {
            scanner.stack.step_metadata(frame.text[frame.offset]);
            frame.offset += 1;

            return true;
        }

        scanner.step_type_byte(context, aliases, type_aliases, returns.offset, frame);

        return true;
    }

    fn step_type_byte(
        scanner: *Scanner,
        context: *const Context,
        aliases: *const PythonAliases,
        type_aliases: *const TypeAliases,
        scope_offset: u32,
        frame: *ScanFrame,
    ) void {
        assert(frame.offset < frame.text.len);
        assert(!scanner.stack.in_annotated_metadata());
        assert(scope_offset <= context.source.len);

        const text = frame.text;
        const offset = frame.offset;

        if (opener_at(text, offset, context.conventions.optional_markers)) |marker| {
            scanner.stack.mark();
            frame.offset += @intCast(marker.len);

            if (opens(marker[marker.len - 1])) {
                const fallible = std.mem.eql(u8, marker, fallible_opener);

                scanner.stack.descend(
                    scanner.stack.along[scanner.stack.depth],
                    if (fallible) .fallible else .grouping,
                );
            }

            return;
        }

        if (opener_at(text, offset, &transparent_openers)) |marker| {
            scanner.stack.descend(scanner.stack.along[scanner.stack.depth], .transparent);
            frame.offset += @intCast(marker.len);

            return;
        }

        if (context.conventions.forward_references_are_strings) {
            if (scanner.step_python_opener(frame, aliases)) return;
        }

        if (function_type_at(text, offset, context.conventions.callback_markers)) |length| {
            scanner.stack.restart();
            frame.offset += length;

            if (opens(text[frame.offset - 1])) scanner.stack.descend(0, .separate);

            return;
        }

        if (scanner.step_type_alias(context, type_aliases, scope_offset, frame)) return;

        scanner.stack.step(text, offset);
        frame.offset += 1;
    }

    fn step_type_alias(
        scanner: *Scanner,
        context: *const Context,
        type_aliases: *const TypeAliases,
        scope_offset: u32,
        frame: *ScanFrame,
    ) bool {
        assert(frame.offset < frame.text.len);
        assert(type_aliases.count <= type_alias_count_max);
        assert(scope_offset <= context.source.len);

        if (type_aliases.count == 0) return false;
        if (scanner.stack.in_value_position()) return false;

        const text = frame.text;
        const offset = frame.offset;
        const byte = text[offset];
        if (std.ascii.isDigit(byte)) return false;
        if (!is_identifier_part(byte)) return false;

        if (offset > 0) {
            if (is_identifier_part(text[offset - 1])) return false;
            if (preceded_by_dot_text(text, offset)) return false;
            if (context.front.language == .rust) {
                if (preceded_by_path_text(text, offset)) return false;
            }
        }

        const length = types.identifier_length(text[offset..]);
        if (length == 0) return false;

        const name = text[offset .. offset + length];
        const alias_index = type_aliases.find_index(name, scope_offset) orelse return false;
        const alias = &type_aliases.entries[alias_index];

        const spelled_by_the_alias = if (frame.alias_index) |entered|
            type_aliases.entries[entered].parameter_count == 0
        else
            false;

        if (!spelled_by_the_alias) {
            if (type_parameter_hides(context, &.{
                .name = name,
                .offset = scope_offset,
                .scope = alias.scope,
            })) return false;
        }

        if (alias.parameter_count == 0) {
            return scanner.enter_plain_alias(frame, alias, .{
                .after_name = offset + length,
                .alias_index = alias_index,
            });
        }

        return scanner.enter_generic_alias(context.front.language, frame, alias, .{
            .after_name = offset + length,
            .alias_index = alias_index,
        });
    }

    fn enter_plain_alias(
        scanner: *Scanner,
        frame: *ScanFrame,
        alias: *const TypeAlias,
        options: struct { after_name: u32, alias_index: u32 },
    ) bool {
        assert(options.after_name <= frame.text.len);
        assert(alias.parameter_count == 0);

        if (scanner.alias_is_active(options.alias_index)) return false;

        const after_space = skip_spaces_text(frame.text, options.after_name);

        if (after_space < frame.text.len) {
            if (frame.text[after_space] == '(') return false;
            if (frame.text[after_space] == '.') return false;
        }

        const scratch_mark = scanner.scratch_length;

        if (!scanner.push_alias_frame(alias.body, .{
            .alias_index = options.alias_index,
            .scratch_mark = scratch_mark,
        })) return false;

        frame.offset = options.after_name;

        return true;
    }

    fn enter_generic_alias(
        scanner: *Scanner,
        language: Language,
        frame: *ScanFrame,
        alias: *const TypeAlias,
        options: struct { after_name: u32, alias_index: u32 },
    ) bool {
        assert(options.after_name <= frame.text.len);
        assert(alias.parameter_count > 0);
        assert(options.alias_index < type_alias_count_max);

        const open_char: u8 = switch (language) {
            .rust => '<',
            .python => '[',
            else => return false,
        };

        const close_char: u8 = if (open_char == '<') '>' else ']';
        const open_position = skip_spaces_text(frame.text, options.after_name);
        if (open_position >= frame.text.len) return false;
        if (frame.text[open_position] != open_char) return false;

        var arguments: [alias_parameter_count_max][]const u8 = undefined;
        var argument_count: u32 = 0;

        const close_position = parse_generic_arguments(
            frame.text,
            .{ .close_char = close_char, .open_char = open_char, .open_position = open_position },
            language == .rust,
            &arguments,
            &argument_count,
        ) orelse return false;

        const scratch_start = scanner.scratch_length;

        if (!substitute_alias_body(
            alias,
            arguments[0..argument_count],
            &scanner.scratch,
            &scanner.scratch_length,
        )) {
            scanner.scratch_length = scratch_start;

            return false;
        }

        const expanded = scanner.scratch[scratch_start..scanner.scratch_length];

        if (scanner.alias_text_is_active(options.alias_index, expanded)) {
            scanner.scratch_length = scratch_start;

            return false;
        }

        if (!scanner.push_alias_frame(expanded, .{
            .alias_index = options.alias_index,
            .scratch_mark = scratch_start,
        })) return false;

        frame.offset = close_position + 1;

        return true;
    }

    fn step_python_opener(
        scanner: *Scanner,
        frame: *ScanFrame,
        aliases: *const PythonAliases,
    ) bool {
        assert(frame.offset < frame.text.len);
        assert(aliases.count <= python_alias_count_max);

        const text = frame.text;
        const offset = frame.offset;

        if (opener_at(text, offset, &coroutine_openers)) |marker| {
            scanner.stack.descend(scanner.stack.along[scanner.stack.depth], .coroutine);
            frame.offset += @intCast(marker.len);

            return true;
        }

        if (opener_at(text, offset, &annotated_openers)) |marker| {
            scanner.stack.descend(scanner.stack.along[scanner.stack.depth], .annotated);
            frame.offset += @intCast(marker.len);

            return true;
        }

        if (opener_at(text, offset, &literal_openers)) |marker| {
            scanner.stack.descend(0, .literal);
            frame.offset += @intCast(marker.len);

            return true;
        }

        if (opener_at(text, offset, &python_tuple_openers)) |marker| {
            frame.offset += @intCast(marker.len);
            scanner.descend_python_tuple(text, frame.offset);

            return true;
        }

        const matched = aliases.match_at(text, offset) orelse return false;

        frame.offset += @intCast(matched.name.len + 1);

        switch (matched.kind) {
            .annotated => scanner.stack.descend(
                scanner.stack.along[scanner.stack.depth],
                .annotated,
            ),
            .coroutine => scanner.stack.descend(
                scanner.stack.along[scanner.stack.depth],
                .coroutine,
            ),
            .literal => scanner.stack.descend(0, .literal),
            .optional => {
                scanner.stack.mark();
                scanner.stack.descend(scanner.stack.along[scanner.stack.depth], .grouping);
            },
            .transparent => scanner.stack.descend(
                scanner.stack.along[scanner.stack.depth],
                .transparent,
            ),
            .tuple => scanner.descend_python_tuple(text, frame.offset),
        }

        return true;
    }

    fn descend_python_tuple(scanner: *Scanner, text: []const u8, body_start: u32) void {
        assert(body_start <= text.len);
        assert(scanner.stack.depth < return_type_depth_max);

        if (python_tuple_is_variadic(text, body_start)) {
            scanner.stack.descend(0, .separate);
        } else {
            scanner.stack.descend(scanner.stack.along[scanner.stack.depth], .tuple);
        }
    }
};

const TypescriptEval = struct {
    live: u32,
    nested: u32,
    nulls: u32,
    path: u32,
    undefs: u32,

    const zero: TypescriptEval = .{ .live = 0, .nested = 0, .nulls = 0, .path = 0, .undefs = 0 };

    fn deepest(eval: *const TypescriptEval) u32 {
        assert(eval.path <= eval.nulls + eval.undefs);
        assert(eval.live >= eval.path);

        const total = @max(eval.nested, eval.live);

        assert(total >= eval.live);

        return total;
    }
};

const TypescriptFrame = struct {
    accumulated: TypescriptEval,
    active_mask: u64,
    child: ?JavascriptView,
    environment: u16,
    mode: TypescriptMode,
    single: bool,
    started: bool,
};

const TypescriptMode = enum {
    branch_arm,
    container,
    intersect_arm,
    pass,
    tuple_arm,
    union_arm,
};

const TypescriptStep = union(enum) {
    frame: TypescriptFrame,
    leaf: TypescriptEval,
};

const TsStepContext = struct {
    active_mask: u64,
    environment: u16,
    scope_offset: u32,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Use simpler function signatures and return types to reduce " ++
                "dimensionality at the call site, the number of branches that need to be " ++
                "handled at the call site, because this dimensionality can also be viral, " ++
                "propagating through the call chain. For example, as a return type, `void` " ++
                "trumps `bool`, `bool` trumps `u64`, `u64` trumps `?u64`, and `?u64` trumps " ++
                "`!u64`.\"",
        },
    },
    .code = "TS041",
    .default_on = true,
    .description = "A return type carries one layer of optionality, because every layer is a " ++
        "case each caller has to handle.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "simple-return-type",
    .severity = .warning,
    .summary = "Keep the return type simple",
    .url = "",
};

const alias_body_bytes_max: u32 = 256;
const alias_expand_depth_max: u32 = 8;
const alias_parameter_count_max: u32 = 8;
const annotated_openers = [_][]const u8{"Annotated["};
const comptime_word = "comptime";
const coroutine_openers = [_][]const u8{"Coroutine["};
const extern_word = "extern";
const fallible_opener = "Result<";
const foreign_word = "foreign";
const go_extra_nil_prefixes = [_][]const u8{"error"};
const layers_steps_max: u32 = 8_192;
const lifetime_mark = '\'';
const literal_openers = [_][]const u8{"Literal["};
const node_none: u32 = std.math.maxInt(u32);

const odin_result_nil_prefixes = [_][]const u8{
    "[^]",
    "^",
    "any",
    "cstring",
    "cstring16",
    "proc",
    "rawptr",
};

const python_abc_modules = [_][]const u8{"collections.abc"};
const python_abc_targets = [_][]const u8{ "Awaitable", "Coroutine" };
const python_alias_count_max: u32 = 32;
const python_tuple_openers = [_][]const u8{ "Tuple[", "tuple[" };

const python_typing_targets = [_][]const u8{
    "Annotated",
    "Awaitable",
    "Coroutine",
    "Literal",
    "Optional",
    "Tuple",
    "Union",
};

const quote_buffer_max: u32 = 2_048;
const quote_depth_max: u32 = 8;
const result_count_max: u32 = 16;
const return_type_depth_max: u32 = 16;
const return_type_layers_max: u32 = 2;
const shown_buffer_max: u32 = 2_048;
const struct_word = "struct";
const transparent_openers = [_][]const u8{ "Awaitable[", "Promise<", "Union[" };
const ts_environment_frame_max: u16 = 32;
const type_alias_count_max: u32 = 64;
const type_parameter_closers = [_][]const u8{ ")", ">", "]", "}" };
const type_parameter_leads = [_][]const u8{ "*", "**", ",", "<", "[", "const", "in", "out" };
const type_parameter_openers = [_][]const u8{ "(", "<", "[", "{" };
const type_parameter_owners_max: u32 = 8;
const typescript_type_depth_max: u32 = 64;
const typescript_type_steps_max: u32 = 4_096;
const unsafe_word = "unsafe";

const tuple_excluded_words = [_][]const u8{
    "const",
    "fn",
    "pub",
    "test",
    "var",
};

pub fn run(context: *const Context, sink: *Sink) void {
    const markers = context.conventions.optional_markers;

    if (markers.len == 0) {
        if (!reads_results(context)) return;
    }

    const aliases = PythonAliases.collect(context);
    var type_aliases: TypeAliases = undefined;
    var functions = context.views(.function);
    var shown_buffer: [shown_buffer_max]u8 = undefined;

    type_aliases.collect(context, &aliases);

    for (0..functions.remaining) |_| {
        const function = functions.next() orelse break;

        check_function(context, sink, &aliases, &type_aliases, function, &shown_buffer);
    }

    if (context.front.language == .typescript) {
        var lambdas = context.views(.lambda);

        for (0..lambdas.remaining) |_| {
            const lambda = lambdas.next() orelse break;

            check_function(context, sink, &aliases, &type_aliases, lambda, &shown_buffer);
        }
    }
}

fn check_function(
    context: *const Context,
    sink: *Sink,
    aliases: *const PythonAliases,
    type_aliases: *const TypeAliases,
    function: View,
    shown_buffer: *[shown_buffer_max]u8,
) void {
    assert(function.span().end() <= context.source.len);
    assert(shown_buffer.len == shown_buffer_max);

    const held = function.as_function() orelse return;
    if (binds_a_foreign_signature(context, function)) return;

    const returns, const layers = measured_return(
        context,
        aliases,
        type_aliases,
        function,
        held,
    ) orelse return;

    const text = context.span_text(returns);

    assert(text.len == returns.length);

    if (layers < return_type_layers_max) return;

    assert(returns.end() <= context.source.len);

    const shown = shown_without_continuations(
        context.front.language,
        shown_of(text),
        shown_buffer,
    );

    sink.report_formatted(
        returns,
        "{s} stacks {d} layers of optionality; every layer is a case each caller has to " ++
            "handle",
        .{ scan.utf8_or(&.{ .bytes = shown, .fallback = "the type" }), layers },
    );
}

fn measured_return(
    context: *const Context,
    aliases: *const PythonAliases,
    type_aliases: *const TypeAliases,
    function: View,
    held: View.Function,
) ?struct { Span, u32 } {
    assert(function.span().end() <= context.source.len);
    assert(aliases.count <= python_alias_count_max);
    assert(held.view.index() == function.index());

    if (context.front.language == .typescript) {
        const annotation = function.javascript.child_first_of(.type_annotation) orelse return null;
        const inner = annotation.child_first() orelse return null;

        return .{
            inner.span(),
            typescript_layers_of(context, type_aliases, inner, function.span().offset),
        };
    }

    const returns = support.returns_span(context, held) orelse return null;
    const text = context.span_text(returns);
    const walked = layers_of(context, aliases, type_aliases, returns);

    return .{ returns, walked + flag_layers(context, type_aliases, text, returns.offset) };
}

fn binds_a_foreign_signature(context: *const Context, function: View) bool {
    assert(function.span().end() <= context.source.len);
    assert(function.index() < context.front.node_count());

    return switch (function) {
        .zig => zig_binds_foreign_signature(function),
        .rust => rust_binds_foreign_signature(context, function),
        .odin => odin_binds_foreign_signature(context, function),
        .go, .javascript, .python => false,
    };
}

fn zig_binds_foreign_signature(function: View) bool {
    assert(function == .zig);
    assert(function.index() < function.node_count());

    if (zig_node_has_foreign_token(function)) return true;

    const proto = function.child_first_of(.parameters) orelse return false;

    return zig_node_has_foreign_token(proto);
}

fn zig_node_has_foreign_token(node: View) bool {
    assert(node == .zig);
    assert(node.index() < node.node_count());

    var positions = node.positions();

    for (0..positions.remaining) |_| {
        const position = positions.next() orelse break;

        switch (node.zig.token_kind(position)) {
            .callconv_keyword, .export_keyword, .extern_keyword => return true,
            else => {},
        }
    }

    return false;
}

fn rust_binds_foreign_signature(context: *const Context, function: View) bool {
    assert(function == .rust);
    assert(function.span().end() <= context.source.len);

    if (declared_in_a_foreign_block(context, function, extern_word)) return true;

    const held = function.as_function() orelse return false;

    const stop = if (held.parameters_span()) |parameters|
        parameters.offset
    else
        function.span().end();

    const header = Span.between(.{ .start = function.span().offset, .stop = stop });

    for (context.tokens_in(header)) |token| {
        if (token.kind != .keyword) continue;
        if (std.mem.eql(u8, context.text(token), extern_word)) return true;
    }

    return false;
}

fn odin_binds_foreign_signature(context: *const Context, function: View) bool {
    assert(function == .odin);
    assert(function.span().end() <= context.source.len);

    if (declared_in_a_foreign_block(context, function, foreign_word)) return true;

    const held = function.as_function() orelse return false;

    const stop = if (held.parameters_span()) |parameters|
        parameters.offset
    else
        function.span().end();

    const header = Span.between(.{ .start = function.span().offset, .stop = stop });
    const tokens = context.tokens_in(header);
    const conventions = context.conventions.pointer_boundary_conventions;

    for (tokens, 0..) |token, position| {
        if (token.kind != .string) continue;
        if (position == 0) continue;
        if (!tokens[position - 1].is_keyword(.function)) continue;

        const convention = safety.unquoted(context.text(token));
        if (scan.word_listed(conventions, convention)) return true;
    }

    return false;
}

fn declared_in_a_foreign_block(
    context: *const Context,
    function: View,
    marker: []const u8,
) bool {
    assert(function.span().end() <= context.source.len);
    assert(marker.len > 0);

    const token = context.lexer_index_from(function.span().offset);
    if (token >= context.tokens.len) return false;

    var frames = Frame.covering(context, token);

    for (0..context.front.node_count()) |_| {
        const covering = frames.next() orelse return false;

        assert(covering.frame.covers(token));

        if (opens_a_foreign_block(&.{
            .marker = marker,
            .opening = covering.frame.opening_line(context),
        })) return true;
    }

    return false;
}

fn opens_a_foreign_block(options: *const struct { marker: []const u8, opening: []const u8 }) bool {
    assert(std.mem.findScalar(u8, options.opening, '\n') == null);
    assert(options.marker.len > 0);

    const trimmed = std.mem.trimStart(u8, options.opening, scan.ascii_whitespace);
    const word = leading_word(trimmed);
    if (std.mem.eql(u8, word, options.marker)) return true;
    if (!std.mem.eql(u8, word, unsafe_word)) return false;

    const rest = std.mem.trimStart(u8, trimmed[word.len..], scan.ascii_whitespace);

    return std.mem.eql(u8, leading_word(rest), options.marker);
}

fn leading_word(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    for (text, 0..) |byte, index| {
        if (!is_identifier_part(byte)) return text[0..index];
    }

    return text;
}

fn reads_results(context: *const Context) bool {
    const conventions = context.conventions;
    if (conventions.result_flag_types.len > 0) return true;
    return conventions.result_nil_prefixes.len > 0;
}

fn shown_of(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    const trimmed = scan.trim_ascii(text);
    const stripped = if (std.mem.startsWith(u8, trimmed, ":")) trimmed[1..] else text;
    const shown = scan.trim_ascii(stripped);

    assert(trimmed.len <= text.len);
    assert(shown.len <= trimmed.len);

    return shown;
}

fn shown_without_continuations(
    language: Language,
    shown: []const u8,
    buffer: *[shown_buffer_max]u8,
) []const u8 {
    assert(shown.len <= std.math.maxInt(u32));
    assert(buffer.len == shown_buffer_max);

    if (language != .python) return shown;
    if (shown.len > shown_buffer_max) return shown;
    if (std.mem.findScalar(u8, shown, '\\') == null) return shown;

    var length: u32 = 0;

    for (shown, 0..) |byte, index| {
        if (byte == '\\') {
            if (index + 1 < shown.len) {
                if (shown[index + 1] == '\n') continue;
                if (shown[index + 1] == '\r') continue;
            }
        }

        buffer[length] = byte;
        length += 1;
    }

    assert(length <= shown.len);

    return buffer[0..length];
}

fn python_import_from_module_kind(context: *const Context, held: PythonImport) ?bool {
    assert(held.view.kind() == .import_from);
    assert(held.level() == 0);

    const from_position = held.view.token_first(.from_keyword) orelse return null;
    const import_position = held.view.token_first(.import_keyword) orelse return null;
    if (from_position + 1 >= import_position) return null;

    const start = context.front_token(from_position).end();
    const end = context.front_token(import_position).offset;
    if (start >= end) return null;

    const module = scan.trim_ascii(context.source[start..end]);
    if (scan.word_in(&naming.python_typing_modules, module)) return false;
    if (std.mem.eql(u8, module, "collections.abc")) return true;
    return null;
}

fn python_resolved_typing_target(context: *const Context, span: Span) ?[]const u8 {
    assert(context.front.language == .python);
    assert(span.end() <= context.source.len);

    if (naming.python_resolve_symbol(context, span, &.{
        .modules = &naming.python_typing_modules,
        .targets = &python_typing_targets,
    })) |target| return target;

    return naming.python_resolve_symbol(context, span, &.{
        .modules = &python_abc_modules,
        .targets = &python_abc_targets,
    });
}

fn python_typing_target_kind(name: []const u8) ?PythonAliasKind {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, name, "Optional")) return .optional;
    if (std.mem.eql(u8, name, "Tuple")) return .tuple;
    if (std.mem.eql(u8, name, "Union")) return .transparent;
    if (std.mem.eql(u8, name, "Awaitable")) return .transparent;
    if (std.mem.eql(u8, name, "Coroutine")) return .coroutine;
    if (std.mem.eql(u8, name, "Annotated")) return .annotated;
    if (std.mem.eql(u8, name, "Literal")) return .literal;
    return null;
}

fn preceded_by_dot_text(text: []const u8, offset: u32) bool {
    assert(offset > 0);
    assert(offset <= text.len);

    var cursor = offset;

    for (0..offset) |_| {
        cursor -= 1;

        if (scan.is_ascii_whitespace(text[cursor])) continue;
        return text[cursor] == '.';
    }

    return false;
}

fn layers_of(
    context: *const Context,
    aliases: *const PythonAliases,
    type_aliases: *const TypeAliases,
    returns: Span,
) u32 {
    assert(returns.end() <= context.source.len);
    assert(type_aliases.count <= type_alias_count_max);

    const text = context.span_text(returns);
    const tokens = context.tokens_in(returns);
    const steps_max = @max((text.len + 1) * (quote_depth_max + 2), layers_steps_max);
    var scanner: Scanner = undefined;

    assert(text.len == returns.length);

    scanner.init_in_place(text);

    for (0..steps_max) |_| {
        if (!scanner.step_active_frame(context, aliases, type_aliases, returns, tokens)) break;
    }

    assert(scanner.stack.depth < return_type_depth_max);
    assert(scanner.stack.deepest <= steps_max);

    return scanner.stack.deepest;
}

fn python_tuple_is_variadic(text: []const u8, body_start: u32) bool {
    assert(body_start <= text.len);
    assert(text.len <= std.math.maxInt(u32));

    var depth: u32 = 0;
    var index: usize = body_start;

    for (0..text.len - body_start) |_| {
        if (index >= text.len) break;

        const byte = text[index];
        const opens_type = byte == '[' or byte == '(' or byte == '{';

        if (opens_type) {
            depth += 1;
            index += 1;

            continue;
        }

        const closes_type = byte == ']' or byte == ')' or byte == '}';

        if (closes_type) {
            if (depth == 0) break;

            depth -= 1;
            index += 1;

            continue;
        }

        if (depth == 0) {
            if (std.mem.startsWith(u8, text[index..], "...")) return true;
        }

        index += 1;
    }

    return false;
}

fn typescript_layers_of(
    context: *const Context,
    type_aliases: *const TypeAliases,
    root: JavascriptView,
    scope_offset: u32,
) u32 {
    assert(context.front.language == .typescript);
    assert(root.node < root.node_count());
    assert(scope_offset <= context.source.len);

    var frames: [typescript_type_depth_max]TypescriptFrame = undefined;
    var envs: TsEnvPool = .{ .count = 0, .frames = undefined };
    var depth: u32 = 0;

    switch (typescript_step(
        context,
        type_aliases,
        &envs,
        root,
        .{ .active_mask = 0, .environment = 0, .scope_offset = scope_offset },
    )) {
        .leaf => |value| return value.deepest(),
        .frame => |frame| {
            frames[0] = frame;
            depth = 1;
        },
    }

    for (0..typescript_type_steps_max) |_| {
        if (depth == 0) break;

        const top = &frames[depth - 1];

        if (top.child) |child_next| {
            top.child = if (top.single) null else child_next.sibling_next();

            switch (typescript_step(
                context,
                type_aliases,
                &envs,
                child_next,
                .{
                    .active_mask = top.active_mask,
                    .environment = top.environment,
                    .scope_offset = scope_offset,
                },
            )) {
                .leaf => |value| typescript_combine(top, &value),
                .frame => |pushed| {
                    if (depth < typescript_type_depth_max) {
                        frames[depth] = pushed;
                        depth += 1;
                    }
                },
            }

            continue;
        }

        const finished = top.accumulated;

        depth -= 1;

        if (depth == 0) return finished.deepest();

        typescript_combine(&frames[depth - 1], &finished);
    }

    return frames[0].accumulated.deepest();
}

fn typescript_combine(frame: *TypescriptFrame, value: *const TypescriptEval) void {
    assert(value.path <= value.nulls + value.undefs);
    assert(frame.accumulated.path <= frame.accumulated.nulls + frame.accumulated.undefs);
    assert(value.live >= value.path);
    assert(frame.accumulated.live >= frame.accumulated.path);

    switch (frame.mode) {
        .pass => frame.accumulated = value.*,
        .container => frame.accumulated.nested = @max(frame.accumulated.nested, value.deepest()),
        .tuple_arm => {
            frame.accumulated.nested = @max(frame.accumulated.nested, value.nested);
            frame.accumulated.live = @max(frame.accumulated.live, value.live);
        },
        .branch_arm => {
            frame.accumulated.nested = @max(frame.accumulated.nested, value.nested);
            frame.accumulated.nulls = @max(frame.accumulated.nulls, value.nulls);
            frame.accumulated.undefs = @max(frame.accumulated.undefs, value.undefs);
            frame.accumulated.path = @max(frame.accumulated.path, value.path);
            frame.accumulated.live = @max(frame.accumulated.live, value.live);
        },
        .union_arm => {
            if (frame.started) {
                const from_left = frame.accumulated.live + value.path;
                const from_right = value.live + frame.accumulated.path;

                frame.accumulated.nested = @max(frame.accumulated.nested, value.nested);
                frame.accumulated.nulls += value.nulls;
                frame.accumulated.undefs += value.undefs;
                frame.accumulated.path += value.path;
                frame.accumulated.live = @max(from_left, from_right);
            } else {
                frame.accumulated = value.*;
                frame.started = true;
            }
        },
        .intersect_arm => {
            if (frame.started) {
                const left_carried = frame.accumulated.live - frame.accumulated.path;
                const right_carried = value.live - value.path;

                frame.accumulated.nested = @max(frame.accumulated.nested, value.nested);

                frame.accumulated.nulls = @intFromBool(
                    frame.accumulated.nulls > 0 and value.nulls > 0,
                );

                frame.accumulated.undefs = @intFromBool(
                    frame.accumulated.undefs > 0 and value.undefs > 0,
                );

                frame.accumulated.path = @min(
                    frame.accumulated.nulls + frame.accumulated.undefs,
                    @min(frame.accumulated.path, value.path),
                );
                frame.accumulated.live = frame.accumulated.path + @min(left_carried, right_carried);
            } else {
                frame.accumulated = value.*;
                frame.started = true;
            }
        },
    }
}

fn typescript_step(
    context: *const Context,
    type_aliases: *const TypeAliases,
    envs: *TsEnvPool,
    node: JavascriptView,
    step: TsStepContext,
) TypescriptStep {
    assert(context.front.language == .typescript);
    assert(node.node < node.node_count());
    assert(step.environment <= envs.count);
    assert(step.scope_offset <= context.source.len);

    return switch (node.kind()) {
        .null => .{ .leaf = .{ .live = 1, .nested = 0, .nulls = 1, .path = 1, .undefs = 0 } },
        .undefined => .{ .leaf = .{ .live = 1, .nested = 0, .nulls = 0, .path = 1, .undefs = 1 } },
        .literal_type => typescript_literal_step(node),
        .predefined_type => typescript_predefined_step(context, node),
        .type_identifier => typescript_identifier_step(context, type_aliases, envs, node, step),
        .type_query => typescript_type_query_step(context, node),
        .adding_type_annotation,
        .flow_maybe_type,
        .omitting_type_annotation,
        .opting_type_annotation,
        .optional_type,
        .parenthesized_type,
        .readonly_type,
        .rest_type,
        .type_annotation,
        => typescript_frame(.pass, node.child_first(), true, step),
        .optional_parameter, .required_parameter => typescript_frame(
            .pass,
            node.child_first_of(.type_annotation),
            true,
            step,
        ),
        .union_type => typescript_frame(.union_arm, node.child_first(), false, step),
        .intersection_type => typescript_frame(.intersect_arm, node.child_first(), false, step),
        .conditional_type => typescript_frame(.branch_arm, node.child_at(2), false, step),
        .tuple_type => typescript_frame(.tuple_arm, node.child_first(), false, step),
        .generic_type => typescript_generic_step(context, type_aliases, envs, node, step),
        .array_type => typescript_frame(.container, node.child_first(), true, step),
        .object_type => typescript_frame(.container, node.child_first(), false, step),
        .index_signature, .property_signature => typescript_frame(
            .container,
            typescript_annotation_child(node),
            true,
            step,
        ),
        .constructor_type, .function_type => typescript_callable_step(node, step),
        else => .{ .leaf = .zero },
    };
}

fn typescript_identifier_step(
    context: *const Context,
    type_aliases: *const TypeAliases,
    envs: *const TsEnvPool,
    node: JavascriptView,
    step: TsStepContext,
) TypescriptStep {
    assert(node.kind() == .type_identifier);
    assert(node.span().end() <= context.source.len);
    assert(step.environment <= envs.count);
    assert(step.scope_offset <= context.source.len);

    const name = scan.trim_ascii(node.text(context.source));
    if (name.len == 0) return .{ .leaf = .zero };

    if (envs.lookup(step.environment, name)) |bound| {
        return typescript_frame(.pass, context.view(bound.node).javascript, true, .{
            .active_mask = bound.active_mask,
            .environment = bound.environment,
            .scope_offset = step.scope_offset,
        });
    }

    const spelled_at = node.span().offset;
    const alias_index = type_aliases.find_index(name, spelled_at) orelse return .{ .leaf = .zero };
    const alias = &type_aliases.entries[alias_index];

    if (type_parameter_hides(context, &.{
        .name = name,
        .offset = spelled_at,
        .scope = alias.scope,
    })) return .{ .leaf = .zero };

    if (alias.parameter_count != 0) return .{ .leaf = .zero };
    if (alias.ts_node == node_none) return .{ .leaf = .zero };

    const bit: u64 = @as(u64, 1) << @as(u6, @intCast(alias_index));
    if (step.active_mask & bit != 0) return .{ .leaf = .zero };

    return typescript_frame(.pass, context.view(alias.ts_node).javascript, true, .{
        .active_mask = step.active_mask | bit,
        .environment = 0,
        .scope_offset = step.scope_offset,
    });
}

fn typescript_frame(
    mode: TypescriptMode,
    child: ?JavascriptView,
    single: bool,
    step: TsStepContext,
) TypescriptStep {
    const held = child orelse return .{ .leaf = .zero };

    assert(held.node < held.node_count());

    const result: TypescriptStep = .{
        .frame = .{
            .accumulated = .zero,
            .active_mask = step.active_mask,
            .child = held,
            .environment = step.environment,
            .mode = mode,
            .single = single,
            .started = false,
        },
    };

    assert(result == .frame);

    return result;
}

fn typescript_literal_step(node: JavascriptView) TypescriptStep {
    assert(node.kind() == .literal_type);
    assert(node.node < node.node_count());

    const child = node.child_first() orelse return .{ .leaf = .zero };

    return switch (child.kind()) {
        .null => .{ .leaf = .{ .live = 1, .nested = 0, .nulls = 1, .path = 1, .undefs = 0 } },
        .undefined => .{ .leaf = .{ .live = 1, .nested = 0, .nulls = 0, .path = 1, .undefs = 1 } },
        else => .{ .leaf = .zero },
    };
}

fn typescript_predefined_step(context: *const Context, node: JavascriptView) TypescriptStep {
    assert(node.kind() == .predefined_type);
    assert(node.span().end() <= context.source.len);

    const spelled = scan.trim_ascii(node.text(context.source));

    if (std.mem.eql(u8, spelled, "null")) {
        return .{ .leaf = .{ .live = 1, .nested = 0, .nulls = 1, .path = 1, .undefs = 0 } };
    }

    if (std.mem.eql(u8, spelled, "undefined")) {
        return .{ .leaf = .{ .live = 1, .nested = 0, .nulls = 0, .path = 1, .undefs = 1 } };
    }

    return .{ .leaf = .zero };
}

fn typescript_type_query_step(context: *const Context, node: JavascriptView) TypescriptStep {
    assert(node.kind() == .type_query);
    assert(node.span().end() <= context.source.len);

    const target = node.child_first() orelse return .{ .leaf = .zero };
    if (target.sibling_next() != null) return .{ .leaf = .zero };

    if (target.kind() == .identifier_node) {
        if (std.mem.eql(u8, scan.trim_ascii(target.text(context.source)), "undefined")) {
            return .{ .leaf = .{ .live = 1, .nested = 0, .nulls = 0, .path = 1, .undefs = 1 } };
        }

        return .{ .leaf = .zero };
    }

    if (target.kind() != .member_expression) return .{ .leaf = .zero };

    const receiver = target.child_first() orelse return .{ .leaf = .zero };
    const property = receiver.sibling_next() orelse return .{ .leaf = .zero };
    if (property.sibling_next() != null) return .{ .leaf = .zero };
    if (receiver.kind() != .identifier_node) return .{ .leaf = .zero };
    if (property.kind() != .property_identifier) return .{ .leaf = .zero };
    if (!std.mem.eql(u8, scan.trim_ascii(receiver.text(context.source)), "globalThis")) {
        return .{ .leaf = .zero };
    }

    if (!std.mem.eql(u8, scan.trim_ascii(property.text(context.source)), "undefined")) {
        return .{ .leaf = .zero };
    }

    return .{ .leaf = .{ .live = 1, .nested = 0, .nulls = 0, .path = 1, .undefs = 1 } };
}

fn typescript_generic_step(
    context: *const Context,
    type_aliases: *const TypeAliases,
    envs: *TsEnvPool,
    node: JavascriptView,
    step: TsStepContext,
) TypescriptStep {
    assert(node.kind() == .generic_type);
    assert(node.span().end() <= context.source.len);

    const arguments = node.child_first_of(.type_arguments) orelse return .{ .leaf = .zero };
    const head = node.child_first() orelse return .{ .leaf = .zero };
    const name = scan.trim_ascii(head.text(context.source));
    const named = head.kind() == .type_identifier and name.len > 0;

    if (named) {
        if (type_aliases.find_index(name, node.span().offset)) |alias_index| {
            const alias = &type_aliases.entries[alias_index];
            const bit: u64 = @as(u64, 1) << @as(u6, @intCast(alias_index));
            const unvisited = alias.ts_node != node_none and step.active_mask & bit == 0;

            if (unvisited) {
                if (envs.push_alias(
                    alias,
                    arguments,
                    .{ .active_mask = step.active_mask, .environment = step.environment },
                )) |child_environment| {
                    return typescript_frame(
                        .pass,
                        context.view(alias.ts_node).javascript,
                        true,
                        .{
                            .active_mask = step.active_mask | bit,
                            .environment = child_environment,
                            .scope_offset = step.scope_offset,
                        },
                    );
                }
            }
        }
    }

    const is_promise = std.mem.eql(u8, name, "Promise") or std.mem.endsWith(u8, name, ".Promise");

    if (is_promise) return typescript_frame(.pass, arguments.child_first(), true, step);
    return typescript_frame(.container, arguments.child_first(), false, step);
}

fn typescript_callable_step(node: JavascriptView, step: TsStepContext) TypescriptStep {
    assert(node.kind() == .function_type or node.kind() == .constructor_type);
    assert(node.node < node.node_count());

    const last = node.children().last() orelse return .{ .leaf = .zero };

    switch (last.kind()) {
        .formal_parameters, .type_parameters => return .{ .leaf = .zero },
        else => return typescript_frame(.container, last, true, step),
    }
}

fn typescript_annotation_child(node: JavascriptView) ?JavascriptView {
    assert(node.kind() == .index_signature or node.kind() == .property_signature);
    assert(node.node < node.node_count());

    return node.child_first_of(.type_annotation) orelse
        node.child_first_of(.opting_type_annotation) orelse
        node.child_first_of(.omitting_type_annotation) orelse
        node.child_first_of(.adding_type_annotation);
}

fn zig_skipped_token_end(
    context: *const Context,
    returns: Span,
    tokens: []const Token,
    options: struct { end: u32, index: u32 },
    stack: *Stack,
) ?u32 {
    assert(options.index < tokens.len);
    assert(options.end <= returns.length);
    assert(context.front.language == .zig);

    const exact = tokens[options.index].exact_kind(ZigKind) orelse return null;

    return switch (exact) {
        .bang_equal => options.end,
        .else_keyword => blk: {
            stack.pop_branch();

            break :blk options.end;
        },
        .if_keyword => blk: {
            stack.push_branch();

            break :blk zig_if_end(context, returns, tokens, options.index);
        },
        .question => if (preceded_by_dot(tokens, options.index)) options.end else null,
        else => null,
    };
}

fn next_adjacent_string_token(tokens: []const Token, start: u32) ?u32 {
    assert(start <= tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));

    for (tokens[start..], start..) |token, position| {
        if (token.kind == .string) {
            const found: u32 = @intCast(position);

            assert(found >= start);

            return found;
        }

        if (token.kind == .comment) continue;
        if (token.kind == .newline) continue;

        return null;
    }

    return null;
}

fn skip_inner_whitespace_and_comments(text: []const u8, start: u32) u32 {
    assert(start <= text.len);
    assert(text.len <= std.math.maxInt(u32));

    var cursor = start;

    for (0..text.len - start) |_| {
        if (cursor >= text.len) break;

        const byte = text[cursor];

        if (scan.is_ascii_whitespace(byte)) {
            cursor += 1;

            continue;
        }

        if (byte == '#') {
            const newline = std.mem.findScalarPos(u8, text, cursor, '\n');

            cursor = if (newline) |at| @intCast(at + 1) else @intCast(text.len);

            continue;
        }

        break;
    }

    assert(cursor >= start);
    assert(cursor <= text.len);

    return cursor;
}

fn python_string_span_at(text: []const u8, offset: u32) ?u32 {
    assert(offset < text.len);
    assert(text.len <= std.math.maxInt(u32));

    const quote_offset = python_string_quote_offset(text, offset) orelse return null;
    const quote = text[quote_offset];
    const triple = quote_offset + 2 < text.len and
        text[quote_offset + 1] == quote and
        text[quote_offset + 2] == quote;

    const delim: u32 = if (triple) 3 else 1;
    var cursor: u32 = quote_offset + delim;
    var result: u32 = @intCast(text.len);

    for (0..text.len - quote_offset) |_| {
        if (cursor >= text.len) break;

        const byte = text[cursor];

        if (byte == '\\') {
            cursor = @min(cursor +| 2, @as(u32, @intCast(text.len)));

            continue;
        }

        if (triple) {
            const closes_triple = byte == quote and cursor + 2 < text.len and
                text[cursor + 1] == quote and text[cursor + 2] == quote;

            if (closes_triple) {
                result = cursor + 3;

                break;
            }
        } else {
            if (byte == quote) {
                result = cursor + 1;

                break;
            }

            if (byte == '\n') {
                result = cursor;

                break;
            }

            if (byte == '\r') {
                result = cursor;

                break;
            }
        }

        cursor += 1;
    }

    assert(result > offset);
    assert(result <= text.len);

    return result;
}

fn python_string_quote_offset(text: []const u8, offset: u32) ?u32 {
    assert(offset < text.len);
    assert(text.len <= std.math.maxInt(u32));

    switch (text[offset]) {
        '"', '\'' => return offset,
        else => {},
    }

    if (offset > 0) {
        if (is_identifier_part(text[offset - 1])) return null;
    }

    var count: u32 = 0;

    for (0..2) |_| {
        const position = offset + count;
        if (position >= text.len) return null;

        const byte = text[position];

        switch (byte) {
            '"', '\'' => return if (count > 0) position else null,
            else => {},
        }

        switch (std.ascii.toLower(byte)) {
            'b', 'f', 'r', 't', 'u' => {},
            else => return null,
        }

        count += 1;
    }

    const position = offset + count;
    if (position >= text.len) return null;

    switch (text[position]) {
        '"', '\'' => {
            assert(position > offset);

            return position;
        },
        else => return null,
    }
}

fn append_unquoted_python_string(
    literal: []const u8,
    out: *[quote_buffer_max]u8,
    out_length: *u32,
) bool {
    assert(literal.len <= std.math.maxInt(u32));
    assert(out_length.* <= quote_buffer_max);

    const quote_offset = python_string_quote_offset(literal, 0) orelse return true;
    const prefix = literal[0..quote_offset];
    var is_raw = false;

    for (prefix) |byte| {
        switch (std.ascii.toLower(byte)) {
            'r' => is_raw = true,
            'u' => {},
            else => return true,
        }
    }

    const quote = literal[quote_offset];
    const rest = literal[quote_offset..];
    const triple = rest.len >= 6 and rest[1] == quote and rest[2] == quote and
        rest[rest.len - 1] == quote and rest[rest.len - 2] == quote and
        rest[rest.len - 3] == quote;

    const delim: usize = if (triple) 3 else 1;
    if (rest.len < delim * 2) return true;
    if (rest[rest.len - 1] != quote) return true;

    const inner = rest[delim .. rest.len - delim];

    if (is_raw) return append_bytes(inner, out, out_length);
    return append_unescaped_bytes(inner, out, out_length);
}

fn append_bytes(bytes: []const u8, out: *[quote_buffer_max]u8, out_length: *u32) bool {
    assert(out_length.* <= quote_buffer_max);
    assert(bytes.len <= std.math.maxInt(u32));

    if (bytes.len > quote_buffer_max - out_length.*) return false;

    @memcpy(out[out_length.* .. out_length.* + bytes.len], bytes);
    out_length.* += @intCast(bytes.len);

    return true;
}

fn append_unescaped_bytes(bytes: []const u8, out: *[quote_buffer_max]u8, out_length: *u32) bool {
    assert(out_length.* <= quote_buffer_max);
    assert(bytes.len <= std.math.maxInt(u32));

    var index: usize = 0;

    for (0..bytes.len) |_| {
        if (index >= bytes.len) break;

        const byte = bytes[index];

        if (byte == '\\') {
            if (index + 1 < bytes.len) {
                if (!append_escaped_byte(bytes, &index, out, out_length)) return false;

                continue;
            }
        }

        if (!append_byte(byte, out, out_length)) return false;

        index += 1;
    }

    return true;
}

fn append_escaped_byte(
    bytes: []const u8,
    index: *usize,
    out: *[quote_buffer_max]u8,
    out_length: *u32,
) bool {
    assert(index.* + 1 < bytes.len);
    assert(out_length.* <= quote_buffer_max);

    const next = bytes[index.* + 1];

    index.* += 2;

    switch (next) {
        '\n' => return true,
        '\r' => {
            if (index.* < bytes.len) {
                if (bytes[index.*] == '\n') index.* += 1;
            }

            return true;
        },
        '\\', '"', '\'' => return append_byte(next, out, out_length),
        'n' => return append_byte('\n', out, out_length),
        'r' => return append_byte('\r', out, out_length),
        't' => return append_byte('\t', out, out_length),
        else => {
            if (!append_byte('\\', out, out_length)) return false;
            return append_byte(next, out, out_length);
        },
    }
}

fn append_byte(byte: u8, out: *[quote_buffer_max]u8, out_length: *u32) bool {
    assert(out_length.* <= quote_buffer_max);

    if (out_length.* >= quote_buffer_max) return false;

    out[out_length.*] = byte;
    out_length.* += 1;

    assert(out_length.* <= quote_buffer_max);

    return true;
}

fn preceded_by_dot(tokens: []const Token, index: u32) bool {
    assert(index < tokens.len);
    assert(tokens[index].exact_kind(ZigKind) == .question);

    var cursor = index;

    for (0..index) |_| {
        cursor -= 1;

        if (!Token.is_significant(tokens[cursor].kind)) continue;
        return tokens[cursor].exact_kind(ZigKind) == .dot;
    }

    return false;
}

fn zig_if_end(
    context: *const Context,
    returns: Span,
    tokens: []const Token,
    if_index: u32,
) u32 {
    assert(if_index < tokens.len);
    assert(returns.end() <= context.source.len);
    assert(tokens[if_index].exact_kind(ZigKind) == .if_keyword);
    assert(tokens[if_index].end() > returns.offset);

    const after_if = @min(returns.length, tokens[if_index].end() - returns.offset);

    assert(after_if > 0);
    assert(after_if <= returns.length);

    const next = for (if_index + 1..tokens.len) |position| {
        if (Token.is_significant(tokens[position].kind)) break @as(u32, @intCast(position));
    } else return after_if;

    if (!tokens[next].is_punctuation(.paren_open)) return after_if;

    const global_open = context.lexer_index_at(tokens[next].offset) orelse return after_if;
    const global_close = context.pairs.partner_of(global_open) orelse return after_if;
    const close_end = context.tokens[global_close].end();
    if (close_end > returns.end()) return after_if;

    assert(close_end > returns.offset);

    return close_end - returns.offset;
}

fn function_type_at(text: []const u8, offset: u32, markers: []const []const u8) ?u32 {
    assert(offset < text.len);
    assert(markers.len <= std.math.maxInt(u32));

    const marker = opener_at(text, offset, markers) orelse {
        return conventional_function_type_at(text, offset, markers);
    };

    const length: u32 = @intCast(marker.len);

    assert(offset + length <= text.len);

    if (!is_identifier_part(marker[marker.len - 1])) return length;

    const rest = std.mem.trimStart(u8, text[offset + length ..], scan.ascii_whitespace);
    if (std.mem.startsWith(u8, rest, "(")) return length;
    return null;
}

fn conventional_function_type_at(text: []const u8, offset: u32, markers: []const []const u8) ?u32 {
    assert(offset < text.len);
    assert(markers.len <= std.math.maxInt(u32));

    for (markers) |marker| {
        if (!std.mem.endsWith(u8, marker, "(")) continue;

        const word = std.mem.trimEnd(u8, marker[0 .. marker.len - 1], scan.ascii_whitespace);
        if (word.len == 0) continue;
        if (!std.mem.startsWith(u8, text[offset..], word)) continue;
        if (!bounded_before(&.{ .marker = word, .text = text }, offset)) continue;

        const spaced = std.mem.trimStart(u8, text[offset + word.len ..], scan.ascii_whitespace);
        if (!std.mem.startsWith(u8, spaced, "\"")) continue;

        const close = std.mem.findScalarPos(u8, spaced, 1, '"') orelse continue;
        const tail = std.mem.trimStart(u8, spaced[close + 1 ..], scan.ascii_whitespace);
        if (!std.mem.startsWith(u8, tail, "(")) continue;

        const length: u32 = @intCast(text.len - tail.len + 1 - offset);

        assert(length > word.len);
        assert(offset + length <= text.len);

        return length;
    }

    return null;
}

fn opener_at(text: []const u8, offset: u32, markers: []const []const u8) ?[]const u8 {
    assert(offset < text.len);

    const rest = text[offset..];

    for (markers) |marker| {
        assert(marker.len > 0);

        if (!std.mem.startsWith(u8, rest, marker)) continue;
        if (!bounded_before(&.{ .marker = marker, .text = text }, offset)) continue;
        if (!bounded_after(&.{ .marker = marker, .rest = rest })) continue;

        assert(offset + marker.len <= text.len);

        return marker;
    }

    return null;
}

fn bounded_before(
    options: *const struct { marker: []const u8, text: []const u8 },
    offset: u32,
) bool {
    assert(offset < options.text.len);
    assert(options.marker.len > 0);

    if (!is_identifier_part(options.marker[0])) return true;
    if (offset == 0) return true;
    return !is_identifier_part(options.text[offset - 1]);
}

fn bounded_after(options: *const struct { marker: []const u8, rest: []const u8 }) bool {
    assert(options.marker.len > 0);
    assert(options.marker.len <= options.rest.len);

    if (!is_identifier_part(options.marker[options.marker.len - 1])) return true;
    if (options.rest.len == options.marker.len) return true;
    return !is_identifier_part(options.rest[options.marker.len]);
}

fn opens(byte: u8) bool {
    const opened = switch (byte) {
        '(', '<', '[', '{' => true,
        else => false,
    };

    if (opened) assert(!closes(byte));
    if (opened) assert(!is_identifier_part(byte));

    return opened;
}

fn closes(byte: u8) bool {
    const closed = switch (byte) {
        ')', '>', ']', '}' => true,
        else => false,
    };

    if (closed) assert(!is_identifier_part(byte));
    if (closed) assert(!scan.is_ascii_whitespace(byte));

    return closed;
}

fn calls_a_function(text: []const u8, offset: u32) bool {
    assert(offset < text.len);
    assert(text[offset] == '(');

    if (offset == 0) return false;
    return is_identifier_part(text[offset - 1]);
}

fn closes_an_arrow(text: []const u8, offset: u32) bool {
    assert(offset < text.len);
    assert(text[offset] == '>');

    if (offset == 0) return false;
    return text[offset - 1] == '-' or text[offset - 1] == '=';
}

fn follows_a_lifetime(text: []const u8, comma: u32) bool {
    assert(comma < text.len);
    assert(text[comma] == ',');

    const before = std.mem.trimEnd(u8, text[0..comma], scan.ascii_whitespace);
    var start = before.len;

    for (0..before.len) |_| {
        if (!is_identifier_part(before[start - 1])) break;

        start -= 1;
    }

    if (start == 0) return false;
    return before[start - 1] == lifetime_mark;
}

fn opens_a_tuple(text: []const u8, offset: u32) bool {
    assert(offset < text.len);
    assert(text[offset] == '{');

    const before = std.mem.trimEnd(u8, text[0..offset], scan.ascii_whitespace);
    if (!std.mem.endsWith(u8, before, struct_word)) return false;

    const keyword_start = before.len - struct_word.len;

    if (keyword_start > 0) {
        if (is_identifier_part(before[keyword_start - 1])) return false;
    }

    const body = leading_trivia_skipped(text[offset + 1 ..]);
    const stripped = word_skipped(&.{ .text = body, .word = comptime_word });
    const member = leading_trivia_skipped(stripped);
    const name = member[0..field_name_length(member)];

    assert(name.len <= member.len);

    if (member.len == 0) return false;
    if (member[0] == '{') return false;
    if (member[0] == '}') return false;
    if (scan.word_in(&tuple_excluded_words, name)) return false;
    if (name.len == 0) return true;

    const after = leading_trivia_skipped(member[name.len..]);

    return !std.mem.startsWith(u8, after, ":");
}

fn field_name_length(text: []const u8) u32 {
    assert(text.len <= std.math.maxInt(u32));

    if (!std.mem.startsWith(u8, text, "@\"")) return types.identifier_length(text);

    var escaped = false;

    for (2..text.len) |position| {
        const byte = text[position];

        if (escaped) {
            escaped = false;

            continue;
        }

        if (byte == '\\') {
            escaped = true;

            continue;
        }

        if (byte == '"') {
            assert(position < text.len);

            return @intCast(position + 1);
        }
    }

    return 0;
}

fn leading_trivia_skipped(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    var rest = text;

    for (0..text.len + 1) |_| {
        rest = std.mem.trimStart(u8, rest, scan.ascii_whitespace);

        if (!std.mem.startsWith(u8, rest, "//")) break;

        const newline = std.mem.findScalar(u8, rest, '\n') orelse return "";
        rest = rest[newline + 1 ..];
    }

    assert(rest.len <= text.len);

    return rest;
}

fn word_skipped(options: *const struct { text: []const u8, word: []const u8 }) []const u8 {
    assert(options.word.len > 0);
    assert(options.text.len <= std.math.maxInt(u32));

    if (!std.mem.startsWith(u8, options.text, options.word)) return options.text;

    if (options.text.len > options.word.len) {
        if (is_identifier_part(options.text[options.word.len])) return options.text;
    }

    const rest = std.mem.trimStart(u8, options.text[options.word.len..], scan.ascii_whitespace);

    assert(rest.len < options.text.len);

    return rest;
}

fn continues_a_type(text: []const u8, offset: u32) bool {
    assert(offset <= text.len);

    const rest = std.mem.trimStart(u8, text[offset..], scan.ascii_whitespace);
    if (rest.len == 0) return false;

    assert(!scan.is_ascii_whitespace(rest[0]));

    if (is_identifier_part(rest[0])) return true;

    return switch (rest[0]) {
        '!', '*', '?', '[' => true,
        else => false,
    };
}

fn empty_type_alias(
    options: *const struct { body: []const u8, name: []const u8 },
    scope: Span,
) TypeAlias {
    assert(options.name.len > 0);
    assert(options.body.len <= alias_body_bytes_max);

    return .{
        .body = options.body,
        .name = options.name,
        .parameter_count = 0,
        .parameter_default_nodes = @splat(node_none),
        .parameter_defaults = @splat(""),
        .parameter_names = @splat(""),
        .scope = scope,
        .ts_node = node_none,
    };
}

fn alias_body_is_type(body: []const u8) bool {
    assert(body.len <= std.math.maxInt(u32));

    if (body.len == 0) return false;
    if (body.len > alias_body_bytes_max) return false;

    const first = body[0];
    if (std.ascii.isDigit(first)) return false;
    if (first == '"') return false;
    if (first == '\'') return false;
    if (first == '`') return false;
    return !std.mem.startsWith(u8, body, "fn ");
}

fn enclosing_scope_span(context: *const Context, view: View) Span {
    assert(view.span().end() <= context.source.len);

    const parent = view.parent() orelse {
        return .{ .length = @intCast(context.source.len), .offset = 0 };
    };

    const span = parent.span();

    assert(span.end() <= context.source.len);

    return span;
}

fn python_scope_span(context: *const Context, view: View) Span {
    assert(context.front.language == .python);
    assert(view.span().end() <= context.source.len);

    if (view.ancestor_of(.@"struct")) |class| return class.span();
    return .{ .length = @intCast(context.source.len), .offset = 0 };
}

fn type_parameter_hides(
    context: *const Context,
    options: *const struct { name: []const u8, offset: u32, scope: Span },
) bool {
    assert(options.name.len > 0);
    assert(options.scope.contains(options.offset));

    var current = context.function_at(options.offset);

    for (0..type_parameter_owners_max) |_| {
        const held = current orelse return false;
        if (held.span().length >= options.scope.length) return false;
        if (declares_a_type_parameter(context, held, options.name)) return true;

        current = enclosing_owner(held);
    }

    return false;
}

fn enclosing_owner(node: View) ?View {
    assert(node.index() < node.node_count());

    var ancestors = node.ancestors();

    for (0..ancestors.remaining) |_| {
        const ancestor = ancestors.next() orelse return null;

        switch (ancestor.category()) {
            .function, .lambda, .@"struct" => return ancestor,
            else => {},
        }
    }

    return null;
}

fn declares_a_type_parameter(context: *const Context, node: View, name: []const u8) bool {
    assert(name.len > 0);
    assert(node.span().end() <= context.source.len);

    const tokens = context.tokens_in(node.span());

    if (context.front.language == .odin) {
        for (tokens, 0..) |token, index| {
            if (token.kind == .block_start) return false;
            if (!std.mem.eql(u8, context.text(token), "$")) continue;
            if (index + 1 >= tokens.len) return false;
            if (std.mem.eql(u8, context.text(tokens[index + 1]), name)) return true;
        }

        return false;
    }

    const open = type_parameters_open(context, node, tokens) orelse return false;
    var depth: u32 = 0;
    var previous: []const u8 = "";

    for (tokens[open..]) |token| {
        if (!Token.is_significant(token.kind)) continue;

        const text = context.text(token);

        if (depth == 1) {
            if (std.mem.eql(u8, text, name)) {
                if (scan.word_in(&type_parameter_leads, previous)) return true;
            }
        }

        if (scan.word_in(&type_parameter_openers, text)) depth += 1;
        if (scan.word_in(&type_parameter_closers, text)) depth -|= 1;
        if (std.mem.eql(u8, text, ">>")) depth -|= 2;
        if (depth == 0) return false;

        previous = text;
    }

    return false;
}

fn type_parameters_open(context: *const Context, node: View, tokens: []const Token) ?u32 {
    assert(node.span().end() <= context.source.len);
    assert(tokens.len <= context.tokens.len);

    const opener = switch (context.front.language) {
        .go, .python => "[",
        .rust, .typescript => "<",
        .css, .javascript, .markup, .odin, .zig => return null,
    };

    const named_offset: u32 = if (node.name_token()) |named|
        context.front_token(named).offset
    else
        node.span().offset;

    var after_implementation = false;

    for (tokens, 0..) |token, index| {
        if (!Token.is_significant(token.kind)) continue;

        const text = context.text(token);

        if (after_implementation) {
            if (!std.mem.eql(u8, text, opener)) return null;
            return @intCast(index);
        }

        if (context.front.language == .rust) {
            if (std.mem.eql(u8, text, "impl")) {
                after_implementation = true;

                continue;
            }
        }

        if (context.front.language == .go) {
            if (token.offset < named_offset) {
                if (std.mem.eql(u8, text, opener)) return @intCast(index);

                continue;
            }
        }

        if (std.mem.eql(u8, text, "async")) continue;

        if (token.offset <= named_offset) {
            if (!std.mem.eql(u8, text, opener)) continue;
        }

        if (std.mem.eql(u8, text, opener)) return @intCast(index);
        return null;
    }

    return null;
}

fn go_alias_scope(context: *const Context, specification: View) Span {
    assert(context.front.language == .go);
    assert(specification.go.kind() == .type_spec);

    const declaration = specification.parent() orelse {
        return .{ .length = @intCast(context.source.len), .offset = 0 };
    };

    const holder = declaration.parent() orelse {
        return .{ .length = @intCast(context.source.len), .offset = 0 };
    };

    if (holder.go.kind() == .decl_stmt) {
        if (holder.parent()) |block| return block.span();
    }

    return .{ .length = @intCast(context.source.len), .offset = 0 };
}

fn child_after_python_token(view: scylla.python.View, position: u32) ?scylla.python.View {
    assert(position >= view.token_start());
    assert(position < view.token_end());

    var children = view.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.token_start() > position) return child;
    }

    return null;
}

fn child_after_rust_token(view: scylla.rust.View, position: u32) ?scylla.rust.View {
    assert(position >= view.token_start());
    assert(position < view.token_end());

    var children = view.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.token_start() > position) return child;
    }

    return null;
}

fn child_after_javascript_token(view: JavascriptView, position: u32) ?JavascriptView {
    assert(position >= view.token_start());
    assert(position < view.token_end());

    var children = view.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.token_start() > position) return child;
    }

    return null;
}

fn collect_rust_alias_parameters(
    context: *const Context,
    view: scylla.rust.View,
    entry: *TypeAlias,
) void {
    assert(context.front.language == .rust);
    assert(entry.parameter_count == 0);

    const generics = view.child_first_of(.generics) orelse return;
    var parameters = generics.children_of(.type_param);

    for (0..parameters.remaining) |_| {
        const parameter = parameters.next() orelse break;
        if (entry.parameter_count >= alias_parameter_count_max) break;

        const ident = parameter.child_first_of(.ident) orelse continue;
        const slot = entry.parameter_count;

        entry.parameter_names[slot] = scan.trim_ascii(ident.text(context.source));

        if (parameter.token_first(.equal)) |parameter_eq| {
            if (child_after_rust_token(parameter, parameter_eq)) |default_view| {
                entry.parameter_defaults[slot] = scan.trim_ascii(default_view.text(context.source));
            }
        }

        entry.parameter_count += 1;
    }
}

fn collect_typescript_alias_parameters(
    context: *const Context,
    view: JavascriptView,
    entry: *TypeAlias,
) void {
    assert(context.front.language == .typescript);
    assert(entry.parameter_count == 0);

    const parameters_view = view.child_first_of(.type_parameters) orelse return;
    var parameters = parameters_view.children_of(.type_parameter);

    for (0..parameters.remaining) |_| {
        const parameter = parameters.next() orelse break;
        if (entry.parameter_count >= alias_parameter_count_max) break;

        const name_view = parameter.child_first_of(.type_identifier) orelse continue;
        const slot = entry.parameter_count;

        entry.parameter_names[slot] = scan.trim_ascii(name_view.text(context.source));

        if (parameter.child_first_of(.default_type)) |default_holder| {
            if (default_holder.child_first()) |default_node| {
                entry.parameter_default_nodes[slot] = default_node.index();
            }
        }

        entry.parameter_count += 1;
    }
}

fn preceded_by_path_text(text: []const u8, offset: u32) bool {
    assert(offset > 0);
    assert(offset <= text.len);

    var cursor = offset;

    for (0..offset) |_| {
        cursor -= 1;

        if (scan.is_ascii_whitespace(text[cursor])) continue;
        if (text[cursor] != ':') return false;
        return cursor > 0 and text[cursor - 1] == ':';
    }

    return false;
}

fn skip_spaces_text(text: []const u8, start: u32) u32 {
    assert(start <= text.len);
    assert(text.len <= std.math.maxInt(u32));

    var cursor = start;

    for (0..text.len - start) |_| {
        if (!scan.is_ascii_whitespace(text[cursor])) break;

        cursor += 1;
    }

    assert(cursor <= text.len);

    return cursor;
}

fn parse_generic_arguments(
    text: []const u8,
    options: struct { close_char: u8, open_char: u8, open_position: u32 },
    skip_lifetimes: bool,
    arguments: *[alias_parameter_count_max][]const u8,
    argument_count: *u32,
) ?u32 {
    assert(options.open_position < text.len);
    assert(text[options.open_position] == options.open_char);

    var angle_depth: u32 = if (options.open_char == '<') 1 else 0;
    var bracket_depth: u32 = if (options.open_char == '[') 1 else 0;
    var paren_depth: u32 = 0;
    var start = options.open_position + 1;

    for (options.open_position + 1..text.len) |position| {
        const byte = text[position];
        const byte_opens = byte == '(' or byte == '{';
        if (byte_opens) paren_depth += 1;

        const byte_closes = byte == ')' or byte == '}';
        if (byte_closes) paren_depth -|= 1;
        if (byte == '[') bracket_depth += 1;
        if (byte == ']') bracket_depth -|= 1;

        if (byte == '<') angle_depth += 1;

        if (byte == '>') {
            if (!closes_an_arrow(text, @intCast(position))) angle_depth -|= 1;
        }

        const closed = byte == options.close_char and
            angle_depth == 0 and
            bracket_depth == 0 and
            paren_depth == 0;

        const at_comma = byte == ',' and
            paren_depth == 0 and
            angle_depth == @intFromBool(options.open_char == '<') and
            bracket_depth == @intFromBool(options.open_char == '[');

        const ends_argument = closed or at_comma;

        if (ends_argument) {
            const segment = scan.trim_ascii(text[start..position]);

            if (segment.len > 0) {
                const is_lifetime = skip_lifetimes and segment[0] == lifetime_mark;
                const kept = !is_lifetime and argument_count.* < alias_parameter_count_max;

                if (kept) {
                    arguments[argument_count.*] = segment;
                    argument_count.* += 1;
                }
            }

            if (closed) return @intCast(position);

            start = @intCast(position + 1);
        }
    }

    return null;
}

fn substitute_alias_body(
    alias: *const TypeAlias,
    arguments: []const []const u8,
    out: *[quote_buffer_max]u8,
    out_length: *u32,
) bool {
    assert(alias.parameter_count <= alias_parameter_count_max);
    assert(out_length.* <= quote_buffer_max);

    const body = alias.body;
    var cursor: u32 = 0;

    for (0..body.len) |_| {
        if (cursor >= body.len) break;

        const byte = body[cursor];
        const opens_word = !std.ascii.isDigit(byte) and is_identifier_part(byte);

        if (opens_word) {
            const length = types.identifier_length(body[cursor..]);
            const word = body[cursor .. cursor + length];
            const dot_previous = cursor > 0 and body[cursor - 1] == '.';

            const replacement = if (dot_previous)
                null
            else
                alias_parameter_replacement(alias, arguments, word);

            if (!append_bytes(replacement orelse word, out, out_length)) return false;

            cursor += length;

            continue;
        }

        if (!append_byte(byte, out, out_length)) return false;

        cursor += 1;
    }

    return true;
}

fn alias_parameter_replacement(
    alias: *const TypeAlias,
    arguments: []const []const u8,
    word: []const u8,
) ?[]const u8 {
    assert(alias.parameter_count <= alias_parameter_count_max);
    assert(word.len > 0);

    for (0..alias.parameter_count) |slot| {
        if (!std.mem.eql(u8, alias.parameter_names[slot], word)) continue;
        if (slot < arguments.len) return arguments[slot];
        if (alias.parameter_defaults[slot].len > 0) return alias.parameter_defaults[slot];
        return null;
    }

    return null;
}

fn flag_layers(
    context: *const Context,
    type_aliases: *const TypeAliases,
    text: []const u8,
    scope_offset: u32,
) u32 {
    assert(text.len <= context.source.len);
    assert(type_aliases.count <= type_alias_count_max);
    assert(scope_offset <= context.source.len);

    if (!reads_results(context)) return 0;

    const inner = tuple_inner(scan.trim_ascii(text)) orelse text;
    var depth: u32 = 0;
    var layers: u32 = 0;
    var ordinal: u32 = 0;
    var start: u32 = 0;

    for (inner, 0..) |byte, position| {
        if (opens(byte)) {
            depth += 1;

            continue;
        }

        if (closes(byte)) {
            depth -|= 1;

            continue;
        }

        if (byte != ',') continue;
        if (depth > 0) continue;
        if (ordinal >= result_count_max) continue;

        layers += result_layer(context, type_aliases, inner[start..position], .{
            .ordinal = ordinal,
            .scope_offset = scope_offset,
        });
        ordinal += 1;
        start = @intCast(position + 1);
    }

    assert(ordinal <= result_count_max);
    assert(start <= inner.len);
    assert(layers <= ordinal);

    const total = layers + result_layer(context, type_aliases, inner[start..], .{
        .ordinal = ordinal,
        .scope_offset = scope_offset,
    });

    assert(total <= ordinal + 1);

    return total;
}

fn tuple_inner(text: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, "(")) return null;

    const rest = text[1..];
    var depth: u32 = 1;

    for (rest, 0..) |byte, position| {
        if (opens(byte)) depth += 1;
        if (closes(byte)) depth -= 1;
        if (depth > 0) continue;
        if (position + 1 < rest.len) return null;

        assert(position + 1 == rest.len);

        return rest[0..position];
    }

    assert(depth > 0);

    return null;
}

fn result_layer(
    context: *const Context,
    type_aliases: *const TypeAliases,
    result: []const u8,
    options: struct { ordinal: u32, scope_offset: u32 },
) u32 {
    assert(result.len <= context.source.len);
    assert(options.ordinal <= result_count_max);

    const text = scan.trim_ascii(result);
    if (text.len == 0) return 0;

    if (options.ordinal == 0) {
        return if (names_a_nil(context, type_aliases, text, options.scope_offset)) 1 else 0;
    }

    const space = std.mem.findScalarLast(u8, text, ' ');
    const spelled = if (space) |at| text[at + 1 ..] else text;

    assert(spelled.len > 0);

    for (context.conventions.result_flag_types) |flag| {
        if (names_a_flag(&.{ .flag = flag, .spelled = spelled })) return 1;
    }

    return 0;
}

fn names_a_nil(
    context: *const Context,
    type_aliases: *const TypeAliases,
    text: []const u8,
    scope_offset: u32,
) bool {
    assert(text.len > 0);
    assert(type_aliases.count <= type_alias_count_max);
    assert(scope_offset <= context.source.len);

    const spelled = result_type_first(context.front.language, text);

    if (matches_nil_prefix(context, text)) return true;
    if (matches_nil_prefix(context, spelled)) return true;

    var current = spelled;

    for (0..alias_expand_depth_max) |_| {
        const name_length = types.identifier_length(current);
        if (name_length == 0) return false;

        const name = current[0..name_length];
        const rest = scan.trim_ascii(current[name_length..]);

        if (rest.len > 0) {
            if (rest[0] != '[') return false;
        }

        const index = type_aliases.find_index(name, scope_offset) orelse return false;
        const alias = &type_aliases.entries[index];

        if (current.ptr == spelled.ptr) {
            if (type_parameter_hides(context, &.{
                .name = name,
                .offset = scope_offset,
                .scope = alias.scope,
            })) return false;
        }

        const resolved = alias.body;
        if (matches_nil_prefix(context, resolved)) return true;
        if (std.mem.eql(u8, resolved, current)) return false;

        current = resolved;
    }

    return false;
}

fn result_type_first(language: Language, text: []const u8) []const u8 {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    if (language == .odin) {
        for (text, 0..) |byte, position| {
            if (opens(byte)) break;
            if (byte == '"') break;
            if (byte != ':') continue;

            return std.mem.trimStart(u8, text[position + 1 ..], scan.ascii_whitespace);
        }

        return text;
    }

    const space = std.mem.findScalar(u8, text, ' ');
    const after = if (space) |at| text[at + 1 ..] else text;

    return std.mem.trimStart(u8, after, scan.ascii_whitespace);
}

fn matches_nil_prefix(context: *const Context, text: []const u8) bool {
    assert(text.len <= context.source.len);
    if (text.len == 0) return false;

    for (context.conventions.result_nil_prefixes) |prefix| {
        if (names_a_prefix(&.{ .prefix = prefix, .text = text })) return true;
    }

    if (context.front.language == .go) {
        for (go_extra_nil_prefixes) |prefix| {
            if (names_a_prefix(&.{ .prefix = prefix, .text = text })) return true;
        }
    }

    if (context.front.language == .odin) {
        for (odin_result_nil_prefixes) |prefix| {
            if (names_a_prefix(&.{ .prefix = prefix, .text = text })) return true;
        }
    }

    return false;
}

fn names_a_prefix(options: *const struct { prefix: []const u8, text: []const u8 }) bool {
    assert(options.prefix.len > 0);

    if (is_identifier_part(options.prefix[options.prefix.len - 1])) return types.names_exactly(&.{
        .name = options.prefix,
        .text = options.text,
    });

    const named = std.mem.startsWith(u8, options.text, options.prefix);

    if (named) assert(options.text.len >= options.prefix.len);

    return named;
}

fn names_a_flag(options: *const struct { flag: []const u8, spelled: []const u8 }) bool {
    assert(options.flag.len > 0);
    if (!std.mem.endsWith(u8, options.spelled, options.flag)) return false;

    const head = options.spelled[0 .. options.spelled.len - options.flag.len];

    assert(head.len < options.spelled.len);

    if (head.len == 0) return true;
    return !std.ascii.isAlphanumeric(head[head.len - 1]);
}

fn expect_count(language: Language, source: []const u8, expected: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

test "a stacked return type is reported" {
    const source = "fn read() -> Option<Option<u32>> {\n    return None;\n}\n";
    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "2 layers") != null);
}

test "two different wrappers on one path are reported" {
    try expect_count(.rust, "fn read() -> Result<Option<u32>, Error> {\n    Ok(None)\n}\n", 1);
    try expect_count(.rust, "fn read() -> Option<Result<u32, Error>> {\n    None\n}\n", 1);
    try expect_count(.zig, "fn read() !?u32 {\n    return null;\n}\n", 1);
    try expect_count(.zig, "fn read() anyerror!?u32 {\n    return null;\n}\n", 1);
}

test "a wrapper inside a tuple is the same path" {
    const source = "fn read() -> Option<(String, Option<String>)> {\n    None\n}\n";

    try expect_count(.rust, source, 1);
    try testing.expect_quiet(@This(), .rust, "fn read() -> Option<(u32, u32)> {\n    None\n}\n");
}

test "the error of a result is another path" {
    const alone = "fn run(a: u32) -> Result<(), Option<Error>> {\n    Ok(())\n}\n";
    const bound = "fn run<'a>(a: &'a u32) -> Result<'a, Option<u32>> {\n    Ok(None)\n}\n";
    const both = "fn run(a: u32) -> Result<Option<u32>, Option<Error>> {\n    Ok(None)\n}\n";
    const inner = "fn run(a: u32) -> Result<u32, Option<Result<u32, Error>>> {\n    Ok(a)\n}\n";

    try testing.expect_quiet(@This(), .rust, alone);
    try expect_count(.rust, bound, 1);
    try expect_count(.rust, both, 1);
    try expect_count(.rust, inner, 1);
}

test "a wrapper inside a container is another path" {
    const source = "fn read() -> Option<Vec<Option<u32>>> {\n    None\n}\n";
    const python = "def read() -> Optional[list[Optional[int]]]:\n    return None\n";
    const odin = "package fixture\n\nread :: proc() -> Maybe([]Maybe(int)) {\n    return nil\n}\n";
    const zig = "fn read() ?struct { a: ?u32 } {\n    return null;\n}\n";
    const sliced = "fn read() ?[]?u32 {\n    return null;\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
    try testing.expect_quiet(@This(), .python, python);
    try testing.expect_quiet(@This(), .odin, odin);
    try testing.expect_quiet(@This(), .zig, zig);
    try testing.expect_quiet(@This(), .zig, sliced);
}

test "a python none union stacks on an optional" {
    const source = "def read() -> Optional[int] | None:\n    return None\n";
    const nested = "def read() -> Optional[Union[int, None]]:\n    return None\n";
    const single = "def read() -> int | None:\n    return None\n";

    try expect_count(.python, source, 1);
    try expect_count(.python, nested, 1);
    try testing.expect_quiet(@This(), .python, single);
}

test "an odin flag result counts as a layer" {
    const source = "package fixture\n\nread :: proc() -> (Maybe(int), Error) {\n" ++
        "    return nil, nil\n}\n";

    const flagged = "package fixture\n\nread :: proc() -> (int, bool, Error) {\n" ++
        "    return 0, false, nil\n}\n";

    const single = "package fixture\n\nread :: proc() -> (int, bool) {\n    return 0, false\n}\n";

    try expect_count(.odin, source, 1);
    try expect_count(.odin, flagged, 1);
    try testing.expect_quiet(@This(), .odin, single);
}

test "a go result list counts its optional dimensions" {
    const source = "package fixture\n\nfunc read() (*int, bool, error) {\n" ++
        "\treturn nil, false, nil\n}\n";

    const pointer = "package fixture\n\nfunc read() (*int, error) {\n\treturn nil, nil\n}\n";
    const value = "package fixture\n\nfunc read() (int, error) {\n\treturn 0, nil\n}\n";
    const sliced = "package fixture\n\nfunc read() ([]int, error) {\n\treturn nil, nil\n}\n";

    try expect_count(.go, source, 1);
    try expect_count(.go, pointer, 1);
    try testing.expect_quiet(@This(), .go, value);
    try testing.expect_quiet(@This(), .go, sliced);
}

test "a typescript union counts its absent members" {
    const source = "function read(): number | null | undefined {\n    return null;\n}\n";

    const promised = "async function read(): Promise<number | null | undefined> {\n" ++
        "    return null;\n}\n";

    const single = "function read(): number | null {\n    return null;\n}\n";
    const named = "function read(): Nullable<number> {\n    return null;\n}\n";

    try expect_count(.typescript, source, 1);
    try expect_count(.typescript, promised, 1);
    try testing.expect_quiet(@This(), .typescript, single);
    try testing.expect_quiet(@This(), .typescript, named);
}

test "one layer is quiet" {
    try testing.expect_quiet(@This(), .rust, "fn read() -> Option<u32> {\n    return None;\n}\n");
}

test "a zig error option is reported" {
    try expect_count(.zig, "fn read() !!u32 {\n    return 0;\n}\n", 1);
}

test "a zig tuple carries the count" {
    const tuple = "pub fn read() !struct { u32, ?u32 } {\n    return .{ 1, null };\n}\n";
    const fixed = "fn read() ?struct { comptime u32 = 5, ?u32 } {\n    return null;\n}\n";

    const named = "fn read() !struct { a: u32, b: ?u32 } {\n" ++
        "    return .{ .a = 1, .b = null };\n}\n";

    try expect_count(.zig, tuple, 1);
    try expect_count(.zig, fixed, 1);
    try testing.expect_quiet(@This(), .zig, named);
}

test "a generic spelled as a call starts a new path" {
    const listed = "fn read() ?std.ArrayList(?u32) {\n    return null;\n}\n";
    const mapped = "fn read() !std.AutoHashMap(u32, ?u32) {\n    return error.Fail;\n}\n";

    const local = "fn Maybe(comptime T: type) type {\n    return ?T;\n}\n\n" ++
        "fn read() !Maybe(?u32) {\n    return null;\n}\n";

    const odin = "package fixture\n\nread :: proc() -> Maybe(Small_Array(4, Maybe(int))) {\n" ++
        "    return nil\n}\n";

    try testing.expect_quiet(@This(), .zig, listed);
    try testing.expect_quiet(@This(), .zig, mapped);
    try testing.expect_quiet(@This(), .zig, local);
    try testing.expect_quiet(@This(), .odin, odin);
}

test "the return of a function type starts a new path" {
    const zig = "fn read() ?*const fn () ?u32 {\n    return null;\n}\n";
    const stacked = "fn read() !?*const fn () void {\n    return null;\n}\n";
    const rust = "fn read() -> Option<fn() -> Option<u32>> {\n    None\n}\n";
    const boxed = "fn read() -> Option<Box<dyn Fn() -> Option<u32>>> {\n    None\n}\n";

    const odin = "package fixture\n\nread :: proc() -> Maybe(proc() -> Maybe(int)) {\n" ++
        "    return nil\n}\n";

    const conventional = "package fixture\n\n" ++
        "read :: proc() -> Maybe(proc \"c\" () -> Maybe(int)) {\n    return nil\n}\n";

    const typescript = "function read(): (() => number | null) | undefined {\n" ++
        "    return undefined;\n}\n";

    const python = "def read() -> Optional[Callable[[], int] | None]:\n    return None\n";

    try testing.expect_quiet(@This(), .zig, zig);
    try expect_count(.zig, stacked, 1);
    try testing.expect_quiet(@This(), .rust, rust);
    try testing.expect_quiet(@This(), .rust, boxed);
    try testing.expect_quiet(@This(), .odin, odin);
    try testing.expect_quiet(@This(), .odin, conventional);
    try testing.expect_quiet(@This(), .typescript, typescript);
    try expect_count(.python, python, 1);
}

test "the return of an async closure trait starts a new path" {
    const rust = "pub fn read() -> Option<impl AsyncFn() -> Option<u32>> {\n" ++
        "    Some(async || Some(1))\n}\n\n" ++
        "pub fn read_mut() -> Option<impl AsyncFnMut() -> Option<u32>> {\n" ++
        "    Some(async || Some(1))\n}\n\n" ++
        "pub fn read_once() -> Option<impl AsyncFnOnce() -> Option<u32>> {\n" ++
        "    Some(async || Some(1))\n}\n";

    try testing.expect_quiet(@This(), .rust, rust);
}

test "a python union and a pipe count their members alike" {
    const reported = [_][]const u8{
        "def read() -> int | None | None:\n    return None\n",
        "def read() -> Union[int, None, None]:\n    return None\n",
        "def read() -> Union[Optional[int], None]:\n    return None\n",
        "def read() -> Optional[Union[int, None]]:\n    return None\n",
    };

    const quiet = [_][]const u8{
        "def read() -> Union[int, None]:\n    return None\n",
        "def read() -> Union[dict[str, None], None]:\n    return None\n",
    };

    for (reported) |source| {
        try expect_count(.python, source, 1);
    }

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }
}

test "a zig return attribute precedes the measured return type" {
    const reported = [_][]const u8{
        "fn f() align(16) !?u32 {\n    return null;\n}\n",
        "fn f() addrspace(.generic) !?u32 {\n    return null;\n}\n",
        "fn f() linksection(\"a!b?c\") !?u32 {\n    return null;\n}\n",
    };

    const quiet = "fn f() linksection(\"a!b?c\") u32 {\n    return 0;\n}\n";

    for (reported) |source| {
        try expect_count(.zig, source, 1);
    }

    try testing.expect_quiet(@This(), .zig, quiet);
}

test "a zig conditional, inequality, or optional unwrap is no stacked layer" {
    const quiet = [_][]const u8{
        "fn f(comptime T: type) if (T != u8 and T != u16) u8 else void {\n    return 0;\n}\n",
        "fn f() @TypeOf(a.?.b.?) {\n    return 0;\n}\n",
        "fn f() ?@typeInfo(F).@\"fn\".return_type.? {\n    return null;\n}\n",
        "fn f(comptime a: u32) if (a == 1) ?u8 else ?u16 {\n    return null;\n}\n",
    };

    const reported = [_][]const u8{
        "fn f(comptime a: u32) if (a == 1) !?u8 else ?u16 {\n    return null;\n}\n",
        "fn f(comptime a: u32) !if (a == 1) u8 else ?u16 {\n    return null;\n}\n",
    };

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .zig, source);
    }

    for (reported) |source| {
        try expect_count(.zig, source, 1);
    }
}

test "a zig named struct after a comment or quoted field is no tuple" {
    const quiet = [_][]const u8{
        "fn f() !struct {\n    /// doc\n    a: u32,\n    b: ?u32,\n} {\n" ++
            "    return .{ .a = 1, .b = null };\n}\n",
        "fn f() !struct {\n    // comment\n    a: u32,\n    b: ?u32,\n} {\n" ++
            "    return .{ .a = 1, .b = null };\n}\n",
        "fn f() !struct { @\"a\": u32, b: ?u32 } {\n    return .{ .a = 1, .b = null };\n}\n",
    };

    const tuple = "fn f() !struct {\n    /// doc\n    u32,\n    ?u32,\n} {\n" ++
        "    return .{ 1, null };\n}\n";

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .zig, source);
    }

    try expect_count(.zig, tuple, 1);
}

test "a string literal or comment inside a return type carries no optionality" {
    const python_quiet = [_][]const u8{
        "def f() -> Annotated[int, \"None when the row is None\"]:\n    return 0\n",
        "def f() -> Literal[\"None of None\"]:\n    return \"None of None\"\n",
        "def f() -> (\n    int  # Never None\n    | None\n):\n    return None\n",
    };

    const zig_quiet = "fn f() !G(\"what? really!\") {\n    return error.Fail;\n}\n";

    for (python_quiet) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }

    try testing.expect_quiet(@This(), .zig, zig_quiet);
}

test "a python quoted forward reference counts its optional layers" {
    const reported = [_][]const u8{
        "def f() -> \"Optional[Optional[int]]\":\n    return None\n",
        "def f() -> Optional[\"Node | None\"]:\n    return None\n",
        "def f() -> \"Node | None\" | None:\n    return None\n",
        "def f() -> \"Optional['Node | None']\":\n    return None\n",
        "def f() -> \"Optional[\\\"Node | None\\\"]\":\n    return None\n",
        "def f() -> (\n    \"Optional[\"\n    \"Optional[int]]\"\n):\n    return None\n",
        "def f() -> Annotated[\"Optional[Optional[int]]\", \"None\"]:\n    return None\n",
        "def f() -> r\"Optional[Optional[int]]\":\n    return None\n",
    };

    const quiet = [_][]const u8{
        "def f() -> \"Optional[int]\":\n    return None\n",
        "def f() -> \"Node\" | None:\n    return None\n",
        "def f() -> \"list[Optional[int]]\" | None:\n    return None\n",
        "def f() -> Literal[\"None | None\"]:\n    return \"None | None\"\n",
        "def f() -> Annotated[int, \"Optional[int]\"]:\n    return 0\n",
        "def f() -> Annotated[int, Meta(\"None | None\")]:\n    return 0\n",
        "def f() -> \"Literal['None | None']\":\n    return \"None | None\"\n",
        "def f() -> \"Annotated[int, 'Optional[int]']\":\n    return 0\n",
    };

    for (reported) |source| {
        try expect_count(.python, source, 1);
    }

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }
}

test "a closed union, promise, or parenthesized group propagates its layers" {
    const python_reported = [_][]const u8{
        "def a() -> Union[int, None] | None:\n    return None\n",
        "def b() -> (int | None) | None:\n    return None\n",
        "def c() -> Union[Union[int, None], None]:\n    return None\n",
        "def d() -> ((int | None)) | None:\n    return None\n",
        "def e() -> Optional[int] | None:\n    return None\n",
    };

    const python_quiet = [_][]const u8{
        "def a() -> Union[int, None]:\n    return None\n",
        "def b() -> list[Optional[int]] | None:\n    return None\n",
        "def c() -> (int | None):\n    return None\n",
    };

    const ts_reported = [_][]const u8{
        "function a(): Promise<number | null> | undefined {\n    return undefined;\n}\n",
        "function b(): Promise<Promise<number | null> | null> {\n" ++
            "    return Promise.resolve(null);\n}\n",
        "function c(): (number | null) | undefined {\n    return undefined;\n}\n",
    };

    const ts_quiet = [_][]const u8{
        "function a(): Promise<number> | null {\n    return null;\n}\n",
        "function b(): Promise<number | null> {\n    return Promise.resolve(null);\n}\n",
        "function c(): Promise<Array<number | null>> | null {\n    return null;\n}\n",
    };

    for (python_reported) |source| {
        try expect_count(.python, source, 1);
    }

    for (python_quiet) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }

    for (ts_reported) |source| {
        try expect_count(.typescript, source, 1);
    }

    for (ts_quiet) |source| {
        try testing.expect_quiet(@This(), .typescript, source);
    }
}

test "a python awaitable or coroutine return slot is transparent" {
    const reported = [_][]const u8{
        "def a() -> Optional[Awaitable[Optional[int]]]:\n    return None\n",
        "def b() -> None | Awaitable[Optional[int]]:\n    return None\n",
        "def c() -> Optional[Coroutine[Any, Any, Optional[int]]]:\n    return None\n",
        "def d() -> Awaitable[Optional[int]] | None:\n    return None\n",
        "def e() -> Coroutine[Any, Any, Optional[int]] | None:\n    return None\n",
        "def f() -> Optional[collections.abc.Awaitable[Optional[int]]]:\n    return None\n",
        "def g() -> Optional[typing.Coroutine[Any, Any, Optional[int]]]:\n    return None\n",
    };

    const quiet = [_][]const u8{
        "def a() -> Awaitable[Optional[int]]:\n    return fetch()\n",
        "def b() -> Coroutine[Any, Any, Optional[int]]:\n    return fetch()\n",
        "def c() -> Optional[Coroutine[Optional[int], None, int]]:\n    return None\n",
        "def d() -> Coroutine[Optional[int], Optional[str], int] | None:\n    return None\n",
    };

    for (reported) |source| {
        try expect_count(.python, source, 1);
    }

    for (quiet) |source| {
        try testing.expect_quiet(@This(), .python, source);
    }
}

test "a foreign signature is exempt from simple return type" {
    const zig_quiet = [_][]const u8{
        "extern fn first() ??u8;\n",
        "pub extern \"c\" fn second() ?*?*u8;\n",
        "extern fn third() anyerror!?u8;\n",
        "export fn fourth() ?*?*u8 {\n    return null;\n}\n",
        "fn fifth() callconv(.c) ?*?*u8 {\n    return null;\n}\n",
        "pub fn sixth(\n    a: u32,\n) callconv(.c) ?*?*u8 {\n    _ = a;\n    return null;\n}\n",
    };

    const zig_reported = [_][]const u8{
        "pub fn fourth() ??u8 {\n    return null;\n}\n",
        "fn with_cb(cb: *const fn () callconv(.c) void) ??u8 {\n    _ = cb;\n    return null;\n}\n",
    };

    const rust_quiet = [_][]const u8{
        "extern \"C\" {\n    fn first() -> Option<Option<i32>>;\n}\n",
        "unsafe extern \"C\" {\n    fn second() -> Option<Option<i32>>;\n}\n",
        "pub extern \"C\" fn third() -> Option<Option<i32>> {\n    None\n}\n",
    };

    const rust_reported = [_][]const u8{
        "pub fn fourth() -> Option<Option<i32>> {\n    None\n}\n",
        "fn with_cb(cb: extern \"C\" fn()) -> Option<Option<i32>> {\n" ++
            "    let _ = cb;\n    None\n}\n",
    };

    const odin_quiet = [_][]const u8{
        "package main\n\nforeign lib {\n    first :: proc() -> Maybe(Maybe(int)) ---\n}\n",
        "package main\n\nsecond :: proc \"c\" () -> Maybe(Maybe(int)) {\n    return nil\n}\n",
    };

    const odin_reported = "package main\n\n" ++
        "plain :: proc() -> Maybe(Maybe(int)) {\n    return nil\n}\n";

    for (zig_quiet) |source| try testing.expect_quiet(@This(), .zig, source);
    for (zig_reported) |source| try expect_count(.zig, source, 1);
    for (rust_quiet) |source| try testing.expect_quiet(@This(), .rust, source);
    for (rust_reported) |source| try expect_count(.rust, source, 1);
    for (odin_quiet) |source| try testing.expect_quiet(@This(), .odin, source);

    try expect_count(.odin, odin_reported, 1);
}

test "a renamed python typing import counts as the original wrapper" {
    const reported = [_][]const u8{
        "from typing import Optional as Opt\n\ndef a() -> Opt[Opt[int]]:\n    return None\n",
        "from typing import Optional as Opt\n\ndef c() -> Opt[int] | None:\n    return None\n",
        "from typing_extensions import Optional as TeOpt\n\n" ++
            "def d() -> TeOpt[int] | None:\n    return None\n",
        "from typing import Union as U\n\ndef b() -> U[int, None] | None:\n    return None\n",
        "from typing_extensions import Union as TeU\n\n" ++
            "def e() -> TeU[int, None] | None:\n    return None\n",
        "from typing import Optional as Opt, Union as U\n\n" ++
            "def f() -> \"Opt[Opt[int]]\":\n    return None\n",
        "from typing import Union as U\n\ndef g() -> \"U[int, None]\" | None:\n    return None\n",
        "from typing import Awaitable as Aw\n\n" ++
            "def h() -> Optional[Aw[Optional[int]]]:\n    return None\n",
        "from collections.abc import Coroutine as Coro\n\n" ++
            "def i() -> Optional[Coro[Any, Any, Optional[int]]]:\n    return None\n",
        "import typing as t\nOpt = t.Optional\n\ndef j() -> Opt[int] | None:\n    return None\n",
    };

    const quiet = [_][]const u8{
        "from typing import Optional as Opt\n\ndef a() -> Opt[int]:\n    return None\n",
        "from typing import Union as U\n\ndef b() -> U[int, None]:\n    return None\n",
        "from typing import Union as U\n\ndef c() -> U[dict[str, None], None]:\n    return None\n",
        "from mymod import Optional as Opt, Union as U\n\n" ++
            "def d() -> Opt[Opt[int]]:\n    return None\n\n" ++
            "def e() -> U[int, None] | None:\n    return None\n",
        "from typing import Optional as Opt\n\n" ++
            "def f() -> other.Opt[other.Opt[int]]:\n    return None\n",
        "from typing import Annotated as Ann, Literal as Lit\n\n" ++
            "def g() -> Ann[int, \"None | None\"]:\n    return 0\n\n" ++
            "def h() -> Lit[\"None | None\"]:\n    return \"None | None\"\n",
    };

    for (reported) |source| try expect_count(.python, source, 1);
    for (quiet) |source| try testing.expect_quiet(@This(), .python, source);
}

test "a python line continuation backslash is omitted from the message" {
    const source = "def n() -> Optional[int] \\\n        | None:\n    return None\n";
    var findings = try testing.analyze(@This(), .python, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "Optional[int] | None") != null);
    try std.testing.expect(std.mem.findScalar(u8, findings.message(0), '\\') == null);
}

test "a typescript type predicate or assertion function is quiet" {
    const quiet = "function is_absent(x: unknown): x is null | undefined {\n" ++
        "    return x == null;\n}\n\n" ++
        "function assert_present(x: unknown): asserts x is string | null | undefined {\n" ++
        "    void x;\n}\n\n" ++
        "class Box {\n    is_empty(): this is A | null | undefined {\n" ++
        "        return false;\n    }\n}\n\n" ++
        "const guard = (x: unknown): x is null | undefined => x == null;\n";

    try testing.expect_quiet(@This(), .typescript, quiet);
}

test "a typescript object type separates its members and ignores names and keyof" {
    const quiet = [_][]const u8{
        "function f(): { a: number | undefined; b: string | undefined } {\n" ++
            "    return { a: undefined, b: undefined };\n}\n",
        "function f(): { null: number; undefined: string } {\n" ++
            "    return { null: 1, undefined: \"\" };\n}\n",
        "function f(): { content: null; error: undefined } {\n" ++
            "    return { content: null, error: undefined };\n}\n",
        "function f(): keyof { a: null; b: undefined } {\n    return \"a\";\n}\n",
    };

    const reported = "function f(): { a: number | null | undefined; b: string } {\n" ++
        "    return { a: null, b: \"\" };\n}\n";

    for (quiet) |source| try testing.expect_quiet(@This(), .typescript, source);

    try expect_count(.typescript, reported, 1);
}

test "a typescript conditional or intersection type measures each path separately" {
    const quiet = [_][]const u8{
        "function f<T>(): T extends string ? T | undefined : number | undefined {\n" ++
            "    return undefined as any;\n}\n",
        "function f<T>(): T extends null | undefined ? number : string {\n" ++
            "    return 0 as any;\n}\n",
        "function f(): ({ a: 1 } | null) & ({ b: 2 } | undefined) {\n" ++
            "    return { a: 1, b: 2 };\n}\n",
        "export function f(): (A | null) & (B | null) {\n    return null as never;\n}\n",
        "export function f(): (A | null) & (B | null | undefined) {\n" ++
            "    return null as never;\n}\n",
        "export function f(): (A | undefined) & (B | null | undefined) {\n" ++
            "    return undefined as never;\n}\n",
        "export function f(): A & (B | null | undefined) {\n    return null as never;\n}\n",
        "export function f(): (A | null | undefined) & B {\n    return null as never;\n}\n",
        "export function f(): ((A | null) & B) | undefined {\n    return undefined;\n}\n",
    };

    const reported = [_][]const u8{
        "function f<T>(): (T extends string ? T | undefined : number | undefined) | null {\n" ++
            "    return null;\n}\n",
        "function f<T>(): T extends string ? T | null | undefined : number {\n" ++
            "    return 0 as any;\n}\n",
        "function f(): (({ a: 1 } | null) & ({ b: 2 } | null)) | undefined {\n" ++
            "    return undefined;\n}\n",
        "export function f(): (A | null | undefined) & (B | null | undefined) {\n" ++
            "    return null as never;\n}\n",
        "export function f(): ({ a: number | null | undefined } | null)\n" ++
            "    & ({ b: string } | undefined) {\n    return null as never;\n}\n",
    };

    for (quiet) |source| try testing.expect_quiet(@This(), .typescript, source);
    for (reported) |source| try expect_count(.typescript, source, 1);
}

test "a typescript typeof undefined query counts as an undefined absent member" {
    const reported = [_][]const u8{
        "export function f(): typeof undefined | null {\n    return null;\n}\n",
        "export function f(): typeof globalThis.undefined | null {\n    return null;\n}\n",
    };

    const quiet = [_][]const u8{
        "export function f(): typeof undefined {\n    return undefined;\n}\n",
        "export function f(): typeof globalThis.undefined {\n    return undefined;\n}\n",
        "export function f(): typeof other.undefined | null {\n    return null;\n}\n",
    };

    for (reported) |source| {
        var findings = try testing.analyze(@This(), .typescript, source);
        defer findings.deinit();

        try std.testing.expectEqual(@as(u32, 1), findings.count());
        try std.testing.expect(
            std.mem.find(u8, findings.message(0), "stacks 2 layers of optionality") != null,
        );
    }

    for (quiet) |source| try testing.expect_quiet(@This(), .typescript, source);
}

test "a typescript array type starts a new path for its element group" {
    const quiet = [_][]const u8{
        "function f(): (number | null)[] | null {\n    return null;\n}\n",
        "function f(): readonly (number | null)[] | undefined {\n    return undefined;\n}\n",
    };

    const reported = [_][]const u8{
        "function f(): (number | null)[] | null | undefined {\n    return null;\n}\n",
        "function f(): (number | null | undefined)[] {\n    return [];\n}\n",
    };

    for (quiet) |source| try testing.expect_quiet(@This(), .typescript, source);
    for (reported) |source| try expect_count(.typescript, source, 1);
}

test "a typescript arrow function return type is measured and anchored past the colon" {
    const source = "export function decl(): number | null | undefined {\n    return null;\n}\n\n" ++
        "const f = (): number | null | undefined => null;\n\n" ++
        "function make() {\n    return (): number | null | undefined => null;\n}\n\n" ++
        "run((): number | null | undefined => null);\n\n" ++
        "const holder = { fn: (): number | null | undefined => null };\n\n" ++
        "const list = [(): number | null | undefined => null];\n\n" ++
        "export default (): number | null | undefined => null;\n";

    try testing.expect_anchors(@This(), .typescript, source, &.{
        .{ 1, 25 },
        .{ 5, 15 },
        .{ 8, 16 },
        .{ 11, 9 },
        .{ 13, 26 },
        .{ 15, 19 },
        .{ 17, 20 },
    });

    const single = "export function f(): number | null | undefined {\n    return null;\n}\n";
    var findings = try testing.analyze(@This(), .typescript, single);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());

    const span = findings.span(0);

    try std.testing.expectEqualStrings(
        "number | null | undefined",
        single[span.offset..span.end()],
    );
}

test "python and typescript tuples carry the optionality count" {
    const python_reported = [_][]const u8{
        "def read() -> Optional[tuple[int, Optional[int]]]:\n    return None\n",
        "def read() -> tuple[int, Optional[int]] | None:\n    return None\n",
        "def read() -> tuple[Optional[int], str] | None:\n    return None\n",
        "from typing import Tuple as Tup\n\n" ++
            "def read() -> Optional[Tup[int, Optional[int]]]:\n    return None\n",
    };

    const python_quiet = [_][]const u8{
        "def read() -> Optional[tuple[int, str]]:\n    return None\n",
        "def read() -> tuple[Optional[int], Optional[str]]:\n    return None\n",
        "def read() -> Optional[tuple[Optional[int], ...]]:\n    return None\n",
    };

    const ts_reported = [_][]const u8{
        "function read(): [string, string | undefined] | undefined {\n    return undefined;\n}\n",
        "function read(): readonly [string, string | null] | null {\n    return null;\n}\n",
        "function read(): Promise<[string, string | undefined]> | undefined {\n" ++
            "    return undefined;\n}\n",
    };

    const ts_quiet = [_][]const u8{
        "function read(): [string, string] | undefined {\n    return undefined;\n}\n",
        "function read(): [string | undefined, number | undefined] {\n" ++
            "    return [undefined, undefined];\n}\n",
        "function read(): [undefined: string] | null {\n    return null;\n}\n",
    };

    for (python_reported) |source| try expect_count(.python, source, 1);
    for (python_quiet) |source| try testing.expect_quiet(@This(), .python, source);
    for (ts_reported) |source| try expect_count(.typescript, source, 1);
    for (ts_quiet) |source| try testing.expect_quiet(@This(), .typescript, source);
}

test "same-file type aliases count the layers of their definitions across languages" {
    const python_option = "from typing import Optional\nOptInt = Optional[int]\n\n" ++
        "def f() -> OptInt | None:\n    return None\n";

    const python_pep695 = "type MaybeInt = int | None\n\n" ++
        "def g() -> MaybeInt | None:\n    return None\n";

    const python_generic = "type Maybe[T] = T | None\n\n" ++
        "def h() -> Maybe[int] | None:\n    return None\n";

    const python_single = "type MaybeInt = int | None\n\ndef ok() -> MaybeInt:\n    return None\n";

    const rust_generic = "type Res<T> = Result<T, String>;\n\n" ++
        "fn b() -> Res<Option<u32>> {\n    Ok(None)\n}\n";

    const rust_plain = "type MaybeU32 = Option<u32>;\n\n" ++
        "fn c() -> Option<MaybeU32> {\n    None\n}\n";

    const rust_single = "type MaybeU32 = Option<u32>;\n\nfn ok() -> MaybeU32 {\n    None\n}\n";
    const zig_alias = "const MaybeU32 = ?u32;\n\npub fn a() !MaybeU32 {\n    return null;\n}\n";
    const zig_slice = "const MaybeU32 = ?u32;\n\npub fn a() ?[]MaybeU32 {\n    return null;\n}\n";

    const ts_alias = "type Maybe<T> = T | null;\n\n" ++
        "function a(): Maybe<number> | undefined {\n    return undefined;\n}\n";

    const ts_nested = "type Maybe<T> = T | null;\n\n" ++
        "function a(): Maybe<Maybe<number>> {\n    return null;\n}\n";

    const ts_single = "type Maybe<T> = T | null;\n\nfunction a(): Maybe<number> {\n" ++
        "    return null;\n}\n";

    const go_interface = "package main\n\ntype I interface {\n\tM()\n}\n\n" ++
        "func d() (I, error) {\n\treturn nil, nil\n}\n";

    const go_error_bool = "package main\n\nfunc q() (error, bool) {\n\treturn nil, false\n}\n";

    const go_struct = "package main\n\ntype S struct{}\n\n" ++
        "func d() (S, error) {\n\treturn S{}, nil\n}\n";

    const odin_alias = "package main\n\nMaybeInt :: Maybe(int)\n\n" ++
        "read :: proc() -> (MaybeInt, bool) {\n\treturn nil, false\n}\n";

    try expect_count(.python, python_option, 1);
    try expect_count(.python, python_pep695, 1);
    try expect_count(.python, python_generic, 1);
    try testing.expect_quiet(@This(), .python, python_single);
    try expect_count(.rust, rust_generic, 1);
    try expect_count(.rust, rust_plain, 1);
    try testing.expect_quiet(@This(), .rust, rust_single);
    try expect_count(.zig, zig_alias, 1);
    try testing.expect_quiet(@This(), .zig, zig_slice);
    try expect_count(.typescript, ts_alias, 1);
    try expect_count(.typescript, ts_nested, 1);
    try testing.expect_quiet(@This(), .typescript, ts_single);
    try expect_count(.go, go_interface, 1);
    try expect_count(.go, go_error_bool, 1);
    try testing.expect_quiet(@This(), .go, go_struct);
    try expect_count(.odin, odin_alias, 1);
}

test "TIGER-1488 a type parameter hides the alias of its name" {
    const cases = [_]struct { alias: []const u8, language: Language, source: []const u8 }{
        .{
            .alias = "type T = number | null;\n\n",
            .language = .typescript,
            .source = "function f<T>(value: T): T | undefined {\n    return value;\n}\n",
        },
        .{
            .alias = "type T = number | null;\n\n",
            .language = .typescript,
            .source = "class Box<const U, T> {\n    get(value: T): T | undefined {\n" ++
                "        return value;\n    }\n}\n",
        },
        .{
            .alias = "type T = Option<u32>;\n\n",
            .language = .rust,
            .source = "pub(crate) fn f<'a, T: Clone>(value: &'a T) -> Option<T> {\n" ++
                "    Some(value.clone())\n}\n",
        },
        .{
            .alias = "type T = Option<u32>;\n\n",
            .language = .rust,
            .source = "impl<T> Held<T> {\n    fn f(value: T) -> Option<T> {\n" ++
                "        Some(value)\n    }\n}\n",
        },
        .{
            .alias = "from typing import Optional\n\nT = Optional[int]\n\n",
            .language = .python,
            .source = "def f[T](value: T) -> T | None:\n    return value\n",
        },
        .{
            .alias = "from typing import Optional\n\nT = Optional[int]\n\n",
            .language = .python,
            .source = "class Box[T]:\n    def f(self, value: T) -> T | None:\n" ++
                "        return value\n",
        },
        .{
            .alias = "package main\n\ntype T interface{ M() }\n\n",
            .language = .go,
            .source = "func f[T any](value T) (T, bool) {\n\treturn value, true\n}\n",
        },
        .{
            .alias = "package main\n\ntype T interface{ M() }\n\n",
            .language = .go,
            .source = "func (box *Box[T]) f(value T) (T, bool) {\n\treturn value, true\n}\n",
        },
    };

    for (cases) |case| {
        var buffer: [512]u8 = undefined;

        @memcpy(buffer[0..case.alias.len], case.alias);
        @memcpy(buffer[case.alias.len..][0..case.source.len], case.source);

        const length = case.alias.len + case.source.len;

        try testing.expect_quiet(@This(), case.language, buffer[0..length]);
    }

    const alias_body = "type T = number | null;\ntype Held = T;\n\n" ++
        "function f<T>(value: T): Held | undefined {\n    return undefined;\n}\n";

    const constraint = "type T = Option<u32>;\n\n" ++
        "fn f<U: Into<T>>(value: U) -> Option<T> {\n    Some(value.into())\n}\n";

    try expect_count(.typescript, alias_body, 1);
    try expect_count(.rust, constraint, 1);
}

test "TIGER-1488 a python alias in a module level block has module scope" {
    const conditional = "import sys\nfrom typing import Optional\n\n" ++
        "if sys.version_info >= (3, 10):\n    OptInt = Optional[int]\nelse:\n" ++
        "    OptInt = Optional[int]\n\n\ndef f() -> OptInt | None:\n    return None\n";

    const attempted = "from typing import Optional\n\ntry:\n    OptInt = Optional[int]\n" ++
        "except ImportError:\n    pass\n\n\ndef f() -> OptInt | None:\n    return None\n";

    const checking = "from typing import TYPE_CHECKING, Optional, TypeAlias\n\n" ++
        "if TYPE_CHECKING:\n    OptInt: TypeAlias = Optional[int]\n\n\n" ++
        "def f() -> \"OptInt | None\":\n    return None\n";

    const class_body = "from typing import Optional\n\n\nclass Held:\n    if True:\n" ++
        "        OptInt = Optional[int]\n\n\ndef f() -> OptInt | None:\n    return None\n";

    try expect_count(.python, conditional, 1);
    try expect_count(.python, attempted, 1);
    try expect_count(.python, checking, 1);
    try testing.expect_quiet(@This(), .python, class_body);
}

test "odin nilable first results count as a layer alongside bool or Error" {
    const reported = [_][]const u8{
        "package main\n\nc :: proc() -> (^T, bool) {\n\treturn nil, false\n}\n",
        "package main\n\nError :: enum { None, Bad }\n\n" ++
            "d :: proc() -> (^T, Error) {\n\treturn nil, .None\n}\n",
        "package main\n\nh :: proc() -> (value: ^T, ok: bool) {\n\treturn nil, false\n}\n",
        "package main\n\na :: proc() -> (rawptr, bool) {\n\treturn nil, false\n}\n",
        "package main\n\nb :: proc() -> (proc(), bool) {\n\treturn nil, false\n}\n",
        "package main\n\ne :: proc() -> (any, bool) {\n\treturn nil, false\n}\n",
    };

    const quiet = [_][]const u8{
        "package main\n\na :: proc() -> ^T {\n\treturn nil\n}\n",
        "package main\n\nb :: proc() -> ([]int, bool) {\n\treturn nil, false\n}\n",
        "package main\n\nc :: proc() -> (value: int, ok: bool) {\n\treturn 0, false\n}\n",
    };

    for (reported) |source| try expect_count(.odin, source, 1);
    for (quiet) |source| try testing.expect_quiet(@This(), .odin, source);
}

test "rust result error path counts on its own without stacking on the outer result" {
    const quiet = [_][]const u8{
        "fn a() -> Result<(), Option<String>> {\n    Ok(())\n}\n",
        "fn b() -> Result<u32, Option<String>> {\n    Ok(0)\n}\n",
        "fn d() -> Result<u32, Result<u8, String>> {\n    Ok(0)\n}\n",
    };

    const nested = "fn c() -> Option<Result<(), Option<u8>>> {\n    None\n}\n";

    for (quiet) |source| try testing.expect_quiet(@This(), .rust, source);

    var findings = try testing.analyze(@This(), .rust, nested);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "2 layers") != null);
}

test "a union of tuples does not sum the optional elements of its arms" {
    const py_quiet = [_][]const u8{
        "def f() -> tuple[None, list[int]] | tuple[int | None, int]:\n    return (None, [])\n",
        "def f() -> tuple[int | None, int] | tuple[int | None, int]:\n    return (None, 0)\n",
        "from typing import Union\n\n" ++
            "def f() -> Union[tuple[int | None, int], tuple[None, list[int]]]:\n" ++
            "    return (None, 0)\n",
        "from typing import TypeAlias\n\n_Branch: TypeAlias = tuple[None, list[int]]\n" ++
            "_Sub: TypeAlias = tuple[int | None, int]\n\n" ++
            "def f() -> _Branch | _Sub:\n    return (None, [])\n\n" ++
            "def g() -> _Sub | _Sub:\n    return (None, 0)\n",
        "def f() -> (tuple[int | None, int]) | (tuple[None, int]):\n    return (None, 0)\n",
    };

    const py_reported = [_][]const u8{
        "def f() -> tuple[int | None, int] | None:\n    return None\n",
        "def f() -> None | tuple[int | None, int]:\n    return None\n",
        "from typing import Union\n\ndef f() -> Union[tuple[int | None, int], None]:\n" ++
            "    return None\n",
        "def f() -> (tuple[int | None, int] | tuple[None, int]) | None:\n    return None\n",
    };

    const ts_quiet = [_][]const u8{
        "function f(): [number | undefined, string] | [number | undefined, string] {\n" ++
            "    return [undefined, \"\"];\n}\n",
        "type Pair = [number | undefined, string];\n\n" ++
            "function f(): Pair | Pair {\n    return [undefined, \"\"];\n}\n",
    };

    const ts_reported = [_][]const u8{
        "function f(): ([number | undefined, string] | [number | undefined, string]) | null {\n" ++
            "    return null;\n}\n",
        "function f(): null | [number | undefined, string] {\n    return null;\n}\n",
    };

    for (py_quiet) |source| try testing.expect_quiet(@This(), .python, source);
    for (py_reported) |source| try expect_count(.python, source, 1);
    for (ts_quiet) |source| try testing.expect_quiet(@This(), .typescript, source);
    for (ts_reported) |source| try expect_count(.typescript, source, 1);
}
