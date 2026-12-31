const std = @import("std");
const scylla = @import("scylla");
const linter = @import("linter.zig");
pub const Rules = @import("rules.zig");
pub const Analysis = Rules.Analysis;
pub const Document = linter.Document;
pub const Linter = Rules.Linter;
pub const Settings = linter.Settings;
pub const languages = linter.languages;

pub const limits = struct {
    pub const parse_depth_max: u32 = scylla.limits.parse_depth_max;
};

test "the root names each declaration it exports" {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(limits);

    try std.testing.expect(limits.parse_depth_max > 0);
}
