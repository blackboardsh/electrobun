// Exercise the instance registry alongside the original tray-only API.
import { Tray, tray, getWindowFrame, setTimeout, quit } from "electrobun"

let one!: Tray
let two!: Tray

export function start(): void {
  tray("Kitchen")
  one = new Tray("A", "clicked")
  two = new Tray("B", "clicked")
  if (!one.exists() || !two.exists() || one.id == two.id) unreachable()
  if (new Tray("Invalid", "", "../icon.png").exists()) unreachable()
  if (new Tray("Invalid", "", "", false, 0).exists()) unreachable()
  if (!one.setMenu('[{"label":"First","action":"inspect"}]')) unreachable()
  if (!two.setMenu('[{"label":"Second","action":"inspect"}]')) unreachable()
  if (one.setMenu('[{"action":42}]') || two.setMenu('null')) unreachable()
  if (one.setImage("missing.png") || two.setImage("../icon.png")) unreachable()
  if (!setTimeout("exercise", 40)) unreachable()
}

export function clicked(id: i32): void {
  if (id != one.id && id != two.id) unreachable()
}

export function exercise(): void {
  if (getWindowFrame()) unreachable()
  if (!one.hide() || !one.exists() || one.getBounds()) unreachable()
  if (!one.setTitle("C") || !one.show() || !two.exists()) unreachable()
  if (!two.setImage("alternate.png") && !two.setImage("alternate.ico")) unreachable()
  if (!two.setImage("") || !two.setTitle("D")) unreachable()
  if (!one.remove() || one.exists() || one.remove() || one.show()) unreachable()
  const replacement = new Tray("E")
  if (replacement.id == one.id || !replacement.exists() || !two.exists()) unreachable()
  if (!replacement.remove() || !two.remove()) unreachable()
  quit()
}
