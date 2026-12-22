import { window, size, text, signal, value, setValue } from "electrobun"

let seats = 2
let workshop = 0
let reminder = true

export function start(): void {
  window("Component Studio")
  size(900, 650)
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

export function controls(): void {
  signal("isControls", 1)
  signal("isWorkspace", 0)
}
export function workspace(): void {
  signal("isControls", 0)
  signal("isWorkspace", 1)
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
