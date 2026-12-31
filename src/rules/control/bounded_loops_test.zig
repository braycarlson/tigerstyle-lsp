const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const bounded_loops = @import("bounded_loops.zig");
const languages = @import("../../linter.zig").languages;
const testing = @import("../testing.zig");
const Language = scylla.Language;

fn expect_count(language: Language, source: []const u8, expected: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(bounded_loops, language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

fn expect_count_naming(
    language: Language,
    options: *const struct { named: []const u8, source: []const u8 },
    expected: u32,
) !void {
    assert(languages.linted_set.contains(language));
    assert(options.source.len > 0);
    assert(options.named.len > 0);

    var findings = try testing.analyze(bounded_loops, language, options.source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
    try std.testing.expect(std.mem.find(u8, findings.message(0), options.named) != null);
}

test "a range over a channel is unbounded" {
    const source = "package main\n\nfunc drain(ch chan int) int {\n\ttotal := 0\n\tfor value " ++
        ":= range ch {\n\t\ttotal += value\n\t}\n\treturn total\n}\n";

    try expect_count_naming(.go, &.{ .named = "channel", .source = source }, 1);
}

test "a range over a slice is bounded" {
    const source = "package main\n\nfunc total(items []int) int {\n\tsum := 0\n\tfor _, value " ++
        ":= range items {\n\t\tsum += value\n\t}\n\treturn sum\n}\n";

    try testing.expect_quiet(bounded_loops, .go, source);
}

test "a range over a field of a channel holder is bounded" {
    const source = "package main\n\nfunc run(req request, done chan int) int {\n\tfound := 0\n" ++
        "\tfor _, file := range req.Files {\n\t\tfound += file\n\t}\n\treturn " ++
        "found\n}\n";

    try testing.expect_quiet(bounded_loops, .go, source);
}

test "a three clause loop with a true condition is unbounded" {
    const unbounded = "package main\n\nfunc run(limit int) int {\n\tfor i := 0; true; i++ {\n" ++
        "\t\tif ready(i) {\n\t\t\treturn i\n\t\t}\n\t}\n\treturn 0\n}\n";

    const bounded = "package main\n\nfunc run(limit int) int {\n\tfor i := 0; true; i++ {\n" ++
        "\t\tif i > limit {\n\t\t\treturn i\n\t\t}\n\t}\n\treturn 0\n}\n";

    try expect_count(.go, unbounded, 1);
    try testing.expect_quiet(bounded_loops, .go, bounded);
}

test "a three clause loop with a real condition is bounded" {
    const source = "package main\n\nfunc run(limit int) int {\n\tsum := 0\n\tfor i := 0; i < " ++
        "limit; i++ {\n\t\tsum += i\n\t}\n\treturn sum\n}\n";

    try testing.expect_quiet(bounded_loops, .go, source);
}

test "a loop after an assertion is exempt" {
    const source = "fn f() {\n    assert!(true);\n\n    loop {\n        break;\n    }\n}\n";

    try testing.expect_quiet(bounded_loops, .rust, source);
}

test "a loop after an unrelated assertion is reported" {
    const source = "fn f(limit: u32) {\n    assert!(limit > 0);\n\n    loop {\n" ++
        "break;\n    }\n}\n";

    try expect_count(.rust, source, 1);
}

test "a loop after an assertion naming its condition is exempt" {
    const source = "fn f() void {\n    assert(running);\n    while (running) {\n" ++
        "work();\n    }\n}\n";

    try testing.expect_quiet(bounded_loops, .zig, source);
}

test "a python while one is reported" {
    try expect_count(.python, "def f():\n    while 1:\n        work()\n", 1);
}

test "a python condition the body never reassigns is reported" {
    try expect_count_naming(
        .python,
        &.{ .named = "done", .source = "def f(done):\n    while done:\n        work()\n" },
        1,
    );
}

test "a python name the body deletes from or unpacks into is reassigned" {
    const source = "def parse(bits, i, ready, deferred):\n    while bits:\n" ++
        "        del bits[:1]\n    while i != 0:\n        i, n = divmod(i, 36)\n" ++
        "    while deferred:\n        if not deferred:\n            log()\n" ++
        "        deferred, more = analyze()\n    while ready:\n        work(ready, n=3)\n";

    try expect_count_naming(.python, &.{ .named = "ready", .source = source }, 1);
}

test "a python for over a parenthesized target iterates" {
    const source = "def walk(models, running):\n" ++
        "    for (label, name), state in models.items():\n        work(label)\n" ++
        "    while running:\n        work(name)\n";

    try expect_count_naming(.python, &.{ .named = "running", .source = source }, 1);
}

test "a python condition the body reassigns is quiet" {
    const source = "def f(done):\n    while done:\n        done = False\n";

    try testing.expect_quiet(bounded_loops, .python, source);
}

test "a rust endless iterator is reported" {
    const source = "fn f() {\n    for x in std::iter::repeat(1) {\n        work(x);\n    }\n" ++
        "for line in stdin().lock().lines() {\n        work(line);\n    }\n" ++
        "for x in 0.. {\n        work(x);\n    }\n}\n";

    try expect_count(.rust, source, 3);
}

test "a method sharing an endless function's name is no endless source" {
    const getter = "fn f(find: &Find) {\n    for _ in 0..find.repeat() {\n        work();\n" ++
        "    }\n}\n";

    const text = "fn f() {\n    for c in \"ab\".repeat(3).chars() {\n        work(c);\n    }\n}\n";
    const bare = "fn f() {\n    for x in repeat(1) {\n        work(x);\n    }\n}\n";

    try testing.expect_quiet(bounded_loops, .rust, getter);
    try testing.expect_quiet(bounded_loops, .rust, text);
    try expect_count(.rust, bare, 1);
}

test "a rust endless iterator cut by take is quiet" {
    const source = "fn f() {\n    for x in std::iter::repeat(1).take(8) {\n        work(x);\n" ++
        "}\n}\n";

    try testing.expect_quiet(bounded_loops, .rust, source);
}

test "a rust receiver is a channel" {
    const source = "fn f(rx: Receiver<u32>) {\n    for v in rx {\n        work(v);\n    }\n" ++
        "for v in rx.iter() {\n        work(v);\n    }\n" ++
        "while let Ok(v) = rx.recv() {\n        work(v);\n    }\n}\n";

    try expect_count(.rust, source, 3);
}

test "a rust while let over a pop is reported" {
    const source = "fn f(stack: &mut Vec<u32>) {\n    while let Some(x) = stack.pop() {\n" ++
        "work(x);\n    }\n}\n";

    try expect_count(.rust, source, 1);
}

test "a rust while let whose body asserts a bound is quiet" {
    const source = "fn f(stack: &mut Vec<u32>) {\n    while let Some(x) = stack.pop() {\n" ++
        "assert!(stack.len() < LIMIT);\n        work(x);\n    }\n}\n";

    try testing.expect_quiet(bounded_loops, .rust, source);
}

test "TIGER-1693 a go guard behind a line break in its header bounds the loop" {
    const source =
        \\package p
        \\
        \\func f(count int) int {
        \\    for {
        \\        count++
        \\        if g()/* a
        \\        */ count >= 4096 {
        \\            break
        \\        }
        \\    }
        \\    for i := 0
        \\    i < 10
        \\    i++ {
        \\        count++
        \\    }
        \\    return count
        \\}
        \\
        \\func g() {}
        \\
    ;

    try testing.expect_quiet(bounded_loops, .go, source);
}

test "TIGER-1693 a rust while let pattern with a brace is part of the loop header" {
    const quiet = "fn f(q: P) {\n    while let P { x, y } = q {\n        work();\n    }\n}\n";

    const reported = "fn f(mut all: Vec<P>) {\n    while let Some(P { x, .. }) = all.pop() {\n" ++
        "        work(x);\n    }\n}\n";

    try testing.expect_quiet(bounded_loops, .rust, quiet);
    try expect_count(.rust, reported, 1);
}

test "a zig open range is reported" {
    const source = "fn f() void {\n    for (0..) |i| {\n        work(i);\n    }\n}\n";

    try expect_count(.zig, source, 1);
}

test "a zig open range beside a slice is bounded" {
    const source = "fn f(items: []u32) void {\n    for (items, 0..) |item, i| {\n" ++
        "work(item, i);\n    }\n}\n";

    try testing.expect_quiet(bounded_loops, .zig, source);
}

test "a zig range ending in a dereference or an unwrap is bounded" {
    const source = "fn f(count: *u32, limit: ?u32) void {\n    for (0..count.*) |_| work();\n" ++
        "    for (0..limit.?) |_| work();\n}\n";

    try testing.expect_quiet(bounded_loops, .zig, source);
}

test "a zig payload capture over a call is reported" {
    const source = "fn f(it: Iterator) void {\n    while (it.next()) |x| {\n        work(x);\n" ++
        "}\n}\n";

    try expect_count(.zig, source, 1);
}

test "a zig payload capture whose body decrements is quiet" {
    const source = "fn f(it: Iterator) void {\n    var remaining: u32 = 8;\n" ++
        "while (it.next()) |x| {\n        remaining -= 1;\n        work(x);\n" ++
        "}\n}\n";

    try testing.expect_quiet(bounded_loops, .zig, source);
}

test "a go range over a channel field is reported" {
    const source = "package main\n\ntype worker struct {\n\tch chan int\n}\n\n" ++
        "func f(w worker) {\n\tfor v := range w.ch {\n\t\twork(v)\n\t}\n}\n";

    try expect_count_naming(.go, &.{ .named = "channel", .source = source }, 1);
}

test "a go method call condition is reported" {
    const source = "package main\n\nfunc f(s *bufio.Scanner) {\n\tfor s.Scan() {\n" ++
        "\t\twork(s.Text())\n\t}\n}\n";

    try expect_count(.go, source, 1);
}

test "an odin dotted condition the body never reassigns is reported" {
    const source = "package main\n\nf :: proc(s: ^State) {\n    for !s.done {\n" ++
        "work()\n    }\n}\n";

    try expect_count_naming(.odin, &.{ .named = "s.done", .source = source }, 1);
}

test "a loop bound to a name after an assertion is reported" {
    const source = "fn f() {\n    assert!(true);\n\n    let value = loop {\n" ++
        "break 1;\n    };\n}\n";

    try expect_count(.rust, source, 1);
}

test "a go clause loop without a condition is reported" {
    const source = "package main\n\nfunc f() {\n\tfor i := 0; ; i++ {\n\t\tg(i)\n\t}\n}\n";

    try expect_count(.go, source, 1);
}

test "a go clause loop with a condition is quiet" {
    const source = "package main\n\nfunc f() {\n\tfor i := 0; i < 8; i++ {\n\t\tg(i)\n\t}\n}\n";

    try testing.expect_quiet(bounded_loops, .go, source);
}

test "a zig while over an unreassigned name is reported" {
    const source =
        "fn f() void {\n    while (!timed_out) {\n        try self.flush(true);\n    }\n}\n";

    try expect_count_naming(.zig, &.{ .named = "timed_out", .source = source }, 1);
}

test "a zig while with a continue expression is quiet" {
    const source = "fn f() void {\n    while (index < limit) : (index += 1) {\n" ++
        "g(index);\n    }\n}\n";

    try testing.expect_quiet(bounded_loops, .zig, source);
}

test "an unbounded loop without an exit is reported" {
    try expect_count(.rust, "fn f() {\n    loop {\n        work();\n    }\n}\n", 1);
}

test "an unbounded loop with a break is still reported" {
    try expect_count(.rust, "fn f() {\n    loop {\n        break;\n    }\n}\n", 1);
}

test "a condition the body never reassigns is reported" {
    try expect_count(.rust, "fn f() {\n    while ready {\n        work();\n    }\n}\n", 1);
}

test "a condition the body divides in place is quiet" {
    const source = "fn f() {\n    while remaining > 0 {\n        remaining /= 10;\n    }\n}\n";

    try testing.expect_quiet(bounded_loops, .rust, source);
}

test "a condition the body reassigns is quiet" {
    const source = "fn f() {\n    while ready {\n        ready = false;\n    }\n}\n";

    try testing.expect_quiet(bounded_loops, .rust, source);
}

test "a while true loop is reported" {
    try expect_count(.python, "def f():\n    while True:\n        work()\n", 1);
}

test "a bounded loop is quiet" {
    const source = "fn f() {\n    for index in 0..10 {\n        work();\n    }\n}\n";

    try testing.expect_quiet(bounded_loops, .rust, source);
}

test "a statement label does not move the loop anchor" {
    const source = "fn f() void {\n    outer: while (true) {\n        break;\n    }\n}\n";

    try testing.expect_anchors(bounded_loops, .zig, source, &.{.{ 2, 12 }});
}

test "an optional chain and a zig unwrap are both call conditions" {
    const optional = "function f(a) {\n    while (a?.ready()) {\n        work();\n    }\n}\n";

    const unwrapped = "fn f(c: *C) void {\n    while (c.buffer.?.next()) |h| {\n" ++
        "        work(h);\n    }\n}\n";

    try expect_count_naming(.javascript, &.{ .named = "a call says stop", .source = optional }, 1);
    try expect_count_naming(.zig, &.{ .named = "a call says stop", .source = unwrapped }, 1);
}

test "a lifetime label anchors at its quote unless it opens the line" {
    const bound = "fn f() {\n    let v = 'outer: loop {\n        break 'outer 1;\n    };\n}\n";
    const opening = "fn f() {\n    'outer: loop {\n        break;\n    }\n}\n";

    try testing.expect_anchors(bounded_loops, .rust, bound, &.{.{ 2, 13 }});
    try testing.expect_anchors(bounded_loops, .rust, opening, &.{.{ 2, 13 }});
}

test "a lifetime label spans its quote and its name" {
    const source = "fn f() {\n    let v = 'outer: loop {\n        break 'outer 1;\n    };\n}\n";

    try testing.expect_spans(bounded_loops, .rust, source, &.{.{ 21, 27 }});
}

test "a zig loop whose body asserts a bound through an expectation alias is bounded" {
    const bounded = "const expect = std.testing.expect;\n\n" ++
        "test \"walk\" {\n    var it = map.iterator();\n    var count: u32 = 0;\n" ++
        "    while (it.next()) |entry| : (count += 1) {\n" ++
        "        try expect(count < count_max);\n        _ = entry;\n    }\n}\n";

    const unbounded = "const expectEqual = std.testing.expectEqual;\n\n" ++
        "test \"walk\" {\n    var it = map.iterator();\n" ++
        "    while (it.next()) |entry| {\n        try expectEqual(1, entry.value_ptr.*);\n" ++
        "    }\n}\n";

    try testing.expect_quiet(bounded_loops, .zig, bounded);
    try expect_count_naming(.zig, &.{ .named = "a call says stop", .source = unbounded }, 1);
}

test "a zig loop after an assertion through a renamed alias is exempt" {
    const renamed = "const std = @import(\"std\");\nconst check = std.debug.assert;\n\n" ++
        "fn wait(running: bool) void {\n    check(running);\n    while (running) {\n" ++
        "        std.atomic.spinLoopHint();\n    }\n}\n";

    const unrelated = "const std = @import(\"std\");\nconst check = validate;\n\n" ++
        "fn validate(condition: bool) void {\n    _ = condition;\n}\n\n" ++
        "fn wait(running: bool) void {\n    check(running);\n    while (running) {\n" ++
        "        std.atomic.spinLoopHint();\n    }\n}\n";

    try testing.expect_quiet(bounded_loops, .zig, renamed);
    try expect_count(.zig, unrelated, 1);
}

test "a for loop over a struct pattern iterates" {
    const source = "fn f(v: Vec<S>, running: bool) {\n    for S { a, b } in v {\n" ++
        "        g(a, b);\n    }\n\n    for S {\n        a,\n        b,\n    } in v\n    {\n" ++
        "        g(a, b);\n    }\n\n    while running {\n        g(1, 2);\n    }\n}\n";

    try testing.expect_anchors(bounded_loops, .rust, source, &.{.{ 14, 5 }});
}

test "a zig call loop whose condition opens with try or ends in a catch is reported" {
    const tried = "fn f(it: *Iter) !void {\n    while (try it.next()) |x| {\n        use(x);\n" ++
        "    }\n}\n";

    const caught = "fn f(it: *Iter) void {\n    while (it.next() catch null) |x| {\n" ++
        "        use(x);\n    }\n}\n";

    try expect_count_naming(.zig, &.{ .named = "a call says stop", .source = tried }, 1);
    try expect_count_naming(.zig, &.{ .named = "a call says stop", .source = caught }, 1);
}

test "a call loop behind await or the try operator is reported" {
    const rust = "async fn f(it: I) {\n    while let Some(v) = it.next().await {\n" ++
        "        work(v);\n    }\n    while let Some(v) = it.next()? {\n        work(v);\n" ++
        "    }\n}\n";

    const javascript = "async function f(it) {\n    while (await it.hasNext()) {\n" ++
        "        work();\n    }\n}\n";

    try expect_count_naming(.rust, &.{ .named = "a call says stop", .source = rust }, 2);
    try expect_count_naming(
        .javascript,
        &.{ .named = "a call says stop", .source = javascript },
        1,
    );
}

test "a zig condition holding a cast, an index, or orelse names its unwritten name" {
    const cast = "fn f(n: u32) void {\n    var i: u32 = 0;\n    while (i < @as(u32, n)) {\n" ++
        "        work();\n    }\n}\n";

    const indexed = "fn f(items: []u32) void {\n    while (items[0] > 0) {\n        work();\n" ++
        "    }\n}\n";

    const fallback = "fn f(x: ?bool) void {\n    while (x orelse false) {\n        work();\n" ++
        "    }\n}\n";

    try expect_count_naming(.zig, &.{ .named = "i is never", .source = cast }, 1);
    try expect_count_naming(.zig, &.{ .named = "items is never", .source = indexed }, 1);
    try expect_count_naming(.zig, &.{ .named = "x is never", .source = fallback }, 1);
}

test "a slice of the name handed out writes it" {
    const zig_slice = "fn f(p: *[2]u8) void {\n    while (p[0] != 1) {\n" ++
        "        shr(p[0..], 1);\n    }\n}\n";

    const zig_index = "fn f(p: *[2]u8) void {\n    while (p[0] != 1) {\n        log(p[0]);\n" ++
        "    }\n}\n";

    const go = "package main\n\nfunc f(p *[2]int) {\n\tfor p[0] != 1 {\n\t\tshr(p[:], 1)\n" ++
        "\t}\n}\n";

    const odin = "f :: proc() {\n\tp := [2]int{0, 0}\n\tfor p[0] != 1 {\n\t\tshr(p[:], 1)\n" ++
        "\t}\n}\n";

    const python = "def f(p):\n    while p[0] != 1:\n        shr(p[:], 1)\n";

    try testing.expect_quiet(bounded_loops, .zig, zig_slice);
    try testing.expect_quiet(bounded_loops, .go, go);
    try testing.expect_quiet(bounded_loops, .odin, odin);
    try expect_count_naming(.zig, &.{ .named = "p is never", .source = zig_index }, 1);
    try expect_count_naming(.python, &.{ .named = "p is never", .source = python }, 1);
}

test "a condition comparing a call with a constant reports while a bound variable stays quiet" {
    const peeked = "fn f(r: *Reader) void {\n    while (r.peek() != 0) {\n        r.advance();\n" ++
        "    }\n}\n";

    const bounded = "fn f(r: *Reader, limit: u32) void {\n    var count: u32 = 0;\n" ++
        "    while (r.peek() != 0) {\n        assert(count < limit);\n        count += 1;\n" ++
        "        r.advance();\n    }\n}\n";

    const timed = "fn f(limit: u64) void {\n    while (timer.read() < limit) {\n" ++
        "        work();\n    }\n}\n";

    const pathed = "fn f(deadline: Instant) {\n    while Instant::now() < deadline {\n" ++
        "        work();\n    }\n}\n";

    const measured = "def f(stack):\n    while len(stack) > 0:\n        work()\n";
    const python_read = "def f(stream):\n    while stream.read(4) != b\"\":\n        work()\n";

    const python_is_none = "def f(stream):\n    while stream.next() is not None:\n" ++
        "        work()\n";

    const zig_enum = "fn f(r: *Reader) void {\n    while (r.peek() != .eof) {\n" ++
        "        r.advance();\n    }\n}\n";

    try expect_count_naming(.zig, &.{ .named = "a call says stop", .source = peeked }, 1);
    try testing.expect_quiet(bounded_loops, .zig, bounded);
    try testing.expect_quiet(bounded_loops, .zig, timed);
    try testing.expect_quiet(bounded_loops, .rust, pathed);
    try expect_count_naming(.python, &.{ .named = "a call says stop", .source = measured }, 1);
    try expect_count_naming(.python, &.{ .named = "a call says stop", .source = python_read }, 1);
    try expect_count_naming(
        .python,
        &.{ .named = "a call says stop", .source = python_is_none },
        1,
    );
    try expect_count_naming(.zig, &.{ .named = "a call says stop", .source = zig_enum }, 1);
}

test "a rust path or a tuple field reads as part of a name" {
    const pathed = "fn f(state: State) {\n    while State::Running == state {\n" ++
        "        work();\n    }\n}\n";

    const counted = "fn f(mut pair: (u32, u32)) {\n    while pair.0 > 0 {\n" ++
        "        pair.0 -= 1;\n    }\n}\n";

    try expect_count_naming(.rust, &.{ .named = "state is never", .source = pathed }, 1);
    try testing.expect_quiet(bounded_loops, .rust, counted);
}

test "a zig loop body without braces is read" {
    const asserted = "fn f(it: *Iter, count_max: u32) void {\n    var count: u32 = 0;\n" ++
        "    while (it.next()) |x| : (count += 1) assert(count < count_max);\n}\n";

    const item_only = "fn f(it: *Iter) void {\n    while (it.next()) |x| assert(x > 0);\n}\n";
    const counted = "fn f(n: u32) void {\n    var i: u32 = 0;\n    while (i < n) work();\n}\n";
    const flagged = "fn f() void {\n    var done = false;\n    while (!done) wait();\n}\n";

    try testing.expect_quiet(bounded_loops, .zig, asserted);
    try expect_count_naming(.zig, &.{ .named = "a call says stop", .source = item_only }, 1);
    try expect_count_naming(.zig, &.{ .named = "i is never", .source = counted }, 1);
    try expect_count_naming(.zig, &.{ .named = "done is never", .source = flagged }, 1);
}

test "a javascript or odin loop body without braces is read" {
    const decremented = "function f(it) {\n    while (it.hasNext()) count--;\n}\n";
    const counted = "function f(n) {\n    let i = 0;\n    while (i < n) work();\n}\n";
    const flagged = "package main\n\nf :: proc(s: ^State) {\n    for !s.done do work()\n}\n";
    const called = "package main\n\nf :: proc(s: ^State) {\n    for s.next() do work()\n}\n";

    try testing.expect_quiet(bounded_loops, .javascript, decremented);
    try expect_count_naming(.javascript, &.{ .named = "i is never", .source = counted }, 1);
    try expect_count_naming(.odin, &.{ .named = "s.done is never", .source = flagged }, 1);
    try expect_count_naming(.odin, &.{ .named = "a call says stop", .source = called }, 1);
}

test "a zig labeled switch that continues its own label is a loop" {
    const looped = "fn f(start: State) void {\n    sw: switch (start) {\n" ++
        "        .a => continue :sw .b,\n        .b => continue :sw .a,\n        .done => {},\n" ++
        "    }\n}\n";

    const asserted = "fn f(start: State) void {\n    assert(true);\n    sw: switch (start) {\n" ++
        "        .a => continue :sw .b,\n        .done => {},\n    }\n}\n";

    const broken = "fn f(start: State) void {\n    sw: switch (start) {\n" ++
        "        .a => break :sw,\n        .done => {},\n    }\n}\n";

    try testing.expect_anchors(bounded_loops, .zig, looped, &.{.{ 2, 9 }});
    try expect_count_naming(.zig, &.{ .named = "no upper bound", .source = looped }, 1);
    try testing.expect_quiet(bounded_loops, .zig, asserted);
    try testing.expect_quiet(bounded_loops, .zig, broken);
}

test "a zig labeled switch that only moves forward runs each prong once" {
    const staged = "fn f(state: *State) void {\n    stage: switch (state.stage) {\n" ++
        "        .start => return open(state),\n        .specs => {\n" ++
        "            if (state.more) return spec(state);\n\n" ++
        "            continue :stage .closed;\n" ++
        "        },\n        .closed => {\n            close(state);\n        },\n    }\n}\n";

    const chained = "fn f(a: A) f64 {\n    return by: switch (a) {\n" ++
        "        .wide, .wider => if (bad(a)) continue :by .tall else a.wide,\n" ++
        "        .tall => continue :by .{ .flat = a.tall },\n" ++
        "        .flat => |flat| flat,\n    };\n}\n";

    const defaulted = "fn f(n: u8) void {\n    sw: switch (n) {\n" ++
        "        1 => continue :sw 2,\n        2 => continue :sw 9,\n" ++
        "        else => {},\n    }\n}\n";

    try testing.expect_quiet(bounded_loops, .zig, staged);
    try testing.expect_quiet(bounded_loops, .zig, chained);
    try testing.expect_quiet(bounded_loops, .zig, defaulted);
}

test "a zig labeled switch that can come back to a prong is a loop" {
    const sources = [_][]const u8{
        "fn f(s: S) void {\n    sw: switch (s) {\n        .a => continue :sw .a,\n    }\n}\n",
        "fn f(s: S) void {\n    sw: switch (s) {\n        .a => continue :sw next(s),\n" ++
            "        .b => {},\n    }\n}\n",
        "fn f(s: S) void {\n    sw: switch (s) {\n        .a => continue :sw .b,\n" ++
            "        .b => continue :sw .c,\n        .c => {\n" ++
            "            if (s.again) continue :sw .a;\n        },\n    }\n}\n",
        "fn f(s: S) void {\n    sw: switch (s) {\n        .a => continue :sw .b,\n" ++
            "        else => continue :sw .a,\n    }\n}\n",
        "fn f(s: S) void {\n    sw: switch (s) {\n        .a => continue :sw .{ .a = 1 },\n" ++
            "        .b => {},\n    }\n}\n",
        "fn f(s: S) void {\n    sw: switch (s) {\n        .a => continue :sw .b.next(),\n" ++
            "        .b => {},\n    }\n}\n",
    };

    for (sources) |source| {
        try expect_count_naming(.zig, &.{ .named = "no upper bound", .source = source }, 1);
    }
}

test "a zig labeled switch prong that guards and steps a counter bounds its cycles" {
    const machine = "fn f(state: *State) void {\n    stage: switch (state.stage) {\n" ++
        "        .machine => {\n" ++
        "            if (state.iteration == step_max) continue :stage .finished;\n\n" ++
        "            state.iteration += 1;\n\n            continue :stage .machine;\n" ++
        "        },\n        .finished => {},\n    }\n}\n";

    const asserted = "fn f(state: *State, limit: u32) void {\n" ++
        "    stage: switch (state.stage) {\n        .next => {\n" ++
        "            assert(state.iteration <= limit);\n\n" ++
        "            if (limit == state.iteration) return;\n\n" ++
        "            state.iteration += 1;\n\n            continue :stage .item;\n" ++
        "        },\n        .item => continue :stage .next,\n    }\n}\n";

    const risen = "fn f(state: *State, limit: u32) void {\n" ++
        "    stage: switch (state.stage) {\n        .next => {\n" ++
        "            if (state.count >= limit) break :stage;\n\n" ++
        "            state.count += 1;\n\n            continue :stage .next;\n" ++
        "        },\n    }\n}\n";

    const helped = "fn f(state: *State) void {\n    stage: switch (state.stage) {\n" ++
        "        .items => {\n            if (closed(&state.iteration)) {\n" ++
        "                finish();\n\n                return;\n            }\n\n" ++
        "            continue :stage .item;\n        },\n" ++
        "        .item => continue :stage .items,\n    }\n}\n\n" ++
        "fn closed(iteration: *u32) bool {\n    assert(iteration.* <= step_max);\n\n" ++
        "    if (iteration.* == step_max) return true;\n\n    iteration.* += 1;\n\n" ++
        "    return done();\n}\n";

    const negated = "fn f(parser: *Parser, state: *State) void {\n" ++
        "    stage: switch (state.stage) {\n        .next => {\n" ++
        "            if (!parser.opened(state)) return;\n\n" ++
        "            continue :stage .next;\n        },\n    }\n}\n\n" ++
        "fn opened(parser: *Parser, state: *State) bool {\n" ++
        "    if (state.iteration == parser.steps()) return false;\n\n" ++
        "    state.iteration += 1;\n\n    return parser.more();\n}\n";

    try testing.expect_quiet(bounded_loops, .zig, machine);
    try testing.expect_quiet(bounded_loops, .zig, asserted);
    try testing.expect_quiet(bounded_loops, .zig, risen);
    try testing.expect_quiet(bounded_loops, .zig, helped);
    try testing.expect_quiet(bounded_loops, .zig, negated);
}

test "a zig labeled switch counter guard leaves other cycles and its way out unbounded" {
    const sources = [_][]const u8{
        "fn f(state: *State) void {\n    stage: switch (state.stage) {\n" ++
            "        .machine => {\n" ++
            "            if (state.iteration == step_max) continue :stage .other;\n\n" ++
            "            state.iteration += 1;\n\n            continue :stage .machine;\n" ++
            "        },\n        .other => continue :stage .machine,\n    }\n}\n",
        "fn f(state: *State) void {\n    stage: switch (state.stage) {\n" ++
            "        .a => continue :stage .b,\n        .b => continue :stage .a,\n" ++
            "        .c => {\n            if (state.iteration == step_max) return;\n\n" ++
            "            state.iteration += 1;\n\n            continue :stage .a;\n" ++
            "        },\n    }\n}\n",
        "fn f(state: *State) void {\n    stage: switch (state.stage) {\n" ++
            "        .a => {\n            if (state.iteration == step_max) return;\n\n" ++
            "            continue :stage .a;\n        },\n    }\n}\n",
        "fn f(state: *State) void {\n    stage: switch (state.stage) {\n" ++
            "        .a => {\n            if (state.iteration == step_max) log();\n\n" ++
            "            state.iteration += 1;\n\n            continue :stage .a;\n" ++
            "        },\n    }\n}\n",
        "fn f(state: *State) void {\n    stage: switch (state.stage) {\n" ++
            "        .a => {\n            if (state.skip) continue :stage .a;\n" ++
            "            if (state.iteration == step_max) return;\n\n" ++
            "            state.iteration += 1;\n\n            continue :stage .a;\n" ++
            "        },\n    }\n}\n",
        "fn f(state: *State) void {\n    stage: switch (state.stage) {\n" ++
            "        .a => {\n            if (state.iteration < step_max) return;\n\n" ++
            "            state.iteration += 1;\n\n            continue :stage .a;\n" ++
            "        },\n    }\n}\n",
        "fn f(state: *State) void {\n    stage: switch (state.stage) {\n" ++
            "        .items => {\n            if (closed(&state.iteration)) return;\n\n" ++
            "            continue :stage .items;\n        },\n    }\n}\n\n" ++
            "fn closed(iteration: *u32) bool {\n" ++
            "    if (iteration.* == step_max) return false;\n\n    iteration.* += 1;\n\n" ++
            "    return done();\n}\n",
        "fn f(state: *State, buffer: *Buffer) void {\n" ++
            "    stage: switch (state.stage) {\n        .a => {\n" ++
            "            if (filled(buffer)) return;\n\n            continue :stage .a;\n" ++
            "        },\n    }\n}\n\n" ++
            "fn filled(buffer: *Buffer) bool {\n    return buffer.read();\n}\n",
        "fn f(parser: *Parser, state: *State) void {\n" ++
            "    stage: switch (state.stage) {\n        .items => {\n" ++
            "            if (parser.list_closed(&state.iteration, .paren_close)) return;\n\n" ++
            "            continue :stage .items;\n        },\n    }\n}\n",
    };

    for (sources) |source| {
        try expect_count_naming(.zig, &.{ .named = "no upper bound", .source = source }, 1);
    }
}

test "a python binding in the body rebinds the condition name" {
    const sources = [_][]const u8{
        "def f(n):\n    while n:\n        if (n := step()):\n            pass\n",
        "def f(n):\n    while n:\n        n: int = step()\n",
        "def f(n, items):\n    while n:\n        for n in items:\n            pass\n",
        "def f(n, x):\n    while n:\n        with open(x) as n:\n            pass\n",
        "def f(n):\n    while n:\n        try:\n            pass\n        except E as n:\n" ++
            "            pass\n",
        "def f(n):\n    while n:\n        import n\n",
    };

    for (sources) |source| {
        try testing.expect_quiet(bounded_loops, .python, source);
    }
}

test "a python store to an outer name in the body rebinds the condition name" {
    const stores = [_][]const u8{
        "n = step()",
        "n += 1",
        "n, x = step()",
        "(n := step())",
        "for n in items:\n                pass",
        "with x as n:\n                pass",
    };

    var buffer: [256]u8 = undefined;

    for (stores) |store| {
        const sources = [_][]const u8{
            "n = 1\n\n\ndef f(x, items):\n    global n\n\n    if x:\n        while n:\n" ++
                "            ",
            "def g(x, items):\n    n = 1\n\n    def f():\n        nonlocal n\n\n" ++
                "        while n:\n            ",
        };

        for (sources) |head| {
            const source = try std.mem.print(&buffer, "{s}{s}\n", .{ head, store });

            try testing.expect_quiet(bounded_loops, .python, source);
        }
    }
}

test "a python read of an outer name in the body leaves the condition name" {
    const sources = [_][]const u8{
        "n = 1\n\n\ndef f():\n    global n\n\n    while n:\n        print(n)\n",
        "n = 1\n\n\ndef f():\n    while n:\n\n        def g():\n            n = 2\n",
    };

    for (sources) |source| {
        try expect_count_naming(.python, &.{ .named = "n is never", .source = source }, 1);
    }
}

test "a python walrus over a call is a call loop" {
    const source = "def f(fp):\n    while data := fp.read(8192):\n        work(data)\n";

    try expect_count_naming(.python, &.{ .named = "a call says stop", .source = source }, 1);
}

test "a python itertools source is judged by the itertools imports" {
    const timed = "from itertools import repeat\n\ndef f():\n    for x in repeat(0, 5):\n" ++
        "        work(x)\n";

    const sliced = "from itertools import cycle, islice\n\ndef f(items):\n" ++
        "    for x in islice(cycle(items), 10):\n        work(x)\n";

    const counted = "from itertools import count\n\ndef f():\n    for x in count():\n" ++
        "        work(x)\n";

    const qualified = "def f():\n    for x in itertools.repeat(0):\n        work(x)\n";
    const walked = "def f(node):\n    for s in successors(node):\n        work(s)\n";

    const local = "def count():\n    return 3\n\n\ndef f():\n    for i in range(count()):\n" ++
        "        work(i)\n";

    try testing.expect_quiet(bounded_loops, .python, timed);
    try testing.expect_quiet(bounded_loops, .python, sliced);
    try expect_count_naming(.python, &.{ .named = "never ends", .source = counted }, 1);
    try expect_count_naming(.python, &.{ .named = "never ends", .source = qualified }, 1);
    try testing.expect_quiet(bounded_loops, .python, walked);
    try testing.expect_quiet(bounded_loops, .python, local);
}

test "a python write to another binding of the name is no write" {
    const sources = [_][]const u8{
        "def f(n, obj):\n    while n:\n        obj.n = 0\n",
        "def f(n, m):\n    while n:\n        m.n.x = 1\n",
        "def f(n):\n    while n:\n        def g():\n            n = 0\n",
        "def f(n):\n    while n:\n        h = lambda n=1: n\n",
        "def f(n, xs):\n    while n:\n        ys = [n for n in xs]\n",
    };

    for (sources) |source| {
        try expect_count_naming(.python, &.{ .named = "n is never", .source = source }, 1);
    }
}

test "a python operator or attribute read after the name is no write" {
    const sources = [_][]const u8{
        "def f(n):\n    while n:\n        print(n + 1)\n",
        "def f(n):\n    while n:\n        print(n - 1)\n",
        "def f(n):\n    while n:\n        print(n % 2)\n",
        "def f(n):\n    while n:\n        print(n | 2)\n",
        "def f(n):\n    while n:\n        x = n.value\n",
    };

    const popped = "def f(n):\n    while n:\n        n.pop()\n";

    for (sources) |source| {
        try expect_count_naming(.python, &.{ .named = "n is never", .source = source }, 1);
    }

    try testing.expect_quiet(bounded_loops, .python, popped);
}

test "an assertion before a labeled or inline loop exempts it" {
    const sources = [_][]const u8{
        "fn f() void {\n    assert(true);\n    outer: while (true) {\n        break :outer;\n" ++
            "    }\n}\n",
        "fn f() void {\n    assert(running);\n    outer: while (running) {}\n}\n",
        "fn f(it: *Iter) void {\n    assert(true);\n    outer: while (it.next()) |x| {}\n}\n",
        "fn f() void {\n    assert(true);\n    inline while (true) {\n        break;\n    }\n}\n",
    };

    for (sources) |source| {
        try testing.expect_quiet(bounded_loops, .zig, source);
    }
}

test "a body that passes the address of the condition name writes it" {
    const zig = "fn f(r: *R, mask: u32) void {\n    var n: u32 = 1;\n    while (n > 0) {\n" ++
        "        r.read(&n);\n    }\n    while (n > 0) {\n        const m = mask & n;\n" ++
        "        use(m);\n    }\n    while (n > 0) {\n        const p = r.* & n;\n" ++
        "        use(p);\n    }\n}\n";

    const rust = "fn f() {\n    let mut n = 1;\n    while n > 0 {\n        read(&mut n);\n" ++
        "    }\n    while n > 0 {\n        show(&n);\n    }\n}\n";

    const go = "package main\n\nfunc f() {\n\tn := 1\n\tfor n > 0 {\n\t\tread(&n)\n\t}\n}\n";

    try expect_count(.zig, zig, 2);
    try expect_count(.rust, rust, 1);
    try testing.expect_quiet(bounded_loops, .go, go);
}

test "an assignment through a member, an index, or a pointer writes the name" {
    const member = "def f(n):\n    while n:\n        n.x = 1\n";
    const indexed = "def f(batches):\n    while batches:\n        batches[0:3000] = []\n";
    const pointed = "fn f(p: *u32) void {\n    while (p.* > 0) {\n        p.* = 0;\n    }\n}\n";

    try testing.expect_quiet(bounded_loops, .python, member);
    try testing.expect_quiet(bounded_loops, .python, indexed);
    try testing.expect_quiet(bounded_loops, .zig, pointed);
}

test "a rust tuple pattern holding a struct pattern still iterates" {
    const source = "fn f(scope: S) {\n    for (name, Item { def, vis }) in scope.types() {\n" ++
        "        push(name, def, vis);\n    }\n}\n";

    try testing.expect_quiet(bounded_loops, .rust, source);
}

test "a python constant condition holds no name" {
    const never = "def f():\n    while False:\n        yield None\n";
    const none = "def f():\n    while None:\n        work()\n";

    try testing.expect_quiet(bounded_loops, .python, never);
    try testing.expect_quiet(bounded_loops, .python, none);
}

test "a rising counter guard bounds a call loop" {
    const zig_quiet = [_][]const u8{
        "fn f(walker: *Walker) !void {\n    var entry_count: u32 = 0;\n" ++
            "    while (try walker.next()) |entry| {\n        entry_count += 1;\n" ++
            "        if (entry_count > entry_count_max) return error.EntriesTooMany;\n" ++
            "        visit(entry);\n    }\n}\n",
        "fn f(walker: *Walker) void {\n    var count: u32 = 0;\n" ++
            "    while (walker.next()) |entry| : (count += 1) {\n" ++
            "        if (count == count_max) break;\n        visit(entry);\n    }\n}\n",
        "fn f(walker: *Walker) void {\n    var count: u32 = 0;\n" ++
            "    while (walker.next()) |entry| {\n        count += 1;\n" ++
            "        if (count_max <= count) {\n            log();\n            break;\n" ++
            "        }\n        visit(entry);\n    }\n}\n",
    };

    const python_quiet = "def f(stream, attempts_max):\n    attempts = 0\n" ++
        "    while stream.next():\n        attempts += 1\n" ++
        "        if attempts > attempts_max:\n            raise RuntimeError(\"limit\")\n";

    const zig_bad = [_][]const u8{
        "fn f(walker: *Walker) void {\n    var count: u32 = 0;\n" ++
            "    while (walker.next()) |entry| {\n        count += 1;\n" ++
            "        if (count < count_max) break;\n        visit(entry);\n    }\n}\n",
        "fn f(walker: *Walker) void {\n    var count: u32 = 0;\n" ++
            "    while (walker.next()) |entry| {\n        count += 1;\n" ++
            "        if (count > count_max) log();\n        visit(entry);\n    }\n}\n",
        "fn f(walker: *Walker) void {\n    var count: u32 = 0;\n" ++
            "    while (walker.next()) |entry| {\n        count += 1;\n" ++
            "        if (count > count_max and ok) break;\n        visit(entry);\n    }\n}\n",
        "fn f(walker: *Walker) void {\n    while (walker.next()) |entry| {\n" ++
            "        var count: u32 = 0;\n        count += 1;\n" ++
            "        if (count > count_max) break;\n        visit(entry);\n    }\n}\n",
    };

    for (zig_quiet) |source| try testing.expect_quiet(bounded_loops, .zig, source);
    try testing.expect_quiet(bounded_loops, .python, python_quiet);
    for (zig_bad) |source| try expect_count(.zig, source, 1);
}

test "a body bound applies to every loop condition" {
    const zig_quiet = [_][]const u8{
        "fn f(simulation: *Sim) void {\n    var ticks: u32 = 0;\n" ++
            "    while (!simulation.done) {\n        assert(ticks < ticks_max);\n" ++
            "        ticks += 1;\n        step(simulation);\n    }\n}\n",
        "fn f() !void {\n    var attempts: u32 = 0;\n    while (true) {\n" ++
            "        attempts += 1;\n" ++
            "        if (attempts > attempts_max) return error.Timeout;\n    }\n}\n",
    };

    const python_quiet = "def f(attempts_max):\n    attempts = 0\n    while True:\n" ++
        "        attempts += 1\n        if attempts > attempts_max:\n" ++
        "            raise TimeoutError(\"timed out\")\n";

    const javascript_quiet = "function f(max) {\n    let n = 0;\n    do {\n        n += 1;\n" ++
        "        if (n >= max) break;\n    } while (true);\n}\n";

    const zig_bad = "fn f(limit: u32) void {\n    while (true) {\n        assert(limit > 0);\n" ++
        "        break;\n    }\n}\n";

    for (zig_quiet) |source| try testing.expect_quiet(bounded_loops, .zig, source);
    try testing.expect_quiet(bounded_loops, .python, python_quiet);
    try testing.expect_quiet(bounded_loops, .javascript, javascript_quiet);
    try expect_count(.zig, zig_bad, 1);
}

test "a call loop assertion must bound a stepped counter or mutated container" {
    const zig_quiet = [_][]const u8{
        "fn f(it: *Iter) void {\n    var count: u32 = 0;\n    while (it.next()) |item| {\n" ++
            "        assert(count < count_max);\n        count += 1;\n        work(item);\n" ++
            "    }\n}\n",
        "fn f(walker: *Walker, sources: *List) !void {\n" ++
            "    while (try walker.next()) |entry| {\n" ++
            "        assert(sources.items.len < file_count_max);\n" ++
            "        try sources.append(entry);\n    }\n}\n",
    };

    const zig_bad = [_][]const u8{
        "fn f(it: *Iter) void {\n    while (it.next()) |item| {\n        assert(it.open);\n" ++
            "        work(item);\n    }\n}\n",
        "fn f(it: *Iter) void {\n    var count: u32 = 0;\n    while (it.next()) |item| {\n" ++
            "        count += 1;\n        assert(count > 0);\n        work(item);\n    }\n}\n",
        "fn f(it: *Iter) void {\n    var count: u32 = 0;\n    while (it.next()) |item| {\n" ++
            "        count += 1;\n        assert(count < count_max or ok);\n" ++
            "        work(item);\n    }\n}\n",
    };

    const python_bad = "def f(stream):\n    while item := stream.read():\n" ++
        "        assert item\n";

    for (zig_quiet) |source| try testing.expect_quiet(bounded_loops, .zig, source);
    for (zig_bad) |source| try expect_count(.zig, source, 1);
    try expect_count(.python, python_bad, 1);
}

test "a call loop is caught behind stacked prefixes, dereferences, and grouped receivers" {
    const zig_sources = [_][]const u8{
        "fn f(queue: *Queue) !void {\n    while (!try queue.drained()) {\n        step();\n" ++
            "    }\n}\n",
        "fn f(parser: *Parser) void {\n    while (parser.lexer.?.next()) |token| {\n" ++
            "        use(token);\n    }\n}\n",
        "fn f(it: **Iter) void {\n    while (it.*.next()) |item| {\n        use(item);\n" ++
            "    }\n}\n",
    };

    const python_sources = [_][]const u8{
        "async def f(queue):\n    while not await queue.drained():\n        work()\n",
        "async def f(stream):\n    while data := await stream.read():\n        work(data)\n",
        "def f(folder, name):\n    while (folder / name).exists():\n        work()\n",
    };

    for (zig_sources) |source| {
        try expect_count_naming(.zig, &.{ .named = "a call says stop", .source = source }, 1);
    }

    for (python_sources) |source| {
        try expect_count_naming(.python, &.{ .named = "a call says stop", .source = source }, 1);
    }
}

test "a destructuring with declarations or members writes the condition name" {
    const zig_quiet = [_][]const u8{
        "fn f(start: u32) void {\n    var rest = start;\n    while (rest > 0) {\n" ++
            "        rest, const digit = split(rest);\n        use(digit);\n    }\n}\n",
        "fn f(start: u32) void {\n    var rest = start;\n    while (rest > 0) {\n" ++
            "        rest, var digit: u8 = split(rest);\n        use(digit);\n    }\n}\n",
        "fn f(self: *State, start: u32) void {\n    var rest = start;\n    while (rest > 0) {\n" ++
            "        rest, self.digit = split(rest);\n    }\n}\n",
        "fn f(self: *State) void {\n    while (self.rest > 0) {\n" ++
            "        self.rest, const digit = split(self.rest);\n        use(digit);\n    }\n}\n",
    };

    const python_quiet = "def f(self):\n    while self.rest > 0:\n" ++
        "        self.rest, digit = divmod(self.rest, 10)\n        use(digit)\n";

    const python_bad = "def f(self):\n    while self.rest > 0:\n" ++
        "        work(self.rest, digit=10)\n";

    for (zig_quiet) |source| try testing.expect_quiet(bounded_loops, .zig, source);
    try testing.expect_quiet(bounded_loops, .python, python_quiet);
    try expect_count_naming(.python, &.{ .named = "self.rest is never", .source = python_bad }, 1);
}

test "a dotted condition path is not written by a sibling field or another object" {
    const zig_bad = "fn f(queue: *Queue) void {\n    while (queue.pending > 0) {\n" ++
        "        queue.seen += 1;\n    }\n}\n";

    const zig_quiet = [_][]const u8{
        "fn f(queue: *Queue) void {\n    while (queue.pending > 0) {\n" ++
            "        queue.pending -= 1;\n    }\n}\n",
        "fn f(queue: *Queue) void {\n    while (queue.pending > 0) {\n" ++
            "        queue.step();\n    }\n}\n",
        "fn f(start: Queue) void {\n    var queue = start;\n    while (queue.pending > 0) {\n" ++
            "        drain(&queue);\n    }\n}\n",
    };

    const python_bad = "def f(node, other):\n    while node.depth > 0:\n" ++
        "        other.depth = 1\n";

    const python_quiet = "def f(node):\n    while node.depth > 0:\n" ++
        "        node = node.parent\n";

    try expect_count_naming(.zig, &.{ .named = "queue.pending is never", .source = zig_bad }, 1);
    for (zig_quiet) |source| try testing.expect_quiet(bounded_loops, .zig, source);
    try expect_count_naming(.python, &.{ .named = "node.depth is never", .source = python_bad }, 1);
    try testing.expect_quiet(bounded_loops, .python, python_quiet);
}

test "an assertion before a loop matches the whole condition or a conjunct" {
    const python_bad = [_][]const u8{
        "def f(running, running_count):\n    assert running_count\n    while running:\n" ++
            "        work()\n",
        "def f(items, items_left):\n    assert items_left > 0\n    while items:\n" ++
            "        work()\n",
        "def f(ready):\n    assert not ready\n    while ready:\n        work()\n",
    };

    const zig_bad = [_][]const u8{
        "fn f(s: S, state: S) void {\n    assert(state == .ready);\n    sw: switch (s) {\n" ++
            "        .a => continue :sw .a,\n    }\n}\n",
        "fn f(ready: bool) void {\n    assert(!ready);\n    while (ready) {\n        work();\n" ++
            "    }\n}\n",
        "fn f(near: bool, state: S) void {\n    assert(near or state == .value);\n" ++
            "    parse: switch (state) {\n        .value => continue :parse .value,\n    }\n}\n",
    };

    const zig_quiet = "fn f(running: bool, limit: u32) void {\n" ++
        "    assert(running and limit > 0);\n    while (running) {\n        work();\n    }\n}\n";

    for (python_bad) |source| try expect_count(.python, source, 1);
    for (zig_bad) |source| try expect_count(.zig, source, 1);
    try testing.expect_quiet(bounded_loops, .zig, zig_quiet);
}

test "a zig for loop over a slice call is not an endless iterator" {
    const source = "fn f(graph: *Graph, node: u32) void {\n" ++
        "    for (successors(graph, node)) |next| {\n        visit(next);\n    }\n" ++
        "    for (repeat(node)) |item| {\n        visit(item);\n    }\n}\n";

    try testing.expect_quiet(bounded_loops, .zig, source);
}

test "a zig labeled switch matches operands by value and range" {
    const cyclic = [_][]const u8{
        "fn f(n: u8) void {\n    sw: switch (n) {\n        1...5 => continue :sw 3,\n" ++
            "        else => {},\n    }\n}\n",
        "fn f(n: u8) void {\n    sw: switch (n) {\n        1...5 => continue :sw 6,\n" ++
            "        6 => continue :sw 2,\n        else => {},\n    }\n}\n",
        "fn f(n: u8) void {\n    sw: switch (n) {\n        1 => continue :sw 0x02,\n" ++
            "        2 => continue :sw 1,\n        else => {},\n    }\n}\n",
        "fn f(c: u8) void {\n    sw: switch (c) {\n        'a'...'c' => continue :sw 'b',\n" ++
            "        else => {},\n    }\n}\n",
        "fn f(flag: bool) void {\n    sw: switch (flag) {\n" ++
            "        true => continue :sw false,\n        false => continue :sw true,\n    }\n}\n",
    };

    const forward = [_][]const u8{
        "fn f(stage: Stage) void {\n    sw: switch (stage) {\n" ++
            "        .open => continue :sw Stage.closed,\n        .closed => {},\n    }\n}\n",
        "fn f(stage: Stage) void {\n    sw: switch (stage) {\n" ++
            "        .open => continue :sw (.closed),\n        .closed => {},\n    }\n}\n",
        "fn f(c: u8) void {\n    sw: switch (c) {\n        'a' => continue :sw 'b',\n" ++
            "        'b' => {},\n        else => {},\n    }\n}\n",
        "fn f(flag: bool) void {\n    sw: switch (flag) {\n" ++
            "        true => continue :sw false,\n        false => {},\n    }\n}\n",
        "fn f(n: u8) void {\n    sw: switch (n) {\n        1...5 => continue :sw 6,\n" ++
            "        6 => {},\n        else => {},\n    }\n}\n",
    };

    for (cyclic) |source| {
        try expect_count_naming(.zig, &.{ .named = "no upper bound", .source = source }, 1);
    }

    for (forward) |source| try testing.expect_quiet(bounded_loops, .zig, source);
}

test "a python itertools source follows its import binding and alias" {
    const quiet = [_][]const u8{
        "from graph import cycle\n\ndef f(start):\n    for node in cycle(start):\n" ++
            "        visit(node)\n",
        "def f():\n    for index in count():\n        visit(index)\n",
        "from itertools import repeat as rep\n\ndef f():\n    for x in rep(0, 5):\n" ++
            "        work(x)\n",
        "import itertools as it\n\ndef f(items):\n    for x in it.islice(it.cycle(items), 8):\n" ++
            "        work(x)\n",
    };

    const endless = [_][]const u8{
        "import itertools as it\n\ndef f():\n    for index in it.count():\n" ++
            "        work(index)\n",
        "from itertools import count as counter\n\ndef f():\n    for index in counter():\n" ++
            "        work(index)\n",
        "from itertools import repeat as rep\n\ndef f():\n    for x in rep(0):\n" ++
            "        work(x)\n",
        "from itertools import *\n\ndef f():\n    for index in count():\n        work(index)\n",
    };

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .python, source);

    for (endless) |source| {
        try expect_count_naming(.python, &.{ .named = "never ends", .source = source }, 1);
    }
}

test "a python heapq heappop drains a list condition" {
    const quiet = [_][]const u8{
        "import heapq\n\ndef f(heap):\n    while heap:\n        work(heapq.heappop(heap))\n",
        "import heapq as hq\n\ndef f(self):\n    while self.heap:\n" ++
            "        work(hq.heappop(self.heap))\n",
        "from heapq import heappop as pop\n\ndef f(heap):\n    while heap:\n" ++
            "        work(pop(heap))\n",
    };

    const bad = [_][]const u8{
        "import heapq\n\ndef f(heap, other):\n    while heap:\n" ++
            "        work(heapq.heappop(other))\n",
        "import heapq\n\ndef f(heap, item):\n    while heap:\n" ++
            "        heapq.heappush(heap, item)\n",
        "from other import heappop\n\ndef f(heap):\n    while heap:\n        heappop(heap)\n",
    };

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .python, source);

    for (bad) |source| {
        try expect_count_naming(.python, &.{ .named = "heap is never", .source = source }, 1);
    }
}

test "a zig continue expression block is not mistaken for the loop body" {
    const quiet = [_][]const u8{
        "fn f(n: u32) void {\n    var i: u32 = 0;\n" ++
            "    while (i < n) : ({ use(1); }) {\n        i += 1;\n    }\n}\n",
        "fn f(it: *Iter) void {\n    var count: u32 = 0;\n" ++
            "    while (it.next()) |item| : ({ use(1); }) {\n        count += 1;\n" ++
            "        assert(count <= count_max);\n        work(item);\n    }\n}\n",
        "fn f(n: u32) void {\n    var i: u32 = 0;\n    var j: u32 = 0;\n" ++
            "    while (i < n) : ({ i += 1; j += 1; }) {\n        use(j);\n    }\n}\n",
    };

    const bad = "fn f(it: *Iter) void {\n    var count: u32 = 0;\n" ++
        "    while (it.next()) |item| : ({ count += 1; assert(count <= count_max); }) {\n" ++
        "        work(item);\n    }\n}\n";

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .zig, source);
    try expect_count_naming(.zig, &.{ .named = "a call says stop", .source = bad }, 1);
}

