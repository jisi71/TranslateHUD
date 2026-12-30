'use strict'

// Executed only by scripts/backend-ab.py. The service ZIPs never contain this runner.
// Inject synthetic auth and an in-memory store, not a user's CloudBase access token.
const fs = require('node:fs')
const http = require('node:http')
const { once } = require('node:events')
const { join } = require('node:path')
const { randomUUID } = require('node:crypto')
const { createRequire } = require('node:module')
const { performance } = require('node:perf_hooks')
const { Readable } = require('node:stream')
const assert = require('node:assert/strict')

const elapsed = start => performance.now() - start
function simulate({ payload }) {
  const usage = { prompt_tokens: 100, completion_tokens: 10, total_tokens: 110, prompt_cache_hit_tokens: 0 }
  if (payload.stream) {
    const sse = [{ choices: [{ delta: { content: '测试' }, finish_reason: 'stop' }] }, { choices: [], usage }]
    return { status: 200, stream: Readable.from(sse.map(v => Buffer.from('data: '+JSON.stringify(v)+'\n\n'))
      .concat(Buffer.from('data: [DONE]\n\n'))) }
  }
  const cells = JSON.parse(payload.messages[1].content)
  const content = JSON.stringify({ results: cells.map(({ i }) => ({ i, t: '测试' })) })
  return { status: 200, text: JSON.stringify({ choices: [{ message: { content }, finish_reason: 'stop' }], usage }) }
}

async function service(directory, config) {
  const load = createRequire(join(directory, 'index.js'))
  const store = new (load('./src/accountStore').MemoryAccountStore)()
  const usageEvents = new (load('./src/usageEventStore').MemoryUsageEventStore)()
  const forward = load('./src/upstream').defaultForward
  const sourceTokens = load('./src/sourceTokens').countSourceTokens
  const { restrictWorker } = load('./workerGate')
  const { createRequestListener } = load('./src/httpApp')
  const prices = load('./src/usageBilling')
  const signingKey = randomUUID()
  const cfg = load('./src/trialService').readEnv({ TRANSLATION_API_KEY: config.key,
    TRANSLATION_MODEL: config.model, TRANSLATION_BASE_URL: config.endpoint, CLOUDBASE_ENV_ID: 'offline' })
  let current
  const listener = createRequestListener({ env: cfg, store, usageEvents,
    verifyUser: async credentials => credentials.token === current.token ? { uid: current.uid } : null,
    forward: async options => {
      assert.equal(++current.forwarded, 1)
      assert.equal(options.endpoint, config.endpoint)
      assert.equal(options.payload.model, config.model)
      current.indexed = options.payload.messages[0].content.includes('Indexed lines v1.')
      return config.simulation ? simulate(options) : forward(options)
    } })
  const server = http.createServer({ maxHeaderSize: 81920 }, restrictWorker(listener, signingKey))
  sourceTokens('')
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  const base = 'http://127.0.0.1:'+server.address().port
  async function request(job) {
    const uid = randomUUID()
    const balance = job.paid ? 2000000 : 0
    store.users.set(uid, { balanceMicroYuan: balance, displayNo: 1, giftGranted: job.paid })
    const stream = job.protocol === 'stream'
    // Real sessions have a stable subject. Never recycle one cached identity
    // across synthetic accounts, even for two calls with identical source.
    const audit = { uid, token: randomUUID(), indexed: false, forwarded: 0 }
    current = audit
    const row = { id: job.id, round: job.round, status: null, firstMS: null, content: '', finish: null,
      error: null, usage: null, settled: false }
    const request = { method: 'POST', redirect: 'error', signal: AbortSignal.timeout(95000),
      headers: { 'Content-Type': 'application/json', Authorization: 'Bearer '+audit.token,
        'X-TranslateHUD-Source': Buffer.from(job.source).toString('base64') }, body: JSON.stringify(job.body) }
    const start = performance.now()
    const receipts = []
    try {
      const response = await fetch(base+job.route, request)
      row.status = response.status
      if (!response.ok) {
        await response.arrayBuffer()
        row.error = 'HTTP_'+response.status
      } else if (stream) {
        let pending = '', done = false
        const decoder = new TextDecoder()
        for await (const chunk of response.body) {
          pending += decoder.decode(chunk, { stream: true })
          const lines = pending.split(/\r?\n/)
          pending = lines.pop()
          for (const line of lines) {
            if (!line.startsWith('data:')) continue
            const text = line.slice(5).trim()
            if (text === '[DONE]') { done = true; continue }
            if (done) throw Error('data after done')
            const value = JSON.parse(text)
            if (value.translatehud_trial) receipts.push(value.translatehud_trial)
            if (value.usage) row.usage = value.usage
            const choice = value.choices?.[0]
            row.finish = choice?.finish_reason || row.finish
            row.content += choice?.delta?.content || ''
            const first = row.content.trimStart()
            if (row.firstMS === null && first && (!audit.indexed || /^\[1\]\s+\S/.test(first))) {
              row.firstMS = elapsed(start)
            }
          }
        }
        if (!done) row.error = 'truncated'
      } else {
        const value = await response.json()
        row.usage = value.usage
        row.content = value.choices?.[0]?.message?.content || ''
        row.finish = value.choices?.[0]?.finish_reason
        if (value.translatehud_trial) receipts.push(value.translatehud_trial)
      }
    } catch (error) {
      row.error = error.name
    }
    row.totalMS = elapsed(start)
    row.indexed = audit.indexed
    row.forwarded = audit.forwarded
    const entry = store.users.get(uid)
    const events = usageEvents.events.filter(x => x.userId === uid)
    const usage = prices.parseUsage(row.usage)
    const cost = usage && prices.costMicroYuanFromUsage(usage, prices.readTrialPrices(cfg))
    const receipt = receipts[0]
    const daily = job.paid ? 0 : sourceTokens(job.source)
    const debit = job.paid ? Math.min(cost, balance) : 0
    row.settled = Boolean(usage && receipt && receipts.length === 1 && events.length === 1 &&
      receipt.costMicroYuan === cost && receipt.chargedMicroYuan === debit &&
      receipt.promptTokens === usage.promptTokens && receipt.completionTokens === usage.completionTokens &&
      receipt.balanceMicroYuan === balance - debit && entry.balanceMicroYuan === balance - debit &&
      events[0].chargedMicroYuan === debit && events[0].costMicroYuan === cost &&
      receipt.dailyTokens === daily && entry.dailyTokens === daily && entry.inflight.length === 0)
    row.meter = { paid: job.paid, sourceTokens: daily, receipts: receipts.length, events: events.length,
      costMicroYuan: receipt?.costMicroYuan, chargedMicroYuan: receipt?.chargedMicroYuan }
    if (!row.settled && !row.error) row.error = 'settlement'
    return row
  }
  return { request, stop() { server.close(); server.closeAllConnections() } }
}

