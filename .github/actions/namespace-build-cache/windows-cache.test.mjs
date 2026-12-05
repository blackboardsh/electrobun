import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";

const directory = dirname(fileURLToPath(import.meta.url));
const script = join(directory, "windows-cache.ps1");
const powershell = process.env.ELECTROBUN_TEST_PWSH || "pwsh";
const available = spawnSync(powershell, ["-NoLogo", "-NoProfile", "-Command", "$PSVersionTable.PSVersion.Major"], { encoding: "utf8", timeout: 10_000 });
const skip = process.platform !== "win32" && available.error?.code === "ENOENT" ? "PowerShell is unavailable on this host" : false;

function runPowerShell(body, environment = {}) {
  const temporary = mkdtempSync(join(tmpdir(), "electrobun-windows-cache-test-"));
  try {
    const result = spawnSync(powershell, ["-NoLogo", "-NoProfile", "-NonInteractive", "-Command", body], {
      env: { ...process.env, TEST_CACHE_SCRIPT: script, TEST_CACHE_DIR: temporary, TEST_NODE: process.execPath, ...environment },
      encoding: "utf8", timeout: 25_000, maxBuffer: 1024 * 1024,
    });
    assert.equal(result.error, undefined, String(result.error));
    assert.equal(result.status, 0, result.stdout + "\n" + result.stderr);
    return result.stdout;
  } finally { rmSync(temporary, { recursive: true, force: true }); }
}

// Load only the real helper's pure/bounded functions. This never executes its
// platform entry point, changes ACLs, or opens an interactive desktop.
const functions = String.raw`
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$tokens=$null; $errors=$null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($env:TEST_CACHE_SCRIPT, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
$allowed = @('Assert-CacheCondition','Resolve-CacheApplication','Invoke-CacheProcess','Write-CacheJson','Write-CacheIdentityError','Assert-SamePaths','Assert-SameRuntimePaths','Initialize-RuntimeDirectories','Assert-SameMounts','New-ProbeFile','Test-OwnFileOperations')
foreach ($definition in $ast.FindAll({ param($item) $item -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
  if ($allowed -contains $definition.Name) { Invoke-Expression $definition.Extent.Text }
}
$utf8 = [Text.UTF8Encoding]::new($false)
$repository = $env:TEST_CACHE_DIR
function Assert-Refuses([scriptblock]$Action, [string]$Expected) {
  $refused = $false
  try { & $Action } catch {
    $refused = $true
    if ($_.Exception.Message -notmatch $Expected) { throw }
  }
  if (-not $refused) { throw "Expected refusal: $Expected" }
}
`;

test("Windows cache scripts parse and non-CI invocation refuses before creating state", { skip }, () => {
  runPowerShell(String.raw`
$tokens=$null; $errors=$null
foreach ($name in @('windows-cache.ps1','windows-cache-probe.ps1')) {
  [void][System.Management.Automation.Language.Parser]::ParseFile((Join-Path (Split-Path -Parent $env:TEST_CACHE_SCRIPT) $name), [ref]$tokens, [ref]$errors)
  if ($errors.Count) { throw ($errors | Out-String) }
}
`);
  const temporary = mkdtempSync(join(tmpdir(), "electrobun-windows-cache-guard-"));
  try {
    const result = spawnSync(powershell, ["-NoLogo", "-NoProfile", "-NonInteractive", "-File", script, "-Mode", "initialize"], {
      env: { ...process.env, GITHUB_ACTIONS: "false", RUNNER_TEMP: temporary, RUNNER_NAME: "local-user-machine" },
      encoding: "utf8", timeout: 20_000,
    });
    assert.equal(result.error, undefined);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /requires a Namespace Windows CI runner/);
    assert.deepEqual(readdirSync(temporary), []);
  } finally { rmSync(temporary, { recursive: true, force: true }); }
});

test("access sentinel operations verify content, clean up and never overwrite an existing file", { skip }, () => {
  runPowerShell(functions + String.raw`
Test-OwnFileOperations $env:TEST_CACHE_DIR 'owned-proof' 'system:nonce:vendors'
Assert-CacheCondition (@(Get-ChildItem -LiteralPath $env:TEST_CACHE_DIR -Force).Count -eq 0) 'Probe left files behind.'
$file = Join-Path $env:TEST_CACHE_DIR 'existing'
New-ProbeFile $file 'original'
Assert-Refuses { New-ProbeFile $file 'replacement' } 'exist'
Assert-CacheCondition ([IO.File]::ReadAllText($file) -ceq 'original') 'Existing data changed.'
`);
});

