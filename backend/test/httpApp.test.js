'use strict'

const test = require('node:test')
const assert = require('node:assert/strict')
const http = require('http')
const { PassThrough } = require('stream')
const { MemoryAccountStore } = require('../src/accountStore')
const { createRequestListener } = require('../src/httpApp')
const { GIFT_FEN, GIFT_MICRO_YUAN, MESSAGES, MICRO_YUAN_PER_FEN } = require('../src/trialPolicy')
const { prepareUpstreamPayload } = require('../src/upstream')

function sourceHeader(text) {
  return Buffer.from(text, 'utf8').toString('base64')
}

function modelJSON(content, usage = { prompt_tokens: 1, completion_tokens: 1, total_tokens: 2 }) {
  return JSON.stringify({
    choices: [{ message: { content }, finish_reason: 'stop' }],
    usage
  })
}

async function grant(store, uid = 'uid-1') {
  const saved = await store.redeem(uid, 'translatehud-200', 1, {})
  assert.equal(saved.ok, true)
  return saved
}

function listen(store, options = {}) {
  const calls = []
  const env = {
    envId: 'translatehud-d4gl951eo8bef4702',
    gateway: 'https://translatehud-d4gl951eo8bef4702.api.tcloudbasegateway.com',
    apiKey: 'server-secret-key',
    baseURL: 'https://api.deepseek.com/v1',
    model: 'server-model',
    ...options.env
  }
  const verifyUser = options.verifyUser || (async ({ token }) => {
    if (token !== 'good-token') throw new Error('nope')
    return { uid: 'uid-1' }
  })
  const inner = options.forward || (async ({ signal }) => {
    if (signal && signal.aborted) {
      throw new Error('request body completion aborted the upstream call')
    }
    return {
      status: 200,
      text: modelJSON('你好')
    }
  })
  const forward = async (args) => {
    calls.push({ endpoint: args.endpoint, apiKey: args.apiKey, payload: args.payload })
    return inner(args)
  }
  const server = http.createServer(createRequestListener({
    store,
    env,
    verifyUser,
    forward,
    now: () => 1234
  }))
  return new Promise((resolve) => {
    server.listen(0, '127.0.0.1', () => {
      const { port } = server.address()
      resolve({
        server,
        calls,
        base: `http://127.0.0.1:${port}`
      })
    })
  })
}

async function request(base, path, { token, source, body, method } = {}) {
  const payload = body == null ? null : Buffer.from(JSON.stringify(body))
  const response = await fetch(`${base}${path}`, {
    method: method || 'POST',
    headers: {
      'Content-Type': 'application/json',
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
      ...(source != null ? { 'X-TranslateHUD-Source': sourceHeader(source) } : {})
    },
    body: payload
  })
  const text = await response.text()
  let json = null
  try { json = JSON.parse(text) } catch { json = null }
  return { status: response.status, text, json, headers: response.headers }
}

test('account call does not gift, and a second call still does not', async () => {
  const store = new MemoryAccountStore()
  const { server, base } = await listen(store)
  try {
    const first = await request(base, '/v1/trial/account', { token: 'good-token', body: {} })
    assert.equal(first.status, 200)
    assert.equal(first.json.giftedNow, false)
    assert.equal(first.json.balanceMicroYuan, 0)
    assert.equal(first.json.balanceFen, 0)
    assert.equal(first.json.giftMicroYuan, 0)
    assert.equal(first.json.inviteRedeemed, false)
    assert.equal(first.json.userId, 'uid-1')
    assert.equal(first.json.displayNo, 1)
    assert.equal(first.json.displayId, '00001')

    const second = await request(base, '/v1/trial/account', { token: 'good-token', body: {} })
    assert.equal(second.json.giftedNow, false)
    assert.equal(second.json.balanceMicroYuan, 0)
    assert.equal(second.json.inviteRedeemed, false)
    assert.equal(second.json.displayNo, 1)
    assert.equal(second.json.displayId, '00001')
    assert.equal(second.json.userId, 'uid-1')
  } finally {
    server.close()
  }
})

