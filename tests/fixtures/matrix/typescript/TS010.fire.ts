function load(resource: Resource): number | null {
    try {
        return read(resource);
    } finally {
        return null;
    }
}
