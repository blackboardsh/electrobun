// Inlined alongside the browser runtime so both mobile hosts can stay offline.
async function bootMobile({ wasm, files, assets }) {
  const bytes = value => Uint8Array.from(atob(value), c => c.charCodeAt(0))
  function fault(error) {
    console.error(error)
    document.body.textContent = 'Spark failed to start. ' + error.message
  }
  try {
    const runtime = await loadRuntime(key => new Response(assets[key] ? bytes(assets[key]) : ''))
    runtime.workerType = 'classic'
    const run = prepare(runtime, await WebAssembly.compile(bytes(wasm)), files, fault)
    await run.ready
    document.body.append(run.root)
    run.attach()
    requestAnimationFrame(() => {
      window.__electrobunMobileReady = true
      console.info('Spark ready')
    })
  } catch (error) {
    fault(error)
  }
}
