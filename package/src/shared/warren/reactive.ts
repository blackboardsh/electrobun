// Warren — reactivity core.
//
// The one-line rule: nothing is reactive unless you can see why. Component
// bodies, handlers, and helpers are inert; reactivity exists only inside a
// scope you can see — live() or memo(). Within a scope, tracking follows
// the dynamic extent: signal calls and store property reads both subscribe,
// including inside helpers called from the scope.
//
// Seven primitives, every one a bare verb taking a function:
//   signal(v)   reactive value; returns [get, set]
//   store(obj)  nested reactive state; returns [readonlyProxy, setter];
//               the setter takes a mutator (draft => { ... })
//   live(fn)    reactive scope; deferred — runs after commit
//   memo(fn)    caching reactive scope; dependents never observe it stale
//   inert(fn)   read without subscribing, inside a scope (no-op outside)
//   cleanup(fn) teardown for the enclosing scope; runs before each re-run
//   batch(fn)   defer notification (never mutation) to the outermost exit
//
// There is no createEffect — an effect is a live whose return value nobody
// uses. There is no produce — the store setter mutates a draft directly.

export type Accessor<T> = () => T;
export type Setter<T> = (next: T | ((prev: T) => T)) => T;

// Structural brand (string key, not a unique symbol) so the type unifies
// across symlinked/realified module paths.
export interface LiveBinding<T> {
	readonly __warrenLive: true;
	/** The wrapped expression. Consumers re-run it inside their own scope. */
	fn: () => T;
	/** Set by a consumer (value prop, control flow) to suppress the auto-effect. */
	claimed: boolean;
}

/** What value props accept: a plain value, or a live() binding. */
export type Reactive<T> = T | LiveBinding<T>;

export function isLive(value: unknown): value is LiveBinding<unknown> {
	return (
		typeof value === "object" &&
		value !== null &&
		(value as any).__warrenLive === true
	);
}

let devMode = true;
/** Toggle dev-mode warnings (default on while Warren is experimental). */
export function setDevMode(enabled: boolean): void {
	devMode = enabled;
}

// ---------------------------------------------------------------------------
// Scopes
// ---------------------------------------------------------------------------

interface SubscriberSet extends Set<Scope> {
	/** True for signal subscriber sets (dev warning #3 heuristics). */
	fromSignal?: boolean;
}

type ScopeKind = "root" | "live" | "memo";

let currentScope: Scope | null = null;
/** Non-null only while a tracking scope (live/memo) body executes. */
let trackingScope: Scope | null = null;
let inertDepth = 0;

function runTeardownSteps(steps: ReadonlyArray<() => void>): void {
	let firstError: unknown;
	let failed = false;
	for (const step of steps) {
		try {
			step();
		} catch (error) {
			if (!failed) {
				failed = true;
				firstError = error;
			}
		}
	}
	if (failed) throw firstError;
}

class Scope {
	kind: ScopeKind;
	fn: (() => void) | null;
	parent: Scope | null;
	children: Scope[] = [];
	cleanups: Array<() => void> = [];
	sources: SubscriberSet[] = [];
	disposed = false;
	running = false;
	hasRun = false;
	enteredInert = false;
	readStaticMaybe = false;
	debugSource: (() => unknown) | null;

	constructor(kind: ScopeKind, fn: (() => void) | null, parent: Scope | null) {
		this.kind = kind;
		this.fn = fn;
		this.debugSource = fn;
		this.parent = parent;
		if (activeSettlement && activeExecution) {
			activeSettlement.creators.set(this, activeExecution);
			this.disposed = executionStopped(activeSettlement, activeExecution);
			if (kind === "root" && !this.disposed) activeExecution.createdRoots.add(this);
		}
		this.disposed ||= parent?.disposed ?? false;
		if (!this.disposed) parent?.children.push(this);
	}

