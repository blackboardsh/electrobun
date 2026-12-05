import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import {
  createNativeSdkArchitecturePlan,
  validateNativeSdkArchitectureOutput,
} from "./native-sdk-architecture-policy.mjs";

const plan = createNativeSdkArchitecturePlan({ platform: "win32", arch: "arm64" });
const example = plan[0];
function markers({ sdk, name } = example) {
  return [
    `[kitchen ${sdk}] auto-running test: ${name}`,
    `[kitchen ${sdk}] running test: ${name}`,
    `[kitchen ${sdk}] completed test: ${name} -> passed`,
    `[kitchen ${sdk}] auto-run complete; exiting with code 0`,
  ];
}
function validate(output, overrides = {}) {
  return validateNativeSdkArchitectureOutput({ ...example, output, exitCode: 0, ...overrides });
}

test("all six targets retain every supported native SDK and three concrete ABI cases", () => {
  for (const platform of ["darwin", "linux", "win32"]) {
    for (const arch of ["x64", "arm64"]) {
      const selected = createNativeSdkArchitecturePlan({ platform, arch });
      const sdks = platform === "win32" && arch === "arm64"
        ? ["zig", "rust", "go"] : ["zig", "rust", "go", "odin"];
      assert.deepEqual([...new Set(selected.map(({ sdk }) => sdk))], sdks);
      assert.equal(selected.length, sdks.length * 3);
      assert.equal(new Set(selected.map(({ name }) => name)).size, selected.length);
      for (const sdk of sdks) {
        assert.deepEqual(selected.filter((entry) => entry.sdk === sdk).map(({ name }) => name.replace(/ \([^()]+\)$/, "")), [
          "Window setFrame", "Window resize event", "clipboardWriteText and clipboardReadText",
        ]);
      }
    }
  }
});

test("unknown or incomplete targets cannot silently select an empty or substitute suite", () => {
  for (const target of [undefined, {}, { platform: "windows", arch: "arm64" },
    { platform: "win32", arch: "aarch64" }, { platform: "linux", arch: "ia32" }]) {
    assert.throws(() => createNativeSdkArchitecturePlan(target), /Unsupported/);
  }
});

test("plans are independent of mutations by a caller", () => {
  const first = createNativeSdkArchitecturePlan({ platform: "linux", arch: "arm64" });
  first[0].name = "unrelated test";
  first.pop();
  assert.equal(createNativeSdkArchitecturePlan({ platform: "linux", arch: "arm64" }).length, 12);
  assert.equal(createNativeSdkArchitecturePlan({ platform: "linux", arch: "arm64" })[0].name, example.name);
});

test("every selected display name remains registered in its native Kitchen implementation", () => {
  const extensions = { zig: "zig", rust: "rs", go: "go", odin: "odin" };
  for (const entry of createNativeSdkArchitecturePlan({ platform: "linux", arch: "x64" })) {
    const source = readFileSync(new URL(`../../kitchen/src/${entry.sdk}/main.${extensions[entry.sdk]}`, import.meta.url), "utf8");
    const name = entry.name.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const registration = entry.sdk === "go"
      ? new RegExp(`test\\("[^"\\n]+", "${name}",`)
      : new RegExp(`\\bname\\s*[:=]\\s*"${name}"`);
    assert.match(source, registration, entry.name);
  }
});

test("all SDKs accept exact raw and matrix-prefixed native evidence with CRLF", () => {
  for (const entry of createNativeSdkArchitecturePlan({ platform: "linux", arch: "arm64" })) {
    for (const prefix of ["", `[${entry.sdk}-native] `, `[${entry.sdk}-cef] `]) {
      const output = ["launcher initialization", ...markers(entry).map((line) => prefix + line), "launcher cleanup"].join("\r\n");
      assert.deepEqual(validate(output, entry), { ...entry, status: "passed" });
    }
  }
});

test("zero exit and an aggregate success claim cannot replace actual selected-test evidence", () => {
  for (const output of ["", "all tests passed", "0 failures", markers().at(-1), markers()[2]]) {
    assert.throws(() => validate(output), /exactly one ordered/);
  }
  assert.throws(() => validate(undefined), /missing native output/);
});

test("each marker is required, unique, and ordered", () => {
  const lines = markers();
  for (let index = 0; index < lines.length; index++) {
    assert.throws(() => validate(lines.filter((_, item) => item !== index).join("\n")), /exactly one ordered/);
    assert.throws(() => validate([...lines, lines[index]].join("\n")), /exactly one ordered/);
  }
  assert.throws(() => validate([lines[1], lines[0], ...lines.slice(2)].join("\n")), /exactly one ordered/);
});

test("a passing requested case inside a full or additional test run is rejected", () => {
  const output = markers().join("\n");
  for (const extra of [
    "[kitchen zig] auto-running all automated tests",
    "[kitchen zig] running test: Window close event (Zig)",
    "[kitchen zig] completed test: Window close event (Zig) -> passed",
  ]) assert.throws(() => validate(`${extra}\n${output}`), /exactly one ordered/);
});

test("wrong names, SDKs, and unregistered requested cases cannot satisfy selection", () => {
  assert.throws(() => validate(markers(plan[1]).join("\n")), /exactly one ordered/);
  assert.throws(() => validate(markers(plan[3]).join("\n")), /unexpected SDK/);
  assert.throws(() => validate(markers().join("\n"), { sdk: "bun" }), /Unknown/);
  assert.throws(() => validate(markers().join("\n"), { name: "Window close event (Zig)" }), /Unknown/);
});

test("failure, skip, and malformed completion status cannot become a pass", () => {
  for (const status of ["failed", "skipped", "pass", "passed (skipped)", "passed -> failed"]) {
    assert.throws(() => validate(markers().join("\n").replace("-> passed", `-> ${status}`)));
  }
  for (const diagnostic of [
    "[kitchen zig] failed test: Window setFrame (Zig): callback missing",
    "[kitchen zig] failed to find auto-run test: Window setFrame (Zig)",
    "[kitchen zig] skip: unsupported platform",
  ]) assert.throws(() => validate(`${markers().join("\n")}\n${diagnostic}`), /failure or skip/);
});

test("the actual process result and its final native exit marker must both succeed", () => {
  const output = markers().join("\n");
  for (const exitCode of [undefined, null, "0", 1, 130]) {
    assert.throws(() => validate(output, { exitCode }), /did not exit successfully/);
  }
  assert.throws(() => validate(output, { signal: "SIGTERM" }), /did not exit successfully/);
  assert.throws(() => validate(output.replace("code 0", "code 1")), /exactly one ordered/);
});

test("embedded or mismatched-prefix markers cannot masquerade as native evidence", () => {
  for (const prefix of ["renderer says: ", "[rust-native] ", "[unrelated] "]) {
    assert.throws(() => validate(markers().map((line) => prefix + line).join("\n")), /prefix|unexpected SDK/);
  }
});
