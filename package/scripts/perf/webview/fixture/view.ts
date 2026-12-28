import { Electroview } from "electrobun/view";

const rpc = Electroview.defineRPC<any>({ handlers: { requests: {}, messages: {} } });
const view = new Electroview({ rpc });
const button = document.querySelector<HTMLButtonElement>("#advance")!;
let sequence = 0;
const report = (packet: object) => view.rpc!.send.report(packet);
const failure = (error: unknown) => report({ kind: "error", reason: String(error) });

button.addEventListener("click", async event => {
  const start = performance.now();
  try {
    if (!event.isTrusted || document.hidden) throw Error("Expected a visible X11 button click");
    const id = ++sequence;
    const reply = await view.rpc!.request.advance({ id });
    if (reply.id !== id || reply.value !== id * 17 + 3) throw Error("Wrong host reply");
    button.textContent = "Value " + reply.value;
    const text = button.textContent;
    const domAtMs = performance.now();
    report({ kind: "click", id, text, eventAtMs: start, domAtMs, eventToDomMs: domAtMs - start });
  } catch (error) {
    failure(error);
  }
});

requestAnimationFrame(() => {
  if (window.__electrobunHostSocketPort || window.__electrobunRpcSocketPort) {
    failure("Expected native RPC");
    return;
  }
  if (document.hidden || document.elementFromPoint(innerWidth / 2, innerHeight / 2) !== button) {
    failure("Control not ready");
    return;
  }
  report({ kind: "ready", userAgent: navigator.userAgent });
});
