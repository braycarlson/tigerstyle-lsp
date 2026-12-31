const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_side_effects = @import("assert_side_effects.zig");
const effects = @import("effects.zig");
const rust_chains = @import("rust_chains.zig");
const rust_places = @import("rust_places.zig");
const rust_types = @import("../rust_types.zig");
const rust_writers = @import("rust_writers.zig");
const testing = @import("../testing.zig");
const writes = @import("writes.zig");
const Arguments = @import("rust_arguments.zig");
const Body = effects.Body;
const Called = rust_chains.Called;
const Context = @import("../context.zig");
const Effect = @import("../function_effects.zig").Effect;
const Function = scylla.Calls.Function;
const MethodQuery = scylla.Calls.MethodQuery;
const Namesakes = effects.Namesakes;
const Place = rust_chains.Place;
const Receiver = rust_types.Receiver;
const Site = writes.Site;
const Span = scylla.Span;
const Spreading = effects.Spreading;

const Callee = union(enum) {
    absent,
    foreign,
    function: *const Function,
    inherited,
    unknown,

    fn at(context: *const Context, name: u32) Callee {
        assert(context.front.language == .rust);
        assert(name < context.tokens.len);

        const before = context.significant_before(name) orelse return .absent;
        const spelled = context.text(context.tokens[name]);

        if (!rust_chains.is_dot(context, before)) {
            if (rust_places.function_called_at(context, name)) |called| {
                if (belongs_to_a_trait(context, called)) return .unknown;
                return .{ .function = called };
            }

            if (!context.is_path_separator(context.tokens[before])) return .absent;

            const held = rust_places.type_before(context, before) orelse return .absent;
            const query: MethodQuery = .{ .held = held, .name = spelled };

            return .{ .function = method_first(context, &query) orelse return .absent };
        }

        const last = context.significant_before(before) orelse return .absent;

        switch (receiver_at(context, last)) {
            .foreign => return .foreign,
            .named => |held| {
                const query: MethodQuery = .{ .held = held, .name = spelled };
                const called = method_first(context, &query) orelse return .inherited;
                if (!binds_a_receiver(context, called)) return .inherited;
                return .{ .function = called };
            },
            .unknown => return .unknown,
        }
    }
};

const Candidates = struct {
    count: u32,
    functions: [candidate_count_max]*const Function,
    is_complete: bool,

    fn alternatives(context: *const Context, called: *const Function) Candidates {
        assert(context.front.language == .rust);
        assert(called.node < context.front.node_count());

        const name = context.span_text(called.name);

        if (called.container) |held| {
            const methods: Candidates = .held_by(context, &.{
                .held = context.span_text(held),
                .name = name,
            });

            if (methods.contains(called)) return methods;
        }

        const named_alike: Candidates = .named(context, name);

        var kept: Candidates = .{
            .count = 1,
            .functions = undefined,
            .is_complete = named_alike.is_complete,
        };

        kept.functions[0] = called;

        const scope = scope_of(context, called) orelse return kept;

        for (named_alike.slice()) |function| {
            if (function == called) continue;
            if (scope_of(context, function) != scope) continue;
            if (kept.count == candidate_count_max) break;

            kept.functions[kept.count] = function;
            kept.count += 1;
        }

        assert(kept.count > 0);

        return kept;
    }

    fn contains(candidates: *const Candidates, called: *const Function) bool {
        assert(called.name.length > 0);
        assert(candidates.count <= candidate_count_max);

        return for (candidates.slice()) |function| {
            if (function == called) break true;
        } else false;
    }

    fn held_by(context: *const Context, query: *const MethodQuery) Candidates {
        assert(context.front.language == .rust);
        assert(query.name.len > 0);

        var kept: Candidates = .{ .count = 0, .functions = undefined, .is_complete = true };
        var methods = context.tables.methods_in(&.{ .name = query.held }, query.name);

        for (0..candidate_count_max) |_| {
            const row = methods.next() orelse return kept;

            kept.functions[kept.count] = &context.tables.functions()[row];
            kept.count += 1;
        }

        if (methods.next() != null) kept.is_complete = false;

        return kept;
    }

    fn named(context: *const Context, name: []const u8) Candidates {
        assert(context.front.language == .rust);
        assert(name.len > 0);

        var candidates: Candidates = .{
            .count = 0,
            .functions = undefined,
            .is_complete = !context.tables.is_truncated(),
        };

        var namesakes: Namesakes = .of(context, name);

        for (0..candidate_count_max) |_| {
            candidates.functions[candidates.count] = namesakes.next() orelse return candidates;
            candidates.count += 1;
        }

        if (namesakes.next() != null) candidates.is_complete = false;

        return candidates;
    }

    fn slice(candidates: *const Candidates) []const *const Function {
        assert(candidates.count <= candidate_count_max);

        return candidates.functions[0..candidates.count];
    }
};

