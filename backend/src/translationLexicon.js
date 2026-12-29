'use strict'

const data = require('./translationLexicon.json')
const index = new Map()
function add(name, role, hint) {
  index.set(name.toLowerCase(), { name, role, hint })
}
for (const names of Object.values(data.brands)) for (const name of names) add(name, 'brand')
for (const [name, hint] of Object.entries(data.ambiguous)) add(name, 'ambiguous', hint)
for (const [name, hint] of Object.entries(data.abbreviations)) add(name, 'abbreviation', hint)
for (const alias of Object.keys(data.aliases)) add(alias, 'brand')

function exact(text) {
  const entry = index.get(text.toLowerCase())
  if (!entry) return null
  return entry.name === text || (entry.role !== 'abbreviation' && /[A-Z]/.test(text)) ? entry : null
}

// Avoid probing multiple substrings for tokens that cannot start a phrase.
const phraseStarts = new Set()
for (const name of index.keys()) {
  const first = name.match(/^[a-z0-9_]+/)?.[0]
  if (first && first !== name) phraseStarts.add(first)
}

// Match only the billed text. Source fragments never enter the system message.
function matches(texts, forPrompt = false) {
  const found = new Map()
  for (const text of texts) {
    const mixedChinese = forPrompt && /\p{Script=Han}/u.test(text)
    const tokens = [...text.matchAll(/https?:\/\/\S+|www\.\S+|[\w.+-]{1,128}@\S+|(?:~?\/|[A-Za-z]:\\)\S+|`[^`\n]*`|⟦[^⟧\n]*⟧|([A-Za-z0-9_]+)/gi)]
    for (let i = 0; i < tokens.length; i++) {
      if (!tokens[i][1]) continue
      const start = tokens[i].index
      const phrase = phraseStarts.has(tokens[i][1].toLowerCase())
      let end = i
      while (phrase && end + 1 < Math.min(i + 6, tokens.length) && tokens[end + 1][1] &&
             tokens[end + 1].index + tokens[end + 1][0].length - start <= 48) end++
      for (let j = end; j >= i; j--) {
        const entry = exact(text.slice(start, tokens[j].index + tokens[j][0].length))
        if (!entry) continue
        i = j
        if (mixedChinese && entry.role === 'abbreviation') break
        found.set(entry.name, entry)
        if (found.size === 12) return [...found.values()]
        break
      }
    }
  }
  return [...found.values()]
}

function guidance(language, texts) {
  if (language !== 'Simplified Chinese (简体中文)') return ''
  const names = [], ambiguous = [], abbreviations = []
  for (const { name, role, hint } of matches(texts, true)) {
    if (role === 'brand') names.push(name)
    else if (role === 'ambiguous') ambiguous.push(name + '（' + hint + '）')
    else abbreviations.push(name + '（' + hint + '）')
  }
  let rules = ''
  if (names.length) rules += '\n品牌按原文逐字保留，不换成中文名：' + names.join('、')
  if (ambiguous.length) rules += '\n按语境消歧，确指品牌时逐字保留原拼写，不改成中文品牌名，普通用法照常翻译：' + ambiguous.join('、')
  if (abbreviations.length) rules += '\n缩写仅在对应专业语境采用通行缩写或中文全称：' + abbreviations.join('、')
  return rules ? rules + '。不添加词表注释。' : ''
}

function lookup(source) {
  const entry = exact(source.trim())
  if (!entry) return null
  if (entry.role === 'abbreviation') return 'This is an isolated term lookup. 专业缩写候选含义为' + entry.hint + '。结合语境消歧，只输出规范中文术语，不附原词或介绍。'
  if (entry.role === 'brand') return '这是单独选中的品牌或产品。严格按「原名 - 一句中文用途说明」输出，逐字保留用户原拼写和空格短横线分隔符。不要推测开发者、归属、版本或历史。'
  return '该词也指' + entry.hint + '。无上下文时采用这一含义，严格输出「原名 - 一句中文用途说明」，逐字保留用户原拼写。只说用途，不写开发者、公司归属、版本或历史。若参考段明确是普通词，只译普通词义。'
}

module.exports = { guidance, lookup, exact, matches }
