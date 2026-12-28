import assert from "node:assert/strict";
import { CString, dlopen, JSCallback, ptr } from "bun:ffi";
import { watchHostMessages } from "../../src/sdks/main/proc/hostMessageWake.ts";

// Both threads load the same temporary Core, so the producer needs no
// message listener, stdin or application timer in the SDK worker.
const library = process.argv[2]!;
const exitAttached = process.argv[3] === "exit-attached";
const binding = dlopen(library, {
  testNativeHostMessage: { args: ["u32", "cstring"], returns: "void" },
  setHostMessageWakeHandler: { args: ["ptr", "bool"], returns: "u32" },
  popNextQueuedHostMessage: { args: ["ptr"], returns: "ptr" },
  freeCoreString: { args: ["ptr"], returns: "void" },
  getHostMessageWakeupReadFD: { args: [], returns: "int" },
  duplicateHostMessageWakeupReadFD: { args: [], returns: "int" },
});
const core = binding.symbols;

function enqueue(id: number) {
  const data = new TextEncoder().encode(`${id}\0`);
  core.testNativeHostMessage(2, ptr(data));
}

function pop() {
  const id = new Uint32Array(1);
  const payload = core.popNextQueuedHostMessage(ptr(id));
  if (!payload) return null;
  try {
    assert.equal(id[0], 2);
    return new CString(payload).toString();
  } finally {
    core.freeCoreString(payload);
  }
}

if (Bun.isMainThread) {
  const worker = new Worker(import.meta.path, { argv: [library, process.argv[3] ?? "detach"] });
  let next = 0;
  let pending: ReturnType<typeof setTimeout> | undefined;
  worker.onmessage = ({ data }) => {
    assert.equal(data, next++);
    if (data < 2) pending = setTimeout(() => enqueue(data + 1), 150);
  };
  worker.addEventListener("close", event => {
    clearTimeout(pending);
    assert.ok("code" in event);
    assert.equal(event.code, 0);
    assert.equal(next, 3, "worker exited before both idle wakes");
    // The post-detach message was left for the next owner.
    assert.equal(pop(), "3");
    enqueue(4);
    assert.equal(pop(), "4");
    assert.equal(pop(), null);
    console.log("delivered twice; detached and exited");
  });
} else {
  let wakes = 0;
  let drains = 0;
  let attached = false;
  const stop = watchHostMessages(process.versions, core, () => {
    const turn = drains++;
    assert.equal(wakes, turn, "only the initial drain may run without a callback");
    assert.equal(pop(), turn ? String(turn) : null);
    if (turn === 2 && !exitAttached) {
      stop();
      assert.equal(attached, false);
      enqueue(3);
    }
    if (turn) postMessage(turn);
    if (turn === 2 && exitAttached) {
      assert.equal(attached, true);
      process.exit(0);
    }
  }, wake => {
    const callback = new JSCallback(() => {
      wakes++;
      wake();
    }, { args: [], returns: "void", threadsafe: true });
    if (!callback.ptr || core.setHostMessageWakeHandler(callback.ptr, true) !== 0) return;
    attached = true;
    return () => {
      assert.equal(core.setHostMessageWakeHandler(callback.ptr, false), 0);
      attached = false;
    };
  });
  assert.ok(attached, "a polling fallback would mask early worker exit");
  process.once("exit", () => {
    stop(); // Retain the callback through teardown.
    assert.equal(attached, false);
    if (exitAttached) enqueue(3);
    assert.equal(wakes, 2, "no notifications after detach");
  });
  postMessage(0);
}