	run(): void {
		if (this.disposed || !this.fn) return;
		if (this.running) {
			const error = new ReactiveCycleError(this, "recursively entered the same computation");
			quarantine(this, error);
			throw error;
		}
		this.running = true;
		try {
			// A re-run replaces the previous run's scope state.
			// Detach first: cleanup may write to an old dependency, and must not
			// schedule another run of the scope that is already being replaced.
			this.clearSources();
			const children = this.children.splice(0).reverse();
			const cleanups = this.cleanups.splice(0).reverse();
			inert(() => runTeardownSteps([
				...children.map((child) => () => child.dispose()),
				...cleanups,
			]));

			const prevScope = currentScope;
			const prevTracking = trackingScope;
			const prevInert = inertDepth;
			currentScope = this;
			trackingScope = this.kind === "root" ? null : this;
			inertDepth = 0;
			try {
				this.fn();
			} finally {
				currentScope = prevScope;
				trackingScope = prevTracking;
				inertDepth = prevInert;
				this.hasRun = true;
			}
		} finally {
			this.running = false;
		}
	}

	clearSources(): void {
		for (const subs of this.sources) subs.delete(this);
		this.sources.length = 0;
	}

	dispose(): void {
		if (this.disposed) return;
		this.disposed = true;
		liveQueue.delete(this);
		const children = this.children.splice(0).reverse();
		const cleanups = this.cleanups.splice(0).reverse();
		inert(() => runTeardownSteps([
			() => this.clearSources(),
			...children.map((child) => () => child.dispose()),
			...cleanups,
			() => {
				if (this.parent && !this.parent.disposed) {
					const idx = this.parent.children.indexOf(this);
					if (idx >= 0) this.parent.children.splice(idx, 1);
				}
			},
		]));
	}
}

/** A stopped reactive computation, not an error in unrelated queued work. */
class ReactiveCycleError extends Error {
	readonly code = "WARREN_REACTIVE_CYCLE";
	cleanupError?: unknown;

	constructor(scope: Scope, reason: string) {
		const source = scope.debugSource;
		const description = source
			? ` in: ${String(source).replace(/\s+/g, " ").slice(0, 160)}`
			: "";
		super(`Warren: reactive cycle — ${scope.kind} ${reason}; this computation was stopped. Check writes to its own dependencies, including cleanup callbacks.${description}`);
		this.name = "WarrenReactiveCycleError";
	}
}

function quarantine(scope: Scope, error: ReactiveCycleError): void {
	try {
		// Keep the owning root and its other computations alive. dispose()
		// detaches dependencies before running every cleanup, even if one fails.
		scope.dispose();
	} catch (cleanupError) {
		// Preserve the actionable cycle diagnostic and retain teardown evidence.
		error.cleanupError ??= cleanupError;
	}
}

function track(subs: SubscriberSet): void {
	if (!trackingScope || inertDepth > 0) return;
	if (!subs.has(trackingScope)) {
		subs.add(trackingScope);
		trackingScope.sources.push(subs);
	}
}

// ---------------------------------------------------------------------------
// Propagation. Memos pull-validate so a live never observes a stale memo;
// lives queue and flush after commit (end of mount pass, end of outermost
// batch, or immediately after an unbatched write's propagation).
// ---------------------------------------------------------------------------

const liveQueue = new Set<Scope>();
let batchDepth = 0;
let commitDepth = 0;
let notifyDepth = 0;
let externalNotification = false;
let flushing = false;

type Execution = {
	scope: Scope;
	creator: Execution | undefined;
	children: Set<Execution>;
	createdRoots: Set<Scope>;
	count: number;
	milliseconds: number;
	producedWork: boolean;
	depth: number;
	lineageMilliseconds: number;
	origin: Scope;
};
type Settlement = {
	executions: Map<Scope, Execution>;
	creators: Map<Scope, Execution>;
	stoppedComputations: Set<Scope>;
	cycle?: ReactiveCycleError;
	cycleReported: boolean;
	deferred: boolean;
};
let activeSettlement: Settlement | null = null;
let activeExecution: Execution | null = null;
let pendingSettlement: Settlement | null = null;
let continuation: ReturnType<typeof setTimeout> | undefined;
type HostTurnWork = { computations: number; startedAt: number };
let hostTurnWork: HostTurnWork | null = null;