const Extent = enum { escapes, stays, unmatched };

const Lent = struct {
    called: Called,
    ordinal: u32,
};

const Reach = enum { any, extending };
const alias_count_max: u32 = 8;
const candidate_count_max: u32 = 16;
const chain_count_max: u32 = 16;

pub fn changes_state(context: *const Context, site: Site) bool {
    assert(context.front.language == .rust);
    assert(site.index + 1 < context.tokens.len);

    return switch (Callee.at(context, site.index)) {
        .absent => false,
        .foreign, .inherited => every_namesake_escapes(context, site, .extending),
        .function => |called| every_alternative_escapes(context, called, site),
        .unknown => every_namesake_escapes(context, site, .any),
    };
}

pub fn keeps_state(context: *const Context, site: Site) bool {
    assert(context.front.language == .rust);
    assert(site.index + 1 < context.tokens.len);

    const name = context.text(context.tokens[site.index]);
    if (context.tables.function_of(name) == null) return false;

    return switch (Callee.at(context, site.index)) {
        .absent, .inherited, .unknown => every_namesake_reads(context, name),
        .foreign => false,
        .function => |called| {
            if (effects.effect_of(context, called).partial) return false;
            return some_alternative_stays(context, called, site);
        },
    };
}

pub fn spread_an_edge(body: *const Body, spreading: *const Spreading, effect: *Effect) void {
    const called = spreading.called;
    const context = body.context;

    assert(context.front.language == .rust);
    assert(spreading.edge.target < context.tables.functions().len);

    if (called.outside) effect.outside = true;
    if (called.partial) effect.partial = true;
    if (!called.marks_a_parameter()) return;

    const call = called_at(context, spreading.edge.call) orelse {
        effect.partial = true;

        return;
    };

    const target = &context.tables.functions()[spreading.edge.target];
    const held = without_borrows_handed_on(context, target, &called);

    for (0..Effect.parameter_count_max) |position| {
        const ordinal: u32 = @intCast(position);
        if (!held.marks(ordinal)) continue;

        const place = place_lent(context, &.{ .called = call, .ordinal = ordinal }) orelse continue;

        effect.add(rust_places.origin_of(body, &place));
    }
}

fn belongs_to_a_trait(context: *const Context, called: *const Function) bool {
    assert(context.front.language == .rust);
    assert(called.node < context.front.node_count());

    const container = context.view(called.node).rust.parent() orelse return false;

    return container.kind() == .item_trait;
}

fn binds_a_receiver(context: *const Context, called: *const Function) bool {
    assert(context.front.language == .rust);
    assert(called.node < context.front.node_count());

    const function = context.view(called.node).as_function() orelse return false;

    return function.receiver() != null;
}

fn called_at(context: *const Context, call: Span) ?Called {
    assert(context.front.language == .rust);
    assert(call.end() <= context.source.len);

    const held = effects.call_at(context, call) orelse return null;

    return rust_writers.called_by(context, held.rust);
}

