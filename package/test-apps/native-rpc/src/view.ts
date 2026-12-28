import { Electroview } from "electrobun/view";
import { BURST_COUNT, LARGE_PAYLOAD, type NativeRPC } from "./schema";

const params = new URL(location.href).searchParams;
const generation = Number(params.get("generation"));
// Only the recreated document gets these two print-only link annotations.
if (generation === 2 && params.get("sdkpdf") === "1") {
  document.body.insertAdjacentHTML("beforeend", `
    <style>
      @media screen { .sdk-page { display: none } }
      @media print {
        body > :not(.sdk-page) { display: none }
        .sdk-page + .sdk-page { break-before: page }
      }
    </style>
    <section class="sdk-page"><a href="views://fixture/sdk-final-one">SDK final one</a></section>
    <section class="sdk-page"><a href="views://fixture/sdk-final-two">SDK final two</a></section>`);
}
let socketAttempts = 0;
const OriginalWebSocket = window.WebSocket;
window.WebSocket = class extends OriginalWebSocket {
  constructor(...args: ConstructorParameters<typeof WebSocket>) {
    socketAttempts++;
    super(...args);
    throw new Error("Native transport attempted a WebSocket connection");
  }
};
let queued = 0;
const received: number[] = [];
const rpc = Electroview.defineRPC<NativeRPC>({
  maxRequestTime: 20_000,
  handlers: {
    requests: {
      echo: value => value,
      fail: () => { throw new Error("expected browser failure"); },
      burstSummary: () => received,
    },
    messages: {
      queued: ({ generation: current }) => {
        if (current !== generation) throw new Error("Queued packet belongs to another page");
        queued++;
      },
      burst: ({ generation: current, index }) => {
        if (current !== generation) throw new Error("Burst packet belongs to another page");
        received.push(index);
      },
    },
  },
});

function check(condition: unknown, message: string): asserts condition {
  if (!condition) throw new Error(message);
}
async function run() {
  check(window.__electrobunHostSocketPort === 0, "Native-only preload advertises a socket");
  check(new TextEncoder().encode(LARGE_PAYLOAD).length > 1024 * 1024, "Large payload must exceed one MiB");
  check(window.__electrobunHostBridge, "Native host bridge is missing");
  window.__electrobunHostBridge.postMessage(JSON.stringify({ type: "message", id: "beforeClient", payload: { generation } }));
  const deadline = Date.now() + 10_000;
  while (!(window.__electrobunPendingHostMessages?.length)) {
    check(Date.now() < deadline, "Host packet did not reach the preload queue before Electroview initialization");
    await new Promise(resolve => setTimeout(resolve, 20));
  }
  const view = new Electroview({ rpc });
  check(!view.hostSocket && queued === 1, "Electroview did not drain its native-only initialization queue exactly once");
  check(await rpc.proxy.request.echo(LARGE_PAYLOAD) === LARGE_PAYLOAD, "Browser-to-host Unicode payload changed");
  let errorReceived = false;
  try { await rpc.proxy.request.fail(); }
  catch (error) { check(String(error).includes("expected host failure"), `Unexpected host error ${error}`); errorReceived = true; }
  check(errorReceived, "Host error did not reject the browser request");
  for (let index = 0; index < BURST_COUNT; index++) await rpc.proxy.send.burst({ generation, index });
  check(await rpc.proxy.request.hostChecks({ generation }), "Bidirectional nested RPC failed");
  await rpc.proxy.request.complete({ generation, queued, socketAttempts });
}
void run().catch(error => {
  const message = error instanceof Error ? `${error.message}\n${error.stack ?? ""}` : String(error);
  window.__electrobunHostBridge?.postMessage(JSON.stringify({ type: "message", id: "failed", payload: { message } }));
});