test "a bare decrement or non-monotonic counter does not bound an endless loop" {
    const bare_decrement = "fn f(remaining_in: u32) void {\n    var remaining = remaining_in;\n" ++
        "    while (true) {\n        remaining -= 1;\n        work(remaining);\n    }\n}\n";

    const non_monotonic = "fn f(input: u8) void {\n    var index: usize = 0;\n" ++
        "    while (true) {\n        switch (input) {\n" ++
        "            0 => if (index == 0) return,\n" ++
        "            1 => index += 1,\n" ++
        "            2 => index -= 1,\n" ++
        "            else => {},\n        }\n    }\n}\n";

    try expect_count(.zig, bare_decrement, 1);
    try expect_count(.zig, non_monotonic, 1);
}

test "odin channel receive loop still reports while zig slice for loop stays quiet" {
    const odin_channel = "package main\n\nf :: proc(host: ^Chan) {\n" ++
        "    for message in chan.recv(host) {\n        work(message)\n    }\n}\n";

    const zig_slice = "fn f(graph: Graph, node: u32) void {\n" ++
        "    for (successors(graph, node)) |next| {\n        work(next);\n    }\n}\n";

    try expect_count(.odin, odin_channel, 1);
    try testing.expect_quiet(bounded_loops, .zig, zig_slice);
}

