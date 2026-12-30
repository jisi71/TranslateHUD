'use strict'

const test = require('node:test')
const assert = require('node:assert/strict')
const crypto = require('node:crypto')
const fs = require('node:fs')
const path = require('node:path')
const { createFeedbackReceiver, SUBMIT, CAPABILITY } = require('../functions/quality-feedback-receiver/src/qualityFeedbackReceiver')
const { createMemoryQualityFeedbackStore, SNAPSHOTS, QUOTAS } = require('../functions/quality-feedback-receiver/src/qualityFeedbackStore')

const owner = 'offline-owner'
const fixture = () => ({
  schemaVersion: 2, resultID: 'ab120000-0000-4000-8000-000000000000', ownerID: owner,
  origin: 'screenshot', screenshot: null, comment: '原文的最后一行缺失',
  content: {
    kind: 'quality', category: 'quality', source: 'The last line.', translation: '最后一行。',
    httpStatus: 0, networkCode: 0, target: 'zh-Hans', appVersion: 'local-test'
  }
})

const hash = uid => crypto.createHash('sha256').update(uid, 'utf8').digest('hex')

function offline({ enabled = true, max = 262144, allowed = hash(owner), audience, auth = () => owner } = {}) {
  const store = createMemoryQualityFeedbackStore()
  const receiver = createFeedbackReceiver({
    readEnvironment: () => ({ CLOUDBASE_ENV_ID: 'offline', QUALITY_FEEDBACK_ENABLED: 'true',
      QUALITY_FEEDBACK_QUICK_ENABLED: String(enabled), QUALITY_FEEDBACK_MAX_BYTES: String(max),
      QUALITY_FEEDBACK_QUICK_OWNER_SHA256: allowed, QUALITY_FEEDBACK_QUICK_AUDIENCE: audience }),
    now: () => 1000, verifyUser: async () => ({ uid: auth() }), storeFactory: () => store
  })
  function submit(payload, checksum) {
    const body = JSON.stringify(payload)
    return receiver({ httpMethod: 'POST', path: SUBMIT, body, headers: {
      Authorization: 'Bearer local-only',
      'X-Feedback-Snapshot': checksum || crypto.createHash('sha256').update(body).digest('hex')
    } })
  }
  const capabilities = () => receiver({ httpMethod: 'GET', path: CAPABILITY, body: '',
    headers: { Authorization: 'Bearer local-only' } })
  return { submit, capabilities, store }
}

test('quick reports negotiate separately and only store confirmed fields', async () => {
  const disabled = offline({ enabled: false })
  assert.equal(Object.hasOwn(JSON.parse((await disabled.capabilities()).body), 'quickFeedback'), false)
  assert.notEqual((await disabled.submit(fixture())).statusCode, 200)
  assert.equal(disabled.store.inspect()[SNAPSHOTS].length, 0)
  const { submit, capabilities, store } = offline()
  assert.equal(JSON.parse((await capabilities()).body).quickFeedback, true)
  assert.equal(store.inspect()[SNAPSHOTS].length, 0)
  const p = fixture()
  const first = await submit(p)
  assert.equal(first.statusCode, 200)
  assert.deepEqual(first, await submit(p))
  assert.equal((await submit({ ...p, comment: 'changed' })).statusCode, 409)
  const doc = store.inspect()[SNAPSHOTS][0]
  assert.deepEqual(doc.payload, p)
  assert.equal(store.inspect()[QUOTAS][0].events.length, 1)
  assert.equal(doc.expiresAt, 1000 + 30 * 86400000)
  await store.purge(doc.expiresAt)
  assert.equal(store.inspect()[SNAPSHOTS].length, 0)
})

function legacyCapability(uid) {
  return JSON.stringify({ schemaVersion: 1, enabled: true, ownerID: uid, maxBytes: 262144,
    hourlyLimit: 10, retentionDays: 30, contentTrust: 'authenticated-submitter' })
}

test('an enabled switch alone, invalid account or multiple accounts cannot enable quick feedback', async () => {
  for (const allowed of [null, '', owner, '*', ' ' + hash(owner), hash(owner) + '\n',
    hash(owner) + ',' + hash('other'), [hash(owner)], hash('other')]) {
    const { capabilities, submit, store } = offline({ allowed })
    assert.equal((await capabilities()).body, legacyCapability(owner))
    assert.equal((await submit(fixture())).statusCode, 400)
    assert.equal(store.inspect()[SNAPSHOTS].length, 0)
    assert.equal(store.inspect()[QUOTAS].length, 0)
  }
})

