'use strict'

// Only packages extracted by backend-gate.py are loaded here. There are no
// deployment credentials and the HTTP clients use loopback exclusively.
const test = require('node:test')
const assert = require('node:assert/strict')
const { createRequire } = require('node:module')
const { once } = require('node:events')
const http = require('node:http')
const { join } = require('node:path')
const { spawnSync } = require('node:child_process')
const { randomUUID } = require('node:crypto')
const { Readable } = require('node:stream')
const service = createRequire(join(process.env.TRIAL_CANDIDATE_ROOT, 'index.js'))
const account = createRequire(join(process.env.TRIAL_ACCOUNT_ROOT, 'index.js'))
const source = 'A small translation sample'
const at = Date.parse('2026-12-15T04:00:00Z')
const owner = 'offline-member'
const env = { apiKey: 'fixture', baseURL: 'https://example.test/v1', model: 'local', gateway: 'https://auth.invalid' }
const verifyUser = async ({ token }) => token === 'test-user' ? { uid: owner, hasEligiblePhone: false } : null
const headers = { authorization: 'Bearer test-user' }
const usage = { prompt_tokens: 400, prompt_cache_hit_tokens: 100, completion_tokens: 5, total_tokens: 405 }
const message = { content: '小型翻译样例' }

async function pair(t, options = {}) {
  const { MemoryAccountStore } = service('./src/accountStore')
  const { createRequestListener } = service('./src/httpApp')
  const { restrictWorker } = service('./workerGate')
  const { dispatch } = account('./src/cloudEntry')
  const store = new MemoryAccountStore()
  const payloads = []
  const events = []
  const deps = { store, env, verifyUser, now: () => at,
    usageEvents: { insert: async x => events.push(x) },
    forward: async ({ payload }) => {
      payloads.push(payload)
      if (options.forward) return options.forward(payload)
      const body = { choices: [{ message, finish_reason: 'stop' }], usage }
      return payload.stream
        ? { status: 200, stream: Readable.from(['data: '+JSON.stringify(body)+'\n\ndata: [DONE]\n\n']) }
        : { status: 200, text: JSON.stringify(body) }
    } }
  const handler = restrictWorker(createRequestListener(deps), 'fixture-worker-key')
  const server = http.createServer({ maxHeaderSize: service('./src/trialPolicy').MAX_SOURCE_HEADER_BASE64 + 16384 }, handler)
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  t.after(() => { server.close(); server.closeAllConnections() })
  const send = (text, { path = '/v1/chat/completions', extra = {}, stream = false, user = text,
    system = 'Translate into Simplified Chinese (简体中文).' } = {}) =>
    fetch('http://127.0.0.1:'+server.address().port+path, {
      method: 'POST', headers: { ...headers, 'content-type': 'application/json', ...extra,
        'X-TranslateHUD-Source': Buffer.from(text).toString('base64') },
      body: JSON.stringify({ model: 'trial', messages: [{ role: 'system', content: system },
        { role: 'user', content: user }], temperature: 0.2, stream }) })
  const request = async (op, body) =>
    dispatch({ path: '/v1/trial/'+op, httpMethod: body ? 'POST' : 'GET',
               headers, body: body ? JSON.stringify(body) : '' }, deps)
  return { store, payloads, events, send, request }
}

test('standalone packages load their runtime dependencies, with no credential fallback', async () => {
  for (const src of [account, service]) {
    assert.equal(typeof src('@cloudbase/node-sdk').init, 'function')
    assert.equal(src('./src/sourceTokens').countSourceTokens(source), 4)
    assert.equal(src('./src/dailyQuota').DAILY_LIMIT, 3000)
  }
  const entry = account('./index')
  await assert.rejects(entry.main({}), /explicit CloudBase ledger/)
  const failed = spawnSync(process.execPath, [service.resolve('./index')], { env: {}, timeout: 3000 })
  assert.equal(failed.status, 1)
  assert.match(failed.stderr.toString(), /requires an explicit CloudBase ledger/)
})

