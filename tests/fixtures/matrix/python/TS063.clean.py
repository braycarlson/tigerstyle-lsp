def scope_open(kind, parent=None):
    return kind, parent


def run():
    return scope_open(1, parent=None)
