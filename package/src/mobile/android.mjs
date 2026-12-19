import { execFileSync } from 'node:child_process'
import { existsSync, mkdirSync, mkdtempSync, readdirSync, renameSync, rmSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { homedir } from 'node:os'
import { fileURLToPath } from 'node:url'

const xml = s => s.replaceAll('&', '&amp;').replaceAll('"', '&quot;').replaceAll('<', '&lt;')

export async function build({ name, identifier, version, assets, out }) {
  if (!/^[a-zA-Z]\w*(?:\.[a-zA-Z]\w*)+$/.test(identifier))
    throw Error('Android identifiers require at least two Java package components without hyphens')
  const sdk = process.env.ANDROID_HOME || process.env.ANDROID_SDK_ROOT
  if (!sdk) throw Error('Set ANDROID_HOME to your Android SDK with platform 35 and build tools 35+')
  const tools = join(sdk, 'build-tools')
  const latest = readdirSync(tools).filter(x => /^\d+\.\d+\.\d+$/.test(x) && parseInt(x) >= 35)
    .sort((a,b) => a.localeCompare(b, 'en', { numeric: true })).pop()
  const platform = join(sdk, 'platforms', 'android-35', 'android.jar')
  if (!latest || !existsSync(platform)) throw Error('Install Android SDK platform 35 and build tools 35+')
  const work = mkdtempSync(join(out, '.android-'))
  const tool = name => join(tools, latest, name)
  const run = (file, ...args) => execFileSync(file, args, { cwd: work, stdio: 'inherit' })
  const key = join(homedir(), '.android', 'debug.keystore')
  try {
    writeFileSync(join(work, 'AndroidManifest.xml'), `<manifest xmlns:android="http://schemas.android.com/apk/res/android"
 package="${identifier}" android:versionCode="1" android:versionName="${xml(version)}">
 <uses-sdk android:minSdkVersion="26" android:targetSdkVersion="35"/>
 <application android:label="${xml(name)}" android:allowBackup="false" android:theme="@android:style/Theme.Material.Light.NoActionBar">
  <activity android:name="dev.electrobun.mobile.MainActivity" android:exported="true">
   <intent-filter>
    <action android:name="android.intent.action.MAIN"/>
    <category android:name="android.intent.category.LAUNCHER"/>
   </intent-filter>
  </activity>
 </application>
</manifest>`)
    run('javac', '-source', '8', '-target', '8', '-bootclasspath', platform, '-d', '.', fileURLToPath(new URL('android/MainActivity.java', import.meta.url)))
    const classes = 'dev/electrobun/mobile'
    run(tool('d8'), '--lib', platform, '--min-api', '26', '--output', '.',
      ...readdirSync(join(work, classes)).filter(x => x.endsWith('.class')).map(x => join(classes, x)))
    run(tool('aapt2'), 'link', '--manifest', 'AndroidManifest.xml', '-I', platform, '-A', assets, '-o', 'app.apk')
    run('zip', '-q', 'app.apk', 'classes.dex')
    run(tool('zipalign'), '4', 'app.apk', 'aligned.apk')
    if (!existsSync(key)) {
      mkdirSync(join(homedir(), '.android'), { recursive: true })
      run('keytool', '-genkeypair', '-alias', 'androiddebugkey', '-keyalg', 'RSA', '-keysize', '2048',
        '-validity', '10000', '-keystore', key, '-storepass', 'android', '-keypass', 'android', '-dname', 'CN=Android Debug,O=Android,C=US')
    }
    run(tool('apksigner'), 'sign', '--ks', key, '--ks-key-alias', 'androiddebugkey', '--ks-pass', 'pass:android',
      '--key-pass', 'pass:android', '--out', 'signed.apk', 'aligned.apk')
    run(tool('apksigner'), 'verify', '--verbose', 'signed.apk')
    const apk = join(out, identifier + '.apk')
    renameSync(join(work, 'signed.apk'), apk)
    console.log('Built ' + apk)
  } finally {
    rmSync(work, { recursive: true, force: true })
  }
}