test('an account can translate for free, redeem once and keep the same quota through both entries', async t => {
  const f = await pair(t)
  const initial = JSON.parse((await f.request('account')).body)
  assert.equal(initial.canRedeemInvite, true)
  assert.equal(initial.balanceMicroYuan, 0)
  assert.equal(initial.dailyTokens, 0)
  const screenshot = await f.send(source, { path: '/v1-screenshot/chat/completions' })
  assert.equal(screenshot.status, 200)
  const free = (await screenshot.json()).translatehud_trial
  assert.equal(free.dailyTokens, 4)
  assert.equal(free.dailyCharacters, free.dailyTokens)
  assert.equal(free.dailyLimit, 3000)
  assert.equal(free.chargedMicroYuan, 0)
  assert.equal(free.costMicroYuan, 644)
  assert.equal(screenshot.headers.get('x-trial-daily-tokens'), '4')
  const granted = await f.request('redeem', { code: 'translatehud-200' })
  assert.equal(granted.statusCode, 200)
  assert.equal(JSON.parse(granted.body).dailyTokens, 4)
  const second = await f.request('redeem', { code: 'translatehud-200' })
  assert.notEqual(second.statusCode, 200)
  const response = await f.send(source, { stream: true })
  const raw = await response.text()
  const items = raw.split('\n').filter(x => x.startsWith('data: {')).map(x => JSON.parse(x.slice(6)))
  const receipts = items.filter(x => x.translatehud_trial)
  assert.equal(receipts.length, 1)
  assert.ok(raw.endsWith('data: [DONE]\n\n'))
  const settled = receipts[0].translatehud_trial
  assert.equal(settled.chargedMicroYuan, 644)
  assert.equal(settled.balanceMicroYuan, 2000000 - 644)
  const current = JSON.parse((await f.request('account')).body)
  assert.equal(current.balanceMicroYuan, settled.balanceMicroYuan)
  assert.equal(current.dailyTokens, 4)
  assert.equal(current.displayNo, initial.displayNo)
  assert.deepEqual(f.events.map(e => e.chargedMicroYuan), [0, 644])
  assert.deepEqual(f.store.users.get(owner).inflight, [])
})

test('old plain streaming clients keep bare text while opted-in requests get only their indexed protocol', async t => {
  const f = await pair(t)
  const text = Array.from({ length: 12 }, (_, i) => 'A new sentence '+i).join('\n')
  const plain = 'Translate into English.'
  for (const system of [plain, plain+' Indexed lines v1.']) {
    const res = await f.send(text, { system, stream: true })
    assert.equal(res.status, 200)
    assert.match(await res.text(), /translatehud_trial/)
  }
  assert.equal(f.payloads[0].messages[1].content, text)
  assert.doesNotMatch(f.payloads[0].messages[0].content, /Indexed lines v1/)
  assert.match(f.payloads[1].messages[0].content, /Indexed lines v1/)
  assert.equal(f.payloads[1].messages[1].content.split('\n').length, 12)
  assert.match(f.payloads[1].messages[1].content, /^\[1\] A new sentence 0/)
  assert.equal(f.store.users.get(owner).dailyTokens, 2 * service('./src/sourceTokens').countSourceTokens(text))
})

test('large English selections use the new source unit limit, not raw characters or the old header cutoff', async t => {
  const f = await pair(t)
  const text = Array(1000).fill('international').join(' ')
  assert.ok(Buffer.from(text).toString('base64').length > 16384)
  const success = await f.send(text)
  assert.equal(success.status, 200)
  const receipt = (await success.json()).translatehud_trial
  assert.equal(receipt.dailyTokens, service('./src/sourceTokens').countSourceTokens(text))
  const blocked = await f.send(text + ' again')
  assert.equal(blocked.status, 400)
  assert.equal((await blocked.json()).error.code, 'trial_length_limit')
  assert.equal(f.payloads.length, 1)
  assert.equal(f.store.users.get(owner).dailyTokens, receipt.dailyTokens)
})

test('different source is refused and a code explanation never borrows a translation retry', async t => {
  const f = await pair(t)
  const id = randomUUID()
  const code = 'print("Hello")'
  const first = await f.send(code, { stream: true, extra: { 'x-translatehud-request-id': id } })
  assert.match(await first.text(), /retryRequestId/)
  const denied = await f.send(code, { user: code+' extra' })
  assert.equal(denied.status, 400)
  const second = await f.send(code, { stream: true,
    system: 'Explain what the following code does and its runtime effect in English.',
    extra: { 'x-translatehud-retry-of': id } })
  assert.equal(second.status, 409)
  assert.equal(f.payloads.length, 1)
  assert.equal(f.events.length, 1)
  assert.equal(f.store.users.get(owner).retryReceipts[0].used, false)
})
