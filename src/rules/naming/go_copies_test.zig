const std = @import("std");
const assert = std.debug.assert;
const naming = @import("../naming.zig");
const no_alias = @import("no_alias.zig");
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const ValueCopies = @import("value_copies.zig");

const declarations =
    \\package p
    \\
    \\import (
    \\    "encoding/json"
    \\    "net/http"
    \\)
    \\
    \\type Pair struct {
    \\    attr  int
    \\    inner struct{ count int }
    \\    next  *Pair
    \\    rows  []int
    \\    table [3]struct{ count int }
    \\}
    \\
    \\var settled, state Pair
    \\
    \\func change()                      { state.attr++ }
    \\func makePair() (Pair, error)      { return Pair{}, nil }
    \\func (p *Pair) set(attr int)       { p.attr = attr }
    \\func (p Pair) sum(attr int) int    { return p.attr + attr }
    \\
;

const embedded_steps: testing.Steps = .{
    .first = "package p\n\ntype step_0 struct{ attr int }\n" ++
        "func (step *step_0) set(attr int) { step.attr = attr }\n",
    .last = "\nfunc run(step step_{[count]d}) int {{\n" ++
        "\theld := step\n\theld.set(1)\n\treturn held.attr + step.attr\n}}\n",
    .next = "type step_{[index]d} struct{{ step_{[before]d} }}\n",
};

fn copy_at(context: *const Context, wanted: u32) ValueCopies.Copy {
    assert(context.front.language == .go);
    assert(wanted < context.front.bindings().count());

    var passed: u32 = 0;

    const statement = for (0..context.front.node_count()) |node| {
        const view = context.view(@intCast(node)).go;
        if (view.kind() != .assign_stmt) continue;
        if (view.token_first(.colon_equal) == null) continue;
        if (passed == wanted) break view;

        passed += 1;
    } else unreachable;

    const name = statement.child_first().?;
    const bindings = context.front.bindings();

    const alias = for (0..bindings.count()) |binding| {
        if (bindings.at(@intCast(binding)).node == name.index()) break binding;
    } else unreachable;

    return .{
        .after = statement.span().end(),
        .alias = @intCast(alias),
        .owner = naming.enclosing_body(.{ .go = statement }).?,
        .value = .{ .go = statement.children().last().? },
    };
}

fn deep_copies(gpa: std.mem.Allocator, count: u32) ![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, "package p\n\nfunc run(rows ");

    for (0..count) |_| try source.appendSlice(gpa, "[1]");

    try source.appendSlice(gpa, "int) int {\n\theld := rows\n\theld");

    for (0..count) |_| try source.appendSlice(gpa, "[0]");

    try source.appendSlice(gpa, " = 1\n\treturn len(held) + len(rows)\n}\n");

    return source.toOwnedSlice(gpa);
}

fn growing_copies(gpa: std.mem.Allocator, count: u32) anyerror![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, "package p\n\ntype pair struct{ attr int }\n\n");
    try source.appendSlice(gpa, "var settled pair\n\n");

    for (0..count) |index| {
        try source.print(
            gpa,
            "func read_{d}() int {{\n\theld := settled\n\treturn held.attr\n}}\n\n",
            .{index},
        );
    }

    try source.appendSlice(gpa, "func several(held pair) {\n");

    for (0..count) |index| try source.print(gpa, "\tcopy_{d} := held\n", .{index});

    try source.appendSlice(gpa, "}\n");

    return source.toOwnedSlice(gpa);
}

test "TIGER-1516 a go copy of a value is a variable of its own once either side changes" {
    const source = declarations ++
        \\
        \\func called() Pair {
        \\    base, err := makePair()
        \\    marker := base
        \\    marker.attr, _ = 5, err
        \\    return marker
        \\}
        \\
        \\func (p Pair) method() Pair {
        \\    dup := p
        \\    dup.set(5)
        \\    return dup
        \\}
        \\
        \\func (p Pair) pointer(data []byte) Pair {
        \\    dup := p
        \\    _ = json.Unmarshal(data, &dup)
        \\    return dup
        \\}
        \\
        \\func (p Pair) snapshot() int {
        \\    before := p
        \\    p.inner.count = 5
        \\    return before.attr - p.attr
        \\}
        \\
        \\func observed() bool {
        \\    before := state
        \\    change()
        \\    return before.attr != state.attr
        \\}
        \\
        \\func (p Pair) handed(table [4]int, sort func([]int)) bool {
        \\    before, first := p, table
        \\    _ = json.Unmarshal(nil, &p)
        \\    sort(table[1:])
        \\    return before.attr == p.attr && first == table
        \\}
        \\
        \\func ranged(rows []Pair, table [4]int) []int {
        \\    for _, row := range rows {
        \\        held := row
        \\        held.table[0].count++
        \\    }
        \\    part := table
        \\    return part[:]
        \\}
        \\
        \\func (p Pair) looped(rows []int) Pair {
        \\    dup := p
        \\    for dup.attr = range rows {
        \\        change()
        \\    }
        \\    return dup
        \\}
        \\
    ;

    try testing.expect_quiet(no_alias, .go, source);
}

