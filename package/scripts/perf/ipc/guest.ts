// Compiled by the devkit's Spark compiler. The runner substitutes an ephemeral
// loopback URL before compilation. Reporting happens after the timed sections.
import {
  window, onReady, BrowserView, RpcMethod, RpcResult, SparkRPC,
  httpRequest, httpRelease, httpStatus, quit,
} from "electrobun"

let rpc!: SparkRPC

export function start(): void {
  window("Spark IPC benchmark")
  onReady("ready")
}

export function ready(): void {
  const view = new BrowserView(0, "views://mainview/index.html", "page")
  rpc = new SparkRPC(view)
  rpc.handle(new RpcMethod<i32, i32>("ack"), ack)
}

function ack(value: i32): RpcResult<i32> {
  return new RpcResult<i32>(value + 1)
}

export function page(id: i32): void {
  if (rpc.dispatch(id) || BrowserView.eventName(id) != "message") return
  const data = BrowserView.eventDetail(id)
  if (!httpRequest("POST", "__REPORT_URL__", "reported", data)) unreachable()
}

export function reported(id: i32): void {
  const status = httpStatus(id)
  httpRelease(id)
  if (status != 200) unreachable()
  quit()
}
