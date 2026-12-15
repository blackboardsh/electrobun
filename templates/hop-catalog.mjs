// The desktop template catalog also contains examples with local web assets
// and Vite projects. Only stage projects supported by Dash's guest sandbox.
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'

export const portableTemplates = [
  ['hello-world', 'Hello Hop'],
  ['bun-ui', 'Task tracker'],
  ['zig-ui', 'Todos'],
  ['multitab-browser', 'Tab browser'],
  ['tray-app', 'Tray menu'],
  ['remote-web-app', 'Hosted web app'],
  ['ui-wgpu', 'GPU UI and webview'],
  ['wgpu', 'Triangle'],
  ['wgpu-threejs', 'Physics playground'],
  ['wgpu-babylon', 'Platformer'],
  ['bunny', 'Bunny'],
  ['go-maze-wgpu', 'Maze solver'],
  ['rust-flock-wgpu', 'Flocking'],
  ['odin-particles-wgpu', 'Particles'],
  ['odin-tree-wgpu', 'Tree studio'],
  ['odin-fluid-wgpu', 'Neon fluid'],
  ['odin-alchemy-wgpu', 'Alchemy'],
  ['odin-jelly-bunny-wgpu', 'Jelly bunny'],
  ['zig-wgpu', 'Mandelbrot'],
  ['wgpu-mlp', 'Neural classifier'],
].map(([slug, label]) => ({ id: 'hop-' + slug, label }))

export function stageHopCatalog(out) {
  const target = join(out, 'templates')
  mkdirSync(target, { recursive: true })
  for (const { id } of portableTemplates) {
    const read = name => readFileSync(join(import.meta.dirname, id, name), 'utf8')
    // Hello Hop is already available under starter/ in every browser devkit.
    if (id === 'hop-hello-world') continue
    const files = Object.fromEntries(['main.ts','view.html','style.css'].map(name => [name, read(name)]))
    writeFileSync(join(target, id + '.json'), JSON.stringify(files))
  }
  writeFileSync(join(target, 'index.json'), JSON.stringify(portableTemplates))
}
