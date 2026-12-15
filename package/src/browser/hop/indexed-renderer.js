// The Vulkan build translates this same shader with Naga. One instance
// record supplies the transform, normal matrix, light and tint per draw.
const indexedShader = `
struct Vertex {
  @location(0) p:vec3f, @location(1) rgb:vec3f, @location(2) normal:vec3f, @location(3) uv:vec2f,
  @location(4) m0:vec4f, @location(5) m1:vec4f, @location(6) m2:vec4f, @location(7) m3:vec4f,
  @location(8) n0:vec4f, @location(9) n1:vec4f, @location(10) n2:vec4f,
  @location(11) dir:vec4f, @location(12) ambient:vec4f, @location(13) light:vec4f,
  @location(14) tint:vec4f, @location(15) flags:vec4f
}
struct Out {
  @builtin(position) p:vec4f, @location(0) rgb:vec3f, @location(1) uv:vec2f,
  @location(2) @interpolate(flat) params:vec4f
}
@vertex fn vs(v:Vertex) -> Out {
  let normal = mat3x3f(v.n0.xyz,v.n1.xyz,v.n2.xyz) * v.normal;
  let n = normal * inverseSqrt(max(1e-12,dot(normal,normal)));
  let diffuse = max(0., dot(n,v.dir.xyz));
  let rgb = select(v.rgb * v.tint.xyz * (v.ambient.xyz + diffuse * v.light.xyz), n*.5+vec3f(.5), v.n0.w != 0.);
  return Out(mat4x4f(v.m0,v.m1,v.m2,v.m3) * vec4f(v.p,1),rgb,v.uv,vec4f(v.light.w,v.tint.w,v.flags.w,select(-1.,v.dir.w,v.ambient.w != 0.)));
}
@group(0) @binding(0) var<storage,read> pixels:array<u32>;
@fragment fn fs(v:Out, @builtin(front_facing) front:bool)->@location(0) vec4f {
  if (!front && v.params.z == 0.) { discard; }
  let size = vec2u(v.params.xy);
  let xy = min(vec2u(saturate(v.uv) * v.params.xy), size - vec2u(1));
  let sample = unpack4x8unorm(pixels[xy.y * size.x + xy.x]);
  let alpha = select(1., sample.a * v.params.w, v.params.w >= 0.);
  return vec4f(v.rgb * sample.rgb * alpha, alpha);
}
`

