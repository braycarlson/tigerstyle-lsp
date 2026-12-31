const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const assert_return_value = @import("assert_return_value.zig");
const testing = @import("../testing.zig");
const Language = scylla.Language;
const message_bytes_max: u32 = 128;
const quiet_prefix = "quiet_";
const reported_prefix = "reported_";

fn expect_model(language: Language, source: []const u8) !void {
    assert(source.len > 0);
    assert(testing.limits.diagnostic_count_max > 0);

    var findings = try testing.analyze(assert_return_value, language, source);
    defer findings.deinit();

    for ([_][]const u8{ quiet_prefix, reported_prefix }) |prefix| {
        var remaining = source;

        for (0..source.len) |_| {
            const start = std.mem.find(u8, remaining, prefix) orelse break;
            const rest = remaining[start..];

            const end = for (rest, 0..) |byte, index| {
                if (std.ascii.isAlphanumeric(byte)) continue;
                if (byte != '_') break index;
            } else rest.len;

            try expect_reported(&findings, rest[0..end], prefix.ptr == reported_prefix.ptr);

            remaining = rest[end..];
        }
    }
}

fn expect_reported(findings: *const testing.Findings, name: []const u8, reported: bool) !void {
    assert(name.len > 0);
    assert(name.len < message_bytes_max);

    var buffer: [message_bytes_max]u8 = undefined;

    const message = try std.mem.print(
        &buffer,
        "the function {s} returns an unasserted value",
        .{name},
    );

    if (findings.contains(message) == reported) return;

    findings.print();
    std.debug.print("{s} is judged the other way\n", .{name});

    return error.TestUnexpectedVerdict;
}

test "the go returns that compute an unchecked value report" {
    try expect_model(.go,
        \\package p
        \\
        \\func quiet_panic(x int) int {
        \\    y := x * 2
        \\    if y < 0 {
        \\        panic("neg")
        \\    }
        \\    return y
        \\}
        \\func reported_paren(x int) int {
        \\    y := x * 2
        \\    return (y)
        \\}
        \\func reported_named_int(int int) int { return int + 1 }
        \\func quiet_cast_literal() uint32 { return uint32(1) << 8 }
        \\func reported_cast(x int) uint32 { return uint32(x) << 8 }
        \\func quiet_comment_plain(x int) /* doubled */ int { return x }
        \\func reported_comment(x int) /* doubled */ int { return x * 2 }
        \\
    );
}

test "the javascript returns that compute an unchecked value report" {
    try expect_model(.javascript,
        \\function quiet_append(n) { let s = ""; s += "x"; return s; }
        \\function quiet_append_loop(n) { let s = ""; for (const i of n) s += `x${i}`; return s; }
        \\function quiet_append_return(s) { return s += "x"; }
        \\function reported_append_return(s, n) { return s += n; }
        \\function reported_stale(out) {
        \\    let count = 1;
        \\    assert(count < 10);
        \\    count = out.v;
        \\    return count + 1;
        \\}
        \\function reported_stale_this(out) {
        \\    assert(this.count < 10);
        \\    this.count = out.v;
        \\    return this.count + 1;
        \\}
        \\function quiet_fresh_this(out) {
        \\    this.count = out.v;
        \\    assert(this.count < 10);
        \\    return this.count + 1;
        \\}
        \\
    );
}

test "the odin returns that compute an unchecked value report" {
    try expect_model(.odin,
        \\package main
        \\GOLDEN :: 0x9E3779B97F4A7C15
        \\P1 :: 2654435761
        \\P2 :: 2246822519
        \\P5 :: 5
        \\rotl32 :: proc(x, r: u32) -> u32 { return (x << r) | (x >> (32 - r)) }
        \\XXH_rotl32 :: rotl32
        \\quiet_guard_block :: proc(x: int) -> int {
        \\    y := x * 2
        \\    if y < 0 { unreachable() }
        \\    return y
        \\}
        \\quiet_guard_do :: proc(x: int) -> int {
        \\    y := x * 2
        \\    if y < 0 do unreachable()
        \\    return y
        \\}
        \\quiet_guard_panic :: proc(x: int) -> int {
        \\    y := x * 2
        \\    if y < 0 { panic("neg") }
        \\    return y
        \\}
        \\reported_guard_other :: proc(x: int, z: int) -> int {
        \\    y := x * 2
        \\    if z < 0 { unreachable() }
        \\    return y
        \\}
        \\reported_guard_else :: proc(x: int) -> int {
        \\    y := x * 2
        \\    if y < 0 { y = 3 } else { unreachable() }
        \\    x := x
        \\    return y
        \\}
        \\quiet_round :: proc(seed: uint, input: uint) -> uint {
        \\    seed := seed
        \\    seed += input * P2
        \\    seed = bits.rotate_left(seed, 13)
        \\    seed *= P1
        \\    return seed
        \\}
        \\quiet_round_local :: proc(seed: u32, input: u32) -> u32 {
        \\    seed := seed
        \\    seed += input * P2
        \\    seed = rotl32(seed, 13)
        \\    seed *= P1
        \\    return seed
        \\}
        \\quiet_round_xxh :: proc(seed: u32, input: u32) -> u32 {
        \\    seed := seed
        \\    seed += input * P2
        \\    seed = XXH_rotl32(seed, 13)
        \\    seed *= P1
        \\    return seed
        \\}
        \\quiet_named_mix :: proc(key: u64, shift: u64) -> u64 { return (key * GOLDEN) >> shift }
        \\quiet_literal_mix :: proc(key: u64, shift: u64) -> u64 {
        \\    return (key * 0x9E3779B97F4A7C15) >> shift
        \\}
        \\quiet_local_mix :: proc(key: u64, shift: u64) -> u64 {
        \\    h := key * 0x9E3779B97F4A7C15
        \\    return h >> shift
        \\}
        \\reported_small_mix :: proc(key: u64, shift: u64) -> u64 { return (key * P5) >> shift }
        \\reported_plain_shift :: proc(key: u64, shift: u64) -> u64 { return key >> shift }
        \\reported_name_mix :: proc(key: u64, other: u64, shift: u64) -> u64 {
        \\    return (key * other) >> shift
        \\}
        \\reported_paren :: proc(x: int) -> int {
        \\    y := x * 2
        \\    return (y)
        \\}
        \\quiet_cast_literal :: proc() -> u32 { return u32(1) << 8 }
        \\quiet_cast_literal_mask :: proc() -> u32 { return (u32(4) & 0x1F) << 16 }
        \\
    );
}

