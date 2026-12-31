const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const no_mutable_globals = @import("no_mutable_globals.zig");
const testing = @import("../testing.zig");
const Language = scylla.Language;

const Case = struct {
    anchors: []const [2]u32,
    language: Language,
    source: []const u8,
};

fn expect_cases(cases: []const Case) !void {
    assert(cases.len > 0);

    for (cases) |case| {
        assert(case.source.len > 0);

        errdefer std.debug.print("{s}\n", .{case.source});

        try testing.expect_anchors(no_mutable_globals, case.language, case.source, case.anchors);
    }
}

test "a readonly element type is judged by its type arguments" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\const g1 = <const>["a"];
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\const g = <const>(["a"]);
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\export const g2 = <const>["a"];
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\const g3 = <const>{ a: 1 };
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\const g4 = (<const>["a"]);
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\const g5 = <const>{ list: [1, 2] };
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\const g = <readonly number[]>[1, 2];
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\const g = <readonly [number, number]>[1, 2];
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\const g = <ReadonlyArray<number>>[1, 2];
            ,
        },
        .{
            .anchors = &.{},
            .language = .typescript,
            .source =
            \\const g = [1] as const;
            ,
        },
        .{
            .anchors = &.{.{ 1, 1 }},
            .language = .typescript,
            .source =
            \\const g = <number[]>[1, 2];
            ,
        },
        .{
            .anchors = &.{.{ 1, 1 }},
            .language = .typescript,
            .source =
            \\const g = <any>[1, 2];
            ,
        },
        .{
            .anchors = &.{.{ 1, 1 }},
            .language = .typescript,
            .source =
            \\const g = <Array<number>>[1, 2];
            ,
        },
        .{
            .anchors = &.{.{ 1, 1 }},
            .language = .typescript,
            .source =
            \\const g = <number[]><const>[1, 2];
            ,
        },
        .{
            .anchors = &.{.{ 1, 1 }},
            .language = .typescript,
            .source =
            \\const g = [1, 2];
            ,
        },
    });
}

test "a host object reached through an alias is a global and a local of its name is not" {
    try expect_cases(&.{
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\const host = other;
            \\host.aliased = 1;
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\const g = globalThis;
            \\const x = g.y;
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\import window from "./w.js";
            \\window.x = 1;
            ,
        },
        .{
            .anchors = &.{.{ 2, 1 }},
            .language = .javascript,
            .source =
            \\import window from "global/window";
            \\window.x = 1;
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\import { globalThis } from "./g.js";
            \\globalThis.a = 1;
            \\Reflect.set(globalThis, "b", 2);
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\const window = Object.freeze({});
            \\window.a = 1;
            \\Object.assign(window, { b: 1, c: 2 });
            ,
        },
        .{
            .anchors = &.{ .{ 2, 1 }, .{ 3, 15 } },
            .language = .javascript,
            .source =
            \\const root = require("../internals/global");
            \\root.a = 1;
            \\Object.assign(root, { b: 1 });
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\const g = globalThis.location;
            \\g.x = 1;
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\const g = globalThis;
            \\function f() {
            \\    g.x = 1;
            \\}
            ,
        },
        .{
            .anchors = &.{},
            .language = .javascript,
            .source =
            \\{
            \\    const window = make();
            \\    window.x = 1;
            \\}
            ,
        },
        .{
            .anchors = &.{.{ 2, 1 }},
            .language = .javascript,
            .source =
            \\const host = globalThis;
            \\host.aliased = 1;
            ,
        },
        .{
            .anchors = &.{.{ 1, 15 }},
            .language = .javascript,
            .source =
            \\Object.assign(globalThis.window, { a: 1 });
            ,
        },
        .{
            .anchors = &.{.{ 2, 13 }},
            .language = .javascript,
            .source =
            \\const g = globalThis;
            \\Reflect.set(g, "a", 1);
            ,
        },
        .{
            .anchors = &.{.{ 2, 1 }},
            .language = .javascript,
            .source =
            \\const w = window;
            \\w["x"] = 1;
            ,
        },
        .{
            .anchors = &.{.{ 2, 1 }},
            .language = .javascript,
            .source =
            \\const w = window;
            \\w.count++;
            ,
        },
        .{
            .anchors = &.{.{ 2, 15 }},
            .language = .javascript,
            .source =
            \\const g = globalThis;
            \\Object.assign(g, { a: 1 });
            ,
        },
        .{
            .anchors = &.{.{ 1, 1 }},
            .language = .javascript,
            .source =
            \\globalThis.window.counter = 1;
            ,
        },
        .{
            .anchors = &.{.{ 1, 1 }},
            .language = .typescript,
            .source =
            \\globalThis.globalThis.y = 1;
            ,
        },
        .{
            .anchors = &.{.{ 2, 1 }},
            .language = .typescript,
            .source =
            \\const g = globalThis as any;
            \\g.y = 1;
            ,
        },
        .{
            .anchors = &.{.{ 3, 1 }},
            .language = .javascript,
            .source =
            \\const g = globalThis;
            \\const h = g;
            \\h.y = 1;
            ,
        },
        .{
            .anchors = &.{.{ 1, 1 }},
            .language = .javascript,
            .source =
            \\globalThis.x = 1;
            ,
        },
    });
}