export function indexedGPU(device, format) {
  const module = device.createShaderModule({ code: indexedShader })
  const layout = device.createBindGroupLayout({
    entries: [{binding: 0, visibility: GPUShaderStage.FRAGMENT, buffer: { type: 'read-only-storage' }}],
  })
  const blend = { srcFactor: 'one', dstFactor: 'one-minus-src-alpha' }
  const makePipeline = transparent => device.createRenderPipeline({
    layout: device.createPipelineLayout({ bindGroupLayouts: [layout] }),
    vertex: { module, entryPoint: 'vs', buffers: [{
      arrayStride: 44,
      attributes: [0, 12, 24, 36].map((offset, shaderLocation) => ({
        shaderLocation, offset, format: shaderLocation === 3 ? 'float32x2' : 'float32x3',
      })),
    }, {
      arrayStride: 192, stepMode: 'instance',
      attributes: Array.from({ length: 12 }, (_, i) => ({
        shaderLocation: 4 + i, offset: i * 16, format: 'float32x4',
      })),
    }] },
    depthStencil: { format: 'depth32float', depthWriteEnabled: !transparent, depthCompare: 'less' },
    fragment: { module, entryPoint: 'fs', targets: [{ format, blend: transparent ? { color: blend, alpha: blend } : undefined }] },
  })
  const pipeline = makePipeline(false)
  let transparentPipeline
  function buffer(data, usage) {
    const result = device.createBuffer({ usage: usage | GPUBufferUsage.COPY_DST, size: data.byteLength })
    device.queue.writeBuffer(result, 0, data)
    return result
  }
  const slots = []
  function update({ id, pixels, vertices, elements }) {
    slots[id]?.destroy()
    slots[id] = null
    if (pixels) {
      const tex = buffer(pixels, GPUBufferUsage.STORAGE)
      const group = device.createBindGroup({ layout,
        entries: [{ binding: 0, resource: { buffer: tex } }] })
      slots[id] = { group, destroy() { tex.destroy() } }
    } else if (vertices) {
      const v = buffer(vertices, GPUBufferUsage.VERTEX), e = buffer(elements, GPUBufferUsage.INDEX)
      slots[id] = { v, e, count: elements.length, destroy() { v.destroy(); e.destroy() } }
    }
  }
  update({ id: 0, pixels: new Uint8Array([255, 255, 255, 255]) })
  let instances
  return {
    draw(pass, { draws, updates }) {
      updates.forEach(update)
      if (!draws.length) return
      if (!instances || instances.size < draws.byteLength) {
        instances?.destroy()
        instances = buffer(draws, GPUBufferUsage.VERTEX)
      } else device.queue.writeBuffer(instances, 0, draws)
      pass.setVertexBuffer(1, instances)
      for (let i = 0; i < draws.length;) {
        let end = i + 48
        while (end < draws.length && draws[i+44] === draws[end+44] &&
               draws[i+45] === draws[end+45] && draws[i+35] === draws[end+35]) end += 48
        const mesh = slots[draws[i + 44]]
        if (draws[i+35] && !transparentPipeline) transparentPipeline = makePipeline(true)
        pass.setPipeline(draws[i+35] ? transparentPipeline : pipeline)
        pass.setBindGroup(0, slots[draws[i + 45]].group)
        pass.setVertexBuffer(0, mesh.v)
        pass.setIndexBuffer(mesh.e, 'uint32')
        pass.drawIndexed(mesh.count, (end-i)/48, 0, 0, i/48)
        i = end
      }
    },
    release(ids) {
      for (const id of ids) update({ id })
    },
    dispose() {
      for (const slot of slots) slot?.destroy()
      instances?.destroy()
    },
  }
}

