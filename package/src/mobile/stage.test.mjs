import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync, writeFileSync, renameSync } from 'node:fs'
import { join, resolve } from 'node:path'
import { tmpdir } from 'node:os'
import test from 'node:test'

test('a moved SDK builds identical offline assets for both native packagers', t => {
  const dir = mkdtempSync(join(tmpdir(), 'spark SDK '))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  const kit = join(dir, 'moved SDK')
  const app = resolve(import.meta.dirname, '../../../templates/spark-mobile')
  execFileSync(process.execPath, [join(import.meta.dirname, 'stage.mjs'), join(dir, 'original')])
  renameSync(join(dir, 'original'), kit)
  for (const target of ['android', 'ios']) {
    // Capture the exact files passed to each host without needing Xcode or Android.
    writeFileSync(join(kit, target + '.mjs'), `
      import { cpSync } from 'node:fs'
      export function build({ assets, out }) { cpSync(assets, out, { recursive: true }) }
    `)
    execFileSync(process.execPath, [join(kit, 'build.mjs'), target, join(app, 'main.ts'),
      join(app, 'view.html'), join(dir, target), 'Spark Mobile', 'dev.electrobun.test', '1.0.0'],
      { cwd: dir, env: { ...process.env, SPARK_BROWSER_OUT: join(dir, 'missing') } })
  }
  for (const name of ['index.html', 'LICENSE-Roboto.txt']) {
    const original = readFileSync(join(dir, 'android', name))
    assert.ok(original.length)
    assert.ok(original.equals(readFileSync(join(dir, 'ios', name))))
  }
  const html = readFileSync(join(dir, 'ios/index.html'), 'utf8')
  assert.match(html, /Hello, Spark!/)
  assert.doesNotMatch(html, /import asc from|assemblyscript\/asc/)
})
