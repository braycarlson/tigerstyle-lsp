const Header = struct {
    checksum: u128,
    cluster: u128,
    size: u32,
};

fn size_of(header: Header) u32 {
    return header.size;
}
