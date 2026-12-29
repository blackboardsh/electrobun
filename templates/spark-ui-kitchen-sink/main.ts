import { window, size, text, signal, value, setValue } from "electrobun"

let seats = 2
let workshop = 0
let reminder = true

export function start(): void {
  window("Component Studio")
  size(900, 650)
  text("events", "")
  text("detail", "")
  text("position", "")
  text("eventCount", "")
  signal("sheetHidden", 1)
  signal("emptyLog", 0)
  signal("atStart", 1)
  signal("atEnd", 0)
  paper()
  controls()
  text("files", "project\tstudio\n\tmain\tmain.ts\n\tview\tview.html\n\tstyle\tstyle.css")
  text("selection", "main.ts")
  text("name", "Alex Morgan")
  signal("dialogHidden", 1)
  render()
}

function theme(i: i32): void {
  signal("light", i != 1 ? 1 : 0)
  signal("isPaper", i == 0 ? 1 : 0)
  signal("isInk", i == 1 ? 1 : 0)
  signal("isForest", i == 2 ? 1 : 0)
}
export function paper(): void { theme(0) }
export function ink(): void { theme(1) }
export function forest(): void { theme(2) }

function section(i: i32): void {
  signal("isControls", i == 0 ? 1 : 0)
  signal("isWorkspace", i == 1 ? 1 : 0)
  signal("isLogs", i == 2 ? 1 : 0)
  signal("hideControls", i != 0 ? 1 : 0)
  signal("hideWorkspace", i != 1 ? 1 : 0)
  signal("hideLogs", i != 2 ? 1 : 0)
}
export function controls(): void { section(0) }
export function workspace(): void { section(1) }
export function logs(): void {
  section(2)
  if (!loaded) loadPage()
}

function render(): void {
  signal("seats", seats)
  signal("first", seats == 1 ? 1 : 0)
  signal("last", seats == 8 ? 1 : 0)
  text("admission", seats == 1 ? "1 guest" : seats.toString() + " guests")
  text("session", workshop == 0 ? "Typography" : workshop == 1 ? "Motion" : "Illustration")
  signal("type", workshop == 0 ? 1 : 0)
  signal("isMotion", workshop == 1 ? 1 : 0)
  signal("isArt", workshop == 2 ? 1 : 0)
  signal("reminder", reminder ? 1 : 0)
  text("notice", reminder ? "Reminder on" : "Reminder off")
}
export function rename(): void {
  const name = value("guest").trim()
  text("name", name.length ? name : "Guest")
}
export function typography(): void { workshop = 0; render() }
export function motion(): void { workshop = 1; render() }
export function art(): void { workshop = 2; render() }
export function subtract(): void { seats = max<i32>(1, seats - 1); render() }
export function add(): void { seats = min<i32>(8, seats + 1); render() }
export function toggle(): void { reminder = !reminder; render() }
export function preview(): void { signal("dialogHidden", 0) }
export function closePreview(): void { signal("dialogHidden", 1) }
// Keep edits when moving between the three local examples.
let current = 0
const samples = ["", '<button class="eb-btn">Review pass</button>', '.poster { background: #5144c9; }']
export function choose(): void {
  const id = value("project")
  const next = id == "main" ? 0 : id == "view" ? 1 : id == "style" ? 2 : -1
  if (next < 0 || next == current) return
  samples[current] = value("code")
  current = next
  setValue("code", samples[current])
  text("selection", current == 0 ? "main.ts" : current == 1 ? "view.html" : "style.css")
}

// Generate just one page of sample build events. The list reuses the visible
// row slots. In a connected app, fetch this page from the host on demand.
let loaded = false
let page = 0
let run = 0
const pageSize = 80
const pageCount = 25
const stages = ["Read configuration", "Compile main.ts", "Package views", "Prepare icons", "Write bundle"]
function loadPage(): void {
  loaded = true
  const rows = new Array<string>()
  for (let i = 0; i < pageSize; i++) {
    const index = page * pageSize + i
    const id = (index + 1).toString()
    const elapsed = 12 + (index * 7 + run * 37) % 180
    rows.push(id + "\t#" + id + "    " + stages[index % stages.length] + "    " + elapsed.toString() + " ms")
  }
  text("events", rows.join("\n"))
  signal("emptyLog", 0)
  text("eventCount", "2,000 simulated events")
  text("detail", "Select a build event")
  text("position", (page + 1).toString() + " of " + pageCount.toString())
  signal("atStart", page == 0 ? 1 : 0)
  signal("atEnd", page == pageCount - 1 ? 1 : 0)
}
// A downward pull and the keyboard-accessible button share this action.
export function refreshEvents(): void {
  run++
  if (page < 0) page = 0
  loadPage()
  text("detail", "Run " + (run + 1).toString() + " · Updated timings")
}
export function previousPage(): void { if (page > 0) { page--; loadPage() } }
export function nextPage(): void { if (page >= 0 && page < pageCount - 1) { page++; loadPage() } }
export function openLogActions(): void { signal("sheetHidden", 0) }
export function closeLogActions(): void { signal("sheetHidden", 1) }
export function firstPage(): void {
  if (page <= 0) return
  page = 0
  loadPage()
  closeLogActions()
}
export function lastPage(): void {
  if (page < 0 || page == pageCount - 1) return
  page = pageCount - 1
  loadPage()
  closeLogActions()
}
export function clearLog(): void {
  if (page < 0) return
  page = -1
  text("events", "")
  text("position", "0 of 0")
  text("eventCount", "No events")
  text("detail", "Refresh to generate a new log")
  signal("emptyLog", 1)
  signal("atStart", 1)
  signal("atEnd", 1)
  closeLogActions()
}
export function inspectEvent(): void {
  const index = I32.parseInt(value("eventsList")) - 1
  if (index >= 0 && index < pageCount * pageSize)
    text("detail", "Build " + (1 + index / stages.length).toString() + " · " + stages[index % stages.length])
}
