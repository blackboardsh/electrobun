import { tray, trayItem, openExternal } from "electrobun"

// Omit window() to run only in the system tray. The host supplies Quit.
export function start(): void {
  tray("Tray App")
  trayItem("Electrobun Docs", "docs")
  trayItem("Colab", "colab")
  trayItem("Electrobun Github", "github")
}

export function docs(): void { openExternal("https://electrobun.dev") }
export function colab(): void { openExternal("https://blackboard.sh/colab/") }
export function github(): void { openExternal("https://github.com/blackboardsh/electrobun") }
