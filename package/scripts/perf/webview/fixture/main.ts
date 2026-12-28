import { BrowserView, BrowserWindow } from "electrobun/main";

let sequence = 0;
const rpc = BrowserView.defineRPC<any>({
  handlers: {
    requests: {
      advance({ id }: { id: number }) {
        if (id !== sequence + 1) throw Error("Out-of-order button request");
        sequence = id;
        return { id, value: id * 17 + 3 };
      },
    },
    messages: {
      // A receipt travels back only after the page has consumed the reply.
      report(packet: unknown) {
        console.log("BUNVIEW " + JSON.stringify({ pid: process.pid, sequence, packet }));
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
