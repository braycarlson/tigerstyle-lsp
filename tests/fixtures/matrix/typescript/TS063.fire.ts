function scopeOpen(kind: number, parent: number | null): number {
    return kind;
}

function run(): number {
    return scopeOpen(1, null);
}
