'use strict'

const cloudbase = require('@cloudbase/node-sdk')

const COLLECTION = 'web_analytics_events'
const ROUTE_PATH = '/v1/web/event'
const MAX_BODY_BYTES = 2048
const ALLOWED_EVENTS = new Set([
  'page_view',
  'download_click',
  'video_play',
  'invite_copy',
  'lang_switch'
])
const ALLOWED_ORIGINS = new Set([
  'https://translatehud.com',
  'https://www.translatehud.com',
  'https://jisi71.github.io',
  'http://127.0.0.1:8080',
  'http://localhost:8080'
])
const ALLOWED_DEVICES = new Set(['mobile', 'tablet', 'desktop'])
const ALLOWED_OS = new Set(['macos', 'ios', 'windows', 'android', 'linux', 'other'])
const ALLOWED_LANGS = new Set(['zh', 'en'])

let cachedDb = null

function getDb() {
  if (cachedDb) return cachedDb
  const envId = process.env.CLOUDBASE_ENV_ID || process.env.TCB_ENV || 'translatehud-d4gl951eo8bef4702'
  cachedDb = cloudbase.init({ env: envId }).database()
  return cachedDb
}

function corsHeaders(origin) {
  const allowOrigin = ALLOWED_ORIGINS.has(origin) ? origin : 'https://translatehud.com'
  return {
    'Access-Control-Allow-Origin': allowOrigin,
    'Access-Control-Allow-Methods': 'POST, OPTIONS',
    'Access-Control-Allow-Headers': 'Content-Type',
    'Access-Control-Max-Age': '86400',
    'Vary': 'Origin',
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store'
  }
}

function response(statusCode, payload, origin) {
  return {
    statusCode,
    headers: corsHeaders(origin),
    body: payload == null ? '' : JSON.stringify(payload)
  }
}

function cleanText(value, maxLen) {
  if (typeof value !== 'string') return ''
  return value.replace(/[\u0000-\u001f\u007f]/g, '').trim().slice(0, maxLen)
}

function shanghaiDay(timestampMs) {
  const shifted = new Date(timestampMs + 8 * 3600 * 1000)
  return shifted.toISOString().slice(0, 10)
}

function normalizePath(value) {
  const text = cleanText(value, 80)
  if (!text || !text.startsWith('/')) return '/'
  return text.split('?')[0].split('#')[0] || '/'
}

function sanitizeMeta(eventName, rawMeta) {
  if (!rawMeta || typeof rawMeta !== 'object' || Array.isArray(rawMeta)) return {}
  if (eventName === 'download_click') {
    const channel = rawMeta.channel === 'cn' || rawMeta.channel === 'github' ? rawMeta.channel : 'unknown'
    const slot = cleanText(rawMeta.slot, 24) || 'unknown'
    return { channel, slot }
  }
  if (eventName === 'lang_switch') {
    const to = ALLOWED_LANGS.has(rawMeta.to) ? rawMeta.to : ''
    return to ? { to } : {}
  }
  if (eventName === 'video_play') {
    const lang = ALLOWED_LANGS.has(rawMeta.lang) ? rawMeta.lang : ''
    return lang ? { lang } : {}
  }
  return {}
}

function parseBody(event) {
  if (event.body == null) return null
  if (typeof event.body !== 'string') return null
  let text = event.body
  if (event.isBase64Encoded) {
    const bytes = Buffer.from(text, 'base64')
    if (bytes.length > MAX_BODY_BYTES) return null
    text = bytes.toString('utf8')
  } else if (Buffer.byteLength(text, 'utf8') > MAX_BODY_BYTES) {
    return null
  }
  try {
    const parsed = JSON.parse(text)
    return parsed && typeof parsed === 'object' && !Array.isArray(parsed) ? parsed : null
  } catch {
    return null
  }
}

function classifySearchEngine(refHost) {
  const host = String(refHost || '').toLowerCase()
  if (!host) return ''
  if (host === 'google.com' || host.endsWith('.google.com') || /^www\.google\.[a-z.]+$/.test(host) || /^google\.[a-z.]+$/.test(host)) return 'google'
  if (host === 'bing.com' || host.endsWith('.bing.com')) return 'bing'
  if (host === 'duckduckgo.com' || host.endsWith('.duckduckgo.com')) return 'duckduckgo'
  if (host === 'baidu.com' || host.endsWith('.baidu.com')) return 'baidu'
  if (host === 'yandex.ru' || host === 'yandex.com' || host.endsWith('.yandex.ru') || host.endsWith('.yandex.com')) return 'yandex'
  if (host === 'search.yahoo.com' || host.endsWith('.search.yahoo.com')) return 'yahoo'
  if (host === 'perplexity.ai' || host.endsWith('.perplexity.ai')) return 'perplexity'
  if (host === 'chatgpt.com' || host === 'chat.openai.com') return 'chatgpt'
  if (host === 'claude.ai') return 'claude'
  return ''
}

