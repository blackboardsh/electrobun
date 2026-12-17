// Exercise both directions through a real, bundled system webview.
import { window, onReady, BrowserView, RpcMethod, RpcResult, SparkRPC, quit } from "electrobun"
let view!: BrowserView
let rpc!: SparkRPC
let checks = 0

export function start(): void {
  window("Spark RPC")
  onReady("ready")
}

export function ready(): void {
  view = new BrowserView(0, "views://mainview/rpc.html", "page")
  rpc = new SparkRPC(view)
  rpc.handle(new RpcMethod<i32, i32>("double"), double)
  rpc.handle(new RpcMethod<string, string>("denied"), denied)
}

function double(value: i32): RpcResult<i32> {
  return new RpcResult<i32>(value * 2)
}
function denied(value: string): RpcResult<string> {
  return new RpcResult<string>("", "denied")
}
export function page(id: i32): void {
  if (rpc.dispatch(id)) return
  const event = BrowserView.eventName(id)
  if (event == "message" && BrowserView.eventDetail(id) == "page-passed") done(1)
  if (event != "dom-ready") return
  rpc.request(new RpcMethod<string,string>("echo"), "東京\n:⚡", echo)
  rpc.request(new RpcMethod<bool,bool>("invert"), true, inverted)
  rpc.request(new RpcMethod<i32,i32>("noSuchMethod"), 0, missing)
  rpc.request(new RpcMethod<bool,bool>("wrongType"), true, invalid)
  rpc.request(new RpcMethod<bool,bool>("never"), true, expired, 150)
}
function echo(r: RpcResult<string>): void {
  if (!r.ok || r.value != "東京\n:⚡") unreachable()
  done(2)
}
function inverted(r: RpcResult<bool>): void {
  if (!r.ok || r.value) unreachable()
  done(4)
}
function missing(r: RpcResult<i32>): void {
  if (r.error != "unknown-method") unreachable()
  done(8)
}
function invalid(r: RpcResult<bool>): void {
  if (r.error != "invalid-value") unreachable()
  done(16)
}
function expired(r: RpcResult<bool>): void {
  if (r.error != "timeout") unreachable()
  done(32)
}
function done(bit: i32): void {
  if (checks & bit) unreachable()
  checks |= bit
  if (checks == 63) {
    rpc.dispose()
    quit()
  }
}
