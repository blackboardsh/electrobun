import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { closeSync, copyFileSync, existsSync, mkdirSync, openSync, readFileSync, readSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { extname, join, resolve, win32 } from "node:path";
import { tmpdir } from "node:os";

export function runWindowsSigningPowerShell(script, { verification = false, environment = process.env, spawn = spawnSync } = {}) {
	// CI invokes Node through pwsh, whose module paths can hide Windows
	// PowerShell's Certificate provider. Let powershell.exe build its own paths
	// for certificate creation, Authenticode verification, and trust cleanup.
	const env = Object.fromEntries(Object.entries(environment).filter(([key]) => key.toLowerCase() !== "psmodulepath"));
	let executable = "powershell.exe";
	// Starting Windows PowerShell can take tens of seconds per check on
	// hosted ARM runners. Only opt in for read-only Authenticode queries.
	// Leave certificate provisioning, disposal and the provider probe on 5.1.
	if (verification && environment.GITHUB_ACTIONS === "true" && environment.ELECTROBUN_WINDOWS_SIGNING_PWSH === "1") {
		const root = environment.ProgramW6432 || environment.ProgramFiles;
		assert.match(root ?? "", /^[a-z]:[\\/]/i, "Missing native Program Files directory for PowerShell 7");
		executable = win32.join(root, "PowerShell", "7", "pwsh.exe");
	}
	const result = spawn(executable, ["-NoProfile", "-NonInteractive", "-EncodedCommand",
		Buffer.from(`$ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue'; ${script}`, "utf16le").toString("base64")],
		{ env, encoding: "utf8", windowsHide: true, timeout: 120_000 });
	assert.equal(result.error, undefined, `PowerShell failed: ${result.error?.message}`);
	assert.equal(result.status, 0, `PowerShell failed:\n${result.stdout}\n${result.stderr}`);
	return result.stdout.trim();
}

const verifyWithPowerShell = script => runWindowsSigningPowerShell(script, { verification: true });

const quote = value => `'${String(value).replaceAll("'", "''")}'`;

export function findWindowsSignTool(env = process.env) {
	if (env.ELECTROBUN_WINDOWS_SIGNTOOL) {
		const path = resolve(env.ELECTROBUN_WINDOWS_SIGNTOOL);
		assert.ok(existsSync(path), `SignTool not found at ${path}`);
		return path;
	}
	const found = spawnSync("where.exe", ["signtool.exe"], { encoding: "utf8", windowsHide: true });
	if (found.status === 0) return found.stdout.trim().split(/\r?\n/)[0];
	const sdk = join(env["ProgramFiles(x86)"] || "C:\\Program Files (x86)", "Windows Kits", "10", "bin");
	const host = env.PROCESSOR_ARCHITEW6432 || env.PROCESSOR_ARCHITECTURE || process.arch;
	const architectures = /arm64/i.test(host) ? ["arm64", "x64", "x86"] : ["x64", "x86"];
	if (existsSync(sdk)) {
		const versions = readdirSync(sdk).filter(name => /^\d+(\.\d+)+$/.test(name))
			.sort((a, b) => b.localeCompare(a, undefined, { numeric: true }));
		for (const version of versions) for (const arch of architectures) {
			const path = join(sdk, version, arch, "signtool.exe");
			if (existsSync(path)) return path;
		}
	}
	throw new Error("Windows signing E2E requires Windows SDK SignTool; set ELECTROBUN_WINDOWS_SIGNTOOL to override discovery");
}

// Examine the executable header, not the suffix: the packaged uninstall manager
// deliberately has no extension and native modules may use .node.
export function isPortableExecutable(path) {
	const fd = openSync(path, "r");
	try {
		const header = Buffer.alloc(64);
		if (readSync(fd, header, 0, header.length, 0) !== header.length || header.readUInt16LE(0) !== 0x5a4d) return false;
		const offset = header.readUInt32LE(0x3c);
		if (offset < 64) return false;
		const signature = Buffer.alloc(4);
		return readSync(fd, signature, 0, 4, offset) === 4 && signature.readUInt32LE(0) === 0x00004550;
	} finally { closeSync(fd); }
}

export function windowsSigningTargets(root) {
	const files = [];
	for (const entry of readdirSync(root, { withFileTypes: true })) {
		const path = join(root, entry.name);
		if (entry.isDirectory()) files.push(...windowsSigningTargets(path));
		else if (entry.isFile() && isPortableExecutable(path)) files.push(path);
	}
	return files.sort();
}

// One synchronous pass over artifacts from one completed build. Never retain
// results across lifecycle stages: installed files can change at the same path.
export function verifyWindowsSigningGroups(groups, { directory, signtoolPath, thumbprint },
	{ spawn = spawnSync, powerShell = verifyWithPowerShell, log = console.log } = {}) {
	assert.ok(groups.length, "no signing groups");
	for (const { files, label } of groups) assert.ok(files.length, `${label}: no PE signing targets found`);
	const verificationRoot = join(directory, `verify-${randomBytes(6).toString("hex")}`);
	mkdirSync(verificationRoot);
	try {
		const targets = [];
		const budget = 30_000;
		const baseLength = signtoolPath.length + 32;
		for (const { files, label } of groups) {
			for (const path of files) {
				let target = path;
				if (![".exe", ".dll"].includes(extname(path).toLowerCase())) {
					target = join(verificationRoot, `${targets.length}.exe`);
					copyFileSync(path, target);
				}
				assert.ok(baseLength + target.length + 3 <= budget,
					`${label}: SignTool target exceeds the ${budget}-unit command-line budget: ${path}`);
				targets.push({ label, path, target });
			}
		}

		// Leave room below CreateProcessW's command-line limit, counting UTF-16
		// code units, separators and quotes around every path. Never skip a file.
		for (let start = 0; start < targets.length;) {
			let length = baseLength;
			let end = start;
			while (end < targets.length) {
				length += targets[end].target.length + 3;
				if (length > budget) break;
				end++;
			}
			const batch = targets.slice(start, end);
			const result = spawn(signtoolPath, ["verify", "/pa", "/all", ...batch.map(entry => entry.target)],
				{ encoding: "utf8", windowsHide: true, timeout: 120_000 });
			if (result.error || result.signal || result.status !== 0) {
				const names = batch.map(({ label, path, target }) =>
					`${label}: ${path}${path === target ? "" : ` (checked as ${target})`}`).join("\n");
				throw new Error(`Authenticode verification failed (exit ${result.status}, signal ${result.signal ?? "none"}):\n${names}\n${result.error?.message ?? ""}\n${result.stdout}\n${result.stderr}`);
			}
			start = end;
		}

		const manifest = join(verificationRoot, "targets.json");
		writeFileSync(manifest, JSON.stringify(targets));
		const verified = powerShell(`
$targets = Get-Content -LiteralPath ${quote(manifest)} -Encoding UTF8 -Raw | ConvertFrom-Json
$count = 0
foreach ($entry in $targets) {
  $signature = Get-AuthenticodeSignature -LiteralPath $entry.target
  if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Thumbprint -ne ${quote(thumbprint)}) {
    throw ('Wrong or invalid publisher for ' + $entry.label + ': ' + $entry.path + ': ' + $signature.Status)
  }
  $count++
}
Write-Output $count`);
		assert.equal(verified, String(targets.length), "Incomplete Authenticode publisher verification");
		for (const { files, label } of groups) log(`[windows-signing] verified ${files.length} PE files: ${label}`);
	} finally { rmSync(verificationRoot, { recursive: true, force: true }); }
}

export function verifyWindowsTamperRejected(path, { directory, signtoolPath },
	{ spawn = spawnSync, powerShell = verifyWithPowerShell } = {}) {
	const modified = join(directory, "tampered.exe");
	const bytes = readFileSync(path);
	// DOS header bytes are Authenticode-covered. Avoid the PE checksum and
	// certificate table fields, which Authenticode deliberately excludes.
	bytes[3] ^= 1;
	try {
		writeFileSync(modified, bytes);
		const result = spawn(signtoolPath, ["verify", "/pa", modified], { encoding: "utf8", windowsHide: true, timeout: 120_000 });
		assert.ifError(result.error);
		assert.ok(!result.signal && result.status === 1,
			`Expected SignTool rejection (exit 1) for ${path}, got ${result.signal ?? result.status}:\n${result.stdout}\n${result.stderr}`);
		powerShell(`if ((Get-AuthenticodeSignature -LiteralPath ${quote(modified)}).Status -ne 'HashMismatch') { throw 'Tampering did not produce an Authenticode hash mismatch' }`);
	} finally { rmSync(modified, { force: true }); }
}

export function createWindowsTestSigner(root) {
	assert.equal(process.platform, "win32", "test certificate creation requires Windows");
	const signtoolPath = findWindowsSignTool();
	const directory = join(root, `signing-${randomBytes(8).toString("hex")}`);
	mkdirSync(directory, { recursive: true });
	const subject = `CN=Electrobun Signing Test ${randomBytes(16).toString("hex")}`;
	const publicCertificate = join(directory, "public.cer");
	// This record is outside the fixture root so a failed fixture cleanup cannot
	// erase the recovery information before the trust entries have been removed.
	const cleanupRecord = join(tmpdir(), `electrobun-signing-trust-${randomBytes(16).toString("hex")}.json`);
	// Setup cleans its own partial state if import fails before JS receives the
	// thumbprint. Only this freshly-created certificate is ever trusted/removed.
	// Authenticode needs the trusted root; the exact publisher is checked below.
	// Do not add TrustedPublisher trust: it is unnecessary for PE verification,
	// and hardened Windows runners can prohibit writes to that user store.
	const thumbprint = runWindowsSigningPowerShell(`
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  throw 'Windows signing E2E requires an elevated terminal to temporarily trust its exact test certificate without an interactive root-store prompt'
}
$certificate = $null
try {
  $certificate = New-SelfSignedCertificate -Type CodeSigningCert -Subject ${quote(subject)} -CertStoreLocation Cert:\\CurrentUser\\My -KeyAlgorithm RSA -KeyLength 2048 -HashAlgorithm SHA256 -KeyExportPolicy NonExportable -NotAfter (Get-Date).AddDays(1)
  @{ thumbprint = $certificate.Thumbprint; subject = $certificate.Subject; stores = @('LocalMachine\\Root', 'CurrentUser\\My'); createdAtUtc = [DateTime]::UtcNow.ToString('o') } | ConvertTo-Json | Set-Content -LiteralPath ${quote(cleanupRecord)}
  Export-Certificate -Cert $certificate -FilePath ${quote(publicCertificate)} | Out-Null
  Import-Certificate -FilePath ${quote(publicCertificate)} -CertStoreLocation Cert:\\LocalMachine\\Root | Out-Null
  Write-Output $certificate.Thumbprint
} catch {
  if ($certificate) {
    foreach ($store in @('LocalMachine\\Root')) {
      $path = 'Cert:\\' + $store + '\\' + $certificate.Thumbprint
      if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
    }
    Remove-Item -LiteralPath ('Cert:\\CurrentUser\\My\\' + $certificate.Thumbprint) -DeleteKey -Force
  }
  Remove-Item -LiteralPath ${quote(cleanupRecord)} -Force -ErrorAction SilentlyContinue
  throw
}`);
	assert.match(thumbprint, /^[0-9A-F]{40}$/);
	let disposed = false;
	return {
		thumbprint,
		signtoolPath,
		cleanupRecord,
		environment: {
			ELECTROBUN_UPDATER_E2E_SIGNING_THUMBPRINT: thumbprint,
			ELECTROBUN_WINDOWS_SIGNTOOL: signtoolPath,
		},
		verify(files, label) {
			verifyWindowsSigningGroups([{ files, label }], { directory, signtoolPath, thumbprint });
		},
		verifyGroups(groups) {
			verifyWindowsSigningGroups(groups, { directory, signtoolPath, thumbprint });
		},
		verifyTamperRejected(path) {
			verifyWindowsTamperRejected(path, { directory, signtoolPath });
		},
		dispose() {
			if (disposed) return;
			runWindowsSigningPowerShell(`
foreach ($store in @('LocalMachine\\Root', 'CurrentUser\\My')) {
  $path = 'Cert:\\' + $store + '\\' + ${quote(thumbprint)}
  if (Test-Path -LiteralPath $path) {
    if ($store -eq 'CurrentUser\\My') { Remove-Item -LiteralPath $path -DeleteKey -Force }
    else { Remove-Item -LiteralPath $path -Force }
  }
  if (Test-Path -LiteralPath $path) { throw ('Test certificate remains in ' + $store) }
}`);
			disposed = true;
			rmSync(cleanupRecord, { force: true });
			rmSync(directory, { recursive: true, force: true });
		},
	};
}