function aggregateAdminReport(allDocs, days, now = Date.now()) {
  const counts = {
    page_view: 0,
    download_click: 0,
    video_play: 0,
    invite_copy: 0,
    lang_switch: 0
  }
  const sessions = {
    all: new Set(),
    page_view: new Set(),
    download_click: new Set(),
    video_play: new Set(),
    invite_copy: new Set()
  }
  const macCounts = {
    page_view: 0,
    download_click: 0,
    video_play: 0,
    invite_copy: 0
  }
  const macSessions = {
    all: new Set(),
    page_view: new Set(),
    download_click: new Set(),
    video_play: new Set(),
    invite_copy: new Set()
  }
  const byDay = {}
  const byDevice = {}
  const byOs = {}
  const byLang = {}
  const bySource = {}
  const byDownloadChannel = {}
  const byDownloadSlot = {}
  const byPageMap = {}
  const bySearchMap = {}

  for (const doc of allDocs) {
    const ev = doc.event
    if (Object.prototype.hasOwnProperty.call(counts, ev)) counts[ev] += 1
    const sid = doc.sessionId || doc._id
    const page = normalizePath(doc.page)
    const isMac = doc.os === 'macos'

    sessions.all.add(sid)
    if (sessions[ev]) sessions[ev].add(sid)

    if (isMac) {
      if (Object.prototype.hasOwnProperty.call(macCounts, ev)) macCounts[ev] += 1
      macSessions.all.add(sid)
      if (macSessions[ev]) macSessions[ev].add(sid)
    }

    if (!byPageMap[page]) {
      byPageMap[page] = {
        page,
        pageViews: 0,
        sessions: new Set(),
        macosSessions: new Set(),
        downloadSessions: new Set(),
        downloadClicks: 0
      }
    }

    const day = doc.day || shanghaiDay(doc.createdAtMs || now)
    if (!byDay[day]) {
      byDay[day] = { page_view: 0, download_click: 0, video_play: 0, invite_copy: 0, sessions: new Set() }
    }
    byDay[day].sessions.add(sid)
    if (ev === 'page_view' || ev === 'download_click' || ev === 'video_play' || ev === 'invite_copy') {
      byDay[day][ev] += 1
    }

    if (ev === 'page_view') {
      const dev = doc.device || 'unknown'
      byDevice[dev] = (byDevice[dev] || 0) + 1
      const os = doc.os || 'unknown'
      byOs[os] = (byOs[os] || 0) + 1
      const lang = doc.lang || 'unknown'
      byLang[lang] = (byLang[lang] || 0) + 1
      const source = doc.utmSource ? `utm:${doc.utmSource}` : (doc.refHost || 'direct')
      bySource[source] = (bySource[source] || 0) + 1

      byPageMap[page].pageViews += 1
      byPageMap[page].sessions.add(sid)
      if (isMac) byPageMap[page].macosSessions.add(sid)

      const engine = classifySearchEngine(doc.refHost)
      if (engine) {
        const key = `${engine}|${page}`
        if (!bySearchMap[key]) {
          bySearchMap[key] = {
            engine,
            page,
            pageViews: 0,
            sessions: new Set(),
            macosSessions: new Set()
          }
        }
        bySearchMap[key].pageViews += 1
        bySearchMap[key].sessions.add(sid)
        if (isMac) bySearchMap[key].macosSessions.add(sid)
      }
    }

    if (ev === 'download_click') {
      const channel = (doc.meta && doc.meta.channel) || 'unknown'
      const slot = (doc.meta && doc.meta.slot) || 'unknown'
      byDownloadChannel[channel] = (byDownloadChannel[channel] || 0) + 1
      byDownloadSlot[slot] = (byDownloadSlot[slot] || 0) + 1
      byPageMap[page].downloadClicks += 1
      byPageMap[page].downloadSessions.add(sid)
    }
  }

  const daily = Object.keys(byDay)
    .sort()
    .map((day) => ({
      day,
      sessions: byDay[day].sessions.size,
      page_view: byDay[day].page_view,
      video_play: byDay[day].video_play,
      download_click: byDay[day].download_click,
      invite_copy: byDay[day].invite_copy
    }))

  const byPage = Object.values(byPageMap)
    .filter((entry) => entry.pageViews > 0 || entry.downloadClicks > 0)
    .map((entry) => {
      const sess = entry.sessions.size
      const dlSess = entry.downloadSessions.size
      return {
        page: entry.page,
        sessions: sess,
        pageViews: entry.pageViews,
        macosSessions: entry.macosSessions.size,
        downloadSessions: dlSess,
        downloadClicks: entry.downloadClicks,
        sessionDownloadRate: sess > 0 ? Number(((dlSess / sess) * 100).toFixed(1)) : 0
      }
    })
    .sort((a, b) => b.pageViews - a.pageViews || b.downloadClicks - a.downloadClicks)

  const bySearchLanding = Object.values(bySearchMap)
    .map((entry) => ({
      engine: entry.engine,
      page: entry.page,
      pageViews: entry.pageViews,
      sessions: entry.sessions.size,
      macosSessions: entry.macosSessions.size
    }))
    .sort((a, b) => b.pageViews - a.pageViews || a.engine.localeCompare(b.engine))

  const pvSessions = sessions.page_view.size || sessions.all.size
  const dlSessions = sessions.download_click.size
  const macPvSessions = macSessions.page_view.size || macSessions.all.size
  const macDlSessions = macSessions.download_click.size

  return {
    ok: true,
    windowDays: days,
    generatedAt: new Date(now).toISOString(),
    totalEvents: allDocs.length,
    funnel: {
      uniqueSessions: pvSessions,
      pageViews: counts.page_view,
      videoPlaySessions: sessions.video_play.size,
      videoPlays: counts.video_play,
      downloadSessions: dlSessions,
      downloadClicks: counts.download_click,
      inviteCopySessions: sessions.invite_copy.size,
      inviteCopies: counts.invite_copy,
      sessionDownloadRate: pvSessions > 0 ? Number(((dlSessions / pvSessions) * 100).toFixed(1)) : 0
    },
    macosFunnel: {
      uniqueSessions: macPvSessions,
      pageViews: macCounts.page_view,
      videoPlaySessions: macSessions.video_play.size,
      videoPlays: macCounts.video_play,
      downloadSessions: macDlSessions,
      downloadClicks: macCounts.download_click,
      inviteCopySessions: macSessions.invite_copy.size,
      inviteCopies: macCounts.invite_copy,
      sessionDownloadRate: macPvSessions > 0 ? Number(((macDlSessions / macPvSessions) * 100).toFixed(1)) : 0
    },
    breakdowns: {
      device: byDevice,
      os: byOs,
      lang: byLang,
      source: bySource,
      downloadChannel: byDownloadChannel,
      downloadSlot: byDownloadSlot
    },
    byPage,
    bySearchLanding,
    daily
  }
}