test('all authenticated accounts may opt in, without sharing snapshots or quotas', async () => {
  let subject = owner
  const service = offline({ audience: 'authenticated', allowed: null, auth: () => subject })
  for (const uid of [owner, 'another-verified-user']) {
    subject = uid
    const cap = JSON.parse((await service.capabilities()).body)
    assert.equal(cap.quickFeedback, true)
    assert.equal(cap.ownerID, uid)
    assert.equal((await service.submit({ ...fixture(), ownerID: 'not-me' })).statusCode, 403)
    const payload = { ...fixture(), ownerID: uid, resultID: crypto.randomUUID() }
    const first = await service.submit(payload)
    assert.equal(first.statusCode, 200)
    assert.deepEqual(await service.submit(payload), first)
  }
  assert.equal(service.store.inspect()[SNAPSHOTS].length, 2)
  assert.deepEqual(service.store.inspect()[QUOTAS].map(t => t.events.length), [1, 1])
  subject = null
  assert.equal((await service.capabilities()).statusCode, 401)
  assert.equal((await service.submit(fixture())).statusCode, 401)
  assert.equal(service.store.inspect()[SNAPSHOTS].length, 2)
})

test('global quick reports require the exact audience and both enabled switches', async () => {
  for (const audience of ['*', 'all', 'authenticated ', 'AUTHENTICATED', true, ['authenticated']]) {
    const service = offline({ allowed: null, audience })
    assert.equal((await service.capabilities()).body, legacyCapability(owner))
    assert.notEqual((await service.submit(fixture())).statusCode, 200)
  }
  const disabled = offline({ allowed: null, enabled: false, audience: 'authenticated' })
  assert.equal((await disabled.capabilities()).body, legacyCapability(owner))
  assert.notEqual((await disabled.submit(fixture())).statusCode, 200)
})

test('capability and POST both use the current authenticated subject even after another user opened the preview', async () => {
  let subject = owner
  const { capabilities, submit, store } = offline({ auth: () => subject })
  const mine = await capabilities()
  assert.equal(JSON.parse(mine.body).quickFeedback, true)
  assert.ok(!mine.body.includes(hash(owner)))
  subject = 'other-account'
  assert.equal((await capabilities()).body, legacyCapability(subject))
  for (const ownerID of [subject, owner]) {
    const denied = await submit({ ...fixture(), ownerID })
    assert.equal(denied.statusCode, 400)
    assert.equal(JSON.parse(denied.body).error.code, 'quality_feedback_schema')
  }
  assert.equal(store.inspect()[SNAPSHOTS].length, 0)
  assert.equal(store.inspect()[QUOTAS].length, 0)
  subject = owner
  assert.equal((await submit({ ...fixture(), ownerID: 'other-account' })).statusCode, 403)
  assert.equal((await submit(fixture())).statusCode, 200)
  assert.equal(store.inspect()[SNAPSHOTS].length, 1)
})

test('legacy reports keep the same receipts and quota on both sides of the account gate', async () => {
  for (const uid of [owner, 'other-account']) {
    const legacy = { schemaVersion: 1, resultID: crypto.randomUUID(), ownerID: uid,
      sourceItems: ['The final sentence.'], providerCandidates: ['最后。'],
      displaySources: ['The final sentence.'], displayCandidates: ['最后。'], target: 'zh-Hans',
      itemFailures: [['underTranslated']], additionalFailures: [], appVersion: 'legacy',
      origin: 'screenshot', providerModel: 'offline' }
    const before = offline({ enabled: false, auth: () => uid })
    const after = offline({ auth: () => uid })
    const general = offline({ audience: 'authenticated', allowed: null, auth: () => uid })
    const original = await before.submit(legacy)
    assert.equal(original.statusCode, 200)
    assert.deepEqual(await general.submit(legacy), original)
    assert.deepEqual(await after.submit(legacy), original)
    assert.deepEqual(await after.submit(legacy), original)
    assert.deepEqual(after.store.inspect(), before.store.inspect())
    assert.equal((await after.submit({ ...legacy, screenshot: null })).statusCode, 400)
    assert.equal(after.store.inspect()[QUOTAS][0].events.length, 1)
  }
})