test "the python returns that compute an unchecked value report" {
    try expect_model(.python,
        \\from typing import Callable, TypeVar
        \\from decimal import Decimal
        \\T = TypeVar("T")
        \\U = TypeVar("U")
        \\Concrete = Callable[[T, T], str]
        \\Same = Callable[[T, T], T]
        \\Numbers = Callable[[T, T], int]
        \\type Modern[V] = Callable[[V, V], V]
        \\Two = Callable[[T, U], U]
        \\quiet_concrete: Concrete[str] = lambda a, b: a + b
        \\quiet_same: Same[str] = lambda a, b: a + b
        \\quiet_modern: Modern[str] = lambda a, b: a + b
        \\quiet_two: Two[int, str] = lambda a, b: a + b
        \\reported_two: Two[str, int] = lambda a, b: a + b
        \\reported_same: Same[int] = lambda a, b: a + b
        \\reported_numbers: Numbers[str] = lambda a, b: a + b
        \\quiet_same_bare: Same = lambda a, b: a + b
        \\def reported_int_name(int): return int + 1
        \\def reported_bytes_name(record):
        \\    bytes = record.raw
        \\    return bytes[3::-1] + bytes[8:]
        \\def reported_list_name(list): return list * 2
        \\def reported_str_name(str): return str * 2
        \\def reported_type_name(type): return type - 1
        \\def quiet_int_literal(): return int(1) << 8
        \\def reported_int_cast(x): return int(x) << 8
        \\def reported_rebound(port: str):
        \\    port = int(port)
        \\    return port + 1
        \\def reported_rebound_length(text: str):
        \\    text = len(text)
        \\    return text + 2
        \\def quiet_strings(a: str, b: str): return a + b
        \\def quiet_rebound_string(a: str, b: str):
        \\    a = a.strip()
        \\    return a + b
        \\def outer_scope(a: str):
        \\    def reported_inner(a: int): return a + 1
        \\    return reported_inner
        \\def quiet_append(n):
        \\    s = ""
        \\    s += "x"
        \\    return s
        \\def quiet_append_format(n):
        \\    s = ""
        \\    for i in n:
        \\        s += f"{i}"
        \\    return s
        \\def quiet_append_param(s: str, t: str):
        \\    s += t
        \\    return s
        \\def reported_append_number(n):
        \\    s = 0
        \\    s += n
        \\    return s
        \\def reported_append_product(n):
        \\    s = 0
        \\    s *= n
        \\    return s
        \\def reported_paren(n):
        \\    s = n * 2
        \\    return (s)
        \\def reported_paren_twice(n):
        \\    s = n * 2
        \\    return ((s))
        \\def reported_stale(start, out):
        \\    count = start
        \\    assert count < 10
        \\    count = out.value
        \\    return count + 1
        \\def quiet_fresh(start, out):
        \\    count = out.value
        \\    assert count < 10
        \\    return count + 1
        \\reported_table = lambda x: x * 2
        \\class Table:
        \\    def __init__(self):
        \\        self.handlers = {}
        \\        self.handlers["reported_key"] = lambda x: x * 2
        \\Fresh = Callable[[T, U], T]
        \\Chain = Same[U]
        \\import typing as t
        \\P = t.ParamSpec("P")
        \\Call = t.Callable[P, T]
        \\Maybe = t.Optional[Callable[[T], T]]
        \\quiet_chain: Chain[str] = lambda a, b: a + b
        \\reported_chain: Chain[int] = lambda a, b: a + b
        \\quiet_param_spec: Call[[int], str] = lambda a: a + a
        \\reported_param_spec: Call[[str], int] = lambda a: a + a
        \\quiet_maybe: Maybe[str] = lambda a: a + a
        \\
    );
}

test "the rust returns that compute an unchecked value report" {
    try expect_model(.rust,
        \\fn quiet_unreachable(x: i32) -> i32 {
        \\    let y = x * 2;
        \\    if y < 0 { unreachable!(); }
        \\    y
        \\}
        \\fn quiet_unreachable_message(x: i32) -> i32 {
        \\    let y = x * 2;
        \\    if y < 0 { unreachable!("neg {}", 3); }
        \\    y
        \\}
        \\fn quiet_unreachable_std(x: i32) -> i32 {
        \\    let y = x * 2;
        \\    if y < 0 { std::unreachable!("neg"); }
        \\    y
        \\}
        \\fn quiet_panic(x: i32) -> i32 {
        \\    let y = x * 2;
        \\    if y < 0 { panic!("neg"); }
        \\    y
        \\}
        \\fn reported_unreachable_other(x: i32, z: i32) -> i32 {
        \\    let y = x * 2;
        \\    if z < 0 { unreachable!("neg"); }
        \\    y
        \\}
        \\fn reported_paren(x: i32) -> i32 {
        \\    let y = x * 2;
        \\    return (y);
        \\}
        \\fn reported_paren_tail(x: i32) -> i32 {
        \\    let y = x * 2;
        \\    (y)
        \\}
        \\fn reported_usize(record: &[u8]) -> usize {
        \\    let usize = record.len();
        \\    usize * 2
        \\}
        \\fn quiet_literal() -> u32 { (1 as u32) << 8 }
        \\fn reported_option_comment(x: u32) -> Option</* doubled */ u32> { Some(x * 2) }
        \\fn reported_lead_comment(x: u32) -> /* doubled */ u32 { x * 2 }
        \\fn quiet_text_comment(x: &str) -> Option</* u32 */ String> { Some(x.to_string() + "a") }
        \\
    );
}

