const snake_case_names = @import("snake_case_names.zig");
const testing = @import("../testing.zig");

test "a rust pattern that names a const is a use, and the rename of the const reaches it" {
    const source =
        \\const low_limit: u32 = 1;
        \\const topLimit: u32 = 9;
        \\const itemCount: usize = 3;
        \\
        \\pub struct Options {
        \\    pub low_limit: u32,
        \\    pub other: u32,
        \\}
        \\
        \\pub struct Buffer<const N: usize> {
        \\    pub held: [u32; N],
        \\}
        \\
        \\pub fn arms(x: u32) -> u32 {
        \\    match x {
        \\        low_limit => low_limit + 1,
        \\        topLimit if topLimit > 3 => topLimit,
        \\        theOther => theOther + 100,
        \\    }
        \\}
        \\
        \\pub fn ranges(x: u32) -> u32 {
        \\    match x {
        \\        low_limit..=topLimit => 1,
        \\        ..low_limit => 2,
        \\        _ => 3,
        \\    }
        \\}
        \\
        \\pub fn nested(x: (u32, Option<&u32>)) -> u32 {
        \\    match x {
        \\        (low_limit | topLimit, None) => 1,
        \\        (_, Some(&low_limit)) => 2,
        \\        (anyValue @ (low_limit | topLimit), _) => anyValue,
        \\        _ => 3,
        \\    }
        \\}
        \\
        \\pub fn fields(options: Options) -> u32 {
        \\    match options {
        \\        Options { low_limit, other: 3 } => low_limit,
        \\        Options { other: low_limit, .. } => low_limit + 10,
        \\        _ => 0,
        \\    }
        \\}
        \\
        \\pub fn refutable(x: &[u32]) -> u32 {
        \\    if let [low_limit, .., topLimit] = x {
        \\        return 1;
        \\    }
        \\    let Some(&low_limit) = x.first() else {
        \\        return 2;
        \\    };
        \\    match x.len() {
        \\        itemCount => 3,
        \\        _ => 4,
        \\    }
        \\}
        \\
        \\pub fn local(x: u32) -> u32 {
        \\    const high_limit: u32 = 9;
        \\    if let high_limit = x {
        \\        return high_limit;
        \\    }
        \\    1
        \\}
        \\
        \\pub fn arguments() -> Buffer<itemCount> {
        \\    Buffer::<{ itemCount }> { held: [low_limit; itemCount] }
        \\}
        \\
    ;

    try testing.expect_anchors(snake_case_names, .rust, source, &.{
        .{ 1, 7 },
        .{ 2, 7 },
        .{ 3, 7 },
        .{ 18, 9 },
        .{ 34, 10 },
        .{ 61, 11 },
    });
}

test "a rust const parameter follows screaming snake case and renames inside its item" {
    const source =
        \\pub fn camel<const maxLen: usize>() -> usize {
        \\    maxLen
        \\}
        \\
        \\pub struct Buffer<T, const maxLen: usize> {
        \\    pub held: [T; maxLen],
        \\}
        \\
        \\impl<T: Copy, const slot_count: usize> Buffer<T, slot_count> {
        \\    pub const COUNT: usize = slot_count;
        \\
        \\    pub fn count(&self) -> usize {
        \\        slot_count + self.held.len()
        \\    }
        \\}
        \\
        \\pub trait Holds<const slotCount: usize> {
        \\    fn slots(&self) -> usize {
        \\        slotCount
        \\    }
        \\}
        \\
        \\pub enum Which<const N: usize, const max_len: usize> {
        \\    One([u8; N]),
        \\    Two([u8; max_len]),
        \\}
        \\
        \\pub type Alias<const maxLen: usize> = [u8; maxLen];
        \\
        \\pub fn outer<const stepSize: usize>(values: [u8; stepSize]) -> usize {
        \\    let closure = |x: usize| x + stepSize;
        \\    closure(values.len())
        \\}
        \\
        \\pub fn screaming<const MAX_LEN: usize, const N: usize>() -> usize {
        \\    MAX_LEN + N
        \\}
        \\
    ;

    try testing.expect_anchors(snake_case_names, .rust, source, &.{
        .{ 1, 20 },
        .{ 5, 28 },
        .{ 9, 21 },
        .{ 17, 23 },
        .{ 23, 38 },
        .{ 28, 22 },
        .{ 30, 20 },
    });
}

