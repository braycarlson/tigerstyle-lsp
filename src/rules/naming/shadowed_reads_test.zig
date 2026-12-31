const no_alias = @import("no_alias.zig");
const testing = @import("../testing.zig");

test "TIGER-1902 an odin using field hides the outer name its alias would take for a shadow" {
    const reported =
        \\#+feature using-stmt
        \\package main
        \\
        \\Inner :: struct { x: int }
        \\Box :: struct { point: []int }
        \\
        \\alone :: proc(box: Box, ok: bool) -> int {
        \\    if ok { using box; copied := point; return copied[0] }
        \\    return 0
        \\}
        \\
        \\beside_a_parameter :: proc(box: Box, point: Inner, ok: bool) -> int {
        \\    if ok { using box; copied := point; return copied[0] }
        \\    return 0
        \\}
        \\
        \\beside_a_variable :: proc(box: Box) -> int {
        \\    point := 3
        \\    { using box; copied := point; return copied[0] }
        \\    return point
        \\}
        \\
        \\written_through :: proc(box: Box, point: Inner) {
        \\    { using box; copied := point; copied[0] = 1 }
        \\}
        \\
        \\read_deeper :: proc(using box: Box, ok: bool) -> int {
        \\    copied := point
        \\    if ok { return copied[0] }
        \\    return 0
        \\}
        \\
        \\point :: 4
        \\
    ;

    const quiet =
        \\#+feature using-stmt
        \\package main
        \\
        \\Inner :: struct { x: int }
        \\Box :: struct { point: []int }
        \\
        \\inner_name :: proc(box: Box, point: Inner) -> int {
        \\    using box
        \\    copied := point
        \\    { point := 3; return copied[point] }
        \\}
        \\
        \\inner_loop :: proc(box: Box) -> int {
        \\    using box
        \\    copied := point
        \\    for point in 0..<3 { if copied[point] > 0 { return point } }
        \\    return 0
        \\}
        \\
        \\outer_name :: proc(point: int) -> int {
        \\    copied := point
        \\    { point := 3; return copied + point }
        \\}
        \\
        \\inner_using :: proc(box: Box, point: []int) -> int {
        \\    copied := point
        \\    { using box; return copied[0] + point[0] }
        \\}
        \\
        \\of_another_file :: proc(ok: bool) -> int {
        \\    copied := unread
        \\    unread := 3
        \\    return copied + unread
        \\}
        \\
    ;

    try testing.expect_anchors(no_alias, .odin, reported, &.{
        .{ 8, 34 },
        .{ 13, 34 },
        .{ 19, 28 },
        .{ 24, 28 },
        .{ 28, 15 },
    });

    try testing.expect_quiet(no_alias, .odin, quiet);
}
