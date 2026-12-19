// Run on a Mac with clang and Zig 0.17, and rustup targets installed as in README.md.
import { test } from 'node:test'
import { execFileSync } from 'node:child_process'
import { mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { buildIOS, buildAndroid } from './build.mjs'

const here = import.meta.dirname
const run = (file, args) => execFileSync(file, args, {stdio:'inherit'})
for (const language of ['zig','rust']) {
  const entry = resolve(here, '../../../../templates/mobile-' + language, language === 'zig' ? 'src/main.zig' : 'src/main.rs')
  const native = {language, entry}
  test(language + ' native dispatch and lifecycle', {skip:process.platform !== 'darwin'}, t => {
    const dir = mkdtempSync(join(tmpdir(), 'native tests '))
    t.after(() => rmSync(dir, {recursive:true,force:true}))
    const archive = join(dir, 'libApp.a')
    const binary = join(dir, 'dispatch')
    if (language === 'zig') run(process.env.ZIG || 'zig', ['build-lib',entry,'-O','ReleaseSmall','-femit-bin=' + archive])
    else run(process.env.RUSTC || 'rustc', ['--edition=2024','--crate-type=staticlib','-Cpanic=abort',entry,'-o',archive])
    run('clang', [join(here, 'test.c'),archive,'-o',binary])
    run(binary,[language === 'zig' ? 'Zig' : 'Rust'])
  })
  test(language + ' iOS static libraries', {skip:process.platform !== 'darwin'}, t => {
    const dir = mkdtempSync(join(tmpdir(), 'ios tests '))
    t.after(() => rmSync(dir,{recursive:true,force:true}))
    for (const simulator of [true,false]) {
      const cpu = simulator && process.arch === 'x64' ? 'x86_64' : 'arm64'
      const archive = buildIOS(native,dir,{cpu,simulator})
      run('lipo',[archive,'-verify_arch', cpu])
    }
  })
  test(language + ' Android JNI linkage', {skip: !process.env.ANDROID_HOME && !process.env.ANDROID_NDK_HOME}, t => {
    const dir = mkdtempSync(join(tmpdir(), 'android tests '))
    t.after(() => rmSync(dir,{recursive:true,force:true}))
    buildAndroid(native,dir)
  })
}
