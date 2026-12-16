import { compile } from './compiler.js'
let last
self.onmessage = async ({ data: { revision, source, sdk, previewOnly = false } }) => {
  const start = performance.now()
  try {
    const key = JSON.stringify([source, sdk, previewOnly])
    if (key !== last?.key) {
      const bytes = await compile(source, sdk)
      const digest = previewOnly ? null : await crypto.subtle.digest('SHA-256', bytes)
      last = {
        key,
        module: await WebAssembly.compile(bytes),
        hash: digest && Array.from(new Uint8Array(digest), (b) =>
          b.toString(16).padStart(2, '0'),
        ).join(''),
      }
    }
    self.postMessage({
      revision,
      module: last.module,
      hash: last.hash,
      ms: performance.now() - start,
    })
  } catch (error) {
    self.postMessage({ revision, error: error.message })
  }
}