function currentHostTurnWork(): HostTurnWork {
	if (hostTurnWork) return hostTurnWork;
	const work = { computations: 0, startedAt: performance.now() };
	hostTurnWork = work;
	// A Promise/queueMicrotask feedback loop can completely settle each flush
	// and immediately start another. Only a real host task replenishes this
	// shared deadline, so those short flushes cannot starve input and painting.
	// Count elapsed host-turn time too: feedback may do its costly work in the
	// microtask before writing a signal, outside Warren's own callback timing.
	setTimeout(() => {
		if (hostTurnWork === work) hostTurnWork = null;
	}, 0);
	return work;
}

function ownedBy(scope: Scope, owner: Scope): boolean {
	for (let current: Scope | null = scope; current; current = current.parent) {
		if (current === owner) return true;
	}
	return false;
}

function exclusivelyOwns(owner: Scope, scope: Scope): boolean {
	for (let branch = scope; branch !== owner;) {
		const parent = branch.parent;
		if (!parent || parent.children.some(child => child !== branch && !child.disposed)) return false;
		branch = parent;
	}
	return true;
}

function creationChainOrigin(execution: Execution): { scope: Scope; owners: Scope[] } {
	let origin = execution;
	while (origin.creator) {
		const parent = origin.creator;
		const roots = [...parent.createdRoots].filter(root => !root.disposed);
		if ([...parent.children].some(child => child !== origin && !child.scope.disposed) || roots.some(root => !ownedBy(origin.scope, root))) {
			return { scope: origin.scope, owners: roots.filter(root => ownedBy(origin.scope, root) && exclusivelyOwns(root, origin.scope)) };
		}
		origin = parent;
	}
	return { scope: origin.scope, owners: [] };
}

function isBrowserErrorHost(): boolean {
	return typeof window !== "undefined" && window === globalThis && typeof window.reportError === "function";
}

function reportDeferredError(error: unknown): void {
	// Bun exposes reportError too, but treats it as an uncaught exception and
	// terminates the native app. Only an actual browser gets a window error.
	if (isBrowserErrorHost()) {
		window.reportError(error);
	} else {
		console.error(error);
	}
}

function continueSettlement(settlement: Settlement): void {
	if (continuation !== undefined) return;
	settlement.deferred = true;
	continuation = setTimeout(() => {
		continuation = undefined;
		try { flushLive(); } catch (error) { reportDeferredError(error); }
	}, 0);
}

function createdBy(execution: Execution, scope: Scope): boolean {
	for (let current: Execution | undefined = execution; current; current = current.creator) {
		if (current.scope === scope) return true;
	}
	return false;
}

function executionStopped(settlement: Settlement, execution: Execution): boolean {
	for (let current: Execution | undefined = execution; current; current = current.creator) {
		if (settlement.stoppedComputations.has(current.scope)) return true;
	}
	return false;
}

function stopComputation(settlement: Settlement, scope: Scope, error: ReactiveCycleError): void {
	settlement.stoppedComputations.add(scope);
	quarantine(scope, error);
	// createRoot() can deliberately detach ownership, but work created by the
	// same runaway synchronous chain must still be stopped. Other preexisting
	// roots and siblings are not part of this causal lineage.
	for (const [created, creator] of [...settlement.creators]) {
		if (createdBy(creator, scope)) quarantine(created, error);
	}
}

