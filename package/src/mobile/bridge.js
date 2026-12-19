// Loaded only by packaged mobile pages. Private app files are string keys,
// never paths accepted by a native filesystem.
(() => {
  const ios = window.webkit?.messageHandlers?.spark
  const android = window.SparkHost
  const decoder = new TextDecoder()
  const encoder = new TextEncoder()
  const encode = bytes => {
    let raw = ''
    for (let i = 0; i < bytes.length; i += 8192)
      raw += String.fromCharCode(...bytes.subarray(i, i + 8192))
    return btoa(raw)
  }
  const decode = s => Uint8Array.from(atob(s), c => c.charCodeAt(0))
  const initial = window.__sparkInitial
  delete window.__sparkInitial
  const raw = initial ? decoder.decode(decode(initial)) : android?.snapshot() ?? '{}'
  const files = new Map(Object.entries(JSON.parse(raw)).map(([path, data]) => [path, decode(data)]))
  const event = (name, detail) => window.dispatchEvent(new CustomEvent('spark:' + name, { detail }))
  const report = error => {
    console.error('Spark mobile host error', error)
    event('error', String(error))
  }
  const send = async (op, text, data) => {
    if (ios) return ios.postMessage({op, text, data: data ?? null})
    if (!android) throw Error('No mobile host')
    if (op === 'share') return android.share(text)
    if (op === 'file') return android.store(text, data ?? null)
    if (op === 'dispatch') {
      const reply = android.request(text)
      if (reply == null) throw Error('Native main process unavailable')
      return reply
    }
  }
  const dispatch = async text => {
    if (typeof text !== 'string' || text.includes('\0') || encoder.encode(text).length > 65536)
      throw Error('Expected a UTF-8 message up to 64 KiB without NUL')
    return send('dispatch', text)
  }
  let size = 0
  for (const data of files.values()) size += data.length
  function persist(path, data) {
    if (typeof path !== 'string' || !path || path.length > 4096 ||
        path.split('/').some(part => !part || /[\x00-\x1f:\\<>|?*"]|[. ]$/.test(part) || encoder.encode(part).length > 255)) return false
    const prior = files.get(path)
    const total = size - (prior?.length || 0) + (data?.length || 0)
    if ((!prior && !data) || (!prior && files.size >= 2048) || data?.length > 8388608 || total > 16777216) return false
    if (!prior) for (const name of files.keys()) {
      if (name.startsWith(path + '/') || path.startsWith(name + '/')) return false
    }
    if (data) files.set(path, data)
    else files.delete(path)
    size = total
    send('file', path, data ? encode(data) : null).then(ok => {
      if (!ok) report(Error('Could not persist the file'))
    }, report)
    return true
  }
  const native = Boolean(window.__sparkNative || android?.hasNative())
  const bridge = Object.freeze({
    dispatch,
    shareText(text) {
      if (typeof text === 'string' && text.trim() && text.length <= 65536)
        send('share', text).catch(report)
    },
    readTextFile: path => files.has(path) ? decoder.decode(files.get(path)) : null,
    writeTextFile: (path, text) => typeof text === 'string' && persist(path, encoder.encode(text)),
    removeFile: path => persist(path, null),
    snapshot: () => new Map(files),
    persist,
  })
  window.electrobunMobile = bridge
  let suspended = false
  window.__sparkLifecycle = pause => {
    if (pause === suspended) return
    suspended = pause
    event(pause ? 'suspend' : 'resume')
    if (native) dispatch(pause ? 'pause' : 'resume').catch(report)
  }
  if (native) dispatch('start').catch(report)
})()
