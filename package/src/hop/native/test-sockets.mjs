// Run node test-sockets.mjs after selecting the pinned Zig with ZIG.
import { createServer } from 'node:http'
import { once } from 'node:events'
import { createHash } from 'node:crypto'
import { execFileSync, spawn } from 'node:child_process'
import { mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import assert from 'node:assert/strict'
const server = createServer()
let finished = false
server.on('upgrade', (req, socket) => {
  if (req.url === '/test?q=1&reject=1') {
    socket.end(
      'HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: invalid\r\n\r\n',
    )
    return
  }
  assert.equal(req.url, '/test?q=1')
  const accept = createHash('sha1')
    .update(
      req.headers['sec-websocket-key'] + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11',
    )
    .digest('base64')
  socket.write(
    'HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: ' +
      accept +
      '\r\n\r\n',
  )
  let buf = Buffer.alloc(0)
  let step = 0
  let firstReceipt
  socket.on('data', (chunk) => {
    buf = Buffer.concat([buf, chunk])
    while (buf.length >= 6) {
      assert.ok(buf[1] & 128)
      const n = buf[1] & 127
      if (buf.length < 6 + n) return
      const op = buf[0]
      const payload = buf.subarray(6, 6 + n).map((v, i) => v ^ buf[2 + (i % 4)])
      buf = buf.subarray(6 + n)
      assert.equal(op, [129, 129, 129, 129, 138, 130, 136][step++])
      if (op === 129) {
        assert.equal(payload.toString(), ['one', 'two', 'three', 'spark'][step - 1])
        if (step === 1) firstReceipt = performance.now()
        if (step < 4) continue
        // Report latency without a timing assertion on shared CI hosts.
        console.log('Spark four-message burst first-to-last receipt (ms):', performance.now() - firstReceipt)
        const text = Buffer.from('東京')
        socket.write(
          Buffer.from([
            1,
            2,
            ...text.subarray(0, 2),
            137,
            1,
            42,
            128,
            4,
            ...text.subarray(2),
          ]),
        )
      } else if (op === 138) {
        assert.deepEqual([...payload], [42])
      } else if (op === 130) {
        assert.deepEqual([...payload], [0, 255])
        const burst = Buffer.concat(
          Array.from({ length: 20 }, () =>
            Buffer.from([129, 5, ...Buffer.from('burst')]),
          ),
        )
        socket.write(Buffer.concat([burst, Buffer.from([130, 2, 0, 255])]))
      } else {
        assert.deepEqual([...payload], [3, 232])
        finished = true
        socket.end(Buffer.from([136, 2, 3, 232]))
      }
    }
  })
})
// A cold Windows Zig cache can take longer than the entire runtime budget.
// Compile before exposing the server, then time the actual client separately.
const dir = mkdtempSync(join(tmpdir(), 'spark-sockets-'))
const binary = join(dir, process.platform === 'win32' ? 'client.exe' : 'client')
try {
  console.log('Compiling Spark socket tests')
  execFileSync(process.env.ZIG || 'zig', [
    'test', 'sockets.zig', '-lc', '--test-no-exec', '-femit-bin=' + binary,
  ], { cwd: import.meta.dirname, timeout: 300000, stdio: 'inherit' })
  console.log('Running Spark socket tests')
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  const client = spawn(binary, [], {
    cwd: import.meta.dirname,
    timeout: 120000,
    stdio: 'inherit',
    env: {
      ...process.env,
      SPARK_SOCKET_TEST_URL:
        'ws://127.0.0.1:' + server.address().port + '/test?q=1',
    },
  })
  const [code, signal] = await once(client, 'exit')
  assert.equal(code, 0, 'Spark socket tests exited with ' + (signal ?? code))
  assert.ok(finished)
} finally {
  if (server.listening) server.close()
  rmSync(dir, { recursive: true, force: true, maxRetries: 10 })
}
