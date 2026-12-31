const bounded_loops = @import("bounded_loops.zig");
const testing = @import("../testing.zig");

test "a rust receiver typed through a path, an alias, or an import is a channel" {
    const source =
        \\use std::sync::mpsc::{self as queue, Receiver as Rx};
        \\type Inbox = std::sync::mpsc::Receiver<u32>;
        \\fn pathed(rx: std::sync::mpsc::Receiver<u32>) {
        \\    for x in rx { work(x); }
        \\}
        \\fn borrowed<'a>(rx: &'a mut queue::Receiver<u32>) {
        \\    for x in rx.iter() { work(x); }
        \\}
        \\fn renamed(rx: Rx<u32>, names: Vec<u32>) {
        \\    for x in &rx { work(x); }
        \\    for x in names { work(x); }
        \\}
        \\fn aliased(rx: Inbox, rows: [Inbox; 2]) {
        \\    for x in rx.into_iter() { work(x); }
        \\    for row in rows { drop(row); }
        \\}
        \\fn paired((tx, rx): (Vec<u32>, queue::Receiver<u32>)) {
        \\    for x in tx { work(x); }
        \\    for x in rx { work(x); }
        \\}
        \\fn pointed(rx: Box<queue::Receiver<u32>>) {
        \\    for x in &*rx { work(x); }
        \\}
        \\
    ;

    try testing.expect_anchors(bounded_loops, .rust, source, &.{
        .{ 4, 5 },
        .{ 7, 5 },
        .{ 10, 5 },
        .{ 14, 5 },
        .{ 19, 5 },
        .{ 22, 5 },
    });
}

test "a rust name bound by channel or sync_channel is a receiver" {
    const source =
        \\use std::sync::mpsc::{self, channel};
        \\fn owned() {
        \\    let (tx, rx) = mpsc::channel::<u32>();
        \\    drop(tx);
        \\    for x in &rx { work(x); }
        \\    for x in rx.iter() { work(x); }
        \\    for x in rx.into_iter() { work(x); }
        \\}
        \\fn sync() {
        \\    let (tx, rx) = std::sync::mpsc::sync_channel::<u32>(8);
        \\    drop(tx);
        \\    let held = rx;
        \\    for x in held { work(x); }
        \\}
        \\fn unsplit() {
        \\    let pair = channel::<u32>();
        \\    drop(pair.0);
        \\    for x in pair.1 { work(x); }
        \\}
        \\fn threaded() {
        \\    let (tx, rx) = channel::<u32>();
        \\    std::thread::spawn(move || {
        \\        for x in rx { work(x); }
        \\    });
        \\    drop(tx);
        \\}
        \\fn swapped() {
        \\    let (rx, tx) = (vec![1], channel::<u32>());
        \\    for x in rx { work(x); }
        \\    for x in tx.1 { work(x); }
        \\}
        \\fn bounded() {
        \\    let (tx, rx) = channel::<u32>();
        \\    drop(tx);
        \\    for x in rx.iter().take(3) { work(x); }
        \\    for x in rx.try_iter() { work(x); }
        \\}
        \\
    ;

    try testing.expect_anchors(bounded_loops, .rust, source, &.{
        .{ 5, 5 },
        .{ 6, 5 },
        .{ 7, 5 },
        .{ 13, 5 },
        .{ 18, 5 },
        .{ 23, 9 },
        .{ 30, 5 },
    });
}

test "a rust field read through self is judged by its own type" {
    const source =
        \\use std::sync::mpsc::Receiver;
        \\struct Worker { rx: Receiver<u32>, names: Vec<u32>, pair: (Vec<u32>, Receiver<u32>) }
        \\struct Other { names: Receiver<u32> }
        \\struct Outer { worker: Worker }
        \\impl Worker {
        \\    fn run(&self) {
        \\        for x in &self.rx { work(x); }
        \\        for x in self.rx.iter() { work(x); }
        \\        for x in (&self.rx).into_iter() { work(x); }
        \\        for x in &self.names { work(*x); }
        \\        for x in self.names.iter() { work(*x); }
        \\        for x in &self.pair.0 { work(*x); }
        \\        for x in &self.pair.1 { work(x); }
        \\    }
        \\    fn take(self) {
        \\        for x in self.rx { work(x); }
        \\    }
        \\}
        \\impl Outer {
        \\    fn run(&self) {
        \\        for x in &self.worker.rx { work(x); }
        \\        for x in &self.worker.names { work(*x); }
        \\    }
        \\}
        \\fn split(worker: Worker) {
        \\    let Worker { rx: names, names: rx, .. } = worker;
        \\    for x in names { work(x); }
        \\    for x in rx { work(x); }
        \\}
        \\
    ;

    try testing.expect_anchors(bounded_loops, .rust, source, &.{
        .{ 7, 9 },
        .{ 8, 9 },
        .{ 9, 9 },
        .{ 13, 9 },
        .{ 16, 9 },
        .{ 21, 9 },
        .{ 27, 5 },
    });
}

