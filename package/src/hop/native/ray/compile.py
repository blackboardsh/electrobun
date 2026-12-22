"""Build an app-authored Thunder inline query with pinned Naga CLI."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("shader", type=Path)
parser.add_argument("--metal", type=Path)
parser.add_argument("--spark", type=Path)
parser.add_argument("--spirv", type=Path)
args = parser.parse_args()
if not args.metal and not args.spark:
    parser.error("Specify --metal and/or --spark")
naga = os.environ.get("NAGA") or "naga"
if subprocess.check_output([naga, "--version"], text=True).strip() != "30.0.2":
    parser.error("Install naga-cli 30.0.2")
with tempfile.TemporaryDirectory() as temp:
    output = Path(temp) / "trace.metal"
    cmd = [naga, "--index-bounds-check-policy", "ReadZeroSkipWrite", "--metal-version", "3.1", "--spirv-version", "1.4", args.shader, output]
    if args.spirv:
        cmd.append(args.spirv)
    subprocess.run(cmd, check=True)
    source = output.read_text()

# The CLI emits user(fake0) for *both* bindings. Fail closed on new syntax,
# additional resources, runtime-sized arrays or a different entry point.
if source.count("kernel void ") != 1 or "max_total_threads_per_threadgroup(1)]] kernel void trace(" not in source:
    parser.error("Expected @compute @workgroup_size(1) fn trace")
if "ray.reset(ray," in source:
    parser.error("Naga 30.0.2 reserves 'ray' in generated Metal. Rename the query variable to q.")
for slot, pattern in enumerate([r"metal::raytracing::instance_acceleration_structure scene", r"device \w+& hits"]):
    source, count = re.subn("("+pattern+r") \[\[user\(fake0\)\]\]", rf"\1 [[buffer({slot})]]", source)
    if count != 1:
        parser.error("Expected scene and a fixed read_write storage buffer named hits")
if "user(fake" in source or "_buffer_sizes" in source:
    parser.error("Unexpected shader bindings")
if args.metal:
    args.metal.write_text("\n".join(line.rstrip() for line in source.splitlines()) + "\n")
if args.spark:
    args.spark.write_text("export const shader = " + json.dumps(source) + "\n")
