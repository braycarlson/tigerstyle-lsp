package fixture

type ScopeOptions struct {
	Kind   int
	Parent *int
}

func scopeOpen(options ScopeOptions) int {
	return options.Kind
}

func run() int {
	return scopeOpen(ScopeOptions{Kind: 1, Parent: nil})
}
