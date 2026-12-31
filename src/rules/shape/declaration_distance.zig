const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const javascript_distance = @import("declaration_distance_javascript.zig");
const languages = @import("../../linter.zig").languages;
const python_origins = @import("../python_origins.zig");
const scan = scylla.scan;
const shape = @import("../shape.zig");
const stream = scylla.stream;
const support = @import("../support.zig");
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const DistanceIndex = @import("declaration_distance_index.zig");
const HandOvers = @import("../hand_overs.zig");
const NamedTokens = @import("../named_tokens.zig");
const NodeRange = @import("../../linter.zig").NamePostings.Range;
const PythonView = scylla.python.View;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;
const View = scylla.View;
const Words = NamedTokens.Words;

pub const Declared = struct {
    names_end: u32,
    reads_start: u32,
    view: View,

    fn of(context: *const Context, view: View) Declared {
        assert(view.span().end() <= context.source.len);

        const span = view.span();
        const operator = operator_of(context, view);

        const declared: Declared = .{
            .names_end = names_end_of(context, view),
            .reads_start = if (operator) |held| held.end() else span.end(),
            .view = view,
        };

        assert(declared.names_end <= declared.reads_start);
        assert(declared.reads_start <= span.end());

        return declared;
    }

    pub fn names(declared: Declared, context: *const Context) Names {
        assert(declared.view.span().end() <= context.source.len);

        const held: Names = .{ .targets = declared.targets(context) };

        assert(held.targets.node >= declared.view.index());

        return held;
    }

    pub fn reads(declared: Declared, context: *const Context) []const Token {
        assert(declared.reads_start <= declared.view.span().end());

        const start = declared.reads_start;
        const end = declared.view.span().end();
        const span: Span = .{ .length = end - start, .offset = start };
        const held = stream.in_span(Token, context.front.tokens(), span);

        assert(held.len <= context.front.tokens().len);

        return held;
    }

    fn targets(declared: Declared, context: *const Context) Targets {
        assert(declared.names_end >= declared.view.span().offset);

        const start = declared.view.span().offset;

        return .of(
            context,
            declared.view,
            .{ .length = declared.names_end - start, .offset = start },
        );
    }

    pub fn unpacks(declared: Declared, context: *const Context) bool {
        assert(declared.names_end <= declared.reads_start);

        var held = declared.targets(context);
        const target = held.next() orelse return false;
        const parent = target.parent() orelse return false;

        assert(parent.index() < target.index());
        assert(target.index() >= declared.view.index());

        return parent.index() != declared.view.index();
    }
};

const Mentions = struct {
    first: u32,
    last: u32,
};

const Name = struct {
    declared: bool,
    position: u32,
};

const Names = struct {
    targets: Targets,

    pub fn next(names: *Names) ?Name {
        const context = names.targets.context;

        for (names.targets.node..context.front.node_count()) |_| {
            const target = names.targets.next() orelse return null;
            const position = name_position_of(target) orelse continue;

            assert(position < context.front.tokens().len);

            if (support.names_the_discard(context, context.front_text(position))) continue;

            return .{
                .declared = target != .zig or target.as_declaration() != null,
                .position = position,
            };
        }

        assert(names.targets.node == context.front.node_count());

        return null;
    }
};

const Part = enum {
    aside,
    pattern,
    pattern_named,
    target,
};

const PointerAccess = enum { mutable, read_only, unknown };

const Anchor = struct {
    distance: u32,
    position: u32,
};

const Edge = enum {
    first,
    last,
};

const Reach = struct {
    anchor: u32,
    distance: u32,
    scope: ?View,
    statement: View,
};

const ReadAbove = enum {
    captured,
    carried,
    none,
};

const ReceiverTail = struct {
    last: []const u8,
    parent: ?[]const u8,
};

const Region = struct {
    home: View,
    listed: bool,
    name: Span,
    span: Span,
};

pub const Site = struct {
    block: View,
    home_scope: ?u32,
    index: *DistanceIndex,
    statement: View,
};

const Spelling = enum {
    nodes,
    tokens,
};

const Targets = struct {
    context: *const Context,
    node: u32,
    region: Span,
    skipped: u32,

    fn of(context: *const Context, view: View, region: Span) Targets {
        assert(region.offset >= view.span().offset);
        assert(region.end() <= view.span().end());

        const declares_itself = view == .zig and view.as_declaration() != null;

        return .{
            .context = context,
            .node = if (declares_itself) view.index() else view.index() + 1,
            .region = region,
            .skipped = region.offset,
        };
    }

    fn next(targets: *Targets) ?View {
        const count = targets.context.front.node_count();

        assert(targets.node <= count);

        for (targets.node..count) |node| {
            const view = targets.context.view(@intCast(node));
            const span = view.span();

            if (span.offset >= targets.region.end()) break;
            if (span.offset < targets.skipped) continue;

            const part = part_of(view);
            if (part == .pattern) continue;

            if (part != .pattern_named) targets.skipped = span.end();
            if (part == .aside) continue;

            targets.node = @intCast(node + 1);

            assert(targets.node <= count);

            return view;
        }

        targets.node = count;

        return null;
    }
};

const Use = struct {
    distance: u32,
    statement: View,
};

pub const Variable = union(enum) {
    any,
    reference,
    scope: u32,
};

const Write = struct {
    deeper: bool,
    path: []const Token,
    variable: Variable,
};

const Writer = struct {
    region: Span,
    spelling: Spelling,
    variable: Variable,
};

const LaterUse = enum {
    none,
    read,
    rebinding,
};

const DeclaredSummary = struct {
    has_fresh: bool,
    split: bool,
};

const ZigWrites = struct {
    count: u32,
    writes: [call_arguments_max + 2]Write,

    fn of(context: *const Context, call: View.Call) ZigWrites {
        assert(call.view == .zig);
        assert(call.view.span().end() <= context.source.len);

        var found: ZigWrites = .{ .count = 0, .writes = undefined };

        found.push_receiver(context, call);
        found.push_target(context, call);
        found.push_arguments(context, call);

        return found;
    }

    fn slice(found: *const ZigWrites) []const Write {
        assert(found.count <= found.writes.len);

        return found.writes[0..found.count];
    }

    fn reaches(found: *const ZigWrites, context: *const Context, declared: Declared) bool {
        assert(declared.reads_start <= declared.view.span().end());

        for (found.slice()) |*write| {
            if (reads_the_path(context, declared, write)) return true;
        }

        return false;
    }

    fn push(
        found: *ZigWrites,
        context: *const Context,
        options: struct { deeper: bool, expression: View },
    ) void {
        assert(found.count < found.writes.len);
        assert(options.expression.index() < context.front.node_count());

        const path = path_of_expression(context, options.expression) orelse return;

        found.writes[found.count] = .{
            .deeper = options.deeper,
            .path = path,
            .variable = .reference,
        };

        found.count += 1;
    }

    fn push_receiver(found: *ZigWrites, context: *const Context, call: View.Call) void {
        assert(call.view.index() < context.front.node_count());
        assert(found.count == 0);

        const receiver = call.receiver() orelse return;
        const named = call.name_token() orelse return;
        if (!zig_method_mutates_receiver(context, context.front_text(named))) return;

        found.push(context, .{ .deeper = true, .expression = receiver });
    }

    fn push_target(found: *ZigWrites, context: *const Context, call: View.Call) void {
        assert(call.view.index() < context.front.node_count());
        assert(found.count <= 1);

        const named = call.name_token() orelse return;
        const name = context.front_text(named);

        const target_index: u32 = if (scan.word_in(&zig_arg0_mutators, name))
            0
        else if (scan.word_in(&zig_arg1_mutators, name))
            1
        else
            return;

        var arguments = call.arguments();

        for (0..target_index) |_| _ = arguments.next();

        const target = arguments.next() orelse return;

        found.push(context, .{ .deeper = true, .expression = target });
    }

    fn push_arguments(found: *ZigWrites, context: *const Context, call: View.Call) void {
        assert(call.view.index() < context.front.node_count());
        assert(found.count <= 2);

        var arguments = call.arguments();

        for (0..call_arguments_max) |index| {
            const argument = arguments.next() orelse break;
            const by_address = argument.zig.kind() == .address_of;

            const writes = switch (zig_parameter_access(context, call, @intCast(index))) {
                .mutable => true,
                .read_only => false,
                .unknown => by_address,
            };

            if (writes) found.push(context, .{ .deeper = !by_address, .expression = argument });
        }
    }
};

const Frame = struct {
    closing: []const u8,
    joint: []const u8,
    opening: []const u8,
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Calculate or check variables close to where/when they are used. **Don't " ++
                "introduce variables before they are needed.** Don't leave them around where " ++
                "they are not. This will reduce the probability of a POCPOU (place-of-check to " ++
                "place-of-use), a distant cousin to the infamous TOCTOU. Most bugs come down to " ++
                "a semantic gap, caused by a gap in time or space, because it's harder to check " ++
                "code that's not contained along those dimensions.\"",
        },
        .{
            .standard = "TigerStyle",
            .text = "\"Declare variables at the **smallest possible scope**, and **minimize the " ++
                "number of variables in scope**, to reduce the probability that variables are " ++
                "misused.\"",
        },
        .{
            .standard = "NASA",
            .text = "NASA P10 Rule 6: \"Data objects must be declared at the smallest possible " ++
                "level of scope.\"",
        },
    },
    .code = "TS043",
    .default_on = false,
    .description = "A binding is declared where it is used and in the block that uses it, so a " ++
        "reader holds one value at a time.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "declaration-distance",
    .severity = .information,
    .summary = "Declare a variable where it is used",
    .url = "",
};

const address_operator = "&";
const binding_words_per_iteration = [_][]const u8{ "const", "let", "using" };
const call_arguments_max: u32 = 16;
const call_openers = [_][]const u8{ "(", "::" };
const clock_suffix = "_clock";
const comparison_operators = [_][]const u8{ "!=", "!==", "<=", "==", "===", ">=" };
const deletion_word = "delete";
const fallthrough_word = "fallthrough";
const hoisted_word = "var";
const iteration_words = [_][]const u8{ "in", "of" };
const key_operators = [_][]const u8{ ":", "=" };
const loop_suffix = "_loop";
const member_builtin = "@field";
const member_operator_optional = "?.";
const member_operators = [_][]const u8{ ".", member_operator_optional };
const paren_unwrap_max: u32 = 16;
const pointer_qualifiers_max: u32 = 4;
const semantic_none: u32 = std.math.maxInt(u32);

const python_clock_functions = [_][]const u8{
    "clock_gettime",
    "clock_gettime_ns",
    "monotonic",
    "monotonic_ns",
    "perf_counter",
    "perf_counter_ns",
    "process_time",
    "process_time_ns",
    "thread_time",
    "thread_time_ns",
    "time_ns",
    "utcnow",
};

const python_clock_modules = [_][]const u8{ "date", "datetime", "time", "timezone" };

const python_extra_mutation_methods = [_][]const u8{
    "appendleft",
    "extendleft",
    "move_to_end",
    "refresh_from_db",
    "reset",
    "rotate",
    "save",
    "seek",
    "truncate",
};

const python_loop_getters = [_][]const u8{ "get_event_loop", "get_running_loop" };
const python_now_receivers = [_][]const u8{ "clock", "datetime", "time", "timezone" };
const python_today_receivers = [_][]const u8{ "date", "datetime" };
const renaming_word = "as";
const scope_depth_max: u32 = 8;
const sites_max: u32 = 16;
const step_operators = [_][]const u8{ "++", "--" };
const switch_word = "switch";
const template_hole = "${";
const timer_suffix = "_timer";

const zig_arg0_mutators = [_][]const u8{
    "@memcpy",
    "@memmove",
    "@memset",
};

const zig_arg1_mutators = [_][]const u8{
    "@atomicRmw",
    "@atomicStore",
    "@cmpxchgStrong",
    "@cmpxchgWeak",
    "copyBackwards",
    "copyForwards",
    "reverse",
    "rotate",
    "sort",
    "sortUnstable",
};

const zig_clock_functions = [_][]const u8{ "microTimestamp", "milliTimestamp", "nanoTimestamp" };
const zig_now_types = [_][]const u8{ "Clock", "Instant", "Timestamp" };

pub fn run(context: *const Context, sink: *Sink) void {
    const index = &context.indexes.?.distance_index;

    index.clear();
    measure_lists(context, index, sink);
}

fn distances_measure(context: *const Context, index: *DistanceIndex, list: View) void {
    assert(lists_statements(list));
    assert(list.span().end() <= context.source.len);

    var children = list.children();
    var distance: u32 = 0;

    for (0..children.remaining) |_| {
        const statement = children.next() orelse break;
        if (stands_between(context, statement)) distance += 1;

        distance += registrations_of(context, statement);
        index.distances[statement.index()] = distance;
    }
}

fn writes_indexed(context: *const Context, index: *DistanceIndex) *const DistanceIndex {
    assert(context.front.node_count() > 0);

    if (index.writes.is_settled()) return index;

    for (1..context.front.node_count()) |node| {
        const view = context.view(@intCast(node));

        if (view.as_call()) |call| call_writes_push(context, index, call);

        const writer = writer_of(context, &.{ .block = null, .view = view }) orelse continue;

        switch (writer.spelling) {
            .nodes => targets_push(context, index, view, writer),
            .tokens => names_push(context, index, view, writer),
        }
    }

    index.writes.settle();

    return index;
}

fn call_writes_push(context: *const Context, index: *DistanceIndex, call: View.Call) void {
    assert(call.view.category() == .call);
    assert(call.view.span().end() <= context.source.len);

    switch (call.view) {
        .javascript => javascript_distance.call_writes_push(context, index, call),
        .python => {
            const path = python_mutated_path(context, call.view) orelse return;

            index.writes.push(context.text(path[0]), call.view.index());
        },
        .zig => {
            const writes: ZigWrites = .of(context, call);

            for (writes.slice()) |*write| {
                index.writes.push(context.text(write.path[0]), call.view.index());
            }
        },
        .go, .odin, .rust => {},
    }
}

fn targets_push(
    context: *const Context,
    index: *DistanceIndex,
    view: View,
    writer: Writer,
) void {
    assert(writer.spelling == .nodes);
    assert(writer.region.end() <= view.span().end());

    var targets: Targets = .of(context, view, writer.region);

    for (targets.node..context.front.node_count()) |_| {
        const target = targets.next() orelse return;

        if (target == .javascript) {
            javascript_distance.target_push(context, index, .{ .target = target, .view = view });

            continue;
        }

        const spelled = context.front.tokens()[target.token_start()..target.token_end()];
        if (spelled.len == 0) continue;

        const tokens = written_by_a_builtin(context, spelled);
        const built_in = names_a_builtin(context, tokens[0]);

        for (tokens) |token| {
            if (!opens_a_path(context, token)) continue;

            index.writes.push(context.text(token), view.index());

            if (!built_in) break;
        }
    }
}

fn names_push(context: *const Context, index: *DistanceIndex, view: View, writer: Writer) void {
    assert(writer.spelling == .tokens);
    assert(writer.region.end() <= view.span().end());

    var own = view.positions();

    for (0..own.remaining) |_| {
        const token = context.front_token(own.next() orelse return);
        if (token.kind != .identifier) continue;
        if (!writer.region.contains(token.offset)) continue;

        index.writes.push(context.text(token), view.index());
    }
}

fn measure_lists(context: *const Context, index: *DistanceIndex, sink: *Sink) void {
    assert(context.source.len <= std.math.maxInt(u32));
    assert(!index.writes.is_settled());

    for ([_]View.Category{ .block, .branch, .file }) |category| {
        var lists = context.views(category);

        for (0..lists.remaining) |_| {
            const list = lists.next() orelse break;

            assert(list.category() == category);

            if (lists_statements(list)) measure_list(context, index, sink, list);
        }
    }
}

fn measure_list(context: *const Context, index: *DistanceIndex, sink: *Sink, list: View) void {
    assert(lists_statements(list));
    assert(list.span().end() <= context.source.len);

    const home_scope = if (list == .python)
        context.scopes().first(scope_above_list(list))
    else
        null;

    var children = list.children();

    distances_measure(context, index, list);

    for (0..children.remaining) |_| {
        const statement = children.next() orelse return;

        assert(statement.index() > list.index());

        measure_statement(
            context,
            sink,
            .{
                .block = list,
                .home_scope = home_scope,
                .index = index,
                .statement = statement,
            },
        );
    }
}

fn lists_statements(view: View) bool {
    assert(view.index() < view.node_count());

    switch (view.category()) {
        .block => {},
        .branch => return is_an_open_arm(view),
        .file => return view == .python or view == .javascript,
        else => return false,
    }

    const parent = view.parent() orelse return true;

    assert(parent.index() < view.index());

    return switch (parent.category()) {
        .file => view == .python or javascript_distance.is_statement_block(view),
        .@"struct" => view == .python,
        else => true,
    };
}

fn is_an_open_arm(view: View) bool {
    assert(view.index() < view.node_count());

    return switch (view) {
        .javascript => |held| switch (held.kind()) {
            .switch_case, .switch_default => true,
            else => false,
        },
        .odin => |held| held.kind() == .switch_case,
        .go, .python, .rust, .zig => false,
    };
}

fn scope_above_list(list: View) u32 {
    assert(list == .python);
    assert(list.index() < list.node_count());

    switch (list.category()) {
        .file, .function, .lambda, .@"struct" => return list.index(),
        else => {},
    }

    return scope_above(list);
}

fn measure_statement(context: *const Context, sink: *Sink, site: Site) void {
    assert(site.statement.index() > site.block.index());
    assert(site.statement.span().end() <= context.source.len);

    if (javascript_distance.is_ambient_declaration(site.statement)) return;
    if (measure_members(context, sink, site)) return;
    if (!declares_names(site.statement)) return;

    measure_declaration(context, sink, site, site.statement);
}

fn measure_members(context: *const Context, sink: *Sink, site: Site) bool {
    assert(site.statement.span().end() <= context.source.len);

    const holder = javascript_distance.exported_declaration(site.statement) orelse site.statement;
    if (holder.category() != .declaration) return false;
    if (javascript_distance.is_ambient_declaration(holder)) return false;

    var measured = false;
    var members = holder.children_of(.declaration);

    for (0..members.remaining) |_| {
        const member = members.next() orelse break;

        assert(member.index() > holder.index());

        if (member.as_declaration() != null) {
            measure_declaration(context, sink, site, member);

            measured = true;

            continue;
        }

        var specifications = member.children_of(.declaration);

        for (0..specifications.remaining) |_| {
            const specification = specifications.next() orelse break;
            if (specification.as_declaration() == null) continue;

            measure_declaration(context, sink, site, specification);

            measured = true;
        }
    }

    return measured;
}

fn declares_names(statement: View) bool {
    assert(statement.index() < statement.node_count());

    if (statement.as_declaration() != null) return true;
    if (statement != .zig) return false;
    if (statement.category() != .assignment) return false;
    return statement.holds(.declaration);
}

fn measure_declaration(context: *const Context, sink: *Sink, site: Site, view: View) void {
    assert(view.index() >= site.statement.index());
    assert(view.span().end() <= site.statement.span().end());

    const declared: Declared = .of(context, view);
    if (declaration_is_exempt(context, view)) return;

    const reach = reach_of(context, site, declared) orelse return;
    const allowed = context.settings.thresholds.declaration_distance_max;

    if (reach.scope == null) {
        if (reach.distance <= allowed) return;
    }

    if (holds_a_literal(context, declared)) return;
    if (reads_a_clock(context, declared)) return;
    if (python_rebinds_before_a_read(context, site, declared)) return;

    const used = reach.statement.index();
    if (writes_a_read(context, site, declared, .{ .first = view.index(), .limit = used })) return;

    const above = read_above(context, site, declared);
    if (above == .captured) return;

    if (reach.scope) |scope| {
        if (above == .none) {
            if (moves_into(context, site, declared, .{ .scope = scope, .used = used })) {
                report_the_scope(context, sink, site, declared, scope);

                return;
            }
        }
    }

    if (reach.distance <= allowed) return;

    report_a_distance(context, sink, .{ .distance = reach.distance, .named = reach.anchor });
}

fn python_rebinds_before_a_read(context: *const Context, site: Site, declared: Declared) bool {
    assert(declared.view.index() >= site.statement.index());
    assert(site.statement.span().end() <= context.source.len);

    const semantic = switch (context.front.bindings()) {
        .python => |held| held,
        else => return false,
    };

    const home_scope = site.home_scope orelse return false;
    const flow = if (context.front.tables.python.flow) |*held| held else return false;
    var names = declared.names(context);
    var rebound = false;

    for (0..context.front.node_count()) |_| {
        const name = names.next() orelse break;

        switch (python_later_use(context, semantic, flow, &.{
            .home_scope = home_scope,
            .name = context.front_token(name.position).span(),
        })) {
            .none => {},
            .read => return false,
            .rebinding => rebound = true,
        }
    }

    return rebound;
}

fn python_later_use(
    context: *const Context,
    semantic: *const scylla.python.Semantic,
    flow: *const scylla.python.Flow,
    options: *const struct { home_scope: u32, name: Span },
) LaterUse {
    assert(options.name.length > 0);
    assert(options.home_scope < semantic.scope_count());

    const declared = options.name.offset;
    var found: LaterUse = .none;

    var binding = semantic.binding_newest(
        options.home_scope,
        &.{ .name = context.mangled_text(options.name), .source = context.source },
    ) orelse return .read;

    for (0..semantic.count() + 1) |_| {
        const held = semantic.at(binding);

        if (held.name.offset > declared) {
            if (held.kind != .deletion) found = .rebinding;
        }

        var next = semantic.reference_first_of(binding);

        for (0..semantic.reference_count() + 1) |_| {
            const index = next orelse break;
            if (python_reads_the_site(context, semantic, flow, .{
                .declared = declared,
                .reference = index,
            })) return .read;

            next = semantic.reference_next_of(index);
        }

        if (held.name_previous == semantic_none) return found;

        binding = held.name_previous;
    }

    return found;
}

fn python_reads_the_site(
    context: *const Context,
    semantic: *const scylla.python.Semantic,
    flow: *const scylla.python.Flow,
    options: struct { declared: u32, reference: u32 },
) bool {
    assert(options.declared < context.source.len);
    assert(options.reference < semantic.reference_count());

    const reference = semantic.reference_at(options.reference);
    if (reference.name.offset == options.declared) return false;
    if (flow.is_deferred(semantic, options.reference)) return true;
    if (reference.context != .load) return true;

    var sites: [sites_max]u32 = undefined;
    const reaching = flow.sites_reaching(semantic, options.reference, &sites);
    if (reaching.len == 0) return true;
    if (reaching.len == sites.len) return true;

    for (reaching) |position| {
        const node = flow.sites.get(position).node;
        if (node >= context.front.node_count()) return true;
        if (context.view(node).span().offset == options.declared) return true;
    }

    return false;
}

fn moves_into(
    context: *const Context,
    site: Site,
    declared: Declared,
    options: struct { scope: View, used: u32 },
) bool {
    assert(options.used > site.statement.index());
    assert(options.used <= options.scope.index());

    const limit = options.scope.index();

    if (initializes_late(context, site.statement)) return false;
    if (outlives_the_block(context, declared, options.scope)) return false;
    if (caught_by_try(context, declared, options.scope)) return false;
    return !writes_a_read(context, site, declared, .{ .first = options.used, .limit = limit });
}

fn caught_by_try(context: *const Context, declared: Declared, scope: View) bool {
    assert(scope.index() > declared.view.index());
    assert(declared.reads_start <= declared.view.span().end());

    if (!is_python_try_body(scope)) return false;
    return python_value_may_raise(context, declared);
}

fn is_python_try_body(scope: View) bool {
    assert(scope.index() < scope.node_count());

    const held = switch (scope) {
        .python => |view| view,
        .go, .javascript, .odin, .rust, .zig => return false,
    };

    if (held.kind() != .block) return false;

    const parent = held.parent() orelse return false;

    assert(parent.index() < held.index());

    return switch (parent.kind()) {
        .@"try", .try_star => true,
        else => false,
    };
}

fn python_value_may_raise(context: *const Context, declared: Declared) bool {
    assert(declared.view == .python);
    assert(declared.reads_start <= declared.view.span().end());

    const end = declared.view.span().end();

    for (declared.view.index() + 1..context.front.node_count()) |node| {
        const view = context.view(@intCast(node));
        const offset = view.span().offset;
        if (offset >= end) return false;
        if (offset < declared.reads_start) continue;

        switch (view.python.kind()) {
            .await, .call, .subscript => return true,
            else => {},
        }
    }

    return false;
}

fn read_above(context: *const Context, site: Site, declared: Declared) ReadAbove {
    assert(declared.view.index() >= site.statement.index());

    switch (site.statement) {
        .javascript, .python => {},
        .go, .odin, .rust, .zig => return .none,
    }

    const home = home_of(context, site);
    const start = home.span().offset;
    const end = site.statement.span().offset;
    var found: ReadAbove = .none;
    var names = declared.names(context);

    assert(start <= end);
    assert(end <= context.source.len);

    if (site.statement == .python) {
        if (site.home_scope) |home_scope| {
            return python_read_above(context, site, declared, home_scope);
        }
    }

    const above: Span = .{ .length = end - start, .offset = start };

    for (0..context.front.node_count()) |_| {
        const name = names.next() orelse break;
        var tokens = context.identifiers(context.front_text(name.position), above);

        for (0..tokens.rows.len) |_| {
            const token = context.tokens[tokens.next() orelse break];
            if (token.kind != .identifier) continue;

            switch (reader_of(context, site, home, token)) {
                .captured => return .captured,
                .carried => found = .carried,
                .none => {},
            }
        }
    }

    return found;
}

fn python_read_above(
    context: *const Context,
    site: Site,
    declared: Declared,
    home_scope: u32,
) ReadAbove {
    assert(site.statement == .python);
    assert(declared.view.span().end() <= context.source.len);
    assert(home_scope < context.front.bindings().scope_count());

    const bindings = context.front.bindings();
    if (bindings != .python) return .none;

    const semantic = bindings.python;
    const statement = site.statement.span().offset;
    const home = home_of(context, site);
    var found: ReadAbove = .none;
    var names = declared.names(context);

    for (0..context.front.node_count()) |_| {
        const name = names.next() orelse break;
        const spelled = context.front_token(name.position).span();

        var binding = semantic.binding_newest(
            home_scope,
            &.{ .name = context.mangled_text(spelled), .source = context.source },
        ) orelse continue;

        for (0..semantic.count() + 1) |_| {
            const held = semantic.at(binding);
            var references = semantic.references_of(binding);

            for (0..semantic.reference_count() + 1) |_| {
                const reference = references.next() orelse break;
                if (reference.context != .load) continue;
                if (reference.name.offset >= statement) continue;

                switch (python_reader_of(context, site, home, &.{
                    .bound = bindings.at(binding),
                    .reference = .{
                        .is_store = false,
                        .name = reference.name,
                        .node = reference.node,
                        .resolution = .{ .bound = binding },
                        .scope = reference.scope,
                    },
                })) {
                    .captured => return .captured,
                    .carried => found = .carried,
                    .none => {},
                }
            }

            if (held.name_previous == semantic_none) break;

            binding = held.name_previous;
        }
    }

    return found;
}

