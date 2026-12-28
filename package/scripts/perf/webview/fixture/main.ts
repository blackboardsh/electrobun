import { BrowserView, BrowserWindow } from "electrobun/main";

let sequence = 0;
let pending: { id: number; advanceMs: number } | undefined;
const rpc = BrowserView.defineRPC<any>({
  handlers: {
    requests: {
      advance({ id }: { id: number }) {
        const advanceMs = performance.now();
        if (pending || id !== sequence + 1) throw Error("Out-of-order button request");
        pending = { id, advanceMs };
        sequence = id;
        return { id, value: id * 17 + 3 };
      },
    },
    messages: {
      // A receipt travels back only after the page has consumed the reply.
      report(packet: { kind: string; id?: number }) {
        const reportMs = performance.now();
        const host = pending && { ...pending, reportMs };
        if (packet.kind === "click" && (!host || host.id !== packet.id)) {
          throw Error("No matching advance for button report");
        }
        pending = undefined;
        console.log("BUNVIEW " + JSON.stringify({ pid: process.pid, sequence, packet, host }));
      },
    },
  },
});

const win = new BrowserWindow({
  title: "BunViewProbe",
  url: "views://mainview/index.html",
  frame: { x: 100, y: 100, width: 640, height: 480 },
  renderer: "native",
  rpc,
});
