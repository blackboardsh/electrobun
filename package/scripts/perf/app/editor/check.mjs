// Exercise the compiled guest against controlled editor values, without AppKit.
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";

const wasm = new WebAssembly.Module(readFileSync(process.argv[2]));
const source = readFileSync(0, "ascii");
const caret = source.indexOf("const entry_1000 = ");
assert.ok(caret > 0);

function fixture() {
  let value, title, changes = 0;
  function string(ptr) {
    const bytes = Buffer.from(guest.memory.buffer);
    return bytes.toString("utf16le", ptr, ptr + bytes.readUInt32LE(ptr - 4));
  }
  const {exports: guest} = new WebAssembly.Instance(wasm, {
    env: {abort() { assert.fail("guest aborted"); }},
    hop: {
      size() {}, window() {}, text() {},
      readValue(id, ptr, capacity) {
        assert.equal(string(id), "code");
        assert.ok(value.length <= capacity);
        return Buffer.from(guest.memory.buffer).write(value, ptr, capacity, "ascii");
      },
      setTitle(ptr) { title = string(ptr); changes++; }
    }
  });
  guest.start();
  const automatic = process.argv[3] === "--windows-hit-test";
  assert.equal(typeof guest.probeHit, automatic ? "function" : "undefined");
  if (automatic) {
    guest.probeHit();
    guest.probeHit();
    assert.equal(title, "Spark pointer ready");
    assert.equal(changes, 1);
  }
  return next => {
    value = next;
    title = undefined;
    guest.edited();
    if (automatic) guest.probeHit();
    return title;
  };
}

const edit = fixture();
const insert = text => source.slice(0, caret) + text + source.slice(caret);
for (let n = 1; n <= 21; n++) {
  assert.equal(edit(insert("x".repeat(n))), "Spark probe " + n);
}
for (const invalid of [source, source + "x", insert("y"), insert("xx"),
                       insert("x").replace("entry_1000", "entry_1001")]) {
  assert.equal(fixture()(invalid), "Spark edit mismatch");
}
