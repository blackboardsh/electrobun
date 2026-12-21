import test from 'node:test'
import assert from 'node:assert/strict'
import { chooseDevice } from './run-ios.mjs'
const phone = (udid, state = 'Shutdown') => ({ udid, state, deviceTypeIdentifier:'com.apple.CoreSimulator.SimDeviceType.iPhone-16' })
const runtimes = { 'test.iOS-18-2': [phone('a')], 'test.iOS-26-0': [phone('b')], 'test.watchOS-26-1': [phone('watch')] }
test('prefers latest iPhone unless an iOS device is booted or specifically requested', () => {
  assert.equal(chooseDevice(runtimes).udid,'b')
  const running = { ...runtimes, 'test.iOS-18-2': [phone('a','Booted')] }
  assert.equal(chooseDevice(running).udid,'a')
  assert.equal(chooseDevice(running,'b').udid,'b')
  assert.throws(() => chooseDevice(running,'watch'), /UDID/)
  assert.throws(() => chooseDevice({}), /Install/)
  assert.throws(() => chooseDevice({ 'test.iOS-18': [phone('a','Booted'),phone('b','Booted')] }), /Multiple/)
})
