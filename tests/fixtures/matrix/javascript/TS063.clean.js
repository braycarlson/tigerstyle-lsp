function scopeOpen(options) {
    return options.kind;
}

function run() {
    return scopeOpen({ kind: 1, parent: null });
}
