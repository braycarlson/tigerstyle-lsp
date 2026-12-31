fn scope_open(kind: u32, parent: Option<u32>) -> u32 {
    let _ = parent;
    kind
}

fn run() -> u32 {
    scope_open(1, None)
}
