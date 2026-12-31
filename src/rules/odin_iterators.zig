const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const word_listed = scylla.scan.word_listed;
pub const Member = struct { name: []const u8, path: []const u8 };
pub const Package = struct { names: []const []const u8, path: []const u8 };
pub const builtin_path = "base:runtime";

pub const packages = [_]Package{
    .{
        .names = &.{
            "pop_front_safe",
            "pop_front_safe_dynamic_array",
            "pop_front_safe_fixed_capacity_dynamic_array",
            "pop_front_safe_soa",
            "pop_safe",
            "pop_safe_dynamic_array",
            "pop_safe_fixed_capacity_dynamic_array",
            "pop_safe_soa",
        },
        .path = "base:runtime",
    },
    .{
        .names = &.{ "split_after_iterator", "split_iterator", "split_multi_iterator" },
        .path = "core:bytes",
    },
    .{
        .names = &.{"iterator_next"},
        .path = "core:container/avl",
    },
    .{
        .names = &.{ "get", "iterate_by_all", "iterate_by_set", "iterate_by_unset" },
        .path = "core:container/bit_array",
    },
    .{
        .names = &.{
            "add",
            "dynamic_get",
            "dynamic_iterate",
            "get",
            "iterate",
            "static_add",
            "static_get",
            "static_iterate",
        },
        .path = "core:container/handle_map",
    },
    .{
        .names = &.{ "iterate_next", "iterate_prev" },
        .path = "core:container/intrusive/list",
    },
    .{
        .names = &.{ "get", "get_ptr", "peek" },
        .path = "core:container/lru",
    },
    .{
        .names = &.{ "pop_safe", "remove" },
        .path = "core:container/priority_queue",
    },
    .{
        .names = &.{ "pop_back_safe", "pop_front_safe" },
        .path = "core:container/queue",
    },
    .{
        .names = &.{"iterator_next"},
        .path = "core:container/rbtree",
    },
    .{
        .names = &.{ "get_ptr_safe", "pop_back_safe", "pop_front_safe" },
        .path = "core:container/small_array",
    },
    .{
        .names = &.{
            "array_iterate_by_ptr",
            "array_iterate_by_val",
            "array_linear_search",
            "array_pop_safe",
            "freelist_iterate_by_ptr",
            "freelist_iterate_by_val",
            "freelist_linear_search",
            "iterate_by_ptr",
            "iterate_by_val",
            "linear_search",
            "pop_safe",
        },
        .path = "core:container/xar",
    },
    .{
        .names = &.{"iterator_next"},
        .path = "core:encoding/csv",
    },
    .{
        .names = &.{"iterate"},
        .path = "core:encoding/ini",
    },
    .{
        .names = &.{ "read_directory_iterator", "walker_walk" },
        .path = "core:os",
    },
    .{
        .names = &.{ "iterate_array", "iterate_map" },
        .path = "core:reflect",
    },
    .{
        .names = &.{
            "fields_iterator",
            "split_after_iterator",
            "split_by_byte_iterator",
            "split_iterator",
            "split_lines_after_iterator",
            "split_lines_iterator",
            "split_multi_iterate",
        },
        .path = "core:strings",
    },
    .{
        .names = &.{ "recv", "try_recv" },
        .path = "core:sync/chan",
    },
    .{
        .names = &.{"Enumerator_iterator"},
        .path = "core:sys/darwin/Foundation",
    },
    .{
        .names = &.{"iterate_gpus"},
        .path = "core:sys/info",
    },
    .{
        .names = &.{"dirent_iterate_buf"},
        .path = "core:sys/linux",
    },
    .{
        .names = &.{
            "list_for",
            "list_for_reverse",
            "list_iter",
            "list_iter_reverse",
            "str16_list_for",
            "str32_list_for",
            "str8_list_for",
            "str8_list_iter",
        },
        .path = "core:sys/orca",
    },
    .{
        .names = &.{
            "gfind",
            "gmatch",
            "matcher_find",
            "matcher_gmatch",
            "matcher_match",
            "matcher_match_iter",
        },
        .path = "core:text/match",
    },
    .{
        .names = &.{ "match", "match_iterator" },
        .path = "core:text/regex",
    },
    .{
        .names = &.{ "iterate_opcodes", "run" },
        .path = "core:text/regex/virtual_machine",
    },
    .{
        .names = &.{ "pool_pop_done", "pool_pop_waiting" },
        .path = "core:thread",
    },
    .{
        .names = &.{"decode_grapheme_iterate"},
        .path = "core:unicode/utf8",
    },
};

comptime {
    @setEvalBranchQuota(100_000);

    for (packages[1..], 0..) |package, index| {
        assert(std.mem.lessThan(u8, packages[index].path, package.path));
    }

    for (packages) |package| {
        assert(package.names.len > 0);

        for (package.names[1..], 0..) |name, index| {
            assert(std.mem.lessThan(u8, package.names[index], name));
        }
    }
}

pub fn iterates(member: *const Member) bool {
    assert(member.path.len > 0);
    assert(member.name.len > 0);

    for (&packages) |*package| {
        if (!std.mem.eql(u8, package.path, member.path)) continue;
        return word_listed(package.names, member.name);
    }

    return false;
}
