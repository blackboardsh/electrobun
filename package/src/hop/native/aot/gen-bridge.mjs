// The compiler pins wasm2c's version. Parse only its fixed C declarations,
// never splice unvalidated Wasm names into C source. Refuse unfamiliar ABIs.
import { readFileSync, writeFileSync } from 'node:fs'
import { parseArgs } from 'node:util'

const {
  values: { component },
} = parseArgs({ options: { component: { type: 'boolean' } } })
const header = readFileSync('app.h', 'utf8').replaceAll('\r\n', '\n')
const imports = [],
  exports = []
const codes = { void: 'v', u32: 'i', u64: 'j', f32: 'f', f64: 'd' }
const constructor = header.match(
  /^void wasm2c_spark_instantiate\(w2c_spark\*((?:, struct w2c_(?:env|hop)\*)*)\);$/m,
)
if (!constructor) throw Error('Spark guest must import functions only from env and hop')
const modules = [...constructor[1].matchAll(/struct w2c_(env|hop)\*/g)].map((m) => m[1])
let memory = false
for (const [, kind, label, decl] of header.matchAll(/^\/\* (import|export): (.*) \*\/\n([^\n]+)/gm)) {
  const imp = kind === 'import'
  const parts = label.match(imp ? /^'(env|hop)' '([a-zA-Z0-9_]+)'$/ : /^'([a-zA-Z0-9_.$-]+)'$/)
  if (!parts) throw Error('Unsupported Spark ' + kind + ' name')
  const module = imp ? parts[1] : ''
  const name = parts.at(-1)
  if (!imp && name === 'memory' && decl === 'wasm_rt_memory_t* w2c_spark_memory(w2c_spark* instance);') {
    memory = true
    continue
  }
  // Runtime globals are not callable, in particular AssemblyScript's __rtti_base.
  if (!imp && /^(?:u32|u64|f32|f64)\* w2c_spark_\w+\(w2c_spark\* instance\);$/.test(decl)) continue
  const match = decl.match(
    /^(void|u32|u64|f32|f64) (w2c_\w+)\((w2c_spark|struct w2c_env|struct w2c_hop)\*((?:, (?:u32|u64|f32|f64))*)\);$/,
  )
  if (!match) throw Error('Unsupported Spark ABI for ' + name)
  const [, ret, fn, self, rest] = match
  const args = rest.split(', ').slice(1)
  if (args.length > 16 || self !== (imp ? 'struct w2c_' + module : 'w2c_spark'))
    throw Error('Unsupported Spark function ' + name)
  const sig = [ret, ...args].map((t) => codes[t]).join('')
  if (module === 'env' && (name !== 'abort' || sig !== 'viiii'))
    throw Error('Expected AssemblyScript env.abort')
  if (component && module === 'hop') throw Error('Spark components cannot import desktop APIs')
  const list = imp ? imports : exports
  if (list.some((x) => x.module === module && x.name === name)) throw Error('Duplicate Spark binding')
  list.push({ module, name, ret, fn, self, args, sig })
}
if (!memory || !exports.length || header.split('/* import: ').length !== imports.length + 1)
  throw Error('Invalid Spark imports or missing exported memory/functions')
const descriptors = (list) =>
  list.map(({ module, name, sig }) => `{"${module}", "${name}", "${sig}"}`).join(',\n')
const wrappers = imports
  .map(({ ret, fn, self, args, module }, index) => {
    const params = args.map((type, i) => `, ${type} p${i}`).join('')
    const values = args.length ? args.map((type, i) => `pack_${type}(p${i})`).join(', ') : '0'
    const call = `m->guest->invoke(m->guest->context, ${index}, mem->data, mem->size, args)`
    return `${ret} ${fn}(${self} *m${params}) {
    const uint64_t args[] = {${values}};
    wasm_rt_memory_t *mem = w2c_spark_memory(&m->guest->module);
    ${ret === 'void' ? call : 'return unpack_' + ret + '(' + call + ')'};
    ${module === 'env' ? 'm->guest->aborted = 1; wasm_rt_trap(WASM_RT_TRAP_UNREACHABLE);' : ''}
}`
  })
  .join('\n')
const invocation = exports
  .map(({ ret, fn, args }, index) => {
    const params = args.map((type, i) => `, unpack_${type}(args[${i}])`).join('')
    const call = `${fn}(&g->module${params})`
    return `case ${index}: ${ret === 'void' ? call : '*result = pack_' + ret + '(' + call + ')'}; return;`
  })
  .join('\n')
writeFileSync(
  'bridge.inc',
  `
static const struct entry imports[] = { ${descriptors(imports) || '{0}'} };
static const struct entry exports[] = { ${descriptors(exports)} };
enum { import_count = ${imports.length}, export_count = ${exports.length} };
${wrappers}
static void instantiate(struct guest *g) {
    wasm2c_spark_instantiate(&g->module${modules.map((m) => ', &g->' + m).join('')});
}
static void dispatch(struct guest *g, uint32_t index, const uint64_t *args, uint64_t *result) {
    switch(index) {
        ${invocation}
        default: wasm_rt_trap(WASM_RT_TRAP_UNREACHABLE);
    }
}
`,
)