function notify(subs: SubscriberSet): void {
	if (subs.size === 0) return;
	const externalWrite = !flushing && (notifyDepth === 0 || externalNotification);
	const previousExternalNotification = externalNotification;
	externalNotification = externalWrite;
	for (let execution = activeExecution; execution; execution = execution.creator ?? null) {
		execution.producedWork = true;
	}
	// Flushing waits until propagation fully settles (notifyDepth back to 0):
	// a memo invalidating mid-loop must not run lives before every subscriber
	// of the original write has been queued, or a live can run twice.
	notifyDepth++;
	let cycle: ReactiveCycleError | undefined;
	try {
		for (const scope of [...subs]) {
			if (scope.disposed) continue;
			if (externalWrite && pendingSettlement && !liveQueue.has(scope)) {
				// A later input/timer event starts fresh work for an idle scope.
				// Never reset work already queued by the loop itself.
				pendingSettlement.executions.delete(scope);
				pendingSettlement.creators.delete(scope);
			}
			if (scope.kind === "memo") {
				try {
					(scope as MemoScope).invalidate();
				} catch (error) {
					if (!(error instanceof ReactiveCycleError)) throw error;
					cycle ??= error;
				}
			} else {
				liveQueue.add(scope);
			}
		}
	} finally {
		notifyDepth--;
		externalNotification = previousExternalNotification;
	}
	scheduleFlush();
	if (cycle) throw cycle;
}

function scheduleFlush(): void {
	if (batchDepth > 0 || commitDepth > 0 || notifyDepth > 0 || flushing) return;
	flushLive();
}

function flushLive(): void {
	// commit()/batch() call us directly too. An input event must not reclaim
	// another synchronous slice while a continuation is already scheduled.
	if (flushing || continuation !== undefined) return;
	if (!liveQueue.size && !pendingSettlement) return;
	flushing = true;
	// Count a computation, not total queue size: a large acyclic tree may
	// legitimately contain many thousands of independent live bindings.
	const settlement: Settlement = pendingSettlement ??= {
		executions: new Map(), creators: new Map(), stoppedComputations: new Set(),
		cycleReported: false, deferred: false,
	};
	activeSettlement = settlement;
	const hostWork = currentHostTurnWork();
	let work = 0;
	try {
		while (liveQueue.size) {
			// A macrotask (not another microtask) gives input, timers and drawing
			// a turn even when many independent producers keep scheduling work.
			if (hostWork.computations + work > 0 && (hostWork.computations + work >= 2048 || performance.now() - hostWork.startedAt >= 8)) {
				continueSettlement(settlement);
				break;
			}
			work++;
			const next = liveQueue.values().next().value!;
			liveQueue.delete(next);
			if (next.disposed) continue;
			const creator = settlement.creators.get(next);
			let execution = settlement.executions.get(next);
			if (!execution) {
				execution = {
				scope: next, creator, children: new Set(), createdRoots: new Set(),
				count: 0, milliseconds: 0, producedWork: false,
				depth: creator ? creator.depth + 1 : 0,
				lineageMilliseconds: creator ? creator.lineageMilliseconds + creator.milliseconds : 0,
				origin: creator?.origin ?? next,
				};
				settlement.executions.set(next, execution);
				creator?.children.add(execution);
			}
			activeExecution = execution;
			// A queue can also fail to settle by continually allocating a fresh
			// scope, so no individual identity ever repeats. Bound serial creation
			// depth, not breadth: 100,000 independent sibling bindings still work.
			// The conservative depth also keeps recursive teardown stack-safe.
			if (execution.depth >= 256 || (execution.depth >= 32 && execution.lineageMilliseconds >= 100)) {
				const origin = creationChainOrigin(execution);
				const error = new ReactiveCycleError(origin.scope, `created a chain of ${execution.depth} new computations in one update (${Math.round(execution.lineageMilliseconds)} ms)`);
				stopComputation(settlement, origin.scope, error);
				for (const owner of origin.owners) quarantine(owner, error);
				settlement.cycle ??= error;
				activeExecution = null;
				continue;
			}
			// The time budget applies only to repeated executions. One slow
			// callback or many independent callbacks are not evidence of a cycle.
			// A read-only observer may run repeatedly because another scope is
			// broken. Stop the producer, not a healthy status label watching it.
			if (execution.producedWork && (execution.count >= 100 || (execution.count >= 8 && execution.milliseconds >= 50))) {
				const error = new ReactiveCycleError(next, `ran ${execution.count} times in one update (${Math.round(execution.milliseconds)} ms)`);
				stopComputation(settlement, next, error);
				settlement.cycle ??= error;
				activeExecution = null;
				continue;
			}
			execution.count++;
			const started = performance.now();
			try {
				next.run();
			} catch (error) {
				if (!(error instanceof ReactiveCycleError)) throw error;
				settlement.cycle ??= error;
			} finally {
				execution.milliseconds += Math.max(0, performance.now() - started);
				activeExecution = null;
			}
		}
	} finally {
		hostWork.computations += work;
		flushing = false;
		activeExecution = null;
		activeSettlement = null;
		// Ordinary callback errors still propagate. Preserve a continuation for
		// remaining healthy work even when the current callback threw.
		if (liveQueue.size) continueSettlement(settlement);
		else pendingSettlement = null;
	}
	if (settlement.cycle && !settlement.cycleReported) {
		settlement.cycleReported = true;
		if (settlement.deferred || !isBrowserErrorHost()) reportDeferredError(settlement.cycle);
		else throw settlement.cycle;
	}
}