test('trial translation bills the source, hides the server key, and lowers the balance', async () => {
  const store = new MemoryAccountStore()
  await grant(store)
  const { server, base, calls } = await listen(store)
  try {
    const result = await request(base, '/v1/chat/completions', {
      token: 'good-token',
      source: '你好世界',
      body: {
        model: 'client-model',
        messages: [
          {
            role: 'system',
            content: 'You are a translation engine. Translate the user\'s input into English. SENTINEL_DO_NOT_FORWARD'
          },
          { role: 'user', content: '你好世界' }
        ]
      }
    })
    assert.equal(result.status, 200)
    assert.equal(result.headers.get('x-trial-cost-micro-yuan'), '10')
    assert.equal(result.headers.get('x-trial-charged-micro-yuan'), '10')
    assert.equal(result.headers.get('x-trial-balance-micro-yuan'), String(GIFT_MICRO_YUAN - 10))
    assert.equal(result.headers.get('x-trial-cost-fen'), '0')
    assert.equal(result.headers.get('x-trial-charged-fen'), '0')
    assert.equal(result.headers.get('x-trial-balance-fen'), String(GIFT_FEN))
    assert.equal(result.json.translatehud_trial.costMicroYuan, 10)
    assert.equal(result.json.translatehud_trial.costFen, 0)
    assert.equal(result.json.translatehud_trial.balanceMicroYuan, GIFT_MICRO_YUAN - 10)
    assert.equal(result.json.translatehud_trial.balanceFen, GIFT_FEN)
    assert.equal(calls[0].payload.stream_options, undefined)
    assert.equal(calls.length, 1)
    assert.equal(calls[0].apiKey, 'server-secret-key')
    assert.equal(calls[0].payload.model, 'server-model')
    assert.equal(calls[0].endpoint, 'https://api.deepseek.com/v1/chat/completions')
    const forwarded = JSON.stringify(calls[0].payload)
    assert.equal(forwarded.includes('good-token'), false)
    assert.equal(forwarded.includes('SENTINEL_DO_NOT_FORWARD'), false)
    assert.equal(forwarded.includes('你好世界'), true)
    assert.match(calls[0].payload.messages[0].content, /into English/)
    assert.equal(calls[0].payload.thinking.type, 'disabled')
    const saved = await store.ensure('uid-1')
    assert.equal(saved.giftedNow, false)
    assert.equal(saved.record.balanceMicroYuan, GIFT_MICRO_YUAN - 10)
    assert.equal(saved.record.balanceFen, GIFT_FEN)
  } finally {
    server.close()
  }
})

test('500, 501 and 1000 graphemes reach the translation service', async () => {
  const store = new MemoryAccountStore()
  await grant(store)
  const { server, base, calls } = await listen(store)
  try {
    for (const length of [500, 501, 1000]) {
      const source = '字'.repeat(length)
      const result = await request(base, '/v1/chat/completions', {
        token: 'good-token',
        source,
        body: { model: 'client-model', messages: [{ role: 'user', content: source }] }
      })
      assert.equal(result.status, 200, `source length ${length}`)
    }
    assert.equal(calls.length, 3)
  } finally {
    server.close()
  }
})

test('200 English words, a markdown link with a long URL, and a bare URL reach the service', async () => {
  const store = new MemoryAccountStore()
  await grant(store)
  const { server, base, calls } = await listen(store)
  try {
    const words = Array.from({ length: 200 }, () => 'translation').join(' ')
    const link = `Read [the notes](https://example.com/${'a'.repeat(5000)}) before the meeting.`
    const bare = `See https://example.com/${'b'.repeat(5000)} today`
    for (const source of [words, link, bare]) {
      const result = await request(base, '/v1/chat/completions', {
        token: 'good-token',
        source,
        body: { model: 'client-model', messages: [{ role: 'user', content: source }] }
      })
      assert.equal(result.status, 200, source.slice(0, 40))
    }
    assert.equal(calls.length, 3)
  } finally {
    server.close()
  }
})

