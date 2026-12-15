import { window, openWindow, closeWindow } from "electrobun"

export function start(): void { window("Window Studio") }
export function first(): void { openWindow("Canvas", "views://mainview/canvas.html") }
export function second(): void { openWindow("Inspector", "views://mainview/inspector.html") }
export function closeFirst(): void { closeWindow("Canvas") }
export function closeSecond(): void { closeWindow("Inspector") }
