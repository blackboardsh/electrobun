import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { createCipheriv, randomBytes } from "node:crypto";
import { existsSync } from "node:fs";
import { copyFile, mkdir, mkdtemp, readdir, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { createInterface } from "node:readline";
import { createConnection, createServer } from "node:net";
import { EventEmitter } from "node:events";
import { watchHostMessages } from "../src/sdks/main/proc/hostMessageWake.ts";
import { setTimeout as delay } from "node:timers/promises";
import { fileURLToPath } from "node:url";
import test, { after, before } from "node:test";
import { assertWindowsBinaryArchitecture, windowsBinaryArchitecture } from "./windows-binary-architecture.mjs";
import { selectHutchBinary } from "./hutch-launcher.mjs";

const packageRoot = dirname(dirname(fileURLToPath(import.meta.url)));
const zig = process.env.ZIG_BINARY || join(packageRoot, "vendors", "zig", process.platform === "win32" ? "zig.exe" : "zig");
// Keep local cross-runtime coverage; CI deliberately exercises Bun only.
const runtimeNames = process.env.ELECTROBUN_CI_EXCLUDE_COTTONTAIL === "1" ? ["Bun"] : ["Bun", "Cottontail"];

test("core validates initial navigation policies before creating a view", () => {
  const result = spawnSync(zig, ["test", join(packageRoot, "src/core/navigation_rules.zig"), "-O", "ReleaseFast"], {
    encoding: "utf8", timeout: 180_000,
  });
  assert.ifError(result.error);
  assert.equal(result.status, 0, `Core navigation policy regressions failed:\n${result.stdout}\n${result.stderr}`);
});

function initializeSdkWakeup(t, versions, { fd = 42, supported = true } = {}) {
  const socket = new EventEmitter();
  const state = { socket, drains: 0, intervals: 0, timers: 0, attempts: 0, detached: 0, lookups: 0, duplicated: 0 };
  socket.destroy = () => { state.destroyed = true; };
  t.mock.method(globalThis, "setInterval", (tick, ms) => {
    state.intervals++;
    state.timers++;
    state.tick = tick;
    assert.equal(ms, 16);
    return 123;
  });
  t.mock.method(globalThis, "clearInterval", id => {
    assert.equal(id, 123);
    state.timers--;
  });
  state.stop = watchHostMessages(versions, {
    getHostMessageWakeupReadFD() { state.lookups++; return fd; },
    duplicateHostMessageWakeupReadFD() { state.duplicated++; return fd + 1; },
  }, () => { state.drains++; state.onDrain?.(); }, wake => {
    state.attempts++;
    if (!supported) return;
    state.wake = wake;
    return () => { state.detached++; };
  }, options => { state.options = options; return socket; });
  return state;
}

test("Cottontail uses its own readiness stream despite a Bun compatibility version", t => {
  const state = initializeSdkWakeup(t, { cottontail: "0.7.9", bun: "1.4.4" });
  t.after(state.stop);
  assert.equal(state.attempts, 0);
  assert.equal(state.intervals, 0);
  assert.deepEqual(state.options, { fd: 43, readable: true, writable: false });
  assert.equal(state.duplicated, 1, "The stream must own a duplicate, not the core descriptor");
  assert.equal(state.drains, 1, "Drain messages queued before the readiness listener attached");
  state.socket.emit("data");
  assert.equal(state.drains, 2);
  state.socket.emit("error", { code: "EAGAIN" });
  state.socket.emit("close");
  state.socket.emit("data"); // A late stream event must not race the fallback.
  assert.equal(state.destroyed, true);
  assert.equal(state.intervals, 1, "A failed stream must start exactly one fallback");
  state.tick();
  assert.equal(state.drains, 4);
  state.stop();
  assert.equal(state.timers, 0);
});

for (const [label, versions, options, attempts] of [
  ["older Bun", { bun: "1.3.10" }, {}, 0],
  ["Bun on an older Core", { bun: "1.4.4" }, { supported: false }, 1],
  ["Cottontail without a descriptor", { cottontail: "0.7.9", bun: "1.3.10" }, { fd: -1 }, 0],
]) {
  test(label + " retains the polling fallback", t => {
    const state = initializeSdkWakeup(t, versions, options);
    t.after(state.stop);
    assert.equal(state.attempts, attempts);
    assert.equal(state.intervals, 1);
    assert.equal(state.timers, 1);
    assert.equal(state.duplicated, 0);
    assert.equal(state.options, undefined);
    assert.equal(state.drains, 1);
    state.tick();
    assert.equal(state.drains, 2);
    state.stop();
    state.stop();
    assert.equal(state.timers, 0);
  });
}

test("current Bun defers and coalesces host wakes, ignoring pending and late delivery after stop", { timeout: 5000 }, async t => {
  const state = initializeSdkWakeup(t, { bun: "1.4.4" });
  t.after(state.stop);
  assert.equal(state.lookups, 0);
  assert.equal(state.intervals, 0);
  assert.equal(state.attempts, 1);
  assert.equal(state.drains, 1);
  const nextDrain = () => new Promise(resolve => { state.onDrain = resolve; });
  const initial = nextDrain();
  for (let i = 0; i < 1025; i++) state.wake();
  assert.equal(state.drains, 1, "Never enter Core synchronously from a wake callback");
  await initial;
  await delay(10);
  assert.equal(state.drains, 2);
  const next = nextDrain();
  state.wake();
  await next;
  state.wake();
  state.stop();
  state.stop();
  state.wake();
  await delay(10);
  assert.equal(state.drains, 3);
  assert.equal(state.detached, 1);
  assert.equal(state.intervals, 0);
});

const nativeFixture = `
// Only this temporary test library exports synthetic view registration.
export fn testInstallTransportWebview(webview_id: u32, key_byte: u8) bool {
    var token: [32]u8 = undefined;
    coreIo().random(&token);
    webview_registry_mutex.lockUncancelable(coreIo());
    defer webview_registry_mutex.unlock(coreIo());
    webview_registry.put(webview_id, .{
        .ptr = null,
        .window_id = 1,
        .host_webview_id = null,
        .renderer = .native,
        .webview_event_handler = null,
        .event_bridge_handler = null,
        .internal_bridge_handler = null,
        .secret_key = @splat(key_byte),
        .socket_token = std.fmt.bytesToHex(token, .lower),
        .socket_handle = null,
        .transport_ready = false,
        .plaintext_transport = false,
    }) catch return false;
    return true;
}
export fn testHostTransportPort() u32 {
    return host_transport_state.port;
}
export fn testHostTransportPreload(webview_id: u32) ?[*:0]u8 {
    const script = buildElectrobunPreload(webview_id, 1, "", false) orelse return null;
    return script.ptr;
}
export fn testNativeHostMessage(webview_id: u32, message: [*:0]const u8) void {
    hostBridgeQueueTrampoline(webview_id, message);
}
// Hold the Bun thread in this call while the producer fills the queue. This
// guarantees a burst larger than one turn even on a fast runtime.
export fn testNativeHostBurst(count: u32) bool {
    const Producer = struct {
        fn run(n: u32) void {
            var buffer: [16]u8 = undefined;
            for (0..n) |id| {
                const message = std.fmt.bufPrintSentinel(&buffer, "{d}", .{id}, 0) catch unreachable;
                hostBridgeQueueTrampoline(2, message.ptr);
            }
        }
    };
    const worker = std.Thread.spawn(.{}, Producer.run, .{count}) catch return false;
    worker.join();
    return true;
}
`;

function runtimeBinary() {
  if (process.env.COTTONTAIL_BINARY) return process.env.COTTONTAIL_BINARY;
  const result = spawnSync(selectHutchBinary(), ["cottontail", "path"], { encoding: "utf8" });
  assert.equal(result.status, 0, `Locate Cottontail: ${result.stderr || result.error || ""}`);
  assert.ok(result.stdout.trim(), "Hutch must return a Cottontail executable");
  return result.stdout.trim();
}

function bunRuntimeBinary() {
  const result = spawnSync(selectHutchBinary(), ["-p", "process.execPath"], {
    encoding: "utf8", env: { ...process.env, HUTCH_RUNTIME: "bun" },
  });
  assert.equal(result.status, 0, `Locate Bun: ${result.stderr || result.error || ""}`);
  const binary = result.stdout.trim();
  assert.ok(binary, "Hutch must return a Bun executable");
  const identity = spawnSync(binary, ["-e", "if (!process.versions.bun || process.versions.cottontail) process.exit(1)"], { encoding: "utf8" });
  assert.equal(identity.status, 0, "The default transport test must run real Bun");
  return binary;
}

async function buildFixture(directory, runtimeArch) {
  assert.ok(existsSync(zig), "Install the repository Zig toolchain or set ZIG_BINARY");
  const core = join(packageRoot, "src", "core");
  const source = join(directory, "main.zig");
  await writeFile(source, await readFile(join(core, "main.zig"), "utf8") + nativeFixture);
  // Keep the fixture's Zig imports in sync as Core gains new modules.
  for (const entry of await readdir(core, { withFileTypes: true })) {
    const name = entry.name;
    if (!entry.isFile() || name === "main.zig") continue;
    if (name.endsWith(".zig") || name === "updater_spawn.c" || name === "updater_spawn.h") {
      await copyFile(join(core, name), join(directory, name));
    }
  }
  const extension = process.platform === "darwin" ? "dylib" : process.platform === "win32" ? "dll" : "so";
  const library = join(directory, `libCoreTransportTest.${extension}`);
  // Both the compiler and this Node harness can differ from the executable
  // that will load this library, including x64 runtimes on Windows ARM64.
  const target = process.platform === "win32"
    ? ["-target", runtimeArch === "arm64" ? "aarch64-windows-gnu" : "x86_64-windows-gnu"]
    : [];
  const child = spawn(zig, [
    "build-lib", source, ...target, "-dynamic", "-lc", "-O", "Debug",
    "-cflags", "-std=c11", "--", join(directory, "updater_spawn.c"), `-femit-bin=${library}`,
  ], { stdio: ["ignore", "pipe", "pipe"], timeout: 540_000 });
  let output = "";
  for (const stream of [child.stdout, child.stderr]) stream.on("data", (chunk) => { output += chunk; });
  await new Promise((resolve, reject) => {
    child.once("error", reject);
    child.once("exit", (code) => code === 0 ? resolve() : reject(new Error(`Native core fixture build failed (${code}): ${output}`)));
  });
  if (process.platform === "win32") assertWindowsBinaryArchitecture(library, runtimeArch);
  return library;
}

let fixtureDirectory;
const runtimeFixtures = new Map();
before(async () => {
  // Cold cross-compilation can outlast the runtime deadline, especially with
  // an emulated compiler selected by a development override. Resolve peers
  // first, then compile once per actual runtime architecture with its own bound;
  // each transport test below retains its independent 90-second deadline.
  fixtureDirectory = await mkdtemp(join(tmpdir(), "electrobun-core-transport-"));
  const runtimes = runtimeNames.map(name => {
    const binary = name === "Bun" ? bunRuntimeBinary() : runtimeBinary();
    return { name, binary, arch: process.platform === "win32" ? windowsBinaryArchitecture(binary) : process.arch };
  });
  const builds = await Promise.allSettled([...new Set(runtimes.map(runtime => runtime.arch))].map(async arch => {
    const directory = join(fixtureDirectory, arch);
    await mkdir(directory);
    return [arch, await buildFixture(directory, arch)];
  }));
  // Let every compiler finish before cleanup, even if one target fails.
  for (const build of builds) if (build.status === "rejected") throw build.reason;
  const libraries = new Map(builds.map(build => build.value));
  for (const { name, binary, arch } of runtimes) runtimeFixtures.set(name, { binary, library: libraries.get(arch) });
}, { timeout: 600_000 });
after(async () => {
  if (fixtureDirectory) {
    await rm(fixtureDirectory, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
  }
});

function startPeer(binary, library, keyByte, port = 0, mode = "poll", transport = "websocket") {
  const child = spawn(binary, [join(packageRoot, "scripts", "fixtures", "core-host-transport-peer.ts"), library, String(keyByte), String(port), mode, transport], { stdio: ["pipe", "pipe", "pipe"] });
  let stderr = "";
  let nextId = 0;
  const pending = new Map();
  const notifications = [];
  child.stderr.on("data", (chunk) => { stderr += chunk; });
  let readyResolve;
  let readyReject;
  const ready = new Promise((resolve, reject) => { readyResolve = resolve; readyReject = reject; });
  const readyTimeout = setTimeout(() => readyReject(new Error(`Core peer did not start: ${stderr}`)), 10_000);
  const lines = createInterface({ input: child.stdout });
  lines.on("line", (line) => {
    try {
      const message = JSON.parse(line);
      if (typeof message.started === "boolean") {
        clearTimeout(readyTimeout);
        readyResolve(message);
      } else {
        const request = pending.get(message.id);
        if (request) { pending.delete(message.id); clearTimeout(request.timer); request.resolve(message); }
        else if (message.id === "wake") notifications.push(message);
      }
    } catch (error) { readyReject(error); }
  });
  let finished = false;
  const exited = new Promise((resolve) => {
    const settle = (error) => {
      if (finished) return;
      finished = true;
      clearTimeout(readyTimeout);
      readyReject(error);
      for (const request of pending.values()) { clearTimeout(request.timer); request.reject(error); }
      pending.clear();
      resolve();
    };
    child.once("exit", (code, signal) => settle(new Error(`Core peer exited (${code ?? signal}): ${stderr}`)));
    child.once("error", settle);
  });
  function receive(id, command) {
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        pending.delete(id);
        reject(new Error(`Core peer ${command?.type ?? "wake"} timed out: ${stderr}`));
      }, 3_000);
      pending.set(id, { resolve, reject, timer });
      if (command) child.stdin.write(`${JSON.stringify({ id, ...command })}\n`);
    });
  }
  return {
    ready,
    drain: (closeWatcher = false, nativeMessages = []) => receive(++nextId, { type: "drain", closeWatcher, nativeMessages }),
    burst: count => receive(++nextId, { type: "burst", count }),
    detach: () => receive(++nextId, { type: "detach" }),
    // Unsolicited callback delivery. Waiting here never sends a peer command.
    nextWake: () => notifications.shift() ?? receive("wake"),
    async stop() {
      if (!finished) {
        if (mode === "callback") child.stdin.end('{"type":"stop"}\n');
        else child.kill("SIGTERM");
        await Promise.race([exited, delay(1_000, undefined, { ref: false })]);
      }
      if (!finished) {
        child.kill("SIGKILL");
        await Promise.race([exited, delay(1_000, undefined, { ref: false })]);
      }
      lines.close();
      child.stdin.destroy();
      child.stdout.destroy();
      child.stderr.destroy();
      if (!finished) throw new Error("Core test peer did not exit after SIGKILL");
      if (mode === "callback") assert.equal(child.exitCode, 0, `Callback peer teardown failed: ${stderr}`);
    },
  };
}

