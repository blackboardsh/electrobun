import { execFileSync } from "node:child_process";
import { readFileSync, appendFileSync } from "node:fs";
import { cpus, release } from "node:os";
import { fileURLToPath, pathToFileURL } from "node:url";
import { resolve } from "node:path";
import { parseArgs } from "node:util";

const dir = fileURLToPath(new URL("../../", import.meta.url));
const median = values => {
  const sorted = values.toSorted((a,b) => a-b);
  return (sorted[Math.floor(sorted.length / 2)] + sorted[Math.floor((sorted.length-1) / 2)]) / 2;
};

// Compare independent invocations on a single runner, never adjacent frames.
export function compare(report, history) {
  const prior = history.filter(x => x.key === report.key).slice(-12);
  const alerts = [];
  for (const [name, value] of Object.entries(report.metrics)) {
    const values = prior.map(x => x.metrics[name]).filter(Number.isFinite);
    if (values.length < 5) continue;
    const baseline = median(values);
    const mad = median(values.map(x => Math.abs(x - baseline)));
    const threshold = Math.max(0.1 * Math.abs(baseline), 4 * 1.4826 * mad);
    const worse = /per_second$|_fps$/.test(name) ? baseline-value : value-baseline;
    if (worse > threshold) alerts.push({ name, baseline, value, threshold });
  }
  return { priorRuns: prior.length, alerts };
}

function run() {
  const {values: v} = parseArgs({options:{
    suite:{type:"string",default:"ui"}, history:{type:"string"}, runner:{type:"string"},
    help:{type:"boolean"}, input:{type:"boolean"}, editor:{type:"boolean"}, "size-breakdown":{type:"boolean"}, devkit:{type:"string"}, cpu:{type:"boolean"}, samples:{type:"string"},
    "baseline-devkit":{type:"string"}, warmups:{type:"string"}, order:{type:"string"}, seed:{type:"string"}, "metal-timing":{type:"boolean"},
    "idle-seconds":{type:"string"}, mode:{type:"string"}, zig:{type:"string"}
  }});
  if (v.help) {
    console.log(readFileSync(resolve(dir,"scripts/perf/README.md"),"utf8"));
    return;
  }
  const definitions = {
    ui: [process.execPath, "scripts/perf/ui/bench.mjs", ["samples","zig"]],
    app: ["python3", "scripts/perf/app/studio.py", ["devkit","samples","mode","idle-seconds","cpu","input","editor","metal-timing","size-breakdown","baseline-devkit","warmups","order","seed"]],
    ipc: [process.execPath, "scripts/perf/ipc/bench.mjs", ["devkit","samples"]]
  };
  if (!Object.hasOwn(definitions,v.suite)) throw Error("Choose ui, app or ipc");
  const [exe, script, allowed] = definitions[v.suite];
  const flags = [];
  for (const k of Object.keys(v).sort()) {
    if (["suite","history","runner"].includes(k)) continue;
    if (!allowed.includes(k)) throw Error("Unsupported flag for "+v.suite+": "+k);
    flags.push("--"+k);
    if (v[k] !== true) flags.push((k==="devkit" || k==="baseline-devkit") ? resolve(v[k]) : v[k]);
  }
  if (v.history && v["baseline-devkit"]) throw Error("Keep paired comparisons separate from single-build history");
  if (v.history && !v.runner) throw Error("Specify --runner to identify hardware, display and power profile");
  const opts = {cwd:dir,encoding:"utf8",stdio:["ignore","pipe","inherit"],maxBuffer:64*1024*1024};
  const revision = execFileSync("git",["rev-parse","HEAD"],opts).trim();
  const report = JSON.parse(execFileSync(exe,[script,...flags],opts));
  if (!report.metrics || !Object.keys(report.metrics).length || !Object.values(report.metrics).every(Number.isFinite))
    throw Error("Missing numeric benchmark metrics");
  const key = JSON.stringify([1,v.suite,process.platform,process.arch,release(),cpus()[0]?.model,v.runner,report.workloadSha256 ?? null,report.textBackend,report.zig,flags]);
  const row = {date:new Date().toISOString(),revision,key,binarySha256:report.binarySha256,metrics:report.metrics};
  if (v.history) {
    let records = [];
    try { records = readFileSync(v.history,"utf8").split(/\r?\n/).filter(Boolean).map(s=>JSON.parse(s)); }
    catch(e) { if (e.code!=="ENOENT") throw e; }
    report.comparison = compare(row,records);
    appendFileSync(v.history, JSON.stringify(row)+"\n");
  }
  console.log(JSON.stringify({...report,...row},null,2));
}
if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) run();
