'use strict'

const http = require('node:http')
const { once } = require('node:events')
const { timingSafeEqual } = require('node:crypto')
const { defaultVerifyUser, readEnv } = require('../src/trialService')
const voices = require('../../TranslateHUD/Resources/MOSSSpeechVoices.json')

const models = new Set(['moss-tts-2.0-flash-preview', 'moss-tts-2.0-pro-preview'])
const voiceIDs = new Set(voices.map(voice => voice.id))
const maxBody = 20 * 1024 // includes escaped Unicode and JSON framing
const endpoint = 'https://api.moss.cn/v1/audio/speech'
const pcmHeaders = {
  'Content-Type': 'audio/pcm',
  'X-PCM-Sample-Rate': '48000',
  'X-PCM-Channels': '2',
  'X-PCM-Format': 's16le'
}

function fail(res, status, code) {
  if (res.destroyed) return
  if (res.headersSent) return res.destroy()
  res.writeHead(status, { 'Content-Type': 'application/json' })
  res.end(JSON.stringify({ error: { code } }))
}

// Do not assume Playground's WAV format if the raw stream carries no metadata.
function supportedPCM(headers) {
  const [mime, ...parts] = (headers.get('content-type') || '').toLowerCase().split(';')
  if (mime.trim() !== 'audio/pcm') return false
  const params = new URLSearchParams(parts.map(p => p.trim()).join('&'))
  function matches(names, fields, allowed) {
    const values = names.map(name => headers.get(name)).filter(Boolean)
      .concat(fields.flatMap(field => params.getAll(field)))
    return values.length > 0 && values.every(value => allowed.includes(value.toLowerCase()))
  }
  return matches(['x-pcm-sample-rate', 'x-audio-sample-rate'], ['rate', 'sample_rate'], ['48000']) &&
    matches(['x-pcm-channels', 'x-audio-channels'], ['channels'], ['2']) &&
    matches(['x-pcm-format', 'x-audio-format', 'x-audio-codec'], ['format', 'codec'], ['pcm_s16le', 's16le'])
}

async function speechBody(req) {
  const chunks = []
  let size = 0
  for await (const chunk of req.iterator({ destroyOnReturn: false })) {
    size += chunk.length
    if (size > maxBody) {
      req.resume()
      return null
    }
    chunks.push(chunk)
  }
  const body = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(Buffer.concat(chunks)))
  if (!body || Object.keys(body).length !== 3 || !models.has(body.model) || !voiceIDs.has(body.voice_id) ||
      typeof body.input !== 'string' || !body.input.trim() || /[\uD800-\uDFFF]/u.test(body.input) ||
      [...body.input].length > 1500) throw new Error('invalid input')
  // Never proxy client headers, provider options or URLs.
  return { input: body.input, voice_id: body.voice_id, model: body.model,
    stream: true, response_format: 'pcm', stream_format: 'audio' }
}

// Local, process-wide guard. No shared state with translation slots or balances.
function makeLimiter() {
  let calls = []
  const active = new Map()
  return uid => {
    const now = Date.now()
    calls = calls.filter(call => call.at > now - 60000)
    const count = active.get(uid) || 0
    if (count >= 2 || calls.length >= 60 || calls.filter(c => c.uid === uid).length >= 30) return null
    calls.push({ uid, at: now })
    active.set(uid, count + 1)
    return () => {
      const n = active.get(uid) - 1
      if (n) active.set(uid, n)
      else active.delete(uid)
    }
  }
}

async function sendAudio(upstream, res, signal) {
  if (upstream.status !== 200 || !upstream.body || !supportedPCM(upstream.headers)) {
    await upstream.body?.cancel()
    return fail(res, upstream.status === 429 ? 429 : 502, 'speech_upstream')
  }
  let bytes = 0
  const reader = upstream.body.getReader()
  const cancel = () => { reader.cancel().catch(() => {}) }
  signal.addEventListener('abort', cancel, { once: true })
  try {
    while (!signal.aborted) {
      const { done, value } = await reader.read()
      if (done) break
      if (!value.length) continue
      bytes += value.length
      if (bytes > 128 * 1024 * 1024) throw new Error('audio limit')
      if (!res.headersSent) res.writeHead(200, pcmHeaders)
      if (!res.write(value)) await once(res, 'drain', { signal })
    }
    signal.throwIfAborted()
    if (!bytes || bytes % 4) return fail(res, 502, 'speech_invalid_audio')
    res.end()
  } finally {
    signal.removeEventListener('abort', cancel)
    cancel()
  }
}

