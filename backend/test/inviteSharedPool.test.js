'use strict'

const test = require('node:test')
const assert = require('node:assert/strict')
const http = require('http')
const { MemoryAccountStore } = require('../src/accountStore')
const { createRequestListener } = require('../src/httpApp')
const { GIFT_MICRO_YUAN } = require('../src/trialPolicy')
const { DEFAULT_INVITE_CODE, DEFAULT_MAX_REDEEMS, normalizeInviteCode } = require('../src/invite')

const PUBLIC_CODE = DEFAULT_INVITE_CODE
const EXTRA_CODE = 'Fixture-Extra'

function listen(store, options = {}) {
  const env = {
    envId: 'translatehud-d4gl951eo8bef4702',
    gateway: 'https://translatehud-d4gl951eo8bef4702.api.tcloudbasegateway.com',
    apiKey: 'server-secret-key',
    baseURL: 'https://api.deepseek.com/v1',
    model: 'server-model',
    ...options.env
  }
  const verifyUser = options.verifyUser || (async ({ token }) => {
    if (token === 'email-token') return { uid: 'email-user', hasEligiblePhone: false }
    if (token === 'phone-token') return { uid: 'phone-user', hasEligiblePhone: true }
    if (token === 'other-email') return { uid: 'other-email', hasEligiblePhone: false }
    if (token === 'other-phone') return { uid: 'other-phone', hasEligiblePhone: true }
    throw new Error('nope')
  })
  const server = http.createServer(createRequestListener({
    store,
    env,
    verifyUser,
    forward: async () => { throw new Error('translation must not run') },
    now: () => 1_700_000_000_000
  }))
  return new Promise((resolve) => {
    server.listen(0, '127.0.0.1', () => {
      const { port } = server.address()
      resolve({ server, base: `http://127.0.0.1:${port}` })
    })
  })
}

async function request(base, path, { token, body, method } = {}) {
  const response = await fetch(`${base}${path}`, {
    method: method || 'POST',
    headers: {
      'Content-Type': 'application/json',
      ...(token ? { Authorization: `Bearer ${token}` } : {})
    },
    body: method === 'GET' ? undefined : JSON.stringify(body == null ? {} : body)
  })
  const text = await response.text()
  let json = null
  try { json = JSON.parse(text) } catch { json = null }
  return { status: response.status, text, json }
}

function hiddenExtra(text) {
  assert.equal(text.includes(EXTRA_CODE), false)
  assert.equal(text.includes('server-secret-key'), false)
}

test('public and extra codes share one 200-redeem pool and status shows only the public code', async () => {
  assert.equal(PUBLIC_CODE, 'translatehud-200')
  assert.equal(DEFAULT_MAX_REDEEMS, 200)
  const store = new MemoryAccountStore()
  store.invite = { redeemedCount: 0, codes: [EXTRA_CODE] }
  const { server, base } = await listen(store)
  try {
    const before = await request(base, '/v1/trial/invite-status', { method: 'GET' })
    assert.equal(before.status, 200)
    assert.equal(before.json.code, PUBLIC_CODE)
    assert.equal(before.json.maxRedeems, 200)
    assert.equal(before.json.remaining, 200)
    assert.equal(before.json.redeemedCount, 0)
    assert.equal(before.json.exhausted, false)
    assert.equal(before.json.codes, undefined)
    hiddenExtra(before.text)

    const email = await request(base, '/v1/trial/redeem', {
      token: 'email-token',
      body: { code: `  ${PUBLIC_CODE}  `, phone_number: '+86 13800138000' }
    })
    assert.equal(email.status, 200)
    assert.equal(email.json.userId, 'email-user')
    assert.equal(email.json.giftedNow, true)
    assert.equal(email.json.giftMicroYuan, GIFT_MICRO_YUAN)
    assert.equal(email.json.balanceMicroYuan, GIFT_MICRO_YUAN)
    assert.equal(email.json.canRedeemInvite, true)

    const afterEmail = await request(base, '/v1/trial/invite-status', { method: 'GET' })
    assert.equal(afterEmail.json.code, PUBLIC_CODE)
    assert.equal(afterEmail.json.remaining, 199)
    assert.equal(afterEmail.json.redeemedCount, 1)
    assert.equal(afterEmail.json.maxRedeems, 200)
    hiddenExtra(afterEmail.text)

    const phone = await request(base, '/v1/trial/redeem', {
      token: 'phone-token',
      body: { code: EXTRA_CODE }
    })
    assert.equal(phone.status, 200)
    assert.equal(phone.json.userId, 'phone-user')
    assert.equal(phone.json.balanceMicroYuan, GIFT_MICRO_YUAN)
    assert.equal(phone.json.canRedeemInvite, true)

    const afterPhone = await request(base, '/v1/trial/invite-status', { method: 'GET' })
    assert.equal(afterPhone.json.code, PUBLIC_CODE)
    assert.equal(afterPhone.json.remaining, 198)
    assert.equal(afterPhone.json.redeemedCount, 2)
    assert.equal(afterPhone.json.exhausted, false)
    hiddenExtra(afterPhone.text)

    const repeat = await request(base, '/v1/trial/redeem', {
      token: 'email-token',
      body: { code: EXTRA_CODE }
    })
    assert.equal(repeat.status, 409)
    assert.equal(repeat.json.error.code, 'trial_invite_claimed')
    assert.equal(store.invite.redeemedCount, 2)
  } finally {
    server.close()
  }
})

