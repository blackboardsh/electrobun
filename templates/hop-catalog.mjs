// The desktop template catalog also contains examples with local web assets
// and Vite projects. Only stage projects supported by Dash's guest sandbox.
import { copyFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'

export const portableTemplates = [
  ['hello-world', 'Hello Spark'],
  ['ui-kitchen-sink', 'Component Studio'],
  ['mobile', 'Mobile Counter'],
  ['mobile-notes', 'Pocket Notes'],
  ['mobile-kitchen-sink', 'Spark Lab'],
  ['clouds', 'Clouds'],
  ['bun-ui', 'Task Tracker'],
  ['zig-ui', 'Todos'],
  ['multitab-browser', 'Tab Browser'],
  ['tray-app', 'Tray App'],
  ['ui-launcher', 'Quick Launch'],
  ['remote-web-app', 'Hosted web app'],
  ['ui-wgpu', 'GPU UI and webview'],
  ['wgpu', 'Triangle'],
  ['wgpu-threejs', 'Physics Playground'],
  ['wgpu-babylon', 'Sky Hop'],
  ['bunny', 'Bunny'],
  ['go-maze-wgpu', 'Maze Solver'],
  ['rust-flock-wgpu', 'Flocking'],
  ['odin-particles-wgpu', 'Particles'],
  ['odin-tree-wgpu', 'Tree Studio'],
  ['odin-fluid-wgpu', 'Neon Fluid Lab'],
  ['odin-alchemy-wgpu', 'Alchemy'],
  ['odin-jelly-bunny-wgpu', 'Jelly Bunny'],
  ['zig-wgpu', 'Mandelbrot'],
  ['wgpu-mlp', 'Neural Classifier'],
  ['drift-belt', 'Drift Belt', { icon: true }],
  ['rally-club', 'Rally Club', { icon: true }],
  ['prism-break', 'Prism Break', { icon: true }],
  ['moonfall', 'Moonfall', { icon: true }],
  ['cursor-bunny', 'Cursor Bunny', { icon: true }],
  ['light-garden', 'Light Garden', { icon: true }],
].map(([slug, label, options]) => ({ id: 'spark-' + slug, label, ...options }))

export function stageHopCatalog(out) {
  const target = join(out, 'templates')
  mkdirSync(target, { recursive: true })
  for (const { id, icon } of portableTemplates) {
    const read = name => readFileSync(join(import.meta.dirname, id, name), 'utf8')
    // Hello Spark is already available under starter/ in every browser devkit.
    if (id === 'spark-hello-world') continue
    const files = Object.fromEntries(['main.ts','view.html','style.css'].map(name => [name, read(name)]))
    for (const name of ['artwork.ts','shaders.ts']) if (existsSync(join(import.meta.dirname, id, name))) files[name] = read(name)
    writeFileSync(join(target, id + '.json'), JSON.stringify(files))
    // Keep binary icons separate from the editable source manifest.
    if (icon) copyFileSync(join(import.meta.dirname, id, 'icon.png'), join(target, id + '.png'))
  }
  writeFileSync(join(target, 'index.json'), JSON.stringify(portableTemplates))
}
