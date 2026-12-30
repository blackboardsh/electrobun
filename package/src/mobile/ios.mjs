// Spark simulator apps contain a native UIKit host and the same local page as Android.
import { buildDevice } from './ios-project.mjs';
import { buildIOS } from './native/build.mjs';
import { spawnSync } from 'node:child_process';
import { access, cp, mkdir, mkdtemp, rename, rm, writeFile } from 'node:fs/promises';
import { arch, platform } from 'node:process';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

function xcrun(...args) {
  const result = spawnSync('xcrun', ['--sdk', 'iphonesimulator', ...args], { encoding: 'utf8' });
  if (result.error || result.status !== 0) throw new Error(
    (args[0] === 'clang' ? 'Compiling iOS simulator host failed.\n' : 'Spark iOS simulator builds require full Xcode. Set DEVELOPER_DIR to its Contents/Developer directory.\n')
      + (result.error?.message || result.stderr || 'xcrun failed'));
  return result.stdout.trim();
}

export function infoPlist({ name, version, identifier, device, release: distribution, number = 1 }) {
  if (typeof identifier !== 'string' || !/^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$/.test(identifier))
    throw new Error('Use a reverse-DNS app.identifier with alphanumeric characters and hyphens for iOS');
  if (typeof name !== 'string' || !name.trim() || /[\0-\x1f]/.test(name))
    throw new Error('Expected a nonempty app.name for iOS');
  if ((device || distribution) && /\$[({]/.test(name))
    throw new Error('iOS display names cannot contain Xcode build setting references');
  const display = name.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');
  const release = /^(\d+(?:\.\d+){0,2})(?:[-+][\w.+-]+)?$/.exec(version);
  if (!release) throw new Error('Use a numeric app.version such as 1.2.3 for iOS');
  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>${identifier}</string>
  <key>CFBundleName</key><string>${display}</string>
  <key>CFBundleDisplayName</key><string>${display}</string>
  <key>CFBundleExecutable</key><string>Spark</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleShortVersionString</key><string>${release[1]}</string>
  <key>CFBundleVersion</key><string>${number}</string>
  <key>LSRequiresIPhoneOS</key><true/>
  ${device || distribution ? '' : `<key>CFBundleSupportedPlatforms</key><array><string>iPhoneSimulator</string></array>
  <key>MinimumOSVersion</key><string>15.0</string>
  <key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>`}
  <key>UISupportedInterfaceOrientations~ipad</key><array>
    <string>UIInterfaceOrientationPortrait</string>
    <string>UIInterfaceOrientationPortraitUpsideDown</string>
    <string>UIInterfaceOrientationLandscapeLeft</string>
    <string>UIInterfaceOrientationLandscapeRight</string>
  </array>
  <key>UILaunchScreen</key><dict/>
  <key>UIApplicationSceneManifest</key><dict>
    <key>UIApplicationSupportsMultipleScenes</key><false/>
    <key>UISceneConfigurations</key><dict>
      <key>UIWindowSceneSessionRoleApplication</key><array><dict>
        <key>UISceneConfigurationName</key><string>Default</string>
        <key>UISceneDelegateClassName</key><string>SparkSceneDelegate</string>
      </dict></array>
    </dict>
  </dict>
</dict></plist>
`;
}

export async function build(options) {
  const { identifier, assets, out } = options;
  const plist = infoPlist(options);
  if (platform !== 'darwin') throw new Error('Spark iOS simulator builds require macOS and Xcode');
  if (options.device || options.release) {
    const dir = await mkdtemp(join(out, '.iphone-'));
    try {
      const lib = options.native && buildIOS(options.native, dir, {cpu:'arm64', simulator:false});
      return buildDevice(dir, options, plist, lib);
    } finally {
      await rm(dir, {recursive:true, force:true});
    }
  }
  const sdk = xcrun('--show-sdk-path');
  const cpu = arch === 'x64' ? 'x86_64' : 'arm64';
  const source = fileURLToPath(new URL('ios/AppDelegate.m', import.meta.url));
  await access(join(assets, 'index.html'));
  await mkdir(out, { recursive: true });
  const bundle = join(out, identifier + '.app');
  const staging = await mkdtemp(join(out, '.ios-'));
  try {
    await cp(assets, join(staging, 'www'), { recursive: true });
    await writeFile(join(staging, 'Info.plist'), plist);
    const library = options.native && buildIOS(options.native, staging, {cpu, simulator:true});
    xcrun('clang', '-isysroot', sdk, '-target', cpu + '-apple-ios15.0-simulator',
      '-fobjc-arc', '-Os', '-framework', 'Foundation', '-framework', 'UIKit',
      '-framework', 'CoreGraphics', '-framework', 'WebKit', source, ...(library ? ['-DELECTROBUN_NATIVE=1',library] : []), '-o', join(staging, 'Spark'));
    if (library) await rm(library);
    await rm(bundle, { recursive: true, force: true });
    await rename(staging, bundle);
    return bundle;
  } finally {
    await rm(staging, { recursive: true, force: true });
  }
}