test "a zig labeled switch matches error tags and conditional continue targets" {
    const quiet = [_][]const u8{
        "fn f(first: anyerror) u32 {\n    return sw: switch (first) {\n" ++
            "        error.Open => continue :sw error.Closed,\n" ++
            "        error.Closed => 1,\n        else => 2,\n    };\n}\n",
        "fn f(first: anyerror) u32 {\n    return sw: switch (first) {\n" ++
            "        error.Open => continue :sw error.Missing,\n" ++
            "        error.Closed => 1,\n        else => 2,\n    };\n}\n",
        "fn f(first: State) u32 {\n    return sw: switch (first) {\n" ++
            "        .open => continue :sw if (ready()) .closed else .failed,\n" ++
            "        .closed => 1,\n        .failed => 2,\n    };\n}\n",
        "fn f(first: State, opt: ?u32) u32 {\n    return sw: switch (first) {\n" ++
            "        .open => continue :sw (if (ready()) .closed else if (opt) |_| .retried " ++
            "else .failed),\n        .closed => 1,\n        .retried => 2,\n" ++
            "        .failed => 3,\n    };\n}\n",
        "fn f(first: anyerror) u32 {\n    return sw: switch (first) {\n" ++
            "        error.Open => continue :sw if (ready()) error.Closed else error.Failed,\n" ++
            "        error.Closed => 1,\n        error.Failed => 2,\n        else => 3,\n" ++
            "    };\n}\n",
    };

    const reported = [_][]const u8{
        "fn f(first: anyerror) u32 {\n    return sw: switch (first) {\n" ++
            "        error.Open => continue :sw error.Closed,\n" ++
            "        error.Closed => continue :sw error.Open,\n        else => 2,\n    };\n}\n",
        "fn f(first: State) u32 {\n    return sw: switch (first) {\n" ++
            "        .open => continue :sw if (ready()) .open else .closed,\n" ++
            "        .closed => 1,\n    };\n}\n",
        "fn f(first: State) u32 {\n    return sw: switch (first) {\n" ++
            "        .open => continue :sw if (ready()) .closed else next(first),\n" ++
            "        .closed => 1,\n        else => 2,\n    };\n}\n",
    };

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .zig, source);

    for (reported) |source| {
        try expect_count_naming(.zig, &.{ .named = "no upper bound", .source = source }, 1);
    }
}

