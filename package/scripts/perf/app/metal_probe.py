"""Manual beta.62 Metal editor experiment. Only scratch copies are modified."""
import hashlib
import json
import os
from pathlib import Path
import runpy
import shutil
from statistics import median
import subprocess
import sys


RESULTS = Path("studio-results")
RUNNERS = {"releaseSmall": "hop-ui", "releaseFast": "hop-ui-fast"}


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def disable_rect_fold(ui):
    # Leave the existing image fold and its shader quantization intact.
    def replace(name, before, after):
        path = ui / "render" / name
        text = path.read_text()
        if text.count(before) != 1:
            raise ValueError(f"Expected exactly one beta.62 rectangle fold in {path}")
        path.write_text(text.replace(before, after))

    replace("gpu.zig", "r.foldOpacity(opacity, layer.filters.len == 0)", "r.foldOpacity(opacity, false)")
    replace("ui.wgsl", """      let coverage = clamp(0.5 - d, 0.0, 1.0);
      if (p.params.w > 0.0) {
        // The former RGBA8 group stored the clipped, antialiased fill.
        return unpack4x8unorm(pack4x8unorm((p.c1 * coverage) * cov)) * p.params.w;
      }
      color = p.color * coverage;""", "      color = p.color * clamp(0.5 - d, 0.0, 1.0);")


def disable_direct_rows(ui):
    # Retain the editor shaping cache, terminal fast path and syntax ranges.
    # The null result selects addText + finish, as in the beta.59 editor.
    path = ui / "layout.zig"
    text = path.read_text()
    declaration = "var direct_rows: ?*InlineLayout = null;"
    assignment = "                        if (in.perform) direct_rows = try b.plainViewport(it, st, text);\n"
    if text.count(declaration) != 1 or text.count(assignment) != 1:
        raise ValueError("Expected exactly one beta.62 editor row fast path")
    path.write_text(text.replace(declaration, declaration.replace("var ", "const ")).replace(assignment, ""))


def build(src, folder, published, experiment):
    # Use the build-target.py macOS flags, omitting scene and worker builds.
    native = src / "hop/native"
    sdk = src / "sdks/zig"
    ui = src / "ui-core/src"
    target = runpy.run_path(str(native / "build-target.py"))
    run = target["run"]
    out = folder / "runner"
    out.mkdir(parents=True)
    if experiment in ("no-fold", "classic-rows"):
        ui = shutil.copytree(ui, folder / "ui")
        if experiment == "classic-rows":
            disable_direct_rows(ui)
        else:
            disable_rect_fold(ui)
    run(sys.executable, "shader.py", out, ui / "render/ui.wgsl")
    clang = ["xcrun", "clang++", "-arch", "arm64", "-mmacosx-version-min=14", "-std=c++20",
             "-fobjc-arc", "-O2", "-I", out]
    if experiment != "no-fold":
        # The test feeds the folded wire format directly, even without Zig.
        run(*clang, "-framework", "Cocoa", "-framework", "Metal", "-framework", "QuartzCore",
            "component_metal_test.mm", "-o", out / "pixel-test")
        run(out / "pixel-test")
    run(*clang, "-fno-cxx-exceptions", "-c", "thunder.mm", "-o", out / "thunder.o")
    target["checkout"](out / "zwasm", "zwasm/zwasm", target["ZWASM"])
    for source in [*native.glob("*.zig"), native / "rpc.js", native / "build.zig.zon", sdk / "thunder.zig"]:
        shutil.copyfile(source, out / source.name)
    (out / "aot").mkdir()
    for name in ("component_vm.zig", "guest.zig"):
        shutil.copyfile(native / "aot" / name, out / "aot" / name)
    kit = shutil.copytree(published, folder / "kit", symlinks=True)
    hashes = {path.name: digest(path) for path in
              (out / "ui.inc", ui / "render/ui.wgsl", ui / "render/gpu.zig", ui / "layout.zig")}
    for mode, name in RUNNERS.items():
        flags = ["-Doptimize=ReleaseFast", "-Daot=true"] if mode == "releaseFast" else ["-Doptimize=ReleaseSmall"]
        run(target["ZIG"], "build", "-Dtarget=aarch64-macos.14.0", "-Dbundle-thunder=false",
            f"-Delectrobun-sdk={sdk / 'electrobun.zig'}", f"-Dui={ui / 'root.zig'}", *flags, cwd=out)
        (kit / name).unlink()
        shutil.copy2(out / "zig-out/bin" / name, kit / name)
        hashes[name] = digest(kit / name)
    return hashes