test "a rust name that shadows a receiver is judged by its own value" {
    const source =
        \\use std::sync::mpsc::Receiver;
        \\fn typed(rx: Receiver<u32>) {
        \\    let rx: Vec<u32> = rx.try_iter().collect();
        \\    for x in rx { work(x); }
        \\}
        \\fn untyped(rx: Receiver<u32>) {
        \\    {
        \\        let rx = vec![1, 2];
        \\        for x in &rx { work(*x); }
        \\    }
        \\    for x in &rx { work(x); }
        \\}
        \\fn nested(rx: Receiver<u32>) {
        \\    let run = |rx: Vec<u32>| {
        \\        for x in rx { work(x); }
        \\    };
        \\    run(rx.iter().take(4).collect());
        \\}
        \\
    ;

    try testing.expect_anchors(bounded_loops, .rust, source, &.{.{ 11, 5 }});
}

test "a rust type or function the file declares under a channel name is no channel" {
    const source =
        \\struct Receiver(Vec<u32>);
        \\mod mpsc {
        \\    pub fn channel() -> (u32, Vec<u32>) { (1, vec![]) }
        \\}
        \\trait Source { type Receiver: IntoIterator<Item = u32>; }
        \\fn own_type(rx: Receiver) {
        \\    for x in rx { work(x); }
        \\}
        \\fn own_function() {
        \\    let (tx, rx) = mpsc::channel();
        \\    for x in rx { work(x + tx); }
        \\}
        \\fn associated<S: Source>(rx: S::Receiver) {
        \\    for x in rx { work(x); }
        \\}
        \\fn qualified<S: Source>(rx: <S as Source>::Receiver) {
        \\    for x in rx { work(x); }
        \\}
        \\
    ;

    try testing.expect_quiet(bounded_loops, .rust, source);
}

test "a rust receiver that a method, an option, or a pattern hands out is a channel" {
    const source =
        \\use std::sync::mpsc::{channel, Receiver};
        \\struct Hub { many: Vec<Receiver<u32>>, maybe: Option<Receiver<u32>>, one: Receiver<u32> }
        \\impl Hub {
        \\    fn make() -> Receiver<u32> { channel().1 }
        \\    fn lend(&self) -> &Receiver<u32> { &self.one }
        \\    fn list(&self) -> Vec<u32> { vec![] }
        \\    fn run(&mut self) {
        \\        for rx in &self.many { drop(rx); }
        \\        for rx in &self.maybe { drop(rx); }
        \\        for x in self.list() { work(x); }
        \\        for x in self.lend() { work(x); }
        \\        for x in Self::make() { work(x); }
        \\        for x in self.maybe.as_ref().unwrap() { work(x); }
        \\        if let Some(rx) = self.maybe.take() {
        \\            for x in rx { work(x); }
        \\        }
        \\        match &self.maybe {
        \\            Some(rx) => {
        \\                for x in rx { work(x); }
        \\            }
        \\            None => {}
        \\        }
        \\    }
        \\}
        \\fn read(rx: Result<Receiver<u32>, ()>) -> Result<(), ()> {
        \\    for x in rx? { work(x); }
        \\    Ok(())
        \\}
        \\
    ;

    try testing.expect_anchors(bounded_loops, .rust, source, &.{
        .{ 11, 9 },
        .{ 12, 9 },
        .{ 13, 9 },
        .{ 15, 13 },
        .{ 19, 17 },
        .{ 26, 5 },
    });
}

test "a rust loop in a macro or over a type the file lacks goes by the name" {
    const source =
        \\use crate::far::Far;
        \\use std::sync::mpsc;
        \\impl Far {
        \\    fn new(rx: mpsc::Receiver<u32>, names: Vec<u32>) -> Self { Self { rx, names } }
        \\    fn run(&self) {
        \\        for x in &self.rx { work(x); }
        \\        for x in &self.names { work(*x); }
        \\    }
        \\}
        \\fn passed(rx: &mpsc::Receiver<u32>, names: Vec<mpsc::Receiver<u32>>) {
        \\    pass! {
        \\        for x in rx { work(x); }
        \\        for x in names { drop(x); }
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(bounded_loops, .rust, source, &.{ .{ 6, 9 }, .{ 12, 9 } });
}

test "a go slice, array, map, or variadic parameter of channels is no channel" {
    const source =
        \\package main
        \\
        \\type hub struct {
        \\    many  []chan int
        \\    named map[chan int]string
        \\    one   chan int
        \\}
        \\
        \\func run(h hub, rows [2]chan int, more ...chan int) {
        \\    for _, ch := range h.many {
        \\        <-ch
        \\    }
        \\    for ch := range h.named {
        \\        <-ch
        \\    }
        \\    for _, ch := range rows {
        \\        <-ch
        \\    }
        \\    for _, ch := range more {
        \\        <-ch
        \\    }
        \\    for value := range h.one {
        \\        work(value)
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(bounded_loops, .go, source, &.{.{ 22, 5 }});
}

test "each name of a go parameter group is a channel" {
    const source =
        \\package main
        \\
        \\func run(rows []int, first, second <-chan int) {
        \\    for _, row := range rows {
        \\        work(row)
        \\    }
        \\    for value := range first {
        \\        work(value)
        \\    }
        \\    for value := range second {
        \\        work(value)
        \\    }
        \\    third := (<-chan int)(make(chan int))
        \\    for value := range third {
        \\        work(value)
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(bounded_loops, .go, source, &.{ .{ 7, 5 }, .{ 10, 5 }, .{ 14, 5 } });
}