test('1001 English words are rejected and a long uncounted URL does not trip the old header cap', async () => {
  const store = new MemoryAccountStore()
  await grant(store)
  const { server, base, calls } = await listen(store)
  try {
    const tooMany = Array.from({ length: 1001 }, () => 'word').join(' ')
    const rejected = await request(base, '/v1/chat/completions', {
      token: 'good-token',
      source: tooMany,
      body: { model: 'client-model', messages: [] }
    })
    assert.equal(rejected.status, 400)
    assert.equal(rejected.json.error.code, 'trial_length_limit')
    assert.equal(rejected.json.error.message, MESSAGES.length)

    const withURL = `Hello https://example.com/${'c'.repeat(7000)}`
    const encoded = Buffer.from(withURL, 'utf8').toString('base64')
    assert.ok(encoded.length > 8192)
    assert.ok(encoded.length < 16 * 1024)
    const allowed = await request(base, '/v1/chat/completions', {
      token: 'good-token',
      source: withURL,
      body: { model: 'client-model', messages: [{ role: 'user', content: withURL }] }
    })
    assert.equal(allowed.status, 200)
    assert.equal(calls.length, 1)
  } finally {
    server.close()
  }
})

test('over 1000 graphemes is rejected, the upstream is not called, and nothing is gifted or charged', async () => {
  const store = new MemoryAccountStore()
  const { server, base, calls } = await listen(store)
  try {
    const source = '字'.repeat(1001)
    const result = await request(base, '/v1/chat/completions', {
      token: 'good-token',
      source,
      body: { model: 'client-model', messages: [] }
    })
    assert.equal(result.status, 400)
    assert.equal(result.json.error.code, 'trial_length_limit')
    assert.equal(result.json.error.message, MESSAGES.length)
    assert.equal(result.text.includes('字'.repeat(50)), false)
    assert.equal(calls.length, 0)
    assert.equal(store.users.has('uid-1'), false)
  } finally {
    server.close()
  }
})

test('an exhausted balance and daily allowance do not call the upstream', async () => {
  const store = new MemoryAccountStore()
  await grant(store)
  await store.charge('uid-1', GIFT_MICRO_YUAN)
  Object.assign(store.users.get('uid-1'), { dailyDay: '1970-01-01', dailyTokens: 3000 })
  const { server, base, calls } = await listen(store)
  try {
    const result = await request(base, '/v1/chat/completions', {
      token: 'good-token',
      source: '你好',
      body: { model: 'm', messages: [{ role: 'user', content: '你好' }] }
    })
    assert.equal(result.status, 429)
    assert.equal(result.json.error.code, 'trial_daily_limit')
    assert.match(result.json.error.message, /今日免费额度已用完/)
    assert.equal(calls.length, 0)
    const saved = await store.ensure('uid-1')
    assert.equal(saved.record.dailyTokens, 3000)
    assert.equal(saved.record.balanceMicroYuan, 0)
    assert.equal(saved.record.balanceFen, 0)
  } finally {
    server.close()
  }
})

test('a short balance still calls the upstream and settlement stops at zero', async () => {
  const store = new MemoryAccountStore()
  await grant(store)
  await store.charge('uid-1', GIFT_MICRO_YUAN - MICRO_YUAN_PER_FEN)
  const { server, base, calls } = await listen(store, {
    forward: async () => ({
      status: 200,
      text: modelJSON('你好', {
        prompt_tokens: 1_000_000,
        completion_tokens: 0,
        total_tokens: 1_000_000
      })
    })
  })
  try {
    const source = '字'.repeat(20)
    const result = await request(base, '/v1/chat/completions', {
      token: 'good-token',
      source,
      body: { model: 'm', messages: [{ role: 'user', content: source }] }
    })
    assert.equal(result.status, 200)
    assert.equal(calls.length, 1)
    assert.equal(result.headers.get('x-trial-cost-micro-yuan'), String(GIFT_MICRO_YUAN))
    assert.equal(result.headers.get('x-trial-charged-micro-yuan'), String(MICRO_YUAN_PER_FEN))
    assert.equal(result.headers.get('x-trial-balance-micro-yuan'), '0')
    assert.equal(result.headers.get('x-trial-cost-fen'), '200')
    assert.equal(result.headers.get('x-trial-charged-fen'), '1')
    assert.equal(result.headers.get('x-trial-balance-fen'), '0')
    assert.equal(result.json.translatehud_trial.clamped, undefined)
    const saved = await store.ensure('uid-1')
    assert.equal(saved.record.balanceMicroYuan, 0)
    assert.equal(saved.record.balanceFen, 0)
  } finally {
    server.close()
  }
})

