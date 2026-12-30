'use strict'

// Compare the isolated public contracts, not strings from prompts or live accounts.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { randomUUID } = require('node:crypto')
const { createRequire } = require('node:module')
const { join } = require('node:path')
const { Readable } = require('node:stream')

const from = key => createRequire(join(process.env[key], 'index.js'))
const oldWorker = from('TRIAL_BASELINE_ROOT'), candidate = from('TRIAL_CANDIDATE_ROOT')
const oldAccount = from('TRIAL_ACCOUNT_BASELINE'), account = from('TRIAL_ACCOUNT_ROOT')
const time = Date.parse('2026-11-25T23:59:45+08:00')
const env = { apiKey: 'offline', model: 'fixture', gateway: 'https://account.invalid',
  baseURL: 'https://example.test/v1', TRIAL_AUTH_CACHE_TTL_MS: '0' }
const uid = 'isolated-member'
const verifyUser = async ({ token }) => token === 'offline' ? { uid, hasEligiblePhone: false } : null
const usage = { prompt_tokens: 372, prompt_cache_hit_tokens: 102, completion_tokens: 48, total_tokens: 420 }
const headers = { authorization: 'Bearer offline' }
const source = 'Restart the service after the migration.'
function ledger(load, record) {
  const store = new (load('./src/accountStore').MemoryAccountStore)()
  if (record) store.users.set(uid, structuredClone(record))
  return store
}
async function translate(load, store, { id, retry, stream = false, input = source, target = 'English',
  billed = input, extra = {}, responseUsage = usage, fail = false } = {}) {
  const events = []
  let calls = 0
  const user = stream ? input : JSON.stringify(input.split('\n').map((text, i) => ({ i, text })))
  const body = { model: 'trial', stream, temperature: retry ? 0.4 : 0.2, messages: [
    { role: 'system', content: 'Translate into '+target+'.'+(retry ? ' A previous attempt failed.' : '') },
    { role: 'user', content: user }
  ], ...(retry && { translatehud_quality_retry: true }) }
  const result = await load('./src/trialService').handleTranslate({
    env, store, now: () => time, verifyUser, usageEvents: { insert: async entry => events.push(entry) },
    headers: { ...headers, ...extra, 'X-TranslateHUD-Source': Buffer.from(billed).toString('base64'),
      ...(id && { [retry ? 'X-TranslateHUD-Retry-Of' : 'X-TranslateHUD-Request-Id']: id }) },
    rawBody: JSON.stringify(body),
    forward: async ({ payload }) => {
      calls++
      assert.equal(Boolean(payload.stream), stream)
      if (fail) return { status: 503 }
      const message = { role: 'assistant', content: 'Translated output' }
      if (!stream) return { status: 200, text: JSON.stringify({ choices: [{ message }], usage: responseUsage }) }
      const streamBody = 'data: '+JSON.stringify({ choices: [{ delta: message }] })+'\n\n'+
        'data: '+JSON.stringify({ choices: [], usage: responseUsage })+'\n\ndata: [DONE]\n\n'
      const bytes = Buffer.from(streamBody)
      return { status: 200, stream: Readable.from([bytes.subarray(0, 18), bytes.subarray(18)]) }
    }
  })
  let bodyText = result.body || ''
  if (result.stream) {
    for await (const part of result.stream) bodyText += part.toString()
    await result.release()
  }
  const receipt = (result.stream
    ? bodyText.split('\n').filter(line => line.startsWith('data: {')).map(line => JSON.parse(line.slice(6)))
    : [JSON.parse(bodyText)]).find(x => x.translatehud_trial)?.translatehud_trial
  return { calls, events, receipt, status: result.status, headers: result.headers, bodyText, saved: store.users.get(uid) }
}

test('legacy plain and indexed JSON requests preserve both free and paid ledger results and usage receipts', async () => {
  for (const stream of [false, true]) for (const balance of [0, 3, 2000000]) {
    const record = { balanceMicroYuan: balance, giftGranted: true, displayNo: 12,
      dailyDay: '2026-11-25', dailyTokens: 123, feedbackDay: '2026-11-25', feedbackCount: 3 }
    const args = { stream, id: randomUUID(), input: stream ? source : source+'\nKeep the original settings.' }
    const before = await translate(oldWorker, ledger(oldWorker, record), args)
    const after = await translate(candidate, ledger(candidate, record), args)
    assert.equal(before.status, 200)
    assert.equal(before.calls, 1)
    assert.equal(before.events.length, 1)
    assert.deepEqual(after, before)
  }
})

