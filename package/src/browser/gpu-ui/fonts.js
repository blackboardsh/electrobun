// Each entry in a window's font table is a family name mapped to a
// Uint8Array, a {data, weight, italic} descriptor, or an array of faces.
// All regions in the same renderer share a font backend.
export function registerFace(ui, copy, name, input, registered) {
  const descriptor = ArrayBuffer.isView(input) ? {data:input} : input
  const {data, weight=400, italic=false} = descriptor ?? {}
  if (!name?.trim() || !ArrayBuffer.isView(data) || !data.byteLength || data.BYTES_PER_ELEMENT !== 1 ||
      !Number.isFinite(weight) || weight < 1 || weight > 1000 || typeof italic !== 'boolean') {
    throw TypeError('Invalid font face: '+name)
  }
  const key = JSON.stringify([name.toLowerCase(),weight,italic])
  const previous = registered?.get(key)
  if (previous === data) return
  if (previous) throw Error('Use the same font resource throughout a window: '+name)
  const regular = weight === 400 && !italic
  if (!regular && !ui.addFontFace) throw Error('Font variants need a matching GPU UI engine')
  const ok = regular ? ui.addFont(...copy(name), ...copy(data))
    : ui.addFontFace(...copy(name), ...copy(data), weight, italic)
  if (!ok) throw Error('Failed font '+name)
  registered?.set(key,data)
}
