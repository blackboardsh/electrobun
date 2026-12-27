import type { Pointer } from "bun:ffi";
import type { Point, Rectangle } from "./native";
import { statuses } from "./coreStatus";
import { toCString } from "./ffiCString";

const buttons = ["unknown", "left", "right", "middle"] as const;
const triggers = ["default", "left", "right", "both", "manual"] as const;

export type TrayStatus = typeof statuses[number];
export type TrayMenuTrigger = typeof triggers[number];
export type TrayMenuPosition = "tray" | "cursor" | Point;
export type TrayClick = Readonly<{
	id: number;
	button: typeof buttons[number];
	/** Bit mask: Shift 1, Control 2, Alt/Option 4, Meta/Command 8. */
	modifiers: number;
}>;
export type TrayClickHandler = (event: TrayClick) => void;
export type TrayBoundsResult =
	| { status: "ok"; bounds: Rectangle }
	| { status: Exclude<TrayStatus, "ok"> };

interface Controls {
	tooltip(id: number, text: Uint8Array): number | undefined;
	click(id: number, callback: Pointer | null): number | undefined;
	trigger(id: number, value: number): number | undefined;
	popup(id: number, mode: number, x: number, y: number): number | undefined;
	update(id: number, json: Uint8Array): number | undefined;
	bounds(id: number, out: Float64Array): number | undefined;
	popupBounds(id: number, width: number, height: number, gap: number, out: Float64Array): number | undefined;
}

function status(code: number | undefined): TrayStatus {
	return code === undefined ? "unavailable" : statuses[code] ?? "failed";
}

function readBounds(id: number, run: (out: Float64Array) => number | undefined): TrayBoundsResult {
	if (!id) return { status: "invalid_handle" };
	const out = new Float64Array(4).fill(NaN);
	const result = status(run(out));
	if (result !== "ok") return { status: result };
	if (!out.every(Number.isFinite) || out[2]! <= 0 || out[3]! <= 0) return { status: "failed" };
	return { status: "ok", bounds: { x: out[0]!, y: out[1]!, width: out[2]!, height: out[3]! } };
}

export function createTrayControls(
	api: Controls,
	makeClick: (dispatch: (id: number, payload: Pointer) => void) => { ptr: Pointer | null } | undefined,
	consume: (payload: Pointer) => string,
) {
	const handlers = new Map<number, TrayClickHandler>();
	// Queued menu dispatcher callbacks can outlive their tray. The trampoline
	// stays rooted, and every owned payload must be released even after removal.
	let callback: ReturnType<typeof makeClick>;
	let installing = 0;
	function dispatch(id: number, payload: Pointer) {
		try {
			const json = consume(payload);
			// Cottontail can deliver inline while a registration is still pending.
			// Wait for that setter's status before selecting the receiving handler.
			if (installing === id) queueMicrotask(() => deliver(id, json));
			else deliver(id, json);
		} catch {
			// Never unwind through the native menu callback dispatcher.
		}
	}

	function deliver(id: number, json: string) {
		try {
			const handler = handlers.get(id);
			if (!handler) return;
			const { button, modifiers } = JSON.parse(json);
			if (!Number.isInteger(button) || button < 0 || button >= buttons.length ||
				!Number.isInteger(modifiers) || modifiers < 0 || modifiers > 15) return;
			handler(Object.freeze({ id, button: buttons[button]!, modifiers }));
		} catch {
			// Malformed events or user code must not interrupt later activations.
		}
	}

	return {
		setTooltip(id: number, text: string): TrayStatus {
			if (!id) return "invalid_handle";
			if (typeof text !== "string" || text.length > 4096 || /[\0\uD800-\uDFFF]/u.test(text)) return "invalid_argument";
			const bytes = toCString(text);
			if (bytes.length > 4097) return "invalid_argument";
			return status(api.tooltip(id, bytes));
		},
		setClickHandler(id: number, handler: TrayClickHandler | null): TrayStatus {
			if (!id) return "invalid_handle";
			if (handler !== null) {
				if (typeof handler !== "function") return "invalid_argument";
				callback ??= makeClick(dispatch);
				if (!callback?.ptr) return "unavailable";
			}
			installing = id;
			try {
				const result = status(api.click(id, handler ? callback!.ptr : null));
				if (result === "ok") {
					if (handler) handlers.set(id, handler);
					else handlers.delete(id);
				}
				return result;
			} finally {
				installing = 0;
			}
		},
		setMenuTrigger(id: number, trigger: TrayMenuTrigger): TrayStatus {
			if (!id) return "invalid_handle";
			const mode = triggers.indexOf(trigger);
			return mode < 0 ? "invalid_argument" : status(api.trigger(id, mode));
		},
		popupMenu(id: number, position: TrayMenuPosition): TrayStatus {
			if (!id) return "invalid_handle";
			if (position === "tray" || position === "cursor") {
				return status(api.popup(id, position === "tray" ? 0 : 1, 0, 0));
			}
			if (!position || !Number.isFinite(position.x) || !Number.isFinite(position.y)) return "invalid_argument";
			return status(api.popup(id, 2, position.x, position.y));
		},
		updateMenu(id: number, json: string): TrayStatus {
			return id ? status(api.update(id, toCString(json))) : "invalid_handle";
		},
		getVisibleBounds(id: number) {
			return readBounds(id, out => api.bounds(id, out));
		},
		getPopupBounds(id: number, width: number, height: number, gap: number): TrayBoundsResult {
			if (![width, height, gap].every(Number.isFinite) || width <= 0 || height <= 0 || gap < 0) {
				return { status: "invalid_argument" };
			}
			return readBounds(id, out => api.popupBounds(id, width, height, gap, out));
		},
		remove(id: number) { handlers.delete(id); },
		stop() {
			for (const id of handlers.keys()) {
				handlers.delete(id);
				api.click(id, null);
			}
		},
	};
}
