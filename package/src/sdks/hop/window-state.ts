// Optional guest helper, imported from "electrobun/window-state". Apps own
// storage and decide when a window has settled enough to record its frame.
import { BrowserWindow, Display, Rect, bestDisplay } from "./index"
import { JsonKind, JsonValue, parseJson, stringifyJson } from "./json"

export enum WindowMode { Normal, Maximized, Minimized, Fullscreen }
export class WindowPlacement {
  constructor(public frame: Rect, public maximized: bool) {}
  // Apply to a newly created normal window. Keep defaults if the frame
  // exceeds Spark's supported integer size range or cannot be queued.
  apply(window: BrowserWindow): bool {
    const r = this.frame
    const x = Math.ceil(r.x), y = Math.ceil(r.y)
    if (x < -2147483648 || x > 2147483647 || y < -2147483648 || y > 2147483647 ||
        !valid(r) || r.width > 8192 || r.height > 8192) return false
    if (!window.setFrame(i32(x), i32(y), i32(Math.floor(r.width)), i32(Math.floor(r.height)))) return false
    if (this.maximized) window.maximize()
    return true
  }
}

function valid(r: Rect): bool {
  return isFinite(r.x) && isFinite(r.y) && r.width >= 1 && r.height >= 1 &&
    isFinite(r.x + r.width) && isFinite(r.y + r.height)
}
function copy(r: Rect): Rect { return new Rect(r.x, r.y, r.width, r.height) }

export class WindowState {
  private constructor(public readonly label: string, public normalBounds: Rect, public maximized: bool) {}
  static create(label: string, normal: Rect): WindowState | null {
    if (!label.length || label.includes("\0") || String.UTF8.byteLength(label) > 256 || !valid(normal)) return null
    return new WindowState(label, copy(normal), false)
  }
  observe(mode: WindowMode, frame: Rect): bool {
    if (mode == WindowMode.Normal) {
      if (!valid(frame)) return false
      this.normalBounds = copy(frame)
      this.maximized = false
    } else if (mode == WindowMode.Maximized) this.maximized = true
    else if (mode != WindowMode.Minimized && mode != WindowMode.Fullscreen) return false
    return true
  }
  encode(): string {
    const r = this.normalBounds
    if (!valid(r)) return ""
    const bounds = JsonValue.object()
      .set("x", JsonValue.fromNumber(r.x)).set("y", JsonValue.fromNumber(r.y))
      .set("width", JsonValue.fromNumber(r.width)).set("height", JsonValue.fromNumber(r.height))
    return stringifyJson(JsonValue.object()
      .set("schemaVersion", JsonValue.fromNumber(1)).set("label", JsonValue.fromString(this.label))
      .set("normalBounds", bounds).set("maximized", JsonValue.fromBool(this.maximized)))
  }
  static decode(label: string, json: string): WindowState | null {
    if (json.length > 4096 || String.UTF8.byteLength(json) > 4096) return null
    const doc = parseJson(json)
    if (!doc || doc.get("schemaVersion").integer() != 1 || doc.get("label").asString() != label) return null
    const flag = doc.get("maximized")
    if (flag.kind != JsonKind.True && flag.kind != JsonKind.False) return null
    const b = doc.get("normalBounds")
    const state = WindowState.create(label, new Rect(b.get("x").asNumber(NaN), b.get("y").asNumber(NaN),
      b.get("width").asNumber(NaN), b.get("height").asNumber(NaN)))
    if (state) state.maximized = flag.asBool()
    return state
  }
  fit(area: Rect): WindowPlacement | null {
    const r = this.normalBounds
    if (!valid(r) || !valid(area)) return null
    const w = Math.min(area.width, r.width), h = Math.min(area.height, r.height)
    return new WindowPlacement(new Rect(
      Math.max(area.x, Math.min(r.x, area.x + (area.width - w))),
      Math.max(area.y, Math.min(r.y, area.y + (area.height - h))), w, h), this.maximized)
  }
  restore(displays: Display[]): WindowPlacement | null {
    const display = bestDisplay(displays, this.normalBounds)
    return display ? this.fit(display.workArea) : null
  }
}
