// Actions custom shell: preserve normal Bash/PowerShell behavior, and run
// Namespace Windows GUI commands in its existing interactive user desktop.
import { spawn } from "node:child_process";
import { readFileSync, writeFileSync, unlinkSync } from "node:fs";
import { fileURLToPath } from "node:url";

const [script, timeout = "18000"] = process.argv.slice(2);
if (!script || !/^\d+$/.test(timeout)) throw new Error("Expected script path and timeout in seconds");
const windows = process.platform === "win32";
let executable = "bash";
let args = ["--noprofile", "--norc", "-eo", "pipefail", script];
let powershellScript;
if (windows) {
  // A custom shell receives an extensionless Actions script. Give PowerShell
  // its required extension and the same error/exit handling as the stock shell.
  powershellScript = `${script}.ps1`;
  writeFileSync(powershellScript, "$ErrorActionPreference = 'Stop'\n" +
    readFileSync(script, "utf8") + "\nif (Test-Path variable:LASTEXITCODE) { exit $LASTEXITCODE }\n");
  executable = "pwsh";
  args = ["-NoLogo", "-NoProfile", "-File", powershellScript];
  if (process.env.ELECTROBUN_WINDOWS_DESKTOP_BRIDGE === "1") {
    args = ["-NoLogo", "-NoProfile", "-File",
      fileURLToPath(new URL("./namespace-windows/invoke-interactive.ps1", import.meta.url)),
      "-CommandFile", powershellScript, "-TimeoutSeconds", timeout];
  }
}

const child = spawn(executable, args, { stdio: "inherit" });
const forward = signal => { if (child.exitCode === null) child.kill(signal); };
const onInt = () => forward("SIGINT");
const onTerm = () => forward("SIGTERM");
process.on("SIGINT", onInt);
process.on("SIGTERM", onTerm);
try {
  const result = await new Promise((resolve, reject) => {
    child.once("error", reject);
    child.once("exit", (code, signal) => resolve({ code, signal }));
  });
  process.exitCode = result.code ?? (result.signal === "SIGINT" ? 130 : result.signal === "SIGTERM" ? 143 : 1);
} finally {
  process.off("SIGINT", onInt);
  process.off("SIGTERM", onTerm);
  if (powershellScript) unlinkSync(powershellScript);
}