async function connect(port, token) {
  const socket = new WebSocket(`ws://127.0.0.1:${port}/socket?webviewId=2`, `electrobun-rpc.${token}`);
  try {
    await new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error("Native WebSocket handshake timed out")), 3_000);
      socket.addEventListener("open", () => { clearTimeout(timer); resolve(); }, { once: true });
      socket.addEventListener("error", () => { clearTimeout(timer); reject(new Error("Native WebSocket handshake failed")); }, { once: true });
    });
    return socket;
  } catch (error) { socket.close(); throw error; }
}

function encryptedRequest(keyByte, id, owner) {
  const message = { type: "request", id, method: "identity", params: { owner } };
  const iv = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", Buffer.alloc(32, keyByte), iv);
  const encrypted = Buffer.concat([cipher.update(JSON.stringify(message)), cipher.final()]);
  return JSON.stringify({ encryptedData: encrypted.toString("base64"), iv: iv.toString("base64"), tag: cipher.getAuthTag().toString("base64") });
}

async function rawUpgrade(port, { token, webviewId = 2, origin = "https://untrusted.example" } = {}) {
  const socket = createConnection({ host: "127.0.0.1", port });
  socket.setTimeout(3_000, () => socket.destroy(new Error("Upgrade timed out")));
  return await new Promise((resolve, reject) => {
    let response = "";
    socket.once("error", reject);
    socket.once("connect", () => socket.write([
      `GET /socket?webviewId=${webviewId} HTTP/1.1`,
      `Host: 127.0.0.1:${port}`, "Upgrade: websocket", "Connection: Upgrade",
      "Sec-WebSocket-Version: 13", `Sec-WebSocket-Key: ${randomBytes(16).toString("base64")}`,
      `Origin: ${origin}`,
      ...(token === undefined ? [] : [`Sec-WebSocket-Protocol: electrobun-rpc.${token}`]), "", "",
    ].join("\r\n")));
    const onData = chunk => {
      response += chunk.toString("ascii");
      if (!response.includes("\r\n\r\n")) return;
      socket.off("data", onData);
      socket.setTimeout(0);
      resolve({ socket, status: Number(response.split(" ")[1]), response });
    };
    socket.on("data", onData);
  });
}