/**
 * A commit boundary (mount or rebuild pass). Lives created or notified
 * inside run when the outermost commit exits.
 */
export function commit<T>(fn: () => T): T {
	commitDepth++;
	try {
		return fn();
	} finally {
		commitDepth--;
		if (commitDepth === 0 && batchDepth === 0) flushLive();
	}
}

export function batch<T>(fn: () => T): T {
	batchDepth++;
	try {
		return fn();
	} finally {
		// Queued notifications flush on the way out even when fn threw: the
		// mutations already landed, so discarding them would leave the graph
		// inconsistent with the store.
		batchDepth--;
		if (batchDepth === 0 && commitDepth === 0) flushLive();
	}
}

// ---------------------------------------------------------------------------
// signal
// ---------------------------------------------------------------------------

const defaultEquals = <T>(a: T, b: T) => a === b;

export function signal<T>(
	value: T,
	options?: { equals?: false | ((a: T, b: T) => boolean) },
): [Accessor<T>, Setter<T>] {
	const equals =
		options?.equals === false ? () => false : options?.equals ?? defaultEquals;
	const subs: SubscriberSet = new Set() as SubscriberSet;
	subs.fromSignal = true;
	const read: Accessor<T> = () => {
		if (
			devMode &&
			commitDepth > 0 &&
			!trackingScope &&
			inertDepth === 0
		) {
			console.warn(
				"Warren: signal read during render with no scope on the stack — this renders once and then freezes. Wrap it: live(() => ...).",
			);
		}
		track(subs);
		return value;
	};
	const write: Setter<T> = (next) => {
		const resolved =
			typeof next === "function" ? (next as (prev: T) => T)(value) : next;
		if (equals(value, resolved)) return value;
		value = resolved;
		notify(subs);
		return value;
	};
	return [read, write];
}

// ---------------------------------------------------------------------------
// memo
// ---------------------------------------------------------------------------

class MemoScope extends Scope {
	value: unknown;
	stale = true;
	equals: (a: unknown, b: unknown) => boolean;
	subs: SubscriberSet = new Set() as SubscriberSet;
	compute: () => unknown;

	constructor(
		compute: () => unknown,
		equals: (a: unknown, b: unknown) => boolean,
	) {
		super("memo", null, currentScope);
		this.compute = compute;
		this.debugSource = compute;
		this.fn = () => {
			this.value = this.compute();
		};
		this.equals = equals;
	}

	invalidate(): void {
		if (this.stale) return;
		this.stale = true;
		// Unobserved memos stay lazy: recompute on next read.
		if (this.subs.size === 0) return;
		// Observed memos recompute eagerly so the equals cut can stop
		// propagation: dependents only hear about it when the value actually
		// changed. (Mutations have already landed — batch defers notification,
		// never mutation — so recomputing mid-propagation reads fresh state.)
		const prev = this.value;
		const first = !this.hasRun;
		this.run();
		this.stale = false;
		if (!first && this.equals(prev, this.value)) {
			this.value = prev;
			return;
		}
		notify(this.subs);
	}

