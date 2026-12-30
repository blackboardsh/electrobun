import { expect, test } from "bun:test";
import { getSystemInfo, systemSnapshot } from "./systemInfo";

async function unavailable(): Promise<never> {
	throw new Error("not available");
}

test("Linux counts cores across sockets and keeps every display adapter", async () => {
	const files: Record<string, string> = {
		"/etc/os-release": 'NAME="Example Linux"\nVERSION_ID="24.04"',
		"/proc/cpuinfo": "vendor_id : GenuineIntel\nmodel name : Xeon\nphysical id : 0\ncore id : 0\n\nphysical id : 0\ncore id : 0\n\nphysical id : 1\ncore id : 0",
		"0000:02:00.0/class": "0x030200",
		"0000:02:00.0/vendor": "0x1002",
		"0000:02:00.0/mem_info_vram_total": "17179869184\n",
		"0000:01:00.0/class": "0x030000",
		"0000:01:00.0/vendor": "0x8086",
		"0000:03:00.0/class": "0x060000",
	};
	const info = await systemSnapshot("linux", {
		read: async path => files[path.replace("/sys/bus/pci/devices/", "")] ?? unavailable(),
		list: async () => ["0000:02:00.0", "0000:01:00.0", "0000:03:00.0"],
		command: async () => "Slot:\t0000:02:00.0\nVendor:\tAMD\nDevice:\tRadeon\n",
	});
	expect(info.os).toBe("Example Linux");
	expect(info.osVersion).toBe("24.04");
	expect(info.cpu.physicalCores).toBe(2);
	expect(info.cpu.manufacturer).toBe("GenuineIntel");
	expect(info.gpus).toEqual([
		{ vendor: "Intel", model: null, vramBytes: null, driverVersion: null },
		{ vendor: "AMD", model: "Radeon", vramBytes: 17179869184, driverVersion: null },
	]);
});

test("Windows preserves multiple adapters and 64-bit VRAM", async () => {
	const info = await systemSnapshot("win32", {
		read: unavailable, list: unavailable,
		command: async () => JSON.stringify({
			os: "Windows 11", architecture: "AMD64", manufacturer: "AMD", model: "Ryzen", cores: 8, logical: 16,
			gpus: [{ vendor: "NVIDIA", vramBytes: 25769803776 }, { model: "Integrated" }],
		}),
	});
	expect(info.architecture).toBe("x64");
	expect(info.cpu).toEqual({ manufacturer: "AMD", model: "Ryzen", physicalCores: 8, logicalProcessors: 16 });
	expect(info.gpus).toHaveLength(2);
	expect(info.gpus[0]?.vramBytes).toBe(25769803776);
	expect(info.gpus[1]?.vramBytes).toBeNull();
});

test("missing tools and inaccessible GPU metadata preserve CPU and RAM", async () => {
	for (const platform of ["win32", "linux"]) {
		const info = await systemSnapshot(platform, { read: unavailable, list: unavailable, command: unavailable });
		expect(info.gpus).toEqual([]);
		expect(info.ramBytes).toBeGreaterThan(0);
		expect(info.cpu.logicalProcessors).toBeGreaterThan(0);
	}
	expect((await getSystemInfo()).platform).toBe(process.platform);
});

test("NVIDIA inventory matches PCI addresses and converts MiB to bytes", async () => {
	const info = await systemSnapshot("linux", {
		read: async path => path.endsWith("class") ? "0x030000" : path.endsWith("vendor") ? "0x10de" : unavailable(),
		command: async file => file.endsWith("nvidia-smi") ? "00000000:0A:00.0, RTX 4090, 24576, 560.00" : unavailable(),
		list: async () => ["0000:0a:00.0"],
	});
	expect(info.gpus).toEqual([{ vendor: "NVIDIA", model: "RTX 4090", vramBytes: 25769803776, driverVersion: "560.00" }]);
});