fn consumes_its_receiver(context: *const Context, called: *const Function) bool {
    assert(context.front.language == .rust);
    assert(called.node < context.front.node_count());

    if (!binds_a_receiver(context, called)) return false;

    const function = context.view(called.node).as_function() orelse return false;
    const receiver = rust_places.parameter_at(function, 0) orelse return false;

    return switch (rust_places.passing_of(context, &receiver)) {
        .borrowed, .exclusive => false,
        .held, .owned => true,
    };
}

fn every_alternative_escapes(
    context: *const Context,
    called: *const Function,
    site: Site,
) bool {
    assert(site.index + 1 < context.tokens.len);
    assert(called.node < context.front.node_count());

    const alternatives: Candidates = .alternatives(context, called);
    if (!alternatives.is_complete) return false;

    assert(alternatives.count > 0);

    for (alternatives.slice()) |function| {
        const effect = effects.effect_of(context, function);
        if (extent_of(context, &effect, site) != .escapes) return false;
    }

    return true;
}

fn every_namesake_escapes(context: *const Context, site: Site, reach: Reach) bool {
    assert(context.front.language == .rust);
    assert(site.index + 1 < context.tokens.len);

    const arguments = Arguments.at(context, site.index + 1) orelse return false;
    const before = context.significant_before(site.index) orelse return false;
    const is_dotted = rust_chains.is_dot(context, before);
    const parameter_count = arguments.count() + @intFromBool(is_dotted);
    const namesakes: Candidates = .named(context, context.text(context.tokens[site.index]));
    if (!namesakes.is_complete) return false;

    var found = false;

    for (namesakes.slice()) |called| {
        const function = context.view(called.node).as_function() orelse return false;
        if (function.receiver() == null) continue;
        if (function.parameters().count() != parameter_count) continue;

        const source = rust_types.source_of_method(context, called);

        if (reach == .extending) {
            if (source != .trait_declared) continue;
        }

        const effect = if (source == .trait_imported)
            rust_writers.borrowed_by(context, function)
        else
            effects.effect_of(context, called);

        const held = without_borrows_handed_on(context, called, &effect);
        if (extent_of(context, &held, site) != .escapes) return false;

        found = true;
    }

    return found;
}

fn every_namesake_reads(context: *const Context, name: []const u8) bool {
    assert(context.front.language == .rust);
    assert(name.len > 0);

    const namesakes: Candidates = .named(context, name);
    if (!namesakes.is_complete) return false;

    for (namesakes.slice()) |called| {
        if (!reads(context, called)) return false;
    }

    return namesakes.count > 0;
}

fn extent_of(context: *const Context, effect: *const Effect, site: Site) Extent {
    assert(context.front.language == .rust);
    assert(site.index + 1 < context.tokens.len);

    if (effect.outside) return .escapes;

    const called: Called = .{ .name = site.index, .open = site.index + 1 };
    var extent: Extent = .stays;

    for (0..Effect.parameter_count_max) |position| {
        const ordinal: u32 = @intCast(position);
        if (!effect.marks(ordinal)) continue;

        if (place_lent(context, &.{ .called = called, .ordinal = ordinal })) |place| {
            if (outlives(context, site, &place)) return .escapes;
        } else {
            extent = .unmatched;
        }
    }

    return extent;
}

fn method_first(context: *const Context, query: *const MethodQuery) ?*const Function {
    assert(context.front.language == .rust);
    assert(query.name.len > 0);

    var methods = context.tables.methods_in(&.{ .name = query.held }, query.name);
    const row = methods.next() orelse return null;

    return &context.tables.functions()[row];
}

