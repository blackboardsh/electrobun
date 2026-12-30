import { expect, test } from "bun:test";
import { createClipboardWatch, type ClipboardChange } from "./clipboardWatch";

test("clipboard listener tracks generations, shares a baseline and detaches", async () => {
	let generation = 10, mask = 1, stops = 0, starts = 0;
	const watch = createClipboardWatch(snapshot => {
		if (!snapshot) { stops++; return true; }
		if (snapshot[2]) starts++;
		snapshot[0] = generation;
		snapshot[1] = mask;
		return true;
	});
	const events: ClipboardChange[] = [];
	const add = (event: ClipboardChange) => events.push(event);
	const off = watch.subscribe(add);
	const off2 = watch.subscribe(add);
	try {
		await Bun.sleep(250);
		expect(events).toEqual([]);
		off2(); off2();
		for (const next of [1, 1, 15, 0]) {
			mask = next;
			generation++;
			await Bun.sleep(250);
		}
		expect(events.map(e => e.sequence)).toEqual([11, 12, 13, 14]);
		expect(events.map(e => e.formats)).toEqual([["text"], ["text"], ["text", "html", "image", "files"], []]);
		off(); off();
		expect([starts, stops]).toEqual([1, 1]);
		watch.subscribe(add)();
		expect([starts, stops]).toEqual([2, 2]);
	} finally { watch.stop(); }
});

test("missing metadata API fails without installing a timer", () => {
	expect(() => createClipboardWatch(() => false).subscribe(() => {})).toThrow("unavailable");
});