test('a finished response without usage is not billed', async () => {
  const store = new MemoryAccountStore()
  await grant(store)
  const { server, base, calls } = await listen(store, {
    forward: async () => ({
      status: 200,
      text: JSON.stringify({ choices: [{ message: { content: '你好' } }] })
    })
  })
  try {
    const result = await request(base, '/v1/chat/completions', {
      token: 'good-token',
      source: '你好',
      body: { model: 'm', messages: [{ role: 'user', content: '你好' }] }
    })
    assert.equal(result.status, 502)
    assert.equal(result.json.error.code, 'trial_usage_missing')
    assert.equal(result.json.error.message, MESSAGES.usageMissing)
    assert.equal(calls.length, 1)
    const saved = await store.ensure('uid-1')
    assert.equal(saved.record.balanceMicroYuan, GIFT_MICRO_YUAN)
    assert.equal(saved.record.balanceFen, GIFT_FEN)
  } finally {
    server.close()
  }
})

test('one cache-hit token is not forced up to 1 fen', async () => {
  const store = new MemoryAccountStore()
  await grant(store)
  const { server, base, calls } = await listen(store, {
    forward: async () => ({
      status: 200,
      text: modelJSON('你好', {
        prompt_tokens: 1,
        completion_tokens: 0,
        total_tokens: 1,
        prompt_cache_hit_tokens: 1
      })
    })
  })
  try {
    const result = await request(base, '/v1/chat/completions', {
      token: 'good-token',
      source: '你好',
      body: { model: 'm', messages: [{ role: 'user', content: '你好' }] }
    })
    assert.equal(result.status, 200)
    assert.equal(calls.length, 1)
    assert.equal(result.headers.get('x-trial-cost-micro-yuan'), '0')
    assert.equal(result.headers.get('x-trial-cost-fen'), '0')
    assert.equal(result.json.translatehud_trial.costMicroYuan, 0)
    const saved = await store.ensure('uid-1')
    assert.equal(saved.record.balanceMicroYuan, GIFT_MICRO_YUAN)
  } finally {
    server.close()
  }
})

test('a sub-fen remainder still starts a call and the ledger keeps the remainder', async () => {
  const store = new MemoryAccountStore()
  await grant(store)
  await store.charge('uid-1', GIFT_MICRO_YUAN - 100)
  const { server, base, calls } = await listen(store)
  try {
    const result = await request(base, '/v1/chat/completions', {
      token: 'good-token',
      source: '你好',
      body: { model: 'm', messages: [{ role: 'user', content: '你好' }] }
    })
    assert.equal(result.status, 200)
    assert.equal(calls.length, 1)
    assert.equal(result.headers.get('x-trial-cost-micro-yuan'), '10')
    assert.equal(result.headers.get('x-trial-charged-micro-yuan'), '10')
    assert.equal(result.headers.get('x-trial-balance-micro-yuan'), '90')
    assert.equal(result.headers.get('x-trial-cost-fen'), '0')
    assert.equal(result.headers.get('x-trial-balance-fen'), '0')
    const saved = await store.ensure('uid-1')
    assert.equal(saved.record.balanceMicroYuan, 90)
    assert.equal(saved.record.balanceFen, 0)
  } finally {
    server.close()
  }
})

test('a bad token price refuses before the upstream call and does not gift', async () => {
  const store = new MemoryAccountStore()
  const { server, base, calls } = await listen(store, {
    env: { TRIAL_PRICE_OUTPUT_YUAN_PER_MILLION: 'nope' }
  })
  try {
    const result = await request(base, '/v1/chat/completions', {
      token: 'good-token',
      source: '你好',
      body: { model: 'm', messages: [{ role: 'user', content: '你好' }] }
    })
    assert.equal(result.status, 503)
    assert.equal(result.json.error.code, 'trial_not_configured')
    assert.equal(calls.length, 0)
    assert.equal(store.users.has('uid-1'), false)
  } finally {
    server.close()
  }
})