fn outlives(context: *const Context, site: Site, place: *const Place) bool {
    assert(site.arguments.start < site.index);
    assert(place.last < context.tokens.len);

    var current = place.*;

    for (0..alias_count_max) |_| {
        const step = switch (rust_chains.root_of(context, &current)) {
            .called => |called| rust_places.step_from_a_call(context, &called, current.use),
            .fresh => return false,
            .named => |name| rust_places.step_from_the_assertion(context, site, name),
        };

        switch (step) {
            .origin => |origin| return origin == .outside,
            .place => |next| current = next,
            .unknown => return false,
        }
    }

    return false;
}

fn place_lent(context: *const Context, lent: *const Lent) ?Place {
    const called = &lent.called;

    assert(context.front.language == .rust);
    assert(called.name < called.open);

    var ordinal = lent.ordinal;

    if (context.significant_before(called.name)) |before| {
        if (rust_chains.is_dot(context, before)) {
            if (ordinal == 0) {
                const last = context.significant_before(before) orelse return null;

                return .{ .last = last, .use = .lent };
            }

            ordinal -= 1;
        }
    }

    const arguments = Arguments.at(context, called.open) orelse return null;
    const argument = arguments.nth(ordinal) orelse return null;

    return rust_places.place_in(context, argument, .lent);
}

fn reads(context: *const Context, called: *const Function) bool {
    assert(context.front.language == .rust);
    assert(called.node < context.front.node_count());

    const function = context.view(called.node).as_function() orelse return false;
    if (function.receiver() == null) return false;

    const receiver = rust_places.parameter_at(function, 0) orelse return false;
    if (rust_places.passing_of(context, &receiver) != .borrowed) return false;
    return effects.effect_of(context, called).is_none();
}

fn receiver_at(context: *const Context, last: u32) Receiver {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(last < tokens.len);

    var called: [chain_count_max]u32 = undefined;
    var count: u32 = 0;
    var cursor = last;

    for (0..chain_count_max) |_| {
        cursor = rust_chains.grouped_last(context, cursor) orelse break;
    }

    for (0..chain_count_max) |_| {
        if (!tokens[cursor].is_punctuation(.paren_close)) break;

        const open = context.pairs.open_of(cursor) orelse return .unknown;
        const name = rust_chains.name_before(context, open) orelse return .unknown;
        const before = context.significant_before(name) orelse return .unknown;
        if (!rust_chains.is_dot(context, before)) break;

        called[count] = name;
        count += 1;
        cursor = context.significant_before(before) orelse return .unknown;
    }

    var held = receiver_built_at(context, cursor);

    for (0..count) |taken| {
        const type_held = switch (held) {
            .foreign, .unknown => return .unknown,
            .named => |name| name,
        };

        const function = context.tables.method_of(&.{
            .held = type_held,
            .name = context.text(tokens[called[count - taken - 1]]),
        }) orelse return .unknown;

        held = rust_types.receiver_returned(context, function);
    }

    return held;
}

fn receiver_built_at(context: *const Context, last: u32) Receiver {
    const tokens = context.tokens;

    assert(context.front.language == .rust);
    assert(last < tokens.len);

    const returned = tokens[last].is_punctuation(.paren_close);
    const built = returned or tokens[last].kind == .block_end;
    if (!built) return rust_types.receiver_of(context, last);

    const open = context.pairs.open_of(last) orelse return .unknown;
    const name = rust_chains.name_before(context, open) orelse return .unknown;

    if (returned) {
        if (rust_places.function_called_at(context, name)) |called| {
            return rust_types.receiver_returned(context, called);
        }
    }

    if (context.significant_before(name)) |before| {
        if (rust_chains.is_dot(context, before)) return .unknown;
        if (context.is_path_separator(tokens[before])) return .unknown;
    }

    return rust_types.receiver_built(context, name);
}

fn scope_of(context: *const Context, function: *const Function) ?u32 {
    assert(context.front.language == .rust);
    assert(function.node < context.front.node_count());

    const binding = function.binding orelse return null;

    return context.front.bindings().at(binding).scope;
}

