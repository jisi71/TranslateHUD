'use strict'

const test = require('node:test')
const assert = require('node:assert/strict')
const { sourceUnitCount } = require('../src/sourceUnits')
const { quoteSource } = require('../src/trialPolicy')

// Keep these cases aligned with TranslateHUDTests/TrialSourceUnitsTests.swift.

function words(count, word = 'word') {
  return Array.from({ length: count }, () => word).join(' ')
}

test('Chinese characters count one each, including 1000 versus 1001', () => {
  assert.equal(sourceUnitCount('你好'), 2)
  assert.equal(sourceUnitCount('字'.repeat(1000)), 1000)
  assert.equal(sourceUnitCount('字'.repeat(1001)), 1001)
  assert.equal(sourceUnitCount('字\n字'), 2)
  assert.equal(sourceUnitCount('你好，世界！'), 4)
})

test('about 200 English words are under the limit and 1000 is the last allowed count', () => {
  const twoHundred = words(200, 'translation')
  assert.ok(twoHundred.length > 1000)
  assert.equal(sourceUnitCount(twoHundred), 200)
  assert.equal(quoteSource(twoHundred).ok, true)
  assert.equal(sourceUnitCount(words(1000)), 1000)
  assert.equal(quoteSource(words(1000)).ok, true)
  assert.equal(sourceUnitCount(words(1001)), 1001)
  assert.equal(quoteSource(words(1001)).ok, false)
})

test('mixed Chinese and English add together', () => {
  assert.equal(sourceUnitCount('你好 hello'), 3)
  assert.equal(sourceUnitCount(`${'字'.repeat(500)} ${words(500)}`), 1000)
  assert.equal(sourceUnitCount(`${'字'.repeat(500)} ${words(501)}`), 1001)
  assert.equal(sourceUnitCount('第1章'), 3)
})

test('an English word keeps internal apostrophes and hyphens', () => {
  assert.equal(sourceUnitCount("don't"), 1)
  assert.equal(sourceUnitCount('don’t'), 1)
  assert.equal(sourceUnitCount('well-known'), 1)
  assert.equal(sourceUnitCount('COVID-19'), 1)
  assert.equal(sourceUnitCount('mother-in-law'), 1)
  assert.equal(sourceUnitCount('café'), 1)
  assert.equal(sourceUnitCount('cafe\u0301'), 1)
  assert.equal(sourceUnitCount('2024'), 1)
  assert.equal(sourceUnitCount('Hello, world!'), 2)
  assert.equal(sourceUnitCount('3.14'), 2)
  assert.equal(sourceUnitCount('1,000'), 2)
  assert.equal(sourceUnitCount('foo_bar'), 2)
  assert.equal(sourceUnitCount('-hello'), 1)
  assert.equal(sourceUnitCount('---'), 0)
  assert.equal(sourceUnitCount("'"), 0)
})

test('Japanese, Korean, and other letters are counted per character', () => {
  assert.equal(sourceUnitCount('こんにちは'), 5)
  assert.equal(sourceUnitCount('コーヒー'), 4)
  assert.equal(sourceUnitCount('한글'), 2)
  assert.equal(sourceUnitCount('Привет'), 6)
  assert.equal(sourceUnitCount('👍'), 1)
  assert.equal(sourceUnitCount('👨‍👩‍👧‍👦'), 1)
  assert.equal(sourceUnitCount('你好👍'), 3)
})

test('script boundaries for English, Chinese, Japanese, and Korean', () => {
  assert.equal(sourceUnitCount('hello'), 1)
  assert.equal(sourceUnitCount('Hello World'), 2)
  assert.equal(sourceUnitCount('ＡＢＣ'), 1)
  assert.equal(sourceUnitCount('café latte'), 2)
  assert.equal(sourceUnitCount('日本語'), 3)
  assert.equal(sourceUnitCount('日本語です'), 5)
  assert.equal(sourceUnitCount('カタカナ'), 4)
  assert.equal(sourceUnitCount('ひらがな'), 4)
  assert.equal(sourceUnitCount('ﾊﾝｶｸ'), 4)
  assert.equal(sourceUnitCount('안녕하세요'), 5)
  assert.equal(sourceUnitCount('ㄱㄴㄷ'), 3)
  assert.equal(sourceUnitCount('한글ABC'), 3)
  assert.equal(sourceUnitCount('Hello世界'), 3)
  assert.equal(sourceUnitCount('中英mix测试'), 5)
  assert.equal(sourceUnitCount('你好, hello!'), 3)
  assert.equal(sourceUnitCount('see https://example.com'), 1)
  assert.equal(sourceUnitCount('Visit www.example.com please'), 2)
  assert.equal(sourceUnitCount('々'), 1)
  assert.equal(sourceUnitCount('〇'), 1)
  assert.equal(sourceUnitCount('〆'), 1)
  assert.equal(sourceUnitCount('ー'), 1)
  assert.equal(sourceUnitCount('𠀀'), 1)
  assert.equal(sourceUnitCount('Ⅰ'), 0)
  assert.equal(sourceUnitCount('𝐀'), 1)
})

test('markdown link destinations and bare URLs are not counted', () => {
  const long = 'a'.repeat(4000)
  assert.equal(sourceUnitCount(`[visible text](https://example.com/${long})`), 2)
  assert.equal(sourceUnitCount(`[说明](https://example.com/${long} "title")`), 2)
  assert.equal(sourceUnitCount(`![示意图](https://cdn.example.com/${long})`), 3)
  assert.equal(sourceUnitCount(`See https://example.com/${long} now.`), 2)
  assert.equal(sourceUnitCount('Go <https://example.com/abc> now'), 2)
  assert.equal(sourceUnitCount('Visit www.example.com/a/b/c please'), 2)
  assert.equal(sourceUnitCount(`详见https://example.com/${long}`), 2)
  assert.equal(sourceUnitCount(`${'字'.repeat(1000)}[文档](https://example.com/${long})`), 1002)
  assert.equal(sourceUnitCount(`${'字'.repeat(998)} [文档](https://example.com/${long})`), 1000)
  const guarded = 'See ⟦MD:link:0⟧ today'
  const original = `See [docs](https://example.com/${long}) today`
  assert.equal(sourceUnitCount(guarded), 2)
  assert.equal(sourceUnitCount(original), 3)
  assert.ok(sourceUnitCount(guarded) <= sourceUnitCount(original))
  assert.equal(sourceUnitCount('⟦MD:link:12⟧'.repeat(400)), 0)
})

test('a selection that is only a URL or only punctuation is empty', () => {
  assert.equal(sourceUnitCount(`https://example.com/${'a'.repeat(2000)}`), 0)
  assert.equal(quoteSource('https://example.com/only').code, 'trial_empty')
  assert.equal(quoteSource('   \n').code, 'trial_empty')
  assert.equal(quoteSource('!!!').code, 'trial_empty')
})