	read(): unknown {
		track(this.subs);
		if (this.stale && !this.disposed) {
			const prev = this.value;
			const first = !this.hasRun;
			this.run();
			this.stale = false;
			if (!first && this.equals(prev, this.value)) {
				this.value = prev;
			}
		}
		return this.value;
	}
}

export function memo<T>(
	fn: () => T,
	options?: { equals?: false | ((a: T, b: T) => boolean) },
): Accessor<T> {
	const equals =
		options?.equals === false
			? () => false
			: ((options?.equals as any) ?? defaultEquals);
	const node = new MemoScope(fn as () => unknown, equals);
	return () => node.read() as T;
}

// ---------------------------------------------------------------------------
// live
// ---------------------------------------------------------------------------

const warnedZeroDepSites = new Set<string>();

function warnZeroDeps(scope: Scope, source?: () => unknown): void {
	if (!devMode || !scope.hasRun) return;
	// live(() => { inert(() => ...) }) is the deferred-run-once idiom: the
	// author explicitly opted out of tracking, so zero deps is the point.
	// A scope that registered cleanup() is a lifecycle hook — dropping the
	// marker would lose the teardown scoping, so it is not redundant either.
	if (scope.enteredInert || scope.readStaticMaybe || scope.cleanups.length > 0) return;
	if (scope.sources.length === 0) {
		// Name the offender: an anonymous warning across hundreds of live()
		// call sites is unactionable.
		const snippet = source
			? ` in: ${String(source).replace(/\s+/g, " ").slice(0, 160)}`
			: "";
		if (warnedZeroDepSites.has(snippet)) return;
		warnedZeroDepSites.add(snippet);
		console.warn(
			`Warren: live() registered zero dependencies — the wrapped expression is static; drop the marker.${snippet}`,
		);
	} else if (scope.sources.every((s) => s.fromSignal)) {
		// Inside another scope the signal calls would have tracked anyway.
		// (Only meaningful for nested lives; harmless reminder elsewhere.)
	}
}

export function live<T>(fn: () => T): Reactive<T> {
	if (typeof fn !== "function") {
		throw new Error("Warren: live() takes a function: live(() => ...)");
	}
	// Nested inside a running scope while actually tracking: a pass-through.
	// The enclosing scope already tracks the dynamic extent, so evaluate and
	// return the value. Inside inert() (component bodies, escapes) tracking
	// is off, so a live() there is a genuine new binding, not a nested one.
	if (trackingScope && inertDepth === 0) {
		if (devMode) {
			console.warn(
				"Warren: nested live() — the enclosing scope already tracks these reads; the marker is redundant here.",
			);
		}
		return fn();
	}
	if (!currentScope) {
		throw new Error(
			"Warren: live() outside JSX and outside any scope has no meaning. Create it inside a component, a mount, or another scope.",
		);
	}
	const binding: LiveBinding<T> = {
		__warrenLive: true,
		fn,
		claimed: false,
	};
	// Statement-position lives become effects; value-position lives get
	// claimed by their consumer first. Defer the decision to the flush.
	const decide = new Scope("live", null, currentScope);
	decide.debugSource = binding.fn;
	decide.fn = () => {
		if (binding.claimed) {
			decide.dispose();
			return;
		}
		decide.fn = () => {
			binding.fn();
		};
		binding.fn();
		decide.hasRun = true;
		warnZeroDeps(decide, binding.fn);
	};
	liveQueue.add(decide);
	scheduleFlush();
	return binding;
}

/**
 * Consumer side of live(): claim a binding and run `apply(value)` in a
 * scope that re-runs (deferred) when the binding's dependencies change.
 * Used by value props and control-flow components.
 */
export function claimLive<T>(
	binding: LiveBinding<T>,
	apply: (value: T) => void,
): void {
	binding.claimed = true;
	if (!currentScope) {
		throw new Error("Warren: internal — claimLive outside a scope");
	}
	const scope = new Scope("live", null, currentScope);
	scope.debugSource = binding.fn;
	scope.fn = () => {
		apply(binding.fn());
		warnZeroDeps(scope, binding.fn);
	};
	liveQueue.add(scope);
	scheduleFlush();
}