async function buildAdminReport(daysInput) {
  const days = Math.min(Math.max(Number(daysInput) || 7, 1), 90)
  const now = Date.now()
  const sinceMs = now - days * 24 * 3600 * 1000
  const db = getDb()
  const _ = db.command

  const allDocs = []
  const batchSize = 500
  let skip = 0
  while (skip < 10000) {
    const res = await db
      .collection(COLLECTION)
      .where({ createdAtMs: _.gte(sinceMs) })
      .orderBy('createdAtMs', 'desc')
      .skip(skip)
      .limit(batchSize)
      .get()
    const list = Array.isArray(res.data) ? res.data : []
    allDocs.push(...list)
    if (list.length < batchSize) break
    skip += batchSize
  }

  return aggregateAdminReport(allDocs, days, now)
}

exports.main = async function main(event = {}) {
  const method = event.httpMethod || event.method

  // Direct CLI/SDK admin invocations (never reachable via HTTP trigger).
  if (!method && event._adminInit === true) {
    try {
      await getDb().createCollection(COLLECTION)
      return { ok: true, created: COLLECTION }
    } catch (err) {
      return { ok: true, created: false, detail: err && err.message ? err.message : String(err) }
    }
  }
  if (!method && event._adminReport === true) {
    return buildAdminReport(event.days)
  }

  const headers = {}
  for (const [k, v] of Object.entries(event.headers || {})) {
    if (typeof v === 'string') headers[k.toLowerCase()] = v
  }
  const origin = headers.origin || ''
  const reqPath = String(event.path || (event.requestContext && event.requestContext.path) || '').split('?')[0]

  if (method === 'OPTIONS') {
    return response(204, null, origin)
  }

  if (reqPath && reqPath !== ROUTE_PATH && reqPath !== '/') {
    return response(404, { error: 'not_found' }, origin)
  }

  if (method !== 'POST') {
    return response(405, { error: 'method_not_allowed' }, origin)
  }

  const body = parseBody(event)
  if (!body) {
    return response(400, { error: 'invalid_body' }, origin)
  }

  const eventName = cleanText(body.event, 32)
  if (!ALLOWED_EVENTS.has(eventName)) {
    return response(400, { error: 'invalid_event' }, origin)
  }

  const now = Date.now()
  const doc = {
    event: eventName,
    page: normalizePath(body.page),
    lang: ALLOWED_LANGS.has(body.lang) ? body.lang : 'zh',
    device: ALLOWED_DEVICES.has(body.device) ? body.device : 'desktop',
    os: ALLOWED_OS.has(body.os) ? body.os : 'other',
    refHost: cleanText(body.refHost, 80).toLowerCase(),
    utmSource: cleanText(body.utmSource, 48),
    utmMedium: cleanText(body.utmMedium, 48),
    utmCampaign: cleanText(body.utmCampaign, 48),
    sessionId: cleanText(body.sessionId, 32),
    meta: sanitizeMeta(eventName, body.meta),
    day: shanghaiDay(now),
    createdAtMs: now,
    createdAt: new Date(now).toISOString()
  }

  try {
    await getDb().collection(COLLECTION).add(doc)
    return response(202, { ok: true }, origin)
  } catch (err) {
    return response(503, { error: 'storage_unavailable' }, origin)
  }
}

exports.classifySearchEngine = classifySearchEngine
exports.aggregateAdminReport = aggregateAdminReport
