import { dependency } from "./dependency.mjs?fixture=dependency#suffix";

const report = new URLSearchParams(location.search).get("report");
if (report) {
  await fetch(report, {
    method: "POST",
    body: JSON.stringify({ classic: window.cefClassicScript, module: "module-executed", dependency, href: location.href }),
  });
}
