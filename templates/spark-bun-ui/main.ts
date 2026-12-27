import { window, size as windowSize, readTextFile, writeTextFile, value, setValue, signal, text } from "electrobun"

class Task {
  constructor(public label: string, public done: bool = false, public priority: string = "normal") {}
}

const perPage = 5
const rows: i32[] = []
let tasks: Task[] = []
let filter = 0, offset = 0, dark = false
let priority = "normal", level = "all"
let editing = -1
let draftPriority = "normal"
let removed: Task[] = []
let removedAt = 0

export function start(): void {
  window("Task Tracker")
  windowSize(640, 620)
  const saved = readTextFile("tasks.txt")
  if (saved !== null) {
    const lines = saved.split("\n")
    dark = lines[0] == "dark"
    for (let i = 1; i < lines.length; i++) {
      const line = lines[i]
      const space = line.indexOf(" ")
      if (space > 1 && line.length > space + 1)
        tasks.push(new Task(line.slice(space + 1), line.startsWith("+"), line.slice(1, space)))
    }
  }
  text("error", "")
  render()
}

// One line per task. Only the first space separates the flags from the label.
function save(list: Task[], night: bool): bool {
  const lines: string[] = [night ? "dark" : "light"]
  for (let i = 0; i < list.length; i++) {
    const task = list[i]
    lines.push((task.done ? "+" : "-") + task.priority + " " + task.label)
  }
  if (!writeTextFile("tasks.txt", lines.join("\n"))) {
    text("error", "Could not save. Check your local storage.")
    render()
    return false
  }
  text("error", "")
  tasks = list
  dark = night
  return true
}

function render(): void {
  rows.length = 0
  let remaining = 0, active = 0, finished = 0
  for (let i = 0; i < tasks.length; i++) {
    const task = tasks[i]
    if (!task.done) remaining++
    if (level != "all" && task.priority != level) continue
    if (task.done) finished++
    else active++
    if (!filter || (filter == 1 && !task.done) || (filter == 2 && task.done)) rows.push(i)
  }
  const pages = max(1, (rows.length + perPage - 1) / perPage)
  offset = min((pages - 1) * perPage, max(0, offset))
  signal("page", offset / perPage + 1)
  signal("pages", pages)
  signal("total", tasks.length)
  signal("remaining", remaining)
  signal("completed", tasks.length - remaining)
  signal("all", filter == 0 ? 1 : 0)
  signal("active", filter == 1 ? 1 : 0)
  signal("finished", filter == 2 ? 1 : 0)
  signal("activeCount", active)
  signal("doneCount", finished)
  signal("dark", dark ? 1 : 0)
  signal("editing", editing >= 0 ? 1 : 0)
  signal("canUndo", removed.length ? 1 : 0)
  text("priority", priority)
  text("level", level)
  text("themeLabel", dark ? "Use light theme" : "Use dark theme")
  text("action", editing >= 0 ? "Save" : "Add task")
  signal("populated", rows.length ? 1 : 0)
  text("emptyTitle", !tasks.length ? "A fresh page" : level != "all" ? "No matching tasks" :
    filter == 1 ? "All caught up" : "Nothing completed yet")
  text("emptyHint", !tasks.length ? "Type a task above and press Enter." : level != "all" ?
    "Try another priority or status." : filter == 1 ? "Every task is done." : "Check off a task to see it here.")

  for (let i = 0; i < perPage; i++) {
    const key = i.toString()
    const index = offset + i < rows.length ? rows[offset + i] : -1
    const task = index >= 0 ? tasks[index] : null
    signal("hidden" + key, task ? 0 : 1)
    signal("done" + key, task && task.done ? 1 : 0)
    signal("selected" + key, task && index == editing ? 1 : 0)
    text("priority" + key, task ? task.priority : "")
    text("title" + key, task ? task.label : "")
  }
}

export function choosePriority(): void {
  priority = value("priority")
  text("priority", priority)
}

export function filterPriority(): void {
  level = value("level")
  offset = 0
  render()
}

function resetDraft(): void {
  if (editing >= 0) priority = draftPriority
  editing = -1
  setValue("draft", "")
  text("error", "")
}

export function cancel(): void {
  resetDraft()
  render()
}

export function add(): void {
  const draft = value("draft").replaceAll("\n", " ").replaceAll("\r", " ").trim()
  if (!draft.length || draft.length > 1024) {
    text("error", draft.length ? "Use up to 1,024 characters." : "Enter a task first.")
    return
  }
  const list = tasks.slice()
  const rank = value("priority")
  const task = new Task(draft, editing >= 0 && tasks[editing].done, rank.length ? rank : "normal")
  if (editing == -1) list.push(task)
  else list[editing] = task
  if (!save(list, dark)) return
  removed = []
  if (editing == -1 || (level != "all" && task.priority != level)) {
    offset = (editing >= 0 ? editing : tasks.length - 1) / perPage * perPage
    filter = 0
    level = "all"
  }
  resetDraft()
  render()
}

function show(status: i32): void { offset = 0; filter = status; render() }
export function showAll(): void { show(0) }
export function showActive(): void { show(1) }
export function showFinished(): void { show(2) }
export function theme(): void { if (save(tasks, !dark)) render() }
export function next(): void { offset += perPage; render() }
export function previous(): void { offset -= perPage; render() }

function discard(list: Task[]): void {
  const before = tasks
  if (save(list, dark)) {
    removed = before
    removedAt = offset
    render()
  }
}

export function clear(): void {
  if (editing >= 0) return
  const list: Task[] = []
  for (let i = 0; i < tasks.length; i++) if (!tasks[i].done) list.push(tasks[i])
  if (list.length != tasks.length) discard(list)
}

export function undo(): void {
  if (editing >= 0 || !removed.length || !save(removed, dark)) return
  offset = removedAt
  removed = []
  render()
}

function edit(row: i32): void {
  if (editing >= 0 || offset + row >= rows.length) return
  if (value("draft").length) {
    text("error", "Add or clear your draft before editing.")
    return
  }
  editing = rows[offset + row]
  draftPriority = priority
  priority = tasks[editing].priority
  setValue("draft", tasks[editing].label)
  text("error", "")
  render()
}

function change(row: i32, remove: bool): void {
  if (editing >= 0 || offset + row >= rows.length) return
  const i = rows[offset + row]
  const list = tasks.slice()
  if (remove) {
    list.splice(i, 1)
    discard(list)
  } else {
    const task = list[i]
    list[i] = new Task(task.label, !task.done, task.priority)
    if (save(list, dark)) {
      removed = []
      render()
    }
  }
}

export function edit0(): void { edit(0) }
export function toggle0(): void { change(0, false) }
export function remove0(): void { change(0, true) }
export function edit1(): void { edit(1) }
export function toggle1(): void { change(1, false) }
export function remove1(): void { change(1, true) }
export function edit2(): void { edit(2) }
export function toggle2(): void { change(2, false) }
export function remove2(): void { change(2, true) }
export function edit3(): void { edit(3) }
export function toggle3(): void { change(3, false) }
export function remove3(): void { change(3, true) }
export function edit4(): void { edit(4) }
export function toggle4(): void { change(4, false) }
export function remove4(): void { change(4, true) }
