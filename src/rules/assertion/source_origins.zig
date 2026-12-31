const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const effects = @import("effects.zig");
const source_calls = @import("source_calls.zig");
const source_declarations = @import("source_declarations.zig");
const source_literals = @import("source_literals.zig");
const source_results = @import("source_results.zig");
const source_sharing = @import("source_sharing.zig");
const source_stores = @import("source_stores.zig");
const source_values = @import("source_values.zig");
const Assigned = source_declarations.Assigned;
const Binding = scylla.Front.Bindings.Binding;
const Body = effects.Body;
const Context = @import("../context.zig");
const Effect = FunctionEffects.Effect;
const FunctionEffects = @import("../function_effects.zig");
const Inner = source_sharing.Inner;
const Level = FunctionEffects.Level;
const Member = source_values.Member;
const Named = source_declarations.Named;
const Origin = FunctionEffects.Origin;
const Reach = source_sharing.Reach;
const Sharing = source_sharing.Sharing;
const View = scylla.View;

pub const Keyed = struct {
    is_deep: bool,
    member: View,
};

pub const Mode = union(enum) {
    each,
    element,
    keyed: Keyed,
    reached: Reached,
    replaced,
    through,
};

pub const Reached = struct {
    inner: ?Inner,
    reach: Reach,
};

pub const Subject = union(enum) {
    named: Named,
    view: View,
};

pub const Trace = struct {
    mode: Mode,
    subject: Subject,
};

const Depth = struct {
    is_told: bool,
    level: Level,

    fn told(level: Level) Depth {
        return .{ .is_told = true, .level = level };
    }

    fn untold(level: Level) Depth {
        assert(level != .inside);

        return .{ .is_told = false, .level = level };
    }
};

const Inward = struct {
    keyed: ?Keyed,
    mode: Mode,
};

const Seen = struct {
    binding: u32,
    is_deep: bool,
    kind: std.meta.Tag(Mode),
    member: u32,
    offset: u32,
};

