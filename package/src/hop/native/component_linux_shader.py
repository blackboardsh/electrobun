"""Generate the Thunder OpenGL primitive and backdrop passes from GPU UI's shared WGSL."""
from pathlib import Path
import os
import shutil
import subprocess
import sys


def stage(naga, source, work, entry, ext):
    output = work / f"{entry}.{ext}"
    # Keep Naga's default y flip. All targets, including opacity layers,
    # have UI row zero at OpenGL y=0. Only the final window blit flips y.
    subprocess.run([naga, "--entry-point", entry, "--profile", "core430",
                    str(source), str(output)], check=True)
    text = output.read_text()
    # The viewport UBO and primitive SSBO each use binding zero in their
    # respective namespaces. Assign the four texture units explicitly.
    main_pass = entry.endswith("_main")
    if (text.count("layout(std140) uniform") != int(entry != "vs_fullscreen") or
            text.count("layout(std430) readonly buffer") != int(main_pass)):
        raise ValueError("Check Naga OpenGL buffer bindings")
    text = text.replace("layout(std140)", "layout(std140, binding=0)")
    text = text.replace("layout(std430)", "layout(std430, binding=0)")
    if entry == "vs_main" and "uniform uint naga_vs_first_instance;" not in text:
        raise ValueError("Check Naga OpenGL instance offset")
    if entry == "fs_backdrop":
        declaration = "uniform sampler2D _group_0_binding_1_fs;"
        if text.count(declaration) != 1:
            raise ValueError("Check Naga backdrop sampler")
        text = text.replace(declaration, f"layout(binding=3) {declaration}")
    elif ext == "frag":
        for unit, binding in enumerate(("0_binding_2", "0_binding_3", "0_binding_4", "1_binding_0")):
            declaration = f"uniform sampler2D _group_{binding}_fs;"
            if text.count(declaration) != 1:
                raise ValueError("Check Naga OpenGL sampler bindings")
            text = text.replace(declaration, f"layout(binding={unit}) {declaration}")
    output.write_text(text)
    return f'static const char *const {entry}_glsl = R"glsl({text})glsl";\n'


def main(work, source):
    work.mkdir(parents=True, exist_ok=True)
    naga = os.environ.get("NAGA") or shutil.which("naga")
    if naga:
        include = "".join(stage(naga, source, work, entry, ext) for entry, ext in (
            ("vs_main", "vert"), ("fs_main", "frag"),
            ("vs_fullscreen", "vert"), ("fs_backdrop", "frag")))
    else:
        print("Thunder Linux: naga not found, building CPU presenter")
        include = "static const char *const vs_main_glsl = nullptr, *const fs_main_glsl = nullptr, *const vs_fullscreen_glsl = nullptr, *const fs_backdrop_glsl = nullptr;\n"
    (work / "component_linux_shader.inc").write_text(include)


if __name__ == "__main__":
    source = Path(sys.argv[2]) if len(sys.argv) > 2 else Path(__file__).resolve().parents[2] / "ui-core/src/render/ui.wgsl"
    main(Path(sys.argv[1]), source)
