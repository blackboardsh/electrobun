"""Generate Vulkan shaders from the WebGPU triangle and indexed pipelines."""
from pathlib import Path
import re
import struct
import subprocess
import sys


def build(directory):
    browser = Path(__file__).resolve().parents[2] / 'browser/hop'
    output = []
    for name, path in [('shader', 'thunder.js'), ('indexedShader', 'indexed-renderer.js')]:
        wgsl = directory / (name + '.wgsl')
        spv = directory / (name + '.spv')
        source = re.search(r'const ' + name + r' = `([^`]+)`', (browser / path).read_text())
        if not source:
            raise ValueError('Missing Thunder shader ' + name)
        wgsl.write_text(source[1])
        subprocess.run(['naga', str(wgsl), str(spv)], check=True)
        words = ','.join(hex(word) for word, in struct.iter_unpack('<I', spv.read_bytes()))
        output.append('static const uint32_t ' + name + '[]={' + words + '};\n')
    (directory / 'shader.inc').write_text(''.join(output))


if __name__ == '__main__':
    build(Path(sys.argv[1]))
