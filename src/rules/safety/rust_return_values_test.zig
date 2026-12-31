const check_return_value = @import("check_return_value.zig");
const testing = @import("../testing.zig");
const slot_distance = 32_768;

test "a rust future that no code awaits reports however it is dropped" {
    const source =
        \\use std::future::Future;
        \\use std::pin::Pin;
        \\
        \\type Held<T> = Pin<Box<dyn Future<Output = T> + Send>>;
        \\
        \\struct Store;
        \\
        \\impl Store {
        \\    async fn load(&self) -> u32 {
        \\        1
        \\    }
        \\
        \\    async fn all(&self) {
        \\        self.load();
        \\        let _ = self.load();
        \\        let _ = Self::load(self);
        \\        let _ = self.load().await;
        \\        drop(self.load());
        \\    }
        \\}
        \\
        \\async fn load() {}
        \\
        \\fn boxed() -> Held<u32> {
        \\    Box::pin(async { 1 })
        \\}
        \\
        \\fn later() -> impl Future<Output = u32> {
        \\    async { 1 }
        \\}
        \\
        \\async fn run(flag: bool) {
        \\    load();
        \\    boxed();
        \\    let _ = later();
        \\    let _: Held<u32> = boxed();
        \\    let (_) = load();
        \\    _ = load();
        \\    std::mem::forget(later());
        \\    let _ = {
        \\        load()
        \\    };
        \\    let _ = if flag {
        \\        boxed()
        \\    } else {
        \\        return;
        \\    };
        \\    let _ = later().await;
        \\    let _ = [later()];
        \\    let _ = consume(later());
        \\    consume(load());
        \\}
        \\
        \\fn consume(future: impl Future) {}
        \\
    ;

    try testing.expect_anchors(check_return_value, .rust, source, &.{
        .{ 14, 9 },
        .{ 15, 9 },
        .{ 16, 9 },
        .{ 18, 9 },
        .{ 33, 5 },
        .{ 34, 5 },
        .{ 35, 5 },
        .{ 36, 5 },
        .{ 37, 5 },
        .{ 38, 5 },
        .{ 39, 5 },
        .{ 41, 9 },
        .{ 44, 9 },
    });
}

test "a rust future in an underscore name reports only while nothing reads the name" {
    const source =
        \\async fn load() -> u32 {
        \\    1
        \\}
        \\
        \\async fn run() {
        \\    let _unread = load();
        \\    let unread = load();
        \\    let _read = load();
        \\    let _polled = load();
        \\    let _pinned = load();
        \\    let _moved = load();
        \\    let task = async move { _moved.await };
        \\    tokio::pin!(_pinned);
        \\    futures::join!(async { (&mut _polled).await });
        \\    task.await + _read.await;
        \\}
        \\
    ;

    try testing.expect_anchors(check_return_value, .rust, source, &.{.{ 6, 5 }});
}

