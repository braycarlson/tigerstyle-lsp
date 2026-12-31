const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const scan = scylla.scan;
const PythonVersion = scylla.Front.Options.PythonVersion;

const Clause = struct {
    operator: Operator,
    version: Release,
    wildcard: bool,

    fn admits(clause: *const Clause, held: *const Release) bool {
        assert(clause.version.count > 0);
        assert(held.count > 0);

        const order = Release.compare(.{ .left = held, .right = &clause.version });

        return switch (clause.operator) {
            .compatible => blk: {
                assert(clause.version.count > 1);

                if (order == .lt) break :blk false;
                break :blk Release.starts_with(
                    .{ .prefix = &clause.version, .release = held },
                    clause.version.count - 1,
                );
            },
            .equal => clause.equals(held),
            .greater => blk: {
                if (order != .gt) break :blk false;
                if (clause.version.post != 0) break :blk true;
                if (held.post == 0) break :blk true;
                break :blk !Release.starts_with(
                    .{ .prefix = &clause.version, .release = held },
                    field_count_max,
                );
            },
            .greater_equal => order != .lt,
            .less => blk: {
                if (order != .lt) break :blk false;
                if (clause.version.is_prerelease()) break :blk true;
                if (!held.is_prerelease()) break :blk true;
                break :blk !Release.starts_with(
                    .{ .prefix = &clause.version, .release = held },
                    field_count_max,
                );
            },
            .less_equal => order != .gt,
            .unequal => !clause.equals(held),
        };
    }

    fn equals(clause: *const Clause, held: *const Release) bool {
        assert(clause.version.count > 0);
        assert(held.count > 0);

        if (clause.wildcard) {
            return Release.starts_with(
                .{ .prefix = &clause.version, .release = held },
                clause.version.count,
            );
        }
        return Release.compare(.{ .left = held, .right = &clause.version }) == .eq;
    }
};

const Clauses = scylla.ArrayType(Clause);

const Operator = enum {
    compatible,
    equal,
    greater,
    greater_equal,
    less,
    less_equal,
    unequal,
};

const Release = struct {
    count: u32,
    dev: u32 = dev_none,
    fields: [field_count_max]u32 = @splat(0),
    post: u32 = 0,
    pre: u32 = 0,
    stage: Stage = .final,

    fn compare(pair: struct { left: *const Release, right: *const Release }) std.math.Order {
        assert(pair.left.count <= field_count_max);
        assert(pair.right.count <= field_count_max);

        const fields = std.mem.order(u32, &pair.left.fields, &pair.right.fields);
        if (fields != .eq) return fields;

        const left_stage = pair.left.stage_order();
        const right_stage = pair.right.stage_order();
        if (left_stage != right_stage) return std.math.order(left_stage, right_stage);
        if (pair.left.pre != pair.right.pre) return std.math.order(pair.left.pre, pair.right.pre);

        if (pair.left.post != pair.right.post) {
            return std.math.order(pair.left.post, pair.right.post);
        }

        return std.math.order(pair.left.dev, pair.right.dev);
    }

    fn is_prerelease(release: *const Release) bool {
        assert(release.count > 0);
        assert(release.count <= field_count_max);

        return release.stage != .final or release.dev != dev_none;
    }

    fn stage_order(release: *const Release) u32 {
        assert(release.count > 0);
        assert(release.count <= field_count_max);

        if (release.stage != .final) return @backingInt(release.stage);
        if (release.post != 0) return @backingInt(Stage.final);
        if (release.dev == dev_none) return @backingInt(Stage.final);
        return 0;
    }

    fn starts_with(
        options: struct { prefix: *const Release, release: *const Release },
        count: u32,
    ) bool {
        assert(count > 0);
        assert(count <= field_count_max);

        return std.mem.eql(u32, options.release.fields[0..count], options.prefix.fields[0..count]);
    }
};

const Stage = enum(u8) {
    alpha = 1,
    beta = 2,
    candidate = 3,
    final = 4,
};