fn python_reader_of(
    context: *const Context,
    site: Site,
    home: View,
    options: *const struct {
        bound: scylla.Front.Bindings.Binding,
        reference: scylla.Front.Bindings.Reference,
    },
) ReadAbove {
    assert(home.index() <= site.block.index());

    const statement = site.statement.span().offset;

    if (crosses_a_function(context, .{
        .inner = options.reference.scope,
        .outer = options.bound.scope,
    })) return .captured;

    var owners = context.view(options.reference.node).ancestors();

    for (0..owners.remaining) |_| {
        const owner = owners.next() orelse return .none;
        if (owner.index() <= home.index()) return .none;
        if (owner.category() != .loop) continue;
        if (!owner.span().contains(statement)) continue;
        if (is_stored_within(context, owner, options.bound, options.reference.name.offset)) {
            return .none;
        }

        return .carried;
    }

    return .none;
}

pub fn home_of(context: *const Context, site: Site) View {
    assert(site.statement.index() > site.block.index());

    const home = switch (site.statement) {
        .go, .odin, .rust, .zig => site.block,
        .javascript => if (javascript_distance.is_variable_statement(site.statement))
            context.view(scope_above(site.statement))
        else
            site.statement.ancestor_of(.block) orelse site.block,
        .python => context.view(scope_above(site.statement)),
    };

    assert(home.index() <= site.block.index());

    return home;
}

fn reader_of(context: *const Context, site: Site, home: View, token: Token) ReadAbove {
    assert(home.index() <= site.block.index());
    assert(token.kind == .identifier);

    const bindings = context.front.bindings();
    const statement = site.statement.span().offset;

    assert(token.offset < statement);

    const index = bindings.reference_bound_named(token.span()) orelse return .none;
    const reference = bindings.reference_at(index);
    if (reference.is_store) return .none;

    const bound = bindings.at(reference.resolution.bound);
    if (bindings.scope_at(bound.scope).node != home.index()) return .none;

    if (crosses_a_function(context, .{
        .inner = reference.scope,
        .outer = bound.scope,
    })) return .captured;

    var owners = context.view(reference.node).ancestors();

    for (0..owners.remaining) |_| {
        const owner = owners.next() orelse return .none;
        if (owner.index() <= home.index()) return .none;
        if (owner.category() != .loop) continue;
        if (!owner.span().contains(statement)) continue;
        if (is_stored_within(context, owner, bound, token.offset)) return .none;
        return .carried;
    }

    return .none;
}

fn crosses_a_function(
    context: *const Context,
    options: struct { inner: u32, outer: u32 },
) bool {
    const bindings = context.front.bindings();

    assert(options.inner < bindings.scope_count());
    assert(options.outer < bindings.scope_count());

    var scope = options.inner;

    for (0..bindings.scope_count()) |_| {
        if (scope == options.outer) return false;

        const held = bindings.scope_at(scope);
        if (held.class == .function) return true;

        scope = held.parent orelse return false;
    }

    return false;
}

fn is_stored_within(
    context: *const Context,
    loop: View,
    bound: scylla.Front.Bindings.Binding,
    read: u32,
) bool {
    assert(loop.category() == .loop);
    assert(read <= context.source.len);

    if (bound.name.offset < loop.span().offset) return false;
    if (bound.name.offset >= read) return false;

    const list = context.view(bound.node).ancestor_of(.block) orelse return true;

    return list.span().contains(read);
}

fn initializes_late(context: *const Context, statement: View) bool {
    assert(statement.parent() != null);
    assert(statement.span().end() <= context.source.len);

    if (statement != .rust) return false;
    if (statement.as_declaration() == null) return false;
    return operator_of(context, statement) == null;
}

fn outlives_the_block(context: *const Context, declared: Declared, scope: View) bool {
    assert(scope.index() > declared.view.index());
    assert(scope.span().end() <= context.source.len);

    const end = scope.span().end();
    var stored: ?Span = null;

    switch (scope) {
        .odin, .rust, .zig => {},
        .go, .javascript, .python => return false,
    }

    for (scope.index() + 1..context.front.node_count()) |node| {
        const view = context.view(@intCast(node));
        const offset = view.span().offset;
        if (offset >= end) return false;

        if (stored_outside(context, &.{ .scope = scope, .view = view })) |value| stored = value;

        const value = stored orelse continue;
        if (!value.contains(offset)) continue;
        if (!takes_an_address(context, view)) continue;
        if (opens_with_the_binding(context, declared, view)) return true;
    }

    return false;
}

fn stored_outside(
    context: *const Context,
    options: *const struct { scope: View, view: View },
) ?Span {
    assert(options.view.index() > options.scope.index());
    assert(options.view.span().end() <= context.source.len);

    if (options.view.category() != .assignment) return null;
    if (options.view.as_declaration() != null) return null;

    const operator = operator_of(context, options.view) orelse return null;
    const target = context.front_token(options.view.token_start());
    if (support.names_the_discard(context, context.text(target))) return null;

    if (scope_of_name(context, target)) |held| {
        if (context.front.bindings().scope_at(held).node >= options.scope.index()) return null;
    }

    return .{ .length = options.view.span().end() - operator.end(), .offset = operator.end() };
}

fn takes_an_address(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);

    return switch (view) {
        .odin => |held| switch (held.kind()) {
            .slice_expression => true,
            .unary_expression => std.mem.eql(
                u8,
                context.front_text(view.token_start()),
                address_operator,
            ),
            else => false,
        },
        .rust => |held| held.kind() == .expr_reference,
        .zig => |held| switch (held.kind()) {
            .address_of, .slice => true,
            else => false,
        },
        .go, .javascript, .python => false,
    };
}

fn opens_with_the_binding(context: *const Context, declared: Declared, view: View) bool {
    assert(view.index() > declared.view.index());

    const tokens = context.front.tokens()[view.token_start()..view.token_end()];
    var names = declared.names(context);

    assert(tokens.len <= context.front.tokens().len);

    const root = for (tokens) |token| {
        if (opens_a_path(context, token)) break context.text(token);
    } else return false;

    assert(root.len > 0);

    for (0..context.front.node_count()) |_| {
        const name = names.next() orelse return false;
        if (std.mem.eql(u8, context.front_text(name.position), root)) return true;
    }

    return false;
}

fn declaration_is_exempt(context: *const Context, view: View) bool {
    assert(view.span().end() <= context.source.len);
    assert(view.index() < view.node_count());

    if (holds_a_body(context, view)) return true;
    return holds_a_type(view);
}

fn name_is_exempt(context: *const Context, name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= context.source.len);

    if (names_a_constant(name)) return true;
    if (support.names_the_data_model(context, name)) return true;
    return shape.names_a_type(context, name);
}

fn holds_a_type(view: View) bool {
    assert(view.index() < view.node_count());

    const declaration = view.as_declaration() orelse return false;
    const value = declaration.value() orelse return false;

    assert(value.index() > view.index());

    const inner = if (view == .javascript) javascript_distance.unwrap_value(value) else value;

    return inner.category() == .@"struct";
}

fn declared_summary(context: *const Context, site: Site, declared: Declared) DeclaredSummary {
    assert(declared.view.index() >= site.statement.index());
    assert(declared.view.span().end() <= context.source.len);

    var names = declared.names(context);
    var summary: DeclaredSummary = .{ .has_fresh = false, .split = false };

    for (0..context.front.node_count()) |_| {
        const name = names.next() orelse break;
        const text = context.front_text(name.position);
        const rebinds = python_rebinds_earlier(context, site, name.position, text);
        const is_declared = name.declared and !rebinds;

        if (rebinds) summary.split = true;

        if (is_declared) {
            if (!name_is_exempt(context, text)) summary.has_fresh = true;
        }
    }

    return summary;
}

fn reach_of(context: *const Context, site: Site, declared: Declared) ?Reach {
    assert(declared.view.index() >= site.statement.index());

    const summary = declared_summary(context, site, declared);
    if (!summary.has_fresh) return null;

    var names = declared.names(context);
    var anchor: ?Anchor = null;
    var nearest: ?Use = null;
    var shared: ?View = null;
    var split = summary.split;

    for (0..context.front.node_count()) |_| {
        const name = names.next() orelse break;
        const spelled = context.front_token(name.position).span();
        const text = context.span_text(spelled);
        const rebinds = python_rebinds_earlier(context, site, name.position, text);
        const is_declared = name.declared and !rebinds;
        const use = use_first(context, site, declared, spelled) orelse continue;

        assert(use.distance > 0);

        if (names_an_outer_variable(context, site, use.statement, spelled)) return null;

        const renamed = is_declared and !name_is_exempt(context, text);

        if (renamed) {
            const nearer_anchor = if (anchor) |held| use.distance < held.distance else true;

            if (nearer_anchor) anchor = .{ .distance = use.distance, .position = name.position };
        }

        const nearer = if (nearest) |held| use.distance < held.distance else true;

        if (nearer) nearest = use;
        if (split) continue;

        const scope = scope_of_use(context, site, declared, use, spelled) orelse {
            split = true;

            continue;
        };

        if (shared) |held| {
            if (held.index() != scope.index()) split = true;
        } else {
            shared = scope;
        }
    }

    const use = nearest orelse return null;
    const anchored = anchor orelse return null;

    assert(use.statement.index() >= site.statement.index());

    return .{
        .anchor = anchored.position,
        .distance = use.distance,
        .scope = if (split) null else shared,
        .statement = use.statement,
    };
}

fn python_rebinds_earlier(
    context: *const Context,
    site: Site,
    position: u32,
    text: []const u8,
) bool {
    assert(position < context.front.tokens().len);
    assert(text.len > 0);

    if (site.statement != .python) return false;

    const home_scope = site.home_scope orelse return false;
    const bindings = context.front.bindings();
    if (bindings != .python) return false;

    const semantic = bindings.python;
    const span = context.front_token(position).span();
    const binding = binding_at(context, home_scope, span) orelse return false;
    var previous = semantic.at(binding).name_previous;

    for (0..semantic.count() + 1) |_| {
        if (previous == semantic_none) return false;

        const held = semantic.at(previous);

        if (held.kind.binds()) {
            if (held.name.offset < span.offset) return true;
        }

        previous = held.name_previous;
    }

    return false;
}

fn names_an_outer_variable(
    context: *const Context,
    site: Site,
    used: View,
    name: Span,
) bool {
    assert(used.index() >= site.statement.index());
    assert(name.length > 0);

    if (site.statement != .python) return false;

    const home = home_of(context, site);
    if (home.index() == 0) return false;

    if (python_scope_of(context, site)) |home_scope| {
        return python_names_an_outer_variable(context, home_scope, &.{
            .name = name,
            .used = used.span(),
        });
    }

    var tokens = context.identifiers(context.span_text(name), used.span());

    for (0..tokens.rows.len) |_| {
        const token = context.tokens[tokens.next() orelse break];
        if (token.kind != .identifier) continue;

        const scope = scope_of_name(context, token) orelse continue;
        if (context.front.bindings().scope_at(scope).node < home.index()) return true;
    }

    return false;
}

fn python_names_an_outer_variable(
    context: *const Context,
    home_scope: u32,
    options: *const struct { name: Span, used: Span },
) bool {
    const bindings = context.front.bindings();

    assert(home_scope < bindings.scope_count());
    assert(options.name.length > 0);
    assert(options.used.end() <= context.source.len);

    const mangled = context.mangled_text(options.name);
    const mentions = context.mentions();
    var outer = bindings.scope_at(home_scope).parent;

    for (0..bindings.scope_count()) |_| {
        const scope = outer orelse return false;
        const newest = bindings.binding_newest(
            scope,
            &.{ .name = mangled, .source = context.source },
        );

        if (newest) |held| {
            if (mentions.is_named_in(held, options.used)) return true;
        }

        outer = bindings.scope_at(scope).parent;
    }

    return false;
}

fn binding_at(context: *const Context, scope: u32, name: Span) ?u32 {
    const bindings = context.front.bindings();

    assert(scope < bindings.scope_count());
    assert(name.end() <= context.source.len);

    var candidates = context.names().bindings_at(name.offset);

    for (0..bindings.count()) |_| {
        const index = candidates.next() orelse return null;
        const held = bindings.at(index);
        if (held.name.offset != name.offset) continue;
        if (held.name.length != name.length) continue;
        if (held.scope == scope) return index;
    }

    return null;
}

fn scope_of_use(
    context: *const Context,
    site: Site,
    declared: Declared,
    use: Use,
    name: Span,
) ?View {
    assert(use.statement.index() >= site.statement.index());
    assert(name.length > 0);
    assert(declared.view.span().end() <= context.source.len);

    if (use.statement.index() == site.statement.index()) return null;
    return confined_to_a_block(context, site, declared, name);
}

fn report_the_scope(
    context: *const Context,
    sink: *Sink,
    site: Site,
    declared: Declared,
    scope: View,
) void {
    assert(scope.index() > site.block.index());
    assert(declared.view.span().end() <= context.source.len);

    var names = declared.names(context);

    for (0..context.front.node_count()) |_| {
        const name = names.next() orelse return;
        if (!name.declared) continue;

        const spelled = context.front_token(name.position).span();
        const text = context.span_text(spelled);
        if (python_rebinds_earlier(context, site, name.position, text)) continue;
        if (name_is_exempt(context, text)) continue;
        if (use_first(context, site, declared, spelled) == null) continue;

        report_a_scope(context, sink, name.position, scope);
    }
}

fn report_a_scope(context: *const Context, sink: *Sink, named: u32, scope: View) void {
    assert(scope.span().end() <= context.source.len);

    const line = context.line_of(scope_open_offset(context, scope)) + 1;

    assert(line >= 1);
    assert(named < context.front.tokens().len);

    sink.report_formatted(
        context.front_token(named).span(),
        "the binding is used only inside the block that opens on line {d}; declare it inside " ++
            "that block",
        .{line},
    );
}

fn scope_open_offset(context: *const Context, scope: View) u32 {
    assert(scope.span().end() <= context.source.len);
    assert(scope.index() < context.front.node_count());

    if (scope != .python) return scope.span().offset;
    if (scope.python.kind() != .block) return scope.span().offset;

    const parent = scope.parent() orelse return scope.span().offset;
    const limit = scope.span().offset;
    var found: ?u32 = null;
    var own = parent.positions();

    for (0..own.remaining) |_| {
        const position = own.next() orelse break;
        const token = context.front_token(position);
        if (token.offset > limit) break;
        if (token.is_punctuation(.colon)) found = token.offset;
    }

    return found orelse parent.span().offset;
}

fn report_a_distance(
    context: *const Context,
    sink: *Sink,
    options: struct { distance: u32, named: u32 },
) void {
    const allowed = context.settings.thresholds.declaration_distance_max;

    assert(options.distance > allowed);
    assert(options.named < context.front.tokens().len);

    sink.report_formatted(
        context.front_token(options.named).span(),
        "the binding is declared {d} statements before it is used, not counting declarations, " ++
            "over the {d} allowed",
        .{ options.distance, allowed },
    );
}

fn operator_of(context: *const Context, view: View) ?Token {
    assert(view.index() < view.node_count());

    var found: ?Token = null;
    var own = view.positions();

    for (0..own.remaining) |_| {
        const position = own.next() orelse break;
        const token = context.front_token(position);
        if (assigns(context, token)) found = token;
    }

    if (found) |token| assert(token.end() <= view.span().end());

    return found;
}

fn assigns(context: *const Context, token: Token) bool {
    if (token.kind != .punctuation) return false;
    if (token.is_punctuation(.assign_declare)) return true;

    const text = context.text(token);

    assert(text.len > 0);
    assert(text.len == token.length);

    if (scan.word_in(&step_operators, text)) return true;
    if (text[text.len - 1] != '=') return false;
    return !scan.word_in(&comparison_operators, text);
}

fn names_end_of(context: *const Context, view: View) u32 {
    assert(view.span().end() <= context.source.len);

    const span = view.span();
    var end = span.end();
    var own = view.positions();

    for (0..own.remaining) |_| {
        const position = own.next() orelse break;
        const token = context.front_token(position);

        assert(token.offset >= span.offset);

        if (assigns(context, token)) {
            end = token.offset;

            continue;
        }

        if (!token.is_punctuation(.colon)) continue;

        end = @min(end, token.offset);

        break;
    }

    if (!context.conventions.declarations_spell_types_after_names) return end;
    if (view.as_declaration() == null) return end;
    return @min(end, names_listed_end(context, span) orelse end);
}

fn names_listed_end(context: *const Context, span: Span) ?u32 {
    assert(span.end() <= context.source.len);

    const tokens = context.tokens_in(span);
    var expecting_a_name = true;

    assert(tokens.len <= context.tokens.len);

    for (tokens, 0..) |token, index| {
        switch (token.kind) {
            .comment, .keyword, .newline => continue,
            else => {},
        }

        if (expecting_a_name) {
            if (token.kind == .identifier) {
                const after = index + 1;
                const continued = after < tokens.len and tokens[after].is_punctuation(.comma);
                if (!continued) return token.end();

                expecting_a_name = false;

                continue;
            }
        }

        if (token.is_punctuation(.comma)) {
            expecting_a_name = true;

            continue;
        }

        assert(token.offset >= span.offset);

        return token.offset;
    }

    return null;
}

fn part_of(view: View) Part {
    assert(view.index() < view.node_count());

    if (stands_aside(view)) return .aside;

    return switch (view) {
        .go, .odin, .zig => .target,
        .javascript => |held| switch (held.kind()) {
            .array_pattern,
            .assignment_pattern,
            .object_assignment_pattern,
            .object_pattern,
            .pair_pattern,
            .parenthesized_expression,
            .rest_pattern,
            => .pattern,
            else => .target,
        },
        .python => |held| switch (held.kind()) {
            .list, .parenthesized, .starred, .tuple => .pattern,
            else => .target,
        },
        .rust => |held| switch (held.kind()) {
            .expr_array,
            .expr_call,
            .expr_paren,
            .expr_struct,
            .expr_tuple,
            .field_pat,
            .field_value,
            .pat_or,
            .pat_paren,
            .pat_reference,
            .pat_slice,
            .pat_struct,
            .pat_tuple,
            .pat_tuple_struct,
            .pat_type,
            => .pattern,
            .pat_ident => .pattern_named,
            else => .target,
        },
    };
}

fn stands_aside(view: View) bool {
    assert(view.index() < view.node_count());

    const parent = view.parent() orelse return false;
    const first = parent.child_first() orelse return false;
    const leads = first.index() == view.index();

    assert(parent.index() < view.index());
    assert(first.index() <= view.index());

    return switch (view) {
        .go, .odin, .python, .zig => false,
        .javascript => switch (parent.javascript.kind()) {
            .assignment_pattern, .object_assignment_pattern, .variable_declarator => !leads,
            .pair_pattern => leads,
            else => false,
        },
        .rust => |held| switch (held.kind()) {
            .ident => parent.category() != .declaration,
            .path => true,
            else => view.category() == .type,
        },
    };
}

fn name_position_of(target: View) ?u32 {
    assert(target.index() < target.node_count());

    if (target.as_declaration()) |declaration| return declaration.name_token();
    if (target.category() != .name) return null;

    const inner = target.name_token();
    if (inner) |position| return position;

    var own = target.positions();

    assert(own.remaining <= target.token_end());

    return own.next();
}

fn holds_a_literal(context: *const Context, declared: Declared) bool {
    if (!binds_constants(context, declared)) return false;
    if (declared.view == .javascript) return javascript_distance.holds_a_literal(context, declared);

    const end = declared.view.span().end();

    assert(end <= context.source.len);
    assert(declared.reads_start <= end);

    const tokens = context.tokens_in(.{
        .length = end - declared.reads_start,
        .offset = declared.reads_start,
    });

    if (tokens.len == 0) return false;

    for (tokens, 0..) |token, index| {
        const text = context.text(token);

        switch (token.kind) {
            .block_end, .block_start, .comment, .newline, .number => continue,
            .string => if (std.mem.startsWith(u8, text, template_hole)) return false,
            .punctuation => if (token.is_punctuation(.paren_open)) return false,
            .keyword => if (!token.is_keyword(.constant)) return false,
            .identifier => {
                if (support.is_literal_constant(text)) continue;
                if (support.is_primitive_type(context, text)) continue;
                if (support.names_the_discard(context, text)) continue;
                if (token_is_dot_previous(tokens, index)) continue;
                if (is_zig_literal_type_name(context, tokens, index)) continue;
                return false;
            },
        }
    }

    return true;
}

fn token_is_dot_previous(tokens: []const Token, index: usize) bool {
    assert(index < tokens.len);

    var cursor = index;

    for (0..index) |_| {
        cursor -= 1;

        const kind = tokens[cursor].kind;
        if (kind == .comment) continue;
        if (kind == .newline) continue;

        assert(cursor < index);

        return tokens[cursor].is_punctuation(.dot);
    }

    return false;
}

fn is_zig_literal_type_name(context: *const Context, tokens: []const Token, index: usize) bool {
    assert(index < tokens.len);

    if (context.front.language != .zig) return false;

    const next = next_significant_token(tokens, index + 1) orelse return false;
    const token = tokens[index];
    const text = context.text(token);

    assert(text.len > 0);

    if (next.kind == .block_start) return !is_zig_variable_binding(context, token);
    if (!next.is_punctuation(.dot)) return false;
    if (!shape.names_a_type(context, text)) return false;
    if (names_a_constant(text)) return false;
    return !is_zig_variable_binding(context, token);
}

fn next_significant_token(tokens: []const Token, start: usize) ?Token {
    assert(start <= tokens.len);

    for (tokens[start..]) |token| {
        if (token.kind == .comment) continue;
        if (token.kind == .newline) continue;

        assert(token.length <= std.math.maxInt(u32) - token.offset);

        return token;
    }

    return null;
}

fn is_zig_variable_binding(context: *const Context, token: Token) bool {
    assert(context.front.language == .zig);
    assert(token.end() <= context.source.len);

    const index = shape.binding_of(context, token.span()) orelse return false;
    const binding = context.front.bindings().at(index);
    if (binding.class == .parameter) return true;
    if (binding.node >= context.front.node_count()) return false;

    const declaration = context.view(binding.node).as_declaration() orelse return false;

    return declaration.is_mutable();
}

fn binds_constants(context: *const Context, declared: Declared) bool {
    assert(declared.view.span().end() <= context.source.len);

    if (declared.view.as_declaration()) |declaration| return declaration.is_constant();

    var targets = declared.targets(context);

    assert(targets.node > declared.view.index());

    for (0..context.front.node_count()) |_| {
        const target = targets.next() orelse return true;
        const declaration = target.as_declaration() orelse return false;
        if (!declaration.is_constant()) return false;
    }

    return true;
}

fn reads_a_clock(context: *const Context, declared: Declared) bool {
    assert(declared.reads_start <= declared.view.span().end());
    assert(declared.view.span().end() <= context.source.len);

    switch (declared.view) {
        .javascript, .python, .zig => {},
        .go, .odin, .rust => return false,
    }

    const end = declared.view.span().end();
    if (declared.reads_start >= end) return false;

    var skipped = declared.reads_start;

    for (declared.view.index() + 1..context.front.node_count()) |node| {
        const view = context.view(@intCast(node));
        const offset = view.span().offset;
        if (offset >= end) return false;
        if (offset < skipped) continue;

        switch (view.category()) {
            .function, .lambda => {
                skipped = view.span().end();

                continue;
            },
            .call => {},
            else => continue,
        }

        const call = view.as_call() orelse continue;

        const matched = switch (view) {
            .javascript => javascript_distance.call_reads_a_clock(context, call),
            .python => python_call_reads_a_clock(context, call),
            .zig => zig_call_reads_a_clock(context, declared.view, call),
            .go, .odin, .rust => false,
        };

        if (matched) return true;
    }

    return false;
}

fn python_call_reads_a_clock(context: *const Context, call: View.Call) bool {
    assert(call.view == .python);
    assert(call.view.span().end() <= context.source.len);

    const named = call.name_token() orelse return false;
    const name = context.front_text(named);

    const receiver = call.receiver() orelse return python_bare_call_reads_a_clock(
        context,
        call,
        named,
        name,
    );

    if (python_receiver_is_shadowed(context, receiver.python)) return false;
    if (scan.word_in(&python_clock_functions, name)) return true;

    if (std.mem.eql(u8, name, "time")) {
        if (python_loop_call_receiver(context, receiver)) {
            return python_call_has_no_arguments(call.view.python);
        }
    }

    const tail = receiver_tail(context, receiver) orelse return false;
    const resolved = python_imported_receiver(context, receiver, &tail);

    if (std.mem.eql(u8, name, "now")) {
        if (scan.word_in(&python_now_receivers, resolved)) return true;
        return std.mem.endsWith(u8, resolved, clock_suffix);
    }

    if (std.mem.eql(u8, name, "time")) {
        if (std.mem.eql(u8, resolved, "time")) return true;

        if (python_is_loop_receiver(resolved)) {
            return python_call_has_no_arguments(call.view.python);
        }

        return false;
    }

    if (std.mem.eql(u8, name, "today")) return scan.word_in(&python_today_receivers, resolved);

    if (std.mem.eql(u8, name, "localdate")) {
        if (std.mem.eql(u8, resolved, "timezone")) {
            return python_timezone_local_reads_clock(context, call.view.python);
        }

        return false;
    }

    if (std.mem.eql(u8, name, "localtime")) {
        if (std.mem.eql(u8, resolved, "timezone")) {
            return python_timezone_local_reads_clock(context, call.view.python);
        }

        if (std.mem.eql(u8, resolved, "time")) {
            return python_localtime_reads_clock(call.view.python);
        }

        return false;
    }

    return false;
}

fn python_receiver_is_shadowed(context: *const Context, receiver: PythonView) bool {
    assert(context.front.language == .python);
    assert(receiver.span().end() <= context.source.len);

    const name = receiver.unwrap_parenthesized();
    if (name.kind() != .name_node) return false;
    if (!scan.word_in(&python_clock_modules, name.text(context.source))) return false;

    const binding = python_resolved_binding(context, name.span()) orelse return false;
    if (context.front.bindings().at(binding).class == .import) return false;

    const origins = python_origins.origins_of(context, name);

    for (origins.slice()) |*origin| {
        if (origin.is_bound) return false;
    }

    return true;
}

fn python_bare_call_reads_a_clock(
    context: *const Context,
    call: View.Call,
    named: u32,
    name: []const u8,
) bool {
    assert(context.front.language == .python);
    assert(call.view == .python);
    assert(named < context.front.tokens().len);
    assert(name.len > 0);

    const binding = python_resolved_binding(context, context.front_token(named).span()) orelse {
        return scan.word_in(&python_clock_functions, name);
    };

    return python_imported_clock(context, call, binding);
}