test('first request and free retry can straddle upgrade or rollback exactly once', async () => {
  for (const [left, right] of [[oldWorker, candidate], [candidate, oldWorker]]) {
    for (const stream of [false, true]) for (const balance of [0, 1000000]) {
      const id = randomUUID()
      const first = await translate(left, ledger(left, { balanceMicroYuan: balance, displayNo: 4 }), { id, stream })
      assert.equal(first.receipt.retryRequestId, id)
      const next = ledger(right, first.saved)
      const wrong = await translate(right, next, { id, retry: true, stream, target: 'French' })
      assert.equal(wrong.status, 409)
      assert.equal(wrong.calls, 0)
      const waived = await translate(right, next, { id, retry: true, stream })
      assert.equal(waived.status, 200)
      assert.equal(waived.calls, 1)
      assert.equal(waived.receipt.retryWaived, true)
      assert.equal(waived.receipt.chargedMicroYuan, 0)
      assert.equal(waived.receipt.dailyTokens, first.receipt.dailyTokens)
      assert.equal(waived.receipt.balanceMicroYuan, first.receipt.balanceMicroYuan)
      const replay = await translate(left, ledger(left, waived.saved), { id, retry: true, stream })
      assert.equal(replay.status, 409)
      assert.equal(replay.calls, 0)
    }
  }
})

test('paid, free and in-flight records survive both account service versions without migration', async () => {
  for (const balance of [0, 99, 2000000]) {
    const record = { displayNo: 123, giftGranted: false, dailyDay: '2026-11-25', dailyTokens: 2637,
      balanceMicroYuan: balance }
    const store = ledger(oldWorker, record)
    const lease = await store.acquireInflight(uid, time, 40)
    const states = []
    for (const version of [oldAccount, account]) {
      const db = ledger(version, store.users.get(uid))
      const dispatch = version('./src/cloudEntry').dispatch
      const get = await dispatch({ httpMethod: 'GET', path: '/v1/trial/account', headers },
        { store: db, env, verifyUser, now: () => time, usageEvents: {} })
      assert.equal(get.statusCode, 200)
      const user = JSON.parse(get.body)
      assert.equal(user.canRedeemInvite, true)
      assert.equal(user.dailyTokens, 2637)
      assert.equal(user.balanceMicroYuan, balance)
      assert.equal(user.dailyLimit, 3000)
      const worker = ledger(candidate, db.users.get(uid))
      const result = await worker.settle(uid, 8, lease.slotId, time)
      assert.equal(result.dailyTokens, balance > 0 ? 2637 : 2677)
      states.push({ user, result })
    }
    assert.deepEqual(states[0], states[1])
  }
})

test('unfunded accounts, old fen ledgers and daily limits behave identically after refresh and redemption', async () => {
  for (const record of [null, { balanceFen: 42, displayNo: 8 },
    { balanceFen: 0, displayNo: 9, giftGranted: false, dailyDay: '2026-11-25', dailyTokens: 3000 }]) {
    const states = []
    for (const load of [oldAccount, account]) {
      const store = ledger(load, record)
      const actions = []
      for (const op of ['account','redeem','account','redeem']) {
        const body = op === 'redeem' ? JSON.stringify({ code: 'translatehud-200' }) : ''
        const res = await load('./src/cloudEntry').dispatch({ httpMethod: body ? 'POST' : 'GET',
          path: '/v1/trial/'+op, body, headers }, { env, store, verifyUser, now: () => time, usageEvents: {} })
        const { error, ...details } = JSON.parse(res.body)
        actions.push([res.statusCode, error?.code, details])
      }
      assert.equal(actions[0][0], 200)
      assert.equal(actions[1][0], record?.balanceFen ? 409 : 200)
      assert.notEqual(actions[3][0], 200)
      states.push({ actions, account: store.users.get(uid), redeemCount: store.invite.redeemedCount })
    }
    assert.deepEqual(states[0], states[1])
  }
})

test('tokenizer parity covers mixed scripts, whitespace, punctuation and long source text', () => {
  const cases = ['Hello!', '今日は良い天気', '你好', 'A\u0301', 'one\ntwo\n \nthree', '⚠️', '매일',
    'https://example.test/?ref=1', '请检查 API token、v1.0.2 和 <tag>。', 'שָׁלוֹם', 'русский язык', 'سلام']
  for (let i = 0; i < 60; i++) {
    const text = cases[i % cases.length].repeat(1 + i % 7) + ' ' + cases[(i * 3 + 1) % cases.length]
    const oldCount = oldWorker('./src/sourceTokens').countSourceTokens(text)
    for (const load of [candidate, oldAccount, account]) {
      assert.equal(load('./src/sourceTokens').countSourceTokens(text), oldCount)
    }
  }
})

test('auth, malformed source, missing usage and provider errors never create extra charges', async () => {
  for (const args of [{ extra: { authorization: '' } }, { billed: 'not the requested text' },
                      { responseUsage: null }, { fail: true }, { stream: true, responseUsage: null }]) {
    const states = []
    for (const load of [oldWorker, candidate]) {
      const record = { balanceMicroYuan: 12, displayNo: 8, dailyTokens: 34, dailyDay: '2026-11-25' }
      const state = await translate(load, ledger(load, record), args)
      assert.equal(state.saved.balanceMicroYuan, 12)
      assert.equal(state.saved.dailyTokens, 34)
      assert.equal(state.saved.inflight?.length || 0, 0)
      assert.equal(state.events.length, 0)
      states.push(state)
    }
    assert.deepEqual(states[0], states[1])
  }
})