const Scanner = struct {
    index: u32 = 0,
    text: []const u8,

    fn accept(scanner: *Scanner, word: []const u8) bool {
        assert(word.len > 0);
        assert(scanner.index <= scanner.text.len);

        if (!std.ascii.startsWithIgnoreCase(scanner.text[scanner.index..], word)) return false;

        scanner.index += @intCast(word.len);

        return true;
    }

    fn at_end(scanner: *const Scanner) bool {
        assert(scanner.index <= scanner.text.len);

        return scanner.index == scanner.text.len;
    }

    fn number(scanner: *Scanner) ?u32 {
        assert(scanner.index <= scanner.text.len);

        const start = scanner.index;

        for (scanner.text[start..]) |byte| {
            if (!std.ascii.isDigit(byte)) break;

            scanner.index += 1;
        }

        if (scanner.index == start) return null;
        return std.fmt.parseInt(u32, scanner.text[start..scanner.index], 10) catch |err| {
            switch (err) {
                error.InvalidCharacter, error.Overflow => return null,
            }
        };
    }

    fn numbered_word(scanner: *Scanner, words: []const []const u8) ?u32 {
        assert(words.len > 0);
        assert(scanner.index <= scanner.text.len);

        const start = scanner.index;

        scanner.skip_separator();

        for (words) |word| {
            if (!scanner.accept(word)) continue;

            const end = scanner.index;

            scanner.skip_separator();

            if (scanner.number()) |held| {
                if (held < number_max) return held;
            }

            scanner.index = end;

            return 0;
        }

        scanner.index = start;

        return null;
    }

    fn skip_separator(scanner: *Scanner) void {
        assert(scanner.index <= scanner.text.len);

        if (scanner.at_end()) return;
        if (std.mem.findScalar(u8, separators, scanner.text[scanner.index]) == null) return;

        scanner.index += 1;
    }
};

const OperatorSpelling = struct {
    operator: Operator,
    text: []const u8,
};

const alpha_words = [_][]const u8{ "alpha", "a" };
const beta_words = [_][]const u8{ "beta", "b" };
const candidate_words = [_][]const u8{ "preview", "pre", "rc", "c" };
const clause_count_max: u32 = 16;
const dev_none = std.math.maxInt(u32);
const dev_words = [_][]const u8{"dev"};
const field_count_max: u32 = 6;
const number_max: u32 = 1 << 30;

const operator_spellings = [_]OperatorSpelling{
    .{ .operator = .equal, .text = "===" },
    .{ .operator = .compatible, .text = "~=" },
    .{ .operator = .equal, .text = "==" },
    .{ .operator = .unequal, .text = "!=" },
    .{ .operator = .less_equal, .text = "<=" },
    .{ .operator = .greater_equal, .text = ">=" },
    .{ .operator = .less, .text = "<" },
    .{ .operator = .greater, .text = ">" },
    .{ .operator = .greater_equal, .text = "^" },
};

const post_words = [_][]const u8{ "post", "rev", "r" };
const python_major: u32 = 3;
const separators = "-_.";
const wildcard_suffix = ".*";

pub fn version_lowest(requirement: []const u8) ?PythonVersion {
    assert(requirement.len <= std.math.maxInt(u32));

    var storage: [clause_count_max]Clause = undefined;
    var clauses: Clauses = .init_storage(&storage);
    if (!clauses_read(&clauses, requirement)) return null;

    assert(!clauses.empty());

    for (std.enums.values(PythonVersion)) |version| {
        if (admits_minor(clauses.const_slice(), version.minor())) return version;
    }

    return null;
}

