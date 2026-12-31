const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const Context = @import("../context.zig");
const RecentType = @import("../recent.zig").RecentType;
const StrayCall = @import("stray_calls.zig").StrayCall;

context: *const Context,
matches: RecentType(Key, Matches),
order: []const u32,

const Namesakes = @This();

pub const Matches = struct {
    count: u32,
    overflowed: bool,
    rows: [row_count_max]u32,

    pub const row_count_max: u32 = 3;
    const none: Matches = .{ .count = 0, .overflowed = false, .rows = @splat(0) };

    fn push(matches: *Matches, row: u32) void {
        assert(!matches.overflowed);
        assert(matches.count <= row_count_max);
        assert(std.mem.findScalar(u32, matches.rows[0..matches.count], row) == null);

        if (matches.count == row_count_max) {
            matches.overflowed = true;

            return;
        }

        matches.rows[matches.count] = row;
        matches.count += 1;
    }

    pub fn sole_beside(matches: *const Matches, row: u32) ?u32 {
        assert(matches.count <= row_count_max);

        if (matches.overflowed) return null;

        var sole: ?u32 = null;

        for (matches.rows[0..matches.count]) |held| {
            if (held == row) continue;
            if (sole != null) return null;

            sole = held;
        }

        return sole;
    }
};

pub const Range = struct {
    end: u32,
    first: u32,

    pub fn count(range: Range) u32 {
        assert(range.first <= range.end);

        return range.end - range.first;
    }
};

const Holder = enum(u2) {
    none,
    spelled,
    word,

    fn of(context: *const Context, row: u32) Holder {
        const functions = context.tables.functions();

        assert(row < functions.len);

        const container = functions[row].container orelse return .none;

        for (context.span_text(container)) |byte| {
            if (!scan.is_identifier_part(byte)) return .spelled;
        }

        return .word;
    }
};

const Key = struct {
    count: ?u32,
    path: bool,
    range: Range,
};

const Probe = struct {
    container: []const u8 = "",
    context: *const Context,
    holder: Holder,
    name: []const u8,

    fn of(context: *const Context, row: u32) Probe {
        const functions = context.tables.functions();

        assert(row < functions.len);

        const holder: Holder = .of(context, row);
        const container = functions[row].container;

        return .{
            .container = if (holder == .word) context.span_text(container.?) else "",
            .context = context,
            .holder = holder,
            .name = context.span_text(functions[row].name),
        };
    }

    fn order(options: struct { other: *const Probe, probe: *const Probe }) std.math.Order {
        assert(options.probe.context == options.other.context);

        const names = std.mem.order(u8, options.probe.name, options.other.name);
        if (names != .eq) return names;

        const holders = std.math.order(
            @backingInt(options.probe.holder),
            @backingInt(options.other.holder),
        );

        if (holders != .eq) return holders;
        return std.mem.order(u8, options.probe.container, options.other.container);
    }

    fn precedes(probe: Probe, row: u32) bool {
        assert(probe.name.len > 0);
        assert(row < probe.context.tables.functions().len);

        const held: Probe = .of(probe.context, row);

        return Probe.order(.{ .other = &probe, .probe = &held }) == .lt;
    }

    fn reaches(probe: Probe, row: u32) bool {
        assert(probe.name.len > 0);
        assert(row < probe.context.tables.functions().len);

        const held: Probe = .of(probe.context, row);

        return Probe.order(.{ .other = &probe, .probe = &held }) != .gt;
    }
};

const Name = struct {
    context: *const Context,
    text: []const u8,

    fn order(name: *const Name, row: u32) std.math.Order {
        assert(name.text.len > 0);

        const functions = name.context.tables.functions();

        assert(row < functions.len);

        return std.mem.order(u8, name.context.span_text(functions[row].name), name.text);
    }

    fn precedes(name: Name, row: u32) bool {
        assert(name.text.len > 0);
        assert(row < name.context.tables.functions().len);

        return name.order(row) == .lt;
    }

    fn reaches(name: Name, row: u32) bool {
        assert(name.text.len > 0);
        assert(row < name.context.tables.functions().len);

        return name.order(row) != .gt;
    }
};

pub fn init(context: *const Context, order: []u32) Namesakes {
    assert(order.len <= context.tables.functions().len);
    assert(order.len <= std.math.maxInt(u32));

    for (order, 0..) |*row, index| {
        row.* = @intCast(index);
    }

    std.mem.sort(u32, order, context, row_less);

    return .{ .context = context, .matches = .empty, .order = order };
}

