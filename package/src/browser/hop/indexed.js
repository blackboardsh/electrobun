// Runs in the guest worker. Copy only immutable uploads and per-frame draw
// records out of Wasm. Neither the canvas nor the GPU sees guest pointers.
export function retained(memory, canUpload) {
  const slots = new Array(1025)
  const changes = new Map()
  let bytes = 0
  function resource(kind, ptr, n, indices, m) {
    if (![kind, ptr, n, indices, m].every(Number.isInteger))
      throw Error('Invalid Thunder resource arguments')
    if (kind > 0) {
      if (!slots[kind]) throw Error('Unknown Thunder resource')
      bytes -= slots[kind].bytes
      slots[kind] = undefined
      changes.set(kind, { id: kind })
      return 0
    }
    if (!canUpload()) throw Error('Upload outside a Thunder frame')
    const id = slots.findIndex((slot, i) => i > 0 && !slot)
    if (id < 0) throw Error('Too many Thunder resources')
    const texture = kind === -1
    if (n <= 0 || m <= 0 || (texture ? n > 2048 || m > 2048 :
        kind !== 0 || n > 65536 || m > 393216 || m % 3))
      throw Error('Invalid Thunder resource')
    const size = texture ? n * m * 4 : n * 44 + m * 4
    if (bytes + size > 32 * 1024 * 1024) throw Error('Thunder resource budget exceeded')
    const buffer = memory()
    if (texture) {
      const pixels = new Uint8Array(buffer, ptr, size).slice()
      changes.set(id, { id, pixels, width: n, height: m })
    } else {
      const vertices = new Float32Array(buffer, ptr, n * 11).slice()
      const elements = new Uint32Array(buffer, indices, m).slice()
      if (!vertices.every(Number.isFinite) || !elements.every(i => i < n))
        throw Error('Invalid indexed geometry')
      changes.set(id, { id, vertices, elements })
    }
    bytes += size
    slots[id] = { bytes: size, texture, n, m }
    return id
  }

  function indexed(ptr, count, background) {
    if (!canUpload() || ![ptr,count,background].every(Number.isInteger) || count < 0 || count > 1024) throw Error('Invalid Thunder pass')
    const draws = new Float32Array(memory(), ptr, count * 48).slice()
    if (!draws.every(Number.isFinite)) throw Error('Invalid Thunder transform')
    let indices = 0
    for (let p = 0; p < draws.length; p += 48) {
      const mesh = slots[draws[p + 44]], tex = slots[draws[p + 45]]
      if (!mesh || mesh.texture || (draws[p + 45] !== 0 && !tex?.texture))
        throw Error('Invalid Thunder handle')
      indices += mesh.m
      if (indices > 1048576) throw Error('Thunder index budget exceeded')
      // Fill these padding lanes ourselves. Shaders must never trust the
      // dimensions in an application-provided draw command.
      draws[p + 31] = Math.min(1, Math.max(0, draws[p + 31]))
      draws[p + 35] = draws[p + 35] ? 1 : 0
      draws[p + 39] = tex?.n ?? 1
      draws[p + 43] = tex?.m ?? 1
      draws[p + 47] = draws[p + 46] ? 1 : 0
    }
    const updates = [...changes.values()]
    changes.clear()
    return { draws, background, updates }
  }
  // Disposals can occur after present or in a UI event with no subsequent
  // frame. Reclaim those immediately even if animation has stopped.
  function flushReleases(commands) {
    if (!changes.size) return
    const releases = []
    for (const [id, update] of changes) {
      if (update.pixels || update.vertices) continue
      changes.delete(id)
      releases.push(id)
    }
    if (releases.length) commands.push({ kind: 'frame', value: { releases } })
  }

  return { resource, indexed, flushReleases }
}

export function transfers(commands) {
  const list = []
  for (const { kind, value } of commands) {
    if (kind !== 'frame' || value.releases) continue
    if (value.passes) {
      for (const op of value.passes) if (op.data instanceof Uint8Array) list.push(op.data.buffer)
    } else if (!value.draws) list.push(value.buffer)
    else {
      list.push(value.draws.buffer)
      for (const update of value.updates) {
        if (update.pixels) list.push(update.pixels.buffer)
        if (update.elements) list.push(update.vertices.buffer, update.elements.buffer)
      }
    }
  }
  return list
}

// The worker transfers each immutable upload once. Keep one app copy here
// and populate a window's GPU cache only when its draw references that ID.
export function sceneResources() {
  const assets = new Map()
  const caches = new Map()
  function release(ids) {
    for (const id of ids) assets.delete(id)
    for (const [target, cached] of caches) {
      const releases = ids.filter(id => cached.delete(id))
      if (releases.length) target.draw({ releases })
    }
  }
  return {
    forget(target) { caches.delete(target) },
    draw(target, frame) {
      if (frame.releases) return release(frame.releases)
      if (!frame.draws) return target?.draw(frame)
      for (const update of frame.updates) {
        // A handle can be released and immediately reused in one guest turn.
        if (assets.has(update.id)) release([update.id])
        if (update.vertices || update.pixels) assets.set(update.id, update)
      }
      if (!target) return
      const cache = caches.get(target) ?? new Set()
      caches.set(target, cache)
      const updates = []
      for (let p = 0; p < frame.draws.length; p += 48) {
        for (let i = p + 44; i <= p + 45; i++) {
          const id = frame.draws[i]
          if (!id || cache.has(id)) continue
          const asset = assets.get(id)
          if (!asset) throw Error('Missing Thunder upload')
          cache.add(id)
          updates.push(asset)
        }
      }
      target.draw({ ...frame, updates })
    },
  }
}