for (const runtime of runtimeNames) {
test(`${runtime}: native-only RPC initializes without binding a listener and retains native message queues`, { timeout: 90_000 }, async () => {
  const occupiedPort = createServer();
  await new Promise((resolve, reject) => {
    occupiedPort.once("error", reject);
    occupiedPort.listen(0, "127.0.0.1", resolve);
  });
  let peer;
  try {
    const { binary, library } = runtimeFixtures.get(runtime);
    peer = startPeer(binary, library, 17, occupiedPort.address().port, "poll", "native");
    const ready = await peer.ready;
    assert.equal(ready.started, true, "Native mode must not depend on binding the requested port");
    assert.equal(ready.port, 0);
    assert.equal(ready.preloadPort, 0, "The browser must not attempt a WebSocket connection");
    assert.equal(ready.transportChangeAccepted, false, "A running app must not silently switch transports");
    assert.equal(ready.sameTransportAccepted, true, "Repeated configuration remains idempotent");
    assert.equal(ready.socketSendAccepted, false, "Host sends select native execution instead of queueing socket frames");
    const messages = [
      { type: "request", id: 1, method: "echo", params: "hello" },
      { type: "request", id: 2, method: "echo", params: "世界🐇".repeat(128 * 1024) },
      { type: "response", id: 3, error: { message: "intentional" } },
    ];
    const received = await peer.drain(false, messages);
    assert.deepEqual(received.messages, messages.map(message => ({ webviewId: 2, message })));
    assert.equal(received.debug.socketListenerStarted, false);
    assert.equal(received.debug.socketPort, 0);
    assert.equal(received.debug.connections, 0);
    assert.equal(received.debug.socketWriteWorkerStarted, false);
    assert.deepEqual((await peer.drain()).messages, [], "Native queue draining must not redeliver messages");
  } finally {
    await peer?.stop();
    await new Promise(resolve => occupiedPort.close(resolve));
  }
});

test(`${runtime}: upgrades require a preload token and cannot replace a live transport`, { timeout: 90_000 }, async () => {
  let peer, live;
  try {
    const { binary, library } = runtimeFixtures.get(runtime);
    peer = startPeer(binary, library, 17);
    const ready = await peer.ready;
    assert.match(ready.token, /^[a-f0-9]{64}$/);
    assert.notEqual(ready.token, Buffer.alloc(32, 17).toString("hex"), "Authentication must not expose the AES key");
    for (const options of [{}, { token: "0".repeat(64) }, { token: ready.token, webviewId: 999 }, { token: ready.token.slice(1) }]) {
      const attempt = await rawUpgrade(ready.port, options);
      attempt.socket.destroy();
      assert.equal(attempt.status, 403, "IDs, a foreign origin, and malformed credentials do not authorize a socket");
    }
    live = await connect(ready.port, ready.token);
    assert.equal(live.protocol, `electrobun-rpc.${ready.token}`);
    for (const token of [ready.token, "f".repeat(64)]) {
      const attempt = await rawUpgrade(ready.port, { token });
      attempt.socket.destroy();
      assert.equal(attempt.status, token === ready.token ? 409 : 403);
    }
    live.send(encryptedRequest(17, 101, "original"));
    let received;
    const deadline = Date.now() + 3_000;
    do { await delay(20); received = await peer.drain(); } while (!received.messages.length && Date.now() < deadline);
    assert.equal(received.messages[0]?.message.id, 101, "Rejected upgrades must not displace the original transport");
    await new Promise(resolve => { live.addEventListener("close", resolve, { once: true }); live.close(); });
    live = await connect(ready.port, ready.token);
    assert.equal(live.readyState, WebSocket.OPEN, "A closed transport releases its claim for navigation/reconnect");
  } finally { live?.close(); await peer?.stop(); }
});

test(`${runtime}: oversized frame lengths are rejected before allocating or receiving the body`, { timeout: 90_000 }, async () => {
  let peer, raw;
  try {
    const { binary, library } = runtimeFixtures.get(runtime);
    peer = startPeer(binary, library, 17);
    const ready = await peer.ready;
    raw = await rawUpgrade(ready.port, { token: ready.token });
    assert.equal(raw.status, 101);
    // Advertise 32 MiB + 1 without providing a mask or body. The server must
    // reject the header immediately instead of allocating and waiting for it.
    const header = Buffer.alloc(10);
    header[0] = 0x81;
    header[1] = 0xff;
    header.writeBigUInt64BE(BigInt(32 * 1024 * 1024 + 1), 2);
    await new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error("Oversized frame was not rejected")), 3_000);
      raw.socket.once("close", () => { clearTimeout(timer); resolve(); });
      raw.socket.write(header);
    });
    const live = await connect(ready.port, ready.token);
    live.close();
    assert.deepEqual((await peer.drain()).messages, []);
  } finally { raw?.socket.destroy(); await peer?.stop(); }
});
}

