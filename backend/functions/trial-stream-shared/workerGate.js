'use strict'

const { createHmac, timingSafeEqual } = require('node:crypto')

const DIRECT_TRANSLATION_PATHS = new Set([
  '/v1/chat/completions',
  '/v1-screenshot/chat/completions'
])

function workerKey(accessKey) {
  if (!accessKey) throw new Error('Worker authentication is unconfigured')
  return createHmac('sha256', accessKey).update('TranslateHUD:queue-worker:v1').digest('hex')
}

function signJob(key, id, timestamp, authorization, source) {
  return createHmac('sha256', key).update(JSON.stringify([id, timestamp, authorization, source ?? null])).digest('hex')
}

function restrictWorker(listener, accessKey) {
  const key = workerKey(accessKey)
  return (req, res) => {
    const path = req.url?.split('?', 1)[0]
    if (req.method === 'POST' && DIRECT_TRANSLATION_PATHS.has(path)) {
      return listener(req, res)
    }

    const signature = req.headers['x-translatehud-worker-signature']
    const timestamp = req.headers['x-translatehud-worker-time']
    const jobId = req.headers['x-translatehud-queue-job']
    if (req.method !== 'POST' || req.url !== '/v1-queued-worker/chat/completions'
        || typeof signature !== 'string' || !/^[a-f0-9]{64}$/.test(signature)
        || typeof timestamp !== 'string' || !/^\d{13}$/.test(timestamp) || Math.abs(Date.now() - Number(timestamp)) > 20_000
        || typeof jobId !== 'string' || !/^[a-f0-9-]{36}$/.test(jobId)
        || !timingSafeEqual(Buffer.from(signature, 'hex'), Buffer.from(signJob(key, jobId, timestamp,
          req.headers.authorization, req.headers['x-translatehud-source']), 'hex'))) {
      res.writeHead(404, { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' })
      res.end(JSON.stringify({ error: { code: 'not_found', message: '没有这个接口。' } }))
      return
    }
    res.setHeader('X-TranslateHUD-Worker-Ack', jobId)
    return listener(req, res)
  }
}

module.exports = { workerKey, restrictWorker, signJob }
