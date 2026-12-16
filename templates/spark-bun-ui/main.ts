import { window, size as windowSize, value, setValue, signal, text } from "electrobun"

class Task {
  constructor(public label: string, public done: bool = false, public priority: string = "normal") {}
}
const tasks: Task[] = [
  new Task("Read the Electrobun UI guide", true),
  new Task("Style it with plain CSS", false, "high"),
  new Task("Ship a GPU-rendered app"),
]
const rows: i32[] = []
const perPage = 5
let filter = 0, offset = 0, dark = false
export function start(): void {
  window("Task Tracker")
  windowSize(640, 620)
  render()
}

function render(): void {
  rows.length = 0
  let remaining = 0
  for (let i = 0; i < tasks.length; i++) {
    const done = tasks[i].done
    if (!done) remaining++
    if (!filter || (filter == 1 && !done) || (filter == 2 && done)) rows.push(i)
  }
  const pages = max(1,(rows.length + perPage-1)/perPage)
  offset = min((pages-1)*perPage,max(0,offset))
  signal("single",pages == 1 ? 1 : 0)
  signal("populated",rows.length > 0 ? 1 : 0)
  signal("page",offset/perPage+1)
  signal("pages",pages)
  signal("remaining",remaining)
  signal("all",filter == 0 ? 1 : 0)
  signal("active",filter == 1 ? 1 : 0)
  signal("finished",filter == 2 ? 1 : 0)
  signal("dark",dark ? 1 : 0)
  for (let i = 0; i < perPage; i++) {
    const suffix = i.toString()
    const task = offset+i < rows.length ? tasks[rows[offset+i]] : null
    signal("hidden"+suffix,task ? 0 : 1)
    signal("done"+suffix,task && task.done ? 1 : 0)
    signal("normal"+suffix,task && task.priority=="normal" ? 1 : 0)
    signal("high"+suffix,task && task.priority=="high" ? 1 : 0)
    text("priority"+suffix,task ? task.priority : "")
    text("title"+suffix,task ? task.label : "")
  }
}

export function add(): void {
  const draft = value("draft").trim()
  if (!draft.length || draft.length > 1024) return
  const priority = value("priority")
  tasks.push(new Task(draft, false, priority.length ? priority : "normal"))
  offset = (tasks.length-1)/perPage*perPage
  setValue("draft","")
  filter = 0
  render()
}

export function showAll(): void { offset = 0; filter = 0; render() }
export function showActive(): void { offset = 0; filter = 1; render() }
export function showFinished(): void { offset = 0; filter = 2; render() }
export function theme(): void { dark = !dark; render() }
export function next(): void { offset += perPage; render() }
export function previous(): void { offset -= perPage; render() }

export function clear(): void {
  for (let i = tasks.length-1; i >= 0; i--) if (tasks[i].done) tasks.splice(i,1)
  render()
}

function edit(row: i32, remove: bool): void {
  if (offset+row >= rows.length) return
  const i = rows[offset+row]
  if (remove) tasks.splice(i,1)
  else tasks[i].done = !tasks[i].done
  render()
}

export function toggle0(): void { edit(0,false) }
export function remove0(): void { edit(0,true) }
export function toggle1(): void { edit(1,false) }
export function remove1(): void { edit(1,true) }
export function toggle2(): void { edit(2,false) }
export function remove2(): void { edit(2,true) }
export function toggle3(): void { edit(3,false) }
export function remove3(): void { edit(3,true) }
export function toggle4(): void { edit(4,false) }
export function remove4(): void { edit(4,true) }