test "the typescript returns that compute an unchecked value report, part 1" {
    try expect_model(.typescript,
        \\type G<T> = (a: T, b: T) => string;
        \\type Fn<T> = (a: T, b: T) => T;
        \\type Pair<A, B = string> = (a: A, b: A) => B;
        \\export class Table { count = 0; handlers: any = {};
        \\  constructor() { this.handlers["d"] = (x: number) => x * 2; }
        \\}
        \\export function reported_as_const(n: number) {
        \\    const [p] = [n * 2, n] as const;
        \\    return p;
        \\}
        \\export function quiet_as_const(n: number) { const [p] = [n, n * 2] as const; return p; }
        \\export function reported_as_tuple(n: number) {
        \\    const [p] = [n * 2, n] as [number, number];
        \\    return p;
        \\}
        \\export function reported_angle_tuple(n: number) {
        \\    const [p] = <[number, number]>[n * 2, n];
        \\    return p;
        \\}
        \\export function reported_as_object(n: number) {
        \\    const { v } = { v: n * 2 } as const;
        \\    return v;
        \\}
        \\export function reported_as_assign(n: number) {
        \\    let p;
        \\    [p] = [n * 2] as const;
        \\    return p;
        \\}
        \\export function reported_as_nested(n: number) {
        \\    const [[p]] = [[n * 2] as const];
        \\    return p;
        \\}
        \\export function reported_as_satisfies(n: number) {
        \\    const [p] = [n * 2] as const satisfies readonly number[];
        \\    return p;
        \\}
        \\export async function reported_global(x: number): globalThis.Promise<number> {
        \\    return x * 2;
        \\}
        \\export async function reported_promise(x: number): Promise<number> { return x * 2; }
        \\export async function quiet_global_text(x: string): globalThis.Promise<string> {
        \\    return x + x;
        \\}
        \\export async function quiet_other(x: number): other.Promise<number> { return x * 2; }
        \\export const quiet_generic: G<string> = (a, b) => a + b;
        \\export const quiet_generic_same: Fn<string> = (a, b) => a + b;
        \\export const quiet_generic_default: Pair<string> = (a, b) => a + b;
        \\export const reported_generic_number: Fn<number> = (a, b) => a + b;
        \\export const reported_defaulted: Pair<string, number> = (a, b) => a.length + b.length;
        \\export function quiet_strings(a: string, b: string) { return a + b; }
        \\export function reported_block_shadow(a: string) { { const a = 5; return a + 1; } }
        \\export function quiet_block_other(a: string) { { const b = 5; return a + 1; } }
        \\export function reported_leading_bar(x: unknown) { return x as | number | undefined; }
        \\export function reported_leading_bar_angle(x: unknown) { return <| number | null>x; }
        \\
    );
}

test "the typescript returns that compute an unchecked value report, part 2" {
    try expect_model(.typescript,
        \\type Fn<T> = (a: T, b: T) => T;
        \\type Maybe = | number | null;
        \\export class Table { count = 0; handlers: any = {};
        \\  constructor() { this.handlers["d"] = (x: number) => x * 2; }
        \\}
        \\type Deep<U> = Fn<U>;
        \\export function reported_leading_bar_return(x: number): | number | undefined {
        \\    return x * 2;
        \\}
        \\export function reported_leading_bar_alias(x: number): Maybe { return x * 2; }
        \\export function quiet_leading_bar_text(x: string): | string | undefined {
        \\    return x + x;
        \\}
        \\export function reported_as_any(n: number): number { return (n * 2) as any; }
        \\export function reported_angle_any(n: number): number { return <any>(n + 1); }
        \\export function reported_bound_any(n: number): number {
        \\    const d = (n * 2) as any;
        \\    return d;
        \\}
        \\export const reported_arrow_any = (n: number): number => (n * 2) as any;
        \\export function quiet_as_any_untyped(n: number) { return (n * 2) as any; }
        \\export function quiet_any_plain(n: number): number { return n as any; }
        \\export function reported_type_comment(x: number): /* doubled */ number { return x * 2; }
        \\export function reported_union_comment(x: number): number /* or null */ | null {
        \\    return x * 2;
        \\}
        \\export async function reported_later(x: number): Promise</* resolved */ number> {
        \\    return x * 2;
        \\}
        \\export function quiet_text_comment(x: string): /* number */ string { return x + x; }
        \\export function quiet_append(n: number) { let s = ""; s += "x"; return s; }
        \\export function quiet_append_return(s: any) { return s += "x"; }
        \\export function quiet_append_template(s: any, n: number) { return s += `x${n}`; }
        \\export function quiet_append_ternary(r: any, n: number) {
        \\    return r += 1 === n ? "" : "s";
        \\}
        \\export function reported_append_number(r: number, n: number) { return r += n; }
        \\export function reported_append_mixed(r: any, n: number) {
        \\    r += "x";
        \\    r = n * 2;
        \\    return r;
        \\}
        \\export function quiet_append_param(s: string, t: string) { s += t; return s; }
        \\export function reported_stale(q: any, out: any) {
        \\    console.assert(q);
        \\    assert(q.count < 10);
        \\    q.count = out.v;
        \\    return q.count + 1;
        \\}
        \\export const quiet_deep: Deep<string> = (a, b) => a + b;
        \\
    );
}

test "the typescript returns that compute an unchecked value report, part 3" {
    try expect_model(.typescript,
        \\type Fn<T> = (a: T, b: T) => T;
        \\export class Table { count = 0; handlers: any = {};
        \\  constructor() { this.handlers["d"] = (x: number) => x * 2; }
        \\}
        \\type Deep<U> = Fn<U>;
        \\type Gen = <T>(a: T, b: T) => string;
        \\export const reported_deep: Deep<number> = (a, b) => a + b;
        \\export const quiet_gen: Gen = (a, b) => a + "" + b;
        \\export const quiet_nested: Fn<Fn<number>> = (a, b) => a + b;
        \\
    );
}

