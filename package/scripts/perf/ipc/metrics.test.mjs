import { test } from 'node:test'
import assert from 'node:assert/strict'
import { summarize } from './metrics.mjs'

const sample = {
  serial: [24_000, 8_000, 16_000],
  batch: [4_000, 2_000, 6_000],
  click: [1_000, 3_000, 2_000],
  frame: [34_000, 16_000, 17_000],
  requests: 68,
  first: 9_000,
}

test('derive per-request round trip, batch throughput and click timings in milliseconds', () => {
  assert.deepEqual(summarize(sample, 3), {
    first_click_to_dom_ms: 9,
    sequential_rtt_p50_ms: 2,
    sequential_rtt_p95_ms: 3,
    batch8_p50_ms: 4,
    batch8_p95_ms: 6,
    click_to_dom_p50_ms: 2,
    click_to_dom_p95_ms: 3,
    click_to_next_raf_p50_ms: 17,
    click_to_next_raf_p95_ms: 34,
    batch8_requests_per_second: 2000,
  })
})

test('reject incomplete, failed or invalid measurements', () => {
  for (const bad of [{ requests: 67 }, { error: 'timeout' }, { frame: [] },
    { batch: [0, 0, 0] }, { first: -1 }, { serial: [1, -1, 3] }]) {
    assert.throws(() => summarize({ ...sample, ...bad }, 3))
  }
})