test "a rust pattern that names a unit struct or a variant in scope declares nothing" {
    const source =
        \\#[derive(Clone, Copy, PartialEq)]
        \\pub enum Kind {
        \\    firstOne,
        \\    secondOne(u32),
        \\}
        \\
        \\#[derive(Clone, Copy)]
        \\pub struct plainMark;
        \\
        \\pub mod outside {
        \\    pub enum Mode {
        \\        fastMode,
        \\        slowMode,
        \\    }
        \\
        \\    pub use Mode::*;
        \\}
        \\
        \\pub fn starred(kind: Kind) -> u32 {
        \\    use Kind::*;
        \\    match kind {
        \\        firstOne => 1,
        \\        secondOne(innerSize) => innerSize,
        \\    }
        \\}
        \\
        \\pub fn renamed(kind: Kind) -> u32 {
        \\    use Kind::firstOne as openingOne;
        \\    match kind {
        \\        openingOne => 1,
        \\        otherOne => u32::from(otherOne == Kind::secondOne(2)),
        \\    }
        \\}
        \\
        \\pub fn through(mode: outside::Mode) -> u32 {
        \\    use outside::*;
        \\    match mode {
        \\        fastMode => 1,
        \\        slowMode => 2,
        \\    }
        \\}
        \\
        \\pub fn units(plainMark: plainMark) -> u32 {
        \\    let plainMark = plainMark;
        \\    3
        \\}
        \\
        \\pub fn plain(plainValue: u32) -> u32 {
        \\    plainValue
        \\}
        \\
    ;

    try testing.expect_anchors(snake_case_names, .rust, source, &.{
        .{ 23, 19 },
        .{ 31, 9 },
        .{ 48, 14 },
    });
}

test "a rust pattern resolves the way a name does, through blocks, modules, and imports" {
    const source =
        \\const rootLimit: u32 = 1;
        \\
        \\pub mod starred {
        \\    use super::*;
        \\
        \\    pub fn one(x: u32) -> u32 {
        \\        match x {
        \\            rootLimit => rootLimit,
        \\            _ => 2,
        \\        }
        \\    }
        \\}
        \\
        \\pub mod closed {
        \\    pub fn two(x: Option<u32>) -> u32 {
        \\        match x {
        \\            Some(rootLimit) => rootLimit,
        \\            None => 2,
        \\        }
        \\    }
        \\}
        \\
        \\pub fn three(x: u32) -> u32 {
        \\    {
        \\        const blockLimit: u32 = 9;
        \\        if x == blockLimit {
        \\            return 1;
        \\        }
        \\    }
        \\    match x {
        \\        blockLimit => blockLimit,
        \\    }
        \\}
        \\
        \\pub fn four(x: u32) -> u32 {
        \\    fn rootLimit() -> u32 {
        \\        3
        \\    }
        \\    let held = rootLimit();
        \\    match x {
        \\        rootLimit => rootLimit + held,
        \\    }
        \\}
        \\
        \\pub fn five(x: f64) -> u32 {
        \\    use std::f64::consts::PI as circleRatio;
        \\    match x {
        \\        circleRatio => 1,
        \\        _ => 2,
        \\    }
        \\}
        \\
        \\pub fn six() -> u32 {
        \\    use std::cmp::max as largerOf;
        \\    let largerOf = largerOf(1, 2);
        \\    largerOf
        \\}
        \\
    ;

    try testing.expect_anchors(snake_case_names, .rust, source, &.{
        .{ 1, 7 },
        .{ 17, 18 },
        .{ 25, 15 },
        .{ 31, 9 },
        .{ 36, 8 },
        .{ 41, 9 },
        .{ 55, 9 },
    });
}

