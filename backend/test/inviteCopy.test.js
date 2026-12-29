'use strict'

const test = require('node:test')
const assert = require('node:assert/strict')
const fs = require('fs')
const path = require('path')

const root = path.join(__dirname, '..', '..')

function read(relative) {
  return fs.readFileSync(path.join(root, relative), 'utf8')
}

const surfaces = [
  'website/index.html',
  'website/js/download.js',
  'website/privacy/index.html',
  'README.md',
  'TranslateHUD/Resources/Legal/privacy-policy.md',
  'TranslateHUD/Resources/Legal/privacy-policy-en.md',
  'TranslateHUD/Resources/Legal/user-agreement.md',
  'TranslateHUD/Resources/Legal/user-agreement-en.md'
]

test('public invite wording no longer limits redemption to a mainland China phone', () => {
  const retired = ['符合条件的中国大陆手机号', 'mainland China phone']
  for (const relative of surfaces) {
    const text = read(relative)
    for (const phrase of retired) {
      assert.equal(text.includes(phrase), false, `${relative} still says ${phrase}`)
    }
  }
})

test('the website still shows only the public code, the remaining count, and the daily allowance', () => {
  const page = read('website/index.html')
  const english = read('website/en/index.html')
  const script = read('website/js/download.js')
  assert.equal(page.includes('translatehud-200'), true)
  assert.equal(script.includes('var DEFAULT_INVITE_CODE = "translatehud-200"'), true)
  assert.equal(script.includes('data-invite-remaining'), true)
  assert.equal(script.includes('剩余可兑换次数'), true)
  assert.equal(script.includes('Remaining redemptions'), true)
  assert.match(script, /手机号或邮箱账号可凭邀请码领取一次2元体验额度/)
  assert.match(script, /A phone or email account can redeem ¥2 of trial credit once/)
  assert.match(page, /手机号或邮箱账号可用 <strong>translatehud-200<\/strong> 领取一次/)
  assert.match(english, /A phone or email account can redeem <strong>translatehud-200<\/strong> once/)
  assert.match(page, /手机号或邮箱账号可用邀请码领取一次体验额度/)
  assert.match(english, /Phone or email accounts can redeem trial credit once with an invite code/)
  assert.match(page, /每天提供 3000 个原文 token，北京时间零点重置/)
  assert.match(english, /3,000 source tokens per day, reset at midnight Beijing time/)
})

test('privacy policy and user agreement match phone or email redemption', () => {
  const privacy = read('TranslateHUD/Resources/Legal/privacy-policy.md')
  const privacyEn = read('TranslateHUD/Resources/Legal/privacy-policy-en.md')
  const agreement = read('TranslateHUD/Resources/Legal/user-agreement.md')
  const agreementEn = read('TranslateHUD/Resources/Legal/user-agreement-en.md')
  assert.match(privacy, /手机号或邮箱登录后可使用每日免费额度。手机号或邮箱账号均可凭邀请码领取一次体验余额。/)
  assert.match(privacy, /更新日期：2026-12-29/)
  assert.match(privacyEn, /Signing in by phone or email gives you access to the daily free allowance\. A phone or email account can redeem an invitation code once for trial credit\./)
  assert.match(privacyEn, /Updated: December 29, 2026/)
  assert.match(agreement, /登录后可使用每日免费额度，手机号或邮箱账号还可凭邀请码领取一次体验余额/)
  assert.match(agreement, /手机号和邮箱账号均可使用每日免费额度，也可凭邀请码领取一次体验余额/)
  assert.match(agreement, /更新日期：2026-12-01/)
  assert.match(agreementEn, /Sign in by phone or email for the daily free allowance\. A phone or email account can redeem an invitation code once for trial credit\./)
  assert.match(agreementEn, /Either sign-in method can redeem an invitation code once for trial credit\./)
  assert.match(agreementEn, /Updated: December 1, 2026/)
})

test('the readme states the new invite rule and leaves the daily allowance sentence', () => {
  const readme = read('README.md')
  assert.match(readme, /\*\*每日免费额度\*\*。在「设置 → 账户」用手机号或邮箱接收验证码并登录，即可使用每日免费额度。免费额度按原文 token 计量。/)
  assert.match(readme, /手机号或邮箱账号可在同一处输入邀请码，一次性领取 ¥2/)
  assert.match(readme, /用手机号或邮箱验证码登录后可使用每日免费额度，也可凭邀请码领取 ¥2 体验余额/)
})

test('the mac redeem entry is not gated on the old phone eligibility flag', () => {
  const settings = read('TranslateHUD/Settings/SettingsView.swift')
  const store = read('TranslateHUD/Trial/TrialAccountStore.swift')
  assert.equal(settings.includes('canRedeemInvite'), false)
  assert.equal(store.includes('guard canRedeemInvite == true'), false)
  assert.match(store, /enum InviteRedeemEntry/)
  assert.match(store, /isLoggedIn && !inviteRedeemed && !isBusy/)
})

test('the example env does not put an extra code in the public invite variable', () => {
  const example = read('backend/.env.example')
  assert.match(example, /^TRIAL_INVITE_CODE=\s*$/m)
  assert.match(example, /trial_invite\/config/)
  assert.match(example, /field `codes`/)
  assert.match(example, /^TRIAL_INVITE_MAX_REDEEMS=200$/m)
})
