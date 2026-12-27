import assert from "node:assert/strict";
import { existsSync, mkdtempSync, readFileSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import test from "node:test";
import { testWgpuTemplates } from "./test-wgpu-templates.mjs";

test("native WebGPU tests stage the checked-in apps and SDKs and require a passing ownership case", t => {
  const packageRoot = resolve(import.meta.dirname, "..");
  const executionRoot = mkdtempSync(join(tmpdir(), "wgpu templates "));
  t.after(() => rmSync(executionRoot, { recursive: true, force: true }));
  const env = { RUSTC: "vendored rustc", ELECTROBUN_TEST_ZIG: "vendored zig" };
  const goEnv = { ...env, CGO_ENABLED: "1", CC: '"vendored zig" cc -target aarch64-windows-gnu' };
  const calls = [];
  testWgpuTemplates({
    packageRoot, executionRoot, go: "vendored go", cargo: "vendored cargo", zig: env.ELECTROBUN_TEST_ZIG, env, goEnv,
    run(label, binary, args, cwd, childEnv, expected) {
      calls.push({ binary, args, cwd, childEnv, expected });
    },
  });
  assert.deepEqual(calls.map(call => call.binary), ["vendored go", "vendored cargo", "vendored zig"]);
  const [maze, flock, zig] = calls;
  for (const [command, name, language, source] of [
    [maze, "go-maze-wgpu", "go", "electrobun.go"], [flock, "rust-flock-wgpu", "rust", "electrobun.rs"],
  ]) {
    assert.equal(command.cwd, join(executionRoot, name));
    const sdk = join(command.cwd, ".hutch/devkit", language + "-sdk");
    assert.deepEqual(readFileSync(join(sdk, source)), readFileSync(join(packageRoot, "src/sdks", language, source)));
    assert.ok(!existsSync(join(sdk, "target")));
    assert.ok(!existsSync(join(command.cwd, "src/mainview")));
  }
  assert.deepEqual(maze.args, ["test", "./src/go", "-count=1", "-v"]);
  assert.equal(maze.childEnv, goEnv);
  assert.ok(existsSync(join(maze.cwd, "src/go/internal/wgpuprobe/probe.go")));
  assert.ok(!readdirSync(join(maze.cwd, ".hutch/devkit/go-sdk")).some(file => file.endsWith("_test.go")));
  assert.match("--- PASS: TestMazeRendererOwnsPartialAndCompletePipelines (0.00s)", maze.expected);
  assert.doesNotMatch("ok  example  0.02s [no tests to run]", maze.expected);
  assert.deepEqual(flock.args, ["test", "--locked", "--offline"]);
  assert.deepEqual(flock.childEnv, { ...env, CARGO_TARGET_DIR: join(flock.cwd, "target") });
  assert.deepEqual(readFileSync(join(flock.cwd, "Cargo.lock")),
    readFileSync(join(packageRoot, "../templates/rust-flock-wgpu/Cargo.lock")));
  assert.match("test partial_and_complete_pipelines_release_each_owned_reference_once ... ok", flock.expected);
  assert.doesNotMatch("test result: ok. 0 passed", flock.expected);
  assert.equal(zig.cwd, executionRoot);
  assert.equal(zig.childEnv, env);
  assert.deepEqual(zig.args, ["test", "--dep", "electrobun", "-Mroot=templates/zig-wgpu/src/zig/main.zig",
    "-Melectrobun=package/src/sdks/zig/electrobun.zig", "-lc", "--test-filter", "Mandelbrot pipeline"]);
  for (const arg of zig.args.filter(arg => arg.startsWith("-M"))) assert.ok(existsSync(join(zig.cwd, arg.split("=")[1])));
  assert.match("1/1 main.test.Mandelbrot pipeline releases partial resources and transfers completed buffers...OK\r\n", zig.expected);
  assert.doesNotMatch("All 0 tests passed.", zig.expected);
});
