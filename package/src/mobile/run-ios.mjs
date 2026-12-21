// Launch a local build in a persistent development simulator. Never erase it.
import { execFileSync } from 'node:child_process'
import { join, resolve } from 'node:path'
import { pathToFileURL } from 'node:url'

export function chooseDevice(devices, requested) {
  const phones = Object.entries(devices)
    .filter(([key]) => key.includes('.iOS-'))
    .sort(([a],[b]) => b.localeCompare(a, 'en', { numeric:true }))
    .flatMap(([,list]) => list)
    .filter(d => d.isAvailable !== false)
  if (requested) {
    const target = phones.find(d => d.udid === requested)
    if (!target) throw Error('ELECTROBUN_IOS_SIMULATOR must be an available iOS simulator UDID. Run xcrun simctl list devices available.')
    return target
  }
  const active = phones.filter(d => d.state === 'Booted')
  if (active.length > 1) throw Error('Multiple iOS simulators are booted. Set ELECTROBUN_IOS_SIMULATOR to a UDID.')
  const device = active[0] || phones.find(d => d.deviceTypeIdentifier?.includes('.iPhone-'))
  if (!device) throw Error('Install an iPhone Simulator runtime in Xcode.')
  return device
}

export function runIOS(path) {
  if (!path) throw Error('Supply an iOS Simulator .app')
  const app = resolve(path)
  const exec = (tool, ...args) => execFileSync(tool, args, { encoding: 'utf8', timeout: 300000 }).trim()
  const sim = (...args) => exec('xcrun', 'simctl', ...args)
  const plist = key => exec('plutil', '-extract', key, 'raw', join(app, 'Info.plist'))
  if (plist('CFBundleSupportedPlatforms.0') !== 'iPhoneSimulator')
    throw Error('Install iOS device builds on a physical device.')
  const id = plist('CFBundleIdentifier')
  const target = chooseDevice(JSON.parse(sim('list','devices','available','-j')).devices, process.env.ELECTROBUN_IOS_SIMULATOR)
  const device = target.udid
  console.log('Launching ' + id + ' on ' + target.name + ' (' + device + ')')
  sim('bootstatus',device,'-b')
  exec('open', '-a', 'Simulator', '--args', '-CurrentDeviceUDID', device)
  sim('install',device,app)
  console.log(sim('launch','--terminate-running-process',device,id))
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href)
  runIOS(process.argv[2])