test("Bun: background queue wakes survive idle, yield during bursts and detach cleanly", { timeout: 90_000 }, async () => {
  const { binary, library } = runtimeFixtures.get("Bun");
  const peer = startPeer(binary, library, 17, 0, "callback");
  let socket;
  try {
    const ready = await peer.ready;
    assert.equal(ready.started, true);
    socket = await connect(ready.port, ready.token);
    async function separatedRequest(id, continuations) {
      await delay(100);
      socket.send(encryptedRequest(17, id, "background"));
      const result = await peer.nextWake();
      assert.equal(result.wakeups, id, "each separated enqueue must wake Bun exactly once");
      assert.equal(result.continuations, continuations, "idle periods must not schedule additional drains");
      assert.deepEqual(result.messages, [{
        webviewId: 2, message: { type: "request", id, method: "identity", params: { owner: "background" } },
      }]);
    }
    await separatedRequest(1, 0);
    await separatedRequest(2, 0);

    const count = 4 * 256 + 1;
    await peer.burst(count);
    const burst = await peer.nextWake();
    assert.equal(burst.wakeups, 3, "a nonempty queue should coalesce a whole producer burst");
    assert.equal(burst.continuations, 1, "the final message needs a second turn without another edge");
    assert.deepEqual(burst.messages, Array.from({ length: count }, (_, message) => ({ webviewId: 2, message })));
    await separatedRequest(4, 1);

    const detached = await peer.detach();
    assert.equal(detached.wakeups, 4);
    await peer.burst(2);
    await delay(100); // Allow any incorrectly retained callback to arrive before checking the fallback.
    const fallback = await peer.drain();
    assert.equal(fallback.wakeups, detached.wakeups, "no callbacks should be posted after detaching");
    assert.deepEqual(fallback.messages, [{ webviewId: 2, message: 0 }, { webviewId: 2, message: 1 }]);
    assert.deepEqual((await peer.drain()).messages, [], "fallback must consume each message once");
  } finally {
    socket?.close();
    await peer.stop();
  }
});