test "the zig returns that compute an unchecked value report, part 1" {
    try expect_model(.zig,
        \\const Kind = enum(u8) { small, large };
        \\const Open = enum(u8) { small, _ };
        \\const Holder = union(enum) { full: Kind, wide: Open, none };
        \\pub fn reported_unwrap_index(opt: ?[]const u32) u32 { return opt.?[0] * 2; }
        \\pub fn reported_deref_index(ptr: *const [4]u32) u32 { return ptr.*[0] + 1; }
        \\pub fn reported_index_pair(m: [2][2]u32) u32 { return m[0][1] * 2; }
        \\pub fn reported_call_index(v: anytype) u32 { return v.slice()[0] * 2; }
        \\pub fn reported_field_unwrap_index(self: anytype) u32 { return self.rows.?[0] * 2; }
        \\pub fn reported_bound_unwrap(opt: ?[]const u32) u32 {
        \\    const y = opt.?[0] * 2;
        \\    return y;
        \\}
        \\pub fn reported_right_unwrap(opt: ?[]const u32) u32 { return 2 * opt.?[0]; }
        \\pub fn reported_deref_call(p: anytype) u32 { return p.*.load() + 1; }
        \\pub fn quiet_unwrap_index_read(opt: ?[]const u32) u32 { return opt.?[0]; }
        \\pub fn quiet_literal_index() u32 { return 2 * 3; }
        \\pub fn quiet_capture_closed(maybe: ?Kind) u8 {
        \\    if (maybe) |kind| {
        \\        return @backingInt(kind);
        \\    }
        \\    return 0;
        \\}
        \\pub fn quiet_capture_backing(maybe: ?Kind) u8 {
        \\    if (maybe) |kind| return @backingInt(kind);
        \\    return 0;
        \\}
        \\pub fn quiet_capture_local() u8 {
        \\    const maybe: ?Kind = .small;
        \\    if (maybe) |kind| return @backingInt(kind);
        \\    return 0;
        \\}
        \\pub fn quiet_capture_prong(held: Holder) u8 {
        \\    return switch (held) {
        \\        .full => |kind| @backingInt(kind),
        \\        else => 0,
        \\    };
        \\}
        \\pub fn quiet_capture_prong_return(held: Holder) u8 {
        \\    switch (held) {
        \\        .full => |kind| return @backingInt(kind),
        \\        else => return 0,
        \\    }
        \\}
        \\pub fn reported_capture_open(maybe: ?Open) u8 {
        \\    if (maybe) |kind| return @backingInt(kind);
        \\    return 0;
        \\}
        \\pub fn reported_capture_prong_open(held: Holder) u8 {
        \\    switch (held) {
        \\        .wide => |kind| return @backingInt(kind),
        \\        else => return 0,
        \\    }
        \\}
        \\pub fn reported_capture_unknown(maybe: anytype) u8 {
        \\    if (maybe) |kind| return @backingInt(kind);
        \\    return 0;
        \\}
        \\pub fn reported_as_bound(a: u32) u64 {
        \\    const s = a * 2;
        \\    return @as(u64, s);
        \\}
        \\pub fn reported_as_written(a: u32) u64 {
        \\    var s: u32 = a;
        \\    s *= 3;
        \\    return @as(u64, s);
        \\}
        \\pub fn quiet_as_plain(a: u8) u32 { return @as(u32, a); }
        \\pub fn quiet_as_bound_plain(a: u8) u32 {
        \\    const y = @as(u32, a);
        \\    return y;
        \\}
        \\
    );
}

test "the zig returns that compute an unchecked value report, part 2" {
    try expect_model(.zig,
        \\const std = @import("std");
        \\const assert = std.debug.assert;
        \\const Key = struct {
        \\    n: u64,
        \\    pub fn hash64(key: Key) u64 {
        \\        return std.hash.Wyhash.hash(key.n, "");
        \\    }
        \\};
        \\pub fn reported_as_of_as(a: u32) u64 {
        \\    const s = a * 2;
        \\    return @as(u64, @as(u33, s));
        \\}
        \\pub fn quiet_as_checked(a: u32) u64 {
        \\    const s = a * 2;
        \\    assert(s > 0);
        \\    return @as(u64, s);
        \\}
        \\pub fn reported_bitcast_bound(a: u32) i32 {
        \\    const s = a * 2;
        \\    return @bitCast(s);
        \\}
        \\pub fn reported_ptr_bound(base: [*]u8, n: usize) usize {
        \\    const p = base + n * 4;
        \\    return @intFromPtr(p);
        \\}
        \\pub fn reported_bitcast_mask(x: f32, m: u32) f32 {
        \\    var u: u32 = @bitCast(x);
        \\    u += m;
        \\    u &= ~m;
        \\    return @bitCast(u);
        \\}
        \\pub fn quiet_bitcast(x: f32) u32 { return @bitCast(x); }
        \\pub fn quiet_ptr(p: *const u8) usize { return @intFromPtr(p); }
        \\pub fn quiet_bitcast_wrapping(a: u32) i32 {
        \\    const s = a *% 3;
        \\    return @bitCast(s);
        \\}
        \\pub fn reported_int_from_bool_sum(a: u32) u32 { return @intFromBool(a > 2) + a; }
        \\pub fn quiet_hash_unwrap(maybe: ?Key) u32 { return @truncate(maybe.?.hash64()); }
        \\pub fn quiet_final_unwrap(maybe: ?*std.hash.Wyhash) u32 {
        \\    return @truncate(maybe.?.final());
        \\}
        \\pub fn quiet_hash_field_unwrap(self: anytype) u32 {
        \\    return @truncate(self.key.?.hash64());
        \\}
        \\pub fn reported_truncate_unwrap(maybe: ?Key) u32 { return @truncate(maybe.?.n); }
        \\pub fn reported_paren(a: u32) u32 {
        \\    const s = a * 2;
        \\    return (s);
        \\}
        \\pub fn reported_paren_twice(a: u32) u32 {
        \\    const s = a * 2;
        \\    return ((s));
        \\}
        \\pub fn reported_paren_as(a: u32) u64 {
        \\    const s = a * 2;
        \\    return @as(u64, (s));
        \\}
        \\pub fn quiet_paren_plain(a: u32) u32 { return (a); }
        \\pub fn quiet_paren_checked(a: u32) u32 {
        \\    const s = a * 2;
        \\    assert(s > 2);
        \\    return (s);
        \\}
        \\pub fn reported_stale(start: u32, out: *u32) u32 {
        \\    var count = start;
        \\    assert(count < 10);
        \\    count = out.*;
        \\    return count + 1;
        \\}
        \\pub fn reported_stale_field(queue: anytype, out: *u32) u32 {
        \\    assert(queue.count < 10);
        \\    queue.count = out.*;
        \\    return queue.count + 1;
        \\}
        \\pub fn reported_stale_cast(text: []const u8, other: []const u8) u32 {
        \\    var bytes = text;
        \\    assert(bytes.len <= std.math.maxInt(u32));
        \\    bytes = other;
        \\    return @intCast(bytes.len);
        \\}
        \\pub fn quiet_fresh(start: u32, out: *u32) u32 {
        \\    var count = start;
        \\    count = out.*;
        \\    assert(count < 10);
        \\    return count + 1;
        \\}
        \\
    );
}

