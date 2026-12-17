// Desktop-only guest imports. Resolve shell requests against the same
// in-memory app file map as the file API. No URLs or host paths.
export function systemImports(
  string,
  send,
  snapshot,
  readText,
  record,
  metrics,
) {
  let paths = []
  return {
    sync(state) {
      if (state.pickedPaths) paths = state.pickedPaths
    },
    methods: {
      shellPath(op, p) {
        const path = string(p)
        if (op !== 1 && op !== 2) return 0
        if (
          !path ||
          !snapshot.files ||
          !(
            snapshot.files.has(path) ||
            [...snapshot.files.keys()].some((name) =>
              name.startsWith(path + '/'),
            )
          )
        )
          return 0
        send('shellPath', path, op)
        return 1
      },
      pickPaths(handler, types, folder, flags) {
        send('pickPaths', string(handler), [
          string(types),
          string(folder),
          flags,
        ])
      },
      pickedPath(index, ptr, capacity) {
        return index >= 0 && index < paths.length
          ? readText(paths[index], ptr, capacity)
          : 0
      },
      appDataPath: () => 0,
      systemPath: () => 0,
      trayCommand(op, p) {
        if (op >= 1 && op <= 4)
          send('trayCommand', op === 3 ? string(p) : '', op)
      },
      trayBounds: (ptr) => record(ptr, metrics()?.tray),
      showNotification(title, body, subtitle) {
        const sub = string(subtitle)
        send('notify', string(title), (sub ? sub + '\n' : '') + string(body))
      },
    },
  }
}
