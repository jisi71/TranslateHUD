'use strict'

const crypto = require('crypto')
const { MESSAGES, normalizeRecord, readDisplayNo, settleCharge, displayFen } = require('./trialPolicy')

const { dailyQuota } = require('./dailyQuota')

const MAX_INFLIGHT = 3
const INFLIGHT_LEASE_MS = 180 * 1000

function activeSlots(record, now) {
  const slots = record && Array.isArray(record.inflight) ? record.inflight : []
  return slots.filter((slot) => slot && Number(slot.until) > now)
}

// Holds one slot for this account until release, or until the lease expires
// after a crash. Expired slots do not count, so a dead process cannot stick
// the account at the cap. Source tokens are reserved before calling the provider.
function acquireSlot(record, now, sourceTokens = 0) {
  const current = record ? normalizeRecord(record) : null
  if (!current || readDisplayNo(current) <= 0) return { ok: false, needsAccount: true }
  const slots = activeSlots(current, now)
  const pruned = slots.length !== current.inflight.length
  const prunedRecord = pruned ? { ...current, inflight: slots } : current
  const quota = dailyQuota(current, now)
  const free = current.balanceMicroYuan <= 0
  const reserved = slots.filter(slot => slot.free && slot.dailyDay === quota.dailyDay)
    .reduce((sum, slot) => sum + slot.sourceTokens, 0)
  // Complete the last admitted request even when it takes usage past the limit.
  if (free && quota.dailyTokens + reserved >= quota.dailyLimit) {
    return { ok: false, status: 429, code: 'trial_daily_limit',
      message: '今日免费额度已用完，请明天再试，或在设置里填写自己的 API Key。', record: prunedRecord }
  }
  if (slots.length >= MAX_INFLIGHT) {
    return {
      ok: false,
      status: 429,
      code: 'trial_concurrency',
      message: MESSAGES.concurrency,
      record: prunedRecord
    }
  }
  if (free && typeof sourceTokens === 'function') {
    try {
      sourceTokens = sourceTokens()
    } catch {
      return { ok: false, status: 503, code: 'trial_not_configured', message: MESSAGES.notConfigured, record: prunedRecord }
    }
  }
  if (free && (!Number.isSafeInteger(sourceTokens) || sourceTokens <= 0)) {
    return { ok: false, needsSourceTokens: true, record: prunedRecord }
  }
  const slotId = crypto.randomUUID()
  return {
    ok: true,
    slotId,
    free,
    record: {
      ...current,
      inflight: slots.concat([{ id: slotId, until: now + INFLIGHT_LEASE_MS, dailyDay: quota.dailyDay, sourceTokens: free ? sourceTokens : 0, free }])
    }
  }
}

function releaseSlot(record, slotId) {
  const current = record ? normalizeRecord(record) : null
  if (!current) return null
  return {
    ...current,
    inflight: current.inflight.filter((slot) => slot.id !== slotId)
  }
}

function settleSlot(record, cost, slotId, now) {
  if (!slotId) return settleCharge(record, cost)
  const current = normalizeRecord(record)
  const slot = current && current.inflight.find(item => item.id === slotId)
  if (!slot) throw new Error('translation reservation missing')
  const quota = dailyQuota(current, now)
  if (slot.free && (!Number.isSafeInteger(slot.sourceTokens) || slot.sourceTokens <= 0)) {
    throw new Error('source token count missing')
  }
  const next = { ...current, dailyDay: quota.dailyDay, dailyTokens: quota.dailyTokens }
  // A call crossing midnight belongs to the day when it was admitted.
  if (slot.free && slot.dailyDay === quota.dailyDay) next.dailyTokens += slot.sourceTokens
  const settled = settleCharge(next, slot.free ? 0 : cost)
  settled.costMicroYuan = cost
  settled.costFen = displayFen(cost)
  settled.record = releaseSlot(settled.record, slotId)
  return { ...settled, ...dailyQuota(settled.record, now) }
}

module.exports = {
  settleSlot,
  MAX_INFLIGHT,
  INFLIGHT_LEASE_MS,
  acquireSlot,
  releaseSlot
}
