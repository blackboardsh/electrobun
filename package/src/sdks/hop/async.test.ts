// Compile this file with asc and call each test export from a Wasm runner.
import { AsyncOperation, AsyncReceiver, AsyncScheduler, AsyncScope, AsyncStatus, Timer, TimerReceiver } from "./async"

class Result extends AsyncReceiver<string> {
  messages: string[] = []
  resolved(value: string): void { this.messages.push(value) }
  rejected(error: string): void { this.messages.push(error) }
  aborted(reason: AsyncStatus): void { this.messages.push(reason.toString()) }
}

class Counter extends TimerReceiver {
  count: i32 = 0
  tick(timer: Timer): void {
    if (++this.count == 2) timer.cancel()
  }
}

export function testSettleOnce(): void {
  const clock = new AsyncScheduler(500)
  const scope = new AsyncScope(clock)
  const receiver = new Result()
  const a = scope.request<string>(receiver, 100)
  const b = scope.request<string>(receiver)
  assert(a.deadline == 600 && b.deadline == -1 && scope.pending == 2)
  assert(a.resolve("done") && !a.resolve("again") && !a.cancel())
  assert(b.reject("failed") && !b.resolve("late"))
  assert(clock.nextDelay() == -1 && scope.pending == 0)
  clock.advance(600)
  assert(receiver.messages.join(":") == "done:failed")
}

export function testDeadline(): void {
  const clock = new AsyncScheduler(4000000000)
  const scope = new AsyncScope(clock)
  const receiver = new Result()
  const a = scope.request<string>(receiver, 100)
  const b = scope.request<string>(receiver, 0)
  assert(!b.resolve("late") && b.status == AsyncStatus.TimedOut)
  clock.advance(3999999999)
  assert(clock.nextDelay() == 100 && clock.nextDelay(4000000050) == 50)
  clock.advance(4000000100)
  assert(a.status == AsyncStatus.TimedOut && !a.reject("late"))
  assert(receiver.messages.length == 2 && !scope.pending)
}

export function testLifecycle(): void {
  const clock = new AsyncScheduler()
  const scope = new AsyncScope(clock)
  const receiver = new Result()
  const counter = new Counter()
  const a = scope.request<string>(receiver)
  scope.timeout(counter, 0)
  scope.cancelAll()
  assert(a.status == AsyncStatus.Cancelled && !a.cancel() && !scope.disposed)
  const b = scope.request<string>(receiver, 10)
  scope.interval(counter, 1)
  scope.dispose()
  scope.dispose()
  assert(b.status == AsyncStatus.Disposed && !b.resolve("stale"))
  assert(!scope.request<string>(receiver).active && !scope.timeout(counter, 0).active)
  clock.advance(10)
  assert(!scope.pending && !counter.count && !clock.scheduled && receiver.messages.length == 3)
}

class Reentry extends TimerReceiver {
  sibling: Timer | null = null
  constructor(private scope: AsyncScope, private counter: Counter) { super() }
  tick(timer: Timer): void {
    assert(timer.status == AsyncStatus.Completed)
    assert(this.sibling!.cancel())
    this.scope.timeout(this.counter, 0)
    this.scope.scheduler.advance(1000)
  }
}

export function testDispatchOrder(): void {
  const clock = new AsyncScheduler()
  const scope = new AsyncScope(clock)
  const counter = new Counter()
  const first = new Reentry(scope, counter)
  scope.timeout(counter, 20)
  scope.timeout(first, 10)
  first.sibling = scope.timeout(counter, 10)
  clock.advance(10)
  assert(clock.now == 10 && !counter.count && clock.nextDelay() == 0)
  clock.advance(10)
  assert(counter.count == 1 && clock.nextDelay() == 10)
  clock.advance(20)
  assert(counter.count == 2 && !scope.pending)
}

export function testMissedIntervals(): void {
  const clock = new AsyncScheduler()
  const scope = new AsyncScope(clock)
  const counter = new Counter()
  const timer = scope.interval(counter, 12)
  clock.advance(125)
  assert(counter.count == 1 && clock.nextDelay() == 7)
  clock.advance(132)
  assert(counter.count == 2 && !timer.active && !clock.scheduled)
}

class AbortReceiver extends AsyncReceiver<i32> {
  sibling: AsyncOperation<i32> | null = null
  abortedCount: i32 = 0
  constructor(private scope: AsyncScope) { super() }
  resolved(value: i32): void { assert(value == 42) }
  rejected(error: string): void { assert(false) }
  aborted(reason: AsyncStatus): void {
    ++this.abortedCount
    assert(!this.sibling!.resolve(0))
    assert(this.scope.request<i32>(this).resolve(42))
  }
}

export function testCancelGroupDuringReply(): void {
  const scope = new AsyncScope(new AsyncScheduler())
  const receiver = new AbortReceiver(scope)
  scope.request<i32>(receiver)
  receiver.sibling = scope.request<i32>(receiver, 200)
  scope.cancelAll()
  assert(receiver.abortedCount == 2 && !scope.pending && !scope.scheduler.scheduled)
}

export function run(): void {
  testSettleOnce()
  testDeadline()
  testLifecycle()
  testDispatchOrder()
  testMissedIntervals()
  testCancelGroupDuringReply()
}