test "a body counter guard and step must run unconditionally without resets" {
    const zig_bad = [_][]const u8{
        "fn f(source: *Source) !void {\n    var count: u32 = 0;\n    while (true) {\n" ++
            "        const item = source.take();\n        if (item.failed) {\n" ++
            "            if (count == count_max) return error.Full;\n            count += 1;\n" ++
            "        }\n        use(item);\n    }\n}\n",
        "fn f(source: *Source) !void {\n    var count: u32 = 0;\n    while (true) {\n" ++
            "        const item = source.take();\n" ++
            "        if (count == count_max) return error.Full;\n" ++
            "        if (item.failed) count += 1;\n        use(item);\n    }\n}\n",
        "fn f(source: *Source) !void {\n    var count: u32 = 0;\n    while (true) {\n" ++
            "        const item = source.take();\n        if (item.failed) {\n" ++
            "            if (count == count_max) return error.Full;\n        }\n" ++
            "        count += 1;\n        use(item);\n    }\n}\n",
        "fn f(source: *Source) !void {\n    var count: u32 = 0;\n    while (true) {\n" ++
            "        const item = source.take();\n        if (item.skipped) continue;\n" ++
            "        if (count == count_max) return error.Full;\n        count += 1;\n" ++
            "        use(item);\n    }\n}\n",
        "fn f(source: *Source) !void {\n    var count: u32 = 0;\n" ++
            "    while (source.next()) |item| : (count += 1) {\n" ++
            "        if (item.skipped) continue;\n" ++
            "        if (count == count_max) return error.Full;\n        use(item);\n    }\n}\n",
        "fn f(source: *Source) !void {\n    var count: u32 = 0;\n    while (true) {\n" ++
            "        const item = source.take();\n        if (item.good) count = 0;\n" ++
            "        if (count == count_max) return error.Full;\n        count += 1;\n" ++
            "        use(item);\n    }\n}\n",
    };

    const python_bad = [_][]const u8{
        "def f(work):\n    retries = 0\n    while True:\n        try:\n" ++
            "            work()\n        except OSError:\n            if retries > 3:\n" ++
            "                raise\n            retries += 1\n",
        "def f(source):\n    count = 0\n    while True:\n        item = source.take()\n" ++
            "        if item.skipped:\n            continue\n        if count == 10:\n" ++
            "            break\n        count += 1\n",
    };

    const zig_quiet = [_][]const u8{
        "fn f(source: *Source) !void {\n    var count: u32 = 0;\n    while (true) {\n" ++
            "        const item = source.take();\n" ++
            "        if (count == count_max) return error.Full;\n        count += 1;\n" ++
            "        if (item.skipped) continue;\n        use(item);\n    }\n}\n",
        "fn f(source: *Source) !void {\n    var count: u32 = 0;\n" ++
            "    while (source.next()) |item| : (count += 1) {\n" ++
            "        if (count == count_max) return error.Full;\n" ++
            "        if (item.skipped) continue;\n        use(item);\n    }\n}\n",
        "fn f(source: *Source) !void {\n    var count: u32 = 0;\n    while (true) {\n" ++
            "        if (source.done()) {\n            return;\n        } else {\n" ++
            "            if (count == count_max) return error.Full;\n            count += 1;\n" ++
            "        }\n    }\n}\n",
        "fn f(source: *Source, first: State) !void {\n    var count: u32 = 0;\n" ++
            "    while (true) {\n        sw: switch (first) {\n" ++
            "            .a => continue :sw .b,\n            .b => {},\n        }\n" ++
            "        if (count == count_max) return error.Full;\n        count += 1;\n" ++
            "        use(source);\n    }\n}\n",
    };

    const python_quiet = [_][]const u8{
        "def f(work):\n    retries = 0\n    while True:\n        try:\n" ++
            "            return work()\n        except OSError:\n            if retries > 3:\n" ++
            "                raise\n            retries += 1\n",
        "def f(source):\n    retries = 0\n    while True:\n        if source.ready():\n" ++
            "            return source.take()\n        else:\n            if retries > 3:\n" ++
            "                raise RuntimeError()\n            retries += 1\n",
    };

    for (zig_bad) |source| try expect_count(.zig, source, 1);
    for (python_bad) |source| try expect_count(.python, source, 1);
    for (zig_quiet) |source| try testing.expect_quiet(bounded_loops, .zig, source);
    for (python_quiet) |source| try testing.expect_quiet(bounded_loops, .python, source);
}

