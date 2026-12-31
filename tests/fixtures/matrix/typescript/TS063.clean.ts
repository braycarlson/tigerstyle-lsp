interface ScopeOptions {
    kind: number;
    parent: number | null;
}

function scopeOpen(options: ScopeOptions): number {
    return options.kind;
}

function run(): number {
    return scopeOpen({ kind: 1, parent: null });
}
