const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const naming = @import("../naming.zig");
const python_modules = @import("../python_modules.zig");
const python_text = @import("../python_text.zig");
const scan = scylla.scan;
const stream = scylla.stream;
const ByteRange = python_text.ByteRange;
const Context = @import("../context.zig");
const Imports = @import("../../linter.zig").Imports;
const LogicalLine = python_text.LogicalLine;
const NamePostings = @import("../../linter.zig").NamePostings;
const PyLexer = python_text.PyLexer;
const PyLines = python_text.PyLines;
const PyToken = python_text.PyToken;
const PyTokenKind = python_text.PyTokenKind;
const PythonKind = scylla.python.Kind;
const PythonTargets = @import("../python_targets.zig");
const PythonView = scylla.python.View;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const TokenRange = Context.TokenRange;
const View = scylla.View;
const BaseOrigin = enum { django_model, non_django, unknown };
const FieldName = TextType(field_name_bytes_max);
const NameText = TextType(name_bytes_max);
const PathText = TextType(path_bytes_max);
const ManagerKind = enum { base, default, named, objects };
const OrderState = enum { cleared, default, ordered };
const MetaOrdering = enum { absent, cleared, declared };
const ModelOrigin = enum { discovered_file, local_class, qualified_name };
const ModelStatus = enum { found, missing_import, non_model, unimported_external };
const ExitKind = enum { function_exit, loop_exit, none };

const ModelReference = struct {
    file_index: u16 = file_index_none,
    name: []const u8,
    origin: ModelOrigin,
    qualifier: []const u8,
    use_offset: u32,
};

const FlowState = struct {
    alias: ?TokenRange,
    count: u32,
    exit: ExitKind,
    has_non_queryset: bool,
    states: [reaching_state_max]ChainState,

    const empty: FlowState = .{
        .alias = null,
        .count = 0,
        .exit = .none,
        .has_non_queryset = false,
        .states = undefined,
    };

    fn single(state: *const ChainState) FlowState {
        assert(state.model.name.len > 0);
        assert(state.filter_field_count <= filter_field_count_max);

        var flow: FlowState = .empty;

        flow.states[0] = state.*;
        flow.count = 1;

        return flow;
    }

    fn add(flow: *FlowState, state: *const ChainState) void {
        assert(flow.count <= reaching_state_max);
        assert(state.model.name.len > 0);

        for (flow.states[0..flow.count]) |*held| {
            if (chain_states_equivalent(.{ .left = held, .right = state })) return;
        }

        if (flow.count < reaching_state_max) {
            flow.states[flow.count] = state.*;
            flow.count += 1;

            return;
        }

        const candidate_unordered = state.order_state != .ordered and !state.trivial;
        if (!candidate_unordered) return;

        for (flow.states[0..flow.count]) |*held| {
            const replaceable = held.order_state == .ordered or held.trivial;

            if (replaceable) {
                held.* = state.*;

                return;
            }
        }
    }

    fn merge_from(target: *FlowState, other: *const FlowState) void {
        assert(target.count <= reaching_state_max);
        assert(other.count <= reaching_state_max);

        if (target.exit != .none) {
            if (other.exit != .none) {
                if (other.exit == .loop_exit) target.exit = .loop_exit;

                return;
            }

            target.* = other.*;

            return;
        }

        if (other.exit != .none) return;

        target.has_non_queryset = target.has_non_queryset or other.has_non_queryset;
        if (target.alias == null) target.alias = other.alias;

        for (other.states[0..other.count]) |*state| {
            target.add(state);
        }
    }
};

const RelationKind = enum { foreign_key, many_to_many };

const RelationEntry = struct {
    file_index: u16,
    manager_name: FieldName,
    model_name: NameText,
    model_origin: ModelOrigin,
    model_qualifier: NameText,
    target_class: NameText,
};

const RelationTable = struct {
    count: u32,
    entries: [relation_count_max]RelationEntry,
    file_count: u16,
    files: [relation_file_max]PathText,
    imports_loaded: bool,
    sibling_loaded: bool,
    suppressed: FieldSetType(relation_count_max),

    fn init(table: *RelationTable, context: *const Context) void {
        assert(context.front.language == .python);

        table.count = 0;
        table.file_count = 0;
        table.imports_loaded = false;
        table.sibling_loaded = false;
        table.suppressed = .empty;

        scan_source_relations(context.source, file_index_none, table);

        assert(table.count <= relation_count_max);
    }

    fn add_entry(table: *RelationTable, entry: *const RelationEntry) void {
        assert(table.count <= relation_count_max);
        assert(entry.manager_name.length > 0);

        if (table.count >= relation_count_max) return;

        for (table.entries[0..table.count]) |*held| {
            if (!std.mem.eql(u8, held.manager_name.slice(), entry.manager_name.slice())) continue;
            if (!std.mem.eql(u8, held.model_name.slice(), entry.model_name.slice())) continue;
            if (held.file_index == entry.file_index) return;
        }

        table.entries[table.count] = entry.*;
        table.count += 1;
    }

    fn add_file(table: *RelationTable, path: *const PathText) ?u16 {
        assert(table.file_count <= relation_file_max);
        assert(path.length > 0);

        for (table.files[0..table.file_count], 0..) |*held, index| {
            if (std.mem.eql(u8, held.slice(), path.slice())) return @intCast(index);
        }

        if (table.file_count >= relation_file_max) return null;

        const slot = table.file_count;

        table.files[slot] = path.*;
        table.file_count += 1;

        return slot;
    }
};

const ScopeResolved = struct { enclosing: bool, root: PythonView };
const Env = struct { cache: *ModelCache, context: *const Context, relations: *RelationTable };

const TryContaining = struct {
    else_block: ?PythonView,
    finally_block: ?PythonView,
    in_loop: bool,
    statement: PythonView,
    try_block: PythonView,
};

const FlowWork = union(enum) {
    merge_loop: FlowState,
    merge_saved,
    merge_with_base: FlowState,
    save_and_run_alternative: struct {
        alternative: ?PythonView,
        base_flow: FlowState,
        in_loop: bool,
    },
    single_statement: struct { in_loop: bool, node: PythonView },
    statements: struct { in_loop: bool, next: ?PythonView },
};

const FlowMachine = struct {
    current: FlowState,
    environment: *Env,
    limit_offset: u32,
    name: []const u8,
    reached: bool,
    read_offset: u32,
    returned: FlowState,
    saved: [flow_stack_max]FlowState,
    saved_count: u32,
    work: [flow_work_max]FlowWork,
    work_count: u32,

    fn run_scope(
        machine: *FlowMachine,
        environment: *Env,
        root: PythonView,
        limit_offset: u32,
        name: []const u8,
    ) void {
        assert(root.index() < root.node_count());
        assert(name.len > 0);
        assert(limit_offset <= environment.context.source.len);

        machine.start(environment, limit_offset, name);
        machine.run_from(root);
    }

    fn run_deferred(
        machine: *FlowMachine,
        environment: *Env,
        request: *const SiteRequest,
    ) FlowState {
        assert(request.read_offset < request.root.span().end());
        assert(request.name.len > 0);

        machine.start(environment, request.root.span().end(), request.name);
        machine.read_offset = request.read_offset;
        machine.run_from(request.root);

        var merged = machine.returned;

        merged.merge_from(&machine.current);

        return merged;
    }

    fn start(machine: *FlowMachine, environment: *Env, limit_offset: u32, name: []const u8) void {
        assert(limit_offset <= environment.context.source.len);
        assert(name.len > 0);

        machine.current = .empty;
        machine.environment = environment;
        machine.limit_offset = limit_offset;
        machine.name = name;
        machine.reached = false;
        machine.read_offset = limit_offset;
        machine.returned = .empty;
        machine.saved_count = 0;
        machine.work_count = 0;
    }

    fn run_from(machine: *FlowMachine, root: PythonView) void {
        assert(machine.saved_count == 0);
        assert(machine.work_count == 0);

        if (!machine.push_statements(false, root.child_first())) return;

        for (0..flow_steps_max) |_| {
            if (machine.reached) break;
            if (machine.work_count == 0) break;

            machine.work_count -= 1;

            const item = machine.work[machine.work_count];

            machine.step_work(&item);
        }
    }

    fn push_statements(machine: *FlowMachine, in_loop: bool, next: ?PythonView) bool {
        assert(machine.work_count <= flow_work_max);
        if (next) |held| assert(held.index() < held.node_count());

        return machine.push_work(&.{ .statements = .{ .in_loop = in_loop, .next = next } });
    }

    fn push_work(machine: *FlowMachine, item: *const FlowWork) bool {
        assert(machine.work_count <= flow_work_max);
        assert(machine.saved_count <= flow_stack_max);

        if (machine.work_count >= flow_work_max) return false;

        machine.work[machine.work_count] = item.*;
        machine.work_count += 1;

        return true;
    }

    fn push_alternative(machine: *FlowMachine, in_loop: bool, alternative: PythonView) void {
        assert(alternative.index() < alternative.node_count());
        assert(machine.work_count <= flow_work_max);

        if (alternative.kind() == .block) {
            _ = machine.push_statements(in_loop, alternative.child_first());
        } else {
            _ = machine.push_work(&.{
                .single_statement = .{ .in_loop = in_loop, .node = alternative },
            });
        }
    }

    fn step_work(machine: *FlowMachine, item: *const FlowWork) void {
        assert(machine.work_count < flow_work_max);
        assert(machine.saved_count <= flow_stack_max);
        assert(item.* != .merge_loop or item.merge_loop.count <= reaching_state_max);

        switch (item.*) {
            .statements => |entry| {
                const next = entry.next orelse return;
                if (machine.current.exit != .none) return;

                const statement = machine.statement_from(next) orelse return;

                if (statement.span().offset >= machine.limit_offset) {
                    machine.reached = true;

                    return;
                }

                if (!statement.span().contains(machine.limit_offset)) {
                    _ = machine.push_statements(entry.in_loop, statement.sibling_next());
                }

                machine.step_statement(statement, entry.in_loop);
            },
            .single_statement => |entry| {
                if (machine.current.exit != .none) return;

                machine.step_statement(entry.node, entry.in_loop);
            },
            .save_and_run_alternative => |*entry| {
                const alternative = entry.alternative orelse {
                    machine.current.merge_from(&entry.base_flow);

                    return;
                };

                if (machine.saved_count >= flow_stack_max) return;

                machine.saved[machine.saved_count] = machine.current;
                machine.saved_count += 1;

                if (!machine.push_work(&.merge_saved)) return;

                machine.current = entry.base_flow;
                machine.push_alternative(entry.in_loop, alternative);
            },
            .merge_saved => {
                if (machine.saved_count == 0) return;

                machine.saved_count -= 1;
                machine.current.merge_from(&machine.saved[machine.saved_count]);
            },
            .merge_with_base => |*base_flow| machine.current.merge_from(base_flow),
            .merge_loop => |*base_flow| {
                if (machine.current.exit == .loop_exit) machine.current.exit = .none;

                machine.current.merge_from(base_flow);
            },
        }
    }

    fn statement_from(machine: *const FlowMachine, next: PythonView) ?PythonView {
        const context = machine.environment.context;

        assert(machine.name.len > 0);
        assert(next.index() > 0);

        if (next.span().offset >= machine.limit_offset) return next;

        const block = next.parent() orelse return next;
        const block_end = block.span().end();

        const range: NamePostings.Range = .{
            .first = next.index(),
            .limit = context.node_from(@min(block_end, machine.limit_offset)),
        };

        if (machine.event_first(range)) |event| {
            var current = context.view(event).python;

            for (0..event) |_| {
                const above = current.parent() orelse break;
                if (above.index() == block.index()) return current;

                current = above;
            }
        }

        if (machine.limit_offset >= block_end) return null;

        const view: View = .{ .python = block };
        const site: Span = .{ .length = 1, .offset = machine.limit_offset };
        if (view.child_covering(site)) |child| return child.python;

        const position = context.node_from(machine.limit_offset);
        if (position == block.node_count()) return null;

        const following = context.view(position).python;
        const above = following.parent() orelse return null;
        return if (above.index() == block.index()) following else null;
    }

    fn event_first(machine: *const FlowMachine, range: NamePostings.Range) ?u32 {
        assert(range.first <= range.limit);
        assert(machine.name.len > 0);

        const targets = machine.environment.context.targets();
        var first: ?u32 = null;

        for ([_]NamePostings.Positions{
            targets.alterations(machine.name, range),
            targets.bindings(machine.name, range),
            targets.exits(range),
        }) |found| {
            var positions = found;
            const position = positions.next() orelse continue;

            first = @min(first orelse position, position);
        }

        if (first) |position| assert(position < range.limit);

        return first;
    }

    fn step_statement(machine: *FlowMachine, statement: PythonView, in_loop: bool) void {
        assert(statement.span().offset < machine.limit_offset);
        assert(machine.name.len > 0);

        switch (statement.kind()) {
            .async_function_def, .class_def, .function_def => {
                if (statement.span().contains(machine.limit_offset)) machine.reached = true;
            },
            .@"return", .raise, .@"break", .@"continue", .delete => {
                machine.step_control_exit(statement);
            },
            .@"if" => machine.step_if(statement, in_loop),
            .with, .async_with => machine.step_with(statement, in_loop),
            .@"for", .async_for, .@"while" => machine.step_loop(statement, in_loop),
            .@"try", .try_star => machine.step_try(statement, in_loop),
            .match => machine.step_match(statement, in_loop),
            .ann_assign, .assign => {
                machine.scan_named_exprs(statement);

                if (statement.span().contains(machine.limit_offset)) {
                    machine.reached = true;

                    return;
                }

                const value = declaration_value_for_name(
                    machine.environment.context,
                    statement,
                    machine.name,
                ) orelse return;

                apply_value_to_flow(machine.environment, value, machine.name, &machine.current);
            },
            else => {
                machine.scan_named_exprs(statement);

                if (statement.span().contains(machine.limit_offset)) {
                    machine.reached = true;

                    return;
                }

                if (is_in_place_sort_statement(
                    machine.environment.context,
                    statement,
                    machine.name,
                )) {
                    machine.current = .empty;
                    machine.current.has_non_queryset = true;
                }
            },
        }
    }

    fn scan_named_exprs(machine: *FlowMachine, root: PythonView) void {
        assert(root.index() < root.node_count());
        assert(machine.name.len > 0);

        apply_named_exprs(
            machine.environment,
            root,
            machine.limit_offset,
            machine.name,
            &machine.current,
        );
    }

    fn step_control_exit(machine: *FlowMachine, statement: PythonView) void {
        assert(statement.span().offset < machine.limit_offset);
        assert(machine.name.len > 0);

        if (statement.span().contains(machine.limit_offset)) {
            switch (statement.kind()) {
                .@"return", .raise => machine.scan_named_exprs(statement),
                else => {},
            }

            machine.reached = true;

            return;
        }

        switch (statement.kind()) {
            .@"return" => {
                if (statement.span().end() > machine.read_offset) {
                    machine.returned.merge_from(&machine.current);
                }

                machine.current.exit = .function_exit;
            },
            .raise => machine.current.exit = .function_exit,
            .@"break", .@"continue" => machine.current.exit = .loop_exit,
            .delete => {
                if (span_references_identifier(
                    machine.environment.context,
                    statement.span(),
                    machine.name,
                )) {
                    machine.current = .empty;
                    machine.current.has_non_queryset = true;
                }
            },
            else => unreachable,
        }
    }

    fn step_if(machine: *FlowMachine, statement: PythonView, in_loop: bool) void {
        assert(statement.kind() == .@"if");
        assert(machine.name.len > 0);

        var parts = statement.children();
        const cond = parts.next() orelse return;
        const then_block = parts.next() orelse return;
        const else_part = parts.next();

        machine.scan_named_exprs(cond);

        if (statement.span().contains(machine.limit_offset)) {
            if (then_block.span().contains(machine.limit_offset)) {
                _ = machine.push_statements(in_loop, then_block.child_first());

                return;
            }

            const held_else = else_part orelse {
                machine.reached = true;

                return;
            };

            if (held_else.span().contains(machine.limit_offset)) {
                if (unwrap_else_part(held_else)) |alternative| {
                    machine.push_alternative(in_loop, alternative);

                    return;
                }
            }

            machine.reached = true;

            return;
        }

        const alternative = if (else_part) |held_else| unwrap_else_part(held_else) else null;

        _ = machine.push_work(&.{
            .save_and_run_alternative = .{
                .alternative = alternative,
                .base_flow = machine.current,
                .in_loop = in_loop,
            },
        });
        _ = machine.push_statements(in_loop, then_block.child_first());
    }

    fn step_with(machine: *FlowMachine, statement: PythonView, in_loop: bool) void {
        assert(statement.kind() == .with or statement.kind() == .async_with);
        assert(machine.name.len > 0);

        const body = statement.child_first_of(.block) orelse return;
        var children = statement.children();

        for (0..children.remaining) |_| {
            const child = children.next() orelse break;
            if (child.index() == body.index()) break;

            machine.scan_named_exprs(child);
        }

        if (with_header_binds_name(
            machine.environment.context,
            statement,
            body.span().offset,
            machine.name,
        )) {
            machine.current = .empty;
            machine.current.has_non_queryset = true;
        }

        if (statement.span().contains(machine.limit_offset)) {
            if (!body.span().contains(machine.limit_offset)) {
                machine.reached = true;

                return;
            }
        }

        _ = machine.push_statements(in_loop, body.child_first());
    }

    fn step_loop(machine: *FlowMachine, statement: PythonView, in_loop: bool) void {
        assert(
            statement.kind() == .@"for" or
                statement.kind() == .async_for or
                statement.kind() == .@"while",
        );
        assert(machine.name.len > 0);

        const body = statement.child_first_of(.block) orelse return;

        if (statement.child_first()) |child_first| {
            if (statement.kind() == .@"while") {
                machine.scan_named_exprs(child_first);
            } else if (node_is_name(machine.environment.context, child_first, machine.name)) {
                machine.current = .empty;
                machine.current.has_non_queryset = true;
            } else {}
        }

        if (statement.span().contains(machine.limit_offset)) {
            if (body.span().contains(machine.limit_offset)) {
                _ = machine.push_statements(true, body.child_first());

                return;
            }

            if (statement.child_first_of(.else_clause)) |else_clause| {
                if (else_clause.span().contains(machine.limit_offset)) {
                    if (unwrap_else_part(else_clause)) |else_block| {
                        _ = machine.push_statements(in_loop, else_block.child_first());

                        return;
                    }
                }
            }

            machine.reached = true;

            return;
        }

        _ = machine.push_work(&.{ .merge_loop = machine.current });
        _ = machine.push_statements(true, body.child_first());
    }

    fn step_try(machine: *FlowMachine, statement: PythonView, in_loop: bool) void {
        assert(statement.kind() == .@"try" or statement.kind() == .try_star);
        assert(machine.name.len > 0);

        const try_block = statement.child_first_of(.block) orelse return;
        const else_block = if (statement.child_first_of(.else_clause)) |clause|
            unwrap_else_part(clause)
        else
            null;
        const fin_block = if (statement.child_first_of(.finally_clause)) |clause|
            clause.child_first_of(.block)
        else
            null;

        if (statement.span().contains(machine.limit_offset)) {
            machine.step_try_containing(&.{
                .else_block = else_block,
                .finally_block = fin_block,
                .in_loop = in_loop,
                .statement = statement,
                .try_block = try_block,
            });

            return;
        }

        const pre_try = machine.current;

        if (fin_block) |fin| _ = machine.push_statements(in_loop, fin.child_first());

        var children = statement.children();

        for (0..children.remaining) |_| {
            const child = children.next() orelse break;
            if (child.kind() != .except_handler) continue;

            const handler_body = child.child_first_of(.block) orelse continue;
            var handler_base = pre_try;

            if (with_header_binds_name(
                machine.environment.context,
                child,
                handler_body.span().offset,
                machine.name,
            )) {
                handler_base = .empty;
                handler_base.has_non_queryset = true;
            }

            _ = machine.push_work(&.{
                .save_and_run_alternative = .{
                    .alternative = handler_body,
                    .base_flow = handler_base,
                    .in_loop = in_loop,
                },
            });
        }

        if (else_block) |held_else| _ = machine.push_statements(in_loop, held_else.child_first());

        _ = machine.push_statements(in_loop, try_block.child_first());
    }

    fn step_try_containing(machine: *FlowMachine, options: *const TryContaining) void {
        assert(options.statement.span().contains(machine.limit_offset));
        assert(options.try_block.kind() == .block);

        if (options.try_block.span().contains(machine.limit_offset)) {
            _ = machine.push_statements(options.in_loop, options.try_block.child_first());

            return;
        }

        var children = options.statement.children();

        for (0..children.remaining) |_| {
            const child = children.next() orelse break;
            if (child.kind() != .except_handler) continue;
            if (!child.span().contains(machine.limit_offset)) continue;

            const handler_body = child.child_first_of(.block) orelse {
                machine.reached = true;

                return;
            };

            if (with_header_binds_name(
                machine.environment.context,
                child,
                handler_body.span().offset,
                machine.name,
            )) {
                machine.current = .empty;
                machine.current.has_non_queryset = true;
                _ = machine.push_statements(options.in_loop, handler_body.child_first());

                return;
            }

            _ = machine.push_statements(options.in_loop, handler_body.child_first());
            _ = machine.push_work(&.{ .merge_with_base = machine.current });
            _ = machine.push_statements(options.in_loop, options.try_block.child_first());

            return;
        }

        if (options.else_block) |held_else| {
            if (held_else.span().contains(machine.limit_offset)) {
                _ = machine.push_statements(options.in_loop, held_else.child_first());
                _ = machine.push_statements(options.in_loop, options.try_block.child_first());

                return;
            }
        }

        if (options.finally_block) |fin| {
            if (fin.span().contains(machine.limit_offset)) {
                _ = machine.push_statements(options.in_loop, fin.child_first());
                _ = machine.push_work(&.{ .merge_with_base = machine.current });
                _ = machine.push_statements(options.in_loop, options.try_block.child_first());

                return;
            }
        }

        machine.reached = true;
    }

    fn step_match(machine: *FlowMachine, statement: PythonView, in_loop: bool) void {
        assert(statement.kind() == .match);
        assert(machine.name.len > 0);

        if (statement.child_first()) |subject| {
            if (subject.kind() != .match_case) machine.scan_named_exprs(subject);
        }

        if (statement.span().contains(machine.limit_offset)) {
            var children = statement.children();

            for (0..children.remaining) |_| {
                const child = children.next() orelse break;
                if (child.kind() != .match_case) continue;
                if (!child.span().contains(machine.limit_offset)) continue;

                const body = child.child_first_of(.block) orelse break;

                _ = machine.push_statements(in_loop, body.child_first());

                return;
            }

            machine.reached = true;

            return;
        }

        var cases: [argument_count_max]PythonView = undefined;
        var has_wildcard = false;
        const case_count = collect_match_cases(statement, &cases, &has_wildcard);
        if (case_count == 0) return;

        const pre_match = machine.current;

        if (!has_wildcard) _ = machine.push_work(&.{ .merge_with_base = pre_match });

        var index = case_count;

        for (0..case_count - 1) |_| {
            index -= 1;
            _ = machine.push_work(&.{
                .save_and_run_alternative = .{
                    .alternative = cases[index],
                    .base_flow = pre_match,
                    .in_loop = in_loop,
                },
            });
        }

        _ = machine.push_statements(in_loop, cases[0].child_first());
    }
};

const ChainState = struct {
    fallback_set: bool,
    filter_field_count: u32,
    filter_fields: [filter_field_count_max][]const u8,
    has_orm_method: bool,
    manager: ManagerKind,
    manager_name: []const u8,
    model: ModelReference,
    order_state: OrderState,
    trivial: bool,

    fn init(model: *const ModelReference, manager: ManagerKind) ChainState {
        assert(model.name.len > 0);
        assert(model.name.len <= std.math.maxInt(u32));

        return .{
            .fallback_set = false,
            .filter_field_count = 0,
            .filter_fields = undefined,
            .has_orm_method = false,
            .manager = manager,
            .manager_name = "",
            .model = model.*,
            .order_state = .default,
            .trivial = false,
        };
    }

    fn record_filter_field(state: *ChainState, field: []const u8) void {
        assert(state.filter_field_count <= filter_field_count_max);
        assert(field.len > 0);

        if (state.filter_field_count == filter_field_count_max) return;

        for (state.filter_fields[0..state.filter_field_count]) |held| {
            if (std.mem.eql(u8, held, field)) return;
        }

        state.filter_fields[state.filter_field_count] = field;
        state.filter_field_count += 1;
    }
};

const UniqueFieldList = FieldSetType(unique_field_count_max);

fn FieldSetType(comptime capacity: u32) type {
    comptime assert(capacity > 0);

    return struct {
        count: u32,
        names: [capacity]FieldName,

        const Set = @This();
        const empty: Set = .{ .count = 0, .names = undefined };

        fn add(list: *Set, name: []const u8) void {
            assert(list.count <= capacity);
            assert(name.len > 0);

            if (list.count == capacity) return;
            if (list.contains(name)) return;

            list.names[list.count] = FieldName.from(name) orelse return;
            list.count += 1;
        }

        fn contains(list: *const Set, name: []const u8) bool {
            assert(list.count <= capacity);
            assert(name.len > 0);

            for (list.names[0..list.count]) |*held| {
                if (std.mem.eql(u8, held.slice(), name)) return true;
            }

            return false;
        }
    };
}

const ManagerOrder = struct { is_manager: bool, name: FieldName, order: OrderState };

const ManagerOrders = struct {
    count: u32,
    items: [manager_count_max]ManagerOrder,

    const empty: ManagerOrders = .{ .count = 0, .items = undefined };

    fn add(orders: *ManagerOrders, order: *const ManagerOrder) void {
        assert(orders.count < manager_count_max);
        assert(order.name.length > 0);

        orders.items[orders.count] = order.*;
        orders.count += 1;
    }

    fn find(orders: *const ManagerOrders, name: []const u8) ?*const ManagerOrder {
        assert(orders.count <= manager_count_max);
        assert(name.len > 0);

        for (orders.items[0..orders.count]) |*held| {
            if (std.mem.eql(u8, held.name.slice(), name)) return held;
        }

        return null;
    }
};

const ModelEntry = struct {
    base_manager_order: OrderState,
    default_manager_order: OrderState,
    field_count: u16,
    field_start: u16,
    key: NameText,
    managers: ManagerOrders,
    meta_ordered: bool,
    objects_order: OrderState,
    scope_offset: u32,
    status: ModelStatus,

    fn is_ordered(entry: *const ModelEntry, manager: ManagerKind, name: []const u8) bool {
        assert(entry.status == .found);
        assert(entry.key.length > 0);
        assert(manager != .named or name.len > 0);

        const manager_order: OrderState = switch (manager) {
            .base => entry.base_manager_order,
            .default => entry.default_manager_order,
            .named => if (entry.managers.find(name)) |held| held.order else .default,
            .objects => entry.objects_order,
        };

        return switch (manager_order) {
            .ordered => true,
            .cleared => false,
            .default => entry.meta_ordered,
        };
    }
};

const ModelCache = struct {
    entries: [model_cache_max]ModelEntry,
    entry_count: u32,
    field_count: u32,
    fields: [field_pool_max]FieldName,

    const empty: ModelCache = .{
        .entries = undefined,
        .entry_count = 0,
        .field_count = 0,
        .fields = undefined,
    };

    fn find(cache: *const ModelCache, key: []const u8, scope_offset: u32) ?u32 {
        assert(cache.entry_count <= model_cache_max);
        assert(key.len > 0);

        for (cache.entries[0..cache.entry_count], 0..) |*entry, index| {
            if (entry.scope_offset != scope_offset) continue;
            if (std.mem.eql(u8, entry.key.slice(), key)) return @intCast(index);
        }

        return null;
    }

    fn has_unique_field(
        cache: *const ModelCache,
        entry: *const ModelEntry,
        field: []const u8,
    ) bool {
        assert(cache.field_count <= field_pool_max);
        assert(field.len > 0);

        const start: usize = entry.field_start;
        const end = start + entry.field_count;

        assert(end <= cache.field_count);

        for (cache.fields[start..end]) |*held| {
            if (std.mem.eql(u8, held.slice(), field)) return true;
        }

        return false;
    }

    fn record(
        cache: *ModelCache,
        entry_in: *const ModelEntry,
        unique_fields: *const UniqueFieldList,
    ) ?u32 {
        assert(cache.entry_count <= model_cache_max);
        assert(unique_fields.count <= unique_field_count_max);

        if (cache.entry_count == model_cache_max) return null;

        var entry = entry_in.*;
        const start: u16 = @intCast(cache.field_count);
        var stored: u16 = 0;

        for (unique_fields.names[0..unique_fields.count]) |field| {
            if (cache.field_count == field_pool_max) break;

            cache.fields[cache.field_count] = field;
            cache.field_count += 1;
            stored += 1;
        }

        entry.field_start = start;
        entry.field_count = stored;

        const slot = cache.entry_count;

        cache.entries[slot] = entry;
        cache.entry_count += 1;

        return slot;
    }
};

