'use strict'

const test = require('node:test')
const assert = require('node:assert/strict')
const { mkdtempSync, rmSync } = require('node:fs')
const { tmpdir } = require('node:os')
const { join } = require('node:path')
const { dailyQuota, DAILY_LIMIT } = require('../src/dailyQuota')
const { countSourceTokens } = require('../src/sourceTokens')
const { MemoryAccountStore, FileAccountStore, TransactionalAccountStore } = require('../src/accountStore')
const { GIFT_MICRO_YUAN, normalizeRecord, quoteSource } = require('../src/trialPolicy')
const { acquireSlot, releaseSlot, settleSlot, INFLIGHT_LEASE_MS } = require('../src/inflight')

const now = Date.parse('2026-10-18T23:59:12+08:00')
const reset = Date.parse('2026-10-19T00:00:00+08:00')
const uid = 'test-user'
function free(used) {
  return { displayNo: 42, balanceMicroYuan: 0, giftGranted: false, dailyDay: '2026-10-18', dailyTokens: used }
}

test('source quota uses the pinned tokenizer without prompt wrapping or unit counting', () => {
  const fixtures = [
    ['Hello world', 2], ['你好', 1], ['中英 mixed\n𠮷 café', 9], ['🍎😀', 4],
    ['We shipped 12 boxes.', 6], ['Café e\u0301', 5], ['a  b\n\nx', 5],
    ['a'.repeat(160), 20], ['https://example.org/a?b=1', 9], ['A small translation sample', 4]
  ]
  for (const [text, tokens] of fixtures) assert.equal(countSourceTokens(text), tokens)
  const words = Array(201).fill('word').join(' ')
  assert.equal(words.length, 1004)
  assert.equal(quoteSource(words).units, 201)
  assert.equal(quoteSource(words).ok, true)
  assert.equal(quoteSource('中'.repeat(1001)).ok, false)
})

test('the last allowed translation may finish, but concurrent calls cannot spend reserved quota', () => {
  assert.equal(DAILY_LIMIT, 3000)
  const pending = acquireSlot(free(2990), now, 27)
  assert.equal(pending.ok, true)
  assert.equal(acquireSlot(pending.record, now, 1).code, 'trial_daily_limit')
  const complete = settleSlot(pending.record, 700, pending.slotId, now)
  assert.equal(complete.dailyTokens, 3017)
  assert.equal(complete.dailyCharacters, 3017)
  assert.equal(complete.costMicroYuan, 700)
  assert.equal(complete.chargedMicroYuan, 0)
  assert.equal(acquireSlot(complete.record, now, 1).code, 'trial_daily_limit')
  assert.throws(() => settleSlot(complete.record, 700, pending.slotId, now), /reservation missing/)
})

test('Beijing midnight drops only the previous day usage, including a late completion', () => {
  const pending = acquireSlot(free(2991), now, 9)
  assert.equal(dailyQuota(pending.record, now).dailyResetsAt, reset)
  const current = acquireSlot(pending.record, reset, 12)
  const today = settleSlot(current.record, 35, current.slotId, reset)
  const late = settleSlot(today.record, 135, pending.slotId, reset + 1)
  assert.equal(late.dailyTokens, 12)
  assert.equal(late.dailyDay, '2026-10-19')
  assert.equal(late.chargedMicroYuan, 0)
  assert.deepEqual(late.record.inflight, [])
})

test('free reservations expire or cancel without charges and do not leak into a paid slot', () => {
  const before = free(2999)
  const pending = acquireSlot(before, now, 8)
  const cancelled = releaseSlot(pending.record, pending.slotId)
  assert.equal(cancelled.dailyTokens, before.dailyTokens)
  assert.equal(acquireSlot(cancelled, now, 1).ok, true)
  const expired = acquireSlot(pending.record, now + INFLIGHT_LEASE_MS, 5)
  assert.equal(expired.record.inflight.length, 1)
  assert.notEqual(expired.slotId, pending.slotId)
  const paid = acquireSlot({ ...pending.record, balanceMicroYuan: 1 }, now, () => assert.fail('paid input tokenized'))
  assert.equal(paid.free, false)
  const settled = settleSlot(paid.record, 3000, paid.slotId, now)
  assert.equal(settled.chargedMicroYuan, 1)
  assert.equal(settled.dailyTokens, 2999)
  assert.equal(settled.record.inflight[0].id, pending.slotId)
})

test('three shared slots per account and no free quota consumed by rejected work', async () => {
  const store = new MemoryAccountStore()
  const calls = await Promise.all(Array.from({ length: 7 }, () => store.acquireInflight(uid, now, 25)))
  assert.equal(calls.filter(a => a.ok).length, 3)
  assert.equal(calls.filter(a => a.code === 'trial_concurrency').length, 4)
  assert.ok((await store.acquireInflight('other-user', now, 5)).ok)
  const first = calls.filter(a => a.ok)
  await Promise.all([store.releaseInflight(uid, first[1].slotId),
    store.settle(uid, 140, first[0].slotId, now), store.settle(uid, 270, first[2].slotId, now)])
  const saved = store.users.get(uid)
  assert.deepEqual(saved.inflight, [])
  assert.equal(saved.dailyTokens, 50)
  assert.equal(saved.balanceMicroYuan, 0)
})