test "a rust static resolves its type's path to the module that declares it" {
    const source =
        \\use std::sync::Mutex;
        \\
        \\mod locked {
        \\    pub type Shared = std::sync::Mutex<u8>;
        \\    pub mod deep {
        \\        pub type Plain = crate::plain::Shared;
        \\        pub struct Held {
        \\            pub value: super::Shared,
        \\        }
        \\    }
        \\    pub struct Slot {
        \\        pub value: std::sync::atomic::AtomicU8,
        \\    }
        \\}
        \\
        \\mod plain {
        \\    pub type Shared = u8;
        \\    pub mod deep {
        \\        pub type Locked = crate::locked::Shared;
        \\        pub struct Held {
        \\            pub value: super::Shared,
        \\        }
        \\    }
        \\    pub struct Slot {
        \\        pub value: u8,
        \\    }
        \\}
        \\
        \\static A: locked::Shared = Mutex::new(0);
        \\static B: plain::Shared = 0;
        \\static C: self::locked::Shared = Mutex::new(0);
        \\static D: crate::plain::Shared = 0;
        \\static E: locked::deep::Plain = 0;
        \\static F: plain::deep::Locked = Mutex::new(0);
        \\static G: locked::deep::Held = locked::deep::Held { value: Mutex::new(0) };
        \\static H: plain::deep::Held = plain::deep::Held { value: 0 };
        \\static I: plain::Slot = plain::Slot { value: 0 };
        \\static J: ::std::sync::Mutex<u8> = Mutex::new(0);
        \\
        \\mod child {
        \\    static K: super::plain::Shared = 0;
        \\    static L: super::locked::Shared = std::sync::Mutex::new(0);
        \\}
        \\
        \\fn main() {}
        \\
    ;

    try testing.expect_anchors(no_mutable_globals, .rust, source, &.{
        .{ 29, 1 },
        .{ 31, 1 },
        .{ 34, 1 },
        .{ 35, 1 },
        .{ 38, 1 },
        .{ 42, 5 },
    });
}

test "a rust static takes the declaration of its type nearest to it" {
    const source =
        \\use std::sync::atomic::AtomicU8;
        \\use std::sync::Mutex;
        \\
        \\type Slot = Mutex<u8>;
        \\type Later = AtomicU8;
        \\
        \\pub fn shadowed() -> u8 {
        \\    type Slot = u8;
        \\    static A: Slot = 0;
        \\    fn inner() -> u8 {
        \\        static B: Slot = 0;
        \\        B
        \\    }
        \\    {
        \\        type Slot = AtomicU8;
        \\        static C: Slot = AtomicU8::new(0);
        \\    }
        \\    A + inner()
        \\}
        \\
        \\pub fn outer() {
        \\    static D: Slot = Mutex::new(0);
        \\}
        \\
        \\pub fn hoisted() -> u8 {
        \\    static E: Later = 0;
        \\    type Later = u8;
        \\    E
        \\}
        \\
        \\static F: Later = AtomicU8::new(1);
        \\
        \\struct Generic<Slot> {
        \\    value: Slot,
        \\}
        \\static G: Generic<u8> = Generic { value: 0 };
        \\
        \\trait Carrier {
        \\    type Output;
        \\}
        \\impl Carrier for u8 {
        \\    type Output = Mutex<u8>;
        \\}
        \\struct Output(u8);
        \\static H: Output = Output(0);
        \\
        \\fn main() {}
        \\
    ;

    try testing.expect_anchors(no_mutable_globals, .rust, source, &.{
        .{ 16, 9 },
        .{ 22, 5 },
        .{ 31, 1 },
    });
}

test "a rust static follows the import that names its type" {
    const source =
        \\mod first {
        \\    pub use self::second::Shared;
        \\    pub use self::third::*;
        \\    mod second {
        \\        pub type Shared = std::sync::Mutex<u8>;
        \\    }
        \\    mod third {
        \\        pub type Lock = std::sync::RwLock<u8>;
        \\        pub type Other = u8;
        \\        type Hidden = std::sync::Mutex<u8>;
        \\    }
        \\    pub mod fourth {
        \\        pub type Hidden = u8;
        \\    }
        \\}
        \\
        \\use first::fourth::*;
        \\use first::{self as named, Other as Shared, *};
        \\use std::sync::atomic::*;
        \\use std::sync::{Mutex as Guard, OnceLock};
        \\
        \\static A: Shared = 0;
        \\static B: named::Shared = Guard::new(0);
        \\static C: Lock = std::sync::RwLock::new(0);
        \\static D: Hidden = 0;
        \\static E: Guard<u8> = Guard::new(0);
        \\static F: AtomicU8 = AtomicU8::new(0);
        \\static G: OnceLock<Shared> = OnceLock::new();
        \\static H: OnceLock<named::Shared> = OnceLock::new();
        \\
        \\pub fn block() -> u8 {
        \\    use first::Other as Lock;
        \\    static I: Lock = 0;
        \\    I
        \\}
        \\
        \\mod tests {
        \\    use super::*;
        \\    static J: Shared = 0;
        \\    static K: Lock = std::sync::RwLock::new(0);
        \\}
        \\
        \\fn main() {}
        \\
    ;

    try testing.expect_anchors(no_mutable_globals, .rust, source, &.{
        .{ 23, 1 },
        .{ 24, 1 },
        .{ 26, 1 },
        .{ 27, 1 },
        .{ 29, 1 },
        .{ 40, 5 },
    });
}