fn admits_minor(clauses: []const Clause, minor: u32) bool {
    assert(clauses.len > 0);
    assert(minor > 0);

    if (admits_patch(clauses, .{ .minor = minor, .patch = 0 })) return true;

    for (clauses) |*clause| {
        const version = &clause.version;
        if (version.fields[0] != python_major) continue;
        if (version.fields[1] != minor) continue;

        const patch = version.fields[2];

        if (admits_patch(clauses, .{ .minor = minor, .patch = patch })) return true;
        if (admits_patch(clauses, .{ .minor = minor, .patch = patch + 1 })) return true;
        if (admits_all(clauses, version)) return true;
    }

    return false;
}

fn admits_patch(clauses: []const Clause, place: struct { minor: u32, patch: u32 }) bool {
    assert(clauses.len > 0);
    assert(place.minor > 0);

    var release: Release = .{ .count = 3 };

    release.fields[0] = python_major;
    release.fields[1] = place.minor;
    release.fields[2] = place.patch;

    return admits_all(clauses, &release);
}

fn admits_all(clauses: []const Clause, release: *const Release) bool {
    assert(clauses.len > 0);
    assert(release.count > 0);

    for (clauses) |*clause| {
        if (!clause.admits(release)) return false;
    }

    return true;
}

fn clauses_read(clauses: *Clauses, requirement: []const u8) bool {
    assert(clauses.empty());
    assert(requirement.len <= std.math.maxInt(u32));

    var parts = std.mem.splitScalar(u8, requirement, ',');

    for (0..clause_count_max + 1) |_| {
        const part = scan.trim_ascii(parts.next() orelse return !clauses.empty());
        if (part.len == 0) continue;
        if (clauses.full()) return false;

        clauses.push(clause_read(part) orelse return false);
    }

    return false;
}

fn clause_read(text: []const u8) ?Clause {
    assert(text.len > 0);
    assert(text.len <= std.math.maxInt(u32));

    const spelling = for (&operator_spellings) |*held| {
        if (std.mem.startsWith(u8, text, held.text)) break held;
    } else {
        const version = release_read(text) orelse return null;

        return .{ .operator = .equal, .version = version, .wildcard = true };
    };

    const spelled = scan.trim_ascii(text[spelling.text.len..]);
    const wildcard = std.mem.endsWith(u8, spelled, wildcard_suffix);
    const bare = if (wildcard) spelled[0 .. spelled.len - wildcard_suffix.len] else spelled;
    const version = release_read(bare) orelse return null;

    if (spelling.operator == .compatible) {
        if (version.count < 2) return null;
    }

    return .{ .operator = spelling.operator, .version = version, .wildcard = wildcard };
}

fn release_read(text: []const u8) ?Release {
    assert(text.len <= std.math.maxInt(u32));
    assert(field_count_max > 3);

    var scanner: Scanner = .{ .text = text };

    _ = scanner.accept("v");

    var release: Release = .{ .count = 0 };

    for (0..field_count_max) |index| {
        const field = scanner.number() orelse return null;
        if (field >= number_max) return null;

        release.fields[index] = field;
        release.count += 1;

        const rest = scanner.text[scanner.index..];
        if (rest.len < 2) break;
        if (rest[0] != '.') break;
        if (!std.ascii.isDigit(rest[1])) break;

        scanner.index += 1;
    }

    stage_read(&scanner, &release);

    if (!post_read(&scanner, &release)) return null;
    if (scanner.numbered_word(&dev_words)) |held| release.dev = held;
    if (!scanner.at_end()) return null;
    return release;
}

fn stage_read(scanner: *Scanner, release: *Release) void {
    assert(release.count > 0);
    assert(release.stage == .final);

    const start = scanner.index;

    if (scanner.numbered_word(&alpha_words)) |held| {
        release.stage = .alpha;
        release.pre = held;
    } else if (scanner.numbered_word(&beta_words)) |held| {
        release.stage = .beta;
        release.pre = held;
    } else if (scanner.numbered_word(&candidate_words)) |held| {
        release.stage = .candidate;
        release.pre = held;
    } else {
        assert(scanner.index == start);
    }
}

