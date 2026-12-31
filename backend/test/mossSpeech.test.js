'use strict'

const test = require('node:test')
const assert = require('node:assert/strict')
const { once } = require('node:events')
const { createSpeechServer, startLocalSpeechServer } = require('../speech/server')
const voices = require('../../TranslateHUD/Resources/MOSSSpeechVoices.json')

const input = { model: 'moss-tts-2.0-flash-preview', voice_id: voices[0].id, input: '请读这一句。' }
const headers = { authorization: 'Bearer local-test', 'content-type': 'application/json' }
const pcm = {
  'Content-Type': 'audio/pcm',
  'X-PCM-Sample-Rate': '48000',
  'X-PCM-Channels': '2',
  'X-PCM-Format': 's16le'
}
const frame = Buffer.from([0, 1, 0, 2])

async function setup(t, { verifyUser, response } = {}) {
  const calls = []
  const server = createSpeechServer({
    apiKey: 'fixture-provider-key',
    verifyUser: verifyUser || (async ({ token }) => token === 'local-test' ? { uid: 'test-user' } : null),
    fetchImpl: async (url, options) => {
      calls.push({ url, ...options })
      return response ? response(options) : new Response(frame, { headers: pcm })
    }
  })
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  t.after(() => {
    server.close()
    server.closeAllConnections()
  })
  const base = 'http://127.0.0.1:' + server.address().port
  const post = (data = input, options = {}, path = '/v1/audio/speech') => fetch(base + path, {
    method: 'POST', headers, body: JSON.stringify(data), ...options
  })
  return { post, calls, server }
}

test('speech relay requires independent credentials before local startup', () => {
  assert.throws(() => createSpeechServer({ apiKey: '' }), /MOSS_API_KEY/)
  for (const localToken of ['', 'short', 'a'.repeat(129), 'a'.repeat(40) + '!', 'b'.repeat(40)]) {
    assert.throws(() => startLocalSpeechServer({ apiKey: 'b'.repeat(40), localToken }), /LOCAL_SPEECH_TOKEN/)
  }
})

test('idle, unrelated, unauthenticated and rejected requests never reach synthesis', async t => {
  const { post, calls } = await setup(t)
  assert.equal(calls.length, 0)
  assert.equal((await post(input, {}, '/v1/chat/completions')).status, 404)
  assert.equal((await post(input, {}, '/v1/audio/speech?cache=true')).status, 404)
  assert.equal((await post(input, { method: 'GET', body: undefined })).status, 405)
  assert.equal((await post(input, { headers: {} })).status, 401)
  assert.equal((await post(input, { headers: { ...headers, authorization: 'Bearer random' } })).status, 401)
  assert.equal(calls.length, 0)
})

test('identity outage does not falsely reject credentials or forward user text', async t => {
  const { post, calls } = await setup(t, { verifyUser: async () => { throw new Error('auth unavailable') } })
  const result = await post()
  assert.equal(result.status, 503)
  assert.equal(calls.length, 0)
})

test('input accepts only the speech contract, Unicode and locally listed voices', async t => {
  const { post, calls } = await setup(t)
  for (const invalid of [
    null, {}, { ...input, input: '  \n' }, { ...input, input: 1 }, { ...input, input: '\ud800' },
    { ...input, input: '🍐'.repeat(1501) }, { ...input, voice_id: 'unknown' },
    { ...input, model: 'unknown' }, { ...input, url: 'unused' }, { ...input, stream: false },
    { ...input, screenshot: 'image' }, { ...input, translated: 'extra text' }
  ]) assert.equal((await post(invalid)).status, 400)
  assert.equal((await post(input, { body: 'x'.repeat(21 * 1024) })).status, 413)
  assert.equal((await post(input, { body: '{' })).status, 400)
  assert.equal((await post(input, { headers: { ...headers, 'content-type': 'text/plain' } })).status, 415)
  assert.equal(calls.length, 0)
  for (const voice of voices) {
    const data = { ...input, input: '🍐'.repeat(1500), voice_id: voice.id }
    if (voice.language === 'en') data.model = 'moss-tts-2.0-pro-preview'
    const result = await post(data, { headers: { ...headers, 'x-translatehud-source': 'other text' } })
    assert.equal(result.status, 200)
    assert.equal(result.headers.get('cache-control'), 'no-store')
    assert.deepEqual(Buffer.from(await result.arrayBuffer()), frame)
    const call = calls.at(-1)
    assert.equal(call.url, 'https://api.moss.cn/v1/audio/speech')
    assert.equal(call.method, 'POST')
    assert.equal(call.redirect, 'error')
    assert.deepEqual(call.headers, { Authorization: 'Bearer fixture-provider-key', 'Content-Type': 'application/json' })
    assert.deepEqual(JSON.parse(call.body), { ...data, stream: true, stream_format: 'audio', response_format: 'pcm' })
  }
  assert.equal(calls.length, voices.length)
})

