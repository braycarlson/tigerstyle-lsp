package fixture

import "core:math"

split :: proc(total: int, parts: int) -> int {
    return math.floor_div(total, parts)
}