test("application discovery selects one executable in PATH order, preserves spaces and rejects missing commands", { skip }, () => {
  runPowerShell(functions + String.raw`
$first = Join-Path $env:TEST_CACHE_DIR 'preferred tools with spaces'
$second = Join-Path $env:TEST_CACHE_DIR 'fallback tools with spaces'
[void](New-Item -ItemType Directory -Path $first, $second)
$name = 'electrobun-cache-command-' + [Guid]::NewGuid().ToString('N')
$executableName = if ($IsWindows) { $name + '.exe' } else { $name }
$firstBinary = Join-Path $first $executableName
$secondBinary = Join-Path $second $executableName
Copy-Item -LiteralPath $env:TEST_NODE -Destination $firstBinary
Copy-Item -LiteralPath $env:TEST_NODE -Destination $secondBinary
$env:PATH = $first + [IO.Path]::PathSeparator + $second
$matches = @(Get-Command -Name $name -CommandType Application -ErrorAction Stop)
Assert-CacheCondition ($matches.Count -eq 2) 'Fixture must expose two real application matches.'
$selected = Resolve-CacheApplication $name
Assert-CacheCondition ($selected -is [string] -and $selected -ceq $firstBinary) 'Did not select one preferred PATH executable.'
$output = Invoke-CacheProcess $selected @('-e','process.stdout.write("selected-node")') 5
Assert-CacheCondition ($output -ceq 'selected-node') 'Selected executable with spaces did not run.'
$env:PATH = $second + [IO.Path]::PathSeparator + $first
Assert-CacheCondition ((Resolve-CacheApplication $name) -ceq $secondBinary) 'Selection did not follow the changed PATH order.'
Assert-Refuses { Resolve-CacheApplication ($name + '-missing') } 'not recognized'
`);
});

test("state and mount comparison reject omitted paths, replacement roots and changed junction targets", { skip }, () => {
  runPowerShell(functions + String.raw`
$paths = @(0..5 | ForEach-Object { @{ name = "cache-$_"; path = "C:\workspace\cache-$_"; target = "K:\cache\mounted-$_" } })
$runtimePaths = @(0..3 | ForEach-Object { @{ name = "runtime-$_"; path = "C:\workspace\project-$_\.zig-cache\tmp"; parent = "C:\workspace\project-$_\.zig-cache";
  target = "C:\workspace\project-$_\.zig-cache\tmp"; parentTarget = "C:\workspace\project-$_\.zig-cache" } })
$mounts = @{ cacheRoot='K:\cache'; paths=$paths; runtimePaths=$runtimePaths }
Assert-SameMounts $mounts $mounts
Assert-Refuses { Assert-SamePaths @($paths[0..4]) $paths } 'exactly six'
Assert-Refuses { Assert-SameMounts @{cacheRoot='K:\other';paths=$paths;runtimePaths=$runtimePaths} $mounts } 'root changed'
$changed = @($paths | ForEach-Object { @{name=$_.name;path=$_.path;target=$_.target} })
$changed[2].path = 'C:\unexpected'
Assert-Refuses { Assert-SamePaths $changed $paths } 'paths changed'
$changed[2].path = $paths[2].path
$changed[2].target = 'K:\cache\replacement'
Assert-Refuses { Assert-SameMounts @{cacheRoot='K:\cache';paths=$changed;runtimePaths=$runtimePaths} $mounts } 'target changed'
Assert-Refuses { Assert-SameRuntimePaths @($runtimePaths[0..2]) $runtimePaths } 'exactly four'
$changedRuntime = @($runtimePaths | ForEach-Object { $_.Clone() })
$changedRuntime[0].target = 'K:\cache\unexpected-runtime'
Assert-Refuses { Assert-SameMounts @{cacheRoot='K:\cache';paths=$paths;runtimePaths=$changedRuntime} $mounts } 'runtime directory path or target changed'
`);
});

test("runtime scratch initialization creates four ordinary empty directories and refuses cached or populated scratch", { skip }, () => {
  runPowerShell(functions + String.raw`
$runtimePaths = @(0..3 | ForEach-Object {
  $parent = Join-Path (Join-Path $env:TEST_CACHE_DIR "project-$_") '.zig-cache'
  @{ name = "runtime-$_"; parent=$parent; path=(Join-Path $parent 'tmp') }
})
Initialize-RuntimeDirectories $runtimePaths
foreach ($runtime in $runtimePaths) {
  Assert-CacheCondition ((Get-Item -LiteralPath $runtime.parent -Force).PSIsContainer -and (Get-Item -LiteralPath $runtime.path -Force).PSIsContainer) 'Runtime directories were not created.'
  Test-OwnFileOperations $runtime.path 'runtime-proof' 'fresh runtime data'
}
New-ProbeFile (Join-Path $runtimePaths[0].path 'stale') 'old result'
Assert-Refuses { Initialize-RuntimeDirectories $runtimePaths } 'must start empty'
Remove-Item -LiteralPath (Join-Path $runtimePaths[0].path 'stale')
Remove-Item -LiteralPath $runtimePaths[0].path
$type = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
New-Item -ItemType $type -Path $runtimePaths[0].path -Target $runtimePaths[1].path | Out-Null
Assert-Refuses { Initialize-RuntimeDirectories $runtimePaths } 'ordinary directory'
`);
});

