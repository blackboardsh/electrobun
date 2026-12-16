import { thunder } from './thunder.js'

// The template stays in GPU UI. Only the host can create compositor layers.
export function mountViews(root, view, runtime, tick, passes) {
  const { ui, copy } = view
  const layers = []
  for (const tag of ['gpuview', 'webview']) {
    const id = ui.findView(...copy(tag))
    if (!id) continue
    const ptr = ui.alloc(2048)
    const n = ui.viewSource(id, ptr, 2048)
    const src = new TextDecoder().decode(
      new Uint8Array(ui.memory.buffer, ptr, n),
    )
    const host = document.createElement('div')
    host.className = tag
    host.style.cssText = 'position:absolute;overflow:hidden;border-radius:12px'
    host.hidden = true
    if (passes && tag === 'gpuview') {
      host.style.borderRadius = '0'
      for (const canvas of root.querySelectorAll(':scope > canvas')) {
        canvas.style.pointerEvents = 'none'
        canvas.style.zIndex = '1'
      }
    }
    root.append(host)
    layers.push({ host, id, src, tag })
  }
  return {
    draw(data) { for (const layer of layers) layer.surface?.draw(data) },
    navigate(kind, url) {
      const layer = layers.find(x => x.tag === 'webview')
      if (!layer || !runtime.webview) return
      if (kind === 'navigate') {
        if (!url.startsWith('https://')) return
        layer.history.splice(++layer.position, Infinity, url)
      } else if (kind === 'back' && layer.position) layer.position--
      else if (kind === 'forward' && layer.position + 1 < layer.history.length) layer.position++
      else if (kind !== 'reload') return
      layer.dispose?.()
      layer.host.replaceChildren()
      layer.dispose = runtime.webview(layer.host, layer.history[layer.position])
    },
    layout() {
      for (const { host, id } of layers) {
        const p = ui.viewBounds(id)
        if (!p) {
          host.hidden = true
          continue
        }
        const [x, y, w, h] = new Float32Array(ui.memory.buffer, p, 4)
        host.hidden = w <= 0 || h <= 0
        Object.assign(host.style, {
          left: x + 'px',
          top: y + 'px',
          width: w + 'px',
          height: h + 'px',
        })
      }
    },
    attach() {
      for (const layer of layers) {
        const { host, src, tag } = layer
        if (tag === 'gpuview') {
          layer.surface = thunder(host, runtime.graphics, tick, passes)
          layer.dispose = layer.surface.dispose
        }
        else if (tag === 'webview' && runtime.webview) {
          layer.history = [src]
          layer.position = 0
          layer.dispose = runtime.webview(host, src)
        }
        else host.textContent = 'Unsupported ' + tag
      }
    },
    dispose() {
      for (const layer of layers) layer.dispose?.()
    },
  }
}
