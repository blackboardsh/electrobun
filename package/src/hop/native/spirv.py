"""Generate the Vulkan shader from the WebGPU triangle pipeline."""
from pathlib import Path
import re
import struct
import subprocess
import sys

def build(directory):
    wgsl = directory / 'triangles.wgsl'
    spv = directory / 'triangles.spv'
    browser = Path(__file__).resolve().parents[2] / 'browser/hop/thunder.js'
    shader = re.search(r'const shader = `([^`]+)`', browser.read_text())
    if not shader:
        raise ValueError('Missing Thunder triangle shader')
    wgsl.write_text(shader[1])
    subprocess.run(['naga', str(wgsl), str(spv)], check=True)
    words = ','.join(hex(word) for word, in struct.iter_unpack('<I', spv.read_bytes()))
    (directory / 'shader.inc').write_text('static const uint32_t shader[]={' + words + '};\n')

if __name__ == '__main__':
    build(Path(sys.argv[1]))
