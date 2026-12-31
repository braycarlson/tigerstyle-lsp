const std = @import("std");
const assert = std.debug.assert;
const assert_density = @import("shape.zig").assert_density;
const assert_parameters = @import("assertion.zig").assert_parameters;
const go_testing = @import("go_testing.zig");
const testing = @import("testing.zig");

fn expect_failing(source: []const u8, receivers: []const []const u8) !void {
    assert(source.len > 0);
    assert(receivers.len <= 16);

    var fixture: testing.Fixture = undefined;
    try fixture.init(.go, source);
    defer fixture.deinit();

    const context = &fixture.context;

    try std.testing.expect(!context.front.has_diagnostics());

    var found: u32 = 0;

    for (context.front.nodes_of(.call)) |node| {
        const call = context.view(node);
        if (!go_testing.fails(context, call)) continue;

        const receiver = call.go.child_first().?.child_first().?.text(source);

        try std.testing.expect(found < receivers.len);
        try std.testing.expectEqualStrings(receivers[found], receiver);

        found += 1;
    }

    try std.testing.expectEqual(receivers.len, found);
}

test "TIGER-1328 a go value of a testing type is known under each spelling" {
    try expect_failing(
        \\package p
        \\
        \\import tst "testing"
        \\
        \\type alias = tst.T
        \\type held struct{ t *tst.T }
        \\type outer struct { inner }
        \\type inner struct { *tst.B; name string }
        \\type runner interface { tst.TB; run() }
        \\
        \\func check(a *tst.T, b *tst.B, f *tst.F, tb tst.TB, m *tst.M, other *alias) {
        \\    a.Fatal("1")
        \\    b.Fatalf("2")
        \\    f.Error("3")
        \\    tb.Errorf("4")
        \\    m.Fail()
        \\    other.FailNow()
        \\    a.Log("5")
        \\}
        \\
        \\func reach(h held, o *outer, r runner, list []*tst.T) {
        \\    h.t.Fatal("1")
        \\    o.Fatal("2")
        \\    r.Fatal("3")
        \\    list[0].Fatal("4")
        \\    copied := h.t
        \\    copied.Fatal("5")
        \\}
        \\
    , &.{ "a", "b", "f", "tb", "other", "h.t", "o", "r", "list[0]", "copied" });
}

test "TIGER-1328 a dot import of testing makes a bare name a testing type" {
    try expect_failing(
        \\package p
        \\
        \\import . "testing"
        \\
        \\type held struct { *T }
        \\
        \\func check(t *T, b *B, f *F, tb TB, h held) {
        \\    t.Fatal("1")
        \\    b.Fatal("2")
        \\    f.Fatal("3")
        \\    tb.Fatal("4")
        \\    h.Fatal("5")
        \\}
        \\
    , &.{ "t", "b", "f", "tb", "h" });
}

test "TIGER-1328 a go value of another type is no testing value" {
    try expect_failing(
        \\package p
        \\
        \\import (
        \\    "log"
        \\    . "testing"
        \\
        \\    "example.com/fake/testing"
        \\)
        \\
        \\type own struct { *T }
        \\type copied T
        \\type hidden struct { *T; Fatal func(...any) }
        \\type unclear struct { *log.Logger; inner }
        \\type inner struct { *T }
        \\
        \\func (o own) Fatal(values ...any) { log.Fatal(values...) }
        \\
        \\func check(o own, c *copied, u *Unknown, other *testing.T, l *log.Logger) {
        \\    o.Fatal("1")
        \\    c.Fatal("2")
        \\    u.Fatal("3")
        \\    other.Fatal("4")
        \\    l.Fatal("5")
        \\    log.Fatal("6")
        \\    missing.Fatal("7")
        \\}
        \\
        \\func covered(h hidden, u unclear) {
        \\    h.Fatal("1")
        \\    u.Fatal("2")
        \\}
        \\
        \\func generic[T interface{ Fatal(...any) }](t T) { t.Fatal("1") }
        \\
        \\func shadowed(t *T) {
        \\    t.Helper()
        \\    {
        \\        t := log.Default()
        \\        t.Fatal("1")
        \\    }
        \\    type T struct{ *log.Logger }
        \\    var inner T
        \\    inner.Fatal("2")
        \\}
        \\
    , &.{});

    try expect_failing(
        \\package p
        \\
        \\func check(t *T) { t.Fatal("1") }
        \\
    , &.{});
}

test "TIGER-1328 a guarded check on a dot imported testing type is an assertion" {
    const source =
        \\package p
        \\
        \\import . "testing"
        \\
        \\func TestDot(t *T) {
        \\    if fill() != 1 { t.Fatal("a") }
        \\    if fill() != 2 { t.Errorf("a %d", 1) }
        \\}
        \\
        \\func FuzzDot(f *F) {
        \\    if fill() != 1 { f.FailNow() }
        \\    if fill() != 2 { f.Fail() }
        \\}
        \\
    ;

    try testing.expect_quiet(assert_density, .go, source);
}

test "TIGER-1328 a go test function is exempt under a dot import of testing" {
    const source =
        \\package p
        \\
        \\import . "testing"
        \\
        \\func TestDot(t *T) { use(t) }
        \\
        \\func BenchmarkDot(b *B) { use(b) }
        \\
        \\func FuzzDot(f *F) { use(f) }
        \\
        \\func TestMain(m *M) { use(m) }
        \\
        \\func TestWrong(b *B) { use(b) }
        \\
        \\func BenchmarkWrong(tb TB) { use(tb) }
        \\
        \\func TestCopy(t T) { use(t) }
        \\
    ;

    var findings = try testing.analyze_at(assert_parameters, .go, &.{
        .path = "dot_test.go",
        .source = source,
    });

    defer findings.deinit();

    try std.testing.expectEqual(3, findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), "assert b at entry") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(1), "assert tb at entry") != null);
    try std.testing.expect(std.mem.find(u8, findings.message(2), "assert t at entry") != null);
}