test('upstream failure does not charge', async () => {
  const store = new MemoryAccountStore()
  await grant(store)
  const { server, base } = await listen(store, {
    forward: async () => ({ status: 500, text: '{"error":{"message":"secret upstream"}}' })
  })
  try {
    const result = await request(base, '/v1/chat/completions', {
      token: 'good-token',
      source: '你好',
      body: { model: 'm', messages: [{ role: 'user', content: '你好' }] }
    })
    assert.equal(result.status, 502)
    assert.equal(result.json.error.code, 'trial_upstream')
    assert.equal(result.text.includes('secret upstream'), false)
    const saved = await store.ensure('uid-1')
    assert.equal(saved.record.balanceMicroYuan, GIFT_MICRO_YUAN)
    assert.equal(saved.record.balanceFen, GIFT_FEN)
  } finally {
    server.close()
  }
})

test('reading the request body does not cancel the upstream call', async () => {
  const store = new MemoryAccountStore()
  await grant(store)
  let abortedDuringCall = true
  const { server, base } = await listen(store, {
    forward: async ({ signal }) => {
      await new Promise((resolve) => setTimeout(resolve, 40))
      abortedDuringCall = Boolean(signal && signal.aborted)
      return {
        status: 200,
        text: modelJSON('ok')
      }
    }
  })
  try {
    const result = await request(base, '/v1/chat/completions', {
      token: 'good-token',
      source: '你好',
      body: { model: 'client', messages: [{ role: 'user', content: '你好' }] }
    })
    assert.equal(result.status, 200)
    assert.equal(abortedDuringCall, false)
    const saved = await store.ensure('uid-1')
    assert.equal(saved.record.balanceMicroYuan, GIFT_MICRO_YUAN - 10)
    assert.equal(saved.record.balanceFen, GIFT_FEN)
  } finally {
    server.close()
  }
})

test('closing the client before usage arrives does not charge', async () => {
  const store = new MemoryAccountStore()
  await grant(store)
  const stream = new PassThrough()
  const { server, base } = await listen(store, {
    forward: async () => {
      setTimeout(() => {
        stream.write('data: {"choices":[{"delta":{"content":"你"}}]}\n\n')
      }, 15)
      return { status: 200, stream }
    }
  })
  const controller = new AbortController()
  try {
    const response = await fetch(`${base}/v1/chat/completions`, {
      method: 'POST',
      headers: {
        Authorization: 'Bearer good-token',
        'Content-Type': 'application/json',
        'X-TranslateHUD-Source': sourceHeader('Hi')
      },
      body: JSON.stringify({ model: 'client', stream: true, messages: [{ role: 'user', content: 'Hi' }] }),
      signal: controller.signal
    })
    assert.equal(response.status, 200)
    const reader = response.body.getReader()
    let seen = ''
    while (!seen.includes('你')) {
      const chunk = await reader.read()
      if (chunk.done) break
      seen += Buffer.from(chunk.value).toString('utf8')
    }
    controller.abort()
    try { await reader.read() } catch { /* client is gone */ }
    await new Promise((resolve) => setTimeout(resolve, 40))
    stream.destroy(new Error('upstream reset after the client left'))
    await new Promise((resolve) => setTimeout(resolve, 40))
    const saved = await store.ensure('uid-1')
    assert.equal(saved.record.balanceMicroYuan, GIFT_MICRO_YUAN)
    assert.equal(saved.record.balanceFen, GIFT_FEN)
  } finally {
    controller.abort()
    server.close()
  }
})

