import { execFileSync } from 'node:child_process'
import { cpSync, existsSync, mkdirSync, mkdtempSync, readdirSync, renameSync, rmSync, writeFileSync } from 'node:fs'
import { join,resolve } from 'node:path'
import { buildAndroid } from './native/build.mjs'
import { homedir } from 'node:os'
import { fileURLToPath } from 'node:url'

const xml = s => s.replaceAll('&', '&amp;').replaceAll('"', '&quot;').replaceAll('<', '&lt;')

export function androidRelease(env = process.env) {
  for (const key of ['BUNDLETOOL_JAR','ANDROID_KEYSTORE','ANDROID_KEY_ALIAS','ANDROID_KEY_PASSWORD','ANDROID_STORE_PASSWORD'])
    if (!env[key]) throw Error('Android release builds require ' + key)
  const alias = env.ANDROID_KEY_ALIAS
  if (alias.startsWith('-')) throw Error('Invalid Android signing alias')
  return {
    jar: resolve(env.BUNDLETOOL_JAR),
    sign: ['-keystore', resolve(env.ANDROID_KEYSTORE), '-storepass:env','ANDROID_STORE_PASSWORD',
      '-keypass:env','ANDROID_KEY_PASSWORD','-signedjar','signed.aab','app.aab', alias],
  }
}

export async function build({ name, identifier, version, assets, out, release, native, number = 1, mobile = {} }) {
  const api = release ? 36 : 35
  const signing = release && androidRelease()
  if (release && !mobile.icon) throw Error('Set build.mobile.icon to a PNG file')
  if (!/^[a-zA-Z]\w*(?:\.[a-zA-Z]\w*)+$/.test(identifier))
    throw Error('Android identifiers require at least two Java package components without hyphens')
  const sdk = process.env.ANDROID_HOME || process.env.ANDROID_SDK_ROOT
  if (!sdk) throw Error('Set ANDROID_HOME to your Android SDK with platform ' + api + ' and matching build tools')
  const tools = join(sdk, 'build-tools')
  const latest = readdirSync(tools).filter(x => /^\d+\.\d+\.\d+$/.test(x) && parseInt(x) >= api)
    .sort((a,b) => a.localeCompare(b, 'en', { numeric: true })).pop()
  const platform = join(sdk, 'platforms', 'android-'+api, 'android.jar')
  if (!latest || !existsSync(platform)) throw Error('Install Android SDK platform ' + api + ' and matching build tools')
  const work = mkdtempSync(join(out, '.android-'))
  const tool = name => join(tools, latest, name)
  const run = (file, ...args) => execFileSync(file, args, { cwd: work, stdio: 'inherit' })
  const key = join(homedir(), '.android', 'debug.keystore')
  try {
    writeFileSync(join(work, 'AndroidManifest.xml'), `<manifest xmlns:android="http://schemas.android.com/apk/res/android"
 package="${identifier}" android:versionCode="${number}" android:versionName="${xml(version)}">
 <uses-sdk android:minSdkVersion="26" android:targetSdkVersion="${api}"/>
 <uses-permission android:name="android.permission.INTERNET"/>
 <application ${mobile.icon ? 'android:icon="@drawable/app_icon"' : ''} android:usesCleartextTraffic="false" android:label="${xml(name)}" android:allowBackup="false" android:theme="@android:style/Theme.Material.Light.NoActionBar">
  <activity android:windowSoftInputMode="adjustResize" android:name="dev.electrobun.mobile.MainActivity" android:exported="true">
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
    const libraries = native ? buildAndroid(native, work) : []
    const resources = []
    if (mobile.icon) {
      const image = join(work,'res/drawable-nodpi/app_icon.png')
      mkdirSync(join(work,'res/drawable-nodpi'),{recursive:true})
      cpSync(resolve(mobile.icon),image)
      run(tool('aapt2'),'compile','--dir','res','-o','resources.zip')
      resources.push('resources.zip')
    }
    const link = ['link','--manifest','AndroidManifest.xml','-I',platform,'-A',assets,...resources]
    if (release) {
      run(tool('aapt2'),...link,'--proto-format','-o','compiled.zip')
      run('unzip','-q','compiled.zip','-d','base')
      mkdirSync(join(work,'base/manifest'))
      mkdirSync(join(work,'base/dex'))
      renameSync(join(work,'base/AndroidManifest.xml'),join(work,'base/manifest/AndroidManifest.xml'))
      renameSync(join(work,'classes.dex'),join(work,'base/dex/classes.dex'))
      if (libraries.length) renameSync(join(work,'lib'),join(work,'base/lib'))
      execFileSync('zip',['-qr','../base.zip','.'],{cwd:join(work,'base')})
      run('java','-jar',signing.jar,'build-bundle','--modules=base.zip','--output=app.aab')
      run('jarsigner',...signing.sign)
      run('jarsigner','-verify','signed.aab')
      run('java','-jar',signing.jar,'validate','--bundle=signed.aab')
      const aab = join(out,identifier+'.aab')
      renameSync(join(work,'signed.aab'),aab)
      console.log('Built',aab)
      return
    }
    run(tool('aapt2'), ...link, '-o', 'app.apk')
    run('zip', '-q', 'app.apk', 'classes.dex', ...libraries)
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
