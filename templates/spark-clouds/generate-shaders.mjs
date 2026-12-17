// Regenerate with node generate-shaders.mjs after editing artwork.ts.
// Requires glslang and SPIRV-Cross on the developer machine only.
import { execFileSync } from 'node:child_process'
import { readFileSync, writeFileSync, mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
const temp = mkdtempSync(join(tmpdir(), 'cloud-shaders-'))
const source = readFileSync(new URL('artwork.ts', import.meta.url), 'utf8')
const shaders = Object.fromEntries(
  [...source.matchAll(/export const (\w+) = `([^`]*)`/g)].map((m) => [
    m[1],
    m[2],
  ]),
)
// Package reflection at build time. The host needs no GLSL compiler or
// reflection library. All numeric inputs use one std140 buffer, binding 0.
function moduleData(file, stage) {
  // Keep vertex and fragment descriptors independent, including their UBOs.
  if (stage === 'vert') {
    const words = readFileSync(file)
    for (let i = 20; i < words.length; i += words.readUInt16LE(i + 2) * 4) {
      if (words.readUInt16LE(i) === 71 && words.readUInt32LE(i + 8) === 34)
        words.writeUInt32LE(1, i + 12)
    }
    writeFileSync(file, words)
  }
  execFileSync('spirv-opt', [
    '--eliminate-dead-code-aggressive',
    '--eliminate-dead-variables',
    file,
    '-o',
    file,
  ])
  execFileSync('spirv-val', [file])
  const info = JSON.parse(
    execFileSync('spirv-cross', [file, '--reflect'], { encoding: 'utf8' }),
  )
  const ubo = info.ubos?.[0]
  if (ubo && (ubo.binding !== 0 || ubo.block_size > 4096))
    throw Error('Unexpected input block')
  const fields = ubo ? info.types[ubo.type].members : []
  const textures = info.textures || []
  const count = info.outputs?.length || 0
  const code = readFileSync(file)
  const header = Buffer.alloc(8 + (fields.length + textures.length) * 40)
  header.write('TVK1')
  header[4] = stage === 'vert' ? 0 : count
  header[5] = fields.length
  header[6] = textures.length
  for (const [i, f] of [...fields, ...textures].entries()) {
    const at = 8 + 40 * i
    if (!/^\w{1,31}$/.test(f.name)) throw Error(f.name)
    header.write(f.name, at)
    const type = {
      float: 1,
      vec2: 2,
      vec3: 3,
      vec4: 4,
      int: 5,
      sampler2D: 6,
      sampler3D: 7,
    }[f.type]
    if (!type) throw Error(f.type)
    header[at + 32] = type
    header.writeUInt32LE(f.offset ?? f.binding, at + 36)
  }
  const vk = Buffer.concat([header, code]).toString('base64')
  let hlsl = execFileSync(
    'spirv-cross',
    [file, '--hlsl', '--shader-model', '50', '--hlsl-enable-compat'],
    { encoding: 'utf8' },
  )
  // D3D expands point sprites in a geometry shader. Carry the point
  // diameter and coordinates across the stage boundaries explicitly.
  if (stage === 'vert')
    hlsl = hlsl
      .replace(
        'float4 ink : TEXCOORD0;',
        'float4 ink : TEXCOORD0; float diameter : TEXCOORD1;',
      )
      .replace(
        'stage_output.ink = ink;',
        'stage_output.ink = ink; stage_output.diameter = gl_PointSize;',
      )
  if (file.endsWith('pointFragment.frag.spv'))
    hlsl = hlsl
      .replace(
        'static float4 ink;',
        'static float4 ink; static float2 pointCoord;',
      )
      .replace(
        'float4 ink : TEXCOORD0;',
        'float4 ink : TEXCOORD0; float2 uv : TEXCOORD1;',
      )
      .replace(
        'ink = stage_input.ink;',
        'ink = stage_input.ink; pointCoord = stage_input.uv;',
      )
      .replace('float2(0.5f, 0.5f) - 0.5f.xx', 'pointCoord - 0.5f.xx')
  header.write('TDX1')
  const dx = Buffer.concat([header, Buffer.from(hlsl)]).toString('base64')
  return { vk, dx }
}
function translate(name, code, stage = 'frag') {
  const args = []
  const body = code
    .replace(/\bcoord\b/g, 'cloudCoord')
    .replace(/precision\s+\w+\s+\w+\s*;/g, '')
    .replace(
      /uniform\s+(?:highp\s+)?(\w+)\s+([^;]+);/g,
      (line, type, names) => {
        if (type.startsWith('sampler')) return line
        args.push(type + ' ' + names + ';')
        return ''
      },
    )
    .replaceAll('gl_VertexID', 'gl_VertexIndex')
    .replaceAll('gl_InstanceID', 'gl_InstanceIndex')
  const file = join(temp, name + '.' + stage)
  writeFileSync(
    file,
    '#version 450\nlayout(std140,binding=0) uniform Inputs {\n' +
      args.join('\n') +
      '\n};\n' +
      body,
  )
  execFileSync(
    'glslangValidator',
    [
      '-V',
      '--auto-map-bindings',
      '--auto-map-locations',
      file,
      '-o',
      file + '.spv',
    ],
    { stdio: 'inherit' },
  )
  const msl = execFileSync(
    'spirv-cross',
    [
      file + '.spv',
      '--msl',
      '--msl-version',
      '20100',
      ...(stage === 'vert' ? ['--flip-vert-y'] : []),
    ],
    { encoding: 'utf8' },
  )
  const { vk, dx } = moduleData(file + '.spv', stage)
  return (
    'export function ' +
    name +
    '(): string { return Pass.usesHlsl() ? ' +
    JSON.stringify(dx) +
    ' : Pass.usesSpirv() ? ' +
    JSON.stringify(vk) +
    ' : ' +
    JSON.stringify(msl) +
    ' }\n'
  )
}
try {
  const {
    volume,
    bake,
    trace,
    finish,
    pointVertex,
    pointFragment,
    noiseShader,
  } = shaders
  const out =
    '// Generated from artwork.ts by generate-shaders.mjs. See artwork.ts for the MIT license.\nimport { Pass } from "electrobun/thunder"\n' +
    translate('fieldBake', '#define BUILD_FIELD\n' + volume + bake) +
    translate('lightBake', volume + bake) +
    translate('trace', volume + trace) +
    translate(
      'finish',
      finish
        .replaceAll(
          'gl_FragCoord.xy',
          'vec2(gl_FragCoord.x,resolution.y-gl_FragCoord.y)',
        )
        .replaceAll(
          'gl_FragCoord.yx',
          'vec2(resolution.y-gl_FragCoord.y,gl_FragCoord.x)',
        ),
    ) +
    translate('noise', noiseShader) +
    translate('pointVertex', volume + pointVertex, 'vert') +
    translate('pointFragment', pointFragment)
  writeFileSync(new URL('shaders.ts', import.meta.url), out)
} finally {
  rmSync(temp, { recursive: true, force: true })
}