test "a rust rename is withheld where a use escapes the binding table or the new name is taken" {
    const source =
        \\const inMacro: u32 = 1;
        \\const inPattern: u32 = 2;
        \\const inAttribute: u32 = 3;
        \\const takenName: u32 = 4;
        \\const TAKEN_NAME: u32 = 5;
        \\const r#rawName: u32 = 6;
        \\const r#RAW: u32 = 7;
        \\
        \\#[unsafe(no_mangle)]
        \\static exportedCount: u32 = 8;
        \\
        \\#[unsafe(no_mangle)]
        \\extern "C" fn exportedCall() -> u32 {
        \\    exportedCount
        \\}
        \\
        \\fn Move() -> u32 {
        \\    9
        \\}
        \\
        \\#[cfg_attr(any(), custom(default = inAttribute))]
        \\pub fn sum() -> u32 {
        \\    println!("{inMacro}");
        \\    inAttribute + takenName + TAKEN_NAME + r#rawName + r#RAW + exportedCall() + Move()
        \\}
        \\
        \\pub fn matched(x: u32) -> bool {
        \\    matches!(x, inPattern)
        \\}
        \\
        \\pub fn shown<const innerLen: usize>() -> usize {
        \\    println!("{innerLen}");
        \\    innerLen
        \\}
        \\
        \\pub fn chosen(newName: u32) -> u32 {
        \\    println!("{new_name}", new_name = 3);
        \\    newName
        \\}
        \\
    ;

    try testing.expect_anchors(snake_case_names, .rust, source, &.{
        .{ 1, 7 },
        .{ 2, 7 },
        .{ 3, 7 },
        .{ 4, 7 },
        .{ 6, 7 },
        .{ 10, 8 },
        .{ 13, 15 },
        .{ 17, 4 },
        .{ 31, 20 },
        .{ 36, 15 },
    });
}

