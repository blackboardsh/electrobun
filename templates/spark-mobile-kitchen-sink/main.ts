import {
  window, text, value, setValue, readTextFile, writeTextFile, removeFile,
  shareText, httpRequest, httpStatus, httpRelease,
} from "electrobun"

let resumes = 0
let pending = 0
const filename = "example.txt"

export function start(): void {
  window("Spark Lab")
  text("state", "Active")
  text("network", "Ready")
  load()
}
export function onSuspend(): void { text("state","Suspended") }
export function onResume(): void {
  resumes++
  text("state","Resumed " + resumes.toString())
}
export function save(): void {
  text("storage", writeTextFile(filename, value("message")) ? "Saved" : "Failed")
}
export function load(): void {
  const saved = readTextFile(filename)
  setValue("message", saved === null ? "Hello from Spark" : saved)
  text("storage", saved === null ? "No file" : "Loaded")
}
export function clearFile(): void {
  removeFile(filename)
  setValue("message","")
  text("storage","No file")
}
export function share(): void { shareText(value("message")) }
export function request(): void {
  if (pending) return
  pending = httpRequest("GET", "https://registry.npmjs.org/electrobun/latest", "result")
  text("network", pending ? "Loading..." : "Unavailable")
}
export function result(id: i32): void {
  const status = httpStatus(id)
  text("network", status > 0 ? "HTTP " + status.toString() : "Unavailable")
  httpRelease(id)
  pending = 0
}
