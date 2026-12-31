const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const odin_packages = @import("../odin_packages.zig");
const word_in = scylla.scan.word_in;
const Context = @import("../context.zig");
const OdinResolver = @import("../odin_resolver.zig");
const Span = scylla.Span;
const always_running = [_][]const u8{ "ensure", "ensure_contextless", "ensuref" };
const memory_path = "core:mem";
const memory_writers = [_][]const u8{ "set", "zero", "zero_explicit" };
const random_path = "core:math/rand";

const random_writers = [_][]const u8{
    "choice",
    "choice_bit_set",
    "choice_enum",
    "exp_float64",
    "float32",
    "float32_beta",
    "float32_cauchy_lorentz",
    "float32_exponential",
    "float32_gamma",
    "float32_gompertz",
    "float32_laplace",
    "float32_log_cauchy_lorentz",
    "float32_log_normal",
    "float32_normal",
    "float32_pareto",
    "float32_range",
    "float32_triangular",
    "float32_uniform",
    "float32_von_mises",
    "float32_weibull",
    "float64",
    "float64_beta",
    "float64_cauchy_lorentz",
    "float64_exponential",
    "float64_gamma",
    "float64_gompertz",
    "float64_laplace",
    "float64_log_cauchy_lorentz",
    "float64_log_normal",
    "float64_normal",
    "float64_pareto",
    "float64_range",
    "float64_triangular",
    "float64_uniform",
    "float64_von_mises",
    "float64_weibull",
    "int127",
    "int127_max",
    "int128_range",
    "int31",
    "int31_max",
    "int32_range",
    "int63",
    "int63_max",
    "int64_range",
    "int_max",
    "int_range",
    "norm_float64",
    "perm",
    "read",
    "read_u64",
    "reset",
    "reset_bytes",
    "reset_u64",
    "shuffle",
    "uint128",
    "uint128_max",
    "uint128_range",
    "uint32",
    "uint32_max",
    "uint32_range",
    "uint64",
    "uint64_max",
    "uint64_range",
    "uint_max",
    "uint_range",
    "zipf_uint64",
};

const thread_path = "core:sync";

const thread_writers = [_][]const u8{
    "atomic_add",
    "atomic_add_explicit",
    "atomic_and",
    "atomic_and_explicit",
    "atomic_compare_exchange_strong",
    "atomic_compare_exchange_strong_explicit",
    "atomic_compare_exchange_weak",
    "atomic_compare_exchange_weak_explicit",
    "atomic_cond_broadcast",
    "atomic_cond_signal",
    "atomic_cond_wait",
    "atomic_cond_wait_with_timeout",
    "atomic_exchange",
    "atomic_exchange_explicit",
    "atomic_mutex_guard",
    "atomic_mutex_lock",
    "atomic_mutex_try_lock",
    "atomic_mutex_unlock",
    "atomic_nand",
    "atomic_nand_explicit",
    "atomic_or",
    "atomic_or_explicit",
    "atomic_recursive_mutex_guard",
    "atomic_recursive_mutex_lock",
    "atomic_recursive_mutex_try_lock",
    "atomic_recursive_mutex_unlock",
    "atomic_rw_mutex_guard",
    "atomic_rw_mutex_lock",
    "atomic_rw_mutex_shared_guard",
    "atomic_rw_mutex_shared_lock",
    "atomic_rw_mutex_shared_unlock",
    "atomic_rw_mutex_try_lock",
    "atomic_rw_mutex_try_shared_lock",
    "atomic_rw_mutex_unlock",
    "atomic_sema_post",
    "atomic_sema_wait",
    "atomic_sema_wait_with_timeout",
    "atomic_store",
    "atomic_store_explicit",
    "atomic_sub",
    "atomic_sub_explicit",
    "atomic_xor",
    "atomic_xor_explicit",
    "auto_reset_event_signal",
    "auto_reset_event_wait",
    "barrier_init",
    "barrier_wait",
    "benaphore_guard",
    "benaphore_lock",
    "benaphore_try_lock",
    "benaphore_unlock",
    "broadcast",
    "cond_broadcast",
    "cond_signal",
    "cond_wait",
    "cond_wait_with_timeout",
    "futex_broadcast",
    "futex_signal",
    "guard",
    "lock",
    "mutex_guard",
    "mutex_lock",
    "mutex_try_lock",
    "mutex_unlock",
    "once_do",
    "once_do_with_data",
    "once_do_with_data_contextless",
    "once_do_without_data",
    "once_do_without_data_contextless",
    "one_shot_event_signal",
    "park",
    "park_with_timeout",
    "post",
    "recursive_benaphore_guard",
    "recursive_benaphore_lock",
    "recursive_benaphore_try_lock",
    "recursive_benaphore_unlock",
    "recursive_mutex_guard",
    "recursive_mutex_lock",
    "recursive_mutex_try_lock",
    "recursive_mutex_unlock",
    "rw_mutex_guard",
    "rw_mutex_lock",
    "rw_mutex_shared_guard",
    "rw_mutex_shared_lock",
    "rw_mutex_shared_unlock",
    "rw_mutex_try_lock",
    "rw_mutex_try_shared_lock",
    "rw_mutex_unlock",
    "sema_post",
    "sema_wait",
    "sema_wait_with_timeout",
    "shared_guard",
    "shared_lock",
    "shared_unlock",
    "signal",
    "ticket_mutex_guard",
    "ticket_mutex_lock",
    "ticket_mutex_unlock",
    "try_lock",
    "try_shared_lock",
    "unlock",
    "unpark",
    "wait_group_add",
    "wait_group_done",
};

