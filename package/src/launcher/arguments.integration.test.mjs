import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { copyFile, mkdir, mkdtemp, readFile, rm, stat, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { selectHutchBinary } from "../../scripts/hutch-launcher.mjs";
import test from "node:test";
import { preloadCommand } from "./appWorker.ts";

// Run against a freshly built launcher using ELECTROBUN_TEST_LAUNCHER. A copied
// Node binary independently records the argv and stdin received by each runtime shape;
// no Electrobun UI, native wrapper, or display server is needed.
const launcher = process.env.ELECTROBUN_TEST_LAUNCHER
  ? resolve(process.env.ELECTROBUN_TEST_LAUNCHER)
  : undefined;
const extension = process.platform === "win32" ? ".exe" : "";
const applicationArgs = ["--headless", "--settings-file", "a path/é.json", "", 'quote"and\\slash', "C:\\directory with space\\", 'slash before\\"quote',
  ...(process.platform === "linux" ? [] : ["--automation"]), "--automation=true", "--", "--automation", "tail"];
const secret = `enrollment-test-secret-${randomBytes(18).toString("hex")}`;
const stdinPayload = Buffer.from(JSON.stringify({ apiKey: secret, machineName: "café 雪 🚀", startup: { openWindow: false } }) + "\n");
const digest = bytes => createHash("sha256").update(bytes).digest("hex");
const reportScript = `
  const stdin = require('node:fs').readFileSync(0);
  require('node:fs').writeFileSync(process.env.ARGUMENTS_REPORT, JSON.stringify({
    args: process.argv.slice(process.env.ARGUMENTS_OFFSET),
    automation: process.env.ELECTROBUN_WEBKIT_AUTOMATION ?? null,
    stdinSha256: require('node:crypto').createHash('sha256').update(stdin).digest('hex'),
    stdinLength: stdin.length,
  }), { mode: 0o600 });
`;

test("Linux LD_PRELOAD restarts the standalone binary without its virtual main.js", () => {
  const executable = "/opt/Application/bin/bun";
  assert.deepEqual(preloadCommand(true, executable, ["bun", "/$bunfs/root/main.js", ...applicationArgs]),
    { executable, args: applicationArgs });
  assert.deepEqual(preloadCommand(false, executable, ["bun", "main.js", "--smol"], ["--smol"]),
    { executable: "bun", args: ["--smol", "main.js", "--smol"] });
  for (const runtime of ["bun", "cottontail"]) {
    const script = "/opt/Application/Resources/main.js";
    assert.deepEqual(preloadCommand(false, executable, [runtime, script, ...applicationArgs]),
      { executable: runtime, args: [script, ...applicationArgs] });
  }
});

const variants = [
  ...["zig", "rust", "go", "odin", "bun", "cottontail", "spark", "hop"].map(mainProcess => ({ mainProcess })),
  { mainProcess: "spark", fast: true },
  { mainProcess: "bun", aot: true },
];
for (const channel of ["dev", "canary"]) for (const { mainProcess, fast, aot } of variants) {
  test(`${channel} launcher forwards exact arguments and stdin to ${mainProcess}${fast ? " releaseFast" : aot ? " AOT" : ""}, including launches without input`, {
    skip: !launcher, timeout: 60_000,
  }, async () => {
    const directory = await mkdtemp(join(tmpdir(), "electrobun arguments é "));
    try {
      const bin = join(directory, "bin");
      const resources = join(directory, "Resources");
      const isScript = !aot && ["bun", "cottontail", "spark", "hop"].includes(mainProcess);
      const portable = process.platform === "win32" && channel === "canary" && mainProcess === "bun" && !aot;
      const executable = portable ? join(directory, "Branded App.exe") : join(bin, `launcher${extension}`);
      const metadata = aot ? { mainProcess, bunAotVersion: 1 } : { mainProcess };
      await Promise.all([mkdir(bin), mkdir(resources)]);
      await Promise.all([
        copyFile(launcher, executable),
        copyFile(process.execPath, join(bin, `${isScript || aot ? mainProcess : "main"}${extension}`)),
        writeFile(join(resources, "build.json"), JSON.stringify(metadata)),
        // This unmanaged fixture must never register an installed application.
        writeFile(join(resources, "version.json"), JSON.stringify({ channel, packageTarget: portable ? "portable" : undefined })),
        isScript && writeFile(join(resources, "main.js"), reportScript),
      ]);
      const env = {
        ...process.env,
        ARGUMENTS_OFFSET: isScript ? "2" : "1",
      };
      if ((mainProcess === "spark" || mainProcess === "hop")) {
        // Node is the stand-in runtime. Inspect argv and stdin before its
        // module loader tries to execute the guest as a Node Wasm module.
        const guest = fast ? "spark-guest." + ({win32:"dll",darwin:"dylib",linux:"so"})[process.platform] : "main.wasm";
        if (fast) await writeFile(join(bin, guest), "");
        const preload = join(resources, "report.cjs");
        await writeFile(preload, `
          require("node:assert/strict").equal(require("node:path").basename(process.argv[1]), ${JSON.stringify(guest)});
          ${reportScript}
          process.exit(0);
        `);
        env.NODE_OPTIONS = `--require=${JSON.stringify(preload)}`;
      }
      delete env.ELECTROBUN_WEBKIT_AUTOMATION;
      // Exercise Windows production spawning even if the caller normally forces
      // console mode. The other platforms still cover both release channels.
      delete env.ELECTROBUN_CONSOLE;
      for (const scenario of [
        { name: "private-json", stdin: "pipe", input: stdinPayload, args: applicationArgs, automation: true },
        { name: "empty-pipe", stdin: "pipe", input: Buffer.alloc(0), args: [], automation: false },
        { name: "ignored-stdin", stdin: "ignore", input: undefined, args: [], automation: false },
      ]) {
        env.ARGUMENTS_REPORT = join(directory, `${scenario.name}.json`);
        const args = [
          ...(process.platform === "linux" && scenario.automation ? ["--automation"] : []),
          ...(isScript ? [] : ["--eval", reportScript, "--"]),
          ...scenario.args,
        ];
        const result = spawnSync(executable, args, {
          cwd: directory, env, encoding: "utf8", timeout: 15_000, windowsHide: true,
          stdio: [scenario.stdin, "pipe", "pipe"], input: scenario.input,
        });
        assert.ifError(result.error);
        assert.equal(result.status, 0, `${scenario.name}: ${result.stderr}`);
        const actual = JSON.parse(await readFile(env.ARGUMENTS_REPORT, "utf8"));
        assert.deepEqual(actual.args, scenario.args, scenario.name);
        assert.equal(actual.automation, process.platform === "linux" && scenario.automation ? "1" : null, scenario.name);
        const expectedInput = scenario.input ?? Buffer.alloc(0);
        assert.equal(actual.stdinLength, expectedInput.length, `${scenario.name}: stdin byte length`);
        assert.equal(actual.stdinSha256, digest(expectedInput), `${scenario.name}: exact stdin bytes`);
        const output = `${result.stdout}${result.stderr}`;
        assert.ok(!output.includes(secret), "stdin secrets must not be logged");
        assert.ok(!output.includes(stdinPayload.toString("utf8")), "stdin payload must not be echoed");
        assert.ok(!output.includes("a path/é.json"), "application settings must not be logged");
        if (process.platform !== "win32") assert.equal((await stat(env.ARGUMENTS_REPORT)).mode & 0o777, 0o600);
      }
    } finally {
      await rm(directory, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
    }
  });
}

// Unlike the stand-in runtime above, exercise the actual script launcher and
// Bun Worker. A minimal native-core stub permits headless execution on Linux.
function bunRuntimeBinary() {
  let binary = process.env.ELECTROBUN_TEST_BUN;
  if (!binary) {
    const result = spawnSync(selectHutchBinary(), ["-p", "process.execPath"], {
      cwd: fileURLToPath(new URL("../../", import.meta.url)),
      env: { ...process.env, HUTCH_RUNTIME: "bun", HUTCH_NO_UPDATE_CHECK: "1" },
      encoding: "utf8",
      timeout: 30_000,
    });
    assert.ifError(result.error);
    assert.equal(result.status, 0, `Locate Bun: ${result.stderr}`);
    binary = result.stdout.trim();
    assert.ok(binary, "Hutch must return a Bun executable");
  }
  binary = resolve(binary);
  const identity = spawnSync(binary, [
    "-e", "if (!process.versions.bun || process.versions.cottontail) process.exit(1)",
  ], { encoding: "utf8", timeout: 15_000 });
  assert.ifError(identity.error);
  assert.equal(identity.status, 0, "The Worker argument test must run real Bun");
  return binary;
}

test("Linux launcher forwards application arguments into the Bun Worker", {
  skip: process.platform !== "linux" ? "headless native stub requires Linux"
    : !launcher ? "set ELECTROBUN_TEST_LAUNCHER" : false,
  timeout: 60_000,
}, async (t) => {
  const bun = bunRuntimeBinary();
  const directory = await mkdtemp(join(tmpdir(), "electrobun-worker-arguments-"));
  const bin = join(directory, "bin");
  const resources = join(directory, "Resources");
  const app = join(resources, "app", "bun");
  const report = join(directory, "worker-argv.json");
  const worker = join(app, "index.js");
  const script = join(resources, "main.js");
  const source = fileURLToPath(new URL("./main.ts", import.meta.url));
  const core = join(directory, "core-stub.c");
  function run(command, args, options = {}) {
    const result = spawnSync(command, args, { cwd: directory, encoding: "utf8", timeout: 15_000, ...options });
    assert.ifError(result.error);
    assert.equal(result.status, 0, result.stdout + result.stderr);
  }
  try {
    await Promise.all([mkdir(bin), mkdir(app, { recursive: true })]);
    await Promise.all([
      copyFile(launcher, join(bin, "launcher")),
      copyFile(bun, join(bin, "bun")),
      writeFile(join(resources, "build.json"), JSON.stringify({ mainProcess: "bun" })),
      writeFile(worker, `
        import { writeFileSync } from "node:fs";
        writeFileSync(process.env.WORKER_ARGV_REPORT, JSON.stringify(process.argv));
      `),
      writeFile(core, `
        #include <stdint.h>
        #include <stdbool.h>
        bool electrobun_core_prepare_js_host(void) {
          return true;
        }
        int32_t electrobun_core_run_main_thread(const char *id, const char *name, const char *channel, int32_t flags) {
          return 0;
        }
        const char *electrobun_core_last_error(void) {
          return "";
        }
      `),
    ]);
    run(bun, ["build", source, "--target", "bun", "--outfile", script]);
    run("cc", ["-shared", "-fPIC", "-o", join(bin, "libElectrobunCore.so"), core]);

    const args = ["--hello", "myapp://open/a%20b", ...applicationArgs];
    for (const channel of ["dev", "canary"]) {
      // This unmanaged fixture must never register an installed application.
      await writeFile(join(resources, "version.json"), JSON.stringify({ channel }));
      for (const [name, inputs] of [["no application arguments", []], ["exact application arguments", args]]) {
        await t.test(`${channel}: ${name}`, async () => {
          await rm(report, { force: true });
          run(join(bin, "launcher"), inputs, {
            env: { ...process.env, WORKER_ARGV_REPORT: report },
            stdio: ["ignore", "pipe", "pipe"],
          });
          const argv = JSON.parse(await readFile(report, "utf8"));
          // Keep Bun's executable and Worker entrypoint in positions 0 and 1;
          // only the application arguments should be appended.
          assert.deepEqual(argv, [join(bin, "bun"), worker, ...inputs]);
        });
      }
    }
  } finally {
    await rm(directory, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  }
});
