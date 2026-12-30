#!/usr/bin/env node
import { execFileSync } from 'node:child_process'

const ENV_ID = process.env.CLOUDBASE_ENV_ID || 'translatehud-d4gl951eo8bef4702'
const daysArg = Number(process.argv[2]) || 7
const days = Math.min(Math.max(Math.floor(daysArg), 1), 90)

function runInvoke() {
  const params = JSON.stringify({ _adminReport: true, days })
  const raw = execFileSync(
    'tcb',
    ['fn', 'invoke', 'web-analytics', '-e', ENV_ID, '--params', params],
    { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }
  )
  const match = raw.match(/Return result[：:]\s*(\{[^\n]*\})/)
  if (!match) {
    throw new Error(`无法解析云函数返回:\n${raw}`)
  }
  return JSON.parse(match[1])
}

function formatMap(obj) {
  const entries = Object.entries(obj || {}).sort((a, b) => b[1] - a[1])
  if (!entries.length) return '  (无数据)'
  return entries.map(([k, v]) => `  - ${k}: ${v}`).join('\n')
}

function main() {
  const data = runInvoke()
  if (!data || !data.ok) {
    console.error('统计查询失败:', data)
    process.exit(1)
  }

  const f = data.funnel
  console.log(`\n=== TranslateHUD 官网漏斗看板（最近 ${data.windowDays} 天） ===`)
  console.log(`生成时间: ${data.generatedAt}`)
  console.log(`事件总数: ${data.totalEvents}\n`)

  console.log('【核心转化漏斗】')
  console.log(`  1. 独立会话 (Sessions):   ${f.uniqueSessions}  (PV: ${f.pageViews})`)
  console.log(`  2. 播放演示视频:          ${f.videoPlaySessions} 会话 (${f.videoPlays} 次)`)
  console.log(`  3. 点击下载 DMG:          ${f.downloadSessions} 会话 (${f.downloadClicks} 次)  -> 转化率 ${f.sessionDownloadRate}%`)
  console.log(`  4. 复制邀请码:            ${f.inviteCopySessions} 会话 (${f.inviteCopies} 次)\n`)

  if (data.macosFunnel) {
    const mf = data.macosFunnel
    console.log('【纯 macOS 访客漏斗（剔除非 Mac 爬虫）】')
    console.log(`  1. macOS 独立会话:        ${mf.uniqueSessions}  (PV: ${mf.pageViews})`)
    console.log(`  2. 播放演示视频:          ${mf.videoPlaySessions} 会话 (${mf.videoPlays} 次)`)
    console.log(`  3. 点击下载 DMG:          ${mf.downloadSessions} 会话 (${mf.downloadClicks} 次)  -> 转化率 ${mf.sessionDownloadRate}%`)
    console.log(`  4. 复制邀请码:            ${mf.inviteCopySessions} 会话 (${mf.inviteCopies} 次)\n`)
  }

  if (Array.isArray(data.byPage)) {
    console.log('【按落地页拆分 (byPage)】')
    if (!data.byPage.length) {
      console.log('  (无数据)')
    } else {
      console.log('  页面路径                                  | 会话 | PV  | Mac会话 | 下载 | 转化率')
      console.log('  ------------------------------------------|------|-----|---------|------|-------')
      for (const row of data.byPage) {
        console.log(
          `  ${String(row.page).padEnd(41)} | ${String(row.sessions).padStart(4)} | ${String(row.pageViews).padStart(3)} | ${String(row.macosSessions).padStart(7)} | ${String(row.downloadSessions).padStart(4)} | ${String(row.sessionDownloadRate + '%').padStart(6)}`
        )
      }
    }
    console.log('')
  }

  if (Array.isArray(data.bySearchLanding)) {
    console.log('【搜索引擎 / AI 搜索着陆页 (bySearchLanding)】')
    if (!data.bySearchLanding.length) {
      console.log('  (无数据)')
    } else {
      console.log('  引擎        | 落地页                                    | PV  | 会话 | Mac会话')
      console.log('  ------------|-------------------------------------------|-----|------|--------')
      for (const row of data.bySearchLanding) {
        console.log(
          `  ${String(row.engine).padEnd(11)} | ${String(row.page).padEnd(41)} | ${String(row.pageViews).padStart(3)} | ${String(row.sessions).padStart(4)} | ${String(row.macosSessions).padStart(7)}`
        )
      }
    }
    console.log('')
  }

  console.log('【来源分布 (page_view)】')
  console.log(formatMap(data.breakdowns.source))
  console.log('\n【设备分布 (page_view)】')
  console.log(formatMap(data.breakdowns.device))
  console.log('\n【系统分布 (page_view)】')
  console.log(formatMap(data.breakdowns.os))
  console.log('\n【语言分布 (page_view)】')
  console.log(formatMap(data.breakdowns.lang))
  console.log('\n【下载线路分布 (download_click)】')
  console.log(formatMap(data.breakdowns.downloadChannel))
  console.log('\n【下载位置分布 (download_click)】')
  console.log(formatMap(data.breakdowns.downloadSlot))

  console.log('\n【按日趋势 (北京时间)】')
  if (!data.daily || !data.daily.length) {
    console.log('  (无数据)')
  } else {
    console.log('  日期         | 会话 | PV  | 视频 | 下载 | 复制码')
    console.log('  -------------|------|-----|------|------|-------')
    for (const row of data.daily) {
      console.log(
        `  ${row.day}   | ${String(row.sessions).padStart(4)} | ${String(row.page_view).padStart(3)} | ${String(row.video_play).padStart(4)} | ${String(row.download_click).padStart(4)} | ${String(row.invite_copy).padStart(6)}`
      )
    }
  }
  console.log('')
}

main()
