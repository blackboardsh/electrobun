import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { cpus, release } from "node:os";
import { fileURLToPath, pathToFileURL } from "node:url";
import { resolve } from "node:path";
import { parseArgs } from "node:util";
import { compare, pairedRecord, comparePaired, openHistory, windowsMountMethod } from "./history.mjs";

export { compare };

const dir = fileURLToPath(new URL("../../", import.meta.url));
export function singleKey(suite, machine, report, flags) {
  const fields = [1,suite,machine.platform,machine.arch,machine.kernel,machine.cpu,machine.runner,report.workloadSha256 ?? null,report.textBackend,report.zig,flags];
  const mountMethod = suite === "app" ? windowsMountMethod(report) : undefined;
  if (mountMethod !== undefined) fields.push(mountMethod);
  return JSON.stringify(fields);
}

function run() {
  const {values: v} = parseArgs({options:{
    "scene-source":{type:"string"}, suite:{type:"string",default:"ui"}, history:{type:"string"}, "paired-history":{type:"string"}, runner:{type:"string"},
    help:{type:"boolean"}, input:{type:"boolean"}, editor:{type:"boolean"}, "size-breakdown":{type:"boolean"}, devkit:{type:"string"}, cpu:{type:"boolean"}, samples:{type:"string"},
    "baseline-devkit":{type:"string"}, warmups:{type:"string"}, order:{type:"string"}, seed:{type:"string"}, "metal-timing":{type:"boolean"},
    "idle-seconds":{type:"string"}, mode:{type:"string"}, zig:{type:"string"}
  }});
  if (v.help) {
    console.log(readFileSync(resolve(dir,"scripts/perf/README.md"),"utf8"));
    return;
  }
  const definitions = {
    bindings: [process.execPath, "scripts/perf/bindings/bench.mjs", ["samples","zig"]],
    scene: [process.execPath, "scripts/perf/scene/bench.mjs", ["samples","zig","scene-source"]],
    ui: [process.execPath, "scripts/perf/ui/bench.mjs", ["samples","zig"]],
    app: [process.platform === "win32" ? "python" : "python3", "scripts/perf/app/studio.py", ["devkit","samples","mode","idle-seconds","cpu","input","editor","metal-timing","size-breakdown","baseline-devkit","warmups","order","seed"]],
    ipc: [process.execPath, "scripts/perf/ipc/bench.mjs", ["devkit","samples"]]
  };
  if (!Object.hasOwn(definitions,v.suite)) throw Error("Choose ui, scene, bindings, app or ipc");
  const [exe, script, allowed] = definitions[v.suite];
  const flags = [];
  for (const k of Object.keys(v).sort()) {
    if (["suite","history","paired-history","runner"].includes(k)) continue;
    if (!allowed.includes(k)) throw Error("Unsupported flag for "+v.suite+": "+k);
    flags.push("--"+k);
    if (v[k] !== true) flags.push((k==="devkit" || k==="baseline-devkit" || k==="scene-source") ? resolve(v[k]) : v[k]);
  }
  const paired = v["baseline-devkit"] !== undefined;
  if (v.history !== undefined && paired) throw Error("Keep paired comparisons separate from single-build history");
  if (v["paired-history"] !== undefined && !paired) throw Error("--paired-history requires --baseline-devkit");
  const file = v.history ?? v["paired-history"];
  if (file !== undefined && !file.trim()) throw Error("Specify a history filename");
  if (file && !v.runner?.trim()) throw Error("Specify --runner to identify hardware, display and power profile");
  const history = file && openHistory(file, paired);
  const opts = {cwd:dir,encoding:"utf8",stdio:["ignore","pipe","inherit"],maxBuffer:64*1024*1024};
  const revision = execFileSync("git",["rev-parse","HEAD"],opts).trim();
  const report = JSON.parse(execFileSync(exe,[script,...flags],opts));
  if (!report.metrics || !Object.keys(report.metrics).length || !Object.values(report.metrics).every(Number.isFinite))
    throw Error("Missing numeric benchmark metrics");
  const date = new Date().toISOString();
  const machine = {platform: process.platform, arch: process.arch, kernel: release(), cpu: cpus()[0]?.model, runner: v.runner};
  if (paired) {
    const row = pairedRecord(report, {date, revision, ...machine});
    report.key = row.key;
    report.pairing = {kind: row.kind, id: row.id, profile: row.profile, control: row.control};
    if (history) {
      report.pairedComparison = comparePaired(row, history.records);
      history.append(row);
    }
  } else {
    const key = singleKey(v.suite, machine, report, flags);
    report.key = key;
    if (history) {
      const row = {date,revision,key,binarySha256:report.binarySha256,metrics:report.metrics};
      report.comparison = compare(row,history.records);
      history.append(row);
    }
  }
  console.log(JSON.stringify({...report,date,revision},null,2));
}
if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) run();
