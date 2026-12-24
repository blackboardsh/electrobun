#!/usr/bin/env node
import assert from 'node:assert/strict';
import { tmpdir } from 'node:os';
import { createRequire } from 'node:module';
import { createHash } from 'node:crypto';
import { appendFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { basename, delimiter, dirname, join, relative, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { acceptanceEnvironment, run, validateCatalog } from '../accept-published-template.mjs';
import { npmInvocation, validateRunnerPlatform } from '../../npm/scripts/accept-published-bootstrap.mjs';
import { parseHutchPragma, releaseChannel } from '../publish-templates.mjs';
import { templateScenarios, kitchenScenarios, skipReason } from './scenarios.mjs';
import { verifyMachORelease } from '../../package/scripts/verify-macho-deployment-target.js';
import { startBunnyDiagnostics } from './bunny-diagnostics.mjs';
import { applyBunnySourceOverlay } from './bunny-source-overlay.mjs';
import { kitchenDesktopPlan, runDesktopDriver } from './driver-plan.mjs';
import { prepareSmokeTemplateRuntime } from './template-runtime.mjs';
import { createToolchainCache, stageManagedZig } from './toolchain-cache.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const publicBase = 'https://electrobun-artifacts.blackboard.sh/electrobun/templates';

export function createSmokeScratch(temporaryDirectory, cached = false) {
  if (cached) {
    // Stable input paths let Zig reuse compilation across ephemeral runners.
    // mkdir is exclusive: no app, release, or registration state is reused.
    const stable = join(temporaryDirectory, 'ebs-cache');
    try { mkdirSync(stable); return stable; }
    catch (error) { if (error.code !== 'EEXIST') throw error; }
  }
  return mkdtempSync(join(temporaryDirectory, 'ebs-'));
}

// Desktop launch on a newer runner cannot prove the app still supports the
// release's minimum macOS version. Validate generated language-SDK binaries as
// well as their downloaded devkit libraries after each template build.
export function verifyBuiltMacOSApp(buildRoot, platform) {
  if (!platform.startsWith('macos-')) return [];
  return verifyMachORelease([buildRoot], undefined, platform.slice('macos-'.length));
}

export function validateBunnyDiagnosticSelection({ platform, selected, diagnostics, sourceOverlay, nativeOnlyDiagnostics }) {
  if (nativeOnlyDiagnostics) {
    assert.equal(platform, 'windows-x64', 'Native-only Bunny diagnostics require Windows x64');
    assert.deepEqual(selected, ['bunny'], 'Native-only Bunny diagnostics require the focused bunny scenario');
    assert.ok(!diagnostics && !sourceOverlay, 'Native-only diagnostics cannot enable renderer probes or source overlays');
  }
  if (sourceOverlay) {
    assert.ok(diagnostics, 'Bunny source overlay requires diagnostic provenance');
    assert.equal(platform, 'macos-x64', 'Bunny source overlay remains Intel macOS only');
  }
  if (diagnostics) {
    assert.ok(['macos-x64', 'windows-x64'].includes(platform), 'Bunny diagnostics require native Intel macOS or Windows x64');
    assert.deepEqual(selected, ['bunny'], 'Bunny diagnostics require the focused bunny scenario');
  }
}

export function diagnosticNativeArtifacts(buildRoot, platform) {
  if (platform.startsWith('macos-')) return verifyBuiltMacOSApp(buildRoot, platform).map(binary => ({
    ...binary, sha256: createHash('sha256').update(readFileSync(binary.path)).digest('hex'),
  }));
  assert.equal(platform, 'windows-x64', 'Unexpected diagnostic native target');
  const identities = [];
  function walk(directory) {
    for (const entry of readdirSync(directory, { withFileTypes: true })) {
      const path = join(directory, entry.name);
      if (entry.isDirectory()) walk(path);
      else if (entry.isFile() && /\.(dll|exe)$/i.test(entry.name)) {
        const bytes = readFileSync(path);
        assert.ok(bytes.length >= 64 && bytes.toString('ascii', 0, 2) === 'MZ', `Invalid PE binary: ${path}`);
        const offset = bytes.readUInt32LE(0x3c);
        assert.ok(offset + 6 <= bytes.length && bytes.toString('ascii', offset, offset + 4) === 'PE\0\0', `Invalid PE header: ${path}`);
        const machine = bytes.readUInt16LE(offset + 4);
        assert.equal(machine, 0x8664, `Expected x64 native binary: ${path}`);
        identities.push({ path, architecture: 'x64', machine, size: bytes.length, sha256: createHash('sha256').update(bytes).digest('hex') });
      }
    }
  }
  walk(buildRoot);
  assert.ok(identities.length > 0, 'No diagnostic native binaries found');
  return identities;
}

// No collector, injected code, prebuild, or app interaction: hash the existing
// published inputs, then verify them again after the ordinary driver finishes.
export function startBunnyNativeOnlyDiagnostics({ project, output, devkitRoot }) {
  const sourceIdentities = () => {
    const paths = ['hutch.config.ts', '.hutch/devkit/projection.json'];
    function walk(directory) {
      for (const entry of readdirSync(directory, { withFileTypes: true })) {
        const path = join(directory, entry.name);
        if (entry.isDirectory()) walk(path);
        else if (entry.isFile()) paths.push(relative(project, path));
        else throw new Error(`Unexpected non-file Bunny source: ${path}`);
      }
    }
    walk(join(project, 'src'));
    return paths.sort().map(path => {
      const bytes = readFileSync(join(project, path));
      return { path: path.replaceAll('\\', '/'), size: bytes.length, sha256: createHash('sha256').update(bytes).digest('hex') };
    });
  };
  const metadataPath = join(output, 'bunny-native-only-provenance.json');
  const manifestBytes = readFileSync(join(devkitRoot, 'native-devkit.json'));
  const manifest = JSON.parse(manifestBytes);
  const manifestSha256 = createHash('sha256').update(manifestBytes).digest('hex');
  const projection = JSON.parse(readFileSync(join(project, '.hutch/devkit/projection.json'), 'utf8'));
  assert.equal(manifestSha256, projection.sourceManifestSha256, 'Published devkit manifest differs from project projection');
  const coreArchiveSha256 = readFileSync(join(devkitRoot, '.core-complete'), 'utf8').trim();
  assert.match(coreArchiveSha256, /^[a-f0-9]{64}$/, 'Invalid published core archive identity');
  const metadata = { mode: 'native-only-after-outcome', rendererInstrumentation: false, sourceOverlay: false,
    sourceBefore: sourceIdentities(), coreArchiveSha256, manifestSha256,
    devkitNativeBefore: diagnosticNativeArtifacts(devkitRoot, 'windows-x64') };
  mkdirSync(output, { recursive: true });
  const save = () => writeFileSync(metadataPath, JSON.stringify(metadata, null, 2) + '\n');
  save();
  return { metadata, close(nativeArtifacts) {
    try {
      metadata.sourceAfter = sourceIdentities();
      assert.deepEqual(metadata.sourceAfter, metadata.sourceBefore, 'Native-only diagnostic changed original project sources');
      metadata.sourcesUnchanged = true;
      assert.ok(Array.isArray(nativeArtifacts) && nativeArtifacts.length, 'Native-only diagnostic requires actual built native identities');
      const required = { coreLibrary: 'ElectrobunCore.dll', nativeWrapper: 'libNativeWrapper.dll',
        asarLibrary: 'libasar.dll', bspatch: 'bspatch.exe', launcher: 'launcher.exe', zigZstd: 'zig-zstd.exe' };
      metadata.nativeMatches = Object.entries(required).map(([key, name]) => {
        const publishedPath = manifest.layout?.runtime?.[key];
        assert.equal(typeof publishedPath, 'string', `Missing published devkit runtime path: ${key}`);
        const before = metadata.devkitNativeBefore.filter(file => file.path === join(devkitRoot, publishedPath));
        const after = nativeArtifacts.filter(file => basename(file.path) === name);
        assert.equal(before.length, 1, `Expected one published devkit ${name}`);
        assert.equal(after.length, 1, `Expected one built ${name}`);
        assert.equal(after[0].sha256, before[0].sha256, `Built native differs from published devkit: ${name}`);
        return { name, sha256: after[0].sha256, matchesPublishedDevkit: true };
      });
      metadata.nativeUnchanged = true;
    } catch (error) { metadata.error = error.message; throw error; }
    finally { save(); }
  } };
}

export async function prepareRelease({ version, platform, output }, timePhase = async (_name, action) => action()) {
  validateRunnerPlatform(platform);
  const channel = releaseChannel(version);
  const work = resolve(output);
  mkdirSync(work, { recursive: true });
  // Keep Win32 resource-update paths below MAX_PATH. Kitchen's variant
  // workspace adds several directories after this root. Artifacts stay in work.
  const scratch = createSmokeScratch(process.env.RUNNER_TEMP || tmpdir(), Boolean(process.env.SMOKE_TOOLCHAIN_CACHE));
  writeFileSync(join(scratch, 'empty.npmrc'), '');
  const env = acceptanceEnvironment(process.env, scratch);
  // Keep tooling paths, but no developer devkit/runtime/catalog overrides.
  if (process.env.SMOKE_TESSERACT) env.SMOKE_TESSERACT = process.env.SMOKE_TESSERACT;
  const response = await timePhase('release.catalog', () => fetch(`${publicBase}/channels/${channel}.json`, { cache: 'no-store', signal: AbortSignal.timeout(30_000) }));
  assert.ok(response.ok, `Catalog HTTP ${response.status}`);
  const catalog = await response.json();
  validateCatalog(catalog, version, catalog.tools);
  writeFileSync(join(work, 'catalog.json'), JSON.stringify(catalog, null, 2));
  const bootstrap = join(scratch, 'bootstrap');
  mkdirSync(bootstrap);
  writeFileSync(join(bootstrap, 'package.json'), JSON.stringify({ private: true }));
  const npm = npmInvocation(['install', '--ignore-scripts', '--no-audit', '--no-fund', '--save-exact', `electrobun@${version}`]);
  await timePhase('release.npm-install', () => run(npm.command, npm.args, { cwd: bootstrap, env, log: join(work, 'npm-install.log') }));
  const resolver = createRequire(import.meta.url)(join(bootstrap, 'node_modules/electrobun/bin/resolve-hutch.cjs'));
  assert.equal(resolver.ELECTROBUN_VERSION, version);
  assert.equal(resolver.PAIRED_HUTCH_VERSION, catalog.tools.hutch, 'npm and template catalog disagree on Hutch');
  const hutch = await timePhase('release.hutch-download', () => resolver.resolveHutchBinary({ environment: env }));
  const pathKey = Object.keys(env).find(key => key.toLowerCase() === 'path') ?? 'PATH';
  env[pathKey] = `${dirname(hutch)}${delimiter}${env[pathKey] ?? ''}`;
  assert.equal((await run(hutch, ['--version'], { env, cwd: scratch })).trim(), catalog.tools.hutch);
  let toolchainCache;
  try {
    toolchainCache = createToolchainCache({ root: process.env.SMOKE_TOOLCHAIN_CACHE, platform,
      hutchVersion: catalog.tools.hutch, hutchHome: env.HUTCH_HOME, output: work, env,
      provenance: { runId: process.env.GITHUB_RUN_ID, runAttempt: process.env.GITHUB_RUN_ATTEMPT,
        ref: process.env.GITHUB_REF, revision: process.env.GITHUB_SHA, version, scratch } });
    if (toolchainCache) await timePhase('cache.restore', () => toolchainCache.restore());
    else if (process.env.SMOKE_ZIG_SOURCE) {
      await timePhase('cache.zig', () => stageManagedZig(process.env.SMOKE_ZIG_SOURCE, env.HUTCH_HOME, options.platform));
    }
  } catch (error) {
    console.warn(`[desktop-smoke cache] cache preparation unavailable: ${error.message}; continuing with fresh installation`);
  }
  return { work, scratch, env, hutch, catalog, channel, toolchainCache };
}

export async function smokeRelease(options) {
  const results = [];
  const work = resolve(options.output);
  mkdirSync(work, { recursive: true });
  const timings = [];
  async function timePhase(name, action) {
    const started = performance.now();
    let status = 'passed';
    try { return await action(); }
    catch (error) { status = 'failed'; throw error; }
    finally {
      const seconds = Math.round((performance.now() - started) / 10) / 100;
      timings.push({ name, seconds, status });
      writeFileSync(join(work, 'timings.json'), JSON.stringify(timings, null, 2) + '\n');
      console.log(`[desktop-smoke timing] ${name}: ${seconds}s (${status})`);
    }
  }
  let toolchainCache;
  let preparationError;
  let selected = [];
  try {
    const prepared = await prepareRelease(options, timePhase);
    const { scratch, env, hutch, catalog, channel } = prepared;
    toolchainCache = prepared.toolchainCache;
    const python = process.env.SMOKE_PYTHON || 'python';
    const allScenarios = [...templateScenarios, ...kitchenScenarios];
    const selection = options.scenarios || options.templates || 'all';
    selected = selection === 'all' ? allScenarios.map(s => s.id) : selection.split(',');
    assert.ok(selected.every(id => allScenarios.some(s => s.id === id)), 'Unknown smoke scenario');
    const bunnyDiagnostics = process.env.SMOKE_BUNNY_DIAGNOSTICS === '1';
    const bunnySourceOverlay = process.env.SMOKE_BUNNY_SOURCE_OVERLAY === '1';
    const bunnyNativeOnly = process.env.SMOKE_BUNNY_NATIVE_ONLY === '1';
    validateBunnyDiagnosticSelection({ platform: options.platform, selected, diagnostics: bunnyDiagnostics, sourceOverlay: bunnySourceOverlay, nativeOnlyDiagnostics: bunnyNativeOnly });
    for (const scenario of templateScenarios.filter(s => selected.includes(s.id))) {
      const output = join(work, scenario.id);
      mkdirSync(output);
      const reason = skipReason(scenario, options.platform);
      if (reason) { results.push({ name: scenario.id, status: 'skipped', reason }); continue; }
      console.log(`[desktop-smoke] ${scenario.id}: interactive init → hutch dev → desktop interaction`);
      let diagnostic;
      let project;
      try {
        const index = catalog.templates.findIndex(t => t.id === scenario.id);
        assert.ok(index >= 0, `Published template missing: ${scenario.id}`);
        const projectName = `smoke-${scenario.id}`;
        project = join(scratch, projectName);
        const picker = { hutch, channel, cwd: scratch, index, processes: catalog.templates.map(t => t.mainProcess), id: scenario.id, label: catalog.templates[index].name,
          projectName, version: options.version, log: join(output, 'picker.log') };
        const pickerPath = join(output, 'picker-plan.json');
        writeFileSync(pickerPath, JSON.stringify(picker));
        await timePhase(`${scenario.id}.init`, () => run(python, [join(here, 'picker.py'), pickerPath], { env, cwd: scratch, log: join(output, 'init-driver.log'), timeout: 920_000 }));
        const config = readFileSync(join(project, 'hutch.config.ts'), 'utf8');
        assert.deepEqual(parseHutchPragma(config), catalog.tools);
        assert.ok(config.includes(`version: "${options.version}"`), 'Project product pin differs from release');
        const projection = JSON.parse(readFileSync(join(project, '.hutch/devkit/projection.json'), 'utf8'));
        assert.equal(projection.product.version, options.version);
        prepareSmokeTemplateRuntime({ project, output });
        if (bunnyDiagnostics || bunnyNativeOnly) {
          const sourceOverlay = bunnySourceOverlay ? applyBunnySourceOverlay({
            project, output, sourceRoot: resolve(here, '../..'), revision: process.env.GITHUB_SHA,
          }) : undefined;
          diagnostic = bunnyNativeOnly ? startBunnyNativeOnlyDiagnostics({ project, output,
            devkitRoot: join(env.HUTCH_HOME, 'releases', 'electrobun', options.version, options.platform) })
            : await startBunnyDiagnostics({ project, output });
          writeFileSync(join(output, 'diagnostic-release.json'), JSON.stringify({
            version: options.version, platform: options.platform, revision: catalog.revision,
            tools: catalog.tools, projection, harnessRevision: process.env.GITHUB_SHA,
            ...(bunnyNativeOnly ? { mode: 'native-only-after-outcome', rendererInstrumentation: false } : {}),
            ...(sourceOverlay ? { sourceOverlay } : {}),
            hutch: { path: hutch, sha256: createHash('sha256').update(readFileSync(hutch)).digest('hex') },
          }, null, 2));
        }
        const plan = { ...scenario, name: scenario.id, output, cwd: project, command: [hutch, 'dev'],
          ...(bunnyDiagnostics ? { diagnostics: true } : {}),
          ...(bunnyNativeOnly ? { nativeOnlyDiagnostics: true } : {}) };
        const planPath = join(output, 'desktop-plan.json');
        writeFileSync(planPath, JSON.stringify(plan));
        await timePhase(`${scenario.id}.build-and-desktop`, async () =>
          await runDesktopDriver(python, join(here, 'desktop.py'), planPath, { env, cwd: scratch, log: join(output, 'desktop-driver.log') }));
        const verified = verifyBuiltMacOSApp(join(project, 'build'), options.platform);
        if (verified.length) writeFileSync(join(output, 'macho-verification.json'), JSON.stringify(verified, null, 2));
        const result = JSON.parse(readFileSync(join(output, 'result.json'), 'utf8'));
        assert.equal(result.ok, true);
        results.push({ ...result, status: 'passed' });
      } catch (error) {
        const reportPath = join(output, 'result.json');
        const report = existsSync(reportPath) ? JSON.parse(readFileSync(reportPath, 'utf8')) : {};
        results.push({ ...report, name: scenario.id, status: 'failed', error: error.message });
        console.error(`[desktop-smoke] ${scenario.id}: ${error.message}`);
      } finally {
        if (diagnostic) {
          let identities;
          try {
            identities = diagnosticNativeArtifacts(join(project, 'build'), options.platform);
            writeFileSync(join(output, 'diagnostic-native-artifacts.json'), JSON.stringify(identities, null, 2));
          } catch (error) {
            writeFileSync(join(output, 'diagnostic-native-artifacts.json'), JSON.stringify({ error: error.message }, null, 2));
            throw error;
          } finally { await diagnostic.close(identities); }
        }
      }
    }
    // Build the exact tagged Kitchen sources against the published devkit. Do
    // not use this checkout's unpublished package/dist or a local runtime.
    const selectedKitchen = kitchenScenarios.filter(s => selected.includes(s.id));
    if (selectedKitchen.length) {
      const source = join(scratch, 'release-source');
      mkdirSync(source);
      const git = async args => run('git', args, { cwd: source, env, log: join(work, `git-${args[0]}.log`) });
      await git(['init']);
      await git(['remote', 'add', 'origin', 'https://github.com/blackboardsh/electrobun.git']);
      await git(['sparse-checkout', 'set', 'kitchen', 'package/scripts']);
      await git(['fetch', '--depth=1', '--filter=blob:none', 'origin', `refs/tags/v${options.version}`]);
      await git(['checkout', '--detach', 'FETCH_HEAD']);
      const kitchen = join(source, 'kitchen');
      const kitchenConfig = readFileSync(join(kitchen, 'hutch.config.ts'), 'utf8');
      assert.deepEqual(parseHutchPragma(kitchenConfig), catalog.tools);
      assert.ok(kitchenConfig.includes(`version: "${options.version}"`), 'Tagged Kitchen product pin differs from release');
      await timePhase('kitchen.install', () => run(hutch, ['run', 'install'], { cwd: kitchen, env, log: join(work, 'kitchen-install.log') }));
      await timePhase('kitchen.build', () => run(hutch, ['scripts/kitchen-matrix.ts', '--with=bun:cef', '--build-only'],
        { cwd: kitchen, env, log: join(work, 'kitchen-build.log'), timeout: 1_200_000 }));
      const verified = verifyBuiltMacOSApp(join(kitchen, 'build', 'matrix', 'bun-cef'), options.platform);
      if (verified.length) writeFileSync(join(work, 'kitchen-macho-verification.json'), JSON.stringify(verified, null, 2));
      for (const scenario of selectedKitchen) {
        const output = join(work, scenario.id);
        mkdirSync(output);
        console.log(`[desktop-smoke] ${scenario.id}`);
        try {
          const plan = kitchenDesktopPlan(scenario, { hutch, kitchen, output });
          const planPath = join(output, 'desktop-plan.json');
          writeFileSync(planPath, JSON.stringify(plan));
          await timePhase(`${scenario.id}.desktop`, async () =>
            await runDesktopDriver(python, join(here, 'desktop.py'), planPath, { cwd: scratch, env, log: join(output, 'desktop-driver.log') }));
          const result = JSON.parse(readFileSync(join(output, 'result.json'), 'utf8'));
          assert.equal(result.ok, true);
          results.push({ ...result, status: 'passed' });
        } catch (error) {
          const reportPath = join(output, 'result.json');
          const report = existsSync(reportPath) ? JSON.parse(readFileSync(reportPath, 'utf8')) : {};
          results.push({ ...report, name: scenario.id, status: 'failed', error: error.message });
          console.error(`[desktop-smoke] ${scenario.id}: ${error.message}`);
        }
      }
    }
  } catch (error) {
    preparationError = error.message;
    throw error;
  } finally {
    if (toolchainCache) {
      try { await timePhase('cache.save', () => toolchainCache.save()); }
      catch (error) { console.warn(`[desktop-smoke cache] cache save unavailable: ${error.message}`); }
    }
    for (const id of selected) {
      if (!results.some(result => result.name === id)) {
        results.push({ name: id, status: 'not-run', reason: preparationError || 'Scenario did not finish' });
      }
    }
    const report = { version: options.version, platform: options.platform, results, preparationError };
    writeFileSync(join(work, 'summary.json'), JSON.stringify(report, null, 2));
    const lines = [`# Published release desktop smoke test`, '', `Release: ${options.version}; runner: ${options.platform}`, '',
      ...(preparationError ? [`Preparation failed: ${preparationError}`, ''] : []),
      '| Scenario | Result |', '| --- | --- |', ...results.map(r => `| ${r.name} | ${r.status}${r.reason ? `: ${r.reason}` : ''} |`), '',
      'Desktop screenshots and per-template logs are in this job’s smoke artifact.'];
    writeFileSync(join(work, 'index.md'), lines.join('\n'));
    const escape = value => String(value).replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('"', '&quot;');
    writeFileSync(join(work, 'index.html'), `<!doctype html><meta charset="utf-8"><title>Release smoke screenshots</title><style>body{font:16px system-ui;margin:2rem;background:#17191e;color:#eee}img{max-width:100%;border:1px solid #777}section{margin:3rem 0}a{color:#8cc8ff}</style><h1>Electrobun ${escape(options.version)} — ${escape(options.platform)}</h1>${preparationError ? `<p>Preparation failed: ${escape(preparationError)}</p>` : ''}` + results.map(r => `<section><h2>${escape(r.name)}: ${escape(r.status)}</h2><p>${escape(r.error || r.reason || '')}</p>` + (r.screenshots || []).map(file => `<figure><a href="${escape(r.name)}/${escape(file)}"><img src="${escape(r.name)}/${escape(file)}"></a><figcaption>${escape(file)}</figcaption></figure>`).join('') + '</section>').join(''));
    if (process.env.GITHUB_STEP_SUMMARY) appendFileSync(process.env.GITHUB_STEP_SUMMARY, lines.join('\n') + '\n');
  }
  assert.ok(results.length > 0 && results.every(r => r.status === 'passed' || r.status === 'skipped'), 'Desktop smoke tests failed; see summary.json and screenshots');
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  const args = process.argv.slice(2), options = {};
  for (let i = 0; i < args.length; i += 2) {
    assert.ok(['--version', '--platform', '--output', '--templates', '--scenarios'].includes(args[i]) && args[i + 1], 'Expected --version VERSION --platform PLATFORM --output DIRECTORY [--scenarios all|IDS]');
    options[args[i].slice(2)] = args[i + 1];
  }
  await smokeRelease(options);
}