const ManagerBinding = struct { attribute: FieldName, class_reference: NameText };

const ClassFacts = struct {
    base_count: u32,
    base_manager_name: FieldName,
    bases: [class_base_count_max]NameText,
    default_manager_name: FieldName,
    direct_ordering: MetaOrdering,
    found: bool,
    get_queryset_order: OrderState,
    has_django_field: bool,
    has_meta: bool,
    manager_count: u32,
    managers: [manager_count_max]ManagerBinding,
    meta_abstract: bool,
    meta_base_count: u32,
    meta_bases: [class_base_count_max]NameText,
    meta_ordering: MetaOrdering,
    unique_fields: UniqueFieldList,

    const empty: ClassFacts = .{
        .base_count = 0,
        .base_manager_name = .empty,
        .bases = undefined,
        .default_manager_name = .empty,
        .direct_ordering = .absent,
        .found = false,
        .get_queryset_order = .default,
        .has_django_field = false,
        .has_meta = false,
        .manager_count = 0,
        .managers = undefined,
        .meta_abstract = false,
        .meta_base_count = 0,
        .meta_bases = undefined,
        .meta_ordering = .absent,
        .unique_fields = .empty,
    };

    fn add_base(facts: *ClassFacts, base_name: []const u8, for_meta: bool) void {
        assert(facts.base_count <= class_base_count_max);
        assert(facts.meta_base_count <= class_base_count_max);
        assert(base_name.len > 0);

        const list = if (for_meta) &facts.meta_bases else &facts.bases;
        const count = if (for_meta) &facts.meta_base_count else &facts.base_count;
        if (count.* == class_base_count_max) return;

        list[count.*] = NameText.from(base_name) orelse return;
        count.* += 1;
    }

    fn add_manager(
        facts: *ClassFacts,
        options: *const struct { attribute: []const u8, class_reference: []const u8 },
    ) void {
        assert(facts.manager_count <= manager_count_max);
        assert(options.attribute.len > 0);
        assert(options.class_reference.len <= std.math.maxInt(u32));

        if (options.class_reference.len == 0) return;
        if (facts.manager_count == manager_count_max) return;

        for (facts.managers[0..facts.manager_count]) |*held| {
            if (std.mem.eql(u8, held.attribute.slice(), options.attribute)) return;
        }

        const attribute_copy = FieldName.from(options.attribute) orelse return;
        const class_copy = NameText.from(options.class_reference) orelse return;

        facts.managers[facts.manager_count] = .{
            .attribute = attribute_copy,
            .class_reference = class_copy,
        };
        facts.manager_count += 1;
    }
};

const ImportTarget = struct { level: u32, module: NameText, symbol: NameText };

const ImportMatch = struct {
    count: u32,
    targets: [wildcard_target_max]ImportTarget,

    const empty: ImportMatch = .{ .count = 0, .targets = undefined };

    fn add(match: *ImportMatch, target: *const ImportTarget) void {
        assert(match.count <= wildcard_target_max);
        assert(target.symbol.length > 0);

        if (match.count == wildcard_target_max) return;

        match.targets[match.count] = target.*;
        match.count += 1;
    }
};

const ImportOutputs = struct { out: *ImportMatch, wildcards: *ImportMatch };

const ImportWanted = struct {
    qualifier: []const u8,
    symbol: []const u8,

    fn model(wanted: *const ImportWanted) ModelReference {
        assert(wanted.symbol.len > 0);

        return .{
            .name = wanted.symbol,
            .origin = .qualified_name,
            .qualifier = wanted.qualifier,
            .use_offset = 0,
        };
    }
};

const ModuleText = struct {
    context: *const Context,
    is_local: bool,
    source: []const u8,

    fn of(context: *const Context) ModuleText {
        assert(context.front.language == .python);

        return .{ .context = context, .is_local = true, .source = context.source };
    }

    fn class_facts(module: *const ModuleText, name: []const u8) ClassFacts {
        assert(name.len > 0);

        if (!module.is_local) {
            return scan_class_facts(&.{ .source = module.source, .target_name = name });
        }

        const class_view = same_file_class_named(module.context, name) orelse return .empty;
        const start = line_start_offset(module.source, class_view.span().offset);

        return scan_class_facts(&.{ .source = module.source[start..], .target_name = name });
    }

    fn import_matches(module: *const ModuleText, wanted: *const ImportWanted) ImportMatch {
        assert(wanted.symbol.len > 0);

        if (module.is_local) {
            return local_import_matches(module.context, wanted, .{
                .limit = @intCast(module.source.len),
                .owner = null,
            });
        }

        var matches: ImportMatch = .empty;

        scan_source_imports(module.source, wanted, &matches);

        return matches;
    }

    fn imports_non_django_orm_only(module: *const ModuleText) bool {
        assert(module.source.len <= std.math.maxInt(u32));

        if (!module.is_local) return source_imports_non_django_orm_only(module.source);

        const targets = module.context.targets();

        for (django_modules) |name| {
            if (targets.imports_module(module.context, name)) return false;
        }

        for (non_django_orm_modules) |name| {
            if (targets.imports_module(module.context, name)) return true;
        }

        return false;
    }
};

const TokenPair = struct { close: u32, open: u32 };
const BodyMode = enum { class_body, get_queryset_body, ignored_nested, meta_body };
const ViewAttributeState = enum { absent, cleared, set };
const ViewQuerysetState = enum { absent, cleared, custom, ordered, unordered };
const ViewQuerysetEval = enum { fallback, quiet, reports };

const ViewFacts = struct {
    get_paginate_by: ViewAttributeState,
    get_queryset: ViewQuerysetState,
    get_queryset_node: ?u32,
    has_get_ordering: bool,
    model: ?ModelReference,
    ordering: ViewAttributeState,
    paginate_by: ViewAttributeState,
    queryset: ?TokenRange,

    const empty: ViewFacts = .{
        .get_paginate_by = .absent,
        .get_queryset = .absent,
        .get_queryset_node = null,
        .has_get_ordering = false,
        .model = null,
        .ordering = .absent,
        .paginate_by = .absent,
        .queryset = null,
    };
};

const InheritMode = enum { any_base, concrete_base_only, meta_base };
const ClassLocated = struct { facts: ClassFacts, file_path: PathText, local_file: bool };
const LocalImportLookup = struct { matches: ImportMatch, scope_offset: u32 };
const LocatePending = struct { depth: u32, from_file: PathText, target: ImportTarget };
const KeywordArgument = struct { name: []const u8, value: TokenRange };
const TargetAndValue = struct { target: PythonView, value: PythonView };

const InheritItem = struct {
    class_reference: NameText,
    depth: u32,
    file_path: PathText,
    local_file: bool,
    mode: InheritMode,
};

const HeadParsed = struct {
    after_manager: ?u32,
    fallback_set: bool = false,
    manager: ManagerKind,
    manager_name: []const u8 = "",
    model: ModelReference,
};

const ManagerOwned = struct {
    attribute: FieldName,
    class_reference: NameText,
    file_path: PathText,
    local_file: bool,
};

const ManagerCollection = struct {
    count: u32,
    items: [manager_count_max]ManagerOwned,

    const empty: ManagerCollection = .{ .count = 0, .items = undefined };

    fn add(collection: *ManagerCollection, item: *const ManagerOwned) void {
        assert(collection.count <= manager_count_max);
        assert(item.attribute.length > 0);

        if (collection.count == manager_count_max) return;

        for (collection.items[0..collection.count]) |*held| {
            if (std.mem.eql(u8, held.attribute.slice(), item.attribute.slice())) return;
        }

        collection.items[collection.count] = item.*;
        collection.count += 1;
    }

    fn find(collection: *const ManagerCollection, attribute: []const u8) ?*const ManagerOwned {
        assert(collection.count <= manager_count_max);
        assert(attribute.len > 0);

        for (collection.items[0..collection.count]) |*held| {
            if (std.mem.eql(u8, held.attribute.slice(), attribute)) return held;
        }

        return null;
    }
};

const ManagerNames = struct { base: *FieldName, default: *FieldName };
const SimpleAssignment = struct { name: []const u8, rhs_end: u32, rhs_start: u32 };

fn TextType(comptime capacity: u32) type {
    comptime assert(capacity > 0);

    return struct {
        bytes: [capacity]u8,
        length: u32,

        const Text = @This();
        const empty: Text = .{ .bytes = undefined, .length = 0 };

        fn from(slice_in: []const u8) ?Text {
            assert(capacity > 0);
            assert(slice_in.len <= std.math.maxInt(u32));

            if (slice_in.len > capacity) return null;

            var text: Text = .{ .bytes = undefined, .length = @intCast(slice_in.len) };

            @memcpy(text.bytes[0..slice_in.len], slice_in);

            return text;
        }

        fn append_segment(text: *const Text, tail: []const u8) ?Text {
            assert(text.length <= capacity);
            if (tail.len > 0) assert(tail[0] != '.');

            return joined(&.{ .head = text.slice(), .tail = tail });
        }

        fn joined(options: *const struct { head: []const u8, tail: []const u8 }) ?Text {
            if (options.head.len > 0) assert(options.head[options.head.len - 1] != '.');
            if (options.tail.len > 0) assert(options.tail[0] != '.');

            const separator: usize = @intFromBool(options.head.len > 0 and options.tail.len > 0);
            const total = options.head.len + separator + options.tail.len;
            if (total > capacity) return null;

            var text: Text = .{ .bytes = undefined, .length = @intCast(total) };

            @memcpy(text.bytes[0..options.head.len], options.head);

            if (separator > 0) text.bytes[options.head.len] = '.';

            @memcpy(text.bytes[options.head.len + separator ..][0..options.tail.len], options.tail);

            assert(text.length == total);
            assert(text.length <= capacity);

            return text;
        }

        fn slice(text: *const Text) []const u8 {
            assert(capacity > 0);
            assert(text.length <= capacity);

            return text.bytes[0..text.length];
        }
    };
}

const IsliceAliases = struct {
    islice_count: u32,
    islice_names: [argument_count_max][]const u8,
    module_count: u32,
    module_names: [argument_count_max][]const u8,
    shadowed: bool,
};

const SelfBinding = struct { flow: *const FlowState, name: []const u8 };
const RangeSplit = struct { left: TokenRange, right: TokenRange };

const ExprOp = union(enum) {
    combine_and,
    combine_or,
    eval: TokenRange,
    merge_cond,
    suffix: TokenRange,
};

const LeafExpr = struct { base: TokenRange, has_suffixes: bool };
const EvalStep = union(enum) { expanded, failed, leaf: LeafExpr };
const EvalYield = union(enum) { done: FlowState, leaf: LeafExpr };

const EvalState = struct {
    op_count: u32,
    operations: [flow_work_max]ExprOp,
    steps: u32,
    value_count: u32,
    values: [flow_stack_max]FlowState,

    fn init(range: TokenRange) EvalState {
        assert(range.start < range.end);

        var state: EvalState = .{
            .op_count = 1,
            .operations = undefined,
            .steps = 0,
            .value_count = 0,
            .values = undefined,
        };

        state.operations[0] = .{ .eval = range };

        return state;
    }

    fn push_value(state: *EvalState, value: *const FlowState) bool {
        assert(state.value_count <= flow_stack_max);
        assert(value.count <= reaching_state_max);

        if (state.value_count >= flow_stack_max) return false;

        state.values[state.value_count] = value.*;
        state.value_count += 1;

        return true;
    }

    fn step_until_leaf(state: *EvalState, context: *const Context) EvalYield {
        assert(state.op_count <= flow_work_max);
        assert(state.value_count <= flow_stack_max);
        assert(state.steps <= flow_steps_max);

        for (0..flow_steps_max) |_| {
            if (state.steps >= flow_steps_max) break;
            if (state.op_count == 0) break;

            state.steps += 1;
            state.op_count -= 1;

            const operator = state.operations[state.op_count];

            switch (operator) {
                .eval => |range| switch (state.expand(context, range)) {
                    .expanded => {},
                    .failed => return .{ .done = .empty },
                    .leaf => |leaf| return .{ .leaf = leaf },
                },
                else => if (!state.reduce(context, operator)) return .{ .done = .empty },
            }
        }

        return .{ .done = if (state.value_count == 1) state.values[0] else .empty };
    }

    fn expand(state: *EvalState, context: *const Context, range: TokenRange) EvalStep {
        assert(range.start < range.end);
        assert(range.end <= context.tokens.len);
        assert(state.op_count <= flow_work_max);

        var suffixes: [paren_depth_max]TokenRange = undefined;
        var suffix_count: u32 = 0;
        const base = unwrap_leading_groups(context, range, &suffixes, &suffix_count);

        for (suffixes[0..suffix_count]) |suffix| {
            if (state.op_count >= flow_work_max) return .failed;

            state.operations[state.op_count] = .{ .suffix = suffix };
            state.op_count += 1;
        }

        if (split_inline_conditional(context, base)) |split| {
            return if (state.push_binary(.merge_cond, split)) .expanded else .failed;
        }

        if (split_top_level_binary(context, base, .bar)) |split| {
            return if (state.push_binary(.combine_or, split)) .expanded else .failed;
        }

        if (split_top_level_binary(context, base, .caret)) |split| {
            return if (state.push_binary(.combine_or, split)) .expanded else .failed;
        }

        if (split_top_level_binary(context, base, .ampersand)) |split| {
            return if (state.push_binary(.combine_and, split)) .expanded else .failed;
        }

        if (suffix_count == 0) {
            if (unwrap_single_call(context, base, &sequence_wrapper_names)) |inner| {
                if (state.op_count >= flow_work_max) return .failed;

                state.operations[state.op_count] = .{ .eval = inner };
                state.op_count += 1;

                return .expanded;
            }
        }

        return .{ .leaf = .{ .base = base, .has_suffixes = suffix_count > 0 } };
    }

    fn reduce(state: *EvalState, context: *const Context, operator: ExprOp) bool {
        assert(operator != .eval);
        assert(state.value_count <= flow_stack_max);
        assert(context.front.language == .python);

        switch (operator) {
            .eval => unreachable,
            .suffix => |suffix| {
                if (state.value_count == 0) return false;

                const top = &state.values[state.value_count - 1];
                var updated = apply_suffix_to_flow(context, top, suffix);
                if (updated.count == 0) updated.has_non_queryset = true;

                top.* = updated;
            },
            .merge_cond => {
                if (state.value_count < 2) return false;

                const right = state.values[state.value_count - 1];
                state.value_count -= 1;

                state.values[state.value_count - 1].merge_from(&right);
            },
            .combine_or, .combine_and => {
                if (state.value_count < 2) return false;

                const right = state.values[state.value_count - 1];
                const left = state.values[state.value_count - 2];
                state.value_count -= 1;

                state.values[state.value_count - 1] = combine_queryset_flows(
                    .{ .left = &left, .right = &right },
                    operator == .combine_and,
                );
            },
        }

        return true;
    }

    fn push_binary(state: *EvalState, join: ExprOp, split: RangeSplit) bool {
        assert(state.op_count <= flow_work_max);
        assert(split.left.start < split.left.end);
        assert(split.right.start < split.right.end);

        if (state.op_count + 3 > flow_work_max) return false;

        state.operations[state.op_count] = join;
        state.operations[state.op_count + 1] = .{ .eval = split.right };
        state.operations[state.op_count + 2] = .{ .eval = split.left };
        state.op_count += 3;

        return true;
    }
};

const ReverseAttrHit = struct { after: ?u32, attribute_index: u32, receiver_ident: ?u32 };
const ReachingSites = struct { is_deferred: bool, sites: []const u32 };
const SiteRequest = struct { name: []const u8, read_offset: u32, root: PythonView };
const FromHeader = struct { level: u32, module: NameText };
const ClassTarget = struct { source: []const u8, target_name: []const u8 };
const RhsCallee = struct { arguments_start: u32, leaf: []const u8, qualifier: []const u8 };

const ParsedRelationField = struct {
    kind: RelationKind,
    related_name: ?[]const u8,
    target_is_string: bool,
    target_raw: []const u8,
};

pub const rule: Rule = .{
    .citations = &.{},
    .code = "TS062",
    .default_on = true,
    .description = "Slicing or paginating an unordered Django queryset returns rows in an " ++
        "arbitrary database order; call order_by() first.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "django-unordered-slice",
    .severity = .warning,
    .summary = "Call `order_by()` before slicing or paginating a Django queryset",
    .url = "",
};

const alias_depth_max: u32 = 8;
const argument_count_max: u32 = 16;
const chain_depth_max: u32 = 32;
const class_base_count_max: u32 = 8;
const field_name_bytes_max: u32 = 64;
const field_pool_max: u32 = 128;
const file_index_none: u16 = std.math.maxInt(u16);
const file_visit_max: u32 = 16;
const filter_field_count_max: u32 = 8;
const flow_stack_max: u32 = 16;
const flow_steps_max: u32 = 512;
const flow_work_max: u32 = 64;
const import_hop_max: u32 = 6;
const inherit_depth_max: u32 = 8;
const inherit_work_max: u32 = 16;
const manager_count_max: u32 = 8;
const model_cache_max: u32 = 32;
const module_ancestor_depth_max: u32 = 8;
const name_bytes_max: u32 = 128;
const paren_depth_max: u32 = 16;
const path_bytes_max: u32 = 512;
const reaching_site_max: u32 = 8;
const reaching_state_max: u32 = 8;
const relation_count_max: u32 = 128;
const relation_file_max: u32 = 8;
const statement_lookahead_max: u32 = 16;
const unique_field_count_max: u32 = 32;
const wildcard_target_max: u32 = 8;

const django_field_names = [_][]const u8{
    "AutoField",
    "BigAutoField",
    "BigIntegerField",
    "CharField",
    "ForeignKey",
    "GenericForeignKey",
    "GenericRelation",
    "ManyToManyField",
    "OneToOneField",
    "PositiveBigIntegerField",
    "PositiveIntegerField",
    "PositiveSmallIntegerField",
    "SlugField",
    "SmallAutoField",
    "SmallIntegerField",
    "TextField",
};

const django_model_bases = [_][]const u8{
    "AL_Node",
    "AbstractBaseSession",
    "AbstractBaseUser",
    "AbstractUser",
    "MP_Node",
    "NS_Node",
};

const django_modules = [_][]const u8{ "django", "models" };

const non_django_orm_modules = [_][]const u8{
    "beanie",
    "mongoengine",
    "odmantic",
    "peewee",
    "pydantic",
    "sqlalchemy",
    "sqlmodel",
    "tortoise",
};

const non_django_root_modules = [_][]const u8{
    "PIL",
    "abc",
    "attrs",
    "beanie",
    "dataclasses",
    "enum",
    "marshmallow",
    "mongoengine",
    "odmantic",
    "peewee",
    "pydantic",
    "pymongo",
    "sqlalchemy",
    "sqlmodel",
    "tortoise",
    "typing",
};

const list_view_bases = [_][]const u8{ "BaseListView", "ListView", "MultipleObjectMixin" };
const manager_root_names = [_][]const u8{ "BaseManager", "Manager", "QuerySet", "UserManager" };
const paginator_modules = [_][]const u8{"django.core.paginator"};
const paginator_names = [_][]const u8{ "AsyncPaginator", "Paginator" };

const non_manager_suffixes = [_][]const u8{
    "Choices",
    "Constraint",
    "Field",
    "ForeignKey",
    "Index",
    "PrimaryKey",
    "Relation",
};

const annotate_skip_wrappers = [_][]const u8{ "Exists", "Subquery", "Window" };

const django_aggregate_names = [_][]const u8{
    "Aggregate",
    "ArrayAgg",
    "Avg",
    "BitAnd",
    "BitOr",
    "BitXor",
    "BoolAnd",
    "BoolOr",
    "Count",
    "JSONBAgg",
    "Max",
    "Min",
    "StdDev",
    "StringAgg",
    "Sum",
    "Variance",
};

const unordered_methods = [_][]const u8{
    "alias",
    "all",
    "annotate",
    "complex_filter",
    "defer",
    "difference",
    "distinct",
    "exclude",
    "extra",
    "fetch_mode",
    "filter",
    "intersection",
    "only",
    "prefetch_related",
    "reverse",
    "select_for_update",
    "select_related",
    "union",
    "using",
    "values",
    "values_list",
};

const wrapper_call_names = [_][]const u8{ "list", "set", "tuple" };
const iterator_wrapper_names = [_][]const u8{ "aiter", "iter" };
const sequence_wrapper_names = [_][]const u8{ "list", "tuple" };

pub fn run(context: *const Context, sink: *Sink) void {
    if (context.front.language != .python) return;

    var cache: ModelCache = .empty;
    var relations: RelationTable = undefined;

    relations.init(context);

    var environment: Env = .{ .cache = &cache, .context = context, .relations = &relations };
    const has_paginator_import = imports_paginator(context);
    const islice = collect_islice_aliases(context);

    for (context.tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (token.exact_kind(PythonKind) == .bracket_open) {
            check_slice(&environment, index, sink);

            continue;
        }

        if (token.kind != .identifier) continue;

        const name = context.text(token);
        const may_paginate = has_paginator_import or scan.word_in(&paginator_names, name);

        if (may_paginate) {
            if (names_paginator(context, index)) check_paginator(&environment, index, sink);
        }

        if (matches_islice(context, &islice, index)) check_islice(&environment, index, sink);

        const advances = std.mem.eql(u8, name, "next") or std.mem.eql(u8, name, "anext");

        if (advances) {
            check_next_iterator(&environment, index, std.mem.eql(u8, name, "anext"), sink);
        }
    }

    check_list_views(&environment, sink);
}

fn collect_islice_aliases(context: *const Context) IsliceAliases {
    assert(context.front.language == .python);

    var held: IsliceAliases = .{
        .islice_count = 0,
        .islice_names = undefined,
        .module_count = 0,
        .module_names = undefined,
        .shadowed = false,
    };

    for (context.front.nodes_of(.import)) |position| {
        const import_view = context.view(position).python;
        const import_node = import_view.as_import() orelse continue;

        if (import_view.kind() == .import_from) {
            collect_islice_from_import(context, import_node, &held);
        } else {
            collect_islice_plain_import(context, import_node, &held);
        }
    }

    assert(held.islice_count <= argument_count_max);
    assert(held.module_count <= argument_count_max);

    return held;
}

fn collect_islice_from_import(
    context: *const Context,
    import_node: scylla.python.Import,
    held: *IsliceAliases,
) void {
    assert(import_node.view.kind() == .import_from);
    assert(held.islice_count <= argument_count_max);

    const module = context_from_module_name(context, import_node);
    const is_itertools = std.mem.eql(u8, module.slice(), "itertools");
    var aliases = import_node.aliases();

    for (0..aliases.remaining) |_| {
        const alias = aliases.next() orelse break;
        const original_token = alias.view.token_first(.identifier) orelse continue;
        const original = context.front_text(original_token);

        const bound = if (alias.asname_token()) |token|
            context.front_text(token)
        else
            original;

        if (is_itertools) {
            if (std.mem.eql(u8, original, "islice")) {
                if (held.islice_count < argument_count_max) {
                    held.islice_names[held.islice_count] = bound;
                    held.islice_count += 1;
                }

                continue;
            }
        }

        if (std.mem.eql(u8, bound, "islice")) held.shadowed = true;
    }
}

fn collect_islice_plain_import(
    context: *const Context,
    import_node: scylla.python.Import,
    held: *IsliceAliases,
) void {
    assert(import_node.view.kind() == .import);
    assert(held.module_count <= argument_count_max);

    var aliases = import_node.aliases();

    for (0..aliases.remaining) |_| {
        const alias = aliases.next() orelse break;
        const original_token = alias.view.token_first(.identifier) orelse continue;
        if (!std.mem.eql(u8, context.front_text(original_token), "itertools")) continue;

        if (held.module_count < argument_count_max) {
            const bound = if (alias.asname_token()) |token|
                context.front_text(token)
            else
                "itertools";

            held.module_names[held.module_count] = bound;
            held.module_count += 1;
        }
    }
}

fn matches_islice(context: *const Context, islice: *const IsliceAliases, index: u32) bool {
    assert(index < context.tokens.len);
    assert(islice.islice_count <= argument_count_max);

    const tokens = context.tokens;
    const name = context.text(tokens[index]);

    if (stream.significant_previous(tokens, index)) |previous| {
        if (tokens[previous].is_punctuation(.dot)) {
            if (!std.mem.eql(u8, name, "islice")) return false;

            const owner = stream.significant_previous(tokens, previous) orelse return false;
            if (tokens[owner].kind != .identifier) return false;

            const owner_name = context.text(tokens[owner]);
            if (std.mem.eql(u8, owner_name, "itertools")) return true;

            for (islice.module_names[0..islice.module_count]) |alias| {
                if (std.mem.eql(u8, owner_name, alias)) return true;
            }

            return false;
        }
    }

    for (islice.islice_names[0..islice.islice_count]) |alias| {
        if (std.mem.eql(u8, name, alias)) return true;
    }

    return !islice.shadowed and std.mem.eql(u8, name, "islice");
}

fn check_islice(environment: *Env, index: u32, sink: *Sink) void {
    const context = environment.context;

    assert(index < context.tokens.len);
    assert(context.tokens[index].kind == .identifier);

    if (stream.significant_previous(context.tokens, index)) |previous| {
        const kind = context.tokens[previous].exact_kind(PythonKind);
        if (kind == .class_keyword) return;
        if (kind == .def_keyword) return;
    }

    const limit: u32 = @intCast(context.tokens.len);
    const open = token_in(context.tokens, .{ .end = limit, .start = index + 1 }) orelse return;
    if (!context.tokens[open].is_punctuation(.paren_open)) return;

    const close = context.pairs.partner_of(open) orelse return;
    var arguments: [argument_count_max]TokenRange = undefined;
    const count = collect_call_arguments(context, .{ .close = close, .open = open }, &arguments);
    if (count < 2) return;
    if (count > 4) return;

    for (arguments[0..count]) |argument| {
        if (keyword_argument_value(context, argument) != null) return;
    }

    if (islice_is_empty(context, arguments[0..count])) return;

    const iterable = unwrap_single_call(
        context,
        arguments[0],
        &iterator_wrapper_names,
    ) orelse arguments[0];

    const states = chain_states_of(environment, iterable);
    if (states.count == 0) return;
    if (!any_chain_reports(environment, &states)) return;

    sink.report(
        context.tokens[index].span(),
        "the queryset is sliced with islice() without order_by(); add order_by() so the rows " ++
            "stay deterministic",
    );
}

fn islice_is_empty(context: *const Context, arguments: []const TokenRange) bool {
    assert(arguments.len >= 2);
    assert(arguments.len <= 4);

    if (arguments.len == 2) {
        const stop = parse_slice_int(context, arguments[1]) orelse return false;
        return stop == 0;
    }

    const stop = parse_slice_int(context, arguments[2]) orelse return false;
    if (stop == 0) return true;

    const start = parse_slice_int(context, arguments[1]) orelse return false;
    return start >= 0 and stop >= 0 and start >= stop;
}

