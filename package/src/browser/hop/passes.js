// The guest can submit data and GLSL ES fragments. GL objects, resource
// limits and presentation stay on the host side of the worker boundary.
export function encoder(memory, submit) {
  let ops = [],
    bytes = 0
  return (op, slot, ptr, len, ...args) => {
    if (
      slot < 0 ||
      slot > 7 ||
      op < 0 ||
      op > 7 ||
      len < 0 ||
      ops.length >= 256 ||
      !args.every(Number.isFinite)
    )
      throw Error('Invalid Thunder pass')
    let data
    if (op === 0 || op === 3 || op === 6) {
      if (len > (op === 3 ? 96 : 65536)) throw Error('Thunder shader or name too long')
      data = new TextDecoder('utf-16le').decode(new Uint8Array(memory(), ptr, len * 2))
    }
    if ((op === 1 || op === 7) && len) {
      if ((bytes += len) > 8388608) throw Error('Thunder upload limit')
      data = new Uint8Array(memory(), ptr, len).slice()
    }
    if (op === 5) {
      submit({ passes: ops })
      ops = []
      bytes = 0
    } else ops.push({ op, slot, data, args })
  }
}

export function fullscreen(canvas) {
  const gl = canvas.getContext('webgl2', {
    alpha: false,
    depth: false,
    antialias: false,
    preserveDrawingBuffer: true,
    powerPreference: 'high-performance',
  })
  if (!gl) throw Error('This shader requires WebGL 2')
  gl.disable(gl.DITHER)
  const programs = [],
    textures = [],
    values = new Map()
  const fb = gl.createFramebuffer(),
    layers = gl.createFramebuffer()
  const F = gl.FRAMEBUFFER,
    V = gl.TEXTURE_3D,
    T = gl.TEXTURE_2D
  const attachments = [0, 1, 2, 3].map((i) => gl.COLOR_ATTACHMENT0 + i)
  const vertex = `#version 300 es
void main(){
  gl_Position=vec4(gl_VertexID==1 ? 3. : -1.,gl_VertexID==2 ? 3. : -1.,0.,1.);
}`
  const vertices = [],
    instances = []
  function compile(slot, fragment) {
    const program = gl.createProgram()
    for (const [type, src] of [
      [gl.VERTEX_SHADER, vertices[slot] ?? vertex],
      [gl.FRAGMENT_SHADER, fragment],
    ]) {
      const sh = gl.createShader(type)
      gl.shaderSource(sh, src)
      gl.compileShader(sh)
      gl.attachShader(program, sh)
      gl.deleteShader(sh)
    }
    gl.linkProgram(program)
    if (!gl.getProgramParameter(program, gl.LINK_STATUS)) {
      const log = gl
        .getAttachedShaders(program)
        .map((sh) => gl.getShaderInfoLog(sh))
        .join(' ')
      gl.deleteProgram(program)
      throw Error('Thunder shader ' + slot + ' ' + log)
    }
    const uniforms = []
    for (let i = 0; i < gl.getProgramParameter(program, gl.ACTIVE_UNIFORMS); i++) {
      const { name, type } = gl.getActiveUniform(program, i)
      uniforms.push({ name, type, loc: gl.getUniformLocation(program, name) })
    }
    if (programs[slot]) gl.deleteProgram(programs[slot].program)
    programs[slot] = { program, uniforms }
  }
  function texture(slot, target, w, h, d = 1, mode = 4, data) {
    const channels = mode % 8,
      wrap = mode >> 3
    if (
      ![w, h, d, mode].every(Number.isInteger) ||
      Math.min(w, h, d) < 1 ||
      Math.max(w, h, d) > (target === V ? 256 : 2048) ||
      ![1, 2, 4].includes(channels) ||
      wrap < 0 ||
      wrap > 2 ||
      (data && data.length !== w * h * d * channels)
    )
      throw Error('Invalid Thunder texture')
    const size = w * h * d * channels
    if (textures.reduce((n, t, i) => n + (i === slot ? 0 : t.size), size) > 64 * 1024 * 1024)
      throw Error('Thunder texture budget exceeded')
    if (textures[slot]) gl.deleteTexture(textures[slot].id)
    const id = gl.createTexture()
    textures[slot] = { id, target, w, h, d, size }
    gl.activeTexture(gl.TEXTURE0 + slot)
    gl.bindTexture(target, id)
    gl.texParameteri(target, gl.TEXTURE_MIN_FILTER, data ? gl.LINEAR : gl.LINEAR_MIPMAP_LINEAR)
    gl.texParameteri(target, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
    for (const p of [gl.TEXTURE_WRAP_S, gl.TEXTURE_WRAP_T, gl.TEXTURE_WRAP_R])
      gl.texParameteri(
        target,
        p,
        wrap === 1
          ? gl.REPEAT
          : wrap === 2 && p !== gl.TEXTURE_WRAP_T
            ? gl.MIRRORED_REPEAT
            : gl.CLAMP_TO_EDGE,
      )
    const levels = data ? 1 : 1 + Math.floor(Math.log2(Math.max(w, h, d)))
    if (target === T) gl.texStorage2D(T, levels, gl.RGBA8, w, h)
    else {
      gl.texStorage3D(V, levels, channels === 4 ? gl.RGBA8 : channels === 2 ? gl.RG8 : gl.R8, w, h, d)
      if (data) {
        gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1)
        gl.texSubImage3D(
          V,
          0,
          0,
          0,
          0,
          w,
          h,
          d,
          channels === 4 ? gl.RGBA : channels === 2 ? gl.RG : gl.RED,
          gl.UNSIGNED_BYTE,
          data,
        )
      }
    }
  }
  // Instanced screen-space points. Two optional per-instance attributes
  // start at locations 0 and 1. Retain the buffer until the next upload.
  function upload(slot, data, [stride, a, b]) {
    if (
      ![stride, a, b].every(Number.isInteger) ||
      stride < a + b ||
      stride > 63 ||
      a < 1 ||
      a > 4 ||
      b < 0 ||
      b > 4 ||
      !data?.length ||
      data.length % (stride * 4) ||
      data.length > 1024 * 1024
    )
      throw Error('Invalid Thunder instance layout')
    let item = instances[slot]
    if (!item) item = instances[slot] = { vao: gl.createVertexArray(), buffer: gl.createBuffer() }
    item.count = data.length / (4 * stride)
    gl.bindVertexArray(item.vao)
    gl.bindBuffer(gl.ARRAY_BUFFER, item.buffer)
    gl.bufferData(gl.ARRAY_BUFFER, data, gl.STATIC_DRAW)
    for (const [location, width] of [a, b].entries()) {
      if (!width) {
        gl.disableVertexAttribArray(location)
        continue
      }
      gl.enableVertexAttribArray(location)
      gl.vertexAttribPointer(location, width, gl.FLOAT, false, 4 * stride, location * 4 * a)
      gl.vertexAttribDivisor(location, 1)
    }
    gl.bindVertexArray(null)
  }
  function draw(slot, out, points, count, source) {
    const { program, uniforms } = programs[slot]
    const target = textures[out]
    if (out !== -1 && !target) throw Error('Missing Thunder target')
    const { w, h, d, id } = target ?? { w: canvas.width, h: canvas.height, d: 1 }
    const volume = target?.target === V
    if (volume && d % 4) throw Error('Volume depth must be divisible by four')
    gl.useProgram(program)
    gl.viewport(0, 0, w, h)
    gl.bindFramebuffer(F, volume ? layers : target ? fb : null)
    if (volume) {
      gl.drawBuffers(attachments)
      values.set('texel', [1 / w, 1 / h, 1 / d])
    } else if (target) gl.framebufferTexture2D(F, gl.COLOR_ATTACHMENT0, T, id, 0)
    values.set('resolution', [w, h])
    let slice = null
    for (const { name, type, loc } of uniforms) {
      if (volume && name === 'slice') {
        slice = loc
        continue
      }
      const v = values.get(name)
      if (!v) throw Error('Missing uniform ' + name)
      if (type === gl.FLOAT) gl.uniform1f(loc, v[0])
      else if (type === gl.FLOAT_VEC2) gl.uniform2f(loc, v[0], v[1])
      else if (type === gl.FLOAT_VEC3) gl.uniform3f(loc, v[0], v[1], v[2])
      else if (type === gl.FLOAT_VEC4) gl.uniform4fv(loc, v)
      else gl.uniform1i(loc, v[0])
    }
    for (let z = 0; z < d; z += 4) {
      if (volume) {
        for (let i = 0; i < 4; i++) gl.framebufferTextureLayer(F, attachments[i], id, 0, z + i)
        gl.uniform1f(slice, z)
      }
      if (!z && gl.checkFramebufferStatus(F) !== gl.FRAMEBUFFER_COMPLETE)
        throw Error('Invalid Thunder framebuffer')
      if (points) {
        const item = instances[source]
        if (
          volume ||
          !item ||
          !Number.isInteger(points) ||
          !Number.isInteger(count) ||
          points < 1 ||
          count < 1 ||
          count > item.count ||
          points * count > 4194304
        )
          throw Error('Invalid Thunder point count')
        gl.bindVertexArray(item.vao)
        gl.enable(gl.BLEND)
        gl.blendFunc(gl.SRC_ALPHA, gl.ONE)
        gl.drawArraysInstanced(gl.POINTS, 0, points, count)
        gl.disable(gl.BLEND)
        gl.bindVertexArray(null)
      } else gl.drawArrays(gl.TRIANGLES, 0, 3)
    }
    gl.bindFramebuffer(F, null)
    if (target) {
      gl.activeTexture(gl.TEXTURE0 + out)
      gl.generateMipmap(target.target)
    }
  }
  // The worker can finish encoding another frame long before a software
  // WebGL device has consumed the previous one. Poll without blocking the
  // main thread so input stays responsive even under heavy fragment work.
  let fence = null
  function releaseFence() {
    if (fence) gl.deleteSync(fence)
    fence = null
  }
  return {
    ready() {
      if (!fence) return true
      if (gl.clientWaitSync(fence, 0, 0) === gl.TIMEOUT_EXPIRED) return false
      releaseFence()
      return true
    },
    draw({ passes }) {
      for (const [slot, t] of textures.entries())
        if (t?.target === T && (t.w !== canvas.width || t.h !== canvas.height))
          texture(slot, T, canvas.width, canvas.height)
      let draws = 0
      for (const { op, slot, data, args } of passes) {
        if (op === 6) vertices[slot] = data
        if (op === 7) upload(slot, data, args)
        if (op === 0) compile(slot, data)
        if (op === 1) texture(slot, V, ...args, data)
        if (op === 2) texture(slot, T, canvas.width, canvas.height)
        if (op === 3) values.set(data, args)
        if (op === 4) {
          if (++draws > 12) throw Error('Thunder pass limit')
          draw(slot, ...args)
        }
      }
      values.clear()
      if (draws) {
        releaseFence()
        fence = gl.fenceSync(gl.SYNC_GPU_COMMANDS_COMPLETE, 0)
        gl.flush()
      }
    },
    dispose() {
      releaseFence()
      for (const t of textures) if (t) gl.deleteTexture(t.id)
      for (const p of programs) if (p) gl.deleteProgram(p.program)
      for (const item of instances)
        if (item) {
          gl.deleteVertexArray(item.vao)
          gl.deleteBuffer(item.buffer)
        }
      gl.deleteFramebuffer(fb)
      gl.deleteFramebuffer(layers)
    },
  }
}
