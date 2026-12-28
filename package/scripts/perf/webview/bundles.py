"""Prepare packaged local canary payloads from app/published.mjs stage() outputs."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

FIXTURE = Path(__file__).resolve().parent / "fixture"
BINARIES = {"launcher": "launcher", "nativeWrapper": "libNativeWrapper.so",
            "coreLibrary": "libElectrobunCore.so"}


def digest(path):
    result = hashlib.sha256()
    with path.open("rb") as file:
        for chunk in iter(lambda: file.read(1024 * 1024), b""):
            result.update(chunk)
    return result.hexdigest()


def json_at(path):
    return json.loads(path.read_text(encoding="utf-8"))


def workload_hashes(root):
    return {p.name: digest(root / p.name) for p in sorted(FIXTURE.iterdir()) if p.is_file()}


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def release(kit, version, arch):
    if os.environ.get("EB_PRIVATE_TRIAL") == "yes":
        check(version == "2.0.9-beta.62" and kit.name in ["baseline", "candidate"], "Private kit label")
        manifest_path = kit / "native-devkit.json"
        manifest = json_at(manifest_path)
        check(manifest["target"] == {"os": "linux", "arch": arch} and
              manifest["product"] == {"name": "electrobun", "version": version}, "Unexpected .62 kit")
        runtime = manifest["layout"]["runtime"]
        sdk = kit / "api/sdks/main/proc"
        archive, = (kit.parent / "archive").glob("electrobun-core-linux-*.tar.gz")
        return dict(version=version, role=kit.name, privateTrial=True,
                    sourceRun=52228777483, sourceReleaseSha="2f4a96395af59a530a86f173bc5895f80b59bbb6",
                    baseArchiveSha256=digest(archive), manifestSha256=digest(manifest_path),
                    sdkSha256={p.name: digest(p) for p in [sdk / "native.ts", sdk / "hostMessageWake.ts"] if p.exists()},
                    nativeSha256={name: digest(kit / runtime[key]) for key, name in BINARIES.items()})
    # stage() has already verified and extracted the exact public archive.
    # Recheck its retained receipt instead of trusting a directory name.
    index_path = kit.parent / "electrobun-artifacts.json"
    archive = kit.parent / "core.tar.gz"
    index = json_at(index_path)
    manifest_path = kit / "native-devkit.json"
    manifest = json_at(manifest_path)
    platform = "linux-" + arch
    entry = index["platforms"][platform]
    product = {"name": "electrobun", "version": version}
    check(index["schemaVersion"] == manifest["schemaVersion"] == 1 and
          manifest["product"] == index["product"] == product and
          index["abi"] == manifest["abi"], "Wrong release or ABI")
    check(manifest["target"] == entry["target"] == {"os": "linux", "arch": arch},
          "Unexpected release architecture")
    core = entry["core"]
    url = ("https://github.com/blackboardsh/electrobun/releases/download/v" + version +
           "/electrobun-core-" + platform + ".tar.gz")
    check(core["url"] == url and core["size"] == archive.stat().st_size and
          digest(archive) == core["sha256"], "Unexpected public archive")
    runtime = manifest["layout"]["runtime"]
    return {"version": version, "release": core, "indexSha256": digest(index_path),
            "manifestSha256": digest(manifest_path),
            "nativeSha256": {name: digest(kit / runtime[key]) for key, name in BINARIES.items()}}


def verify_payload(app, receipt):
    metadata = json_at(app / "Resources/build.json")
    check(metadata["mainProcess"] == "bun" and metadata["defaultRenderer"] == "native" and
          metadata["availableRenderers"] == ["native"] and metadata["runtime"]["rpcTransport"] == "native" and
          metadata["electrobunVersion"] == receipt["version"] and
          json_at(app / "Resources/version.json")["channel"] == "canary", "Wrong app or transport")
    for name, expected in receipt["nativeSha256"].items():
        check(digest(app / "bin" / name) == expected, "Packaged binary differs from staged kit: " + name)
    receipt.update(bunSha256=digest(app / "bin/bun"), bunVersion=metadata["runtimeVersions"]["bun"],
                   bundleBytes=sum(p.stat().st_size for p in app.rglob("*") if p.is_file() and not p.is_symlink()))


def prepare(work, kit, version, arch, hutch):
    receipt = release(kit, version, arch)
    project = work / "project"
    shutil.copytree(FIXTURE, project)
    receipt["workloadSha256"] = workload_hashes(project)
    (project / "hutch.config.ts").write_text(
        "export default " + json.dumps({"electrobun": {"version": version}}) + "\n")
    env = dict(os.environ, HUTCH_ELECTROBUN_DEVKIT_ROOT=str(kit), HUTCH_ELECTROBUN_TARGET_ARCH=arch,
               HUTCH_DEFAULT_ELECTROBUN=version, HUTCH_RUNTIME="bun", HUTCH_NO_UPDATE_CHECK="1",
               HUTCH_BINARY=str(hutch), HUTCH_ENGINE_BINARY=str(hutch))
    receipt.update(hutchSha256=digest(hutch),
                   hutchVersion=subprocess.check_output([hutch, "--version"], env=env, cwd=project,
                                                       text=True, timeout=30).strip())
    subprocess.run([hutch, "electrobun", "build", "--env=canary"], cwd=project, env=env,
                   stdout=sys.stderr, check=True, timeout=600)
    # The outer Linux app is an installer. Launch exactly the inner packaged
    # payload after extraction, keeping packaging and installation out of timing.
    archive, = (project / "artifacts").glob("*.tar.zst")
    payload = work / "payload"
    payload.mkdir()
    subprocess.run(["tar", "--zstd", "-xf", archive, "-C", payload], check=True, timeout=120)
    launcher, = payload.glob("*/bin/launcher")
    app = launcher.parent.parent
    verify_payload(app, receipt)
    receipt.update(payloadSha256=digest(archive), payloadBytes=archive.stat().st_size)
    return app, receipt
