const std = @import("std");
const assert = std.debug.assert;
const no_recursion = @import("no_recursion.zig");
const testing = @import("../testing.zig");
const Depths = struct { operand: u32, parameter: u32 };

fn deep_group(gpa: std.mem.Allocator, depths: Depths) ![]u8 {
    assert(depths.operand > 0);
    assert(depths.parameter > 0);

    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(gpa);

    try source.appendSlice(gpa, "package p\n\ngrouped :: proc{nested, one}\n");
    try source.appendSlice(gpa, "pick :: proc{flat, nested}\n\n");
    try source.appendSlice(gpa, "flat :: proc(n: int) {\n\tpick(");
    try source.appendNTimes(gpa, '~', depths.operand);
    try source.appendSlice(gpa, "n)\n}\n\none :: proc(n: int) {\n\tgrouped(");
    try source.appendNTimes(gpa, '(', depths.operand);
    try source.append(gpa, 'n');
    try source.appendNTimes(gpa, ')', depths.operand);
    try source.appendSlice(gpa, ")\n}\n\nnested :: proc(rows: ");

    for (0..depths.parameter) |_| try source.appendSlice(gpa, "[1]");

    try source.appendSlice(gpa, "int) {\n\tpick(rows)\n}\n");

    return source.toOwnedSlice(gpa);
}