fn check_next_iterator(environment: *Env, index: u32, is_async: bool, sink: *Sink) void {
    const context = environment.context;

    assert(index < context.tokens.len);
    assert(context.tokens[index].kind == .identifier);

    if (stream.significant_previous(context.tokens, index)) |previous| {
        if (context.tokens[previous].is_punctuation(.dot)) return;

        const kind = context.tokens[previous].exact_kind(PythonKind);
        if (kind == .class_keyword) return;
        if (kind == .def_keyword) return;
    }

    const limit: u32 = @intCast(context.tokens.len);
    const open = token_in(context.tokens, .{ .end = limit, .start = index + 1 }) orelse return;
    if (!context.tokens[open].is_punctuation(.paren_open)) return;

    const close = context.pairs.partner_of(open) orelse return;
    var arguments: [argument_count_max]TokenRange = undefined;
    const count = collect_call_arguments(context, .{ .close = close, .open = open }, &arguments);
    if (count < 1) return;
    if (count > 2) return;
    if (keyword_argument_value(context, arguments[0]) != null) return;

    const wanted: []const []const u8 = if (is_async) &.{"aiter"} else &.{"iter"};
    const inner = unwrap_single_call(context, arguments[0], wanted) orelse
        iterator_variable_source(
            context,
            arguments[0],
            context.tokens[index].offset,
            wanted,
        ) orelse return;

    const states = chain_states_of(environment, inner);
    if (states.count == 0) return;
    if (!any_chain_reports(environment, &states)) return;

    sink.report(
        context.tokens[index].span(),
        "the queryset is read with next(iter()) without order_by(); add order_by() so the row " ++
            "stays deterministic",
    );
}

fn iterator_variable_source(
    context: *const Context,
    range: TokenRange,
    call_offset: u32,
    wanted: []const []const u8,
) ?TokenRange {
    assert(range.start < range.end);
    assert(wanted.len > 0);
    assert(call_offset < context.source.len);

    const trimmed = strip_outer_parens(context, range);
    if (trimmed.start >= trimmed.end) return null;
    if (context.tokens[trimmed.start].kind != .identifier) return null;
    if (token_in(context.tokens, .{ .end = trimmed.end, .start = trimmed.start + 1 }) != null) {
        return null;
    }

    const name = context.text(context.tokens[trimmed.start]);
    const rhs = value_bound_last(context, name, call_offset) orelse return null;
    const rhs_range = node_token_range(context, rhs) orelse return null;
    return unwrap_single_call(context, rhs_range, wanted);
}

fn value_bound_last(context: *const Context, name: []const u8, offset: u32) ?PythonView {
    assert(name.len > 0);
    assert(offset < context.source.len);

    const scope: ?u32 = if (context.function_at(offset)) |function| function.index() else null;

    var positions = context.targets().bindings(name, .{
        .first = scope orelse 0,
        .limit = context.node_from(offset),
    });

    for (0..positions.remaining()) |_| {
        const view = context.view(positions.next_last() orelse break);
        if (view.category() != .declaration) continue;

        const above = context.function_at(view.span().offset);
        const holder: ?u32 = if (above) |function| function.index() else null;
        if (holder != scope) continue;

        if (declaration_value_for_name(context, view.python, name)) |value| return value;
    }

    return null;
}

fn strip_outer_parens(context: *const Context, range: TokenRange) TokenRange {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    const tokens = context.tokens;
    var start = token_in(tokens, range) orelse return range;
    var end = trim_end(tokens, range);

    for (0..paren_depth_max) |_| {
        if (start >= end) break;
        if (!tokens[start].is_punctuation(.paren_open)) break;

        const close = context.pairs.partner_of(start) orelse break;
        if (close + 1 != end) break;

        start = token_in(tokens, .{ .end = close, .start = start + 1 }) orelse break;
        end = trim_end(tokens, .{ .end = close, .start = start });
    }

    return .{ .end = end, .start = start };
}

fn unwrap_single_call(
    context: *const Context,
    range: TokenRange,
    names: []const []const u8,
) ?TokenRange {
    assert(range.start <= range.end);
    assert(names.len > 0);

    const tokens = context.tokens;
    const stripped = strip_outer_parens(context, range);
    if (stripped.start >= stripped.end) return null;
    if (tokens[stripped.start].kind != .identifier) return null;
    if (!scan.word_listed(names, context.text(tokens[stripped.start]))) return null;

    const open = token_in(
        tokens,
        .{ .end = stripped.end, .start = stripped.start + 1 },
    ) orelse return null;

    if (!tokens[open].is_punctuation(.paren_open)) return null;

    const close = context.pairs.partner_of(open) orelse return null;
    if (close + 1 != stripped.end) return null;

    var arguments: [argument_count_max]TokenRange = undefined;
    const count = collect_call_arguments(context, .{ .close = close, .open = open }, &arguments);
    if (count != 1) return null;
    if (keyword_argument_value(context, arguments[0]) != null) return null;
    if (tokens[arguments[0].start].is_punctuation(.star)) return null;
    return arguments[0];
}

fn imports_paginator(context: *const Context) bool {
    assert(context.front.language == .python);
    assert(context.tokens.len <= std.math.maxInt(u32));

    for (context.front.nodes_of(.import)) |position| {
        const text = context.view(position).python.text(context.source);
        if (std.mem.find(u8, text, "aginator") != null) return true;
    }

    return false;
}

fn names_paginator(context: *const Context, index: u32) bool {
    assert(index < context.tokens.len);
    assert(context.tokens[index].kind == .identifier);

    const tokens = context.tokens;
    const limit: u32 = @intCast(tokens.len);
    const open = token_in(tokens, .{ .end = limit, .start = index + 1 }) orelse return false;
    if (!tokens[open].is_punctuation(.paren_open)) return false;

    var head = index;

    for (0..class_base_count_max) |_| {
        const dot = stream.significant_previous(tokens, head) orelse break;
        if (!tokens[dot].is_punctuation(.dot)) break;

        const owner = stream.significant_previous(tokens, dot) orelse return false;
        if (tokens[owner].kind != .identifier) return false;

        head = owner;
    }

    if (context.front.bindings().reference_bound_named(tokens[head].span()) == null) {
        const spelled = scan.word_in(&paginator_names, context.text(tokens[index]));
        return spelled;
    }

    const offset = tokens[head].offset;
    const span: Span = .{ .length = tokens[index].end() - offset, .offset = offset };
    const origin = naming.python_imported_origin_in(context, span, &paginator_modules) orelse
        return false;

    return scan.word_in(&paginator_names, origin);
}

fn check_slice(environment: *Env, open: u32, sink: *Sink) void {
    const context = environment.context;

    assert(open < context.tokens.len);
    assert(context.tokens[open].exact_kind(PythonKind) == .bracket_open);

    const close = context.pairs.partner_of(open) orelse return;
    const inner: TokenRange = .{ .end = close, .start = open + 1 };
    const is_slice = find_top_level_operator(context, inner, .colon) != null;

    if (is_slice) {
        if (is_empty_slice(context, inner)) return;
    } else {
        if (!is_queryset_integer_index(context, inner)) return;
    }

    const chain_start = chain_start_before(context, open) orelse return;

    if (is_slice) {
        if (slice_followed_by_order_free_method(
            context,
            .{ .chain_start = chain_start, .close = close },
        )) return;
    }

    const states = chain_states_of(environment, .{ .end = open, .start = chain_start });
    if (states.count == 0) return;

    if (is_slice) {
        if (is_batch_delete_slice(context, open)) return;
    }

    if (!any_chain_reports(environment, &states)) return;

    const message = if (is_slice)
        "the queryset is sliced without order_by(); add order_by() so the rows stay deterministic"
    else
        "the queryset is indexed without order_by(); add order_by() so the row stays deterministic";

    sink.report(context.tokens[open].span(), message);
}

fn check_paginator(environment: *Env, index: u32, sink: *Sink) void {
    const context = environment.context;

    assert(index < context.tokens.len);
    assert(context.tokens[index].kind == .identifier);

    if (stream.significant_previous(context.tokens, index)) |previous| {
        const kind = context.tokens[previous].exact_kind(PythonKind);
        if (kind == .class_keyword) return;
        if (kind == .def_keyword) return;
    }

    const limit: u32 = @intCast(context.tokens.len);
    const open = token_in(context.tokens, .{ .end = limit, .start = index + 1 }) orelse return;
    if (!context.tokens[open].is_punctuation(.paren_open)) return;

    const close = context.pairs.partner_of(open) orelse return;
    const argument = paginator_object_list_range(
        context,
        .{ .close = close, .open = open },
    ) orelse return;
    const states = chain_states_of(environment, argument);
    if (states.count == 0) return;
    if (!any_chain_reports(environment, &states)) return;

    sink.report(
        context.tokens[index].span(),
        "the queryset is paginated without order_by(); add order_by() so pages stay deterministic",
    );
}

fn collect_call_arguments(
    context: *const Context,
    pair: TokenPair,
    out: *[argument_count_max]TokenRange,
) u32 {
    assert(pair.open < pair.close);
    assert(pair.close < context.tokens.len);

    const tokens = context.tokens;
    var cursor = pair.open + 1;
    var count: u32 = 0;

    for (0..argument_count_max) |_| {
        const start = token_in(tokens, .{ .end = pair.close, .start = cursor }) orelse break;
        const end = context.pairs.argument_end(start, .{ .first = pair.open, .last = pair.close });
        const end_trimmed = trim_end(tokens, .{ .end = end, .start = start });

        if (start < end_trimmed) {
            out[count] = .{ .end = end_trimmed, .start = start };
            count += 1;
        }

        if (end >= pair.close) break;

        cursor = end + 1;
    }

    assert(count <= argument_count_max);

    return count;
}

fn paginator_object_list_range(context: *const Context, pair: TokenPair) ?TokenRange {
    assert(pair.open < pair.close);
    assert(pair.close < context.tokens.len);

    var arguments: [argument_count_max]TokenRange = undefined;
    const count = collect_call_arguments(context, pair, &arguments);
    var positional: ?TokenRange = null;

    for (arguments[0..count], 0..) |range, argument_index| {
        if (keyword_argument_value(context, range)) |keyword| {
            if (std.mem.eql(u8, keyword.name, "object_list")) return keyword.value;
        } else if (argument_index == 0) {
            positional = range;
        } else {}
    }

    return positional;
}

fn keyword_argument_value(context: *const Context, range: TokenRange) ?KeywordArgument {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const tokens = context.tokens;
    if (tokens[range.start].kind != .identifier) return null;

    const equal = token_in(tokens, .{ .end = range.end, .start = range.start + 1 }) orelse
        return null;
    if (tokens[equal].exact_kind(PythonKind) != .equal) return null;

    const value_start = token_in(tokens, .{ .end = range.end, .start = equal + 1 }) orelse
        return null;

    return .{
        .name = context.text(tokens[range.start]),
        .value = .{ .end = range.end, .start = value_start },
    };
}

fn check_list_views(environment: *Env, sink: *Sink) void {
    const context = environment.context;

    assert(context.front.language == .python);
    assert(environment.cache.entry_count <= model_cache_max);

    var classes = context.views(.@"struct");

    for (0..classes.remaining) |_| {
        const class_view = classes.next() orelse break;
        const container = class_view.as_container() orelse continue;
        const name_token = container.name_token() orelse continue;
        const name = context.front_text(name_token);
        if (std.mem.eql(u8, name, "Meta")) continue;
        if (!class_is_list_view(context, class_view)) continue;

        const facts = effective_view_facts(context, class_view);
        if (!list_view_reports(environment, &facts)) continue;

        sink.report(
            context.front_token(name_token).span(),
            "the view paginates without ordering; set ordering or order_by() so pages stay " ++
                "deterministic",
        );
    }
}

fn list_view_reports(environment: *Env, facts: *const ViewFacts) bool {
    assert(environment.context.front.language == .python);
    assert(environment.cache.entry_count <= model_cache_max);

    const paginated = if (facts.get_paginate_by == .absent)
        facts.paginate_by == .set
    else
        facts.get_paginate_by == .set;
    if (!paginated) return false;
    if (facts.ordering == .set) return false;
    if (facts.has_get_ordering) return false;

    if (facts.get_queryset_node) |node_index| {
        const method_view = environment.context.view(node_index).python;

        switch (eval_view_get_queryset(environment, method_view)) {
            .reports => return true,
            .quiet => return false,
            .fallback => {},
        }
    }

    if (facts.get_queryset == .ordered) return false;
    if (facts.get_queryset == .custom) return false;

    if (facts.queryset) |queryset_range| {
        const states = chain_states_of(environment, queryset_range);
        if (states.count == 0) return false;

        return any_chain_reports(environment, &states);
    }

    const model = facts.model orelse return false;
    const entry = resolve_model_entry(environment, &model);

    return switch (entry.status) {
        .missing_import, .non_model => false,
        .unimported_external => true,
        .found => facts.get_queryset == .cleared or !entry.is_ordered(.default, ""),
    };
}

fn eval_view_get_queryset(environment: *Env, method_view: PythonView) ViewQuerysetEval {
    assert(environment.context.front.language == .python);
    assert(method_view.index() < method_view.node_count());

    var returns: [argument_count_max]PythonView = undefined;
    const return_count = collect_method_returns(method_view, &returns);
    if (return_count == 0) return .fallback;

    var resolved_any = false;
    var has_unresolved = false;

    for (returns[0..return_count]) |returned_statement| {
        const expression = returned_statement.child_first() orelse {
            has_unresolved = true;

            continue;
        };
        const range = node_token_range(environment.context, expression) orelse {
            has_unresolved = true;

            continue;
        };
        const states = chain_states_of(environment, range);

        if (states.count > 0) {
            resolved_any = true;

            if (any_chain_reports(environment, &states)) return .reports;
        } else {
            has_unresolved = true;
        }
    }

    if (resolved_any) {
        if (!has_unresolved) return .quiet;
    }

    return .fallback;
}

fn collect_method_returns(method_view: PythonView, out: *[argument_count_max]PythonView) u32 {
    assert(method_view.index() < method_view.node_count());
    assert(out.len == argument_count_max);

    const body = method_view.child_first_of(.block) orelse return 0;
    var stack: [flow_work_max]PythonView = undefined;
    var stack_count: u32 = 1;
    var count: u32 = 0;

    stack[0] = body;

    for (0..flow_steps_max) |_| {
        if (stack_count == 0) break;
        if (count >= argument_count_max) break;

        stack_count -= 1;

        const node = stack[stack_count];

        if (node.index() != body.index()) {
            switch (node.kind()) {
                .async_function_def, .class_def, .function_def, .lambda => continue,
                .@"return" => {
                    out[count] = node;
                    count += 1;

                    continue;
                },
                else => {},
            }
        }

        push_children_reversed(&stack, &stack_count, node);
    }

    assert(count <= argument_count_max);

    return count;
}

fn class_is_list_view(context: *const Context, class_view: View) bool {
    assert(class_view.category() == .@"struct");
    assert(context.front.language == .python);

    var pending: [inherit_work_max]View = undefined;
    var pending_count: u32 = 1;
    var visited: [inherit_work_max]u32 = undefined;
    var visited_count: u32 = 0;

    pending[0] = class_view;

    for (0..inherit_work_max) |_| {
        if (pending_count == 0) return false;

        pending_count -= 1;

        const current = pending[pending_count];
        if (std.mem.findScalar(u32, visited[0..visited_count], current.index()) != null) continue;

        if (visited_count < inherit_work_max) {
            visited[visited_count] = current.index();
            visited_count += 1;
        }

        const python_class = current.python.as_class() orelse continue;
        var bases = python_class.bases();

        for (0..bases.remaining) |_| {
            const base = bases.next() orelse break;
            const base_text = strip_generic_arguments(scan.trim_ascii(base.text(context.source)));
            if (base_text.len > 0) {
                if (scan.word_in(&list_view_bases, leaf_segment(base_text))) return true;
            }

            if (pending_count < inherit_work_max) {
                const parent = same_file_class_named(context, base_text) orelse continue;

                pending[pending_count] = parent;
                pending_count += 1;
            }
        }
    }

    return false;
}

fn strip_generic_arguments(text: []const u8) []const u8 {
    assert(text.len <= std.math.maxInt(u32));

    const bracket = std.mem.findScalar(u8, text, '[') orelse return text;
    const trimmed = scan.trim_ascii(text[0..bracket]);

    assert(trimmed.len <= text.len);

    return trimmed;
}

fn effective_view_facts(context: *const Context, class_view: View) ViewFacts {
    assert(class_view.category() == .@"struct");
    assert(context.front.language == .python);

    var combined: ViewFacts = .empty;
    var queue: [inherit_work_max]View = undefined;
    var head: u32 = 0;
    var tail: u32 = 1;
    var visited: [inherit_work_max]u32 = undefined;
    var visited_count: u32 = 0;

    queue[0] = class_view;

    for (0..inherit_work_max) |_| {
        if (head == tail) break;

        const current = queue[head];
        head += 1;
        if (std.mem.findScalar(u32, visited[0..visited_count], current.index()) != null) continue;

        if (visited_count < inherit_work_max) {
            visited[visited_count] = current.index();
            visited_count += 1;
        }

        const direct = direct_view_facts(context, current);

        merge_view_facts(&combined, &direct);

        const python_class = current.python.as_class() orelse continue;
        var bases = python_class.bases();

        for (0..bases.remaining) |_| {
            if (tail >= inherit_work_max) break;

            const base = bases.next() orelse break;
            const base_text = strip_generic_arguments(scan.trim_ascii(base.text(context.source)));
            const parent = same_file_class_named(context, base_text) orelse continue;

            queue[tail] = parent;
            tail += 1;
        }
    }

    return combined;
}

fn merge_view_facts(target: *ViewFacts, parent: *const ViewFacts) void {
    assert(@intFromPtr(target) != @intFromPtr(parent));

    if (target.paginate_by == .absent) target.paginate_by = parent.paginate_by;
    if (target.get_paginate_by == .absent) target.get_paginate_by = parent.get_paginate_by;
    if (target.ordering == .absent) target.ordering = parent.ordering;
    if (!target.has_get_ordering) target.has_get_ordering = parent.has_get_ordering;
    if (target.get_queryset == .absent) target.get_queryset = parent.get_queryset;
    if (target.get_queryset_node == null) target.get_queryset_node = parent.get_queryset_node;
    if (target.model == null) target.model = parent.model;
    if (target.queryset == null) target.queryset = parent.queryset;

    assert(target.ordering != .absent or parent.ordering == .absent);
}

fn direct_view_facts(context: *const Context, class_view: View) ViewFacts {
    assert(class_view.category() == .@"struct");
    assert(context.front.language == .python);

    var facts: ViewFacts = .empty;
    const python_class = class_view.python.as_class() orelse return facts;
    const body = python_class.body() orelse return facts;
    var children = body.children();

    for (0..children.remaining) |_| {
        const statement = children.next() orelse break;

        if (statement.as_function()) |function| {
            const name_token = function.name_token() orelse continue;
            const name = context.front_text(name_token);

            if (std.mem.eql(u8, name, "get_ordering")) {
                facts.has_get_ordering = true;
            } else if (std.mem.eql(u8, name, "get_queryset")) {
                facts.get_queryset = inspect_view_get_queryset(context, statement);
                facts.get_queryset_node = statement.index();
            } else if (std.mem.eql(u8, name, "get_paginate_by")) {
                facts.get_paginate_by = inspect_view_get_paginate_by(context, statement);
            } else {}

            continue;
        }

        const assign = statement.as_assign() orelse continue;
        if (assign.kind() == .aug_assign) continue;

        const value = assign.value() orelse continue;
        var targets = assign.targets();
        const target = targets.next() orelse continue;
        if (target.kind() != .name_node) continue;

        record_view_attribute(context, &facts, target.text(context.source), value);
    }

    return facts;
}

fn inspect_view_get_paginate_by(
    context: *const Context,
    method_view: PythonView,
) ViewAttributeState {
    assert(context.front.language == .python);
    assert(method_view.index() < method_view.node_count());

    var returns: [argument_count_max]PythonView = undefined;
    const return_count = collect_method_returns(method_view, &returns);
    if (return_count == 0) return .absent;

    var has_cleared = false;
    var has_unknown = false;

    for (returns[0..return_count]) |returned_statement| {
        const expression = returned_statement.child_first() orelse {
            has_cleared = true;

            continue;
        };
        const unwrapped = expression.unwrap_parenthesized();
        const arms = if (unwrapped.kind() == .if_exp)
            [2]?PythonView{ unwrapped.child_at(0), unwrapped.child_at(2) }
        else
            [2]?PythonView{ unwrapped, null };

        for (arms) |maybe_arm| {
            const arm = (maybe_arm orelse continue).unwrap_parenthesized();
            const text = scan.trim_ascii(arm.text(context.source));

            if (is_empty_paginate_value(text)) {
                has_cleared = true;

                continue;
            }

            const range = node_token_range(context, arm) orelse {
                has_unknown = true;

                continue;
            };
            const parsed = parse_slice_int(context, range) orelse {
                has_unknown = true;

                continue;
            };
            if (parsed > 0) return .set;

            has_cleared = true;
        }
    }

    if (has_cleared) {
        if (!has_unknown) return .cleared;
    }

    return .absent;
}

fn record_view_attribute(
    context: *const Context,
    facts: *ViewFacts,
    attribute: []const u8,
    value: PythonView,
) void {
    assert(attribute.len > 0);
    assert(value.span().end() <= context.source.len);

    const value_text = scan.trim_ascii(value.text(context.source));

    if (std.mem.eql(u8, attribute, "paginate_by")) {
        facts.paginate_by = if (is_empty_paginate_value(value_text)) .cleared else .set;
    } else if (std.mem.eql(u8, attribute, "ordering")) {
        facts.ordering = if (is_empty_ordering_value(value_text)) .cleared else .set;
    } else {
        if (std.mem.eql(u8, attribute, "model")) {
            facts.model = parse_model_reference_text(value_text, value.span().offset);
        } else if (std.mem.eql(u8, attribute, "queryset")) {
            facts.queryset = node_token_range(context, value);
        } else {}
    }
}

fn inspect_view_get_queryset(context: *const Context, method_view: PythonView) ViewQuerysetState {
    assert(context.front.language == .python);
    assert(method_view.span().end() <= context.source.len);

    const tokens = context.tokens_in(method_view.span());
    const base_index = context.lexer_index_from(method_view.span().offset);
    var order_state: OrderState = .default;
    var has_none = false;
    var has_custom = false;

    for (tokens, 0..) |token, offset| {
        if (token.kind != .identifier) continue;
        if (offset == 0) continue;
        if (!tokens[offset - 1].is_punctuation(.dot)) continue;
        if (offset + 1 >= tokens.len) continue;
        if (!tokens[offset + 1].is_punctuation(.paren_open)) continue;

        const name = context.text(token);
        const open_index = base_index + @as(u32, @intCast(offset + 1));
        if (context.pairs.partner_of(open_index) == null) continue;

        if (std.mem.eql(u8, name, "order_by")) {
            const close_index = context.pairs.partner_of(open_index) orelse continue;
            const arguments: TokenRange = .{ .end = close_index, .start = open_index + 1 };
            const has_argument = token_in(context.tokens, arguments) != null;

            order_state = if (has_argument) .ordered else .cleared;

            continue;
        }

        if (std.mem.eql(u8, name, "extra")) {
            const close_index = context.pairs.partner_of(open_index) orelse continue;

            if (extra_call_orders(context, .{ .close = close_index, .open = open_index })) {
                order_state = .ordered;
            }

            continue;
        }

        if (std.mem.eql(u8, name, "none")) {
            has_none = true;

            continue;
        }

        if (offset < 2) continue;
        if (manager_kind_of(context.text(tokens[offset - 2])) == null) continue;
        if (!scan.word_in(&unordered_methods, name)) has_custom = true;
    }

    if (order_state == .ordered) return .ordered;
    if (has_none) return .ordered;
    if (has_custom) return .custom;
    if (order_state == .cleared) return .cleared;
    return .unordered;
}

fn same_file_class_named(context: *const Context, name: []const u8) ?View {
    assert(context.front.language == .python);
    assert(name.len <= context.source.len);

    if (name.len == 0) return null;
    if (std.mem.findScalar(u8, name, '.') != null) return null;

    return context.nodes().first(&.{ .category = .@"struct", .name = name });
}

fn is_empty_slice(context: *const Context, range: TokenRange) bool {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    const colon_first = find_top_level_operator(context, range, .colon) orelse return false;

    const colon_second = find_top_level_operator(
        context,
        .{ .end = range.end, .start = colon_first + 1 },
        .colon,
    );

    if (colon_second) |second| {
        const after: TokenRange = .{ .end = range.end, .start = second + 1 };
        if (find_top_level_operator(context, after, .colon) != null) return false;

        if (token_in(context.tokens, after) != null) {
            const step = parse_slice_int(context, after) orelse return false;
            if (step <= 0) return false;
        }
    }

    const stop_segment: TokenRange = .{
        .end = colon_second orelse range.end,
        .start = colon_first + 1,
    };

    const stop = parse_slice_int(context, stop_segment) orelse return false;
    if (stop == 0) return true;

    if (token_in(context.tokens, .{ .end = colon_first, .start = range.start }) == null) {
        return false;
    }

    const start = parse_slice_int(context, .{ .end = colon_first, .start = range.start }) orelse
        return false;

    return start == stop or (start >= 0 and stop >= 0 and start >= stop);
}

fn parse_slice_int(context: *const Context, range: TokenRange) ?i64 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    const tokens = context.tokens;
    var cursor = token_in(tokens, range) orelse return null;
    var negative = false;

    if (tokens[cursor].exact_kind(PythonKind)) |exact| {
        switch (exact) {
            .minus, .plus => {
                negative = exact == .minus;
                cursor = token_in(tokens, .{ .end = range.end, .start = cursor + 1 }) orelse
                    return null;
            },
            else => {},
        }
    }

    if (token_in(tokens, .{ .end = range.end, .start = cursor + 1 }) != null) return null;

    const exact = tokens[cursor].exact_kind(PythonKind) orelse return null;

    switch (exact) {
        .number_binary, .number_hexadecimal, .number_integer, .number_octal => {},
        else => return null,
    }

    const raw = context.text(tokens[cursor]);
    var clean: [64]u8 = undefined;
    var length: usize = 0;

    for (raw) |byte| {
        if (byte == '_') continue;
        if (length == clean.len) return null;

        clean[length] = byte;
        length += 1;
    }

    if (length == 0) return null;

    const magnitude = std.fmt.parseInt(i64, clean[0..length], 0) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => return null,
    };

    assert(magnitude >= 0);

    const signed = if (negative) -magnitude else magnitude;

    assert(signed > std.math.minInt(i64));

    return signed;
}

fn is_queryset_integer_index(context: *const Context, range: TokenRange) bool {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var depth: u32 = 0;
    var has_significant = false;

    for (context.tokens[range.start..range.end]) |token| {
        if (!Token.is_significant(token.kind)) continue;

        has_significant = true;

        if (token.opens_a_group_or_block()) {
            depth += 1;

            continue;
        }

        if (token.closes_a_group_or_block()) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.kind == .string) return false;

        const exact = token.exact_kind(PythonKind) orelse continue;

        if (token.kind == .number) {
            switch (exact) {
                .number_binary, .number_hexadecimal, .number_integer, .number_octal => {},
                else => return false,
            }
        }

        switch (exact) {
            .comma, .false_keyword, .none_keyword, .true_keyword => return false,
            else => {},
        }
    }

    return has_significant;
}

fn token_in_expression_previous(context: *const Context, before: u32) ?u32 {
    assert(before <= context.tokens.len);
    assert(context.front.language == .python);

    const inside_group = before < context.tokens.len and context.pairs.depth_of(before) > 0;
    var index = before;

    for (0..before) |_| {
        index -= 1;

        switch (context.tokens[index].kind) {
            .comment => continue,
            .newline => if (inside_group) continue else return null,
            .block_start, .block_end => return null,
            else => {
                assert(index < before);

                return index;
            },
        }
    }

    return null;
}

fn token_in_expression_next(context: *const Context, after: u32) ?u32 {
    assert(after < context.tokens.len);
    assert(context.front.language == .python);

    const inside_group = context.pairs.depth_of(after) > 0;
    var index = after + 1;

    for (0..context.tokens.len - index) |_| {
        switch (context.tokens[index].kind) {
            .comment => index += 1,
            .newline => if (inside_group) {
                index += 1;
            } else {
                return null;
            },
            .block_start, .block_end => return null,
            else => {
                assert(index > after);

                return index;
            },
        }
    }

    return null;
}

