import { expect, test } from "bun:test";
import { base64ToUint8Array, uint8ArrayToBase64 } from "./encryption";

test("RPC base64 agrees with an independent codec across chunk boundaries", () => {
  for (const length of [0, 1, 2, 3, 255, 32767, 32768, 32769, 65535, 65536, 200000]) {
    const backing = Uint8Array.from({ length: length + 13 }, (_, index) => (index * 31 + 17) & 255);
    const bytes = backing.subarray(7, 7 + length);
    const expected = Buffer.from(bytes).toString("base64");
    expect(uint8ArrayToBase64(bytes)).toBe(expected);
    expect(base64ToUint8Array(expected)).toEqual(bytes);
  }
  expect(() => base64ToUint8Array("not base64 !")).toThrow();
});