test "TIGER-1516 a go copy that shares its state or never changes is an alias" {
    const source = declarations ++
        \\
        \\func shared(p Pair, header http.Header, rows []int) {
        \\    first := p
        \\    first.next.attr = 5
        \\    second := p
        \\    second.rows[0] = 5
        \\    third := p
        \\    _ = third.sum(third.attr)
        \\    fourth := header
        \\    fourth["a"] = nil
        \\    fifth := rows
        \\    fifth[0] = 5
        \\    sixth := settled
        \\    _ = sixth
        \\}
        \\
        \\func shadowed() {
        \\    type Pair map[string]int
        \\    held := Pair{}
        \\    dup := held
        \\    dup["a"] = 5
        \\}
        \\
    ;

    try testing.expect_anchors(no_alias, .go, source, &.{
        .{ 24, 14 },
        .{ 26, 15 },
        .{ 28, 14 },
        .{ 30, 15 },
        .{ 32, 14 },
        .{ 34, 14 },
        .{ 41, 12 },
    });
}

test "TIGER-1647 a go variable whose address the function takes is no alias" {
    const changes =
        \\
        \\type (
        \\    count  int
        \\    holder struct{ inner }
        \\    inner  struct{ n int }
        \\    list   []int
        \\    names  map[string]int
        \\    owner  struct{ *inner }
        \\    rows   struct {
        \\        items list
        \\        part  *inner
        \\        total count
        \\    }
        \\)
        \\
        \\func (c *count) add(n int)      { *c += count(n) }
        \\func (i inner) get() int        { return i.n }
        \\func (i *inner) set(n int)      { i.n = n }
        \\func (l *list) push(item int)   { *l = append(*l, item) }
        \\func (l list) size() int        { return len(l) }
        \\func (n *names) reset()         { *n = nil }
        \\func advance(rest *[]int)       { *rest = (*rest)[1:] }
        \\func fill(table *http.Header)   { *table = nil }
        \\func follow(node **Pair)        { *node = (*node).next }
        \\func step(seed *int)            { *seed++ }
        \\
    ;

    const quiet = declarations ++ changes ++
        \\
        \\func lent(data []int, seed int, next *Pair, header http.Header, items list) int {
        \\    rest := data
        \\    advance(&rest)
        \\    state := seed
        \\    step((&state))
        \\    node := next
        \\    follow(&node)
        \\    table := header
        \\    fill(&table)
        \\    held := items
        \\    held.push(1)
        \\    return len(rest) + state + node.attr + len(table) + len(held)
        \\}
        \\
        \\func methods(total count, all names, h holder, i inner, r rows) int {
        \\    next := total
        \\    next.add(1)
        \\    none := all
        \\    none.reset()
        \\    promoted := h
        \\    promoted.set(1)
        \\    bound := i
        \\    set := bound.set
        \\    set(1)
        \\    listed := r
        \\    listed.items.push(1)
        \\    summed := r
        \\    (summed.total).add(1)
        \\    outer := h
        \\    outer.n = 1
        \\    summed.part, promoted.n = nil, outer.n
        \\    parts := len(listed.items) + int(summed.total)
        \\    return int(next) + len(none) + promoted.n + bound.n + parts
        \\}
        \\
        \\type wrapped struct{ holder }
        \\
        \\func inherited(w wrapped) int {
        \\    far := w
        \\    far.n = 1
        \\    called := w
        \\    called.set(1)
        \\    return far.n + called.n
        \\}
        \\
        \\type line [2]int
        \\
        \\func (l line) index() int { return l[0] }
        \\
        \\func indexed(l line, p Pair, index int) int {
        \\    placed := l
        \\    placed[index] = 1
        \\    grouped := p
        \\    (grouped).attr = 1
        \\    return placed[0] + grouped.attr
        \\}
        \\
    ;

    const reported = declarations ++ changes ++
        \\
        \\func kept(data []int, count int, next *Pair, items list) int {
        \\    rest := data
        \\    step(&rest[0])
        \\    total := count
        \\    mask := total & count
        \\    node := next
        \\    step(&node.attr)
        \\    held := items
        \\    return len(rest) + mask + node.attr + held.size()
        \\}
        \\
        \\func methods(items *list, i inner, o owner, r rows) int {
        \\    pointer := items
        \\    pointer.push(1)
        \\    read := i
        \\    get := read.get
        \\    shared := o
        \\    shared.set(1)
        \\    behind := o
        \\    behind.n = 1
        \\    reached := r
        \\    reached.part.set(1)
        \\    return len(*pointer) + get() + shared.n + behind.n + reached.part.n
        \\}
        \\
        \\type outer struct{ owner }
        \\
        \\func inherited(o outer) int {
        \\    far := o
        \\    far.n = 1
        \\    called := o
        \\    called.set(1)
        \\    return far.n + called.n
        \\}
        \\
        \\func parts(bounds [2]int, data []int, rows []int) int {
        \\    ends := bounds
        \\    rest := data[ends[0]:ends[1]]
        \\    place := bounds
        \\    rows[place[0]] = 1
        \\    return len(rest) + rows[0]
        \\}
        \\
    ;

    try testing.expect_quiet(no_alias, .go, quiet);
    try testing.expect_anchors(no_alias, .go, reported, &.{
        .{ 49, 13 },
        .{ 51, 14 },
        .{ 53, 13 },
        .{ 55, 13 },
        .{ 60, 16 },
        .{ 62, 13 },
        .{ 64, 15 },
        .{ 66, 15 },
        .{ 68, 16 },
        .{ 76, 12 },
        .{ 78, 15 },
        .{ 84, 13 },
        .{ 86, 14 },
    });
}

