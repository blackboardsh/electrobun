import { transfers } from './indexed.js'
import { launch } from './guest.js'
let invoke
self.onmessage = ({ data: { module, event, args, fields } }) => {
  try {
    if (module) invoke = launch(module)
    const commands = invoke(event, args, fields)
    self.postMessage({ commands }, transfers(commands))
  } catch (e) {
    self.postMessage({ error: e.message })
  }
}
