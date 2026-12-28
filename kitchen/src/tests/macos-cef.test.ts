import { BrowserView, BrowserWindow } from "electrobun/main";
import { defineTest, expect, sleep } from "../test-framework/types";
import { createTestHarnessRPC } from "./rpc.test";

async function until(check: () => boolean | Promise<boolean>, message: string) {
  const deadline = Date.now() + 15000;
  while (Date.now() < deadline) {
    if (await check()) return;
    await sleep(25);
  }
  throw new Error(message);
}

type StorageResult = { cookie: string | null; storage: string | null; error?: string };

export const macosCefTests = [
  ...(["darwin", "linux"] as const).map((platform) => defineTest({
    name: `${platform === "darwin" ? "macOS" : "Linux"} CEF zoom survives creation and navigation`,
    category: "CEF",
    requires: { platform, renderer: "cef" },
    timeout: 60000,
    async run({ createWindow, log }) {
      const host = await createWindow({ renderer: "native", url: "about:blank", activate: false });
      let loads = 0;
      const rpc = createTestHarnessRPC(10000, { ready: () => { loads++; } });
      const view = new BrowserView({
        windowId: host.id, renderer: "cef", rpc,
        url: "views://test-harness/index.html?zoom=first",
        frame: { x: 0, y: 0, width: 600, height: 400 }, autoResize: false,
      });
      try {
        // Run immediately: native browser creation is deferred on macOS.
        view.setPageZoom(1.5);
        await until(() => loads > 0, "CEF zoom fixture did not load");
        await until(() => Math.abs(view.getPageZoom() - 1.5) < 0.02, "Initial CEF zoom was lost");
        const viewport = async () => (await rpc.request.getViewport({})).width;
        await until(async () => Math.abs(await viewport() - 400) <= 2, "CEF zoom did not change the rendered CSS viewport");

        view.setPageZoom(0.75);
        await until(async () => Math.abs(await viewport() - 800) <= 2, "Runtime CEF zoom did not resize the CSS viewport");
        expect(Math.abs(view.getPageZoom() - 0.75) < 0.02).toBe(true);
        const previousLoads = loads;
        view.loadURL("views://test-harness/index.html?zoom=second");
        await until(() => loads > previousLoads, "CEF zoom fixture did not navigate");
        await until(async () => Math.abs(await viewport() - 800) <= 2, "Navigation reset the requested CEF zoom");
        expect(Math.abs(view.getPageZoom() - 0.75) < 0.02).toBe(true);

        for (const invalid of [0, -1, NaN, Infinity]) view.setPageZoom(invalid);
        expect(Math.abs(view.getPageZoom() - 0.75) < 0.02).toBe(true);
        log("PASS: CEF zoom changes actual page layout and survives deferred creation/navigation");
      } finally {
        view.remove();
      }
    },
  })),
  defineTest({
    name: "macOS CEF views external scripts execute",
    category: "macOS CEF",
    requires: { platform: "darwin", renderer: "cef" },
    timeout: 30000,
    async run({ createWindow, log }) {
      let result: { classic: string; module: string; dependency: string; href: string } | undefined;
      const server = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(request) {
        if (request.method === "POST") result = await request.json();
        return new Response("ok", { headers: { "Access-Control-Allow-Origin": "*" } });
      }});
      try {
        const report = encodeURIComponent(`http://127.0.0.1:${server.port}/report`);
        await createWindow({ renderer: "cef", activate: false,
          url: `views://cef-regression/index.html?report=${report}#external-scripts` });
        await until(() => result !== undefined, "External classic/module scripts did not execute from views://");
        expect(result!.classic).toBe("classic-executed");
        expect(result!.module).toBe("module-executed");
        expect(result!.dependency).toBe("relative-import-executed");
        expect(result!.href.endsWith("#external-scripts")).toBe(true);
        log("PASS: macOS CEF views:// classic script, ES module, and relative module import execute");
      } finally {
        server.stop(true);
      }
    },
  }),
  ...(["darwin", "linux"] as const).map((platform) => defineTest({
    name: `${platform === "darwin" ? "macOS" : "Linux"} CEF child removal preserves its owner and siblings`,
    category: platform === "darwin" ? "macOS CEF" : "CEF",
    requires: { platform, renderer: "cef" },
    timeout: 60000,
    async run({ createWindow, log }) {
      const runId = `${Date.now()}-${Math.random().toString(16).slice(2)}`;
      const visits = new Set<string>();
      const server = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch(request) {
        visits.add(new URL(request.url).pathname);
        return new Response("<!doctype html><title>CEF lifecycle</title>alive", {
          headers: { "Content-Type": "text/html" },
        });
      }});
      const host = await createWindow({ renderer: "native", url: "about:blank", activate: false });
      let ownerClosed = false;
      host.window.on("close", () => { ownerClosed = true; });
      const views: BrowserView<any>[] = [];
      let osrHost: BrowserWindow | undefined;
      const open = (windowId: number, name: string) => {
        const view = new BrowserView({ windowId, renderer: "cef",
          partition: `persist:cef-lifecycle-${runId}-${name}`,
          url: `http://127.0.0.1:${server.port}/${name}`,
          frame: { x: 0, y: 0, width: 300, height: 200 }, autoResize: false });
        views.push(view);
        return view;
      };
      const ping = async (view: BrowserView<any>, name: string) => {
        view.loadURL(`http://127.0.0.1:${server.port}/${name}`);
        await until(() => visits.has(`/${name}`), `CEF sibling stopped responding after ${name}`);
        expect(ownerClosed, "removing a child must preserve its parent window").toBe(false);
      };
      try {
        const sibling = open(host.id, "sibling");
        await until(() => visits.has("/sibling"), "CEF sibling did not load");
        for (let i = 0; i < 3; i++) {
          // New disk contexts initialize asynchronously. Removal immediately
          // after construction covers cancellation before browser attachment.
          const pending = open(host.id, `pending-${i}`);
          pending.remove();
          pending.remove();
          await ping(sibling, `after-pending-${i}`);

          const readyName = `ready-${i}`;
          const ready = open(host.id, readyName);
          await until(() => visits.has(`/${readyName}`), "CEF removable child did not load");
          ready.remove();
          await ping(sibling, `after-ready-${i}`);

          const closingHost = await createWindow({ renderer: "native", url: "about:blank", activate: false });
          open(closingHost.id, `closing-parent-${i}`);
          closingHost.close();
          await ping(sibling, `after-parent-${i}`);
        }
        osrHost = new BrowserWindow({ renderer: "native", url: "about:blank", hidden: true, transparent: true });
        let osrOwnerClosed = false;
        osrHost.on("close", () => { osrOwnerClosed = true; });
        const osr = open(osrHost.id, "osr");
        await until(() => visits.has("/osr"), "CEF OSR child did not load");
        osr.remove();
        await ping(sibling, "after-osr");
        // Give deferred native teardown a turn, then verify a live browser again.
        await sleep(250);
        await ping(sibling, "after-close-handshakes");
        expect(osrOwnerClosed, "OSR removal must preserve its parent window").toBe(false);
        if (platform === "linux") {
          // Closing the parent also tears down its private X11 connection.
          // Leave both a live OSR client and a pending creation on that parent.
          open(osrHost.id, "osr-live");
          await until(() => visits.has("/osr-live"), "Second OSR child did not load");
          open(osrHost.id, "osr-pending");
          osrHost.close();
          await until(() => osrOwnerClosed, "OSR parent did not close");
          osrHost = undefined;
          await ping(sibling, "after-osr-parent-close");
        }
        log(`PASS: ${platform === "darwin" ? "macOS" : "Linux"} CEF pending/ready child removal, closing parents, and OSR teardown preserve live siblings`);
      } finally {
        for (const view of views) view.remove();
        osrHost?.close();
        server.stop(true);
      }
    },
  })),
  defineTest({
    name: "macOS CEF persistent partitions preserve cookies",
    category: "macOS CEF",
    requires: { platform: "darwin", renderer: "cef" },
    timeout: 90000,
    async run({ createWindow, log }) {
      const phase = process.env["ELECTROBUN_CEF_TEST_PHASE"] ?? "single";
      const runId = process.env["ELECTROBUN_CEF_TEST_RUN"] ?? `${Date.now()}-${Math.random().toString(16).slice(2)}`;
      if (!["single", "seed", "verify"].includes(phase) || !/^[a-zA-Z0-9-]+$/.test(runId)) {
        throw new Error("Invalid CEF persistence test phase/run id");
      }
      if (phase !== "single" && (!process.env["ELECTROBUN_CEF_TEST_RUN"] || !process.env["ELECTROBUN_CEF_TEST_PORT"])) {
        throw new Error("Restart verification requires the runner's fixed run id and origin port");
      }
      const results = new Map<string, StorageResult>();
      const server = Bun.serve({ hostname: "127.0.0.1", port: Number(process.env["ELECTROBUN_CEF_TEST_PORT"] ?? 0), async fetch(request) {
        const url = new URL(request.url);
        if (url.pathname === "/result") {
          results.set(url.searchParams.get("id")!, await request.json() as StorageResult);
          return new Response("ok");
        }
        return new Response(`<!doctype html><html><head><title>CEF partition regression</title></head><body><script>
          const q = new URLSearchParams(location.search);
          let result;
          try {
            if (q.has('write')) {
              document.cookie = 'cef_probe=' + q.get('write') + '; Max-Age=3600; Path=/; SameSite=Lax';
              localStorage.setItem('cef_probe', q.get('write'));
            }
            if (q.has('clear')) {
              document.cookie = 'cef_probe=; Max-Age=0; Path=/';
              localStorage.removeItem('cef_probe');
            }
            result = {cookie: document.cookie.split('; ').find(x => x.startsWith('cef_probe='))?.slice(10) ?? null,
                      storage: localStorage.getItem('cef_probe')};
          } catch (error) { result = {error: String(error)}; }
          fetch('/result?id=' + q.get('id'), {method:'POST', body:JSON.stringify(result)});
        </script></body></html>`, { headers: { "Content-Type": "text/html" } });
      }});
      const host = await createWindow({ renderer: "native", url: "about:blank", activate: false });
      const views: BrowserView<any>[] = [];
      let sequence = 0;
      const open = (partition: string) => {
        const view = new BrowserView({ windowId: host.id, renderer: "cef", partition,
          url: "about:blank", frame: { x: 0, y: 0, width: 300, height: 200 }, autoResize: false });
        views.push(view);
        return view;
      };
      const read = async (view: BrowserView<any>, write?: string, clear = false) => {
        const id = String(++sequence);
        view.loadURL(`http://127.0.0.1:${server.port}/?id=${id}${write === undefined ? "" : `&write=${encodeURIComponent(write)}`}${clear ? "&clear=1" : ""}`);
        await until(() => results.has(id), `CEF partition page did not report (${phase}/${id})`);
        const result = results.get(id)!;
        if (result.error) throw new Error(result.error);
        return result;
      };
      const assertValue = (result: StorageResult, value: string | null) => {
        expect(result.cookie, "cookie").toBe(value);
        expect(result.storage, "localStorage").toBe(value);
      };
      const aPartition = `persist:cef-regression-a-${runId}`;
      const bPartition = `persist:cef-regression-b-${runId}`;
      const ephemeralPartition = `cef-regression-temp-${runId}`;
      try {
        const a = open(aPartition);
        assertValue(await read(a), phase === "verify" ? `a-${runId}` : null);
        const b = open(bPartition);
        assertValue(await read(b), phase === "verify" ? `b-${runId}` : null);
        const ephemeral = open(ephemeralPartition);
        assertValue(await read(ephemeral), null);
        if (phase === "verify") {
          log("PASS: macOS CEF cookies and localStorage survived process restart in isolated persistent partitions");
        } else {
          assertValue(await read(a, `a-${runId}`), `a-${runId}`);
          assertValue(await read(b, `b-${runId}`), `b-${runId}`);
          assertValue(await read(ephemeral, `temp-${runId}`), `temp-${runId}`);
          assertValue(await read(open(aPartition)), `a-${runId}`);
          assertValue(await read(open(ephemeralPartition)), null);
          a.remove();
          views.splice(views.indexOf(a), 1);
          assertValue(await read(open(aPartition)), `a-${runId}`);
          assertValue(await read(b), `b-${runId}`);
          log("PASS: macOS CEF partition isolation, persistent sharing/reopening, and ephemeral separation");
        }
        if (phase !== "seed") {
          assertValue(await read(open(aPartition), undefined, true), null);
          assertValue(await read(b, undefined, true), null);
        } else {
          log("PASS: macOS CEF persistent partitions seeded for a mandatory second process");
        }
      } finally {
        for (const view of views) view.remove();
        server.stop(true);
      }
    },
  }),
];
