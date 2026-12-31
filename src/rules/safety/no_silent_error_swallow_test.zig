const no_silent_error_swallow = @import("no_silent_error_swallow.zig");
const testing = @import("../testing.zig");

test "a bare rust I/O call reports only where the file shows a reader or a writer" {
    const source =
        \\use std::fs::{self, File, OpenOptions};
        \\use std::io::{self, BufReader, BufWriter, Write};
        \\use std::net::{TcpListener, TcpStream};
        \\use std::process::Command;
        \\
        \\fn streams(stream: &mut dyn Write, path: &str) -> io::Result<()> {
        \\    std::io::stderr().flush();
        \\    io::stdout().lock().flush();
        \\    stream.flush();
        \\    let mut out = io::stdout();
        \\    out.write_all(b"x");
        \\    let mut file = File::create(path)?;
        \\    file.sync_data();
        \\    let mut opened = OpenOptions::new().append(true).open(path)?;
        \\    opened.flush();
        \\    let mut again = file.try_clone()?;
        \\    again.flush();
        \\    let mut held = BufWriter::new(file);
        \\    held.flush();
        \\    let mut text = String::new();
        \\    io::stdin().read_line(&mut text);
        \\    BufReader::new(fs::File::open(path)?).read_until(b'x', &mut vec![]);
        \\    text.write_str("x");
        \\    let mut bytes = vec![];
        \\    bytes.write_all(b"x");
        \\    Ok(())
        \\}
        \\
        \\fn sockets(listener: TcpListener) {
        \\    if let Ok((mut socket, _)) = listener.accept() {
        \\        socket.write_all(b"x");
        \\    }
        \\
        \\    let mut child = Command::new("x").spawn().unwrap();
        \\    child.stdin.as_mut().unwrap().write_all(b"x");
        \\    let mut pipe = child.stdin.take().unwrap();
        \\    pipe.flush();
        \\}
        \\
        \\fn quiet(world: &mut world::World, state: &mut dyn Hasher, client: Client) {
        \\    world.flush();
        \\    world.write_all(b"x");
        \\    world.clear().flush();
        \\    state.write_str("x");
        \\    client.stream.flush();
        \\    client.flush().await;
        \\}
        \\
    ;

    try testing.expect_anchors(no_silent_error_swallow, .rust, source, &.{
        .{ 7, 5 },
        .{ 8, 5 },
        .{ 9, 5 },
        .{ 11, 5 },
        .{ 13, 5 },
        .{ 15, 5 },
        .{ 17, 5 },
        .{ 19, 5 },
        .{ 21, 5 },
        .{ 22, 5 },
        .{ 23, 5 },
        .{ 25, 5 },
        .{ 31, 9 },
        .{ 35, 5 },
        .{ 37, 5 },
    });
}