fn chain_start_before(context: *const Context, end: u32) ?u32 {
    assert(end < context.tokens.len);
    assert(context.front.language == .python);

    const cursor_first = token_in_expression_previous(context, end) orelse return null;
    var cursor = cursor_first;
    var start = cursor;

    for (0..chain_depth_max * 2) |_| {
        const token = context.tokens[cursor];
        const is_close_group = token.is_punctuation(.paren_close) or
            (cursor != cursor_first and token.is_punctuation(.bracket_close));

        if (is_close_group) {
            const open = context.pairs.partner_of(cursor) orelse return null;

            start = open;

            const before_open = token_in_expression_previous(context, open) orelse break;
            const before_token = context.tokens[before_open];
            const is_postfix = before_token.kind == .identifier or
                before_token.is_punctuation(.paren_close) or
                before_token.is_punctuation(.bracket_close);

            if (!is_postfix) break;

            cursor = before_open;

            continue;
        }

        if (token.kind != .identifier) break;

        start = cursor;

        const before_name = token_in_expression_previous(context, cursor) orelse break;
        if (!context.tokens[before_name].is_punctuation(.dot)) break;

        cursor = token_in_expression_previous(context, before_name) orelse break;
    }

    if (start >= end) return null;
    return start;
}

fn slice_followed_by_order_free_method(
    context: *const Context,
    options: struct { chain_start: u32, close: u32 },
) bool {
    assert(options.chain_start < options.close);
    assert(options.close < context.tokens.len);

    const tokens = context.tokens;
    var chain_start = options.chain_start;
    var cursor = options.close;

    for (0..paren_depth_max) |_| {
        const token_next = token_in_expression_next(context, cursor) orelse return false;

        if (!tokens[token_next].is_punctuation(.paren_close)) break;

        const open = context.pairs.partner_of(token_next) orelse return false;

        if (!is_grouping_paren_around(
            context,
            .{ .open = open, .target_start = chain_start },
        )) return false;

        chain_start = open;
        cursor = token_next;
    }

    const dot = token_in_expression_next(context, cursor) orelse return false;
    if (!tokens[dot].is_punctuation(.dot)) return false;

    const method = token_in_expression_next(context, dot) orelse return false;
    if (tokens[method].kind != .identifier) return false;

    const name = context.text(tokens[method]);
    const is_order_free = std.mem.eql(u8, name, "exists") or std.mem.eql(u8, name, "count");
    if (!is_order_free) return false;

    const paren = token_in_expression_next(context, method) orelse return false;
    if (!tokens[paren].is_punctuation(.paren_open)) return false;

    return context.pairs.partner_of(paren) != null;
}

fn is_grouping_paren_around(
    context: *const Context,
    options: struct { open: u32, target_start: u32 },
) bool {
    assert(options.open < context.tokens.len);
    assert(options.target_start < context.tokens.len);

    if (options.open >= options.target_start) return false;

    if (token_in_expression_previous(context, options.open)) |before| {
        const token = context.tokens[before];
        if (token.kind == .identifier) return false;
        if (token.is_punctuation(.paren_close)) return false;
        if (token.is_punctuation(.bracket_close)) return false;
    }

    var cursor = options.open + 1;

    for (0..paren_depth_max) |_| {
        const rest: TokenRange = .{ .end = options.target_start, .start = cursor };
        const token_next = token_in(context.tokens, rest) orelse return true;
        if (!context.tokens[token_next].is_punctuation(.paren_open)) return false;

        cursor = token_next + 1;
    }

    return false;
}

fn is_batch_delete_slice(context: *const Context, open: u32) bool {
    assert(open < context.tokens.len);
    assert(context.tokens[open].exact_kind(PythonKind) == .bracket_open);

    const slice_offset = context.tokens[open].offset;

    if (slice_inline_in_filter_delete(context, slice_offset)) return true;

    const declaration = innermost_declaration_holding(context, slice_offset) orelse return false;
    const target_and_value = declaration_target_and_value(declaration) orelse return false;
    if (!target_and_value.value.span().contains(slice_offset)) return false;

    const unwrapped = unwrap_wrapper_expression(context, target_and_value.value);
    if (unwrapped.kind() != .subscript) return false;
    if (!unwrapped.span().contains(slice_offset)) return false;

    const assigned = target_and_value.target.text(context.source);
    const start_statement = statement_following_first(declaration) orelse return false;

    return block_deletes_variable(context, start_statement, assigned);
}

fn slice_inline_in_filter_delete(context: *const Context, slice_offset: u32) bool {
    assert(slice_offset < context.source.len);
    assert(context.front.language == .python);

    var next = context.front.enclosing(.call, slice_offset);

    for (0..context.front.node_count()) |_| {
        const call_view = next orelse return false;

        next = call_view.ancestor_of(.call);

        const call = call_view.as_call() orelse continue;
        const name_token = call.name_token() orelse continue;
        if (!std.mem.eql(u8, context.front_text(name_token), "filter")) continue;

        const end_token = call_view.token_end();
        if (end_token == 0) continue;

        var cursor = end_token - 1;

        for (0..chain_depth_max) |_| {
            const dot = token_in_expression_next(context, cursor) orelse break;
            if (!context.tokens[dot].is_punctuation(.dot)) break;

            const method = token_in_expression_next(context, dot) orelse break;
            if (context.tokens[method].kind != .identifier) break;

            const paren = token_in_expression_next(context, method) orelse break;
            if (!context.tokens[paren].is_punctuation(.paren_open)) break;

            const close = context.pairs.partner_of(paren) orelse break;
            if (std.mem.eql(u8, context.text(context.tokens[method]), "delete")) return true;

            cursor = close;
        }
    }

    return false;
}

fn innermost_declaration_holding(context: *const Context, slice_offset: u32) ?PythonView {
    assert(slice_offset < context.source.len);
    assert(context.front.language == .python);

    var current = context.front.enclosing(.declaration, slice_offset);

    for (0..context.front.node_count()) |_| {
        const held = current orelse return null;

        switch (held.python.kind()) {
            .ann_assign, .assign, .named_expr => return held.python,
            else => current = held.ancestor_of(.declaration),
        }
    }

    return null;
}

fn declaration_target_and_value(declaration: PythonView) ?TargetAndValue {
    assert(declaration.index() < declaration.node_count());

    if (declaration.kind() == .named_expr) {
        const target = declaration.child_at(0) orelse return null;
        const value = declaration.child_at(1) orelse return null;
        if (target.kind() != .name_node) return null;

        assert(value.index() > target.index());

        return .{ .target = target, .value = value };
    }

    const assign = declaration.as_assign() orelse return null;
    const value = assign.value() orelse return null;
    var targets = assign.targets();
    const target = targets.next() orelse return null;
    if (target.kind() != .name_node) return null;

    assert(value.index() > target.index());

    return .{ .target = target, .value = value };
}

fn declaration_value_for_name(
    context: *const Context,
    declaration: PythonView,
    name: []const u8,
) ?PythonView {
    assert(declaration.index() < declaration.node_count());
    assert(name.len > 0);

    if (declaration.kind() == .named_expr) {
        const target = declaration.child_at(0) orelse return null;
        if (target.kind() != .name_node) return null;
        if (!std.mem.eql(u8, target.text(context.source), name)) return null;

        return declaration.child_at(1);
    }

    const assign = declaration.as_assign() orelse return null;
    const value = assign.value() orelse return null;
    var targets = assign.targets();

    for (0..targets.remaining) |_| {
        const target = targets.next() orelse break;

        if (match_target_value(
            context,
            &.{ .target_root = target, .value_root = value },
            name,
        )) |bound| return bound;
    }

    return null;
}

fn match_target_value(
    context: *const Context,
    options: *const struct { target_root: PythonView, value_root: PythonView },
    name: []const u8,
) ?PythonView {
    assert(options.target_root.index() < options.target_root.node_count());
    assert(options.value_root.index() < options.value_root.node_count());
    assert(name.len > 0);

    var stack: [argument_count_max]TargetAndValue = undefined;
    var count: u32 = 1;

    stack[0] = .{ .target = options.target_root, .value = options.value_root };

    for (0..flow_work_max) |_| {
        if (count == 0) return null;

        count -= 1;

        const target = stack[count].target.unwrap_parenthesized();
        const value = stack[count].value.unwrap_parenthesized();

        if (target.kind() == .name_node) {
            if (std.mem.eql(u8, target.text(context.source), name)) return value;

            continue;
        }

        const is_sequence = target.kind() == .tuple or target.kind() == .list;
        if (!is_sequence) continue;

        const value_is_sequence = value.kind() == .tuple or value.kind() == .list;

        if (!value_is_sequence) {
            if (span_references_identifier(context, target.span(), name)) return value;

            continue;
        }

        if (!push_sequence_pairs(
            context,
            &.{ .target = target, .value = value },
            name,
            &stack,
            &count,
        )) return options.value_root;
    }

    return null;
}

fn push_sequence_pairs(
    context: *const Context,
    options: *const struct { target: PythonView, value: PythonView },
    name: []const u8,
    stack: *[argument_count_max]TargetAndValue,
    count: *u32,
) bool {
    assert(options.target.kind() == .tuple or options.target.kind() == .list);
    assert(options.value.kind() == .tuple or options.value.kind() == .list);
    assert(name.len > 0);
    assert(count.* <= argument_count_max);

    const target_count = sequence_length(options.target);
    const value_count = sequence_length(options.value);
    const value_starred = options.value.child_first_of(.starred) != null;
    var children = options.target.children();
    var starred = false;

    for (0..target_count) |position| {
        const child = children.next() orelse break;

        if (child.kind() == .starred) {
            if (span_references_identifier(context, child.span(), name)) return false;

            starred = true;

            continue;
        }

        const is_paired = value_count + @intFromBool(starred) >= target_count and !value_starred;
        const is_skipped = !is_paired or count.* >= argument_count_max;

        if (is_skipped) {
            if (span_references_identifier(context, child.span(), name)) return false;

            continue;
        }

        const slot = if (starred) value_count - (target_count - position) else position;

        stack[count.*] = .{ .target = child, .value = options.value.child_at(@intCast(slot)).? };
        count.* += 1;
    }

    return true;
}

fn sequence_length(sequence: PythonView) u32 {
    assert(sequence.kind() == .tuple or sequence.kind() == .list);
    assert(sequence.index() < sequence.node_count());

    var children = sequence.children();
    var count: u32 = 0;

    for (0..children.remaining) |_| {
        if (children.next() == null) break;

        count += 1;
    }

    assert(count < sequence.node_count());

    return count;
}

fn unwrap_wrapper_expression(context: *const Context, expression: PythonView) PythonView {
    assert(context.front.language == .python);
    assert(expression.span().end() <= context.source.len);

    var current = expression;

    for (0..paren_depth_max) |_| {
        if (current.kind() == .parenthesized) {
            current = current.child_first() orelse break;

            continue;
        }

        if (current.kind() == .call) {
            const call = current.as_call() orelse break;
            const callee = call.callee() orelse break;
            if (callee.kind() != .name_node) break;
            if (!scan.word_in(&wrapper_call_names, callee.text(context.source))) break;

            var arguments = call.arguments();
            const argument = arguments.next() orelse break;
            if (arguments.next() != null) break;

            current = argument;

            continue;
        }

        break;
    }

    return current;
}

fn statement_following_first(declaration: PythonView) ?PythonView {
    assert(declaration.index() < declaration.node_count());

    if (declaration.kind() != .named_expr) {
        const found = declaration.sibling_next();

        if (found) |sibling| assert(sibling.index() > declaration.index());

        return found;
    }

    var current = declaration.parent();

    for (0..8) |_| {
        const held = current orelse return null;

        switch (held.kind()) {
            .@"if", .@"while" => {
                const body = held.child_first_of(.block) orelse return null;

                return body.child_first();
            },
            else => {},
        }

        current = held.parent();
    }

    return null;
}

fn block_deletes_variable(
    context: *const Context,
    start_statement: PythonView,
    variable: []const u8,
) bool {
    assert(variable.len > 0);
    assert(start_statement.span().end() <= context.source.len);

    var current: ?PythonView = start_statement;

    for (0..statement_lookahead_max) |_| {
        const statement = current orelse return false;

        if (statement_filter_deletes_variable(context, statement, variable)) return true;

        if (statement.as_assign()) |assign| {
            var targets = assign.targets();

            for (0..targets.remaining) |_| {
                const target = targets.next() orelse break;
                if (node_is_name(context, target, variable)) return false;
            }
        }

        if (statement.kind() == .@"return") {
            if (span_references_identifier(context, statement.span(), variable)) return false;
        }

        current = statement.sibling_next();
    }

    return false;
}

fn statement_filter_deletes_variable(
    context: *const Context,
    statement: PythonView,
    variable: []const u8,
) bool {
    assert(variable.len > 0);
    assert(statement.span().end() <= context.source.len);

    const tokens = context.tokens_in(statement.span());
    const base_index = context.lexer_index_from(statement.span().offset);

    for (tokens, 0..) |token, offset| {
        if (!token_is_word(context, token, "delete")) continue;
        if (offset == 0) continue;
        if (!tokens[offset - 1].is_punctuation(.dot)) continue;
        if (offset + 1 >= tokens.len) continue;
        if (!tokens[offset + 1].is_punctuation(.paren_open)) continue;

        const dot_index = base_index + @as(u32, @intCast(offset - 1));
        const chain_start = chain_start_before(context, dot_index) orelse continue;

        if (chain_filter_uses_variable(
            context,
            .{ .end = dot_index, .start = chain_start },
            variable,
        )) return true;
    }

    return false;
}

fn chain_filter_uses_variable(
    context: *const Context,
    range: TokenRange,
    variable: []const u8,
) bool {
    assert(range.start < range.end);
    assert(variable.len > 0);

    const tokens = context.tokens;

    for (range.start..range.end) |position| {
        const index: u32 = @intCast(position);
        const token = tokens[index];
        if (!token_is_word(context, token, "filter")) continue;
        if (index == range.start) continue;
        if (!tokens[index - 1].is_punctuation(.dot)) continue;

        const open = token_in(tokens, .{ .end = range.end, .start = index + 1 }) orelse continue;
        if (!tokens[open].is_punctuation(.paren_open)) continue;

        const close = context.pairs.partner_of(open) orelse continue;
        if (close >= range.end) continue;

        var arguments: [argument_count_max]TokenRange = undefined;

        const count = collect_call_arguments(
            context,
            .{ .close = close, .open = open },
            &arguments,
        );

        for (arguments[0..count]) |argument| {
            const keyword = keyword_argument_value(context, argument) orelse continue;
            const slice = tokens[keyword.value.start..keyword.value.end];
            if (tokens_reference_identifier(context, slice, variable)) return true;
        }
    }

    return false;
}

fn span_references_identifier(context: *const Context, span: Span, name: []const u8) bool {
    assert(span.end() <= context.source.len);
    assert(name.len > 0);

    return tokens_reference_identifier(context, context.tokens_in(span), name);
}

fn tokens_reference_identifier(
    context: *const Context,
    tokens: []const Token,
    name: []const u8,
) bool {
    assert(context.front.language == .python);
    assert(tokens.len <= context.tokens.len);
    assert(name.len > 0);

    for (tokens, 0..) |token, offset| {
        if (token.kind != .identifier) continue;
        if (!std.mem.eql(u8, context.text(token), name)) continue;

        if (offset > 0) {
            if (tokens[offset - 1].is_punctuation(.dot)) continue;
        }

        return true;
    }

    return false;
}

fn chain_states_equivalent(
    options: struct { left: *const ChainState, right: *const ChainState },
) bool {
    assert(options.left.filter_field_count <= filter_field_count_max);
    assert(options.right.filter_field_count <= filter_field_count_max);

    const left = options.left;
    const right = options.right;

    if (left.fallback_set != right.fallback_set) return false;
    if (left.has_orm_method != right.has_orm_method) return false;
    if (left.manager != right.manager) return false;
    if (!std.mem.eql(u8, left.manager_name, right.manager_name)) return false;
    if (left.order_state != right.order_state) return false;
    if (left.trivial != right.trivial) return false;
    if (left.model.origin != right.model.origin) return false;
    if (left.model.file_index != right.model.file_index) return false;
    if (left.filter_field_count != right.filter_field_count) return false;
    if (!std.mem.eql(u8, left.model.name, right.model.name)) return false;
    if (!std.mem.eql(u8, left.model.qualifier, right.model.qualifier)) return false;

    for (left.filter_fields[0..left.filter_field_count], 0..) |field, index| {
        if (!std.mem.eql(u8, field, right.filter_fields[index])) return false;
    }

    return true;
}

fn unwrap_else_part(node: PythonView) ?PythonView {
    assert(node.index() < node.node_count());
    assert(node.span().length <= std.math.maxInt(u32));

    if (node.kind() == .else_clause) return node.child_first();
    return node;
}

fn with_header_binds_name(
    context: *const Context,
    statement: PythonView,
    body_offset: u32,
    name: []const u8,
) bool {
    assert(statement.index() < statement.node_count());
    assert(name.len > 0);
    assert(body_offset <= context.source.len);

    const tokens = context.tokens_in(statement.span());

    for (tokens, 0..) |token, offset| {
        if (token.offset >= body_offset) break;
        if (token.exact_kind(PythonKind) != .as_keyword) continue;
        if (offset + 1 >= tokens.len) continue;

        const target = tokens[offset + 1];
        if (target.kind != .identifier) continue;
        if (std.mem.eql(u8, context.text(target), name)) return true;
    }

    return false;
}

fn collect_match_cases(
    statement: PythonView,
    out: *[argument_count_max]PythonView,
    has_wildcard: *bool,
) u32 {
    assert(statement.kind() == .match);
    assert(!has_wildcard.*);

    var case_count: u32 = 0;
    var children = statement.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.kind() != .match_case) continue;

        if (match_case_is_wildcard(child)) has_wildcard.* = true;

        const body = child.child_first_of(.block) orelse continue;
        if (case_count >= argument_count_max) continue;

        out[case_count] = body;
        case_count += 1;
    }

    assert(case_count <= argument_count_max);

    return case_count;
}

fn match_case_is_wildcard(case_node: PythonView) bool {
    assert(case_node.kind() == .match_case);

    if (case_node.child_at(2) != null) return false;

    const pattern = case_node.child_first() orelse return false;
    if (pattern.kind() != .match_as) return false;
    return pattern.child_first() == null;
}

fn apply_named_exprs(
    environment: *Env,
    root: PythonView,
    limit_offset: u32,
    name: []const u8,
    flow: *FlowState,
) void {
    assert(root.index() < root.node_count());
    assert(name.len > 0);
    assert(limit_offset <= environment.context.source.len);

    var stack: [flow_work_max]PythonView = undefined;
    var stack_count: u32 = 1;

    stack[0] = root;

    for (0..flow_steps_max) |_| {
        if (stack_count == 0) break;

        stack_count -= 1;

        const node = stack[stack_count];
        if (node.span().offset >= limit_offset) continue;

        if (node.index() != root.index()) {
            switch (node.kind()) {
                .async_function_def, .block, .class_def, .function_def, .lambda => continue,
                else => {},
            }
        }

        if (node.kind() == .named_expr) {
            if (!node.span().contains(limit_offset)) {
                if (declaration_value_for_name(environment.context, node, name)) |value| {
                    apply_value_to_flow(environment, value, name, flow);
                }

                continue;
            }
        }

        push_children_reversed(&stack, &stack_count, node);
    }
}

fn push_children_reversed(
    stack: *[flow_work_max]PythonView,
    stack_count: *u32,
    node: PythonView,
) void {
    assert(stack_count.* <= flow_work_max);
    assert(node.index() < node.node_count());

    var kids: [argument_count_max]PythonView = undefined;
    var kid_count: u32 = 0;
    var children = node.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (kid_count >= argument_count_max) break;

        kids[kid_count] = child;
        kid_count += 1;
    }

    var index = kid_count;

    for (0..kid_count) |_| {
        index -= 1;

        if (stack_count.* >= flow_work_max) break;

        stack[stack_count.*] = kids[index];
        stack_count.* += 1;
    }
}

fn apply_value_to_flow(
    environment: *Env,
    value: PythonView,
    name: []const u8,
    flow: *FlowState,
) void {
    assert(name.len > 0);
    assert(value.span().end() <= environment.context.source.len);

    const rhs_range = node_token_range(environment.context, value) orelse {
        flow.* = .empty;
        flow.has_non_queryset = true;

        return;
    };
    const prior = flow.*;
    const binding: SelfBinding = .{ .flow = &prior, .name = name };
    var state = EvalState.init(rhs_range);

    for (0..flow_steps_max + 1) |_| {
        switch (state.step_until_leaf(environment.context)) {
            .done => |result| {
                flow.* = result;

                return;
            },
            .leaf => |leaf| {
                if (!state.push_value(&eval_leaf_bound(environment, leaf, &binding))) {
                    flow.* = .empty;

                    return;
                }
            },
        }
    }

    flow.* = .empty;
}

fn chain_states_of(environment: *Env, range: TokenRange) FlowState {
    assert(range.start < range.end);
    assert(range.end <= environment.context.tokens.len);

    var state = EvalState.init(range);

    for (0..flow_steps_max + 1) |_| {
        switch (state.step_until_leaf(environment.context)) {
            .done => |flow| return flow,
            .leaf => |leaf| {
                const flow = if (direct_chain_state(
                    environment,
                    leaf.base,
                    leaf.has_suffixes,
                )) |direct|
                    FlowState.single(&direct)
                else blk: {
                    var local = local_chain_states(environment, leaf.base);
                    if (local.count == 0) local.has_non_queryset = true;

                    break :blk local;
                };

                if (!state.push_value(&flow)) return .empty;
            },
        }
    }

    return .empty;
}

fn eval_leaf_bound(environment: *Env, leaf: LeafExpr, binding: *const SelfBinding) FlowState {
    assert(leaf.base.start < leaf.base.end);
    assert(leaf.base.end <= environment.context.tokens.len);
    assert(binding.name.len > 0);

    if (direct_chain_state(environment, leaf.base, leaf.has_suffixes)) |state| {
        return FlowState.single(&state);
    }

    var extended = binding.flow.*;

    if (extended.count > 0) {
        if (extend_flow_with_variable(environment.context, leaf.base, binding.name, &extended)) {
            return extended;
        }
    }

    var none: FlowState = .empty;

    none.has_non_queryset = true;
    if (is_alias_chain(environment.context, leaf.base, binding.name)) none.alias = leaf.base;

    return none;
}

fn is_alias_chain(context: *const Context, range: TokenRange, self_name: []const u8) bool {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const tokens = context.tokens;
    if (tokens[range.start].kind != .identifier) return false;
    if (std.mem.eql(u8, context.text(tokens[range.start]), self_name)) return false;

    const after = token_in(tokens, .{ .end = range.end, .start = range.start + 1 }) orelse
        return true;

    return tokens[after].is_punctuation(.dot);
}

fn is_in_place_sort_statement(
    context: *const Context,
    statement: PythonView,
    name: []const u8,
) bool {
    assert(statement.index() < statement.node_count());
    assert(name.len > 0);

    const range = node_token_range(context, statement) orelse return false;
    const tokens = context.tokens;
    const first = token_in(tokens, range) orelse return false;
    if (tokens[first].kind != .identifier) return false;
    if (!std.mem.eql(u8, context.text(tokens[first]), name)) return false;

    const dot = token_in(tokens, .{ .end = range.end, .start = first + 1 }) orelse return false;
    if (!tokens[dot].is_punctuation(.dot)) return false;

    const method = token_in(tokens, .{ .end = range.end, .start = dot + 1 }) orelse return false;
    if (tokens[method].kind != .identifier) return false;
    if (!std.mem.eql(u8, context.text(tokens[method]), "sort")) return false;

    const open = token_in(tokens, .{ .end = range.end, .start = method + 1 }) orelse return false;
    if (!tokens[open].is_punctuation(.paren_open)) return false;

    const close = context.pairs.partner_of(open) orelse return false;

    return token_in(tokens, .{ .end = range.end, .start = close + 1 }) == null;
}

fn split_inline_conditional(context: *const Context, range: TokenRange) ?RangeSplit {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const tokens = context.tokens;
    const if_index = find_top_level_operator(context, range, .if_keyword) orelse return null;
    var depth: u32 = 0;
    var cond_depth: u32 = 0;
    var else_index: ?u32 = null;

    for (if_index + 1..range.end) |position| {
        const index: u32 = @intCast(position);
        const token = tokens[index];

        if (token.opens_a_group_or_block()) {
            depth += 1;

            continue;
        }

        if (token.closes_a_group_or_block()) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;

        if (token.exact_kind(PythonKind) == .if_keyword) {
            cond_depth += 1;
        } else if (token.exact_kind(PythonKind) == .else_keyword) {
            if (cond_depth == 0) {
                else_index = index;

                break;
            }

            cond_depth -= 1;
        } else {}
    }

    const found_else = else_index orelse return null;
    const then_end = trim_end(tokens, .{ .end = if_index, .start = range.start });
    const else_start = token_in(tokens, .{ .end = range.end, .start = found_else + 1 }) orelse
        return null;
    if (range.start >= then_end) return null;
    if (else_start >= range.end) return null;

    return .{
        .left = .{ .end = then_end, .start = range.start },
        .right = .{ .end = range.end, .start = else_start },
    };
}

fn split_top_level_binary(
    context: *const Context,
    range: TokenRange,
    op_kind: PythonKind,
) ?RangeSplit {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const tokens = context.tokens;
    const op_index = find_top_level_operator(context, range, op_kind) orelse return null;
    const left_end = trim_end(tokens, .{ .end = op_index, .start = range.start });
    const right_start = token_in(tokens, .{ .end = range.end, .start = op_index + 1 }) orelse
        return null;
    if (range.start >= left_end) return null;
    if (right_start >= range.end) return null;

    return .{
        .left = .{ .end = left_end, .start = range.start },
        .right = .{ .end = range.end, .start = right_start },
    };
}

fn combine_queryset_flows(
    pair: struct { left: *const FlowState, right: *const FlowState },
    is_and: bool,
) FlowState {
    assert(pair.left.count <= reaching_state_max);
    assert(pair.right.count <= reaching_state_max);

    var combined: FlowState = .empty;
    combined.has_non_queryset = true;

    if (pair.left.count == 0) return combined;
    if (pair.right.count == 0) return combined;

    combined.has_non_queryset = false;

    for (pair.left.states[0..pair.left.count]) |lhs| {
        for (pair.right.states[0..pair.right.count]) |rhs| {
            var merged = lhs;

            merged.order_state = combined_order_state(.{
                .left = lhs.order_state,
                .right = rhs.order_state,
            });
            merged.has_orm_method = lhs.has_orm_method or rhs.has_orm_method;
            merged.fallback_set = lhs.fallback_set and rhs.fallback_set;

            if (is_and) {
                merged.trivial = lhs.trivial or rhs.trivial;

                for (rhs.filter_fields[0..rhs.filter_field_count]) |field| {
                    merged.record_filter_field(field);
                }
            } else {
                merged.trivial = false;
                merged.filter_field_count = 0;
            }

            combined.add(&merged);
        }
    }

    return combined;
}

fn combined_order_state(options: struct { left: OrderState, right: OrderState }) OrderState {
    if (options.right == .ordered) return .ordered;
    if (options.left == .ordered) return .ordered;
    if (options.right == .cleared) return .cleared;
    if (options.left == .cleared) return .cleared;
    return .default;
}

fn extend_flow_with_variable(
    context: *const Context,
    range: TokenRange,
    receiver: []const u8,
    flow: *FlowState,
) bool {
    assert(range.start < range.end);
    assert(receiver.len > 0);
    assert(flow.count > 0);

    const unwrapped = unwrap_parens(context, range);
    const tokens = context.tokens;

    if (tokens[unwrapped.start].kind == .identifier) {
        const rest: TokenRange = .{ .end = unwrapped.end, .start = unwrapped.start + 1 };

        if (token_in(tokens, rest) == null) {
            if (std.mem.eql(u8, context.text(tokens[unwrapped.start]), receiver)) return true;
        }
    }

    var updated: FlowState = .empty;
    var any_extended = false;

    updated.has_non_queryset = flow.has_non_queryset;

    for (flow.states[0..flow.count]) |state| {
        var extended = state;

        if (apply_variable_extension(context, range, receiver, &extended)) {
            updated.add(&extended);
            any_extended = true;
        }
    }

    if (!any_extended) return false;

    flow.* = updated;

    return true;
}

