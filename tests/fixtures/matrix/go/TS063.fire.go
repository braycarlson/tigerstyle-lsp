package fixture

func scopeOpen(kind int, parent *int) int {
	return kind
}

func run() int {
	return scopeOpen(1, nil)
}
