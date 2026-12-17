import { Session, window, onReady, quit } from "electrobun"

// No network requests. Both partitions are dedicated to the Kitchen checks.
const profile = Session.fromPartition("persist:spark-kitchen-check")
const other = Session.fromPartition("persist:spark-kitchen-empty")
const url = "https://kitchen.example.test/"
const filter = '{"url":"https://kitchen.example.test/"}'
// WebView2 closes its temporary controller after each offline operation.
// Test an explicitly persistent cookie across those separate lifetimes.
const cookie = '{"url":"https://kitchen.example.test/","domain":"kitchen.example.test","path":"/","name":"kitchen","value":"fixture-token","secure":true,"expirationDate":2051222400}'
let pending = 0
function queue(id: i32): void {
  if (!id) unreachable()
  pending = id
}
function verify(id: i32): void {
  if (id != pending || !Session.succeeded(id)) unreachable()
}
export function start(): void {
  window("Spark · Sessions")
  onReady("ready")
}
export function ready(): void {
  if (!Session.available()) unreachable()
  if (Session.fromPartition("../invalid").clearCookies("invalid") != 0) unreachable()
  if (profile.clearStorageData("[]", "invalid") != 0) unreachable()
  queue(profile.clearCookies("cleared"))
}
export function invalid(id: i32): void { unreachable() }
export function cleared(id: i32): void {
  verify(id)
  queue(profile.setCookie(cookie, "saved"))
}
export function saved(id: i32): void {
  verify(id)
  queue(profile.getCookies(filter, "read"))
}
export function read(id: i32): void {
  verify(id)
  const json = Session.cookiesJson(id)
  if (!json || !json.includes("fixture-token")) unreachable()
  queue(other.getCookies(filter, "isolated"))
}
export function isolated(id: i32): void {
  verify(id)
  const json = Session.cookiesJson(id)
  if (!json || json.includes("fixture-token")) unreachable()
  queue(profile.removeCookie(url, "kitchen", "removed"))
}
export function removed(id: i32): void {
  verify(id)
  queue(profile.getCookies(filter, "done"))
}
export function done(id: i32): void {
  verify(id)
  const json = Session.cookiesJson(id)
  if (!json || json.includes("fixture-token")) unreachable()
  quit()
}