fn python_imported_clock(context: *const Context, call: View.Call, binding: u32) bool {
    assert(context.front.language == .python);
    assert(call.view == .python);
    assert(binding < context.front.bindings().count());

    var facts = context.facts_of(binding);

    for (0..context.front.facts().len) |_| {
        const fact = facts.next() orelse return false;
        if (fact.kind != .import_named) continue;

        const remote = context.span_text(fact.remote_span() orelse continue);
        const specifier = context.span_text(fact.specifier_span() orelse continue);

        if (std.mem.eql(u8, specifier, "time")) {
            if (std.mem.eql(u8, remote, "time")) return true;

            if (std.mem.eql(u8, remote, "localtime")) {
                return python_localtime_reads_clock(call.view.python);
            }

            if (scan.word_in(&python_clock_functions, remote)) return true;
        }

        const is_timezone = std.mem.eql(u8, specifier, "timezone") or
            std.mem.endsWith(u8, specifier, ".timezone");

        if (is_timezone) {
            if (std.mem.eql(u8, remote, "now")) return true;

            const is_local = std.mem.eql(u8, remote, "localdate") or
                std.mem.eql(u8, remote, "localtime");

            if (is_local) return python_timezone_local_reads_clock(context, call.view.python);
        }
    }

    return false;
}

fn python_imported_receiver(
    context: *const Context,
    receiver: View,
    tail: *const ReceiverTail,
) []const u8 {
    assert(context.front.language == .python);
    assert(receiver == .python);
    assert(tail.last.len > 0);

    if (receiver.python.kind() != .name_node) return tail.last;

    const binding = python_resolved_binding(context, receiver.span()) orelse return tail.last;
    var facts = context.facts_of(binding);

    for (0..context.front.facts().len) |_| {
        const fact = facts.next() orelse break;
        if (fact.kind != .import_named) continue;

        const remote = context.span_text(fact.remote_span() orelse continue);
        if (remote.len == 0) continue;

        const dot = std.mem.findScalarLast(u8, remote, '.') orelse return remote;
        if (dot + 1 < remote.len) return remote[dot + 1 ..];
    }

    return tail.last;
}

fn python_resolved_binding(context: *const Context, span: Span) ?u32 {
    assert(context.front.language == .python);
    assert(span.end() <= context.source.len);

    const bindings = context.front.bindings();
    const reference = bindings.reference_bound_named(span) orelse return null;

    return switch (bindings.reference_at(reference).resolution) {
        .bound => |binding_index| binding_index,
        .builtin, .external, .maybe, .unresolved => null,
    };
}

fn python_loop_call_receiver(context: *const Context, receiver: View) bool {
    assert(context.front.language == .python);
    assert(receiver.span().end() <= context.source.len);

    const inner = receiver.as_call() orelse return false;
    const named = inner.name_token() orelse return false;
    return scan.word_in(&python_loop_getters, context.front_text(named));
}

fn python_is_loop_receiver(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, name, "loop")) return true;
    return std.mem.endsWith(u8, name, loop_suffix);
}

fn python_call_has_no_arguments(node: PythonView) bool {
    assert(node.index() < node.node_count());
    assert(node.token_start() <= node.token_end());

    const py_call = node.as_call() orelse return false;
    var arguments = py_call.arguments();
    if (arguments.next() != null) return false;

    var keywords = py_call.keywords();

    return keywords.next() == null;
}

fn python_is_none_node(node: PythonView) bool {
    assert(node.index() < node.node_count());
    assert(node.token_start() <= node.token_end());

    var current = node;

    for (0..paren_unwrap_max) |_| {
        if (current.kind() != .parenthesized) break;

        current = current.child_first() orelse break;
    }

    if (current.kind() != .constant) return false;
    if (current.token_start() >= current.token_end()) return false;
    return current.token_kind(current.token_start()) == .none_keyword;
}

fn python_timezone_local_reads_clock(context: *const Context, node: PythonView) bool {
    assert(context.front.language == .python);
    assert(node.index() < node.node_count());

    const py_call = node.as_call() orelse return false;
    var arguments = py_call.arguments();

    if (arguments.next()) |first| {
        if (!python_is_none_node(first)) return false;

        _ = arguments.next();

        if (arguments.next() != null) return false;
    }

    var keywords = py_call.keywords();

    for (0..keywords.remaining) |_| {
        const keyword = keywords.next() orelse break;
        const key_token = keyword.name_token() orelse return false;
        const key = context.front_text(key_token);

        if (std.mem.eql(u8, key, "value")) {
            const value = keyword.value() orelse return false;
            if (!python_is_none_node(value)) return false;
        } else if (std.mem.eql(u8, key, "timezone")) {
            continue;
        } else {
            return false;
        }
    }

    return true;
}

fn python_localtime_reads_clock(node: PythonView) bool {
    assert(node.index() < node.node_count());
    assert(node.token_start() <= node.token_end());

    const py_call = node.as_call() orelse return false;
    var keywords = py_call.keywords();
    if (keywords.next() != null) return false;

    var arguments = py_call.arguments();
    const first = arguments.next() orelse return true;
    if (arguments.next() != null) return false;
    return python_is_none_node(first);
}

fn zig_call_reads_a_clock(context: *const Context, declaration: View, call: View.Call) bool {
    assert(call.view == .zig);
    assert(declaration.span().end() <= context.source.len);

    const named = call.name_token() orelse return false;
    const name = context.front_text(named);
    if (scan.word_in(&zig_clock_functions, name)) return true;

    const receiver = call.receiver() orelse return zig_declaration_literal_clock(
        context,
        declaration,
        name,
    );

    const tail = receiver_tail(context, receiver) orelse return false;

    if (std.mem.eql(u8, name, "now")) {
        if (scan.word_in(&zig_now_types, tail.last)) return true;
        if (std.mem.eql(u8, tail.last, "clock")) return true;
        if (std.mem.endsWith(u8, tail.last, clock_suffix)) return true;

        if (tail.parent) |parent| {
            if (std.mem.eql(u8, parent, "Clock")) return true;
        }

        return false;
    }

    if (std.mem.eql(u8, name, "timestamp")) return std.mem.eql(u8, tail.last, "time");
    if (std.mem.eql(u8, name, "start")) return std.mem.eql(u8, tail.last, "Timer");

    const reads_timer = std.mem.eql(u8, name, "read") or std.mem.eql(u8, name, "lap");

    if (reads_timer) {
        if (std.mem.eql(u8, tail.last, "timer")) return true;
        return std.mem.endsWith(u8, tail.last, timer_suffix);
    }

    return false;
}

fn zig_declaration_literal_clock(
    context: *const Context,
    declaration: View,
    name: []const u8,
) bool {
    assert(declaration == .zig);
    assert(name.len > 0);

    const typed = declaration.type_of() orelse return false;
    const tail = receiver_tail(context, typed) orelse return false;

    if (std.mem.eql(u8, name, "now")) return scan.word_in(&zig_now_types, tail.last);
    if (std.mem.eql(u8, name, "start")) return std.mem.eql(u8, tail.last, "Timer");
    return false;
}

fn receiver_tail(context: *const Context, receiver: View) ?ReceiverTail {
    assert(receiver.span().end() <= context.source.len);
    assert(receiver.token_start() <= receiver.token_end());

    const tokens = context.front.tokens()[receiver.token_start()..receiver.token_end()];
    const index_last = significant_last(tokens, tokens.len) orelse return null;
    const last = tokens[index_last];
    if (last.kind != .identifier) return null;

    var parent: ?[]const u8 = null;

    if (significant_last(tokens, index_last)) |dot_index| {
        if (tokens[dot_index].is_punctuation(.dot)) {
            if (significant_last(tokens, dot_index)) |index_prior| {
                const prior = tokens[index_prior];

                if (prior.kind == .identifier) parent = context.text(prior);
            }
        }
    }

    return .{ .last = context.text(last), .parent = parent };
}

fn significant_last(tokens: []const Token, limit: usize) ?usize {
    assert(limit <= tokens.len);

    var cursor = limit;

    for (0..limit) |_| {
        cursor -= 1;

        const kind = tokens[cursor].kind;
        if (kind == .comment) continue;
        if (kind == .newline) continue;

        assert(cursor < limit);

        return cursor;
    }

    return null;
}

fn writes_a_read(
    context: *const Context,
    site: Site,
    declared: Declared,
    range: NodeRange,
) bool {
    assert(declared.view.index() >= site.statement.index());
    assert(range.first >= declared.view.index());
    assert(range.limit <= context.front.node_count());

    if (range.first >= range.limit) return false;

    const tokens = declared.reads(context);
    if (tokens.len == 0) return false;

    const quoting = NamedTokens.strings_interpolate(context.front.language);

    for (tokens) |token| {
        const text = context.text(token);

        if (opens_a_path(context, token)) {
            if (name_is_written(context, site, declared, .{ .name = text, .range = range })) {
                return true;
            }
        }

        if (token.kind != .string) continue;
        if (!quoting) continue;

        var words: Words = .init(text);

        for (0..text.len) |_| {
            const name = words.next() orelse break;
            if (name_is_written(context, site, declared, .{ .name = name, .range = range })) {
                return true;
            }
        }
    }

    return false;
}

fn name_is_written(
    context: *const Context,
    site: Site,
    declared: Declared,
    options: struct { name: []const u8, range: NodeRange },
) bool {
    assert(declared.view.index() >= site.statement.index());
    assert(options.name.len > 0);
    assert(options.range.first < options.range.limit);

    var writers = writes_indexed(context, site.index).writes.of(options.name, options.range);

    for (0..writers.remaining()) |_| {
        const node = writers.next() orelse break;
        if (node_writes_a_read(context, site, declared, .{
            .limit = options.range.limit,
            .node = node,
        })) return true;
    }

    return false;
}

fn node_writes_a_read(
    context: *const Context,
    site: Site,
    declared: Declared,
    options: struct { limit: u32, node: u32 },
) bool {
    assert(options.node < options.limit);
    assert(options.limit <= context.front.node_count());

    const view = context.view(options.node);
    if (view.span().offset < declared.view.span().end()) return false;

    const target = context.view(options.limit);

    if (call_writes_a_read(context, declared, view)) {
        if (!stands_in_another_arm(context, &.{ .target = target, .view = view })) return true;
    }

    const writer = writer_of(context, &.{ .block = site.block, .view = view }) orelse return false;
    if (!writes_by(context, declared, view, writer)) return false;
    return !stands_in_another_arm(context, &.{ .target = target, .view = view });
}

fn call_writes_a_read(context: *const Context, declared: Declared, view: View) bool {
    assert(declared.reads_start <= declared.view.span().end());
    assert(view.span().end() <= context.source.len);

    if (view.category() != .call) return false;

    const call = view.as_call() orelse return false;

    return switch (view) {
        .javascript => javascript_distance.call_writes_a_read(context, declared, call),
        .python => python_call_writes_a_read(context, declared, call),
        .zig => ZigWrites.of(context, call).reaches(context, declared),
        .go, .odin, .rust => false,
    };
}

fn python_call_writes_a_read(context: *const Context, declared: Declared, call: View.Call) bool {
    assert(call.view == .python);
    assert(declared.reads_start <= declared.view.span().end());

    const path = python_mutated_path(context, call.view) orelse return false;

    return reads_the_path(context, declared, &.{
        .deeper = true,
        .path = path,
        .variable = .reference,
    });
}

fn python_mutated_path(context: *const Context, view: View) ?[]const Token {
    assert(view == .python);
    assert(view.category() == .call);

    const call = view.as_call() orelse return null;
    const receiver = call.receiver() orelse return null;
    const named = call.name_token() orelse return null;
    const method = context.front_text(named);

    const mutates = support.is_mutating_name(context, method) or
        scan.word_in(&python_extra_mutation_methods, method);

    if (!mutates) return null;
    return path_of_expression(context, receiver);
}

fn zig_method_mutates_receiver(context: *const Context, method: []const u8) bool {
    assert(context.front.language == .zig);
    assert(method.len > 0);

    const rows = context.tables.functions();
    var declared_here = false;

    for (context.tables.rows_named(method)) |position| {
        const row = &rows[position];
        if (!std.mem.eql(u8, context.span_text(row.name), method)) continue;

        const function = context.view(row.node).as_function() orelse continue;
        var parameters = function.parameters();
        const first = parameters.next() orelse continue;
        const type_span = first.type_span orelse continue;

        declared_here = true;

        if (is_zig_mutable_pointer_type(context.span_text(type_span))) return true;
    }

    if (declared_here) return false;
    return support.is_mutating_name(context, method);
}

fn zig_parameter_access(
    context: *const Context,
    call: View.Call,
    argument_index: u32,
) PointerAccess {
    assert(call.view == .zig);
    assert(argument_index < call_arguments_max);

    const named = call.name_token() orelse return .unknown;
    const name = context.front_text(named);
    const arguments_count = count_of(call.arguments());
    const rows = context.tables.functions();
    var access: PointerAccess = .unknown;

    for (context.tables.rows_named(name)) |position| {
        const row = &rows[position];
        if (!std.mem.eql(u8, context.span_text(row.name), name)) continue;

        const function = context.view(row.node).as_function() orelse continue;
        const parameters_count = count_of(function.parameters());
        if (parameters_count < arguments_count) continue;

        const receiver_offset = parameters_count - arguments_count;
        if (receiver_offset > 1) continue;

        if (receiver_offset == 1) {
            if (call.receiver() == null) continue;
        }

        var parameters = function.parameters();

        for (0..argument_index + receiver_offset) |_| _ = parameters.next();

        const parameter = parameters.next() orelse continue;
        const type_span = parameter.type_span orelse return .unknown;

        switch (zig_pointer_access(context.span_text(type_span))) {
            .mutable => return .mutable,
            .read_only => access = .read_only,
            .unknown => return .unknown,
        }
    }

    return access;
}

fn count_of(items: anytype) u32 {
    comptime assert(std.meta.hasMethod(@TypeOf(items), "next"));

    var held = items;
    var count: u32 = 0;

    for (0..call_arguments_max) |_| {
        _ = held.next() orelse break;

        count += 1;
    }

    assert(count <= call_arguments_max);

    return count;
}

fn is_zig_mutable_pointer_type(raw: []const u8) bool {
    assert(raw.len <= std.math.maxInt(u32));

    return zig_pointer_access(raw) == .mutable;
}

fn zig_pointer_access(raw: []const u8) PointerAccess {
    assert(raw.len <= std.math.maxInt(u32));

    const trimmed = scan.trim_ascii(raw);
    const text = if (std.mem.startsWith(u8, trimmed, "?")) trimmed[1..] else trimmed;

    var rest = if (std.mem.startsWith(u8, text, "*"))
        text[1..]
    else if (zig_opens_a_slice(text))
        text[(std.mem.findScalar(u8, text, ']') orelse return .unknown) + 1 ..]
    else
        return .unknown;

    for (0..pointer_qualifiers_max) |_| {
        rest = scan.trim_ascii(rest);

        if (starts_with_word(&.{ .text = rest, .word = "const" })) return .read_only;

        if (starts_with_word(&.{ .text = rest, .word = "allowzero" })) {
            rest = rest["allowzero".len..];
        } else if (starts_with_word(&.{ .text = rest, .word = "volatile" })) {
            rest = rest["volatile".len..];
        } else if (starts_with_word(&.{ .text = rest, .word = "align" })) {
            rest = rest[(std.mem.findScalar(u8, rest, ')') orelse return .mutable) + 1 ..];
        } else {
            return .mutable;
        }
    }

    return .mutable;
}

fn zig_opens_a_slice(text: []const u8) bool {
    assert(text.len <= std.math.maxInt(u32));

    return std.mem.startsWith(u8, text, "[]") or
        std.mem.startsWith(u8, text, "[:") or
        std.mem.startsWith(u8, text, "[*");
}

fn starts_with_word(options: *const struct { text: []const u8, word: []const u8 }) bool {
    assert(options.text.len <= std.math.maxInt(u32));
    assert(options.word.len > 0);

    if (!std.mem.startsWith(u8, options.text, options.word)) return false;
    if (options.text.len == options.word.len) return true;

    const next = options.text[options.word.len];
    return !std.ascii.isAlphanumeric(next) and next != '_';
}

fn path_of_expression(context: *const Context, expression: View) ?[]const Token {
    assert(expression.span().end() <= context.source.len);

    var held = expression;

    for (0..scope_depth_max) |_| {
        const unwrap = switch (held) {
            .python => |inner| inner.kind() == .parenthesized,
            .zig => |inner| inner.kind() == .grouped_expression or inner.kind() == .address_of,
            .go, .javascript, .odin, .rust => false,
        };

        if (!unwrap) break;

        held = held.child_first() orelse return null;
    }

    const tokens = context.front.tokens()[held.token_start()..held.token_end()];
    if (tokens.len == 0) return null;
    if (!opens_a_path(context, tokens[0])) return null;

    if (tokens.len > 1) {
        if (is_called(context, tokens, 1)) return null;
    }

    assert(tokens[0].end() <= context.source.len);

    return path_at(context, tokens, 0);
}

fn stands_in_another_arm(
    context: *const Context,
    options: *const struct { target: View, view: View },
) bool {
    assert(options.view.index() < options.target.index());
    assert(options.target.span().offset <= context.source.len);

    const start = options.target.span().offset;
    var child = options.view;
    var chosen = false;
    var owners = options.view.ancestors();

    for (0..owners.remaining) |_| {
        const owner = owners.next() orelse return false;

        chosen = is_chosen(&.{ .child = child, .chosen = chosen, .owner = owner });
        child = owner;

        if (!owner.span().contains(start)) continue;
        if (!chosen) return false;

        if (lists_statements(owner)) {
            return holds_arms(owner) and leaves(context, &.{
                .target = options.target,
                .view = options.view,
            });
        }

        return switch (owner.category()) {
            .branch => true,
            .match => leaves(context, &.{ .target = options.target, .view = options.view }),
            else => false,
        };
    }

    return false;
}

fn is_chosen(options: *const struct { child: View, chosen: bool, owner: View }) bool {
    assert(options.owner.index() < options.child.index());
    assert(options.child.index() < options.child.node_count());

    if (is_an_arm(options.child)) return true;
    if (holds_arms(options.owner)) return true;
    if (options.child.category() == .branch) return options.chosen;

    if (options.owner.category() == .branch) {
        const above = options.owner.parent() orelse return false;

        if (above.category() == .match) {
            return is_the_last_child(&.{ .child = options.child, .owner = options.owner });
        }
    }

    const first = options.owner.child_first() orelse return false;

    return first.index() != options.child.index();
}

fn is_the_last_child(options: *const struct { child: View, owner: View }) bool {
    assert(options.owner.index() < options.child.index());

    var children = options.owner.children();
    var last = options.child;

    for (0..children.remaining) |_| last = children.next() orelse break;

    assert(last.index() >= options.child.index());

    return last.index() == options.child.index();
}

fn leaves(
    context: *const Context,
    options: *const struct { target: View, view: View },
) bool {
    assert(options.view.span().end() <= options.target.span().offset);
    assert(options.target.span().offset <= context.source.len);

    const start = options.view.span().end();
    const end = options.target.span().offset;

    switch (options.target) {
        .javascript => return false,
        .python, .rust, .zig => return true,
        .go, .odin => {},
    }

    const between: Span = .{ .length = end - start, .offset = start };

    for (stream.in_span(Token, context.front.tokens(), between)) |token| {
        if (std.mem.eql(u8, context.text(token), fallthrough_word)) return false;
    }

    return true;
}

fn writes_by(context: *const Context, declared: Declared, view: View, writer: Writer) bool {
    assert(declared.names_end <= declared.reads_start);
    assert(writer.region.offset >= view.span().offset);
    assert(writer.region.end() <= view.span().end());

    return switch (writer.spelling) {
        .nodes => assigns_a_read(context, declared, view, writer),
        .tokens => names_a_read(context, declared, view, writer),
    };
}

fn assigns_a_read(context: *const Context, declared: Declared, view: View, writer: Writer) bool {
    assert(declared.names_end <= declared.reads_start);
    assert(writer.region.offset >= view.span().offset);
    assert(writer.region.end() <= view.span().end());

    var targets: Targets = .of(context, view, writer.region);

    assert(targets.node >= view.index());

    for (targets.node..context.front.node_count()) |_| {
        const target = targets.next() orelse return false;
        const named = target.category() == .name or target.as_declaration() != null;
        const variable: Variable = if (named) writer.variable else .reference;

        assert(target.index() >= view.index());

        if (targets_a_read(context, declared, target, variable)) return true;
    }

    return false;
}

fn targets_a_read(
    context: *const Context,
    declared: Declared,
    target: View,
    variable: Variable,
) bool {
    assert(declared.names_end <= declared.reads_start);
    assert(target.span().end() <= context.source.len);

    if (target == .javascript) {
        return javascript_distance.target_writes_a_read(context, declared, target, variable);
    }

    const spelled = context.front.tokens()[target.token_start()..target.token_end()];
    if (spelled.len == 0) return false;

    const tokens = written_by_a_builtin(context, spelled);
    const built_in = names_a_builtin(context, tokens[0]);

    assert(tokens.len > 0);
    assert(tokens.len <= spelled.len);

    for (tokens, 0..) |token, index| {
        if (!opens_a_path(context, token)) continue;

        const path = path_at(context, tokens, @intCast(index));
        const past = index + path.len;

        assert(past <= tokens.len);

        const write: Write = .{
            .deeper = past < tokens.len,
            .path = path,
            .variable = variable,
        };

        if (reads_the_path(context, declared, &write)) return true;
        if (!built_in) return false;
    }

    return false;
}

fn written_by_a_builtin(context: *const Context, tokens: []const Token) []const Token {
    assert(tokens.len > 0);
    if (!std.mem.eql(u8, context.text(tokens[0]), member_builtin)) return tokens;

    var depth: u32 = 0;

    for (tokens, 0..) |token, index| {
        if (token.is_punctuation(.paren_open)) depth += 1;
        if (token.is_punctuation(.paren_close)) depth -|= 1;
        if (depth != 1) continue;
        if (!token.is_punctuation(.comma)) continue;

        assert(index > 0);

        return tokens[0..index];
    }

    return tokens;
}

fn names_a_read(context: *const Context, declared: Declared, view: View, writer: Writer) bool {
    assert(declared.names_end <= declared.reads_start);
    assert(writer.spelling == .tokens);
    assert(writer.region.end() <= view.span().end());

    var own = view.positions();

    for (0..own.remaining) |_| {
        const position = own.next() orelse return false;
        const token = context.front_token(position);
        if (token.kind != .identifier) continue;
        if (!writer.region.contains(token.offset)) continue;

        const write: Write = .{
            .deeper = false,
            .path = context.front.tokens()[position .. position + 1],
            .variable = writer.variable,
        };

        if (reads_the_path(context, declared, &write)) return true;
    }

    return false;
}

fn writer_of(
    context: *const Context,
    options: *const struct { block: ?View, view: View },
) ?Writer {
    assert(options.view.index() > 0);
    assert(options.view.span().end() <= context.source.len);

    switch (options.view) {
        .javascript => |held| return writer_of_script(context, options.view, held.kind()),
        .python => |held| return writer_of_python(context, options.view, held.kind()),
        .go, .odin, .rust, .zig => {},
    }

    if (options.view.as_declaration() != null) {
        if (options.block) |block| {
            if (!stands_in(&.{ .block = block, .view = options.view })) return null;
        }

        return writer_before_the_operator(context, options.view, .any);
    }

    const writes = switch (options.view.category()) {
        .assignment, .loop => true,
        .expression => applies_an_operator(options.view),
        else => false,
    };

    if (!writes) return null;
    return writer_before_the_operator(context, options.view, .reference);
}

fn applies_an_operator(view: View) bool {
    assert(view.category() == .expression);

    return switch (view) {
        .odin => |held| held.kind() == .binary_expression,
        .rust => |held| held.kind() == .expr_binary,
        .go, .javascript, .python, .zig => false,
    };
}

fn writer_of_script(context: *const Context, view: View, kind: scylla.javascript.Kind) ?Writer {
    assert(view == .javascript);
    assert(kind.is_node());

    switch (kind) {
        .assignment_expression, .augmented_assignment_expression => {
            return writer_before_the_operator(context, view, .reference);
        },
        .for_in_statement => return writer_of_iteration(context, view, .reference),
        .unary_expression => {
            const operator = context.front_text(view.token_start());
            if (!std.mem.eql(u8, operator, deletion_word)) return null;
        },
        .update_expression => {},
        .variable_declarator => {
            const parent = view.parent() orelse return null;
            if (parent.javascript.kind() != .variable_declaration) return null;
            return writer_before_the_operator(context, view, .{ .scope = scope_above(view) });
        },
        else => return null,
    }

    return .{ .region = view.span(), .spelling = .nodes, .variable = .reference };
}

fn writer_of_python(context: *const Context, view: View, kind: scylla.python.Kind) ?Writer {
    assert(view == .python);
    assert(kind.is_node());

    const spelling: Spelling = switch (kind) {
        .ann_assign, .assign, .aug_assign, .named_expr, .type_alias => {
            return writer_before_the_operator(context, view, .{ .scope = scope_above(view) });
        },
        .async_for, .@"for" => {
            return writer_of_iteration(context, view, .{ .scope = scope_above(view) });
        },
        .delete => {
            const variable: Variable = .{ .scope = scope_above(view) };
            return .{ .region = view.span(), .spelling = .nodes, .variable = variable };
        },
        .global, .nonlocal => {
            return .{ .region = view.span(), .spelling = .tokens, .variable = .any };
        },
        .with_item => .nodes,
        .alias,
        .async_function_def,
        .class_def,
        .except_handler,
        .function_def,
        .match_as,
        .match_mapping,
        .match_star,
        => .tokens,
        else => return null,
    };

    const region = name_region_of(context, view) orelse return null;

    return .{
        .region = region,
        .spelling = spelling,
        .variable = .{ .scope = scope_above(view) },
    };
}

fn writer_before_the_operator(
    context: *const Context,
    view: View,
    variable: Variable,
) ?Writer {
    assert(encloses(variable, view));

    const start = view.span().offset;
    const operator = operator_of(context, view) orelse return null;
    const end = names_end_of(context, view);

    assert(start <= end);
    assert(end <= operator.offset);

    return .{
        .region = .{ .length = end - start, .offset = start },
        .spelling = .nodes,
        .variable = variable,
    };
}

fn writer_of_iteration(context: *const Context, view: View, variable: Variable) ?Writer {
    assert(view.category() == .loop);
    assert(encloses(variable, view));

    const start = view.span().offset;
    var held = variable;
    var own = view.positions();

    for (0..own.remaining) |_| {
        const position = own.next() orelse return null;
        const token = context.front_token(position);
        const text = context.front_text(position);

        assert(token.offset >= start);

        if (scan.word_in(&binding_words_per_iteration, text)) return null;
        if (std.mem.eql(u8, text, hoisted_word)) held = .{ .scope = scope_above(view) };
        if (!scan.word_in(&iteration_words, text)) continue;

        return .{
            .region = .{ .length = token.offset - start, .offset = start },
            .spelling = .nodes,
            .variable = held,
        };
    }

    return null;
}

fn name_region_of(context: *const Context, view: View) ?Span {
    assert(view.span().end() <= context.source.len);

    const end = view.span().end();
    var found: ?Span = null;
    var own = view.positions();

    for (0..own.remaining) |_| {
        const position = own.next() orelse break;
        const token = context.front_token(position);

        assert(token.end() <= end);

        if (std.mem.eql(u8, context.front_text(position), renaming_word)) {
            return .{ .length = end - token.end(), .offset = token.end() };
        }

        if (found != null) continue;
        if (token.kind == .identifier) found = token.span();
    }

    return found;
}

