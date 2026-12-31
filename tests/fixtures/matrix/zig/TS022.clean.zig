const Reader = struct {
    fn read(self: *Reader, comptime T: type) T {
        _ = self;
        return @as(T, 0);
    }
};

fn scale(comptime T: type, held: *Reader) T {
    return held.read(T);
}