test('redemption preserves earlier usage and the original funding of an outstanding request', async () => {
  const store = new MemoryAccountStore()
  store.users.set(uid, free(700))
  const held = await store.acquireInflight(uid, now, 23)
  const gift = await store.redeem(uid, 'translatehud-200', now + 10, {})
  assert.ok(gift.ok)
  assert.equal(gift.record.balanceMicroYuan, GIFT_MICRO_YUAN)
  const end = await store.settle(uid, 8200, held.slotId, now + 20)
  assert.equal(end.chargedMicroYuan, 0)
  assert.equal(end.balanceMicroYuan, GIFT_MICRO_YUAN)
  assert.equal(end.dailyTokens, 723)
  assert.equal((await store.redeem(uid, 'translatehud-200', now + 30, {})).ok, false)
  const paid = await store.acquireInflight(uid, now + 40, () => assert.fail('balance should be used'))
  const final = await store.settle(uid, 710, paid.slotId, now + 50)
  assert.equal(final.dailyTokens, 723)
  assert.equal(final.balanceMicroYuan, GIFT_MICRO_YUAN - 710)
})

test('account refresh and feedback preserve old balances, leases, daily counters and retry receipts', async () => {
  const store = new MemoryAccountStore()
  const id = '00112233-4455-4677-8899-aabbccddeeff'
  const old = { balanceFen: 4, displayNo: 68, dailyDay: '2026-10-18', dailyCharacters: 92, dailyTokens: 48,
    inflight: [{ id: 'legacy-slot', until: now + 1234 }],
    retryReceipts: [{ id, digest: 'e'.repeat(64), settledAt: now - 50, used: false }] }
  store.users.set(uid, old)
  await store.ensure(uid, now)
  await store.takeFeedback(uid, now)
  await store.releaseFeedback(uid, now)
  const actual = store.users.get(uid)
  assert.equal(actual.giftGranted, true)
  assert.equal(actual.balanceMicroYuan, 40000)
  for (const key of Object.keys(old)) assert.deepEqual(actual[key], old[key])
  const paid = await store.settle(uid, 300, 'legacy-slot', now)
  assert.equal(paid.chargedMicroYuan, 300)
  assert.equal(paid.balanceMicroYuan, 39700)
  assert.equal(paid.dailyTokens, 48)
})

test('file ledger restart retains the daily allowance and an outstanding reservation', async t => {
  const dir = mkdtempSync(join(tmpdir(), 'quota-ledger-'))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  const file = join(dir, 'ledger.json')
  const pending = await new FileAccountStore(file).acquireInflight(uid, now, 3010)
  assert.ok(pending.ok)
  const after = new FileAccountStore(file)
  assert.equal((await after.acquireInflight(uid, now, 1)).code, 'trial_daily_limit')
  const end = await after.settle(uid, 950, pending.slotId, now + 1)
  assert.equal(end.dailyTokens, 3010)
  assert.equal((await new FileAccountStore(file).ensure(uid, now)).record.dailyTokens, 3010)
})

test('two database workers racing for the last free request can reserve only once', async () => {
  let current = free(2998), revision = 0
  async function begin() {
    const expected = revision
    const snapshot = structuredClone(current)
    let next
    return {
      get: async () => snapshot,
      save: async (_uid, update) => { next = update },
      commit: async () => {
        if (revision !== expected) throw Object.assign(new Error('conflict'), { code: 'CONFLICT' })
        if (next) { current = structuredClone(next); revision++ }
      },
      rollback: async () => {}
    }
  }
  const workers = [new TransactionalAccountStore(begin), new TransactionalAccountStore(begin)]
  const results = await Promise.all(workers.map(store => store.acquireInflight(uid, now, 2)))
  assert.deepEqual(results.map(x => x.ok).sort(), [false, true])
  assert.equal(results.find(x => !x.ok).code, 'trial_daily_limit')
  const end = await workers[0].settle(uid, 300, results.find(x => x.ok).slotId, now)
  assert.equal(end.dailyTokens, 3000)
  assert.equal(current.dailyTokens, 3000)
  assert.deepEqual(current.inflight, [])
})

test('counting failure cannot admit an unmetered request or mutate the saved wallet', () => {
  const record = normalizeRecord(free(2345))
  const original = structuredClone(record)
  const denied = acquireSlot(record, now, () => { throw new Error('no tokenizer') })
  assert.equal(denied.status, 503)
  assert.deepEqual(record, original)
  assert.deepEqual(denied.record, original)
})
