// Action Cable delivers broadcasts on several threads, so a chat's events can
// overtake each other on their way to the page. Hands a turn's events on in
// the order they were sent (`n`), and gives up on a missing one after a second.
export function inOrder(apply, wait = 1000) {
  const held = new Map(), over = new Set(); let turn = null, next = 0, timer
  const drain = (all = false) => {
    clearTimeout(timer)
    while (held.size && (all || held.has(next))) { if (!held.has(next)) next = Math.min(...held.keys()); const event = held.get(next); held.delete(next++); apply(event) }
    if (held.size) timer = setTimeout(() => { next = Math.min(...held.keys()); drain() }, wait)
  }
  return (event) => {
    if (event.n === undefined || over.has(event.turn)) return apply(event)
    if (event.turn !== turn) { drain(true); if (turn) over.add(turn); turn = event.turn; next = 0 }
    if (event.n < next) return apply(event)
    held.set(event.n, event); drain()
  }
}
