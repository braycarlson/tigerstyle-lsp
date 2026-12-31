package fixture

import "core:container/queue"

run :: proc() {
    buf: [16]int
    held: queue.Queue(int)
    queue.init_from_slice(&held, buf[:])
}
