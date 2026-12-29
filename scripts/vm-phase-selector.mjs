import { readFileSync, writeFileSync } from 'node:fs'
import assert from 'node:assert/strict'
const code=readFileSync('scripts/test-vm.ts','utf8')
const anchor='if (pair) console.log('
assert.equal(code.split(anchor).length,2)
const split = [
 'const lo = Number(process.env.EB_DIAG_FIRST);',
 'const hi = Number(process.env.EB_DIAG_LAST);',
 'if (commands.length < 23 || !commands[0].label.startsWith("Build Electrobun") || commands[16].label !== "Full install/update/uninstall lifecycle" || !(hi >= lo && lo >= 0)) throw Error("Unexpected Windows VM diagnostic plan");',
 'commands.splice(hi + 1);',
 'commands.splice(0, lo);',
 'if (!commands.length) throw Error("Empty diagnostic range");',
 'console.log("Running phases", commands.map(command => command.label));',
].join('\n')
writeFileSync('scripts/test-vm-phase.ts',code.replace(anchor,split+'\n'+anchor))
