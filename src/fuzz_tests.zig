const std = @import("std");
const assert = std.debug.assert;
const fuzz = @import("testing/fuzz.zig");
const Fuzzer = std.meta.FieldEnum(@TypeOf(fuzzers));

const Arguments = struct {
    events_max: ?u32,
    fuzzer: Fuzzer,
    seed: ?u64,
};

const log = std.log.scoped(.fuzz);

const fuzzers = .{
    .analysis = @import("rules/analysis_fuzz.zig"),
    .canary = {},
    .document = @import("linter/document_fuzz.zig"),
    .lex = @import("linter/lex_fuzz.zig"),
    .lint = @import("cli/check_fuzz.zig"),
    .server = @import("lsp/server_fuzz.zig"),
    .smoke = {},
};

const arguments_count_max = 8;
const smoke_seed = 123;
const usage = "usage: fuzz [--events-max=<count>] <fuzzer> [seed]";

comptime {
    assert(arguments_count_max >= 3);
    assert(@TypeOf(fuzzers.canary) == void);
    assert(@TypeOf(fuzzers.smoke) == void);
}

pub fn main(init: std.process.Init) !void {
    const arguments = try arguments_of(init.gpa, init.minimal.args);

    switch (arguments.fuzzer) {
        .smoke => {
            assert(arguments.seed == null);

            try main_smoke(init.gpa, init.io);
        },
        else => try main_single(init.gpa, init.io, &arguments),
    }
}

fn main_smoke(gpa: std.mem.Allocator, io: std.Io) !void {
    inline for (comptime std.enums.values(Fuzzer)) |fuzzer| {
        const events_max: ?u32 = switch (fuzzer) {
            .analysis => 256,
            .canary, .smoke => continue,
            .document => 64,
            .lex => 256,
            .lint => 64,
            .server => 16,
        };

        comptime assert(events_max.? > 0);
        comptime assert(@hasDecl(@field(fuzzers, @tagName(fuzzer)), "main"));

        try @field(fuzzers, @tagName(fuzzer)).main(gpa, io, .{
            .events_max = events_max,
            .seed = smoke_seed,
        });
    }

    log.info("smoke done", .{});
}

fn main_single(gpa: std.mem.Allocator, io: std.Io, arguments: *const Arguments) !void {
    assert(arguments.fuzzer != .smoke);

    const seed = arguments.seed orelse seed_random(io);

    log.info("fuzz seed = {d}", .{seed});

    switch (arguments.fuzzer) {
        .smoke => unreachable,
        .canary => {
            if (seed % 100 == 0) return error.Canary;
        },
        inline else => |fuzzer| {
            comptime assert(@hasDecl(@field(fuzzers, @tagName(fuzzer)), "main"));

            try @field(fuzzers, @tagName(fuzzer)).main(gpa, io, .{
                .events_max = arguments.events_max,
                .seed = seed,
            });
        },
    }
}

fn seed_random(io: std.Io) u64 {
    var bytes: [8]u8 = undefined;

    io.random(&bytes);

    const seed = std.mem.readInt(u64, &bytes, .little);

    assert(bytes.len == @sizeOf(u64));

    return seed;
}

fn arguments_of(gpa: std.mem.Allocator, arguments: std.process.Args) error{Usage}!Arguments {
    var fuzzer: ?Fuzzer = null;
    var seed: ?u64 = null;
    var events_max: ?u32 = null;
    var seen: u32 = 0;
    var held = arguments.iterateAllocator(gpa) catch return usage_error();
    defer held.deinit();

    _ = held.skip();

    while (held.next()) |argument| {
        seen += 1;

        assert(seen <= arguments_count_max);

        if (std.mem.startsWith(u8, argument, "--events-max=")) {
            const count = argument["--events-max=".len..];
            const parsed = std.fmt.parseUnsigned(u32, count, 10) catch return usage_error();
            if (parsed == 0) return usage_error();

            events_max = parsed;

            continue;
        }

        if (fuzzer == null) {
            fuzzer = std.meta.stringToEnum(Fuzzer, argument) orelse return usage_error();
        } else {
            seed = fuzz.parse_seed(argument) catch return usage_error();
        }
    }

    if (seed != null) assert(fuzzer != null);

    return .{
        .events_max = events_max,
        .fuzzer = fuzzer orelse return usage_error(),
        .seed = seed,
    };
}

fn usage_error() error{Usage} {
    std.debug.print("{s}\n", .{usage});

    return error.Usage;
}