/** Internal: a deferred reactive scope (regions, prop bindings). */
export function liveScope(fn: () => void): void {
	if (!currentScope) {
		throw new Error("Warren: internal — liveScope outside a scope");
	}
	const scope = new Scope("live", fn, currentScope);
	liveQueue.add(scope);
	scheduleFlush();
}

// ---------------------------------------------------------------------------
// inert / cleanup / roots
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// readMaybe
// ---------------------------------------------------------------------------

export type MaybeAccessor<T> = T | (() => T);

/**
 * Reads a maybe-reactive value: call it when it's an accessor, return it
 * as-is otherwise. Warren component props are eager values; call sites that
 * need a prop to stay reactive pass an accessor instead, and readMaybe()
 * lets static call sites keep passing plain values. Reading a plain value
 * inside live() marks the scope as deliberately maybe-static, so the
 * zero-dependency dev warning stays quiet for this idiom.
 */
export function readMaybe<T>(value: MaybeAccessor<T>): T {
	if (typeof value === "function") {
		return (value as () => T)();
	}
	if (trackingScope) trackingScope.readStaticMaybe = true;
	return value;
}

export function inert<T>(fn: () => T): T {
	// Outside a scope this is a no-op — inert is already the default there.
	if (trackingScope) trackingScope.enteredInert = true;
	inertDepth++;
	try {
		return fn();
	} finally {
		inertDepth--;
	}
}

export function cleanup(fn: () => void): void {
	if (fn === undefined) {
		throw new Error(
			'Warren: cleanup() requires a function — it registers teardown, it does not "clean up now".',
		);
	}
	if (typeof fn !== "function") {
		throw new Error("Warren: cleanup() takes a function");
	}
	if (!currentScope) {
		throw new Error("Warren: cleanup() called outside a scope");
	}
	if (currentScope.disposed) {
		inert(fn);
		return;
	}
	if (currentScope.kind === "memo") {
		throw new Error(
			"Warren: cleanup() inside a memo — memos are pure computations; use live() for work that owns resources.",
		);
	}
	currentScope.cleanups.push(fn);
}

/** Root scope for a mount. Lives created inside flush when fn returns. */
export function createRoot<T>(fn: (dispose: () => void) => T): T {
	const scope = new Scope("root", null, null);
	if (scope.disposed) {
		throw new Error("Warren: cannot start a root while its reactive creation chain is being stopped");
	}
	const prevScope = currentScope;
	const prevTracking = trackingScope;
	currentScope = scope;
	trackingScope = null;
	try {
		return commit(() => fn(() => scope.dispose()));
	} finally {
		currentScope = prevScope;
		trackingScope = prevTracking;
	}
}

export function getOwner(): unknown {
	return currentScope;
}

export function runWithOwner<T>(owner: unknown, fn: () => T): T {
	const prevScope = currentScope;
	const prevTracking = trackingScope;
	currentScope = owner as Scope | null;
	trackingScope = null;
	try {
		return fn();
	} finally {
		currentScope = prevScope;
		trackingScope = prevTracking;
	}
}

/** Internal: child scope handle for keyed list rows. */
export function createChildScope(owner?: unknown): unknown {
	return new Scope("root", null, (owner as Scope | null) ?? currentScope);
}

export function disposeScope(scope: unknown): void {
	(scope as Scope).dispose();
}

// ---------------------------------------------------------------------------
// store
// ---------------------------------------------------------------------------

export type StoreSetter<T extends object> = (mutate: (draft: T) => void) => void;

