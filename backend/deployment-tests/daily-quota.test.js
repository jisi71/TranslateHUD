const test = require('node:test')
const assert = require('node:assert/strict')
const path = require('node:path')

const root = process.env.TRIAL_DAILY_QUOTA_ROOT
const testOptions = { skip: !root }

test('daily quota admits a user past 2,000 and blocks new requests at 3,000', testOptions, () => {
  const { dailyQuota } = require(path.join(root, 'src/dailyQuota'))
  const { acquireSlot, settleSlot } = require(path.join(root, 'src/inflight'))
  const now = Date.parse('2026-11-30T23:59:00+08:00')
  const day = dailyQuota(null, now).dailyDay
  const record = { displayNo: 1, balanceMicroYuan: 0, dailyDay: day, dailyTokens: 2990 }
  const held = acquireSlot(record, now, 10)
  assert.equal(held.ok, true)
  assert.equal(acquireSlot(held.record, now, 1).code, 'trial_daily_limit')
  const result = settleSlot(held.record, 100, held.slotId, now)
  assert.equal(result.dailyTokens, 3000)
  assert.equal(result.dailyLimit, 3000)
  assert.equal(result.chargedMicroYuan, 0)
  assert.equal(acquireSlot(result.record, now, 1).code, 'trial_daily_limit')
  assert.equal(dailyQuota(result.record, now + 60000).dailyTokens, 0)
})
