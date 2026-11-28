import type { WebviewTagElement } from "electrobun/view";
import { hostedApp, navigationRulesFor } from "../shared/hosted-app";

const status = document.getElementById("status")!;
document.title = hostedApp.title;
document.getElementById("app-title")!.textContent = hostedApp.title;
document.getElementById("origin")!.textContent = new URL(hostedApp.url).origin;

const content = document.createElement("electrobun-webview") as WebviewTagElement;
// Apply isolation and navigation restrictions before attaching the native view.
content.setAttribute("sandbox", "");
content.setAttribute("partition", hostedApp.partition);
content.setAttribute("navigation-rules", JSON.stringify(
	navigationRulesFor(hostedApp.url, hostedApp.additionalOrigins),
));
content.setAttribute("src", hostedApp.url);
content.addEventListener("load-finished", () => { status.textContent = ""; });
content.addEventListener("new-window-open", () => {
	status.textContent = "This link requested another window and was not opened.";
});
document.getElementById("content")!.appendChild(content);

document.getElementById("back")!.addEventListener("click", () => content.goBack());
document.getElementById("reload")!.addEventListener("click", () => content.reload());
document.getElementById("home")!.addEventListener("click", () => { content.src = hostedApp.url; });