export function store<T extends object>(initial: T): [T, StoreSetter<T>] {
	const raw = initial;
	const pathSubs = new Map<string, SubscriberSet>();
	const readProxies = new WeakMap<object, object>();
	// Every read or draft proxy of this store maps to its raw target. Writes
	// store raw values and wraps always start from raw, so a proxy assigned
	// back into the store never becomes the target of another proxy —
	// otherwise each update adds a layer and every read walks the chain.
	const proxyTargets = new WeakMap<object, object>();
	const unwrapStoreValue = <V>(value: V): V => {
		if (value === null || typeof value !== "object") return value;
		return (proxyTargets.get(value) as V | undefined) ?? value;
	};

	const trackPath = (path: string) => {
		// Property reads are inert outside scopes: one flag check, no
		// bookkeeping — the common case (component bodies, handlers).
		if (!trackingScope || inertDepth > 0) return;
		let subs = pathSubs.get(path);
		if (!subs) {
			subs = new Set() as SubscriberSet;
			pathSubs.set(path, subs);
		}
		track(subs);
	};

	const childPath = (path: string, key: string) =>
		path ? `${path}.${key}` : key;

	const readProxyFor = (target: object, path: string): object => {
		target = unwrapStoreValue(target);
		const existing = readProxies.get(target);
		if (existing) return existing;
		const proxy = new Proxy(target, {
			get(t: any, key) {
				if (typeof key === "symbol") return t[key];
				const value = t[key];
				if (typeof value === "function" && !Object.hasOwn(t, key)) {
					return value;
				}
				const p = childPath(path, String(key));
				trackPath(p);
				if (value !== null && typeof value === "object") {
					return readProxyFor(value, p);
				}
				return value;
			},
			set() {
				throw new Error(
					"Warren: stores are read-only outside their setter. Write through the setter: setState(draft => { ... }).",
				);
			},
			deleteProperty() {
				throw new Error(
					"Warren: stores are read-only outside their setter. Write through the setter: setState(draft => { ... }).",
				);
			},
		});
		readProxies.set(target, proxy);
		proxyTargets.set(proxy, target);
		return proxy;
	};

	const notifyChanged = (changed: Set<string>) => {
		if (changed.size === 0) return;
		batch(() => {
			const notified = new Set<SubscriberSet>();
			for (const changedPath of changed) {
				for (const [path, subs] of pathSubs) {
					if (notified.has(subs)) continue;
					const isSelf = path === changedPath;
					const isDescendant = path.startsWith(changedPath + ".");
					if (isSelf || isDescendant) {
						notified.add(subs);
						notify(subs);
					}
				}
			}
		});
	};

	const draftFor = (
		target: object,
		path: string,
		changed: Set<string>,
	): object => {
		target = unwrapStoreValue(target);
		const draft = new Proxy(target, {
			get(t: any, key) {
				if (typeof key === "symbol") return t[key];
				const value = t[key];
				if (typeof value === "function" && !Object.hasOwn(t, key)) {
					return value.bind(draftFor(t, path, changed));
				}
				if (value !== null && typeof value === "object") {
					return draftFor(value, childPath(path, String(key)), changed);
				}
				return value;
			},
			set(t: any, key, value) {
				value = unwrapStoreValue(value);
				const p = childPath(path, String(key));
				if (t[key] !== value) {
					const prevLength = Array.isArray(t) ? t.length : -1;
					t[key] = value;
					changed.add(p);
					if (Array.isArray(t) && t.length !== prevLength) {
						changed.add(childPath(path, "length"));
					}
				}
				return true;
			},
			deleteProperty(t: any, key) {
				const p = childPath(path, String(key));
				if (key in t) {
					delete t[key];
					changed.add(p);
				}
				return true;
			},
		});
		proxyTargets.set(draft, target);
		return draft;
	};

	// The setter is a mutator scope: the draft is writable, mutation is
	// direct (no structural sharing), and the store's writes batch into one
	// propagation.
	const setter: StoreSetter<T> = (mutate) => {
		if (typeof mutate !== "function") {
			throw new Error(
				"Warren: the store setter takes a mutator: setState(draft => { draft.x = 1 }).",
			);
		}
		const changed = new Set<string>();
		mutate(draftFor(raw, "", changed) as T);
		notifyChanged(changed);
	};

	return [readProxyFor(raw, "") as T, setter];
}
