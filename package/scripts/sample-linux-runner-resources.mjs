#!/usr/bin/env node
// Best-effort CI diagnostics. Never collect process arguments or environments.
import { appendFileSync, mkdirSync, readFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { availableParallelism, cpus, loadavg, totalmem } from "node:os";
import { dirname, join, relative, resolve } from "node:path";

const read = (path) => {
	try { return readFileSync(path, "utf8").trim(); } catch { return null; }
};
const command = (executable, args) => {
	try {
		return execFileSync(executable, args, {
			encoding: "utf8", timeout: 5000, maxBuffer: 1024 * 1024,
			stdio: ["ignore", "pipe", "ignore"],
		}).trim();
	} catch { return null; }
};

function cgroupDirectories() {
	const membership = read("/proc/self/cgroup")?.match(/^0::(.*)$/m)?.[1];
	const mount = read("/proc/self/mountinfo")?.split("\n")
		.find((line) => line.includes(" - cgroup2 "))?.split(" - ")[0].split(" ");
	if (!membership || !mount) return [];
	const unescape = (value) => value.replace(/\\([0-7]{3})/g, (_, octal) => String.fromCharCode(parseInt(octal, 8)));
	const root = unescape(mount[3]);
	const mountpoint = unescape(mount[4]);
	const suffix = relative(root, membership);
	let current = suffix.startsWith("..") ? mountpoint : resolve(mountpoint, suffix);
	const directories = [];
	while (current === mountpoint || current.startsWith(`${mountpoint}/`)) {
		directories.push(current);
		if (current === mountpoint) break;
		current = dirname(current);
	}
	return directories;
}

function start() {
	if (process.platform !== "linux") return;
	const temporary = process.env.ELECTROBUN_DIAGNOSTICS_TEMP || process.env.RUNNER_TEMP;
	if (!temporary) return;
	const directory = join(temporary, "electrobun-linux-runner-resources");
	mkdirSync(directory, { recursive: true });
	const output = join(directory, "resources.jsonl");
	const emit = (record) => appendFileSync(output, `${JSON.stringify({ time: new Date().toISOString(), ...record })}\n`);
	const directories = cgroupDirectories();
	const capacity = {
		arch: process.arch,
		logicalCpus: cpus().length,
		availableParallelism: availableParallelism(),
		hostMemoryBytes: totalmem(),
		constrainedMemoryBytes: process.constrainedMemory(),
	};
	emit({ kind: "capacity", ...capacity, lscpu: command("lscpu", []), cgroupDirectories: directories });
	console.log("Linux runner resource diagnostics:", JSON.stringify({ ...capacity, output }));
	let previousCpu;
	let previousTime;
	const memoryKeys = new Set(["MemTotal", "MemFree", "MemAvailable", "SwapTotal", "SwapFree", "Dirty", "Writeback", "Slab", "AnonPages"]);
	const cgroupFiles = ["cpu.max", "cpu.stat", "cpuset.cpus.effective", "memory.max", "memory.high", "memory.current", "memory.events", "memory.pressure"];
	const sample = () => {
		try {
			const now = Date.now();
			const cpu = read("/proc/stat")?.match(/^cpu\s+(.+)$/m)?.[1].trim().split(/\s+/).map(Number).slice(0, 8);
			let cpuPercent = null;
			if (cpu && previousCpu) {
				const delta = cpu.map((value, index) => value - previousCpu[index]);
				const total = delta.reduce((sum, value) => sum + value, 0);
				if (total > 0) cpuPercent = {
					busy: 100 * (total - delta[3] - delta[4] - delta[7]) / total,
					iowait: 100 * delta[4] / total,
					steal: 100 * delta[7] / total,
				};
			}
			const memoryBytes = Object.fromEntries((read("/proc/meminfo") || "").split("\n")
				.map((line) => line.match(/^(\w+):\s+(\d+) kB$/))
				.filter((match) => match && memoryKeys.has(match[1]))
				.map((match) => [match[1], Number(match[2]) * 1024]));
			emit({
				kind: "sample", intervalSeconds: previousTime ? (now - previousTime) / 1000 : null,
				cpuTicks: cpu, cpuPercent, loadAverage: loadavg(), memoryBytes,
				pressure: Object.fromEntries(["cpu", "memory", "io"].map((kind) => [kind, read(`/proc/pressure/${kind}`)])),
				cgroups: directories.map((path) => ({ path, ...Object.fromEntries(cgroupFiles.map((name) => [name, read(join(path, name))])) })),
				// ps comm contains the executable name, without argv or environment.
				topProcesses: command("ps", ["-eo", "pid,ppid,comm,pcpu,pmem,rss", "--sort=-pcpu"])?.split("\n").slice(0, 21).join("\n") ?? null,
			});
			previousCpu = cpu;
			previousTime = now;
		} catch {
			// Missing metrics or unwritable diagnostics must never affect tests.
		}
	};
	sample();
	const timer = setInterval(sample, 60_000);
	const stop = () => { clearInterval(timer); process.exit(0); };
	process.on("SIGTERM", stop);
	process.on("SIGINT", stop);
}

try { start(); } catch {
	console.warn("Linux runner resource diagnostics unavailable; continuing tests.");
}