test('when the shared pool is exhausted both the public code and the extra code fail', async () => {
  const store = new MemoryAccountStore()
  store.invite = { redeemedCount: 0, codes: [EXTRA_CODE] }
  const { server, base } = await listen(store, { env: { TRIAL_INVITE_MAX_REDEEMS: '1' } })
  try {
    const phone = await request(base, '/v1/trial/redeem', {
      token: 'phone-token',
      body: { code: PUBLIC_CODE }
    })
    assert.equal(phone.status, 200)
    const status = await request(base, '/v1/trial/invite-status', { method: 'GET' })
    assert.equal(status.json.code, PUBLIC_CODE)
    assert.equal(status.json.remaining, 0)
    assert.equal(status.json.maxRedeems, 1)
    assert.equal(status.json.exhausted, true)
    hiddenExtra(status.text)

    const email = await request(base, '/v1/trial/redeem', {
      token: 'other-email',
      body: { code: EXTRA_CODE }
    })
    assert.equal(email.status, 403)
    assert.equal(email.json.error.code, 'trial_invite_exhausted')
    const otherPhone = await request(base, '/v1/trial/redeem', {
      token: 'other-phone',
      body: { code: PUBLIC_CODE }
    })
    assert.equal(otherPhone.status, 403)
    assert.equal(otherPhone.json.error.code, 'trial_invite_exhausted')
    assert.equal(store.invite.redeemedCount, 1)
    const emailSaved = await store.ensure('other-email')
    const phoneSaved = await store.ensure('other-phone')
    assert.equal(emailSaved.record.balanceMicroYuan, 0)
    assert.equal(phoneSaved.record.balanceMicroYuan, 0)
    assert.equal(emailSaved.record.giftGranted, false)
    assert.equal(phoneSaved.record.giftGranted, false)
    assert.equal(store.invite.redeemedCount, 1)
  } finally {
    server.close()
  }
})

test('invite codes keep their case; only surrounding whitespace is ignored', async () => {
  assert.equal(normalizeInviteCode(`  ${PUBLIC_CODE}  `), PUBLIC_CODE)
  assert.equal(normalizeInviteCode(`  ${EXTRA_CODE}  `), EXTRA_CODE)
  const store = new MemoryAccountStore()
  store.invite = { redeemedCount: 0, codes: [EXTRA_CODE] }
  const { server, base } = await listen(store, { env: { TRIAL_INVITE_MAX_REDEEMS: '200' } })
  try {
    for (const code of ['TranslateHUD-200', 'TRANSLATEHUD-200', 'fixture-extra', 'FIXTURE-EXTRA']) {
      const rejected = await request(base, '/v1/trial/redeem', {
        token: 'email-token',
        body: { code }
      })
      assert.equal(rejected.status, 400, code)
      assert.equal(rejected.json.error.code, 'trial_invite_invalid', code)
    }
    assert.equal(store.invite.redeemedCount, 0)
    const trimmed = await request(base, '/v1/trial/redeem', {
      token: 'phone-token',
      body: { code: ` ${EXTRA_CODE} ` }
    })
    assert.equal(trimmed.status, 200)
    assert.equal(store.invite.redeemedCount, 1)
    const status = await request(base, '/v1/trial/invite-status', { method: 'GET' })
    assert.equal(status.json.code, PUBLIC_CODE)
    assert.equal(status.json.remaining, 199)
    hiddenExtra(status.text)
  } finally {
    server.close()
  }
})
