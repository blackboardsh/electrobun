import assert from "node:assert/strict";

// These are the existing Core tests, not replacement assertions. Keep native
// calling conventions, queued ownership and contended message ordering while
// the primary architecture runs the complete updater/Insights integration suite.
export const CORE_ARCHITECTURE_TESTS = Object.freeze([
  "window list ABI returns complete ordered snapshots and excludes closed or pending windows",
  "notification callback owns metadata until runtime releases it",
  "menu callback owns action bytes across menu removal and delayed consumption",
  "menu callback mode switches preserve the in-flight payload ownership",
  "menu dispatcher retains the original handler for every queued owner",
  "asynchronous runtime bridge payloads require explicit release",
  "global shortcut callback owns bytes until delayed runtime consumption",
  "callback mode changes do not change ownership of an in-flight payload",
  "contended host queue preserves every producer's message order",
  "contended asynchronous callbacks release their owned payloads",
]);

export function coreArchitectureFilterArgs(source) {
  const names = [...source.matchAll(/^\s*test\s+"([^"\n]+)"\s*\{/gm)].map(match => match[1]);
  for (const expected of CORE_ARCHITECTURE_TESTS) {
    assert.equal(names.filter(name => name === expected).length, 1,
      `Architecture Core test must exist exactly once: ${expected}`);
    // Zig's filters are substrings joined with OR. Reject a newly introduced
    // overlapping name rather than silently expanding the selected inventory.
    assert.deepEqual(names.filter(name => name.includes(expected)), [expected],
      `Architecture Core filter matches an unexpected test: ${expected}`);
  }
  return CORE_ARCHITECTURE_TESTS.flatMap(name => ["--test-filter", name]);
}

export function assertCoreArchitectureResults(stderr) {
  const lines = stderr.trimEnd().split(/\r?\n/);
  const count = CORE_ARCHITECTURE_TESTS.length;
  assert.ok(lines.at(-1) === `All ${count} tests passed.` ||
    lines.at(-1) === `${count} passed; 0 skipped; 0 failed.`,
  "Architecture Core tests require an exact passing summary with no skips or trailing errors");
  const results = lines.filter(line => /^\d+\/\d+ /.test(line));
  assert.equal(results.length, count, "Architecture Core results must contain every selected test exactly once");
  for (const [index, expected] of CORE_ARCHITECTURE_TESTS.entries()) {
    assert.equal(results[index], `${index + 1}/${count} main.test.${expected}...OK`,
      `Architecture Core result is missing, duplicated, skipped or unexpected: ${expected}`);
  }
}
