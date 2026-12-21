// The trusted UI renderer supplies one missing cluster at a time. Let the
// browser pick fonts from the platform cascade without loading font files.
// A detached canvas only contains glyphs rendered here, never app imagery.
export function systemGlyphs(memory) {
  let canvas, context, decoder, unavailable = false
  return function systemGlyph(p, n, size, flags, dx, box, pixels) {
    if (unavailable || !(size > 0 && size <= 512) || !(n > 0 && n <= 96)) return 0
    try {
      if (!context) {
        canvas = document.createElement('canvas')
        canvas.width = canvas.height = 32
        context = canvas.getContext('2d', {willReadFrequently:true})
        decoder = new TextDecoder()
        if (!context) {
          unavailable = true
          return 0
        }
      }
      const data = memory()
      const text = decoder.decode(new Uint8Array(data, p >>> 0, n))
      const face = (flags & 2 ? 'italic ' : '') + (flags & 1 ? 'bold ' : '') +
        size + 'px ' + (flags & 4 ? 'emoji, ' : '') + 'system-ui, sans-serif'
      const bounds = box ? new Int32Array(data, box >>> 0, 4) : null
      if (!pixels) {
        context.font = face
        context.direction = 'ltr'
        const m = context.measureText(text)
        if (bounds) {
          // Ink can extend outside the advance. Include edge antialiasing
          // and the fractional pen offset used by both renderers.
          const left = Math.floor(dx - (m.actualBoundingBoxLeft || 0)) - 1
          const right = Math.ceil(dx + (m.actualBoundingBoxRight || m.width)) + 1
          const top = Math.ceil(m.actualBoundingBoxAscent ?? size) + 1
          const bottom = Math.ceil(m.actualBoundingBoxDescent ?? size * 0.3) + 1
          bounds.set([right - left, top + bottom, left, top])
        }
        return m.width
      }
      const [w,h,left,top] = bounds
      if (w <= 0 || h <= 0 || w > 512 || h > 512) return 0
      if (canvas.width < w) canvas.width = 2 ** Math.ceil(Math.log2(w))
      if (canvas.height < h) canvas.height = 2 ** Math.ceil(Math.log2(h))
      context.font = face
      context.direction = 'ltr'
      context.fillStyle = '#fff'
      context.fillText(text, dx - left, top)
      const rgba = context.getImageData(0, 0, w, h).data
      context.clearRect(0, 0, canvas.width, canvas.height)
      const dest = new Uint8Array(data, pixels >>> 0, rgba.length)
      // Ordinary glyphs honor the style's text color. Color fonts supply
      // their own ink even when the requested fill is white.
      let color = false
      for (let i = 0; i < rgba.length; i += 4) {
        if (rgba[i+3] >= 16 && (rgba[i] < 240 || rgba[i+1] < 240 || rgba[i+2] < 240)) {
          color = true
          break
        }
      }
      if (!color) {
        for (let i = 0; i < rgba.length; i += 4) dest[i >> 2] = rgba[i+3]
        return 1
      }
      // Canvas ImageData is unpremultiplied RGBA. The text backend expects
      // premultiplied BGRA for its color atlas and CPU compositor.
      for (let i = 0; i < rgba.length; i += 4) {
        const alpha = rgba[i+3]
        dest[i] = (rgba[i+2] * alpha + 127) / 255
        dest[i+1] = (rgba[i+1] * alpha + 127) / 255
        dest[i+2] = (rgba[i] * alpha + 127) / 255
        dest[i+3] = alpha
      }
      return 4
    } catch {
      // Sandboxed hosts may deny Canvas readback. Keep embedded fonts usable.
      unavailable = true
      if (canvas) canvas.width = canvas.height = 0
      return 0
    }
  }
}
