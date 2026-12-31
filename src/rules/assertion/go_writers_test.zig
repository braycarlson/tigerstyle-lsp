const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_side_effects = @import("assert_side_effects.zig");
const go_standard = @import("../go_standard.zig");
const go_writers = @import("go_writers.zig");
const testing = @import("../testing.zig");
const Call = go_standard.Call;

const imports =
    \\package p
    \\
    \\import (
    \\    "context"
    \\    "image"
    \\    "math/big"
    \\    "math/bits"
    \\    "os"
    \\    "slices"
    \\    "sync"
    \\    "sync/atomic"
    \\    "syscall"
    \\    "time"
    \\
    \\    "example.com/calc"
    \\    "github.com/stretchr/testify/assert"
    \\)
    \\
    \\type event struct {
    \\    time.Time
    \\    at      time.Time
    \\    pending sync.WaitGroup
    \\}
    \\
    \\
;

fn write_source(source: *std.ArrayList(u8), gpa: std.mem.Allocator, row: *const Call) !void {
    assert(row.name.len > 0);
    assert(row.path.len > 0);

    const separator = std.mem.findScalarLast(u8, row.path, '/');
    const package = if (separator) |held| row.path[held + 1 ..] else row.path;

    try source.print(gpa, "package p\n\nimport \"{s}\"\n\n", .{row.path});

    if (row.holder.len == 0) {
        try source.print(gpa, "func run() {{ _ = {s}.{s}(", .{ package, row.name });
    } else {
        try source.print(
            gpa,
            "func run(held *{s}.{s}) {{ _ = held.{s}(",
            .{ package, row.holder, row.name },
        );
    }

    for (row.parameters, 0..) |_, index| try source.print(gpa, "unknown{d}, ", .{index});

    try source.appendSlice(gpa, ") }\n");
}

test "TIGER-1691 a call on a standard type is judged by that type's own method" {
    const gpa = std.testing.allocator;

    for (&go_standard.calls) |*row| {
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(gpa);

        try write_source(&source, gpa, row);

        errdefer std.debug.print("{s}\n", .{source.items});

        var fixture: testing.Fixture = undefined;
        try fixture.init(.go, source.items);
        defer fixture.deinit();

        const context = &fixture.context;
        const node = context.front.nodes_of(.call)[0];
        const may_write = go_writers.may_write(context, context.view(node).go, row.name);

        try std.testing.expect(!context.front.has_diagnostics());
        try std.testing.expectEqual(row.writes, may_write);
    }
}

test "TIGER-1691 a go method that returns a new value is no write" {
    const source = imports ++
        \\func TestValues(t *testing.T, step time.Duration, held event, unknown Remote) {
        \\    now, parent := time.Now(), context.Background()
        \\    ctx, cancel := context.WithTimeout(parent, 2*time.Second)
        \\    defer cancel()
        \\    status := syscall.WaitStatus(0)
        \\    assert.True(t, now.Add(step).After(now))
        \\    assert.True(t, now.UTC().Truncate(step).After(now))
        \\    assert.True(t, held.at.Add(step).After(held.Truncate(step)))
        \\    assert.True(t, step.Truncate(1) == time.Since(now).Truncate(1))
        \\    assert.True(t, unknown.At().Add(-step) == unknown.At().Truncate(2*time.Hour))
        \\    assert.NotNil(t, ctx.Done())
        \\    assert.NotNil(t, unknown.Context().Done())
        \\    assert.True(t, status.Signal() == unknown.Sys().(syscall.WaitStatus).Signal())
        \\    assert.True(t, image.Pt(1, 2).Add(image.Pt(3, 4)) == unknown.Corner().Add(image.ZP))
        \\    assert.True(t, len(slices.Grow([]int{}, 4)) == Add(1, 2))
        \\    assert.True(t, first(bits.Add(1, 2, 0)) == calc.Add(1, 2))
        \\    assert.True(t, time.Time.Add(now, step) == now)
        \\    assert.True(t, first(unknown.Curve().Add(one, two, three, four)) == one)
        \\}
        \\
    ;

    try testing.expect_quiet(assert_side_effects, .go, source);
}

test "TIGER-1691 a go method that writes its receiver still reports under a shared name" {
    const source = imports ++
        \\func TestWriters(t *testing.T, held *event, unknown Remote) {
        \\    var count atomic.Int64
        \\    number := big.NewInt(1)
        \\    file, _ := os.CreateTemp("", "x")
        \\    process, _ := os.FindProcess(1)
        \\    step := time.Second
        \\    assert.Equal(t, 1, count.Add(1))
        \\    assert.Equal(t, 2, number.Add(number, number))
        \\    assert.Equal(t, 2, (*big.Int).Add(number, number, number))
        \\    assert.NoError(t, file.Truncate(0))
        \\    assert.NoError(t, os.Truncate("a", 5))
        \\    assert.NoError(t, process.Signal(os.Kill))
        \\    assert.True(t, unknown.Delete("a"))
        \\    assert.True(t, unknown.Add("a"))
        \\    assert.NotNil(t, unknown.Add(one, two))
        \\    assert.NotNil(t, unknown.Add(&step))
        \\    assert.NotNil(t, unknown.Add(held, held, held, held))
        \\    assert.NoError(t, Read(file))
        \\}
        \\
    ;

    try testing.expect_anchors(assert_side_effects, .go, source, &.{
        .{ 31, 24 },
        .{ 32, 24 },
        .{ 33, 24 },
        .{ 34, 23 },
        .{ 35, 23 },
        .{ 36, 23 },
        .{ 37, 20 },
        .{ 38, 20 },
        .{ 39, 22 },
        .{ 40, 22 },
        .{ 41, 22 },
        .{ 42, 23 },
    });
}

test "TIGER-1691 a go function is judged by the methods its body calls" {
    const source = imports ++
        \\func assert(held bool) { if !held { panic("assertion failed") } }
        \\func (e *event) late() bool { return e.at.Add(time.Hour).Before(e.Truncate(time.Hour)) }
        \\func (e *event) finish() bool { e.pending.Done(); return true }
        \\func (e *event) begin() bool { e.pending.Add(1); return true }
        \\
        \\func check(e *event) {
        \\    assert(e.late())
        \\    assert(e.finish())
        \\    assert(e.begin())
        \\}
        \\
    ;

    try testing.expect_anchors(assert_side_effects, .go, source, &.{ .{ 32, 12 }, .{ 33, 12 } });
}
