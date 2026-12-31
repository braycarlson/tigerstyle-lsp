const std = @import("std");
const assert = std.debug.assert;
const scylla = @import("scylla");
const languages = @import("../../linter.zig").languages;
const scan = scylla.scan;
const stream = scylla.stream;
const testing = @import("../testing.zig");
const Context = @import("../context.zig");
const Language = scylla.Language;
const Rule = scylla.Rule;
const Sink = scylla.rule.Sink;
const Span = scylla.Span;
const Token = scylla.Token;

const FlagEntry = struct {
    command: []const u8,
    long: []const u8,
    short: []const u8,
    subcommand: ?[]const u8 = null,
    takes_optional_value: bool = false,
    takes_value: bool = false,
};

const ValueOptionEntry = struct {
    command: []const u8,
    long_values: []const []const u8 = &.{},
    short_values: []const u8 = "",
    subcommand: ?[]const u8 = null,
};

const WrapperSpec = struct {
    allows_environment: bool,
    command: []const u8,
    long_values: []const []const u8,
    short_values: []const u8,
};

const PositionalAction = enum {
    continue_scanning,
    inner_command,
    stop,
};

const CommandContext = struct {
    name: []const u8,
    positional: PositionalAction,
    subcommand: ?[]const u8,
};

const ScanState = union(enum) {
    await_command,
    command: CommandContext,
    done,
    subcommand_pending: []const u8,
    wrapper: u32,
};

const CommandScanner = struct {
    skip_next: bool,
    state: ScanState,

    fn init() CommandScanner {
        return .{
            .skip_next = false,
            .state = .await_command,
        };
    }
};

const VariadicCallKind = enum {
    command_list,
    direct,
    skip_one,
    spawn_list,
};

const ShortGroupResult = struct {
    joined_buffer: [joined_long_bytes_max]u8,
    joined_length: u32,
    match_count: u32,
    short_first: [2]u8,
    takes_next_value: bool,
    valid: bool,
};

const ZigRunMethod = enum {
    add_argument,
    add_arguments,
    dynamic_argument,
    prefixed_argument,
};

const StringElement = struct {
    span: Span,
    text: []const u8,
};

const TrackedRun = struct {
    function_node: ?u32,
    name: []const u8,
    scanner: CommandScanner,
};

const ZigRunTracker = struct {
    handled_count: u32,
    handled_opens: [handled_opens_max]u32,
    run_count: u32,
    runs: [tracked_runs_max]TrackedRun,

    fn init() ZigRunTracker {
        return .{
            .handled_count = 0,
            .handled_opens = undefined,
            .run_count = 0,
            .runs = undefined,
        };
    }
};

pub const rule: Rule = .{
    .citations = &.{
        .{
            .standard = "TigerStyle",
            .text = "\"Use long form arguments in scripts: `--force`, not `-f`. Single letter " ++
                "flags are for interactive usage.\"",
        },
    },
    .code = "TS060",
    .default_on = false,
    .description = "A command invocation in source spells out long-form flags so a reader does " ++
        "not have to decode single letters.",
    .explanation = "",
    .fix_title = "",
    .fixable = .never,
    .group = .stable,
    .name = "short-flag-argument",
    .severity = .information,
    .summary = "Use long-form flags in command argument lists",
    .url = "",
};

const git_grep_only_options = [_][]const u8{
    "--all-match",
    "--and",
    "--break",
    "--cached",
    "--column",
    "--exclude-standard",
    "--ext-match",
    "--full-name",
    "--function-context",
    "--heading",
    "--max-depth",
    "--no-exclude-standard",
    "--no-index",
    "--no-recursive",
    "--no-textconv",
    "--not",
    "--open-files-in-pager",
    "--or",
    "--recurse-submodules",
    "--show-function",
    "--textconv",
    "--threads",
    "--untracked",
};

const git_mv_only_options = [_][]const u8{
    "--dry-run",
    "--sparse",
};

const git_rm_only_options = [_][]const u8{
    "--cached",
    "--dry-run",
    "--ignore-unmatch",
    "--pathspec-file-nul",
    "--pathspec-from-file",
    "--quiet",
    "--sparse",
};

const node_process_calls = [_][]const u8{
    "execFile",
    "execFileSync",
    "execa",
    "execaSync",
    "spawn",
    "spawnSync",
};

const handled_opens_max: u32 = 256;
const joined_long_bytes_max: u32 = 256;
const list_elements_max: u32 = 128;
const rust_chain_methods_max: u32 = 64;
const rust_path_segments_max: u32 = 8;
const rust_turbofish_tokens_max: u32 = 64;
const short_group_length_max: u32 = 64;
const tracked_runs_max: u32 = 32;
const zig_lookbehind_max: u32 = 32;