test "a group call whose operand type selects another member closes no cycle" {
    const source =
        \\package probe
        \\
        \\import "core:strings"
        \\
        \\Circle :: struct {
        \\    radius: f32,
        \\}
        \\
        \\Key :: struct {
        \\    at:   int,
        \\    name: string,
        \\}
        \\
        \\First :: struct {
        \\    first: int,
        \\}
        \\
        \\Second :: struct {
        \\    second: int,
        \\}
        \\
        \\area :: proc{area_circle, area_radius}
        \\count :: proc{count_int, count_string}
        \\date :: proc{date_all, date_parts}
        \\find :: proc{find_key, find_name}
        \\print :: proc{print_int, print_string}
        \\show :: proc{show_bool, show_int}
        \\sine :: proc{sine_number, sine_vector}
        \\wrap :: proc{wrap_at, wrap_key}
        \\
        \\area_circle :: proc(c: Circle) -> First {
        \\    picked: Second = area(c.radius)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\area_radius :: proc(radius: f32) -> Second {
        \\    return {}
        \\}
        \\
        \\count_int :: proc(n: int) -> First {
        \\    return {}
        \\}
        \\
        \\count_string :: proc(s: string) -> Second {
        \\    picked: First = count(strings.count(s, "a"))
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\date_all :: proc(parts: [3]int) -> First {
        \\    picked: Second = date(parts[0], parts[1], parts[2])
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\date_parts :: proc(year, month, day: int) -> Second {
        \\    return {}
        \\}
        \\
        \\find_key :: proc(k: Key) -> First {
        \\    picked: Second = find(k.name)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\find_name :: proc(name: string) -> Second {
        \\    return {}
        \\}
        \\
        \\print_int :: proc(n: int) -> First {
        \\    return {}
        \\}
        \\
        \\print_string :: proc(s: string) -> Second {
        \\    picked: First = print(len(s))
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\show_bool :: proc(b: bool) -> First {
        \\    picked: Second = show(1 if b else 0)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\show_int :: proc(n: int) -> Second {
        \\    return {}
        \\}
        \\
        \\sine_number :: proc(x: f32) -> f32 {
        \\    return x
        \\}
        \\
        \\sine_vector :: proc(v: [2]f32) -> [2]f32 {
        \\    return {sine(v.x), sine(v.y)}
        \\}
        \\
        \\wrap_at :: proc(at: int) -> First {
        \\    return {}
        \\}
        \\
        \\wrap_key :: proc(k: Key) -> Second {
        \\    picked: First = wrap(k.at + 1)
        \\    _ = picked
        \\    return {}
        \\}
        \\
    ;

    try testing.expect_quiet(no_recursion, .odin, source);
}

test "a group call that selects its own member closes a cycle" {
    const source =
        \\package probe
        \\
        \\import "core:strings"
        \\
        \\Key :: struct {
        \\    at:       int,
        \\    children: []Key,
        \\    name:     string,
        \\    named:    map[string]Key,
        \\    next:     ^Key,
        \\}
        \\
        \\First :: struct {
        \\    first: int,
        \\}
        \\
        \\Second :: struct {
        \\    second: int,
        \\}
        \\
        \\LIMIT :: 5
        \\
        \\make_key :: proc() -> Key {
        \\    return {}
        \\}
        \\
        \\make_pair :: proc() -> (Key, bool) {
        \\    return {}, false
        \\}
        \\
        \\visit :: proc{visit_int, visit_key, visit_pointer, visit_string}
        \\
        \\visit_int :: proc(n: int) -> First {
        \\    a: First = visit(n - 1)
        \\    b: First = visit(1)
        \\    c: First = visit(LIMIT)
        \\    d: First = visit(int(2.0))
        \\    e: First = visit(cast(int)n)
        \\    f: First = visit(n if n > 1 else 0)
        \\    g: First = visit(min(n, 3))
        \\    h: First = visit(len("text"))
        \\    _, _, _, _, _, _, _, _ = a, b, c, d, e, f, g, h
        \\    return {}
        \\}
        \\
        \\visit_key :: proc(k: Key) -> Second {
        \\    if len(k.children) > 0 {
        \\        picked: Second = visit(k.children[0])
        \\        _ = picked
        \\    }
        \\    for child in k.children {
        \\        picked: Second = visit(child)
        \\        _ = picked
        \\    }
        \\    if child, ok := k.named["a"]; ok {
        \\        picked: Second = visit(child)
        \\        _ = picked
        \\    }
        \\    made := make_key()
        \\    pair, _ := make_pair()
        \\    a: Second = visit(made)
        \\    b: Second = visit(pair)
        \\    c: Second = visit(make_key())
        \\    d: Second = visit(k.next^)
        \\    e: Second = visit(Key{at = 1})
        \\    _, _, _, _, _ = a, b, c, d, e
        \\    return {}
        \\}
        \\
        \\visit_pointer :: proc(k: ^Key) -> [2]int {
        \\    if k == nil do return {}
        \\    a: [2]int = visit(k.next)
        \\    b: [2]int = visit(&k.children[0])
        \\    c: [2]int = visit(new(Key))
        \\    _, _, _ = a, b, c
        \\    return {}
        \\}
        \\
        \\visit_string :: proc(s: string) -> [3]int {
        \\    a: [3]int = visit(s[1:])
        \\    b: [3]int = visit("text")
        \\    c: [3]int = visit(string(s[:1]))
        \\    _, _, _ = a, b, c
        \\    return {}
        \\}
        \\
        \\wait :: proc{wait_name, wait_number}
        \\
        \\wait_name :: proc(name: string) -> First {
        \\    trimmed: string = strings.trim_space(name)
        \\    picked: First = wait(trimmed)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\wait_number :: proc(number: int) -> Second {
        \\    return {}
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .odin, source, &.{
        .{ 34, 16 },
        .{ 48, 26 },
        .{ 72, 17 },
        .{ 80, 17 },
        .{ 91, 21 },
    });
}

test "an open group call closes a cycle only where every member it could pick comes back" {
    const source =
        \\package probe
        \\
        \\import "core:odin/ast"
        \\import "core:strings"
        \\
        \\copy_tree :: proc{copy_expression, copy_list, copy_node}
        \\hash :: proc{hash_string, hash_text}
        \\label :: proc{label_name, label_node}
        \\measure :: proc{measure_all, measure_one}
        \\
        \\copy_expression :: proc(node: ^ast.Expr) -> ^ast.Node {
        \\    return copy_node(node)
        \\}
        \\
        \\copy_list :: proc(list: []^ast.Expr) -> ^ast.Node {
        \\    for node in list {
        \\        copy_tree(node)
        \\    }
        \\    return nil
        \\}
        \\
        \\copy_node :: proc(node: ^ast.Node) -> ^ast.Node {
        \\    if held, ok := node.derived.(^ast.Binary_Expr); ok {
        \\        copy_tree(held.left)
        \\    }
        \\    return nil
        \\}
        \\
        \\hash_string :: proc(s: string) -> int {
        \\    return hash(strings.clone(s))
        \\}
        \\
        \\hash_text :: proc(b: strings.Builder) -> int {
        \\    return 0
        \\}
        \\
        \\label_name :: proc(name: string) -> int {
        \\    return 0
        \\}
        \\
        \\label_node :: proc(node: ^ast.Ident) -> int {
        \\    return label(node.name)
        \\}
        \\
        \\measure_all :: proc(list: []$T) -> int {
        \\    total := 0
        \\    for held in list do total += measure(held)
        \\    return total
        \\}
        \\
        \\measure_one :: proc(held: $T) -> int {
        \\    return 1
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .odin, source, &.{.{ 22, 1 }});
}

test "a group call picks the member that converts its operand least" {
    const source =
        \\package probe
        \\
        \\Base :: struct {
        \\    at: int,
        \\}
        \\
        \\Derived :: struct {
        \\    using base: Base,
        \\    extra:      int,
        \\}
        \\
        \\Either :: union {
        \\    int,
        \\    string,
        \\}
        \\
        \\Shade :: enum {
        \\    Dark,
        \\    Light,
        \\}
        \\
        \\First :: struct {
        \\    first: int,
        \\}
        \\
        \\Second :: struct {
        \\    second: int,
        \\}
        \\
        \\fill :: proc{fill_lane, fill_scalar}
        \\hold :: proc{hold_pointer, hold_raw}
        \\keep :: proc{keep_either, keep_float}
        \\less :: proc{less_byte, less_wide}
        \\move :: proc{move_base, move_derived}
        \\none :: proc{none_number, none_pointer}
        \\pick :: proc{pick_float, pick_int}
        \\rank :: proc{rank_float, rank_rune}
        \\tone :: proc{tone_int, tone_shade}
        \\
        \\fill_lane :: proc(lane: [4]f32) -> First {
        \\    whole: First = fill(lane)
        \\    single: Second = fill(lane[0])
        \\    scaled: First = fill(lane * 2)
        \\    _, _, _ = whole, single, scaled
        \\    return {}
        \\}
        \\
        \\fill_scalar :: proc(x: f32) -> Second {
        \\    picked: Second = fill(x + 1)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\hold_pointer :: proc(p: ^int) -> First {
        \\    picked: First = hold(p)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\hold_raw :: proc(p: rawptr) -> Second {
        \\    typed: First = hold((^int)(p))
        \\    _ = typed
        \\    return {}
        \\}
        \\
        \\keep_either :: proc(held: Either) -> First {
        \\    whole: First = keep(held)
        \\    _ = whole
        \\    return {}
        \\}
        \\
        \\keep_float :: proc(x: f64) -> Second {
        \\    text: First = keep("text")
        \\    count: First = keep(int(x))
        \\    _, _ = text, count
        \\    return {}
        \\}
        \\
        \\less_byte :: proc(x: u8) -> First {
        \\    picked: Second = less(300)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\less_wide :: proc(x: u16) -> Second {
        \\    picked: Second = less(300)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\move_base :: proc(b: Base) -> First {
        \\    return {}
        \\}
        \\
        \\move_derived :: proc(d: Derived) -> Second {
        \\    base: First = move(d.base)
        \\    whole: Second = move(d)
        \\    _, _ = base, whole
        \\    return {}
        \\}
        \\
        \\none_number :: proc(n: int) -> First {
        \\    picked: Second = none(nil)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\none_pointer :: proc(p: ^int) -> Second {
        \\    picked: Second = none(nil)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\pick_float :: proc(x: f64) -> First {
        \\    whole: Second = pick(1)
        \\    half: First = pick(1.5)
        \\    _, _ = whole, half
        \\    return {}
        \\}
        \\
        \\pick_int :: proc(n: int) -> Second {
        \\    whole: Second = pick(1)
        \\    half: First = pick(1.5)
        \\    _, _ = whole, half
        \\    return {}
        \\}
        \\
        \\rank_float :: proc(x: f64) -> First {
        \\    picked: Second = rank('a')
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\rank_rune :: proc(r: rune) -> Second {
        \\    picked: Second = rank('a')
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\tone_int :: proc(n: int) -> First {
        \\    picked: Second = tone(Shade.Dark)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\tone_shade :: proc(shade: Shade) -> Second {
        \\    picked: First = tone(int(shade))
        \\    _ = picked
        \\    return {}
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .odin, source, &.{
        .{ 41, 20 },
        .{ 49, 22 },
        .{ 55, 21 },
        .{ 67, 20 },
        .{ 86, 22 },
        .{ 97, 21 },
        .{ 109, 22 },
        .{ 116, 19 },
        .{ 122, 21 },
        .{ 135, 22 },
        .{ 140, 1 },
        .{ 146, 1 },
    });
}

test "a group call counts its arguments, names, and defaults" {
    const source =
        \\package probe
        \\
        \\First :: struct {
        \\    first: int,
        \\}
        \\
        \\Second :: struct {
        \\    second: int,
        \\}
        \\
        \\draw :: proc{draw_box, draw_line}
        \\join :: proc{join_all, join_two}
        \\send :: proc{send_text, send_times}
        \\turn :: proc{turn_named, turn_other}
        \\
        \\draw_box :: proc(x, y, width, height: int) -> First {
        \\    line: Second = draw(x, y)
        \\    box: First = draw(x, y, width, height)
        \\    _, _ = line, box
        \\    return {}
        \\}
        \\
        \\draw_line :: proc(x, y: int) -> Second {
        \\    line: Second = draw(x, y)
        \\    box: First = draw(x, y, 1, 1)
        \\    _, _ = line, box
        \\    return {}
        \\}
        \\
        \\join_all :: proc(first: string, rest: ..string) -> First {
        \\    picked: Second = join(first, 2)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\join_two :: proc(first: string, second: int) -> Second {
        \\    many: First = join(first, "b", "c", "d")
        \\    _ = many
        \\    return {}
        \\}
        \\
        \\send_text :: proc(text: string, port := 80) -> First {
        \\    short: First = send(text)
        \\    named: First = send(text, port = 81)
        \\    _, _ = short, named
        \\    return {}
        \\}
        \\
        \\send_times :: proc(text: string, times: int, port: int) -> Second {
        \\    short: First = send(text)
        \\    named: Second = send(text, times = 2, port = 80)
        \\    _, _ = short, named
        \\    return {}
        \\}
        \\
        \\turn_named :: proc(degrees: int) -> First {
        \\    picked: Second = turn(radians = 1)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\turn_other :: proc(radians: f32) -> Second {
        \\    picked: First = turn(degrees = 1)
        \\    _ = picked
        \\    return {}
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .odin, source, &.{
        .{ 18, 18 },
        .{ 24, 20 },
        .{ 30, 1 },
        .{ 36, 1 },
        .{ 43, 20 },
        .{ 51, 21 },
        .{ 56, 1 },
        .{ 62, 1 },
    });
}

test "a group with a member the file does not settle closes no cycle" {
    const source =
        \\package probe
        \\
        \\import "core:strings"
        \\
        \\clean :: proc{clean_bytes, strings.trim_space}
        \\drop :: proc{drop_all, drop_one}
        \\step :: proc{step_float, step_int}
        \\swap :: proc{swap_ints, swap_strings}
        \\
        \\handler := swap_ints_twice
        \\
        \\clean_bytes :: proc(bytes: []u8) -> string {
        \\    return clean(string(bytes))
        \\}
        \\
        \\@(disabled = ODIN_DEBUG)
        \\drop_all :: proc(list: []int) {
        \\    drop(list)
        \\}
        \\
        \\drop_one :: proc(n: int) {}
        \\
        \\when ODIN_DEBUG {
        \\    step_int :: proc(n: int) {
        \\        step(n)
        \\    }
        \\} else {
        \\    step_int :: proc(n: int) {}
        \\}
        \\
        \\step_float :: proc(x: f64) {
        \\    step(1)
        \\}
        \\
        \\swap_ints :: proc(a, b: int) -> int {
        \\    return handler(a, b)
        \\}
        \\
        \\swap_ints_twice :: proc(a, b: int) -> int {
        \\    return swap(a, b)
        \\}
        \\
        \\swap_strings :: proc(a, b: string) -> string {
        \\    return b
        \\}
        \\
        \\set_handler :: proc() {
        \\    handler = swap_ints_twice
        \\}
        \\
    ;

    try testing.expect_quiet(no_recursion, .odin, source);
}

test "a group call tells aliases, distinct types, and named types apart" {
    const source =
        \\package probe
        \\
        \\Count :: int
        \\Meters :: distinct f64
        \\Name :: distinct string
        \\Pair :: [2]f32
        \\Point :: struct {
        \\    using pair: struct {
        \\        x: f32,
        \\        y: f32,
        \\    },
        \\    names:      map[string][]Name,
        \\    span:       Meters,
        \\}
        \\
        \\First :: struct {
        \\    first: int,
        \\}
        \\
        \\Second :: struct {
        \\    second: int,
        \\}
        \\
        \\Handler :: proc(n: int) -> int
        \\
        \\add :: proc{add_count, add_meters}
        \\call :: proc{call_handler, call_number}
        \\read :: proc{read_name, read_text}
        \\size :: proc{size_pair, size_point}
        \\
        \\shared: Meters
        \\table: [dynamic]Name
        \\
        \\add_count :: proc(n: int) -> First {
        \\    held: Count = 3
        \\    picked: First = add(held)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\add_meters :: proc(m: Meters) -> Second {
        \\    length: Second = add(shared)
        \\    more: Second = add(m + 1)
        \\    _, _ = length, more
        \\    return {}
        \\}
        \\
        \\call_handler :: proc(h: Handler) -> First {
        \\    picked: Second = call(h(1))
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\call_number :: proc(n: int) -> Second {
        \\    return {}
        \\}
        \\
        \\read_name :: proc(name: Name) -> First {
        \\    text: Second = read(string(name))
        \\    first: First = read(table[0])
        \\    _, _ = text, first
        \\    return {}
        \\}
        \\
        \\read_text :: proc(text: string) -> Second {
        \\    name: First = read(Name(text))
        \\    _ = name
        \\    return {}
        \\}
        \\
        \\size_pair :: proc(pair: Pair) -> First {
        \\    doubled: First = size(pair * 2)
        \\    swapped: First = size(pair.yx)
        \\    _, _ = doubled, swapped
        \\    return {}
        \\}
        \\
        \\size_point :: proc(point: Point) -> Second {
        \\    pair: First = size(Pair{point.x, point.y})
        \\    _ = pair
        \\    return {}
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .odin, source, &.{
        .{ 36, 21 },
        .{ 42, 22 },
        .{ 60, 20 },
        .{ 65, 1 },
        .{ 72, 22 },
    });
}

test "TIGER-1647 a group call tells tagged literals, matrices, and unnamed types apart" {
    const source =
        \\package probe
        \\
        \\Kind :: enum {
        \\    A,
        \\    B,
        \\}
        \\
        \\Point :: struct {
        \\    x: int,
        \\    y: int,
        \\}
        \\
        \\First :: struct {
        \\    first: int,
        \\}
        \\
        \\Second :: struct {
        \\    second: int,
        \\}
        \\
        \\Grid :: distinct matrix[2, 2]f32
        \\
        \\grid :: proc{grid_matrix, grid_number}
        \\kinds :: proc{kinds_number, kinds_table}
        \\lane :: proc{lane_plain, lane_simd}
        \\layout :: proc{layout_plain, layout_soa}
        \\named :: proc{named_point, named_unnamed}
        \\rows :: proc{rows_plain, rows_soa}
        \\square :: proc{square_grid, square_number}
        \\turn :: proc{turn_number, turn_point}
        \\
        \\half :: proc(n: int) -> int {
        \\    return n / 2
        \\}
        \\
        \\grid_matrix :: proc(cells: matrix[2, 2]f32) -> First {
        \\    cell: Second = grid(cells[0, 1])
        \\    whole: First = grid(matrix[2, 2]f32{1, 2, 3, 4})
        \\    _, _ = cell, whole
        \\    return {}
        \\}
        \\
        \\grid_number :: proc(n: f32) -> Second {
        \\    return {}
        \\}
        \\
        \\kinds_number :: proc(n: int) -> Second {
        \\    return {}
        \\}
        \\
        \\kinds_table :: proc(table: [Kind]int) -> First {
        \\    entry: Second = kinds(table[.A])
        \\    part: First = kinds(#partial [Kind]int{.A = 1})
        \\    _, _ = entry, part
        \\    return {}
        \\}
        \\
        \\lane_plain :: proc(lanes: [4]f32) -> First {
        \\    held: #simd[4]f32
        \\    picked: Second = lane(held)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\lane_simd :: proc(lanes: #simd[4]f32) -> Second {
        \\    return {}
        \\}
        \\
        \\layout_plain :: proc(points: [4]Point) -> First {
        \\    held: #soa[4]Point
        \\    picked: Second = layout(held)
        \\    literal: Second = layout(#soa[4]Point{})
        \\    _, _ = picked, literal
        \\    return {}
        \\}
        \\
        \\layout_soa :: proc(points: #soa[4]Point) -> Second {
        \\    return {}
        \\}
        \\
        \\named_point :: proc(held: Point) -> First {
        \\    picked: First = named(Point{1, 2})
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\named_unnamed :: proc(held: struct {x: int, y: int}) -> Second {
        \\    picked: Second = named(struct {x: int, y: int}{1, 2})
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\rows_plain :: proc(points: []Point) -> First {
        \\    held: #soa[]Point
        \\    picked: Second = rows(held)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\rows_soa :: proc(points: #soa[]Point) -> Second {
        \\    return {}
        \\}
        \\
        \\square_grid :: proc(held: Grid) -> First {
        \\    picked: First = square(matrix[2, 2]f32{1, 2, 3, 4})
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\square_number :: proc(held: string) -> Second {
        \\    return {}
        \\}
        \\
        \\turn_number :: proc(n: int) -> First {
        \\    picked: First = turn(#force_inline half(n))
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\turn_point :: proc(held: Point) -> Second {
        \\    return {}
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .odin, source, &.{
        .{ 38, 20 },
        .{ 53, 19 },
        .{ 82, 21 },
        .{ 88, 22 },
        .{ 105, 21 },
        .{ 115, 21 },
    });
}

test "TIGER-1647 a group call reads the fields and elements behind a layout tag" {
    const source =
        \\package probe
        \\
        \\First :: struct {
        \\    first: int,
        \\}
        \\
        \\Point :: struct {
        \\    x: int,
        \\    y: int,
        \\}
        \\
        \\Second :: struct {
        \\    second: int,
        \\}
        \\
        \\basic :: proc{basic_kind, basic_raw}
        \\handle :: proc{handle_number, handle_point}
        \\lane :: proc{lane_number, lane_row}
        \\literal :: proc{literal_lanes, literal_row}
        \\part :: proc{part_point, part_row}
        \\pointer :: proc{pointer_number, pointer_plain, pointer_point}
        \\row :: proc{row_number, row_point}
        \\shape :: proc{shape_grid, shape_record}
        \\small :: proc{small_byte, small_text}
        \\
        \\basic_kind :: proc(kind: typeid) -> First {
        \\    held: rawptr
        \\    picked: First = basic(kind)
        \\    other: Second = basic(held)
        \\    _, _ = picked, other
        \\    return {}
        \\}
        \\
        \\basic_raw :: proc(held: rawptr) -> Second {
        \\    return {}
        \\}
        \\
        \\handle_number :: proc(n: int) -> First {
        \\    return {}
        \\}
        \\
        \\handle_point :: proc(held: #soa^#soa[]Point) -> Second {
        \\    picked: Second = handle(held)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\lane_number :: proc(n: f32) -> First {
        \\    lanes: #simd[4]f32
        \\    picked: Second = lane(lanes)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\lane_row :: proc(lanes: #simd[4]f32) -> Second {
        \\    return {}
        \\}
        \\
        \\literal_lanes :: proc(lanes: #simd[4]f32) -> First {
        \\    return {}
        \\}
        \\
        \\literal_row :: proc(row: [4]f32) -> Second {
        \\    picked: First = literal(#simd[4]f32{1, 2, 3, 4})
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\part_point :: proc(held: Point) -> First {
        \\    points: #soa[4]Point
        \\    picked: Second = part(points.x)
        \\    whole: First = part(points[1])
        \\    _, _ = picked, whole
        \\    return {}
        \\}
        \\
        \\part_row :: proc(held: [4]int) -> Second {
        \\    return {}
        \\}
        \\
        \\pointer_number :: proc(n: int) -> First {
        \\    points: #soa[]Point
        \\    picked: Second = pointer(points.x)
        \\    one: First = pointer(points.x[1])
        \\    _, _ = picked, one
        \\    return {}
        \\}
        \\
        \\pointer_plain :: proc(held: [^]int) -> Second {
        \\    return {}
        \\}
        \\
        \\pointer_point :: proc(held: Point) -> Second {
        \\    return {}
        \\}
        \\
        \\row_number :: proc(n: int) -> First {
        \\    points: #soa[dynamic]Point
        \\    picked: First = row(points.y[0])
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\row_point :: proc(held: Point) -> Second {
        \\    points: #soa[dynamic]Point
        \\    picked: Second = row(points[0])
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\shape_grid :: proc(grid: matrix[2, 2]f32) -> First {
        \\    return {}
        \\}
        \\
        \\shape_record :: proc(held: struct { x: int }) -> Second {
        \\    picked: Second = shape(held)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\small_byte :: proc(held: byte) -> First {
        \\    picked: First = small(u8(held))
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\small_text :: proc(held: string) -> Second {
        \\    return {}
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .odin, source, &.{
        .{ 28, 21 },
        .{ 43, 22 },
        .{ 72, 20 },
        .{ 84, 18 },
        .{ 99, 21 },
        .{ 106, 22 },
        .{ 116, 22 },
        .{ 122, 21 },
    });
}

test "TIGER-1647 a group call reads each argument behind a tag and compares repeated types" {
    const source =
        \\package probe
        \\
        \\Cells :: matrix[2, 2]f32
        \\
        \\First :: struct {
        \\    first: int,
        \\}
        \\
        \\Grid :: distinct matrix[2, 2]f32
        \\
        \\Point :: struct {
        \\    x: int,
        \\    y: int,
        \\}
        \\
        \\Second :: struct {
        \\    second: int,
        \\}
        \\
        \\mixed :: proc{mixed_number, mixed_text}
        \\own :: proc{own_any, own_unnamed}
        \\placed :: proc{placed_number, placed_text}
        \\spread :: proc{spread_grid, spread_rows}
        \\
        \\half :: proc(n: int) -> int {
        \\    return n / 2
        \\}
        \\
        \\mixed_number :: proc(n: int, m: int) -> Second {
        \\    return {}
        \\}
        \\
        \\mixed_text :: proc(n: int, text: string) -> First {
        \\    picked: First = mixed(#force_inline half(n), text)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\own_any :: proc(held: any) -> Second {
        \\    return {}
        \\}
        \\
        \\own_unnamed :: proc(held: struct {x: int, y: int}) -> First {
        \\    picked: First = own(held)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\placed_number :: proc(line: i32, n: int) -> First {
        \\    picked: First = placed(#line, n)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\placed_text :: proc(line: i32, text: string) -> Second {
        \\    return {}
        \\}
        \\
        \\spread_grid :: proc(held: Grid) -> Second {
        \\    return {}
        \\}
        \\
        \\spread_rows :: proc(held: [2]Cells) -> First {
        \\    cells: Cells
        \\    picked: Second = spread(cells)
        \\    _ = picked
        \\    return {}
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .odin, source, &.{
        .{ 34, 21 },
        .{ 44, 21 },
        .{ 50, 21 },
    });
}

test "a group call reads the base type that a specialized parameter states" {
    const source =
        \\package probe
        \\
        \\import "core:odin/ast"
        \\
        \\Box :: struct($T: typeid) {
        \\    items: []T,
        \\    value: T,
        \\}
        \\
        \\First :: struct {
        \\    first: int,
        \\}
        \\
        \\Second :: struct {
        \\    second: int,
        \\}
        \\
        \\Third :: struct {
        \\    third: int,
        \\}
        \\
        \\clone :: proc{clone_declaration, clone_dynamic, clone_list, clone_node}
        \\drain :: proc{drain_box, drain_number, drain_queue}
        \\sum :: proc{sum_list, sum_number, sum_table}
        \\visit :: proc{visit_list, visit_number}
        \\
        \\clone_declaration :: proc(node: ^ast.Decl) -> ^ast.Decl {
        \\    return cast(^ast.Decl)clone_node(node)
        \\}
        \\
        \\clone_dynamic :: proc(list: $A/[dynamic]^$T) -> A {
        \\    copied := make(A, len(list))
        \\    for node, index in list {
        \\        copied[index] = (^T)(clone(node))
        \\    }
        \\    return copied
        \\}
        \\
        \\clone_list :: proc(list: $A/[]^$T) -> A {
        \\    copied := make(A, len(list))
        \\    for node, index in list {
        \\        copied[index] = (^T)(clone(node))
        \\    }
        \\    return copied
        \\}
        \\
        \\clone_node :: proc(node: ^ast.Node) -> ^ast.Node {
        \\    #partial switch held in node.derived {
        \\    case ^ast.Binary_Expr:
        \\        clone(held.left)
        \\    case ^ast.Comp_Lit:
        \\        clone_list(held.elems)
        \\    }
        \\    return node
        \\}
        \\
        \\drain_box :: proc(box: $B/Box($T)) -> First {
        \\    picked: Second = drain(len(box.items))
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\drain_number :: proc(n: int) -> Second {
        \\    return {}
        \\}
        \\
        \\drain_queue :: proc(queue: ^$Q/[dynamic]$T) -> Third {
        \\    picked: Second = drain(cap(queue))
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\sum_list :: proc(list: $L/[]int) -> First {
        \\    picked: Second = sum(list[0])
        \\    again: First = sum(list[1:])
        \\    _, _ = picked, again
        \\    return {}
        \\}
        \\
        \\sum_number :: proc(n: int) -> Second {
        \\    return {}
        \\}
        \\
        \\sum_table :: proc(table: $M/map[string]$V) -> Third {
        \\    for _, value in table {
        \\        _ = value
        \\    }
        \\    return {}
        \\}
        \\
        \\visit_list :: proc(list: $L/[]$E) -> int {
        \\    total := 0
        \\    for held in list {
        \\        total += visit(held)
        \\    }
        \\    return total
        \\}
        \\
        \\visit_number :: proc(n: int) -> int {
        \\    return n
        \\}
        \\
        \\main :: proc() {
        \\    box: Box(int)
        \\    decls: [dynamic]^ast.Decl
        \\    exprs: []^ast.Expr
        \\    numbers: []int
        \\    queue: [dynamic]f32
        \\    table: map[string]int
        \\    clone(decls)
        \\    clone(exprs)
        \\    drain(box)
        \\    drain(&queue)
        \\    sum(numbers)
        \\    sum(table)
        \\    visit(numbers)
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .odin, source, &.{
        .{ 39, 1 },
        .{ 47, 1 },
        .{ 75, 20 },
    });
}

test "a group call follows ranges and built-in calls and leaves names under a using open" {
    const source =
        \\#+feature using-stmt
        \\package probe
        \\
        \\First :: struct {
        \\    first: int,
        \\}
        \\
        \\Meters :: distinct int
        \\
        \\Point :: struct {
        \\    x: int,
        \\}
        \\
        \\Second :: struct {
        \\    second: int,
        \\}
        \\
        \\Wave :: distinct complex64
        \\
        \\draw :: proc{draw_number, draw_text}
        \\measure :: proc{measure_meters, measure_number}
        \\pick :: proc{pick_long, pick_number}
        \\show :: proc{show_number, show_text}
        \\size :: proc{size_complex, size_float, size_wave}
        \\trim :: proc{trim_long, trim_number}
        \\
        \\x: string
        \\
        \\draw_number :: proc(n: int, point: ^Point) -> First {
        \\    return {}
        \\}
        \\
        \\draw_text :: proc(s: string, using point: ^Point) -> Second {
        \\    picked: First = draw(x, point)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\measure_meters :: proc(m: Meters) -> First {
        \\    for step in Meters(0) ..< m {
        \\        picked: First = measure(step)
        \\        _ = picked
        \\    }
        \\    return {}
        \\}
        \\
        \\measure_number :: proc(n: int) -> Second {
        \\    for step in Meters(0) ..< Meters(n) {
        \\        picked: First = measure(step)
        \\        _ = picked
        \\    }
        \\    return {}
        \\}
        \\
        \\pick_long :: proc(n: i64) -> First {
        \\    return {}
        \\}
        \\
        \\pick_number :: proc(n: int) -> Second {
        \\    held: i64
        \\    picked: First = pick(max(1, 2, held))
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\show_number :: proc(n: int) -> First {
        \\    return {}
        \\}
        \\
        \\show_text :: proc(s: string) -> Second {
        \\    point: Point
        \\    using point
        \\    picked: First = show(x)
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\size_complex :: proc(c: complex64) -> First {
        \\    picked: Second = size(abs(c))
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\size_float :: proc(f: f32) -> Second {
        \\    return {}
        \\}
        \\
        \\size_wave :: proc(w: Wave) -> Meters {
        \\    picked: Second = size(abs(w))
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\trim_long :: proc(n: i64) -> First {
        \\    picked: Second = trim(min(int(n), 2))
        \\    _ = picked
        \\    return {}
        \\}
        \\
        \\trim_number :: proc(n: int) -> Second {
        \\    picked: Second = trim(max(1, n))
        \\    _ = picked
        \\    return {}
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .odin, source, &.{ .{ 41, 25 }, .{ 101, 22 } });
}

test "a group call whose operand or parameter nests deeper than the bound stays open" {
    const gpa = std.testing.allocator;

    for ([_]Depths{
        .{ .operand = 1, .parameter = 1 },
        .{ .operand = 31, .parameter = 11 },
        .{ .operand = 1, .parameter = 12 },
        .{ .operand = 32, .parameter = 1 },
        .{ .operand = 1, .parameter = 200 },
        .{ .operand = 200, .parameter = 1 },
    }) |depths| {
        const source = try deep_group(gpa, depths);
        defer gpa.free(source);

        const is_open = depths.operand > 31 or depths.parameter > 11;

        if (is_open) {
            try testing.expect_anchors(no_recursion, .odin, source, &.{.{ 15, 2 }});
        } else {
            try testing.expect_anchors(no_recursion, .odin, source, &.{
                .{ 7, 2 },
                .{ 11, 2 },
                .{ 15, 2 },
            });
        }
    }
}

test "an alias whose address is taken may hold another procedure" {
    const source =
        \\package probe
        \\
        \\change :: proc(held: ^proc(n: int)) {
        \\    held^ = other
        \\}
        \\
        \\other :: proc(n: int) {}
        \\
        \\plain :: proc(n: int) {
        \\    again := plain
        \\    again(n - 1)
        \\}
        \\
        \\taken :: proc(n: int) {
        \\    again := taken
        \\    change(&again)
        \\    again(n - 1)
        \\}
        \\
        \\wrapped :: proc(n: int) {
        \\    again := wrapped
        \\    pointer := &(again)
        \\    pointer^ = other
        \\    again(n - 1)
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .odin, source, &.{.{ 11, 5 }});
}

test "a group call picks the member that odin check picks, first set" {
    const source =
        \\package probe
        \\
        \\Point :: struct { x: int, y: f32, label: string }
        \\Outer :: struct { using point: Point, extra: i32 }
        \\Color :: enum { Red, Green }
        \\Number :: union { int, f32 }
        \\Either :: union { ^Point, string }
        \\Sole :: union { int }
        \\Name :: distinct string
        \\Count :: int
        \\Handler :: proc(x: int) -> int
        \\Table :: map[string]int
        \\Triple :: [3]f32
        \\Box :: struct($T: typeid) { value: T, items: []T }
        \\Deep :: struct { using next: ^Point, depth: int }
        \\Ints :: distinct []int
        \\Link :: distinct ^Point
        \\Ranges :: union { [3]int, Triple, f32 }
        \\Inner :: struct { using deep: ^Deep, tail: Name }
        \\Queue :: distinct [dynamic]int
        \\Sub :: struct { #subtype point: Point, extra: u8 }
        \\LIMIT :: 5
        \\RATIO :: 0.5
        \\LETTER :: 'a'
        \\v_point: Point
        \\v_number: Number
        \\v_count: Count
        \\v_triple: Triple
        \\p_int: ^int
        \\v_queue: Queue
        \\v_sub: Sub
        \\p_deep: ^Deep
        \\a_color: [Color]int
        \\
        \\g1 :: proc{m1_0, m1_1, m1_2, m1_3}
        \\m1_0 :: proc(a: matrix[2,2]f32, b: u8, c: Sub) { g1(v_point.y, max('a', 1), v_sub) }
        \\m1_1 :: proc(a: b32, #any_int b: i32, c: $Tc/^$Kc) { g1(v_point.y, max('a', 1), v_sub) }
        \\m1_2 :: proc(a: cstring16, b: Sole, c: Sub) { g1(v_point.y, max('a', 1), v_sub) }
        \\m1_3 :: proc(#any_int a: int, b: i32be, c: [2]int) { g1(v_point.y, max('a', 1), v_sub) }
        \\
        \\g2 :: proc{m2_0, m2_1, m2_2, m2_3}
        \\m2_0 :: proc(a: Handler, b: [4]u8, c: [Color]int) {
        \\    g2(p_int, LIMIT + RATIO, c = a_color)
        \\}
        \\m2_1 :: proc(a: int, b: bool) { g2(p_int, LIMIT + RATIO, c = a_color) }
        \\m2_2 :: proc(a: ^int, b: []int, c: ^[3]int) { g2(p_int, LIMIT + RATIO, c = a_color) }
        \\m2_3 :: proc(a: [^]int, b: Number, c: [Color]int, rest: ..any) {
        \\    g2(p_int, LIMIT + RATIO, c = a_color)
        \\}
        \\
        \\g3 :: proc{m3_0, m3_1, m3_2, m3_3}
        \\m3_0 :: proc(a: Ints, b: complex64, c: quaternion128) { g3(LIMIT, LIMIT, c = 'a') }
        \\m3_1 :: proc(a := true, b: i16, c: $Tc/map[$Kc]$Vc) { g3(LIMIT, LIMIT, c = 'a') }
        \\m3_2 :: proc(a: [4]f32, #any_int b: i32, c: int) { g3(LIMIT, LIMIT, c = 'a') }
        \\m3_3 :: proc(a: Link, b: byte, c: uintptr) { g3(LIMIT, LIMIT, c = 'a') }
        \\
        \\g4 :: proc{m4_0, m4_1, m4_2, m4_3}
        \\m4_0 :: proc(a: Ranges, b: ^Ints, rest: ..any) { g4(v_count, nil) }
        \\m4_1 :: proc(a: $Ta/Box(int), b: $Tb/[]int) { g4(v_count, nil) }
        \\m4_2 :: proc(a: i128, b: Ranges, c: ^Inner) { g4(v_count, nil) }
        \\m4_3 :: proc(a: Count, b: Either, rest: ..Point) { g4(v_count, nil) }
        \\
        \\g5 :: proc{m5_0, m5_1, m5_2}
        \\m5_0 :: proc(a: string, b: bool, c: Table) { g5(v_queue[0], size_of(int), LETTER) }
        \\m5_1 :: proc(a: Ints, b: bool, c: [3]int) { g5(v_queue[0], size_of(int), LETTER) }
        \\m5_2 :: proc(a: [4]int, b: complex128, c: [2]f32, rest: ..string) {
        \\    g5(v_queue[0], size_of(int), LETTER)
        \\}
        \\
        \\g6 :: proc{m6_0, m6_1, m6_2}
        \\m6_0 :: proc(#any_int a: uint, b: Triple, c: [2][2]int) {
        \\    g6(v_number.(int), v_triple, -LIMIT)
        \\}
        \\m6_1 :: proc(#any_int a: int, b: []$Tb) { g6(v_number.(int), v_triple, -LIMIT) }
        \\m6_2 :: proc(a: f32 = {}, b: $Tb/Box($Kb)) { g6(v_number.(int), v_triple, -LIMIT) }
        \\
        \\g7 :: proc{m7_0, m7_1, m7_2}
        \\m7_0 :: proc(a: ^Deep, b: i64) { g7(p_deep, max(1, 2)) }
        \\m7_1 :: proc(a: ^Deep, b: []Point) { g7(p_deep, max(1, 2)) }
        \\m7_2 :: proc(a: ^Outer, b: $Tb/[]$Kb) { g7(p_deep, max(1, 2)) }
        \\
    ;

    try testing.expect_anchors(no_recursion, .odin, source, &.{
        .{ 36, 50 },
        .{ 48, 5 },
        .{ 54, 52 },
        .{ 61, 52 },
        .{ 67, 5 },
        .{ 72, 5 },
        .{ 78, 34 },
    });
}

test "a group call picks the member that odin check picks, second set" {
    const source =
        \\package probe
        \\
        \\Point :: struct { x: int, y: f32, label: string }
        \\Outer :: struct { using point: Point, extra: i32 }
        \\Color :: enum { Red, Green }
        \\Colors :: bit_set[Color]
        \\Either :: union { ^Point, string }
        \\Meters :: distinct int
        \\Name :: distinct string
        \\Triple :: [3]f32
        \\Deep :: struct { using next: ^Point, depth: int }
        \\Link :: distinct ^Point
        \\Link_Deep :: distinct ^Deep
        \\Texts :: union { Name, ^Name, []string }
        \\Ranges :: union { [3]int, Triple, f32 }
        \\Inner :: struct { using deep: ^Deep, tail: Name }
        \\Queue :: distinct [dynamic]int
        \\Sub :: struct { #subtype point: Point, extra: u8 }
        \\LIMIT :: 5
        \\RATIO :: 0.5
        \\v_any: any
        \\v_point: Point
        \\v_outer: Outer
        \\v_either: Either
        \\v_name: Name
        \\v_triple: Triple
        \\d_int: [dynamic]int
        \\a_int: [3]int
        \\v_deep: Deep
        \\v_sub: Sub
        \\v_link_deep: Link_Deep
        \\
        \\g1 :: proc{m1_0, m1_1, m1_2, m1_3}
        \\m1_0 :: proc(a: ^[3]int, b: Deep, c: #soa[4]Point) {
        \\    g1(Color.Red, v_deep, v_triple + v_triple)
        \\}
        \\m1_1 :: proc(#any_int a: u8, b: Deep, c: $Tc/[$Nc]$Kc) {
        \\    g1(Color.Red, v_deep, v_triple + v_triple)
        \\}
        \\m1_2 :: proc(a: bool = {}, b: bool, c: i32) {
        \\    g1(Color.Red, v_deep, v_triple + v_triple)
        \\}
        \\m1_3 :: proc(a: Colors, b: [dynamic]string, c: bool = {}) {
        \\    g1(Color.Red, v_deep, v_triple + v_triple)
        \\}
        \\
        \\g2 :: proc{m2_0, m2_1}
        \\m2_0 :: proc(a: #simd[4]f32, b: f64, c: Name) { g2(RATIO * 2, len(a_int), v_name) }
        \\m2_1 :: proc(a: Link, b: $Tb/[dynamic]int) { g2(RATIO * 2, len(a_int), v_name) }
        \\
        \\g3 :: proc{m3_0, m3_1, m3_2}
        \\m3_0 :: proc(a: complex128, b: Outer, c: b8) { g3(cap(d_int), v_outer) }
        \\m3_1 :: proc(a: [LIMIT]int, b: Outer, rest: ..string) { g3(cap(d_int), v_outer) }
        \\m3_2 :: proc(a: ^[dynamic]int, b: map[string]int) { g3(cap(d_int), v_outer) }
        \\
        \\g4 :: proc{m4_0, m4_1, m4_2, m4_3}
        \\m4_0 :: proc(a: Point, b: Link) { g4(v_point, &v_sub) }
        \\m4_1 :: proc(#any_int a: int, b: Inner) { g4(v_point, &v_sub) }
        \\m4_2 :: proc(a: bool = {}, b: Meters, rest: ..f32) { g4(v_point, &v_sub) }
        \\m4_3 :: proc(a: Point, b: [^]Point) { g4(v_point, &v_sub) }
        \\
        \\g5 :: proc{m5_0, m5_1, m5_2}
        \\m5_0 :: proc(a: ^[3]int, b: [2]string) { g5(1, v_any.(string)) }
        \\m5_1 :: proc(a: cstring, b: ^Color) { g5(1, v_any.(string)) }
        \\m5_2 :: proc(a: Ranges, b: any) { g5(1, v_any.(string)) }
        \\
        \\g6 :: proc{m6_0, m6_1, m6_2}
        \\m6_0 :: proc(a: Ranges, b: [$Nb]$Tb, c: Link) { g6(v_link_deep, b = 1 + 2, c = 'a') }
        \\m6_1 :: proc(a: Link_Deep, b: [3]f32, c: i16) { g6(v_link_deep, b = 1 + 2, c = 'a') }
        \\m6_2 :: proc(a: string, b: f64be, c: string = {}) {
        \\    g6(v_link_deep, b = 1 + 2, c = 'a')
        \\}
        \\
        \\g7 :: proc{m7_0, m7_1, m7_2, m7_3}
        \\m7_0 :: proc(a: u64le, b: Either) { g7(1 << 3, v_either) }
        \\m7_1 :: proc(a: [dynamic]string, b: Either) { g7(1 << 3, v_either) }
        \\m7_2 :: proc(a: ^Queue, b: rune, rest: ..Point) { g7(1 << 3, v_either) }
        \\m7_3 :: proc(a: Texts, b: i32) { g7(1 << 3, v_either) }
        \\
    ;

    try testing.expect_anchors(no_recursion, .odin, source, &.{
        .{ 38, 5 },
        .{ 48, 49 },
        .{ 53, 57 },
        .{ 57, 35 },
        .{ 65, 35 },
        .{ 69, 49 },
        .{ 75, 37 },
    });
}

test "a group call picks the member that odin check picks, third set" {
    const source =
        \\package probe
        \\
        \\Point :: struct { x: int, y: f32, label: string }
        \\Outer :: struct { using point: Point, extra: i32 }
        \\Shape :: struct { corners: [4]f32, next: ^Shape, points: []Point }
        \\Meters :: distinct int
        \\Count :: int
        \\Grid :: [2][3]f32
        \\Triple :: [3]f32
        \\Box :: struct($T: typeid) { value: T, items: []T }
        \\Ranges :: union { [3]int, Triple, f32 }
        \\Queue :: distinct [dynamic]int
        \\RATIO :: 0.5
        \\LABEL :: "label"
        \\v_int: int
        \\v_i32: i32
        \\v_rawptr: rawptr
        \\v_outer: Outer
        \\p_point: ^Point
        \\p_shape: ^Shape
        \\m_point: [^]Point
        \\s_byte: []u8
        \\a_int: [3]int
        \\v_texts: Box(string)
        \\v_queue: Queue
        \\
        \\g1 :: proc{m1_0, m1_1}
        \\m1_0 :: proc(#any_int a: int, b := 1, c: ^Point) { g1(v_queue, a_int[0], p_point) }
        \\m1_1 :: proc(a: Queue, b: int = {}, c: ^Point) { g1(v_queue, a_int[0], p_point) }
        \\
        \\g2 :: proc{m2_0, m2_1, m2_2}
        \\m2_0 :: proc(a: [dynamic]string, b: Outer, c: ^Shape) { g2('a', LABEL, p_shape) }
        \\m2_1 :: proc(a: [4]f32, b: string, c: ^$Tc) { g2('a', LABEL, p_shape) }
        \\m2_2 :: proc(a: f32 = {}, b: [dynamic]string, c: ^Shape, #any_int d: u8) {
        \\    g2('a', LABEL, p_shape)
        \\}
        \\
        \\g3 :: proc{m3_0, m3_1, m3_2}
        \\m3_0 :: proc(a: Count, b: u32) { g3(v_outer.x, 300) }
        \\m3_1 :: proc(#any_int a: uint) { g3(v_outer.x, 300) }
        \\m3_2 :: proc(a: Grid, b: []$Tb/^$Kb) { g3(v_outer.x, 300) }
        \\
        \\g4 :: proc{m4_0, m4_1, m4_2}
        \\m4_0 :: proc(a: map[int]Point, b: Ranges, c: rawptr) { g4(1.5, RATIO * 2, 1 + v_i32) }
        \\m4_1 :: proc(a: complex64, #any_int b: i32, #any_int c: uint) {
        \\    g4(1.5, RATIO * 2, 1 + v_i32)
        \\}
        \\m4_2 :: proc(a: [2][2]int, #any_int b: i32, c: Box(int)) {
        \\    g4(1.5, RATIO * 2, 1 + v_i32)
        \\}
        \\
        \\g5 :: proc{m5_0, m5_1, m5_2, m5_3}
        \\m5_0 :: proc(a: i8, b: Box(string)) { g5(v_int / 2, v_texts) }
        \\m5_1 :: proc(a: f32 = {}, b: Box(string)) { g5(v_int / 2, v_texts) }
        \\m5_2 :: proc(a: [3]int, b: Box(string)) { g5(v_int / 2, v_texts) }
        \\m5_3 :: proc(a: Meters, b: Box(string), c: ^Box(int)) { g5(v_int / 2, v_texts) }
        \\
        \\g6 :: proc{m6_0, m6_1}
        \\m6_0 :: proc(a: []u8, b: [^]Point) { g6(s_byte, m_point) }
        \\m6_1 :: proc(a: []u8, b: u64, rest: ..f32) { g6(s_byte, m_point) }
        \\
        \\g7 :: proc{m7_0, m7_1}
        \\m7_0 :: proc(a: u16, b: [dynamic]int) { g7(a = (^int)(v_rawptr), b = 1 + v_i32) }
        \\m7_1 :: proc(a: [^]int, b: i32) { g7(a = (^int)(v_rawptr), b = 1 + v_i32) }
        \\
    ;

    try testing.expect_anchors(no_recursion, .odin, source, &.{
        .{ 29, 50 },
        .{ 33, 47 },
        .{ 39, 34 },
        .{ 46, 5 },
        .{ 55, 43 },
        .{ 59, 38 },
        .{ 64, 35 },
    });
}

test "a group call picks the member that odin check picks, fourth set" {
    const source =
        \\package probe
        \\
        \\Point :: struct { x: int, y: f32, label: string }
        \\Shape :: struct { corners: [4]f32, next: ^Shape, points: []Point }
        \\Color :: enum { Red, Green }
        \\Meters :: distinct int
        \\Table :: map[string]int
        \\Triple :: [3]f32
        \\Box :: struct($T: typeid) { value: T, items: []T }
        \\Deep :: struct { using next: ^Point, depth: int }
        \\Ranges :: union { [3]int, Triple, f32 }
        \\Sub :: struct { #subtype point: Point, extra: u8 }
        \\LETTER :: 'a'
        \\v_int: int
        \\v_shape: Shape
        \\v_meters: Meters
        \\v_box: Box(int)
        \\v_deep: Deep
        \\v_sub: Sub
        \\a_color: [Color]int
        \\
        \\g1 :: proc{m1_0, m1_1}
        \\m1_0 :: proc(a: Deep, b: map[string]int) { g1(v_deep, b = [3]int{1, 2, 3}) }
        \\m1_1 :: proc(a: Deep, b: [$Nb]int) { g1(v_deep, b = [3]int{1, 2, 3}) }
        \\
        \\g2 :: proc{m2_0, m2_1}
        \\m2_0 :: proc(a: u128, b: []Point) { g2(a = LETTER, b = v_shape) }
        \\m2_1 :: proc(a: Ranges, b: Shape) { g2(a = LETTER, b = v_shape) }
        \\
        \\g3 :: proc{m3_0, m3_1, m3_2}
        \\m3_0 :: proc(a: int, b: [2]f64) { g3(v_int) }
        \\m3_1 :: proc(rest: ..int) { g3(v_int) }
        \\m3_2 :: proc(a: Box($Ta)) { g3(v_int) }
        \\
        \\g4 :: proc{m4_0, m4_1, m4_2}
        \\m4_0 :: proc(#any_int a: int, #any_int b: i32) {
        \\    g4(a = a_color[.Red], b = min(v_int, 3))
        \\}
        \\m4_1 :: proc(#any_int a: i32, b: i16) { g4(a = a_color[.Red], b = min(v_int, 3)) }
        \\m4_2 :: proc(a: ^$Ta/[]$Ka, #any_int b: uint, c: rune) {
        \\    g4(a = a_color[.Red], b = min(v_int, 3))
        \\}
        \\
        \\g5 :: proc{m5_0, m5_1, m5_2}
        \\m5_0 :: proc(a: Box(int), b: map[$Kb]$Vb) { g5(v_box, v_sub.point) }
        \\m5_1 :: proc(a: Box(int), b: $Tb/Point) { g5(v_box, v_sub.point) }
        \\m5_2 :: proc(a: matrix[2,2]f32, b: f64) { g5(v_box, v_sub.point) }
        \\
        \\g6 :: proc{m6_0, m6_1, m6_2}
        \\m6_0 :: proc(#any_int a: u8, b: uint) { g6(v_meters + 1, 5000000000) }
        \\m6_1 :: proc(a: ^Sub, b: Color) { g6(v_meters + 1, 5000000000) }
        \\m6_2 :: proc(a: Table) { g6(v_meters + 1, 5000000000) }
        \\
        \\g7 :: proc{m7_0, m7_1, m7_2}
        \\m7_0 :: proc(a: ^[]int) { g7(v_deep.x) }
        \\m7_1 :: proc(a: $Ta) { g7(v_deep.x) }
        \\m7_2 :: proc(a: $Ta/[]^$Ka) { g7(v_deep.x) }
        \\
    ;

    try testing.expect_anchors(no_recursion, .odin, source, &.{
        .{ 24, 38 },
        .{ 28, 37 },
        .{ 32, 29 },
        .{ 37, 5 },
        .{ 46, 43 },
        .{ 50, 41 },
        .{ 56, 24 },
    });
}

test "a group call picks the member that odin check picks, fifth set" {
    const source =
        \\package probe
        \\
        \\Point :: struct { x: int, y: f32, label: string }
        \\Color :: enum { Red, Green }
        \\Colors :: bit_set[Color]
        \\Number :: union { int, f32 }
        \\Sole :: union { int }
        \\Name :: distinct string
        \\Table :: map[string]int
        \\Grid :: [2][3]f32
        \\Box :: struct($T: typeid) { value: T, items: []T }
        \\Ints :: distinct []int
        \\Queue :: distinct [dynamic]int
        \\LIMIT :: 5
        \\v_int: int
        \\v_f32: f32
        \\v_bool: bool
        \\v_number: Number
        \\v_name: Name
        \\s_int: []int
        \\s_point: []Point
        \\a_int: [3]int
        \\t_point: map[int]Point
        \\v_quat: quaternion128
        \\v_mat: matrix[2, 2]f32
        \\v_ints: Ints
        \\v_queue: Queue
        \\a_sparse: #sparse[Color]int
        \\
        \\g1 :: proc{m1_0, m1_1, m1_2, m1_3}
        \\m1_0 :: proc(a: f16, b: ^$Tb/[dynamic]$Kb) { g1(a = &v_ints, b = t_point) }
        \\m1_1 :: proc(a: any, b: map[int]Point) { g1(a = &v_ints, b = t_point) }
        \\m1_2 :: proc(a: string, b: f16) { g1(a = &v_ints, b = t_point) }
        \\m1_3 :: proc(a: quaternion128, b: map[int]Point) { g1(a = &v_ints, b = t_point) }
        \\
        \\g2 :: proc{m2_0, m2_1, m2_2, m2_3}
        \\m2_0 :: proc(a: #sparse[Color]int, b: ^Box($Tb), c: [4]int) { g2(a_sparse, s_point) }
        \\m2_1 :: proc(#any_int a: int, b := true) { g2(a_sparse, s_point) }
        \\m2_2 :: proc(a: string = {}, b: Table, c: Colors) { g2(a_sparse, s_point) }
        \\m2_3 :: proc(a: #sparse[Color]int, b: []Point) { g2(a_sparse, s_point) }
        \\
        \\g3 :: proc{m3_0, m3_1}
        \\m3_0 :: proc(a: [3]f32, b: [3]int, c: Queue) {
        \\    g3(a = min(v_f32, 1), b = a_int, c = v_queue)
        \\}
        \\m3_1 :: proc(a: cstring16, b: [3]int, c: Queue) {
        \\    g3(a = min(v_f32, 1), b = a_int, c = v_queue)
        \\}
        \\
        \\g4 :: proc{m4_0, m4_1}
        \\m4_0 :: proc(a: $Ta/map[$Ka]$Va, b: Grid) { g4(s_int[0], v_mat) }
        \\m4_1 :: proc(a: Sole, b: matrix[2, 2]f32) { g4(s_int[0], v_mat) }
        \\
        \\g5 :: proc{m5_0, m5_1, m5_2}
        \\m5_0 :: proc(a: [2]f32, b: quaternion128) { g5(v_bool ? 'a' : 1, v_quat) }
        \\m5_1 :: proc(a: i32) { g5(v_bool ? 'a' : 1, v_quat) }
        \\m5_2 :: proc(a: typeid) { g5(v_bool ? 'a' : 1, v_quat) }
        \\
        \\g6 :: proc{m6_0, m6_1, m6_2}
        \\m6_0 :: proc(a: ^Ints, b: f32) { g6(v_int + 1, min(5, 2.5)) }
        \\m6_1 :: proc(a: [3]f32, b: [2][2]int) { g6(v_int + 1, min(5, 2.5)) }
        \\m6_2 :: proc(a: [2][2]int, b := 1.5) { g6(v_int + 1, min(5, 2.5)) }
        \\
        \\g7 :: proc{m7_0, m7_1, m7_2}
        \\m7_0 :: proc(a: [LIMIT]int, b: []Point) { g7(v_number == nil, v_name[0]) }
        \\m7_1 :: proc(a: [4]b32) { g7(v_number == nil, v_name[0]) }
        \\m7_2 :: proc(a: bool, #any_int b: i32) { g7(v_number == nil, v_name[0]) }
        \\
    ;

    try testing.expect_anchors(no_recursion, .odin, source, &.{
        .{ 32, 42 },
        .{ 40, 50 },
        .{ 44, 5 },
        .{ 52, 45 },
        .{ 55, 45 },
        .{ 62, 40 },
        .{ 67, 42 },
    });
}

test "a group call picks the member that odin check picks, sixth set" {
    const source =
        \\package probe
        \\
        \\Point :: struct { x: int, y: f32, label: string }
        \\Color :: enum { Red, Green }
        \\Either :: union { ^Point, string }
        \\Triple :: [3]f32
        \\Box :: struct($T: typeid) { value: T, items: []T }
        \\Deep :: struct { using next: ^Point, depth: int }
        \\Link_Deep :: distinct ^Deep
        \\Ranges :: union { [3]int, Triple, f32 }
        \\Queue :: distinct [dynamic]int
        \\Sub :: struct { #subtype point: Point, extra: u8 }
        \\LIMIT :: 5
        \\RATIO :: 0.5
        \\v_int: int
        \\v_i32: i32
        \\v_i64: i64
        \\v_u8: u8
        \\v_f64: f64
        \\v_bool: bool
        \\m_int: [^]int
        \\s_int: []int
        \\p_queue: ^Queue
        \\p_dynamic: ^[dynamic]int
        \\a_color: [Color]int
        \\v_link_deep: Link_Deep
        \\
        \\g1 :: proc{m1_0, m1_1, m1_2}
        \\m1_0 :: proc(#any_int a: int, b: int = {}, c: ^[dynamic]int) {
        \\    g1(v_int << 2, v_bool ? 1 : 2, p_dynamic)
        \\}
        \\m1_1 :: proc(#any_int a: i32, b: cstring16, c: ^[dynamic]int) {
        \\    g1(v_int << 2, v_bool ? 1 : 2, p_dynamic)
        \\}
        \\m1_2 :: proc(a: u64le, b: ^Color, c: ^[dynamic]int) {
        \\    g1(v_int << 2, v_bool ? 1 : 2, p_dynamic)
        \\}
        \\
        \\g2 :: proc{m2_0, m2_1, m2_2}
        \\m2_0 :: proc(a: bool, b: f64, c := true) { g2(v_bool, v_f64, RATIO) }
        \\m2_1 :: proc(a: quaternion128, b: cstring) { g2(v_bool, v_f64, RATIO) }
        \\m2_2 :: proc(a: bool, b: f64, c: quaternion128) { g2(v_bool, v_f64, RATIO) }
        \\
        \\g3 :: proc{m3_0, m3_1, m3_2}
        \\m3_0 :: proc(a: Either, b: [^]int, c: []int) { g3(abs(v_int), 2.0, s_int) }
        \\m3_1 :: proc(#any_int a: uint, b: Triple, c: []int) { g3(abs(v_int), 2.0, s_int) }
        \\m3_2 :: proc(a: [2]string, b: $Tb/Box(int), c: []$Tc) { g3(abs(v_int), 2.0, s_int) }
        \\
        \\g4 :: proc{m4_0, m4_1, m4_2}
        \\m4_0 :: proc(a: [Color]int, #any_int b: i32) { g4(a_color, clamp(v_int, 0, 3)) }
        \\m4_1 :: proc(a := v_i32) { g4(a_color, clamp(v_int, 0, 3)) }
        \\m4_2 :: proc(#any_int a: i32, b: $Tb/map[$Kb]$Vb) { g4(a_color, clamp(v_int, 0, 3)) }
        \\
        \\g5 :: proc{m5_0, m5_1, m5_2}
        \\m5_0 :: proc(a: ^Deep, b: #soa[]Point) { g5(p_queue, abs(-3)) }
        \\m5_1 :: proc(a: Sub, b: bool = {}) { g5(p_queue, abs(-3)) }
        \\m5_2 :: proc(a: ^Queue, #any_int b: i32) { g5(p_queue, abs(-3)) }
        \\
        \\g6 :: proc{m6_0, m6_1, m6_2}
        \\m6_0 :: proc(a: map[$Ka]$Va, b: i64) { g6(m_int[0], v_i64) }
        \\m6_1 :: proc(a: [LIMIT]int, b: i64) { g6(m_int[0], v_i64) }
        \\m6_2 :: proc(a: [dynamic]$Ta, b: i64) { g6(m_int[0], v_i64) }
        \\
        \\g7 :: proc{m7_0, m7_1, m7_2, m7_3}
        \\m7_0 :: proc(a: [4]u8, b: Link_Deep, c: i32be) {
        \\    g7(a = v_link_deep, b = v_link_deep, c = v_u8)
        \\}
        \\m7_1 :: proc(a: Link_Deep, #any_int b: uint, c: u8) {
        \\    g7(a = v_link_deep, b = v_link_deep, c = v_u8)
        \\}
        \\m7_2 :: proc(a: Link_Deep, b: []Point, c: Ranges) {
        \\    g7(a = v_link_deep, b = v_link_deep, c = v_u8)
        \\}
        \\m7_3 :: proc(a: Link_Deep, b: ^Point, c: u8) {
        \\    g7(a = v_link_deep, b = v_link_deep, c = v_u8)
        \\}
        \\
    ;

    try testing.expect_anchors(no_recursion, .odin, source, &.{
        .{ 30, 5 },
        .{ 42, 51 },
        .{ 46, 55 },
        .{ 50, 48 },
        .{ 57, 44 },
        .{ 61, 39 },
        .{ 75, 5 },
    });
}

test "a group call picks the member that odin check picks, seventh set" {
    const source =
        \\package probe
        \\
        \\Point :: struct { x: int, y: f32, label: string }
        \\Shape :: struct { corners: [4]f32, next: ^Shape, points: []Point }
        \\Color :: enum { Red, Green }
        \\Number :: union { int, f32 }
        \\Grid :: [2][3]f32
        \\Triple :: [3]f32
        \\Ints :: distinct []int
        \\Queue :: distinct [dynamic]int
        \\LIMIT :: 5
        \\v_uint: uint
        \\v_any: any
        \\v_point: Point
        \\p_shape: ^Shape
        \\a_string: [2]string
        \\v_ints: Ints
        \\v_queue: Queue
        \\p_queue: ^Queue
        \\p_color: ^Color
        \\give_point :: proc() -> Point { return {} }
        \\
        \\g1 :: proc{m1_0, m1_1}
        \\m1_0 :: proc(a: int, b: any) { g1(len(p_shape.points), p_color^) }
        \\m1_1 :: proc(a: b8, b: bool) { g1(len(p_shape.points), p_color^) }
        \\
        \\g2 :: proc{m2_0, m2_1}
        \\m2_0 :: proc(a: [2]f64, b: ^[dynamic]int) { g2(a_string, p_queue[0]) }
        \\m2_1 :: proc(a: [2]string, b: Number) { g2(a_string, p_queue[0]) }
        \\
        \\g3 :: proc{m3_0, m3_1}
        \\m3_0 :: proc(#any_int a: uint, b: map[int]Point) { g3(a = Triple{}, b = v_uint - 1) }
        \\m3_1 :: proc(a: Grid, #any_int b: int) { g3(a = Triple{}, b = v_uint - 1) }
        \\
        \\g4 :: proc{m4_0, m4_1}
        \\m4_0 :: proc(a: [LIMIT]int, b: Ints) { g4(a = LIMIT == 5, b = v_ints) }
        \\m4_1 :: proc(a: complex64, b: u32) { g4(a = LIMIT == 5, b = v_ints) }
        \\
        \\g5 :: proc{m5_0, m5_1}
        \\m5_0 :: proc(a: i8, #any_int b: uint) { g5(1 + 2, b = v_point.x) }
        \\m5_1 :: proc(#any_int a: u8, b: f64, c: Number) { g5(1 + 2, b = v_point.x) }
        \\
        \\g6 :: proc{m6_0, m6_1}
        \\m6_0 :: proc(a: $Ta/[dynamic]$Ka) { g6(give_point().x) }
        \\m6_1 :: proc(#any_int a: int) { g6(give_point().x) }
        \\
        \\g7 :: proc{m7_0, m7_1}
        \\m7_0 :: proc(a: any) { g7(v_any, b = v_queue) }
        \\m7_1 :: proc(a: any, b: Queue) { g7(v_any, b = v_queue) }
        \\
    ;

    try testing.expect_anchors(no_recursion, .odin, source, &.{
        .{ 24, 32 },
        .{ 29, 41 },
        .{ 33, 42 },
        .{ 36, 40 },
        .{ 40, 41 },
        .{ 45, 33 },
        .{ 49, 34 },
    });
}