test('quick reports allow absent translations on failures and partial streams only for the current user', async () => {
  const { submit, store } = offline()
  const p = fixture()
  p.origin = 'selection'
  Object.assign(p.content, { kind: 'failure', category: 'length', translation: '' })
  assert.equal((await submit({ ...p, ownerID: 'someone-else' })).statusCode, 403)
  assert.equal((await submit(p, 'mismatch')).statusCode, 400)
  assert.equal((await submit(p)).statusCode, 200)
  p.resultID = crypto.randomUUID()
  Object.assign(p.content, { kind: 'timeout', category: 'timeout', networkCode: -1001, translation: '部分' })
  assert.equal((await submit(p)).statusCode, 200)
  p.resultID = crypto.randomUUID()
  p.origin = 'screenshot'
  Object.assign(p.content, { kind: 'recognition', networkCode: 0, source: '', translation: '', target: '' })
  for (const category of ['ocr', 'ocr_empty', 'ocr_layout', 'ocr_separation', 'ocr_engine']) {
    p.resultID = crypto.randomUUID()
    p.content.category = category
    assert.equal((await submit(p)).statusCode, 200)
  }
  p.content.category = 'other'
  assert.equal((await submit(p)).statusCode, 400)
  assert.equal(store.inspect()[SNAPSHOTS].length, 7)
})

test('quick reports reject unexpected credentials, malformed image envelopes and mixed accounts', async () => {
  const { submit, store } = offline()
  const p = fixture()
  for (const bad of [
    { ...p, secret: 'no' }, { ...p, comment: { nested: true } }, { ...p, comment: 'a'.repeat(501) },
    { ...p, content: { ...p.content, authorization: 'Bearer token' } },
    { ...p, content: { ...p.content, networkCode: 'raw-error' } },
    { ...p, content: { ...p.content, httpStatus: 999 } },
    { ...p, content: { ...p.content, translation: '' } },
    { ...p, content: { ...p.content, category: 'sensitive information' } },
    { ...p, screenshot: { type: 'image/jpeg', data: 'not a jpeg' } },
    { ...p, screenshot: { type: 'image/jpeg', data: '/9j/2Q==' } },
    { ...p, screenshot: { type: 'image/jpeg', url: 'https://example.invalid' } },
    { ...p, content: { kind: 'warning', warning: { ...p, ownerID: 'second' } } }
  ]) {
    const response = await submit(bad)
    assert.equal(response.statusCode, 400)
    assert.ok(!response.body.includes(p.content.source))
  }
  assert.equal(store.inspect()[SNAPSHOTS].length, 0)
  const tiny = offline({ max: 1024 })
  // The event adapter rejects oversize bodies at the envelope boundary before parsing JSON.
  const oversized = await tiny.submit({ ...p, comment: '中'.repeat(450) })
  assert.equal(oversized.statusCode, 400)
  assert.equal(JSON.parse(oversized.body).error.code, 'quality_feedback_body')
  assert.equal(tiny.store.inspect()[SNAPSHOTS].length, 0)
})

test('quick feedback schema stays identical in standalone receiver and local integration', () => {
  assert.deepEqual(fs.readFileSync(path.join(__dirname, '../src/qualityFeedbackService.js')),
    fs.readFileSync(path.join(__dirname, '../functions/quality-feedback-receiver/src/qualityFeedbackService.js')))
})

test('local and website policies agree on preview, attachment choice, retention and no automatic resend', () => {
  const read = name => fs.readFileSync(path.join(__dirname, '../..', name), 'utf8')
  const app = read('TranslateHUD/Resources/Legal/privacy-policy.md')
  const english = read('TranslateHUD/Resources/Legal/privacy-policy-en.md')
  const site = read('website/privacy/index.html')
  assert.ok(site.includes('datetime="2026-12-29"'))
  for (const text of [app, site]) {
    assert.match(text, /只有你确认提交后，才会发送原文/)
    assert.match(text, /预览默认勾选本次框选区域的压缩截图，你可以取消勾选/)
    assert.match(text, /不会自动上传或自动补传/)
    assert.match(text, /整条记录（[^）]*截图）保留 30 天/)
  }
  for (const text of [english, site]) {
    assert.match(text, /only when you confirm the preview/)
    assert.match(text, /included by default\. You can deselect it/)
    assert.match(text, /never uploads or resends a report automatically/)
    assert.match(text, /including [^\n]+screenshot[^\n]+30 days/)
  }
})
