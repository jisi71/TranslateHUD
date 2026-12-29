'use strict'

// Check the exact bytes emitted by native XCTest against the independent receiver.
// Synthetic test account and in-memory storage only. Never open network connections.
const fs = require('node:fs')
const crypto = require('node:crypto')
const assert = require('node:assert/strict')
const { createFeedbackReceiver, SUBMIT, CAPABILITY } =
  require('../../backend/functions/quality-feedback-receiver/src/qualityFeedbackReceiver')
const { createMemoryQualityFeedbackStore, SNAPSHOTS, QUOTAS } =
  require('../../backend/functions/quality-feedback-receiver/src/qualityFeedbackStore')

const fixtures = [
  ['', 'quality', true],
  ['-no-image', 'quality', false],
  ['-literal', 'quality', false],
  ['-recognition', 'recognition', true],
  ['-selection', 'timeout', false],
  ['-warning', 'warning', true]
]
const owner = 'offline-test-account'
const store = createMemoryQualityFeedbackStore()
const receiver = createFeedbackReceiver({
  readEnvironment: () => ({ CLOUDBASE_ENV_ID: 'offline', QUALITY_FEEDBACK_ENABLED: 'true',
    QUALITY_FEEDBACK_QUICK_ENABLED: 'true',
    QUALITY_FEEDBACK_QUICK_OWNER_SHA256: crypto.createHash('sha256').update(owner).digest('hex') }),
  now: () => 10000,
  verifyUser: async () => ({ uid: owner }),
  storeFactory: () => store
})

async function check(prefix) {
  const headers = { Authorization: 'Bearer offline' }
  const cap = await receiver({ httpMethod: 'GET', path: CAPABILITY, body: '', headers })
  assert.equal(JSON.parse(cap.body).quickFeedback, true)
  let expiry
  for (const [suffix, kind, image] of fixtures) {
    const body = fs.readFileSync(prefix + suffix + '.json', 'utf8')
    const data = JSON.parse(body)
    assert.ok(data.ownerID === owner && data.content.kind === kind && data.schemaVersion === 2)
    assert.equal(Boolean(data.screenshot), image)
    if (image) assert.ok(Buffer.from(data.screenshot.data, 'base64').length > 0)
    else assert.equal(data.screenshot, null)
    const digest = crypto.createHash('sha256').update(body).digest('hex')
    const event = { httpMethod: 'POST', path: SUBMIT, body, headers: { ...headers, 'X-Feedback-Snapshot': digest } }
    const first = await receiver(event)
    assert.equal(first.statusCode, 200)
    const ack = JSON.parse(first.body)
    assert.equal(ack.snapshotSHA256, digest)
    assert.equal(ack.ownerID, owner)
    assert.equal(ack.resultID, data.resultID)
    assert.deepEqual(first, await receiver(event))
    const item = store.inspect()[SNAPSHOTS].find(row => row.payload.resultID === data.resultID)
    assert.deepEqual(item.payload, data)
    // Independent expectations catch a client that consistently previews and
    // sends markup. Check the decoded fields, not JSON's backslash encoding.
    if (suffix === '' || suffix === '-no-image') {
      assert.equal(item.payload.content.source, 'Review the final draft before Friday.')
      assert.equal(item.payload.content.translation, image ? '请在周五前审阅终稿。' : '请在周五前审阅终稿 (v1.2)。')
    } else if (suffix === '-literal') {
      assert.equal(item.payload.content.source, String.raw`Open C:\work\file_v2.txt or \\host\share. Match \d+\. [A]* &amp; | <tag>.`)
      assert.equal(item.payload.content.translation, String.raw`打开 C:\工作\file_v2.txt 或 \\host\share。匹配 \d+\. [A]* &amp; | <tag>。`)
      assert.equal(item.payload.comment, String.raw`literal \. and **text**`)
    }
    expiry = ack.expiresAt
    assert.equal(expiry, 10000 + 30 * 86400000)
  }
  assert.equal(store.inspect()[SNAPSHOTS].length, fixtures.length)
  assert.equal(store.inspect()[QUOTAS][0].events.length, fixtures.length)
  await store.purge(expiry)
  assert.equal(store.inspect()[SNAPSHOTS].length, 0)
  assert.equal(store.inspect()[QUOTAS].length, 0)
  console.log('Verified', fixtures.length, 'native reports, duplicate receipts and expiry offline.')
}

check(process.argv[2]).catch(error => {
  console.error('Synthetic receiver verification failed', error.name, error.code || '')
  process.exitCode = 1
})
