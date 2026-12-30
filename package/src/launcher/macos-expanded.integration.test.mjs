import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { copyFile, mkdir, mkdtemp, realpath, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import test from "node:test";

const launcher = process.env.ELECTROBUN_TEST_LAUNCHER;
test("expanded macOS launcher keeps its direct process contract across launches", {
  skip: process.platform !== "darwin" || !launcher, timeout: 20000,
}, async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), "expanded cli ")));
  try {
    const contents = join(root, "Terminal.app", "Contents");
    const bin = join(contents, "MacOS");
    const resources = join(contents, "Resources");
    await Promise.all([bin, resources].map(dir => mkdir(dir, { recursive: true })));
    await copyFile(resolve(launcher), join(bin, "launcher"));
    // Unmanaged app fixture. Avoid writing install records into the user's home.
    await writeFile(join(resources, "build.json"), '{"mainProcess":"zig"}');
    await writeFile(join(resources, "version.json"), '{"channel":"stable"}');
    await writeFile(join(bin, "main"), `#!/bin/sh
trap 'echo forwarded >&2; exit 45' TERM
printf '%s\\n' "$ELECTROBUN_LAUNCH_CWD" "$PWD" "$@"
read -r line
printf 'stdin=%s\\n' "$line"
echo ready >&2
if [ "$line" = "signal" ]; then
    while true; do sleep 0.05; done
fi
exit 37
`, { mode: 0o755 });
    for (const line of ["normal", "signal"]) {
      for (let launch = 0; launch < 2; ++launch) {
        const args = ["--cli", "", "é with spaces", "a*b"];
        const child = spawn(join(bin, "launcher"), args, { cwd: root, timeout: 4000 });
        let stdout = "", stderr = "", sent = false;
        child.stdout.on("data", chunk => { stdout += chunk; });
        child.stderr.on("data", chunk => {
          stderr += chunk;
          if (line === "signal" && !sent && stderr.includes("ready\n")) {
            sent = true;
            child.kill("SIGTERM");
          }
        });
        child.stdin.end(line + "\n");
        const code = await new Promise((resolve, reject) => {
          child.once("error", reject);
          child.once("close", resolve);
        });
        assert.equal(code, line === "signal" ? 45 : 37, stderr);
        assert.equal(stdout, [root, bin, ...args, "stdin=" + line, ""].join("\n"));
        assert.match(stderr, /ready/);
        if (line === "signal") assert.match(stderr, /forwarded/);
      }
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});
