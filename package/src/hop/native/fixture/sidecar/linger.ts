// Announce a real Bun process, then wait for the Spark parent to cancel us.
// A missing cancellation must finish cleanly and fail the parent's assertion.
const ready = Buffer.alloc(5)
ready[0] = 0x42
ready.writeUInt32LE(process.pid, 1)
process.stdout.write(ready)
setTimeout(() => process.exit(0), 30000)
