// Synchronous snapshot only. The worker never sees the backing store or account.
export function storageImports(memory, string, enqueue, snapshot) {
  const files = snapshot.files ?? new Map()
  const encoder = new TextEncoder()
  let used = 0
  for (const data of files.values()) used += data.byteLength
  const valid = (part) =>
    part &&
    !/[\x00-\x1f:\\<>|?*"]|[. ]$/.test(part) &&
    encoder.encode(part).length <= 255
  return {
    file(op, p, ptr, len) {
      const path = string(p)
      const parts = path.split('/')
      if ((path || op < 4) && !parts.every(valid)) return -1
      if (
        len < 0 ||
        len > 8388608 ||
        ptr < 0 ||
        ptr > memory().byteLength - len
      )
        return -1
      const prior = files.get(path)
      if (op === 2 || op === 3) {
        if (op === 3 && !prior) return -1
        const size = used - (prior?.length ?? 0) + len
        if (size > 16777216 || (!prior && files.size >= 2048)) return -1
        if (!prior) {
          for (const name of files.keys()) {
            if (name.startsWith(path + '/') || path.startsWith(name + '/'))
              return -1
          }
        }
        const value =
          op === 2 ? new Uint8Array(memory(), ptr, len).slice() : null
        if (value) files.set(path, value)
        else files.delete(path)
        used = size
        enqueue({ kind: 'file', name: path, value })
        return 0
      }
      let bytes = prior
      if (op === 4 || op === 5) {
        const prefix = path ? path + '/' : ''
        const names = []
        for (const name of files.keys()) {
          const base = name.slice(prefix.length)
          if (name.startsWith(prefix) && !base.includes('/')) names.push(base)
        }
        bytes = encoder.encode(names.join('\n'))
      }
      if (!bytes || op < 0 || op > 5) return -1
      if (op === 1 || op === 5) {
        if (len !== bytes.length) return -1
        new Uint8Array(memory(), ptr, len).set(bytes)
      }
      return bytes.length
    },
  }
}
