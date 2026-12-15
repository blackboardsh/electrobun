import { launch } from './guest.js'
let invoke
self.onmessage = ({ data: { module, event } }) => {
  try {
    if (module) invoke = launch(module)
    self.postMessage({ commands: invoke(event) })
  } catch (e) {
    self.postMessage({ error: e.message })
  }
}