test "a pointer argument or receiver field bounds a zig call loop" {
    const quiet = [_][]const u8{
        "fn f(parser: *Parser) void {\n    var count: u32 = 0;\n" ++
            "    while (parser.iterate(&count)) {\n        assert(count <= count_max);\n" ++
            "        use();\n    }\n}\n",
        "fn f() void {\n    var count: u32 = 0;\n    while (open(&count, count_max)) {\n" ++
            "        assert(count <= count_max);\n        use();\n    }\n}\n",
        "fn f(source: *Source) void {\n    var count: u32 = 0;\n" ++
            "    while (source.next()) |item| {\n        bump(&count);\n" ++
            "        assert(count <= count_max);\n        use(item);\n    }\n}\n",
        "fn f(source: *Source) void {\n    while (source.next()) |item| {\n" ++
            "        assert(source.index <= source.items.len);\n        use(item);\n    }\n}\n",
        "fn f(source: *Source) void {\n    while (source.next()) |item| {\n" ++
            "        if (source.index >= source.items.len) break;\n        use(item);\n    }\n}\n",
    };

    const bad = [_][]const u8{
        "fn f() void {\n    var count: u32 = 0;\n    while (open(&count, count_max)) {\n" ++
            "        assert(count > 0);\n        use();\n    }\n}\n",
        "fn f(source: *Source, ok: bool) void {\n    var count: u32 = 0;\n" ++
            "    while (source.next()) |item| {\n        if (ok) bump(&count);\n" ++
            "        assert(count <= count_max);\n        use(item);\n    }\n}\n",
        "fn f(source: *Source) void {\n    while (source.next()) |item| {\n" ++
            "        use(&item);\n        assert(item < 10);\n    }\n}\n",
        "fn f(source: *Source) void {\n    while (source.next()) |item| {\n" ++
            "        assert(source.state != .broken);\n        use(item);\n    }\n}\n",
        "fn f(source: *Source, bad: bool) void {\n    while (source.next()) |item| {\n" ++
            "        assert(source.index <= source.items.len);\n" ++
            "        if (bad) source.index = 0;\n        use(item);\n    }\n}\n",
        "fn f(bad: bool) void {\n    var count: u32 = 0;\n" ++
            "    while (open(&count, count_max)) {\n        assert(count <= count_max);\n" ++
            "        if (bad) count = 0;\n    }\n}\n",
    };

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .zig, source);
    for (bad) |source| try expect_count(.zig, source, 1);
}