test "the zig returns that compute an unchecked value report, part 3" {
    try expect_model(.zig,
        \\const std = @import("std");
        \\const assert = std.debug.assert;
        \\const Kind = enum(u8) { small, large };
        \\const Open = enum(u8) { small, _ };
        \\pub fn work(a: u32) !u32 {
        \\    if (a == 0) return error.Zero;
        \\    return a;
        \\}
        \\const Row = struct { kind: Kind, open: Open };
        \\const Wrap = struct { row: struct { maybe: ?Kind } };
        \\pub fn quiet_bound(count: u32) u32 {
        \\    assert(count < 10);
        \\    return count + 1;
        \\}
        \\pub fn quiet_other_write(queue: anytype, out: *u32) u32 {
        \\    assert(queue.count < 10);
        \\    queue.other = out.*;
        \\    return queue.count + 1;
        \\}
        \\pub fn quiet_sibling_write(count: u32, wide: bool) u32 {
        \\    assert(count < 10);
        \\    if (wide) {
        \\        var other = count;
        \\        other += 1;
        \\        _ = &other;
        \\    }
        \\    return count + 1;
        \\}
        \\pub fn reported_err_local(a: f64, b: f64) !f64 {
        \\    if (a > b) return error.Bad;
        \\    const err = @abs(a - b) * 0.5;
        \\    return err;
        \\}
        \\pub fn reported_err_sum(xs: []const u32) !u32 {
        \\    if (xs.len == 0) return error.Empty;
        \\    var err: u32 = 0;
        \\    for (xs) |x| err += x * 2;
        \\    return err;
        \\}
        \\pub fn quiet_err_capture(a: u32) !u32 {
        \\    const held = work(a) catch |err| return err;
        \\    return held;
        \\}
        \\pub fn quiet_err_else(a: u32) !u32 {
        \\    if (work(a)) |held| {
        \\        return held;
        \\    } else |err| {
        \\        return err;
        \\    }
        \\}
        \\pub fn quiet_panic_guard(x: u32) u32 {
        \\    const y = x * 2;
        \\    if (y > 100) @panic("big");
        \\    return y;
        \\}
        \\pub fn quiet_unreachable_guard(x: u32) u32 {
        \\    const y = x * 2;
        \\    if (y > 100) unreachable;
        \\    std.debug.print("{d}\n", .{y});
        \\    return y;
        \\}
        \\pub fn reported_unreachable_other(x: u32, z: u32) u32 {
        \\    const y = x * 2;
        \\    if (z > 100) unreachable;
        \\    std.debug.print("{d}\n", .{y});
        \\    return y;
        \\}
        \\pub fn quiet_capture_field(maybe: ?Row) u8 {
        \\    if (maybe) |row| return @backingInt(row.kind);
        \\    return 0;
        \\}
        \\pub fn reported_capture_field_open(maybe: ?Row) u8 {
        \\    if (maybe) |row| return @backingInt(row.open);
        \\    return 0;
        \\}
        \\pub fn quiet_capture_pointer(maybe: *?Kind) u8 {
        \\    if (maybe.*) |*kind| return @backingInt(kind.*);
        \\    return 0;
        \\}
        \\pub fn quiet_capture_optional_field(self: *const Wrap) u8 {
        \\    if (self.row.maybe) |kind| return @backingInt(kind);
        \\    return 0;
        \\}
        \\pub fn quiet_capture_else(kind: Kind) u8 {
        \\    return switch (kind) {
        \\        .small => 1,
        \\        else => |other| @backingInt(other),
        \\    };
        \\}
        \\pub fn quiet_capture_else_optional(maybe: ?Kind) u8 {
        \\    const kind = maybe orelse return 0;
        \\    return @backingInt(kind);
        \\}
        \\pub fn reported_mask_unwrap(maybe: ?u32) u32 { return maybe.? & 3; }
        \\pub fn quiet_exit_write(limit: u32, wide: bool) u32 {
        \\    var count = limit;
        \\    assert(count < 10);
        \\    if (wide) {
        \\        count = 3;
        \\        return count;
        \\    }
        \\    return count + 1;
        \\}
        \\pub fn quiet_as_struct(a: u32) u32 {
        \\    const Pair = struct { a: u32 }; const p = @as(Pair, .{ .a = a + 1 });
        \\    return p;
        \\}
        \\
    );
}