for (const mode of ["detach", "exit-attached"]) {
  test(`Bun: the host wake keeps an idle SDK worker alive and retires on ${mode}`, () => {
    const { binary, library } = runtimeFixtures.get("Bun");
    const fixture = join(packageRoot, "scripts", "fixtures", "core-host-wake-lifetime.ts");
    const result = spawnSync(binary, [fixture, library, mode], {
      encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], timeout: 10_000, killSignal: "SIGKILL",
    });
    assert.ifError(result.error);
    assert.equal(result.status, 0, `Bun wake worker failed (${result.signal}): ${result.stderr}`);
    assert.equal(result.stdout.trim(), "delivered twice; detached and exited");
  });
}

if (runtimeNames.includes("Cottontail")) {
test("readiness survives idle periods and closing its stream preserves core draining", { timeout: 90_000, skip: process.platform === "win32" }, async () => {
  let peer, socket;
  try {
    const { binary, library } = runtimeFixtures.get("Cottontail");
    peer = startPeer(binary, library, 17, 0, "readiness");
    const ready = await peer.ready;
    socket = await connect(ready.port, ready.token);
    for (let id = 1; id <= 3; id++) {
      await delay(100); // Empty nonblocking pipe must not fail or stop watching.
      socket.send(encryptedRequest(17, id, "readiness"));
      let result;
      const deadline = Date.now() + 3000;
      do { await delay(20); result = await peer.drain(); } while (result.messages.length === 0 && Date.now() < deadline);
      assert.equal(result.messages[0]?.message.id, id);
      assert.ok(result.wakeups >= id, "every separated notification must reach the readiness listener");
    }
    await peer.drain(true); // Also asserts the core-owned descriptor is still valid.
    socket.send(encryptedRequest(17, 4, "fallback"));
    await delay(100);
    assert.equal((await peer.drain()).messages[0]?.message.id, 4, "fallback can drain after the stream closes");
  } finally {
    socket?.close();
    await peer?.stop();
  }
});
}

