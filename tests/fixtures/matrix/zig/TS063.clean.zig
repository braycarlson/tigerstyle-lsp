const ScopeOptions = struct {
    kind: u32,
    parent: ?u32,
};

fn scope_open(options: ScopeOptions) u32 {
    return options.kind;
}

fn run() u32 {
    return scope_open(.{ .kind = 1, .parent = null });
}
