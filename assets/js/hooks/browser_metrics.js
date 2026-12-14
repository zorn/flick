// Measures what the server can't see: how big the user's viewport is, how long
// each LiveView event takes from the user's action until the updated page is
// painted, and how long each page takes to load. The server turns these into
// Prometheus histograms.

// The hook pushes samples under this event name. The phx:push listener skips
// it, so a report never times itself.
const REPORT_EVENT = "browser-metrics:report"
// An event whose reply doesn't come in time counts as a wait this long, so the
// slowest waits still show in the charts. If its LiveView goes away first, as
// after a crash or a live navigation, the sample is dropped.
const MAX_EVENT_MS = 10_000
const FLUSH_EVERY_MS = 5_000
// If no hook flushes, as on a page without the app layout, stop queueing.
const MAX_QUEUE = 100
// FlickWeb.BrowserMetrics records at most this many samples from one report.
const MAX_SAMPLES = 50
// The sessionStorage key that holds an event's start time, in case the event
// loads a new page.
const PENDING_KEY = "browser-metrics:pending-event"

// Tailwind's default breakpoints, widest first. They are in rem and follow
// the user's font size, so ask the browser which one applies.
const BREAKPOINTS = [["2xl", 96], ["xl", 80], ["lg", 64], ["md", 48], ["sm", 40]]

// Set once a LiveView has joined, so a failed first join can retry with it.
let viewportSent = false

// Sent through the socket's connect params until the document's first LiveView
// join succeeds, so a live navigation doesn't count the same page load again.
export function firstViewport() {
  if (viewportSent) return null

  const match = BREAKPOINTS.find(([, rem]) =>
    window.matchMedia(`(min-width: ${rem}rem)`).matches,
  )

  return {
    width: window.innerWidth,
    height: window.innerHeight,
    dpr: window.devicePixelRatio,
    breakpoint: match ? match[0] : "base",
  }
}

const queue = []
// Events waiting for their patch: key => { event, start, hook, recorded }.
// LiveView numbers refs per view, so the key adds the hook's mount generation.
const inFlight = new Map()
// The hook in the current page, which sends samples to its LiveView.
let activeHook = null
let generation = 0
// Set when a flush waited for in-flight events, so it runs once they settle.
let flushWanted = false
// Set while the current page is going away.
let leaving = false
// Set by a live navigation: when its clock started, and what started it.
let navigation = null
let pageLoaded = false
// When the page was last hidden. A clock that ran while the page was hidden
// measures the user's absence, so its page sample is dropped.
let hiddenAt = document.visibilityState === "hidden" ? 0 : -Infinity

const enqueue = (sample) => {
  if (queue.length < MAX_QUEUE) queue.push(sample)
}

// A report's reply carries no diff, so LiveView releases every lock up to the
// report's ref at once. An earlier event whose diff waits behind a transition
// would be unlocked before its update applies, so a report waits until no
// event is in flight. Only a view that is about to be replaced skips the wait.
function flush({ force = false } = {}) {
  if (!force && inFlight.size > 0) {
    flushWanted = true
    return
  }
  flushWanted = false
  while (activeHook && queue.length > 0) {
    activeHook.pushEvent(REPORT_EVENT, { samples: queue.splice(0, MAX_SAMPLES) })
  }
}

function settle(key) {
  inFlight.delete(key)
  if (flushWanted && inFlight.size === 0) flush()
}

// The first moment after the browser has painted the patched page.
const afterPaint = () =>
  new Promise((resolve) => requestAnimationFrame(() => setTimeout(resolve, 0)))

const giveUp = () =>
  new Promise((resolve) => setTimeout(() => resolve("timeout"), MAX_EVENT_MS))

// sessionStorage can throw, for example when storage is blocked.
const storage = {
  set(ref, at) {
    try { sessionStorage.setItem(PENDING_KEY, JSON.stringify({ ref, at })) } catch {}
  },
  // Returns the saved start and clears it. Given a ref, it does so only if that
  // event saved it, so a finished event can't erase a later event's start.
  take(ref) {
    try {
      const pending = JSON.parse(sessionStorage.getItem(PENDING_KEY))
      if (typeof pending?.at !== "number") return null
      if (ref !== undefined && pending.ref !== ref) return null
      sessionStorage.removeItem(PENDING_KEY)
      return pending.at
    } catch {
      return null
    }
  },
}