fn apply_suffix_to_flow(
    context: *const Context,
    flow_in: *const FlowState,
    suffix: TokenRange,
) FlowState {
    assert(flow_in.count <= reaching_state_max);
    assert(suffix.start <= suffix.end);

    var next: FlowState = .empty;

    for (flow_in.states[0..flow_in.count]) |state| {
        var updated = state;
        const methods = walk_chain_methods(context, suffix, &updated) orelse continue;
        if (methods == 0) continue;

        next.add(&updated);
    }

    return next;
}

fn unwrap_leading_groups(
    context: *const Context,
    range_in: TokenRange,
    suffixes: *[paren_depth_max]TokenRange,
    suffix_count: *u32,
) TokenRange {
    assert(range_in.start < range_in.end);
    assert(suffix_count.* == 0);

    const tokens = context.tokens;
    var current = unwrap_parens(context, range_in);

    for (0..paren_depth_max) |_| {
        if (!tokens[current.start].is_punctuation(.paren_open)) break;

        const close = context.pairs.partner_of(current.start) orelse break;
        if (close + 1 >= current.end) break;
        if (suffix_count.* == paren_depth_max) break;

        const suffix_start = token_in(tokens, .{ .end = current.end, .start = close + 1 }) orelse
            break;
        const inner_start = token_in(tokens, .{ .end = close, .start = current.start + 1 }) orelse
            break;
        const inner_end = trim_end(tokens, .{ .end = close, .start = inner_start });
        if (inner_start >= inner_end) break;

        suffixes[suffix_count.*] = .{ .end = current.end, .start = suffix_start };
        suffix_count.* += 1;
        current = unwrap_parens(context, .{ .end = inner_end, .start = inner_start });
    }

    return current;
}

fn unwrap_parens(context: *const Context, range_in: TokenRange) TokenRange {
    assert(range_in.start < range_in.end);
    assert(range_in.end <= context.tokens.len);

    const tokens = context.tokens;
    var current = range_in;

    for (0..paren_depth_max) |_| {
        if (!tokens[current.start].is_punctuation(.paren_open)) break;

        const close = context.pairs.partner_of(current.start) orelse break;
        if (close + 1 != current.end) break;

        const inner_start = token_in(tokens, .{ .end = close, .start = current.start + 1 }) orelse
            break;
        const inner_end = trim_end(tokens, .{ .end = close, .start = inner_start });
        if (inner_start >= inner_end) break;

        current = .{ .end = inner_end, .start = inner_start };
    }

    return current;
}

fn direct_chain_state(environment: *Env, range: TokenRange, allow_bare_manager: bool) ?ChainState {
    const context = environment.context;

    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const head = parse_manager_head(context, range) orelse
        parse_named_manager_head(environment, range) orelse
        parse_reverse_manager_head(environment, range, allow_bare_manager) orelse
        return null;

    var state = ChainState.init(&head.model, head.manager);

    state.fallback_set = head.fallback_set;
    state.manager_name = head.manager_name;

    if (head.after_manager) |after_manager| {
        const methods = walk_chain_methods(
            context,
            .{ .end = range.end, .start = after_manager },
            &state,
        ) orelse return null;

        if (methods == 0) return null;

        return state;
    }

    if (allow_bare_manager) return state;
    return null;
}

fn parse_reverse_manager_head(
    environment: *Env,
    range: TokenRange,
    allow_bare_manager: bool,
) ?HeadParsed {
    const context = environment.context;

    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const found = find_last_reverse_attribute(context, range) orelse return null;

    if (found.after == null) {
        if (!allow_bare_manager) return null;
    }

    const attribute_token = context.tokens[found.attribute_index];
    const attribute_name = context.text(attribute_token);
    const use_offset = attribute_token.offset;
    const receiver_hint: []const u8 = if (found.receiver_ident) |index| blk: {
        const text = context.text(context.tokens[index]);

        break :blk if (std.mem.eql(u8, text, "self"))
            enclosing_class_name(context, use_offset) orelse ""
        else
            text;
    } else "";
    var is_fallback = false;

    const model = resolve_related_manager(
        environment,
        &.{ .attribute_name = attribute_name, .receiver_hint = receiver_hint },
        use_offset,
        &is_fallback,
    ) orelse return null;

    return .{
        .after_manager = found.after,
        .fallback_set = is_fallback,
        .manager = .default,
        .model = model,
    };
}

fn find_last_reverse_attribute(context: *const Context, range: TokenRange) ?ReverseAttrHit {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const tokens = context.tokens;
    var cursor: u32 = range.start;
    var ident_previous: ?u32 = null;

    if (tokens[cursor].kind == .identifier) {
        ident_previous = cursor;
        cursor += 1;
    } else if (tokens[cursor].is_punctuation(.paren_open)) {
        const close = context.pairs.partner_of(cursor) orelse return null;
        if (close >= range.end) return null;

        cursor = close + 1;
    } else {
        return null;
    }

    var attribute_last: ?ReverseAttrHit = null;

    for (0..chain_depth_max * 2) |_| {
        const index_next = token_in(tokens, .{ .end = range.end, .start = cursor }) orelse break;
        const token_next = tokens[index_next];
        const opens_postfix = token_next.is_punctuation(.paren_open) or
            token_next.is_punctuation(.bracket_open);

        if (opens_postfix) {
            const close = context.pairs.partner_of(index_next) orelse return null;
            if (close >= range.end) return null;

            cursor = close + 1;
            ident_previous = null;

            continue;
        }

        if (!token_next.is_punctuation(.dot)) return null;

        const member = token_in(tokens, .{ .end = range.end, .start = index_next + 1 }) orelse
            return null;
        if (tokens[member].kind != .identifier) return null;

        const after = token_in(tokens, .{ .end = range.end, .start = member + 1 });

        if (after) |after_index| {
            if (tokens[after_index].is_punctuation(.paren_open)) {
                const close = context.pairs.partner_of(after_index) orelse return null;
                if (close >= range.end) return null;

                cursor = close + 1;
                ident_previous = null;

                continue;
            }
        }

        attribute_last = .{
            .after = after,
            .attribute_index = member,
            .receiver_ident = ident_previous,
        };
        ident_previous = member;
        cursor = member + 1;
    }

    return attribute_last;
}

fn resolve_related_manager(
    environment: *Env,
    options: *const struct { attribute_name: []const u8, receiver_hint: []const u8 },
    use_offset: u32,
    is_fallback: *bool,
) ?ModelReference {
    assert(options.attribute_name.len > 0);
    assert(options.receiver_hint.len <= environment.context.source.len);
    assert(use_offset < environment.context.source.len);

    const name = options.attribute_name;
    const relations = environment.relations;
    var matches: [argument_count_max]u32 = undefined;
    var match_count = find_relation_matches(relations, name, &matches);

    if (match_count == 0) {
        if (!relations.imports_loaded) {
            relations.imports_loaded = true;
            collect_imported_relations(environment.context, relations);

            match_count = find_relation_matches(relations, name, &matches);
        }
    }

    if (match_count == 1) {
        return model_reference_from_relation(&relations.entries[matches[0]], use_offset);
    }

    if (match_count > 1) {
        return pick_ambiguous_relation(
            environment,
            matches[0..match_count],
            options.receiver_hint,
            use_offset,
        );
    }

    if (std.mem.endsWith(u8, name, "_set")) {
        if (!relations.sibling_loaded) {
            relations.sibling_loaded = true;
            collect_sibling_relations(environment.context, relations);

            match_count = find_relation_matches(relations, name, &matches);
        }
    }

    if (match_count > 0) {
        return model_reference_from_relation(&relations.entries[matches[0]], use_offset);
    }

    return resolve_fallback_reverse_set(
        environment.context,
        relations,
        name,
        use_offset,
        is_fallback,
    );
}

fn find_relation_matches(
    relations: *const RelationTable,
    attribute_name: []const u8,
    out: *[argument_count_max]u32,
) u32 {
    assert(relations.count <= relation_count_max);
    assert(attribute_name.len > 0);

    var count: u32 = 0;

    for (relations.entries[0..relations.count], 0..) |*entry, index| {
        if (!std.mem.eql(u8, entry.manager_name.slice(), attribute_name)) continue;
        if (count >= argument_count_max) break;

        out[count] = @intCast(index);
        count += 1;
    }

    assert(count <= argument_count_max);

    return count;
}

fn pick_ambiguous_relation(
    environment: *Env,
    matches: []const u32,
    receiver_hint: []const u8,
    use_offset: u32,
) ?ModelReference {
    assert(matches.len > 1);
    assert(receiver_hint.len <= environment.context.source.len);
    assert(use_offset < environment.context.source.len);

    if (receiver_hint.len > 0) {
        var hinted: ?u32 = null;
        var hint_count: u32 = 0;

        for (matches) |entry_index| {
            const target = environment.relations.entries[entry_index].target_class.slice();

            if (!receiver_matches_class(
                &.{ .class_name = target, .receiver = receiver_hint },
            )) continue;

            hinted = entry_index;
            hint_count += 1;
        }

        if (hint_count == 1) {
            return model_reference_from_relation(
                &environment.relations.entries[hinted.?],
                use_offset,
            );
        }
    }

    for (matches) |entry_index| {
        const relation = &environment.relations.entries[entry_index];
        const candidate = model_reference_from_relation(relation, use_offset);
        const entry = resolve_model_entry(environment, &candidate);

        switch (entry.status) {
            .missing_import, .non_model => return null,
            .found => if (entry.is_ordered(.default, "")) return null,
            .unimported_external => {},
        }
    }

    return model_reference_from_relation(&environment.relations.entries[matches[0]], use_offset);
}

fn model_reference_from_relation(entry: *const RelationEntry, use_offset: u32) ModelReference {
    assert(entry.model_name.length > 0);
    assert(use_offset < std.math.maxInt(u32));

    return .{
        .file_index = entry.file_index,
        .name = entry.model_name.slice(),
        .origin = entry.model_origin,
        .qualifier = entry.model_qualifier.slice(),
        .use_offset = use_offset,
    };
}

fn resolve_fallback_reverse_set(
    context: *const Context,
    relations: *const RelationTable,
    attribute_name: []const u8,
    use_offset: u32,
    is_fallback: *bool,
) ?ModelReference {
    assert(attribute_name.len > 0);
    assert(use_offset < context.source.len);

    if (attribute_name.len <= 4) return null;
    if (!std.mem.endsWith(u8, attribute_name, "_set")) return null;
    if (!std.ascii.isLower(attribute_name[0])) return null;

    const prefix = attribute_name[0 .. attribute_name.len - 4];

    for (prefix) |byte| {
        if (std.ascii.isLower(byte)) continue;
        if (std.ascii.isDigit(byte)) continue;
        if (byte == '_') continue;
        return null;
    }

    if (relations.suppressed.contains(attribute_name)) return null;

    const local = same_file_class_case_insensitive(context, prefix);
    const name = local orelse imported_symbol_case_insensitive(context, prefix) orelse
        return null;

    const origin: ModelOrigin = if (local == null) .qualified_name else .local_class;

    is_fallback.* = true;

    return .{ .name = name, .origin = origin, .qualifier = "", .use_offset = use_offset };
}

fn same_file_class_case_insensitive(context: *const Context, prefix: []const u8) ?[]const u8 {
    assert(prefix.len > 0);
    assert(context.front.language == .python);

    const count = context.front.node_count();
    var positions = context.targets().folds(prefix, .{ .first = 0, .limit = count });

    for (0..positions.remaining()) |_| {
        const class_view = context.view(positions.next() orelse break);
        const container = class_view.as_container() orelse continue;
        const name_token = container.name_token() orelse continue;
        const name = context.front_text(name_token);
        if (std.ascii.eqlIgnoreCase(name, prefix)) return name;
    }

    return null;
}

fn imported_symbol_case_insensitive(context: *const Context, prefix: []const u8) ?[]const u8 {
    assert(prefix.len > 0);
    assert(context.front.language == .python);

    const count = context.front.node_count();
    var positions = context.targets().folds(prefix, .{ .first = 0, .limit = count });

    for (0..positions.remaining()) |_| {
        const import_view = context.view(positions.next() orelse break).python;
        if (import_view.kind() != .import_from) continue;

        const import_node = import_view.as_import() orelse continue;
        var aliases = import_node.aliases();

        for (0..aliases.remaining) |_| {
            const alias = aliases.next() orelse break;
            const original_token = alias.view.token_first(.identifier) orelse continue;
            const bound_token = alias.asname_token() orelse original_token;
            const bound = context.front_text(bound_token);
            if (std.ascii.eqlIgnoreCase(bound, prefix)) return bound;
        }
    }

    return null;
}

fn receiver_matches_class(
    options: *const struct { class_name: []const u8, receiver: []const u8 },
) bool {
    assert(options.receiver.len > 0);
    assert(options.class_name.len <= name_bytes_max);

    const receiver = options.receiver;
    const class_name = options.class_name;
    if (class_name.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(receiver, class_name)) return true;
    if (receiver.len <= class_name.len) return false;

    const offset = receiver.len - class_name.len;
    return receiver[offset - 1] == '_' and std.ascii.eqlIgnoreCase(receiver[offset..], class_name);
}

fn parse_manager_head(context: *const Context, range: TokenRange) ?HeadParsed {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const tokens = context.tokens;
    if (tokens[range.start].kind != .identifier) return null;

    var segment_indices: [class_base_count_max]u32 = undefined;
    var segment_count: u32 = 0;
    var cursor = range.start;

    for (0..class_base_count_max) |_| {
        if (tokens[cursor].kind != .identifier) return null;

        segment_indices[segment_count] = cursor;
        segment_count += 1;

        if (segment_count >= 2) {
            const word = context.text(tokens[cursor]);

            if (manager_kind_of(word)) |manager| {
                const model = model_from_head_segments(
                    context,
                    segment_indices[0 .. segment_count - 1],
                ) orelse return null;

                const after = token_in(tokens, .{ .end = range.end, .start = cursor + 1 });

                return .{ .after_manager = after, .manager = manager, .model = model };
            }
        }

        const dot = token_in(tokens, .{ .end = range.end, .start = cursor + 1 }) orelse return null;
        if (!tokens[dot].is_punctuation(.dot)) return null;

        cursor = token_in(tokens, .{ .end = range.end, .start = dot + 1 }) orelse return null;
    }

    return null;
}

fn parse_named_manager_head(environment: *Env, range: TokenRange) ?HeadParsed {
    const context = environment.context;

    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const tokens = context.tokens;
    var segments: [class_base_count_max]u32 = undefined;
    var count: u32 = 0;
    var cursor = range.start;

    for (0..class_base_count_max) |_| {
        if (tokens[cursor].kind != .identifier) return null;

        const after = token_in(tokens, .{ .end = range.end, .start = cursor + 1 });

        if (count > 0) {
            if (named_manager_model(environment, segments[0..count], cursor)) |model| {
                return .{
                    .after_manager = after,
                    .manager = .named,
                    .manager_name = context.text(tokens[cursor]),
                    .model = model,
                };
            }
        }

        segments[count] = cursor;
        count += 1;

        const dot = after orelse return null;
        if (!tokens[dot].is_punctuation(.dot)) return null;

        cursor = token_in(tokens, .{ .end = range.end, .start = dot + 1 }) orelse return null;
    }

    return null;
}

fn named_manager_model(environment: *Env, segments: []const u32, name_index: u32) ?ModelReference {
    assert(segments.len > 0);
    assert(name_index > segments[segments.len - 1]);

    if (segments.len == class_base_count_max) return null;

    const name = environment.context.text(environment.context.tokens[name_index]);
    if (!std.ascii.isLower(name[0])) return null;

    const model = model_from_head_segments(environment.context, segments) orelse return null;
    const entry = resolve_model_entry(environment, &model);
    if (entry.status != .found) return null;

    const held = entry.managers.find(name) orelse return null;
    if (!held.is_manager) return null;
    return model;
}

fn model_from_head_segments(context: *const Context, segments: []const u32) ?ModelReference {
    assert(segments.len > 0);
    assert(segments.len < class_base_count_max);

    const tokens = context.tokens;
    const word_first = context.text(tokens[segments[0]]);
    const use_offset = tokens[segments[0]].offset;
    const is_self_cls = (segments.len == 1 and std.mem.eql(u8, word_first, "cls")) or
        (segments.len == 2 and std.mem.eql(u8, word_first, "self") and
            std.mem.eql(u8, context.text(tokens[segments[1]]), "__class__"));

    if (is_self_cls) {
        const enclosing = enclosing_class_name(context, use_offset) orelse return null;

        return .{
            .name = enclosing,
            .origin = .local_class,
            .qualifier = "",
            .use_offset = use_offset,
        };
    }

    const model_name = context.text(tokens[segments[segments.len - 1]]);
    if (model_name.len == 0) return null;
    if (!std.ascii.isUpper(model_name[0])) return null;

    const qualifier: []const u8 = if (segments.len == 1)
        ""
    else
        context.source[tokens[segments[0]].offset..tokens[segments[segments.len - 2]].end()];

    return .{
        .name = model_name,
        .origin = .qualified_name,
        .qualifier = qualifier,
        .use_offset = use_offset,
    };
}

fn enclosing_class_name(context: *const Context, offset: u32) ?[]const u8 {
    assert(offset < context.source.len);
    assert(context.front.language == .python);

    var next = context.front.enclosing(.@"struct", offset);

    for (0..context.front.node_count()) |_| {
        const class_view = next orelse return null;

        next = class_view.ancestor_of(.@"struct");

        const container = class_view.as_container() orelse continue;
        const name_token = container.name_token() orelse continue;
        const name = context.front_text(name_token);
        if (!std.mem.eql(u8, name, "Meta")) return name;
    }

    return null;
}

fn local_chain_states(environment: *Env, range: TokenRange) FlowState {
    assert(range.start < range.end);
    assert(range.end <= environment.context.tokens.len);

    const tokens = environment.context.tokens;
    if (tokens[range.start].kind != .identifier) return .empty;

    const flow = local_variable_states(environment, range.start);
    if (flow.count == 0) return .empty;

    const after = token_in(tokens, .{ .end = range.end, .start = range.start + 1 }) orelse
        return flow;

    return apply_suffix_to_flow(environment.context, &flow, .{ .end = range.end, .start = after });
}

fn local_variable_states(environment: *Env, use_index: u32) FlowState {
    const context = environment.context;

    assert(use_index < context.tokens.len);
    assert(context.tokens[use_index].kind == .identifier);

    var cursor_index = use_index;
    var suffixes: [alias_depth_max]TokenRange = undefined;
    var suffix_count: u32 = 0;
    var visited: [alias_depth_max][]const u8 = undefined;
    var visited_count: u32 = 0;

    for (0..alias_depth_max) |_| {
        const name = context.text(context.tokens[cursor_index]);
        if (name_listed(visited[0..visited_count], name)) return .empty;

        visited[visited_count] = name;
        visited_count += 1;

        const flow = single_variable_states(environment, cursor_index);

        if (flow.count > 0) {
            return apply_pending_suffixes(context, &flow, suffixes[0..suffix_count]);
        }

        const alias_range = flow.alias orelse return flow;

        if (token_in(
            context.tokens,
            .{ .end = alias_range.end, .start = alias_range.start + 1 },
        )) |after| {
            if (suffix_count >= alias_depth_max) return .empty;

            suffixes[suffix_count] = .{ .end = alias_range.end, .start = after };
            suffix_count += 1;
        }

        cursor_index = alias_range.start;
    }

    return .empty;
}

fn name_listed(names: []const []const u8, target: []const u8) bool {
    assert(names.len <= alias_depth_max);
    assert(target.len > 0);

    for (names) |held| {
        if (std.mem.eql(u8, held, target)) return true;
    }

    return false;
}

fn reaching_sites(context: *const Context, span: Span, out: *[reaching_site_max]u32) ReachingSites {
    assert(context.front.language == .python);
    assert(span.end() <= context.source.len);

    const none: ReachingSites = .{ .is_deferred = false, .sites = &.{} };

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return none,
    };

    const flow = if (context.front.tables.python.flow) |*held| held else return none;
    const reference = semantic.reference_bound_named(span) orelse return none;

    return .{
        .is_deferred = flow.is_deferred(semantic, reference),
        .sites = flow.sites_reaching(semantic, reference, out),
    };
}

fn site_is_owned(context: *const Context, site: u32) bool {
    assert(site < std.math.maxInt(u32));
    assert(context.front.language == .python);

    const flow = &context.front.tables.python.flow.?;

    assert(site < flow.sites.count());

    const held = flow.sites.get(site);

    assert(held.variable < flow.variables.count());

    return held.activation == flow.variables.get(held.variable).activation;
}

fn site_precedes(context: *const Context, bounds: struct { offset: u32, site: u32 }) bool {
    assert(bounds.site < std.math.maxInt(u32));
    assert(context.front.language == .python);
    assert(bounds.offset <= context.source.len);

    const flow = &context.front.tables.python.flow.?;
    const held = flow.sites.get(bounds.site);
    if (!site_is_owned(context, bounds.site)) return false;
    return context.view(held.node).span().offset < bounds.offset;
}

fn machine_run_site(
    machine: *FlowMachine,
    environment: *Env,
    request: *const SiteRequest,
    site: u32,
) void {
    assert(site < std.math.maxInt(u32));
    assert(request.name.len > 0);
    assert(request.root.index() < request.root.node_count());

    const context = environment.context;
    const flow = &context.front.tables.python.flow.?;
    const held = flow.sites.get(site);

    machine.current = .empty;
    machine.current.has_non_queryset = true;

    const statement = site_statement(context.view(held.node).python) orelse return;

    const root = if (site_is_owned(context, site))
        request.root
    else
        context.view(held.activation).python.child_first_of(.block) orelse return;

    machine.run_scope(environment, root, statement.span().offset, request.name);

    const value = declaration_value_for_name(context, statement, request.name) orelse {
        machine.current = .empty;
        machine.current.has_non_queryset = true;

        return;
    };

    apply_value_to_flow(environment, value, request.name, &machine.current);
}

fn site_statement(node: PythonView) ?PythonView {
    assert(node.index() < node.node_count());

    if (node.kind() != .name_node) return null;

    var current = node;

    for (0..paren_depth_max) |_| {
        current = current.parent() orelse return null;

        switch (current.kind()) {
            .ann_assign, .assign, .named_expr => return current,
            .list, .parenthesized, .starred, .tuple => {},
            else => return null,
        }
    }

    return null;
}

fn single_variable_states(environment: *Env, use_index: u32) FlowState {
    const context = environment.context;

    assert(use_index < context.tokens.len);
    assert(context.tokens[use_index].kind == .identifier);

    const token = context.tokens[use_index];
    const name = context.text(token);
    const resolved = resolve_variable_scope(context, use_index) orelse return .empty;
    var machine: FlowMachine = undefined;
    var buffer: [reaching_site_max]u32 = undefined;
    const reaching = reaching_sites(context, token.span(), &buffer);

    const request: SiteRequest = .{
        .name = name,
        .read_offset = token.offset,
        .root = resolved.root,
    };

    const is_merged = reaching.is_deferred and reaching.sites.len > 0;

    if (is_merged) {
        var merged = machine.run_deferred(environment, &request);

        for (reaching.sites) |site| {
            if (site_is_owned(context, site)) continue;

            machine_run_site(&machine, environment, &request, site);
            merged.merge_from(&machine.current);
        }

        return merged;
    }

    machine.run_scope(environment, resolved.root, token.offset, name);

    const needs_full_scope = resolved.enclosing and machine.current.count == 0 and
        !machine.current.has_non_queryset;

    if (needs_full_scope) {
        machine.run_scope(environment, resolved.root, resolved.root.span().end(), name);
    }

    var merged = machine.current;

    for (reaching.sites) |site| {
        if (site_precedes(context, .{ .offset = token.offset, .site = site })) continue;

        machine_run_site(&machine, environment, &request, site);
        merged.merge_from(&machine.current);
    }

    return merged;
}

fn apply_pending_suffixes(
    context: *const Context,
    flow: *const FlowState,
    suffixes: []const TokenRange,
) FlowState {
    assert(flow.count <= reaching_state_max);
    assert(suffixes.len <= alias_depth_max);

    var current = flow.*;
    var index = suffixes.len;

    for (0..suffixes.len) |_| {
        index -= 1;
        current = apply_suffix_to_flow(context, &current, suffixes[index]);
        if (current.count == 0) return current;
    }

    return current;
}

fn resolve_variable_scope(context: *const Context, use_index: u32) ?ScopeResolved {
    assert(use_index < context.tokens.len);
    assert(context.tokens[use_index].kind == .identifier);

    const token = context.tokens[use_index];
    const bindings = context.front.bindings();
    const reference_index = bindings.reference_bound_named(token.span()) orelse return null;
    const reference = bindings.reference_at(reference_index);

    const binding_index = switch (reference.resolution) {
        .bound => |index| index,
        .builtin, .external, .maybe, .unresolved => return null,
    };

    const binding = bindings.at(binding_index);

    switch (binding.class) {
        .function, .import, .method, .type => return null,
        .constant, .field, .local, .other, .parameter, .variant => {},
    }

    const scope = bindings.scope_at(binding.scope);
    const scope_view = context.view(scope.node).python;
    const root = switch (scope_view.kind()) {
        .module => scope_view,
        .async_function_def, .class_def, .function_def => scope_view.child_first_of(.block),
        else => null,
    } orelse return null;

    return .{ .enclosing = binding.scope != reference.scope, .root = root };
}

fn apply_variable_extension(
    context: *const Context,
    range: TokenRange,
    receiver: []const u8,
    state: *ChainState,
) bool {
    assert(range.start < range.end);
    assert(receiver.len > 0);

    var suffixes: [paren_depth_max]TokenRange = undefined;
    var suffix_count: u32 = 0;
    const base = unwrap_leading_groups(context, range, &suffixes, &suffix_count);
    const tokens = context.tokens;

    if (tokens[base.start].kind != .identifier) return false;
    if (!std.mem.eql(u8, context.text(tokens[base.start]), receiver)) return false;

    var updated = state.*;
    var method_total: u32 = 0;

    if (token_in(tokens, .{ .end = base.end, .start = base.start + 1 })) |after_name| {
        const count = walk_chain_methods(
            context,
            .{ .end = base.end, .start = after_name },
            &updated,
        ) orelse return false;

        method_total += count;
    }

    var step = suffix_count;

    for (0..suffix_count) |_| {
        step -= 1;

        const count = walk_chain_methods(context, suffixes[step], &updated) orelse return false;

        method_total += count;
    }

    if (method_total == 0) return false;

    state.* = updated;

    return true;
}

fn walk_chain_methods(context: *const Context, range: TokenRange, state: *ChainState) ?u32 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    const tokens = context.tokens;
    var cursor = range.start;
    var method_count: u32 = 0;

    for (0..chain_depth_max) |_| {
        const dot = token_in(tokens, .{ .end = range.end, .start = cursor }) orelse break;
        if (!tokens[dot].is_punctuation(.dot)) return null;

        const name_index = token_in(tokens, .{ .end = range.end, .start = dot + 1 }) orelse
            return null;
        if (tokens[name_index].kind != .identifier) return null;

        const method = context.text(tokens[name_index]);
        const open = token_in(tokens, .{ .end = range.end, .start = name_index + 1 }) orelse
            return null;
        if (!tokens[open].is_punctuation(.paren_open)) return null;

        const close = context.pairs.partner_of(open) orelse return null;
        if (close >= range.end) return null;

        if (!apply_chain_method(
            context,
            method,
            .{ .close = close, .open = open },
            state,
        )) return null;

        method_count += 1;
        cursor = close + 1;
    }

    if (token_in(tokens, .{ .end = range.end, .start = cursor }) != null) return null;

    assert(method_count <= chain_depth_max);

    return method_count;
}

