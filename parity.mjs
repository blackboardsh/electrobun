import assert from "node:assert/strict"
import { createRequire } from "node:module"
import { readFileSync, mkdirSync, writeFileSync } from "node:fs"
import { resolve, join } from "node:path"
import { runNativeSdkArchitecture, runNativeSdkCommand } from "./package/scripts/test-native-sdk-architecture.mjs"
import { selectHutchBinary } from "./package/scripts/hutch-launcher.mjs"
const [stage] = process.argv.slice(2)
const work = resolve("parity-results")
const kit = resolve("package/dist")
const env = { ...process.env, HUTCH_ELECTROBUN_DEVKIT_ROOT:kit, HUTCH_ELECTROBUN_TARGET_ARCH:process.arch, HUTCH_RUNTIME:"bun" }
delete env.AUTO_RUN
delete env.AUTO_RUN_CATEGORY
delete env.AUTO_RUN_TEST_NAME
delete env.AUTO_RUN_WGPU
assert.equal(env.GITHUB_ACTIONS, "true")
assert.equal(env.ELECTROBUN_CI_EXCLUDE_COTTONTAIL, "1")
const {PNG}=createRequire(import.meta.url)(resolve("decoder/node_modules/pngjs"))
mkdirSync(work,{recursive:true})
const samples=[]
function check(sdk, provider, output, expected=1) {
  const rows = [...output.matchAll(/EB_PNG\s+(\w+)\s+([a-fA-F0-9]+)/g)].filter(m=>m[1]===sdk)
  assert.equal(rows.length,expected,sdk+" / "+provider+" expected "+expected+" output markers")
  for (const [,name,hex] of rows) {
    assert.equal(hex.length%2,0)
    const image = PNG.sync.read(Buffer.from(hex,'hex'),{checkCRC:true})
    assert.equal(image.width,2)
    assert.equal(image.height,1)
    const pixels=[...image.data]
    assert.deepEqual(pixels,[255,0,0,255,0,0,255,255],sdk+" / "+provider)
    const record={sdk,provider,bytes:hex.length/2,pixels}
    samples.push(record)
    console.log("Verified PNG",record)
  }
}
async function run(name,program,args,cwd,extra={}) {
  const result=await runNativeSdkCommand(program,args,{cwd:resolve(cwd),env:{...env,...extra},log:join(work,name+".log"),timeoutMs:12*60*1000})
  assert.equal(result.exitCode,0)
  assert.equal(result.signal,null)
  return result.output
}
if (stage==="ts") {
  const output=await run("bun",selectHutchBinary(env),["scripts/kitchen-matrix.ts","--with","bun:native","--timeout","120"],"kitchen",
    {AUTO_RUN_TEST_NAME:"clipboardWriteText and clipboardReadText", ELECTROBUN_KITCHEN_COVERAGE:"full"})
  // The webview can mirror the host log asynchronously. Verify that any
  // mirrored bytes agree, without mistaking the echo for a second read.
  const lines=output.split(/\r?\n/)
  const primary=lines.filter(line=>!line.includes("[webview:")).join("\n")
  const copies=lines.filter(line=>line.includes("[webview:")).join("\n")
  check("ts","bun/native",primary)
  assert.match(primary,/EB_BOUNDS ts /)
  const value = primary.match(/EB_PNG ts ([a-fA-F0-9]+)/)[1]
  for(const hit of copies.matchAll(/EB_PNG ts ([a-fA-F0-9]+)/g)) assert.equal(hit[1],value)
} else if (stage==="native") {
  const receipt=await runNativeSdkArchitecture({devkit:kit,diagnosticsRoot:work})
  assert.equal(receipt.status,"passed")
  assert.equal(receipt.results.length,24)
  for (const test of receipt.results) {
    if(!test.name.startsWith("clipboardWriteText")) continue
    const output = readFileSync(test.log,"utf8")
    check(test.sdk,test.renderer,output)
  }
  assert.equal(samples.length,8)
} else if(stage==="spark") {
  const output=await run("spark",process.execPath,["scripts/test-spark-clipboard-parity.mjs","package/dist","--release-fast"],".")
  check("spark","small+fast",output,2)
} else throw Error("unknown probe")
writeFileSync(join(work,stage+".json"),JSON.stringify({stage,host:process.platform,arch:process.arch,samples},null,2))
