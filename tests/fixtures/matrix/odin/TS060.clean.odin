package fixture

args :: proc() -> [4]string {
    return [4]string{"cp", "--recursive", "source", "target"}
}