async function main() {
  process.umask(0o077)
  // A pipe may split a UTF-8 character between reads. Decode the entire plan
  // once, then check every billed source before contacting either provider.
  const chunks = []
  for await (const chunk of process.stdin) chunks.push(chunk)
  const config = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(Buffer.concat(chunks)))
  for (const job of config.jobs) {
    const content = job.body.messages[1].content
    const source = job.body.stream ? content : JSON.parse(content).map(item => item.text).join('\n')
    if (source !== job.source) throw Error('unmatched input')
  }
  if (!/^https:\/\/api\.deepseek\.com\/(?:v1\/)?chat\/completions$/.test(config.endpoint) ||
      !['deepseek-v4-flash', 'deepseek-flash'].includes(config.model) || !config.key) throw Error('provider')
  const peers = {}
  try {
    for (const name of ['before','after']) peers[name] = await service(config[name], config)
    for (const [index, job] of config.jobs.entries()) {
      const order = index % 2 ? ['before','after'] : ['after','before']
      // One request per arm at a time. No automatic resend on a lost receipt.
      const started = new Date().toISOString()
      const pair = await Promise.all(order.map(async name => [name, await peers[name].request(job)]))
      const result = { started, index, ...Object.fromEntries(pair) }
      fs.writeFileSync(join(config.output, 'pair-'+index+'.json'), JSON.stringify(result), { flag: 'wx' })
      if (pair.some(([,row]) => row.error || !row.settled || row.forwarded !== 1)) {
        process.stderr.write('Incomplete comparison, preserved pair '+index+'\n')
        process.exitCode = 2
        break
      }
    }
  } finally {
    for (const side of Object.values(peers)) side.stop()
  }
}
main().catch(error => { process.stderr.write('Comparison stopped: '+error.name+'\n'); process.exitCode = 2 })
