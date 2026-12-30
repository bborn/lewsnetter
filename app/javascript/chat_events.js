// Action Cable delivers broadcasts on several threads, so a chat's events can
// overtake each other on their way to the page. Hands a turn's events on in
// the order they were sent (`n`), and gives up on a missing one after a second.
// A reply that starts again after a restart, or goes on after an answer, counts
// from 0 in a new `run`. What an earlier run still sends is left out.
export function inOrder(apply, wait = 1000) {
  const held = new Map(), over = new Set(); let turn = null, run = 0, next = 0, timer, waitingFor
  const drain = (all = false) => {
    while (held.size && (all || held.has(next))) { if (!held.has(next)) next = Math.min(...held.keys()); const event = held.get(next); held.delete(next++); apply(event) }
    // The second counts from when `next` went missing, not from the latest arrival.
    if (held.size && waitingFor === next) return
    clearTimeout(timer); waitingFor = undefined
    if (held.size) { waitingFor = next; timer = setTimeout(() => { waitingFor = undefined; next = Math.min(...held.keys()); drain() }, wait) }
  }
  return (event) => {
    if (event.n === undefined || over.has(event.turn)) return apply(event)
    if (event.turn !== turn) { drain(true); if (turn) over.add(turn); turn = event.turn; run = event.run || 0; next = 0 }
    if (event.run < run) return
    if (event.run > run) { drain(true); run = event.run; next = 0 }
    if (event.n < next) return apply(event)
    held.set(event.n, event); drain()
  }
}