for (const runtime of runtimeNames) {
test(`${runtime}: two native cores own distinct loopback ports and decrypt only their own webview RPC`, { timeout: 90_000 }, async () => {
  const peers = [];
  const sockets = [];
  try {
    const { binary, library } = runtimeFixtures.get(runtime);
    const a = startPeer(binary, library, 17);
    peers.push(a);
    const readyA = await a.ready;
    assert.equal(readyA.started, true);
    const b = startPeer(binary, library, 34);
    peers.push(b);
    const readyB = await b.ready;
    assert.equal(readyB.started, true);
    assert.notEqual(readyA.port, readyB.port, "Independent hosts must not share a listener even though both have webview ID 2");

    const occupied = startPeer(binary, library, 51, readyA.port);
    peers.push(occupied);
    assert.deepEqual(await occupied.ready, { started: false }, "An explicitly occupied port must fail instead of sharing another host's connections");

    for (const [peer, port, token, key, owner] of [[a, readyA.port, readyA.token, 17, "A"], [b, readyB.port, readyB.token, 34, "B"]]) {
      const socket = await connect(port, token);
      sockets.push(socket);
      for (let id = 1; id <= 8; id++) socket.send(encryptedRequest(key, id, owner));
      const received = [];
      const deadline = Date.now() + 3_000;
      let debug;
      while (received.length < 8 && Date.now() < deadline) {
        const response = await peer.drain();
        received.push(...response.messages);
        debug = response.debug;
        if (received.length < 8) await delay(20);
      }
      assert.deepEqual(received, Array.from({ length: 8 }, (_, index) => ({
        webviewId: 2, message: { type: "request", id: index + 1, method: "identity", params: { owner } },
      })), `Host ${owner} must own and decrypt every request addressed to its port`);
      assert.equal(debug.decryptErrors, 0);
      assert.equal(debug.decryptOk, 8);
      const other = await (peer === a ? b : a).drain();
      assert.deepEqual(other.messages, [], "Requests must not enter the other process's native queue");
    }
  } finally {
    for (const socket of sockets) socket.close();
    await Promise.all(peers.map((peer) => peer.stop()));
  }
});

}