fn apply_chain_method(
    context: *const Context,
    method: []const u8,
    pair: TokenPair,
    state: *ChainState,
) bool {
    assert(pair.open < pair.close);
    assert(method.len > 0);

    const annotate_methods = [_][]const u8{ "alias", "annotate" };
    const set_op_methods = [_][]const u8{ "difference", "intersection" };

    if (std.mem.eql(u8, method, "union")) {
        state.trivial = false;
        state.filter_field_count = 0;

        return true;
    }

    if (std.mem.eql(u8, method, "order_by")) {
        const arguments: TokenRange = .{ .end = pair.close, .start = pair.open + 1 };
        const has_argument = token_in(context.tokens, arguments) != null;

        state.order_state = if (has_argument) .ordered else .cleared;
    } else if (std.mem.eql(u8, method, "none")) {
        state.trivial = true;
    } else if (std.mem.eql(u8, method, "filter")) {
        inspect_filter_keywords(context, pair, state);
    } else {
        if (std.mem.eql(u8, method, "extra")) {
            if (extra_call_orders(context, pair)) state.order_state = .ordered;
        } else if (scan.word_in(&annotate_methods, method)) {
            if (state.order_state == .default) {
                if (call_has_aggregate(context, pair)) state.order_state = .cleared;
            }
        } else if (scan.word_in(&unordered_methods, method)) {
            if (scan.word_in(&set_op_methods, method)) return true;
        } else {
            return false;
        }
    }

    state.has_orm_method = true;

    return true;
}

fn extra_call_orders(context: *const Context, pair: TokenPair) bool {
    assert(pair.open < pair.close);
    assert(pair.close < context.tokens.len);

    var arguments: [argument_count_max]TokenRange = undefined;

    for (
        arguments[0..collect_call_arguments(context, pair, &arguments)],
        0..,
    ) |range, argument_index| {
        if (keyword_argument_value(context, range)) |keyword| {
            if (std.mem.eql(u8, keyword.name, "order_by")) {
                return !is_empty_ordering_value(token_range_source(context, keyword.value));
            }
        } else if (argument_index == 4) {
            return !is_empty_ordering_value(token_range_source(context, range));
        } else {}
    }

    return false;
}

fn token_range_source(context: *const Context, range: TokenRange) []const u8 {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const start_byte = context.tokens[range.start].offset;
    const end_byte = context.tokens[range.end - 1].end();

    assert(start_byte <= end_byte);

    return scan.trim_ascii(context.source[start_byte..end_byte]);
}

fn call_has_aggregate(context: *const Context, pair: TokenPair) bool {
    assert(pair.open < pair.close);
    assert(pair.close < context.tokens.len);

    const tokens = context.tokens;
    var skip_until: u32 = 0;

    for (pair.open + 1..pair.close) |position| {
        const index: u32 = @intCast(position);
        if (index < skip_until) continue;
        if (tokens[index].kind != .identifier) continue;

        const open = token_in(tokens, .{ .end = pair.close, .start = index + 1 }) orelse continue;
        if (!tokens[open].is_punctuation(.paren_open)) continue;

        const word = context.text(tokens[index]);

        if (scan.word_in(&annotate_skip_wrappers, word)) {
            if (context.pairs.partner_of(open)) |wrapper_close| skip_until = wrapper_close + 1;

            continue;
        }

        if (scan.word_in(&django_aggregate_names, word)) return true;
    }

    return false;
}

fn inspect_filter_keywords(context: *const Context, pair: TokenPair, state: *ChainState) void {
    assert(pair.open < pair.close);
    assert(pair.close < context.tokens.len);

    var arguments: [argument_count_max]TokenRange = undefined;

    for (arguments[0..collect_call_arguments(context, pair, &arguments)]) |range| {
        if (keyword_argument_value(context, range)) |keyword| {
            record_filter_keyword(keyword.name, state);
        } else {
            inspect_filter_q_expression(context, range, state);
        }
    }
}

fn inspect_filter_q_expression(
    context: *const Context,
    range_in: TokenRange,
    state: *ChainState,
) void {
    assert(range_in.start < range_in.end);
    assert(range_in.end <= context.tokens.len);

    const tokens = context.tokens;
    var stack: [argument_count_max]TokenRange = undefined;
    var count: u32 = 1;

    stack[0] = range_in;

    for (0..chain_depth_max) |_| {
        if (count == 0) break;

        count -= 1;

        const range = unwrap_parens(context, stack[count]);
        const head_kind = tokens[range.start].exact_kind(PythonKind);
        if (head_kind == .tilde) continue;
        if (head_kind == .not_keyword) continue;

        if (find_top_level_operator(context, range, .bar) != null) continue;

        if (split_top_level_binary(context, range, .ampersand)) |split| {
            if (count + 2 <= argument_count_max) {
                stack[count] = split.left;
                stack[count + 1] = split.right;
                count += 2;
            }

            continue;
        }

        const q_pair = q_call_pair(context, range) orelse continue;

        inspect_q_call_arguments(context, q_pair, state, &stack, &count);
    }
}

fn find_top_level_operator(context: *const Context, range: TokenRange, target: PythonKind) ?u32 {
    assert(range.start <= range.end);
    assert(range.end <= context.tokens.len);

    var depth: u32 = 0;

    for (range.start..range.end) |position| {
        const index: u32 = @intCast(position);
        const token = context.tokens[index];

        if (token.opens_a_group_or_block()) {
            depth += 1;

            continue;
        }

        if (token.closes_a_group_or_block()) {
            depth -|= 1;

            continue;
        }

        if (depth > 0) continue;

        if (token.exact_kind(PythonKind) == target) {
            assert(index >= range.start);
            assert(index < range.end);

            return index;
        }
    }

    return null;
}

fn q_call_pair(context: *const Context, range: TokenRange) ?TokenPair {
    assert(range.start < range.end);
    assert(range.end <= context.tokens.len);

    const tokens = context.tokens;
    var cursor = range.start;
    var leaf: []const u8 = "";

    for (0..class_base_count_max) |_| {
        if (tokens[cursor].kind != .identifier) return null;

        leaf = context.text(tokens[cursor]);

        const next = token_in(tokens, .{ .end = range.end, .start = cursor + 1 }) orelse
            return null;

        if (tokens[next].is_punctuation(.paren_open)) {
            if (!std.mem.eql(u8, leaf, "Q")) return null;

            const close = context.pairs.partner_of(next) orelse return null;
            if (close + 1 != range.end) return null;

            return .{ .close = close, .open = next };
        }

        if (!tokens[next].is_punctuation(.dot)) return null;

        cursor = token_in(tokens, .{ .end = range.end, .start = next + 1 }) orelse return null;
    }

    return null;
}

fn inspect_q_call_arguments(
    context: *const Context,
    pair: TokenPair,
    state: *ChainState,
    stack: *[argument_count_max]TokenRange,
    count: *u32,
) void {
    assert(pair.open < pair.close);
    assert(count.* <= argument_count_max);

    var ranges: [argument_count_max]TokenRange = undefined;
    const range_count = collect_call_arguments(context, pair, &ranges);

    for (ranges[0..range_count]) |range| {
        const keyword = keyword_argument_value(context, range) orelse continue;
        const text = token_range_source(context, keyword.value);

        if (std.mem.eql(u8, keyword.name, "_negated")) {
            if (!is_empty_paginate_value(text)) return;
        } else if (std.mem.eql(u8, keyword.name, "_connector")) {
            const is_and = std.mem.endsWith(u8, text, "AND") or
                std.mem.eql(u8, text, "\"AND\"") or
                std.mem.eql(u8, text, "'AND'");
            if (!is_and) return;
        } else {}
    }

    for (ranges[0..range_count]) |range| {
        if (keyword_argument_value(context, range)) |keyword| {
            if (std.mem.eql(u8, keyword.name, "_negated")) continue;
            if (std.mem.eql(u8, keyword.name, "_connector")) continue;

            record_filter_keyword(keyword.name, state);
        } else if (count.* < argument_count_max) {
            stack[count.*] = range;
            count.* += 1;
        } else {}
    }
}

fn record_filter_keyword(keyword_name: []const u8, state: *ChainState) void {
    assert(keyword_name.len > 0);
    assert(state.filter_field_count <= filter_field_count_max);

    const pk_names = [_][]const u8{ "id", "pk" };
    const suffix = "__exact";
    var field = keyword_name;

    if (keyword_name.len > suffix.len) {
        if (std.mem.endsWith(u8, keyword_name, suffix)) {
            field = keyword_name[0 .. keyword_name.len - suffix.len];
        }
    }

    if (scan.word_in(&pk_names, field)) {
        state.trivial = true;

        return;
    }

    if (std.mem.find(u8, field, "__") == null) {
        state.record_filter_field(field);

        return;
    }

    const is_relative_pk = std.mem.endsWith(u8, field, "__pk") or
        std.mem.endsWith(u8, field, "__id");

    if (!is_relative_pk) return;
    if (field.len <= 4) return;

    const prefix = field[0 .. field.len - 4];
    if (std.mem.find(u8, prefix, "__") == null) state.record_filter_field(prefix);
}

fn any_chain_reports(environment: *Env, states: *const FlowState) bool {
    assert(environment.context.front.language == .python);
    assert(states.count <= reaching_state_max);

    for (states.states[0..states.count]) |*chain| {
        if (chain_reports(environment, chain)) return true;
    }

    return false;
}

fn chain_reports(environment: *Env, chain: *const ChainState) bool {
    assert(environment.context.front.language == .python);
    assert(chain.filter_field_count <= filter_field_count_max);

    if (chain.fallback_set) {
        if (!chain.has_orm_method) return false;
    }
    if (chain.order_state == .ordered) return false;
    if (chain.trivial) return false;

    var overflow_fields: UniqueFieldList = .empty;
    var cached_slot: ?u32 = null;

    const entry = resolve_model_with_fields(
        environment,
        &chain.model,
        &cached_slot,
        &overflow_fields,
    );

    if (entry.status == .non_model) return false;

    if (entry.status == .found) {
        for (chain.filter_fields[0..chain.filter_field_count]) |field| {
            const matched = if (cached_slot) |slot|
                environment.cache.has_unique_field(&environment.cache.entries[slot], field)
            else
                overflow_fields.contains(field);

            if (matched) return false;
        }
    }

    if (chain.order_state == .cleared) return true;

    return switch (entry.status) {
        .missing_import, .non_model => false,
        .unimported_external => true,
        .found => !entry.is_ordered(chain.manager, chain.manager_name),
    };
}

fn resolve_model_entry(environment: *Env, model: *const ModelReference) ModelEntry {
    assert(model.name.len > 0);
    assert(environment.cache.entry_count <= model_cache_max);

    var overflow_fields: UniqueFieldList = .empty;
    var cached_slot: ?u32 = null;

    return resolve_model_with_fields(environment, model, &cached_slot, &overflow_fields);
}

fn resolve_model_with_fields(
    environment: *Env,
    model: *const ModelReference,
    cached_slot: *?u32,
    overflow_fields: *UniqueFieldList,
) ModelEntry {
    assert(model.name.len > 0);
    assert(overflow_fields.count == 0);

    const key = model_cache_key(model);
    const local_lookup = find_local_import_match(environment.context, model);

    if (key.length > 0) {
        if (environment.cache.find(key.slice(), local_lookup.scope_offset)) |slot| {
            cached_slot.* = slot;

            return environment.cache.entries[slot];
        }
    }

    var unique_fields: UniqueFieldList = .empty;
    const computed = compute_model_entry(
        environment.context,
        environment.relations,
        model,
        &local_lookup,
        &unique_fields,
    );

    if (key.length > 0) {
        if (environment.cache.record(&computed, &unique_fields)) |slot| {
            cached_slot.* = slot;

            return environment.cache.entries[slot];
        }
    }

    overflow_fields.* = unique_fields;

    return computed;
}

fn model_cache_key(model: *const ModelReference) NameText {
    assert(model.name.len > 0);
    assert(model.qualifier.len <= std.math.maxInt(u32));

    if (model.origin != .qualified_name) return NameText.from(model.name) orelse .empty;
    if (model.qualifier.len == 0) return NameText.from(model.name) orelse .empty;
    return NameText.joined(&.{ .head = model.qualifier, .tail = model.name }) orelse .empty;
}

fn compute_model_entry(
    context: *const Context,
    relations: *const RelationTable,
    model: *const ModelReference,
    local_lookup: *const LocalImportLookup,
    unique_fields: *UniqueFieldList,
) ModelEntry {
    assert(model.name.len > 0);
    assert(unique_fields.count == 0);

    const key = model_cache_key(model);

    var entry: ModelEntry = .{
        .base_manager_order = .default,
        .default_manager_order = .default,
        .field_count = 0,
        .field_start = 0,
        .key = key,
        .managers = .empty,
        .meta_ordered = false,
        .objects_order = .default,
        .scope_offset = local_lookup.scope_offset,
        .status = .unimported_external,
    };

    const located = locate_model_class(
        context,
        relations,
        model,
        local_lookup,
        &entry.status,
    ) orelse {
        if (entry.status == .unimported_external) {
            if (ModuleText.of(context).imports_non_django_orm_only()) entry.status = .non_model;
        }

        return entry;
    };

    entry.status = .found;
    evaluate_located_model(context, &located, &entry, unique_fields);

    return entry;
}

fn locate_model_class(
    context: *const Context,
    relations: *const RelationTable,
    model: *const ModelReference,
    local_lookup: *const LocalImportLookup,
    status: *ModelStatus,
) ?ClassLocated {
    assert(model.name.len > 0);
    assert(context.front.language == .python);

    const local_path = decoded_context_path(context);

    if (model.origin == .discovered_file) {
        return locate_discovered_model_class(context, relations, model, status);
    }

    if (model.origin == .local_class) {
        const facts = ModuleText.of(context).class_facts(model.name);
        if (!facts.found) return null;

        return .{ .facts = facts, .file_path = local_path, .local_file = true };
    }

    if (local_lookup.scope_offset == 0) {
        if (model.qualifier.len == 0) {
            const local_facts = ModuleText.of(context).class_facts(model.name);

            if (local_facts.found) {
                return .{ .facts = local_facts, .file_path = local_path, .local_file = true };
            }
        }
    }

    if (local_lookup.matches.count == 0) {
        status.* = .unimported_external;

        return null;
    }

    const imports = context.imports orelse {
        status.* = .missing_import;

        return null;
    };

    if (local_path.length == 0) {
        status.* = .missing_import;

        return null;
    }

    const located = locate_class_via_imports(imports, &local_path, &local_lookup.matches);

    if (located == null) status.* = .missing_import;

    return located;
}

fn locate_discovered_model_class(
    context: *const Context,
    relations: *const RelationTable,
    model: *const ModelReference,
    status: *ModelStatus,
) ?ClassLocated {
    assert(model.origin == .discovered_file);
    assert(model.file_index < relations.file_count);

    const imports = context.imports orelse {
        status.* = .missing_import;

        return null;
    };

    const file_path = relations.files[model.file_index];
    const body = read_python_file(imports, file_path.slice()) orelse {
        status.* = .missing_import;

        return null;
    };

    const facts = scan_class_facts(&.{ .source = body, .target_name = model.name });
    if (!facts.found) return null;

    return .{ .facts = facts, .file_path = file_path, .local_file = false };
}

fn evaluate_located_model(
    context: *const Context,
    located: *const ClassLocated,
    entry: *ModelEntry,
    unique_fields: *UniqueFieldList,
) void {
    assert(located.facts.found);
    assert(entry.status == .found);

    for (located.facts.unique_fields.names[0..located.facts.unique_fields.count]) |*field| {
        unique_fields.add(field.slice());
    }

    var managers: ManagerCollection = .empty;

    collect_managers_from_facts(&managers, &located.facts, &located.file_path, located.local_file);

    var default_manager = located.facts.default_manager_name;
    var base_manager = located.facts.base_manager_name;

    if (located.facts.meta_ordering == .declared) entry.meta_ordered = true;

    var is_django_model = false;

    if (text_of_file(context, &located.file_path, located.local_file)) |module| {
        is_django_model = class_source_marks_django_model(&module, &located.facts);
    }

    walk_model_inheritance(
        context,
        located,
        .{ .is_django_model = &is_django_model, .meta_ordered = &entry.meta_ordered },
        unique_fields,
        &managers,
        .{ .base = &base_manager, .default = &default_manager },
    );

    if (!is_django_model) {
        entry.status = .non_model;

        return;
    }

    evaluate_model_managers(
        context,
        &managers,
        .{ .base_manager_name = &base_manager, .default_manager_name = &default_manager },
        entry,
    );
}

fn collect_managers_from_facts(
    collection: *ManagerCollection,
    facts: *const ClassFacts,
    file_path: *const PathText,
    local_file: bool,
) void {
    assert(facts.manager_count <= manager_count_max);
    assert(collection.count <= manager_count_max);
    assert(file_path.length <= path_bytes_max);

    for (facts.managers[0..facts.manager_count]) |binding| {
        collection.add(&.{
            .attribute = binding.attribute,
            .class_reference = binding.class_reference,
            .file_path = file_path.*,
            .local_file = local_file,
        });
    }
}

fn walk_model_inheritance(
    context: *const Context,
    located: *const ClassLocated,
    options: struct { is_django_model: *bool, meta_ordered: *bool },
    unique_fields: *UniqueFieldList,
    managers: *ManagerCollection,
    manager_names: ManagerNames,
) void {
    assert(located.facts.found);
    assert(unique_fields.count <= unique_field_count_max);

    const can_inherit_meta = located.facts.meta_ordering == .absent;
    var queue: [inherit_work_max]InheritItem = undefined;
    var head: u32 = 0;
    var tail: u32 = 0;

    enqueue_model_parents(&queue, &tail, located, 0, can_inherit_meta);

    for (0..inherit_work_max) |_| {
        if (head == tail) break;

        const item = queue[head];
        head += 1;

        const parent = resolve_class_reference(
            context,
            &item.file_path,
            item.class_reference.slice(),
            .{ .local_file = item.local_file, .strip_meta = item.mode == .meta_base },
        ) orelse {
            if (item.mode != .meta_base) {
                if (!options.is_django_model.*) {
                    check_unresolved_base_model(context, &item, options.is_django_model);
                }
            }

            continue;
        };

        if (item.mode != .meta_base) {
            inherit_parent_fields_and_managers(
                context,
                &located.facts,
                &parent,
                options.is_django_model,
                unique_fields,
                managers,
                manager_names,
            );
        }

        const ordering_here = inherited_ordering(&parent.facts, item.mode);

        if (can_inherit_meta) {
            if (ordering_here == .declared) options.meta_ordered.* = true;
        }

        if (item.depth + 1 < inherit_depth_max) {
            const meta_next = can_inherit_meta and !options.meta_ordered.* and
                ordering_here == .absent;

            enqueue_model_parents(&queue, &tail, &parent, item.depth + 1, meta_next);
        }
    }
}

fn inherited_ordering(facts: *const ClassFacts, mode: InheritMode) MetaOrdering {
    assert(facts.found);

    return switch (mode) {
        .any_base => facts.meta_ordering,
        .concrete_base_only => if (facts.meta_abstract) .absent else facts.meta_ordering,
        .meta_base => if (facts.meta_ordering == .absent)
            facts.direct_ordering
        else
            facts.meta_ordering,
    };
}

fn check_unresolved_base_model(
    context: *const Context,
    item: *const InheritItem,
    is_django_model: *bool,
) void {
    assert(item.class_reference.length > 0);
    assert(!is_django_model.*);

    const module = text_of_file(context, &item.file_path, item.local_file) orelse return;
    if (base_imported_from_models_module(&module, item.class_reference.slice())) {
        is_django_model.* = true;
    }
}

fn class_source_marks_django_model(module: *const ModuleText, facts: *const ClassFacts) bool {
    assert(module.source.len <= std.math.maxInt(u32));
    assert(facts.found);
    assert(facts.base_count <= class_base_count_max);

    for (facts.bases[0..facts.base_count]) |base| {
        if (classify_base_name(module, base.slice()) == .django_model) return true;
    }

    return facts.has_django_field and !module.imports_non_django_orm_only();
}

fn base_import_module(module: *const ModuleText, base: []const u8) ?NameText {
    assert(base.len > 0);
    assert(module.source.len <= std.math.maxInt(u32));

    const dot = std.mem.findScalarLast(u8, base, '.');
    const qualifier = if (dot) |position| base[0..position] else "";
    const leaf = if (dot) |position| base[position + 1 ..] else base;
    if (leaf.len == 0) return null;

    const matches = module.import_matches(&.{ .qualifier = qualifier, .symbol = leaf });
    if (matches.count == 0) return null;
    if (matches.targets[0].level != 0) return null;
    return matches.targets[0].module;
}

fn classify_base_name(text: *const ModuleText, base: []const u8) BaseOrigin {
    assert(base.len > 0);
    assert(text.source.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, base, "object")) return .non_django;

    const leaf = leaf_segment(base);
    if (leaf.len == 0) return .unknown;

    if (base_import_module(text, base)) |module_name| {
        const module = module_name.slice();
        const root = if (module.len > 0) dotted_head(module) else "";

        if (root.len > 0) {
            if (scan.word_in(&non_django_root_modules, root)) return .non_django;
        }

        if (std.mem.eql(u8, root, "django")) return .django_model;
    }

    if (std.mem.eql(u8, leaf, "Model")) return .django_model;

    if (std.mem.endsWith(u8, leaf, "Model")) {
        if (!std.mem.eql(u8, leaf, "BaseModel")) return .django_model;
    }

    if (scan.word_in(&django_model_bases, leaf)) return .django_model;
    return .unknown;
}

fn base_imported_from_models_module(text: *const ModuleText, base: []const u8) bool {
    assert(base.len > 0);
    assert(text.source.len <= std.math.maxInt(u32));

    const module_name = base_import_module(text, base) orelse return false;
    const module = module_name.slice();
    if (module.len == 0) return false;

    const root = dotted_head(module);
    if (scan.word_in(&non_django_root_modules, root)) return false;
    if (std.mem.eql(u8, root, "django")) return true;
    return std.mem.eql(u8, module, "models") or std.mem.endsWith(u8, module, ".models") or
        std.mem.find(u8, module, ".models.") != null;
}

fn source_imports_non_django_orm_only(source: []const u8) bool {
    assert(source.len <= std.math.maxInt(u32));

    var lines = PyLines.init(source);
    var has_django = false;
    var has_other_orm = false;

    for (0..source.len + 1) |_| {
        const line = lines.next() orelse break;
        if (line.indent > 0) continue;

        var lexer = PyLexer.init(source, .{ .end = line.end, .start = line.start });
        const first = lexer.next();
        if (first.kind != .identifier) continue;

        const keyword = first.text(source);
        const import_words = [_][]const u8{ "from", "import" };

        if (scan.word_in(&import_words, keyword)) {
            const module_token = lexer.next();

            if (module_token.kind == .identifier) {
                classify_import_module(module_token.text(source), .{
                    .has_django = &has_django,
                    .has_other_orm = &has_other_orm,
                });
            }
        }
    }

    assert(lines.offset <= source.len);

    return has_other_orm and !has_django;
}

fn classify_import_module(
    module: []const u8,
    options: struct { has_django: *bool, has_other_orm: *bool },
) void {
    assert(module.len <= name_bytes_max);
    assert(@intFromPtr(options.has_django) != @intFromPtr(options.has_other_orm));

    if (module.len == 0) return;

    const root = dotted_head(module);

    if (std.mem.eql(u8, root, "django")) {
        options.has_django.* = true;

        return;
    }

    if (std.mem.eql(u8, module, "models")) {
        options.has_django.* = true;

        return;
    }

    if (std.mem.endsWith(u8, module, ".models")) {
        options.has_django.* = true;

        return;
    }

    if (scan.word_in(&non_django_orm_modules, root)) options.has_other_orm.* = true;
}

fn inherit_parent_fields_and_managers(
    context: *const Context,
    child: *const ClassFacts,
    parent: *const ClassLocated,
    is_django_model: *bool,
    unique_fields: *UniqueFieldList,
    managers: *ManagerCollection,
    manager_names: ManagerNames,
) void {
    assert(parent.facts.found);
    assert(unique_fields.count <= unique_field_count_max);

    for (parent.facts.unique_fields.names[0..parent.facts.unique_fields.count]) |*field| {
        unique_fields.add(field.slice());
    }

    collect_managers_from_facts(managers, &parent.facts, &parent.file_path, parent.local_file);

    if (manager_names.default.length == 0) {
        const inherits_meta = parent.facts.meta_abstract and
            (!child.has_meta or child.meta_base_count > 0);

        const inherits_default = inherits_meta or child.manager_count == 0;

        if (inherits_default) {
            manager_names.default.* = parent.facts.default_manager_name;
        }
    }

    if (manager_names.base.length == 0) manager_names.base.* = parent.facts.base_manager_name;

    if (!is_django_model.*) {
        if (text_of_file(context, &parent.file_path, parent.local_file)) |module| {
            if (class_source_marks_django_model(&module, &parent.facts)) is_django_model.* = true;
        }
    }
}

fn enqueue_model_parents(
    queue: *[inherit_work_max]InheritItem,
    tail: *u32,
    located: *const ClassLocated,
    depth: u32,
    check_meta_bases: bool,
) void {
    assert(tail.* <= inherit_work_max);
    assert(depth <= inherit_depth_max);

    if (check_meta_bases) {
        if (located.facts.has_meta) {
            for (located.facts.meta_bases[0..located.facts.meta_base_count]) |meta_base| {
                if (tail.* == inherit_work_max) break;

                queue[tail.*] = .{
                    .class_reference = meta_base,
                    .depth = depth,
                    .file_path = located.file_path,
                    .local_file = located.local_file,
                    .mode = .meta_base,
                };
                tail.* += 1;
            }
        }
    }

    const base_mode: InheritMode = if (located.facts.has_meta) .concrete_base_only else .any_base;

    for (located.facts.bases[0..located.facts.base_count]) |base| {
        if (tail.* == inherit_work_max) break;
        if (is_builtin_model_base(base.slice())) continue;

        queue[tail.*] = .{
            .class_reference = base,
            .depth = depth,
            .file_path = located.file_path,
            .local_file = located.local_file,
            .mode = base_mode,
        };
        tail.* += 1;
    }
}

fn is_builtin_model_base(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= name_bytes_max);

    const builtins = [_][]const u8{
        "Manager",
        "Model",
        "models.Manager",
        "models.Model",
        "object",
    };

    return scan.word_in(&builtins, name);
}

fn evaluate_model_managers(
    context: *const Context,
    managers: *const ManagerCollection,
    options: struct { base_manager_name: *const FieldName, default_manager_name: *const FieldName },
    entry: *ModelEntry,
) void {
    assert(managers.count <= manager_count_max);
    assert(options.default_manager_name.length <= field_name_bytes_max);
    assert(options.base_manager_name.length <= field_name_bytes_max);
    assert(entry.status == .found);

    for (managers.items[0..managers.count]) |*owned| {
        entry.managers.add(&manager_class_order(context, owned));
    }

    if (entry.managers.find("objects")) |held| entry.objects_order = held.order;

    const default_name = options.default_manager_name;

    if (default_name.length > 0) {
        if (entry.managers.find(default_name.slice())) |held| {
            entry.default_manager_order = held.order;
        }
    } else if (entry.managers.count > 0) {
        entry.default_manager_order = entry.managers.items[0].order;
    } else {}

    if (options.base_manager_name.length > 0) {
        if (entry.managers.find(options.base_manager_name.slice())) |held| {
            entry.base_manager_order = held.order;
        }
    }
}

fn names_manager_root(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= name_bytes_max);

    var segments = std.mem.splitScalar(u8, name, '.');

    for (0..name.len + 1) |_| {
        const segment = segments.next() orelse return false;
        if (scan.word_in(&manager_root_names, segment)) return true;
    }

    return false;
}

