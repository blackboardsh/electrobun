import { copyFileSync, mkdirSync, readdirSync } from "node:fs";
import { dirname, join } from "node:path";

// Keep the templates' real manifests and relative SDK paths. Never use an
// app's .hutch projection or copy its build, target or compiler caches.
function stage(source, destination, files) {
  for (const file of files) {
    const target = join(destination, file);
    mkdirSync(dirname(target), { recursive: true });
    copyFileSync(join(source, file), target);
  }
}

export function testWgpuTemplates({ packageRoot, executionRoot, run, go, goEnv, cargo, zig, env }) {
  const repository = dirname(packageRoot);
  const sdks = join(packageRoot, "src", "sdks");
  const maze = join(executionRoot, "go-maze-wgpu");
  const goSdk = join(sdks, "go");
  stage(join(repository, "templates/go-maze-wgpu"), maze, [
    "go.mod", "src/go/main.go", "src/go/renderer_test.go", "src/go/internal/wgpuprobe/probe.go",
  ]);
  stage(goSdk, join(maze, ".hutch/devkit/go-sdk"), [
    "go.mod", ...readdirSync(goSdk).filter(name => name.endsWith(".go") && !name.endsWith("_test.go")),
  ]);
  // All three compilers can exit successfully when no tests are selected.
  run("go-maze-wgpu", go, ["test", "./src/go", "-count=1", "-v"], maze, goEnv,
    /--- PASS: TestMazeRendererOwnsPartialAndCompletePipelines\b/);

  const flock = join(executionRoot, "rust-flock-wgpu");
  stage(join(repository, "templates/rust-flock-wgpu"), flock, [
    "Cargo.toml", "Cargo.lock", "build.rs", "src/main.rs",
  ]);
  stage(join(sdks, "rust"), join(flock, ".hutch/devkit/rust-sdk"), ["Cargo.toml", "electrobun.rs"]);
  run("rust-flock-wgpu", cargo, ["test", "--locked", "--offline"], flock,
    { ...env, CARGO_TARGET_DIR: join(flock, "target") },
    /test partial_and_complete_pipelines_release_each_owned_reference_once \.\.\. ok/);

  const main = "templates/zig-wgpu/src/zig/main.zig";
  const sdk = "package/src/sdks/zig/electrobun.zig";
  stage(repository, executionRoot, [main, sdk, "package/src/sdks/zig/resource-routes.txt"]);
  run("zig-wgpu", zig, ["test", "--dep", "electrobun", `-Mroot=${main}`, `-Melectrobun=${sdk}`,
    "-lc", "--test-filter", "Mandelbrot pipeline"], executionRoot, env,
    /\btest\.Mandelbrot pipeline[^\r\n]*\.\.\.OK/);
}