test("prerequisite processes preserve output and reject failed, excessive or stalled children", { skip }, () => {
  runPowerShell(functions + String.raw`
$value = Invoke-CacheProcess $env:TEST_NODE @('-e','process.stdout.write("bounded-output")') 5
Assert-CacheCondition ($value -ceq 'bounded-output') 'Child output changed.'
Assert-Refuses { Invoke-CacheProcess $env:TEST_NODE @('-e','process.exit(23)') 5 } 'failed \(23\)'
Assert-Refuses { Invoke-CacheProcess $env:TEST_NODE @('-e','process.stdout.write("x".repeat(262145))') 5 } 'output exceeded'
Assert-Refuses { Invoke-CacheProcess $env:TEST_NODE @('-e','setInterval(() => {}, 1000)') 1 } 'deadline'
`);
});

test("identity failure receipts retain bounded child errors without serializing the environment", { skip }, () => {
  const receipt = JSON.parse(runPowerShell(functions + String.raw`
$diagnostics = $env:TEST_CACHE_DIR
$env:TEST_PRIVATE_IDENTITY_VALUE = 'must-not-appear-in-receipt'
try {
  [void](Invoke-CacheProcess $env:TEST_NODE @('-e','process.stderr.write("identity-probe-failed:"+"x".repeat(9000));process.exit(23)') 5)
  throw 'Fixture child unexpectedly passed.'
} catch {
  Assert-CacheCondition ($_.Exception.Message -match 'failed \(23\)') 'Expected the real child exit failure.'
  Write-CacheIdentityError $_
}
[IO.File]::ReadAllText((Join-Path $diagnostics 'windows-identity-error.json'), $utf8)
`));
  assert.equal(receipt.schema, 1);
  assert.equal(receipt.status, "failed");
  assert.equal(receipt.stage, "collect-identity");
  assert.match(receipt.message, /identity-probe-failed:/);
  assert.equal(receipt.message.length, 8192);
  assert.equal(receipt.truncated, true);
  assert.doesNotMatch(JSON.stringify(receipt), /TEST_PRIVATE_IDENTITY_VALUE|must-not-appear-in-receipt/);
});

test("inherited pipe handles cannot extend output draining indefinitely", { skip }, () => {
  const proof = JSON.parse(runPowerShell(functions + String.raw`
$childMarker = Join-Path $env:TEST_CACHE_DIR 'child.json'
$env:TEST_CHILD_MARKER = $childMarker
$env:TEST_CHILD_PWSH = (Get-Process -Id $PID).Path
$child = $null
function Get-OwnedFixtureChild {
  $owned = [IO.File]::ReadAllText($childMarker) | ConvertFrom-Json
  $candidate = Get-Process -Id ([int]$owned.pid) -ErrorAction Stop
  if ([string]$candidate.StartTime.ToUniversalTime().Ticks -cne $owned.started) {
    $candidate.Dispose()
    throw 'Fixture PID was reused; refusing to stop another process.'
  }
  return $candidate
}
try {
  # libuv kills non-detached Windows children when their parent exits. Detach
  # there so the fixture really retains inherited pipes after the parent exits.
  $program = @'
const {spawn,execFileSync}=require("node:child_process");
const c=spawn(process.execPath,["-e","setTimeout(()=>{},15000)"],{stdio:"inherit",detached:process.platform==="win32"});
try {
  const query="[Diagnostics.Process]::GetProcessById("+c.pid+").StartTime.ToUniversalTime().Ticks";
  const started=execFileSync(process.env.TEST_CHILD_PWSH,["-NoLogo","-NoProfile","-NonInteractive","-Command",query],{encoding:"utf8",timeout:3000}).trim();
  require("node:fs").writeFileSync(process.env.TEST_CHILD_MARKER,JSON.stringify({pid:c.pid,started}));
  c.unref();process.exit(0);
} catch(error) { c.kill();throw error; }
'@
  Assert-Refuses { Invoke-CacheProcess $env:TEST_NODE @('-e',$program) 5 } 'drain deadline'
  $child = Get-OwnedFixtureChild
  Assert-CacheCondition (-not $child.HasExited) 'Fixture child must survive its parent and the drain deadline.'
} finally {
  if (-not $child -and (Test-Path -LiteralPath $childMarker)) {
    $child = Get-OwnedFixtureChild
  }
  if ($child) {
    if (-not $child.HasExited) { Stop-Process -InputObject $child -Force -ErrorAction Stop }
    Assert-CacheCondition ($child.WaitForExit(5000)) 'Fixture child cleanup exceeded its deadline.'
    $child.Dispose()
  }
}
[ordered]@{ windows=$IsWindows; drainDeadlineObserved=$true; retainedChildVerified=$true; cleanupVerified=$true } | ConvertTo-Json -Compress
`));
  assert.equal(proof.windows, process.platform === "win32");
  assert.equal(proof.drainDeadlineObserved, true);
  assert.equal(proof.retainedChildVerified, true);
  assert.equal(proof.cleanupVerified, true);
  console.log(`Inherited-pipe fixture proof: ${JSON.stringify(proof)}`);
});
