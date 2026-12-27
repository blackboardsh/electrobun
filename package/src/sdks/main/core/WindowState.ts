import { DesktopError } from "../proc/windowDisplay";
import type { Display, Rectangle, Screen } from "../proc/native";

export type WindowMode = "normal" | "maximized" | "minimized" | "fullscreen";
export type WindowPlacement = { frame: Rectangle; maximized: boolean };

function validBounds(rect: Rectangle): boolean {
	return !!rect && Number.isFinite(rect.x) && Number.isFinite(rect.y) &&
		Number.isFinite(rect.width) && Number.isFinite(rect.height) &&
		rect.width >= 1 && rect.height >= 1 &&
		Number.isFinite(rect.x + rect.width) && Number.isFinite(rect.y + rect.height);
}

function copyBounds({ x, y, width, height }: Rectangle): Rectangle {
	return { x, y, width, height };
}

/**
 * Opt-in logical window placement. Store encode() in application storage,
 * then call WindowState.decode(label, json)?.restore(Screen) at startup.
 * Apply the returned frame before maximizing. No timers or automatic writes.
 */
export class WindowState {
	#normalBounds: Rectangle;
	#maximized = false;

	constructor(readonly label: string, normalBounds: Rectangle) {
		if (typeof label !== "string" || !label || label.length > 256 ||
			/[\0\uD800-\uDFFF]/u.test(label) || new TextEncoder().encode(label).length > 256) {
			throw new RangeError("Invalid window label");
		}
		if (!validBounds(normalBounds)) throw new RangeError("Invalid window bounds");
		this.#normalBounds = copyBounds(normalBounds);
	}

	/** Record a settled window state, skipping intermediate transition frames. */
	observe(mode: WindowMode, frame: Rectangle): void {
		switch (mode) {
			case "normal":
				if (!validBounds(frame)) throw new RangeError("Invalid window bounds");
				this.#normalBounds = copyBounds(frame);
				this.#maximized = false;
				break;
			case "maximized":
				this.#maximized = true;
				break;
			case "minimized":
			case "fullscreen":
				break;
			default:
				throw new RangeError("Invalid window mode");
		}
	}

	encode(): string {
		return JSON.stringify({
			schemaVersion: 1, label: this.label, normalBounds: this.#normalBounds, maximized: this.#maximized,
		});
	}

	/** Unknown versions, corrupt records and mismatched labels retain app defaults. */
	static decode(label: string, json: string): WindowState | null {
		if (typeof json !== "string" || json.length > 4096 || new TextEncoder().encode(json).length > 4096) return null;
		try {
			const record = JSON.parse(json);
			if (record?.schemaVersion !== 1 || record.label !== label || typeof record.maximized !== "boolean") return null;
			const state = new WindowState(label, record.normalBounds);
			state.#maximized = record.maximized;
			return state;
		} catch {
			return null;
		}
	}

	/** Preserve fractions and fit all window controls in the chosen display's work area. */
	fit(area: Rectangle): WindowPlacement {
		if (!validBounds(area)) throw new RangeError("Invalid display work area");
		const saved = this.#normalBounds;
		const width = Math.min(saved.width, area.width);
		const height = Math.min(saved.height, area.height);
		return {
			frame: {
				x: Math.max(area.x, Math.min(saved.x, area.x + (area.width - width))),
				y: Math.max(area.y, Math.min(saved.y, area.y + (area.height - height))),
				width, height,
			},
			maximized: this.#maximized,
		};
	}

	/** Pass Screen, optionally reusing a single snapshot to restore several windows. */
	restore(screen: Pick<typeof Screen, "bestDisplay">, displays?: readonly Display[]): WindowPlacement | null {
		try {
			const display = screen.bestDisplay(copyBounds(this.#normalBounds), displays);
			return display && validBounds(display.workArea) ? this.fit(display.workArea) : null;
		} catch (error) {
			// Older Core builds have no geometry API. A display change can
			// also leave the snapshot temporarily without a valid monitor.
			if (error instanceof DesktopError &&
				(error.status === "unavailable" || error.status === "invalid_argument")) return null;
			throw error;
		}
	}
}
