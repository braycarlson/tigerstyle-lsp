function load(resource) {
    try {
        return read(resource);
    } finally {
        close(resource);
    }
}