test "a monotonic cursor assertion paired with cursor reassignment bounds a loop" {
    const quiet = [_][]const u8{
        "fn f(text: []const u8) void {\n    var edge = text.len;\n" ++
            "    while (line_before(text, edge)) |start| {\n        assert(start < edge);\n" ++
            "        use(start);\n        edge = start;\n    }\n}\n",
        "fn f(text: []const u8) void {\n    var edge = text.len;\n" ++
            "    while (line_before(text, edge)) |start| {\n        assert(edge > start);\n" ++
            "        use(start);\n        edge = start;\n    }\n}\n",
        "fn f(text: []const u8) void {\n    var cursor: usize = 0;\n" ++
            "    while (std.mem.findPos(u8, text, cursor, \"//\")) |offset| {\n" ++
            "        assert(offset >= cursor);\n        use(offset);\n" ++
            "        cursor = offset + 2;\n    }\n}\n",
        "fn f(text: []const u8) void {\n    var edge = text.len;\n" ++
            "    while (line_before(text, edge)) |start| {\n        assert(start <= edge);\n" ++
            "        use(start);\n        edge = start - 1;\n    }\n}\n",
        "fn f(text: []const u8) void {\n    var cursor: usize = 0;\n" ++
            "    while (std.mem.findPos(u8, text, cursor, \"//\")) |offset| {\n" ++
            "        assert(offset >= cursor);\n        const next = offset + 2;\n" ++
            "        use(offset);\n        cursor = next;\n    }\n}\n",
        "fn f(text: []const u8) void {\n    var cursor: usize = 0;\n" ++
            "    while (std.mem.findPos(u8, text, cursor, \"//\")) |offset| {\n" ++
            "        if (offset < cursor) return;\n        use(offset);\n" ++
            "        cursor = offset + 2;\n    }\n}\n",
    };

    const bad = [_][]const u8{
        "fn f(text: []const u8) void {\n    var edge = text.len;\n" ++
            "    while (line_before(text, edge)) |start| {\n        assert(start <= edge);\n" ++
            "        use(start);\n        edge = start;\n    }\n}\n",
        "fn f(text: []const u8) void {\n    var cursor: usize = 0;\n" ++
            "    while (std.mem.findPos(u8, text, cursor, \"//\")) |offset| {\n" ++
            "        assert(offset <= cursor);\n        use(offset);\n" ++
            "        cursor = offset + 2;\n    }\n}\n",
        "fn f(text: []const u8, bad: bool) void {\n    var edge = text.len;\n" ++
            "    while (line_before(text, edge)) |start| {\n        assert(start < edge);\n" ++
            "        if (bad) edge = text.len;\n        edge = start;\n    }\n}\n",
        "fn f(text: []const u8, bad: bool) void {\n    var edge = text.len;\n" ++
            "    while (line_before(text, edge)) |start| {\n        assert(start < edge);\n" ++
            "        if (bad) reset(&edge);\n        edge = start;\n    }\n}\n",
        "fn f(source: *Source) void {\n    var prev: usize = 100;\n" ++
            "    while (source.next()) |item| {\n        assert(item < prev);\n" ++
            "        prev = item;\n    }\n}\n",
        "fn f(text: []const u8, ok: bool) void {\n    var edge = text.len;\n" ++
            "    while (line_before(text, edge)) |start| {\n        assert(start < edge);\n" ++
            "        if (ok) edge = start;\n    }\n}\n",
        "fn f(text: []const u8, skip: bool) void {\n    var edge = text.len;\n" ++
            "    while (line_before(text, edge)) |start| {\n        assert(start < edge);\n" ++
            "        if (skip) continue;\n        edge = start;\n    }\n}\n",
    };

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .zig, source);
    for (bad) |source| try expect_count(.zig, source, 1);
}

test "a bare decrement only bounds a call loop when constant, unconditional, and monotonic" {
    const zig_quiet = "fn f(source: *Source) void {\n    var remaining: u32 = 8;\n" ++
        "    while (source.next()) |_| remaining -= 1;\n}\n";

    const python_quiet = "def f(source):\n    remaining = 8\n" ++
        "    while item := source.next():\n        remaining -= 1\n";

    const zig_bad = [_][]const u8{
        "fn f(source: *Source) void {\n    var total: i64 = 100;\n" ++
            "    while (source.next()) |item| total -= item.amount;\n}\n",
        "fn f(source: *Source) void {\n    var depth: i32 = 8;\n" ++
            "    while (source.next()) |item| {\n        if (item.open) depth += 1;\n" ++
            "        depth -= 1;\n    }\n}\n",
        "fn f(source: *Source) void {\n    var remaining: u32 = 8;\n" ++
            "    while (source.next()) |item| {\n        remaining -= 0;\n        use(item);\n" ++
            "    }\n}\n",
        "fn f(source: *Source, ok: bool) void {\n    var remaining: u32 = 8;\n" ++
            "    while (source.next()) |item| {\n        if (ok) remaining -= 1;\n" ++
            "        use(item);\n    }\n}\n",
        "fn f(source: *Source, bad: bool) void {\n    var remaining: u32 = 8;\n" ++
            "    while (source.next()) |item| {\n        if (bad) remaining = 8;\n" ++
            "        remaining -= 1;\n        use(item);\n    }\n}\n",
        "fn f(source: *Source) void {\n    var left: u32 = 8;\n    while (true) {\n" ++
            "        left -= 1;\n        use(source.take());\n    }\n}\n",
    };

    const python_bad = "def f(source):\n    total = 100\n" ++
        "    while item := source.next():\n        total -= item.amount\n";

    try testing.expect_quiet(bounded_loops, .zig, zig_quiet);
    try testing.expect_quiet(bounded_loops, .python, python_quiet);
    for (zig_bad) |source| try expect_count(.zig, source, 1);
    try expect_count(.python, python_bad, 1);
}

test "a top-level deadline clock guard bounds a polling loop" {
    const python_quiet = [_][]const u8{
        "import time\n\ndef f(page, deadline):\n    while not page.ready():\n" ++
            "        if time.monotonic() > deadline:\n            raise TimeoutError()\n" ++
            "        time.sleep(0.05)\n",
        "import time\n\ndef f(limit):\n    start = time.perf_counter()\n    while True:\n" ++
            "        if time.perf_counter() - start >= limit:\n            break\n" ++
            "        time.sleep(0.05)\n",
        "from datetime import datetime\n\ndef f(page, deadline):\n    while not page.ready():\n" ++
            "        if datetime.now() > deadline:\n            return\n",
        "from django.utils import timezone\n\ndef f(page, deadline):\n" ++
            "    while not page.ready():\n        if timezone.now() >= deadline:\n" ++
            "            raise TimeoutError()\n",
    };

    const zig_quiet = [_][]const u8{
        "fn f(page: *Page, timer: *Timer, limit: u64) !void {\n    while (!page.ready()) {\n" ++
            "        if (timer.read() > limit) return error.Timeout;\n        poll();\n    }\n}\n",
        "fn f(timer: *Timer, limit: u64) void {\n    while (true) {\n" ++
            "        if (timer.lap() >= limit) break;\n        poll();\n    }\n}\n",
        "fn f(page: *Page, start: i64, limit: i64) !void {\n    while (!page.ready()) {\n" ++
            "        if (std.time.milliTimestamp() - start > limit) return error.Timeout;\n" ++
            "        poll();\n    }\n}\n",
        "fn f(page: *Page, io: Io, deadline: i96) !void {\n    while (!page.ready()) {\n" ++
            "        if (std.Io.Timestamp.now(io, .awake).nanoseconds > deadline) " ++
            "return error.Timeout;\n        poll();\n    }\n}\n",
    };

    const python_bad = [_][]const u8{
        "import time\n\ndef f(page, deadline):\n    while not page.ready():\n" ++
            "        if time.monotonic() > deadline:\n            raise TimeoutError()\n" ++
            "        deadline = time.monotonic() + 5\n",
        "import time\n\ndef f(page, limit):\n    start = time.monotonic()\n" ++
            "    while not page.ready():\n        if time.monotonic() - start > limit:\n" ++
            "            raise TimeoutError()\n        start = time.monotonic()\n",
        "import time\n\ndef f(page, deadline):\n    while not page.ready():\n" ++
            "        if time.monotonic() < deadline:\n            raise TimeoutError()\n",
        "import time\n\ndef f(page, deadline):\n    while not page.ready():\n" ++
            "        if time.monotonic() > deadline:\n            log()\n",
        "import time\n\ndef f(page, deadline):\n    while not page.ready():\n" ++
            "        if page.busy():\n            continue\n" ++
            "        if time.monotonic() > deadline:\n            raise TimeoutError()\n",
    };

    const zig_bad = [_][]const u8{
        "fn f(page: *Page, timer: *Timer, limit: u64) !void {\n    while (!page.ready()) {\n" ++
            "        if (timer.read() > limit) return error.Timeout;\n" ++
            "        timer.reset();\n    }\n}\n",
        "fn f(page: *Page, timer: *Timer, limit_in: u64) !void {\n    var limit = limit_in;\n" ++
            "    while (!page.ready()) {\n" ++
            "        if (timer.read() > limit) return error.Timeout;\n" ++
            "        limit += 1;\n    }\n}\n",
        "fn f(page: *Page, file: *File, limit: usize) !void {\n    while (!page.ready()) {\n" ++
            "        if (file.read() > limit) return error.Timeout;\n        poll();\n    }\n}\n",
        "fn f(page: *Page, timer: *Timer, limit: u64) !void {\n    while (!page.ready()) {\n" ++
            "        if (timer.read() == limit) return error.Timeout;\n        poll();\n    }\n}\n",
    };

    for (python_quiet) |source| try testing.expect_quiet(bounded_loops, .python, source);
    for (zig_quiet) |source| try testing.expect_quiet(bounded_loops, .zig, source);
    for (python_bad) |source| try expect_count(.python, source, 1);
    for (zig_bad) |source| try expect_count(.zig, source, 1);
}

test "a python two-argument iter call is an endless source unless bounded" {
    const endless = [_][]const u8{
        "def f(stream):\n    for chunk in iter(stream.read, b\"\"):\n        use(chunk)\n",
        "def f(source, size):\n    for chunk in iter(lambda: source.read(size), b\"\"):\n" ++
            "        use(chunk)\n",
    };

    const quiet = [_][]const u8{
        "def f(rows):\n    for row in iter(rows):\n        use(row)\n",
        "def f(rows):\n    for row in iter(rows,):\n        use(row)\n",
        "from itertools import islice\n\ndef f(stream):\n" ++
            "    for chunk in islice(iter(stream.read, b\"\"), 10):\n        use(chunk)\n",
        "def f(stream):\n    for _, chunk in zip(range(10), iter(stream.read, b\"\")):\n" ++
            "        use(chunk)\n",
        "def f(obj, a, b):\n    for row in obj.iter(a, b):\n        use(row)\n",
        "def iter(a, b):\n    return [a, b]\n\ndef f(stream):\n" ++
            "    for chunk in iter(stream.read, b\"\"):\n        use(chunk)\n",
    };

    for (endless) |source| {
        try expect_count_naming(.python, &.{ .named = "never ends", .source = source }, 1);
    }

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .python, source);
}

