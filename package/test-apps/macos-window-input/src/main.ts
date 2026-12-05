import { BrowserWindow, Screen, Utils } from "electrobun/main";
import { dlopen } from "bun:ffi";
import { writeFileSync } from "node:fs";

const observerPath = process.env.ELECTROBUN_WINDOW_GEOMETRY_OBSERVER;
const geometry = observerPath ? dlopen(observerPath, {
  electrobunGeometrySnapshotWithPeer: { args: ["ptr", "ptr", "ptr"], returns: "cstring" },
}) : undefined;
const readyPath = process.env.ELECTROBUN_WINDOW_INPUT_READY_FILE;
if (!readyPath) throw new Error("ELECTROBUN_WINDOW_INPUT_READY_FILE is required");
// Pointer tests need space for the entire drag path and a separate focus peer.
// Keep the display-transition fixture's fixed geometry unchanged.
const workArea = Screen.getPrimaryDisplay().workArea;
const pointerLayout = process.env.ELECTROBUN_WINDOW_INPUT_AUTOMATION_LAYOUT === "1";
if (pointerLayout && (workArea.width < 660 || workArea.height < 380))
  throw new Error("The pointer fixture needs a desktop work area of at least 660×380");
const initialFrame = pointerLayout ? {
  x: workArea.x + 100, y: workArea.y + 60,
  width: Math.min(420, workArea.width - 400), height: Math.min(300, workArea.height - 200),
} : { x: 200, y: 200, width: 600, height: 400 };
const peerFrame = pointerLayout ? {
  x: workArea.x + workArea.width - 140, y: workArea.y + workArea.height - 120,
  width: 120, height: 100,
} : { x: 1000, y: 200, width: 300, height: 200 };
const events: Array<Record<string, unknown>> = [];
let ready = false;
let focused = false;
let viewport: Record<string, unknown> | undefined;
const moves: Array<Record<string, unknown>> = [];
const resizes: Array<Record<string, unknown>> = [];
// Keep SDK callbacks independently of DOM events, which /reset intentionally
// clears. Do not call native getters from callbacks or change their ordering.
const focusTimeline: Array<Record<string, unknown>> = [];
const focusTimelineLimit = 64;
let focusSequence = 0;
let peerFocused = false;
function recordFocus(window: "target" | "peer", type: "focus" | "blur", id: number) {
  focusTimeline.push({ sequence: ++focusSequence, timestamp: Date.now(),
    monotonicMs: performance.now(), window, type, id });
  if (focusTimeline.length > focusTimelineLimit) focusTimeline.shift();
}
let target: BrowserWindow;
let peer: BrowserWindow;
const server = Bun.serve({
  hostname: "127.0.0.1", port: 0,
  async fetch(request) {
    const url = new URL(request.url);
    const path = url.pathname;
    if (path === "/event") {
      const data = await request.json();
      if (data.type === "ready") ready = true;
      if (data.type === "viewport") viewport = data;
      else events.push(data);
    } else if (path === "/position") {
      target.setPosition(Number(url.searchParams.get("x")), Number(url.searchParams.get("y")));
    } else if (path === "/frame") {
      target.setFrame(Number(url.searchParams.get("x")), Number(url.searchParams.get("y")),
        Number(url.searchParams.get("width")), Number(url.searchParams.get("height")));
    } else if (path === "/size") {
      target.setSize(Number(url.searchParams.get("width")), Number(url.searchParams.get("height")));
    } else if (path === "/background") {
      peer.activate();
    } else if (path === "/reset") {
      target.unminimize();
      target.setFrame(initialFrame.x, initialFrame.y, initialFrame.width, initialFrame.height);
      target.activate();
      events.length = 0;
    } else if (path === "/quit") {
      setTimeout(() => Utils.quit(), 100);
    }
    return Response.json({ ready, focused, frame: target?.getFrame(), minimized: target?.isMinimized(), events,
      viewport, moves, resizes, peerFocused,
      focusTimeline, focusSequence, focusTimelineLimit,
      peerFrame: peer?.getFrame(),
      native: geometry && target ? JSON.parse(String(
        geometry.symbols.electrobunGeometrySnapshotWithPeer(target.ptr, target.webview.ptr, peer?.ptr ?? null))) : undefined,
      displays: geometry ? Screen.getAllDisplays() : undefined,
      pid: process.pid, runtime: process.versions.cottontail ? "cottontail" : "bun" },
      { headers: { "Access-Control-Allow-Origin": "*" } });
  },
});
const origin = `http://127.0.0.1:${server.port}`;
target = new BrowserWindow({
  title: "Electrobun CSS drag region probe", renderer: "native", titleBarStyle: "hidden",
  frame: initialFrame,
  html: `<!doctype html><meta charset="utf-8"><style>
    html,body {margin:0; height:100%; font:20px system-ui; background:#e5f2ff; color:#152b40}
    #drag {height:90px; background:#214f79; color:white; -webkit-app-region:drag; display:flex;align-items:center;justify-content:center}
    #content {padding:30px} button {font:inherit; padding:16px; -webkit-app-region:no-drag}
    </style><div id="drag">CSS drag region</div><div id="content"><button id="click">First click probe</button></div>
    <script>
    const report=data=>fetch('${origin}/event',{method:'POST',body:JSON.stringify(data)});
    const mouseReport=(type,e)=>report({type,target:e.target.id,detail:e.detail,x:e.clientX,y:e.clientY,
      trusted:e.isTrusted,timestamp:performance.timeOrigin+e.timeStamp,
      received:performance.timeOrigin+performance.now(),ctrl:e.ctrlKey,meta:e.metaKey,
      alt:e.altKey,shift:e.shiftKey});
    addEventListener('mousedown',e=>mouseReport('down',e));
    addEventListener('mouseup',e=>mouseReport('up',e));
    document.querySelector('#click').addEventListener('click',()=>report({type:'button-click'}));
    report({type:'ready'});
    if (${Boolean(geometry)}) {
      const measure=()=>report({type:'viewport',width:innerWidth,height:innerHeight,
        screenWidth:screen.width,screenHeight:screen.height,dpr:devicePixelRatio});
      measure(); setInterval(measure,100);
    }
    </script>`,
});
target.on("focus", () => { focused = true; recordFocus("target", "focus", target.id); });
target.on("blur", () => { focused = false; recordFocus("target", "blur", target.id); });
target.on("move", (event: any) => { if (geometry) moves.push(event.data); });
target.on("resize", (event: any) => { if (geometry) resizes.push(event.data); });
peer = new BrowserWindow({
  title: "Electrobun focus peer", renderer: "native", activate: false,
  frame: peerFrame,
  html: "<!doctype html><h1>Focus peer</h1>",
});
peer.on("focus", () => { peerFocused = true; recordFocus("peer", "focus", peer.id); });
peer.on("blur", () => { peerFocused = false; recordFocus("peer", "blur", peer.id); });
writeFileSync(readyPath, JSON.stringify({ origin, pid: process.pid }));
setTimeout(() => Utils.quit(), 120_000);
