'use strict'

const http = require('http')
const { performance } = require('node:perf_hooks')
const { createAccountStoreFromEnv } = require('./src/accountStore')
const { createErrorLogStoreFromEnv } = require('./src/errorLogStore')
const { createFeedbackStoreFromEnv } = require('./src/feedbackStore')
const { createRequestListener } = require('./src/httpApp')
const { countSourceTokens } = require('./src/sourceTokens')
const { readEnv } = require('./src/trialService')

const { createUsageEventStoreFromEnv } = require('./src/usageEventStore')

const env = readEnv()
const store = createAccountStoreFromEnv()
const usageEvents = createUsageEventStoreFromEnv()
const errorLog = createErrorLogStoreFromEnv()
const feedbackStore = createFeedbackStoreFromEnv()
const port = Number(process.env.PORT || 8787)
const { restrictWorker } = require('./workerGate')
const listener = createRequestListener({ store, feedbackStore, env, errorLog, usageEvents })
const { MAX_SOURCE_HEADER_BASE64 } = require('./src/trialPolicy')
const server = http.createServer({ maxHeaderSize: MAX_SOURCE_HEADER_BASE64 + 16 * 1024 },
  restrictWorker(listener, process.env.CLOUDBASE_APIKEY))

const version = process.env.SCF_FUNCTIONVERSION || ''
if (/^[1-9]\d*$/.test(version)) {
  const start = performance.now()
  countSourceTokens('')
  console.log(JSON.stringify({
    event: 'trial_tokenizer_ready',
    version,
    duration_ms: Math.round(performance.now() - start)
  }))
}

server.listen(port, () => {
  const keyState = String(env.apiKey || '').trim() ? 'configured' : 'MISSING'
  const storeState = process.env.TRIAL_STORE || 'file'
  console.log(`trial proxy listening on ${port} store=${storeState} translationKey=${keyState}`)
})