test "a rust I/O call reads the bounds, fields, and patterns that type its receiver" {
    const source =
        \\use std::fs::File;
        \\use std::io::{self, BufRead, BufWriter, Read, Write};
        \\use std::net::TcpStream;
        \\use std::sync::{Arc, Mutex};
        \\
        \\struct Holder<W: Write> {
        \\    inner: W,
        \\    logs: Option<BufWriter<File>>,
        \\    shared: Arc<Mutex<File>>,
        \\}
        \\
        \\impl<W: Write> Holder<W> {
        \\    fn settle(&mut self) {
        \\        self.inner.flush();
        \\        self.shared.lock().unwrap().flush();
        \\        if let Some(log) = &mut self.logs {
        \\            log.flush();
        \\        }
        \\    }
        \\}
        \\
        \\enum Output {
        \\    Named { file: File },
        \\    Stream(TcpStream),
        \\}
        \\
        \\impl Output {
        \\    fn settle(&mut self) {
        \\        match self {
        \\            Output::Stream(stream) => {
        \\                stream.flush();
        \\            }
        \\            Self::Named { file } => {
        \\                file.sync_all();
        \\            }
        \\        }
        \\    }
        \\}
        \\
        \\struct Console;
        \\
        \\impl io::Write for Console {
        \\    fn flush(&mut self) -> io::Result<()> {
        \\        Ok(())
        \\    }
        \\
        \\    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        \\        Ok(bytes.len())
        \\    }
        \\}
        \\
        \\impl Console {
        \\    fn note(&mut self) {
        \\        self.flush();
        \\        self.write_all(b"x");
        \\    }
        \\}
        \\
        \\fn bounded<W: Write + Send, R>(mut writer: W, mut reader: R, mut other: impl Read)
        \\where
        \\    R: BufRead,
        \\{
        \\    let mut text = String::new();
        \\    writer.flush();
        \\    reader.read_line(&mut text);
        \\    other.read_to_string(&mut text);
        \\}
        \\
    ;

    try testing.expect_anchors(no_silent_error_swallow, .rust, source, &.{
        .{ 14, 9 },
        .{ 15, 9 },
        .{ 17, 13 },
        .{ 31, 17 },
        .{ 34, 17 },
        .{ 54, 9 },
        .{ 55, 9 },
        .{ 64, 5 },
        .{ 65, 5 },
        .{ 66, 5 },
    });
}

test "an explicit discard of a rust I/O call reports unless the call is another method" {
    const source =
        \\fn found(world: &mut World) {
        \\    let _ = world.output().flush();
        \\    world.output().flush().ok();
        \\    drop(world.output().flush());
        \\    let _held = world.output().write_all(b"x");
        \\    let sum = world.output().write_vectored(&[]).unwrap_or(0);
        \\}
        \\
        \\struct Queue;
        \\
        \\impl Queue {
        \\    fn flush(&mut self) {}
        \\
        \\    fn read_line(&mut self) -> Option<String> {
        \\        None
        \\    }
        \\}
        \\
        \\fn quiet(world: &mut World, queue: &mut Queue) {
        \\    let _ = queue.flush();
        \\    let line = queue.read_line().unwrap_or_default();
        \\    let _ = world.flush(queue);
        \\    let _ = world.write_all();
        \\    let _ = world.read_until(b'x');
        \\}
        \\
    ;

    try testing.expect_anchors(no_silent_error_swallow, .rust, source, &.{
        .{ 2, 5 },
        .{ 5, 5 },
        .{ 3, 5 },
        .{ 4, 5 },
        .{ 6, 15 },
    });
}

test "an awaited rust I/O call counts on the tokio reader or writer that gives it" {
    const source =
        \\use tokio::fs::File;
        \\use tokio::io::{AsyncBufReadExt, AsyncWrite, AsyncWriteExt, BufReader};
        \\use tokio::net::TcpListener;
        \\use tokio::process::Command;
        \\
        \\async fn streams(path: &str, listener: TcpListener) -> std::io::Result<()> {
        \\    let mut file = File::create(path).await?;
        \\    file.write_all(b"x").await;
        \\    file.sync_all().await;
        \\    tokio::io::stdout().flush().await;
        \\    if let Ok((mut socket, _)) = listener.accept().await {
        \\        socket.write_all(b"x").await;
        \\    }
        \\    let mut child = Command::new("x").arg("y").spawn()?;
        \\    child.stdin.take().unwrap().write_all(b"x").await;
        \\    let mut text = String::new();
        \\    BufReader::new(file).read_line(&mut text).await;
        \\    Ok(())
        \\}
        \\
        \\async fn bounded<W: AsyncWrite + Unpin>(writer: &mut W, other: &mut tokio::fs::File) {
        \\    writer.flush().await;
        \\    other.flush().await;
        \\    other.flush();
        \\}
        \\
    ;

    try testing.expect_anchors(no_silent_error_swallow, .rust, source, &.{
        .{ 8, 5 },
        .{ 9, 5 },
        .{ 10, 5 },
        .{ 12, 9 },
        .{ 15, 5 },
        .{ 17, 5 },
        .{ 22, 5 },
        .{ 23, 5 },
    });
}

