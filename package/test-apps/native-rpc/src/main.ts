import { BrowserView, BrowserWindow, BuildConfig, Utils } from "electrobun/main";
import { CString, dlopen, suffix } from "bun:ffi";
import { existsSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { BURST_COUNT, LARGE_PAYLOAD, type NativeRPC } from "./schema";

const resultPath = process.env.ELECTROBUN_NATIVE_RPC_RESULT!;
const finishPath = `${resultPath}.finish`;
const pdfPath = process.env.ELECTROBUN_NATIVE_RPC_CEF_PDF;
const renderer = process.env.ELECTROBUN_NATIVE_RPC_RENDERER as "native" | "cef";
const core = dlopen(join(process.cwd(), process.platform === "win32" ? "ElectrobunCore.dll" : `libElectrobunCore.${suffix}`), {
  getHostTransportDebugJSON: { args: [], returns: "ptr" },
  freeCoreString: { args: ["ptr"], returns: "void" },
});
let failed = false;
let generation = 0;
let win: BrowserWindow;
const completed: number[] = [];
let received: number[] = [];

function check(condition: unknown, message: string): asserts condition {
  if (!condition) throw new Error(message);
}
function writeResult(value: unknown) {
  writeFileSync(`${resultPath}.partial`, JSON.stringify(value));
  renameSync(`${resultPath}.partial`, resultPath);
}
function fail(error: unknown) {
  if (failed) return;
  failed = true;
  const message = error instanceof Error ? `${error.message}\n${error.stack ?? ""}` : String(error);
  writeResult({ ok: false, message, completed });
  console.error(message);
  Utils.quit(1);
}
function diagnostics() {
  const value = core.symbols.getHostTransportDebugJSON();
  check(value, "Core transport diagnostics are unavailable");
  try { return JSON.parse(new CString(value).toString()); }
  finally { core.symbols.freeCoreString(value); }
}
function assertNativeOnly() {
  const debug = diagnostics();
  check(debug.socketListenerStarted === false, "Native RPC opened a socket listener");
  check(debug.socketPort === 0, "Native RPC advertised a socket port");
  check(debug.connections === 0, "Native RPC accepted a socket connection");
  return debug;
}
async function expectFailure(action: () => Promise<unknown>, expected: string) {
  try { await action(); }
  catch (error) {
    check(String(error).includes(expected), `Unexpected RPC error: ${error}`);
    return;
  }
  throw new Error("RPC error resolved successfully");
}

async function exportRecreatedPage(path: string) {
  const view = win.webview;
  check(renderer === "cef" && view.renderer === "cef" && BuildConfig.getSync().availableRenderers.includes("cef"),
    "Expected a bundled CEF view");
  // The Linux backend offers PDF only on a mapped, windowed CEF child.
  // RPC readiness can precede the X11 map event on a cold desktop.
  let caps = view.getOutputCapabilities();
  const deadline = Date.now() + 3000;
  while (caps === null && Date.now() < deadline) {
    await new Promise(resolve => setTimeout(resolve, 25));
    caps = view.getOutputCapabilities();
  }
  check(caps?.pdf && caps.pdfPageSettings, `Missing CEF PDF capabilities: ${JSON.stringify(caps)}`);
  const output = await view.exportPDF({
    path,
    page: { width: 360, height: 504, marginTop: 18, marginRight: 18, marginBottom: 18, marginLeft: 18 },
  });
  check(output.status === "ok" && output.path === path, `Unexpected exportPDF result: ${JSON.stringify(output)}`);
  check(existsSync(path), "exportPDF resolved before publication");
}

function createRPC() {
const rpc = BrowserView.defineRPC<NativeRPC>({
  maxRequestTime: 20_000,
  handlers: {
    requests: {
      echo: value => value,
      fail: () => { throw new Error("expected host failure"); },
      hostChecks: async ({ generation: current }) => {
        check(current === generation, "Wrong page generation for host checks");
        check(received.length === BURST_COUNT && received.every((value, index) => value === index), "Browser message burst lost, reordered, or duplicated packets");
        check(await rpc.proxy.request.echo(LARGE_PAYLOAD) === LARGE_PAYLOAD, "Host-to-browser Unicode payload changed");
        await expectFailure(() => rpc.proxy.request.fail(), "expected browser failure");
        for (let index = 0; index < BURST_COUNT; index++) await rpc.proxy.send.burst({ generation, index });
        const burst = await rpc.proxy.request.burstSummary();
        check(burst.length === BURST_COUNT && burst.every((value, index) => value === index), "Host message burst lost, reordered, or duplicated packets");
        assertNativeOnly();
        return true;
      },
      complete: ({ generation: current, queued, socketAttempts }) => {
        check(current === generation && queued === 1 && socketAttempts === 0, "Page lifecycle/native queue assertions failed");
        completed.push(current);
        setTimeout(async () => {
          try {
            if (current === 0) {
              generation = 1;
              received = [];
              win.webview.loadURL("views://main/index.html?generation=1");
            } else if (current === 1) {
              win.close();
              generation = 2;
              received = [];
              createWindow();
            } else {
              if (pdfPath) await exportRecreatedPage(pdfPath);
              const debug = assertNativeOnly();
              writeResult({ ok: true, pid: process.pid, renderer, completed, debug });
              const finish = setInterval(() => {
                if (!existsSync(finishPath)) return;
                clearInterval(finish);
                Utils.quit(0);
              }, 50);
            }
          } catch (error) { fail(error); }
        }, 100);
        return true;
      },
    },
    messages: {
      beforeClient: ({ generation: current }) => {
        if (current !== generation) { fail(new Error("Stale page sent an initialization packet")); return; }
        // The page deliberately has not constructed Electroview yet. The
        // production preload must retain this packet until its handler exists.
        void rpc.proxy.send.queued({ generation });
      },
      burst: ({ generation: current, index }) => {
        if (current !== generation) { fail(new Error("Stale page sent a burst packet")); return; }
        received.push(index);
      },
      failed: ({ message }) => fail(new Error(message)),
    },
  },
});
return rpc;
}
function createWindow() {
  win = new BrowserWindow({
    // RPC transports belong to one view. Closing an earlier view retires its
    // transport asynchronously, so a recreated view needs a fresh RPC object.
    title: "Native RPC regression", renderer, rpc: createRPC(),
    url: `views://main/index.html?generation=${generation}${pdfPath && generation === 2 ? "&sdkpdf=1" : ""}`,
    frame: { x: 100, y: 100, width: 400, height: 240 },
  });
}

process.on("uncaughtException", fail);
process.on("unhandledRejection", fail);
setTimeout(() => fail(new Error("Native RPC fixture exceeded its 90 second deadline")), 90_000);
try {
  check(BuildConfig.getSync().runtime?.rpcTransport === "native", "Built fixture lost runtime.rpcTransport");
  createWindow();
} catch (error) { fail(error); }