test "a go name declared from a bound restates it" {
    try expect_model(.go,
        \\package p
        \\
        \\func quiet_declared(text string, wanted byte) int32 {
        \\    for i := 0; i < len(text); i++ {
        \\        index := int32(i)
        \\        if text[i] == wanted {
        \\            return index
        \\        }
        \\    }
        \\    return -1
        \\}
        \\func quiet_declared_range(text []byte, wanted []byte) int32 {
        \\    for i, held := range text {
        \\        var index int32 = int32(i)
        \\        for _, other := range wanted {
        \\            if held == other {
        \\                return index
        \\            }
        \\        }
        \\    }
        \\    return -1
        \\}
        \\func quiet_declared_guard(count int) int {
        \\    if count > 10 {
        \\        panic("count")
        \\    }
        \\    next := count + 1
        \\    return next
        \\}
        \\func reported_declared_step(text string, wanted byte) int32 {
        \\    for i := 0; i < len(text); i++ {
        \\        index := int32(i + 1)
        \\        if text[i] == wanted {
        \\            return index
        \\        }
        \\    }
        \\    return -1
        \\}
        \\func reported_declared_product(text string, wanted byte) int32 {
        \\    for i := 0; i < len(text); i++ {
        \\        index := int32(i) * 2
        \\        if text[i] == wanted {
        \\            return index
        \\        }
        \\    }
        \\    return -1
        \\}
        \\func reported_declared_again(text string, wanted byte) int32 {
        \\    for i := 0; i < len(text); i++ {
        \\        index := int32(i)
        \\        if text[i] == ' ' {
        \\            index = 7
        \\        }
        \\        if text[i] == wanted {
        \\            return index
        \\        }
        \\    }
        \\    return -1
        \\}
        \\func reported_declared_later(text string, wanted byte) int32 {
        \\    i := 3
        \\    if i > 10 {
        \\        panic("i")
        \\    }
        \\    index := int32(i)
        \\    for _, held := range []byte(text) {
        \\        if held == wanted {
        \\            return index
        \\        }
        \\        index++
        \\    }
        \\    return -1
        \\}
        \\func reported_declared_addressed(text string, wanted byte) int32 {
        \\    for i := 0; i < len(text); i++ {
        \\        index := int32(i)
        \\        advance(&index)
        \\        if text[i] == wanted {
        \\            return index
        \\        }
        \\    }
        \\    return -1
        \\}
        \\func reported_declared_closure(text string, wanted byte) int32 {
        \\    for i := 0; i < len(text); i++ {
        \\        index := int32(i)
        \\        advance := func() { index = 7 }
        \\        advance()
        \\        if text[i] == wanted {
        \\            return index
        \\        }
        \\    }
        \\    return -1
        \\}
        \\func reported_declared_outside(text string, wanted byte) int32 {
        \\    i := 0
        \\    index := int32(i)
        \\    for ; i < len(text); i++ {
        \\        if text[i] == wanted {
        \\            return index
        \\        }
        \\    }
        \\    return -1
        \\}
        \\
    );
}

test "a javascript name declared from a bound restates it" {
    try expect_model(.javascript,
        \\function quiet_declared_step(count) {
        \\    assert(count < 10);
        \\    const next = count + 1;
        \\    return next;
        \\}
        \\function quiet_declared_slot(count) {
        \\    assert(count < 10);
        \\    const [next, held] = [count + 1, count];
        \\    return next;
        \\}
        \\function quiet_declared_let(count) {
        \\    assert(count < 10);
        \\    let next = count + 1;
        \\    return next;
        \\}
        \\function reported_declared_product(count) {
        \\    assert(count < 10);
        \\    const next = count * 2;
        \\    return next;
        \\}
        \\function reported_declared_loop(text, wanted) {
        \\    for (let i = 0; i < text.length; i++) {
        \\        const index = i + 1;
        \\        if (text[i] === wanted) return index;
        \\    }
        \\    return -1;
        \\}
        \\function reported_declared_again(count, wanted) {
        \\    assert(count < 10);
        \\    let next = count + 1;
        \\    if (wanted) next = 7;
        \\    return next;
        \\}
        \\function reported_declared_closure(count) {
        \\    assert(count < 10);
        \\    let next = count + 1;
        \\    const advance = () => { next = 7; };
        \\    advance();
        \\    return next;
        \\}
        \\function reported_declared_stale(out) {
        \\    let count = 1;
        \\    assert(count < 10);
        \\    count = out.v;
        \\    const next = count + 1;
        \\    return next;
        \\}
        \\
    );
}

test "an odin name declared from a bound restates it" {
    try expect_model(.odin,
        \\package main
        \\quiet_declared :: proc(text: []u8, wanted: u8) -> i32 {
        \\    for held, i in text {
        \\        index := i32(i)
        \\        if held == wanted { return index }
        \\    }
        \\    return -1
        \\}
        \\quiet_declared_typed :: proc(text: []u8, wanted: u8) -> i32 {
        \\    for i := 0; i < len(text); i += 1 {
        \\        index: i32 = i32(i)
        \\        if text[i] == wanted { return index }
        \\    }
        \\    return -1
        \\}
        \\quiet_declared_step :: proc(count: int) -> int {
        \\    assert(count < 10)
        \\    next := count + 1
        \\    return next
        \\}
        \\reported_declared_step :: proc(text: []u8, wanted: u8) -> i32 {
        \\    for held, i in text {
        \\        index := i32(i + 1)
        \\        if held == wanted { return index }
        \\    }
        \\    return -1
        \\}
        \\reported_declared_product :: proc(text: []u8, wanted: u8) -> i32 {
        \\    for held, i in text {
        \\        index := i32(i) * 2
        \\        if held == wanted { return index }
        \\    }
        \\    return -1
        \\}
        \\reported_declared_again :: proc(text: []u8, wanted: u8) -> i32 {
        \\    for held, i in text {
        \\        index := i32(i)
        \\        if held == ' ' { index = 7 }
        \\        if held == wanted { return index }
        \\    }
        \\    return -1
        \\}
        \\reported_declared_addressed :: proc(text: []u8, wanted: u8) -> i32 {
        \\    for held, i in text {
        \\        index := i32(i)
        \\        advance(&index)
        \\        if held == wanted { return index }
        \\    }
        \\    return -1
        \\}
        \\reported_declared_outside :: proc(text: []u8, wanted: u8) -> i32 {
        \\    i := 0
        \\    index := i32(i)
        \\    for ; i < len(text); i += 1 {
        \\        if text[i] == wanted { return index }
        \\    }
        \\    return -1
        \\}
        \\
    );
}

