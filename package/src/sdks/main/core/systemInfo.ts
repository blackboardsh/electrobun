import * as os from "node:os";
import { posix, win32 } from "node:path";

export interface GPUInfo {
	vendor: string | null;
	model: string | null;
	vramBytes: number | null;
	driverVersion: string | null;
}

export interface SystemInfo {
	hostname: string | null;
	/** User running this process, which can differ from the interactive user. */
	username: string | null;
	platform: string;
	architecture: string;
	os: string | null;
	osVersion: string | null;
	cpu: {
		manufacturer: string | null;
		model: string | null;
		physicalCores: number | null;
		logicalProcessors: number | null;
	};
	ramBytes: number | null;
	/** Empty if no adapters are visible or discovery is unavailable. */
	gpus: GPUInfo[];
}

function optional<T>(read: () => T): T | null {
	try { return read(); } catch { return null; }
}

async function command(file: string, args: string[]): Promise<string> {
	const { execFile } = await import("node:child_process");
	return new Promise((resolve, reject) => {
		execFile(file, args, { timeout: 5000, windowsHide: true, encoding: "utf8" },
			(error, output) => error ? reject(error) : resolve(output));
	});
}

function string(value: unknown) {
	return typeof value === "string" && value.trim() ? value.trim() : null;
}

function count(value: unknown) {
	const n = Number(value);
	return Number.isSafeInteger(n) && n > 0 ? n : null;
}

const windowsInventory = String.raw`
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$system = Get-CimInstance Win32_OperatingSystem
$cpu = @(Get-CimInstance Win32_Processor)
$gpus = @(Get-CimInstance Win32_VideoController | ForEach-Object {
    # AdapterRAM is a uint32 and can wrap on modern cards. Prefer the
    # driver's 64-bit value and leave memory unknown when it is absent.
    $driver = (Get-ItemProperty -LiteralPath ("HKLM:\SYSTEM\CurrentControlSet\Enum\" + $_.PNPDeviceID) -ErrorAction SilentlyContinue).Driver
    $memory = $null
    if ($driver) {
        $memory = (Get-ItemProperty -LiteralPath ("HKLM:\SYSTEM\CurrentControlSet\Control\Class\" + $driver) -ErrorAction SilentlyContinue).'HardwareInformation.qwMemorySize'
    }
    @{ vendor = $_.AdapterCompatibility; model = $_.Name; vramBytes = $memory; driverVersion = $_.DriverVersion }
})
@{
    os = $system.Caption; osVersion = $system.Version
    architecture = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    manufacturer = $cpu[0].Manufacturer; model = $cpu[0].Name
    cores = ($cpu | Measure-Object NumberOfCores -Sum).Sum
    logical = ($cpu | Measure-Object NumberOfLogicalProcessors -Sum).Sum
    gpus = $gpus
} | ConvertTo-Json -Compress -Depth 4
`;

const probes = {
	command,
	read: async (file: string) => (await import("node:fs/promises")).readFile(file, "utf8"),
	list: async (directory: string) => (await import("node:fs/promises")).readdir(directory),
};

async function linuxAdapters(io: typeof probes): Promise<GPUInfo[]> {
	const pci = "/sys/bus/pci/devices";
	const slots = (await io.list(pci)).sort();
	const names = new Map<string, Record<string, string>>();
	const output = await io.command("/usr/bin/lspci", ["-D", "-vmm"]).catch(() => "");
	for (const device of output.trim().split(/\n\s*\n/)) {
		const fields = Object.fromEntries(device.split("\n").map(line => line.split(/:\s+/, 2)));
		if (fields["Slot"]) names.set(fields["Slot"], fields);
	}
	const adapters: GPUInfo[] = [];
	const nvidia = new Map<string, GPUInfo>();
	let queriedNvidia = false;
	for (const slot of slots) {
		const read = (field: string) => io.read(posix.join(pci, slot, field)).catch(() => "");
		if (!(await read("class")).startsWith("0x03")) continue;
		const vendor = (await read("vendor")).trim();
		if (vendor === "0x10de" && !queriedNvidia) {
			queriedNvidia = true;
			const devices = await io.command("/usr/bin/nvidia-smi", [
				"--query-gpu=pci.bus_id,name,memory.total,driver_version",
				"--format=csv,noheader,nounits",
			]).catch(() => "");
			for (const line of devices.trim().split("\n")) {
				const [id, name, mib, driver] = line.split(/,\s*/);
				if (!id || !name) continue;
				// nvidia-smi prints eight domain digits, sysfs uses four.
				nvidia.set(id.toLowerCase().replace(/^0000(?=[0-9a-f]{4}:)/, ""), {
					vendor: "NVIDIA", model: string(name),
					vramBytes: count(Number(mib) * 1024 * 1024), driverVersion: string(driver),
				});
			}
		}
		const model = names.get(slot);
		const vendorNames: Record<string, string> = { "0x10de": "NVIDIA", "0x1002": "AMD", "0x8086": "Intel" };
		adapters.push(nvidia.get(slot) ?? {
			vendor: string(model?.["Vendor"]) ?? vendorNames[vendor] ?? null,
			model: string(model?.["Device"]),
			vramBytes: count(await read("mem_info_vram_total")),
			driverVersion: string(await read("driver/module/version")),
		});
	}
	return adapters;
}

