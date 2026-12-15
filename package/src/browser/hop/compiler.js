import asc from 'assemblyscript/asc'

// Only the project entry point and the SDK can be resolved. In particular,
// import paths never turn into fetches or access to the build machine.
export async function compile(source, sdk) {
  let binary
  const files = new Map([
    ['main.ts', source],
    ['node_modules/electrobun/index.ts', sdk],
  ])
  const result = await asc.main(
    ['main.ts', '--outFile', 'app.wasm', '--maximumMemory', '256'],
    {
      readFile: (path) => files.get(path) ?? null,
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
