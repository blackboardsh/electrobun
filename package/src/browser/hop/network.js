// Installed only in a Spark OS worker with a desktop snapshot. Never proxy
// through Dash or inherit the viewer's cookies, referrer or authentication.
export function networkImports(memory, string, complete) {
  const requests = new Map()
  let next = 0
  function request(method, url, handler, body, raw) {
    if (
      !handler ||
      requests.size >= 8 ||
      !/^(GET|POST|PUT|PATCH|DELETE|HEAD)$/.test(method)
    )
      return 0
    if (body && (method === 'GET' || method === 'HEAD' || method === 'DELETE'))
      return 0
    if (/[\x00-\x20\x7f\\]/.test(url)) return 0
    const target = new URL(url)
    // Use HTTPS DNS names only. Local network policy and CORS are enforced
    // by the browser, including names resolved to private addresses.
    if (target.protocol !== 'https:' || target.username || target.password)
      return 0
    const host = target.hostname.replace(/\.$/, '')
    if (
      !host.includes('.') ||
      /(^|\.)(localhost|local|internal|home|lan|localdomain|arpa)$|^\[|^[\d.]+$/.test(
        host,
      )
    )
      return 0
    const headers = new Headers()
    const lines = raw ? raw.split('\n') : []
    if (lines.length > 32) return 0
    for (const line of lines) {
      const match = /^([a-zA-Z0-9-]+):([ -~]*)$/.exec(line)
      if (
        !match ||
        /^(proxy-|sec-|(?:host|connection|upgrade|content-length|transfer-encoding|expect|trailer|te|cookie|origin|referer|accept-encoding)$)/i.test(
          match[1],
        )
      )
        return 0
      headers.append(match[1], match[2].trim())
    }
    next = next === 2147483647 ? 1 : next + 1
    const id = next
    const record = { status: 0, bytes: new Uint8Array(), ready: false }
    requests.set(id, record)
    const controller = new AbortController()
    const timer = setTimeout(() => controller.abort(), 30000)
    ;(async () => {
      try {
        const response = await fetch(target, {
          method,
          headers,
          body: body ? new TextEncoder().encode(body) : undefined,
          credentials: 'omit',
          referrerPolicy: 'no-referrer',
          mode: 'cors',
          cache: 'no-store',
          redirect: 'error',
          signal: controller.signal,
        })
        if (response.body) {
          const reader = response.body.getReader()
          const bytes = new Uint8Array(1048576)
          let offset = 0
          for (;;) {
            const { done, value } = await reader.read()
            if (done) break
            if (offset + value.byteLength > bytes.length) {
              controller.abort()
              return
            }
            bytes.set(value, offset)
            offset += value.byteLength
          }
          record.bytes = bytes.subarray(0, offset)
        }
        record.status = response.status
      } catch {
        // Includes browser policy errors and timeouts.
      } finally {
        clearTimeout(timer)
        record.ready = true
        complete(handler, id)
      }
    })()
    return id
  }
  return {
    httpRequest(...args) {
      try {
        return request(...args.map(string))
      } catch {
        return 0
      }
    },
    httpStatus: (id) => requests.get(id)?.status || 0,
    httpRead(id, ptr, capacity) {
      const bytes = requests.get(id)?.bytes
      if (!bytes || (capacity && capacity !== bytes.length)) return 0
      if (capacity) new Uint8Array(memory(), ptr, capacity).set(bytes)
      return bytes.length
    },
    httpRelease(id) {
      if (requests.get(id)?.ready) requests.delete(id)
    },
  }
}
