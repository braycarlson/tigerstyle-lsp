fn submit(callback: *const fn () void) void {
    callback();
}

fn flush() void {
    submit(write_callback);
}

fn write_callback() void {}
