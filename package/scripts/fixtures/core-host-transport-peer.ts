import { CString, dlopen, ptr } from "bun:ffi";
import { createInterface } from "node:readline";
import { Socket } from "node:net";
import { fstatSync } from "node:fs";

// Runs in its own process, like each Desktop host. The test-only library adds
// registration for a synthetic webview; listener, AES, framing, and queue code
// are the real native core. No window or native UI wrapper is needed.
const library = dlopen(process.argv[2]!, {
  configureWebviewRuntime: { args: ["u32", "cstring", "cstring"], returns: "bool" },
  testInstallTransportWebview: { args: ["u32", "u8"], returns: "bool" },
  testHostTransportPort: { args: [], returns: "u32" },
  testHostTransportPreload: { args: ["u32"], returns: "ptr" },
  popNextQueuedHostMessage: { args: ["ptr"], returns: "ptr" },
  getHostTransportDebugJSON: { args: [], returns: "ptr" },
  freeCoreString: { args: ["ptr"], returns: "void" },
  getHostMessageWakeupReadFD: { args: [], returns: "int" },
  duplicateHostMessageWakeupReadFD: { args: [], returns: "int" },
});
const core = library.symbols;
const emptyPreload = Buffer.from("\0");
const started = core.configureWebviewRuntime(Number(process.argv[4] || 0), ptr(emptyPreload), ptr(emptyPreload));
if (!started) {
  process.stdout.write(`${JSON.stringify({ started: false })}\n`);
  process.exit(0);
}
if (!core.testInstallTransportWebview(2, Number(process.argv[3]))) {
  throw new Error("Failed to register the test webview");
}
const messages: unknown[] = [];
let wakeups = 0;
let watcher: Socket | undefined;
function drain() {
  const webviewId = new Uint32Array(1);
  while (true) {
    const payload = core.popNextQueuedHostMessage(ptr(webviewId));
    if (!payload) break;
    try {
      messages.push({ webviewId: webviewId[0], message: JSON.parse(new CString(payload).toString()) });
    } finally {
      core.freeCoreString(payload);
    }
  }
}
if (process.argv[5] === "readiness" && process.platform !== "win32") {
  watcher = new Socket({ fd: core.duplicateHostMessageWakeupReadFD(), readable: true, writable: false });
  watcher.on("data", () => { wakeups++; drain(); });
  watcher.on("error", error => { throw error; });
}
const preload = core.testHostTransportPreload(2);
if (!preload) throw new Error("Missing synthetic webview preload");
let token: string;
try {
  const script = new CString(preload).toString();
  const match = script.match(/__electrobunHostSocketToken = "([a-f0-9]{64})"/);
  if (!match) throw new Error("Preload must include the independent transport token");
  token = match[1]!;
} finally {
  core.freeCoreString(preload);
}
process.stdout.write(`${JSON.stringify({ started: true, port: core.testHostTransportPort(), token })}\n`);

for await (const line of createInterface({ input: process.stdin })) {
  const command = JSON.parse(line);
  if (command.type === "stop") process.exit(0);
  if (command.type !== "drain") throw new Error("Unknown fixture command");
  if (command.closeWatcher && watcher) {
    await new Promise<void>(resolve => { watcher!.once("close", resolve); watcher!.destroy(); });
    fstatSync(core.getHostMessageWakeupReadFD());
  }
  if (!watcher || watcher.destroyed) drain();
  const diagnostics = core.getHostTransportDebugJSON();
  try {
    const debug = diagnostics ? JSON.parse(new CString(diagnostics).toString()) : null;
    process.stdout.write(`${JSON.stringify({ id: command.id, messages, debug, wakeups })}\n`);
    messages.length = 0;
  } finally {
    if (diagnostics) core.freeCoreString(diagnostics);
  }
}
process.exit(0);
