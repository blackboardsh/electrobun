"""Generate Vulkan shaders for the Thunder runners and Linux scene fixture."""
import argparse
import hashlib
import os
from pathlib import Path
import re
import struct
import subprocess
import tempfile


HERE = Path(__file__).resolve().parent
VERSION = "30.0.2"
PIPELINES = {"shader": "thunder.js", "indexedShader": "indexed-renderer.js"}


def source(name):
    if name == "shade":
        return (HERE / "fixture/scene/shade.wgsl").read_bytes()
    browser = HERE.parents[1] / "browser/hop"
    match = re.search(r"const " + name + r" = `([^`]+)`", (browser / PIPELINES[name]).read_text())
    if not match:
        raise ValueError("Missing Thunder shader " + name)
    return match[1].encode()


def stamp(wgsl, data):
    # Use the same source + generator + payload convention as the UI shaders.
    digest = hashlib.sha256(b"\0".join((wgsl, Path(__file__).read_bytes(), data)))
    return f"// naga-cli {VERSION} sha256 {digest.hexdigest()}\n".encode()


def translate(directory, name, wgsl, inputs=None):
    spv = directory / (name + ".spv")
    if inputs is None:
        path = directory / (name + ".wgsl")
        path.write_bytes(wgsl)
        subprocess.run([os.environ.get("NAGA") or "naga", str(path), str(spv)], check=True)
        data = spv.read_bytes()
    else:
        path = inputs / (name + ".spv.stamped")
        if path.is_symlink() or not path.is_file():
            raise ValueError(f"Expected regular SPIR-V file {path}")
        header, newline, data = path.read_bytes().partition(b"\n")
        if header + newline != stamp(wgsl, data):
            raise ValueError(f"Stale SPIR-V shader {path}")
    # SPIR-V starts with a five-word header and little-endian magic number.
    if len(data) <= 20 or len(data) % 4 or not data.startswith(b"\x03\x02\x23\x07"):
        raise ValueError(f"Invalid SPIR-V shader {name}")
    if inputs is not None:
        spv.write_bytes(data)
    return data


def stage(directory):
    actual = subprocess.check_output([os.environ.get("NAGA") or "naga", "--version"], text=True).strip()
    if actual != VERSION:
        raise ValueError(f"Expected naga-cli {VERSION}, found {actual}")
    directory.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as work:
        for name in (*PIPELINES, "shade"):
            wgsl = source(name)
            data = translate(Path(work), name, wgsl)
            (directory / (name + ".spv.stamped")).write_bytes(stamp(wgsl, data) + data)


def build(directory, inputs=None):
    # Only transport bytecode. Construct the C++ include locally from words.
    output = []
    for name in PIPELINES:
        data = translate(directory, name, source(name), inputs)
        words = ",".join(hex(word) for word, in struct.iter_unpack("<I", data))
        output.append("static const uint32_t " + name + "[]={" + words + "};\n")
    (directory / "shader.inc").write_text("".join(output))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--stage", action="store_true", help="Produce portable release inputs")
    modes.add_argument("--scene", action="store_true", help="Prepare the Linux scene test fragment")
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    path = os.environ.get("ELECTROBUN_SPARK_SPIRV")
    inputs = Path(path) if path else None
    if args.stage:
        stage(args.directory)
    elif args.scene:
        translate(args.directory, "shade", source("shade"), inputs)
    else:
        build(args.directory, inputs)
