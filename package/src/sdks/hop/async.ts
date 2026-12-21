// One scheduler per event loop, one scope per mount or connection. Use
// monotonic milliseconds. Call advance(now) before handling each host event
// (including replies), then arm one host wake for nextDelay(now), if >= 0.
// This also works in headless workers, without importing a desktop timer.
//
// A transport retains the handle returned by request<T> until it settles.
// Use resolve/reject for replies and implement aborted to cancel host work.
// Never start transport work when request returns an inactive handle.

export enum AsyncStatus {
  Pending,
  Completed,
  Failed,
  Cancelled,
  TimedOut,
  Disposed,
}

// Subclasses can carry per-call context without captured functions.
export abstract class AsyncReceiver<T> {
  abstract resolved(value: T): void
  abstract rejected(error: string): void
  abstract aborted(reason: AsyncStatus): void
}

export abstract class TimerReceiver {
  abstract tick(timer: Timer): void
}

// Scheduled entries are ordered by deadline, then by insertion order.
// The queue is small for UI work. Removing cancelled timers immediately
// avoids retaining a closed window until a distant deadline expires.
export class AsyncScheduler {
  private clock: i64 = 0
  private queue: AsyncHandle[] = []
  private dispatching: bool = false

  constructor(nowMs: i64 = 0) {
    this.clock = max<i64>(0, nowMs)
  }

  get now(): i64 { return this.clock }
  get scheduled(): i32 { return this.queue.length }

  nextDelay(nowMs: i64 = this.clock): i32 {
    if (!this.queue.length) return -1
    const delay = this.queue[0].deadline - max<i64>(this.clock, nowMs)
    return i32(max<i64>(0, min<i64>(delay, i32.MAX_VALUE)))
  }

  /** @internal */
  enqueue(handle: AsyncHandle): void {
    let i = this.queue.length
    this.queue.push(handle)
    while (i > 0 && this.queue[i - 1].deadline > handle.deadline) {
      this.queue[i] = this.queue[i - 1]
      --i
    }
    this.queue[i] = handle
  }

  /** @internal */
  remove(handle: AsyncHandle): void {
    const i = this.queue.indexOf(handle)
    if (i >= 0) this.queue.splice(i, 1)
  }

  // Snapshot this turn's due work. A callback can cancel a sibling, dispose
  // its scope or schedule a zero-delay timeout without recursive dispatch.
  advance(nowMs: i64): void {
    if (this.dispatching) return
    this.clock = max<i64>(this.clock, nowMs)
    let count = 0
    while (count < this.queue.length && this.queue[count].deadline <= this.clock) ++count
    if (!count) return
    this.dispatching = true
    const due = this.queue.splice(0, count)
    for (let i = 0; i < due.length; ++i) {
      if (due[i].active) due[i].fire()
    }
    this.dispatching = false
  }
}

export class AsyncScope {
  private handles: Set<AsyncHandle> = new Set<AsyncHandle>()
  private closed: bool = false

  constructor(public readonly scheduler: AsyncScheduler) {}

  get disposed(): bool { return this.closed }
  get pending(): i32 { return this.handles.size }

  // A negative timeout means no deadline. A zero timeout expires on the
  // next turn, or immediately if a reply races that turn.
  request<T>(receiver: AsyncReceiver<T>, timeoutMs: i32 = -1): AsyncOperation<T> {
    const op = new AsyncOperation<T>(this, receiver)
    this.attach(op, timeoutMs)
    return op
  }

  timeout(receiver: TimerReceiver, delayMs: i32): Timer {
    const timer = new Timer(this, receiver, 0)
    this.attach(timer, max<i32>(0, delayMs))
    return timer
  }

  interval(receiver: TimerReceiver, periodMs: i32): Timer {
    const period = max<i32>(1, periodMs)
    const timer = new Timer(this, receiver, period)
    this.attach(timer, period)
    return timer
  }

