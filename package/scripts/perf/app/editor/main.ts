import { window, size, setTitle, text } from "electrobun"

// The SDK value() helper has an 8 KiB buffer. Reuse one large enough for
// the full ASCII document including the initial edit and 20 timed edits.
@external("hop", "readValue")
declare function readValue(id: string, ptr: usize, capacity: i32): i32

const original = 122890
const caret = 60890
const bytes = new Uint8Array(original + 21)
let count = 0

export function start(): void {
  window("Spark probe 0")
  size(1280, 720)
  text("openBrace", "{")
}

export function edited(): void {
  count++
  const length = readValue("code", bytes.dataStart, bytes.length)
  let ok = length == original + count && bytes[caret - 1] == 10
  for (let i = 0; i < count && ok; i++) {
    ok = bytes[caret + i] == 120 // x
  }
  const marker = "const entry_1000 = "
  for (let i = 0; i < marker.length && ok; i++) {
    ok = bytes[caret + count + i] == marker.charCodeAt(i)
  }
  setTitle(ok ? "Spark probe " + count.toString() : "Spark edit mismatch")
}
