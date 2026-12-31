package fixture

scope_open :: proc(kind: int, parent: ^int) -> int {
    return kind
}

run :: proc() -> int {
    return scope_open(1, nil)
}
