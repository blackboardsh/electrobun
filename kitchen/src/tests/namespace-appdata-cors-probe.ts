// Diagnostic-only coverage for the documented remote-page appdata:// contract.
// Each page performs one browser fetch; no RPC transport supplies its result.
import { mkdir, rm, writeFile } from "fs/promises";
import { join } from "path";
import { Utils } from "electrobun/main";
import { defineTest, expect, sleep } from "../test-framework/types";

type RemoteFetchResult = {
  origin: string;
  url: string;
  ok: boolean;
  status: number;
  text: string;
  responseType: string;
  error: string;
  timedOut: boolean;
};

function probePage(id: string, fixtureUrl: string): string {
  return `<!doctype html><html><head><meta charset="utf-8"><title>Remote appdata CORS probe</title></head>
<body><p>Checking a remote-origin appdata resource.</p><script>
(async () => {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 5000);
  const result = {
    origin: location.origin, url: ${JSON.stringify(fixtureUrl)},
    ok: false, status: 0, text: '', responseType: '', error: '', timedOut: false
  };
  try {
    const response = await fetch(result.url, {
      mode: 'cors', credentials: 'omit', cache: 'no-store', signal: controller.signal
    });
    result.ok = response.ok;
    result.status = response.status;
    result.responseType = response.type;
    result.text = await response.text();
  } catch (error) {
    result.error = String(error);
    result.timedOut = controller.signal.aborted;
  } finally {
    clearTimeout(timer);
  }
  await fetch(${JSON.stringify(`/result/${id}`)}, {
    method: 'POST', credentials: 'omit',
    headers: {'Content-Type': 'application/json'}, body: JSON.stringify(result)
  });
})();
</script></body></html>`;
}

export const namespaceAppDataCorsProbeTests = [
  defineTest({
    name: "Namespace remote HTTP appdata access follows per-webview permission",
    category: "Namespace diagnostics",
    description: "Verify remote HTTP credentialless appdata GET succeeds only for an enabled native webview",
    requires: { platform: "win32" },
    timeout: 30000,
    async run({ createWindow, log }) {
      const token = `${Date.now().toString(36)}-${Math.random().toString(36).slice(2)}`;
      const fixtureName = `namespace-appdata-cors-${token}.txt`;
      const fixturePath = join(Utils.paths.userData, fixtureName);
      const fixtureUrl = `appdata://${fixtureName}`;
      const fixtureContents = `namespace-appdata-cors-ok-${token}`;
      const results = new Map<string, RemoteFetchResult>();

      await mkdir(Utils.paths.userData, { recursive: true });
      try {
        await writeFile(fixturePath, fixtureContents, "utf8");
        const server = Bun.serve({
          hostname: "127.0.0.1",
          port: 0,
          async fetch(request) {
            const path = new URL(request.url).pathname;
            const id = path.split("/")[2];
            if (id !== "allowed" && id !== "denied") {
              return new Response("Not found", { status: 404 });
            }
            if (request.method === "GET" && path === `/probe/${id}`) {
              return new Response(probePage(id, fixtureUrl), {
                headers: { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store" },
              });
            }
            if (request.method === "POST" && path === `/result/${id}`) {
              if (results.has(id)) return new Response("Duplicate report", { status: 409 });
              results.set(id, await request.json() as RemoteFetchResult);
              return new Response("Recorded", { headers: { "Cache-Control": "no-store" } });
            }
            return new Response("Not found", { status: 404 });
          },
        });
        try {
          const origin = `http://127.0.0.1:${server.port}`;
          for (const enabled of [true, false]) {
            const id = enabled ? "allowed" : "denied";
            const win = await createWindow({
              title: `Remote appdata ${id}`,
              url: `${origin}/probe/${id}`,
              renderer: "native",
              allowedProtocols: { views: true, appData: enabled },
            });
            try {
              const deadline = Date.now() + 10000;
              while (!results.has(id) && Date.now() < deadline) await sleep(25);
              expect(results.has(id), `${id} remote page reported its browser fetch`).toBe(true);
              const result = results.get(id)!;
              log(`REMOTE_APPDATA_CORS ${id} ${JSON.stringify(result)}`);
              expect(result.origin, `${id} document has the HTTP origin`).toBe(origin);
              expect(result.url, `${id} requested the actual appdata resource`).toBe(fixtureUrl);
              expect(result.timedOut, `${id} fetch settled without a timeout`).toBe(false);
              if (enabled) {
                expect(result.ok, "enabled webview can read remote-origin appdata").toBe(true);
                expect(result.status, "enabled appdata response status").toBe(200);
                expect(result.text, "enabled appdata response contents").toBe(fixtureContents);
                expect(result.error, "enabled appdata fetch has no browser error").toBe("");
              } else {
                expect(result.ok, "disabled webview cannot read remote-origin appdata").toBe(false);
                expect(result.text === fixtureContents, "disabled webview cannot receive fixture contents").toBe(false);
              }
            } finally {
              win.close();
            }
          }
        } finally {
          server.stop(true);
        }
      } finally {
        await rm(fixturePath, { force: true });
      }
    },
  }),
];
