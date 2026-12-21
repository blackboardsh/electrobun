// URL parsing for Spark guests. No host calls, DOM or network access.
// Strict hierarchical URLs require // for special schemes. This parser rejects
// ambiguous hosts (including non-ASCII domains; supply IDNA ASCII labels),
// backslashes and embedded control characters instead of guessing a target.
// A parsed scheme is not authorization to navigate.
export class URL {
  href: string = ""
  protocol: string = ""
  origin: string = "null"
  username: string = ""
  password: string = ""
  hostname: string = ""
  port: string = ""
  host: string = ""
  pathname: string = ""
  search: string = ""
  hash: string = ""
  opaque: bool = false
  toString(): string { return this.href }
}

const hex = "0123456789abcdef"
const letters = "abcdefghijklmnopqrstuvwxyz"
const digits = "0123456789"

/** Percent-encode a single UTF-8 component, including query and path delimiters. */
export function encodeURLComponent(value: string): string {
  const bytes = Uint8Array.wrap(String.UTF8.encode(value))
  const alphabet = "0123456789ABCDEF"
  const output = new Uint8Array(bytes.length * 3)
  let length = 0
  for (let i = 0; i < bytes.length; ++i) {
    const b = bytes[i]
    if ((b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || "-_.!~*'()".includes(String.fromCharCode(b))) {
      output[length++] = b
    } else {
      output[length++] = 37
      output[length++] = u8(alphabet.charCodeAt(b >> 4))
      output[length++] = u8(alphabet.charCodeAt(b & 15))
    }
  }
  return String.UTF8.decodeUnsafe(output.dataStart, length)
}

function all(s: string, chars: string): bool {
  for (let i = 0; i < s.length; ++i) if (!chars.includes(s.charAt(i))) return false
  return s.length != 0
}

function escapePart(value: string, forbidden: string): string {
  let result = "", start = 0
  for (let i = 0; i < value.length; i++) {
    const code = value.charCodeAt(i)
    if (code > 32 && code < 127 && !forbidden.includes(value.charAt(i))) continue
    result += value.slice(start, i)
    start = i
    if (code >= 0xd800 && code < 0xdc00 && i + 1 < value.length &&
        (value.charCodeAt(i + 1) & 0xfc00) == 0xdc00) ++i
    if (code < 128) result += "%" + hex.charAt(code >> 4).toUpperCase() + hex.charAt(code & 15).toUpperCase()
    else if (start == i && code >= 0xd800 && code < 0xe000) result += "%EF%BF%BD"
    else result += encodeURLComponent(value.slice(start, i + 1))
    start = i + 1
  }
  return result + value.slice(start)
}

// Strict dotted decimal excludes legacy octal, hex and shortened IPv4.
function ipv4(host: string): bool {
  const parts = host.split(".")
  if (parts.length != 4) return false
  for (let i = 0; i < 4; ++i) {
    const p = parts[i]
    if (p.length > 3 || !all(p, digits) || (p.length > 1 && p.startsWith("0")) || I32.parseInt(p) > 255) return false
  }
  return true
}

function ipv6(input: string): string {
  let value = input
  if (value.includes(".")) {
    const pos = value.lastIndexOf(":")
    const tail = value.slice(pos + 1)
    if (pos < 0 || !ipv4(tail)) return ""
    const v = tail.split(".")
    value = value.slice(0, pos + 1) + (I32.parseInt(v[0]) * 256 + I32.parseInt(v[1])).toString(16)
      + ":" + (I32.parseInt(v[2]) * 256 + I32.parseInt(v[3])).toString(16)
  }
  const halves = value.split("::")
  if (halves.length > 2) return ""
  const left = halves[0].length ? halves[0].split(":") : new Array<string>()
  const right = halves.length == 2 && halves[1].length ? halves[1].split(":") : new Array<string>()
  const fill = 8 - left.length - right.length
  if (halves.length == 1 ? fill != 0 : fill <= 0) return ""
  for (let i = 0; i < fill; i++) left.push("0")
  const parts = left.concat(right)
  let longest = 1, first = -1, run = 0
  for (let i = 0; i < 8; ++i) {
    if (parts[i].length > 4 || !all(parts[i], hex)) return ""
    parts[i] = I32.parseInt(parts[i], 16).toString(16)
    run = parts[i] == "0" ? run + 1 : 0
    if (run > longest) {
      longest = run
      first = i + 1 - run
    }
  }
  return first < 0 ? parts.join(":") : parts.slice(0, first).join(":") + "::" + parts.slice(first + longest).join(":")
}

function defaultPort(scheme: string): string {
  if (scheme == "http:" || scheme == "ws:") return "80"
  if (scheme == "https:" || scheme == "wss:") return "443"
  return scheme == "ftp:" ? "21" : ""
}

function authority(url: URL, value: string): bool {
  const file = url.protocol == "file:"
  const at = value.lastIndexOf("@")
  if (at >= 0) {
    if (file) return false
    const info = value.slice(0, at), colon = info.indexOf(":")
    const forbidden = '"<>\x60{}:/;=@[]^|'
    url.username = escapePart(colon < 0 ? info : info.slice(0, colon), forbidden)
    if (colon >= 0) url.password = escapePart(info.slice(colon + 1), forbidden)
  }
  const raw = value.slice(at + 1)
  const colon = raw.lastIndexOf(":")
  const hasPort = colon >= 0 && colon > raw.indexOf("]")
  let host = (hasPort ? raw.slice(0, colon) : raw).toLowerCase()
  if (hasPort) {
    if (file) return false
    const port = raw.slice(colon + 1)
    let n = 0
    for (let i = 0; i < port.length; i++) {
      const digit = port.charCodeAt(i) - 48
      if (digit < 0 || digit > 9) return false
      n = n * 10 + digit
      if (n > 65535) return false
    }
    if (port.length && n.toString() != defaultPort(url.protocol)) url.port = n.toString()
  }
  if (!host.length) {
    if (value.length || defaultPort(url.protocol).length) return false
  } else if (host.startsWith("[") && host.endsWith("]")) {
    const normalized = ipv6(host.slice(1, -1))
    if (!normalized.length) return false
    host = "[" + normalized + "]"
  } else {
    if (!all(host, letters + digits + "._-")) return false
    const domain = host.endsWith(".") ? host.slice(0, -1) : host
    const last = domain.slice(domain.lastIndexOf(".") + 1)
    if (all(last, digits) || (last.startsWith("0x") && all(last.slice(2), hex))) {
      if (!ipv4(domain)) return false
      host = domain
    }
    if (file && host == "localhost") host = ""
  }
  url.hostname = host
  url.host = host + (url.port.length ? ":" + url.port : "")
  return true
}

function normalizedPath(path: string, file: bool): string {
  const parts = path.split("/"), out = new Array<string>()
  let floor = 0
  for (let i = 1; i < parts.length; i++) {
    const p = parts[i], lower = p.toLowerCase()
    const parent = lower == ".." || lower == "%2e." || lower == ".%2e" || lower == "%2e%2e"
    if (parent || lower == "." || lower == "%2e") {
      if (parent && out.length > floor) out.pop()
      if (i == parts.length - 1) out.push("")
    } else {
      if (file && !out.length && p.length == 2 && letters.includes(lower.charAt(0)) && p.endsWith(":")) floor = 1
      out.push(escapePart(p, '"<>\x60{}^'))
    }
  }
  return "/" + out.join("/")
}

function absolute(input: string): URL | null {
  const colon = input.indexOf(":")
  if (colon <= 0) return null
  const scheme = input.slice(0, colon).toLowerCase()
  if (!letters.includes(scheme.charAt(0)) || !all(scheme, letters + digits + "+.-")) return null
  const url = new URL()
  url.protocol = scheme + ":"
  const special = defaultPort(url.protocol).length > 0, file = scheme == "file"
  let rest = input.slice(colon + 1)
  const hash = rest.indexOf("#")
  if (hash >= 0) {
    url.hash = "#" + escapePart(rest.slice(hash + 1), '"<>\x60')
    rest = rest.slice(0, hash)
  }
  const query = rest.indexOf("?")
  if (query >= 0) {
    url.search = "?" + escapePart(rest.slice(query + 1), special || file ? "\"<>'" : '"<>')
    rest = rest.slice(0, query)
  }
  let prefix = url.protocol
  if (rest.startsWith("//")) {
    const slash = rest.indexOf("/", 2)
    if (!authority(url, slash < 0 ? rest.slice(2) : rest.slice(2, slash))) return null
    prefix += "//"
    if (url.username.length || url.password.length)
      prefix += url.username + (url.password.length ? ":" + url.password : "") + "@"
    prefix += url.host
    if (special) url.origin = url.protocol + "//" + url.host
    rest = slash < 0 ? (special || file ? "/" : "") : rest.slice(slash)
  } else if (special || file) return null
  else if (!rest.startsWith("/")) url.opaque = true
  url.pathname = url.opaque ? escapePart(rest, "") : rest.length ? normalizedPath(rest, file) : ""
  // A normalized path beginning with // must not become a new authority.
  if (prefix == url.protocol && url.pathname.startsWith("//")) prefix += "/."
  url.href = prefix + url.pathname + url.search + url.hash
  return url
}

function clean(input: string): bool {
  for (let i = 0; i < input.length; ++i) {
    const c = input.charCodeAt(i)
    if (c < 32 || c == 127 || c == 92) return false
  }
  return true
}

/** Parse an absolute URL or resolve a reference against an absolute base.
 * search and hash include their delimiters, even for empty query/fragment.
 * Returns null for invalid input. */
export function parseURL(input: string, base: string = ""): URL | null {
  const value = input.trim()
  if (!clean(value)) return null
  const colon = value.indexOf(":")
  if (colon > 0 && all(value.slice(0, colon).toLowerCase(), letters + digits + "+.-")) return absolute(value)
  if (!base.length || !clean(base.trim())) return null
  const parent = absolute(base.trim())
  if (parent == null) return null
  const noHash = parent.href.slice(0, parent.href.length - parent.hash.length)
  if (value.startsWith("#")) return absolute(noHash + value)
  if (parent.opaque) return null
  if (!value.length) return absolute(noHash)
  const noQuery = noHash.slice(0, noHash.length - parent.search.length)
  if (value.startsWith("?")) return absolute(noQuery + value)
  if (value.startsWith("//")) return absolute(parent.protocol + value)
  const prefix = noQuery.slice(0, noQuery.length - parent.pathname.length)
  if (value.startsWith("/")) return absolute(prefix + value)
  const directory = parent.pathname.slice(0, parent.pathname.lastIndexOf("/") + 1)
  return absolute(prefix + (directory.length ? directory : "/") + value)
}

/** Return the serialized URL or an empty string on failure. */
export function resolveURL(input: string, base: string = ""): string {
  const parsed = parseURL(input, base)
  return parsed == null ? "" : parsed.href
}
