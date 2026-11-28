import { BrowserWindow } from "electrobun/main";
import { hostedApp } from "../shared/hosted-app";

new BrowserWindow({
	title: hostedApp.title,
	url: "views://mainview/index.html",
	frame: { width: 1100, height: 760, x: 100, y: 100 },
	titleBarStyle: process.platform === "darwin" ? "hiddenInset" : "default",
});