test "a rust type that implements a future is one, and a function an attribute runs is not" {
    const source =
        \\use std::future::Future;
        \\
        \\struct Timer;
        \\
        \\impl Future for Timer {
        \\    type Output = u32;
        \\
        \\    fn poll(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<u32> {
        \\        Poll::Ready(1)
        \\    }
        \\}
        \\
        \\fn timer() -> Timer {
        \\    Timer
        \\}
        \\
        \\#[tokio::main]
        \\async fn entry() {}
        \\
        \\#[tokio::main(flavor = "current_thread")]
        \\async fn counted() -> u32 {
        \\    1
        \\}
        \\
        \\#[cfg_attr(not(miri), tokio::test)]
        \\async fn checked() {}
        \\
        \\#[test]
        \\async fn unknown() {}
        \\
        \\async fn run() {
        \\    timer();
        \\    let _ = timer();
        \\    timer().await;
        \\    entry();
        \\    let _ = entry();
        \\    counted();
        \\    let _ = counted();
        \\    checked();
        \\    unknown();
        \\}
        \\
    ;

    try testing.expect_anchors(check_return_value, .rust, source, &.{
        .{ 32, 5 },
        .{ 33, 5 },
        .{ 34, 5 },
        .{ 37, 5 },
        .{ 40, 5 },
    });
}

test "a rust branch that gives nothing proves the same of the call beside it" {
    const source =
        \\fn done() {}
        \\
        \\async fn later() {}
        \\
        \\fn stop() -> ! {
        \\    panic!()
        \\}
        \\
        \\async fn run(kind: u32, count: u32, list: &mut List) {
        \\    match kind { 1 => list.insert(1), _ => {} };
        \\    match kind { 1 => list.insert(1), _ => () };
        \\    match kind { 1 => list.insert(1), _ => done() };
        \\    match kind { 1 => list.insert(1), _ => later().await };
        \\    match kind { 1 => list.insert(1), _ => { done(); } };
        \\    match kind { 1 => list.insert(1), _ => { let held = 1; } };
        \\    match kind { 1 => list.insert(1), _ => count += 1 };
        \\    match kind { 1 => list.insert(1), _ => count = 1 };
        \\    match kind { 1 => list.insert(1), _ => println!("none") };
        \\    match kind { 1 => list.insert(1), _ => warn!("none") };
        \\    match kind { 1 => list.insert(1), _ => for held in 0..1 {} };
        \\    match kind { 1 => list.insert(1), _ => while count > 9 {} };
        \\    match kind { 1 => list.insert(1), _ => list.push(1) };
        \\    match kind { 1 => list.insert(1), 2 => stop(), _ => unsafe { (()) } };
        \\    match kind { 1 => match count { 0 => list.insert(1), _ => return }, _ => {} };
        \\    match kind { 1 => { if count > 1 { list.insert(1) } else { return } } _ => {} };
        \\    if kind == 1 { list.insert(1) };
        \\    if kind == 1 { list.insert(1) } else {};
        \\    if kind == 1 { return } else if kind == 2 { list.insert(1) } else { list.clear() };
        \\}
        \\
    ;

    try testing.expect_quiet(check_return_value, .rust, source);
}

test "a rust branch that leaves or gives a value proves nothing of the call beside it" {
    const source =
        \\fn done() {}
        \\
        \\fn stop() -> ! {
        \\    panic!()
        \\}
        \\
        \\fn run(kind: u32, count: u32, set: &mut HashSet<u32>) {
        \\    match kind { 1 => set.insert(1), _ => false };
        \\    match kind { 1 => set.insert(1), _ => { done(); false } };
        \\    match kind { 1 => set.insert(1), _ => return };
        \\    match kind { 1 => set.insert(1), _ => { return; } };
        \\    match kind { 1 => set.insert(1), _ => panic!("none") };
        \\    match kind { 1 => set.insert(1), _ => { unreachable!(); } };
        \\    match kind { 1 => set.insert(1), _ => { stop(); } };
        \\    match kind { 1 => set.insert(1), _ => { std::process::exit(1); } };
        \\    match kind { 1 => set.insert(1), _ => loop {} };
        \\    match kind { 1 => set.insert(1), _ => count == 1 };
        \\    match kind { 1 => match count { 0 => set.insert(1), _ => false }, _ => true };
        \\    if kind == 1 { set.insert(1) } else { false };
        \\    if kind == 1 { set.insert(1); }
        \\    kind == 1 && set.insert(1);
        \\    (set.insert(1));
        \\    { set.insert(1) };
        \\    for held in 0..1 {
        \\        match held { 1 => set.insert(1), _ => continue };
        \\        match held { 1 => set.insert(1), _ => { break; } };
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(check_return_value, .rust, source, &.{
        .{ 8, 23 },
        .{ 9, 23 },
        .{ 10, 23 },
        .{ 11, 23 },
        .{ 12, 23 },
        .{ 13, 23 },
        .{ 14, 23 },
        .{ 15, 23 },
        .{ 16, 23 },
        .{ 17, 23 },
        .{ 18, 42 },
        .{ 19, 20 },
        .{ 20, 20 },
        .{ 21, 18 },
        .{ 22, 5 },
        .{ 23, 7 },
        .{ 25, 27 },
        .{ 26, 27 },
    });
}

test "a bare rust call reaches the function that is in scope" {
    const source =
        \\use std::mem::{self, replace, take as empty};
        \\
        \\use rows::insert;
        \\
        \\fn count() -> u32 {
        \\    1
        \\}
        \\
        \\fn value() -> u32 {
        \\    1
        \\}
        \\
        \\mod rows {
        \\    pub fn insert(row: u32) {}
        \\
        \\    pub fn value() {}
        \\
        \\    fn hidden() -> u32 {
        \\        1
        \\    }
        \\
        \\    fn run() {
        \\        value();
        \\        super::value();
        \\        crate::count();
        \\        crate::rows::hidden();
        \\    }
        \\}
        \\
        \\fn shadowed(count: fn(), row: &mut Row) {
        \\    count();
        \\    hidden();
        \\    insert(1);
        \\    rows::value();
        \\    value();
        \\    mem::take(row);
        \\    empty(row);
        \\    replace(row, Row(1));
        \\    mem::swap(row, row);
        \\}
        \\
        \\fn nested() {
        \\    fn value() {}
        \\
        \\    value();
        \\}
        \\
    ;

    try testing.expect_anchors(check_return_value, .rust, source, &.{
        .{ 24, 9 },
        .{ 25, 9 },
        .{ 26, 9 },
        .{ 35, 5 },
        .{ 36, 5 },
        .{ 37, 5 },
        .{ 38, 5 },
    });
}

test "a rust return type is read through aliases and the associated types of its impl" {
    const source =
        \\type Done = ();
        \\type Count = u32;
        \\type Stopped = !;
        \\
        \\fn done() -> Done {}
        \\
        \\fn wrapped() -> (Done) {}
        \\
        \\fn stopped() -> Stopped {
        \\    panic!()
        \\}
        \\
        \\fn count() -> Count {
        \\    1
        \\}
        \\
        \\struct Quiet;
        \\
        \\impl Visitor for Quiet {
        \\    type Result = ();
        \\
        \\    fn visit(&mut self) -> Self::Result {}
        \\}
        \\
        \\struct Loud;
        \\
        \\impl Visitor for Loud {
        \\    type Result = Count;
        \\
        \\    fn visit(&mut self) -> Self::Result {
        \\        1
        \\    }
        \\}
        \\
        \\fn run(quiet: &mut Quiet, loud: &mut Loud) {
        \\    done();
        \\    wrapped();
        \\    stopped();
        \\    count();
        \\    quiet.visit();
        \\    Quiet::visit(quiet);
        \\    loud.visit();
        \\}
        \\
    ;

    try testing.expect_anchors(check_return_value, .rust, source, &.{ .{ 39, 5 }, .{ 42, 5 } });
}

test "an awaited rust method of an unknown type is read by the file's async methods" {
    const source =
        \\struct Streams;
        \\
        \\impl Streams {
        \\    async fn remove(&self, id: u32) {}
        \\
        \\    async fn next(&self) -> u32 {
        \\        1
        \\    }
        \\
        \\    fn insert(&self, id: u32) {}
        \\}
        \\
        \\async fn run(held: Unknown, streams: &Streams) {
        \\    held.remove(1).await;
        \\    held.remove(1);
        \\    held.next().await;
        \\    held.insert(1).await;
        \\    streams.remove(1).await;
        \\    streams.next().await;
        \\}
        \\
    ;

    try testing.expect_anchors(check_return_value, .rust, source, &.{
        .{ 15, 5 },
        .{ 16, 5 },
        .{ 17, 5 },
        .{ 19, 5 },
    });
}

test "a rust path call on a foreign type reaches the file's impl but never itself" {
    const source =
        \\impl Collection for Vec<u32> {
        \\    fn remove(&mut self, value: u32) -> bool {
        \\        Vec::remove(self, 0);
        \\        true
        \\    }
        \\
        \\    fn reset(&mut self) {
        \\        Vec::remove(self, 1);
        \\        Vec::clear(self);
        \\    }
        \\}
        \\
        \\fn run(list: &mut Vec<u32>) {
        \\    Vec::remove(list, 1);
        \\    HashSet::insert(list, 1);
        \\}
        \\
    ;

    try testing.expect_anchors(check_return_value, .rust, source, &.{ .{ 8, 9 }, .{ 14, 5 } });
}

test "a rust module that one build imports still shows the functions the file gives it" {
    const source =
        \\#[cfg(feature = "counted")]
        \\pub mod counts {
        \\    pub fn increase() -> u32 {
        \\        1
        \\    }
        \\
        \\    pub fn reset() {}
        \\}
        \\
        \\#[cfg(not(feature = "counted"))]
        \\pub use library::counts;
        \\
        \\fn run() {
        \\    counts::increase();
        \\    counts::reset();
        \\}
        \\
    ;

    try testing.expect_anchors(check_return_value, .rust, source, &.{.{ 14, 5 }});
}

test "rust futures under a condition are judged as values unless they are awaited" {
    const source =
        \\use std::future::Future;
        \\use std::pin::Pin;
        \\use std::task::{Context, Poll};
        \\
        \\struct Holder<T>(T);
        \\
        \\impl<T> Holder<T> {
        \\    fn new(inner: T) -> Self {
        \\        Self(inner)
        \\    }
        \\}
        \\
        \\impl<F: Future + Unpin> Future for Holder<F> {
        \\    type Output = u32;
        \\
        \\    fn poll(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<u32> {
        \\        Poll::Ready(1)
        \\    }
        \\}
        \\
        \\struct Waiting<F>(F);
        \\
        \\impl<F> Future for Waiting<F>
        \\where
        \\    F: Future + Unpin,
        \\{
        \\    type Output = u32;
        \\
        \\    fn poll(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<u32> {
        \\        Poll::Ready(1)
        \\    }
        \\}
        \\
        \\struct Only<T>(T);
        \\
        \\impl Future for Only<u8> {
        \\    type Output = u32;
        \\
        \\    fn poll(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<u32> {
        \\        Poll::Ready(1)
        \\    }
        \\}
        \\
        \\struct Always<'a, T: ?Sized>(&'a T);
        \\
        \\impl<'a, T: ?Sized + 'a> Future for Always<'a, T> {
        \\    type Output = u32;
        \\
        \\    fn poll(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<u32> {
        \\        Poll::Ready(1)
        \\    }
        \\}
        \\
        \\fn waiting<F>(inner: F) -> Waiting<F> {
        \\    Waiting(inner)
        \\}
        \\
        \\fn only<T>(inner: T) -> Only<T> {
        \\    Only(inner)
        \\}
        \\
        \\fn always<T: ?Sized>(inner: &T) -> Always<'_, T> {
        \\    Always(inner)
        \\}
        \\
        \\fn drops_what_may_be_no_future() {
        \\    drop(Holder::new("text"));
        \\    let _ = Holder::new("text");
        \\    let _ = waiting("text");
        \\    drop(only("text"));
        \\    Holder::new("text");
        \\    waiting("text");
        \\    only("text");
        \\}
        \\
        \\fn drops_what_is_a_future() {
        \\    drop(always("text"));
        \\    let _ = always("text");
        \\    always("text");
        \\}
        \\
        \\async fn awaits_a_value() {
        \\    Holder::new(std::future::ready(1)).await;
        \\    waiting(std::future::ready(1)).await;
        \\    only(1).await;
        \\}
        \\
    ;

    try testing.expect_anchors(check_return_value, .rust, source, &.{
        .{ 71, 5 },
        .{ 72, 5 },
        .{ 73, 5 },
        .{ 77, 5 },
        .{ 78, 5 },
        .{ 79, 5 },
        .{ 83, 5 },
        .{ 84, 5 },
        .{ 85, 5 },
    });
}

test "a rust value gains an explicit discard, and a future or a branch does not" {
    const source =
        \\async fn load() {}
        \\
        \\fn count() -> u32 {
        \\    1
        \\}
        \\
        \\fn run(kind: u32) {
        \\    count();
        \\    (count());
        \\    load();
        \\    let _ = load();
        \\    match kind { 1 => count(), _ => 1 };
        \\}
        \\
    ;

    const expected =
        \\async fn load() {}
        \\
        \\fn count() -> u32 {
        \\    1
        \\}
        \\
        \\fn run(kind: u32) {
        \\    let _ = count();
        \\    let _ = (count());
        \\    load();
        \\    let _ = load();
        \\    match kind { 1 => count(), _ => 1 };
        \\}
        \\
    ;

    try testing.expect_fixed(
        check_return_value,
        .rust,
        &.{ .expected = expected, .source = source },
        .unsafe,
    );

    try testing.expect_findings(check_return_value, .rust, source, &.{
        "the value count returns is discarded",
        "the value count returns is discarded",
        "the future load returns is never awaited; await it or remove the call",
        "the future load returns is never awaited; await it or remove the call",
        "the value count returns is discarded",
    });
}

test "TIGER-1889 a rust future is judged by its own name, not by one 32,768 bytes before" {
    const early = "async fn load() -> u32 {\n    1\n}\n\nasync fn run() {\n    let ";
    const later = "\n\nasync fn held() {\n    let ";
    const between = "first = 1;\n    first;\n}\n// ";
    const filler: [slot_distance - between.len - later.len]u8 = @splat('x');
    const reported = early ++ between ++ filler ++ later ++ "_unread = load();\n}\n";
    const quiet = early ++ between ++ filler ++ later ++ "_read = load();\n    _read.await;\n}\n";

    try testing.expect_anchors(check_return_value, .rust, reported, &.{.{ 12, 5 }});
    try testing.expect_quiet(check_return_value, .rust, quiet);
}

test "a rust method with the name of a std method is judged by its arguments and its owner" {
    const source = "fn bench(b: &mut Bencher, items: &[u8], styled: StyledStr, text: &str) {\n" ++
        "    b.iter(|| work());\n" ++
        "    b.iter(move || {\n        work();\n    });\n" ++
        "    styled.trim_end();\n" ++
        "    items.iter();\n" ++
        "    text.trim_end();\n" ++
        "    held().trim_end();\n}\n";

    try testing.expect_anchors(check_return_value, .rust, source, &.{
        .{ 7, 5 },
        .{ 8, 5 },
        .{ 9, 5 },
    });
}
