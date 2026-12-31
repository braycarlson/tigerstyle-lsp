const std = @import("std");
const assert = std.debug.assert;
const no_dynamic_alloc = @import("no_dynamic_alloc.zig");
const testing = @import("../testing.zig");

const declarations =
    \\package p
    \\
    \\import "strings"
    \\
    \\type alias = []int
    \\type grid [2]int
    \\type names []string
    \\type point struct{ x, y int }
    \\type rows [2][]int
    \\type set map[string]struct{}
    \\type stack[T any] []T
    \\
    \\
;

test "TIGER-1696 a go literal is read by its type, however the type is spelled" {
    const source = declarations ++
        \\func work(out chan *point) {
        \\    use(map[string]struct{}{})
        \\    use([]struct{ x int }{{1}})
        \\    use([]interface{}{1})
        \\    use(&struct{ x int }{1})
        \\    use([]func(){work})
        \\    use(map[string]func() struct{}{})
        \\    use([]<-chan int{nil})
        \\    use([][]int{[]int{1}})
        \\    use(names{"a"}, set{}, alias{1}, stack[int]{1})
        \\    use(rows{{1}, 1: {2}})
        \\    use([1]*point{{1, 2}})
        \\    use((&point{1, 2}).x)
        \\    use(&(grid{1, 2}))
        \\    out <- &point{1, 2}
        \\    use([][]int{{1}, {2}}, []*point{{1, 2}}, map[string][]int{"a": {1}})
        \\}
        \\
    ;

    try testing.expect_anchors(no_dynamic_alloc, .go, source, &.{
        .{ 14, 28 },
        .{ 15, 26 },
        .{ 16, 22 },
        .{ 17, 25 },
        .{ 18, 17 },
        .{ 19, 35 },
        .{ 20, 21 },
        .{ 21, 16 },
        .{ 21, 22 },
        .{ 22, 14 },
        .{ 22, 24 },
        .{ 22, 33 },
        .{ 22, 48 },
        .{ 23, 14 },
        .{ 23, 22 },
        .{ 24, 19 },
        .{ 25, 16 },
        .{ 26, 15 },
        .{ 27, 18 },
        .{ 28, 16 },
        .{ 28, 36 },
        .{ 28, 62 },
    });
}

test "TIGER-1696 a go literal that is a value is no allocation" {
    const source = declarations ++
        \\func work(done chan struct{}) {
        \\    use(struct{}{}, struct{ x int }{1}, point{1, 2}, grid{1, 2})
        \\    use([2]struct{ x int }{{1}, {2}}, [...]string{"a"}, [2]func(){work, work})
        \\    use(strings.Builder{}, Remote{}, [1]map[string]int{})
        \\    done <- struct{}{}
        \\    for range [2]struct{}{} {
        \\        use(1)
        \\    }
        \\    for _, item := range (point{1, 2}).all() {
        \\        use(item)
        \\    }
        \\    switch kind := any(done).(type) {
        \\    case chan struct{}:
        \\        use(kind)
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(no_dynamic_alloc, .go, source);
}

test "TIGER-1696 go literals take time in proportion to their number" {
    try testing.expect_linear(&.{
        .code = "TS016",
        .count = 200,
        .language = .go,
        .path = "held.go",
        .source_of = literals_source,
    });
}

fn literals_source(gpa: std.mem.Allocator, count: u32) ![]u8 {
    assert(count > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, declarations ++ "func work() {\n    use([2][]point{{\n");
    for (0..count) |_| try source.appendSlice(gpa, "        {1, 2},\n");
    try source.appendSlice(gpa, "    }})\n");

    for (0..count) |_| {
        try source.appendSlice(gpa, "    use([]struct{ x int }{{1}}, rows{{1}}, &point{1, 2})\n");
    }

    try source.appendSlice(gpa, "}\n");

    return source.toOwnedSlice(gpa);
}