fn encloses(variable: Variable, view: View) bool {
    assert(view.index() < view.node_count());

    return switch (variable) {
        .any, .reference => true,
        .scope => |scope| scope < view.index(),
    };
}

fn scope_above(view: View) u32 {
    assert(view.index() > 0);

    var above = view.boundary_above();

    for (0..view.index()) |_| {
        const held = above orelse break;

        assert(held.index() < view.index());

        switch (held.category()) {
            .function, .lambda, .@"struct" => return held.index(),
            .block => if (javascript_distance.opens_a_function_scope(held)) return held.index(),
            else => {},
        }

        above = held.boundary_above();
    }

    return 0;
}

fn stands_in(options: *const struct { block: View, view: View }) bool {
    assert(lists_statements(options.block));
    assert(options.view.index() < options.view.node_count());

    var above = options.view.ancestors();

    for (0..above.remaining) |_| {
        const held = above.next() orelse return false;

        assert(held.index() < options.view.index());

        if (held.index() == options.block.index()) return true;
        if (held.category() != .declaration) return false;
    }

    return false;
}

fn reads_the_path(context: *const Context, declared: Declared, write: *const Write) bool {
    assert(declared.reads_start <= declared.view.span().end());
    assert(write.path.len > 0);

    const braced = NamedTokens.strings_interpolate(context.front.language);
    const tokens = declared.reads(context);
    const root = context.text(write.path[0]);

    assert(root.len > 0);

    for (tokens, 0..) |token, index| {
        if (token.kind == .string) {
            if (!braced) continue;
            if (support.interpolates(&.{ .name = root, .text = context.text(token) })) return true;

            continue;
        }

        if (!opens_a_path(context, token)) continue;

        if (index > 0) {
            if (scan.word_in(&member_operators, context.text(tokens[index - 1]))) continue;
        }

        const read = path_at(context, tokens, @intCast(index));
        if (!paths_overlap(context, &.{ .left = read, .right = write.path })) continue;
        if (!names_the_variable(context, tokens, @intCast(index), write)) continue;
        if (!aliases_an_object(context, declared, read, write)) return true;
    }

    return false;
}

fn names_the_variable(
    context: *const Context,
    tokens: []const Token,
    index: u32,
    write: *const Write,
) bool {
    assert(index < tokens.len);
    assert(write.path.len > 0);

    if (context.front.bindings() == .javascript) {
        return javascript_distance.names_the_variable(
            context,
            tokens,
            index,
            write.path[0],
            write.variable,
        );
    }

    const read = scope_of_name(context, tokens[index]) orelse {
        if (write.variable == .scope) return false;
        return !names_a_key(context, tokens, index);
    };

    switch (write.variable) {
        .any => return true,
        .reference => {
            const written = scope_of_name(context, write.path[0]) orelse return true;
            return written == read;
        },
        .scope => |node| return context.front.bindings().scope_at(read).node == node,
    }
}

pub fn scope_of_name(context: *const Context, token: Token) ?u32 {
    assert(token.end() <= context.source.len);

    const bindings = context.front.bindings();

    if (shape.binding_of(context, token.span())) |binding| {
        assert(binding < bindings.count());

        return bindings.at(binding).scope;
    }

    if (shape.declaration_binding_of(context, token.span())) |binding| {
        assert(binding < bindings.count());

        return bindings.at(binding).scope;
    }

    return null;
}

pub fn names_a_key(context: *const Context, tokens: []const Token, index: u32) bool {
    assert(index < tokens.len);
    assert(tokens[index].kind != .string);

    if (index + 1 >= tokens.len) return false;
    return scan.word_in(&key_operators, context.text(tokens[index + 1]));
}

fn aliases_an_object(
    context: *const Context,
    declared: Declared,
    read: []const Token,
    write: *const Write,
) bool {
    assert(read.len > 0);
    assert(write.path.len > 0);

    if (!context.conventions.bindings_alias_objects) return false;
    if (read.len != declared.reads(context).len) return false;
    if (write.path.len < read.len) return false;

    if (write.path.len == read.len) {
        if (!write.deeper) return false;
    }

    return !declared.unpacks(context);
}

fn names_a_builtin(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    const text = context.text(token);

    assert(text.len == token.length);

    if (token.kind != .identifier) return false;
    if (text.len < 2) return false;
    if (text[0] != '@') return false;
    return text[1] != '"';
}

pub fn opens_a_path(context: *const Context, token: Token) bool {
    assert(token.end() <= context.source.len);

    if (token.kind == .identifier) return !names_a_builtin(context, token);
    if (!token.is_keyword(.other)) return false;

    const text = context.text(token);

    assert(text.len > 0);

    if (scan.word_listed(context.conventions.receiver_names, text)) return true;
    return scan.word_listed(context.conventions.container_self_names, text);
}

pub fn path_at(context: *const Context, tokens: []const Token, start: u32) []const Token {
    assert(start < tokens.len);

    var last = start;

    for (0..tokens.len) |_| {
        if (last + 2 >= tokens.len) break;
        if (!std.mem.eql(u8, context.text(tokens[last + 1]), ".")) break;
        if (tokens[last + 2].kind != .identifier) break;

        last += 2;
    }

    if (last > start) {
        if (is_called(context, tokens, last + 1)) last -= 2;
    }

    assert(last >= start);
    assert(last < tokens.len);

    return tokens[start .. last + 1];
}

pub fn is_called(context: *const Context, tokens: []const Token, after: u32) bool {
    assert(after > 0);

    if (after >= tokens.len) return false;
    if (tokens[after].kind == .string) return true;

    const text = context.text(tokens[after]);

    assert(text.len > 0);

    if (scan.word_in(&call_openers, text)) return true;
    if (!std.mem.eql(u8, text, member_operator_optional)) return false;
    if (after + 1 >= tokens.len) return false;
    return tokens[after + 1].is_punctuation(.paren_open);
}

fn paths_overlap(
    context: *const Context,
    options: *const struct { left: []const Token, right: []const Token },
) bool {
    assert(options.left.len > 0);
    assert(options.right.len > 0);

    const shared = @min(options.left.len, options.right.len);

    assert(shared <= context.front.tokens().len);

    for (options.left[0..shared], options.right[0..shared]) |one, other| {
        if (!std.mem.eql(u8, context.text(one), context.text(other))) return false;
    }

    return true;
}

pub fn names_a_constant(name: []const u8) bool {
    var letters: u32 = 0;

    assert(name.len > 0);

    for (name) |byte| {
        if (std.ascii.isLower(byte)) return false;

        if (std.ascii.isUpper(byte)) letters += 1;
    }

    assert(letters <= name.len);

    return letters > 1;
}

fn holds_a_body(context: *const Context, declared: View) bool {
    assert(declared.parent() != null);
    assert(declared.span().end() <= context.source.len);

    if (declared == .javascript) {
        const declaration = declared.as_declaration() orelse return false;
        const value = declaration.value() orelse return false;
        const inner = javascript_distance.unwrap_value(value);

        return inner.category() == .function or inner.category() == .lambda;
    }

    var children = declared.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;

        assert(child.index() > declared.index());

        switch (child.category()) {
            .function, .lambda => return true,
            else => {},
        }
    }

    return holds_a_zig_struct_function(context, declared);
}

fn holds_a_zig_struct_function(context: *const Context, declared: View) bool {
    assert(declared.span().end() <= context.source.len);

    if (declared != .zig) return false;

    const declaration = declared.as_declaration() orelse return false;
    const value = declaration.value() orelse return false;
    if (value.zig.kind() != .field_access) return false;

    const member_position = value.zig.positions_of(.identifier).last() orelse return false;
    const name = context.front_text(member_position);
    var receiver = value.child_first() orelse return false;

    for (0..scope_depth_max) |_| {
        if (receiver.zig.kind() != .grouped_expression) break;

        receiver = receiver.child_first() orelse return false;
    }

    if (receiver.category() != .@"struct") return false;

    var members = receiver.children();

    assert(name.len > 0);

    for (0..members.remaining) |_| {
        const member = members.next() orelse break;
        if (member.category() != .function) continue;

        const position = member.name_token() orelse continue;
        if (std.mem.eql(u8, context.front_text(position), name)) return true;
    }

    return false;
}

fn use_first(
    context: *const Context,
    site: Site,
    declared: Declared,
    name: Span,
) ?Use {
    assert(declared.view.span().end() <= site.statement.span().end());
    assert(name.length > 0);

    const start = declared.view.span().end();
    const stop = site.block.span().end();
    if (start >= stop) return null;

    const mention = mention_in(context, site, .first, &.{
        .home = home_of(context, site),
        .listed = true,
        .name = name,
        .span = .between(.{ .start = start, .stop = stop }),
    }) orelse return null;

    const statement = site.block.child_covering(mention) orelse return null;

    return .{
        .distance = site.index.distance_between(&.{ .after = statement, .before = site.statement }),
        .statement = statement,
    };
}

fn mention_in(context: *const Context, site: Site, edge: Edge, region: *const Region) ?Span {
    assert(region.name.length > 0);
    assert(region.span.end() <= context.source.len);
    assert(site.statement.index() > site.block.index());

    var strings = context.interpolations(context.span_text(region.name), region.span);
    const string = mention_among(context, site, edge, region, &strings);
    const named = named_in(context, site, edge, region) orelse return string;
    const quoted = string orelse return named;

    return switch (edge) {
        .first => if (named.offset < quoted.offset) named else quoted,
        .last => if (named.end() > quoted.end()) named else quoted,
    };
}

fn named_in(context: *const Context, site: Site, edge: Edge, region: *const Region) ?Span {
    assert(region.name.length > 0);
    assert(region.span.end() <= context.source.len);
    assert(site.statement.index() > site.block.index());

    const home_scope = python_scope_of(context, site) orelse {
        var names = context.identifiers(context.span_text(region.name), region.span);

        return mention_among(context, site, edge, region, &names);
    };

    const binding = context.front.bindings().binding_newest(home_scope, &.{
        .name = context.mangled_text(region.name),
        .source = context.source,
    }) orelse return null;

    return switch (edge) {
        .first => context.mentions().use_first(binding, region.span),
        .last => context.mentions().use_last(binding, region.span),
    };
}

fn python_scope_of(context: *const Context, site: Site) ?u32 {
    assert(site.statement.index() > site.block.index());
    assert(site.statement.span().end() <= context.source.len);

    if (context.front.bindings() != .python) return null;

    return site.home_scope;
}

fn mention_among(
    context: *const Context,
    site: Site,
    edge: Edge,
    region: *const Region,
    tokens: *NamedTokens.Tokens,
) ?Span {
    assert(region.name.length > 0);
    assert(site.statement.index() > site.block.index());
    assert(tokens.rows.len <= tokens.positions.len);

    for (0..tokens.rows.len) |_| {
        const found = switch (edge) {
            .first => tokens.next(),
            .last => tokens.next_last(),
        };

        const position = found orelse return null;
        if (is_a_mention(context, site, region, position)) return context.tokens[position].span();
    }

    return null;
}

fn is_a_mention(
    context: *const Context,
    site: Site,
    region: *const Region,
    position: u32,
) bool {
    assert(position < context.tokens.len);
    assert(region.span.contains(context.tokens[position].offset));
    assert(site.statement.index() > site.block.index());

    const token = context.tokens[position];

    if (region.listed) {
        if (site.block.child_covering(token.span()) == null) return false;
    }

    if (token.kind == .string) {
        if (context.front.language != .python) return true;
        return python_string_in_home(context, region.home, token.span());
    }

    if (follows_a_member(context, region.span, position)) return false;

    switch (context.front.language) {
        .javascript, .typescript => {
            if (token.kind == .keyword) return true;
            return javascript_distance.names_the_declared(context, token.span(), site.block);
        },
        .python => {
            if (token.kind != .identifier) return false;
            return python_identifier_in_home(context, site, region, position);
        },
        .css, .go, .markup, .odin, .rust, .zig => return token.kind == .identifier,
    }
}

fn follows_a_member(context: *const Context, span: Span, position: u32) bool {
    assert(position < context.tokens.len);
    assert(span.contains(context.tokens[position].offset));

    var cursor = position;

    for (0..position) |_| {
        cursor -= 1;

        const token = context.tokens[cursor];
        if (token.offset < span.offset) return false;
        if (token.kind == .comment) continue;
        if (token.kind == .newline) continue;
        return scan.word_in(&member_operators, context.text(token));
    }

    return false;
}

fn python_identifier_in_home(
    context: *const Context,
    site: Site,
    region: *const Region,
    position: u32,
) bool {
    assert(context.front.language == .python);
    assert(context.tokens[position].kind == .identifier);
    assert(site.statement == .python);

    const bindings = context.front.bindings();
    const name = context.tokens[position].span();
    if (bindings == .empty) return !python_names_an_argument(context, region.span, position);

    if (bindings.reference_bound_named(name)) |index| {
        const bound = bindings.at(bindings.reference_at(index).resolution.bound);

        return bindings.scope_at(bound.scope).node == region.home.index();
    }

    const home_scope = site.home_scope orelse return false;
    const binding = binding_at(context, home_scope, name) orelse return false;

    return bindings.at(binding).class == .local;
}

fn python_names_an_argument(context: *const Context, span: Span, position: u32) bool {
    assert(context.front.language == .python);
    assert(span.contains(context.tokens[position].offset));

    const after = next_significant_token(context.tokens, position + 1) orelse return false;
    if (!after.is_punctuation(.assign)) return false;

    var offset = context.tokens[position].offset;

    for (0..scylla.limits.bracket_depth_max) |_| {
        const enclosing = context.pairs.enclosing_at(offset) orelse return false;
        const open = context.tokens[enclosing.open];
        if (open.offset < span.offset) return false;
        if (open.is_punctuation(.paren_open)) return true;

        offset = open.offset;
    }

    return false;
}

fn python_string_in_home(context: *const Context, home: View, string: Span) bool {
    assert(context.front.language == .python);
    assert(home.span().contains(string.offset));

    const scopes = context.scopes();
    var held = home.covering(string) orelse return true;

    for (home.index()..held.index()) |_| {
        if (held.index() == home.index()) return true;
        if (scopes.first(held.index()) != null) return false;

        held = held.parent() orelse return true;
    }

    return true;
}

fn stands_between(context: *const Context, statement: View) bool {
    assert(statement.parent() != null);
    assert(statement.span().end() <= context.source.len);

    return switch (statement.category()) {
        .attribute, .function, .import, .@"struct" => false,
        .assignment => assignment_stands_between(statement),
        .block => block_stands_between(statement),
        .call, .expression => !defines_a_name(statement),
        .declaration => !binds_a_name(context, statement),
        else => true,
    };
}

fn block_stands_between(statement: View) bool {
    assert(statement.category() == .block);
    assert(statement.parent() != null);

    return switch (statement) {
        .python => true,
        .javascript => |held| held.kind() == .with_statement,
        .go, .odin, .rust, .zig => false,
    };
}

fn assignment_stands_between(statement: View) bool {
    assert(statement.category() == .assignment);
    assert(statement.parent() != null);

    return switch (statement) {
        .go, .odin => true,
        .javascript, .python, .rust, .zig => !declares_names(statement),
    };
}

fn registrations_of(context: *const Context, statement: View) u32 {
    assert(statement.parent() != null);
    assert(statement.span().end() <= context.source.len);

    switch (statement.category()) {
        .attribute => {
            if (HandOvers.decorator_hands_over(context, statement)) return 1;
            return 0;
        },
        .function, .@"struct" => {},
        else => return 0,
    }

    var count: u32 = 0;
    var children = statement.children();

    for (0..children.remaining) |_| {
        const child = children.next() orelse break;
        if (child.category() != .attribute) break;

        if (HandOvers.decorator_hands_over(context, child)) count += 1;
    }

    assert(count <= statement.children().remaining);

    return count;
}

fn defines_a_name(statement: View) bool {
    assert(statement.parent() != null);

    switch (statement) {
        .go, .odin, .python, .zig => return false,
        .javascript => {},
        .rust => |held| return held.kind() == .item_macro,
    }

    const child = statement.child_first() orelse return false;

    assert(child.index() > statement.index());

    return child.category() == .block;
}

fn binds_a_name(context: *const Context, statement: View) bool {
    assert(statement.category() == .declaration);

    if (statement != .python) return true;
    if (statement.as_declaration() == null) return true;

    const declared: Declared = .of(context, statement);
    var targets = declared.targets(context);

    assert(targets.node > statement.index());

    for (0..context.front.node_count()) |_| {
        const target = targets.next() orelse return false;
        if (target.category() == .name) return true;
    }

    return false;
}

fn confined_to_a_block(
    context: *const Context,
    site: Site,
    declared: Declared,
    name: Span,
) ?View {
    assert(site.statement.index() > site.block.index());
    assert(name.length > 0);

    if (exposed_outside_the_block(context, site, declared, name)) return null;

    const start = site.statement.span().end();
    const stop = site.block.span().end();
    if (start >= stop) return null;

    const region: Region = .{
        .home = home_of(context, site),
        .listed = true,
        .name = name,
        .span = .between(.{ .start = start, .stop = stop }),
    };

    const first = mention_in(context, site, .first, &region) orelse return null;
    const last = mention_in(context, site, .last, &region).?;
    const holder = site.block.child_covering(first) orelse return null;

    assert(first.offset <= last.offset);
    assert(holder.index() > site.block.index());

    if (last.end() > holder.span().end()) return null;

    switch (holder.category()) {
        .block => if (changes_how_it_runs(holder)) return null,
        .branch, .match, .@"try" => {},
        .other => if (!javascript_distance.is_label(holder)) return null,
        else => return null,
    }

    if (mentioned_after_the_block(context, site, name)) return null;
    return block_holding(context, holder, .{ .first = first.offset, .last = last.end() });
}

fn exposed_outside_the_block(
    context: *const Context,
    site: Site,
    declared: Declared,
    name: Span,
) bool {
    assert(site.block.index() < site.block.node_count());
    assert(name.length > 0);
    assert(declared.view.span().end() <= context.source.len);

    if (site.block == .javascript) {
        return javascript_distance.is_exposed_outside_block(context, site, declared);
    }

    if (site.block != .python) return false;

    var held = site.block;

    for (0..scylla.limits.parse_depth_max) |_| {
        switch (held.category()) {
            .@"struct" => return true,
            .file => return context.source[name.offset] != '_',
            .function, .lambda => return false,
            else => {},
        }

        const parent = held.parent() orelse return false;

        assert(parent.index() < held.index());

        if (python_main_guard_holds(context, &.{ .guard = parent, .held = held })) return false;

        held = parent;
    }

    return false;
}

fn python_main_guard_holds(
    context: *const Context,
    options: *const struct { guard: View, held: View },
) bool {
    assert(options.guard == .python);
    assert(options.guard.index() < options.held.index());

    if (options.guard.python.kind() != .@"if") return false;

    const body = options.guard.python.child_first_of(.block) orelse return false;
    if (body.index() != options.held.index()) return false;

    const guard_child = options.guard.python.child_first() orelse return false;
    const condition = guard_child.unwrap_parenthesized();
    if (condition.kind() != .compare) return false;

    const left = (condition.child_at(0) orelse return false).unwrap_parenthesized();
    const right = (condition.child_at(1) orelse return false).unwrap_parenthesized();
    if (condition.child_at(2) != null) return false;
    if (condition.token_first(.equal_equal) == null) return false;
    if (python_names_main(context, &.{ .name = left, .text = right })) return true;
    return python_names_main(context, &.{ .name = right, .text = left });
}

fn python_names_main(
    context: *const Context,
    options: *const struct { name: PythonView, text: PythonView },
) bool {
    assert(options.name.index() != options.text.index());
    assert(context.front.language == .python);

    if (options.name.kind() != .name_node) return false;
    if (!std.mem.eql(u8, options.name.text(context.source), "__name__")) return false;

    const written = options.text.text(context.source);

    return std.mem.eql(u8, written, "\"__main__\"") or std.mem.eql(u8, written, "'__main__'");
}

fn mentioned_after_the_block(context: *const Context, site: Site, name: Span) bool {
    assert(site.statement.index() > site.block.index());
    assert(name.length > 0);

    const home = home_of(context, site);
    const start = site.block.span().end();
    const stop = home.span().end();
    if (stop <= start) return false;

    return mention_in(context, site, .first, &.{
        .home = home,
        .listed = false,
        .name = name,
        .span = .between(.{ .start = start, .stop = stop }),
    }) != null;
}

fn block_holding(context: *const Context, holder: View, mentions: Mentions) ?View {
    assert(holder.span().end() <= context.source.len);
    assert(mentions.first < mentions.last);

    if (is_direct_target_block(holder)) return holder;

    const reach: Span = .between(.{ .start = mentions.first, .stop = mentions.last });
    var current = holder;

    for (0..context.front.node_count()) |_| {
        if (repeats(context, current)) return null;

        const child = current.child_covering(reach) orelse return innermost(current);

        assert(child.index() > current.index());

        if (is_an_arm(child)) {
            if (mentions.first < header_end_of(context, child)) return null;
            return child;
        }

        switch (child.category()) {
            .block => {
                if (changes_how_it_runs(child)) return innermost(current);
                if (!passes_through(child)) return child;
            },
            .branch, .match, .@"try" => {},
            .except => switch (child) {
                .javascript, .python => {},
                .go, .odin, .rust, .zig => return innermost(current),
            },
            .other => if (!javascript_distance.is_label(child)) return innermost(current),
            else => return innermost(current),
        }

        current = child;
    }

    return null;
}

fn is_direct_target_block(view: View) bool {
    assert(view.index() < view.node_count());
    assert(view.token_start() <= view.token_end());

    if (view.category() != .block) return false;
    if (changes_how_it_runs(view)) return false;
    return !passes_through(view);
}

fn changes_how_it_runs(block: View) bool {
    assert(block.category() == .block);

    return switch (block) {
        .javascript => |held| switch (held.kind()) {
            .finally_clause, .internal_module, .module, .with_statement => true,
            else => false,
        },
        .odin => |held| held.kind() == .tagged_block or follows_a_tag(block),
        .python => |held| switch (held.kind()) {
            .async_with, .finally_clause, .with => true,
            else => false,
        },
        .rust => |held| switch (held.kind()) {
            .expr_async, .expr_const, .expr_unsafe => true,
            else => false,
        },
        .zig => |held| switch (held.kind()) {
            .@"nosuspend", .@"suspend" => true,
            else => false,
        },
        .go => false,
    };
}

fn follows_a_tag(block: View) bool {
    assert(block.index() < block.node_count());

    const tag = block.sibling_previous() orelse return false;

    return switch (tag) {
        .odin => |held| held.kind() == .tag,
        .go, .javascript, .python, .rust, .zig => false,
    };
}

fn repeats(context: *const Context, view: View) bool {
    assert(view.index() < view.node_count());

    switch (view) {
        .zig => |held| if (held.kind() != .@"switch") return false,
        .go, .javascript, .odin, .python, .rust => return false,
    }

    const opening = context.front_text(view.token_start());

    assert(opening.len > 0);

    return !std.mem.eql(u8, opening, switch_word);
}

fn is_an_arm(view: View) bool {
    assert(view.index() < view.node_count());

    return switch (view) {
        .go => |held| switch (held.kind()) {
            .case_clause, .comm_clause => true,
            else => false,
        },
        .odin => |held| held.kind() == .switch_case,
        .javascript, .python, .rust, .zig => false,
    };
}

fn passes_through(block: View) bool {
    assert(block.category() == .block);

    if (holds_arms(block)) return true;
    if (javascript_distance.is_else_clause(block)) return true;
    return chains_a_branch(block);
}

fn chains_a_branch(block: View) bool {
    assert(block.category() == .block);

    const continues = switch (block) {
        .javascript => |held| held.kind() == .else_clause,
        .odin => |held| held.kind() == .else_clause,
        .python => |held| held.kind() == .else_clause,
        .go, .rust, .zig => false,
    };

    if (!continues) return false;

    var children = block.children();
    const first = children.next() orelse return false;
    if (children.next() != null) return false;

    assert(first.index() > block.index());

    return first.category() == .branch;
}

fn holds_arms(block: View) bool {
    assert(block.index() < block.node_count());

    if (block.category() != .block) return false;

    const parent = block.parent() orelse return false;

    assert(parent.index() < block.index());

    return switch (block) {
        .go, .javascript => parent.category() == .match,
        .odin, .python, .rust, .zig => false,
    };
}

fn header_end_of(context: *const Context, arm: View) u32 {
    assert(is_an_arm(arm));
    assert(arm.span().end() <= context.source.len);

    const end = arm.span().end();
    var own = arm.positions();

    for (0..own.remaining) |_| {
        const position = own.next() orelse break;
        const token = context.front_token(position);

        assert(token.end() <= end);

        if (token.is_punctuation(.colon)) return token.end();
    }

    return end;
}

fn innermost(view: View) ?View {
    if (view.category() != .block) return null;
    if (passes_through(view)) return null;
    if (view.holds(.block)) return null;

    assert(view.index() > 0);
    assert(view.parent() != null);

    return view;
}

pub fn expect_one(language: scylla.Language, source: []const u8, wanted: ?[]const u8) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);

    if (wanted) |text| assert(text.len > 0);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 1), findings.count());

    if (wanted) |text| try std.testing.expect(std.mem.find(u8, findings.message(0), text) != null);
}

fn frame_of(comptime language: scylla.Language) Frame {
    return switch (language) {
        .go => .{
            .closing = "\n\twork(1)\n\twork(2)\n\twork(3)\n\twork(4)\n\twork(5)\n" ++
                "\treturn before\n}\n",
            .joint = "\n\t",
            .opening = "package main\n\nfunc run(state *State, items []int, pointer *int, " ++
                "count int, other int, flag bool) int {\n\tbefore := ",
        },
        .javascript => .{
            .closing = "\n    work(1);\n    work(2);\n    work(3);\n    work(4);\n    work(5);\n" ++
                "    return before;\n}\n",
            .joint = ";\n    ",
            .opening = "function run(state, items, count, other) {\n    const before = ",
        },
        .odin => .{
            .closing = "\n\twork(1)\n\twork(2)\n\twork(3)\n\twork(4)\n\twork(5)\n" ++
                "\treturn before\n}\n",
            .joint = "\n\t",
            .opening = "package main\n\nrun :: proc(state: ^State, items: []int, pointer: ^int, " ++
                "flag: bool) -> int {\n\tcount := 1\n\tother := 2\n\tbefore := ",
        },
        .python => .{
            .closing = "\n    work(1)\n    work(2)\n    work(3)\n    work(4)\n    work(5)\n" ++
                "    return before\n",
            .joint = "\n    ",
            .opening = "def run(state, items, end):\n    before = ",
        },
        .rust => .{
            .closing = "\n        work(1);\n        work(2);\n        work(3);\n" ++
                "        work(4);\n        work(5);\n        before\n    }\n}\n",
            .joint = ";\n        ",
            .opening = "impl Held {\n    fn run(&mut self, mut count: usize, mut other: usize, " ++
                "path: &str, flag: bool) -> usize {\n        let before = ",
        },
        .zig => .{
            .closing = "\n\n    work(1);\n    work(2);\n    work(3);\n    work(4);\n" ++
                "    work(5);\n\n    return before;\n}\n",
            .joint = ";\n\n    ",
            .opening = "fn run(state: *State, items: []u32, count: usize) u32 {\n" ++
                "    const before = ",
        },
        .css, .markup, .typescript => unreachable,
    };
}

