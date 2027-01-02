import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import { test } from "node:test"
import vm from "node:vm"

// QML imports this file as a plain script, so it has no exports to import here.
const format = vm.createContext({})
vm.runInContext(readFileSync(new URL("../Format.js", import.meta.url), "utf8"), format)

const NOW = 1_800_000_000
const limit = (changes) => ({ left: 50, resetsAt: NOW + 1000, runsOutAt: null, lasts: false, ...changes })

test("axis ticks are round and cover the largest value", () => {
  assert.deepEqual([...format.axisTicks(13.58)], [0, 5, 10, 15])
  assert.deepEqual([...format.axisTicks(400)], [0, 100, 200, 300, 400])
  assert.deepEqual([...format.axisTicks(0)], [0, 1])
  assert.deepEqual([...format.axisTicks(5e-324)], [0, 1])
})

test("the pointer picks the closest sample, or the slot it is over", () => {
  assert.equal(format.nearest([10, 20, 40], 29), 1)
  assert.equal(format.nearest([], 5), -1)
  assert.equal(format.slotAt([10, 20, 40], 50, 39), 1)
  assert.equal(format.slotAt([10, 20, 40], 50, 50), -1)
  assert.equal(format.slotAt([10, 20, 40], 50, 9), -1)
})

test("countdowns show the two largest units", () => {
  assert.equal(format.countdown((4 * 24 + 16) * 3600), "4d 16h")
  assert.equal(format.countdown(109 * 60), "1h 49m")
  assert.equal(format.countdown(2 * 3600), "2h")
  assert.equal(format.countdown(59), "<1m")
  assert.equal(format.countdown(1e300), "999d")
})

test("percentages round down without hiding what is left", () => {
  assert.equal(format.wholePercent(99.9), 99)
  assert.equal(format.wholePercent(0.29 * 100), 29)
  assert.equal(format.wholePercent(0.4), -1)
  assert.equal(format.wholePercent(0), 0)
})

test("a limit says only what still holds now", () => {
  assert.equal(format.limitState(limit({ runsOutAt: NOW + 10 }), NOW), "runsOut")
  assert.equal(format.limitState(limit({ runsOutAt: NOW + 10 }), NOW + 20), "")
  assert.equal(format.limitState(limit({ lasts: true }), NOW), "lasts")
  assert.equal(format.limitState(limit({ left: 0 }), NOW), "usedUp")
  assert.equal(format.limitState(limit({ left: 0 }), NOW + 1000), "resetPassed")
  assert.equal(format.limitState(limit({ left: 0, resetsAt: null }), NOW), "usedUp")
})