function createSpeechServer({ apiKey = process.env.MOSS_API_KEY, verifyUser = defaultVerifyUser,
  fetchImpl = fetch } = {}) {
  if (!apiKey?.trim()) throw new Error('MOSS_API_KEY required')
  const { gateway } = readEnv()
  const reserve = makeLimiter()
  let inflight = 0
  return http.createServer({ requestTimeout: 15000, headersTimeout: 10000 }, async (req, res) => {
    res.setHeader('Cache-Control', 'no-store')
    if (req.url !== '/v1/audio/speech') return fail(res, 404, 'not_found')
    if (req.method !== 'POST') return fail(res, 405, 'method')
    const token = /^Bearer (\S+)$/i.exec(req.headers.authorization || '')?.[1]
    if (!token) return fail(res, 401, 'speech_access_rejected')
    if (!/^application\/json(?:\s*;\s*charset=utf-8)?$/i.test(req.headers['content-type'])) {
      return fail(res, 415, 'content_type')
    }
    if (+req.headers['content-length'] > maxBody) return fail(res, 413, 'speech_too_large')
    if (inflight >= 6) return fail(res, 429, 'speech_busy')
    inflight++
    const controller = new AbortController()
    const { signal } = controller
    res.once('close', () => { if (!res.writableEnded) controller.abort() })
    let release, timer
    try {
      let body
      try { body = await speechBody(req) } catch { return fail(res, 400, 'speech_input') }
      if (!body) return fail(res, 413, 'speech_too_large')
      if (signal.aborted) return
      let user
      try { user = await verifyUser({ gateway, token }) } catch { return fail(res, 503, 'speech_auth_unavailable') }
      if (signal.aborted) return
      if (user === null) return fail(res, 401, 'speech_access_rejected')
      if (typeof user?.uid !== 'string' || !user.uid.trim()) return fail(res, 503, 'speech_auth_unavailable')
      release = reserve(user.uid)
      if (!release) return fail(res, 429, 'speech_busy')
      timer = setTimeout(() => controller.abort(), 90000)
      const upstream = await fetchImpl(endpoint, {
        method: 'POST', redirect: 'error', signal,
        headers: { Authorization: 'Bearer ' + apiKey, 'Content-Type': 'application/json' },
        body: JSON.stringify(body)
      })
      await sendAudio(upstream, res, signal)
    } catch {
      fail(res, signal.aborted ? 504 : 502, 'speech_upstream')
    } finally {
      clearTimeout(timer)
      release?.()
      inflight--
    }
  })
}

// Opt-in process secret, never a CloudBase session or a provider key.
function startLocalSpeechServer({ localToken = process.env.TRANSLATEHUD_LOCAL_SPEECH_TOKEN,
  apiKey = process.env.MOSS_API_KEY, fetchImpl } = {}) {
  if (!/^[A-Za-z0-9_-]{32,128}$/.test(localToken || '') || localToken === apiKey) {
    throw new Error('Set a separate random TRANSLATEHUD_LOCAL_SPEECH_TOKEN (32–128 URL-safe characters)')
  }
  const expected = Buffer.from(localToken)
  const server = createSpeechServer({
    apiKey, fetchImpl,
    verifyUser: async ({ token }) => {
      const candidate = Buffer.from(token)
      return candidate.length === expected.length && timingSafeEqual(candidate, expected) ? { uid: 'local' } : null
    }
  })
  return server.listen(18786, '127.0.0.1')
}

if (require.main === module) startLocalSpeechServer()
module.exports = { createSpeechServer, startLocalSpeechServer }
