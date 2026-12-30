import { BrowserWindow } from "electrobun/main";

// Create the main application window
new BrowserWindow({
	title: "Hello Electrobun!",
	url: "views://mainview/index.html",
	frame: {
		width: 800,
		height: 800,
		x: 200,
		y: 200,
	},
});

console.log("Hello Electrobun app started!");
