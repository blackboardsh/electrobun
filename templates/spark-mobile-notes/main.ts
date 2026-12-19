import { readTextFile, writeTextFile, setValue, shareText, signal, text, value, window } from "electrobun"

let notes = new Array<string>()
let page = 0
let selected = -1
let dark = false
let undo = ""
let undoIndex = -1
const rows = 3

export function start(): void {
  window("Pocket Notes")
  text("status", "On this device")
  const saved = readTextFile("notes.txt")
  if (saved !== null && saved.length) notes = saved.split("\n")
  dark = readTextFile("appearance.txt") == "night"
  render()
}

function render(): void {
  const pages = max(1, (notes.length + rows - 1) / rows)
  page = min(page, pages - 1)
  signal("night", dark ? 1 : 0)
  signal("empty", notes.length ? 0 : 1)
  signal("editing", selected < 0 ? 0 : 1)
  signal("canUndo", undoIndex < 0 ? 0 : 1)
  signal("single", pages == 1 ? 1 : 0)
  text("mode", dark ? "Light" : "Dark")
  text("action", selected < 0 ? "Add" : "Save")
  text("total", notes.length.toString() + (notes.length == 1 ? " note" : " notes"))
  text("position", (page + 1).toString() + " / " + pages.toString())
  for (let i = 0; i < rows; i++) {
    const key = i.toString()
    const idx = page * rows + i
    const note = idx < notes.length ? notes[idx] : ""
    text("note" + key, note.length > 52 ? note.slice(0,49) + "..." : note)
    signal("hide" + key, note.length ? 0 : 1)
  }
}

function store(next: string[]): bool {
  if (!writeTextFile("notes.txt", next.join("\n"))) {
    text("status","Could not save. Free up storage.")
    return false
  }
  notes = next
  text("status","Saved on this device")
  selected = -1
  setValue("draft","")
  return true
}

export function save(): void {
  const note = value("draft").trim().split("\n").join(" ")
  if (!note.length || note.length > 280) {
    text("status","Write a note of up to 280 characters.")
    return
  }
  const next = notes.slice()
  const fresh = selected < 0
  if (fresh) next.unshift(note)
  else next[selected] = note
  if (!store(next)) return
  if (fresh) page = 0
  undoIndex = -1
  render()
}

function edit(row: i32): void {
  if (value("draft").length) {
    text("status","Save or clear the current note first.")
    return
  }
  selected = page * rows + row
  if (selected >= notes.length) { selected = -1; return }
  setValue("draft", notes[selected])
  text("status","Editing note")
  render()
}
export function edit0(): void { edit(0) }
export function edit1(): void { edit(1) }
export function edit2(): void { edit(2) }
export function cancel(): void {
  selected = -1
  setValue("draft","")
  text("status","")
  render()
}
export function remove(): void {
  if (selected < 0) return
  const idx = selected
  const next = notes.slice()
  const removed = next.splice(idx,1)[0]
  if (!store(next)) return
  undo = removed
  undoIndex = idx
  text("status","Note removed")
  render()
}
export function restore(): void {
  if (undoIndex < 0 || value("draft").length) return
  const next = notes.slice(0,undoIndex)
  next.push(undo)
  if (!store(next.concat(notes.slice(undoIndex)))) return
  page = undoIndex / rows
  undoIndex = -1
  render()
}
export function share(): void {
  const note = value("draft").trim()
  if (note.length && note.length <= 280) shareText(note)
}
export function theme(): void {
  dark = !dark
  writeTextFile("appearance.txt", dark ? "night" : "day")
  render()
}
export function prev(): void { page = max(0,page - 1); render() }
export function nextPage(): void { page++; render() }
