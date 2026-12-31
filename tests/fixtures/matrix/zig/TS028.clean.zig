fn open(path: []const u8) !void {
    _ = path;
}

fn run(path: []const u8) !void {
    try open(path);
}
