const Options = struct { limit: u32 = 4 };

fn configure(options: Options) void {
    _ = options;
}

fn run() void {
    configure(.{ .limit = 4 });
}