const Walk = struct {
    body: *const Body,
    count: u32,
    effect: *Effect,
    pending: [pending_count_max]Trace,
    seen: [seen_count_max]Seen,
    seen_count: u32,

    fn add_parameter(walk: *Walk, ordinal: u32, mode: Mode) void {
        assert(mode != .replaced);
        assert(ordinal <= walk.body.context.front.node_count());

        const origin: Origin = .from_parameter(ordinal);

        if (looks_inside(mode)) {
            walk.effect.add_inside(origin);
        } else {
            walk.effect.add(origin);
        }
    }

    fn add_receiver(walk: *Walk, mode: Mode) void {
        assert(walk.count <= pending_count_max);

        const captures = source_declarations.captures_the_receiver(walk.body.function.view);
        const level: Level = if (looks_inside(mode)) .inside else .value;

        walk.effect.add_at(
            if (captures)
                .{ .captured = .{ .binding = effects.binding_receiver, .level = level } }
            else
                .{ .parameter = 0 },
            level,
        );
    }

    fn depth_of(walk: *const Walk, named: *const Named, mode: Mode) Depth {
        const context = walk.body.context;

        assert(named.offset <= context.source.len);
        assert(named.binding < context.front.bindings().count());

        const reached = switch (mode) {
            .each, .element, .keyed => return .told(.inside),
            .reached => |reached| reached,
            .replaced => return .told(.variable),
            .through => return .told(.value),
        };

        if (holds_references(context)) return .told(.value);

        const sharing = source_sharing.sharing_of(walk.body, named, reached.reach);
        const level: Level = if (sharing == .shares) .value else .variable;
        if (sharing == .unknown) return .untold(level);

        const inner = reached.inner orelse return .told(level);

        return switch (source_sharing.field_sharing(walk.body, named, &inner)) {
            .copies => if (inner.is_deep) .untold(level) else .told(level),
            .shares => .told(.inside),
            .unknown => .untold(level),
        };
    }

    fn inward_of(walk: *const Walk, mode: Mode, level: Level) Inward {
        assert(level != .variable);
        assert(mode != .replaced);

        const keyed: ?Keyed = switch (mode) {
            .each, .element, .replaced, .through => null,
            .keyed => |keyed| keyed,
            .reached => |reached| if (reached.inner) |inner| .{
                .is_deep = inner.is_deep,
                .member = inner.member,
            } else null,
        };

        if (holds_references(walk.body.context)) return .{ .keyed = keyed, .mode = mode };
        return .{ .keyed = keyed, .mode = if (level == .inside) .element else .through };
    }

    fn is_repeated(walk: *Walk, named: *const Named, inward: *const Inward) bool {
        assert(walk.seen_count <= seen_count_max);
        assert(named.offset <= walk.body.context.source.len);

        const seen: Seen = .{
            .binding = named.binding,
            .is_deep = if (inward.keyed) |keyed| keyed.is_deep else false,
            .kind = inward.mode,
            .member = if (inward.keyed) |keyed| keyed.member.index() else member_none,
            .offset = named.offset,
        };

        for (walk.seen[0..walk.seen_count]) |known| {
            if (std.meta.eql(known, seen)) return true;
        }

        if (walk.seen_count < seen_count_max) {
            walk.seen[walk.seen_count] = seen;
            walk.seen_count += 1;
        }

        return false;
    }

    fn keep(walk: *Walk, held: *const Trace) void {
        assert(walk.count <= pending_count_max);
        assert(walk.body.context.source.len > 0);

        if (walk.count == pending_count_max) {
            walk.effect.add(.unknown);

            return;
        }

        walk.pending[walk.count] = held.*;
        walk.count += 1;
    }

    fn mode_within(walk: *const Walk, view: View, mode: Mode, member: *const Member) Mode {
        const reach: Reach = if (member.indexed) .index else .field;

        assert(member.base.index() > view.index());
        assert(member.base.index() < walk.body.context.front.node_count());

        if (mode == .replaced) return reached_by(reach);

        if (holds_references(walk.body.context)) {
            return .{ .keyed = .{ .is_deep = looks_inside(mode), .member = view } };
        }

        const reached = switch (mode) {
            .reached => |reached| reached,
            .each, .element, .keyed, .replaced, .through => return .element,
        };

        return .{ .reached = .{
            .inner = .{
                .is_deep = reached.inner != null,
                .member = view,
                .reach = reached.reach,
            },
            .reach = reach,
        } };
    }

    fn pop(walk: *Walk) ?Trace {
        assert(walk.count <= pending_count_max);

        if (walk.count == 0) return null;

        walk.count -= 1;

        return walk.pending[walk.count];
    }

    fn push(walk: *Walk, view: View, mode: Mode) void {
        assert(walk.count <= pending_count_max);
        assert(view.index() < walk.body.context.front.node_count());

        walk.keep(&.{ .mode = mode, .subject = .{ .view = view } });
    }

    fn push_declared(walk: *Walk, assigned: *const Assigned, mode: Mode) void {
        const context = walk.body.context;
        const by_reference = holds_references(context);

        assert(mode != .replaced);
        assert(assigned.binding < context.front.bindings().count());

        switch (assigned.declared) {
            .each => |iterable| {
                const binding = context.front.bindings().at(assigned.binding);
                const is_the_element = source_sharing.is_by_reference(context, &binding);
                const deeper: Mode = if (is_the_element) mode_assigned(mode) else .element;

                walk.push(iterable, if (by_reference) .each else deeper);
            },
            .element => |value| walk.push(value, .element),
            .fresh, .kept => {},
            .parameter => |ordinal| walk.add_parameter(ordinal, mode),
            .rest => |ordinal| {
                if (!by_reference) {
                    walk.effect.add(.unknown);
                } else if (looks_inside(mode)) {
                    walk.add_parameter(ordinal, mode);
                } else {
                    assert(mode == .reached or mode == .through);
                }
            },
            .unknown => walk.effect.add(.unknown),
            .value => |value| walk.push(value, mode_assigned(mode)),
            .within => |ordinal| walk.add_parameter(ordinal, .element),
        }
    }

    fn push_listed(walk: *Walk, child: View) void {
        const context = walk.body.context;

        assert(child.index() < context.front.node_count());

        switch (source_values.value_of(context, child)) {
            .listed => walk.effect.add(.unknown),
            else => walk.push(child, .through),
        }
    }

    fn step(walk: *Walk, held: *const Trace) void {
        const context = walk.body.context;

        const view = switch (held.subject) {
            .named => |named| {
                walk.step_into(&named, held.mode);

                return;
            },
            .view => |view| view,
        };

        assert(view.index() < context.front.node_count());

        const mode = held.mode;

        switch (source_values.value_of(context, view)) {
            .address => |inner| walk.step_address(inner, mode),
            .call => |call| walk.step_call(&call, mode),
            .choice => |choice| {
                walk.push(choice.first, mode);
                walk.push(choice.second, mode);
            },
            .copied => |base| walk.step_copy(base, mode),
            .fresh => if (looks_inside(mode)) walk.step_literal(view, mode),
            .listed => walk.step_list(view, mode),
            .member => |member| walk.step_member(view, mode, &member),
            .name => walk.step_name(view, mode),
            .part => |base| {
                const is_first = mode_assigned(mode) == .through;

                walk.push(base, if (is_first) reached_by(.index) else .element);
            },
            .pointee => |base| walk.step_pointee(base, mode),
            .receiver => walk.add_receiver(mode),
            .same => |inner| walk.push(inner, mode),
            .unknown => walk.effect.add(.unknown),
        }
    }

    fn step_address(walk: *Walk, inner: View, mode: Mode) void {
        const context = walk.body.context;

        assert(!holds_references(context));
        assert(inner.index() < context.front.node_count());

        switch (mode) {
            .each, .element, .keyed => {
                const is_held = source_values.value_of(context, inner) != .name or
                    source_sharing.copies_its_fields(walk.body, inner);

                if (is_held) walk.push(inner, .element) else walk.effect.add(.unknown);
            },
            .reached, .replaced => walk.push(inner, mode),
            .through => walk.push(inner, .replaced),
        }
    }

    fn step_attributes(walk: *Walk, held: View, mode: Mode) void {
        assert(walk.body.context.front.language == .python);
        assert(held.index() < walk.body.context.front.node_count());

        walk.push(held, if (looks_inside(mode)) .element else .through);
    }

    fn step_call(walk: *Walk, call: *const View.Call, held: Mode) void {
        const context = walk.body.context;

        assert(call.view.index() < context.front.node_count());

        const mode = mode_assigned(held);
        const is_deep = looks_inside(mode);

        switch (source_results.result_of(walk.body, call)) {
            .attributes => |source| walk.step_attributes(source, mode),
            .class => |source| walk.step_class(source),
            .copied => |source| if (is_deep) walk.push(source, mode),
            .detached => {},
            .filled => |first| {
                if (is_deep) walk.effect.add(.unknown);

                walk.push(first, mode);
            },
            .fresh => {
                const is_alone = !is_deep or source_literals.builds_alone(context, call.view);

                if (!is_alone) walk.effect.add(.unknown);
            },
            .iterated => |source| if (is_deep) {
                walk.push(source, mode);
            } else {
                walk.effect.add(.unknown);
            },
            .lent => |receiver| walk.push(receiver, .element),
            .receiver => walk.add_receiver(mode),
            .returned => |row| walk.step_returned(call, row, mode),
            .same => |same| walk.push(same, mode),
            .unknown => walk.effect.add(.unknown),
        }
    }

    fn step_class(walk: *Walk, held: View) void {
        assert(walk.body.context.front.language == .python);
        assert(held.index() < walk.body.context.front.node_count());

        walk.effect.add(.unknown);
        walk.push(held, .element);
    }

    fn step_copy(walk: *Walk, base: View, mode: Mode) void {
        assert(base.index() < walk.body.context.front.node_count());

        switch (mode) {
            .each, .element => walk.push(base, mode),
            .keyed => walk.push(base, .element),
            .reached, .through => {},
            .replaced => walk.push(base, reached_by(.index)),
        }
    }

    fn step_getter(walk: *Walk, base: View, row: u32, mode: Mode) void {
        const context = walk.body.context;

        assert(mode != .replaced);
        assert(base.index() < context.front.node_count());
        assert(row < context.tables.functions().len);

        const is_deep = looks_inside(mode);
        const returned = context.function_effects.?.return_at(row);
        const is_told = !returned.partial and !is_deep and returned.captures().len == 0;

        if (!is_told) walk.effect.add(.unknown);
        if (returned.outside) walk.effect.add(.outside);
        if (!returned.writes(0)) return;

        const is_inside = is_deep or returned.reaches_inside(0);

        walk.push(base, if (is_inside) .element else .through);
    }

    fn step_inside(walk: *Walk, named: *const Named, inward: *const Inward) void {
        const is_deep = looks_inside(inward.mode);
        var assignments: source_declarations.Assignments = .before(walk.body, named);
        var filled: ?u32 = null;

        assert(inward.mode != .replaced);
        assert(named.offset <= walk.body.context.source.len);

        if (walk.is_repeated(named, inward)) return;

        for (0..assignment_count_max) |_| {
            const assigned = assignments.next() orelse return;
            const is_unread = is_deep and filled != assigned.binding;

            if (is_unread) {
                filled = assigned.binding;

                switch (source_stores.filling_before(
                    walk.body,
                    &.{ .binding = assigned.binding, .offset = named.offset },
                    inward.keyed,
                )) {
                    .absent => {},
                    .added => walk.effect.add(.unknown),
                    .replaced => {
                        walk.effect.add(.unknown);

                        return;
                    },
                }
            }

            const is_own = assigned.gathers and !is_deep;
            if (!is_own) walk.push_declared(&assigned, inward.mode);
        }

        walk.effect.add(.unknown);
    }

    fn step_into(walk: *Walk, named: *const Named, mode: Mode) void {
        const context = walk.body.context;
        const bindings = context.front.bindings();

        assert(named.offset <= context.source.len);
        assert(named.binding < bindings.count());
        if (mode == .keyed) assert(holds_references(context));

        const binding = bindings.at(named.binding);
        const place = source_declarations.place_of(walk.body, &binding);
        const is_outside = binding.class == .import or place == .module;

        if (is_outside) {
            walk.effect.add(.outside);

            return;
        }

        const depth = walk.depth_of(named, mode);

        if (!depth.is_told) walk.effect.add(.unknown);

        if (place == .outer) {
            walk.effect.add(.{ .captured = .{
                .binding = named.binding,
                .level = depth.level,
            } });
        } else if (mode == .replaced) {
            walk.step_reference(named, &binding);
        } else if (depth.level == .variable) {
            assert(mode == .reached);
        } else {
            walk.step_inside(named, &walk.inward_of(mode, depth.level));
        }
    }

    fn step_list(walk: *Walk, view: View, mode: Mode) void {
        assert(view.index() < walk.body.context.front.node_count());

        switch (mode) {
            .each => {},
            .element, .keyed => {
                walk.effect.add(.unknown);

                return;
            },
            .reached, .replaced, .through => return,
        }

        var children = view.children();

        for (0..pending_count_max) |_| {
            const child = children.next() orelse return;

            if (source_declarations.is_spread(child)) {
                walk.push(child.child_first() orelse return, .each);
            } else {
                walk.push_listed(child);
            }
        }

        walk.effect.add(.unknown);
    }

    fn step_literal(walk: *Walk, view: View, mode: Mode) void {
        const context = walk.body.context;

        assert(looks_inside(mode));
        assert(view.index() < context.front.node_count());

        if (source_literals.builds_alone(context, view)) return;

        const keyed = switch (mode) {
            .keyed => |keyed| keyed,
            .each, .element, .reached, .replaced, .through => {
                walk.effect.add(.unknown);

                return;
            },
        };

        const access: source_literals.Access = .{ .literal = view, .member = keyed.member };

        switch (source_literals.property_of(context, &access)) {
            .spread => |source| walk.push(source, mode),
            .unknown => walk.effect.add(.unknown),
            .value => |value| walk.push(value, if (keyed.is_deep) .element else .through),
        }
    }

    fn step_member(walk: *Walk, view: View, mode: Mode, member: *const Member) void {
        assert(member.base.index() > view.index());
        assert(member.base.index() < walk.body.context.front.node_count());
        if (mode == .keyed) assert(holds_references(walk.body.context));

        if (mode == .replaced) {
            walk.push(member.base, walk.mode_within(view, mode, member));

            return;
        }

        if (holds_references(walk.body.context)) {
            if (walk.body.resolved.target_only(view.span())) |row| {
                walk.step_getter(member.base, row, mode);

                return;
            }
        }

        const settles = switch (source_stores.stored_before(walk.body, view)) {
            .absent => false,
            .found => |found| settles: {
                walk.step_stored(found.value, mode);

                break :settles found.settles;
            },
            .unknown => {
                walk.effect.add(.unknown);

                return;
            },
        };

        if (settles) return;

        if (source_calls.reads_a_property(walk.body, view)) {
            walk.effect.add(.unknown);

            return;
        }

        switch (source_values.special_member(walk.body.context, view)) {
            .attributes => walk.step_attributes(member.base, mode),
            .class => walk.step_class(member.base),
            .plain => walk.push(member.base, walk.mode_within(view, mode, member)),
        }
    }

    fn step_name(walk: *Walk, view: View, mode: Mode) void {
        const context = walk.body.context;

        assert(view.index() < context.front.node_count());
        assert(mode != .reached or mode.reached.reach != .method or context.front.language == .go);

        const name = view.span();

        const found = context.reference_at(name.offset) orelse {
            if (source_declarations.is_declared_global(walk.body, name)) walk.effect.add(.outside);

            return;
        };

        const reference = context.front.bindings().reference_at(found);

        switch (reference.resolution) {
            .bound => |binding| walk.step_into(
                &.{ .binding = binding, .offset = name.offset },
                mode,
            ),
            .builtin => {
                const is_a_script = view == .javascript;

                if (is_a_script) walk.effect.add(.outside);
            },
            .external, .maybe, .unresolved => walk.effect.add(.outside),
        }
    }

    fn step_pointee(walk: *Walk, base: View, mode: Mode) void {
        const context = walk.body.context;

        assert(!holds_references(context));
        assert(base.index() < context.front.node_count());

        const reached = switch (mode) {
            .each, .element, .keyed, .through => {
                walk.push(base, .element);

                return;
            },
            .reached => |reached| reached,
            .replaced => {
                walk.push(base, .through);

                return;
            },
        };

        const sharing: Sharing = if (reached.inner == null)
            source_sharing.pointee_sharing(context, base, reached.reach)
        else
            .unknown;

        if (sharing == .unknown) walk.effect.add(.unknown);

        walk.push(base, if (sharing == .shares) .element else .through);
    }

    fn step_reference(walk: *Walk, named: *const Named, binding: *const Binding) void {
        const context = walk.body.context;

        assert(named.offset <= context.source.len);
        assert(binding.name.end() <= context.source.len);

        if (!source_sharing.is_by_reference(context, binding)) return;

        switch (source_declarations.declared_by(walk.body, binding)) {
            .each => |iterable| walk.push(iterable, .through),
            .value => |value| walk.push(value, .replaced),
            else => walk.effect.add(.unknown),
        }
    }

    fn step_returned(walk: *Walk, call: *const View.Call, row: u32, mode: Mode) void {
        const context = walk.body.context;

        assert(holds_references(context));
        assert(row < context.tables.functions().len);

        const called = &context.tables.functions()[row];
        const is_deep = looks_inside(mode);
        const inner: Mode = if (is_deep) .element else .through;
        const returned = context.function_effects.?.return_at(row);
        const is_unknown = returned.partial or is_deep;

        if (returned.outside) walk.effect.add(.outside);
        if (is_unknown) walk.effect.add(.unknown);

        for (returned.captures()) |held| {
            const is_inside = is_deep or held.level == .inside;

            switch (source_calls.carried_into(walk.body, held, call.view.span().offset)) {
                .named => |named| walk.keep(&.{
                    .mode = if (is_inside) .element else .through,
                    .subject = .{ .named = named },
                }),
                .origin => |origin| walk.effect.add_at(origin, held.level),
            }
        }

        for (0..Effect.parameter_count_max) |position| {
            const ordinal: u32 = @intCast(position);
            if (!returned.writes(ordinal)) continue;

            switch (source_calls.argument_at(context, call, called, ordinal)) {
                .absent => {},
                .defaulted, .unknown => walk.effect.add(.unknown),
                .view => |argument| {
                    const is_inside = returned.reaches_inside(ordinal);

                    walk.push(argument, if (is_inside) .element else inner);
                },
            }
        }
    }

    fn step_stored(walk: *Walk, value: View, mode: Mode) void {
        const context = walk.body.context;

        assert(mode != .replaced);
        assert(value.index() < context.front.node_count());

        const is_built = switch (source_values.value_of(context, value)) {
            .call, .fresh => true,
            else => false,
        };

        const is_followed = is_built or holds_references(context);

        if (is_followed) {
            walk.push(value, mode_assigned(mode));
        } else {
            walk.effect.add(.unknown);
        }
    }
};

