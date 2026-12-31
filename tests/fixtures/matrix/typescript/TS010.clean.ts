function load(resource: Resource): number {
    try {
        return read(resource);
    } finally {
        close(resource);
    }
}