test "a rust call drops the error of the function that is in scope" {
    const source =
        \\use std::io;
        \\
        \\fn save() -> Result<(), io::Error> {
        \\    Ok(())
        \\}
        \\
        \\fn open() -> Sink {
        \\    Sink { file: File::create("x").unwrap() }
        \\}
        \\
        \\struct Sink {
        \\    file: File,
        \\}
        \\
        \\struct Store;
        \\
        \\impl Store {
        \\    fn open(&self) -> Sink {
        \\        open()
        \\    }
        \\
        \\    fn save(&self) -> u32 {
        \\        1
        \\    }
        \\
        \\    fn settle(&self) {
        \\        let _ = save();
        \\        let _ = self.save();
        \\        let _ = Self::save(self);
        \\        let _ = open().file.sync_all();
        \\        open().file.flush();
        \\    }
        \\}
        \\
        \\mod inner {
        \\    pub fn save() -> u32 {
        \\        1
        \\    }
        \\
        \\    fn call() {
        \\        let _ = save();
        \\        let _ = super::save();
        \\        let _ = crate::save();
        \\    }
        \\}
        \\
        \\fn shadowed(save: fn() -> u32) {
        \\    let _ = save();
        \\    let _ = inner::save();
        \\}
        \\
        \\fn nested() {
        \\    fn save() -> u32 {
        \\        1
        \\    }
        \\
        \\    let _ = save();
        \\}
        \\
        \\fn closures() {
        \\    let attempt = || -> io::Result<()> { Ok(()) };
        \\    let again = attempt;
        \\    let _ = again();
        \\    let _ = (|| 1)();
        \\}
        \\
    ;

    try testing.expect_anchors(no_silent_error_swallow, .rust, source, &.{
        .{ 27, 9 },
        .{ 30, 9 },
        .{ 42, 9 },
        .{ 43, 9 },
        .{ 63, 5 },
        .{ 31, 9 },
    });
}

test "a rust function an attribute runs gives its error to the caller" {
    const source =
        \\#[tokio::main]
        \\async fn run() -> Result<(), String> {
        \\    Err(String::from("no"))
        \\}
        \\
        \\#[tokio::test(flavor = "multi_thread")]
        \\async fn checked() -> Result<(), String> {
        \\    Ok(())
        \\}
        \\
        \\#[instrument]
        \\async fn traced() -> Result<(), String> {
        \\    Ok(())
        \\}
        \\
        \\fn main() {
        \\    run();
        \\    let _ = run();
        \\    let _ = checked();
        \\    let _ = traced();
        \\}
        \\
    ;

    try testing.expect_anchors(no_silent_error_swallow, .rust, source, &.{
        .{ 18, 5 },
        .{ 19, 5 },
        .{ 17, 5 },
    });
}

test "a rust environment call reports only where the function returns a result" {
    const source =
        \\use std::env;
        \\
        \\fn run() {
        \\    let _ = env::var("HOME");
        \\    let _ = env::current_dir();
        \\    let _ = env::set_current_dir("/");
        \\    let _ = env::var_os("HOME");
        \\    let home = env::var_os("HOME").unwrap_or_default();
        \\    let _ = env::args();
        \\    let _ = env::temp_dir();
        \\}
        \\
    ;

    try testing.expect_anchors(no_silent_error_swallow, .rust, source, &.{
        .{ 4, 5 },
        .{ 5, 5 },
        .{ 6, 5 },
    });
}

test "an odin working directory drops the error that its call returns" {
    const source =
        \\package main
        \\
        \\import "core:os"
        \\
        \\main :: proc() {
        \\    dir, _ := os.get_working_directory(context.allocator)
        \\    _ = os.get_env("HOME", context.allocator)
        \\}
        \\
    ;

    try testing.expect_anchors(no_silent_error_swallow, .odin, source, &.{.{ 6, 5 }});
}