const waited_writers = [_][]const u8{ "Atomic_Cond", "Atomic_Sema", "Cond", "Sema" };
const waiters = [_][]const u8{ "wait", "wait_with_timeout" };

pub fn always_runs(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    return word_in(&always_running, name);
}

pub fn writes(context: *const Context, index: u32, name: []const u8) bool {
    assert(context.front.language == .odin);
    assert(index < context.tokens.len);
    assert(name.len > 0);

    if (word_in(&memory_writers, name)) {
        if (odin_packages.receives(context, index, memory_path)) return true;
    }

    if (word_in(&random_writers, name)) {
        if (odin_packages.receives(context, index, random_path)) return true;
    }

    if (word_in(&waiters, name)) {
        if (!odin_packages.receives(context, index, thread_path)) return false;
        return changes_what_it_waits_for(context, index);
    }

    if (!word_in(&thread_writers, name)) return false;
    return odin_packages.receives(context, index, thread_path);
}

fn changes_what_it_waits_for(context: *const Context, index: u32) bool {
    assert(context.front.language == .odin);
    assert(index < context.tokens.len);

    const types: OdinResolver = .init(context);
    const name = types.name_at(index) orelse return false;
    const parent = name.parent() orelse return false;
    const call = parent.as_call() orelse return false;
    var arguments = call.arguments();
    const waited = arguments.next() orelse return false;

    const held = switch (types.operand_of(waited)) {
        .typed => |typed| types.base_of(&typed),
        .unknown, .untyped => return false,
    };

    const owner = if (held.head() == .pointer) types.base_of(&held.element()) else held;

    return switch (owner.head()) {
        .spelled => |spelled| names_a_waited_writer(context, spelled),
        else => false,
    };
}

fn names_a_waited_writer(context: *const Context, spelled: Span) bool {
    assert(spelled.length > 0);
    assert(spelled.end() <= context.source.len);

    const text = context.span_text(spelled);
    const dot = std.mem.findScalar(u8, text, '.') orelse return false;
    if (!word_in(&waited_writers, std.mem.trimStart(u8, text[dot + 1 ..], " "))) return false;

    const package: Span = .{ .length = @intCast(dot), .offset = spelled.offset };
    const path = odin_packages.path_of(context, package) orelse return false;
    return std.mem.eql(u8, path, thread_path);
}