test('streaming proxy lets the client read the first chunk before the upstream finishes', async () => {
  const store = new MemoryAccountStore()
  await grant(store)
  let release
  const gate = new Promise((resolve) => { release = resolve })
  const stream = new PassThrough()
  const { server, base } = await listen(store, {
    forward: async ({ payload, apiKey }) => {
      assert.equal(payload.stream, true)
      assert.deepEqual(payload.stream_options, { include_usage: true })
      assert.equal(apiKey, 'server-secret-key')
      assert.equal(payload.messages.find((message) => message.role === 'user').content, 'Hi')
      setTimeout(() => {
        stream.write('data: {"choices":[{"delta":{"content":"你"}}]}\n\n')
      }, 10)
      gate.then(() => {
        stream.write('data: {"choices":[],"usage":{"prompt_tokens":1,"completion_tokens":1,"total_tokens":2}}\n\n')
        stream.write('data: [DONE]\n\n')
        stream.end()
      })
      return { status: 200, stream }
    }
  })
  try {
    const response = await fetch(`${base}/v1/chat/completions`, {
      method: 'POST',
      headers: {
        Authorization: 'Bearer good-token',
        'Content-Type': 'application/json',
        'X-TranslateHUD-Source': sourceHeader('Hi')
      },
      body: JSON.stringify({ model: 'client', stream: true, messages: [{ role: 'user', content: 'Hi' }] })
    })
    assert.equal(response.status, 200)
    assert.equal(response.headers.get('content-type').includes('text/event-stream'), true)
    const reader = response.body.getReader()
    const decoder = new TextDecoder()
    let seen = ''
    const first = await Promise.race([
      (async () => {
        while (!seen.includes('你')) {
          const chunk = await reader.read()
          if (chunk.done) break
          seen += decoder.decode(chunk.value)
        }
        return seen
      })(),
      new Promise((_, reject) => setTimeout(() => reject(new Error('response was buffered')), 1000))
    ])
    assert.match(first, /你/)
    release()
    while (true) {
      const chunk = await reader.read()
      if (chunk.done) break
      seen += decoder.decode(chunk.value)
    }
    assert.match(seen, /\[DONE\]/)
    assert.match(seen, /translatehud_trial/)
    assert.match(seen, /"costMicroYuan":10/)
    assert.match(seen, /"costFen":0/)
    assert.ok(seen.indexOf('translatehud_trial') < seen.lastIndexOf('[DONE]'))
    const saved = await store.ensure('uid-1')
    assert.equal(saved.record.balanceMicroYuan, GIFT_MICRO_YUAN - 10)
    assert.equal(saved.record.balanceFen, GIFT_FEN)
  } finally {
    release()
    server.close()
  }
})

test('a finished stream without usage does not charge', async () => {
  const store = new MemoryAccountStore()
  await grant(store)
  const stream = new PassThrough()
  const { server, base } = await listen(store, {
    forward: async () => {
      stream.end('data: {"choices":[{"delta":{"content":"你"},"finish_reason":"stop"}]}\n\n')
      return { status: 200, stream }
    }
  })
  try {
    const response = await fetch(`${base}/v1/chat/completions`, {
      method: 'POST',
      headers: {
        Authorization: 'Bearer good-token',
        'Content-Type': 'application/json',
        'X-TranslateHUD-Source': sourceHeader('Hi')
      },
      body: JSON.stringify({ model: 'client', stream: true, messages: [{ role: 'user', content: 'Hi' }] })
    })
    assert.equal(response.status, 200)
    const text = await response.text()
    assert.match(text, /你/)
    assert.match(text, /trial_usage_missing/)
    assert.equal(text.includes('[DONE]'), false)
    const saved = await store.ensure('uid-1')
    assert.equal(saved.record.balanceMicroYuan, GIFT_MICRO_YUAN)
    assert.equal(saved.record.balanceFen, GIFT_FEN)
  } finally {
    server.close()
  }
})

test('missing translation key refuses before charging', async () => {
  const store = new MemoryAccountStore()
  const { server, base, calls } = await listen(store, { env: { apiKey: '' } })
  try {
    const result = await request(base, '/v1/chat/completions', {
      token: 'good-token',
      source: '你好',
      body: { model: 'm', messages: [] }
    })
    assert.equal(result.status, 503)
    assert.equal(result.json.error.code, 'trial_not_configured')
    assert.equal(calls.length, 0)
    assert.equal(store.users.has('uid-1'), false)
  } finally {
    server.close()
  }
})

test('cloud function dispatch reads the account without gifting', async () => {
  const { dispatch } = require('../src/cloudEntry')
  const store = new MemoryAccountStore()
  const env = {
    envId: 'translatehud-d4gl951eo8bef4702',
    gateway: 'https://translatehud-d4gl951eo8bef4702.api.tcloudbasegateway.com',
    apiKey: 'server-secret-key',
    baseURL: 'https://api.deepseek.com/v1',
    model: 'server-model'
  }
  const result = await dispatch({
    httpMethod: 'POST',
    path: '/v1/trial/account',
    headers: { Authorization: 'Bearer good-token' },
    body: '{}'
  }, {
    store,
    env,
    verifyUser: async () => ({ uid: 'uid-9' }),
    now: () => 1
  })
  assert.equal(result.statusCode, 200)
  const body = JSON.parse(result.body)
  assert.equal(body.giftedNow, false)
  assert.equal(body.balanceMicroYuan, 0)
  assert.equal(body.balanceFen, 0)
  assert.equal(body.inviteRedeemed, false)
  assert.equal(body.userId, 'uid-9')
  assert.equal(body.displayNo, 1)
  assert.equal(body.displayId, '00001')
})