test "a retry loop bounded across try, with, match, or both branch arms is quiet" {
    const python_quiet = [_][]const u8{
        "def f(read):\n    attempt = 0\n    while True:\n        try:\n" ++
            "            item = read()\n        except OSError:\n            attempt += 1\n" ++
            "            if attempt >= 3:\n                raise\n        else:\n" ++
            "            return item\n",
        "def f(read):\n    attempt = 0\n    while True:\n        try:\n" ++
            "            item = read()\n        except OSError:\n            attempt += 1\n" ++
            "            if attempt >= 3:\n                raise\n        else:\n" ++
            "            break\n",
        "def f(read):\n    attempt = 0\n    while True:\n        try:\n" ++
            "            return read()\n        except TimeoutError:\n            attempt += 1\n" ++
            "            if attempt >= 3:\n                raise\n        except OSError:\n" ++
            "            attempt += 1\n            if attempt >= 3:\n                raise\n",
        "def f(read):\n    attempt = 0\n    while True:\n        try:\n" ++
            "            return read()\n        except ValueError:\n            raise\n" ++
            "        except OSError:\n            attempt += 1\n            if attempt >= 3:\n" ++
            "                raise\n",
        "def f(read):\n    attempt = 0\n    while True:\n        if attempt >= 3:\n" ++
            "            raise TimeoutError()\n        try:\n            if ready():\n" ++
            "                return read()\n        finally:\n            attempt += 1\n",
        "def f(lock, read):\n    attempt = 0\n    while True:\n        with lock:\n" ++
            "            attempt += 1\n        if attempt >= 3:\n            break\n",
        "def f(read):\n    attempt = 0\n    while True:\n        if attempt >= 3:\n" ++
            "            break\n        match read():\n            case None:\n" ++
            "                return None\n            case _:\n                attempt += 1\n",
        "def f(read):\n    attempt = 0\n    while True:\n        match read():\n" ++
            "            case None:\n                return None\n            case _:\n" ++
            "                attempt += 1\n                if attempt >= 3:\n" ++
            "                    break\n",
    };

    const python_bad = [_][]const u8{
        "def f(read):\n    attempt = 0\n    while True:\n        try:\n" ++
            "            return read()\n        except TimeoutError:\n            attempt += 1\n" ++
            "            if attempt >= 3:\n                raise\n        except OSError:\n" ++
            "            pass\n",
        "def f(read):\n    attempt = 0\n    while True:\n        if attempt >= 3:\n" ++
            "            break\n        match read():\n            case None:\n" ++
            "                return None\n            case \"retry\":\n" ++
            "                attempt += 1\n",
        "def f(read):\n    attempt = 0\n    while True:\n        if attempt >= 3:\n" ++
            "            break\n        match read():\n            case \"retry\":\n" ++
            "                attempt += 1\n            case _:\n                pass\n",
        "def f(read):\n    attempt = 0\n    while True:\n        try:\n" ++
            "            item = read()\n        except OSError:\n            if skip():\n" ++
            "                continue\n            attempt += 1\n" ++
            "            if attempt >= 3:\n                raise\n        else:\n" ++
            "            return item\n",
    };

    const zig_quiet = [_][]const u8{
        "fn f(source: *Source) !void {\n    var count: u32 = 0;\n    while (true) {\n" ++
            "        if (source.fast()) {\n            count += 1;\n        } else {\n" ++
            "            count += 1;\n        }\n" ++
            "        if (count >= count_max) return error.Full;\n    }\n}\n",
        "fn f(source: *Source) !void {\n    var count: u32 = 0;\n    while (true) {\n" ++
            "        if (count >= count_max) return error.Full;\n        if (source.fast()) {\n" ++
            "            count += 1;\n        } else {\n            count += 1;\n        }\n" ++
            "    }\n}\n",
        "fn f(source: *Source) !void {\n    var count: u32 = 0;\n    while (true) {\n" ++
            "        if (source.fast()) {\n" ++
            "            if (count >= count_max) return error.Full;\n        } else {\n" ++
            "            if (count >= count_max) return error.Full;\n        }\n" ++
            "        count += 1;\n    }\n}\n",
        "fn f(source: *Source) !void {\n    var count: u32 = 0;\n    while (true) {\n" ++
            "        count += 1;\n        if (source.fast()) {\n" ++
            "            if (count >= count_max) return error.Full;\n        } else {\n" ++
            "            if (count >= count_max) return error.Full;\n        }\n    }\n}\n",
    };

    const zig_bad = [_][]const u8{
        "fn f(source: *Source) !void {\n    var count: u32 = 0;\n    while (true) {\n" ++
            "        if (source.fast()) {\n            count += 1;\n        } else {\n" ++
            "            work();\n        }\n" ++
            "        if (count >= count_max) return error.Full;\n    }\n}\n",
        "fn f(source: *Source) !void {\n    var count: u32 = 0;\n    while (true) {\n" ++
            "        if (source.fast()) {\n" ++
            "            if (count >= count_max) return error.Full;\n        } else {\n" ++
            "            work();\n        }\n        count += 1;\n    }\n}\n",
    };

    for (python_quiet) |source| try testing.expect_quiet(bounded_loops, .python, source);
    for (python_bad) |source| try expect_count(.python, source, 1);
    for (zig_quiet) |source| try testing.expect_quiet(bounded_loops, .zig, source);
    for (zig_bad) |source| try expect_count(.zig, source, 1);
}

test "a constant true condition folds across every language" {
    const zig_bad = [_][]const u8{
        "fn f() void {\n    while (!false) {}\n}\n",
        "fn f() void {\n    while (true == true) {}\n}\n",
        "fn f() void {\n    while (1 == 1) {}\n}\n",
    };

    const python_bad = [_][]const u8{
        "def f():\n    while not False:\n        pass\n",
        "def f():\n    while 1 == 1:\n        pass\n",
        "def f():\n    while 2:\n        pass\n",
        "def f():\n    while \"x\":\n        pass\n",
        "def f():\n    while not None:\n        pass\n",
    };

    const python_quiet = [_][]const u8{
        "def f():\n    while \"\":\n        pass\n",
        "def f():\n    while 0:\n        pass\n",
        "def f():\n    while 1 == 2:\n        pass\n",
    };

    const rust_bad = "fn f() {\n    while !false {}\n}\n";
    const go_bad = "package main\n\nfunc f() {\n\tfor !false {}\n\tfor 1 == 1 {}\n}\n";
    const odin_bad = "package main\n\nf :: proc() {\n\tfor !false {}\n}\n";

    for (zig_bad) |source| {
        try expect_count_naming(.zig, &.{ .named = "fixed maximum", .source = source }, 1);
    }

    for (python_bad) |source| {
        try expect_count_naming(.python, &.{ .named = "fixed maximum", .source = source }, 1);
    }
    for (python_quiet) |source| try testing.expect_quiet(bounded_loops, .python, source);
    try expect_count_naming(.rust, &.{ .named = "fixed maximum", .source = rust_bad }, 1);
    try expect_count(.go, go_bad, 2);
    try expect_count_naming(.odin, &.{ .named = "fixed maximum", .source = odin_bad }, 1);
}

test "a conditional or deferred assertion before a loop does not exempt it" {
    const zig_bad = [_][]const u8{
        "fn f(debug: bool) void {\n    if (debug) assert(true);\n    while (true) {}\n}\n",
        "fn f() void {\n    defer assert(true);\n    while (true) {}\n}\n",
        "fn f() void {\n    for (0..3) |_| assert(true);\n    while (true) {}\n}\n",
    };

    const odin_bad = [_][]const u8{
        "package main\n\nf :: proc(debug: bool) {\n\tif debug do assert(true)\n\tfor {}\n}\n",
        "package main\n\nf :: proc() {\n\tdefer assert(true)\n\tfor {}\n}\n",
    };

    const zig_quiet = "fn f() void {\n    std.debug." ++ "assert(true);\n    while (true) {}\n}\n";

    for (zig_bad) |source| try expect_count(.zig, source, 1);
    for (odin_bad) |source| try expect_count(.odin, source, 1);
    try testing.expect_quiet(bounded_loops, .zig, zig_quiet);
}

test "an odin for-in loop over an iterator procedure reports unless bounded" {
    const reported = [_][]const u8{
        "package main\n\nf :: proc(iter: ^Iter) {\n\tfor node in avl.iterator_next(&iter) {\n" ++
            "\t\twork(node)\n\t}\n}\n",
        "package main\n\nnext_item :: proc(it: ^Iter) -> (int, bool) {\n\treturn 0, false\n}\n\n" ++
            "f :: proc(it: ^Iter) {\n\tfor item in next_item(it) {\n\t\twork(item)\n\t}\n}\n",
    };

    const quiet = [_][]const u8{
        "package main\n\nf :: proc(iter: ^Iter, max: int) {\n\tcount := 0\n" ++
            "\tfor node in avl.iterator_next(&iter) {\n\t\tassert(count < max)\n" ++
            "\t\tcount += 1\n\t\twork(node)\n\t}\n}\n",
        "package main\n\nget_items :: proc() -> []int {\n\treturn nil\n}\n\n" ++
            "f :: proc() {\n\tfor item in get_items() {\n\t\twork(item)\n\t}\n}\n",
        "package main\n\nf :: proc(s: []u8) {\n\tfor c in string(s) {\n\t\twork(c)\n\t}\n}\n",
    };

    for (reported) |source| {
        try expect_count_naming(.odin, &.{ .named = "a call says stop", .source = source }, 1);
    }

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .odin, source);
}

test "a rust channel iterated by reference or into_iter is reported unless bounded" {
    const borrowed_rx = "fn f(rx: Receiver<u32>) {\n    for x in &rx {\n" ++
        "        work(x);\n    }\n}\n";

    const into_iterator_rx = "fn f(rx: Receiver<u32>) {\n    for x in rx.into_iter() {\n" ++
        "        work(x);\n    }\n}\n";

    const bounded = "fn f(rx: Receiver<u32>) {\n    for x in rx.into_iter().take(4) {\n" ++
        "        work(x);\n    }\n}\n";

    try expect_count_naming(.rust, &.{ .named = "iterates a channel", .source = borrowed_rx }, 1);
    try expect_count_naming(.rust, &.{ .named = "never ends", .source = into_iterator_rx }, 1);
    try testing.expect_quiet(bounded_loops, .rust, bounded);
}