fn manager_class_order(context: *const Context, owned: *const ManagerOwned) ManagerOrder {
    assert(owned.class_reference.length > 0);
    assert(context.front.language == .python);

    var queue: [inherit_work_max]InheritItem = undefined;
    var head: u32 = 0;
    var tail: u32 = 1;
    var held: ManagerOrder = .{
        .is_manager = names_manager_root(owned.class_reference.slice()),
        .name = owned.attribute,
        .order = .default,
    };

    queue[0] = .{
        .class_reference = owned.class_reference,
        .depth = 0,
        .file_path = owned.file_path,
        .local_file = owned.local_file,
        .mode = .any_base,
    };

    for (0..inherit_work_max) |_| {
        if (head == tail) break;

        const item = queue[head];

        head += 1;

        const located = resolve_class_reference(
            context,
            &item.file_path,
            item.class_reference.slice(),
            .{ .local_file = item.local_file, .strip_meta = false },
        ) orelse continue;

        if (held.order == .default) held.order = located.facts.get_queryset_order;
        if (item.depth + 1 >= inherit_depth_max) continue;

        for (located.facts.bases[0..located.facts.base_count]) |base| {
            if (names_manager_root(base.slice())) held.is_manager = true;
            if (tail == inherit_work_max) break;
            if (is_builtin_model_base(base.slice())) continue;

            queue[tail] = .{
                .class_reference = base,
                .depth = item.depth + 1,
                .file_path = located.file_path,
                .local_file = located.local_file,
                .mode = .any_base,
            };
            tail += 1;
        }
    }

    return held;
}

fn resolve_class_reference(
    context: *const Context,
    file_path: *const PathText,
    raw_reference: []const u8,
    options: struct { local_file: bool, strip_meta: bool },
) ?ClassLocated {
    assert(raw_reference.len > 0);
    assert(file_path.length <= path_bytes_max);
    assert(context.front.language == .python);

    const has_meta_suffix = options.strip_meta and std.mem.endsWith(u8, raw_reference, ".Meta");
    const reference = if (has_meta_suffix)
        raw_reference[0 .. raw_reference.len - ".Meta".len]
    else
        raw_reference;

    if (reference.len == 0) return null;

    const module = text_of_file(context, file_path, options.local_file) orelse return null;
    const dot_last = std.mem.findScalarLast(u8, reference, '.');

    if (dot_last == null) {
        const direct = module.class_facts(reference);

        if (direct.found) {
            return .{ .facts = direct, .file_path = file_path.*, .local_file = options.local_file };
        }
    }

    const qualifier = if (dot_last) |dot| reference[0..dot] else "";
    const symbol = if (dot_last) |dot| reference[dot + 1 ..] else reference;
    if (symbol.len == 0) return null;

    const matches = module.import_matches(&.{ .qualifier = qualifier, .symbol = symbol });
    if (matches.count == 0) return null;

    const imports = context.imports orelse return null;
    if (file_path.length == 0) return null;

    return locate_class_via_imports(imports, file_path, &matches);
}

fn text_of_file(
    context: *const Context,
    file_path: *const PathText,
    local_file: bool,
) ?ModuleText {
    assert(context.front.language == .python);
    assert(file_path.length <= path_bytes_max);

    if (local_file) return .of(context);

    const imports = context.imports orelse return null;
    if (file_path.length == 0) return null;

    const source = read_python_file(imports, file_path.slice()) orelse return null;

    return .{ .context = context, .is_local = false, .source = source };
}

fn find_local_import_match(
    context: *const Context,
    model: *const ModelReference,
) LocalImportLookup {
    assert(model.name.len > 0);
    assert(context.front.language == .python);

    if (model.origin == .discovered_file) {
        return .{
            .matches = .empty,
            .scope_offset = std.math.maxInt(u32) - @as(u32, model.file_index),
        };
    }

    if (model.origin == .local_class) return .{ .matches = .empty, .scope_offset = 0 };

    const wanted: ImportWanted = .{ .qualifier = model.qualifier, .symbol = model.name };

    if (context.function_at(model.use_offset)) |function| {
        const matches = local_import_matches(context, &wanted, .{
            .limit = model.use_offset,
            .owner = function,
        });

        if (matches.count > 0) {
            return .{ .matches = matches, .scope_offset = function.span().offset };
        }
    }

    const matches = ModuleText.of(context).import_matches(&wanted);

    return .{ .matches = matches, .scope_offset = 0 };
}

fn local_import_matches(
    context: *const Context,
    wanted: *const ImportWanted,
    scope: struct { limit: u32, owner: ?View },
) ImportMatch {
    assert(wanted.symbol.len > 0);
    assert(scope.limit <= context.source.len);

    const source = context.source[0..scope.limit];
    const model = wanted.model();
    const plain = wanted.qualifier.len == 0;
    const head = if (plain) wanted.symbol else dotted_head(wanted.qualifier);

    const range: NamePostings.Range = .{
        .first = if (scope.owner) |owner| owner.index() else 0,
        .limit = context.node_from(scope.limit),
    };

    var out: ImportMatch = .empty;
    var wildcards: ImportMatch = .empty;

    for ([_][]const u8{ head, PythonTargets.wildcard }) |name| {
        var positions = context.targets().imports(name, range);

        for (0..positions.remaining()) |_| {
            if (wildcards.count == wildcard_target_max) break;

            const view = context.view(positions.next() orelse break);
            if (view.category() != .import) continue;
            if (!is_owned_import(view, scope.owner)) continue;

            const line = import_line_of(source, view.span().offset) orelse continue;
            var skipped_indent: ?u32 = null;

            const matched = process_source_import_line(source, line, &model, &skipped_indent, .{
                .out = &out,
                .wildcards = &wildcards,
            });

            if (matched) return out;
        }

        if (!plain) return out;

        wildcards = .empty;
    }

    return wildcards;
}

fn line_start_offset(source: []const u8, offset: u32) u32 {
    assert(offset <= source.len);
    assert(source.len <= std.math.maxInt(u32));

    var position = offset;

    for (0..offset) |_| {
        if (source[position - 1] == '\n') break;

        position -= 1;
    }

    assert(position <= offset);

    return position;
}

fn context_from_module_name(context: *const Context, import_node: scylla.python.Import) NameText {
    assert(import_node.view.kind() == .import_from);
    assert(context.front.language == .python);

    var positions = import_node.view.positions();
    var started = false;
    var module_name: NameText = .empty;

    for (0..import_node.view.raw.len + 1) |_| {
        const position = positions.next() orelse break;
        const kind = import_node.view.token_kind(position);
        if (kind == .import_keyword) break;

        if (kind == .from_keyword) {
            started = true;

            continue;
        }

        if (!started) continue;
        if (kind != .identifier) continue;

        module_name = module_name.append_segment(context.front_text(position)) orelse return .empty;
    }

    return module_name;
}

fn record_from_alias_match(
    level: u32,
    options: *const struct { bound: []const u8, module_name: []const u8, original: []const u8 },
    model: *const ModelReference,
    out: *ImportMatch,
) void {
    assert(level <= module_ancestor_depth_max);
    assert(options.module_name.len <= name_bytes_max);
    assert(options.original.len > 0);
    assert(options.bound.len > 0);
    assert(model.name.len > 0);

    if (model.qualifier.len == 0) {
        if (!std.mem.eql(u8, options.bound, model.name)) return;

        const module_copy = NameText.from(options.module_name) orelse return;
        const symbol_copy = NameText.from(options.original) orelse return;

        out.add(&.{ .level = level, .module = module_copy, .symbol = symbol_copy });

        return;
    }

    const head = dotted_head(model.qualifier);
    if (!std.mem.eql(u8, options.bound, head)) return;

    const tail = dotted_tail(model.qualifier);
    const with_original = NameText.joined(
        &.{ .head = options.module_name, .tail = options.original },
    ) orelse return;
    const full_module = with_original.append_segment(tail) orelse return;
    const symbol_copy = NameText.from(model.name) orelse return;

    out.add(&.{ .level = level, .module = full_module, .symbol = symbol_copy });
}

fn record_plain_import_match(
    options: *const struct { bound: []const u8, dotted: []const u8 },
    has_alias: bool,
    model: *const ModelReference,
    out: *ImportMatch,
) void {
    assert(options.dotted.len > 0);
    assert(options.bound.len > 0);
    assert(model.qualifier.len > 0);

    const head = dotted_head(model.qualifier);
    if (!std.mem.eql(u8, options.bound, head)) return;

    const tail = dotted_tail(model.qualifier);
    const base_module = if (has_alias) options.dotted else options.bound;
    const full_module = NameText.joined(&.{ .head = base_module, .tail = tail }) orelse return;
    const symbol_copy = NameText.from(model.name) orelse return;

    out.add(&.{ .level = 0, .module = full_module, .symbol = symbol_copy });
}

fn locate_class_via_imports(
    imports: *Imports,
    start_file: *const PathText,
    matches_initial: *const ImportMatch,
) ?ClassLocated {
    assert(start_file.length > 0);
    assert(matches_initial.count > 0);

    var queue: [file_visit_max]LocatePending = undefined;
    var head: u32 = 0;
    var tail: u32 = 0;
    var visited: [file_visit_max]u64 = undefined;
    var visited_count: u32 = 0;

    enqueue_locate_targets(&queue, &tail, start_file, 0, matches_initial);

    for (0..file_visit_max) |_| {
        if (head == tail) return null;

        const item = queue[head];

        head += 1;

        var resolved_buffer: [path_bytes_max]u8 = undefined;
        const resolved = python_modules.file_consulted(
            imports,
            &.{
                .from_file = item.from_file.slice(),
                .level = item.target.level,
                .module = item.target.module.slice(),
            },
            &resolved_buffer,
        ) orelse continue;

        const resolved_path = PathText.from(resolved) orelse continue;
        const symbol = item.target.symbol.slice();
        var hasher = std.hash.Fnv1a_64.init();

        hasher.update(resolved_path.slice());
        hasher.update(&.{0});
        hasher.update(symbol);

        const visit_hash = hasher.final();
        if (std.mem.findScalar(u64, visited[0..visited_count], visit_hash) != null) continue;

        if (visited_count < file_visit_max) {
            visited[visited_count] = visit_hash;
            visited_count += 1;
        }

        const body = read_python_file(imports, resolved_path.slice()) orelse continue;
        const facts = scan_class_facts(&.{ .source = body, .target_name = symbol });

        if (facts.found) {
            return .{ .facts = facts, .file_path = resolved_path, .local_file = false };
        }

        if (item.depth + 1 >= import_hop_max) continue;

        var reexports: ImportMatch = .empty;

        scan_source_imports(body, &.{ .qualifier = "", .symbol = symbol }, &reexports);
        enqueue_locate_targets(&queue, &tail, &resolved_path, item.depth + 1, &reexports);
    }

    return null;
}

fn enqueue_locate_targets(
    queue: *[file_visit_max]LocatePending,
    tail: *u32,
    from_file: *const PathText,
    depth: u32,
    matches: *const ImportMatch,
) void {
    assert(tail.* <= file_visit_max);
    assert(from_file.length > 0);
    assert(depth <= import_hop_max);

    for (matches.targets[0..matches.count]) |target| {
        if (tail.* == file_visit_max) break;

        queue[tail.*] = .{ .depth = depth, .from_file = from_file.*, .target = target };
        tail.* += 1;
    }
}

fn decoded_context_path(context: *const Context) PathText {
    assert(context.front.language == .python);
    assert(context.path.len <= std.math.maxInt(u32));

    const imports = context.imports orelse return .empty;
    if (context.path.len == 0) return .empty;

    scylla.uri.decode(&imports.located, context.path) catch |err| switch (err) {
        error.Overflow => return .empty,
        error.SchemeNotFile => return PathText.from(context.path) orelse .empty,
    };

    if (imports.located.empty()) return .empty;
    return PathText.from(imports.located.const_slice()) orelse .empty;
}