const assignment_count_max: u32 = 16;
const member_none: u32 = std.math.maxInt(u32);
const pending_count_max: u32 = 16;
const seen_count_max: u32 = 16;
const step_count_max: u32 = 64;

pub fn holds_references(context: *const Context) bool {
    assert(context.source.len > 0);

    return switch (context.front.language) {
        .javascript, .python, .typescript => true,
        else => false,
    };
}

pub fn reached_by(reach: Reach) Mode {
    const mode: Mode = .{ .reached = .{ .inner = null, .reach = reach } };

    assert(mode == .reached);

    return mode;
}

pub fn trace(body: *const Body, start: Trace, effect: *Effect) void {
    assert(body.context.front.language != .rust);
    assert(body.context.front.language != .zig);

    var walk: Walk = .{
        .body = body,
        .count = 1,
        .effect = effect,
        .pending = @splat(start),
        .seen = undefined,
        .seen_count = 0,
    };

    for (0..step_count_max) |_| {
        const held = walk.pop() orelse return;

        walk.step(&held);
    }

    effect.add(.unknown);
}

fn looks_inside(mode: Mode) bool {
    return switch (mode) {
        .each, .element, .keyed => true,
        .reached, .replaced, .through => false,
    };
}

fn mode_assigned(mode: Mode) Mode {
    return switch (mode) {
        .each, .element, .keyed => mode,
        .reached => |reached| if (reached.inner == null) .through else .element,
        .replaced, .through => .through,
    };
}