pub fn named(namesakes: *const Namesakes, name: []const u8) Range {
    assert(name.len > 0);

    const wanted: Name = .{ .context = namesakes.context, .text = name };
    const first = std.sort.partitionPoint(u32, namesakes.order, wanted, Name.precedes);
    const after = std.sort.partitionPoint(u32, namesakes.order, wanted, Name.reaches);

    assert(first <= after);

    return .{ .end = @intCast(after), .first = @intCast(first) };
}

pub fn held_by(namesakes: *const Namesakes, range: Range, container: []const u8) Range {
    assert(container.len > 0);
    assert(range.count() > 0);

    return namesakes.placed(range, .word, container);
}

pub fn owned_by(namesakes: *const Namesakes, range: Range, container: []const u8) Range {
    assert(container.len > 0);
    assert(range.count() > 0);

    for (container) |byte| {
        if (!scan.is_identifier_part(byte)) return namesakes.spelled_out(range);
    }

    return namesakes.held_by(range, container);
}

pub fn spelled_out(namesakes: *const Namesakes, range: Range) Range {
    assert(range.count() > 0);
    assert(range.end <= namesakes.order.len);

    return namesakes.placed(range, .spelled, "");
}

pub fn unheld(namesakes: *const Namesakes, range: Range) Range {
    assert(range.count() > 0);
    assert(range.end <= namesakes.order.len);

    return namesakes.placed(range, .none, "");
}

fn placed(
    namesakes: *const Namesakes,
    range: Range,
    holder: Holder,
    container: []const u8,
) Range {
    assert(range.count() > 0);
    assert(range.end <= namesakes.order.len);

    const context = namesakes.context;
    const rows = namesakes.order[range.first..range.end];
    const functions = context.tables.functions();

    const probe: Probe = .{
        .container = container,
        .context = context,
        .holder = holder,
        .name = context.span_text(functions[rows[0]].name),
    };

    const first = std.sort.partitionPoint(u32, rows, probe, Probe.precedes);
    const after = std.sort.partitionPoint(u32, rows, probe, Probe.reaches);

    assert(first <= after);

    return .{
        .end = range.first + @as(u32, @intCast(after)),
        .first = range.first + @as(u32, @intCast(first)),
    };
}

pub fn holds(namesakes: *const Namesakes, range: Range, row: u32) bool {
    const context = namesakes.context;
    const functions = context.tables.functions();

    assert(range.count() > 0);
    assert(row < namesakes.order.len);

    const name = functions[namesakes.order[range.first]].name;

    return std.mem.eql(u8, context.span_text(functions[row].name), context.span_text(name));
}

pub fn rows_in(namesakes: *const Namesakes, range: Range) []const u32 {
    assert(range.first <= range.end);
    assert(range.end <= namesakes.order.len);

    return namesakes.order[range.first..range.end];
}

pub fn fitting(namesakes: *Namesakes, stray: *const StrayCall, range: Range) Matches {
    assert(range.end <= namesakes.order.len);
    assert(stray.shape != .bare);

    const key: Key = .{ .count = stray.count, .path = stray.shape == .path, .range = range };
    const is_short = range.count() <= Matches.row_count_max;

    if (!is_short) {
        if (namesakes.matches.find(key)) |held| return held.*;
    }

    var matches: Matches = .none;

    for (namesakes.rows_in(range)) |row| {
        if (matches.overflowed) break;
        if (stray.fits(namesakes.context, row)) matches.push(row);
    }

    if (!is_short) _ = namesakes.matches.insert(key, matches);

    assert(matches.count <= range.count());

    return matches;
}

fn row_less(context: *const Context, left: u32, right: u32) bool {
    const functions = context.tables.functions();

    assert(left < functions.len);
    assert(right < functions.len);

    const left_name = context.span_text(functions[left].name);
    const right_name = context.span_text(functions[right].name);
    const names = std.mem.order(u8, left_name, right_name);
    if (names != .eq) return names == .lt;

    const left_probe: Probe = .of(context, left);
    const right_probe: Probe = .of(context, right);
    const order = Probe.order(.{ .other = &right_probe, .probe = &left_probe });
    if (order != .eq) return order == .lt;
    return left < right;
}
