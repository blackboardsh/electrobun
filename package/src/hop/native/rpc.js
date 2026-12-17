// Executed in the local top-level page's preload closure. Only the native
// bridge receives requests, never the DOM's cross-frame message channel.
const rpc = (() => {
  const handlers = new Map()
  const pending = new Map()
  let next = 0
  const valid = name => typeof name === 'string' && /^[A-Za-z][A-Za-z0-9_.-]{0,62}$/.test(name)
  const encode = value => {
    if (typeof value === 'string' && !value.includes('\0')) return 's' + value
    if (typeof value === 'boolean') return value ? 'b1' : 'b0'
    if (Number.isInteger(value) && (value | 0) === value) return 'i' + value
    throw Error('invalid-value')
  }
  function decode(text) {
    if (text[0] === 's') return text.slice(1)
    if (text === 'b1' || text === 'b0') return text === 'b1'
    if (text[0] === 'i' && 'i' + (Number(text.slice(1)) | 0) === text) return Number(text.slice(1))
    throw Error('invalid-value')
  }
  function send(packet) {
    if (packet.length > 4000) throw Error('too-large')
    post('rpc', packet)
  }
  function handle(name, fn) {
    if (!valid(name) || typeof fn !== 'function') throw Error('invalid-method')
    handlers.set(name, fn)
    return () => { if (handlers.get(name) === fn) handlers.delete(name) }
  }
  function request(name, value, timeout = 5000) {
    return new Promise((resolve, reject) => {
      if (!valid(name)) throw Error('invalid-method')
      if (!Number.isInteger(timeout) || timeout < 1 || timeout > 60000) throw Error('invalid-timeout')
      if (pending.size >= 32) throw Error('busy')
      const id = String(++next)
      const packet = 'q' + id + ':' + name + ':' + encode(value)
      const timer = setTimeout(() => {
        pending.delete(id)
        reject(Error('timeout'))
      }, timeout)
      pending.set(id, {resolve, reject, timer})
      try { send(packet) } catch (e) {
        pending.delete(id)
        clearTimeout(timer)
        reject(e)
      }
    })
  }
  async function deliver(packet) {
    const end = packet.indexOf(':')
    const id = packet.slice(1, end)
    if (end < 2 || !/^[1-9][0-9]{0,9}$/.test(id)) return
    const body = packet.slice(end + 1)
    if (packet[0] === 'q') {
      const sep = body.indexOf(':')
      const handler = sep > 0 && handlers.get(body.slice(0, sep))
      if (!handler) return send('e' + id + ':unknown-method')
      try {
        const reply = await handler(decode(body.slice(sep + 1)))
        send('r' + id + ':' + encode(reply))
      } catch {
        send('e' + id + ':handler-error')
      }
      return
    }
    const entry = pending.get(id)
    if (!entry || !['e', 'r'].includes(packet[0])) return
    pending.delete(id)
    clearTimeout(entry.timer)
    if (packet[0] === 'e') return entry.reject(Error(body))
    try { entry.resolve(decode(body)) } catch (e) { entry.reject(e) }
  }
  Object.defineProperty(window, '__sparkDeliverRpc', {value: deliver})
  return Object.freeze({handle, request})
})()
