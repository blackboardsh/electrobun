import { randomUUID } from "node:crypto";
import type EventEmitter from "node:events";
import type ElectrobunEvent from "../events/event";

export type NotificationData =
	| null
	| boolean
	| number
	| string
	| NotificationData[]
	| { [key: string]: NotificationData };

export type NotificationAction = {
	/** Reported as `actionIdentifier` when the button is pressed. */
	id: string;
	title: string;
};

export type NotificationOptions = {
	/** The notification title. */
	title: string;
	body?: string;
	/** macOS displays this between the title and body. */
	subtitle?: string;
	/** Disable the notification sound. Defaults to false. */
	silent?: boolean;
	/** Stable identifier for matching click events. Defaults to a UUID. */
	id?: string;
	/** JSON data returned with a notification click. */
	data?: NotificationData;
	/** Present while this app is active. Defaults to true. */
	showWhenFocused?: boolean;
	/** Buttons shown with the notification. Currently macOS only. */
	actions?: NotificationAction[];
};

export type NotificationClick = {
	id: string;
	data?: NotificationData;
	actionIdentifier: string;
};

export type NormalizedNotificationOptions = {
	id: string;
	title: string;
	body: string;
	subtitle: string;
	silent: boolean;
	showWhenFocused: boolean;
	data?: NotificationData;
	actions?: NotificationAction[];
};

export const MAX_NOTIFICATION_BYTES = 64 * 1024;
const encoder = new TextEncoder();

function copyJsonData(
	value: unknown,
	ancestors = new Set<object>(),
	depth = 0,
): NotificationData {
	if (depth > 64) throw new RangeError("Notification data exceeds 64 nested levels");
	if (value === null || typeof value === "string" || typeof value === "boolean") {
		return value;
	}
	if (typeof value === "number" && Number.isFinite(value)) return value;
	if (typeof value !== "object" || value === null) {
		throw new TypeError("Notification data must contain only JSON values");
	}
	if (ancestors.has(value)) throw new TypeError("Notification data must not contain cycles");
	const prototype = Object.getPrototypeOf(value);
	if (!Array.isArray(value) && prototype !== Object.prototype && prototype !== null) {
		throw new TypeError("Notification data must contain only plain JSON objects");
	}
	ancestors.add(value);
	try {
		if (Array.isArray(value)) {
			if (Reflect.ownKeys(value).length !== value.length + 1) {
				throw new TypeError("Notification arrays must contain only indexed JSON values");
			}
			const result: NotificationData[] = [];
			for (let index = 0; index < value.length; index++) {
				const descriptor = Object.getOwnPropertyDescriptor(value, index);
				if (!descriptor || !descriptor.enumerable || !("value" in descriptor)) {
					throw new TypeError("Notification data must not contain sparse arrays");
				}
				result.push(copyJsonData(descriptor.value, ancestors, depth + 1));
			}
			return result;
		}
		const result: { [key: string]: NotificationData } = Object.create(null);
		for (const key of Reflect.ownKeys(value)) {
			const descriptor = Object.getOwnPropertyDescriptor(value, key)!;
			if (typeof key !== "string" || !descriptor.enumerable || !("value" in descriptor)) {
				throw new TypeError("Notification data must contain enumerable JSON properties");
			}
			result[key] = copyJsonData(descriptor.value, ancestors, depth + 1);
		}
		return result;
	} finally {
		ancestors.delete(value);
	}
}

function copyActions(value: unknown): NotificationAction[] {
	if (!Array.isArray(value)) throw new TypeError("Notification actions must be an array");
	const ids = new Set(["default"]); // Reported for a click on the notification itself.
	return Array.from(value, (action) => {
		const { id, title } = action ?? {};
		if (typeof id !== "string" || typeof title !== "string") {
			throw new TypeError("Notification action id and title must be strings");
		}
		if (!title.length) throw new RangeError("Notification action title must not be empty");
		if (!id.length || encoder.encode(id).length > 256) {
			throw new RangeError("Notification action id must contain 1 to 256 UTF-8 bytes");
		}
		if (ids.has(id)) throw new RangeError(`Notification action id "${id}" is reserved or duplicated`);
		ids.add(id);
		return { id, title };
	});
}

/** Normalize once before crossing FFI so stored metadata cannot change later. */
export function normalizeNotificationOptions(
	options: NotificationOptions,
): NormalizedNotificationOptions {
	if (!options || typeof options !== "object" || typeof options.title !== "string") {
		throw new TypeError("Notification title must be a string");
	}
	for (const key of ["body", "subtitle", "id"] as const) {
		if (options[key] !== undefined && typeof options[key] !== "string") {
			throw new TypeError(`Notification ${key} must be a string`);
		}
	}
	for (const key of ["silent", "showWhenFocused"] as const) {
		if (options[key] !== undefined && typeof options[key] !== "boolean") {
			throw new TypeError(`Notification ${key} must be a boolean`);
		}
	}
	const id = options.id ?? randomUUID();
	if (!id.length || encoder.encode(id).length > 256) {
		throw new RangeError("Notification id must contain 1 to 256 UTF-8 bytes");
	}
	const normalized: NormalizedNotificationOptions = {
		id,
		title: options.title,
		body: options.body ?? "",
		subtitle: options.subtitle ?? "",
		silent: options.silent ?? false,
		showWhenFocused: options.showWhenFocused ?? true,
		...(options.data === undefined ? {} : { data: copyJsonData(options.data) }),
		...(options.actions === undefined ? {} : { actions: copyActions(options.actions) }),
	};
	if (encoder.encode(JSON.stringify(normalized)).length > MAX_NOTIFICATION_BYTES) {
		throw new RangeError("Notification options must fit within 64 KiB of JSON");
	}
	return normalized;
}

export function subscribeNotificationClicks(
	emitter: Pick<EventEmitter, "on" | "off">,
	callback: (notification: NotificationClick) => void,
): () => void {
	if (typeof callback !== "function") throw new TypeError("Notification callback must be a function");
	const listener = (event: ElectrobunEvent<NotificationClick, void>) => callback(event.data);
	emitter.on("notification-clicked", listener);
	return () => emitter.off("notification-clicked", listener);
}
