fn check(kind: u32) -> u32 {
    let mut total = 0;
    if kind == 1 {
        total = 1;
    } else if kind == 2 {
        total = 2;
    } else {
        total = 3;
    }
    total
}