  private attach(handle: AsyncHandle, delayMs: i32): void {
    if (this.closed) {
      handle.close()
      return
    }
    this.handles.add(handle)
    if (delayMs >= 0) handle.schedule(delayMs)
  }

  /** @internal */
  detach(handle: AsyncHandle): void {
    this.handles.delete(handle)
    this.scheduler.remove(handle)
  }

  // Work created by cancellation callbacks belongs to the next group.
  cancelAll(): void {
    this.abortAll(AsyncStatus.Cancelled)
  }

  dispose(): void {
    if (this.closed) return
    this.closed = true
    this.abortAll(AsyncStatus.Disposed)
  }

  private abortAll(reason: AsyncStatus): void {
    // Invalidate the whole batch before a transport abort callback gets
    // the opportunity to synchronously submit a sibling's stale reply.
    const snapshot = this.handles.values()
    for (let i = 0; i < snapshot.length; ++i) snapshot[i].settle(reason)
    for (let i = 0; i < snapshot.length; ++i) snapshot[i].notifyAbort()
  }
}

export abstract class AsyncHandle {
  private state: AsyncStatus = AsyncStatus.Pending
  private due: i64 = -1

  constructor(protected owner: AsyncScope) {}

  get status(): AsyncStatus { return this.state }
  get active(): bool { return this.state == AsyncStatus.Pending }
  get deadline(): i64 { return this.due }

  /** @internal */
  schedule(delayMs: i32): void {
    const clock = this.owner.scheduler
    this.due = min<i64>(clock.now, i64.MAX_VALUE - delayMs) + delayMs
    clock.enqueue(this)
  }

  /** @internal */
  settle(status: AsyncStatus): bool {
    if (!this.active) return false
    this.state = status
    this.owner.detach(this)
    return true
  }

  cancel(): bool { return this.abort(AsyncStatus.Cancelled) }
  /** @internal */
  close(): bool { return this.abort(AsyncStatus.Disposed) }
  /** @internal */
  abstract fire(): void
  /** @internal */
  abstract notifyAbort(): void
  protected abort(reason: AsyncStatus): bool {
    if (!this.settle(reason)) return false
    this.notifyAbort()
    return true
  }
}

export class AsyncOperation<T> extends AsyncHandle {
  /** @internal Use scope.request. */
  constructor(owner: AsyncScope, private receiver: AsyncReceiver<T> | null) {
    super(owner)
  }

  private accept(status: AsyncStatus): bool {
    if (!this.active) return false
    if (this.deadline >= 0 && this.deadline <= this.owner.scheduler.now) {
      this.fire()
      return false
    }
    return this.settle(status)
  }

  resolve(value: T): bool {
    if (!this.accept(AsyncStatus.Completed)) return false
    const receiver = this.receiver!
    this.receiver = null
    receiver.resolved(value)
    return true
  }

  reject(error: string): bool {
    if (!this.accept(AsyncStatus.Failed)) return false
    const receiver = this.receiver!
    this.receiver = null
    receiver.rejected(error)
    return true
  }

  /** @internal */
  notifyAbort(): void {
    const receiver = this.receiver!
    this.receiver = null
    receiver.aborted(this.status)
  }

  /** @internal */
  fire(): void { this.abort(AsyncStatus.TimedOut) }
}

export class Timer extends AsyncHandle {
  /** @internal Use scope.timeout or scope.interval. */
  constructor(owner: AsyncScope, private receiver: TimerReceiver | null, public readonly period: i32) {
    super(owner)
  }

  /** @internal */
  notifyAbort(): void { this.receiver = null }

  /** @internal */
  fire(): void {
    if (!this.active) return
    const receiver = this.receiver!
    if (this.period > 0) {
      // Keep the original cadence but coalesce missed ticks after suspension.
      const late = this.owner.scheduler.now - this.deadline
      this.schedule(this.period - i32(late % this.period))
    } else {
      this.settle(AsyncStatus.Completed)
      this.receiver = null
    }
    receiver.tick(this)
  }
}
