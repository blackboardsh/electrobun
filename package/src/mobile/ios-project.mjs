// Generate a relocatable Xcode project with no third-party dependencies or shell phases.
import { cpSync, mkdirSync, writeFileSync, existsSync, copyFileSync, rmSync, renameSync } from 'node:fs'
import { join, resolve } from 'node:path'
import { execFileSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'

const host = fileURLToPath(new URL('ios/AppDelegate.m', import.meta.url))
function project({ identifier, icon, native, privacy, entitlements }) {
  const refs = [
    ['AppDelegate.m','sourcecode.c.objc','source'],
    ['www','folder','resource'],
    ['Info.plist','text.plist.xml','plist'],
  ]
  if (icon) refs.push(['Assets.xcassets','folder.assetcatalog','resource'])
  if (privacy) refs.push(['PrivacyInfo.xcprivacy','text.xml','resource'])
  // Xcode links libApp.a as -lApp. Keep PROJECT_DIR on its search path.
  if (native) refs.push(['libApp.a','archive.ar','link'])
  const names = new Map()
  const id = key => {
    if (!names.has(key)) names.set(key, (names.size+1).toString(16).padStart(24,'0').toUpperCase())
    return names.get(key)
  }
  const files = refs.map(([file,type,phase]) => `
    ${id(file)} = {isa = PBXFileReference; lastKnownFileType = ${type}; path = "${file}"; sourceTree = "<group>";};
    ${phase === 'plist' ? '' : id(file+'Build') + ' = {isa = PBXBuildFile; fileRef = ' + id(file) + ';};'}`).join('')
  const phases = [['source','Sources'],['resource','Resources'],['link','Frameworks']]
  const phaseIds = phases.map(([name,type]) => `
    ${id(name)} = {isa = PBX${type}BuildPhase; buildActionMask = 2147483647; files = (${refs.filter(r => r[2] === name).map(([file]) => id(file+'Build')+',').join('')}); runOnlyForDeploymentPostprocessing = 0;};`).join('')
  return `// !$*UTF8*$!
{ archiveVersion = 1; classes = {}; objectVersion = 56; objects = {
    ${files}
    ${phaseIds}
    ${id('product')} = {isa = PBXFileReference; explicitFileType = wrapper.application; path = Spark.app; sourceTree = BUILT_PRODUCTS_DIR;};
    ${id('products')} = {isa = PBXGroup; children = (${id('product')},); name = Products; sourceTree = "<group>";};
    ${id('main')} = {isa = PBXGroup; children = (${refs.map(([file])=>id(file)).join(',')},${id('products')},); sourceTree = "<group>";};
    ${id('app')} = {isa = PBXNativeTarget; buildConfigurationList = ${id('ac')}; buildPhases = (${phases.map(([name])=>id(name)).join(',')},); buildRules = (); dependencies = (); name = Spark; productName = Spark; productReference = ${id('product')}; productType = "com.apple.product-type.application";};
    ${id('project')} = {isa = PBXProject; buildConfigurationList = ${id('pc')}; compatibilityVersion = "Xcode 14.0"; developmentRegion = en; knownRegions = (en, Base,); mainGroup = ${id('main')}; productRefGroup = ${id('products')}; projectDirPath = ""; projectRoot = ""; targets = (${id('app')},);};
    ${id('pc')} = {isa = XCConfigurationList; buildConfigurations = (${id('pcRelease')},); defaultConfigurationName = Release; defaultConfigurationIsVisible = 0;};
    ${id('ac')} = {isa = XCConfigurationList; buildConfigurations = (${id('acRelease')},); defaultConfigurationName = Release; defaultConfigurationIsVisible = 0;};
    ${id('pcRelease')} = {isa = XCBuildConfiguration; name = Release; buildSettings = {
      SDKROOT = iphoneos; IPHONEOS_DEPLOYMENT_TARGET = 15.0; CLANG_ENABLE_OBJC_ARC = YES; CLANG_ENABLE_MODULES = YES; DEBUG_INFORMATION_FORMAT = "dwarf-with-dsym";
    };};
    ${id('acRelease')} = {isa = XCBuildConfiguration; name = Release; buildSettings = {
      PRODUCT_NAME = Spark; PRODUCT_BUNDLE_IDENTIFIER = "${identifier}"; INFOPLIST_FILE = Info.plist; INFOPLIST_EXPAND_BUILD_SETTINGS = YES;
      TARGETED_DEVICE_FAMILY = "1,2"; CODE_SIGN_STYLE = Automatic; SKIP_INSTALL = NO;
      OTHER_LDFLAGS = ("-framework", UIKit, "-framework", WebKit, "-framework", Foundation, "-framework", CoreGraphics,);
      ${icon ? 'ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;' : ''}
      ${native ? 'GCC_PREPROCESSOR_DEFINITIONS = ("ELECTROBUN_NATIVE=1",); LIBRARY_SEARCH_PATHS = ("$(inherited)", "$(PROJECT_DIR)",);' : ''}
      ${entitlements ? 'CODE_SIGN_ENTITLEMENTS = App.entitlements;' : ''}
    };};
  }; rootObject = ${id('project')}; }
`
}

export function generateProject(dir, options, plist, archiveLibrary) {
  const { mobile = {}, identifier, assets } = options
  if (!/^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$/.test(identifier)) throw Error('Invalid bundle identifier')
  const path = join(dir, 'Spark.xcodeproj')
  mkdirSync(path, {recursive:true})
  cpSync(assets, join(dir,'www'), {recursive:true})
  copyFileSync(host, join(dir,'AppDelegate.m'))
  if (archiveLibrary && archiveLibrary !== join(dir,'libApp.a')) copyFileSync(archiveLibrary, join(dir,'libApp.a'))
  if (mobile.entitlements) copyFileSync(resolve(mobile.entitlements), join(dir,'App.entitlements'))
  if (mobile.privacyManifest) copyFileSync(resolve(mobile.privacyManifest), join(dir,'PrivacyInfo.xcprivacy'))
  if (mobile.icon) {
    const catalog = join(dir,'Assets.xcassets')
    const set = join(catalog,'AppIcon.appiconset')
    mkdirSync(set,{recursive:true})
    const info = {version:1,author:'xcode'}
    writeFileSync(join(catalog,'Contents.json'), JSON.stringify({info}))
    writeFileSync(join(set,'Contents.json'), JSON.stringify({info,images:[{filename:'Icon.png',idiom:'universal',platform:'ios',size:'1024x1024'}]}))
    copyFileSync(resolve(mobile.icon),join(set,'Icon.png'))
  }
  writeFileSync(join(dir,'Info.plist'),plist)
  writeFileSync(join(path,'project.pbxproj'), project({ identifier, icon:mobile.icon, native:archiveLibrary, privacy:mobile.privacyManifest, entitlements:mobile.entitlements }))
  return path
}

export function deviceCommands(dir, options, env = process.env) {
  const {release,upload,out,identifier} = options
  const team = env.APPLE_TEAM_ID
  if (team && !/^[A-Z0-9]{10}$/.test(team)) throw Error('Invalid APPLE_TEAM_ID')
  if (release && !team) throw Error('Set APPLE_TEAM_ID for release signing')
  if (release && !options.mobile?.icon) throw Error('Set build.mobile.icon to an opaque 1024 x 1024 PNG')
  if (upload && !release) throw Error('TestFlight requires a release archive')
  const archive = join(out,identifier+'.xcarchive')
  const auth = team ? ['-allowProvisioningUpdates'] : []
  if (team && env.APP_STORE_CONNECT_API_KEY_PATH) {
    if (!env.APP_STORE_CONNECT_KEY_ID || !env.APP_STORE_CONNECT_ISSUER_ID) throw Error('Set App Store Connect key ID and issuer ID')
    auth.push('-authenticationKeyPath',resolve(env.APP_STORE_CONNECT_API_KEY_PATH),'-authenticationKeyID',env.APP_STORE_CONNECT_KEY_ID,'-authenticationKeyIssuerID',env.APP_STORE_CONNECT_ISSUER_ID)
  }
  const compile = ['-project',join(dir,'Spark.xcodeproj'),'-scheme','Spark','-configuration','Release','-destination','generic/platform=iOS','-derivedDataPath',join(dir,'DerivedData'),...auth,
    team ? 'DEVELOPMENT_TEAM='+team : 'CODE_SIGNING_ALLOWED=NO',
    ...(release ? ['archive','-archivePath',archive] : ['build'])]
  const exports = release ? ['export',...(upload?['upload']:[])].map(destination => ({
    plist: { method:'app-store-connect', signingStyle:'automatic', teamID:team, destination, manageAppVersionAndBuildNumber:false },
    args: ['-exportArchive','-archivePath',archive,'-exportOptionsPlist',join(dir,destination+'.plist'),'-exportPath',join(out,destination),...auth],
  })) : []
  return {compile,exports}
}

export function buildDevice(dir, options, plist, lib) {
  const commands = deviceCommands(dir,options)
  generateProject(dir,options,plist,lib)
  const run = args => execFileSync('xcodebuild',args,{stdio:'inherit'})
  run(commands.compile)
  if (!options.release) {
    const result = join(options.out,options.identifier+'.app')
    const built = join(dir,'DerivedData/Build/Products/Release-iphoneos/Spark.app')
    if (!existsSync(join(built,'Spark'))) throw Error('Xcode did not produce the application executable')
    rmSync(result,{force:true,recursive:true})
    renameSync(built,result)
    console.log('Built', result, process.env.APPLE_TEAM_ID ? '(development signed)' : '(unsigned, compile check only)')
  }
  for (const {plist:settings,args} of commands.exports) {
    const dest = args[args.indexOf('-exportOptionsPlist')+1]
    execFileSync('plutil',['-convert','xml1','-o',dest,'-'],{input:JSON.stringify(settings)})
    run(args)
  }
}
