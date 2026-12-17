// Only Spark OS installs these imports. Files stay in the app's asset map.
export function trayImports(string, send, snapshot, readText, record, metrics) {
  const trays = new Map()
  let next = 1,
    event
  function icon(path) {
    if (!path) return true
    if (!/\.(png|ico)$/i.test(path)) return false
    if (
      path.split('/').some((s) => !s || s.startsWith('.') || /[\\:\0]/.test(s))
    )
      return false
    const data = snapshot.assets?.get(path)
    if (!(data instanceof Uint8Array) || data.length > 8388608) return false
    return (
      [137, 80, 78, 71, 13, 10, 26, 10].every((v, i) => data[i] === v) ||
      [0, 0, 1, 0].every((v, i) => data[i] === v)
    )
  }
  function validMenu(items, depth = 0) {
    if (!Array.isArray(items) || depth > 8) return false
    for (const item of items) {
      if (!item || typeof item !== 'object' || Array.isArray(item)) return false
      if ('submenu' in item && !validMenu(item.submenu, depth + 1)) return false
      for (const key of ['type', 'role', 'label', 'action', 'accelerator'])
        if (key in item && typeof item[key] !== 'string') return false
      for (const key of ['enabled', 'hidden', 'checked'])
        if (key in item && typeof item[key] !== 'boolean') return false
    }
    return true
  }
  return {
    has: (id) => trays.has(id),
    sync(state) {
      event = state?.trayEvent
    },
    methods: {
      createTray(t, h, p, template, size) {
        if (trays.size >= 16 || size < 8 || size > 128) return 0
        const title = string(t),
          handler = string(h),
          image = string(p)
        if (!icon(image)) return 0
        const id = next++
        trays.set(id, true)
        send('sparkTray', id, {
          op: 0,
          title,
          handler,
          image,
          template: !!template,
          size,
        })
        return id
      },
      trayAction(id, op, p) {
        if (!trays.has(id) || op < 0 || op > 6) return 0
        if (!op) return 1
        const value = op === 3 || op >= 5 ? string(p) : ''
        if (op === 5 && !icon(value)) return 0
        let items
        if (op === 6) {
          try {
            items = JSON.parse(value)
          } catch {
            return 0
          }
          if (!validMenu(items)) return 0
        }
        if (op === 4) trays.delete(id)
        send('sparkTray', id, { op, value, items })
        return 1
      },
      trayFrame(id, ptr) {
        if (!trays.has(id)) return 0
        return record(ptr, metrics()?.trays?.get(id))
      },
      trayEventAction(id, ptr, cap) {
        return event?.id === id ? readText(event.action, ptr, cap) : 0
      },
    },
  }
}
