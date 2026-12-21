// Run with node --test url.test.mjs and asc on PATH (or set ASC).
import assert from "node:assert/strict"
import { execFileSync } from "node:child_process"
import { copyFileSync, mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { pathToFileURL } from "node:url"
import { after, test } from "node:test"

const work = mkdtempSync(join(tmpdir(), "spark-url-"))
after(() => rmSync(work, { recursive: true, force: true }))
copyFileSync(new URL("./url.ts", import.meta.url), join(work, "url.ts"))
writeFileSync(join(work, "package.json"), '{"type":"module"}')
writeFileSync(join(work, "suite.ts"), `
import { parseURL, resolveURL } from "./url"
export { encodeURLComponent } from "./url"
export function resolve(input: string, base: string): string { return resolveURL(input, base) }
export function parts(input: string): string {
  const u = parseURL(input)
  if (u == null) return ""
  return [u.protocol, u.username, u.password, u.hostname, u.port, u.host, u.pathname, u.search, u.hash, u.origin, u.toString()].join("|")
}
`)
execFileSync(process.env.ASC || "asc", ["suite.ts", "-o", "suite.wasm", "--bindings", "esm"], { cwd: work })
const { parts, resolve, encodeURLComponent } = await import(pathToFileURL(join(work, "suite.js")).href)

test("encodes consecutive reserved characters and Unicode as UTF-8", () => {
  for (const text of ["bunny & world?", "日本語 検索", "🐇!/#", "a'b()~_-.*"]) {
    assert.equal(encodeURLComponent(text), encodeURIComponent(text))
  }
})

test("serializes URL fields independently", () => {
  const input = "https://Me:p%20w@EXAMPLE.org:8080/one/../two?a=1#fragment"
  const u = new URL(input)
  assert.equal(parts(input), [u.protocol, u.username, u.password, u.hostname, u.port, u.host,
    u.pathname, u.search, u.hash, u.origin, u.href].join("|"))
})

test("normalizes destinations and UTF-8 components", () => {
  for (const value of [
    "HTTPS://ExAmple.org:443", "http://[::1]:80/?#",
    "http://[2001:0DB8:0:0:0:000F:0:1]:8123/path", "http://[::ffff:192.0.2.128]",
    "file:///Users/test/readme.html", "file://localhost/C:/../test", "about:blank",
    "https://a:b:c@host/?a='b'", "https://host/a b/日本語/🐇?a=a b#c d",
    "https://host/a/%2e%2e/b", "https://example.com:00080/foo//bar/./", "wss://host:443/path",
  ]) assert.equal(resolve(value, ""), new URL(value).href, value)
})

test("resolves relative references", () => {
  const base = "https://user:pass@host:8443/a/b/c?q=1#here"
  for (const ref of ["", ".", "..", "./", "../../d", "../../../x", "?q=2", "#", "?#z", "#end",
    "/absolute/path", "//example.org", "./a:b", "https://other:443", "./index.css"]) {
    assert.equal(resolve(ref, base), new URL(ref, base).href, ref)
  }
  assert.equal(resolve("x", "about:blank"), "")
})

test("rejects malformed authorities and ambiguous network paths", () => {
  for (const value of ["http:", "http:/oops", "https:///example.com", "https://?a", "https://a b",
    "file:relative", "https://x\\y", "https://a\nb", "http://[::1", "http://[::bad::1]",
    "http://[:::]", "https://[1:2:3:4:5:6:7:8:9]", "https://[::1]x", "https://host:-1",
    "https://host:65536", "http://256.1.1.1", "http://0x7f000001", "http://127.1",
    "https://host:12x", "https://[::ffff:999.1.1.1]", "file://name@host/path",
  ]) assert.equal(resolve(value, ""), "", value)
})