fn framed(
    comptime language: scylla.Language,
    comptime options: *const struct { value: []const u8, write: []const u8 },
) []const u8 {
    comptime assert(options.value.len > 0);
    comptime assert(options.write.len > 0);

    const frame = comptime frame_of(language);

    return frame.opening ++ options.value ++ frame.joint ++ options.write ++ frame.closing;
}

pub fn expect_held(
    comptime language: scylla.Language,
    comptime options: *const struct { value: []const u8, write: []const u8 },
) !void {
    comptime assert(languages.linted_set.contains(language));
    comptime assert(options.value.len > 0);
    comptime assert(options.write.len > 0);

    const source = comptime framed(language, &.{
        .value = options.value,
        .write = options.write,
    });

    comptime assert(source.len > options.value.len + options.write.len);

    try testing.expect_quiet(@This(), language, source);
}

pub fn expect_movable(
    comptime language: scylla.Language,
    comptime options: *const struct { value: []const u8, write: []const u8 },
) !void {
    comptime assert(languages.linted_set.contains(language));
    comptime assert(options.value.len > 0);
    comptime assert(options.write.len > 0);

    const source = comptime framed(language, &.{
        .value = options.value,
        .write = options.write,
    });

    comptime assert(source.len > options.value.len + options.write.len);

    try expect_one(language, source, "statements before it is used");
}

test "TIGER-1797 a value no read reaches is never used again" {
    const calls = "    a()\n    b()\n    c()\n    d()\n    e()\n    f()\n    g()\n";
    const branch = "def run(flag, value):\n    held = fetch(value)\n    if flag:\n" ++
        "        held = 2\n        log(held)\n";

    const loop = "def run(flag, items, value):\n    held = fetch(value)\n    if flag:\n" ++
        "        for held in items:\n            log(held)\n";

    const managed = "def run(flag, path, value):\n    held = fetch(value)\n    if flag:\n" ++
        "        with open(path) as held:\n            log(held)\n";

    const handler = "def run(value):\n    held = fetch(value)\n    try:\n        work()\n" ++
        "    except ValueError as held:\n        log(held)\n";

    const far = "def run(value):\n    held = fetch(value)\n" ++ calls ++
        "    held = 2\n    log(held)\n";

    try testing.expect_quiet(@This(), .python, branch);
    try testing.expect_quiet(@This(), .python, loop);
    try testing.expect_quiet(@This(), .python, managed);
    try testing.expect_quiet(@This(), .python, handler);
    try testing.expect_quiet(@This(), .python, far);
}

test "TIGER-1797 a value one path still reads is measured" {
    const read_first = "def run(flag, value):\n    held = fetch(value)\n    if flag:\n" ++
        "        log(held)\n        held = 2\n        log(held)\n";

    const augmented = "def run(flag, value):\n    held = fetch(value)\n    if flag:\n" ++
        "        held += 2\n        log(held)\n";

    const one_path = "def run(flag, other, value):\n    held = fetch(value)\n    if flag:\n" ++
        "        if other:\n            held = 2\n        log(held)\n";

    try testing.expect_anchors(@This(), .python, read_first, &.{.{ 2, 5 }});
    try testing.expect_anchors(@This(), .python, augmented, &.{.{ 2, 5 }});
    try testing.expect_anchors(@This(), .python, one_path, &.{.{ 2, 5 }});
}

test "TIGER-759 a parameter that shadows a clock module reads no clock" {
    const tail = "    a()\n    b()\n    c()\n    d()\n    e()\n    f()\n    g()\n" ++
        "    sink(started)\n";

    const shadowed = "from datetime import datetime\nimport time\n\n\n" ++
        "def stamp(datetime, sink):\n    started = datetime.now()\n" ++ tail ++
        "\n\ndef measure(time, sink):\n    started = time.perf_counter()\n" ++ tail ++
        "\n\ndef local(make, sink):\n    timezone = make()\n" ++
        "    started = timezone.now()\n" ++ tail;

    const clocks = "import datetime as held\nimport time\n\ntry:\n" ++
        "    from django.utils import timezone\nexcept ImportError:\n    timezone = None\n" ++
        "\n\ndef stamp(sink):\n    started = time.time()\n" ++ tail ++
        "\n\ndef alias(sink):\n    datetime = held.datetime\n" ++
        "    started = datetime.now()\n" ++ tail ++
        "\n\ndef zoned(sink):\n    started = timezone.now()\n" ++ tail ++
        "\n\ndef injected(clock, sink):\n    started = clock.monotonic()\n" ++ tail;

    try testing.expect_anchors(
        @This(),
        .python,
        shadowed,
        &.{ .{ 6, 5 }, .{ 18, 5 }, .{ 31, 5 } },
    );

    try testing.expect_quiet(@This(), .python, clocks);
}

test "a discard carries no declaration distance" {
    const source = "package main\n\nfunc run() {\n\t_, err := call()\n\tif err != nil {\n\t\t" ++
        "return\n\t}\n\n\tfirst()\n\tsecond()\n\tthird()\n\tfourth()\n\tfifth()\n\t" ++
        "_ = sixth()\n}\n";

    try testing.expect_quiet(@This(), .go, source);
}

test "a named binding still carries its distance" {
    const source = "package main\n\nfunc run() {\n\theld, extra := 1, 2\n\n\tfirst()\n\t" ++
        "second()\n\tthird()\n\tfourth()\n\tfifth()\n\tsixth()\n\t_ = held\n\t_ = " ++
        "extra\n}\n";

    try expect_one(.go, source, null);
}

test "a binding used only inside one block is reported" {
    const source = "fn run(flag: bool, value: u32) {\n    let held = value;\n\n    if flag {\n" ++
        "work(held);\n    }\n}\n";

    try expect_one(.rust, source, "declare it inside");
}

test "a python binding used after its block is not confined to a nested block" {
    const after = "def run(socket, telemetry):\n    with operation():\n" ++
        "        result = solve(socket)\n        if telemetry is not None:\n" ++
        "            telemetry.values = result.values\n    if result.errors:\n" ++
        "        raise Error(result.errors)\n";

    const inside = "def run(socket, telemetry):\n    with operation():\n" ++
        "        result = solve(socket)\n        if telemetry is not None:\n" ++
        "            telemetry.values = result.values\n    finish()\n";

    try testing.expect_quiet(@This(), .python, after);
    try expect_one(.python, inside, "declare it inside");
}

test "a binding used in the condition is not confined" {
    const source = "fn run(value: u32) {\n    let held = value;\n\n    if held > 0 {\n        " ++
        "work(1);\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a pair whose names land in the condition and the block is not confined" {
    const source = "fn run(pairs: &[(u32, u32)]) {\n    let (index, value) = pairs[0];\n" ++
        "    if index > 0 {\n        work(value);\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a pair whose names are both used inside one block is reported for each" {
    const source = "fn run(flag: bool, pairs: &[(u32, u32)]) {\n    let (index, value) = " ++
        "pairs[0];\n    if flag {\n        work(index, value);\n    }\n}\n";

    var findings = try testing.analyze(@This(), .rust, source);
    defer findings.deinit();

    try std.testing.expectEqual(@as(u32, 2), findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "declare it inside") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(1), "declare it inside") != null);
}