// The individual probes are optional. An unavailable GPU utility or a
// restricted user account must not discard the OS and CPU snapshot.
export async function systemSnapshot(platform: string, io = probes): Promise<SystemInfo> {
	const cpus = optional(() => os.cpus());
	const machine = optional(() => (os as typeof os & { machine?: () => string }).machine?.());
	const info: SystemInfo = {
		hostname: optional(() => os.hostname()),
		username: optional(() => os.userInfo().username),
		platform,
		architecture: machine && machine !== "unknown" ? machine : process.arch,
		os: optional(() => os.type()),
		osVersion: optional(() => os.release()),
		cpu: {
			manufacturer: null,
			model: string(cpus?.[0]?.model),
			physicalCores: null,
			logicalProcessors: count(cpus?.length),
		},
		ramBytes: count(optional(() => os.totalmem())),
		gpus: [],
	};
	if (platform === "linux") {
		const [release, cpu, adapters] = await Promise.all([
			io.read("/etc/os-release").catch(() => ""),
			io.read("/proc/cpuinfo").catch(() => ""),
			linuxAdapters(io).catch(() => []),
		]);
		const field = (key: string) => string(release.match(new RegExp("^" + key + "=(.*)$", "m"))?.[1]?.replace(/^["']|["']$/g, ""));
		info.os = field("NAME") ?? info.os;
		info.osVersion = field("VERSION_ID") ?? info.osVersion;
		info.cpu.manufacturer = string(cpu.match(/^vendor_id\s*:\s*(.+)$/m)?.[1]);
		info.cpu.model = string(cpu.match(/^model name\s*:\s*(.+)$/m)?.[1]) ?? info.cpu.model;
		const cores = new Set<string>();
		for (const record of cpu.split(/\n\s*\n/)) {
			const socket = record.match(/^physical id\s*:\s*(\d+)/m)?.[1];
			const core = record.match(/^core id\s*:\s*(\d+)/m)?.[1];
			if (socket && core) cores.add(socket + ":" + core);
		}
		info.cpu.physicalCores = count(cores.size);
		info.gpus = adapters;
	} else if (platform === "win32") {
		const shell = win32.join(process.env["SystemRoot"] || "C:\\Windows", "System32", "WindowsPowerShell", "v1.0", "powershell.exe");
		const output = await io.command(shell, ["-NoProfile", "-NonInteractive", "-Command", windowsInventory]).catch(() => "");
		const data = optional(() => JSON.parse(output));
		if (!data) return info;
		const architecture = string(data.architecture)?.toLowerCase();
		if (architecture) info.architecture = architecture === "amd64" ? "x64" : architecture;
		info.os = string(data.os) ?? info.os;
		info.osVersion = string(data.osVersion) ?? info.osVersion;
		info.cpu.manufacturer = string(data.manufacturer);
		info.cpu.model = string(data.model) ?? info.cpu.model;
		info.cpu.physicalCores = count(data.cores);
		info.cpu.logicalProcessors = count(data.logical) ?? info.cpu.logicalProcessors;
		if (Array.isArray(data.gpus)) {
			for (const gpu of data.gpus) {
				if (!gpu || typeof gpu !== "object") continue;
				info.gpus.push({
					vendor: string(gpu.vendor), model: string(gpu.model),
					vramBytes: count(gpu.vramBytes), driverVersion: string(gpu.driverVersion),
				});
			}
		}
	}
	return info;
}

/** Read a local hardware snapshot on demand. Detailed probes support Linux and Windows. */
export function getSystemInfo(): Promise<SystemInfo> {
	return systemSnapshot(process.platform);
}
