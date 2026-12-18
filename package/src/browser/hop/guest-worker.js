import { transfers } from './indexed.js'
import { launch } from './guest.js'
let invoke
self.onmessage = ({ data: { module, event, args, fields, snapshot, state, child = 0, releaseScene } }) => {
  try {
    if (releaseScene) return invoke.releaseScene(releaseScene)
    if (module) invoke = launch(module, snapshot)
    const commands = invoke(event, args, fields, state, child)
    self.postMessage({ commands, child, frame: event === 'frame' }, transfers(commands))
  } catch (e) {
    self.postMessage({ error: e.message })
  }
}
