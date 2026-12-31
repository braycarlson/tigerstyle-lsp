fn open(path: []const u8) !void {
    _ = path;
}

fn run(path: []const u8) void {
    open(path) catch {};
}