fn some_alternative_stays(
    context: *const Context,
    called: *const Function,
    site: Site,
) bool {
    assert(site.index + 1 < context.tokens.len);
    assert(called.node < context.front.node_count());

    const alternatives: Candidates = .alternatives(context, called);

    assert(alternatives.count > 0);

    for (alternatives.slice()) |function| {
        var effect = effects.effect_of(context, function);
        if (consumes_its_receiver(context, function)) effect.add(.{ .parameter = 0 });
        if (extent_of(context, &effect, site) == .stays) return true;
    }

    return false;
}

fn without_borrows_handed_on(
    context: *const Context,
    called: *const Function,
    effect: *const Effect,
) Effect {
    assert(context.front.language == .rust);
    assert(called.node < context.front.node_count());

    var held = effect.*;
    if (held.lent == 0) return held;

    const function = context.view(called.node).as_function() orelse return held;

    for (0..Effect.parameter_count_max) |position| {
        const ordinal: u32 = @intCast(position);
        if (!held.marks(ordinal)) continue;
        if (rust_places.hands_on(context, function, ordinal)) held.reclaim(ordinal);
    }

    return held;
}

test "a rust method that borrows its receiver reads only when its body does" {
    inline for (rust_writing_test) |body| {
        try expect_count(rust_opening_test ++ body ++ rust_closing_test, 1);
    }

    inline for (rust_reading_test) |body| {
        try expect_count(rust_opening_test ++ body ++ rust_closing_test, 0);
    }
}

const rust_opening_test = "struct Counter {\n    cells: [Cell<u32>; 2],\n    count: Cell<u32>,\n" ++
    "    held: RefCell<Vec<u32>>,\n    limit: u32,\n    locked: Mutex<u32>,\n" ++
    "    text: String,\n    total: AtomicU32,\n}\n\nstatic mut TOTAL: u32 = 0;\n\n" ++
    "impl Counter {\n    fn bump(&self) {\n        self.count.set(7);\n    }\n\n" ++
    "    fn fill(&self, into: &mut Vec<u32>) {\n        into.push(self.limit);\n    }\n\n" ++
    "    fn measure(&self, limit: u32) -> u32 {\n" ++
    "        if limit == 0 { self.limit } else { self.measure(limit - 1) }\n    }\n\n" ++
    "    fn next(&self, mut limit: u32) -> u32 {\n        ";

const rust_closing_test = "\n        1\n    }\n}\n\n" ++
    "fn check(counter: &Counter) {\n    assert_eq!(counter.next(4), 1);\n}\n";

const rust_writing_test = [_][]const u8{
    "self.count.set(2);",
    "self.count.replace(2);",
    "self.cells[0].take();",
    "self.held.borrow_mut().push(2);",
    "let mut held = self.held.borrow_mut(); held.push(2);",
    "*self.locked.lock().unwrap() = 2;",
    "self.total.fetch_add(1, Ordering::Relaxed);",
    "self.total.store(1, Ordering::Relaxed);",
    "self.bump();",
    "Self::bump(self);",
    "unsafe { TOTAL += 1; }",
    "println!(\"{}\", self.count.replace(3));",
};

const rust_reading_test = [_][]const u8{
    "limit += 1;",
    "let mut count = self.limit; count += 1;",
    "let mut words = self.text.split(' '); while let Some(_) = words.next() {}",
    "let _ = self.text.split(' ').take(1).count();",
    "let mut held = Vec::new(); self.fill(&mut held); held.sort();",
    "let (mut left, mut right) = (1, 2); std::mem::swap(&mut left, &mut right);",
    "let _ = self.measure(3);",
    "match *self { Counter { limit: 0, .. } => return 0, _ => {} }",
};

fn expect_count(source: []const u8, count: u32) !void {
    assert(source.len > 0);
    assert(count <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(assert_side_effects, .rust, source);
    defer findings.deinit();

    if (findings.count() != count) {
        std.debug.print("{s}\n", .{source});
        findings.print();
    }

    try std.testing.expectEqual(count, findings.count());
}
