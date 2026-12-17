import { transfers } from './indexed.js'
import { launch } from './guest.js'
let invoke
self.onmessage = ({ data: { module, event, args, fields, snapshot, state } }) => {
  try {
    if (module) invoke = launch(module, snapshot)
    const commands = invoke(event, args, fields, state)
    self.postMessage({ commands }, transfers(commands))
  } catch (e) {
    self.postMessage({ error: e.message })
  }
}