fn post_read(scanner: *Scanner, release: *Release) bool {
    assert(release.count > 0);
    assert(release.post == 0);

    if (scanner.numbered_word(&post_words)) |held| {
        release.post = held + 1;

        return true;
    }

    const rest = scanner.text[scanner.index..];
    if (rest.len < 2) return true;
    if (rest[0] != '-') return true;
    if (!std.ascii.isDigit(rest[1])) return true;

    scanner.index += 1;

    const held = scanner.number() orelse return false;
    if (held >= number_max) return false;

    release.post = held + 1;

    return true;
}

fn expect_lowest(requirement: []const u8, expected: ?PythonVersion) !void {
    assert(requirement.len <= std.math.maxInt(u32));

    const found = version_lowest(requirement);

    if (found != expected) std.debug.print("requirement {s}\n", .{requirement});

    try std.testing.expectEqual(expected, found);
}

test "TIGER-775 a pinned patch release names its minor" {
    try expect_lowest("==3.11.6", .py311);
    try expect_lowest("== 3.11.6", .py311);
    try expect_lowest("===3.11.6", .py311);
    try expect_lowest("==3.11", .py311);
    try expect_lowest("==3.11.*", .py311);
    try expect_lowest("~=3.11.6", .py311);
    try expect_lowest("~=3.11", .py311);
    try expect_lowest("==3.7.2", null);
    try expect_lowest("==2.7.*", null);
}

test "TIGER-1408 a strict bound admits the later patches of its minor" {
    try expect_lowest(">3.9", .py39);
    try expect_lowest(">3.9,<3.9.5", .py39);
    try expect_lowest(">3.9,<3.9.1", null);
    try expect_lowest(">3.9,<=3.9.1", .py39);
    try expect_lowest(">3.9,!=3.9.1,<3.9.3", .py39);
    try expect_lowest(">3.9, !=3.9.*", .py310);
    try expect_lowest("!=3.8.0,!=3.8.1,<3.8.3", .py38);
    try expect_lowest(">=3.8,<3.8", null);
    try expect_lowest(">=3.6", .py38);
}

test "TIGER-1793 a pre, post, or dev release orders as PEP 440 says" {
    try expect_lowest(">=3.13.0a1", .py313);
    try expect_lowest(">=3.13a1", .py313);
    try expect_lowest(">=3.12.0rc1", .py312);
    try expect_lowest(">=3.12.0-RC.1", .py312);
    try expect_lowest(">=3.10.0b1", .py310);
    try expect_lowest(">=3.11.0.dev0", .py311);
    try expect_lowest(">3.9.0.post1", .py39);
    try expect_lowest(">=3.12.0-1", .py312);
    try expect_lowest(">=3.11.0rc1, <4", .py311);
    try expect_lowest("==3.13.0rc1", .py313);
    try expect_lowest("<3.13.0rc1,>=3.13", null);
    try expect_lowest(">=3.13.0rc1,<3.13.0", null);
    try expect_lowest(">3.12.0.post1,<3.12.1", null);
}

test "a bare version and a caret bound keep their minor" {
    try expect_lowest("3.9", .py39);
    try expect_lowest("3.11.2", .py311);
    try expect_lowest("^3.9", .py39);
    try expect_lowest(">=3.9.*", .py39);
    try expect_lowest(">=3.9, ", .py39);
}

test "a requirement that is no version specifier names no version" {
    try expect_lowest("", null);
    try expect_lowest(" , ", null);
    try expect_lowest("bogus", null);
    try expect_lowest("~=3", null);
    try expect_lowest(">=", null);
    try expect_lowest(">=3.x", null);
    try expect_lowest(">=3.9 <4", null);
    try expect_lowest(">=99999999999", null);
    try expect_lowest(">=3.9.0a1b2", null);

    const crowded = ">=3.8,<4,<4,<4,<4,<4,<4,<4,<4,<4,<4,<4,<4,<4,<4,<4";

    try expect_lowest(crowded, .py38);
    try expect_lowest(crowded ++ ",<4", null);
}
