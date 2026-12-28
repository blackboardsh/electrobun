import { closeSync, fstatSync, openSync, readSync } from "node:fs";
import type { SidecarTarget } from "./sidecars";

type Read = (offset: number, length: number) => Buffer;

// Inspect only the headers of the staged copy. Helpers may be large, or built
// for an architecture that cannot execute on the build host.
function macExecutable(read: Read, size: number, cpu: number) {
	function thin(offset: number) {
		const image = read(offset, 32);
		return image.readUInt32LE(0) === 0xfeedfacf &&
			image.readUInt32LE(4) === cpu && image.readUInt32LE(12) === 2; // MH_EXECUTE
	}
	const header = read(0, 8);
	const magic = header.readUInt32BE(0);
	if (magic !== 0xcafebabe && magic !== 0xcafebabf) return thin(0);

	// Universal Mach-O uses big endian slice descriptors, even on Apple Silicon.
	const count = header.readUInt32BE(4);
	const wide = magic === 0xcafebabf;
	const stride = wide ? 32 : 20;
	if (count > 64 || 8 + stride * count > size) return false;
	const slices = read(8, stride * count);
	for (let i = 0; i < slices.length; i += stride) {
		if (slices.readUInt32BE(i) !== cpu) continue;
		const offset = wide ? Number(slices.readBigUInt64BE(i + 8)) : slices.readUInt32BE(i + 8);
		const length = wide ? Number(slices.readBigUInt64BE(i + 16)) : slices.readUInt32BE(i + 12);
		return offset >= 8 + slices.length && length >= 32 && offset + length <= size && thin(offset);
	}
	return false;
}

function windowsExecutable(read: Read, size: number, machine: number) {
	const dos = read(0, 64);
	if (dos.readUInt16LE(0) !== 0x5a4d) return false;
	const offset = dos.readUInt32LE(0x3c);
	if (offset < 64) return false;
	const pe = read(offset, 26);
	const optionalSize = pe.readUInt16LE(20);
	return pe.readUInt32LE(0) === 0x4550 && pe.readUInt16LE(4) === machine &&
		(pe.readUInt16LE(22) & 0x2002) === 2 && // executable, not DLL
		optionalSize >= 112 && offset + 24 + optionalSize <= size && pe.readUInt16LE(24) === 0x20b;
}

function linuxExecutable(read: Read, machine: number) {
	const elf = read(0, 64);
	return elf.readUInt32BE(0) === 0x7f454c46 && elf[4] === 2 && elf[5] === 1 &&
		elf[6] === 1 && elf.readUInt32LE(20) === 1 && elf.readUInt16LE(52) === 64 &&
		elf.readUInt16LE(18) === machine && [2, 3].includes(elf.readUInt16LE(16)) &&
		elf.readBigUInt64LE(24) !== 0n; // ET_EXEC or PIE with an entry point
}

export function assertSidecarArchitecture(file: string, target: SidecarTarget) {
	const fd = openSync(file, "r");
	try {
		const { size } = fstatSync(fd);
		const read: Read = (offset, length) => {
			const bytes = new Uint8Array(length);
			if (offset + length > size || readSync(fd, bytes, 0, length, offset) !== length) {
				throw new Error(`Truncated ${target} sidecar: ${file}`);
			}
			return Buffer.from(bytes.buffer);
		};
		const arm = target.endsWith("-arm64");
		const matches = target.startsWith("macos-")
			? macExecutable(read, size, arm ? 0x0100000c : 0x01000007)
			: target.startsWith("win-")
				? windowsExecutable(read, size, arm ? 0xaa64 : 0x8664)
				: linuxExecutable(read, arm ? 183 : 62);
		if (!matches) throw new Error(`Expected a ${target} executable: ${file}`);
	} finally {
		closeSync(fd);
	}
}
