fn scope_open(kind: u32, parent: ?u32) u32 {
    _ = parent;
    return kind;
}

fn run() u32 {
    return scope_open(1, null);
}