fn read_python_file(imports: *Imports, path: []const u8) ?[]const u8 {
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

fn is_owned_import(view: View, owner: ?View) bool {
    assert(view.category() == .import);

    var above = view.parent() orelse return false;

    for (0..view.index()) |_| {
        switch (above.category()) {
            .file => return owner == null,
            .function => return owner != null and owner.?.index() == above.index(),
            .@"struct" => return false,
            else => above = above.parent() orelse return false,
        }
    }

    return false;
}

fn import_line_of(source: []const u8, offset: u32) ?LogicalLine {
    assert(offset <= source.len);
    assert(source.len <= std.math.maxInt(u32));

    const start = line_start_offset(source, offset);

    for (source[start..offset]) |byte| {
        const blank = byte == ' ' or byte == '\t';
        if (!blank) return null;
    }

    var lines: PyLines = .{ .offset = start, .source = source };

    return lines.next();
}

fn scan_source_imports(source: []const u8, options: *const ImportWanted, out: *ImportMatch) void {
    assert(options.symbol.len > 0);
    assert(source.len <= std.math.maxInt(u32));

    var lines = PyLines.init(source);
    var wildcards: ImportMatch = .empty;
    var skipped_indent: ?u32 = null;
    const model = options.model();

    for (0..source.len + 1) |_| {
        const line = lines.next() orelse break;

        if (skipped_indent) |block_indent| {
            if (line.indent > block_indent) continue;

            skipped_indent = null;
        }

        const matched = process_source_import_line(
            source,
            line,
            &model,
            &skipped_indent,
            .{ .out = out, .wildcards = &wildcards },
        );

        if (matched) return;
    }

    if (options.qualifier.len == 0) out.* = wildcards;
}

fn process_source_import_line(
    source: []const u8,
    line: LogicalLine,
    model: *const ModelReference,
    skipped_indent: *?u32,
    outputs: ImportOutputs,
) bool {
    assert(line.end <= source.len);
    assert(model.name.len > 0);
    assert(outputs.out.count <= wildcard_target_max);
    assert(outputs.wildcards.count <= wildcard_target_max);

    var lexer = PyLexer.init(source, .{ .end = line.end, .start = line.start });
    const token_first = lexer.next();
    if (token_first.kind != .identifier) return false;

    const keyword = token_first.text(source);
    const opens_block = std.mem.eql(u8, keyword, "class") or std.mem.eql(u8, keyword, "def");

    if (opens_block) {
        skipped_indent.* = line.indent;

        return false;
    }

    if (std.mem.eql(u8, keyword, "async")) {
        const token_second = lexer.next();

        if (token_second.kind == .identifier) {
            if (std.mem.eql(u8, token_second.text(source), "def")) {
                skipped_indent.* = line.indent;
            }
        }

        return false;
    }

    if (std.mem.eql(u8, keyword, "from")) {
        parse_source_from_import(source, &lexer, model, outputs);

        return outputs.out.count > 0;
    }

    if (std.mem.eql(u8, keyword, "import")) {
        if (model.qualifier.len > 0) {
            parse_source_plain_import(source, &lexer, model, outputs.out);

            return outputs.out.count > 0;
        }
    }

    return false;
}

fn parse_from_header(source: []const u8, lexer: *PyLexer) ?FromHeader {
    assert(lexer.end <= source.len);
    assert(lexer.offset <= lexer.end);

    var level: u32 = 0;
    var module_name: NameText = .empty;
    var token = lexer.next();

    for (0..module_ancestor_depth_max + 1) |_| {
        if (token.kind != .dot) break;

        level += 1;
        token = lexer.next();
    }

    if (level > module_ancestor_depth_max) return null;

    for (0..name_bytes_max) |_| {
        if (token.kind != .identifier) break;
        if (std.mem.eql(u8, token.text(source), "import")) break;

        module_name = module_name.append_segment(token.text(source)) orelse return null;
        token = lexer.next();

        if (token.kind == .dot) token = lexer.next();
    }

    if (!token.is_word(&.{ .source = source, .word = "import" })) return null;

    return .{ .level = level, .module = module_name };
}

fn parse_source_from_import(
    source: []const u8,
    lexer: *PyLexer,
    model: *const ModelReference,
    outputs: ImportOutputs,
) void {
    assert(model.name.len > 0);
    assert(lexer.end <= source.len);

    const header = parse_from_header(source, lexer) orelse return;
    var token = lexer.next();
    if (token.kind == .paren_open) token = lexer.next();

    if (token.kind == .star) {
        if (model.qualifier.len == 0) {
            const symbol_copy = NameText.from(model.name) orelse return;

            outputs.wildcards.add(&.{
                .level = header.level,
                .module = header.module,
                .symbol = symbol_copy,
            });
        }

        return;
    }

    for (0..128) |_| {
        if (token.kind != .identifier) break;

        const original = token.text(source);
        var bound = original;
        token = lexer.next();

        if (token.is_word(&.{ .source = source, .word = "as" })) {
            token = lexer.next();
            if (token.kind != .identifier) break;

            bound = token.text(source);
            token = lexer.next();
        }

        record_from_alias_match(
            header.level,
            &.{ .bound = bound, .module_name = header.module.slice(), .original = original },
            model,
            outputs.out,
        );

        if (token.kind != .comma) break;

        token = lexer.next();
    }
}

fn parse_dotted_name(source: []const u8, lexer: *PyLexer, token: *PyToken) NameText {
    assert(lexer.end <= source.len);
    assert(token.end <= source.len);

    var dotted: NameText = .empty;

    for (0..name_bytes_max) |_| {
        if (token.kind != .identifier) break;

        dotted = dotted.append_segment(token.text(source)) orelse return .empty;
        token.* = lexer.next();

        if (token.kind != .dot) break;

        token.* = lexer.next();
    }

    return dotted;
}

fn parse_source_plain_import(
    source: []const u8,
    lexer: *PyLexer,
    model: *const ModelReference,
    out: *ImportMatch,
) void {
    assert(model.qualifier.len > 0);
    assert(lexer.end <= source.len);

    var token = lexer.next();

    for (0..64) |_| {
        if (token.kind != .identifier) break;

        const dotted = parse_dotted_name(source, lexer, &token);
        if (dotted.length == 0) break;

        var bound = dotted_head(dotted.slice());
        var has_alias = false;

        if (token.is_word(&.{ .source = source, .word = "as" })) {
            token = lexer.next();
            if (token.kind != .identifier) break;

            bound = token.text(source);
            has_alias = true;
            token = lexer.next();
        }

        record_plain_import_match(
            &.{ .bound = bound, .dotted = dotted.slice() },
            has_alias,
            model,
            out,
        );

        if (token.kind != .comma) break;

        token = lexer.next();
    }
}

fn scan_class_facts(target: *const ClassTarget) ClassFacts {
    assert(target.target_name.len > 0);
    assert(target.source.len <= std.math.maxInt(u32));

    var facts: ClassFacts = .empty;
    var lines = PyLines.init(target.source);
    var in_target = false;
    var target_indent: u32 = 0;
    var mode: BodyMode = .class_body;
    var sub_indent: u32 = 0;
    var queryset_order: OrderState = .default;

    for (0..target.source.len + 1) |_| {
        const line = lines.next() orelse break;

        if (!in_target) {
            if (enter_target_class(target, line, &facts)) {
                in_target = true;
                target_indent = line.indent;
                mode = .class_body;
            }

            continue;
        }

        if (line.indent <= target_indent) break;

        if (mode != .class_body) {
            if (line.indent <= sub_indent) mode = .class_body;
        }

        process_class_body_line(target.source, line, &mode, &sub_indent, &queryset_order, &facts);
    }

    facts.get_queryset_order = queryset_order;

    return facts;
}

fn enter_target_class(target: *const ClassTarget, line: LogicalLine, facts: *ClassFacts) bool {
    assert(target.target_name.len > 0);
    assert(line.end <= target.source.len);

    const source = target.source;
    var lexer = PyLexer.init(source, .{ .end = line.end, .start = line.start });
    const keyword = lexer.next();
    if (keyword.kind != .identifier) return false;
    if (!std.mem.eql(u8, keyword.text(source), "class")) return false;

    const name_token = lexer.next();
    if (name_token.kind != .identifier) return false;
    if (!std.mem.eql(u8, name_token.text(source), target.target_name)) return false;

    const colon = python_text.find_top_level_py_token(
        source,
        .{ .end = line.end, .start = name_token.end },
        .colon,
    ) orelse return false;

    facts.found = true;
    parse_class_bases(source, .{ .end = colon, .start = name_token.end }, facts, false);

    if (colon + 1 < line.end) {
        process_inline_class_suite(source, .{ .end = line.end, .start = colon + 1 }, facts);
    }

    return true;
}

fn process_inline_class_suite(source: []const u8, range: ByteRange, facts: *ClassFacts) void {
    assert(range.start <= range.end);
    assert(range.end <= source.len);

    var lexer = PyLexer.init(source, range);
    const first = lexer.next();
    if (first.kind == .eof) return;

    if (!first.is_word(&.{ .source = source, .word = "class" })) {
        process_semicolon_statements(source, range, facts, false);

        return;
    }

    const name_token = lexer.next();
    if (!name_token.is_word(&.{ .source = source, .word = "Meta" })) return;

    const colon = python_text.find_top_level_py_token(
        source,
        .{ .end = range.end, .start = name_token.end },
        .colon,
    ) orelse return;

    facts.has_meta = true;
    parse_class_bases(source, .{ .end = colon, .start = name_token.end }, facts, true);

    if (colon + 1 < range.end) {
        process_semicolon_statements(
            source,
            .{ .end = range.end, .start = colon + 1 },
            facts,
            true,
        );
    }
}

fn process_class_body_line(
    source: []const u8,
    line: LogicalLine,
    mode: *BodyMode,
    sub_indent: *u32,
    queryset_order: *OrderState,
    facts: *ClassFacts,
) void {
    assert(line.end <= source.len);
    assert(facts.found);

    const line_range: ByteRange = .{ .end = line.end, .start = line.start };

    switch (mode.*) {
        .ignored_nested => return,
        .meta_body => {
            process_semicolon_statements(source, line_range, facts, true);

            return;
        },
        .get_queryset_body => {
            scan_line_order_by(source, line_range, queryset_order);

            return;
        },
        .class_body => {},
    }

    var lexer = PyLexer.init(source, line_range);
    const first = lexer.next();
    if (first.kind != .identifier) return;

    const word = first.text(source);

    if (std.mem.eql(u8, word, "class")) {
        handle_nested_class(source, line, &lexer, mode, sub_indent, facts);

        return;
    }

    if (std.mem.eql(u8, word, "def")) {
        handle_nested_method(source, line, &lexer, mode, sub_indent, queryset_order);

        return;
    }

    if (std.mem.eql(u8, word, "async")) {
        const second = lexer.next();

        if (second.is_word(&.{ .source = source, .word = "def" })) {
            handle_nested_method(source, line, &lexer, mode, sub_indent, queryset_order);

            return;
        }
    }

    process_semicolon_statements(source, line_range, facts, false);
}

fn handle_nested_class(
    source: []const u8,
    line: LogicalLine,
    lexer: *PyLexer,
    mode: *BodyMode,
    sub_indent: *u32,
    facts: *ClassFacts,
) void {
    assert(line.end <= source.len);
    assert(facts.found);

    const name_token = lexer.next();
    if (name_token.kind != .identifier) return;

    const colon = python_text.find_top_level_py_token(
        source,
        .{ .end = line.end, .start = name_token.end },
        .colon,
    ) orelse return;
    const after_colon: ByteRange = .{ .end = line.end, .start = colon + 1 };
    const inline_code = PyLexer.has_tokens(source, after_colon);

    if (!std.mem.eql(u8, name_token.text(source), "Meta")) {
        if (!inline_code) {
            mode.* = .ignored_nested;
            sub_indent.* = line.indent;
        }

        return;
    }

    facts.has_meta = true;
    parse_class_bases(source, .{ .end = colon, .start = name_token.end }, facts, true);

    if (inline_code) {
        process_semicolon_statements(source, after_colon, facts, true);
    } else {
        mode.* = .meta_body;
        sub_indent.* = line.indent;
    }
}

fn handle_nested_method(
    source: []const u8,
    line: LogicalLine,
    lexer: *PyLexer,
    mode: *BodyMode,
    sub_indent: *u32,
    queryset_order: *OrderState,
) void {
    assert(line.end <= source.len);
    assert(mode.* == .class_body);

    const name_token = lexer.next();
    if (name_token.kind != .identifier) return;

    const colon = python_text.find_top_level_py_token(
        source,
        .{ .end = line.end, .start = name_token.end },
        .colon,
    ) orelse return;
    const after_colon: ByteRange = .{ .end = line.end, .start = colon + 1 };
    const is_get_queryset = std.mem.eql(u8, name_token.text(source), "get_queryset");

    if (PyLexer.has_tokens(source, after_colon)) {
        if (is_get_queryset) scan_line_order_by(source, after_colon, queryset_order);

        return;
    }

    sub_indent.* = line.indent;
    mode.* = if (is_get_queryset) .get_queryset_body else .ignored_nested;
}

fn process_semicolon_statements(
    source: []const u8,
    range: ByteRange,
    facts: *ClassFacts,
    for_meta: bool,
) void {
    assert(range.start <= range.end);
    assert(range.end <= source.len);

    var cursor = range.start;

    for (0..16) |_| {
        if (cursor >= range.end) break;

        const piece_end = python_text.find_top_level_py_token(
            source,
            .{ .end = range.end, .start = cursor },
            .semicolon,
        ) orelse range.end;
        const piece: ByteRange = .{ .end = piece_end, .start = cursor };

        if (for_meta) {
            process_meta_statement(source, piece, facts);
        } else {
            process_class_statement(source, piece, facts);
        }

        if (piece_end >= range.end) break;

        cursor = piece_end + 1;
    }
}

fn process_meta_statement(source: []const u8, range: ByteRange, facts: *ClassFacts) void {
    assert(range.start <= range.end);
    assert(range.end <= source.len);

    const assignment = parse_simple_assignment(source, range) orelse return;
    const rhs = scan.trim_ascii(source[assignment.rhs_start..assignment.rhs_end]);

    if (std.mem.eql(u8, assignment.name, "ordering")) {
        facts.meta_ordering = if (is_empty_ordering_value(rhs)) .cleared else .declared;
    } else if (std.mem.eql(u8, assignment.name, "order_with_respect_to")) {
        if (!is_empty_ordering_value(rhs)) facts.meta_ordering = .declared;
    } else if (std.mem.eql(u8, assignment.name, "abstract")) {
        if (std.mem.eql(u8, rhs, "True")) facts.meta_abstract = true;
        if (std.mem.eql(u8, rhs, "False")) facts.meta_abstract = false;
    } else {
        if (std.mem.eql(u8, assignment.name, "proxy")) {
            if (std.mem.eql(u8, rhs, "True")) facts.has_django_field = true;
        } else if (std.mem.eql(u8, assignment.name, "default_manager_name")) {
            if (unquoted_literal(rhs)) |text| {
                facts.default_manager_name = FieldName.from(text) orelse .empty;
            }
        } else if (std.mem.eql(u8, assignment.name, "base_manager_name")) {
            if (unquoted_literal(rhs)) |text| {
                facts.base_manager_name = FieldName.from(text) orelse .empty;
            }
        } else {}
    }
}

fn process_class_statement(source: []const u8, range: ByteRange, facts: *ClassFacts) void {
    assert(range.start <= range.end);
    assert(range.end <= source.len);

    const assignment = parse_simple_assignment(source, range) orelse return;
    const rhs_range: ByteRange = .{ .end = assignment.rhs_end, .start = assignment.rhs_start };

    if (std.mem.eql(u8, assignment.name, "ordering")) {
        const rhs = scan.trim_ascii(source[rhs_range.start..rhs_range.end]);

        facts.direct_ordering = if (is_empty_ordering_value(rhs)) .cleared else .declared;

        return;
    }

    if (std.mem.eql(u8, assignment.name, "order_with_respect_to")) {
        const rhs = scan.trim_ascii(source[rhs_range.start..rhs_range.end]);

        if (!is_empty_ordering_value(rhs)) facts.direct_ordering = .declared;

        return;
    }

    if (parse_rhs_callee(source, rhs_range)) |callee| {
        if (callee_is_django_field(&callee)) facts.has_django_field = true;

        const arguments_range: ByteRange = .{
            .end = rhs_range.end,
            .start = callee.arguments_start,
        };

        if (std.mem.eql(u8, callee.leaf, "OneToOneField")) {
            facts.unique_fields.add(assignment.name);

            if (assignment.name.len + 3 <= field_name_bytes_max) {
                var id_buffer: [field_name_bytes_max]u8 = undefined;

                @memcpy(id_buffer[0..assignment.name.len], assignment.name);
                @memcpy(id_buffer[assignment.name.len..][0..3], "_id");

                facts.unique_fields.add(id_buffer[0 .. assignment.name.len + 3]);
            }

            return;
        }

        if (rhs_has_unique_keyword(source, arguments_range)) {
            facts.unique_fields.add(assignment.name);

            return;
        }
    }

    if (extract_manager_class_reference(source, rhs_range)) |class_reference| {
        facts.add_manager(&.{
            .attribute = assignment.name,
            .class_reference = class_reference.slice(),
        });
    }
}

fn parse_simple_assignment(source: []const u8, range: ByteRange) ?SimpleAssignment {
    assert(range.start <= range.end);
    assert(range.end <= source.len);

    var lexer = PyLexer.init(source, range);
    const name_token = lexer.next();
    if (name_token.kind != .identifier) return null;

    const after = lexer.next();

    if (after.kind == .equal) {
        return .{ .name = name_token.text(source), .rhs_end = range.end, .rhs_start = after.end };
    }

    if (after.kind != .colon) return null;

    var depth: u32 = 0;

    for (0..range.end - after.end + 1) |_| {
        const token = lexer.next();
        if (token.kind == .eof) return null;

        switch (token.kind) {
            .brace_open, .bracket_open, .paren_open => depth += 1,
            .brace_close, .bracket_close, .paren_close => depth -|= 1,
            .equal => if (depth == 0) {
                return .{
                    .name = name_token.text(source),
                    .rhs_end = range.end,
                    .rhs_start = token.end,
                };
            },
            else => {},
        }
    }

    return null;
}

fn parse_rhs_callee(source: []const u8, range: ByteRange) ?RhsCallee {
    assert(range.start <= range.end);
    assert(range.end <= source.len);

    var lexer = PyLexer.init(source, range);
    var token = lexer.next();
    var leaf: []const u8 = "";
    const qual_start: u32 = token.start;
    var qual_end: u32 = token.start;

    for (0..16) |_| {
        if (token.kind != .identifier) break;

        if (leaf.len > 0) qual_end = token.start - 1;

        leaf = token.text(source);
        token = lexer.next();

        if (token.kind != .dot) break;

        token = lexer.next();
    }

    if (leaf.len == 0) return null;
    if (token.kind != .paren_open) return null;

    const qualifier = if (qual_end > qual_start)
        scan.trim_ascii(source[qual_start..qual_end])
    else
        "";

    return .{ .arguments_start = token.end, .leaf = leaf, .qualifier = qualifier };
}

fn callee_is_django_field(callee: *const RhsCallee) bool {
    assert(callee.leaf.len > 0);
    assert(callee.arguments_start > 0);

    const models_qual = std.mem.eql(u8, callee.qualifier, "models") or
        std.mem.endsWith(u8, callee.qualifier, ".models");

    if (models_qual) {
        return std.mem.endsWith(u8, callee.leaf, "Field") or
            std.mem.eql(u8, callee.leaf, "ForeignKey") or
            std.mem.eql(u8, callee.leaf, "GenericRelation");
    }

    if (callee.qualifier.len == 0) return scan.word_in(&django_field_names, callee.leaf);
    return false;
}

fn rhs_has_unique_keyword(source: []const u8, range: ByteRange) bool {
    assert(range.start <= range.end);
    assert(range.end <= source.len);

    var lexer = PyLexer.init(source, range);
    var depth: u32 = 1;
    var previous: PyToken = .{ .end = range.start, .kind = .paren_open, .start = range.start };

    for (0..range.end - range.start + 1) |_| {
        const current = lexer.next();

        switch (current.kind) {
            .eof => return false,
            .brace_open, .bracket_open, .paren_open => {
                depth += 1;
                previous = current;
            },
            .brace_close, .bracket_close, .paren_close => {
                depth -|= 1;
                if (depth == 0) return false;

                previous = current;
            },
            .equal => {
                if (depth == 1) {
                    if (equal_sets_unique_true(source, &lexer, current, &previous)) return true;
                } else {
                    previous = current;
                }
            },
            else => previous = current,
        }
    }

    return false;
}

fn equal_sets_unique_true(
    source: []const u8,
    lexer: *PyLexer,
    equal_token: PyToken,
    previous: *PyToken,
) bool {
    assert(lexer.end <= source.len);
    assert(previous.end <= source.len);
    assert(equal_token.kind == .equal);

    const unique_keywords = [_][]const u8{ "primary_key", "unique" };

    if (previous.kind == .identifier) {
        if (scan.word_in(&unique_keywords, previous.text(source))) {
            previous.* = lexer.next();

            return previous.is_word(&.{ .source = source, .word = "True" });
        }
    }

    previous.* = equal_token;

    return false;
}

fn collect_sibling_relations(context: *const Context, table: *RelationTable) void {
    assert(context.front.language == .python);
    assert(table.file_count <= relation_file_max);

    const imports = context.imports orelse return;
    const local_path = decoded_context_path(context);
    if (local_path.length == 0) return;

    var buffer: [path_bytes_max]u8 = undefined;
    const parts: scylla.path.Join = .{
        .base = scylla.path.directory_of(local_path.slice()),
        .relative = "models.py",
    };

    const length = scylla.path.join(&buffer, &parts) catch |err| switch (err) {
        error.Overflow => return,
    };

    const path = PathText.from(buffer[0..length]) orelse return;
    const body = read_python_file(imports, path.slice()) orelse return;
    const file_index = table.add_file(&path) orelse return;

    scan_source_relations(body, file_index, table);
}

fn collect_imported_relations(context: *const Context, table: *RelationTable) void {
    assert(context.front.language == .python);
    assert(table.file_count <= relation_file_max);

    const imports = context.imports orelse return;
    const local_path = decoded_context_path(context);
    if (local_path.length == 0) return;

    var queue: [relation_file_max]PathText = undefined;
    var head: u32 = 0;
    var tail: u32 = 0;

    enqueue_source_import_files(imports, &local_path, context.source, false, &queue, &tail);

    for (0..relation_file_max) |_| {
        if (head == tail) break;

        const path = queue[head];
        head += 1;

        const file_index = table.add_file(&path) orelse break;
        const body = read_python_file(imports, path.slice()) orelse continue;

        scan_source_relations(body, file_index, table);

        if (std.mem.endsWith(u8, path.slice(), "__init__.py")) {
            enqueue_source_import_files(imports, &path, body, true, &queue, &tail);
        }
    }
}

fn enqueue_source_import_files(
    imports: *Imports,
    from_path: *const PathText,
    body: []const u8,
    relative_only: bool,
    queue: *[relation_file_max]PathText,
    tail: *u32,
) void {
    assert(from_path.length > 0);
    assert(body.len <= std.math.maxInt(u32));
    assert(tail.* <= relation_file_max);

    var lines = PyLines.init(body);

    for (0..body.len + 1) |_| {
        if (tail.* >= relation_file_max) break;

        const line = lines.next() orelse break;

        if (relative_only) {
            if (line.indent > 0) continue;
        }

        var lexer = PyLexer.init(body, .{ .end = line.end, .start = line.start });
        const first = lexer.next();
        if (first.kind != .identifier) continue;

        const keyword = first.text(body);

        if (std.mem.eql(u8, keyword, "from")) {
            const header = parse_from_header(body, &lexer) orelse continue;

            if (relative_only) {
                if (header.level == 0) continue;
                if (header.module.length == 0) continue;
            }

            enqueue_resolved_module(imports, from_path, header.level, &header.module, queue, tail);

            continue;
        }

        if (relative_only) continue;
        if (!std.mem.eql(u8, keyword, "import")) continue;

        enqueue_plain_import_modules(imports, from_path, body, &lexer, queue, tail);
    }
}

fn enqueue_plain_import_modules(
    imports: *Imports,
    from_path: *const PathText,
    body: []const u8,
    lexer: *PyLexer,
    queue: *[relation_file_max]PathText,
    tail: *u32,
) void {
    assert(from_path.length > 0);
    assert(lexer.end <= body.len);
    assert(tail.* <= relation_file_max);

    var token = lexer.next();

    for (0..16) |_| {
        if (token.kind != .identifier) break;
        if (tail.* >= relation_file_max) break;

        const dotted = parse_dotted_name(body, lexer, &token);

        if (dotted.length > 0) enqueue_resolved_module(imports, from_path, 0, &dotted, queue, tail);

        if (token.is_word(&.{ .source = body, .word = "as" })) {
            _ = lexer.next();
            token = lexer.next();
        }

        if (token.kind != .comma) break;

        token = lexer.next();
    }
}

fn enqueue_resolved_module(
    imports: *Imports,
    from_file: *const PathText,
    level: u32,
    module_name: *const NameText,
    queue: *[relation_file_max]PathText,
    tail: *u32,
) void {
    assert(from_file.length > 0);
    assert(level <= module_ancestor_depth_max);
    assert(module_name.length <= name_bytes_max);
    assert(tail.* <= relation_file_max);

    if (tail.* >= relation_file_max) return;

    if (level == 0) {
        if (module_name.length == 0) return;
    }

    var buffer: [path_bytes_max]u8 = undefined;
    const resolved = python_modules.file_consulted(
        imports,
        &.{ .from_file = from_file.slice(), .level = level, .module = module_name.slice() },
        &buffer,
    ) orelse return;

    const path = PathText.from(resolved) orelse return;

    for (queue[0..tail.*]) |*held| {
        if (std.mem.eql(u8, held.slice(), path.slice())) return;
    }

    queue[tail.*] = path;
    tail.* += 1;
}

fn scan_source_relations(source: []const u8, file_index: u16, table: *RelationTable) void {
    assert(source.len <= std.math.maxInt(u32));
    assert(file_index == file_index_none or file_index < table.file_count);
    assert(table.count <= relation_count_max);

    var lines = PyLines.init(source);
    var in_class = false;
    var class_indent: u32 = 0;
    var class_name: []const u8 = "";
    var ignored_indent: ?u32 = null;

    for (0..source.len + 1) |_| {
        const line = lines.next() orelse break;

        if (ignored_indent) |block_indent| {
            if (line.indent > block_indent) continue;

            ignored_indent = null;
        }

        if (in_class) {
            if (line.indent <= class_indent) in_class = false;
        }

        if (!in_class) {
            if (parse_class_header_name(source, line)) |name| {
                if (!std.mem.eql(u8, name, "Meta")) {
                    in_class = true;
                    class_indent = line.indent;
                    class_name = name;
                }
            }

            continue;
        }

        if (line_opens_nested_suite(source, line)) {
            ignored_indent = line.indent;

            continue;
        }

        scan_relation_field_line(
            &.{ .class_name = class_name, .source = source },
            line,
            file_index,
            table,
        );
    }
}

fn parse_class_header_name(source: []const u8, line: LogicalLine) ?[]const u8 {
    assert(line.end <= source.len);
    assert(line.start <= line.end);

    var lexer = PyLexer.init(source, .{ .end = line.end, .start = line.start });
    const keyword = lexer.next();
    if (!keyword.is_word(&.{ .source = source, .word = "class" })) return null;

    const name_token = lexer.next();
    if (name_token.kind != .identifier) return null;

    const colon = python_text.find_top_level_py_token(
        source,
        .{ .end = line.end, .start = name_token.end },
        .colon,
    ) orelse return null;
    if (PyLexer.has_tokens(source, .{ .end = line.end, .start = colon + 1 })) return null;

    return name_token.text(source);
}

fn line_opens_nested_suite(source: []const u8, line: LogicalLine) bool {
    assert(line.end <= source.len);
    assert(line.start <= line.end);

    var lexer = PyLexer.init(source, .{ .end = line.end, .start = line.start });
    const first = lexer.next();
    if (first.kind != .identifier) return false;

    const word = first.text(source);
    var opens_nested = std.mem.eql(u8, word, "class") or std.mem.eql(u8, word, "def");

    if (std.mem.eql(u8, word, "async")) {
        const second = lexer.next();
        opens_nested = second.kind == .identifier and std.mem.eql(u8, second.text(source), "def");
    }

    if (!opens_nested) return false;

    const colon = python_text.find_top_level_py_token(
        source,
        .{ .end = line.end, .start = first.end },
        .colon,
    ) orelse return false;
    return !PyLexer.has_tokens(source, .{ .end = line.end, .start = colon + 1 });
}

fn scan_relation_field_line(
    options: *const struct { class_name: []const u8, source: []const u8 },
    line: LogicalLine,
    file_index: u16,
    table: *RelationTable,
) void {
    assert(options.class_name.len > 0);
    assert(file_index == file_index_none or file_index < table.file_count);
    assert(line.end <= options.source.len);

    const assignment = parse_simple_assignment(
        options.source,
        .{ .end = line.end, .start = line.start },
    ) orelse return;
    const parsed = parse_relation_field_call(
        options.source,
        .{ .end = assignment.rhs_end, .start = assignment.rhs_start },
    ) orelse return;

    register_reverse_relation(options.class_name, file_index, &parsed, table);

    if (parsed.kind == .many_to_many) {
        register_forward_m2m_relation(
            &.{
                .class_name = options.class_name,
                .field_name = assignment.name,
                .source = options.source,
            },
            file_index,
            &parsed,
            table,
        );
    }
}

fn parse_relation_field_call(source: []const u8, range: ByteRange) ?ParsedRelationField {
    assert(range.start <= range.end);
    assert(range.end <= source.len);

    const callee = parse_rhs_callee(source, range) orelse return null;
    const kind: RelationKind = if (std.mem.eql(u8, callee.leaf, "ForeignKey"))
        .foreign_key
    else if (std.mem.eql(u8, callee.leaf, "ManyToManyField"))
        .many_to_many
    else
        return null;
    var parsed: ParsedRelationField = .{
        .kind = kind,
        .related_name = null,
        .target_is_string = false,
        .target_raw = "",
    };
    var lexer = PyLexer.init(source, .{ .end = range.end, .start = callee.arguments_start });

    for (0..argument_count_max) |argument_position| {
        if (scan_relation_call_argument(
            source,
            &lexer,
            .{ .argument_index = @intCast(argument_position), .end = range.end },
            &parsed,
        )) {
            break;
        }
    }

    return parsed;
}

fn scan_relation_call_argument(
    source: []const u8,
    lexer: *PyLexer,
    bounds: struct { argument_index: u32, end: u32 },
    out: *ParsedRelationField,
) bool {
    assert(lexer.offset <= bounds.end);
    assert(bounds.end <= source.len);
    assert(bounds.argument_index < argument_count_max);

    const argument_start = lexer.offset;
    var depth: u32 = 0;
    var equal_position: ?u32 = null;
    var ident_first: ?PyToken = null;
    var argument_end = bounds.end;
    var closed = false;

    for (0..bounds.end - argument_start + 1) |_| {
        const token = lexer.next();

        if (token.kind == .eof) {
            closed = true;
            break;
        }

        if (depth == 0) ident_first = ident_first orelse token;

        switch (token.kind) {
            .brace_open, .bracket_open, .paren_open => depth += 1,
            .brace_close, .bracket_close, .paren_close => {
                if (depth == 0) {
                    argument_end = token.start;
                    closed = true;
                    break;
                }

                depth -|= 1;
            },
            .comma => if (depth == 0) {
                argument_end = token.start;
                break;
            },
            .equal => if (depth == 0) {
                equal_position = equal_position orelse token.end;
            },
            else => {},
        }
    }

    if (equal_position) |value_start| {
        const key_token = ident_first orelse return closed;

        if (key_token.kind == .identifier) {
            const key = key_token.text(source);
            const value = scan.trim_ascii(source[value_start..argument_end]);

            if (std.mem.eql(u8, key, "related_name")) {
                out.related_name = unquoted_literal(value);
            } else if (std.mem.eql(u8, key, "to")) {
                record_relation_target(value, out);
            } else {}
        }
    } else if (bounds.argument_index == 0) {
        record_relation_target(scan.trim_ascii(source[argument_start..argument_end]), out);
    } else {}

    return closed;
}

fn record_relation_target(value: []const u8, out: *ParsedRelationField) void {
    assert(value.len <= std.math.maxInt(u32));
    assert(out.target_raw.len <= std.math.maxInt(u32));

    if (value.len == 0) return;

    if (unquoted_literal(value)) |inner| {
        out.target_raw = inner;
        out.target_is_string = true;

        return;
    }

    out.target_raw = value;
    out.target_is_string = false;
}

fn register_reverse_relation(
    class_name: []const u8,
    file_index: u16,
    parsed: *const ParsedRelationField,
    table: *RelationTable,
) void {
    assert(class_name.len > 0);
    assert(file_index == file_index_none or file_index < table.file_count);
    assert(table.count <= relation_count_max);

    var set_buffer: [field_name_bytes_max]u8 = undefined;
    const default_set = default_reverse_set_name(class_name, &set_buffer);
    const target_leaf = if (parsed.target_raw.len > 0) leaf_segment(parsed.target_raw) else "";
    const target_copy: NameText = if (std.ascii.eqlIgnoreCase(target_leaf, "self"))
        NameText.from(class_name) orelse .empty
    else
        NameText.from(target_leaf) orelse .empty;
    const origin: ModelOrigin = if (file_index == file_index_none)
        .local_class
    else
        .discovered_file;
    const model_copy = NameText.from(class_name) orelse return;

    const manager_name: []const u8 = if (parsed.related_name) |related_name| blk: {
        if (default_set) |name| table.suppressed.add(name);
        if (std.mem.endsWith(u8, related_name, "+")) return;
        if (std.mem.findScalar(u8, related_name, '%') != null) return;

        break :blk related_name;
    } else default_set orelse return;

    const manager_copy = FieldName.from(manager_name) orelse return;

    table.add_entry(&.{
        .file_index = file_index,
        .manager_name = manager_copy,
        .model_name = model_copy,
        .model_origin = origin,
        .model_qualifier = .empty,
        .target_class = target_copy,
    });
}

fn register_forward_m2m_relation(
    options: *const struct { class_name: []const u8, field_name: []const u8, source: []const u8 },
    file_index: u16,
    parsed: *const ParsedRelationField,
    table: *RelationTable,
) void {
    assert(options.source.len <= std.math.maxInt(u32));
    assert(options.class_name.len > 0);
    assert(options.field_name.len > 0);
    assert(file_index == file_index_none or file_index < table.file_count);

    if (parsed.target_raw.len == 0) return;

    const manager_copy = FieldName.from(options.field_name) orelse return;
    const owner_copy: NameText = NameText.from(options.class_name) orelse .empty;

    if (std.ascii.eqlIgnoreCase(parsed.target_raw, "self")) {
        const origin: ModelOrigin = if (file_index == file_index_none)
            .local_class
        else
            .discovered_file;

        const model_copy = NameText.from(options.class_name) orelse return;

        table.add_entry(&.{
            .file_index = file_index,
            .manager_name = manager_copy,
            .model_name = model_copy,
            .model_origin = origin,
            .model_qualifier = .empty,
            .target_class = owner_copy,
        });

        return;
    }

    const target_leaf = leaf_segment(parsed.target_raw);
    if (target_leaf.len == 0) return;
    if (!std.ascii.isUpper(target_leaf[0])) return;

    const qualifier: []const u8 = if (parsed.target_is_string)
        ""
    else if (std.mem.findScalarLast(u8, parsed.target_raw, '.')) |dot|
        parsed.target_raw[0..dot]
    else
        "";

    const in_discovered = file_index != file_index_none and qualifier.len == 0 and
        scan_class_facts(&.{ .source = options.source, .target_name = target_leaf }).found;

    const model_copy = NameText.from(target_leaf) orelse return;
    const qualifier_copy = NameText.from(qualifier) orelse return;

    table.add_entry(&.{
        .file_index = if (in_discovered) file_index else file_index_none,
        .manager_name = manager_copy,
        .model_name = model_copy,
        .model_origin = if (in_discovered) .discovered_file else .qualified_name,
        .model_qualifier = if (in_discovered) .empty else qualifier_copy,
        .target_class = owner_copy,
    });
}

fn default_reverse_set_name(class_name: []const u8, buffer: *[field_name_bytes_max]u8) ?[]const u8 {
    assert(class_name.len > 0);
    assert(buffer.len == field_name_bytes_max);

    const suffix = "_set";
    if (class_name.len + suffix.len > buffer.len) return null;

    for (class_name, 0..) |byte, index| {
        buffer[index] = std.ascii.toLower(byte);
    }

    @memcpy(buffer[class_name.len..][0..suffix.len], suffix);

    return buffer[0 .. class_name.len + suffix.len];
}

fn extract_manager_class_reference(source: []const u8, range: ByteRange) ?NameText {
    assert(range.start <= range.end);
    assert(range.end <= source.len);

    var lexer = PyLexer.init(source, range);
    var token = lexer.next();
    var reference: NameText = .empty;
    var leaf: []const u8 = "";

    for (0..16) |_| {
        if (token.kind != .identifier) break;

        const segment = token.text(source);
        if (std.mem.eql(u8, segment, "as_manager")) break;
        if (std.mem.eql(u8, segment, "from_queryset")) break;

        reference = reference.append_segment(segment) orelse return null;
        leaf = segment;
        token = lexer.next();

        if (token.kind != .dot) break;

        token = lexer.next();
    }

    if (reference.length == 0) return null;
    if (leaf.len == 0) return null;
    if (!std.ascii.isUpper(leaf[0])) return null;

    switch (token.kind) {
        .identifier, .paren_open => {},
        else => return null,
    }

    for (non_manager_suffixes) |suffix| {
        if (std.mem.endsWith(u8, leaf, suffix)) return null;
    }

    return reference;
}

fn scan_line_order_by(source: []const u8, range: ByteRange, order_state: *OrderState) void {
    assert(range.start <= range.end);
    assert(range.end <= source.len);

    var lexer = PyLexer.init(source, range);
    var kind_previous: PyTokenKind = .eof;

    for (0..range.end - range.start + 1) |_| {
        const token = lexer.next();
        if (token.kind == .eof) break;

        if (kind_previous == .dot) {
            if (token.is_word(&.{ .source = source, .word = "order_by" })) {
                const open = lexer.next();

                if (open.kind == .paren_open) {
                    const first = lexer.next();

                    order_state.* = if (first.kind == .paren_close) .cleared else .ordered;
                    kind_previous = first.kind;
                } else {
                    kind_previous = open.kind;
                }

                continue;
            }
        }

        kind_previous = token.kind;
    }
}

fn parse_class_bases(
    source: []const u8,
    range: ByteRange,
    facts: *ClassFacts,
    for_meta: bool,
) void {
    assert(range.start <= range.end);
    assert(range.end <= source.len);

    const open = python_text.find_top_level_py_token(source, range, .paren_open) orelse return;
    var lexer = PyLexer.init(source, .{ .end = range.end, .start = open + 1 });
    var depth: u32 = 1;
    var current: NameText = .empty;
    var invalid = false;

    for (0..range.end - range.start + 1) |_| {
        const token = lexer.next();

        switch (token.kind) {
            .eof => break,
            .brace_open, .bracket_open, .paren_open => depth += 1,
            .brace_close, .bracket_close, .paren_close => {
                depth -|= 1;

                if (depth == 0) {
                    flush_parsed_base(facts, &current, .{
                        .for_meta = for_meta,
                        .invalid = invalid,
                    });

                    break;
                }
            },
            .comma => if (depth == 1) {
                flush_parsed_base(facts, &current, .{ .for_meta = for_meta, .invalid = invalid });
                current = .empty;
                invalid = false;
            },
            .equal => if (depth == 1) {
                invalid = true;
            },
            .identifier => if (depth == 1) {
                current = current.append_segment(token.text(source)) orelse .empty;
            },
            else => {},
        }
    }
}

fn flush_parsed_base(
    facts: *ClassFacts,
    current: *const NameText,
    options: struct { for_meta: bool, invalid: bool },
) void {
    assert(current.length <= name_bytes_max);
    assert(facts.base_count <= class_base_count_max);

    if (options.invalid) return;
    if (current.length == 0) return;

    facts.add_base(current.slice(), options.for_meta);
}

fn manager_kind_of(name: []const u8) ?ManagerKind {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, name, "objects")) return .objects;
    if (std.mem.eql(u8, name, "_default_manager")) return .default;
    if (std.mem.eql(u8, name, "_base_manager")) return .base;
    return null;
}

fn is_empty_ordering_value(value: []const u8) bool {
    assert(value.len <= std.math.maxInt(u32));

    const empty_values = [_][]const u8{ "\"\"", "''", "()", "None", "[]" };

    return value.len == 0 or scan.word_in(&empty_values, value);
}

fn is_empty_paginate_value(value: []const u8) bool {
    assert(value.len <= std.math.maxInt(u32));

    const empty_values = [_][]const u8{ "0", "False", "None" };

    return value.len == 0 or scan.word_in(&empty_values, value);
}

fn unquoted_literal(text: []const u8) ?[]const u8 {
    assert(text.len <= std.math.maxInt(u32));

    if (text.len < 3) return null;
    if (!python_text.is_quote(text[0])) return null;
    if (text[text.len - 1] != text[0]) return null;
    return text[1 .. text.len - 1];
}

fn parse_model_reference_text(text: []const u8, offset: u32) ?ModelReference {
    assert(text.len <= std.math.maxInt(u32));
    assert(offset < std.math.maxInt(u32));

    if (text.len == 0) return null;

    const dot_last = std.mem.findScalarLast(u8, text, '.');
    const name = if (dot_last) |dot| text[dot + 1 ..] else text;
    if (name.len == 0) return null;
    if (!std.ascii.isUpper(name[0])) return null;

    for (text) |byte| {
        if (byte == '.') continue;
        if (!python_text.is_identifier_continue(byte)) return null;
    }

    const qual = if (dot_last) |dot| text[0..dot] else "";

    if (qual.len > 0) {
        if (qual[qual.len - 1] == '.') return null;
    }

    return .{ .name = name, .origin = .qualified_name, .qualifier = qual, .use_offset = offset };
}

fn node_token_range(context: *const Context, node: PythonView) ?TokenRange {
    assert(node.token_start() <= node.token_end());
    assert(node.token_end() <= context.tokens.len);

    const tokens = context.tokens;
    const span: TokenRange = .{ .end = node.token_end(), .start = node.token_start() };
    const start = token_in(tokens, span) orelse return null;
    const end = trim_end(tokens, .{ .end = node.token_end(), .start = start });
    if (start >= end) return null;

    return .{ .end = end, .start = start };
}

fn token_in(tokens: []const Token, range: TokenRange) ?u32 {
    assert(range.start <= range.end);
    assert(range.end <= tokens.len);

    return stream.significant_next(tokens, .{ .from = range.start, .until = range.end });
}

fn token_is_word(context: *const Context, token: Token, word: []const u8) bool {
    assert(token.end() <= context.source.len);
    assert(word.len > 0);

    if (token.kind != .identifier) return false;
    return std.mem.eql(u8, context.text(token), word);
}

fn node_is_name(context: *const Context, node: PythonView, name: []const u8) bool {
    assert(node.index() < node.node_count());
    assert(name.len > 0);

    if (node.kind() != .name_node) return false;
    return std.mem.eql(u8, node.text(context.source), name);
}

fn dotted_head(whole: []const u8) []const u8 {
    assert(whole.len > 0);
    assert(whole.len <= std.math.maxInt(u32));

    const dot = std.mem.findScalar(u8, whole, '.') orelse return scan.trim_ascii(whole);

    return scan.trim_ascii(whole[0..dot]);
}

fn dotted_tail(whole: []const u8) []const u8 {
    assert(whole.len > 0);
    assert(whole.len <= std.math.maxInt(u32));

    const dot = std.mem.findScalar(u8, whole, '.') orelse return "";

    return scan.trim_ascii(whole[dot + 1 ..]);
}

fn leaf_segment(whole: []const u8) []const u8 {
    assert(whole.len > 0);
    assert(whole.len <= std.math.maxInt(u32));

    const dot = std.mem.findScalarLast(u8, whole, '.') orelse return whole;

    return whole[dot + 1 ..];
}

fn trim_end(tokens: []const Token, range: TokenRange) u32 {
    assert(range.start <= range.end);
    assert(range.end <= tokens.len);

    var cursor = range.end;

    for (0..range.end - range.start) |_| {
        if (Token.is_significant(tokens[cursor - 1].kind)) break;

        cursor -= 1;
    }

    assert(cursor >= range.start);
    assert(cursor <= range.end);

    return cursor;
}

test {
    _ = @import("django_unordered_slice_test.zig");
}