test "a rust pattern may name an imported constant, and a let pattern cannot" {
    const source =
        \\use crate::limits::{lowLimit, maxCall};
        \\use std::ptr;
        \\
        \\pub fn one(x: u32) -> u32 {
        \\    match x {
        \\        lowLimit => 1,
        \\        _ => 2,
        \\    }
        \\}
        \\
        \\pub fn two(x: Option<u32>) -> u32 {
        \\    if let Some(maxCall) = x {
        \\        1
        \\    } else {
        \\        2
        \\    }
        \\}
        \\
        \\pub fn three(x: u32) -> u32 {
        \\    let lowLimit = x;
        \\    lowLimit
        \\}
        \\
        \\pub fn four(theOption: Option<u32>) -> u32 {
        \\    match theOption {
        \\        Some(ptr) => ptr,
        \\        None => 1,
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(snake_case_names, .rust, source, &.{ .{ 20, 9 }, .{ 24, 13 } });
}

test "a name in a rust extern block belongs to the linker and its parameters do not" {
    const source =
        \\extern "C" {
        \\    pub fn camelCase(firstArg: u32) -> u32;
        \\    static mut fooBar: u32;
        \\    pub static bazQux: u32;
        \\}
        \\
        \\mod inner {
        \\    unsafe extern "C" {
        \\        pub safe fn otherCase(value: extern "C" fn(argName: u32));
        \\        #[link_name = "x"]
        \\        fn withAttribute();
        \\    }
        \\
        \\    pub fn plainCase() {}
        \\}
        \\
        \\pub fn outer() {
        \\    extern "C" {
        \\        fn nestedCase();
        \\    }
        \\
        \\    let localCase = 1;
        \\    unsafe { nestedCase() };
        \\    let _ = localCase;
        \\}
        \\
    ;

    try testing.expect_anchors(snake_case_names, .rust, source, &.{
        .{ 2, 22 },
        .{ 14, 12 },
        .{ 22, 9 },
        .{ 9, 52 },
    });
}

test "the rename of a rust const reaches the patterns that name it" {
    const source =
        \\const low_limit: u32 = 1;
        \\const topLimit: u32 = 9;
        \\const itemCount: usize = 3;
        \\
        \\pub struct Options {
        \\    pub low_limit: u32,
        \\    pub other: u32,
        \\}
        \\
        \\pub struct Buffer<const N: usize> {
        \\    pub held: [u32; N],
        \\}
        \\
        \\pub fn arms(x: u32) -> u32 {
        \\    match x {
        \\        low_limit => low_limit + 1,
        \\        topLimit if topLimit > 3 => topLimit,
        \\        theOther => theOther + 100,
        \\    }
        \\}
        \\
        \\pub fn ranges(x: u32) -> u32 {
        \\    match x {
        \\        low_limit..=topLimit => 1,
        \\        ..low_limit => 2,
        \\        _ => 3,
        \\    }
        \\}
        \\
        \\pub fn nested(x: (u32, Option<&u32>)) -> u32 {
        \\    match x {
        \\        (low_limit | topLimit, None) => 1,
        \\        (_, Some(&low_limit)) => 2,
        \\        (anyValue @ (low_limit | topLimit), _) => anyValue,
        \\        _ => 3,
        \\    }
        \\}
        \\
        \\pub fn fields(options: Options) -> u32 {
        \\    match options {
        \\        Options { low_limit, other: 3 } => low_limit,
        \\        Options { other: low_limit, .. } => low_limit + 10,
        \\        _ => 0,
        \\    }
        \\}
        \\
        \\pub fn refutable(x: &[u32]) -> u32 {
        \\    if let [low_limit, .., topLimit] = x {
        \\        return 1;
        \\    }
        \\    let Some(&low_limit) = x.first() else {
        \\        return 2;
        \\    };
        \\    match x.len() {
        \\        itemCount => 3,
        \\        _ => 4,
        \\    }
        \\}
        \\
        \\pub fn local(x: u32) -> u32 {
        \\    const high_limit: u32 = 9;
        \\    if let high_limit = x {
        \\        return high_limit;
        \\    }
        \\    1
        \\}
        \\
        \\pub fn arguments() -> Buffer<itemCount> {
        \\    Buffer::<{ itemCount }> { held: [low_limit; itemCount] }
        \\}
        \\
    ;

    const expected =
        \\const LOW_LIMIT: u32 = 1;
        \\const TOP_LIMIT: u32 = 9;
        \\const ITEM_COUNT: usize = 3;
        \\
        \\pub struct Options {
        \\    pub low_limit: u32,
        \\    pub other: u32,
        \\}
        \\
        \\pub struct Buffer<const N: usize> {
        \\    pub held: [u32; N],
        \\}
        \\
        \\pub fn arms(x: u32) -> u32 {
        \\    match x {
        \\        LOW_LIMIT => LOW_LIMIT + 1,
        \\        TOP_LIMIT if TOP_LIMIT > 3 => TOP_LIMIT,
        \\        the_other => the_other + 100,
        \\    }
        \\}
        \\
        \\pub fn ranges(x: u32) -> u32 {
        \\    match x {
        \\        LOW_LIMIT..=TOP_LIMIT => 1,
        \\        ..LOW_LIMIT => 2,
        \\        _ => 3,
        \\    }
        \\}
        \\
        \\pub fn nested(x: (u32, Option<&u32>)) -> u32 {
        \\    match x {
        \\        (LOW_LIMIT | TOP_LIMIT, None) => 1,
        \\        (_, Some(&LOW_LIMIT)) => 2,
        \\        (any_value @ (LOW_LIMIT | TOP_LIMIT), _) => any_value,
        \\        _ => 3,
        \\    }
        \\}
        \\
        \\pub fn fields(options: Options) -> u32 {
        \\    match options {
        \\        Options { low_limit: LOW_LIMIT, other: 3 } => LOW_LIMIT,
        \\        Options { other: LOW_LIMIT, .. } => LOW_LIMIT + 10,
        \\        _ => 0,
        \\    }
        \\}
        \\
        \\pub fn refutable(x: &[u32]) -> u32 {
        \\    if let [LOW_LIMIT, .., TOP_LIMIT] = x {
        \\        return 1;
        \\    }
        \\    let Some(&LOW_LIMIT) = x.first() else {
        \\        return 2;
        \\    };
        \\    match x.len() {
        \\        ITEM_COUNT => 3,
        \\        _ => 4,
        \\    }
        \\}
        \\
        \\pub fn local(x: u32) -> u32 {
        \\    const HIGH_LIMIT: u32 = 9;
        \\    if let HIGH_LIMIT = x {
        \\        return HIGH_LIMIT;
        \\    }
        \\    1
        \\}
        \\
        \\pub fn arguments() -> Buffer<ITEM_COUNT> {
        \\    Buffer::<{ ITEM_COUNT }> { held: [LOW_LIMIT; ITEM_COUNT] }
        \\}
        \\
    ;

    try testing.expect_fixed(
        snake_case_names,
        .rust,
        &.{ .expected = expected, .source = source },
        .unsafe,
    );
}

test "the rename of a rust const parameter stays inside its item" {
    const source =
        \\pub fn camel<const maxLen: usize>() -> usize {
        \\    maxLen
        \\}
        \\
        \\pub struct Buffer<T, const maxLen: usize> {
        \\    pub held: [T; maxLen],
        \\}
        \\
        \\impl<T: Copy, const slot_count: usize> Buffer<T, slot_count> {
        \\    pub const COUNT: usize = slot_count;
        \\
        \\    pub fn count(&self) -> usize {
        \\        slot_count + self.held.len()
        \\    }
        \\}
        \\
        \\pub trait Holds<const slotCount: usize> {
        \\    fn slots(&self) -> usize {
        \\        slotCount
        \\    }
        \\}
        \\
        \\pub enum Which<const N: usize, const max_len: usize> {
        \\    One([u8; N]),
        \\    Two([u8; max_len]),
        \\}
        \\
        \\pub type Alias<const maxLen: usize> = [u8; maxLen];
        \\
        \\pub fn outer<const stepSize: usize>(values: [u8; stepSize]) -> usize {
        \\    let closure = |x: usize| x + stepSize;
        \\    closure(values.len())
        \\}
        \\
        \\pub fn screaming<const MAX_LEN: usize, const N: usize>() -> usize {
        \\    MAX_LEN + N
        \\}
        \\
    ;

    const expected =
        \\pub fn camel<const MAX_LEN: usize>() -> usize {
        \\    MAX_LEN
        \\}
        \\
        \\pub struct Buffer<T, const MAX_LEN: usize> {
        \\    pub held: [T; MAX_LEN],
        \\}
        \\
        \\impl<T: Copy, const SLOT_COUNT: usize> Buffer<T, SLOT_COUNT> {
        \\    pub const COUNT: usize = SLOT_COUNT;
        \\
        \\    pub fn count(&self) -> usize {
        \\        SLOT_COUNT + self.held.len()
        \\    }
        \\}
        \\
        \\pub trait Holds<const SLOT_COUNT: usize> {
        \\    fn slots(&self) -> usize {
        \\        SLOT_COUNT
        \\    }
        \\}
        \\
        \\pub enum Which<const N: usize, const MAX_LEN: usize> {
        \\    One([u8; N]),
        \\    Two([u8; MAX_LEN]),
        \\}
        \\
        \\pub type Alias<const MAX_LEN: usize> = [u8; MAX_LEN];
        \\
        \\pub fn outer<const STEP_SIZE: usize>(values: [u8; STEP_SIZE]) -> usize {
        \\    let closure = |x: usize| x + STEP_SIZE;
        \\    closure(values.len())
        \\}
        \\
        \\pub fn screaming<const MAX_LEN: usize, const N: usize>() -> usize {
        \\    MAX_LEN + N
        \\}
        \\
    ;

    try testing.expect_fixed(
        snake_case_names,
        .rust,
        &.{ .expected = expected, .source = source },
        .unsafe,
    );
}

test "a rust variant keeps its name when the binding beside it is renamed" {
    const source =
        \\#[derive(Clone, Copy, PartialEq)]
        \\pub enum Kind {
        \\    firstOne,
        \\    secondOne(u32),
        \\}
        \\
        \\#[derive(Clone, Copy)]
        \\pub struct plainMark;
        \\
        \\pub mod outside {
        \\    pub enum Mode {
        \\        fastMode,
        \\        slowMode,
        \\    }
        \\
        \\    pub use Mode::*;
        \\}
        \\
        \\pub fn starred(kind: Kind) -> u32 {
        \\    use Kind::*;
        \\    match kind {
        \\        firstOne => 1,
        \\        secondOne(innerSize) => innerSize,
        \\    }
        \\}
        \\
        \\pub fn renamed(kind: Kind) -> u32 {
        \\    use Kind::firstOne as openingOne;
        \\    match kind {
        \\        openingOne => 1,
        \\        otherOne => u32::from(otherOne == Kind::secondOne(2)),
        \\    }
        \\}
        \\
        \\pub fn through(mode: outside::Mode) -> u32 {
        \\    use outside::*;
        \\    match mode {
        \\        fastMode => 1,
        \\        slowMode => 2,
        \\    }
        \\}
        \\
        \\pub fn units(plainMark: plainMark) -> u32 {
        \\    let plainMark = plainMark;
        \\    3
        \\}
        \\
        \\pub fn plain(plainValue: u32) -> u32 {
        \\    plainValue
        \\}
        \\
    ;

    const expected =
        \\#[derive(Clone, Copy, PartialEq)]
        \\pub enum Kind {
        \\    firstOne,
        \\    secondOne(u32),
        \\}
        \\
        \\#[derive(Clone, Copy)]
        \\pub struct plainMark;
        \\
        \\pub mod outside {
        \\    pub enum Mode {
        \\        fastMode,
        \\        slowMode,
        \\    }
        \\
        \\    pub use Mode::*;
        \\}
        \\
        \\pub fn starred(kind: Kind) -> u32 {
        \\    use Kind::*;
        \\    match kind {
        \\        firstOne => 1,
        \\        secondOne(inner_size) => inner_size,
        \\    }
        \\}
        \\
        \\pub fn renamed(kind: Kind) -> u32 {
        \\    use Kind::firstOne as openingOne;
        \\    match kind {
        \\        openingOne => 1,
        \\        other_one => u32::from(other_one == Kind::secondOne(2)),
        \\    }
        \\}
        \\
        \\pub fn through(mode: outside::Mode) -> u32 {
        \\    use outside::*;
        \\    match mode {
        \\        fastMode => 1,
        \\        slowMode => 2,
        \\    }
        \\}
        \\
        \\pub fn units(plainMark: plainMark) -> u32 {
        \\    let plainMark = plainMark;
        \\    3
        \\}
        \\
        \\pub fn plain(plain_value: u32) -> u32 {
        \\    plain_value
        \\}
        \\
    ;

    try testing.expect_fixed(
        snake_case_names,
        .rust,
        &.{ .expected = expected, .source = source },
        .unsafe,
    );
}

test "a rust rename follows blocks, modules, and globs" {
    const source =
        \\const rootLimit: u32 = 1;
        \\
        \\pub mod starred {
        \\    use super::*;
        \\
        \\    pub fn one(x: u32) -> u32 {
        \\        match x {
        \\            rootLimit => rootLimit,
        \\            _ => 2,
        \\        }
        \\    }
        \\}
        \\
        \\pub mod closed {
        \\    pub fn two(x: Option<u32>) -> u32 {
        \\        match x {
        \\            Some(rootLimit) => rootLimit,
        \\            None => 2,
        \\        }
        \\    }
        \\}
        \\
        \\pub fn three(x: u32) -> u32 {
        \\    {
        \\        const blockLimit: u32 = 9;
        \\        if x == blockLimit {
        \\            return 1;
        \\        }
        \\    }
        \\    match x {
        \\        blockLimit => blockLimit,
        \\    }
        \\}
        \\
        \\pub fn four(x: u32) -> u32 {
        \\    fn rootLimit() -> u32 {
        \\        3
        \\    }
        \\    let held = rootLimit();
        \\    match x {
        \\        rootLimit => rootLimit + held,
        \\    }
        \\}
        \\
        \\pub fn five(x: f64) -> u32 {
        \\    use std::f64::consts::PI as circleRatio;
        \\    match x {
        \\        circleRatio => 1,
        \\        _ => 2,
        \\    }
        \\}
        \\
        \\pub fn six() -> u32 {
        \\    use std::cmp::max as largerOf;
        \\    let largerOf = largerOf(1, 2);
        \\    largerOf
        \\}
        \\
    ;

    const expected =
        \\const ROOT_LIMIT: u32 = 1;
        \\
        \\pub mod starred {
        \\    use super::*;
        \\
        \\    pub fn one(x: u32) -> u32 {
        \\        match x {
        \\            ROOT_LIMIT => ROOT_LIMIT,
        \\            _ => 2,
        \\        }
        \\    }
        \\}
        \\
        \\pub mod closed {
        \\    pub fn two(x: Option<u32>) -> u32 {
        \\        match x {
        \\            Some(root_limit) => root_limit,
        \\            None => 2,
        \\        }
        \\    }
        \\}
        \\
        \\pub fn three(x: u32) -> u32 {
        \\    {
        \\        const BLOCK_LIMIT: u32 = 9;
        \\        if x == BLOCK_LIMIT {
        \\            return 1;
        \\        }
        \\    }
        \\    match x {
        \\        block_limit => block_limit,
        \\    }
        \\}
        \\
        \\pub fn four(x: u32) -> u32 {
        \\    fn root_limit() -> u32 {
        \\        3
        \\    }
        \\    let held = root_limit();
        \\    match x {
        \\        rootLimit => rootLimit + held,
        \\    }
        \\}
        \\
        \\pub fn five(x: f64) -> u32 {
        \\    use std::f64::consts::PI as circleRatio;
        \\    match x {
        \\        circleRatio => 1,
        \\        _ => 2,
        \\    }
        \\}
        \\
        \\pub fn six() -> u32 {
        \\    use std::cmp::max as largerOf;
        \\    let largerOf = largerOf(1, 2);
        \\    largerOf
        \\}
        \\
    ;

    try testing.expect_fixed(
        snake_case_names,
        .rust,
        &.{ .expected = expected, .source = source },
        .unsafe,
    );
}

test "a rust rename is not offered where a use escapes the binding table" {
    const source =
        \\const inMacro: u32 = 1;
        \\const inPattern: u32 = 2;
        \\const inAttribute: u32 = 3;
        \\const takenName: u32 = 4;
        \\const TAKEN_NAME: u32 = 5;
        \\const r#rawName: u32 = 6;
        \\const r#RAW: u32 = 7;
        \\
        \\#[unsafe(no_mangle)]
        \\static exportedCount: u32 = 8;
        \\
        \\#[unsafe(no_mangle)]
        \\extern "C" fn exportedCall() -> u32 {
        \\    exportedCount
        \\}
        \\
        \\fn Move() -> u32 {
        \\    9
        \\}
        \\
        \\#[cfg_attr(any(), custom(default = inAttribute))]
        \\pub fn sum() -> u32 {
        \\    println!("{inMacro}");
        \\    inAttribute + takenName + TAKEN_NAME + r#rawName + r#RAW + exportedCall() + Move()
        \\}
        \\
        \\pub fn matched(x: u32) -> bool {
        \\    matches!(x, inPattern)
        \\}
        \\
        \\pub fn shown<const innerLen: usize>() -> usize {
        \\    println!("{innerLen}");
        \\    innerLen
        \\}
        \\
        \\pub fn chosen(newName: u32) -> u32 {
        \\    println!("{new_name}", new_name = 3);
        \\    newName
        \\}
        \\
    ;

    try testing.expect_fixed(
        snake_case_names,
        .rust,
        &.{ .expected = source, .source = source },
        .unsafe,
    );
}

test "a rust let binding is renamed although an import shares its name" {
    const source =
        \\use crate::limits::{lowLimit, maxCall};
        \\use std::ptr;
        \\
        \\pub fn one(x: u32) -> u32 {
        \\    match x {
        \\        lowLimit => 1,
        \\        _ => 2,
        \\    }
        \\}
        \\
        \\pub fn two(x: Option<u32>) -> u32 {
        \\    if let Some(maxCall) = x {
        \\        1
        \\    } else {
        \\        2
        \\    }
        \\}
        \\
        \\pub fn three(x: u32) -> u32 {
        \\    let lowLimit = x;
        \\    lowLimit
        \\}
        \\
        \\pub fn four(theOption: Option<u32>) -> u32 {
        \\    match theOption {
        \\        Some(ptr) => ptr,
        \\        None => 1,
        \\    }
        \\}
        \\
    ;

    const expected =
        \\use crate::limits::{lowLimit, maxCall};
        \\use std::ptr;
        \\
        \\pub fn one(x: u32) -> u32 {
        \\    match x {
        \\        lowLimit => 1,
        \\        _ => 2,
        \\    }
        \\}
        \\
        \\pub fn two(x: Option<u32>) -> u32 {
        \\    if let Some(maxCall) = x {
        \\        1
        \\    } else {
        \\        2
        \\    }
        \\}
        \\
        \\pub fn three(x: u32) -> u32 {
        \\    let low_limit = x;
        \\    low_limit
        \\}
        \\
        \\pub fn four(the_option: Option<u32>) -> u32 {
        \\    match the_option {
        \\        Some(ptr) => ptr,
        \\        None => 1,
        \\    }
        \\}
        \\
    ;

    try testing.expect_fixed(
        snake_case_names,
        .rust,
        &.{ .expected = expected, .source = source },
        .unsafe,
    );
}

test "a rename beside a rust extern block leaves the names of the linker alone" {
    const source =
        \\extern "C" {
        \\    pub fn camelCase(firstArg: u32) -> u32;
        \\    static mut fooBar: u32;
        \\    pub static bazQux: u32;
        \\}
        \\
        \\mod inner {
        \\    unsafe extern "C" {
        \\        pub safe fn otherCase(value: extern "C" fn(argName: u32));
        \\        #[link_name = "x"]
        \\        fn withAttribute();
        \\    }
        \\
        \\    pub fn plainCase() {}
        \\}
        \\
        \\pub fn outer() {
        \\    extern "C" {
        \\        fn nestedCase();
        \\    }
        \\
        \\    let localCase = 1;
        \\    unsafe { nestedCase() };
        \\    let _ = localCase;
        \\}
        \\
    ;

    const expected =
        \\extern "C" {
        \\    pub fn camelCase(first_arg: u32) -> u32;
        \\    static mut fooBar: u32;
        \\    pub static bazQux: u32;
        \\}
        \\
        \\mod inner {
        \\    unsafe extern "C" {
        \\        pub safe fn otherCase(value: extern "C" fn(arg_name: u32));
        \\        #[link_name = "x"]
        \\        fn withAttribute();
        \\    }
        \\
        \\    pub fn plainCase() {}
        \\}
        \\
        \\pub fn outer() {
        \\    extern "C" {
        \\        fn nestedCase();
        \\    }
        \\
        \\    let local_case = 1;
        \\    unsafe { nestedCase() };
        \\    let _ = local_case;
        \\}
        \\
    ;

    try testing.expect_fixed(
        snake_case_names,
        .rust,
        &.{ .expected = expected, .source = source },
        .unsafe,
    );
}

test "TIGER-1889 a rust rename leaves a name alone that shares its hash slot" {
    const source =
        \\const limit: u32 = 1;
        \\const yacik: u32 = 2;
        \\
        \\fn run(size: u32) -> u32 {
        \\    match size {
        \\        limit => 1,
        \\        yacik => 2,
        \\        _ => 3,
        \\    }
        \\}
        \\
    ;

    const expected =
        \\const LIMIT: u32 = 1;
        \\const YACIK: u32 = 2;
        \\
        \\fn run(size: u32) -> u32 {
        \\    match size {
        \\        LIMIT => 1,
        \\        YACIK => 2,
        \\        _ => 3,
        \\    }
        \\}
        \\
    ;

    try testing.expect_fixed(
        snake_case_names,
        .rust,
        &.{ .expected = expected, .source = source },
        .unsafe,
    );
}