test "an attribute on a statement adds no distance" {
    const source = "fn run(value: u32) {\n    let held = value;\n    first();\n    second();\n" ++
        "    #[cfg(feature = \"x\")]\n    third();\n    fourth();\n    work(held);\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a use six statements away past an attribute is over the distance" {
    const source = "fn run(value: u32) {\n    let held = value;\n    first();\n    second();\n" ++
        "    #[cfg(feature = \"x\")]\n    third();\n    fourth();\n    fifth();\n" ++
        "    work(held);\n}\n";

    try expect_one(.rust, source, "declared 6 statements before");
}

test "the type of a typed declaration with a value is not one of its names" {
    const source = "package main\n\nfunc run(flag bool) {\n\tvar held int64 = -1\n\tif flag {\n" ++
        "\t\twork(int64(held))\n\t}\n}\n";

    try testing.expect_anchors(@This(), .go, source, &.{.{ 4, 6 }});
}

test "a snapshot read through a dereference stays where it reads" {
    const snapshot = "fn run(atlas: &[A], current: &mut usize, flag: bool) {\n    let held = " ++
        "atlas[*current].gles;\n    *current += 1;\n    if flag {\n        work(held);\n" ++
        "    }\n}\n";

    const unwritten = "fn run(atlas: &[A], current: &mut usize, flag: bool) {\n    let held = " ++
        "atlas[*current].gles;\n    if flag {\n        work(held);\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, snapshot);
    try expect_one(.rust, unwritten, "declare it inside");
}

test "a binding a format string reads outside the block is not confined" {
    const before = "fn run(flag: bool, value: u32) {\n    let held = value;\n" ++
        "    print!(\"{held}\");\n    if flag {\n        work(held);\n    }\n}\n";

    const arms = "fn run(flag: bool, value: u32) {\n    let held = value;\n    if flag {\n" ++
        "        work(held);\n    } else {\n        print!(\"{held:?}\");\n    }\n}\n";

    const escaped = "fn run(flag: bool, value: u32) {\n    let held = value;\n" ++
        "    print!(\"{{held}}\");\n    if flag {\n        work(held);\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, before);
    try testing.expect_quiet(@This(), .rust, arms);
    try expect_one(.rust, escaped, "declare it inside");
}

test "a name a python f-string interpolates in the other arm is not confined" {
    const arms = "def emit(op, obj, flag):\n    cast = f\"({op.name} *)\"\n    if flag:\n" ++
        "        line = f\"({cast}{obj})->vtable\"\n        return line\n    else:\n" ++
        "        return work(cast)\n";

    const confined = "def emit(op, obj, flag):\n    cast = f\"({op.name} *)\"\n    if flag:\n" ++
        "        return 1\n    else:\n        return work(cast)\n";

    try testing.expect_quiet(@This(), .python, arms);
    try expect_one(.python, confined, "declare it inside");
}

test "template or f-string text that spells the name is no use" {
    const template_text = "function f(flag) {\n    const held = compute();\n    if (flag) {\n" ++
        "        print(held);\n    }\n\n    print(`held`);\n}\n";

    const substitution = "function f(flag) {\n    const held = compute();\n    if (flag) {\n" ++
        "        print(held);\n    }\n\n    print(`${held}`);\n}\n";

    const field_text = "def f(flag):\n    held = compute()\n    if flag:\n" ++
        "        print(held)\n\n    print(f\"held\")\n";

    const field = "def f(flag):\n    held = compute()\n    if flag:\n        print(held)\n\n" ++
        "    print(f\"{held}\")\n";

    try expect_one(.javascript, template_text, "declare it inside");
    try testing.expect_quiet(@This(), .javascript, substitution);
    try expect_one(.python, field_text, "declare it inside");
    try testing.expect_quiet(@This(), .python, field);
}

test "a braced name in a string is a use only where the language interpolates it" {
    const script = "function f(flag) {\n    const held = compute();\n    if (flag) {\n" ++
        "        print(held);\n    }\n\n    print(`{held}`, \"{held}\");\n}\n";

    const formatted = "def f(flag):\n    held = compute()\n    if flag:\n        print(held)\n\n" ++
        "    print(\"{held}\".format(**vars()))\n";

    const specifier = "const print = @import(\"std\").debug.print;\n\nfn compute() u32 {\n" ++
        "    return 1;\n}\n\nfn f(flag: bool) void {\n    const s = compute();\n" ++
        "    if (flag) {\n        print(\"{d}\", .{s});\n    }\n\n" ++
        "    print(\"{s}\", .{\"text\"});\n}\n";

    try expect_one(.javascript, script, "declare it inside");
    try testing.expect_quiet(@This(), .python, formatted);
    try expect_one(.zig, specifier, "declare it inside");
}

test "a rust format string that names a width or precision uses the name" {
    const width = "fn run(flag: bool, value: usize) -> String {\n    let width = compute();\n" ++
        "    if flag {\n        return format!(\"{}\", value + width);\n    }\n\n" ++
        "    format!(\"{:>width$}\", value)\n}\n";

    const places = "fn run(flag: bool, value: f64) -> String {\n    let places = compute();\n" ++
        "    if flag {\n        return format!(\"{}\", value + places as f64);\n    }\n\n" ++
        "    format!(\"{value:.places$}\")\n}\n";

    const text = "fn run(flag: bool, value: usize) -> String {\n    let width = compute();\n" ++
        "    if flag {\n        return format!(\"{}\", value + width);\n    }\n\n" ++
        "    format!(\"{{:width$}} width$ {}\", value)\n}\n";

    try testing.expect_quiet(@This(), .rust, width);
    try testing.expect_quiet(@This(), .rust, places);
    try expect_one(.rust, text, "declare it inside");
}

test "a string reads a written path only where the language interpolates it" {
    try expect_held(.rust, &.{
        .value = "format!(\"{:>count$}\", 1)",
        .write = "count = 2;",
    });

    try expect_held(.python, &.{
        .value = "\"{end}\".format(**locals())",
        .write = "end = 2",
    });

    try expect_movable(.javascript, &.{
        .value = "work(\"{count}\")",
        .write = "count = 2;",
    });
}

test "a python name the data model reads is no local binding" {
    const exports = "import sys\n\nif sys.platform != \"win32\":\n    __all__ = [\"setraw\"]\n" ++
        "    if sys.version_info >= (3, 12):\n        __all__ += [\"cfmakeraw\"]\n";

    const local = "import sys\n\nif sys.platform != \"win32\":\n    _names = [\"setraw\"]\n" ++
        "    if sys.version_info >= (3, 12):\n        _names += [\"cfmakeraw\"]\n";

    try testing.expect_quiet(@This(), .python, exports);
    try expect_one(.python, local, "declare it inside");
}

test "a binding used only inside a loop is not confined" {
    const source = "fn run(value: u32) {\n    let held = value;\n\n    for index in 0..4 {\n" ++
        "work(held, index);\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, source);
}

test "a binding whose value is a call is measured" {
    const source = "fn run(value: u32) -> u32 {\n    let first = read(value);\n\n    " ++
        "work(value);\n    work(value);\n    work(value);\n    work(value);\n    " ++
        "work(value);\n    work(value);\n\n    first\n}\n";

    try expect_one(.rust, source, null);
}

test "a javascript arrow function bound by const is a definition" {
    const source = "function run(value) {\n    const helper = item => item.x;\n" ++
        "    const held = compute((item) => item.x);\n\n    work(value);\n    work(value);\n" ++
        "    work(value);\n    work(value);\n    work(value);\n    work(value);\n\n" ++
        "    return helper(held);\n}\n";

    try expect_one(.javascript, source, null);
}

test "a declaration inside a nested block is measured against its siblings" {
    const source = "fn run(flag: bool, value: u32) -> u32 {\n    if flag {\n        let first = " ++
        "value;\n\n        work(value);\n        work(value);\n        work(value);\n" ++
        "work(value);\n        work(value);\n        work(value);\n\n        return " ++
        "first;\n    }\n\n    0\n}\n";

    try expect_one(.rust, source, null);
}

test "a go declaration without an initializer is measured" {
    const source = "package main\n\nfunc run(value int) int {\n\tvar held int\n\n\t" ++
        "report(value)\n\treport(value)\n\treport(value)\n\treport(value)\n\t" ++
        "report(value)\n\treport(value)\n\n\theld = value\n\n\treturn held\n}\n";

    try expect_one(.go, source, null);
}

test "a constant holding a literal is a constant whatever its case" {
    const source = "fn curve(x: f64) f64 {\n    const scale: f64 = 6.666e-1;\n" ++
        "    const names = [_][]const u8{ \"a\", \"b\" };\n    var total = x;\n\n" ++
        "    work(x);\n    work(x);\n    work(x);\n    work(x);\n    work(x);\n    work(x);\n\n" ++
        "    total += scale * x;\n\n    return total + names.len;\n}\n";

    try testing.expect_anchors(@This(), .zig, source, &.{.{ 4, 9 }});
}

test "a template with a hole reads a name rather than holding a literal" {
    const source = "function render(code: string): string {\n" ++
        "    const text = `run ${code}`;\n    const plain = `run`;\n\n" ++
        "    work();\n    work();\n    work();\n    work();\n    work();\n    work();\n\n" ++
        "    if (code.length > 0) {\n        return text + plain;\n    }\n\n    return code;\n}\n";

    try testing.expect_anchors(@This(), .typescript, source, &.{.{ 2, 11 }});
}

test "a snapshot of state written before its use stays where it reads" {
    const source = "fn next(prng: *Prng) u64 {\n    const result = prng.state[0] +% 1;\n\n" ++
        "    prng.state[0] ^= prng.state[1];\n\n    if (prng.ready) {\n" ++
        "        return result;\n    }\n\n    return 0;\n}\n";

    try testing.expect_quiet(@This(), .zig, source);
}

test "a zig destructuring declaration is measured once for its distance" {
    const source = "fn run(x: u32) u32 {\n    const a, const b = .{ x + 1, x + 2 };\n\n" ++
        "    work(x);\n    work(x);\n    work(x);\n    work(x);\n    work(x);\n" ++
        "    work(x);\n\n    return a + b;\n}\n";

    try expect_one(.zig, source, "declared 7 statements before");
    try testing.expect_anchors(@This(), .zig, source, &.{.{ 2, 11 }});
}

test "a zig destructuring declaration used in one block is reported for each name" {
    const confined = "fn run(x: u32, flag: bool) void {\n" ++
        "    const a, const b = .{ x + 1, x + 2 };\n\n    if (flag) {\n" ++
        "        work(a + b);\n    }\n}\n";

    const partial = "fn run(state: *State, flag: bool) void {\n" ++
        "    state.count, const held = read(state);\n\n    if (flag) {\n" ++
        "        work(held);\n    }\n}\n";

    const dropped = "fn run(state: *State, flag: bool) void {\n" ++
        "    _, const held = read(state);\n\n    if (flag) {\n        work(held);\n" ++
        "    }\n}\n";

    try testing.expect_anchors(@This(), .zig, confined, &.{ .{ 2, 11 }, .{ 2, 20 } });
    try testing.expect_anchors(@This(), .zig, partial, &.{.{ 2, 24 }});
    try testing.expect_anchors(@This(), .zig, dropped, &.{.{ 2, 14 }});
}

test "a zig destructuring of literals is a constant only where each name is" {
    const constants = "fn run(x: u32) u32 {\n    const a, const b = .{ 1, 2 };\n\n    work(x);\n" ++
        "    work(x);\n    work(x);\n    work(x);\n    work(x);\n    work(x);\n\n" ++
        "    return a + b + x;\n}\n";

    const variables = "fn run(x: u32) u32 {\n    var a: u32, var b: u32 = .{ 1, 2 };\n\n" ++
        "    work(x);\n    work(x);\n    work(x);\n    work(x);\n    work(x);\n" ++
        "    work(x);\n\n    a += x;\n    b += x;\n\n    return a + b;\n}\n";

    try testing.expect_quiet(@This(), .zig, constants);
    try testing.expect_anchors(@This(), .zig, variables, &.{.{ 2, 9 }});
}

test "a zig destructuring adds distance only where it declares no name" {
    const declared = "fn run(x: u32) u32 {\n    const held = x + 1;\n\n    work(x);\n" ++
        "    work(x);\n    work(x);\n    work(x);\n\n" ++
        "    const a, const b = .{ x + 1, x + 2 };\n\n    return held + a + b;\n}\n";

    const assigned = "fn run(x: u32) u32 {\n    const held = x + 1;\n    var a: u32 = x;\n" ++
        "    var b: u32 = x + 1;\n\n    work(x);\n    work(x);\n    work(x);\n" ++
        "    work(x);\n\n    a, b = .{ b, a };\n\n    return held + a + b;\n}\n";

    try testing.expect_quiet(@This(), .zig, declared);
    try testing.expect_anchors(@This(), .zig, assigned, &.{.{ 2, 11 }});
}

test "a python snapshot holds across each form of write to its path" {
    try expect_held(.python, &.{ .value = "state.value", .write = "state.value = 2" });
    try expect_held(.python, &.{ .value = "state.value", .write = "state.value: int = 2" });
    try expect_held(.python, &.{ .value = "state.items[0]", .write = "state.items[0] = 2" });
    try expect_held(.python, &.{ .value = "state.items[0]", .write = "del state.items[0]" });
    try expect_held(.python, &.{ .value = "dict(state)", .write = "state.value = 2" });
    try expect_held(.python, &.{ .value = "end - 1", .write = "end = 4" });
    try expect_held(.python, &.{ .value = "end - 1", .write = "end += 4" });
    try expect_held(.python, &.{ .value = "end - 1", .write = "first = end = 4" });
    try expect_held(.python, &.{ .value = "end - 1", .write = "first, (end, *rest) = items" });
    try expect_held(.python, &.{ .value = "end - 1", .write = "work(end := 4)" });
}

test "a python snapshot holds across a write inside a nested block" {
    try expect_held(.python, &.{ .value = "end - 1", .write = "if state:\n        end += 1" });

    try expect_held(.python, &.{
        .value = "end - 1",
        .write = "if state:\n        work(1)\n    else:\n        end = 1",
    });

    try expect_held(.python, &.{
        .value = "end - 1",
        .write = "try:\n        end += 1\n    finally:\n        work(1)",
    });

    try expect_held(.python, &.{
        .value = "end - 1",
        .write = "for item in items:\n        end = item",
    });

    try expect_held(.python, &.{
        .value = "end - 1",
        .write = "for end in items:\n        work(1)",
    });

    try expect_held(.python, &.{
        .value = "end - 1",
        .write = "while (end := work(end)):\n        work(1)",
    });

    try expect_held(.python, &.{
        .value = "end - 1",
        .write = "with open(state) as end:\n        work(1)",
    });

    try expect_held(.python, &.{
        .value = "end - 1",
        .write = "with open(state) as (first, end):\n        work(1)",
    });

    try expect_held(.python, &.{
        .value = "state.value",
        .write = "if state:\n        for item in items:\n            state.value = item",
    });
}

test "a python snapshot holds across a statement that binds its name again" {
    try expect_held(.python, &.{ .value = "end - 1", .write = "import os as end" });
    try expect_held(.python, &.{ .value = "end - 1", .write = "from os import path as end" });
    try expect_held(.python, &.{ .value = "end - 1", .write = "def end():\n        return 1" });
    try expect_held(.python, &.{ .value = "end - 1", .write = "class end:\n        pass" });

    try expect_held(.python, &.{
        .value = "end - 1",
        .write = "try:\n        work(1)\n    except ValueError as end:\n        work(2)",
    });

    try expect_held(.python, &.{
        .value = "end - 1",
        .write = "match items:\n        case [end, *rest]:\n            work(rest)",
    });

    try expect_held(.python, &.{
        .value = "end - 1",
        .write = "def helper():\n        nonlocal end\n        end = 4",
    });
}

test "a python write that leaves the path alone keeps the distance" {
    try expect_movable(.python, &.{ .value = "state.value", .write = "state.other = 2" });
    try expect_movable(.python, &.{ .value = "state", .write = "state.value = 2" });
    try expect_movable(.python, &.{ .value = "end - 1", .write = "items[end] = 2" });

    try expect_movable(.python, &.{
        .value = "end - 1",
        .write = "state.items[end].value = 2",
    });

    try expect_movable(.python, &.{
        .value = "end - 1",
        .write = "def helper():\n        end = 4\n        return end",
    });

    try expect_movable(.python, &.{
        .value = "end - 1",
        .write = "class Inner:\n        end = 4",
    });

    try expect_movable(.python, &.{
        .value = "end - 1",
        .write = "work([end for end in items])",
    });

    try expect_movable(.python, &.{ .value = "dict(end=3)", .write = "end = 4" });
}

test "a javascript snapshot holds across each form of write to its path" {
    try expect_held(.javascript, &.{ .value = "this.count", .write = "this.count = 2;" });
    try expect_held(.javascript, &.{ .value = "state.value", .write = "state.value = 2;" });
    try expect_held(.javascript, &.{ .value = "state.value", .write = "delete state.value;" });
    try expect_held(.javascript, &.{ .value = "count", .write = "count++;" });
    try expect_held(.javascript, &.{ .value = "count", .write = "--count;" });
    try expect_held(.javascript, &.{ .value = "count", .write = "count ??= 2;" });
    try expect_held(.javascript, &.{ .value = "count", .write = "[other, count] = items;" });
    try expect_held(.javascript, &.{ .value = "count", .write = "({ count } = state);" });
    try expect_held(.javascript, &.{ .value = "count", .write = "({ value: count } = state);" });

    try expect_held(.javascript, &.{
        .value = "count",
        .write = "for (count of items) { work(1); }",
    });

    try expect_held(.javascript, &.{ .value = "count", .write = "if (items) { count = 2; }" });

    try expect_held(.javascript, &.{
        .value = "count",
        .write = "items.forEach(() => { count = 2; });",
    });

    try expect_held(.javascript, &.{ .value = "count", .write = "var count = 2;" });
}

test "a javascript write that leaves the path alone keeps the distance" {
    try expect_movable(.javascript, &.{ .value = "state", .write = "state.value = 2;" });

    try expect_movable(.javascript, &.{
        .value = "count",
        .write = "if (items) { let count = 2; count += 1; work(count); }",
    });

    try expect_movable(.javascript, &.{
        .value = "count",
        .write = "for (const count of items) { work(count); }",
    });

    try expect_movable(.javascript, &.{ .value = "count", .write = "items[count] = 2;" });
    try expect_movable(.javascript, &.{ .value = "count", .write = "({ count: other } = state);" });
    try expect_movable(.javascript, &.{ .value = "work({ count: 4 })", .write = "count = 2;" });
}

test "a go snapshot holds across each form of write to its path" {
    try expect_held(.go, &.{ .value = "state.value", .write = "state.value = 2" });

    try expect_held(.go, &.{
        .value = "state.value",
        .write = "if flag {\n\t\tstate.value = 2\n\t}",
    });

    try expect_held(.go, &.{ .value = "count", .write = "count++" });
    try expect_held(.go, &.{ .value = "count", .write = "other, count = count, other" });
    try expect_held(.go, &.{ .value = "count", .write = "count, err := next()\n\tcheck(err)" });

    try expect_held(.go, &.{
        .value = "count",
        .write = "for _, count = range items {\n\t\twork(1)\n\t}",
    });

    try expect_held(.go, &.{ .value = "*pointer", .write = "*pointer += 1" });
    try expect_held(.go, &.{ .value = "*pointer", .write = "(*pointer)++" });

    try expect_movable(.go, &.{
        .value = "count",
        .write = "if count, err := next(); err == nil {\n\t\twork(count)\n\t}",
    });

    try expect_movable(.go, &.{
        .value = "count",
        .write = "for _, count := range items {\n\t\twork(count)\n\t}",
    });

    try expect_movable(.go, &.{ .value = "count", .write = "items[count] = 2" });
}

test "a rust snapshot holds across each form of write to its path" {
    try expect_held(.rust, &.{ .value = "self.value", .write = "self.value = 2;" });

    try expect_held(.rust, &.{
        .value = "self.value",
        .write = "if flag {\n            self.value = 2;\n        }",
    });

    try expect_held(.rust, &.{ .value = "self.value", .write = "self.value += 2;" });
    try expect_held(.rust, &.{ .value = "count", .write = "(other, count) = (count, other);" });
    try expect_held(.rust, &.{ .value = "path.len()", .write = "let path = path.trim();" });

    try expect_movable(.rust, &.{
        .value = "path.len()",
        .write = "if flag {\n            let path = 2;\n            work(path);\n        }",
    });

    try expect_movable(.rust, &.{ .value = "count", .write = "self.items[count] = 2;" });
    try expect_movable(.rust, &.{ .value = "count", .write = "self.held = Held { count: 2 };" });
}

test "a zig snapshot holds across each form of write to its path" {
    try expect_held(.zig, &.{
        .value = "state.items[0]",
        .write = "if (state.ready) {\n        state.items[0] = 2;\n    }",
    });

    try expect_held(.zig, &.{
        .value = "state.value",
        .write = "state.other, state.value = .{ 1, 2 };",
    });

    try expect_held(.zig, &.{ .value = "state.value", .write = "@field(state, \"value\") = 2;" });
    try expect_held(.zig, &.{ .value = "state.value", .write = "@as(*State, state).value = 2;" });

    try expect_held(.zig, &.{
        .value = "state.value",
        .write = "for (items) |item| {\n        state.value += item;\n    }",
    });

    try expect_movable(.zig, &.{ .value = "count + 1", .write = "items[count] = 2;" });

    try expect_movable(.zig, &.{
        .value = "count + 1",
        .write = "@field(state, names[count]) = 2;",
    });

    try expect_movable(.zig, &.{
        .value = "@as(u32, count)",
        .write = "var a: u32, state.other = .{ 1, 2 };\n\n    a += 1;",
    });
}

test "an odin snapshot holds across each form of write to its path" {
    try expect_held(.odin, &.{
        .value = "state.value",
        .write = "if flag {\n\t\tstate.value = 2\n\t}",
    });

    try expect_held(.odin, &.{ .value = "pointer^", .write = "pointer^ += 1" });
    try expect_held(.odin, &.{ .value = "count", .write = "other, count = count, other" });
    try expect_held(.odin, &.{ .value = "state.value", .write = "state := state_next(state)" });

    try expect_movable(.odin, &.{
        .value = "count",
        .write = "if flag {\n\t\tcount := 2\n\t\twork(count)\n\t}",
    });

    try expect_movable(.odin, &.{ .value = "count", .write = "items[count] = 2" });
}

test "a write ahead of the block that holds each use keeps a snapshot out of it" {
    const header = "def run(items, end):\n    before = end - 1\n    if (end := work(end)):\n" ++
        "        return before\n    return 0\n";

    const handler = "def run(items, end):\n    before = end - 1\n    try:\n" ++
        "        end = work(end)\n    except ValueError:\n        return before\n" ++
        "    return end\n";

    const inside = "def run(items, end):\n    before = end - 1\n    if items:\n" ++
        "        end += 1\n        return before + end\n    return 0\n";

    try testing.expect_quiet(@This(), .python, header);
    try testing.expect_quiet(@This(), .python, handler);
    try expect_one(.python, inside, "declare it inside");
}

test "a snapshot used in one block stays above the block that writes its path" {
    const source = "def run(text, end):\n    comma = end - 1\n    if text:\n        end += 1\n" ++
        "    if text == \"]\":\n        raise ValueError(comma)\n    return end\n";

    try testing.expect_quiet(@This(), .python, source);
}

test "a python statement that binds a name adds no distance" {
    const near = "def run(value):\n    held = value + 1\n    def helper():\n        return 1\n" ++
        "    async def later():\n        return 1\n    class Inner:\n        pass\n" ++
        "    import os\n    from os import path\n    work(value)\n    work(value)\n" ++
        "    work(value)\n    work(value)\n    return held\n";

    const far = "def run(value):\n    held = value + 1\n    def helper():\n        return 1\n" ++
        "    async def later():\n        return 1\n    class Inner:\n        pass\n" ++
        "    import os\n    from os import path\n    work(value)\n    work(value)\n" ++
        "    work(value)\n    work(value)\n    work(value)\n    return held\n";

    try testing.expect_quiet(@This(), .python, near);
    try expect_one(.python, far, "declared 6 statements before");
    try testing.expect_anchors(@This(), .python, far, &.{.{ 2, 5 }});
}

test "a python decorator that registers its function counts toward the distance" {
    const registered = "def run(app, blueprint):\n    called = False\n\n" ++
        "    @app.route(\"/\")\n    def index():\n        return 1\n\n" ++
        "    @app.before_request\n    def before():\n        return 2\n\n" ++
        "    @app.after_request\n    def after(response):\n        return response\n\n" ++
        "    @blueprint.route(\"/\")\n    def nested():\n        return 3\n\n" ++
        "    @blueprint.before_request\n    def nested_before():\n        return 4\n\n" ++
        "    @blueprint.after_request\n    def nested_after(response):\n" ++
        "        nonlocal called\n        called = True\n        return response\n\n" ++
        "    return app\n";

    const near = "def run(app, blueprint):\n    called = False\n\n" ++
        "    @app.route(\"/\")\n    def index():\n        return 1\n\n" ++
        "    @app.before_request\n    def before():\n        return 2\n\n" ++
        "    @blueprint.route(\"/\")\n    def nested():\n        return 3\n\n" ++
        "    @blueprint.before_request\n    def nested_before():\n        return 4\n\n" ++
        "    @blueprint.after_request\n    def nested_after(response):\n" ++
        "        nonlocal called\n        called = True\n        return response\n\n" ++
        "    return app\n";

    const wrapped = "def run(app, blueprint):\n    called = False\n\n" ++
        "    @functools.wraps(run)\n    def index():\n        return 1\n\n" ++
        "    @functools.cache\n    def before():\n        return 2\n\n" ++
        "    @staticmethod\n    def after(response):\n        return response\n\n" ++
        "    @functools.wraps(run)\n    def nested():\n        return 3\n\n" ++
        "    @property\n    def nested_before():\n        return 4\n\n" ++
        "    @functools.wraps(run)\n    def nested_after(response):\n" ++
        "        nonlocal called\n        called = True\n        return response\n\n" ++
        "    return app\n";

    try expect_one(.python, registered, "declared 6 statements before");
    try testing.expect_anchors(@This(), .python, registered, &.{.{ 2, 5 }});
    try testing.expect_quiet(@This(), .python, near);
    try testing.expect_quiet(@This(), .python, wrapped);
}

test "a typescript decorator that registers its class counts toward the distance" {
    const registered = "function run(value: number): number {\n    const held = read();\n" ++
        "    @registry.register\n    class One {}\n    @registry.register\n    class Two {}\n" ++
        "    @registry.register\n    class Three {}\n    @registry.register\n" ++
        "    class Four {}\n    @registry.register\n    class Five {}\n" ++
        "    @registry.register\n    class Six {}\n    return held + value;\n}\n";

    const near = "function run(value: number): number {\n    const held = read();\n" ++
        "    @registry.register\n    class One {}\n    @registry.register\n    class Two {}\n" ++
        "    @registry.register\n    class Three {}\n    @registry.register\n" ++
        "    class Four {}\n    return held + value;\n}\n";

    try expect_one(.typescript, registered, "declared 7 statements before");
    try testing.expect_anchors(@This(), .typescript, registered, &.{.{ 2, 11 }});
    try testing.expect_quiet(@This(), .typescript, near);
}

test "a javascript statement that binds a name adds no distance" {
    const near = "function run(value) {\n    const held = value + 1;\n    function helper() {}\n" ++
        "    function* generate() {}\n    async function later() {}\n" ++
        "    class Inner {}\n    work(value);\n    work(value);\n    work(value);\n" ++
        "    work(value);\n    return held;\n}\n";

    const far = "function run(value) {\n    const held = value + 1;\n    function helper() {}\n" ++
        "    function* generate() {}\n    async function later() {}\n" ++
        "    class Inner {}\n    work(value);\n    work(value);\n    work(value);\n" ++
        "    work(value);\n    work(value);\n    return held;\n}\n";

    try testing.expect_quiet(@This(), .javascript, near);
    try expect_one(.javascript, far, "declared 6 statements before");
    try testing.expect_anchors(@This(), .javascript, far, &.{.{ 2, 11 }});
}

test "a typescript statement that binds a name adds no distance" {
    const near = "function run(value: number) {\n    const held = value + 1;\n" ++
        "    interface Named {}\n    enum Kind { A }\n    abstract class Shape {}\n" ++
        "    type Alias = number;\n    work(value);\n    work(value);\n" ++
        "    work(value);\n    work(value);\n    return held;\n}\n";

    const far = "function run(value: number) {\n    const held = value + 1;\n" ++
        "    interface Named {}\n    enum Kind { A }\n    abstract class Shape {}\n" ++
        "    type Alias = number;\n    work(value);\n    work(value);\n" ++
        "    work(value);\n    work(value);\n    work(value);\n    return held;\n}\n";

    try testing.expect_quiet(@This(), .typescript, near);
    try expect_one(.typescript, far, "declared 6 statements before");
    try testing.expect_anchors(@This(), .typescript, far, &.{.{ 2, 11 }});
}

test "a rust statement that binds a name adds no distance" {
    const near = "fn run(value: u32) -> u32 {\n    let held = value + 1;\n    fn helper() {}\n" ++
        "    struct Inner;\n    enum Kind { A }\n    trait Named {}\n" ++
        "    impl Inner {}\n    use std::fmt;\n    mod nested {}\n" ++
        "    macro_rules! local { () => {} }\n    static LIMIT: u32 = 1;\n" ++
        "    work(value);\n    work(value);\n    work(value);\n    work(value);\n" ++
        "    held\n}\n";

    const far = "fn run(value: u32) -> u32 {\n    let held = value + 1;\n    fn helper() {}\n" ++
        "    struct Inner;\n    enum Kind { A }\n    trait Named {}\n    impl Inner {}\n" ++
        "    use std::fmt;\n    mod nested {}\n    macro_rules! local { () => {} }\n" ++
        "    static LIMIT: u32 = 1;\n    work(value);\n    work(value);\n" ++
        "    work(value);\n    work(value);\n    work(value);\n    held\n}\n";

    try testing.expect_quiet(@This(), .rust, near);
    try expect_one(.rust, far, "declared 6 statements before");
    try testing.expect_anchors(@This(), .rust, far, &.{.{ 2, 9 }});
}

test "a go type, constant, or variable declaration adds no distance" {
    const near = "package main\n\nfunc run(value int) int {\n\theld := value + 1\n" ++
        "\ttype Inner struct{}\n\tconst limit = 1\n\tvar other int\n" ++
        "\tone := read(value)\n\twork(value)\n\twork(value)\n\twork(value)\n" ++
        "\treturn held + one + other + limit\n}\n";

    const far = "package main\n\nfunc run(value int) int {\n\theld := value + 1\n" ++
        "\ttype Inner struct{}\n\tconst limit = 1\n\tvar other int\n" ++
        "\tone := read(value)\n\twork(value)\n\twork(value)\n\twork(value)\n" ++
        "\twork(value)\n\treturn held\n}\n";

    try testing.expect_quiet(@This(), .go, near);
    try expect_one(.go, far, "declared 6 statements before");
    try testing.expect_anchors(@This(), .go, far, &.{.{ 4, 2 }});
}

test "an odin constant or typed variable declaration adds no distance" {
    const near = "package main\n\nrun :: proc(value: int) -> int {\n\theld := value + 1\n" ++
        "\thelper :: proc() {}\n\tInner :: struct {}\n\tKind :: enum { A }\n" ++
        "\tlimit :: 1\n\tother: int\n\tone := read(value)\n\twork(value)\n" ++
        "\twork(value)\n\twork(value)\n" ++
        "\treturn held + one + other + limit\n}\n";

    const far = "package main\n\nrun :: proc(value: int) -> int {\n\theld := value + 1\n" ++
        "\thelper :: proc() {}\n\tInner :: struct {}\n\tKind :: enum { A }\n" ++
        "\tlimit :: 1\n\tother: int\n\tone := read(value)\n\twork(value)\n" ++
        "\twork(value)\n\twork(value)\n\twork(value)\n\treturn held\n}\n";

    try testing.expect_quiet(@This(), .odin, near);
    try expect_one(.odin, far, "declared 6 statements before");
    try testing.expect_anchors(@This(), .odin, far, &.{.{ 4, 2 }});
}

test "a go short variable declaration counts toward the distance" {
    const table = "package main\n\nfunc wrap(line string, limit int) int {\n\tstart := 0\n" ++
        "\twidth := 0\n\tlow, high := split(limit)\n\tgap := -1\n\tcount := 0\n" ++
        "\tposition := 0\n\tfor position < len(line) {\n" ++
        "\t\tposition += start + width + low + high + gap + count\n\t}\n\treturn position\n}\n";

    const near = "package main\n\nfunc wrap(line string, limit int) int {\n\tstart := 0\n" ++
        "\twidth := 0\n\tlow, high := split(limit)\n\tcount := 0\n\tposition := 0\n" ++
        "\tfor position < len(line) {\n\t\tposition += start + width + low + high + count\n" ++
        "\t}\n\treturn position\n}\n";

    try expect_one(.go, table, "declared 6 statements before");
    try testing.expect_anchors(@This(), .go, table, &.{.{ 4, 2 }});
    try testing.expect_quiet(@This(), .go, near);
}

test "an odin short variable declaration counts toward the distance" {
    const table = "package main\n\nwrap :: proc(line: string, limit: int) -> int {\n" ++
        "\tstart := 0\n\twidth := 0\n\tlow, high := split(limit)\n\tgap := -1\n" ++
        "\tcount := 0\n\tposition := 0\n\tfor position < len(line) {\n" ++
        "\t\tposition += start + width + low + high + gap + count\n\t}\n\treturn position\n}\n";

    const near = "package main\n\nwrap :: proc(line: string, limit: int) -> int {\n" ++
        "\tstart := 0\n\twidth := 0\n\tlow, high := split(limit)\n\tcount := 0\n" ++
        "\tposition := 0\n\tfor position < len(line) {\n" ++
        "\t\tposition += start + width + low + high + count\n\t}\n\treturn position\n}\n";

    try expect_one(.odin, table, "declared 6 statements before");
    try testing.expect_anchors(@This(), .odin, table, &.{.{ 4, 2 }});
    try testing.expect_quiet(@This(), .odin, near);
}

test "a python assignment counts toward the distance where it binds no name" {
    const fields = "def run(self, value):\n    held = read(value)\n    self.one = 1\n" ++
        "    self.two = 2\n    self.three[0] = 3\n    self.four = 4\n" ++
        "    self.five: int = 5\n    return held\n";

    const bound = "def run(self, value):\n    held = read(value)\n    one = 1\n" ++
        "    two, self.two = 2, 2\n    [three] = self.three\n    four: int = 4\n" ++
        "    self.five = five = 5\n    return held\n";

    try expect_one(.python, fields, "declared 6 statements before");
    try testing.expect_quiet(@This(), .python, bound);
}

test "a python with statement counts toward the distance" {
    const source = "def run(self, value):\n    held = read(value)\n    with self.lock:\n" ++
        "        work(value)\n    with self.lock:\n        work(value)\n" ++
        "    with self.lock:\n        work(value)\n    with self.lock:\n" ++
        "        work(value)\n    with self.lock:\n        work(value)\n" ++
        "    return held\n";

    try expect_one(.python, source, "declared 6 statements before");
}

test "a javascript pattern is measured for each name it binds" {
    const pattern = "function run(value) {\n" ++
        "    const { first, other: second, ...rest } = read(value);\n" ++
        "    work(value);\n    work(value);\n    work(value);\n    work(value);\n" ++
        "    work(value);\n    work(value);\n    return first + second + rest;\n}\n";

    const array = "function run(value) {\n    const [first, [second = 4]] = read(value);\n" ++
        "    if (value) {\n        work(first, second);\n    }\n}\n";

    const nearby = "function run(value) {\n" ++
        "    const { first, inner: { second }, ...rest } = read(value);\n" ++
        "    work(rest);\n    work(value);\n    work(value);\n    work(value);\n" ++
        "    work(value);\n    work(value);\n    work(value);\n" ++
        "    return first + second;\n}\n";

    try testing.expect_anchors(@This(), .javascript, pattern, &.{.{ 2, 13 }});
    try testing.expect_anchors(@This(), .javascript, array, &.{ .{ 2, 12 }, .{ 2, 20 } });
    try testing.expect_quiet(@This(), .javascript, nearby);
}

test "each declarator of a javascript statement is measured" {
    const listed = "function run(value) {\n" ++
        "    const first = read(value), second = read(value);\n    work(first);\n" ++
        "    work(value);\n    work(value);\n    work(value);\n    work(value);\n" ++
        "    work(value);\n    return second;\n}\n";

    const chained = "function run(value) {\n" ++
        "    const first = read(value), second = read(first);\n    work(second);\n" ++
        "    work(value);\n    work(value);\n    work(value);\n    work(value);\n" ++
        "    work(value);\n    return first;\n}\n";

    try testing.expect_anchors(@This(), .javascript, listed, &.{.{ 2, 32 }});
    try testing.expect_quiet(@This(), .javascript, chained);
}

test "a python target is measured for the names nested in it" {
    const starred = "def run(items):\n    first, *rest = items\n    work(rest)\n    work(1)\n" ++
        "    work(1)\n    work(1)\n    work(1)\n    work(1)\n    return first\n";

    const nested = "def run(items):\n    (first, second), third = items\n    work(1)\n" ++
        "    work(1)\n    work(1)\n    work(1)\n    work(1)\n    work(1)\n" ++
        "    return first + second + third\n";

    try testing.expect_quiet(@This(), .python, starred);
    try testing.expect_anchors(@This(), .python, nested, &.{.{ 2, 6 }});
}

test "a rust struct pattern is measured for the names it binds" {
    const source = "fn run(value: u32, pair: Pair) -> u32 {\n" ++
        "    let Pair { first, other: Some(second), .. } = read(pair);\n" ++
        "    work(value);\n    work(value);\n    work(value);\n    work(value);\n" ++
        "    work(value);\n    work(value);\n    first + second\n}\n";

    try testing.expect_anchors(@This(), .rust, source, &.{.{ 2, 16 }});
}

test "a name beside a discard is measured" {
    const source = "package main\n\nfunc run(value int) int {\n\t_, held := read(value)\n" ++
        "\twork(value)\n\twork(value)\n\twork(value)\n\twork(value)\n\twork(value)\n" ++
        "\twork(value)\n\treturn held\n}\n";

    try testing.expect_anchors(@This(), .go, source, &.{.{ 4, 5 }});
}

test "each compound operator writes its path in go, javascript, and odin" {
    const go = [_][]const u8{ "%=", "&=", "&^=", "*=", "+=", "-=", "/=", "<<=", ">>=", "^=", "|=" };

    const javascript = [_][]const u8{
        "%=",
        "&&=",
        "&=",
        "**=",
        "*=",
        "+=",
        "-=",
        "/=",
        "<<=",
        ">>=",
        ">>>=",
        "??=",
        "^=",
        "|=",
        "||=",
    };

    const odin = [_][]const u8{
        "%%=",
        "%=",
        "&&=",
        "&=",
        "&~=",
        "*=",
        "+=",
        "-=",
        "/=",
        "<<=",
        ">>=",
        "|=",
        "||=",
        "~=",
    };

    inline for (go) |operator| {
        try expect_held(.go, &.{ .value = "count", .write = "count " ++ operator ++ " 2" });
    }

    inline for (javascript) |operator| {
        try expect_held(.javascript, &.{
            .value = "count",
            .write = "count " ++ operator ++ " 2;",
        });
    }

    inline for (odin) |operator| {
        try expect_held(.odin, &.{
            .value = "state.value",
            .write = "state.value " ++ operator ++ " 2",
        });
    }
}

test "each compound operator writes its path in python, rust, and zig" {
    const python = [_][]const u8{
        "%=",
        "&=",
        "**=",
        "*=",
        "+=",
        "-=",
        "//=",
        "/=",
        "<<=",
        ">>=",
        "@=",
        "^=",
        "|=",
    };

    const rust = [_][]const u8{ "%=", "&=", "*=", "+=", "-=", "/=", "<<=", ">>=", "^=", "|=" };

    const zig = [_][]const u8{
        "%=",
        "&=",
        "*%=",
        "*=",
        "*|=",
        "+%=",
        "+=",
        "+|=",
        "-%=",
        "-=",
        "-|=",
        "/=",
        "<<=",
        "<<|=",
        ">>=",
        "^=",
        "|=",
    };

    inline for (python) |operator| {
        try expect_held(.python, &.{ .value = "end", .write = "end " ++ operator ++ " 2" });
    }

    inline for (rust) |operator| {
        try expect_held(.rust, &.{ .value = "count", .write = "count " ++ operator ++ " 2;" });
    }

    inline for (zig) |operator| {
        try expect_held(.zig, &.{
            .value = "state.value",
            .write = "state.value " ++ operator ++ " 2;",
        });
    }
}

test "a call on the path a snapshot reads holds its receiver" {
    try expect_held(.python, &.{ .value = "state.copy()", .write = "state.value = 2" });
    try expect_held(.python, &.{ .value = "state.copy()", .write = "state.items[0] = 9" });
    try expect_held(.python, &.{ .value = "state.copy()[0]", .write = "state.value = 2" });
    try expect_held(.go, &.{ .value = "state.Read()", .write = "state.value = 2" });
    try expect_held(.javascript, &.{ .value = "state.read()", .write = "state.value = 2;" });
    try expect_held(.javascript, &.{ .value = "state.read?.()", .write = "state.value = 2;" });
    try expect_held(.javascript, &.{ .value = "state?.read()", .write = "state.value = 2;" });
    try expect_held(.javascript, &.{ .value = "state.tag`held`", .write = "state.value = 2;" });
    try expect_held(.odin, &.{ .value = "state->read()", .write = "state.value = 2" });
    try expect_held(.rust, &.{ .value = "self.read()", .write = "self.value = 2;" });
    try expect_held(.rust, &.{ .value = "self.cast::<u64>()", .write = "self.value = 2;" });
    try expect_held(.zig, &.{ .value = "state.read()", .write = "state.value = 2;" });
}

test "a call on a path no statement writes keeps the distance" {
    try expect_movable(.python, &.{ .value = "state.copy", .write = "state.value = 2" });
    try expect_movable(.python, &.{ .value = "state.items.copy()", .write = "state.value = 2" });
    try expect_movable(.go, &.{ .value = "len(state.items)", .write = "state.value = 2" });

    try expect_movable(.javascript, &.{
        .value = "state.items?.length",
        .write = "state.value = 2;",
    });

    try expect_movable(.rust, &.{ .value = "self.items.len()", .write = "self.value = 2;" });
    try expect_movable(.zig, &.{ .value = "state.items.len", .write = "state.value = 2;" });
}

test "a binding used in two arms of a switch is not confined" {
    const go = "package main\n\nfunc run(flag int) int {\n\theld := read()\n\tswitch flag {\n" ++
        "\tcase 1:\n\t\treturn work(held)\n\tdefault:\n\t\treturn held\n\t}\n}\n";

    const received = "package main\n\nfunc run(first, second chan int) int {\n\theld := read()\n" ++
        "\tselect {\n\tcase value := <-first:\n\t\treturn value + held\n" ++
        "\tcase value := <-second:\n\t\treturn value - held\n\t}\n}\n";

    const javascript = "function run(flag, data) {\n    const held = data.options;\n" ++
        "    switch (flag) {\n        case 1:\n            return work(held);\n" ++
        "        default:\n            return held;\n    }\n}\n";

    const odin = "package main\n\nrun :: proc(flag: int) -> int {\n\theld := read()\n" ++
        "\tswitch flag {\n\tcase 1:\n\t\treturn work(held)\n\tcase:\n\t\treturn held\n\t}\n}\n";

    try testing.expect_quiet(@This(), .go, go);
    try testing.expect_quiet(@This(), .go, received);
    try testing.expect_quiet(@This(), .javascript, javascript);
    try testing.expect_quiet(@This(), .odin, odin);
}

test "a binding used in the case of a switch is not confined" {
    const go = "package main\n\nfunc run(flag bool) int {\n\theld := read()\n\tswitch {\n" ++
        "\tcase flag:\n\t\treturn 1\n\tcase held == 2:\n\t\treturn held\n\t}\n\treturn 3\n}\n";

    const sent = "package main\n\nfunc run(first chan int) int {\n\theld := read()\n\tselect {\n" ++
        "\tcase first <- held:\n\t\treturn 1\n\tdefault:\n\t\treturn 2\n\t}\n}\n";

    const javascript = "function run(flag, data) {\n    const held = data.options;\n" ++
        "    switch (flag) {\n        case held: {\n            return 1;\n        }\n" ++
        "        default:\n            return 2;\n    }\n}\n";

    const odin = "package main\n\nrun :: proc(flag: bool) -> int {\n\theld := read()\n" ++
        "\tswitch {\n\tcase flag:\n\t\treturn 1\n\tcase held == 2:\n\t\treturn held\n" ++
        "\t}\n\treturn 3\n}\n";

    try testing.expect_quiet(@This(), .go, go);
    try testing.expect_quiet(@This(), .go, sent);
    try testing.expect_quiet(@This(), .javascript, javascript);
    try testing.expect_quiet(@This(), .odin, odin);
}

test "a binding used in one arm of a switch is confined to that arm" {
    const go = "package main\n\nfunc run(flag int) int {\n\theld := read()\n\tswitch flag {\n" ++
        "\tcase 1:\n\t\twork(held)\n\t\treturn held\n\tdefault:\n\t\treturn 2\n\t}\n}\n";

    const received = "package main\n\nfunc run(first chan int) int {\n\theld := read()\n" ++
        "\tselect {\n\tcase value := <-first:\n\t\treturn value + held\n\tdefault:\n" ++
        "\t\treturn 2\n\t}\n}\n";

    const typed = "package main\n\nfunc run(flag any) int {\n\theld := read()\n" ++
        "\tswitch flag.(type) {\n\tcase int:\n\t\treturn 1\n\tcase string:\n" ++
        "\t\treturn held\n\t}\n\treturn 3\n}\n";

    const javascript = "function run(flag, data) {\n    const held = data.options;\n" ++
        "    switch (flag) {\n        case 1: {\n            work(held);\n" ++
        "            return held;\n        }\n        default:\n            return 2;\n" ++
        "    }\n}\n";

    const odin = "package main\n\nrun :: proc(flag: int) -> int {\n\theld := read()\n" ++
        "\tswitch flag {\n\tcase 1:\n\t\twork(held)\n\t\treturn held\n\tcase:\n" ++
        "\t\treturn 2\n\t}\n}\n";

    try expect_one(.go, go, "opens on line 6;");
    try expect_one(.go, received, "opens on line 6;");
    try expect_one(.go, typed, "opens on line 8;");
    try expect_one(.javascript, javascript, "opens on line 4;");
    try expect_one(.odin, odin, "opens on line 6;");
}

test "a block that changes how its statements run is no place to move a binding" {
    const unchecked = "fn run(slice: &[u8]) -> u8 {\n    let held = slice[0];\n    work();\n" ++
        "    unsafe { read(held) }\n}\n";

    const deferred = "fn later(slice: &[u8]) {\n    let held = slice[0];\n    work();\n" ++
        "    async move {\n        let _ = held;\n    };\n}\n";

    const asserted = "pub fn run(slice: []const u8) void {\n    const held = slice[0];\n" ++
        "    work();\n    nosuspend {\n        read(held);\n    }\n}\n";

    const tagged = "package main\n\nrun :: proc(slice: []u8) -> u8 {\n\theld := slice[0]\n" ++
        "\twork()\n\t#no_bounds_check {\n\t\treturn read(held)\n\t}\n}\n";

    const bare = "fn bare(slice: &[u8]) -> u8 {\n    let held = slice[0];\n    work();\n" ++
        "    {\n        let doubled = held * 2;\n        work();\n        doubled\n    }\n}\n";

    try testing.expect_quiet(@This(), .rust, unchecked);
    try testing.expect_quiet(@This(), .rust, deferred);
    try testing.expect_quiet(@This(), .zig, asserted);
    try testing.expect_quiet(@This(), .odin, tagged);
    try expect_one(.rust, bare, "opens on line 4;");
}

test "a name after a member operator is no use of the binding" {
    const measured = "fn run(query: &Query, other: &mut Vec<u8>) {\n" ++
        "    let sort = query.read();\n    work();\n    work();\n    work();\n" ++
        "    work();\n    work();\n" ++
        "    other.sort();\n    work();\n    finish(sort);\n}\n";

    const confined = "fn run(flag: bool, other: *Other) void {\n    const held = read();\n" ++
        "    if (flag) {\n        work(held);\n    }\n    other.held = 1;\n}\n";

    const chained = "function run(flag, other) {\n    const held = read();\n" ++
        "    if (flag) {\n        work(held);\n    }\n    return other?.held;\n}\n";

    const ranged = "fn run(items: []const u8, flag: bool) u8 {\n    const len = items.len;\n" ++
        "    if (flag) {\n        work(len);\n    }\n    return items[0..len][0];\n}\n";

    try expect_one(.rust, measured, "declared 8 statements before it is used");
    try expect_one(.zig, confined, "opens on line 3;");
    try expect_one(.javascript, chained, "opens on line 3;");
    try testing.expect_quiet(@This(), .zig, ranged);
}

test "a binding used in an else if arm and the arm after it is not confined" {
    const python = "def run(flag, other, held):\n    tweaked = held.copy()\n" ++
        "    if flag:\n        return False\n    elif other:\n        first = tweaked\n" ++
        "    else:\n        second = tweaked\n    return first, second\n";

    const javascript = "function run(flag, other, held) {\n    const tweaked = held.copy();\n" ++
        "    if (flag) {\n        return false;\n    } else if (other) {\n" ++
        "        work(tweaked);\n    } else {\n        rest(tweaked);\n    }\n}\n";

    const confined = "def run(flag, other, held):\n    tweaked = held.copy()\n" ++
        "    if flag:\n        return False\n    elif other:\n        first = tweaked\n" ++
        "        work(first)\n    else:\n        work(other)\n";

    const nested = "fn run(flag: bool, held: &Held) {\n    let value = held.read();\n" ++
        "    if flag {\n        if value.is_ok() {\n            work(value);\n        }\n" ++
        "    }\n}\n";

    try testing.expect_quiet(@This(), .python, python);
    try testing.expect_quiet(@This(), .javascript, javascript);
    try expect_one(.python, confined, "inside the block that opens on line");
    try expect_one(.rust, nested, "opens on line 3;");
}

test "an arm of a javascript switch without braces is not a block" {
    const source = "function run(flag, data) {\n    const held = data.options;\n" ++
        "    switch (flag) {\n        case 1:\n            work(held);\n" ++
        "            return held;\n        default:\n            return 2;\n    }\n}\n";

    try testing.expect_quiet(@This(), .javascript, source);
}

test "a rust binding initialized late is measured and never confined" {
    const borrowed = "fn run(flag: bool) -> usize {\n    let mut text = \"start\";\n" ++
        "    let held;\n\n    if flag {\n        held = String::from(\"other\");\n" ++
        "        text = &held;\n    }\n\n    text.len()\n}\n";

    const typed = "fn run(flag: bool) -> usize {\n    let mut text: &str = \"start\";\n" ++
        "    let held: String;\n\n    if flag {\n        held = String::from(\"other\");\n" ++
        "        text = &held;\n    }\n\n    text.len()\n}\n";

    const distant = "fn run() -> u32 {\n    let held;\n    work(1);\n    work(2);\n" ++
        "    work(3);\n    work(4);\n    work(5);\n    held = read();\n    held\n}\n";

    try testing.expect_quiet(@This(), .rust, borrowed);
    try testing.expect_quiet(@This(), .rust, typed);
    try expect_one(.rust, distant, "declared 6 statements before");
}

test "a binding whose address the block stores outside it is not confined" {
    const odin = "package main\n\nrun :: proc(text: []byte, flag: bool) -> int {\n" ++
        "\tbuffer: [8]byte\n\theld: []byte\n\tswitch flag {\n\tcase true:\n\t\theld = text\n" ++
        "\tcase false:\n\t\theld = copy_to(buffer[:], text)\n\t}\n\treturn len(held)\n}\n";

    const pointed = "package main\n\nrun :: proc(flag: bool) -> int {\n\tcount := read()\n" ++
        "\tpointer: ^int\n\tif flag {\n\t\tpointer = &count\n\t}\n\treturn pointer^\n}\n";

    const rust = "fn run(flag: bool) -> usize {\n    let held = String::from(\"other\");\n" ++
        "    let mut text = \"start\";\n\n    if flag {\n        text = &held;\n    }\n\n" ++
        "    text.len()\n}\n";

    const zig = "fn run(flag: bool) u32 {\n    var held: u32 = read();\n" ++
        "    var pointer: ?*u32 = null;\n\n    if (flag) {\n        pointer = &held;\n    }\n\n" ++
        "    return pointer.?.*;\n}\n";

    const sliced = "fn run(reader: *Reader, flag: bool) !u32 {\n" ++
        "    var buffer: [512]u8 = undefined;\n    var source = reader;\n\n    if (flag) {\n" ++
        "        source = try decode(reader, buffer[0..]);\n    }\n\n" ++
        "    return source.read();\n}\n";

    try testing.expect_quiet(@This(), .odin, odin);
    try testing.expect_quiet(@This(), .odin, pointed);
    try testing.expect_quiet(@This(), .rust, rust);
    try testing.expect_quiet(@This(), .zig, zig);
    try testing.expect_quiet(@This(), .zig, sliced);
}

test "a binding whose address stays inside the block is confined" {
    const go = "package main\n\nfunc run(flag bool) int {\n\theld := read()\n" ++
        "\tpointer := new(int)\n\tif flag {\n\t\tpointer = &held\n\t}\n\treturn *pointer\n}\n";

    const rust = "fn run(flag: bool) -> usize {\n    let held = String::from(\"other\");\n\n" ++
        "    if flag {\n        let text: &str;\n        text = &held;\n" ++
        "        return text.len();\n    }\n\n    0\n}\n";

    const zig = "fn run(flag: bool) !u32 {\n    var buffer: [16]u8 = undefined;\n\n" ++
        "    if (flag) {\n        var writer: Writer = .fixed(&buffer);\n" ++
        "        _ = try writer.write(&buffer);\n        return writer.end;\n    }\n\n" ++
        "    return 0;\n}\n";

    const masked = "fn run(flag: bool) u32 {\n    const held = read();\n" ++
        "    var mask: u32 = 4;\n\n    if (flag) {\n        mask = mask & held;\n    }\n\n" ++
        "    return mask;\n}\n";

    try expect_one(.go, go, "opens on line 6;");
    try expect_one(.rust, rust, "opens on line 4;");
    try expect_one(.zig, zig, "opens on line 4;");
    try expect_one(.zig, masked, "opens on line 5;");
}

test "the statements of a switch arm are measured" {
    const odin = "package main\n\nrun :: proc(kind: int) -> int {\n\tswitch kind {\n\tcase 1:\n" ++
        "\t\theld := read()\n\t\twork(1)\n\t\twork(2)\n\t\twork(3)\n\t\twork(4)\n\t\twork(5)\n" ++
        "\t\treturn held\n\tcase:\n\t\treturn 2\n\t}\n\treturn 3\n}\n";

    const javascript = "function run(kind) {\n    switch (kind) {\n        case 1:\n" ++
        "            const held = read();\n            work(1);\n            work(2);\n" ++
        "            work(3);\n            work(4);\n            work(5);\n" ++
        "            return held;\n        default:\n            return 2;\n    }\n}\n";

    const shared = "function run(kind, flag) {\n    switch (kind) {\n        case 1:\n" ++
        "            const held = read();\n            if (flag) {\n" ++
        "                work(held);\n            }\n        case 2:\n" ++
        "            return held;\n    }\n}\n";

    try expect_one(.odin, odin, "declared 6 statements before it is used");
    try expect_one(.javascript, javascript, "declared 6 statements before it is used");
    try testing.expect_quiet(@This(), .javascript, shared);
}

test "a binding read after the block that declares it is not confined" {
    const hoisted = "function run(flag, other) {\n    if (flag) {\n        var held = read();\n" ++
        "        if (other) {\n            work(held);\n        }\n    }\n    return held;\n}\n";

    const scoped = "function run(flag, other) {\n    if (flag) {\n        const held = read();\n" ++
        "        if (other) {\n            work(held);\n        }\n    }\n    return flag;\n}\n";

    const module = "if flag:\n    held = read()\n    if other:\n        work(held)\n\n" ++
        "print(held)\n";

    const ended = "if flag:\n    _held = read()\n    if other:\n        work(_held)\n\n" ++
        "print(flag)\n";

    const class = "class Inner:\n    if flag:\n        held = read()\n        if other:\n" ++
        "            work(held)\n\n    print(held)\n";

    try testing.expect_quiet(@This(), .javascript, hoisted);
    try expect_one(.javascript, scoped, "opens on line 4;");
    try testing.expect_quiet(@This(), .python, module);
    try expect_one(.python, ended, "opens on line 3;");
    try testing.expect_quiet(@This(), .python, class);
}

test "a binding the next iteration reads is not confined" {
    const carried = "def run(requests, flag):\n    request = requests.pop()\n" ++
        "    while requests:\n        send(request)\n        request = requests.pop()\n" ++
        "        if flag:\n            work(request)\n";

    const condition = "def run(flag):\n    more = True\n    while more:\n        more = read()\n" ++
        "        if flag:\n            work(more)\n";

    const hoisted = "function run(items, flag) {\n    for (const item of items) {\n" ++
        "        if (held) {\n            show(held);\n        }\n" ++
        "        var held = item.next;\n        if (flag) {\n" ++
        "            work(held);\n        }\n    }\n}\n";

    const reused = "def run(items, flag):\n    for item in items:\n        held = first(item)\n" ++
        "        show(held)\n        held = second(item)\n        if flag:\n" ++
        "            work(held)\n";

    const fresh = "def run(items, flag):\n    for item in items:\n        held = first(item)\n" ++
        "        show(held)\n        other = second(item)\n        if flag:\n" ++
        "            work(other)\n";

    const nested = "def run(lists, flag):\n    for items in lists:\n        held = None\n" ++
        "        for item in items:\n            if held:\n                show(held)\n" ++
        "            held = item.next\n            if flag:\n" ++
        "                work(held)\n";

    try testing.expect_quiet(@This(), .python, carried);
    try testing.expect_quiet(@This(), .python, condition);
    try testing.expect_quiet(@This(), .python, nested);
    try testing.expect_quiet(@This(), .python, reused);
    try testing.expect_quiet(@This(), .javascript, hoisted);
    try expect_one(.python, fresh, "opens on line 6;");
}

test "a binding a closure above it reads is not confined" {
    const python = "def run(flag):\n    def show():\n        return held\n\n    held = read()\n" ++
        "    if flag:\n        work(held)\n    return show()\n";

    const javascript = "function run(flag) {\n    const show = () => held;\n" ++
        "    const held = read();\n    if (flag) {\n        work(held);\n    }\n" ++
        "    return show();\n}\n";

    const another = "def run(flag):\n    def show(held):\n        return held\n\n" ++
        "    held = read()\n    if flag:\n        work(held)\n    return show(1)\n";

    const defaulted = "def run(items, flag):\n    held = first()\n\n" ++
        "    def show(value=held):\n        return value\n\n" ++
        "    total = [held for one in items]\n    held = second()\n    if flag:\n" ++
        "        work(held)\n    return show(total)\n";

    const distant = "def run():\n    def show():\n        calls[0] += 1\n\n    calls = [0]\n" ++
        "    show()\n    show()\n    show()\n    show()\n    show()\n    return calls\n";

    try testing.expect_quiet(@This(), .python, python);
    try testing.expect_quiet(@This(), .javascript, javascript);
    try testing.expect_quiet(@This(), .python, distant);
    try testing.expect_quiet(@This(), .python, defaulted);
    try expect_one(.python, another, "opens on line 6;");
}

test "an assignment to a global or nonlocal name declares nothing" {
    const global = "def run(flag):\n    global held\n    held = read()\n    if flag:\n" ++
        "        work(held)\n";

    const distant = "def run():\n    global held\n    held = read()\n    work(1)\n    work(2)\n" ++
        "    work(3)\n    work(4)\n    work(5)\n    return held\n";

    const nonlocal = "def run(flag):\n    count = 0\n\n    def inner():\n" ++
        "        nonlocal count\n        count = read()\n        if flag:\n" ++
        "            work(count)\n\n    inner()\n    return count\n";

    try testing.expect_quiet(@This(), .python, global);
    try testing.expect_quiet(@This(), .python, distant);
    try testing.expect_quiet(@This(), .python, nonlocal);
}

test "a write in another arm leaves a binding confined" {
    const go = "package main\n\nfunc run(state *State, flag bool) int {\n" ++
        "\tbefore := state.value\n\tif flag {\n\t\tstate.value = 9\n\t} else {\n" ++
        "\t\treturn before\n\t}\n\treturn state.value\n}\n";

    const rust = "impl Held {\n    fn run(&mut self, flag: bool) -> usize {\n" ++
        "        let before = self.value;\n        if flag {\n            self.value = 9;\n" ++
        "        } else {\n            return before;\n        }\n        3\n    }\n}\n";

    const clause = "package main\n\nfunc run(state *State, kind int) int {\n" ++
        "\tbefore := state.value\n\tswitch kind {\n\tcase 1:\n\t\tstate.value = 9\n" ++
        "\tcase 2:\n\t\treturn before\n\t}\n\treturn state.value\n}\n";

    try expect_one(.go, go, "opens on line 7;");
    try expect_one(.rust, rust, "opens on line 6;");
    try expect_one(.go, clause, "opens on line 8;");
}

test "a write in an arm that runs into the next one keeps a binding out of it" {
    const go = "package main\n\nfunc run(state *State) int {\n\tbefore := state.value\n" ++
        "\tswitch {\n\tcase state.flag:\n\t\tstate.value = 9\n\t\tfallthrough\n" ++
        "\tcase state.other:\n\t\treturn before\n\t}\n\treturn 0\n}\n";

    const odin = "package main\n\nrun :: proc(state: ^State) -> int {\n" ++
        "\tbefore := state.value\n\tswitch {\n\tcase state.flag:\n\t\tstate.value = 9\n" ++
        "\t\tfallthrough\n\tcase state.other:\n\t\treturn before\n\t}\n\treturn 0\n}\n";

    const javascript = "function run(state, kind) {\n    const before = state.value;\n" ++
        "    switch (kind) {\n        case 1: {\n            state.value = 9;\n        }\n" ++
        "        case 2: {\n            return before;\n        }\n    }\n    return 0;\n}\n";

    const zig = "fn run(state: *State, kind: u32) u32 {\n    const before = state.value;\n\n" ++
        "    sw: switch (kind) {\n        1 => {\n            state.value = 9;\n" ++
        "            continue :sw 2;\n        },\n        else => {\n" ++
        "            return before;\n        },\n    }\n}\n";

    const returning = "fn run(state: *State, kind: u32) u32 {\n" ++
        "    const before = state.value;\n\n    sw: switch (kind) {\n        2 => {\n" ++
        "            return before;\n        },\n        else => {\n" ++
        "            state.value = 9;\n            continue :sw 2;\n        },\n    }\n}\n";

    const unlabelled = "fn run(state: *State, kind: u32) u32 {\n" ++
        "    const before = state.value;\n\n    switch (kind) {\n        1 => {\n" ++
        "            state.value = 9;\n        },\n        else => {\n" ++
        "            return before;\n        },\n    }\n}\n";

    try testing.expect_quiet(@This(), .go, go);
    try testing.expect_quiet(@This(), .odin, odin);
    try testing.expect_quiet(@This(), .javascript, javascript);
    try testing.expect_quiet(@This(), .zig, zig);
    try testing.expect_quiet(@This(), .zig, returning);
    try expect_one(.zig, unlabelled, "opens on line 8;");
}

test "a binding whose value is a type is a definition" {
    const calls = "    work(1);\n    work(2);\n    work(3);\n    work(4);\n    work(5);\n";

    const zig = "fn run() void {\n    const callbacks = struct {\n        fn show() void {}\n" ++
        "    };\n" ++ calls ++ "    attach(callbacks.show);\n}\n";

    const typed = "fn run() void {\n    const held: struct { count: u32 } = read();\n" ++ calls ++
        "    attach(held.count);\n}\n";

    const javascript = "function run() {\n    const callbacks = class {\n" ++
        "        show() {}\n    };\n" ++ calls ++ "    attach(callbacks);\n}\n";

    try testing.expect_quiet(@This(), .zig, zig);
    try expect_one(.zig, typed, "declared 6 statements before it is used");
    try testing.expect_quiet(@This(), .javascript, javascript);
}

test "a python binding used only in a finally or with block is not confined" {
    const cleanup = "def run():\n    token = DEPTH.set(1)\n    try:\n        work()\n" ++
        "    finally:\n        DEPTH.reset(token)\n";

    const raises = "def run(value):\n    held = make(value)\n" ++
        "    with pytest.raises(ValueError):\n        work(held)\n";

    const async_with = "async def run(value):\n    held = make(value)\n" ++
        "    async with lock():\n        work(held)\n";

    try testing.expect_quiet(@This(), .python, cleanup);
    try testing.expect_quiet(@This(), .python, raises);
    try testing.expect_quiet(@This(), .python, async_with);
}

test "a zig binding read before a mutating call, address-of call, or memset is a snapshot" {
    const mutating_method = "const Scanner = struct {\n    index: u32,\n\n" ++
        "    fn next(self: *Scanner) void {\n        self.index += 1;\n    }\n\n" ++
        "    fn run(self: *Scanner, flag: bool) u32 {\n        const start = self.index;\n" ++
        "        self.next();\n        if (flag) {\n            return start;\n        }\n" ++
        "        return 0;\n    }\n};\n";

    const readonly_method = "const Scanner = struct {\n    index: u32,\n\n" ++
        "    fn peek(self: *const Scanner) u32 {\n        return self.index;\n    }\n\n" ++
        "    fn run(self: *Scanner, flag: bool) u32 {\n        const start = self.index;\n" ++
        "        _ = self.peek();\n        if (flag) {\n            return start;\n        }\n" ++
        "        return 0;\n    }\n};\n";

    const by_address = "fn run(count: *u32, flag: bool) u32 {\n    var local = count.*;\n" ++
        "    const before = local;\n    bump(&local);\n    if (flag) {\n" ++
        "        return before;\n    }\n    return local;\n}\n";

    const memset = "fn run(items: []u8, flag: bool) u8 {\n    const first = items[0];\n" ++
        "    @memset(items, 0);\n    if (flag) {\n        return first;\n    }\n" ++
        "    return 0;\n}\n";

    try testing.expect_quiet(@This(), .zig, mutating_method);
    try expect_one(.zig, readonly_method, "opens on line 11;");
    try testing.expect_quiet(@This(), .zig, by_address);
    try testing.expect_quiet(@This(), .zig, memset);
}

test "TIGER-533 a zig binding read before its source is passed to a mutable pointer is a snapshot" {
    const head = "const Scanner = struct {\n    index: u32,\n\n" ++
        "    fn next(self: *Scanner) void {\n        self.index += 1;\n    }\n\n" ++
        "    fn peek(self: *const Scanner) u32 {\n        return self.index;\n    }\n};\n\n" ++
        "fn next_free(scanner: *align(4) Scanner) void {\n    scanner.index += 1;\n}\n\n" ++
        "fn peek_free(scanner: *align(4) const Scanner) u32 {\n    return scanner.index;\n}\n\n" ++
        "fn next_held(scanner: ?*Scanner) void {\n    scanner.?.index += 1;\n}\n\n" ++
        "fn run(self: *Scanner, flag: bool) u32 {\n    const start = self.index;\n    ";

    const tail = ";\n    if (flag) {\n        return start;\n    }\n    return 0;\n}\n";

    const writes = [_][]const u8{
        "Scanner.next(self)",
        "next_free(self)",
        "next_held(self)",
        "self.next()",
    };

    const reads = [_][]const u8{
        "_ = Scanner.peek(self)",
        "_ = peek_free(self)",
        "_ = self.peek()",
    };

    inline for (writes) |call| {
        try testing.expect_quiet(@This(), .zig, head ++ call ++ tail);
    }

    inline for (reads) |call| {
        try expect_one(.zig, head ++ call ++ tail, "the binding is used only inside the block");
    }

    const counter = "fn bump(value: *u32) void {\n    value.* += 1;\n}\n\n" ++
        "fn run(counter: *u32, flag: bool) u32 {\n    const before = counter.*;\n" ++
        "    bump(counter);\n    if (flag) {\n        return before;\n    }\n" ++
        "    return 0;\n}\n";

    try testing.expect_quiet(@This(), .zig, counter);
}

test "a python binding read before a mutating method call is a snapshot" {
    const refreshed = "def run(order, flag):\n    status = order.status\n" ++
        "    order.refresh_from_db()\n    if flag:\n        work(status)\n";

    const sorted = "def run(items, flag):\n    first = items[0]\n    items.sort()\n" ++
        "    if flag:\n        work(first)\n";

    const appended = "def run(items, flag):\n    count = len(items)\n    items.append(1)\n" ++
        "    if flag:\n        work(count)\n";

    const aliased = "def run(items, flag):\n    alias = items\n    items.append(1)\n" ++
        "    if flag:\n        work(alias)\n";

    try testing.expect_quiet(@This(), .python, refreshed);
    try testing.expect_quiet(@This(), .python, sorted);
    try testing.expect_quiet(@This(), .python, appended);
    try expect_one(.python, aliased, "opens on line 4;");
}

test "a string, comment, or python keyword argument name is not a use" {
    const string_use = "def run(value):\n    held = value + 1\n    step(\"held\")\n" ++
        "    work(1)\n    work(2)\n    work(3)\n    work(4)\n    work(5)\n    work(held)\n";

    const keyword_dist = "def run(value):\n    held = value + 1\n    step(held=1)\n" ++
        "    work(1)\n    work(2)\n    work(3)\n    work(4)\n    work(5)\n    work(held)\n";

    const keyword_scope = "def run(value, flag):\n    held = value + 1\n    if flag:\n" ++
        "        work(held)\n    step(held=1)\n";

    const keyword_value = "def run(value, flag):\n    held = value + 1\n    if flag:\n" ++
        "        work(held)\n    step(held=held)\n";

    const zig_string = "fn run(value: u32) u32 {\n    const held = value + 1;\n" ++
        "    work(\"held\");\n    work(1);\n    work(2);\n    work(3);\n    work(4);\n" ++
        "    work(5);\n    return held;\n}\n";

    try expect_one(.python, string_use, "declared 7 statements before it is used");
    try expect_one(.python, keyword_dist, "declared 7 statements before it is used");
    try expect_one(.python, keyword_scope, "opens on line 3;");
    try testing.expect_quiet(@This(), .python, keyword_value);
    try expect_one(.zig, zig_string, "declared 7 statements before it is used");
}

test "a python binding used only in an except body is confined" {
    const confined = "def run(value):\n    held = fetch(value)\n    try:\n        work()\n" ++
        "    except ValueError:\n        log(held)\n";

    const header = "def run(value):\n    held = fetch(value)\n    try:\n        work()\n" ++
        "    except held:\n        log(1)\n";

    try expect_one(.python, confined, "declare it inside");
    try testing.expect_quiet(@This(), .python, header);
}

test "a zig constant literal naming a type and an anonymous struct function are exempt" {
    const typed_literals = "fn run(x: u32) void {\n" ++
        "    const kinds = [_]Kind{ .first, .second };\n" ++
        "    const single = Kind.first;\n" ++
        "    const point = Point{ .x = 1, .y = 2 };\n" ++
        "    const local = struct {\n        fn g() void {}\n    }.g;\n" ++
        "    work(x);\n    work(x);\n    work(x);\n    work(x);\n    work(x);\n    work(x);\n" ++
        "    use(kinds, single, point, local);\n}\n";

    const non_literal = "fn run(value: u32) void {\n" ++
        "    const point = Point{ .x = value, .y = 2 };\n" ++
        "    work(1);\n    work(2);\n    work(3);\n    work(4);\n    work(5);\n    work(6);\n" ++
        "    use(point);\n}\n";

    const struct_call = "fn run() void {\n" ++
        "    const held = struct {\n        fn make() u32 {\n            return 1;\n" ++
        "        }\n    }.make();\n" ++
        "    work(1);\n    work(2);\n    work(3);\n    work(4);\n    work(5);\n    work(6);\n" ++
        "    use(held);\n}\n";

    try testing.expect_quiet(@This(), .zig, typed_literals);
    try expect_one(.zig, non_literal, "declared 7 statements before it is used");
    try expect_one(.zig, struct_call, "declared 7 statements before it is used");
}

test "python module level and class bodies are measured like other statement lists" {
    const module_dist = "held = read()\nwork(1)\nwork(2)\nwork(3)\nwork(4)\nwork(5)\n" ++
        "work(6)\nwork(held)\n";

    const module_scope = "_held = read()\nif flag:\n    work(_held)\n";

    const class_dist = "class Inner:\n    held = read()\n    work(1)\n    work(2)\n" ++
        "    work(3)\n    work(4)\n    work(5)\n    work(6)\n    work(held)\n";

    try expect_one(.python, module_dist, "declared 7 statements before it is used");
    try expect_one(.python, module_scope, "opens on line 2;");
    try expect_one(.python, class_dist, "declared 7 statements before it is used");
}

test "TIGER-669 a public name bound in a block at python module scope is not confined" {
    const quiet =
        \\if settings.SHOP_ENABLED:
        \\    urlpatterns = [index]
        \\
        \\    if settings.DEBUG:
        \\        urlpatterns += [debug]
        \\
        \\try:
        \\    from shop.factory import create_app
        \\except ImportError:
        \\    create_app = None
        \\else:
        \\    app = create_app()
        \\
        \\    if settings.SERVE:
        \\        serve(app)
        \\
        \\with suppress(ImportError):
        \\    router = DefaultRouter()
        \\
        \\    if DefaultRouter.include_root_view:
        \\        router.register("items", object)
        \\
        \\for name in names:
        \\    seen = name
        \\
        \\    if name:
        \\        serve(seen)
        \\
        \\if __name__ == "__main__":
        \\    serve(1)
        \\else:
        \\    handler = create_app()
        \\
        \\    if settings.SERVE:
        \\        serve(handler)
        \\
        \\
        \\class Page:
        \\    if settings.DEBUG:
        \\        size = 1
        \\
        \\        if settings.SERVE:
        \\            serve(size)
        \\
    ;

    const loud =
        \\if settings.SHOP_ENABLED:
        \\    _patterns = [index]
        \\
        \\    if settings.DEBUG:
        \\        serve(_patterns)
        \\
        \\if __name__ == "__main__":
        \\    app = create_app()
        \\
        \\    if settings.SERVE:
        \\        serve(app)
        \\
        \\
        \\def run():
        \\    if settings.SHOP_ENABLED:
        \\        held = [index]
        \\
        \\        if settings.DEBUG:
        \\            serve(held)
        \\
    ;

    try testing.expect_quiet(@This(), .python, quiet);
    try testing.expect_anchors(@This(), .python, loud, &.{ .{ 2, 5 }, .{ 8, 5 }, .{ 16, 9 } });
}

test "a public python module binding or class field is not confined to a nested block" {
    const urls = "urlpatterns = [path(\"\", index)]\nif settings.DEBUG:\n" ++
        "    urlpatterns += static_urls\n";

    const app = "app = create_app()\nif __name__ == \"__main__\":\n    uvicorn.run(app)\n";

    const class_field = "class Settings:\n    items = [1]\n    if flag:\n" ++
        "        items += [2]\n";

    const class_private = "class Settings:\n    _items = [1]\n    if flag:\n" ++
        "        _items += [2]\n";

    const module_far = "urlpatterns = [path(\"\", index)]\nwork(1)\nwork(2)\nwork(3)\n" ++
        "work(4)\nwork(5)\nwork(6)\nif settings.DEBUG:\n    urlpatterns += static_urls\n";

    const private_scope = "_cache = []\nif flag:\n    _cache.append(1)\n";

    try testing.expect_quiet(@This(), .python, urls);
    try testing.expect_quiet(@This(), .python, app);
    try testing.expect_quiet(@This(), .python, class_field);
    try testing.expect_quiet(@This(), .python, class_private);
    try expect_one(.python, module_far, "declared 7 statements before it is used");
    try expect_one(.python, private_scope, "opens on line 2;");
}

test "a python clock reading is a snapshot for both distance and scope" {
    const tail = "\n    work(1)\n    work(2)\n    work(3)\n    work(4)\n    work(5)\n" ++
        "    work(6)\n    log(started)\n";

    const clocks = [_][]const u8{
        "time.perf_counter()",
        "time.perf_counter_ns()",
        "time.monotonic()",
        "time.monotonic_ns()",
        "time.time()",
        "time.time_ns()",
        "time.process_time()",
        "time.thread_time()",
        "time.localtime()",
        "time.localtime(None)",
        "timezone.now()",
        "timezone.localdate()",
        "timezone.localdate(timezone=tz)",
        "timezone.localdate(None, tz)",
        "timezone.localdate(value=None, timezone=tz)",
        "timezone.localtime()",
        "timezone.localtime(timezone=tz)",
        "datetime.now()",
        "datetime.utcnow()",
        "datetime.datetime.now()",
        "date.today()",
        "loop.time()",
        "event_loop.time()",
        "self._loop.time()",
        "asyncio.get_running_loop().time()",
        "asyncio.get_event_loop().time()",
    };

    inline for (clocks) |call| {
        const distant = "def run(self, loop, event_loop, tz):\n    started = " ++ call ++ tail;

        try testing.expect_quiet(@This(), .python, distant);
    }

    const handler = "def run():\n    started = time.perf_counter()\n    try:\n        work()\n" ++
        "    except ValueError:\n        log(time.perf_counter() - started)\n";

    const imported = "from django.utils.timezone import now\n\ndef run():\n    started = now()" ++
        tail;

    const bare = "from time import perf_counter\n\ndef run():\n    started = perf_counter()" ++
        tail;

    const not_clock = "def run(dt):\n    tod = dt.time()\n    work(1)\n    work(2)\n" ++
        "    work(3)\n    work(4)\n    work(5)\n    work(6)\n    return tod\n";

    try testing.expect_quiet(@This(), .python, handler);
    try testing.expect_quiet(@This(), .python, imported);
    try testing.expect_quiet(@This(), .python, bare);
    try expect_one(.python, not_clock, "declared 7 statements before it is used");
}

test "django localdate, localtime, time.localtime, and loop.time clock readings" {
    const tail = "\n    work(1)\n    work(2)\n    work(3)\n    work(4)\n    work(5)\n" ++
        "    work(6)\n    log(started)\n";

    const imported_localdate = "from django.utils.timezone import localdate\n\n" ++
        "def run():\n    started = localdate()" ++ tail;

    const imported_localtime = "from django.utils.timezone import localtime as lt\n\n" ++
        "def run():\n    started = lt()" ++ tail;

    const imported_time_local = "from time import localtime\n\n" ++
        "def run():\n    started = localtime()" ++ tail;

    const aliased_timezone = "from django.utils import timezone as tz\n\n" ++
        "def run():\n    started = tz.localdate()" ++ tail;

    const aliased_time = "import time as t\n\ndef run():\n    started = t.localtime()" ++ tail;

    try testing.expect_quiet(@This(), .python, imported_localdate);
    try testing.expect_quiet(@This(), .python, imported_localtime);
    try testing.expect_quiet(@This(), .python, imported_time_local);
    try testing.expect_quiet(@This(), .python, aliased_timezone);
    try testing.expect_quiet(@This(), .python, aliased_time);

    const conversions = [_][]const u8{
        "timezone.localtime(value)",
        "timezone.localtime(value=value)",
        "timezone.localdate(value)",
        "timezone.localdate(value, tz)",
        "timezone.localdate(value=value, timezone=tz)",
        "time.localtime(secs)",
        "loop.time(secs)",
    };

    inline for (conversions) |call| {
        const distant = "def run(loop, value, secs, tz):\n    started = " ++ call ++ tail;

        try expect_one(.python, distant, "declared 7 statements before it is used");
    }

    const imported_convert = "from django.utils.timezone import localtime\n\n" ++
        "def run(value):\n    started = localtime(value)" ++ tail;

    const time_convert = "from time import localtime\n\n" ++
        "def run(secs):\n    started = localtime(secs)" ++ tail;

    try expect_one(.python, imported_convert, "declared 7 statements before it is used");
    try expect_one(.python, time_convert, "declared 7 statements before it is used");
}

test "a zig clock reading is a snapshot for both distance and scope" {
    const tail = ";\n    work(1);\n    work(2);\n    work(3);\n    work(4);\n    work(5);\n" ++
        "    work(6);\n    report(started);\n}\n";

    const clocks = [_][]const u8{
        "std.Io.Timestamp.now(io, .awake)",
        "std.Io.Clock.real.now(io)",
        "std.time.nanoTimestamp()",
        "std.time.milliTimestamp()",
        "std.time.microTimestamp()",
        "std.time.timestamp()",
        "timer.read()",
        "timer.lap()",
    };

    inline for (clocks) |call| {
        const distant = "fn run(io: std.Io, timer: *std.time.Timer) void {\n    const started = " ++
            call ++ tail;

        try testing.expect_quiet(@This(), .zig, distant);
    }

    const scoped = "fn run(io: std.Io, flag: bool) void {\n" ++
        "    const started = std.Io.Timestamp.now(io, .awake);\n    if (flag) {\n" ++
        "        report(started);\n    }\n}\n";

    const started_timer = "fn run() !u64 {\n    var timer = try std.time.Timer.start();\n" ++
        "    work(1);\n    work(2);\n    work(3);\n    work(4);\n    work(5);\n    work(6);\n" ++
        "    return timer.read();\n}\n";

    const reader_read = "fn run(reader: *Reader) u32 {\n    const held = reader.read();\n" ++
        "    work(1);\n    work(2);\n    work(3);\n    work(4);\n    work(5);\n    work(6);\n" ++
        "    return held;\n}\n";

    const worker_start = "fn run(worker: *Worker) u32 {\n    const held = worker.start();\n" ++
        "    work(1);\n    work(2);\n    work(3);\n    work(4);\n    work(5);\n    work(6);\n" ++
        "    return held;\n}\n";

    try testing.expect_quiet(@This(), .zig, scoped);
    try testing.expect_quiet(@This(), .zig, started_timer);
    try expect_one(.zig, reader_read, "declared 7 statements before it is used");
    try expect_one(.zig, worker_start, "declared 7 statements before it is used");
}

test "a python binding is not used by a name shadowed in a nested scope" {
    const gap = "    work(1)\n    work(2)\n    work(3)\n    work(4)\n    work(5)\n" ++
        "    work(6)\n";

    const parameter = "def outer():\n    held = read()\n" ++ gap ++
        "    def run(held):\n        return held\n";

    const lambda = "def outer():\n    held = read()\n" ++ gap ++
        "    fn = lambda held: held\n    return fn\n";

    const comp = "def outer(xs):\n    held = read()\n" ++ gap ++
        "    return [held for held in xs]\n";

    const local = "def outer():\n    held = read()\n" ++ gap ++
        "    def run():\n        held = 1\n        return held\n    return run\n";

    try testing.expect_quiet(@This(), .python, parameter);
    try testing.expect_quiet(@This(), .python, lambda);
    try testing.expect_quiet(@This(), .python, comp);
    try testing.expect_quiet(@This(), .python, local);

    const method_parameter = "class Engine:\n    name: str\n" ++ gap ++
        "    def connect(self, name):\n        return name\n";

    const method_free = "class Engine:\n    name: str\n" ++ gap ++
        "    def show(self):\n        return name\n";

    const method_assigned = "class Engine:\n    name = \"default\"\n" ++ gap ++
        "    def show(self):\n        return name\n";

    const method_format = "class Engine:\n    name: str\n" ++ gap ++
        "    def describe(self):\n        return \"{name}\".format(name=self.name)\n";

    try testing.expect_quiet(@This(), .python, method_parameter);
    try testing.expect_quiet(@This(), .python, method_free);
    try testing.expect_quiet(@This(), .python, method_assigned);
    try testing.expect_quiet(@This(), .python, method_format);
}

test "a python free variable in a nested scope still counts as a use" {
    const gap = "    work(1)\n    work(2)\n    work(3)\n    work(4)\n    work(5)\n" ++
        "    work(6)\n";

    const closure = "def outer():\n    held = read()\n" ++ gap ++
        "    def run():\n        return held\n    return run()\n";

    const comp_free = "def outer(xs):\n    held = read()\n" ++ gap ++
        "    return [held for item in xs]\n";

    const comp_iterator = "def outer():\n    held = read()\n" ++ gap ++
        "    return [held for held in held]\n";

    const default_argument = "def outer():\n    held = read()\n" ++ gap ++
        "    def run(held=held):\n        return held\n    return run()\n";

    const confined = "def outer(flag):\n    held = read()\n    if flag:\n        work(held)\n" ++
        "    def run(held):\n        return held\n";

    try expect_one(.python, closure, "declared 6 statements before it is used");
    try expect_one(.python, comp_free, "declared 7 statements before it is used");
    try expect_one(.python, comp_iterator, "declared 7 statements before it is used");
    try expect_one(.python, default_argument, "declared 6 statements before it is used");
    try expect_one(.python, confined, "opens on line 3;");
}

test "TIGER-1869 a python name in a quoted type is a use" {
    const gap = "    work(1)\n    work(2)\n    work(3)\n    work(4)\n    work(5)\n" ++
        "    work(6)\n";

    const annotation = "def run(value):\n    held = read()\n" ++ gap ++
        "    kept: \"list[held]\" = value\n    return kept\n";

    const parameter = "def run():\n    held = read()\n" ++ gap ++
        "    def inner(value: \"held\"):\n        return value\n    return inner\n";

    const nearest = "from typing import cast\ndef run(value):\n    held = read()\n" ++ gap ++
        "    work(cast(\"held\", value))\n    work(7)\n    return held\n";

    const confined = "from typing import cast\ndef run(value):\n    held = read()\n" ++
        "    if value:\n        return cast(\"list[held]\", value)\n    return value\n";

    const spread = "from typing import cast\ndef run(value):\n    held = read()\n" ++
        "    if value:\n        return held\n    return cast(\"list[held]\", value)\n";

    try expect_one(.python, annotation, "declared 6 statements before it is used");
    try expect_one(.python, parameter, "declared 6 statements before it is used");
    try expect_one(.python, nearest, "declared 7 statements before it is used");
    try expect_one(.python, confined, "opens on line 4;");
    try testing.expect_quiet(@This(), .python, spread);
}

test "TIGER-1869 a python name is used by each spelling with its normal form" {
    const gap = "    work(1)\n    work(2)\n    work(3)\n    work(4)\n    work(5)\n" ++
        "    work(6)\n";

    const declared = "def run():\n    \u{fb01}rst = read()\n" ++ gap ++ "    work(first)\n";
    const used = "def run():\n    first = read()\n" ++ gap ++ "    work(\u{fb01}rst)\n";

    try expect_one(.python, declared, "declared 7 statements before it is used");
    try expect_one(.python, used, "declared 7 statements before it is used");
}

test "TIGER-1869 a python class field is not measured to a line that quotes an outer name" {
    const head = "from typing import cast\ndef run(value):\n    size = value\n" ++
        "    class Held:\n        size = read()\n        work(1)\n        work(2)\n" ++
        "        work(3)\n        work(4)\n        work(5)\n        work(6)\n";

    const tail = "    return Held, size\n";
    const other = head ++ "        kept = [size, lambda: cast(\"other\", value)]\n" ++ tail;
    const outer = head ++ "        kept = [size, lambda: cast(\"size\", value)]\n" ++ tail;
    const spelled = head ++ "        kept = [size, lambda: \u{17f}ize]\n" ++ tail;

    try expect_one(.python, other, "declared 6 statements before it is used");
    try testing.expect_quiet(@This(), .python, outer);
    try testing.expect_quiet(@This(), .python, spelled);
}

test "a python call, await, or subscript is not confined to a try body" {
    const call = "def clean(name):\n    backend = load_backend(name)\n    try:\n" ++
        "        name = backend.clean(name)\n    except AttributeError:\n        pass\n" ++
        "    return name\n";

    const awaited = "async def clean(name):\n    backend = await load_backend\n    try:\n" ++
        "        name = backend.clean(name)\n    except AttributeError:\n        pass\n" ++
        "    return name\n";

    const indexed = "def clean(backends, name):\n    backend = backends[name]\n    try:\n" ++
        "        name = backend.clean(name)\n    except AttributeError:\n        pass\n" ++
        "    return name\n";

    const distant = "def clean(name):\n    backend = load_backend(name)\n    work(1)\n" ++
        "    work(2)\n    work(3)\n    work(4)\n    work(5)\n    work(6)\n    try:\n" ++
        "        name = backend.clean(name)\n    except AttributeError:\n        pass\n" ++
        "    return name\n";

    const literal = "def clean(name):\n    limit = 10\n    try:\n" ++
        "        name = trim(name, limit)\n    except ValueError:\n        pass\n" ++
        "    return name\n";

    const named = "def clean(name, other):\n    backend = other\n    try:\n" ++
        "        name = backend.clean(name)\n    except AttributeError:\n        pass\n" ++
        "    return name\n";

    const annotated_name = "def clean(name, other):\n    backend: list[str] = other\n" ++
        "    try:\n        name = backend.clean(name)\n    except AttributeError:\n" ++
        "        pass\n    return name\n";

    const else_body = "def clean(name):\n    backend = load_backend(name)\n    try:\n" ++
        "        work()\n    except AttributeError:\n        pass\n    else:\n" ++
        "        name = backend.clean(name)\n    return name\n";

    try testing.expect_quiet(@This(), .python, call);
    try testing.expect_quiet(@This(), .python, awaited);
    try testing.expect_quiet(@This(), .python, indexed);
    try expect_one(.python, distant, "declared 7 statements before it is used");
    try expect_one(.python, literal, "declare it inside");
    try expect_one(.python, named, "declare it inside");
    try expect_one(.python, annotated_name, "declare it inside");
    try expect_one(.python, else_body, "declare it inside");
}

test "python clock import resolution respects lexical scope and shadowing" {
    const gap = "\n    sink(1)\n    sink(2)\n    sink(3)\n    sink(4)\n    sink(5)\n" ++
        "    sink(6)\n";

    const other_function_import = "def now():\n    return 1\n\n\ndef stamp():\n" ++
        "    from django.utils.timezone import now\n    return now()\n\n\n" ++
        "def other(sink):\n    started = now()" ++ gap ++ "    return started\n";

    const parameter_shadows_import = "from time import time\n\n\n" ++
        "def measure(time, sink):\n    begun = time()" ++ gap ++ "    return begun\n";

    const class_body_import = "def tick():\n    return 1\n\n\nclass Box:\n" ++
        "    from time import monotonic as tick\n\n\n" ++
        "def other(sink):\n    started = tick()" ++ gap ++ "    return started\n";

    const receiver_other_scope = "def stamp():\n    from datetime import datetime as moment\n" ++
        "    return moment.now()\n\n\ndef measure(moment, sink):\n    started = moment.now()" ++
        gap ++ "    return started\n";

    const genuine = [_][]const u8{
        "from time import monotonic\n\n\ndef run(sink):\n    started = monotonic()" ++
            gap ++ "    return started\n",
        "def stamp(sink):\n    from time import time\n    started = time()" ++
            gap ++ "    return started\n",
        "import time\n\n\ndef run(sink):\n    started = time.monotonic()" ++
            gap ++ "    return started\n",
        "from datetime import datetime\n\n\ndef run(sink):\n    started = datetime.now()" ++
            gap ++ "    return started\n",
        "def stamp(sink):\n    from datetime import datetime as moment\n" ++
            "    started = moment.now()" ++ gap ++ "    return started\n",
    };

    try expect_one(.python, other_function_import, "declared 7 statements before it is used");
    try expect_one(.python, parameter_shadows_import, "declared 7 statements before it is used");
    try expect_one(.python, class_body_import, "declared 7 statements before it is used");
    try expect_one(.python, receiver_other_scope, "declared 7 statements before it is used");

    for (genuine) |source| try testing.expect_quiet(@This(), .python, source);
}

test "a python scope message names the clause header line" {
    const if_block = "def run(flag):\n    held = work()\n    if flag:\n        work(held)\n";

    const elif_block = "def run(flag, other):\n    held = work()\n    if flag:\n        pass\n" ++
        "    elif other:\n        work(held)\n";

    const else_block = "def run(flag):\n    held = work()\n    if flag:\n        pass\n" ++
        "    else:\n        work(held)\n";

    const try_block = "def run(value):\n    held = value\n    try:\n        work(held)\n" ++
        "    except ValueError:\n        pass\n";

    const except_block = "def run(value):\n    held = fetch(value)\n    try:\n        work()\n" ++
        "    except ValueError:\n        log(held)\n";

    const match_case = "def run(value):\n    held = fetch(value)\n    match value:\n" ++
        "        case {\"key\": 1}:\n            work(held)\n";

    const nested_if = "def run(index_type, other):\n    held = work()\n" ++
        "    if isinstance(index_type, Instance):\n        if other:\n" ++
        "            use(held)\n        else:\n            drop(held)\n";

    const multiline_if = "def run(first, second):\n    held = work()\n    if (\n        first\n" ++
        "        and second\n    ):\n        work(held)\n";

    try expect_one(.python, if_block, "opens on line 3;");
    try expect_one(.python, elif_block, "opens on line 5;");
    try expect_one(.python, else_block, "opens on line 5;");
    try expect_one(.python, try_block, "opens on line 3;");
    try expect_one(.python, except_block, "opens on line 5;");
    try expect_one(.python, match_case, "opens on line 4;");
    try expect_one(.python, nested_if, "opens on line 3;");
    try expect_one(.python, multiline_if, "opens on line 6;");
}

test "a python rebinding of a name already bound in the scope is an update" {
    const loop_rebind = "def run(items):\n    state = 0\n    for item in items:\n" ++
        "        state = update(state, item)\n        if item > 1:\n" ++
        "            print(state)\n";

    const parameter_rebind = "def run(state, items):\n    for item in items:\n" ++
        "        state = update(state, item)\n        if item > 1:\n" ++
        "            print(state)\n";

    const fresh_in_loop = "def run(items):\n    for item in items:\n" ++
        "        fresh = update(item)\n        if item > 1:\n" ++
        "            print(fresh)\n";

    try testing.expect_quiet(@This(), .python, loop_rebind);
    try testing.expect_quiet(@This(), .python, parameter_rebind);
    try expect_one(.python, fresh_in_loop, "opens on line 4;");
}

test "python module bindings scale linearly rather than quadratically" {
    const gpa = std.testing.allocator;
    const Analysis = @import("../analysis.zig");
    const Document = @import("../../linter.zig").Document;
    const Limits = @import("../../limits.zig");
    const Rules = @import("../../rules.zig");
    const Settings = @import("../../linter.zig").Settings;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);

    for (0..4_000) |index| {
        try source.print(gpa, "y{d} = 1\n", .{index});
    }

    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    try document.file.uri_set("wide.py");
    try document.file.text_replace(source.items);
    document.state.language = .python;

    var settings: Settings = .default;
    settings.rules = .empty;
    settings.rules.insert(rules.registry.index_of("TS043").?);

    const clock: scylla.timing.Clock = .init(std.testing.io);

    analysis.run(document.entry(), &rules, &settings);

    const elapsed_ns = clock.nanoseconds();

    try std.testing.expectEqual(@as(u32, 0), document.state.diagnostics.count());
    try std.testing.expect(elapsed_ns < 2 * std.time.ns_per_s);
}