test "a python name declared from a bound restates it" {
    try expect_model(.python,
        \\def quiet_declared(count):
        \\    assert count < 10
        \\    following = count + 1
        \\    return following
        \\def quiet_declared_guard(count):
        \\    if count > 10:
        \\        raise ValueError(count)
        \\    following: int = count + 1
        \\    return following
        \\def quiet_declared_inner(count, items, wanted):
        \\    assert count < 10
        \\    following = count + 1
        \\    for item in items:
        \\        if item == wanted:
        \\            return following
        \\    return None
        \\def quiet_declared_slot(count):
        \\    assert count < 10
        \\    following, held = count + 1, count
        \\    return following
        \\def reported_declared_after(count, items):
        \\    assert count < 10
        \\    for item in items:
        \\        following = count + 1
        \\    return following
        \\def reported_declared_again(count, wanted):
        \\    assert count < 10
        \\    following = count + 1
        \\    if wanted:
        \\        following = wanted
        \\    return following
        \\def reported_declared_branch(count, wanted):
        \\    assert count < 10
        \\    if wanted:
        \\        following = count + 1
        \\    return following
        \\def reported_declared_loop(items, wanted):
        \\    for position, item in enumerate(items):
        \\        following = position + 1
        \\        if item == wanted:
        \\            return following
        \\    return None
        \\def reported_declared_nonlocal(count):
        \\    assert count < 10
        \\    following = count + 1
        \\    def advance():
        \\        nonlocal following
        \\        following = 7
        \\    advance()
        \\    return following
        \\def reported_declared_product(count):
        \\    assert count < 10
        \\    following = count * 2
        \\    return following
        \\def reported_declared_stale(out):
        \\    count = 1
        \\    assert count < 10
        \\    count = out.value
        \\    following = count + 1
        \\    return following
        \\def reported_declared_target(count, items):
        \\    assert count < 10
        \\    following = count + 1
        \\    for following in items:
        \\        print(following)
        \\    return following
        \\
    );
}

test "a rust name declared from a bound restates it" {
    try expect_model(.rust,
        \\fn quiet_declared(text: &[u8], wanted: u8) -> u32 {
        \\    for (position, byte) in text.iter().enumerate() {
        \\        let index = position as u32;
        \\        if *byte == wanted { return index; }
        \\    }
        \\    0
        \\}
        \\fn quiet_declared_shadow(text: &[u8], wanted: u8) -> u32 {
        \\    for index in 0..text.len() {
        \\        let byte = text[index];
        \\        let index: u32 = index as u32;
        \\        if byte == wanted { return index; }
        \\    }
        \\    0
        \\}
        \\fn quiet_declared_tail(count: u32) -> u32 {
        \\    assert!(count < 10);
        \\    let next = count + 1;
        \\    next
        \\}
        \\fn reported_declared_step(text: &[u8], wanted: u8) -> u32 {
        \\    for (position, byte) in text.iter().enumerate() {
        \\        let index = (position + 1) as u32;
        \\        if *byte == wanted { return index; }
        \\    }
        \\    0
        \\}
        \\fn reported_declared_product(text: &[u8], wanted: u8) -> u32 {
        \\    for (position, byte) in text.iter().enumerate() {
        \\        let index = position as u32;
        \\        let index = index * 2;
        \\        if *byte == wanted { return index; }
        \\    }
        \\    0
        \\}
        \\fn reported_declared_again(text: &[u8], wanted: u8) -> u32 {
        \\    for (position, byte) in text.iter().enumerate() {
        \\        let mut index = position as u32;
        \\        if *byte == 32 { index = 7; }
        \\        if *byte == wanted { return index; }
        \\    }
        \\    0
        \\}
        \\fn reported_declared_borrowed(text: &[u8], wanted: u8) -> u32 {
        \\    for (position, byte) in text.iter().enumerate() {
        \\        let mut index = position as u32;
        \\        advance(&mut index);
        \\        if *byte == wanted { return index; }
        \\    }
        \\    0
        \\}
        \\fn reported_declared_outside(text: &[u8], start: usize) -> u32 {
        \\    let mut position = start;
        \\    let index = position as u32;
        \\    while position < text.len() {
        \\        if text[position] == 32 { return index; }
        \\        position += 1;
        \\    }
        \\    0
        \\}
        \\
    );
}

test "a typescript name declared from a bound restates it" {
    try expect_model(.typescript,
        \\export function quiet_declared(text: string, wanted: string): number {
        \\    for (let i = 0; i < text.length; i++) {
        \\        const index = i as number;
        \\        if (text[i] === wanted) return index;
        \\    }
        \\    return -1;
        \\}
        \\export function quiet_declared_entries(items: string[], wanted: string): number {
        \\    for (const [position, item] of items.entries()) {
        \\        const index: number = <number>position;
        \\        if (item === wanted) return index;
        \\    }
        \\    return -1;
        \\}
        \\export function quiet_declared_step(count: number): number {
        \\    assert(count < 10);
        \\    const next = (count as number) + 1;
        \\    return next;
        \\}
        \\export function reported_declared_step(text: string, wanted: string): number {
        \\    for (let i = 0; i < text.length; i++) {
        \\        const index = (i as number) + 1;
        \\        if (text[i] === wanted) return index;
        \\    }
        \\    return -1;
        \\}
        \\export function reported_declared_again(text: string, wanted: string): number {
        \\    for (let i = 0; i < text.length; i++) {
        \\        let index = i as number;
        \\        if (text[i] === " ") index = 7;
        \\        if (text[i] === wanted) return index;
        \\    }
        \\    return -1;
        \\}
        \\export function reported_declared_after(text: string): number {
        \\    for (let i = 0; i < text.length; i++) {
        \\        var index = i as number;
        \\    }
        \\    return index;
        \\}
        \\export function reported_declared_outside(text: string, wanted: string): number {
        \\    let i = 0;
        \\    const index = i as number;
        \\    for (; i < text.length; i++) {
        \\        if (text[i] === wanted) return index;
        \\    }
        \\    return -1;
        \\}
        \\
    );
}

