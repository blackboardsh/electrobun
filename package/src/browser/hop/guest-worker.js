import { launch } from './guest.js'
let invoke
self.onmessage = ({ data: { module, event, args } }) => {
  try {
    if (module) invoke = launch(module)
    const commands = invoke(event, args)
    self.postMessage({ commands }, commands.filter(c => c.kind === 'frame').map(c => c.value.buffer))
  } catch (e) {
    self.postMessage({ error: e.message })
  }
}