test "a python file with zero bindings stays quiet without overflow" {
    try testing.expect_quiet(@This(), .python, "call(\n    first,\n    second,\n)\n");
}

test {
    _ = @import("declaration_distance_index.zig");
    _ = javascript_distance;
}

test "TIGER-1628 python module bindings that are read scale linearly" {
    const gpa = std.testing.allocator;
    const Analysis = @import("../analysis.zig");
    const Document = @import("../../linter.zig").Document;
    const Limits = @import("../../limits.zig");
    const Rules = @import("../../rules.zig");
    const Settings = @import("../../linter.zig").Settings;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);

    for (0..4_000) |index| {
        try source.print(gpa, "y{d} = 1\n", .{index});
    }

    for (0..4_000) |index| {
        try source.print(gpa, "print(y{d})\n", .{index});
    }

    var rules: Rules = try .init(gpa);
    defer rules.deinit(gpa);

    var analysis: Analysis = undefined;

    try analysis.init(gpa, std.testing.io, &Limits.default.analysis());
    defer analysis.deinit(gpa);

    var document: Document = try .init(gpa, &Limits.default.document());
    defer document.deinit(gpa);

    try document.file.uri_set("wide.py");
    try document.file.text_replace(source.items);
    document.state.language = .python;

    var settings: Settings = .default;
    settings.rules = .empty;
    settings.rules.insert(rules.registry.index_of("TS043").?);

    const clock: scylla.timing.Clock = .init(std.testing.io);

    analysis.run(document.entry(), &rules, &settings);

    const elapsed_ns = clock.nanoseconds();

    try std.testing.expect(document.state.diagnostics.count() > 0);
    try std.testing.expect(elapsed_ns < 10 * std.time.ns_per_s);
}

