const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const Configuration = @import("configuration.zig");
const Limits = @import("../limits.zig");
const Options = @import("options.zig").Options;
const Registry = scylla.rule.Registry;
const Resolver = scylla.config.Resolver;
const log = scylla.log;

configurations: scylla.ArrayType(Configuration),
finder: ?Resolver,
pyproject_finder: ?Resolver,
reported: bool,
reserved_count: u32,

const Discovery = @This();

pub const Context = struct {
    io: std.Io,
    limits: *const Limits,
    options: *const Options,
    registry: *const Registry,
    root: *Configuration,
};

pub const Error = std.mem.Allocator.Error || Configuration.LoadError;
pub const Origin = enum { directory, file };

const DiscoveredPath = union(enum) {
    absent,
    failed,
    found: []const u8,
};

pub const configuration_count_max: u32 = 32;

pub fn init(
    gpa: std.mem.Allocator,
    limits: *const Limits,
    options: *const Options,
) std.mem.Allocator.Error!Discovery {
    var discovery: Discovery = .{
        .configurations = try .init(gpa, configuration_count_max),
        .finder = null,
        .pyproject_finder = null,
        .reported = false,
        .reserved_count = 0,
    };

    if (!options.isolated) {
        if (options.config == null) {
            discovery.finder = try Configuration.finder_init(gpa, &limits.configuration());

            discovery.pyproject_finder = try Configuration.pyproject_finder_init(
                gpa,
                &limits.configuration(),
            );
        }
    }

    assert(discovery.configurations.empty());

    return discovery;
}

pub fn discovering(discovery: *const Discovery) bool {
    return discovery.finder != null;
}

pub fn reserve_all(
    discovery: *Discovery,
    gpa: std.mem.Allocator,
    limits: *const Limits,
) std.mem.Allocator.Error!void {
    assert(discovery.reserved_count <= discovery.configurations.capacity());
    assert(discovery.configurations.count() <= discovery.reserved_count);

    if (!discovery.discovering()) return;

    for (discovery.reserved_count..configuration_count_max) |index| {
        discovery.configurations.buffer[index] = try .init(gpa, &limits.configuration());
        discovery.reserved_count += 1;
    }

    assert(discovery.reserved_count == configuration_count_max);
}

pub fn reset(discovery: *Discovery) void {
    assert(discovery.configurations.count() <= discovery.reserved_count);
    assert(discovery.reserved_count <= discovery.configurations.capacity());

    for (discovery.configurations.slice()) |*held| held.reset();

    discovery.configurations.clear();
    discovery.reported = false;

    assert(discovery.configurations.empty());
}

pub fn found(
    discovery: *Discovery,
    gpa: ?std.mem.Allocator,
    context: *const Context,
    path: []const u8,
    origin: Origin,
) Error!*Configuration {
    assert(context.registry.count() > 0);
    assert(path.len > 0);
    if (gpa == null) assert(context.options.watch);

    if (std.mem.eql(u8, path, "-")) return context.root;

    const finder = if (discovery.finder) |*held| held else return context.root;
    const pyproject_finder = &discovery.pyproject_finder.?;

    const start: Resolver.Origin = switch (origin) {
        .directory => .directory,
        .file => .file,
    };

    const located: ?[]const u8 = switch (discover_path(finder, context.io, path, start)) {
        .absent => null,
        .failed => return context.root,
        .found => |held| held,
    };

    const pyproject_discovered = discover_path(pyproject_finder, context.io, path, start);

    const pyproject_located: ?[]const u8 = switch (pyproject_discovered) {
        .absent => null,
        .failed => return context.root,
        .found => |held| held,
    };

    if (matches(context.root, &.{ .located = located, .pyproject_located = pyproject_located })) {
        return context.root;
    }

    for (discovery.configurations.slice()) |*held| {
        if (matches(held, &.{ .located = located, .pyproject_located = pyproject_located })) {
            return held;
        }
    }

    if (discovery.configurations.full()) {
        if (!discovery.reported) {
            log.line("more than {d} configurations; the rest take the first one", .{
                configuration_count_max,
            });
        }

        discovery.reported = true;

        return context.root;
    }

    const added = try discovery.slot_acquire(gpa, context.limits);

    try added.load_at(context.io, context.registry, context.options, &.{
        .located = located,
        .pyproject_located = pyproject_located,
    });

    assert(matches(added, &.{ .located = located, .pyproject_located = pyproject_located }));

    return added;
}

fn slot_acquire(
    discovery: *Discovery,
    gpa: ?std.mem.Allocator,
    limits: *const Limits,
) std.mem.Allocator.Error!*Configuration {
    assert(!discovery.configurations.full());
    if (discovery.configurations.count() >= discovery.reserved_count) assert(gpa != null);

    if (discovery.configurations.count() < discovery.reserved_count) {
        const index = discovery.configurations.count();

        discovery.configurations.item_count += 1;

        assert(discovery.configurations.count() <= discovery.reserved_count);

        return &discovery.configurations.buffer[index];
    }

    const allocator = gpa orelse unreachable;

    discovery.configurations.push(try .init(allocator, &limits.configuration()));
    discovery.reserved_count = discovery.configurations.count();

    return &discovery.configurations.slice()[discovery.configurations.count() - 1];
}

fn discover_path(
    finder: *Resolver,
    io: std.Io,
    path: []const u8,
    start: Resolver.Origin,
) DiscoveredPath {
    assert(path.len > 0);

    finder.clear();

    const discovered = finder.discover(io, path, start) catch |err| switch (err) {
        error.DepthExceeded,
        error.FileTooBig,
        error.PathTooLong,
        error.PathsExhausted,
        => return .failed,
    };

    return switch (discovered) {
        .absent => .absent,
        .found => |span| .{ .found = finder.path_of(span) },
    };
}

fn matches(
    configuration: *const Configuration,
    options: *const struct { located: ?[]const u8, pyproject_located: ?[]const u8 },
) bool {
    if (options.located) |path| assert(path.len > 0);
    if (options.pyproject_located) |path| assert(path.len > 0);

    if (!optional_paths_same(&.{ .held = configuration.file_path(), .wanted = options.located })) {
        return false;
    }

    return optional_paths_same(&.{
        .held = configuration.pyproject_file_path(),
        .wanted = options.pyproject_located,
    });
}

fn optional_paths_same(options: *const struct { held: ?[]const u8, wanted: ?[]const u8 }) bool {
    const first = options.held orelse return options.wanted == null;
    const second = options.wanted orelse return false;

    assert(first.len > 0);
    assert(second.len > 0);

    return paths_same(&.{ .first = first, .second = second });
}

pub fn paths_same(options: *const struct { first: []const u8, second: []const u8 }) bool {
    assert(options.first.len > 0);
    assert(options.second.len > 0);

    var buffers: [2][scylla.limits.path_bytes_max]u8 = undefined;

    const left = normalised(&buffers[0], options.first) orelse {
        return std.mem.eql(u8, options.first, options.second);
    };

    const right = normalised(&buffers[1], options.second) orelse {
        return std.mem.eql(u8, options.first, options.second);
    };

    return std.mem.eql(u8, left, right);
}

fn normalised(buffer: *[scylla.limits.path_bytes_max]u8, path: []const u8) ?[]const u8 {
    assert(path.len > 0);

    const length = scylla.path.normalised_into(buffer, path) catch |err| switch (err) {
        error.Overflow => return null,
    };

    assert(length <= buffer.len);

    return buffer[0..length];
}