test('a database failure becomes trial_store and hides the driver message', async () => {
  const store = {
    async ensure() {
      const error = new Error('secret-db-detail')
      error.code = 'DATABASE_COLLECTION_NOT_EXIST'
      throw error
    }
  }
  const { server, base, calls } = await listen(store)
  try {
    const result = await request(base, '/v1/trial/account', { token: 'good-token', body: {} })
    assert.equal(result.status, 503)
    assert.equal(result.json.error.code, 'trial_store')
    assert.equal(result.json.error.message, MESSAGES.store)
    assert.equal(result.text.includes('secret-db-detail'), false)
    assert.equal(result.text.includes('DATABASE_COLLECTION_NOT_EXIST'), false)
    assert.equal(calls.length, 0)
  } finally {
    server.close()
  }
})

test('cloud dispatch turns an unexpected throw into trial_store', async () => {
  const { dispatch } = require('../src/cloudEntry')
  const result = await dispatch({
    httpMethod: 'POST',
    path: '/v1/trial/account',
    headers: { Authorization: 'Bearer good-token' },
    body: '{}'
  }, {
    get store() {
      throw Object.assign(new Error('secret-db-detail'), { code: 'BOOM' })
    },
    verifyUser: async () => ({ uid: 'uid-1' })
  })
  assert.equal(result.statusCode, 503)
  const body = JSON.parse(result.body)
  assert.equal(body.error.code, 'trial_store')
  assert.equal(body.error.message, MESSAGES.store)
  assert.equal(result.body.includes('secret-db-detail'), false)
})

test('a short billed source cannot carry a different or oversized prompt', async () => {
  const store = new MemoryAccountStore()
  const { server, base, calls } = await listen(store)
  const novel = 'X'.repeat(20000)
  const cases = [
    {
      source: 'Hi',
      body: { model: 'client', messages: [{ role: 'user', content: `Hi\n${novel}` }] }
    },
    {
      source: 'Hi',
      body: {
        model: 'client',
        messages: [
          { role: 'system', content: novel },
          { role: 'user', content: 'Please translate this other document instead.' }
        ]
      }
    },
    {
      source: 'Hi',
      body: {
        model: 'client',
        messages: [
          { role: 'system', content: novel },
          { role: 'user', content: 'Hi' }
        ]
      }
    },
    {
      source: 'Hi',
      body: {
        model: 'client',
        messages: [{ role: 'user', content: 'Hi' }],
        document: novel
      }
    }
  ]
  try {
    for (const item of cases) {
      const result = await request(base, '/v1/chat/completions', {
        token: 'good-token',
        source: item.source,
        body: item.body
      })
      assert.equal(result.status, 400)
      assert.equal(result.json.error.code, 'trial_body')
      assert.equal(result.json.error.message, MESSAGES.body)
      assert.equal(result.text.includes(novel.slice(0, 40)), false)
    }
    assert.equal(calls.length, 0)
    assert.equal(store.users.has('uid-1'), false)
  } finally {
    server.close()
  }
})

test('prepareUpstreamPayload overwrites the client model and keeps only the billed source', () => {
  const prepared = prepareUpstreamPayload(JSON.stringify({
    model: 'client-model',
    messages: [{ role: 'user', content: 'json please' }]
  }), {
    model: 'server-model',
    endpoint: 'https://api.deepseek.com/v1/chat/completions',
    apiKey: 'k'
  }, 'json please')
  assert.equal(prepared.payload.model, 'server-model')
  assert.equal(prepared.stream, false)
  assert.deepEqual(prepared.payload.thinking, { type: 'disabled' })
  assert.deepEqual(prepared.payload.response_format, { type: 'json_object' })
  assert.equal(JSON.stringify(prepared.payload).includes('json please'), true)
  assert.equal(Object.hasOwn(prepared.payload, 'document'), false)
})