fn expect_distances(language: scylla.Language, source: []const u8, expected: u32) !void {
    assert(source.len > 0);

    var fixture: testing.Fixture = undefined;
    try fixture.init(language, source);
    defer fixture.deinit();

    const context = &fixture.context;
    const index = &context.indexes.?.distance_index;
    var far_count: u32 = 0;

    for (1..context.front.node_count()) |position| {
        const before = context.view(@intCast(position));
        const list = before.parent().?;
        if (!lists_statements(list)) continue;

        distances_measure(context, index, list);

        var after = before;
        var distance: u32 = 0;

        for (0..context.front.node_count()) |_| {
            try std.testing.expectEqual(
                @max(distance, 1),
                index.distance_between(&.{ .after = after, .before = before }),
            );

            after = after.sibling_next() orelse break;

            if (stands_between(context, after)) distance += 1;

            distance += registrations_of(context, after);
        }

        if (distance > 1) far_count += 1;
    }

    try std.testing.expectEqual(expected, far_count);
}

test "the distance between two statements is the sum of the steps between them" {
    try expect_distances(.python,
        \\import os
        \\first = 1
        \\second: int = 2
        \\@held.register
        \\@other
        \\def run(items):
        \\    total = 0
        \\    items.sort()
        \\    if total:
        \\        items.clear()
        \\        return first
        \\    total += 1
        \\    return total
        \\@held.register(1)
        \\class Held:
        \\    size = 1
        \\run([])
        \\print(first)
        \\
    , 11);

    try expect_distances(.typescript,
        \\import { held } from "held";
        \\const first = 1;
        \\@held()
        \\class Kept {}
        \\function run(items: number[]): number {
        \\  let total = 0;
        \\  items.sort();
        \\  total += 1;
        \\  if (total > 1) { items.pop(); return first; }
        \\  return total;
        \\}
        \\run([]);
        \\console.log(first);
        \\
    , 7);

    try expect_distances(.zig,
        \\fn run(items: []u32) u32 {
        \\    const first = items[0];
        \\    var total: u32 = 0;
        \\    sort(items);
        \\    total += first;
        \\    if (total > 1) {
        \\        sort(items);
        \\        return first;
        \\    }
        \\    return total;
        \\}
        \\
    , 4);
}

test "TIGER-1904 a private python name is measured from its declaration to its use" {
    const quiet = [_][]const u8{
        \\class A:
        \\    def run(self, items):
        \\        __total: int
        \\        if items:
        \\            __total = 4
        \\            print(__total)
        \\
        ,
        \\class A:
        \\    def run(self, items):
        \\        def inner():
        \\            return __count
        \\
        \\        __count = items()
        \\        if items:
        \\            print(__count, inner())
        \\
        ,
        \\class A:
        \\    def run(self, items):
        \\        for item in items:
        \\            if item.ready:
        \\                print(__count)
        \\            __count = item
        \\            if item.last:
        \\                print(__count)
        \\
        ,
    };

    const confined =
        \\class A:
        \\    def run(self, items):
        \\        __count = 1
        \\        if items:
        \\            print(__count)
        \\
    ;

    const distant =
        \\class A:
        \\    def run(self, items):
        \\        __count = 1
        \\        items.first()
        \\        items.second()
        \\        items.third()
        \\        items.fourth()
        \\        items.fifth()
        \\        items.sixth()
        \\        return __count
        \\
    ;

    for (quiet) |source| try testing.expect_mangled_alike(@This(), source, 0);

    try testing.expect_mangled_alike(@This(), confined, 1);
    try testing.expect_mangled_alike(@This(), distant, 1);
    try expect_one(.python, confined, "opens on line 4;");
    try expect_one(.python, distant, "declared 7 statements before");
}
