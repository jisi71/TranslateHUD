'use strict'

const { feedbackDayKey } = require('./trialPolicy')

const DAILY_LIMIT = 3000

function dailyQuota(record, now = Date.now()) {
  const dailyDay = feedbackDayKey(now)
  const dailyTokens = record && record.dailyDay === dailyDay
    ? Math.max(0, Math.floor(Number(record.dailyTokens) || 0)) : 0
  const nextDay = Date.parse(`${dailyDay}T00:00:00+08:00`) + 86400000
  return { dailyDay, dailyTokens, dailyCharacters: dailyTokens, dailyLimit: DAILY_LIMIT, dailyResetsAt: nextDay }
}

module.exports = { DAILY_LIMIT, dailyQuota }
