// Only installed for a Spark desktop. Handles are local to the current guest.
// Cache same-turn changes, and reconcile with user-driven events on dispatch.
export function windowImports(string, enqueue, record, readText, snapshot, memory) {
  let nextWindow = 0,
    nextView = 0
  const windows = new Map([[0, { flags: 1 }]])
  const views = new Map()
  const surfaces = new Set()
  let currentUI = 0
  const supported = (url) => {
    if (/^views:\/\/mainview\/[\w.-]+\.html$/.test(url)) return true
    try {
      if (!snapshot.reader || !url.startsWith('https://') || /[\s\\]/.test(url)) return false
      const parsed = new URL(url)
      return !parsed.username && !parsed.password
    } catch {
      return false
    }
  }
  return {
    sync(state) {
      currentUI = state?.currentUI ?? 0
      if (!state) return
      for (const id of windows.keys()) {
        if (id <= state.latest && !state.windows.has(id)) windows.delete(id)
      }
      for (const id of surfaces) if (!windows.has(id)) surfaces.delete(id)
      for (const [id, win] of state.windows)
        if (windows.has(id)) windows.set(id, win)
      for (const [id, view] of views)
        if (!windows.has(view.owner)) views.delete(id)
      for (const view of views.values()) view.event = null
      if (state.event) {
        const view = views.get(state.event.id)
        if (view) view.event = state.event
      }
    },
    methods: {
      uiWindow(op, id, p, aux, cap) {
        if (op === 6) return currentUI
        const win = windows.get(id)
        if (!id || !win?.ready || op < 0 || op > 5) return 0
        if (op === 1) return Number(!!win.mounted)
        if (op === 0 ? surfaces.has(id) : !surfaces.has(id)) return 0
        const key = string(p)
        if (!key) return 0
        if (op === 4) return readText(win.fields?.get(key) ?? '', aux, cap)
        if (op === 5 && !win.fields?.has(key)) return 0
        let data
        if (op === 2) {
          if (aux < 0 || aux > memory().byteLength - 8) return 0
          data = new DataView(memory()).getFloat64(aux, true)
          if (!Number.isFinite(data)) return 0
        } else data = string(aux)
        if (op === 0) surfaces.add(id)
        if (op === 5) win.fields.set(key, data)
        enqueue({ kind: 'uiWindow', value: { op, id, key, data } })
        return 1
      },
      windowCommand(op, id, p, a, b) {
        const options = op === 0 ? id : 0
        if (options < 0 || options > 511 || (options & 192) === 192) return -1
        if (op === 0 || op === 6) {
          if (a < 64 || b < 64 || a > 8192 || b > 8192) return op === 0 ? -1 : 0
        }
        if (op === 0) {
          if (windows.size - Number(windows.has(0)) >= 32) return -1
          id = ++nextWindow
          windows.set(id, { flags: options & 1 ? 1 : 3, frame: [0, 0, a, b] })
        }
        const win = windows.get(id)
        if (op === 23 && win?.frame) return record(a, win.content ?? [0, 0, win.frame[2], win.frame[3]])
        if (!win || op < 0 || op > 18) return 0
        if (op === 18) {
          const [width, height] = string(p).split(',').map(Number)
          if (![width,height].every(n => Number.isInteger(n) && n >= 64 && n <= 8192)) return 0
          win.frame = [a,b,width,height]
          enqueue({kind: 'windowCommand', value: { op: 5, id, text: '', a, b }})
          enqueue({kind: 'windowCommand', value: { op: 6, id, text: '', a: width, b: height }})
          return 1
        }
        if (op === 15) return win.flags
        if (op === 16) return record(a, win.frame)
        if (op === 1 && id) {
          windows.delete(id)
          surfaces.delete(id)
          for (const [key, view] of views)
            if (view.owner === id) views.delete(key)
        }
        if ([2, 4, 7, 9].includes(op)) win.flags = (win.flags | 2) & ~4
        if (op === 3) win.flags &= ~6
        if (op === 7) win.flags |= 8
        if (op === 8) win.flags = (win.flags | 4) & ~2
        if (op === 9) win.flags &= ~24
        if (op === 10) win.flags = a ? win.flags | 16 : win.flags & ~16
        if (op === 11) win.flags = a ? win.flags | 32 : win.flags & ~32
        if (win.frame && (op === 5 || op === 6))
          win.frame.splice(op === 5 ? 0 : 2, 2, a, b)
        const text = [0, 12, 14].includes(op) ? string(p) : ''
        enqueue({ kind: 'windowCommand', value: { op, id, text, a, b, options } })
        return op === 0 ? id : 1
      },
      browserView(op, id, p, param) {
        if (op < 0 || (op > 22 && op !== 25 && op !== 28 && op !== 30) || [13, 14, 19, 20, 22].includes(op)) return 0
        const text = [0, 1, 2, 11, 21, 25, 28].includes(op) ? string(p) : ''
        if ((op === 0 || op === 2) && !supported(text)) return 0
        if (op === 0) {
          if (!windows.has(id) || views.size >= 32) return 0
          const owner = id
          id = ++nextView
          views.set(id, {
            owner,
            position: 0,
            length: 1,
            zoom: 1000,
            local: text.startsWith('views://'),
          })
        }
        const view = views.get(id)
        if (!view || (op === 25 && !view.local)) return 0
        if (op === 28) {
          // A guest can call the raw import directly. Forward only bounded
          // numeric rectangles, never a guest-provided CSS string.
          let rects
          try {
            rects = JSON.parse(text)
          } catch {
            return 0
          }
          if (!Array.isArray(rects) || rects.length > 32) return 0
          const mask = []
          for (const rect of rects) {
            if (!rect || typeof rect !== 'object') return 0
            const { x, y, width, height } = rect
            if (![x, y, width, height].every(n => Number.isInteger(n) && Math.abs(n) <= 32768)
              || width <= 0 || height <= 0) return 0
            mask.push([x, y, x + width, y + height])
          }
          enqueue({ kind: 'browserView', value: { op, id, owner: view.owner, mask } })
          return 1
        }
        if (op === 1 && !/^-?\d+,-?\d+,\d+,\d+$/.test(text)) return 0
        if (op === 1) {
          const [x, y, w, h] = text.split(',').map(Number)
          if (
            ![x, y, w, h].every(Number.isSafeInteger) ||
            w <= 0 ||
            h <= 0 ||
            w > 16384 ||
            h > 16384
          )
            return 0
        }
        if (op === 2) {
          if (view.local !== text.startsWith('views://')) return 0
          view.position = Math.min(view.position + 1, 63)
          view.length = view.position + 1
        }
        if (op === 3 && !view.position) return 0
        if (op === 3) view.position--
        if (op === 4 && view.position + 1 >= view.length) return 0
        if (op === 4) view.position++
        if (op === 6) views.delete(id)
        if (op === 10) {
          if (param < 250 || param > 5000) return 0
          view.zoom = param
        }
        if (op === 15) return Number(view.position > 0)
        if (op === 16) return Number(view.position + 1 < view.length)
        if (op === 17) return view.zoom
        if (op === 18) return 1
        enqueue({
          kind: 'browserView',
          value: { op, id, owner: view.owner, text, param },
        })
        return op === 0 ? id : 1
      },
      browserViewEvent(id, field, ptr, cap) {
        if (field !== 0 && field !== 1) return 0
        const event = views.get(id)?.event
        return event
          ? readText(field === 0 ? event.name : event.detail, ptr, cap)
          : 0
      },
    },
  }
}
