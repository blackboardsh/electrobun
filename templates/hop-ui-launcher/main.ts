import { window, tray, text, signal, value, applications, launchApplication, clipboardWriteText, size, transparent, alwaysOnTop, shortcut, show, hide } from "electrobun"

let apps: string[] = []
const matches: string[] = []
let answer = ""

export function start(): void {
  window("Quick Launch")
  tray("Show Quick Launch")
  size(620, 372)
  transparent(true)
  alwaysOnTop(true)
  shortcut("CommandOrControl+Shift+Space", "reveal")
  refresh()
}

export function reveal(): void { show() }
export function dismiss(): void { hide() }

export function refresh(): void {
  apps = applications()
  search()
}

// Explicit grammar with a bounded input length. No script evaluation.
class Calculator {
  pos: i32 = 0
  constructor(public source: string) {}

  take(token: string): bool {
    if (this.source.charAt(this.pos) != token) return false
    this.pos++
    return true
  }
  atom(): f64 {
    if (this.take("-")) return -this.atom()
    if (this.take("(")) {
      const x = this.sum()
      return this.take(")") ? x : NaN
    }
    const start = this.pos
    let dot = false
    while (this.pos < this.source.length) {
      const c = this.source.charAt(this.pos)
      if (c == "." && !dot) dot = true
      else if (c < "0" || c > "9") break
      this.pos++
    }
    return f64.parse(this.source.slice(start,this.pos))
  }
  term(): f64 {
    let x = this.atom()
    while (true) {
      if (this.take("*")) x *= this.atom()
      else if (this.take("/")) x /= this.atom()
      else return x
    }
    return NaN
  }
  sum(): f64 {
    let x = this.term()
    while (true) {
      if (this.take("+")) x += this.term()
      else if (this.take("-")) x -= this.term()
      else return x
    }
    return NaN
  }
}

function matchesQuery(query: string, title: string): bool {
  let j = 0
  for (let i = 0; i < title.length && j < query.length; i++)
    if (title.charAt(i) == query.charAt(j)) j++
  return j == query.length
}

export function search(): void {
  matches.length = 0
  answer = ""
  const query = value("query").trim().toLowerCase()
  if (query.length && query.length <= 128) {
    const calc = new Calculator(query.replaceAll(" ", ""))
    const n = calc.sum()
    if (calc.pos == calc.source.length && isFinite(n)) {
      answer = n.toString()
      matches.push("Copy " + answer)
    }
  }
  if (!matches.length) {
    for (let pass = 0; pass < 2; pass++) {
      for (let i = 0; i < apps.length && matches.length < 5; i++) {
        const title = apps[i].toLowerCase()
        if (pass == 0 ? title.startsWith(query) : !title.startsWith(query) && matchesQuery(query,title))
          matches.push(apps[i])
      }
    }
  }
  text("status", answer.length ? "Result" : matches.length ? "Applications" : "No matches")
  for (let i = 0; i < 5; i++) {
    const key = i.toString()
    signal("hidden"+key, i >= matches.length ? 1 : 0)
    text("label"+key, i < matches.length ? matches[i] : "")
  }
}

function choose(i: i32): void {
  if (i >= matches.length) return
  hide()
  if (answer.length) clipboardWriteText(answer)
  else launchApplication(matches[i])
}
export function open0(): void { choose(0) }
export function open1(): void { choose(1) }
export function open2(): void { choose(2) }
export function open3(): void { choose(3) }
export function open4(): void { choose(4) }