// A small CPU triangle rasterizer for browsers without WebGPU. Keep the
// depth buffer and immutable uploads between frames, including resizes.
export function indexedCPU(ctx, canvas) {
  const slots = [{ width: 1, height: 1, pixels: new Uint8Array([255,255,255,255]) }]
  let image, depth
  const v = new Float64Array(27)
  function triangle(a, p, mesh, tex, i, width, height) {
    for (let k = 0; k < 3; k++) {
      const j = 11 * mesh.elements[i + k], b = mesh.vertices
      const x = b[j], y = b[j+1], z = b[j+2]
      const w = a[p+3]*x + a[p+7]*y + a[p+11]*z + a[p+15]
      if (w <= 0) return
      const o = k*9
      for (let h = 0; h < 3; h++)
        v[o+h] = (a[p+h]*x + a[p+h+4]*y + a[p+h+8]*z + a[p+h+12])/w
      v[o] = (1+v[o])*width*.5
      v[o+1] = (1-v[o+1])*height*.5
      v[o+3] = 1/w
      let norm = 0, dot = 0
      for (let h = 0; h < 3; h++) {
        const n = a[p+16+h]*b[j+6] + a[p+20+h]*b[j+7] + a[p+24+h]*b[j+8]
        v[o+4+h] = n
        norm += n*n
        dot += n*a[p+28+h]
      }
      const scale = 1/Math.sqrt(Math.max(1e-12,norm))
      const diffuse = Math.max(0,dot)*scale
      for (let h = 0; h < 3; h++)
        v[o+4+h] = a[p+19] ? v[o+4+h]*scale*.5+.5 : b[j+3+h]*a[p+40+h]*(a[p+32+h] + diffuse*a[p+36+h])
      v[o+7] = b[j+9]
      v[o+8] = b[j+10]
    }
    const area = (v[9]-v[0])*(v[19]-v[1]) - (v[10]-v[1])*(v[18]-v[0])
    if (!area || (area > 0 && !a[p+46])) return
    const inclusive = (f,t) => {
      const topLeft = v[f+1] < v[t+1] || (v[f+1] === v[t+1] && v[f] > v[t])
      return area < 0 ? topLeft : !topLeft
    }
    const x0 = Math.max(0, Math.floor(Math.min(v[0],v[9],v[18])))
    const y0 = Math.max(0, Math.floor(Math.min(v[1],v[10],v[19])))
    const x1 = Math.min(width, Math.ceil(Math.max(v[0],v[9],v[18])))
    const y1 = Math.min(height, Math.ceil(Math.max(v[1],v[10],v[19])))
    for (let y = y0; y < y1; y++) {
      for (let x = x0; x < x1; x++) {
        let u = ((v[18]-v[9])*(y+.5-v[10]) - (v[19]-v[10])*(x+.5-v[9]))/area
        let t = ((v[0]-v[18])*(y+.5-v[19]) - (v[1]-v[19])*(x+.5-v[18]))/area
        let s = 1-u-t
        if (u < -1e-9 || t < -1e-9 || s < -1e-9) continue
        if (a[p+35] && ((Math.abs(u) < 1e-9 && !inclusive(9,18)) ||
            (Math.abs(t) < 1e-9 && !inclusive(18,0)) || (Math.abs(s) < 1e-9 && !inclusive(0,9)))) continue
        const at = y*width+x
        const z = Math.fround(u*v[2]+t*v[11]+s*v[20])
        if (!(z >= 0 && z < depth[at])) continue
        if (!a[p+35]) depth[at] = z
        u *= v[3]; t *= v[12]; s *= v[21]
        const inv = 1/(u+t+s)
        const tx = Math.min(tex.width-1, Math.max(0, Math.floor((u*v[7]+t*v[16]+s*v[25])*inv*tex.width)))
        const ty = Math.min(tex.height-1, Math.max(0, Math.floor((u*v[8]+t*v[17]+s*v[26])*inv*tex.height)))
        const pixel = (ty*tex.width+tx)*4
        const alpha = a[p+35] ? a[p+31]*tex.pixels[pixel+3]/255 : 1
        const dest = (1-alpha)*image.data[at*4+3]/255
        if (!(alpha+dest)) continue
        for (let k = 0; k < 3; k++) {
          const src = tex.pixels[pixel+k]*(u*v[k+4]+t*v[k+13]+s*v[k+22])*inv
          image.data[at*4+k] = (src*alpha + image.data[at*4+k]*dest)/(alpha+dest)
        }
        image.data[at*4+3] = 255*(alpha+dest)
      }
    }
  }
  return {
    draw({ draws, updates, background }) {
      for (const change of updates) slots[change.id] = change
      const { width, height } = canvas
      if (image?.width !== width || image?.height !== height) {
        image = ctx.createImageData(width, height)
        depth = new Float32Array(width*height)
      }
      depth.fill(1)
      const rgb = background < 0 ? 0 : background
      for (let i = 0; i < image.data.length; i += 4) {
        image.data[i] = rgb >> 16 & 255
        image.data[i+1] = rgb >> 8 & 255
        image.data[i+2] = rgb & 255
        image.data[i+3] = background < 0 ? 0 : 255
      }
      for (let p = 0; p < draws.length; p += 48) {
        const mesh = slots[draws[p+44]], tex = slots[draws[p+45]]
        for (let i = 0; i < mesh.elements.length; i += 3)
          triangle(draws, p, mesh, tex, i, width, height)
      }
      ctx.putImageData(image, 0, 0)
    },
    release(ids) {
      for (const id of ids) slots[id] = null
    },
    dispose() { slots.length = 0; image = depth = null },
  }
}
