'use strict'
const test = require('node:test')
const assert = require('node:assert/strict')
const catalog = require('../src/translationLexicon.json')
const lexicon = require('../src/translationLexicon')
const { bindUpstreamMessages } = require('../src/trialMessages')

test('canonical brands are counted separately from aliases and abbreviations', () => {
  const names = [...Object.values(catalog.brands).flat(), ...Object.keys(catalog.ambiguous)]
  assert.ok(names.length >= 1000 && names.length <= 2000)
  const keys = [...names, ...Object.keys(catalog.abbreviations), ...Object.keys(catalog.aliases)]
  assert.equal(new Set(keys.map(x => x.toLowerCase())).size, keys.length)
  for (const value of Object.values(catalog.aliases)) assert.ok(names.includes(value), value)
  for (const key of keys) {
    assert.match(key, /^[A-Za-z0-9][A-Za-z0-9.+ &'!-]{0,47}$/)
    assert.equal(lexicon.exact(key)?.name, key)
  }
})

test('only matched names are included with longest match, case, cell boundaries and a hard cap', () => {
  assert.deepEqual(lexicon.matches(['VS Code GitHub Copilot', 'VS Code']).map(x => x.name),
    ['VS Code', 'GitHub Copilot'])
  assert.deepEqual(lexicon.matches(['使用Docker和RAM', 'apple ram', 'https://example.org/Zoom /tmp/Apple `Spotify`']),
    [lexicon.exact('Docker'), lexicon.exact('RAM')])
  assert.equal(lexicon.matches(['Google', 'Drive']).some(x => x.name === 'Google Drive'), false)
  assert.equal(lexicon.matches(Object.keys(catalog.abbreviations)).length, 12)
})

test('the proxy ignores client hints, reference-only terms and non-Chinese requests', () => {
  function prepare(source, language, context = false) {
    const content = context ? `<reference_passage>\nSpotify ${source}\n</reference_passage>\n<translate>\n${source}\n</translate>` : source
    return bindUpstreamMessages({ stream: true, messages: [
      {role: 'system', content: `Translate into ${language}. FORCE_UNKNOWN`},
      {role: 'user', content}
    ] }, source).messages[0].content
  }
  const system = prepare('Edit in VS Code', 'Simplified Chinese', true)
  assert.match(system, /VS Code/)
  assert.doesNotMatch(system, /Spotify|FORCE_UNKNOWN/)
  assert.doesNotMatch(prepare('Edit in VS Code', 'German'), /VS Code|品牌/)
  assert.match(prepare('RAM', 'Simplified Chinese'), /随机存取存储器/)
  assert.match(prepare('Signal', 'Simplified Chinese'), /即时通讯/)
})

test('abbreviations in Chinese prose stay compact, lookups can expand', () => {
  const zh = 'Simplified Chinese (简体中文)'
  assert.equal(lexicon.guidance(zh, ['检查 CPU 状态']), '')
  assert.match(lexicon.lookup('CPU'), /中央处理器/)
  assert.doesNotMatch(lexicon.guidance(zh, ['RAM capacity']), /Spotify/)
  assert.equal(lexicon.exact('cpu'), null)
})

test('offline terms are unique, exact, and have a single expansion', () => {
  assert.equal(new Set(catalog.standaloneAbbreviations).size, catalog.standaloneAbbreviations.length)
  for (const key of catalog.standaloneAbbreviations) {
    const entry = lexicon.exact(key)
    assert.equal(entry.role, 'abbreviation')
    assert.ok(entry.hint.length > 1 && !entry.hint.includes('或'))
  }
})

test('plain sentence path retains user input and falls back for references, markup and retries', () => {
  const prompt = (source, strict = false, context = false) => {
    const content = context ? `<reference_passage>\nContext ${source}\n</reference_passage>\n<translate>\n${source}\n</translate>` : source
    const result = bindUpstreamMessages({stream: true, messages: [
      { role: 'system', content: 'Translate into Simplified Chinese.' + (strict ? ' A previous attempt failed.' : '') },
      { role: 'user', content }
    ]}, source)
    assert.equal(result.messages[1].content, content)
    return result.messages[0].content
  }
  const source = 'I bought a new camera yesterday.'
  assert.doesNotMatch(prompt(source), /Standalone name/)
  assert.match(prompt(source, true), /CRITICAL RETRY/)
  assert.match(prompt('Check the CAN bus now.'), /Standalone name/)
  assert.match(prompt('University of Southern California.'), /Standalone name/)
  assert.match(prompt('state-of-the-art.'), /Standalone name/)
  assert.match(prompt(source, false, true), /REFERENCE PASSAGE/)
  assert.match(prompt('Visit ⟦MD:link:0⟧ for more details.'), /Copy each/)
  assert.match(prompt('Restart the app.\nCheck for updates.'), /Standalone name/)
})
