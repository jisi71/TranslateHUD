'use strict'

const http = require('http')
const { createAccountStoreFromEnv } = require('./src/accountStore')
const { createErrorLogStoreFromEnv } = require('./src/errorLogStore')
const { createFeedbackStoreFromEnv } = require('./src/feedbackStore')
const { createRequestListener } = require('./src/httpApp')
const { readEnv } = require('./src/trialService')

const { createUsageEventStoreFromEnv } = require('./src/usageEventStore')

const env = readEnv()
const store = createAccountStoreFromEnv()
const usageEvents = createUsageEventStoreFromEnv()
const errorLog = createErrorLogStoreFromEnv()
const feedbackStore = createFeedbackStoreFromEnv()
const port = Number(process.env.PORT || 8787)
const { MAX_SOURCE_HEADER_BASE64 } = require('./src/trialPolicy')
const server = http.createServer({ maxHeaderSize: MAX_SOURCE_HEADER_BASE64 + 16 * 1024 },
  createRequestListener({ store, feedbackStore, env, errorLog, usageEvents }))

server.listen(port, () => {
  const keyState = String(env.apiKey || '').trim() ? 'configured' : 'MISSING'
  const storeState = process.env.TRIAL_STORE || 'file'
  console.log(`trial proxy listening on ${port} store=${storeState} translationKey=${keyState}`)
})
