import { BrowserWindow, Screen, Utils } from "electrobun/main";
import { dlopen } from "bun:ffi";
import { writeFileSync } from "node:fs";

const observerPath = process.env.ELECTROBUN_WINDOW_GEOMETRY_OBSERVER;
const geometry = observerPath ? dlopen(observerPath, {
  electrobunGeometrySnapshot: { args: ["ptr", "ptr"], returns: "cstring" },
}) : undefined;
const readyPath = process.env.ELECTROBUN_WINDOW_INPUT_READY_FILE;
if (!readyPath) throw new Error("ELECTROBUN_WINDOW_INPUT_READY_FILE is required");
const events: Array<Record<string, unknown>> = [];
let ready = false;
let focused = false;
let viewport: Record<string, unknown> | undefined;
const moves: Array<Record<string, unknown>> = [];
const resizes: Array<Record<string, unknown>> = [];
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
      target.setFrame(200, 200, 600, 400);
      target.activate();
      events.length = 0;
    } else if (path === "/quit") {
      setTimeout(() => Utils.quit(), 100);
    }
    return Response.json({ ready, focused, frame: target?.getFrame(), minimized: target?.isMinimized(), events,
      viewport, moves, resizes,
      native: geometry && target ? JSON.parse(String(
        geometry.symbols.electrobunGeometrySnapshot(target.ptr, target.webview.ptr))) : undefined,
      displays: geometry ? Screen.getAllDisplays() : undefined,
      pid: process.pid, runtime: process.versions.cottontail ? "cottontail" : "bun" },
      { headers: { "Access-Control-Allow-Origin": "*" } });
  },
});
const origin = `http://127.0.0.1:${server.port}`;
target = new BrowserWindow({
  title: "Electrobun CSS drag region probe", renderer: "native", titleBarStyle: "hidden",
  frame: { x: 200, y: 200, width: 600, height: 400 },
  html: `<!doctype html><meta charset="utf-8"><style>
    html,body {margin:0; height:100%; font:20px system-ui; background:#e5f2ff; color:#152b40}
    #drag {height:90px; background:#214f79; color:white; -webkit-app-region:drag; display:flex;align-items:center;justify-content:center}
    #content {padding:30px} button {font:inherit; padding:16px; -webkit-app-region:no-drag}
    </style><div id="drag">CSS drag region</div><div id="content"><button id="click">First click probe</button></div>
    <script>
    const report=data=>fetch('${origin}/event',{method:'POST',body:JSON.stringify(data)});
    addEventListener('mousedown',e=>report({type:'down',target:e.target.id,detail:e.detail,x:e.clientX,y:e.clientY}));
    addEventListener('mouseup',e=>report({type:'up',target:e.target.id,detail:e.detail,x:e.clientX,y:e.clientY}));
    document.querySelector('#click').addEventListener('click',()=>report({type:'button-click'}));
    report({type:'ready'});
    if (${Boolean(geometry)}) {
      const measure=()=>report({type:'viewport',width:innerWidth,height:innerHeight,
        screenWidth:screen.width,screenHeight:screen.height,dpr:devicePixelRatio});
      measure(); setInterval(measure,100);
    }
    </script>`,
});
target.on("focus", () => { focused = true; });
target.on("blur", () => { focused = false; });
target.on("move", (event: any) => { if (geometry) moves.push(event.data); });
target.on("resize", (event: any) => { if (geometry) resizes.push(event.data); });
peer = new BrowserWindow({
  title: "Electrobun focus peer", renderer: "native", activate: false,
  frame: { x: 1000, y: 200, width: 300, height: 200 },
  html: "<!doctype html><h1>Focus peer</h1>",
});
writeFileSync(readyPath, JSON.stringify({ origin, pid: process.pid }));
setTimeout(() => Utils.quit(), 120_000);
