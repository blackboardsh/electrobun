// AssemblyScript sidecar. Echo binary input to stdout and an optional first
// argument to stderr. Closing stdin ends this worker. No UI entry point.
@external("hop", "readStdin")
declare function readStdin(ptr: usize, capacity: i32): i32
@external("hop", "writeStdout")
declare function writeStdout(ptr: usize, length: i32): i32
@external("hop", "writeStderr")
declare function writeStderr(ptr: usize, length: i32): i32
@external("hop", "argCount")
declare function argCount(): i32
@external("hop", "readArg")
declare function readArg(index: i32, ptr: usize, capacity: i32): i32

export function run(): i32 {
  const buffer = new Uint8Array(65536)
  if (argCount() > 0) {
    const size = readArg(0, buffer.dataStart, buffer.length)
    if (size < 0 || writeStderr(buffer.dataStart, size) != size) return 2
  }
  while (true) {
    const n = readStdin(buffer.dataStart, buffer.length)
    if (!n) return 0
    if (n < 0 || writeStdout(buffer.dataStart, n) != n) return 3
  }
}
