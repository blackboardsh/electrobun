// The WebSocket constructor cannot opt out of ambient browser credentials.
// Until an isolated transport is available, reject connections synchronously.
export const socketImports = {
  socketConnect: () => 0,
  socketRead: () => 0,
  socketWrite: () => 0,
  socketClose: () => {},
}
