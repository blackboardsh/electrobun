"""Generate Metal source from GPU UI WGSL using naga-cli 30.0.2."""
import os
import pathlib
import re
import subprocess
import sys

work = pathlib.Path(sys.argv[1])
target = work / "ui.metal"
source_path = sys.argv[2] if len(sys.argv) > 2 else "../../ui-core/src/render/ui.wgsl"
subprocess.run([os.environ.get("NAGA") or "naga", "--metal-version", "2.4",
                source_path, str(target)], check=True)
# Naga CLI leaves host resource assignments to the caller.
bindings = dict(u="buffer(0)", prims="buffer(1)", _buffer_sizes="buffer(2)",
                atlas="texture(0)", color_atlas="texture(1)", lut="texture(2)",
                tex="texture(3)", samp="sampler(0)", bu="buffer(0)", backdrop="buffer(0)",
                src="texture(0)", src_samp="sampler(0)")
source = re.sub(r"(\w+) \[\[user\(fake0\)\]\]",
                lambda m: f"{m[1]} [[{bindings[m[1]]}]]", target.read_text())
if "fake0" in source or "[[buffer(1)]]" not in source:
    raise ValueError("Check Naga Metal bindings")
(work / "ui.inc").write_text('@R"shader(' + source + ')shader"\n')
