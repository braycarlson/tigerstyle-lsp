package fixture

ScopeOptions :: struct {
    kind: int,
    parent: ^int,
}

scope_open :: proc(options: ScopeOptions) -> int {
    return options.kind
}

run :: proc() -> int {
    return scope_open(ScopeOptions{kind = 1, parent = nil})
}
