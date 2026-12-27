import assert from 'node:assert/strict'

export function summarize(samples, count) {
  assert.equal(samples.error, undefined)
  assert.equal(samples.requests, 17 + count * 17)
  const metrics = { first_click_to_dom_ms: samples.first / 1000 }
  assert.ok(Number.isSafeInteger(samples.first) && samples.first >= 0)
  for (const [key, label, divisor] of [
    ['serial', 'sequential_rtt', 8000],
    ['batch', 'batch8', 1000],
    ['click', 'click_to_dom', 1000],
    ['frame', 'click_to_next_raf', 1000],
  ]) {
    const times = samples[key]
    assert.ok(Array.isArray(times) && times.length === count)
    assert.ok(times.every(n => Number.isSafeInteger(n) && n >= 0))
    const sorted = [...times].sort((a,b) => a - b)
    for (const percentile of [50, 95]) {
      metrics[label + '_p' + percentile + '_ms'] = sorted[Math.ceil(count * percentile / 100) - 1] / divisor
    }
  }
  const batchUs = samples.batch.reduce((sum, n) => sum + n, 0)
  assert.ok(batchUs > 0, 'WebView clock resolution insufficient')
  metrics.batch8_requests_per_second = 8 * count * 1e6 / batchUs
  return metrics
}
