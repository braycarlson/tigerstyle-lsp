struct ScopeOptions {
    kind: u32,
    parent: Option<u32>,
}

fn scope_open(options: ScopeOptions) -> u32 {
    options.kind
}

fn run() -> u32 {
    scope_open(ScopeOptions {
        kind: 1,
        parent: None,
    })
}