test('streams first PCM bytes before completion, including unaligned network chunks', { timeout: 4000 }, async t => {
  let pending
  const { post } = await setup(t, {
    response: () => new Response(new ReadableStream({
      start(c) { pending = c; c.enqueue(frame.subarray(0, 3)) }
    }), { headers: {
      'content-type': 'audio/pcm', 'x-audio-sample-rate': '48000',
      'x-audio-channels': '2', 'x-audio-codec': 'pcm_s16le'
    } })
  })
  const result = await post()
  assert.equal(result.status, 200)
  for (const [k, value] of Object.entries(pcm)) assert.equal(result.headers.get(k), value)
  const reader = result.body.getReader()
  assert.deepEqual(Buffer.from((await reader.read()).value), frame.subarray(0, 3))
  pending.enqueue(frame.subarray(3))
  pending.close()
  assert.deepEqual(Buffer.from((await reader.read()).value), frame.subarray(3))
  assert.ok((await reader.read()).done)
})

test('rejects missing or inconsistent PCM metadata and provider failures without exposing content', async t => {
  for (const response of [
    () => new Response(frame, { headers: { 'content-type': 'audio/pcm' } }),
    () => new Response(frame, { headers: { ...pcm, 'X-PCM-Channels': '1' } }),
    () => new Response(frame, { headers: { ...pcm, 'X-Audio-Sample-Rate': '24000' } }),
    () => new Response(frame, { headers: { ...pcm, 'X-PCM-Format': 'f32' } }),
    () => new Response('', { headers: pcm }),
    () => new Response('fixture-provider-key', { status: 401 }),
    () => { throw new Error(input.input) }
  ]) {
    const { post, calls } = await setup(t, { response })
    const result = await post()
    assert.equal(result.status, 502)
    assert.doesNotMatch(await result.text(), /fixture-provider|请读这一句/)
    assert.equal(calls.length, 1)
  }
})

test('a client disconnect aborts its stream, releases its slot and never retries', { timeout: 4000 }, async t => {
  const { post, calls } = await setup(t, {
    response: () => new Response(new ReadableStream({ start(c) { c.enqueue(frame) } }), { headers: pcm })
  })
  const first = await post()
  const next = await post()
  assert.equal((await post()).status, 429)
  assert.equal(calls.length, 2)
  const aborted = once(calls[0].signal, 'abort')
  await first.body.cancel()
  await aborted
  const third = await post()
  assert.equal(third.status, 200)
  assert.equal(calls.length, 3)
  await Promise.all([next.body.cancel(), third.body.cancel()])
})

test('a rate-limited request never starts an extra provider call', async t => {
  const { post, calls } = await setup(t)
  for (let n = 0; n < 30; n++) assert.equal((await post()).status, 200)
  assert.equal((await post()).status, 429)
  assert.equal(calls.length, 30)
})

test('local CLI binds only to loopback and accepts only the independent bearer', async t => {
  // Inspect the CLI binding without reserving the developer's real port.
  const proto = require('node:http').Server.prototype
  const listen = proto.listen
  const bind = t.mock.method(proto, 'listen', function () { return this })
  const localToken = 'a'.repeat(64)
  let calls = 0
  const server = startLocalSpeechServer({
    localToken,
    apiKey: 'fixture',
    fetchImpl: async (_, options) => {
      calls++
      assert.equal(options.headers.Authorization, 'Bearer fixture')
      return new Response(frame, { headers: pcm })
    }
  })
  assert.deepEqual(bind.mock.calls[0].arguments, [18786, '127.0.0.1'])
  bind.mock.restore()
  listen.call(server, 0, '127.0.0.1')
  await once(server, 'listening')
  t.after(() => { server.close(); server.closeAllConnections() })
  const send = token => fetch('http://127.0.0.1:' + server.address().port + '/v1/audio/speech', {
    body: JSON.stringify(input), method: 'POST', headers: { ...headers, authorization: 'Bearer ' + token }
  })
  assert.equal((await send('u'.repeat(64))).status, 401)
  assert.equal((await send('fixture')).status, 401)
  assert.equal(calls, 0)
  assert.equal((await send(localToken)).status, 200)
  assert.equal(calls, 1)
})

test('closing before identity verification completes makes no provider call', { timeout: 3000 }, async t => {
  let started, finish
  const verifying = new Promise(resolve => { started = resolve })
  const { post, calls, server } = await setup(t, {
    verifyUser: () => new Promise(resolve => { finish = resolve; started() })
  })
  const controller = new AbortController()
  const request = once(server, 'request')
  const answer = post(input, { signal: controller.signal })
  const [, res] = await request
  await verifying
  const closed = once(res, 'close')
  controller.abort()
  await assert.rejects(answer, { name: 'AbortError' })
  await closed
  finish({ uid: 'user' })
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(calls.length, 0)
})
