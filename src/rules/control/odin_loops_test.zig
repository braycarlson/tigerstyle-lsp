const bounded_loops = @import("bounded_loops.zig");
const testing = @import("../testing.zig");

test "TIGER-1901 an odin loop reads the iterator out of the type its file gives the callee" {
    const source =
        \\package p
        \\
        \\Rows :: proc(it: ^Iter) -> []int
        \\Step :: proc(it: ^Iter) -> (int, bool)
        \\Iter :: struct { rows: Rows, step: Step }
        \\
        \\both :: proc{ step_one, step_two }
        \\none :: proc{ rows_one, rows_two }
        \\some :: proc{ step_one, rows_two }
        \\rows_one :: proc(it: ^Iter) -> []int { return nil }
        \\rows_two :: proc(it: ^Iter, by: int) -> []int { return nil }
        \\step_one :: proc(it: ^Iter) -> (int, bool) { return 0, false }
        \\step_two :: proc(it: ^Iter, by: int) -> (n: int, ok: bool) { return 0, false }
        \\
        \\parameters :: proc(next: Rows, step: Step, plain: proc(it: ^Iter) -> (int, bool)) {
        \\    it: Iter
        \\    for row in next(&it) { _ = row }
        \\    for row in step(&it) { _ = row }
        \\    for row in plain(&it) { _ = row }
        \\}
        \\
        \\fields :: proc(it: ^Iter) {
        \\    for row in it.rows(it) { _ = row }
        \\    for row in it.step(it) { _ = row }
        \\    for row in it->rows() { _ = row }
        \\    for row in it->step() { _ = row }
        \\}
        \\
        \\locals :: proc(it: ^Iter) {
        \\    held := it.rows
        \\    next := held
        \\    for row in next(it) { _ = row }
        \\    moved := it.step
        \\    for row in moved(it) { _ = row }
        \\}
        \\
        \\groups :: proc(it: ^Iter) {
        \\    for row in both(it) { _ = row }
        \\    for row in none(it) { _ = row }
        \\    for row in some(it) { _ = row }
        \\}
        \\
    ;

    try testing.expect_anchors(bounded_loops, .odin, source, &.{
        .{ 18, 5 },
        .{ 19, 5 },
        .{ 24, 5 },
        .{ 26, 5 },
        .{ 34, 5 },
        .{ 38, 5 },
    });
}

test "TIGER-1901 an odin loop that takes addresses or walks in reverse walks no iterator" {
    const source =
        \\package p
        \\
        \\import "items"
        \\
        \\walk :: proc(held: ^items.Held) {
        \\    kept: items.Held
        \\    for &row in items.view(&kept) { row += 1 }
        \\    for key, &row in items.table(&kept) { row += key }
        \\    #reverse for row in items.view(&kept) { _ = row }
        \\    for &row in items.next(held) { row += 1 }
        \\    for row in items.view(&kept) { _ = row }
        \\    for row in items.next(held) { _ = row }
        \\}
        \\
    ;

    try testing.expect_anchors(bounded_loops, .odin, source, &.{ .{ 11, 5 }, .{ 12, 5 } });
}