test "a rust static of a local type is judged by the types of its fields" {
    const source =
        \\use std::sync::atomic::AtomicU8;
        \\use std::sync::Mutex;
        \\
        \\#[derive(Clone, Copy)]
        \\enum Cell {
        \\    Empty,
        \\}
        \\static A: [Cell; 2] = [Cell::Empty; 2];
        \\
        \\struct RefCell {
        \\    value: u8,
        \\}
        \\static B: RefCell = RefCell { value: 0 };
        \\
        \\struct AtomicPair {
        \\    left: AtomicU8,
        \\}
        \\static C: AtomicPair = AtomicPair { left: AtomicU8::new(0) };
        \\
        \\/// A record that a Mutex once guarded.
        \\struct Documented {
        \\    /// It was a Mutex<u8> before.
        \\    #[doc = "Mutex"]
        \\    #[cfg(not(Mutex))]
        \\    value: u8,
        \\}
        \\static D: Documented = Documented { value: 0 };
        \\
        \\impl Documented {
        \\    fn copied(&self) -> Mutex<u8> {
        \\        Mutex::new(self.value)
        \\    }
        \\}
        \\
        \\struct Tuple(pub u8, pub(crate) Mutex<u8>);
        \\static E: Tuple = Tuple(0, Mutex::new(0));
        \\
        \\struct Bounded<T: Into<Mutex<u8>>> {
        \\    value: std::marker::PhantomData<T>,
        \\}
        \\static F: Bounded<Mutex<u8>> = Bounded { value: std::marker::PhantomData };
        \\static G: Bounded<u8> = Bounded { value: std::marker::PhantomData };
        \\
        \\type Tight<T>=Mutex<Vec<T>>;
        \\static H: Option<Tight<u8>>= None;
        \\
        \\fn main() {}
        \\
    ;

    try testing.expect_anchors(no_mutable_globals, .rust, source, &.{
        .{ 18, 1 },
        .{ 36, 1 },
        .{ 41, 1 },
        .{ 45, 1 },
    });
}

test "a rust static in a macro resolves its type as one outside does" {
    const source =
        \\use std::sync::atomic::AtomicBool;
        \\use std::sync::Mutex;
        \\
        \\type Slot = Mutex<u8>;
        \\type Plain = u8;
        \\
        \\thread_local! {
        \\    static A: Slot = const { Mutex::new(0) };
        \\    static B: Plain = const { 0 };
        \\}
        \\
        \\macro_rules! first {
        \\    ({ $($token:tt)* } { $($other:tt)* }) => { $($token)* };
        \\}
        \\
        \\first! {
        \\    {
        \\        type Branch = std::sync::Mutex<u8>;
        \\        struct Held { value: Branch }
        \\        static C: Branch = std::sync::Mutex::new(0);
        \\        static D: Held = Held { value: std::sync::Mutex::new(0) };
        \\    }
        \\    {
        \\        type Branch = u8;
        \\        static C: Branch = 0;
        \\    }
        \\}
        \\
        \\static E: Held = Held { value: std::sync::Mutex::new(0) };
        \\
        \\pub mod shown;
        \\pub struct Flag(pub AtomicBool);
        \\pub struct Kept(pub bool);
        \\
        \\macro_rules! lazy {
        \\    ($Mutex:ty, static ref $name:ident : $kind:ty = $value:expr;) => {
        \\        static $name: $kind = $value;
        \\        static FIRST: $Mutex = 0;
        \\        static SECOND: $crate::Flag = $crate::Flag(AtomicBool::new(false));
        \\        static THIRD: $crate::shown::Flag = $crate::shown::Flag(AtomicBool::new(false));
        \\        static FOURTH: $crate::Kept = $crate::Kept(false);
        \\    };
        \\}
        \\
        \\pub fn declared() {
        \\    lazy! { u8, static ref HELD: Mutex<u8> = Mutex::new(0); }
        \\}
        \\
        \\fn main() {}
        \\
    ;

    try testing.expect_anchors(no_mutable_globals, .rust, source, &.{
        .{ 8, 5 },
        .{ 20, 9 },
        .{ 21, 9 },
        .{ 29, 1 },
        .{ 39, 9 },
        .{ 40, 9 },
        .{ 46, 17 },
    });
}