test "a zig name declared from a bound restates it" {
    try expect_model(.zig,
        \\fn quiet_declared(text: []const u8, wanted: u8) ?u32 {
        \\    for (text, 0..) |byte, position| {
        \\        const index: u32 = @intCast(position);
        \\        if (byte == wanted) return index;
        \\    }
        \\    return null;
        \\}
        \\fn quiet_declared_outer(text: []const u8, others: []const u8) ?u32 {
        \\    var position: usize = 0;
        \\    while (position < text.len) : (position += 1) {
        \\        const index = @as(u32, @intCast(position));
        \\        for (others) |other| {
        \\            if (text[position] == other) return index;
        \\        }
        \\    }
        \\    return null;
        \\}
        \\fn quiet_declared_slot(text: []const u8, wanted: u8) ?u32 {
        \\    for (text, 0..) |byte, position| {
        \\        const index: u32, const held: u8 = .{ @intCast(position), byte };
        \\        if (held == wanted) return index;
        \\    }
        \\    return null;
        \\}
        \\fn quiet_declared_length(text: []const u8) u32 {
        \\    assert(text.len <= 4_096);
        \\    const length: u32 = @intCast(text.len);
        \\    return length;
        \\}
        \\fn quiet_declared_step(count: u32) u32 {
        \\    assert(count < 10);
        \\    const next = count + 1;
        \\    return next;
        \\}
        \\fn reported_declared_step(text: []const u8, wanted: u8) ?u32 {
        \\    for (text, 0..) |byte, position| {
        \\        const index: u32 = @intCast(position + 1);
        \\        if (byte == wanted) return index;
        \\    }
        \\    return null;
        \\}
        \\fn reported_declared_product(text: []const u8, wanted: u8) ?u32 {
        \\    for (text, 0..) |byte, position| {
        \\        const index: u32 = @intCast(position * 2);
        \\        if (byte == wanted) return index;
        \\    }
        \\    return null;
        \\}
        \\fn reported_declared_again(text: []const u8, wanted: u8) ?u32 {
        \\    for (text, 0..) |byte, position| {
        \\        var index: u32 = @intCast(position);
        \\        if (byte == ' ') index = 7;
        \\        if (byte == wanted) return index;
        \\    }
        \\    return null;
        \\}
        \\fn reported_declared_addressed(text: []const u8, wanted: u8) ?u32 {
        \\    for (text, 0..) |byte, position| {
        \\        var index: u32 = @intCast(position);
        \\        advance(&index);
        \\        if (byte == wanted) return index;
        \\    }
        \\    return null;
        \\}
        \\fn reported_declared_outside(text: []const u8, start: usize) ?u32 {
        \\    var position = start;
        \\    const index: u32 = @intCast(position);
        \\    while (position < text.len) : (position += 1) {
        \\        if (text[position] == ' ') return index;
        \\    }
        \\    return null;
        \\}
        \\fn reported_declared_stale(out: *const Out) u32 {
        \\    var count: u32 = 1;
        \\    assert(count < 10);
        \\    count = out.value;
        \\    const next = count + 1;
        \\    return next;
        \\}
        \\
    );
}

test "a rust pattern names the value it unwraps" {
    try expect_model(.rust,
        \\fn quiet_payload(start: u32) -> Option<u32> {
        \\    let result = Some(start + 1);
        \\    if let Some(position) = result { assert!(position > start); }
        \\    result
        \\}
        \\fn quiet_payload_reference(start: u32) -> Option<u32> {
        \\    let result = Some(start + 1);
        \\    if let Some(ref position) = result { assert!(*position > start); }
        \\    result
        \\}
        \\fn reported_payload_error(start: u32) -> Result<u32, u32> {
        \\    let result = Ok(start + 1);
        \\    if let Err(position) = result { assert!(position > start); }
        \\    result
        \\}
        \\fn reported_payload_other(start: u32, other: Option<u32>) -> Option<u32> {
        \\    let result = Some(start + 1);
        \\    if let Some(position) = other { assert!(position > start); }
        \\    result
        \\}
        \\
    );
}

test "a zig capture names the value it unwraps" {
    try expect_model(.zig,
        \\fn quiet_payload(start: u32) ?u32 {
        \\    const result: ?u32 = if (start > 3) start + 1 else null;
        \\    if (result) |position| assert(position > start);
        \\    return result;
        \\}
        \\fn quiet_payload_pointer(start: u32) ?u32 {
        \\    var result: ?u32 = null;
        \\    result = start + 1;
        \\    if (result) |*position| {
        \\        assert(position.* > start);
        \\    }
        \\    return result;
        \\}
        \\fn reported_payload_element(items: []const u32, start: u32) ?u32 {
        \\    const result: ?u32 = if (start > 3) start + 1 else null;
        \\    for (items) |item| assert(item > start);
        \\    return result;
        \\}
        \\fn reported_payload_error(start: u32) anyerror!u32 {
        \\    const result: anyerror!u32 = if (start > 3) start + 1 else error.Small;
        \\    if (result) |_| {} else |cause| assert(@intFromError(cause) > 0);
        \\    return result;
        \\}
        \\fn reported_payload_other(start: u32, other: ?u32) ?u32 {
        \\    const result: ?u32 = if (start > 3) start + 1 else null;
        \\    if (other) |position| assert(position > start);
        \\    return result;
        \\}
        \\fn reported_payload_stale(start: u32) ?u32 {
        \\    var result: ?u32 = start;
        \\    if (result) |position| {
        \\        result = start + 1;
        \\        assert(position > 0);
        \\    }
        \\    return result;
        \\}
        \\
    );
}
