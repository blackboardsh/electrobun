// Spread the result into the guest's "hop" imports. Resolve memory on demand
// because Wasm growth invalidates existing views. No guest pointers are kept.
export function createIntlImports(memory) {
  const decoder = new TextDecoder('utf-16le', { ignoreBOM: true })
  const encoder = new TextEncoder()
  const formats = new Map()
  const buffer = () => {
    const current = memory()
    return current instanceof WebAssembly.Memory ? current.buffer : current
  }
  function read(ptr) {
    const bytes = buffer()
    const length = new DataView(bytes).getUint32(ptr - 4, true)
    if ((length & 1) || length > 0x1000000) throw new RangeError('Invalid Spark string')
    return decoder.decode(new Uint8Array(bytes, ptr, length))
  }

  // Limit the number of retained ICU objects even for guest-provided locales.
  function cached(ctor, locale, options) {
    const key = JSON.stringify([ctor.name, locale, options])
    if (formats.has(key)) return formats.get(key)
    const formatter = new ctor(locale || undefined, options)
    if (formats.size >= 64) formats.delete(formats.keys().next().value)
    formats.set(key, formatter)
    return formatter
  }
  function date(value, style, zone, locale) {
    const instant = new Date(value)
    if (!Number.isFinite(instant.getTime())) return ''
    if (style === 'iso') return instant.toISOString()
    const numeric = 'numeric', two = '2-digit'
    const options = zone ? { timeZone: zone } : {}
    switch (style) {
      case 'datetime':
      case 'date':
        options.year = options.month = options.day = numeric
        if (style === 'datetime') options.hour = options.minute = options.second = numeric
        break
      case 'shortDate':
      case 'monthDay':
        options.month = 'short'
        options.day = numeric
        if (style === 'shortDate') options.year = numeric
        break
      case 'time':
        options.hour = options.minute = options.second = numeric
        break
      case 'hm':
      case 'hms':
      case 'hms24':
        options.hour = options.minute = two
        if (style !== 'hm') options.second = two
        if (style === 'hms24') options.hour12 = false
        break
      default: return ''
    }
    return cached(Intl.DateTimeFormat, locale, options).format(instant)
  }
  function format(kind, value, text, zone, locale) {
    switch (kind) {
      case 'date': return date(value, text, zone, locale)
      case 'number':
        return cached(Intl.NumberFormat, locale, { maximumFractionDigits: Number(text) }).format(value)
      case 'currency':
        return cached(Intl.NumberFormat, locale, { style: 'currency', currency: text }).format(value)
      case 'lower': return text.toLocaleLowerCase(locale || undefined)
      case 'upper': return text.toLocaleUpperCase(locale || undefined)
      case 'zone': return new Intl.DateTimeFormat().resolvedOptions().timeZone
      default: return ''
    }
  }
  return {
    intlCompare(a, b, locale) {
      const left = read(a), right = read(b), language = read(locale)
      try {
        return Math.sign(cached(Intl.Collator, language).compare(left, right))
      } catch (error) {
        if (!(error instanceof RangeError)) throw error
        return Math.sign(cached(Intl.Collator, '').compare(left, right))
      }
    },
    intlParseDate(value) {
      return Date.parse(read(value))
    },
    intlFormat(kind, value, text, zone, locale, dest, capacity) {
      const op = read(kind), input = read(text), tz = read(zone), language = read(locale)
      let result
      try {
        result = format(op, value, input, tz, language)
      } catch (error) {
        if (!(error instanceof RangeError)) throw error
        return 0
      }
      const bytes = encoder.encode(result)
      if (bytes.length <= capacity) new Uint8Array(buffer(), dest, bytes.length).set(bytes)
      return bytes.length
    },
  }
}
