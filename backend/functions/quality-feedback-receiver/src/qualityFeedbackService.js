'use strict'

const crypto = require('crypto')
const { configuredQualityFeedbackStore } = require('./qualityFeedbackStore')
const MAX_BYTES = 256 * 1024
const KEYS = ['schemaVersion', 'resultID', 'ownerID', 'sourceItems', 'providerCandidates', 'displaySources', 'displayCandidates', 'target', 'itemFailures', 'additionalFailures', 'appVersion', 'origin', 'providerModel']
const FLAGS = ['emptyOutput', 'echoedInput', 'refusalDetected', 'codeFenceWrapped', 'underTranslated', 'missingTargetLanguageContent']
const TARGETS = ['en', 'zh-Hans', 'ja', 'ko', 'fr', 'de', 'es', 'it', 'pt', 'ru', 'ar']
const HEADERS = { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' }
const response = (status, body) => ({ status, headers: HEADERS, body: JSON.stringify(body) })
const failure = (status, code) => response(status, { error: { code } }) // No source/candidate/error reflection or body logging.
function bounded(value, fallback, min, max) {
  const number = Number(value)
  return Number.isSafeInteger(number) && number >= min && number <= max ? number : fallback
}
function qualityFeedbackConfig(env = process.env) {
  return {
    enabled: env.QUALITY_FEEDBACK_ENABLED === 'true',
    // Broad rollout is explicit. Empty/invalid owner digests never widen access.
    quickAuthenticated: env.QUALITY_FEEDBACK_QUICK_ENABLED === 'true' &&
      env.QUALITY_FEEDBACK_QUICK_AUDIENCE === 'authenticated',
    quickOwnerSHA256: env.QUALITY_FEEDBACK_QUICK_ENABLED === 'true'
      ? env.QUALITY_FEEDBACK_QUICK_OWNER_SHA256 : undefined,
    maxBytes: bounded(env.QUALITY_FEEDBACK_MAX_BYTES, MAX_BYTES, 1024, MAX_BYTES),
    hourlyLimit: bounded(env.QUALITY_FEEDBACK_HOURLY_LIMIT, 10, 1, 100),
    retentionDays: bounded(env.QUALITY_FEEDBACK_RETENTION_DAYS, 30, 1, 90)
  }
}
function validText(s, max = MAX_BYTES) {
  return typeof s === 'string' && s.trim().length > 0 && !s.includes('\0') && Buffer.byteLength(s, 'utf8') <= max && Buffer.from(s, 'utf8').toString('utf8') === s
}
function schema(p) {
  if (!p || typeof p !== 'object' || Array.isArray(p) || Object.keys(p).length !== KEYS.length || KEYS.some(k => !Object.hasOwn(p, k))) return false
  if (p.schemaVersion !== 1 || !/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(p.resultID)) return false
  if (!validText(p.ownerID, 256) || !TARGETS.includes(p.target) || !validText(p.appVersion, 80) || !validText(p.origin, 128) || !validText(p.providerModel, 256)) return false
  if (!Array.isArray(p.sourceItems) || p.sourceItems.length < 1 || p.sourceItems.length > 256 || !Array.isArray(p.providerCandidates) || p.providerCandidates.length !== p.sourceItems.length) return false
  if (!Array.isArray(p.displaySources) || !p.displaySources.length || p.displaySources.length > 256 || !Array.isArray(p.displayCandidates) || p.displayCandidates.length !== p.displaySources.length) return false
  if (![...p.sourceItems, ...p.providerCandidates, ...p.displaySources, ...p.displayCandidates].every(s => validText(s))) return false
  if (!Array.isArray(p.itemFailures) || p.itemFailures.length !== p.sourceItems.length || !Array.isArray(p.additionalFailures)) return false
  const groups = [...p.itemFailures, p.additionalFailures]
  return groups.every(g => Array.isArray(g) && g.length <= 32 && g.every(f => FLAGS.includes(f))) && groups.some(g => g.length)
}

const REPORT_CATEGORIES = new Set([
  'network', 'timeout', 'quota', 'rate_limit', 'permission', 'config', 'length', 'unavailable', 'invite',
  'quality', 'empty_input', 'selection', 'auth', 'ocr', 'parse', 'empty_output', 'invariant', 'unknown'
])
const OCR_CATEGORIES = new Set(['ocr', 'ocr_empty', 'ocr_layout', 'ocr_separation', 'ocr_engine'])
const keysAre = (v, names) => v && typeof v === 'object' && !Array.isArray(v) &&
  Object.keys(v).length === names.length && names.every(k => Object.hasOwn(v, k))
const optionalText = (value, max = MAX_BYTES) => value === '' || validText(value, max)

function validComment(value) {
  if (!optionalText(value, 8192)) return false
  if (value.length <= 500) return true
  let count = 0
  for (const _ of new Intl.Segmenter('en', { granularity: 'grapheme' }).segment(value)) {
    if (++count > 500) return false
  }
  return true
}

// Only ever store a bounded JPEG as data in the expiring record. No filenames,
// fetch URLs or separate objects that could outlive the original submission.
function isQuickJPEG(value) {
  if (!keysAre(value, ['type', 'data']) || value.type !== 'image/jpeg' ||
      typeof value.data !== 'string' || value.data.length > 204800) return false
  const jpeg = Buffer.from(value.data, 'base64')
  if (jpeg.length < 16 || jpeg.length > 150 * 1024 || jpeg.toString('base64') !== value.data ||
      jpeg.readUInt16BE(0) !== 0xffd8 || jpeg.readUInt16BE(jpeg.length - 2) !== 0xffd9) return false
  let frame = false
  for (let i = 2; i + 4 < jpeg.length;) {
    if (jpeg[i] !== 0xff) return false
    const marker = jpeg[i + 1]
    const len = jpeg.readUInt16BE(i + 2)
    if (len < 2 || i + 2 + len > jpeg.length - 2) return false
    if (marker === 0xc0 || marker === 0xc2) {
      if (frame || len < 11) return false
      const width = jpeg.readUInt16BE(i + 7), height = jpeg.readUInt16BE(i + 5)
      if (!width || !height || width > 1600 || height > 1600) return false
      frame = true
    }
    if (marker === 0xda) return frame && len >= 8 && i + 2 + len < jpeg.length - 2
    i += 2 + len
  }
  return false
}

function quickSchema(p) {
  if (!keysAre(p, ['schemaVersion', 'resultID', 'ownerID', 'origin', 'content', 'comment', 'screenshot']) ||
      p.schemaVersion !== 2 || typeof p.resultID !== 'string' ||
      !/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(p.resultID) ||
      !validText(p.ownerID, 256) || !['screenshot', 'selection'].includes(p.origin) ||
      !validComment(p.comment)) return false
  if (p.screenshot !== null && (p.origin !== 'screenshot' || !isQuickJPEG(p.screenshot))) return false
  const c = p.content
  if (c?.kind === 'warning') {
    return keysAre(c, ['kind', 'warning']) && schema(c.warning) &&
      c.warning.resultID === p.resultID && c.warning.ownerID === p.ownerID
  }
  if (!keysAre(c, ['kind', 'source', 'translation', 'target', 'appVersion', 'category', 'httpStatus', 'networkCode']) ||
      !['quality', 'failure', 'timeout', 'recognition'].includes(c.kind) ||
      !validText(c.appVersion, 80) ||
      !Number.isInteger(c.httpStatus) || !(c.httpStatus === 0 || (c.httpStatus >= 100 && c.httpStatus <= 599)) ||
      !Number.isInteger(c.networkCode) || c.networkCode < -9999 || c.networkCode > 0 ||
      !optionalText(c.translation)) return false
  if (c.kind === 'recognition') return p.origin === 'screenshot' && OCR_CATEGORIES.has(c.category) && c.target === '' &&
    c.translation === '' && optionalText(c.source)
  if (!REPORT_CATEGORIES.has(c.category) || !TARGETS.includes(c.target) || !validText(c.source)) return false
  if (c.kind === 'quality') return c.category === 'quality' && validText(c.translation)
  if (c.kind === 'timeout') return c.category === 'timeout'
  return true
}

async function handleQualityFeedback(ctx) {
  try {
    const token = String(ctx.headers?.authorization || ctx.headers?.Authorization || '').match(/^Bearer\s+(\S+)$/i)?.[1]
    if (!token) return failure(401, 'quality_feedback_auth')
    let user
    try { user = await ctx.verifyUser({ gateway: ctx.env?.gateway, token }) } catch { return failure(401, 'quality_feedback_auth') }
    if (!user || !validText(user.uid, 256)) return failure(401, 'quality_feedback_auth')
    const uid = user.uid
    const config = ctx.qualityFeedbackConfig || qualityFeedbackConfig()
    if (!config.enabled) return failure(503, 'quality_feedback_unavailable')
    // Only the identity verified for this request can opt in. A previous
    // capability check and the ownerID sent by a client cannot grant access.
    const allowQuick = config.quickAuthenticated === true ||
      (typeof config.quickOwnerSHA256 === 'string' &&
       config.quickOwnerSHA256 === crypto.createHash('sha256').update(uid, 'utf8').digest('hex'))
    const store = ctx.qualityFeedbackStore || configuredQualityFeedbackStore()
    if (!store) return failure(503, 'quality_feedback_unavailable')
    if (ctx.capability === true) {
      if (ctx.method !== 'GET' || ctx.rawBody) return failure(405, 'quality_feedback_method')
      if (typeof store.available !== 'function' || !await store.available()) return failure(503, 'quality_feedback_unavailable')
      const capability = { schemaVersion: 1, enabled: true, ownerID: uid, maxBytes: config.maxBytes, hourlyLimit: config.hourlyLimit, retentionDays: config.retentionDays, contentTrust: 'authenticated-submitter' }
      if (allowQuick) capability.quickFeedback = true
      return response(200, capability)
    }
    if (ctx.method !== 'POST') return failure(405, 'quality_feedback_method')
    const raw = ctx.rawBody || ''
    if (Buffer.byteLength(raw, 'utf8') > config.maxBytes) return failure(413, 'quality_feedback_size')
    let payload
    try { payload = JSON.parse(raw) } catch { return failure(400, 'quality_feedback_schema') }
    if (!(payload?.schemaVersion === 2 ? allowQuick && quickSchema(payload) : schema(payload))) return failure(400, 'quality_feedback_schema')
    if (payload.ownerID !== uid) return failure(403, 'quality_feedback_owner')
    const digest = crypto.createHash('sha256').update(raw, 'utf8').digest('hex')
    if (ctx.headers['x-feedback-snapshot'] !== digest) return failure(400, 'quality_feedback_identity')
    const now = ctx.now()
    if (!Number.isSafeInteger(now) || now < 0) return failure(503, 'quality_feedback_store')
    const saved = await store.submit(uid, payload, digest, now, config)
    if (saved.code === 'collision') return failure(409, 'quality_feedback_collision')
    if (saved.code === 'limited') return failure(429, 'quality_feedback_limit')
    if (saved.code !== 'ok') return failure(503, 'quality_feedback_store')
    const { code, ...ack } = saved
    return response(200, ack)
  } catch { return failure(503, 'quality_feedback_store') }
}

module.exports = { MAX_BYTES, qualityFeedbackConfig, handleQualityFeedback, schema }