test "TIGER-1647 a go variable saved before the address of its original is taken is no alias" {
    const changes =
        \\package p
        \\
        \\type Pair struct{ attr int }
        \\type list []int
        \\
        \\var shared []int
        \\
        \\func (l *list) push(item int) { *l = append(*l, item) }
        \\func advance(rest *[]int)     { *rest = (*rest)[1:] }
        \\func refill()                 { advance(&shared) }
        \\func step(seed *int)          { *seed++ }
        \\
    ;

    const quiet = changes ++
        \\
        \\func called(data []int, items list, count int) int {
        \\    before := data
        \\    advance(&data)
        \\    held := items
        \\    items.push(1)
        \\    total := count
        \\    func() { step((&count)) }()
        \\    return len(before) + len(held) + total
        \\}
        \\
        \\func enclosed(count int, p Pair) int {
        \\    bump := func() { step(&count) }
        \\    set := func() { p.attr = 1 }
        \\    before := count
        \\    held := p
        \\    bump()
        \\    set()
        \\    return before + held.attr
        \\}
        \\
        \\func global() int {
        \\    before := shared
        \\    refill()
        \\    return len(before)
        \\}
        \\
    ;

    const reported = changes ++
        \\
        \\func parts(data []int, node *Pair) int {
        \\    advance(&data)
        \\    before := data
        \\    step(&data[0])
        \\    other := node
        \\    step(&node.attr)
        \\    return len(before) + other.attr
        \\}
        \\
        \\func shadowed(data []int) int {
        \\    before := data
        \\    {
        \\        data := []int{1}
        \\        advance(&data)
        \\    }
        \\    return len(before)
        \\}
        \\
    ;

    try testing.expect_quiet(no_alias, .go, quiet);
    try testing.expect_anchors(no_alias, .go, reported, &.{
        .{ 15, 15 },
        .{ 17, 14 },
        .{ 23, 15 },
    });
}

test "TIGER-1647 a go copy that changes deeper than the bound is an alias" {
    const gpa = std.testing.allocator;

    for ([_]u32{ 1, 15, 16, 17, 63, 64, 65, 200 }) |count| {
        const source = try deep_copies(gpa, count);
        defer gpa.free(source);

        if (count < 64) {
            try testing.expect_quiet(no_alias, .go, source);
        } else {
            try testing.expect_anchors(no_alias, .go, source, &.{.{ 4, 10 }});
        }
    }
}

test "TIGER-1647 a go method behind more embedded types than the bound changes no copy" {
    const gpa = std.testing.allocator;

    for ([_]u32{ 1, 31, 32, 33, 100 }) |count| {
        const source = try testing.source_in_steps(gpa, count, embedded_steps);
        defer gpa.free(source);

        if (count < 32) {
            try testing.expect_quiet(no_alias, .go, source);
        } else {
            try testing.expect_anchors(no_alias, .go, source, &.{.{ count + 7, 10 }});
        }
    }
}

test "TIGER-1516 the answer for a go copy does not depend on the copies asked before" {
    const source =
        \\package p
        \\
        \\type pair struct{ attr int }
        \\
        \\func run(held pair) {
        \\    first := held
        \\    held.attr = 1
        \\    second := held
        \\    held.attr = 2
        \\    third := held
        \\    use(first, second, third)
        \\}
        \\
    ;

    var fixture: testing.Fixture = undefined;
    try fixture.init(.go, source);
    defer fixture.deinit();

    const context = &fixture.context;
    var copies: ValueCopies = .empty;

    for ([_]u32{ 2, 0, 1, 2, 1, 0 }) |wanted| {
        const copy = copy_at(context, wanted);

        try std.testing.expectEqual(wanted < 2, copies.is_changed(context, &copy));
    }
}

test "TIGER-1516 go copies of one value take time in proportion to their number" {
    try testing.expect_linear(&.{
        .code = "TS045",
        .count = 300,
        .language = .go,
        .path = "copies.go",
        .source_of = growing_copies,
    });
}
