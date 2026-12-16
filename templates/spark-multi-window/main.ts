import { window, size as windowSize, openWindow, closeWindow } from "electrobun"

export function start(): void {
  window("Window Studio")
  windowSize(700, 600)
}
export function first(): void { openWindow("Canvas", "views://mainview/canvas.html") }
export function second(): void { openWindow("Inspector", "views://mainview/inspector.html") }
export function closeFirst(): void { closeWindow("Canvas") }
export function closeSecond(): void { closeWindow("Inspector") }
