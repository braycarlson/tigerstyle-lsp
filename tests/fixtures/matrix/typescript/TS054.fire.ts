async function run(value: number) {
    assert(value > 0);
    await work(value);
}
