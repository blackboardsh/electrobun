import { compile } from './compiler.js'
let last
self.onmessage = async ({ data: { revision, source, sdk } }) => {
  const start = performance.now()
  try {
    if (source !== last?.source || sdk !== last.sdk) {
      last = {
        source,
        sdk,
        module: await WebAssembly.compile(await compile(source, sdk)),
      }
    }
    self.postMessage({
      revision,
      module: last.module,
      ms: performance.now() - start,
    })
  } catch (error) {
    self.postMessage({ revision, error: error.message })
  }
}
