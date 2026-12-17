import asc from 'assemblyscript/asc'

// Only project sources and the SDK can be resolved. In particular,
// import paths never turn into fetches or access to the build machine.
export async function compile(source, sdk, projectFile = () => null, { native = false, optimize = false } = {}) {
  let binary
  const files = new Map()
  if (typeof source === 'string') source = { 'main.ts': source }
  if (typeof sdk === 'string') sdk = { 'index.ts': sdk }
  for (const [name, code] of Object.entries(source)) {
    if (typeof code !== 'string' || !/^(?:[\w-]+\/)*[\w.-]+\.ts$/.test(name) ||
        name.split('/').includes('node_modules')) throw Error('Invalid source path ' + name)
    files.set(name, code)
  }
  for (const [name, code] of Object.entries(sdk))
    files.set('node_modules/electrobun/' + name, code)
  const result = await asc.main(
    ['main.ts', '--outFile', 'app.wasm', '--maximumMemory', '256', ...(native ? ['--use','SPARK_NATIVE=1'] : []), ...(optimize ? ['--optimize'] : [])],
    {
      // Node's AssemblyScript resolver uses native separators on Windows.
      readFile(path) {
        const name = path.replaceAll('\\', '/').replace(/^\//, '')
        return files.get(name) ?? projectFile(name)
      },
      listFiles: () => [],
      writeFile(path, bytes) {
        if (path === 'app.wasm') binary = bytes
      },
    },
  )
  if (result.error || !binary)
    throw new Error(result.stderr.toString() || 'Compilation failed')
  return binary
}