test "a loop condition written by a called closure is not reported as never reassigned" {
    const go_direct =
        \\package main
        \\
        \\func run(events []int) {
        \\    looping := true
        \\    stop := func() { looping = false }
        \\    for looping {
        \\        if len(events) > 0 {
        \\            stop()
        \\        }
        \\    }
        \\}
        \\
    ;

    const go_transitive =
        \\package main
        \\
        \\func run(events []int) {
        \\    running := true
        \\    exit := func() { running = false }
        \\    req := func() { exit() }
        \\    for running {
        \\        if len(events) > 0 {
        \\            req()
        \\        }
        \\    }
        \\}
        \\
    ;

    const go_shadowed =
        \\package main
        \\
        \\func run(events []int) {
        \\    looping := true
        \\    stop := func() {
        \\        looping := false
        \\        _ = looping
        \\    }
        \\    for looping {
        \\        if len(events) > 0 {
        \\            stop()
        \\        }
        \\    }
        \\}
        \\
    ;

    const js_direct =
        \\function run(events) {
        \\    let looping = true;
        \\    const stop = () => { looping = false; };
        \\    while (looping) {
        \\        if (events.length > 0) stop();
        \\    }
        \\}
        \\
    ;

    const js_shadowed =
        \\function run(events) {
        \\    let looping = true;
        \\    const stop = () => { let looping = false; return looping; };
        \\    while (looping) {
        \\        if (events.length > 0) stop();
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(bounded_loops, .go, go_direct);
    try testing.expect_quiet(bounded_loops, .go, go_transitive);
    try expect_count_naming(.go, &.{ .named = "never reassigned", .source = go_shadowed }, 1);
    try testing.expect_quiet(bounded_loops, .javascript, js_direct);
    try expect_count_naming(
        .javascript,
        &.{ .named = "never reassigned", .source = js_shadowed },
        1,
    );
}

test "a python or rust closure writing a loop condition avoids never reassigned" {
    const py_nonlocal =
        \\def run(events):
        \\    looping = True
        \\    def stop():
        \\        nonlocal looping
        \\        looping = False
        \\    while looping:
        \\        if events:
        \\            stop()
        \\
    ;

    const py_local =
        \\def run(events):
        \\    looping = True
        \\    def stop():
        \\        looping = False
        \\    while looping:
        \\        if events:
        \\            stop()
        \\
    ;

    const rust_closure =
        \\fn run(events: &[u32]) {
        \\    let mut looping = true;
        \\    let mut stop = || { looping = false; };
        \\    while looping {
        \\        if !events.is_empty() {
        \\            stop();
        \\        }
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(bounded_loops, .python, py_nonlocal);
    try expect_count_naming(.python, &.{ .named = "never reassigned", .source = py_local }, 1);
    try testing.expect_quiet(bounded_loops, .rust, rust_closure);
}

test "TIGER-379 variable-amount counter step does not bound an endless loop" {
    const go_variable_step =
        \\package p
        \\
        \\import "time"
        \\
        \\func wait(timeout time.Duration, try func() bool) bool {
        \\    sleepDuration := 10 * time.Millisecond
        \\    for {
        \\        if try() {
        \\            return true
        \\        }
        \\        timeout -= sleepDuration
        \\        if timeout <= 0 {
        \\            break
        \\        }
        \\        time.Sleep(sleepDuration)
        \\    }
        \\    return false
        \\}
        \\
    ;

    const go_constant_step =
        \\package p
        \\
        \\func wait(try func() bool) bool {
        \\    attempts := 0
        \\    for {
        \\        if try() {
        \\            return true
        \\        }
        \\        attempts += 1
        \\        if attempts >= 10 {
        \\            break
        \\        }
        \\    }
        \\    return false
        \\}
        \\
    ;

    try expect_count_naming(
        .go,
        &.{ .named = "carries no upper bound", .source = go_variable_step },
        1,
    );
    try testing.expect_quiet(bounded_loops, .go, go_constant_step);
}

test "zig runtime builtins report as call loops while conversion builtins check reassignment" {
    const cmpxchg_value =
        \\pub fn swap_value() !void {
        \\    var x: i32 = 1234;
        \\    while (@cmpxchgWeak(i32, &x, 1234, 5678, .seq_cst, .seq_cst)) |x1| {
        \\        try std.testing.expect(x1 == 1234);
        \\    }
        \\}
        \\
    ;

    const cmpxchg_pointer =
        \\var data1: i32 = 1;
        \\var data3: i32 = 3;
        \\pub fn swap_pointer() !void {
        \\    var x: *i32 = &data1;
        \\    while (@cmpxchgWeak(*i32, &x, &data1, &data3, .seq_cst, .seq_cst)) |x1| {
        \\        try std.testing.expect(x1 == &data1);
        \\    }
        \\}
        \\
    ;

    const call_loop =
        \\pub fn run(comptime f: anytype, args: anytype) void {
        \\    while (@call(.auto, f, args) catch false) {}
        \\}
        \\
    ;

    const atomic_rmw =
        \\pub fn lock(state: *State) void {
        \\    while (@atomicRmw(State, state, .Xchg, .contended, .acquire) != .unlocked) {
        \\        wait();
        \\    }
        \\}
        \\
    ;

    const cast_reassigned =
        \\pub fn drain(vi_in: E, x_in: u64) void {
        \\    var vi = vi_in;
        \\    while (@backingInt(vi) > 0) {
        \\        vi = next(vi);
        \\    }
        \\    var x = x_in;
        \\    while (@as(u32, @truncate(x)) != 0) {
        \\        x >>= 1;
        \\    }
        \\}
        \\
    ;

    const cast_unreassigned =
        \\pub fn stuck(vi: E) void {
        \\    while (@backingInt(vi) > 0) {
        \\        work();
        \\    }
        \\}
        \\
    ;

    try expect_count_naming(.zig, &.{ .named = "a call says stop", .source = cmpxchg_value }, 1);
    try expect_count_naming(.zig, &.{ .named = "a call says stop", .source = cmpxchg_pointer }, 1);
    try expect_count_naming(.zig, &.{ .named = "a call says stop", .source = call_loop }, 1);
    try expect_count_naming(.zig, &.{ .named = "a call says stop", .source = atomic_rmw }, 1);
    try testing.expect_quiet(bounded_loops, .zig, cast_reassigned);
    try expect_count_naming(.zig, &.{ .named = "vi is never", .source = cast_unreassigned }, 1);
}

test "odin comment-only bare for reports and python walrus guard step bounds" {
    const odin = "package p\n\nwork :: proc() {}\n\nf :: proc() {\n" ++
        "    for /* c */ {\n        work()\n    }\n" ++
        "    for // c\n    {\n        work()\n    }\n}\n";

    try expect_count_naming(.odin, &.{ .named = "no upper bound", .source = odin }, 2);

    const walrus_quiet = "def f(limit, work):\n    i = 0\n    while True:\n" ++
        "        if (i := i + 1) > limit:\n            break\n        work()\n";

    const walrus_call = "def f(it, limit):\n    i = 0\n    while it.next():\n" ++
        "        if (i := i + 1) > limit:\n            raise RuntimeError(\"spent\")\n";

    const walrus_raised = "def f(limit, work):\n    i = 0\n    while True:\n" ++
        "        if (i := i + 1) > limit:\n            break\n        limit += 1\n" ++
        "        work()\n";

    try testing.expect_quiet(bounded_loops, .python, walrus_quiet);
    try testing.expect_quiet(bounded_loops, .python, walrus_call);
    try expect_count_naming(.python, &.{ .named = "no upper bound", .source = walrus_raised }, 1);
}

test "TIGER-384 an assertion equal to a compound condition exempts the loop" {
    const quiet = [_][]const u8{
        "def f(running, done):\n" ++
            "    assert running and not done\n" ++
            "    while running and not done:\n" ++
            "        work()\n",
        "def f(running, done):\n" ++
            "    assert (running and not done)\n" ++
            "    while (running and not done):\n" ++
            "        work()\n",
        "def f(running, limit):\n" ++
            "    assert limit > 0 and running\n" ++
            "    while limit > 0 and running:\n" ++
            "        work()\n",
        "def f(running, done):\n" ++
            "    assert not done and running\n" ++
            "    while running and not done:\n" ++
            "        work()\n",
        "def f(running, done, limit):\n" ++
            "    assert running and not done and limit > 0\n" ++
            "    while running and not done:\n" ++
            "        work()\n",
        "def f(near, far):\n" ++
            "    assert near or far\n" ++
            "    while near or far:\n" ++
            "        work()\n",
    };

    const loud = [_][]const u8{
        "def f(running, done):\n" ++
            "    assert running\n" ++
            "    while running and not done:\n" ++
            "        work()\n",
        "def f(running, done):\n" ++
            "    assert running or not done\n" ++
            "    while running and not done:\n" ++
            "        work()\n",
        "def f(running, done):\n" ++
            "    assert running and done\n" ++
            "    while running and not done:\n" ++
            "        work()\n",
        "def f(near, far, wide):\n" ++
            "    assert near and far or wide\n" ++
            "    while near and far:\n" ++
            "        work()\n",
        "def f(near, far):\n" ++
            "    assert near and far\n" ++
            "    while near or far:\n" ++
            "        work()\n",
    };

    const zig = "fn f(running: bool, done: bool) void {\n    assert(running and !done);\n" ++
        "    while (running and !done) {\n        work();\n    }\n}\n";

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .python, source);
    for (loud) |source| try expect_count(.python, source, 1);
    try testing.expect_quiet(bounded_loops, .zig, zig);
}

test "TIGER-713 an arm that falls through to an exit after the statement leaves the loop" {
    const quiet = [_][]const u8{
        "def f(path, tries_max):\n" ++
            "    tries = 0\n" ++
            "    while True:\n" ++
            "        try:\n" ++
            "            data = open_and_read(path)\n" ++
            "        except OSError:\n" ++
            "            tries += 1\n" ++
            "            if tries >= tries_max:\n" ++
            "                raise\n" ++
            "            continue\n" ++
            "        return data\n",
        "def f(path, tries_max):\n" ++
            "    tries = 0\n" ++
            "    while True:\n" ++
            "        try:\n" ++
            "            data = open_and_read(path)\n" ++
            "        except OSError:\n" ++
            "            tries += 1\n" ++
            "            if tries >= tries_max:\n" ++
            "                raise\n" ++
            "            continue\n" ++
            "        break\n",
        "def f(path, tries_max):\n" ++
            "    tries = 0\n" ++
            "    while True:\n" ++
            "        try:\n" ++
            "            data = open_and_read(path)\n" ++
            "        except OSError:\n" ++
            "            tries += 1\n" ++
            "            if tries >= tries_max:\n" ++
            "                raise\n" ++
            "            continue\n" ++
            "        except ValueError:\n" ++
            "            raise\n" ++
            "        log(data)\n" ++
            "        return data\n",
        "def f(path, tries_max):\n" ++
            "    tries = 0\n" ++
            "    while True:\n" ++
            "        if not ready(path):\n" ++
            "            tries += 1\n" ++
            "            if tries >= tries_max:\n" ++
            "                raise ValueError(path)\n" ++
            "            continue\n" ++
            "        return path\n",
    };

    const loud = [_][]const u8{
        "def f(path, tries_max):\n" ++
            "    tries = 0\n" ++
            "    while True:\n" ++
            "        try:\n" ++
            "            data = open_and_read(path)\n" ++
            "        except OSError:\n" ++
            "            tries += 1\n" ++
            "            if tries >= tries_max:\n" ++
            "                raise\n" ++
            "            continue\n" ++
            "        handle(data)\n",
        "def f(path, tries_max):\n" ++
            "    tries = 0\n" ++
            "    while True:\n" ++
            "        try:\n" ++
            "            data = open_and_read(path)\n" ++
            "        except OSError:\n" ++
            "            continue\n" ++
            "        return data\n",
        "def f(path, tries_max):\n" ++
            "    tries = 0\n" ++
            "    while True:\n" ++
            "        try:\n" ++
            "            data = open_and_read(path)\n" ++
            "        except OSError:\n" ++
            "            tries += 1\n" ++
            "            if tries >= tries_max:\n" ++
            "                raise\n" ++
            "            continue\n" ++
            "        except ValueError:\n" ++
            "            continue\n" ++
            "        return data\n",
        "def f(path, tries_max):\n" ++
            "    tries = 0\n" ++
            "    while True:\n" ++
            "        try:\n" ++
            "            data = open_and_read(path)\n" ++
            "        except OSError:\n" ++
            "            tries += 1\n" ++
            "            if tries >= tries_max:\n" ++
            "                raise\n" ++
            "            continue\n" ++
            "        if data:\n" ++
            "            continue\n" ++
            "        return data\n",
    };

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .python, source);
    for (loud) |source| try expect_count(.python, source, 1);
}

test "TIGER-672 every arm of an elif chain counts or leaves the loop" {
    const quiet = [_][]const u8{
        "def f(ready, count):\n" ++
            "    while True:\n" ++
            "        if ready:\n" ++
            "            count += 1\n" ++
            "            if count > 3:\n" ++
            "                raise ValueError\n" ++
            "            continue\n" ++
            "        elif count:\n" ++
            "            return 1\n" ++
            "        else:\n" ++
            "            return 2\n",
        "def f(ready, count):\n" ++
            "    while True:\n" ++
            "        if ready:\n" ++
            "            count += 1\n" ++
            "            if count > 3:\n" ++
            "                raise ValueError\n" ++
            "        elif count:\n" ++
            "            return 1\n" ++
            "        else:\n" ++
            "            raise ValueError(ready)\n",
        "def f(ready, count):\n" ++
            "    while True:\n" ++
            "        if ready:\n" ++
            "            count += 1\n" ++
            "            if count > 3:\n" ++
            "                raise ValueError\n" ++
            "            continue\n" ++
            "        elif count:\n" ++
            "            return 1\n" ++
            "        return 2\n",
    };

    const loud = [_][]const u8{
        "def f(ready, count):\n" ++
            "    while True:\n" ++
            "        if ready:\n" ++
            "            count += 1\n" ++
            "            if count > 3:\n" ++
            "                raise ValueError\n" ++
            "        elif count:\n" ++
            "            pass\n" ++
            "        else:\n" ++
            "            return 2\n",
        "def f(ready, count):\n" ++
            "    while True:\n" ++
            "        if ready:\n" ++
            "            count += 1\n" ++
            "            if count > 3:\n" ++
            "                raise ValueError\n" ++
            "        elif count:\n" ++
            "            return 1\n",
    };

    const zig = "fn f(ready: bool, limit: u32) u32 {\n    var count: u32 = 0;\n" ++
        "    while (true) {\n        if (ready) {\n            count += 1;\n" ++
        "            if (count > limit) return 0;\n            continue;\n        }\n" ++
        "        return count;\n    }\n}\n";

    for (quiet) |source| try testing.expect_quiet(bounded_loops, .python, source);
    for (loud) |source| try expect_count(.python, source, 1);
    try testing.expect_quiet(bounded_loops, .zig, zig);
}

test "TIGER-1688 an odin loop over a core call that returns a slice is quiet" {
    const source =
        \\package p
        \\
        \\import "core:container/queue"
        \\import sa "core:container/small_array"
        \\import "core:fmt"
        \\import "core:mem"
        \\
        \\slices :: proc(held: ^sa.Small_Array(8, int)) {
        \\    for item in sa.slice(held) {
        \\        fmt.println(item)
        \\    }
        \\
        \\    for item in sa.slice(&held^) {
        \\        fmt.println(item)
        \\    }
        \\
        \\    x := 4
        \\
        \\    for item in mem.ptr_to_bytes(&x) {
        \\        fmt.println(item)
        \\    }
        \\
        \\    stack: [dynamic][]int
        \\
        \\    for item in pop(&stack) {
        \\        fmt.println(item)
        \\    }
        \\
        \\    rows: queue.Queue([]int)
        \\
        \\    for item in queue.pop_front(&rows) {
        \\        fmt.println(item)
        \\    }
        \\}
        \\
    ;

    try testing.expect_quiet(bounded_loops, .odin, source);
}

test "TIGER-1464 an odin loop over an iterator procedure is reported behind a literal argument" {
    const source =
        \\package p
        \\
        \\import "core:bytes"
        \\import "core:container/queue"
        \\import "core:fmt"
        \\import text "core:strings"
        \\import "core:sync/chan"
        \\
        \\Options :: struct {
        \\    step: int,
        \\}
        \\
        \\next_item :: proc(cursor: ^int, options: Options) -> (int, bool) {
        \\    cursor^ += options.step
        \\    return cursor^, cursor^ < 10
        \\}
        \\
        \\iterators :: proc(rows: ^queue.Queue(int), messages: chan.Chan(int, .Recv), raw: []byte) {
        \\    for item in queue.pop_front_safe(rows) {
        \\        fmt.println(item)
        \\    }
        \\
        \\    for item in chan.recv(messages) {
        \\        fmt.println(item)
        \\    }
        \\
        \\    safe: [dynamic]int
        \\
        \\    for item in pop_safe(&safe) {
        \\        fmt.println(item)
        \\    }
        \\
        \\    rest := "a b"
        \\
        \\    for item in text.fields_iterator(&rest) {
        \\        fmt.println(item)
        \\    }
        \\
        \\    held := raw
        \\
        \\    for item in bytes.split_iterator(&held, []byte{0}) {
        \\        fmt.println(item)
        \\    }
        \\
        \\    cursor := 0
        \\
        \\    for item in next_item(&cursor, Options{step = 1}) {
        \\        fmt.println(item)
        \\    }
        \\}
        \\
    ;

    try testing.expect_anchors(bounded_loops, .odin, source, &.{
        .{ 19, 5 },
        .{ 23, 5 },
        .{ 29, 5 },
        .{ 35, 5 },
        .{ 41, 5 },
        .{ 47, 5 },
    });
}

test "TIGER-1841 an odin bare for before a do body is reported" {
    const source =
        \\package p
        \\
        \\work :: proc() {}
        \\
        \\main :: proc() {
        \\    for do work()
        \\}
        \\
        \\second :: proc() {
        \\    for /* c */ do work()
        \\}
        \\
        \\bounded :: proc() {
        \\    for _ in 0 ..< 3 do work()
        \\}
        \\
    ;

    try testing.expect_anchors(bounded_loops, .odin, source, &.{
        .{ 6, 5 },
        .{ 10, 5 },
    });
}