const flag_table = [_]FlagEntry{
    .{ .command = "chmod", .long = "--changes", .short = "-c" },
    .{ .command = "chmod", .long = "--recursive", .short = "-R" },
    .{ .command = "chmod", .long = "--verbose", .short = "-v" },
    .{ .command = "chown", .long = "--changes", .short = "-c" },
    .{ .command = "chown", .long = "--no-dereference", .short = "-h" },
    .{ .command = "chown", .long = "--recursive", .short = "-R" },
    .{ .command = "chown", .long = "--verbose", .short = "-v" },
    .{ .command = "cp", .long = "--archive", .short = "-a" },
    .{ .command = "cp", .long = "--dereference", .short = "-L" },
    .{ .command = "cp", .long = "--force", .short = "-f" },
    .{ .command = "cp", .long = "--interactive", .short = "-i" },
    .{ .command = "cp", .long = "--link", .short = "-l" },
    .{ .command = "cp", .long = "--no-clobber", .short = "-n" },
    .{ .command = "cp", .long = "--no-dereference", .short = "-P" },
    .{ .command = "cp", .long = "--no-target-directory", .short = "-T" },
    .{ .command = "cp", .long = "--recursive", .short = "-R" },
    .{ .command = "cp", .long = "--recursive", .short = "-r" },
    .{ .command = "cp", .long = "--symbolic-link", .short = "-s" },
    .{ .command = "cp", .long = "--update", .short = "-u" },
    .{ .command = "cp", .long = "--verbose", .short = "-v" },
    .{ .command = "curl", .long = "--data", .short = "-d", .takes_value = true },
    .{ .command = "curl", .long = "--fail", .short = "-f" },
    .{ .command = "curl", .long = "--head", .short = "-I" },
    .{ .command = "curl", .long = "--header", .short = "-H", .takes_value = true },
    .{ .command = "curl", .long = "--insecure", .short = "-k" },
    .{ .command = "curl", .long = "--location", .short = "-L" },
    .{ .command = "curl", .long = "--output", .short = "-o", .takes_value = true },
    .{ .command = "curl", .long = "--remote-name", .short = "-O" },
    .{ .command = "curl", .long = "--request", .short = "-X", .takes_value = true },
    .{ .command = "curl", .long = "--show-error", .short = "-S" },
    .{ .command = "curl", .long = "--silent", .short = "-s" },
    .{ .command = "curl", .long = "--user", .short = "-u", .takes_value = true },
    .{ .command = "curl", .long = "--user-agent", .short = "-A", .takes_value = true },
    .{ .command = "curl", .long = "--verbose", .short = "-v" },
    .{
        .command = "docker",
        .long = "--file",
        .short = "-f",
        .subcommand = "build",
        .takes_value = true,
    },
    .{
        .command = "docker",
        .long = "--output",
        .short = "-o",
        .subcommand = "build",
        .takes_value = true,
    },
    .{
        .command = "docker",
        .long = "--tag",
        .short = "-t",
        .subcommand = "build",
        .takes_value = true,
    },
    .{
        .command = "docker",
        .long = "--file",
        .short = "-f",
        .subcommand = "compose",
        .takes_value = true,
    },
    .{
        .command = "docker",
        .long = "--project-name",
        .short = "-p",
        .subcommand = "compose",
        .takes_value = true,
    },
    .{ .command = "docker", .long = "--detach", .short = "-d", .subcommand = "exec" },
    .{
        .command = "docker",
        .long = "--env",
        .short = "-e",
        .subcommand = "exec",
        .takes_value = true,
    },
    .{ .command = "docker", .long = "--interactive", .short = "-i", .subcommand = "exec" },
    .{ .command = "docker", .long = "--tty", .short = "-t", .subcommand = "exec" },
    .{
        .command = "docker",
        .long = "--user",
        .short = "-u",
        .subcommand = "exec",
        .takes_value = true,
    },
    .{
        .command = "docker",
        .long = "--workdir",
        .short = "-w",
        .subcommand = "exec",
        .takes_value = true,
    },
    .{ .command = "docker", .long = "--all", .short = "-a", .subcommand = "images" },
    .{
        .command = "docker",
        .long = "--filter",
        .short = "-f",
        .subcommand = "images",
        .takes_value = true,
    },
    .{ .command = "docker", .long = "--quiet", .short = "-q", .subcommand = "images" },
    .{ .command = "docker", .long = "--follow", .short = "-f", .subcommand = "logs" },
    .{ .command = "docker", .long = "--all", .short = "-a", .subcommand = "ps" },
    .{
        .command = "docker",
        .long = "--filter",
        .short = "-f",
        .subcommand = "ps",
        .takes_value = true,
    },
    .{ .command = "docker", .long = "--quiet", .short = "-q", .subcommand = "ps" },
    .{ .command = "docker", .long = "--all-tags", .short = "-a", .subcommand = "pull" },
    .{ .command = "docker", .long = "--quiet", .short = "-q", .subcommand = "pull" },
    .{ .command = "docker", .long = "--force", .short = "-f", .subcommand = "rm" },
    .{ .command = "docker", .long = "--force", .short = "-f", .subcommand = "rmi" },
    .{ .command = "docker", .long = "--detach", .short = "-d", .subcommand = "run" },
    .{
        .command = "docker",
        .long = "--env",
        .short = "-e",
        .subcommand = "run",
        .takes_value = true,
    },
    .{ .command = "docker", .long = "--interactive", .short = "-i", .subcommand = "run" },
    .{
        .command = "docker",
        .long = "--publish",
        .short = "-p",
        .subcommand = "run",
        .takes_value = true,
    },
    .{ .command = "docker", .long = "--tty", .short = "-t", .subcommand = "run" },
    .{
        .command = "docker",
        .long = "--user",
        .short = "-u",
        .subcommand = "run",
        .takes_value = true,
    },
    .{
        .command = "docker",
        .long = "--volume",
        .short = "-v",
        .subcommand = "run",
        .takes_value = true,
    },
    .{
        .command = "docker",
        .long = "--workdir",
        .short = "-w",
        .subcommand = "run",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--all", .short = "-A", .subcommand = "add" },
    .{ .command = "git", .long = "--force", .short = "-f", .subcommand = "add" },
    .{ .command = "git", .long = "--all", .short = "-a", .subcommand = "branch" },
    .{ .command = "git", .long = "--copy", .short = "-c", .subcommand = "branch" },
    .{ .command = "git", .long = "--delete", .short = "-d", .subcommand = "branch" },
    .{ .command = "git", .long = "--force", .short = "-f", .subcommand = "branch" },
    .{ .command = "git", .long = "--list", .short = "-l", .subcommand = "branch" },
    .{ .command = "git", .long = "--move", .short = "-m", .subcommand = "branch" },
    .{ .command = "git", .long = "--quiet", .short = "-q", .subcommand = "branch" },
    .{ .command = "git", .long = "--remotes", .short = "-r", .subcommand = "branch" },
    .{
        .command = "git",
        .long = "--set-upstream-to",
        .short = "-u",
        .subcommand = "branch",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--track", .short = "-t", .subcommand = "branch" },
    .{ .command = "git", .long = "--verbose", .short = "-v", .subcommand = "branch" },
    .{ .command = "git", .long = "--detach", .short = "-d", .subcommand = "checkout" },
    .{ .command = "git", .long = "--force", .short = "-f", .subcommand = "checkout" },
    .{ .command = "git", .long = "--merge", .short = "-m", .subcommand = "checkout" },
    .{ .command = "git", .long = "--patch", .short = "-p", .subcommand = "checkout" },
    .{ .command = "git", .long = "--quiet", .short = "-q", .subcommand = "checkout" },
    .{ .command = "git", .long = "--track", .short = "-t", .subcommand = "checkout" },
    .{ .command = "git", .long = "--edit", .short = "-e", .subcommand = "cherry-pick" },
    .{
        .command = "git",
        .long = "--mainline",
        .short = "-m",
        .subcommand = "cherry-pick",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--no-commit", .short = "-n", .subcommand = "cherry-pick" },
    .{ .command = "git", .long = "--signoff", .short = "-s", .subcommand = "cherry-pick" },
    .{
        .command = "git",
        .long = "--strategy-option",
        .short = "-X",
        .subcommand = "cherry-pick",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--force", .short = "-f", .subcommand = "clean" },
    .{
        .command = "git",
        .long = "--branch",
        .short = "-b",
        .subcommand = "clone",
        .takes_value = true,
    },
    .{
        .command = "git",
        .long = "--config",
        .short = "-c",
        .subcommand = "clone",
        .takes_value = true,
    },
    .{
        .command = "git",
        .long = "--jobs",
        .short = "-j",
        .subcommand = "clone",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--local", .short = "-l", .subcommand = "clone" },
    .{ .command = "git", .long = "--no-checkout", .short = "-n", .subcommand = "clone" },
    .{
        .command = "git",
        .long = "--origin",
        .short = "-o",
        .subcommand = "clone",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--quiet", .short = "-q", .subcommand = "clone" },
    .{ .command = "git", .long = "--shared", .short = "-s", .subcommand = "clone" },
    .{
        .command = "git",
        .long = "--upload-pack",
        .short = "-u",
        .subcommand = "clone",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--verbose", .short = "-v", .subcommand = "clone" },
    .{ .command = "git", .long = "--all", .short = "-a", .subcommand = "commit" },
    .{
        .command = "git",
        .long = "--message",
        .short = "-m",
        .subcommand = "commit",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--quiet", .short = "-q", .subcommand = "commit" },
    .{ .command = "git", .long = "--edit", .short = "-e", .subcommand = "config" },
    .{
        .command = "git",
        .long = "--file",
        .short = "-f",
        .subcommand = "config",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--list", .short = "-l", .subcommand = "config" },
    .{ .command = "git", .long = "--null", .short = "-z", .subcommand = "config" },
    .{
        .command = "git",
        .long = "--find-renames",
        .short = "-M",
        .subcommand = "diff",
        .takes_optional_value = true,
    },
    .{ .command = "git", .long = "--function-context", .short = "-W", .subcommand = "diff" },
    .{ .command = "git", .long = "--ignore-all-space", .short = "-w", .subcommand = "diff" },
    .{ .command = "git", .long = "--ignore-space-change", .short = "-b", .subcommand = "diff" },
    .{ .command = "git", .long = "--irreversible-delete", .short = "-D", .subcommand = "diff" },
    .{ .command = "git", .long = "--no-patch", .short = "-s", .subcommand = "diff" },
    .{ .command = "git", .long = "--patch", .short = "-p", .subcommand = "diff" },
    .{ .command = "git", .long = "--text", .short = "-a", .subcommand = "diff" },
    .{
        .command = "git",
        .long = "--unified",
        .short = "-U",
        .subcommand = "diff",
        .takes_optional_value = true,
    },
    .{ .command = "git", .long = "--append", .short = "-a", .subcommand = "fetch" },
    .{ .command = "git", .long = "--force", .short = "-f", .subcommand = "fetch" },
    .{
        .command = "git",
        .long = "--jobs",
        .short = "-j",
        .subcommand = "fetch",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--keep", .short = "-k", .subcommand = "fetch" },
    .{ .command = "git", .long = "--multiple", .short = "-m", .subcommand = "fetch" },
    .{ .command = "git", .long = "--no-tags", .short = "-n", .subcommand = "fetch" },
    .{ .command = "git", .long = "--prune", .short = "-p", .subcommand = "fetch" },
    .{ .command = "git", .long = "--prune-tags", .short = "-P", .subcommand = "fetch" },
    .{ .command = "git", .long = "--quiet", .short = "-q", .subcommand = "fetch" },
    .{
        .command = "git",
        .long = "--server-option",
        .short = "-o",
        .subcommand = "fetch",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--tags", .short = "-t", .subcommand = "fetch" },
    .{ .command = "git", .long = "--update-head-ok", .short = "-u", .subcommand = "fetch" },
    .{ .command = "git", .long = "--verbose", .short = "-v", .subcommand = "fetch" },
    .{
        .command = "git",
        .long = "--after-context",
        .short = "-A",
        .subcommand = "grep",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--basic-regexp", .short = "-G", .subcommand = "grep" },
    .{
        .command = "git",
        .long = "--before-context",
        .short = "-B",
        .subcommand = "grep",
        .takes_value = true,
    },
    .{
        .command = "git",
        .long = "--context",
        .short = "-C",
        .subcommand = "grep",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--count", .short = "-c", .subcommand = "grep" },
    .{ .command = "git", .long = "--extended-regexp", .short = "-E", .subcommand = "grep" },
    .{ .command = "git", .long = "--files-with-matches", .short = "-l", .subcommand = "grep" },
    .{ .command = "git", .long = "--files-without-match", .short = "-L", .subcommand = "grep" },
    .{ .command = "git", .long = "--fixed-strings", .short = "-F", .subcommand = "grep" },
    .{ .command = "git", .long = "--function-context", .short = "-W", .subcommand = "grep" },
    .{ .command = "git", .long = "--ignore-case", .short = "-i", .subcommand = "grep" },
    .{ .command = "git", .long = "--invert-match", .short = "-v", .subcommand = "grep" },
    .{ .command = "git", .long = "--line-number", .short = "-n", .subcommand = "grep" },
    .{
        .command = "git",
        .long = "--max-count",
        .short = "-m",
        .subcommand = "grep",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--null", .short = "-z", .subcommand = "grep" },
    .{ .command = "git", .long = "--only-matching", .short = "-o", .subcommand = "grep" },
    .{ .command = "git", .long = "--perl-regexp", .short = "-P", .subcommand = "grep" },
    .{ .command = "git", .long = "--quiet", .short = "-q", .subcommand = "grep" },
    .{ .command = "git", .long = "--recursive", .short = "-r", .subcommand = "grep" },
    .{ .command = "git", .long = "--show-function", .short = "-p", .subcommand = "grep" },
    .{ .command = "git", .long = "--text", .short = "-a", .subcommand = "grep" },
    .{ .command = "git", .long = "--word-regexp", .short = "-w", .subcommand = "grep" },
    .{ .command = "git", .long = "--extended-regexp", .short = "-E", .subcommand = "log" },
    .{ .command = "git", .long = "--fixed-strings", .short = "-F", .subcommand = "log" },
    .{ .command = "git", .long = "--function-context", .short = "-W", .subcommand = "log" },
    .{ .command = "git", .long = "--ignore-all-space", .short = "-w", .subcommand = "log" },
    .{ .command = "git", .long = "--ignore-space-change", .short = "-b", .subcommand = "log" },
    .{ .command = "git", .long = "--irreversible-delete", .short = "-D", .subcommand = "log" },
    .{
        .command = "git",
        .long = "--max-count",
        .short = "-n",
        .subcommand = "log",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--no-patch", .short = "-s", .subcommand = "log" },
    .{ .command = "git", .long = "--patch", .short = "-p", .subcommand = "log" },
    .{ .command = "git", .long = "--patch", .short = "-u", .subcommand = "log" },
    .{ .command = "git", .long = "--perl-regexp", .short = "-P", .subcommand = "log" },
    .{ .command = "git", .long = "--quiet", .short = "-q", .subcommand = "log" },
    .{ .command = "git", .long = "--regexp-ignore-case", .short = "-i", .subcommand = "log" },
    .{ .command = "git", .long = "--text", .short = "-a", .subcommand = "log" },
    .{ .command = "git", .long = "--walk-reflogs", .short = "-g", .subcommand = "log" },
    .{ .command = "git", .long = "--cached", .short = "-c", .subcommand = "ls-files" },
    .{ .command = "git", .long = "--deleted", .short = "-d", .subcommand = "ls-files" },
    .{
        .command = "git",
        .long = "--exclude",
        .short = "-x",
        .subcommand = "ls-files",
        .takes_value = true,
    },
    .{
        .command = "git",
        .long = "--exclude-from",
        .short = "-X",
        .subcommand = "ls-files",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--ignored", .short = "-i", .subcommand = "ls-files" },
    .{ .command = "git", .long = "--killed", .short = "-k", .subcommand = "ls-files" },
    .{ .command = "git", .long = "--modified", .short = "-m", .subcommand = "ls-files" },
    .{ .command = "git", .long = "--others", .short = "-o", .subcommand = "ls-files" },
    .{ .command = "git", .long = "--stage", .short = "-s", .subcommand = "ls-files" },
    .{ .command = "git", .long = "--unmerged", .short = "-u", .subcommand = "ls-files" },
    .{ .command = "git", .long = "--edit", .short = "-e", .subcommand = "merge" },
    .{
        .command = "git",
        .long = "--file",
        .short = "-F",
        .subcommand = "merge",
        .takes_value = true,
    },
    .{
        .command = "git",
        .long = "--message",
        .short = "-m",
        .subcommand = "merge",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--quiet", .short = "-q", .subcommand = "merge" },
    .{
        .command = "git",
        .long = "--strategy",
        .short = "-s",
        .subcommand = "merge",
        .takes_value = true,
    },
    .{
        .command = "git",
        .long = "--strategy-option",
        .short = "-X",
        .subcommand = "merge",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--verbose", .short = "-v", .subcommand = "merge" },
    .{ .command = "git", .long = "--dry-run", .short = "-n", .subcommand = "mv" },
    .{ .command = "git", .long = "--force", .short = "-f", .subcommand = "mv" },
    .{ .command = "git", .long = "--verbose", .short = "-v", .subcommand = "mv" },
    .{ .command = "git", .long = "--append", .short = "-a", .subcommand = "pull" },
    .{ .command = "git", .long = "--force", .short = "-f", .subcommand = "pull" },
    .{ .command = "git", .long = "--keep", .short = "-k", .subcommand = "pull" },
    .{ .command = "git", .long = "--prune", .short = "-p", .subcommand = "pull" },
    .{ .command = "git", .long = "--quiet", .short = "-q", .subcommand = "pull" },
    .{ .command = "git", .long = "--rebase", .short = "-r", .subcommand = "pull" },
    .{
        .command = "git",
        .long = "--server-option",
        .short = "-o",
        .subcommand = "pull",
        .takes_value = true,
    },
    .{
        .command = "git",
        .long = "--strategy",
        .short = "-s",
        .subcommand = "pull",
        .takes_value = true,
    },
    .{
        .command = "git",
        .long = "--strategy-option",
        .short = "-X",
        .subcommand = "pull",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--tags", .short = "-t", .subcommand = "pull" },
    .{ .command = "git", .long = "--verbose", .short = "-v", .subcommand = "pull" },
    .{ .command = "git", .long = "--force", .short = "-f", .subcommand = "push" },
    .{ .command = "git", .long = "--quiet", .short = "-q", .subcommand = "push" },
    .{ .command = "git", .long = "--set-upstream", .short = "-u", .subcommand = "push" },
    .{
        .command = "git",
        .long = "--exec",
        .short = "-x",
        .subcommand = "rebase",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--force-rebase", .short = "-f", .subcommand = "rebase" },
    .{ .command = "git", .long = "--interactive", .short = "-i", .subcommand = "rebase" },
    .{ .command = "git", .long = "--merge", .short = "-m", .subcommand = "rebase" },
    .{ .command = "git", .long = "--no-stat", .short = "-n", .subcommand = "rebase" },
    .{ .command = "git", .long = "--quiet", .short = "-q", .subcommand = "rebase" },
    .{
        .command = "git",
        .long = "--strategy",
        .short = "-s",
        .subcommand = "rebase",
        .takes_value = true,
    },
    .{
        .command = "git",
        .long = "--strategy-option",
        .short = "-X",
        .subcommand = "rebase",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--verbose", .short = "-v", .subcommand = "rebase" },
    .{ .command = "git", .long = "--verbose", .short = "-v", .subcommand = "remote" },
    .{ .command = "git", .long = "--intent-to-add", .short = "-N", .subcommand = "reset" },
    .{ .command = "git", .long = "--patch", .short = "-p", .subcommand = "reset" },
    .{ .command = "git", .long = "--quiet", .short = "-q", .subcommand = "reset" },
    .{ .command = "git", .long = "--quiet", .short = "-q", .subcommand = "rev-parse" },
    .{ .command = "git", .long = "--dry-run", .short = "-n", .subcommand = "rm" },
    .{ .command = "git", .long = "--force", .short = "-f", .subcommand = "rm" },
    .{ .command = "git", .long = "--quiet", .short = "-q", .subcommand = "rm" },
    .{ .command = "git", .long = "--summary", .short = "-s", .subcommand = "shortlog" },
    .{
        .command = "git",
        .long = "--find-renames",
        .short = "-M",
        .subcommand = "show",
        .takes_optional_value = true,
    },
    .{ .command = "git", .long = "--ignore-all-space", .short = "-w", .subcommand = "show" },
    .{ .command = "git", .long = "--ignore-space-change", .short = "-b", .subcommand = "show" },
    .{ .command = "git", .long = "--no-patch", .short = "-s", .subcommand = "show" },
    .{ .command = "git", .long = "--patch", .short = "-p", .subcommand = "show" },
    .{ .command = "git", .long = "--quiet", .short = "-q", .subcommand = "show" },
    .{
        .command = "git",
        .long = "--unified",
        .short = "-U",
        .subcommand = "show",
        .takes_optional_value = true,
    },
    .{ .command = "git", .long = "--all", .short = "-a", .subcommand = "stash" },
    .{ .command = "git", .long = "--include-untracked", .short = "-u", .subcommand = "stash" },
    .{ .command = "git", .long = "--keep-index", .short = "-k", .subcommand = "stash" },
    .{
        .command = "git",
        .long = "--message",
        .short = "-m",
        .subcommand = "stash",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--patch", .short = "-p", .subcommand = "stash" },
    .{ .command = "git", .long = "--quiet", .short = "-q", .subcommand = "stash" },
    .{ .command = "git", .long = "--staged", .short = "-S", .subcommand = "stash" },
    .{ .command = "git", .long = "--branch", .short = "-b", .subcommand = "status" },
    .{
        .command = "git",
        .long = "--find-renames",
        .short = "-M",
        .subcommand = "status",
        .takes_optional_value = true,
    },
    .{ .command = "git", .long = "--null", .short = "-z", .subcommand = "status" },
    .{ .command = "git", .long = "--short", .short = "-s", .subcommand = "status" },
    .{
        .command = "git",
        .long = "--untracked-files",
        .short = "-u",
        .subcommand = "status",
        .takes_optional_value = true,
    },
    .{ .command = "git", .long = "--verbose", .short = "-v", .subcommand = "status" },
    .{ .command = "git", .long = "--annotate", .short = "-a", .subcommand = "tag" },
    .{ .command = "git", .long = "--delete", .short = "-d", .subcommand = "tag" },
    .{ .command = "git", .long = "--edit", .short = "-e", .subcommand = "tag" },
    .{
        .command = "git",
        .long = "--file",
        .short = "-F",
        .subcommand = "tag",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--force", .short = "-f", .subcommand = "tag" },
    .{ .command = "git", .long = "--ignore-case", .short = "-i", .subcommand = "tag" },
    .{ .command = "git", .long = "--list", .short = "-l", .subcommand = "tag" },
    .{
        .command = "git",
        .long = "--local-user",
        .short = "-u",
        .subcommand = "tag",
        .takes_value = true,
    },
    .{
        .command = "git",
        .long = "--message",
        .short = "-m",
        .subcommand = "tag",
        .takes_value = true,
    },
    .{ .command = "git", .long = "--sign", .short = "-s", .subcommand = "tag" },
    .{ .command = "git", .long = "--verify", .short = "-v", .subcommand = "tag" },
    .{ .command = "git", .long = "--dry-run", .short = "-n", .subcommand = "worktree" },
    .{ .command = "git", .long = "--force", .short = "-f", .subcommand = "worktree" },
    .{ .command = "git", .long = "--quiet", .short = "-q", .subcommand = "worktree" },
    .{ .command = "git", .long = "--verbose", .short = "-v", .subcommand = "worktree" },
    .{ .command = "grep", .long = "--after-context", .short = "-A", .takes_value = true },
    .{ .command = "grep", .long = "--basic-regexp", .short = "-G" },
    .{ .command = "grep", .long = "--before-context", .short = "-B", .takes_value = true },
    .{ .command = "grep", .long = "--byte-offset", .short = "-b" },
    .{ .command = "grep", .long = "--context", .short = "-C", .takes_value = true },
    .{ .command = "grep", .long = "--count", .short = "-c" },
    .{ .command = "grep", .long = "--dereference-recursive", .short = "-R" },
    .{ .command = "grep", .long = "--extended-regexp", .short = "-E" },
    .{ .command = "grep", .long = "--file", .short = "-f", .takes_value = true },
    .{ .command = "grep", .long = "--files-with-matches", .short = "-l" },
    .{ .command = "grep", .long = "--files-without-match", .short = "-L" },
    .{ .command = "grep", .long = "--fixed-strings", .short = "-F" },
    .{ .command = "grep", .long = "--ignore-case", .short = "-i" },
    .{ .command = "grep", .long = "--invert-match", .short = "-v" },
    .{ .command = "grep", .long = "--line-number", .short = "-n" },
    .{ .command = "grep", .long = "--line-regexp", .short = "-x" },
    .{ .command = "grep", .long = "--max-count", .short = "-m", .takes_value = true },
    .{ .command = "grep", .long = "--no-filename", .short = "-h" },
    .{ .command = "grep", .long = "--no-messages", .short = "-s" },
    .{ .command = "grep", .long = "--null", .short = "-Z" },
    .{ .command = "grep", .long = "--null-data", .short = "-z" },
    .{ .command = "grep", .long = "--only-matching", .short = "-o" },
    .{ .command = "grep", .long = "--perl-regexp", .short = "-P" },
    .{ .command = "grep", .long = "--quiet", .short = "-q" },
    .{ .command = "grep", .long = "--recursive", .short = "-r" },
    .{ .command = "grep", .long = "--regexp", .short = "-e", .takes_value = true },
    .{ .command = "grep", .long = "--text", .short = "-a" },
    .{ .command = "grep", .long = "--with-filename", .short = "-H" },
    .{ .command = "grep", .long = "--word-regexp", .short = "-w" },
    .{ .command = "ln", .long = "--force", .short = "-f" },
    .{ .command = "ln", .long = "--interactive", .short = "-i" },
    .{ .command = "ln", .long = "--logical", .short = "-L" },
    .{ .command = "ln", .long = "--no-dereference", .short = "-n" },
    .{ .command = "ln", .long = "--no-target-directory", .short = "-T" },
    .{ .command = "ln", .long = "--physical", .short = "-P" },
    .{ .command = "ln", .long = "--relative", .short = "-r" },
    .{ .command = "ln", .long = "--symbolic", .short = "-s" },
    .{ .command = "ln", .long = "--verbose", .short = "-v" },
    .{ .command = "mkdir", .long = "--mode", .short = "-m", .takes_value = true },
    .{ .command = "mkdir", .long = "--parents", .short = "-p" },
    .{ .command = "mkdir", .long = "--verbose", .short = "-v" },
    .{ .command = "mv", .long = "--force", .short = "-f" },
    .{ .command = "mv", .long = "--interactive", .short = "-i" },
    .{ .command = "mv", .long = "--no-clobber", .short = "-n" },
    .{ .command = "mv", .long = "--no-target-directory", .short = "-T" },
    .{ .command = "mv", .long = "--update", .short = "-u" },
    .{ .command = "mv", .long = "--verbose", .short = "-v" },
    .{ .command = "pgrep", .long = "--count", .short = "-c" },
    .{ .command = "pgrep", .long = "--delimiter", .short = "-d", .takes_value = true },
    .{ .command = "pgrep", .long = "--euid", .short = "-u", .takes_value = true },
    .{ .command = "pgrep", .long = "--exact", .short = "-x" },
    .{ .command = "pgrep", .long = "--full", .short = "-f" },
    .{ .command = "pgrep", .long = "--ignore-case", .short = "-i" },
    .{ .command = "pgrep", .long = "--inverse", .short = "-v" },
    .{ .command = "pgrep", .long = "--list-full", .short = "-a" },
    .{ .command = "pgrep", .long = "--list-name", .short = "-l" },
    .{ .command = "pgrep", .long = "--newest", .short = "-n" },
    .{ .command = "pgrep", .long = "--oldest", .short = "-o" },
    .{ .command = "pgrep", .long = "--uid", .short = "-U", .takes_value = true },
    .{
        .command = "pip",
        .long = "--constraint",
        .short = "-c",
        .subcommand = "download",
        .takes_value = true,
    },
    .{
        .command = "pip",
        .long = "--dest",
        .short = "-d",
        .subcommand = "download",
        .takes_value = true,
    },
    .{
        .command = "pip",
        .long = "--find-links",
        .short = "-f",
        .subcommand = "download",
        .takes_value = true,
    },
    .{
        .command = "pip",
        .long = "--index-url",
        .short = "-i",
        .subcommand = "download",
        .takes_value = true,
    },
    .{ .command = "pip", .long = "--quiet", .short = "-q", .subcommand = "download" },
    .{
        .command = "pip",
        .long = "--requirement",
        .short = "-r",
        .subcommand = "download",
        .takes_value = true,
    },
    .{ .command = "pip", .long = "--verbose", .short = "-v", .subcommand = "download" },
    .{ .command = "pip", .long = "--local", .short = "-l", .subcommand = "freeze" },
    .{ .command = "pip", .long = "--quiet", .short = "-q", .subcommand = "freeze" },
    .{
        .command = "pip",
        .long = "--requirement",
        .short = "-r",
        .subcommand = "freeze",
        .takes_value = true,
    },
    .{ .command = "pip", .long = "--verbose", .short = "-v", .subcommand = "freeze" },
    .{
        .command = "pip",
        .long = "--constraint",
        .short = "-c",
        .subcommand = "install",
        .takes_value = true,
    },
    .{
        .command = "pip",
        .long = "--editable",
        .short = "-e",
        .subcommand = "install",
        .takes_value = true,
    },
    .{
        .command = "pip",
        .long = "--find-links",
        .short = "-f",
        .subcommand = "install",
        .takes_value = true,
    },
    .{ .command = "pip", .long = "--ignore-installed", .short = "-I", .subcommand = "install" },
    .{
        .command = "pip",
        .long = "--index-url",
        .short = "-i",
        .subcommand = "install",
        .takes_value = true,
    },
    .{ .command = "pip", .long = "--quiet", .short = "-q", .subcommand = "install" },
    .{
        .command = "pip",
        .long = "--requirement",
        .short = "-r",
        .subcommand = "install",
        .takes_value = true,
    },
    .{
        .command = "pip",
        .long = "--target",
        .short = "-t",
        .subcommand = "install",
        .takes_value = true,
    },
    .{ .command = "pip", .long = "--upgrade", .short = "-U", .subcommand = "install" },
    .{ .command = "pip", .long = "--verbose", .short = "-v", .subcommand = "install" },
    .{ .command = "pip", .long = "--editable", .short = "-e", .subcommand = "list" },
    .{ .command = "pip", .long = "--local", .short = "-l", .subcommand = "list" },
    .{ .command = "pip", .long = "--outdated", .short = "-o", .subcommand = "list" },
    .{ .command = "pip", .long = "--quiet", .short = "-q", .subcommand = "list" },
    .{ .command = "pip", .long = "--uptodate", .short = "-u", .subcommand = "list" },
    .{ .command = "pip", .long = "--verbose", .short = "-v", .subcommand = "list" },
    .{ .command = "pip", .long = "--quiet", .short = "-q", .subcommand = "uninstall" },
    .{
        .command = "pip",
        .long = "--requirement",
        .short = "-r",
        .subcommand = "uninstall",
        .takes_value = true,
    },
    .{ .command = "pip", .long = "--verbose", .short = "-v", .subcommand = "uninstall" },
    .{ .command = "pip", .long = "--yes", .short = "-y", .subcommand = "uninstall" },
    .{ .command = "pkill", .long = "--count", .short = "-c" },
    .{ .command = "pkill", .long = "--echo", .short = "-e" },
    .{ .command = "pkill", .long = "--euid", .short = "-u", .takes_value = true },
    .{ .command = "pkill", .long = "--exact", .short = "-x" },
    .{ .command = "pkill", .long = "--full", .short = "-f" },
    .{ .command = "pkill", .long = "--ignore-case", .short = "-i" },
    .{ .command = "pkill", .long = "--newest", .short = "-n" },
    .{ .command = "pkill", .long = "--oldest", .short = "-o" },
    .{ .command = "pkill", .long = "--uid", .short = "-U", .takes_value = true },
    .{ .command = "pytest", .long = "--config-file", .short = "-c", .takes_value = true },
    .{ .command = "pytest", .long = "--exitfirst", .short = "-x" },
    .{ .command = "pytest", .long = "--pythonwarnings", .short = "-W", .takes_value = true },
    .{ .command = "pytest", .long = "--quiet", .short = "-q" },
    .{ .command = "pytest", .long = "--showlocals", .short = "-l" },
    .{ .command = "pytest", .long = "--verbose", .short = "-v" },
    .{ .command = "rg", .long = "--after-context", .short = "-A", .takes_value = true },
    .{ .command = "rg", .long = "--before-context", .short = "-B", .takes_value = true },
    .{ .command = "rg", .long = "--byte-offset", .short = "-b" },
    .{ .command = "rg", .long = "--case-sensitive", .short = "-s" },
    .{ .command = "rg", .long = "--context", .short = "-C", .takes_value = true },
    .{ .command = "rg", .long = "--count", .short = "-c" },
    .{ .command = "rg", .long = "--encoding", .short = "-E", .takes_value = true },
    .{ .command = "rg", .long = "--file", .short = "-f", .takes_value = true },
    .{ .command = "rg", .long = "--files-with-matches", .short = "-l" },
    .{ .command = "rg", .long = "--fixed-strings", .short = "-F" },
    .{ .command = "rg", .long = "--follow", .short = "-L" },
    .{ .command = "rg", .long = "--glob", .short = "-g", .takes_value = true },
    .{ .command = "rg", .long = "--ignore-case", .short = "-i" },
    .{ .command = "rg", .long = "--invert-match", .short = "-v" },
    .{ .command = "rg", .long = "--line-number", .short = "-n" },
    .{ .command = "rg", .long = "--line-regexp", .short = "-x" },
    .{ .command = "rg", .long = "--max-columns", .short = "-M", .takes_value = true },
    .{ .command = "rg", .long = "--max-count", .short = "-m", .takes_value = true },
    .{ .command = "rg", .long = "--max-depth", .short = "-d", .takes_value = true },
    .{ .command = "rg", .long = "--multiline", .short = "-U" },
    .{ .command = "rg", .long = "--no-filename", .short = "-I" },
    .{ .command = "rg", .long = "--no-line-number", .short = "-N" },
    .{ .command = "rg", .long = "--only-matching", .short = "-o" },
    .{ .command = "rg", .long = "--pcre2", .short = "-P" },
    .{ .command = "rg", .long = "--pretty", .short = "-p" },
    .{ .command = "rg", .long = "--quiet", .short = "-q" },
    .{ .command = "rg", .long = "--regexp", .short = "-e", .takes_value = true },
    .{ .command = "rg", .long = "--replace", .short = "-r", .takes_value = true },
    .{ .command = "rg", .long = "--search-zip", .short = "-z" },
    .{ .command = "rg", .long = "--smart-case", .short = "-S" },
    .{ .command = "rg", .long = "--text", .short = "-a" },
    .{ .command = "rg", .long = "--threads", .short = "-j", .takes_value = true },
    .{ .command = "rg", .long = "--type", .short = "-t", .takes_value = true },
    .{ .command = "rg", .long = "--type-not", .short = "-T", .takes_value = true },
    .{ .command = "rg", .long = "--unrestricted", .short = "-u" },
    .{ .command = "rg", .long = "--with-filename", .short = "-H" },
    .{ .command = "rg", .long = "--word-regexp", .short = "-w" },
    .{ .command = "rm", .long = "--dir", .short = "-d" },
    .{ .command = "rm", .long = "--force", .short = "-f" },
    .{ .command = "rm", .long = "--recursive", .short = "-R" },
    .{ .command = "rm", .long = "--recursive", .short = "-r" },
    .{ .command = "rm", .long = "--verbose", .short = "-v" },
    .{ .command = "tar", .long = "--bzip2", .short = "-j" },
    .{ .command = "tar", .long = "--create", .short = "-c" },
    .{ .command = "tar", .long = "--directory", .short = "-C", .takes_value = true },
    .{ .command = "tar", .long = "--extract", .short = "-x" },
    .{ .command = "tar", .long = "--file", .short = "-f", .takes_value = true },
    .{ .command = "tar", .long = "--gzip", .short = "-z" },
    .{ .command = "tar", .long = "--list", .short = "-t" },
    .{ .command = "tar", .long = "--verbose", .short = "-v" },
    .{ .command = "tar", .long = "--xz", .short = "-J" },
};

const value_option_table = [_]ValueOptionEntry{
    .{ .command = "chmod", .long_values = &.{"--reference"} },
    .{ .command = "chown", .long_values = &.{ "--from", "--reference" } },
    .{
        .command = "cp",
        .long_values = &.{
            "--no-preserve",
            "--suffix",
            "--target-directory",
        },
        .short_values = "St",
    },
    .{
        .command = "curl",
        .long_values = &.{
            "--cacert",
            "--capath",
            "--cert",
            "--config",
            "--connect-timeout",
            "--connect-to",
            "--cookie",
            "--cookie-jar",
            "--data-ascii",
            "--data-binary",
            "--data-raw",
            "--data-urlencode",
            "--dump-header",
            "--form",
            "--form-string",
            "--interface",
            "--json",
            "--key",
            "--limit-rate",
            "--max-redirs",
            "--max-time",
            "--oauth2-bearer",
            "--output-dir",
            "--proxy",
            "--proxy-user",
            "--range",
            "--referer",
            "--resolve",
            "--retry",
            "--retry-delay",
            "--retry-max-time",
            "--unix-socket",
            "--upload-file",
            "--url",
            "--user-agent",
            "--write-out",
        },
        .short_values = "AbcCDeEFKmPrtTUwxyYz",
    },
    .{
        .command = "docker",
        .long_values = &.{
            "--config",
            "--context",
            "--host",
            "--log-level",
            "--tlscacert",
            "--tlscert",
            "--tlskey",
        },
        .short_values = "cHl",
    },
    .{
        .command = "docker",
        .long_values = &.{
            "--add-host",
            "--build-arg",
            "--builder",
            "--cache-from",
            "--cache-to",
            "--cgroup-parent",
            "--cpu-period",
            "--cpu-quota",
            "--cpu-shares",
            "--cpus",
            "--cpuset-cpus",
            "--cpuset-mems",
            "--iidfile",
            "--label",
            "--memory",
            "--metadata-file",
            "--network",
            "--platform",
            "--progress",
            "--provenance",
            "--sbom",
            "--secret",
            "--shm-size",
            "--ssh",
            "--target",
            "--ulimit",
        },
        .short_values = "cm",
        .subcommand = "build",
    },
    .{
        .command = "docker",
        .long_values = &.{
            "--ansi",
            "--env-file",
            "--parallel",
            "--profile",
            "--progress",
            "--project-directory",
        },
        .subcommand = "compose",
    },
    .{
        .command = "docker",
        .long_values = &.{
            "--detach-keys",
            "--env-file",
        },
        .subcommand = "exec",
    },
    .{
        .command = "docker",
        .long_values = &.{"--format"},
        .subcommand = "images",
    },
    .{
        .command = "docker",
        .long_values = &.{
            "--since",
            "--tail",
            "--until",
        },
        .short_values = "n",
        .subcommand = "logs",
    },
    .{
        .command = "docker",
        .long_values = &.{
            "--format",
            "--last",
        },
        .short_values = "n",
        .subcommand = "ps",
    },
    .{
        .command = "docker",
        .long_values = &.{"--platform"},
        .subcommand = "pull",
    },
    .{
        .command = "docker",
        .long_values = &.{
            "--add-host",
            "--annotation",
            "--attach",
            "--blkio-weight",
            "--blkio-weight-device",
            "--cap-add",
            "--cap-drop",
            "--cgroup-parent",
            "--cgroupns",
            "--cidfile",
            "--cpu-period",
            "--cpu-quota",
            "--cpu-rt-period",
            "--cpu-rt-runtime",
            "--cpu-shares",
            "--cpus",
            "--cpuset-cpus",
            "--cpuset-mems",
            "--detach-keys",
            "--device",
            "--device-cgroup-rule",
            "--device-read-bps",
            "--device-read-iops",
            "--device-write-bps",
            "--device-write-iops",
            "--dns",
            "--dns-option",
            "--dns-search",
            "--domainname",
            "--entrypoint",
            "--env-file",
            "--expose",
            "--gpus",
            "--group-add",
            "--health-cmd",
            "--health-interval",
            "--health-retries",
            "--health-start-interval",
            "--health-start-period",
            "--health-timeout",
            "--hostname",
            "--ip",
            "--ip6",
            "--ipc",
            "--isolation",
            "--kernel-memory",
            "--label",
            "--label-file",
            "--link",
            "--link-local-ip",
            "--log-driver",
            "--log-opt",
            "--mac-address",
            "--memory",
            "--memory-reservation",
            "--memory-swap",
            "--memory-swappiness",
            "--mount",
            "--name",
            "--net",
            "--net-alias",
            "--network",
            "--network-alias",
            "--oom-score-adj",
            "--pid",
            "--pids-limit",
            "--platform",
            "--pull",
            "--restart",
            "--runtime",
            "--security-opt",
            "--shm-size",
            "--stop-signal",
            "--stop-timeout",
            "--storage-opt",
            "--sysctl",
            "--tmpfs",
            "--ulimit",
            "--userns",
            "--uts",
            "--volume-driver",
            "--volumes-from",
        },
        .short_values = "achlm",
        .subcommand = "run",
    },
    .{
        .command = "git",
        .long_values = &.{
            "--config-env",
            "--git-dir",
            "--namespace",
            "--super-prefix",
            "--work-tree",
        },
        .short_values = "cC",
    },
    .{
        .command = "git",
        .long_values = &.{
            "--chmod",
            "--pathspec-from-file",
        },
        .subcommand = "add",
    },
    .{
        .command = "git",
        .long_values = &.{
            "--contains",
            "--format",
            "--merged",
            "--no-contains",
            "--no-merged",
            "--points-at",
            "--set-upstream-to",
            "--sort",
        },
        .short_values = "u",
        .subcommand = "branch",
    },
    .{
        .command = "git",
        .long_values = &.{
            "--conflict",
            "--inter-hunk-context",
            "--orphan",
            "--pathspec-from-file",
        },
        .short_values = "bBU",
        .subcommand = "checkout",
    },
    .{
        .command = "git",
        .long_values = &.{
            "--cleanup",
            "--empty",
            "--strategy",
        },
        .subcommand = "cherry-pick",
    },
    .{
        .command = "git",
        .long_values = &.{"--exclude"},
        .short_values = "e",
        .subcommand = "clean",
    },
    .{
        .command = "git",
        .long_values = &.{
            "--bundle-uri",
            "--depth",
            "--filter",
            "--ref-format",
            "--reference",
            "--reference-if-able",
            "--revision",
            "--separate-git-dir",
            "--server-option",
            "--shallow-exclude",
            "--shallow-since",
            "--template",
        },
        .subcommand = "clone",
    },
    .{
        .command = "git",
        .long_values = &.{
            "--author",
            "--cleanup",
            "--date",
            "--file",
            "--fixup",
            "--pathspec-from-file",
            "--reedit-message",
            "--reuse-message",
            "--squash",
            "--template",
            "--trailer",
        },
        .short_values = "cCFt",
        .subcommand = "commit",
    },
    .{
        .command = "git",
        .long_values = &.{
            "--blob",
            "--default",
            "--type",
            "--url",
            "--value",
        },
        .subcommand = "config",
    },
    .{
        .command = "git",
        .long_values = &.{
            "--diff-filter",
            "--dst-prefix",
            "--find-object",
            "--inter-hunk-context",
            "--line-prefix",
            "--output",
            "--relative",
            "--src-prefix",
            "--unified",
            "--word-diff-regex",
        },
        .short_values = "GLOS",
        .subcommand = "diff",
    },
    .{
        .command = "git",
        .long_values = &.{
            "--deepen",
            "--depth",
            "--filter",
            "--negotiation-tip",
            "--refmap",
            "--shallow-exclude",
            "--shallow-since",
            "--upload-pack",
        },
        .subcommand = "fetch",
    },
    .{
        .command = "git",
        .long_values = &.{
            "--max-depth",
            "--threads",
        },
        .short_values = "ef",
        .subcommand = "grep",
    },
    .{
        .command = "git",
        .long_values = &.{
            "--after",
            "--author",
            "--before",
            "--committer",
            "--date",
            "--decorate-refs",
            "--decorate-refs-exclude",
            "--diff-filter",
            "--find-object",
            "--format",
            "--grep",
            "--output",
            "--pretty",
            "--since",
            "--skip",
            "--until",
        },
        .short_values = "GLOS",
        .subcommand = "log",
    },
    .{
        .command = "git",
        .long_values = &.{
            "--cleanup",
            "--into-name",
        },
        .subcommand = "merge",
    },
    .{
        .command = "git",
        .long_values = &.{
            "--cleanup",
            "--deepen",
            "--depth",
            "--negotiation-tip",
            "--refmap",
            "--shallow-exclude",
            "--shallow-since",
            "--upload-pack",
        },
        .subcommand = "pull",
    },
    .{
        .command = "git",
        .long_values = &.{
            "--exec",
            "--push-option",
            "--receive-pack",
            "--repo",
        },
        .short_values = "o",
        .subcommand = "push",
    },
    .{
        .command = "git",
        .long_values = &.{
            "--empty",
            "--onto",
            "--whitespace",
        },
        .short_values = "C",
        .subcommand = "rebase",
    },
    .{
        .command = "git",
        .short_values = "mt",
        .subcommand = "remote",
    },
    .{
        .command = "git",
        .long_values = &.{
            "--inter-hunk-context",
            "--pathspec-from-file",
        },
        .short_values = "U",
        .subcommand = "reset",
    },
    .{
        .command = "git",
        .long_values = &.{"--pathspec-from-file"},
        .subcommand = "rm",
    },
    .{
        .command = "git",
        .long_values = &.{"--group"},
        .subcommand = "shortlog",
    },
    .{
        .command = "git",
        .long_values = &.{
            "--decorate-refs",
            "--decorate-refs-exclude",
            "--diff-filter",
            "--find-object",
            "--format",
            "--output",
            "--pretty",
        },
        .short_values = "GLOS",
        .subcommand = "show",
    },
    .{
        .command = "git",
        .long_values = &.{"--pathspec-from-file"},
        .subcommand = "stash",
    },
    .{
        .command = "git",
        .long_values = &.{
            "--cleanup",
            "--contains",
            "--format",
            "--merged",
            "--no-contains",
            "--no-merged",
            "--points-at",
            "--sort",
            "--trailer",
        },
        .subcommand = "tag",
    },
    .{
        .command = "git",
        .long_values = &.{
            "--expire",
            "--reason",
        },
        .short_values = "bB",
        .subcommand = "worktree",
    },
    .{
        .command = "grep",
        .long_values = &.{
            "--binary-files",
            "--devices",
            "--directories",
            "--exclude",
            "--exclude-dir",
            "--exclude-from",
            "--group-separator",
            "--include",
            "--label",
        },
        .short_values = "dD",
    },
    .{
        .command = "ln",
        .long_values = &.{
            "--suffix",
            "--target-directory",
        },
        .short_values = "St",
    },
    .{
        .command = "mkdir",
        .long_values = &.{"--mode"},
        .short_values = "m",
    },
    .{
        .command = "mv",
        .long_values = &.{
            "--suffix",
            "--target-directory",
        },
        .short_values = "St",
    },
    .{
        .command = "pgrep",
        .long_values = &.{
            "--delimiter",
            "--euid",
            "--group",
            "--ns",
            "--nslist",
            "--older",
            "--parent",
            "--pgroup",
            "--pidfile",
            "--session",
            "--terminal",
            "--uid",
        },
        .short_values = "dFgGOPstuU",
    },
    .{
        .command = "pip",
        .long_values = &.{
            "--cache-dir",
            "--cert",
            "--client-cert",
            "--exists-action",
            "--keyring-provider",
            "--log",
            "--proxy",
            "--python",
            "--retries",
            "--timeout",
            "--trusted-host",
        },
    },
    .{
        .command = "pip",
        .long_values = &.{
            "--abi",
            "--build",
            "--config-settings",
            "--constraint",
            "--dest",
            "--extra-index-url",
            "--find-links",
            "--global-option",
            "--implementation",
            "--index-url",
            "--no-binary",
            "--only-binary",
            "--platform",
            "--prefix",
            "--progress-bar",
            "--python-version",
            "--report",
            "--root",
            "--src",
            "--target",
            "--upgrade-strategy",
        },
        .short_values = "bcdfit",
        .subcommand = "install",
    },
    .{
        .command = "pkill",
        .long_values = &.{
            "--euid",
            "--group",
            "--ns",
            "--nslist",
            "--older",
            "--parent",
            "--pgroup",
            "--pidfile",
            "--session",
            "--signal",
            "--terminal",
            "--uid",
        },
        .short_values = "FgGOPstuU",
    },
    .{
        .command = "pytest",
        .long_values = &.{
            "--basetemp",
            "--capture",
            "--code-highlight",
            "--color",
            "--confcutdir",
            "--cov",
            "--cov-report",
            "--deselect",
            "--durations",
            "--durations-min",
            "--ignore",
            "--ignore-glob",
            "--junit-xml",
            "--junitxml",
            "--log-cli-level",
            "--log-date-format",
            "--log-file",
            "--log-format",
            "--log-level",
            "--maxfail",
            "--override-ini",
            "--rootdir",
            "--show-capture",
            "--tb",
        },
        .short_values = "ckmnoprW",
    },
    .{
        .command = "rg",
        .long_values = &.{
            "--color",
            "--colors",
            "--context-separator",
            "--dfa-size-limit",
            "--engine",
            "--field-context-separator",
            "--field-match-separator",
            "--iglob",
            "--ignore-file",
            "--max-filesize",
            "--path-separator",
            "--pre",
            "--pre-glob",
            "--regex-size-limit",
            "--sort",
            "--sortr",
            "--type-add",
            "--type-clear",
        },
    },
    .{
        .command = "tar",
        .long_values = &.{
            "--add-file",
            "--blocking-factor",
            "--checkpoint",
            "--checkpoint-action",
            "--exclude",
            "--exclude-from",
            "--files-from",
            "--group",
            "--info-script",
            "--label",
            "--listed-incremental",
            "--mode",
            "--mtime",
            "--newer",
            "--owner",
            "--starting-file",
            "--strip-components",
            "--tape-length",
            "--transform",
            "--use-compress-program",
            "--xform",
        },
        .short_values = "bFIKLNTVX",
    },
};

const wrapper_table = [_]WrapperSpec{
    .{
        .allows_environment = true,
        .command = "env",
        .long_values = &.{
            "--argv0",
            "--block-signal",
            "--chdir",
            "--default-signal",
            "--ignore-signal",
            "--split-string",
            "--unset",
        },
        .short_values = "CSu",
    },
    .{
        .allows_environment = false,
        .command = "exec",
        .long_values = &.{},
        .short_values = "a",
    },
    .{
        .allows_environment = false,
        .command = "nice",
        .long_values = &.{"--adjustment"},
        .short_values = "n",
    },
    .{
        .allows_environment = false,
        .command = "nohup",
        .long_values = &.{},
        .short_values = "",
    },
    .{
        .allows_environment = true,
        .command = "sudo",
        .long_values = &.{
            "--chdir",
            "--chroot",
            "--close-from",
            "--command-timeout",
            "--group",
            "--host",
            "--other-user",
            "--prompt",
            "--role",
            "--type",
            "--user",
        },
        .short_values = "CDghprRtTuU",
    },
    .{
        .allows_environment = false,
        .command = "time",
        .long_values = &.{
            "--format",
            "--output",
        },
        .short_values = "fo",
    },
};

comptime {
    @setEvalBranchQuota(2_000_000);

    for (flag_table, 0..) |entry, index| {
        assert(entry.command.len > 0);
        assert(entry.short.len == 2);
        assert(entry.short[0] == '-');
        assert(std.ascii.isAlphabetic(entry.short[1]));
        assert(std.mem.startsWith(u8, entry.long, "--"));
        assert(entry.long.len > 2);
        assert(!(entry.takes_optional_value and entry.takes_value));

        for (flag_table[index + 1 ..]) |other| {
            if (!std.mem.eql(u8, entry.command, other.command)) continue;

            assert((entry.subcommand == null) == (other.subcommand == null));

            if (entry_matches(&.{
                .command = other.command,
                .entry_command = entry.command,
                .entry_subcommand = entry.subcommand,
                .subcommand = other.subcommand,
            })) {
                assert(!std.mem.eql(u8, entry.short, other.short));
            }
        }
    }

    for (value_option_table) |entry| {
        assert(entry.command.len > 0);

        for (entry.short_values) |letter| assert(std.ascii.isAlphabetic(letter));
        for (entry.long_values) |option| assert(std.mem.startsWith(u8, option, "--"));
    }

    for (wrapper_table) |specification| {
        assert(specification.command.len > 0);

        for (specification.short_values) |letter| assert(std.ascii.isAlphabetic(letter));
        for (specification.long_values) |option| assert(std.mem.startsWith(u8, option, "--"));
    }
}

pub fn run(context: *const Context, sink: *Sink) void {
    var tracker = ZigRunTracker.init();
    const is_rust = context.front.language == .rust;
    const is_zig = context.front.language == .zig;

    for (context.tokens, 0..) |token, position| {
        const index: u32 = @intCast(position);

        if (is_zig) {
            if (token.kind == .identifier) {
                handle_zig_identifier(context, &tracker, index, sink);

                continue;
            }
        }

        if (is_rust) {
            if (token.kind == .identifier) {
                handle_rust_identifier(context, &tracker, index, sink);

                continue;
            }
        }

        if (opens_argument_list(token)) {
            if (tracker.handled_count > 0) {
                if (tracker_is_handled(&tracker, index)) continue;
            }

            const close = context.pairs.partner_of(index) orelse continue;

            assert(close > index);

            check_list(context, .{ .close = close, .open = index }, sink);

            continue;
        }

        if (!token.is_punctuation(.paren_open)) continue;

        const close = context.pairs.partner_of(index) orelse continue;

        assert(close > index);

        if (is_python_tuple_open(context, index)) {
            check_list(context, .{ .close = close, .open = index }, sink);
        } else if (variadic_call_kind(context, index)) |kind| {
            check_variadic_call(context, .{ .close = close, .open = index }, kind, sink);
        } else if (is_node_process_call(context, index)) {
            check_node_process_call(context, &tracker, .{ .close = close, .open = index }, sink);
        } else {}
    }
}

fn handle_zig_identifier(
    context: *const Context,
    tracker: *ZigRunTracker,
    index: u32,
    sink: *Sink,
) void {
    assert(index < context.tokens.len);
    assert(context.tokens[index].kind == .identifier);

    const name = context.text(context.tokens[index]);

    if (std.mem.eql(u8, name, "addSystemCommand")) {
        handle_zig_add_system_command(context, tracker, index, sink);

        return;
    }

    handle_zig_run_method(context, tracker, index, name, sink);
}

fn handle_rust_identifier(
    context: *const Context,
    tracker: *ZigRunTracker,
    index: u32,
    sink: *Sink,
) void {
    assert(index < context.tokens.len);
    assert(context.tokens[index].kind == .identifier);

    const name = context.text(context.tokens[index]);

    if (std.mem.eql(u8, name, "new")) {
        if (rust_command_type_index(context, index)) |command_index| {
            handle_rust_command_new(
                context,
                tracker,
                .{ .command_index = command_index, .index_new = index },
                sink,
            );

            return;
        }
    }

    handle_rust_command_method(context, tracker, index, name, sink);
}

fn rust_command_type_index(context: *const Context, method_index: u32) ?u32 {
    assert(method_index < context.tokens.len);
    assert(context.tokens[method_index].kind == .identifier);

    const separator = context.significant_before(method_index) orelse return null;
    if (!context.is_path_separator(context.tokens[separator])) return null;

    const command = context.significant_before(separator) orelse return null;
    if (context.tokens[command].kind != .identifier) return null;
    if (!std.mem.eql(u8, context.text(context.tokens[command]), "Command")) return null;

    assert(command < method_index);

    return command;
}

fn handle_rust_command_new(
    context: *const Context,
    tracker: *ZigRunTracker,
    options: struct { command_index: u32, index_new: u32 },
    sink: *Sink,
) void {
    assert(options.command_index < options.index_new);
    assert(options.index_new < context.tokens.len);

    const parens = rust_call_parens(context, options.index_new) orelse return;

    const first = next_argument_range(context, .{
        .close = parens[1],
        .cursor = parens[0] + 1,
        .open = parens[0],
    }) orelse return;

    var scanner = CommandScanner.init();

    advance_scanner(&scanner, context, .{ .end = first[1], .start = first[0] }, sink);

    const terminal = rust_scan_chain(&scanner, context, tracker, parens[1], sink);
    if (terminal) return;

    const target = rust_assignment_target(context, options.command_index) orelse return;
    const function_node = zig_function_node(context, context.tokens[options.index_new].offset);

    tracker_put(tracker, function_node, target, &scanner);
}

fn handle_rust_command_method(
    context: *const Context,
    tracker: *ZigRunTracker,
    method_index: u32,
    name: []const u8,
    sink: *Sink,
) void {
    assert(method_index < context.tokens.len);
    assert(name.len > 0);

    const receiver = zig_receiver_name(context, method_index) orelse return;
    const function_node = zig_function_node(context, context.tokens[method_index].offset);
    const scanner = tracker_find(tracker, function_node, receiver) orelse return;
    const parens = rust_call_parens(context, method_index) orelse return;

    if (rust_apply_command_method(scanner, context, tracker, name, parens, sink)) return;

    _ = rust_scan_chain(scanner, context, tracker, parens[1], sink);
}

fn rust_scan_chain(
    scanner: *CommandScanner,
    context: *const Context,
    tracker: *ZigRunTracker,
    start_after: u32,
    sink: *Sink,
) bool {
    assert(start_after < context.tokens.len);
    assert(context.tokens[start_after].is_punctuation(.paren_close));

    var cursor = start_after;

    for (0..rust_chain_methods_max) |_| {
        const dot = context.significant_after(cursor) orelse return false;
        if (!context.tokens[dot].is_punctuation(.dot)) return false;

        const method = context.significant_after(dot) orelse return false;
        if (context.tokens[method].kind != .identifier) return false;

        const parens = rust_call_parens(context, method) orelse return false;
        const name = context.text(context.tokens[method]);

        if (rust_apply_command_method(scanner, context, tracker, name, parens, sink)) {
            return true;
        }

        cursor = parens[1];
    }

    return false;
}

fn rust_apply_command_method(
    scanner: *CommandScanner,
    context: *const Context,
    tracker: *ZigRunTracker,
    name: []const u8,
    parens: [2]u32,
    sink: *Sink,
) bool {
    assert(name.len > 0);
    assert(parens[0] < parens[1]);

    if (std.mem.eql(u8, name, "arg")) {
        const range = next_argument_range(context, .{
            .close = parens[1],
            .cursor = parens[0] + 1,
            .open = parens[0],
        }) orelse return false;

        advance_scanner(scanner, context, .{ .end = range[1], .start = range[0] }, sink);

        return false;
    }

    if (std.mem.eql(u8, name, "args")) {
        const range = next_argument_range(context, .{
            .close = parens[1],
            .cursor = parens[0] + 1,
            .open = parens[0],
        }) orelse return false;

        if (rust_bracket_list_in_range(context, .{ .end = range[1], .start = range[0] })) |list| {
            feed_list(
                scanner,
                context,
                .{ .close = list[1], .open = list[0], .stop_on_keyword = false },
                sink,
            );

            tracker_record_handled(tracker, list[0]);
        } else {
            advance_dynamic_positional(scanner);
        }

        return false;
    }

    return is_rust_terminal_command_method(name);
}

fn is_rust_terminal_command_method(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, name, "output")) return true;
    if (std.mem.eql(u8, name, "spawn")) return true;
    return std.mem.eql(u8, name, "status");
}

fn rust_call_parens(context: *const Context, method_index: u32) ?[2]u32 {
    assert(method_index < context.tokens.len);
    assert(context.tokens[method_index].kind == .identifier);

    var open = context.significant_after(method_index) orelse return null;

    if (context.is_path_separator(context.tokens[open])) {
        open = rust_skip_turbofish(context, open) orelse return null;
    }

    if (!context.tokens[open].is_punctuation(.paren_open)) return null;

    const close = context.pairs.partner_of(open) orelse return null;

    assert(open < close);
    assert(close < context.tokens.len);

    return .{ open, close };
}

fn rust_skip_turbofish(context: *const Context, separator: u32) ?u32 {
    assert(separator < context.tokens.len);
    assert(context.is_path_separator(context.tokens[separator]));

    const angle = context.significant_after(separator) orelse return null;
    if (!context.tokens[angle].is_punctuation(.less)) return null;

    var cursor = angle;
    var depth: u32 = 0;

    for (0..rust_turbofish_tokens_max) |_| {
        const token = context.tokens[cursor];

        if (token.is_punctuation(.less)) depth += 1;
        if (token.is_punctuation(.greater)) depth -|= 1;
        if (depth == 0) return context.significant_after(cursor);

        cursor = context.significant_after(cursor) orelse return null;
    }

    return null;
}

fn rust_bracket_list_in_range(
    context: *const Context,
    options: struct { end: u32, start: u32 },
) ?[2]u32 {
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    const trimmed_end = trim_end(context.tokens, .{ .end = options.end, .start = options.start });
    var cursor = options.start;

    if (cursor >= trimmed_end) return null;

    if (context.tokens[cursor].is_punctuation(.ampersand)) {
        cursor = stream.significant_next(
            context.tokens,
            .{ .from = cursor + 1, .until = trimmed_end },
        ) orelse return null;

        if (context.tokens[cursor].is_keyword(.mutable)) {
            cursor = stream.significant_next(
                context.tokens,
                .{ .from = cursor + 1, .until = trimmed_end },
            ) orelse return null;
        }
    }

    const open = if (context.tokens[cursor].is_punctuation(.bracket_open))
        cursor
    else
        rust_vector_macro_bracket(context, .{ .end = trimmed_end, .start = cursor }) orelse {
            return null;
        };

    const close = context.pairs.partner_of(open) orelse return null;
    if (close >= trimmed_end) return null;

    if (close + 1 != trimmed_end) {
        if (!rust_slice_iterator_suffix(context, .{ .end = trimmed_end, .start = close + 1 })) {
            return null;
        }
    }

    assert(open < close);

    return .{ open, close };
}

fn rust_vector_macro_bracket(
    context: *const Context,
    options: struct { end: u32, start: u32 },
) ?u32 {
    assert(options.start < options.end);
    assert(options.end <= context.tokens.len);

    var cursor = options.start;

    if (context.is_path_separator(context.tokens[cursor])) {
        cursor = stream.significant_next(
            context.tokens,
            .{ .from = cursor + 1, .until = options.end },
        ) orelse return null;
    }

    for (0..rust_path_segments_max) |_| {
        if (context.tokens[cursor].kind != .identifier) return null;

        const next = stream.significant_next(
            context.tokens,
            .{ .from = cursor + 1, .until = options.end },
        ) orelse return null;

        if (context.is_path_separator(context.tokens[next])) {
            cursor = stream.significant_next(
                context.tokens,
                .{ .from = next + 1, .until = options.end },
            ) orelse return null;

            continue;
        }

        if (!context.tokens[next].is_punctuation(.bang)) return null;
        if (!std.mem.eql(u8, context.text(context.tokens[cursor]), "vec")) return null;

        const open = stream.significant_next(
            context.tokens,
            .{ .from = next + 1, .until = options.end },
        ) orelse return null;

        if (!context.tokens[open].is_punctuation(.bracket_open)) return null;
        return open;
    }

    return null;
}

fn rust_slice_iterator_suffix(
    context: *const Context,
    options: struct { end: u32, start: u32 },
) bool {
    assert(options.start < options.end);
    assert(options.end <= context.tokens.len);

    const dot = stream.significant_next(
        context.tokens,
        .{ .from = options.start, .until = options.end },
    ) orelse return false;

    if (!context.tokens[dot].is_punctuation(.dot)) return false;

    const method = stream.significant_next(
        context.tokens,
        .{ .from = dot + 1, .until = options.end },
    ) orelse return false;

    if (context.tokens[method].kind != .identifier) return false;

    const word = context.text(context.tokens[method]);

    if (!std.mem.eql(u8, word, "iter")) {
        if (!std.mem.eql(u8, word, "into_iter")) return false;
    }

    const open = stream.significant_next(
        context.tokens,
        .{ .from = method + 1, .until = options.end },
    ) orelse return false;

    if (!context.tokens[open].is_punctuation(.paren_open)) return false;

    const close = context.pairs.partner_of(open) orelse return false;
    return close + 1 == options.end;
}

fn rust_assignment_target(context: *const Context, command_index: u32) ?[]const u8 {
    assert(command_index < context.tokens.len);
    assert(context.tokens[command_index].kind == .identifier);

    var head = command_index;

    for (0..rust_path_segments_max) |_| {
        const before = context.significant_before(head) orelse break;
        if (!context.is_path_separator(context.tokens[before])) break;

        head = before;

        const segment = context.significant_before(head) orelse break;
        if (context.tokens[segment].kind != .identifier) break;

        head = segment;
    }

    const assign = context.significant_before(head) orelse return null;
    if (!context.tokens[assign].is_punctuation(.assign)) return null;

    const start = zig_statement_start(context.tokens, assign);

    const first = stream.significant_next(
        context.tokens,
        .{ .from = start, .until = assign },
    ) orelse return null;

    const token = context.tokens[first];

    if (token.is_keyword(.declare)) {
        return rust_let_target(context, .{ .assign = assign, .let_index = first });
    }

    if (token.kind != .identifier) return null;

    const after = stream.significant_next(
        context.tokens,
        .{ .from = first + 1, .until = assign + 1 },
    ) orelse return null;

    if (after != assign) return null;

    const name = context.text(token);
    if (std.mem.eql(u8, name, "_")) return null;
    return name;
}

fn rust_let_target(
    context: *const Context,
    options: struct { assign: u32, let_index: u32 },
) ?[]const u8 {
    assert(options.let_index < options.assign);
    assert(options.assign < context.tokens.len);

    var name_index = stream.significant_next(
        context.tokens,
        .{ .from = options.let_index + 1, .until = options.assign },
    ) orelse return null;

    if (context.tokens[name_index].is_keyword(.mutable)) {
        name_index = stream.significant_next(
            context.tokens,
            .{ .from = name_index + 1, .until = options.assign },
        ) orelse return null;
    }

    if (context.tokens[name_index].kind != .identifier) return null;

    const after = stream.significant_next(
        context.tokens,
        .{ .from = name_index + 1, .until = options.assign + 1 },
    ) orelse return null;

    if (after != options.assign) {
        if (!context.tokens[after].is_punctuation(.colon)) return null;
    }

    const name = context.text(context.tokens[name_index]);
    if (std.mem.eql(u8, name, "_")) return null;
    return name;
}

fn handle_zig_add_system_command(
    context: *const Context,
    tracker: *ZigRunTracker,
    method_index: u32,
    sink: *Sink,
) void {
    assert(method_index < context.tokens.len);
    assert(context.tokens[method_index].kind == .identifier);

    const target = zig_assignment_target(context, method_index) orelse return;
    const parens = zig_call_parens(context, method_index) orelse return;

    const list = zig_brace_list_in_call(context, .{
        .paren_close = parens[1],
        .paren_open = parens[0],
    }) orelse return;

    var scanner = CommandScanner.init();

    feed_list(
        &scanner,
        context,
        .{ .close = list[1], .open = list[0], .stop_on_keyword = false },
        sink,
    );

    tracker_record_handled(tracker, list[0]);

    const function_node = zig_function_node(context, context.tokens[method_index].offset);

    tracker_put(tracker, function_node, target, &scanner);
}

fn handle_zig_run_method(
    context: *const Context,
    tracker: *ZigRunTracker,
    method_index: u32,
    name: []const u8,
    sink: *Sink,
) void {
    assert(method_index < context.tokens.len);
    assert(name.len > 0);

    const method = zig_run_method_of(name) orelse return;
    const receiver = zig_receiver_name(context, method_index) orelse return;
    const function_node = zig_function_node(context, context.tokens[method_index].offset);
    const scanner = tracker_find(tracker, function_node, receiver) orelse return;
    const parens = zig_call_parens(context, method_index) orelse return;

    switch (method) {
        .add_argument => {
            const range = next_argument_range(context, .{
                .close = parens[1],
                .cursor = parens[0] + 1,
                .open = parens[0],
            }) orelse return;

            advance_scanner(scanner, context, .{ .end = range[1], .start = range[0] }, sink);
        },
        .add_arguments => {
            const list = zig_brace_list_in_call(context, .{
                .paren_close = parens[1],
                .paren_open = parens[0],
            }) orelse return;

            feed_list(
                scanner,
                context,
                .{ .close = list[1], .open = list[0], .stop_on_keyword = false },
                sink,
            );

            tracker_record_handled(tracker, list[0]);
        },
        .dynamic_argument => advance_dynamic_positional(scanner),
        .prefixed_argument => {
            if (scanner.skip_next) scanner.skip_next = false;
        },
    }
}

fn zig_run_method_of(name: []const u8) ?ZigRunMethod {
    assert(name.len > 0);

    if (std.mem.eql(u8, name, "addArg")) return .add_argument;
    if (std.mem.eql(u8, name, "addArgs")) return .add_arguments;
    if (is_zig_dynamic_argument_method(name)) return .dynamic_argument;
    if (is_zig_prefixed_argument_method(name)) return .prefixed_argument;
    return null;
}

fn is_zig_dynamic_argument_method(name: []const u8) bool {
    assert(name.len > 0);

    if (std.mem.eql(u8, name, "addArtifactArg")) return true;
    if (std.mem.eql(u8, name, "addDirectoryArg")) return true;
    if (std.mem.eql(u8, name, "addFileArg")) return true;
    return std.mem.eql(u8, name, "addOutputFileArg");
}

fn is_zig_prefixed_argument_method(name: []const u8) bool {
    assert(name.len > 0);

    if (std.mem.eql(u8, name, "addPrefixedArtifactArg")) return true;
    if (std.mem.eql(u8, name, "addPrefixedDirectoryArg")) return true;
    if (std.mem.eql(u8, name, "addPrefixedFileArg")) return true;
    return std.mem.eql(u8, name, "addPrefixedOutputFileArg");
}

fn opens_argument_list(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    if (token.is_punctuation(.bracket_open)) return true;
    return token.kind == .block_start and token.length == 1;
}

fn is_python_tuple_open(context: *const Context, open: u32) bool {
    assert(open < context.tokens.len);
    assert(context.tokens[open].is_punctuation(.paren_open));

    if (context.front.language != .python) return false;
    if (is_call_open(context, open)) return false;

    const before = context.significant_before(open) orelse return true;
    if (std.mem.eql(u8, context.text(context.tokens[before]), "in")) return false;
    return true;
}

fn is_call_open(context: *const Context, open: u32) bool {
    assert(open < context.tokens.len);
    assert(context.tokens[open].is_punctuation(.paren_open));

    const before = context.significant_before(open) orelse return false;
    const token = context.tokens[before];

    return switch (token.kind) {
        .identifier, .number, .string => true,
        .punctuation => |punctuation| punctuation == .paren_close or punctuation == .bracket_close,
        else => false,
    };
}

fn variadic_call_kind(context: *const Context, open: u32) ?VariadicCallKind {
    assert(open < context.tokens.len);
    assert(context.tokens[open].is_punctuation(.paren_open));

    const before = context.significant_before(open) orelse return null;
    if (context.tokens[before].kind != .identifier) return null;

    const callee = context.text(context.tokens[before]);

    if (context.front.language == .python) {
        if (std.mem.eql(u8, callee, "create_subprocess_exec")) return .direct;
        if (std.mem.eql(u8, callee, "subprocess_exec")) return .skip_one;
        if (is_python_command_list(callee)) return .command_list;
        if (is_python_spawn_list(callee)) return .spawn_list;
        return null;
    }

    if (context.front.language == .go) {
        if (!is_go_command_receiver(context, before)) return null;
        if (std.mem.eql(u8, callee, "Command")) return .direct;
        if (std.mem.eql(u8, callee, "CommandContext")) return .skip_one;
        return null;
    }

    return null;
}

fn is_python_command_list(callee: []const u8) bool {
    assert(callee.len > 0);

    if (std.mem.eql(u8, callee, "execl")) return true;
    if (std.mem.eql(u8, callee, "execle")) return true;
    if (std.mem.eql(u8, callee, "execlp")) return true;
    if (std.mem.eql(u8, callee, "execlpe")) return true;
    return std.mem.eql(u8, callee, "execvp");
}

fn is_python_spawn_list(callee: []const u8) bool {
    assert(callee.len > 0);

    if (std.mem.eql(u8, callee, "spawnl")) return true;
    if (std.mem.eql(u8, callee, "spawnle")) return true;
    if (std.mem.eql(u8, callee, "spawnlp")) return true;
    return std.mem.eql(u8, callee, "spawnlpe");
}

fn is_go_command_receiver(context: *const Context, method_index: u32) bool {
    assert(method_index < context.tokens.len);
    assert(context.tokens[method_index].kind == .identifier);

    const dot = context.significant_before(method_index) orelse return false;
    if (!context.tokens[dot].is_punctuation(.dot)) return false;

    const receiver = context.significant_before(dot) orelse return false;
    if (context.tokens[receiver].kind != .identifier) return false;
    return std.mem.eql(u8, context.text(context.tokens[receiver]), "exec");
}

fn is_script(context: *const Context) bool {
    const language = context.front.language;

    assert(@backingInt(language) < Language.count);

    return language == .javascript or language == .typescript;
}

fn is_node_process_call(context: *const Context, open: u32) bool {
    assert(open < context.tokens.len);
    assert(context.tokens[open].is_punctuation(.paren_open));

    if (!is_script(context)) return false;

    const before = context.significant_before(open) orelse return false;
    if (context.tokens[before].kind != .identifier) return false;

    return scan.word_in(&node_process_calls, context.text(context.tokens[before]));
}

fn check_node_process_call(
    context: *const Context,
    tracker: *ZigRunTracker,
    options: struct { close: u32, open: u32 },
    sink: *Sink,
) void {
    assert(options.open < options.close);
    assert(options.close < context.tokens.len);

    const first = next_argument_range(context, .{
        .close = options.close,
        .cursor = options.open + 1,
        .open = options.open,
    }) orelse return;

    if (string_element_of(context, .{ .end = first[1], .start = first[0] }) == null) return;
    if (first[1] >= options.close) return;

    const second = next_argument_range(context, .{
        .close = options.close,
        .cursor = first[1] + 1,
        .open = options.open,
    }) orelse return;

    const array_open = second[0];
    if (!context.tokens[array_open].is_punctuation(.bracket_open)) return;

    const trimmed_end = trim_end(context.tokens, .{ .end = second[1], .start = array_open });
    const array_close = context.pairs.partner_of(array_open) orelse return;
    if (array_close + 1 != trimmed_end) return;

    assert(array_open < array_close);
    assert(array_close < options.close);

    var scanner = CommandScanner.init();

    advance_scanner(&scanner, context, .{ .end = first[1], .start = first[0] }, sink);
    feed_list(
        &scanner,
        context,
        .{ .close = array_close, .open = array_open, .stop_on_keyword = false },
        sink,
    );

    tracker_record_handled(tracker, array_open);
}

fn check_list(
    context: *const Context,
    options: struct { close: u32, open: u32 },
    sink: *Sink,
) void {
    assert(options.open < options.close);
    assert(options.close < context.tokens.len);

    if (list_has_foreign_subcommand_option(
        context,
        .{ .close = options.close, .open = options.open },
    )) return;

    var scanner = CommandScanner.init();

    feed_list(
        &scanner,
        context,
        .{ .close = options.close, .open = options.open, .stop_on_keyword = false },
        sink,
    );
}

fn list_has_foreign_subcommand_option(
    context: *const Context,
    options: struct { close: u32, open: u32 },
) bool {
    assert(options.open < options.close);
    assert(options.close < context.tokens.len);

    const first = next_argument_range(context, .{
        .close = options.close,
        .cursor = options.open + 1,
        .open = options.open,
    }) orelse return false;

    const command = string_element_of(context, .{
        .end = first[1],
        .start = first[0],
    }) orelse return false;

    if (std.mem.findScalar(u8, command.text, '/') != null) return false;

    const foreign: []const []const u8 = if (std.mem.eql(u8, command.text, "rm"))
        &git_rm_only_options
    else if (std.mem.eql(u8, command.text, "mv"))
        &git_mv_only_options
    else if (std.mem.eql(u8, command.text, "grep"))
        &git_grep_only_options
    else
        return false;

    if (first[1] >= options.close) return false;

    var cursor = first[1] + 1;

    for (0..list_elements_max) |_| {
        const range = next_argument_range(context, .{
            .close = options.close,
            .cursor = cursor,
            .open = options.open,
        }) orelse return false;

        if (string_element_of(context, .{ .end = range[1], .start = range[0] })) |element| {
            if (std.mem.eql(u8, element.text, "--")) return false;

            if (std.mem.startsWith(u8, element.text, "--")) {
                const option = if (std.mem.findScalar(u8, element.text, '=')) |equal|
                    element.text[0..equal]
                else
                    element.text;

                if (scan.word_listed(foreign, option)) return true;
            }
        }

        if (range[1] >= options.close) return false;

        cursor = range[1] + 1;
    }

    return false;
}

fn check_variadic_call(
    context: *const Context,
    options: struct { close: u32, open: u32 },
    kind: VariadicCallKind,
    sink: *Sink,
) void {
    assert(options.open < options.close);
    assert(options.close < context.tokens.len);

    const start_cursor = variadic_start_cursor(
        context,
        .{ .close = options.close, .open = options.open },
        kind,
    ) orelse return;

    assert(start_cursor > options.open);
    assert(start_cursor <= options.close);

    const is_python = context.front.language == .python;
    var scanner = CommandScanner.init();

    feed_list_from(
        &scanner,
        context,
        .{
            .close = options.close,
            .open = options.open,
            .start_cursor = start_cursor,
            .stop_on_keyword = is_python,
        },
        sink,
    );
}

fn variadic_start_cursor(
    context: *const Context,
    options: struct { close: u32, open: u32 },
    kind: VariadicCallKind,
) ?u32 {
    assert(options.open < options.close);
    assert(options.close < context.tokens.len);

    const cursor: u32 = switch (kind) {
        .direct, .command_list => options.open + 1,
        .skip_one, .spawn_list => skipped: {
            const skipped = next_argument_range(context, .{
                .close = options.close,
                .cursor = options.open + 1,
                .open = options.open,
            }) orelse return null;

            if (skipped[1] >= options.close) return null;

            break :skipped skipped[1] + 1;
        },
    };

    const resolved: u32 = switch (kind) {
        .direct, .skip_one => cursor,
        .command_list, .spawn_list => command_program_cursor(context, .{
            .close = options.close,
            .cursor = cursor,
            .open = options.open,
        }) orelse return null,
    };

    assert(resolved > options.open);
    assert(resolved <= options.close);

    return resolved;
}

fn command_program_cursor(
    context: *const Context,
    options: struct { close: u32, cursor: u32, open: u32 },
) ?u32 {
    assert(options.open < options.cursor);
    assert(options.cursor <= options.close);
    assert(options.close < context.tokens.len);

    const first = next_argument_range(context, .{
        .close = options.close,
        .cursor = options.cursor,
        .open = options.open,
    }) orelse return null;

    const resolved: u32 = resolved: {
        if (first[1] >= options.close) break :resolved options.cursor;

        const text_first = string_element_text(context, .{
            .end = first[1],
            .start = first[0],
        }) orelse break :resolved options.cursor;

        const cursor_second = first[1] + 1;

        const second = next_argument_range(context, .{
            .close = options.close,
            .cursor = cursor_second,
            .open = options.open,
        }) orelse break :resolved options.cursor;

        const text_second = string_element_text(context, .{
            .end = second[1],
            .start = second[0],
        }) orelse break :resolved options.cursor;

        if (std.mem.eql(u8, command_basename(text_first), command_basename(text_second))) {
            break :resolved cursor_second;
        }

        break :resolved options.cursor;
    };

    assert(resolved >= options.cursor);
    assert(resolved <= options.close);

    return resolved;
}

fn feed_list(
    scanner: *CommandScanner,
    context: *const Context,
    options: struct { close: u32, open: u32, stop_on_keyword: bool },
    sink: *Sink,
) void {
    assert(options.open < options.close);
    assert(options.close < context.tokens.len);

    feed_list_from(
        scanner,
        context,
        .{
            .close = options.close,
            .open = options.open,
            .start_cursor = options.open + 1,
            .stop_on_keyword = options.stop_on_keyword,
        },
        sink,
    );
}

fn feed_list_from(
    scanner: *CommandScanner,
    context: *const Context,
    options: struct { close: u32, open: u32, start_cursor: u32, stop_on_keyword: bool },
    sink: *Sink,
) void {
    assert(options.open < options.start_cursor);
    assert(options.start_cursor <= options.close);
    assert(options.close < context.tokens.len);

    var cursor = options.start_cursor;

    for (0..list_elements_max) |_| {
        if (scanner.state == .done) break;

        const range = next_argument_range(context, .{
            .close = options.close,
            .cursor = cursor,
            .open = options.open,
        }) orelse break;

        if (options.stop_on_keyword) {
            if (is_python_keyword_argument(context, .{ .end = range[1], .start = range[0] })) {
                break;
            }
        }

        advance_scanner(scanner, context, .{ .end = range[1], .start = range[0] }, sink);

        if (range[1] >= options.close) break;

        cursor = range[1] + 1;
    }
}

fn next_argument_range(
    context: *const Context,
    options: struct { close: u32, cursor: u32, open: u32 },
) ?[2]u32 {
    assert(options.open < options.cursor);
    assert(options.cursor <= options.close);
    assert(options.close < context.tokens.len);

    const start = stream.significant_next(
        context.tokens,
        .{ .from = options.cursor, .until = options.close },
    ) orelse return null;

    const end = context.pairs.argument_end(start, .{
        .first = options.open,
        .last = options.close,
    });

    assert(start <= end);
    assert(end <= options.close);

    return .{ start, end };
}

fn is_python_keyword_argument(
    context: *const Context,
    options: struct { end: u32, start: u32 },
) bool {
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    if (options.start >= options.end) return false;
    if (context.tokens[options.start].kind != .identifier) return false;

    const next = stream.significant_next(
        context.tokens,
        .{ .from = options.start + 1, .until = options.end },
    ) orelse return false;

    return context.tokens[next].is_punctuation(.assign);
}

fn zig_function_node(context: *const Context, offset: u32) ?u32 {
    assert(offset <= context.source.len);

    const function = context.function_at(offset) orelse return null;
    const index = function.index();

    assert(index < context.front.node_count());

    return index;
}

fn zig_assignment_target(context: *const Context, method_index: u32) ?[]const u8 {
    assert(method_index < context.tokens.len);
    assert(context.tokens[method_index].kind == .identifier);

    const dot = context.significant_before(method_index) orelse return null;
    if (!context.tokens[dot].is_punctuation(.dot)) return null;

    const assign = zig_assign_before(context.tokens, dot) orelse return null;
    const start = zig_statement_start(context.tokens, assign);

    const first = stream.significant_next(
        context.tokens,
        .{ .from = start, .until = assign },
    ) orelse return null;

    const token = context.tokens[first];

    if (is_zig_binding_keyword(token)) {
        const name_index = stream.significant_next(
            context.tokens,
            .{ .from = first + 1, .until = assign },
        ) orelse return null;

        if (context.tokens[name_index].kind != .identifier) return null;

        const name = context.text(context.tokens[name_index]);
        if (std.mem.eql(u8, name, "_")) return null;
        return name;
    }

    if (token.kind != .identifier) return null;

    const after = stream.significant_next(
        context.tokens,
        .{ .from = first + 1, .until = assign + 1 },
    ) orelse return null;

    if (after != assign) return null;

    const name = context.text(token);
    if (std.mem.eql(u8, name, "_")) return null;
    return name;
}

fn is_zig_binding_keyword(token: Token) bool {
    assert(token.length <= std.math.maxInt(u32) - token.offset);

    if (token.is_keyword(.constant)) return true;
    return token.is_keyword(.mutable);
}

fn zig_assign_before(tokens: []const Token, start: u32) ?u32 {
    assert(start < tokens.len);

    var cursor = start;
    var depth: u32 = 0;

    for (0..zig_lookbehind_max) |_| {
        if (cursor == 0) return null;

        cursor -= 1;

        const token = tokens[cursor];
        if (!Token.is_significant(token.kind)) continue;

        if (token.kind == .block_end) {
            if (depth == 0) return null;

            depth += 1;

            continue;
        }

        if (token.closes_a_group()) {
            depth += 1;

            continue;
        }

        if (token.opens_a_group_or_block()) {
            if (depth == 0) return null;

            depth -= 1;

            continue;
        }

        if (depth > 0) continue;
        if (token.is_punctuation(.semicolon)) return null;

        if (token.is_punctuation(.assign)) {
            assert(cursor < start);

            return cursor;
        }
    }

    return null;
}

fn zig_statement_start(tokens: []const Token, before: u32) u32 {
    assert(before <= tokens.len);

    var cursor = before;
    var depth: u32 = 0;

    for (0..zig_lookbehind_max) |_| {
        if (cursor == 0) break;

        const previous = cursor - 1;
        const token = tokens[previous];

        if (!Token.is_significant(token.kind)) {
            cursor = previous;

            continue;
        }

        if (token.kind == .block_end) {
            if (depth == 0) break;

            depth += 1;
            cursor = previous;

            continue;
        }

        if (token.closes_a_group()) {
            depth += 1;
            cursor = previous;

            continue;
        }

        if (token.opens_a_group_or_block()) {
            if (depth == 0) break;

            depth -= 1;
            cursor = previous;

            continue;
        }

        if (depth == 0) {
            if (token.is_punctuation(.semicolon)) break;
        }

        cursor = previous;
    }

    assert(cursor <= before);

    return cursor;
}

fn zig_receiver_name(context: *const Context, method_index: u32) ?[]const u8 {
    assert(method_index < context.tokens.len);
    assert(context.tokens[method_index].kind == .identifier);

    const dot = context.significant_before(method_index) orelse return null;
    if (!context.tokens[dot].is_punctuation(.dot)) return null;

    const receiver = context.significant_before(dot) orelse return null;
    if (context.tokens[receiver].kind != .identifier) return null;

    if (context.significant_before(receiver)) |before| {
        if (context.tokens[before].is_punctuation(.dot)) return null;
    }

    const name = context.text(context.tokens[receiver]);

    assert(name.len > 0);

    return name;
}

fn zig_call_parens(context: *const Context, method_index: u32) ?[2]u32 {
    assert(method_index < context.tokens.len);
    assert(context.tokens[method_index].kind == .identifier);

    const open = context.significant_after(method_index) orelse return null;
    if (!context.tokens[open].is_punctuation(.paren_open)) return null;

    const close = context.pairs.partner_of(open) orelse return null;

    assert(open < close);
    assert(close < context.tokens.len);

    return .{ open, close };
}

fn zig_brace_list_in_call(
    context: *const Context,
    options: struct { paren_close: u32, paren_open: u32 },
) ?[2]u32 {
    assert(options.paren_open < options.paren_close);
    assert(options.paren_close < context.tokens.len);

    const target_depth = context.pairs.depth_of(options.paren_open) + 1;

    for (options.paren_open + 1..options.paren_close) |position| {
        const index: u32 = @intCast(position);
        if (context.pairs.depth_of(index) != target_depth) continue;

        const token = context.tokens[index];
        if (token.is_punctuation(.comma)) return null;
        if (token.kind != .block_start) continue;
        if (token.length != 1) continue;

        const brace_close = context.pairs.partner_of(index) orelse return null;
        if (brace_close >= options.paren_close) return null;

        assert(index < brace_close);

        return .{ index, brace_close };
    }

    return null;
}

fn tracker_record_handled(tracker: *ZigRunTracker, open: u32) void {
    assert(tracker.handled_count <= handled_opens_max);
    assert(open > 0);

    if (tracker.handled_count == handled_opens_max) return;

    tracker.handled_opens[tracker.handled_count] = open;
    tracker.handled_count += 1;

    assert(tracker.handled_count <= handled_opens_max);
}

fn tracker_is_handled(tracker: *const ZigRunTracker, open: u32) bool {
    assert(tracker.handled_count <= handled_opens_max);

    for (tracker.handled_opens[0..tracker.handled_count]) |recorded| {
        if (recorded == open) return true;
    }

    return false;
}

fn tracker_find(
    tracker: *ZigRunTracker,
    function_node: ?u32,
    name: []const u8,
) ?*CommandScanner {
    assert(tracker.run_count <= tracked_runs_max);
    assert(name.len > 0);

    for (tracker.runs[0..tracker.run_count]) |*entry| {
        if (entry.function_node != function_node) continue;
        if (std.mem.eql(u8, entry.name, name)) return &entry.scanner;
    }

    return null;
}

fn tracker_put(
    tracker: *ZigRunTracker,
    function_node: ?u32,
    name: []const u8,
    scanner: *const CommandScanner,
) void {
    assert(tracker.run_count <= tracked_runs_max);
    assert(name.len > 0);
    if (function_node) |held| assert(held < std.math.maxInt(u32));

    if (tracker_find(tracker, function_node, name)) |existing| {
        existing.* = scanner.*;

        return;
    }

    if (tracker.run_count == tracked_runs_max) return;

    tracker.runs[tracker.run_count] = .{
        .function_node = function_node,
        .name = name,
        .scanner = scanner.*,
    };
    tracker.run_count += 1;

    assert(tracker.run_count <= tracked_runs_max);
}

fn advance_scanner(
    scanner: *CommandScanner,
    context: *const Context,
    options: struct { end: u32, start: u32 },
    sink: *Sink,
) void {
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    if (scanner.state == .done) return;

    if (scanner.skip_next) {
        scanner.skip_next = false;

        return;
    }

    const element = string_element_of(context, .{
        .end = options.end,
        .start = options.start,
    }) orelse {
        advance_dynamic(scanner, context, .{ .end = options.end, .start = options.start });

        return;
    };

    switch (scanner.state) {
        .await_command => start_command(scanner, element.text),
        .wrapper => |wrapper_index| advance_wrapper(scanner, wrapper_index, element.text),
        .subcommand_pending => |command| advance_subcommand(scanner, &.{
            .command = command,
            .value = element.text,
        }),
        .command => |held| {
            advance_command(scanner, &held, element.span, element.text, sink);
        },
        .done => unreachable,
    }
}

fn advance_dynamic(
    scanner: *CommandScanner,
    context: *const Context,
    options: struct { end: u32, start: u32 },
) void {
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    switch (scanner.state) {
        .await_command => scanner.state = .done,
        .wrapper => |wrapper_index| {
            assert(wrapper_index < wrapper_table.len);

            if (looks_like_dynamic_option(context, .{
                .end = options.end,
                .start = options.start,
            })) return;

            if (wrapper_table[wrapper_index].allows_environment) {
                if (looks_like_dynamic_environment(context, .{
                    .end = options.end,
                    .start = options.start,
                })) return;
            }

            scanner.state = .done;
        },
        .subcommand_pending => {
            if (!looks_like_dynamic_option(context, .{
                .end = options.end,
                .start = options.start,
            })) scanner.state = .done;
        },
        .command => |held| {
            if (!looks_like_dynamic_option(context, .{
                .end = options.end,
                .start = options.start,
            })) {
                apply_positional_action(scanner, held.positional);
            }
        },
        .done => {},
    }
}

fn advance_dynamic_positional(scanner: *CommandScanner) void {
    assert(scanner.state == .await_command or
        scanner.state == .wrapper or
        scanner.state == .subcommand_pending or
        scanner.state == .command or
        scanner.state == .done);

    if (scanner.skip_next) {
        scanner.skip_next = false;

        return;
    }

    switch (scanner.state) {
        .await_command, .wrapper, .subcommand_pending => scanner.state = .done,
        .command => |held| apply_positional_action(scanner, held.positional),
        .done => {},
    }
}

fn apply_positional_action(scanner: *CommandScanner, action: PositionalAction) void {
    assert(scanner.state == .command);
    assert(!scanner.skip_next);

    switch (action) {
        .continue_scanning => {},
        .inner_command => scanner.state = .await_command,
        .stop => scanner.state = .done,
    }
}

fn start_command(scanner: *CommandScanner, value: []const u8) void {
    assert(scanner.state == .await_command or scanner.state == .wrapper);
    assert(value.len <= std.math.maxInt(u32));

    const basename = command_basename(value);

    if (basename.len == 0) {
        scanner.state = .done;

        return;
    }

    if (lookup_wrapper(basename)) |wrapper_index| {
        scanner.state = .{ .wrapper = wrapper_index };

        return;
    }

    if (!known_command(basename)) {
        scanner.state = .done;

        return;
    }

    if (command_has_subcommands(basename)) {
        scanner.state = .{ .subcommand_pending = basename };

        return;
    }

    scanner.state = .{
        .command = .{
            .name = basename,
            .positional = .continue_scanning,
            .subcommand = null,
        },
    };
}

fn advance_wrapper(scanner: *CommandScanner, wrapper_index: u32, value: []const u8) void {
    assert(wrapper_index < wrapper_table.len);
    assert(scanner.state == .wrapper);
    assert(value.len <= std.math.maxInt(u32));

    const specification = &wrapper_table[wrapper_index];

    if (std.mem.eql(u8, value, "--")) {
        scanner.state = .await_command;

        return;
    }

    if (std.mem.eql(u8, specification.command, "env")) {
        if (std.mem.eql(u8, value, "-")) return;
    }

    if (std.mem.startsWith(u8, value, "--")) {
        if (wrapper_long_takes_value(specification, value)) scanner.skip_next = true;

        return;
    }

    if (is_short_flag_token(value)) {
        if (short_group_takes_next(&.{
            .short_values = specification.short_values,
            .value = value,
        })) scanner.skip_next = true;

        return;
    }

    if (specification.allows_environment) {
        if (is_environment_assignment(value)) return;
    }

    start_command(scanner, value);
}

fn advance_subcommand(
    scanner: *CommandScanner,
    options: *const struct { command: []const u8, value: []const u8 },
) void {
    assert(options.command.len > 0);
    assert(scanner.state == .subcommand_pending);
    assert(options.value.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, options.value, "--")) {
        scanner.state = .done;

        return;
    }

    if (std.mem.startsWith(u8, options.value, "--")) {
        if (long_option_takes_value(&.{
            .command = options.command,
            .option = options.value,
            .subcommand = null,
        })) scanner.skip_next = true;

        return;
    }

    if (is_short_flag_token(options.value)) {
        const short_values = global_short_values(options.command);

        if (short_group_takes_next(&.{
            .short_values = short_values,
            .value = options.value,
        })) scanner.skip_next = true;

        return;
    }

    if (!known_subcommand(&.{ .command = options.command, .subcommand = options.value })) {
        scanner.state = .done;

        return;
    }

    scanner.state = .{
        .command = .{
            .name = options.command,
            .positional = positional_action_of(&.{
                .command = options.command,
                .subcommand = options.value,
            }),
            .subcommand = options.value,
        },
    };
}

fn advance_command(
    scanner: *CommandScanner,
    held: *const CommandContext,
    span: Span,
    value: []const u8,
    sink: *Sink,
) void {
    assert(held.name.len > 0);
    assert(scanner.state == .command);
    assert(span.length <= std.math.maxInt(u32) - span.offset);
    assert(value.len <= std.math.maxInt(u32));

    if (std.mem.eql(u8, value, "--")) {
        scanner.state = .done;

        return;
    }

    if (std.mem.startsWith(u8, value, "--")) {
        if (long_option_takes_value(&.{
            .command = held.name,
            .option = value,
            .subcommand = held.subcommand,
        })) scanner.skip_next = true;

        return;
    }

    if (is_short_flag_token(value)) {
        var result: ShortGroupResult = undefined;

        inspect_short_group(&result, &.{
            .command = held.name,
            .subcommand = held.subcommand,
            .value = value,
        });

        if (result.valid) {
            if (result.takes_next_value) scanner.skip_next = true;
            if (result.match_count > 0) report_short_group(&result, span, value, sink);
        }

        return;
    }

    apply_positional_action(scanner, held.positional);
}

fn is_short_flag_token(value: []const u8) bool {
    assert(value.len <= std.math.maxInt(u32));

    if (value.len < 2) return false;
    if (value[0] != '-') return false;
    return value[1] != '-';
}

fn inspect_short_group(
    out: *ShortGroupResult,
    options: *const struct { command: []const u8, subcommand: ?[]const u8, value: []const u8 },
) void {
    assert(options.command.len > 0);
    assert(options.value.len >= 2);
    assert(options.value[0] == '-');
    assert(options.value[1] != '-');

    out.joined_length = 0;
    out.match_count = 0;
    out.short_first = .{ '-', 0 };
    out.takes_next_value = false;
    out.valid = false;

    const letters = options.value[1..];
    const limit = @min(letters.len, short_group_length_max);

    for (letters[0..limit], 0..) |letter, index| {
        if (!std.ascii.isAlphabetic(letter)) return;

        if (lookup_short_entry(options.command, options.subcommand, letter)) |entry| {
            if (out.match_count == 0) out.short_first = .{ '-', letter };

            append_long_flag(out, entry.long);
            out.match_count += 1;

            if (entry.takes_optional_value) {
                out.valid = true;

                return;
            }
        }

        if (short_option_takes_value(options.command, options.subcommand, letter)) {
            out.takes_next_value = index + 1 == letters.len;
            out.valid = true;

            return;
        }
    }

    if (letters.len > short_group_length_max) return;

    out.valid = true;
}

fn append_long_flag(result: *ShortGroupResult, long: []const u8) void {
    assert(long.len > 0);
    assert(result.joined_length <= joined_long_bytes_max);

    const separator: u32 = if (result.joined_length > 0) 1 else 0;
    const needed = separator + @as(u32, @intCast(long.len));
    if (needed > joined_long_bytes_max - result.joined_length) return;

    if (separator == 1) {
        result.joined_buffer[result.joined_length] = ' ';
        result.joined_length += 1;
    }

    const start = result.joined_length;
    @memcpy(result.joined_buffer[start .. start + long.len], long);
    result.joined_length += @intCast(long.len);

    assert(result.joined_length <= joined_long_bytes_max);
}

fn report_short_group(
    result: *const ShortGroupResult,
    span: Span,
    value: []const u8,
    sink: *Sink,
) void {
    assert(result.valid);
    assert(result.match_count > 0);
    assert(result.joined_length > 0);
    assert(span.length <= std.math.maxInt(u32) - span.offset);
    assert(value.len >= 2);

    const longs = result.joined_buffer[0..result.joined_length];

    if (result.match_count == 1) {
        if (value.len == 2) {
            sink.report_formatted(
                span,
                "short flag '{s}' has long form '{s}'; use the long flag in scripts",
                .{ value, longs },
            );
        } else {
            sink.report_formatted(
                span,
                "short flag '{s}' in '{s}' has long form '{s}'; use the long flag in scripts",
                .{ &result.short_first, value, longs },
            );
        }

        return;
    }

    sink.report_formatted(
        span,
        "short flags '{s}' have long forms '{s}'; use long flags in scripts",
        .{ value, longs },
    );
}

fn short_group_takes_next(
    options: *const struct { short_values: []const u8, value: []const u8 },
) bool {
    assert(options.value.len >= 2);
    assert(options.value[0] == '-');

    const letters = options.value[1..];
    const limit = @min(letters.len, short_group_length_max);

    for (letters[0..limit], 0..) |letter, index| {
        if (!std.ascii.isAlphabetic(letter)) return false;

        if (std.mem.findScalar(u8, options.short_values, letter) != null) {
            return index + 1 == letters.len;
        }
    }

    return false;
}

fn wrapper_long_takes_value(specification: *const WrapperSpec, option: []const u8) bool {
    assert(specification.command.len > 0);
    assert(std.mem.startsWith(u8, option, "--"));

    if (std.mem.findScalar(u8, option, '=') != null) return false;

    for (specification.long_values) |listed| {
        if (std.mem.eql(u8, listed, option)) return true;
    }

    return false;
}

fn long_option_takes_value(options: *const struct {
    command: []const u8,
    option: []const u8,
    subcommand: ?[]const u8,
}) bool {
    assert(options.command.len > 0);
    assert(std.mem.startsWith(u8, options.option, "--"));

    if (std.mem.findScalar(u8, options.option, '=') != null) return false;

    for (flag_table) |entry| {
        if (!entry.takes_value) continue;

        if (!entry_matches(&.{
            .command = options.command,
            .entry_command = entry.command,
            .entry_subcommand = entry.subcommand,
            .subcommand = options.subcommand,
        })) continue;

        if (std.mem.eql(u8, entry.long, options.option)) return true;
    }

    for (value_option_table) |entry| {
        if (!entry_matches(&.{
            .command = options.command,
            .entry_command = entry.command,
            .entry_subcommand = entry.subcommand,
            .subcommand = options.subcommand,
        })) continue;

        for (entry.long_values) |listed| {
            if (std.mem.eql(u8, listed, options.option)) return true;
        }
    }

    return false;
}

fn short_option_takes_value(
    command: []const u8,
    subcommand: ?[]const u8,
    letter: u8,
) bool {
    assert(command.len > 0);
    if (subcommand) |held| assert(held.len > 0);
    assert(std.ascii.isAlphabetic(letter));

    for (flag_table) |entry| {
        if (!entry.takes_value) continue;

        if (!entry_matches(&.{
            .command = command,
            .entry_command = entry.command,
            .entry_subcommand = entry.subcommand,
            .subcommand = subcommand,
        })) continue;

        if (entry.short[1] == letter) return true;
    }

    for (value_option_table) |entry| {
        if (!entry_matches(&.{
            .command = command,
            .entry_command = entry.command,
            .entry_subcommand = entry.subcommand,
            .subcommand = subcommand,
        })) continue;

        if (std.mem.findScalar(u8, entry.short_values, letter) != null) return true;
    }

    return false;
}

fn global_short_values(command: []const u8) []const u8 {
    assert(command.len > 0);

    for (value_option_table) |entry| {
        if (entry.subcommand != null) continue;
        if (std.mem.eql(u8, entry.command, command)) return entry.short_values;
    }

    return "";
}

fn lookup_short_entry(
    command: []const u8,
    subcommand: ?[]const u8,
    letter: u8,
) ?FlagEntry {
    assert(command.len > 0);
    if (subcommand) |held| assert(held.len > 0);
    assert(std.ascii.isAlphabetic(letter));

    for (flag_table) |entry| {
        if (!entry_matches(&.{
            .command = command,
            .entry_command = entry.command,
            .entry_subcommand = entry.subcommand,
            .subcommand = subcommand,
        })) continue;

        if (entry.short[1] == letter) return entry;
    }

    return null;
}

fn lookup_wrapper(command: []const u8) ?u32 {
    assert(command.len > 0);

    for (wrapper_table, 0..) |specification, index| {
        if (std.mem.eql(u8, specification.command, command)) {
            assert(index < wrapper_table.len);

            return @intCast(index);
        }
    }

    return null;
}

fn known_command(command: []const u8) bool {
    assert(command.len > 0);

    for (flag_table) |entry| {
        if (std.mem.eql(u8, entry.command, command)) return true;
    }

    return false;
}

fn command_has_subcommands(command: []const u8) bool {
    assert(command.len > 0);

    for (flag_table) |entry| {
        if (std.mem.eql(u8, entry.command, command)) return entry.subcommand != null;
    }

    return false;
}

fn known_subcommand(options: *const struct { command: []const u8, subcommand: []const u8 }) bool {
    assert(options.command.len > 0);
    assert(options.subcommand.len <= std.math.maxInt(u32));

    for (flag_table) |entry| {
        if (entry_matches(&.{
            .command = options.command,
            .entry_command = entry.command,
            .entry_subcommand = entry.subcommand,
            .subcommand = options.subcommand,
        })) return true;
    }

    return false;
}

fn positional_action_of(
    options: *const struct { command: []const u8, subcommand: []const u8 },
) PositionalAction {
    assert(options.command.len > 0);
    assert(options.subcommand.len > 0);

    if (!std.mem.eql(u8, options.command, "docker")) return .continue_scanning;
    if (std.mem.eql(u8, options.subcommand, "compose")) return .stop;
    if (std.mem.eql(u8, options.subcommand, "exec")) return .inner_command;
    if (std.mem.eql(u8, options.subcommand, "run")) return .inner_command;
    return .continue_scanning;
}

fn entry_matches(options: *const struct {
    command: []const u8,
    entry_command: []const u8,
    entry_subcommand: ?[]const u8,
    subcommand: ?[]const u8,
}) bool {
    assert(options.entry_command.len > 0);
    assert(options.command.len > 0);

    if (!std.mem.eql(u8, options.entry_command, options.command)) return false;

    const required = options.entry_subcommand orelse return options.subcommand == null;
    const held = options.subcommand orelse return false;
    return std.mem.eql(u8, required, held);
}

fn string_element_text(
    context: *const Context,
    options: struct { end: u32, start: u32 },
) ?[]const u8 {
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    const element = string_element_of(
        context,
        .{ .end = options.end, .start = options.start },
    ) orelse return null;
    return element.text;
}

fn string_element_of(
    context: *const Context,
    options: struct { end: u32, start: u32 },
) ?StringElement {
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    const trimmed_end = trim_end(context.tokens, .{ .end = options.end, .start = options.start });

    if (options.start + 1 == trimmed_end) {
        const token = context.tokens[options.start];
        if (token.kind != .string) return null;

        const raw = context.text(token);
        if (raw.len < 2) return null;

        const quote = raw[0];

        switch (quote) {
            '"', '\'', '`' => {},
            else => return null,
        }

        if (raw[raw.len - 1] != quote) return null;

        return .{ .span = token.span(), .text = raw[1 .. raw.len - 1] };
    }

    if (!is_script(context)) return null;
    return script_template_element(context, .{ .end = trimmed_end, .start = options.start });
}

fn script_template_element(
    context: *const Context,
    options: struct { end: u32, start: u32 },
) ?StringElement {
    assert(is_script(context));
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    const count = options.end - options.start;

    if (count != 2) {
        if (count != 3) return null;
    }

    const open = context.tokens[options.start];
    const close = context.tokens[options.end - 1];
    if (open.kind != .string) return null;
    if (close.kind != .string) return null;
    if (!std.mem.eql(u8, context.text(open), "`")) return null;
    if (!std.mem.eql(u8, context.text(close), "`")) return null;

    assert(close.end() >= open.offset);

    const span: Span = .{ .length = close.end() - open.offset, .offset = open.offset };
    if (count == 2) return .{ .span = span, .text = "" };

    const body = context.tokens[options.start + 1];
    if (body.kind != .string) return null;

    const text = context.text(body);
    if (std.mem.eql(u8, text, "${")) return null;
    return .{ .span = span, .text = text };
}

fn looks_like_dynamic_option(
    context: *const Context,
    options: struct { end: u32, start: u32 },
) bool {
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    if (options.start >= options.end) return false;

    const token = context.tokens[options.start];
    if (token.is_punctuation(.star)) return true;
    if (std.mem.eql(u8, context.text(token), "...")) return true;
    if (token.kind != .string) return false;

    const prefix = dynamic_string_prefix(context, .{
        .end = options.end,
        .start = options.start,
    }) orelse return false;

    return std.mem.startsWith(u8, prefix, "-");
}

fn looks_like_dynamic_environment(
    context: *const Context,
    options: struct { end: u32, start: u32 },
) bool {
    assert(options.start <= options.end);
    assert(options.end <= context.tokens.len);

    if (options.start >= options.end) return false;

    const token = context.tokens[options.start];
    if (token.kind != .string) return false;

    const prefix = dynamic_string_prefix(context, .{
        .end = options.end,
        .start = options.start,
    }) orelse return false;

    return is_environment_assignment(prefix);
}

fn dynamic_string_prefix(
    context: *const Context,
    options: struct { end: u32, start: u32 },
) ?[]const u8 {
    assert(options.start < options.end);
    assert(options.end <= context.tokens.len);

    const raw = context.text(context.tokens[options.start]);

    if (string_literal_prefix(raw)) |prefix| {
        assert(prefix.len > 0);

        return prefix;
    }

    if (options.start + 1 >= options.end) return null;
    if (context.tokens[options.start + 1].kind != .string) return null;

    const next = context.text(context.tokens[options.start + 1]);
    if (next.len == 0) return null;
    return next;
}

fn string_literal_prefix(raw: []const u8) ?[]const u8 {
    assert(raw.len <= std.math.maxInt(u32));

    if (raw.len < 2) return null;

    const limit = @min(raw.len, 3);

    for (raw[0..limit], 0..) |byte, index| {
        switch (byte) {
            '"', '\'', '`' => {
                if (index + 1 >= raw.len) return null;

                return raw[index + 1 ..];
            },
            else => if (!std.ascii.isAlphabetic(byte)) return null,
        }
    }

    return null;
}

fn is_environment_assignment(value: []const u8) bool {
    assert(value.len <= std.math.maxInt(u32));

    const equal_position = std.mem.findScalar(u8, value, '=') orelse return false;
    if (equal_position == 0) return false;

    const key = value[0..equal_position];
    if (!is_environment_key_start(key[0])) return false;

    for (key[1..]) |byte| {
        if (!is_environment_key_byte(byte)) return false;
    }

    return true;
}

fn is_environment_key_start(byte: u8) bool {
    if (byte == '_') return true;
    return std.ascii.isAlphabetic(byte);
}

fn is_environment_key_byte(byte: u8) bool {
    if (byte == '_') return true;
    return std.ascii.isAlphanumeric(byte);
}

fn trim_end(tokens: []const Token, options: struct { end: u32, start: u32 }) u32 {
    assert(options.start <= options.end);
    assert(options.end <= tokens.len);

    var cursor = options.end;

    for (0..options.end - options.start) |_| {
        if (Token.is_significant(tokens[cursor - 1].kind)) break;

        cursor -= 1;
    }

    assert(cursor >= options.start);
    assert(cursor <= options.end);

    return cursor;
}

fn command_basename(command: []const u8) []const u8 {
    assert(command.len <= std.math.maxInt(u32));

    const slash = std.mem.findScalarLast(u8, command, '/') orelse return command;
    const base = command[slash + 1 ..];

    assert(base.len < command.len);

    return base;
}

fn expect_count(language: Language, source: []const u8, expected: u32) !void {
    assert(languages.linted_set.contains(language));
    assert(source.len > 0);
    assert(expected <= testing.limits.diagnostic_count_max);

    var findings = try testing.analyze(@This(), language, source);
    defer findings.deinit();

    if (findings.count() != expected) findings.print();

    try std.testing.expectEqual(expected, findings.count());
}

test "a python subprocess list with short flags is reported" {
    const firing = "import subprocess\n\n\ndef f():\n" ++
        "    subprocess.run([\"docker\", \"ps\", \"-q\", \"-f\", \"name=x\"])\n";

    const clean = "import subprocess\n\n\ndef f():\n" ++
        "    subprocess.run([\"docker\", \"ps\", \"--quiet\", \"--filter\", \"name=x\"])\n" ++
        "    subprocess.run([\"python\", \"-c\", \"print(1)\"])\n" ++
        "    subprocess.run([\"ssh\", \"-o\", \"BatchMode=yes\", \"host\"])\n";

    try testing.expect_anchors(@This(), .python, firing, &.{ .{ 5, 37 }, .{ 5, 43 } });
    try testing.expect_quiet(@This(), .python, clean);
}

test "a zig argv literal with short flags is reported" {
    const firing = "fn f(source: []const u8, target: []const u8) void {\n" ++
        "    const argv = &.{ \"cp\", \"-r\", source, target };\n    _ = argv;\n}\n";

    const clean = "fn f(source: []const u8, target: []const u8) void {\n" ++
        "    const argv = &.{ \"cp\", \"--recursive\", source, target };\n    _ = argv;\n}\n";

    const after_separator = "fn f() void {\n" ++
        "    const argv = &.{ \"git\", \"commit\", \"--\", \"-m\" };\n    _ = argv;\n}\n";

    try testing.expect_anchors(@This(), .zig, firing, &.{.{ 2, 28 }});
    try testing.expect_quiet(@This(), .zig, clean);
    try testing.expect_quiet(@This(), .zig, after_separator);
}

test "docker run and exec stop outer option scanning at the image or container" {
    const quiet_cases = "import subprocess\n\n\ndef f(container, image, mount):\n" ++
        "    subprocess.run([\"docker\", \"exec\", \"db\", \"psql\", \"-t\"])\n" ++
        "    subprocess.run([\"docker\", \"run\", \"postgres\", \"psql\", \"-p\", \"5432\"])\n" ++
        "    subprocess.run([\"docker\", \"run\", \"alpine\", \"grep\", \"-d\", \"skip\", " ++
        "\"pat\"])\n" ++
        "    subprocess.run([\"docker\", \"run\", \"alpine\", \"sh\", \"-v\"])\n" ++
        "    subprocess.run([\"docker\", \"exec\", container, \"psql\", \"-t\"])\n" ++
        "    subprocess.run([\"docker\", \"run\", \"--rm\", image, \"sh\", \"-v\"])\n" ++
        "    subprocess.run(\n" ++
        "        [\"docker\", \"exec\", \"--user\", \"root\", \"db\", \"psql\", \"-t\"]\n" ++
        "    )\n" ++
        "    subprocess.run(\n" ++
        "        [\"docker\", \"exec\", \"db\", \"env\", \"PG=1\", \"psql\", \"-t\"]\n" ++
        "    )\n" ++
        "    subprocess.run(\n" ++
        "        [\"docker\", \"run\", \"--volume\", mount, \"alpine\", \"sh\", \"-v\"]\n" ++
        "    )\n";

    try testing.expect_quiet(@This(), .python, quiet_cases);

    const inner_grep = "def f():\n" ++
        "    a = [\"docker\", \"run\", \"alpine\", \"grep\", \"-i\", \"pat\", \"file\"]\n" ++
        "    b = [\"docker\", \"run\", \"alpine\", \"grep\", \"-e\", \"pat\"]\n" ++
        "    return (a, b)\n";

    try testing.expect_findings(@This(), .python, inner_grep, &.{
        "short flag '-i' has long form '--ignore-case'; use the long flag in scripts",
        "short flag '-e' has long form '--regexp'; use the long flag in scripts",
    });

    const outer_and_inner = "def f():\n" ++
        "    return [\"docker\", \"exec\", \"-u\", \"root\", \"-t\", \"db\", \"psql\", \"-t\"]\n";

    try testing.expect_anchors(@This(), .python, outer_and_inner, &.{ .{ 2, 31 }, .{ 2, 45 } });

    const outer_and_rm = "def f(name):\n" ++
        "    a = [\"docker\", \"run\", \"-it\", \"alpine\", \"rm\", \"-rf\", \"/tmp/x\"]\n" ++
        "    b = [\"docker\", \"run\", f\"--name={name}\", \"-d\", \"alpine\", \"sh\", \"-v\"]\n" ++
        "    return (a, b)\n";

    try testing.expect_findings(@This(), .python, outer_and_rm, &.{
        "short flags '-it' have long forms '--interactive --tty'; use long flags in scripts",
        "short flags '-rf' have long forms '--recursive --force'; use long flags in scripts",
        "short flag '-d' has long form '--detach'; use the long flag in scripts",
    });
}

test "option values are skipped and invalid git push -t is removed" {
    const quiet_cases = "def f():\n" ++
        "    a = [\"grep\", \"-d\", \"-v\", \"file\"]\n" ++
        "    d = [\"grep\", \"--regexp\", \"-v\", \"file\"]\n" ++
        "    e = [\"git\", \"commit\", \"--message\", \"-q\"]\n" ++
        "    g = [\"git\", \"commit\", \"-F\", \"-q\"]\n" ++
        "    h = [\"docker\", \"run\", \"--env\", \"-d\", \"alpine\"]\n" ++
        "    i = [\"docker\", \"run\", \"--name\", \"-d\", \"alpine\"]\n" ++
        "    j = [\"git\", \"push\", \"-t\"]\n" ++
        "    return (a, d, e, g, h, i, j)\n";

    try testing.expect_quiet(@This(), .python, quiet_cases);

    const grep_values = "def f():\n" ++
        "    a = [\"grep\", \"-e\", \"-v\", \"file\"]\n" ++
        "    b = [\"grep\", \"-f\", \"-v\", \"file\"]\n" ++
        "    c = [\"grep\", \"-m\", \"-v\", \"file\"]\n" ++
        "    return (a, b, c)\n";

    try testing.expect_findings(@This(), .python, grep_values, &.{
        "short flag '-e' has long form '--regexp'; use the long flag in scripts",
        "short flag '-f' has long form '--file'; use the long flag in scripts",
        "short flag '-m' has long form '--max-count'; use the long flag in scripts",
    });

    const commit_message = "def f():\n    return [\"git\", \"commit\", \"-m\", \"-q\"]\n";

    try testing.expect_findings(@This(), .python, commit_message, &.{
        "short flag '-m' has long form '--message'; use the long flag in scripts",
    });

    const docker_environment =
        "def f():\n    return [\"docker\", \"run\", \"-e\", \"-d\", \"alpine\"]\n";

    try testing.expect_findings(@This(), .python, docker_environment, &.{
        "short flag '-e' has long form '--env'; use the long flag in scripts",
    });

    const git_push_force = "def f():\n    return [\"git\", \"push\", \"-f\"]\n";

    try testing.expect_findings(@This(), .python, git_push_force, &.{
        "short flag '-f' has long form '--force'; use the long flag in scripts",
    });
}

test "grouped short flags, attached values, and docker run -i and -t are handled" {
    const grouped = "def f():\n" ++
        "    a = [\"rm\", \"-rf\", \"dir\"]\n" ++
        "    b = [\"git\", \"commit\", \"-am\", \"-q\"]\n" ++
        "    c = [\"tar\", \"-xzf\", \"archive.tar.gz\"]\n" ++
        "    d = [\"docker\", \"run\", \"-it\", \"alpine\"]\n" ++
        "    e = [\"curl\", \"-fsSL\", \"https://example.com\"]\n" ++
        "    g = [\"docker\", \"run\", \"-i\", \"-t\", \"alpine\"]\n" ++
        "    h = [\"git\", \"commit\", \"-mfoo\"]\n" ++
        "    i = [\"tar\", \"-xzfarchive.tar.gz\"]\n" ++
        "    return (a, b, c, d, e, g, h, i)\n";

    try testing.expect_findings(@This(), .python, grouped, &.{
        "short flags '-rf' have long forms '--recursive --force'; use long flags in scripts",
        "short flags '-am' have long forms '--all --message'; use long flags in scripts",
        "short flags '-xzf' have long forms '--extract --gzip --file'; use long flags in scripts",
        "short flags '-it' have long forms '--interactive --tty'; use long flags in scripts",
        "short flags '-fsSL' have long forms '--fail --silent --show-error --location'; " ++
            "use long flags in scripts",
        "short flag '-i' has long form '--interactive'; use the long flag in scripts",
        "short flag '-t' has long form '--tty'; use the long flag in scripts",
        "short flag '-m' in '-mfoo' has long form '--message'; use the long flag in scripts",
        "short flags '-xzfarchive.tar.gz' have long forms '--extract --gzip --file'; " ++
            "use long flags in scripts",
    });

    const attached_quiet = "def f():\n" ++
        "    a = [\"grep\", \"-d-v\", \"file\"]\n" ++
        "    b = [\"pytest\", \"-rfE\"]\n" ++
        "    c = [\"curl\", \"-D-v\", \"https://example.com\"]\n" ++
        "    return (a, b, c)\n";

    try testing.expect_quiet(@This(), .python, attached_quiet);

    const attached_user = "def f():\n" ++
        "    a = [\"curl\", \"-uadmin:pass\", \"https://example.com\"]\n" ++
        "    b = [\"grep\", \"-e-v\", \"file\"]\n" ++
        "    c = [\"curl\", \"-Auser:agent\", \"https://example.com\"]\n" ++
        "    return (a, b, c)\n";

    try testing.expect_findings(@This(), .python, attached_user, &.{
        "short flag '-u' in '-uadmin:pass' has long form '--user'; use the long flag in scripts",
        "short flag '-e' in '-e-v' has long form '--regexp'; use the long flag in scripts",
        "short flag '-A' in '-Auser:agent' has long form '--user-agent'; " ++
            "use the long flag in scripts",
    });
}

test "global options before subcommands and wrapper commands are unwrapped" {
    const firing = "def f(repo_dir, val):\n" ++
        "    a = [\"git\", \"-C\", \"dir\", \"commit\", \"-m\", \"x\"]\n" ++
        "    b = [\"git\", \"-C\", repo_dir, \"commit\", \"-m\", \"x\"]\n" ++
        "    c = [\"docker\", \"--context\", \"prod\", \"run\", \"-d\", \"alpine\"]\n" ++
        "    d = [\"sudo\", \"rm\", \"-f\", \"a\"]\n" ++
        "    e = [\"sudo\", \"-u\", \"root\", \"rm\", \"-rf\", \"a\"]\n" ++
        "    g = [\"env\", \"CI=1\", \"rm\", \"-f\", \"a\"]\n" ++
        "    h = [\"time\", \"cp\", \"-r\", \"a\", \"b\"]\n" ++
        "    i = [\"nice\", \"-n\", \"10\", \"tar\", \"-xzf\", \"a.tgz\"]\n" ++
        "    j = [\"nohup\", \"curl\", \"-s\", \"https://example.com\"]\n" ++
        "    k = [\"exec\", \"rm\", \"-f\", \"a\"]\n" ++
        "    m = [\"env\", f\"CI={val}\", \"rm\", \"-f\", \"a\"]\n" ++
        "    return (a, b, c, d, e, g, h, i, j, k, m)\n";

    try expect_count(.python, firing, 11);
}

test "python tuples and variadic command calls are checked" {
    const firing = "import asyncio\nimport os\nimport subprocess\n\n\n" ++
        "async def f():\n" ++
        "    cmd = (\"rm\", \"-f\", \"a\")\n" ++
        "    subprocess.run((\"cp\", \"-r\", \"a\", \"b\"))\n" ++
        "    await asyncio.create_subprocess_exec(\"rm\", \"-f\", \"a\", stdout=None)\n" ++
        "    os.execlp(\"docker\", \"docker\", \"run\", \"-d\", \"alpine\")\n" ++
        "    os.spawnlp(os.P_WAIT, \"rm\", \"rm\", \"-f\", \"a\")\n" ++
        "    os.execvp(\"rm\", [\"rm\", \"-f\", \"a\"])\n" ++
        "    return cmd\n";

    try expect_count(.python, firing, 6);

    const quiet_calls = "def f(x):\n" ++
        "    other_call(\"rm\", \"-f\", \"a\")\n" ++
        "    if x in (\"rm\", \"-f\"):\n" ++
        "        return True\n" ++
        "    return False\n";

    try testing.expect_quiet(@This(), .python, quiet_calls);

    const go_execute = "package p\n\nimport \"os/exec\"\n\nfunc f(ctx any) {\n" ++
        "    _ = exec.Command(\"cp\", \"-r\", \"a\", \"b\")\n" ++
        "    _ = exec.CommandContext(ctx, \"rm\", \"-f\", \"a\")\n" ++
        "}\n";

    try expect_count(.go, go_execute, 2);
}

test "zig Build.Step.Run addArgs and addArg track addSystemCommand" {
    const firing = "fn build(b: anytype) void {\n" ++
        "    const copy = b.addSystemCommand(&.{\"cp\"});\n" ++
        "    copy.addArgs(&.{ \"-r\", \"a\" });\n" ++
        "    copy.addArg(\"-f\");\n" ++
        "    const commit = b.addSystemCommand(&.{ \"git\", \"commit\" });\n" ++
        "    commit.addArg(\"-m\");\n" ++
        "    commit.addArg(\"-q\");\n" ++
        "    const container = b.addSystemCommand(&.{ \"docker\", \"run\" });\n" ++
        "    container.addArg(\"-d\");\n" ++
        "    container.addArg(\"alpine\");\n" ++
        "    container.addArgs(&.{ \"sh\", \"-v\" });\n" ++
        "}\n";

    try testing.expect_anchors(@This(), .zig, firing, &.{
        .{ 3, 22 },
        .{ 4, 17 },
        .{ 6, 19 },
        .{ 9, 22 },
    });

    const quiet = "fn build(b: anytype) void {\n" ++
        "    const tool = b.addSystemCommand(&.{\"mytool\"});\n" ++
        "    tool.addArgs(&.{ \"-r\", \"-f\" });\n" ++
        "    tool.addArg(\"-v\");\n" ++
        "}\n" ++
        "fn other(copy: anytype) void {\n" ++
        "    copy.addArg(\"-r\");\n" ++
        "}\n";

    try testing.expect_quiet(@This(), .zig, quiet);

    const no_double = "fn build(b: anytype, msg: anytype, ok: bool) void {\n" ++
        "    if (ok) {\n" ++
        "        _ = msg;\n" ++
        "    }\n" ++
        "    const copy = b.addSystemCommand(&.{ \"cp\", \"-r\" });\n" ++
        "    copy.addArgs(&.{ \"-f\", \"a\" });\n" ++
        "    const commit: *anyopaque = b.addSystemCommand(&.{ \"git\", \"commit\" });\n" ++
        "    commit.addArg(\"-m\");\n" ++
        "    commit.addFileArg(msg);\n" ++
        "    commit.addArg(\"-q\");\n" ++
        "}\n";

    try testing.expect_anchors(@This(), .zig, no_double, &.{
        .{ 5, 47 },
        .{ 6, 22 },
        .{ 8, 19 },
        .{ 10, 19 },
    });
}

test "docker exec compose build and curl grep pytest pip flags report their long forms" {
    const firing = "def f():\n" ++
        "    a = [\"docker\", \"exec\", \"-e\", \"A=1\", \"-d\", \"-u\", \"root\", " ++
        "\"-w\", \"/app\", \"db\"]\n" ++
        "    b = [\"docker\", \"compose\", \"-f\", \"compose.yml\", \"-p\", \"app\", \"up\"]\n" ++
        "    c = [\"docker\", \"build\", \"-o\", \"out\", \".\"]\n" ++
        "    d = [\"curl\", \"-k\", \"-d\", \"payload\", \"-u\", \"alice:pw\", " ++
        "\"https://example.com\"]\n" ++
        "    e = [\"grep\", \"-l\", \"-o\", \"pat\", \"file\"]\n" ++
        "    g = [\"pytest\", \"-x\", \"tests\"]\n" ++
        "    h = [\"pip\", \"install\", \"-e\", \".\"]\n" ++
        "    return (a, b, c, d, e, g, h)\n";

    try testing.expect_findings(@This(), .python, firing, &.{
        "short flag '-e' has long form '--env'; use the long flag in scripts",
        "short flag '-d' has long form '--detach'; use the long flag in scripts",
        "short flag '-u' has long form '--user'; use the long flag in scripts",
        "short flag '-w' has long form '--workdir'; use the long flag in scripts",
        "short flag '-f' has long form '--file'; use the long flag in scripts",
        "short flag '-p' has long form '--project-name'; use the long flag in scripts",
        "short flag '-o' has long form '--output'; use the long flag in scripts",
        "short flag '-k' has long form '--insecure'; use the long flag in scripts",
        "short flag '-d' has long form '--data'; use the long flag in scripts",
        "short flag '-u' has long form '--user'; use the long flag in scripts",
        "short flag '-l' has long form '--files-with-matches'; use the long flag in scripts",
        "short flag '-o' has long form '--only-matching'; use the long flag in scripts",
        "short flag '-x' has long form '--exitfirst'; use the long flag in scripts",
        "short flag '-e' has long form '--editable'; use the long flag in scripts",
    });

    const git_firing = "def f():\n" ++
        "    a = [\"git\", \"push\", \"-u\", \"origin\", \"main\"]\n" ++
        "    b = [\"git\", \"clean\", \"-f\", \"-d\"]\n" ++
        "    c = [\"git\", \"branch\", \"-r\"]\n" ++
        "    d = [\"git\", \"show\", \"-s\", \"HEAD\"]\n" ++
        "    e = [\"git\", \"shortlog\", \"-s\", \"HEAD\"]\n" ++
        "    g = [\"git\", \"diff\", \"-w\", \"HEAD\"]\n" ++
        "    return (a, b, c, d, e, g)\n";

    try testing.expect_findings(@This(), .python, git_firing, &.{
        "short flag '-u' has long form '--set-upstream'; use the long flag in scripts",
        "short flag '-f' has long form '--force'; use the long flag in scripts",
        "short flag '-r' has long form '--remotes'; use the long flag in scripts",
        "short flag '-s' has long form '--no-patch'; use the long flag in scripts",
        "short flag '-s' has long form '--summary'; use the long flag in scripts",
        "short flag '-w' has long form '--ignore-all-space'; use the long flag in scripts",
    });

    const quiet = "def f():\n" ++
        "    a = [\"docker\", \"compose\", \"logs\", \"-f\"]\n" ++
        "    b = [\"docker\", \"compose\", \"rm\", \"-f\", \"-v\"]\n" ++
        "    c = [\"docker\", \"compose\", \"--env-file\", \"-f\", \"up\"]\n" ++
        "    d = [\"curl\", \"--data\", \"-k\", \"https://example.com\"]\n" ++
        "    e = [\"git\", \"clean\", \"-e\", \"-f\"]\n" ++
        "    g = [\"git\", \"show\", \"-S\", \"-s\", \"HEAD\"]\n" ++
        "    h = [\"git\", \"diff\", \"-S\", \"-w\", \"HEAD\"]\n" ++
        "    i = [\"pip\", \"install\", \"--editable\", \"-U\"]\n" ++
        "    return (a, b, c, d, e, g, h, i)\n";

    try testing.expect_quiet(@This(), .python, quiet);
}

test "git log clone stash grep tag fetch pull rebase merge and grep rg extended flags report" {
    const firing = "def f():\n" ++
        "    a = [\"git\", \"log\", \"-n\", \"5\", \"-p\"]\n" ++
        "    b = [\"git\", \"clone\", \"-b\", \"main\", \"-q\", \"repo\"]\n" ++
        "    c = [\"git\", \"stash\", \"push\", \"-u\", \"-m\", \"wip\"]\n" ++
        "    d = [\"git\", \"grep\", \"-n\", \"-w\", \"-e\", \"-i\", \"pat\"]\n" ++
        "    e = [\"git\", \"tag\", \"-a\", \"v1\", \"-m\", \"release\"]\n" ++
        "    g = [\"git\", \"fetch\", \"-p\", \"-t\"]\n" ++
        "    h = [\"git\", \"pull\", \"-r\", \"origin\", \"main\"]\n" ++
        "    i = [\"git\", \"rebase\", \"-i\", \"main\"]\n" ++
        "    j = [\"git\", \"merge\", \"-m\", \"join\", \"-s\", \"ort\", \"dev\"]\n" ++
        "    k = [\"grep\", \"-e\", \"pat\", \"-w\", \"-c\", \"-A\", \"2\", \"-H\", \"file\"]\n" ++
        "    m = [\"rg\", \"-g\", \"*.py\", \"-t\", \"py\", \"-S\", \"-I\", \"pat\"]\n" ++
        "    return (a, b, c, d, e, g, h, i, j, k, m)\n";

    try testing.expect_findings(@This(), .python, firing, &.{
        "short flag '-n' has long form '--max-count'; use the long flag in scripts",
        "short flag '-p' has long form '--patch'; use the long flag in scripts",
        "short flag '-b' has long form '--branch'; use the long flag in scripts",
        "short flag '-q' has long form '--quiet'; use the long flag in scripts",
        "short flag '-u' has long form '--include-untracked'; use the long flag in scripts",
        "short flag '-m' has long form '--message'; use the long flag in scripts",
        "short flag '-n' has long form '--line-number'; use the long flag in scripts",
        "short flag '-w' has long form '--word-regexp'; use the long flag in scripts",
        "short flag '-a' has long form '--annotate'; use the long flag in scripts",
        "short flag '-m' has long form '--message'; use the long flag in scripts",
        "short flag '-p' has long form '--prune'; use the long flag in scripts",
        "short flag '-t' has long form '--tags'; use the long flag in scripts",
        "short flag '-r' has long form '--rebase'; use the long flag in scripts",
        "short flag '-i' has long form '--interactive'; use the long flag in scripts",
        "short flag '-m' has long form '--message'; use the long flag in scripts",
        "short flag '-s' has long form '--strategy'; use the long flag in scripts",
        "short flag '-e' has long form '--regexp'; use the long flag in scripts",
        "short flag '-w' has long form '--word-regexp'; use the long flag in scripts",
        "short flag '-c' has long form '--count'; use the long flag in scripts",
        "short flag '-A' has long form '--after-context'; use the long flag in scripts",
        "short flag '-H' has long form '--with-filename'; use the long flag in scripts",
        "short flag '-g' has long form '--glob'; use the long flag in scripts",
        "short flag '-t' has long form '--type'; use the long flag in scripts",
        "short flag '-S' has long form '--smart-case'; use the long flag in scripts",
        "short flag '-I' has long form '--no-filename'; use the long flag in scripts",
    });

    const quiet = "def f():\n" ++
        "    a = [\"git\", \"checkout\", \"-b\", \"topic\"]\n" ++
        "    b = [\"git\", \"grep\", \"-e\", \"-n\", \"pat\"]\n" ++
        "    c = [\"git\", \"log\", \"-S\", \"-p\"]\n" ++
        "    d = [\"grep\", \"-I\", \"pat\", \"file\"]\n" ++
        "    return (a, b, c, d)\n";

    try testing.expect_quiet(@This(), .python, quiet);

    const zig_source = "fn f() void {\n" ++
        "    const a = &.{ \"git\", \"log\", \"-n\", \"5\" };\n" ++
        "    const b = &.{ \"rg\", \"-g\", \"*.zig\", \"pat\" };\n" ++
        "    _ = a;\n    _ = b;\n}\n";

    try testing.expect_anchors(@This(), .zig, zig_source, &.{ .{ 2, 33 }, .{ 3, 25 } });
}

test "extended git, coreutils, tar, curl, pgrep, pip, pytest, docker, and rg flags report" {
    const git_subcommands = "def f():\n" ++
        "    a = [\"git\", \"checkout\", \"-f\", \"-q\", \"main\"]\n" ++
        "    b = [\"git\", \"reset\", \"-q\", \"HEAD\"]\n" ++
        "    c = [\"git\", \"rev-parse\", \"-q\", \"--verify\", \"HEAD\"]\n" ++
        "    d = [\"git\", \"ls-files\", \"-m\", \"-o\"]\n" ++
        "    e = [\"git\", \"mv\", \"-f\", \"a\", \"b\"]\n" ++
        "    g = [\"git\", \"config\", \"-l\"]\n" ++
        "    h = [\"git\", \"remote\", \"-v\"]\n" ++
        "    i = [\"git\", \"cherry-pick\", \"-n\", \"HEAD\"]\n" ++
        "    j = [\"git\", \"worktree\", \"add\", \"-f\", \"wt\", \"main\"]\n" ++
        "    k = [\"git\", \"status\", \"-b\", \"-uno\", \"--porcelain\"]\n" ++
        "    m = [\"git\", \"diff\", \"-b\", \"-M\", \"-U3\"]\n" ++
        "    n = [\"git\", \"branch\", \"-a\", \"-v\"]\n" ++
        "    o = [\"git\", \"rm\", \"-q\", \"a\"]\n" ++
        "    p = [\"git\", \"show\", \"-q\", \"HEAD\"]\n" ++
        "    return (a, b, c, d, e, g, h, i, j, k, m, n, o, p)\n";

    try expect_count(.python, git_subcommands, 20);

    const tools = "def f():\n" ++
        "    a = [\"cp\", \"-n\", \"-u\", \"-L\", \"-s\", \"-l\", \"-T\", \"a\", \"b\"]\n" ++
        "    b = [\"mv\", \"-n\", \"-i\", \"-u\", \"-T\", \"a\", \"b\"]\n" ++
        "    c = [\"ln\", \"-n\", \"-v\", \"a\", \"b\"]\n" ++
        "    d = [\"chmod\", \"-v\", \"755\", \"a\"]\n" ++
        "    e = [\"chown\", \"-h\", \"u:g\", \"a\"]\n" ++
        "    g = [\"mkdir\", \"-m\", \"755\", \"d\"]\n" ++
        "    h = [\"rm\", \"-d\", \"d\"]\n" ++
        "    i = [\"tar\", \"-j\", \"-J\", \"-cf\", \"a.tar\", \"d\"]\n" ++
        "    j = [\"curl\", \"-O\", \"-v\", \"-I\", \"-A\", \"agent\", " ++
        "\"https://example.com\"]\n" ++
        "    k = [\"pgrep\", \"-u\", \"root\", \"-l\", \"-a\", \"-n\", \"proc\"]\n" ++
        "    m = [\"pkill\", \"-u\", \"root\", \"proc\"]\n" ++
        "    n = [\"pip\", \"install\", \"-q\", \"-t\", \"dir\", \"-c\", \"c.txt\", " ++
        "\"-i\", \"u\"]\n" ++
        "    o = [\"pip\", \"uninstall\", \"-y\", \"pkg\"]\n" ++
        "    p = [\"pip\", \"download\", \"-d\", \"dir\", \"pkg\"]\n" ++
        "    q = [\"pip\", \"freeze\", \"-l\"]\n" ++
        "    r = [\"pip\", \"list\", \"-o\"]\n" ++
        "    s = [\"pytest\", \"-l\", \"-c\", \"p.ini\", \"-W\", \"error\"]\n" ++
        "    t = [\"docker\", \"images\", \"-q\"]\n" ++
        "    u = [\"docker\", \"pull\", \"-q\", \"alpine\"]\n" ++
        "    v = [\"docker\", \"rmi\", \"-f\", \"alpine\"]\n" ++
        "    w = [\"rg\", \"-u\", \"pat\"]\n" ++
        "    return (a, b, c, d, e, g, h, i, j, k, m, n, o, p, q, r, s, t, u, v, w)\n";

    try expect_count(.python, tools, 43);

    const status_uno = "def f():\n    return [\"git\", \"status\", \"-uno\", \"--porcelain\"]\n";

    try testing.expect_findings(@This(), .python, status_uno, &.{
        "short flag '-u' in '-uno' has long form '--untracked-files'; use the long flag in scripts",
    });

    const diff_unified = "def f():\n    return [\"git\", \"diff\", \"-U3\"]\n";

    try testing.expect_findings(@This(), .python, diff_unified, &.{
        "short flag '-U' in '-U3' has long form '--unified'; use the long flag in scripts",
    });

    const quiet_checkout = "def f():\n" ++
        "    a = [\"git\", \"checkout\", \"-b\", \"-f\"]\n" ++
        "    b = [\"git\", \"worktree\", \"add\", \"-b\", \"-f\", \"wt\"]\n" ++
        "    return (a, b)\n";

    try testing.expect_quiet(@This(), .python, quiet_checkout);
}

test "TIGER-1093 node spawn and execFile calls with command string and array args report" {
    const source = "import { execFile, execFileSync, spawn, spawnSync } " ++
        "from \"node:child_process\";\n" ++
        "export function run(dir, message) {\n" ++
        "    spawn(\"rm\", [\"-rf\", dir]);\n" ++
        "    spawnSync(\"git\", [\"commit\", \"-m\", message]);\n" ++
        "    execFile(\"git\", [\"-C\", dir, \"status\", \"-s\"]);\n" ++
        "    execFileSync(\"tar\", [\"-xzf\", \"archive.tgz\"]);\n" ++
        "    execa(\"grep\", [\"-r\", \"needle\", dir]);\n" ++
        "    cp.execaSync(\"rm\", [\"-f\", dir]);\n" ++
        "    Bun.spawn([\"rm\", \"-rf\", dir]);\n" ++
        "    spawn(\"git\", [\"rm\", \"--cached\", \"-r\"]);\n" ++
        "}\n";

    try testing.expect_anchors(@This(), .javascript, source, &.{
        .{ 3, 18 },
        .{ 4, 33 },
        .{ 5, 43 },
        .{ 6, 26 },
        .{ 7, 20 },
        .{ 8, 25 },
        .{ 9, 22 },
    });

    try expect_count(.typescript, source, 7);
}

test "TIGER-1094 javascript template literals without substitutions act as string elements" {
    const source = "export const template_flag = [\"rm\", `-rf`, \"dir\"];\n" ++
        "export const template_command = [`rm`, \"-rf\", \"dir\"];\n" ++
        "export const interpolated = [\"rm\", `-${flag}`, \"dir\"];\n";

    try testing.expect_anchors(@This(), .javascript, source, &.{
        .{ 1, 37 },
        .{ 2, 40 },
    });

    try expect_count(.typescript, source, 2);
}

test "TIGER-1095 bare rm, mv, and grep lists skip when holding foreign git subcommand options" {
    const quiet = "export function git_args(path, pattern) {\n" ++
        "    const rm_args = [\"rm\", \"--cached\", \"-r\", path];\n" ++
        "    const mv_args = [\"mv\", \"--dry-run\", \"-f\", path, \"next\"];\n" ++
        "    const grep_args = [\"grep\", \"--cached\", \"-r\", pattern];\n" ++
        "    return [rm_args, mv_args, grep_args];\n" ++
        "}\n";

    const reported = "export function standalone(dir, pattern) {\n" ++
        "    const a = [\"rm\", \"--recursive\", \"-f\", dir];\n" ++
        "    const b = [\"/bin/rm\", \"--cached\", \"-r\", dir];\n" ++
        "    const c = [\"grep\", \"-r\", pattern, dir];\n" ++
        "    return [a, b, c];\n" ++
        "}\n";

    try testing.expect_quiet(@This(), .javascript, quiet);

    try testing.expect_anchors(@This(), .javascript, reported, &.{
        .{ 2, 37 },
        .{ 3, 39 },
        .{ 4, 24 },
    });
}

test "TIGER-1527 rust Command new with chained or bound arg and args reports short flags" {
    const chained = "use std::process::Command;\n\nfn run(path: &str, dir: &str) {\n" ++
        "    let _ = Command::new(\"rm\").arg(\"-rf\").arg(path).status();\n" ++
        "    let _ = Command::new(\"rm\").args([\"-rf\", path]).status();\n" ++
        "    let _ = Command::new(\"rm\").args(&[\"-f\", path]).status();\n" ++
        "    let _ = Command::new(\"rm\").args(vec![\"-r\", path]).status();\n" ++
        "    let _ = Command::new(\"git\").args([\"commit\", \"-m\", \"msg\"]).output();\n" ++
        "    let _ = Command::new(\"git\").arg(\"commit\").arg(\"-a\").status();\n" ++
        "    let _ = std::process::Command::new(\"git\").current_dir(dir)" ++
        ".arg(\"commit\").arg(\"-m\").arg(\"-q\").status();\n" ++
        "}\n";

    const bound = "use std::process::Command;\n\nfn build(path: &str, dir: &str) {\n" ++
        "    let mut remove = Command::new(\"rm\");\n" ++
        "    remove.arg(\"-rf\").arg(path);\n" ++
        "    let mut git_cmd: Command = Command::new(\"git\");\n" ++
        "    git_cmd.current_dir(dir).arg(\"commit\").arg(\"-a\");\n" ++
        "    let mut tar_cmd = Command::new(\"tar\");\n" ++
        "    tar_cmd.args(&[\"-xzf\", \"archive.tgz\"].iter());\n" ++
        "    let _ = tar_cmd.status();\n" ++
        "}\n";

    const quiet = "use std::process::Command;\n\nfn clean(path: &str) {\n" ++
        "    let _ = Command::new(\"rm\").arg(\"--recursive\").arg(\"--force\").arg(path);\n" ++
        "    let _ = Command::new(\"rm\").arg(\"--\").arg(\"-rf\").arg(path);\n" ++
        "    let _ = Command::new(\"mytool\").arg(\"-rf\").args([\"-a\", \"-b\"]);\n" ++
        "    let mut cmd = Command::new(\"git\");\n" ++
        "    cmd.args([\"commit\", \"--message\", \"-q\"]);\n" ++
        "}\n\nfn other(remove: &mut Command) {\n" ++
        "    remove.arg(\"-rf\");\n" ++
        "}\n";

    try testing.expect_anchors(@This(), .rust, chained, &.{
        .{ 4, 36 },
        .{ 5, 38 },
        .{ 6, 39 },
        .{ 7, 42 },
        .{ 8, 49 },
        .{ 9, 51 },
        .{ 10, 82 },
    });

    try testing.expect_anchors(@This(), .rust, bound, &.{
        .{ 5, 16 },
        .{ 7, 48 },
        .{ 9, 20 },
    });

    try testing.expect_quiet(@This(), .rust, quiet);
}
