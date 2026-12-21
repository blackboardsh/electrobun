"""Generate the Thunder D3D12 UI shader from GPU UI WGSL with naga-cli 30."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile


def shader(source, naga):
    # Naga emits a WebGPU-style bindless sampler heap even for shader model
    # 5.0. This pass only needs one clamp/linear sampler and five fixed SRVs.
    with tempfile.TemporaryDirectory() as tmp:
        file = Path(tmp) / "ui.hlsl"
        subprocess.run([naga, "--shader-model", "50", str(source), str(file)], check=True)
        hlsl = file.read_text(encoding="utf-8")
    prefix, marker, fullscreen = hlsl.partition("VertexOutput_vs_fullscreen vs_fullscreen(")
    if not marker or "vs_main(" not in prefix or "fs_main(" not in prefix or "*224+" not in prefix or "fs_backdrop(" not in fullscreen:
        raise ValueError("Check Thunder UI entry points and primitive size")
    # Only the separable backdrop needs a fullscreen pass. Reuse the image
    # SRV and linear sampler in that pass. Keep the primary shaders usable
    # on a driver that cannot compile the optional pipeline.
    fullscreen = re.sub(r"(?ms)^float4 fs_(?:blur|blit)\(.*?^}\s*", "", fullscreen)
    fullscreen = re.sub(r"\bsrc_samp\b", "samp", fullscreen)
    fullscreen = re.sub(r"\bsrc\b", "tex", fullscreen)
    hlsl = prefix + "#ifdef HOP_BACKDROP\n" + marker + fullscreen + "\n#endif\n"
    hlsl, changed = re.subn(
        r"(?ms)^cbuffer u : register\(b0\).*?^static const SamplerState src_samp = [^;]+;",
        """cbuffer ViewParams : register(b0) { Uniforms u; }
#ifdef HOP_BACKDROP
cbuffer BackdropParams : register(b1) { BackdropU backdrop; }
#endif
ByteAddressBuffer prims : register(t1);
Texture2D<float4> atlas : register(t2);
Texture2D<float4> color_atlas : register(t3);
Texture2D<float4> lut : register(t4);
Texture2D<float4> tex : register(t5);
SamplerState samp : register(s0);""",
        hlsl)
    if changed != 1 or "nagaSampler" in hlsl or "src_samp" in hlsl:
        raise ValueError("Check Thunder UI register bindings")
    return hlsl


if __name__ == "__main__":
    out = Path(sys.argv[1])
    out.mkdir(parents=True, exist_ok=True)
    source = Path(sys.argv[2]) if len(sys.argv) > 2 else (
        Path(__file__).resolve().parents[2] / "ui-core/src/render/ui.wgsl")
    naga = os.environ.get("NAGA") or shutil.which("naga")
    if naga:
        result = shader(source, naga)
    else:
        print("Thunder Windows: naga unavailable, using CPU rendering")
        result = ""
    (out / "component_windows_shader.inc").write_text(
        'R"shader(' + result + ')shader"\n', encoding="utf-8")
