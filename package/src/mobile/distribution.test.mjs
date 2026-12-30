import test from 'node:test'
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync, mkdirSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { tmpdir } from 'node:os'
import { deviceCommands, generateProject } from './ios-project.mjs'
import { infoPlist } from './ios.mjs'
import { androidRelease } from './android.mjs'

const dev = {name:'A & B',identifier:'io.test.mobile',version:'1.2.3-beta.1',number:42,out:'/tmp/project build',device:true}
const stable = {...dev, device:false, release:true, mobile:{icon:'icon.png'}}
const env = {APPLE_TEAM_ID:'123ABC123A'}
test('physical compilation does not invoke TestFlight or request provisioning without a team', () => {
  const {compile,exports} = deviceCommands('.',dev,{})
  assert.deepEqual(exports,[])
  assert(compile.includes('generic/platform=iOS') && compile.includes('CODE_SIGNING_ALLOWED=NO'))
  assert(!compile.includes('-allowProvisioningUpdates'))
  assert(deviceCommands('.',dev,env).compile.includes('DEVELOPMENT_TEAM=123ABC123A'))
  assert.throws(()=>deviceCommands('.', {...dev,upload:true}, env),/release archive/)
})
test('release export requires a team and icon, upload is opt-in', () => {
  assert.throws(()=>deviceCommands('.',stable,{}),/TEAM_ID/)
  assert.throws(()=>deviceCommands('.', {...stable,mobile:{}},env),/icon/)
  const archive = deviceCommands('.',stable,env)
  assert(archive.compile.includes('archive'))
  assert.deepEqual(archive.exports.map(x=>x.plist.destination),['export'])
  const upload = deviceCommands('.',{...stable,upload:true},env)
  assert.deepEqual(upload.exports.map(x=>x.plist.destination),['export','upload'])
  assert.equal(upload.exports[1].plist.method,'app-store-connect')
})
test('generated iPhone and iPad project contains the payload and optional native library', t => {
  const dir = mkdtempSync(join(tmpdir(),'Spark project '))
  t.after(()=>rmSync(dir,{recursive:true,force:true}))
  const assets = join(dir,'assets')
  mkdirSync(assets)
  writeFileSync(join(assets,'index.html'),'sample')
  const archive = join(dir,'native-build.a')
  writeFileSync(archive,'native')
  assert.throws(()=>infoPlist({...dev,name:'$(HOME)'}), /build setting/)
  const plist = infoPlist(dev)
  assert(!plist.includes('Simulator'))
  assert(!plist.includes('UIDeviceFamily'), 'Xcode supplies device families for archives')
  assert.match(infoPlist({...dev,device:false}), /UIDeviceFamily<\/key><array><integer>1<\/integer><integer>2<\/integer>/)
  const orientations = plist.split('UISupportedInterfaceOrientations~ipad</key>')[1].split('</array>')[0]
  for (const suffix of ['Portrait','PortraitUpsideDown','LandscapeLeft','LandscapeRight'])
    assert.ok(orientations.includes('UIInterfaceOrientation'+suffix+'</string>'))
  assert(plist.includes('A &amp; B') && plist.includes('<string>42</string>'))
  for (const native of [false,true]) {
    const path = join(generateProject(dir,{...dev,assets},plist,native && archive),'project.pbxproj')
    const project = readFileSync(path,'utf8')
    assert(project.includes('TARGETED_DEVICE_FAMILY = "1,2";'))
    assert(project.includes('INFOPLIST_EXPAND_BUILD_SETTINGS = YES'))
    assert.equal(project.includes('ELECTROBUN_NATIVE=1'),native)
    assert.equal(project.includes('libApp.a'),native)
    assert.equal(project.includes('LIBRARY_SEARCH_PATHS = ("$(inherited)", "$(PROJECT_DIR)",)'),native)
    if (native) assert.equal(readFileSync(join(dir,'libApp.a'),'utf8'),'native')
    assert.equal(readFileSync(join(dir,'www/index.html'),'utf8'),'sample')
    if (process.platform === 'darwin') execFileSync('plutil',['-lint',path,join(dir,'Info.plist')])
  }
})
test('Android release signing requires explicit keys and never places passwords in arguments', () => {
  assert.throws(()=>androidRelease({}), /BUNDLETOOL_JAR/)
  const {sign} = androidRelease({ BUNDLETOOL_JAR:'test.jar', ANDROID_KEYSTORE:'release.jks', ANDROID_KEY_ALIAS:'release', ANDROID_KEY_PASSWORD:'fake-password', ANDROID_STORE_PASSWORD:'secret' })
  assert(!sign.includes('secret') && !sign.includes('fake-password'))
  assert(sign.includes('-storepass:env') && sign.includes('-keypass:env'))
})