// LiveView dispatches phx:push on each element that sends an event. The event
// is undocumented, so a missing field skips the sample instead of throwing.
window.addEventListener("phx:push", (e) => {
  const { event, ref, loadingComplete } = e.detail ?? {}
  if (!event || event === REPORT_EVENT || !loadingComplete) return
  // A change event fires on the input and on its form with the same ref, so
  // time each ref once.
  const key = `${generation}:${ref}`
  if (inFlight.has(key) || document.visibilityState !== "visible") return

  const start = performance.now()
  inFlight.set(key, { event, start, hook: activeHook, recorded: false })
  // If this event loads a whole new page, that page's clock starts here.
  storage.set(key, performance.timeOrigin + start)

  Promise.race([loadingComplete.then(afterPaint), giveUp()]).then((result) => {
    const waiting = inFlight.get(key)
    if (!waiting) return
    settle(key)
    // Already recorded when the tab was hidden.
    if (waiting.recorded) return
    // The event moved the user to another page, so the next page's load time
    // covers it.
    if (leaving || navigation?.key === key) return
    storage.take(key)
    // Its LiveView is gone, so no process can credit the sample to it.
    if (waiting.hook !== activeHook) return
    const ms = result === "timeout" ? MAX_EVENT_MS : Math.round(performance.now() - start)
    enqueue({ event, ms })
  })
})

// A click or submit may leave the page, so send what's queued first. LiveView
// listens in the bubble phase, so this capture listener runs before LiveView
// pushes the click. The report then takes the lower ref, and its reply can't
// unlock the clicked button early.
// If an event is still in flight, the report waits for it to settle instead.
for (const type of ["click", "submit"]) document.addEventListener(type, () => flush(), true)

// When the user switches away or closes the tab, send what's queued while the
// socket is still open. Record each event still waiting at the time waited so
// far, so a user who gave up still counts.
document.addEventListener("visibilitychange", () => {
  if (document.visibilityState !== "hidden") return
  const now = performance.now()
  hiddenAt = now
  for (const [key, waiting] of inFlight) {
    if (navigation?.key === key || waiting.recorded) continue
    // It stays in flight, so a report still waits for its reply.
    waiting.recorded = true
    if (waiting.hook !== activeHook) continue
    enqueue({ event: waiting.event, ms: Math.round(now - waiting.start) })
  }
  flush()
})

// A live navigation swaps the LiveView without loading a new document.
// LiveView starts a live navigation while it handles the reply to the event
// that caused it, so the newest event still in flight is that cause.
window.addEventListener("phx:page-loading-start", (e) => {
  if (e.detail?.kind !== "redirect") return
  flush({ force: true })
  const cause = [...inFlight].at(-1)
  navigation = cause
    ? { start: cause[1].start, trigger: "event", key: cause[0] }
    : { start: performance.now(), trigger: "navigate" }
})

// Measures how long this page took to load, and what started the clock.
// Returns null when there is nothing to measure, as after a reconnect.
function pageLoadSample() {
  const now = performance.now()
  const pendingEvent = storage.take()
  let start, trigger

  if (navigation) {
    ({ start, trigger } = navigation)
  } else if (pageLoaded) {
    return null
  } else if (pendingEvent !== null && performance.timeOrigin + now - pendingEvent < MAX_EVENT_MS) {
    // An event, such as a save that redirects, loaded this document.
    start = pendingEvent - performance.timeOrigin
    trigger = "event"
  } else {
    // performance.now() counts from the start of this document's navigation.
    start = 0
    trigger = "load"
  }

  pageLoaded = true
  navigation = null
  if (hiddenAt >= start) return null
  return { page: trigger, ms: Math.round(now - start) }
}

// Mount this on an element in the app layout, so it mounts once per page. It
// sends the page load at once. It sends queued event samples every few
// seconds. The LiveView's on_mount hook records them.
export const BrowserMetrics = {
  mounted() {
    activeHook = this
    generation += 1
    leaving = false
    viewportSent = true

    afterPaint().then(() => {
      const sample = pageLoadSample()
      if (sample) enqueue(sample)
      flush()
    })

    this.timer = setInterval(() => flush(), FLUSH_EVERY_MS)
  },

  destroyed() {
    clearInterval(this.timer)
    if (activeHook === this) activeHook = null
    // LiveView destroys the page's views before a redirect loads a new page.
    // An event in flight now caused it, so keep its start for the next page.
    if (inFlight.size > 0) leaving = true
  },
}