def prepare():
    mode = os.environ["EXPERIMENT"]
    if mode not in ("no-fold", "classic-rows", "candidate"):
        raise ValueError(mode)
    folder = Path(os.environ["RUNNER_TEMP"])
    published = folder / os.environ["KIT_VERSION"] / "kit"
    before, after = Path("baseline/package/src").resolve(), Path("package/src").resolve()
    if mode != "candidate":
        for path in ("hop/native", "sdks/zig", "ui-core"):
            subprocess.run(["diff", "-qr", "-x", "*.md", before / path, after / path], check=True)
    info = dict(experiment=mode, baselineSha=os.environ["BASELINE_SHA"], candidateSha=os.environ["GITHUB_SHA"])
    info["baseline"] = build(before, folder / "baseline", published, "baseline")
    info["candidate"] = build(after, folder / "candidate", published, mode)
    (RESULTS / "builds.json").write_text(json.dumps(info, indent=2))
    if mode == "no-fold" and info["baseline"]["ui.inc"] == info["candidate"]["ui.inc"]:
        raise ValueError("The generated Metal shader did not change")
    if mode == "classic-rows":
        changed = {key for key in ("layout.zig", "gpu.zig", "ui.wgsl", "ui.inc")
                   if info["baseline"][key] != info["candidate"][key]}
        if changed != {"layout.zig"}:
            raise ValueError(f"Expected a layout-only change, found {changed}")


def report():
    from studio import INPUT_SEQUENCE, launch_metrics

    info = json.loads((RESULTS / "builds.json").read_text())
    data = json.loads((RESULTS / "metal-editor.json").read_text())
    medians = {"baseline": {}, "candidate": {}}
    for role, run in (("baseline", data["baseline"]), ("candidate", data)):
        for mode, name in RUNNERS.items():
            if run["binarySha256"][mode]["spark"] != info[role][name]:
                raise ValueError(f"Packaged {role} runner differs from rebuilt {name}")
            rows = [r for r in run["samples"] if r["mode"] == mode]
            if len(rows) != 8 or any(len(r["inputFrames"]) != len(INPUT_SEQUENCE) for r in rows):
                raise ValueError(f"Incomplete launches for {role} {mode}")
            for row in rows:
                timing = row["evidence"]["metalPacing"]
                if timing.get("editorDelayMs") != 0 or len(timing.get("editorSteps", [])) != len(INPUT_SEQUENCE):
                    raise ValueError(f"Missing immediate editor timings for {role} {mode}")
            metrics = [launch_metrics(r) for r in rows]
            for key in metrics[0]:
                values = [m[key] for m in metrics if m[key] is not None]
                if values:
                    medians[role][f"{mode}.auto.{key}"] = median(values)
    lines = [f"### Metal editor · {info['experiment']} minus beta.62", "",
             "Launch medians and paired changes in milliseconds. GPU time covers command buffers. "
             "Only reported drawable timestamps count toward presentation.",
             "", "| Metric | Beta.62 | Experiment | Balanced delta | MAD | ABBA blocks |",
             "|---|---:|---:|---:|---:|---:|"]
    for metric, row in sorted(data["balancedDeltas"].items()):
        cells = [medians[role].get(metric) for role in ("baseline", "candidate")]
        cells.extend([row.get("median"), row.get("mad")])
        values = " | ".join(f"{v:.3f}" if v is not None else "—" for v in cells)
        lines.append(f"| {metric} | {values} | {row['blocks']} |")
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as output:
        print(*lines, sep="\n", file=output)
    for mode in RUNNERS:
        if not data["balancedDeltas"][f"{mode}.auto.metal_gpu_p50_ms"]["blocks"]:
            raise ValueError(f"No balanced GPU measurements for {mode}")


if __name__ == "__main__":
    if sys.argv[1:] == ["--report"]:
        report()
    else:
        prepare()
